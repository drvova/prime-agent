# omp native

A port of OMP ([oh-my-pi](https://github.com/can1357/oh-my-pi), TypeScript/Bun with Rust
natives) to one native executable: an Odin host with the agent written in embedded Janet.
It reads and writes OMP's own data (`~/.omp`), so it runs next to an OMP install on the same
sessions, settings, models and logins. Linux only for now. Progress, decisions and known gaps
are in [`LEDGER.md`](LEDGER.md); extension cells are described in [`CELLS.md`](CELLS.md); the
design rules are in [`ARCHITECTURE.md`](ARCHITECTURE.md).

## Build

You need Odin (`dev-2026-12`), a static Janet `v1.43.1` library copied to `omp/libjanet.a`,
and the development libraries for libcurl (>= 7.81), zlib, SQLite 3 and tree-sitter (>= 0.25).

    omp/build.sh [out]                  # default ./omp-bin; OMP_LDFLAGS adds linker flags;
                                        # OMP_TEST=1 adds the tests' switches
    OMP_BIN=$PWD/omp-bin omp/run-tests.sh [tests/x.janet ...]   # every suite by default
    omp/package.sh [dir]                # release tarball, smoke-tested from a clean HOME
                                        # (its model server needs the Janet CLI: $JANET or janet)
    janet omp/tools/gen-catalog.janet /path/to/oh-my-pi   # regenerate the model catalog

The build has two stages. The first compiles `agent/` into a marshaled image. The second
embeds that image, so `omp` starts in about 15 ms from any directory without the sources.
`OMP_ROOT=omp` loads `agent/` from source instead, which is what the tests use.
`OMP_BUILD_STAGES=1` skips the image. At run time the binary needs glibc,
libcurl >= 7.81 (`libcurl.so.4`; Ubuntu 22.04, Debian 12), libsqlite3 and zlib.

## Run

    omp [flags] [@file...] [prompt...]  # OMP's launch: interactive, or -p for one shot
    omp -c | -r ID                      # continue the newest session or a given one
    omp models [search] | config list|get KEY|path | sessions-list
    omp login PROVIDER [--api-key] | logout PROVIDER
    omp serve | ask | sessions | tui                 # native daemon and its clients
    omp generations [list]|show|diff|evaluate|approve|activate|rollback|prune   # = /generations
    omp migrate [--apply] [RUST-SESSION ...]         # Prime-era data into OMP's formats, once

`omp --help` lists the flags and verbs (one table, `agent/cli.janet` `verbs`). Inside a
session, `/help` lists the slash commands. Every command runs on the same base: OMP's
sessions, `models.yml` and the user's extension cells apply to `serve` and `tui` as to the
launch. A daemon session named by an OMP session id continues it; any other name starts a
new OMP session in the client's directory. MCP servers (OMP's MCP config files, a project's
`.mcp.json` included) run commands, so they start only where shell access is: the launch
and `tui` with `--access shell` (the default), and `serve`, which runs the servers
configured where it starts and offers their tools only to `:shell` sessions; never
`generations`.

## Daemon protocol

`omp serve` listens on `$OMP_DATA/daemon.sock` (only this user's connections are served);
`omp ask`, `omp sessions` and `omp tui --socket` are its clients, and `omp tui` and the
launch run the same daemon in process. Each request and reply is one JSON object per line;
a connection is read while its requests run, so a client answers questions and cancels on
it. The kinds below are generated from their declaration in `agent/protocol.janet`, which
also validates requests (a malformed one is answered with `error` and the contract's
message), dispatches them and checks every message sent.

<!-- protocol-doc: generated from agent/protocol.janet, checked by tests/protocol.janet -->
Requests (client to daemon); each ends with one of its replies, or `error`:

- `answer` -> `answered` | `answer-refused`. Answers an open question, only on the connection of the prompt that asked. A confirmation's answer is a string (only "yes" approves). An ask's is the first question's value(s), more the others' in order; it is checked against the question (agent/question.janet) and one that does not fit is refused, the question staying open.
  - `id` string: the question's id
  - `answer` (optional): a string or a list of strings; absent or null declines
  - `more` array (optional): the other questions' values, in order
  - `notes` array (optional): [{item, choice, note}]
- `cancel` -> `cancel`. Cancels the session's running turn: its model streams, eval sessions, subagents and open question.
  - `session`: the daemon session: lowercase letters, digits and dashes; an OMP session's id continues it
- `close` -> `closed`. Closes the session after its running turn.
  - `session`: the daemon session: lowercase letters, digits and dashes; an OMP session's id continues it
- `commands` -> `commands`. The command registry and the file commands, templates and skills a client completes.
  - `session` (optional): the open session whose inputs to list
  - `cwd` string (optional): where to discover inputs when the session is not open
- `history` -> `history`. A bounded, sanitized summary of the session's transcript (open, or its OMP session file under cwd).
  - `session`: the daemon session: lowercase letters, digits and dashes; an OMP session's id continues it
  - `cwd` string (optional): where to find the session's file (default the daemon's directory)
- `prompt` -> `done` (before it: text, thinking, tool, tool-result, question, question-closed, command, state). Runs a turn of the session, opening it on first use (cwd, provider, model, access, web, restore-checkpoints, thinking and pin-model apply then). A text naming a registered command (/help, /model, ...: the core cell's and the cells' commands) runs it instead: its report comes as text, then a command message when it asks the client for something. Questions are asked on this connection, which answers them. A state message precedes done.
  - `session`: the daemon session: lowercase letters, digits and dashes; an OMP session's id continues it
  - `text` string: the prompt or command line
  - `cwd` string (optional): the session's working directory, an existing directory
  - `provider` string (optional): required when the prompt opens the session
  - `model` string (optional): required when the prompt opens the session
  - `access` (optional): none, read, write or shell (default)
  - `web` boolean (optional): web tools (default true)
  - `restore-checkpoints` boolean (optional): allow restoring checkpoints
  - `thinking` string (optional): a thinking level
  - `pin-model` boolean (optional): the given model wins over the one a reopened OMP session recorded
  - `interactive` boolean (optional): commands ask for pickers (command actions) instead of listing text
  - `untrusted` (optional): the outside source of the text (e.g. a relayed webhook), 1 to 200 characters: the turn runs untrusted; a client can only lower trust
  - `steps` (optional): a positive integer, this turn's limit of model requests (default none)
  - `context-budget` (optional): a positive integer, this turn's context budget in tokens: older tool results are hidden past it (default none; compaction bounds the context)
- `sessions` -> `sessions`. The open sessions.
- `state` -> `state`. The open session's state (only the session when it is not open).
  - `session`: the daemon session: lowercase letters, digits and dashes; an OMP session's id continues it

Messages (daemon to client):

- `answer-refused`. The answer was refused.
  - `id` string
  - `error` string
- `answered`. The answer was taken.
  - `id` string
- `cancel`. Whether a turn was running.
  - `session` string
  - `cancelled` boolean
- `closed`. The session is closed.
- `command`. A command asks the client for something (a picker, the input line, a switch, exit).
  - `name` string
  - `actions` array
- `commands`. Completions.
  - `commands` array: [{name, aliases, args, description, subcommands?, cell?}]
  - `inputs` array: [{name, description, kind: command|template|skill}]
- `done`. The prompt ended.
  - `status` string
  - `usage` object
  - `error` string (optional)
- `error`. A request failed (a malformed one: the contract's message).
  - `error` string
- `history`. The session's transcript summary.
  - `session` string
  - `total` integer
  - `entries` array: [{kind: user|text|tool, text, name?, error?}]
- `question`. A question to the human. A confirmation (native: checkpoint restore) has its summary as text; an ask has its questions as items (agent/question.janet), text and choices repeating the first one's. Unanswered it settles timed_out within the question timeout.
  - `id` string: unguessable; only this connection answers it
  - `kind`: confirm or ask
  - `text` string
  - `choices` array (optional): the choices' values, for a one-question ask
  - `items` array (optional): [{key?, text, kind: text|single|multi|yes_no|deck, choices?: [{value, label?, description?}], cards?, default?}]
  - `context` string (optional)
- `question-closed`. A question settled.
  - `id` string
  - `status`: answered, timed_out, no_user (the client went) or cancelled
- `sessions`. The open sessions.
  - `sessions` array: [{name, cwd, model}]
- `state`. The session's state for status lines (session-state).
  - `session` string
  - `provider` string (optional)
  - `model` string (optional)
  - `thinking` string (optional)
  - `levels` array (optional): the model's thinking levels
  - `context-tokens` number (optional)
  - `context-window` number (optional)
  - `cost` number (optional)
  - `session-id` string (optional)
  - `title` string (optional)
- `text`. Model or command text, as it arrives.
  - `delta` string
- `thinking`. Model thinking, as it arrives.
  - `delta` string
- `tool`. A tool call starts.
  - `name` string
- `tool-result`. A tool call's result.
  - `name` string (optional)
  - `text` string
  - `error` boolean
<!-- end protocol-doc -->

## Layout

    main.odin, janet.odin            host entry, the Janet embedding, the native ABI table
    transport.odin, credentials.odin, oauth.odin, omp_data.odin
                                     libcurl transport, credential bindings, OAuth, OMP keys
    capabilities.odin, worker.odin, process.odin, jobs.odin
                                     the sandboxed eval worker, its native capabilities,
                                     processes, background jobs
    store.odin, session.odin, checkpoints.odin, sqlite.odin
                                     approvals, durable storage, checkpoints
    terminal.odin, image.odin, treesitter.odin, web*.odin, ...
    agent/MODULES                    the load order of the Janet modules (the one declaration)
    agent/*.janet                    the agent: loop, protocols, tools, sessions, TUI, daemon;
                                     e.g. config (OMP's dirs, config.yml, models.yml),
                                     session (OMP's session files), coding-tools (read, write,
                                     edit, grep, glob, bash), ast, web-search, task, ask-tool,
                                     providers (the registry), catalog and catalog-data (the
                                     generated model catalog), standard-providers,
                                     custom-providers (models.yml), worker-api (what eval
                                     code calls in a session's worker)
    tests/                           Janet suites run in the host; fixtures in tests/fixtures
    bench/                           end-to-end benchmarks against OMP and the Rust release
                                     (Janet: `janet omp/bench/bench.janet omp|rust ...`)
    examples/cells/                  example extension cells

## Ownership

Odin owns everything that is a security or resource boundary: process lifecycle, transport,
cancellation, credentials (secrets never reach Janet), durable storage, resource limits,
permission enforcement for tools, and approval of behavior changes. Janet owns behavior: the
agent loop, protocol lanes, context and compaction, tools, commands, sessions, the TUI and
extension cells. A cell, an extension or a generated definition cannot change the native
boundary.

## Data

- OMP's data stays where OMP keeps it. `agent/config.janet` `data-dirs` is the one resolver
  for it, and the host runs the same code at startup. The config root is `~/.omp`;
  `$PI_CONFIG_DIR` renames it, still under HOME. A profile (`$OMP_PROFILE`, else `$PI_PROFILE`)
  lives at `~/.omp/profiles/<name>`. The agent dir is `<root>/agent`, which
  `$PI_CODING_AGENT_DIR` replaces for the default profile; `~` is not expanded. `sessions/`,
  `blobs/` and `agent.db` go under `$XDG_DATA_HOME/omp` once that directory exists. The agent
  dir also holds `config.yml`, `models.yml`, `mcp.json`, `extensions/`, `agents/` and
  `PERSONALITY.md`. The project's `.omp/` sits over it.
- Native-only state lives under `$OMP_DATA` (default `~/.omp/native`): `daemon.sock`,
  `checkpoints/`, `generations/`, `worktrees/`, `grammars/`, an extra `mcp.json`, and
  `migrated.json` (what `omp migrate` converted). Sessions are OMP's.
- The approval key is at `$OMP_APPROVAL_KEY_FILE` (default `~/.config/omp/approval.key`,
  mode 0600). It is read natively, and Janet cannot open it.

## Migrating from OMP

Nothing needs converting. Point `omp` at the same HOME, or set the same `PI_CONFIG_DIR`,
profile and `PI_CODING_AGENT_DIR`. It then picks up OMP's sessions (`--continue`,
`--resume`), settings, `models.yml` providers, MCP servers, skills, rules, commands and
context files, plus the API keys and OAuth logins in `agent.db`. Keys sealed with OMP's OS
keychain are not used. They are reported as gaps, and `omp login` stores a new key.
Unsupported surfaces (plugins and marketplaces, browser automation, some discovery sources) are listed in `LEDGER.md`.

The executable was earlier Prime Agent's `odin-port` (history in `PRIME-LEDGER.md`). Its own
formats are gone: `run`/`chat` (use `omp -p` and the TUI), the daemon's JDN session logs
under `$OMP_DATA/sessions`, `omp import` and `$OMP_DATA/providers.jdn` (and the
`prime-inference` provider with `PRIME_API_KEY`). Convert such data once with
`omp migrate`: it lists what it would convert, and `omp migrate --apply` writes it. Each
JDN log becomes a new OMP session of the directory you run it in; each Rust session named
on the command line (a file, or an id under `$PRIME_AGENT_CODING_AGENT_DIR`) becomes one of
its recorded directory when that exists here; `providers.jdn` becomes `models.yml` when
that is lossless and no models file exists, else it prints what to add. Originals are not
touched, a re-run skips what was migrated, and `omp -r ID` resumes a migrated session.
Checkpoints of the old daemon sessions stay under `$OMP_DATA/checkpoints/<name>` and are
not attached to the new sessions. A `prime-inference` user can declare it in `models.yml`
(`baseUrl: https://api.pinference.ai/api/v1`, `api: openai-completions`,
`apiKey: PRIME_API_KEY`). Some Prime-era names are still accepted:

- Worktree merge branches are now `omp/worktree/<name>`. A worktree that was already merged
  to `prime-agent/worktree/<name>` keeps that branch.
- Generation approvals made under the old label still verify, for the same source hash and
  capabilities. New approvals are signed `omp generation`.
- The checkpoint sweep removes leftover `.prime-write-*` files as well as `.omp-write-*`.
