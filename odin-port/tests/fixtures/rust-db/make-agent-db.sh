#!/usr/bin/env bash
# Regenerates agent.db (and rust-native.jsonl) with the Rust release binary, as Rust itself
# writes them: a session the agent created natively in its database (one scripted turn on
# bench/model_server.py), and four JSONL session files imported by the daemon's boot import
# (the three ../rust-sessions fixtures, and compacted.jsonl as another project's session).
# export-jsonl checks the stored bytes; the database is then checkpointed and vacuumed into
# one file (Rust leaves its commits in agent.db-wal). Locators are absolute, so the agent dir
# is a fixed path.   Usage: make-agent-db.sh /path/to/prime-agent
set -euo pipefail
RUST=$(realpath "$1"); HERE=$(cd "$(dirname "$0")" && pwd); SESSIONS="$HERE/../rust-sessions"
G=/tmp/prime-rust-db-fixture PORT=19950
rm -rf "$G"; mkdir -p "$G/agent/sessions" "$G/home" "$G/ws"
cp "$SESSIONS/compacted.jsonl" "$SESSIONS/captured-chain.jsonl" "$SESSIONS/foreign-message-shapes.jsonl" "$G/agent/sessions/"
sed 's#"id":"0197a3c2-5d1e-7a10-8b2c-3d4e5f607182","timestamp":"2026-10-01T10:00:00.000Z","cwd":"/work/demo"#"id":"0197a3c2-0000-7000-8000-000000000001","timestamp":"2026-10-02T10:00:00.000Z","cwd":"/work/other"#' \
  "$SESSIONS/compacted.jsonl" > "$G/agent/sessions/other-project.jsonl"
echo '{"providers": {"bench": {"baseUrl": "http://127.0.0.1:'$PORT'/v1", "apiKey": "BENCH_KEY", "api": "openai-completions", "models": [{"id": "bench", "contextWindow": 131072, "maxTokens": 8192, "reasoning": false}]}}}' > "$G/agent/models.json"
echo '{"defaultProvider": "bench", "defaultModel": "bench", "telemetry": {"enabled": false}}' > "$G/agent/settings.json"
python3 -I "$HERE/../../../bench/model_server.py" $PORT "$G/model.log" & SERVER=$!
trap 'kill $SERVER 2>/dev/null || true' EXIT
until python3 -I -c "import socket; socket.create_connection(('127.0.0.1', $PORT))" 2>/dev/null; do sleep 0.1; done
rust() { (cd "$G/ws" && env -i PATH="$PATH" HOME="$G/home" TMPDIR=/tmp LANG=C.UTF-8 BENCH_KEY=bench-local-dummy DO_NOT_TRACK=1 \
  PI_OFFLINE=1 PRIME_AGENT_TELEMETRY=0 TERM=dumb PRIME_AGENT_CODING_AGENT_DIR="$G/agent" "$RUST" "$@"); }
rust --mode json --provider bench --model bench --offline --no-skills --no-context-files --cwd "$G/ws" -p "[bench:hello:fx1] say hello" </dev/null >/dev/null
rust --mode daemon --offline --daemon-socket "$G/d.sock" >/dev/null 2>&1 & DAEMON=$!
# The boot import makes each file it imported read-only.
until [ ! -w "$G/agent/sessions/compacted.jsonl" ] && [ ! -w "$G/agent/sessions/captured-chain.jsonl" ] \
  && [ ! -w "$G/agent/sessions/foreign-message-shapes.jsonl" ] && [ ! -w "$G/agent/sessions/other-project.jsonl" ]; do sleep 0.1; done
kill $DAEMON; wait $DAEMON || true
rust export-jsonl --all --out "$G/export"
for n in compacted captured-chain foreign-message-shapes; do cmp "$SESSIONS/$n.jsonl" "$G/export/sessions/$n.jsonl"; done
cp "$G"/export/sessions/????????-????-????-????-????????????.jsonl "$SESSIONS/rust-native.jsonl"
cp "$G/agent/agent.db" "$G/agent/agent.db-wal" "$G/"
python3 -I -c "import sqlite3; c = sqlite3.connect('$G/agent.db'); c.execute('pragma wal_checkpoint(TRUNCATE)'); c.execute('vacuum'); c.close()"
cp "$G/agent.db" "$HERE/agent.db"
