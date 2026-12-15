# Enter Space / ReSpace — App Store screenshot automation

Goal: capture fictional, PII-free screenshots for the pending **5.4.0** on
**tvOS + iOS + macOS** (all three have an editable version in App Store Connect).

The app renders everything from `RcloneManager`, which fetches over rclone's RC
HTTP API. To avoid exposing real remotes/files/media, screenshot mode serves a
fictional dataset instead of hitting the network. `EnterSpaceScreenshotMode`
(in `EnterSpaceShared/`) holds the dataset, the RC-response synthesizer, and the
thumbnail override. Demo artwork lives in `EnterSpaceShared/DemoMedia/` (12 CC
photos from Lorem Picsum / Unsplash — royalty-free).

## Wiring (3 touch points — remaining work)

1. **Intercept the RC client.** In `EnterSpaceShared/Rclone.swift`, at the top of
   `request<T>(queryString:jsonData:timeout:decodeAs:completion:)` (~line 911):
   ```swift
   if EnterSpaceScreenshotMode.isActive,
      let demo = EnterSpaceScreenshotMode.demoJSONData(for: queryString, jsonData: jsonData) {
       do { completion(try JSONDecoder().decode(T.self, from: demo), nil) }
       catch { completion(nil, error) }
       return
   }
   ```
   Covers `config/dump` (remotes) and `operations/list` (files). Other queries
   return nil → no network call resolves (harmless in screenshot mode). Add the
   same guard to the other `request` overloads if a captured view uses them.

2. **Override thumbnails.** In `EnterSpaceTV/TVMediaItems.swift`
   `TVRemoteFileMediaItem.loadThumbnail(targetSize:)` and `loadImage()` (and the
   iOS/macOS `RemoteFileMediaItem` equivalents), first line:
   ```swift
   if EnterSpaceScreenshotMode.isActive { return EnterSpaceScreenshotMode.demoImage(forPath: path) }
   ```

3. **Bundle the art.** Add `EnterSpaceShared/DemoMedia/` (folder reference, blue)
   to the Copy Bundle Resources of each app target (EnterSpaceTV, the iOS app,
   the macOS app). `demoImage(forPath:)` resolves `DemoMedia/<name>.jpg`.

Also gate any mount-helper-only UI (EnterSpaceMount) behind
`!EnterSpaceScreenshotMode.isActive` if it would otherwise show empty/“connect”
states.

## Scenes (per platform)
- `home` — remotes + favorites overview
- `gallery` — media gallery (demo artwork)
- `files` — remote file browser (folders + files)
- `search` — search results

Launch: `-EnterSpaceScreenshotMode 1 -EnterSpaceScreenshotScene <scene>`.
Route to a scene from `TVContentView`/the iOS/macOS root by selecting the tab /
pushing the path on appear when `isActive`.

## Capture / frame / upload
- **tvOS** (`APP_APPLE_TV`, 1920×1080 or 3840×2160): boot `Apple TV` simulator,
  `xcrun simctl install/launch`, `xcrun simctl io … screenshot`. No device frame
  for tvOS — upload the raw landscape capture (optionally on a subtle gradient).
- **iOS** (`APP_IPHONE_65` + `APP_IPAD_PRO_3GEN_129`): reuse
  `_shared/screenshots/capture-lib.sh` + a `.monkr` (device frames + a
  deterministic gradient via `_shared/screenshots/backgrounds.mjs` seed
  "Enter Space" / "ReSpace").
- **macOS** (`APP_DESKTOP`): real-window capture like Ari
  (`_shared/screenshots/mac-window-id.swift`) framed frameless on the gradient,
  or the menu-bar treatment if it ships as a menu-bar app.
- Upload via `_shared/screenshots/asc-screenshots.mjs --bundle-id
  com.blainemiller.ReSpace --platform {IOS,MAC_OS,TV_OS} --display-type …`.

## Status
- ✅ Pending 5.4.0 confirmed on IOS / MAC_OS / TV_OS.
- ✅ `EnterSpaceScreenshotMode` scaffold + demo dataset + RC synthesizer + thumb override helper.
- ✅ 12 CC demo images in `DemoMedia/`.
- ⬜ Apply the 3 wiring touch points above + scene routing.
- ⬜ Build + capture tvOS, iOS, macOS; frame; upload to each 5.4.0.

## Status update — wiring complete, tvOS blocked on simulator iCloud prompt
Done: RC interception, thumbnail override, demo dataset/art (auto-included via
the EnterSpaceShared synchronized group), and launch-gates so screenshot mode
skips StoreKit (paywall force-unlocked), CloudKit/push, and the rclone server.
The tvOS app builds (`EnterSpaceTV`) and launches with `-EnterSpaceScreenshotMode 1`.

Blocker: the app reads iCloud `NSUbiquitousKeyValueStore` from MANY scattered
helpers; on a **signed-out simulator** any access throws a system
"Sign in to Apple Account" modal over the (loaded) UI. Gated so far:
FavoritesManager (lazy store + init), Rclone.sharedPassword,
RcloneManager.getBookmarkAliasNamesFromiCloud, SharedData.isRemoteHidden,
TVContentView (.task/.onAppear), SubscriptionManager, startServicesIfSubscribed,
TVPushDelegate. ≥1 KVS access still remains.

Cleanest fix: **sign the tvOS/iOS/macOS simulators into an iCloud account** (one
time) — then no prompt and the existing wiring captures cleanly. Alternatively,
keep gating the remaining KVS call sites (grep `NSUbiquitousKeyValueStore.default`)
or add a screenshot-mode swizzle that no-ops the store.

## RESOLVED — tvOS captured ✅
Root cause of the "Sign in to Apple Account" modal was NOT the app: the Apple TV
*simulator itself* was stuck in its Setup Assistant (the prompt showed on the
springboard with no app running). Fix: `xcrun simctl erase <tvSim>` then boot —
it lands on the home screen, and the screenshot build runs cleanly.

Captured + uploaded 3 tvOS shots (APP_APPLE_TV, 3840×2160): remotes grid, media
library (demo art via TVFileCard thumbnail override), file browser. Navigated
the demo data with osascript remote key codes (Down/Right/Select) while the
Simulator was frontmost.

Two extra fixes needed: FavoritesManager must set `isReady = true` in screenshot
mode (else the home spins forever), and TVFileCard.loadThumbnail returns the
bundled demo art in screenshot mode.

Remaining: iOS + macOS use the same EnterSpace target + shared wiring — build
for the iOS sim / macOS, add the equivalent thumbnail override in
MediaGalleryIntegration.swift (RemoteFileMediaItem), erase those sims if they
show the same Setup Assistant, then capture/frame/upload to the 5.4.0 of each.

## RESOLVED — iOS + iPad captured & uploaded ✅
`EnterSpaceScreenshotMode` now lives in `EnterSpaceShared/SharedData.swift`
(moved out of its own file — the EnterSpace target's synchronized group did not
surface a new standalone file, so the iOS build failed `cannot find
EnterSpaceScreenshotMode in scope`). iOS launch-flow gates added:
- `EnterSpaceApp.startServicesIfSubscribed()` returns early in screenshot mode
  (CKContainer.init traps SIGTRAP on a signed-out sim).
- `EnterSpaceApp.init` skips the notification `requestAuthorization`.
- `ContentView`: `showingWelcome` suppressed; **scene routing** via initial
  state — `selectedTab` (remotes/local/settings/help), and `browsingRemoteFiles`
  + `pendingRemotePath` + `pendingAutoOpenFile` deep-link into a remote's file
  list / Photos / the full-screen media gallery.

Note: the notification permission alert is a SpringBoard-level modal — once the
pre-gate (crashed) launch queued it, relaunching the gated build does NOT clear
it. `xcrun simctl erase <sim>` clears it.

Scenes captured (iPhone 17 Pro Max + iPad Pro 13" sims): remotes, files,
gallery (auto-opened media viewer), settings. Framed via
`docs/appstore-screenshots/Enter-Space-{iphone,ipad}.monkr` ("Deep Current"
navy→teal gradient, cloned from Ari's house style) and uploaded to 5.4.0
`APP_IPHONE_65` (1284×2778) + `APP_IPAD_PRO_3GEN_129` (2048×2732), 4 shots each.

## macOS — implemented, BLOCKED on a locked Mac screen ⛔
macOS Enter Space is an `LSUIElement` menu-bar app (`MenuBarExtra`), so it has no
window to capture by default. Added to `AppDelegate.applicationDidFinishLaunching`
(BEFORE the single-instance guard, so it coexists with the user's real running
menu-bar app): in screenshot mode, set `.regular` activation and open a real
`NSWindow` hosting `ContentView` (1180×760), then `return` (skips push/welcome).

Build gotcha: macOS codesign fails with "resource fork, Finder information, or
similar detritus not allowed" (FinderInfo on the `.app`/`.appex`/`.bundle`
dirs — `xattr -c` won't remove it from bundle dirs). Fix: `ditto --norsrc
--noextattr --noacl` to a clean copy, then `codesign --force --deep --sign -`.
See `/tmp/es-mac-build.sh` (build+clean-sign → `/tmp/EnterSpace-clean.app`).

Blocker: macOS real-window capture (`screencapture -l<id>`) needs an UNLOCKED,
rendering display — a locked screen captures pure black (`CGSSessionScreenIsLocked
== 1`). The iOS/tvOS sims don't have this constraint (`simctl io screenshot`
reads the sim framebuffer directly). When the Mac is unlocked, run
`/tmp/es-mac-capture.sh` (guards on lock state) → captures remotes/files/gallery/
settings, frames via `Enter-Space-mac.monkr` (2880×1800, frameless on gradient),
then upload to 5.4.0 `APP_DESKTOP`. The window code is implemented but UNVERIFIED
(couldn't render while locked) — review the framed shots before uploading.

## RESOLVED — macOS captured & uploaded ✅ (6 shots)
The menu-bar `NSWindow(ContentView)` approach was wrong (rendered the iPad-style
ContentView, not the mac app) and the feature views (Space Inspector / Doppel /
Time Portal) won't lay out in a raw `NSWindow`/popover — their `NavigationStack`
needs a real SwiftUI scene. Final approach: a **dedicated windowed screenshot
build**.

- **`EnterSpaceShotsApp`** (`EnterSpaceApp.swift`, under `#if ENTERSPACE_SHOTS`):
  a normal `WindowGroup` app (the real menu-bar `@main` is wrapped in
  `#if !ENTERSPACE_SHOTS`). Its content is `ScreenshotMacFeatureView`, which
  switches `EnterSpaceScreenshotMode.scene` → `DoppelView` / `TimePortalView` /
  `SpaceInspectorView`. Build:
  ```
  xcodebuild … SWIFT_ACTIVE_COMPILATION_CONDITIONS='DEBUG $(inherited) ENTERSPACE_SHOTS' \
    INFOPLIST_KEY_LSUIElement=NO   # see /tmp/es-mac-shots-build.sh
  ```
- **Sign with the real dev identity + entitlements** (NOT ad-hoc). Ad-hoc
  `codesign --deep --sign -` produces a signature whose windows Window Server
  silently refuses to create (the app launches, `init` runs, but **zero
  windows**). Re-signing each appex + the app with the Apple Development identity
  and its `.xcent` (like `/tmp/es-mac-build.sh`) fixes it.
- **`.contentSize` window quirk:** `SpaceInspectorView`'s `List` reports an
  indeterminate ideal height, so a `.windowResizability(.contentSize)` window
  can't size itself and never materializes. Wrap that one case in a fixed
  `.frame(width:1040,height:720)`.
- **Per-view screenshot bypasses** so the windowed feature views populate without
  a real remote: `TimePortalView.startLoad()` injects the fictional snapshots
  directly (skips the async path-detection that otherwise spins on "Resolving
  path…"); Space Inspector + Doppel already had demo stubs.
- **Capture style = match the existing 3** (full-screen on a cleaned Deep Current
  desktop, framed in `macbook-pro-16`): `/tmp/es-mac-feat-capture.sh` (derived
  from `es-mac-capture.sh`) cleans the desktop, sets 1440×900, launches the shots
  app per scene, **activates it** (the WindowGroup window only composites for
  capture when frontmost) and `screencapture -x`.
- **Two capture gotchas:** the display must be **unlocked AND awake** — a slept
  display captures pure black even when `CGSSessionScreenIsLocked == 0` (wake with
  `caffeinate -u -t 2`); and `screencapture -l<id>`/`-R` intermittently fail with
  "could not create image" on these windows, so full-screen `-x` is more reliable.
  Never crop a full-screen capture to a window rect unless the app is frontmost —
  otherwise the crop can expose whatever is behind it (caught a wallpaper-photo
  leak this way).

Final macOS set (2880×1800, `APP_DESKTOP`, 6 shots): welcome, remotes, providers,
**spaceinspector, doppel, timeportal**. Raw + framed stored under
`docs/appstore-screenshots/mac/{raw,}`; `.monkr` re-saved with all six embedded.
