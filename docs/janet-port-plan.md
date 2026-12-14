# Plan: porting the rest of the Rust code to Janet

## Where we are

Counted on `port/r15-cutover` (December 2026): the Janet port holds about
82,000 lines of sources (`src/`), 30,000 lines of tests in 176 test files
(`test/`, all run by `make janet-test`), 1,000 lines of C shims at the OS
boundary (`csrc/`) and 300 lines of benchmarks (`perf/`). The Rust workspace
it replaces is about 570,000 lines of non-test Rust. The Janet sources are
denser (no type declarations, serde derives or wire structs, one daemon
instead of two), so the line ratio understates coverage: every workstream
below has landed its main behaviour with its tests, and what is left is
each section's latest Remains plus the cutover walk under W13.

| Rust crate | Non-test lines | Janet today (lines) | What stands open |
| --- | ---: | --- | --- |
| `pa-core` | 201,070 | ≈36,200: kernel (3,300), engine (4,900), cron (1,100), web tools (11,200), MCP (3,100), session, tools, settings, skills, checkpoints, worktrees, history and the rest of `src/*.janet` | W1–W8 Remains |
| `pa-tui` | 127,726 | ≈11,500: `src/tui/`, `src/tui.janet`, the width tables | the screens and keybindings W10 lists as not ported |
| `pa-ai`, `pa-models` | 57,520 | ≈9,800: `src/ai/` (every provider the release streams, OAuth, quotas, catalog) | W2 Remains; live runs per provider (W13 item 8) |
| `pa-runtime` | 42,916 | ≈4,600: `src/runtime/` | W9's tier-preference row, keeper scenarios, the scenarios its map lists without a test |
| `pa-cli` | 29,079 | ≈4,600: `src/cli/`, `src/main.janet`, `src/incident/` | W11's review Remains (the Prime Inference fallback template, a profile's credential choice); help matches all 41 command paths |
| `pa-types` | 18,458 | ≈2,600: `src/std/`, `src/types.janet` | grows with the rest |
| `pa-shell` | 7,020 | ≈8,700: `src/shell/` (the built-in shell, its utilities, jq) | W4b Remains |
| `pa-telemetry`, `pa-perf` | 13,288 | ≈3,700: `src/telemetry/`, usage, `perf/` | W12's TUI events |
| `pa-agent` | 5,958 | folded into `src/agent.janet` and `src/engine/` | — |
| `pa-log` | 2,251 | ≈440: the WAL store, the `agent.db` importer | — |
| `pa-sources` | 1,543 | ≈450: timers, watches, webhooks, the schedule grammar | — |
| `pa-chez` | 1,676 | replaced by the Janet kernel and `csrc/slice.c` | nothing (by design) |

The launch path compiles nothing once the daemon has made the launch image
(`src/launch_image.janet`): `make janet-bench` on a quiet 4-CPU machine
reads cold-start 0.05 s, cold-ready 0.38 s, warm-ready 0.60 s and
kernel-first-eval 0.09 s (they were 0.87, 2.65, 1.01 and 0.28 while every
process compiled its ~330 modules).

What stands between the port and retiring `crates/` is W13's verifier walk
(its numbered list): (1) every workstream's latest Remains closed with its
test; (2) the long-used-install run of the importer on a real
`~/.prime/agent` copy; (3) the W9 scenarios still without a Janet test;
(4) the W10 screens without a tmux test; (6) the telemetry guard against a
black-holed route and a silent resolver; (7) the TypeScript and npm legacy
upgrade gates; (8) live runs per provider with real keys; (9) a Janet
release candidate published and used as the daily driver; (10) a macOS
archive (the sources read `/proc`), with Windows staying on Rust. Item
(5) is closed, and (2), (6) and (7) are closed but for what is named
here. Nothing in `crates/` is changed until they are.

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

## Goal and decisions

The goal: zero Rust compile-time overhead, no JVM or Node, no external
package sprawl, and full architectural parity with `prime-agent`: a
self-improving RLM harness whose model works through a persistent,
sandboxed Janet REPL (`eval`) for files, shell, tools, sub-agents
(`rlm-spawn`) and context management, on a durable continual harness and an
event-driven daemon runtime. The decisions follow from it:

- **D1 — Wire: the Janet daemon's own protocol.** Parity is
  architectural: one daemon, topics with durable replay, task lanes,
  attach/snapshot, the same session commands. The Rust TUI and wire2 retire
  with Rust, so wire2 byte compatibility is not a goal; ACP stays, since
  editors speak it.
- **D2 — Shell: built-in, last.** A Janet built-in shell (pipelines,
  redirections, `ls`/`grep`/`sed`/`find`/`jq` in-process) is part of parity
  and removes the last dependency on the host's userland; it lands as W4b.
  Until then `bash` runs `/bin/sh`.
- **D3 — Storage: the Janet WAL store.** No SQLite shim (no library
  dependency). Existing installs are brought over once by an importer that
  reads `agent.db` through the `sqlite3` program when it is present, and the
  JSONL session files otherwise.
- **D4 — TUI: full parity, in Janet.** Every screen of the Rust TUI is
  rebuilt on `csrc/tty.c` and ANSI output; no curses or other library.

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
- Done (branch `port/w1-kernel`):
  - The golden corpus, the edit ladder with seen lines, and the spill store
    with `output-read`.
  - The per-session step budget: `kernelCellStepBudget` and
    `(session-info "step-budget" n)`, where a raise asks the call policy
    (`src/kernel/scheduler.janet`).
  - The bash command cache, invalidated by the file writers
    (`src/kernel/command_cache.janet`).
  - Typed test-run summaries for cargo, pytest, unittest, jest, vitest and
    go (`src/kernel/test_runs.janet`).
  - Condensed progress output with its whole text under a handle
    (`src/kernel/condense.janet`).
  - The orphan journal, reaped when a session opens and reported to the
    model (`src/kernel/orphan_journal.janet`).
  - Persistent shells: `(bash cmd :persistent true)`, `shell-list`,
    `shell-tail` and `shell-kill`, where a kill is sent only to a group whose
    recorded start identity still matches
    (`src/kernel/persistent_shells.janet`).
  - `api-help` topics and BM25 search (`src/kernel/api_help.janet`).
  - Confinement tests against `src/kernel/sandbox.janet`
    (`test/test-confinement.janet`, with the open names pinned in
    `test/fixtures/open_globals.txt`), and the seeded fuzz test
    (`test/test-fuzz.janet`, `PA_KERNEL_FUZZ_SEED` and
    `PA_KERNEL_FUZZ_CASES`). Writing them found and fixed a bug: a fiber
    made in an earlier cell escaped the step budget of the cell that resumed
    it.
- Done (branch `port/r10-runtime`):
  - `edit_checks` (`src/kernel/edit_checks.janet`): after `fs-write` or
    `fs-edit` the cheapest check for the file's project runs (ruff or
    `py_compile`, `cargo check -p <package>`, tsc, `go vet`), its learned
    cost and finds kept per project under `<agent dir>/edit-checks/`
    (decay 0.7, a reprobe every 8 skips), within a budget learned from its
    cost; a check that outlasts it goes on, and its diagnostics arrive as a
    `[bash-done]` notice at the start of the next cell. The outcomes are
    the capability event's `edit_check.fact` (`test-edit-checks`).
  - `hypotheses` (`src/kernel/hypotheses.janet`): `rlm-spawn :approaches`
    runs 2 to 6 children, each in a worktree of its own, ranks them by a
    `:check` (a shell command run in each worktree, or a function), keeps
    the winner's worktree and removes the others; `:timeout-ms` cancels
    stragglers, `:better` adds the brief, and the run is the
    `hypotheses.record` fact (`test-hypotheses`).
  - The daemon's persistent-shell methods were already W9's
    (`src/runtime/kernel_activity.janet`: `persistent_shells`, `.tail`,
    `.kill`).
  - The step budget's changes and exhaustion (`step_budget.fact`) and
    `api-help` lookups (`api_help.fact`) reach their capability events
    (`test-commands`).
  - A per-cell memory bound: none, as in Rust (Chez counts allocation per
    process, so the Rust kernel has no per-cell budget either; AGENTS.md
    "Not bounded").
- Explained (branch `port/r14-runtime`), W12's table-fill observation (a
  cell filling a table with 100,000 `(put t x (string x))` takes about
  7 s): not the kernel. Plain `janet` outside any kernel takes the same
  time (5.5 s for 100,000 consecutive integer keys; 0.007 s for 65,536,
  0.5 s for 70,000; string keys, scattered integers and arrays stay fast).
  Janet 1.37.1's number hash (`value.c` `janet_hash`: `(hi ^ lo) *
  2654435769`, rotated by 16) gives an integer-valued double, whose low
  mantissa bits are zero, a hash whose bits 16 and up are zero once the
  integer passes 2^16, so in a table of more than 65,536 slots every such
  key lands in the first 65,536 and the probing runs grow quadratically.
  Core Janet's, not the port's to change (the port runs stock Janet
  1.37); `kernel-compute` keeps its table at 10,000 entries, and a cell
  that needs a large integer-keyed map can key by string or use an array.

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
- Done (branch `port/w2-providers`):
  - `src/ai/turn.janet`: the provider-independent turn shape, the
    conversation transform (images for non-vision models, another model's
    thinking as text), cost, and `turn/stream`, the one streamed POST every
    network provider goes through, with the stall watch (300 s without an
    event, pings not counting, cut as a retryable timeout) and the loop
    guard screening every parsed event.
  - `src/ai/providers/anthropic.janet`: Messages parity for prompt caching
    (split static system prefix, last-user and tool markers, 1 h retention
    via `PI_CACHE_RETENTION`, blended cache-write price), thinking
    (adaptive, budgeted and always-on models, signature replay, redacted
    blocks, `output_config` effort), images, OAuth (`sk-ant-oat`) identity
    headers and betas, and the stream's failure cases (error event, refusal,
    unknown stop reason, missing `message_stop`).
  - `src/ai/providers/openai-chat.janet` (Completions, with compat's
    `maxTokensField` and reasoning effort) and
    `src/ai/providers/openai-responses.janet` (Responses: reasoning items
    replayed from their encrypted content, call ids `call|item`, failure
    and incomplete events); `src/ai/providers/faux.janet`;
    `src/ai/providers.janet` is the dispatcher by the model's `:api`.
  - `src/ai/catalog.janet`: the 185 entries of `models_generated.rs`, merged
    into `src/ai/models.janet`'s catalog; `models.janet` also has the full
    provider-to-key-variable table, key pools and base-URL overrides.
  - `src/ai/oauth.janet` (SHA-256, base64url, PKCE, the local callback
    server, paste parsing, token requests, the Claude login and refresh) and
    `src/auth.janet` (`auth.json` read/write compatible with the Rust
    release: locked atomic 0600 writes, `!command`/variable/literal keys,
    the Rust resolution order, expired sign-ins refreshed and written back);
    sessions and their sub-agents resolve their model through it.
  - `src/ai/loop-guard.janet`: the exact-cycle and semantic paragraph
    detectors with the Rust thresholds; the level follows the model family.
  - `src/ai/quota.janet`: the Anthropic, Codex, Copilot and Synthetic usage
    fetchers and the ISO-8601 parser.
  - Tests: `test/test-providers.janet`, `test/test-auth.janet`,
    `test/test-loop-guard.janet`, `test/test-quota.janet` (fixtures from
    the Rust tests; quota fixtures copied under `test/fixtures/quota/`).
- Done (branch `port/w2-providers2`):
  - `src/ai/turn.janet`: case-insensitive `merge-headers`, the thinking
    ladder (`supported-thinking`, `clamp-thinking`, `thinking-name` over a
    model's `:thinking-levels`), per-provider error wording (`:error-text`)
    and full-URL targets in `turn/stream`.
  - `src/ai/providers/openai-codex.janet` (Codex Responses over SSE: the
    JWT's account id header, `originator`/User-Agent, the endpoint's own
    error, failure and terminal events, the usage-limit message, service
    tier cost multipliers), `azure-responses.janet` (deployment map, the
    v1 and dated routes, `api-key`), `google.janet` (Gemini and Vertex:
    thinking budgets and levels per model family, signed parts replayed
    unmerged, function responses with images, Claude-on-Vertex call ids,
    stop reasons, Vertex URLs and the API key / access token / gcloud
    auth), `mistral.janet` (the reference's id hash, the reasoning switch,
    tool calls by index, the SDK's error wording, `x-affinity`); the xAI
    Responses variant (status-less reasoning replay, encrypted reasoning
    always included and attached from the completed response, a required
    terminal event) and the Copilot variant (no `service_tier`, no "off"
    effort); the Completions reasoning-effort compat rule.
  - `src/ai/oauth-codex.janet` (browser PKCE on localhost:1455 with the
    paste and prompt fallbacks, the form token exchange, the account id),
    `oauth-copilot.janet` (Enterprise domains, GitHub's device flow with its
    backoff, the Copilot token exchange, model enabling, the token's API
    host) and `oauth-xai.janet` (the checked device flow, `slow_down`,
    a refresh that keeps the old refresh token); every flow takes a `send`
    transport and a `sleep`, so tests script them. `src/auth.janet` refreshes
    all four subscriptions (keeping `accountId` and `enterpriseUrl`),
    signs in through `login-subscription`, and routes a Copilot sign-in to
    its token's host; `prime-agent login openai-codex|github-copilot|xai`.
  - `src/ai/live-catalog.janet` (pa-models): the v1 schema with its entry
    and compat checks, pinning to the compiled transports and their
    headers, the bounded fetch (5 s, 8 MiB, no redirects, ETag), the
    `provider-model-catalog.v1.json` cache, `PI_OFFLINE`, and a coalesced
    refresh (hourly unless forced) that serves through `models/set-live`;
    the runtime starts it on a background fiber (`catalogUrl` names another
    catalog) and stops it at shutdown. `test/harness.janet` sets
    `PI_OFFLINE=1` so no test reaches the published catalog.
  - Tests: `test/test-provider-codex.janet`, `-azure`, `-google`,
    `-mistral`, `-variants`, `test/test-oauth-subscriptions.janet`,
    `test/test-live-catalog.janet` (shared helpers in
    `test/provider_fixtures.janet`).
  - Review fixes: the CLI's paste channel closes at the end of standard
    input, so an interactive sign-in's prompt (Copilot's domain) ends as
    cancelled instead of waiting forever; the tmux tests, which clear
    `PI_OFFLINE` for telemetry, point their daemons' `catalogUrl` at a
    loopback server, so no test fetches the published catalog.
- Done (branch `port/cli-rest`): `billing` (`src/ai/billing.janet`, the
  classifier's rules and its test; each reply's usage is stamped with its
  mode, saved as the transcript's `usage.billing`, which the spend history
  splits by); the quota fetchers reach the TUI's `/usage` page through the
  daemon's `usage`; live provider tests behind `PRIME_AGENT_LIVE_PROVIDERS`
  (`test/test-providers-live.janet`, skipped without it); the
  `test/test-phase8.janet` leak: a crashed kernel left its cell waiting in
  its thread (the thread, and the process, never ended) and its host call
  polling for 30 s; a dead kernel now fails its cells' waiting host calls
  (its programs stay for the reaper) and the
  host cancels the kernel's host calls when it closes or crashes.
  Review (`port/cli-rest-review`): the classifier's unspecified IPv4
  address is 0.0.0.0 only (any 0/8 address was free).
- Done (branch `port/r8-ai`):
  - `admission` (`src/ai/admission.janet` over the IO-free controller and
    pacing bucket of `src/ai/control.janet`, pa-types `control`): every
    network provider's request waits for a permit from the process's pool,
    keyed by provider, credential (a pinned named credential's stable
    identity, else the key's short hash) and model, served in
    service-deadline order; the controller learns from the rate-limit
    header families `turn/stream` reports and by AIMD from outcomes
    (throttled, overloaded, latency rise); `providerLimits.<provider>.maxConcurrent`
    caps a provider's requests in flight; a pooled key throttled or
    rejected before any output is rotated (cooldown until its reset, a bad
    key skipped for the process's life); the `agent provider admission`
    telemetry counts at session close. Tests: `test/test-control.janet`,
    `test/test-admission.janet`.
  - The models.json `oauth` descriptor credential is refreshed on the
    request path (`src/ai/descriptor_oauth.janet`, `auth/api-key`): within
    a minute of expiry it is refreshed once at the descriptor's token
    endpoint for every waiting request, the rotated refresh token written
    back; a failed refresh is the request's sign-in-again error
    (`test/test-descriptor-oauth.janet`).
  - The Rust detector's linear-work test (`test/test-loop-guard.janet`: a
    4x stream costs under 8x the CPU time at both levels). The session side
    of the loop guard was already done in `port/w3-compaction`.
  Review (`port/r8-ai-review`): compaction summaries, branch summaries
  and refinement passes are admitted as `:helper` requests, as pa-core
  sends them (they went as foreground); the unused `try-acquire` and
  `pacing` view were dropped.
- Done on `port/r9-ai`:
  - The Codex websocket transport (`src/ai/responses-websocket.janet` over
    `src/std/websocket.janet`, `providers/openai-codex.janet`): one
    connection per session (five-minute idle reuse), each `response.create`
    after the first sends only the new input with `previous_response_id`;
    a stale continuation (`previous_response_not_found`) is resent whole
    once on a fresh connection; a transport failure before visible output
    falls back to SSE and pins the session to SSE; the `transport` setting
    (`sse`, `websocket`, `auto`) chooses. `turn/stream` reads any framing
    through an `events` function. Test: `test/test-codex-websocket.janet`.
  - The Responses compaction endpoint (`openai-responses/compact`,
    `providers/compact-native`): a compaction on a model that supports it
    (`compat.supportsNativeCompaction`, else OpenAI gpt-5/gpt-6/gpt-4.1/o3
    on the Responses API) also posts `/responses/compact`; its opaque
    output items ride the summary row (`:native`) and are replayed, with
    the summary as companion text, only to the same provider, API and
    model; a failure keeps the text summary (`compaction.native: false`
    turns it off). The assistant message's item id is replayed too.
    Test: `test/test-native-compaction.janet`.
  - The Gemini explicit context cache (`src/ai/gemini-cache.janet`): a
    session's stable prefix (system instruction, tools, tool config) is
    created once as `cachedContents` above the model's floor (2,048 tokens
    for 2.5, 4,096 for 3), extended by PATCH, sent as `cachedContent`, and
    deleted at session close off the close path; a refusal (400/403/404)
    abandons it and resends uncached. Test: `test/test-gemini-cache.janet`.
  - Bedrock Converse Stream (`providers/bedrock.janet`): SigV4 in pure
    Janet (environment keys, session token, the shared credentials file and
    profile) or the bearer token (`AWS_BEARER_TOKEN_BEDROCK`), the AWS
    event-stream framing with both CRCs checked, Claude cache points and
    thinking. Test: `test/test-provider-bedrock.janet` (the Rust SigV4
    vectors).
  - The live catalog (`src/ai/live-catalog.janet`, `runtime/arm-catalog`):
    opening the `/model` picker (`session.model_catalog`) answers from
    memory and arms a coalesced background refresh (one cycle in flight,
    one queued); a prime-inference credential scope that changed since the
    last cycle (a sign-in or out) forces it; a cycle that changes the
    catalog publishes `runtime/models`. The bundled snapshot
    (`models.bundled.json` in `PI_PACKAGE_DIR` or beside the standalone
    executable) serves before the first cache or fetch, with the compiled
    prime-inference entries it lacks. The prime-inference live model list
    (`src/ai/prime-inference.janet`: parse, reasoning controls from the
    declared parameters, the build over the compiled templates with its
    half-coverage gate, a cache file per credential and team scope, a
    401/403 dropping the scope's snapshot; `models/set-prime-inference`).
    Tests: `test/test-prime-inference.janet`, additions to
    `test-live-catalog`.
  - The xAI and Copilot device flows count their deadline in wall time (a
    `now` clock), and their default wait ends at once when the UI's
    `cancelled?` turns true (`oauth/wait-ms`). Tests: additions to
    `test-oauth-subscriptions`.
- Done (`port/r10-engine`):
  - Native compaction: the provider's payload is kept on the compaction
    row (`:native`: format, provider, api, model, payload, companion), so a
    reopened session replays the provider's own compaction
    (`test-native-compaction`).
  - Bedrock: the profile's `credential_process` from the AWS config file,
    run through the shell with a 300 s limit, its result cached per profile
    and command until 300 s before its expiry (an unreadable expiry is used
    once, uncached); a cancelled resolution stops the process
    (`test-provider-bedrock`).
  - The plain OpenAI Responses provider rides the websocket mode (pa-ai
    plan.rs): the transport plan per setting, session and endpoint; the
    verified bases (api.openai.com, api.x.ai) and a learned verdict with a
    7-day TTL kept in `<agent dir>/responses-transport.json`; a probe with
    a 3 s connect timeout; two mid-stream failures in a row pin the session
    to SSE; `previous_response_not_found` and
    `websocket_connection_limit_reached` reset the chain; a connection
    older than 55 minutes is replaced. The counters are sent at session end
    as the `agent responses transport` telemetry event (`test-codex-websocket`,
    `test-runtime`). Codex shares the attempt (`responses/websocket-attempt`).
  - The daemon refreshes the prime-inference list hourly
    (`make-runtime :catalog-interval-ms` for tests,
    `test-prime-inference`); `scripts/package-janet.sh` stages
    `models.bundled.json` beside `mcp-services.bundled.json` (`test-dist`).
  - A replayed item id past 64 characters is pa-ai's `short_hash`
    (`src/std/short_hash.janet`, shared with Mistral; `test-providers`).
  - `geminiExplicitCache: false` sends every Gemini request uncached
    (`test-gemini-cache`); the Responses API is asked for
    `prompt_cache_retention: "24h"` when retention is long, in the turn and
    the compact request, unless the compat says no (`test-providers`).
  - Found done elsewhere: the `/usage` pacing rows (`port/r9-ui-release`);
    the TUI's cancel key for the device flows (Esc sets the cancel flag the
    flows read, `test-tui-login`).
- Remains (Rust behaves the same, recorded): Bedrock reads no container,
  instance or SSO credentials and has no non-streaming Converse in Rust
  either; Bedrock HTTP/2 is not ported (HTTP/1.1, as Rust under
  `AWS_BEDROCK_FORCE_HTTP1` or a proxy). The websocket counters have no
  `/debug` view: Rust's debug stats are read only by its tests. Codex does
  not count its `auto` choices in Rust either.
- Done (`port/r11-engine`):
  - Background endpoint discovery (pa-ai `discovery.rs`,
    `src/ai/endpoint-discovery.janet`): the route probe (`POST
    {base}/responses {}`: a 400/422 JSON error is supported, 404/405 not,
    anything else inconclusive) and the websocket probe (`response.create`
    with `generate: false`), each bounded, spaced and off every request's
    path; verdicts are learned into `responses-transport.json` (the Rust
    file, now with `responsesHttp`); a plain built-in Chat Completions model
    on a base that learned the Responses route moves to `openai-responses`
    once per session (not xAI, a compat model or a registered provider),
    and a 404/405 on a real Responses request demotes the base. The counts
    go out at session end as `agent endpoint discovery`. Rust defines the
    sweep but starts it nowhere; the daemon starts it at boot (never a
    print run, never offline, loopback bases skipped)
    (`test-endpoint-discovery`, including a hanging probe that never delays
    a request).
  - The Responses request's session affinity headers (`session_id`,
    `x-client-request-id`, unless the compat or `cacheRetention: none` says
    no) and the OpenCode headers on the Responses provider; a connection
    that answered an error event at a response boundary
    (`previous_response_not_found`, a provider error) is kept for the
    request resent whole (`test-codex-websocket`).
  - Checked, no change needed: the Responses transport counts are already
    collected per session as it ends (children and print runs are runtime
    sessions that end through `stop-session`) and cleared after.
- Done (`port/r12-mcp-providers`): the OpenCode headers on the Chat
  Completions, Google and Anthropic providers (`turn/opencode-headers`,
  shared with Responses: the `prime-agent` User-Agent and the session as
  `x-opencode-session` beneath the caller's headers, in any case, for
  `opencode` and `opencode-go` only); pa-ai's `opencode_session.rs` ported
  whole over the four transports (`test-opencode-session`).
- Review (`port/r11-engine-review`): the daemon's sweep targets are
  `runtime/discovery-targets`, with pa-core's
  `discovery_targets_skip_declared_chat_completions_and_loopback_endpoints`
  ported (`test-endpoint-discovery`).
- Review (`port/r9-ai-review`): the claimed but untested behaviours got
  tests: a prime-inference sign-in forces the catalog refresh the hour
  would skip (`test-prime-inference`), and Bedrock's credentials come from
  the keys, else the profile's section of the shared credentials file, with
  the profile's region (`test-provider-bedrock`).
  Fixed: a Codex websocket transport failure after output now pins the
  session to SSE as well (pa-ai `record_failure` pins on every transport
  failure; the port pinned only before output), with a regression test in
  `test-codex-websocket`. The daemon goldens' context estimate reads 4.2k
  in place of 4.1k from a checkout with a long path (the built-in skills'
  `<location>` paths are in the prompt); from a shorter checkout path it
  passes, on the base as on this branch.
  Second review pass: the Gemini cache now deletes an entry whose create
  or extension was still answering when its session ended (pa-ai
  google_cache `store`; the port kept it in the dropped session state
  until its TTL), with a regression test in `test-gemini-cache`. Checked
  against the Rust and found faithful: prime-inference's reasoning
  controls and template build, Bedrock's endpoint and region resolution
  and stop reasons, the compact endpoint's body and reply reading. Both
  minor gaps named here (google_cache's `explicit_cache: false` and the
  compact request's `prompt_cache_retention`) are closed in
  `port/r10-engine`.
  `test-runtime-daemon-goldens` (3 of 5, ~4.2k for ~4.1k) failed in this
  pass's full run and fails the same way on the base
  (claude/prime-agent-janet-port-ozr9zh) extracted to /tmp/r9b, so the
  short-path claim above does not hold everywhere; it is not this branch's.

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
- Done (branch `port/w3-engine`): `src/agent.janet` is the thin entry over
  `src/engine/`: `session` (open/close, the host-call router, the default
  tool modules), `turn` (the turn loop), `family` (sub-agents), `errors`
  (provider error classification: diagnostics, subtypes, HTTP status),
  `retry` (backoff with jitter, caps, abort, output-limit continuation;
  `retry`/`retry-end` events), `cost` (per-session and per-day spending
  caps with the 80% warning, lineage to the parent's meter; `costLimits`
  in global settings), `todos` (the `todo` tool's list, patches and the
  turn-end and per-cell reminders), `context-edits` (`context-edit` drop,
  restore, note, status; the request view only), `goals` (`goal` start,
  token and cost budgets, continuation with the no-progress cap, the
  judge's verdict with cited evidence, `check:` commands), `boundary`
  (a compaction a cell asks for runs after the step's cells; the live
  context-usage estimate), `digest` (the `[harness-digest]` row, delivered
  at a turn's start and after a compaction when the harness state's
  fingerprint changed; memories moved there from the system prompt), and
  `wire` (the one session-event builder the runtime daemon publishes; the
  context-usage estimate rides the next text). Tests:
  `test/test-engine-{errors,retry,cost,todos,context,goals,digest,wire}.janet`.
- Done (branch `port/w3-compaction`): the compaction family
  (`src/compaction.janet` thresholds: `should-compact?` and
  `background-due?` on the window, reserve and output cap; `engine/compaction-carry`
  carries the user's own messages, the goal and the todos across a summary;
  `engine/compaction-files` re-reads the recent files as a
  `compaction_recent_files` row; `engine/compaction-refill` ends a turn whose
  context refills right after each compaction; background summaries start
  at a settled turn and are adopted by the next compaction), context
  thinning (`engine/context-thinning`: aged `eval` results in the request
  view as head, spill pointer and tail, replayed at each crossing so the
  prompt cache breaks only there; `contextThinning`, off by default), image
  budgets (`engine/image-budget`: each provider's count and byte limits,
  `images.maxInContext`), the loop guard's session side
  (`engine/loop-guard`, and a `repetition_loop` stream retried once with the
  nudge), stalled-reply and stream-drop continuations
  (`engine/stalled-reply`, `engine/retry`), the goal driver's no-progress
  backoff, `Retry-After` read by the providers (`src/ai/retry_after.janet`),
  context edits and goal state persisted as `context_edit` and
  `thread_goal_state` rows and folded on reopen, `refine` on the auxiliary
  model (`engine/auxiliary-model`, `auxiliaryModel` and `allowedModels`),
  `better` (`engine/better`: the read-only helper with its read budget and
  grounding passes, the reply contract, the verification of cited paths,
  commands and symbols with one refine pass, acceptance checks armed by a
  prompt and run in the background at turn end, a failed round steered onto
  the session, the project's learning), the daemon's
  `session.record_better_outcome` and side runs' `kind: "better"`,
  `previousTurns`, tools off in a side thread and its transient retries.
  Tests: `test/test-engine-{compaction,thinning,images,better,loop-guard,stalled,revival}.janet`
  and additions to `test-engine-{retry,goals}` and `test-side-runs`.
- Done (`port/core-rest`): a delivered digest offers the reuse ledger the
  harness entries it lists (`digest/shown`, `:offered` off the turn's
  path; the digest's ranking by query terms was already
  `harness_ranking`); the compaction estimate sizes each image the request
  sends as its provider does (`image-budget/image-tokens`: Anthropic's
  pixel area, OpenAI's tiles, Gemini's tiles, a flat estimate without a
  provider, an evicted image as its placeholder) from its PNG, JPEG, GIF
  or WebP header; a thinned result keeps a preview of its informative
  lines (`src/spill_preview.janet`, preview.rs without the learned noise
  shapes: anchors, failure lines by severity, rare tokens, gap markers and
  the tail with repeated runs folded; past 2 MiB the plain head and tail
  cut, and each text's preview kept while it lives). Tests:
  `test/test-spill-preview.janet` (Rust's fixtures, exact outputs, a
  seeded property test), additions to `test-engine-{images,digest,thinning}`.
- Done (branch `port/r8-ai`): cache warming (`engine/cache-warming`:
  requests ask for the `cacheRetention` setting unless `PI_CACHE_RETENTION`
  is set, each settled round folds its cache saving, and a round whose
  payload carried cache markers arms a warmer that repeats it with one
  output token near the entry's expiry while the expected saving clears
  five cents; the next real request cancels it and never waits on it; the
  counters reach `agent session ended`); `better`'s brief depth rule (a
  brief on a session that runs children reads half the learned first-pass
  budget per delegation level its subagent may still use, plus one, and
  its first pass says whether the brief must finish in one session or name
  its parts) and its telemetry facts (runs, ends, refine passes, verdicts
  and check rounds into `agent better prompt`, a scaled brief into `agent
  rlm delegation depth`); the preview's learned noise shapes
  (`src/preview_noise.janet`, `NoiseSet`: a line shape three runs of a
  family printed and that never sat beside a failure folds into one noise
  marker; each session previews with the set read at its start under a
  50 ms budget, the project's sessions share one estimator, saved in the
  Rust store's format). Tests: `test/test-engine-cache-warming.janet`,
  `test/test-preview-noise.janet`, additions to
  `test-engine-better` and `test-spill-preview`.
- Done (`port/r10-engine`): a session's streamed text is coalesced and
  paced on its stream as pa-core's `wire_events` does: the leading edge at
  once, the trailing edge after the interval, any other frame flushing the
  parked text first (`engine/wire` `make-coalescer`,
  `runtime/session_stream`), and the FlushPacer's interval between 16 and
  100 ms from the stream's backlog (`test-engine-wire`, the interval
  sequence matched against Rust's).
- Review (`port/r10-engine-review`): the MCP and traces login notices
  were published on the stream topic directly, past the coalescer, so a
  notice could overtake text parked ahead of it; both go through
  `runtime/session_stream` now
  (`a-login-notice-never-overtakes-the-text-parked-ahead-of-it`). Checked
  against the Rust and found faithful: the Responses transport plan and its
  counts, the websocket attempt's fallback rules, the FlushPacer tuning,
  the credential_process cache, the catalog's cache candidates.
- Done (`port/r11-engine`): the Rust wire's event shape. A session's
  stream carries pa-core's `session_event` payloads (`engine/wire`
  `make-builder` over `engine/agent_events`): agent_start, turn_start,
  message_start/_end (the reply's start with `assistantMessageEvent
  {type: "start"}`), message_update with the reply's snapshot, one stream
  event `{type, delta}` and the live `contextUsage` (also on the reply's
  message_end), tool_execution_start/_end with the cell's fields in
  `result.details` (`status`, `result`, `stdout`, `error`, `images`),
  turn_end, and agent_end carrying the run's stop and error. The
  coalescer parks updates by stream-event kind; a block's end goes out at
  once. The TUI, the ACP mode and every daemon test read the new frames,
  and the TUI goldens replay the recorded Rust events as they are (their
  frames now show the context gauge the recorded estimates carry).
- Done (`port/r11-engine`): the goal continuation's backoff. A user's
  prompt, steer or follow-up queued during the no-progress window cancels
  the continuation, in the turn and owed alike, and `continuations-used`
  counts only a continuation that was sent
  (`goals/continuation-due?`, `goals/mint`;
  `a-users-prompt-cancels-a-goal-continuations-backoff-window`,
  `continuations-are-counted-as-sent-and-carry-the-gap-once`).
- Review (`port/r11-engine-review`): a reply's message_update carried the
  last settled reading unchanged while it streamed; it now carries the
  live estimate (that reading plus the reply so far by chars/4, counted as
  each delta arrives, `estimated: true`), and the TUI marks only an
  estimated reading with `~`, as pa-tui's `ContextUsage::from_wire` does
  (goldens re-blessed: a run's settled reading shows unmarked). The ACP
  mode's session/update mapping from the session events is tested
  (`stdio-rpc-and-acp`). Remains: the settled reading itself is the
  Janet estimate over the conversation, not anchored on the provider's
  reported usage as pa-core's `session_context_usage` is. Not taken in
  `port/r12-mcp-providers`: anchoring moves every recorded reading, so it
  re-blesses the daemon and TUI goldens the engine and UI lanes own.
- Done (`port/r13-context-ui`): the settled reading is pa-core's
  `settled_context_usage` (`engine/boundary` `settled-context-usage`): the
  last valid reply's reported usage (input, cache reads and writes, its
  output) plus the conversation rows after it at chars/4 (an image 4,800
  characters), harness rows not counted; unknown tokens after a compaction
  no reply has measured; none without a window. It rides every
  conversation row's message_end as `contextUsage` (with `lastRequest`),
  and a streaming reply's estimate grows from it. The faux provider
  reports an estimated usage (the serialized request at chars/4, its reply
  at chars/4) as pa-ai's faux does, so a scripted turn has a reading;
  `:usage {}` in a script still reports none. The daemon and TUI goldens
  did not move (each re-blessed with BLESS=1 and diffed: no line changed):
  their frames mask the gauge's tenths (`3.#k/100k 3%`) and the reading's
  thousands and percent are the same. Compaction: the `stub` strategy
  (`compaction.strategy: "stub"`, `engine/compaction-stub`, pa-core
  `compaction_stub.rs`: no model call, a head counting the removed
  prompts, calls and replies and pointing at `history-read`, then the
  previous summary and the removed rows' lines, 12,000 characters); idle
  compaction (a background compaction's result adopted at the next prompt
  once the prompt cache's horizon passed, `cache-warming/expired?`); the
  summary runs on the auxiliary model (`engine/auxiliary-model`: the fast
  model when configured and in the context window) and bills it.
  Remains: none of the above.
- Review (`port/r13-context-ui-review`): an attach snapshot carries the
  open session's settled reading as `contextUsage` (pa-runtime attach's
  `state.contextUsage`), and the TUI's attach shows it in the tray, so a
  window that attaches has its reading before the next row ends. Remains:
  the streaming estimate grows from the settled reading only (pa-core's
  `streaming_context_usage` prefers a partial reply's reported usage); a
  user `!` command's row is counted by its text where pa-core's
  `bashExecution` row counts none; the auth counters have no
  static-descriptor (`api_key`) strategy, and the exchange, exchange-failure
  and rejected-retry counts stay 0 (the Janet resolver does no token
  exchange).
- Done (`port/r14-context-ui`): the streaming estimate grows from the
  prompt a partial reply reported (`:prompt-usage`, sent by the Anthropic
  provider at `message_start`: input, cache reads and writes), its split
  the `lastRequest`, and from the settled reading only when none was
  reported (pa-core `streaming_context_usage`); a user `!` command's
  `bashExecution` row counts nothing in the settled reading
  (`engine/boundary` `row-tokens`, pa-types `estimate_tokens`). The auth
  resolver exchanges tokens (`src/ai/token_exchange.janet`, pa-core
  `auth_descriptor` `TokenExchange`: a models.json `auth`
  `"token-exchange"` descriptor's templates, JSON pointers, method, body,
  headers and timeout, validated as pa-core's; one exchange in flight per
  provider and account, the answer cached to 60 s before its expiry and
  written back only while auth.json still holds what was read, a rotated
  refresh token kept); a rejected request drops the served token and the
  turn's auth retry exchanges again once (`auth/refresh-rejected`, from
  `engine/turn` `request-with-retries`); the counters count the static
  descriptor (`api_key`), the exchanges, their failures and the rejected
  retries (`test-token-exchange`, the 401 retry red-first). Review
  (`port/r14-context-ui-review`): only a model request exchanges and
  counts (`auth/request-key`, from `auth/target`); `auth/api-key`, which
  the model cycle's and catalog's provider probe reads, never does, as
  pa-core's `get_available` only asks whether auth is configured. Remains:
  that probe still lists a token-exchange provider only while its cached
  token is fresh, and an expired sign-in's refresh still runs in it. Remains: the
  descriptor's `sessionHeader` is not sent; a pinned named credential is
  not refreshed on a rejection; the exchange's single flight is per
  process (pa-core's is too, but it also holds a lock on auth.json across
  processes); an `oauth` descriptor's `header`/`prefix` are not attached.
- Review (`port/w3-compaction-review`): a side question's transient
  retry now runs (a local named `delay` was Janet's macro) and withdraws the
  failed attempt's text; a call no result answered (the loop guard's cut
  siblings, a copy taken while a cell runs) gets a failed synthetic result
  in every provider's request (`turn/transform-messages`). W4's Remains
  and the runtime list still name `refine`/`better` and
  `session.record_better_outcome`: they are done here.

### W4 — Tools to full parity (tools, fs_edit, fs_search, symbol_index, web_*, prefetch: 14k)
- `fs-symbol`, `output-read`, `context-edit`, `goal`, `refine`, `better`,
  `event-*`, `attach-image`, `rz-*` (rizin, behind a check that it is
  installed), web crawl/read parity (readability, PDF capture via a
  browser).
- W4b (D2): the built-in shell from `pa-shell`, in Janet: the parser,
  expansions with `pa-shell`'s bounds, pipelines on fibers, and the
  utilities in-process; programs a script names still run as processes.
- Verifier: `prompt_guards.rs`'s rule ported: every kernel function and the
  capability reference agree.

Status (branch `port/w4-tools4`):

- Done. `fs-symbol` and `fs-read` outlines (`src/symbol_index.janet`),
  `output-read`, `context-edit`, `goal`, `event-*` (`src/events.janet`),
  `attach-image`, `rz-*` over an installed rizin (`src/rizin.janet`),
  `web-read` as readable markdown and `web-crawl` breadth first
  (`src/web.janet`), and the prompt guard (`test/test-prompt-guards.janet`).
- Done, W4b. The built-in shell (`src/shell/`): the parser, expansions with
  `pa-shell`'s bounds (1,000,000 brace words, 32 MiB a word, 32 MiB of
  `$(...)` output), pipelines on fibers with ev-channel pipes, and the
  utilities in-process under `src/shell/util/` (`ls`, `cat`, `grep`, `sed`,
  `find`, `sort`, `jq`, ...). An option a utility lacks goes to the program of
  the same name, or fails naming it (rc 2). `jq` is Janet (`src/shell/jq/`:
  value model with jq 1.7 number printing, parser, builtins, a
  continuation-passing evaluator with a 50,000 call-depth bound and JSON
  depth 10,000). `bash` runs on it unless global settings say
  `"shell": "system"` or name a `shellPath` (`/bin/sh` then). `$$` and `$!`
  are job numbers; a group kill goes only through
  `processes/signal-group`. `api-help "shell"` ends with the shell reference
  from `shell.md`'s "What `bash` is", adapted to the Janet shell.
  `pa-shell`'s corpus (`test/fixtures/shell/corpus.txt`, 90 cases, jq's
  included) replays in `test/test-shell-corpus.janet`.
- Done (branch `port/w4-shell`), beyond what pa-shell had:
  - `sed`: GNU sed's commands, labels and branches (`:`, `b`, `t`, `T`), the
    `s` flags (`e`, `w file`, `m`, `M`, case conversion), `l`, `q`/`Q`
    with codes, `r R w W e F z v`, `0,/re/`, `addr,~N`, and GNU's error
    texts and exit codes (`-z` and `--debug` still go to the program).
  - `find`: `-exec`, `-execdir` (`;` and `+`), `-ok`, `-okdir` and
    `-delete`, their commands run on the shell that runs `find`.
  - `trap`: `ERR`, `RETURN` and `DEBUG` as bash runs them (`set -E`,
    `set -T`, `BASH_COMMAND`), `EXIT` in subshells, and signal handlers kept
    and listed (`trap -p`, `trap -l`) but never run, as no signal reaches a
    script.
  - jq: `--stream` (with `tostream`, `fromstream`, `truncate_stream`),
    `--seq`, `input_line_number`, `localtime`, `strflocaltime` and `%Z` from
    the shell's `TZ` (`src/shell/timezone.janet`: TZif files and POSIX TZ
    rules), `?//` destructuring alternatives, modules (`import`, `include`,
    `-L`, a directive's `search`, `~/.jq` as a directory or a file,
    `modulemeta`), and look-around, non-capturing and named groups and lazy
    repeats in its regular expressions (`src/shell/regex.janet`'s `:perl`).
  - Each recorded from bash 5.2, GNU sed 4.9, find 4.9 and jq 1.7 into
    `test/fixtures/shell/gnu.txt`, replayed by `test/test-shell-corpus.janet`.
  - `web-read :save` (`src/web_capture.janet`): a png of the viewport or a
    pdf through the local Chrome or Chromium pa-core would find, as a
    process group in the orphan journal (now driven over DevTools, below); the write is
    asked of the call policy as `web-read save` (privileged).
    `test/test-web-capture.janet`.
- Review (branch `port/w4-shell-review`), each fix with a case recorded
  from the GNU tools in `gnu.txt` or a test in `test-shell-interp.janet`:
  ERR ran twice for a failing group, `if`, loop or `case`; DEBUG ran once
  per `for` (bash: each round) and re-spaced `((...))`; a trap handler that
  did not parse raised out of the script (now reported as bash's "error
  trap: ..."); two `-exec ... {} +` actions shared one batch, and
  `-execdir +` now runs a directory's batch as find leaves it; sed's `b}`
  read the brace as the label, `addr,~N` closed on its first line, and
  `s/b*/X/g` matched empty right after a match; jq's `strftime` printed
  `UTC` for `%Z` whatever `TZ` said.
- Done (branch `port/r8-shell-web`). In the shell: `sed -z` (NUL-ended
  lines for every command that reads or writes one), sed's `\xHH`, `\oNNN`
  and `\dNNN` escapes in regexes, replacements, `y` and text; jq's inline
  regex options (`(?i)`, `(?x)`, `(?s)`, `(?m)`, scoped `(?i:...)`); jq's
  runtime error text `(at <file>:<line>)` (`<unknown>` before any input);
  `jq --seq` abandons what an RS cuts off with jq 1.7's warnings
  (`Truncated value`, `Unfinished abandoned text at EOF ...`); DEBUG before
  `[[...]]` (with bash's rendering of the test), `case` and each part of
  `for ((...))`; `$LINENO` in commands, functions, traps, `eval` and
  substitutions; `find` lists entries in the directory's order. Seven new
  cases recorded from bash 5.2, GNU sed 4.9, find 4.9 and jq 1.7 in
  `test/fixtures/shell/gnu.txt`.
- Done (branch `port/r8-shell-web`). On the web: a websocket client
  (`src/std/websocket.janet`, RFC 6455 client side over `std/http`'s
  connections and the TLS shim, with SHA-1 in `src/std/sha1.janet`), and the
  browser's DevTools protocol over it (`src/web_browser.janet`: the browser
  started in its own group, journaled, killed with its group when the work
  ends, a stopped cell or a deadline included). `web-read :save` takes
  `:full-page`, `:marks` (the legend as `:marks`; the overlay is drawn by
  the page itself before the screenshot rather than on the decoded PNG),
  `:landscape`, `:background`, `:init-script` and `:cookies`, carries the
  user's `web.crawl` identity (`src/web_identity.janet`, served as the host
  call `web.crawl`) and the session's cookie jar, and returns the page's
  title. `web-automate` (`src/web_automate.janet`) runs the model the
  user's `web.crawl.ai` names over the chat-completions protocol, the key
  scrubbed from every reply and error, refused with pa-core's words when the
  setting is off or no browser is installed. `web-crawl` sends the identity
  too. The `agent web crawls` counters for crawls, captures and automations
  are emitted (`src/kernel/facts.janet`). Tests: `test/test-websocket.janet`
  (a loopback server), `test/test-web-capture.janet` (a fake DevTools
  endpoint, `test/fake_browser.janet`), `test/test-web-chromium.janet` (a
  real headless Chromium when `/opt/pw-browsers/chromium` exists).
- Done (branch `port/r9-shell-web`). jq's JSON parse errors are worded as
  jq 1.7 words them, and `--seq` resyncs after one as it does; `$LINENO`
  counts from the body's own lines inside a multi-line `eval` and
  substitution; `sed -z` with `M` matches `^`/`$` at a NUL-ended line's ends
  only. A pure-Janet PNG encoder (`src/std/deflate.janet`: LZ77 and fixed
  Huffman in a zlib stream; `src/std/png.janet` `encode`, a filter per row
  by the minimum-sum rule) beside the decoder the TUI reads PNGs with, so
  `web-read :save :marks` draws pa-core's `marks.rs` overlay (outlines,
  3x5-digit labels placed off other boxes) on the decoded screenshot.
  `web-automate` runs spider_agent's engine (`src/web_automate.janet`
  `rounds`): its system and extraction prompts, the run context and cleaned
  HTML as the user message, the screenshot as an image for a vision model
  (`src/web_vision_models.janet`, llm_models_spider's list), its step set,
  three tries with backoff, the failed steps told to the next round, the
  stagnation and stuck-loop guards. `web-crawl` (`src/web_crawl.janet`)
  has the rendered (`:render`/`:mode :render`) and smart modes over the
  DevTools client, `:automate` on each rendered page, `:format` and
  `:extract` (CSS selectors, `src/web_select.janet`), robots.txt (the
  user's `respectRobotsTxt`), WARC 1.1 output asked of the call policy, its
  counters, and a stopped cell's cancel ends the crawl instead of being a
  page's error.
- Done (branch `port/r10-shell-web`). The shell reference checked against
  the shell: `test/test-shell-reference.janet` runs every utility and
  feature `api-help "shell"`'s "What `bash` is" names (the utility list
  must equal the built-in table; each utility with no program; bash's
  language; an option a utility lacks handed over or refused; programs by
  name and path; `$$`/`$!` with `wait` and `kill`; the traps; `umask`,
  `ulimit`, `suspend` refused and `exec`; byte order, `find`'s order,
  sed's branches, `-z` and `-i`, back-references; the expansion bounds;
  jq's options and features), whole-output equality with the counts of
  where each command ran. The Janet copy of the reference was wrong where
  the shell had moved on and is corrected: `sed -z`, back-references and
  jq's inline regex flags work, `find` lists in the directory's order,
  jq's parse depth is 256 (jq 1.7's), and `$PRIME_AGENT_SHELL` is
  `builtin` (now set, as pa-core's bash_engine does). Each command on the
  built-in shell reports `shell.fact` (utilities run in process, programs
  spawned, handed over, unavailable), folded into `agent builtin shell`
  (pa-core's shell_runs.rs and note_shell_run; `test-commands.janet`).
  `web-crawl`: `:include`/`:exclude` URL regexes on followed links,
  `:budget` per path prefix (`"*"` all), `:external-domains`, `:sitemap`
  (read once the links are done, an index's sitemaps followed), the
  result's 400,000-char budget past which a page is paged out under an
  `out:` handle, the user's `web.crawl.proxies` taken in turn for plain
  requests (HTTP proxies with their credentials, and SOCKS5 in
  `src/std/http.janet`), smart mode on one browser started by the first
  page that needs it, `:wait-delay`/`:wait-selector`/`:wait-idle` before a
  rendered page is read, `:retry` (0-3) for a page that timed out,
  failed or answered 5xx, `:actions` (spider's steps through
  `web_automate/run-step`), `:format` `commonmark` and `xml`
  (`web_read/to-xml`, pa-core's `to_xml`), and XPath in `:extract`
  (`src/web_xpath.janet`, XPath 1.0's paths, axes, predicates, operators
  and core functions). Tests: `test/test-web-crawl.janet` (loopback site,
  HTTP proxy and SOCKS5 relay), `test/test-web-capture.janet`.
- Recorded, Rust behaves the same. `$LINENO` inside a command
  substitution whose body bash re-prints counts from the original text;
  pa-shell's brush runs a substitution's text as a source of its own
  (`run_substitution_command`, source info "main" with no start line), so
  it reproduces bash's re-printing no better. `web-automate` speaks only
  the OpenAI chat-completions shape and sets no tool calling, second text
  model, memory or skills: so does pa-core's (`web_crawl/automate.rs`,
  "an OpenAI-compatible chat-completions URL").
- Done (branch `port/r11-shell-web`). `web-crawl` takes every option
  pa-core's does: `:normalize`, `:full-resources` (without it a link that
  names a resource by its extension is skipped, as spider skips it),
  `:throttle :fixed|:auto`, and with `:render`/`:smart` only `:viewport`,
  `:javascript false`, `:scripts`, `:block` (kinds and URL patterns, Fetch
  interception), `:init-script`, `:locale`, `:timezone` and `:wait-dom`, each
  checked with pa-core's words before anything is fetched. `:format` and
  `:transform` are pa-core's shaping (`src/web_shape.janet`: markdown,
  commonmark, text as spider's `extract_text`, html2text
  (`src/web_html2text.janet`, the plain decorator's layout), html, xml;
  readability, main-content, filter-images, filter-svg, clean-html, root,
  exclude; the 2000-deep nesting bound). An `:actions` Screenshot step
  saves its png under the session's directory. A rendered page is read once
  Chrome reports its network idle after the load (at most 15 s), as spider
  waits. A rendered crawl takes every proxy in turn, page by page, each in
  a browser context of its own with its credentials answered on
  `Fetch.authRequired`. The browser starts as chromey starts it for spider
  (`--disable-blink-features=AutomationControlled`), the rotating user
  agent picks from ua_generator's lists (plain requests per request, the
  browser per load), and the user's `stealth` and `fingerprint` run
  spider_fingerprint's scripts with its GPU profiles and hardware
  concurrency (`src/web_stealth.janet`). `web-read` takes `:format` and
  `:transform` (a code view fenced, its section a line range; a page that
  is not HTML noted) and `:select` (`web.extract`: HTML given as text or a
  one-page crawl with `:render`, `:mode`, `:timeout`, `:cookies`; its
  telemetry counts). Extraction keeps pa-core's bounds (100 names, 20
  selectors each, values cut at 10000 with "…", 400000 in all, the nesting
  bound) and spider_utils' `[src]("alt")` for an image. `grep -r` walks
  each directory in name order, as pa-shell's grep sorts it (the corpus's
  `grep recursive` case). Tests: `test/test-web-shape.janet`,
  `test/test-web-crawl.janet`, `test/test-web-capture.janet` (proxy
  rotation in the fake browser), `test/test-web-chromium.janet` (blocking,
  init script, locale and time zone, scripts, viewport, the DOM wait, a
  saved screenshot, JavaScript off, stealth in a real Chromium).
- Done (branch `port/r12-shell-web`). `:format "xml"` is spider's
  html2xml of html5ever's document (`web_shape/to-xml`: the DOCTYPE, one
  `html` in the XHTML namespace with its head and body placed as HTML's
  tree construction places them, `<x />`, CDATA scripts, comments, SVG and
  MathML names by namespace URI). Readability is llm_readability's
  (`src/web_readability.janet`: the unlikely-candidate sweep, the
  paragraph scores carried to parents and grandparents, link density, the
  cleaning of forms, tables, lists and divs) on spider's reader page.
  html2text draws tables as spider's html2text: columns sized by its
  estimate within the line (the HTML's length), cells wrapped, rows ruled
  with `┬ ┴ ┼` joins, a too-narrow table listed cell under cell. Stealth
  sends the user agent's client hints (`Network`/`Emulation.
  setUserAgentOverride` with spider_fingerprint's brands, full versions
  from its version table, platform and architecture, and
  `navigator.userAgentData`'s high-entropy values) and spoofs the WebGPU
  adapter (spider_fingerprint's GPU profiles and limits) and the screen.
  `:block "ads"` is spider_network_blocker's ADBLOCK_PATTERNS as chromey's
  adblock engine reads them (anywhere in the lowercased URL of a script,
  image, media, stylesheet, fetch or XHR request). `:throttle :auto` is
  spider's auto_throttle: a per-host latency average (alpha 0.15) keyed on
  the start host, half of it between pages, from 250 ms to 10 s, never
  under the polite delay. A rendered crawl through a `socks5://user:pass@`
  proxy goes through a loopback relay (`src/std/socks_relay.janet`) that
  answers the proxy's challenge, as Chrome has no SOCKS authentication.
  Extraction bounds count characters. XPath reads every XPath 1.0 axis
  (following, preceding, namespace) and core function (`id`, `lang`,
  `namespace-uri`), `comment()` and `processing-instruction()`, over the
  page as pa-core's `to_xml` writes it (a default `xmlns` names no
  attribute and keeps unprefixed tests off its elements, as sxd-xpath).
  The stopped-automation race in `test-web-chromium` is fixed:
  `processes/kill-group` waits until no live member of the group is left
  (a zombie is not live), so a stop returns with the browser gone.
- Done (branch `port/r13-html`). The page parser spider's transformations
  read pages with is html5ever 0.39's tokenizer and tree construction
  (`src/web_html5.janet`: insertion modes, scopes, the adoption agency,
  reconstructed formatting, foster parenting, foreign content, quirks mode,
  comments beside the document, the full named character reference table
  in `src/web_entities.janet`), so readability's candidate paths count the
  DOCTYPE and comments as html5ever's do. `:format "commonmark"` is
  fast_html2md 0.0.66's (`src/web_html2md.janet`): lol_html 2.9's lexer
  with its tree builder simulator and the ambiguity guard (a text tag in a
  select or frameset gives ""), its element and text handlers, end-tag
  mutations and removed content, then the sifter. html2text counts
  terminal cells (unicode-width 0.2's tables) and merges a nested table's
  rules into the containing border. Readability joins its targets as the
  url crate 2.5 joins them (`src/web_url.janet`: percent-encode sets,
  IPv4 and IPv6 hosts, punycode). Each is checked against outputs recorded
  from the Rust build, committed as fixtures: `test/test-web-html5.janet`,
  `test-web-html2md.janet`, `test-web-html2text.janet`,
  `test-web-readability.janet`, `test-web-url.janet` and the xml cases of
  `test-web-shape.janet`.
- Done (branch `port/r14-html`). The transforms run in spider's order
  (`transform_content_input`, `src/web_shape.janet`): the root and exclude
  selectors on scraper's fragment parse (`web_html5/parse :fragment`: a
  body context, no comments, html5ever 0.26's select modes, the first
  match in creation order, its serialization with the template's contents
  and noscript escaped), then the image, SVG and main-content filters and
  clean-html on lol_html's rewriter (`src/web_rewriter.janet`, taken out
  of `web_html2md`: typed sibling counters for `:first-of-type`, parent
  names, raw attribute values), readability between them; `:format
  "text"` is spider's `extract_text` on that rewriter (text chunks as
  written, entities not decoded, the sifter). Readability trims Unicode
  whitespace as Rust's `trim` does (a regression: a NBSP stayed). Hosts
  go through idna 1.1's UTS #46 ToASCII as the url crate calls it
  (`src/web_idna.janet`: the mapping, NFC, punycode labels decoded and
  validated, ContextJ, the bidi rule, the URL deny list) on ICU4X 2.4's
  data dumped from the Rust crates (`src/unicode_idna.janet`). The html2md
  embeds' `\w` and `\d` are regex-syntax's Unicode classes
  (`src/unicode_regex.janet`). The single-use helpers the review listed
  are inlined. Checked against the Rust build (spider_transformations
  2.39.13, fast_html2md 0.0.66, url 2.5.9 with idna 1.1.0): 484 transform
  cases (`test/fixtures/web_shape/transforms.txt`), 2,095 hosts appended
  to the url joins, ten embed and link cases appended to the html2md
  fixture; 1,420 further random transform pages give the same output but
  for attribute order. `web_read/parse-html` stays only where nothing of
  spider's is ported: web-read's own markdown, extraction and the nesting
  bound.
- Remains. scraper keeps an element's attributes in a hash map, so a page
  whose selectors cut it is written by Rust with its attributes in an
  order that changes from run to run; the port keeps them as written (the
  fixture holds only cases whose Rust output is stable). A Windows
  drive letter in a file URL's path is not treated apart. Fixed in review (`port/r13-html-review`, checked against
  html5ever 0.39, fast_html2md 0.0.66 and the url crate 2.5.9 built from
  the registry: the three fixtures reproduce, and 1,200 new random pages
  each give the same trees and CommonMark): a join kept an IPv6 address
  as written (the crate compresses it and writes an embedded IPv4 in hex)
  and read a file URL's authority as an http one's (a user and port, a
  `localhost` host, leading empty path segments, `file:/x` read with `x`
  as its host).
  Fixed in review (`port/r12-shell-web-review`, each checked against
  spider's own html2xml, html2text and llm_readability built from the
  vendored crates): `:format "xml"` wrote the DOCTYPE first wherever it
  stood and kept one after the document had begun, gave a table's rows no
  `tbody`, and began the body with text's leading whitespace; the page
  parser nested a row left open in the row before it (html2text lost that
  row) and kept a block inside an open paragraph; the reader page's
  `base` was the URL as given, not as the url crate writes it (an origin
  ends in `/`). Divergent from html5ever's tree until `port/r13-html`, all
  in the page parser: a comment after `</html>` stays in the body (html5ever puts it
  beside the document), an end tag or new element closes only what is at
  the top of the open elements (no scopes, no reconstructed formatting),
  readability's page is read without its comments (they shift candidate
  paths), and the character references decoded are a short named list
  (`&eacute;` stays as written).
  Fixed in review (`port/r11-shell-web-review`): an `:actions`
  Screenshot step wrote its file without asking the call policy (`:warc`
  asks; a read-only web worker could write anywhere); the quiet wait after
  a rendered load took the page's or crawl's own deadline for its own and
  went on past it; the browser's request and proxy-challenge listeners
  swallowed their failures (now logged); `:format "text"` left the page's
  character references undecoded; an extracted value cut at its bound
  could end inside a UTF-8 character. (The 250 ms pause between pages and
  `:throttle :auto`'s pacing are tested since `port/r12-shell-web`.)
  Fixed in review (`port/r10-shell-web-review`): an extraction kept an
  empty value and an untrimmed XPath one, and gave a list's values in its
  order (pa-core trims, drops empties and puts a name's CSS matches before
  its XPath values); a selector shaped like XPath was read as XPath first
  and `1 div 0` as CSS (spider tries CSS first, and a tag never starts
  with a digit); XPath refused `*`, `div`, `mod`, `substring`,
  `translate`, `boolean`, `floor`, `ceiling` and `round`; the SOCKS5
  proxy's user and password had no test. Fixed in review (`port/r9-shell-web-review`): a
  plain or smart crawl took a page the site answered with an error, or one
  neither HTML nor text, for an HTML page and ended with an error; they are
  in `:failed` and `:notes` now. The marks overlay (decode, draw, encode:
  seconds on a long page) held the kernel's thread, past the stuck-cell
  grace on a long page; it runs on a thread of its own now, so a cancel
  ends the capture at once. A `$(...)` in a here-document, a `${...:-...}`
  default or `$((...))` raised (the body parser needed line state the
  word parser's state lacked); jq read each input file as a stream of its
  own, where jq reads them as one (a value or a raw line runs on into the
  next file, the parser's line and column go on); a CSS selector's space
  before a comma or at its end read as a descendant combinator (`h1 , p`
  gave h1's children); a rendered crawl loaded a start page robots.txt
  disallows. Each has a regression test. Fixed in review
  (`port/r8-shell-web-review`): `web-crawl` sent the user's headers,
  cookies and Basic credentials to every host it reached (a link with
  `:same-host false`, a redirect off the site); they now go to the crawled
  site's host only, as pa-core's `RequestIdentity`. The fibers reading the
  browser reported to the caller's supervisor, so a cell's `par-map` took
  their ends for its items'; they have their own now. Tests that a stopped
  or timed-out automation leaves no browser group running. (`umask`, `ulimit` and `suspend` are
  refused with pa-shell's words, as they would change the shared process.)

### W5 — Session storage and lifecycle (session 15k, agent_state 1k, pa-log 2k)
- Leases, the display transcript, the saved-session catalog and its cache,
  usage scan, navigation and fork rules, revival, JSONL import and export.
- The one-time importer (D3): `agent.db` through the `sqlite3` program when
  present, JSONL session files otherwise, into the WAL store.
- Verifier: a real `agent.db` from a Rust install opened, listed, resumed
  and written by the Janet daemon; export round-trip byte for byte.

Status (branch `port/w5-storage`):

- Done. Transcripts are stored as the Rust v3 JSONL lines, byte for byte,
  in the WAL store's `jsonl/<id>` stream (`src/transcript.janet`: rows, the
  `parentId` tree, the leaf, the branch context with its last compaction
  folded, Janet messages to and from rows; `src/session.janet` saves each
  message as a row under the leaf, compactions as `compaction` rows with
  `firstKeptEntryId`, and records the transcript's locator). Leases
  (`src/lease.janet`): the Rust layout and owner.json, so a Janet and a
  Rust daemon exclude each other; atomic rename, start-identity check,
  stale reclaim (`src/std/sha256.janet` for the key). Navigation and fork
  rules (`src/navigation.janet`; `session/navigate`,
  `session/fork-transcript`, used by `runtime/fork`). The display
  transcript's rows, page cuts and image elision
  (`src/display_transcript.janet`). The usage scan with child attribution,
  billed rows and the billing split (`src/usage_scan.janet`). The catalog
  with its per-store warm fold and snapshot cursors (`src/catalog.janet`).
  The one-time import and `export-jsonl` (`src/session_files.janet`):
  agent.db through `sqlite3 -readonly -json` when it is on the launch PATH,
  then the JSONL files under `sessions/`, each marked by locator; the daemon
  runs it on its own fiber at boot. Verifier: `test/test-session-files.janet`
  (a Rust transcript fixture and a database served through a stand-in
  sqlite3 program: imported once, listed, resumed, written, exported back
  byte for byte), with `test-transcript.janet` for the rules.
Status (branch `port/w5-state`):

- Done. The agent dir (`src/agent_dir.janet`): the `--agent-dir` flag,
  else `PRIME_AGENT_CODING_AGENT_DIR` (`~`/`~/` expanded as the Rust build
  does), else `PRIME_AGENT_DIR`, else `~/.prime/agent`, so a Janet release
  over a Rust one opens the same sessions, settings, auth and `agent.db`;
  the earlier Janet build's `~/.prime-agent` is moved in once (each entry
  renamed only where the new dir has none, the rest left in place and
  named in `<old>/moved.json`; an old dir whose daemon runs is used as it
  is). `agent.db` is read through `src/agent_db.janet`: one statement per
  `sqlite3 -batch -init /dev/null -readonly -json` run, its output parsed
  as sqlite3 writes it (nothing for no rows, else `[{` ... `,\n{` ... `}]\n`),
  tables found first, so a database at migration 1 (`sessions`/`entries`,
  lines joined with the final-newline flag) is imported as well as one at
  2. The agent state besides transcripts (`src/agent_state.janet`): every
  migration-3 partition (`cron:` into the scheduled-jobs store, a newer
  copy replacing a stale one; the agent dir's `harness:` memory and prompt
  entries; `reuse:`; `crashes:`) and the files no partition replaced
  (the global harness store, both crash logs, `session-artifacts/*/scheduled-jobs.json`),
  each marked once; event-bus, context-window and MCP-catalog partitions,
  Scheme skills and a session's own harness store are reported as kept.
  The daemon runs it after the transcripts at boot, off its serving path;
  `export-jsonl --all` writes the state back as `scheduled-jobs.json`,
  `reuse/ledger.json`, `harness/harness_state.json` (the Rust
  `HarnessState`) and `runtime-daemon/session-crashes.jsonl`. The catalog's
  info sidecar: a session's fold kept under `catalog/info/<id>` (version,
  line count, last line's CRC-32), written by a cold fold and when a
  session stops, so a cold process folds only the appended rows. The lease
  guard lock (`<lease>.guard`, fast and through-stale waits, a stale guard
  reclaimed only from a dead owner) around take, release and reclaim.
  Revival (`src/revival.janet`): a turn saves its rows at each step; a
  task the dead daemon was running is judged by the rows saved since its
  pickup (`pickedUpMs`): answered is settled done, interrupted continues
  behind the `[turn-interrupted]` notice with its calls left without a
  result answered as of unknown outcome (naming the effects their code can
  have had and the programs the orphan reap stopped), unstarted runs again;
  each death is a `daemon_restart` crash record. Tests:
  `test-agent-dir.janet`, `test-agent-state.janet`, `test-revival.janet`,
  the guard tests in `test-store.janet`, the entries and sidecar tests in
  `test-session-files.janet`; the sqlite3 stand-in (`test/sqlite3_standin.janet`)
  answers only the exact queries it knows, in sqlite3's own `-json` form.
- Review (branch `port/w5-state-review`). Fixed: a directory both agent
  dirs hold (`skills/`, `prompts/`) is merged entry by entry in the move,
  where it used to stay behind whole; a second daemon death under a turn
  now settles its task as failed with the death's reason (the lanes used to
  fail it themselves, an answered one too, with no crash record) and still
  rebuilds the session so its lost calls are answered; the
  `[turn-interrupted]` notice no longer says read-only calls were run
  again. One-off run (not coverage): a database built by the Rust
  migrations 1-4 (`crates/pa-log/src/schema.rs`, WAL) with a transcript,
  a migration-1 session, a crash partition and a reuse partition, read by
  `agent_db/transcripts`, `agent_db/partitions` and `agent_state/import-all`
  through the real `sqlite3` 3.45: every transcript byte for byte, every
  partition imported; a migration-1-only database likewise.
- Done (`port/core-rest`): the boot import reads `agent.db`'s locators
  first and fetches lines only for unmarked transcripts (in batches under
  the argument limit), and skips marked JSONL files unread; its report
  (counts, bytes, each failure) goes to the daemon log
  (`src/runtime/daemon_log.janet`, `logs/daemon.log`); the context fold
  keeps only the newest harness digest, and a compaction's digest snapshot
  rides its summary until a later digest; an interrupted `eval` call whose
  cell only calls `fs-read`/`fs-grep`/`fs-find` with literal arguments is
  run again where an untrusted turn's read would be admitted, under the
  session's reach (pa-runtime's host; `revival/read-only-rerun`,
  `[rerun]`, outcome `rerun`); the attach's image elision sizes JPEG, GIF
  and WebP as PNG. The deliberate stop's continuation prompt queued at the
  front was already W9's (`runtime/shutdown`).
- Done (branch `port/r8-runtime`): agent.db's `reuse:` partition replaces
  a ledger a session's open imported from the file first
  (`reuse/import-ledger :over-file`); the Rust event bus partition
  (`event_sources`, `subscriptions`) joins the Janet event registry, its
  sources started in the running daemon (`events/import-rust-bus`, kept
  with a reason: a glob watch, a relative watch of an unknown owner, a
  worker's subscription, one whose source is missing); a lease owned by a
  session a Rust daemon hosts (pid at `0x40000000` and above) is held while
  its host lives (`lease/owner-alive?`); `sessions.list {shape: "saved"}`
  pages and streams the catalog on `runtime/session_list/<stream>`
  (`runtime/saved_list`); `session.navigate_tree`, `session.fork_entry`,
  `session.fork {entryId}` and `transcript.page` were already on the wire.
- Done (branch `port/r9-runtime`): the saved list merges the sub-agents
  only the spawn ledger keeps (`subagents/passive-rows`: descendants of the
  page's rows and of open roots, each a catalog row with
  `parentSessionPath` and `rlmDepth`), each row carries
  `deletedDescendantUsage` (a deleted child's spend with its own deleted
  descendants', kept as `rlm-deleted/<id>`) and `persistentShells` (the
  session's running persistent shells).
- Done (branch `port/r10-runtime`): a session's own harness store. The
  harness functions write and read this session's entries
  (`harness-local/<id>/`) unless `:global true` selects the cross-session
  ones; a session kept nowhere has none ("pass :global true"); its own
  entries reach only its prompt, digest and kernel and are not counted by
  the reuse ledger. The importer brings a Rust session's
  `session-artifacts/<id>/harness/harness_state.json` in as that session's,
  and `export-jsonl` writes it back there (`test-store`,
  `test-agent-state`).
- Not ported, by design: Scheme skills (a Rust harness entry or skill
  source in Scheme runs on Chez; a Janet skill is Janet source, and the
  importer reports a Scheme one as kept, "not Janet").
- Done (review of `port/r10-runtime`): a sub-agent, whose transcript the
  runtime keeps, has a store of its own too (`test-subagents`), and a
  session kept nowhere reads an empty store of its own, only its writes
  refused, as `harness.rs` `read` and `writable` do (`test-store`).
- Done (branch `port/r11-runtime`): a session's own harness store is
  exported to and imported from `harness/harness_state.json` in its
  artifact dir, `agent_state/session-artifact-dir` (pa-core's
  `get_session_artifact_dir`: `session-artifacts/<id>` beside its
  transcript's directory), so a sub-agent's is under its parent's tree,
  `session-artifacts/<parent>/session-artifacts/<child>/harness/`
  (`test-agent-state`).
- Done (branch `port/r11-harness`): a `refine` pass edits the session's
  own entries unless `:global true` (W8 below); a store's subagent entries
  and its refinement events come in and go out too (an imported event is
  kept as it came, a Janet pass's record is written as one)
  (`test-agent-state`).
- Done (branch `port/r12-runtime`): an imported harness entry keeps its
  title, path, source, times and version (`agent_state/janet-entry`); a
  child store with no spawn ledger row is exported under its parent's
  tree, read from its transcript's location (the export test imports the
  child's transcript rather than a hand-made record).
- Done (branch `port/r13-runtime`): the catalog's walk and
  `sessions.summaries` (the sessions picker) list the most recently
  written transcript first, its file name breaking ties, as pa-core's
  `catalog/scan.rs` walk does: a stream append carries its write time
  (`log/append`'s `at`, a `time` record through compaction), an imported
  transcript the database's `modified_ns` or its file's mtime
  (`session/newest-first`). Two sessions made in the same second no longer
  order by their random ids
  (`sessions-written-at-the-same-time-are-ordered-by-their-file-names`,
  test-transcript).
- Done (branch `port/r14-runtime`):
  - A transcript in an older format is migrated as it comes in
    (`transcript/current-lines`, from the boot import, `import-sessions`'
    import and `session.import_jsonl`), as a Rust build's load migrates
    and rewrites its file (pa-core session `migrate_to_current_version`):
    version 2's header says 3; version 1 (the TypeScript build's, entries
    without ids) gives each row an id chained to the row before and turns
    a compaction's `firstKeptEntryIndex` into its `firstKeptEntryId`.
    Such a file a Rust install kept unopened used to load as an empty
    conversation (`a-version-1-transcript-is-migrated-as-it-comes-in`,
    test-session-files). Its edge cases as `migrate_v1_to_v2` does them
    (branch `port/r15-runtime`): only `details.firstKeptEntryIndex` is
    read, an index of 0 names the header (the session's id), and a row
    pa-types does not model (an unknown type, or one missing a required
    field) takes an id that the next row chains to but is kept without
    one (`a-version-1-migration-reads-only-details-and-skips-rows-rust-does-not-model`).
  - The fixtures per Rust release: none differs, recorded. From GitHub's
    history (the checkout is shallow): the releases run from
    `v0.10.3-drvova.1` (2026-11-18) to `.208` (2026-12-08); pa-log's schema
    (`crates/pa-log/src/schema.rs`) last changed on 2026-11-25 (migration
    4), and a release that ships pa-log ships migration 4 (W13's note);
    the transcript format is version 3 in every release
    (`CURRENT_SESSION_VERSION`), and the changes to
    `crates/pa-types/src/session.rs` since the first release only add
    optional fields (the header's `credential` pin and `profile`, a
    model change's `provider`/`modelId`, a compaction's `native`), each
    read by the Janet build or ignored; the older formats a release can
    still hold are the TypeScript build's version 1 and 2 files, migrated
    above.

### W6 — MCP parity (mcp 11k)
- OAuth login for MCP servers, the kept tool catalog, server
  instructions, resources and prompts, `mcp-reload login: #t`, per-client
  servers over ACP.
- Verifier: the Rust MCP tests' fixtures; a fixture OAuth server.

Status (branch `port/w6-mcp`):

- Done. The session's MCP client (`src/mcp_client.janet`) opens each
  server on first use (one lock per server; reopened when its resolved
  settings change) over stdio (its own process group, HOME/PATH/temp from
  the session scope, settings `env` as `{"env": "NAME"}` references, a
  startup failure with its redacted stderr tail) or streamable HTTP (JSON
  or event-stream replies, the session id and negotiated protocol header,
  a DELETE on close, 401/403 as missing credentials). Startup and call
  timeouts (`startupTimeoutMs`, `callTimeoutMs`; a timed-out call sends
  `notifications/cancelled`), at most 25 listing pages, server `ping`
  answered, `enabledTools`/`disabledTools`. HTTP bearers: a stored
  `mcp:<server>` credential bound to its endpoint and refreshed within
  30 s of expiry, `bearerTokenEnvVar`, `credentialSource: "static-token"`.
  OAuth login (`src/mcp_oauth.janet`): protected-resource and
  authorization-server discovery, dynamic registration, PKCE on callback
  ports 53700-53709, the Rust credential shape, and a refresh that checks
  every binding; `(mcp-reload "s" :login true)` answers
  logged_in/unavailable/failed. The kept catalog
  (`<agent dir>/mcp-tool-catalog.json`, tools and instructions under a
  fingerprint of the settings): a later session's kernel defines the
  `server/tool` functions from its start and the prompt tail names them
  and each server's instructions. `mcp-list :kind` tools (with `:tool`,
  `:search`), resources (read, subscribe, unsubscribe), templates,
  prompts (render) and connections; `[mcp]` lines for mounts, changed
  tool lists and subscribed resource changes; a dropped server's
  functions raise after `mcp-reload`. Arguments a tool's closed schema
  does not list, and options its function does not take, are refused
  before anything is sent. Per-client servers: `session.set_mcp_servers`
  on the runtime's RPC, fenced by owner id, kept for the session's
  rebuilds. The namespace changes are one log per session that each
  kernel replays from where it stopped, so a server a child's call mounts
  is defined in its parent's kernel too (and a child's kernel, started
  without the catalog, replays it at its first MCP call). The OAuth
  refresh's binding checks are tested against the fixture OAuth server.
  `def-tool` takes `&opt` positionals. Verifier:
  `test/test-mcp.janet` with the stdio fixture ported to
  `test/mcp-fixture-server.janet`, an HTTP fixture and a fixture OAuth
  server reached through the `:mcp-open` seam.
- Done (branch `port/w67-mcp-skills`):
  - Result transforms (`src/mcp_transforms.janet`): a server's
    `resultTransforms` (`"parse-json"`, `"html-to-markdown"`,
    `{"pick": "/json/pointer"}`, `{"maxChars": N}`) are checked as it opens
    and applied to each result in order; `(mcp-call s t args :raw true)`
    skips them.
  - `[mcp]` notices between cells: a kernel's model cell first applies the
    namespace changes it has not seen and prints their lines (a
    `before-cell` hook of the tool modules), so a server the background
    listing mounted is told with no MCP call. A changed tool list is
    relisted in the background. The per-server lock is a channel, so it
    parks fibers (`ev/lock` is a thread mutex and did not).
  - The configured servers open and list in the background when a session
    opens (`mcp/settle`, 10 s), nothing waiting on it.
  - A child's kernel defines the kept and mounted namespaces from its
    start; a client's servers (`session.set_mcp_servers`) rebuild the
    session's prompt at once.
  - `mcpPromptDocs` (`"off"`, `"catalog"`, `"full"`): what the prompt tail
    says of each server's functions.
  - The manual-paste login: a login's authorization URL is a `notify` on
    the session's stream with how to finish from another machine; the
    pasted redirect (or code) finishes it (`session.mcp_login_paste`).
    The daemon's `session.mcp_connections` (the `/mcp` page's rows, with
    login kind, credential and a waiting login), `session.mcp_login` and
    `session.mcp_logout` (`src/runtime/mcp_commands.janet`), and the TUI's
    `/mcp` page and `/mcp login|paste|logout` (`src/tui/mcp_view.janet`).
  - A session's children share its stdio servers: their MCP calls go
    through the parent's client.
- Done (`port/r8-extensions`):
  - The service catalog kind, `mcp-list :kind "catalog"` (`:search`,
    `:limit`, `:cursor`, `:connection-status`; `src/mcp_catalog.janet`):
    the built-in services, the user's `mcp-services.json`, and the remote
    `catalog.v2.json` snapshot the runtime refreshes hourly off every
    session's path (offline: none; an ETag reuses the kept copy; a file
    that does not validate whole is never kept), as not-connected cards
    with their setup hints beside the configured servers.
  - One stdio server pool per runtime (`:mcp-pool`, the runtime's, never
    module state: a kernel thread copies the module cache): two sessions
    whose servers resolve to the same command, environment and directory
    share one process, closed when the last lets it go; a server's resource
    updates reach only the sessions subscribed to them; an ACP client's
    servers and `"shared": false` are never shared.
  - The background listing lists every server at once, each bounded by its
    own startup timeout.
  - The `[mcp]` lines are kept per manager with a counter per kernel
    (`:lines-seen`), so every kernel (a child's included) prints each line
    once; past 256 kept lines a kernel is told how many it missed.
- Done (`port/r9-extensions`): the bundled catalog snapshot. A resolution
  with no kept snapshot serves `mcp-services.bundled.json` from the package
  directory (`PI_PACKAGE_DIR`, else the release root), and
  `scripts/package-janet.sh` ships it when the build generated it
  (`bundle_catalog.py generate --out <bin-dir>`). The catalog's adoption
  telemetry: the Rust catalog emits no catalog event (pa-telemetry lists
  none), so there is nothing to port.
- Done (`port/r12-mcp-providers`, `src/mcp_connections.janet`): the
  connection records (`<agent dir>/mcp-connections.json`, read and written
  as pa-core's connection_store does: serde's pretty form byte for byte, a
  file that does not parse whole is empty, an incomplete record dropped,
  locked read-modify-write, owner-only replace) and the endpoint pins: the
  catalog's services are dispatchable connections (each service with an
  endpoint under its id, each other account its records name, `acme-2`,
  with its own `mcp:<id>` credential), opened at the endpoint a connected,
  verified record pins even after the catalog's URL moved; a record whose
  service left the catalog keeps a definition pinned from it (never
  one-click connectable; its card says the source is unavailable only
  while a validated snapshot proves it) and survives the 500-entry cap. A
  user's settings entry for a legacy built-in's id disables or blocks it
  (`reserved_mcp_ownership`), never replaces it. A connected catalog
  service (a usable grant or pasted token bound to its endpoint, or a
  public no-login one) is enabled like a declared server: the background
  listing opens it and the prompt names it. Cards count every account by
  pa-core's status rules (`http_connection_status`: a grant without a
  record is pending, a cross-endpoint one an error) with the newest
  connected account's tool count; `mcp-list :kind "connections"` has one
  row per account. The paste install (`install_static_token`: the token
  bound to the endpoint, a real handshake probe, the record kept unless
  the credential changed meanwhile) is `mcp_client/install-token` and the
  daemon's `session.mcp_paste_token`; `/mcp logout` removes the credential
  and the record together (`remove_mcp_connection`). Tests:
  `test/test-mcp-connections.janet` (manager_catalog's pinning, vanished
  source and paste tests, catalog_plugin_views' account rows, the store's
  writer), `test-mcp-catalog` updated (a grant alone is pending, as in Rust).
- Remains: adding a second account by an OAuth login (`acme-2`): Rust
  reads account records but writes them only through the paste install
  (its OAuth login stores the credential and no record), so there is no
  Rust writer to port; the eligibility rule is ported. The TUI's masked
  paste prompt for a token (pa-cli `mcp_login` `paste_inner`): the daemon
  method is there, the TUI does not offer it yet (a token typed on the
  command line would show and land in history). Done in
  `port/r13-context-ui`: `/mcp paste <name>` opens a masked prompt (see W10).
- Review (`port/r12-mcp-providers-review`): the handshake probe checked
  by hand against a loopback server for each category (SSE reply, a
  rejected handshake, a 5xx, an unparseable body, an unreachable port, the
  15 s timeout) and found to match pa-core's `probe.rs`; the records
  reader, the cap, the pinned definition, `is_authed` and the enabled set
  read against pa-core and found to match. Two single-use helpers inlined.
  Found in review, closed in `port/r10-engine`: the snapshot is read from
  the primary path, then the historical locations beside the agent files
  and under `catalog/` (`historical-locations-read-after-the-primary`); a
  server still starting when its session closes is stopped at once
  (`a-server-still-starting-stops-when-its-session-closes`). The fetch at
  every daemon start is Rust's too: its startup refresh is forced
  (`fetch_lane.rs` `startup_plugins_refresh`), and only the hourly loop is
  gated by the hour.

### W7 — Settings, skills, packages, resources (settings 5k, skills 2k, packages 5k, resources 1k, prompts 2k)
- The full settings schema and switches, model-prompts TOML rule map, skill
  loading from disk with Janet sources, packages (install, resolve), the
  layered system prompt with its `prime-agent prompt` dump.
- Verifier: settings files from the Rust test fixtures load to the same
  values; the prompt dump matches its recorded layer breakdown.
- Done (branch `port/w7-settings3`):
  - Settings (`src/settings.janet`, `src/profiles.janet`,
    `src/locked_file.janet`): every Rust field, the lenient per-field load,
    the migrations, global < profile < project < override layering, the
    fields a project file cannot set, per-scope load errors (a failed scope
    is never saved), pending-field saves under the lock directory with an
    atomic 0600 replace, settings profiles, and the model allowlist with
    the Rust messages. `src/switches.janet` holds the switch rules (queue
    modes, transport, scoped models, model and thinking-level cycles).
    `test/test-settings.janet` loads the Rust tests' documents to the same
    values.
  - The model-prompts rule map (`src/model_prompts.janet` on
    `src/std/toml.janet` and `src/std/glob.janet`): shipped rules, then
    `<agent dir>/model-prompts.toml`; files resolve inside the agent dir
    with the shipped files as fallback; any error disables every addition
    and is reported as `[model-prompt-error]`.
  - Skills (`src/skills.janet`, `src/std/yaml.janet`,
    `src/std/gitignore.janet`): front matter, discovery honouring
    .gitignore/.ignore/.fdignore, name and description validation,
    collisions, the `<available_skills>` inventory, `/skill:name`
    expansion, prompt templates (`$1`, `$@`, `$ARGUMENTS`, `${@:n:len}`).
    A skill's Janet source (`janet/*.janet`, then `skill.janet`) loads into
    the session's kernel; a project-scope skill's never does.
  - Packages (`src/packages.janet`): source parsing (npm, git, hosted
    shortcuts, local), install from a path or git (clone at its ref under
    `<agent dir>/git/<host>/<path>`), remove, list, and resolution: the
    `pi` manifest or the conventional directories, entry patterns
    (`!`, `+`, `-`, globs), settings entries, auto-discovery (including
    `.agents/skills`), precedence and dedupe.
  - Resources (`src/resources.janet`): AGENTS.md/CLAUDE.md context files
    (global, then ancestors root first), SYSTEM.md and APPEND_SYSTEM.md.
  - The layered prompt (`src/prompt.janet`, `src/prompts/layers/*.md`):
    core, usage, opinionated and model-prompts static segments (or one
    custom segment), then the dynamic tail; the cache-stable prefix length
    goes to the provider as `:system-prefix-len`. `prime-agent prompt
    [--model] [--cwd] [--json]` (`src/prompt_command.janet`) prints the
    breakdown.
- Done (branch `port/w67-mcp-skills`):
  - Packages: npm sources install (`npm install -g`), resolve under
    `npm root -g` and remove through the settings' `npmCommand`;
    `packages/update` installs an unpinned npm package at `@latest` when
    `npm view` reports a newer version and fetches an unpinned git package
    and resets it to its upstream (a clean checkout); an unknown source
    names the configured one it may mean.
  - Built-in skills: `packages/resolve :bundled dir` loads them last
    (unless `enableBuiltinSkills` is false), the user's skill overrides
    apply to them, and the websearch skill rides `bundledSkills.websearch`
    or a web search key (the session's environment or auth.json); an empty
    or missing directory is a warning. They are not tracked by the reuse
    ledger.
  - `/skill:name` and prompt-template expansion on the session's prompt
    path (`session/turn`; an untrusted event's wrapped text never
    expands); a skill's use is the reuse ledger's. `session.commands`
    (`src/runtime/session_commands.janet`) lists the templates and
    `skill:` commands; the TUI completes them and sends them as prompts.
  - The skills inventory's `<reuse>` marks from the ledger's standings,
    and the disk skills offered to the ledger as a session opens.
  - The prompt tail's MCP-servers section, project card
    (`src/project_card.janet`: manifests, scripts and learned commands,
    stored per project and refreshed in the background, read under a
    0.05 s budget), the host-access line and the todo-eager line.
  - `[model-prompt-error]` is a display-only `custom_message` row
    (`display: true`), never model context (nor is
    `mcp_connection_outcome`).
- Remains:
  - Done (`port/r8-extensions`): the built-in skills speak the Janet
    kernel (`src/builtin-skills/`), every session loads them as its
    `:bundled` directory, and the release archive ships them as `skills/`
    (`scripts/package-janet.sh`); the reuse ledger leaves them out, as
    Rust's `tracked` does. The repository's `skills/` stays the Rust
    release's. Project-scope packages: a project's npm packages live under
    `.prime/agent/npm` (`npm install --prefix`), its git clones under
    `.prime/agent/git`; `package list` lists the project's after the
    user's, `package update` updates both scopes, `package remove --local`
    uninstalls from the project. The startup update check: the Rust
    release defines `check_for_available_updates` but nothing calls it, so
    there is nothing to port.
  - Done (`port/r9-extensions`): `(session-info "reload")` re-reads the
    skills, prompt templates and context files in a running session
    (`src/skill_reload.janet`). It rebuilds the system prompt and loads a new
    or changed skill's Janet source before the next cell. The call is
    `:privileged` for the trust gate, and it counts the `agent repl reload`
    facts.
  - Done (`port/core-rest`): the project card learns from the session's
    `bash` commands (a `bash.command` host notice, `project-card/learn`,
    saved off the cell's path); the TUI completes `/skill:` commands only
    while `enableSkillCommands` is on.
  - The settings switches are wired to the daemon's `session.*` switch
    commands in W9 (`src/runtime/switch_commands.janet`).
  - Review (`port/w7-settings3-review`): a manager opened without a cwd no
    longer reads or writes `/.prime/agent/settings.json`; package removal
    fails on a failed delete and prunes the empty parents up to the install
    root. Closed in `port/r10-engine`: the single-use helpers of
    those modules are folded into their callers, and the unread
    `:resource-diagnostics` is gone (Rust's engine keeps its copy unread
    too; a reload reads fresh diagnostics). Kept on purpose: the TOML
    reader's value productions (strings, arrays, inline tables, scalars)
    and YAML's block scalar, each one production of the grammar dispatched
    from one place.

### W8 — Scheduling and autonomy (cron 4k, autonomous 2k, refinement 3k, reuse 1k, agent_traces 2k)
- Scheduled jobs and heartbeats with the store's claim and catch-up rule,
  autonomous runs, refinement passes, the reuse ledger, trace upload.
- Verifier: the cron store tests; a daemon restart that fires a due job
  once.
- Done (branch `port/w8-scheduling`):
  - `src/schedule.janet`: the schedule grammar and evaluator (durations,
    instants, cron with aliases, `every`/`at`), checked against the Rust
    golden rows (`test/fixtures/cron/schedule-golden.jsonl`).
  - `src/cron/`: the job shape and due rule (`jobs`), the store with its
    claim and catch-up rule, dispatch records, interrupted-dispatch recovery
    and the Rust `scheduled-jobs.json` import (`store`), heartbeats and the
    model's heartbeats (`heartbeats`), kernel-scheduled jobs (`repl_schedule`),
    the heartbeat command rules (`heartbeat_commands`), the timer loop with
    failure backoff (`scheduler`), the kernel host calls (`host`) and
    `event-define`/`event-list` (`tools`, kinds `schedule` and `heartbeat`).
  - `src/runtime/schedules.janet`: the daemon fires due jobs and heartbeats
    as turns on the session's lane (opening a held session, deferring a busy
    one, cancelling a deleted session's jobs), withdraws a heartbeat's queued
    fire, and answers `schedules.list`, `schedule.add`, `schedule.cancel`
    and `session.{heartbeat,set_heartbeat,update_heartbeat,manage_heartbeat}`.
  - `src/reuse.janet`: the reuse ledger (created/offered/used, standings,
    bounds, the Rust `reuse/ledger.json` import), fed by the harness calls
    and a session's open; `(harness-query :view "reuse")` reads it.
  - `src/autonomous.janet` (branch `port/w8-sched2`): the run state with
    its limits and usage accounting, the quality gates (the gate lane, a
    failed gate not rerun over an unchanged git snapshot, the snapshot
    probes' hook and transport overrides), the driver the turn loop consults
    after each settled reply (`:autonomous` and `:gate-runner` on
    `agent/open-session`; a stop is the result's `:autonomous` and an
    `:autonomous-stop` event), and `/autonomous` (arguments, the status
    block, `command`).
  - `src/refinement.janet`: refinement passes. Proposals parsed from the
    reply (direct, fenced or sliced, truncation diagnosed), edits validated
    and applied to the harness entries, an entry changed while the model
    planned refused, a pass recorded as harness kind `"refinement"` (its
    notice as `:text`, the Rust result shape as `:result`), rollback of a
    recorded pass, the request fitted to the window, the auto-refine review
    gate, and the kernel's `refine` (`:instructions`, `:rollback`,
    `:status`, `:plan-only`), run once the turn has ended (`:harness-store`
    on `agent/open-session`; a `refinement_notice` row and a `:refinement`
    event).
  - `src/agent_traces.janet`: trace uploads. The credential order, the
    endpoint (`PRIME_AGENT_TRACES_BASE_URL`), retries with jitter and a
    503's Retry-After, the cursor (`agent-traces/outbox/<id>`, the
    transcript's bytes and lines), the trace context of a subagent, the git
    context walk, the preview, the trace log, and continuous delivery: a
    session's save calls `note`, which only records the session; the
    store's delivery fiber debounces, keeps one upload a minute per session
    and retries transient failures. `agentTraces.enabled` joined the
    settings schema.
  - Tests: `test-schedule`, `test-cron-store`, `test-cron-scheduler`,
    `test-cron-runtime` (a restart fires a due job exactly once; a claim a
    dying daemon held is released, not run again), `test-reuse`,
    `test-autonomous`, `test-refinement`, `test-agent-traces`
    (`delivery-never-holds-a-sessions-turn`: a traces endpoint that never
    answers does not delay the turn that scheduled the upload).
- Done (branch `port/w8-autonomy`):
  - `src/harness_ranking.janet` (refinement/ranking.rs and the kernel's
    harness search): query terms (word runs of four or more, CJK bigrams),
    idf over the ranked kind, field-coverage scores. The digest
    (`engine/digest`) shows each kind's first three entries ranked by the
    active goal's objective and the newest texts (the fingerprint ignores
    the terms), counts the rest, and keeps the ten newest refinements;
    `(harness-query "words" :limit n)` searches and counts what it returns
    as used in the reuse ledger.
  - A refinement pass tells the reuse ledger the entries it created and
    deleted (`:harness-note` on `agent/open-session`).
  - The auto-refine trigger (`src/engine/auto_refine.janet`): a compaction
    or `turnInterval` settled turns (`everyTurn`: each, no cooldown) arm a
    review at the turn's end; an approved review runs a pass with the
    reviewer's instructions. Deviation: it runs only where
    `autoRefine.enabled` is set (the Rust default is on), so an unconfigured
    session sends no model request the user did not ask for.
  - `/autonomous`: `session.autonomous` applies the command to the open
    session's run and keeps its `autonomous_status` row in the transcript
    (custom rows now keep `display` and `details`); `src/tui/autonomous_command.janet`.
  - `/traces` (`src/runtime/traces_commands.janet`, `session.traces`;
    `src/tui/traces_command.janet`): status, on/off (consent in the global
    settings; turning it on notes the session again, re-arming delivery,
    and uploads it), preview, upload, upload-all (every saved session behind
    the adaptive rate gate `make-gate`: 5 a minute and 2 in flight at first,
    halved by a 429/503, raised by a success; progress on `runtime/traces`;
    one sweep at a time, `cancel`), and `login <key>`.
  - `agent/<id>/schedules {:active n}` is published when a session's armed
    jobs change (`store/on-jobs-change`).
  - `src/sources.janet` timers run on `src/schedule.janet` (options exactly
    one of :every/:cron/:at, tz UTC only) with the store's catch-up rule and
    a clock seam (`test-timer-source`, ported from pa-sources timer/tests.rs).
    A kept timer source records its last fire (`:last-fired-ms`) and a
    restart catches up from it, so an `at` timer that fired stays done
    (review fix, `a-fired-at-timer-stays-done-after-a-restart`).
  - Scheduled jobs compare session files as resolved paths
    (`store/resolve-path`) when they are rebound or cancelled.
  - The subagent keep-alive valve: the Rust release defines its text and
    setting but no code delivers it; the Janet port has the same.
- Remains:
  - Autonomous: the `--autonomous-*` CLI flags are done in W11. Done
    (`port/r9-extensions`), the RLM-work hold:
    - A goal or autonomous continuation is held while a sub-agent of the
      session runs (`autonomous/hold-for-rlm-work`, the goal's
      `:owed-for-rlm-work`).
    - When the last child settles, the daemon submits the owed continuation
      as a follow-up on the parent's lane (`agent/take-owed-continuation`).
    - The threshold arm compacts before its held continuation; a test pins
      this.
    - Review (`port/r9-extensions-review`): a print run (`-p`) waits for the
      owed continuation and its follow-up tasks (it exited after the held
      turn, reporting success); an autonomous take stays owed while its
      gates run, so a second settle takes nothing. Done (`port/r10-engine`):
      an owed goal continuation waits out the no-progress backoff window
      before it is submitted, and goes only to a goal still active then
      (`an-owed-goal-continuation-waits-out-its-backoff-window`).
  - Refinement scopes and subagent entries, done (branch
    `port/r11-harness`; pa-core refinement `HarnessScope`,
    `merge_harness_states`, session_engine/refine.rs `prepare_refinement`):
    - A pass edits the session's own store (`harness-local/<id>/harness/`)
      unless `(refine :global true)`; a local pass plans over both stores
      (the overview names each entry `[local:id]` or `[global:id]`, the
      global ones read-only context there) and a global one over the
      cross-session entries only, each told its `<scope_policy>`; the
      display prefixes are dropped from the proposed ids; the baseline is
      the target store's; a session kept nowhere refuses a local pass with
      Rust's text; a rollback edits the store its pass edited (each record
      keeps its `:scope`); the review and the automatic pass are local.
    - Only a global pass tells the reuse ledger what it created and
      deleted. `refinement/history` merges both stores' records.
    - `subagent` is a harness kind (a reusable brief for `rlm-spawn`):
      `harness-put`/`-get`/`-delete`/`-query` take it, a pass may edit it,
      and the digest lists it with its spawn hint.
    - Every reader sees the merged state (`continual/merged`: each entry
      with its `:scope`): the digest names each entry with its scope, its
      fingerprint and order include it (the global entry before its local
      twin), and a name written `global:<name>` or `local:<name>`, as the
      digest shows it, selects its store in the harness functions.
    - The refiner's and the review's prompts carry Rust's scope policy;
      the built-in `refine` skill and `api-help` say so.
    - Tests: `a-pass-edits-the-sessions-own-store-unless-global`, the
      digest's render with a local twin and a subagent spec, the store's
      `global:<name>` read.
    Deviation kept: a skill entry is Janet source the kernel loads (no
    `reference`/`arguments` contract, which names a Scheme function in
    Rust), and one notice row (`refinement_notice`) stands for Rust's
    audit, outcome and notice rows.
    Done (`port/r9-extensions`):
    - A pass and the auto-refine review run off the turn's path
      (`src/engine/refine_flight.janet`). They commit at the next idle
      boundary, never holding the lane.
    - Each run re-reads the `harnessRefinements` gate, with the Rust
      refusal and discard texts.
    - The rounds' adoption counters (`agent auto refine`: the review
      triggers and the shared-prefix and standalone rounds).
    Done (`port/r8-extensions`): the shared-prefix request
    (`autoRefine.sharedPrefix`, on unless false): a round on the session's
    model whose history fits forks the session's own request view with the
    refiner's prompt as one user message after it (the placement is chosen
    once per round, for the pass's output reserve).
  - Traces, done (`port/r9-extensions`):
    - `/traces login` runs the Prime browser challenge
      (`src/traces_login.janet`): the stock Prime CLI key when there is one,
      else an RSA-OAEP-SHA256 challenge whose URL and outcome are notify
      lines. `csrc/tls.c` gained `rsa-keypair` and `rsa-oaep-decrypt`.
    - `/traces login <key>` checks the key's `agent_traces` write scope
      (`whoami`) before saving it, and cancels a waiting browser login.
    - The outbox's mutation locks are an in-process lease, because the
      daemon is the one writer: one upload of a session runs at a time, and
      the delivery fiber never waits behind one; it retries later instead.
    - Review (`port/r9-extensions-review`): a key pasted while the browser
      login waits ends it without its "Browser sign-in unavailable" line.
  - The reuse ledger's `/skill:` expansion tracking. Done
    (`port/core-rest`): `fs-read` of a tracked skill's file counts a use
    and `fs-write` of `skills/<name>/SKILL.md` records it, through the
    file tools' `fs.read`/`fs.write` host notices (`:on-notice`).
  - Subagent heartbeats, done: children are runtime sessions (W9), so a
    child's `event-define :kind "heartbeat"` binds to the child and its
    fire runs as the child's turn (`port/r10-runtime`). Done
    (`port/r11-harness`, pa-runtime schedules.rs): a child's jobs record
    runtime kind `"subagent"`, and a due one runs only while its parent's
    family holds the child (a passive one is built for it); with its parent
    not open it is skipped, never waking either session
    (`a-child-is-a-runtime-session-of-its-own-with-its-own-heartbeat-ended-with-its-parent`).
    The CLI `schedule` commands are done in W11. Done (branch
    `port/r8-runtime`): the stopped-on-purpose no-wake rule
    (`schedules/stop-on-purpose`, `session.stop` cancels the session's
    jobs and heartbeats; a daemon's own stop keeps them).
  - Not ported by design: the Rust per-session artifact partitions and the
    cross-process lock-directory tests (the daemon is the agent store's one
    writer).
- Done (branch `port/r12-runtime`): imported Rust refinement passes roll
  back where Rust's can: the global history
  (`harness/refinement_history.jsonl`) and a session's transcript audit
  rows (`prime-agent.refinement`) become Janet pass records with their
  `appliedEdits`' before/after entries
  (`an-imported-rust-pass-rolls-back-where-rust-can-roll-it-back`,
  test-agent-state). `session.stop {rlmCloseReason}` follows pa-core's
  `SessionCloseReason`: none cancels the session's jobs, `"replaced"` only
  a sub-agent's RLM heartbeats, `"shutdown"` none, anything else refused
  (`a-replacement-cancels-a-sub-agents-heartbeats-and-keeps-its-plain-jobs`).
- Review (branch `port/w8-sched2-review`): overlapping opens of one session
  (a due job's wake beside a revival or a client's open) now share one open
  instead of failing the job on the session lease (`runtime/open-session`);
  a stopped scheduler cancels its pending timer so it no longer holds the
  process open; a gate that cannot start keeps its error as the failure's
  output.

### W9 — Runtime daemon parity (pa-runtime 43k, pa-sources 2k)
- The Janet wire (D1): frames, topics, replay after a sequence, the trust gate with its classes, subagent ledger and display
  files, attach/snapshot shapes, side runs, queue edits, setting switches,
  interaction hub (questions), restart owner (keeper) on unix.
- Verifier: `runtime_daemon_e2e`'s scenarios rewritten against the Janet
  daemon.

Done (branch `port/w9-runtime`):
- The wire (`src/runtime/wire.janet`, `bus.janet`): one bus sequence over
  every durable topic; `subscribe` with `since` "now", `{after}` or `{tail}`,
  replay then `backfilled{through_seq}` with no gap or duplicate, a lagging
  connection caught up from the store; live-only stream topics; a client
  publishes only on `agent/<id>/input`; the welcome names `lastSeq`.
- Attach and pages (`snapshot.janet`): `session.snapshot` "state" and
  "attach" (50 rows, image elision, `lastEventSequence`, the queue), and
  `transcript.page`, never cut at a tool result.
- The trust gate (`src/kernel/call_classes.janet`, `policy.janet`): one class
  per kernel function, per-task trust on the kernel, the untrusted, read-only
  (local or web with domains) and worktree reaches with the Rust refusal
  texts; an untrusted task's prompt is wrapped as `<untrusted-event>`.
- Lanes: steers taken by a running turn of the same trust (one at a time
  under `steeringMode`), the queue view (`queue_update`), and
  `session.mutate_queued_message` (delete, move, replace) addressed by the
  row the client saw.
- The subagent ledger (`subagents.janet`): spawn, settle and traffic rows;
  a reopened parent's children come back settled; `runtime.roster` and
  `runtime.traffic` and their live feeds.
- Side questions (`side_runs.janet`, /btw), outside the history, aborted with
  their connection and the session's stop.
- The setting switches (`switch_commands.janet`), the interaction hub
  (`interaction.janet`, the kernel's `ask`), the kernel-activity and
  persistent-shell methods (`kernel_activity.janet`).
- The keeper (`keeper.janet`): a kept launch restarts an abnormal end from
  0.25 s doubling to 30 s, gives up after five deaths without a 30 s
  lifetime, honours a stop intent, records each death and hands it to the
  next daemon's welcome (`lastDeath`).
- Tests: `test-wire`, `test-trust`, `test-subagents`, `test-side-runs`,
  `test-interaction`, `test-switch-commands`, `test-kernel-activity`,
  `test-keeper`, and `test-runtime-daemon-e2e` (steers, follow-ups, queue
  edits, abort and resume, reconnect replay, the death handed on).

Done (branch `port/w9-e2e`):
- The bus reads and keeps only what it needs: the log store keeps a trim
  offset per stream (`trim`/`base` records, `log/stream-length`), so
  `last-seq` copies nothing and `replay`/`tail` read only their range; the
  `bus` stream keeps a window (`bus/max-kept`, 20,000) and drops its older
  half past twice that, sequences going on; the daemon compacts a store of
  mostly dead records at boot.
- Every `agent/<id>/stream` event carries the session's own `:sequence`,
  stamped by the bus whoever publishes it (`runtime/publish-stream` takes
  no counter any more).
- The keeper: signalled, it records the stop intent, stops its daemon
  (TERM, KILL after its grace) and exits 0; the daemon's own stop records
  the intent; each death record names its exit or signal and outcome;
  `status` prints the last death, `shutdown --force` escalates to signals
  (through `src/kernel/processes.janet`) for an unreachable or wedged daemon.
- The follow-up mode "all" runs the follow-ups queued behind a turn as one
  turn (each its own user row); steers that start a turn of their own run
  together unless `steeringMode` is "one-at-a-time".
- Webhook sources (`src/events.janet`): loopback only, the token in
  `auth.json` as `webhook:<name>`, `{"type": "webhook_secret", "token"}` as
  Rust's `sources/secrets.rs` writes it (shown once, in the define's answer,
  deleted with the source), a new port recorded when its own is taken,
  every event Untrusted; `sources` and `subscriptions` on the wire.
- The ledger's display files (`session-artifacts/<parent>/<child>/rlm-subagent.json`).
  A child a stopped or dead daemon left running is listed as failed
  ("interrupted"), as Rust's `family.rs` does, not revived running.
- The queue view goes idle before a finished task's status;
  `session.abort_and_send_queued`, `session.withdraw` and
  `session.restore_input`.
- A stop tells every client (`system/closing`, live only) and ends their
  connections; a second daemon on one agent dir names the daemon holding
  it; a stop mid-turn settles that turn as cut off and queues the
  continuation prompt first (`runtime/continuation-prompt`), which the next
  daemon runs once (a subagent's turn is cut off with nothing queued).
- The slice shim (`csrc/slice.c`) left its lock held when it panicked: a
  cell cut off by a closing kernel stopped its slicer after the VM was
  forgotten, and every later kernel hung. Found by the lifecycle scenario.
- Tests: `test-runtime-daemon-{e2e,stream,turns,questions,lifecycle,keeper,webhooks}`
  (on `test/daemon_bed.janet`), and the window and sequence tests in
  `test-wire`.

Done (branch `port/w9-rest`):
- A faux script per session (`faux/<id>` in the store, Rust's
  `faux-<session id>`): given at create or open, kept as each request reads
  it, so a revived, rebuilt or forked session answers from what is left
  (a fork copies its source's). The lifecycle, revival and crash tests
  that worked around it now check the reply.
- A failed model call leaves an assistant error row (`stopReason`
  "error", `errorMessage`), which the model's request view leaves out.
- `session.compact` is a "compact" task in the session's lane, after the
  running turn (a revival reruns one cut off; a withdraw leaves it).
- The todo list reaches the stream (`todo_update`) as a cell sets it.
- A webhook takes an HMAC key (`hmacSecret` in its `auth.json` entry),
  checked as `X-Signature-256: sha256=<hex>` (`oauth/hmac-sha256`).
- Service tiers: the session's preference (`defaultServiceTier`,
  `session.set_service_tier`) clamped to its model on each request, sent
  as `service_tier` (OpenAI responses and chat, OpenRouter), and
  `service_tier_changed` on the stream when the active tier moves.
- `rlm-spawn :domains` reaches a web worker's policy (refused for another
  reach); `:cwd` starts a child in a directory relative to its parent's
  with that directory's project context (a missing one is refused); a
  name is admitted once among a parent's children.
- A session given up on after repeated crashes opens again as a session of
  its own (its lease went with it).
- A daemon launched with `PRIME_AGENT_TEST_SEAMS` gives its kernels
  `(test-crash)` (debug seam, as Rust's `panicOn`).
- Ported scenarios: user bash (`test-runtime-daemon-bash`), reliability
  and leases (`test-runtime-daemon-reliability`: a crash fails its turn,
  is reported and heals while another session runs; the sixth crash in a
  row gives up and tells the client; a given-up session reopens; a revived
  session is supervised in the next daemon's lifetime), spawn gates
  (`test-agent`), compaction in the lane (`test-runtime-daemon-turns`),
  the todo stream (`test-runtime-daemon-stream`), the HMAC key
  (`test-runtime-daemon-webhooks`), tiers (`test-switch-commands`). Side
  questions, heartbeats over the wire, tree moves and switches were
  already covered over the rpc dispatch (`test-side-runs`,
  `test-cron-runtime`, `test-picker-commands`, `test-switch-commands`).
- The W13 print-run report (exit 0, nothing printed): no path in the
  lane, runner or turn settles a print run's prompt done without its text
  (a steer's `{:steered}`, a revival's `{:revived}` and a compaction's
  result are never a print run's prompt; the turn's own empty answers are
  the step limit and the loop guard). The launch guard that reported it
  read stdout under a 30 s deadline and worded an expired read as a run
  that printed nothing; it now says which. Left open until it recurs.

Remains: (closed on `port/r9-runtime`, below.)

Done (branch `port/r9-runtime`):
- The user bash events echo the client's `runId` whether or not the run is
  `transient`.
- Sub-agents are runtime sessions of their own (family.rs): the runtime
  hands the family its `:family-ops`, so a spawned child is opened as a
  session with its own lane, kernel and transcript (under
  `session-artifacts/<parent>/<child>/`, its record `subagentOf` its
  parent, its open options kept in its launch), its run a task in its
  lane; it stays open, settled, so an RLM heartbeat of its own prompts it;
  it is recorded in the spawn ledger (with depth and model), reopened as a
  settled child when it is opened on its own (its parent opened first),
  and stopped with its root. A cancel aborts its turn; a delete stops it.
  Children are left out of `list-sessions` and of the session-changed
  feed; a revival fails a child's interrupted tasks.
  A child whose own session stops mid-turn (`session.stop` on it) settles
  as failed: its stopped lane keeps the task running for a revival, so the
  family's wait ends on the stop (review, `port/r9-runtime-review`).
  A child's transcript stays in the rollback export (`export-jsonl`) and
  is read by its locator (`sessions.stored_lines`, the HTML export), though
  the root listing leaves children out (review).
- keeper.rs's open scenarios: a daemon stopped while it boots drains and
  exits 0 and is not restarted (main installs its stop handler before the
  boot; a failed boot exits 1); one that dies at every start is given up on
  and the next daemon's welcome names the give-up; a wedged runtime
  daemon holding the agent dir's lease (a live `--mode daemon` holder on
  the same endpoint that does not answer) is reaped by the next daemon,
  TERM then KILL, through `processes.janet` only.
- A session the restarted daemon revived answers a prompt from its kept
  faux script (`test-tui-rest-tmux`'s reconnect test prompts it).
- Spare kernels (`src/kernel/spares.janet`): the daemon builds them after
  it serves, off the boot path, and refills them in the background; a
  session takes a built one (its layout loaded, nothing of a session) or
  waits for the one in progress, one session per build; a failed build or
  other tool modules leave it to build its own. `perf/kernel.janet`'s
  `kernel-warm-first-eval` measures it (about 0.004 s against 0.3 s cold).

Remains (port/r9-runtime, all closed on `port/r10-runtime`, below): a
daemon's stop stops its sessions one after another; a child's spend is not
written into its parent's transcript (the saved list sums it). (`test-runtime-daemon-goldens` counted the
checkout's path in its context estimate, through the built-in skills'
paths in the prompt, and failed under a long checkout path: the recordings
now run with `enableBuiltinSkills` false and are reblessed; review.)
The children of a reopened parent are seeded settled in its family but
their sessions open only when opened on their own (Rust reopens them with
the parent); a child's run polls its task's record every 20 ms.

Done (branch `port/r10-runtime`):
- A daemon's stop stops its root sessions together (and a session its
  children), so stuck cells cost one grace, not one each
  (`test-runtime-daemon-reliability`).
- A child's spend is attributed in its parent's transcript: after each of
  its tasks a `child_usage_attributed` row (`targetId` the parent's last
  assistant entry, `childUsage` the delta, `aggregateUsage`, `origin`
  `spawn_task` or `direct_user`), which the usage fold reads
  (`test-subagents`).
- A reopened parent opens its live children's sessions with it, off its
  open's path; a child whose parent stopped meanwhile is not left open
  (`test-subagents`).
- A child's run waits on its task (`lanes/await-task`), not polling; a
  wait on a stopped lane's task ends at once (`test-runtime`).

Done (branch `port/r12-runtime`): a reopened parent's live children are
passive, as Rust's `open_passive`: seeded in its family, each opened at
its first use (a prompt, a job's run, a read), let go unopened when the
parent stops (`a-reopened-parents-children-are-passive-until-first-used`,
test-subagents). The tree's label test waits for the loaded selector, not
its title, which the loading frame shows too (test-tui-rest-tmux). Test
files remove their temporary directories (`harness/temp-dir`, removed by
`report`).

Done (branch `port/r13-runtime`): the passive-child gap: only a prompt,
a job's run and the reads through `runtime/entry-of` opened a passive
child; every other command that needs its live session (switches, tree
moves, side questions, `!` commands, MCP, context, traces, questions,
agent controls) refused it as not open. They now open it under its parent
first (`runtime/entries`'s `live`), as family.rs's `open_passive` does on
any first use (`a-client-command-on-a-passive-child-opens-it-first`,
test-subagents; the kernel-activity reads still open nothing, as Rust's).

Done (branch `port/r11-runtime`):
- `a-daemon-stop-waits-the-stuck-cell-grace-once-for-all-its-sessions`
  (`test-runtime-daemon-reliability`) reads the order of what the stop
  does on the daemon's bus (each lane parks as its stop interrupts its
  kernel; each stuck crash is recorded when its grace ends: both parks
  before either crash), not a wall-clock bound; red when the stop goes
  one session after another.
- The Rust daemon's unfinished tasks are revived by the Janet daemon
  (`runtime/revive`'s `only`, after the boot import; see the cutover
  verifier below).

Done (branch `port/r8-runtime`):
- Stuck cells: an abort sends the kernel its interrupt without waiting
  (`worker/kernel-interrupt`); a kernel thread that has not taken it within
  the grace (20 s; a launch env's `PRIME_AGENT_STUCK_CELL_GRACE_MS`) is
  abandoned (`worker/kernel-abandon`: its waiting calls fail, it closes once
  it runs again), the crash recorded as kind `stuck`, and the session
  rebuilt as a crash's is. The test seam `(test-block fifo)` blocks the
  kernel thread in one call no interrupt reaches.
- The test seams in a test build only: a Janet test build is the sources
  run by `janet` from a checkout; the release binary (csrc/standalone.c)
  binds `:prime-agent-standalone` in the root environment, and
  `worker/test-build` is false there, so a kernel opens no seam whatever
  `PRIME_AGENT_TEST_SEAMS` says.
- A revived session's continuation is queued at the front, ahead of its
  steers (`lanes` place a `:continuation` task first).
- The tier preference is a `service_tier_change` transcript row, so a
  reopen or rebuild keeps it over the settings default.
- Reopening a given-up session goes through `stop-session`'s teardown.
- `X-Signature-256` is compared as the bytes its hex decodes to (either
  case; an odd or non-hex digest is refused).
- A spawned child's deletion frees its name: `agent-cancel delete: #t`
  (family `agent.delete`), `session.delete_child` (`{deleted}`, `{deleted
  false reason "running"}` for a running child), its ledger row dropped
  and its display status `deleted`.
- e2e: a turn a killed (SIGKILL) kept daemon was running is continued by
  the restarted daemon (`test-runtime-daemon-keeper`); a session replaced
  by a fork keeps its scheduled jobs and they fire in it
  (`test-cron-runtime`).
- A session's stop interrupts its kernel too: a cell still on the engine
  after the grace is reported (crash kind `stuck`) and the kernel let go,
  so the stop never waits on a blocked thread (it hung before), and
  nothing is rebuilt for a stopping session. Remains: a daemon's stop
  stops its sessions one after another, so each stuck one adds its grace
  (closed on `port/r10-runtime`).
- `session.import_jsonl {inputPath cwdOverride}`: the open session goes on
  from a transcript file under its own id (its transcript before kept as a
  saved session, `:archive`), refused with Rust's texts and errorInfo (a
  missing file, a file with no session header, a working directory that
  does not exist; `sessionFile` is
  the session's own locator: the Janet store keeps no copy). A refusal with
  info answers `{error info}` on the wire and raises `{:message :info}` in
  the client. `session.last_assistant_text` serves the `/copy` text.
- The kernel-reset notice is a harness row (`ipython_state_restored`
  custom message, as Rust's), so the fork selector and the tree's user
  rows no longer offer it.
- The faux script's `delayMs` (a held reply, as Rust's faux script's).
- e2e over a daemon connection: side_questions.rs's golden run (the
  answers, refusals and runs, the `/better` learning on disk;
  `test-runtime-daemon-side-runs`), replace.rs's golden
  (`test-runtime-daemon-replace`), and pa-tui's five inbound recordings
  run on the daemon (their faux scripts in Janet's forms) driving the Janet
  TUI over its connection to committed frames
  (`test-runtime-daemon-goldens`, `test/goldens/daemon-inbound/`).

Review fixes (branch `port/w9-rest-review`): `session.compact` on a
parked lane is refused at once (queue.rs's "queue is parked: resume it
before compacting"), where it waited for a resume; a failed call's error
row is dropped in every request (`turn/transform-messages`, pa-ai's
drops_errored_assistant_turns), not only the turn's, so a side question
or `better` never replays it; the questions test expects the todo update
as the cell sets it (questions.rs's order). Remains from the review: a
tier preference is not kept as a transcript row (Rust's
`service_tier_change`), so a rebuild falls back to the settings default;
reopening a given-up session skips the stop path's side-run, interaction
and telemetry teardown; `X-Signature-256` is compared as lowercase hex
(Rust decodes the hex); `PRIME_AGENT_TEST_SEAMS` opens `(test-crash)` in
any build (Janet has no debug build); the stopped-on-purpose no-wake rule
(schedules.rs) is still W8's. (All closed on `port/r8-runtime`, above.)

Review fixes (branch `port/w9-runtime-review`): a background job an
untrusted turn spawned keeps that turn's trust after it ends (each cell
records the trust it started under); an aborted turn or a stopping session
cancels its open question; the TUI's daemon launch passes its environment
(`:pde`), so the keeper runs.

Review fixes (branch `port/w9-e2e-review`): a webhook's `auth.json` entry
has Rust's type `webhook_secret` (it was `webhook`); keeper.rs's
never-signalled scenario is ported (`shutdown --force` leaves a pid the
lease names without a start identity alone). Still open from keeper.rs: a
daemon stopped while it boots, one that dies at every start given up on
over the wire, and a wedged lock holder reaped by the next daemon. (The
continuation's place ahead of the steers is closed on `port/r8-runtime`;
the keeper scenarios on `port/r9-runtime`.)

Done (branch `port/r14-runtime`): the scenario map, the verifier's list.
pa-runtime has no `tests/` directory (its tests are unit tests in its
sources); pa-cli's `tests/runtime_daemon_e2e/` holds the 114 scenarios
below, each with its Janet test (file `test-<name>`, then the deftest),
"gap" for behaviour the Janet build does not have yet, or "by design".
`--no-session` in the acp mode is ported on this branch (the editor's
new sessions live in a scratch runtime's store, removed after, while a
session/load still opens a saved session resident, as acp/sessions.rs
does; review `port/r14-runtime-review` fixed the first cut, which put the
whole run on the scratch store so a load answered "no saved session":
`an-acp-run-with-no-session-keeps-nothing`, test-cli-commands).

- acp_calls.rs: `an_input_hold_parks_the_lane_until_released_or_its_connection_ends`
  and `another_connection_cannot_release_an_input_hold`: by design (D1;
  the Janet acp mode runs its runtime in-process, `rpc/run-acp`, so no
  daemon connection holds another's input). `a_queue_clear_bounces_the_agent_messages_to_their_senders`:
  runtime-daemon-controls (same name, `port/r15-runtime`; pause and
  resume: view-methods `paused-messages-are-refused-and-a-child-is-cancelled`).
  `an_unlisted_effort_level_applies_as_asked_where_the_clamp_answers_off`:
  switch-commands `switches-step-the-session-and-write-the-settings`.
  `cancel_task_wait_idle_model_effort_and_the_roster_answer_the_acp_client`:
  the effort and roster parts there and in subagents
  `the-ledger-records-children-and-the-feeds-carry-them`;
  `session.cancel_task`, `session.wait_idle` and `session.model` by
  design (in-process acp: `session/cancel`, runtime `stdio-rpc-and-acp`).
  `an_ephemeral_session_keeps_no_transcript_and_is_gone_once_stopped`:
  cli-commands `an-acp-run-with-no-session-keeps-nothing`.
- agent_controls.rs: `the_agent_message_ingest_answers_as_its_golden`:
  view-methods (pause, resume, refusal); the clear, runtime-daemon-controls
  `an-agent-message-clear-takes-only-the-agent-messages`.
  `the_depth_bound_and_the_subagent_delete_answer_as_their_golden`: the
  delete in subagents (`session.delete_child`), the bound in agent
  `a-session-at-the-recursion-bound-may-not-spawn`;
  `session.rlm_max_depth`/`set_rlm_max_depth` and its durable row,
  runtime-daemon-controls `the-depth-bound-answers-is-kept-and-written-globally`
  and `a-depth-bound-of-one-refuses-a-grandchild` (`port/r15-runtime`).
- agents_view.rs: runtime-daemon-stream `the-roster-lists-a-session-from-its-open-to-its-stop`.
- bash.rs: both, runtime-daemon-bash (same names).
- checkpoints.rs: `a_rewind_restores_the_files_as_its_golden` and
  `a_rewind_inside_a_turn_or_behind_its_first_row_restores_the_files`:
  picker-commands `a-move-summarizes-the-branch-it-leaves-and-rewinds-the-files`,
  `a-turn-that-compacts-still-notes-its-first-entry-for-a-rewind`;
  `the_kernel_takes_and_lists_a_workspace_checkpoint`: phase8
  `session-commands-over-rpc`.
- client_surface.rs: create options, cli-commands `a-new-session-keeps-its-launch-options`;
  the allowlist, phase8 `session-commands-over-rpc`; MCP owners, mcp
  `client-servers-are-fenced-by-their-owner`; the schedule change and the
  bus queries, cron-runtime `the-wire-sets-and-manages-a-heartbeat` and
  runtime-daemon-webhooks; the rename, cli-commands
  `the-agent-commands-drive-a-running-daemon`.
- compaction_outcome.rs: both gaps (W3): a failed threshold
  auto-compaction fails the Janet turn instead of leaving a display-only
  `compaction_outcome` row and going on, and a blank summary is committed
  instead of failing the compaction; the outcome row is also not left out
  of the request as pa-core's `convert_to_llm` leaves it.
- create.rs: `a_tui_create_builds_on_the_runtime_daemon_what_its_golden_holds`:
  runtime-daemon-goldens. `a_session_never_sees_the_daemons_rlm_depth`:
  by design (no Janet code reads or sets `RLM_DEPTH`; a root's header
  depth is 0, a child's its parent's plus one, test-subagents).
  `a_session_opens_with_no_provider_signed_in` and
  `a_session_off_an_unavailable_default_says_which_model_it_runs_on`:
  runtime-daemon-create (same names, `port/r15-runtime`).
- family.rs: `a_childs_family_is_recorded_shown_and_reopened_after_a_restart`,
  `a_child_still_running_at_a_restart_is_listed_as_failed_after_it`:
  subagents `the-ledger-records-children-and-the-feeds-carry-them`,
  `a-reopened-parent-gets-its-children-back-settled-and-a-cut-off-one-failed`.
  `a_stop_cuts_off_a_running_subagents_turn`: subagents
  `a-child-is-a-runtime-session-of-its-own-with-its-own-heartbeat-ended-with-its-parent`.
  `the_session_list_lists_a_running_subagent_in_its_family`: subagents
  `the-saved-list-merges-sub-agents-with-their-spend-and-persistent-shells`.
  `a_client_attaches_to_a_running_subagent`: subagents
  `a-client-command-on-a-passive-child-opens-it-first`.
  `a_plain_stop_of_a_running_subagent_keeps_its_edge`: subagents
  `a-child-whose-session-stops-mid-turn-settles-as-failed`.
  `a_kernel_timer_keeps_firing_for_its_subscription_after_a_restart`:
  events `sources-and-subscriptions-outlive-the-registry`,
  `a-fired-at-timer-stays-done-after-a-restart`.
  Gaps: `a_child_settling_while_its_parent_is_idle_wakes_the_parent` and
  `a_message_to_an_idle_parent_wakes_it` (a Janet child's result and
  messages wait for `agent-wait`/`agent-receive`; nothing wakes an idle
  parent with a notice turn), `waiting_for_idle_waits_for_the_subagents_to_settle`
  and `waiting_for_idle_waits_on_a_subagents_session` (`session.wait_idle`),
  `a_stop_that_deletes_a_running_subagent_writes_its_boundary_once` (a
  running child's delete is refused), and the cycle refusal of
  `waits_end_on_a_message_answer_a_cycle_at_once_and_time_out` (its
  message wait: agent `a-background-child-talks-with-its-parent`). The
  idle-parent wakes and `session.wait_idle` are ported on `port/r15-runtime`
  (runtime-daemon-family, same names).
- goal_recovery.rs: engine-revival `context-edits-and-the-goal-survive-a-revival`.
- goldens.rs: all five, runtime-daemon-goldens (the five recordings).
- heartbeats.rs: cron-runtime `the-wire-sets-and-manages-a-heartbeat`.
- history_import.rs: a stop that ends a held boot import, session-files
  `a-stop-ends-a-held-boot-import` (`port/r15-runtime`: the import yields
  before each file, so the stop's cancel lands there); gap: the
  distribution build's official-chat import.
- import_compaction.rs: session-files `an-imported-session-is-listed-resumed-written-and-exported`
  writes an imported transcript; its compaction inside it is not tested
  on its own (gap in the test only).
- info.rs: phase8 `session-commands-over-rpc` (usage, settings);
  `session.system_prompt`, runtime-daemon-controls
  `a-childs-system-prompt-is-read-from-its-session`.
- kernel_activity.rs: both, kernel-activity.
- kernel_harness.rs: store `a-sessions-own-harness-entries-reach-only-it`.
- leases.rs: runtime-daemon-reliability `a-revived-session-stays-supervised-and-an-open-answers-with-it`
  and `a-session-that-keeps-crashing-is-given-up-on-and-its-client-is-told`;
  store `leases-exclude-and-stale-ones-are-taken-over`.
- legacy_update.rs: legacy-restart `the-coordinator-moves-the-typescript-daemons-sessions-onto-this-build`.
- lifecycle.rs: both, runtime-daemon-lifecycle.
- main.rs: runtime-daemon-e2e `a-reconnecting-client-attaches-and-replays-what-it-missed`
  with wire's window tests; runtime-daemon-lifecycle
  `a-second-daemon-on-one-agent-dir-refuses-to-start`.
- mcp_catalog.rs: mcp-catalog `the-bundled-snapshot-serves-until-a-kept-one-exists`,
  mcp-connections `the-pinned-hint-needs-a-snapshot-that-proves-the-service-gone`.
- parent_death.rs: a parent's crash rebuild closing its running child
  and relisting it failed, runtime-daemon-reliability
  `a-parent-crash-closes-its-running-child-and-relists-it-as-failed`
  (`port/r15-runtime`); gap: the ledger row naming the spawning request.
- provider_pinning.rs: phase8 `retries-give-up-and-can-be-aborted`.
- questions.rs: runtime-daemon-questions; engine-todos
  `a-session-is-reminded-at-its-turn-end-and-goes-on`.
- queue_edit.rs: runtime-daemon-e2e `steers-follow-ups-queue-edits-abort-and-resume`;
  the retry's abort, phase8 `retries-give-up-and-can-be-aborted`;
  `session.abort_compaction`, runtime-daemon-turns
  `an-aborted-compaction-is-cancelled-and-cuts-nothing`.
- reliability.rs: runtime-daemon-reliability (crash, give-up, stuck
  cell); runtime-daemon-keeper `a-turn-a-killed-daemon-was-running-is-continued-by-the-restarted-one`.
- replace.rs: runtime-daemon-replace; cron-runtime
  `a-session-replaced-by-a-fork-keeps-its-scheduled-jobs`.
- root_sessions.rs: runtime-daemon-family
  `a-root-session-creates-a-sibling-root-that-runs-its-task-and-outlives-its-crash`
  (`rlm-spawn :root true`, `port/r15-runtime`).
- saved_list.rs: wire `the-saved-catalog-pages-and-streams-its-rows`;
  subagents `the-saved-list-merges-sub-agents-with-their-spend-and-persistent-shells`,
  `a-reopened-parents-children-are-passive-until-first-used`;
  `a_message_wakes_an_archived_session`: cli-commands
  `the-agent-commands-drive-a-running-daemon` (`send` wakes a saved
  session).
- schedules.rs: cron-runtime `a-restart-fires-a-due-job-exactly-once`
  (the heartbeat across a restart, and one due while the daemon was
  down), `a-fire-a-dying-daemon-claimed-is-released-not-run-again`,
  `a-session-stopped-on-purpose-is-never-woken-by-its-due-job`,
  `a-job-of-a-deleted-session-cancels-its-jobs`,
  `a-kernel-scheduled-job-runs-its-prompt-as-a-turn`.
- shutdown_flush.rs: runtime-daemon-lifecycle
  `the-shutdown-waits-for-a-slow-readers-in-flight-frames` (each
  connection's frames flushed, 10 s at most, before its closing).
- side_questions.rs: runtime-daemon-side-runs.
- spawn_gates.rs: all three, agent (same names).
- stream.rs: runtime-daemon-stream (the first four);
  `an_open_session_attaches_and_pages_from_its_engine_not_the_stored_transcript`:
  wire `an-attach-snapshot-holds-the-transcript-and-the-stream-sequence`.
- switches.rs: switch-commands (both).
- tree.rs: picker-commands `the-tree-moves-the-leaf-and-the-snapshot-follows`.
- turns.rs: runtime-daemon-turns (all five).
- update.rs: self-update `an-update-restarts-the-agent-dirs-daemon-as-an-update-onto-the-new-build`
  and legacy-restart; the prepare/commit transaction's lost reply is W13's.
- webhooks.rs: runtime-daemon-webhooks.

The other pa-cli e2e files, by owner: the TUI's pty and tmux scenarios
(agents_view_*, agent_traffic, better_prompt, billing_title, chat_*,
credential_pin, cursor_visibility, dock_scope_exit_focus, exit_backfill,
fork_switch, input_live_open, interactive_*, kitty_*, launch_open_daemon_restart,
live_context_footer, login_panel, mcp_view, model_picker, queued_steer_edit,
rewind_code, session_stop_dock, subagent_panel_*, suspend_signal,
termios_process_exit, terminal_state_differential, todo_question,
transcript_window, view_switch_latency, runtime_default_launch,
startup_flush_hanging_sink) are W10's (test-tui-*-tmux, telemetry-launch);
the CLI's (continue_guard, daemon_commands, daemon_death_reattach,
daemon_discovery, export_jsonl, export_share, eval_composition,
clipboard_auth_commands, telemetry_command, run_summary, print_runtime,
print_inline_subagents, package_resources, settings_mcp_save,
lock_compat, slow_drain_exit_guard) W11's (test-cli-commands, test-cli,
test-incident); rpc_mode_e2e, runtime `stdio-rpc-and-acp`;
acp_mode_e2e and acp_config_option_e2e: gaps beyond initialize,
session/new, load, prompt and cancel (the Janet acp mode answers those
only); the installer and release files (installer_*, packaged_layout,
release_workflow) W13's (test-dist, test-install); the windows_* files
by design (Windows keeps the Rust build).

Done (branch `port/r15-runtime`): the map's gaps above marked with this
branch. Notice turns: a background child settling, or a child's message,
while its parent's lane is idle runs as a follow-up turn on the parent
(`[sub-agent <name> (<id>) <status>]` and `[message from sub-agent <id>]`;
a busy parent reads them with `agent-wait`/`agent-receive`, no steer is
injected). `session.wait_idle` waits for the session and every child it
has. An agent message (`session.send`) is a lane task marked as one, so a
client withdraw leaves it; `agent_messages.clear` takes it (nothing
bounced) and `session.clear_queue` takes it and bounces it, as a steer, to
a sender the runtime runs ("Your agent message was cleared from ...'s
queue before delivery: ..."), a failed bounce only logged (review fix:
runtime-daemon-controls `a-bounce-that-fails-leaves-the-queue-clear-answered`). The depth bound resolves per session
(its `rlm_max_depth_state` row, the parent's, `rlmMaxDepth`,
`RLM_MAX_DEPTH`, else 3) and is the bound `rlm-spawn` checks. A create
with no model whose `defaultModel` is unknown starts on the built-in
default and states it as `modelFallbackMessage`. A parent's crash ends its
running children's sessions and its rebuild reopens them from the ledger.
The W5 version 1 migration's edge cases are under W5.

Remains (W9): the gaps named above, and: the kernel's `approaches:` depth
check still reads the fixed bound (3), not the session's; Rust's default
bound is 2 and adapts, the Janet default is 3 and fixed; `agent_messages`'
status leaves out the limit fields (`maxMessageChars` and the rest), and
a pause does not take the agent messages already queued out (Rust's
does); the bounce notice is cut by bytes, not characters, so a multibyte
message past 16 KiB can be cut inside a character; a stop's closing flush
waits for a connection to be drained, so a session still streaming to it
can hold the stop for the full 10 s (Rust flushes what was queued when
the stop came); `session.abort_compaction` reaches only a client's
`session.compact`, not a threshold auto-compaction inside a turn.

### W10 — Terminal UI (pa-tui 128k)
- Full parity (D4): chat view with markdown and code, the editor (history,
  autocomplete, external editor), pickers (model, effort, sessions,
  heartbeats, config), agents view, bash view, context view, crash and
  incident notices, keybindings, clipboard and images, mouse.
- Verifier: tmux user-level tests per screen (as `test-tui-tmux.janet`),
  plus pa-tui's inbound goldens, translated to the Janet wire, replayed
  through the Janet client.

Done, the foundation (branch `port/w10-core`): `src/tui.janet` is the entry
(`tui/run`, the run loop) and documents the extension points at its top;
`src/tui/` holds one module per concern:
- `width` (clusters, wide and zero-width characters, flags and emoji
  modifiers, the clean-up of escape sequences and controls, truncation,
  word wrapping of styled spans), `theme` (role names to SGR), `screen`
  (the screen model; a frame is diffed against what the terminal shows,
  sent in one write inside the synchronized-output bracket, nothing written
  when nothing changed, the cursor re-sent only when it moved; a resize
  repaints, through `tty/on-resize` in `csrc/tty.c`, a SIGWINCH self-pipe).
- `keys` (incremental decoding: CSI and SS3 keys with modifiers, CSI u and
  modifyOtherKeys, Alt prefixes, bracketed paste, SGR mouse wheel),
  `keybindings` (the one table of action ids with pa-tui's ids and
  defaults; `keybindings.json` in the agent dir overrides it, malformed
  entries dropped and named in the chat).
- `editor` (multi-line text in clusters, word motions, the kill ring with
  yank and yank-pop, undo and redo, transpose, history with the draft kept,
  pastes cleaned, a large paste as an atomic `[paste #N +L lines]` marker
  the submit expands), `autocomplete` (slash commands live, paths on Tab),
  `external_editor` ($VISUAL/$EDITOR on an exclusive 0600 temp file,
  Ctrl+G).
- `highlight` (a plain lexer per language family), `markdown` (headings,
  paragraphs, fenced code, nested lists, quotes, rules, tables; bold,
  italic, strike-through, code, links), `chat` (rows from the stream's wire
  events and the attach snapshot's messages, per-entry render cache, the
  scrollback window that keeps its place as rows arrive, long cell results
  cut until Ctrl+O), `status` (the top bar with the spend, the tray with the
  context gauge, `tokens/window %`, the thinking glyph and `model:effort`,
  shrinking in pa-tui's order), `commands` (the one slash-command table),
  `screens` (the one screen registry, a filtered picker, the /help screen),
  `app` (state; keys, events and replies queue effects the run loop
  performs on fibers of their own) and `layout` (the frame).
- A prompt typed before the daemon answers waits and runs once attached;
  `session.snapshot` now carries the session's `thinkingLevel` and `name`.
- The exit event carries the run's counters (scrolls, slash accepts,
  menus opened and searched, external-editor uses).
- Tests: `test/test-tui-render.janet` and `test/test-tui-input.janet`
  (pure), and `test/test-tui-tmux.janet` (a tmux server and agent dir per
  test: the chat, the editor with completions and the external editor,
  scrollback).
- Review (`port/w10-core-review`): the resize pipe's write end is a GC root
  while registered (collected, it closed the fd under the SIGWINCH handler
  and no resize repainted; tmux test `a-resize-repaints-the-frame-at-the-new-size`);
  a run that ends early ends on the stream (`turn_end {stop: "aborted"}`,
  or `{stop: "error", error}` for a failed one, which before left the TUI
  "working" with no reason); `/fork` follows the new session's own stream
  (`app/stream-event`: its events held until its snapshot, then those past
  it folded; the old stream unsubscribed).

Done, the pickers (branch `port/w10-pickers`): one module per screen, each
registering its screen, slash command, keybindings and key actions at load
(`screens/actions`, consulted before the editor):
- `model_picker` (`/model [search]`, Ctrl+L): the catalog from
  `session.model_catalog` grouped as favorites, recent and providers
  (configured first), search ranked stably, Alt+S between the scoped
  models and all, Alt+O sort, Tab actions (set default
  through `settings.set_default_model`, favorite through
  `settings.set_favorite_models`, effort), Alt+M / Shift+Alt+M cycle
  (`session.cycle_model`); `effort_picker` (`/effort [level]`, the model's
  levels from `session.settings`).
- `sessions_picker` (`/resume`): the saved catalog (`sessions.summaries`,
  now with `firstMessage`), this folder or all (Tab), search, resume, fork
  (Ctrl+F), rename in place (Ctrl+R), delete with confirmation (Ctrl+X, the
  daemon's new `session.delete`: stops it, cancels its jobs, drops its
  transcript under its lease).
- `heartbeats_picker` (`/heartbeats`): `schedules.list`'s heartbeats,
  details, pause, resume and stop (`session.manage_heartbeat`).
- `settings_menu` (`/settings`): General, Models and Agents tabs over
  `session.settings`, the switches (`session.set_auto_compaction`,
  `.set_auto_retry`, `.set_steering_mode`, `.set_follow_up_mode`,
  `.set_transport`, `.set_effort`) and the daemon's new `session.set_setting`
  for the menu's own settings keys (compaction threshold and strategy, tree
  filter, refinements, web search provider, quiet startup).
- `tree_selector` (`/tree`, `/fork`): the transcript tree from the new
  `session.tree` (the active path marked, labels, the tree filter modes and
  their keys), `session.navigate_tree` (aborts a running turn, moves the
  leaf, the left prompt back in the editor), and the fork selector over
  `session.fork_messages` into `session.fork {entryId}`; the old whole-session
  copy is `/clone`. The attach snapshot follows the open session's leaf.
- Telemetry: the model, effort, resume, tree and fork feature counters on
  `tui exit`, `tui model picker closed` and `tui resume picker closed`.
- Tests: `test/test-tui-pickers.janet` (pure: rows, grouping, keys,
  rendering), `test/test-picker-commands.janet` (the daemon methods), and
  `test/test-tui-pickers-tmux.janet` (one tmux test per screen, helper
  `test/tui_tmux.janet`).

Review of the pickers (branch `port/w10-pickers-review`): `session.fork_messages`
saves an open session's new messages first, so a running turn's prompt is
listed (`the-fork-list-holds-an-open-sessions-unsaved-prompt`); a kept
change of the compaction threshold, the harness refinements or the web
search provider in `/settings` sends its adoption event (`autocompact
threshold changed`, `harness refinements changed`, `web search provider
changed`, as pa-cli's settings client does); the model list writes a
1,048,576-token window as 1M and an unknown one as — (pa-tui
`context_cell`); the fork tmux test waits for the selector's list rather
than its loading title (it raced the answer in a full run); the Alt+M / Shift+Alt+M cycle
keys are tested; the screens' single-use helpers are folded into their
callers. Found and left: the `/settings` rows for quiet startup, the
compaction strategy, the harness refinements and the web search provider
write `settings.json`, but nothing in the Janet port reads those settings
yet, so their "for the next session" / "at the next start" hints hold only
for a Rust release sharing the file; `session.delete` drops the session's record and
transcript only: its other records (lane tasks, sub-agent rows and their
sessions, event subscriptions, the trace outbox) stay in the store.

Done, the views (branch `port/w10-views`), each a module of `src/tui/` that
registers its screen, command and keys as it loads (the app imports them):
- `todo_panel` (the todo tray docked above the editor: glyphs, phases,
  struck-through closed items, the fold around the current item with
  `app.todos.toggle` Alt+T, pa-tui's shrink order; a finished list leaves
  as the next prompt starts), `question` (the `ask` panel: numbered
  choices, several with Space, `Other…` to a text field, digits, Esc
  declines; the TUI attaches with `userQuestions`, so an `ask` waits for
  it), `side_question` (`/btw`, following `agent/<id>/side_question`, Esc
  stops and closes), `bash_card` (`!cmd` and `!!cmd` as cards, live and
  replayed from `bashExecution` rows), `bash_view` (`/bash`: the kernel's
  jobs and the persistent shells, their output tails, `k` stops one),
  `context_view` (`/context`, Alt+X: the tray's reading at once, then the
  breakdown by category, auto-compaction, context edits; `c` compacts),
  `agents_view` (`/agents`, Alt+A: the family tree from `runtime/roster`,
  the selected agent's `runtime/traffic`, `c` cancels a child, `p` pauses
  or resumes agent messages).
- Shared extension points they use: `screens/call` (a screen's daemon call;
  a tag `{:screen name}` answers that screen's `:reply`), `screens/named`
  and `screens/close-named`; the app follows the views' topics once
  attached (subscribes, `session.attach {userQuestions: true}`).
- Daemon methods the views needed: `session.bash`/`session.abort_bash`
  (`src/runtime/user_bash.janet`: one command per session on a shell
  process, `bash_start`/`bash_end` on the stream, its `bashExecution` row
  saved and in the context unless `excludeFromContext`, steered into a
  running turn; a stopped session kills it), `agent_messages`,
  `agent_messages.pause`/`.resume` (`session.send` refused with "Agent
  messaging is paused") and `session.cancel_child`
  (`src/runtime/agent_controls.janet`), `session.context_breakdown`
  (`src/runtime/context_breakdown.janet`).
- Fix: a session scope's environment names are strings even when it came
  over the wire (JSON decodes keyword keys), so a TUI launch's
  `PRIME_AGENT_FAUX_CHILD_SCRIPT` (and every `scope-getenv`) reads it.
- Tests: `test/test-tui-views.janet` (pure), `test/test-view-methods.janet`
  (the daemon methods), `test/test-tui-views-tmux.janet` (a tmux server per
  test: todo tray and question, `/btw` and `!`, bash and context views,
  agents view with a cancelled child).
- Review (`port/w10-views-review`): a session stopped while its `!`
  command runs no longer appends the killed command's row (its lifetime
  has ended); a command that fails to run (not an abort) is no longer
  reported as cancelled: it ends with exitCode null, the error as its
  output, and a log line, and its card says "failed to run"; Ctrl+C
  (`app.clear`) stops a running `!` command (`session.abort_bash`, which
  nothing in the TUI called); a free-text question's hint says Esc
  declines; a fork detaches the session left behind (its questions no
  longer wait on this client) and closes its question panel. Tested: a `!`
  command during a turn is steered into it.
Done, notices and input chrome (branch `port/w10-chrome`), each concern its
own module under `src/tui/`:
- `notices`: pa-tui's crash rows for `session_crashed`/`recovered`/`failed`
  (the runtime's stream events now carry `kind`, `message` and `failures`),
  each reported as `tui crash notice` by kind; the keeper's death record on
  the daemon's welcome (`lastDeath`) shown by a window that opens within 24 h
  of it (`daemon_death`); the first-run row when the session's model has no
  credential stored or in the environment (checked by the composition root
  on the connecting fiber, after first paint, never refreshing a sign-in);
  the shut-down text printed when the daemon's connection goes away.
- `keybindings`: the Rust defaults' Super keys; a user binding takes a
  default key from an action on its own surface (the takeover, `:takeovers`
  on the keymap), named in one launch row and in /keys, reported as `tui
  keybinding takeovers`. `shortcuts`: the `?` overview (groups of the
  effective keys, two columns on a wide pane, a typed key closes it and
  starts the message; `tui shortcut overlay opened`) and `/keys` (alias
  `/hotkeys`): every action, its keys or "(unbound)", and what was taken.
- `clipboard`: `/copy` sends the last reply as an OSC 52 request (cap
  100,000 encoded bytes) on the next frame's write (the run loop's
  `[:terminal bytes]` effect); a command's `{:local f}` runs `f` on the app.
- `attention`: `terminal.notifyOnTurnEnd` (bell or OSC 9 notification) for
  a turn end or a question while the terminal reports it is unfocused
  (focus reports ?1004 asked only then; `{:focus bool}` keys); a kernel
  `notify` pings (OSC 9 with `terminal.showTerminalProgress`, else the
  bell); `tui unfocused signal`.
- `mouse`: SGR reports with modifiers, drags and motion; a plain click (press
  and release on one row, no drag) expands or collapses an eval card, puts
  the caret under it in the editor (`editor/place`), or outside an open
  screen closes it; `terminal.fullscreenMouse` decides whether the mouse is
  asked for (?1002 and ?1006). `tui blocks toggled` at exit.
- `images`: an `attach-image` result's images ride the live `result` event;
  under `terminal.showImages` the kitty (PNG) or iTerm2 protocol draws them
  over rows the chat reserves (placements collected by the layout, drawn by
  the run loop after the cells, kitty transmitting once by id), detected
  from the environment (never under a multiplexer;
  `PRIME_AGENT_IMAGE_PROTOCOL` pins it); else, and for the snapshot's elided
  images, a `[image <mime> <w>×<h>]` placeholder. `tui inline images
  rendered` at exit.
- Tests: `test/test-tui-chrome.janet` (pure) and
  `test/test-tui-chrome-tmux.janet` (tmux's buffer receiving /copy, the
  overview, /keys and a takeover, the bell of an unfocused window, a click
  on a card, an image's placeholder, a daemon death's notice), on the shared
  launcher `test/tui_tmux.janet`.

Chrome review (branch `port/w10-chrome-review`): a daemon client's event
channel now closes with its connection (`daemon/connect`), so a window whose
daemon shut down leaves and prints the shut-down text (before, it stayed up
on a dead connection; `a-window-whose-daemon-shuts-down-leaves-saying-so`);
only the user ping (`agent-send to: "user"`, a `notify` event marked `ping`
by the engine) raises the attention signal, not a budget warning or a
model-prompt error; single-use helpers in `mouse`, `notices`, `clipboard`
and `images` folded into their callers.

Done, the remaining items (branch `port/w10-rest`), each concern its own
module under `src/tui/` where it is new:
- `reconnect`: a window whose daemon connection ends without an announced
  stop (`system/closing`) keeps its state and recovers: "the daemon
  connection closed — reconnecting…" (the rule reads `reconnecting…`),
  `daemon/connect` polled with a backoff doubling from 1 s to 10 s for at
  most 600 s, a daemon started once when none answers and no keeper owns the
  agent dir (the keeper's restart is waited for), then `session.open`, the
  stream, the snapshot and `app/reattach`: the chat rebuilt, the banner
  (`Daemon reconnected`, or `Daemon restarted (vX) - reconnected` with a
  newer-version warning), the daemon's death row and the crash the reattach
  finds on its session (`lastCrash` within 15 min: "Session interrupted by
  a daemon restart: …", `tui crash notice` kind `session_last_crash`), the
  stored fault topics replayed after the last stored event the window saw,
  and what was typed meanwhile sent. Past the window it quits with
  `daemon_reconnect_failed`.
- The open question rides the attach's answer (`session.attach` returns
  `{openQuestion question}`; `question_open` carries `default`, `timeout`
  and `expiresAt`), so a (re)attached window shows it; a timed question
  counts down ("Continues with <default> in Ns", a 1 s tick while open).
- Ctrl+Z (`app.suspend`) leaves the terminal modes, restores the tty and
  stops the process group through `src/kernel/processes.janet`; `fg`
  re-enters raw mode and repaints whole (`tui_suspend_count`).
- `@` mentions (`autocomplete`): a word starting with `@` lists the
  folder's files, fuzzy-ranked as pa-tui's `fuzzy.rs` (consecutive and
  word-start bonuses), scoped to the folder the query names; the index is
  built once per launch off the paint path (`ev/thread`, `.git` and
  `node_modules` pruned, capped at 50,000 entries); a folder pick lists it
  (`tui_mention_pill_count`).
- `queue_strip` (the steers and follow-ups waiting behind the running turn,
  `⌎ Steering:`/`⌎ Follow-up:`, four rows then `+N more queued`), Alt+Enter
  (`app.message.followUp`) queues a follow-up, `prompt_stash` (Ctrl+S
  stashes the draft, the next submit brings it back; `tui_prompt_stash_count`)
  and `history_search` (Ctrl+R: a picker over the prompt history, newest
  first, matching every typed word).
- `bash_output`: a running `!` command's output streams on the session's
  stream (`src/shell.janet` `run :on-output`; at most 1 MiB streamed), the
  card keeps a 64 KiB tail, and a cancelled command keeps what it printed.
- Selection: Shift+arrows, word and line selections and select-all in the
  editor (`editor/selection`, painted in the `selected` role; typing, a
  newline or a deletion replaces it, one undo step); Ctrl+Shift+C / Ctrl+X
  copy and cut (a cut goes on the kill ring for Ctrl+Y), Ctrl+C copies
  a selection before it clears; a press-drag-release in the chat selects its
  text, highlighted until the next press, and the release copies it over
  OSC 52 (`tui_selection_count`).
- Tree folding and labels (`tree_selector`): Ctrl+Left folds a root or a
  branch point's child (⊟/⊞ in its connector) or climbs to its segment's
  start, Ctrl+Right unfolds or goes down to the next branch point; Shift+L
  edits the selected entry's label (the daemon's new `session.label`, a
  `label` entry under the leaf; a blank label removes it), Shift+T shows the
  label times (`session.tree` nodes carry `labelTime`).
- Theme files (`theme`): the `theme` setting names a built-in (prime, the
  default; dark; light: the product's theme files) or `<agent dir>/themes/
  <name>.json`; vars and colors resolve to 24-bit SGR, or to the 256-color
  cube on a limited terminal (pa-tui's `detect_color_mode` and
  `rgb_to_256`); an unknown or broken one falls back to prime. The file is
  read before the first paint; `/settings` has the Theme row, which saves the
  setting (`session.set_setting "theme"`, `session.settings` answers it) and
  repaints at once.
- pa-tui's inbound goldens: `test/test-tui-goldens.janet` translates each of
  the five recorded streams (`crates/pa-tui/tests/goldens/inbound/`) to the
  Janet wire and replays it through the app; the frame holds the
  conversation pa-tui's frame shows and matches the committed Janet frame
  (`test/goldens/tui-inbound/`, BLESS=1). Found: a cell card glued printed
  output to its value ("4242"); the value now starts its own line.
- Tests: `test/test-tui-rest.janet` (pure) and `test/test-tui-rest-tmux.janet`
  (a window reattaching after its daemon is SIGKILLed, `@` search, the strip
  with the stash and history search, a streaming `!` command, selection and
  a drag copied into tmux's buffer, a saved label and a folded root, a theme
  switch seen in the pane's colors, Ctrl+Z and `fg`), with
  `test/test-picker-commands.janet` (`session.label`) and
  `test/test-tui-goldens.janet`.

Remains (W10): a session revived by the restarted daemon has
Done, the question forms and the remaining views (branch `port/ask-views`):
- The kernel's `ask` takes a list of questions built with `question` and
  `choice` (`src/user_questions.janet`, `src/question_form.janet`; the hub
  checks the replies, keeps drafts and answers an interruption), with the
  api-help session topic and the prompt guard updated; the question panel
  walks a form: one question at a time, decks, notes, drafts.
- Agents view: the saved-session catalog (`sessions.summaries`) beside the
  family tree, this folder or all (Tab), typed search, drilling into a
  family row and back (Right/Left), Enter opens (resumes) a session, Space
  replies (a saved one is opened first; `/name x` renames, `/kill` stops),
  Ctrl+R renames, Ctrl+X cancels a child or deletes a saved session after a
  y/n, Alt+P pauses agent messages.
- `/btw`: follow-ups carry the thread's earlier answers
  (`previousTurns`), and `!cmd` runs in the pane as a transient
  `session.bash` (`transient`, `runId`: no row, no context, no steer; its
  events carry `transient`).
- Context view: the prompt cache (read, write, fresh, hit rate, the last
  request's), the compaction history (count, the last one's tokens and
  age) and the sub-agent rows (context, spend, status) from
  `session.context_breakdown`; transcripts now keep an assistant message's
  cache tokens.
- Bash view: the detail loads the tail lazily (50 lines, doubled as it
  scrolls past the top, up to 200), a late answer of an earlier open dropped.
- Model picker: filter chips (provider, billing, capability, context;
  Alt+1..4) and a details view (API, context, input, effort, price,
  billing, the provider's accounts); `session.model_catalog` names each
  model's API, price and billing and the accounts from
  `auth-accounts.json`.
- `fork {entryId}` replaces the session under its id
  (`session.fork_entry`, `session/fork-in-place`), its transcript before
  kept as a saved session.
- Tree moves: Enter asks what to restore (code and conversation, the
  conversation only, the code only) and whether to summarize the branch
  left (none, a summary, one with a typed focus). `session.navigate_tree`
  takes `summarize`, `customInstructions`, `restoreFiles` and `filesOnly`:
  the summary (`src/branch_summary.janet`, pa-core's prompt and preamble)
  is a `branch_summary` entry under the new leaf, billed to the session;
  the files go back over the checkpoint index (`src/checkpoints.janet`
  `note-entry`/`rewind`: each turn's first entry is noted with the
  workspace before it and its new leaf with the workspace it settled to;
  paths changed outside the session are left alone and named), told in a
  chat notice.
- Tests: `test/test-tui-views.janet`, `test/test-view-methods.janet`,
  `test/test-tui-pickers.janet`, `test/test-picker-commands.janet`, and
  tmux in `test/test-tui-views-tmux.janet` (a form, agents rename and
  reply, `/btw` follow-up and `!`) and `test/test-tui-pickers-tmux.janet`
  (a tree move with a summary).

Remains (W10): an announced stop (`system/closing`, a deliberate
shutdown or an update) still leaves the window at once, where pa-tui waits
up to 60 s for the successor; a session revived by the restarted daemon has
no faux script (W9: the script is not kept), so the reconnect test sends a
`!` command rather than a prompt; the keybinding ids of screens not yet
ported. Pickers: recent models recorded only by a cycle or a default;
settings rows beyond those the daemon reads. Views: the checkpoint index
notes a turn's first entry by its position, so a compaction inside the
turn leaves that entry unnoted (its leaf still is).

Done, the TUI and CLI remainders (branch `port/r8-ui`):
- Images: `src/std/inflate.janet` (DEFLATE and zlib, bounded output) and
  `src/std/png.janet` (every colour type and depth, PLTE, tRNS, Adam7;
  16384 px a side, 64 MiB decoded at most) decode a PNG in Janet;
  `src/tui/raster.janet` resamples it (alpha-weighted box filter) to
  half-block cells (`▀`/`▄`, 24-bit or the 256-colour cube) or to sixel
  (exact palette up to 256 colours, else median cut with Floyd–Steinberg;
  output byte-identical to pa-tui's encoder on the shared cases).
  `images/protocol` picks kitty, iTerm2, sixel or half-block as pa-tui's
  `select_protocol` (tmux, screen and zellij half-block;
  `PRIME_AGENT_IMAGE_PROTOCOL` overrides); the terminal's pixel cell size
  comes from `TIOCGWINSZ` (`csrc/tty.c` `cell-pixels`) or a `CSI 16 t`
  reply, and sixel without one falls back to half-block. Decoding runs on
  `ev/thread` after the paint that wants it; a PNG that does not decode
  keeps its placeholder.
- Clipboard: a copy goes to the machine's clipboard program first
  (`pbcopy`, `termux-clipboard-set`, `wl-copy`, `xclip`, `xsel`; none over
  SSH when OSC 52 can carry it), off the paint path with a 5 s bound, and
  falls back to OSC 52 (`src/tui/clipboard.janet`).
- Click targets: a picker's rows take clicks (`screens` `:click`), and the
  tray's model and thinking level open their pickers (counted for `tui
  toolbar pickers used`, sent at exit beside `tui rewinds used`, which
  counts the tree's rewind choices).
- Effort: the picker and `/effort` offer the standard levels a model does
  not list ("Not listed for this model; sent as asked"); the daemon's
  `session.set_effort {unlisted: true}` applies one and lists it in
  `availableThinkingLevels` until a rebuild.
- Tree moves: `session.navigate_tree` takes `label` (on the summary entry,
  else the target) and `replaceInstructions` (the custom instructions
  replace the summary prompt); `session.abort_branch_summary` cancels a
  running summary (the move answers `{cancelled, aborted}` and moves
  nothing); Esc in the TUI aborts it ("Branch summarization cancelled").
- `session.fork_entry` keeps the session's lease held from the close to
  the reopen (`session/close :keep-lease`, `session/open` `:lease`), and a
  rewrite that fails opens the session again as it was.
- The `@` index leaves out what `.gitignore`, `.ignore` and `.fdignore`
  ignore, in each directory and in the repository's directories above the
  folder.
- `/context all` lists every sub-agent (the window lists eight and counts
  the rest, "N more · /context all lists every agent").
- Agents view: a `?` query also searches the conversations (the daemon's
  `sessions.search_text`, `[{:id :count}]`; the newest query's answer
  lands, a row found there shows `N matches`, counted once as
  `tui_agents_action_count`); Ctrl+N starts a session in the window's
  folder on its model and follows it.
- Settings: Enter on the theme row opens the theme list, where moving
  previews each theme live, Enter keeps it and Esc restores.
- Delete: `session.delete` removes a session file left at its locator (an
  imported JSONL) as pa-core's stores do: a link alone, else to the trash
  by the `trash` program, else unlinked (`{trash}` in the answer; the
  agents view says "moved to the trash").
- `/usage`: Tab opens the details view (each card's age, the spend per
  model over 30 days with its all-time cost and billing, the spend per
  day); a reset reads with its local clock (`resets 14:30 (in 2h 13m)`,
  the weekday within a week, else the date; dropped first when narrow);
  `tui usage page closed` is sent when the page closes.
- Selection: a chat selection keeps its ends in the content; a drag past
  the window's top or bottom scrolls the chat a row per report, and the
  copy takes the rows scrolled out of the window.
- Tests: `test/test-tui-images.janet` (inflate, PNG, half-block, sixel,
  protocols), with additions to `test-tui-chrome(-tmux)`,
  `test-tui-pickers(-tmux)`, `test-tui-views`, `test-tui-rest(-tmux)`,
  `test-picker-commands`, `test-switch-commands`, `test-cli-commands` and
  `test-cli-launch`.

Remains (port/r8-ui; the login flow, the account pick, the scoped Ctrl+N,
the debounce, `@` images and the pacing rows were closed in
port/r9-ui-release, see W13): the agents view's program rows (Ctrl+O: the
spawn cell's code; the Janet ledger records none, as the Rust runtime
daemon's writes none either); no selection inside screens; the agents
view's `?` search reads stored transcripts only (an open session's unsaved
prompt is not searched).

Review (branch `port/r8-ui-review`): the PNG decoder was checked against
52 generated images (every colour type and depth, both interlace modes,
tRNS, random filters, split IDAT) and 3000 corrupted ones (each an error,
none slow); a clipboard program killed at its 5 s deadline raised "cannot
wait twice on a process" (ending the TUI), now its wait runs on a fiber of
its own (`clipboard/pipe-to` `:timeout`, regression in
`test-tui-chrome`); `test-picker-commands` ran its sessions in the test's
whole temporary tree, so their workspace checkpoints copied the other
tests' agent dirs (1-2 GB a run, never removed: the disk filled), and the
TUI chrome and rest tests left their trees; `status`, `doctor` and
`shutdown --force` with a `--daemon-socket` that has no files reported
(and force-killed) the agent dir's daemon by its lease, though it served
another endpoint (regression in `test-cli-commands`). Remains: the
single-use private helpers `autocomplete` `ancestor-sets` and
`usage_view` `detail-spend-rows`; `tui inline images rendered` counts a
half-block image once per width it was decoded at.

Done (branch `port/r10-ui-release`): the two single-use helpers folded into
their callers; an image decoded at two widths counts once on `tui inline
images rendered` (tmux regression in `test-tui-chrome-tmux`, 2 without
it); F2 (`app.model.cycleRecent`) walks the recent models as pa-tui's
`RecentCycle` (`tui model recent used`: cycle, empty cycle, recent pick);
Alt+PageUp/PageDown jump between the transcript's prompts (`tui transcript
navigation`, `follow_new_output`); Home/End (`tui.select.top/bottom`) in
the pickers; a click on the tray's context gauge opens the context view;
`tui context window closed`, `tui first frames` (`prepainted` always
false: the Janet TUI paints no frame before its attach) and `tui mouse
selection` are sent; the conversation search saves an open session's new
messages first (regression in `test-picker-commands`); the /mcp page, the
/login list, /autonomous and /traces run in a real terminal
(`test-tui-views-tmux`). pa-tui's five inbound goldens were already all
translated; Rust has no others.
Remains: the screens not ported, and their keybinding ids and events:
the transcript search (`app.transcript.search*`, `tui transcript
search`), the session changes view (`app.changes.*`, `tui session
changes`), image paste (`app.clipboard.pasteImage`, `tui image paste`),
the agents view's expand/program/traffic keys, message reordering
(`app.message.*`), `app.modal.back/open`, `app.session.new`,
`app.interrupt`, `app.clipboard.copyLoginUrl`, `tui.input.copy`, the
editor's paragraph and page motions; the mouse's word and line gestures;
`tui ipython bash rendered`.
Review (branch `port/r10-ui-release-review`): `tui mouse selection` was
sent on every copied drag; it is now sent once per kind in a run, as
pa-tui's `selection_kinds_reported` (regression in `test-tui-rest`).

Done (branch `port/r11-ui-release`): the screens and keys listed above.
- The transcript search (`src/tui/transcript_search.janet`): Alt+/ opens a
  bar over the chat, Down/Up (Ctrl+N/P) step through the matches (`k of N`,
  every match lit, the current one reversed), a match in a collapsed cell
  opens it, Enter keeps the place and Esc goes back; `tui transcript
  search` once per run.
- The session changes panel (`src/tui/changes_view.janet`, `/diff`,
  Alt+G): the files this turn or the whole session changed (`t`), each
  file's diff (Right/Enter, Left back), `a` attaches the diff to the
  prompt; the daemon's `session.changes {scope path}` reads the workspace
  checkpoints (`checkpoints/changes`: the turn's "before" commit or the
  session's first, `git diff --numstat` against the worktree, a diff capped
  at 512 KiB). pa-tui's panel reads per-cell diffs and carries test and
  build evidence; this one reads the checkpoints and has none.
- Image paste (`src/tui/image_paste.janet`): Ctrl+V reads the clipboard's
  image (wl-paste, else xclip) on a thread, a pasted image file path
  attaches the file; each is an `[image #N]` marker whose image rides the
  prompt while the marker stays (20 MB each; past 64 MiB held, the oldest
  images no marker in the editor or its history names are dropped, as
  pa-tui's `remember_pasted_image`); `tui image paste`, and
  `tui_image_paste_count` for an attached one only.
- The queued messages (`src/tui/queue_browse.janet`): Alt+Up/Down browse
  them in the strip, Ctrl+Alt+Up/Down reorder, Enter replaces the browsed
  one (empty deletes it, Alt+Enter re-queues it as a follow-up), through
  the daemon's `session.mutate_queued_message`; a queue that changed
  meanwhile keeps the edit in the editor; `tui_queue_edit_count`.
- The agents view: Alt+Right folds a parent's sub-agents, Ctrl+O shows the
  code of the cells that spawned them (the ledger rows now record the
  spawning cell's first 4 KiB as `spawnCode`), `m` hides the scoped
  view's traffic (shown by default, unlike pa-tui's).
- `app.modal.back/open` (Left/Right in the pickers and list views),
  `app.session.new` and `/new [--name n] [-- prompt]` (pa-tui's parse and
  texts), `/clear`, `app.interrupt` (unbound by default), `tui.input.copy`
  (Ctrl+C copies a selection, else clears), `app.clipboard.copyLoginUrl`
  (Alt+C on the OAuth screen), the editor's paragraph (Ctrl+Up/Down,
  selections with Shift), page (PageUp/PageDown when rebound away from the
  chat, which keeps them by default) and jump (Ctrl+], Ctrl+Alt+]) motions.
- The mouse: a double press selects the word (paths and identifiers
  whole), a triple the row (`tui mouse selection` kinds `word`, `line`).
- A cell of mostly `bash` calls is titled by its first command (`▸ bash
  cmd +N more`) and reports `tui ipython bash rendered`.
- `tui first frames` `prepainted`: each attach records its tray in
  `<agent dir>/tui-prepaint.json`, and a launch that names no model shows
  it (dim) in its first frames.
- The flaky `a-follow-up-waits-in-the-strip-and-stash-and-history-search-recall-drafts`
  typed on before the /usage page had closed (the editor shows under it):
  it now waits for the page to go.
- Tests: `test-tui-more-keys`, `test-tui-transcript-search`,
  `test-tui-changes`, `test-tui-image-paste`, `test-tui-prepaint`,
  `test-tui-screens-tmux` (search, queue browse, the changes panel, /new,
  an empty clipboard), with additions to `test-tui-views`,
  `test-tui-rest`, `test-tui-render`, `test-picker-commands`,
  `test-subagents` and `test-tui-chrome-tmux`. pa-tui has no inbound
  goldens for these screens (its five are all translated).
Remains: the changes panel's per-cell diffs and test evidence; selection
inside screens (the transcript search reports `history: complete`, as the
attach loads every row).
Still open after `port/r12-ui-release`: both of the above. The per-cell
diffs and the evidence are pa-tui's ledger over each `eval` result's
`details.diffs` and `details.bashCommands` (pa-core `kernel_cell.rs`); the
Janet engine's cell results carry neither yet (W4's to add), so the panel
keeps reading the turn's files from the workspace checkpoints, and `tui
session changes` reports `untested` 0.
Done (branch `port/r13-context-ui`):
- Per-cell diffs: a cell's result carries `details.diffs` (each
  `fs-write`/`fs-edit` as its numbered rows, `src/cell_diff.janet`, pa-core
  `kernel_cell/diff`: jsdiff's `diffLines`, four lines of context, 4,000
  rows an edit and 8,000 a cell, a cut row counting the changed lines left
  out) and `details.bashCommands` `{first count lines}` (the scheduler's
  `record-diff`/`record-bash`), on the wire and on the transcript's
  `toolResult` row (with the printed value, `result`), so an attach reads
  them too.
- The changes panel folds them (`src/tui/changes_ledger.janet`, pa-tui
  `session_changes/ledger.rs`): each file's added and removed rows and
  edits, its evidence (the latest test after its last edit, else the
  latest build: a cell's `[tests: …]` line, a cell whose one `bash`
  command is a check and whose value is its result, the user's `!`
  command; `check-kind` as pa-tui's) shown as `tests ran after ✓`,
  `built after ✓`, `no test after` (the edits column drops, then the
  labels shorten, on a narrow pane); a file's diff view shows its cells'
  diffs in order; `a` attaches them (`path: N edits, +A -R` and a diff
  fence). The panel reads the chat it holds, never the daemon (the
  daemon's `session.changes` over the checkpoints stays for its callers).
  `tui session changes` reports `untested`.
- The masked paste prompt (`/mcp paste <name>`, pa-cli `mcp_login`
  `paste_inner`): the daemon's `session.mcp_paste_prompt` names what to
  paste (`mcp_credential_field_prompt_label`, "Paste the GitHub personal
  access token for github:"); what is typed or pasted shows as `•` per
  character, stays out of the editor and its history, Enter saves it with
  `session.mcp_paste_token` (the outcome's notice), Esc or an empty Enter
  cancels. tmux test: the secret is never on screen and is in no file but
  `auth.json`.
- Selection inside screens: a press on an open screen's text starts a frame
  selection over its rows (pa-tui `selection.rs` `SelectionMode::Frame`):
  each row selects within its visible text, the drag's end clamps into it,
  the release copies it; a press and release spanning nothing stays the
  screen's click.
- Tests: `test-cell-diff` (pa-core's two diff tests through a real kernel,
  the bash summary), `test-tui-changes` (rewritten over the ledger),
  `test-tui-screens-tmux` (the panel on a cell's write, `no test after`),
  `test-tui-views-tmux` (the masked paste), `test-tui-rest` (a screen's
  selection).
Remains: a `[bash-done]` notice's command as a check (pa-tui reads its
background-completion row; the Janet kernel prints the notice into the
next cell's output, which the ledger does not parse); the cell card does
not draw its diffs (pa-tui's card shows them under the code). Found while
running the suite, not caused by this branch:
`test-tui-chrome-tmux` `a-png-under-tmux-is-drawn-in-half-blocks` fails
often because its daemon aborts as it starts the session, before the turn
("corrupted double-linked list", signal 6, recorded in
`daemon-deaths.jsonl`). That test is the only one in the file with
telemetry on and an unreachable `catalogUrl`. The base commit's `src` aborts
the same way when run from the same checkout. In copies of the tree
elsewhere it passed in most runs, but it also failed once in a full-suite
run from such a copy. A native shim on a daemon thread (tls, fs) is the
likely place; not located yet.
Review (`port/r13-context-ui-review`): the panel folds only the chat it
holds, which an attach fills with the snapshot's newest page; as pa-tui's
`LoadedHistory::Partial`, a whole-session scope (or a turn whose prompt is
not loaded) then says "from loaded history" (`hasMore` on the snapshot).
The half-block test's abort reproduced once more in this worktree (the
same test passed when its steps were run from a script outside `test/`);
still not located.
Found by the same review's suite runs: the workspace checkpoints
recorded any working directory, so a session in `/tmp` (test-session-files'
imported Rust session) copied all of `/tmp` into a shadow repository and
filled the disk; the store now refuses the root, a top-level directory, the
temp directory, the home directory and its parent, as pa-core's
`CheckpointStore::open` does.
Done (`port/r14-context-ui`): a `[bash-done pid:N exit:M]` notice in a
cell's output, with its `Command: "<json>"` line, is a check of that
command at the cell (pa-tui reads the background-completion row), and the
evidence for the edits before it (`changes_ledger` `notice-checks`). The
cell card draws its diffs as pa-tui's `tool_card/ipython/diffs.rs`: one
`▸ path +N -M` line per file under the code, expanded by the diffs level
(`▾`) to numbered rows (` 12 + text`, a ` ⋮` between a file's edits, the
trailing whitespace marked `·`, `→`, `␍`) in the theme's
`toolDiffAdded`/`Removed`/`Context` colors (`src/tui/cell_diffs.janet`);
`subagent_roster.frame.txt` was re-blessed for the summary line. Remains:
the rows have no background tint or syntax highlighting, and a click on a
summary line does not expand it (pa-tui's does).
Split (round 15): W10's open items, in the order the sections above give
them, were (1) an announced stop's 60 s wait for the successor, (2) the
keybinding ids of unported screens, (3) the recent models, (4) the settings
rows beyond those the daemon reads, (5) the checkpoint index against
compaction, (6) the diff rows' tint and syntax, (7) a click on a diff
summary line. `port/r15-tui-screens-a` took (1)-(4), `port/r15-tui-screens-b`
(5)-(7) and W12's open TUI events.
Done (branch `port/r15-tui-screens-b`):
- (5) was already closed (the checkpoint index survives a compaction since
  commit ac816c4); nothing left.
- (6) The cell card's diff rows (`src/tui/cell_diffs.janet`) are pa-tui's
  `diffs.rs`: each row on its tone's background (`toolDiffAddedBg`,
  `toolDiffRemovedBg`, `toolPanelBg`; theme roles `:diff-added-bg`,
  `:diff-removed-bg`, `:tool-panel-bg`), padded to the pane's width, its
  text highlighted by the file's language (`highlight`, by extension) under
  that background; on a terminal without truecolor the rows keep the panel
  background and their tone's flat color, as pa-tui's 256-color fallback.
  A style may be a tuple of roles (`theme/style` joins them).
- (7) A click on a cell's `▸ path +N -M` line (a zero-width `:fold-diffs`
  mark on the line) toggles that cell's diffs against the diffs level
  (`chat/toggle-diffs`); Ctrl+O resets every toggled card and diff block.
  `tui blocks toggled` carries `diff_toggle_count`.
- The live line (`src/tui/loader.janet`, pa-tui `WorkingState`/
  `render_loader`), which the Janet TUI did not have: under the chat while a
  run works, a spinner, `Waiting on the model · 4s` (`· quiet Ns` once the
  stream has been silent 3 s), `Running <cell title>` with its timer while a
  cell runs, `↓ N tokens` while text streams, and the `Esc stop` chip; a
  finished run leaves pa-tui's dim summary row in the chat (`Worked for 12s
  · 2 tool calls · 1.2k tokens · 40% cached`). The four inbound goldens that
  end a run were re-blessed for that row.
- The queue strip's first row names the key that dispatches it now
  (`— Ctrl+C dispatches now`, `app.input.clear`) while a run works.
- W12's TUI events, counted in `tui exit` as pa-tui's: `tui_stall_shown_count`,
  `tui_live_tool_timer_count`, `feature_summary_completed_count`,
  `tui_bash_shortcut_count` (the editor's and the `/btw` pane's `!`),
  `tui_bash_bang_count` (a `!` command that ran), `tui_queue_dispatch_count`,
  `tui_scoped_models_count` (the picker's scope toggle and cycle),
  `feature_rewind_completed_count`/`_failed_count` (the tree's rewind).
- Tests: `test-tui-live` (the elapsed text, the live line and summary with
  their counters, the tinted and highlighted rows in both color modes, the
  click and the reset, the shortcut, dispatch, scope and rewind counters),
  `test-tui-live-tmux` (a stalled stream shows `quiet`, then the summary;
  a click on a diff summary opens tinted rows; each checks `tui exit`'s
  counters in the telemetry mirror), `test-tui-input`'s exit counters.
- Review (`port/r15-tui-screens-b-review`): a model cycle counted on the
  key, before its answer; it now counts once the answer moved the model, as
  pa-tui's does (a refused cycle counts nothing). The tmux diff click also
  checks the exit's `tui blocks toggled` (`diff_toggle_count` 1).
Remains (W10): `/logout` (pa-tui's `Log out` selector over the providers
with a credential, `feature_logout_*`; `prime-agent logout` exists), and
pa-tui's slash commands with no Janet screen (`/changelog`, `/export`,
`/share`, `/import`, `/logs`, `/plugins`, `/profile`, `/reload`,
`/rlm-max-depth`, `/session`, `/switch`, `/system-prompt`, `/telemetry`,
`/tier`, `/name`); the activity dock (subagents, heartbeats, shells, goal;
`tui_activity_open_count`); the kitty keyboard protocol and the
modifyOtherKeys fallback (`tui_enhanced_keys_kitty`/`_modify_other_keys`;
the decoder reads both, the TUI enables neither); OSC 8 hyperlinks
(`tui_hyperlinks_enabled`).

r15 split (two branches from the same base): the pa-tui client commands
with no Janet screen, in the order pa-tui's `session_ui/commands.rs`
dispatches them: `/list`, `/switch`, `/exit`, `/logout`, `/profile`,
`/import`, `/telemetry`, `/plugins`, `/export`, `/share`, `/session` (the
first half, `port/r15-tui-screens-a`); `/context tree`, `/system-prompt`,
`/logs`, `/changelog`, `/hotkeys` as a document, `/name`, `/fast`, `/tier`,
`/rlm-max-depth`, `/speed`, `/reload`, `/better` (the second half). Every
keybinding id of pa-tui's keymap was already in the Janet table.
Done (`port/r15-tui-screens-a`), the first half:
- The read-only info panel (`src/tui/info_panel.janet`, pa-tui
  `info_panel.rs`): rows of spans wrapped behind a one-column margin, a
  rule, the title, a window with `(k/N)`, Up/Down, PageUp/PageDown,
  Home/End; Esc, Left, the clear key and Ctrl+C close it.
- `/list` (the daemon's open sessions in the panel, most recently active
  first, numbered, the window's own `*`), `/switch <n|id>` (the n-th row of
  the last /list, else the id; "already attached to that session"), `/exit`
  (`src/tui/session_list.janet`).
- `/session` (`src/tui/session_info.janet`): name, file (`In-memory` for a
  session kept nowhere), id and message counts in the panel, over the
  daemon's new `session.stats`.
- `/logout` (`src/tui/logout_view.janet`): auth.json's default slots and
  auth-accounts.json's named credentials as rows (web search keys and
  `mcp:` servers by their names); Enter removes one with pa-cli's
  outcome texts; an empty store says what /logout removes.
- `/profile [<name>|default|new <name>]` (`src/tui/profile_command.janet`):
  pa-tui's texts; `new` saves the window's model and the model picker's
  account for new sessions; /new carries the pick (`launch {profile}`), and
  `session.create` pins the credential the profile maps.
- `/telemetry [status|on|off]` (`src/tui/telemetry_command.janet`): the
  CLI's text (`telemetry_switch/answer`, split out of `run`).
- `/plugins [search]`: the /mcp page with a typed filter (typing filters
  the page too).
- `/export [path]`, `/import <path.jsonl>` (a yes/no confirm, the
  missing-cwd confirm, the daemon's `session.import_jsonl`), `/share` (`gh
  auth status`, the HTML export in a folder of its own under TMPDIR, `gh
  gist create --public=false` with an Esc-cancellable loader that stops
  `gh` through `processes/signal-child`, the viewer URL from
  `PI_SHARE_VIEWER_URL`) in `src/tui/session_file_commands.janet`, over
  the daemon's new `session.export_html` and `session.export_jsonl`
  (`src/runtime/session_exports.janet`: the current branch re-chained
  under a fresh header, pa-core `branch_export`).
- A screen's own off-paint work: `screens/work` (the run loop's `[:work f
  then]` effect) runs a file read or write, or a program, on a fiber.
- Tests: `test/test-tui-session-commands.janet` (pure and over a runtime)
  and `test/test-tui-session-commands-tmux.janet` (one tmux test per
  screen; `/share` against a stand-in `gh`). pa-tui has no golden frames
  for these screens.
Remains (first half): `/logout` lists a provider's default slot and its
named credentials but not the MCP OAuth rows pa-cli adds; a relative
`/export` path resolves against the session's directory (pa-tui's daemon
resolves the HTML one against its own); the panel has no line filter (only
pa-tui's markdown documents, in the second half, carry one); `/profile` is
not shown in the tray; a `screens/work` job runs on a fiber of the run loop,
so a synchronous file read or write in it (the settings, auth.json) still
holds the loop while it runs (a program's wait does not).
Review (`port/r15-tui-screens-a-review`): `session.create` with both a launch
profile and the picker's account pinned the account; the profile's mapping
now wins, as pa-core's `new_session_pin`. `/switch`'s note rides
`:switch-notices`, so it stays in the switched-to chat. `/share`'s Esc
cancel has its own tmux test.

### W11 — CLI commands (pa-cli 29k, update 7k)
- Every `prime-agent` command and flag kept: sessions, list, stop, rename,
  send, schedule, mcp, package, config, login flows, export/import, prompt,
  status, doctor, shutdown; self-update and installer integration.
- Verifier: `prime-agent --help` and each command's help match the Rust
  release's; the command tests ported.
- Done (`src/cli/`, `test/test-cli-commands.janet`): top-level and
  per-command help in the Rust layout and wording, removed-command and typo
  suggestions (Rust thresholds), global flags rotated behind the command;
  `list`, `sessions`, `stop`, `rename`, `send`, `schedule list/add/cancel`
  and `attach` against the daemon (`sessions.summaries`, `session.rename`,
  `session.send`, waking a saved session); `status`, `doctor --fix` (an
  orphan port file) and `shutdown` (confirmation off a terminal, `--force`,
  `--json`), which replace the old `status`/`shutdown` modes; `mcp
  add/list/get/remove`, `package install/remove/list/update`, `telemetry`,
  `model list`, `login`/`logout`, `export-jsonl`, `import-sessions`,
  `prompt`; `-c/--continue` in print mode and the TUI.
- Done (W13, branch `port/w13-cutover`): `update` (`src/cli/self_update.janet`;
  `--check`, `--force`, `--rollback`, `--archive`) and `--prime-agent-bootstrap`
  accepted as a no-op; see W13.
- Done (branch `port/w11-cli`): help parity checked against the Rust
  registry's own text (`test/fixtures/rust_command_help.json`, generated
  once from `command_registry.rs`; Janet-worded exceptions: `update`,
  `import-sessions`, `export-jsonl`, and the option groups without the
  flags refused below); the launch flags parsed as `args.rs` does
  (`src/cli/args.janet`, its diagnostics and value rules) and checked
  before a run (`src/cli/launch.janet`): `--provider`/`--model` (a
  provider alone takes its first catalog model), `--api-key` (held in
  memory, never stored), `--thinking`, `--system-prompt`,
  `--append-system-prompt`, `--skill`/`--prompt-template` paths,
  `--no-skills`/`--no-prompt-templates`/`--no-context-files`, `--profile`,
  `--autonomous-*` (the run's exit and stderr as the Rust release's),
  `--goal`, `--offline`, `--fork`/`--resume <id|path|prefix>`, `@file`
  arguments and piped stdin (idle timeout `PI_STDIN_TIMEOUT_MS`), kept as
  the session's launch options so a revival rebuilds it the same way;
  `--no-session` for print and json runs (a scratch store removed after
  the run); `--mode json` streams each session event as JSON;
  `agents` (the TUI on its sessions picker); `reuse list/prune` over the
  reuse ledger through the store's single writer (`reuse.list`,
  `reuse.prune`); `session export <file> [output]` (`src/export_html.janet`,
  the template, vendored scripts and themes under `src/export-html/`; a
  file on disk or a transcript the store holds under that locator);
  `config` (`src/cli/config_command.janet`: the resolved resources grouped
  by origin, scope and kind in a filterable checkbox list on the terminal;
  a flip writes the `+`/`-` pattern entry to its scope's settings or its
  package filter); `shutdown --force` stops a daemon that does not answer,
  or does not stop when asked, with TERM then KILL through
  `processes/signal-process` (only while the pid is still the lease
  owner's process by its start identity) and removes its files; `list`'s
  clients column counts the connections attached to the session; `status`
  shows the daemon's version (from its welcome).
- Remains: the flags
  `--daemon-socket`, `--credential`, `--models`, `--session-dir`,
  `--theme`, `--no-themes` are accepted by the parser and refused by name
  with what to use instead; `--no-session` in the interactive TUI (print
  and json runs only); images in `@file` arguments are named but not
  attached; the json mode streams the Janet daemon's event payloads, not
  `session_events::agent_event_json`'s; `config` draws in the Janet
- Done (branch `port/cli-rest`): `--model` resolved as pa-core's
  `resolve_cli_model` (`src/ai/resolver.janet`: exact, `provider/id`,
  fuzzy with aliases before dated ids, the `:<level>` suffix, a custom id
  for a known `--provider` with its warning, the Rust error texts) and
  `--models` as the scoped model list (globs, levels; the session picks
  its model from it and keeps it for the model cycle); `--credential` (a
  named credential of `auth-accounts.json`, the session pinned to it,
  OAuth refreshed and written back under the accounts lock);
  `--session-dir` (and `PRIME_AGENT_SESSION_DIR`), `--daemon-socket` (and
  `PRIME_AGENT_DAEMON_SOCKET`: the daemon's endpoint files), `--theme`
  files and `--no-themes`; `--no-session` in the interactive TUI (its own
  runtime over a scratch store, reached in process,
  `src/runtime/local_client.janet`); images in `@file` arguments attached
  to the first prompt (resized past 4.5 MB as the Rust release words it);
  `--mode json` streams `session_events::agent_event_json`'s events
  (`src/engine/agent_events.janet`, checked against the Rust fixtures in
  `test/fixtures/agent_event_json.json`); `login <provider> [--device]`
  for every models.json provider whose `auth` declares `oauth`
  (`src/ai/descriptor_oauth.janet`: the browser PKCE sign-in on a loopback
  callback and the RFC 8628 device flow, the credential bound to the
  token endpoint and client), the Claude subscription kept for
  `anthropic`; `/usage` opens the quotas and spend page
  (`src/tui/usage_view.janet`).
- Remains: `incident` is refused by name (the Rust classifier,
  `pa_types::incident` and `pa-cli/src/incident/`, reconstructs a timeline
  from the old supervisor's `logs/agent.jsonl` messages; the Janet daemon
  writes no such log, so a port needs the daemon's log first);
  `config` (drawn in pa-tui's menu-panel grammar since port/r9-ui-release)
  takes no mouse and does not list built-in skills (this build discovers none as
  packages); `session export` reads a transcript without the Rust
  session manager's repair and version migration, and its data carries no
  system prompt, tools or pre-rendered tool HTML (as the Rust CLI's file
  export); `login` opens a browser only where a display is set.
- Done (branch `port/r8-ui`): `--daemon-socket` (and
  `PRIME_AGENT_DAEMON_SOCKET`, `~` expanded, a relative path from the
  launch directory) reaches every daemon command (`list`, `sessions`,
  `stop`, `rename`, `send`, `schedule`, `status`, `doctor`, `shutdown`;
  the agent commands also take their own `--socket`), and `agents` and
  `attach` hand it to the TUI; `login` reports `agent provider oauth
  login` (surface, flow, outcome, duration) after its outcome is printed;
  the browser opener no longer fails a sign-in where a display is set
  (it opened /dev/null with flags `file/open` refuses); the `/usage`
  details view and reset clock (W10 above).
- Review (branch `port/w11-cli-review`): a print run whose `--resume`,
  `--fork` or model cannot be opened reports one `Error:` line (it printed
  a stack trace); a `--no-session` run records no workspace checkpoints
  (it wrote a shadow repository of the cwd under the agent dir); an
  unknown `--provider` is worded as the Rust resolver's and matched
  without case; `reuse prune` removes a link inside a skill's directory
  without following it (it emptied the link's target, then failed).
- Review (branch `port/cli-rest-review`): a `--no-session` TUI records no
  workspace checkpoints (its runtime's `:kept-nowhere`; it wrote a shadow
  repository of the cwd under the agent dir); `--models` warnings read
  `Warning: ...` as Rust's eprintln; the resolver keeps Rust's rules for
  equal ids (the last catalog entry) and builds a custom id only on a
  provider with a default model; `--theme`/`--no-themes` are tested.
  Remains from the review: the private Prime Inference template of
  `build_fallback_model`; a profile's credential is chosen by the model's
  provider where Rust's print run passes `--provider` alone; a
  `--no-session` TUI session still takes a lease in the agent dir.

- Done (branch `port/r10-ui-release`): each command's help against the
  Rust release's: `test/fixtures/rust_command_help.json` holds all 41
  command paths of `command_registry.rs` and `test-cli-commands` matches
  them (only `export-jsonl`, `import-sessions` and `update` are worded by
  the Janet build, as their behaviour differs); `prime-agent telemetry`
  reads `telemetry/switch` (its status text, source and endpoint).

### W12 — Telemetry and performance (pa-telemetry 7k, pa-perf 6k, usage 1k)
- The versioned event schema with every adoption event, sinks and delivery
  worker; launch benchmarks (cold/warm ready, first paint, first eval).
- Verifier: the hanging-sink test for every launch path; benchmark budgets
  checked in CI.
- Done (branch `port/w12-telemetry`):
  - The versioned event schema (`src/telemetry/catalog.janet`: schema
    version 2, all 121 events with their property rules; sanitize drops
    unknown keys, falls back on out-of-vocabulary enums, clamps numbers,
    caps strings).
  - The client and its background worker (`src/telemetry.janet`): `track`
    pushes to a bounded inbox and never waits; the worker owns setup, a
    queue per sink, batching by count and bytes, the flush interval,
    backoff, expiry by attempts and age, the per-call sink timeout and the
    shutdown pass. Sinks (`src/telemetry/sinks.janet`): the analytics POST
    on its own thread, the local mirror `telemetry.jsonl` (0600, rotated at
    5 MiB). Install id, platform properties, and the switch
    (`telemetry/switch.janet`: PI_OFFLINE, DO_NOT_TRACK,
    PRIME_AGENT_TELEMETRY, settings `telemetry.enabled`, re-read live).
  - Seams: daemon boot (`daemon event`), session start, run completed and
    session ended with the kernel's capability counts (`kernel/facts`,
    `telemetry/session_events`), TUI startup stages, `startup`, commands
    used and `tui exit`.
  - Guards: test/test-telemetry.janet (client contract, catalog, switch,
    install id, sinks) and test/test-telemetry-launch.janet (a hanging
    endpoint delays neither daemon boot, session create, nor the TUI's
    first paint or ready prompt; each red-first against an awaited flush).
  - Launch benchmarks: `perf/launch.janet` (cold/warm start and ready,
    first eval and warm first eval), `make janet-bench`, budgets in
    `perf/budgets.jdn` checked by test/test-launch-bench.janet.
  - The /usage report (`src/usage_report.janet`): the spend history over
    saved transcripts (days, spans, models, billing split, rate limits,
    folds cached by line count) and the plan quota cards (fetched together,
    each bounded, cached 5 min, 30 s after a failure), served by the
    daemon's `usage` method.
- Review (branch `port/w12-telemetry-review`): a NaN or infinite property is
  null (it had killed the worker as it sized a batch); a false boolean is
  kept (track and sanitize had dropped it as no value); `agent command used`
  names the command the TUI parsed, checked in test/test-tui-tmux.janet.
- Done (branch `port/w12-perf`):
  - The run metrics (`src/telemetry/run_metrics.janet`, pa-core
    `run_metrics` and the run half of `session_engine/telemetry`): each
    run's meter folds the engine's events (a settled request's
    `:model-request` with its usage, cost and latency, `:retry`, the first
    `:text`/`:call`, each eval cell's `:result`, `:compaction`) into `agent
    run completed`: model calls (successful, failed, retried, per error
    category, the last failure's subtype), latency sum and max, first model
    event and visible TTFT, eval cells and tool calls with errors and
    duration, the token buckets (input, output, cache read and write,
    total), cache hit percent, compactions (background started, used,
    discarded), usage completeness, estimated cost and the end reason
    (`stop`, `empty`, `loop_guard`, `context_unreducible`, `error`,
    `aborted`); an aborted run is `aborted`/`cancelled`. `agent session
    ended` carries the session's run totals (prompts, runs by outcome, tool
    and model calls, tokens, retries, model errors). The faux model takes a
    scripted `:usage`. test/test-run-metrics.janet.
  - The hanging-sink guard on every launch path
    (test/test-telemetry-launch.janet): beside daemon boot, session create
    and the TUI, the print and json runs' answers, the rpc and acp modes'
    first replies and a daemon command's answer, each against the same launch
    with delivery off, with a real loopback endpoint that never answers, and
    each process's bounded last delivery and exit (red-first: an awaited
    flush before the print answer fails it). The rpc and acp modes report
    their own execution mode.
  - The loaded glibc's version in the platform properties (the banner of the
    `libc.so.6` /proc/self/maps shows, as pa-telemetry reads it).
  - The kernel benchmarks (`perf/kernel.janet`, pa-perf `kernel-bench`): a
    kernel built as a session builds it to its first result (what a session
    waits for without a spare kernel), a cell's round trip, compute, and a
    quiet cell beside a kernel that allocates without pause; budgets in
    `perf/kernel_budgets.jdn`, checked by test/test-kernel-bench.janet.
    `make janet-bench` runs the launch and kernel benchmarks and CI runs it
    (`.github/workflows/janet.yml`, the bench job).
  - Usage: named credentials (`auth-accounts.json`) get their own quota
    card after the provider's default slot, each card naming its
    credential's label (`default` for the slot), an expired named sign-in
    failing its own card; the spend scan folds the transcripts that grew on
    a thread of its own, off the daemon's loop; the per-day cost cap reads
    the agent dir's day ledger (`usage_report/day-ledger`: the spend
    history's `today`, scanned once per local day without waiting, plus what
    this process billed since), replacing the meter's own day file; and
    `(session-info "usage")` (class privileged) reads `usage.session` (the
    session's billed calls) and `usage.quotas` (the quota cards, `true`
    re-reads them) from the runtime.
- Remains:
  - The TUI's own events as pa-tui sends them (`tui context window
    closed`, `tui transcript search`, `tui first frames`, ...) and the
    `tui exit` counters no screen bumps yet (the live tool timer, the
    stall row, the queue edits and dispatches, image pastes, the bash
    shortcut, scoped models, the activity view, the goal, logout, summary
    and rewind features, the terminal's key and hyperlink capabilities).
  - The spare kernels: the daemon builds each session's kernel on its
    create (about 0.28 s, `kernel-first-eval`); pre-built spares, and the
    warm-first-eval benchmark that measures one, need the kernel's session
    options (scope, policy, tool modules, host handler) set after its build.
  - `usage.session` reads the session's own transcript; its subagents'
    attributed spend is not folded in.
  - The analytics endpoint's default (see W13); W11's `telemetry` command
    should reuse `telemetry/switch` once merged.
  - Observed while benchmarking (W1's to explain): in a cell, filling a
    table with 100,000 `(put t x (string x))` takes about 7 s, while a
    million-step loop takes 0.26 s and mapping 100,000 numbers 0.04 s;
    `kernel-compute` keeps its table at 10,000 entries.
  - Not yet on `agent run completed` (Rust's run half carries them): the
    per-tool `tool_<name>_*`/`mcp_tool_*` aggregates, `model_latency_p50_ms`,
    `retry_wait_ms`, `tool_duration_ms`, `max_stream_gap_ms`,
    `first_reasoning_ms`, the loop-guard, stub/idle/native compaction,
    continuation and cache-prefix-break counts, `run_index` and
    `error_category`; `agent session ended`'s auth strategy counts.
  - `usage.quotas` reads the runtime's launch environment, as the daemon's
    `usage` method does, not the calling session's scope.
  - Review (`port/w12-perf-review`): tests for an aborted run's
    `aborted`/`cancelled` outcome and totals, a failed cell's tool error,
    and a runtime session's per-day cap reading the agent dir's saved
    spend; the launch guards now count only the delivery their own launch
    sent (each had been satisfied by an earlier test's batch).

  - Done (branch `port/r10-ui-release`): the benchmark budgets are checked
    in CI (janet.yml's bench job runs `make janet-bench`; `perf/launch` and
    `perf/kernel` exit 1 over budget); the spare kernels exist
    (`src/kernel/spares.janet`, `kernel-warm-first-eval`), so that remain
    is closed; the launch guards' bounds leave a loaded machine 6 s and a
    hanging delivery lasts 30 s (`PRIME_AGENT_TELEMETRY_TIMEOUT`), red-first
    checked on every launch path (daemon boot, TUI ready, print run, exit);
    the release binary sends to the analytics endpoint and reports the
    release channel (`telemetry/platform`); `session.set_model` records the
    next session's model and the recent models; `usage.quotas` reads the
    calling session's scope (regression in `test-usage-report`); the TUI
    events listed under W10. Still open: `usage.session`'s subagent spend,
    the `agent run completed` aggregates above, the quota cache keyed
    without scope, and W1's table-fill observation.
  - Done (branch `port/r11-ui-release`): `usage.session` adds the
    sub-agents' attributed spend (`:subagents`, `:totalCost`, from the
    `child_usage_attributed` rows, each once); the quota cache is keyed by
    the credential's token and the scope's origin (a scope with another
    key or origin fetched another's card before); `agent run completed`
    carries `run_index`, `error_category`, `tool_duration_ms`,
    `retry_wait_ms`, `compaction_duration_ms`, `max_stream_gap_ms` (across
    the run's requests, as pa-core's),
    `model_latency_p50_ms` and `run_to_first_text_ms`. Still open: the
    per-tool `tool_<name>_*`/`mcp_tool_*` aggregates (the Janet kernel has
    one tool, `eval`), `first_reasoning_ms`, the loop-guard, stub, idle and
    native compaction, continuation and cache-prefix-break counts, `agent
    session ended`'s auth strategy counts, and W1's table-fill observation.
  - Done (branch `port/r12-ui-release`): `agent run completed` carries the
    `eval` tool's aggregates as pa-telemetry names its category
    (`tool_scheme_call_count`, `_error_count`, `_duration_ms`,
    `_max_duration_ms`, added to the Janet catalog), `first_reasoning_ms`,
    `loop_guard_trip_count`/`_retry_count`/`tool_repeat_nudge_count`, the
    three continuation counts, `native_compaction_count`,
    `compaction_context_percent_min/max`, `cache_read_break_count` (a
    read more than 1024 tokens below the previous prompt of the same model,
    session-lived baseline) and `cache_prefix_break_count`/`_bytes`
    (`src/engine/cache-prefix.janet`, pa-core `cache_prefix.rs`). The
    launch benchmark's over-budget reading is taken again once and the
    better kept, the machine's load recorded as the reason
    (`perf/launch.janet` `checked`; a real regression stays over, both
    tested); the budgets are unchanged. Still open: the stub and idle
    compaction counts (the Janet engine has neither kind) and the
    fast-model compaction count; `agent session ended`'s auth strategy
    counts; the cold launch's cost, which is compiling about 300 modules
    from source in each process (about 0.75 s of CPU; cold-ready's median
    2.65 s against its 3 s budget): a precompiled image would remove it.
  - Done (branch `port/r13-context-ui`): `agent run completed` carries
    `stub_compaction_count`, `idle_compaction_count` and
    `fast_model_summary_count` (a summary the auxiliary model wrote on the
    fast model), from the engine's compaction events
    (`telemetry/run_metrics`); `agent session ended` carries pa-core's auth
    strategy counts (`auth_strategy` `token_exchange` or `oauth`,
    `auth_token_exchange_count`, `auth_refresh_failed_count`,
    `auth_rejected_retry_count`, the process's counters since the session
    started, `auth/auth-strategy-properties`; none when no credential was
    resolved); `tui session changes` counts the untested files (W10).
    Still open: the cold launch's cost above, and W1's table-fill
    observation.
  - Done (branch `port/r14-context-ui`): the cold launch's cost. The daemon
    compiles the sources once, on a thread of its own beside its spares
    builds, into a launch image beside the binary (`build/launch.jimage`,
    `src/launch_image.janet`: every module `src/main` loads, marshalled,
    about 5 MB) with a stamp naming the version, the root and every
    source's size and time; the binary's bootstrap (`csrc/standalone.c`)
    loads it when the stamp names its tree, so `prime-agent --version`
    goes from 0.7 s to 0.05-0.09 s cold, and an update or an edited source
    compiles from source until the daemon makes it again
    (`test-launch-image`). A module's top level reads nothing of a process
    (the external editor's draft tag is drawn at its first draft). The
    version moved to `src/version.janet`, which `src/cli/registry.janet`
    and `src/telemetry/platform.janet` both read (telemetry imported the
    CLI's registry before; the Makefile and the release workflow read it
    too). W1's table-fill observation is Janet 1.37.1's number hash: small
    consecutive integer keys hash into clusters, so filling a table with
    them is quadratic under its linear probing (plain `janet`, outside the
    kernel: 40k keys 0.06 s, 100k about 6 s, 200k 57 s; 200k string keys
    0.13 s); it is not the kernel's step tick, and a cell that needs such a
    table keys it by strings or uses an array. Still open: the kernel's
    spare engines still compile their own modules on their threads (the
    image serves the main thread's loads); W13's note that
    `src/cli/registry.janet` holds the version now means
    `src/version.janet`.
  - Done (branch `port/r15-tui-screens-b`): pa-tui's open `tui exit`
    counters, listed under W10 (the live line's stall and tool timer, the
    run summary, the `!` shortcut and command, the queue dispatch, the
    scoped models, the rewind's outcome); `tui blocks toggled`'s
    `diff_toggle_count`. Still open: the events of TUI parts not ported
    (`tui_activity_open_count`, `tui_enhanced_keys_*`,
    `tui_hyperlinks_enabled`, `feature_logout_*`). pa-tui sends no
    `feature_goal_*` or `feature_feedback_*`, so there is none to port.

### W13 — Cutover
- Install and upgrade path, release archives, CI on the port, the Rust
  crates retired only once every verifier above passes and a release
  candidate runs as the daily driver.

Done (branch `port/w13-cutover`):
- The release binary (`csrc/standalone.c`): a C main that embeds libjanet,
  roots itself at `realpath(/proc/self/exe)`'s directory, puts absolute
  module paths first and runs `src/main.janet`'s `run`. The archive ships the
  sources beside it (the kernel threads and the prompt layers are found from
  their own files) and the shims (`tls.so`, `slice.so`, `tty.so`, `fs.so`),
  so the user's machine needs no Janet. `src/std/natives.janet` finds the
  shims beside `src/` (or `PRIME_AGENT_NATIVE`); `http`'s TLS shim was found
  relative to the cwd before, which a release launched elsewhere hit.
- `make janet-dist`: `scripts/fetch-janet.sh` clones Janet v1.37.1, checks
  the commit (83e8aab) and a sha256 over the tracked tree, builds
  `libjanet.a` and links the binary from it; `scripts/package-janet.sh`
  packs `prime-agent-<version>-linux-<x64|arm64>.tar.gz` deterministically
  (sorted, owner 0, mtime 0, `gzip -n`) with the field's members
  (`package.json`, `install.sh`, `theme/`, `export-html/`, the photon
  wasm and its license, the two `prime-agent-runtime/` placeholders,
  `skills/`, `LICENSE`, `README.md`, the third-party notices), a
  `SHA256SUMS` and a `manifest.json`; `native_compat.py` checks the archive.
  OpenSSL is the system's `libssl.so.3`; the glibc floor is 2.35.
- `install.sh` beside `install-rust.sh`: the same channel (`stable`,
  `latest.json`, `releases/v<version>/`), env names, prefix
  (`PRIME_AGENT_RUST_PREFIX`, default `~/.local`), share dir and marker,
  launcher marker, `.old` generations with their record, lock symlink,
  store guard, managed-root move-aside, foreign-launcher takeover, the old
  version's daemon stopped through its own `shutdown --force`, `--update`,
  `--rollback`, `--archive`, and the PATH note. The checksum must agree
  between `latest.json` and `SHA256SUMS` and match the download; the binary
  must report the release's version.
- `prime-agent update`: the same checks, the new tree staged and swapped
  into place with one `renameat2(RENAME_EXCHANGE)` (`csrc/fs.c`; three
  renames where the kernel lacks it), the old tree kept as a generation,
  `--rollback` swapping it back; a TS managed root (`.managed`,
  `releases/`, `bin/previous`, `.activation-state`) is repointed instead;
  an install neither layout owns is refused with the Rust words.
  Review (`port/w13-cutover-review`): a forced reinstall of the active
  version into a managed root deleted the running release directory and
  left `bin/previous` naming the new tree; the new tree now takes the next
  free `.<n>` suffix the layout allows (regression test in
  `test-self-update.janet`). Checked by hand: the `make janet-dist` archive
  installed with `install.sh` and with the field's `install-rust.sh
  --archive` into a temporary HOME, run from a PATH without `janet`
  (`--version`, `--help`, the bootstrap flag, a faux print turn, the daemon's
  start, `status` and `shutdown --force`), then `prime-agent update`, `update
  --rollback` both ways and `install-rust.sh --rollback` against a loopback
  channel serving a real 0.10.4 archive.
- Tests: `test/test-install.janet`, `test/test-self-update.janet` (a
  loopback channel on port 0, a temporary HOME and prefix) and
  `test/test-dist.janet` (builds the archive, runs its binary from another
  cwd: `--version`, the bootstrap flag, a faux turn, the TLS shim; then
  install, update and rollback end to end).
- CI: `.github/workflows/janet.yml` runs `make janet-test` on pushes and
  PRs (`janet-golden` re-records with `BLESS`; `test-golden.janet` runs
  inside `janet-test`), and on version tags checks the tag against the
  registry version, builds both archives in a pinned ubuntu:22.04
  container, gates on GLIBC 2.35, installs each with `install.sh
  --archive` in a temporary HOME and uploads the combined `janet-release`
  artifact.

Done (branch `port/r9-ui-release`, the TUI, CLI and release remainders):
- The first-run login flow (`src/tui/login_view.janet`,
  `src/provider_sign_in.janet`): `/login [provider]` lists the subscription
  and models.json sign-ins, then the API-key providers (✓ when signed in);
  an OAuth sign-in runs on a fiber of the run loop, its URL, device code
  and progress in the screen, a pasted redirect URL its fallback, Esc
  closing its paste channel; an API key is typed masked into auth.json.
  The first run of a model nothing signs in opens the welcome once
  (`onboardingShown`); later runs keep the notice row. `prime-agent login`
  runs on the same sign-in. Telemetry: `onboarding completed`, `agent
  credential added`, the login feature counters.
- The model picker's account row (`model_catalog`'s `accountChoices` and
  `sessionAccounts`): the credential the window's next new session pins
  (`session.create {credential}`).
- A scoped Ctrl+N creates under the scope's agent (`session.create
  {parent}`, the transcript header's `parentSession`; the scope lists the
  saved sessions started under it); the `?` search is debounced (0.15 s,
  `screens/later`); a prompt's `@` mentions of image files attach them
  (read on a thread, 20 MiB each); `--no-session` in the TUI takes no
  lease; `/usage` shows the request pacing rows (`admission/pacing`).
- `config` draws in pa-tui's menu-panel grammar; `tui exit` counts queued
  prompts, `!` commands, draft recalls, `/clone`, new sessions, scopes and
  the agents view's opens.
- `release.yml` publishes the Janet Linux archives: `build-gnu` runs `make
  janet-dist` in the reviewed ubuntu:22.04 image (the GLIBC 2.35 gate, then
  `install.sh` and `install-rust.sh --archive` in a temporary HOME);
  `build-musl` builds linux-x64-musl and linux-arm64-musl in alpine:3.20
  (`scripts/build-janet-musl.sh`, also janet.yml's `dist-musl`); the
  channel's rows include the musl builds; `tag-check` also checks the
  port's version. The served installer stays `install-rust.sh`, which keeps
  the npm and TS takeovers and the `prime-agent-rust` layout migration and
  installs the Janet archive (same layout); it, `install.sh` and
  `prime-agent update` pick the -musl build on a musl system. `csrc`: the
  binary finds itself and `fs/exchange` swaps on macOS.
- The empty one-turn print run: the launch guard's 30 s read deadline cut
  off a print run still working under a loaded full suite (exit 0, its
  answer unread); the guards now wait 120 s. 90 parallel print runs (three
  per agent dir, continuing their sessions) all printed their answers.
- Already done on port/incident: the announced stop's 60 s wait for the
  successor and the `incident` command.

Remains:
- Not verified here (no docker daemon): the musl and the release.yml
  builds run only in CI. (Closed on `port/r13-release`, below: both built
  and verified here from the pinned images.) Windows keeps the Rust build (the port's csrc and
  sources are POSIX); macOS has no archive (the sources read /proc for
  leases and processes). The telemetry endpoint's default (W12).
- The TS daemon handoff (`--internal-update-restart-coordinator`) in the
  Janet `update`; `install.sh`'s own npm/TS takeover (the channel serves
  `install-rust.sh` for it); `--source`; `--archive` for a managed root; the
  opaque build-tag version rule; the `PRIME_AGENT_ARCHIVE_CHECK`/
  `ROLLBACK_CHECK` knobs.
- The telemetry launch guards' 1 s bounds fail under CPU load (closed in port/r10-ui-release).
- Done (branch `port/r11-ui-release`): `prime-agent update --archive` into
  a managed root, with `--source <http(s) url>` recorded as the release's
  `.install-source` (required there; refused on an installer install, as
  are `--force` with `--rollback`/`--archive`); the opaque build-tag rule
  (`update-candidate?`: `0.10.0-rust-64f66e3d` never replaces
  `0.10.0-rust-4a8bcb15`); install.sh's `PRIME_AGENT_ARCHIVE_CHECK` and
  `PRIME_AGENT_ROLLBACK_CHECK` pre-flights. Still open: the TS daemon
  handoff in `update`, and install.sh's own npm/TS takeover (the channel
  keeps serving `install-rust.sh`, which has it).
- Done (branch `port/r12-ui-release`): install.sh's TypeScript takeover:
  the earlier daemons (the TS one on `prime-agent-<uid>/daemon.sock` and
  `PRIME_AGENT_DAEMON_SOCKET`, the Rust one on
  `prime-agent-rust-<uid>/daemon.sock`) are stopped by their own shutdown
  requests through the new build (`--internal-stop-legacy-daemon`,
  `src/cli/legacy_daemon.janet`: the hello classified, graceful then
  forced, the drain confirm scaled to the session count; an unrecognized
  daemon is left running and named; `PRIME_AGENT_DEFER_DAEMON_STOP` and
  `PRIME_AGENT_STOP_LIVE_DAEMON` as install-rust.sh's), and the npm
  package `prime-agent` is uninstalled unless it is the Rust bridge or
  `PRIME_AGENT_PRESERVE_NPM_BRIDGE` is set, the launcher kept and the
  restore command printed. The TS daemon handoff:
  `update --internal-update-restart-coordinator` (`src/cli/legacy_restart.janet`)
  writes the v1 status under `<agent dir>/update-restarts/` (each phase and a
  1 s heartbeat), asks the old daemon to prepare, stops it with its own
  shutdown, waits for its supervisor to exit, starts this build's daemon
  kept and restores each manifest row there (`session.restore_legacy`,
  `src/runtime/legacy_restore.janet`: the transcript imported or its new
  tail appended, the origin's update-complete notice, the next-turn
  messages, the actions validated as a whole and queued, the
  continuation of a cut-off turn ahead of them). Both against a fake TS
  daemon on a unix socket (`test/fake_ts_daemon.janet`; Janet 1.37's
  `net/listen :unix` fails, so csrc/fs.c has `unix-listen`). Still open: a
  prepare whose reply was lost (Rust recovers the manifest the old daemon
  wrote to disk), and the restore of a row's `runtimeMetadata` and
  `config` (the session reopens with what its transcript holds).

Review (branch `port/r12-ui-release-review`): the coordinator took a daemon
that answered without a hello for an absent one ("skipped", exit 0), and
one whose hello named no supervisor pid was prepared and stopped with
nothing to wait for (`process-alive?` of nil is false), so this build's
daemon could start beside it. As pa-cli `legacy_restart.rs`, both now fail
the handoff before any command is sent
(`a-daemon-that-cannot-be-identified-fails-the-handoff-and-is-not-commanded`,
red without it). Still open beside the above: the shutdown is not re-checked
against the prepared predecessor's identity (Rust reconnects and compares
it), and the launch benchmark's one retake of an over-budget reading is
close to the retry-to-green AGENTS.md rules out for tests. The sessions
picker's tmux test failed under load: it opened the picker on the "now in"
the `/clone` command prints before the window follows the copy (so the
picker's "this session" was the source), and relied on the clone sorting
first while the two rows tie on their modified time and are ordered by
their random ids. It now waits for the copy's own chat and reaches each row
where the screen shows it. (The tie itself is closed on `port/r13-runtime`:
the picker lists in Rust's order, see W5.) A picker opened while a switch is still pending
keeps the old session as its current one (a TUI race, still open).
`the-janet-daemon-opens-the-rust-agent-dir` failed once under load: its
pass at a time past every job was a no-op while the daemon's own timer
pass ran (`run-due-at` answers 0 then); the test now waits for that pass
to end before its own.

Review (branch `port/r9-ui-release-review`): a prompt whose `@` mentions
were read on a thread was sent after a prompt typed behind it (the session
ran them swapped); one sender fiber now sends the prompts in the order
typed (`prompts-reach-the-session-in-the-order-typed-while-a-mentions-image-is-read`,
red without it). `model_catalog`'s `accountChoices` listed a provider
whose one named credential is its only one; as pa-core's `account_choices`,
only a provider holding several credentials has the row. The run loop's
sign-in effects had no test: a tmux test drives the first run's welcome to
an API key's save and the `onboardingShown` write. Not changed: the
subscription sign-ins report their telemetry flow as `browser` (Copilot's
and xAI's are device codes); the welcome left by Esc from the login screen
is not recorded, so it shows again on the next run.

Cutover verifier (branch `port/r10-cutover`): a Rust-made agent dir opened
by the Janet build.
- Done: `make rust-agent-dir-fixture` builds pa-cli's release binary and runs
  `scripts/rust-agent-dir-fixture.janet`, which drives it under a temporary
  HOME on its faux provider (`PRIME_AGENT_FAUX_SCRIPT`, offline) and writes
  `test/fixtures/rust_agent_dir/`: `agent.sql` (`agent.db`'s dump and
  `user_version`), the rest of the agent dir (settings, a fake-key
  `auth.json`, session artifacts, info caches), and the print (`-p`) and
  `--mode json` output of one faux conversation. The agent dir holds two
  print sessions (one continued, with eval cells and global and local harness
  entries), a session that spawned a subagent, a REPL schedule, a CLI
  `schedule add` job and a heartbeat made on the Rust daemon, and a
  `daemon_restart` crash (the daemon killed mid-cell and revived).
  `test/test-rust-agent-dir.janet` (no cargo; needs `sqlite3`) rebuilds
  `agent.db` from the dump under a fresh HOME of the same length and checks:
  a print `--continue` keeps the Rust transcript byte for byte and continues
  from its leaf, with the global harness entry carried; the daemon's boot
  import report whole, the sessions list (the subagent under its parent), a
  transcript replayed and continued, settings, auth, the crash record, the
  three jobs listed and fired when due; and the print and json runs equal to
  the Rust ones but for what each run makes anew.
- Incompatibilities fixed, each red without its fix: the state import failed
  on `agent.db`'s path-less partitions (`runtime-daemon`, `runtime-sources`;
  now kept, as the Rust daemon's roster and timers); a print run read
  nothing of a Rust install (it now runs the boot imports when no daemon
  holds the agent dir); a first run on a fresh HOME failed making the agent
  dir (its parents are made); a print run whose stdin is a socket failed
  (`fs/read-stdin` reads descriptor 0 with poll, leaving its flags alone);
  json mode sent no `toolcall_delta`, put `role` on `turn_end`'s
  `toolResults` and left `rlmDepth` off the session header.
- Deliberate json differences (kept): the Rust run writes a
  `harness_digest` custom message at every run's start (Janet only when one
  is due); Rust cell results carry `details` (`status`, `dialect`,
  `durationMs`, `result`) and assistant messages `diagnostics: []`; a
  partial message's `stopReason`, how a call's arguments split into deltas,
  usage numbers (Janet's carry billing), ids (UUIDv7 vs `session_<hex>`) and
  a transcript row's key order.
- Remains (all but the last closed on `port/r11-runtime`, below): the
  Janet daemon kept but did not revive the Rust daemon's unfinished tasks;
  the RPC and ACP modes did not run the import; an imported session whose
  Rust model the Janet catalog lacks fell back to the default model; Rust
  checkpoints were left in place, not carried; a print run re-read
  `agent.db`'s names and partitions through sqlite3 on every run; the
  fixture covers one Rust release's `agent.db` (migration 4).
- Done (branch `port/r11-runtime`), each with its test in
  `test-rust-agent-dir` unless named:
  - The boot imports are one module, `src/boot_import.janet` (transcripts,
    state, the daemon-log report), run by the daemon on its fiber and by
    the print, json, rpc and acp runs before their first session opens
    (unless a daemon holds the store). Once a run read the whole database
    without a failure, the store keeps `agent.db`'s stamp (its and its
    WAL's size and modification time; an empty WAL, which sqlite3's own
    read-only open leaves, counts as none), and a run that finds the same
    stamp asks sqlite3 nothing (`a-print-run-leaves-an-unchanged-agent-db-unread`,
    counting the sqlite3 runs); the state import then reads which files a
    partition replaced from its markers.
  - The Rust daemon's held sessions (`runtime-daemon`'s `sessions`) are
    imported: each one's unfinished tasks (agent.db's `tasks`, queued or
    running) become the Janet lanes' records under their own ids (a
    running one's `updated` as `:pickedUpMs`, its priority as the task's
    kind; an empty-prompt notice turn is reported as kept), the programs
    the dead daemon's commands left running are reaped from its journal
    (`runtime-daemon/<id>.orphans.jsonl`, that daemon's records only:
    `orphans/reap`'s owner), and the daemon revives those sessions after
    the import as its own were at boot (`runtime/revive`'s `only`): the
    death a `daemon_restart` crash, the running turn judged by its
    transcript. A session whose lease a live daemon holds is left for the
    next boot.
  - An imported session keeps the model its transcript names
    (`<provider>/<id>`): one the catalog lacks is built on its provider's
    template (`resolver/fallback-model`, as Rust's
    `build_fallback_model`), so a Rust faux transcript's `faux-1` runs on
    the faux provider (`test-session-files` too).
  - A Rust build's checkpoints come in with the state: a Rust shadow
    store's session record log (`checkpoints/<digest>/sessions/<id>.jsonl`,
    `before:`/`at:` keys) becomes the session's Janet index, whose shadow
    repository reads the Rust git dir's objects as alternates (the Rust
    store only read), so a rewind onto a turn the Rust build ran puts its
    files back (`test-worktree`, a store made by git as checkpoints.rs
    makes it: the fixture holds none).
- Done (branch `port/r12-runtime`):
  - A due job's wake waits for the boot import and the revival of what it
    brought in (`run-job` takes the daemon's `:boot-import` gate, closed
    when the import ends), so a job never opens a session a Rust daemon
    died holding before its revival answers the calls its interrupted
    turn left (`a-due-job-waits-for-the-boot-import-before-it-wakes-its-session`,
    test-cron-runtime). A client's open during the import is not gated
    (paint latency): it would open such a session before its revival
    (closed on `port/r13-runtime`: such an open waits at the import's
    gate, off the paint path).
  - A Rust notice turn (`send`'s empty-prompt steer task) the dead daemon
    was running is imported and judged by the inbox row it starts with
    (`agent_message`): continued behind the notice when that row was
    saved, failed when not (its rows lived only in the Rust daemon); a
    queued one is reported as kept. The programs the import reaped from
    the Rust journal are counted in the answers to the interrupted calls
    (`revival/rust-reaped-key`;
    `a-revived-rust-notice-turn-counts-the-programs-the-import-reaped`,
    test-revival); the count is kept only for a session with work brought
    in, and the revival takes it whether or not a turn continues, so a
    later death's notice never counts it again (review fix,
    `a-rust-reaped-count-no-turn-continues-is-not-left-for-a-later-revival`).
  - The fixture is regenerated (the generator wrote it under the runs'
    working directory, which it removes): it holds the Rust checkpoints'
    shadow store, whose record of alpha's jobs turn a rewind replays
    (`a-rust-checkpoint-rewinds-the-workspace`), and a fourth daemon
    killed under alpha's notice turn with a program running, which the
    Janet daemon revives from the fixture's own task, transcript and
    orphan journal, the due job running after the continuation.
- Remains: the fixture covers one Rust release's `agent.db` (migration 4);
  closed on `port/r13-runtime`: no release shipped another (below).
- Review (branch `port/r10-cutover-review`): a subagent's header depth
  (`rlmDepth` 1) now has its own check in test-subagents.
- Review (branch `port/r11-runtime-review`): the revival of imported Rust
  tasks (`runtime/revive`'s `only`) runs while the daemon serves, so it
  takes only the import's tasks (`:source "rust-daemon"`) of the named
  sessions; it had failed every sub-agent's pending task and could judge a
  session's own running turn dead
  (`a-revival-of-imported-rust-tasks-leaves-the-serving-daemons-own-work-alone`,
  test-revival). An import retried after a failure revives only the
  sessions it brought tasks in for now: the boot revival already runs what
  the failed one stored, and a second revival queued it twice
  (`an-import-retried-after-a-failure-does-not-revive-what-it-brought-in-before`).
  Remains (all closed on `port/r13-runtime`, below): the rpc and acp
  modes run the boot import before they read their first frame, so a
  first launch over a large Rust history answers `initialize` only after
  the copy, and an import error ends the mode (the daemon logs it and
  serves); the stamp has one-second resolution, so a write that keeps
  agent.db's and its WAL's sizes within the second of the last read is
  missed until the next change.
- Done (branch `port/r13-runtime`), each red without its fix in
  `test-rust-agent-dir`:
  - The boot imports run behind a gate (`boot_import/gate`, `start`,
    `await`): a listing waits for the transcripts, a due job for the end,
    and a client's open (`session.open`, `session.create` with an id,
    `session.fork`, `session.send`, ACP's `session/load`) for the end only
    when the session is not in the store yet or the Rust daemon left
    unfinished tasks for it (`agent_db/unfinished-sessions`, one sqlite3
    query at the imports' start, none when the stamp is unchanged). The
    daemon revives what the import brought in before the gate opens, so
    such an open answers once its revival settled, as the Rust daemon's
    open waits for its revival; nothing on a window's first frame waits
    (it paints before it connects)
    (`a-client-opening-a-rust-session-during-the-import-gets-it-revived-first`).
  - The rpc and acp modes run the imports on a fiber while they read
    frames, and wait for them before the store closes; an import error is
    the daemon log's, not the mode's end
    (`the-rpc-and-acp-modes-read-frames-while-the-import-runs`).
  - agent.db's stamp reads the modification times to the nanosecond where
    the file system keeps them (`csrc/fs.c`'s `modified`), so a same-size
    write within the second is read (the unchanged-agent-db test).
  - Done (`port/r14-runtime`): a `session.create` with a fresh
    client-chosen id (in neither the Rust store nor the Janet one) is
    answered while the state import is still running; only a Rust
    session's id waits for it
    (`a-fresh-session-id-opens-during-the-import-and-a-rust-one-after-it`).
    `the-rpc-and-acp-modes-read-frames-while-the-import-runs` bounds each
    answer by 30 s per mode and its teardown, so with its fix reverted
    it fails in about a minute naming both modes instead of hanging.
    ACP's `--no-session` keeps nothing on disk
    (`an-acp-run-with-no-session-keeps-nothing`).
  - A second fixture from an older Rust release's `agent.db` migration:
    none exists. The checkout is shallow, so pa-log's history was read
    from GitHub: migrations 1-3 landed on 2026-11-24/25 and migration 4
    on 2026-11-25, all before any release shipped pa-log. Release
    `v0.10.3-drvova.81` has no `crates/pa-log` (it keeps JSONL session
    files only, which the importer's JSONL path and test-session-files
    cover); `.82`, the first with an `agent.db`, ships migration 4, and
    the MIGRATIONS array is unchanged from `.82` to this checkout. A
    database at migration 1 or 2 was only ever made by development
    builds; the importer reads those by their tables (the one-off run in
    W5's review and `an-older-databases-entries-table-is-imported`).

Done (branch `port/r10-ui-release`): the telemetry launch guards no
longer fail under load (see W12); a turn's checkpoint is noted by the
entry its prompt was saved as, so a turn that compacts still rewinds
(regression in `test-picker-commands`).
Remains: the musl and release builds unverified here (closed on
`port/r13-release`); the TS daemon
handoff, `install.sh`'s npm/TS takeover, `--source`, `--archive` for a
managed root, the build-tag version rule and the
`PRIME_AGENT_ARCHIVE_CHECK`/`ROLLBACK_CHECK` knobs (the served
`install-rust.sh` keeps them).

Done (branch `port/r13-release`): the release archives built and verified
here as release.yml builds them.
- `scripts/verify-janet-archive.sh ARCHIVE VERSION [INSTALLER...]` is the
  archive's verification, one script for every place that builds one:
  release.yml's build-gnu (install.sh and install-rust.sh) and build-musl
  (through `scripts/build-janet-musl.sh`, install.sh in a fresh stock
  Alpine), janet.yml's dist and dist-musl jobs, and
  `test-dist`'s `the-release-verification-passes-on-the-archive` (install.sh;
  the test leaves install-rust.sh to CI, as that installer also retires a
  global npm `prime-agent`). Per installer, in a temporary HOME: install
  with `--archive`, then through the installed launcher from a working
  directory outside the payload: `--version` (the release version),
  `--help`, `--prime-agent-bootstrap` (the no-op), a faux print run in json
  mode (a kernel cell, the scripted answer), and the daemon: started,
  `status --json` current at the release version, a `send` to the print
  run's saved session whose turn (another cell, then the answer) is read
  back with `export-jsonl`, `shutdown --force`, no service left. Telemetry
  is off (`PI_OFFLINE`); nothing reaches the network.
- Built here, with no docker daemon: the root filesystems of the very
  images release.yml pins (ubuntu:22.04 index `b8b6ee6a…`, alpine:3.20
  index `d9e853e8…`, their amd64 manifests pulled from mirror.gcr.io and
  checked against the digests), entered with chroot in private mount and
  pid namespaces, the workflows' packages installed with apt and apk, then
  `make janet-dist` over a copy of the checkout. (musl-tools from apt is
  not enough: musl-gcc finds no musl OpenSSL to link `tls.so` against, and
  the result would not run here.) Results (one-off runs, linux x64):
  - `prime-agent-0.10.3-linux-x64.tar.gz` (ubuntu:22.04): the GLIBC gate's
    newest symbols are 2.35 (`prime-agent`), 2.34 (`slice.so`) and 2.4 (the
    other shims); `native_compat.py` passes; the verification passes with
    install.sh and install-rust.sh in the build image, with install.sh in a
    stock ubuntu:22.04 (the base image already holds `libssl.so.3`), and
    with both on this Ubuntu 24.04 host.
  - `prime-agent-0.10.3-linux-x64-musl.tar.gz` (alpine:3.20, binary linked
    against `ld-musl-x86_64.so.1`): `native_compat.py` passes; the
    verification passes with install.sh in a stock alpine:3.20 with only
    `coreutils ca-certificates libssl3` added (build-janet-musl.sh's
    verify container). install-rust.sh does not run there: it needs
    python3, or curl to fetch one through uv (its own requirement, not the
    archive's).
- Found by the verification and fixed, each with a test red without its fix:
  - The daemon's welcome said `0.10.3-janet` while `--version` said `0.10.3`,
    so `status` and a reconnected window named a version no release has:
    `telemetry/platform`'s version is the registry's release version
    (the verification's status check).
  - Installed by install-rust.sh (the channel's installer), the launcher
    names the daemon endpoint `${TMPDIR}/prime-agent-rust-<uid>/daemon.sock`,
    whose directory the Rust daemon made when it bound the socket: the Janet
    daemon failed to start there (`could not open file
    .../daemon.sock.token`). It now makes a missing endpoint directory,
    mode 0700 (`a-daemon-socket-names-the-endpoint-files`).
  - At that endpoint, `export-jsonl`, `import-sessions`, `session export`
    and `reuse` looked for the daemon under the agent dir, found its lease
    held and failed ("holds the store but does not answer"); they now take
    `--daemon-socket`/`PRIME_AGENT_DAEMON_SOCKET` as the daemon commands do
    (`a-daemon-socket-names-the-endpoint-files`). `prime-agent update`
    restarted only a daemon at the default endpoint, so under that launcher
    it fell back to the old version's `shutdown --force`; it now announces
    the update's restart to the daemon at the endpoint and starts the
    successor there (`an-update-restarts-the-agent-dirs-daemon-as-an-update-onto-the-new-build`).
- The legacy upgrade gate, one run here (linux x64; the gate script is not
  committed, per AGENTS.md): in a private pid namespace and a temporary
  HOME, the field's Rust 0.10.8 archive (downloaded from the channel, its
  SHA256SUMS row checked) installed by the install.sh it carries, a faux
  Rust print session made and the Rust daemon left running; a loopback
  channel serving a Janet candidate packed at 0.10.9 (`package-janet.sh`
  over the ubuntu:22.04 binaries with `registry.janet` set to 0.10.9) and
  this repo's install-rust.sh as its `install.sh`; then Rust's own
  `PRIME_AGENT_DOWNLOAD_BASE_URL=<channel> PRIME_AGENT_ALLOW_HTTP=1
  PRIME_AGENT_RUST_INSTALLER_URL=<channel>/install.sh prime-agent update`.
  Result: exit 0, `--version` 0.10.9, the Rust daemon stopped by the
  installer, `-p -c` on the Janet build continued the Rust session (its
  transcript holds the Rust turn and the Janet one), the Janet daemon
  started at the launcher's endpoint over the upgraded dir, `update
  --rollback` put 0.10.8 back and the Rust build continued its session.
  Found: after the rollback the Rust build does not see the turns taken on
  the Janet build (they are in `agent.wal`; the Rust JSONL file is left as
  the rollback copy): `prime-agent export-jsonl` before rolling back is
  the way to carry them (D3).
- `test-providers-live` covers every API this build streams (Codex, Azure,
  Google, Vertex, Mistral and Bedrock besides the three it had); a
  `test-legacy-restart` expectation reads the registry's version, so a
  version bump needs no test edit. `test-session-files` resumed a Rust
  transcript whose working directory is `/tmp` and ran a turn there, which
  recorded a workspace checkpoint of all of `/tmp` (2 GB left behind by an
  earlier failed run; on this shared machine the suite's later mkdirs failed
  with ENOSPC). That was a port divergence:
  pa-core's `CheckpointStore::open` never records the root, a top-level
  directory, the temp directory, or the home directory or its parent;
  `src/checkpoints.janet` now refuses them too (review,
  `a-home-directory-is-no-project-workspace`), so the test needs no
  settings file. Still open: Rust kills a checkpoint's git after 20 s
  ("workspace is too large to checkpoint"); the Janet store's git runs
  up to 120 s.
- Review (`port/r13-release-review`): `verify-janet-archive.sh` reached the
  machine's own install: the installers stop the daemons at `${TMPDIR}`'s
  pinned sockets and at `PRIME_AGENT_DAEMON_SOCKET`, install-rust.sh's
  launcher puts its daemon's endpoint under `${TMPDIR}`, and
  `PRIME_AGENT_DIR` named the agent dir the runs wrote. Each run now has
  a TMPDIR inside its temporary HOME and none of those variables
  (`the-release-verification-passes-on-the-archive` runs it with
  `PRIME_AGENT_DIR` set and checks that dir is left empty).
  `test-tui-chrome-tmux`'s `a-png-under-tmux-is-drawn-in-half-blocks` (and
  once `a-click-expands-a-cell-and-an-image-shows-its-placeholder`) fails
  about one run in four, alone in a namespace, on this branch and on its
  base alike, and in both of this review's full runs: not the disk. The
  daemon the window started dies of glibc heap corruption ("corrupted
  double-linked list", SIGABRT, `daemon-deaths.jsonl` exit 134) about
  0.1 s after it listens, and the window exits 1 (its pane is dead). Seen
  with the daemon's stderr sent to a file (`2>` on the tmux command in
  `test/tui_tmux.janet`) and tmux's `remain-on-exit`. Both tests that
  fail run a cell calling `attach-image` on a PNG (the click test with
  `PI_OFFLINE` kept, so not telemetry alone); the natives in play are
  `csrc/` `slice.c` and `tls.c`. Open: a memory bug
  in a C shim or in how one is used across threads (W12/W1), to be found
  under ASan or valgrind.

The walk over the verifiers below, each item's state after
`port/r13-release` and, where this container cannot close it, what a
person runs to close it. Every command runs from a checkout of the branch
being released; `<v>` is the release version.

Verifiers that still stand between the port and retiring `crates/`:
1. Every workstream's Remains above (W1-W12), each closed with its verifier.
   Open: the latest Remains of each workstream section above (the W10
   screens and keybindings, W12's TUI events, W9's tier-preference row
   and keeper scenarios). Each closes in its workstream with its own test;
   nothing here closes them. Closed on `port/r15-cutover` (below): W12's
   cold launch compile cost, W13's lost prepare reply and the roster's
   `runtimeMetadata`/`config`, and the native audit's open items.
2. W5: the importer against a real Rust `agent.db` with the real
   `sqlite3`, and the first launch after an upgrade importing the Rust
   agent dir. Done for migration 4 (`test-rust-agent-dir`) and for a
   0.10.8 JSONL-store install through the field's updater (the gate run
   above). To close for every release in the field, per Rust release commit
   `<c>` whose `agent.db` migrations differ (this repository has no release
   tags): `git worktree add /tmp/rust-<c> <c> && (cd /tmp/rust-<c> &&
   cargo build --release -j 2 -p pa-cli)`, then from this branch `unshare
   --pid --fork --mount-proc janet scripts/rust-agent-dir-fixture.janet
   /tmp/rust-<c>/target/release/prime-agent test/fixtures/rust_agent_dir`
   and `unshare --pid --fork --mount-proc janet
   test/test-rust-agent-dir.janet` (the fixture restored with `git checkout
   test/fixtures/rust_agent_dir` after); and on a machine with a long-used
   install: `cp -a
   ~/.prime/agent /tmp/h/.prime/agent && HOME=/tmp/h prime-agent sessions`
   and `HOME=/tmp/h prime-agent -p -c "continue"` with the Janet build (a
   copy, so the real dir is untouched). r14 (`port/r14-runtime`): no
   per-release fixture is needed. Every release in the field
   (`v0.10.3-drvova.1`, 2026-11-18, to `.208`, 2026-12-08) that ships an
   `agent.db` ships migration 4, the fixture's (pa-log's migrations all
   landed 2026-11-24/25); the ones before it keep the JSONL store, which
   the 0.10.8 gate run covers. Every release writes transcript version
   3, and what changed in the transcript since only adds optional
   fields (W5's Done for r14). Versions 1 and 2 are migrated as they come in
   (`a-version-1-transcript-is-migrated-as-it-comes-in`). The
   long-used-install run above stays open.
3. W9: `runtime_daemon_e2e`'s full scenario list on the Janet daemon. Open:
   pa-cli's `tests/runtime_daemon_e2e/` holds 114 scenarios in 41 files;
   `test-runtime-daemon-*` ports a part of them (side runs, replace,
   goldens, keeper, lifecycle, questions, reliability, stream, turns,
   webhooks, bash). To close: a table in W9 naming each scenario's Janet
   test or why it does not port (wire2 compatibility, the legacy greeter),
   and the missing ones ported; runs in `make janet-test`. r14: the
   table is in W9 ("Scenario map"), every scenario mapped; the ones with
   no Janet test yet are listed there as its Remains.
4. W10: the tmux tests for every screen and pa-tui's inbound goldens on the
   Janet wire. The five inbound goldens replay (`test-tui-goldens`,
   `test-runtime-daemon-goldens`); the screens W10 lists as not ported
   have no tmux test. Closes with W10.
5. W11: each command's help against the Rust release's. Closed:
   `test-cli-commands` matches all 41 command paths of
   `command_registry.rs` (`test/fixtures/rust_command_help.json`), only
   `export-jsonl`, `import-sessions` and `update` worded by this build.
6. W12: the hanging-sink guard on every launch path with the real
   endpoint, and the benchmark budgets met in CI. The guard is on every
   launch path against a loopback endpoint that never answers
   (`test-telemetry-launch`), and janet.yml's bench job runs `make
   janet-bench`. To close with the real endpoint, on a machine with
   network: install the archive (`sh install.sh --archive <archive>`),
   then with the analytics host black-holed (`sudo ip route add blackhole
   <api.primeintellect.ai's address>`, removed after) time `prime-agent -p
   --model faux --script s.json hi` and the TUI's first paint against the
   same without the route: equal within noise. The budgets: the bench
   job's result on the release commit's push (a red job is a missed
   budget). r14: as far as loopback stands in, done:
   `a-hanging-tls-endpoint-by-name-never-delays-a-print-runs-answer`
   sends the print run's analytics to `https://localhost:<port>` (the
   real path, a name resolved, a TLS handshake the server never answers)
   and the run answers within the bound, the hang seen by the server
   (the SNI arrived). What loopback cannot stand in for: a resolver that
   never answers and a black-holed route (no SYN-ACK); both stay with
   the command above.
7. Legacy upgrade gates (`docs/legacy-upgrade-contract.md`). Done here for
   one path: a Rust install made by the install.sh its archive carries,
   upgraded by its own `prime-agent update` through install-rust.sh,
   session continued, rolled back (the gate run above, linux x64). Open,
   needing the field's TS artifacts: an install by the TypeScript
   installer and one by npm (`npm i -g prime-agent@<last TS version>`),
   each upgraded with `prime-agent update` and with `curl -fsSL
   <channel>/install.sh | sh` against a channel serving the candidate:
   `python3 scripts/release/test_legacy_upgrade.py --archive
   build/dist/prime-agent-<v>-linux-x64.tar.gz --installer-file <TS
   install.sh extracted from its release> --previous-archive <TS
   archive> --entrypoint cli --report /tmp/gate.json` (and
   `--entrypoint installer`), then the same on darwin-arm64 once item 10
   gives it an archive; `make legacy-upgrade-gates` for the packaging
   contract.
8. Live provider tests against each supported provider. To close, per
   provider with a key, in an environment that holds only the keys meant
   for it (the container's own `GITHUB_TOKEN` counts as a Copilot key):
   `env -i PATH="$PATH" HOME="$(mktemp -d)" PRIME_AGENT_LIVE_PROVIDERS=1
   ANTHROPIC_API_KEY=… OPENAI_API_KEY=… GEMINI_API_KEY=… MISTRAL_API_KEY=…
   unshare --pid --fork --mount-proc janet test/test-providers-live.janet`
   (a comma list instead of `1` picks providers; `PRIME_AGENT_LIVE_MODEL_<P>`
   a model); Bedrock and Vertex need their cloud credentials in that
   environment, and the OAuth providers (Codex, Copilot, xAI) a
   `prime-agent login <provider>` under that HOME first, then one real
   `prime-agent -p --model <provider>/<model> "Reply with pong"` each.
9. A Janet release candidate published to the channel and run as the
   daily driver. To close: set the release version above what the channel
   serves (0.10.8 today; `src/cli/registry.janet` and the Cargo workspace
   version, which tag-check compares to the tag; a 0.10.3 release is older
   than the field and no updater would move to it), push the `v<v>` tag
   (release.yml builds and verifies every archive, promote publishes),
   install it with `curl -fsSL <channel>/install.sh | sh`, and use it as
   the only `prime-agent` for the agreed period, `prime-agent incident`
   read after it.
10. Other platforms (not in the list above until now). macOS: no archive;
   the sources read `/proc` for leases, process identity and the platform
   (`src/lease.janet`, `src/kernel/processes.janet`, `src/runtime/daemon.janet`,
   `src/cli/launch.janet`, `src/telemetry/platform.janet`, the shell's
   `ps`-like utilities) and `package-janet.sh` names Linux platforms only;
   a port to `proc_pidinfo`/`sysctl` in `csrc/` comes first, then on a Mac:
   `make janet-test && make janet-dist && sh scripts/verify-janet-archive.sh
   build/dist/prime-agent-<v>-darwin-arm64.tar.gz <v> install.sh
   install-rust.sh`. Windows keeps the Rust build (the port's csrc and
   sources are POSIX). linux-arm64 and linux-arm64-musl are built only by
   CI here (x86_64 container): on an arm64 Linux machine with docker,
   `sh scripts/build-janet-musl.sh <v>`, and `make janet-dist && sh
   scripts/verify-janet-archive.sh build/dist/prime-agent-<v>-linux-arm64.tar.gz
   <v> install.sh install-rust.sh` inside `ubuntu:22.04`.

Done (branch `port/r15-cutover`), each with its test, red without its fix:
- The TypeScript handoff's lost prepare reply (pa-cli `legacy_restart.rs`):
  before the prepare the coordinator records the attempt
  (`<agent dir>/legacy-update-recovery/<key>.attempt.json`, `key` the
  socket path's SHA-256: the predecessor's pid, start id and generation,
  the digest of the manifest file the old daemon writes,
  `daemon-update-restarts/<key>.json`, and the time); a reply that never
  comes is recovered from a manifest written since (one older than the
  attempt is stale, one equal to the recorded digest is not the attempt's),
  and the rows go on as the checkpoint `<key>.json` until every row is
  restored. A coordinator run again with no daemon answering restores a
  kept checkpoint once its predecessor is gone, and refuses one for another
  socket or release, or a pending attempt with no manifest; a refused
  prepare removes its attempt and stops nothing. The shutdown goes only to
  the prepared predecessor (`legacy_daemon/request :predecessor`, the
  identity re-checked on its own connection), in its own envelope.
  `test-legacy-restart`: `a-lost-prepare-reply-goes-on-with-the-manifest-the-old-daemon-wrote`,
  `a-checkpoint-for-another-release-fails-the-handoff-and-is-kept`,
  `an-attempt-whose-manifest-was-not-written-since-is-not-adopted`,
  `a-refused-prepare-stops-nothing-and-leaves-no-attempt`.
- The roster's `runtimeMetadata` and `config` (legacy_roster.rs convert,
  pa-runtime `handlers/restore.rs`): the checkpoint refuses an empty
  identity, a session or active id listed twice, an unknown session kind
  and cyclic parents, and orders the rows parents first (a subagent's
  parent by `parentSessionId`, `parentActiveSessionId` or
  `parentSessionFile`); a row opens in its own `cwd`
  (`the-checkpoint-restores-parents-before-their-subagents`,
  `a-restored-session-runs-in-the-rows-working-directory`). The row's
  `config` is not applied, as the Rust runtime daemon does not apply it
  either (it opens a row as `session.create {path, cwd}`); a subagent row
  opens as a session of its own there too.
- The native audit (port/r14-native below): a kernel thread that dies
  unregisters its slice slot in its crash hooks, which now run before the
  host hears `:failed` (`test-natives`
  `a-kernel-thread-that-dies-unregisters-its-slice`); `tls.c` makes its
  two `SSL_CTX`s under a lock (no failure is observable: the race leaked
  a context); `socket.c` uses `strerror_r` and an immediate connect failure
  says `could not connect socket: ...` as net/connect did
  (`an-immediate-connect-failure-names-the-connect`).
- The cold launch's compile cost. Measured: every process compiled about
  330 modules (0.83 s of CPU for `src/main`; the TUI alone pulls 308, so
  lazy loading in `main` would not cut it without untangling `src/tui`),
  and each kernel thread 147 (0.4 s). Now a checkout's launches
  (`bin/prime-agent`) load the launch image as the release binary does,
  the stamp naming the kind of launch (the release binary's modules carry
  its mark, a checkout's test seams), and a kernel thread loads the
  image's kernel part (`build/kernel.jimage`, only the modules it
  compiles: `worker/layout-modules` and `worker/default-tool-modules`).
  Making the image found two bugs, each with its regression in
  `test-launch-image`: a new thread's module cache and root environment
  start as copies of the making process's, so the image held the daemon's
  live module envs instead of modules compiled afresh (the cache is
  emptied first), and a value equal to a binding of that copied root
  environment was marshalled as a reference the launch could not resolve
  (it loaded as nil: the daemon failed to boot from such an image); the
  image now names core values by core's own `make-image-dict`. `make
  janet-bench` (quiet 4-CPU machine): cold-start 0.05 s, cold-ready
  0.38 s, warm-start 0.04 s, warm-ready 0.60 s, first-eval 0.15 s,
  warm-first-eval 0.47 s; kernel-first-eval 0.09 s (was 0.28 s); every
  budget kept, none changed.
- "Where we are" at the top is rewritten from a line count of this branch.
- Review (`port/r15-cutover-review`): the stamp read the release mark as a
  dynamic binding, which a thread's fibers do not see, so the image's maker
  (a thread) always stamped it a checkout's: the release binary never took
  its image and its daemon made it again at every boot. The mark is now
  read from the root environment, where the binary binds it
  (`a-release-image-serves-the-release-launch-and-its-kernel-threads`).

Remains (port/r15-cutover): the walk's open items above. An edited source
makes a checkout's image stale until a daemon runs again (its launches
compile meanwhile, as before).

### port/r14-native: the native shims and the daemon's heap corruption

Done:
- The daemon's "corrupted double-linked list" aborts (W10/W12/W13 notes
  above: `test-tui-chrome-tmux`'s half-block and click tests) are Janet
  1.37's `net/connect`, unfixed upstream as of this writing:
  `net_callback_connect` does not return on `JANET_ASYNC_EVENT_MARK`, so a
  collection while a connect is pending finishes the connect inside the
  mark phase. A refused connect (the half-block test's unreachable
  `catalogUrl`, or any other refused one) cancels its fiber
  with an error string allocated mid-collection; the sweep frees it while
  the scheduler's queue holds it, and the next collection or the error's
  reader uses freed memory. Found with Janet and the shims built with
  `-fsanitize=address` (heap-use-after-free in `janet_ev_mark`, the string
  allocated in `net_callback_connect` under `janet_mark_fiber`), in both
  failing runs of the test file; with the fix the file ran clean under
  ASan. `csrc/socket.c` (`socket.so`, built, packaged and checked by
  `test-dist` beside the others) connects the same non-blocking way and
  finishes only on a readiness event; `natives/connect` is the one connect
  every caller uses (http, the SOCKS relay, the daemon client, the
  legacy-daemon probe, the webhook port probe). Test: `test-natives`
  `a-collection-during-a-refused-connect-keeps-its-error` (with
  `net/connect` the errors read as the strings allocated after the
  collection). Under ASan (slower) the click test also read its screen
  before the broken PNG's decode thread had failed and put the placeholder
  in its reserved rows: it now waits for the placeholder.
- `natives/module` loads a shim once per thread (`natives/function` read
  it again with `native` on every call); self-update, the TUI's tty and
  launch's stdin read go through it. Test: `test-natives`.
- `boot_import/db-stamp` treats a file gone between its size and its time
  (the WAL a Rust daemon's close removes) as absent instead of failing the
  import. Test: `test-boot-import`.
- A checkpoint's git runs at most `checkpoints/git-timeout` (20 s,
  pa-core's `GIT_TIMEOUT`) and then fails with "workspace is too large to
  checkpoint" (the W13 note's open item). Test: `test-worktree`
  `a-git-past-its-time-says-the-workspace-is-too-large`.
- Audit of `csrc/`: `tty.c` (the resize stream is a GC root while
  registered), `fs.c` (no Janet values held), `tls.c` (the pending
  operation marks its buffer, data and stream; the state is `janet_malloc`
  and freed by `janet_async_end`) and Janet's other async callbacks the
  sources use (read, write, accept, filewatch: each handles the mark event)
  hold nothing unrooted.
Remains (found by the audit, no failure seen; all closed on
`port/r15-cutover`, under W13):
- `slice.c`: a kernel thread that dies (`thread-main`'s catch) keeps its
  slot registered; a slot whose cell was slicing when its thread ended
  would be interrupted after the VM is gone. Every path seen ends its cells
  (stopping the slicing) first; unregistering in the worker's `on-crash`
  hooks would close it.
- `tls.c`: the two `SSL_CTX`s are created lazily without a lock, so two
  threads' first TLS connects can each make one (one leaks); `tls/write`
  of a buffer reads it in place while it waits, so a caller must not change
  the buffer until the write returns (none does).
- Review (port/r14-native-review): the regression test was rerun against
  the base (net/connect: the swept errors come back as `"zzzz..."`) and the
  boot-import test against the old `db-stamp` (fails); the click test now
  waits for the turn's footer and the placeholder in either order. Nits
  left: `socket/connect`'s immediate failure says only the `strerror` text
  (net/connect said "could not connect socket: ..."), and it uses
  `strerror`, not `strerror_r`, on the daemon's threads.

### port/incident: the daemon's log and what reads it

Ported (pa_types::incident, pa-cli `incident/`, pa-tui `incident_notices.rs`,
`interactive/reconnect.rs`, the `/update` of `session_ui/`):

- `src/agent_log.janet`: `<agent dir>/logs/agent.jsonl` as the Rust build
  writes it (one JSON record a line, reserved `ts`/`level`/`component`/
  `msg`/`pid`, 0600, rotated to `agent.jsonl.old` past 20 MiB). The daemon
  writes its start, a start the lease refuses, every failed command, its
  stop, a session's crash, recovery and give-up, and provider stream
  failures (`ai.provider`, with kind and status); the keeper writes each
  daemon death. Its messages are the old supervisor's shapes, plus the
  Janet daemon's own session and death lines, which the classifier reads.
- `src/incident/`: the classifier (entries, events, the cross-component
  duplicate drop, stalls, bursts and gaps) and the timeline report;
  `src/cli/incident.janet` replaces the refusal (options, window, the
  per-daemon log fallback). Tests: `test/test-incident.janet`.
- The agents view's incident notice (`src/tui/incident_notices.janet`:
  rotation-safe incremental read, dismissal horizons, read on a thread every
  30 s); Esc dismisses it.
- The announced stop: `system/closing` carries the reason, an update's with
  the old `daemon_closing` payload; the window waits 60 s at a 0.1 s poll for
  a daemon after a shutdown and 10 minutes after an update's restart, then
  reattaches. `prime-agent update` stops the agent dir's daemon as an
  update's restart and starts the new build's. `/update` confirms, runs the
  update as a child and lands its outcome as a row. Tests:
  `test/test-tui-incident-notices.janet`, `test/test-tui-incident-tmux.janet`.

Review (port/incident-review): a daemon session's provider failure is now
tested end to end (faux 429 to an `ai.provider` line the classifier reads);
`/update`'s run closed none of its /dev/null and pipe descriptors (three
leaked per run; fixed, with a test counting them).

Remains (port/incident): no test drives a real session crash through to
its `Session <id> crashed` line (no seam crashes a kernel on demand); the request-timing records (`PI_REQUEST_TIMING`)
of `RequestTimingLog`; the old supervisor's worker lines (the Janet daemon has
no worker processes, so those classes appear only in an earlier release's
log); an update restart's session list in its closing payload (the window
says "Your session"); `/update`'s Homebrew refusal; every repeated daemon start
in the window reads as "daemon restarted for update", as in the Rust rule.

## Rough sequencing

W1 → W2 → W3 → W5 can start now; W4, W6, W7 and W8 follow W3; W10 follows W9; W11 and W12 run alongside W9–W10; W13 last.
Each workstream is several sessions of work; the largest (W2, W3, W10) are
best split into per-module steps of a few thousand Rust lines each.
