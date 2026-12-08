# Janet port: what goes away, what stays

The Janet port (`src/`, `csrc/`, `test/`, `project.janet`; `make janet-test`)
collapses the Rust host / Chez kernel split into one language. Phases:
1 stdlib + DSL (done), 2 sandboxed kernel, 3 shell/tools/AI/RLM loop,
4 WAL store + continual harness + sources, 5 daemon/RPC/TUI/CLI.

## Simplified away

| Rust/Chez today | Janet port |
| --- | --- |
| JSON over the host bridge (`%primitive-call`, `write_datum`, `%json-decode`, alists, `'null`) | Host and cells share structs/tuples/fibers; JSON only at the network edge (`src/std/json.janet`) |
| `define/kw` + `contracts.rs` keyword table read from Chez datums | `def-tool` declares params once; `check-call` enforces the contract, docs and JSON Schema are generated from it |
| Capability reference vs. `prompt_guards.rs` drift checks | Docs *are* the declarations (`tool-doc`) |
| Skill manifests, MCP-style registries, deprecated alias tables | `def-skill`/`def-agent`/`def-source` are code; an environment is the registry (`defs-in`) |
| `pa-chez` FFI, vendored Chez, timer-slice step budgets in C | `make-env` sandboxes, fibers, `ev/` threads (phase 2) |
| 14 crates + composition root | One module tree; ownership by directory |
| reqwest/hyper/tokio stacks | `src/std/http.janet` + `sse.janet` on `ev/`, TLS via `csrc/tls.c` (OpenSSL) |

## Preserved verbatim

- Session scope is data (`src/types.janet`): cwd/env/profile/priority/log/trust
  travel in an immutable struct; no `os/cd`, `os/setenv` or process env reads
  in session code (proxy selection reads the scope's env).
- Every side-effecting tool asks the call policy before it runs
  (`bind-tool`), refusing with `refused for an untrusted turn: <call>`.
- A tool refuses undeclared calls before running: wrong arity, unknown or
  repeated keyword, keyword without value, a value its spec refuses; only a
  rest parameter is exempt.
- Cells are confined to a whitelist; runaway cells are stoppable; per-cell
  bounds on stack, time and steps (phase 2).
- Telemetry is fire-and-forget: `emit` never waits; a hanging sink cannot
  delay a caller (`telemetry-never-waits-on-a-hanging-sink`). Properties are
  primitives only.
- Crash-safe durable state, transcripts as the recovery source, session
  leases, self-heal with backoff (phase 4/5).
- No Python is shipped or started; no third-party Janet packages.
