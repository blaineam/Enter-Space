#!/usr/bin/env bash
# Verifies the core compiles for every target this project ships.
#
# `cargo check` does not link, so MSVC and Android targets are checkable from
# macOS without their linkers or SDKs. Producing an actual *binary* for Windows
# still needs a Windows host (or cargo-xwin); see docs/cross-platform/03-WINDOWS.md.
#
# All Apple targets — tvOS included — have prebuilt std on stable. There is no
# nightly path and nothing is skipped: every target in the list is really checked.
#
# Usage: check-targets.sh [apple|windows|android|all]

source "$(dirname "${BASH_SOURCE[0]}")/env.sh"

group="${1:-all}"
targets=()
case "$group" in
  apple)   targets=("${APPLE_TARGETS[@]}") ;;
  windows) targets=("${WINDOWS_TARGETS[@]}") ;;
  android) targets=("${ANDROID_TARGETS[@]}") ;;
  all)     targets=("${APPLE_TARGETS[@]}" "${WINDOWS_TARGETS[@]}" "${ANDROID_TARGETS[@]}") ;;
  *) echo "usage: $0 [apple|windows|android|all]" >&2; exit 2 ;;
esac

cd "$CORE_DIR"

installed="$(rustup target list --installed)"
missing=()
for t in "${targets[@]}"; do
  grep -qx "$t" <<<"$installed" || missing+=("$t")
done
if (( ${#missing[@]} > 0 )); then
  echo "error: targets not installed: ${missing[*]}" >&2
  echo "       rustup target add ${missing[*]}" >&2
  exit 1
fi

failed=()
for t in "${targets[@]}"; do
  printf '  %-30s ' "$t"
  if cargo check --target "$t" --quiet; then
    echo "ok"
  else
    echo "FAILED"; failed+=("$t")
  fi
done

if (( ${#failed[@]} > 0 )); then
  echo "error: ${#failed[@]} target(s) failed: ${failed[*]}" >&2
  exit 1
fi
echo "all ${#targets[@]} targets ok"
