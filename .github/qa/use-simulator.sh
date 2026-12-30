#!/usr/bin/env bash
# use-simulator.sh <iOS|tvOS|watchOS> <device type> <name> <suite>...: make a simulator, and point the suites at it. The
# suites name the Mac's own simulators by id, which exist nowhere else.
set -euo pipefail
os="$1" type="$2" name="$3"; shift 3
id="$("$(dirname "$0")/simulator.sh" "$os" "com.apple.CoreSimulator.SimDeviceType.$type" "$name" | tail -1)"
python3 -I - "$APPLE_QA" "$id" "$@" <<'P'
import re, sys
p, new, suites = sys.argv[1], sys.argv[2], sys.argv[3:]
t = open(p).read()
for s in suites:
    t, n = re.subn(r"(^    '%s': \{.*?Simulator,id=)[0-9A-F-]{36}" % re.escape(s), lambda m: m.group(1) + new, t, count=1, flags=re.S | re.M)
    if n != 1: sys.exit(f"{s}: no simulator id found in {p}")
    print(f"{s} on {new}")
open(p, 'w').write(t)
P
