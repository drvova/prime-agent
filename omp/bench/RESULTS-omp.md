# Benchmark: original OMP (TypeScript/Bun) vs native omp (Odin + Janet)

Both agents run one-shot prompts and scripted tool tasks against the same loopback,
deterministic OpenAI Chat Completions (SSE) model. That model lives in `bench.janet --serve`
(`core.janet` `serve`; the tasks are data in `tasks.janet`). No real provider is contacted.
By default the whole harness re-executes itself inside `unshare -rn`, a user and network
namespace whose only interface is loopback, so neither agent can reach the internet. Every
run gets a minimal environment with no provider keys and an isolated `HOME` under `--out`.

The harness is Janet, run by the pinned Janet CLI (v1.43.1) since slice 32. The numbers in
the sections before "Janet harness" at the end came from its Python predecessor
(`omp_bench.py`, deleted). The Janet port keeps every scenario, option, request split and
correctness check; that last section compares the two.

## Reproduce

    # original OMP: the published package, run by bun from nixpkgs (bun 1.4.5 here)
    mkdir -p /tmp/omp-orig && cd /tmp/omp-orig && echo '{"name":"omp-orig","private":true}' > package.json
    bun add @oh-my-pi/pi-coding-agent@19.8.2        # bin: node_modules/.bin/omp -> src/cli.ts

    # native omp from this worktree (debug build: build.sh defaults to -debug)
    nix shell nixpkgs#clang nixpkgs#sqlite -c /tmp/bw.sh /workspace/wt-bench build-only   # -> omp-bin

    janet omp/bench/bench.janet omp \
        --agent omp-ts=/tmp/omp-orig/node_modules/.bin/omp \
        --agent omp-ts-6tools=/tmp/omp-orig/node_modules/.bin/omp \
        --agent omp-native=/workspace/wt-bench/omp-bin \
        --reps 10 --out /tmp/omp-bench [--time $(nix build --no-link --print-out-paths nixpkgs#time)/bin/time]

Options:

- `--net host` skips the namespace.
- `--only startup,oneshot,tasks,edits,resume,compact,subagents`, `--tasks edit,multi` and
  `--cases NAME,...` (edit cases) select parts of the run. `--timeout S` kills a run (120).
- An agent is given as `[LABEL:]KIND=BINARY`.
- `--time PATH` is GNU time, which gives the agent's peak RSS and CPU (`%M %U %S`, from
  `wait4` as before; CPU has 10 ms resolution). Without it the harness looks for
  `/usr/bin/time` or `time` on PATH, and failing that samples `/proc/PID/status` VmHWM and
  `/proc/PID/stat` every 5 ms.

The script writes `OUT/results.json` (every run) and `OUT/summary.md` (the table below). It
exits 1 if any run is incorrect. Each CLI's flags and configuration are in one table, `agents`
in `bench.janet`: a command template per scenario (`version`, `help`, `prompt` with
`{prompt}` `{session}` `{ws}` `{model}`) and a `setup(home, port, edit-mode, compaction)` function.
When the native CLI gains OMP's flags (`-p`, `--model`, `--version`), only that entry has to change.

## How each agent is configured

**omp-ts** (`@oh-my-pi/pi-coding-agent` 19.8.2, Bun 1.4.5, prebuilt `pi-natives-linux-x64` 19.8.2):

- `HOME=<tmp>`. `~/.omp/agent/models.yml` declares a custom provider `bench`: `baseUrl`
  pointing at the loopback server, `api: openai-completions`, `apiKey: BENCH_KEY` (a dummy
  value in the environment), and a single model `bench`.
- Command: `omp --model bench/bench --offline --no-title --no-lsp --no-pty --auto-approve -p PROMPT`.
- Environment:
  - `PI_NO_TITLE=1`, `OTEL_SDK_DISABLED=true`, `DO_NOT_TRACK=1`, `PI_NO_DESKTOP_NOTIFY=1`, `PI_DISABLE_LSPMUX=1`.
  - `PI_EDIT_VARIANT=replace`. The default `edit.mode` is `sloppy`, whose `edit` takes a
    patch `input`. `replace` gives `edit(path, old_string, new_string[, replace_all])`, the
    schema the native agent uses, so one scripted call serves both.
  - stdin is `/dev/null`. Without it `-p` waits for piped input.
- Tools: OMP's default set (read, bash, edit, eval, glob, grep, task, wait, todo, web_search, write).

**omp-ts-6tools**: the same, plus `--tools read,edit,write,grep,glob,bash`. These are the six
OMP tools the native agent implements.

**omp-native** (worktree `tembo/omp-bench` at `31d5edb`, debug build, 6.3 MB binary):

- `OMP_ROOT=omp`, `OMP_DATA=<tmp>/omp-data`.
- `providers.jdn` declares the same endpoint as `:openai-chat`, with credential `BENCH_KEY`.
- `OMP_CREDENTIAL_BINDINGS=BENCH_KEY=http://127.0.0.1:PORT` (same mechanism as `run-tests.sh`).
- Command: `omp-bin run --provider bench --model bench --session NAME --steps 24 PROMPT`.
- Tools: the default `:omp` set (read, edit, write, grep, glob, bash) plus eval, recall and
  propose-improvement.

## What runs

Startup scenarios:

- `startup version` and `startup help` run `--version` and `--help`.
  - The native binary has no `--version` yet. It prints usage and exits 2; the harness accepts that exit code.
  - **Cold** means a fresh `HOME`: no Bun transpiler cache, `models.db`, catalog cache or `agent.db`.
  - **Warm** means a `HOME` already used once.
  - The OS page cache is warm in both cases. Root access, needed to drop the cache, was not available.

One-shot task:

- `task hello` sends one prompt, gets one text answer, and the agent exits.

Tool tasks (warm `HOME`, a fresh fixture workspace per run). The server replays the same JSON
tool calls to both agents:

- **edit** (4 turns): `read config.ini`, `edit` (`max_retries = 3` → `5`), `bash sh check.sh`, answer.
- **multi** (8 turns): `grep TODO src`, `read src/a.py`, `edit` (fixes `add`), `edit` (config.ini), `write NOTES.md`, `glob src/*.py`, `bash` (check.sh, grep and `python3 ast.parse`; since slice 32 `grep -c '^def '` instead, so the bench needs no Python), answer.

A run counts as correct only if all of these hold:

- every tool result contains the expected text;
- the turn count is exact;
- the final answer arrives;
- the agent exits 0;
- the files end **byte-exact** (config.ini, src/a.py, NOTES.md).

Columns:

- **wall**: spawn to exit.
- **to 1st req**: spawn to the server receiving the first POST.
- **tool gap**: median over a run of the time from the end of a model reply to the next request. This covers tool execution plus request building.
- **exit after answer**: from the last reply to process exit.
- **RSS**: the agent process's peak RSS (`wait4` rusage).
- **tree RSS**: peak sum of VmRSS over the process tree, sampled every 5 ms.
- **detached RSS**: processes left running after the agent exited (see the caveats), measured and then terminated.
- **CPU**: user+sys of the agent process.
- **req bytes**: sum of request bodies over the run.
- **1st req / system / tools bytes**: the first request body, the system-message text in it, and the JSON of the tool schemas in it.

## Results

Run on 2026-12-18 with 10 repetitions per row, all inside `unshare -rn`:

- Machine: AMD EPYC 9334, 16 vCPU, 3.9 GB RAM, Linux 6.18.63, Python 3.12.16.
- The machine was shared with other agents' work, so treat differences of about ±10 ms (native) or ±100 ms (OMP) as noise.
- All 240 runs were correct.

| scenario | agent | n | ok | wall ms p50 | wall ms p90 | to 1st req ms p50 | tool gap ms p50 | exit after answer ms p50 | RSS MB p50 | tree RSS MB p50 | detached RSS MB p50 | CPU ms p50 | turns | req bytes p50 | 1st req bytes | system bytes | tools bytes |
|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|
| startup version cold | omp-ts | 10 | 10 | 1009 | 1080 | - | - | - | 209 | 210 | - | 1102 | - | - | - | - | - |
| startup version warm | omp-ts | 10 | 10 | 1017 | 1059 | - | - | - | 207 | 208 | - | 1087 | - | - | - | - | - |
| startup help cold | omp-ts | 10 | 10 | 899 | 971 | - | - | - | 212 | 211 | - | 1009 | - | - | - | - | - |
| startup help warm | omp-ts | 10 | 10 | 869 | 897 | - | - | - | 210 | 210 | - | 962 | - | - | - | - | - |
| task hello cold | omp-ts | 10 | 10 | 1877 | 1917 | 1756 | - | 117 | 353 | 355 | - | 2702 | 1 | 35334 | 35334 | 14319 | 20796 |
| task hello warm | omp-ts | 10 | 10 | 1875 | 1965 | 1753 | - | 124 | 348 | 350 | - | 2670 | 1 | 35334 | 35334 | 14319 | 20796 |
| task edit warm | omp-ts | 10 | 10 | 3719 | 4563 | 1803 | 94 | 104 | 394 | 674 | 290 | 4344 | 4 | 142967 | 35331 | 14319 | 20796 |
| task multi warm | omp-ts | 10 | 10 | 3915 | 4043 | 1834 | 76 | 109 | 398 | 666 | 295 | 4484 | 8 | 291093 | 35334 | 14319 | 20796 |
| startup version cold | omp-ts-6tools | 10 | 10 | 957 | 1002 | - | - | - | 210 | 211 | - | 1036 | - | - | - | - | - |
| startup version warm | omp-ts-6tools | 10 | 10 | 967 | 989 | - | - | - | 208 | 209 | - | 1062 | - | - | - | - | - |
| startup help cold | omp-ts-6tools | 10 | 10 | 945 | 1025 | - | - | - | 210 | 210 | - | 1048 | - | - | - | - | - |
| startup help warm | omp-ts-6tools | 10 | 10 | 950 | 979 | - | - | - | 212 | 212 | - | 1043 | - | - | - | - | - |
| task hello cold | omp-ts-6tools | 10 | 10 | 1878 | 1951 | 1772 | - | 116 | 348 | 348 | - | 2640 | 1 | 19790 | 19790 | 10265 | 9062 |
| task hello warm | omp-ts-6tools | 10 | 10 | 1821 | 1976 | 1701 | - | 120 | 341 | 342 | - | 2554 | 1 | 19790 | 19790 | 10265 | 9062 |
| task edit warm | omp-ts-6tools | 10 | 10 | 3710 | 4517 | 1742 | 90 | 98 | 388 | 662 | 257 | 4133 | 4 | 80791 | 19787 | 10265 | 9062 |
| task multi warm | omp-ts-6tools | 10 | 10 | 4021 | 4203 | 1832 | 77 | 96 | 392 | 666 | 333 | 4318 | 8 | 166741 | 19790 | 10265 | 9062 |
| startup version cold | omp-native | 10 | 10 | 115 | 128 | - | - | - | 21 | 21 | - | 113 | - | - | - | - | - |
| startup version warm | omp-native | 10 | 10 | 110 | 124 | - | - | - | 21 | 21 | - | 110 | - | - | - | - | - |
| startup help cold | omp-native | 10 | 10 | 107 | 124 | - | - | - | 21 | 21 | - | 105 | - | - | - | - | - |
| startup help warm | omp-native | 10 | 10 | 113 | 121 | - | - | - | 21 | 21 | - | 112 | - | - | - | - | - |
| task hello cold | omp-native | 10 | 10 | 131 | 149 | 123 | - | 10 | 21 | 41 | - | 132 | 1 | 10482 | 10482 | 2796 | 7645 |
| task hello warm | omp-native | 10 | 10 | 133 | 143 | 123 | - | 10 | 21 | 41 | - | 136 | 1 | 10482 | 10482 | 2796 | 7645 |
| task edit warm | omp-native | 10 | 10 | 198 | 206 | 121 | 13 | 12 | 21 | 41 | - | 308 | 4 | 43547 | 10480 | 2796 | 7645 |
| task multi warm | omp-native | 10 | 10 | 250 | 261 | 123 | 4 | 15 | 22 | 53 | - | 361 | 8 | 92261 | 10482 | 2796 | 7645 |

Median gap per tool step, in ms (from the server log, 10 runs each):

| agent | edit: read, edit, bash | multi: grep, read, edit, edit, write, glob, bash |
|---|---|---|
| omp-ts | 92, 82, 1626 | 76, 70, 89, 89, 72, 12, 1552 |
| omp-ts-6tools | 90, 75, 1530 | 77, 63, 92, 68, 89, 34, 1615 |
| omp-native | 39, 4, 13 | 40, 4, 4, 4, 4, 4, 50 |

### Reading the numbers

**Startup.**

- OMP takes about 0.9–1.0 s and 210 MB to print `--version` or `--help`.
- The native binary takes about 110 ms and 21 MB.
- That 110 ms is almost all Janet compiling `agent/` from source (about 9.2k lines) on every
  start. The bare binary with no arguments returns in 7 ms.
- Loading a precompiled image of the agent modules, instead of compiling source, is the
  obvious next step for native startup.

**One-shot prompt.**

- OMP needs about 1.75 s and 350 MB RSS before the first request reaches the model.
- The native binary needs 123 ms and 21 MB, plus its 20 MB eval worker (41 MB for the tree).
- Cold and warm `HOME` barely differ for either agent in this setup.

**Tool tasks.**

- On OMP, per-tool overhead is 60–90 ms for file tools. The first `bash` of each process
  costs about 1.5 s, because OMP's bash tool starts a detached `omp daemon`.
- That daemon is not part of the agent's process tree: about 290 MB is left running after
  exit (the "detached RSS" column).
- With the daemon counted, OMP's real memory for a tool task is about 400 MB (agent) + 290 MB (daemon).
- On the native binary, the first tool call costs about 40 ms (eval worker start); after that,
  file tools take about 4 ms and bash 13–50 ms.
- End to end, the multi-step tasks take 3.7–4.0 s on OMP and 0.2–0.25 s native.

**Token footprint.**

- The first request is 35.3 KB for default OMP, 19.8 KB for OMP restricted to six tools, and
  10.5 KB for native. At about 4 bytes per token that is roughly 8.8k, 4.9k and 2.6k tokens.
- Across the 8-turn task, OMP sends 291 KB (6-tool OMP: 167 KB) and native sends 92 KB.
- Most of the difference is OMP's system prompt (10–14 KB of text against native's 2.8 KB)
  and its tool schemas: 20.8 KB, or 9.1 KB for the six tools, against native's 7.6 KB, which
  includes eval, recall and propose-improvement.

**Tool results.**

- The results the model saw were byte-identical between OMP and native for read, grep, glob,
  edit and write in both tasks.
- The only difference: OMP's bash result appends `\n\n[took 1.53s]`, because its command took
  over a second, the daemon start being part of that.

## Caveats

- **Feature sets differ.** The native system prompt is still Prime Agent's eval-centric
  prompt ("You are Prime Agent, working ... through one tool, eval"). OMP's prompt is not
  wired into `open-agent` yet (LEDGER "Remaining" 2).
  - Native requests carry no `<system-reminder>` with date/cwd.
  - Native sessions are written as JDN under `OMP_DATA/sessions`, not as OMP v3 JSONL.
  - Native has no LSP, no context-file or skill discovery in this CLI path, no title
    generation, no model catalog and no daemon.
  - A smaller prompt is therefore partly missing features, not only efficiency. The
    `omp-ts-6tools` row narrows the tool gap but not the prompt gap.
- **Edit mode.** OMP's default edit tool (`sloppy`, a patch `input`) was replaced by
  `replace` mode for comparability. Default OMP sends a different `edit` schema.
- **OMP's detached daemon.** The first `bash` call in a process spawns `omp daemon`
  (`__omp_worker_daemon`), which outlives the run.
  - The harness measures its RSS, then stops it with SIGTERM (SIGKILL after 3 s), so every
    run starts alike.
  - A real user's later runs would reuse a live daemon and skip the ~1.5 s spawn.
  - Killing it with SIGKILL instead leaves a stale socket and claim in `~/.omp/run/daemon`.
    The next start in that `HOME` is then about 1 s slower, which is why the harness uses SIGTERM.
- **OMP's network use despite `--offline`.** With the host network, a strace of one
  `omp -p` run showed connections to about 50 external addresses on port 443 (the model
  catalog refresh), plus loopback probes of Ollama (:11434) and LM Studio (:1234). The custom
  provider was also fingerprinted with GETs to `/`, `/version`, `/live` and similar. This is
  why the harness runs in a network namespace by default; inside it these connections fail
  immediately.
  - An earlier run of the same harness on the host network, before the namespace and the
    daemon reaping were added, gave similar OMP medians: hello 1.86–1.90 s, edit 3.45 s, multi 3.79 s.
  - The native binary made no external connections.
- **Model server.** Single dialect: OpenAI Chat Completions streaming, with one tool call per
  turn and no simulated model latency. Anthropic Messages is not exercised. Token counts are
  request bytes; no tokenizer was used.
- **Build.** The native numbers are from the default `-debug` build. An `-o:speed` build
  would mainly lower CPU per tool step. OMP ran from TypeScript sources through Bun's
  transpiler with its cache warm after the first run, not from the compiled standalone binary.
- **Measurement.** RSS is `ru_maxrss` of the agent process. Tree RSS is sampled every 5 ms,
  so short-lived children can be missed. CPU covers the agent process only, not reaped
  children or the detached daemon.

## Precompiled agent image (2026-12-18, worktree `tembo/omp-image`)

`omp/build.sh` now embeds a marshaled image of the loaded agent (`agent_image.odin`); the
binary no longer compiles `agent/` (~19k lines of Janet) at every start. Same harness and
machine as above, `-debug` builds, `--only startup` with 20 reps and the full run with 10.
The machine was busier than for the first round: the unchanged source-loading binary now
takes 130–145 ms for `--version` (110 ms above), so compare rows within this section.

- **before**: `e4fc1718` (HEAD before this change), sources from that commit
  (`omp-native-src`: `OMP_ROOT`, OMP's `-p` launch).
- **after**: this branch, embedded image, no `OMP_ROOT` (`omp-native`). `after-src` is the same
  binary with `OMP_ROOT` (sources), i.e. what tests and development run.

| scenario | before p50 / p90 ms | after p50 / p90 ms | after-src p50 ms | RSS MB before → after |
|---|---|---|---|---|
| startup version cold (20 reps) | 130 / 171 | 22 / 38 | 130 | 24 → 18 |
| startup version warm (20 reps) | 139 / 170 | 26 / 35 | 127 | 24 → 18 |
| startup help cold (20 reps) | 144 / 166 | 24 / 40 | 145 | 24 → 18 |
| startup help warm (20 reps) | 135 / 162 | 20 / 38 | 135 | 24 → 18 |
| task hello cold (`-p`, 10 reps) | 182 / 188 (1st request 171) | 64 / 67 (1st request 52) | 189 | 26 → 24 |
| task hello warm | 181 / 210 (171) | 65 / 76 (54) | 179 | 25 → 24 |
| task edit warm | 306 / 323 | 102 / 119 | 265 | 26 → 25 |
| task multi warm | 400 / 435 | 189 / 223 | 389 | 27 → 25 |

All 160 task runs were correct. Request bytes are unchanged (31.2 KB first request: OMP's
prompt and tools through `-p`).

Without the harness's 5 ms `/proc` sampler, 40 interleaved runs each (`posix_spawn` + `wait4`):
`--version` before p50 136 ms (min 113), after p50 17 ms (min 13); `--help` after p50 17 ms
(min 13); `/bin/true` 3 ms. The machine's load moves p50 by ±10 ms; the instruction count
does not (callgrind, `--version`): **886 M instructions before, 60 M after** (`--help` the
same). Of the 60 M: unmarshaling the host image 29 M, Janet's own core image 10 M,
`janet_deinit` at exit 10 M (finalizers: kept), dynamic linking of libcurl/OpenSSL 8 M.

What made up the difference besides not compiling:
- the image is unmarshaled from a view of the executable's read-only data, not copied into
  (and hashed as) a Janet string;
- debug information (source positions and local names) is left out of images: 25% smaller,
  15% fewer instructions per start. Stack traces of the embedded agent name functions but
  not lines; `OMP_ROOT` keeps them;
- libcurl (OpenSSL) is initialized by the first transfer instead of at every start (7.5 M
  instructions).

Image: 2.65 MB (host 0.90 MB, isolate and session worker images 0.86 and 0.89 MB); binary
6.3 → 9.0 MB (`-debug`), 5.1 MB stripped `-o:speed` (`omp/package.sh`). The image is
byte-identical across builds from the same sources and executable, whatever the build
directory, working directory or `HOME` (`package.sh` checks it). A session worker of the
embedded binary loads its image from its own executable (no builder child, memfd or hash).

## Rerun (full feature set)

Rerun on 2026-12-18 against `tembo/omp-bench2` at `5f1b1365`. That commit adds OMP's system
prompt (context files, skills, rules and the eval section), OMP's launch path
(`omp -p --model provider/id`) on OMP JSONL sessions, the embedded agent image, compaction,
todo/ask/task/wait, LSP/DAP and the ast tools. The binary is a `-debug` build, 9.6 MB.
The comparison is the same `@oh-my-pi/pi-coding-agent` 19.8.2 on Bun 1.4.5.

### What changed in the harness (`omp_bench.py`, now `bench.janet`)

**Configuration.** Both agents are now configured the same way, through OMP's own files in the
isolated `HOME`:

- `~/.omp/agent/models.yml` defines provider `bench`: `api: openai-completions`, the
  loopback `baseUrl`, and `apiKey: BENCH_KEY`, which names an environment variable holding a
  dummy value. It has two models: `bench` (131072 window) and `bench-small` (32768 window).
- `~/.omp/agent/config.yml` sets `edit.mode` (`replace` or `hashline`) and
  `compaction.keepRecentTokens: 2000`. The `compact` scenario also sets
  `compaction.asyncEnabled: false`.
- OMP no longer gets `PI_EDIT_VARIANT`. It gets `PI_STRICT_EDIT_MODE=1` so that a
  hashline mode chosen in settings is not adapted to the model.
- The native agent no longer gets `providers.jdn` or `OMP_CREDENTIAL_BINDINGS`.

**Launch path.** Both agents use OMP's launch:

- `omp -p --model bench/bench PROMPT` (OMP also gets `--offline --no-title --no-lsp --no-pty --auto-approve`).
- Resume is `omp -c -p --model bench/bench PROMPT`.

**Agents.** `omp-native` is the plain binary. `omp-native-keyfix` is the same binary with one
workaround, and it is the one used for the results below:

- The workaround is needed because of bug 1 below: the embedded-image binary does not bind
  the models.yml key, so its requests carry no `Authorization` header.
- `omp-native-keyfix` copies the binary to `OUT/native-keyfix/omp` and puts a symlink
  `agent -> omp/agent` beside it. The agent still runs from the embedded image (`OMP_ROOT`
  stays unset). The only effect is that the startup key loader finds the three `.janet`
  files it reads from disk.
- The workaround costs about 15 ms per start, because those three files are compiled. Plain
  `omp-native` hello takes 69/72 ms (cold/warm) against 94/84 ms for `omp-native-keyfix`.
- `omp-native-run` (the old `run` command with `providers.jdn`) is kept for reference.

**Tool sets.**

| configuration | tools offered |
|---|---|
| `omp-ts` (OMP default, `--no-lsp`) | 11: read, bash, edit, eval, glob, grep, task, wait, todo, web_search, write |
| `omp-ts-6tools` (`--tools read,edit,write,grep,glob,bash`) | 6 |
| native default (the only option) | 15: ask, bash, debug, edit, eval, glob, grep, lsp, propose-improvement, read, recall, task, todo, wait, write |

The native CLI has no tool allowlist: `--tools` accepts only `eval` or `omp`. So there is no
native 6-tool row. Compare native against `omp-ts` for the full set, and use
`omp-ts-6tools` to see how much OMP's own restriction saves.

**Model server.** The server is stateful per run: the step is the number of calls already
issued for that run. That is what lets a run survive compaction, which rewrites the history.

- It finds the run from the last `[bench:TASK:RUN]` tag in a user message. A resumed
  session's newest prompt wins. Child tags `[bench:sub:RUN.cN]` are used only when no parent
  tag is present.
- It answers auxiliary requests with a canned summary that repeats the run tag. A request
  counts as auxiliary when it has no tool schemas, or when its last user message is OMP's
  "Write a handoff document" instruction. These are compaction summaries, OMP's handoff and
  OMP's per-child tool-less request.
- It fills `{TAG}` in hashline patches from the latest `[path#TAG]` header in a tool result.
- It logs the `Authorization` header, request headers, per-tool schema sizes, and the
  messages bytes separately from system and tools.

Every run now also requires `Authorization: Bearer bench-local-dummy`.

**New scenarios:**

- **edits**: 28 cases, each one `read` followed by one scripted `edit`. 14 cases use
  `replace` mode and 14 use `hashline` mode. The resulting file is compared byte for byte
  with the expected bytes, and every read and edit result text is recorded (`OUT/edits.md`).
- **resume**: an `edit` run, then `-c -p` in the same directory, which is measured. The
  continued request must contain the first run's tag and its three tool results.
- **compact**: ten reads of about 6 KB each on `bench-small`. The history must shrink
  mid-task and the task must still finish. `compact-async` is the same run with OMP's
  default (asynchronous) compaction settings.
- **subagents**: one `task` call with three children, each running
  `sleep 1; echo child N > childN.txt`. The parent then calls `wait` and answers. The overlap
  of the children's request windows comes from the server log. It is skipped for
  `omp-ts-6tools`, which has no `task` tool.
- **probe-ask** (not in the default set; run with `--only tasks --tasks probe-ask`): the
  model calls `ask` under `-p`.

### Commands

Run with the former `omp_bench.py`; the equivalent Janet commands:

    nix shell nixpkgs#clang nixpkgs#sqlite -c /tmp/bw.sh /workspace/wt-bench2 build-only   # -> omp-bin
    janet omp/bench/bench.janet omp \
        --agent omp-ts=/tmp/omp-orig/node_modules/.bin/omp \
        --agent omp-ts-6tools=/tmp/omp-orig/node_modules/.bin/omp \
        --agent omp-native-keyfix=/workspace/wt-bench2/omp-bin \
        --reps 10 --out /tmp/omp-bench2              # ~40 min, all 1500 runs correct
    # the key-binding bug (every run fails only the Authorization check):
    janet omp/bench/bench.janet omp --agent omp-native=/workspace/wt-bench2/omp-bin \
        --reps 10 --out /tmp/omp-bench2-auth --only oneshot

Run conditions:

- Machine: AMD EPYC 9334, 16 vCPU, Linux 6.18.63, Python 3.12.16.
- Everything ran inside `unshare -rn`.
- The machine was shared with other agents' builds (load average about 2–5), so treat
  differences of about ±10 ms (native) or ±100 ms (OMP) as noise.

### Results (10 reps per row)

| scenario | agent | n | ok | wall ms p50 | wall ms p90 | to 1st req ms p50 | tool gap ms p50 | exit after answer ms p50 | RSS MB p50 | tree RSS MB p50 | detached RSS MB p50 | CPU ms p50 | turns | req bytes p50 | 1st req bytes |
|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|
| startup version cold | omp-ts | 10 | 10 | 874 | 944 | - | - | - | 210 | 210 | - | 964 | - | - | - |
| startup version warm | omp-ts | 10 | 10 | 848 | 904 | - | - | - | 209 | 209 | - | 945 | - | - | - |
| startup help cold | omp-ts | 10 | 10 | 905 | 990 | - | - | - | 208 | 208 | - | 1009 | - | - | - |
| startup help warm | omp-ts | 10 | 10 | 885 | 956 | - | - | - | 210 | 210 | - | 962 | - | - | - |
| task hello cold | omp-ts | 10 | 10 | 1765 | 1815 | 1643 | - | 117 | 379 | 380 | - | 2329 | 1 | 35335 | 35335 |
| task hello warm | omp-ts | 10 | 10 | 1706 | 1972 | 1580 | - | 122 | 361 | 362 | - | 2341 | 1 | 35335 | 35335 |
| task edit warm | omp-ts | 10 | 10 | 3395 | 4434 | 1662 | 95 | 102 | 423 | 710 | 255 | 4049 | 4 | 142971 | 35332 |
| task multi warm | omp-ts | 10 | 10 | 3950 | 4310 | 1616 | 72 | 95 | 489 | 685 | 244 | 4399 | 8 | 291101 | 35335 |
| resume -c | omp-ts | 10 | 10 | 1916 | 2007 | 1702 | 107 | 107 | 385 | 386 | - | 3106 | 2 | 72922 | 36333 |
| compact | omp-ts | 10 | 10 | 2145 | 2330 | 1594 | 21 | 79 | 412 | 412 | - | 3556 | 11 | 635216 | 35371 |
| compact-async | omp-ts | 10 | 10 | 2175 | 2341 | 1596 | 17 | 109 | 405 | 406 | - | 3740 | 11 | 1345171 | 35389 |
| subagents task | omp-ts | 10 | 10 | 4369 | 5754 | 1665 | 1304 | 110 | 555 | 739 | 216 | 5848 | 3 | 110517 | 35329 |
| startup version cold | omp-ts-6tools | 10 | 10 | 823 | 844 | - | - | - | 208 | 208 | - | 928 | - | - | - |
| startup version warm | omp-ts-6tools | 10 | 10 | 839 | 873 | - | - | - | 207 | 207 | - | 924 | - | - | - |
| startup help cold | omp-ts-6tools | 10 | 10 | 866 | 908 | - | - | - | 212 | 210 | - | 976 | - | - | - |
| startup help warm | omp-ts-6tools | 10 | 10 | 854 | 885 | - | - | - | 209 | 208 | - | 945 | - | - | - |
| task hello cold | omp-ts-6tools | 10 | 10 | 1738 | 1818 | 1615 | - | 117 | 348 | 349 | - | 2575 | 1 | 19791 | 19791 |
| task hello warm | omp-ts-6tools | 10 | 10 | 1697 | 1789 | 1566 | - | 121 | 340 | 341 | - | 2463 | 1 | 19791 | 19791 |
| task edit warm | omp-ts-6tools | 10 | 10 | 3396 | 4578 | 1699 | 92 | 101 | 390 | 661 | 256 | 4047 | 4 | 80795 | 19788 |
| task multi warm | omp-ts-6tools | 10 | 10 | 4166 | 4422 | 1634 | 74 | 107 | 544 | 664 | 216 | 5032 | 8 | 166749 | 19791 |
| resume -c | omp-ts-6tools | 10 | 10 | 1833 | 1901 | 1599 | 122 | 97 | 387 | 387 | - | 3096 | 2 | 41848 | 20796 |
| compact | omp-ts-6tools | 10 | 10 | 2037 | 2088 | 1526 | 8 | 88 | 399 | 400 | - | 3540 | 11 | 518083 | 19809 |
| compact-async | omp-ts-6tools | 10 | 10 | 2184 | 2236 | 1603 | 19 | 103 | 395 | 396 | - | 3714 | 11 | 959408 | 19827 |
| startup version cold | omp-native-keyfix | 10 | 10 | 25 | 46 | - | - | - | 23 | 17 | - | 23 | - | - | - |
| startup version warm | omp-native-keyfix | 10 | 10 | 36 | 49 | - | - | - | 23 | 17 | - | 35 | - | - | - |
| startup help cold | omp-native-keyfix | 10 | 10 | 36 | 51 | - | - | - | 23 | 17 | - | 35 | - | - | - |
| startup help warm | omp-native-keyfix | 10 | 10 | 26 | 39 | - | - | - | 23 | 17 | - | 26 | - | - | - |
| task hello cold | omp-native-keyfix | 10 | 10 | 94 | 101 | 81 | - | 9 | 25 | 35 | - | 98 | 1 | 34901 | 34901 |
| task hello warm | omp-native-keyfix | 10 | 10 | 84 | 86 | 75 | - | 8 | 25 | 35 | - | 92 | 1 | 34901 | 34901 |
| task edit warm | omp-native-keyfix | 10 | 10 | 137 | 144 | 73 | 16 | 13 | 25 | 45 | - | 143 | 4 | 141219 | 34898 |
| task multi warm | omp-native-keyfix | 10 | 10 | 213 | 235 | 76 | 5 | 13 | 27 | 60 | - | 215 | 8 | 287613 | 34901 |
| resume -c | omp-native-keyfix | 10 | 10 | 112 | 121 | 73 | 29 | 11 | 25 | 41 | - | 116 | 2 | 71984 | 35869 |
| compact | omp-native-keyfix | 10 | 10 | 216 | 263 | 78 | 9 | 13 | 27 | 44 | - | 211 | 11 | 560783 | 34919 |
| compact-async | omp-native-keyfix | 10 | 10 | 207 | 221 | 71 | 9 | 11 | 27 | 44 | - | 202 | 11 | 561005 | 34937 |
| subagents task | omp-native-keyfix | 10 | 10 | 1191 | 1201 | 79 | 549 | 13 | 27 | 110 | - | 281 | 3 | 107160 | 34895 |

Median gap per tool step, in ms:

| agent | edit: read, edit, bash | multi: grep, read, edit, edit, write, glob, bash | resume: read | subagents: task, wait |
|---|---|---|---|---|
| omp-ts | 95, 72, 1428 | 76, 73, 71, 86, 27, 13, 1890 | 107 | 308, 2298 |
| omp-ts-6tools | 92, 73, 1419 | 74, 66, 84, 120, 11, 10, 2111 | 122 | - |
| omp-native-keyfix | 25, 5, 17 | 23, 4, 5, 4, 5, 10, 71 | 29 | 29, 1069 |

#### Token efficiency

The first request is split into system text, tool schemas and messages. Bytes are UTF-8;
tokens are estimated as bytes/4.

| task | agent | 1st req bytes | system | tools | messages | tools offered | req bytes total | ≈tokens total |
|---|---|---|---|---|---|---|---|---|
| hello | omp-ts | 35335 | 14357 | 20796 | 618 | 11 | 35335 | 8834 |
| hello | omp-ts-6tools | 19791 | 10293 | 9062 | 570 | 6 | 19791 | 4948 |
| hello | omp-native | 34901 | 11460 | 23507 | 564 | 15 | 34901 | 8725 |
| edit (4 turns) | omp-ts | 35332 | | | | | 142971 | 35743 |
| edit (4 turns) | omp-ts-6tools | 19788 | | | | | 80795 | 20199 |
| edit (4 turns) | omp-native | 34898 | | | | | 141219 | 35305 |
| multi (8 turns) | omp-ts | 35335 | | | | | 291101 | 72775 |
| multi (8 turns) | omp-ts-6tools | 19791 | | | | | 166749 | 41687 |
| multi (8 turns) | omp-native | 34901 | | | | | 287613 | 71903 |

Schema bytes for the six shared tools:

| agent | bash | read | edit | glob | grep | write | total |
|---|---|---|---|---|---|---|---|
| OMP | 3691 | 1684 | 1513 | 945 | 769 | 448 | 9050 |
| native | 825 | 1461 | 1057 | 1071 | 1160 | 625 | 6199 |

The native agent's other tools add 17.3 KB:

| task | ask | lsp | todo | debug | propose-improvement | wait | eval | recall |
|---|---|---|---|---|---|---|---|---|
| 4014 | 3623 | 2817 | 2268 | 2262 | 984 | 578 | 388 | 344 |

#### Editing accuracy

Each case is a read followed by one identical scripted edit call. A pass means the file ends
byte-for-byte as expected; for the refusal cases, a pass means the file is unchanged. 10 reps
per case and agent; every run completed the protocol.

| mode | cases | omp-ts | omp-ts-6tools | omp-native |
|---|---|---|---|---|
| replace | 14 | 140/140 | 140/140 | 140/140 |
| hashline | 14 | 140/140 | 140/140 | 120/140 |

The **replace** cases are:

- a single-line edit, a multi-line block and `replace_all`;
- two refusals: an ambiguous match and a missing match;
- deleting lines;
- a CRLF file, edited with an LF `old_string`, single-line and multi-line;
- UTF-8 and emoji;
- a file with no final newline;
- `$&`, `$1` and `$$` in `new_string`;
- tabs;
- an indentation mismatch that needs fuzzy matching;
- a markdown bullet.

All 14 end with identical bytes in both agents.

The **hashline** cases are:

- `PUT N.=N`, `PUT N.=M` with a longer body, `PUT <1`, `PUT >2`, `PUT >$` and `CUT 1.=3`;
- two ops in one section;
- a `+` blank row and a `++` literal row;
- a stale tag (`#0000`), which must be refused;
- a CRLF file, a file with no final newline, and UTF-8;
- a block locator (`PUT 10*:`);
- a register move (`CUT 3.=3 @g` then `PUT <1 @g`).

Hashline results:

- The snapshot tags are identical between the agents. The same `#TAG` appears in both
  agents' read results, so the replayed patch is valid for both.
- The native agent passes 12 of 14 cases. It refuses the block locator and the register
  move with its documented "not available here" errors and leaves the file unchanged.

Tool-result text:

- All 28 **read** results are byte-identical across the three agents.
- Of the **edit** results, 20 of 28 are identical, including both refusal messages and the
  stale-tag error.
- Two differ because of the unsupported block and register operations.
- The other six differ only in the post-edit preview window: replace `delete-lines`,
  `no-final-newline` and `markdown-bullet`; hashline `cut-range`, `blank-and-literal-plus`
  and `no-final-newline`.
  - After a deletion at line 1, OMP shows the 4 lines that follow; native shows 2.
  - After an append at end of file, OMP shows 3 lines before; native shows 2.
  - After an insertion in markdown, OMP continues to the end of the section, with a `…`
    elision; native stops 2 lines after.
- Full texts are in `OUT/edits.md`.
- Wall time per edit case, p50: OMP 1.8–2.0 s; native 116 ms. The edit tool step itself
  takes 72–79 ms on OMP and 4 ms native.

#### Resume, compaction, subagents

| resume (`-c -p`) | wall ms p50 | to 1st req ms p50 | 1st req bytes | messages carried |
|---|---|---|---|---|
| omp-ts | 1916 | 1702 | 36333 | 10 |
| omp-ts-6tools | 1833 | 1599 | 20796 | 10 |
| omp-native | 112 | 73 | 35869 | 10 |

| compaction (10 × 6 KB reads, 32k window) | compacted | summary requests | peak req bytes | 1st req after summary | req bytes total |
|---|---|---|---|---|---|
| compact (async off): omp-ts | 10/10 | 3 | 62370 | 41013 | 635216 |
| compact (async off): omp-ts-6tools | 10/10 | 3 | 62361 | 25502 | 518083 |
| compact (async off): omp-native | 10/10 | 2 | 61918 | 40561 | 560783 |
| compact-async (OMP defaults): omp-ts | 0/10 | 10 | 88660 | - | 1345171 |
| compact-async (OMP defaults): omp-ts-6tools | 0/10 | 8 | 73098 | - | 959408 |
| compact-async (OMP defaults): omp-native | 10/10 | 2 | 61936 | 40579 | 561005 |

| subagents (3 children × `sleep 1`) | wall ms p50 | children span ms | children overlap ms | child requests | child req bytes | tree RSS MB p50 |
|---|---|---|---|---|---|---|
| omp-ts | 4369 | 2334 | 2113 | 9 | 189437 | 739 (+216 detached) |
| omp-native | 1191 | 1049 | 1032 | 6 | 122001 | 110 |

**Resume.** Both agents reopen the newest session of the directory and resend the same 10
messages. Native resumes in 112 ms; OMP takes 1.9 s.

**Compaction.**

- With synchronous compaction, both agents compact at the same point: before the 7th
  request, at about 62 KB.
- The next request is 41.0 KB on OMP and 40.6 KB native. Native's compaction follows OMP's
  soft method, a summary plus a short summary.
- OMP first tries a handoff document (its `methodOrder`). It falls back to the summary,
  presumably because the scripted handoff text is not acceptable to it. That is the third
  summary request.
- With OMP's default asynchronous compaction, OMP 19.8.2 speculatively requests a handoff
  after every turn once the context is in the lead band. It never splices one in during
  this task, so the history is never compacted and the run sends 2.1× the bytes.
  - This may be specific to the scripted handoff reply.
  - The native agent has no speculative mode, so it ignores `compaction.asyncEnabled` and
    compacts synchronously either way.

**Subagents.**

- Both agents run the three children concurrently.
- In OMP, each child's bash call takes about 2 s (`[took 2.05s]`) because the first bash of
  the process starts the daemon. Each OMP child also makes one tool-less request (the
  child's prompt alone, 1.2 KB) before its first turn.
- Native children each make 2 requests; OMP children make 3.
- Native finishes the whole scenario in 1.19 s, about 1 s of which is the children's
  `sleep`.

### Deltas against the first round (native rows; OMP is unchanged within noise)

| metric | first round (`run`, Prime prompt, sources) | image round (`-p`, image) | this rerun (`-p`, image, OMP prompt + 15 tools) |
|---|---|---|---|
| `--version` p50 cold | 115 ms (usage, exit 2) | 22 ms | 25 ms |
| hello wall p50 (warm) | 133 ms | 65 ms | 84 ms (keyfix) / 72 ms (plain, no key) |
| spawn to 1st request | 123 ms | 54 ms | 75 ms (keyfix) / 59 ms (plain) |
| edit task wall p50 | 198 ms | 102 ms | 137 ms |
| multi task wall p50 | 250 ms | 189 ms | 213 ms |
| first request | 10.5 KB (2.8 system + 7.6 tools) | 31.2 KB | 34.9 KB (11.5 system + 23.5 tools) |
| multi total bytes | 92 KB | - | 288 KB (OMP 291 KB; OMP 6-tool 167 KB) |
| RSS / tree RSS (multi) | 22 / 53 MB | 25 MB | 27 / 60 MB |

Reading the deltas:

- The native first request is now about the size of default OMP's: 34.9 KB against 35.3 KB.
  - The system prompt is 2.9 KB smaller.
  - The tool schemas are 2.7 KB larger, because native offers 15 tools against OMP's 11.
- Relative to the image round, about 15 ms of the hello time is the keyfix workaround. The
  remaining few ms are the larger prompt and tool set.
- The native multi-turn advantage in bytes is gone: 288 KB against OMP's 291 KB.
- On latency, native is still 20× (hello) to 18× (multi) faster than OMP. Peak RSS is 14–19×
  lower: 25–27 MB against 360–490 MB, and OMP also leaves a 216–255 MB detached daemon.

### Bugs and gaps found in the native binary

1. **The embedded-image binary never binds OMP's keys.** No `Authorization` header is sent
   for models.yml `apiKey`, and agent.db keys are affected the same way.
   - Cause: `load_omp_credentials` (`omp_data.odin`, `startup_facts`) evaluates
     `agent/json.janet`, `agent/yaml.janet` and `agent/omp-config.janet` from `root`. Without
     `OMP_ROOT`, `root` is the executable's directory, which for an installed binary has no
     `agent/`. The read fails and the function returns silently.
   - With `OMP_ROOT=omp`, or with `agent/` beside the binary, the header is sent.
   - Repro: the `omp-native` command above. All 20 hello runs fail only with
     `Authorization ['None']`. `server.jsonl` `headers` shows no `authorization`.
     `OMP_CREDENTIAL_BINDINGS=BENCH_KEY=http://127.0.0.1:PORT` does not help.
2. **`ask` is offered under `-p`.** Nobody can answer it there; OMP does not offer it
   (`Tool ask not found`). A call prints the question form to stderr and returns
   `Ask tool was cancelled by the user`.
   - Repro: `--only tasks --tasks probe-ask` with both agents.
   - `cli.janet` passes `:can-ask (not print-mode)`, but `daemon.janet` `agent-for` always
     passes an `:ask` function, so `assembly.janet` offers the tool.
3. **No tool allowlist.** `--tools` accepts only `eval` or `omp`. `-p` always offers
   ask/lsp/debug/eval/recall/propose-improvement, which is 17.3 KB of schemas beyond the six
   file and shell tools. There is no way to match `omp --tools read,edit,...`.
4. **Edit-result preview context differs from OMP** in 6 of 28 cases (listed above). The
   file bytes are identical in all of them; only the text the model sees differs.
   *Fixed in slice 20* (OMP's jsdiff runs, block-boundary rows and compact preview ported):
   `--only edits` now gives 28/28 identical edit results.
5. **Hashline block locators (`N*`) and registers (`@name`) are unsupported.** This is a
   documented gap. Those calls are refused, so native passes 120/140 hashline runs against
   OMP's 140/140. *Fixed in slice 20*: native passes 140/140 hashline runs with OMP's
   result texts (native needs the grammars on `OMP_GRAMMAR_PATH`, which the harness now
   passes on).
6. **Compaction has no asynchronous or handoff path.** `compaction.asyncEnabled` and
   `methodOrder` are ignored. Native always runs OMP's synchronous soft summary. This is a
   behaviour difference rather than a defect in this scenario.

### Caveats

- **Workaround in the numbers.** The native rows use the keyfix layout. Its roughly 15 ms
  startup cost disappears, and so does the workaround, once bug 1 is fixed. Plain
  `omp-native` produced identical requests apart from the header.
- **Tool sets differ.** Native has no `web_search` but has ask, lsp, debug, recall and
  propose-improvement. OMP ran with `--no-lsp`.
- **Edit cases are scripted.** The fuzzy-indent case passes in both agents with the same
  bytes. Expected bytes were written by hand from the intended change, and OMP's result
  agreed with every one of them.
- **Compaction depends on the scripted replies.** The fake model's handoff and summary text
  is a fixed one-liner. OMP's handoff-then-fallback and its async behaviour may differ with a
  real model's handoff document.
- **Same limits as before.** Token counts are bytes/4. The only dialect is OpenAI Chat
  Completions streaming. Both builds are `-debug`, and OMP runs from TypeScript through Bun.

## Janet harness (slice 32, 2026-12-18)

`omp_bench.py` was ported to Janet (`bench.janet` entry and suites, `core.janet` server and
measurement, `tasks.janet` task sets as data) and deleted. Before deleting it, both
harnesses ran the same reduced set back to back on the same machine and binaries:
`--agent omp-ts=… --agent omp-native=… --reps 3 --only startup,oneshot,tasks,edits
--tasks edit,multi` (`omp-native`: worktree `tembo/omp-bench` debug build; the keyfix
workaround is no longer needed). The Janet run used GNU time 1.10 for RSS and CPU.

| row (p50) | Python: omp-ts | Janet: omp-ts | Python: native | Janet: native |
|---|---|---|---|---|
| `--version` cold / warm (ms) | 826 / 902 | 821 / 860 | 28 / 29 | 58 / 55 |
| `--help` cold / warm (ms) | 981 / 993 | 805 / 847 | 51 / 51 | 56 / 27 |
| hello cold / warm wall (ms) | 1808 / 1781 | 1646 / 1545 | 95 / 86 | 72 / 92 |
| edit wall / tool gap / exit after answer (ms) | 3305 / 113 / 106 | 3230 / 100 / 88 | 124 / 13 / 10 | 139 / 16 / 15 |
| multi wall (ms) | 3879 | 4082 | 212 | 214 |
| edit RSS / tree RSS (MB), CPU (ms) | 403 / 685, 4051 | 405 / 668, 4270 | 27 / 45, 126 | 27 / 47, 120 |
| first request: system / tools bytes | 14357 / 20796 | 14357 / 20796 | 11488 / 22458 | 11488 / 22458 |
| edit cases: files as expected | 84/84 | 84/84 | 84/84 | 84/84 |
| edit case wall / edit step (ms) | 1816 / 73 | 1765 / 69 | 118 / 8 | 131 / 10 |

- **Correctness is identical.** Every run was correct under both harnesses. `edits.md` (every
  read and edit result text of both agents, all 28 cases) is byte-identical between them.
  Request bytes differ only by the length of the `--out` path in the prompt.
- **Timings are in the same range** as each other and as the 10-rep rerun above.
  - Native `--version`/`--help` is bimodal on this machine: about 22–26 ms or 50–55 ms. A bash
    loop, Python `subprocess` and Janet `os/execute` all show the same split, so a 3-rep median
    can land on either mode.
  - Two interleaved native-only runs per harness (5 reps, P J P J) agree:
    - edit wall: Python 141 / 155 ms, Janet 162 / 169 ms;
    - tool gap: 18 / 18 ms against 17 / 20 ms;
    - exit after answer: 14 / 15 ms against 14 / 17 ms;
    - hello: 73–94 ms in both.
  - The Janet server takes 2.2–2.5 ms per request (t_recv to t_done) against Python's 1.2 ms,
    mostly decoding the JSON body with `agent/json.janet`. That is about 1 ms more per
    model turn.
- **Differences by design.**
  - `multi`'s bash step no longer runs `python3 -c ast.parse`. It runs
    `grep -c '^def '`, so native multi is about 30 ms faster and its tree RSS about 10 MB
    lower.
  - RSS comes from GNU time (`wait4`, as before). Python's `ru_maxrss` of a forked child
    counted the Python parent's pages, so it showed native startup at 20 MB; GNU time shows
    18 MB. CPU from GNU time has a resolution of 10 ms.
- **Fixed on the way: the server log.** The log is now truncated when the server starts. The
  Python server appended to an existing `server.jsonl`, so reusing `--out` doubled every run's
  turn count.
- **Fixed on the way: a race.** The runner now reads the log behind a barrier
  (`GET /bench/sync` waits until every received request is logged). Logging after the
  response could otherwise race the agent's exit.
- **Found, native: an extra model turn in subagents.** The native agent sometimes sends one
  more request after its final answer in the `subagents` scenario ("4 model turns, expected
  3"). This happened in 3 of 5 runs under the Python harness and 1 of 5 under Janet, against
  10/10 correct in the rerun above. It is the agent, not the harness, and is left open in the
  ledger.

Commands:

    janet omp/bench/bench.janet omp --agent omp-ts=/tmp/omp-orig/node_modules/.bin/omp \
        --agent omp-native=/workspace/wt-bench/omp-bin --reps 3 \
        --only startup,oneshot,tasks,edits --tasks edit,multi --out /tmp/jb/qa-janet-final \
        --time /nix/store/…-time-1.10/bin/time
    # (python3 -I omp/bench/omp_bench.py with the same arguments, before its deletion)
