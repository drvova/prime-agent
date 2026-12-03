# pa-chez

Chez Scheme 10.4.1 embedded in-process: the one crate that owns the unsafe FFI to it. Stock,
unmodified Chez (`vendor/chez-scheme`, see its `UPSTREAM.md`) is built by `build.rs`, linked
statically, and booted from boot files embedded in the binary. A leaf crate: no workspace
dependencies. pa-core's kernel front end (`kernel::scheme::chez`) and its differential harness
(`kernel::scheme::diff`) use it; it is the `eval` kernel's engine on every target.

## Scope

- **Boot.** `boot()` boots the process's one Chez instance once, lazily, from any thread
  (60–80 ms, about 20 MB), so it can run off the critical path. The heap is built on a
  dedicated thread that never runs Scheme again: the thread that builds it becomes Chez's base
  thread, whose thread-local state (parameters, the timer handler) every later thread starts from. Chez installs handlers for `SIGINT`, `SIGQUIT`, `SIGILL`, `SIGFPE`, `SIGBUS`,
  `SIGSEGV` and ignores `SIGPIPE` as it boots; boot saves the process's handlers first and
  puts them back after, so Rust's stack-overflow handler stays in force.
  `set_fatal_exit_hook` registers a hook Chez's fatal path (out of memory, an internal fault)
  calls on the faulting thread before the process aborts, so an embedder can attribute the
  death to the session that thread ran.
- **Threads.** `Activation` activates the current thread for Scheme and deactivates it on drop
  (also when unwinding); activations nest. Chez collects only when every active thread is at
  its rendezvous, so a thread holds an activation only while it runs Scheme. A thread context
  Chez created is destroyed when its thread exits.
- **Sandboxes.** `Sandbox::new` builds a session's environment: a mutable copy of
  `scheme-environment` restricted to a whitelist, plus host functions. Cells run with the
  sandbox as their interaction environment, so `eval`, `interpret`, `compile` and
  `top-level-value` resolve in it; `#%name`, `($primitive name)`, `import`, `library`,
  `foreign-procedure`, `load-shared-object`, `$system-environment`, file and process
  primitives are refused unless whitelisted (`tests/escape.rs`). Dropping a sandbox clears
  every binding it can assign, because Chez never reclaims an environment
  (`tests/reclaim.rs`).
- **Cells.** `Sandbox::run_cell` reads and evaluates a source string's forms in order on the
  current (activated) thread and returns a `CellReport`: the outcome (the written last
  value, Chez's condition text, `Cancelled`, `HeapCapExceeded`, or `StepBudgetExhausted`) and
  what the cell wrote to its own output and error ports. Its input port is empty. The cell runs
  in timer slices of 10,000 ticks; at the end of each it checks its `CancelToken`, the heap cap
  and its `StepBudget`, so a stop lands
  within about 0.1 ms (`tests/cancel.rs`), even in a `dynamic-wind` thunk that never returns:
  a cell does not run in a Chez engine, which leaves and re-enters the cell's `dynamic-wind`s at
  every slice, outside its timer. A stopped cell's `after` thunks do not run.
- **Step budget.** `run_cell` takes a `StepBudget`: the timer ticks the cell may take (about one
  procedure call or loop iteration each; a tight loop takes about a billion a second). The
  runtime counts each finished slice against it (`pa_chez_step_slice`) and stops the cell with
  `StepBudgetExhausted` once it is over, its output kept (`tests/steps.rs`). The budget is a
  shared handle: a host function the cell calls reads `used` and changes the limit, which applies
  from the next slice. Time in a host function or native code takes no ticks.
- **Host functions.** `HostFunction::new(name, Fn(&str) -> Result<String, String>)` is bound
  into the sandboxes given it as a one-argument procedure: string in, string out, an `Err`
  raised in the cell as an error condition with the text as its message, a panic caught and
  raised the same way. The call is a collect-safe foreign call (the thread is deactivated
  during it), so a host function that blocks stalls no other thread (`tests/host_gc.rs`).
- **Collections.** Every session shares the one heap, and Chez's collector stops every active
  thread while it runs, so the runtime's collect-request handler keeps each pause about the
  size of recent allocation, not of the heap (`src/collection.rs`): collections trip every
  32 MiB; the young generations age on Chez's own schedule; once they hold 64 MiB everything
  young moves to the oldest generation in one collection, so a large live set is traced once on
  its way there; and the oldest generation is collected only once it has grown past what it
  held after its last collection plus what moved in live since (at least 64 MiB), or past four
  times what it held then. A session that keeps hundreds of megabytes live therefore pauses
  the others only while that data is new (`tests/collection.rs`); a collection of the oldest
  generation still traces all of it, and comes about once per doubling of the old data.
- **Heap cap.** `set_heap_cap(HeapCap::Bytes(n))` sets a process-wide soft cap: once the heap
  stays above it after a full collection, the cells running stop with `HeapCapExceeded` and
  the next cell runs normally (`tests/heap_cap.rs`).
- **Build.** `build.rs` copies `vendor/chez-scheme` into `OUT_DIR` and runs upstream's build
  (`configure --threads --disable-x11 --disable-curses -m=<machine>`, then `make`; about 5
  minutes on 4 cores), stages `libkernel.a`, zlib, LZ4, `scheme.h` and the boot files, and
  compiles `src/shim.c` (wrappers for `scheme.h`'s macros and the signal save/restore) with
  the `cc` crate.

## Build configuration

- `PA_CHEZ_CACHE_DIR`: a directory of finished Chez builds, one per Chez version, target, and
  digest of `vendor/chez-scheme/MANIFEST.sha256` and the configure arguments. A present entry
  is copied instead of building; a missing one is built and stored (atomically, so concurrent
  builds are safe). CI points it at a directory it caches by those keys.
- `PA_CHEZ_CHECK_ONLY=1`: for type-check-only lanes on a host that cannot build Chez for the
  target. Nothing is built and the crate names a library that does not exist
  (`chez_not_built_check_only`), so `cargo check` and `cargo clippy` pass and any link fails.
  A build script cannot tell `cargo check` from `cargo build` (cargo runs it once for both),
  so the opt-out is explicit; it can never produce a binary without Chez.

Targets and their build routes:

| Rust target | Chez machine | Route | Status | CI-tested | Shipped |
| --- | --- | --- | --- | --- | --- |
| `x86_64-unknown-linux-gnu` | `ta6le` | `configure` + `make` | verified | the test shards on ubuntu-24.04 (pa-chez's and pa-core's tests), and `chez-release-linux` in the release's Ubuntu 22.04 container | yes |
| `aarch64-unknown-linux-gnu` | `tarm64le` | `configure` + `make` (native), `--cross CC= AR= RANLIB=` from the `cc` crate (cross) | verified (native) | `chez-targets` on ubuntu-24.04-arm, native; `chez-release-linux` in the release's Ubuntu 22.04 container | yes |
| `aarch64-apple-darwin` | `tarm64osx` | `configure` + `make` (native), `--cross CFLAGS+=-arch arm64` (cross) | unverified | `chez-targets` on macos-15, native | yes |
| `x86_64-apple-darwin` | `ta6osx` | `configure` + `make` (native), `--cross CFLAGS+=-arch x86_64` (cross) | unverified | `chez-targets` on macos-15 (arm64): cross-built, tests run under Rosetta 2 | yes |
| `x86_64-pc-windows-gnu` | `ta6nt` | `configure --cross --toolprefix=x86_64-w64-mingw32-` + `make` | unverified | not built: `windows-cross` type-checks with `PA_CHEZ_CHECK_ONLY=1` | no (not a release target) |
| `x86_64-pc-windows-msvc` | `ta6nt` | `build.bat ta6nt /exe /MD /only /as-is` (`/MT` under `+crt-static`) | verified | `chez-targets` on windows-2022, twice: `/MD` (the release's build), which links `prime-agent` and starts it with its VC runtime DLLs beside it in a container that has no VC runtime, and `+crt-static` `/MT` (fork-release.yml's build), which also links `prime-agent` | yes |

`chez-targets` is the job in `.github/workflows/ci.yml` that builds the route's Chez and runs
`cargo test -p pa-chez` and `cargo test -p pa-core --lib -- kernel::scheme` on the targets no
other job tests the kernel on; both Windows legs also link and start `prime-agent`, the second
with RUSTFLAGS `-C target-feature=+crt-static` (fork-release.yml's static build), the first, the
release's `/MD` build, with release.yml's stock-machine gate (`scripts/release/windows_runtime.py`).
`chez-release-linux` builds both Linux targets inside the release's Ubuntu 22.04 container, runs
pa-chez's tests there, and links `prime-agent`, which must hold Chez's kernel, start, and pass the
release's GLIBC_2.35 symbol gate. The test shards run pa-chez's and pa-core's tests on x86_64
Linux in every wave. Verified means those jobs' legs for the target have passed in a real run.

pa-core depends on this crate on every target, so every `prime-agent` binary links Chez and its
kernel runs on it. The release builds each target with the restored Chez build cache
(`.github/actions/restore-chez-build`), macOS on an arm64 runner, x86_64 as a `--cross` build,
which makes its boot files through a host build of `boot/pb`. Both macOS routes are unverified:
the `chez-targets` macOS legs, which rarely get a runner, are the only place the kernel's tests
run on macOS, and their result is what a macOS release's kernel rests on. windows-gnu is only
type-checked; a windows-gnu binary needs a Chez cross-build no job makes.

On macOS the kernel is compiled for the binary's minimum release (`MACOSX_DEPLOYMENT_TARGET`, or
rustc's default for the target), and on MSVC the shim is compiled with `SCHEME_STATIC`, as the
static kernel is.

## Licenses

What the build compiles into the crate's library and its embedded boot files, with the license
texts the vendored tree keeps for each (`vendor/chez-scheme/UPSTREAM.md` has the full table):

| Component | Where it ends up | License | Text |
| --- | --- | --- | --- |
| Chez Scheme 10.4.1 | `libkernel.a`, `petite.boot`, `scheme.boot` | Apache-2.0 | `vendor/chez-scheme/LICENSE`, and the attributions of `vendor/chez-scheme/NOTICE` |
| Nanopass framework | the compiler in `scheme.boot` | MIT | `vendor/chez-scheme/nanopass/Copyright` |
| zlib 1.3.2 | `libz.a`, linked into the kernel | Zlib | `vendor/chez-scheme/zlib/LICENSE` |
| LZ4 1.10 library | `liblz4.a`, linked into the kernel | BSD-2-Clause | `vendor/chez-scheme/lz4/lib/LICENSE` |
| Unicode character data | the character tables in `petite.boot` | Unicode-3.0 | `LICENSE-Unicode` (this crate) |

The crate's `license` field says so (`MIT AND Apache-2.0 AND Zlib AND BSD-2-Clause AND
Unicode-3.0`), so `cargo deny check licenses` holds it to `deny.toml`'s allowlist like any other
crate. Zuo, which runs the build, and stex are not compiled in. Chez's `NOTICE` names the
Unicode data files its character tables are generated from (`unicode/unicode-charinfo.ss` and
`unicode/unicode-char-cases.ss`); the upstream tree does not carry their license, so this crate
does (`LICENSE-Unicode`, the Unicode License V3 from unicode.org, which covers the data of
Unicode 15.1 and later; Chez 10.4.1's tables are Unicode 17.0's, which a cell can check: U+10940,
assigned in 17.0, is `Lo` there).

The release archives' third-party notices (`scripts/release/assemble_artifacts.py`, cargo-about
over the shipped binary's crates) give pa-chez these files, `NOTICE` included (Apache-2.0 asks
it to travel with the binary), through `scripts/release/about-clarify.toml`: cargo-about scans a
crate's own directory and would find none of them. Each is pinned by its SHA-256, so a changed
file fails the release until the clarification is reviewed again.

## Non-goals

- No reader: cells are plain Chez source text read by Chez's reader. The reader of Steel's
  dialect, its printing and error shapes, keyword arguments and the kernel's functions belong
  to pa-core's front end (`kernel::scheme::chez`).
- No session, kernel or wire knowledge; no policy about which names a sandbox gets (the
  embedder passes the whitelist).
- No per-session memory accounting: Chez counts allocation for the whole process, so the cap
  is process-wide and stops every cell running when it is exceeded. A thread's context keeps no
  count of its own allocation (`bytes-allocated` sums the process's segments; the thread
  context's `alloc-counter` counts only code compiled with `generate-allocation-counts`, never
  the boot files' primitives or the C runtime's allocations), so there is no per-cell
  allocation budget beside the step budget. A single allocation is
  not interruptible (`(make-vector 200000000)` is made before any check runs): callers bound
  allocation sizes themselves.
- No interrupting a host function: a cancelled cell stops once its host call returns.
- No Windows console-control handling: on Windows, Chez's boot registers a console control
  handler (`SetConsoleCtrlHandler`) that takes Ctrl-C/Ctrl-Break for Scheme's main thread,
  and its address is private to Chez, so boot cannot remove it. An embedder that handles
  Ctrl-C itself registers its handler after boot (handlers registered later run first).

## Public API

- `boot()`, `BootError`, `set_fatal_exit_hook(fn())`
- `Activation` (`enter`)
- `Sandbox` (`new`, `run_cell`), `SandboxError`, `CellReport`, `CellOutcome`
- `CancelToken` (`new`, `cancel`, `is_cancelled`)
- `StepBudget` (`new`, `unlimited`, `limit`, `set_limit`, `used`, `is_exhausted`)
- `HostFunction` (`new`, `name`), `HostResult`
- `HeapCap`, `set_heap_cap`

Every unsafe call is in this crate; the public API is safe. Internals are private modules.
