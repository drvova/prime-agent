# AGENTS.md

Development rules for this repository. Every contributor (human or agent) reads this
before working here. `.cursor/BUGBOT.md` mirrors it for review: change both together.

## What is here

One native coding agent, one executable: an Odin host with the agent written in embedded
Janet.

| Directory | Product | Its own docs |
| --- | --- | --- |
| `omp/` | `omp`, a port of OMP ([oh-my-pi](https://github.com/can1357/oh-my-pi)) on OMP's own `~/.omp` data | `omp/README.md`, `ARCHITECTURE.md`, `CELLS.md`, `LEDGER.md` |

The Rust Prime Agent (`crates/`, `vendor/`, its installers and release workflows) and its
Odin + Janet port (`odin-port/`, `prime-odin`) used to live here and were removed; both
remain in git history. Installed Rust copies update from release channels, never from this
tree. Nothing in `omp/` builds from either.

## Repository

- **Never set git identity for commits to this repo's history.** Do not set
  `user.name`/`user.email` (config or `-c`) or the `GIT_AUTHOR_*`/`GIT_COMMITTER_*`
  name and email variables. Commits carry the identity of the ambient git config; if one
  fails for a missing identity, report it instead of adding config.
- **Never add `Co-authored-by` trailers**: they misattribute commits to unrelated accounts.
- PRs target `main`. `.github/workflows/omp.yml` builds `omp` from source and runs its full
  suite.

## Ownership

- Odin owns memory, concurrency, network, filesystem, processes, terminal, storage,
  credentials, permissions and isolation. Janet owns agent execution, provider protocols,
  tools, cells, skills, context, hooks, commands and self-improvement.
- Janet never holds a credential's value: credentials are bound natively to the origins
  they may reach.
- No Bun, Node, TypeScript, Python or Rust at run time. Native work goes through mature
  C libraries (libcurl, SQLite, zlib, tree-sitter) behind one binding each.
- Self-improvement is measurable, reversible and cannot weaken a native policy.
- `omp/ARCHITECTURE.md` states the rules in detail; it wins where it is more specific than
  this file.

## Design

Keep it minimal and conceptually whole:

- Small, orthogonal primitives that compose. Implement once, compose everywhere: one
  authoritative implementation for every responsibility, operation, protocol and
  contract. Extend an existing primitive rather than adding a parallel one.
- Declare a contract once and derive its schema, validation, configuration,
  documentation, registration and dispatch from the executable definition.
- Organize code by responsibility, with explicit ownership, high cohesion, low coupling
  and behavior kept local. Separate stable infrastructure (Odin) from programmable
  behavior (Janet). Prefer reversible lifecycle management (cells) where it fits.
- Every abstraction earns its existence by removing real complexity: no redundant
  wrappers, duplicated logic, speculative abstractions or needless indirection.
- Understand the system before changing it and fix root causes. Minimize conceptual
  complexity, not merely lines.

## Change hygiene

- One logical change per PR; a fix rides with the change that introduced it when it can.
- Name modules for what they own. Comments say what the code cannot, never history.
- Do not commit one-off scripts, evidence logs, reports or generated output that no code,
  test or workflow reads. Put one-off results in the PR body with the command that made
  them.
- Slices, decisions and known gaps are recorded in `omp/LEDGER.md`, newest first.

## Tests and QA

- Every change runs the full suite before it is reported done:
  `OMP_TEST=1 omp/build.sh && OMP_BIN=$PWD/omp-bin omp/run-tests.sh` (`omp/README.md` has
  the build).
- A bug fix comes with a regression test that fails without the fix. One discriminating
  test per behavior change; prefer whole-value comparisons over field-by-field checks.
- Tests wait for observable readiness, never fixed sleeps or retry-until-green loops; they
  use isolated ports and temporary paths and restore shared state.
- A new test file must be run by `omp/run-tests.sh`.
- A change is reviewed independently before it merges, and the review's findings are
  fixed or answered in the PR.
- Kill only processes you started, by PID.
