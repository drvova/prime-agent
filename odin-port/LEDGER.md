# Migration ledger

Concise record of the Odin + Janet migration on `odin-janet-rsi`. Newest first within each section.

## Completed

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
- Usage counts are disjoint (input excludes cache reads/writes; output includes reasoning), matching the Rust accounting.

## Open issues

- `contract-decode` refuses unknown fields but does not apply defaults or derive schemas yet.
- No cost/pricing model yet (Rust `calculate_cost`, reported OpenRouter cost).
- Agent loop still uses the scripted `{:kind :eval|:final}` provider contract; not yet driven by normalized assistant messages.

## Next

1. OpenAI Responses, Anthropic Messages and Gemini protocols with fixtures.
2. Provider cells (OpenAI, OpenRouter, Anthropic, Gemini, compatible endpoints) as declarations.
3. Native Odin HTTP/TLS streaming transport with credential injection, connected through a minimal Janet ABI.
