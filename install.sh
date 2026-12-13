#!/bin/sh
# install.sh — install Prime Agent (the Janet build) under the prime-agent keyword.
#
# The install paths are the field's (install-rust.sh's): the payload at
# $PREFIX/share/prime-agent/, the launcher at $PREFIX/bin/prime-agent, the
# prefix ~/.local unless PRIME_AGENT_RUST_PREFIX names another. A re-run is
# an upgrade in place: the payload is replaced and the one it replaced is
# kept as the rollback generation (share/prime-agent.old.<n>, listed in
# share/.prime-agent-install-generations); --rollback puts it back. The
# publication lock (share/.prime-agent-install.lock), the generations record
# and the payload's ownership marker (.prime-agent-install) are the ones
# install-rust.sh uses, so either installer can roll back or replace what
# the other published, and they never publish at the same time.
#
# THE CHANNEL: <base>/stable names the version, <base>/latest.json this
# platform's archive row, and <assets>/v<version>/ serves the archive and
# SHA256SUMS. The archive's digest must match both the manifest row and
# SHA256SUMS before anything is extracted, and the extracted binary must
# report the version it was published as before it replaces anything.
#
# The shared stores are never touched: ~/.prime/agent (the Rust and
# TypeScript builds' sessions and settings) and ~/.prime-agent (this
# build's). Prime Agent itself needs nothing installed: the Janet VM is
# built into its binary.
#
# Config (environment):
#   PRIME_AGENT_DOWNLOAD_BASE_URL   the download base (the official one by default)
#   PRIME_AGENT_RELEASE_ASSETS_URL  where versioned assets live (<base>/releases)
#   PRIME_AGENT_VERSION             pin a version instead of reading <base>/stable
#   PRIME_AGENT_RUST_PREFIX         the install prefix (~/.local)
#   PRIME_AGENT_ALLOW_HTTP          1 = accept a plain-http base (a local channel)
#   PRIME_AGENT_ROLLBACK_CHECK      1 = with --rollback, print the rollback source and stop
#   PRIME_AGENT_ARCHIVE_CHECK       1 = with --archive, check the archive and stop
#   PRIME_AGENT_DEFER_DAEMON_STOP   1 = leave the earlier daemons to an update coordinator
#   PRIME_AGENT_PRESERVE_NPM_BRIDGE 1 = keep the npm package (a migration bridge's own run)
#   PRIME_AGENT_STOP_LIVE_DAEMON    1 = stop the daemon this install runs under too
set -eu

DOWNLOAD_BASE_URL_DEFAULT="https://pub-728493de92a943e2a9b2d17b4719f318.r2.dev"
BASE_URL="${PRIME_AGENT_DOWNLOAD_BASE_URL:-$DOWNLOAD_BASE_URL_DEFAULT}"
BASE_URL="${BASE_URL%/}"
ASSETS_URL="${PRIME_AGENT_RELEASE_ASSETS_URL:-${BASE_URL}/releases}"
ASSETS_URL="${ASSETS_URL%/}"
PREFIX="${PRIME_AGENT_RUST_PREFIX:-$HOME/.local}"
CHANNEL="stable"
# The payload marker's first line names install-rust.sh: it is the wire form
# every installer and updater in the field reads as "an installer-owned
# payload of channel <c>", so it stays as they wrote it.
MARKER_HEAD="install-rust.sh channel"
LAUNCHER_MARK="launcher written by install-rust.sh"

die() { echo "install.sh: $1" >&2; exit 1; }
note() { echo "$*" >&2; }

usage() {
  cat <<'USAGE'
install.sh — install Prime Agent under the prime-agent keyword.

The launcher lands at $PRIME_AGENT_RUST_PREFIX/bin/prime-agent and the payload at
$PRIME_AGENT_RUST_PREFIX/share/prime-agent/ (default prefix ~/.local). A re-run
upgrades in place and keeps the replaced version for --rollback. Your sessions and
settings (~/.prime-agent, ~/.prime/agent) are never touched.

Options:
  --update          accepted alias; identical to a plain run
  --rollback        restore the version the last install replaced (a second
                    --rollback undoes the first)
  --archive <path>  install a local prime-agent-<version>-<platform>.tar.gz
                    instead of downloading from the channel
  -h, --help        show this help

Environment:
  PRIME_AGENT_DOWNLOAD_BASE_URL   the download base
  PRIME_AGENT_RELEASE_ASSETS_URL  where versioned assets live (<base>/releases)
  PRIME_AGENT_VERSION             pin an exact version
  PRIME_AGENT_RUST_PREFIX         the install prefix (~/.local)
  PRIME_AGENT_ALLOW_HTTP          1 = accept a plain-http download base
  PRIME_AGENT_ROLLBACK_CHECK      1 = with --rollback, print the resolved rollback
                                  source and exit without touching the payload
                                  (an updater's synchronous pre-flight)
  PRIME_AGENT_ARCHIVE_CHECK       1 = with --archive, validate the archive (its
                                  name, tar, payload and version) and exit
                                  without publishing (the same pre-flight)
  PRIME_AGENT_DEFER_DAEMON_STOP   1 = do not stop earlier daemons (an update
                                  coordinator hands their sessions over)
  PRIME_AGENT_PRESERVE_NPM_BRIDGE 1 = keep the npm package prime-agent
  PRIME_AGENT_STOP_LIVE_DAEMON    1 = also stop the daemon this install runs under

An earlier daemon (the TypeScript product's, or the Rust build's) is stopped by its
own shutdown request once the new version is published, and the TypeScript npm
package prime-agent is uninstalled (its restore command is printed).
USAGE
}

MODE="channel"
ARCHIVE=""
while [ $# -gt 0 ]; do
  case "$1" in
    --update) ;;
    --rollback)
      [ "$MODE" = archive ] && die "--rollback and --archive are exclusive"
      MODE="rollback" ;;
    --archive)
      [ "$MODE" = rollback ] && die "--rollback and --archive are exclusive"
      [ $# -ge 2 ] || die "--archive needs the path of a release archive"
      MODE="archive"
      ARCHIVE="$2"
      shift ;;
    -h|--help) usage; exit 0 ;;
    *) usage >&2; die "unknown argument: $1" ;;
  esac
  shift
done

# --- platform ------------------------------------------------------------------
case "$(uname -s):$(uname -m)" in
  Linux:x86_64) PLATFORM=linux-x64 ;;
  Linux:aarch64) PLATFORM=linux-arm64 ;;
  *) die "no build is published for $(uname -s) $(uname -m): Prime Agent's Janet build
ships for Linux x86_64 and aarch64" ;;
esac
# A musl system (Alpine) takes the -musl build. The glibc builds are built on
# glibc 2.35 (Ubuntu 22.04): refuse an older glibc before installing
# something its loader will not start.
if ls /lib/ld-musl-* > /dev/null 2>&1; then
  PLATFORM="${PLATFORM}-musl"
else
  ldd_line="$(ldd --version 2>&1 | head -n 1)"
  glibc="${ldd_line##* }"
  glibc_major="$(printf '%s' "${glibc%%.*}" | tr -cd '0-9')"
  glibc_minor="$(printf '%s' "${glibc#*.}" | sed 's/\..*//' | tr -cd '0-9')"
  if [ -z "$glibc_major" ] || [ -z "$glibc_minor" ] || [ "$glibc_major" -lt 2 ] \
     || { [ "$glibc_major" -eq 2 ] && [ "$glibc_minor" -lt 35 ]; }; then
    die "glibc ${glibc:-unknown} is below the supported floor 2.35 (Ubuntu 22.04)"
  fi
fi

# --- paths ---------------------------------------------------------------------
# BusyBox's realpath (Alpine's default) has no -m.
realpath -m / > /dev/null 2>&1 || die "install.sh needs GNU coreutils' realpath (on Alpine: apk add coreutils)"
case "$PREFIX" in
  /*) ;;
  *) die "PRIME_AGENT_RUST_PREFIX must be an absolute path: ${PREFIX}" ;;
esac
PREFIX="$(realpath -m "$PREFIX")"
share_dir="${PREFIX}/share/prime-agent"
bin_dir="${PREFIX}/bin"
launcher="${bin_dir}/prime-agent"
lock_link="${PREFIX}/share/.prime-agent-install.lock"
record="${PREFIX}/share/.prime-agent-install-generations"
for store in "$HOME/.prime/agent" "$HOME/.prime-agent"; do
  store="$(realpath -m "$store")"
  for p in "$PREFIX" "${PREFIX}/share" "$bin_dir"; do
    case "$(realpath -m "$p")" in
      "$store"|"$store"/*) die "refusing to install under ${store}: it is a session store" ;;
    esac
  done
done
mkdir -p "${PREFIX}/share" "$bin_dir"

# A unique slot name: `mv` into an existing directory would nest.
fresh_slot() {
  slot="$1.$$"
  n=1
  while [ -e "$slot" ]; do n=$((n + 1)); slot="$1.$$.${n}"; done
  printf '%s' "$slot"
}

dl="$(mktemp -d "${PREFIX}/share/.prime-agent-download.XXXXXX")"
stage=""
locked=""
cleanup() {
  rm -rf "$dl"
  if [ -n "$stage" ] && [ "$MODE" != rollback ]; then rm -rf "$stage"; fi
  if [ -n "$locked" ]; then rm -f "$lock_link"; fi
}
trap cleanup EXIT

fetch() { # url dest max-seconds
  attempt=1
  while :; do
    if curl -fsSL --connect-timeout 10 --max-time "$3" "$1" -o "$2" 2>"$2.err"; then
      rm -f "$2.err"
      return 0
    fi
    [ "$attempt" -lt 3 ] || { note "$(cat "$2.err")"; return 1; }
    attempt=$((attempt + 1))
    sleep 1
  done
}

# --- the payload source ----------------------------------------------------------
rollback_from=""
case "$MODE" in
  channel)
    for url in "$BASE_URL" "$ASSETS_URL"; do
      case "$url" in
        https://*) ;;
        *) [ "${PRIME_AGENT_ALLOW_HTTP:-}" = 1 ] || die "the download URL must be https: ${url}" ;;
      esac
    done
    if [ -n "${PRIME_AGENT_VERSION:-}" ]; then
      VERSION="${PRIME_AGENT_VERSION#v}"
    else
      fetch "${BASE_URL}/${CHANNEL}" "${dl}/pointer" 30 \
        || die "could not read the ${CHANNEL} channel pointer at ${BASE_URL}/${CHANNEL}"
      VERSION="$(tr -d '[:space:]' < "${dl}/pointer")"
      VERSION="${VERSION#v}"
    fi
    case "$VERSION" in
      ""|*[!0-9A-Za-z.-]*) die "invalid version from the channel: ${VERSION}" ;;
    esac
    asset_name="prime-agent-${VERSION}-${PLATFORM}.tar.gz"
    manifest_sha=""
    if [ -z "${PRIME_AGENT_VERSION:-}" ]; then
      fetch "${BASE_URL}/latest.json" "${dl}/latest.json" 30 \
        || die "could not read the channel manifest at ${BASE_URL}/latest.json"
      # The manifest's rows are flat objects: one per line once split at the
      # braces; the row naming this exact archive carries its digest.
      manifest_sha="$(tr -d ' \n\r\t' < "${dl}/latest.json" | tr '{}' '\n\n' \
        | grep -F "\"file\":\"${asset_name}\"" | head -n 1 \
        | sed -n 's/.*"sha256":"\([0-9a-f]\{64\}\)".*/\1/p')"
      [ -n "$manifest_sha" ] \
        || die "the channel manifest has no ${PLATFORM} row for ${VERSION} (${asset_name}); re-run in a minute if a release is being published"
    fi
    note "Downloading prime-agent ${VERSION} (${PLATFORM})"
    fetch "${ASSETS_URL}/v${VERSION}/${asset_name}" "${dl}/${asset_name}" 1800 \
      || die "could not download ${ASSETS_URL}/v${VERSION}/${asset_name}"
    fetch "${ASSETS_URL}/v${VERSION}/SHA256SUMS" "${dl}/SHA256SUMS" 30 \
      || die "could not download ${ASSETS_URL}/v${VERSION}/SHA256SUMS"
    sums_sha="$(grep "  ${asset_name}\$" "${dl}/SHA256SUMS" | head -n 1 | cut -d' ' -f1)"
    [ -n "$sums_sha" ] || die "SHA256SUMS has no line for ${asset_name}"
    if [ -n "$manifest_sha" ] && [ "$manifest_sha" != "$sums_sha" ]; then
      die "the channel manifest and SHA256SUMS disagree about ${asset_name}; re-run the installer"
    fi
    actual_sha="$(sha256sum "${dl}/${asset_name}" | cut -d' ' -f1)"
    [ "$actual_sha" = "$sums_sha" ] || die "checksum mismatch for ${asset_name}: the download is corrupt; re-run the installer"
    asset="${dl}/${asset_name}"
    ;;
  archive)
    [ -f "$ARCHIVE" ] || die "the release archive ${ARCHIVE} does not exist"
    archive_name="${ARCHIVE##*/}"
    case "$archive_name" in
      prime-agent-?*-"${PLATFORM}".tar.gz) ;;
      *) die "${archive_name} is not a ${PLATFORM} release archive (expected prime-agent-<version>-${PLATFORM}.tar.gz)" ;;
    esac
    VERSION="${archive_name#prime-agent-}"
    VERSION="${VERSION%-"${PLATFORM}".tar.gz}"
    VERSION="${VERSION#v}"
    asset="$ARCHIVE"
    ;;
  rollback)
    # The newest recorded generation that still holds an installer-owned
    # payload (the record is append-only: the last usable line wins).
    if [ -f "$record" ]; then
      while IFS= read -r recorded; do
        case "$recorded" in "${PREFIX}/share/prime-agent.old."*) ;; *) continue ;; esac
        [ -x "${recorded}/prime-agent" ] || continue
        case "$(head -n 1 "${recorded}/.prime-agent-install" 2>/dev/null)" in
          "${MARKER_HEAD} "*) rollback_from="$recorded" ;;
        esac
      done < "$record"
    fi
    [ -n "$rollback_from" ] || die "nothing to roll back: no previous version is kept under ${PREFIX}/share"
    # THE ROLLBACK PRE-FLIGHT: the resolved source is the whole answer (no
    # lock, no payload touched), so a caller can ask whether a rollback can run.
    if [ "${PRIME_AGENT_ROLLBACK_CHECK:-}" = "1" ]; then
      printf '%s\n' "$rollback_from"
      exit 0
    fi
    VERSION="$(sed -n '2s/^version //p' "${rollback_from}/.prime-agent-install")"
    stage="$rollback_from"
    ;;
esac

# --- extract and check -----------------------------------------------------------
if [ "$MODE" != rollback ]; then
  stage="$(mktemp -d "${PREFIX}/share/.prime-agent-stage.XXXXXX")"
  tar -xzf "$asset" -C "$stage" || die "could not extract ${asset}"
  [ -f "${stage}/prime-agent" ] && [ -x "${stage}/prime-agent" ] \
    || die "${asset} holds no executable prime-agent"
  reported="$("${stage}/prime-agent" --version 2>/dev/null || true)"
  [ "$reported" = "$VERSION" ] \
    || die "the archive is ${VERSION} but its binary reports ${reported:-nothing}; it was not installed"
  # THE ARCHIVE PRE-FLIGHT: every extraction check passed; the stage is
  # removed on the way out and nothing is published.
  if [ "$MODE" = archive ] && [ "${PRIME_AGENT_ARCHIVE_CHECK:-}" = "1" ]; then
    exit 0
  fi
  printf '%s %s\nversion %s\n' "$MARKER_HEAD" "$CHANNEL" "$VERSION" > "${stage}/.prime-agent-install"
fi

# --- publish ---------------------------------------------------------------------
# The lock is a symlink naming the holder's pid: one installer publishes at a
# time. A holder that is gone left a stale lock, which is named, not stolen.
if ! ln -s "$$" "$lock_link" 2>/dev/null; then
  held_by="$(readlink "$lock_link" 2>/dev/null || true)"
  if [ -n "$held_by" ] && [ -d "/proc/${held_by}" ]; then
    die "another installer (pid ${held_by}) is publishing to ${PREFIX}; retry when it finishes"
  fi
  die "a previous installer (pid ${held_by:-unknown}) left a stale lock; remove it and retry:
  rm -f \"${lock_link}\""
fi
locked=1

# Exactly one generation survives each install: sweep the earlier ones this
# installer recorded (a tree is swept only when it is both marked and recorded).
for kept in "${PREFIX}"/share/prime-agent.old.*; do
  [ -d "$kept" ] || continue
  [ "$kept" != "$rollback_from" ] || continue
  [ -f "${kept}/.prime-agent-install" ] || continue
  grep -qxF -- "$kept" "$record" 2>/dev/null || continue
  rm -rf "$kept" || note "warning: could not remove the old generation ${kept}"
done

# A TypeScript managed root at the payload path is kept, renamed, never deleted.
if [ -f "${share_dir}/.managed" ] \
   && [ "$(cat "${share_dir}/.managed" 2>/dev/null)" = "prime-agent-native-v1" ]; then
  legacy="$(fresh_slot "${PREFIX}/share/prime-agent-legacy")"
  mv "$share_dir" "$legacy"
  note "The TypeScript install at ${share_dir} was kept at ${legacy}."
fi
if [ -d "$share_dir" ] && [ ! -f "${share_dir}/.prime-agent-install" ]; then
  if [ -z "$(ls -A "$share_dir")" ]; then
    rmdir "$share_dir"
  else
    die "refusing to replace ${share_dir}: it is not an installer-owned payload; move it aside and re-run"
  fi
fi

previous=""
if [ -d "$share_dir" ]; then
  if [ "$MODE" = rollback ]; then
    # The replaced payload takes the rollback source's recorded slot, so a
    # second --rollback swaps them back.
    parked="$(fresh_slot "${PREFIX}/share/prime-agent.swap")"
    mv "$share_dir" "$parked"
    if ! mv "$rollback_from" "$share_dir"; then
      mv "$parked" "$share_dir"
      die "could not restore ${rollback_from}"
    fi
    mv "$parked" "$rollback_from"
    previous="$rollback_from"
  else
    previous="$(fresh_slot "${PREFIX}/share/prime-agent.old")"
    mv "$share_dir" "$previous"
    printf '%s\n' "$previous" >> "$record"
    if ! mv "$stage" "$share_dir"; then
      mv "$previous" "$share_dir"
      die "could not publish ${share_dir}"
    fi
  fi
else
  mv "$stage" "$share_dir" || die "could not publish ${share_dir}"
fi
stage=""

# --- the launcher ------------------------------------------------------------------
# Replaced when it is ours (it carries the field's launcher marker) or a
# symlink (the TypeScript installer's); any other file is moved aside first.
if [ -e "$launcher" ] || [ -L "$launcher" ]; then
  if [ ! -L "$launcher" ] && ! grep -q "$LAUNCHER_MARK" "$launcher" 2>/dev/null; then
    aside="$(fresh_slot "${bin_dir}/prime-agent.pre-takeover")"
    mv "$launcher" "$aside"
    note "An unrelated prime-agent command at ${launcher} was kept at ${aside}."
  fi
fi
launcher_tmp="$(mktemp "${bin_dir}/.prime-agent.XXXXXX")"
cat > "$launcher_tmp" <<'EOF'
#!/bin/sh
# prime-agent — the Janet build's launcher. Installers in the field recognize
# this file by the words: launcher written by install-rust.sh.
exec "$(dirname "$0")/../share/prime-agent/prime-agent" "$@"
EOF
chmod 0755 "$launcher_tmp"
mv -f "$launcher_tmp" "$launcher"
rm -f "$lock_link"
locked=""

# The replaced version's daemon still runs its old code: stop it with that
# version's own command, so the next launch starts the new one.
if [ -n "$previous" ] && [ -x "${previous}/prime-agent" ]; then
  if timeout 60 "${previous}/prime-agent" shutdown --force >/dev/null 2>&1; then
    note "Stopped the previous version's background service (if one was running)."
  else
    note "! The previous version's background service did not answer a shutdown request."
    note "  If one is running, stop it: prime-agent shutdown --force"
  fi
fi
# --- the TypeScript takeover -----------------------------------------------------
# What an earlier product left running or installed under the keyword is
# retired only now that this install has published: a failed install never
# leaves the machine without a working prime-agent. As install-rust.sh does:
#   1. The daemons are stopped by their own shutdown requests, never killed:
#      a graceful one, then a forced one whose wait scales with the sessions
#      it drains (the new binary's --internal-stop-legacy-daemon speaks their
#      wire). The candidates are the TypeScript daemon's default socket, a
#      profile's PRIME_AGENT_DAEMON_SOCKET, and the Rust build's pinned
#      socket; each is reported, none skipped silently, except the daemon
#      this install runs under (PRIME_AGENT_STOP_LIVE_DAEMON=1 stops it).
#      Their sessions stay on disk for this build to import.
#      PRIME_AGENT_DEFER_DAEMON_STOP=1 leaves the stops to an update
#      coordinator that hands the sessions over itself.
#   2. The TypeScript npm package (exactly `prime-agent`) is uninstalled,
#      its restore command printed; npm unlinks its old command even where
#      this launcher replaced it, so the launcher is put back after.
#      PRIME_AGENT_PRESERVE_NPM_BRIDGE=1 keeps a migration bridge's package.
#   3. A TypeScript managed root elsewhere is named, never touched.
if [ "${PRIME_AGENT_DEFER_DAEMON_STOP:-0}" != 1 ]; then
  uid="$(id -u)"
  ts_socket="${TMPDIR:-/tmp}/prime-agent-${uid}/daemon.sock"
  rust_socket="${TMPDIR:-/tmp}/prime-agent-rust-${uid}/daemon.sock"
  env_socket="${PRIME_AGENT_DAEMON_SOCKET:-}"
  case "$env_socket" in "~/"*) env_socket="${HOME}${env_socket#\~}" ;; esac
  live_socket="${PRIME_AGENT_INTERNAL_DAEMON_SUPERVISOR_SOCKET:-}"
  case "$live_socket" in "~/"*) live_socket="${HOME}${live_socket#\~}" ;; esac
  found_daemon=""
  checked=""
  stop_candidate() { # socket kind (ts: classified by its hello; ours: the pinned socket)
    checked="${checked:+${checked}, }$1"
    if [ -n "$live_socket" ] && [ "$1" = "$live_socket" ] && [ "${PRIME_AGENT_STOP_LIVE_DAEMON:-0}" != 1 ]; then
      found_daemon=1
      note "Skipped the daemon on $1: this install runs under it (PRIME_AGENT_STOP_LIVE_DAEMON=1 stops it)."
      return 0
    fi
    verdict="$("${share_dir}/prime-agent" --internal-stop-legacy-daemon "$2" "$1" 2>/dev/null || true)"
    case "$verdict" in
      rust:*) owner="Rust" ;;
      *) owner="TypeScript" ;;
    esac
    count="${verdict##*:}"
    case "$count" in
      "?") sessions="unknown sessions" ;;
      1) sessions="1 session" ;;
      *) sessions="${count} sessions" ;;
    esac
    case "$verdict" in
      stale) ;;
      *:stopped:*|*:stopped-forced:*)
        found_daemon=1
        note "Stopped the ${owner} daemon on $1 (${sessions}; their state stays on disk for this build)." ;;
      *:still-running:*)
        found_daemon=1
        note "! The ${owner} daemon on $1 (${sessions}) did not stop on its graceful and forced requests."
        note "  Stop it by hand: prime-agent shutdown --force" ;;
      *:replaced:*)
        found_daemon=1
        note "! Another daemon took $1 while the ${owner} daemon was stopping; it was not commanded."
        note "  Stop it by hand: prime-agent shutdown --force" ;;
      no-hello)
        found_daemon=1
        note "! A daemon on $1 did not identify itself; it was left running." ;;
      unrecognized:*)
        found_daemon=1
        note "! An unrecognized daemon (schema ${verdict#unrecognized:}) on $1 was left running." ;;
      *)
        found_daemon=1
        note "! The daemon on $1 could not be probed; nothing was stopped there." ;;
    esac
  }
  stop_candidate "$ts_socket" ts
  if [ -n "$env_socket" ] && [ "$env_socket" != "$ts_socket" ] && [ "$env_socket" != "$rust_socket" ]; then
    stop_candidate "$env_socket" ts
  fi
  stop_candidate "$rust_socket" ours
  [ -n "$found_daemon" ] || note "No earlier daemon was running (checked ${checked})."
fi
if [ "${PRIME_AGENT_PRESERVE_NPM_BRIDGE:-0}" != 1 ] && command -v npm > /dev/null 2>&1; then
  npm_root="$(npm root -g 2>/dev/null || true)"
  npm_package="${npm_root}/prime-agent/package.json"
  if [ -n "$npm_root" ] && [ -f "$npm_package" ] \
     && grep -q '"name"[[:space:]]*:[[:space:]]*"prime-agent"' "$npm_package" \
     && ! grep -q '"primeAgentRustBridge"[[:space:]]*:[[:space:]]*true' "$npm_package"; then
    ts_version="$(grep -o '"version"[[:space:]]*:[[:space:]]*"[^"]*"' "$npm_package" | head -n 1 \
      | sed 's/.*"\([^"]*\)"$/\1/')"
    launcher_keep="$(mktemp "${bin_dir}/.prime-agent.XXXXXX")"
    cp -p "$launcher" "$launcher_keep"
    if npm uninstall -g prime-agent > /dev/null 2>&1; then
      note "Removed the TypeScript npm package prime-agent ${ts_version} (restore: npm install -g prime-agent@${ts_version})."
    else
      note "! The TypeScript npm package could not be removed, and its command can shadow ${launcher} on PATH."
      note "  Remove it: npm uninstall -g prime-agent"
    fi
    mv -f "$launcher_keep" "$launcher"
  fi
fi
ts_managed_root="${XDG_DATA_HOME:-${HOME}/.local/share}/prime-agent"
if [ "$ts_managed_root" != "$share_dir" ] && [ -f "${ts_managed_root}/.managed" ] \
   && [ "$(cat "${ts_managed_root}/.managed" 2>/dev/null)" = "prime-agent-native-v1" ]; then
  note "A TypeScript native install also lives at ${ts_managed_root}; it was left as it is."
fi
if ldd "${share_dir}/build/tls.so" 2>/dev/null | grep -q "not found"; then
  note "! OpenSSL 3 (libssl.so.3) is missing: install it (Ubuntu: apt install libssl3) for HTTPS."
fi

case "$MODE" in
  rollback) note "Rolled back to prime-agent ${VERSION}." ;;
  *) note "Installed prime-agent ${VERSION} at ${share_dir}." ;;
esac
if [ -n "$previous" ]; then
  note "The replaced version is kept for: install.sh --rollback (or prime-agent update --rollback)"
fi

# The installer never edits a shell profile: it prints the line that does.
case ":${PATH:-}:" in
  *":${bin_dir}:"*) ;;
  *)
    case "${SHELL:-}" in
      */zsh) profile="~/.zshrc" ;;
      */bash) profile="~/.bashrc" ;;
      *) profile="your shell profile" ;;
    esac
    note ""
    note "! ${bin_dir} is not on your PATH. Add this line to ${profile} and open a new terminal:"
    note "  export PATH=\"${bin_dir}:\$PATH\""
    ;;
esac
