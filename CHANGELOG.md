# Changelog

All notable changes to Enter Space. Versions follow [Semantic Versioning](https://semver.org).

## [8.1.1] - 2026-12-31

**Fixed on Windows, Linux and the direct Android app**
- Paid features come back by themselves after your computer was off for weeks.
- If you paid for a plan and closed the window, pressing Buy again finds that payment instead of starting another.
- Very large pictures no longer slow down or stop the app.
- The Lifetime code field is hidden until the Mac and iPhone app can create codes.
- Released builds always use the live license service.
- The privacy notes describe buying outside the App Store.

## [8.1.0] - 2026-12-31

**Fixed on Windows, Linux and the direct Android app**
- The plans screen said the monthly plan starts with a free trial. It doesn't: only the yearly plan has free days, and the monthly one is charged when you buy it. Each plan now says exactly what you pay and when.
- The yearly plan shows the day of the first payment before you start. While the free days run, the Packs card shows that day, and the app reminds you two days before.
- Where to cancel or ask for your money back is now on the plans screen and the Packs card.
- A payment is no longer lost when the app closes before it is confirmed: the app picks it up by itself.
- A slow license check can no longer replace a key you entered in the meantime.

## [8.0.0] - 2026-12-29

The Windows, Linux and Android apps are now simply Enter Space. They were "Enter Space Light". Your settings, drives and sign-ins stay as they are.

**New**
- Photos, Music and Theater for the files in your storage, Space Inspector to see what takes up space, and Doppel to find duplicates. These are paid.
- Get link makes a public share link for a file or folder, on storage that supports it.
- The settings window shows which storage account is the free one, and lets you switch it once a day.

**Free and paid**
- Free: one storage account, with drives, browsing, encryption and restores, plus two saved copy, sync or move jobs that you can each run once a day.
- Paid and optional: more accounts, schedules, versioned backups, and the libraries and tools above. You pay on a Stripe page in your browser, and one licence covers up to 10 devices.
- Drives and jobs you already set up keep working.

**Changed**
- Windows drives always use the cloud files support built into Windows. The WinFsp option is gone.
- Security fixes from Go 1.27.5.

## Technical details of 8.0.0

- Google Play edition: it is free only and no longer hints at anything else. Packs, plans, licence entry, the library and tool tabs, schedule controls and the backup wizard are not in it, and where a limit applies it says so in one plain line, such as "Enter Space works with one storage account at a time. You can switch it once a day." The limits are the same as before. The Play listing now describes only what this edition does, in all nine languages. Fixed on the way: the Play build script never marked the build as the Play edition, so a bundle made with it would have offered purchases. The direct Android app, Windows, Linux and Apple are unchanged. Go and node tests cover both editions, and CI builds a Play bundle and checks it.

- Security: Windows, Linux and Android are now built with Go 1.27.5, which fixes standard-library flaws in HTTP, multipart and JSON handling.

- Windows, Linux and Android: **Get link** on each remote makes a public share link for a file or folder (like Share link on Apple) on storage that supports it. The one-free-account rule applies; Go test covers the free, paid and unsupported cases.

- Windows, Linux and Android: the settings window now shows which storage account is the free one, lets you switch it (once a day, with the wait shown), and labels what is paid (and optional) in the sync dialog. New `docs/PARITY.md` lists what the Apple app has that these apps still lack, in priority order.

- Rename: the Windows, Linux and Android apps are now simply **Enter Space**, the same name as on Apple (they were "Enter Space Light"). New name in the window titles, Start menu and installer, the Microsoft Store package and listings (all 9 languages), the Android app and Play listing, the Linux package (`enter-space`, which replaces `enter-space-light`) and every release file name (`EnterSpace-<version>-…`). Unchanged on purpose so existing installs keep working: the Store package identity, the settings and data folders, the sign-in (Run) entry, the keychain item, the licensing product id and the Android package id.

- Apple security fixes: SSH key passphrases now use PBKDF2-HMAC-SHA256 (600,000 rounds, random salt) in a versioned format, and keys saved earlier still unlock and are upgraded to the new format the first time they are unlocked; the TMDB API key is stored only in the iCloud Keychain, never in app-group defaults or iCloud key-value storage (older values migrate automatically). Tests for the passphrase format and legacy fallback.
- Apple code-scanning fixes: a File Provider version component over the system limit is now cut by bytes, so non-ASCII text can no longer exceed it; Doppel refuses a listing entry with a `..` component instead of following it outside an alias folder. Tests for both.
- Code-scanning fixes: least-privilege `permissions` on the Apple core and notices workflows; fake-remote copy confined to its destination root; `StartAsync` bounds its parameter count; daemon login cookie is `Secure` over TLS or `X-Forwarded-Proto: https`; fpe-test failure pages escape the exception text; scrypt key-cache filenames now use PBKDF2 (existing cached keys are recomputed once).
- One repository for every platform, under the AGPL-3.0: `apple/`, `go/` (the engine shared by Windows, Linux and Android), `windows/`, `linux/`, `android/`. Each platform has its own CI, run only when its folder changes; one version number (8.0.0) covers every platform. The Go module path is now `github.com/blaineam/enter-space/go`. Enter Space is now simply Enter Space on every platform (the Windows data folder, settings and Store identity keep their old names so nothing is lost on update). Earlier entries below are from the Windows, Linux and Android editions' own version history.


- Free tier (owner decision 2026-12-14, same on Apple, Windows, Linux and Android): the free app is a single-remote cloud mount. It works with **one storage account** (any number of encryption and alias layers on it), and up to two saved manual copy, sync or move jobs between that account and local folders (more jobs are paid), each run by hand at most once a day (more often is paid). A second account, versioned backups (paid "sync") and everything that runs by itself, meaning interval, daily, at-start and drive-plugged-in runs (paid "automation"), are paid features. They are optional; paid licences unlock all of them, and reading, downloading and Time Portal restores stay free. The free account can be changed once a day, and deleting it does not free the choice for a day. If a subscription is not renewed, one storage account stays usable (the first, unless you choose; changeable once a day), the others are hidden and remembered, a banner explains it, and renewing brings them back. **Everything you have already set up keeps working**: drives and jobs that exist when this version first starts are kept as they are (they cannot be pointed at a new account or gain a schedule). The Google Play build is the free tier only, with no purchase and no licence entry. Rules and tests in `internal/entitle`; the gap map, the open-source note and the owner decisions are in `docs/FREE-TIER.md`.

- Licensing now points at the live service: `internal/license/endpoints.json` ships `active: "live"` (pinned live signing key), so a shipped build offers real purchases. Tests expect live; `LICENSING_ENV=test` still selects the test service for developers.
- `server/license-worker` (Lemon Squeezy / Paddle) is marked superseded and stays undeployed: Windows licensing runs on the shared Licensing service. README, `wrangler.toml` and docs updated; code and test vectors kept.
- Security (license worker, 2026-12-14 audit): the Miller Suite Ultimate routes now require Apple's marker extensions on the signing chain (leaf and intermediate), reject a non-CA certificate acting as an issuer, and check certificate validity dates; Apple Sandbox/TestFlight subscriptions no longer unlock Ultimate unless `SUITE_ALLOW_SANDBOX=1` is set (testing only); the Lemon Squeezy and Paddle webhooks refuse to verify against an empty secret, and a Lemon Squeezy test-mode order never mints or revokes a key. Tests for each in `server/license-worker/test/`.
- The Windows drive is the built-in Cloud Files drive only; the WinFsp option is gone.
- Packs and licenses: offline-verified keys, Settings → Packs, `esl license`, a license worker for Lemon Squeezy and Paddle. See docs/PACKS-AND-LICENSES.md.
- New pack: **Space Inspector** (what is using space, folder by folder, with delete) and **Doppel** (duplicate finder: exact matches from the storage's own fingerprints or a download for storage without them, and look-alike pictures by perceptual hash; delete never removes the last copy). Both read through rclone, so they work on any remote; locked, their routes answer 402 and their tabs show the pack. Every paid screen carries the optional-support note in nine languages.
- New packs: **Photos** (timeline by year and month, albums by folder, viewer and slideshow, small cached previews), **Music** (artists, albums, search, playlists, gapless-enough queue, seeking without downloading) and **Theater** (movies and shows with posters, `.nfo` details, resume and continue watching). Each indexes one storage folder by reading listings, remembers the index between runs, and serves only files that index found. Names come from folders and file names; embedded tags and online metadata are not read yet.
- Parity with the Apple app: Theater shows subtitle tracks from `.srt`/`.vtt` files beside a video and has search; Music reads embedded tags (mp3, m4a, flac, ogg) and keeps a Recently played list with play counts; Doppel remembers fingerprints between scans (unchanged files are not downloaded again) and has Invert and Keep all; Space Inspector can select every item in a folder.
- Purchases: Windows is **one plan** like Apple, a monthly or yearly subscription with a 7-day free trial that unlocks every pack on up to 10 computers. The Packs card and each locked tab start the checkout (the trial terms are shown first), the app claims the licence for this computer and keeps it refreshed, and lists the computers so one can be removed when the limit is reached. Mac/iOS Lifetime owners redeem a one-time code instead. Purchases stay off until the service is switched to live.
- Listing a big library is faster (six folders at a time) and Doppel hashes and downloads six files at a time. Tested against a simulated cloud (`internal/packs/cloudsim`: WebDAV with latency, a bandwidth cap, rate limiting with 429, 503s, a 20,000-photo archive and a real video), through real rclone.

## [0.3.0] - 2026-12-10

- New (Windows): drives now use the **cloud files support built into Windows** by default, the same feature OneDrive uses. There is no driver to install, no permission prompt during setup, and no third-party licence involved. A drive is still a drive letter, or a folder if you prefer.
  - Files download when first opened and stay on the PC until you use **Free up space** in the drive’s File Explorer sidebar entry. Changes upload on their own.
  - **Deleted files are kept on the server** for 30 days by default, with a **Deleted files** window to restore or permanently remove them. You can change the time or turn this off; with it off, deleting is permanent and Explorer offers no cloud commands.
  - A file changed both here and on the server is kept twice. Deleting is refused if the file changed on the server since you saw it. Removing a drive or uninstalling keeps files that were never uploaded.
  - Needs Windows 10 version 1709 or later, on an NTFS disk.
- Changed: a sync with the `delete_excluded` option now stops if its destination holds deleted files. The sync options `include`, `include_from`, `filter_from`, `_config` and `_filter` are now refused, because they could let a sync delete backup records and deleted files. Use filter rules instead.
- Changed (Windows): **WinFsp is optional and no longer included in the installer.** The streaming drive it powers is still there: edit a drive and choose **Streaming, with WinFsp**. **Existing drives switch to the built-in type when you update**; choose the streaming type if you want the old behaviour.
- Android: targets Android 16 (API 36); the Back gesture works the same.

## [0.2.3] - 2026-12-09

- New: **Open source licenses**, with the full license text of every library Enter Space uses, in the app and in every download (Windows, Linux and Android). The list is generated from the dependency files and checked on every build.
- Security hardening: restoring a backup now refuses any file whose recorded path is absolute or contains `..`, so a tampered backup listing on the destination cannot write outside the restore folder.
- Security hardening: the local control page accepts cross-origin hints only from its own port, drive names `.` and `..` are rejected, and GitHub Actions are pinned to commit hashes.

## [0.2.2] - 2026-12-02

- Security hardening: the backup cache now rejects any backup or file name that is not a single plain name, so a crafted name in a backup can't point outside the cache folder.
- Updated the Android build tools (Gradle, Android Gradle Plugin, Kotlin) and the Go dependencies. The apps work the same as in 0.2.1.

- Fixed: the backup's local manifest cache now refuses backup ids and file names that are not a single plain name, so a bad listing from the destination cannot make it write outside its cache folder.
- Android build tooling: Gradle 9.9.3, Android Gradle Plugin 9.5.3 (built-in Kotlin) and Kotlin 2.4.21. No change to the app.

## [0.2.1] - 2026-11-27

- Fixed (Linux): Enter Space could freeze for good if a sync or backup used one of its own drive folders as the source or destination. Once frozen, it couldn't be closed, not even with `kill -9`. This could happen in every earlier version. It comes from how Go and the FUSE library work together, so the Linux build now uses a small patched copy of `bazil.org/fuse` (see `third_party/bazil-fuse/ENTER-SPACE-LIGHT.md`).
- The Windows and Android apps work the same as in 0.2.0. Linux users should update.

## [0.2.0] - 2026-11-26

- New: **Android** (8.0 and later, arm64), as an APK to install directly rather than from Google Play.
  - Each drive appears in the Files app and in other apps' open and save screens. Apps read, seek, edit in place and append through real file descriptors backed by rclone's cache; changes upload in the background.
  - A background service keeps drives available and runs schedules, starts with the phone, and keeps the processor awake only while something is transferring.
  - Scheduled syncs wait for Wi-Fi unless you allow mobile data, can wait for the charger, and run once when allowed. Syncs you start yourself run immediately.
  - The backup wizard and Time Portal work on the phone's shared storage and USB drives, with Android skip lists. Back up to a cloud remote, a USB drive or a folder.
- Fixed (all platforms): skip rules written as `**/name` never matched at the top of the source, so backups included things they should have skipped there, such as `$RECYCLE.BIN` at the root of a drive, or a `node_modules` folder directly inside the backed-up folder. No files were lost. Files copied that way earlier stay in the backup; delete them there if you don't want them.

## [0.1.1] - 2026-11-25

- Fixed (Windows): drives set to an automatic letter never connected on a PC with a disconnected network drive ("failed to mount FUSE fs: mount stopped before calling Init"). The disconnected drive's letter, usually Z:, looked free, so the app tried it again and again. Enter Space now picks the letter itself, skips every letter Windows already has (including disconnected and remembered network drives), and tries another letter if one fails.

## [0.1.0] - 2026-11-24

First version, for Windows (x64, Arm) and Linux (x86_64, arm64).

- Backups: a five-step wizard (what, where, what to skip, when and how long, review) for your user folder, chosen folders or a whole drive, to a cloud remote, a USB drive or a folder. It can set up a second copy.
  - Old versions of changed and deleted files are kept in dated folders.
  - Retention never removes the last copy of a file.
  - A delete guard stops runs that would empty or gut the backup.
  - Health alerts cover backups that never finished, keep failing, missed their schedule, or have copied nothing for weeks.
  - Windows and Linux skip lists cover caches, temp files, system files, browser caches, other cloud apps' folders, and optional developer and game folders. Mounted drives inside a backed-up folder are never followed.
- Time Portal: browse any backup as it was at any earlier run, with deleted, changed and unchanged files marked, and restore files or folders to where they were (keeping newer copies) or into another folder.
- Every sync and backup keeps `.enterspace/` folders (backup run records, app caches) out of the transfer, as the first rule, so a mirror never deletes a backup's own records. With `delete_excluded` set, records rclone moves aside are copied back after the run.
- Backup run records use the same on-disk format as Enter Space for Apple platforms, so a backup made by a Mac, iPhone or iPad opens in Time Portal here. Compatibility is checked in both directions against the Apple app's own code.

- Mount any rclone remote as a Windows drive letter (WinFsp, network-drive mode) or a Linux folder (FUSE 3), usable from every app and shell.
- Drives connect at sign-in, are health-checked every 30 seconds, re-checked after sleep, and remounted with backoff when they fail. Stale FUSE mounts left by a crash are cleaned up.
- Automatic per-provider tuning: full VFS caching sized from free disk space, a 5-second write-back with retries, rate limits for Drive-class providers, parallelism for object stores, and tuning that follows crypt and alias remotes to the real backend.
- Sync jobs (copy, mirror, move, two-way) that run every N minutes or hours, daily at a set time (catching up after sleep), at sign-in, or when a particular USB drive is connected. Filters, per-job rclone options, live progress, history, and automatic retries after 1, 5 and 15 minutes.
- Settings window for drives, syncs, remotes (rclone's own setup flow, including browser sign-in), `rclone.conf` editing with backup and validation, bandwidth limits and cache size.
- Encrypted `rclone.conf` support, with the password optionally kept in Windows Credential Manager or the Linux keyring.
- Tray icon with drive and sync status, quick connect/disconnect, run-now, and an alert badge.
- `esl` command line: status, connect/disconnect, run/stop syncs, autostart, quit, and the full rclone CLI as `esl rclone`.
- Windows installer (per-user; installs WinFsp only if needed), portable zips, `.deb`/`.rpm` packages and a no-root Linux tarball.
