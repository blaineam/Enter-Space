# Windows packs vs the Apple Enter Space

Apple sells **one** unlock (Monthly, Yearly or Lifetime) for everything; nothing is priced
per feature there. So per-pack prices cannot be copied from Apple; they are set by how much
of the Apple feature each Windows pack already covers. "Done" below means built and in the
click-through; read from the Apple source tree and App Store text, 2026-12-12.

| Pack | Apple capability | Windows today | Gap (not built) | Parity | Price now |
|---|---|---|---|---|---|
| **Space Inspector** | ncdu-style drill by size, multi-select bulk delete, QuickLook | Drill by size, biggest-first with %, delete files/folders inside the scan | Multi-select bulk delete, preview | ~80% | $4.99 |
| **Doppel** | Exact + visually/audibly similar images, video, audio; Keep / Keep None / Invert; rule winners; persisted hash cache | Exact (native or downloaded hash), look-alike images (DCT hash), keep rules, safe delete | Video and audio similarity, Invert / Keep None, persisted hash cache (re-scan re-downloads) | ~55% | $7.99 |
| **Photos** | Timeline, albums, map, 360°, RAW, video player, offline, album editing, restore, drag export | Timeline by year/month, folder albums, thumbnails, viewer, video | Map, RAW/HEIC, 360°, offline, album editing, restore | ~45% | $9.99 |
| **Music** | Library, player, playlists, play history, tag reading and fixing, watch sync, offline | Artists/albums/tracks by folder names, search, streaming with seek, playlists | Tags (ID3/MP4), play history, tag fixing, offline | ~45% | $9.99 |
| **Theater** | Shelf, details, NFO publishing, disc split, subtitles, watch progress, search, offline, artwork | Shelf, NFO details, posters, streaming with seek, progress and continue-watching | Subtitles, search, online artwork, disc split, offline | ~50% | $9.99 |
| **All Packs** | Everything, inside the one Apple unlock | All five, one-time, covers future packs | | | $29.99 |

Apple Lifetime owners get All Packs on Windows (licensing service, 3 installs, no Family
Sharing): `docs/LIFETIME-OWNERS.md`.

## Pricing read

- Inspector and Doppel are priced about right for what they do. All Packs at $29.99 is below
  the sum ($42.95) and below Apple's Lifetime.
- Photos, Music and Theater at $9.99 each are the pack prices with the lowest parity. Either
  close the cheap gaps first (below) or launch them at $7.99 and keep All Packs at $29.99.
  Owner call; I have not changed any price.
- No Apple feature is gated differently on Windows: the free core (drive, syncs, backups,
  Time Portal, tray) stays free.

## Gaps closable without the Worker (Windows and Linux, no owner hands)

Sidecar subtitles (`.srt`/`.vtt`) and search in Theater; ID3/MP4 tag reading in Music; hash
cache and Invert / Keep None in Doppel; multi-select delete in Inspector; play history.
HEIC/RAW, map, 360° and video/audio similarity are larger (codecs, ffmpeg) and I would defer them.

## Blocked only on the licensing Worker

- Settings purchase flow: checkout button → success → `/v1/claim` → store licence → background
  refresh (today: paste a key or `esl license KEY`; the locked view has a buy link only).
- Apple Lifetime claim (code entry, 3 installs, unlink) and refund revocation via the signed list.
- Tests against the Worker test host (`licensed-test`), then the live host; hostnames stay
  configuration, not hard-coded. Licence `p` stays `enter-space-windows`; shared ESL1 vector is in
  the notes folder.
- Linux: the paid tabs are the same daemon UI, so Linux gets them; only the Windows and
  Arm click-through has run in CI, a Linux browser run has not.
