# EnterSpaceMount Helper

Standalone macOS helper app for Enter Space. Mounts rclone serves as local
filesystem volumes — WebDAV/FTP via `NetFSMountURLSync` (Finder sidebar
volumes under `/Volumes/`), and NFS via direct `mount_nfs` invocation
(user-space mount points under `~/Library/Application Support/Enter Space/Mounts/`).

## Scope — what the helper is (and is not) for

The helper exists for the **Serve** feature, which is optional: a running
WebDAV/FTP serve mounted through NetFS, or an NFS serve through `mount_nfs`.
Neither is an FSKit module, so no sandboxed-app API covers them on any macOS.

It is **not** used for Enter Space's FSKit volume on macOS 27. There the app
mounts its own file system extension through `FSClient.mountSingleVolume`
and never launches, pings, or falls back to the helper for that volume. On
macOS 26 and earlier the helper's `mount-fskit` action (`mount -F`) is still
the route, because there is no mount API a sandboxed app may call. The
decision lives in `EnterSpaceShared/ESMountRoute.swift`.

## How it works

### WebDAV / FTP

1. Enter Space starts a WebDAV/FTP serve on a random localhost port.
2. Enter Space sends a TOTP-encrypted `mount` request to this helper on a
   dynamically-assigned localhost port (see `helper.port` file).
3. The helper calls `NetFSMountURLSync` (which requires an unsandboxed process)
   to mount the share as a Finder volume.
4. The mounted volume appears in the Finder sidebar under `/Volumes/`.

### NFS

1. Enter Space starts an NFSv3 serve on a random loopback port with
   `vfs_cache_mode=full` and `nfs_cache_type=disk` (stable handles across
   serve restarts).
2. Enter Space sends a TOTP-encrypted `mount-nfs` request with `{port, name}`.
3. The helper shells out to `/sbin/mount_nfs` (setuid root → no password
   prompt) with the macOS-required flag set:

   ```
   vers=3,tcp,port=N,mountport=N,nolocks,locallocks,noresvport,soft,
   rsize=1048576,wsize=1048576,readahead=128,intr
   ```

4. Mount point lives at `~/Library/Application Support/Enter Space/Mounts/<name>`.
   Chosen over `/Volumes/` because:
   - No privileges needed for mkdir
   - `~/Library/` is excluded from Spotlight + Time Machine by default
   - No `/Volumes/` UI baggage (Finder sidebar auto-adds, "Eject" affordances)

## Building

### Quick build (for testing)

```bash
swift build -c release
# Binary at .build/release/EnterSpaceMount (~1.5 MB)
```

### Full signed + notarized DMG

**One-time setup** — store your notarization credentials in the Keychain:

```bash
xcrun notarytool store-credentials "EnterSpaceMount" \
  --apple-id "you@example.com" \
  --team-id "8ZVSPZYSVF" \
  --password "xxxx-xxxx-xxxx-xxxx"
```

The password is an app-specific password from appleid.apple.com (not your
Apple ID password). You only do this once — the credentials are stored in
your login Keychain.

**Build the DMG:**

```bash
./build-dmg.sh
```

That's it. The script auto-detects your Developer ID signing identity from the
Keychain and uses the stored notarization profile. No env vars needed.

Output: `dist/helper.dmg`

**Options:**

```bash
./build-dmg.sh --skip-notarize   # build + sign only (faster for testing)
ARCH=arm64 ./build-dmg.sh        # single-arch build (default: universal)
```

### Upload to portfolio

```bash
cp dist/helper.dmg /path/to/blaineam.github.io/apps/enter-space/helper.dmg
cd /path/to/blaineam.github.io && git add -A && git commit -m "Update helper" && git push
```

## Why not Xcode Cloud?

Xcode Cloud builds targets within the main `.xcodeproj` for App Store
distribution. This helper is:

- **Unsandboxed** (required for `NetFSMountURLSync`)
- **Signed with Developer ID** (not App Store)
- **Distributed as a DMG** (not via TestFlight/App Store)

So it must be built locally or via GitHub Actions.

## Size

The release binary is ~1.5 MB. The signed DMG is well under 5 MB.
