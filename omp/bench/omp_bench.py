"""Original OMP (TypeScript/Bun) against the native omp (Odin + Janet), same local model.

    python3 -I omp/bench/omp_bench.py --agent omp-ts=/path/to/omp \
        --agent omp-native=/path/to/omp-bin [--reps 10] [--out /tmp/omp-bench] \
        [--only startup,oneshot,tasks]

Agents are named KIND=BINARY or LABEL:KIND=BINARY; KIND is a key of AGENTS below (the one
place that knows each CLI's flags and set-up -- retarget the harness there). Each run gets
a minimal environment (no provider keys, telemetry/update/title off) and an isolated HOME
under --out; the only model is the loopback server this script starts (`--serve`), a
deterministic OpenAI Chat Completions (SSE) endpoint that replays each task's scripted
tool calls (read/edit/write/grep/glob/bash, the same JSON arguments for both agents) and
logs every request body. Nothing outside --out is written.

Measured: startup (`--version`, `--help`; cold = fresh HOME, warm = reused HOME), one-shot
and tool tasks: wall time, spawn-to-first-request, client time between a model reply and
the next request, peak RSS of the agent process (wait4) and of its process tree (sampled
every 5 ms from /proc), CPU, request bytes per run and of the first request (system prompt
and tool schemas, broken out), and correctness (tool results, turn count, file content).
Writes OUT/results.json and OUT/summary.md; exits 1 if any task run is incorrect.
"""
import argparse
import json
import math
import os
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

# ------------------------------------------------------------ tasks
# A step is one tool call (name, JSON arguments, substring its result must contain).

CONFIG = "name = bench\nmax_retries = 3\ntimeout = 30\n"
A_PY = "# TODO: fix add\ndef add(a, b):\n    return a - b\n\n\ndef sub(a, b):\n    return a - b\n"
CHECK = "grep -qx 'max_retries = 5' config.ini || { echo CHECK FAIL; exit 1; }\necho CHECK OK\n"


def fixture(ws):
    os.makedirs(os.path.join(ws, "src"))
    for path, text in {"config.ini": CONFIG, "check.sh": CHECK, "src/a.py": A_PY,
                       "src/b.py": "def mul(a, b):\n    return a * b\n",
                       "README.md": "# bench fixture\n"}.items():
        with open(os.path.join(ws, path), "w") as f:
            f.write(text)


def content(ws, path):
    try:
        with open(os.path.join(ws, path)) as f:
            return f.read()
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
}
TASK_ORDER = ["hello", "edit", "multi"]

# ------------------------------------------------------------ model server


def serve(port, log_path):
    import re
    from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
    log, lock = open(log_path, "a", buffering=1), threading.Lock()
    tag = re.compile(r"\[bench:([a-z]+):([^\]]+)\]")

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
                self.reply(200, json.dumps({"object": "list", "data": [{"id": MODEL, "object": "model"}]}).encode())
            else:
                self.reply(404, b'{"error":"not found"}')
            with lock:
                log.write(json.dumps({"get": self.path, "t_recv": time.time()}) + "\n")

        def do_POST(self):
            t_recv = time.time()
            raw = self.rfile.read(int(self.headers.get("Content-Length", "0")))
            body = json.loads(raw)
            msgs = body.get("messages", [])
            name = run = None
            for m in msgs:
                found = m.get("role") == "user" and tag.search(text_of(m.get("content")))
                if found:
                    name, run = found.groups()
                    break
            results = [text_of(m.get("content")) for m in msgs if m.get("role") == "tool"]
            task, n = TASKS.get(name), len(results)
            if task is None:
                delta, finish = {"content": "unknown task"}, "stop"
            elif n < len(task["steps"]):
                tool, args, _ = task["steps"][n]
                delta = {"tool_calls": [{"index": 0, "id": f"call_{n}", "type": "function",
                                         "function": {"name": tool, "arguments": json.dumps(args)}}]}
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
            system = sum(len(text_of(m.get("content"))) for m in msgs if m.get("role") in ("system", "developer"))
            rec = {"t_recv": t_recv, "t_done": time.time(), "task": name, "run": run, "step": n,
                   "body_bytes": len(raw), "system_bytes": system,
                   "tools_bytes": len(json.dumps(body.get("tools") or [])),
                   "tool_names": [t.get("function", t).get("name") for t in body.get("tools") or []],
                   "messages": len(msgs), "finish": finish, "results": [r[:2000] for r in results]}
            with lock:
                log.write(json.dumps(rec) + "\n")

    ThreadingHTTPServer.daemon_threads = True
    ThreadingHTTPServer(("127.0.0.1", port), H).serve_forever()


# ------------------------------------------------------------ agents
# The single table of command templates. {prompt} {session} {ws} are filled per run;
# setup(home, port) writes the agent's config under its isolated HOME and returns env.

def base_env(home):
    return {"PATH": os.environ.get("PATH", "/usr/bin:/bin"), "HOME": home, "TMPDIR": os.path.join(home, "tmp"),
            "LANG": "C.UTF-8", "TERM": "dumb", "BENCH_KEY": "bench-local-dummy", "NO_COLOR": "1"}


def omp_ts_setup(home, port):
    agent = os.path.join(home, ".omp", "agent")
    os.makedirs(agent, exist_ok=True)
    with open(os.path.join(agent, "models.yml"), "w") as f:
        f.write(f"providers:\n  bench:\n    baseUrl: http://127.0.0.1:{port}/v1\n    apiKey: BENCH_KEY\n"
                f"    api: openai-completions\n    models:\n      - id: {MODEL}\n        name: {MODEL}\n"
                "        reasoning: false\n        input: [text]\n        contextWindow: 131072\n"
                "        maxTokens: 8192\n")
    env = base_env(home)
    # Offline/quiet knobs documented in docs/environment-variables.md; replace-mode edit
    # gives both agents the same edit(path, old_string, new_string) schema.
    env.update({"PI_NO_TITLE": "1", "OTEL_SDK_DISABLED": "true", "DO_NOT_TRACK": "1", "PI_EDIT_VARIANT": "replace",
                "PI_NO_DESKTOP_NOTIFY": "1", "PI_DISABLE_LSPMUX": "1"})
    return env


def native_setup(home, port, root=None):
    data = os.path.join(home, "omp-data")
    os.makedirs(data, exist_ok=True)
    with open(os.path.join(data, "providers.jdn"), "w") as f:
        f.write('[{:id :bench :protocol :openai-chat :endpoint "http://127.0.0.1:%d/v1" :credential "BENCH_KEY" '
                ':models {"%s" {:context 131072 :max-output 8192 :reasoning false}}}]\n' % (port, MODEL))
    env = base_env(home)
    env.update({"OMP_DATA": data, "OMP_CREDENTIAL_BINDINGS": f"BENCH_KEY=http://127.0.0.1:{port}"})
    if root:
        env["OMP_ROOT"] = root
    return env


OMP_TS_COMMON = ["--model", f"bench/{MODEL}", "--offline", "--no-title", "--no-lsp", "--no-pty", "--auto-approve"]
AGENTS = {
    "omp-ts": {"setup": omp_ts_setup, "version": ["--version"], "help": ["--help"],
               "prompt": OMP_TS_COMMON + ["-p", "{prompt}"]},
    # Original OMP restricted to the six built-in tools the native agent also offers.
    "omp-ts-6tools": {"setup": omp_ts_setup, "version": ["--version"], "help": ["--help"],
                      "prompt": OMP_TS_COMMON + ["--tools", "read,edit,write,grep,glob,bash", "-p", "{prompt}"]},
    # Native omp: OMP's print mode. omp-native runs the agent image embedded in the binary
    # (omp/build.sh); omp-native-src compiles agent/ from source (OMP_ROOT=omp/, for a binary
    # built without an image); omp-native-run is the native `run` command the first rounds used.
    "omp-native": {"setup": native_setup, "version": ["--version"], "help": ["--help"],
                   "prompt": ["-p", "--model", f"bench/{MODEL}", "{prompt}"]},
    "omp-native-src": {"setup": lambda home, port: native_setup(home, port, NATIVE_ROOT),
                       "version": ["--version"], "help": ["--help"],
                       "prompt": ["-p", "--model", f"bench/{MODEL}", "{prompt}"]},
    "omp-native-run": {"setup": lambda home, port: native_setup(home, port, NATIVE_ROOT),
                       "version": ["--version"], "help": ["--help"],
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

    def records(self, run_id):
        with open(self.log) as f:
            recs = [r for r in map(json.loads, f) if r.get("run") == run_id]
        return sorted(recs, key=lambda r: r["t_recv"])

    def stop(self):
        self.proc.terminate()
        self.proc.wait()


# ------------------------------------------------------------ scenarios


def fresh_home(path, kind, server):
    shutil.rmtree(path, ignore_errors=True)
    os.makedirs(os.path.join(path, "tmp"))
    return AGENTS[kind]["setup"](path, server.port)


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


def evaluate(task_name, recs, ws, exit_code):
    task, problems = TASKS[task_name], []
    if len(recs) != len(task["steps"]) + 1:
        problems.append(f"{len(recs)} model turns, expected {len(task['steps']) + 1}")
    for i, (_, _, expect) in enumerate(task["steps"]):
        if i + 1 < len(recs):
            got = recs[i + 1]["results"][i] if len(recs[i + 1]["results"]) > i else ""
            if expect and expect not in got:
                problems.append(f"step {i + 1}: expected {expect!r} in {got[:200]!r}")
    if not recs or recs[-1]["finish"] != "stop":
        problems.append("no final answer")
    if not task["check"](ws):
        problems.append("workspace content wrong")
    if exit_code != 0:
        problems.append(f"exit {exit_code}")
    return problems


def task_run(args, label, kind, binary, server, task_name, rep, mode):
    run_id = f"{label}-{task_name}-{mode}-{rep}"
    base = os.path.join(args.out, label, "runs", run_id)
    shutil.rmtree(base, ignore_errors=True)
    ws = os.path.join(base, "ws")
    fixture(ws)
    if mode == "cold":
        home = os.path.join(args.out, label, "cold-home")
        env = fresh_home(home, kind, server)
    else:
        home = os.path.join(args.out, label, "warm-home")
        env = AGENTS[kind]["setup"](home, server.port)
    prompt = f"[bench:{task_name}:{run_id}] Do the benchmark task in this workspace."
    cmd = [binary] + fill(AGENTS[kind]["prompt"], prompt=prompt, session=f"b{rep}-{task_name}-{mode}", ws=ws)
    r = measure(cmd, ws, env, base, args.timeout)
    r["detached_rss_kb"] = reap_detached(home)
    recs = server.records(run_id)
    problems = evaluate(task_name, recs, ws, r["exit"])
    gaps = [recs[i + 1]["t_recv"] - recs[i]["t_done"] for i in range(len(recs) - 1)]
    first = recs[0] if recs else {}
    return {"agent": label, "scenario": f"task {task_name} {mode}", "rep": rep, **r,
            "turns": len(recs), "req_bytes": sum(x["body_bytes"] for x in recs),
            "first_req_bytes": first.get("body_bytes"), "system_bytes": first.get("system_bytes"),
            "tools_bytes": first.get("tools_bytes"), "tool_names": first.get("tool_names"),
            "startup_s": (first["t_recv"] - r["t0"]) if recs else None,
            "tool_gap_s": statistics.median(gaps) if gaps else None,
            "shutdown_s": (r["t1"] - recs[-1]["t_done"]) if recs else None,
            "ok": not problems, "problems": problems}


# ------------------------------------------------------------ report


def pct(xs, p):
    xs = sorted(x for x in xs if x is not None)
    if not xs:
        return None
    k = (len(xs) - 1) * p
    lo, hi = math.floor(k), math.ceil(k)
    return xs[lo] + (xs[hi] - xs[lo]) * (k - lo)


def summarize(rows):
    groups = {}
    for r in rows:
        groups.setdefault((r["scenario"], r["agent"]), []).append(r)
    ms = lambda x: "-" if x is None else f"{x * 1000:.0f}"
    mb = lambda x: "-" if x is None else f"{x / 1024:.0f}"
    num = lambda x: "-" if x is None else f"{x:.0f}"
    lines = ["| scenario | agent | n | ok | wall ms p50 | wall ms p90 | to 1st req ms p50 | tool gap ms p50 | exit after answer ms p50 "
             "| RSS MB p50 | tree RSS MB p50 | detached RSS MB p50 | CPU ms p50 | turns | req bytes p50 | 1st req bytes | system bytes | tools bytes |",
             "|" + "---|" * 18]
    for (scenario, agent), rs in groups.items():
        col = lambda k: [r.get(k) for r in rs]
        lines.append("| " + " | ".join([
            scenario, agent, str(len(rs)), str(sum(r["ok"] for r in rs)),
            ms(pct(col("wall_s"), .5)), ms(pct(col("wall_s"), .9)), ms(pct(col("startup_s"), .5)),
            ms(pct(col("tool_gap_s"), .5)), ms(pct(col("shutdown_s"), .5)), mb(pct(col("rss_kb"), .5)), mb(pct(col("tree_rss_kb"), .5)),
            mb(pct(col("detached_rss_kb"), .5)),
            ms(pct(col("cpu_s"), .5)), num(pct(col("turns"), .5)), num(pct(col("req_bytes"), .5)),
            num(pct(col("first_req_bytes"), .5)), num(pct(col("system_bytes"), .5)),
            num(pct(col("tools_bytes"), .5))]) + " |")
    return "\n".join(lines) + "\n"


def main():
    if len(sys.argv) > 1 and sys.argv[1] == "--serve":
        return serve(int(sys.argv[2]), sys.argv[3])
    ap = argparse.ArgumentParser()
    ap.add_argument("--agent", action="append", required=True, help="[LABEL:]KIND=BINARY")
    ap.add_argument("--reps", type=int, default=10)
    ap.add_argument("--out", default="/tmp/omp-bench")
    ap.add_argument("--timeout", type=float, default=120)
    ap.add_argument("--only", default="startup,oneshot,tasks")
    ap.add_argument("--tasks", default=",".join(TASK_ORDER))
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
    agents = []
    for spec in args.agent:
        name, binary = spec.split("=", 1)
        label, _, kind = name.rpartition(":")
        agents.append((label or kind, kind, os.path.abspath(binary)))
    server = Server(args.out)
    rows = []
    try:
        for label, kind, binary in agents:
            if "startup" in only:
                rows += startup(args, label, kind, binary, server)
            if "oneshot" in only:  # hello, cold (fresh HOME) and warm
                fresh_home(os.path.join(args.out, label, "warm-home"), kind, server)
                for rep in range(args.reps):
                    for mode in ("cold", "warm"):
                        rows.append(task_run(args, label, kind, binary, server, "hello", rep, mode))
            if "tasks" in only:
                fresh_home(os.path.join(args.out, label, "warm-home"), kind, server)
                task_run(args, label, kind, binary, server, "hello", "warmup", "warm")
                for task in args.tasks.split(","):
                    if task == "hello":
                        continue
                    for rep in range(args.reps):
                        rows.append(task_run(args, label, kind, binary, server, task, rep, "warm"))
            sys.stderr.write(f"{label}: done\n")
    finally:
        server.stop()
    with open(os.path.join(args.out, "results.json"), "w") as f:
        json.dump(rows, f, indent=1)
    table = summarize(rows)
    with open(os.path.join(args.out, "summary.md"), "w") as f:
        f.write(table)
    print(table)
    bad = [r for r in rows if not r["ok"]]
    for r in bad[:20]:
        print("FAILED", r["agent"], r["scenario"], r["rep"], r.get("problems") or r.get("exit"), file=sys.stderr)
    return 1 if bad else 0


if __name__ == "__main__":
    sys.exit(main())
