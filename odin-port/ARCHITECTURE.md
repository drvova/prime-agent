# Prime architecture contract

Status: migration target, not a claim of implemented functionality.

Prime adopts the design principles documented by Nodecode (MIT), independently implemented in Odin and Janet. References: https://github.com/nodecode-ai/nodecode/blob/main/docs/README.md, https://github.com/nodecode-ai/nodecode/blob/main/docs/CELLS.md, and its src/lib/contract.lisp, src/lib/verbs.lisp, src/organism/hook.lisp, src/organism/cell-dsl.lisp. Credit upstream and retain notices if any implementation is reused.

## One owner, one declaration

Each concern has one authoritative owner. Organize by behavior, not by architectural fashion or legacy Rust crate boundaries. Prefer direct procedures and small modules over wrappers. Declare boundary payloads once as executable data; derive validation, defaults, encoding, tool schema, help and configuration presentation as applicable. Do not maintain parallel schemas or hand-copy parsers. A declaration is not permission to weaken native validation.

## Stable floor and evolving behavior

Odin owns process lifecycle, generic transport, cancellation, credentials, durable storage, resource limits and permission enforcement. Janet owns the agent loop, protocol lanes, context projections, cells, commands and behavior. Use an intentionally small native ABI. Neither a cell nor a generated definition can modify the native security boundary. Evaluate untrusted code only under independently enforced isolation and budgets. Native kernel changes are normal reviewed source changes, not runtime self-modification. Native single owners: capability operations are declared once (`capabilities.odin` `OPS`), every question to the user goes through `question.odin` `ask_user`, every child process through `process.odin` `spawn`, every connection policy through `web.odin` `Address_Policy` (OAuth's decided natively from the server's configuration), MCP and `models.json` credentials are read and bound only by `credentials.odin` (Janet gets those files redacted, `settings.odin`; a credentialed fetch such as Prime Inference's model list names its credential and the transport injects it, and the cache scope derived from a key is computed there too, `native/credential-scope`), and all untrusted Janet runs in session workers (validation included). Native errors Janet branches on are told apart by kind (`errors.odin`, `native/error-kind`), never by their wording, which stays the text users and models read.

## Cells and shared protocols

A cell is one executable declaration of identity, dependencies, settings, and contributions (the built-in ones are declared in `agent/cells/`, a provider of `providers.jdn` or of Rust's `models.json` is a declaration there, and each generation is a directory of the generation store). Providers, tools, integrations and behavioral extensions use the same lifecycle; no provider-specific native clients. One protocol implementation per wire dialect (OpenAI Chat Completions, Responses, Anthropic Messages, Gemini); share SSE decoding, common event types, usage/errors, and transport. Provider cells supply endpoint, credential reference, model metadata and narrow request/response hooks. Keep secrets out of cell source. Core never imports concrete optional cells.

One registration scope records inverse operations as registrations succeed; unwind newest first on failed start or stop, and make stop idempotent. Report refusals without breaking unrelated cells. Resolve dependencies explicitly. Prefer a small keyed around-hook primitive (operation, next) for approved extension points to duplicated pipelines or overriding entire functions. Native authorization is not a hook.

## One service surface

One gateway owns sessions and exposes a shared command/event contract. TUI, CLI and future clients are projections over the same service, not separate implementations: `agent/daemon.janet` is the service (over its socket for `serve`, in process for `run`, `chat` and `tui`), and its clients only show messages and send requests (`agent/client.janet` `line-display` for `ask`, `run` and `chat`; `agent/tui.janet`). Subagents are sessions of the same service (`open-session`, the same turn path, their own durable history under their parent's), not a second session implementation. Derive command dispatch and help from one registry. Use one durable event history; context is a projection of it with exact recall and selective eviction. Preserve original data when importing legacy sessions.

## Durable, reviewable improvement

Approved Janet source definitions are versioned with provenance, tests and explicit activation; stage and validate candidates in restricted fresh workers. Retain previous generations and support rollback. Separate executable extensions from non-executable knowledge. Do not automatically persist arbitrary eval output or let a change approve itself. Prefer narrow hooks over replacing a whole subsystem. Measure changes against fixed task/quality/resource fixtures before calling them improvements.

## Migration acceptance

For each slice, identify the owner and contract, implement one real behavior, exercise success/error/cleanup paths, and validate CI. Reuse existing Rust fixtures where relevant but do not recreate the Rust dependency graph. Keep main untouched and do not claim feature parity until essential workflows pass. No speculative abstractions: introduce shared machinery when multiple concrete consumers require it.

Parity is checked by fixtures recorded from the Rust implementation (`tests/parity.janet`; its source is in git history, not the tree); deviations are listed there explicitly. Progress, measurements and open issues live in `LEDGER.md`.
