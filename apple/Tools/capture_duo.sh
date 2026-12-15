#!/usr/bin/env bash
#
# Captures Enter Space on the iPhone Duo: the COVER panel (1398x2034) and the INNER panel
# (2853x2007 landscape when unfolded) — App Store slot APP_IPHONE_DUO.
#
# Mirrors the iPhone leg of Tools/capture_screenshots.sh (same scenes, same gated PII-free
# screenshot mode: -EnterSpaceScreenshotMode 1 -EnterSpaceScreenshotScene <scene>, per-scene
# light/dark appearance, demo media dir). Each scene is shot ONCE, on the panel DUO_PLAN in
# .local-screenshots.conf assigns it (opened = inner, folded = cover).
#
# PRECONDITION: two booted iPhone Duo simulators, one folded (cover live) and one unfolded
# (inner live). A fresh boot always comes up folded and the fold cannot be scripted, so unfold
# one in Xcode's device hub once; this script never boots, reboots or shuts a Duo sim down
# (that would drop the posture). See _shared/screenshots/capture-lib.sh (cap_duo_*).
#
# Output: screenshots/iphone-duo-cover/ and screenshots/iphone-duo-inner/
#         (+ <locale>/ subdirs when CAP_LOCALES is set — launch arguments only).
# Env:    CAP_SKIP_CLEAN=1   keep existing frames (e.g. to add one locale without wiping others)
#         ES_SHOTS_SCENES="timeportal doppel"   re-shoot only those scenes
# Usage:  ./Tools/capture_duo.sh
set -euo pipefail

PROJECT_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$PROJECT_ROOT"

# Walk up to the Apps root (the fixed depth breaks inside a git worktree).
_d="$PROJECT_ROOT"
while [ "$_d" != "/" ]; do
    [ -d "$_d/_shared/screenshots" ] && break
    _d="$(dirname "$_d")"
done
# shellcheck disable=SC1091
source "$_d/_shared/screenshots/capture-lib.sh"

BUNDLE_ID="com.blainemiller.ReSpace"
MODE_FLAG="EnterSpaceScreenshotMode"
ROUTE_FLAG="EnterSpaceScreenshotScene"
MEDIA_DIR_FLAG="EnterSpaceScreenshotMediaDir"
MEDIA_DIR="$PROJECT_ROOT/Tools/screenshot-media"
export CAP_APP_NAME="Enter Space"
export CAP_STATUSBAR_STRIP=0.032   # wide panels: keep the OCR leak band shallow
OUT_DIR="$PROJECT_ROOT/screenshots"

# scene|file|appearance — identical to IOS_SCENES in capture_screenshots.sh
SCENES=(
  "welcome|01-welcome.png|dark"
  "photos|02-photos.png|light"
  "theater|03-theater.png|dark"
  "home|04-home.png|light"
  "gallery|05-gallery.png|dark"
  "timeportal|06-timeportal.png|light"
  "doppel|07-doppel.png|dark"
  "spaceinspector|08-spaceinspector.png|light"
  "codeeditor|09-codeeditor.png|dark"
  "files|10-files.png|dark"
)

# The plan (DUO_PLAN=(01:inner 04:cover ...)) lives in .local-screenshots.conf.
# shellcheck disable=SC1091
source "$PROJECT_ROOT/.local-screenshots.conf"
plan_posture() { local e; for e in "${DUO_PLAN[@]}"; do [ "${e%%:*}" = "$1" ] && { echo "${e##*:}"; return; }; done; }

es_scene_wanted() {
    [ -z "${ES_SHOTS_SCENES:-}" ] && return 0
    case " $ES_SHOTS_SCENES " in *" $1 "*) return 0 ;; esac
    return 1
}

# Scheme "EnterSpace" embeds a watch app: a forced -sdk iphonesimulator collides, so pass none.
cap_duo_prepare "EnterSpace.xcodeproj" "EnterSpace" "$BUNDLE_ID" \
    "$HOME/Library/Developer/Xcode/DerivedData/enterspace-shots-duo" none

if [ -z "${CAP_SKIP_CLEAN:-}" ] && [ -z "${ES_SHOTS_SCENES:-}" ]; then
    for POSTURE in cover inner; do rm -rf "${OUT_DIR:?}/iphone-duo-$POSTURE"; done
fi
for POSTURE in cover inner; do mkdir -p "$OUT_DIR/iphone-duo-$POSTURE"; done

# Warm-up launch on each panel so the first scene's launch-arg routing doesn't lose the race.
for POSTURE in cover inner; do
    U="$(cap_duo_udid "$POSTURE")"
    xcrun simctl launch "$U" "$BUNDLE_ID" "-$MODE_FLAG" 1 >/dev/null 2>&1 || true
    sleep 4
    xcrun simctl terminate "$U" "$BUNDLE_ID" >/dev/null 2>&1 || true
done

capture_locale() {  # capture_locale <locale or "" for the English base>
    local locale="$1" entry sc rest file appr nn posture udid dir settle
    local largs=()
    # shellcheck disable=SC2207
    [ -n "$locale" ] && largs=($(cap_locale_args "$locale"))
    echo "  — ${locale:-en-US}"
    for entry in "${SCENES[@]}"; do
        sc="${entry%%|*}"; rest="${entry#*|}"; file="${rest%%|*}"; appr="${rest#*|}"
        es_scene_wanted "$sc" || continue
        nn="${file%%-*}"; posture="$(plan_posture "$nn")"
        [ -n "$posture" ] || { echo "  ✗ $file is not in DUO_PLAN" >&2; return 1; }
        udid="$(cap_duo_udid "$posture")"
        dir="$OUT_DIR/iphone-duo-$posture"; [ -n "$locale" ] && dir="$dir/$locale"; mkdir -p "$dir"
        # Per-scene light/dark mix, as the iPhone rig does (no reboot involved).
        xcrun simctl ui "$udid" appearance "$appr" >/dev/null 2>&1 || true
        cap_terminate_foreign "$udid" "$BUNDLE_ID"
        xcrun simctl terminate "$udid" "$BUNDLE_ID" >/dev/null 2>&1 || true
        sleep 0.6
        xcrun simctl launch "$udid" "$BUNDLE_ID" "-$MODE_FLAG" 1 "-$ROUTE_FLAG" "$sc" \
            "-$MEDIA_DIR_FLAG" "$MEDIA_DIR" ${largs[@]+"${largs[@]}"} >/dev/null
        case "$sc" in
            photos|theater) settle=14 ;;
            spaceinspector) settle=32 ;;   # the demo scan fills the sheet slowly
            timeportal|doppel|codeeditor|gallery) settle=9 ;;
            *) settle=6 ;;
        esac
        cap_duo_shot "$posture" "$dir/$file" "$settle"
        echo "  iphone-duo-$posture/${locale:+$locale/}$file ($appr)"
    done
}

capture_locale ""
# Localized sets (CAP_LOCALES=big8 or a space list): launch arguments only — a system-language
# change needs a reboot, which would drop the unfolded posture.
for LOCALE in $(cap_locales); do capture_locale "$LOCALE"; done

for POSTURE in cover inner; do
    U="$(cap_duo_udid "$POSTURE")"
    xcrun simctl ui "$U" appearance light >/dev/null 2>&1 || true
    xcrun simctl terminate "$U" "$BUNDLE_ID" >/dev/null 2>&1 || true
done
echo "✓ Duo captures: $OUT_DIR/iphone-duo-{cover,inner}"
