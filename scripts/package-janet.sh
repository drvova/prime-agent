#!/bin/sh
# package-janet.sh — assemble the Janet port's release archive.
#
#   package-janet.sh --bin-dir DIR --version X.Y.Z --out-dir DIR [--platform P]
#
# P is linux-x64, linux-arm64, linux-x64-musl or linux-arm64-musl (default:
# this machine's).
#
# --bin-dir holds what `make` built for this platform: the release binary
# `prime-agent` (csrc/standalone.c, the Janet VM linked in) and the shims
# tls.so, slice.so, tty.so, fs.so and socket.so, and, when the build generated it
# (scripts/release/bundle_catalog.py generate --out <bin-dir>), the MCP
# catalog snapshot mcp-services.bundled.json and the model catalog snapshot
# models.bundled.json, shipped at the root. The archive is the field's
# (scripts/release/assemble_artifacts.py, docs/legacy-upgrade-contract.md):
#
#   <out-dir>/prime-agent-<version>-<platform>.tar.gz   files at the root
#   <out-dir>/SHA256SUMS                                "<sha256>  <file>"
#   <out-dir>/manifest.json                             {version, binaries: [row]}
#
# and its root holds what installers already in the field check for:
# prime-agent, package.json (the version), install.sh (the maintained
# installer), the two prime-agent-runtime/ placeholders and the historical
# theme, export-html and photon assets (scripts/release/native-compat/),
# skills/ (the payload list the Rust updater validates: the Janet built-in
# skills), LICENSE,
# README.md and THIRD-PARTY-NOTICES.txt. Beside them, the port itself:
# src/ (its sources, loaded by the binary) and build/ (the shims).
#
# The binary must answer `--version` with the release version (the version
# pin), and the archive is deterministic: names sorted, owner root, mtime 0,
# gzip without a name or time.
set -eu

here="$(cd "$(dirname "$0")" && pwd)"
root="$(dirname "$here")"
bin_dir="" version="" out_dir="" platform=""
while [ $# -gt 0 ]; do
  case "$1" in
    --bin-dir) bin_dir="$2"; shift 2 ;;
    --version) version="$2"; shift 2 ;;
    --out-dir) out_dir="$2"; shift 2 ;;
    --platform) platform="$2"; shift 2 ;;
    *) echo "package-janet.sh: unknown argument: $1" >&2; exit 2 ;;
  esac
done
[ -n "$bin_dir" ] && [ -n "$version" ] && [ -n "$out_dir" ] \
  || { echo "usage: package-janet.sh --bin-dir DIR --version X.Y.Z --out-dir DIR [--platform P]" >&2; exit 2; }
case "$version" in
  [0-9]*.[0-9]*.[0-9]*) ;;
  *) echo "package-janet.sh: invalid version ${version} (expected X.Y.Z)" >&2; exit 2 ;;
esac
if [ -z "$platform" ]; then
  case "$(uname -s):$(uname -m)" in
    Linux:x86_64) platform=linux-x64 ;;
    Linux:aarch64) platform=linux-arm64 ;;
    *) echo "package-janet.sh: no release platform for $(uname -s) $(uname -m)" >&2; exit 1 ;;
  esac
  # A musl system (Alpine) builds the -musl archive: a glibc build never
  # rides a musl name, nor the reverse (docs/legacy-upgrade-contract.md).
  if ls /lib/ld-musl-* > /dev/null 2>&1; then platform="${platform}-musl"; fi
fi
case "$platform" in
  linux-x64) target=x86_64-unknown-linux-gnu ;;
  linux-arm64) target=aarch64-unknown-linux-gnu ;;
  linux-x64-musl) target=x86_64-unknown-linux-musl ;;
  linux-arm64-musl) target=aarch64-unknown-linux-musl ;;
  *) echo "package-janet.sh: unknown platform ${platform}" >&2; exit 2 ;;
esac
for f in prime-agent tls.so slice.so tty.so fs.so socket.so; do
  [ -f "${bin_dir}/${f}" ] || { echo "package-janet.sh: ${bin_dir}/${f} is missing; build it first" >&2; exit 1; }
done

mkdir -p "$out_dir"
out_dir="$(cd "$out_dir" && pwd)"
archive_name="prime-agent-${version}-${platform}.tar.gz"
stage="$(mktemp -d "${out_dir}/.stage.XXXXXX")"
trap 'rm -rf "$stage"' EXIT

cp "${bin_dir}/prime-agent" "${stage}/prime-agent"
mkdir -p "${stage}/build"
for f in tls.so slice.so tty.so fs.so socket.so; do cp "${bin_dir}/${f}" "${stage}/build/${f}"; done
cp -R "${root}/src" "${stage}/src"
# The built-in skills (the Janet kernel's texts, src/builtin-skills, which a
# session reads from its sources), at the root's skills/ the field's payload
# list names, without development leftovers (assemble_artifacts.py's
# DEV_ONLY_* rule).
cp -R "${root}/src/builtin-skills" "${stage}/skills"
find "${stage}/skills" \( -name test -o -name uv.lock -o -name .venv -o -name __pycache__ \
  -o -name .pytest_cache -o -name .ruff_cache -o -name .mypy_cache -o -name .git \
  -o -name .DS_Store -o -name node_modules -o -name '*.pyc' -o -name '*.egg-info' \) -prune \
  -exec rm -rf {} +
compat="${root}/scripts/release/native-compat"
for f in theme/prime.json export-html/template.html photon_rs_bg.wasm PHOTON-LICENSE.md \
         prime-agent-runtime/pyproject.toml prime-agent-runtime/src/rlm/repl.py; do
  mkdir -p "${stage}/$(dirname "$f")"
  cp "${compat}/${f}" "${stage}/${f}"
done
for f in mcp-services.bundled.json models.bundled.json; do
  if [ -f "${bin_dir}/${f}" ]; then cp "${bin_dir}/${f}" "${stage}/${f}"; fi
done
cp "${root}/install.sh" "${stage}/install.sh"
cp "${root}/LICENSE" "${stage}/LICENSE"
cp "${root}/README.md" "${stage}/README.md"
{
  echo "Prime Agent's release binary embeds the Janet programming language"
  echo "(https://janet-lang.org, version 1.37.1), under this license:"
  echo
  cat "${root}/scripts/janet-LICENSE"
  echo
  echo "The TLS shim (build/tls.so) links the system's OpenSSL library at run"
  echo "time; no OpenSSL code is shipped in this archive."
} > "${stage}/THIRD-PARTY-NOTICES.txt"
cat > "${stage}/package.json" <<EOF
{
  "name": "prime-agent",
  "version": "${version}",
  "description": "Prime Agent: the RLM coding agent (Janet build)",
  "bin": {
    "prime-agent": "prime-agent"
  },
  "piConfig": {
    "name": "prime-agent",
    "configDir": ".prime/agent"
  }
}
EOF

# Plain files and directories only, with deterministic modes: the binary
# and install.sh executable, everything else read-only for group and others.
find "$stage" -type d -exec chmod 0755 {} +
find "$stage" -type f -exec chmod 0644 {} +
chmod 0755 "${stage}/prime-agent" "${stage}/install.sh"
if [ -n "$(find "$stage" ! -type f ! -type d)" ]; then
  echo "package-janet.sh: the payload holds something other than files and directories" >&2
  exit 1
fi

# The version pin: the staged binary, run from its payload, reports the
# release version.
reported="$("${stage}/prime-agent" --version)"
[ "$reported" = "$version" ] || {
  echo "package-janet.sh: the binary reports ${reported}, the release is ${version}" >&2
  exit 1
}

(cd "$stage" && find . -mindepth 1 | sed 's|^\./||' | LC_ALL=C sort > "${stage}.list")
tar -C "$stage" --no-recursion --owner=0 --group=0 --numeric-owner --mtime=@0 \
  -cf - -T "${stage}.list" | gzip -9 -n > "${out_dir}/${archive_name}"
rm -f "${stage}.list"

archive_sha="$(sha256sum "${out_dir}/${archive_name}" | cut -d' ' -f1)"
executable_sha="$(sha256sum "${stage}/prime-agent" | cut -d' ' -f1)"
printf '%s  %s\n' "$archive_sha" "$archive_name" > "${out_dir}/SHA256SUMS"
cat > "${out_dir}/manifest.json" <<EOF
{
  "version": "v${version}",
  "binaries": [
    {
      "version": "v${version}",
      "platform": "${platform}",
      "target": "${target}",
      "file": "${archive_name}",
      "sha256": "${archive_sha}",
      "executableSha256": "${executable_sha}"
    }
  ]
}
EOF
echo "${out_dir}/${archive_name}"
