#!/usr/bin/env bash
# Soren's android suite: build the app, boot the QA emulator, run
# android/scripts/e2e-android.py, and always shut down an emulator it started.
#
#   AVD=esl_qa android/scripts/android-qa.sh
# Create the AVD once (Android 15, API 35):
#   avdmanager create avd -n esl_qa -k "system-images;android-35;google_apis;arm64-v8a" -d pixel_6
set -euo pipefail
REPO="$(cd "$(dirname "$0")/../.." && pwd)"
cd "$REPO/android"
: "${ANDROID_HOME:=/opt/homebrew/share/android-commandlinetools}"
export ANDROID_HOME
AVD="${AVD:-esl_qa}"
SERIAL=emulator-5580
# ESL_EMULATOR_CONTAINER names a Docker container (on $DOCKER_HOST) with an emulator already booted in it,
# for a machine that shouldn't run one itself. The app is built here and the end-to-end test runs in there.
CONTAINER="${ESL_EMULATOR_CONTAINER:-}"
if [ -z "${JAVA_HOME:-}" ]; then
  export JAVA_HOME=/opt/homebrew/opt/openjdk@17/libexec/openjdk.jdk/Contents/Home
fi
# The shared build queue, where this machine has one.
QUEUE=()
[ -x "$HOME/.local/bin/buildq" ] && QUEUE=("$HOME/.local/bin/buildq" --gradle --)

# A throwaway signing key and licence for this run, so the test can reach the paid features.
keys="$(cd "$REPO/go" && go run ./cmd/eslkey gen)"
ESL_TEST_LICENSE="$(cd "$REPO/go" && ESL_SIGNING_KEY="$(printf '%s\n' "$keys" | awk '/^private/{print $NF}')" \
  go run ./cmd/eslkey sign -id android-qa -days 2)"
export ESL_TEST_LICENSE
ESL_TEST_LICENSE_PUBKEY="$(printf '%s\n' "$keys" | awk '/^public:/{print $2}')" \
  ${QUEUE[@]+"${QUEUE[@]}"} "$REPO/android/scripts/build-android.sh" 0.0.0-qa debug
(cd "$REPO/android" && ESL_VERSION=0.0.0-qa ${QUEUE[@]+"${QUEUE[@]}"} ./gradlew --no-daemon --max-workers=4 \
  -Pkotlin.compiler.execution.strategy=in-process -q assembleDebugAndroidTest lintDebug)

if [ -n "$CONTAINER" ]; then
  docker exec -u root "$CONTAINER" sh -c 'command -v python3 >/dev/null && command -v rclone >/dev/null ||
    { apt-get update -qq && apt-get install -y -qq python3 rclone >/dev/null; }'
  docker exec -u root "$CONTAINER" rm -rf /tmp/esl
  tar -C "$REPO" -cf - android/scripts android/app/build/outputs/apk |
    docker exec -i "$CONTAINER" sh -c 'mkdir -p /tmp/esl && tar -C /tmp/esl -xf -'
  docker exec -e ESL_TEST_LICENSE "$CONTAINER" python3 -u /tmp/esl/android/scripts/e2e-android.py --serial "${ESL_SERIAL:-emulator-5584}"
  exit
fi

started=
if ! adb -s "$SERIAL" get-state >/dev/null 2>&1; then
  "$ANDROID_HOME/emulator/emulator" -avd "$AVD" -port "${SERIAL#emulator-}" -no-window -no-audio -no-boot-anim -no-snapshot -memory 3072 >/dev/null 2>&1 &
  started=$!
fi
cleanup() { [ -z "$started" ] || adb -s "$SERIAL" emu kill >/dev/null 2>&1 || kill "$started" || true; }
trap cleanup EXIT
"$REPO/android/scripts/e2e-android.py" --serial "$SERIAL"
