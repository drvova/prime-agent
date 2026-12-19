# AGENTS.md

Development rules for this repository. Every contributor (human or agent) reads this
before working here. `.cursor/BUGBOT.md` mirrors it for review: change both together.

## What is here

Two native coding agents, each one executable: an Odin host with the agent written in
embedded Janet.

| Directory | Product | Its own docs |
| --- | --- | --- |
| `omp/` | `omp`, a port of OMP ([oh-my-pi](https://github.com/can1357/oh-my-pi)) on OMP's own `~/.omp` data | `omp/README.md`, `ARCHITECTURE.md`, `CELLS.md`, `LEDGER.md` |
| `odin-port/` | `prime-odin`, a port of Prime Agent | `odin-port/README.md`, `ARCHITECTURE.md`, `LEDGER.md` |

The Rust Prime Agent that used to live here (`crates/`, `vendor/`, its installers and
release workflows) was removed; it remains in git history, and installed copies update
from release channels, never from this tree. Nothing in either port builds from it.

The two ports share no code. A change to one does not touch the other's directory; the
repository-level files (this one, the README, `.github/`) name both.

## Repository

- **Never set git identity for commits to this repo's history.** Do not set
  `user.name`/`user.email` (config or `-c`) or the `GIT_AUTHOR_*`/`GIT_COMMITTER_*`
  name and email variables. Commits carry the identity of the ambient git config; if one
  fails for a missing identity, report it instead of adding config.
- **Never add `Co-authored-by` trailers**: they misattribute commits to unrelated accounts.
- PRs target `main`. Each port's workflow (`.github/workflows/omp.yml`,
  `.github/workflows/odin-janet.yml`) builds it from source and runs its full suite.

## Ownership (both ports)

- Odin owns memory, concurrency, network, filesystem, processes, terminal, storage,
  credentials, permissions and isolation. Janet owns agent execution, provider protocols,
  tools, cells, skills, context, hooks, commands and self-improvement.
- Janet never holds a credential's value: credentials are bound natively to the origins
  they may reach.
- No Bun, Node, TypeScript, Python or Rust at run time. Native work goes through mature
  C libraries (libcurl, SQLite, zlib, tree-sitter) behind one binding each.
- Self-improvement is measurable, reversible and cannot weaken a native policy.
- Each port's `ARCHITECTURE.md` states its own rules in detail; it wins where it is more
  specific than this file.

## Design

Keep each port minimal and conceptually whole:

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
- Each port records slices, decisions and known gaps in its `LEDGER.md`, newest first.

## Tests and QA

- Every change runs its port's full suite before it is reported done:
  `OMP_TEST=1 omp/build.sh && OMP_BIN=$PWD/omp-bin omp/run-tests.sh` for `omp`,
  `odin-port/run-tests.sh` with `PRIME_ODIN` for `prime-odin` (each README has the build).
- A bug fix comes with a regression test that fails without the fix. One discriminating
  test per behavior change; prefer whole-value comparisons over field-by-field checks.
- Tests wait for observable readiness, never fixed sleeps or retry-until-green loops; they
  use isolated ports and temporary paths and restore shared state.
- A new test file must be run by the port's runner.
- A change is reviewed independently before it merges, and the review's findings are
  fixed or answered in the PR.
- Kill only processes you started, by PID.
