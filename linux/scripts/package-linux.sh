#!/usr/bin/env bash
# Builds the .deb, .rpm and .tar.gz files from what go/scripts/build.sh left in
# dist/ (the repo root). Used by both CI and the release workflow.
#   linux/scripts/package-linux.sh VERSION      → out/ (the repo root)
set -euo pipefail
REPO="$(cd "$(dirname "$0")/../.." && pwd)"
cd "$REPO/go"
V="${1:?usage: package-linux.sh VERSION}"; V="${V#v}"
NFPM_VERSION=v2.48.0
GOBIN="$(mktemp -d)" ; export GOBIN
trap 'rm -rf "$GOBIN"' EXIT
GOFLAGS= GOOS= GOARCH= go install "github.com/goreleaser/nfpm/v2/cmd/nfpm@${NFPM_VERSION}"
mkdir -p "$REPO/out"
for arch in amd64 arm64; do
  dir="$REPO/dist/esl-$V-linux-$arch"
  [ -x "$dir/esl" ] || { echo "missing $dir/esl (run: OUT=dist go/scripts/build.sh $V linux/$arch)"; exit 1; }
  for fmt in deb rpm; do
    VERSION="$V" ARCH="$arch" BIN="$dir/esl" "$GOBIN/nfpm" package -f "$REPO/linux/packaging/nfpm.yaml" -p "$fmt" -t "$REPO/out/"
  done
  mkdir -p "$dir/icons"
  cp assets/icon-*.png "$dir/icons/"
  cp "$REPO/linux/packaging/install.sh" "$REPO/linux/packaging/enter-space-light.desktop" "$REPO/LICENSE" NOTICE THIRD_PARTY_NOTICES.txt "$REPO/docs/DESKTOP-AND-ANDROID.md" "$dir/"
  tar -C "$REPO/dist" -czf "$REPO/out/EnterSpaceLight-$V-linux-$arch.tar.gz" "esl-$V-linux-$arch"
done
ls -l "$REPO/out"
