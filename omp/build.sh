#!/usr/bin/env bash
# Builds the native omp executable: omp/build.sh [out] (default ./omp-bin next to this script's parent).
# Needs: odin (pinned dev-2026-12) on PATH, omp/libjanet.a (Janet v1.43.1 static library),
# libcurl, zlib, SQLite 3 (libsqlite3, sqlite.odin) and tree-sitter >= 0.25 (libtree-sitter,
# treesitter.odin; grammars are loaded at run time from OMP_GRAMMAR_PATH) development libraries. OMP_LDFLAGS adds
# linker flags, e.g. "-L$SQLITE/lib -Wl,-rpath,$SQLITE/lib" where a library is not on the
# default search path (Nix: SQLITE=$(nix build nixpkgs#sqlite.out --no-link --print-out-paths)).
#
# Two stages: the first executable writes the precompiled agent (`omp --build-image`, from
# omp/agent), the second embeds it (agent_image.odin), so the result runs from any directory
# without OMP_ROOT. OMP_IMAGE_OUT=FILE keeps a copy of the image. OMP_BUILD_STAGES=1 builds
# only the first stage (no image: the executable loads agent/ from OMP_ROOT or its directory).
# OMP_TEST=1 compiles in the tests' switches (main.odin test_switches), which run-tests.sh
# needs; every other build, including package.sh's, leaves them out.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
out=${1:-$here/../omp-bin}
[ -f "$here/libjanet.a" ] || { echo "missing $here/libjanet.a (build Janet v1.43.1, copy build/libjanet.a)" >&2; exit 2; }
test_switches=false
[ "${OMP_TEST:-}" = 1 ] && test_switches=true
build() {
  odin build "$here" "$@" ${OMP_BUILD_MODE:--debug} -vet -strict-style -define:OMP_TEST_SWITCHES=$test_switches \
    -extra-linker-flags:"-lm -ldl -lpthread ${OMP_LDFLAGS:-}"
}
if [ "${OMP_BUILD_STAGES:-2}" = 1 ]; then
  build -out:"$out"
  exit 0
fi
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
build -out:"$work/omp-stage1"
# A clean environment: nothing of the builder's (HOME, keys, OMP_*) can reach the image.
env -i PATH=/usr/bin:/bin OMP_ROOT="$here" "$work/omp-stage1" --build-image "$work/agent.image"
[ -z "${OMP_IMAGE_OUT:-}" ] || cp "$work/agent.image" "$OMP_IMAGE_OUT"
build -out:"$out" -define:OMP_IMAGE="$work/agent.image"
