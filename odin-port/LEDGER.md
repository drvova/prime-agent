# Migration ledger

Concise record of the Odin + Janet migration on `odin-janet-rsi`. Newest first within each section.

## Completed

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
- Credential→origin bindings live natively and are intentionally separate from Janet cells (security policy must not derive from mutable definitions); a test asserts every standard cell is bound.
- Transport failures are values (retryable); policy violations raise.
- Usage counts are disjoint (input excludes cache reads/writes; output includes reasoning), matching the Rust accounting.

## Open issues

- The full Janet core environment (os/getenv, file IO, os/spawn) is visible to agent code, so the credential boundary only guards trusted code against misdirection; untrusted evaluation needs a restricted environment.
- `Janet` is modelled as a NaN-boxed u64; non-NaN-box targets (e.g. 32-bit, Windows builds) need a different ABI shim.

- Model-specific quirks (Anthropic adaptive-thinking ids, Gemini thinking budgets) live in protocol tables; they belong in model catalog metadata once one exists.
- Deferred from Rust: OAuth/Claude-Code mode, tool-call id sanitizing, Responses message-id replay, xAI/service-tier specifics, explicit "thinking disabled" for reasoning models (needs model metadata), max_tokens capping by catalog.
- `contract-decode` derives JSON schema for typed fields but does not apply defaults yet.
- No cost/pricing model yet (Rust `calculate_cost`, reported OpenRouter cost).
- No automatic context eviction policy yet (token budget → evict oldest tool results); primitives exist.
- The bootstrap capability table and agent tool tables are separate; fold both into cell contributions with the lifecycle work.

## Next

1. Cell lifecycle (registration scope with unwind) and keyed around-hooks.
2. Restricted Janet environment for untrusted evaluation (no os/file/env access), enforced natively; make it the eval tool's default.
3. Context budget policy (evict by token estimate, recall tool) and durable event history.
