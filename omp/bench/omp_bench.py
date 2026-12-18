"""Original OMP (TypeScript/Bun) against the native omp (Odin + Janet), same local model.

    python3 -I omp/bench/omp_bench.py --agent omp-ts=/path/to/omp \
        --agent omp-native=/path/to/omp-bin [--reps 10] [--out /tmp/omp-bench] \
        [--only startup,oneshot,tasks,edits,resume,compact,subagents]

Agents are named KIND=BINARY or LABEL:KIND=BINARY; KIND is a key of AGENTS below (the one
place that knows each CLI's flags and set-up -- retarget the harness there). Each run gets
a minimal environment (no provider keys, telemetry/update/title off) and an isolated HOME
under --out holding OMP's own configuration files, written identically for every agent:
~/.omp/agent/models.yml (a custom provider `bench` at the loopback server, apiKey BENCH_KEY,
models `bench` and the small-window `bench-small`) and ~/.omp/agent/config.yml (edit.mode,
compaction.keepRecentTokens). Both agents run OMP's launch path:
`omp -p --model bench/bench PROMPT` (`-c` to resume). The only model is the loopback server
this script starts (`--serve`), a deterministic OpenAI Chat Completions (SSE) endpoint that
replays each task's scripted tool calls (the same JSON arguments for both agents; hashline
patches get the snapshot tag of the latest read filled in for `{TAG}`) and logs every
request body. Nothing outside --out is written.

Scenarios:
  startup    `--version`, `--help`; cold = fresh HOME, warm = reused HOME
  oneshot    `hello`: one prompt, one answer (cold and warm HOME)
  tasks      `edit` (4 turns) and `multi` (8 turns) tool tasks: wall, per-tool gaps, RSS,
             request bytes (first request split into system / tools / messages)
  edits      editing accuracy: EDIT_CASES, each a read then one scripted edit (replace and
             hashline mode); the file must end byte-for-byte as expected; the tool results
             are recorded per agent (OUT/edits.md)
  resume     an `edit` run, then `omp -c -p` in the same directory: latency of continuing,
             and the continued request must carry the earlier history
  compact    ten 6 KB reads on `bench-small` (32k window), compaction.asyncEnabled false:
             the history must shrink mid-task and the task still finish; summary requests,
             bytes before/after. compact-async: the same with OMP's default settings
  subagents  one `task` call with three children that each run `sleep 1` (parallel ~1 s,
             serial ~3 s), then `wait` and an answer; child overlap from the server log
Every model request must carry `Authorization: Bearer bench-local-dummy` (models.yml's key).
Writes OUT/results.json, OUT/summary.md, OUT/tokens.md, OUT/edits.md; exits 1 if any run
is incorrect (edit cases count separately: their accuracy is the result, not a failure).
"""
import argparse
import json
import math
import os
import re
import shutil
import socket
import statistics
import subprocess
import sys
import threading
import time

HERE = os.path.dirname(os.path.abspath(__file__))
NATIVE_ROOT = os.path.dirname(HERE)  # omp/: the native agent/ modules
MODEL = "bench"
SMALL_MODEL = "bench-small"
SMALL_WINDOW = 32768

# ------------------------------------------------------------ tasks
# A step is one tool call (name, JSON arguments, substring its result must contain).
# String arguments may contain {TAG}: the hashline snapshot tag of the latest tool result
# carrying a `[path#TAG]` header (filled in by the server).

CONFIG = "name = bench\nmax_retries = 3\ntimeout = 30\n"
A_PY = "# TODO: fix add\ndef add(a, b):\n    return a - b\n\n\ndef sub(a, b):\n    return a - b\n"
CHECK = "grep -qx 'max_retries = 5' config.ini || { echo CHECK FAIL; exit 1; }\necho CHECK OK\n"
BASE_FILES = {"config.ini": CONFIG, "check.sh": CHECK, "src/a.py": A_PY,
              "src/b.py": "def mul(a, b):\n    return a * b\n", "README.md": "# bench fixture\n"}


def big_file(i):
    """About 6 KB of distinct lines (no repeats an agent could elide)."""
    return "".join(f"big{i} line {n:03d}: the quick brown fox {n * 7919 % 1000:03d} jumps over the lazy dog\n"
                   for n in range(80))


def write_files(ws, files):
    for path, text in files.items():
        full = os.path.join(ws, path)
        os.makedirs(os.path.dirname(full), exist_ok=True)
        with open(full, "wb") as f:
            f.write(text.encode() if isinstance(text, str) else text)


def content(ws, path):
    try:
        with open(os.path.join(ws, path), "rb") as f:
            return f.read().decode("utf-8", "surrogateescape")
    except OSError:
        return None


TASKS = {
    "hello": {"steps": [], "answer": "Hello from the bench model.",
              "check": lambda ws: content(ws, "config.ini") == CONFIG},
    "edit": {"steps": [
        ("read", {"path": "config.ini"}, "max_retries = 3"),
        ("edit", {"path": "config.ini", "old_string": "max_retries = 3", "new_string": "max_retries = 5"}, None),
        ("bash", {"command": "sh check.sh"}, "CHECK OK")],
        "answer": "Raised max_retries to 5; check.sh passes.",
        "check": lambda ws: content(ws, "config.ini") == CONFIG.replace("max_retries = 3", "max_retries = 5")},
    "multi": {"steps": [
        ("grep", {"pattern": "TODO", "path": "src"}, "a.py"),
        ("read", {"path": "src/a.py"}, "return a - b"),
        ("edit", {"path": "src/a.py", "old_string": "def add(a, b):\n    return a - b",
                  "new_string": "def add(a, b):\n    return a + b"}, None),
        ("edit", {"path": "config.ini", "old_string": "max_retries = 3", "new_string": "max_retries = 5"}, None),
        ("write", {"path": "NOTES.md", "content": "Fixed add; raised max_retries.\n"}, None),
        ("glob", {"path": "src/*.py"}, "b.py"),
        ("bash", {"command": "sh check.sh && grep -q 'return a + b' src/a.py && python3 -c 'import ast,sys; ast.parse(open(\"src/a.py\").read())' && echo PARSED"},
         "PARSED")],
        "answer": "Fixed add, raised max_retries, wrote NOTES.md.",
        "check": lambda ws: (content(ws, "config.ini") == CONFIG.replace("max_retries = 3", "max_retries = 5")
                             and content(ws, "src/a.py") == A_PY.replace("return a - b", "return a + b", 1)
                             and content(ws, "NOTES.md") == "Fixed add; raised max_retries.\n")},
    # Second prompt of the resume scenario (`-c`): the edit run's change must be visible.
    "resume": {"steps": [("read", {"path": "config.ini"}, "max_retries = 5")],
               "answer": "Still 5.", "check": lambda ws: content(ws, "config.ini") == CONFIG.replace("max_retries = 3", "max_retries = 5")},
    # Compaction: 10 x ~6 KB reads on the 32k-window model; OMP's asynchronous (speculative)
    # compaction off, so both agents compact synchronously before the next request.
    # compact-async is the same with OMP's default (async) settings.
    "compact": {"compaction": "  asyncEnabled: false\n", "steps": [("read", {"path": f"big{i}.txt"}, f"big{i} line 079") for i in range(1, 11)],
                "answer": "Read all ten files.", "model": SMALL_MODEL,
                "files": {f"big{i}.txt": big_file(i) for i in range(1, 11)},
                "check": lambda ws: content(ws, "big1.txt") == big_file(1)},
    # Parallel subagents: the children are the `sub` task below, tagged RUN.cN.
    "par": {"steps": "par", "answer": "All three children finished.",
            "check": lambda ws: all(content(ws, f"child{i}.txt") == f"child {i}\n" for i in (1, 2, 3))},
    "sub": {"steps": "sub", "answer": "Child done."},
}
# Probe (not in the default --tasks): a model calling `ask` in print mode, where nobody can
# answer. OMP does not offer ask under -p; run with `--only tasks --tasks probe-ask`.
TASKS["probe-ask"] = {"steps": [("ask", {"html": '<form><p>Pick one</p><label><input type="radio" name="q" value="a">a</label>'
                                                 '<label><input type="radio" name="q" value="b">b</label></form>'}, None)],
                      "answer": "Asked.", "check": lambda ws: True}
TASKS["compact-async"] = {k: v for k, v in TASKS["compact"].items() if k != "compaction"}
TASK_ORDER = ["hello", "edit", "multi"]


def par_steps(run):
    tasks = [{"name": f"Child{i}", "task": f"[bench:sub:{run}.c{i}] Run the child step.",
              "solutionSpace": "Scripted: one bash call."} for i in (1, 2, 3)]
    return [("task", {"context": "# Goal\nBenchmark children; each runs one scripted command.", "tasks": tasks}, None),
            ("wait", {}, None)]


def sub_steps(run):
    i = run.rsplit(".c", 1)[-1]
    return [("bash", {"command": f"sleep 1; echo child {i} > child{i}.txt; echo CHILD-{i}-OK"}, f"CHILD-{i}-OK")]


def steps_of(task, run):
    s = task["steps"]
    return par_steps(run) if s == "par" else sub_steps(run) if s == "sub" else s


# ------------------------------------------------------------ edit cases
# Each case: a file, a read, one scripted edit call, the bytes the file must end with.
# `expect: same` means the call must be refused and the file left unchanged.
# Replace mode: edit(path, old_string, new_string[, replace_all]).
# Hashline mode: edit(input) with a `[PATH#TAG]` section; the server fills {TAG}.

PY = "import os\n\n\ndef load(path):\n    with open(path) as f:\n        data = f.read()\n    return data\n\n\ndef save(path, data):\n    with open(path, 'w') as f:\n        f.write(data)\n"
REPEAT = "alpha = 1\nbeta = alpha + 1\ngamma = alpha * 2\n"
CRLF = "first line\r\nsecond line\r\nthird line\r\n"
UTF = "名前 = \"テスト\"\nemoji = \"🙂\"\ncafé = 1\n"
NOEOL = "one\ntwo\nthree"
TABS = "func main() {\n\tif x {\n\t\treturn 1\n\t}\n}\n"
MD = "# Title\n\n- item one\n- item two\n\n## Section\n\nBody text.\n"


def hl(path, *ops):
    return {"input": "*** Begin Patch\n[" + path + "#{TAG}]\n" + "\n".join(ops) + "\n*** End Patch\n"}


EDIT_CASES = [
    # --- replace mode
    ("replace", "single-line", "m.py", PY, {"old_string": "        data = f.read()", "new_string": "        data = f.read().strip()"},
     PY.replace("f.read()", "f.read().strip()")),
    ("replace", "multi-line-block", "m.py", PY,
     {"old_string": "def save(path, data):\n    with open(path, 'w') as f:\n        f.write(data)\n",
      "new_string": "def save(path, data):\n    tmp = path + '.tmp'\n    with open(tmp, 'w') as f:\n        f.write(data)\n    os.replace(tmp, path)\n"},
     PY.replace("def save(path, data):\n    with open(path, 'w') as f:\n        f.write(data)\n",
                "def save(path, data):\n    tmp = path + '.tmp'\n    with open(tmp, 'w') as f:\n        f.write(data)\n    os.replace(tmp, path)\n")),
    ("replace", "replace-all", "r.py", REPEAT, {"old_string": "alpha", "new_string": "first", "replace_all": True},
     REPEAT.replace("alpha", "first")),
    ("replace", "ambiguous-refused", "r.py", REPEAT, {"old_string": "alpha", "new_string": "first"}, "same"),
    ("replace", "not-found-refused", "r.py", REPEAT, {"old_string": "delta = 4", "new_string": "delta = 5"}, "same"),
    ("replace", "delete-lines", "m.py", PY, {"old_string": "import os\n\n\n", "new_string": ""}, PY[len("import os\n\n\n"):]),
    ("replace", "crlf-file", "c.txt", CRLF, {"old_string": "second line", "new_string": "2nd line"},
     CRLF.replace("second line", "2nd line")),
    ("replace", "crlf-multiline", "c.txt", CRLF, {"old_string": "first line\nsecond line", "new_string": "line A\nline B"},
     "line A\r\nline B\r\nthird line\r\n"),
    ("replace", "utf8", "u.txt", UTF, {"old_string": "emoji = \"🙂\"", "new_string": "emoji = \"🎉\""}, UTF.replace("🙂", "🎉")),
    ("replace", "no-final-newline", "n.txt", NOEOL, {"old_string": "three", "new_string": "three\nfour"}, "one\ntwo\nthree\nfour"),
    ("replace", "dollar-patterns", "r.py", REPEAT, {"old_string": "beta = alpha + 1", "new_string": "beta = '$&$1$$'"},
     REPEAT.replace("beta = alpha + 1", "beta = '$&$1$$'")),
    ("replace", "tabs", "t.go", TABS, {"old_string": "\t\treturn 1", "new_string": "\t\treturn 2"}, TABS.replace("return 1", "return 2")),
    ("replace", "indent-mismatch-fuzzy", "m.py", PY, {"old_string": "    with open(path) as f:\n      data = f.read()",
                                                     "new_string": "    with open(path) as f:\n        data = f.read(4096)"},
     PY.replace("f.read()", "f.read(4096)")),
    ("replace", "markdown-bullet", "d.md", MD, {"old_string": "- item two\n", "new_string": "- item two\n- item three\n"},
     MD.replace("- item two\n", "- item two\n- item three\n")),
    # --- hashline mode (line numbers of the fixture as read)
    ("hashline", "range-1", "m.py", PY, hl("m.py", "PUT 6.=6:", "+        data = f.read().strip()"),
     PY.replace("f.read()", "f.read().strip()")),
    ("hashline", "range-grow", "m.py", PY, hl("m.py", "PUT 10.=12:", "+def save(path, data):", "+    tmp = path + '.tmp'",
                                               "+    with open(tmp, 'w') as f:", "+        f.write(data)", "+    os.replace(tmp, path)"),
     PY.replace("def save(path, data):\n    with open(path, 'w') as f:\n        f.write(data)\n",
                "def save(path, data):\n    tmp = path + '.tmp'\n    with open(tmp, 'w') as f:\n        f.write(data)\n    os.replace(tmp, path)\n")),
    ("hashline", "insert-before", "r.py", REPEAT, hl("r.py", "PUT <1:", "+# constants"), "# constants\n" + REPEAT),
    ("hashline", "insert-after", "r.py", REPEAT, hl("r.py", "PUT >2:", "+delta = beta"),
     "alpha = 1\nbeta = alpha + 1\ndelta = beta\ngamma = alpha * 2\n"),
    ("hashline", "append-eof", "r.py", REPEAT, hl("r.py", "PUT >$:", "+omega = 0"), REPEAT + "omega = 0\n"),
    ("hashline", "cut-range", "m.py", PY, hl("m.py", "CUT 1.=3"), PY[len("import os\n\n\n"):]),
    ("hashline", "two-ops", "r.py", REPEAT, hl("r.py", "PUT 1.=1:", "+alpha = 10", "PUT 3.=3:", "+gamma = alpha * 3"),
     "alpha = 10\nbeta = alpha + 1\ngamma = alpha * 3\n"),
    ("hashline", "blank-and-literal-plus", "d.md", MD, hl("d.md", "PUT >4:", "+- item three", "+", "++ plus line"),
     "# Title\n\n- item one\n- item two\n- item three\n\n+ plus line\n\n## Section\n\nBody text.\n"),
    ("hashline", "stale-tag-refused", "r.py", REPEAT,
     {"input": "*** Begin Patch\n[r.py#0000]\nPUT 1.=1:\n+alpha = 10\n*** End Patch\n"}, "same"),
    ("hashline", "crlf-file", "c.txt", CRLF, hl("c.txt", "PUT 2.=2:", "+2nd line"), CRLF.replace("second line", "2nd line")),
    ("hashline", "no-final-newline", "n.txt", NOEOL, hl("n.txt", "PUT >$:", "+four"), "one\ntwo\nthree\nfour"),
    ("hashline", "utf8", "u.txt", UTF, hl("u.txt", "PUT 2.=2:", "+emoji = \"🎉\""), UTF.replace("🙂", "🎉")),
    ("hashline", "block-op", "m.py", PY, hl("m.py", "PUT 10*:", "+def save(path, data):", "+    open(path, 'w').write(data)"),
     PY.replace("def save(path, data):\n    with open(path, 'w') as f:\n        f.write(data)\n",
                "def save(path, data):\n    open(path, 'w').write(data)\n")),
    ("hashline", "register-move", "r.py", REPEAT, hl("r.py", "CUT 3.=3 @g", "PUT <1 @g"),
     "gamma = alpha * 2\nalpha = 1\nbeta = alpha + 1\n"),
]


def edit_task_name(mode, name):
    return f"e-{mode}-{name}"


for _mode, _name, _path, _before, _args, _after in EDIT_CASES:
    TASKS[edit_task_name(_mode, _name)] = {
        "mode": _mode, "files": {_path: _before}, "edit_path": _path,
        "steps": [("read", {"path": _path}, None), ("edit", {"path": _path, **_args} if _mode == "replace" else _args, None)],
        "answer": "Edited.", "expected": _before if _after == "same" else _after, "refusal": _after == "same",
        "check": (lambda p, e: lambda ws: content(ws, p) == e)(_path, _before if _after == "same" else _after)}

# ------------------------------------------------------------ model server


def serve(port, log_path):
    from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
    log, lock = open(log_path, "a", buffering=1), threading.Lock()
    tag = re.compile(r"\[bench:([a-z0-9-]+):([^\]\s]+)\]")
    hashtag = re.compile(r"\[[^\]\n#]+#([0-9A-Za-z]{4})\]")
    issued = {}  # run -> steps already sent

    def text_of(c):
        if isinstance(c, list):
            return "".join(p.get("text", "") for p in c if isinstance(p, dict))
        return c if isinstance(c, str) else ""

    def sse(delta=None, finish=None, usage=None):
        c = {"id": "bench", "object": "chat.completion.chunk", "model": MODEL,
             "choices": [] if usage else [{"index": 0, "delta": delta or {}, "finish_reason": finish}]}
        if usage:
            c["usage"] = usage
        return ("data: " + json.dumps(c) + "\n\n").encode()

    def find_run(msgs):
        """The run a request belongs to: the last non-`sub` tag in a user message (a parent's
        prompt, a resumed session's newest prompt, a compaction summary echoing it), else the
        last `sub` tag (a child's assignment)."""
        found = []
        for m in msgs:
            if m.get("role") == "user":
                found += tag.findall(text_of(m.get("content")))
        main = [f for f in found if f[0] != "sub"]
        return (main or found or [(None, None)])[-1]

    def fill_tag(v, msgs):
        if isinstance(v, dict):
            return {k: fill_tag(x, msgs) for k, x in v.items()}
        if isinstance(v, list):
            return [fill_tag(x, msgs) for x in v]
        if isinstance(v, str) and "{TAG}" in v:
            for m in reversed(msgs):
                if m.get("role") == "tool":
                    hits = hashtag.findall(text_of(m.get("content")))
                    if hits:
                        return v.replace("{TAG}", hits[-1])
            return v.replace("{TAG}", "NONE")
        return v

    class H(BaseHTTPRequestHandler):
        protocol_version = "HTTP/1.1"

        def log_message(self, *a):
            pass

        def reply(self, code, body):
            self.send_response(code)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)

        def do_GET(self):  # OMP probes custom endpoints (/models, /version, ...)
            if self.path.rstrip("/").endswith("/models"):
                self.reply(200, json.dumps({"object": "list", "data": [{"id": m, "object": "model"}
                                                                        for m in (MODEL, SMALL_MODEL)]}).encode())
            else:
                self.reply(404, b'{"error":"not found"}')
            with lock:
                log.write(json.dumps({"get": self.path, "t_recv": time.time()}) + "\n")

        def do_POST(self):
            t_recv = time.time()
            raw = self.rfile.read(int(self.headers.get("Content-Length", "0")))
            body = json.loads(raw)
            msgs = body.get("messages", [])
            tools = body.get("tools") or []
            name, run = find_run(msgs)
            results = [text_of(m.get("content")) for m in msgs if m.get("role") == "tool"]
            task = TASKS.get(name)
            # Auxiliary requests (compaction summaries, handoffs, titles): no tool schemas, or
            # OMP's compaction, which keeps the tools and appends a handoff instruction.
            last = msgs[-1] if msgs else {}
            last_text = text_of(last.get("content")) if last.get("role") == "user" else ""
            aux = not tools or bool(last_text and not tag.search(last_text)
                                    and re.search(r"handoff document|summari[sz]e the conversation", last_text, re.I))
            step = None
            if task is None:
                delta, finish = {"content": "unknown task"}, "stop"
            elif aux:
                delta, finish = {"content": f"Summary of [bench:{name}:{run}]: the benchmark task is in progress; "
                                            "files were read as scripted."}, "stop"
            else:
                steps = steps_of(task, run)
                with lock:
                    step = issued.get(run, 0)
                    issued[run] = step + 1
                if step < len(steps):
                    tool, args, _ = steps[step]
                    args = fill_tag(args, msgs)
                    delta = {"tool_calls": [{"index": 0, "id": f"call_{step}", "type": "function",
                                             "function": {"name": tool, "arguments": json.dumps(args, ensure_ascii=False)}}]}
                    finish = "tool_calls"
                else:
                    delta, finish = {"content": task["answer"]}, "stop"
            usage = {"prompt_tokens": math.ceil(len(raw) / 4), "completion_tokens": math.ceil(len(json.dumps(delta)) / 4)}
            usage["total_tokens"] = usage["prompt_tokens"] + usage["completion_tokens"]
            self.send_response(200)
            self.send_header("Content-Type", "text/event-stream")
            self.send_header("Connection", "close")
            self.end_headers()
            for part in (sse({"role": "assistant", "content": ""}), sse(delta), sse(finish=finish), sse(usage=usage)):
                self.wfile.write(part)
            self.wfile.write(b"data: [DONE]\n\n")
            self.wfile.flush()
            self.close_connection = True
            system = sum(len(text_of(m.get("content")).encode()) for m in msgs if m.get("role") in ("system", "developer"))
            tools_bytes = len(json.dumps(tools).encode())
            rec = {"t_recv": t_recv, "t_done": time.time(), "task": name, "run": run, "step": step, "aux": aux,
                   "model": body.get("model"), "auth": self.headers.get("Authorization"),
                   "headers": {k.lower(): v for k, v in self.headers.items() if k.lower() not in ("content-length", "content-type")},
                   "body_bytes": len(raw), "system_bytes": system, "tools_bytes": tools_bytes,
                   "messages_bytes": len(json.dumps(msgs).encode()) - system,
                   "tool_names": [t.get("function", t).get("name") for t in tools],
                   "tool_sizes": {t.get("function", t).get("name"): len(json.dumps(t).encode()) for t in tools},
                   "messages": len(msgs), "roles": [m.get("role") for m in msgs], "finish": finish,
                   "sent": delta, "last_result": results[-1][:20000] if results else None,
                   "n_results": len(results),
                   "tags": [r for m in msgs if m.get("role") == "user" for _, r in tag.findall(text_of(m.get("content")))],
                   "user_text": [text_of(m.get("content"))[:300] for m in msgs if m.get("role") == "user"][-3:]}
            with lock:
                log.write(json.dumps(rec, ensure_ascii=False) + "\n")

    ThreadingHTTPServer.daemon_threads = True
    ThreadingHTTPServer(("127.0.0.1", port), H).serve_forever()


# ------------------------------------------------------------ agents
# The single table of command templates. {prompt} {session} {ws} {model} are filled per run;
# setup(home, port, edit_mode) writes the agent's config under its isolated HOME and returns env.

def base_env(home):
    return {"PATH": os.environ.get("PATH", "/usr/bin:/bin"), "HOME": home, "TMPDIR": os.path.join(home, "tmp"),
            "LANG": "C.UTF-8", "TERM": "dumb", "BENCH_KEY": "bench-local-dummy", "NO_COLOR": "1"}


def omp_config(home, port, edit_mode="replace", compaction=""):
    """OMP's own configuration files, the same for both agents. compaction: extra YAML lines
    under `compaction:`."""
    agent = os.path.join(home, ".omp", "agent")
    os.makedirs(agent, exist_ok=True)
    models = "".join(f"      - id: {m}\n        name: {m}\n        reasoning: false\n        input: [text]\n"
                     f"        contextWindow: {w}\n        maxTokens: 8192\n"
                     for m, w in ((MODEL, 131072), (SMALL_MODEL, SMALL_WINDOW)))
    with open(os.path.join(agent, "models.yml"), "w") as f:
        f.write(f"providers:\n  bench:\n    baseUrl: http://127.0.0.1:{port}/v1\n    apiKey: BENCH_KEY\n"
                f"    api: openai-completions\n    models:\n{models}")
    with open(os.path.join(agent, "config.yml"), "w") as f:
        f.write(f"edit:\n  mode: {edit_mode}\ncompaction:\n  keepRecentTokens: 2000\n{compaction}")
    return base_env(home)


def omp_ts_setup(home, port, edit_mode="replace", compaction=""):
    env = omp_config(home, port, edit_mode, compaction)
    # Offline/quiet knobs documented in docs/environment-variables.md. PI_STRICT_EDIT_MODE
    # keeps a settings-chosen hashline from adapting to the model.
    env.update({"PI_NO_TITLE": "1", "OTEL_SDK_DISABLED": "true", "DO_NOT_TRACK": "1", "PI_STRICT_EDIT_MODE": "1",
                "PI_NO_DESKTOP_NOTIFY": "1", "PI_DISABLE_LSPMUX": "1"})
    return env


def native_setup(home, port, edit_mode="replace", compaction="", root=None):
    env = omp_config(home, port, edit_mode, compaction)  # the binary binds models.yml's apiKey itself
    # OMP links its tree-sitter grammars; native loads them at run time (block locators, edit
    # preview context), so the harness's OMP_GRAMMAR_PATH is passed on.
    if os.environ.get("OMP_GRAMMAR_PATH"):
        env["OMP_GRAMMAR_PATH"] = os.environ["OMP_GRAMMAR_PATH"]
    if root:
        env["OMP_ROOT"] = root
    return env


def native_legacy_setup(home, port, edit_mode="replace", compaction=""):
    """The first rounds' configuration: providers.jdn and a credential binding."""
    data = os.path.join(home, "omp-data")
    os.makedirs(data, exist_ok=True)
    with open(os.path.join(data, "providers.jdn"), "w") as f:
        f.write('[{:id :bench :protocol :openai-chat :endpoint "http://127.0.0.1:%d/v1" :credential "BENCH_KEY" '
                ':models {"%s" {:context 131072 :max-output 8192 :reasoning false}}}]\n' % (port, MODEL))
    env = base_env(home)
    env.update({"OMP_DATA": data, "OMP_CREDENTIAL_BINDINGS": f"BENCH_KEY=http://127.0.0.1:{port}", "OMP_ROOT": NATIVE_ROOT})
    return env


OMP_TS_COMMON = ["--model", "bench/{model}", "--offline", "--no-title", "--no-lsp", "--no-pty", "--auto-approve"]
SIX = ["--tools", "read,edit,write,grep,glob,bash"]
NATIVE = {"setup": native_setup, "version": ["--version"], "help": ["--help"],
          "prompt": ["-p", "--model", "bench/{model}", "{prompt}"],
          "resume": ["-c", "-p", "--model", "bench/{model}", "{prompt}"]}


def beside_sources(binary, out):
    """Workaround for the embedded-image binary not binding OMP's keys (it reads
    agent/{json,yaml,omp-config}.janet from its executable's directory for that, see
    load_omp_credentials in omp_data.odin): a copy of the binary next to an `agent` link to
    the sources. The agent still runs from the embedded image (OMP_ROOT stays unset)."""
    d = os.path.join(out, "native-keyfix")
    os.makedirs(d, exist_ok=True)
    shutil.copy2(binary, os.path.join(d, "omp"))
    if not os.path.lexists(os.path.join(d, "agent")):
        os.symlink(os.path.join(NATIVE_ROOT, "agent"), os.path.join(d, "agent"))
    return os.path.join(d, "omp")


AGENTS = {
    "omp-ts": {"setup": omp_ts_setup, "version": ["--version"], "help": ["--help"],
               "prompt": OMP_TS_COMMON + ["-p", "{prompt}"], "resume": OMP_TS_COMMON + ["-c", "-p", "{prompt}"]},
    # Original OMP restricted to the six built-in tools the native agent also offers.
    "omp-ts-6tools": {"setup": omp_ts_setup, "version": ["--version"], "help": ["--help"],
                      "prompt": OMP_TS_COMMON + SIX + ["-p", "{prompt}"],
                      "resume": OMP_TS_COMMON + SIX + ["-c", "-p", "{prompt}"]},
    # Native omp on OMP's launch path and OMP's files. omp-native runs the agent image
    # embedded in the binary; omp-native-src compiles agent/ from source (OMP_ROOT=omp/).
    # The native CLI has no tool allowlist (--tools is eval|omp), so it always offers its
    # full set; omp-native-run is the native `run` command of the first round.
    "omp-native": NATIVE,
    "omp-native-keyfix": {**NATIVE, "prepare": beside_sources},
    "omp-native-src": {**NATIVE, "setup": lambda home, port, mode="replace", comp="": native_setup(home, port, mode, comp, NATIVE_ROOT)},
    "omp-native-run": {"setup": native_legacy_setup, "version": ["--version"], "help": ["--help"],
                       "prompt": ["run", "--provider", "bench", "--model", MODEL, "--session", "{session}",
                                  "--steps", "24", "{prompt}"]},
}

# ------------------------------------------------------------ process measurement


def tree_rss_kb(root):
    """Sum of VmRSS over root and its descendants (via /proc/PID/task/TID/children)."""
    total, stack = 0, [root]
    while stack:
        pid = stack.pop()
        try:
            with open(f"/proc/{pid}/statm") as f:
                total += int(f.read().split()[1]) * (os.sysconf("SC_PAGE_SIZE") // 1024)
            for tid in os.listdir(f"/proc/{pid}/task"):
                with open(f"/proc/{pid}/task/{tid}/children") as f:
                    stack.extend(int(c) for c in f.read().split())
        except (OSError, ValueError):
            pass
    return total


def measure(cmd, cwd, env, out_dir, timeout, sample=True):
    os.makedirs(out_dir, exist_ok=True)
    peak = [0]
    t0 = time.time()
    p = subprocess.Popen(cmd, cwd=cwd, env=env, stdin=subprocess.DEVNULL,
                         stdout=open(os.path.join(out_dir, "stdout"), "w"),
                         stderr=open(os.path.join(out_dir, "stderr"), "w"))
    done = threading.Event()

    def sampler():
        while not done.is_set():
            peak[0] = max(peak[0], tree_rss_kb(p.pid))
            done.wait(0.005)
    th = threading.Thread(target=sampler, daemon=True)
    if sample:
        th.start()
    timer = threading.Timer(timeout, p.kill)
    timer.start()
    _, status, ru = os.wait4(p.pid, 0)  # blocks exactly; Popen.wait would poll
    t1 = time.time()
    timer.cancel()
    done.set()
    p.returncode = os.waitstatus_to_exitcode(status)
    return {"wall_s": t1 - t0, "t0": t0, "t1": t1, "exit": p.returncode, "rss_kb": ru.ru_maxrss,
            "tree_rss_kb": peak[0] or None, "cpu_s": ru.ru_utime + ru.ru_stime}


def alive(pid):
    try:
        with open(f"/proc/{pid}/stat") as f:
            return f.read().rsplit(") ", 1)[1][0] != "Z"
    except (OSError, IndexError):
        return False


def reap_detached(home):
    """Processes a run left behind (OMP's bash tool starts a detached `omp daemon` that
    outlives the run): their summed RSS in KB; then SIGTERM (so the daemon removes its
    socket and claim: after a SIGKILL the next start in that HOME is ~1 s slower), SIGKILL
    after 3 s, so every run starts alike."""
    rss, pids, needle = 0, [], ("HOME=" + home + "\0").encode()
    for pid in filter(str.isdigit, os.listdir("/proc")):
        try:
            with open(f"/proc/{pid}/environ", "rb") as f:
                if needle not in f.read():
                    continue
            with open(f"/proc/{pid}/statm") as f:
                rss += int(f.read().split()[1]) * (os.sysconf("SC_PAGE_SIZE") // 1024)
            os.kill(int(pid), 15)
            pids.append(int(pid))
        except (OSError, ValueError):
            pass
    deadline = time.time() + 3
    while pids and time.time() < deadline:
        pids = [p for p in pids if alive(p)]
        time.sleep(0.02)
    for p in pids:
        try:
            os.kill(p, 9)
        except OSError:
            pass
    return rss or None


def fill(template, **kw):
    return [a.format(**kw) for a in template]


# ------------------------------------------------------------ server log


class Server:
    def __init__(self, out):
        s = socket.socket()
        s.bind(("127.0.0.1", 0))
        self.port = s.getsockname()[1]
        s.close()
        self.log = os.path.join(out, "server.jsonl")
        self.proc = subprocess.Popen([sys.executable, "-I", os.path.abspath(__file__), "--serve", str(self.port), self.log],
                                     stderr=open(self.log + ".err", "w"))
        for _ in range(100):
            try:
                socket.create_connection(("127.0.0.1", self.port), 0.2).close()
                return
            except OSError:
                time.sleep(0.05)
        sys.exit("model server did not start")

    def records(self, run_id, prefix=False):
        with open(self.log) as f:
            recs = [r for r in map(json.loads, f)
                    if "run" in r and r["run"] and (r["run"] == run_id or (prefix and r["run"].startswith(run_id + ".")))]
        return sorted(recs, key=lambda r: r["t_recv"])

    def stop(self):
        self.proc.terminate()
        self.proc.wait()


# ------------------------------------------------------------ scenarios


def fresh_home(path, kind, server, mode="replace"):
    shutil.rmtree(path, ignore_errors=True)
    os.makedirs(os.path.join(path, "tmp"))
    return AGENTS[kind]["setup"](path, server.port, mode)


def startup(args, label, kind, binary, server):
    rows = []
    warm_home = os.path.join(args.out, label, "warm-home")
    warm_env = fresh_home(warm_home, kind, server)
    for what in ("version", "help"):
        cmd = [binary] + AGENTS[kind][what]
        measure(cmd, os.path.join(args.out, label), warm_env, os.path.join(args.out, label, "warmup"), args.timeout)
        for rep in range(args.reps):
            for mode in ("cold", "warm"):
                if mode == "cold":
                    home = os.path.join(args.out, label, "cold-home")
                    env = fresh_home(home, kind, server)
                else:
                    home, env = warm_home, warm_env
                r = measure(cmd, os.path.join(args.out, label), env,
                            os.path.join(args.out, label, f"{what}-{mode}-{rep}"), args.timeout)
                r["detached_rss_kb"] = reap_detached(home)
                rows.append({"agent": label, "scenario": f"startup {what} {mode}", "rep": rep, **r,
                             "ok": r["exit"] in (0, AGENTS[kind].get("usage_exit", 0))})
    return rows


def evaluate(task_name, run_id, main, ws, exit_code):
    task, problems = TASKS[task_name], []
    steps = steps_of(task, run_id)
    if len(main) != len(steps) + 1:
        problems.append(f"{len(main)} model turns, expected {len(steps) + 1}")
    for i, (_, _, expect) in enumerate(steps):
        if i + 1 < len(main):
            got = main[i + 1]["last_result"] or ""
            if expect and expect not in got:
                problems.append(f"step {i + 1}: expected {expect!r} in {got[:200]!r}")
    if not main or main[-1]["finish"] != "stop":
        problems.append("no final answer")
    if not task["check"](ws):
        problems.append("workspace content wrong")
    if exit_code != 0:
        problems.append(f"exit {exit_code}")
    bad_auth = {r["auth"] for r in main if r["auth"] != "Bearer bench-local-dummy"}
    if bad_auth:
        problems.append(f"Authorization {sorted(map(str, bad_auth))}")
    return problems


def run_dir(args, label, run_id):
    base = os.path.join(args.out, label, "runs", run_id)
    shutil.rmtree(base, ignore_errors=True)
    ws = os.path.join(base, "ws")
    os.makedirs(ws)
    return base, ws


def home_env(args, label, kind, server, mode, edit_mode="replace", compaction=""):
    if mode == "cold":
        home = os.path.join(args.out, label, "cold-home")
        fresh_home(home, kind, server)
    else:
        home = os.path.join(args.out, label, "warm-home")
    return home, AGENTS[kind]["setup"](home, server.port, edit_mode, compaction)


def run_row(label, scenario, rep, r, recs, problems, **extra):
    main = [x for x in recs if not x["aux"]]
    gaps = [main[i + 1]["t_recv"] - main[i]["t_done"] for i in range(len(main) - 1)]
    first = recs[0] if recs else {}
    return {"agent": label, "scenario": scenario, "rep": rep, **r,
            "turns": len(main), "aux_requests": len(recs) - len(main),
            "req_bytes": sum(x["body_bytes"] for x in recs),
            "first_req_bytes": first.get("body_bytes"), "system_bytes": first.get("system_bytes"),
            "tools_bytes": first.get("tools_bytes"), "messages_bytes": first.get("messages_bytes"),
            "tool_names": first.get("tool_names"),
            "startup_s": (first["t_recv"] - r["t0"]) if recs else None,
            "tool_gap_s": statistics.median(gaps) if gaps else None,
            "step_gaps_s": gaps,
            "shutdown_s": (r["t1"] - recs[-1]["t_done"]) if recs else None,
            "ok": not problems, "problems": problems, **extra}


def task_run(args, label, kind, binary, server, task_name, rep, mode, edit_mode="replace"):
    run_id = f"{label}-{task_name}-{mode}-{rep}"
    task = TASKS[task_name]
    base, ws = run_dir(args, label, run_id)
    write_files(ws, {**BASE_FILES, **task.get("files", {})})
    home, env = home_env(args, label, kind, server, mode, task.get("mode", edit_mode), task.get("compaction", ""))
    prompt = f"[bench:{task_name}:{run_id}] Do the benchmark task in this workspace."
    cmd = [binary] + fill(AGENTS[kind]["prompt"], prompt=prompt, session=f"b{rep}-{task_name}-{mode}", ws=ws,
                          model=task.get("model", MODEL))
    r = measure(cmd, ws, env, base, args.timeout)
    r["detached_rss_kb"] = reap_detached(home)
    recs = server.records(run_id)
    problems = evaluate(task_name, run_id, [x for x in recs if not x["aux"]], ws, r["exit"])
    return run_row(label, f"task {task_name} {mode}", rep, r, recs, problems), recs, ws


def edit_case_run(args, label, kind, binary, server, case, rep):
    mode, name, path = case[0], case[1], case[2]
    tname = edit_task_name(mode, name)
    row, recs, ws = task_run(args, label, kind, binary, server, tname, rep, "warm")
    main = [x for x in recs if not x["aux"]]
    task = TASKS[tname]
    got = content(ws, path)
    row.update({"scenario": f"edit {mode}", "case": name, "file_ok": got == task["expected"],
                "file_unchanged": got == task["files"][path], "refusal": task["refusal"],
                "read_result": main[1]["last_result"] if len(main) > 1 else None,
                "edit_result": main[2]["last_result"] if len(main) > 2 else None,
                "edit_sent": (main[1]["sent"].get("tool_calls") or [{}])[0].get("function", {}).get("arguments") if len(main) > 1 else None,
                "file_after": got})
    # Accuracy is the measurement; a run is "ok" when the agent completed the protocol.
    row["problems"] = [p for p in row["problems"] if p != "workspace content wrong"]
    row["ok"] = not row["problems"]
    return row


def resume_run(args, label, kind, binary, server, rep):
    """`edit` in a fresh directory (not measured), then `-c -p` there: measured."""
    first, _, ws = task_run(args, label, kind, binary, server, "edit", f"r{rep}", "warm")
    run_id = f"{label}-resume-{rep}"
    base = os.path.join(args.out, label, "runs", run_id)
    os.makedirs(base, exist_ok=True)
    home, env = home_env(args, label, kind, server, "warm")
    prompt = f"[bench:resume:{run_id}] Check the setting again."
    cmd = [binary] + fill(AGENTS[kind]["resume"], prompt=prompt, session="", ws=ws, model=MODEL)
    r = measure(cmd, ws, env, base, args.timeout)
    r["detached_rss_kb"] = reap_detached(home)
    recs = server.records(run_id)
    main = [x for x in recs if not x["aux"]]
    problems = evaluate("resume", run_id, main, ws, r["exit"])
    if not first["ok"]:
        problems.append("first run: " + "; ".join(first["problems"]))
    carried = bool(main) and f"{label}-edit-warm-r{rep}" in main[0]["tags"] and main[0]["n_results"] >= 3
    if not carried:
        problems.append(f"history not carried ({main[0]['messages'] if main else 0} messages in the first request)")
    return run_row(label, "resume -c", rep, r, recs, problems, history_messages=main[0]["messages"] if main else None)


def compact_run(args, label, kind, binary, server, rep, task="compact"):
    row, recs, ws = task_run(args, label, kind, binary, server, task, rep, "warm")
    main = [x for x in recs if not x["aux"]]
    aux = [x for x in recs if x["aux"]]
    peak = max((x["body_bytes"] for x in main), default=0)
    after = None
    if aux:
        later = [x for x in main if x["t_recv"] > aux[-1]["t_done"]]
        after = later[0]["body_bytes"] if later else None
    spliced = any(x["n_results"] < i for i, x in enumerate(main))  # history shrank
    if not spliced and task == "compact":
        row["problems"].append("no compaction (the history never shrank)")
    row.update({"scenario": task, "compacted": spliced, "ok": not row["problems"], "peak_req_bytes": peak, "after_compact_bytes": after,
                "summary_bytes": [x["body_bytes"] for x in aux],
                "main_bytes": [x["body_bytes"] for x in main]})
    return row


def subagent_run(args, label, kind, binary, server, rep):
    row, recs, ws = task_run(args, label, kind, binary, server, "par", rep, "warm")
    run_id = f"{label}-par-warm-{rep}"
    kids = server.records(run_id, prefix=True)
    kids = [x for x in kids if x["run"] != run_id]
    by = {}
    for x in kids:
        by.setdefault(x["run"], []).append(x)
    spans = [(min(x["t_recv"] for x in v), max(x["t_done"] for x in v)) for v in by.values()]
    overlap = None
    if len(spans) == 3:
        overlap = max(0.0, min(e for _, e in spans) - max(s for s, _ in spans))
    if len(by) != 3:
        row["problems"].append(f"{len(by)} children seen by the model, expected 3")
    for child, v in by.items():
        mainv = [x for x in v if not x["aux"]]
        exp = sub_steps(child)[0][2]
        if not any(exp in (x["last_result"] or "") for x in mainv):
            row["problems"].append(f"{child}: no {exp}")
    row.update({"scenario": "subagents task", "ok": not row["problems"], "children": len(by),
                "child_requests": len(kids), "child_req_bytes": sum(x["body_bytes"] for x in kids),
                "child_first_bytes": min((x["body_bytes"] for x in kids), default=None),
                "child_overlap_s": overlap,
                "children_span_s": (max(e for _, e in spans) - min(s for s, _ in spans)) if spans else None})
    return row


# ------------------------------------------------------------ report


def pct(xs, p):
    xs = sorted(x for x in xs if x is not None)
    if not xs:
        return None
    k = (len(xs) - 1) * p
    lo, hi = math.floor(k), math.ceil(k)
    return xs[lo] + (xs[hi] - xs[lo]) * (k - lo)


ms = lambda x: "-" if x is None else f"{x * 1000:.0f}"  # noqa: E731
mb = lambda x: "-" if x is None else f"{x / 1024:.0f}"  # noqa: E731
num = lambda x: "-" if x is None else f"{x:.0f}"  # noqa: E731


def groups_of(rows, pred=lambda r: True):
    groups = {}
    for r in rows:
        if pred(r):
            groups.setdefault((r["scenario"], r["agent"]), []).append(r)
    return groups


def summarize(rows):
    lines = ["| scenario | agent | n | ok | wall ms p50 | wall ms p90 | to 1st req ms p50 | tool gap ms p50 | exit after answer ms p50 "
             "| RSS MB p50 | tree RSS MB p50 | detached RSS MB p50 | CPU ms p50 | turns | req bytes p50 | 1st req bytes |",
             "|" + "---|" * 16]
    for (scenario, agent), rs in groups_of(rows, lambda r: not r["scenario"].startswith("edit ")).items():
        col = lambda k: [r.get(k) for r in rs]  # noqa: E731
        lines.append("| " + " | ".join([
            scenario, agent, str(len(rs)), str(sum(r["ok"] for r in rs)),
            ms(pct(col("wall_s"), .5)), ms(pct(col("wall_s"), .9)), ms(pct(col("startup_s"), .5)),
            ms(pct(col("tool_gap_s"), .5)), ms(pct(col("shutdown_s"), .5)), mb(pct(col("rss_kb"), .5)), mb(pct(col("tree_rss_kb"), .5)),
            mb(pct(col("detached_rss_kb"), .5)),
            ms(pct(col("cpu_s"), .5)), num(pct(col("turns"), .5)), num(pct(col("req_bytes"), .5)),
            num(pct(col("first_req_bytes"), .5))]) + " |")
    return "\n".join(lines) + "\n"


def tokens_table(rows):
    lines = ["| scenario | agent | 1st req bytes | system | tools | messages | tools offered | req bytes total p50 | ≈tokens total (bytes/4) |",
             "|---|---|---|---|---|---|---|---|---|"]
    for (scenario, agent), rs in groups_of(rows, lambda r: r["scenario"].startswith("task ") and r.get("first_req_bytes")).items():
        col = lambda k: [r.get(k) for r in rs]  # noqa: E731
        total = pct(col("req_bytes"), .5)
        lines.append("| " + " | ".join([scenario, agent, num(pct(col("first_req_bytes"), .5)), num(pct(col("system_bytes"), .5)),
                                        num(pct(col("tools_bytes"), .5)), num(pct(col("messages_bytes"), .5)),
                                        str(len(rs[0].get("tool_names") or [])), num(total),
                                        num(total / 4 if total else None)]) + " |")
    return "\n".join(lines) + "\n"


def extra_table(rows):
    lines = []
    res = groups_of(rows, lambda r: r["scenario"] == "resume -c")
    if res:
        lines += ["| resume -c | n | ok | wall ms p50 | to 1st req ms p50 | 1st req bytes | messages carried |", "|---|---|---|---|---|---|---|"]
        for (_, agent), rs in res.items():
            col = lambda k: [r.get(k) for r in rs]  # noqa: E731
            lines.append(f"| {agent} | {len(rs)} | {sum(r['ok'] for r in rs)} | {ms(pct(col('wall_s'), .5))} | "
                         f"{ms(pct(col('startup_s'), .5))} | {num(pct(col('first_req_bytes'), .5))} | {num(pct(col('history_messages'), .5))} |")
        lines.append("")
    comp = groups_of(rows, lambda r: r["scenario"].startswith("compact"))
    if comp:
        lines += ["| scenario | agent | n | ok | compacted | wall ms p50 | turns | summary requests | peak req bytes | 1st req after last summary | req bytes total |",
                  "|---|---|---|---|---|---|---|---|---|---|---|"]
        for (scen, agent), rs in comp.items():
            col = lambda k: [r.get(k) for r in rs]  # noqa: E731
            lines.append(f"| {scen} | {agent} | {len(rs)} | {sum(r['ok'] for r in rs)} | {sum(r['compacted'] for r in rs)} | {ms(pct(col('wall_s'), .5))} | {num(pct(col('turns'), .5))} | "
                         f"{num(pct(col('aux_requests'), .5))} | {num(pct(col('peak_req_bytes'), .5))} | "
                         f"{num(pct(col('after_compact_bytes'), .5))} | {num(pct(col('req_bytes'), .5))} |")
        lines.append("")
    sub = groups_of(rows, lambda r: r["scenario"] == "subagents task")
    if sub:
        lines += ["| subagents | n | ok | wall ms p50 | children span ms p50 | children overlap ms p50 | child requests | child req bytes p50 | tree RSS MB p50 |",
                  "|---|---|---|---|---|---|---|---|---|"]
        for (_, agent), rs in sub.items():
            col = lambda k: [r.get(k) for r in rs]  # noqa: E731
            lines.append(f"| {agent} | {len(rs)} | {sum(r['ok'] for r in rs)} | {ms(pct(col('wall_s'), .5))} | "
                         f"{ms(pct(col('children_span_s'), .5))} | {ms(pct(col('child_overlap_s'), .5))} | "
                         f"{num(pct(col('child_requests'), .5))} | {num(pct(col('child_req_bytes'), .5))} | {mb(pct(col('tree_rss_kb'), .5))} |")
        lines.append("")
    return "\n".join(lines)


def edits_report(rows):
    """Accuracy per case and agent, and the tool-result texts that differ between agents."""
    er = [r for r in rows if r["scenario"].startswith("edit ")]
    if not er:
        return ""
    agents = list(dict.fromkeys(r["agent"] for r in er))
    cases = list(dict.fromkeys((r["scenario"].split()[1], r["case"]) for r in er))
    out = ["| mode | case | " + " | ".join(agents) + " | files identical across agents |", "|---|---|" + "---|" * (len(agents) + 1)]
    totals = {(a, m): [0, 0] for a in agents for m in ("replace", "hashline")}
    for mode, case in cases:
        cells, finals = [], set()
        for a in agents:
            rs = [r for r in er if r["agent"] == a and r["case"] == case and r["scenario"] == f"edit {mode}"]
            good = sum(r["file_ok"] for r in rs)
            totals[(a, mode)][0] += good
            totals[(a, mode)][1] += len(rs)
            finals |= {r["file_after"] for r in rs}
            tag = "" if good == len(rs) else (" (unchanged)" if all(r["file_unchanged"] for r in rs) else " (changed)")
            cells.append(f"{good}/{len(rs)}{tag}")
        out.append(f"| {mode} | {case} | " + " | ".join(cells) + f" | {'yes' if len(finals) == 1 else 'NO'} |")
    out.append("| **total** | | " + " | ".join(
        "replace " + "/".join(map(str, totals[(a, 'replace')])) + ", hashline " + "/".join(map(str, totals[(a, 'hashline')]))
        for a in agents) + " | |")
    out += ["", "Tool results per case (rep 0; `stable` = identical text in every rep):", ""]

    def norm(s):
        return "" if s is None else s
    for mode, case in cases:
        out.append(f"#### {mode} / {case}")
        for what in ("read_result", "edit_result"):
            texts = {}
            for a in agents:
                rs = [r for r in er if r["agent"] == a and r["case"] == case and r["scenario"] == f"edit {mode}"]
                if rs:
                    texts[a] = (norm(rs[0].get(what)), len({norm(r.get(what)) for r in rs}) == 1)
            same = len({t for t, _ in texts.values()}) == 1
            out.append(f"- {what}: {'identical across agents' if same else 'DIFFERS'}")
            if not same or what == "edit_result":
                for a, (t, stable) in texts.items():
                    shown = t if len(t) <= 600 else t[:600] + f"... [{len(t)} chars]"
                    out.append(f"  - {a}{'' if stable else ' (varies across reps)'}:")
                    out.append("    ```\n" + "\n".join("    " + line for line in shown.split("\n")) + "\n    ```")
        out.append("")
    return "\n".join(out) + "\n"


def main():
    if len(sys.argv) > 1 and sys.argv[1] == "--serve":
        return serve(int(sys.argv[2]), sys.argv[3])
    ap = argparse.ArgumentParser()
    ap.add_argument("--agent", action="append", required=True, help="[LABEL:]KIND=BINARY")
    ap.add_argument("--reps", type=int, default=10)
    ap.add_argument("--out", default="/tmp/omp-bench")
    ap.add_argument("--timeout", type=float, default=120)
    ap.add_argument("--only", default="startup,oneshot,tasks,edits,resume,compact,subagents")
    ap.add_argument("--tasks", default=",".join(TASK_ORDER))
    ap.add_argument("--cases", default="", help="comma-separated edit case names (default: all)")
    ap.add_argument("--net", choices=["isolated", "host"], default="isolated",
                    help="isolated (default): re-run inside `unshare -rn` (only loopback, so no agent "
                         "reaches the internet); host: the machine's network")
    args = ap.parse_args()
    if args.net == "isolated" and not os.environ.get("OMP_BENCH_NETNS"):
        script = "ip link set lo up && exec \"$@\""
        os.environ["OMP_BENCH_NETNS"] = "1"
        os.execvp("unshare", ["unshare", "-rn", "sh", "-c", script, "sh", sys.executable, "-I",
                              os.path.abspath(__file__)] + sys.argv[1:])
    args.out = os.path.abspath(args.out)
    os.makedirs(args.out, exist_ok=True)
    only = set(args.only.split(","))
    cases = [c for c in EDIT_CASES if not args.cases or c[1] in args.cases.split(",")]
    agents = []
    for spec in args.agent:
        name, binary = spec.split("=", 1)
        label, _, kind = name.rpartition(":")
        binary = os.path.abspath(binary)
        if "prepare" in AGENTS[kind]:
            binary = AGENTS[kind]["prepare"](binary, args.out)
        agents.append((label or kind, kind, binary))
    server = Server(args.out)
    rows = []

    def log(msg):
        sys.stderr.write(f"[{time.strftime('%H:%M:%S')}] {msg}\n")
        sys.stderr.flush()
    try:
        for label, kind, binary in agents:
            if "startup" in only:
                rows += startup(args, label, kind, binary, server)
                log(f"{label}: startup")
            if "oneshot" in only:  # hello, cold (fresh HOME) and warm
                fresh_home(os.path.join(args.out, label, "warm-home"), kind, server)
                for rep in range(args.reps):
                    for mode in ("cold", "warm"):
                        rows.append(task_run(args, label, kind, binary, server, "hello", rep, mode)[0])
                log(f"{label}: oneshot")
            fresh_home(os.path.join(args.out, label, "warm-home"), kind, server)
            task_run(args, label, kind, binary, server, "hello", "warmup", "warm")
            if "tasks" in only:
                for task in args.tasks.split(","):
                    if task == "hello":
                        continue
                    for rep in range(args.reps):
                        rows.append(task_run(args, label, kind, binary, server, task, rep, "warm")[0])
                log(f"{label}: tasks")
            if "edits" in only:
                for case in cases:
                    for rep in range(args.reps):
                        rows.append(edit_case_run(args, label, kind, binary, server, case, rep))
                log(f"{label}: edits")
            if "resume" in only:
                for rep in range(args.reps):
                    rows.append(resume_run(args, label, kind, binary, server, rep))
                log(f"{label}: resume")
            if "compact" in only:
                for task in ("compact", "compact-async"):
                    for rep in range(args.reps):
                        rows.append(compact_run(args, label, kind, binary, server, rep, task))
                log(f"{label}: compact")
            if "subagents" in only and not kind.endswith("6tools"):  # needs the task tool
                for rep in range(args.reps):
                    rows.append(subagent_run(args, label, kind, binary, server, rep))
                log(f"{label}: subagents")
    finally:
        server.stop()
    with open(os.path.join(args.out, "results.json"), "w") as f:
        json.dump(rows, f, indent=1, ensure_ascii=False)
    table = summarize(rows)
    tokens = tokens_table(rows)
    extra = extra_table(rows)
    edits = edits_report(rows)
    with open(os.path.join(args.out, "summary.md"), "w") as f:
        f.write(table + "\n" + tokens + "\n" + extra)
    with open(os.path.join(args.out, "tokens.md"), "w") as f:
        f.write(tokens)
    with open(os.path.join(args.out, "edits.md"), "w") as f:
        f.write(edits)
    print(table + "\n" + tokens + "\n" + extra)
    print(edits.split("\n\nTool results")[0])
    bad = [r for r in rows if not r["ok"]]
    for r in bad[:30]:
        print("FAILED", r["agent"], r["scenario"], r.get("case", ""), r["rep"], r.get("problems") or r.get("exit"), file=sys.stderr)
    return 1 if bad else 0


if __name__ == "__main__":
    sys.exit(main())
