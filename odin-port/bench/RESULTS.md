# End-to-end benchmark: Rust prime-agent vs the Odin + Janet port

Both agents run real tool work in a fixture workspace against the same local, deterministic
OpenAI-compatible Chat Completions (SSE) model (`model_server.py`). No real provider is
contacted: every run gets a minimal environment (no provider keys), and its only model is
the loopback server.

## How to rerun

    python3 -I odin-port/bench/run.py --rust /tmp/bench-target/release/prime-agent \
        --port port-debug=/tmp/prime-bench --port port-speed=/tmp/prime-bench-speed \
        --reps 10 --concurrency 8 --out /tmp/bench-run

`run.py` builds nothing. It resolves GNU time through `nix-shell -p time` (or pass `--time`)
and writes `OUT/results.json` and `OUT/summary.md`. It exits non-zero if any port task
fails its budget or its correctness check. Logs, workspaces and homes stay under `--out`.

Binaries used for the numbers below:

| Agent | Binary | Build |
|---|---|---|
| rust | `prime-agent` from `pa-cli` | `cargo build --release -p pa-cli -j 2 --ignore-rust-version`, with `RUSTC_BOOTSTRAP=1` and `RUSTFLAGS=-Zcrate-attr=feature(result_option_map_or_default)`, nix rustc 1.96. The full agent built in about 19 minutes in 3 GB RAM. The repo's release profile is thin LTO, 4 codegen units and line tables; the binary is unstripped, 469 MB on disk. |
| port-debug | prime-odin | `/tmp/build.sh`, i.e. `-debug` |
| port-speed | prime-odin | the same build with `-o:speed` |

`libjanet.a` is the same prebuilt archive in both port builds.

## What runs

Each task in `tasks.py` is a scripted conversation. The server replays `eval` tool calls,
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

Run on 2026-12-18: 16 cores, 3 GB RAM, Linux 6.18, 10 repetitions per task and agent. The machine was shared with other work, so treat differences under about 10 ms as noise.

A second full run with the final scripts agreed within noise:
- every run was correct and within budget;
- Rust took 0.47–0.65 s per tool task, the port 0.18–0.37 s;
- with 8 concurrent sessions, the daemon took 1.35–1.37 s against 1.26–1.30 s for 8 independent `run` processes.

### Per task

Values are median / p90 over the reps. "tok" means scripted prompt tokens.

| Task | Agent | Correct | Wall ms | Startup ms | Turns | Req KB | Prompt tok | Tool gap ms (med / p90) | RSS MB | CPU ms | Budget |
|---|---|---|---|---|---|---|---|---|---|---|---|
| hello | rust | 10/10 | 96 / 108 | 72 | 1 | 35.1 | 8986 | - | 79 | 170 | - |
| hello | port-debug | 10/10 | 82 / 90 | 70 | 1 | 3.3 | 850 | - | 18 | 60 | pass |
| hello | port-speed | 10/10 | 78 / 88 | 65 | 1 | 3.3 | 850 | - | 18 | 55 | pass |
| read | rust | 10/10 | 529 / 592 | 63 | 3 | 109.7 | 28076 | 184 / 438 | 123 | 620 | - |
| read | port-debug | 10/10 | 183 / 195 | 72 | 3 | 13.2 | 3381 | 38 / 82 | 22 | 135 | pass |
| read | port-speed | 10/10 | 179 / 196 | 68 | 3 | 13.2 | 3381 | 38 / 75 | 22 | 135 | pass |
| grep | rust | 10/10 | 565 / 588 | 66 | 4 | 143.8 | 36815 | 11 / 460 | 124 | 685 | - |
| grep | port-debug | 10/10 | 186 / 202 | 59 | 4 | 15.5 | 3962 | 15 / 75 | 22 | 130 | pass |
| grep | port-speed | 10/10 | 194 / 205 | 60 | 4 | 15.5 | 3962 | 16 / 79 | 22 | 140 | pass |
| bash | rust | 10/10 | 572 / 607 | 53 | 4 | 143.3 | 36677 | 29 / 435 | 129 | 710 | - |
| bash | port-debug | 10/10 | 244 / 271 | 64 | 4 | 15.2 | 3894 | 34 / 98 | 22 | 190 | pass |
| bash | port-speed | 10/10 | 238 / 242 | 60 | 4 | 15.2 | 3894 | 33 / 92 | 22 | 180 | pass |
| edit | rust | 10/10 | 557 / 586 | 55 | 4 | 143.1 | 36635 | 28 / 438 | 127 | 660 | - |
| edit | port-debug | 10/10 | 208 / 217 | 62 | 4 | 15.0 | 3846 | 30 / 70 | 22 | 150 | pass |
| edit | port-speed | 10/10 | 197 / 228 | 55 | 4 | 15.0 | 3846 | 27 / 84 | 22 | 140 | pass |
| multi | rust | 10/10 | 681 / 728 | 59 | 9 | 340.3 | 87125 | 21 / 394 | 129 | 950 | - |
| multi | port-debug | 10/10 | 334 / 376 | 53 | 9 | 46.3 | 11851 | 18 / 78 | 23 | 220 | pass |
| multi | port-speed | 10/10 | 342 / 363 | 63 | 9 | 46.3 | 11851 | 18 / 73 | 22 | 230 | pass |

Derived budgets for the port:

| Task | Steps | Prompt tokens | Request KB | Wall s |
|---|---|---|---|---|
| hello | 3 | 13479 | 52.6 | 0.596 |
| read | 5 | 42114 | 164.5 | 1.029 |
| grep | 6 | 55222 | 215.7 | 1.065 |
| bash | 6 | 55016 | 214.9 | 1.072 |
| edit | 6 | 54952 | 214.7 | 1.057 |
| multi | 14 | 130688 | 510.5 | 1.181 |

No port run went over any budget.

### Tool gap split by cell (all tasks)

| Agent | First cell of a run (ms, median) | Later cells (ms, median / p90) | Answer to exit (ms, median) |
|---|---|---|---|
| rust | 424 | 11.0 / 37.6 | 29 |
| port-debug | 74 | 17.0 / 34.3 | 21 |
| port-speed | 78 | 16.4 / 34.1 | 20 |

Per step of `multi`, median ms, in the order grep, read, edit, write, python check, grep count, edit, check.sh:

| Agent | grep | read | edit | write | python | grep count | edit | check.sh |
|---|---|---|---|---|---|---|---|---|
| rust | 409 | 5.5 | 36 | 8.0 | 71 | 10.6 | 7.8 | 28 |
| port-speed | 76 | 14.6 | 15.3 | 14.7 | 67 | 20.5 | 15.4 | 29 |

### Concurrency

Eight `multi` sessions run in parallel, each in its own workspace, against a server that adds 100 ms of simulated model latency per turn.

| Agent | Correct | Wall s | Peak in-flight model requests | Total RSS MB | Largest client RSS MB | Daemon RSS MB | CPU s |
|---|---|---|---|---|---|---|---|
| rust (8 processes) | 8/8 | 1.594 | 8 | 1046 | 131 | - | 8.87 |
| port-debug (8 `run` processes) | 8/8 | 1.275 | 8 | 180 | 23 | - | 1.99 |
| port-debug (`serve` + 8 `ask`) | 8/8 | 1.376 | 8 | 188 | 18 | 46 | 1.63 |
| port-speed (8 `run` processes) | 8/8 | 1.289 | 8 | 177 | 22 | - | 2.09 |
| port-speed (`serve` + 8 `ask`) | 8/8 | 1.343 | 8 | 186 | 18 | 47 | 1.48 |

The ideal wall time is 9 turns × 100 ms, i.e. 0.9 s plus tool time. Every scenario had all 8 sessions' requests in flight at once.

## Findings

**Where the port is ahead**
- **Wall time.** About 2–3× faster end to end on every tool task: 0.18–0.34 s against 0.53–0.68 s.
- **Request size.** Requests are about 7–10× smaller. Rust's first request is 35 KB because of its system prompt and capability reference; the port's is 3.3 KB. Rust's tool results also carry anchors and `[result id]` / `[spend]` footers.
- **Memory.** Peak RSS is 5–6× lower: 22 MB against 123–131 MB.
- **CPU.** 3–4× less CPU per run.
- **Concurrency.** With 8 sessions the port used 180 MB against 1046 MB and 2 CPU-s against 8.9 CPU-s.

**Where Rust's cost comes from**
- Most of Rust's wall-time gap is its first cell, about 410 ms. This is most likely the Chez kernel booting and the session sandbox being built lazily on the first `eval`. Its README puts boot alone at 60–80 ms; the rest is unaccounted.
- After that first cell, Rust's per-cell time is lower than the port's.

**Port regressions**
1. **Warm cells cost more.** A warm file-only cell plus the next request takes about 15 ms in the port against 5–11 ms in Rust (read 14.6 vs 5.5 ms, write 14.7 vs 8.0 ms). Likely causes:
   - each cell is a round trip from host to sandboxed worker to native capability request and back;
   - the port rebuilds and JSON-encodes the whole request in Janet each turn;
   - `run` appends every entry to its durable session log, while Rust ran with `--no-session`.

   Exceptions: Rust's `fs-edit` is slower (36 vs 15 ms), probably because it runs the post-edit `check` its result reports. Shell steps are equal (python 71 vs 67 ms, check.sh 28 vs 29 ms).
2. **The daemon does not beat independent processes.**
   - **Speed.** `serve` with 8 `ask` clients is 5–8 % slower than 8 independent `run` processes (1.34–1.38 s against 1.28 s).
   - **Memory.** It saves nothing: each `ask` client is a full 18 MB host only relaying JSON lines, and the daemon adds 46 MB.
   - **Likely cause.** All sessions' request building, SSE decoding and history writes share the daemon's single Janet event loop. Only cells and native requests run on their own threads.
3. **`-o:speed` makes no measurable difference.** Run time is spent in libjanet (built separately), process spawns and IPC, not in Odin code.
4. **Functional gap found:** `ask` does not forward `--steps` or `--context-budget` to the daemon (`prompt-fields` in `agent/cli.janet`), and `agent/daemon.janet` has no step option. Daemon sessions therefore always run with the default 24 steps. In the daemon scenario the derived step budget is enforced only by the runner's post-hoc check, not by the agent.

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
