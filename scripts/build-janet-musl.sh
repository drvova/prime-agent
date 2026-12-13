#!/bin/sh
# build-janet-musl.sh — the musl release archive of this machine's
# architecture (linux-x64-musl or linux-arm64-musl), built in alpine:3.20.
#
#   build-janet-musl.sh VERSION
#
# Runs `make janet-dist` in a throwaway Alpine container over this checkout
# (its build/ output stays in the checkout: build/dist/ holds the archive,
# SHA256SUMS and manifest.json), then verifies it in a fresh container
# (scripts/verify-janet-archive.sh: installed with install.sh into a
# temporary HOME, --version, a faux print turn, the daemon). Used by
# janet.yml's dist-musl jobs and release.yml.
set -eu

[ $# -eq 1 ] || { echo "usage: build-janet-musl.sh VERSION" >&2; exit 2; }
version="$1"
root="$(cd "$(dirname "$0")/.." && pwd)"
# alpine:3.20's multi-arch index, pinned by digest (through Google's Docker
# Hub mirror, as release.yml's ubuntu image).
image="mirror.gcr.io/library/alpine@sha256:d9e853e87e55526f6b2917df91a2115c36dd7c696a35be12163d44e6e2a4b6bc"

docker run --rm -v "${root}:/src" -w /src "$image" sh -euc '
  apk add --no-cache bash build-base ca-certificates coreutils curl git linux-headers \
    openssl-dev pkgconf python3 tar > /dev/null
  git config --global --add safe.directory /src
  make janet-dist
  chown -R "$1" build' sh "$(id -u):$(id -g)"

archive="$(ls "${root}"/build/dist/prime-agent-"${version}"-linux-*-musl.tar.gz)"
# A stock Alpine with OpenSSL's runtime: install.sh only (install-rust.sh
# needs python3, or curl to provision one through uv, which this image lacks).
docker run --rm -v "${root}:/src:ro" -w /src "$image" sh -euc '
  apk add --no-cache coreutils ca-certificates libssl3 > /dev/null
  sh scripts/verify-janet-archive.sh "$1" "$2" install.sh' sh "/src/build/dist/$(basename "$archive")" "$version"
echo "$archive"
