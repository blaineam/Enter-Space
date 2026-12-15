#!/bin/zsh
# Thin wrapper around the shared CI script. Lets EnterSpace pick up
# any improvements to the shared script automatically.
#
# Project-specific knobs live in .local-ci.conf next to the .xcodeproj
# (rclone xcframework rebuild hook, etc.).
#
# `_shared` is found by walking UP rather than by a fixed `../../..`. This repo is
# checked out at two different depths: the primary checkout at
#   Apps/Enter Space/Enter Space/
# and linked worktrees one level deeper at
#   Apps/Enter Space/worktrees/<name>/
# A fixed depth resolves to a non-existent `Apps/Enter Space/_shared` from a worktree,
# and the release build dies with "no such file or directory: .../_shared" before it
# compiles anything. Releasing from a worktree is normal here — `main` often lives in
# one while the primary checkout sits on a feature branch.
dir="$(cd "$(dirname "$0")" && pwd)"
while [[ "$dir" != "/" ]]; do
  if [[ -x "$dir/_shared/local-ci-archive.sh" ]]; then
    exec "$dir/_shared/local-ci-archive.sh" "$@"
  fi
  dir="$(dirname "$dir")"
done

print -u2 "local-ci-archive.sh: no _shared/local-ci-archive.sh found above $(cd "$(dirname "$0")" && pwd)"
exit 1
