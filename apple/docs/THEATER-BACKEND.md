# Theater Metadata Backend (Phase E)

The platform-neutral metadata layer for the Theater media center
(see PHOTOS-AND-THEATER-PLAN.md, "Theater" section). Lives in
`EnterSpaceShared/Theater/` — pure Foundation + CryptoKit, compiles for
iOS, macOS, and tvOS (the tvOS target's MainActor-default isolation is
handled with explicit `nonisolated` types).

## Pieces

| File | Role |
|------|------|
| `MediaNameParser.swift` | Filename/dirname → `Candidate` (movie/episode, title, year, season/episodes incl. multi-episode + S00 specials + anime absolute numbering, edition, quality-tag stripping). Heuristics documented in the header. |
| `NFOReader.swift` | Kodi/Jellyfin `.nfo` XML → `NFOMetadata` (movie/tvshow/episodedetails; uniqueids, plot, genres, artwork refs). Survives trailing junk, concatenated `<episodedetails>` roots, URL-only stubs, Latin-1. |
| `TMDBClient.swift` | Thin async TMDB v3 client: search movie/tv, details (+credits), season payloads, image URLs (hardcoded w342 / w780 / original tiers). All requests behind the `TMDBTransport` seam; `TMDBRequestGate` enforces ≤4 concurrent + 250 ms launch spacing. |
| `TheaterLibraryModel.swift` | `TheaterItem` / `TheaterShow` / `TheaterMatch` value types; `MatchOverrideStore` protocol with in-memory + app-group implementations (CloudKit impl is a documented Phase F stub). |
| `TheaterScanner.swift` | Walks a `TheaterSourceListing` (rclone adapter in production, fakes in tests). Identification: `.nfo` first (authoritative ids, confidence 1.0), parser second. `resolve(item:using:overrides:)` = override → existing id → TMDB search with documented (yearScore, titleSimilarity, popularity) ranking. |
| `ArtworkCache.swift` | Encrypted-at-rest poster/backdrop cache: AES-GCM `.enc` files, key HKDF-derived from the stable `theater-artwork` KEK (`StableLocalDBKEK`), cache key = tmdb path + size tier. Returns `Data`/`CGImage`, never platform images. |

## API key

No baked-in TMDB key. `TheaterConfiguration.tmdbAPIKey` reads/writes the
synchronizable iCloud Keychain item (never defaults or KVS; legacy values migrate) (user pastes their own — same
pattern as the Google own-credentials flow). v3 hex keys go in
`?api_key=`; v4 "eyJ…" read tokens go in an `Authorization: Bearer`
header — both accepted automatically. Show
`TheaterConfiguration.tmdbAttribution` wherever TMDB data appears.

## What the shelf UI calls (Phase E UI / Phase F)

1. `TheaterScanner(listing: <rclone adapter>)` →
   `scan(remote:path:)` per linked source folder → `TheaterScanResult`
   (`items`, `shows`, `unresolved`).
2. For each `unresolved` item:
   `resolve(item:using:overrides:)` with a shared `TMDBClient` and the
   `AppGroupMatchOverrideStore`. Persist the returned `TheaterMatch`.
3. Detail data: `client.movieDetails(id:)` / `client.tvDetails(id:)` /
   `client.season(showID:seasonNumber:)` (episode names/stills/overviews
   ride in the season payload).
4. Artwork: `ArtworkCache.fetch(path:size:transport:)` with
   `posterPath`/`backdropPath`/`stillPath` from the TMDB models —
   `.w342` for shelf posters, `.w780` for backdrops/detail, `.original`
   for full-screen. `cgImage(forPath:size:)` for direct display.
5. "Fix match…": TMDB search UI → `setPinnedOverride(_:remote:path:)` →
   re-`resolve` (the override wins and survives rescans).

The production `TheaterSourceListing` adapter (recursive lsjson +
ranged .nfo reads through the normal rclone layer) is intentionally NOT
in this layer — it lands with the UI phase alongside the Media Index
Core (Phase A) integration.

## Episodes inside one file (season-set discs)

`EnterSpace/Theater/TheaterDiscLayout.swift` + the "Episodes inside one file"
extension at the end of `TheaterLibrary.swift`.

- **Names.** `MediaNameParser.parseDisc` reads a disc the way `SxxEyy` reads an
  episode: "D" is the disc. `S1D1`, `S01D01`, `S1 D2`, `S01 - Disc 2`,
  `Season 1 Disc 01`, `Season1Disc2`, `Disk`/`DVD`/`BD`, a bare `D2` or
  `Disc 2` folder inside a season folder, and a season-only name
  (`Show Season 1.mp4`, the whole season = disc 1). A season is required, and
  a bare `S` must touch its number and not follow an apostrophe (`Ocean's 11`).
  `Candidate.disc` carries the number; `episodes` is empty. Ripper names:
  a leading running count (`D19_SHOW_S6_D3`) is dropped; a cut-off label
  (`SHOW_SEASON_1_DIS`, `Show S5 Disc`) is disc **0** (number unknown);
  `Title3` / a side letter (`S2D1A`) is `Candidate.part`; `Ep. 5` after the
  disc makes an ordinary episode; other words after it are the episode's
  name (`episodeTitle`, matched against TMDB names); `S12_BONUS` is a
  season-level extra with no episode. Show grouping ignores a leading "The".
- **Which episodes.** `assignEpisodes` takes a season's disc files in order
  (disc, then part) with each file's video-track running time and TMDB's
  episode runtimes, and gives each the run of episodes that best fills it (a
  DP over the whole season, log-ratio cost capped at 0.7, accept within 15%).
  Around it: a missing disc number skips the episodes a typical disc of the
  set holds (0.25 per missing disc plus how far off typical); unnumbered discs
  are tried in every missing place (≤120 numberings); every runtime is
  stretched together by 0.85–1.15 (cost |log stretch|), for TMDB's rounded or
  broadcast runtimes and PAL speed-up; episodes left over after the last disc
  cost 0.02 each. A file that fits nothing (extras) stays one item. Titles
  named for an episode are matched by name first (`episode(named:)`), and the
  same disc ripped twice (same number, ±3% length) gets one place.
- **Long episode files.** Ordinary `SxxEyy` files are measured too: one read of
  the season's largest file; if it runs 1.5× its episode's runtime every file
  in the season is read. Mostly long ⇒ the files are discs in episode-number
  order; a few long ⇒ each holds its own episode and the following ones
  (`episodesStarting`). Checked once per season until its files change
  (`theaterLengthChecks.v1`).
- **Where each starts.** Two passes in `startDiscLayout`. Quick: runtimes
  stretched to the file give the expected starts, and a chapter mark within
  the window wins (`quickCut`); saved after every season, so episodes appear
  at once and survive a relaunch. Slow: for splits not settled by chapters,
  `listened` moves each start to the end of the best silent run within
  `listenWindow` (60–150 s each side, read over the network;
  `TheaterDiscProbe.silences`, AVAssetReader on the audio, 50 ms RMS frames),
  saved file by file (`theaterDiscRefined.v2`). Why a file was left unsplit
  is kept in `discLayoutNotes` and shown in the Episodes in This File sheet.
- **Result.** `discLayouts` (`theaterDiscLayouts.v2`, keyed remote+path+size)
  expands one `TheaterEpisodeFile` into one row per episode with
  `segmentStart`/`segmentEnd`. Split rows ride the peer manifest; a peer still
  showing an unsplit disc adopts them in `mergedEntry`. Each episode keeps its
  own watch keys (file key gets `\u{1F}@<start>`).
- **Playback.** `TheaterSubtitleComposition.prepare(asset, segment:)` cuts the
  composition to the episode, so positions, scrubber, end and Up Next are the
  episode's; subtitles are drawn with `timeOffset`. CarPlay plays the whole
  stream with `forwardPlaybackEndTime` and an episode-relative clock.
- **By hand.** "Episodes in This File…" (row menu on iOS/macOS, long-press on
  tvOS) stores the first–last episodes in `theaterEpisodeChoices.v1`; they win
  over the automatic match. Choices are local to the device; the resulting
  split publishes with the library.

## Tests

`EnterSpaceTests/Theater*Tests.swift` — 64 tests, no network, no real
keychain: 50+ parser fixtures (scene names, dots-as-spaces,
multi-episode, specials, anime), hostile .nfo shapes, canned TMDB JSON
through the transport seam, fake-listing scanner runs, scoring-contract
tests, and encrypted-cache round-trips (ciphertext-on-disk + wrong-key
fail-closed assertions). Run on macOS:

```
xcodebuild -project EnterSpace.xcodeproj -scheme EnterSpace \
  -destination 'platform=macOS,arch=arm64' -derivedDataPath /tmp/thm-dd \
  -only-testing:EnterSpaceTests/TheaterMediaNameParserTests \
  -only-testing:EnterSpaceTests/TheaterNFOReaderTests \
  -only-testing:EnterSpaceTests/TheaterTMDBClientTests \
  -only-testing:EnterSpaceTests/TheaterScannerTests \
  -only-testing:EnterSpaceTests/TheaterArtworkCacheTests \
  -only-testing:EnterSpaceTests/TheaterLibraryModelTests \
  test
```
