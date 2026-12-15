# EnterSpaceFSKit — native FSKit volume backed by rclone VFS (macOS)

Surfaces an Enter Space remote as a real POSIX volume backed **directly** by
rclone's in-process VFS — no NetFS/NFS protocol layer. Opt-in per remote via the
storage row's **Finder Integration → FSKit (POSIX) / Both** menu (default is File
Provider).

## How it fits together

```
Finder / POSIX syscalls
        │  (XPC)
        ▼
EnterSpaceFSKit.appex  ──TCP (4-byte len + JSON)──►  vfsbridge  ──►  rclone VFS
  (this target)                                      (in the MAIN APP, one rclone
  FSUnaryFileSystem +                                 instance — RcloneStartVFSBridge)
  FSVolume.Operations
  + BridgeClient

mount (macOS 27+):  app → FSClient.mountSingleVolume(...) → /Volumes/<name>
mount (macOS ≤ 26): sandboxed app → EnterSpaceMount helper → `mount -F -t <fsName> <addr> <mountpoint>`
```

**Mounting has two routes.** macOS 27 added
`FSClient.mountSingleVolume(resource:bundleID:options:)`, which lets the app
mount its own module directly — no helper — with the system placing the volume
under `/Volumes/`. It requires the `com.apple.developer.fskit.mount` entitlement,
which **is** provisionable (portal capability **FSKit Mounter** / `FSKIT_MOUNTER`)
and **is enabled** on the production App ID. `FSKitDirectMount` uses it on
macOS 27 and falls back to the helper everywhere else. See `docs/FSKIT.md`.

> Earlier revisions of this file said the entitlement was "not provisionable
> yet". That was wrong — the capability was searched for under the wrong name
> (`FSKIT_MOUNT` rather than `FSKIT_MOUNTER`). Corrected 2026-07-19.

**The helper is not going away in this release.** macOS 26 has no mount API at
all, and the helper additionally owns NetFS/WebDAV/FTP mounting and the
`/etc/hosts` friendly-hostname feature, neither of which FSKit covers.

**Route selection is a capability probe, not a version check.** `FSKitDirectMount`
asks `FSClient.shared.responds(to:)` for the macOS 27 selector rather than testing
`#available(macOS 27)`. That is the honest question — "does this system's FSKit
implement app-direct mounting?" — and it stays correct if Apple back-deploys.
Every non-success outcome (no selector, entitlement denied, module disabled,
consent declined, mount error) falls through to the helper rather than failing.

## The consent gate — the thing most likely to confuse a user

An FSKit module does nothing until the user enables it in
**System Settings → General → Login Items & Extensions → File System
Extensions** (row: **EnterSpaceFSKit**). There is no CLI equivalent, and no API
to request it programmatically.

When the module is disabled, *both* mount routes fail with useless errors —
`mount: Unable to invoke task` from the helper, and an equally opaque error from
`mountSingleVolume`. Neither is showable to a user. So the app asks FSKit
directly instead of inferring it:

```swift
FSKitDirectMount.moduleState()   // .enabled / .installedButDisabled / .notInstalled / .unknown
```

built on `FSClient.fetchInstalledExtensions` + `FSModuleIdentity.isEnabled`, both
of which are macOS 15.4+ API — so this diagnosis works on macOS 26 too, where the
helper does the mounting. The result is surfaced as an actionable alert with an
**Open System Settings** button. See `docs/FSKIT.md` §5.6.1.

## Mount points and TCC

TCC-protected directories (`~/Downloads`, `~/Documents`, `~/Desktop`) **cannot**
be mount points: `mount -F` gets all the way through resource loading and volume
activation, then fails the final step with a bare `Operation not permitted` that
names neither TCC nor the directory.

Neither route lets the user pick a mount point, so this cannot currently occur —
the direct route uses `/Volumes` (system-chosen) and the helper uses
`~/Library/Application Support/Enter Space/Mounts`. If a configurable mount point
is ever added, validate it with `FSKitMountManager.isTCCProtectedMountPoint`
first.

- The bridge (`rclone-fork/librclone/vfsbridge`) runs **inside the main app** and is
  started by `FSKitMountManager` via `RcloneStartVFSBridge`. The built
  `Rclone.xcframework` **already exports** `RcloneStartVFSBridge`/`RcloneStopVFSBridge`
  (verified) — **no xcframework rebuild needed**.
- This extension is a **thin TCP client**. It does **not** link `Rclone.xcframework`.
  Its only dependencies are the `FSKit` framework and `BridgeClient.swift`.
- The main app publishes the live bridge address to the App Group key
  `fskitBridgeAddr`; `BridgeClient.currentAddress()` reads it.
- On macOS ≤ 26 a sandboxed app can't call `mount(2)`, so the unsandboxed
  `EnterSpaceMount` helper runs `mount -F` (action `mount-fskit`).
- `FSShortName` in `Info.plist` must match `FSKitMountManager.fsShortName` and the
  helper's `-t` argument. It is currently the template placeholder
  **`EnterSpaceFSKitshortname`** (not `enterspace`, as an earlier draft of this
  file claimed). Renaming it means changing all three in lockstep.

## Files in this folder (ready to add to a new target)

- `BridgeClient.swift` — TCP client speaking the bridge protocol. **Correct & testable**
  against a running `RcloneStartVFSBridge` (no FSKit dependency).
- `EnterSpaceFSKitExtension.swift` — `FSUnaryFileSystem` + `FSVolume.Operations` +
  `ReadWriteOperations`, mapping each op to `BridgeClient`. **Skeleton — confirm FSKit
  SDK signatures** (see the ⚠️ banner in the file; the FSKit Swift API shifted across
  15.4 → 26 SDKs).
- `Info.plist` — FSModule registration (`FSShortName=enterspace`, principal class
  `EnterSpaceFileSystem`, `NSExtensionPointIdentifier=com.apple.fskit.fsmodule`).
- `EnterSpaceFSKit.entitlements` — restricted `com.apple.developer.fskit.fsmodule`,
  sandbox, `network.client`, App Group, keychain group.

## ⚠️ Hard gate — must be done in Xcode + the Developer portal

`com.apple.developer.fskit.fsmodule` is a **restricted** entitlement. Xcode automatic
signing cannot provision it (same wall as the Share Extension and the SCA-client
capability). Do this once:

1. **Developer portal**
   - Register an App ID for the extension, e.g. `com.blainemiller.ReSpace.FSKit`.
   - Enable the **FSKit Module** (FSKit) capability and **App Groups**
     (`group.com.blainemiller.ReSpace`) on it.
   - Create/download a provisioning profile for that App ID.

2. **Xcode — new target**
   - File ▸ New ▸ Target ▸ **FSKit File System Extension** (macOS). Name it
     `EnterSpaceFSKit`, bundle id `com.blainemiller.ReSpace.FSKit`.
   - Point the target's folder at **this** directory so the synchronized group picks up
     these sources (the project uses `PBXFileSystemSynchronizedRootGroup` — files in the
     folder auto-compile). Delete any boilerplate Xcode generated elsewhere.
   - Set **Info.plist** and **Code Signing Entitlements** to the files here.
   - Link `FSKit.framework`. Do **not** link `Rclone.xcframework`.
   - Embed the extension into the macOS app target (Embed App Extensions).
   - `MACOSX_DEPLOYMENT_TARGET = 26.0` (matches the app).

3. **Build & confirm signatures** — fix any FSKit API mismatches the compiler flags in
   `EnterSpaceFSKitExtension.swift` against the SDK on your machine.

## Testing (on a signed on-device build)

1. Launch the app; toggle a remote's **Finder Integration → FSKit (POSIX)**.
2. The app starts the bridge and asks the helper to mount under
   `~/Library/Application Support/Enter Space/Mounts/Enter Space`.
3. Verify: `mount | grep enterspace`, then `ls`/`cat`/`cp`/`mv`/`rm` in the volume.
4. Throughput vs the NFS/NetFS path: time a large-file read/write to validate the perf
   hypothesis (the win is skipping the NFS kernel client; data flows app-VFS → loopback).
5. Logs: `log stream --predicate 'subsystem == "com.blainemiller.ReSpace.FSKit"'` and the
   helper log; the bridge logs via rclone (`fs.Infof` "VFS bridge: …").

## Known limitations / follow-ups (tracked in the plan)

- **Aggregate volume (v1):** one "Enter Space" volume lists all FSKit-enabled remotes as
  top-level folders (the bridge's multi-VFS root). Toggling the set restarts the bridge
  and remounts (disruptive to an open volume). Graceful per-remote add/remove needs a
  `RemoveRemote` gomobile export.
- **Multi-VFS write routing:** in aggregate mode `vfsbridge` `doCreate/doRemove/doRename`
  use `getFirstVFS()` — correct for a single remote, wrong across multiple. Route by the
  parent node's owning VFS before relying on aggregate writes. (Single-remote FSKit is
  unaffected.)
- **VFS cache sharing:** the bridge VFS uses `vfs_cache_mode=full`; if the *same* remote is
  also being `serve`d with full cache in the same process, both share rclone's global cache
  dir. Avoid serving + FSKit-mounting one remote with full cache simultaneously until a
  distinct cache location is wired.
- **fsmount:** migrate mounting from the helper's `mount -F` to the sandboxed `fsmount`
  API to retire the helper for this path.
