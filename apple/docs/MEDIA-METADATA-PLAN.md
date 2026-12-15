# Media metadata and disc splitting: Enter Space + Sami

Status: first version built, 2026-12-01 (see "What is built" below). The rest is
still proposal. Items marked (unverified) came from a code search that was not re-checked.

## What is built (2026-12-01)

All unit-tested (stub services, in-memory remotes); none of it has been run against a
real remote or a real disc yet, and nothing is released.

| Piece | Where | Notes |
|---|---|---|
| MP4/M4A keep external ids | Lathe 1.4.3 (`MP4InPlace`, `MetadataWriter`, `MetadataReader`) | `----` freeform atoms named `LATHE:ID:<key>`; same name as the ID3 `TXXX` frame. QuickTime `.mov` does not store them |
| Cut a long MP4/M4V/MOV into tagged pieces | Lathe 1.4.4 `SegmentCutter` | Passthrough, all tracks kept, fast start, tags in place. Cut points begin on sync samples, so a piece can run long (`drift`). No MKV/ISO/BDMV |
| Album lookup | ES `EnterSpaceShared/Music/MusicLookup.swift` | MusicBrainz (no key, 1 req/s) and Discogs (user's own token). Aligner pairs release tracks with files by title first |
| Write tags into music files | ES `Music/MusicTagWriting.swift`, `MusicFixTags.swift`, `MusicFixTagsSheet.swift` | MP3 and M4A. Album page > More > Fix Tags… |
| Safe remote replace | ES `Music/MusicFileSwap.swift`, `RcloneMusicFileOps.swift` | Upload under a hidden temp name, size check, original moved to `.enterspace-originals/<stamp>/`, then rename; rolls back on failure |
| Library follows a rewrite | `MusicLibrary.tagsWereRewritten`, `MusicRemoteCache` generation hash | Cover caches cleared; hash now covers album artist, genre, year, track, disc and cover size |
| NFO writing | ES `EnterSpaceShared/Theater/TheaterNFOWriter.swift`, `Theater/TheaterNFOPublisher.swift` | Theater detail page > Save NFO to Folder. Existing NFOs are kept in the originals folder |
| Real disc split | ES `Theater/TheaterDiscSplit.swift`, `TheaterDiscSplitSheet.swift` | Show page > Split Into Episodes… for MP4/M4V/MOV discs Theater already cut virtually. Downloads the disc, cuts, uploads pieces and NFOs, keeps the disc |

Decisions that differ from the plan below:
- **ES writes music tags itself** through Lathe's `LatheMeta`, rather than staging a job for
  Sami. It is the same writer, and it avoids a new App Group for a tag-only change.
- **Sami is not involved yet.** The shared job folder (`job.json` / `result.json`) is not
  built; it would only be needed to hand heavy video work (optimize after split) to Sami.
- **Video corrections are NFO files**, as proposed. Embedding tags in a whole video file is
  not built: on a remote it means re-uploading the file.
- **Music service terms are not settled.** Discogs and Last.fm pages could not be read;
  MusicBrainz's page says its free web service is non-commercial. The owner has decided to
  ship lookup as an optional client feature with the user's own key.

Not built: Sami job round trip, "optimize for streaming" after a split, MKV/ISO/BDMV discs,
FLAC tag writing, a lookup for video files' embedded tags, Theater reading embedded video
tags, syncing the Fix Match pin, iPhone-sized limits on very large discs.

## Goal

An optional way to keep a library clean and streamable:
look up metadata, correct it by hand, write it back so it survives a rebuild,
and split TV disc backups into tagged episodes.

## What already exists

| Piece | Where | State |
|---|---|---|
| TMDB matching, Fix Match pins | ES Theater (`TMDBClient`, `TheaterScanner`) | Works, user's own key |
| Episode assignment for multi-episode rips | ES `Theater/TheaterDiscLayout.swift` | Fits files to episodes by TMDB runtime; cuts at chapters or silence. Split is virtual (unverified: cut logic) |
| NFO reading (title, year, season, episode, TMDB id) | ES `NFOReader`, `TheaterScanner` | Read only |
| Music tag reading over ranged reads | ES `MusicTagReader` (unverified) | MP3, MP4, FLAC, Ogg |
| MP4-family and MP3 tag writing | Sami / Lathe `LatheMeta` (unverified) | No FLAC or MKV |
| TMDB lookup and tag editor | Sami | No music fields; see bugs below |
| Inbound `.lathehandoff` request | Sami `HandoffReceiver` (unverified) | Works on copies, no reply. ES never sends it |

Neither app has music lookup, cuts video into files, or parses ISO, VIDEO_TS or BDMV.
Theater does not read tags embedded in video files.

## Design decisions

### 1. Where a correction lives
- **Music:** real embedded tags. The index is built from them. Files are small.
- **Video:** an NFO beside the file (`tvshow.nfo` for shows) is the primary record.
  Embedding a tag means re-uploading the whole file on a remote, even if Sami
  patches only a few bytes locally. Embed when the file is being rewritten anyway
  (split or optimize), or when the user asks.
  - A local or synced Fix Match pin overrides NFO. A correction must clear or update the pin;
    clearing does not currently sync (unverified).
  - NFO title is read at scan. Confirm that later TMDB enrichment cannot replace it.
  - Embedded video tags only help other players until Theater learns to read them.

### 2. Enter Space owns the remote; Sami never writes to it
1. ES stages originals into a new app group shared by both apps, with `job.json`:
   job id, base size/mtime/hash per file, wanted metadata, episode plan, preset.
2. Sami does the work, shows results for review and correction, writes outputs and `result.json`.
3. ES commits: confirm the base is unchanged, upload under a temporary name, verify,
   move the original to a holding folder, rename into place, confirm.
4. Originals stay until the user deletes them. The scanners must ignore the holding folder.

Why not edit in place through Files or the mounted volume: a local save does not prove
an upload, versioning is opt-in and best-effort, and crypt remotes expose no content hash.
`WriteFileStream` uploads straight to the final name, and `RcatSize` may remove the
destination on a failed check (unverified, inferred). Do not use it to overwrite originals.

### 3. A commit must carry library state (unverified)
- Set a new mtime, or FileProvider and the indexes may not see the change.
- Clear cached album art; it is keyed by album, and published thumbnails are skipped if the name exists.
- Include genre, year, track numbers, album artist and art in the music manifest generation hash,
  and make sure an override-only change is saved to the index.
- Move playlists, play counts, movie pins, episode choices and offline copies on rename or resize.
- Mirrors prefer the largest copy, so a smaller transcode would lose to the old file.
- Direct range reads cache the remote object for 5 minutes.

### 4. Split plan comes from Enter Space
ES already decides which episodes a rip holds. Show that plan for confirmation, then send
start/end, season, episode and TMDB ids to Sami. Sami cuts and encodes each segment,
writes the tags and the NFO. Bonus material is left alone and never silently discarded.

### 5. "Optimized for streaming"
Sami today keeps only the first audio track (stereo AAC on HEVC/H.264), no subtitles or
chapters on that path, and does not request fast start. Library mode needs all wanted
audio and subtitle tracks, surround, fast start, a matching file extension, and a
duration and track check before anything is replaced. HDR on the HEVC path needs testing.

## Disc backup formats, easiest first
| Tier | Input | Extra work |
|---|---|---|
| A | One MP4/M4V/MOV holding several episodes | Cut, encode, tag |
| B | MKV (for example MakeMKV output) | A Matroska reader and codec coverage (DTS, TrueHD, VC-1, image subtitles untested) |
| C | ISO, VIDEO_TS, BDMV folders | Title/playlist parsing, MPEG-2/VC-1, deinterlacing, image subtitles |

Only backups that are already decrypted. Neither app should remove disc copy protection.
Tiers B and C may need FFmpeg or similar: a licensing and App Review decision.

## Lookup service terms (read 2026-11-30)
- **TMDB:** the standard licence "does not permit any commercial use"; charging for an app that
  integrates it needs a written agreement. No caching beyond 6 months. No explicit ban on
  writing metadata into a user's files, but derivatives are restricted: ask TMDB.
  Attribution and logo required. Enter Space and Sami are both paid and already use TMDB
  (with user keys). Sami shows no attribution notice; ES has the text (logo not checked).
  https://www.themoviedb.org/api-terms-of-use
- **AcoustID:** free service is non-commercial only. https://acoustid.org/webservice
- **MusicBrainz:** core data is CC0; free web service is non-commercial, commercial use needs a
  plan. 1 request/second, meaningful User-Agent. https://musicbrainz.org/doc/MusicBrainz_API
- **ShazamKit:** possible way to identify audio; its fields and terms were not checked.

### Owner direction (2026-11-30)
Music lookup must use a free service with the user's own API key, as TMDB does today.
Lookup stays optional; manual entry always works. The reasoning is that the apps sell
the tool, not the service. **The TMDB terms as written do not support this:** their
examples of commercial use include "Charging users a fee for Your Application" when it
has a TMDB integration. They say nothing either way about optional features or
user-supplied keys. Written confirmation from TMDB would settle it. Check each music
service's terms the same way before choosing one.

## Phases
0. Sami fixes, and settle TMDB licensing.
   - Tag editor: manual search uses kind `.unknown`; applying details blanks any field they lack;
     saving does not carry over the match's date or ids. MP4 writers do not store ids (unverified).
   - Folder video optimize replaces the original after only a smaller-size check.
1. Job round trip and safe commit, Mac first. Prove it with a metadata-only music job.
2. Music: lookup, music fields in the editor, art invalidation. MP3 and M4A first.
3. Video corrections: NFO writing, optional embedding.
4. Tier A splitting and library-grade optimize.
5. Tier B, then C, only if the user's backups need them.

iPhone and iPad can follow for tags. Long encodes stay on the Mac. No Sami on Apple TV or Watch.

## Open questions
- What format are the TV disc backups? This sets the size of phase 4 and 5.
- Is there a TMDB commercial agreement already?
- Music lookup: pay for a MetaBrainz plan, or find another source?
