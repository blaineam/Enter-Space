# Packs and licenses

The source stays open. What you pay for is the official signed build, updates and the packs below. Anyone can still compile it themselves.

## What is free and what is a pack

| | |
|---|---|
| **Free** | One storage account (with any encryption or alias layers on it): the drive in File Explorer or the file manager, upload and download, Time Portal browsing and restores, the tray, the settings window. Always free: reading, downloading and restoring your own data, and encryption |
| **Paid: more accounts, sync, automation** | A second storage account; saved sync jobs and backups; anything that runs by itself (schedules, at start, when a drive is plugged in). See `docs/FREE-TIER.md` |
| **Pack: Theater** | Movie and TV shelf over your storage |
| **Pack: Photos** | Photo timeline over your storage |
| **Pack: Music** | Music library over your storage |
| **Pack: Doppel** | Duplicate finder, exact and look-alike |
| **Pack: Space Inspector** | What is using space, folder by folder |
| **All packs** (lifetime) | Every pack above, including ones added later |

There is no subscription and no per-use charge. Prices live in the checkout, not in the app.

## What the packs do

- **Space Inspector** (`/api/inspector/*`): walks a remote or folder one listing at a time (no downloads), keeps per-folder totals and each folder's 50 biggest files, shows biggest-first with percentages, and deletes files or folders inside the scanned root only.
- **Doppel** (`/api/doppel/*`): groups files by size and hash. Backends with native hashes (Drive, S3, OneDrive…) cost nothing extra; for others, only files sharing a size are downloaded and hashed. *Look-alike* mode downloads each picture (up to 40 MB, 20,000 pictures) and compares a 64-bit DCT perceptual hash (distance ≤ 10, like the Apple app). A keep rule (oldest, newest, largest, shortest name) marks one copy per group. Deleting refuses paths that are not in the last scan and refuses to remove every copy of a group.
- **Photos / Music / Theater** (`/api/photos|music|theater/*`): `scan` reads listings only (Theater also reads small `.nfo` files) and saves an index under the state folder. Dates come from names like `IMG_20240315_…` or `…/2024/03/…`, else the modified time. Music reads `Artist/Album/NN - Title`; Theater tells episodes (`S01E02`, `1x02`) from movies, cleans release tags, uses `poster.jpg`/`folder.jpg` beside the video. `stream` serves audio and video with HTTP Range (seeking reads only the bytes needed, through rclone), `thumb` serves a cached JPEG preview. Both only serve paths that are in the index. Theater remembers progress per file; Music keeps playlists. Music reads embedded tags (mp3, m4a, flac, ogg) over folder names and keeps a play history; Theater serves `.srt`/`.vtt` files beside a video as subtitles and has search. Not done yet: online metadata, RAW/HEIC previews, video thumbnails, tag editing.
- Locked, each route answers `402 {error, feature, buyUrl}` and the tab shows the pack with a link to get it. The free core never touches these routes.

## How a key works

`ESL1.<claims>.<signature>`: base64url JSON, signed with Ed25519 (`internal/license`).

- The app embeds only public keys (`keys.go`; more than one allows rotation), so it verifies offline and never phones home.
- Claims: order id, product (`enter-space-windows`), packs, issue time, optional expiry, and a masked holder (`j***@example.com`).
- A key for another product, a tampered key, a non-canonical encoding and an expired key are all refused.
- Refunds: the worker publishes a signed revocation list (`ESLR1`). The app keeps the newest list it saw, never accepts an older one, and a missing list never locks anyone out.
- `all` grants every feature, including ones that do not exist yet.

Service-issued licences (Stripe checkout, Mac/iOS Lifetime codes) carry an account claim `a`: the app refreshes them in the background, keeps them working 7 days past expiry while offline, and applies the signed revocation list. See `docs/PACKS-PARITY.md` (purchase flow) and `docs/LIFETIME-OWNERS.md`.

In the app: Settings → Packs, or `esl license KEY`. Gated API routes answer `402` with the pack and the buy link (`daemon.requires`).

## Issuing keys

The private key is a 32-byte seed. It lives in the issuer's macOS Keychain (`esl-license-signing-key`) and, once deployed, as the worker secret `SIGNING_KEY`. It is never in the repo.

```
go build -o eslkey ./cmd/eslkey
ESL_SIGNING_KEY=$(security find-generic-password -a license-signing -s esl-license-signing-key -w) \
  ./eslkey sign -id gift-001 -features theater,music -holder "A. Friend"
./eslkey verify TOKEN
ESL_SIGNING_KEY=… ./eslkey revoke ls-<order>   # prints a signed revocation list
```

## Selling outside the Microsoft Store

> **Superseded (2026-12-14).** Windows purchases are sold through the shared Licensing service (Stripe, `licensed.wemiller.com`), which the
> app reaches through `internal/license/endpoints.json`. The Lemon Squeezy / Paddle worker described below (`server/license-worker`) is not
> deployed and not used; it is kept for its test vectors and as a reference. See `server/license-worker/README.md`.


A merchant of record (Lemon Squeezy or Paddle) is the seller: it takes payment, handles VAT and sales tax, EU trader duties and refunds. `server/license-worker` turns its webhooks into keys:

1. Create one product per pack and one for All packs in the processor.
2. Put their ids in `PRODUCTS` in `wrangler.toml`, e.g. `{"123":["theater"],"456":["all"]}`.
3. `wrangler kv namespace create LICENSES`, paste the id, then `wrangler secret put SIGNING_KEY` and the processor's webhook secret (`LS_WEBHOOK_SECRET` or `PADDLE_WEBHOOK_SECRET`).
4. Point the processor's webhook at `/webhook/lemonsqueezy` or `/webhook/paddle`; send buyers to a page that shows `/claim?order=<uuid>` after checkout.
5. Test mode first: a test order must mint a key that `eslkey verify` accepts.

The worker's `/claim` treats the order id as the secret, so it only accepts UUID-length ids (the Lemon Squeezy `identifier`, a Paddle `txn_…` id), never the sequential order number.

Nothing is deployed, and nothing will be: this design was replaced by the Licensing service.

## Tests

`go test ./internal/license ./internal/daemon`, `node --test server/license-worker/test/`, and the `license` step of the end-to-end suite. The Go suite verifies a key minted by the JavaScript worker, so the two sides cannot drift.
