#!/usr/bin/env bash
# Builds the native omp executable: omp/build.sh [out] (default ./omp-bin next to this script's parent).
# Needs: odin (pinned dev-2026-12) on PATH, omp/libjanet.a (Janet v1.43.1 static library),
# libcurl, zlib and SQLite 3 (libsqlite3, sqlite.odin) development libraries. OMP_LDFLAGS adds
# linker flags, e.g. "-L$SQLITE/lib -Wl,-rpath,$SQLITE/lib" where a library is not on the
# default search path (Nix: SQLITE=$(nix build nixpkgs#sqlite.out --no-link --print-out-paths)).
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
out=${1:-$here/../omp-bin}
[ -f "$here/libjanet.a" ] || { echo "missing $here/libjanet.a (build Janet v1.43.1, copy build/libjanet.a)" >&2; exit 2; }
exec odin build "$here" -out:"$out" ${OMP_BUILD_MODE:--debug} -vet -strict-style \
  -extra-linker-flags:"-lm -ldl -lpthread ${OMP_LDFLAGS:-}"
