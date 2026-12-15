# Architecture

Read once before starting. This records decisions *and the alternatives that
were rejected*, so they don't get re-litigated halfway through.

---

## The two-core model

Enter Space ends up with two shared cores in two languages. That sounds like one
too many; it isn't. They have different jobs and different interop needs.

```
┌──────────────────────────────────────────────────────────────────┐
│  UI  (per platform, not shared)                                  │
│  SwiftUI          │  Tauri 2 / web      │  Compose               │
│  iOS macOS tvOS   │  Windows            │  Android / Android TV  │
│  watchOS          │                     │                        │
└─────────┬─────────┴──────────┬──────────┴───────────┬────────────┘
          │                    │                      │
    UniFFI Swift          direct link            UniFFI Kotlin
          │                    │                      │
┌─────────┴────────────────────┴──────────────────────┴────────────┐
│  CORE 2 — Rust  (new, `core/`)                                   │
│  backup engine · media index · Doppel · Theater · config merge   │
│  crypto · encrypted stores                                       │
└──────────────────────────────┬───────────────────────────────────┘
                               │
┌──────────────────────────────┴───────────────────────────────────┐
│  CORE 1 — Go  (exists, `rclone-fork/`)                           │
│  rclone backends · VFS · librclone/vfsbridge (read-ahead)        │
└─────┬───────────────┬──────────────┬──────────────┬──────────────┘
      │               │              │              │
   FSKit          FileProvider     cfapi        WinFsp        DocumentsProvider
  (macOS 27)      (iOS/macOS)     (Windows)   (Windows)         (Android)
```

**Core 1 (Go)** is the transport and VFS layer: `rclone-fork/` plus your
`librclone/vfsbridge` (~3,600 lines). It already ships on every Apple platform,
already backs FSKit, and Go is tier-1 on `windows/arm64`, `windows/amd64`, and
Android. **Do not rewrite it. Do not move logic out of it.** Every OS
filesystem integration on every platform sits on this one bridge — that is the
whole reason cfapi and WinFsp are affordable.

**Core 2 (Rust)** is domain logic that currently lives in Swift and has no
business being written three times: backup manifests and catalogs,
point-in-time resolution, the media index, perceptual dedupe, Theater metadata,
and the config-sync merge. UniFFI emits Swift bindings for Apple and Kotlin for
Android; the Windows app links it directly. This is the same shape Haven
already runs, including its failure modes.

---

## Rejected alternatives

### Swift as the shared core

The obvious choice — 25–30k lines of working logic already in Swift, one
language across all five platforms, and Swift 6.3 shipped **official Android
support** in March 2026.

**Rejected because of Windows ARM64.** swift.org publishes no official
`aarch64-windows-msvc` toolchain; only preview builds exist, and the target
triple has open breakage. arm64 Windows is a hard requirement here, so Swift
cannot be the foundation.

This is the decision most likely to age. If official Swift Windows arm64 lands
and stabilizes, revisit — but only for *new* modules. Do not half-migrate.

### Go for the domain logic too

Tempting: Go is already in the build, already cross-compiles everywhere, and
gomobile is already wired for Apple.

**Rejected on interop.** gomobile's bridge supports a narrow slice of types — no
generics, restricted structs, awkward error propagation. That's fine for
`vfsbridge`'s file-shaped API and miserable for rich domain models like the
media index and Theater metadata. UniFFI handles those cleanly.

The dividing line: **things that live next to rclone stay Go; things the UI
models stay Rust.**

### One UI framework everywhere

**Rejected.** The Apple app is 140k lines of SwiftUI with deep platform
integration (Spotlight, AppIntents, Widgets, Watch, FSKit, QuickLook). Nothing
portable reproduces that, and rewriting it to a lowest common denominator would
make the flagship platform worse to serve two new ones.

Three UIs is the actual cost of this project. The core is what keeps it from
being three *apps*.

---

## Windows: two filesystem integrations, one bridge

You asked for both, mirroring what macOS 27 gives you. They are different
things and both are worth having:

| macOS | Windows | What it gives |
|---|---|---|
| `FileProviderExtension` (2,455 lines) | **cfapi** — Cloud Filter API | Placeholders in Explorer, on-demand hydration, status overlays, "free up space." What OneDrive and Dropbox use. |
| FSKit mount (macOS 27) | **WinFsp** | A drive letter. Any app can open it. |

WinFsp is nearly free — rclone already mounts on `windows/arm64` via WinFsp +
cgofuse, over the same VFS. Ship it first so Windows has something
Explorer-shaped on day one.

cfapi is the expensive one and deserves its own process (`WIN-07`). It is a C
API with hydration callbacks, cancellation, and placeholder-state
reconciliation, plus a **separate shell-extension DLL** for overlay icons and
context-menu entries (`WIN-08`). Budget accordingly and expect Windows twins of
the FileProvider bugs already recorded in [`TRAPS.md`](TRAPS.md).

Neither integration needs arch-specific work — cfapi is plain Win32 and builds
for both arches identically.

---

## Playback: pluggable, with libVLC as the fallback

Current state: `AVPlayer`/`AVAsset` appear across 9 of MediaStream's 21 files,
concentrated in `ZoomableMediaView.swift` (33 references) and
`MediaPlaybackService.swift` (21). There is no seam to swap.

Target: a `PlaybackBackend` protocol with per-platform selection.

| Platform | Default | Fallback |
|---|---|---|
| iOS / macOS / tvOS | AVFoundation | libVLC (MobileVLCKit / VLCKit / TVVLCKit) |
| Windows | libVLC | — |
| Android | Media3 / ExoPlayer | libVLC |

AVFoundation stays the default on Apple because PiP, AirPlay, Now Playing, and
hardware decode all come free with it. libVLC engages only when the codec isn't
natively supported — the Infuse model. That is how tvOS Theater gets broader
codecs without losing the platform integrations.

libVLC has an **official Windows ARM64 build** as of VLC 3.0.22/3.0.23, so the
arm64 requirement is covered. VLCKit 4.0 is still alpha; use the 3.x line.
Licensing is LGPLv2.1 — see `PLAY-05`, it constrains *how* you link, not
whether you can ship.

---

## Config sync: isolated per platform, opt-in across

`rclone.conf` and cross-device sync are **isolated to each platform**. Apple
keeps iCloud KVS + Keychain; Windows and Android each keep their own local
store. Nothing crosses platforms by default.

Cross-platform sync is **opt-in and carried by an rclone remote the user
picks** — so it works over any backend rclone supports, with no new
infrastructure and no recurring cost.

Two consequences worth internalizing:

- The default path has no merge, so it cannot corrupt anything. The risk is
  scoped to users who deliberately turned sync on.
- The opt-in path has **no ordering guarantees and no locking**, so the layout
  is per-device files merged on read, never one shared mutable blob. Details in
  `CORE-02`.

---

## ML budget: near zero, deliberately

`DoppelPerceptual.swift` (654 lines) is **not ML** — it's your own DSP. It ports
to every platform for free and stays a headline feature everywhere. That is the
single most valuable clarification in this section.

| Platform | ML |
|---|---|
| Android | ML Kit face detection + image labeling. Free, on-device, no model hosting. |
| Windows | **None in v1.** Desktop users want Explorer integration and speed. ONNX Runtime + a small labeling model is a later option. |
| Apple | Unchanged (Vision). |

Dropped entirely on non-Apple: `SensitiveContentAnalysis`, `DeclaredAgeRange`.
No free equivalents worth the trouble. Gate the UI on availability rather than
shipping a degraded imitation.

---

## What is simply not portable

Don't plan around these; plan the UI to degrade cleanly without them.

| Apple feature | Android | Windows |
|---|---|---|
| Spotlight / Core Spotlight | App Search (partial) | Windows Search (partial) |
| AppIntents / Shortcuts | App Actions (partial) | — |
| Widgets | Yes (rewrite) | — |
| Watch app | Wear OS (rewrite) | — |
| QuickLook | — | — |
| `SensitiveContentAnalysis` | — | — |
| `DeclaredAgeRange` | — | — |
| iCloud Drive backup targets (`ICloudDestinationReshape.swift`, 5,621 lines) | — | — |

That last row matters for scoping: the backup module measures 16.9k lines, but a
third of it is iCloud-specific and stays on Apple. See `CORE-06`.

---

## Ordering, and why parallelism needs the core first

Windows and Android in parallel, solo, is the thing most likely to sink this —
*unless* the shared core lands first. With `CORE-07` complete, each platform is
a UI plus OS integration against a tested core. Without it, the same domain bugs
get found and fixed three times, in three languages, out of sync.

```
Phase 0  core extraction  ████████████                    (ships into Apple continuously)
Phase 1  playback              ██████                     (interleaves; Apple benefits now)
Phase 2  Windows                        ████████████████
Phase 3  Android                        ████████████
Phase 4  localization      ████                           (cheapest before 3 UIs exist)
```

Rough solo estimate, core front-loaded: **9–14 months** to both platforms at
good quality, with value shipping to Apple users the entire time.
