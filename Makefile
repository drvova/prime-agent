# Merge gate (AGENTS.md): fmt + clippy + test + release build must pass before every merge.
check:
	cargo fmt --all --check
	cargo clippy --workspace --all-targets -- -D warnings
	cargo test --workspace
	cargo build --release --workspace


# Supply-chain gates — local mirrors of the
# ci.yml workflow jobs. They fail loudly when the tool is missing instead of
# silently skipping the gate.

deny:
	@command -v cargo-deny >/dev/null 2>&1 || { echo "cargo-deny not installed (cargo install cargo-deny --locked)"; exit 1; }
	cargo deny --all-features --workspace check advisories licenses

# Windows cfg-hygiene gate: cross-target check +
# clippy at -D warnings for every crate and test, the local mirror of the
# ci.yml windows-cross job (.github/workflows/ci.yml). Fails loudly when the
# target is missing instead of silently skipping the gate. Both Windows gates
# type-check only, so pa-chez skips its Chez Scheme build there and links
# nothing (PA_CHEZ_CHECK_ONLY, crates/pa-chez/README.md).
windows-cross:
	@rustup target list --installed | grep -q x86_64-pc-windows-gnu || { echo "x86_64-pc-windows-gnu target not installed (rustup target add x86_64-pc-windows-gnu)"; exit 1; }
	PA_CHEZ_CHECK_ONLY=1 cargo check --workspace --target x86_64-pc-windows-gnu --all-targets
	PA_CHEZ_CHECK_ONLY=1 cargo clippy --workspace --target x86_64-pc-windows-gnu --all-targets -- -D warnings

# Windows MSVC cross-check: the release target's own triple (release.yml's
# build-windows job builds x86_64-pc-windows-msvc natively on windows-2022;
# this gate type-checks the same target from a linux host). The check form
# needs MSVC-side C tooling for the native build scripts (ring): cargo-xwin
# wraps the build with the MSVC CRT + clang-cl/llvm-lib, so the gate fails
# loudly when cargo-xwin (or the llvm tools) is missing instead of silently
# skipping. The gnu gate above stays the cheap cfg-hygiene mirror; the
# authoritative msvc build runs on the windows runner.
windows-msvc-cross:
	@rustup target list --installed | grep -q x86_64-pc-windows-msvc || { echo "x86_64-pc-windows-msvc target not installed (rustup target add x86_64-pc-windows-msvc)"; exit 1; }
	@command -v cargo-xwin >/dev/null 2>&1 || { echo "cargo-xwin not installed (cargo install cargo-xwin --locked; it provisions the MSVC CRT + expects clang-cl/llvm-lib on PATH)"; exit 1; }
	PA_CHEZ_CHECK_ONLY=1 cargo xwin check --workspace --target x86_64-pc-windows-msvc --all-targets

# The Odin packages (odin/README.md): each package's tests, and those with threads
# again under AddressSanitizer. A test build type-checks what it imports.
ODIN_FLAGS = -collection:pa=odin -vet -strict-style -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true
ODIN_ASAN_FLAGS = -sanitize:address -debug -define:ODIN_TEST_LOG_LEVEL=info
# SQLite as `odin/sqlite` links it: the vendored release, compared with its
# checksum and built with what vendor/sqlite/UPSTREAM.md says and why.
target/odin/sqlite3.a: vendor/sqlite/sqlite3.c vendor/sqlite/MANIFEST.sha256
	cd vendor/sqlite && shasum -a 256 -c MANIFEST.sha256
	mkdir -p target/odin
	clang -c -O2 -fPIC -DSQLITE_THREADSAFE=1 -DHAVE_USLEEP=1 -DSQLITE_OMIT_LOAD_EXTENSION vendor/sqlite/sqlite3.c -o target/odin/sqlite3.o
	rm -f $@
	ar rcs $@ target/odin/sqlite3.o

# Chez Scheme as `odin/chez` links and embeds it: upstream's own build (about 5
# minutes on 4 cores, once), made on a copy of the vendored tree that is named by
# the tree's digest. ZUO_JOBS is its parallelism; it does not know this make's.
CHEZ = target/odin/chez
CHEZ_MACHINE_Linux_x86_64 = ta6le
CHEZ_MACHINE_Linux_aarch64 = tarm64le
CHEZ_MACHINE_Darwin_x86_64 = ta6osx
CHEZ_MACHINE_Darwin_arm64 = tarm64osx
CHEZ_MACHINE = $(CHEZ_MACHINE_$(shell uname -s)_$(shell uname -m))
CHEZ_BUILD = $(CHEZ)/build-$(shell shasum -a 256 vendor/chez-scheme/MANIFEST.sha256 | cut -c1-12)

$(CHEZ)/scheme.boot: vendor/chez-scheme/MANIFEST.sha256
	test -n "$(CHEZ_MACHINE)"
	mkdir -p $(CHEZ_BUILD)
	cp -R vendor/chez-scheme/. $(CHEZ_BUILD)
	cd $(CHEZ_BUILD) && ./configure --threads --disable-x11 --disable-curses -m=$(CHEZ_MACHINE) CFLAGS+=-fPIC
	cd $(CHEZ_BUILD) && env -u MAKEFLAGS -u MFLAGS ZUO_JOBS="$$(getconf _NPROCESSORS_ONLN)" make
	cd $(CHEZ_BUILD)/$(CHEZ_MACHINE) && cp zlib/libz.a lz4/lib/liblz4.a $(CURDIR)/$(CHEZ)
	cd $(CHEZ_BUILD)/$(CHEZ_MACHINE)/boot/$(CHEZ_MACHINE) && \
		cp libkernel.a scheme.h petite.boot $(CURDIR)/$(CHEZ) && cp scheme.boot $(CURDIR)/$@

$(CHEZ)/shim.a: odin/chez/shim.c $(CHEZ)/scheme.boot
	clang -c -O2 -fPIC -Wall -Werror -I$(CHEZ) odin/chez/shim.c -o $(CHEZ)/shim.o
	ar rcs $@ $(CHEZ)/shim.o

# The vendored Chez is upstream's, unmodified: every file is as the manifest says,
# and none is missing or unlisted, but for the three that are this repository's.
chez-vendored:
	cd vendor/chez-scheme && shasum -a 256 -c MANIFEST.sha256 >/dev/null
	cd vendor/chez-scheme && test "$$(cut -c67- MANIFEST.sha256 | LC_ALL=C sort)" = "$$(find . -type f \
		! -path ./MANIFEST.sha256 ! -path ./UPSTREAM.md ! -path ./.gitattributes | cut -c3- | LC_ALL=C sort)"

odin-check: chez-vendored target/odin/sqlite3.a $(CHEZ)/shim.a
	@command -v odin >/dev/null 2>&1 || { echo "odin not installed (see .github/workflows/odin.yml for the pinned release)"; exit 1; }
	mkdir -p target/odin
	odin test odin/json $(ODIN_FLAGS) -out:target/odin/json
	odin test odin/wire $(ODIN_FLAGS) -out:target/odin/wire
	odin test odin/agent/tests $(ODIN_FLAGS) -out:target/odin/agent
	odin test odin/agent/tests $(ODIN_FLAGS) $(ODIN_ASAN_FLAGS) -out:target/odin/agent-asan
	odin test odin/telemetry $(ODIN_FLAGS) -out:target/odin/telemetry
	odin test odin/telemetry $(ODIN_FLAGS) $(ODIN_ASAN_FLAGS) -out:target/odin/telemetry-asan
	odin test odin/sources $(ODIN_FLAGS) -out:target/odin/sources
	odin test odin/sources $(ODIN_FLAGS) $(ODIN_ASAN_FLAGS) -out:target/odin/sources-asan
	odin test odin/store $(ODIN_FLAGS) -out:target/odin/store
	odin test odin/store $(ODIN_FLAGS) $(ODIN_ASAN_FLAGS) -out:target/odin/store-asan
	odin test odin/chez $(ODIN_FLAGS) -out:target/odin/chez-test
	odin test odin/chez $(ODIN_FLAGS) $(ODIN_ASAN_FLAGS) -out:target/odin/chez-asan

# Lints every workflow file (.github/workflows/ is the one home for
# workflow files).
actionlint:
	@command -v actionlint >/dev/null 2>&1 || { echo "actionlint not installed (see rhysd/actionlint releases)"; exit 1; }
	actionlint .github/workflows/ci.yml .github/workflows/codebase-health.yml .github/workflows/contribution-gate.yml \
		.github/workflows/continuous.yml .github/workflows/release.yml .github/workflows/windows-runtime-triage.yml \
		.github/workflows/release-prepare.yml .github/workflows/odin.yml

# GLIBC baseline gate (the continuous.yml/release.yml build-gnu jobs): a
# GNU/Linux artifact must not require symbols above GLIBC_2.35, the Ubuntu
# 22.04 release baseline. No-op on non-GNU hosts; the authoritative gate runs
# in CI inside the ubuntu:22.04 build container. POSIX sh throughout: make
# runs recipes with /bin/sh, which is dash on Ubuntu (no [[ ]], no ==).
glibc-gate:
	@case "$(TARGET)" in *-linux-gnu) \
		if ! objdump -T "$(GLIBC_BINARY)" >/dev/null 2>&1; then \
			echo "glibc-gate: unable to inspect $(GLIBC_BINARY) with objdump (build and split first)" >&2; exit 1; \
		fi; \
		syms="$$(objdump -T "$(GLIBC_BINARY)" | grep -o 'GLIBC_[0-9.]*' || true)"; \
		if [ -z "$$syms" ]; then \
			echo "glibc-gate: no GLIBC symbols found in $(GLIBC_BINARY) - refusing to pass without evidence" >&2; exit 1; \
		fi; \
		max_glibc="$$(printf '%s\n' "$$syms" | sort -Vu | tail -1)"; \
		echo "highest GLIBC symbol required: $${max_glibc}"; \
		top="$$(printf '%s\nGLIBC_2.35\n' "$$max_glibc" | sort -Vu | tail -1)"; \
		if [ "$$top" != "GLIBC_2.35" ]; then \
			echo "binary requires $${max_glibc}, above the GLIBC_2.35 (Ubuntu 22.04) baseline" >&2; exit 1; \
		fi \
		;; esac

# Local mirror of the release build-job gates:
# release build against the committed lockfile, deterministic tarball assembly,
# then end-to-end verification of the host-target artifact.
VERSION := $(shell sed -n 's/^version *= *"\([^"]*\)".*/\1/p' Cargo.toml | head -1)
TARGET := $(shell rustc -vV | sed -n 's/^host: //p')

# Bundled catalog assets (catalog spec §3.2 layer 2): generated at build
# time, never committed. Release and continuous CI ship the live catalog
# (--network) at one prime-agent-catalog commit per run (`bundle_catalog.py
# resolve-ref`). The local dry-runs default to the offline fixture snapshot
# (it passes the full packer gates); CATALOG_ASSETS_MODE=network switches
# them to the live fetch of the catalog's main.
CATALOG_ASSETS_DIR = target/catalog-assets
CATALOG_ASSETS_MODE ?= fixture
CATALOG_ASSETS_FLAG = --catalog-assets $(CATALOG_ASSETS_DIR)

# Mirror the Linux CI split: Cargo's executable remains unstripped and the
# archive receives a separate shipped ELF plus its detached decoder.
ifneq ($(filter %-unknown-linux-gnu,$(TARGET)),)
RELEASE_BINARY = target/release/dist/prime-agent
RELEASE_DECODER = target/release/dist/prime-agent-$(VERSION)-$(if $(filter aarch64-%,$(TARGET)),linux-arm64,linux-x64).debug.gz
RELEASE_ASSEMBLE_FLAGS = --binary $(RELEASE_BINARY) --decoder $(RELEASE_DECODER)
RELEASE_SPLIT = python3 scripts/release/split_debug.py --binary target/release/prime-agent --shipped $(RELEASE_BINARY) --out target/release/dist --version "$(VERSION)" --target "$(TARGET)"
RELEASE_VERIFY_DECODER = python3 scripts/release/verify_decoders.py target/release/dist
RELEASE_PACKAGE_BUILD = cargo build --release --locked --workspace
RELEASE_PACKAGE_FLAGS = --binary $(RELEASE_BINARY) --decoder $(RELEASE_DECODER) --skip-build
GLIBC_BINARY = $(RELEASE_BINARY)
else
RELEASE_ASSEMBLE_FLAGS =
RELEASE_SPLIT = :
RELEASE_VERIFY_DECODER = :
RELEASE_PACKAGE_BUILD = :
RELEASE_PACKAGE_FLAGS =
endif

# Live-catalog asset generation (network fetch; what release CI ships).
catalog-assets:
	python3 scripts/release/bundle_catalog.py generate --network --out $(CATALOG_ASSETS_DIR)

# Offline asset generation: the synthetic full-gate fixture snapshot.
catalog-assets-fixture:
	python3 scripts/release/bundle_catalog.py generate --fixture --out $(CATALOG_ASSETS_DIR)

release-dry-run:
	cargo build --release --locked --workspace
	$(RELEASE_SPLIT)
	$(MAKE) glibc-gate
	python3 scripts/release/bundle_catalog.py generate --$(CATALOG_ASSETS_MODE) --out $(CATALOG_ASSETS_DIR)
	python3 scripts/release/assemble_artifacts.py \
		--repo-root . --version "$(VERSION)" --target "$(TARGET)" \
		$(RELEASE_ASSEMBLE_FLAGS) $(CATALOG_ASSETS_FLAG) --out-dir target/release/dist
	$(RELEASE_VERIFY_DECODER)
	python3 scripts/release/verify_release.py \
		--dist-dir target/release/dist --version "$(VERSION)" --target "$(TARGET)"

# Local mirror of the continuous.yml build job:
# same release build, but commit-stamped: the tarball carries a package.json
# version manifest and the binary must report "<version>-continuous.<sha>".
GIT_SHA := $(shell git rev-parse HEAD)

continuous-dry-run:
	cargo build --release --locked --workspace
	$(RELEASE_SPLIT)
	$(MAKE) glibc-gate
	python3 scripts/release/bundle_catalog.py generate --$(CATALOG_ASSETS_MODE) --out $(CATALOG_ASSETS_DIR)
	python3 scripts/release/assemble_artifacts.py \
		--repo-root . --version "$(VERSION)" --target "$(TARGET)" \
		--sha "$(GIT_SHA)" $(RELEASE_ASSEMBLE_FLAGS) $(CATALOG_ASSETS_FLAG) --out-dir target/release/dist
	$(RELEASE_VERIFY_DECODER)
	python3 scripts/release/verify_release.py \
		--dist-dir target/release/dist --version "$(VERSION)" --target "$(TARGET)" \
		--sha "$(GIT_SHA)"

# Optional hardening: embed the dependency list in the binary for incident
# response.
audit-build:
	@command -v cargo-auditable >/dev/null 2>&1 || { echo "cargo-auditable not installed (cargo install cargo-auditable --locked)"; exit 1; }
	cargo auditable build --release --locked --workspace

# Packaging dry-run: stage the exe-adjacent release layout, version-pin,
# hash, and tar the artifact under target/release-package. Generates the
# bundled catalog assets first (same modes as the dry-runs above).
package:
	$(RELEASE_PACKAGE_BUILD)
	$(RELEASE_SPLIT)
	python3 scripts/release/bundle_catalog.py generate --$(CATALOG_ASSETS_MODE) --out $(CATALOG_ASSETS_DIR)
	python3 scripts/package_release.py $(RELEASE_PACKAGE_FLAGS) $(CATALOG_ASSETS_FLAG)

# Bundled-catalog gates (scripts/release/test_catalog_assets.py): the
# offline fixture passes the full packer validation, the packer hard-fails
# on missing/invalid assets, network mode is verified against a local HTTP
# server, and the assets land in the tarball layout the installer expects.
catalog-assets-gates:
	python3 scripts/release/test_catalog_assets.py

# The kernel's golden corpus: every corpus cell replayed on the kernel and
# compared with its recorded result (the kernel's own, as last blessed), with
# the report printed; it fails on any cell that differs
# (crates/pa-core/src/kernel/scheme/golden/). BLESS=1 first rewrites the record
# (golden/corpus/expected.jsonl) from the kernel's results: the record's diff
# is the change's list of user-visible differences, reviewed with it.
kernel-golden:
	$(if $(filter 1,$(BLESS)),PA_KERNEL_GOLDEN_BLESS=1,) cargo test --locked -p pa-core --lib -- kernel::scheme::golden::tests::the_kernel_gives_the_corpus_recorded_results --exact --nocapture

# The session kernel measured in process
# (crates/pa-core/src/kernel/scheme/bench.rs): first cells with and without
# a spare engine, compute-heavy cells, and quiet sessions' cell latency beside
# a session that allocates. ARGS passes options (`pa-perf kernel-bench --help`).
# A release build; run it on a quiet machine.
kernel-bench:
	cargo run --release --locked -p pa-perf --bin pa-perf -- kernel-bench $(ARGS)

# Local one-command perf run (crates/pa-perf/README.md documents the
# scenario set): build the release binaries, generate the small corpus,
# bench every scenario 10x, print the table. Run it on a quiet machine —
# the numbers are wall-clock latencies of the interactive surfaces.
perf:
	cargo build --release --locked -p pa-cli --bin prime-agent -p pa-perf --bin pa-perf
	./target/release/pa-perf run --binary target/release/prime-agent \
		--profile small --out target/perf --runs 10
	./target/release/pa-perf report --baseline crates/pa-perf/baseline.json \
		--results target/perf/results/*.json

# The compaction retention verifier
# (crates/pa-core/src/session_engine/compact_session/tests/retention.rs): the
# per-class table of what a compaction keeps of the fixtures' constraints,
# decisions, files, open tasks, failures and goal. `cargo test --workspace`
# runs the same tests; the model-backed half runs only with
# PRIME_AGENT_RETENTION_MODEL=<provider>/<model-id> and that provider's key set.
compaction-retention:
	cargo test --locked -p pa-core --lib compaction_retention -- --nocapture --test-threads=1


# The changelog fold's contract battery (RELEASE-FLOW-PROPOSAL.md §8): the
# fold is the release-PR's changelog half, and the pathspec security case is
# first - a fragment NAME is data, never a git pathspec, so no root-level
# markdown file can ever become a fold deletion candidate.
fold-gates:
	python3 scripts/release/test_fold_changelog.py

# The CI shard tooling's contract battery (ci.yml's PR smoke): the stable
# crc32 assignment under the narrowed selection, the scope-aware summary
# audit, the selection resolver the conditional bins build reads, and the
# fail-safe PR-files mapping the changes job feeds it.
shard-gates:
	python3 scripts/test_ci_test_shard.py
	python3 scripts/test_ci_pr_crates.py

.PHONY: check chez-vendored odin-check deny windows-cross actionlint glibc-gate release-dry-run continuous-dry-run audit-build package catalog-assets catalog-assets-fixture catalog-assets-gates fold-gates shard-gates perf compaction-retention kernel-golden kernel-bench

# Offline packaging contract tests for updaters shipped since Prime Agent 0.6.
legacy-upgrade-gates:
	python3 scripts/release/test_native_compat.py
	python3 scripts/release/test_npm_bridge.py

.PHONY: legacy-upgrade-gates
