#!/bin/sh
# verify-janet-archive.sh — the release archive's verification, as a user's
# machine meets it.
#
#   verify-janet-archive.sh ARCHIVE VERSION [INSTALLER...]
#
# For each installer (default: install.sh; release.yml also passes
# install-rust.sh, the channel's), in a temporary HOME of its own: install
# ARCHIVE with `<installer> --archive`, then, through the installed launcher
# from a working directory outside the payload:
#
#   1. `--version` reports VERSION and `--help` answers;
#   2. `--prime-agent-bootstrap` is the no-op the field's updaters call;
#   3. a print run on the faux provider runs a kernel cell and prints the
#      scripted answer (the kernel's threads load the payload's sources and
#      shims);
#   4. the daemon (`--mode daemon`) starts, `status` reports it current at
#      VERSION, a `send` to the print run's saved session runs a turn there
#      (a kernel cell, then the scripted answer, read back through
#      `export-jsonl`), and `shutdown --force` stops it, after which `status`
#      finds no service.
#
# Run by release.yml (build-gnu, and build-musl through build-janet-musl.sh),
# janet.yml's dist jobs and test/test-dist.janet. Nothing reaches the
# network: telemetry is off (PI_OFFLINE) and the faux provider answers.
set -eu

[ $# -ge 2 ] || { echo "usage: verify-janet-archive.sh ARCHIVE VERSION [INSTALLER...]" >&2; exit 2; }
archive="$1" version="$2"
shift 2
[ $# -gt 0 ] || set -- install.sh
root="$(cd "$(dirname "$0")/.." && pwd)"
case "$archive" in /*) ;; *) archive="$(pwd)/${archive}" ;; esac

fail() { echo "verify-janet-archive.sh: $*" >&2; exit 1; }

# Waits up to 60 s (polling every 0.1 s) for `$1` to succeed while the
# daemon runs.
wait_for() {
  deadline=$(($(date +%s) + 60))
  until eval "$1"; do
    # An exited daemon is a zombie (state Z) until it is waited for.
    case "$(sed 's/.*) //' "/proc/${daemon}/stat" 2> /dev/null | cut -c1)" in
      "" | Z) echo "the daemon exited" >&2; return 1 ;;
    esac
    [ "$(date +%s)" -lt "$deadline" ] || return 1
    sleep 0.1
  done
}

home="" daemon=""
cleanup() {
  if [ -n "$daemon" ]; then
    HOME="$home" "$home/.local/bin/prime-agent" shutdown --force > /dev/null 2>&1 || true
    wait "$daemon" 2> /dev/null || true
  fi
  [ -z "$home" ] || rm -rf "$home"
}
trap cleanup EXIT

# Nothing of the machine's own install is reached: the installers stop the
# daemons at ${TMPDIR}'s pinned sockets and at PRIME_AGENT_DAEMON_SOCKET,
# install-rust.sh's launcher names its daemon's endpoint under ${TMPDIR},
# and the agent dir variables would name a real agent dir. Each run gets a
# TMPDIR in its temporary HOME and none of those variables.
unset PRIME_AGENT_DAEMON_SOCKET PRIME_AGENT_INTERNAL_DAEMON_SUPERVISOR_SOCKET \
  PRIME_AGENT_INTERNAL_DAEMON_WORKER PRIME_AGENT_DIR PRIME_AGENT_SESSION_DIR \
  PRIME_AGENT_CODING_AGENT_DIR PRIME_AGENT_CODING_AGENT_SESSION_DIR
tmp_root="${TMPDIR:-/tmp}"
for installer in "$@"; do
  home="$(mktemp -d "${tmp_root}/prime-agent-verify.XXXXXX")"
  mkdir "$home/tmp"
  export HOME="$home" PI_OFFLINE=1 TMPDIR="$home/tmp"
  HOME="$home" sh "${root}/${installer}" --archive "$archive" > "$home/install.log" 2>&1 \
    || { cat "$home/install.log" >&2; fail "${installer} --archive failed"; }
  pa="$home/.local/bin/prime-agent"
  work="$home/work"
  mkdir -p "$work"
  cd "$work"

  reported="$("$pa" --version)"
  [ "$reported" = "$version" ] || fail "${installer}: --version reports ${reported}, not ${version}"
  "$pa" --help > /dev/null || fail "${installer}: --help failed"
  [ "$("$pa" --prime-agent-bootstrap)" = "kernel: built in, nothing to prepare" ] \
    || fail "${installer}: --prime-agent-bootstrap is not the no-op"

  printf '%s' '[{"code":"(+ 40 2)"},{"text":"answer 42"},{"code":"(* 6 7)"},{"text":"from the daemon"}]' \
    > "$home/script.json"
  "$pa" -p --mode json --model faux --script "$home/script.json" "what?" < /dev/null > "$home/print.jsonl" \
    || fail "${installer}: the faux print run failed"
  grep -q '"text":"answer 42"' "$home/print.jsonl" || fail "${installer}: the faux print run did not answer"
  grep -q '"type":"toolcall_end"' "$home/print.jsonl" || fail "${installer}: the faux print run ran no kernel cell"
  session="$(head -n 1 "$home/print.jsonl" | sed -n 's/.*"id":"\([^"]*\)".*/\1/p')"
  [ -n "$session" ] || fail "${installer}: the print run named no session"

  "$pa" --mode daemon > "$home/daemon.log" 2>&1 < /dev/null &
  daemon=$!
  wait_for '"$pa" status --json 2> /dev/null | grep -q "\"status\": \"current\""' \
    || { cat "$home/daemon.log" >&2; fail "${installer}: the daemon did not start"; }
  "$pa" status --json | grep -q "\"version\": \"${version}\"" \
    || fail "${installer}: the daemon does not report ${version}"
  "$pa" send "$session" "again" > /dev/null || fail "${installer}: send to the daemon failed"
  wait_for '"$pa" export-jsonl --session "$session" --out "$home/export" > /dev/null 2>&1 \
              && grep -q "{\"text\":\"from the daemon\",\"type\":\"text\"}" "$home/export/${session}.jsonl"' \
    || { cat "$home/daemon.log" >&2; fail "${installer}: the daemon's turn did not answer"; }
  "$pa" shutdown --force | grep -q '^stopped ' || fail "${installer}: shutdown --force did not stop the daemon"
  wait "$daemon" || fail "${installer}: the daemon exited non-zero"
  daemon=""
  [ "$("$pa" status)" = "No background services found." ] || fail "${installer}: a service is left after shutdown"

  cd "$root"
  rm -rf "$home"
  home=""
  echo "verified ${archive##*/} with ${installer}"
done
