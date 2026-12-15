# Enter Space Features

## Overview

Enter Space is a cloud storage management app for iOS and macOS that provides file browsing, synchronization, and backup capabilities across multiple cloud storage providers using rclone.

---

## Scheduled Syncs

Scheduled syncs allow you to automate file synchronization between locations (local folders, external drives, or cloud remotes).

### Sync Types

- **Copy**: Copies files from source to destination (one-way)
- **Sync**: Synchronizes files, deleting files at destination that don't exist at source
- **Move**: Moves files from source to destination (deletes from source after copy)
- **BiSync**: Bidirectional synchronization that keeps both locations in sync
- **Photos Backup**: Backs up your Photos library with metadata preservation

### Triggers

- **Time Interval**: Run sync at specified intervals (hours/minutes)
- **Volume Mount** (macOS only): Run sync when an external drive is connected

### Features

- **Progress Tracking**: Real-time progress with bytes transferred, files count, and time elapsed
- **Incremental Backup**: Option to keep previous versions of modified files with date-stamped folders
- **Single-File Syncs**: A copy or move can name one FILE as its source instead of a folder. Enter Space runs rclone's `copyto`/`moveto` against that file directly — no folder listing, no filter rules to get right. (Sync and BiSync are directory mirrors and stay folder-only.) An optional **Save as** names the file at the destination; leave it empty to keep the source's own name. The destination itself stays a folder — that is what the saved folder permission grants and what the pre-flight write check verifies
- **Filters**: Include/exclude files by pattern, age, or size. Patterns are matched against paths **relative to the source folder**, so a leading `/` anchors a rule to the top of the source (`/tax.pdf` matches only the one at the root; `tax.pdf` matches it at any depth). The browse button picks files as well as folders and writes the correct relative pattern for you; picking a folder produces `/folder/**`, which is what covers its contents
- **Copy Command** (macOS): Copies the equivalent `rclone` command line for a sync to the clipboard — the real subcommand, the real flags, the real config path, ready to paste into a shell
- **Notifications**: Get notified on sync success or failure
- **Cancel Running Syncs**: Cancel any sync in progress via context menu
- **Delete Guard**: Refuses to run a mirroring sync against a source it cannot read, and caps how much a single run may remove. Catches unmounted volumes, expired folder permissions, and all-placeholder iCloud trees before they mirror as mass deletion. Configurable per sync; on by default for `sync` and `bisync`
- **Backup Watchdog**: Alerts on backups that never ran, keep failing, stopped themselves, or have been succeeding while transferring nothing. Alerts escalate rather than repeat, and critical ones cannot be snoozed while still true
- **Run History**: Every run records what it wrote, indexed locally, so recovery questions are answered from a catalog instead of a live listing


## Integrity Reports & Maintenance Schedules

Long-press (iOS) or right-click (macOS) a Copy, Sync or Photos Backup and choose **Integrity & Schedule**.

- **Check Now** compares the destination with the source and lists what is missing, a different size, or different content. A check only reads; it never changes anything. Photos Backup checks every library item against every destination path, ignoring the app's own database: the still, edited version, Live Photo motion, RAW companion and metadata sidecar. Copy and Sync use rclone's one-way check with the sync's own filters. Move and BiSync are not checkable (a move deletes its source; a two-way sync has no single side that must hold everything).
- **Repair** re-sends exactly the listed items and checks them again; nothing is ever deleted.
- **Schedules** (per sync, all off by default): an integrity check on an interval (daily to monthly) with optional automatic repair and a notification when something is found, and, for Photos Backup, a full backup on an interval. Schedules run while Enter Space is open; on iOS they catch up when the app is opened.
- **Force Backup** (Photos Backup) ignores the database, scans the destination, and re-sends anything missing, including Live Photo motion and RAW companions.

## Menu Bar Indicators (macOS)

Settings > System > Menu Bar Icon. All off by default: banners needing attention, a failed sync, paused syncs, live upload / download speed, and data moved in the last 24 hours. Speed and totals count network traffic while Enter Space syncs are running.

## Backup Recovery

Enter Space keeps a private, encrypted index of every backup run (the *catalog*),
written both locally and alongside the backup itself — so a restore onto a fresh
Mac can rebuild the index from the destination alone.

### Time Portal

- **Point-in-Time Reconstruction**: Browse a folder as it stood at any past run. Files that never changed come from the live backup; files that did come from the correct dated version; files deleted since are listed at the date they still existed
- **Honest Coverage**: When the catalog cannot fully answer for a window, the browser says so above the listing rather than showing an empty folder. Individual rows are marked when their state is inferred rather than recorded
- **Any Destination**: Cloud remotes, local paths, and external volumes are all supported. Previously local and external destinations had no version history at all
- **Timeline**: The scrubber offers real run boundaries — the state only changes when a run happens

### Restore

- **Restore Plan**: File count, total size, and anything from that point in time that cannot be recovered, all shown before any bytes move
- **Safe Default**: Restores go to a new location by default; in-place overwrite is an explicit choice
- **Verification**: Restored files are checked against the recorded size, and against the recorded hash where the backend provides one

### Restore Drills

- **Scheduled Verification**: Periodically restores a stratified sample of real files — spanning recent runs, the oldest run still indexed, versioned copies, and paths that no longer exist live — to a scratch directory, then verifies and discards them
- **Recovery Confidence**: Reports a dated, evidenced statement of what was verified and how far back recovery has actually been proven, rather than an assurance that a transfer succeeded

### Device Awake During Syncs

**Important**: While any scheduled sync is running, Enter Space automatically keeps your device awake to ensure the sync completes successfully. This behavior:

- Takes precedence over the "Keep Display Awake" 1-hour timeout setting
- Automatically activates when any sync starts and deactivates when all syncs complete
- Works on both iOS (prevents auto-lock) and macOS (prevents display sleep)
- Only applies while the app is in the foreground

This ensures long-running backups and syncs won't be interrupted by your device going to sleep.

---

## Photos Backup

Back up your entire Photos library with full metadata preservation.

### Features

- **Organized Export**: Photos are organized into `year/month/day/filename` folder structure
- **Version Support**: Export original unedited photos and/or edited versions using Apple Photos-compatible folder structure
- **Smart Sync**: Only exports files missing from destination - scans destination to determine what needs to be exported
- **File Validation**: Compares file sizes to detect potentially corrupted backups
- **Metadata Preservation**: Optional JSON sidecar files containing:
  - Album memberships (user albums and smart albums)
  - Favorite status
  - GPS location data
  - Image dimensions
  - Video duration
  - Burst photo information
  - Creation and modification dates
  - Expected file size for validation

### Edited Versions Folder Structure

When backing up edited versions, Enter Space uses an Apple Photos-compatible folder structure:

```
2024/
  05/
    17/
      IMG_1234.jpg           (original)
      IMG_1234.json          (metadata sidecar)
      IMG_1234 Edits/        (edits folder)
        FullSizeRender.jpg   (rendered edited version)
        Adjustments.plist    (adjustment data)
        *.AAE                (Apple Adjustment Envelope, if present)
```

This structure mirrors how Apple Photos stores edited versions and includes:
- **FullSizeRender**: The fully rendered edited image or video
- **Adjustments.plist**: Contains adjustment parameters that could be used to recreate the edits
- **AAE files**: Apple Adjustment Envelope files for external editing apps

### Media Type Options

- Include Photos
- Include Videos
- Backup original versions
- Backup edited versions
- Export metadata sidecars

### Permissions

When creating a Photos Backup sync, you'll be prompted to grant Photos library access. The app shows your current authorization status and provides buttons to request access or open Settings if access was previously denied.

---

## BiSync (Bidirectional Sync)

BiSync keeps two locations synchronized bidirectionally - changes on either side are propagated to the other.

### Behavior

- **Initial Sync**: First run performs a baseline sync without the resync flag
- **Subsequent Syncs**: All following syncs use the resync flag for proper bidirectional operation
- **Force BiSync**: Context menu option to force a sync even if conflicts are detected
- **Check Sync Only**: Context menu option to check what would be synced without making changes

---

## File Browser

Browse and manage files on any configured cloud remote.

### Features

- **Multi-Select**: Select multiple files for batch operations
- **Copy/Move/Delete**: Standard file operations with clipboard support
- **QuickLook Preview**: Preview files without downloading (images, videos, documents, audio)
- **RAW Image Support**: Preview camera RAW files (CR2, CR3, ARW, NEF, DNG, etc.)
- **Audio File Playback**: Stream audio files directly
- **Get Info**: View file metadata including EXIF data for images
- **Create Folder**: Create new directories
- **Public Links**: Generate shareable links (for supported providers like B2)
- **Code Editor**: Built-in syntax-highlighted code editor
- **Media Gallery**: Slideshow view for images and videos

### Context Menu Actions

Right-click (macOS) or long-press (iOS) on files for:
- Open in Code Editor
- Open in Media Gallery
- Copy to Clipboard
- Move
- Rename
- Rename All… (two or more items selected): token pattern — `{name}`, zero-padded `{n}`, `{ext}` re-added when omitted — or find & replace, with a live old → new preview; duplicates, collisions with existing entries, and shift/swap chains are flagged and block Apply
- Delete
- Get Info
- Generate Public Link (where supported)
- Keep Offline / Remove Offline Copy (folders)

---

## Offline Files (Keep Offline)

Pin any folder of any remote for offline use. Enter Space maintains a complete, recursive, encrypted local mirror of the pinned subtree.

### How It Works

- **Pinning**: Right-click / long-press a folder in the file browser and choose **Keep Offline**. The initial bulk download starts immediately; an exact pin can be removed with **Remove Offline Copy** (also available from Settings).
- **Mirroring**: One-way, remote → local. Each refresh lists the pinned subtree recursively via rclone, re-downloads files whose size or modtime changed (1-second modify window, so 1-second-precision backends like pCloud/Dropbox/crypt don't re-transfer everything), and deletes local copies of files removed remotely.
- **Encryption at rest**: Mirrors use the app's standard envelope-encryption pattern — every file is stored as chunked AES-GCM ciphertext sealed under a per-mirror DEK, which is wrapped under a KEK derived from the rolling app password (re-wrapped in O(1) on password rotation). File bytes are encrypted **as they stream in from rclone**, so pinning a folder of an encrypted remote never produces plaintext on disk, even transiently. The mirror index (paths, sizes, modtimes) is encrypted too.
- **Freshness**: Mirrors refresh on app foreground (rate-limited to every 15 minutes), inside the existing iOS background tasks (`com.blainemiller.ReSpace.refresh` and `com.blainemiller.ReSpace.sync`), and on a 30-minute timer on macOS.
- **Network policy**: Each pin has a **Wi-Fi Only** toggle (ON by default) — a hard CELLULAR data cap: a Wi-Fi-only pin never downloads over a cellular path, **including manual "Sync Now"**. Expensive-but-not-cellular networks (personal hotspot, Low Data Mode) skip **automatic** refreshes only — a sync the user explicitly asks for (Sync Now, or the initial download right after tapping Keep Offline) proceeds there, since no cellular data is involved. The pin row shows "Waiting for Wi-Fi" so it's clear why nothing synced. A global **pause offline sync** switch stops all refreshes without deleting anything.
- **Media filters**: Each pin chooses which media kinds it mirrors — Photos / Videos / Audio / Documents & Other Files (all ON by default). Toggling a kind off prunes its already-downloaded files from the encrypted mirror on the next pass (triggered immediately); toggling it back on downloads them again.

### Management Screen

Settings → Advanced → **Offline Files** lists every pin with:

- Encrypted on-disk size, file count, last-synced time and status
- A live per-pin progress bar ("Downloading n of m files") during the initial bulk download and every refresh
- An expandable media-filter editor (Photos / Videos / Audio / Documents & Other Files) with a one-line rollup of the current selection
- Sync Now and Unpin actions (unpinning purges the encrypted mirror and reclaims its space immediately)
- Per-pin Wi-Fi Only toggle, global pause switch, and the total offline storage footprint

### Offline Reading

- Items inside a pinned subtree show a green offline badge in the file browser.
- When the remote is unreachable, browsing a pinned folder serves the downloaded listing with an "Offline — showing downloaded copy" banner, and Quick Look previews decrypt straight from the mirror (to a temp file that's deleted when the preview closes).

### Spotlight Interplay

Pinned files are surfaced in Spotlight **only** through the existing indexing engine and its privacy gate: encrypted remotes' pinned content stays out of the index unless that remote was explicitly opted in under Settings → Spotlight, and hidden files are never indexed. The offline engine itself never writes to the Spotlight index, and mirror files on disk are ciphertext.

---

## Apple Watch App

A media-first watchOS companion: browse and play synced photos, video, and audio on the wrist, fully phone-free.

### Sync to Watch

- **Selection**: Right-click / long-press a folder in the file browser and choose **Sync to Watch** (next to Keep Offline). The selection rides on a Keep Offline pin — the folder is pinned automatically when it isn't already, and the pin's encrypted mirror is the transcode source, so nothing downloads twice. Sync to Watch is **iOS-only**: a Mac or Apple TV can't drive an Apple Watch, so no watch UI exists on those platforms.
- **Per-folder sync filters**: each selection chooses which media kinds sync (photos / videos / audio), an original-size cap (skips source files larger than the cap so hour-long 4K originals never monopolize transcode and iCloud time), whether subfolders are included, and a quality tier — **Compact / Balanced / High** — that scales the photo target resolution, HEIC quality, and AAC bitrate. Changing a filter persists immediately and re-runs the sync pass: excluded items are removed from the watch, newly included ones upload.
- **Transcoding (phone-side)**: Originals never leave the phone. Photos are re-encoded to HEIC with the long edge capped at ~2–4x the watch screen's long edge (per the quality tier); video is exported as HEVC (≤1080p preset); audio is re-encoded to AAC at 64–128 kbps / 44.1 kHz stereo (hard cap 128 kbps).
- **Transport**: Every transcoded item is sealed with chunked AES-GCM (ESWMED01 framing, same envelope discipline as the offline mirrors) under a per-user **watch media key**, then published — blobs plus a sealed manifest — to the user's **private CloudKit database** (existing `iCloud.com.blainemiller.ReSpace` container). CloudKit only ever sees ciphertext.
- **Key delivery**: The watch media key is a synchronizable Keychain item (iCloud Keychain replicates it to the watch), with a WatchConnectivity applicationContext seed so a freshly paired watch works before keychain sync converges.
- **WatchConnectivity fallback**: When the phone is nearby, the watch can fetch the manifest and blobs over WC instead of (or before) CloudKit.

### On the Watch

- **Library**: synced media grouped by source folder, plus **Recents** (most recently opened) and **Favorites** (mirrors the phone's favorites).
- **Playback**: zoomable photo viewer (digital crown zoom 1x–4x, drag to pan, double-tap reset), HEVC video via VideoPlayer, AAC audio with a proper playback session so it continues in the background (`WKBackgroundModes: audio`).
- **Encrypted at rest**: the watch stores fetched ciphertext blobs unchanged and decrypts to a temporary file only at display time (deleted when the viewer closes).
- **Storage management**: total encrypted footprint, an optional cap with least-recently-used eviction (evicted items remain in the library and re-download on demand), per-item removal, and clear-all.
- **Phone-free by design**: `WKRunsIndependentlyOfCompanionApp` — with media synced, the watch needs neither the phone nor a network beyond CloudKit reachability for the initial fetch. The synced, transcoded library *is* the watch experience: there is deliberately no phone-streaming path.

### Management (Phone Side)

Settings → Advanced → **Apple Watch** (iOS only) lists every synced folder with its published item count, encrypted footprint, last-synced time, status, and an expandable **Filters** editor (media kinds, size cap, subfolders, quality tier), plus Sync Now and remove (removal deletes the folder's items from CloudKit and the watch prunes them; the Keep Offline pin is left alone). While a pass runs, the section shows live progress — "Preparing sync…" during planning, then a determinate "Syncing n of m items" bar through the transcode + upload queue.

### Privacy

The watch pipeline carries ciphertext end to end; nothing watch-side indexes into Spotlight, and the Spotlight rules on the phone are untouched.

---

## Media Gallery & Background Playback

Enter Space includes a powerful media gallery with background playback support for audio and video files.

### Gallery Features

- **Slideshow View**: Fullscreen media viewer with swipe navigation
- **Grid View**: Browsing interface with thumbnails and filtering
- **Multi-Select**: Select multiple items for batch operations
- **Zoom & Pan**: Double-tap and pinch to zoom, pan when zoomed
- **Caption Support**: Toggle captions with audio metadata display

### Local Media Caching

Download media files locally for offline and background playback:

- **Download Button**: Shows in slideshow toolbar (per item) and grid toolbar (all items)
- **Progress Indicator**: Real-time download progress with cancel option
- **Cache Status**: Green checkmark when fully cached
- **Clear Cache**: Clear individual items or all cached media

**Note:** Background playback only works for cached/downloaded media. When the app enters background, the rclone server stops - only locally cached files can continue playing.

### Background Audio Playback (iOS)

For cached audio files:
- **Lock Screen Controls**: Play/pause, next/previous track, seek
- **Control Center**: Full playback controls with artwork and metadata
- **Now Playing Info**: Title, artist, album, and cover art display
- **Smart Resume**:
  - Short content (< 7 minutes): Starts from beginning (music behavior)
  - Long content (≥ 7 minutes): Resumes from last position (podcast behavior)

### Picture-in-Picture (iOS)

For cached video files:
- **Manual PiP Toggle**: Button appears in slideshow controls for cached videos
- **Continue in Background**: Video plays in mini-player while using other apps
- **PiP Controls**: Play/pause and close from the mini-player

### Loop Modes

- **Off**: Stop at end of playlist
- **All**: Loop entire playlist
- **One**: Repeat current track

### Shuffle

- **Shuffle Playback**: Randomize playback order while maintaining track history

---

## Sensitive Content Warnings

When the system **Sensitive Content Warning** is enabled (Settings > Privacy & Security), Enter Space analyzes images and videos on-device **before** displaying them — across file-browser thumbnails, the media gallery (including slideshows), Quick Look previews, and the in-app browser. The OS owns the master switch; with it off, nothing is analyzed and nothing changes.

The in-app browser is guarded by **snapshot analysis**: after each page load (and once more after late media paints) the rendered page is captured and judged with the same verdict pipeline as every other surface; flagged pages get the blurred interstitial, and analysis failures fail closed. This is best-effort for live web content — content scrolled in after the passes can evade a snapshot — and was chosen over blanket-blocking the browser because its primary use is previewing your own rendered files (HTML/Markdown/served previews).

### Policy

- **Flagged media** is covered by a blurred interstitial (thumbnails show a compact blur; previews ask before opening; gallery items render a neutral placeholder).
- **"Show Anyway" is for verified adults only**: the reveal affordance exists exclusively for users verified 18+ via Apple's Declared Age Range API (iOS 26.2+). Minors and undetermined/unverified users get the blur with **no** reveal path. Reveals are per-item and session-only.
- **Fail closed**: if analysis cannot run (unreadable data, framework error), the item is treated as flagged. Failures are never cached, so a transient error can be retried.
- **Adult bypass**: a verified-18+ user can enable **Skip Sensitive Content Warnings (18+)** (default OFF) in Settings → Advanced → Sensitive Content. Minors and unverified users never see the toggle and can never disable the guard.
- **macOS**: analysis and blurring work identically; Declared Age Range verification is iOS-only, so there is no reveal/bypass on the Mac.

### Age Verification

Settings → Advanced → **Sensitive Content** shows an **Age Verification** row until verified. Verification runs Apple's Declared Age Range request; only real determinations (18+, under-18, declined) are stored — failures (no age range on the Apple Account, configuration errors, etc.) are **never** persisted, each with actionable guidance (including where to add an age range: Settings > [your name] > Personal Information > Age Range for Apps).

### Privacy

Analysis happens entirely on-device via Apple's SensitiveContentAnalysis framework. Verdicts are session-only (memory); nothing derived from sensitive-content analysis is ever written to disk.

---

## Remotes Management

### Supported Providers

Enter Space supports all rclone remotes including:
- Amazon S3 and S3-compatible (B2, Wasabi, MinIO, etc.)
- Google Drive
- Dropbox
- OneDrive
- SFTP
- WebDAV
- And many more via rclone

### Features

- **Add New Remote**: Guided setup for adding cloud storage accounts
- **Edit Remote**: Modify remote configuration
- **Test Connection**: Verify remote is accessible
- **Display Names**: Set friendly names for remotes (with device prefix support)

---

## Advanced Settings

### Display & UI

- **Keep Display Awake**: Prevents device sleep for up to 1 hour (useful during transfers)
  - Note: This is automatically overridden while scheduled syncs are running

### Security

- **Biometric Lock** (iOS): Require Face ID/Touch ID to unlock the app
- **Web GUI Access**: Access rclone's web interface for advanced configuration

### Serve

- **General-Purpose Serve**: Expose remotes over WebDAV, HTTP, FTP, SFTP, DLNA, Restic, or S3
- **All Enabled Remotes or Single Remote**: Serve all Finder-enabled remotes as one share, or pick a single remote
- **Auto-Start on Launch**: Optionally start serves when the app opens
- **SSL & Authentication**: Reuse HTTPS certificates and configure per-serve authentication
- **Finder Volume Mount (macOS)**: WebDAV serves can mount as a Finder sidebar volume via the EnterSpaceMount helper app
- **Rclone CLI Setup (macOS)**: Copy a terminal command to use Enter Space's rclone.conf with the rclone CLI

### File System Extension (macOS)

- **Native Volume**: Remotes set to FSKit (or Both) mount as one real POSIX volume at `/Volumes/Enter Space`, backed directly by rclone's in-process VFS — reachable from Terminal and every app, with no NetFS/NFS layer
- **No Helper on macOS 27**: Enter Space mounts its own file system extension through `FSClient.mountSingleVolume`; the EnterSpaceMount helper is neither required nor used for this volume. On macOS 26 and earlier the helper runs `mount -F` for it (the only route a sandboxed app has there). Serve volumes use the helper on every macOS
- **Enable Once**: The extension must be switched on in System Settings → General → Login Items & Extensions → File System Extensions; the app walks you through it and resumes the mount when you come back
- **Live Edits**: Switching a remote on or off edits the mounted volume in place, and a volume left by a previous run is adopted at the next launch

### File Provider Extension

- **Files App Integration**: Access your cloud storage directly in iOS Files app or macOS Finder
- **Background Enumeration**: Files are indexed in the background for faster browsing
- **Folder Picking (iOS)**: other apps' folder pickers can choose an Enter Space folder, so a media
  or document app can link a remote folder and read it in place

---

## Spotlight Search & App Intents

Enter Space indexes your files into the system Spotlight search (iOS and macOS), so you can find them without opening the app.

### Names First, Content When Local

- **Names first, always**: every listed file of every allowed source gets a names-and-details Spotlight item as soon as a crawl sees it — local sources from a disk walk, cloud sources from a capped rclone listing (20,000 files per source). Discoverability never waits on content extraction
- **Content when local**: Enter Space NEVER downloads a file just to index it. Content upgrades ride on bytes already on the device — eagerly for local-folder sources and Keep Offline pinned mirrors, and **lazily** for everything else the moment a file is opened, previewed, or downloaded (the existing names-only item is upgraded in place)
- **What gets extracted**: plain text, Markdown, source code, JSON/CSV, config files, logs, and PDFs (text layer via PDFKit, up to ~1 MB of text per file); optionally, visual contents of photos and videos (below)
- **Encrypted config supported**: with Config Encryption enabled, source discovery decrypts the rclone config using the Keychain-held password — encrypted configs previously meant zero sources were discovered and nothing was indexed
- **Resilient crawls**: crawls run at launch, on app foreground, hourly while the app is alive, and immediately when a storage source is added; a not-yet-running rclone server is treated as a retryable failure (it previously stamped the source "done" for an hour, which is why cloud sources were never indexed on iOS)
- **Tap to open**: Tapping a Spotlight result deep-links straight to the file's folder in Enter Space
- **Lifecycle aware**: Deleting a file or disconnecting a storage source removes its entries from Spotlight immediately; system reindex requests are honored

### Privacy Rules (enforced in the engine, not just the UI)

Every item must pass a single gate (`SpotlightIndexPolicy.shouldIndex`) before it can reach the index:

- **Hidden content is never indexed** — no toggle: dotfiles, anything inside a dot-directory (recursive), and files/folders carrying the on-disk hidden flag are always excluded, on every backend
- **Private remotes are never indexed**: remotes on the hidden-remotes list (the ones locked behind authentication on Apple TV) are excluded entirely — no names, no metadata
- **Encrypted remotes are OFF by default — entirely**: rclone "crypt" remotes, and any remote whose wrapper chain (alias/chunker/compress/hasher/union/combine) reaches a crypt, contribute nothing to Spotlight — no content, no names, no metadata — unless that specific remote is explicitly opted in under Settings → Spotlight. Opting one in indexes names & details only (ciphertext is never indexed as content); opting it out, or disconnecting the remote, purges its items immediately
- **One-time cleanup**: on first launch after updating, a purge pass evicts any previously indexed hidden items and anything from encrypted or private remotes

### Spotlight Settings (Settings → Spotlight)

- **Index File Contents** (default ON): Master switch; turning it off purges everything Enter Space put in Spotlight
- **Names & Details Only**: Keep files findable by name/metadata but never index contents
- **Index Image Contents** (default OFF, strictly opt-in): on-device Vision OCR + scene classification over photos and videos (single poster frame) whose bytes are already on this device — media becomes findable by the text in the picture and what's in the scene. Nothing is ever downloaded or sent anywhere to analyze it; ignored entirely in names-only mode
- **Per-Source Toggles**: Exclude individual storage sources; turning one off purges its items immediately
- **Encrypted Remotes** (each default OFF): Per-remote opt-in toggles for encrypted sources, with a warning that opting in makes file names and details visible in device-wide search
- **Rebuild Index Now**: Forgets per-file freshness and re-emits EVERY allowed item (so a system-purged or partially lost index comes back whole), then recursively re-lists every source. Remote sources are crawled names-only — every file AND folder name, recursively, content never downloaded — with a breadth-first per-directory fallback when a backend can't handle one big recursive listing

### App Intents & Shortcuts

Enter Space's full feature surface is available in Shortcuts (iOS and macOS). Every action is parameterized and chainable — outputs of one action (files, folders, pins, reports) feed directly into the next.

**Entities** (pickable in Shortcuts, with search): File, Folder (also resolvable by typing a literal `Remote:path`), Storage Source, Offline Pin, Scheduled Sync, Git Repository, Git Branch, Setting, Space Report, Doppel Result.

**File actions**

- **Get File**: Resolve any `source + path` to a file entity — works for files that aren't in the search index, so anything is chainable
- **Search Files**: Search indexed files by name — and by content for locally indexed files
- **Open File / Open in Enter Space**: Deep-link a file or folder into the file browser (same routing as tapping a Spotlight result)
- **Copy File / Copy Folder / Move File / Rename File**: Between any folders on any sources; moves and renames keep Time Portal safety versions when versioning is enabled
- **Delete File**: With optional confirmation prompt; versioning-enabled sources keep a recoverable version
- **Create Folder**, **Upload File** (any file from Shortcuts into any source), **Download File** (returns the file for later actions)
- **Create Share Link**: Public link with validated expiry (`30m`, `12h`, `1d`, `1w`…); links also land in the in-app Public Links list for later revocation
- **Write File Content**: Write text to a remote file — versioning-aware, same save path as the code editor
- **Add Local Bookmark**: Register a local folder as a storage source

**Offline / Sync**

- **Keep Folder Offline / Remove Offline Pin / Sync Offline Pin Now**: Full control of the Keep Offline engine; syncs honor each pin's Wi-Fi Only network policy (the cellular hard cap applies to manual syncs too), unpinning purges the encrypted mirror
- **Run Scheduled Sync** and **Create Scheduled Sync** (copy/sync/move/bisync): With Shortcuts automations this gives syncs time, location, Focus and charger triggers for free

**Analyze / Recover**

- **Run Space Inspector**: Recursive file-count + size report for a source or folder
- **Run Doppel**: Duplicate scan (exact, visual, or audio) returning a summary entity — group count, duplicate files, wasted bytes, top offenders
- **Recover From Date**: Time Portal recovery of a file or whole folder to the newest version at or before a date, with the current copy preserved first

**Git**

- **Commit Changes** (stage-all + commit) and **Push Branch** on any local repository Enter Space knows about (Git Mirror clones, bookmarked folders)

**Settings**

- **Get/Set Enter Space Setting** over a curated catalog (Spotlight toggles, offline-sync pause, media options, write routing). Secrets — storage passwords, OAuth tokens, SSH keys, encryption keys — are structurally excluded from the catalog AND pattern-blocked as defense in depth; they can never be read or written from Shortcuts
- Setter side effects match the in-app toggles exactly (e.g. turning Spotlight indexing off purges the index)

**Privacy**

- Intents work fine on encrypted remotes (operations are app-side), but none of the new entities are donated to Spotlight — indexing flows exclusively through the existing `SpotlightIndexPolicy` gate
- Private (hidden) sources are usable when explicitly chosen but are not volunteered in entity suggestions
- File entities are donated to Spotlight's semantic index (IndexedEntity) only via the gated indexing catalog, keeping Shortcuts and Spotlight in sync

**Siri phrases**: "Run sync in Enter Space", "Open a file in Enter Space", "Search files in Enter Space", "Keep a folder offline in Enter Space", "Find duplicates with Enter Space"

App Intents are iOS/macOS only — the Apple TV app does not include a Shortcuts catalog (tvOS has no Shortcuts app).

---

## Clipboard Operations

Enter Space has a powerful clipboard system for file operations:

- **Copy Files**: Add files to clipboard from any location
- **Cut Files**: Move files instead of copying
- **Paste**: Paste clipboard contents to current location
- **Cross-Remote**: Copy files between different cloud providers
- **Background Transfers**: Large transfers continue in background

---

## External Volumes (macOS)

- **External Drive Support**: Browse and sync to/from external drives
- **CFExpress/USB/SD Cards**: Full support for camera cards and portable storage
- **Bookmark Persistence**: Maintains access to external volumes across app restarts
- **Volume Mount Triggers**: Automatically run syncs when specific volumes are connected

---

## Keyboard Shortcuts (macOS)

- `Cmd+C`: Copy selected files
- `Cmd+V`: Paste clipboard
- `Cmd+X`: Cut selected files
- `Cmd+A`: Select all
- `Cmd+Backspace`: Delete selected
- `Cmd+N`: New folder
- `Space`: QuickLook preview
- `Enter`: Rename

---

## Background Operation (iOS)

- **Background App Refresh**: Scheduled syncs can run in the background
- **Background Processing**: Long syncs continue when app is backgrounded
- **Push Notifications**: Get notified when background syncs complete
- **Background Audio/Video**: Cached media continues playing when app is backgrounded (see Media Gallery section)
- **Lock Screen Controls**: Control playback from lock screen and Control Center

---

## Performance Features

- **Parallel Transfers**: Multiple files transfer simultaneously
- **Chunked Uploads**: Large files are uploaded in chunks for reliability
- **Resume Support**: Interrupted transfers can be resumed
- **Caching**: Intelligent caching for faster repeat access
- **Lazy Loading**: Directories load progressively for large folders

---

## Notifications

- **Sync Complete**: Notification when scheduled syncs finish
- **Sync Failed**: Alert when syncs encounter errors
- **Transfer Progress**: Optional progress notifications for large transfers

---

## Privacy & Security

- **Local Processing**: All file operations happen on-device
- **Secure Credentials**: Cloud credentials stored in system keychain
- **No Telemetry**: No usage data collected or transmitted
- **App Group Sharing**: Secure data sharing between app and extensions
