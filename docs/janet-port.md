# Janet port: what goes away, what stays

The Janet port (`src/`, `csrc/`, `test/`, `project.janet`; `make janet-test`)
collapses the Rust host / Chez kernel split into one language. Phases:
1 stdlib + DSL (done), 2 sandboxed kernel (done), 3 shell/tools/AI/RLM loop (done),
4 WAL store + continual harness + sources (done), 5 daemon/RPC/TUI/CLI (done), 6 compaction/settings/web (done), 7 MCP/subagent families/worktrees+checkpoints (done), 8 crash log/retries/history/TUI commands (done).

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
- Telemetry is fire-and-forget: `track` never waits; a hanging sink cannot
  delay a caller (`a-hanging-sink-never-delays-a-caller-and-the-worker-bounds-it`)
  nor any launch path: daemon boot, session create, the TUI's first paint
  and ready prompt, a print or json run's answer, the rpc and acp modes'
  first replies, a daemon command's answer
  (test/test-telemetry-launch.janet). Properties are primitives only.
- Crash-safe durable state, transcripts as the recovery source, session
  leases, self-heal with backoff (phase 4/5).
- No Python is shipped or started; no third-party Janet packages.

## The kernel (phase 2)

Each session's kernel is a Janet thread (`src/kernel/worker.janet`) with its
own VM and heap; tools and cells share Janet values there, and only rendered
results cross to the host. `csrc/slice.c` interrupts a busy kernel thread
every 10 ms so its event loop still runs deadlines, cancels and children.
Janet 1.37.1 never fires the interrupt check on a backward jump (the VM reads
the jump offset after moving `pc`), so the sandbox inserts a call of the
cell's tick into every `while` and `fn` body: calls do check, and the tick
also counts the step budget and re-raises a stop that a `try` caught.
The tick is a function value in the code, so no cell can name or rebind it,
and core macros' raw `fiber/new` is swapped for the guarded one (stack bound,
no interrupt masking). Not bounded, as before: a cell's total memory.

## State (phase 4)

`src/log.janet` is one append-only file per agent dir: CRC-framed JSON
records written through an O_SYNC descriptor; opening cuts a torn or corrupt
tail back to the last good record (keeping it as `<file>.torn`), and
`compact` renames a rewritten file into place. Sessions (`src/session.janet`)
keep records and transcripts there (a transcript is the Rust v3 JSONL lines,
byte for byte: `src/transcript.janet`), write under a session lease in the
Rust layout (`src/lease.janet`, taken over when its holder process is gone),
and revive from the transcript with a fresh kernel and the one-time
kernel-reset notice. A Rust install's transcripts, state, unfinished tasks and
checkpoints are imported once (`src/boot_import.janet`: at daemon boot, or
before a print, rpc or acp run's first session) and written back by
`export-jsonl` (`src/session_files.janet`). The continual harness
(`src/continual.janet`) keeps skills as Janet source loaded into every new
kernel, and memories/prompts listed in the prompt; cells reach the store
through ticketed host calls, since the daemon owns the file.

## Runtime and front ends (phase 5)

`src/runtime/` holds the event bus (subscribers never slow a publisher: a
full subscriber drops and counts), per-session task lanes (steers go first,
abort parks the lane, a task interrupted by a crash is offered once more),
and the runtime that runs prompts as turns and revives sessions with
unfinished tasks. `rpc.janet` serves newline-delimited JSON (and ACP) over
stdio or a socket; `daemon.janet` listens on loopback TCP with a 0600 token
file (Janet's unix listener sets `SO_REUSEPORT`, which unix sockets refuse).
`src/tui.janet` paints its first frame before connecting to the daemon.
`bin/prime-agent` (`src/main.janet`) is the composition root: modes `tui`,
`print` (`-p`), `daemon`, `rpc`, `acp`; `status` and `shutdown` are commands
(below).

`src/cli/` holds the `prime-agent` commands (W11): `registry.janet` the
command specs, help texts in the Rust release's wording and its typo
suggestions; `commands.janet` the dispatch; `agents.janet` `list`,
`sessions`, `stop`, `rename`, `send` and `schedule` over the daemon's
methods (`src/runtime/agent_commands.janet`); `services.janet` `status`,
`doctor --fix` and `shutdown`; `mcp_servers.janet`, `package_commands.janet`,
`telemetry_switch.janet`, `sign_in.janet` (`login`/`logout`),
`model_list.janet` and `session_store.janet` (`export-jsonl`,
`import-sessions`: through the daemon when one answers, else on the store
under the daemon's lease, refused while a daemon holds it without answering).

## Compaction, settings, web (phase 6)

`src/compaction.janet`: before each model request, a conversation over
`compactionThreshold` of its model's window has its older part replaced by a
model-written summary; the cut lands on a user message, so a model message
is never separated from its cells' results. A cell asks for it with
`(compact :focus "...")`. The transcript keeps every message plus a
`compaction` marker, and loading folds the markers. `src/settings.janet`
merges `<agent dir>/settings.json` with the project's
`.prime-agent/settings.json`; `allowedModels` is read from the global file
only, and a malformed file is an error naming it and the field. `catalogUrl`
refreshes the model catalog on a background fiber at runtime start.
`src/web.janet`: `web-search` (Serper, Brave or SearXNG by the scope's keys),
`web-read` (redirects, HTML to text, links resolved) and `web-crawl`
(breadth first, same host by default); all are `:net` effects, so an
untrusted turn and a read-only worker are refused them.

## MCP, families, worktrees, checkpoints (phase 7)

`src/mcp.janet` is the MCP client (stdio and streamable HTTP), configured by
the settings' `mcpServers`. The manager lives on the host side of a session;
each listed tool is also a kernel function `server/tool` taking keyword
arguments, and an argument its input schema does not list is refused before
the call is sent. A server that fails to start is listed with its error.

Sub-agent families live on the host side too (`agent.janet`, `family-call`):
kernels are opened from the host thread only, because a kernel thread that
has run commands cannot start another thread (the copy of the thread's entry
function reaches live fibers). `rlm-spawn :background true` returns an id
for `agent-list`/`agent-wait`/`agent-cancel`; `agent-send` reaches the
parent, a child or the user, and `agent-receive` reads what arrived.

`src/worktree.janet`: `worktree-create`/`-diff`/`-merge`/`-remove`, and
`rlm-spawn :reach :worktree` runs a worker in a worktree of its own (no
shell, no web). `src/checkpoints.janet` records the workspace in a shadow
git repository under `<agent dir>/checkpoints/` before each prompt (the
user's git config shut out); `(checkpoint :restore id)` restores files,
removes files created since, and returns the id that undoes it.

## Crashes, retries, history, TUI commands (phase 8)

A kernel thread that dies fails every call waiting on it with
`kernel crashed: <reason>`; the turn ends with that reason and is not run
again. The runtime appends the crash to the store's `crashes` stream,
publishes `agent/<id>/crashed`, and rebuilds the session from its transcript
with a fresh kernel (0.25 s backoff doubling to 30 s; closed as failed after
5 crashes in a row), then `agent/<id>/recovered` or `/failed`. A model
request that fails with 408/429/5xx or a broken connection is retried with
exponential backoff (3 tries by default); `session.abort` also ends a retry
wait. `history-read` reads a past session or searches every transcript.
The RPC adds `session.set_model` (within `allowedModels`), `session.fork`,
`session.children`, `session.usage`, `session.compact`,
`session.checkpoints`, `session.restore` and `crashes.list`; the TUI's slash
commands (`/help` lists them) call them.

Not ported: the old supervisor's wire, the legacy greeter and update
transactions (there is no earlier Janet release to stay compatible with),
the Python-era replay paths, and Windows job objects.

## Closing the known limits

- A worktree worker's writes are confined to its worktree: its policy
  carries the worktree as `:root`, and a `:write` call whose path (resolved
  against the worktree, symlinks followed) lands outside it is refused with
  "refused for a worktree worker: <call>".
- Restoring a checkpoint is the user's decision: the kernel's `checkpoint`
  only lists, and `(checkpoint :restore id)` answers with the `/restore`
  command for the user to run (`session.restore` over RPC, `/restore` in the
  TUI).
- `test/test-tui-tmux.janet` drives the TUI in a real terminal under tmux,
  waiting on what the screen shows; it found and fixed raw mode never being
  enabled and streamed text being erased by the next event.
