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

Latest run on 2026-12-18, after the performance pass described below: 16 cores, 3 GB RAM,
Linux 6.18, 5 repetitions per task, the debug build (`/tmp/build.sh`). The machine was
shared with other work, so treat differences under about 10 ms as noise. "Before" is the
same command on the commit before that pass (also 5 reps, same machine and day). Every run
of both was correct and within budget.

    python3 -I odin-port/bench/run.py --rust /tmp/bench-target/release/prime-agent \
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

## Real model

Same comparison against a real model: both agents on Anthropic `claude-opus-5-5`, same
prompts, same effort and budgets, a fresh workspace and a fresh home/data directory per run.
Run on 2026-12-18 (16 cores, 3 GB RAM, shared machine), Rust release binary and the debug
port build (`/tmp/build.sh`).

    python3 -I odin-port/bench/real.py --rust /tmp/bench-target/release/prime-agent \
        --port /tmp/prime-odin --reps 3 --concurrency 4 --out /tmp/bench-real/after-fix

`real.py` reads the API key from `--key-file` (default `/tmp/secrets/anthropic.key`) and
passes it only as `ANTHROPIC_API_KEY` in each agent's minimal environment (PATH, HOME, TMPDIR,
locale, CA bundle; no proxy base URL, so both agents talk to api.anthropic.com directly). At
the end it scans the output directory and `bench/` for the key and its first 20 characters,
and exits 3 if it finds either. Results go to `OUT/results.json` and `OUT/summary.md` after
every run.

### Settings and budget mapping

| Setting | Rust | Port |
|---|---|---|
| Model | `--provider anthropic --model claude-opus-5-5` | same |
| Effort | `--thinking medium`: adaptive thinking, `display: summarized`, `output_config.effort: medium` | `--thinking medium` (new option, see below): the same three fields |
| Step budget | none in print mode (`--autonomous-max-turns` exists only with `--autonomous`, which adds gates and follow-ups). A run over 40 turns counts as over budget. | `--steps 40` |
| Context budget | compaction at context window minus reserve: 1,000,000 − 16,384 | `--context-budget 983616` (hides old tool results above it) |
| `max_tokens` per request | 128000 (catalog max output) | 32000 (`agent/protocols/anthropic.janet:5`). Never reached in these runs. |
| Prompt cache | 5-minute writes | 5-minute writes |
| Other flags | `--mode json --no-session --offline --no-skills --no-context-files --cwd WS -p` | `run --session bench` (durable log under a fresh `PRIME_DATA`), shell access, web on |

I checked the request shapes by pointing both agents at a local capture server (dummy
key). They agree on the fields above. They differ in what each agent puts in the prompt:
Rust sends a 27 KB system prompt and one `eval` tool, about 10.8k tokens. The port sends a
3.8 KB prompt and three tools (`eval`, `recall`, `propose-improvement`), about 2.3k tokens.

Costs are priced by the harness from the usage each agent records: Rust's JSON
`message_end` usage and the port's durable session log. Prices are $4 input, $20 output,
$0.20 cache read and $5 cache write per MTok. Each agent's own cost figure is kept as a
cross-check:
- **Port:** its figure equals the harness's exactly.
- **Rust:** it reports 2.9× more. Its built-in catalog prices `anthropic/claude-opus-5-5` at $10 / $50 / $1 / $12.5 per MTok (read from its per-message cost breakdown), so its self-reported spend is overstated.

No run used subagents, so no child usage is missing from either total.

### Tasks

Each task is one prompt. Verification runs after the agent exits, on a copy of the
workspace, with the original tests restored and hidden tests the agent never saw.

| Task | Prompt (abridged) | Verified by |
|---|---|---|
| hello | reply `pong`, no tools | exact answer |
| fx-qa | from the `tasks.py` fixture: version, TODO count, `.py` count, sum of `data/numbers.txt`; end with an `ANSWER:` line | the four values (`read`, `grep`, `bash` of the scripted bench); no file changed |
| fx-edit | set `max_retries = 5`, run `check.sh` | `check_edit` of `tasks.py`, `check.sh` prints CHECK OK, nothing else changed |
| fx-multi | resolve one TODO in `a.py`, write NOTES.md, set `max_retries`, check parse and `check.sh` | `check_multi` of `tasks.py`, parse check, CHECK OK, 3 TODOs left |
| py-bugfix | `real_tasks/py-bugfix`: make a failing unittest suite pass (2 bugs), tests untouched | original tests pass; 4 hidden tests pass; only the library changed |
| js-impl | `real_tasks/js-impl`: implement `parseDuration`/`formatDuration` from doc comments, `node --test` | original tests pass; 3 hidden test groups (edge cases, round trip) pass |
| refactor | `real_tasks/refactor`: rename `calc_total` → `compute_subtotal` and move it to a new `billing/pricing.py`, across 4 modules, tests and README | no `calc_total` left anywhere; `pricing.py` defines it; the updated tests and hidden tests pass |
| repo-qa | `real_tasks/repo-qa`: total upload attempts under the default config, and the function that computes it, past an outdated README and legacy constants | `ANSWER: 5 uploader/policy.py:effective_attempts` |

Order is rep-major. Within a rep, the agent that goes first alternates per task.

### Results (after the JSON fix below; 3 reps per task and agent)

Values are medians over reps; cost is the sum over the 3 reps.

| Task | Agent | OK | Wall s | Turns | Tool calls | Tool errors | Output tok | Cache read tok | Cache write tok | Cost $ (3 reps) | RSS MB | CPU s |
|---|---|---|---|---|---|---|---|---|---|---|---|---|
| hello | rust | 3/3 | 0.7 | 1 | 0 | 0 | 4 | 9090 | 1697 | 0.031 | 124 | 0.73 |
| hello | port | 3/3 | 0.7 | 1 | 0 | 0 | 4 | 2301 | 0 | 0.002 | 25 | 0.22 |
| fx-qa | rust | 3/3 | 6.7 | 3 | 2 | 0 | 682 | 32635 | 3637 | 0.122 | 132 | 0.89 |
| fx-qa | port | 3/3 | 6.0 | 3 | 2 | 0 | 563 | 9336 | 2942 | 0.083 | 25 | 0.42 |
| fx-edit | rust | 3/3 | 3.2 | 3 | 2 | 0 | 254 | 30907 | 2325 | 0.069 | 130 | 0.86 |
| fx-edit | port | 3/3 | 3.3 | 3 | 2 | 0 | 230 | 7157 | 166 | 0.021 | 25 | 0.33 |
| fx-multi | rust | 3/3 | 6.5 | 3 | 2 | 0 | 652 | 31882 | 3181 | 0.105 | 131 | 1.31 |
| fx-multi | port | 3/3 | 6.3 | 3 | 2 | 0 | 615 | 7802 | 881 | 0.056 | 25 | 0.43 |
| py-bugfix | rust | 3/3 | 6.7 | 4 | 3 | 0 | 612 | 45185 | 5410 | 0.146 | 133 | 1.09 |
| py-bugfix | port | 3/3 | 7.0 | 4 | 3 | 0 | 586 | 11950 | 2188 | 0.075 | 25 | 0.54 |
| js-impl | rust | 3/3 | 11.0 | 3 | 2 | 0 | 1210 | 31949 | 3857 | 0.158 | 131 | 1.23 |
| js-impl | port | 3/3 | 26.6 | 8 | 7 | 2 (total) | 2930 | 30593 | 5097 | 0.280 | 59 | 1.25 |
| refactor | rust | 3/3 | 14.9 | 4 | 3 | 0 | 1714 | 44353 | 5064 | 0.212 | 134 | 1.96 |
| refactor | port | 3/3 | 21.3 | 5 | 4 | 0 | 2414 | 20619 | 5178 | 0.244 | 25 | 1.37 |
| repo-qa | rust | 3/3 | 8.3 | 4 | 3 | 0 | 792 | 42382 | 3645 | 0.124 | 132 | 0.87 |
| repo-qa | port | 3/3 | 9.9 | 4 | 3 | 0 | 944 | 11957 | 2633 | 0.103 | 25 | 0.47 |

| Agent | Runs | Success | Wall s (sum) | Turns (sum) | Tool calls | Output tok | Cost $ | $/run | $/success |
|---|---|---|---|---|---|---|---|---|---|
| rust | 24 | 24/24 (100%) | 178 | 75 | 51 | 18114 | 0.97 | 0.040 | 0.040 |
| port | 24 | 24/24 (100%) | 256 | 93 | 69 | 25621 | 0.86 | 0.036 | 0.036 |

**Concurrency** (4 parallel `fx-multi` runs per agent, separate processes):

| Agent | Correct | Wall s | Total RSS MB | CPU s | Cost $ |
|---|---|---|---|---|---|
| rust | 4/4 | 6.5 | 525 | 4.5 | 0.14 |
| port | 4/4 | 6.5 | 99 | 1.6 | 0.07 |

**As found (before the fix): the port was 21/24.** Same command, an earlier pass (`/tmp/bench-real/as-found`):
- **Refactor failed 0/3 for the port.** Each run ended `exit 1` with the provider's 400 "The request body is not valid JSON: invalid unicode code point".
- **Everything else matched the table above:**
  - Rust was 24/24.
  - Spend was Rust $0.99 against port $0.76.
  - Wall times in that pass were quantized to 2 s by the harness's poll loop, since fixed.

**Spend.** The total was **$4.28** against the $40 cap:

| Pass | Spend |
|---|---|
| Smoke + as-found matrix + concurrency | $2.05 |
| Request-shape probe | $0.03 |
| After-fix matrix + concurrency | $2.04 |
| Prompt-note experiment | $0.16 |

The harness projected each rep from the runs so far ($0.63–0.69 per rep of both agents) and never came near the cap.

### Analysis

- **Success rate.**
  - With the fix, both agents solved every task in every rep (24/24 each).
  - Without it, the port fails any task whose tool output contains invalid UTF-8. Here that was `grep -r` hitting `__pycache__/*.pyc`, which the model does routinely after editing Python.
  - **Root cause:** `agent/json.janet` `encode-string` copied bytes ≥ 0x80 into the request body unvalidated. Rust's shell utilities (`pa-shell`, e.g. `util/grep.rs:272`) convert output with `from_utf8_lossy`.
  - **Fix:** invalid sequences now become U+FFFD (`agent/json.janet:87` `valid-utf8`, used by `encode-string` at `:92`; test in `tests/json.janet`).
- **Cost.**
  - The port's requests carry a ~2.3k-token prefix against Rust's ~10.8k. On the short tasks this makes the port 1.2–3.3× cheaper: fx-edit $0.007 against $0.023 a run; hello $0.001 against $0.010.
  - Rust also writes ~1.7k tokens of cache on every run even when warm. Its system prompt tail changes per run. The port's prefix is fully cached (hello: 0 cache-write tokens).
  - Overall the port spent 11% less per run. On js-impl and refactor it spent more, because it took more turns.
- **Turns and latency.**
  - Per model turn the two are the same: a median 2.1 s of wall time per turn for both. Startup is not visible at this scale (hello 0.7 s each).
  - Where the port is slower, the whole gap is extra turns, caused by two port-specific traps:
    1. **Janet drops a newline typed inside a `"..."` string** (libjanet 1.43.1: `(parse "\"x\ny\"")` is `"xy"`).
       - The model writes multi-line `fs-edit` and `fs-write` arguments as ordinary strings. The old text then never matches ("the text to replace was not found"), and a `fs-write` would silently lose its newlines.
       - This hit every js-impl run in both passes, costing 3–5 extra turns: js-impl took 26.6 s and $0.093 a run, against Rust's 11.0 s and $0.053.
       - The port's system prompt (`agent/assembly.janet:30` `default-system-prompt`) does not mention it. Rust's Scheme strings keep newlines.
       - **Fix, applied afterwards:** adding one sentence to that prompt (`--port-root` copy in `/tmp/port-note`: "Janet drops a newline typed inside a "..." string: write multi-line text (fs-edit, fs-write) with \n escapes or as a long string between two backquotes on each side.") cut js-impl to 4–5 turns, 16 s and $0.054 a run, at parity with Rust. There were no edit failures in 3/3 runs.
    2. **`(print (bash ...))` prints `<struct 0x...>`.**
       - `bash` returns a struct (`agent/cell-api.janet:26`), and Janet's `print` shows a struct by address. The model then re-runs the command to see the output.
       - This happened in all 3 after-fix refactor runs (one extra turn each; 5 against Rust's 4 turns, 21 s against 15 s) and in 6 runs of the as-found pass.
       - Fixed afterwards: a cell's `print`/`prin` now show structs and tables as data (`agent/cell-api.janet`).
- **Resources.**
  - Peak RSS is 25 MB for the port against 130 MB for Rust; the port reached 59 MB on js-impl, where node runs as a child.
  - The port used about 40% less CPU: 15.3 against 26.2 CPU-s over the matrix.
  - With 4 concurrent sessions the wall time was the same (model-bound), at 99 against 525 MB and 1.6 against 4.5 CPU-s.

### Changes made for this benchmark

1. **`--thinking LEVEL` for `run`/`chat`/`tui`** (`agent/client.janet` `turn-config`, `agent/cli.janet` usage). Before, the port's CLI had no way to set the root session's reasoning, so it sent no thinking or effort fields. The provider default happens to be medium for this model, but the request shapes differed. The option is Rust's `--thinking`, and the port's protocol already maps it.
2. **Catalog entry for `claude-opus-5-5`** (`agent/catalog.janet:43`): context 1M, max output 128k, cost $4 / $20 / $0.20 / $5. Before, the entry had no price, so the port reported no cost for this model.
3. **Invalid UTF-8 in JSON** (`agent/json.janet`), described above. The full `run-tests.sh` passes.

### Caveats

- **Sample size.** n = 3 per cell, and model outputs vary: differences of one turn on a single task are within noise. The js-impl trap was consistent (6/6 runs across both passes), and so was the struct-print trap on refactor (3/3 after the fix).
- **Prompt caching crosses runs.** Within an agent, runs share their cache: requests are byte-identical, and the 5-minute writes stay warm because runs interleave. Both agents benefit; a cold first run costs more (Rust's smoke `hello` cost $0.054 against $0.010 warm).
- **Environment.** Both agents had the same PATH, but they run commands differently. The port's `bash` runs `/bin/sh -c` with the PATH's utilities; here `grep` is busybox, so `grep --exclude-dir` fails (6 port runs; the model retried within the same or the next cell). Rust's `bash` runs its own `pa-shell` with built-in utilities; no Rust run hit a shell-option error.
- **Tool errors are not comparable across agents.** They count failed `eval` calls: Rust's `isError` and the port's `:error`. A cell that catches its own error counts as a success in both.
- **Network.** The key went only to the agents' environments. Neither agent is configured with another Anthropic endpoint (Rust `--offline`, telemetry off; the port binds `ANTHROPIC_API_KEY` natively to `https://api.anthropic.com`). A scan of `/tmp/bench-real`, the probe directories, `odin-port/` and `git diff` found neither the key nor its first 20 characters.

### Verification after the two fixes

Both fixes were then applied (the prompt sentence in `agent/assembly.janet`, readable `print` in `agent/cell-api.janet`). The two affected tasks were re-run with the same settings: 3 reps each, $0.76 spent.

| task | agent | ok | wall s | turns | cost $ (sum of 3) |
|---|---|---|---|---|---|
| js-impl | rust | 3/3 | 11.0 | 3 | 0.192 |
| js-impl | port | 3/3 | 14.4 | 4 | 0.147 |
| refactor | rust | 3/3 | 16.4 | 4 | 0.232 |
| refactor | port | 3/3 | 19.5 | 5 | 0.193 |

- **js-impl:** the port went from 6–9 turns and $0.093 a run to 4 turns and $0.049.
- **refactor:** the port's remaining extra turn in the inspected run was busybox `grep --exclude-dir` failing (see Caveats, Environment). It was no longer `print`.
- **Overall:** the port was cheaper per run than Rust on both tasks.

## Real model, harder tasks

Six harder tasks for the same two agents and the same harness (`bench/real.py`), run on
2026-12-18. Rust used the release binary; the port used the debug build of this tree
(`/tmp/build.sh`, `--port-root odin-port`).

    python3 -I odin-port/bench/real.py --selftest       # verifiers: pristine fails, reference passes
    python3 -I odin-port/bench/real.py --rust /tmp/bench-target/release/prime-agent \
        --port /tmp/prime-bench2 --port-root odin-port --tasks hard --reps 3 \
        --cap-usd 15 --out /tmp/bench-real2/main

`--tasks hard` selects the six tasks. Results are in `/tmp/bench-real2/` and are not
committed: `smoke*/` and `verify-ctx-port/` hold the trial runs, `main/` the matrix. Key
handling is unchanged: the key reaches each agent only as `ANTHROPIC_API_KEY`.

### Tasks

Every verifier runs on a copy of the workspace, with the original tests restored, and
checks that nothing outside the allowed files changed. `--selftest` confirms that each
verifier fails on the pristine workspace and passes on a reference solution (`real_tasks/*/reference`).

| Task | What it exercises | Verified by |
|---|---|---|
| feature | `real_tasks/feature`: long-horizon multi-file work. `FEATURE.md` adds priority, tags and due dates to a small Python task tracker across 5 modules (model, storage with a v1→v2 file format, query, formatting, CLI) | original tests, plus 16 hidden tests of the spec |
| debug-trace | `real_tasks/debug-trace`: the suite fails with `KeyError: 'max'` in `metrics/formatting.py`. A stale TODO there invites a fallback, but the cause is in `config.py`: `cfg["columns"] += ...` mutates the shared `DEFAULTS` list, so a test's override leaks into the next test | original tests; hidden tests (DEFAULTS untouched, render order-independent, unknown units still raise) |
| subagents | `real_tasks/subagents`: three independent modules (roman numerals, Luhn, word wrap) specified by docstrings. The prompt asks for one `rlm-spawn` subagent per module, in parallel | original and hidden tests; subagent use is recorded |
| mcp-prices | `real_tasks/mcp-prices`: unit prices exist only behind a local stdio MCP server (`server.py`, tool `price_lookup`, salted-hash prices). The agent writes `prices.json`, runs `invoice.py` and reports the total | exact `prices.json`; `ANSWER: 682211`; the server's call log shows a lookup for every SKU |
| context-rules | `real_tasks/context-rules/gen.py`: 1,000 screening rules. Code is 153 KB in four styles; `SPEC.md` is 83 KB of varied English sentences. Eight rules disagree with the spec (threshold, comparison, category, action, a named constant, a helper flag, a rule missing from `RULES`) | all 1,000 rules at their boundaries against the spec; only `rules.py` changed |
| codebase-qa | A copy of this repo's `crates/pa-core/src/session_engine` and `settings` (219 Rust files, ~94k lines). Question: with default settings, a 200k window and a 32k output request, above how many context tokens does compaction trigger, and which function computes it? | `ANSWER: 151616 …/session_engine/compaction.rs:compaction_threshold` (min(95% = 190,000, 200,000 − 32,000 − 16,384)) |

The first version of context-rules let the agents read however they liked. Both then wrote
a comparison script, solved the task in 6–11 turns and never passed ~22k tokens of
context (`smoke/`, `smoke-ctx/`). That put no pressure on context, so the prompt now says
to read both files and compare them by hand, without programs that parse or compare the
rules. This makes the task an artificial stress test of context management.

### Settings and budget mapping

Settings are as in "Real model" above (model, `--thinking medium`, 40-step port budget,
Rust unlimited, interleaved order), with these additions:

| Setting | Rust | Port |
|---|---|---|
| Sessions | Kept, in the run's own agent dir (no `--no-session`). Subagent transcripts and compaction rows are only recorded there (`agent.db`). | `--session bench` under a fresh `PRIME_DATA`, as before |
| MCP (mcp-prices) | `mcpServers.catalog` in `$PRIME_AGENT_CODING_AGENT_DIR/settings.json`: `{"type":"stdio","command":python3,"args":["-I",server.py,"--log",…]}` | The same object in `$PRIME_DATA/mcp.json` (`{"mcpServers": …}`) |
| Context budget, context-rules | `compaction: {thresholdPercent: 6, keepRecentTokens: 8000, reserveTokens: 4096}`. `compaction_threshold` is max(1M × 6% = 60,000, floor 8,000 + 2 × 4,096 + 20,000 + 20,000 + 1 = 56,193) = 60,000 | `--context-budget 60000` |
| Context budget, other tasks | default (see note) | `--context-budget 983616`, as before |
| Watchdog | $4 per run; $3 for context-rules | same |

Note on the earlier section: Rust's default compaction point for a 1M window is
min(95% × 1M, 1M − max output − 16,384) = 950,000 (`compaction_threshold`), not
1M − 16,384. No run came near either.

**Cost metering.** Costs now include subagents and side calls:
- **Rust:** the root's stdout usage, plus every assistant row of child transcripts and every compaction, branch-summary or `model_usage` row, read from `agent.db`.
- **Port:** its log, plus children from the `run` summary lines, which include children after fix 2 below.

The token columns below include children.

### Results

Three reps per task, except context-rules: one rep per agent, because the cap stopped the
next rep (projected $6.04 per rep against $3.10 left). Values are medians; cost is the sum
over reps.

| Task | Agent | OK | Wall s | Turns | Tool calls | Output tok | Cache read tok | Cache write tok | Cost $ (sum) | RSS MB |
|---|---|---|---|---|---|---|---|---|---|---|
| feature | rust | 3/3 | 89.3 | 7 | 6 | 11907 | 116830 | 18886 | 1.085 | 136 |
| feature | port | 3/3 | 105.4 | 7 | 6 | 13701 | 65192 | 18954 | 1.156 | 25 |
| debug-trace | rust | 3/3 | 9.8 | 4 | 3 | 987 | 47053 | 6417 | 0.178 | 135 |
| debug-trace | port | 3/3 | 10.1 | 4 | 3 | 1005 | 15044 | 4756 | 0.137 | 25 |
| subagents | rust | 3/3 | 68.0 | 7 | 6 | 12047 | 267837 | 31573 | 1.304 | 164 |
| subagents | port | 3/3 | 53.9 | 5 | 4 | 9715 | 60333 | 14699 | 0.873 | 28 |
| mcp-prices | rust | 3/3 | 7.3 | 4 | 3 | 718 | 44541 | 3741 | 0.138 | 132 |
| mcp-prices | port | 3/3 | 10.4 | 5 | 4 | 781 | 15212 | 1853 | 0.084 | 25 |
| context-rules | rust | 1/1 | 126.0 | 9 | 8 | 46373 | 2744538 | 311749 | 3.036 | 219 |
| context-rules | port | 1/1 | 293.7 | 23 | 22 | 35146 | 1114445 | 415539 | 3.004 | 32 |
| codebase-qa | rust | 3/3 | 15.7 | 5 | 4 | 1622 | 78860 | 18856 | 0.438 | 134 |
| codebase-qa | port | 3/3 | 26.4 | 8 | 7 | 2003 | 86851 | 20597 | 0.470 | 26 |

Turns are the root session's own.

| Task | Agent | Subagents used (per rep) | Child cost $ (per rep) | Peak root context tok | Compactions (Rust) / hidden results (port) |
|---|---|---|---|---|---|
| subagents | rust | yes, yes, yes (14 child turns each) | 0.246 0.327 0.299 | 19.6k–20.8k | 0 |
| subagents | port | yes, yes, yes (task list, 3 children) | 0.163 0.192 0.166 | 7.8k–13.8k | 0 |
| context-rules | rust | yes: the root split the review across subagents (76 child turns) | 2.797 | 30.8k | 2, both in children |
| context-rules | port | no | 0 | **109.2k** (budget 60k) | 4 |

| Agent | Runs | Success | Wall s (sum) | Turns (sum) | Output tok | Cost $ | $/run |
|---|---|---|---|---|---|---|---|
| rust | 16 | 16/16 | 678 | 90 | 126164 | 6.18 | 0.386 |
| port | 16 | 16/16 | 923 | 112 | 118495 | 5.72 | 0.358 |

**Spend: $21.70 in total against the $25 cap.**

| Pass | Spend |
|---|---|
| Probes (MCP and subagent wiring) | $0.15 |
| Smoke of all six tasks | $2.19 |
| A smoke run whose record a harness crash lost (cost recomputed from its output) | $0.37 |
| context-rules trials | $0.36 + $4.42 + $2.31 |
| Matrix | $11.90 |

The harness projected each rep from the runs so far ($1.82–2.04 per rep for five tasks,
$6.04 for context-rules), and stopped context-rules after one rep.

### Findings

1. **Port defect, fixed: a hidden tool result invalidates the signed thinking after it.**
   - **Symptom.** In the first context-pressure smoke (`smoke-ctx2/`), the port's first hide made the next request fail with Anthropic's 400 "Invalid `signature` in `thinking` block. The block is bound to a different conversation… Content before this block differs". The run ended `exit 1` after 20 turns.
   - **Root cause.** `agent/context.janet` `visible-messages` replaced hidden results with stubs but replayed later assistant messages' thinking blocks unchanged, and a signature covers everything before its block. Any session with thinking on that crossed `--context-budget` would fail this way.
   - **Fix.** After the first hidden entry, assistant messages are projected without their thinking blocks, which is the provider's own advice ("Remove the block"). See `agent/context.janet:96` `without-thinking` (cached per message, so the size cache still hits) and `:113`; the history keeps the blocks.
   - **Test.** `tests/agent.janet`, the block before its final line.
   - **Verified.** The matrix run hid 4 results and finished correctly.
2. **Port defect, fixed: subagent spend was not billed.**
   - **Root cause.** Port children keep no session files. A turn's result, the `run` summary and the daemon's `done` counted only the parent's own model calls. `drive-to-rest` (`agent/assembly.janet:509`) also returned only the last wake turn's usage. Rust folds a child's usage into its parent (`session_engine/rlm_usage.rs` `attribute_child_usage`).
   - **Demonstrated.** The probe's port stderr reported $0.0063 for a session whose child had also made model calls.
   - **Fix:**
     - `agent/loop.janet:39`: `add-usage` is public and accepts nil.
     - `run-child` returns the child's total usage (`agent/assembly.janet:252`).
     - `settle-child` bills it to the family and keeps it in the notice's meta (`:360`).
     - `drive-to-rest` sums all wake turns (`:509`).
     - `run` folds unbilled child usage into its turn result (`:861`).
   - **Test.** `tests/child-usage.janet`, with a fixture model `metered` in `tests/http-server.janet`. It covers task lists, a waited-for child with its notice meta, and a background child across `settle`.
   - **Still unbilled:**
     - `rlm-query` (`agent/assembly.janet:147`)
     - the `better` and hypotheses helpers
     - children stopped at session close
   - **Since fixed** (not re-measured with the real model): all three are billed; see `LEDGER.md`, "Context budget on reported usage".
3. **Port issue, not fixed: the context budget is under-counted.**
   - **Cause.** `estimate-tokens` (`agent/context.janet:133`) counts JSON bytes / 4 over the messages only: no system prompt, no tools, and dense code and numbers run at ~2.3 bytes/token here. `fit-context` (`:143`) never consults the usage the provider reported. Rust anchors its estimate on the last reported usage (`session_engine/compaction.rs:312` `estimate_context_tokens`).
   - **Effect.** With `--context-budget 60000`, the port first hid a result at a real context of 88–99k tokens (three runs) and peaked at 109k.
4. **Port issue, not fixed: each hide rewrites the prompt cache.**
   - **Cause.** `fit-context` hides only as many results as needed to fit. This is a tested design ("only as much as needed, oldest first"). The context therefore crosses the budget again a few turns later. Each hide changes the prefix from that entry on, so the next request writes ~95–107k tokens of cache.
   - **Effect.** In the matrix run, 3 hide events cost $0.48–0.61 each: $1.60 of that run's $3.00. In the trial run (`verify-ctx-port/`) this drove the port to $2.31 in 24 turns, before it fixed anything, and the $2 watchdog killed it.
   - **For comparison.** Rust compacts down to `keepRecentTokens` once per crossing. In context-rules it went further and delegated halves of the review to subagents, which compacted (2 compactions), keeping the root at 31k.
   - **Suggested fix.** Hysteresis (hide down to a low-water mark) plus usage anchoring. This is a policy change, so it is described here, not made.
   - **Since fixed** (findings 3 and 4, tested with a fixture model, not re-measured with the real model): the estimate is anchored on reported usage, and a crossing hides every tool result before Rust's keep-recent cut at once; see `LEDGER.md`, "Context budget on reported usage".
5. **Parity elsewhere.** Both agents solved all of feature, debug-trace, subagents, mcp-prices and codebase-qa (15/15 each).
   - **feature:** the port was slightly slower: 105 against 89 s, at the same 7 turns. The extra time is longer output: 13.7k against 11.9k tokens.
   - **subagents:** both delegated in every rep. The port was cheaper ($0.29 against $0.43 a run); Rust's children cost about two-thirds of its total.
   - **mcp-prices:** the port takes one more turn, listing the server's tools (`mcp-list`) before calling. It is still cheaper ($0.028 against $0.046).
   - **codebase-qa:** the port took 7–8 turns against 5–6, with more verification greps. No port-specific trap appeared.
   - **Tool errors:** the port had two in subagents. The model wrote `select-keys` (not Janet) in one run, and another run tried a path outside the root. Neither is a port defect.
6. **Harness and task fixes made during the smoke run:**
   - Rust's transcripts live in `agent.db`, not in `.jsonl` files.
   - A non-object JSON line crashed metrics and lost one run's record; metrics errors now still record the run.
   - The watchdog tolerates half-written files.
   - debug-trace's hidden test that "the returned config is independent of DEFAULTS" was dropped. Rust's minimal and correct fix (`cfg["columns"] = cfg["columns"] + …`) failed it, and the task never asked for it.

### Caveats

- **Sample size.** n = 3 per cell, and n = 1 for context-rules. The context-rules prompt forbids scripting, so it measures context handling under an artificial constraint.
- **Port child turns.** They are not counted: only their tokens are known, from the summary line.
- **Rust's kept sessions.** Rust ran with sessions kept, unlike the first set, so its numbers are not directly comparable with the "Real model" table.
- **Rust's own cost figure** stays ~2.9× the catalog price for the root. The port's log covers the root only, so its own figure ($5.20) is below the harness's $5.72.
- **Key-leak scan.** The scan found neither the key nor its first 20 characters in `/tmp/bench-real2` (all passes), `/tmp/probe`, `odin-port/` or `git diff`.

### context-rules after the context fix (port only, 2 reps, $2.29)

After the port's estimate was anchored on reported usage and eviction gained hysteresis (`agent/context.janet`), the port re-ran the context-pressure task with the same 60k budget:

| | before (1 rep) | after (2 reps) |
|---|---|---|
| solved | 1/1 | 2/2 |
| peak context tokens | 109k | 57k, 57k |
| cost per run | $3.00 | $1.15 (median) |
| turns | — | 22.5 |

Rust's single run cost $3.04 and peaked at 31k context. It split the review across subagents; the port's runs used none.

### context-rules, repeated (port only, 9 runs, about $15)

The task was re-run after later commits (containment, memory bounds, compaction triggers). These are all of its port runs since the context fix, including the two above:

| build | solved | turns | notes |
|---|---|---|---|
| before the compaction-trigger commit (`c9eb07b0` and earlier) | 5/5 | 22.5, 37, 32.5 (mean of 2) | |
| after it (`c4b0f2a1`) | 1/4 | 40, 40, 36.5 (mean of 2) | one run missed one rule, one ran out of its 40 steps, one got 7 rules wrong |

The commit changed nothing this task exercises. The first request is byte-identical: a run on the old build read the new build's prompt from the provider's cache. The functions that hide, project, estimate and recall are unchanged, line for line. Compaction runs only at turn boundaries, and none of these runs compacted. The split is therefore chance, on a task where the model works close to the 40-step budget. Each crossing of the 60k budget hides every older tool result. After a crossing, some runs recall what they need and some re-read the 1,000-rule spec from the beginning. Across all 9 runs, the task passes 6.

### context-rules: eviction low-water mark and prompt (port only, 7 runs, $14.84)

The failed runs above ran out of their 40 steps. Re-reading what an eviction had hidden was one way steps went: an eviction kept only the newest 7,500 tokens, and the runs re-read 2,700 to 4,900 lines of the two files. Two changes were tried:

- **Low-water mark** (`agent/context.janet` `fit-context`): an eviction now hides the oldest results only until the context is down to half the budget (still never within the newest keep-recent tokens), so the recent reads stay.
- **Prompt:** Rust's usage-layer rule (`crates/pa-core/src/prompts/layers/usage.md`) was added to the port's system prompt: write one cell that answers rather than several that probe. A second phrase, telling the model it can recall several results in one message, was tried and removed.

| variant | solved | lines re-read (runs that read with `fs-read`) | recall calls a run | cost a run |
|---|---|---|---|---|
| before (9 runs above) | 6/9 | 758 – 4,899 | 0 – 30 | about $1.65 |
| low-water mark | 2/4 | 87 | 0 – 20 | $1.83 |
| low-water mark, the one-cell rule and "recall several" | 1/3 (the cap stopped the fourth) | 281 | 18 – 36 | $2.51 |

The low-water mark does what it was meant to: re-reading nearly stopped. "Recall several" made things worse. Each recall puts a hidden result back, which crosses the budget again, so runs recalled more and evicted more. That phrase was removed. The one-cell rule is kept because it is Rust's.

The pass rate did not measurably change. Every failure ran out of steps before writing a fix, because the model reads the 8,500 lines 70 to 160 at a time, although a cell may print 64 KiB. That is the model's chunking, not the harness. Telling 60% from 80% would take dozens of runs a variant, so no further runs were spent.

## Containment cost (reaper per contained command)

Every shell command, job, git call and MCP helper now starts under `prime-odin --reap` (LEDGER: Containment). Same machine, scripted model, 7 reps, each binary against its own agent files:

| Task | Before: wall ms (med / p90) | After | Tool gap ms (med) before → after | CPU s before → after |
|---|---|---|---|---|
| bash | 239 / 247 | 255 / 279 | 19.0 → 30.1 | 0.32 → 0.35 |
| edit | 191 / 200 | 205 / 218 | 16.3 → 30.5 | 0.26 → 0.29 |
| multi | 299 / 305 | 304 / 322 | 7.2 → 6.5 | 0.36 → 0.38 |

About 11 ms per command (the reaper is the host binary; most of it is the dynamic loader mapping libcurl's dependencies), all runs correct, RSS unchanged.
