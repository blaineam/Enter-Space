#!/usr/bin/env bash
# Builds the Android app: the Go engine as an .aar (gomobile), then the APK.
#
#   android/scripts/build-android.sh [VERSION] [debug|release|play]   (play = the Google Play app bundle)
#   ABIS=android/arm64,android/amd64 android/scripts/build-android.sh 0.2.0 release
#
# Needs the Android SDK and NDK (ANDROID_HOME) and a JDK 17 (JAVA_HOME).
# A release build is signed only if android/keystore.properties exists.
# Run from anywhere; it works in go/ (the engine) and android/ (the app).
set -euo pipefail
REPO="$(cd "$(dirname "$0")/../.." && pwd)"
cd "$REPO/go"
VERSION="${1:-0.0.0-dev}"
VERSION="${VERSION#v}"
TYPE="${2:-debug}"
ABIS="${ABIS:-android/arm64}"
: "${ANDROID_HOME:=/opt/homebrew/share/android-commandlinetools}"
export ANDROID_HOME
if [ -z "${ANDROID_NDK_HOME:-}" ]; then
  ANDROID_NDK_HOME="$(ls -d "$ANDROID_HOME"/ndk/* | sort -V | tail -1)"
fi
export ANDROID_NDK_HOME
if [ -z "${JAVA_HOME:-}" ] && [ -d /opt/homebrew/opt/openjdk@17 ]; then
  export JAVA_HOME=/opt/homebrew/opt/openjdk@17/libexec/openjdk.jdk/Contents/Home
fi
[ -n "${JAVA_HOME:-}" ] && export PATH="$JAVA_HOME/bin:$PATH"

# gomobile at exactly the version go.mod pins, kept out of the user's GOBIN.
TOOLS="$(mktemp -d)"
trap 'rm -rf "$TOOLS"' EXIT
GOBIN="$TOOLS" go install golang.org/x/mobile/cmd/gomobile golang.org/x/mobile/cmd/gobind
export PATH="$TOOLS:$PATH"

COMMIT="$(git rev-parse --short HEAD 2>/dev/null || true)"
RCLONE_VERSION="$(go list -m -f '{{.Version}}' github.com/rclone/rclone)"
PKG=github.com/blaineam/enter-space/go
LDFLAGS="-s -w -X $PKG/internal/version.Version=$VERSION -X $PKG/internal/version.Commit=$COMMIT -X github.com/rclone/rclone/fs.Version=$RCLONE_VERSION"

# The Google Play edition: the `play` tag makes an engine with nothing to buy and
# leaves the direct edition's screens out of it.
TAGS=""
[ "$TYPE" = play ] && TAGS=play

# The end-to-end test unlocks the paid features with a licence it signs itself.
if [ -n "${ESL_TEST_LICENSE_PUBKEY:-}" ]; then
  [ "$TYPE" = debug ] || { echo "ESL_TEST_LICENSE_PUBKEY is for debug builds only" >&2; exit 1; }
  TAGS=esltest
  LDFLAGS="$LDFLAGS -X $PKG/internal/license.testPublicKey=$ESL_TEST_LICENSE_PUBKEY"
fi

# Start from empty build output. In a folder that a file-sync service watches
# (iCloud Drive), it can gain "name 2.jar" copies that break the next build
# with duplicate classes.
rm -rf "$REPO/android/app/build"
mkdir -p "$REPO/android/app/libs"
# 16 KB page alignment: required by newer devices, harmless elsewhere.
CGO_LDFLAGS="-Wl,-z,max-page-size=16384" gomobile bind \
  -target="$ABIS" -androidapi 26 -trimpath ${TAGS:+-tags "$TAGS"} -ldflags "$LDFLAGS" \
  -javapkg io.github.blaineam.esl -o "$REPO/android/app/libs/engine.aar" ./mobile
rm -f "$REPO/android/app/libs/engine-sources.jar"

VERB=assemble
[ "$TYPE" = play ] && VERB=bundle
TASK="$VERB$(printf '%s' "${TYPE:0:1}" | tr '[:lower:]' '[:upper:]')${TYPE:1}"
(cd "$REPO/android" && ESL_VERSION="$VERSION" ./gradlew --no-daemon --max-workers=4 -Pkotlin.compiler.execution.strategy=in-process -q "$TASK")
if [ "$TYPE" = play ]; then
  # Refuses a bundle that isn't the Play edition or that talks about buying.
  node "$REPO/android/tools/play-words.mjs" "$REPO"/android/app/build/outputs/bundle/play/*.aab
  ls -l "$REPO"/android/app/build/outputs/bundle/play/*.aab
else
  ls -l "$REPO"/android/app/build/outputs/apk/"$TYPE"/*.apk
fi
