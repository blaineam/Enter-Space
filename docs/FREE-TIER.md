# Free tier, paid features, and the gap map (all platforms)

Owner decision, 2026-12-14. The same structure on Apple (iOS, macOS, tvOS, watchOS), Windows, Android and Linux.

- **Free:** ONE storage account ("remote"), so people can really try it. Encryption layers (crypt) and aliases stacked on that account do **not** count as more remotes. Reading, downloading, browsing and restoring your own data is free, always. Encryption itself is never gated.
- **Paid:** everything beyond one remote, every power tool, and **all automation** (nothing that runs by itself is free: scheduled and background sync, Photos auto-backup, watched folders, run-at-start, run-when-a-drive-is-plugged-in, App Intents triggers).
- Paid features are always labelled paid, described as optional, and the paywall carries the optional-support note (funds new features and the fixes each new device and OS needs; one person, 24+ apps, spare time; the free app stays free). No prices in the app text or this repo: prices come from the store (StoreKit) or Stripe at purchase.
- Purchases: Apple = StoreKit. Windows, Android sideload and Linux = Stripe through the Licensing service (`enterspace-light`, licence `ESL1…`, checked offline, refreshed about every 14 days, 7 days offline grace). No Google Play Billing anywhere.

Status of this document: **recommendation and work plan, nothing shipped, nothing pushed.** Items marked **OWNER** need an answer.

## How "one remote" is counted

The rule is in code twice, with the same cases in both test suites: `internal/entitle` (Go: Windows, Linux, Android) and `EnterSpaceShared/FreeTierRules.swift` (Apple). Both have the same test table.

1. A path such as `secret:docs/a` is resolved to **the storage accounts it really talks to**:
   - `crypt`, `alias`, `chunker`, `compress`, `hasher`, `cache` resolve to what they wrap (followed through any depth, loops are cut).
   - `union` and `combine` resolve to **every** upstream, so a union of two accounts is two accounts.
   - A `local` remote or a plain folder path (`/mnt/usb`, `C:\Backup`) is **not** a remote: a USB drive or the home folder is not a storage account.
   - An on-the-fly remote (`:s3,provider=AWS:bucket`) counts as its backend; `:crypt,remote='x:':` follows `x:`.
   - A name that is not in the config counts as a remote (a typo cannot dodge the rule).
2. **The free account is pinned the first time one is used** (`Prefs.FreeRemote` on Windows/Linux/Android; app-group setting on Apple). After that, any path whose accounts are not exactly that one needs the paid "more remotes" feature. Crypt over a second account is the second account.
3. Where it is enforced (Go): creating or retargeting a drive, creating or editing a job, running a job (a lapsed licence cannot keep syncing a second account), and creating a remote in the Remotes tab. A drive that is already on an uncovered account **opens read-only** (reading stays free). Editing `rclone.conf` by hand is not blocked; the rule applies when the account is *used*.
4. Open in this design (**OWNER**): which account is the free one for someone who already has several (first used? chosen in a picker? may it be changed later, and how often?). Recommendation: a picker the first time the limit bites, pre-selecting the most recently used account, changeable at any time (no abuse limit; it is honour-based on an open-source app anyway).

## What counts as automation (all paid)

| Trigger | ES Light (Go) | Apple |
|---|---|---|
| Interval / daily / weekly schedule | `Triggers.Every`, `Triggers.Daily` | `ScheduledSyncManager` schedules, BGProcessingTask / BGAppRefresh sync |
| Run at start / login | `Triggers.OnStart` | run-on-launch syncs |
| Run when a drive is plugged in | `Triggers.OnVolume` | external volume triggers (macOS) |
| Photos auto-backup (new photos) | n/a | `PhotosBackupManager` continuous/auto |
| Watched folders | n/a | `FileChangeWatcher`, folder-change triggers |
| App Intents / Shortcuts triggers | n/a | Shortcuts "run sync" and similar |
| Offline pins that keep themselves fresh | n/a | `OfflineMirrorEngine` auto refresh |
| Watch sync (automatic phone to watch) | n/a | `WatchSyncEngine` (see gap table) |

Not automation, stays free: opening a drive, **mounting automatically at login** (a convenience, nothing is copied by itself; **OWNER** please confirm), one-off upload/download/copy/move in the file manager, Time Portal browsing and restoring.

A **saved** sync/copy/move/bisync job and any backup is a paid power tool even when run by hand ("sync tasks"); an automatic trigger is *additionally* paid automation. (**OWNER**: if a manual saved job should be free, change `entitle.Job` to charge only automation. Recommendation: keep it paid; the free tier then stays "browse, mount, upload, download, restore, one account".)

## Gap map: today's gate vs target

Legend: F = free, P = paid, "all" = covered by any paid licence. Gate = where enforced today.

### Enter Space (Apple: iOS, macOS, tvOS, watchOS)

Today **there is no free tier**: `SubscriptionGateView` shows a paywall for everything unless `SubscriptionManager.status` is subscribed or grandfathered (originalAppVersion before 4.0.0 / build 525), the File Provider extension blocks on the `EnterSpace_SubscriptionActive` flag, services do not start (`startServicesIfSubscribed`), background sync checks `isUnlocked`. A 7-day trial exists on the yearly plan only.

| Feature | Today | Target | Notes / where to gate |
|---|---|---|---|
| App opens, add ONE remote, browse, upload, download, rename, delete, copy/move | locked | **F** | status `.free` lets the app and its services start (`EnterSpaceApp.startServicesIfSubscribed`) |
| Files app (File Provider) for that remote | blocked by flag | **F** (one remote) | extension gate becomes per-domain: free account allowed, others `notAuthenticated`-free read-only; `FileProviderExtension.enumerator` |
| FSKit / Finder mount | locked | **F** (one remote) | same pin |
| Crypt layers, aliases over the free account | locked | **F** | rule above; encryption never gated |
| Second and further remotes | locked (all) | **P** `moreRemotes` | add-remote flow and domain registration; existing extra remotes open read-only if lapsed |
| Time Portal browse and restore | locked | **F** | restoring your own data |
| Photos **restore** to Photos | locked | **F** | |
| Photos **backup** (manual or auto) | locked | **P** (auto = automation) | `PhotosBackupManager` |
| Scheduled / background sync, BG tasks | locked | **P** automation | `ScheduledSyncManager` lines guarding BG tasks |
| Saved sync/copy/move/bisync tasks, backup wizard | locked | **P** `syncTasks` | `AddScheduledSyncView`, `BackupSetupWizard` |
| Folder watching, App Intents triggers, run-on-launch | locked | **P** automation | |
| Media gallery viewing (photos/audio/video of the free remote) | locked | **F** | reading |
| Theater, Music and Photos libraries (indexed apps) | locked | **P** (proposed) | **OWNER** confirm; matches Windows "packs" |
| Doppel, Space Inspector | locked | **P** | |
| Code editor + Git, SSH key manager, Git mirror | locked | **P** | |
| Serve (local web server) | locked | **P** | |
| File versioning/locking, bulk rename, public links | locked | **F** (one remote) | manual actions |
| Offline "keep downloaded" (manual) | locked | **F** | auto-refreshing mirrors **P** |
| CarPlay (streaming) | locked | **P** (proposed) | **OWNER** confirm |
| Apple Watch app and complication | locked | **P** (proposed) | watch sync is automatic; **OWNER** confirm |
| tvOS: browse the free remote | locked | **F**; tvOS Theater/Photos libraries **P** | `TVPaywallView`, `TVUnlockCloudKit` |
| Widgets | locked | **F** (read-only views of the free remote) | |
| Share extension (send files in) | locked | **F** (free remote) | |

Apple work remaining after this branch: `SubscriptionManager.status` gets a `.free` case (so `isUnlocked` keeps meaning "paid"), `SubscriptionGateView` shows content for free, the FPE gate becomes per-account, each row above calls `FreeTierRules`, the paywall copy and nine-language strings, the StoreKit config stays (no price changes). It needs the Xcode build + UI check in the Hank guest or CI, which this session was not allowed to run on the host. The pure rules and their tests are done.

### Enter Space Light (Windows, Linux, Android; GPL)

Today (`windows-paid` branch): **free:** drives (Cloud Files on Windows, FUSE on Linux, DocumentsProvider on Android), any number of remotes, sync jobs with every trigger, backups, Time Portal, tray. **Paid:** the five packs (Theater, Photos, Music, Doppel, Space Inspector) behind `requires(feature)` with one subscription plan (monthly/yearly, 7-day trial on yearly, 10 installs) or the Mac/iOS Lifetime redeem code.

| Feature | Today | Target | Where (done in this branch) |
|---|---|---|---|
| One drive/remote, browse, copy, download | F | **F** | |
| Crypt/alias over the free remote | F | **F** | `entitle.Roots` |
| 2nd+ storage account (drive, job, new remote) | F | **P** `remotes` | `claimInto`, `configGate`; read-only fallback `mounts.Config.ForceReadOnly` |
| Saved sync jobs and backups (manual) | F | **P** `sync` | `createJob`/`updateJob`, `Runner.Allow` |
| Every, daily, at start, when a drive is plugged in | F | **P** `automation` | `Runner.Allow` (so the scheduler and volume watcher are covered), `createJob`/`updateJob` |
| Time Portal browse and restore | F | **F** | untouched |
| Deleted-files window (server trash) restore | F | **F** | untouched |
| Auto-mount drives at login | F | **F** (OWNER confirm) | `AutoMount` untouched |
| Theater, Photos, Music, Doppel, Space Inspector | P (packs) | **P** | unchanged; `all` licences cover the new core features too |
| Android background sync (Wi-Fi/charging holds) | F | **P** automation | same `Allow` hook (Android uses the same scheduler) |

Platform notes:
- **Android on Google Play:** the lead's rule is "no Google Play Billing, Play builds have no paid unlock". Then a Play build is the free tier forever (one remote, no jobs, no automation). **OWNER:** is that intended for Play, or does Play stay fully free (all features, no gating, no "same structure")? The memory says Light is on Play free via CI. Recommendation: the Play listing should say plainly it is the free version and that the paid features are available in the direct (sideloaded) build; policy review needed before wording is final. Direct APK and the Windows/Linux builds use Stripe.
- **Microsoft Store (Windows):** monetizes with its own Stripe licensing, as decided; store copy must not imply an in-store purchase.
- **Apple store copy** never mentions Android/Windows/Linux/Play.

## GPL ES Light: how gating works, honestly

Recommendation (**OWNER** to confirm):

1. **One source tree, gating compiled in, no secret sauce.** The check is plain code (`internal/entitle`, `internal/license`) in the public repo. The app embeds only *public* verification keys and verifies a licence offline. There is nothing hidden and nothing that phones home except the licence refresh (about every 14 days) for people who paid.
2. **Be honest about the limit, in the README and the app:** the code is GPL, anyone may build it without the checks, and that is allowed. What you pay for is the official signed build, its updates and fixes, and support. Official builds enforce the free tier; the licence is what an official build trusts. This is the same model other open-source apps with paid binaries use. No obfuscation, no tamper-detection, no DRM.
3. **Forks must rename** (already in TRADEMARKS.md) so a fork is never mistaken for the official build; the CLA already lets the owner relicense.
4. **Never lock people out of their data.** Over the limit: new things are refused with a plain explanation; existing drives open read-only; Time Portal restore and downloads always work; nothing is deleted.
5. A `community` build tag is **not** recommended: it would turn "you may remove the checks" into an official, supported second product and split QA.

## Existing owners and existing free users

**Never revoked (hard rule):** anyone who owns Enter Space by their own purchase (monthly, yearly, lifetime, Apple grandfathered pre-4.0 buyers) or who has Miller Suite/Ultimate keeps every paid feature. In code a licence with `all` unlocks every feature, including the three new core ones, so existing `ESL1` licences and Mac/iOS Lifetime redeem codes keep working unchanged. Whether Suite includes Enter Space at all is the open Suite question in the Licensing notes; whichever way it is decided is a catalog change, not a client change.

**Existing free users (ES Light 0.1 to 0.3 on Windows/Linux/Android) are the open question.** Those releases shipped with unlimited remotes, schedules and backups. Options:

- **A. Keep what you have (recommended).** On the first start of the new version the app records the drives and jobs that exist (their ids) as "kept". Kept items keep working exactly as today, including their schedules. Nothing new beyond the free tier can be added without paying. Costs little, treats the people who tried the free app fairly, and stops growing as people delete their old items. Implementation sketch: a `Prefs.Kept` id set written once; `claimInto`, `Runner.Allow`, `ForceReadOnly` skip kept ids. Not built, because the owner must decide.
- **B. Clean break.** Free tier applies at once; extra drives open read-only, jobs pause with a clear message. Simple, harsher.
- **C. Time-limited grace (for example 90 days).** More code and a clock to explain.

Apple has no free users today (the app was fully paywalled), so only lapsed subscribers and trial users are affected: they fall to the free tier (one remote, extra remotes open read-only) instead of the current locked app.

## Owner decisions needed

1. Grandfather rule for existing ES Light free users: A (recommended), B or C.
2. GPL gating approach as above (single source, gating in official builds, honest README).
3. Is a saved sync job run **by hand** paid (this branch: yes) or free?
4. Is mounting a drive automatically at login free (this branch: yes)?
5. Apple/Light feature calls marked "proposed": Theater, Music, Photos libraries; CarPlay; Apple Watch; tvOS libraries.
6. Which account is the free one for people with several (picker recommended).
7. Google Play: free-tier-only build, or fully free?
8. Local folders and USB drives do not count as a remote (this branch: they do not).
