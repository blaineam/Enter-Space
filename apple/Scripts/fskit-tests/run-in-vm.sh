#!/bin/bash
#
# run-in-vm.sh — run the EnterSpaceFSKit volume suite INSIDE the macOS QA VM, not on this Mac.
#
#   Scripts/fskit-tests/run-in-vm.sh [group]
#
# Why the VM: the suite mounts a real FSKit volume, kills fskitd entries, and launches an app
# with the same shape as the real one. On the owner's Mac that sits next to the real Enter Space
# volume. In the guest there is nothing real to touch.
#
# What it does:
#   1. Copies the installed test variant (~/Applications/Enter Space FSKit Test.app, built by
#      Scripts/build-fskit-test-variant.sh) and this folder to the guest. rsync only sends what
#      changed, so an unchanged variant keeps the FSKit consent you gave it: FSKit keys that
#      toggle to the registered plugin, and every re-install resets it.
#   2. Registers the module in the guest if it is not already, and runs run.mjs there with the
#      guest's own node and rclone (~/qa/bin).
#   3. Streams the output and returns the suite's exit code. A suite that cannot run (VM down,
#      screen locked, module not enabled yet) prints `soren-skip:` and exits 0, which Soren
#      reports as SKIP, never PASS.
#
# One-time, in the guest: System Settings > General > Login Items & Extensions > File System
# Extensions > "Enter Space FSKit Test" on. The variant's provisioning profile has to include the
# VM's device UDID (register it once with the ASC API; see docs/QA-FPE-FSKIT-SYNC.md).
set -uo pipefail
cd "$(dirname "$0")/../.."

KEY="${SOREN_VM_KEY:-$HOME/.ssh/soren_vm_ed25519}"
USER_="${SOREN_VM_USER:-soren}"
HOST="${SOREN_VM_HOST:-$(cat "$HOME/.soren/vm-host" 2>/dev/null || true)}"
APP_NAME="Enter Space FSKit Test.app"
HOST_VARIANT="$HOME/Applications/$APP_NAME"
# The guest runs a copy whose profiles include the VM (make-vm-variant.sh); the host's own is untouched.
VARIANT="$HOME/Library/Caches/EnterSpaceFSKitVM/$APP_NAME"
GROUP="${1:-}"

skip() { echo "soren-skip: $*"; exit 0; }

# Take Soren's VM lock first: another suite's tests may be running in the guest right now.
if [[ "${SOREN_VM_LOCKED:-}" != 1 ]]; then
  exec node "$(dirname "$0")/with-vm-lock.mjs" fskit-vm bash "$0" "$@"
fi

[[ -n "$HOST" ]] || skip "no QA VM host known (set SOREN_VM_HOST or run any macOS Soren suite once so ~/.soren/vm-host is written)"
[[ -f "$KEY" ]] || skip "no VM key at $KEY"
[[ -d "$HOST_VARIANT" ]] || skip "the test variant is not built: run Scripts/build-fskit-test-variant.sh"
if [[ ! -d "$VARIANT" || "$HOST_VARIANT/Contents/MacOS" -nt "$VARIANT/.vm-variant-stamp" ]]; then
  echo "== building the VM copy of the variant (profiles that include the VM)"
  bash "$(dirname "$0")/make-vm-variant.sh" || skip "could not build the VM copy of the variant (App Store Connect API or signing failed)"
fi

SSH=(ssh -i "$KEY" -o IdentitiesOnly=yes -o BatchMode=yes -o ConnectTimeout=8 "$USER_@$HOST")
"${SSH[@]}" true 2>/dev/null || skip "the macOS QA VM is not reachable at $HOST"

# A locked session raises no UI and mounts nothing the harness can drive.
LOCKED="$("${SSH[@]}" 'ioreg -a -n Root -d1 2>/dev/null | plutil -p - 2>/dev/null | grep -c "\"CGSSessionScreenIsLocked\" => true"' 2>/dev/null)"
[[ "${LOCKED:-0}" -ge 1 ]] && skip "the QA VM's screen is locked: unlock it and set Lock Screen to never lock"

"${SSH[@]}" 'test -x ~/qa/bin/node && test -x ~/qa/bin/rclone' 2>/dev/null \
  || skip "the guest has no ~/qa/bin/node and ~/qa/bin/rclone (copy them from the host; both are self-contained binaries)"

# The variant's provisioning profile must cover this machine, or macOS refuses the extension.
VM_UDID="$("${SSH[@]}" 'system_profiler SPHardwareDataType | awk -F": " "/Provisioning UDID/ {print \$2}"')"
PROFILE="$VARIANT/Contents/Extensions/EnterSpaceFSKit.appex/Contents/embedded.provisionprofile"
if [[ "${ES_FSKIT_VM_SKIP_PROFILE_CHECK:-}" != 1 && -f "$PROFILE" ]] && ! security cms -D -i "$PROFILE" 2>/dev/null | grep -q "$VM_UDID"; then
  skip "the variant's provisioning profile does not include the VM ($VM_UDID): register it, then rebuild the variant (docs/QA-FPE-FSKIT-SYNC.md)"
fi

echo "== sync the variant and the suite to the VM"
# run.mjs finds the suite at <repo>/Scripts/fskit-tests, two folders above itself, so the guest
# copy keeps that shape.
GUEST_SUITE='qa/es-repo/Scripts/fskit-tests'
"${SSH[@]}" "mkdir -p ~/Applications ~/$GUEST_SUITE"
CHANGED="$(rsync -a --delete --itemize-changes -e "ssh -i $KEY -o IdentitiesOnly=yes -o BatchMode=yes" \
  "$VARIANT" "$USER_@$HOST:Applications/" | grep -c '^[<>c]' || true)"
rsync -a --delete -e "ssh -i $KEY -o IdentitiesOnly=yes -o BatchMode=yes" Scripts/fskit-tests/ "$USER_@$HOST:$GUEST_SUITE/"
echo "variant files changed in the guest: $CHANGED"

GUEST_APP='$HOME/Applications/Enter Space FSKit Test.app'
"${SSH[@]}" "
  REG=\$(pluginkit -m -v -p com.apple.fskit.fsmodule 2>/dev/null | grep -ci 'ReSpace.fskittest')
  if [ \"\$REG\" != 1 ] || [ '$CHANGED' != 0 ]; then
    /System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f \"$GUEST_APP\"
    pluginkit -a \"$GUEST_APP/Contents/Extensions/EnterSpaceFSKit.appex\" 2>/dev/null || true
    sleep 2
  fi
  echo \"module registered in the guest: \$(pluginkit -m -v -p com.apple.fskit.fsmodule 2>/dev/null | grep -ci 'ReSpace.fskittest')\"
"
[[ "$CHANGED" != 0 ]] && echo "NOTE: the variant changed, so its FSKit consent in the guest was reset: re-enable it in the guest's System Settings if the run skips."

echo "== run the suite in the VM"
"${SSH[@]}" "export PATH=\"\$HOME/qa/bin:\$PATH\" DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer; cd ~/$GUEST_SUITE && node run.mjs $GROUP"
exit $?
