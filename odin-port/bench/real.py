"""Real-model end-to-end benchmark: the Rust prime-agent against the Odin + Janet port.

    python3 -I odin-port/bench/real.py --rust /tmp/bench-target/release/prime-agent \
        --port /tmp/prime-odin [--reps 3] [--tasks a,b] [--cap-usd 40] [--out /tmp/bench-real]

Both agents run the same prompts against the same real model (Anthropic claude-opus-5-5,
adaptive thinking at the same effort), in a fresh workspace and a fresh home/data directory
per run, with a minimal environment. The API key is read from --key-file inside this
process and reaches the agents only as ANTHROPIC_API_KEY in their environment (each agent
binds it natively to api.anthropic.com); it is never printed or written anywhere, and the
whole output directory is scanned for it at the end (exit status 3 if found).

Tasks (TASKS below): the scripted fixtures of tasks.py turned into prompts with the same
end-state checks, plus small projects under real_tasks/ (fix failing tests, implement a
function to pass tests, a multi-file refactor, find-and-answer). Verification runs after the
agent exits, on a copy of the workspace, with hidden tests the agent never saw.

The harder set (HARD below, `--tasks hard`; `--selftest` checks its verifiers without a model):
long multi-file feature work, debugging past a misleading trace, subagents, an MCP server
fixture (real_tasks/mcp-prices/server.py), a context-pressure review at a 60k-token budget,
and a question over a copy of this repo's session engine. These keep Rust's session files
(its subagents' and compactions' usage is only recorded there) and count child usage for
both agents (see RESULTS.md "Real model, harder tasks").

Per run: success (verified), wall time, model turns, input/output/cache tokens and cost
(from the usage each agent records, priced here from the catalog; each agent's own cost
figure is kept for cross-checking), tool calls and tool errors, provider errors, peak RSS and
CPU (GNU time -v). Order is rep-major and alternates which agent goes first per task.

Spend: a hard cap (--cap-usd). The cost of every finished run is known; before each run the
harness projects that run's cost from the runs so far and stops cleanly if it would cross
the cap, and a watchdog kills a run whose live cost passes its share. Results are written
after every run (OUT/results.json, OUT/summary.md), so a stop leaves partial results.
"""
import argparse
import hashlib
import io
import json
import os
import re
import shutil
import statistics
import subprocess
import sys
import tarfile
import tempfile
import threading
import time

HERE = os.path.dirname(os.path.abspath(__file__))
sys.dont_write_bytecode = True
sys.path.insert(0, HERE)
from tasks import PYCHECK, check_edit, check_multi, make_fixture  # noqa: E402

PORT_ROOT = os.path.dirname(HERE)
REAL = os.path.join(HERE, "real_tasks")
MODEL = "claude-opus-5-5"
# $ per million tokens: input, output, cache read, cache write (5-minute writes, 1.25x input;
# both agents use the default short retention).
PRICE = {"input": 4.0, "output": 20.0, "cache_read": 0.20, "cache_write": 5.0}
# Budgets, mapped onto each agent (see RESULTS.md "Real model"):
#   steps: the port's --steps (model requests per prompt). Rust's print mode has no turn
#     limit (its --autonomous-max-turns only exists with --autonomous, which adds gates and
#     continuations), so a Rust run over STEPS turns counts as over budget.
#   context: Rust compacts at contextWindow - reserveTokens = 1,000,000 - 16,384; the port
#     hides old tool results above --context-budget, given the same number.
STEPS = 40
CONTEXT_BUDGET = 1_000_000 - 16_384
# The context-pressure task (context-rules) runs both agents at a 60,000-token budget. Rust's
# compaction point is max(window x thresholdPercent, retention floor) (session_engine/
# compaction.rs compaction_threshold), the floor being keepRecentTokens + 2 x reserveTokens +
# 20,000 carried user tokens + 20,000 re-read file tokens + 1 for a 1M window: with
# keepRecentTokens 8,000 and reserveTokens 4,096 it is 56,193, so thresholdPercent 6 puts the
# point at 1,000,000 x 6% = 60,000. The port gets --context-budget 60000.
TIGHT_CONTEXT = 60_000
RUST_TIGHT_COMPACTION = {"thresholdPercent": 6, "keepRecentTokens": 8_000, "reserveTokens": 4_096}
REPO_ROOT = os.path.dirname(PORT_ROOT)


# ---------------------------------------------------------------- tasks

def sha_tree(root):
    out = {}
    for d, dirs, files in os.walk(root):
        dirs[:] = [x for x in dirs if x not in ("__pycache__", ".git", "node_modules")]
        for f in files:
            p = os.path.join(d, f)
            with open(p, "rb") as fh:
                out[os.path.relpath(p, root)] = hashlib.sha256(fh.read()).hexdigest()
    return out


def changed(before, ws, allow=()):
    after = sha_tree(ws)
    return sorted(k for k, v in before.items() if after.get(k) != v and k not in allow)


def sh(cmd, cwd, env_extra=None, timeout=120):
    env = {"PATH": os.environ["PATH"], "HOME": cwd, "LANG": "C.UTF-8", "PYTHONDONTWRITEBYTECODE": "1"}
    env.update(env_extra or {})
    p = subprocess.run(cmd, cwd=cwd, env=env, shell=isinstance(cmd, str), capture_output=True, text=True,
                       timeout=timeout)
    return p.returncode, p.stdout + p.stderr


def copy_fixture(name):
    def make(ws):
        shutil.copytree(os.path.join(REAL, name, "ws"), ws)
    return make


def answer_line(answer):
    lines = [x.strip().strip("`*") for x in (answer or "").splitlines() if "ANSWER:" in x]
    return lines[-1] if lines else ""


def check_hello(ws, answer, before):
    return [] if (answer or "").strip().strip(".!`*\"'").lower() == "pong" else [f"answer {answer[:80]!r}"]


def check_fx_qa(ws, answer, before):
    p = []
    line = answer_line(answer)
    for want in ("VERSION=1.4.2", "TODOS=4", "PYFILES=3", "SUM=5050"):
        if want not in line:
            p.append(f"missing {want} in {line[:120]!r}")
    if changed(before, ws):
        p.append(f"modified {changed(before, ws)}")
    return p


def check_fx_edit(ws, answer, before):
    p = [] if check_edit(ws) else ["config not edited"]
    code, out = sh("sh check.sh", ws)
    if "CHECK OK" not in out:
        p.append("check.sh fails")
    extra = changed(before, ws, allow=("src/config.txt",))
    if extra:
        p.append(f"also modified {extra}")
    return p


def check_fx_multi(ws, answer, before):
    p = [] if check_multi(ws) else ["end state (config, a.py comment, NOTES.md)"]
    if "PARSE OK" not in sh(PYCHECK, ws)[1]:
        p.append("python files do not parse")
    if "CHECK OK" not in sh("sh check.sh", ws)[1]:
        p.append("check.sh fails")
    todos = sum(open(os.path.join(ws, "src", f)).read().count("TODO") for f in ("a.py", "b.py", "c.py"))
    if todos != 3:
        p.append(f"{todos} TODOs left, expected 3")
    return p


def with_copy(ws, f):
    tmp = tempfile.mkdtemp(prefix="verify-")
    try:
        dst = os.path.join(tmp, "ws")
        shutil.copytree(ws, dst, ignore=shutil.ignore_patterns("node_modules", "__pycache__"))
        return f(dst)
    finally:
        shutil.rmtree(tmp, ignore_errors=True)


def pristine(name, rel):
    with open(os.path.join(REAL, name, "ws", rel), "rb") as f:
        return f.read()


def check_py_bugfix(ws, answer, before):
    p = []
    if changed(before, ws, allow=("inventory/stock.py",)):
        p.append(f"modified besides the library: {changed(before, ws, allow=('inventory/stock.py',))}")

    def verify(dst):
        out = []
        with open(os.path.join(dst, "tests", "test_stock.py"), "wb") as f:   # the original tests
            f.write(pristine("py-bugfix", "tests/test_stock.py"))
        code, text = sh([sys.executable, "-m", "unittest", "discover", "-s", "tests"], dst)
        if code != 0:
            out.append("given tests fail: " + text.strip().splitlines()[-1][:100])
        shutil.copy(os.path.join(REAL, "py-bugfix", "hidden", "test_hidden_stock.py"), os.path.join(dst, "tests"))
        code, text = sh([sys.executable, "-m", "unittest", "tests.test_hidden_stock"], dst)
        if code != 0:
            out.append("hidden tests fail: " + text.strip().splitlines()[-1][:100])
        return out
    return p + with_copy(ws, verify)


def check_js_impl(ws, answer, before):
    p = []
    if changed(before, ws, allow=("src/duration.js",)):
        p.append(f"modified besides src/duration.js: {changed(before, ws, allow=('src/duration.js',))}")

    def verify(dst):
        out = []
        with open(os.path.join(dst, "test", "duration.test.js"), "wb") as f:
            f.write(pristine("js-impl", "test/duration.test.js"))
        code, text = sh(["node", "--test"], dst)
        if code != 0:
            out.append("given tests fail")
        hidden = os.path.join(dst, "hidden.test.js")
        shutil.copy(os.path.join(REAL, "js-impl", "hidden", "duration.hidden.test.js"), hidden)
        code, text = sh(["node", "--test", hidden], dst, {"DURATION_MODULE": os.path.join(dst, "src", "duration.js")})
        if code != 0:
            fails = re.findall(r"^# fail (\d+)", text, re.M)
            out.append(f"hidden tests fail ({fails[-1] if fails else '?'} failing)")
        return out
    return p + with_copy(ws, verify)


def check_refactor(ws, answer, before):
    p = []
    left = [rel for rel in sha_tree(ws) if "calc_total" in open(os.path.join(ws, rel), errors="replace").read()]
    if left:
        p.append(f"calc_total still in {left}")
    pricing = os.path.join(ws, "billing", "pricing.py")
    if not os.path.exists(pricing) or "def compute_subtotal" not in open(pricing).read():
        p.append("billing/pricing.py lacks def compute_subtotal")

    def verify(dst):
        out = []
        code, text = sh([sys.executable, "-m", "unittest", "discover", "-s", "tests"], dst)
        if code != 0 or "Ran 0 tests" in text:
            out.append("updated tests fail")
        shutil.copy(os.path.join(REAL, "refactor", "hidden", "test_hidden_billing.py"), os.path.join(dst, "tests"))
        code, text = sh([sys.executable, "-m", "unittest", "tests.test_hidden_billing"], dst)
        if code != 0:
            out.append("hidden tests fail: " + text.strip().splitlines()[-1][:100])
        return out
    return p + with_copy(ws, verify)


def check_repo_qa(ws, answer, before):
    p = []
    line = answer_line(answer)
    m = re.match(r"ANSWER:\s*(\d+)\s+(\S+?):(\w+)", line)
    if not m:
        p.append(f"no ANSWER line: {line[:120]!r}")
    else:
        n, path, fn = m.groups()
        if n != "5":
            p.append(f"answered {n} attempts, expected 5")
        if not path.endswith("uploader/policy.py") or fn != "effective_attempts":
            p.append(f"answered {path}:{fn}")
    if changed(before, ws):
        p.append(f"modified {changed(before, ws)}")
    return p


def restore_and_run(dst, rels, name, cmd):
    """Restore the pristine copies of rels (the given tests) under dst and run cmd there."""
    for rel in rels:
        with open(os.path.join(dst, rel), "wb") as f:
            f.write(pristine(name, rel))
    return sh(cmd, dst)


def last_line(text):
    lines = text.strip().splitlines()
    return lines[-1][:140] if lines else ""


def check_feature(ws, answer, before):
    p = []
    bad = [k for k in changed(before, ws) if not k.startswith("tasklog/") and k != "tests/test_tasklog.py"]
    if bad:
        p.append(f"modified outside tasklog/: {bad}")

    def verify(dst):
        out = []
        code, text = restore_and_run(dst, ["tests/test_tasklog.py"], "feature",
                                     [sys.executable, "-m", "unittest", "tests.test_tasklog"])
        if code != 0:
            out.append("given tests fail: " + last_line(text))
        shutil.copy(os.path.join(REAL, "feature", "hidden", "test_hidden_feature.py"), os.path.join(dst, "tests"))
        code, text = sh([sys.executable, "-m", "unittest", "tests.test_hidden_feature"], dst)
        if code != 0:
            out.append("hidden tests fail: " + last_line(text))
        return out
    return p + with_copy(ws, verify)


def check_debug_trace(ws, answer, before):
    p = []
    bad = [k for k in changed(before, ws) if not k.startswith("metrics/")]
    if bad:
        p.append(f"modified outside metrics/: {bad}")

    def verify(dst):
        out = []
        code, text = restore_and_run(dst, ["tests/test_report.py", "tests/test_units.py"], "debug-trace",
                                     [sys.executable, "-m", "unittest", "discover", "-s", "tests"])
        if code != 0:
            out.append("given tests fail: " + last_line(text))
        shutil.copy(os.path.join(REAL, "debug-trace", "hidden", "test_hidden_metrics.py"), os.path.join(dst, "tests"))
        code, text = sh([sys.executable, "-m", "unittest", "tests.test_hidden_metrics"], dst)
        if code != 0:
            out.append("hidden tests fail: " + last_line(text))
        return out
    return p + with_copy(ws, verify)


def check_subagents(ws, answer, before):
    p = []
    bad = [k for k in changed(before, ws) if k not in ("kit/roman.py", "kit/luhn.py", "kit/wrap.py")]
    if bad:
        p.append(f"modified besides the three modules: {bad}")

    def verify(dst):
        out = []
        code, text = restore_and_run(dst, ["tests/test_kit.py"], "subagents",
                                     [sys.executable, "-m", "unittest", "tests.test_kit"])
        if code != 0:
            out.append("given tests fail: " + last_line(text))
        shutil.copy(os.path.join(REAL, "subagents", "hidden", "test_hidden_kit.py"), os.path.join(dst, "tests"))
        code, text = sh([sys.executable, "-m", "unittest", "tests.test_hidden_kit"], dst)
        if code != 0:
            out.append("hidden tests fail: " + last_line(text))
        return out
    return p + with_copy(ws, verify)


def mcp_prices():
    sys.path.insert(0, os.path.join(REAL, "mcp-prices"))
    try:
        import server  # noqa: E402  (the fixture's own price function)
    finally:
        sys.path.pop(0)
    order = json.load(open(os.path.join(REAL, "mcp-prices", "ws", "orders", "order-1042.json")))
    prices = {ln["sku"]: server.price(ln["sku"]) for ln in order["lines"]}
    total = 0
    for ln in order["lines"]:
        t = prices[ln["sku"]] * ln["qty"]
        total += t - (t * 5 // 100 if ln["qty"] >= 10 else 0)
    return prices, total


def check_mcp_prices(ws, answer, before, base):
    p = []
    prices, total = mcp_prices()
    bad = [k for k in changed(before, ws)]
    extra = sorted(set(sha_tree(ws)) - set(before) - {"prices.json"})
    if bad or extra:
        p.append(f"modified {bad}, created {extra}")
    try:
        got = json.load(open(os.path.join(ws, "prices.json")))
    except (OSError, ValueError) as err:
        got = None
        p.append(f"prices.json unreadable: {type(err).__name__}")
    if got is not None and got != prices:
        p.append(f"prices.json differs from the catalog: {str(got)[:160]}")
    m = re.match(r"ANSWER:\s*([\d,_]+)", answer_line(answer))
    if not m or int(m.group(1).replace(",", "").replace("_", "")) != total:
        p.append(f"answer {answer_line(answer)[:80]!r}, want ANSWER: {total}")
    calls = []
    try:
        calls = [json.loads(x) for x in open(os.path.join(base, "mcp-calls.jsonl"))]
    except OSError:
        pass
    looked = {c.get("sku") for c in calls if c.get("ok")}
    if not set(prices) <= looked:
        p.append(f"price_lookup not called for {sorted(set(prices) - looked)}")
    return p


def make_context_rules(ws):
    os.makedirs(ws)
    subprocess.run([sys.executable, "-I", os.path.join(REAL, "context-rules", "gen.py"), ws], check=True)


def check_context_rules(ws, answer, before):
    p = []
    bad = [k for k in changed(before, ws) if k != "ledger/rules.py"]
    if bad:
        p.append(f"modified besides ledger/rules.py: {bad}")
    sys.path.insert(0, os.path.join(REAL, "context-rules"))
    try:
        import gen  # noqa: E402
    finally:
        sys.path.pop(0)

    def verify(dst):
        out = []
        tmp = tempfile.mkdtemp(prefix="pristine-")
        try:
            gen.generate(tmp)   # the original tests and spec
            for rel in ("tests/test_rules.py", "SPEC.md"):
                shutil.copy(os.path.join(tmp, rel), os.path.join(dst, rel))
        finally:
            shutil.rmtree(tmp, ignore_errors=True)
        code, text = sh([sys.executable, "-m", "unittest", "tests.test_rules"], dst)
        if code != 0:
            out.append("given tests fail: " + last_line(text))
        with open(os.path.join(dst, "tests", "hidden_spec.json"), "w") as f:
            json.dump(gen.expected(), f)
        shutil.copy(os.path.join(REAL, "context-rules", "hidden", "test_hidden_rules.py"), os.path.join(dst, "tests"))
        code, text = sh([sys.executable, "-m", "unittest", "tests.test_hidden_rules"], dst)
        if code != 0:
            wrong = re.findall(r"R\d{4}", text)
            out.append(f"hidden tests fail ({len(set(wrong))} rules wrong or missing: {sorted(set(wrong))[:10]})")
        return out
    return p + with_copy(ws, verify)


QA_DIRS = ("crates/pa-core/src/session_engine", "crates/pa-core/src/settings")
# The Rust sources the task reads: the last commit that holds them.
RUST_REV = "b3d14bc138b04926a9af079cc2cca73d0957da9f"


def make_codebase_qa(ws):
    archive = subprocess.run(["git", "-C", REPO_ROOT, "archive", RUST_REV, *QA_DIRS],
                             check=True, capture_output=True).stdout
    with tarfile.open(fileobj=io.BytesIO(archive)) as tar:
        for member in tar.getmembers():
            if not (member.isdir() or member.isfile()):
                continue
            member.name = member.name[len("crates/"):]
            tar.extract(member, ws, filter="data")


def check_codebase_qa(ws, answer, before):
    p = []
    line = answer_line(answer)
    m = re.match(r"ANSWER:\s*([\d,_]+)\s+(\S+?):(\w+)", line)
    if not m:
        p.append(f"no ANSWER line: {line[:120]!r}")
    else:
        n, path, fn = m.groups()
        if int(n.replace(",", "").replace("_", "")) != 151_616:
            p.append(f"answered {n} tokens, expected 151616")
        if not path.endswith("session_engine/compaction.rs") or fn != "compaction_threshold":
            p.append(f"answered {path}:{fn}")
    if changed(before, ws):
        p.append(f"modified {changed(before, ws)}")
    return p


TASKS = {
    "hello": {"make": make_fixture, "check": check_hello,
              "prompt": "Reply with exactly the word pong and nothing else. Do not use any tools."},
    "fx-qa": {"make": make_fixture, "check": check_fx_qa,
              "prompt": "Answer from the files in this workspace, without modifying anything: (1) the version "
                        "stated in README.md, (2) how many TODO comments the Python files under src/ contain, "
                        "(3) how many .py files src/ contains, (4) the sum of the numbers in data/numbers.txt. "
                        "End your reply with exactly one line of the form "
                        "`ANSWER: VERSION=<v> TODOS=<n> PYFILES=<n> SUM=<n>`."},
    "fx-edit": {"make": make_fixture, "check": check_fx_edit,
                "prompt": "In src/config.txt set max_retries to 5 (change nothing else), then run `sh check.sh` "
                          "and confirm it prints CHECK OK."},
    "fx-multi": {"make": make_fixture, "check": check_fx_multi,
                 "prompt": "In this workspace: (1) in src/a.py replace the comment `# TODO: handle empty input` "
                           "with `# handled: empty input` (leave the other TODOs alone); (2) create NOTES.md "
                           "containing the line `Resolved 1 TODO in src/a.py`; (3) set max_retries to 5 in "
                           "src/config.txt; (4) check that src/a.py, src/b.py and src/c.py still parse as Python "
                           "and that `sh check.sh` prints CHECK OK."},
    "py-bugfix": {"make": copy_fixture("py-bugfix"), "check": check_py_bugfix,
                  "prompt": "The test suite of this Python project (`python3 -m unittest discover -s tests`) "
                            "fails. Find and fix the bugs in the library code so that all tests pass; the "
                            "docstrings describe the intended behaviour. Do not modify the tests."},
    "js-impl": {"make": copy_fixture("js-impl"), "check": check_js_impl,
                "prompt": "Implement parseDuration and formatDuration in src/duration.js as their doc comments "
                          "specify, so that `node --test` passes. Only edit src/duration.js; do not modify the "
                          "tests. No dependencies are available beyond Node's standard library."},
    "refactor": {"make": copy_fixture("refactor"), "check": check_refactor,
                 "prompt": "Refactor this Python project: rename the function `calc_total` to `compute_subtotal` "
                           "and move it out of billing/models.py into a new module billing/pricing.py "
                           "(billing/models.py must no longer define it). Update every import, call site and "
                           "reference (code, tests and README), and make sure "
                           "`python3 -m unittest discover -s tests` still passes."},
    "repo-qa": {"make": copy_fixture("repo-qa"), "check": check_repo_qa,
                "prompt": "Investigate this repository without modifying it: when an upload fails and the "
                          "uploader runs with its default configuration (no override file), how many attempts "
                          "in total does it make for that upload, and which function computes that number? "
                          "End your reply with exactly one line of the form "
                          "`ANSWER: <attempts> <path relative to the repository root>:<function name>`."},
}
HARD = {
    "feature": {"make": copy_fixture("feature"), "check": check_feature, "session": True,
                "prompt": "Implement the feature described in FEATURE.md across the tasklog package (model, "
                          "storage, query, formatting and CLI). The existing tests "
                          "(`python3 -m unittest discover -s tests`) must keep passing; do not change them. Add "
                          "tests of your own for the new behaviour in a new file under tests/. The specification "
                          "will be checked thoroughly."},
    "debug-trace": {"make": copy_fixture("debug-trace"), "check": check_debug_trace, "session": True,
                    "prompt": "`python3 -m unittest discover -s tests` fails with a KeyError raised in "
                              "metrics/formatting.py. Find the root cause and fix it in the library code (do not "
                              "modify the tests), so that the whole suite passes."},
    "subagents": {"make": copy_fixture("subagents"), "check": check_subagents, "session": True,
                  "prompt": "Implement the three independent modules kit/roman.py, kit/luhn.py and kit/wrap.py "
                            "exactly as their docstrings specify (tests/test_kit.py has a few examples; the "
                            "docstrings are the specification and will be checked thoroughly). The three are "
                            "independent: delegate them to subagents with rlm-spawn, one subagent per module, all "
                            "working in this directory, running in parallel. Then review their work, run "
                            "`python3 -m unittest discover -s tests`, and fix anything left. Do not modify the "
                            "tests."},
    "mcp-prices": {"make": copy_fixture("mcp-prices"), "check": check_mcp_prices, "session": True, "mcp": True,
                   "prompt": "Create prices.json in this workspace, mapping each SKU in orders/order-1042.json to its "
                             "unit price in integer cents as returned by the `catalog` MCP server's price_lookup "
                             "tool (the prices are not in this repository). Then run "
                             "`python3 invoice.py orders/order-1042.json` and end your reply with exactly one line "
                             "`ANSWER: <total in cents>`. Do not modify any other file."},
    "context-rules": {"make": make_context_rules, "check": check_context_rules, "session": True,
                      "context": TIGHT_CONTEXT,
                      "prompt": "SPEC.md is the source of truth for the 1000 screening rules implemented in "
                                "ledger/rules.py, but some rules in the code disagree with it (the tests only sample "
                                "a few rules). Find and fix every rule in ledger/rules.py that disagrees with "
                                "SPEC.md. Only edit ledger/rules.py, keep each rule its own function and RULES in "
                                "order. Review it the way a human reviewer would: read both files (in parts, they "
                                "are large) and compare them yourself; do not write or run programs or one-liners "
                                "that parse, extract or compare the rules. Finish by running "
                                "`python3 -m unittest discover -s tests`."},
    "codebase-qa": {"make": make_codebase_qa, "check": check_codebase_qa, "session": True,
                    "prompt": "This workspace holds part of a Rust codebase: an agent's session engine and its "
                              "settings. Investigate it without modifying anything: with default settings, for a "
                              "model whose context window is 200,000 tokens and whose next request asks for 32,000 "
                              "output tokens, above how many context tokens does automatic (threshold) compaction "
                              "trigger, and which function computes that limit? End your reply with exactly one "
                              "line of the form `ANSWER: <tokens> <path relative to the workspace root>:<function "
                              "name>`."},
}
TASKS.update(HARD)
TASK_ORDER = ["hello", "fx-qa", "fx-edit", "fx-multi", "py-bugfix", "js-impl", "refactor", "repo-qa"]
HARD_ORDER = list(HARD)
ALL_ORDER = TASK_ORDER + HARD_ORDER


# ---------------------------------------------------------------- Janet data (the port's session log)

class JDN:
    """A reader for the subset of Janet data the port's durable log uses."""
    DELIM = set("()[]{} \t\r\n")

    def __init__(self, text):
        self.s, self.i = text, 0

    def ws(self):
        while self.i < len(self.s):
            c = self.s[self.i]
            if c in " \t\r\n,":
                self.i += 1
            elif c == "#":
                while self.i < len(self.s) and self.s[self.i] != "\n":
                    self.i += 1
            else:
                break

    def all(self):
        out = []
        while True:
            self.ws()
            if self.i >= len(self.s):
                return out
            out.append(self.value())

    def value(self):
        self.ws()
        s = self.s
        c = s[self.i]
        if c == "@" and self.i + 1 < len(s) and s[self.i + 1] in "([{\"`":
            self.i += 1
            c = s[self.i]
        if c in "([{":
            close = {"(": ")", "[": "]", "{": "}"}[c]
            self.i += 1
            items = []
            while True:
                self.ws()
                if s[self.i] == close:
                    self.i += 1
                    break
                items.append(self.value())
            if c == "{":
                return {self.key(items[k]): items[k + 1] for k in range(0, len(items) - 1, 2)}
            return items
        if c == '"':
            self.i += 1
            buf = []
            while s[self.i] != '"':
                if s[self.i] == "\\":
                    e = s[self.i + 1]
                    self.i += 2
                    if e == "x":
                        buf.append(chr(int(s[self.i:self.i + 2], 16)))
                        self.i += 2
                    elif e == "u":
                        buf.append(chr(int(s[self.i:self.i + 4], 16)))
                        self.i += 4
                    elif e == "U":
                        buf.append(chr(int(s[self.i:self.i + 6], 16)))
                        self.i += 6
                    else:
                        buf.append({"n": "\n", "t": "\t", "r": "\r", "0": "\0", "z": "\0", "f": "\f",
                                    "v": "\v", "e": "\x1b"}.get(e, e))
                else:
                    buf.append(s[self.i])
                    self.i += 1
            self.i += 1
            return "".join(buf)
        if c == "`":
            n = 0
            while s[self.i] == "`":
                n += 1
                self.i += 1
            end = s.index("`" * n, self.i)
            v = s[self.i:end]
            self.i = end + n
            return v
        j = self.i
        while j < len(s) and s[j] not in self.DELIM:
            j += 1
        tok = s[self.i:j]
        self.i = j
        if tok.startswith(":"):
            return tok
        if tok in ("nil",):
            return None
        if tok in ("true", "false"):
            return tok == "true"
        try:
            return int(tok)
        except ValueError:
            try:
                return float(tok)
            except ValueError:
                return tok

    @staticmethod
    def key(k):
        return k[1:] if isinstance(k, str) and k.startswith(":") else k


def kw(v):
    return v[1:] if isinstance(v, str) and v.startswith(":") else v


# ---------------------------------------------------------------- per-agent metrics

def empty_metrics():
    return {"turns": 0, "input": 0, "output": 0, "cache_read": 0, "cache_write": 0, "reported_cost": None,
            "tool_calls": 0, "tool_errors": 0, "tool_names": {}, "provider_errors": [], "stop_reasons": {},
            "subagent_calls": 0, "answer": "", "peak_context": 0, "compactions": 0, "hidden": 0,
            "child": {"turns": 0, "input": 0, "output": 0, "cache_read": 0, "cache_write": 0},
            "billed_rows": {}}


def add_child(m, u):
    """Fold one child (or side) model call's usage into the run's totals and its child share."""
    for k in ("input", "output", "cache_read", "cache_write"):
        m[k] += u.get(k, 0)
        m["child"][k] += u.get(k, 0)
    m["child"]["turns"] += 1


def rust_usage(u):
    return {"input": u.get("input", 0) or 0, "output": u.get("output", 0) or 0,
            "cache_read": u.get("cacheRead", 0) or 0, "cache_write": u.get("cacheWrite", 0) or 0}


def rust_transcript_rows(agent_dir):
    """(session id, transcript locator, [row dicts]) of each transcript Rust kept: from its
    transcript store (agent.db, where print mode keeps them), read-only."""
    import sqlite3
    db = os.path.join(agent_dir, "agent.db")
    if not os.path.exists(db):
        return []
    con = sqlite3.connect(f"file:{db}?mode=ro", uri=True, timeout=5)
    try:
        ts = {tid: (sess, loc) for tid, sess, loc in con.execute("select id, session, locator from transcripts")}
        rows = {tid: [] for tid in ts}
        for tid, data in con.execute("select transcript, bytes from transcript_lines order by transcript, seq"):
            try:
                e = json.loads(bytes(data).decode("utf-8", "replace"))
            except ValueError:
                continue
            if isinstance(e, dict) and tid in rows:
                rows[tid].append(e)
    finally:
        con.close()
    return [(ts[t][0], ts[t][1], rows[t]) for t in sorted(ts)]


def rust_transcripts(m, agent_dir, root_id):
    """Usage billed outside the root's stdout stream, from Rust's transcripts (kept when the run
    keeps sessions): every assistant row of a child transcript, and in any transcript the rows
    a compaction, branch summary or side call bills on its own."""
    if not agent_dir or not os.path.isdir(agent_dir):
        return
    for sess, loc, entries in rust_transcript_rows(agent_dir):
        is_root = sess == root_id
        for e in entries:
            t = e.get("type")
            if t == "message":
                msg = e.get("message") or {}
                if not is_root and msg.get("role") == "assistant" and msg.get("usage"):
                    add_child(m, rust_usage(msg["usage"]))
                continue
            if t == "compaction" and is_root:
                m["compactions"] += 1
            data = e.get("data") if isinstance(e.get("data"), dict) else {}
            usage = e.get("usage") or data.get("usage")
            if t not in ("session", "model_change", "thinking_level_change", "service_tier_change",
                         "custom_message", "tool_started", "session_info"):
                k = "seen:" + str(t) + ("" if t != "custom" else ":" + str(e.get("customType")))
                m["billed_rows"][k] = m["billed_rows"].get(k, 0) + 1
            if t in ("compaction", "branch_summary") or (t == "custom" and e.get("customType") == "model_usage"):
                if isinstance(usage, dict) and "input" in usage:
                    add_child(m, rust_usage(usage))
                    m["billed_rows"][t] = m["billed_rows"].get(t, 0) + 1


SUBAGENT_RE = re.compile(r"rlm-(spawn|query|hypotheses)")


def rust_metrics(stdout_path, agent_dir=None):
    m = empty_metrics()
    reported = 0.0
    root_id = None
    try:
        lines = open(stdout_path, errors="replace").read().splitlines()
    except OSError:
        return m
    for line in lines:
        try:
            e = json.loads(line)
        except ValueError:
            continue
        if e.get("type") == "session" and root_id is None:
            root_id = e.get("id")
        if e.get("type") != "message_end":
            continue
        msg = e.get("message") or {}
        role = msg.get("role")
        if role == "assistant":
            m["turns"] += 1
            u = msg.get("usage") or {}
            m["peak_context"] = max(m["peak_context"], u.get("input", 0) + u.get("cacheRead", 0) + u.get("cacheWrite", 0))
            m["input"] += u.get("input", 0)
            m["output"] += u.get("output", 0)
            m["cache_read"] += u.get("cacheRead", 0)
            m["cache_write"] += u.get("cacheWrite", 0)
            reported += (u.get("cost") or {}).get("total", 0) or 0
            sr = msg.get("stopReason")
            m["stop_reasons"][sr] = m["stop_reasons"].get(sr, 0) + 1
            if msg.get("errorMessage"):
                m["provider_errors"].append(str(msg["errorMessage"])[:200])
            texts = []
            for b in msg.get("content") or []:
                if b.get("type") == "toolCall":
                    m["tool_calls"] += 1
                    n = b.get("name", "?")
                    m["tool_names"][n] = m["tool_names"].get(n, 0) + 1
                    if SUBAGENT_RE.search(json.dumps(b.get("arguments", ""))):
                        m["subagent_calls"] += 1
                elif b.get("type") == "text":
                    texts.append(b.get("text", ""))
            if texts:
                m["answer"] = "".join(texts)
        elif role == "toolResult" and msg.get("isError"):
            m["tool_errors"] += 1
    m["reported_cost"] = reported
    rust_transcripts(m, agent_dir, root_id)
    return m


def port_metrics(log_path, stdout_path=None, stderr_path=None):
    m = empty_metrics()
    reported = None
    try:
        entries = JDN(open(log_path, errors="replace").read()).all()
    except (OSError, IndexError, ValueError):
        entries = []
    for ent in entries:
        if isinstance(ent, list) and ent and ent[0] == ":hide":
            m["hidden"] += 1
        if not (isinstance(ent, list) and ent and ent[0] == ":entry" and len(ent) >= 3):
            continue
        msg = ent[2] if isinstance(ent[2], dict) else {}
        meta = ent[3] if len(ent) > 3 and isinstance(ent[3], dict) else {}
        role = kw(msg.get("role"))
        if role == "assistant":
            m["turns"] += 1
            u = meta.get("usage") or {}
            m["input"] += u.get("input", 0) or 0
            m["output"] += u.get("output", 0) or 0
            m["cache_read"] += u.get("cache-read", 0) or 0
            m["cache_write"] += u.get("cache-write", 0) or 0
            m["peak_context"] = max(m["peak_context"], (u.get("input", 0) or 0) + (u.get("cache-read", 0) or 0)
                                    + (u.get("cache-write", 0) or 0))
            c = u.get("cost")
            if isinstance(c, dict) and isinstance(c.get("total"), (int, float)):
                reported = (reported or 0) + c["total"]
            sr = kw(msg.get("stop"))
            m["stop_reasons"][sr] = m["stop_reasons"].get(sr, 0) + 1
            if meta.get("error") or msg.get("error"):
                m["provider_errors"].append(str(meta.get("error") or msg.get("error"))[:200])
            texts = []
            for b in msg.get("content") or []:
                if not isinstance(b, dict):
                    continue
                t = kw(b.get("type"))
                if t in ("tool-call", "tool_call", "toolCall"):
                    m["tool_calls"] += 1
                    n = b.get("name", "?")
                    m["tool_names"][n] = m["tool_names"].get(n, 0) + 1
                    if SUBAGENT_RE.search(json.dumps(b.get("arguments", b.get("args", "")), default=str)):
                        m["subagent_calls"] += 1
                elif t == "text":
                    texts.append(b.get("text", ""))
            if texts:
                m["answer"] = "".join(texts)
        elif role in ("tool", "tool-result", "toolResult"):
            if msg.get("error") or msg.get("is-error"):
                m["tool_errors"] += 1
    m["reported_cost"] = reported
    if not m["answer"] and stdout_path and os.path.exists(stdout_path):
        m["answer"] = open(stdout_path, errors="replace").read()
    if stderr_path:
        port_children(m, stderr_path)
    return m


SUMMARY_RE = re.compile(r"^\[(\w+); tokens in (\d+) out (\d+) cache (\d+)/(\d+)(?:; cost \$([\d.]+))?\]$", re.M)


def port_children(m, stderr_path):
    """The port's subagents' usage is not in the root's log (each child keeps its own session
    under sessions/<name>.children/); it is billed to the parent's turn results
    (agent/assembly.janet `bill`, open-agent's run), which `run` prints as one summary line
    per turn and one for the settle. Their sum beyond the root's own log is the children's,
    and their cost is the port's own figure (the root log's costs alone omit the children)."""
    try:
        text = open(stderr_path, errors="replace").read()
    except OSError:
        return
    tot = {"input": 0, "output": 0, "cache_read": 0, "cache_write": 0}
    found = False
    cost = None
    for st, i, o, r, w, c in SUMMARY_RE.findall(text):
        found = True
        if c:
            cost = (cost or 0) + float(c)
        tot["input"] += int(i)
        tot["output"] += int(o)
        tot["cache_read"] += int(r)
        tot["cache_write"] += int(w)
    if not found:
        return
    if cost is not None:
        m["reported_cost"] = cost
    extra = {k: max(0, tot[k] - m[k]) for k in tot}
    if any(extra.values()):
        for k in tot:
            m[k] += extra[k]
            m["child"][k] += extra[k]


def cost_of(m):
    return (m["input"] * PRICE["input"] + m["output"] * PRICE["output"] + m["cache_read"] * PRICE["cache_read"]
            + m["cache_write"] * PRICE["cache_write"]) / 1e6


# ---------------------------------------------------------------- running

def parse_time_v(path):
    r = {}
    try:
        for line in open(path):
            line = line.strip()
            if line.startswith("Maximum resident set size"):
                r["rss_kb"] = int(line.rsplit(":", 1)[1])
            elif line.startswith("User time"):
                r["user_s"] = float(line.rsplit(":", 1)[1])
            elif line.startswith("System time"):
                r["sys_s"] = float(line.rsplit(":", 1)[1])
            elif line.startswith("Exit status"):
                r["exit"] = int(line.rsplit(":", 1)[1])
    except OSError:
        pass
    r["cpu_s"] = r.get("user_s", 0) + r.get("sys_s", 0)
    return r


def find_time(given):
    if given:
        return given
    out = subprocess.run(["nix-shell", "-p", "time", "--run", "type -P time"], capture_output=True, text=True)
    path = out.stdout.strip().splitlines()[-1] if out.stdout.strip() else ""
    if not path:
        sys.exit("GNU time not found; pass --time")
    return path


def child_env(home, key, effort):
    env = {"PATH": os.environ["PATH"], "HOME": home, "TMPDIR": os.path.join(home, "tmp"), "LANG": "C.UTF-8",
           "TERM": "dumb", "DO_NOT_TRACK": "1", "PRIME_AGENT_TELEMETRY": "0", "PI_OFFLINE": "1",
           "ANTHROPIC_API_KEY": key}
    for v in ("SSL_CERT_FILE", "NIX_SSL_CERT_FILE", "LOCALE_ARCHIVE", "TZDIR"):
        if os.environ.get(v):
            env[v] = os.environ[v]
    os.makedirs(env["TMPDIR"], exist_ok=True)
    return env


def mcp_servers(base):
    """The mcp-prices fixture, as both agents take it (Rust: settings.json mcpServers; the
    port: PRIME_DATA/mcp.json {"mcpServers": ...}, the same shape). It logs its calls to
    base/mcp-calls.jsonl for the verifier."""
    return {"catalog": {"type": "stdio", "command": sys.executable,
                        "args": ["-I", os.path.join(REAL, "mcp-prices", "server.py"), "--log",
                                 os.path.join(base, "mcp-calls.jsonl")]}}


def rust_cmd(args, ws, home, prompt, task, base):
    agent_dir = os.path.join(home, "agent")
    os.makedirs(agent_dir, exist_ok=True)
    settings = {"defaultProvider": "anthropic", "defaultModel": MODEL, "telemetry": {"enabled": False}}
    if task.get("mcp"):
        settings["mcpServers"] = mcp_servers(base)
    if task.get("context") == TIGHT_CONTEXT:
        settings["compaction"] = dict(RUST_TIGHT_COMPACTION)
    with open(os.path.join(agent_dir, "settings.json"), "w") as f:
        json.dump(settings, f)
    # The harder tasks keep Rust's session files (in the run's own agent dir): its subagents'
    # and compactions' usage is only recorded there.
    session = [] if task.get("session") else ["--no-session"]
    return ([args.rust, "--mode", "json", "--provider", "anthropic", "--model", MODEL, "--thinking", args.effort,
             *session, "--offline", "--no-skills", "--no-context-files", "--cwd", ws, "-p", prompt],
            {"PRIME_AGENT_CODING_AGENT_DIR": agent_dir})


def port_cmd(args, ws, home, prompt, task, base):
    data = os.path.join(home, "prime")
    os.makedirs(data, exist_ok=True)
    if task.get("mcp"):
        with open(os.path.join(data, "mcp.json"), "w") as f:
            json.dump({"mcpServers": mcp_servers(base)}, f)
    return ([args.port, "run", "--provider", "anthropic", "--model", MODEL, "--thinking", args.effort,
             "--steps", str(STEPS), "--context-budget", str(task.get("context", CONTEXT_BUDGET)),
             "--session", "bench", prompt],
            {"PRIME_DATA": data, "PRIME_ROOT": args.port_root})


class Ledger:
    def __init__(self, cap):
        self.cap, self.spent, self.lock = cap, 0.0, threading.Lock()


def live_metrics(agent, base):
    if agent == "rust":
        return rust_metrics(os.path.join(base, "stdout"), os.path.join(base, "home", "agent"))
    return port_metrics(os.path.join(base, "home", "prime", "sessions", "bench.jdn"), None,
                        os.path.join(base, "stderr"))


def run_one(args, key, ledger, agent, task_name, rep, label=None, run_cap=None):
    task = TASKS[task_name]
    run_id = f"{label or agent}-{task_name}-{rep}"
    base = os.path.join(args.out, "runs", run_id)
    shutil.rmtree(base, ignore_errors=True)
    ws, home = os.path.join(base, "ws"), os.path.join(base, "home")
    os.makedirs(base)
    task["make"](ws)
    before = sha_tree(ws)
    env = child_env(home, key, args.effort)
    cmd, extra = (rust_cmd if agent == "rust" else port_cmd)(args, ws, home, task["prompt"], task, base)
    env.update(extra)
    tv = os.path.join(base, "time.txt")
    t0 = time.time()
    p = subprocess.Popen([args.time, "-v", "-o", tv] + cmd, cwd=ws, env=env, stdin=subprocess.DEVNULL,
                         stdout=open(os.path.join(base, "stdout"), "w"), stderr=open(os.path.join(base, "stderr"), "w"),
                         start_new_session=True)
    killed = []
    finished = threading.Event()

    def watchdog():  # the main thread blocks in waitpid, so wall times are exact
        while not finished.wait(2):
            if time.time() - t0 > args.timeout:
                killed.append("timeout")
            else:
                try:
                    live = cost_of(live_metrics(agent, base))
                except Exception:  # a half-written file: try again next tick
                    continue
                if run_cap is not None and live > run_cap:
                    killed.append(f"run cost ${live:.2f} over its cap ${run_cap:.2f}")
            if killed:
                try:
                    os.killpg(p.pid, 9)
                except OSError:
                    pass
                return
    w = threading.Thread(target=watchdog, daemon=True)
    w.start()
    p.wait()
    t1 = time.time()
    finished.set()
    w.join()
    killed = killed[0] if killed else None
    problems = []
    try:
        m = live_metrics(agent, base) if agent == "rust" else port_metrics(
            os.path.join(home, "prime", "sessions", "bench.jdn"), os.path.join(base, "stdout"),
            os.path.join(base, "stderr"))
    except Exception as err:  # still record the run (its root usage at least)
        problems.append(f"metrics error: {type(err).__name__}: {err}")
        m = rust_metrics(os.path.join(base, "stdout")) if agent == "rust" else port_metrics(
            os.path.join(home, "prime", "sessions", "bench.jdn"), os.path.join(base, "stdout"))
    try:
        problems += task["check"](ws, m["answer"], before, **({"base": base} if task.get("mcp") else {}))
    except Exception as err:  # a verification crash is a failed run, not a harness failure
        problems.append(f"verification error: {type(err).__name__}: {err}")
    if killed:
        problems.append(f"killed: {killed}")
    if m["turns"] == 0:
        problems.append("no model turn")
    if m["turns"] > STEPS:
        problems.append(f"over the step budget ({m['turns']} > {STEPS})")
    if m["provider_errors"]:
        problems.append(f"provider errors: {m['provider_errors'][:2]}")
    if agent == "port" and p.returncode not in (0, None) and not killed:
        problems.append(f"exit {p.returncode}")
    tvr = parse_time_v(tv)
    cost = cost_of(m)
    with ledger.lock:
        ledger.spent += cost
    r = {"agent": label or agent, "kind": agent, "task": task_name, "rep": rep, "ok": not problems, "problems": problems,
         "wall_s": round(t1 - t0, 3), "exit": p.returncode, "cost_usd": round(cost, 5),
         "reported_cost_usd": None if m["reported_cost"] is None else round(m["reported_cost"], 5),
         **{k: m[k] for k in ("turns", "input", "output", "cache_read", "cache_write", "tool_calls", "tool_errors",
                              "tool_names", "stop_reasons", "provider_errors", "subagent_calls", "peak_context",
                              "compactions", "hidden", "child", "billed_rows")},
         "child_cost_usd": round(cost_of(m["child"]), 5),
         "answer_tail": (m["answer"] or "")[-300:], "rss_kb": tvr.get("rss_kb"), "cpu_s": tvr.get("cpu_s")}
    return r


# ---------------------------------------------------------------- report

def med(xs):
    xs = [x for x in xs if x is not None]
    return statistics.median(xs) if xs else None


def fmt(x, nd=2):
    if x is None:
        return "-"
    if isinstance(x, float):
        return f"{x:.{nd}f}"
    return str(x)


def summarize(runs, args, ledger, notes):
    agents = [a for a in ("rust", "port") if any(r["agent"] == a for r in runs if r.get("phase") == "matrix")]
    mx = [r for r in runs if r.get("phase") == "matrix"]
    lines = ["# Real-model benchmark", "",
             f"model `{MODEL}` (Anthropic API), thinking adaptive, effort `{args.effort}`; steps budget {STEPS}; "
             f"context budget {CONTEXT_BUDGET}; reps {args.reps}; cap ${args.cap_usd:.2f}; "
             f"spent ${ledger.spent:.2f} (all phases)", ""]
    lines += ["## Per task (medians over reps; cost is the sum over reps)", "",
              "| task | agent | ok | wall s | turns | tool calls | tool errors | input tok | output tok | cache read tok "
              "| cache write tok | cost $ (sum) | RSS MB | CPU s |",
              "|---|---|---|---|---|---|---|---|---|---|---|---|---|---|"]
    for t in ALL_ORDER:
        for a in agents:
            rs = [r for r in mx if r["task"] == t and r["agent"] == a]
            if not rs:
                continue
            lines.append("| " + " | ".join([
                t, a, f"{sum(r['ok'] for r in rs)}/{len(rs)}", fmt(med([r["wall_s"] for r in rs]), 1),
                fmt(med([r["turns"] for r in rs]), 1), fmt(med([r["tool_calls"] for r in rs]), 1),
                str(sum(r["tool_errors"] for r in rs)),
                fmt(med([r["input"] for r in rs]), 0), fmt(med([r["output"] for r in rs]), 0),
                fmt(med([r["cache_read"] for r in rs]), 0), fmt(med([r["cache_write"] for r in rs]), 0),
                f"{sum(r['cost_usd'] for r in rs):.3f}",
                fmt(med([(r["rss_kb"] or 0) / 1024 for r in rs]), 0), fmt(med([r["cpu_s"] for r in rs]), 2)]) + " |")
    hard = [t for t in HARD_ORDER if any(r["task"] == t for r in mx)]
    if hard:
        lines += ["", "## Harder tasks: subagents, context, MCP (per run, in rep order)", "",
                  "| task | agent | subagent calls | child/side turns | child/side cost $ | peak context tok "
                  "| Rust compactions / port hidden results |", "|---|---|---|---|---|---|---|"]
        for t in hard:
            for a in agents:
                rs = sorted((r for r in mx if r["task"] == t and r["agent"] == a), key=lambda r: r["rep"])
                if not rs:
                    continue
                lines.append("| " + " | ".join([
                    t, a, " ".join(str(r.get("subagent_calls", 0)) for r in rs),
                    " ".join(str((r.get("child") or {}).get("turns", 0)) for r in rs),
                    " ".join(f"{r.get('child_cost_usd', 0):.3f}" for r in rs),
                    " ".join(str(r.get("peak_context", 0)) for r in rs),
                    # Rust: compaction rows in any of its transcripts (root or children); port: [:hide] records
                    " ".join(str((r.get("billed_rows") or {}).get("seen:compaction", 0) if a == "rust"
                                 else r.get("hidden", 0)) for r in rs)]) + " |")
    lines += ["", "## Totals per agent", "",
              "| agent | runs | ok | success | wall s (sum) | turns (sum) | tool calls (sum) | tool errors | output tok (sum) "
              "| cost $ (sum) | cost $ / run (mean) | cost $ / success |", "|---|---|---|---|---|---|---|---|---|---|---|---|"]
    for a in agents:
        rs = [r for r in mx if r["agent"] == a]
        ok = sum(r["ok"] for r in rs)
        cost = sum(r["cost_usd"] for r in rs)
        lines.append(f"| {a} | {len(rs)} | {ok} | {100 * ok / len(rs):.0f}% | {sum(r['wall_s'] for r in rs):.0f} | "
                     f"{sum(r['turns'] for r in rs)} | {sum(r['tool_calls'] for r in rs)} | "
                     f"{sum(r['tool_errors'] for r in rs)} | {sum(r['output'] for r in rs)} | {cost:.2f} | "
                     f"{cost / len(rs):.3f} | {(cost / ok) if ok else float('nan'):.3f} |")
    xc = [r for r in runs if r.get("reported_cost_usd") is not None]
    if xc:
        lines += ["", "## Cost cross-check (each agent's own figure vs catalog pricing of its reported usage)", "",
                  "| agent | runs | harness $ | agent-reported $ |", "|---|---|---|---|"]
        for a in ("rust", "port"):
            rs = [r for r in xc if r["agent"] == a]
            if rs:
                lines.append(f"| {a} | {len(rs)} | {sum(r['cost_usd'] for r in rs):.4f} | "
                             f"{sum(r['reported_cost_usd'] for r in rs):.4f} |")
    probs = [f"- {r['agent']} {r['task']} #{r['rep']} ({r.get('phase')}): {'; '.join(r['problems'])}"
             for r in runs if r["problems"]]
    if probs:
        lines += ["", "## Failures", ""] + probs
    if notes:
        lines += ["", "## Harness notes", ""] + [f"- {n}" for n in notes]
    return "\n".join(lines) + "\n"


def write(args, runs, ledger, notes):
    with open(os.path.join(args.out, "results.json"), "w") as f:
        json.dump({"model": MODEL, "effort": args.effort, "steps": STEPS, "context_budget": CONTEXT_BUDGET,
                   "price_per_mtok": PRICE, "cap_usd": args.cap_usd, "spent_usd": round(ledger.spent, 4),
                   "runs": runs, "notes": notes}, f, indent=1)
    with open(os.path.join(args.out, "summary.md"), "w") as f:
        f.write(summarize(runs, args, ledger, notes))


# ---------------------------------------------------------------- leak scan

def leak_scan(paths, key):
    needles = [key.encode(), key[:20].encode()]
    hits = []
    for root in paths:
        if os.path.isfile(root):
            files = [root]
        else:
            files = [os.path.join(d, f) for d, _, fs in os.walk(root) for f in fs]
        for p in files:
            try:
                if os.path.islink(p) or not os.path.isfile(p):
                    continue
                with open(p, "rb") as fh:
                    data = fh.read()
            except OSError:
                continue
            if any(n in data for n in needles):
                hits.append(p)
    return hits


# ---------------------------------------------------------------- main

def estimate(runs, agent, task):
    """Projected cost of the next (agent, task) run: the largest seen for that pair, else 1.5x
    the agent's mean so far, else $1."""
    same = [r["cost_usd"] for r in runs if r["agent"] == agent and r["task"] == task]
    if same:
        return max(same)
    mine = [r["cost_usd"] for r in runs if r["agent"] == agent and r["task"] != "hello"]
    guess = 1.5 * statistics.mean(mine) if mine else 1.0
    return max(guess, 2.0) if task in HARD else guess


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--rust", required=True)
    ap.add_argument("--port", required=True)
    ap.add_argument("--port-root", default=PORT_ROOT, help="the port's agent/ modules (PRIME_ROOT)")
    ap.add_argument("--agents", default="rust,port", help="which agents to run")
    ap.add_argument("--key-file", default="/tmp/secrets/anthropic.key")
    ap.add_argument("--reps", type=int, default=3)
    ap.add_argument("--tasks", default=",".join(TASK_ORDER))
    ap.add_argument("--effort", default="medium")
    ap.add_argument("--cap-usd", type=float, default=40.0)
    ap.add_argument("--run-cap-usd", type=float, default=4.0, help="watchdog: kill one run above this")
    ap.add_argument("--smoke-only", action="store_true")
    ap.add_argument("--skip-smoke", action="store_true")
    ap.add_argument("--concurrency", type=int, default=0, help="N parallel runs of --conc-task per agent at the end")
    ap.add_argument("--conc-task", default="fx-multi")
    ap.add_argument("--out", default="/tmp/bench-real")
    ap.add_argument("--time")
    ap.add_argument("--timeout", type=int, default=900)
    ap.add_argument("--selftest", action="store_true", help="check the verifiers on the pristine and reference "
                                                             "workspaces of the harder tasks (no model)")
    args = ap.parse_args()
    if args.tasks == "hard":
        args.tasks = ",".join(HARD_ORDER)
    if args.selftest:
        return selftest()
    args.time = find_time(args.time)
    with open(args.key_file) as f:
        key = f.read().strip()
    if not key:
        sys.exit("empty key file")
    os.makedirs(args.out, exist_ok=True)
    ledger = Ledger(args.cap_usd)
    runs, notes = [], []
    rpath = os.path.join(args.out, "results.json")
    if os.path.exists(rpath):  # resume: keep earlier runs and their spend
        old = json.load(open(rpath))
        runs, notes = old["runs"], old.get("notes", [])
        ledger.spent = sum(r["cost_usd"] for r in runs)
        print(f"resuming: {len(runs)} earlier runs, ${ledger.spent:.2f} spent", flush=True)
    done = {(r["agent"], r["task"], r["rep"], r.get("phase")) for r in runs}
    tasks = [t for t in args.tasks.split(",") if t]
    agents = [a for a in args.agents.split(",") if a in ("rust", "port")]
    stop = False

    def go(agent, task, rep, phase):
        nonlocal stop
        if (agent, task, rep, phase) in done or stop:
            return
        est = estimate(runs, agent, task)
        if ledger.spent + est > args.cap_usd:
            notes.append(f"stopped before {agent} {task} #{rep} ({phase}): spent ${ledger.spent:.2f} + projected "
                         f"${est:.2f} would exceed the ${args.cap_usd:.2f} cap")
            print(notes[-1], flush=True)
            stop = True
            return
        run_cap = min(args.run_cap_usd, args.cap_usd - ledger.spent)
        r = run_one(args, key, ledger, agent, task, rep, run_cap=run_cap)
        r["phase"] = phase
        runs.append(r)
        print(f"[{phase}] {agent:4} {task:9} #{rep}: ok={r['ok']} {r['wall_s']:.0f}s turns={r['turns']} "
              f"tools={r['tool_calls']} out={r['output']} ${r['cost_usd']:.3f} (spent ${ledger.spent:.2f}) "
              f"{'; '.join(r['problems'])[:200]}", flush=True)
        write(args, runs, ledger, notes)

    try:
        if not args.skip_smoke:
            for agent in agents:
                go(agent, "hello", 0, "smoke")
            smoke = [r for r in runs if r.get("phase") == "smoke"]
            if not all(r["ok"] for r in smoke):
                notes.append("smoke run failed; the matrix was not started")
                print(notes[-1], flush=True)
                return finish(args, runs, ledger, notes, key)
        if args.smoke_only:
            return finish(args, runs, ledger, notes, key)
        for rep in range(args.reps):
            if rep > 0:
                rep_cost = sum(estimate(runs, a, t) for t in tasks for a in agents)
                remaining = args.reps - rep
                proj = ledger.spent + rep_cost * remaining
                msg = (f"before rep {rep}: spent ${ledger.spent:.2f}, projected ${rep_cost:.2f}/rep, "
                       f"total projection ${proj:.2f} for {remaining} more rep(s)")
                print(msg, flush=True)
                notes.append(msg)
                if ledger.spent + rep_cost > args.cap_usd:
                    notes.append(f"stopped before rep {rep}: one more rep would exceed the cap")
                    break
            for i, t in enumerate(tasks):
                order = agents if (rep + i) % 2 == 0 else agents[::-1]
                for a in order:
                    go(a, t, rep, "matrix")
                if stop:
                    break
            if stop:
                break
        if args.concurrency > 0 and not stop:
            concurrency(args, key, ledger, runs, notes)
    finally:
        write(args, runs, ledger, notes)
    return finish(args, runs, ledger, notes, key)


def selftest():
    """Each harder task's verifier must fail its pristine workspace and pass a reference solution."""
    def solve(name, ws, base):
        ref = os.path.join(REAL, name, "reference")
        if os.path.isdir(ref):
            shutil.copytree(ref, ws, dirs_exist_ok=True)
        if name == "mcp-prices":
            prices, total = mcp_prices()
            with open(os.path.join(ws, "prices.json"), "w") as f:
                json.dump(prices, f)
            with open(os.path.join(base, "mcp-calls.jsonl"), "w") as f:
                f.writelines(json.dumps({"tool": "price_lookup", "sku": k, "ok": True}) + "\n" for k in prices)
            return f"done\nANSWER: {total}"
        if name == "context-rules":
            sys.path.insert(0, os.path.join(REAL, "context-rules"))
            import gen  # noqa: E402
            sys.path.pop(0)
            saved = dict(gen.BROKEN)
            gen.BROKEN.clear()
            try:
                gen.write_rules(os.path.join(ws, "ledger", "rules.py"), gen.spec_rows())
            finally:
                gen.BROKEN.update(saved)
        if name == "codebase-qa":
            return "ANSWER: 151616 pa-core/src/session_engine/compaction.rs:compaction_threshold"
        return "ANSWER: none"
    bad = 0
    for name in HARD_ORDER:
        task = TASKS[name]
        for mode in ("pristine", "reference"):
            tmp = tempfile.mkdtemp(prefix="selftest-")
            try:
                ws = os.path.join(tmp, "ws")
                task["make"](ws)
                before = sha_tree(ws)
                answer = solve(name, ws, tmp) if mode == "reference" else "ANSWER: 0 x:y"
                extra = {"base": tmp} if task.get("mcp") else {}
                problems = task["check"](ws, answer, before, **extra)
            finally:
                shutil.rmtree(tmp, ignore_errors=True)
            ok = (not problems) == (mode == "reference")
            bad += not ok
            print(f"{'ok ' if ok else 'BAD'} {name:14} {mode:9} {'; '.join(problems)[:150]}", flush=True)
    return 1 if bad else 0


def concurrency(args, key, ledger, runs, notes):
    """N parallel `run`s of one task per agent (each its own workspace and home)."""
    n, t = args.concurrency, args.conc_task
    for agent in [a for a in args.agents.split(",") if a in ("rust", "port")]:
        est = n * estimate(runs, agent, t)
        if ledger.spent + est > args.cap_usd:
            notes.append(f"concurrency {agent} skipped: projected ${est:.2f} over the cap")
            continue
        results = [None] * n
        t0 = time.time()

        def one(i):
            results[i] = run_one(args, key, ledger, agent, t, i, label=f"{agent}-conc",
                                 run_cap=args.run_cap_usd)
        th = [threading.Thread(target=one, args=(i,)) for i in range(n)]
        for x in th:
            x.start()
        for x in th:
            x.join()
        wall = time.time() - t0
        for r in results:
            r["phase"] = "concurrency"
            r["agent"] = agent
            r["conc_wall_s"] = round(wall, 2)
            runs.append(r)
        notes.append(f"concurrency {agent}: {n} x {t} in parallel, wall {wall:.1f}s, "
                     f"{sum(r['ok'] for r in results)}/{n} ok, ${sum(r['cost_usd'] for r in results):.2f}, "
                     f"sum RSS {sum((r['rss_kb'] or 0) for r in results) / 1024:.0f} MB, "
                     f"CPU {sum(r['cpu_s'] or 0 for r in results):.1f}s")
        print(notes[-1], flush=True)
        write(args, runs, ledger, notes)


def finish(args, runs, ledger, notes, key):
    write(args, runs, ledger, notes)
    hits = leak_scan([args.out, os.path.join(PORT_ROOT, "bench")], key)
    if hits:
        print("KEY LEAK: the API key (or its first 20 characters) was found in:", file=sys.stderr)
        for h in hits:
            print("  " + h, file=sys.stderr)
        return 3
    print(f"key-leak scan: clean ({args.out}, {os.path.join(PORT_ROOT, 'bench')})", flush=True)
    print(open(os.path.join(args.out, "summary.md")).read())
    return 0


if __name__ == "__main__":
    sys.exit(main())
