#!/bin/bash
# bump-version.sh — Update MARKETING_VERSION and CURRENT_PROJECT_VERSION
# across all 4 targets (EnterSpace, EnterSpaceFiles, EnterSpaceFilesUI, EnterSpaceTV)
# in a single command.
#
# Usage:
#   ./Scripts/bump-version.sh 3.4.1 444
#   ./Scripts/bump-version.sh              # just prints current values

PBXPROJ="EnterSpace.xcodeproj/project.pbxproj"

if [ ! -f "$PBXPROJ" ]; then
    echo "Error: $PBXPROJ not found. Run from the project root."
    exit 1
fi

# Print current values
# The app + extension targets share one version and far outnumber the test
# targets (which carry their own, e.g. 2.0.1), so take the MOST COMMON value.
# The old `grep -v '1.0' | head -1` excluded any version containing "1.0"
# (e.g. 7.1.0 — '.' is a regex wildcard and it's a substring anyway), so it
# picked a test target's 2.0.1 and bumped ONLY the tests: 7.1.1/1155 shipped
# the app as 7.1.0, whose iOS train was already closed, and Xcode Cloud failed
# "Preparing build for App Store Connect".
CURRENT_MARKETING=$(grep 'MARKETING_VERSION = ' "$PBXPROJ" | sed 's/.*= //;s/;.*//' | sort | uniq -c | sort -rn | head -1 | awk '{print $2}')
# Exclude ONLY the literal test-target value "= 1;" — NOT any build ending in 1
# (the old 'grep -v "1;"' dropped e.g. 941;, leaving CURRENT_BUILD empty so the
# replace below became a PREPEND: 941 -> 942941 -> 943942941).
CURRENT_BUILD=$(grep 'CURRENT_PROJECT_VERSION = ' "$PBXPROJ" | grep -v 'CURRENT_PROJECT_VERSION = 1;' | head -1 | sed 's/.*= //;s/;.*//')

echo "Current: MARKETING_VERSION = $CURRENT_MARKETING, CURRENT_PROJECT_VERSION = $CURRENT_BUILD"

if [ $# -eq 0 ]; then
    exit 0
fi

if [ $# -ne 2 ]; then
    echo "Usage: $0 <marketing_version> <build_number>"
    echo "Example: $0 3.4.2 446"
    exit 1
fi

NEW_VERSION="$1"
NEW_BUILD="$2"

echo "Updating to: MARKETING_VERSION = $NEW_VERSION, CURRENT_PROJECT_VERSION = $NEW_BUILD"

# Update MARKETING_VERSION + CURRENT_PROJECT_VERSION for the app + extension targets ONLY. Test targets
# (*Tests, *UITests) keep their own value: a plain global sed also rewrote
# EnterSpaceTests / EnterSpaceUITests / EnterSpaceWatchUITests whenever they
# happened to share the app's version (they were dragged to 7.1.1 that way).
python3 - "$PBXPROJ" "$NEW_VERSION" "$NEW_BUILD" <<'PYEOF' || exit 1
import re, sys
path, new, build = sys.argv[1], sys.argv[2], sys.argv[3]
s = open(path).read()
test_cfgs = set()
for m in re.finditer(r'/\* Build configuration list for PBXNativeTarget "([^"]+)" \*/ = \{\n\t\t\tisa = XCConfigurationList;\n\t\t\tbuildConfigurations = \((.*?)\);', s, re.S):
    if m.group(1).endswith('Tests'):
        test_cfgs.update(re.findall(r'(\w+) /\*', m.group(2)))
def bump(m):
    if m.group(1) in test_cfgs:
        return m.group(0)
    out = re.sub(r'MARKETING_VERSION = [^;]+;', 'MARKETING_VERSION = %s;' % new, m.group(0))
    return re.sub(r'CURRENT_PROJECT_VERSION = [^;]+;', 'CURRENT_PROJECT_VERSION = %s;' % build, out)
s2 = re.sub(r'\n\t\t(\w+) /\* \w+ \*/ = \{\n\t\t\tisa = XCBuildConfiguration;.*?\n\t\t\};', bump, s, flags=re.S)
open(path, 'w').write(s2)
PYEOF


# Verify
echo ""
echo "Verification:"
echo "  MARKETING_VERSION occurrences:"
grep -c "MARKETING_VERSION = ${NEW_VERSION}" "$PBXPROJ" | xargs -I{} echo "    {} targets updated"
echo "  CURRENT_PROJECT_VERSION occurrences:"
# Exact terminator (;) so a mangled prepend like 943942941 can't prefix-match.
grep -c "CURRENT_PROJECT_VERSION = ${NEW_BUILD};" "$PBXPROJ" | xargs -I{} echo "    {} targets updated"
