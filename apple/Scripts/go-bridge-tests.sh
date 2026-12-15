#!/bin/bash
#
# go-bridge-tests.sh — run the Go unit tests of the rclone bridge
# (EnterSpaceShared/rclone: deletefile/renamefile/writestream tests).
#
# The bridge module's go.mod pins `replace github.com/rclone/rclone =>
# ../../../rclone-fork`, i.e. the sibling fork checkout, and its requirement
# list lags the fork (the real build compiles rclone.go INSIDE the fork via
# build-rclone.sh, so the bridge go.mod is never tidied). Running `go test`
# in place therefore fails with "updates to go.mod needed".
#
# This script never edits the checked-in go.mod: it copies the bridge sources
# into a temp module, points the replace at the fork, tidies there with the
# local module cache only (GOPROXY=off — no network), and runs the tests.
#
# Fork location: $RCLONE_FORK_DIR, else <repo>/../rclone-fork.
# Exit 0 + "SKIP" when the fork isn't present (a machine without the fork
# can't build the bridge at all; that's not a test failure).

set -euo pipefail

REPO="$(cd "$(dirname "$0")/.." && pwd)"
BRIDGE="$REPO/EnterSpaceShared/rclone"
FORK="${RCLONE_FORK_DIR:-$REPO/../rclone-fork}"

if [ ! -f "$FORK/go.mod" ]; then
    echo "SKIP: rclone-fork not found at $FORK (set RCLONE_FORK_DIR)"
    exit 0
fi
FORK="$(cd "$FORK" && pwd -P)"

if ! command -v go >/dev/null 2>&1; then
    echo "SKIP: go toolchain not installed"
    exit 0
fi

WORK="$(mktemp -d "${TMPDIR:-/tmp}/es-go-bridge.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT

cp "$BRIDGE"/*.go "$BRIDGE"/go.mod "$BRIDGE"/go.sum "$WORK"/
cp -R "$BRIDGE"/scryptcache "$WORK"/
cd "$WORK"
# Point the fork replace at an absolute path (the temp dir has no siblings).
# `go mod edit` quotes paths with spaces ("Enter Space") correctly.
go mod edit -replace "github.com/rclone/rclone=$FORK"
# The MIT sddl stand-in lives in the fork; its replace is relative too.
if [ -d "$FORK/third_party/sddl-shim" ]; then
    go mod edit -replace "github.com/cloudsoda/sddl=$FORK/third_party/sddl-shim"
fi
if ! GOFLAGS=-mod=mod GOPROXY=off go mod tidy >tidy.log 2>&1; then
    # A module the fork needs isn't in the local cache yet. Fetch it.
    echo "note: module cache incomplete, tidying with the default GOPROXY"
    GOFLAGS=-mod=mod go mod tidy
fi
set +e
# Coverage counts rclone.go only — Enter Space's own exported C API. The fork
# packages it links are measured by the fork's bin/es-fork-coverage.sh (fork
# changes only); upstream rclone is upstream's to test.
RCLONE_CONFIG=/notfound go test -count=1 -v -covermode=atomic -coverprofile=cover.out . >test.log 2>&1
status=$?
set -e
grep -E '^(--- (PASS|FAIL|SKIP)|PASS|FAIL|ok|panic)|_test.go:[0-9]+:' test.log || true
if [ -s cover.out ] && [ -f "$FORK/bin/es-forkcov.go" ]; then
    printf '# Enter Space bridge: the whole exported API file\nrclone.go *\n' > include.txt
    ( cd "$FORK" && ES_FORKCOV_FLOOR="${GO_BRIDGE_FLOOR:-}" go run bin/es-forkcov.go report \
        -profile "$WORK/cover.out" -include "$WORK/include.txt" -module rcloneServer \
        -target "go-bridge (rclone.go)" -json ) || cov_status=$?
fi
[ "$status" -ne 0 ] && exit "$status"
exit "${cov_status:-0}"
