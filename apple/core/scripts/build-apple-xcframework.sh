#!/usr/bin/env bash
# Builds EnterSpaceCore.xcframework for the Apple platforms.
#
# Usage: build-apple-xcframework.sh [debug|release]   (default: release)
#
# Produces all five slices: iOS device, iOS simulator, macOS (fat arm64+x86_64),
# tvOS device, tvOS simulator. Every one has prebuilt std on stable Rust, so
# there is no nightly path and no target can quietly drop out of the build.

source "$(dirname "${BASH_SOURCE[0]}")/env.sh"
cd "$CORE_DIR"

PROFILE="${1:-release}"
case "$PROFILE" in
  debug)   CARGO_FLAGS=(); PROFILE_DIR="debug" ;;
  release) CARGO_FLAGS=(--release); PROFILE_DIR="release" ;;
  *) echo "usage: $0 [debug|release]" >&2; exit 2 ;;
esac

OUT_DIR="$CORE_DIR/generated/apple"
XCFRAMEWORK="$OUT_DIR/EnterSpaceCore.xcframework"
LIB="libenterspace_core.a"

rm -rf "$OUT_DIR"
mkdir -p "$OUT_DIR"

# Every Apple target, tvOS included, has prebuilt std on stable. No nightly, no
# -Zbuild-std, nothing skipped — so the xcframework always carries all five
# slices and tvOS can never quietly fall out of the build.
build_target() {
  local target="$1"
  printf '  %-28s ' "$target"
  cargo build --target "$target" "${CARGO_FLAGS[@]}" --quiet \
    && echo "ok" || { echo "FAILED"; return 1; }
}

echo "==> building static libs ($PROFILE)"
failed=0
for t in "${APPLE_TARGETS[@]}"; do
  build_target "$t" || failed=1
done
[ "$failed" -eq 0 ] || { echo "error: one or more targets failed" >&2; exit 1; }

lib_path() { echo "$CARGO_TARGET_DIR/$1/$PROFILE_DIR/$LIB"; }

# macOS is a fat slice: arm64 + x86_64 in one library. Device and simulator
# slices must stay separate — xcframework rejects duplicate platform+arch pairs.
echo "==> lipo macOS slice"
mkdir -p "$OUT_DIR/macos"
lipo -create "$(lib_path aarch64-apple-darwin)" "$(lib_path x86_64-apple-darwin)" \
  -output "$OUT_DIR/macos/$LIB"

args=(
  -library "$(lib_path aarch64-apple-ios)"
  -library "$(lib_path aarch64-apple-ios-sim)"
  -library "$OUT_DIR/macos/$LIB"
  -library "$(lib_path aarch64-apple-tvos)"
  -library "$(lib_path aarch64-apple-tvos-sim)"
)

echo "==> creating xcframework"
# `cmd > log; rc=$?` does NOT work under `set -e` (inherited from env.sh) — the
# shell exits on the failure before rc is ever read, so the log is never shown.
XCF_LOG="${TMPDIR:-/tmp}/es-xcframework.log"
xcodebuild -create-xcframework "${args[@]}" -output "$XCFRAMEWORK" > "$XCF_LOG" 2>&1 || {
  rc=$?
  tail -30 "$XCF_LOG" >&2
  echo "error: xcodebuild -create-xcframework failed (rc=$rc); log: $XCF_LOG" >&2
  exit $rc
}

echo "==> done: $XCFRAMEWORK"
printf '    slices: %s\n' "$(ls "$XCFRAMEWORK" | grep -c '^\(ios\|macos\|tvos\)' || echo '?')"
# Build-artifact size only. Rust statically links all of std; the linker
# dead-strips it at final link. Use scripts/smoke-apple.sh for real linked size.
du -sh "$XCFRAMEWORK" | awk '{print "    size: " $1 "  (artifact, NOT app size)"}'
