#!/bin/sh
# fetch-janet.sh DEST — fetch the pinned Janet source into DEST and verify it.
#
# The Janet port's release binary embeds the Janet VM built from this source
# (csrc/standalone.c links its amalgamation), and CI builds the `janet` it
# tests with from the same tree, so what is tested is what ships.
#
# The pin is three facts that must all hold: the release tag, the commit it
# names, and the SHA-256 of the tree's content (every tracked file's
# sha256sum line, sorted by path, hashed again), so a moved tag or a
# rewritten mirror is refused before anything is built from it.
#
# JANET_GIT_URL names another clone source (a mirror, a local clone); the
# checks are the same. A DEST that already holds the verified tree is kept.
set -eu

JANET_TAG="v1.37.1"
JANET_COMMIT="83e8aab2897aa2982db48668e85757eef680ea5e"
JANET_TREE_SHA256="e291d06b9bb6128eba22fb7a0babfac5c6e3aabc3ca0b587f8fd6136f8c569c7"
JANET_GIT_URL="${JANET_GIT_URL:-https://github.com/janet-lang/janet.git}"

[ $# -eq 1 ] || { echo "usage: fetch-janet.sh DEST" >&2; exit 2; }
dest="$1"

tree_sha256() {
  (cd "$1" && git ls-files -z | LC_ALL=C sort -z | xargs -0 sha256sum | sha256sum | cut -d' ' -f1)
}

verified() {
  [ -d "$1/.git" ] \
    && [ "$(git -C "$1" rev-parse HEAD 2>/dev/null)" = "$JANET_COMMIT" ] \
    && [ -z "$(git -C "$1" status --porcelain --untracked-files=no 2>/dev/null)" ] \
    && [ "$(tree_sha256 "$1")" = "$JANET_TREE_SHA256" ]
}

if [ -d "$dest" ] && verified "$dest"; then
  echo "janet ${JANET_TAG}: ${dest} already holds the verified source"
  exit 0
fi
rm -rf "$dest"
mkdir -p "$(dirname "$dest")"
git -c advice.detachedHead=false clone --quiet --depth 1 --branch "$JANET_TAG" "$JANET_GIT_URL" "$dest"
commit="$(git -C "$dest" rev-parse HEAD)"
if [ "$commit" != "$JANET_COMMIT" ]; then
  rm -rf "$dest"
  echo "fetch-janet.sh: ${JANET_TAG} names commit ${commit}, not the pinned ${JANET_COMMIT}" >&2
  exit 1
fi
tree="$(tree_sha256 "$dest")"
if [ "$tree" != "$JANET_TREE_SHA256" ]; then
  rm -rf "$dest"
  echo "fetch-janet.sh: the ${JANET_TAG} tree's SHA-256 is ${tree}, not the pinned ${JANET_TREE_SHA256}" >&2
  exit 1
fi
echo "janet ${JANET_TAG} (${JANET_COMMIT}): verified at ${dest}"
