#!/usr/bin/env bash
# Runs every Janet test in a fresh host VM with all agent modules loaded.
# MODULES is the single declaration of load order.
set -euo pipefail
cd "$(dirname "$0")"
HOST=${PRIME_ODIN:-../prime-odin}
MODULES=(
  agent/bootstrap.janet agent/contracts.janet agent/json.janet agent/sse.janet
  agent/model.janet agent/providers.janet
  agent/protocols/openai-chat.janet agent/protocols/openai-responses.janet
  agent/protocols/anthropic.janet agent/protocols/gemini.janet agent/cells/providers.janet
  agent/context.janet agent/loop.janet
)
tests=("$@")
[ ${#tests[@]} -eq 0 ] && tests=(tests/*.janet)
for test in "${tests[@]}"; do
  [ "$test" = tests/support.janet ] && continue
  "$HOST" "${MODULES[@]}" tests/support.janet "$test"
done
