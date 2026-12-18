# Benchmark: original OMP (TypeScript/Bun) vs native omp (Odin + Janet)

Both agents run one-shot prompts and scripted tool tasks against the same loopback,
deterministic OpenAI Chat Completions (SSE) model. That model lives in `omp_bench.py --serve`.
No real provider is contacted. By default the whole harness re-executes itself inside
`unshare -rn`, a user and network namespace whose only interface is loopback, so neither agent
can reach the internet. Every run gets a minimal environment with no provider keys and an
isolated `HOME` under `--out`.

## Reproduce

    # original OMP: the published package, run by bun from nixpkgs (bun 1.4.5 here)
    mkdir -p /tmp/omp-orig && cd /tmp/omp-orig && echo '{"name":"omp-orig","private":true}' > package.json
    bun add @oh-my-pi/pi-coding-agent@19.8.2        # bin: node_modules/.bin/omp -> src/cli.ts

    # native omp from this worktree (debug build: build.sh defaults to -debug)
    nix shell nixpkgs#clang nixpkgs#python3 -c /tmp/bw.sh /workspace/wt-bench build-only   # -> omp-bin

    python3 -I omp/bench/omp_bench.py \
        --agent omp-ts=/tmp/omp-orig/node_modules/.bin/omp \
        --agent omp-ts-6tools=/tmp/omp-orig/node_modules/.bin/omp \
        --agent omp-native=/workspace/wt-bench/omp-bin \
        --reps 10 --out /tmp/omp-bench

Options:

- `--net host` skips the namespace.
- `--only startup,oneshot,tasks` and `--tasks edit,multi` select parts of the run.
- An agent is given as `[LABEL:]KIND=BINARY`.

The script writes `OUT/results.json` (every run) and `OUT/summary.md` (the table below). It
exits 1 if any run is incorrect. Each CLI's flags and configuration are in one table, `AGENTS`
in `omp_bench.py`: a command template per scenario (`version`, `help`, `prompt` with
`{prompt}` `{session}` `{ws}`) and a `setup(home, port)` function. When the native CLI gains
OMP's flags (`-p`, `--model`, `--version`), only that entry has to change.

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
- **multi** (8 turns): `grep TODO src`, `read src/a.py`, `edit` (fixes `add`), `edit` (config.ini), `write NOTES.md`, `glob src/*.py`, `bash` (check.sh, grep and `python3 ast.parse`), answer.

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
