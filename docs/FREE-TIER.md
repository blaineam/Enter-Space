# Free tier, paid features, and the gap map (all platforms)

Owner decision, 2026-12-14. The same structure on Apple (iOS, macOS, tvOS, watchOS), Windows, Android and Linux.

- **Free:** a single-remote cloud mount. ONE storage account ("remote"), with optional encryption (crypt layers and aliases on it do **not** count as more remotes), basic File Provider / drive integration for it, and up to **two saved manual** copy/sync/move jobs between that account and local folders (more jobs are paid; each job can be run by hand **once a day**, running it more often is paid; the remote limit applies to them too: one source, one destination, and each is a local folder or the free account). Reading, downloading, browsing and restoring your own data is free, always. Encryption itself is never gated.
- **Paid:** a second remote, every power tool (including the macOS FSKit Finder volume), versioned backups, and **all automation** (nothing that runs by itself is free: scheduled and background sync, Photos auto-backup, watched folders, run-at-start, run-when-a-drive-is-plugged-in, App Intents triggers).
- **Changing the free account is limited to once a day**, so one account cannot be rotated through many.
- Paid features are always labelled paid, described as optional, and the paywall carries the optional-support note (funds new features and the fixes each new device and OS needs; one person, 24+ apps, spare time; the free app stays free). No prices in the app text or this repo: prices come from the store (StoreKit) or Stripe at purchase.
- Purchases: Apple = StoreKit. Windows, Android sideload and Linux = Stripe through the Licensing service (`enterspace-light`, licence `ESL1…`, checked offline, refreshed about every 14 days, 7 days offline grace). No Google Play Billing anywhere.

Status: the owner answered the first round of questions on 2026-12-14; this document reflects those answers. Nothing shipped, nothing pushed. Items marked **OWNER** are still open.

## How "one remote" is counted

The rule is in code twice, with the same cases in both test suites: `internal/entitle` (Go: Windows, Linux, Android) and `EnterSpaceShared/FreeTierRules.swift` (Apple). Both have the same test table.

1. A path such as `secret:docs/a` is resolved to **the storage accounts it really talks to**:
   - `crypt`, `alias`, `chunker`, `compress`, `hasher`, `cache` resolve to what they wrap (followed through any depth, loops are cut).
   - `union` and `combine` resolve to **every** upstream, so a union of two accounts is two accounts.
   - A `local` remote or a plain folder path (`/mnt/usb`, `C:\Backup`) is **not** a remote: a USB drive or the home folder is not a storage account.
   - An on-the-fly remote (`:s3,provider=AWS:bucket`) counts as its backend; `:crypt,remote='x:':` follows `x:`.
   - A name that is not in the config counts as a remote (a typo cannot dodge the rule).
2. **The free account is pinned the first time one is used** (`Prefs.FreeRemote` and `FreeRemoteSince` on Windows/Linux/Android; app-group setting on Apple). After that, any path whose accounts are not exactly that one needs the paid "more remotes" feature. Crypt over a second account is the second account.
3. **Bypass protection.**
   - The pin can be changed **once every 24 hours** (`PUT /api/free-remote`; 429 with the time it may next change). Choosing a crypt layer pins the account under it.
   - Deleting the pinned account (or renaming it) does not free the pin: it stays enforced for 24 hours, then may be pinned again. Delete-and-recreate is not a free swap.
   - A crypt, alias, union or combine over a second account counts as that account; a typo or a missing name counts as a remote.
   - Honest limits: the app cannot tell that a `local` remote points at a mounted network share, or that two accounts have the same login. The settings file can be edited by hand. The goal is a fair free tier, not DRM (see the open-source section).
4. Where it is enforced (Go): creating or retargeting a drive, creating or editing a job, running a job (a lapsed licence cannot keep syncing a second account), and creating a remote in the Remotes tab. A drive on an uncovered account (a subscription that was not renewed) is **hidden**: disconnected, unlisted, remembered. Editing `rclone.conf` by hand is not blocked; the rule applies when the account is *used*.

## What counts as automation (all paid)

| Trigger | ES Light (Go) | Apple |
|---|---|---|
| Interval / daily / weekly schedule | `Triggers.Every`, `Triggers.Daily` | `ScheduledSyncManager` schedules, BGProcessingTask / BGAppRefresh sync |
| Run at start / login | `Triggers.OnStart` | run-on-launch syncs |
| Run when a drive is plugged in | `Triggers.OnVolume` | external volume triggers (macOS) |
| Photos auto-backup (new photos) | n/a | `PhotosBackupManager` continuous/auto |
| Watched folders | n/a | `FileChangeWatcher`, folder-change triggers |
| App Intents / Shortcuts triggers | n/a | Shortcuts "run sync" and similar (a trigger starts it, so it is automation) |
| Offline pins that keep themselves fresh | n/a | `OfflineMirrorEngine` auto refresh |
| Watch sync (automatic phone to watch) | n/a | `WatchSyncEngine` (see gap table) |

Not automation, stays free: opening a drive, **mounting automatically at login** (owner confirmed), manual upload/download/copy/move in the file manager, **up to two manual copy/sync/move/bisync jobs** (owner, 2026-12-14; limited to the free account and local folders; the third is paid, and when unpaid only the first two run; each runs by hand at most once every 24 hours, counted from when the last run started, and a refused run says when the next is allowed), Time Portal browsing and restoring.

A job started by anything other than the Run button is automation, whatever the job lists; a versioned **backup** (history, Time Portal records) is the paid "backups" feature even when run by hand. (Not asked explicitly: I treated backups as a power tool. **OWNER** may say a manual backup is free.)

## Gap map: today's gate vs target

Legend: F = free, P = paid, "all" = covered by any paid licence. Gate = where enforced today.

### Enter Space (Apple: iOS, macOS, tvOS, watchOS)

Today **there is no free tier**: `SubscriptionGateView` shows a paywall for everything unless `SubscriptionManager.status` is subscribed or grandfathered (originalAppVersion before 4.0.0 / build 525), the File Provider extension blocks on the `EnterSpace_SubscriptionActive` flag, services do not start (`startServicesIfSubscribed`), background sync checks `isUnlocked`. A 7-day trial exists on the yearly plan only.

| Feature | Today | Target | Notes / where to gate |
|---|---|---|---|
| App opens, add ONE remote, browse, upload, download, rename, delete, copy/move | locked | **F** | status `.free` lets the app and its services start (`EnterSpaceApp.startServicesIfSubscribed`) |
| Files app (File Provider) for that remote | blocked by flag | **F** (one remote) | extension gate becomes per-domain: free account allowed, others `notAuthenticated`-free read-only; `FileProviderExtension.enumerator` |
| FSKit Finder volume (macOS) | locked | **P** (owner: no FSKit in free) | `FSKitDirectMount`; basic File Provider stays free |
| Crypt layers, aliases over the free account | locked | **F** | rule above; encryption never gated |
| Second and further remotes | locked (all) | **P** `moreRemotes` | add-remote flow and domain registration; existing extra remotes open read-only if lapsed |
| Time Portal browse and restore | locked | **F** | restoring your own data |
| Photos **restore** to Photos | locked | **F** | |
| Photos **backup** (manual or auto) | locked | **P** (auto = automation) | `PhotosBackupManager` |
| Scheduled / background sync, BG tasks | locked | **P** automation | `ScheduledSyncManager` lines guarding BG tasks |
| Manual copy/sync/move/bisync tasks (up to 2 saved; free account + local folders) | locked | **F** | `AddScheduledSyncView` without triggers |
| Backup wizard / versioned backups | locked | **P** `backups` | `BackupSetupWizard` |
| Folder watching, App Intents triggers, run-on-launch | locked | **P** automation | |
| Media gallery viewing (photos/audio/video of the free remote) | locked | **F** | reading |
| Theater, Music and Photos libraries (indexed apps) | locked | **P** (owner approved) | matches Windows "packs" |
| Doppel, Space Inspector | locked | **P** | |
| Code editor + Git, SSH key manager, Git mirror | locked | **P** | |
| Serve (local web server) | locked | **P** | |
| File versioning/locking, bulk rename, public links | locked | **F** (one remote) | manual actions |
| Offline "keep downloaded" (manual) | locked | **F** | auto-refreshing mirrors **P** |
| CarPlay (streaming) | locked | **P** (owner approved) | |
| Apple Watch app and complication | locked | **P** (owner approved) | watch sync is automatic |
| tvOS: browse the free remote | locked | **F**; tvOS Theater/Photos libraries **P** (approved) | `TVPaywallView`, `TVUnlockCloudKit` |
| Widgets | locked | **F** (read-only views of the free remote) | |
| Share extension (send files in) | locked | **F** (free remote) | |

Apple work remaining after this branch: `SubscriptionManager.status` gets a `.free` case (so `isUnlocked` keeps meaning "paid"), `SubscriptionGateView` shows content for free, the FPE gate becomes per-account, each row above calls `FreeTierRules`, the paywall copy and nine-language strings, the StoreKit config stays (no price changes). It needs the Xcode build + UI check in the Hank guest or CI, which this session was not allowed to run on the host. The pure rules and their tests are done.

### Enter Space (Windows, Linux, Android; GPL)

Today (`windows-paid` branch): **free:** drives (Cloud Files on Windows, FUSE on Linux, DocumentsProvider on Android), any number of remotes, sync jobs with every trigger, backups, Time Portal, tray. **Paid:** the five packs (Theater, Photos, Music, Doppel, Space Inspector) behind `requires(feature)` with one subscription plan (monthly/yearly, 7-day trial on yearly, 10 installs) or the Mac/iOS Lifetime redeem code.

| Feature | Today | Target | Where (done in this branch) |
|---|---|---|---|
| One drive/remote, browse, copy, download | F | **F** | |
| Crypt/alias over the free remote | F | **F** | `entitle.Roots` |
| 2nd+ storage account (drive, job, new remote) | F | **P** `remotes` | `claimInto`, `configGate`; read-only fallback `mounts.Config.ForceReadOnly` |
| Manual copy/sync/move/bisync jobs | F | **F: up to 2 saved jobs**, free account and local folders only | `Runner.Allow` still applies the remote limit |
| Backups with version history | F | **P** `sync` | `createJob`/`updateJob`, `Runner.Allow` |
| Every, daily, at start, when a drive is plugged in | F | **P** `automation` | `Runner.Allow` (so the scheduler and volume watcher are covered), `createJob`/`updateJob` |
| Time Portal browse and restore | F | **F** | untouched |
| Deleted-files window (server trash) restore | F | **F** | untouched |
| Auto-mount drives at login | F | **F** (OWNER confirm) | `AutoMount` untouched |
| Theater, Photos, Music, Doppel, Space Inspector | P (packs) | **P** | unchanged; `all` licences cover the new core features too |
| Existing drives and jobs of current users | F | **kept** (see below) | `Prefs.Kept`, taken once on first start of the new version |
| Android background sync (Wi-Fi/charging holds) | F | **P** automation | same `Allow` hook (Android uses the same scheduler) |

Platform notes:
- **Android on Google Play (owner decision, December 2026):** the Play edition stays free and **never mentions a paid version**, in the app or on Play. The paid features are only in the **direct APK** (Stripe through the Licensing worker); they are not given away on Play.
  - **How it is built:** `android/scripts/build-android.sh <version> play` builds the engine with the `play` build tag, which sets `license.Distribution` to `play` and embeds only the Play edition's window files. (Until 2026-12-28 this document said a linker flag did it, but the script never passed one, so a Play bundle would have been the direct edition, purchases included.)
  - **Same limits, own words:** every free limit applies as above. A refusal is a 402 with `store: "play"`, no `buyUrl`, and one plain sentence, for example "Enter Space works with one storage account at a time (gdrive). You can switch it once a day." The Play sentences sit beside the direct ones in `internal/entitle`.
  - **Not there at all:** packs, plans, licence and code entry, the library and tool tabs, schedule controls, the backup wizard and the links to the website. Purchase and plan routes answer 404, the licensing service is never contacted, and a licence left on the phone by the direct edition is ignored. Time Portal stays: it opens and restores backups made on another device, which is free.
  - **Still there for old setups:** a drive or sync kept from before the free tier runs as it did, and only then are its schedule controls shown.
  - **How the window differs:** `index.html` marks parts `<!--full-->…<!--/full-->` (dropped for Play) and `<!--play … play-->` (switched on for Play); `play.js` stands in for `freetier.js`, `packs.js` and `plans.js`; `app.js` is shared, so nothing about buying goes in it. The app is in English, so these sentences are too; the store text is in nine languages.
  - **What checks it:** `internal/daemon/play_test.go` (what each limit answers), `internal/ui/web/play.test.mjs` (every sentence the window draws) and `android/tools/play-words.mjs` (the store text, and each built bundle). The last one can't see pictures, and can't tell which Go sentence is shown: the direct ones are still in the shared engine, unused.
- **Microsoft Store (Windows):** monetizes with its own Stripe licensing, as decided; store copy must not imply an in-store purchase.
- **Apple store copy** never mentions Android/Windows/Linux/Play.

## Open source and gating, in plain words

A licence key check in open-source code can always be removed by someone who compiles their own copy. That is the entire "open-source gating" problem, and there is nothing to decide beyond being honest about it. What this design does:

1. The check is plain, public code (`internal/entitle`, `internal/license`). The app embeds only *public* keys and verifies a licence offline. Nothing hidden, no tamper detection, no DRM.
2. The official builds (the signed installers, the App Store app, the Play build, the direct APK) enforce the free tier. A person who builds their own copy and deletes the checks has broken nothing the licence forbids; they have just chosen not to fund the official build and its updates. We say so openly in the README and the app.
3. Forks must rename (TRADEMARKS.md), so nobody mistakes a fork for the official app.
4. Never lock anyone out of their data: over the limit new things are refused with a plain reason, existing drives open read-only, restores and downloads always work.
5. No separate "community" build flavour: it would be a second supported product.

**Done locally (owner go 2026-12-14), not pushed or published: one public monorepo, AGPL-3.0.** Folders `apple/`, `go/` (the engine shared by Windows, Linux and Android), `windows/`, `linux/`, `android/`, `docs/`. One workflow per area, path-filtered (`go.yml` for the engine, `windows.yml`, `linux.yml`, `android.yml`, `apple-*.yml`), CodeQL and Dependabot configured, SHA-pinned actions kept. One product semver: **v8.0.0** is the first tag; the release workflow builds Windows, Linux and Android from that tag and the Apple apps ship from it too. The Apple tree was imported as one clean snapshot (no Apple git history), without screenshots, App Store Connect scripts, internal CI config, audit notes or personal paths. The Go module path is `github.com/blaineam/enter-space/go` (the repository name is not decided; a rename changes only URLs, not the module path).

- **Legally workable.** The owner holds the copyright and the CLA lets them relicense; rclone is MIT (compatible with AGPL). WinFsp is already gone. Every dependency licence has to be re-checked for AGPL compatibility (the Light build already generates a licence list; the Apple side has `THIRD_PARTY_NOTICES.txt`). Anything bought or licensed without redistribution rights (icons, fonts, sample media, screenshots, the music demo) must stay out.
- **What publishing the Apple source exposed, and how it was handled:** the grandfather cache used a hard-coded HMAC key; it now uses a random per-install key kept in the Keychain (`SubscriptionManager.cacheKey`), and an old cache re-reads the App Store once. The Apple tree was exported without git history, and secret-scanned (9 findings, all fixtures or public keys). Screenshots, App Store Connect scripts, internal CI config, audit notes and a Cloudflare account id were left out. Vendored UnRAR stays: its licence permits use in any software that handles RAR archives and forbids only re-creating the RAR compressor, which the app does not do; it is kept under its own licence, reproduced in the notices.
- **Consequences:** the Apple paid features become bypassable by anyone who builds from source, exactly like Light today. That is the same honest trade-off as above; store builds still enforce through StoreKit and the licence.
- **Versioning:** one tag per release would build every platform at once, which is wasteful. Recommended: one semver for the product, tags like `v8.0.0`, with path-filtered workflows that build only the platforms whose folders changed and attach their artifacts to the same release, with a "release train" job for when everything ships together. Windows 0.x and Apple 7.x need a one-time agreed starting number.
- Suggested order: (1) secret/licence/history audit, (2) decide the starting version, (3) move Light under `windows/`, `android/`, `linux/` keeping history, (4) bring Apple in, (5) switch the licence file to AGPL, update the CLA text and README, (6) enable code scanning and Dependabot. I can do this as its own task when asked, in a worktree, with nothing pushed until the typed go.

## Existing owners and existing users (owner decision, 2026-12-14)

Enter Space was always paid, so until the free tier launches **every existing user keeps everything they have set up**.

- **Apple:** purchasers before subscriptions (original version before 4.0.0), Lifetime owners, and current subscribers keep everything; Lifetime and early-supporter "honorary lifetime" owners keep it forever. A subscriber who **does not renew** is forced to pick one free remote; if they do not, the first one is picked for them (they can still choose another straight away). The other remotes are **hidden** (remembered, never deleted) and a banner explains that Enter Space remembers them but only one can be used without a subscription, switchable once a day. Renewing brings them back. Built in the Go daemon (`reconcileTier`, `Hide`, banner in nine languages) and in the Swift rules; the Apple screens are not wired yet.
- **Windows, Linux, Android (Light 0.1 to 0.3 had no limits):** *keep what you have*, built in this branch. On the first start of the new version the app records the drives and jobs that exist as **kept** (`Prefs.Kept`). Kept items run exactly as they do today, including schedules. They cannot be pointed at a new account or gain automation (so a kept item is not a way to add new paid things), and when someone deletes one it is gone. Anything created later follows the free tier. A fresh install keeps nothing.
- **Never revoked:** a licence with `all` unlocks every feature including the new core ones, so purchases and Mac/iOS Lifetime redeem codes keep working. **Miller Suite and Ultimate include Enter Space** (owner, 2026-12-14): the Licensing catalog must list `enterspace-light` under Suite and Ultimate (and the Apple Suite entitlement must unlock the same features). That is a Licensing/Suite change, not part of this branch.

## Still open

1. (Decided 2026-12-14) Versioned backups and the backup wizard are paid; extras of a lapsed subscriber are hidden.
3. The free-account picker UI and the paywall sheets (Apple and Light) are not built yet; they need the Hank guest or CI to check.
4. Publishing the monorepo (making source public is permanent): repository name, and a typed go.
5. Suite/Ultimate catalog entries for Enter Space (Licensing session).
