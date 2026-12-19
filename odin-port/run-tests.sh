#!/usr/bin/env bash
# Runs every Janet test in a fresh host VM with all agent modules loaded.
set -euo pipefail
cd "$(dirname "$0")"
HOST=$(realpath "${PRIME_ODIN:-../prime-odin}")
export PRIME_ODIN=$HOST PRIME_TEST_PORT=${PRIME_TEST_PORT:-18471} PRIME_TEST_KEY=test-secret
export PRIME_CREDENTIAL_BINDINGS="PRIME_TEST_KEY=http://127.0.0.1:$PRIME_TEST_PORT"
# The Prime Inference credential (native/credential-scope) is the test key in tests.
export PRIME_INFERENCE_CREDENTIAL=PRIME_TEST_KEY
# Scratch space: each test's stderr and the agent directory below.
KEYS=$(mktemp -d)
trap 'rm -rf "$KEYS"' EXIT
export PRIME_WEB_ALLOW_LOOPBACK=yes  # the web fixtures are served on loopback
# Test-only approvals: confirmations are answered yes without a terminal.
export PRIME_APPROVE_WITHOUT_TTY=yes
# No settings.json of the user's (~/.prime/agent) reaches the tests; tests/settings.janet sets its own.
export PRIME_AGENT_CODING_AGENT_DIR="$KEYS/agent"
# No test fetches the live model catalog; tests/catalog-refresh.janet serves its own on loopback.
export PI_OFFLINE=1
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
