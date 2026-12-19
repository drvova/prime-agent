#!/usr/bin/env bash
# Release tarball of the native omp: omp/package.sh [out-dir] (default ./dist).
#   dist/omp-<version>-linux-<arch>.tar.gz: bin/omp (the agent image embedded, see
#   omp/agent_image.odin), README, LICENSE, NOTICE and licenses/ of what the binary contains.
# Builds with omp/build.sh (same requirements; OMP_BUILD_MODE defaults to -o:speed here,
# the tests' switches are left out),
# checks that the embedded image is reproducible from the sources, then smoke-tests the
# packaged binary from a temporary directory with a clean HOME (the loopback model of
# omp/bench/bench.janet, run by the Janet CLI: $JANET, default `janet` on PATH, v1.43.1).
# omp/package.sh --smoke TARBALL repeats only the test.
#
# Runtime dependencies (dynamically linked; Janet and the Odin runtime are static):
# glibc, libcurl >= 7.81 (libcurl.so.4, with its TLS library), libsqlite3, zlib. Debian/Ubuntu:
# libcurl4t64 (libcurl4 before Ubuntu 24.04) libsqlite3-0 zlib1g. Build releases on the
# oldest distribution to support: a binary built under Nix points at /nix/store libraries
# and loader.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
repo=$(cd "$here/.." && pwd)

smoke() {
  local tarball=$1 dir port server status
  dir=$(mktemp -d)
  trap 'kill "${server:-0}" 2>/dev/null || true; rm -rf "$dir"' RETURN
  tar -xzf "$tarball" -C "$dir"
  local omp
  omp=$(echo "$dir"/omp-*/bin/omp)
  mkdir -p "$dir/home/data" "$dir/work"
  port=$((20000 + RANDOM % 20000))
  # Nothing of the caller's environment: no OMP_ROOT, keys or settings.
  run() { (cd "$dir/work" && env -i PATH=/usr/bin:/bin HOME="$dir/home" TMPDIR="$dir" OMP_DATA="$dir/home/data" \
            SMOKE_KEY=smoke "$omp" "$@") }
  run --version | grep -q '^omp ' || { echo "smoke: --version failed" >&2; return 1; }
  run models anthropic > "$dir/models.txt"
  head -3 "$dir/models.txt"
  grep -q '^anthropic/' "$dir/models.txt" || { echo "smoke: models lists no anthropic model" >&2; return 1; }
  local janet=${JANET:-janet}
  command -v "$janet" > /dev/null || { echo "smoke: no Janet CLI ($janet); set JANET" >&2; return 1; }
  "$janet" "$here/bench/bench.janet" --serve "$port" "$dir/server.jsonl" & server=$!
  for _ in $(seq 100); do (exec 3<>"/dev/tcp/127.0.0.1/$port") 2>/dev/null && break; sleep 0.05; done
  mkdir -p "$dir/home/.omp/agent"
  printf 'providers:\n  smoke:\n    baseUrl: http://127.0.0.1:%s/v1\n    apiKey: SMOKE_KEY\n    api: openai-completions\n    models:\n      - id: bench\n        contextWindow: 131072\n        maxTokens: 8192\n' \
    "$port" > "$dir/home/.omp/agent/models.yml"
  local out
  out=$(run -p --model smoke/bench "[bench:hello:smoke-1] hi" 2>&1) || { echo "$out" >&2; return 1; }
  grep -q "Hello from the bench model." <<<"$out" || { echo "smoke: -p: $out" >&2; return 1; }
  # A tool turn: read, edit and bash in a session worker loaded from the embedded image.
  printf 'name = bench\nmax_retries = 3\ntimeout = 30\n' > "$dir/work/config.ini"
  printf "grep -qx 'max_retries = 5' config.ini || { echo CHECK FAIL; exit 1; }\necho CHECK OK\n" > "$dir/work/check.sh"
  out=$(run -p --model smoke/bench "[bench:edit:smoke-2] Do the benchmark task in this workspace." 2>&1) || { echo "$out" >&2; return 1; }
  grep -qx 'max_retries = 5' "$dir/work/config.ini" || { echo "smoke: edit task: $out" >&2; return 1; }
  echo "smoke test passed: $tarball"
}

if [ "${1:-}" = "--smoke" ]; then
  smoke "$2"
  exit
fi

out=$(mkdir -p "${1:-$repo/dist}" && cd "${1:-$repo/dist}" && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
OMP_BUILD_MODE=${OMP_BUILD_MODE:--o:speed} OMP_IMAGE_OUT="$work/agent.image" "$here/build.sh" "$work/omp"
# The tests' switches (main.odin TEST_SWITCHES) are not in a release.
if grep -aqE 'OMP_(APPROVE_WITHOUT_TTY|WEB_ALLOW_LOOPBACK|OAUTH_ENDPOINTS)' "$work/omp"; then
  echo "the release build contains the tests' switches" >&2; exit 1
fi
# The embedded image is what the sources give: rebuilt by the packaged binary, byte for byte.
env -i PATH=/usr/bin:/bin OMP_ROOT="$here" "$work/omp" --build-image "$work/again.image"
cmp "$work/agent.image" "$work/again.image" || { echo "the agent image is not reproducible" >&2; exit 1; }

version=$("$work/omp" --version | awk '{print $2}')
name=omp-$version-linux-$(uname -m)
stage=$work/$name
mkdir -p "$stage/bin" "$stage/licenses"
cp "$work/omp" "$stage/bin/omp"
command -v strip > /dev/null && strip "$stage/bin/omp"
cp "$repo/LICENSE" "$stage/LICENSE"
cp "$here/agent/agents/LICENSE" "$stage/licenses/oh-my-pi.LICENSE"
cp "$here/licenses/janet.LICENSE" "$stage/licenses/janet.LICENSE"
odin_root=$(dirname "$(command -v odin)")
[ -f "$odin_root/LICENSE" ] && cp "$odin_root/LICENSE" "$stage/licenses/odin.LICENSE"
cat > "$stage/NOTICE" <<'EOF'
omp (native) — Odin host with embedded Janet. LICENSE is this project's MIT license.

Included in bin/omp:
- Prompts, bundled agent definitions (task, scout, reviewer, security-reviewer, sonic), the
  LSP server table, and the model catalog are adapted from oh-my-pi (OMP),
  https://github.com/can1357/oh-my-pi, MIT License, Copyright (c) 2025 Mario Zechner,
  (c) 2025-2026 Can Bölük, (c) 2026 Stencil Labs, Inc. (licenses/oh-my-pi.LICENSE).
- Janet v1.43.1, statically linked, MIT License, Copyright (c) Calvin Rose and contributors
  (licenses/janet.LICENSE).
- The Odin core library, zlib license, Copyright (c) Ginger Bill (licenses/odin.LICENSE).
- Design principles from Nodecode (MIT), https://github.com/nodecode-ai/nodecode,
  independently implemented.

Linked dynamically at runtime, not included: libcurl (curl license), SQLite (public domain),
zlib (zlib license), and the C library.
EOF
cat > "$stage/README" <<EOF
omp $version — native coding agent (Odin + Janet), a port of oh-my-pi (OMP).

Install: put bin/omp on PATH. It is self-contained: the agent is embedded, nothing is read
from the install directory. Runtime libraries: glibc, libcurl >= 7.81, libsqlite3, zlib
(Debian/Ubuntu: apt install libcurl4t64 libsqlite3-0 zlib1g; libcurl4 before Ubuntu 24.04).

  omp                       interactive session in the current directory
  omp -p "prompt"           print mode: answer and exit
  omp --model provider/id   choose the model (omp models lists them)
  omp --help                every flag and command

Keys and settings are OMP's: ~/.omp/agent (models.yml, config.yml, agent.db) and the
providers' environment variables (ANTHROPIC_API_KEY, OPENAI_API_KEY, ...); PI_CONFIG_DIR,
OMP_PROFILE and PI_CODING_AGENT_DIR select them as in OMP. Native state (generations,
checkpoints, daemon socket) lives under \$OMP_DATA (default ~/.omp/native); the approval key
under ~/.config/omp (\$OMP_APPROVAL_KEY_FILE).
OMP_ROOT=DIR loads the agent from the sources in DIR/agent instead (development).
EOF
tarball=$out/$name.tar.gz
tar -czf "$tarball" -C "$work" "$name"
echo "$tarball"
smoke "$tarball"
