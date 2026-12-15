#!/usr/bin/env bash
# End-to-end smoke test: Swift calling the Rust core through the generated bindings.
#
# Builds a tiny Swift executable against the macOS staticlib and runs it. Proves
# functions, records, typed errors, and non-ASCII string marshalling all survive
# the FFI boundary — without needing the Xcode project wired up.
#
# Also prints the REAL linked size, which is the number that matters. The
# staticlib is enormous (tens of MB) because Rust statically links all of std;
# the linker dead-strips unused members at final link, so the actual contribution
# is a tiny fraction of it. Never quote the .a or .xcframework size as app size.

source "$(dirname "${BASH_SOURCE[0]}")/env.sh"
cd "$CORE_DIR"

PROFILE="${1:-release}"
case "$PROFILE" in
  debug)   CARGO_FLAGS=() ;;
  release) CARGO_FLAGS=(--release) ;;
  *) echo "usage: $0 [debug|release]" >&2; exit 2 ;;
esac

HOST_TARGET="$(rustc -vV | awk '/^host:/{print $2}')"
GEN="$CORE_DIR/generated/swift"
LIBDIR="$CARGO_TARGET_DIR/$HOST_TARGET/$PROFILE"
WORK="$(mktemp -d)"
# The compile log lives OUTSIDE $WORK so it survives the cleanup trap — a log
# deleted on failure is a log that cannot be read.
SWIFTC_LOG="${TMPDIR:-/tmp}/es-smoke-swiftc.log"
trap 'rm -rf "$WORK"' EXIT

if [ ! -d "$GEN" ]; then
  echo "error: no Swift bindings. Run scripts/regen-bindings.sh" >&2
  exit 1
fi

echo "==> building staticlib for $HOST_TARGET ($PROFILE)"
cargo build --target "$HOST_TARGET" "${CARGO_FLAGS[@]}" --quiet

cat > "$WORK/main.swift" <<'SWIFT'
// Foundation is for exit() in this harness only. The CORE must never import a
// platform framework — CORE-07 greps for that.
import Foundation

var failures = 0
func check(_ name: String, _ ok: Bool, _ detail: String = "") {
    if ok { print("  PASS  \(name) \(detail)") }
    else { print("  FAIL  \(name) \(detail)"); failures += 1 }
}

let version = coreVersion()
check("coreVersion is not empty", !version.isEmpty, "= \(version)")

let info = coreBuildInfo()
check("build info agrees with version", info.version == version,
      "= \(info.version) / \(info.profile) / \(info.target)")
check("target is known", info.target != "unknown", "= \(info.target)")

// NFC vs NFD: Apple file URLs normalize to NFD, remote paths are NFC. The core
// must pass bytes through untouched or remote lookups fail with not-found.
let nfc = "Ünïcôde/日本語/🎬.mov"
do {
    let echoed = try coreEcho(input: nfc)
    check("non-ASCII round-trips byte-exact", echoed == nfc, "= \(echoed)")
    check("no NFD normalization", Array(echoed.unicodeScalars) == Array(nfc.unicodeScalars))
} catch {
    check("non-ASCII round-trips", false, "threw \(error)")
}

do {
    _ = try coreEcho(input: "")
    check("empty input throws", false, "did not throw")
} catch let e as CoreError {
    if case .InvalidInput(let field, let reason) = e {
        check("typed error crosses FFI with fields", field == "input" && !reason.isEmpty,
              "= field:\(field) reason:\(reason)")
    } else {
        check("typed error is InvalidInput", false, "got \(e)")
    }
} catch {
    check("error is a CoreError", false, "got \(error)")
}

print(failures == 0 ? "ALL PASS" : "\(failures) FAILURE(S)")
exit(failures == 0 ? 0 : 1)
SWIFT

echo "==> compiling Swift harness"
swiftc -O \
  -I "$GEN" -L "$LIBDIR" -lenterspace_core \
  -Xcc -fmodule-map-file="$GEN/enterspace_coreFFI.modulemap" \
  "$GEN/enterspace_core.swift" "$WORK/main.swift" \
  -o "$WORK/harness" > "$SWIFTC_LOG" 2>&1 || {
  rc=$?
  tail -40 "$SWIFTC_LOG" >&2
  echo "error: swiftc failed (rc=$rc); full log: $SWIFTC_LOG" >&2
  exit $rc
}

echo "==> running"
run_rc=0
"$WORK/harness" || run_rc=$?

echo "==> sizes"
printf '    linked binary: %s\n' "$(ls -lh "$WORK/harness" | awk '{print $5}')"
printf '    staticlib .a:  %s  (dead-stripped at link; NOT app size)\n' \
  "$(du -h "$LIBDIR/libenterspace_core.a" | awk '{print $1}')"

exit $run_rc
