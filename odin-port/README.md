# Prime Odin + Janet migration

Experimental first slice, not a replacement for the Rust release.

## Build (Linux, initial target)

Install Odin, libcurl (development package) and a static Janet library copied to `odin-port/libjanet.a`. From the repository root:

    odin build odin-port -out:prime-odin -vet -strict-style -extra-linker-flags:"-lm -ldl -lpthread"
    PRIME_ODIN="$PWD/prime-odin" odin-port/run-tests.sh

Run a turn (the binary finds `agent/` next to itself, or under `$PRIME_ROOT`; state lives under `$PRIME_DATA`, default `~/.local/share/prime`):

    PRIME_ROOT=odin-port ./prime-odin run --provider anthropic --model claude-opus-5-5 --session work "summarize this repo"
    PRIME_ROOT=odin-port ./prime-odin models --provider openai
    PRIME_ROOT=odin-port ./prime-odin generations list | show ID | approve ID | activate ID | rollback CELL

The model can propose behaviour changes (`propose-improvement`); they are validated in isolation and only an operator at a terminal can approve and activate them.

Given `.janet` files instead of a command, the host evaluates them in one Janet environment. `run-tests.sh` declares the module load order once and runs each test in a fresh VM. Run only trusted scripts: this prototype is not a sandbox. Progress and decisions are tracked in `LEDGER.md`.

## Design

Odin owns process lifecycle, transport, credentials, resource limits, storage and terminal rendering. Janet owns the mutable agent loop, context selection, extensions and behavioral policies. Replace RLM-specific orchestration rather than reproducing it; retain optional subagents as ordinary capabilities.

Inspired by Nodecode's live definitions and generations (https://github.com/nodecode-ai/nodecode), but implement independent Janet modules. The native supervisor must retain authority over permissions, budgets, shutdown and activation of changes. Candidate code cannot modify these controls.

## Migration gates

1. Compile and test the embedded VM on Linux; verify ABI, GC roots and cleanup. Add Windows support after the ABI is verified.
2. Port provider streaming and cancellation; preserve request/response fixtures from the Rust version.
3. Implement the Janet agent loop and one eval tool, with isolated execution and scoped native capabilities.
4. Add immutable event history, selective context eviction and exact recall.
5. Implement generation storage: stage candidate definitions, validate in a separate restricted process, atomically activate approved generations, retain prior generation for rollback. Record evidence and regression results. Never treat evaluation success as proof of improvement.
6. Port daemon, TUI, tools, MCP, settings and import of compatible session history. Scheme source and persisted VM state need explicit migration, not silent conversion.
7. Benchmark against the original on identical models, tasks and budgets. Keep existing releases until parity and security gates pass.

Implemented and tested in CI: shared provider protocols (Chat Completions, Responses, Anthropic Messages, Gemini) and cells, native libcurl transport with native credential bindings, the agent loop with tools, exact-recall context, cell lifecycle and hooks, a sandboxed evaluation worker and persistent sandboxed eval sessions, durable session history with a context budget, approved versioned generations with rollback, and a CLI. Not yet: gateway/daemon, TUI, MCP, and parity benchmarks against the Rust release. See `LEDGER.md`.
