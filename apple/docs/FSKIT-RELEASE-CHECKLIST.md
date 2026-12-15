# FSKit release checklist

For any release that ships app-direct FSKit mounting (macOS 27). Companion to
`docs/FSKIT.md`, which explains *why*; this file is only *what to do*.

## The failure mode this checklist exists to prevent

**If FSKit Mounter is not enabled on the shipping App ID, the feature does not
work and nothing reports an error.** The app signs, uploads, passes review,
installs and launches normally. `FSClient.mountSingleVolume` simply refuses at
runtime, `FSKitDirectMount` classifies that as `.unavailable`, and the app
silently falls back to the helper — which on a customer machine that never
installed the helper means the volume just never appears.

This is the Game Center pattern: a capability missing from the App ID produces a
feature that is quietly inert rather than loudly broken. It cannot be caught by
building, by testing on a machine that has the helper, or by App Review. **It can
only be caught by checking the signature.**

Worse, the fallback is *working as designed* — so logs show an orderly
"app-direct mount unavailable; using helper" line, not an error. Do not treat the
absence of errors as evidence the feature shipped.

---

## 1. Portal — capability on every App ID

Certificates, Identifiers & Profiles → Identifiers. **FSKit Mounter** must be
ticked by hand; Xcode will not do it (`canRequestFromPortal: false`).

| App ID | Needs | Why |
|---|---|---|
| `com.blainemiller.ReSpace` | **FSKit Mounter** | the app calls `mountSingleVolume` |
| `com.blainemiller.ReSpace.FSKit` | **FSKit Module** (+ App Groups) | the mounted module |
| `com.blainemiller.ReSpace.fskittest` | FSKit Mounter | isolated test variant only |

Verified enabled 2026-07-19. **Re-check after any App ID edit** — unrelated
changes in the portal UI have been known to drop capabilities silently.

Do **not** try to confirm this by reading cached iOS/tvOS profiles: the
capability is `supportedSDKs: [MAC_OS]` and can only appear in a macOS profile.
Its absence from an iOS profile means nothing.

## 2. Entitlements in the repo

- [ ] `EnterSpace/EnterSpace.entitlements` contains
      `com.apple.developer.fskit.mount` = `true`, **not** commented out.
- [ ] `EnterSpaceFSKit/EnterSpaceFSKit.entitlements` contains
      `com.apple.developer.fskit.fsmodule`.
- [ ] The key is spelled `…fskit.mount`. `…fskit.fsmount` does not exist and was
      a long-standing guess in this project.

## 3. Build

- [ ] Build with the **release** Xcode (26.x SDK). Xcode 27 beta cannot build
      this app — PLzmaSDK 1.6.1 uses unsafe build flags that Xcode 27's SwiftPM
      rejects at package-resolution time. The 27-only selectors go through an
      `@objc` shim, so the 27 SDK is not needed.
- [ ] Pass **`-allowProvisioningUpdates`**. Without it xcodebuild never contacts
      the portal, falls back to the wildcard `Mac Team Provisioning Profile: *`,
      and emits capability errors that look like portal gaps but are stale-profile
      artifacts.
- [ ] Never ad-hoc sign or set `CODE_SIGNING_ALLOWED=NO` — it strips App Group and
      Keychain access and destroys user syncs.

## 4. Verify the signature — DO NOT SKIP

This is the only step that actually catches the silent misconfiguration.

```sh
APP=/path/to/EnterSpace.app

# 1. entitlement present in the signature
codesign -d --entitlements - "$APP" 2>/dev/null | grep -A1 fskit.mount

# 2. entitlement present in the embedded profile
security cms -D -i "$APP/Contents/embedded.provisionprofile" | grep -A1 fskit.mount

# 3. module carries the module entitlement (note: Contents/Extensions, not PlugIns)
codesign -d --entitlements - "$APP/Contents/Extensions/EnterSpaceFSKit.appex" \
  2>/dev/null | grep fskit
```

All three must print. Known-good output:

```
com.apple.developer.fskit.mount     true      # app signature
<key>com.apple.developer.fskit.mount</key>    # embedded profile
<true/>
com.apple.developer.fskit.fsmodule            # module
```

- [ ] Also confirm the embedded profile's `CreationDate` is recent. A profile
      predating the portal change cannot contain the capability regardless of
      what the portal now says.

## 5. Functional check on macOS 27

- [ ] Enable the module: System Settings → General → Login Items & Extensions →
      **File System Extensions** → turn on **EnterSpaceFSKit**.
- [ ] Set a remote to **Finder Integration → FSKit (POSIX)**.
- [ ] Confirm a real mount, and confirm it is the *direct* route, not the helper:

```sh
mount | grep fskit
# want: enterspace:bridge on /Volumes/Enter Space (EnterSpaceFSKit, ..., fskit)
```

- [ ] Check the log line distinguishes the routes:
      `[FSKit] app-direct mount succeeded at …` (good) vs
      `[FSKit] app-direct mount unavailable (…); using helper` (**investigate —
      this is what a missing capability looks like**).
- [ ] Negative test: switch the module **off** in System Settings, flip a remote
      to FSKit, and confirm the user gets the alert with an **Open System
      Settings** button — not silence.

## 6. macOS 26 regression check

The helper route must be untouched.

- [ ] On macOS 26, mounting still works through `EnterSpaceMount`.
- [ ] The helper still handles NetFS / WebDAV / FTP mounts and `/etc/hosts`
      friendly hostnames. **The helper is not retired in this release.**

## 7. Release notes — what to tell users

Users cannot use this feature without taking an action macOS gives them no
prompt for. Say so explicitly:

> **Finder volumes on macOS 27.** Remotes set to "FSKit (POSIX)" now mount as
> real volumes under `/Volumes`, reachable from Terminal and every app — with no
> helper app required. macOS requires you to switch the extension on once:
> **System Settings → General → Login Items & Extensions → File System
> Extensions → EnterSpaceFSKit**. Enter Space will prompt you and can open the
> right settings pane for you. On macOS 26 nothing changes — mounting continues
> to use the Enter Space Mount helper.

- [ ] Mention the System Settings step. Every support ticket for this feature
      will otherwise be this step.
- [ ] Do **not** describe the helper as deprecated or removed.

## 8. Known cosmetic gaps (decide before GM)

Not blockers, but user-visible:

- `EnterSpaceFSKit/Info.plist` still carries placeholder names —
  `FSShortName = "EnterSpaceFSKitshortname"`, `FSName = "EnterSpaceFSKitName"`.
- The System Settings row reads **EnterSpaceFSKit**, not "Enter Space".

Changing `FSShortName` must happen in lockstep with
`FSKitMountManager.fsShortName`, and renaming any of these risks re-registration
and a fresh consent prompt for existing users. See `docs/FSKIT.md` §6 on the
FSShortName collision before touching them.
