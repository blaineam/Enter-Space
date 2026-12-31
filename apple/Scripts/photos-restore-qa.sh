#!/bin/bash
#
# photos-restore-qa.sh — Soren `photos-restore` suite.
#
# Runs EnterSpaceTests/PhotosRestoreTests on a DEDICATED iOS simulator that has
# Photos access, so the PhotoKit cases actually run instead of skipping:
#   • a Live Photo pair becomes ONE Live Photo; a mismatched pair falls back
#     to a still with a note; an edit comes back as an edit,
#   • end to end from a backup folder: format-2 + format-1 sidecars, nested
#     album folders, smart albums left alone, and a second pass that skips
#     everything as already in the library,
#   • backup format 2 written fresh, and a format-1 backup migrated in place
#     on the next run without re-exporting the photo.
#
# Why not the plain `ios-unit` suite: Soren's xcodebuild runner can't grant a
# simulator Photos access, and the shared iPhone 17 Pro there is driven by
# other agents' suites — PhotoKit tests write to the simulator's library, so
# they get a device of their own.
#
# Never touches a Mac's Photos library: the PhotoKit cases are compiled for
# the iOS simulator only. Exit 0 = every test ran and passed; a SKIPPED
# PhotoKit test counts as a failure here, because skipping is exactly what
# this suite exists to prevent.

set -uo pipefail
cd "$(dirname "$0")/.."

DEVICE_NAME="ES Photos Restore QA"
DEVICE_TYPE="com.apple.CoreSimulator.SimDeviceType.iPhone-17-Pro"
BUNDLE_ID="com.blainemiller.ReSpace"
DERIVED="${SOREN_DERIVED_DATA:-/tmp/soren-dd-enter-space-photos-restore}"
LOG="$(mktemp -t photos-restore-qa).log"
export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"

# The newest plain iOS runtime installed (26 or later). Device-specific variants
# (their identifier carries a model suffix) are left out.
RUNTIME=$(xcrun simctl list runtimes | grep -E '^iOS (2[6-9]|[3-9][0-9])\.' | grep -v unavailable \
  | sed -E 's/.* - (com\.apple\.CoreSimulator\.SimRuntime\.[^ ]+).*/\1/' \
  | grep -E '\.iOS-[0-9]+-[0-9]+$' | tail -1)
if [ -z "$RUNTIME" ]; then
  echo "photos-restore: no iOS 26 or later simulator runtime installed"
  exit 1
fi

UDID=$(xcrun simctl list devices | grep -F "    $DEVICE_NAME (" | head -1 | sed -E 's/.*\(([0-9A-F-]{36})\).*/\1/')
if [ -z "$UDID" ]; then
  UDID=$(xcrun simctl create "$DEVICE_NAME" "$DEVICE_TYPE" "$RUNTIME") || exit 1
  echo "photos-restore: created simulator $DEVICE_NAME ($UDID)"
fi

# The tests never delete what they create: every PhotoKit delete shows a
# confirmation alert, which stalls an unattended run until someone taps it.
# They don't need a clean library either — every case uses its own random
# capture date, unique album names and a fresh restore ledger — so leftovers
# from earlier runs (a few tiny JPEGs each) can't change a result. The device
# is deliberately NOT erased: once Enter Space's File Provider has run in a
# simulator, `simctl erase` fails with EPERM on its dataless CloudStorage
# placeholder (see the simulator-traps notes).
xcrun simctl shutdown "$UDID" >/dev/null 2>&1

cleanup() {
  # A running simulator costs the whole machine (shared-fleet notes).
  xcrun simctl shutdown "$UDID" >/dev/null 2>&1
}
trap cleanup EXIT

# First boot creates the TCC database; then grant Photos with the device shut
# down. NOT `simctl privacy grant photos`: on the iOS 26 runtime it writes an
# auth_version-1 record that PhotoKit treats as stale — the app is prompted
# again, the unattended prompt times out, and the record flips to DENIED, so
# every PhotoKit case skipped. A version-2 "allowed" record is honored.
xcrun simctl boot "$UDID" && xcrun simctl bootstatus "$UDID" -b >/dev/null
xcrun simctl shutdown "$UDID"
TCC_DB="$HOME/Library/Developer/CoreSimulator/Devices/$UDID/data/Library/TCC/TCC.db"
sqlite3 "$TCC_DB" "INSERT OR REPLACE INTO access (service, client, client_type, auth_value, auth_reason, auth_version, flags) VALUES ('kTCCServicePhotos', '$BUNDLE_ID', 0, 2, 2, 2, 0);" || exit 1
xcrun simctl boot "$UDID" && xcrun simctl bootstatus "$UDID" -b >/dev/null

# The build is ad-hoc SIGNED ("-") rather than CODE_SIGNING_ALLOWED=NO like
# the other suites, so the test host has a real code identity for TCC.
RESULT="$(mktemp -d -t photos-restore-qa)/PhotosRestore.xcresult"
xcodebuild test \
  -project EnterSpace.xcodeproj -scheme EnterSpace \
  -destination "platform=iOS Simulator,id=$UDID" \
  -derivedDataPath "$DERIVED" \
  -resultBundlePath "$RESULT" \
  -parallel-testing-enabled NO -collect-test-diagnostics never \
  -only-testing:EnterSpaceTests/PhotosRestoreTests \
  CODE_SIGN_IDENTITY=- CODE_SIGN_STYLE=Manual DEVELOPMENT_TEAM= PROVISIONING_PROFILE_SPECIFIER= \
  >"$LOG" 2>&1
STATUS=$?

# Judge from the RESULT BUNDLE, not the log: a signed test host doesn't
# stream per-test lines to stdout, so a log grep reads skips as green.
python3 - "$RESULT" <<'PY'
import json, subprocess, sys
raw = subprocess.run(["xcrun", "xcresulttool", "get", "test-results", "tests", "--path", sys.argv[1]],
                     capture_output=True, text=True).stdout
try:
    data = json.loads(raw)
except ValueError:
    print("photos-restore: no readable test results")
    sys.exit(1)
counts = {}
def walk(node):
    if node.get("nodeType") == "Test Case":
        result = node.get("result", "?")
        counts[result] = counts.get(result, 0) + 1
        mark = {"Passed": "ok", "Skipped": "SKIPPED", "Failed": "FAILED"}.get(result, result)
        print("  %-8s %s" % (mark, node.get("name")))
        if result != "Passed":
            for child in node.get("children") or []:
                print("           " + str(child.get("name", ""))[:300])
    for child in node.get("children") or []:
        walk(child)
for node in data.get("testNodes", []):
    walk(node)
print("photos-restore: " + ", ".join("%d %s" % (v, k.lower()) for k, v in sorted(counts.items())))
# Skips are failures here: this suite exists to run the PhotoKit cases.
sys.exit(0 if counts.get("Passed") and not (counts.get("Failed") or counts.get("Skipped")) else 1)
PY
VERDICT=$?

if [ $STATUS -ne 0 ] || [ $VERDICT -ne 0 ]; then
  grep -E "error:" "$LOG" | head -10
  echo "photos-restore: FAILED (log: $LOG, results: $RESULT)"
  exit 1
fi
echo "photos-restore: every PhotoKit restore test ran and passed"
