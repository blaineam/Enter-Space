# Enter Space — Cross-Platform Build Plan

Bringing Enter Space to **Windows** (cfapi + mounted drive, arm64 + amd64) and
**Android**, on a shared core that iOS/macOS/tvOS also consume.

> **2026-11-24 — rescoped.** Windows and Linux now start with **Enter Space
> Light**, a free, GPL-3.0, separate public project
> ([blaineam/enter-space-light](https://github.com/blaineam/enter-space-light)):
> rclone mounts as drive letters or folders, scheduled, at-login and
> on-USB-connect syncs, a tray icon and a small settings window. It embeds
> upstream rclone directly and needs none of Phase 0. Android Light comes
> next (DocumentsProvider + WorkManager on the same Go core).
>
> The `WIN-*` and `DROID-*` phases below remain the plan for a possible
> future **paid** edition (Theater, photos, backup), sold separately and not
> open source. That edition can't reuse WinFsp under its FLOSS exception:
> it would need a commercial WinFsp license or cfapi only. Never bundle
> Light with closed-source code: WinFsp's exception forbids it.

This directory is a **work ledger**, not an essay. It is written to be picked up
cold by an agent that has never seen the project, worked one task at a time, and
resumed after any interruption.

---

## How to work this plan

1. Read [`00-ARCHITECTURE.md`](00-ARCHITECTURE.md) once. It explains *why* the
   shape is what it is; several obvious-looking shortcuts are already ruled out
   there with reasons.
2. Read [`TRAPS.md`](TRAPS.md). Every entry is a bug that has already cost real
   days on this codebase. Most of them have cross-platform twins waiting.
3. Find the first unchecked task in the ledger below.
4. Open that task's phase doc. Do **one** task. Not two.
5. Satisfy the task's *Done when* criteria — literally run the commands.
6. Tick the box in this file, update `changelog.txt`, commit, push.

### Ground rules

- **Verify with exit codes.** `grep … | echo ok` prints success even when the
  tool never ran. Assert on `$?`, or on a count you actually compare. A task is
  not done because the output "looked right."
- **Never pipe `xcodebuild` into `tail`/`head`.** It masks the exit status.
  Redirect to a log, check `$?`, then read the log.
- **Builds must be synchronous.** If you delegate a build to a subagent, the
  prompt must require it to block on the build and report the real exit code.
- **Rust core changes are not picked up automatically.** Neither Gradle nor
  xcodebuild rebuilds the core when `core/` changes. Run the binding-regen step
  explicitly. This has produced hours of "my fix didn't apply" before.
- **Commit directly to `main`.** No PRs, no feature branches. Push after each
  commit. Never commit a dirty tree mid-sweep.
- **Docs travel with code.** `changelog.txt`, this ledger, and any affected doc
  update in the same commit as the change.
- **Pre-existing test failures are in scope.** They are usually test bugs. Fix
  them rather than routing around them.

### Where this work happens

| What | Where |
|---|---|
| Apple app + this plan | `Enter Space/` (repo root, branch `main`) |
| Shared Rust core | `core/` — new, created by `CORE-00` |
| rclone + vfsbridge (Go) | `rclone-fork/` — exists, unchanged |
| Windows app | `windows/` — new, created by `WIN-04` |
| Android app | `android/` — new, created by `DROID-03` |

Note the repo has multiple worktrees and the primary checkout usually sits on an
`os27/*` branch while `main` lives in a separate worktree. Confirm with
`git worktree list` before editing; stale files across worktrees have broken
builds here before.

---

## Ledger

### Phase 0 — Shared core extraction

No new platforms. Every task ships into the Apple app and is validated there
first. This phase is what makes Windows and Android buildable in parallel later;
starting them before `CORE-07` will not work.

- [~] `CORE-00` — Cargo workspace, UniFFI scaffold, CI, binding regen script
      **Done:** workspace + uniffi 0.32, 9 linkable targets green (both
      `*-pc-windows-msvc` included), Swift+Kotlin bindings committed, staleness
      guard verified to *fail* on drift, regen byte-identical across runs,
      xcframework builds, `smoke-apple.sh` proves Swift→Rust end to end, CI
      covers both Windows arches on a `windows-11-arm` runner.
      **Remaining:** wire into the Xcode project — embed the xcframework, add the
      staleness Run Script phase before Compile Sources, show `coreVersion()` on
      a debug screen. Until then the pipeline is proven by harness, not by the app.
- [ ] `CORE-01` — Crypto + encrypted store primitives
- [ ] `CORE-02` — Config-sync merge (replaces generation-stamping)
- [ ] `CORE-03` — Media index (SQLite + FTS5)
- [ ] `CORE-04` — Doppel perceptual hashing + rules engine
- [ ] `CORE-05` — Theater metadata resolution
- [ ] `CORE-06` — Backup engine (manifest, catalog, point-in-time)
- [ ] `CORE-07` — Retire Swift originals, freeze the FFI boundary

→ [`01-RUST-CORE.md`](01-RUST-CORE.md)

### Phase 1 — Playback abstraction

Runs any time after `CORE-00`. Independent of Phase 0; can interleave. Pays off
on Apple immediately — this is what gets broader codecs into tvOS Theater.

- [ ] `PLAY-01` — `PlaybackBackend` protocol in MediaStream
- [ ] `PLAY-02` — AVFoundation adapter at behavior parity
- [ ] `PLAY-03` — libVLC adapter for iOS/macOS
- [ ] `PLAY-04` — TVVLCKit on tvOS + Theater codec fallback
- [ ] `PLAY-05` — LGPL compliance packaging

→ [`02-PLAYBACK.md`](02-PLAYBACK.md)

### Phase 2 — Windows

Starts after `CORE-07`. Runs in parallel with Phase 3.

- [ ] `WIN-01` — Toolchain, arch matrix, CI
- [ ] `WIN-02` — Rust core for `*-pc-windows-msvc`, both arches
- [ ] `WIN-03` — rclone + vfsbridge as a Windows library
- [ ] `WIN-04` — Tauri 2 shell, remote browsing MVP
- [ ] `WIN-05` — libVLC playback
- [ ] `WIN-06` — WinFsp drive mount
- [ ] `WIN-07` — cfapi sync engine (separate process)
- [ ] `WIN-08` — Shell extension: status overlays + context menu
- [ ] `WIN-09` — MSIX packaging, signing, updates, both arches
- [ ] `WIN-10` — Feature backfill: backup, Theater, photos timeline

→ [`03-WINDOWS.md`](03-WINDOWS.md)

### Phase 3 — Android

Starts after `CORE-07`. Runs in parallel with Phase 2.

- [ ] `DROID-01` — Gradle, NDK, UniFFI Kotlin bindings
- [ ] `DROID-02` — gomobile rclone for Android
- [ ] `DROID-03` — Compose shell, remote browsing MVP
- [ ] `DROID-04` — Media3 playback + libVLC fallback
- [ ] `DROID-05` — `DocumentsProvider` (Storage Access Framework)
- [ ] `DROID-06` — Camera-roll backup via MediaStore
- [ ] `DROID-07` — ML Kit faces + labels (the entire ML budget)
- [ ] `DROID-08` — Theater + photos timeline
- [ ] `DROID-09` — Android TV target
- [ ] `DROID-10` — Play Store packaging

→ [`04-ANDROID.md`](04-ANDROID.md)

### Phase 4 — Localization

Can start any time. Best done before three UIs exist.

- [ ] `L10N-01` — Single source of truth + generation pipeline
- [ ] `L10N-02` — Extract remaining hardcoded strings
- [ ] `L10N-03` — Translate and wire all platforms

→ [`05-LOCALIZATION.md`](05-LOCALIZATION.md)

---

## Status

**In progress.** Plan authored 2026-08-08; `CORE-00` started 2026-08-08.

Baseline measured at authoring time, for sanity-checking later claims of
progress:

| Module | Lines |
|---|---:|
| `EnterSpace/` (app) | 140,228 |
| `EnterSpaceShared/` | 59,414 |
| `EnterSpaceTV/` | 12,729 |
| `MediaStream` (separate repo) | 21,574 |
| Watch + widgets + extensions | ~12,000 |
| `rclone-fork` vfsbridge (Go) | ~3,600 |

Core-extraction candidates, ~24k lines total: backup engine 16.9k (much of it
iCloud-specific and *not* portable — see `CORE-06`), media index 6.2k, Doppel
4.1k, Theater 2.5k.
