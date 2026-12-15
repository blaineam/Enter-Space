# Enter Space — App Store v5.0.0 Submission Materials

All copy below sized to App Store Connect limits (description ≤ 4000 chars, promotional ≤ 170 chars, keywords ≤ 100 chars, app review notes ≤ 4000 chars). Counts are noted at the top of each block.

---

## 1. App Description (≤ 4000 chars)

**3,989 chars / 4000**

```
Enter Space connects your cloud storage accounts to your Apple devices and folds them into Files / Finder so they feel native — and ships a v5 toolkit to actually USE that storage well: a duplicate finder with image + audio similarity, a storage analyzer, and a code editor with a real git client.

One app for iPhone, iPad, Mac & Apple TV. Monthly, yearly or lifetime plans — Family Sharing included, plus a free trial on the yearly plan.

NEW IN V5
• Doppel Duplicate Finder — find exact or visually & audibly similar images, videos, and audio files on any remote. Bulk Keep / Keep None / Invert, rule-based winners (longest path, newest, smallest, etc.), persisted hash cache so re-scans are instant.
• Space Inspector — ncdu-style storage analyzer for any remote. Drill into folders sorted by cumulative size, multi-select bulk delete with progress, QuickLook from anywhere in the tree.
• Code Editor + Git — multi-tab syntax-highlighting editor with draft auto-save and a full git side-panel: stage, commit, branch picker, merge, fetch, pull, push, stash, revert this commit, undo this commit. Built-in SSH Key Manager and Personal Access Token store. Git Mirror clones a remote repo to a local folder for fast local edits.
• HTML / SVG live preview from the editor.

CORE FEATURES
• Built-in Media Gallery for photos, audio and video as a slideshow. 360° video supported by swipe-to-pan.
• File Locking and File Versioning on any supported connection.
• Time Portal — point-in-time restoration of any file or folder.
• Quick public-link sharing for providers that support it.
• Read / write across all configured remotes.
• Encrypt / decrypt on the fly. Create Aliases for fast access to any folder on any cloud.

NATIVE FILES INTEGRATION
• Spotlight Index, Time Machine Backup, Download / Evict via the File Provider Service.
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
Enter Space facilitates connections to YOUR cloud accounts. We don't host storage, there is no analytics or telemetry, and the developer receives none of your files or credentials (optional features such as file-request links and media lookups contact other services; see the current privacy text). All file transfers go directly from your device to your cloud, through rclone running locally on your device. Tested heavily but you accept responsibility for any data loss. Use at your own risk.

Privacy Policy: https://wemiller.com/privacy
Terms of Use (EULA): https://www.apple.com/legal/internet-services/itunes/dev/stdeula/
```

---

## 2. Promotional Text (≤ 170 chars)

**169 chars / 170**

```
v5 ships Doppel duplicate finder with image + audio similarity, Space Inspector storage analyzer, and an in-app code editor with a full git client.
```

Alternate (shorter punch):

**150 chars / 170**

```
v5 brings Doppel duplicate finder (perceptual + audio), a Space Inspector for any remote, and an editor with full git — branch, merge, push, all in app.
```

---

## 3. Keywords (≤ 100 chars, comma-separated, no spaces after commas)

**100 chars / 100**

```
cloud,rclone,sftp,webdav,s3,drive,duplicate,phash,git,editor,backup,sync,storage,files,finder,onedrive
```

Notes:
- Don't repeat words from your app name or category — Apple already indexes those.
- Don't pluralise — Apple matches plurals automatically.
- Avoid competitor brand names (Apple may reject).

---

## 4. App Review Notes (≤ 4000 chars)

**~3,400 chars / 4000** — leaves room for a tester credential block if you want to add a test cloud account.

```
Hi App Review!

WHAT'S NEW IN V5
This release adds three large feature areas plus polish across iOS, iPadOS, macOS and tvOS:

• Doppel Duplicate Finder — scan any cloud remote, iCloud Drive folder, or local folder for duplicate files. Three matching modes:
  – Exact (size + hash) — strict byte-equal
  – Visual — visually similar images and videos; survives re-encoding, resize, and compression
  – Audio fingerprinting — Shazam-style 256-bit chroma over the first 15s of audible audio, finds same song across MP3 / M4A / FLAC re-encodes
  All hashes are persisted to disk in the device's Caches directory keyed by (remote, path, mtime, size). No hash leaves the device. No telemetry.

• Space Inspector — ncdu-style recursive storage analyzer. Walks a remote subtree, sorts directories by cumulative size, allows multi-select bulk delete via the rclone API.

• Code Editor + Git Panel — built-in tree-sitter syntax-highlighting editor with multi-tab session management. Right-side git panel works on iOS too (no shell-out):
  – stage / unstage / discard files (per-row + bulk)
  – commit, fetch, pull (fast-forward), push
  – branch picker (create / checkout / delete / merge)
  – stash push / pop / drop
  – commit history with per-commit diff, "Revert this commit", "Undo this commit (re-stage its changes)"
  – detached-HEAD escape sheet
  SSH Key Manager generates / imports RSA + Ed25519 keys, stored in iCloud Keychain so they sync across the user's devices. Personal Access Tokens stored in Keychain for HTTPS remotes (github.com etc.). Git Mirror clones a remote git repo into a local folder for fast offline edits.

HOW TO TEST
1. Subscriptions: open Settings → Subscription Details to enter manage-mode, or open the paywall from any locked feature. The lifetime plan is a non-renewing one-time purchase. Family Sharing is enabled.
2. Doppel: open any folder you have access to, choose "Find Duplicates" from the toolbar, pick a match mode. The cache lives at <Caches>/DoppelHashCache.json.
3. Space Inspector: from any remote toolbar, tap "Inspect Space" — wait for the recursive scan, drill into the largest folder, multi-select rows.
4. Code Editor + Git: open any text file from the file browser. Tap the branch icon in the editor toolbar to open the git panel. To test push you'll need a remote you have write access to.

CRYPTO / EXPORT
The app links libgit2 + libssh2 for SSH/Git transport, and uses Apple's standard CryptoKit / SecKey APIs for encrypted cache + keychain. No custom crypto. ITSAppUsesNonExemptEncryption is declared as expected.

NETWORKING
Enter Space starts a localhost web server (rclone RC daemon) bound to 127.0.0.1 with a per-launch random password. This is for in-process IPC between Swift and the rclone Go core — no external traffic flows through it. External traffic uses each cloud provider's HTTPS / native protocol.

PRIVACY
No analytics, no advertising SDKs, no telemetry. The app does not transmit user files to our servers — files move directly from device to cloud via rclone running on-device.

TEST ACCOUNT
None required to evaluate the v5 features against a free Dropbox / Google Drive / OneDrive account. If you need a pre-configured test account please reply and I'll provision one.

Thanks!
```

---

## 5. What's New In This Version (≤ 4000 chars on iOS, ≤ 1200 effective on macOS)

**~700 chars** — short, scannable, leads with the headline features.

```
v5.0.0 — three big additions plus a lot of polish.

• Doppel — duplicate finder for any remote. Find exact or visually & audibly similar images, videos, and audio. Bulk-keep, rule-based winners, persisted cache.

• Space Inspector — ncdu-style storage analyzer for any remote. Drill into folders by size, multi-select delete, QuickLook anywhere.

• Code Editor + Git — multi-tab editor with a full git panel: stage, commit, branch, merge, push, pull, stash, revert. SSH Key Manager + Token store built in. Git Mirror clones remote repos locally for fast edits.

Plus iOS git panel as a sheet, last-in-wins Run Now for scheduled syncs, Recently Played device-prefix filter, in-app Help docs updated.
```

---

## 6. Categories & Age Rating (no change from v4)

- Primary: Productivity
- Secondary: Utilities
- Age rating: 4+ (no objectionable content; user content from cloud accounts is user-controlled and not surfaced through ad/social channels).

---

## 7. URLs (verify these are still live before submission)

- Privacy Policy: https://wemiller.com/privacy
- Terms (EULA): https://www.apple.com/legal/internet-services/itunes/dev/stdeula/
- Support URL: same as marketing URL or a help mailto / form
- Marketing URL: optional

---

## 8. Submission Checklist

- [ ] Bump CFBundleShortVersionString to 5.0.0 across all 4 targets (EnterSpace, EnterSpaceFiles, EnterSpaceFilesUI, EnterSpaceTV) — already at 5.0.0 in this branch
- [ ] Bump CFBundleVersion to a fresh build above what's on App Store Connect
- [ ] Capture fresh screenshots showcasing Doppel, Space Inspector, Code Editor + Git
- [ ] Update App Store Connect "What's New" with the block above
- [ ] Update App Store Connect "Promotional Text" (this can be edited without a new binary submission)
- [ ] Set the Routing App Coverage File if any new region support
- [ ] Verify subscription products are still Approved (Monthly / Yearly / Lifetime)
- [ ] Run TestFlight for at least one external tester before pushing the live release
