#!/bin/bash
#
# build-fskit-test-variant.sh
#
# Builds and installs "Enter Space FSKit Test" — a DISPOSABLE, fully isolated
# variant of Enter Space used to exercise the EnterSpaceFSKit filesystem module
# end-to-end without any possibility of touching the user's real remotes.
#
# WHY A SEPARATE VARIANT
# ----------------------
# The FSKit module gets its data from the rclone `vfsbridge` running inside the
# main app, so testing a mount requires launching the app. Launching a Debug
# build that shares production identity is destructive: every cold launch fires
# all enabled scheduled syncs (the last-trigger map is in-memory only), runs a
# versioning sweep that `operations/purge`s remote data, and rewrites
# rclone.conf across the Keychain/KVS/disk tiers. See docs/FSKIT.md §3.7.
#
# HOW THE ISOLATION WORKS
# -----------------------
#   1. Distinct bundle identifiers      (…ReSpace.fskittest*)
#   2. Distinct App Group               (group.com.blainemiller.ReSpace.fskittest)
#      -> the variant's rclone.conf lives in a DIFFERENT Group Container, and
#         containerURL() returns nil for the production group, so the real
#         config is unreachable, not merely un-written.
#   3. Distinct display name            ("Enter Space FSKit Test")
#   4. ES_FSKIT_TEST compile flag       -> hard guards on executeSync,
#         versioning maintenance, serve auto-launch, versioning-config repair.
#   5. Entitlements with no iCloud / KVS / APNs / production keychain groups.
#   6. Distinct VOLUME NAME ("Enter Space FSKit Test", so the volume lands at
#      /Volumes/Enter Space FSKit Test) and distinct RESOURCE URL
#      (enterspace:bridge-fskittest — fskitd keys its resource records by URL
#      and answers EBUSY to a second load of the live volume's) -> the variant
#      can be mounted on a machine whose real /Volumes/Enter Space is up, and
#      neither app adopts, sweeps or unmounts the other's volume
#      (FSKitMountManager.isOurVolume / .resourceString).
#
# NO PROJECT FILE SURGERY. Every difference is applied as an xcodebuild setting
# override. Per-target values use nested variable expansion — a command-line
# setting of `$(ES_TEST_BID_$(TARGET_NAME))` resolves per target, which is what
# makes a single invocation able to give each target its own identifier.
#
# CONSTRAINTS honoured here:
#   * Either Xcode. PLzmaSDK is pinned by revision, so the app builds under
#     Xcode 26.6 and Xcode 27 alike; whatever `xcode-select -p` (or
#     DEVELOPER_DIR) names is used. The app-direct mount needs the macOS 27
#     RUNTIME, not the 27 SDK — on macOS 27 the variant mounts its volume
#     itself (ESMountRoute), with no helper installed or reachable.
#   * -allowProvisioningUpdates is MANDATORY. Without it xcodebuild never
#     contacts the portal and silently falls back to the wildcard
#     "Mac Team Provisioning Profile: *", which carries neither App Groups nor
#     FSKit Module — producing misleading "profile doesn't include capability"
#     errors that look like portal problems but are stale-profile problems.
#     It is passed WITH the App Store Connect API key from ~/.rocket/config.json
#     whenever that key exists: a headless portal round-trip on the interactive
#     Apple ID session can drop that session (a 2FA refresh cannot happen
#     headlessly), which then breaks every local device install until the
#     account is re-added in Xcode. The key path avoids the session entirely.
#   * Never ad-hoc sign, never CODE_SIGNING_ALLOWED=NO — that strips App Group
#     and Keychain access and the variant would silently lose its container.
#
set -euo pipefail

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$REPO"

# ---- is the bridge we are about to ship older than its source? -------------
# The vfsbridge server is Go, compiled into rclone.xcframework by
# EnterSpaceShared/rclone/build-rclone.sh. `xcodebuild` does NOT rebuild it —
# it links whatever binary is sitting there. So a committed, tested, pushed fix
# to vfsbridge is INERT until that script is run, and nothing anywhere says so.
#
# That cost three full measurement cycles on 2026-07-19: a doLookup fix was
# committed at 15:14 against a framework built at 09:13, and every run after it
# was measuring six-hour-old bridge code while the source said otherwise.
# Warn, don't fail: most rclone-fork commits do not touch the bridge, and this
# comparison cannot tell which do.
FORK_DIR="$(cd "$REPO/../rclone-fork" 2>/dev/null && pwd || true)"
XCFW="$REPO/EnterSpaceShared/rclone/rclone.xcframework"
if [ -n "$FORK_DIR" ] && [ -d "$XCFW" ]; then
    FORK_EPOCH="$(cd "$FORK_DIR" && git log -1 --format=%ct -- librclone/vfsbridge 2>/dev/null || echo 0)"
    FW_EPOCH="$(stat -f %m "$XCFW" 2>/dev/null || echo 0)"
    if [ "$FORK_EPOCH" -gt "$FW_EPOCH" ] 2>/dev/null; then
        echo
        echo "!! WARNING: vfsbridge source is NEWER than the built framework."
        echo "     last vfsbridge commit : $(date -r "$FORK_EPOCH" '+%Y-%m-%d %H:%M')"
        echo "     rclone.xcframework    : $(date -r "$FW_EPOCH" '+%Y-%m-%d %H:%M')"
        echo "   This build will ship the OLDER bridge. Any vfsbridge fix you are"
        echo "   testing is not in it. Rebuild it first:"
        echo "     ./EnterSpaceShared/rclone/build-rclone.sh"
        echo "   (back the framework up first — a failed build replaces it)"
        echo
    fi
fi

DERIVED="/tmp/es-fskit-iso"
SPM_CACHE="/tmp/es-spm-cache"
INSTALL_DIR="$HOME/Applications"
APP_NAME="Enter Space FSKit Test"

BID_APP="com.blainemiller.ReSpace.fskittest"
EXT_ENT="EnterSpace/EnterSpaceExtensions-FSKitTest.entitlements"

echo "==> Building $APP_NAME"
echo "    derivedData: $DERIVED"
echo "    Xcode:       $(xcodebuild -version | head -1)  ($(xcode-select -p))"

# Portal auth for -allowProvisioningUpdates: the ASC API key when rocket has
# one configured, so the interactive Apple ID session is never spent headlessly.
ASC_AUTH=()
ROCKET_CONF="$HOME/.rocket/config.json"
if [ -r "$ROCKET_CONF" ]; then
  ASC_KEY_PATH="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1])).get("ascKeyPath",""))' "$ROCKET_CONF" 2>/dev/null || true)"
  ASC_KEY_ID="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1])).get("ascKeyId",""))' "$ROCKET_CONF" 2>/dev/null || true)"
  ASC_ISSUER_ID="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1])).get("ascIssuerId",""))' "$ROCKET_CONF" 2>/dev/null || true)"
  if [ -n "$ASC_KEY_PATH" ] && [ -r "$ASC_KEY_PATH" ] && [ -n "$ASC_KEY_ID" ] && [ -n "$ASC_ISSUER_ID" ]; then
    ASC_AUTH=(-authenticationKeyPath "$ASC_KEY_PATH" -authenticationKeyID "$ASC_KEY_ID" -authenticationKeyIssuerID "$ASC_ISSUER_ID")
    echo "    portal auth: ASC API key $ASC_KEY_ID"
  fi
fi
if [ ${#ASC_AUTH[@]} -eq 0 ]; then
  echo "    portal auth: interactive Apple ID session (no ASC key in $ROCKET_CONF)"
fi

# ES_VARIANT_COVERAGE=1: instrument the variant for line coverage, so the QA
# harnesses (Scripts/fskit-tests, Scripts/fpe-tests) can collect it from the
# EXTENSION processes the system launches (FSKitCoverageFlush / FPECoverageFlush
# write .profraw files into the test App Group's qa-coverage/ folder). No debug
# dylib: one image per process keeps one profile runtime per process.
COV_ARGS=()
SWIFT_COND='$(inherited) ES_FSKIT_TEST'
if [ "${ES_VARIANT_COVERAGE:-0}" = 1 ]; then
  COV_ARGS=(CLANG_COVERAGE_MAPPING=YES CLANG_COVERAGE_MAPPING_LINKER_ARGS=YES ENABLE_DEBUG_DYLIB=NO)
  SWIFT_COND='$(inherited) ES_FSKIT_TEST ES_QA_COVERAGE'
  echo "    coverage:    instrumented (ES_VARIANT_COVERAGE=1)"
fi

xcodebuild \
  -project EnterSpace.xcodeproj \
  -scheme EnterSpace \
  -configuration Debug \
  -destination 'platform=macOS,arch=arm64' \
  -derivedDataPath "$DERIVED" \
  -clonedSourcePackagesDirPath "$SPM_CACHE" \
  -allowProvisioningUpdates "${ASC_AUTH[@]}" \
  SWIFT_ACTIVE_COMPILATION_CONDITIONS="$SWIFT_COND" \
  GCC_PREPROCESSOR_DEFINITIONS='$(inherited) ES_FSKIT_TEST=1' \
  PRODUCT_BUNDLE_IDENTIFIER='$(ES_TEST_BID_$(TARGET_NAME))' \
  CODE_SIGN_ENTITLEMENTS='$(ES_TEST_ENT_$(TARGET_NAME))' \
  ES_FPE_DOCUMENT_GROUP="group.$BID_APP" \
  ES_TEST_BID_EnterSpace="$BID_APP" \
  ES_TEST_BID_EnterSpaceFSKit="$BID_APP.FSKit" \
  ES_TEST_BID_EnterSpaceFiles="$BID_APP.ReSpaceFiles" \
  ES_TEST_BID_EnterSpaceFilesUI="$BID_APP.EnterSpaceFilesUI" \
  ES_TEST_BID_EnterSpaceShareMac="$BID_APP.sharemac" \
  ES_TEST_BID_EnterSpaceShare="$BID_APP.share" \
  ES_TEST_BID_EnterSpaceWidgets="$BID_APP.Widgets" \
  ES_TEST_ENT_EnterSpace="EnterSpace/EnterSpace-FSKitTest.entitlements" \
  ES_TEST_ENT_EnterSpaceFSKit="EnterSpaceFSKit/EnterSpaceFSKit-FSKitTest.entitlements" \
  ES_TEST_ENT_EnterSpaceFiles="$EXT_ENT" \
  ES_TEST_ENT_EnterSpaceFilesUI="$EXT_ENT" \
  ES_TEST_ENT_EnterSpaceShareMac="$EXT_ENT" \
  ES_TEST_ENT_EnterSpaceShare="$EXT_ENT" \
  ES_TEST_ENT_EnterSpaceWidgets="$EXT_ENT" \
  ${COV_ARGS[@]+"${COV_ARGS[@]}"} \
  build

BUILT="$DERIVED/Build/Products/Debug/Enter Space.app"
[ -d "$BUILT" ] || { echo "!! build product missing: $BUILT"; exit 1; }

# Install to ~/Applications, NOT /tmp and NOT /Applications.
#   * /tmp is excluded from Spotlight, so LaunchServices cannot read the bundle
#     (mdls returns a null CFBundleIdentifier) and System Settings will not list
#     the extension under File System Extensions at all.
#   * /Applications holds the user's real Enter Space.app and must not be touched.
DEST="$INSTALL_DIR/$APP_NAME.app"
echo "==> Installing to $DEST"
mkdir -p "$INSTALL_DIR"
rm -rf "$DEST"
cp -R "$BUILT" "$DEST"

# Rename the display name so the variant is unmistakable in System Settings,
# the Dock and the menu bar. CFBundleName drives the File System Extensions
# list; CFBundleDisplayName drives Finder/Dock.
/usr/libexec/PlistBuddy -c "Set :CFBundleName '$APP_NAME'" "$DEST/Contents/Info.plist" 2>/dev/null || \
  /usr/libexec/PlistBuddy -c "Add :CFBundleName string '$APP_NAME'" "$DEST/Contents/Info.plist"
/usr/libexec/PlistBuddy -c "Set :CFBundleDisplayName '$APP_NAME'" "$DEST/Contents/Info.plist" 2>/dev/null || \
  /usr/libexec/PlistBuddy -c "Add :CFBundleDisplayName string '$APP_NAME'" "$DEST/Contents/Info.plist"

# ---------------------------------------------------------------------------
# Give the variant's FSKit module a DISTINCT filesystem identity.
#
# This is a SAFETY requirement, not cosmetics. The production module and this
# variant are built from the same EnterSpaceFSKit/Info.plist, so out of the box
# they share, byte for byte:
#
#     FSShortName          EnterSpaceFSKitshortname
#     FSName               EnterSpaceFSKitName
#     FSPersonalities key  EnterSpaceFSKitPersonality
#     CFBundleName         EnterSpaceFSKit
#
# Two consequences, both bad:
#
#   1. `mount -F -t EnterSpaceFSKitshortname …` is AMBIGUOUS when both modules
#      are registered. The isolated variant cannot be reliably targeted, and the
#      module that actually loads may be the production-identity one — which
#      carries the production App Group, i.e. the real rclone.conf and all 59
#      real remotes. A write through that mount would hit real cloud storage.
#
#   2. System Settings > File System Extensions labels the row from the module
#      bundle name, so BOTH rows read "EnterSpaceFSKit" with nothing to tell
#      them apart. The user cannot give informed consent to one and not the
#      other, and an observer cannot tell which one they consented to.
#
# So the variant gets its own short name, its own FSName and its own bundle
# display name. After this, `-t $FS_SHORT_NAME` resolves to exactly one module
# and the Settings row is self-identifying.
APPEX="$DEST/Contents/Extensions/EnterSpaceFSKit.appex"
APPEX_PLIST="$APPEX/Contents/Info.plist"
FS_SHORT_NAME="EnterSpaceFSKitTestshortname"
FS_NAME="EnterSpaceFSKitTestName"

echo "==> Rewriting module identity to $FS_SHORT_NAME"
/usr/libexec/PlistBuddy -c "Set :EXAppExtensionAttributes:FSShortName $FS_SHORT_NAME" "$APPEX_PLIST"
/usr/libexec/PlistBuddy -c "Set :EXAppExtensionAttributes:FSPersonalities:EnterSpaceFSKitPersonality:FSName $FS_NAME" "$APPEX_PLIST"
/usr/libexec/PlistBuddy -c "Set :CFBundleDisplayName 'Enter Space FSKit Test'" "$APPEX_PLIST"
/usr/libexec/PlistBuddy -c "Set :CFBundleName 'Enter Space FSKit Test'" "$APPEX_PLIST"

# Re-sign the appex (inner code first, then the outer wrapper below). Same rule
# as the app: sign with the entitlements Xcode actually applied, extracted from
# the built product — the source .entitlements file still has unexpanded
# $(AppIdentifierPrefix) placeholders.
APPEX_ENT="$(mktemp -t es-fskit-appex-ent).plist"
codesign -d --entitlements :- --xml "$BUILT/Contents/Extensions/EnterSpaceFSKit.appex" > "$APPEX_ENT" 2>/dev/null
APPEX_IDENTITY="$(codesign -dvv "$BUILT/Contents/Extensions/EnterSpaceFSKit.appex" 2>&1 | sed -n 's/^Authority=\(Apple Development.*\)$/\1/p' | head -1)"
if [ -n "$APPEX_IDENTITY" ] && [ -s "$APPEX_ENT" ]; then
  codesign --force --sign "$APPEX_IDENTITY" --entitlements "$APPEX_ENT" "$APPEX"
  rm -f "$APPEX_ENT"
else
  echo "!! could not re-sign appex"; exit 1
fi

# Editing Info.plist invalidates the signature, so the app wrapper must be
# re-signed with the SAME real identity the build used. Deep-signing is
# deliberately avoided so the already-correct nested appex signatures (and their
# provisioning profiles) are preserved untouched.
#
# CRITICAL: re-sign with the entitlements Xcode ACTUALLY APPLIED, extracted back
# out of the built binary — not with the source .entitlements file. The source
# file contains `$(AppIdentifierPrefix)` placeholders that only Xcode expands.
# Signing with the raw file bakes the literal string `$(AppIdentifierPrefix)…`
# into the keychain-access-groups, which no provisioning profile can satisfy;
# amfid then refuses to launch the app with
#     AppleMobileFileIntegrityError Code=-413 "No matching profile found"
# and launchd reports the opaque "Launchd job spawn failed" / POSIX 163.
ENT_TMP="$(mktemp -t es-fskit-ent).plist"
codesign -d --entitlements :- --xml "$BUILT" > "$ENT_TMP" 2>/dev/null
IDENTITY="$(codesign -dvv "$BUILT" 2>&1 | sed -n 's/^Authority=\(Apple Development.*\)$/\1/p' | head -1)"
if [ -n "$IDENTITY" ] && [ -s "$ENT_TMP" ]; then
  echo "==> Re-signing wrapper with: $IDENTITY"
  echo "    entitlements extracted from built product ($(wc -c < "$ENT_TMP") bytes)"
  codesign --force --sign "$IDENTITY" --entitlements "$ENT_TMP" "$DEST"
  rm -f "$ENT_TMP"
else
  echo "!! Could not determine signing identity or extract entitlements; aborting."
  exit 1
fi

# Sanity: the app must actually be launchable. A silent signature problem here
# surfaces much later as an unexplained launch failure.
codesign --verify --strict "$DEST" || { echo "!! signature verification failed"; exit 1; }

# Evict the BUILD PRODUCT from LaunchServices/PlugInKit before registering the
# installed copy. xcodebuild auto-registers whatever it builds, and the build
# product under DerivedData still carries the PRODUCTION FSShortName
# (EnterSpaceFSKitshortname) -- the identity rewrite below only ever touches
# $DEST. Leave it registered and `mount -F -t EnterSpaceFSKitTestshortname`
# silently resolves to the wrong module, or the two collide on one shortname and
# a "test" mount reaches the user's REAL remotes. This bit us for real: the
# System Settings row the user consented to was the /tmp build, not this one.
BUILT_APPEX="$BUILT/Contents/Extensions/EnterSpaceFSKit.appex"
if [ -d "$BUILT_APPEX" ]; then
  pluginkit -r "$BUILT_APPEX" 2>/dev/null || true
  /System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister \
    -u "$BUILT" 2>/dev/null || true
fi

# Make LaunchServices index the INSTALLED copy so System Settings lists it.
/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister \
  -f "$DEST"
pluginkit -a "$DEST/Contents/Extensions/EnterSpaceFSKit.appex" 2>/dev/null || true

# Fail loudly if anything other than exactly one TEST-VARIANT module is
# registered, or if the registered one isn't the installed copy. A silent
# mis-registration here is the difference between a scratch dir and 59 real
# cloud remotes. The PRODUCTION module (com.blainemiller.ReSpace.FSKit) being
# registered alongside is the normal state of a machine that runs the real app
# and is not a collision: the two modules carry different short names, bundle
# ids, App Groups and volume names, so nothing resolves to the wrong one.
#
# pluginkit indexes asynchronously and a flat `sleep 2` is not always enough --
# a clean build has been failed by this guard while the registration it was
# checking for landed a second later. Poll instead. The guard itself is
# unchanged and still fails closed; only the settle time is now adaptive.
REG=0
REG_PATH=""
for _ in $(seq 1 15); do
  REG=$(pluginkit -m -v -p com.apple.fskit.fsmodule 2>/dev/null | grep -ci "ReSpace.fskittest" || true)
  REG_PATH=$(pluginkit -m -v -p com.apple.fskit.fsmodule 2>/dev/null | grep -i "ReSpace.fskittest" | head -1)
  if [ "$REG" = "1" ] && printf '%s' "$REG_PATH" | grep -q "$DEST"; then break; fi
  sleep 1
done
if [ "$REG" != "1" ] || ! printf '%s' "$REG_PATH" | grep -q "$DEST"; then
  echo "!! FSKit module registration is not clean -- refusing to hand you a mountable build."
  echo "   expected exactly 1 test-variant module at: $DEST"
  pluginkit -m -v -p com.apple.fskit.fsmodule 2>/dev/null | grep -i "ReSpace" | sed 's/^/   /'
  exit 1
fi

echo
echo "==> Verification"
codesign -dv --entitlements - "$DEST/Contents/Extensions/EnterSpaceFSKit.appex" 2>&1 | \
  grep -E "Identifier|application-groups|fsmodule|group\." || true
echo
mdls -name kMDItemCFBundleIdentifier "$DEST" || true
echo
echo
echo "Module identity:"
/usr/libexec/PlistBuddy -c "Print :EXAppExtensionAttributes:FSShortName" "$APPEX_PLIST"
/usr/libexec/PlistBuddy -c "Print :CFBundleName" "$APPEX_PLIST"
echo
echo "Installed: $DEST"
echo "Next: enable \"Enter Space FSKit Test\" in System Settings > General >"
echo "      Login Items & Extensions > File System Extensions."
echo "      (Needed after EVERY install, even one that did not touch the appex:"
echo "       FSKit keys the toggle to the plugin record, and the re-registration"
echo "       above creates a new one — same CDHash, new UUID, consent gone.)"
echo "On macOS 27 the variant then mounts its own volume at launch, app-direct,"
echo "at /Volumes/Enter Space FSKit Test — no helper. To drive the pre-27 route"
echo "by hand:  mount -F -t $FS_SHORT_NAME enterspace://\$(cat \\"
echo "             ~/Library/Group\\ Containers/group.com.blainemiller.ReSpace.fskittest/fskit-bridge-addr) <mountpoint>"
