#!/usr/bin/env bash
# Shared environment for every core script. Source it; don't run it.
#
# Fixes two things that are live on the primary dev machine and have both cost
# real time before. See docs/cross-platform/TRAPS.md.

set -euo pipefail

# Resolve this file's own directory in both bash and zsh. The sibling scripts run
# under bash via shebang, but the default shell here is zsh and a developer
# sourcing this by hand would otherwise hit "BASH_SOURCE: parameter not set".
# The eval defers zsh-specific syntax so bash never has to parse it.
if [ -n "${BASH_SOURCE:-}" ]; then
  _es_self="${BASH_SOURCE[0]}"
elif [ -n "${ZSH_VERSION:-}" ]; then
  _es_self="$(eval 'printf %s "${(%):-%x}"')"
else
  _es_self="$0"
fi

CORE_DIR="$(cd "$(dirname "$_es_self")/.." && pwd)"
unset _es_self
export CORE_DIR

# ---------------------------------------------------------------------------
# 1. Homebrew rustc shadows rustup.
#
# `/opt/homebrew/bin/rustc` resolves before `~/.cargo/bin` on this machine, and
# the Homebrew toolchain has NO cross-compilation targets installed. The failure
# is a confusing "can't find crate for `std`" rather than anything naming the
# real cause.
# ---------------------------------------------------------------------------
export PATH="$HOME/.cargo/bin:$PATH"

if ! command -v rustup >/dev/null 2>&1; then
  echo "error: rustup not found. Install from https://rustup.rs" >&2
  exit 1
fi

# Judge by the toolchain rustc actually runs, not by where its launcher sits:
# a Homebrew-installed rustup puts its rustc proxy under /opt/homebrew too (the
# GitHub macOS runners do this), and that one is fine.
RUSTC_PATH="$(command -v rustc)"
RUSTC_SYSROOT="$(rustc --print sysroot 2>/dev/null || true)"
RUSTUP_HOME_DIR="$(rustup show home 2>/dev/null || true)"
case "$RUSTC_SYSROOT" in
  "${RUSTUP_HOME_DIR:-/nonexistent}"/*) ;;
  *)
    echo "error: rustc resolves to $RUSTC_PATH (not rustup)." >&2
    echo "       Cross-compilation targets will appear missing." >&2
    echo "       Fix: put \$HOME/.cargo/bin first on PATH, or 'brew unlink rust'." >&2
    exit 1
    ;;
esac

# ---------------------------------------------------------------------------
# 2. Build output must stay OUT of iCloud.
#
# The repo lives under ~/Documents, which is CloudDocs-synced (verify with
# `brctl status`). Cargo artifacts there produce "Cargo 2.toml" / "foo 2.rs"
# conflict copies that break builds with errors that never mention iCloud.
#
# Source stays in the repo (it must be versioned); only `target/` moves.
# Override CARGO_TARGET_DIR to relocate.
# ---------------------------------------------------------------------------
export CARGO_TARGET_DIR="${CARGO_TARGET_DIR:-$HOME/Library/Caches/EnterSpaceCore/target}"
mkdir -p "$CARGO_TARGET_DIR"

case "$CARGO_TARGET_DIR" in
  "$HOME/Documents"/*|*/Mobile\ Documents/*)
    echo "error: CARGO_TARGET_DIR is inside an iCloud-synced path:" >&2
    echo "       $CARGO_TARGET_DIR" >&2
    echo "       Conflict copies will break the build. Pick a local path." >&2
    exit 1
    ;;
esac

# Targets this project ships. Keep in sync with the platform docs.
APPLE_TARGETS=(
  aarch64-apple-ios
  aarch64-apple-ios-sim
  aarch64-apple-darwin
  x86_64-apple-darwin
  aarch64-apple-tvos
  aarch64-apple-tvos-sim
)
WINDOWS_TARGETS=(
  aarch64-pc-windows-msvc
  x86_64-pc-windows-msvc
)
ANDROID_TARGETS=(
  aarch64-linux-android
  armv7-linux-androideabi
  x86_64-linux-android
)
export APPLE_TARGETS WINDOWS_TARGETS ANDROID_TARGETS
