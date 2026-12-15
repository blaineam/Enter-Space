# Photos Library & Theater — Design Plan

Two new library-grade experiences layered over any rclone backend (including
crypt), sharing one indexing core. Both must be drastically performant,
all-platform (iOS · macOS · tvOS), zero recurring infrastructure, encrypted
at rest (rolling KEKs, same discipline as the existing caches), with
user-state sync via iCloud (CloudKit, encrypted fields).

Working names: **Photos Library** (timeline UI) and **Theater** (media
center). Both are ES features, not separate apps.

---

## Shared foundation: the Media Index Core (Phase A)

> **Status: implemented** (branch `feature/media-index-core`) at
> `EnterSpaceShared/MediaIndex/` — public contract in
> `MediaIndexTypes.swift` (`MediaIndexQuerying`), encrypted store in
> `MediaIndexStore.swift`, ingestion in `MediaIndexScanner.swift` +
> `AppleSidecarIngestion.swift`, Phase C hooks (working dHash) in
> `MediaIndexAnalysis.swift`. Unit tests: `EnterSpaceTests/MediaIndexTests`.

Everything below stands on an index-first architecture. MediaStream renders
what a session hands it; these UIs instead query a persistent, encrypted,
locally-rebuildable index.

**Index store**
- SQLite (FTS5 for search), file encrypted with a data key wrapped by the
  rolling KEK infrastructure (same pattern as scrypt_cache / execution
  storage). One DB per device; never synced as a file.
- Tables: `items` (remote, path, size, mtime, content-hash-when-cheap,
  kind, width/height, duration, EXIF timestamp, GPS lat/lon, camera,
  perceptual hash, feature-print blob, sca flags), `albums`, `album_items`,
  `faces` (embedding, cluster id, user label), `scene_labels`, `ratings`,
  `sources` (linked source folders), `scan_state` (per-source cursor for
  incremental rescans).

**Ingestion pipeline**
1. Recursive listing per linked source folder (multiple sources per
   library, any remote, crypt included — listings go through the normal
   rclone layer so crypt is transparent).
2. Cheap metadata first: name/size/mtime/mime from the listing.
3. EXIF/GPS/timestamps via ranged reads (first 256 KB covers JPEG/HEIC
   EXIF; videos read the moov box — fall back to sidecar or mtime when the
   moov is at the tail and the backend charges for reads).
4. Apple Photos sidecar ingestion: the Photos-backup scheduled sync
   already exports sidecars — parse them for authoritative timestamps, GPS,
   favorites, and ALBUM membership. Albums found in sidecars materialize as
   real albums in the library (satisfies "sync albums from Apple Photos
   exports").

   Album editing (SHIPPED) writes back to the remote as per-item
   `<stem>.json` — the same shape `PhotosBackupManager.exportMetadataSidecar`
   exports, so it round-trips through `AppleSidecarIngestion.parse` with no
   new format. (The earlier plan said "sidecar-compatible XML"; JSON is what
   we ship — the XML catalog is a legacy *read* format, and a central catalog
   would mean rewriting the whole file per edit.) `AppleSidecarWriter` patches
   the JSON dictionary rather than round-tripping a Codable struct, so unknown
   keys survive untouched.

   Two constraints that are load-bearing:
   - `.sidecar` album membership is REPLACE, not union (`setSidecarAlbums`).
     Additive merge can never converge a removal — the stale row would
     survive every rescan forever. Only items whose sidecar was actually
     re-parsed this pass are touched.
   - Editing is GATED (`PhotosAlbumEditGate`) whenever an enabled scheduled
     sync writes into the folder: its next run would overwrite the sidecar.
     Destination side for most job types; both sides for `.bisync`, which
     writes both ways. `.photosBackup` with `photosExportMetadata` is the
     motivating case — it rewrites these exact files from Photos as truth.

   KNOWN GAP: album REMOVALS don't propagate through the `.enterspace/`
   manifest — `importSlice`'s merge is additive (`INSERT OR IGNORE`), so a
   peer that already has a membership keeps it and can re-seed it. The
   sidecar is the only removal channel, and only for peers that rescan the
   remote. A real fix needs tombstones or generation-based replace in
   `importSlice`.
5. Analysis passes (background, throttled by ActiveUseGate, charger-aware
   on iOS): thumbnail generation (existing DiskThumbnailCache, encrypted),
   perceptual hash (dHash), Vision feature prints (similarity), face
   detection + clustering, scene classification (VNClassifyImageRequest
   labels feed categories + FTS search). All on-device; nothing leaves.
6. Incremental rescans: per-source cursor + mtime/size deltas; a full
   listing diff is one recursive lsjson per source.

**User-state sync (CloudKit, private DB, encrypted fields)**
Ratings/favorites, album definitions, face names, dedupe keep-priorities,
Theater metadata overrides, watch positions. Small, conflict-resolvable
(LWW per field). The heavy index never syncs — each device rebuilds from
the same remotes.

---

## Photos Library (Phases B–D)

**Timeline UI (B)**
- Year → Month → Day zoom with pinch-driven dynamic grid sizing (like
  Apple Photos); sectioned lazy grid virtualized over index queries, so
  100k+ items scroll smoothly (queries page by section; thumbnails
  prefetch through the encrypted cache).
- Filters/categories: media kind (photos, videos, screenshots, RAW, 360,
  Live), scene categories, favorites, ratings.
- Map view: MapKit with clustering fed by the GPS index; tap a cluster →
  grid of that place.
- Search: FTS over filenames, scene labels, album names, face names,
  places (reverse-geocoded lazily, cached).
- Item actions: favorite/rate, add to album, "Show in Remote Files" (jump
  to the containing folder in the existing remote browser), share/export.
- 360 media: equirectangular detection (XMP GPano / aspect heuristic) →
  SceneKit sphere player with pan/gyro.
- Rendering reuses MediaStream's zoomable viewer + SCA shielding for the
  full-screen experience; the library grid/timeline is new, more polished
  chrome.

**Cleanup tooling (C)**
- Exact duplicates: size + cheap hash groups. Similar: perceptual-hash
  distance + Vision feature-print distance, tiered review UI.
- Scope: DEFAULT within a single remote only (never crossing remote
  boundaries); optional "across all remotes" mode with an explicit
  keep-priority ordering of remotes — winners stay, losers are flagged for
  review-then-delete (never auto-delete; Photos performChanges lesson).
- Face clusters: name/merge/hide; person pages feed search + albums.

**Slideshow + AirPlay + Music (D)**
- Slideshow from any album/category/person/place: Ken Burns + crossfade
  transitions, video items play inline with their own audio.
- Apple Music accompaniment via MusicKit (user picks playlist/song);
  AVAudioSession ducks the music under any slideshow video's audio and
  restores after. Music playback must be gated on app-frontmost (the Haven
  bg-launch music hijack lesson).
- AirPlay: the slideshow renders through an AVSampleBufferDisplayLayer /
  AVPlayer-backed pipeline so system AirPlay picks it up cleanly; on tvOS
  the same slideshow engine runs natively.

## Theater (Phases E–F)

**Library + metadata (E)**
- Scanner over linked movie/TV source folders: filename parsing
  (movie (year), SxxEyy patterns), existing Kodi/Jellyfin `.nfo` + local
  artwork honored first.
- TMDB API for metadata + artwork (free tier with attribution; user can
  paste their own API key like the Google-credentials pattern; cached
  encrypted, artwork in the encrypted thumbnail cache).
- Mismatch correction: per-item "Fix match…" → TMDB search → override
  pinned in synced user state (survives rescans; export to .nfo optional).
- UI: Netflix-style shelves (Continue Watching, Recently Added, genres,
  collections), gorgeous poster/backdrop layouts, identical information
  architecture on all platforms; tvOS is a first-class target (focus
  engine, top-shelf extension for Continue Watching).

**Playback + offline + continuity (F)**
- Direct play through the existing streaming stack (RCStreamingResourceLoader)
  with HW decode for AVFoundation-supported codecs. Honest limit: full
  Jellyfin-style server transcoding of arbitrary codecs does NOT exist
  on-device; strategy is broad-codec direct play (VLCKit-class engine for
  mkv/DTS-style content) with AVPlayer preferred when the codec allows
  (keeps native AirPlay + PiP). Optional "optimize for offline" re-encode
  (VideoToolbox export) when downloading incompatible files.
- Offline: encrypted local copies (offline-pin infrastructure + per-file
  data keys under the rolling KEK), watchable anywhere, purgeable per-item.
- AirPlay: native via AVPlayer path; VLCKit path falls back to
  device-display mirroring (documented tradeoff in UI).
- "Handoff": no tvOS Handoff API exists — instead, watch positions sync via
  CloudKit within seconds and the Apple TV app reads the SAME remote
  directly (rclone config already syncs to tvOS), so the phone can start a
  movie, and the ATV resumes it from Continue Watching with the phone
  offline/asleep. This meets the actual goal (phone not occupied) without
  pretending to be Handoff.

---

## Phasing & sequencing

| Phase | Deliverable | Depends on |
|-------|-------------|-----------|
| A | Media Index Core (scan, encrypted index, sidecar ingestion, analysis pipeline skeleton) | — |
| B | Photos timeline UI: timeline/grid/zoom, map, albums, favorites, search v1, 360, open-in-remote | A |
| C | Faces, scene categories, duplicate/similar cleanup with scoping + keep-priorities | A/B |
| D | Slideshow + transitions + AirPlay + Apple Music ducking | B |
| E | Theater: scanner, TMDB + overrides, shelf UI (all platforms) | A |
| F | Theater playback: broad-codec engine, encrypted offline, Continue Watching sync, tvOS polish | E |

A is the multiplier — both features are thin UIs over it. B is the first
user-visible payoff. E can proceed in parallel with C/D once A is stable.

## Risks / open decisions
- Vision feature-print + face clustering quality on huge libraries needs a
  benchmark pass early in Phase C (budget: index 10k items overnight on
  iPhone-class hardware, incremental thereafter).
- Ranged-read EXIF on cold cloud backends: batch + cache aggressively;
  sidecars remove most of the need for Photos-export libraries.
- VLCKit licensing (LGPL) is App Store-compatible as shipped by others;
  confirm before Phase F.
- TMDB terms: attribution + non-commercial API tier; offer user-supplied
  key like the Google credentials flow.
- tvOS memory ceilings for the index: read-only replica with trimmed
  columns.
