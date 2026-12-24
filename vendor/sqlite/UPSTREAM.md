# SQLite 3.54.1, vendored

`sqlite3.c` is the unmodified amalgamation from
https://sqlite.org/2026/sqlite-amalgamation-3540100.zip (the archive's SHA3-256 is
`92281c86e2957f9b9305890f9ac04204caa7b677cc868dc326d942689df28e30`), the version the Rust
releases bundled. SQLite is in the public domain.

`make odin-check` compares it with `MANIFEST.sha256` and compiles it into
`target/odin/sqlite3.a`, which `odin/sqlite` links, so that every platform runs this version and
none needs a system library.

What the build sets, and why:

- `SQLITE_THREADSAFE=1`: the store reads on many threads.
- `HAVE_USLEEP=1`: a wait for another process's lock sleeps milliseconds; without it, whole
  seconds.
- `SQLITE_OMIT_LOAD_EXTENSION`: the store loads no code.

To move to a new version, replace the file from the new archive, and its line in
`MANIFEST.sha256` and the facts above with it.
