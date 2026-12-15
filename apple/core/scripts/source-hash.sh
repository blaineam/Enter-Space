#!/usr/bin/env bash
# Prints a stable content hash of everything that affects the generated bindings.
#
# Content-addressed rather than mtime-based on purpose: git does not preserve
# mtimes, so an mtime comparison marks every fresh clone and every worktree
# switch as stale, and people learn to ignore the warning.

source "$(dirname "${BASH_SOURCE[0]}")/env.sh"
cd "$CORE_DIR"

# Sorted for determinism across filesystems. Anything that can change the FFI
# surface belongs here.
{
  find enterspace-core/src -type f -name '*.rs' -print0 | sort -z | xargs -0 cat
  cat enterspace-core/Cargo.toml
  cat Cargo.toml
} | shasum -a 256 | cut -d' ' -f1
