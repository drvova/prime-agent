#!/usr/bin/env bash
# Runs every Janet test in a fresh host VM with all agent modules loaded.
set -euo pipefail
cd "$(dirname "$0")"
HOST=$(realpath "${OMP_BIN:-../omp}")
grep -aq OMP_APPROVE_WITHOUT_TTY "$HOST" || { echo "$HOST has no test switches: build it with OMP_TEST=1 omp/build.sh" >&2; exit 2; }
export OMP_BIN=$HOST OMP_TEST_PORT=${OMP_TEST_PORT:-18471} OMP_TEST_KEY=test-secret
export OMP_CREDENTIAL_BINDINGS="OMP_TEST_KEY=http://127.0.0.1:$OMP_TEST_PORT"
# Test-only approvals (main.odin TEST_SWITCHES): answered without a terminal, keyed by a
# throwaway approval key.
KEYS=$(mktemp -d)
trap 'rm -rf "$KEYS"' EXIT
export OMP_WEB_ALLOW_LOOPBACK=yes  # the web fixtures are served on loopback
export OMP_APPROVE_WITHOUT_TTY=yes OMP_APPROVAL_KEY_FILE="$KEYS/approval.key"
mapfile -t MODULES < agent/MODULES  # the single declaration of load order
tests=("$@")
[ ${#tests[@]} -eq 0 ] && tests=(tests/*.janet)
for test in "${tests[@]}"; do
  case "$test" in tests/support.janet|tests/http-server.janet|tests/mcp-server.janet|tests/mcp-http-server.janet) continue ;; esac
  # An error in a fiber that yielded is reported without changing the exit status,
  # so any uncaught error on stderr fails the test too.
  status=0
  "$HOST" "${MODULES[@]}" tests/support.janet "$test" 2>"$KEYS/stderr" || status=$?
  cat "$KEYS/stderr" >&2
  if [ $status -ne 0 ] || grep -qE '^error[: ]' "$KEYS/stderr"; then
    echo "FAILED: $test" >&2
    exit 1
  fi
done
