# Windows packs vs the Apple Enter Space

Apple sells **one** unlock (Monthly, Yearly or Lifetime) for everything; nothing is priced
per feature there. So per-pack prices cannot be copied from Apple; they are set by how much
of the Apple feature each Windows pack already covers. "Done" below means built and in the
click-through; read from the Apple source tree and App Store text, 2026-12-12.

| Pack | Apple capability | Windows now | Gap (deferred) | Parity | Price |
|---|---|---|---|---|---|
| **Space Inspector** | ncdu-style drill by size, multi-select bulk delete, QuickLook | Drill by size, biggest-first with %, multi-select (and select all in a folder) delete inside the scan | Preview | ~90% | $4.99 |
| **Doppel** | Exact + visually/audibly similar images, video, audio; Keep / Keep None / Invert; rule winners; persisted hash cache | Exact (native or downloaded hash), look-alike images, keep rules, Select extras / Invert / Keep all, persisted hash cache (re-scans download nothing for unchanged files), safe delete | Video and audio similarity | ~80% | $7.99 |
| **Photos** | Timeline, albums, map, 360°, RAW, video player, offline, album editing, restore, drag export | Timeline by year/month, folder albums, thumbnails, viewer, video | Map, RAW/HEIC, 360°, offline, album editing, restore | ~45% | $7.99 |
| **Music** | Library, player, playlists, play history, tag reading and fixing, watch sync, offline | Embedded tags (mp3, m4a, flac, ogg) over folder names, artists/albums/tracks, search, streaming with seek, playlists, recently played with play counts | Tag editing, offline | ~65% | $7.99 |
| **Theater** | Shelf, details, NFO publishing, disc split, subtitles, watch progress, search, offline, artwork | Shelf, NFO details, posters, `.srt`/`.vtt` subtitles beside the video (language labelled), search, streaming with seek, progress and continue-watching | Online artwork, disc split, offline | ~70% | $7.99 |
| **All Packs** | Everything, inside the one Apple unlock | All five, one-time, covers future packs | | | $29.99 |

Apple Lifetime owners get All Packs on Windows (licensing service, 3 installs, no Family
Sharing): `docs/LIFETIME-OWNERS.md`.

## Pricing

Owner-approved (2026-12-12): Inspector $4.99, Doppel $7.99, Photos $7.99, Music $7.99, Theater
$7.99, All Packs $29.99. The catalog in code and the Licensing catalog stay price-free: prices
live in the Licensing service's Stripe prices, never in the app or a public repo.

## Closed in this pass (no Worker needed)

Theater subtitles and search; Music tag reading and play history; Doppel hash cache, Invert and
Keep all; Inspector select-all (multi-select delete already existed). Tests: `internal/packs`
(tags, history, subtitles, cache), `internal/daemon` (routes, 402 on every new route), UI helper
tests, and new steps in the browser click-through.

Deferred: HEIC/RAW, map, 360°, video/audio similarity.

## Purchase and claim flow

Wired to the Licensing service through `internal/license/endpoints.json` (a copy of the
service's `clients/endpoints.json`, commit 794a3c4): `active` picks `test` or `live`
(`ESL_LICENSING_ENV` overrides), each environment has its base URL and pinned public keys.
While an environment has no pinned key the app sends nothing and the UI keeps its "Get" link
(`/api/license` reports `purchases:false`); the moment a key is pinned the Buy buttons,
Lifetime code box and installs list appear. Flow: `POST /v1/checkout` → browser → polling
`POST /v1/claim {session_id}` → licence verified offline; Lifetime: `POST /v1/claim {code}`;
background refresh (`/v1/licence/refresh`, 6-hourly, due under 5 days left) plus the signed
revocation list; 7 days offline grace for service licences only; `/v1/installs` and
`/v1/unlink` for the 3-install limit. Plan ids equal the pack ids (`inspector`, `doppel`,
`photos`, `music`, `theater`, `all`, plus `lifetime-owner`); confirmed by the Licensing service
(commit be6a685): all one-time, install limit 3, no Stripe prices yet.

## Still blocked on the Worker

- Pinning the test signing key (then flip `active`/`ESL_LICENSING_ENV` for live) and running
  this flow against `licensed-test` for real; today it is tested against a stub of the routes.
- The owner creating the Stripe prices (a pack checkout is refused until they are mapped) and
  pinning each environment's public key.
- `CHECKOUT_ALLOWED_ORIGINS` must include `https://wemiller.com` (the buy page's origin; the
  service checks origin only, so the `thanks/` path is fine).
- Not verified here: the new browser click-through steps (subtitle cues, tags, history,
  Invert) have not run, because UI tests run only in CI and nothing was pushed.
