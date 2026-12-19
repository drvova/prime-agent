"""End-to-end benchmark: the Rust prime-agent against the Odin + Janet port.

    python3 -I odin-port/bench/run.py --rust /path/prime-agent \
        --port port-debug=/path/prime-odin [--port port-speed=/path/prime-odin-speed] \
        [--reps 5] [--concurrency 4] [--out /tmp/bench-run] [--time /path/to/gnu-time]

Builds nothing. Starts the scripted model server (model_server.py) on loopback, runs every
task (tasks.py) --reps times per agent in a fresh fixture workspace and a fresh, isolated
home/data directory, then a concurrency scenario. No real provider is reachable: each run
gets a minimal environment (no provider keys) whose only model is the local server.

Per run: wall time, model turns, request bytes and scripted tokens (server side), the
client-side gap between a model reply and the next request (tool execution plus request
building), startup (spawn to first model request), peak RSS and CPU (GNU time -v), and
correctness (every tool result carries the expected text, the answer arrived, and the
workspace ends in the expected state). The port's budgets are derived from the Rust runs
of the same task (see budgets()). Writes OUT/results.json and OUT/summary.md.
"""
import argparse
import json
import math
import os
import shutil
import signal
import socket
import statistics
import subprocess
import sys
import threading
import time

HERE = os.path.dirname(os.path.abspath(__file__))
sys.dont_write_bytecode = True
sys.path.insert(0, HERE)
from tasks import TASKS, TASK_ORDER, make_fixture  # noqa: E402

PORT_ROOT = os.path.dirname(HERE)  # odin-port/: the port's agent/ modules
MODEL = "bench"


# ---------------------------------------------------------------- helpers

def free_port():
    s = socket.socket()
    s.bind(("127.0.0.1", 0))
    p = s.getsockname()[1]
    s.close()
    return p


def find_time(given):
    if given:
        return given
    for c in ["/usr/bin/time"]:
        if os.path.exists(c):
            return c
    out = subprocess.run(["nix-shell", "-p", "time", "--run", "type -P time"], capture_output=True, text=True)
    path = out.stdout.strip().splitlines()[-1] if out.stdout.strip() else ""
    if not path:
        sys.exit("GNU time not found; pass --time")
    return path


def parse_time_v(path):
    r = {}
    try:
        with open(path) as f:
            for line in f:
                line = line.strip()
                if line.startswith("Maximum resident set size"):
                    r["rss_kb"] = int(line.rsplit(":", 1)[1])
                elif line.startswith("User time"):
                    r["user_s"] = float(line.rsplit(":", 1)[1])
                elif line.startswith("System time"):
                    r["sys_s"] = float(line.rsplit(":", 1)[1])
    except OSError:
        pass
    r["cpu_s"] = r.get("user_s", 0) + r.get("sys_s", 0)
    return r


def pct(xs, p):
    xs = sorted(xs)
    if not xs:
        return None
    k = (len(xs) - 1) * p
    lo, hi = math.floor(k), math.ceil(k)
    return xs[lo] + (xs[hi] - xs[lo]) * (k - lo)


def wait_exact(p, timeout):
    """Blocks in waitpid (Popen.wait with a timeout polls in steps of up to 50 ms, which
    would quantize the wall times); a timer kills a run that outlives the timeout."""
    timer = threading.Timer(timeout, p.kill)
    timer.start()
    try:
        return p.wait()
    finally:
        timer.cancel()


def med(xs):
    return statistics.median(xs) if xs else None


class Server:
    def __init__(self, out, latency_ms=0):
        self.port = free_port()
        self.log = os.path.join(out, f"server-{self.port}.jsonl")
        self.proc = subprocess.Popen([sys.executable, "-I", os.path.join(HERE, "model_server.py"),
                                      str(self.port), self.log, str(latency_ms)],
                                     stderr=open(self.log + ".err", "w"))
        for _ in range(100):
            try:
                socket.create_connection(("127.0.0.1", self.port), 0.2).close()
                return
            except OSError:
                time.sleep(0.05)
        sys.exit("model server did not start")

    def records(self, run_id):
        out = []
        with open(self.log) as f:
            for line in f:
                r = json.loads(line)
                if r.get("run") == run_id:
                    out.append(r)
        return sorted(out, key=lambda r: r["t_recv"])

    def stop(self):
        self.proc.terminate()
        self.proc.wait()


# ---------------------------------------------------------------- agents

def base_env(home):
    return {"PATH": os.environ.get("PATH", "/usr/bin:/bin"), "HOME": home, "TMPDIR": "/tmp",
            "LANG": "C.UTF-8", "BENCH_KEY": "bench-local-dummy", "DO_NOT_TRACK": "1",
            "PI_OFFLINE": "1", "PRIME_AGENT_TELEMETRY": "0", "TERM": "dumb"}


def rust_setup(home, server):
    agent_dir = os.path.join(home, "agent")
    os.makedirs(agent_dir, exist_ok=True)
    with open(os.path.join(agent_dir, "models.json"), "w") as f:
        json.dump({"providers": {"bench": {
            "baseUrl": f"http://127.0.0.1:{server.port}/v1", "apiKey": "BENCH_KEY", "api": "openai-completions",
            "models": [{"id": MODEL, "contextWindow": 131072, "maxTokens": 8192, "reasoning": False}]}}}, f)
    with open(os.path.join(agent_dir, "settings.json"), "w") as f:
        json.dump({"defaultProvider": "bench", "defaultModel": MODEL, "telemetry": {"enabled": False}}, f)
    env = base_env(home)
    env["PRIME_AGENT_CODING_AGENT_DIR"] = agent_dir
    return env


def rust_cmd(binary, ws, prompt):
    return [binary, "--mode", "json", "--provider", "bench", "--model", MODEL, "--no-session", "--offline",
            "--no-skills", "--no-context-files", "--cwd", ws, "-p", prompt]


def port_setup(home, server):
    data = os.path.join(home, "prime")
    os.makedirs(data, exist_ok=True)
    with open(os.path.join(data, "providers.jdn"), "w") as f:
        f.write('[{:id :bench :protocol :openai-chat :endpoint "http://127.0.0.1:%d/v1" :credential "BENCH_KEY" '
                ':models {"%s" {:context 131072 :max-output 8192 :reasoning false}}}]\n' % (server.port, MODEL))
    env = base_env(home)
    env.update({"PRIME_DATA": data, "PRIME_ROOT": PORT_ROOT,
                "PRIME_CREDENTIAL_BINDINGS": f"BENCH_KEY=http://127.0.0.1:{server.port}"})
    return env


def port_cmd(binary, prompt, steps, session="bench"):
    return [binary, "run", "--provider", "bench", "--model", MODEL, "--session", session,
            "--steps", str(steps), prompt]


# ---------------------------------------------------------------- one run

def evaluate(task_name, recs, ws):
    task = TASKS[task_name]
    steps = task["steps"]
    problems = []
    if len(recs) != len(steps) + 1:
        problems.append(f"{len(recs)} model turns, expected {len(steps) + 1}")
    for i, s in enumerate(steps):
        if i + 1 < len(recs):
            got = recs[i + 1]["last_tool_result"] or ""
            if s["expect"] not in got:
                problems.append(f"step {i + 1}: expected {s['expect']!r} in {got[:160]!r}")
    if not recs or recs[-1]["finish"] != "stop":
        problems.append("no final answer")
    if not task["check"](ws):
        problems.append("workspace check failed")
    if recs and recs[0]["dialect"] not in ("scheme", "janet"):
        problems.append("unknown dialect")
    return problems


def run_one(args, kind, binary, server, task_name, rep, steps_budget=None, label=None):
    label = label or kind
    run_id = f"{label}-{task_name}-{rep}"
    base = os.path.join(args.out, "runs", run_id)
    shutil.rmtree(base, ignore_errors=True)
    ws, home = os.path.join(base, "ws"), os.path.join(base, "home")
    make_fixture(ws)
    prompt = f"[bench:{task_name}:{run_id}] Do the benchmark task in this workspace."
    if kind == "rust":
        env, cmd = rust_setup(home, server), rust_cmd(binary, ws, prompt)
    else:
        env, cmd = port_setup(home, server), port_cmd(binary, prompt, steps_budget or 24)
    tv = os.path.join(base, "time.txt")
    t0 = time.time()
    p = subprocess.Popen([args.time, "-v", "-o", tv] + cmd, cwd=ws, env=env, stdin=subprocess.DEVNULL,
                         stdout=open(os.path.join(base, "stdout"), "w"),
                         stderr=open(os.path.join(base, "stderr"), "w"))
    wait_exact(p, args.timeout)
    t1 = time.time()
    recs = server.records(run_id)
    problems = evaluate(task_name, recs, ws)
    if p.returncode != 0:
        problems.append(f"exit {p.returncode}")
    gaps = [recs[i + 1]["t_recv"] - recs[i]["t_done"] for i in range(len(recs) - 1)]
    r = {"agent": label, "task": task_name, "rep": rep, "wall_s": t1 - t0, "turns": len(recs),
         "req_bytes": sum(x["body_bytes"] for x in recs),
         "prompt_tokens": sum(x["usage"]["prompt_tokens"] for x in recs),
         "completion_tokens": sum(x["usage"]["completion_tokens"] for x in recs),
         "first_req_bytes": recs[0]["body_bytes"] if recs else None,
         "startup_s": (recs[0]["t_recv"] - t0) if recs else None,
         "shutdown_s": (t1 - recs[-1]["t_done"]) if recs else None,
         "tool_gaps_s": gaps, "ok": not problems, "problems": problems, "steps_budget": steps_budget}
    r.update(parse_time_v(tv))
    return r


# ---------------------------------------------------------------- budgets

def budgets(rust_runs):
    """The port's budget for a task, from the Rust runs of it: 1.5x Rust's median turns
    (at least Rust's + 2), 1.5x its median scripted prompt tokens and request bytes (at
    least 2000 tokens / 8000 bytes), 1.5x its median wall time (at least Rust's + 0.5 s)."""
    turns = med([r["turns"] for r in rust_runs])
    tokens = med([r["prompt_tokens"] for r in rust_runs])
    nbytes = med([r["req_bytes"] for r in rust_runs])
    wall = med([r["wall_s"] for r in rust_runs])
    return {"steps": max(math.ceil(1.5 * turns), int(turns) + 2),
            "prompt_tokens": max(1.5 * tokens, 2000), "req_bytes": max(1.5 * nbytes, 8000),
            "wall_s": max(1.5 * wall, wall + 0.5)}


def over_budget(r, b):
    over = []
    if r["turns"] > b["steps"]:
        over.append("steps")
    if r["prompt_tokens"] > b["prompt_tokens"]:
        over.append("tokens")
    if r["req_bytes"] > b["req_bytes"]:
        over.append("bytes")
    if r["wall_s"] > b["wall_s"]:
        over.append("wall")
    return over


# ---------------------------------------------------------------- concurrency

def concurrency(args, kind, binary, server, n, label, budget_steps):
    task_name = args.conc_task
    base = os.path.join(args.out, "conc", label)
    shutil.rmtree(base, ignore_errors=True)
    os.makedirs(base)
    home = os.path.join(base, "home")
    env = rust_setup(home, server) if kind == "rust" else port_setup(home, server)
    procs, ids, wss = [], [], []
    daemon = None
    if kind == "port-daemon":
        sock = os.path.join(home, "d.sock")
        daemon = subprocess.Popen([args.time, "-v", "-o", os.path.join(base, "daemon-time.txt"), binary, "serve",
                                   "--socket", sock], env=env, stdin=subprocess.DEVNULL,
                                  stdout=subprocess.DEVNULL, stderr=open(os.path.join(base, "daemon.err"), "w"),
                                  start_new_session=True)
        for _ in range(200):
            if os.path.exists(sock):
                break
            time.sleep(0.02)
    t0 = time.time()
    for i in range(n):
        run_id = f"conc-{label}-{i}"
        ws = os.path.join(base, f"ws{i}")
        make_fixture(ws)
        prompt = f"[bench:{task_name}:{run_id}] Do the benchmark task in this workspace."
        if kind == "rust":
            cmd = rust_cmd(binary, ws, prompt)
        elif kind == "port-run":
            cmd = port_cmd(binary, prompt, budget_steps, session=f"c{i}")
        else:
            cmd = [binary, "ask", "--socket", sock, "--provider", "bench", "--model", MODEL,
                   "--session", f"c{i}", "--steps", str(budget_steps), prompt]
        procs.append(subprocess.Popen([args.time, "-v", "-o", os.path.join(base, f"time{i}.txt")] + cmd, cwd=ws,
                                      env=env, stdin=subprocess.DEVNULL, stdout=open(os.path.join(base, f"out{i}"), "w"),
                                      stderr=open(os.path.join(base, f"err{i}"), "w")))
        ids.append(run_id)
        wss.append(ws)
    codes = [wait_exact(p, args.timeout) for p in procs]
    wall = time.time() - t0
    daemon_stats = {}
    if daemon:
        # Stop the daemon itself (time's child), so time still reports on it.
        child = subprocess.run(["pgrep", "-P", str(daemon.pid)], capture_output=True, text=True).stdout.split()
        for pid in child:
            os.kill(int(pid), signal.SIGTERM)
        try:
            daemon.wait(timeout=10)
        except subprocess.TimeoutExpired:
            os.killpg(daemon.pid, signal.SIGKILL)
            daemon.wait()
        daemon_stats = parse_time_v(os.path.join(base, "daemon-time.txt"))
    client = [parse_time_v(os.path.join(base, f"time{i}.txt")) for i in range(n)]
    ok = 0
    problems = []
    for i, run_id in enumerate(ids):
        pr = evaluate(task_name, server.records(run_id), wss[i])
        if codes[i] != 0:
            pr.append(f"exit {codes[i]}")
        ok += not pr
        problems += [f"session {i}: {x}" for x in pr]
    # Overlap: the largest number of this scenario's model requests in flight at once.
    recs = [r for run_id in ids for r in server.records(run_id)]
    events = sorted([(r["t_recv"], 1) for r in recs] + [(r["t_done"], -1) for r in recs])
    cur = peak = 0
    for _, d in events:
        cur += d
        peak = max(peak, cur)
    return {"agent": label, "sessions": n, "wall_s": wall, "ok": ok, "problems": problems[:10],
            "sum_rss_kb": sum(c.get("rss_kb", 0) for c in client) + daemon_stats.get("rss_kb", 0),
            "max_client_rss_kb": max(c.get("rss_kb", 0) for c in client),
            "daemon_rss_kb": daemon_stats.get("rss_kb"),
            "cpu_s": sum(c["cpu_s"] for c in client) + daemon_stats.get("cpu_s", 0),
            "peak_in_flight": peak}


# ---------------------------------------------------------------- report

def fmt(x, nd=2):
    if x is None:
        return "-"
    if isinstance(x, float):
        return f"{x:.{nd}f}"
    return str(x)


def summarize(runs, budget_of, conc, args):
    agents = []
    for r in runs:
        if r["agent"] not in agents:
            agents.append(r["agent"])
    lines = ["# Benchmark run", "", f"reps per task: {args.reps}; concurrency: {args.concurrency} sessions "
             f"of `{args.conc_task}` with {args.conc_latency_ms} ms simulated model latency", ""]
    lines += ["## Per task (median / p90 over reps)", "",
              "| task | agent | ok | wall s | startup s | turns | req KB | prompt tok | tool gap ms med/p90 | RSS MB | CPU s | budget |",
              "|---|---|---|---|---|---|---|---|---|---|---|---|"]
    verdicts = {}
    for t in TASK_ORDER:
        for a in agents:
            rs = [r for r in runs if r["task"] == t and r["agent"] == a]
            if not rs:
                continue
            gaps = [g for r in rs for g in r["tool_gaps_s"]]
            bud = "-"
            if a != "rust" and t in budget_of:
                b = budget_of[t]
                medrun = {k: med([r[k] for r in rs]) for k in ("turns", "prompt_tokens", "req_bytes", "wall_s")}
                over = over_budget(medrun, b)
                runs_over = sum(1 for r in rs if over_budget(r, b))
                passed = not over and all(r["ok"] for r in rs)
                verdicts[(t, a)] = passed
                bud = ("PASS" if passed else "FAIL " + ",".join(over or ["incorrect"])) + f" ({runs_over}/{len(rs)} runs over)"
            lines.append("| " + " | ".join([
                t, a, f"{sum(r['ok'] for r in rs)}/{len(rs)}",
                f"{fmt(med([r['wall_s'] for r in rs]), 3)} / {fmt(pct([r['wall_s'] for r in rs], 0.9), 3)}",
                f"{fmt(med([r['startup_s'] for r in rs if r['startup_s'] is not None]), 3)}",
                fmt(med([r["turns"] for r in rs])),
                fmt(med([r["req_bytes"] for r in rs]) / 1024, 1),
                fmt(med([r["prompt_tokens"] for r in rs])),
                f"{fmt(med(gaps) and med(gaps) * 1000, 1)} / {fmt(pct(gaps, 0.9) and pct(gaps, 0.9) * 1000, 1)}" if gaps else "-",
                fmt(med([r.get("rss_kb", 0) for r in rs]) / 1024, 1),
                fmt(med([r["cpu_s"] for r in rs]), 3), bud]) + " |")
    lines += ["", "## Budgets derived from the Rust runs", "",
              "| task | steps | prompt tokens | request KB | wall s |", "|---|---|---|---|---|"]
    for t in TASK_ORDER:
        if t in budget_of:
            b = budget_of[t]
            lines.append(f"| {t} | {b['steps']} | {b['prompt_tokens']:.0f} | {b['req_bytes'] / 1024:.1f} | {b['wall_s']:.3f} |")
    if conc:
        lines += ["", "## Concurrency", "",
                  "| agent | sessions ok | wall s | peak in-flight model requests | total RSS MB | largest client RSS MB | daemon RSS MB | CPU s |",
                  "|---|---|---|---|---|---|---|---|"]
        for c in conc:
            lines.append(f"| {c['agent']} | {c['ok']}/{c['sessions']} | {c['wall_s']:.3f} | {c['peak_in_flight']} | "
                         f"{c['sum_rss_kb'] / 1024:.1f} | {c['max_client_rss_kb'] / 1024:.1f} | "
                         f"{fmt(c['daemon_rss_kb'] and c['daemon_rss_kb'] / 1024, 1)} | {c['cpu_s']:.2f} |")
    probs = [f"- {r['agent']} {r['task']} #{r['rep']}: {'; '.join(r['problems'])}" for r in runs if r["problems"]]
    probs += [f"- concurrency {c['agent']}: {p}" for c in conc for p in c["problems"]]
    if probs:
        lines += ["", "## Problems", ""] + probs[:60]
    return "\n".join(lines) + "\n", verdicts


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--rust", required=True)
    ap.add_argument("--port", action="append", required=True, help="LABEL=BINARY (repeatable)")
    ap.add_argument("--reps", type=int, default=5)
    ap.add_argument("--tasks", default=",".join(TASK_ORDER))
    ap.add_argument("--concurrency", type=int, default=8)
    ap.add_argument("--conc-task", default="multi")
    ap.add_argument("--conc-latency-ms", type=int, default=100)
    ap.add_argument("--out", default="/tmp/bench-run")
    ap.add_argument("--time")
    ap.add_argument("--timeout", type=int, default=300)
    args = ap.parse_args()
    args.time = find_time(args.time)
    ports = [p.split("=", 1) for p in args.port]
    os.makedirs(args.out, exist_ok=True)
    for var in ("OPENAI_API_KEY", "ANTHROPIC_API_KEY"):
        os.environ.pop(var, None)
    server = Server(args.out)
    runs, budget_of, conc = [], {}, []
    try:
        for t in args.tasks.split(","):
            rust_runs = []
            for rep in range(args.reps):
                r = run_one(args, "rust", args.rust, server, t, rep)
                rust_runs.append(r)
                print(f"rust {t} #{rep}: {r['wall_s']:.3f}s ok={r['ok']} {r['problems']}", flush=True)
            runs += rust_runs
            budget_of[t] = budgets(rust_runs)
            for label, binary in ports:
                for rep in range(args.reps):
                    r = run_one(args, "port", binary, server, t, rep, budget_of[t]["steps"], label=label)
                    r["over_budget"] = over_budget(r, budget_of[t])
                    runs.append(r)
                    print(f"{label} {t} #{rep}: {r['wall_s']:.3f}s ok={r['ok']} over={r['over_budget']} {r['problems']}",
                          flush=True)
        if args.concurrency > 0:
            slow = Server(args.out, args.conc_latency_ms)
            try:
                steps = budget_of.get(args.conc_task, {"steps": 24})["steps"]
                conc.append(concurrency(args, "rust", args.rust, slow, args.concurrency, "rust (N processes)", steps))
                for label, binary in ports:
                    conc.append(concurrency(args, "port-run", binary, slow, args.concurrency, f"{label} (N processes)", steps))
                    conc.append(concurrency(args, "port-daemon", binary, slow, args.concurrency, f"{label} (daemon)", steps))
                for c in conc:
                    print(f"concurrency {c['agent']}: {c['wall_s']:.3f}s ok={c['ok']}/{c['sessions']}", flush=True)
            finally:
                slow.stop()
    finally:
        server.stop()
    summary, verdicts = summarize(runs, budget_of, conc, args)
    with open(os.path.join(args.out, "results.json"), "w") as f:
        json.dump({"runs": runs, "budgets": budget_of, "concurrency": conc,
                   "verdicts": {f"{t}/{a}": v for (t, a), v in verdicts.items()}}, f, indent=1)
    with open(os.path.join(args.out, "summary.md"), "w") as f:
        f.write(summary)
    print(summary)
    return 0 if all(verdicts.values()) else 1


if __name__ == "__main__":
    sys.exit(main())
