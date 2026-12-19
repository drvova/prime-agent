# Review rules

These rules mirror AGENTS.md: update both whenever either changes.

## Ownership and security

- Flag Janet code that reads, holds, logs or forwards a credential's value, or Odin code
  that hands one to Janet. Credentials are bound natively to the origins they may reach.
- Flag a native policy (filesystem roots, access levels, process groups, network origins,
  isolation) that Janet code can widen, or that a cell or a self-improvement generation
  can change without the host's approval.
- Flag a new run-time dependency on Bun, Node, TypeScript, Python or Rust, or a C library
  reached other than through its one binding.

## One implementation per responsibility

- Flag a second implementation of an operation, protocol, contract or policy that already
  has one; the change should extend or reuse the existing primitive.
- Flag contracts written out twice (a schema beside its validator, docs beside dispatch)
  where one should derive from the other.
- Flag wrappers, options or constants with one legal value at every call site, exported
  symbols with no consumer, and checks that repeat an existing check under another
  spelling.

## Changes and tests

- One logical change per PR; a port's change stays inside its directory.
- A bug fix needs a regression test that fails without the fix. Flag tests that sleep for
  a fixed time, retry until green, or share ports and paths with other tests.
- Comments say what the code cannot and describe current behavior, not history.
- Flag committed one-off scripts, logs or generated output that nothing reads.
