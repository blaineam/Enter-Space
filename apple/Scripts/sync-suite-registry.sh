#!/bin/sh
# Writes the Miller Suite app list into EnterSpaceShared/Suite/MillerSuiteRegistry.json (git-ignored; it is
# not part of this repository). Without it only Suite plans bought in Enter Space are recognised.
# Sources: $MILLER_SUITE_REGISTRY_B64 (base64 of the file) or $MILLER_SUITE_REGISTRY (path to it).
# Pass --require to fail when neither is set and there is no file (release archives).
set -eu
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
DEST="$ROOT/EnterSpaceShared/Suite/MillerSuiteRegistry.json"

if [ -n "${MILLER_SUITE_REGISTRY_B64:-}" ]; then
  printf '%s' "$MILLER_SUITE_REGISTRY_B64" | base64 --decode > "$DEST.tmp"
elif [ -n "${MILLER_SUITE_REGISTRY:-}" ] && [ -f "$MILLER_SUITE_REGISTRY" ]; then
  cp "$MILLER_SUITE_REGISTRY" "$DEST.tmp"
elif [ -f "$DEST" ]; then
  echo "Miller Suite registry: keeping the existing file"; exit 0
else
  echo "warning: no Miller Suite registry; Suite plans bought in other apps will not be recognised" >&2
  [ "${1:-}" != "--require" ] || exit 1
  exit 0
fi

if ! plutil -convert json -o /dev/null "$DEST.tmp"; then
  rm -f "$DEST.tmp"; echo "error: the Miller Suite registry is not valid JSON" >&2; exit 1
fi
mv "$DEST.tmp" "$DEST"
echo "Miller Suite registry written"
