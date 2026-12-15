#!/bin/sh
# Runs the built-in drive's end-to-end tests in a real Windows 11 desktop VM
# with Defender on, which GitHub's runners can't offer (they turn it off).
# The VM needs LibreOffice and Vim.
#
#   NAS_VM=/path/to/nas-vm.sh windows/scripts/windows-vm-test.sh [-test.run pattern]
#
# NAS_VM drives the VM: up windows11 | put <file> <dest> | ssh <cmd> |
# session <cmd> | down. The VM is taken down only if this run started it.
set -eu
: "${NAS_VM:?set NAS_VM to the VM script}"
cd "$(dirname "$0")/../../go"
pattern=${1:-TestE2E}
out=dist/windows-vm
mkdir -p "$out"
CGO_ENABLED=0 GOOS=windows GOARCH=amd64 go test -c -tags e2e -ldflags='-s -w' -o "$out/esl-e2e.exe" ./internal/daemon

# Marks the VM as this run's, so that no command here touches anyone else's.
export SOREN_VM_OWNER="${SOREN_VM_OWNER:-esl-$$-$(date +%s)}"
"$NAS_VM" up windows11 </dev/null # exits 75 if a VM is already up
trap '"$NAS_VM" down </dev/null' EXIT
trap 'exit 130' INT TERM
"$NAS_VM" put "$out/esl-e2e.exe" 'C:/Users/qa/esl-e2e.exe' </dev/null

# The log stays in the guest, so a dropped connection loses nothing.
SOREN_VM_SESSION_TIMEOUT=3500 "$NAS_VM" session "set ESL_E2E_CLOUD=1&& set ESL_E2E_APPS=1&& set ESL_E2E_SHELL=1&& set ESL_E2E_REQUIRE=libreoffice,vim&& cd /d C:\\Users\\qa&& C:\\Users\\qa\\esl-e2e.exe -test.v -test.run \"$pattern\" -test.timeout 55m > C:\\Users\\qa\\e2e.log 2>&1" </dev/null ||
	echo "the session ended with an error; waiting for the test's own result"

# Wait for the test's last line: PASS or FAIL.
verdict=
tries=0
while [ "$tries" -lt 120 ]; do
	if "$NAS_VM" ssh 'type C:\Users\qa\e2e.log' </dev/null >"$out/e2e.log.new" 2>/dev/null; then
		mv "$out/e2e.log.new" "$out/e2e.log"
		verdict=$(tr -d '\r' <"$out/e2e.log" | grep -E '^(PASS|FAIL)$' | tail -1 || true)
		[ -z "$verdict" ] || break
		tr -d '\r' <"$out/e2e.log" | grep -q '^panic: ' && break
	fi
	tries=$((tries + 1))
	sleep 30
done
tr -d '\r' <"$out/e2e.log" | grep -E '^ *--- (PASS|FAIL|SKIP)|STREAMING|^panic: ' || true
echo "log: $out/e2e.log"
[ "$verdict" = PASS ]
