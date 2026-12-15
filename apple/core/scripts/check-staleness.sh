#!/usr/bin/env bash
# Fails when the committed bindings do not match the committed core source.
#
# Wire this into EVERY platform build:
#   - Xcode: a "Run Script" phase on the app target, BEFORE Compile Sources
#   - Gradle: a task that assembleDebug/assembleRelease dependsOn
#   - Tauri:  build.rs or a predev hook
#
# It must FAIL the build, not warn. A warning scrolls past and the developer
# spends an hour debugging a fix that was never loaded, which is the single
# most expensive recurring mistake on the Haven core.

source "$(dirname "${BASH_SOURCE[0]}")/env.sh"

GEN_DIR="$CORE_DIR/generated"
STAMP="$GEN_DIR/.source-hash"

if [ ! -d "$GEN_DIR" ] || [ ! -f "$STAMP" ]; then
  cat >&2 <<EOF
error: no generated bindings found.

  Run: core/scripts/regen-bindings.sh
EOF
  exit 1
fi

actual="$("$CORE_DIR/scripts/source-hash.sh")"
expected="$(cat "$STAMP")"

if [ "$actual" != "$expected" ]; then
  cat >&2 <<EOF
error: core/ has changed but the generated bindings have not been regenerated.

  expected (from generated/.source-hash): $expected
  actual   (from current core/ source):   $actual

  The app would build and link against the PREVIOUS core. Your change would
  appear to have no effect.

  Fix: core/scripts/regen-bindings.sh

EOF
  exit 1
fi

echo "bindings up to date ($actual)"
