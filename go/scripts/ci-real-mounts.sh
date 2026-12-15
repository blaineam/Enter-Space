#!/usr/bin/env bash
# Soren gate for what this Mac can't test: real cloud drives on Windows and
# real FUSE mounts on Linux. Passes only if GitHub Actions ran the CI workflow
# for the CURRENT commit and every job (both real-mount end-to-end jobs
# included) succeeded. Push first; it waits for a run in progress.
set -euo pipefail
cd "$(dirname "$0")/.."
sha="$(git rev-parse HEAD)"
if [ -n "$(git status --porcelain --untracked-files=no)" ]; then
  echo "uncommitted changes: CI can't have tested this tree"; exit 1
fi
# The platform workflows only run when their folders (or go/) change, so each
# one is checked for this commit; a workflow with no run for it is reported.
fail=0
for wf in linux.yml windows.yml; do
  ok=
  for i in $(seq 1 90); do
    run="$(gh run list --workflow "$wf" --commit "$sha" --limit 1 --json databaseId,status,conclusion --jq '.[0] // empty')"
    if [ -z "$run" ]; then echo "$wf: no run for $sha yet (pushed? did go/ or the platform folder change?)"; sleep 20; continue; fi
    status="$(jq -r .status <<<"$run")"; id="$(jq -r .databaseId <<<"$run")"
    if [ "$status" != "completed" ]; then echo "$wf run $id: $status…"; sleep 20; continue; fi
    gh run view "$id" --json jobs --jq '.jobs[] | "\(.conclusion)\t\(.name)"'
    [ "$(jq -r .conclusion <<<"$run")" = "success" ] && ok=1
    break
  done
  [ -n "$ok" ] || { echo "$wf did not pass for $sha"; fail=1; }
done
exit $fail
