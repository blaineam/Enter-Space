# File Provider versioning

How the Files extension (`EnterSpaceFiles`, `EnterSpaceFilesUI`) identifies versions of a
file, detects conflicts, and exposes the history a storage service keeps. The logic is in
`EnterSpaceShared/FileProviderVersioning.swift` (tests: `EnterSpaceTests/FileProviderVersioningTests.swift`).

## What the system gives a File Provider

`NSFileProviderReplicatedExtension` has exactly one versioning concept: `NSFileProviderItemVersion`
(a content blob and a metadata blob, each at most 128 bytes). The system uses it to decide when to
re-download (content changed on the server) and passes it back as `baseVersion` to `modifyItem`,
which is how a provider detects that the server moved under a local edit.

There is **no public API for a provider to publish old revisions** to the system's version browser
(Pages / Numbers / Keynote "Browse All Versions", Finder "Revert To"). Those use `NSFileVersion`
against the local copy; for a File Provider volume the local copy is only what the system
materialised. Checked against the macOS 27 / iOS 27 SDK headers: no `Revisions`, `VersionProviding`
or similar protocol exists. History from the service is therefore reachable only through Enter
Space's own UI: the **Version History** Files action (`ObjectVersionsView`), and the Time Portal.

## Version identity

| | |
|---|---|
| contentVersion | the server's modification time, byte for byte as the listing reported it (`2026-10-20T10:00:00Z`) |
| metadataVersion | the same bytes (the system stores it and otherwise ignores it) |
| source | `FileProviderItem.itemVersion`, through `FileProviderVersioning.versionData` |

Size, hash and revision id are **not** part of the identifier. The extension builds items in ~45
places (listing, lookup, upload echo, download echo, rename echo); only the modTime is carried
identically by all of them. A richer identifier that differed between two of them describes the same
file with two versions, and the system answers with a re-download over the open document (the
failure mode behind `stampedUploadDate`, the raw-modTime-string rule and the cache comments in
`FileProviderExtension`). The Go listing (`ListPaginated`) also does not surface hashes or revision
ids; adding them needs a rebuild of `rclone.xcframework`.

Same-second saves (services that round to the second, e.g. pCloud) are handled at upload time by
stamping the upload one second past the base (`FileProviderLogic.stampedUploadDate`).

## Conflict detection (`modifyItem`)

For a content upload, `baseVersion.contentVersion` is parsed back to a modTime. The server's current
`modTime` and `size` are read (`getFileInfoSync`) and compared with it, plus the size the extension
recorded for that same version (item cache), by `FileProviderVersioning.serverChanged`:

| situation | result |
|---|---|
| modTime equal (any RFC 3339 spelling), size equal or unknown | upload |
| modTime differs (newer **or** older) | conflict |
| modTime equal, size known on both sides and different | conflict (same-second overwrite) |
| base is a placeholder / template / unparseable | upload (nothing to compare) |
| file missing or server unreadable | upload (recreates, or fails by itself and is retried) |
| backend without modTimes (Go zero time) | compare size only |

On a conflict:

* the system passed `.failOnConflict` (declared with `NSExtensionFileProviderSupportsFailingUploadOnConflict`
  in both extension Info.plists): fail with `NSFileProviderError.localVersionConflictingWithServer`; the
  system merges and calls again.
* otherwise: **keep both**. The local edit is uploaded beside the original as
  `Name (Conflict <device> <yyyy-MM-dd HHmmss>).ext`, and the item completes with the server's
  version and `shouldFetchContent = true`, so the system brings the server's contents back to the
  original path (the resolution the header describes). Nothing is overwritten on the service.

Folders and packages (`.pages` etc., uploaded as a tree) keep their previous behaviour.

## Capability matrix

"History" = old versions of a file that rclone can list and restore. "Identity / conflicts" is the
same for every backend (above); only the quality of the inputs varies.

| Backend | modTime source | History in Enter Space | Notes |
|---|---|---|---|
| S3: AWS, MinIO, Wasabi, Ceph, Scaleway, Linode, Alibaba, Tencent, IBM COS, Backblaze S3 … | object metadata / `LastModified` | **list + restore** (`versions` option) | bucket versioning must be on; if it is off only the live version lists and the UI says there is no history |
| S3: Cloudflare R2, DigitalOcean Spaces, IDrive e2, Storj | as above | none | service has no S3 object versioning |
| Backblaze B2 (native) | upload time / `src_last_modified_millis` | **list + restore** (`versions` option) | B2 keeps all versions by default |
| Google Drive | `modifiedTime` | none | Drive keeps revisions; rclone has no list/restore for them (`keep_revision_forever` only) |
| Dropbox, Box, OneDrive / SharePoint, pCloud, Mega, Yandex, Koofr … | server modTime | none | services keep file versions; rclone does not expose them |
| Google Cloud Storage, Azure Blob | object time | none | object versioning exists server-side; rclone 1.74 has no `versions` option for either |
| SFTP, FTP, WebDAV / Nextcloud, SMB, HTTP | server mtime | none | Nextcloud versions live under a separate DAV endpoint rclone does not use |
| crypt, alias, chunker, compress, union, combine, hasher | wrapped backend | none | the `versions` option must reach the wrapped backend, and a crypt remote would show encrypted names |

Every backend, including "none", also has Enter Space's own history (`--backup-dir` versioning,
Time Portal), which does not depend on the service.

### How listing and restore work

Old versions are listed through an rclone connection string over the configured remote,
`<remote>,versions:<dir>`; rclone names each old object `name-vYYYY-MM-DD-HHMMSS-mmm.ext` (UTC) and
`FileProviderVersioning.objectVersions` pairs those names with the file. Restore is a
`copyto` from the versioned name onto the live path, which writes a new version: the version that
was live stays in the history, so a restore can itself be undone. `DirectRcloneInterface`:
`historySupport(remote:)`, `listObjectVersionsSync`, `restoreObjectVersionSync`. No Go changes.

## Limitations

* No integration with the system's own version browser (no public API; see above).
* Version identity is second-precision modTime, not a content hash or revision id.
* Native history needs bucket versioning to be switched on; Enter Space cannot read the bucket's
  versioning state (the rclone `versioning` command is not exported by the Go wrapper) and infers it
  from whether old versions list.
* `historySupport` decides from the config's `type` / `provider` only; an unlisted S3-compatible
  service that does not support versioning shows "no earlier versions".
* Keep-both leaves the user's edit in a conflict-named file on the service; the open document on this
  device is replaced by the server's contents.
