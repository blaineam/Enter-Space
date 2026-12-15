#!/usr/bin/env bash
# Regenerates Swift and Kotlin bindings from the compiled core.
#
# THE single entry point for binding regeneration. Neither Gradle nor xcodebuild
# will do this for you when core/ changes — that is the most expensive recurring
# mistake on this project (see docs/cross-platform/TRAPS.md). scripts/check-
# staleness.sh is what makes forgetting it a build failure rather than a
# mysterious "my fix didn't apply".
#
# Generated bindings ARE committed. Xcode Cloud has no Rust toolchain, so they
# cannot be produced at Apple build time.

source "$(dirname "${BASH_SOURCE[0]}")/env.sh"
cd "$CORE_DIR"

GEN_DIR="$CORE_DIR/generated"
SWIFT_DIR="$GEN_DIR/swift"
KOTLIN_DIR="$GEN_DIR/kotlin"

echo "==> building core for host"
cargo build --quiet

# UniFFI 0.32 library mode reads metadata out of the compiled artifact, so the
# host dylib must exist before generating.
host_lib="$CARGO_TARGET_DIR/debug/libenterspace_core.dylib"
[ -f "$host_lib" ] || host_lib="$CARGO_TARGET_DIR/debug/libenterspace_core.so"
if [ ! -f "$host_lib" ]; then
  echo "error: host library not found under $CARGO_TARGET_DIR/debug" >&2
  exit 1
fi

rm -rf "$SWIFT_DIR" "$KOTLIN_DIR"
mkdir -p "$SWIFT_DIR" "$KOTLIN_DIR"

# --no-format keeps output byte-identical regardless of whether swiftformat or
# ktlint happen to be installed. Without it, CI (which has them) would produce
# different bytes than a dev machine (which may not) and the idempotency check
# in .github/workflows/core.yml would fail for no real reason.
echo "==> generating Swift bindings"
cargo run --quiet --bin uniffi-bindgen -- \
  generate --library "$host_lib" --language swift --no-format --out-dir "$SWIFT_DIR"

echo "==> generating Kotlin bindings"
cargo run --quiet --bin uniffi-bindgen -- \
  generate --library "$host_lib" --language kotlin --no-format --out-dir "$KOTLIN_DIR"

# Stamp the source hash so check-staleness.sh can tell whether the committed
# bindings match the committed source. Content hashing, not mtimes — git does
# not preserve mtimes, so a fresh clone would look permanently stale.
"$CORE_DIR/scripts/source-hash.sh" > "$GEN_DIR/.source-hash"

echo "==> done"
echo "    swift:  $(find "$SWIFT_DIR" -type f | wc -l | tr -d ' ') file(s)"
echo "    kotlin: $(find "$KOTLIN_DIR" -type f | wc -l | tr -d ' ') file(s)"
echo "    hash:   $(cat "$GEN_DIR/.source-hash")"
