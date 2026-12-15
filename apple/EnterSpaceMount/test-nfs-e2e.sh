#!/usr/bin/env bash
#
# test-nfs-e2e.sh — End-to-end smoke test for Enter Space NFS support.
#
# Verifies the full pipeline added in 5.2.0:
#
#   rclone serve nfs ─► [helper.mount-nfs] ─► mount_nfs ─► /Users/.../Mounts/<name>
#                                                    │
#                              read a file, write a file, list, stat
#                                                    │
#   rclone serve stop ◄─ [helper.unmount] ◄── /sbin/umount
#
# Self-contained: spawns its own `rclone serve nfs` against a local
# tmpdir (no cloud auth, no Enter Space remotes needed). Tests the
# helper's NFS code path in isolation from the main app's serve manager.
#
# Pre-flight checks:
#   • rclone in PATH (uses standalone rclone, not the in-app cgo build)
#   • EnterSpaceMount helper running (port file present, ping OK)
#   • Helper version ≥ 5.2.0 and reports "nfs" feature
#   • ipc.secret file exists (Enter Space launched at least once)
#
# Each step prints PASS/FAIL with a short reason. Exits 0 only if every
# step passed. Cleanup runs on every exit path (success, fail, ctrl-C).
#
# Usage:
#   ./test-nfs-e2e.sh                # default port 54327
#   ./test-nfs-e2e.sh --port 54400   # override probe port
#   ./test-nfs-e2e.sh --keep         # don't unmount/stop on success (for inspection)
#

set -u  # don't `set -e` — we want to keep going after failures so the
        # cleanup trap always runs and we can report every check.

# ---------------------------------------------------------------------------
# Config
# ---------------------------------------------------------------------------

PORT=54327
KEEP=false
for arg in "$@"; do
    case "$arg" in
        --port=*) PORT="${arg#--port=}" ;;
        --port)   shift; PORT="${1:-54327}" ;;
        --keep)   KEEP=true ;;
        --help|-h)
            sed -n '2,30p' "$0" | sed 's/^#\s\{0,1\}//'
            exit 0
            ;;
    esac
done

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
TEST_HELPER="$SCRIPT_DIR/test-helper.swift"
MOUNT_NAME="ES-NFS-TEST-$$"
# macOS mktemp requires the trailing X's to be the *last* characters in
# the template — extensions like ".log" before the X's get treated
# literally and the X-substitution fails. So we use a no-extension
# template and let the consumer of the log path treat it as a flat file.
SERVE_DATA_DIR=$(mktemp -d "/tmp/enter-space-nfs-test.XXXXXX")
RCLONE_LOG="$(mktemp "/tmp/enter-space-nfs-rclone.XXXXXX")"
MOUNT_POINT="$HOME/Library/Application Support/Enter Space/Mounts/$MOUNT_NAME"
RCLONE_PID=""

# ANSI colors
if [[ -t 1 ]]; then
    G="\033[32m"; R="\033[31m"; Y="\033[33m"; B="\033[34m"; D="\033[2m"; C="\033[0m"
else
    G=""; R=""; Y=""; B=""; D=""; C=""
fi

PASSED=0
FAILED=0
FAILED_NAMES=()

pass() { printf "${G}✓${C} %s\n" "$1"; PASSED=$((PASSED+1)); }
fail() { printf "${R}✗${C} %s\n  ${D}↳ %s${C}\n" "$1" "$2"; FAILED=$((FAILED+1)); FAILED_NAMES+=("$1"); }
info() { printf "${B}ℹ${C} %s\n" "$1"; }
step() { printf "\n${Y}▸ %s${C}\n" "$1"; }

# ---------------------------------------------------------------------------
# Cleanup — always runs, even on early exit / ctrl-C
# ---------------------------------------------------------------------------

cleanup() {
    if [[ "$KEEP" == "true" && $FAILED -eq 0 ]]; then
        info "--keep set + all tests passed — leaving serve running on port $PORT and mount at $MOUNT_POINT"
        info "to clean up: ./test-helper.swift unmount \"$MOUNT_POINT\" && curl -sX POST http://127.0.0.1:$PORT/serve/stop || true"
        info "rclone log: $RCLONE_LOG"
        return
    fi
    echo ""
    step "Cleanup"
    # Unmount via helper (best effort)
    if mount | grep -q "on $MOUNT_POINT "; then
        info "Unmounting $MOUNT_POINT"
        "$TEST_HELPER" unmount "$MOUNT_POINT" >/dev/null 2>&1 || true
        # Fallback: direct umount in case helper isn't responding
        if mount | grep -q "on $MOUNT_POINT "; then
            /sbin/umount "$MOUNT_POINT" 2>/dev/null || /sbin/umount -f "$MOUNT_POINT" 2>/dev/null || true
        fi
    fi
    # Remove empty mount point dir (idempotent)
    [[ -d "$MOUNT_POINT" ]] && rmdir "$MOUNT_POINT" 2>/dev/null || true
    # Stop the spawned rclone
    if [[ -n "$RCLONE_PID" ]] && kill -0 "$RCLONE_PID" 2>/dev/null; then
        info "Stopping rclone (pid $RCLONE_PID)"
        kill "$RCLONE_PID" 2>/dev/null || true
        sleep 0.5
        kill -9 "$RCLONE_PID" 2>/dev/null || true
    fi
    # Wipe the tmp data dir
    [[ -d "$SERVE_DATA_DIR" ]] && rm -rf "$SERVE_DATA_DIR"
    # Leave the rclone log behind only if something failed
    if [[ $FAILED -eq 0 ]]; then
        rm -f "$RCLONE_LOG"
    else
        info "rclone serve log preserved: $RCLONE_LOG"
    fi
}
trap cleanup EXIT INT TERM

# ---------------------------------------------------------------------------
# Pre-flight
# ---------------------------------------------------------------------------

step "Pre-flight"

# rclone in PATH
if command -v rclone >/dev/null 2>&1; then
    rclone_version=$(rclone version 2>/dev/null | head -1 | awk '{print $2}')
    pass "rclone in PATH ($rclone_version)"
else
    fail "rclone in PATH" "install rclone via 'brew install rclone'"
    exit 1
fi

# Helper test-script present
if [[ -x "$TEST_HELPER" ]]; then
    pass "test-helper.swift present + executable"
else
    fail "test-helper.swift present" "expected at $TEST_HELPER"
    exit 1
fi

# Helper port file
PORT_FILE="$HOME/Library/Group Containers/group.com.blainemiller.ReSpace/helper.port"
if [[ -f "$PORT_FILE" ]]; then
    HELPER_PORT=$(tr -d '[:space:]' < "$PORT_FILE")
    pass "helper.port present (port=$HELPER_PORT)"
else
    fail "helper.port present" "expected at $PORT_FILE — launch Enter Space + EnterSpaceMount.app first"
    exit 1
fi

# ipc secret
SECRET_FILE="$HOME/Library/Group Containers/group.com.blainemiller.ReSpace/ipc.secret"
if [[ -f "$SECRET_FILE" ]]; then
    SECRET_SIZE=$(stat -f%z "$SECRET_FILE" 2>/dev/null || echo 0)
    if [[ "$SECRET_SIZE" == "32" ]]; then
        pass "ipc.secret present (32 bytes)"
    else
        fail "ipc.secret correct size" "got $SECRET_SIZE bytes, expected 32"
        exit 1
    fi
else
    fail "ipc.secret present" "expected at $SECRET_FILE — launch Enter Space first"
    exit 1
fi

# Port not already in use
if lsof -nP -iTCP:"$PORT" -sTCP:LISTEN >/dev/null 2>&1; then
    fail "port $PORT free" "something is already listening; pass --port=<free-port>"
    exit 1
else
    pass "port $PORT free"
fi

# Mount point doesn't already exist (would indicate previous test left state)
if mount | grep -q "on $MOUNT_POINT "; then
    fail "mount point clean" "$MOUNT_POINT is already mounted — unmount it first"
    exit 1
else
    pass "mount point clean"
fi

# ---------------------------------------------------------------------------
# Helper health
# ---------------------------------------------------------------------------

step "Helper health"

PING_RESP=$("$TEST_HELPER" ping 2>&1 || true)
if echo "$PING_RESP" | grep -q '"ok"' && echo "$PING_RESP" | grep -q ': true'; then
    pass "helper ping → ok"
else
    fail "helper ping → ok" "$(echo "$PING_RESP" | tr '\n' ' ')"
    exit 1
fi

HELPER_VERSION=$(echo "$PING_RESP" | sed -n 's/.*"version" : "\([^"]*\)".*/\1/p')
if [[ -z "$HELPER_VERSION" ]]; then
    fail "helper version ≥ 5.2.0" "helper ping returned no \"version\" key — running helper is pre-5.2.0. Rebuild + reinstall: cd $SCRIPT_DIR && ./build-dmg.sh"
    exit 1
fi

# Compare versions numerically (major.minor.patch)
need_major=5; need_minor=2; need_patch=0
read -r have_major have_minor have_patch <<<"$(echo "$HELPER_VERSION" | awk -F. '{print $1, $2, $3}')"
if [[ "$have_major" -gt "$need_major" ]] || \
   [[ "$have_major" -eq "$need_major" && "$have_minor" -gt "$need_minor" ]] || \
   [[ "$have_major" -eq "$need_major" && "$have_minor" -eq "$need_minor" && "$have_patch" -ge "$need_patch" ]]; then
    pass "helper version ≥ 5.2.0 (got $HELPER_VERSION)"
else
    fail "helper version ≥ 5.2.0" "got $HELPER_VERSION — rebuild helper"
    exit 1
fi

if echo "$PING_RESP" | grep -q '"features"' && echo "$PING_RESP" | grep -q '"nfs"'; then
    pass "helper reports \"nfs\" feature"
else
    fail "helper reports \"nfs\" feature" "ping response did not list nfs in features array"
    exit 1
fi

# ---------------------------------------------------------------------------
# Start rclone serve nfs
# ---------------------------------------------------------------------------

step "Start rclone serve nfs on port $PORT"

# Seed the data dir with a marker file we can verify through the mount.
MARKER_NAME="hello-nfs.txt"
MARKER_CONTENT="hello from rclone serve nfs at $(date -u +%FT%TZ)"
echo "$MARKER_CONTENT" > "$SERVE_DATA_DIR/$MARKER_NAME"
mkdir -p "$SERVE_DATA_DIR/subdir"
echo "nested content" > "$SERVE_DATA_DIR/subdir/nested.txt"
info "seeded $SERVE_DATA_DIR with $MARKER_NAME + subdir/nested.txt"

# Spawn rclone serve nfs against the local data dir. `:local` lets us
# use an on-the-fly backend with no config-file entry.
#
# vfs_cache_mode=full is required for write support; nfs_cache_type=disk
# keeps handles stable across rclone restarts (matches what ServeManager
# sends).
rclone serve nfs ":local:$SERVE_DATA_DIR" \
    --addr "127.0.0.1:$PORT" \
    --vfs-cache-mode full \
    --nfs-cache-type disk \
    --vfs-read-chunk-size 4M \
    --vfs-cache-max-size 100M \
    > "$RCLONE_LOG" 2>&1 &
RCLONE_PID=$!
info "rclone pid=$RCLONE_PID, log=$RCLONE_LOG"

# Wait up to 5s for the serve to start listening
for i in {1..10}; do
    if lsof -nP -iTCP:"$PORT" -sTCP:LISTEN >/dev/null 2>&1; then
        break
    fi
    sleep 0.5
done

if lsof -nP -iTCP:"$PORT" -sTCP:LISTEN >/dev/null 2>&1; then
    pass "rclone serve listening on 127.0.0.1:$PORT"
else
    fail "rclone serve listening on 127.0.0.1:$PORT" "did not bind within 5s — check $RCLONE_LOG"
    exit 1
fi

# ---------------------------------------------------------------------------
# Mount via helper
# ---------------------------------------------------------------------------

step "Mount via helper.mount-nfs"

MOUNT_RESP=$("$TEST_HELPER" mount-nfs "$PORT" "$MOUNT_NAME" 2>&1 || true)
if echo "$MOUNT_RESP" | grep -q '"ok"' && echo "$MOUNT_RESP" | grep -q ': true'; then
    pass "helper.mount-nfs → ok"
else
    fail "helper.mount-nfs → ok" "$(echo "$MOUNT_RESP" | tr '\n' ' ')"
    exit 1
fi

# Pretty-printed JSON escapes forward slashes (\/), so we have to unescape
# before comparing to the literal path. Strip backslashes between every
# slash; the rest of the path can't legally contain a literal backslash
# because we sanitize-and-reject path-traversal characters in the helper.
REPORTED_MP_RAW=$(echo "$MOUNT_RESP" | sed -n 's/.*"mountPath" : "\([^"]*\)".*/\1/p')
REPORTED_MP=$(echo "$REPORTED_MP_RAW" | sed 's|\\/|/|g')
if [[ "$REPORTED_MP" == "$MOUNT_POINT" ]]; then
    pass "mount path matches expected ($MOUNT_POINT)"
else
    fail "mount path matches expected" "expected '$MOUNT_POINT', got '$REPORTED_MP'"
fi

# OS mount table reflects the mount
if mount | grep -q "on $MOUNT_POINT "; then
    fstype=$(mount | grep " on $MOUNT_POINT " | sed -n 's/.*(\([^,]*\),.*/\1/p')
    pass "mount visible in mount table (fstype=$fstype)"
    if [[ "$fstype" == "nfs" ]]; then
        pass "fstype is nfs"
    else
        fail "fstype is nfs" "got '$fstype'"
    fi
else
    fail "mount visible in mount table" "no entry for $MOUNT_POINT in mount(8) output"
fi

# isMountPoint check (parent and self on different devices)
if [[ -d "$MOUNT_POINT" ]]; then
    self_dev=$(stat -f%d "$MOUNT_POINT" 2>/dev/null || echo "")
    parent_dev=$(stat -f%d "$(dirname "$MOUNT_POINT")" 2>/dev/null || echo "")
    if [[ -n "$self_dev" && -n "$parent_dev" && "$self_dev" != "$parent_dev" ]]; then
        pass "stat reports separate device id (= real mount)"
    else
        fail "stat reports separate device id" "self_dev=$self_dev parent_dev=$parent_dev"
    fi
fi

# ---------------------------------------------------------------------------
# Read through the mount
# ---------------------------------------------------------------------------

step "Read through the mount"

# Directory listing
if ls "$MOUNT_POINT" 2>/dev/null | grep -q "$MARKER_NAME"; then
    pass "ls $MOUNT_POINT shows $MARKER_NAME"
else
    fail "ls $MOUNT_POINT shows $MARKER_NAME" "got: $(ls "$MOUNT_POINT" 2>&1 | tr '\n' ' ')"
fi

# Subdirectory listing
if ls "$MOUNT_POINT/subdir" 2>/dev/null | grep -q "nested.txt"; then
    pass "subdir listing works"
else
    fail "subdir listing works" "got: $(ls "$MOUNT_POINT/subdir" 2>&1 | tr '\n' ' ')"
fi

# Read marker file contents
if read_content=$(cat "$MOUNT_POINT/$MARKER_NAME" 2>/dev/null); then
    if [[ "$read_content" == "$MARKER_CONTENT" ]]; then
        pass "read marker file → contents match"
    else
        fail "read marker file → contents match" "expected '$MARKER_CONTENT', got '$read_content'"
    fi
else
    fail "read marker file" "cat failed"
fi

# Stat returns sane size
expected_size=${#MARKER_CONTENT}
expected_size=$((expected_size + 1))  # +1 for trailing newline from `echo`
actual_size=$(stat -f%z "$MOUNT_POINT/$MARKER_NAME" 2>/dev/null || echo 0)
if [[ "$actual_size" == "$expected_size" ]]; then
    pass "stat size correct ($actual_size bytes)"
else
    fail "stat size correct" "expected $expected_size, got $actual_size"
fi

# ---------------------------------------------------------------------------
# Write through the mount
# ---------------------------------------------------------------------------

step "Write through the mount"

WRITE_NAME="write-test-$$.txt"
WRITE_CONTENT="written via NFS at $(date -u +%FT%TZ)"

if echo "$WRITE_CONTENT" > "$MOUNT_POINT/$WRITE_NAME" 2>/dev/null; then
    pass "echo > $MOUNT_POINT/$WRITE_NAME succeeded"
else
    fail "echo > $MOUNT_POINT/$WRITE_NAME succeeded" "write failed"
fi

# vfs_write_back is 5s, so allow time for the writeback to flush to backend
sleep 6

if [[ -f "$SERVE_DATA_DIR/$WRITE_NAME" ]]; then
    backend_content=$(cat "$SERVE_DATA_DIR/$WRITE_NAME")
    if [[ "$backend_content" == "$WRITE_CONTENT" ]]; then
        pass "write propagated to backend ($SERVE_DATA_DIR/$WRITE_NAME matches)"
    else
        fail "write propagated to backend" "backend has '$backend_content', expected '$WRITE_CONTENT'"
    fi
else
    fail "write propagated to backend" "no file at $SERVE_DATA_DIR/$WRITE_NAME after 6s writeback wait"
fi

# ---------------------------------------------------------------------------
# Idempotent re-mount
# ---------------------------------------------------------------------------

step "Idempotent re-mount"

# Calling mount-nfs again should be a no-op (return same path, mount table unchanged)
mount_count_before=$(mount | grep -c "on $MOUNT_POINT ")
REMOUNT_RESP=$("$TEST_HELPER" mount-nfs "$PORT" "$MOUNT_NAME" 2>&1 || true)
mount_count_after=$(mount | grep -c "on $MOUNT_POINT ")

if echo "$REMOUNT_RESP" | grep -q ': true'; then
    pass "second mount-nfs call succeeded"
else
    fail "second mount-nfs call succeeded" "$(echo "$REMOUNT_RESP" | tr '\n' ' ')"
fi

if [[ "$mount_count_before" == "$mount_count_after" && "$mount_count_after" == "1" ]]; then
    pass "no duplicate mount created (still 1 entry in mount table)"
else
    fail "no duplicate mount created" "mount-table entries: before=$mount_count_before, after=$mount_count_after"
fi

# ---------------------------------------------------------------------------
# Custom hostname round-trip (verifies the host param plumbs through to
# `mount_nfs -o ... <host>:/` so df/Finder shows the friendly name)
# ---------------------------------------------------------------------------

step "Custom hostname round-trip"

# Unmount the default-host mount first so we can re-mount under a custom
# hostname at the same mount point.
"$TEST_HELPER" unmount "$MOUNT_POINT" >/dev/null 2>&1 || true
sleep 1

# Install an /etc/hosts entry so the custom hostname resolves to
# loopback. Requires sudo — the user gets one password prompt.
CUSTOM_HOST="es-nfs-test-$$"
HOSTS_LINE="127.0.0.1 $CUSTOM_HOST # enterspace:test-nfs-e2e"
if ! grep -qF "# enterspace:test-nfs-e2e" /etc/hosts 2>/dev/null; then
    info "Installing /etc/hosts entry: $CUSTOM_HOST → 127.0.0.1 (one-time sudo prompt)"
    echo "$HOSTS_LINE" | sudo tee -a /etc/hosts >/dev/null
fi
if grep -qF "$CUSTOM_HOST" /etc/hosts 2>/dev/null; then
    pass "/etc/hosts entry installed for $CUSTOM_HOST"
else
    fail "/etc/hosts entry installed" "could not write $HOSTS_LINE to /etc/hosts (sudo failure?)"
fi

# Re-mount with the custom host
HOST_MOUNT_RESP=$("$TEST_HELPER" mount-nfs "$PORT" "$MOUNT_NAME" "$CUSTOM_HOST" 2>&1 || true)
if echo "$HOST_MOUNT_RESP" | grep -q ': true'; then
    pass "mount-nfs with host=$CUSTOM_HOST → ok"
else
    fail "mount-nfs with host=$CUSTOM_HOST → ok" "$(echo "$HOST_MOUNT_RESP" | tr '\n' ' ')"
fi

# Verify the mount-from string actually carries the hostname, not 127.0.0.1
MOUNT_FROM=$(mount | grep " on $MOUNT_POINT " | awk -F' on ' '{print $1}' | head -1)
if [[ "$MOUNT_FROM" == "$CUSTOM_HOST:/" ]]; then
    pass "mount-from string shows hostname (\"$MOUNT_FROM\") instead of 127.0.0.1:/"
else
    fail "mount-from string shows hostname" "expected \"$CUSTOM_HOST:/\", got \"$MOUNT_FROM\""
fi

# Cleanup: unmount this one too so the final unmount step has a clean
# slate to operate on.
"$TEST_HELPER" unmount "$MOUNT_POINT" >/dev/null 2>&1 || true
sleep 1

# Restore the no-host mount so the rest of the script's flow continues
# to work uniformly.
NO_HOST_RESP=$("$TEST_HELPER" mount-nfs "$PORT" "$MOUNT_NAME" 2>&1 || true)
if ! echo "$NO_HOST_RESP" | grep -q ': true'; then
    fail "re-mount with default host succeeded" "$(echo "$NO_HOST_RESP" | tr '\n' ' ')"
fi

# Remove the /etc/hosts entry we installed (best-effort — the next test
# run inserts it again if needed).
if grep -qF "# enterspace:test-nfs-e2e" /etc/hosts 2>/dev/null; then
    sudo sed -i '' '/# enterspace:test-nfs-e2e/d' /etc/hosts 2>/dev/null || true
fi

# ---------------------------------------------------------------------------
# Unmount via helper
# ---------------------------------------------------------------------------

if [[ "$KEEP" == "true" ]]; then
    step "Skipping unmount (--keep)"
else
    step "Unmount via helper.unmount"

    UNMOUNT_RESP=$("$TEST_HELPER" unmount "$MOUNT_POINT" 2>&1 || true)
    if echo "$UNMOUNT_RESP" | grep -q ': true'; then
        pass "helper.unmount → ok"
    else
        fail "helper.unmount → ok" "$(echo "$UNMOUNT_RESP" | tr '\n' ' ')"
    fi

    sleep 1
    if mount | grep -q "on $MOUNT_POINT "; then
        fail "mount removed from mount table" "still mounted after helper.unmount"
    else
        pass "mount removed from mount table"
    fi

    # Reject-bogus-path test: helper should refuse to unmount things outside
    # /Volumes/ and the NFS mounts root.
    BOGUS_RESP=$("$TEST_HELPER" unmount "/tmp" 2>&1 || true)
    if echo "$BOGUS_RESP" | grep -q '"ok" : false'; then
        pass "helper rejects unmount of /tmp (path safety check)"
    else
        fail "helper rejects unmount of /tmp" "$(echo "$BOGUS_RESP" | tr '\n' ' ')"
    fi
fi

# ---------------------------------------------------------------------------
# Summary
# ---------------------------------------------------------------------------

echo ""
echo "============================================================"
total=$((PASSED + FAILED))
if [[ $FAILED -eq 0 ]]; then
    printf "${G}ALL %d CHECKS PASSED${C}\n" "$total"
    exit 0
else
    printf "${R}%d / %d CHECKS FAILED${C}\n" "$FAILED" "$total"
    echo "Failed:"
    for name in "${FAILED_NAMES[@]}"; do
        echo "  • $name"
    done
    exit 1
fi
