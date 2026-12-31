#!/bin/sh
# Puts the plans screen's art in place before a build. The art is not part of this repository.
# Sources, each optional:
#   PAYWALL_ART_GIT / PAYWALL_ART_BRANCH / PAYWALL_ART_PATH
#       a clone URL, branch and folder holding PaywallArt.swift and "Bundle icons.xcassets"
#   PAYWALL_PICTURES_GIT / PAYWALL_PICTURES_BRANCH / PAYWALL_PICTURES_PATH
#       a clone URL, branch and folder holding the pictures of "Enter Space paywall.xcassets"
# Without a source it keeps what is there, or writes plain stand-ins so the app still builds.
# Pass --require to fail instead (release archives).
set -eu
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
DEST="$ROOT/EnterSpace/Paywall/Private"
PICTURES="$ROOT/EnterSpace/Paywall/Enter Space paywall.xcassets"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

fetch() { # url branch folder-name
  git clone -q --depth 1 ${2:+--branch "$2"} "$1" "$TMP/$3" 2>/dev/null || { echo "warning: could not clone the $3 source" >&2; return 1; }
}

missing=0
if [ -n "${PAYWALL_ART_GIT:-}" ] && fetch "$PAYWALL_ART_GIT" "${PAYWALL_ART_BRANCH:-}" art \
    && [ -f "$TMP/art/${PAYWALL_ART_PATH:-.}/PaywallArt.swift" ]; then
  SRC="$TMP/art/${PAYWALL_ART_PATH:-.}"
  rm -rf "$DEST"; mkdir -p "$DEST"
  sed 's/"miller-suite-registry"/"MillerSuiteRegistry"/' "$SRC/PaywallArt.swift" > "$DEST/PaywallArt.swift"
  cp -R "$SRC/Bundle icons.xcassets" "$DEST/Bundle icons.xcassets"
  echo "Paywall art copied"
elif [ ! -f "$DEST/PaywallArt.swift" ]; then
  missing=1
  mkdir -p "$DEST"
  cat > "$DEST/PaywallArt.swift" <<'STUB'
// Stand-in written by Scripts/sync-paywall-art.sh.
import SwiftUI
import MillerSuite

/// One picture for a phone-width frame and one for a wide one.
struct PaywallPicture: View {
    let narrow: String, wide: String
    var focus: Alignment = .center
    var from: CGFloat = 520
    var body: some View {
        GeometryReader { g in SuiteFill(Image(g.size.width >= from ? wide : narrow), focus: focus).frame(width: g.size.width, height: g.size.height) }
    }
}

/// A bundle's picture without icons.
@MainActor enum PaywallBundles {
    static func wall(_ tier: SuiteTier, own: String, colors: [Color]) -> SuiteIconWall {
        SuiteIconWall(own: nil, others: [], colors: colors)
    }
}
STUB
fi

if [ -n "${PAYWALL_PICTURES_GIT:-}" ] && fetch "$PAYWALL_PICTURES_GIT" "${PAYWALL_PICTURES_BRANCH:-}" pictures; then
  cp -R "$TMP/pictures/${PAYWALL_PICTURES_PATH:-.}/." "$PICTURES/"
  echo "Paywall pictures copied"
fi

# A one-pixel grey picture for every image a catalog names and does not have.
PIXEL='iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAAAAAA6fptVAAAACklEQVR4nGNoAAAAggCBd81ytgAAAABJRU5ErkJggg=='
for set in "$PICTURES"/*.imageset; do
  [ -f "$set/Contents.json" ] || continue
  for name in $(sed -n 's/.*"filename" *: *"\([^" ]*\)".*/\1/p' "$set/Contents.json"); do
    [ -f "$set/$name" ] && continue
    missing=1
    printf '%s' "$PIXEL" | base64 --decode > "$TMP/pixel.png"
    case "$name" in
      *.jpg|*.jpeg) sips -s format jpeg "$TMP/pixel.png" --out "$set/$name" >/dev/null ;;
      *) cp "$TMP/pixel.png" "$set/$name" ;;
    esac
  done
done

if [ "$missing" = 1 ]; then
  echo "warning: plan pictures are stand-ins" >&2
  [ "${1:-}" != "--require" ] || { echo "error: the plans screen art was not found" >&2; exit 1; }
fi
