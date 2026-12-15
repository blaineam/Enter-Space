#!/usr/bin/env bash
#
# Enter Space App Store screenshots — ALL device classes.
#
# Captures a RICH, feature-showcasing set for each platform via the app's
# gated, PII-free screenshot mode (a fictional dataset served from
# EnterSpaceScreenshotMode / WatchScreenshotDemo — the user's real
# iCloud/CloudKit/rclone data is never read or written).
#
# Main app (iOS / iPadOS / tvOS / macOS) launches with:
#   -EnterSpaceScreenshotMode 1 -EnterSpaceScreenshotScene <scene>
# iPhone / iPad scenes (App Store display order; each pins a light or dark
# appearance via `simctl ui <udid> appearance` BEFORE launch for a deliberate
# light/dark mix):
#     welcome        onboarding hero (dark)
#     home           Storage list w/ per-location color-coded usage bars (light)
#     gallery        media gallery viewing a demo photo (dark)
#     timeportal     Time Portal version history / restore timeline (light)
#     doppel         Doppel duplicate finder with results (dark)
#     spaceinspector Space Inspector storage analyzer tree (light)
#     codeeditor     Keystone code editor, file open + syntax highlighting (dark)
#     syncs          Scheduled Syncs list (light)
#     files          remote file browser (dark)
# tvOS: only the scenes that make sense on a TV (home / gallery / files /
# search / timeportal).
#
# Watch app launches with:
#   -ESScreenshotScene <library|folder|photo|videoplayer|storage>
#     01-library  the library home
#     02-grid     the poster GRID of demo photos (the owner's real watch shows
#                 a grid, NOT a list — this replaced the old `folder` list shot)
#     03-photo    a single demo photo
#     04-playback the video player actually PLAYING, with the custom transport
#                 up (the demo adopts a real bundled clip as an encrypted blob,
#                 and the scene pins the 5s auto-hide so the shot keeps controls)
#     05-storage  watch storage view
#
# Output: screenshots/<rawKey>/NN-name.png at each sim's native size.
# Framing + upload happen in the shared update-screenshots.sh pipeline
# (.local-screenshots.conf + docs/appstore-screenshots/Enter-Space-*.monkr).
#
# Usage: ./Tools/capture_screenshots.sh [all|iphone|ipad|tv|mac|watch]
#   (no arg == all, which is how update-screenshots.sh invokes CAPTURE_CMD)
#
# Build/derived-data rules (hard-won): this checkout is FileProvider-tagged and
# re-injects FinderInfo xattrs into anything written under it, so ALL derived
# data goes under /tmp. Every xcodebuild runs synchronously with the exit code
# checked. Simulator builds use CODE_SIGNING_ALLOWED=NO.

set -uo pipefail

PROJECT_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$PROJECT_ROOT"

# Walk up to the Apps root — the fixed ../../ depth breaks inside a git
# worktree (Enter Space/worktrees/<name>/ sits one level deeper).
_d="$PROJECT_ROOT"
while [ "$_d" != "/" ]; do
    [ -d "$_d/_shared/screenshots" ] && break
    _d="$(dirname "$_d")"
done
# shellcheck disable=SC1091
# macOS leg runs in the QA VM (isolated: no windows/defaults/display changes on this Mac) (default; CAP_VM=0 runs on this Mac).
# See _shared/screenshots/capture-vm.sh. Set before sourcing the lib so it loads the VM functions.
CAP_VM="${CAP_VM:-1}"
source "$_d/_shared/screenshots/capture-lib.sh"
type cap_vm_enabled >/dev/null 2>&1 || cap_vm_enabled() { return 1; }

PROJECT="EnterSpace.xcodeproj"
BUNDLE_ID="com.blainemiller.ReSpace"
WATCH_BUNDLE_ID="com.blainemiller.ReSpace.watchkitapp"
ROUTE_FLAG="EnterSpaceScreenshotScene"   # main app (iOS/iPadOS/tvOS/macOS)
WATCH_ROUTE_FLAG="ESScreenshotScene"     # watch app uses a different launch arg
MODE_FLAG="EnterSpaceScreenshotMode"
MEDIA_DIR_FLAG="EnterSpaceScreenshotMediaDir"
MEDIA_DIR="$PROJECT_ROOT/Tools/screenshot-media"

# Simulators are shared by ~20 apps and several sessions run captures at once.
# Point these at DEDICATED devices (e.g. "Enter Space Shots iPhone 17 Pro Max")
# so a concurrent rig never relaunches/erases the sim mid-run.
IPHONE="${ES_SHOTS_IPHONE:-iPhone 17 Pro Max}"
IPAD="${ES_SHOTS_IPAD:-}"            # resolved dynamically below if unset
WATCH="${ES_SHOTS_WATCH:-Apple Watch Series 11 (46mm)}"
APPLETV="${ES_SHOTS_APPLETV:-}"      # resolved dynamically below if unset

OUT="${ES_SHOTS_OUT:-$PROJECT_ROOT/screenshots}"   # ES_SHOTS_OUT: capture somewhere else (a test run must not overwrite the committed set)
ONLY="${1:-all}"

# iPhone / iPad scenes (App Store display order) → "scene|file|appearance".
# The appearance (light|dark) is applied per-scene before launch for a
# deliberate light/dark mix in the listing.
IOS_SCENES=(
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
# (syncs dropped: App Store caps 10 shots per device; automation still shows
# in the mac set)

# tvOS scenes — only the ones that read well on a TV. (Time Portal / Doppel /
# Space Inspector / code editor are iOS/iPadOS-only features; the tvOS app
# routes only home/gallery/files/search, so we don't list the others — they'd
# just fall back to the Home screen.) tvOS ignores the per-scene appearance
# field (no `simctl ui appearance` for tvOS); the field is kept for a uniform
# parser.
TV_SCENES=(
  "theater|01-theater.png|dark"
  "home|02-home.png|dark"
  "gallery|03-gallery.png|dark"
  "files|04-files.png|dark"
  "search|05-search.png|dark"
)

# Watch scenes. The `folder` scene now opens the REAL folder browser
# (WatchFolderView) in GRID layout — WITH its folder nav bar (back/title) + the
# top-right sort + layout toolbar controls — because WatchScreenshotDemo.install
# seeds WatchBrowseLayout.current = .grid for the folder scene. This matches the
# owner's real watch (a grid that HAS the nav bar + sort icon), not the bare
# chrome-less WatchMediaGrid the old `grid` scene rendered. Watch has no
# per-scene appearance control here.
WATCH_SCENES=(
  "library|01-library.png"
  "folder|02-grid.png"
  "photo|03-photo.png"
  "videoplayer|04-playback.png"
  "storage|05-storage.png"
)

# ── Audio: simulators play app audio out loud. Mute the Mac for the capture
#    windows only (builds stay unmuted) and restore the user's exact previous
#    mute state afterwards — including on abnormal exit (trap).
SAVED_MUTED=""
MUTE_STARTED_AT=0
mute_on() {
  [ -n "$SAVED_MUTED" ] && return 0
  SAVED_MUTED="$(osascript -e 'output muted of (get volume settings)' 2>/dev/null || true)"
  [ -n "$SAVED_MUTED" ] || SAVED_MUTED="false"   # no audio context → assume unmuted
  osascript -e 'set volume output muted true' >/dev/null 2>&1 || true
  MUTE_STARTED_AT=$(date +%s)
}
mute_off() {
  [ -z "$SAVED_MUTED" ] && return 0
  osascript -e "set volume output muted $SAVED_MUTED" >/dev/null 2>&1 || true
  echo "  (muted window: $(( $(date +%s) - MUTE_STARTED_AT ))s)"
  SAVED_MUTED=""
}
trap mute_off EXIT

# Resolve an available device name, falling back across a list of candidates.
# echoes the first name that simctl knows about.
resolve_device_name() {
  for cand in "$@"; do
    if xcrun simctl list devices available | grep -q "$cand ("; then
      echo "$cand"; return 0
    fi
  done
  echo "$1"   # fall through to first; cap_resolve_udid will create it
}

# A device may be given as a UDID (dedicated sims) or a name.
es_udid() {
  if [[ "$1" =~ ^[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}$ ]]; then
    echo "$1"
  else
    cap_resolve_udid "$1"
  fi
}

# ES_SHOTS_SCENES="timeportal photos" re-shoots only those scenes (base + every
# CAP_LOCALES dir) and leaves all other frames in place.
es_scene_wanted() {
  [ -z "${ES_SHOTS_SCENES:-}" ] && return 0
  case " $ES_SHOTS_SCENES " in *" $1 "*) return 0 ;; esac
  return 1
}

# es_sim_language <udid> <ASC locale> — set the sim's system language/region and
# restart SpringBoard (it draws the iPad status-bar date and reads the language
# at launch), then re-pin the status bar. A full reboot per locale also works but
# is heavy: first-boot services on a busy Mac wedged installd for 20+ minutes.
es_sim_language() {
  local u="$1" lang reg
  # shellcheck disable=SC2046
  set -- $(cap_locale_args "$2")
  lang="$(echo "$2" | tr -d '()')"; reg="$4"
  [ "$lang" = "en" ] && reg="en_US"
  xcrun simctl spawn "$u" defaults write -g AppleLanguages -array "$lang" >/dev/null 2>&1
  xcrun simctl spawn "$u" defaults write -g AppleLocale -string "$reg" >/dev/null 2>&1
  xcrun simctl spawn "$u" launchctl stop com.apple.SpringBoard >/dev/null 2>&1
  sleep 8
  cap_clean_statusbar "$u"
  # Warm-up launch after the reboot so the first scene isn't a cold start.
  xcrun simctl launch "$u" "$BUNDLE_ID" "-$MODE_FLAG" "1" >/dev/null 2>&1 || true
  sleep 5
  xcrun simctl terminate "$u" "$BUNDLE_ID" >/dev/null 2>&1 || true
}

# ── iOS / iPadOS / tvOS simulator legs ────────────────────────────────────
# capture_sim <deviceName> <rawKey> <scheme> <sdkProductDir> <destPlatform> <sceneArrayName>
# <sceneArrayName> names a bash array of "scene|file|appearance" entries.
capture_sim() {
  local devName="$1" key="$2" scheme="$3" productDir="$4" destPlat="$5" sceneVar="$6"
  # Dereference the named scene array (e.g. IOS_SCENES / TV_SCENES).
  eval "local SCENES=(\"\${${sceneVar}[@]}\")"
  echo "==> $devName ($key)"
  local udid; udid="$(es_udid "$devName")"
  [ -n "$udid" ] || { echo "!! no simulator for $devName" >&2; return 1; }
  echo "  UDID: $udid"

  local derived="/tmp/es-shots-dd-$key"
  mkdir -p "$derived"
  echo "  Building $scheme…"
  if ! xcodebuild -project "$PROJECT" -scheme "$scheme" \
      -destination "platform=$destPlat,id=$udid" -configuration Debug \
      -derivedDataPath "$derived" CODE_SIGNING_ALLOWED=NO build \
      >"$derived/build.log" 2>&1; then
    echo "  build failed; tail of log:" >&2
    tail -40 "$derived/build.log" >&2
    return 1
  fi
  local app
  app="$(find "$derived/Build/Products/$productDir" -maxdepth 1 -name "*.app" | head -1)"
  [ -n "$app" ] || { echo "  no .app produced in $productDir" >&2; return 1; }

  # ES_SHOTS_LOCALES_ONLY=1 re-shoots just the CAP_LOCALES dirs (e.g. after a
  # string fix in one language) and leaves the base set + other locales alone.
  local LOCALES_ONLY="${ES_SHOTS_LOCALES_ONLY:-0}"
  if [ -n "${ES_SHOTS_SCENES:-}" ]; then
    :   # scene re-shoot: keep every other frame
  elif [ "$LOCALES_ONLY" = "1" ]; then
    local _l; for _l in $(cap_locales); do rm -rf "${OUT:?}/$key/$_l"; done
  else
    rm -rf "${OUT:?}/$key"
  fi
  mkdir -p "$OUT/$key"
  mute_on
  cap_boot "$udid"

  # tvOS: if the sim is stuck in Setup Assistant ("Sign in to Apple Account"),
  # erasing clears it so the app's UI is what gets captured (SCREENSHOTS.md).
  if [ "$destPlat" = "tvOS Simulator" ]; then
    if xcrun simctl listapps "$udid" >/dev/null 2>&1; then :; fi
  fi

  xcrun simctl terminate "$udid" "$BUNDLE_ID" >/dev/null 2>&1 || true
  xcrun simctl uninstall "$udid" "$BUNDLE_ID" >/dev/null 2>&1 || true
  xcrun simctl install "$udid" "$app"

  # iOS only: clean App-Store status bar (tvOS has none).
  [ "$destPlat" = "iOS Simulator" ] && cap_clean_statusbar "$udid"

  # Warm-up launch so the first scene's launch-arg routing doesn't lose the race.
  xcrun simctl launch "$udid" "$BUNDLE_ID" "-$MODE_FLAG" "1" >/dev/null 2>&1 || true
  sleep 4
  xcrun simctl terminate "$udid" "$BUNDLE_ID" >/dev/null 2>&1 || true

  for scene in "${SCENES[@]}"; do
    [ "$LOCALES_ONLY" = "1" ] && break
    local sc="${scene%%|*}" rest="${scene#*|}"
    local file="${rest%%|*}" appr="${rest#*|}"
    es_scene_wanted "$sc" || continue
    # iOS/iPadOS: pin the per-scene appearance BEFORE launch for the
    # light/dark mix. tvOS has no `simctl ui appearance` — skip it there.
    if [ "$destPlat" = "iOS Simulator" ] && [ -n "$appr" ] && [ "$appr" != "$file" ]; then
      xcrun simctl ui "$udid" appearance "$appr" >/dev/null 2>&1 || true
    fi
    xcrun simctl terminate "$udid" "$BUNDLE_ID" >/dev/null 2>&1 || true
    sleep 0.6
    xcrun simctl launch "$udid" "$BUNDLE_ID" "-$MODE_FLAG" "1" "-$ROUTE_FLAG" "$sc" "-$MEDIA_DIR_FLAG" "$MEDIA_DIR" >/dev/null 2>&1
    # Feature scenes (timeportal/doppel/spaceinspector/codeeditor) deep-link
    # into a sheet that decodes demo art / highlights code — give them a
    # touch longer to settle so we never capture a spinner. The media-library
    # scenes (photos/theater) generate a 50k mock + decode poster art, and
    # photos was reliably captured MID-PRESENTATION at 6s — give them longer.
    case "$sc" in
      photos|theater) sleep 14 ;;
      # The demo scan fills the Space Inspector sheet in ~20-30s on iPad; an
      # early frame is an empty "Scanning… 0 dirs" sheet.
      spaceinspector) sleep 32 ;;
      *) sleep 6 ;;
    esac
    # TCC: simctl's screenshot service can't write ~/Documents — TMPDIR + mv.
    local etmp="${TMPDIR:-/tmp}/.es-shot-$$.png"
    xcrun simctl io "$udid" screenshot "$etmp" >/dev/null 2>&1 \
      && mv -f "$etmp" "$OUT/$key/$file" && echo "  $key/$file ($appr)" \
      || echo "  ✗ $key/$file — simctl screenshot failed" >&2
  done

  # Localized captures (CAP_LOCALES=big8) → <key>/<locale>/ — EVERY scene, since
  # a locale dir uploads as that locale's complete set (it replaces, never overlays).
  if [ -n "$(cap_locales)" ]; then
    for LOCALE in $(cap_locales); do
      echo "  — locale $LOCALE"
      mkdir -p "$OUT/$key/$LOCALE"
      # iOS: switch the SIMULATOR's language too, so system chrome (the iPad
      # status-bar date, system sheets) matches — launch args only reach the app.
      [ "$destPlat" = "iOS Simulator" ] && es_sim_language "$udid" "$LOCALE"
      for lscene in "${SCENES[@]}"; do
        local lsc="${lscene%%|*}" lrest="${lscene#*|}"
        local lfile="${lrest%%|*}" lappr="${lrest#*|}"
        es_scene_wanted "$lsc" || continue
        [ "$destPlat" = "iOS Simulator" ] && xcrun simctl ui "$udid" appearance "$lappr" >/dev/null 2>&1 || true
        xcrun simctl terminate "$udid" "$BUNDLE_ID" >/dev/null 2>&1 || true
        sleep 0.6
        # shellcheck disable=SC2046
        xcrun simctl launch "$udid" "$BUNDLE_ID" "-$MODE_FLAG" "1" "-$ROUTE_FLAG" "$lsc" "-$MEDIA_DIR_FLAG" "$MEDIA_DIR" $(cap_locale_args "$LOCALE") >/dev/null 2>&1
        case "$lsc" in
          photos|theater) sleep 12 ;;
          spaceinspector) sleep 32 ;;
          timeportal|doppel|codeeditor|gallery|search) sleep 9 ;;
          *) sleep 6 ;;
        esac
        local etmp="${TMPDIR:-/tmp}/.es-shot-$$.png"
        xcrun simctl io "$udid" screenshot "$etmp" >/dev/null 2>&1 \
          && mv -f "$etmp" "$OUT/$key/$LOCALE/$lfile" && echo "  $key/$LOCALE/$lfile" \
          || echo "  ✗ $key/$LOCALE/$lfile — simctl screenshot failed" >&2
      done
    done
  fi

  [ "$destPlat" = "iOS Simulator" ] && [ -n "$(cap_locales)" ] && es_sim_language "$udid" en-US

  # Restore the sim to light so we don't leave it dark for the next leg/run.
  [ "$destPlat" = "iOS Simulator" ] && xcrun simctl ui "$udid" appearance light >/dev/null 2>&1 || true
  cap_clear_statusbar "$udid"
  xcrun simctl terminate "$udid" "$BUNDLE_ID" >/dev/null 2>&1 || true
  mute_off
}

# ── watch leg (preserved from the original watch-only script) ─────────────
capture_watch() {
  local key="watch-46mm"
  echo "==> $WATCH ($key)"
  local udid; udid="$(es_udid "$WATCH")"
  [ -n "$udid" ] || { echo "!! no simulator for $WATCH" >&2; return 1; }
  echo "  UDID: $udid"

  local derived="/tmp/es-dd-watch-shots"
  mkdir -p "$derived"
  echo "  Building EnterSpaceWatch…"
  if ! xcodebuild -project "$PROJECT" -scheme "EnterSpaceWatch" \
      -destination "platform=watchOS Simulator,id=$udid" -configuration Debug \
      -derivedDataPath "$derived" CODE_SIGNING_ALLOWED=NO build \
      >"$derived/build.log" 2>&1; then
    echo "  build failed; tail of log:" >&2
    tail -40 "$derived/build.log" >&2
    return 1
  fi
  local app
  app="$(find "$derived/Build/Products/Debug-watchsimulator" -maxdepth 1 -name "*.app" | head -1)"
  [ -n "$app" ] || { echo "  no watch .app produced" >&2; return 1; }

  [ -n "${ES_SHOTS_SCENES:-}" ] || rm -rf "${OUT:?}/$key"
  mkdir -p "$OUT/$key"
  mute_on
  cap_boot "$udid"
  xcrun simctl terminate "$udid" "$WATCH_BUNDLE_ID" >/dev/null 2>&1 || true
  xcrun simctl uninstall "$udid" "$WATCH_BUNDLE_ID" >/dev/null 2>&1 || true
  xcrun simctl install "$udid" "$app"

  launch() { cap_launch "$udid" "$WATCH_BUNDLE_ID" "$1" "$WATCH_ROUTE_FLAG"; }
  # watchOS sim is slow to leave its splash + the demo decodes 12 JPEGs on
  # first install — give each scene a generous settle so we never capture the
  # loading spinner.
  shot()   { cap_screenshot "$udid" "$OUT/$key/$1" 9; }

  # Warm-up: install + first launch primes the demo library (key import,
  # blob adoption, JPEG decode) so subsequent scene launches render fast.
  xcrun simctl launch "$udid" "$WATCH_BUNDLE_ID" "-$WATCH_ROUTE_FLAG" "library" >/dev/null 2>&1 || true
  sleep 8
  xcrun simctl terminate "$udid" "$WATCH_BUNDLE_ID" >/dev/null 2>&1 || true

  for scene in "${WATCH_SCENES[@]}"; do
    local sc="${scene%%|*}" file="${scene#*|}"
    [ "${ES_SHOTS_LOCALES_ONLY:-0}" = "1" ] && break
    es_scene_wanted "$sc" || continue
    launch "$sc"; shot "$file"
  done

  # Localized sets → watch-46mm/<locale>/ (every scene; a locale dir is a
  # complete replacement set). The watch bundle carries its own catalog.
  local LOCALE wscene
  for LOCALE in $(cap_locales); do
    echo "  — locale $LOCALE"
    for wscene in "${WATCH_SCENES[@]}"; do
      local wsc="${wscene%%|*}" wfile="${wscene#*|}"
      es_scene_wanted "$wsc" || continue
      CAP_EXTRA_LAUNCH_ARGS="$(cap_locale_args "$LOCALE")" launch "$wsc"
      cap_screenshot "$udid" "$OUT/$key/$LOCALE/$wfile" 9
    done
  done

  cap_teardown "$udid" "$WATCH_BUNDLE_ID"
  mute_off
}

# ── macOS leg ──────────────────────────────────────────────────────────────
# Enter Space on macOS is a MENU-BAR app (LSUIElement). The App Store shots must
# show its REAL menu-bar popover — the Storage list with per-location color-coded
# usage bars — open on a clean desktop, NOT a window. This mirrors the user's
# other menu-bar app (Blip/Tools/screenshots.sh):
#
#   • Build the EnterSpace macOS scheme (Debug, /tmp dd, no signing).
#   • Save every system setting we're about to change.
#   • Clean the desktop: gradient wallpaper, hide Dock + widgets + desktop icons,
#     hide other apps' windows, scale the display to 16:10, enable DND, sweep
#     notification banners.
#   • Launch the REAL binary with `-EnterSpaceScreenshotMode 1
#     -EnterSpaceScreenshotScene <scene>`. In that mode the app builds an AppKit
#     NSStatusItem + NSPopover hosting ContentView (the SwiftUI MenuBarExtra is
#     gated off) and auto-shows it pinned open under the menu bar.
#   • `screencapture -x` the whole clean desktop (menu bar + popover).
#   • An EXIT/INT/TERM trap RESTORES everything — wallpaper, display mode, dock,
#     widgets, icons, other apps' windows — even on failure.
#
# Output: screenshots/mac/NN-scene.png @ 2880x1800. Needs Screen Recording +
# Automation permission for the controlling terminal.

# macOS scenes (App Store order). Per the owner's directive, ONLY the Storage
# tab is the menu-bar POPOVER capture — every other macOS scene is a WINDOW
# capture composited onto the gradient:
#
#   01-storage  → POPOVER: the REAL menu-bar NSPopover (Storage list + usage
#                 bars), captured as the whole clean desktop (`screencapture -x`).
#   02-gallery       → WINDOW: the Media Gallery window (media slideshow w/ the
#                      playback controls pinned visible — see gallery nudge below).
#   03-codeeditor    → WINDOW: the Text Editor window (dark).
#   04-welcome       → WINDOW: the Welcome window.
#   05-syncs         → WINDOW: the Scheduled Syncs window.
#   06-files         → WINDOW: the Remote Files browser (Home NAS folder list).
#   07-timeportal    → WINDOW: Time Portal sheet OVER the Remote Files window.
#   08-doppel        → WINDOW: Doppel sheet OVER the Remote Files window (dark).
#   09-spaceinspector→ WINDOW: Space Inspector sheet OVER the Remote Files window.
#
# WINDOW scenes resolve the app's largest on-screen window (CGWindowOwnerName
# "Enter Space"), `screencapture -l<id>` it frameless, then composite it
# centered on the gradient at the APP_DESKTOP size via the shared
# window-on-gradient.swift — so all mac shots land at the SAME 2880x1800 pixel
# size and the .monkr frames them uniformly. `welcome`/`syncs` are NOT listed
# (covered on iOS/iPadOS where they read in-context).
#
# Each entry is "scene|file|appearance|kind" where kind is `popover` (full
# clean-desktop screencapture) or `window` (frameless window-on-gradient).
#
# NOTE on doppel/spaceinspector/timeportal: these present as a sheet OVER the
# macOS Remote Files window (RemoteFilesView). RemoteFilesView used to hit a
# SwiftUI body-invalidation loop (~100% CPU) when hosted in the bare macOS
# `remote-files-window` WindowGroup — NavigationManager.getAndClearPath wrote its
# @Published `pendingPaths` unconditionally on every scene-graph evaluation, so
# the scene re-invalidated → re-ran the ViewBuilder closure → republished, a
# synchronous main-thread loop that starved the async file-list load (window
# stuck on "Loading files…"). That write is now guarded (pure read when nothing
# pending), so the window loads its files and CPU idles. These three feature
# scenes are therefore captured here as a sheet OVER the loaded Remote Files
# window. RemoteFilesView seeds showing{TimePortal,SpaceInspector,Doppel} from
# the screenshot scene so the sheet auto-presents.
MAC_SCENES=(
  "home|01-storage.png|light|popover"
  "photos|02-photos.png|light|window"
  "gallery|04-gallery.png|light|window"
  "syncs|06-syncs.png|light|window"
  "files|07-files.png|light|window"
  "timeportal|08-timeportal.png|light|window"
  "spaceinspector|10-spaceinspector.png|light|window"
)
# (welcome dropped: App Store caps 10 shots per device; the storage popover
# already opens the set)
# Scene(s) captured in DARK for the light/dark mix. The code editor + Doppel are
# feature WINDOWS where the dark appearance contrast reads well.
MAC_SCENES_DARK=(
  "theater|03-theater-dark.png|dark|window"
  "codeeditor|05-codeeditor-dark.png|dark|window"
  "doppel|09-doppel-dark.png|dark|window"
)
# dark files keep their numbers — interleaved 01–10
# (light + dark files interleave into one ordered 01–11 upload set)

capture_mac() {
  local key="mac"
  echo "==> macOS ($key) — real menu-bar popover capture"
  # Fail closed: VM mode must never silently run on this Mac.
  if [ "${CAP_VM:-0}" = 1 ] && ! type cap_vm_enable >/dev/null 2>&1; then
    echo "  !! CAP_VM=1 but the shared lib has no VM mode" >&2; return 1
  fi

  # A LOCKED session makes `screencapture` return a black/login-window frame and
  # `screencapture -l<id>` fail ("could not create image from window") — no app
  # surface composites to a locked screen. Fail fast with a clear message so we
  # don't emit black/empty shots. The display must be UNLOCKED + AWAKE.
  _es_locked_check() {
  local LOCKED
  LOCKED=$(swift - <<'SWIFT' 2>/dev/null
import CoreGraphics; import Foundation
if let d = CGSessionCopyCurrentDictionary() as? [String:Any] { print(d["CGSSessionScreenIsLocked"] as? Int ?? 0) } else { print(0) }
SWIFT
)
  if [ "$LOCKED" = "1" ]; then
    echo "  !! macOS session is LOCKED — unlock the Mac (and keep it awake) and re-run the mac leg." >&2
    return 1
  fi

  }
  # VM mode checks the GUEST's session after cap_vm_enable (below, after the build, so the VM lock is not held while building).
  [ "${CAP_VM:-0}" = 1 ] || _es_locked_check || return 1

  local SHARED="$PROJECT_ROOT/../../_shared/screenshots"
  if [ ! -f "$SHARED/gen-gradient.swift" ] \
     || [ ! -f "$SHARED/mac-window-id.swift" ] \
     || [ ! -f "$SHARED/window-on-gradient.swift" ]; then
    echo "  !! shared screenshot tools not found at $SHARED" >&2
    return 1
  fi
  # Compile the window-on-gradient compositor once (used by the WINDOW scenes).
  # The same gradient colors the .monkr design uses for the desktop background,
  # so the window sits on a matching backdrop inside the MacBook frame.
  WINGRAD_BIN=/tmp/es-winongrad
  swiftc -O "$SHARED/window-on-gradient.swift" -o "$WINGRAD_BIN" 2>/dev/null \
    || { echo "  !! failed to compile window-on-gradient.swift" >&2; return 1; }
  # APP_DESKTOP output size — must match the .monkr canvas (Mac 16:10) so every
  # mac shot (popover full-desktop + composited windows) is the SAME size.
  WINGRAD_W=2880; WINGRAD_H=1800
  # Gradient stops matching docs/appstore-screenshots/Enter-Space-mac.monkr.
  WINGRAD_C1=0a0a2e; WINGRAD_C2=1a1a5e; WINGRAD_C3=2f2f96
  WINGRAD_FRAC=0.86

  local derived="/tmp/es-shots-dd-mac"
  mkdir -p "$derived"
  echo "  Building EnterSpace (macOS, menu-bar)…"
  if ! xcodebuild -project "$PROJECT" -scheme "EnterSpace" \
      -destination "platform=macOS" -configuration Debug \
      -derivedDataPath "$derived" CODE_SIGNING_ALLOWED=NO build \
      >"$derived/mac-build.log" 2>&1; then
    echo "  mac build failed; tail of log:" >&2
    tail -40 "$derived/mac-build.log" >&2
    return 1
  fi
  local BIN
  BIN="$(find "$derived/Build/Products/Debug" -maxdepth 1 -name "Enter Space.app" | head -1)"
  [ -n "$BIN" ] || { echo "  no mac .app produced" >&2; return 1; }
  local EXEC="$BIN/Contents/MacOS/EnterSpace"
  if [ "${CAP_VM:-0}" = 1 ]; then
    # Built on this Mac (compile only); from here on everything runs in the QA VM, holding its lock.
    CAP_VM_DOMAINS="$BUNDLE_ID"
    cap_vm_enable || return 1
    _es_locked_check || return 1
    EXEC="$(cap_vm_bin "$EXEC")"   # wrapper that runs the binary in the guest
  fi

  [ -n "${ES_SHOTS_SCENES:-}" ] || rm -rf "${OUT:?}/$key"
  mkdir -p "$OUT/$key"

  # ── save state ────────────────────────────────────────────────────────────
  # NOTE: every variable the restore trap touches MUST be GLOBAL, not `local`.
  # The trap fires on EXIT — i.e. AFTER capture_mac has returned — so any locals
  # are already out of scope by then, and under `set -u` referencing a gone
  # local aborts the trap mid-restore (leaving the display stuck at 16:10). So
  # these are intentionally global, with `${VAR:-}` guards in restore_mac.
  WALL=/tmp/es-wallpaper.png
  SHARED_DIR="$SHARED"
  WP_STORE="$HOME/Library/Application Support/com.apple.wallpaper/Store/Index.plist"
  cap_vm_enabled && WP_STORE=""   # VM: the guest wallpaper is saved/restored by capture-vm.sh, never this Mac's store
  WP_BAK=/tmp/es-wallpaper-Index.plist.bak
  [ -f "$WP_STORE" ] && cp "$WP_STORE" "$WP_BAK"
  read -r OM_W OM_H _ _ < <(swift "$SHARED/display-mode.swift" current 2>/dev/null)
  DND_ENABLED=""
  ORIG_DOCK=$(osascript -e 'tell application "System Events" to get autohide of dock preferences' 2>/dev/null)
  ORIG_WIDG=$(defaults read com.apple.WindowManager StandardHideWidgets 2>/dev/null || echo __M__)
  ORIG_ICON=$(defaults read com.apple.finder CreateDesktop 2>/dev/null || echo __M__)
  # System appearance: __M__ marker means "key absent" → light (the default), so
  # the restore deletes the key; otherwise it's "Dark" and we re-write it.
  ORIG_APPEARANCE=$(defaults read -g AppleInterfaceStyle 2>/dev/null || echo __M__)
  # Menu-bar chrome must match the listing's language: Finder (the frontmost
  # app while the menu-bar app is background-only) is relaunched per locale,
  # and the clock goes analog so no English date text shows. Both restored.
  ORIG_FINDER_LANGS=$(defaults read com.apple.finder AppleLanguages 2>/dev/null | tr -d ' \n()"' || true)
  [ -n "$ORIG_FINDER_LANGS" ] || ORIG_FINDER_LANGS=__M__
  ORIG_CLOCK_ANALOG=$(defaults read com.apple.menuextra.clock IsAnalog 2>/dev/null || echo __M__)
  HIDDEN_APPS=$(osascript -e 'tell application "System Events" to get name of (every process whose background only is false and name is not "EnterSpace" and name is not "Enter Space" and name is not "Finder")' 2>/dev/null)

  # ── notification-banner sweep (keep banners out of frame) ──────────────────
  banner_count() {
    local n
    n=$(osascript -e 'tell application "System Events" to tell process "NotificationCenter" to count (windows whose subrole is "AXNotificationCenterBanner" or subrole is "AXNotificationCenterAlert")' 2>/dev/null)
    case "$n" in (''|*[!0-9]*) echo 0 ;; (*) echo "$n" ;; esac
  }
  # System modal alerts (UserNotificationCenter — e.g. Finder's "There was a
  # problem connecting to the server" after our killall Finder makes it retry
  # a network share) photobomb window captures. Dismiss any before capture.
  close_system_alerts() {
    osascript 2>/dev/null <<'EOS'
tell application "System Events"
  if exists process "UserNotificationCenter" then
    tell process "UserNotificationCenter"
      repeat with w in windows
        try
          click (first button of w whose name is "OK" or name is "Cancel" or name is "Close")
        end try
      end repeat
    end tell
  end if
end tell
EOS
    return 0
  }

  close_banners() {
    local tries=0
    while [ "$(banner_count)" -gt 0 ]; do
      if [ $tries -ge 5 ]; then
        echo "  ⚠ stubborn notification banner — restarting NotificationCenter"
        killall NotificationCenter 2>/dev/null; sleep 3; return 0
      fi
      osascript 2>/dev/null <<'EOS'
tell application "System Events" to tell process "NotificationCenter"
  repeat with w in (windows whose subrole is "AXNotificationCenterBanner" or subrole is "AXNotificationCenterAlert")
    try
      perform (first action of w whose description is "Close" or description is "Clear All")
    on error
      try
        perform (first action of (first group of w) whose description is "Close" or description is "Clear All")
      end try
    end try
  end repeat
end tell
EOS
      sleep 1; tries=$((tries+1))
    done
  }

  # ── restore trap: undo EVERY change, even on failure ───────────────────────
  # Runs on EXIT/INT/TERM. Every variable here is guarded with `${VAR:-}` so a
  # crash before any given save-state line still leaves the trap able to run to
  # completion (under `set -u`, an unguarded reference would abort it mid-way and
  # the display would stay stuck at 16:10).
  restore_mac() {
    echo "  • restoring desktop…"
    [ -n "${DND_ENABLED:-}" ] && shortcuts run "DND Off" >/dev/null 2>&1
    if [ -n "${WP_BAK:-}" ] && [ -f "${WP_BAK:-}" ] && [ -n "${WP_STORE:-}" ]; then cp "$WP_BAK" "$WP_STORE" 2>/dev/null; killall WallpaperAgent 2>/dev/null; fi
    osascript -e "tell application \"System Events\" to set autohide of dock preferences to ${ORIG_DOCK:-false}" 2>/dev/null
    [ "${ORIG_WIDG:-__M__}" = __M__ ] && defaults delete com.apple.WindowManager StandardHideWidgets 2>/dev/null || defaults write com.apple.WindowManager StandardHideWidgets -int "${ORIG_WIDG}" 2>/dev/null
    [ "${ORIG_ICON:-__M__}" = __M__ ] && defaults delete com.apple.finder CreateDesktop 2>/dev/null || defaults write com.apple.finder CreateDesktop -int "${ORIG_ICON}" 2>/dev/null
    # Restore the user's system appearance exactly: absent key (__M__) → light
    # (delete the key); "Dark" → re-write it.
    if [ "${ORIG_APPEARANCE:-__M__}" = __M__ ]; then
      defaults delete -g AppleInterfaceStyle 2>/dev/null || true
    else
      defaults write -g AppleInterfaceStyle -string "${ORIG_APPEARANCE}" 2>/dev/null
    fi
    defaults delete com.apple.dock autohide 2>/dev/null || true
    if [ "${ORIG_FINDER_LANGS:-__M__}" = __M__ ]; then
      defaults delete com.apple.finder AppleLanguages 2>/dev/null || true
    else
      # shellcheck disable=SC2086
      defaults write com.apple.finder AppleLanguages -array $(echo "$ORIG_FINDER_LANGS" | tr ',' ' ') 2>/dev/null
    fi
    if [ "${ORIG_CLOCK_ANALOG:-__M__}" = __M__ ]; then
      defaults delete com.apple.menuextra.clock IsAnalog 2>/dev/null || true
    else
      defaults write com.apple.menuextra.clock IsAnalog -int "${ORIG_CLOCK_ANALOG}" 2>/dev/null
    fi
    killall ControlCenter 2>/dev/null
    killall WindowManager Finder Dock 2>/dev/null
    [ -n "${OM_W:-}" ] && [ -n "${SHARED_DIR:-}" ] && swift "$SHARED_DIR/display-mode.swift" set "$OM_W" "$OM_H" >/dev/null 2>&1
    [ -n "${WEATHER_WAS:-}" ] && open -a WeatherMenu 2>/dev/null
    if [ "${TM_EXTRA_WAS:-0}" -gt 0 ]; then
      defaults write com.apple.systemuiserver menuExtras -array-add "/System/Library/CoreServices/Menu Extras/TimeMachine.menu" 2>/dev/null
      killall SystemUIServer 2>/dev/null
    fi
    [ -n "${BLIP_WAS:-}" ] && open -a Blip 2>/dev/null
    local A app
    IFS=',' read -ra A <<< "${HIDDEN_APPS:-}"
    for app in ${A[@]+"${A[@]}"}; do app="${app## }"; app="${app%% }"; [ -n "$app" ] && osascript -e "tell application \"System Events\" to set visible of process \"$app\" to true" 2>/dev/null; done
    # Kill the screenshot instance, then relaunch the user's real menu-bar app
    # if we quit it for the capture.
    pkill -f "es-shots-dd-mac/Build/Products/Debug/Enter Space.app/Contents/MacOS/EnterSpace" 2>/dev/null
    [ -n "${ES_REAL_APP:-}" ] && open -g "$ES_REAL_APP" 2>/dev/null
    [ -n "${CAFF_PID:-}" ] && kill "$CAFF_PID" 2>/dev/null
    mute_off
  }
  trap restore_mac EXIT INT TERM
  ES_REAL_APP=""

  mute_on

  # Keep the display AWAKE for the whole capture — a slept/locked display makes
  # `screencapture` return an all-black frame (and `-l<id>` "could not create
  # image from window"). caffeinate -d prevents display sleep; -u asserts user
  # activity to wake it now. Killed in restore_mac.
  caffeinate -d -i -u -t 1200 >/dev/null 2>&1 &
  CAFF_PID=$!
  caffeinate -u -t 3 >/dev/null 2>&1 || true   # wake the panel right now
  sleep 1

  # ── clean desktop ──────────────────────────────────────────────────────────
  if shortcuts list 2>/dev/null | grep -qix "DND On" && shortcuts list 2>/dev/null | grep -qix "DND Off"; then
    echo "  • Do Not Disturb on (Shortcuts)"
    shortcuts run "DND On" >/dev/null 2>&1 && DND_ENABLED=1
  else
    echo "  • no 'DND On'/'DND Off' Shortcuts — relying on the banner sweep"
  fi
  swift "$SHARED/gen-gradient.swift" "$WALL" 4096 3072 06b6d4 8b5cf6 ec4899 >/dev/null
  # EVERY desktop: with multiple monitors "desktop 1" is not necessarily the
  # display screencapture grabs — the gradient must be on all of them (the
  # wallpaper-store restore reverts all of them too).
  if cap_vm_enabled; then cap_vm_sh "$_CVM_GQA/tools/vmprep" wallpaper set "$WALL" >/dev/null 2>&1
  else osascript -e "tell application \"System Events\" to set picture of every desktop to \"$WALL\"" 2>/dev/null; fi
  osascript -e 'tell application "System Events" to set autohide of dock preferences to true' 2>/dev/null
  defaults write com.apple.WindowManager StandardHideWidgets -bool true 2>/dev/null
  # Guest: the widget default only takes effect after Dock/Finder/WindowManager restart (recipe from qa-vm/capture-screenshots.sh).
  if cap_vm_enabled; then
    defaults write com.apple.WindowManager EnableStandardClickToShowDesktop -bool false 2>/dev/null
    killall Dock Finder WindowManager 2>/dev/null; sleep 4
  fi
  defaults write com.apple.finder CreateDesktop -bool false 2>/dev/null
  defaults write com.apple.menuextra.clock IsAnalog -bool true 2>/dev/null
  killall ControlCenter 2>/dev/null
  defaults write com.apple.finder AppleLanguages -array en 2>/dev/null
  killall WindowManager Finder 2>/dev/null
  WEATHER_WAS=$(pgrep -x WeatherMenu 2>/dev/null && echo 1)
  osascript -e 'quit app "WeatherMenu"' 2>/dev/null; pkill -x WeatherMenu 2>/dev/null
  # Menu-bar hygiene (owner feedback): no Time Machine icon, no Blip stats in
  # the captured menu bar. The TM icon is a LEGACY SystemUIServer menu extra
  # (com.apple.systemuiserver menuExtras array), NOT a ControlCenter item.
  # Both saved + restored by restore_mac.
  TM_EXTRA_WAS=$(defaults read com.apple.systemuiserver menuExtras 2>/dev/null | grep -c "TimeMachine.menu" || true)
  if [ "${TM_EXTRA_WAS:-0}" -gt 0 ]; then
    defaults delete com.apple.systemuiserver menuExtras 2>/dev/null
    killall SystemUIServer 2>/dev/null
  fi
  BLIP_WAS=$(pgrep -x Blip >/dev/null 2>&1 && echo 1)
  osascript -e 'quit app "Blip"' 2>/dev/null; pkill -x Blip 2>/dev/null
  sleep 1
  # 16:10 capture mode (biggest available first; the list shifts with OS/displays).
  local CAP_MODE="" MODE
  for MODE in "1440 900" "1280 800" "1024 640"; do
    # shellcheck disable=SC2086
    if swift "$SHARED/display-mode.swift" set $MODE >/dev/null 2>&1; then CAP_MODE=$MODE; break; fi
  done
  if [ -n "$CAP_MODE" ]; then echo "  • display mode: $CAP_MODE (16:10)"; else
    echo "  ⚠ no 16:10 display mode available — capturing at current resolution"
  fi
  sleep 2
  defaults write com.apple.dock autohide -bool true 2>/dev/null; killall Dock 2>/dev/null  # res change re-shows Dock
  # A display-mode change also brings the desktop widgets back in the guest: restart them again now.
  if cap_vm_enabled; then killall WindowManager Finder 2>/dev/null; sleep 4; fi
  sleep 2

  # The user's real /Applications/Enter Space.app may be running with its own
  # MenuBarExtra popover open — if it lingers it photobombs the capture as a
  # second popover. Quit ALL instances up front and wait for them to die, so the
  # only menu-bar icon + popover in the frame is our screenshot instance. The
  # real app is relaunched by the restore trap (see ES_REAL_APP).
  ES_REAL_APP=""
  [ -d "/Applications/Enter Space.app" ] && pgrep -f "/Applications/Enter Space.app/Contents/MacOS/EnterSpace" >/dev/null 2>&1 && ES_REAL_APP="/Applications/Enter Space.app"
  osascript -e 'tell application "Enter Space" to quit' >/dev/null 2>&1 || true
  pkill -f "Enter Space.app/Contents/MacOS/EnterSpace" 2>/dev/null || true
  for _ in 1 2 3 4 5 6 7 8; do
    pgrep -f "Enter Space.app/Contents/MacOS/EnterSpace" >/dev/null 2>&1 || break
    sleep 1
  done

  # ── per-scene capture ──────────────────────────────────────────────────────
  # Set the macOS system appearance, then bounce the app so its popover (and any
  # feature sheet inside it) re-renders in that appearance. Idempotent: only
  # restarts the app if the appearance actually changed.
  local CUR_APPR=""
  set_mac_appearance() {
    local want="$1"
    [ "$want" = "$CUR_APPR" ] && return 0
    if [ "$want" = "dark" ]; then
      defaults write -g AppleInterfaceStyle -string "Dark" 2>/dev/null
    else
      defaults delete -g AppleInterfaceStyle 2>/dev/null || true
    fi
    CUR_APPR="$want"
    sleep 1   # let the appearance setting propagate before relaunch
  }

  # Resolve the CGWindowID of the app's largest on-screen window. The app's
  # display name (CGWindowOwnerName) is "Enter Space" (CFBundleDisplayName).
  mac_window_id() { swift "$SHARED/mac-window-id.swift" "Enter Space" 2>/dev/null; }

  # Wake the gallery's auto-hiding slideshow controls by jiggling the cursor over
  # the app's frontmost window. MediaStream's MediaGalleryView reveals its
  # controls on .onContinuousHover and re-arms an 8s hide timer; a few synthetic
  # mouse moves at the window center reveal them just before capture. The pointer
  # is NOT imaged by `screencapture -x`, so it leaves no mark in the frame.
  # Portable: cliclick if present, else a CoreGraphics nudge via /usr/bin/python3,
  # else a no-op (the photo still captures, just without controls).
  nudge_cursor_over_app_window() {
    local geo cx cy x y w h
    # System Events position/size are in top-left screen points — same coordinate
    # space cliclick / CGEvent expect for the main display.
    # Resolve by the app's executable name (EnterSpace) regardless of activation
    # policy — in screenshot mode the app starts as an .accessory (background-only)
    # process before it flips to .regular, so we must NOT filter on background-only.
    geo=$(osascript <<'OSA' 2>/dev/null
tell application "System Events"
  repeat with nm in {"EnterSpace", "Enter Space"}
    try
      set p to (first process whose name is (nm as string))
      set p2 to position of window 1 of p
      set s2 to size of window 1 of p
      return ((item 1 of p2) as string) & "," & ((item 2 of p2) as string) & "," & ((item 1 of s2) as string) & "," & ((item 2 of s2) as string)
    end try
  end repeat
end tell
OSA
)
    [ -z "$geo" ] && return 0
    IFS=',' read -r x y w h <<< "$geo"
    cx=$(( x + w / 2 )); cy=$(( y + h / 2 ))
    if cap_vm_enabled; then
      cap_vm_mouse_move "$cx" "$cy"
    elif command -v cliclick >/dev/null 2>&1; then
      cliclick "m:$cx,$cy" "m:$((cx+8)),$((cy+8))" "m:$cx,$cy" >/dev/null 2>&1
    elif command -v /usr/bin/python3 >/dev/null 2>&1; then
      /usr/bin/python3 - "$cx" "$cy" <<'PY' 2>/dev/null
import sys, time
try:
    import Quartz
except Exception:
    sys.exit(0)
x = float(sys.argv[1]); y = float(sys.argv[2])
for dx, dy in [(0, 0), (8, 8), (0, 0), (4, -4), (0, 0)]:
    e = Quartz.CGEventCreateMouseEvent(None, Quartz.kCGEventMouseMoved, (x + dx, y + dy), 0)
    Quartz.CGEventPost(Quartz.kCGHIDEventTap, e)
    time.sleep(0.05)
PY
    fi
    sleep 0.3
  }

  # capture_one <scene> <file> <kind>
  #   popover → full clean-desktop `screencapture -x` (the Storage hero shot)
  #   window  → frameless window capture composited onto the gradient @APP_DESKTOP
  capture_one() {
    local sc="$1" file="$2" kind="$3" A app
    local odir="${4:-$OUT/$key}" loc="${5:-}"
    local -a largs=()
    # shellcheck disable=SC2206
    [ -n "$loc" ] && largs=($(cap_locale_args "$loc"))
    mkdir -p "$odir"
    pkill -f "Enter Space.app/Contents/MacOS/EnterSpace" 2>/dev/null; sleep 1
    # Wipe saved window state so macOS window RESTORATION can't reopen a stray
    # Remote Files window from a prior session — that was bleeding into the
    # Storage popover shot (the screenshot build shares the bundle id with the
    # real app). `-NSQuitAlwaysKeepsWindows NO` belt-and-suspenders the same.
    if cap_vm_enabled; then cap_vm_sh /bin/sh -c 'rm -rf "$HOME/Library/Saved Application State/com.blainemiller.ReSpace.savedState"' 2>/dev/null
    else rm -rf "$HOME/Library/Saved Application State/com.blainemiller.ReSpace.savedState" 2>/dev/null; fi
    # The guest's app has never finished onboarding, so without this every scene opens the Welcome window. A
    # launch argument (NSUserDefaults' argument domain) is used, not `defaults write`: the guest build is sandboxed
    # so an outside write never reaches it, and the run's restore step would undo it anyway. VM mode only.
    local -a vmargs=(); cap_vm_enabled && vmargs=(-HasSeenWelcomeGuide YES)
    "$EXEC" "-$MODE_FLAG" "1" "-$ROUTE_FLAG" "$sc" "-$MEDIA_DIR_FLAG" "$MEDIA_DIR" -NSQuitAlwaysKeepsWindows NO ${vmargs[@]+"${vmargs[@]}"} ${largs[@]+"${largs[@]}"} >/dev/null 2>&1 &
    # Feature windows (gallery/doppel/spaceinspector/timeportal/codeeditor) open
    # a window + auto-present a sheet that decodes demo art / highlights code, so
    # give them a longer settle than the bare Storage popover.
    if [ "$kind" = "window" ]; then sleep 9; else sleep 5; fi
    cap_vm_enabled && sleep 8   # the guest's first launch of each scene is slower
    # Re-hide other apps + close Finder windows (PII) for a deterministic frame.
    IFS=',' read -ra A <<< "$HIDDEN_APPS"
    for app in ${A[@]+"${A[@]}"}; do app="${app## }"; app="${app%% }"; [ -n "$app" ] && osascript -e "tell application \"System Events\" to set visible of process \"$app\" to false" 2>/dev/null; done
    osascript -e 'tell application "Finder" to close every window' 2>/dev/null
    # Bring our app's window forward + on-screen for the capture. The app flips
    # itself to .regular and fronts its window (AppDelegate.openScreenshotWindow),
    # but `open` re-activates it non-blockingly. We deliberately AVOID
    # `tell application … to activate` here — that AppleEvent blocks ~30s with a
    # -1712 timeout for this menu-bar→window app and disrupts capture timing.
    [ "$kind" = "window" ] && open "$BIN" 2>/dev/null
    sleep 2
    close_banners
    # Dismiss the "Enter Space.app would like to access data from other apps"
    # cross-app-data prompt the screenshot build triggers (it shares the App
    # Group with the user's real app). Left up, it centers itself and gets
    # captured instead of the feature window. Click "Don't Allow" (the demo runs
    # entirely on the fictional dataset — no real data needed). Try a couple of
    # times across processes since the prompt can lag the window.
    for _ in 1 2 3; do
      osascript -e 'tell application "System Events"
        repeat with p in (every process whose background only is false)
          try
            repeat with w in (windows of p)
              try
                if exists (button "Don'\''t Allow" of w) then click button "Don'\''t Allow" of w
              end try
            end repeat
          end try
        end repeat
      end tell' 2>/dev/null
      sleep 1
    done

    # Storage popover shot must show ONLY the menu-bar popover on the clean
    # desktop. Close any stray STANDARD app windows (e.g. a restored Remote Files
    # window) across every EnterSpace process — the NSPopover is a floating panel,
    # not an AXStandardWindow, so it survives this and stays in the frame.
    if [ "$kind" = "popover" ]; then
      osascript -e 'tell application "System Events"
        repeat with p in (every process whose name contains "EnterSpace" or name is "Enter Space")
          try
            repeat with w in (windows of p whose subrole is "AXStandardWindow")
              try
                click (first button of w whose subrole is "AXCloseButton")
              end try
            end repeat
          end try
        end repeat
      end tell' 2>/dev/null
      sleep 1
    fi

    # Gallery: the MediaStream slideshow controls (play/pause, prev/next,
    # shuffle, scrubber) auto-hide 8s after the last pointer activity, so by the
    # time the window has settled they're gone and the shot is a bare photo. The
    # controls reveal on pointer movement over the gallery (MediaGalleryView's
    # .onContinuousHover). Nudge the cursor over the window center right before
    # the capture to wake them. `screencapture -x` does NOT image the cursor (no
    # -C), so the pointer never appears in the frame — only the revealed controls
    # do. We do the nudge LAST (after the prompt-dismiss loop, which can take a
    # couple seconds) so the 8s hide timer can't fire before the capture.
    if [ "$sc" = "gallery" ]; then
      nudge_cursor_over_app_window
    fi

    # Capture the whole clean gradient desktop for EVERY scene. For the Storage
    # popover scene that's the menu bar + pinned-open popover. For feature scenes
    # the app flips to .regular and centers its feature window on the main screen
    # (AppDelegate.openScreenshotWindow), so the window sits centered on the
    # gradient — capturing the full desktop is far more robust than resolving the
    # window id (an .accessory→.regular window often isn't capturable by
    # `screencapture -l<id>`: it resolves but images empty). The .monkr frames the
    # full 2880x1800 desktop uniformly for both kinds.
    close_system_alerts
    screencapture -x -D 1 -t png "$odir/$file" 2>/dev/null
    if [ "$(stat -f%z "$odir/$file" 2>/dev/null || echo 0)" -gt 20000 ]; then
      # VM: the guest's 16:10 mode is 1280x800 @2x = 2560x1600 px (an accepted Mac size); keep it native, no upscale.
      cap_vm_enabled || sips -z 1800 2880 "$odir/$file" >/dev/null 2>&1   # 2x -> 2880x1800 (16:10)
      echo "  ✓ ${odir#$OUT/}/$file ($CUR_APPR, $kind)"
      return 0
    fi
    echo "  !! capture failed for scene $sc" >&2
    return 1
  }

  local ok=0 scene sc rest file appr kind
  # LIGHT pass.
  set_mac_appearance light
  for scene in "${MAC_SCENES[@]}"; do
    sc="${scene%%|*}"; rest="${scene#*|}"; file="${rest%%|*}"
    rest="${rest#*|}"; appr="${rest%%|*}"; kind="${rest#*|}"
    es_scene_wanted "$sc" || continue
    [ "${ES_SHOTS_LOCALES_ONLY:-0}" = "1" ] && continue
    capture_one "$sc" "$file" "$kind" && ok=$((ok+1))
  done
  # DARK pass (light/dark mix).
  set_mac_appearance dark
  for scene in "${MAC_SCENES_DARK[@]}"; do
    sc="${scene%%|*}"; rest="${scene#*|}"; file="${rest%%|*}"
    rest="${rest#*|}"; appr="${rest%%|*}"; kind="${rest#*|}"
    es_scene_wanted "$sc" || continue
    [ "${ES_SHOTS_LOCALES_ONLY:-0}" = "1" ] && continue
    capture_one "$sc" "$file" "$kind" && ok=$((ok+1))
  done

  # Localized sets → mac/<locale>/ (every scene: a locale dir is a complete set).
  local LOCALE
  for LOCALE in $(cap_locales); do
    echo "  — locale $LOCALE"
    # Relaunch Finder in this language so the menu bar matches the listing.
    # shellcheck disable=SC2046
    set -- $(cap_locale_args "$LOCALE")
    defaults write com.apple.finder AppleLanguages -array "$(echo "$2" | tr -d '()')" 2>/dev/null
    killall Finder 2>/dev/null; sleep 3
    set_mac_appearance light
    for scene in "${MAC_SCENES[@]}"; do
      sc="${scene%%|*}"; rest="${scene#*|}"; file="${rest%%|*}"
      rest="${rest#*|}"; appr="${rest%%|*}"; kind="${rest#*|}"
      es_scene_wanted "$sc" || continue
      capture_one "$sc" "$file" "$kind" "$OUT/$key/$LOCALE" "$LOCALE" && ok=$((ok+1))
    done
    set_mac_appearance dark
    for scene in "${MAC_SCENES_DARK[@]}"; do
      sc="${scene%%|*}"; rest="${scene#*|}"; file="${rest%%|*}"
      rest="${rest#*|}"; appr="${rest%%|*}"; kind="${rest#*|}"
      es_scene_wanted "$sc" || continue
      capture_one "$sc" "$file" "$kind" "$OUT/$key/$LOCALE" "$LOCALE" && ok=$((ok+1))
    done
  done

  pkill -f "es-shots-dd-mac/Build/Products/Debug/Enter Space.app/Contents/MacOS/EnterSpace" 2>/dev/null
  # restore_mac runs via the trap on return/exit (relaunches the real app).
  if [ "$ok" -eq 0 ]; then
    echo "  !! macOS capture produced no usable shots." >&2
    return 1
  fi
}

# ── Dispatch ──────────────────────────────────────────────────────────────
RC=0
if [ "$ONLY" = "all" ] || [ "$ONLY" = "iphone" ]; then
  capture_sim "$IPHONE" "iphone-6.9" "EnterSpace" "Debug-iphonesimulator" "iOS Simulator" IOS_SCENES || RC=1
fi
if [ "$ONLY" = "all" ] || [ "$ONLY" = "ipad" ]; then
  [ -n "$IPAD" ] || IPAD="$(resolve_device_name "iPad Pro 13-inch (M5)" "iPad Pro 13-inch (M4)" "iPad Pro (12.9-inch) (6th generation)")"
  capture_sim "$IPAD" "ipad-13" "EnterSpace" "Debug-iphonesimulator" "iOS Simulator" IOS_SCENES || RC=1
fi
if [ "$ONLY" = "all" ] || [ "$ONLY" = "tv" ]; then
  [ -n "$APPLETV" ] || APPLETV="$(resolve_device_name "Apple TV 4K (3rd generation)" "Apple TV 4K" "Apple TV")"
  capture_sim "$APPLETV" "appletv" "EnterSpaceTV" "Debug-appletvsimulator" "tvOS Simulator" TV_SCENES || RC=1
fi
if [ "$ONLY" = "all" ] || [ "$ONLY" = "watch" ]; then
  capture_watch || RC=1
fi
if [ "$ONLY" = "all" ] || [ "$ONLY" = "mac" ]; then
  # Best-effort: don't fail the whole run if the mac leg can't capture.
  capture_mac || echo "  (mac leg skipped — see message above)"
fi

echo ""
echo "==> Done. Raw screenshots under: $OUT"
ls -d "$OUT"/*/ 2>/dev/null || true
exit "$RC"
