#!/usr/bin/env bash
# Runs every Janet test in a fresh host VM with all agent modules loaded.
set -euo pipefail
cd "$(dirname "$0")"
HOST=$(realpath "${PRIME_ODIN:-../prime-odin}")
export PRIME_ODIN=$HOST PRIME_TEST_PORT=${PRIME_TEST_PORT:-18471} PRIME_TEST_KEY=test-secret
export PRIME_CREDENTIAL_BINDINGS="PRIME_TEST_KEY=http://127.0.0.1:$PRIME_TEST_PORT"
mapfile -t MODULES < agent/MODULES  # the single declaration of load order
tests=("$@")
[ ${#tests[@]} -eq 0 ] && tests=(tests/*.janet)
for test in "${tests[@]}"; do
  case "$test" in tests/support.janet|tests/http-server.janet) continue ;; esac
  "$HOST" "${MODULES[@]}" tests/support.janet "$test"
done
