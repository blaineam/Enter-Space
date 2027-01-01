# Windows packs vs the Apple Enter Space

Windows is **one plan**, like Apple: a monthly or yearly subscription (the yearly one with a 7-day free
trial) that unlocks every pack, on up to 10 of the buyer's computers. Mac/iOS Lifetime owners
get the same unlock through a code (`docs/LIFETIME-OWNERS.md`). Owner decision 2026-12-13;
the per-pack one-time prices planned before that are gone. Prices are never in the app or this
repo: the Licensing service's Stripe prices carry them and Checkout shows them before anyone
pays. "Done" below means built and in the click-through; read from the Apple source tree and
App Store text, 2026-12-12.

| Pack | Apple capability | Windows now | Gap (deferred) | Parity |
|---|---|---|---|---|
| **Space Inspector** | ncdu-style drill by size, multi-select bulk delete, QuickLook | Drill by size, biggest-first with %, multi-select (and select all in a folder) delete inside the scan | Preview | ~90% |
| **Doppel** | Exact + visually/audibly similar images, video, audio; Keep / Keep None / Invert; rule winners; persisted hash cache | Exact (native or downloaded hash), look-alike images, keep rules, Select extras / Invert / Keep all, persisted hash cache (re-scans download nothing for unchanged files), safe delete | Video and audio similarity | ~80% |
| **Photos** | Timeline, albums, map, 360°, RAW, video player, offline, album editing, restore, drag export | Timeline by year/month, folder albums, thumbnails, viewer, video | Map, RAW/HEIC, 360°, offline, album editing, restore | ~45% |
| **Music** | Library, player, playlists, play history, tag reading and fixing, watch sync, offline | Embedded tags (mp3, m4a, flac, ogg) over folder names, artists/albums/tracks, search, streaming with seek, playlists, recently played with play counts | Tag editing, offline | ~65% |
| **Theater** | Shelf, details, NFO publishing, disc split, subtitles, watch progress, search, offline, artwork | Shelf, NFO details, posters, `.srt`/`.vtt` subtitles beside the video (language labelled), search, streaming with seek, progress and continue-watching | Online artwork, disc split, offline | ~70% |

## Closed in this pass (no Worker needed)

Theater subtitles and search; Music tag reading and play history; Doppel hash cache, Invert and
Keep all; Inspector select-all (multi-select delete already existed). Tests: `internal/packs`
(tags, history, subtitles, cache), `internal/daemon` (routes, 402 on every new route), UI helper
tests, and new steps in the browser click-through.

Deferred: HEIC/RAW, map, 360°, video/audio similarity.

## Purchase and claim flow

Wired to the Licensing service through `internal/license/endpoints.json` (a copy of the
service's `clients/endpoints.json`): `active` picks `test` or `live` and each environment has
its base URL and pinned public key. **Our copy ships `active: "live"`** since 2026-12-14 (the owner said go;
live Stripe is real money). If it ever says `test` again the app offers no purchase at all (`/api/license` reports `purchases:false`, the UI keeps its "Get Enter Space" link); a developer enables the test service with `go build -tags esltest ./cmd/esl` and `LICENSING_ENV=test` (or `ESL_LICENSING_ENV`). A released build ignores both.

Plans (read from `GET /v1/plans/enterspace-light`, never invented): `monthly` and `yearly`
(subscription; only `yearly` has a 7-day free trial, for an account's first subscription), `lifetime-owner`
(one-time, Apple Lifetime code only). All carry feature `all`; install limit 10.

Flow: the Settings Packs card and each locked tab open the plans screen, which states each plan's own terms (the day of the first payment for yearly) before anyone is sent to Checkout → `POST /v1/checkout` → browser →
the app polls `POST /v1/claim {session_id, app, install_id, label}` → licence verified offline
against the pinned key. **Every licence belongs to an install**: a stable per-machine
`install_id` is sent on every claim; at 10 computers the service answers 409 `install_limit`
and the app says to remove a computer first (`GET /v1/installs`, `POST /v1/unlink`, listed in
the Packs card). Lifetime: `POST /v1/claim {code, app, install_id}`. Background refresh
(`/v1/licence/refresh`, 6-hourly, due under 5 days left or past its end, and every 15 minutes while the service can't be
reached) plus the signed revocation list; 7 days offline grace for service licences only. A
lapsed or cancelled subscription simply stops refreshing and the packs lock when the licence
expires.

## Still open

- Stripe price mapping is the Licensing owner's; checkout is refused (409
  `plan_has_no_stripe_price`) until it exists, and the app shows a plain "try again later".
- Flip `active` to `live` only on the owner's word.
- `CHECKOUT_ALLOWED_ORIGINS` must include `https://wemiller.com` (the buy page's origin).
- Tested against a stub of the service's routes plus the click-through for the locked and
  unlocked screens; a real Stripe test-card purchase on `licensed-test` has not been run.
