# Enter Space — App Store metadata

<!-- Pulled from App Store Connect. Edit, then: rocket meta Enter Space -->

## name
Enter Space

## subtitle
Bring Your Cloud Files Closer!

## description
Enter Space connects your cloud storage accounts to your Apple devices and folds them into Files / Finder so they feel native — and ships a v5 toolkit to actually USE that storage well: a duplicate finder with image, video & audio similarity, a storage analyzer, and a code editor with a real git client.

One app for iPhone, iPad, Mac, Apple TV & Apple Watch.

SUBSCRIPTION REQUIRED
Enter Space needs an in-app purchase to use: a Monthly or Yearly auto-renewing subscription, or a one-time Lifetime purchase. Every feature described below is included with any of them; nothing is sold separately. New yearly subscribers start with a 7-day free trial, and Family Sharing is supported.

THE V5 TOOLKIT
• Doppel Duplicate Finder — find exact or visually & audibly similar images, videos, and audio on any remote. Bulk Keep / Keep None / Invert, rule-based winners, persisted hash cache so re-scans are instant.
• Space Inspector — ncdu-style storage analyzer: drill into folders by cumulative size, multi-select bulk delete, QuickLook anywhere in the tree.
• Code Editor + Git — multi-tab syntax-highlighting editor with a full git side-panel (stage, commit, branch, merge, pull, push, stash, revert), SSH Key Manager, token store, Git Mirror local clones, and HTML / Markdown live preview.

CORE FEATURES
• Built-in Media Gallery for photos, audio and video as a slideshow. 360° video supported by swipe-to-pan.
• File Locking and File Versioning on any supported connection.
• Time Portal — point-in-time restoration of any file or folder.
• Quick public-link sharing for providers that support it.
• Read / write across all configured remotes.
• Rename many files at once — select two or more, choose Rename All, and build the new names from a pattern ({name}, a {n} counter, {ext}) or find & replace, with a live old → new preview that flags collisions before anything is touched.
• Encrypt / decrypt on the fly. Create Aliases for fast access to any folder on any cloud.
• Widgets for iPhone, iPad & Mac — Photo Slideshow, Storage Dashboard, Bandwidth and Sync Status — plus a used/free capacity bar on every storage location.

NATIVE FILES INTEGRATION
• Spotlight Index, Time Machine Backup, Download / Evict via the File Provider Service.
• Mac: a file system extension can mount your remotes as a real volume that Finder and Terminal see — switch a remote on or off and the volume updates in place.
• In-app remote file browsing, local bookmarks, cross-remote file ops.
• Accepts files from other apps via the share sheet and Open With.

AUTOMATION
• Schedule sync tasks (copy, move, sync, bisync, photos backup) with rich triggers — including App Intents.
• Run Now from the context menu — last-in-wins, no waiting on the queue.

SUPPORTED CLOUDS
Dropbox, Google Drive, Microsoft OneDrive, pCloud, Box, Mega, Microsoft Azure Files, Microsoft Azure Blob Storage, Backblaze B2, Amazon S3-compatible storage, Google Cloud Storage, and many more rclone backends.

PROTOCOLS
FTP, SSH / SFTP, HTTP, WebDAV, SMB / Samba.

Built on the open-source rclone project. You can drop in an rclone.conf to configure any backend rclone supports. You choose which remotes appear in Files / Finder.

SECURITY
A local web server with a rolling password runs on the device for local-only communication. External traffic uses each provider's standard secure protocol. SSH keys live in iCloud Keychain and ride between your devices.

PRIVACY
No accounts, ads, analytics or crash reporting: the developer receives none of your files or credentials. Files go from your device straight to the services you connect, through rclone running locally. Optional features contact other services: file-request links use a connection relay, and media details come from TMDB, MusicBrainz or Discogs. Keep a separate backup of anything you cannot lose.

Privacy Policy: https://wemiller.com/privacy/#enterspace
Terms of Use (EULA): https://www.apple.com/legal/internet-services/itunes/dev/stdeula/ | wemiller.com/terms/#enterspace

## keywords
cloud,rclone,sftp,webdav,s3,drive,duplicate,git,editor,backup,sync,storage,files,finder,onedrive

## promotional_text
Your cloud storage, native in Files & Finder — plus a duplicate finder, storage analyzer and git editor. Subscription or Lifetime; 7-day free trial on the yearly plan.

## whats_new
Version 7.12.3

Fixed: Enter Space could freeze with the spinning beach ball and use a lot of processor and memory for a while after launch. It now skips backup history it already has and does the rest in the background.

Fixed: syncs that run on file changes now keep the earlier copy of a file they replace or delete in version history (one copy per hour).

Fixed: old versions are now removed from large backups once they pass the time you set.

Improved: Continue Watching keeps TV shows, continuing with the last or next episode.

New: Shift-click selects a range of files.

## whats_new_ios
Version 7.12.3

Improved: a sync you start with Run Now keeps running after you switch apps or lock the screen (iOS 26 and later). iOS shows a progress pill while it runs.

New: an encrypted remote, or any remote that lives in a folder on your iPhone or on a connected drive, can now be switched on for Files, so you can browse and open it there.

New: “Keep Empty Folders” in a sync’s advanced options also creates folders that hold no files at the destination. Off by default.

Fixed: folders you created, and files you moved, renamed, copied, uploaded or deleted in Enter Space, could keep showing the old listing in Files. Enter Space now tells Files about each change right away.

Fixed: a file you downloaded in Files could keep showing its old copy after it changed on your storage. Enter Space now checks for changes whenever Files starts it, whenever the app opens and on each background refresh, and tells Files about the new version.

New: a “Check for Changes” Shortcuts action. Run it from an automation, for example when you open an app that edits your files, to refresh your copies in Files.

New: Terms of Use and Open source licenses, in Help under Terms & Licenses. Before your first manual Sync, BiSync or Move, Enter Space now shows a one-time reminder that these tasks can delete files and asks you to keep a separate backup. Scheduled runs are never interrupted.

Updated: the privacy text in Help now describes exactly what is and is not sent.

Fixed: files and folders dragged onto a remote are no longer ignored.

Fixed: old versions are now removed from large backups once they pass the time you set.

Improved: Continue Watching keeps TV shows, continuing with the last or next episode.

## whats_new_tvos
Version 7.12.3

• Continue Watching now works with TV shows: it picks up the episode you watched last, or the next one, and opens the right season.
• A video or song that can’t play now says why, with Try Again and Close, instead of a black screen.
• Artwork, libraries and the photo library load and stay saved on your Apple TV.
• Better protection for your saved remotes and watch history.
• Terms of Use and open source licenses are easier to read.

## marketing_url
https://wemiller.com/apps/enter-space/

## support_url
https://wemiller.com

## privacy_policy_url
https://wemiller.com/privacy/#enterspace

## review_notes
Enter Space is an rclone‑based client for connecting YOUR own cloud storage accounts (Dropbox, Google Drive, OneDrive, Amazon S3, SFTP, WebDAV, and many more) and exposing them in the iOS Files app / macOS Finder.

There is no Enter Space account or login. Connections to storage providers go directly from the device to the provider via rclone running locally on the device. Optional features contact other services: file-request links use a connection-setup relay (setup messages only), and the Theater and music tools look up details from TMDB, MusicBrainz and Discogs with the user's own keys when those features are used.

To test:
1. Tap the + button in the top‑left and choose "Add Remote Storage", then pick a provider and sign in with your own account (OAuth or username/password). You can also drop in an rclone.conf to pre‑configure any backend rclone supports.
2. Tap the new remote in the Storage list to browse, upload, and download files.
3. (Optional) Settings → File Provider to expose enabled remotes in the Files app / Finder.

Notes:
• The app runs a local‑only (loopback) web server with a rolling password for on‑device communication between the app and its extensions; it is not reachable off‑device.
• A subscription unlocks premium features; a 7-day free trial (yearly plan only; Monthly and Lifetime have no trial) and Family Sharing are available.

If you would like a pre‑configured test account or have any questions, email apps@wemiller.com and we will respond quickly.

## availability
<!-- Store policy — applied by: rocket territories "Enter Space" --apply
     (_shared/rocket/docs/compliance.md)
     Available in the EU as a non-trader (owner call 2026-09-09). Trader status stays
     undeclared because it would publish a home address; the owner accepts that Apple may
     remove the app from the EU rather than withdrawing it pre-emptively.
     Encryption is exempt (plist NO), so no ANSSI filing applies and France rides with the EU. -->
exclude:
new_territories: yes

## price
<!-- Base-territory (USA) customer price — applied by: rocket price "Enter Space" --apply -->
free
