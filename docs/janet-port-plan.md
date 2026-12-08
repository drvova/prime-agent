# Plan: porting the rest of the Rust code to Janet

## Where we are

The Janet port (`src/`, about 7,500 lines with tests) covers the product's
core loop end to end. The Rust workspace it replaces is about 570,000
lines of non-test Rust. Measured honestly, the port holds roughly 1–2% of
the code: a working skeleton of every layer, not parity. This plan names
what remains, in the order it can land, and how each step is checked.

| Rust crate | Non-test lines | Janet today | Remaining |
| --- | ---: | --- | --- |
| `pa-core` | 201,070 | kernel, tools, session, compaction, MCP, web, worktrees, checkpoints, history (≈4k) | most of it, see W3–W8 |
| `pa-tui` | 127,726 | a line editor, an event renderer and slash commands (≈400) | almost all, see W10 |
| `pa-ai` | 53,630 | Anthropic, OpenAI Chat, faux (≈250) | providers, OAuth, quotas, billing, see W2 |
| `pa-runtime` | 42,916 | bus, lanes, runtime, RPC/ACP, daemon (≈800) | wire2, trust gate, subagent ledger, sources, see W9 |
| `pa-cli` | 29,079 | modes and options (≈110) | commands, login, update, see W11 |
| `pa-types` | 18,458 | scope and ids | grows with each workstream |
| `pa-shell` | 7,020 | none (commands run on `/bin/sh`) | built-in shell, see W4 |
| `pa-telemetry` | 6,791 | emitter (≈70) | schema and sinks, see W12 |
| `pa-agent` | 5,958 | folded into `agent.janet` | loop guards, see W3 |
| `pa-models` | 3,890 | catalog refresh (≈20) | live catalog transport, see W2 |
| `pa-log` | 2,251 | WAL store (≈160) | SQLite parity decision, see D3 |
| `pa-sources` | 1,543 | timers, watches, webhooks (≈170) | heartbeats, catch-up, see W9 |
| `pa-chez` | 1,676 | replaced by the Janet kernel | nothing (by design) |
| `pa-perf` | 6,497 | none | benchmarks, see W12 |

## Principles

1. **Port behaviour, not structure.** Each step starts from the Rust
   crate's README (scope, non-goals, public API) and its tests. The Rust
   tests are the specification: every ported area brings over the tests
   that pin its behaviour, rewritten in Janet. A behaviour without a test in
   Rust gets one in Janet before it is ported.
2. **Things that do not port, by design.** The Chez-specific kernel surface
   (reader refusals, R6RS printing, the Scheme golden corpus, Steel
   aliases), the legacy supervisor wire and greeter, the Python-era replay,
   and update transactions toward earlier releases. Their Janet equivalents
   are the sandbox and its own golden corpus (W1).
3. **Every phase lands green.** `make janet-test` passes at the end of each
   step, and each step is one commit (or a short series) on the port branch.
4. **Rust stays the product until cutover.** Nothing in `crates/` is
   deleted or changed by this plan until W13.

## Decisions needed before W2

- **D1 — Wire compatibility.** Should the Janet daemon speak the Rust
  runtime's wire2 (so the Rust TUI, ACP clients and editors keep working
  against it), or its own protocol? wire2 costs about one extra workstream
  but makes a gradual cutover possible. *Recommendation: wire2.*
- **D2 — Built-in shell.** The Rust product runs `bash` on its own shell
  (`pa-shell`, with `ls`, `grep`, `sed`, `find`, `jq` inside the daemon).
  Port it (about 7k lines plus a jq interpreter), or keep `/bin/sh`?
  *Recommendation: keep `/bin/sh` now; port the shell last (W4b) only if
  Windows or hermetic runs need it.*
- **D3 — Storage.** The Rust store is SQLite (`agent.db`). Janet has no
  SQLite without a C shim. Keep the WAL file, or add a `csrc/sqlite.c`
  shim and read existing `agent.db` files? Reading existing user data needs
  the shim. *Recommendation: the shim, at the OS boundary like TLS.*
- **D4 — TUI scope.** The Rust TUI is 128k lines (agents view, pickers,
  images, mouse, themes). Full parity, or a reduced terminal UI?

## Workstreams, in order

Each workstream lists its Rust sources, its Janet target, and the verifier
that closes it. Sizes are the Rust non-test lines it covers.

### W1 — Kernel hardening and golden corpus (kernel: 39k)
- Sources: `pa-core/src/kernel/{call_policy,cancellation,edit_checks,
  edit_matches,command_cache,condensed_outputs,orphan_journal,
  persistent_shells,spill,test_runs,hypotheses}`, `kernel/scheme/{limits,
  jobs,scheduler,host_requests,api_help}`.
- Target: `src/kernel/`, `src/tools.janet`: the edit matcher and checks,
  output spill and condensing, the orphan journal (reap programs a crashed
  session left), persistent shells, test-run capture, the step budget per
  session setting, `api-help` topics.
- Verifier: a Janet golden corpus (`test/golden/expected.jsonl`, blessed
  with `BLESS=1`) of cell inputs and results; the confinement and fuzz
  tests ported from `chez/confinement_tests.rs` and `chez/fuzz_tests.rs`.

### W2 — Providers, auth, models (pa-ai 54k, pa-models 4k, core auth 9k)
- Sources: `pa-ai/src/providers/*` (Anthropic incl. caching and thinking,
  OpenAI Responses and Completions, Codex, Azure, Google/Vertex, Bedrock,
  Mistral), `oauth/*`, `quota`, `billing`, `stall_watch`, `loop_guard`,
  `admission`, `models_generated.rs`; `pa-core/src/auth`, `pa-models`.
- Target: `src/ai/providers/<name>.janet`, `src/ai/oauth.janet`,
  `src/auth.janet` (`auth.json` compatible), `src/ai/catalog.janet`.
- Order: Anthropic parity (prompt caching, thinking, images), OpenAI
  Responses, OAuth (PKCE, callback server), then the rest.
- Verifier: the providers' recorded-stream fixtures replayed against the
  Janet parsers; a live test per provider behind an env flag.

### W3 — Session engine (session_engine 62k, pa-agent 6k)
- Sources: `pa-core/src/session_engine/*`: auto-retry and error
  classification, the compaction family (background, carry, files, refill,
  thresholds), context edits and thinning, goals (driver, judge,
  verification), refine/better, side runs (`/btw`), slash commands,
  harness digest, cache warming, cost limits, todo reminders, image
  budgets, turn boundaries, wire events.
- Target: split `agent.janet` into `src/engine/` modules named for what they
  own.
- Verifier: the session engine's tests ported; transcript fixtures from the
  Rust test suite replayed, comparing the emitted events.

### W4 — Tools to full parity (tools, fs_edit, fs_search, symbol_index, web_*, prefetch: 14k)
- `fs-symbol`, `output-read`, `context-edit`, `goal`, `refine`, `better`,
  `event-*`, `attach-image`, `rz-*` (rizin, behind a check that it is
  installed), web crawl/read parity (readability, PDF capture via a
  browser).
- W4b (only if D2 says so): the built-in shell from `pa-shell`.
- Verifier: `prompt_guards.rs`'s rule ported: every kernel function and the
  capability reference agree.

### W5 — Session storage and lifecycle (session 15k, agent_state 1k, pa-log 2k)
- Leases, the display transcript, the saved-session catalog and its cache,
  usage scan, navigation and fork rules, revival, JSONL import and export.
- With D3 = shim: `csrc/sqlite.c` and `src/store/sqlite.janet` reading
  and writing `agent.db` as the Rust release does.
- Verifier: a real `agent.db` from a Rust install opened, listed, resumed
  and written by the Janet daemon; export round-trip byte for byte.

### W6 — MCP parity (mcp 11k)
- OAuth login for MCP servers, the kept tool catalog, server
  instructions, resources and prompts, `mcp-reload login: #t`, per-client
  servers over ACP.
- Verifier: the Rust MCP tests' fixtures; a fixture OAuth server.

### W7 — Settings, skills, packages, resources (settings 5k, skills 2k, packages 5k, resources 1k, prompts 2k)
- The full settings schema and switches, model-prompts TOML rule map, skill
  loading from disk with Janet sources, packages (install, resolve), the
  layered system prompt with its `prime-agent prompt` dump.
- Verifier: settings files from the Rust test fixtures load to the same
  values; the prompt dump matches its recorded layer breakdown.

### W8 — Scheduling and autonomy (cron 4k, autonomous 2k, refinement 3k, reuse 1k, agent_traces 2k)
- Scheduled jobs and heartbeats with the store's claim and catch-up rule,
  autonomous runs, refinement passes, the reuse ledger, trace upload.
- Verifier: the cron store tests; a daemon restart that fires a due job
  once.

### W9 — Runtime daemon parity (pa-runtime 43k, pa-sources 2k)
- With D1 = wire2: `src/runtime/wire2/` (frames, topics, replay after a
  sequence), the trust gate with its classes, subagent ledger and display
  files, attach/snapshot shapes, side runs, queue edits, setting switches,
  interaction hub (questions), restart owner (keeper) on unix.
- Verifier: `runtime_daemon_e2e`'s scenarios rewritten against the Janet
  daemon; the Rust TUI attached to the Janet daemon as an interoperability
  check.

### W10 — Terminal UI (pa-tui 128k)
- In D4's scope: chat view with markdown and code, the editor (history,
  autocomplete, external editor), pickers (model, effort, sessions,
  heartbeats, config), agents view, bash view, context view, crash and
  incident notices, keybindings, clipboard and images, mouse.
- Verifier: tmux user-level tests per screen (as `test-tui-tmux.janet`),
  plus pa-tui's inbound goldens replayed through the Janet client.

### W11 — CLI commands (pa-cli 29k, update 7k)
- Every `prime-agent` command and flag kept: sessions, list, stop, rename,
  send, schedule, mcp, package, config, login flows, export/import, prompt,
  status, doctor, shutdown; self-update and installer integration.
- Verifier: `prime-agent --help` and each command's help match the Rust
  release's; the command tests ported.

### W12 — Telemetry and performance (pa-telemetry 7k, pa-perf 6k, usage 1k)
- The versioned event schema with every adoption event, sinks and delivery
  worker; launch benchmarks (cold/warm ready, first paint, first eval).
- Verifier: the hanging-sink test for every launch path; benchmark budgets
  checked in CI.

### W13 — Cutover
- Install and upgrade path, release archives, CI on the port, the Rust
  crates retired only once every verifier above passes and a release
  candidate runs as the daily driver.

## Rough sequencing

W1 → W2 → W3 → W5 can start now; W4, W6, W7 and W8 follow W3; W9 waits
for D1; W10 waits for D4 and W9; W11 and W12 run alongside W9–W10; W13 last.
Each workstream is several sessions of work; the largest (W2, W3, W10) are
best split into per-module steps of a few thousand Rust lines each.
