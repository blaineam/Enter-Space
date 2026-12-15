#!/bin/bash
#
# client-cert-e2e-qa.sh — Soren suite `client-cert-e2e`.
#
# Runs EnterSpaceTests/ClientCertificateE2ETests: the APP's client-certificate
# code path (ClientCertificateManager import -> ClientCertificateApply -> a real
# `rclone rcd` built from the fork -> TLS handshake) against a real mutual-TLS
# server, `rclone serve webdav --client-ca` started by Scripts/mtls-stub.sh.
# Nothing here can reach a real remote, the owner's keychain or rclone.conf:
#
#   * the stub (own throwaway CA / server / client / PKCS#12 / encrypted-key /
#     untrusted identities) and the QA daemon live under one temp root, deleted
#     on exit; the daemon's rclone.conf is a temp file;
#   * the QA `rclone rcd` (--rc-no-auth, loopback, random port) runs with its
#     WORKING DIRECTORY set to the certificate root, which the test also sets as
#     RcloneWorkingConfig.testDirectory, so the relative `client-certs/<uuid>.crt`
#     paths the app writes resolve exactly as they do in production;
#   * the sandboxed test host gets no environment: the stub's identities and an
#     info.json (rc address, stub URL, directories) are copied into the host's
#     own container temp dir, which is also the certificate root;
#   * the test host is the ISOLATED .syncqa identity (bundle id
#     com.blainemiller.ReSpace.syncqa, ES_FSKIT_TEST App Group, ad-hoc signed, no
#     keychain groups), as in sync-engine-qa.sh. The production container, App
#     Group, keychain and rclone.conf are never opened. The test class skips
#     itself under any other identity or without the info file, so this script
#     FAILS when it sees a skip or too few tests.
#
# RCLONE_CONFIG / RCLONE_CONFIG_PASS from the caller's shell are unset: no
# process started here may read or write the owner's real rclone config.
#
# Env: RCLONE_FORK_DIR (default <repo>/../rclone-fork), DEVELOPER_DIR,
#      CERT_E2E_DERIVED (default /tmp/soren-dd-enter-space-client-cert-e2e),
#      CERT_E2E_KEEP_RESULT (optional path to keep the .xcresult at).
set -uo pipefail
unset RCLONE_CONFIG RCLONE_CONFIG_PASS

REPO="$(cd "$(dirname "$0")/.." && pwd)"
FORK="${RCLONE_FORK_DIR:-$REPO/../rclone-fork}"
EXPECTED_TESTS=8
BID=com.blainemiller.ReSpace.syncqa
DERIVED="${CERT_E2E_DERIVED:-/tmp/soren-dd-enter-space-client-cert-e2e}"
export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"

say() { printf '[client-cert-e2e-qa] %s\n' "$*"; }
die() { say "FAIL: $*"; exit 1; }

command -v openssl >/dev/null || die "openssl not installed (needed by mtls-stub.sh)"
[ -f "$REPO/Scripts/mtls-stub.sh" ] || die "Scripts/mtls-stub.sh is missing"

ROOT="$(mktemp -d "${TMPDIR:-/tmp}/es-cert-e2e.XXXXXX")"
# Inside the isolated host's container: the sandboxed host reads the identities
# and info.json from here, and writes the certificate files the daemon reads.
HOST_TMP="$HOME/Library/Containers/$BID/Data/tmp"
SHARED="$HOST_TMP/es-client-cert-e2e"
PIDS=()
STUB_STARTED=""
LSREGISTER=/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister
cleanup() {
    BUILT_APP="$DERIVED/Build/Products/Debug/Enter Space.app"
    if [ -d "$BUILT_APP" ]; then
        for appex in "$BUILT_APP"/Contents/PlugIns/*.appex "$BUILT_APP"/Contents/Extensions/*.appex; do
            [ -d "$appex" ] && pluginkit -r "$appex" 2>/dev/null
        done
        "$LSREGISTER" -u "$BUILT_APP" 2>/dev/null
    fi
    [ -n "$STUB_STARTED" ] && bash "$REPO/Scripts/mtls-stub.sh" stop >/dev/null 2>&1
    for p in "${PIDS[@]:-}"; do [ -n "$p" ] && kill "$p" 2>/dev/null; done
    sleep 0.3
    for p in "${PIDS[@]:-}"; do [ -n "$p" ] && kill -9 "$p" 2>/dev/null; done
    rm -rf "$ROOT" "$SHARED"
}
trap cleanup EXIT
mkdir -p "$ROOT/bin" "$ROOT/cache" "$ROOT/stub"

# --- the engine: rclone built from the fork (cached per fork commit) ----------
RCLONE_BIN="$(command -v rclone || true)"
if [ -f "$FORK/go.mod" ] && command -v go >/dev/null; then
    sha="$(git -C "$FORK" rev-parse --short HEAD 2>/dev/null || echo unknown)"
    dirty="$(git -C "$FORK" status --porcelain -- '*.go' 2>/dev/null | head -1)"
    CACHE_BIN="$HOME/Library/Caches/EnterSpaceQA/rclone-fork-$sha"
    if [ -n "$dirty" ] || [ ! -x "$CACHE_BIN" ]; then
        mkdir -p "$(dirname "$CACHE_BIN")"
        say "building rclone from the fork ($sha${dirty:+, dirty})"
        (cd "$FORK" && go build -o "$ROOT/bin/rclone" .) || die "fork build failed"
        [ -z "$dirty" ] && cp "$ROOT/bin/rclone" "$CACHE_BIN"
        RCLONE_BIN="$ROOT/bin/rclone"
    else
        RCLONE_BIN="$CACHE_BIN"
    fi
else
    say "note: fork not found at $FORK — using $(command -v rclone || echo 'no rclone') for the engine"
fi
[ -x "$RCLONE_BIN" ] || die "no rclone available (brew install rclone, or provide the fork)"

free_port() { python3 -c 'import socket;s=socket.socket();s.bind(("127.0.0.1",0));print(s.getsockname()[1]);s.close()'; }

# --- the mutual-TLS stub -------------------------------------------------------
STUB_PORT=$(free_port)
export MTLS_STUB_DIR="$ROOT/stub" RCLONE="$RCLONE_BIN"
STUB_STARTED=1
bash "$REPO/Scripts/mtls-stub.sh" start --port "$STUB_PORT" >"$ROOT/stub-start.log" 2>&1 \
    || die "mtls-stub start failed: $(cat "$ROOT/stub-start.log")"
bash "$REPO/Scripts/mtls-stub.sh" verify >"$ROOT/stub-verify.log" 2>&1 \
    || die "mtls-stub self-check failed: $(cat "$ROOT/stub-verify.log")"

# --- shared dir in the host container: identities, certificate root, info ------
rm -rf "$SHARED"
mkdir -p "$SHARED/stub" "$SHARED/certs"
for f in ca.crt client.crt client.key client-encrypted.key client.p12 untrusted.crt untrusted.key; do
    cp "$ROOT/stub/$f" "$SHARED/stub/$f" || die "stub file $f missing"
done
chmod 600 "$SHARED"/stub/*.key "$SHARED/stub/client.p12"

# --- the QA daemon: cwd = the certificate root ---------------------------------
RC_PORT=$(free_port)
CONF="$ROOT/rclone.conf"; : > "$CONF"
# --ca-cert: the daemon trusts the stub's CA for the SERVER certificate, so a
# remote with no client certificate fails for the right reason ("certificate
# required"), not an unknown-authority error. The CLIENT identity is the app's
# per-remote override.* options.
( cd "$SHARED/certs" && exec env -u RCLONE_CONFIG -u RCLONE_CONFIG_PASS \
    "$RCLONE_BIN" rcd -v --rc-addr "127.0.0.1:$RC_PORT" --rc-no-auth --config "$CONF" \
    --ca-cert "$ROOT/stub/ca.crt" --cache-dir "$ROOT/cache/rcd" >"$ROOT/rcd.log" 2>&1 ) &
PIDS+=($!)
up=0
for _ in $(seq 1 60); do
    curl -sf -m 2 -X POST "http://127.0.0.1:$RC_PORT/core/version" >/dev/null && { up=1; break; }
    sleep 0.25
done
[ "$up" = 1 ] || { tail -5 "$ROOT/rcd.log"; die "QA daemon did not come up"; }

cat > "$SHARED/info.json" <<JSON
{"rc":"http://127.0.0.1:$RC_PORT/","stubURL":"https://localhost:$STUB_PORT","stubDir":"$SHARED/stub","certRoot":"$SHARED/certs"}
JSON
say "engine $("$RCLONE_BIN" version | head -1) on 127.0.0.1:$RC_PORT; mTLS stub https://localhost:$STUB_PORT; cwd $SHARED/certs"

# --- the test host: isolated .syncqa identity (no project surgery) ------------
RESULT="$ROOT/client-cert-e2e.xcresult"
LOG="$ROOT/xcodebuild.log"
cd "$REPO"
xcodebuild test -project EnterSpace.xcodeproj -scheme EnterSpace \
    -destination 'platform=macOS,arch=arm64' -derivedDataPath "$DERIVED" \
    -resultBundlePath "$RESULT" -enableCodeCoverage NO -collect-test-diagnostics never \
    -only-testing:EnterSpaceTests/ClientCertificateE2ETests -parallel-testing-enabled NO \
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

KEEP="$HOME/Library/Logs/EnterSpace-qa"; mkdir -p "$KEEP"; cp "$LOG" "$KEEP/client-cert-e2e-last.log" 2>/dev/null; cp "$ROOT/rcd.log" "$KEEP/client-cert-e2e-rcd-last.log" 2>/dev/null
if [ -n "${CERT_E2E_KEEP_RESULT:-}" ] && [ -d "$RESULT" ]; then
    rm -rf "$CERT_E2E_KEEP_RESULT"; cp -R "$RESULT" "$CERT_E2E_KEEP_RESULT" && say "kept result bundle: $CERT_E2E_KEEP_RESULT"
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
    die "$skipped test(s) SKIPPED — the isolated identity, the stub info or the QA daemon was not seen; a skip is not a pass here"
fi
[ "${ran:-0}" -ge "$EXPECTED_TESTS" ] || die "ran ${ran:-0} test(s), expected $EXPECTED_TESTS"
say "PASS — $ran tests"
