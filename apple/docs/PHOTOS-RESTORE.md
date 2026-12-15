# Restore to Photos & backup format 2

Enter Space 7.1 can put backed-up media back into the Apple Photos library on
iOS, iPadOS and macOS — one item or a multi-selection — as the assets Photos
had, not as loose files. This document covers the backup layout that makes
that possible, how older backups are upgraded, and how a restore works.

## What an asset looks like in a backup

Photos Backup writes into `<destination>/<yyyy>/<MM>/<dd>/` (the asset's
creation date):

| File | PhotoKit resource | Since |
|---|---|---|
| `IMG_1234.HEIC` — the original, byte-exact | `.photo` / `.video` | 1.x (byte-exact since 7.1) |
| `IMG_1234.MOV` — Live Photo motion | `.pairedVideo` | 7.0.12 |
| `IMG_1234.DNG` — RAW of a RAW+JPEG pair | `.alternatePhoto` | 7.1 |
| `IMG_1234 Edits/FullSizeRender.HEIC` — rendered edit* | `.fullSizePhoto` / `.fullSizeVideo` | 1.x |
| `IMG_1234 Edits/FullSizeRender.mov` — rendered motion of an edited Live Photo | `.fullSizePairedVideo` | 7.1 |
| `IMG_1234 Edits/Adjustments.plist` — the edit envelope | `.adjustmentData` | 1.x |
| `IMG_1234.json` — sidecar | — | 1.x (format 2 since 7.1) |

\* Named after the original's extension even when the render is a JPEG, as
format 1 always did, so migrated and fresh backups are identical.

### Sidecar format 2

Format 1 keys are unchanged (older builds and `AppleSidecarIngestion` read
the file as a loose dictionary, so extra keys are harmless). Format 2 adds:

```json
{
  "formatVersion": 2,
  "cloudIdentifier": "…",            // PHCloudIdentifier — same on every device on the iCloud Photos library
  "isHidden": false,
  "mediaSubtypes": ["photoLive"],
  "albumPaths": [["Trips", "2024", "Italy"]],   // user albums only, with their folders
  "otherAlbums": ["Favorites", "Family"],       // smart/shared/synced: never recreated by a restore
  "resources": [                      // every file of the asset, relative to the sidecar's folder
    {"role": "photo", "filename": "IMG_1234.HEIC", "originalFilename": "IMG_1234.HEIC",
     "fileSize": 2481234, "uniformTypeIdentifier": "public.heic"},
    {"role": "pairedVideo", "filename": "IMG_1234.MOV", …},
    {"role": "fullSizePhoto", "filename": "IMG_1234 Edits/FullSizeRender.HEIC", …}
  ]
}
```

`albums` keeps its format-1 meaning (flat titles, smart albums included) for
the Photos Library sidebar. `role` values are `PhotosAssetRole` raw values —
a persisted contract. Reader: `PhotosBackupSidecar` (EnterSpaceShared).
Writer: `PhotosBackupManager.exportMetadataSidecar`.

## Upgrading existing backups (migration)

Every backup made before 7.1 is format 1. No user action is needed:

- `.pbsdb` gained an `asset_format(identifier, signature)` table (schema 2).
  It is additive — a pre-7.1 build opening the database ignores it, and this
  build creates it in an old database, so devices on mixed versions can share
  a destination.
- Each run, an asset that is already backed up but has no row (or whose
  signature — format version, has-adjustments, media subtypes — changed) is
  queued for an **upgrade** instead of being skipped. `modificationDate` is
  deliberately not part of the signature: Photos bumps it for background
  analysis.
- The upgrade (`PhotosBackupFormat.swift`) lists the day folder once
  (`PhotosBackupFolderLister`, a small LRU, so consecutive assets share a
  listing), **fills in missing files only**, rewrites the sidecar, and
  records the row. It never deletes, and never overwrites a companion (Live
  motion, RAW, edits): two photos with the same name on the same day share
  those paths, so an existing file may be another photo's. The one
  replacement it makes is a primary that isn't byte-identical to the PhotoKit
  resource — and only when the file there is provably the one this asset
  exported (`.pbsdb` records that path at exactly that size for this
  identifier). Sizes a remote reports as unknown (-1) are never "different".
  Writes go to a temp file that's swapped in on success, so a failed iCloud
  download never leaves a local backup without its file.
- It only touches a path the asset owns (`path_alias`); a path owned by
  another asset (or not recorded) is skipped WITHOUT recording the row, so it
  is retried once ownership settles.
- Rows are uploaded with the database on the usual count/time/suspension
  triggers, so an interrupted migration resumes rather than restarts.
- Fresh exports write format 2 directly and record their row.

## Deletion sync

"Sync deletions" removes a backed-up asset once it's gone from the library.
One `.pbsdb` is shared by every device backing up to a destination and
localIdentifiers are per device, so "not in my library" alone would read
another device's rows (and legacy rows keyed by the bare UUID) as deleted.
7.1 records which entries each device has seen in its own library
(`entry_device`, written once per asset as runs see it) and deletes only
entries THIS device claimed that are now gone. Format-2 assets take their
manifest's files with them (only when the sidecar's localIdentifier is the
deleted asset's). 7.1 also fixed the remote delete path, which ignored the
destination folder — before, deletion sync did nothing for backups in a
folder.

## Restoring

`PhotosLibraryRestorer` (EnterSpace/PhotosLibrary/PhotosLibraryRestore.swift),
presented by `PhotosRestoreSheet` from the multi-select toolbar, a thumbnail's
context menu, or the viewer.

1. **Resolve** each selected item into a `PhotosAssetBundle`: list its folder
   (cached per folder), list `<stem> Edits/` if present, download and parse
   the sidecar. `PhotosAssetBundleResolver` uses the format-2 manifest
   (keeping only files actually listed), falling back to conventions: Photos
   Backup's layout, RAW siblings, and Apple's own export naming
   (`IMG_E1234.*` edited copies, `IMG_1234.AAE`). Two selected rows for one
   asset (legacy RAW + JPEG tiles) restore once.
2. **Dedupe before downloading anything**, cheapest evidence first: this
   device's restore ledger (`PhotosRestoreLedger`, Application Support), the
   sidecar's `localIdentifier`, its `cloudIdentifier` mapped through
   `localIdentifierMappings`, then a fingerprint — same creation moment (±1 s)
   and media type plus matching pixel size or original filename.
3. **Create** one asset per bundle with `PHAssetCreationRequest`: primary +
   paired video + alternate photo, and — when
   `supportsAssetResourceTypes` accepts the combination — the adjustment data
   and renders, otherwise applied right after as a `PHContentEditingOutput`.
   Creation date, location, favorite and hidden come from the sidecar. If
   PhotoKit refuses the request (a Live pair whose content identifiers don't
   match, a RAW it won't take), it retries without the offending part and
   reports a note rather than failing the item.
4. **Albums** (`PhotosAlbumRebuilder`): format-2 `albumPaths` recreate the
   folder hierarchy; flat titles not covered by a path (e.g. albums added in
   Enter Space's library) become top-level albums — except those in
   `otherAlbums` (format 2), or, for format 1, the seven smart albums format
   1 recorded (English + this device's localized titles). Filled once per
   album at the end of the run.

Photos access: `.readWrite` (dedupe and albums need to read the library).
With limited access the sheet warns that duplicates can't be ruled out.

### Not restorable

No public API exists for People, Memories, shared albums, keywords/captions,
or "Date Added" (Photos sets it to the restore time). Photos Backup also
doesn't back up hidden photos, so those aren't in a backup to restore.

## Timeline grouping

`MediaIndexScanner.classify` folds companions into the item Photos would
show (`PhotosAssetBundleResolver.isFoldedCompanion`): the still of a RAW+JPEG
pair (the RAW stays as the tile, so the RAW category keeps every RAW), an `IMG_E1234` copy whose original exists, and
`FullSizeRender.*` / `Adjustments.plist` / `.AAE` / `.json` inside a
`<stem> Edits/` folder whose `<stem>` media is in the parent. A real folder
that happens to end in " Edits" is untouched. Rows indexed before 7.1 leave
the index on the next scan (the existing vanished-file diff).

### Live pairing is verified, not assumed

`classify` pairs a still with any same-named `.mov`, and unrelated files can
share a name. Two checks keep that from passing an unrelated video off as Live
motion:

- **Scanner** (`MediaIndexEXIF.liveEvidence`): the deep pass demotes a `.live`
  still to `.photo` only on certain evidence — Apple's maker note without the
  content identifier (key 17), or a non-Apple camera. A header that doesn't
  show the maker note is left alone. The next scan keeps the verdict and
  indexes the movie as its own `.video`. Stills indexed as Live before 7.1 are
  re-checked once per source.
- **Viewer** (`LivePhotoView.verifyMotion`): the LIVE badge and
  press-and-hold appear only when the movie carries
  `com.apple.quicktime.content.identifier`.

Restore reads through rclone's RC server (`RclonePhotosRestoreSource`), not
`DirectRcloneInterface`, whose single serial queue made a restore wait behind
any other rclone work.

## Tests

- `EnterSpaceTests/PhotosRestoreTests` — sidecar parsing (format 1 and 2,
  writer round-trip), resolver (backup layout, RAW pairs, Apple export
  naming, manifests), scanner folding, the `asset_format` table, album
  selection; and on the iOS Simulator only, against a real PhotoKit library:
  Live pair → one Live Photo, mismatched pair → still + note, edit → edit,
  end-to-end restore from a backup folder with nested albums and a dedupe
  second pass, and a fresh format-2 backup plus an in-place format-1 → 2
  migration.
- Soren: `soren run "Enter Space" photos-restore` (Scripts/photos-restore-qa.sh)
  runs them on a dedicated simulator with Photos access granted, and fails if
  the PhotoKit cases skip. It is in `release.requireGreen`.
