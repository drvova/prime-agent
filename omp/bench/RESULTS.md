# End-to-end benchmark: Rust prime-agent vs the Odin + Janet port

Both agents run real tool work in a fixture workspace against the same local, deterministic
OpenAI-compatible Chat Completions (SSE) model (`bench.janet --serve`). No real provider is
contacted: every run gets a minimal environment (no provider keys), and its only model is
the loopback server.

## How to rerun

    janet omp/bench/bench.janet rust --rust /tmp/bench-target/release/prime-agent \
        --port port-debug=/tmp/prime-bench --port port-speed=/tmp/prime-bench-speed \
        --reps 10 --concurrency 8 --out /tmp/bench-run [--time /path/to/gnu-time]

`janet` is the pinned Janet CLI (v1.43.1). The harness builds nothing. Peak RSS and CPU come
from GNU time (`--time`, else `/usr/bin/time` or `time` on PATH, e.g. from
`nix shell nixpkgs#time`); without it they are sampled from `/proc`. It writes
`OUT/results.json` and `OUT/summary.md` and exits non-zero if any port task fails its budget
or its correctness check. Logs, workspaces and homes stay under `--out`. Without `--rust`
only the port runs and only correctness is judged. Like the OMP suite it runs inside
`unshare -rn` unless `--net host` is given.

Until slice 32 this suite was `run.py`, `tasks.py` and `model_server.py` (Python); the
numbers below come from that harness. The Janet harness (`bench.janet`, `core.janet`,
`tasks.janet`, one model server for both suites) keeps the tasks, budgets and measurements.
Two changes: the `multi` task's parse step is `grep -q '^def '` per file instead of
`python3 -c ast.parse`, so the bench needs no Python, and the tags are
`[bench:rust-TASK:RUN]`.

Binaries used for the numbers below:

| Agent | Binary | Build |
|---|---|---|
| rust | `prime-agent` from `pa-cli` | `cargo build --release -p pa-cli -j 2 --ignore-rust-version`, with `RUSTC_BOOTSTRAP=1` and `RUSTFLAGS=-Zcrate-attr=feature(result_option_map_or_default)`, nix rustc 1.96. The full agent built in about 19 minutes in 3 GB RAM. The repo's release profile is thin LTO, 4 codegen units and line tables; the binary is unstripped, 469 MB on disk. |
| port-debug | prime-odin | `/tmp/build.sh`, i.e. `-debug` |
| port-speed | prime-odin | the same build with `-o:speed` |

`libjanet.a` is the same prebuilt archive in both port builds.

## What runs

Each task in `tasks.janet` (`rust-tasks`) is a scripted conversation. The server replays `eval` tool calls,
then gives a final answer.

- **Dialect.** The server picks the dialect from the request's `eval` schema. If the description mentions Scheme, it sends cells for Rust's Chez kernel. If it mentions Janet, it sends cells for the port.
- **Step.** The step is the number of tool results already in the conversation.
- **Same work in both dialects.** Each step does the same operation in both languages, using the same function family: `fs-read`, `fs-grep`, `fs-find`, `fs-edit`, `fs-write` or `bash`.

The tasks:

| Task | Tool steps | Work |
|---|---|---|
| hello | 0 | Answer only: startup plus one model turn. |
| read | 2 | Show README.md; count the lines of a 100-line file. |
| grep | 3 | Count TODOs in `src/*.py`; count `*.py` files; list `def` lines. |
| bash | 3 | `ls \| wc -l`; `seq \| awk` sum; run `check.sh` (fails with non-zero exit). |
| edit | 3 | Read config; replace `max_retries = 3` with `5`; `check.sh` passes. |
| multi | 8 | grep, read, edit a.py, write NOTES.md, python parse check, re-count TODOs, edit config, `check.sh`. |

A run is correct only if all of these hold:
- every tool result contains its expected text;
- the turn count is exactly the number of steps plus one;
- the answer arrived;
- the workspace ends in the expected state;
- the agent exits with status 0.

**Measurements** (from the server log, the runner and `time -v`):
- **Wall time:** spawn to exit.
- **Startup:** spawn to the first model request.
- **Model turns.**
- **Request bytes**, and **scripted prompt tokens** (ceil of body bytes / 4).
- **Tool gap:** from the end of a model reply to the next request. This covers cell execution plus building the next request, measured the same way for both agents.
- **Peak RSS and user+sys CPU.**

**Budgets** are derived per task from that task's Rust runs and are never configured by hand:
- **Steps:** max(1.5 × Rust's median turns, Rust + 2). This is also passed to the port as `--steps`.
- **Prompt tokens:** max(1.5 × Rust median, 2000).
- **Request bytes:** max(1.5 × Rust median, 8000).
- **Wall time:** max(1.5 × Rust median, Rust + 0.5 s).

A port task fails if any run is incorrect or its median exceeds a budget. The table also counts the individual runs that went over.

## Results

Latest run on 2026-12-18, after the performance pass described below: 16 cores, 3 GB RAM,
Linux 6.18, 5 repetitions per task, the debug build (`/tmp/build.sh`). The machine was
shared with other work, so treat differences under about 10 ms as noise. "Before" is the
same command on the commit before that pass (also 5 reps, same machine and day). Every run
of both was correct and within budget. (Run with the former `run.py`; the equivalent command:)

    janet omp/bench/bench.janet rust --rust /tmp/bench-target/release/prime-agent \
        --port port=/tmp/prime-perf --reps 5 --concurrency 8 --out /tmp/bench-perf

### Per task

Values are median / p90 over the reps. "tok" means scripted prompt tokens.

| Task | Agent | Correct | Wall ms | Startup ms | Turns | Req KB | Prompt tok | Tool gap ms (med / p90) | RSS MB | CPU ms | Budget |
|---|---|---|---|---|---|---|---|---|---|---|---|
| hello | rust | 5/5 | 88 / 113 | 68 | 1 | 30.7 | 7848 | - | 81 | 160 | - |
| hello | port | 5/5 | 77 / 82 | 64 | 1 | 3.3 | 848 | - | 18 | 60 | pass |
| read | rust | 5/5 | 493 / 499 | 64 | 3 | 96.3 | 24661 | 180 / 394 | 122 | 580 | - |
| read | port | 5/5 | 149 / 166 | 69 | 3 | 13.2 | 3378 | 21 / 67 | 18 | 140 | pass |
| grep | rust | 5/5 | 543 / 551 | 63 | 4 | 126.0 | 32261 | 12 / 429 | 123 | 650 | - |
| grep | port | 5/5 | 135 / 179 | 56 | 4 | 15.4 | 3956 | 4.2 / 52 | 18 | 130 | pass |
| bash | rust | 5/5 | 631 / 750 | 91 | 4 | 125.5 | 32125 | 32 / 479 | 128 | 880 | - |
| bash | port | 5/5 | 180 / 195 | 62 | 4 | 15.2 | 3889 | 18 / 76 | 18 | 170 | pass |
| edit | rust | 5/5 | 566 / 571 | 62 | 4 | 125.3 | 32083 | 29 / 433 | 127 | 680 | - |
| edit | port | 5/5 | 154 / 161 | 60 | 4 | 15.0 | 3840 | 18 / 50 | 18 | 140 | pass |
| multi | rust | 5/5 | 678 / 729 | 62 | 9 | 300.3 | 76882 | 19 / 396 | 128 | 960 | - |
| multi | port | 5/5 | 257 / 268 | 70 | 9 | 46.2 | 11837 | 5.2 / 63 | 19 | 240 | pass |

The port's budgets (derived from these Rust runs as described above) were 3–14 steps,
11.8k–115k prompt tokens, 46–451 KB and 0.59–1.18 s; no port run went over any of them.

### Before and after the performance pass (port)

| Measure (median) | Rust | Port before | Port after |
|---|---|---|---|
| Later cells: tool gap, all tasks (ms, median / p90) | 11.6 / 49.6 | 15.7 / 30.6 | 4.9 / 19.5 |
| First cell of a run (ms) | 413 | 66 | 63 |
| `multi` wall (ms) | 678 | 335 | 257 |
| `read`, `grep`, `bash`, `edit` wall (ms) | 493–631 | 163–221 | 135–180 |
| Peak RSS of a run (MB) | 81–128 | 18–23 | 18–19 |
| 8 sessions: `run` processes, wall s / total RSS MB / CPU s | 1.565 / 1045 / 8.51 | 1.283 / 181 / 2.15 | 1.113 / 151 / 1.81 |
| 8 sessions: `serve` + 8 `ask`, wall s / total RSS MB / CPU s | - | 1.392 / 190 / 1.75 | 1.089 / 111 / 1.07 |
| `ask` client RSS / daemon RSS (MB) | - | 18 / 46 | 11 / 22 |

### After rebasing onto the MCP HTTP, compatibility and hardening work

The same command (`--out /tmp/bench-perf2`) on the rebased tree, same machine and day. The
gains hold; every run was again correct and within budget. Requests grew by the new tool
documentation (MCP namespaces, worktrees), and a turn now also sets the session's trust.

| Measure (median) | Rust | Port after the pass | Port rebased |
|---|---|---|---|
| Later cells: tool gap, all tasks (ms) | 10.7 | 4.9 | 5.1 |
| First cell of a run (ms) | 330 | 63 | 75 |
| `multi` wall (ms) / request KB | 599 / 300.3 | 257 / 46.2 | 273 / 52.4 |
| `read`, `grep`, `bash`, `edit` wall (ms) | 443–495 | 135–180 | 174–219 |
| Peak RSS of a run (MB) | 82–130 | 18–19 | 19.5–19.6 |
| 8 sessions: `run` processes, wall s / total RSS MB / CPU s | 1.467 / 1044 / 7.28 | 1.113 / 151 / 1.81 | 1.129 / 158 / 2.01 |
| 8 sessions: `serve` + 8 `ask`, wall s / total RSS MB / CPU s | - | 1.089 / 111 / 1.07 | 1.088 / 112 / 1.10 |
| `ask` client RSS / daemon RSS (MB) | - | 11 / 22 | 11 / 22 |

Per step of `multi`, median ms, in the order grep, read, edit, write, python check, grep
count, edit, check.sh (the first is the first cell of the run):

| Agent | grep | read | edit | write | python | grep count | edit | check.sh |
|---|---|---|---|---|---|---|---|---|
| rust | 408 | 6.7 | 38 | 10.2 | 70 | 12.3 | 8.4 | 26 |
| port before | 69 | 15.2 | 14.0 | 15.2 | 70 | 18.2 | 13.8 | 27 |
| port after | 63 | 5.0 | 4.4 | 4.2 | 63 | 4.3 | 4.8 | 18 |

### Connection reuse and worker images

Same command (`--port before=… --port port=…`, `--out /tmp/bench-conn`), same machine and
day, both debug builds: "before" is the commit before this change, "after" adds provider
connection reuse and precompiled worker images (LEDGER.md). Every run was correct and
within budget. The model server closes every connection (`Connection: close`), so the
benchmark does not show reuse; the keep-alive rows come from loopback fixtures run in a
host (`tests/http-server.janet`'s `/keep/` routes; a Python HTTPS server with a throwaway
self-signed certificate trusted through `NIX_SSL_CERT_FILE`, a measurement only).

| Measure (median) | Rust | Port before | Port after |
|---|---|---|---|
| First cell of a run (ms, all tasks, median / p90) | 374 / 439 | 65.5 / 82.7 | 36.1 / 55.5 |
| First cell of `multi` (ms) | 404 | 59 | 23 |
| Later cells: tool gap (ms) | 8.6 | 4.9 | 3.9 |
| `read`, `grep`, `bash`, `edit` wall (ms) | 456–506 | 163–195 | 120–141 |
| `multi` wall (ms) | 634 | 230 | 208 |
| CPU of a run (ms) / peak RSS (MB) | 570 / 78–129 | 150 / 19.6 | 170 / 19.9 |
| 8 sessions: `run` processes, wall s / total RSS MB / CPU s | 1.476 / 1044 / 7.86 | 1.096 / 158 / 1.76 | 1.124 / 159 / 2.10 |
| 8 sessions: `serve` + 8 `ask`, wall s / total RSS MB / CPU s / daemon MB | - | 1.057 / 111 / 0.82 / 22.2 | 1.071 / 113 / 0.78 / 23.4 |
| A later session's worker: open + first cell, back to back (ms) | - | 58.6 | 14.2 |
| `native/isolate` of `1` (ms) | - | 65.1 | 18.7 |
| Model turn on a keep-alive loopback HTTP server (ms, 200 turns, median / p90; connections) | - | 0.43 / 0.98; 200 | 0.35 / 0.48; 1 |
| Model turn on a keep-alive loopback HTTPS server (ms, 100 turns, median / p90; connections) | - | 2.92 / 3.79; 100 | 0.44 / 0.48; 1 |

- **First cell.** A run's session image is built by a child process while the host loads
  the agent; the first cell waits for whatever is left of that build (the two run side by
  side, so a few ms to ~20 ms) and then for a worker that unmarshals instead of
  compiling (~13 ms from spawn to reply: 2 ms VM, 2 ms reading and hashing the image,
  3 ms unmarshaling, the rest exec and the cell). Later sessions in a host (the daemon,
  subagents, resets) and isolated workers find the image ready.
- **Cost.** A `run` now compiles the modules once more in the builder and marshals them,
  so CPU per run rises by ~20 ms (8 processes: +0.34 CPU-s); the daemon builds once and
  saves the compile in every session (0.82 → 0.78 CPU-s). A worker started from the image
  peaks at 12 MB instead of 16 MB.
- **Connections.** On loopback a reused connection saves little (0.1 ms per turn); with
  TLS it saves the handshake (2.5 ms on loopback with a P-256 key), and against a real
  provider one to two round trips more.

### Concurrency

Eight `multi` sessions run in parallel, each in its own workspace, against a server that
adds 100 ms of simulated model latency per turn. The ideal wall time is 9 turns × 100 ms,
i.e. 0.9 s plus tool time (the python step alone is about 60 ms).

| Agent | Correct | Wall s | Peak in-flight model requests | Total RSS MB | Largest client RSS MB | Daemon RSS MB | CPU s |
|---|---|---|---|---|---|---|---|
| rust (8 processes) | 8/8 | 1.565 | 8 | 1045 | 132 | - | 8.51 |
| port (8 `run` processes) | 8/8 | 1.113 | 8 | 151 | 19 | - | 1.81 |
| port (`serve` + 8 `ask`) | 8/8 | 1.089 | 8 | 111 | 11 | 22 | 1.07 |

## Findings

**Where the port is ahead**
- **Wall time.** About 3–4× faster end to end on every tool task: 0.14–0.26 s against 0.49–0.68 s.
- **Per cell.** A warm cell plus building and sending the next request now takes about 4–5 ms, against Rust's 6–12 ms for file cells. Shell steps are bound by the commands themselves.
- **Request size.** Requests are about 7–10× smaller. Rust's first request is 31–35 KB because of its system prompt and capability reference; the port's is 3.3 KB. Rust's tool results also carry anchors and `[result id]` / `[spend]` footers.
- **Memory.** Peak RSS is 4–7× lower: 18–19 MB against 81–128 MB.
- **CPU.** 3–4× less CPU per run.
- **Concurrency.** The daemon now beats independent processes on wall time, memory and CPU: with 8 sessions it used 111 MB and 1.1 CPU-s, against 151 MB and 1.8 CPU-s for 8 `run` processes and 1045 MB and 8.5 CPU-s for Rust.

**Where Rust's cost comes from**
- Most of Rust's wall-time gap is its first cell, about 410 ms. This is most likely the Chez kernel booting and the session sandbox being built lazily on the first `eval`. Its README puts boot alone at 60–80 ms; the rest is unaccounted.

**What the performance pass changed, and why** (measured with `strace -f`, `perf` and in-process timing of the turn's phases)
1. **Idle transfers polled every 5 ms.** Each model request waited one poll interval to see its connection complete and another to see the response: about 10 ms per turn, 5 ms of it inside the tool gap. Transfers now wait on their sockets (`native/http-wait`, `curl_multi_poll` on a thread).
2. **A durable-log fsync blocked every record.** 1–2.5 ms each, two or three per step, on the event loop (so, in the daemon, for every session). The record is now written before it takes effect and fsynced in the background, finishing before the next record of that log and at the end of the turn (crash-safety argument in `store.odin`).
3. **JSON string escaping ran byte by byte in Janet** (about 14 MB/s): strings are now escaped with native string operations (5× faster for text with escapes, 25× for plain text), and the context-budget estimate caches each recorded message's size instead of re-encoding the whole history every turn.
4. **Shell commands were started with `fork`.** In a large, multi-threaded host (the daemon) concurrent cells serialized on copying its page tables, and the host then took copy-on-write faults: a `check.sh` step took 63 ms in the daemon against 22 ms in a `run`. They are now started with `posix_spawn` (`CLONE_VM|CLONE_VFORK`).
5. **Each cell thread zeroed a 4 MiB temporary arena**, kept resident by glibc's per-thread arenas: the daemon grew from 25 to 54 MB with 8 concurrent sessions. Threads now start with a 64 KiB arena that grows as needed (daemon 22 MB, `run` 19 MB).
6. **Each `ask` client loaded the whole agent** (18 MB, 50 ms of CPU) to relay JSON lines. It now loads only `agent/json.janet` and `agent/client.janet` and skips libcurl's initialization (11 MB, mostly shared libraries).
7. **The session worker starts with the turn**, so loading its trusted modules overlaps the first model request. With a local, instant model the first cell still waited for most of that (~60 ms); precompiled worker images (above) cut it to ~36 ms in a run and ~14 ms for later sessions.

**Remaining differences**
- `-o:speed` made no measurable difference in the earlier run (run time is spent in libjanet, process spawns and IPC, not in Odin code); it was not rerun.
- The daemon's gain in wall time is small (2 %) because each session's turns are sequential and mostly wait for the model; its main gains are memory and CPU.

## Equivalence caveats

- **Languages.** Rust's cells are R6RS Scheme on Chez; the port's are Janet. The model-visible tool is called `eval` in both, but the schemas, the system prompts and the result renderings differ.
  - Rust `fs-read` returns anchored `N:abc|text` lines under a header; the port returns raw text.
  - Rust appends `[result …]` and `[spend …]` footers.
  - Correctness is therefore checked by expected substrings, not byte equality.
- **Tool set.** The port also advertises `recall` and `propose-improvement` (3 tools). Rust advertises only `eval`.
- **System prompts.** Each agent sends its own. The scripted model ignores them, so prompt size affects only bytes, tokens and request-building time.
- **Turn counts are equal by construction**, because the model is scripted. The steps budget therefore checks that the agent loop does not add turns; it cannot reward fewer.
- **Tokens are a proxy**, not a real tokenizer: 4 bytes per token of request body, identical for both agents.
- **Flags differ in persistence.**
  - Rust ran with `--mode json --no-session --offline --no-skills --no-context-files`. Even so, it still opens its `agent.db`.
  - The port's `run` keeps a durable session log under `PRIME_DATA`. Neither had skills or context files to load.
- **Concurrency is not like for like.** Rust has a runtime daemon (`--mode daemon`), but its CLI can only `send` to sessions that already exist; nothing creates a session there. So Rust's concurrency figure is 8 independent print-mode processes, while the port is measured both as 8 processes and through its daemon.
- **Exit status.** Rust's JSON-mode exit status ignores the turn result, so for Rust correctness rests on the server log and the workspace check.
- **Binary sizes.** The Rust binary is unstripped. That affects disk size, not the measured run times or RSS in any material way.

## Janet harness (slice 32, 2026-12-18)

The suite was ported to Janet: `janet omp/bench/bench.janet rust ...`, sharing the model
server and runner with the OMP suite. Before `run.py` was deleted, both harnesses ran back to
back with the same arguments: `--rust /tmp/bench-target/release/prime-agent` (built as above
from this worktree's `crates/`, `RUSTC_BOOTSTRAP=1`, nix rustc 1.96, 17 min at `-j 2`),
`--port port=omp-bin` (`tembo/omp-bench` debug build), `--reps 3 --concurrency 4`, and GNU
time 1.10. Every run of both was correct, and every port task passed its budget under both.

| task | rust wall s (Python / Janet) | port wall s (Python / Janet) | rust / port req KB (Python / Janet) | rust / port RSS MB (Python / Janet) |
|---|---|---|---|---|
| hello | 0.089 / 0.071 | 0.255 / 0.236 | 35.2 / 31.4 · 34.8 / 31.4 | 84 / 27 · 72 / 27 |
| read | 0.446 / 0.423 | 0.356 / 0.336 | 109.8 / 97.5 · 108.9 / 97.5 | 123 / 28 · 123 / 28 |
| grep | 0.463 / 0.439 | 0.349 / 0.340 | 144.0 / 127.9 · 142.8 / 127.9 | 124 / 28 · 124 / 28 |
| bash | 0.485 / 0.531 | 0.352 / 0.374 | 143.5 / 127.6 · 142.3 / 127.6 | 130 / 28 · 129 / 28 |
| edit | 0.469 / 0.474 | 0.333 / 0.358 | 143.3 / 127.4 · 142.1 / 127.5 | 127 / 28 · 128 / 28 |
| multi | 0.588 / 0.582 | 0.461 / 0.423 | 340.8 / 299.2 · 337.9 / 299.1 | 129 / 29 · 131 / 29 |

| concurrency (4 × `multi`, 100 ms latency) | Python: wall s / total RSS MB / CPU s | Janet |
|---|---|---|
| rust (4 processes) | 1.464 / 526 / 3.83 | 1.414 / 529 / 3.36 |
| port (4 `run` processes) | 1.353 / 115 / 2.64 | 1.378 / 114 / 2.57 |
| port (`serve` + 4 `ask`) | 1.148 / 81 / 1.06 | 1.222 / 81 / 1.10 |

- Same results and same range. Rust's requests are about 1 KB smaller under Janet; the
  run environment differs slightly (`TMPDIR` is under the run's home, as in the OMP suite).
  The port's requests are identical.
- Against the numbers above, the port is now slower to its first request: about 0.23 s
  against 0.06 s. Two likely causes:
  - the suite runs `run` with `OMP_ROOT` set, so the now much larger `agent/` is compiled
    from source at every start, not taken from the embedded image;
  - requests now carry OMP's system prompt and tools, 31 KB against 3.3 KB.

  Its RSS rose from 19 to 28 MB. Rust's numbers are unchanged.
