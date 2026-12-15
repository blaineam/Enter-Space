#!/bin/bash
#
# sync-engine-qa.sh — Soren suite `sync-engine`.
#
# Runs EnterSpaceTests/SyncEngineIntegrationTests: the REAL ScheduledSyncManager
# sync path (initial, incremental, deletions, bisync conflicts, the bisync
# mass-deletion rail, interruption + resume) against two disposable
# `rclone serve webdav` backends. Nothing here can reach a real remote:
#
#   * every byte lives under one temp root, deleted on exit;
#   * the rclone.conf the QA daemon reads is a temp file naming only the two
#     loopback backends (+ alias remotes onto their directories, used as ground
#     truth by the assertions);
#   * the QA `rclone rcd` (built from the Enter Space fork, so the app is tested
#     against its own engine) listens on 127.0.0.1:47811 with its cache and
#     bisync workdir inside the temp root;
#   * the test host is an ISOLATED identity — bundle id
#     com.blainemiller.ReSpace.syncqa, ES_FSKIT_TEST App Group, ad-hoc signed
#     with no keychain groups — in the style of the ui-macos suite. The
#     production com.blainemiller.ReSpace container, App Group, keychain and
#     rclone.conf are never opened. The test class skips itself under any other
#     identity, so this script FAILS when it sees a skip or zero tests.
#
# Prints a `soren-coverage:` line for ScheduledSyncManager.swift (the sync
# engine) from the run's .xcresult.
#
# Env: RCLONE_FORK_DIR (default <repo>/../rclone-fork), DEVELOPER_DIR,
#      SYNC_QA_DERIVED (default /tmp/soren-dd-enter-space-sync-engine),
#      SYNC_QA_KEEP_RESULT (optional path to keep the .xcresult at).
set -uo pipefail

REPO="$(cd "$(dirname "$0")/.." && pwd)"
FORK="${RCLONE_FORK_DIR:-$REPO/../rclone-fork}"
PORT=47811
EXPECTED_TESTS=35
DERIVED="${SYNC_QA_DERIVED:-/tmp/soren-dd-enter-space-sync-engine}"
export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"

say() { printf '[sync-engine-qa] %s\n' "$*"; }
die() { say "FAIL: $*"; exit 1; }

command -v rclone >/dev/null || die "rclone not installed (brew install rclone) — needed for rclone serve webdav"
if lsof -nP -iTCP:$PORT -sTCP:LISTEN >/dev/null 2>&1; then
    die "127.0.0.1:$PORT is already in use — another sync-engine run? (lsof -iTCP:$PORT)"
fi

ROOT="$(mktemp -d "${TMPDIR:-/tmp}/es-sync-qa.XXXXXX")"
PIDS=()
LSREGISTER=/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister
cleanup() {
    # xcodebuild registers the built test host and its extensions with
    # LaunchServices/PlugInKit; don't leave .syncqa extensions registered.
    BUILT_APP="$DERIVED/Build/Products/Debug/Enter Space.app"
    if [ -d "$BUILT_APP" ]; then
        for appex in "$BUILT_APP"/Contents/PlugIns/*.appex "$BUILT_APP"/Contents/Extensions/*.appex; do
            [ -d "$appex" ] && pluginkit -r "$appex" 2>/dev/null
        done
        "$LSREGISTER" -u "$BUILT_APP" 2>/dev/null
    fi
    for p in "${PIDS[@]:-}"; do [ -n "$p" ] && kill "$p" 2>/dev/null; done
    sleep 0.3
    for p in "${PIDS[@]:-}"; do [ -n "$p" ] && kill -9 "$p" 2>/dev/null; done
    rm -rf "$ROOT"
}
trap cleanup EXIT
mkdir -p "$ROOT/src" "$ROOT/dst" "$ROOT/cache" "$ROOT/bin"

# --- the engine: rclone built from the fork (cached per fork commit) ----------
RCLONE_RCD="$(command -v rclone)"
if [ -f "$FORK/go.mod" ] && command -v go >/dev/null; then
    sha="$(git -C "$FORK" rev-parse --short HEAD 2>/dev/null || echo unknown)"
    dirty="$(git -C "$FORK" status --porcelain -- '*.go' 2>/dev/null | head -1)"
    CACHE_BIN="$HOME/Library/Caches/EnterSpaceQA/rclone-fork-$sha"
    if [ -n "$dirty" ] || [ ! -x "$CACHE_BIN" ]; then
        mkdir -p "$(dirname "$CACHE_BIN")"
        say "building rclone from the fork ($sha${dirty:+, dirty})"
        (cd "$FORK" && go build -o "$ROOT/bin/rclone" .) || die "fork build failed"
        [ -z "$dirty" ] && cp "$ROOT/bin/rclone" "$CACHE_BIN"
        RCLONE_RCD="$ROOT/bin/rclone"
    else
        RCLONE_RCD="$CACHE_BIN"
    fi
else
    say "note: fork not found at $FORK — using $(rclone version | head -1) for the daemon"
fi

free_port() { python3 -c 'import socket;s=socket.socket();s.bind(("127.0.0.1",0));print(s.getsockname()[1]);s.close()'; }
P1=$(free_port); P2=$(free_port)
EMPTY_CONF="$ROOT/empty.conf"; : > "$EMPTY_CONF"
CONF="$ROOT/rclone.conf"
cat > "$CONF" <<EOF
[qa_src]
type = webdav
url = http://127.0.0.1:$P1/
vendor = rclone

[qa_dst]
type = webdav
url = http://127.0.0.1:$P2/
vendor = rclone

[qa_crypt]
type = crypt
remote = qa_dst_disk:crypt
password = $("$RCLONE_RCD" obscure qa-hunter2)
filename_encryption = standard

[qa_src_disk]
type = alias
remote = $ROOT/src

[qa_dst_disk]
type = alias
remote = $ROOT/dst
EOF

export RCLONE_CONFIG="$CONF" XDG_CACHE_HOME="$ROOT/cache"
# --dir-cache-time 0: the backends must behave like a service, not cache a
# listing taken before the test wrote its fixture straight onto the disk.
rclone serve webdav "$ROOT/src" --addr "127.0.0.1:$P1" --config "$EMPTY_CONF" --cache-dir "$ROOT/cache/a" --dir-cache-time 0s --poll-interval 0 >"$ROOT/serve-a.log" 2>&1 &
PIDS+=($!)
rclone serve webdav "$ROOT/dst" --addr "127.0.0.1:$P2" --config "$EMPTY_CONF" --cache-dir "$ROOT/cache/b" --dir-cache-time 0s --poll-interval 0 >"$ROOT/serve-b.log" 2>&1 &
PIDS+=($!)
"$RCLONE_RCD" rcd -v --rc-addr "127.0.0.1:$PORT" --rc-no-auth --rc-serve --config "$CONF" \
    --cache-dir "$ROOT/cache/rcd" >"$ROOT/rcd.log" 2>&1 &
PIDS+=($!)

up=0
for _ in $(seq 1 60); do
    if curl -sf -m 2 -X POST "http://127.0.0.1:$PORT/core/version" >/dev/null \
       && curl -sf -m 2 -o /dev/null -X PROPFIND -H 'Depth: 0' "http://127.0.0.1:$P1/" \
       && curl -sf -m 2 -o /dev/null -X PROPFIND -H 'Depth: 0' "http://127.0.0.1:$P2/"; then up=1; break; fi
    sleep 0.25
done
[ "$up" = 1 ] || { tail -5 "$ROOT"/*.log; die "QA daemon/backends did not come up"; }
say "engine $("$RCLONE_RCD" version | head -1) on 127.0.0.1:$PORT; backends :$P1 :$P2"

# --- the test host: isolated .syncqa identity (no project surgery) ------------
RESULT="$ROOT/sync-engine.xcresult"
LOG="$ROOT/xcodebuild.log"
cd "$REPO"
xcodebuild test -project EnterSpace.xcodeproj -scheme EnterSpace \
    -destination 'platform=macOS,arch=arm64' -derivedDataPath "$DERIVED" \
    -resultBundlePath "$RESULT" -enableCodeCoverage YES -collect-test-diagnostics never \
    -only-testing:EnterSpaceTests/SyncEngineIntegrationTests -parallel-testing-enabled NO \
    CODE_SIGNING_ALLOWED=YES CODE_SIGN_STYLE=Manual CODE_SIGN_IDENTITY=- \
    CODE_SIGN_ENTITLEMENTS= PROVISIONING_PROFILE_SPECIFIER= \
    ENABLE_APP_SANDBOX=YES ENABLE_OUTGOING_NETWORK_CONNECTIONS=YES \
    'SWIFT_ACTIVE_COMPILATION_CONDITIONS=$(inherited) ES_FSKIT_TEST' \
    'GCC_PREPROCESSOR_DEFINITIONS=$(inherited) ES_FSKIT_TEST=1' \
    'PRODUCT_BUNDLE_IDENTIFIER=$(ES_TEST_BID_$(TARGET_NAME))' \
    ES_TEST_BID_EnterSpace=com.blainemiller.ReSpace.syncqa \
    ES_TEST_BID_EnterSpaceFSKit=com.blainemiller.ReSpace.syncqa.FSKit \
    ES_TEST_BID_EnterSpaceFiles=com.blainemiller.ReSpace.syncqa.ReSpaceFiles \
    ES_TEST_BID_EnterSpaceFilesUI=com.blainemiller.ReSpace.syncqa.EnterSpaceFilesUI \
    ES_TEST_BID_EnterSpaceShareMac=com.blainemiller.ReSpace.syncqa.sharemac \
    ES_TEST_BID_EnterSpaceShare=com.blainemiller.ReSpace.syncqa.share \
    ES_TEST_BID_EnterSpaceWidgets=com.blainemiller.ReSpace.syncqa.Widgets \
    ES_TEST_BID_EnterSpaceUITests=com.blainemiller.EnterSpaceUITests.syncqa \
    ES_TEST_BID_EnterSpaceTests=com.blainemiller.EnterSpaceTests.syncqa \
    >"$LOG" 2>&1
status=$?

grep -E "Test Case .*(passed|failed|skipped)|error:|\*\* TEST (SUCCEEDED|FAILED) \*\*|Executed [0-9]+ tests" "$LOG" | grep -v "^\s*$" | tail -40

KEEP="$HOME/Library/Logs/EnterSpace-qa"; mkdir -p "$KEEP"; cp "$LOG" "$KEEP/sync-engine-last.log" 2>/dev/null; cp "$ROOT/rcd.log" "$KEEP/sync-engine-rcd-last.log" 2>/dev/null
# SYNC_QA_KEEP_RESULT=<path>: keep the .xcresult (the temp root is deleted on
# exit) for per-file coverage — e.g. merging with a macos-unit run.
if [ -n "${SYNC_QA_KEEP_RESULT:-}" ] && [ -d "$RESULT" ]; then
    rm -rf "$SYNC_QA_KEEP_RESULT"; cp -R "$RESULT" "$SYNC_QA_KEEP_RESULT" && say "kept result bundle: $SYNC_QA_KEEP_RESULT"
fi
if ! grep -q '\*\* TEST SUCCEEDED \*\*' "$LOG" || [ $status -ne 0 ]; then
    grep -E "error:" "$LOG" | sort -u | head -30
    tail -30 "$LOG"
    echo "--- rcd.log (tail)"; tail -20 "$ROOT/rcd.log"
    die "xcodebuild test failed (exit $status)"
fi
executed=$(grep -Eo 'Executed [0-9]+ tests?, with [0-9]+ tests? skipped' "$LOG" | tail -1)
ran=$(grep -Eo 'Executed [0-9]+ test' "$LOG" | tail -1 | grep -Eo '[0-9]+')
skipped=$(echo "$executed" | grep -Eo 'with [0-9]+' | grep -Eo '[0-9]+')
if [ -n "${skipped:-}" ] && [ "$skipped" != 0 ]; then
    die "$skipped test(s) SKIPPED — the isolated identity or the QA daemon was not seen; a skip is not a pass here"
fi
[ "${ran:-0}" -ge "$EXPECTED_TESTS" ] || die "ran ${ran:-0} test(s), expected $EXPECTED_TESTS"

# --- coverage of the sync engine itself ---------------------------------------
xcrun xccov view --report --json "$RESULT" 2>/dev/null | python3 -c '
import json, sys
try: j = json.load(sys.stdin)
except Exception: sys.exit(0)
want = ("ScheduledSyncManager.swift", "ScheduledSync.swift")
c = e = 0
for t in j.get("targets", []):
    if not t.get("name", "").startswith("EnterSpace.app"): continue
    for f in t.get("files", []):
        if f.get("name") in want:
            c += f.get("coveredLines", 0); e += f.get("executableLines", 0)
if e:
    print("sync engine (ScheduledSyncManager + ScheduledSync): %.1f%% (%d/%d lines)" % (100.0 * c / e, c, e))
    print("soren-coverage: " + json.dumps({"covered": c, "executable": e, "targets": [{"name": "sync engine", "covered": c, "executable": e}]}))
'
say "PASS — $ran tests"
