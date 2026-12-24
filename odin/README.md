# Prime Agent in Odin

Prime Agent is moving from Rust to Odin one crate at a time, lowest
dependencies first. A crate is removed from `crates/` once its Odin package
gives the results recorded from it. The crates that depended on a removed one
stop building and leave the workspace (`exclude` in `Cargo.toml`), so **the
product does not build from this tree until they have moved as well**. The last
tree that builds it is the parent of the commit that removed `pa-agent`.

| Package | Purpose | Imports |
| --- | --- | --- |
| `odin/json` | JSON values: read, compared, written | none |
| `odin/wire` | Any Odin type to and from JSON, copied and freed, by its fields and their tags | `json` |
| `odin/agent` | Provider-independent agent loop (was `pa-agent`) | `json`, `wire` |
| `odin/agent/scripted` | A model that answers from a script, for tests | `agent`, `json`, `wire` |

## How it is put together

- **Declared, not coded.** A wire type is a struct or a union and the tags on
  its fields (`odin/wire/shape.odin` has the grammar). `encode`, `decode`,
  `clone` and `destroy` each walk that one declaration recursively, so a type
  has no code of its own to read, write, copy or free it.
- **Composed.** A tool call is a pipeline of four stages: `begin`, `perform`,
  `conclude`, `report` (`odin/agent/tools.odin`). Running calls in order, side
  by side or before their message ends are three schedules of the same stages.
- **Behaviour is data.** A tool, a model, a hook or a listener is a procedure
  beside the `data` it is called with (`Hook`); there are no interfaces.

## Contracts

- **Memory.** A run owns an arena: what the loop builds lives there and is
  freed as the run ends. What an agent keeps is its own copy. A hook returns
  memory from `context.allocator`; what an agent hands out (`state_of`, an
  error, removed messages) is the caller's, freed with `wire.destroy`.
- **Threads.** A run's threads (streams, side-by-side calls, early calls) are
  joined before it ends. Listeners are called one at a time.
- **Stopping.** A stop is a signal that work must observe. An agent is idle
  only once what it started has returned, so a tool or a model that ignores the
  signal delays the stop.
- **A panic ends the process.** Odin does not unwind. The Rust daemon ends only
  the session whose thread panicked (AGENTS.md, "Reliability model"); before
  sessions run on this package, they need isolation of another kind.

## Differences from the Rust crate

- The Rust loop dropped the future of a stopped tool or stream. This one waits
  for it to return (see "Stopping"), and so does a message that failed with a
  call already started.
- `Agent::signal` is `is_running`: whether a run is active was all that its
  callers asked.

## Tests

`make odin-check` type-checks the packages, runs their tests, and runs the
agent's again under AddressSanitizer. It needs `odin` dev-2026-12 on `PATH` and
clang (`.github/workflows/odin.yml` installs both).

`odin/agent/testdata/scenarios.json` declares messages, tool arguments and
whole runs; `golden.json` is what the Rust crate answered for each, and the
tests compare with it exactly, clock readings aside. The recorder was
`crates/pa-agent/examples/record_golden.rs`. To record a new scenario, run it
from the last commit that has it:
`git log -1 --format=%H --diff-filter=D -- crates/pa-agent/Cargo.toml` names
the commit that removed it.
