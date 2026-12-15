#!/usr/bin/env bash
# Fails if a workflow or script names a repository path that does not exist,
# which is what a folder move breaks first. Run from anywhere.
set -euo pipefail
cd "$(dirname "$0")/../.."
bad=0
check() { # file path
  local p="${2%%[*?\{]*}"; p="${p%/}"
  [ -z "$p" ] && return 0
  [ -e "$p" ] || { echo "$1: missing path $2"; bad=1; }
}
while IFS= read -r f; do
  while IFS= read -r p; do check "$f" "$p"; done < <(
    grep -ohE "(^|[ '\"(=])((go|windows|linux|android|apple|docs)/[A-Za-z0-9_./-]+)" "$f" \
    | sed -E "s/^[ '\"(=]//" | grep -vE '(/\.\.\.|^(linux|windows|android)/(amd64|arm64)$|keystore.properties|xcframework|privacy-policy-text\.$|^go/(dist|out)|ui-shots|/build/|msix-out|\$)' | sort -u)
done < <(ls .github/workflows/*.yml .github/dependabot.yml go/scripts/*.sh android/scripts/*.sh linux/scripts/*.sh windows/scripts/*.sh)
[ $bad -eq 0 ] && echo "repo paths ok"
exit $bad
