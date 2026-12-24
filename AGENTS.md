# AGENTS.md

Development rules for Prime Agent (Rust) on PrimeIntellect-ai/prime-agent, branch `main`.
Every contributor (human or agent) must read this before working on this repo.

## Repository

- **Never set git identity for commits to this repo's history.** Agents must not set
  `user.name`/`user.email` (config or `-c`) or `GIT_AUTHOR_NAME`/`GIT_AUTHOR_EMAIL`/
  `GIT_COMMITTER_NAME`/`GIT_COMMITTER_EMAIL` for commits that land in this repository.
  Those commits carry the identity of the ambient git config. If such a commit fails for a
  missing identity, report it instead of adding config. Allowed: the `*_DATE` variables
  (the golden corpus pins them for reproducibility), throwaway temp repos created by
  tests, and the release automation's bot identity.
- **Never add `Co-authored-by` trailers** — not in commit messages, not in squash
  suggestions, not as attribution for work merged from branches. A PR's commits carry
  one identity: the ambient git config's. Fabricated or hand-written trailers (including
  noreply forms) misattribute commits to unrelated GitHub accounts.
- The repo is PrimeIntellect-ai/prime-agent; the Rust implementation lives on the `main` branch.
- PRs go to the org repo with base `main`:
  `gh pr create --repo PrimeIntellect-ai/prime-agent --base main`.
- CI runs on the org's billing: `.github/workflows/continuous.yml` on `main` pushes and
  `release.yml` on version tags.

## Style and structure

- Workspace crates are prefixed `pa-`. The hard ownership rules: one owned area per crate,
  `odin/ai`, `odin/session`, `odin/events` and `odin/daemon` hold the shared types, cycle-free dependency direction, minimal public APIs,
  no god-modules. The dependency direction is pinned in the Crates table below; each crate's
  README.md states its scope, non-goals, and public API surface.
- Prefer private modules with an explicitly exported public crate API. Internals are `pub(crate)`.
- Aim for files under 2,000 lines, tests included. The 2,000-2,100 range is a soft review
  signal, not a merge limit: when adding to an already-large file, consider splitting by
  responsibility rather than growing it further. Move related tests and docs with extracted code.
- Name modules for what they own, not `utils` or `common`. Follow existing structure: in
  `crates/pa-core/src/kernel/scheme/`, `mod.rs` connects `cell.rs`, `session.rs`, and
  `limits.rs`; put a new kernel concern beside them. In
  `crates/pa-core/src/cron/store/`, `mod.rs` connects `heartbeat.rs`, `jobs.rs`, and
  `session_artifacts.rs`; keep storage work there rather than growing the scheduler.
- Inline format args: always prefer `format!("{x}")` over positional.
- Collapse if statements per clippy::collapsible_if.
- Prefer method references over closures per clippy::redundant_closure_for_method_calls.
- Make `match` statements exhaustive; avoid wildcard arms.
- New traits need doc comments explaining their role and how implementations are expected to behave.
- No opaque positional `bool`/`Option` parameters (`foo(false)` is unreadable). Prefer enums,
  named methods, or newtypes. If you must pass an opaque literal by position, use an exact
  `/*param_name*/` comment matching the callee signature.
- Prefer native RPITIT trait methods with explicit `Send` bounds
  (`fn foo(&self) -> impl Future<Output = T> + Send;`) over `#[async_trait]` or
  `#[allow(async_fn_in_trait)]`. Implementations may use `async fn` when they satisfy the contract.
- No single-use helper methods. Do not create a helper referenced only once.
- Instrument async work at the definition (`#[tracing::instrument(...)]`), not with
  `.instrument(...)` at call sites. Check whether the callee is already instrumented first.

## Change hygiene

- One logical change per PR. Fixes ride with the change that introduced them when possible; a PR
  that mixes a feature with unrelated lint fixes or refactors hides both from review.
- If you change dependencies (`Cargo.toml`), regenerate/commit `Cargo.lock` in the same change.
  A new dependency is an architectural change: state in the PR why the existing crates cannot
  host the functionality, and `make deny` must stay clean for it.
- If a change starts forcing edits across many crate internals, stop and fix the boundary instead.
- Do not commit scripts or tools that no workflow, Makefile target, or other code runs (one-off review, parity, or reproduction scripts). Put their results in the PR body as a one-off run with its command and result, not as coverage.
- Do not commit evidence logs, reports, generated outputs, or local venvs and caches that no code or test reads.

## Tests

- Prefer whole-object equality comparisons over field-by-field checks.
- Do not add tests for statically defined values.
- Do not add negative tests for logic that was removed.
- Bug fixes need a regression test that fails without the fix.
- Keep test code in proportion to the change: one discriminating test per behavior change, not several that pin the same behavior or re-check behavior the PR does not change.
- A new test file must be run by something: a runner, glob, loop, or run-time path in `.github/workflows/` or the Makefile. A name missing from those files can still be reached by a glob or a built path, so check those before calling a test unrun.
- Verifiers over self-assessment: tmux user-level tests, golden corpora replayed against real
  captured data. No lane merges without its verifier passing, rerun by the reviewer where
  feasible.
- Tests must wait for observable readiness, not fixed sleeps or retry-to-green loops. If a
  test must be disabled, give a reason at the test. Use isolated ports and temporary paths, and
  restore shared state. Run focused tests when changing their behavior.

## Lint discipline

- Zero-warning posture: the merge gates run fmt + clippy + tests at `-D warnings`, so a `warn`
  lint is a merge blocker. Keep the enabled set deliberate and selective; enable a new lint family
  only with every current site fixed in the same change.
- Explain lint exceptions next to the `#[allow(...)]` or workspace configuration; keep
  exceptions narrow. Advisory ignores in `deny.toml` need a reason and review date.

## Performance and the critical path

The UI critical path is paint-latency-critical. First paint, and every
frame the user waits on, must never block on network, disk sync, or
background bookkeeping. The launch benchmarks measure this surface
(cold/warm ready, first paint); a merge that regresses them undoes the
product's core claim.

Rules:

- Nothing user-visible awaits the network. Any HTTP/socket call on a
  render path (telemetry, catalog fetch, update check) runs on a
  background worker; the paint path hands the work off and returns
  immediately. Delivery semantics (timeout, retry, ordering) live with
  the worker, not the caller.
- Telemetry is fire-and-forget from user-facing code. `odin/telemetry`'s
  background worker owns delivery end to end; no startup, session
  create, tab open, or first-render path may hold a flush or await a
  sink.
- Fire-and-forget boundaries need a red-first test: a hanging sink
  (one that never replies) must not delay paint. The test fails if any
  await on the critical path reaches the worker's delivery.
- Tests that mock a sink or run offline cannot prove the above (the
  benchmark's mock hides the POST). The regression test with a hanging
  sink is the required verifier.
- A session never waits to build its kernel. Building a Scheme engine
  costs about 0.3 s, so the daemon keeps spare engines built ahead of
  time, from its boot and off the boot path, and refills them in the
  background. A session that starts while the spare it would take is
  still being built waits for that build instead of racing it with a
  second one (one session per build in progress; any other builds its
  own), and a failed build leaves it to its own. Engines are built
  independently, never copied (copies share interpreter state between
  sessions). A spare also holds the kernel's layout
  (`crates/pa-core/src/kernel/scheme/layout.rs`: the kernel's own sources
  compiled, its primitives bound by name) and nothing of a session: the
  session that takes it puts its primitives' bodies (its handlers and call
  policy) in the engine's table, binds its values and loads only its own
  sources (MCP servers, skills). `first-eval` and `warm-first-eval` in
  `crates/pa-perf` measure this.
- A daemon's boot imports (`pa_core::session::boot_import`: a
  distribution build's history import, then the
  transcript and agent-state imports) run on their own task and the
  blocking pool once the daemon serves; no accept, hello or first frame
  waits on a copy. `a_hanging_copy_never_blocks_the_boot` (a copy that
  hangs on its first file) is the guard; the runtime daemon announces
  the import on the live-only `system/history_import` and answers a
  running one with `system.history_import`.

Example (the #3288 regression this rule exists to prevent): the
telemetry startup flush was awaited on the interactive launch path, so
the analytics POST — a real HTTPS round-trip, ~157 ms — ran before the
first frame. Every CI check passed because tests set DO_NOT_TRACK=1 and
the benchmark mocked the provider offline; only real-network launches
paid the cost. The fix moved the flush to the background worker and
added `the_startup_flush_never_blocks_the_first_frame` (a hanging sink
must not delay paint) as the permanent guard. Any change touching the
launch path must keep that test red-first.


## Merge gates

- While no crate builds (see "Odin packages"), `make odin-check` is the whole gate, and the
  cargo ones below have nothing to check.
- `cargo fmt --all --check`, `cargo clippy --workspace --all-targets -- -D warnings`,
  `cargo test --workspace` must pass before every merge. Run `make check` — the local mirror of
  the same gates; CI runs on the org's billing (`.github/workflows/continuous.yml` on `main`
  pushes; `release.yml` on version tags). The PR-only codebase-health check reports growth
  past 2,000 lines as review guidance; it never blocks a merge.
- PRs that change shipped paths need a `.changes/<branch-slug>.md` fragment (one user-facing
  bullet; see `.changes/README.md`) or the `no-changelog` label; the changelog-fragment check enforces it.
- PRs must state ownership compliance (crate README scope/non-goals/public API, dependency
  direction) and classify the change: internals, new `pub` surface, or a new
  dependency/cross-crate re-export. The latter two are architectural changes — an innocent-looking
  `pub use` is a very simple way to break encapsulation.
- The built-in model catalog `odin/ai/catalog.json` is hand-maintained, one model a line —
  edit it by hand (there is no generator). `crates/pa-ai/src/models_generated.rs` is what it
  was recorded from; nothing builds it, so it is not edited. The catalog fixture
  `crates/pa-models/tests/fixtures/catalog.v1.json` refreshes with
  `scripts/generate-catalog-fixture.py`. Bulk data files are exempt from the size guidance.

## Adoption telemetry

Every user-visible feature ships its adoption telemetry event in the same PR as the feature:
the event name + properties join the versioned schema (`odin/telemetry`), and a
seam emits it from day one. Telemetry properties never carry prompt, session, or file content
(primitives only; see `odin/telemetry`); delivery is fire-and-forget from user-facing code
(see Performance and the critical path).

## Branding

The product is Prime Agent - we are not a pi fork. Scrub "pi"/"pi-mono"/"pi-ai"/
"Prime Intellect"-style naming from all user-visible surfaces (docs, READMEs,
CLI help text, error messages, splash/onboarding strings, keybinding hints, TUI
labels, and code comments that quote user-facing strings); brand everything
Prime Agent. Audit with a repo-wide grep and classify every hit (user-visible
vs wire-internal vs comment) before scrubbing, and list the preserved wire
identifiers in the PR body so the reviewer can verify none were wrongly scrubbed.

EXPLICIT EXCEPTION: wire-protocol identifiers (e.g. the PI_PACKAGE_DIR env var, settings keys, provider IDs like prime-inference, harness _meta namespaces like ai.primeintellect.prime-agent, lockfile names) stay unchanged, because existing installs, settings files, and clients depend on them — COMPATIBILITY BEATS BRANDING ON THE WIRE.



## Surface contract (must not change)

- Tool exposed to the model: `eval`, a persistent Scheme kernel that runs inside the agent process. It runs on embedded Chez Scheme (`odin/chez`), its only engine, on every target. A name R6RS or Chez also defines means what R6RS and Chez define (`(void)`, multiple `values`, `eq?` as identity, `(sort less? list)`). A cell's environment holds R6RS's `(rnrs)` names that stay inside the cell, a chosen set of Chez's pure names (`fluid-let`, `record-case`, `iota`, `list-head`, `last-pair`, `1+`, `box`, hashtables, ...), and the kernel API; the decision for each name it holds and for each Chez name it leaves out is recorded in `chez/prelude/names.ss`. The Steel dialect's names are unbound (a cell that references one is refused before it runs, as Chez words an unbound variable); `define-record-type` and `guard` are what `struct` and `with-handler` were. A cell's text (and `eval-string`'s, and what a cell's `read` takes) is read by Chez's own reader behind the kernel's refusals (`chez/prelude/read.ss`): the size and count guards first, then a refusal pass over Chez's own tokens that refuses every `#` form Chez adds to R6RS (`#%name`, `#{...}`, `#[...]`, `#&`, `#!eof`/`#!bwp`/`#!base-rtd`, graph marks, a length before a vector's items, Chez's own vector types, a `#<n>r` radix, an octal escape, braces) and the `#!` directives, naming the form and its line and character, and text nested past the source depth, all before Chez's recursive reader runs (`#:name`, the dialect's keyword, is refused there as every generated symbol's spelling is); then only R6RS's datum types reach the code. A read error is Chez's, with its line and character (`Exception in read: unexpected end-of-file reading list at line 1, char 1`); `\u{41}`, `#u8(...)` and `#\null` say how R6RS writes them. The front end that lowers what was read (keywords, `define/kw`, a kernel or skill source's keyword parameters) and reads what it references is Scheme too (`chez/prelude/scope.ss`). A value prints as Chez's `write` writes it (`#t`, `(1 2 . 3)`, `#(1 2)`; a keyword as `name:`, a record as `#[name field ...]` without its type's unique name, a hashtable as `#<eq hashtable>`, and a hash the kernel builds for itself as `#<hashmap {...}>`, `chez/prelude/print.ss`, with its Rust copy `cell.rs` `written()`), and an error is a Chez condition that ends its cell with the text Chez's REPL shows for it (`Exception in car: 5 is not a pair`, `chez/prelude/errors.ss` `%condition-text`); the kernel's own texts (its guards' and the contracts' refusals) keep their words in that frame. Two rules are the kernel's own, not the dialect's: a cell referencing a name nothing binds is refused before any of it runs, as Chez words an unbound variable (`chez/prelude/scope.ss`, `prelude/core.ss` `%first-free`), and a call's arguments are evaluated, and `map` applies, left to right; a cell's result is the values of its last form that gave any besides a lone void, each on its own line. The golden corpus (`crates/pa-core/src/kernel/scheme/golden/`: `golden/corpus/expected.jsonl`, `make kernel-golden`) is the record of the kernel's own results, matched exactly; every change to what a cell answers re-blesses it (`BLESS=1`), and review reads the record's diff as the change's list of user-visible differences. A settings file that still says `"kernelBackend"` (any value) loads, and the setting is ignored with a one-time notice in the process's log. The kernel API's data is plain Scheme data, never a hash: a JSON object from the host (the host bridge, the native tools' and rizin's datums, MCP, worktrees) reads as an alist with symbol keys in the host's key order, `{}` as `'()`, and JSON null as the symbol `null` (`chez/prelude/json.ss` `%json-decode`, `chez/kernel.rs` `write_datum`); written back, a non-empty list of pairs keyed by symbols (or by strings, with a value that is not a list) is an object, `'()` and vectors arrays, `'null` null, and an MCP tool's `'()` argument `{}` where its schema says object. The kernel's own sources read a reply with the kernel-only `%field` (a missing key raises an error naming it, never `#f`); a cell builds and reads alists with R6RS's own procedures (`hash` and the `hash-*` readers are gone with the dialect); `string->jsexpr` reads JSON as the API's data (alists, `'null`). Everything else the model does is a Scheme function called from an `eval` cell. Saved sessions that contain `python_repl` cells from before the kernel moved to Scheme still render and replay (`odin/ai`'s `kernel_tool_language`). Every `eval` cell result the kernel writes names its dialect, `details.dialect: "r6rs"` (`crates/pa-core/src/tools/kernel_cell.rs`); a Scheme cell result the kernel wrote without it is from the Steel dialect, and a session whose context holds one and no `kernel_dialect_changed` row is told once, ahead of its next turn, what the old cells' forms are now (`pa_core::session_engine::kernel_dialect_notice`, owed again if a compaction drops the row while such cells remain). Each deprecated alias's one-time notice also sends the `kernel deprecated alias used {alias}` telemetry event, the name alone, fire-and-forget.
- `bash` runs each command on the built-in shell (`crates/pa-shell`) on every platform: a bash-compatible interpreter that runs the script and its utilities (`ls`, `grep`, `sed`, `find`, `jq`, ...) inside the daemon and starts only the programs the script names. The reference in `crates/pa-core/src/prompts/capabilities/shell.md` tells the model what is built in and where the shell differs from bash; a utility added, removed or changed changes that reference in the same PR. A user asks for a shell process per command instead with `"shell": "system"` in global settings, or by setting `shellPath`, which names the program and so selects it unless `"shell": "builtin"` says otherwise (`crates/pa-core/src/platform/shell.rs`). Both shells give the same Scheme results; `crates/pa-core/src/kernel/scheme/native/bash_tests.rs` runs the same tests on each. A test that watches a process a command started starts a program by its path (`/bin/sleep 600 & echo $!`): under the built-in shell `$$` and a job's `pid` are job numbers and a bare `sleep` is the shell's own. Persistent shells, the user's `!` commands and a hypothesis check always run on a shell process.
- Kernel API, as Scheme functions: `bash` and its job functions, `fs-read/write/edit/grep/find/symbol` (options as keywords, `(fs-read p start: 1)`, like every function), `session-info` (which also reads the running cell and the models a child can run on, sets the thinking level: `(session-info "effort" level)`, reads and sets the cells' step budget: `(session-info "step-budget" steps)`, renames this session or a direct child: `(session-info "name" new-name session-id:)`, and re-reads the skills: `(session-info "reload")`), `api-help`, `rlm-spawn`, `job-status/wait/cancel/list` (one set of verbs for every background cell, `bash` job, child, rizin session and worktree; `kind: "agents"` lists the family roster, `job-wait kind: "message"` waits for a family member's message and `job-wait until:` for a condition), `end-turn`, the `harness-put/delete/query` store (which also records refinement passes, as kind `"refinement"`), `history-read` (`search:` lists matching past sessions), `output-read` (`grep:` searches the output), `agent-send` (`progress:` reports progress to the parent, `to: 'user` pings the user), `event-*` (sources, subscriptions, scheduled jobs and heartbeats, each by `event-define` `kind:`, removed with `remove: #t`), the getter-setters `compact`, `todo`, `refine` and `better` (`status:` reads instead of acting), `context-edit` (drops `eval` results from the model's request view, restores them and notes corrections on them; the transcript keeps every result; `status:` reads the edits), `goal` (reads, starts, or with `complete: #t` completes the goal), `mcp-list/call/reload` (`mcp-list` reads every MCP inventory by `kind:`; `mcp-reload login: #t` logs in; each server's tools are also generated `server/tool` functions, from the tools its connection listed and the kept MCP tool catalog, which are not kernel API names of their own), `web-search/read/crawl/automate` (`web-read save:` captures a page as a png or pdf), `worktree-create/merge` (a worktree's patch is `(job-status wt diff: #t)`), `checkpoint` (`list:` lists them, `restore: id` restores one after the user confirms), `rz-open/cmd`, `attach-image`, and skills (markdown, optionally with Scheme source) per the skill contract in the base system prompt. The reference in `crates/pa-core/src/prompts/capabilities/` is the authority, and `crates/pa-core/tests/prompt_guards.rs` fails when a kernel function and that reference disagree: change both in the same PR. A function renamed or folded into another keeps its old name for one release as a deprecated alias listed in `crates/pa-core/src/kernel/scheme/deprecated/aliases.txt`: loaded through `contracts::load` with its old parameters, it prints a one-line notice naming the replacement the first time a kernel calls it, and the reference, the system prompt and `api-help` never name it; the next release deletes it and its line.
- A kernel function refuses a call it does not declare before it runs: an unknown keyword, a keyword given twice or without a value, an MCP tool argument its schema does not list, a wrong number of arguments. A keyword is written `name:` (an identifier ending in one colon, in code; quoted, `'name:` is a symbol); the reader refuses `#:name`. `void` is Chez's procedure, `sort` takes `(sort less? list)`, `error` takes a who first, and a cell's own `define` or `lambda` takes R6RS's parameters only (Chez refuses a keyword or a default there). A kernel (or skill) function with keyword or optional parameters is defined with the kernel-only macro `define/kw` (`(define/kw (fs-read path start: [start (void)]) ...)`, `chez/prelude/define.ss`), which a cell cannot name. The accepted keywords are read from each `(define/kw (name ...) ...)` (and plain `(define (name ...) ...)`) as it is loaded, from the datums Chez's reader read, into a table the host reads (`chez/prelude/scope.ss`, `crates/pa-core/src/kernel/scheme/contracts.rs`), so a new Scheme source is loaded through `KernelEngine::load`, never run raw; the guard in `contracts/tests.rs` calls every kernel function with an undeclared option and fails for one that runs. Only a function with a rest parameter is exempt.
- A kernel asks its embedder's call policy (`pa_core::kernel::CallPolicy`, `SessionEngineConfig::call_policy`) before every host request reaches its handler (the session's handlers and the kernel's own are wrapped as the kernel is built, so a request a native sends itself is asked too) and at the entry of every side-effecting native (`bash` and its job functions, the file writers, `fs-symbol`, `worktree-*`, `rlm-spawn approaches:`, `harness-*`, `rz-*`, `mcp-*`, a raise or removal of the cells' step budget by `session-info "step-budget"`, by `NativeFamily`); a refusal is the call's error, "refused for an untrusted turn: <call>" (or "refused for a read-only worker: <call>"). A new side-effecting native consults it at its entry. A runtime session's policy is pa-runtime's trust gate (`crates/pa-runtime/src/trust/`): an owner's task is admitted everywhere; an untrusted task only for `fs.read`/`fs.grep`/`fs.glob`/`fs.find` under the session's directory, `ctx.*`, `todo.*`, `rlm.end_turn` and the kernel's own reports (never `web.*`: a URL could carry out what it read), and its prompt reaches the model as `<untrusted-event source="...">...</untrusted-event>`. A read-only worker (a subagent spawned with `SubagentReach::ReadOnly`) has one of two reaches, whatever its task's trust, and never both, so it never holds private data together with a way out: `WorkerReach::Local` is admitted that same set and nothing more; `WorkerReach::Web` only `web.search`/`web.read`/`web.crawl` of an `http(s)` URL on its `domains` (any when none) and the kernel's reports, with no file, context or history read. Anything else is refused with "refused for a read-only worker: <call>". A worktree worker (`WorkerReach::Worktree`) works in a worktree of its own: the local set there, the file writes under it (an `'old`/`'new` edit is asked as its `fs.edit` with its path), and `bash` only for a trusted event (`WorktreeShell::Allowed`); no web, MCP or spawning; refused with "refused for a worktree worker: <call>". `crates/pa-runtime/src/trust/classes.rs` gives every host request pa-core registers exactly one class, and its guard fails for one it does not list; another guard pins each worker reach's admit set.
- A cell reaches the system only through those functions. A cell runs in its own environment, copied from the session's sandbox (`odin/chez`'s `Sandbox`, restricted to `chez/whitelist.txt`) without the kernel's plumbing (every reserved `%` name: the prelude's helpers, `kernel.ss`, the host functions, the contract checks, and the session's primitives and values and the helpers the kernel's own sources define, which `prelude/core.ss` `%publish!` never copies; `chez/confinement_tests.rs` `no_reserved_name_of_a_sessions_kernel_reaches_its_cells` checks a built session's cells' environment), which a cell can neither name, reach through `eval`, nor rebind. A name it leaves out (files, processes, the environment, other environments and the expander, `gensym`, `format` and its family, `get-datum`, the clock's `current-time`, `random`, the in-place pair and string mutators; `chez/prelude/names.ss` says why for each) is unbound there, so a cell that references one is refused before it runs. The names a cell can reach are pinned in `crates/pa-core/src/kernel/scheme/chez/open_globals.txt` (`a_cell_can_reach_only_the_names_on_the_open_list` fails on a change: a Chez upgrade or a new builtin that changes the list needs a deliberate decision), and `chez/confinement_tests.rs` keeps every escape probe refused (Chez's system primitives and their reader forms, every reader form Chez adds to R6RS wherever text is read (`READER_FORMS`), native code, other environments, files, the process, threads, the compiler's parameters). `chez/fuzz_tests.rs` runs random well-formed programs built from those names, probes and limits (seeded; `PA_KERNEL_FUZZ_SEED`/`PA_KERNEL_FUZZ_CASES` replay or lengthen a run) as cells in a session kernel and fails on a program that ends other than as a value or a cell error, shows the plumbing, changes what the confinement probes answer in a later cell, or does not leave the engine promptly when cancelled. Chez is vendored unmodified (`vendor/chez-scheme/UPSTREAM.md`; `MANIFEST.sha256`, checked by `make chez-vendored`): what the kernel needs of it goes in `odin/chez` or the prelude, never in the vendored tree.
- The product ships, installs and runs no Python: no interpreter, venv, uv, or packages, and no kernel function starts one. `--prime-agent-bootstrap` is accepted and does nothing, and a release archive keeps two placeholder files under `prime-agent-runtime/`, because installers and updaters already in the field require both (`docs/legacy-upgrade-contract.md`).
- System prompt structure: layered — cache-stable static layer files (core harness description that names every kernel function, mandatory usage rules, opinionated guidelines, per-model additions from the model-prompts TOML rule map) followed by one dynamic tail (project context, skills inventory, MCP servers, environment, session role); the harness digest stays a separate `[harness-digest]` user message. The full reference is not in the prompt: the model reads it with `(api-help [topic])`. `prime-agent prompt` dumps the assembled prompt with its layer breakdown.
- CLI shape: `prime-agent` keeps its existing commands and flags; headless modes (RPC/daemon) keep their behavior. `--mode daemon` is the runtime daemon (wire2 on `daemon2.sock` beside the daemon socket), the only daemon it starts: a settings file that still says `"daemon": "supervisor"` loads and is ignored (the daemon log says so at each boot), and `PRIME_AGENT_RUNTIME_DAEMON` and `PRIME_AGENT_DAEMON_SUPERVISOR` select nothing. Every daemon-backed mode (the TUI, the session commands, ACP, the update) runs on it; `status`, `doctor --fix` and `shutdown` find, reap and stop it and a supervisor an earlier release left running. The daemon socket itself, while nothing else answers there, is the runtime daemon's legacy greeter: an old client is told on the old wire to restart, never left waiting. The RPC mode (`pa_runtime::rpc`) keeps the agent's own queue, not the runtime's task lanes. A prompt is refused while a turn streams unless it names a `streamingBehavior`. Steers and follow-ups wait on the agent, and the next prompt's run reads the parked ones after its own row, as one run (`rpc_mode_e2e`). The lanes run a follow-up as its own turn and parked steers before a later prompt (`runtime_daemon_e2e`), so neither contract can host the other.

## Crates

One owned area per crate; the shared vocabulary is Odin packages (below).
Dependencies flow from the composition root toward lower crates, never back upward.
The table summarizes each crate's current direct workspace dependencies:

| Crate | Purpose | Direct workspace dependencies |
| --- | --- | --- |
| `pa-shell` | Built-in bash-compatible shell and its utilities | none |
| `pa-runtime` | Event-driven runtime: bus, subscriptions, task lanes and their SQLite stores, the sessions that run tasks as turns, the event sources its subscriptions start and stop, the headless turn driver, the RPC and ACP modes, the runtime daemon (wire2 on its own socket; the only daemon `--mode daemon` starts) and its restart owner | `pa-core`, `pa-ai` |
| `pa-ai` | Providers, model registry, streaming | none |
| `pa-models` | Live model catalog and transport | `pa-ai` |
| `pa-core` | Session engine, tools, skills, Scheme kernel, settings, transcript store, session leases | `pa-ai`, `pa-models`, `pa-shell` |
| `pa-tui` | Terminal UI, daemon-wire client | none |
| `pa-cli` | `prime-agent` binary, composition root | `pa-core`, `pa-ai`, `pa-runtime`, `pa-tui` |
| `pa-perf` | Performance corpora + pty bench harness (dev/CI tooling, never shipped) | `pa-core` |

### Odin packages

The product is moving to Odin one crate at a time, lowest dependencies first
(`odin/README.md`: the packages, their contracts, and how each is compared with the
crate it takes over from). `make odin-check` is their gate. The agent loop, which was
`pa-agent`, is `odin/agent`; the event catalog and its delivery, which were `pa-telemetry`,
are `odin/telemetry`; the timers, folder watches, webhooks and the schedule grammar, which
were `pa-sources`, are `odin/sources`; the SQLite store, which was `pa-log`, is `odin/store`;
the embedded Chez Scheme, which was `pa-chez`, is `odin/chez`; the shared types, which were
`pa-types`, are `odin/ai`, `odin/session`, `odin/events`, `odin/daemon`, `odin/wire2` and the
smaller packages `odin/README.md` lists, the session scope `odin/scope` and the platform layer
`odin/platform`. `pa-ai` is moving in parts: what decides without the network is
`odin/providers` and `odin/json/partial`, and its HTTP client is `odin/http`; the crate stays, as the reference, until its requests
and streams have moved as well.
Every crate left needs one of them, so none builds and the workspace has no members: the
product cannot be built or released from this tree until they have moved too. To run a crate,
for a recording or a comparison, check out the parent of the commit that removed `pa-types`
(`pa-ai`, `pa-models`, `pa-shell`, `pa-tui`) or `pa-agent` (the rest).

- A crate is removed in the change after the one whose Odin package gives the results
  recorded from it. A recording is made by running the crate, never by hand.
- A wire type is declared by its fields and their tags (`odin/wire/shape.odin`); no type
  has code of its own to read, write, copy or free it.
- A panic in Odin ends the process, so no package may count on containing one. What the
  reliability model below says of a panicking session needs process isolation there.
- `odin/store`'s changes return once they are committed, so no user-visible path may call one.
  A migration a release applied is never edited (`odin/store/schema/`).
- A procedure a cell calls (`odin/chez`'s `Host_Function`) returns at once or observes the
  cell's `stop`, and never enters Scheme itself.
- A field that may hold a secret (a key, a token, an environment) is tagged `fmt:"-"`, so
  that nothing which has it prints it.
- A thread started for a run is joined before the run ends, and all blocking work
  observes the run's abort signal.

Layering rules:

- Dependencies only point from higher crates to lower crates shown above. No cycles or
  reverse edges. The leaf crates are peers; add only the dependencies needed for their work.
  Shared wire/domain vocabulary belongs in the Odin packages that hold it, not in a
  higher package or a duplicate.
- `pa-tui` renders from wire types and events; it does not link the session engine.
- `pa-cli` is a composition root: it wires crates together and contains no business logic.

## Reliability model

Sessions run inside the daemon process: each on its own thread and runtime
(`crates/pa-runtime/src/session/host.rs`), with its kernel in the same process. There is no
worker process per session, so the isolation a process boundary gave is built from the rules
below. A change that weakens one of them needs the same scrutiny as a change to the wire.

- Per-session state is data, never process state. A session's launch environment, working
  directory, settings profile, admission priority and log go through
  `odin/scope`; session code never calls `std::env::var`, `std::env::current_dir`
  or `Command::new` directly, and a thread or runtime started on a session's behalf
  propagates the scope. Process-wide by design, and therefore not per session:
  `SSL_CERT_FILE`/`SSL_CERT_DIR`, `TMPDIR`, the telemetry origin. On the runtime
  daemon a client's launch environment (`session.create {launchEnv}`) is the session scope's
  environment, held in memory only, and its profile (`options.profile`) is set in the session's
  scope; a create's API key is held in memory and never stored.
- Containment: a panic on a session's thread ends that session only. Every panic is either
  attributed to a session or recorded as a daemon-level crash; none goes to the default hook
  unrecorded. Locks shared between sessions tolerate poisoning.
- Visibility: a session crash is appended to the crash log (`session-crashes.jsonl`, kept in the
  agent database), stamped on the session
  (`lastCrash`), sent to attached clients (`session_crashed`, then `session_recovered` or
  `session_failed`), saved in the session file as a display-only row, and shown in the TUI.
- Self-heal: a crashed session is rebuilt from its transcript with a fresh kernel (250 ms
  backoff doubling to 30 s, give up after 5 failures in a row). The turn that was running
  fails with the real reason and is not run again, and the model is told once that its
  kernel definitions are gone.
- A stopped cell must leave the engine promptly: every Scheme-callable host function either
  returns at once or observes the cell's cancellation. A cell still on the engine after the
  grace is reported, its session is rebuilt, and nothing of the ended lifetime may write
  (`session_scope::ensure_live`). A new blocking host function without cancellation is a bug.
- The built-in shell is session code that runs other people's programs' worth of logic in the daemon, so the rules above bind it too (`crates/pa-shell/README.md`). A shell is data: its working directory and environment are the script's, seeded from the session scope, and nothing in `pa-shell` reads the process's working directory, environment or standard streams. A utility that cannot work that way is not linked in: a `uumain`-style entry point (uutils) reads all three and may exit the process, so such a command stays a program. A program is started by the embedder (`pa_shell::Children`), in its own process group or Windows job, and is killed when its job is stopped, killed, dropped, or its lifetime ends. The one exception is by Windows design: an elevated program the user consents to through UAC (`Start-Process -Verb RunAs`) is created by Windows in the job of the program that asked but runs with the user's administrator token, which the daemon may not end; ending the job spares it and the job then no longer ends it on close (`crates/pa-core/src/kernel/scheme/native/bash_winjob.rs`). A script sees a job number for `$$`, never the daemon's pid. A panic in a utility is that command's failure and a panic in the interpreter that script's; recursion (functions, `eval`, `.`) and nesting are bounded, and the shell's threads have large stacks, because a stack overflow there is an abort-class fault. A refused allocation is one too, so the expansions that grow without the script writing anything long are bounded (`pa_shell` `engine::LIMITS`: 1,000,000 words from a word's brace expansions, 32 MiB in one expanded word or assignment, 32 MiB of command-substitution output), each a failure of its command. `jq` runs on an interpreter that bounds nothing itself: JSON nested deeper than 10,000 levels is refused wherever it is parsed, a filter that is long, deeply nested or defines a recursive function goes to the `jq` program, and a filter runs on its own thread with a 1 GiB stack (`crates/pa-shell/src/util/jq.rs`). A program is listed in the orphan journal as it starts. Not bounded: how many variables and array elements a script keeps, what `read`, `mapfile` and `printf` build, the input a utility holds whole (`sort`, `tac`), the memory a `jq` filter takes, the depth of a value a `jq` filter builds one level at a time past what that stack holds (about two million), and the time a `jq` filter computes without reading or printing after its command was stopped.
- Limits a cell cannot exceed: source nesting and size
  (`crates/pa-core/src/kernel/scheme/limits.rs`), and value depth across the host bridge,
  single-allocation counts (2^24) and the size of one exact number (2^24 bits) (the prelude's
  `chez/prelude/json.ss` and `checks.ss`): what `expt`, `bitwise-arithmetic-shift`, `string->number`
  and `read` (an exact exponent, a vector's written length) would build past them is refused
  before Chez allocates it. Every whitelisted procedure that allocates by a count, a size hint,
  an exponent, a shift, or a length or exponent in text it reads is guarded in `checks.ss`
  (`%count-limit`, `%bits-limit`), in the kernel's environment too, so opening one to cells
  needs no new guard (`every_amplifier_refuses_an_oversized_request`); `format`, `printf` and
  `fprintf` take unbounded field widths and stay closed until a guard bounds them. A negative count and a number JSON has no form for are the cell's
  error too. Cells run
  on their session's own large-stack thread. A cell's Scheme computation is bounded by its
  session's step budget (`odin/chez`'s `Step_Budget`, counted in timer ticks at each slice's end; the
  `kernelCellStepBudget` setting, default 500 billion, `0` none, and `session-info
  "step-budget"`): a cell over it stops with an error that names the budget, keeping what it
  printed, in the foreground or the background. Time a cell waits in a host function takes no
  steps, and the kernel's own sources and a skill's load run without the budget. Not bounded: a
  cell's total memory (Chez counts allocation for the whole process, never per thread, so there
  is no per-cell allocation budget), and how CPU is shared between sessions.
- The Chez engine (`odin/chez`): the process boots one Chez instance, and every
  session's kernel shares its one heap, each on its own long-lived thread with its own
  sandbox. Chez's collector stops every running cell while it runs, so the collection policy
  (`odin/chez/collection.odin`) keeps a pause about the size of recent allocation, not
  of the heap: a large live set is traced once on its way out of the young generations, data
  that dies after that is reclaimed in an old generation without tracing the oldest, and the
  oldest generation is collected only once it holds three times its live data, or when the
  heap is over the cap, the one collection that marks the oldest generation's survivors in
  place rather than copying them, so it needs no room for a copy. A cell runs in timer slices
  (about 0.1 ms of work) and checks its cancellation and its step budget at the end of each,
  which is how a stopped cell leaves the engine; one blocked in a host function stops when that returns, so the
  host-function rule above binds Chez's too. A fatal fault inside Chez (out of memory, an
  internal error) ends the daemon as any abort-class fault does, after its fatal-exit hook
  appends it to the crash log as kind `fatal` with the id of the session whose thread hit it
  (`pa_core::session::crash::record_fatal_fault`). A call's arguments are evaluated left to
  right, a rule of the kernel's: `%ordered-eval` (`chez/prelude/core.ss`) fixes the order Chez
  leaves unspecified, and `map` applies in list order.
- Daemon death: an abort-class fault (stack overflow, out of memory, a fault in native code)
  ends the daemon and every session in it. A restart owner (`crates/pa-runtime/src/daemon/keeper.rs`,
  unix, for interactive, ACP and post-update launches) restarts the daemon with the same
  backoff and give-up limit and records every death; a deliberate stop is not restarted. It
  keeps the runtime daemon, its records under `daemon2.sock`, apart from those of a supervisor
  an earlier release left running. A deliberate stop of the daemon (its
  stop signal, `daemon.shutdown` and `daemon.restart`, which `prime-agent shutdown` sends it) records the stop intent, answers first, tells every client
  (the live-only `system/closing`, which the compat layer maps to the old `daemon_closing`,
  after which each connection is closed), cuts each session's running turn off with the continuation prompt
  (`pa_core::session::revival::UPDATE_RESTART_CONTINUATION_PROMPT`) queued at the front of its
  queue, and exits 0; the next daemon revives the session for it. The update coordinator's
  prepare and commit (`daemon.prepare_update_restart` and `daemon.commit_update_restart`, the
  old `prepare_update_restart` and `commit_update_restart`) are one transaction
  (`pa_core::update::restart`): the prepare drains the commands in flight and writes
  the sessions' roster durably, every mutating command is refused while it is active, an expired
  transaction aborts on its own, and the commit stops the daemon as above with the update's
  `daemon_closing` payload. The successor's boot restores the roster's sessions in one pass
  (`pa_core::update::restart::restore`), reported over `daemon.update_restore_status` (the old
  `update_restore_status`); the update stops the daemon it finds holding
  the sessions (the runtime daemon, else a supervisor an earlier release left running if only it
  answers) and restores them on the runtime daemon. A drain also cuts off every
  subagent's running turn (no continuation is queued for it): a stop never waits on a child's
  turn. At
  boot a session that was mid-turn is revived, its interrupted turn continued or settled by
  what the transcript shows was saved, a command its kernel left running is reaped and
  reported to the model, and an idle session with an armed scheduled job is woken when the
  job is due. Attached clients reconnect on their own and show what happened. A launch whose
  session open the daemon's death cuts off opens it again once the restart owner has the daemon
  back (pa-tui `update_restart_wait`: retried after a transport failure at the restart owner's
  pace, within its give-up; a refusal still ends it at once), and every attempt to create a new
  session names the id the client chose for it, so a retry opens the session an earlier attempt
  made rather than a second one.
- One session-event builder: the `session_event` payloads a daemon sends for a session's turns
  (wire forms, update routing, the `message_update` coalescer, the live `contextUsage`
  estimate, flush pacing) are built in `pa_core::session_engine::wire_events`, never copied into
  a daemon; the print modes' json stream (`session_events::agent_event_json`) is a separate
  surface. The runtime daemon's sessions (`DriverEvents::SessionEvents`) publish those payloads
  on `agent/<id>/stream` (`pa-runtime` `session/stream.rs`), each numbered with the session's
  own `meta.sequence` (the counter `session.snapshot` reports as `lastEventSequence`), and a
  crash is mirrored onto the stream as the old supervisor sent it: `session_crashed`, a cut-off
  run's `turn_end {error}` and `agent_end`, then `session_recovered` or `session_failed`. The
  crash a daemon's death left is mirrored when its revived session opens, and a client that
  attaches later replays it from the stored fault topics (`wire2_compat` maps a replayed
  `agent/<id>/crashed|recovered|failed` to the same frame). The stream also carries the queue
  view the old worker sent, `session_action_update`, built from the lane and the rows waiting
  on the agent (`session/stream/actions.rs`), and frames a session command's task as a run
  (`agent_start` … `agent_end`); the turn driver's own projection is not sent there. pa-cli's
  `runtime_daemon_e2e` `goldens` replays pa-tui's five inbound goldens through `wire2_compat`
  and pins what still differs from the recording (`tests/fixtures/inbound_goldens/*.diff`),
  the replies to the session reads included.
- One display transcript: the rows an attach window and `get_messages` pages serve, where a
  page may be cut (never at a tool result or custom row, never between a call and its result)
  and the attach's image elision are `pa_core::session::display_transcript`, read by the runtime
  daemon's old-shape reads
  (`session.snapshot {shape: "attach" | "state"}`, `transcript.page {shape: "messages"}`,
  `pa-runtime` `daemon/handlers/attach.rs`), which `wire2_compat` maps `attach`, `get_state`
  and `get_messages` to.
- The agents view's feeds are live only and display only: the runtime daemon's roster
  (`runtime/roster`, the old `roster_update` without its `type`; `runtime.roster` reads the
  entries) and agent traffic (`runtime/traffic`, the old `agent_traffic` entry;
  `runtime.traffic` reads each root's ring) are never stored, reach no model's context and are
  built off every turn's path (`pa-runtime` `daemon/handlers/feeds.rs`: one task hears the
  bus, another composes the due entries from the same summary the attach serves). The roster's
  row rules are pa-core's (`pa_core::session_engine::rlm_roster`), applied by the runtime daemon: an
  open root's ledger family is seeded as edge-only rows with the root's first entry and hydrated
  off it (`seeded_child_summary`, `hydrate_seeded_summary`), a stopped root's row passivates in
  place (`passivated_summary`: `status: inactive`, no `activeSessionId`) while an ephemeral
  session's and a subagent's rows go, and every row carries its deleted descendants' spend
  (`attach_deleted_descendant_usage`). On the runtime daemon a child its parent's family opened
  again as settled and that has not run since is listed as its ledger row (the old daemon kept
  it passive), and a client opening its transcript gets it as its own session: the dormant child
  leaves the family it was opened into (`Subagents::release_dormant`). The inbox reports a
  delivery's traffic once it landed, from the runtime daemon only.
- One saved-session catalog: the rows the daemon lists, their fold and its warm cache and
  sidecar, the walk's pages and cursor, and a row's wire form are `pa_core::session::catalog`,
  and a session's own usage and its billing split are `pa_core::session::usage_scan`, read by
  the runtime daemon's `sessions.list {shape: "saved"}` and summaries. The runtime daemon streams a list's rows on
  the request's live-only `runtime/session_list/<request>` while it walks the store, never
  waiting for a slow reader, and its reply is the catalog (`pa-runtime`
  `daemon/handlers/saved.rs`); `wire2_compat` maps `list_saved_sessions` to it.
- One set of setting-switch rules: the queue mode and transport a switch persists, the scoped
  model list it accepts, and the model or thinking level a cycle lands on are
  `pa_core::settings::switches`, applied by the runtime daemon's `session.cycle_model`, `session.set_scoped_models`,
  `session.cycle_effort`, `session.set_service_tier`, `session.set_transport`,
  `session.set_steering_mode`, `session.set_follow_up_mode`, `session.set_auto_compaction` and
  `session.set_auto_retry` (`pa-runtime` `daemon/handlers/switches.rs`), which answer the old
  responses' `data` and publish the old `service_tier_changed` on the session's stream when the
  active tier moves; `wire2_compat` maps the TUI's commands to them. A switch of a runtime
  session retargets its next request: the embedder hands the slot its engine streams from to
  the runtime (`BuiltSession::provider_target`), and `session.set_model`, `session.cycle_model`
  and `session.set_service_tier` write the model, its request auth (through the session's
  credential pin; a model whose auth does not resolve is refused before anything moves) and the
  active tier there, as the RPC mode does.
- One copy of what a client reads beside a session's turns: the command catalog
  (`ResourceReload::connection_commands`), the `/mcp` page (`McpManager::connections_view`), the
  reload's MCP half (`McpManager::reload_live_inputs`), the Anthropic warning's marker
  (`SessionManager::mark_anthropic_warning_shown`), the `/model` picker's catalog and its
  coalesced refresh (`pa_core::models::CatalogRefresh`) and the `/usage` page
  (`pa_core::usage_report`) are pa-core's; the runtime daemon's `session.commands`, `session.mcp_connections`, `session.model_catalog`, `usage`,
  `session.reload` and `session.mark_anthropic_warning_shown` (`pa-runtime`
  `daemon/handlers/info.rs`) serve them, and a changed catalog is the old
  `model_catalog_changed` broadcast or the runtime's live-only `runtime/models`.
- One set of tree-move rules: where a `navigate_tree` lands and the text it re-enters, the
  `/fork` selector's user messages and the `/copy` text (`pa_core::session::navigation`), the
  abandoned branch's summary run (`branch_summarization::run_branch_summary`, its entry carrying
  the serving model) and the export's tool renderer (`export_html::RegistryToolRenderer`) are
  pa-core's; the runtime daemon's `session.fork_messages`,
  `session.last_assistant_text`, `session.navigate_tree`, `session.abort_branch_summary` and
  `session.export_html` (`pa-runtime` `daemon/handlers/tree.rs`) apply them. A runtime
  navigation holds the session's lane for the move and aborts a running turn first, rebuilds
  the context onto the new branch and publishes a changed goal as the old `goal_update`.
- One workspace checkpoint store (`pa_core::session::checkpoints::CheckpointStore`: a shadow git
  repository per workspace under `<agent dir>/checkpoints/`, one index and record log per
  transcript, the user's git config shut out). The daemon records each prompt's turn
  (`record_turn`: the workspace before it under its first appended entry, as it settled under its
  new leaf) and rewind a `restoreFiles` navigation with it (`rewind`: the target's tree, paths
  changed outside the session left alone and named, the abandoned state recorded for the way
  back). The runtime's store belongs to a root session's lifetime on disk (`pa-runtime`
  `session/checkpoints.rs`; none for a subagent or a session in memory), and every git call runs
  on a blocking thread; a navigation restores the files after its move commits, before its lane
  hold ends.
- One side-run registry and run (`pa_core::session_engine::side_runs`): the `/btw` and `/better`
  admission rules with their refusal texts (one run per client and session, each id once, none
  once the session closes), the owner-only abort, the event order (`running`, the partials, the
  terminal event sent under the registry hold that drops the run, so a same-id restart reading
  it finds the id free) and the run on a built engine (`run_side_run`, outside the session's
  history, billed to it). The runtime daemon's `session.start_side_question`,
  `session.abort_side_question` and `session.record_better_outcome` (`pa-runtime`
  `daemon/handlers/side_runs.rs`) apply them; on the runtime a connection is the client, its
  runs end with it, a stopping session's end first, and their events go out in order on the
  live-only `agent/<id>/side_question`.
- One set of kernel activity rules (`pa_core::session_engine::kernel_activity`,
  `pa_core::kernel::persistent_shells`): the kernel shell commands' checks with their refusal
  texts and reply shapes, and the persistent shells' records with the rule that a shell is
  signalled only while its recorded leader identity proves it. The runtime daemon's
  `session.kernel_bash`, `session.kernel_bash_tail`, `session.kill_kernel_bash`,
  `persistent_shells`, `persistent_shells.tail` and
  `persistent_shells.kill` (`pa-runtime` `daemon/handlers/kernel_activity.rs`) apply them; none
  starts a kernel, and the shell reads and kills run on a blocking thread.
- One set of agents-view session controls (`pa_core::session_engine::agent_controls`): the
  agent-message ingest's pause and its `Agent messaging is paused` delivery refusal, the
  safety status and the clear's `{steering, followUp}` (an agent message's prompt, never a
  client prompt), the RLM depth bound's status, `set_rlm_max_depth`'s parse, its durable
  `rlm_max_depth_state` row and the `globalSaved`/`globalError` report of its settings write,
  and `delete_rlm_subagent`'s outcomes. The runtime daemon's `agent_messages`, `agent_messages.pause`/`.resume`/`.clear`, `session.rlm_max_depth`,
  `session.set_rlm_max_depth` and `session.delete_child` (`pa-runtime`
  `daemon/handlers/agent_controls.rs`, `subagents/controls.rs`) apply them; on the runtime the
  pause gates every inbox delivery to the session, the clear takes the rows under the
  session's delivery gate, and only a settled subagent is deleted.
- One set of heartbeat command rules (`pa_core::cron::heartbeat_commands`): the set's parse
  and its kept delivery mode, the update's and the manage's actions with their defaults, the
  refusals, the `{heartbeat}` reply, and the rule that every change but a resume withdraws the
  heartbeat's queued fire. The runtime daemon's `session.heartbeat`, `session.set_heartbeat`, `session.update_heartbeat` and
  `session.manage_heartbeat` (`pa-runtime` `daemon/schedules.rs`) apply them; on the runtime
  the withdrawal takes the `heartbeat_prompt` row waiting on the session's agent, a kernel
  mutation that asks for it included. One passive roster walk
  (`pa_core::session_engine::rlm_roster`): the saved catalog merges the subagents only the spawn
  ledger keeps, and the live roster seeds, passivates and bills its rows by its rules.
- One set of whole-session replacement rules: where a `fork {entryId, position}` starts and the
  text it hands back, where an `import_jsonl` copies its file, and the working directory a
  replaced session runs in with its refusals and their `errorInfo`
  (`pa_core::session::replacement`); the runtime daemon's `session.fork_entry` and `session.import_jsonl` (`pa-runtime` `daemon/handlers/replace.rs`)
  apply them. A runtime replacement holds the session's lane and aborts a running turn, holds
  the new transcript's lease before it lets the old one go, and goes on under the same id: the
  session's host ends its lifetime and builds the engine and a fresh kernel from the new
  transcript as a crash's rebuild does, without the crash (`Runtime::replace_session`), so its
  topics' subscribers, its stream and its tasks are kept. A wire2 error reply carries the
  refusal's `errorInfo` as its `info` (`ErrorWithInfo` in the chain). A replaced session's
  scheduled jobs are rebound onto its new transcript in place, as its rebuilt engine arms them:
  a disarm and re-arm would let the old arming's timer removal race the new timers.
- A compaction whose caller brings no abort signal runs under the session's own
  (`AgentSession::abort_compaction`), and a prompt's auto-retry wait under the session's retry
  abort (`AgentSession::abort_retry`, reset as each prompt starts); the runtime daemon's
  `session.abort_compaction` and `session.abort_retry` reach them. An aborted compaction is
  recorded as cancelled (`compaction_end` with `aborted: true`), never as failed. The runtime
  daemon's queue edits (`session.mutate_queued_message`, `pa-runtime` `runtime/queue_edit.rs`)
  change only the lane's tasks, addressed by the queue view's row and the text the client saw;
  a row waiting on the agent is the running turn's and is rejected.
- One interaction hub per session lifetime (`pa_core::interaction::InteractionHub`: the todo
  list, the single open kernel question, `notify`); the embedding's `InteractionSurface` sends its
  events and says whether anyone can answer. The runtime daemon's (`pa-runtime`
  `session/interaction.rs`) sends the old worker's `todo_update`,
  `question_open`, `question_closed` and `kernel_notification` session events, and a question
  waits only while a client whose attach declared `user_questions` is attached (the runtime's
  `session.attach` on a wire2 connection, until its `session.detach` or the connection's end); otherwise `ask` settles as `no_user` at once. A surface never awaits a
  client: it publishes fire-and-forget and answers from state it holds.
- The interactive TUI runs on the runtime daemon: `pa_tui::daemon_client::DaemonClient` speaks
  wire2 to `daemon2.sock` (`daemon_client::Transport`, declared per socket by the composition
  root; the old wire stays for the update's and the launch's calls to a supervisor an earlier
  release left running), its wire2 link carrying every command the TUI sends through `wire2_compat` (a guard
  test fails on one with no wire2 form) and mapping the runtime's topics back to the old events;
  an attach follows the session's topics before its call, holds its events until the snapshot
  and drops those the snapshot holds, and a reconnect replays the stored topics after the last
  stored event it saw. Nothing on that path awaits telemetry
  (`the_startup_flush_never_blocks_the_runtime_launch`).
- One daemon, and the old one's leftovers (phase 10 C1; the supervisor's crate, `pa-daemon`, was
  deleted in C2): `prime-agent --mode daemon` is the
  runtime daemon (`pa_runtime::daemon`, wire2 on `daemon2.sock` beside the daemon socket, one per
  agent dir by an OS lock on `runtime-daemon.lock`; a holder that does not answer on the same
  socket is a wedged predecessor, stopped once shown to be a runtime daemon holding that lock,
  SIGTERM then SIGKILL, before the new one takes the lock). Nothing selects or starts the
  supervisor (an earlier release's daemon, the old wire on `daemon.sock`) any more: a global setting `"daemon":
  "supervisor"` still loads and is ignored, the runtime daemon appending a notice to its daemon
  log at each boot (compatibility over refusal: a settings file an earlier release wrote keeps
  working), and `PRIME_AGENT_RUNTIME_DAEMON` and `PRIME_AGENT_DAEMON_SUPERVISOR` are read by no
  code of this release; the update's successor and rollback spawn still set them, for a
  rollback binary of an earlier release (`update_flow/successor.rs`). A supervisor an earlier
  release left running is still met: a launch stops it once it is idle (no session running a
  turn or with a window attached), off the launch path, so its sessions' leases come free; the
  update stops it when only it answers and restores its sessions on the runtime daemon; and
  `status`, `doctor --fix` and `shutdown` find and stop it. Those calls speak the old wire
  through clients built on `odin/daemon`'s types (pa-tui's `daemon_client`, pa-cli's
  `daemon_client.rs`), and `odin/daemon` keeps only what those calls send and read (C3):
  the supervisor's worker frames, the TUI's direct worker link with its session-plane reconnect,
  and the worker endpoints are gone, so no old-wire code serves a session. The runtime daemon's
  lock records its
  holder and restart owner, which that supervisor's boot reap spares though their command lines
  name the same socket. While nothing answers on `daemon.sock`, the runtime daemon serves its
  legacy greeter there (`crates/pa-runtime/src/daemon/legacy_greeter.rs`): each old-wire
  connection gets a `daemon_hello` that names no supervisor (`legacyGreeter`), its first request
  a failed `response` telling the client to restart, and discovery does not list it. A leftover
  supervisor keeps its sessions in the same transcript store; a session is owned by whichever
  process holds its session lease (`pa_core::session::lease`), so the two never write one
  session. The runtime
  daemon runs interactive turns on its task lanes (steers, follow-ups, `session.abort` parking the
  lane with the unread steers back at its front, `abort_and_send_queued`, withdraw and restore,
  `session.compact` in the lane, and an `agent/<id>/accepted` per input naming its task); a
  parked lane does not survive its restart. Its sessions have the old supervisor's recovery
  (`crates/pa-runtime/src/session/faults.rs`, with the policy and the revival rules shared from
  `pa_core::session::crash` and `pa_core::session::revival`): the process panic hook attributes
  a panic on a session's threads to that session, and a stuck cell ends its lifetime the same
  way; the work running fails with the crash's reason and is not rerun; the crash is appended to
  `<agent dir>/runtime-daemon/session-crashes.jsonl` (the database's `crashes` table), stored as
  `agent/<id>/crashed`, and kept in the transcript as display-only rows (`session.snapshot`'s
  `lastCrash`); the programs the session's commands left running are reaped from its orphan
  journal; the session is rebuilt from its transcript with the same backoff, give-up
  (`agent/<id>/recovered`, or `/failed` and the session closed) and one-time kernel-reset
  notice, the calls the crash cut off answered once as of unknown outcome. It keeps the
  sessions it holds in the database, and a runtime daemon that starts after one that died
  revives those with unfinished tasks: their orphans reaped, the death recorded as a
  `daemon_restart` crash, the interrupted task run again, continued behind the
  interrupted-turn notice (as the same task, its prompt not repeated) or left over, or, on the
  second death in a row under it, settled as failed. Its sessions' kernels serve `schedule.*` and
  `rlm_heartbeat.*` on the stored jobs an earlier release's supervisor kept (`pa_core::cron`), fired by the
  runtime's kept timer sources (`crates/pa-runtime/src/daemon/schedules.rs`) under the store's
  claim and catch-up rule; a supervisor an earlier release left running holds its own sessions
  under their leases, so a job never fires in both daemons. An
  idle session it held when it died is held dormant and woken under its lease when a job of its
  is due; a session stopped on purpose is not. Its sessions' subagents are runtime sessions
  recorded in the old supervisor's RLM spawn ledger and display files
  (`pa_core::session_engine::rlm_ledger`, written by `crates/pa-runtime/src/subagents/family.rs`
  at spawn, settle, rename and delete; a spawn whose edge is not written is refused), with RLM
  heartbeats of their own; a parent it opens again (created, revived or woken) reopens the live
  children the ledger records under its transcript, each on its own transcript, as settled
  children, and a root's stop ends its subagents with it (the reopen stops too).
  `agent_message.wait` parks on pa-core's receiving side
  (`pa_core::session_engine::agent_messaging::wait_for_arrival`) and refuses
  a cycle from the wait edges of every session it runs; `agent_observe.*` reads the family it
  runs. A row delivered to one of its root sessions (a settled child's notice, an agent
  message within the sender's wake budget, a steered kernel notice) wakes the session as the
  old supervisor's notice turn did: a `Steer` empty input that a turn still reading steering takes,
  and that otherwise runs as its own task over the session's own rows, not waiting for its
  children; a `Record` notice only persists and a `WakeIdle` one is dropped by a busy session
  (`pa_core::session_engine::bash_notices`). `session.wait_idle` waits for those notice turns
  too. Its kernel timer, watch and webhook sources are kept in the database and run again after
  a restart for the subscriptions the bus keeps. A webhook (phase 9, `pa-runtime`
  `sources.rs`, `sources/secrets.rs`) exists only there: a headless run, which keeps nothing,
  refuses one. It listens on loopback only; its row names its port, path, body limit and the
  `auth.json` entry (`webhook:<name>`, a shape no provider list reads) that holds its token or
  HMAC key, never the secret, which only the defining call's answer shows (a generated token,
  once) and `event-define remove: #t` deletes. Started again it takes its own port when free and records
  a new one otherwise, so `event-list` shows where it listens. Every event it publishes is
  Untrusted, so the turn it starts runs behind the trust gate. A client opening a session it holds open
  already (one its boot revived) is answered with that session, as the old supervisor's
  create-open reuse did, and a change or state read right after `session.create` waits for the engine's
  first build. The daemon-backed CLI commands (`list`, `sessions`, `stop`, `rename`, `send`,
  `schedule`) speak wire2 to it (`crates/pa-cli/src/daemon_command.rs`:
  `sessions.list` rows in the old supervisor's summary shape, `session.send` delivering the
  old supervisor's `agent_message` row and waking a saved session, `schedules`/`schedule.add`/
  `schedule.cancel` on the same job store). For the ACP client it answers what that client asked
  of the old supervisor (phase 7g-2): `session.create` takes the client's launch `options` (model,
  thinking level, system prompt, resources, autonomous run, goal, execution mode), kept in the
  database so the session's revival or wake builds it the same way; `session.set_model`
  switches a running session within the settings' `allowedModels` (pa-core's
  `load_model_allowlist`/`assert_model_allowed`, the old daemon's gate: unreadable settings or a
  malformed `allowedModels` refuse every model); `session.set_mcp_servers` admits one client's MCP servers, fenced by its owner id;
  a scheduled job made or cancelled publishes `agent/<id>/schedules`; and the `models`,
  `settings`, `sources` and `subscriptions` queries answer. A root session stopped and opened
  again waits for its new engine's build. The user's `!` commands run on pa-core's user bash
  (`pa_core::user_bash`: one command at a time per session, the run, its `bash_*` events and its
  `bashExecution` row, the old worker's `execute_bash`, `execute_bash_and_wait` and
  `abort_bash`): the runtime daemon answers `session.bash` (its
  `bash_start`/`bash_output`/`bash_end` on `agent/<id>/stream`, its row saved and joined to the
  model's context, or steered into a running turn) and `session.abort_bash`; stopping a session
  or the daemon kills its running command first and admits none while it stops (phase 7g-3).
  The rest of what the ACP client asked of the old supervisor it answers too (phase 7g-5):
  `session.pause_input`/`session.release_input` hold a session's input for the calling
  connection (nothing queued starts; resuming a parked lane leaves it held), released by the
  connection's end and by the session's stop, so no departed client keeps a session from
  running; `session.cancel_task` cancels one prompt (queued: taken out; running: its turn
  aborted); `session.wait_idle` with `"subagents": false` waits for the session's own run
  (`wait_for_headless_completion`) and answers the autonomous accounting and the live
  background jobs; `session.model` answers the model, level and supported levels
  (`get_connection_state`), and `session.set_effort` clamps the level to the model (unless the
  call asks for an `unlisted` standard level, which the session's live provider target then
  lists until a rebuild), records the row only on a change and lets the settings' default
  follow, the old daemon's `set_thinking_level`; `session.children`/`session.cancel_child` answer the subagent roster
  (`get_rlm_children`/`cancel_rlm_child`).
  The ACP mode lives in pa-runtime (`crates/pa-runtime/src/acp/`, phase 7g-4) and sends its
  commands through a command-level transport
  (`acp/transport.rs`, `DaemonTransport`): pa-cli spawns or awaits `daemon2.sock` and ACP drives
  the runtime daemon on wire2 (`acp/wire2_link.rs`, `Wire2Link`, phase 7g-6), each old command
  as the wire2 frames that do the same (a prompt is a publish answered by its task's
  `agent/<id>/done`). `--no-session` there is the old daemon's client-owned in-memory session:
  `session.create {"ephemeral": true}` (`daemon/handlers/owned.rs`) keeps no transcript file, no
  options row, no lease and no held-session record (nothing to revive), and ends on
  `session.stop` (ACP's teardown) or 30 s after its owner's last connection ends, as the old
  daemon's owned worker did; the owner is the creating connection's `hello` name (`acp:<pid>`).
  Nothing of an ephemeral session reaches `agent.db` either (phase 7g-6b): the runtime's stores
  keep no event, task or state of it or of the subagents it spawns (`log_stores.rs`
  `Unstored`); its events still run their routes and reach live listeners, with `seq` 0 as a
  live-only event has. A subagent's status changes reach its parent's `agent/<id>/stream` as
  the old worker's `rlm_child_update` (its roster row, once per status), a cancelled child's
  roster status is `cancelled`, each runtime-daemon session answers a faux script from a queue
  of its own (`faux-<session id>`), its subagents run `PRIME_AGENT_FAUX_CHILD_SCRIPT` when the
  script names none for them, and `session.system_prompt` answers an open session's system
  prompt (the old `get_system_prompt`).
- Sessions persist on disk in the transcript store (`pa_core::session::store`), so every
  recovery above starts from the transcript. The default store is one SQLite database,
  `<agent dir>/agent.db` (`odin/store`): each transcript is kept byte for byte as its JSONL lines,
  addressed by its `<sessions dir>/<id>.jsonl` locator. It runs WAL with `synchronous=NORMAL`:
  a write returns once committed, which survives a crash of the process; a power loss can drop
  the last commits but never corrupts the database. JSONL session files are imported (in the
  background, or whole on their first write) and left in place, read-only, as the rollback;
  `prime-agent export-jsonl` writes the JSONL format back (`docs/legacy-upgrade-contract.md`,
  "Storage migration"). The global setting `"transcriptStore": "file"` keeps one JSONL file per
  session for one release. The agent's other state lives in the same database
  (`pa_core::agent_state`): schedules and heartbeats (`scheduled-jobs.json`), the harness
  stores, the reuse ledger, the event bus and the crash log, each still addressed by its file's
  path. A store reads its file until the database holds it; its first write, or the daemon's
  background import, brings it in whole, and the file is never written again. With the file
  transcript store they stay files.
- Fault-injection seams for tests (`panicOn`, `(test-block marker)`, `(test-host-request type payload)`, the export hold) exist
  in debug builds only.
- No stubs, no `todo!()`, no swallowed errors (`anyhow` bubbling to UI is fine).

## References

- Cursor Bugbot's PR review rules (`.cursor/BUGBOT.md`) mirror the standards in this file - update both whenever either changes.
