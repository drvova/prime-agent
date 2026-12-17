# Migration ledger

Concise record of the Odin + Janet migration on `odin-janet-rsi`. Newest first within each section.

## Completed

- Capability review fixes (independent adversarial review, 6 findings, 5 confirmed by exploit): file operations now go through a root descriptor with `openat2(RESOLVE_BENEATH)` and act on the opened descriptor (closes dangling-symlink writes outside root and check-then-use races); only regular files are read or written, opened non-blocking (closes FIFO/device hangs); request memory is released per request and grep frees each file (closes host memory growth); walks stop at the cell deadline, on SIGINT and after 200k entries; the worker resolves `session-eval` once and keeps the cell environment in a closure (closes reply-channel takeover); shell children get no host descriptors. Each confirmed exploit is a regression test.
- Cell capabilities (`capabilities.odin`, `agent/cell-api.janet`), following the Rust surface (one `eval` tool; the system is reached through functions inside cells): `fs-read`, `fs-write`, `fs-edit`, `fs-find`, `fs-grep`, `bash`. A session worker sends a request frame over its nonce channel; the host performs it natively under a policy fixed at `native/session-open` (`{:root dir :access :none|:read|:write|:shell}`), within the cell's wall clock. Paths are checked lexically, then with symlinks resolved, against the root before anything is touched; missing parents of a write are created only under it. `bash` runs `/bin/sh -c` in the root in its own process group (stdin /dev/null, output capped, group killed when the shell exits, on timeout, deadline or SIGINT) with the host environment, from which provider secrets were already removed. The CLI grants the working directory with `--access` (default `shell`, the Rust owner's reach). `eval` takes a per-cell `timeout`.
- CLI (`agent/cli.janet`, `main.odin`): `prime-odin run|models|generations`. The host resolves its root natively (`$PRIME_ROOT`, else the executable's directory), loads `agent/MODULES` from it and runs `(cli-main args)` on the event loop; `.janet` arguments keep the script mode. `run` streams a turn on a durable session (`$PRIME_DATA/sessions/<name>.jdn`) with the eval session, recall and `propose-improvement` tools plus restored active generations; optional `providers.jdn` adds provider cells (credentials still bound natively). `generations` is the operator path: list, show, approve (terminal only), activate, rollback. Tested end to end as a child process against the loopback server.
- `propose-improvement` tool (`proposal-tool`): stages and validates a candidate in isolation and reports results; it cannot approve or activate.
- Durable history and context budget (`agent/context.janet`, `native/append`): a context opened on a log appends one JDN record per change (`[:entry id message meta]`, `[:hide id]`, `[:show id]`) with a native append+fsync before applying it; `open-context` replays it (data only, never evaluated), re-validating messages and ids, ignoring a torn final line and refusing any other malformed record. `fit-context` hides the oldest tool results until the estimated projection fits a token budget, never touching the step in progress; the `recall` tool returns the exact hidden message. Agents apply it with `:context-budget`.
- Persistent sandboxed eval sessions (`session.odin`, `agent/isolation.janet`): `native/session-open|eval|close` keep one sandboxed worker per session; cells travel as length frames and replies carry a per-session random nonce, so cell output cannot forge a reply. Each cell has a wall clock; timeout, crash, resource exhaustion, oversized or forged replies and SIGINT end the worker, and the next cell starts a fresh session with an explicit notice. `session-evaluator` makes it the `eval` tool's backend. Host natives are declared once in the `NATIVES` table (workers bind each to `native_unavailable`).
- Security review fixes (independent adversarial review, 11 findings, 8 confirmed by exploit): secrets snapshotted natively and removed from the environment at startup; method allowlist and reserved framing/routing/proxy headers; proxies disabled per transfer; nested transfers and yields refused in `native/http`; `COPYPOSTFIELDS`; worker output read natively through one capped pipe (1 MiB, worker killed on overflow); temp input created only after validation; generation tests are `{:source :expect}` judged in the host so a candidate cannot forge passes; cell names/ids restricted before becoming paths; approvals are native HMAC tokens minted only by `native/confirm` (terminal, or the startup-only test switch) and verified natively at activation; control bytes escaped in the terminal summary. Each confirmed exploit is now a regression test.
- RSI generations (`agent/generations.janet`, `store.odin`): candidate cell source staged with provenance, rationale and SHA-256; validated only in the sandboxed worker against its own tests plus the store's fixed regression fixtures; explicit approval by an approver outside the candidate (default: human typing "yes" on `/dev/tty` via `native/confirm`) pins the reviewed hash; activation re-verifies hash and approval, swaps the running cell and restarts the previous one on failure; rollback and boot restore use `active.jdn` (the single record of what is active), written with `native/write-atomic` (temp, fsync, rename, directory fsync). Tests cover regressions, sandbox escapes, malformed candidates, declined approval, post-approval tampering, rollback and restore.
- Isolated evaluation (`worker.odin`, `agent/isolation.janet`): `native/isolate` runs untrusted source in a fresh worker process of the host with an empty environment, no transport natives, rlimits (CPU with SIGXCPU grace, address space, file size, core) and a wall-clock alarm, after loading trusted modules and enabling `janet_sandbox` (everything except in-process compilation). Tests probe filesystem, subprocess, env, exit, network, FFI, module loading and host natives, plus CPU, wall-clock and memory exhaustion.
- Module load order lives in `agent/MODULES`, read by the test runner and the worker.
- Cell lifecycle and keyed around-hooks (`agent/lifecycle.janet`): validated cell declarations, scoped registrations with newest-first unwind on failed start/stop, idempotent stop, dependency ordering with cycle/unknown refusal, settings contracts, `:model-request` and `:tool` hook points (native authorization is deliberately not hookable). Tools are cell contributions; the loop runs through a runtime's hooks when present.
- Agent orchestration on normalized messages (`agent/loop.janet`): tools declared once (typed contract fields derive JSON schema and argument validation), tool execution with error results, retry/backoff for retryable failures without content, step budget, summed usage, `on-event` streaming. Context stores full normalized messages with exact recall; the projection keeps tool calls paired and replaces hidden results with a recall stub. Verified end to end: agent → protocol → native transport → loopback server → tool → answer.
- Native transport (`transport.odin`, `credentials.odin`, `janet.odin`): libcurl streaming exposed as `native/http`; credentials resolved and injected natively only for origins bound in the native table (+ startup-only `PRIME_CREDENTIAL_BINDINGS`), auth-header allowlist, no header override/CRLF injection, HTTPS except loopback, no redirects, response-size/stall/connect limits, SIGINT and `:cancel` cancellation. `provider-call` / `provider-list-models` (`agent/transport.janet`) turn every outcome into an assistant message or classified failure. End-to-end tests against a loopback Janet fixture server; host now runs the Janet event loop.
- Provider cells (`agent/cells/providers.janet`): 14 declarations over 4 shared protocols; overrides are data or one small `:shape` (e.g. `max_tokens` for older endpoints). `standard-registry` builds the registry.
- OpenAI Responses, Anthropic Messages and Gemini protocols with golden request bodies, SSE fixtures (chunk sizes 1/7/full), usage, stop/error mapping, replay of reasoning/thinking signatures and model discovery. Tool-call blocks carry an optional `:signature` (Gemini 3).
- OpenAI Chat Completions protocol: request construction for every role/block kind, streamed text, reasoning and tool-call normalization, usage accounting, finish-reason mapping, in-band errors, model discovery. Verified against the recorded Rust stream fixture at 1/7/64/full-byte chunking.
- Shared model vocabulary (`agent/model.janet`): request contract, normalized events, accumulator, usage, HTTP error classification, SSE→JSON→decode stream pipeline.
- JSON codec in Janet (PEG decode, deterministic sorted-key encode).
- Provider registry: protocol/provider contracts, credential references instead of secrets, per-cell auth/header/shape overrides.
- Single test runner (`run-tests.sh`) owning module load order; CI uses it.
- Baseline (9f0b21bf): Odin host embedding Janet, capability registry, agent loop, exact-recall context, SSE framing.

## Architectural decisions

- Janet never sees credentials. `provider-request` returns `{:credential ref :auth {:header :prefix}}`; the native transport resolves and injects the secret.
- Error classification is shared, not per protocol: all supported dialects nest messages under `error.message`.
- Protocol decoders key blocks with `:block`; the accumulator owns block creation so dialects stay stateless apart from small per-stream flags.
- JSON stays in Janet until profiling shows it matters; the native ABI stays small.
- Approval is a native capability (HMAC token over the content hash), not a Janet flag; Janet stores and presents tokens but cannot mint them.
- Credential→origin bindings live natively and are intentionally separate from Janet cells (security policy must not derive from mutable definitions); a test asserts every standard cell is bound.
- Transport failures are values (retryable); policy violations raise.
- Usage counts are disjoint (input excludes cache reads/writes; output includes reasoning), matching the Rust accounting.

## Open issues

- `:shell` grants the user's authority: a command can detach (`setsid`) and outlive its cell, as in Rust; containing that needs cgroups or PID namespaces. The confined modes are `:read` and `:write`, which need Linux 5.6+ (`openat2`).
- Cell capabilities cover files, search and shell; web, MCP, subagents, todo, worktrees, checkpoints and background jobs from the Rust kernel API are not ported yet. Shell commands are not confined to the root (as in Rust); `:write` without `:shell` is the confined mode.
- Untrusted-turn policy (Rust's trust gate) maps to `:read`; nothing in the port starts untrusted turns yet.
- Residual approval risk: host Janet can read the approval key file (same user, full filesystem access); moving trusted agent code under a restricted environment, or the key into an OS keyring, closes it.
- One-shot workers (`isolated-eval`) still take the last output line as the reply; sessions use nonce framing.
- Loopback credential bindings (tests) trust whatever listens on that port.

- Approved generations run in the host with the full Janet environment; the approval summary shows the full source, but host-side capability restriction for activated cells is future work.
- Validation measures correctness against fixtures only; quality/resource benchmarks (Rust parity) are not yet part of the evidence.

- The host's own agent code still runs with the full Janet core environment; only `isolated-eval` is sandboxed.
- Model proposals are not rate-limited; a model can fill the generations store with staged candidates.
- `Janet` is modelled as a NaN-boxed u64; non-NaN-box targets (e.g. 32-bit, Windows builds) need a different ABI shim.

- Model-specific quirks (Anthropic adaptive-thinking ids, Gemini thinking budgets) live in protocol tables; they belong in model catalog metadata once one exists.
- Deferred from Rust: OAuth/Claude-Code mode, tool-call id sanitizing, Responses message-id replay, xAI/service-tier specifics, explicit "thinking disabled" for reasoning models (needs model metadata), max_tokens capping by catalog.
- `contract-decode` derives JSON schema for typed fields but does not apply defaults yet.
- No cost/pricing model yet (Rust `calculate_cost`, reported OpenRouter cost).
- The context budget uses a byte estimate (JSON/4); a per-model tokenizer or provider count would tighten it.
- The bootstrap capability table predates cells; fold it into cell contributions or remove it.
- Built-in provider cells are plain declarations, not lifecycle cells yet.

## Next

1. Remaining kernel API (web, background jobs, subagents) and MCP client, gateway/daemon and TUI projections.
2. Parity, performance and security validation against the Rust release (roadmap step 8).
