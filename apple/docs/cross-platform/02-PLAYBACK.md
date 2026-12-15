# Phase 1 — Playback abstraction

**Goal:** a `PlaybackBackend` seam in MediaStream so libVLC can be swapped in
per-platform and per-codec.

**Why it's worth doing before the ports:** the Apple app gets broader codec
support out of it — including Theater on tvOS — so this phase pays for itself
without a single new platform.

**Repo note:** MediaStream is a **separate repository**, consumed by Enter Space
as `XCRemoteSwiftPackageReference "MediaStream"`. Changes land there and Enter
Space's package pin is bumped. Both commits go in the same push.

---

## Current coupling

`AVPlayer`/`AVAsset` appear in 9 of 21 source files:

| File | refs | lines |
|---|---:|---:|
| `ZoomableMediaView.swift` | 33 | 2,882 |
| `MediaPlaybackService.swift` | 21 | 1,876 |
| `VRVideoView.swift` | 14 | 659 |
| `RCStreamingResourceLoader.swift` | 14 | 317 |
| `MediaGalleryGridView.swift` | 5 | 2,191 |
| `VRVideoPlayerView.swift` | 5 | 867 |
| `MediaDownloadManager.swift` | 4 | 669 |
| `MediaItem.swift` | 3 | 750 |
| `ThumbnailCache.swift` | 2 | 1,011 |

`RCStreamingResourceLoader` is the interesting one: it is an
`AVAssetResourceLoader` delegate feeding bytes from rclone. libVLC needs the
equivalent through its own media-input callbacks, so that file gets a sibling
rather than a port.

---

## `PLAY-01` — The protocol

**Preconditions:** none (can run alongside Phase 0)

**Steps**

1. Define `PlaybackBackend` in a new `Sources/MediaStream/Playback/` directory.
   Minimum surface, derived from what the 9 files above actually use:
   - load from URL and load from a byte-stream provider
   - play / pause / seek / rate
   - duration, current time, buffered ranges
   - track enumeration and selection: audio, subtitle, video
   - state and error events
   - external-display / AirPlay availability (may be unsupported per backend)
   - a **capability query**: can this backend play this container/codec?
2. Define a `PlaybackObserverToken` type and make teardown explicit in the
   protocol contract. AVPlayer closure observers retain their target until the
   token is removed, and this has already leaked here — do not let each backend
   reinvent it.
3. Define `PlaybackBackendSelector`: given a media item and platform, return the
   backend. Selection order is capability-based, not extension-based —
   containers lie.
4. Do **not** implement any backend in this task. Land the protocol and the
   selector with a stub, and keep the app compiling.

**Done when**

```bash
cd MediaStream && swift build > /tmp/ms.log 2>&1; rc=$?; tail -20 /tmp/ms.log; [ $rc -eq 0 ]
grep -q "protocol PlaybackBackend" Sources/MediaStream/Playback/PlaybackBackend.swift || exit 1
```

---

## `PLAY-02` — AVFoundation adapter

**Preconditions:** `PLAY-01`

**Steps**

1. Implement `AVFoundationBackend` conforming to `PlaybackBackend`.
2. Migrate the 9 files above to talk to the protocol instead of `AVPlayer`
   directly. `ZoomableMediaView` and `MediaPlaybackService` are the bulk.
3. Move the `RCStreamingResourceLoader` wiring behind the byte-stream provider
   in the protocol.
4. Preserve PiP, AirPlay, Now Playing, and `AVPlayerLooper` behavior — construct
   `AVQueuePlayer` **empty** or it aborts.

**This task is behavior-preservation only.** No new capability. If anything
about playback feels different afterwards, it's a regression.

**Done when**

- Full manual playback pass on iOS, macOS, and tvOS: play, seek, scrub, PiP,
  AirPlay, background audio, subtitle selection, looping, VR/360.
- `grep -rn "AVPlayer" Sources/MediaStream/ --include=*.swift` returns hits
  **only** inside `Playback/AVFoundationBackend.swift`.
- No observer leak: play and dismiss 50 items, confirm deallocation.

---

## `PLAY-03` — libVLC on iOS and macOS

**Preconditions:** `PLAY-02`

**Steps**

1. Add MobileVLCKit (iOS) and VLCKit (macOS), **3.x line** — 4.0 is still alpha.
   Link as **dynamic** frameworks; see `PLAY-05`, this is a licensing
   requirement, not a preference.
2. Implement `VLCBackend` against the same protocol.
3. Feed it from rclone through libVLC's media-input callbacks — the sibling of
   `RCStreamingResourceLoader`.
4. Wire the selector: AVFoundation first, fall back to VLC when the capability
   query says the codec isn't natively supported.
5. Accept the gaps honestly. PiP and AirPlay behave differently or not at all
   under VLC; the UI must reflect what the active backend supports rather than
   offering controls that silently do nothing.

**Done when**

- A file AVFoundation cannot play (e.g. an unusual codec/container combination)
  plays via the fallback, with no user action.
- Files AVFoundation *can* play still route to AVFoundation — assert the
  selected backend in a test, don't assume.
- App size increase is measured and recorded in this file.

---

## `PLAY-04` — tvOS and Theater

**Preconditions:** `PLAY-03`

**Steps**

1. Add TVVLCKit — an official VideoLAN podspec target, same 3.x line.
2. **Measure binary size and memory before writing UI code.** TVVLCKit is heavy
   and tvOS is the most constrained target. If size is prohibitive, on-demand
   resources are the fallback plan; decide here, not later.
3. Wire the same selector into the Theater player in `EnterSpaceTV/`.
4. Verify focus-engine behavior with the VLC view — tvOS focus and custom
   players interact badly, and per-cell context menus already cause focus lag in
   this codebase.

**Done when**

- Theater on a real Apple TV plays a file that previously failed, with working
  transport controls, subtitle selection, and resume.
- App size delta recorded here.
- Playback-position resume works identically across both backends.

---

## `PLAY-05` — LGPL compliance

**Preconditions:** `PLAY-03`

This has been an open question in project notes for a while. Closing it:

VLCKit is **LGPLv2.1**. VideoLAN ships VLC on the iOS and tvOS App Store
themselves, so LGPL and the App Store are compatible. The obligation is that
users can relink the library — which for a closed-source app means:

**Steps**

1. Link VLCKit as a **dynamic** framework. Not static. This is the load-bearing
   requirement.
2. Add a written offer to provide the object files needed to relink, in the
   app's licenses screen and in the App Store description or support page.
3. Add full LGPLv2.1 attribution to the acknowledgements screen, including the
   VLCKit version shipped.
4. Publish the exact VLCKit build configuration used, so a third party could
   reproduce it.
5. Do the same for the Windows and Android libVLC bundles when those land.

**Done when**

- `otool -L` confirms dynamic linkage on a release build of every Apple target.
- Licenses screen shows the LGPL text, the VLCKit version, and the relink offer.
- A note in this file records where the relink materials are published.

**If any of this looks uncomfortable:** the alternative is dropping libVLC and
accepting AVFoundation's codec set. That is a legitimate choice — but make it
deliberately here rather than discovering it at review time.

---

## Windows and Android backends

Tracked in their own phases, same protocol:

- `WIN-05` — libVLC as the only Windows backend
- `DROID-04` — Media3/ExoPlayer default, libVLC fallback

libVLC has an **official Windows ARM64 build** as of VLC 3.0.22/3.0.23, so both
Windows arches are covered by upstream binaries.
