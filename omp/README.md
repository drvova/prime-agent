# omp native

A port of OMP ([oh-my-pi](https://github.com/can1357/oh-my-pi), TypeScript/Bun with Rust
natives) to one native executable: an Odin host with the agent written in embedded Janet.
It reads and writes OMP's own data (`~/.omp`), so it runs next to an OMP install on the same
sessions, settings, models and logins. Linux only for now. Progress, decisions and known gaps
are in [`LEDGER.md`](LEDGER.md); extension cells are described in [`CELLS.md`](CELLS.md); the
design rules are in [`ARCHITECTURE.md`](ARCHITECTURE.md).

## Build

You need Odin (`dev-2026-12`), a static Janet `v1.43.1` library copied to `omp/libjanet.a`,
and the development libraries for libcurl, zlib, SQLite 3 and tree-sitter (>= 0.25).

    omp/build.sh [out]                  # default ./omp-bin; OMP_LDFLAGS adds linker flags;
                                        # OMP_TEST=1 adds the tests' switches
    OMP_BIN=$PWD/omp-bin omp/run-tests.sh [tests/x.janet ...]   # every suite by default
    omp/package.sh [dir]                # release tarball, smoke-tested from a clean HOME
                                        # (its model server needs the Janet CLI: $JANET or janet)
    janet omp/tools/gen-catalog.janet /path/to/oh-my-pi   # regenerate the model catalog

The build has two stages. The first compiles `agent/` into a marshaled image. The second
embeds that image, so `omp` starts in about 15 ms from any directory without the sources.
`OMP_ROOT=omp` loads `agent/` from source instead, which is what the tests use.
`OMP_BUILD_STAGES=1` skips the image. At run time the binary needs glibc, libcurl 4,
libsqlite3 and zlib.

## Run

    omp [flags] [@file...] [prompt...]  # OMP's launch: interactive, or -p for one shot
    omp -c | -r ID                      # continue the newest session or a given one
    omp models [search] | config list|get KEY|path | sessions-list
    omp login PROVIDER [--api-key] | logout PROVIDER
    omp serve | ask | sessions | tui | run | chat     # native daemon and its clients
    omp generations [list]|show|diff|evaluate|approve|activate|rollback|prune   # = /generations
    omp import RUST-SESSION                          # a Rust prime-agent session

`omp --help` lists the flags. Inside a session, `/help` lists the slash commands.

## Layout

    main.odin, janet.odin            host entry, the Janet embedding, the native ABI table
    transport.odin, credentials.odin, oauth.odin, omp_data.odin
                                     libcurl transport, credential bindings, OAuth, OMP keys
    capabilities.odin, worker.odin, process.odin, jobs.odin
                                     the sandboxed eval worker, its native capabilities,
                                     processes, background jobs
    store.odin, session.odin, checkpoints.odin, sqlite.odin, worktree.odin
                                     approvals, durable storage, checkpoints, git worktrees
    terminal.odin, question.odin, image.odin, treesitter.odin, web*.odin, ...
    agent/MODULES                    the load order of the Janet modules (the one declaration)
    agent/*.janet                    the agent: loop, protocols, tools, sessions, TUI, daemon
    agent/cells/                     built-in cells (providers, the model catalog)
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

- OMP's data stays where OMP keeps it. `agent/omp-config.janet` `omp-dirs` is the one resolver
  for it, and the host runs the same code at startup. The config root is `~/.omp`;
  `$PI_CONFIG_DIR` renames it, still under HOME. A profile (`$OMP_PROFILE`, else `$PI_PROFILE`)
  lives at `~/.omp/profiles/<name>`. The agent dir is `<root>/agent`, which
  `$PI_CODING_AGENT_DIR` replaces for the default profile; `~` is not expanded. `sessions/`,
  `blobs/` and `agent.db` go under `$XDG_DATA_HOME/omp` once that directory exists. The agent
  dir also holds `config.yml`, `models.yml`, `mcp.json`, `extensions/`, `agents/` and
  `PERSONALITY.md`. The project's `.omp/` sits over it.
- Native-only state lives under `$OMP_DATA` (default `~/.omp/native`): daemon sessions,
  `daemon.sock`, `checkpoints/`, `generations/`, `worktrees/`, `grammars/`, an extra
  `mcp.json` and `providers.jdn`.
- The approval key is at `$OMP_APPROVAL_KEY_FILE` (default `~/.config/omp/approval.key`,
  mode 0600). It is read natively, and Janet cannot open it.

## Migrating from OMP

Nothing needs converting. Point `omp` at the same HOME, or set the same `PI_CONFIG_DIR`,
profile and `PI_CODING_AGENT_DIR`. It then picks up OMP's sessions (`--continue`,
`--resume`), settings, `models.yml` providers, MCP servers, skills, rules, commands and
context files, plus the API keys and OAuth logins in `agent.db`. Keys sealed with OMP's OS
keychain are not used. They are reported as gaps, and `omp login` stores a new key.
Unsupported surfaces (plugins and marketplaces, browser automation, some discovery sources) are listed in `LEDGER.md`.

The executable was earlier Prime Agent's `odin-port` (history in `PRIME-LEDGER.md`), and some
Prime-era names are still accepted:

- Worktree merge branches are now `omp/worktree/<name>`. A worktree that was already merged
  to `prime-agent/worktree/<name>` keeps that branch.
- Generation approvals made under the old label still verify, for the same source hash and
  capabilities. New approvals are signed `omp generation`.
- The checkpoint sweep removes leftover `.prime-write-*` files as well as `.omp-write-*`.
