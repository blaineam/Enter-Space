#!/bin/bash
#
# make-vm-variant.sh — build the copy of the FSKit test variant that the QA VM can run.
#
#   Scripts/fskit-tests/make-vm-variant.sh
#
# Takes the variant installed by Scripts/build-fskit-test-variant.sh, embeds profiles that include the
# VM's device (vm-profiles.mjs), and re-signs the two bundles with restricted entitlements (the app and
# the FSKit module). The host's own variant is not touched. Output:
#   ~/Library/Caches/EnterSpaceFSKitVM/Enter Space FSKit Test.app
set -euo pipefail
cd "$(dirname "$0")"

SRC="$HOME/Applications/Enter Space FSKit Test.app"
OUT_DIR="$HOME/Library/Caches/EnterSpaceFSKitVM"
DST="$OUT_DIR/Enter Space FSKit Test.app"
IDENTITY="${ES_SIGN_IDENTITY:-$(security find-identity -v -p codesigning | awk '/Apple Development/ {print $2; exit}')}"
[[ -d "$SRC" ]] || { echo "the test variant is not installed: run Scripts/build-fskit-test-variant.sh"; exit 3; }
[[ -n "$IDENTITY" ]] || { echo "no Apple Development signing identity"; exit 3; }

rm -rf "$DST" "$OUT_DIR/profiles"
mkdir -p "$OUT_DIR"
ditto "$SRC" "$DST"
xattr -cr "$DST"

node vm-profiles.mjs "$OUT_DIR/profiles"

APPEX="$DST/Contents/Extensions/EnterSpaceFSKit.appex"
cp "$OUT_DIR/profiles/com.blainemiller.ReSpace.fskittest.provisionprofile" "$DST/Contents/embedded.provisionprofile"
cp "$OUT_DIR/profiles/com.blainemiller.ReSpace.fskittest.FSKit.provisionprofile" "$APPEX/Contents/embedded.provisionprofile"

# Inner bundle first, then the app that contains it. --preserve-metadata keeps each bundle's
# entitlements, identifier, flags and runtime exactly as the build signed them.
for b in "$APPEX" "$DST"; do
  codesign --force --sign "$IDENTITY" --timestamp=none --preserve-metadata=identifier,entitlements,flags,runtime "$b"
done
codesign --verify --strict --verbose=1 "$APPEX" "$DST" 2>&1 | tail -2
touch "$DST/.vm-variant-stamp"
echo "VM variant: $DST"
