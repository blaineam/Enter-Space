# Phase 2 — Windows

**Goal:** Enter Space on Windows 10 1809+ with **both** filesystem integrations
— cfapi placeholders in Explorer and a WinFsp drive letter — on **arm64 and
amd64** as equal first-class targets.

**Precondition for the whole phase:** `CORE-07`. Do not start before it.

**Creates:** `windows/`

---

## Architecture

```
┌────────────────────────────────────────────────┐
│  Tauri 2 shell  (WebView2 UI + Rust host)      │
│  links enterspace-core directly (no UniFFI)    │
└──────────────┬─────────────────────────────────┘
               │  local IPC (named pipe)
┌──────────────┴─────────────────────────────────┐
│  EnterSpace.SyncService  (separate process)    │
│  cfapi sync engine · WinFsp mount lifecycle    │
└──────────────┬─────────────────────────────────┘
               │
┌──────────────┴─────────────────────────────────┐
│  rclone + librclone/vfsbridge  (Go)            │
└────────────────────────────────────────────────┘
```

The sync service is a **separate process** on purpose. cfapi hydration callbacks
must be answered promptly and cannot be blocked by UI work, and a UI crash must
not take the user's Explorer integration down with it. The shell extension
(`WIN-08`) is a third component — an in-process DLL loaded by Explorer itself,
which is exactly why it must stay tiny.

---

## `WIN-01` — Toolchain, arch matrix, CI

**Steps**

1. Establish the build host story. Cross-compiling MSVC targets from macOS is
   not practical; you need a Windows machine or CI runner. Decide now: a
   Windows ARM device, a VM, or GitHub-hosted runners with cross-arch builds.
2. Install: Visual Studio Build Tools (MSVC, both arches, plus the Windows SDK),
   Rust with `aarch64-pc-windows-msvc` and `x86_64-pc-windows-msvc`, Go, Node,
   WinFsp SDK.
3. Set up CI that builds **both arches on every commit**. Do not let arm64 be
   the arch you check occasionally — it will silently break.
4. Record in this file which SDK version the cfapi work targets.

**Done when**

```powershell
rustup target list --installed | Select-String "windows-msvc"   # both present
cargo check --target aarch64-pc-windows-msvc
cargo check --target x86_64-pc-windows-msvc
```

- CI produces artifacts for both arches from a clean checkout.

---

## `WIN-02` — Core on Windows

**Preconditions:** `WIN-01`, `CORE-07`

**Steps**

1. Build `enterspace-core` for both MSVC targets.
2. Implement the platform traits `core/README.md` lists:
   - **keystore** → Windows Credential Manager / DPAPI
   - **HTTP** → whatever the Tauri host uses
   - **blob storage**, **clock**
3. Run the core's full test suite on Windows, both arches. Do not assume it
   passes because it passed on macOS — path handling and endianness assumptions
   surface here.

**Done when**

```powershell
cargo test -p enterspace-core --target x86_64-pc-windows-msvc
cargo test -p enterspace-core --target aarch64-pc-windows-msvc
```

- Every trait in `core/README.md` has a Windows implementation with tests.

**Traps:** Windows path rules differ from every remote backend — `\` vs `/`,
drive letters, `MAX_PATH` unless long paths are enabled, and reserved names
(`CON`, `PRN`, `AUX`, `NUL`, `COM1`…) that are perfectly legal filenames on a
remote. Decide the escaping scheme here, once, and test round-tripping.

---

## `WIN-03` — rclone and vfsbridge as a Windows library

**Preconditions:** `WIN-01`

**Steps**

1. Build `rclone-fork` for `windows/arm64` and `windows/amd64`.
2. Choose the binding: `librclone` as a DLL via cgo, or spawn rclone with the RC
   HTTP server and talk over localhost. **Prefer the RC HTTP server for v1** —
   it's the transport Enter Space already exercises, and it avoids cgo
   cross-arch pain on day one. Revisit if latency demands it.
3. Expose `vfsbridge` to the sync service. This is the same bridge FSKit uses;
   `WIN-06` and `WIN-07` both sit on it.
4. If you use the in-process bridge later, remember the config password comes
   from the **third argument** of `RcloneLoadConfig`, not from the environment.

**Done when**

- A test harness lists a real remote through the bridge on both arches.
- Read-ahead behaves as it does on macOS, measured on a large file.

---

## `WIN-04` — Tauri shell, browsing MVP

**Preconditions:** `WIN-02`, `WIN-03`

**Steps**

1. Scaffold a Tauri 2 app at `windows/`.
2. Link `enterspace-core` directly into the Tauri Rust host — no UniFFI on this
   platform.
3. Build the minimum usable app: remote list, browse, download, upload, delete,
   rename, transfer progress.
4. Add remotes by driving rclone's config flow, including OAuth via a loopback
   redirect.
5. Local `rclone.conf` only. **No cross-platform config sync in this task** —
   that's opt-in and comes later.

**Done when**

- Add an S3 and an SFTP remote, browse both, transfer files in both directions,
  on both arches.
- No crash across a 1,000-file directory listing.

---

## `WIN-05` — Playback

**Preconditions:** `WIN-04`, `PLAY-01`

**Steps**

1. Bundle libVLC. Use the **official VLC 3.0.22+ ARM64 Windows build** for
   arm64; do not ship an emulated x64 build there.
2. Implement the `PlaybackBackend` contract from `PLAY-01` against libVLC. Same
   protocol shape as Apple — the selector is trivial here because there's one
   backend.
3. Stream through libVLC's media-input callbacks fed from the bridge, mirroring
   what `RCStreamingResourceLoader` does on Apple.
4. Carry the LGPL obligations from `PLAY-05` to the Windows bundle: dynamic
   linkage, attribution, relink offer.

**Done when**

- A remote video plays with seeking, subtitle selection, and resume on both
  arches.
- Task Manager confirms a native arm64 process on an arm64 machine.

---

## `WIN-06` — WinFsp drive mount

**Preconditions:** `WIN-03`

Ship this **before** cfapi so Windows has something Explorer-shaped early. It is
the analogue of the macOS 27 FSKit mount, and rclone already supports
`windows/arm64` mounting via WinFsp + cgofuse.

**Steps**

1. Detect WinFsp; offer to install it if missing. Do not fail silently.
2. Mount a remote as a drive letter or a directory mount point over the same
   VFS.
3. **Adopt an existing mount rather than failing or double-mounting.** FSKit
   taught this the hard way: there is no clean client-side unmount, and orphaned
   mounts must be reclaimed.
4. Handle sleep/resume, network loss, and service restart without leaving a
   wedged mount point.
5. Unmount cleanly on quit, and reap orphans on next launch.

**Done when**

- `Z:\` opens in Explorer, files read and write, mount survives sleep/resume.
- Killing the service and relaunching adopts or cleanly reclaims the mount — no
  wedge, no duplicate.
- Works on both arches.

---

## `WIN-07` — cfapi sync engine

**Preconditions:** `WIN-06`

The expensive one. This is the Windows analogue of
`EnterSpaceFiles/FileProviderExtension.swift` (2,455 lines), and it deserves a
comparable budget.

**Steps**

1. Create `EnterSpace.SyncService` as its own process.
2. Register the sync root via `Windows.Storage.Provider`
   (`StorageProviderSyncRootManager`).
3. Create placeholders with `CfCreatePlaceholders` — 1 KB on disk until
   hydrated.
4. Implement the callback table: `FETCH_DATA`, `FETCH_PLACEHOLDERS`,
   `CANCEL_FETCH_DATA`, `NOTIFY_FILE_OPEN/CLOSE`, `NOTIFY_DELETE`,
   `NOTIFY_RENAME`. Answer promptly; slow callbacks hang Explorer.
5. **A hydration request may arrive with no preceding open.** Do not assume a
   handle exists — the FSKit `mmap` bug (returning `ENOENT` and truncating
   images) is exactly this failure, and cfapi reproduces it.
6. Support dehydration ("free up space") and pinned/always-available state.
7. **Exclude the sync root from any local scan the app performs, by path prefix,
   before the scan starts.** The Enter Space pre-scan already walked its own
   FileProvider domain unfiltered and triggered a hydration loop. cfapi will do
   the same, faster.
8. Reconcile placeholder state on service start — files change while you're not
   running.

**Done when**

- Sync root appears in Explorer's navigation pane with the app's icon.
- Placeholders show correct size; opening one hydrates it; "free up space"
  dehydrates it.
- Copying a hydrated file out and a new file in both work from any application,
  not just Explorer.
- Cancelling a large hydration mid-transfer leaves no partial file and no wedged
  placeholder.
- A full app scan with the sync root present does **not** trigger hydration.
  Assert this with a hydration counter, not by watching.
- Service restart reconciles without re-downloading everything.
- Both arches.

---

## `WIN-08` — Shell extension

**Preconditions:** `WIN-07`

**Steps**

1. Build a separate in-process COM DLL for Explorer: status overlay icons
   (synced / syncing / online-only) and context-menu entries.
2. Keep it **minimal**. It loads into Explorer; a crash or a hang there is the
   user's whole desktop. No network calls, no heavy dependencies — query the
   sync service over the named pipe with a short timeout and degrade to no
   overlay.
3. Windows caps registered overlay handlers (historically 15, allocated
   alphabetically). Name the registration so it isn't crowded out, and treat
   missing overlays as cosmetic rather than a failure.
4. Register per-arch; both must be signed.

**Done when**

- Overlays reflect real state and update within a few seconds of a change.
- Context-menu actions work.
- Killing the sync service leaves Explorer responsive with no overlays — no
  hang, no crash.

---

## `WIN-09` — Packaging, signing, updates

**Preconditions:** `WIN-05`, `WIN-08`

**Steps**

1. MSIX packages for arm64 and amd64. cfapi sync-root registration and shell
   extension registration both want packaged identity.
2. Code signing. Note that SmartScreen reputation builds slowly for a new
   certificate; expect warnings early regardless of validity.
3. Update mechanism. Tauri's updater is the default; it must handle the sync
   service and shell extension, not just the UI.
4. Decide the distribution channel — direct download, winget, and/or Microsoft
   Store — and record it here. Existing project policy is direct download with
   no recurring cost, which suits winget.

**Done when**

- Clean install on a clean arm64 machine and a clean amd64 machine.
- Upgrade over a previous version preserves config and mounts.
- Uninstall removes the sync root, unregisters the shell extension, and leaves
  no orphaned placeholders.

---

## `WIN-10` — Feature backfill

**Preconditions:** `WIN-09`

Now the core pays off. Each of these is UI over logic that already exists and is
already tested.

- Backup engine — `CORE-06`
- Theater — `CORE-05`
- Photos timeline — `CORE-03`
- Duplicate detection — `CORE-04`. Works fully; it is DSP, not ML.
- **Opt-in config sync over a user-designated remote** — `CORE-02`. This is
  where a Windows machine first joins an Apple device's configuration.
- Archives (CBZ/CBR/CB7) — libarchive
- Git — libgit2
- Media/NFS server — the Go components port directly

**No ML in v1.** Face grouping and scene labeling are deliberately absent on
Windows; see `00-ARCHITECTURE.md`. Gate the UI on availability rather than
shipping a degraded version.

**Done when**

- Each backfilled feature has a manual test pass recorded in this file.
- Opt-in config sync verified between a Windows machine and an Apple device over
  a real remote, including a deletion that does not resurrect.
