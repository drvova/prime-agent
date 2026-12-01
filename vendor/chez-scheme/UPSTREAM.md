# Chez Scheme 10.4.1, vendored

The sources `crates/pa-chez` builds and embeds. Every file here except this one,
`MANIFEST.sha256` and `.gitattributes` (which keeps git from converting line endings, so a
checkout is byte-exact on every platform) is an **unmodified** upstream file; files the build
does not need are left out, never edited. `MANIFEST.sha256` lists each kept file with its SHA-256, and
`crates/pa-chez/tests/manifest.rs` fails when a file differs from its entry, an entry's file is
missing, or a file has no entry.

## Upstream

| Tree | Repository | Commit |
| --- | --- | --- |
| Chez Scheme (tag `v10.4.1`) | https://github.com/cisco/ChezScheme | `e95a7efbafa2cf3bd5343ea542e6bc909a7ab2c4` |
| `lz4` submodule (LZ4 1.10) | https://github.com/lz4/lz4 | `ebb370ca83af193212df4dcbadcc5d87bc0de2f0` |
| `nanopass` submodule | https://github.com/nanopass/nanopass-framework-scheme | `bb47b5695a5bffdfd4d99ec9b349f0864b08e0d4` |
| `stex` submodule | https://github.com/dybvig/stex | `afa607564a5662ffd748e824801277a6b5a3d11c` |
| `zlib` submodule (zlib 1.3.2) | https://github.com/madler/zlib | `da607da739fa6047df13e66a2af6b8bec7c2a498` |
| `zuo` submodule | https://github.com/racket/zuo | `a288cbfe350403899311ca7d8267d570e781ed2c` |

## What the build uses

`./configure --threads --disable-x11 --disable-curses` then `make` (no installed Scheme is
needed: the build bootstraps from the portable-bytecode boot files in `boot/pb`), or
`build.bat` for MSVC. `crates/pa-chez/build.rs` runs it on a copy of this tree in `OUT_DIR`.
The upstream tree is 1,167 tracked files and 36.2 MB; 397 files and 14.5 MB are kept.

## What was left out, and why

- Documentation, release engineering and packaging: `csug/`, `release_notes/`, `archive/`,
  `rpm/`, `pkg/`, `wininstall/`, `newrelease`, `maketarball`, `CHARTER.md`,
  `CONTRIBUTING.md`, `IMPLEMENTATION.md`, upstream CI and git metadata (`.github/`,
  `.gitignore`, `.gitattributes`, `.gitmodules`, and the submodules' equivalents).
- Tests and examples: `mats/`, and `examples/` except `examples/build.zuo`, which
  `s/build.zuo` requires when it loads.
- `unicode/UNIDATA/` and the scripts that regenerate `unicode/unicode-char-cases.ss` and
  `unicode/unicode-charinfo.ss` from it (`extract-*.ss`, `unicode-data.ss`, `get-UNIDATA`,
  `Makefile`); the build includes only the two generated files.
- `stex/` except `Mf-stex` (`configure` checks that it exists) and `ReadMe` (stex's license):
  stex formats the documentation, which is not built.
- `nanopass/`: its tests, docs, `test-all.ss`, `LOG`, `TODO`.
- `zuo/`: its tests and docs (`tests/`, `zuo-doc/`).
- `zlib/`: everything but the library sources, its Unix and Windows (`win32/`) build files,
  `test/example.c` and `test/minigzip.c` (zlib's `static` target, which the Chez build runs,
  compiles them), `README` and `LICENSE`.
- `lz4/`: everything but `lib/` (the library Chez builds), `Makefile.inc` (`lib/Makefile`
  includes it), `README.md` and the licenses. The files left out include the GPL-2.0-licensed
  programs and tests; every kept LZ4 file is BSD-2-Clause.

## Licenses

| Component | License | File |
| --- | --- | --- |
| Chez Scheme | Apache-2.0 | `LICENSE`, `NOTICE` |
| zlib | Zlib | `zlib/LICENSE` |
| LZ4 library | BSD-2-Clause | `lz4/lib/LICENSE` (`lz4/LICENSE` explains the split) |
| Nanopass framework | MIT | `nanopass/Copyright` |
| Zuo (build tool only) | MIT or Apache-2.0 | `zuo/LICENSE.txt` |
| stex (`Mf-stex` only, unused by the build) | MIT | `stex/ReadMe` |
| Unicode character data (`unicode/unicode-charinfo.ss`, `unicode/unicode-char-cases.ss`) | Unicode-3.0 | not in the upstream tree: `crates/pa-chez/LICENSE-Unicode` |

Chez's `NOTICE` names the Unicode data files its character tables are generated from, but
upstream keeps no license text for them (`unicode/UNIDATA/`, left out above, holds the data
itself). The tables of this release are Unicode 17.0's (U+10940, assigned in 17.0, is a letter
there). The Unicode License V3 that covers Unicode's data files (from Unicode 15.1 on) is kept
beside pa-chez, from https://www.unicode.org/license.txt, rather than added to this tree, which
holds upstream files only.

The repository's third-party notices (`THIRD-PARTY-NOTICES.txt` in a release archive) are
rendered by `scripts/release/assemble_artifacts.py` with cargo-about from the Rust crates linked
into the `prime-agent` binary. cargo-about sees only the Rust crate, so
`scripts/release/about-clarify.toml` gives it pa-chez's files: Chez Scheme's `LICENSE` and
`NOTICE`, Nanopass's, zlib's, LZ4's library license and the Unicode license, each pinned by its
SHA-256.

## Bumping

1. Check out the new tag with its submodules:
   `git clone --recurse-submodules --branch vX.Y.Z https://github.com/cisco/ChezScheme`.
2. Replace this tree with the checkout's tracked files (`git ls-files --recurse-submodules`),
   applying the same exclusions as above, and keep this file and `.gitattributes`.
3. Regenerate the manifest from this directory:
   `find . -type f ! -name MANIFEST.sha256 ! -name UPSTREAM.md ! -path ./.gitattributes | sed 's|^\./||' | LC_ALL=C sort | xargs sha256sum > MANIFEST.sha256`.
4. Update the table above, `CHEZ_VERSION` in `crates/pa-chez/build.rs`, the CI cache key that
   names the version (`.github/actions/restore-chez-build`), and the checksums in
   `scripts/release/about-clarify.toml` of any license file that changed (after reading the
   change).
5. `cargo test -p pa-chez` builds the new tree and runs the manifest check and the sandbox,
   threading, cancellation and heap-cap tests. A file the new build needs that an exclusion
   removed shows up as a build failure; keep it, unmodified.
