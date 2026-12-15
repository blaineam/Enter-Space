# Phase 3 — Android

**Goal:** Enter Space on Android phones, tablets, and Android TV, integrated
with the system Files app via `DocumentsProvider`.

**Precondition for the whole phase:** `CORE-07`. Runs in parallel with Phase 2.

**Creates:** `android/`

**Expectation setting:** Android is *simpler* than Windows — every piece has a
first-class platform answer, and there's prior art (Round Sync, RCX both do
gomobile-rclone plus a `DocumentsProvider`). It is not *quick*. It's a Compose
UI standing in for a 140k-line app, plus SAF, plus Media3, plus camera-roll
backup. Budget 3–4 months to genuinely good.

---

## Architecture

```
┌────────────────────────────────────────────┐
│  Compose UI  ·  Android TV (Compose for TV)│
└──────┬──────────────────────┬──────────────┘
       │                      │
┌──────┴───────────┐   ┌──────┴───────────────┐
│ UniFFI Kotlin    │   │ DocumentsProvider    │
│ → enterspace-core│   │ (Storage Access FW)  │
└──────┬───────────┘   └──────┬───────────────┘
       │                      │
┌──────┴──────────────────────┴──────────────┐
│  gomobile: rclone + librclone/vfsbridge    │
└────────────────────────────────────────────┘
```

---

## `DROID-01` — Gradle, NDK, UniFFI Kotlin

**Preconditions:** `CORE-07`

**Steps**

1. Scaffold at `android/`: Gradle, Kotlin, Compose, `minSdk` 26 or higher.
2. Build `enterspace-core` for `aarch64-linux-android`,
   `armv7-linux-androideabi`, `x86_64-linux-android` (the last for emulators).
3. Generate Kotlin bindings via UniFFI; package the `.so` files per ABI.
4. **Wire the staleness guard.** Gradle does **not** rebuild the core when
   `core/` changes — this has cost hours on Haven repeatedly. Add a Gradle task
   that compares mtimes and **fails the build**, not warns.
5. Implement the platform traits from `core/README.md`:
   - **keystore** → Android Keystore
   - **HTTP**, **blob storage**, **clock**
6. Run the core test suite on-device via instrumented tests.

**Done when**

```bash
cd android && ./gradlew assembleDebug && ./gradlew connectedDebugAndroidTest
```

- Touching a `core/` file and running `./gradlew assembleDebug` **fails** until
  bindings are regenerated.
- Core tests pass on a real arm64 device, not only the emulator.

---

## `DROID-02` — rclone via gomobile

**Preconditions:** `DROID-01`

**Steps**

1. Build `rclone-fork` with gomobile for Android, all ABIs.
2. Expose the same surface Apple uses. `EnterSpaceShared/rclone/rclone.go`
   (2,513 lines) is the existing gomobile wrapper — start from it rather than
   writing a new one.
3. Decide the transport, same choice as Windows: in-process gomobile bridge or
   spawned RC HTTP server. **Prefer the in-process bridge here** — Android is
   hostile to long-lived background processes, and gomobile is already in the
   build.
4. Remember `RCLONE_CONFIG_PASS` reaches the bridge through the **third
   argument** of `RcloneLoadConfig`, never through the environment.
5. Serialize through one queue, and time operations from when the call
   **starts** — not when it's enqueued. Deadlines measured from enqueue produced
   phantom "unreachable remote" reports on Apple.

**Done when**

- A real remote lists from a device on all ABIs.
- APK size delta recorded here.

---

## `DROID-03` — Compose shell, browsing MVP

**Preconditions:** `DROID-02`

**Steps**

1. Remote list, browse, transfer, rename, delete, progress.
2. Remote setup including OAuth via Custom Tabs with a redirect back to the app.
3. Local `rclone.conf`. **No cross-platform config sync in this task.**
4. Foreground service with a notification for transfers. Android will kill
   background work otherwise, and users will report "transfers stop when I
   switch apps."

**Done when**

- Add an S3 and an SFTP remote, browse both, transfer both directions.
- A large transfer survives backgrounding and a screen lock.

---

## `DROID-04` — Playback

**Preconditions:** `DROID-03`, `PLAY-01`

**Steps**

1. Media3/ExoPlayer as the default backend, implementing the `PlaybackBackend`
   contract.
2. libVLC (`org.videolan:libvlc-all`) as the fallback for codecs Media3 can't
   handle. Same selector logic as Apple.
3. Stream from the bridge via a custom `DataSource` (Media3) and media-input
   callbacks (libVLC).
4. Background audio, media notification, and Bluetooth/headset controls.
5. Carry the LGPL obligations from `PLAY-05` to the libVLC bundle.

**Done when**

- Remote video plays with seek, subtitles, and resume.
- A codec Media3 rejects plays via the fallback with no user action.
- APK size delta recorded here. If libVLC is prohibitive, consider shipping it
  only in a separate build flavor — decide and record.

---

## `DROID-05` — DocumentsProvider

**Preconditions:** `DROID-03`

This is the Android analogue of `FileProviderExtension` and the reason Enter
Space shows up in the system Files app and in every app's file picker. It is
substantially easier than cfapi.

**Steps**

1. Implement `DocumentsProvider`: `queryRoots`, `queryChildDocuments`,
   `queryDocument`, `openDocument`, `createDocument`, `deleteDocument`,
   `renameDocument`, `copyDocument`, `moveDocument`.
2. `openDocument` returns a `ParcelFileDescriptor`. Use a storage proxy or pipe
   backed by the VFS rather than downloading the whole file first — otherwise
   opening a 4 GB video blocks until it's fully fetched.
3. Thumbnails via `openDocumentThumbnail`, served from the media index cache.
4. **Exclude the provider's own tree from any local scan**, by path prefix,
   before the scan starts. This reproduces the Apple pre-scan hydration loop
   exactly.
5. Notify via `ContentResolver.notifyChange` when contents change.
6. Do **not** hold a database transaction across a suspend point or while the
   process may be backgrounded — the Android shape of the App Group SQLite
   `0xdead10cc` problem.

**Done when**

- Enter Space appears as a source in the system Files app.
- Another app's file picker can open a file from a remote.
- A 4 GB video opens and starts playing in a third-party player **without**
  fully downloading first.
- A scan with the provider registered triggers no self-recursion; assert with a
  counter.

---

## `DROID-06` — Camera-roll backup

**Preconditions:** `DROID-05`, `CORE-06`

The Android analogue of `PhotosBackupManager`. Genuinely a better fit here than
on Apple — MediaStore is straightforward.

**Steps**

1. Enumerate via MediaStore with the scoped-storage permissions
   (`READ_MEDIA_IMAGES`, `READ_MEDIA_VIDEO`).
2. Incremental backup using the `CORE-06` manifest and catalog.
3. Schedule with WorkManager; expect Doze and vendor-specific battery killers.
   Test on a Samsung or Xiaomi device, not just a Pixel — aggressive OEM task
   killing is the norm, not the exception.
4. Handle deletions with tombstones. Absence is never deletion — the in-memory
   vanished-diff approach used on Apple is the reference.

**Done when**

- Full backup of a real camera roll to a remote.
- Incremental run uploads only new items.
- Survives a reboot and resumes.
- Verified on a non-Pixel device.

---

## `DROID-07` — ML Kit

**Preconditions:** `DROID-03`

**This is the entire ML budget for Android.** Nothing else.

**Steps**

1. ML Kit face detection for the photos timeline's people grouping.
2. ML Kit image labeling for scene categorization.
3. Use the **bundled** models if APK size allows, or Play-services-delivered
   models otherwise. Record the size decision here.
4. Everything runs on-device. No model hosting, no network, no cost.
5. Gate the UI on model availability — Play-services delivery can fail or be
   absent on devices without Google services.

**Note:** duplicate detection does **not** appear in this task. `CORE-04` is
perceptual hashing — pure DSP, no ML — and works fully on every platform for
free.

**Done when**

- Face grouping and scene labels populate on a real library.
- The app works correctly on a device with no Google Play services, with those
  features cleanly absent.

---

## `DROID-08` — Theater and photos timeline

**Preconditions:** `DROID-04`, `DROID-07`

Compose UI over `CORE-05` and `CORE-03`. The logic is done and tested; this is
presentation.

**Steps**

1. Photos timeline: year/month zoom, pinch grid, map view, search over the FTS5
   index.
2. Duplicate review UI over `CORE-04`.
3. Theater: shelf browsing, TMDB metadata, the search-and-override mismatch fix,
   resume.
4. Offline downloads with the encrypted store from `CORE-01`.

**Done when**

- Timeline scrolls smoothly over a 50,000-item library. Decode off the main
  thread and drop full-resolution images when scrolling — the Apple app already
  needed exactly this fix.
- Theater matches metadata and resumes correctly.

---

## `DROID-09` — Android TV

**Preconditions:** `DROID-08`

The unexpected win: `EnterSpaceTV/` (12,729 lines) **ports** rather than dies.

**Steps**

1. Add a TV target using Compose for TV. Leanback launcher intent filter, TV
   banner, `android.software.leanback` feature declaration.
2. D-pad navigation and focus handling throughout. This is the bulk of the work
   — touch-designed Compose does not become TV-usable by resizing.
3. Theater shelf layout.
4. Playback position sync with phone/tablet through the existing mechanism.
5. Avoid per-item context menus in focus-heavy lists; they cause focus lag,
   which is already a known problem on tvOS.

**Done when**

- Fully navigable with a D-pad remote, no touch assumptions.
- Appears on the Android TV home row.
- Theater plays and resumes across devices.

---

## `DROID-10` — Play Store packaging

**Preconditions:** `DROID-09`

**Steps**

1. App Bundle with per-ABI splits. Verify the download size per ABI, not the
   universal APK size.
2. Declare `MANAGE_EXTERNAL_STORAGE` only if genuinely required — it triggers a
   Play policy review and is usually avoidable with SAF plus scoped media
   permissions. Try hard to avoid it.
3. Data safety form, privacy policy, and an accurate encryption declaration.
4. Release tracks. Existing project policy elsewhere uses `-rc.N` tags for
   tester tracks; match it.

**Done when**

- Internal testing track install works on phone, tablet, and TV.
- Per-ABI download size recorded here.
- Policy review passes without a storage-permission objection.
