# pa-perf

The prime-agent performance tooling: a deterministic corpus generator over
the product's real on-disk layout, and a pty bench harness that drives the
REAL release binary (`target/release/prime-agent`) headlessly. A dev/CI
crate at the top of the workspace dependency graph — nothing depends on it,
and it never ships (the release lanes build `-p pa-cli --bin prime-agent`
only).

## Scope and non-goals

- Scope: faking realistic agent-dir state at scale (sessions, subagent
  trees, artifacts, the spawn ledger, the cwd project tree), and measuring
  the interactive surfaces (start, agents view, open/switch session,
  @ completion) through the real binary.
- Scope, too: the harness-eval numbers of saved sessions (`session-metrics`)
  and their aggregation over benchmark trials (`trials`), offline from the
  session files a run left.
- Scope, too: the kernel's differential harness over real cells
  (`kernel-cells`): every `eval` cell of saved sessions run on the Steel
  kernel and on Chez by pa-core's `kernel::scheme::diff`.
- Non-goals: benchmarks of provider/LLM paths (the harness stays offline;
  `trials` reads sessions someone else ran and never calls a model), any
  benchmark detection or behaviour keyed to a benchmark, and any
  product-code changes. The new `vt100` screen-model dependency
  is described below; clap and nix were already in the tree.

## The corpus generator

```
pa-perf corpus --profile medium --out DIR [--seed N] [knob overrides]
```

`DIR` must be absent or empty. A populated output is rejected before any writes,
so stale sessions cannot enter the new corpus or its restore baseline. Choose a
fresh directory for another standalone generation. The suite command can be run
again in the same output: it replaces only its own corpus directories after
verifying their manifests, and refuses unrelated populated directories.

Writes the product's real layout under `DIR/`:

```
DIR/
  corpus.json                      # manifest: counts, needle markers, the file-set baseline, the agent database
  project/                         # the sessions' cwd + @-completion tree
  agent-db/                        # the pristine pre-imported agent database (agent.db + its WAL)
  agent/                           # point PRIME_AGENT_CODING_AGENT_DIR here
    settings.json                  # onboarding pre-answered, traces off
    sessions/<uuid>.jsonl          # current-format session files (flat; read-only once imported)
    sessions-archive/<uuid>.jsonl
    rlm-ledger/<hash16>.jsonl      # written through pa-core's RlmSpawnLedger
    session-artifacts/...          # kernel-state stubs, harness/, sub-<id>/ trees
```

### The pre-imported agent database

A real agent dir holds its history in `agent.db` after its first boot: the
daemon's boot import (`pa_core::session::boot_import`) copies the session
trees' JSONL transcripts and the agent-state files (schedules, harness
stores) into the database once, in the background, and makes each original
read-only. A corpus of bare JSONL files would make every measured launch
pay that one-time migration again (about 286 MB on medium, 9.7 GB on large),
so every corpus carries its database:

- `pa-perf corpus` and `pa-perf run` build it once per corpus, right after
  generation, with the product's own import functions in the boot import's
  order (`import_session_trees`, then `import_agent_state`). They run in a
  child `pa-perf` process (the hidden `import-agent-db` command) because
  the transcript store is chosen once per process; its environment is clean,
  as the bench daemon's is, so the database lands in the corpus's agent dir.
  No byte of it is hand-written.
- The database files then move to `DIR/agent-db/`, outside the agent dir,
  and the manifest records them (`agent_db.snapshot`) with every corpus file
  the import moved (`agent_db.imported`).
- The database is built by pa-perf's own pa-core. A binary from another
  revision opens it through its own migrations, as an upgraded install
  would.

Row payloads are serialized from the product's own types (pa-types message
shapes in the `pa_types::session::FileEntry` rows and header that pa-core's
session manager writes, serialized the way it serializes them) — no hand-copied JSON. Entry ids are counter-based unique 8-hex: the
product's own ids are uuid4 prefixes with a 100-try collision check, which
collide around ~22K rows and silently break branch reconstruction.

### Knobs

`--profile small|medium|large|xl` picks the defaults; every knob overrides:

| flag | meaning | small | medium | large | xl |
|---|---|---|---|---|---|
| `--sessions` | top-level sessions | 10 | 100 | 1,000 | 2,500 |
| `--rows` | rows per session | 100 | 2,000 | 10,000 | 400 |
| `--huge-rows` | rows of the huge marker session | 2,000 | 4,000 | 20,000 | 2,000 |
| `--child-rows` | rows per subagent child | 40 | 100 | 150 | 80 |
| `--fanout` | children per parent per level | 2 | 3 | 3 | 2 |
| `--depth` | subagent tree depth | 2 | 2 | 3 | 2 |
| `--tree-parents` | sessions growing a tree | 2 | 5 | 8 | 10 |
| `--wide-children` | one parent's direct children (the operator's ~110-wide real parent) | 0 | 0 | 110 | 0 |
| `--archive` | sessions in sessions-archive/ | 3 | 20 | 200 | 500 |
| `--cwd-files` | files in the project tree | 200 | 2,000 | 4,000 | 2,000 |
| `--artifacts` | per-session artifact partitions (on/off) | on | on | on | on |
| `--cache` | cold/warm (see below) | cold | cold | cold | cold |
| `--seed` | the deterministic seed | 7 | 7 | 7 | 7 |

Total rows: small ~3.5K, medium ~250K, large ~10.1M, xl ~1.2M (medium is
~210 MB on disk; large ~3.5 GB; xl ~1 GB, generated in ~5 s).

### Determinism

Same seed + same canonical path => a byte-identical tree, file mtimes
included (roster order is mtime-desc). Two stamps are the product writer's
own wall clock and are excluded from that contract: the ledger records'
`at` fields, and the corpus-root path embedded in child headers/ledger
records (`parentSession`/`child` are canonical paths).

### Caches (cold vs warm)

- `--cache warm` runs the product's own `pa_core::session::window::WindowedSessionStore::open`
  over every openable session file, writing real `<id>.window-cache.json`
  sidecars. It runs in the import's process after the import, so each
  sidecar certifies the database's transcript (a sidecar written over the
  JSONL file would not match the imported one). On a real store warm
  window-cache sidecars are the common state (the operator's live store:
  71 of 111 sessions carry one).
- The `<id>.info-cache.json` sidecar is written only at a session lease's
  release (no public writer), so generated corpora carry none —
  matching real stores (9 of 111). The `agents-view-warm` scenario measures
  the warm scan via the daemon's in-process cache instead.
- `pa-perf run` generates BOTH corpora (cold for the cold scenarios, warm
  for warm-start/warm-ready) — every scenario runs on the state it needs.

## The bench harness

```
# the whole suite (CI + make perf): generates the corpora, routes every
# scenario to the corpus state it needs, writes one results/<scenario>.json
pa-perf run --binary target/release/prime-agent --profile medium --out DIR [--runs N]

# one scenario over one corpus (investigation)
pa-perf bench --binary target/release/prime-agent --corpus DIR --scenario S --runs 10 --json OUT
```

Every run waits on the runtime daemon's socket (`daemon2.sock` beside the run's socket) and
stops it with wire2's `daemon.shutdown`.

Scenarios (timed from a triggering action to an observable needle — literal
paints as byte needles, cell-diffed content through a vt100 screen model;
the liveness deadline only fails broken runs). The `agent.db` column is the
state each launch starts from: `imported` is the pristine pre-imported
database (the agent dir after its first boot, every imported original
read-only), `none` is no database and the originals writable (the agent dir
before its first boot):

| scenario | corpus | agent.db | trigger -> needle |
|---|---|---|---|
| `cold-start` | cold | imported | exec -> the chat first paint (the splash paints before any daemon work — the product's own paint contract) |
| `cold-ready` | cold | imported | the same launch, exec -> the tray's context pill, the first attach-only content (daemon spawn + session create + attach included) |
| `cold-import` | cold | none | exec -> the end of the boot import the TUI's fresh daemon runs in the background: every file the corpus's pre-import moved (`agent_db.imported`) is read-only again, which the import makes each original once its copy commits (a watcher thread stamps it, 5 ms resolution) |
| `cold-import-ready` | cold | none | the same launch, exec -> the attach pill while that import runs (its first-paint column is the splash) |
| `warm-start` | warm | imported | exec -> first paint, daemon pre-started |
| `warm-ready` | warm | imported | the same launch, exec -> the attach pill |
| `agents-view` | cold | imported | left-arrow -> the settled first catalog page (`Inactive (N)` plus the `M older sessions not loaded` footer account for every session) in the screen model |
| `agents-view-warm` | cold | imported | the same daemon's second populate (its in-process scan cache warm) |
| `open-session` | cold | imported | `--resume <huge session>` -> the huge session's tail marker (the final user row; its reply is one line) |
| `session-switch` | cold | imported | enter on the uniquely-filtered switch-b row -> B's transcript marker (the final user row; its reply is one line) |
| `at-completion` | cold | imported | the `@` keystroke -> the first completion menu row |
| `transcript-paging` | cold | imported | `--resume <huge session>`, then 20 PageUps: each keystroke -> the first frame whose topmost block ordinal is above the previous frame's (one sample per page) |
| `transcript-top` | cold | imported | `--resume <huge session>`, then the `tui.viewport.top` key -> the first frame showing the session's first block (ordinal 0); the head is never in the attach tail, so this is a daemon page fetch |
| `idle-cost` | cold | imported | owned daemon + TUI, ready, then a 30 s idle window: CPU ms (utime+stime) of the daemon, its descendants, and the TUI, plus their context switches (medium only, Linux only) |
| `first-eval` | cold | imported | daemon wire, no TUI: the `create` command -> the first `eval` result event of the new session, on a daemon started just before (session build + the in-process Scheme engine + the cell; the daemon's spare engine may still be building) |
| `warm-first-eval` | cold | imported | the same measurement on a daemon that reports a built spare engine (`spareKernels` above zero in its `sessions.list` answer): what a session started on a running daemon waits for |
| `subagent-first-eval` | cold | imported | daemon wire: a parent cell's `rlm-spawn` -> the child's first `eval` cell end (both stamps are the kernels' own wall clocks; the child's task is delivered when the spawning cell returns) |

Before this harness kept the database, every launch deleted `agent.db` and
so ran the whole boot import while it was measured; `cold-import` and
`cold-import-ready` are that state, now measured on purpose and apart from
the gated marks.

The kernel scenarios drive the runtime daemon over wire2 (`session.create`, a publish on
`agent/<id>/input`, the eval cell's events on `agent/<id>/stream`, `spareKernels` in
`sessions.list`) with a faux-scripted session (`{"engine": "faux"}` scripts in the daemon's
environment, which it runs per session: the real agent
loop and the real kernel behind the `eval` tool, with only the provider
scripted), so they stay offline and need no setup: the kernel is built into
the binary. Each run starts its own daemon, which hosts the session in its
own process. The cold corpus only supplies the isolated agent dir and the
project cwd (the numbers do not depend on the corpus size).

First paint: `agents-view` and `agents-view-warm` also record the first
usable paint of the same run (`first_paint`: the first frame whose roster
lists a loaded row); the median stays the settled mark the baseline keys
mean. `cold-start`/`cold-ready` (and `warm-*`) are already a
first-paint/ready pair from one launch. `open-session` and `session-switch`
have no separate first paint: their marker is the first usable frame.

Block ordinals: the corpus prefixes every generated text block of the huge
session with `ord<n>`, `n` counting up from 0 in transcript order. The 20
PageUps stay inside the attach tail (the daemon serves the last 512
messages), so `transcript-paging` measures the TUI's own scroll and render;
`transcript-top` measures the daemon's head-page fetch (`get_messages`).

Stall gauge (`worst_gap`): each run's longest no-output stretch inside its
measured windows (trigger -> mark). The report prints its p95 and max; it
never gates.

idle-cost walks `/proc` from the owned pids down
(`/proc/<pid>/task/*/children`, never by name) and sums CPU ticks (`stat`)
and context switches (`task/*/status`) over the processes alive at the
window's end; a process that exits inside the window is not counted, and
the run fails if the daemon or the TUI exits. It runs once per suite on the
medium leg: `pa-perf run` skips it elsewhere and on non-Linux, and
`bench --scenario idle-cost` errors on non-Linux. CPU resolution is one
clock tick (10 ms at 100 Hz).

Screen needles see only completed frames: the chat surface brackets its
paints in synchronized output (mode 2026), and the terminal the bench
presents as (ghostty) shows such a frame only at its end. The agents view
paints unbracketed, so its needles see bytes as they arrive.

Mechanics (the repo's pty-e2e discipline): the TUI child runs in its own
session with NO controlling tty (`setsid` pre-exec; vendored crossterm
falls back to the stdio pty), 120x36, kitty probe answered identically every
run, `PRIME_AGENT_CODING_AGENT_DIR` + `--daemon-socket` isolate it, and the
env is rebuilt from scratch (no ambient credentials leak in). Between runs
the harness waits for the last launch's daemon to exit (its
`runtime-daemon.lock` released), restores the corpus to the manifest's file
set (the product's new session files, sidecars, logs, leases, and the
write-ahead log the last launch wrote are deleted), then puts back the agent
database the scenario starts from: the pristine snapshot from `agent-db/`
with the imported originals read-only, or (cold-import) none with them
writable. The snapshot's write-ahead log is copied in every time; its
database file (about 14 GB on `large`) only when the live copy may have
changed: on Linux an inotify watch on the live copy's inode, set as it is
copied in, proves a launch wrote nothing to it (no write, truncation,
rename or removal, the same inode at the snapshot's length, and once no
process holds it open, so a daemon still exiting cannot write it later), and
a proven copy is kept (a cold-import launch parks it beside the snapshot by rename).
Anything else is copied again, and without inotify every run copies. So
every run measures identical state and no run leaks state into the next. A
discarded warm-up run precedes the samples.

Teardown signals only the harness's own child pids; the daemon stops by the
shutdown protocol and the run FAILS if it keeps accepting — never a
pid/name-based kill.

## report + baseline

```
pa-perf report --baseline crates/pa-perf/baseline.json --results results/*.json [--markdown OUT]
```

Prints the aggregate table (scenario/profile, median, p95, first-paint
median, worst gap p95 / max, baseline, delta), then one line per idle-cost
result (CPU ms and context switches), and exits nonzero ONLY when a
non-report-only median exceeds twice the baseline. The first-paint and
worst-gap columns never gate; scenarios without a baseline entry print as
`(no baseline)`. Noisy scenarios (>20% spread across 3 CI runs) are marked
`report_only` in the baseline: their deltas always print, the gate never
fails. `baseline.json` is committed from CI numbers, not laptop/sandbox
ones. The kernel scenarios (`first-eval`, `warm-first-eval`, `subagent-first-eval`) and the
cold-import pair (`cold-import`, `cold-import-ready`) have no baseline yet: they print
`(no baseline)` and never gate until a CI run supplies one.

## Harness-eval metrics

```
pa-perf session-metrics --session SESSION.jsonl
pa-perf trials --trials DIR --prices PRICES.json [--baseline DIR] [--resamples 400] [--seed 1]
```

`session-metrics` prints `{"runs": [...], "session": {...}}`: one object per
run of the session file (a user message to the end of its turn), computed by
pa-core's `session_engine::run_metrics::transcript_run_metrics`, the same
meter that writes the live `agent run completed` harness properties:
`model_requests` (steps), `failed_model_requests`, `eval_cells`,
`eval_cell_ms`, `tool_calls`, `tool_errors`, `tokens` (`uncached_input`,
`cache_read`, `cache_write`, `output`), `cache_hit_rate` (cache read over
all prompt tokens), `cache_breaks` (requests that re-read more than 1,024
tokens less than the previous request's whole prompt; `null` when the
provider never reported cache tokens), `bash_waits_completed` /
`bash_waits_yielded`, `subagent_spawns` (always `null` offline: the session
file records no spawn), `compactions` (`context_fraction` each: the last
reply's context over the model's catalog window), `end_reason` (`stop`,
`length`, `toolUse`, `error`, `aborted`, `unknown`, `empty`, `loop_guard`)
and `wall_ms` (first to last entry stamp). `session` folds the runs (sums,
and the last run's `end_reason`).

`trials` reads every `*.json` record `{task, attempt, passed, session_file}`
in `DIR` (`session_file` relative to `DIR`), prices each trial's tokens at
the pinned table `{input, cached_input, output}` (USD per million tokens;
cache writes at the input rate) and prints `summary` (with `--baseline`
also `baseline_summary` and `paired`), following FrontierHarness Eval:

- per task: the mean cost, wall time and steps over its attempts;
- pass rate: passes over scored attempts, pooled;
- cost and time per task: the mean of the per-task means; per pass: that
  divided by the pass rate (`null` without passes);
- `steps_per_passed_trial`, `failed_cost_share` (cost of trials that did not
  pass over all cost) and `failed_final_answer_share` (failed trials whose
  last run ended `stop` or `empty`);
- every estimate as `{value, low, high}`: the 95% percentile interval of a
  bootstrap over tasks (`--resamples` draws of the task list with
  replacement, seeded `--seed`; a draw without passes is left out of the
  per-pass intervals);
- `paired`: over the tasks both runs hold, the mean of the per-task
  differences (this run minus the baseline) in pass rate, cost and time,
  bootstrapped the same way.

Grading, infra-failure reruns and the time the verifier took are the
runner's: a record says only whether the attempt passed.

## Local run

`make perf` builds the release binaries and runs the whole suite
(`pa-perf run --profile small`) with the report table printed at the end.
Run it on a quiet machine; the numbers are wall-clock latencies.

## Dependencies

pa-perf adds ONE new third-party dependency: `vt100` (MIT), the screen
model behind the content needles (the agents view's heading counts repaint
as terminal cell diffs, which the raw byte stream cannot see). The crate
never ships — the release lanes build `-p pa-cli --bin prime-agent` only —
and `make deny` stays clean.

## CI

The bench matrix runs all four profiles at 10 runs each; the xl
(2500-session) agents-view populate measures ~2.7 s on an 8-core sandbox.

`.github/workflows/perf.yml`: nightly schedule + workflow_dispatch +
label-gated pull requests (`perf-test` label, [labeled, synchronize] —
labeling is the explicit opt-in). One release build, a bench matrix over
the four profiles, and a report job writing the `$GITHUB_STEP_SUMMARY`
table with the >2x gate.

## Kernel cells (Steel against Chez)

```sh
pa-perf kernel-cells --sessions PATH... [--out REPORT.json] [--limit 25]
make kernel-diff SESSIONS=PATH [OUT=REPORT.json]
```

Each `PATH` is a JSONL session file, a directory of them (walked
recursively), or an agent database (`agent.db`, read from a private copy
with its write-ahead log, so the database itself is never opened). Every
session's `eval` cells, in the order it recorded them, are one sequence:
they run in one session kernel on Steel and in one sandbox on Chez, each in
a fresh empty directory, with every side-effecting call refused
(pa-core's `kernel::scheme::diff`). Cells of the Python kernel's tool are
skipped. The JSON report (every cell with its code, both engines' results
and how they compare) goes to `--out`, or to standard output before the
summary; the summary gives the match rate and the builtins the differing
cells call. Cell contents are written nowhere else.

## Kernel benchmarks (Steel and Chez)

```sh
pa-perf kernel-bench [--engine steel chez] [--scenario first-eval warm-first-eval compute multi-session]
                     [--runs 20] [--sessions 8] [--seconds 5] [--retained-cells 1000000] [--out SERIES.json]
make kernel-bench [ARGS="..."]
```

The session kernel measured inside the pa-perf process (pa-core's
`kernel::scheme::bench`), each scenario on each engine, with every host
request and side-effecting native refused (the cells only compute). It
prints one table row per series (samples, p50, p99, max, mean in ms):

| scenario | measure |
|---|---|
| `first-eval` | a new session's `ensure` -> its first cell's result with no spare engine built (the engine's build included); runs first, while the process keeps no spares |
| `warm-first-eval` | the same with a spare engine built and waiting, as a daemon keeps one |
| `compute` | on one built kernel: a numeric loop (`numeric-loop`) and a list and hash workload (`list-and-hash`) |
| `multi-session` | `--sessions` minus one quiet sessions, each starting a small cell every 10 ms for `--seconds`, alone and then beside one session that keeps `--retained-cells` list cells live and builds and drops lists of 300,000 (on Chez every session shares one heap and its collections) |

The daemon-level kernel scenarios above (`first-eval`, `warm-first-eval`
through the real binary) measure the engine the binary runs; these measure
both engines without a binary. No baseline gates them: release builds on a
quiet machine only.
