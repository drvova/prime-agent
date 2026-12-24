# Prime Agent in Odin

Prime Agent is moving from Rust to Odin one crate at a time, lowest
dependencies first. A crate is removed from `crates/` once its Odin package
gives the results recorded from it. The crates that depended on a removed one
stop building and leave the workspace (`exclude` in `Cargo.toml`), so **the
product does not build from this tree until they have moved as well**. The last
tree that builds it is the parent of the commit that removed `pa-agent`. Since
`pa-types` went, no crate builds here: its removal's parent is the last tree that
builds `pa-ai`, `pa-models`, `pa-shell` and `pa-tui`.

| Package | Purpose | Imports |
| --- | --- | --- |
| `odin/text` | Text and dates as Unicode and ISO 8601 have them, where core differs | none |
| `odin/json` | JSON values: read, compared, changed, written | `text` |
| `odin/json/partial` | JSON that is cut or malformed, as models stream it | `json` |
| `odin/wire` | Any Odin type to and from JSON, copied and freed, by its fields and their tags | `json` |
| `odin/wire/recorded` | Replays what the Rust crates answered, in a package's test | `json`, `wire` |
| `odin/scope` | A session's own environment, directory, log and lifetime, in a process that hosts many | `wire` |
| `odin/platform` | What the systems do differently: files replaced whole, processes, the terminal, local streams | `scope` |
| `odin/abort` | How work is told to stop | none |
| `odin/http` | A request whose answer is read as it comes, and the server-sent events in it (part of `pa-ai`) | `abort`, `scope`, `text`, `wire` |
| `odin/ai` | Messages, models, what the catalog says of them, and the built-in catalog | `json`, `wire` |
| `odin/providers` | What is decided about a provider without asking it: failures, waits, keys, budgets, prices, what is replayed, and when a reply only repeats itself (part of `pa-ai`) | `ai`, `control`, `json`, `platform`, `scope`, `text`, `wire` |
| `odin/commands` | The slash commands and how a line names one | `json`, `text` |
| `odin/control` | The rate a provider is asked at, and how deep children may go | `json`, `wire` |
| `odin/events` | What the event bus carries and the tasks it starts, for every package that publishes, runs or stores them | `ai`, `json`, `wire` |
| `odin/session` | A transcript's rows and what a session keeps beside them: goal, todos, questions, spend | `ai`, `control`, `json`, `text`, `wire` |
| `odin/frames` | Length-prefixed frames, cut from a stream as it comes | `json` |
| `odin/daemon` | The older wire: commands, answers, message deltas, the roster, and the update's artifacts | `ai`, `events`, `json`, `session`, `text`, `wire` |
| `odin/wire2` | The runtime daemon's wire | `events`, `frames`, `json`, `wire` |
| `odin/incident` | What went wrong in a daemon, told from its log | `json`, `text` |
| `odin/themes` | The built-in themes | none |
| `odin/sqlite` | SQLite (`vendor/sqlite`), with parameters and columns named as a type's fields | `json`, `wire` |
| `odin/chez` | Chez Scheme (`vendor/chez-scheme`) in this process: confined sandboxes and the cells run in them (was `pa-chez`) | none |
| `odin/agent` | Provider-independent agent loop (was `pa-agent`) | `abort`, `json`, `wire` |
| `odin/agent/scripted` | A model that answers from a script, for tests | `abort`, `agent`, `json`, `wire` |
| `odin/telemetry` | The events the product may report, and their delivery (was `pa-telemetry`) | `http`, `json`, `platform`, `text`, `wire` |
| `odin/sources` | Timers, folder watches and webhooks, and the schedule grammar scheduled jobs share (was `pa-sources`) | `events`, `json`, `wire` |
| `odin/store` | The agent's one database: events, tasks, transcripts, and the state that was files (was `pa-log`) | `events`, `json`, `sqlite`, `wire` |

`text` to `themes`, but for `json` and `wire`, were one crate, `pa-types`.

## How it is put together

- **Declared, not coded.** A wire type is a struct or a union and the tags on
  its fields (`odin/wire/shape.odin` has the grammar). `encode`, `decode`,
  `clone` and `destroy` each walk that one declaration recursively, so a type
  has no code of its own to read, write, copy or free it. A tag such as `type`
  belongs to the union, so a struct on its own neither writes it nor asks for it.
- **Rules are rows.** How a log line is told (`odin/incident/classify.odin`) and
  what a slash command is (`odin/commands/builtin.odin`) are tables that one
  procedure reads.
- **Composed.** A tool call is a pipeline of four stages: `begin`, `perform`,
  `conclude`, `report` (`odin/agent/tools.odin`). Running calls in order, side
  by side or before their message ends are three schedules of the same stages.
- **Behaviour is data.** A tool, a model, a hook or a listener is a procedure
  beside the `data` it is called with (`Hook`, `Sink`); there are no interfaces.
- **The catalog is a table.** What an event may carry is a row per property
  (`odin/telemetry/events_*.odin`): its key, its kind and whether it is
  required. One procedure, `sanitize`, reads the rows. Keys that repeat over a
  vocabulary are one `Family` (`error_*_count`), spelled recursively.
- **A source is a value.** Its `Work` is three procedures beside their `data`;
  starting, stopping and joining one is written once, over that value. A glob is
  a list of tokens in which an alternative holds globs, and matching follows
  that shape: a token turns the places a match has reached into the next ones.

- **A statement is SQL and a type.** Its parameters (`:id`) and its columns are
  fields found by name, through `using` fields recursively, so no code counts
  columns or converts one. A change is a procedure and its `data`; how changes
  are queued, kept apart and committed together is written once
  (`odin/store/store.odin`).

- **What Scheme calls is a table.** The procedures `runtime.ss` reaches are rows
  of a name and an address (`odin/chez/boot.odin`); a sandbox is the names it
  allows and its host functions, each a procedure beside its `data`. The
  collection policy is a value and two decisions over it, which a test replays.

- **What a provider means is a table.** The phrases a failure is told by, the
  variables that hold a key, the limits on images and the plans calls are billed
  to are rows (`odin/providers`), and a phrase is a small pattern, not a regular
  expression.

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
- **Telemetry never holds its caller.** `track` copies the event and returns;
  the client's one worker does the rest. `flush` and `shutdown` do wait for the
  sinks, so they are never called where the user waits for a frame.
- **Nothing undeclared leaves.** A sink sees an event after `sanitize`, which
  drops every property the catalog does not list. A property holds a boolean, a
  number, a string or a map of phase timings; nothing else can be expressed.
- **A source listens before `start` returns**, and `stop` joins its thread. Its
  publisher is called on that thread and must queue the event, not wait.
- **A webhook's secret is in no message.** What is wrong with a source's options
  is said by the option's name and the kind it should be, never its value.
- **A change to the store is committed when its call returns**, and waits for
  that: for the changes committed with it, and up to 5 seconds for another
  process's lock. It is never made where the user waits for a frame. A crash of
  the process loses nothing committed; a power loss may lose the last commits.
- **The schema only grows.** A migration that a release applied is never edited
  (`odin/store/schema/`), and a database of a newer schema is refused.
- **A cell reaches the names its sandbox allows**, and nothing else, by whatever
  form Chez's reader spells them (`odin/chez/testdata`, "escapes").
- **A stopped cell leaves within a slice** of 10,000 steps, about 0.1 ms,
  whatever it runs; one in a host function leaves once that returned. So a host
  function that blocks observes the cell's `stop`, and what a cell may ask Chez
  to allocate at once is bounded by whoever runs it.
- **A thread is active for Chez only inside `make_sandbox`, `run_cell` and
  `destroy_sandbox`**, and in no host function, so no waiting thread holds up a
  collection. Its context ends with it if `core:thread` started it.
- **A fault Chez cannot survive ends the process**, once `set_fatal_exit`'s
  procedure has run on the thread that had it.
- **What may be secret does not print.** A field that holds a key, a token or an
  environment is tagged `fmt:"-"`, so printing what has it leaves it out.
- **A session's code asks its scope**, never the process, for the environment, the
  directory and the log. A thread it starts enters the scope it was started from;
  work of a lifetime that has ended asks `live_problem` and does not write.
- **A stream or a listener is closed when no thread is in a call on it.**
  `hang_up` and `stop_listening` let a waiting one go first.
- **A file is replaced whole or not at all** (`platform.replace_file`), and is as
  durable as its caller asked.
- **A panic ends the process.** Odin does not unwind. The Rust daemon ends only
  the session whose thread panicked (AGENTS.md, "Reliability model"); before
  sessions run on this package, they need isolation of another kind.

## Differences from the Rust crates

`pa-agent`:

- The Rust loop dropped the future of a stopped tool or stream. This one waits
  for it to return (see "Stopping"), and so does a message that failed with a
  call already started.
- `Agent::signal` is `is_running`: whether a run is active was all that its
  callers asked.

`pa-telemetry`:

- At most `queue_capacity` events wait while a sink is slow; the oldest are
  dropped and counted. The Rust client's channel had no bound.
- A sink that refuses a batch rests alone. In Rust it stretched the interval of
  the healthy sinks as well.
- An event is dropped when its last try fails, not when the next one is due, and
  the end offers a refusing sink one batch, not every retry.
- `flush` and `shutdown` block their caller; there is no runtime to await on.
- The analytics request follows no redirect.
- The version is a parameter of `base_properties` and `analytics_init`, not a
  value set for the process. A startup stage requires its duration.
- `cpu_baseline` is read on every x64 system; Windows reported `unknown`.
- There is no inert client: one without sinks sends nothing.

`pa-sources`:

- An option of the wrong kind is refused in our own words (`` `every`: expected
  a string ``); Rust repeated the value it got, a token included.
- A date's year is at most 9999, and no number in a schedule takes a `+` sign.
- A watch says on `source/<name>/error` that changes were lost or that the
  watched path is gone. The Rust docs promised the first; its code did neither.
- On Linux, what is already in a new folder when its watch begins is reported.
  Rust missed what was written before its watch was there.
- A webhook refuses a head over 64 KiB with 431 (Rust: about 400 KiB). It closes
  a connection after a refusal whose body has not all arrived, reading on
  briefly so that the sender still gets the answer.
- A webhook that cannot accept for lack of sockets waits a second and goes on;
  Rust ended it.
- A source has no handle that stops it when dropped: `stop` is called, once.

`pa-log`:

- A change blocks until it is committed. The Rust one returned a receipt, which
  each caller waited for at once.
- When no transaction can be begun, each waiting change is refused. Rust ran them
  one by one outside of any.
- A transcript replaced while it is read is reported gone. Rust could report its
  end instead, and the reader took what it had for the whole.
- A partition's sources and subscriptions are read as of one moment. Rust read
  them in turn, so a replacement in between could mix two sets.
- A transcript line that is a JSON array names nothing; Rust read
  `["session","id",null]` as a header.
- An event on a malformed topic is refused when it is stored.
- What no code called is not here: the import and export of session files, the
  `sessions` and `entries` they filled, and reading events by topic filter. The
  two tables stay, being part of migration 1.

`pa-chez`:

- A thread is activated by each call, not by a guard its caller holds, so none
  can stay active by mistake.
- A stop is any `bool` set atomically (`&signal.aborted` of an `abort.Signal`),
  and a budget is a struct its owner keeps, not a shared handle. Without a
  budget nothing is counted.
- A host function's answer is freed after each call. A panic in one ends the
  process; Rust raised it in the cell.
- A host function answers its own sandbox's cells only. Rust kept a table for
  the process, where any cell that got hold of one could call it.
- An invalid name is quoted as Odin quotes it.
- There is no build without Chez: type-checking the package needs the boot files.
- The Makefile builds Chez for Linux and macOS, of which x86-64 Linux has run. The
  crate's build for Windows (`build.bat`) and its cross builds are not here yet.

`pa-types`:

- A row of a type this release does not know, and an error of a code it does not
  know, are kept and written back as they came. Rust added `"type":"unknown"` to
  the one, and dropped the code of the other and what stood beside it.
- A choice given as an object stays one; Rust wrote one with a value alone as a
  string.
- A row's `data` or `details` that is null is left out.
- Each member is written once. Rust wrote some twice: the members of a custom
  row, the type of an unknown one, and the unlisted members of a snapshot's
  beginning.
- When an update's marker expires is read more strictly (a zone is `Z`, never
  `z`) and to the millisecond.
- A refusal of a topic shows an invisible character as it is; Rust escaped it.
- What JSON is wrong in a frame's header is said in this parser's words.
- A panic is contained nowhere (see "Contracts"), so `catching_panics` has no
  counterpart. Neither has the list of known providers, which no code read.
- A scope is entered by the thread. There is no runtime whose threads inherit it.
- The streams block their thread; there is none to await.

`pa-ai`, of which only `odin/http`, `odin/providers`, `odin/json/partial` and the catalog have
moved so far:

- JSON with an escape such as `\u00e9` that needs a repair elsewhere keeps the
  character as it is. Rust repeated the escape's last digit (`é9`).
- Half of a surrogate pair in cut JSON reads as U+FFFD; Rust gave up on the
  document. Nesting is bounded there as in all other JSON; Rust recursed until
  its stack ended.
- An IPv4 address is four numbers: the short forms (`127.1`) count as names, so a
  call to one is billed. A rate limit takes no `+` sign.
- A CR LF that comes in two pieces is one end of a line. Rust took it for two, which
  ended a server-sent event early.
- A connection is kept by the thread that is done with it for the next request to
  the same server, 16 at most. Over HTTP/2 two requests at once have one each.
- `NODE_EXTRA_CA_CERTS` adds to the certificates of the system. The Mozilla
  certificates that Rust had built in are not here.
- Rust computed a budget of its own for two APIs by names no API has, so it never
  applied. `default_max_tokens` is what was in effect.

Two things are as they were, though the Rust docs said otherwise: a host
function's problem reads `Exception in <name>: ~a with irritant "<problem>"`,
the text being the irritant and not the message; and a sandbox that is given no
name at all is refused.

`prune_events` has no caller in the Rust product, so its events never expired.

The watches, streams, terminal and process procedures of macOS and Windows are
type-checked and have run on neither.

## Tests

`make odin-check` compares the vendored Chez with its manifest and runs each
package's tests, as they ship and again under AddressSanitizer; `-j` runs
packages side by side. It needs `odin` dev-2026-12 on `PATH`, clang (which also
builds SQLite, once), a C toolchain and `make` for Chez (about 5 minutes on 4
cores, once), and the headers of libcurl and zlib (`.github/workflows/odin.yml`
installs them all). No test reaches the network: the analytics sink is given a
server on this machine, and webhooks are asked from it.

`odin/agent/testdata/scenarios.json` declares messages, tool arguments and
whole runs; `golden.json` is what the Rust crate answered for each, and the
tests compare with it exactly, clock readings aside. The recorder was
`crates/pa-agent/examples/record_golden.rs`. To record a new scenario, run it
from the last commit that has it:
`git log -1 --format=%H --diff-filter=D -- crates/pa-agent/Cargo.toml` names
the commit that removed it.

`odin/telemetry/testdata/golden.json` is the Rust crate's whole catalog, what it
made of each kind's probe values, and the exact text of a request and of the
mirror's lines. `crates/pa-telemetry/examples/record_golden.rs` wrote
it, and is found the same way.

`odin/sources/testdata/golden.json` is what the Rust crate made of schedules,
globs and options, and how its webhook answered requests sent byte for byte
(`crates/pa-sources/examples/record_golden.rs`, found the same way). It was
recorded without IPv6, which one of its cases shows.

`odin/store/testdata/scenarios.json` declares calls of the store, one after the
other on a new database, and `golden.json` is what the Rust crate answered to
each, rows of the database included
(`crates/pa-log/examples/record_golden.rs`, found the same way).

`odin/chez/testdata/scenarios.json` declares sandboxes and the cells run in each,
one after the other, and trips of the collection policy; `golden.json` is how the
Rust crate answered (`crates/pa-chez/examples/record_golden.rs`, found the same
way). What changes or measures the whole process, such as the heap cap, the
signal handlers or a fatal fault, runs in a process of its own: the test binary,
started again (`odin/chez/process_test.odin`).

`testdata/documents.json` of `ai`, `control`, `daemon`, `events`, `session` and
`wire2` has, for each type, documents and what became of each when one member at a
time was left out or given another kind of value
(`crates/pa-types/examples/record_documents.rs`; `odin/wire/recorded` has the
form). `testdata/calls.json` of `ai`, `commands`, `control`, `daemon`, `events`,
`frames`, `incident` and `session` has what the crate's functions were given and
answered (`record_calls.rs`, both found the same way). A test names every case
where the package answers otherwise. `odin/session/testdata/captured.jsonl` and
`foreign.jsonl` are lines of real sessions. `scope` and `platform` ask the system,
so nothing is recorded of them: their tests make the files, processes, sockets and
terminals they need.

`testdata/calls.json` of `http`, `providers` and `json/partial`, and `odin/ai/catalog.json`,
are what `pa-ai` answered and holds (`crates/pa-ai/src/record_calls.rs`, an ignored
test there: `cargo test -p pa-ai --lib record_calls -- --ignored`, run in the last
tree that builds the crate). What the recording cannot have, such as a moment still
to come, is in `odin/providers/providers_test.odin`. Requests are asked of a server on
this machine; that a connection is made over TLS or HTTP/2
has no test yet.
