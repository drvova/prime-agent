#!/usr/bin/env bash
# Runs every Janet test in a fresh host VM with all agent modules loaded.
# MODULES is the single declaration of load order.
set -euo pipefail
cd "$(dirname "$0")"
HOST=$(realpath "${PRIME_ODIN:-../prime-odin}")
export PRIME_ODIN=$HOST PRIME_TEST_PORT=${PRIME_TEST_PORT:-18471} PRIME_TEST_KEY=test-secret
export PRIME_CREDENTIAL_BINDINGS="PRIME_TEST_KEY=http://127.0.0.1:$PRIME_TEST_PORT"
MODULES=(
  agent/bootstrap.janet agent/contracts.janet agent/json.janet agent/sse.janet
  agent/model.janet agent/providers.janet
  agent/protocols/openai-chat.janet agent/protocols/openai-responses.janet
  agent/protocols/anthropic.janet agent/protocols/gemini.janet agent/cells/providers.janet
  agent/transport.janet
  agent/context.janet agent/loop.janet
)
tests=("$@")
[ ${#tests[@]} -eq 0 ] && tests=(tests/*.janet)
for test in "${tests[@]}"; do
  case "$test" in tests/support.janet|tests/http-server.janet) continue ;; esac
  "$HOST" "${MODULES[@]}" tests/support.janet "$test"
done
