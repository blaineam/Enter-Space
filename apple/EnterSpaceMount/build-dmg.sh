#!/bin/bash
#
# build-dmg.sh — Build, sign, notarize, and package EnterSpaceMount as a DMG.
#
# Usage:
#   ./build-dmg.sh            # auto-detects everything from Keychain + project
#   ./build-dmg.sh --skip-notarize   # build + sign only (no Apple ID needed)
#
# What is auto-detected:
#   • Developer ID signing identity — found via `security find-identity`
#   • Team ID — hardcoded from the Xcode project (8ZVSPZYSVF)
#   • Apple ID — pulled from `notarytool` Keychain profile "EnterSpaceMount"
#
# First-time setup (one-time):
#   Store your notarization credentials in the Keychain so the script never
#   needs env vars:
#
#     xcrun notarytool store-credentials "EnterSpaceMount" \
#       --apple-id "you@example.com" \
#       --team-id "8ZVSPZYSVF" \
#       --password "xxxx-xxxx-xxxx-xxxx"
#
#   (The password is an app-specific password from appleid.apple.com)
#
# Optional env overrides:
#   DEVELOPER_ID_APP  — override auto-detected signing identity
#   ARCH              — "arm64", "x86_64", or "universal" (default: universal)
#   OUTPUT_DIR        — output directory (default: ./dist)
#
# Output:
#   dist/helper.dmg — Upload to wemiller.com/apps/enter-space/helper.dmg
#

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
cd "$SCRIPT_DIR"

# --- Parse flags ----------------------------------------------------------

SKIP_NOTARIZE=false
for arg in "$@"; do
    case "$arg" in
        --skip-notarize) SKIP_NOTARIZE=true ;;
        --help|-h)
            head -35 "$0" | tail -30
            exit 0 ;;
    esac
done

# --- Configuration --------------------------------------------------------

APP_NAME="EnterSpaceMount"
BUNDLE_ID="com.blainemiller.EnterSpaceMount"
TEAM_ID="8ZVSPZYSVF"
KEYCHAIN_PROFILE="EnterSpaceMount"
VERSION=$(plutil -extract CFBundleShortVersionString raw Info.plist 2>/dev/null || echo "1.0.0")

ARCH="${ARCH:-universal}"
OUTPUT_DIR="${OUTPUT_DIR:-${SCRIPT_DIR}/dist}"
mkdir -p "$OUTPUT_DIR"
OUTPUT_DIR="$(cd "$OUTPUT_DIR" && pwd)"
# Use /tmp to avoid Spotlight/Finder injecting xattrs into the .app bundle
BUILD_DIR=$(mktemp -d /tmp/enterspacemount-build.XXXXXX)
APP_BUNDLE="${BUILD_DIR}/${APP_NAME}.app"
DMG_NAME="helper.dmg"
ASSETS_DIR="${BUILD_DIR}/assets"

trap "rm -rf '$BUILD_DIR'" EXIT

# Source icon for generating the mount helper icon
SOURCE_ICON="${SCRIPT_DIR}/../EnterSpace/Assets.xcassets/Logo.imageset/App Icon Dark.png"

# --- Auto-detect signing identity -----------------------------------------

if [ -z "${DEVELOPER_ID_APP:-}" ]; then
    echo "=== Auto-detecting Developer ID signing identity ==="
    # Find the first valid "Developer ID Application" identity in the Keychain
    # Select by SHA-1 hash, not by name: a keychain holding more than one
    # Developer ID Application certificate for the team (renewals) makes the
    # name ambiguous and codesign refuses it. The hash is unique.
    DEVELOPER_ID_LINE=$(security find-identity -v -p codesigning \
        | grep "Developer ID Application" \
        | head -1 \
        || true)
    DEVELOPER_ID_APP=$(echo "$DEVELOPER_ID_LINE" | awk '{print $2}')
    DEVELOPER_ID_NAME=$(echo "$DEVELOPER_ID_LINE" | sed 's/.*"\(.*\)"/\1/')

    if [ -z "$DEVELOPER_ID_APP" ]; then
        echo "ERROR: No 'Developer ID Application' identity found in Keychain."
        echo "Make sure you have a Developer ID certificate installed."
        echo "  → Xcode → Settings → Accounts → Manage Certificates"
        exit 1
    fi
    echo "Found: $DEVELOPER_ID_NAME ($DEVELOPER_ID_APP)"
fi

command -v swift >/dev/null    || { echo "ERROR: swift not found"; exit 1; }
command -v codesign >/dev/null || { echo "ERROR: codesign not found"; exit 1; }

# --- Generate Assets (icon + DMG background) ------------------------------

echo "=== Generating app icon and DMG background ==="

if [ ! -f "$SOURCE_ICON" ]; then
    echo "WARNING: Source icon not found at $SOURCE_ICON"
    echo "  DMG will be created without custom icon/background."
    HAS_ASSETS=false
else
    mkdir -p "$ASSETS_DIR"
    swift "${SCRIPT_DIR}/generate-assets.swift" "$SOURCE_ICON" "$ASSETS_DIR"
    HAS_ASSETS=true
fi

# --- Build ----------------------------------------------------------------

echo "=== Building ${APP_NAME} (${ARCH}) ==="

mkdir -p "$BUILD_DIR"

# SwiftPM decides where products land (Swift 6.4 puts every arch under
# .build/out/Products/Release, older toolchains under .build/<triple>/release),
# so ask it rather than guess: --show-bin-path with the SAME flags as the
# build. A universal binary comes from ONE invocation carrying both --arch
# flags; two single-arch builds write the same product path in turn and
# leave nothing to lipo.
if [ "$ARCH" = "universal" ]; then
    swift build -c release --arch arm64 --arch x86_64
    BINARY="$(swift build -c release --arch arm64 --arch x86_64 --show-bin-path)/${APP_NAME}"
else
    swift build -c release --arch "$ARCH"
    BINARY="$(swift build -c release --arch "$ARCH" --show-bin-path)/${APP_NAME}"
fi
[ -f "$BINARY" ] || { echo "ERROR: built product not found at $BINARY"; exit 1; }

echo "Binary: ${BINARY} ($(du -h "$BINARY" | cut -f1))"

# --- Create .app bundle --------------------------------------------------

echo "=== Creating .app bundle ==="

rm -rf "$APP_BUNDLE"
mkdir -p "${APP_BUNDLE}/Contents/MacOS"
mkdir -p "${APP_BUNDLE}/Contents/Resources"

# COPYFILE_DISABLE prevents cp from copying resource forks and xattrs
COPYFILE_DISABLE=1 cp "$BINARY" "${APP_BUNDLE}/Contents/MacOS/${APP_NAME}"
COPYFILE_DISABLE=1 cp Info.plist "${APP_BUNDLE}/Contents/Info.plist"

# Copy icon if generated
if [ "$HAS_ASSETS" = true ] && [ -f "${ASSETS_DIR}/AppIcon.icns" ]; then
    COPYFILE_DISABLE=1 cp "${ASSETS_DIR}/AppIcon.icns" "${APP_BUNDLE}/Contents/Resources/AppIcon.icns"
    echo "  Icon: AppIcon.icns"
fi

# Nuke every extended attribute on the bundle — Finder loves adding
# com.apple.FinderInfo to .app dirs in Spotlight-indexed folders
xattr -cr "${APP_BUNDLE}"

# --- Sign with Developer ID + Hardened Runtime ----------------------------

echo "=== Signing with: $DEVELOPER_ID_APP ==="

# Strip xattrs one more time immediately before signing (race with Spotlight)
xattr -cr "${APP_BUNDLE}"
codesign --force --deep --options runtime \
    --sign "$DEVELOPER_ID_APP" \
    --entitlements EnterSpaceMount.entitlements \
    --timestamp \
    "${APP_BUNDLE}"

codesign -vvv --deep --strict "${APP_BUNDLE}"
echo "Signature verified."

# --- Create Styled DMG ---------------------------------------------------

echo "=== Creating DMG ==="

DMG_PATH="${OUTPUT_DIR}/${DMG_NAME}"
rm -f "$DMG_PATH"

VOLNAME="Enter Space Mount Helper"
DMG_TEMP="${BUILD_DIR}/temp"

# Clean up any stale mounts from previous failed runs
if [ -d "/Volumes/${VOLNAME}" ]; then
    echo "  Cleaning up stale mount..."
    diskutil unmount force "/Volumes/${VOLNAME}" 2>/dev/null || true
    sleep 1
fi

# Stage DMG contents (app only — Applications alias added via Finder after mount)
DMG_STAGING="${BUILD_DIR}/dmg-staging"
rm -rf "$DMG_STAGING"
mkdir -p "$DMG_STAGING"
cp -R "$APP_BUNDLE" "$DMG_STAGING/"
ln -s /Applications "$DMG_STAGING/Applications"

# Create writable HFS+ DMG from staging folder
hdiutil create -srcfolder "$DMG_STAGING" -volname "$VOLNAME" \
    -fs "HFS+" -ov -format UDRW \
    "${DMG_TEMP}.dmg"

VOLUME="/Volumes/${VOLNAME}"

# Mount for styling
echo "=== Styling DMG window ==="
ATTACH_OUT=$(hdiutil attach -readwrite -noverify "${DMG_TEMP}.dmg")
DEVICE=$(echo "$ATTACH_OUT" | head -1 | awk '{print $1}')
echo "  Device: $DEVICE"
echo "  Volume: $VOLUME"

# Replace Unix symlink with Finder alias (shows proper Applications folder icon)
rm -f "${VOLUME}/Applications"
osascript -e 'tell application "Finder" to make alias file to (path to applications folder) at POSIX file "'"${VOLUME}"'" with properties {name:"Applications"}' 2>/dev/null || ln -s /Applications "${VOLUME}/Applications"

# Copy background image ONTO the mounted volume (hdiutil -srcfolder drops dot-dirs)
if [ "$HAS_ASSETS" = true ] && [ -f "${ASSETS_DIR}/dmg-background.jpg" ]; then
    mkdir -p "${VOLUME}/.background"
    COPYFILE_DISABLE=1 cp "${ASSETS_DIR}/dmg-background.jpg" "${VOLUME}/.background/background.jpg"
    SetFile -a V "${VOLUME}/.background" 2>/dev/null || true
    echo "  Background: $(du -h "${ASSETS_DIR}/dmg-background.jpg" | cut -f1)"
fi

# Give Finder time to index the volume
sleep 3

# AppleScript to set window appearance
osascript <<APPLESCRIPT
tell application "Finder"
    tell disk "${VOLNAME}"
        open
        delay 3

        set current view of container window to icon view
        set toolbar visible of container window to false
        set statusbar visible of container window to false
        set sidebar width of container window to 0
        set bounds of container window to {200, 200, 860, 600}

        set viewOptions to icon view options of container window
        set arrangement of viewOptions to not arranged
        set icon size of viewOptions to 100

        -- Background image
        try
            set background picture of viewOptions to file ".background:background.jpg"
        end try

        -- Position icons
        try
            set position of item "EnterSpaceMount.app" of container window to {145, 185}
        end try
        try
            set position of item "Applications" of container window to {515, 185}
        end try

        -- Push .background off-screen
        try
            set position of item ".background" of container window to {999, 999}
        end try

        close
        delay 2
        open
        delay 2
        close
    end tell
end tell
APPLESCRIPT

# Close any Finder windows and wait for filesystem sync
osascript -e 'tell application "Finder" to close every window' 2>/dev/null || true
sleep 3
sync
sync
sleep 2

# Unmount using device path (not volume path — avoids unmounting stale mounts)
echo "  Unmounting $DEVICE..."
diskutil unmount "$DEVICE" 2>/dev/null \
    || diskutil unmount force "$DEVICE" 2>/dev/null \
    || hdiutil detach "$DEVICE" -force 2>/dev/null \
    || true
sleep 1

# Verify unmounted
if [ -d "$VOLUME" ]; then
    echo "  Still mounted, force detaching..."
    hdiutil detach "$DEVICE" -force 2>/dev/null || true
    sleep 2
fi

# Convert to compressed read-only DMG
hdiutil convert "${DMG_TEMP}.dmg" -format UDZO -imagekey zlib-level=9 -o "$DMG_PATH"

codesign --force --sign "$DEVELOPER_ID_APP" --timestamp "$DMG_PATH"

echo "DMG: ${DMG_PATH} ($(du -h "$DMG_PATH" | cut -f1))"

# --- Notarize + Staple ---------------------------------------------------

if [ "$SKIP_NOTARIZE" = true ]; then
    echo ""
    echo "=== Skipping notarization (--skip-notarize) ==="
else
    echo "=== Submitting for notarization ==="

    xcrun notarytool submit "$DMG_PATH" \
        --keychain-profile "$KEYCHAIN_PROFILE" \
        --wait

    echo "=== Stapling notarization ticket ==="
    xcrun stapler staple "$DMG_PATH"
fi

# --- Done -----------------------------------------------------------------

echo ""
echo "=== SUCCESS ==="
echo "DMG: ${DMG_PATH} ($(du -h "$DMG_PATH" | cut -f1))"
echo "Version: ${VERSION}"
echo ""
echo "Upload to your portfolio:"
echo "  cp ${DMG_PATH} /path/to/blaineam.github.io/apps/enter-space/helper.dmg"
echo "  cd /path/to/blaineam.github.io && git add -A && git commit -m 'Update EnterSpaceMount helper v${VERSION}' && git push"
echo ""
