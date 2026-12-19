# Extension cells

OMP's extension point (`docs/extensions.md`, `docs/extension-loading.md`) is a cell here:
one Janet file whose value is its declaration. Registration, validation, the settings
contract, `/help` and `/extensions` text, dependency order and the reversible lifecycle all
derive from that declaration (`agent/lifecycle.janet`, `agent/user-cells.janet`). Approved
self-improvement generations (`agent/generations.janet`) are the same cells, fed to the same
loader through review instead of from a directory. The daemon's own slash commands are a cell
too (`:core`, `agent/daemon.janet`): one command registry for every command. Examples: `examples/cells/word-count.janet` (a tool),
`examples/cells/guard/cell.janet` (a hook, a command, settings).

## The declaration

```janet
(defcell :hello                       ; id: lowercase keyword, unique in the process
  :version "1.2.0"                    ; dotted numbers
  :description "one line"
  :requires [:base [:util "1.1"]]     ; ids, or [id minimum-version]; started first
  :settings [[:greeting :string false "what to say"]]   ; contract fields (agent/contracts.janet)
  :providers [{:id :my-api :protocol :openai-chat :endpoint "https://..." :credential "MY_KEY"}]
  :tools [{:name "hello" :description "..." :params [[:who :string true "whom"]]
           :run (fn [args] (string "hi " (args :who)))}            ; in the host, no reach
          {:name "peek" :description "..." :params [[:path :string true "file"]]
           :worker `(fs-read (args :path))`}]                      ; in the session's worker
  :commands [{:name "hello" :args "[name]" :description "..." :aliases ["hi"]
              :run (fn [arg info] "text" )}            ; or {:text t :prompt p :actions [...]}; or :worker source with `arg`
  :hooks {:tool (fn [next call] (next call))}          ; a wrapper or a list of them per point
  :start (fn [scope settings] ...))                    ; optional, after the declared contributions
```

Starting a cell registers its providers, tools, commands and hooks in that order, then runs
`:start` (which may call `contribute-tool`, `contribute-command`, `around`,
`contribute-provider` on its scope). Each registration records its inverse; a failure unwinds
newest first and is a refusal of that cell only; stopping unwinds everything, so unload leaves
the runtime exactly as it was. A tool's JSON schema and argument checks derive from `:params`,
or it gives `:schema`, a JSON schema whoever answers the call checks (an MCP server's); a
`:worker` tool may give `:timeout` seconds, and `:hosted OP` to be offered only to sessions
hosting that operation;
the cell's settings are checked by `:settings` before anything starts (`cells: {<id>: {...}}`
in OMP's `config.yml`). `/extensions [id]` (alias `/cells`) shows the loaded cells, refusals and
one cell's contract.

Commands. The daemon's commands (`/help`, `/model`, ...) are the `:core` cell's, registered
first through the same `contribute-command`, so a cell cannot take their names or aliases.
`/help`, completion (the clients' `commands` request) and dispatch all read that one registry:
a cell's command appears with its cell and goes when the cell stops or is reloaded away.
Every command runs as `(fn [arg info] reply)`; info is `{:session :cwd :provider :model
:interactive :local}`; a reply is text or `{:text :prompt :actions}` (`:prompt` goes to the
model as the user's message, `:actions` are client requests such as a picker).

## Hook points (one around-hook primitive)

| Point | Wrapper | OMP events |
| --- | --- | --- |
| `:session-start` | `(fn [next info] ...)`, info `{:session :cwd :provider :model}` | `session_start` |
| `:input` | `(fn [next text] result)`; return text instead of calling next to handle it | `input` (owner's prompts and commands) |
| `:turn` | `(fn [next prompt] result)` | `agent_start`, `agent_end`, `turn_end`, `before_agent_start` (prompt) |
| `:model-request` | `(fn [next request on-event] message)` | `before_provider_request`, `after_provider_response`, `context` |
| `:tool` | `(fn [next call] result)`; answer a result to block | `tool_call`, `tool_result` |

Wrappers compose newest outermost around the base (agent/loop.janet, assembly.janet,
daemon.janet); there is no second event pipeline. Native authorization is not a hook point.

## Where cells come from

One loader (`agent/user-cells.janet` `load-cells`) takes every origin, first id wins: the
active approved generations, then the extension directories, for every command that runs
a daemon (the launch, `serve`, `tui`, `generations`). In order, first path wins: `<cwd>/.omp/extensions/`, `~/.omp/agent/extensions/` (each
`*.janet`, and each directory with a `cell.janet`), the `extensions:` setting (files or
directories, `~` and cwd-relative), then `-e/--extension PATH` (repeatable), then each enabled MCP server of OMP's `mcp.json`
files (below).
`--no-extensions` keeps only `-e`. `disabledExtensions: [extension-module:<name>]` drops a
discovered one unless `enabledExtensions` names it. `cells.<id>` settings apply to every
cell, generations included, and to dependencies started on a cell's behalf. `/reload`
re-discovers and reloads (the active generations too): the old registrations unwind, the new
ones apply from the next model request in every open session; a cell that ran before and now
fails keeps its previous version running, and the refusal says so (`lifecycle.janet`
`replace-cell`, which `/generations activate` and `rollback` use as well).

## MCP servers

Each enabled server in the MCP config files is the cell `:mcp:<server>` (`agent/mcp.janet`
`mcp-cell`). Starting it opens the server and lists its tools; each is contributed as the
model tool `mcp__<server>_<tool>` (OMP's name), with the server's description and input
schema, run as `(tool/mcp server tool args)` in the session's worker: the same hosted
`mcp-call` that eval's `mcp-call` and `server/tool` functions use, offered only to `:shell`
sessions and refused natively for an untrusted turn. A server that does not open is a
refusal of its cell only. A tool is refused alone (`lifecycle.janet` `refuse-contribution`;
a refusal with `:part`, the rest of the cell running) when a provider would refuse it: its
`inputSchema` not an object schema (no `type` is taken as `"object"`), `properties` not an
object, `required` not a list of strings, its description over 16 KB or its encoded schema
over 64 KB; or when its name is taken (servers start in name order and each server's tools
are taken in name order, so the first keeps a colliding name: OMP's stable winner). A server
runs a command, so servers start only for entry points with shell access (the launch and
`tui` with shell access, and `serve`), never for `generations`. `/reload` re-reads the
config files and lists every server again; `/mcp` shows each configured server with its
cell's tools and refused tools, or its refusal.

## What a cell can reach

A cell is the owner's code, but it does not get the owner's authority. Its source is
evaluated in the capability environment (`cell_env.odin`): pure data and control functions,
no `os/*`, `file/*`, `net/*`, `ffi/*`, `ev/*`, module loading, `eval` or `native/*`.
Beyond that it reaches only what the session already has:
- a `:worker` tool or command runs in the session's sandboxed eval worker under the session's
  native policy (access level, web, the untrusted-turn gate), exactly like the model's `eval`;
- a hook sees and may rewrite requests, tool calls and results, and reaches tools only through
  `next`, so through the same policy;
- a provider names a credential; the key is sent only to origins bound natively.
So a project's `.omp/extensions` can do at most what the model in that session could do.

## Migrating an OMP TypeScript extension

| OMP | Cell |
| --- | --- |
| `export default function (pi)` | the file's value, `(defcell :id ...)` |
| `pi.registerTool({name, parameters: z.object(...), execute})` | `:tools [{:name :params [[field type required doc]] :run or :worker}]` |
| `pi.registerCommand(name, {description, handler})` | `:commands [{:name :description :run (fn [arg info] ...)}]` |
| `pi.on("tool_call"/"tool_result", h)` | `:hooks {:tool (fn [next call] ...)}`: inspect `call`, block by answering a result, patch `(next call)` |
| `pi.on("before_provider_request"/"context", h)` | `:hooks {:model-request (fn [next request on-event] ...)}` |
| `pi.on("session_start"/"input"/"agent_end", h)` | `:session-start`, `:input`, `:turn` hooks |
| `pi.registerProvider(...)` | `:providers [...]` (one of the four wire protocols) |
| `pi.sendUserMessage(text)` from a command | the command answers `{:prompt text}` |
| `pi.exec`, `fs`, `fetch` | `:worker` source: `bash`, `fs-read`, `web-read` under the session's policy |
| `ctx.ui.*`, renderers, shortcuts, flags, `appendEntry`, timers | not available (see gaps) |

## Gaps

No `ctx.ui` dialogs, renderers, shortcuts, flags, `appendEntry`/custom entries, timers or
background work; no events beyond the table above (compaction, branch/tree, shutdown,
`user_bash`, subagent, approval events); a `/reload` changes tools from the next model
request, but the system prompt's tool list is the session's at open; a subagent whose agent
definition lists its tools gets no cell tools; host-run cell code (`:run`, hooks)
has no CPU budget (an endless loop stalls the process); `:worker` code shares the model's
eval session (its definitions are visible to the model).
