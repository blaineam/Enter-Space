//
//  WatchSyncEngine.swift
//  Enter Space
//
//  Executes one watch-media sync pass. Pure orchestration over injected
//  collaborators (source reader, transcoder, uplink) so the whole flow
//  is testable with mocks — no CloudKit, no AVFoundation, no mirrors in
//  tests.
//
//  Pass shape:
//    1. Build the DESIRED entry list from the user's selections by
//       enumerating media files in the Keep Offline mirrors.
//    2. Reconcile against the uploaded index (WatchSyncReconciler).
//    3. For each upload: decrypt original from the mirror to a temp →
//       transcode (photos→HEIC, video→HEVC, audio→AAC) → encrypt
//       (ESWMED01 under the watch media key) into the blob cache →
//       upload. Plaintext temps die immediately; the cached ciphertext
//       stays for WatchConnectivity serving. Then PUBLISH a fresh sealed
//       manifest (rev+1) covering everything uploaded SO FAR — debounced
//       by WatchSyncPublishPolicy so the watch still sees items land
//       during the pass without an O(library) republish per item. A
//       failure on one item is isolated (skip + tally) and never aborts
//       the rest of the pass.
//    4. Delete no-longer-desired items, then publish once more.
//
//  INCREMENTAL PUBLISH (the "one by one" behavior): successful item
//  uploads are followed by a manifest publish at a fresh, monotonically-
//  incrementing rev. The published manifest only ever references entries
//  whose media has actually been uploaded, so the watch-readable manifest
//  + the uploaded media stay consistent at every rev. The `onItemPublished`
//  callback lets the phone-side manager reflect the growing published
//  count in the UI as items appear.
//
//  PUBLISH CADENCE vs DURABILITY: a manifest publish rebuilds + seals +
//  uploads the WHOLE library (O(N)), so publishing after every item is
//  O(N²) over a large pass. The publish is therefore DEBOUNCED by
//  `WatchSyncPublishPolicy` (every N items or T seconds, first item
//  immediately, final flush always) — while per-item durability comes from
//  the separate O(1) `onItemUploaded` callback, which fires for EVERY item
//  the moment its media is on the transport so the caller can persist that
//  single row. A crash mid-pass loses at most the not-yet-published
//  manifest revs, never the knowledge of what was already uploaded.
//

import Foundation
import CryptoKit

// MARK: - Source abstraction

/// One candidate source file (full remote path, already known to be
/// mirrored locally by a Keep Offline pin).
struct WatchSyncSourceFile: Equatable, Sendable {
    let path: String      // full remote-relative path
    let name: String
    let size: Int64
    let modTime: String
    let mimeType: String
}

/// Reads originals out of the encrypted Keep Offline mirrors.
/// @MainActor-hopping is the implementation's business (OfflinePinManager
/// is MainActor); the engine just awaits.
protocol WatchSyncSourceReading: Sendable {
    func mediaFiles(remote: String, underPath path: String) async -> [WatchSyncSourceFile]
    /// Whether the local mirror backing this (remote, path) can be read RIGHT
    /// NOW. `false` means "can't tell what's here" — the Keep Offline pin is
    /// momentarily missing, or the mirror is locked / mid-rebuild — which is
    /// distinct from "readable and genuinely empty". The engine uses this to
    /// avoid DESTROYING already-synced watch media when a transient mirror
    /// outage makes a selection enumerate empty (otherwise the reconciler would
    /// delete every item, the watch would prune the blobs, and the whole set
    /// would have to re-transcode + re-upload + re-download once the mirror
    /// came back — the "watch sync went backwards" regression).
    func sourceAvailable(remote: String, underPath path: String) async -> Bool
    /// The media among exactly these files (normalized remote-relative
    /// paths) — a music selection's songs, which need not share a pin.
    func mediaFiles(remote: String, files: [String]) async -> [WatchSyncSourceFile]
    /// `sourceAvailable` for a list of files: false when none of them can be
    /// read right now although some were asked for.
    func sourceAvailable(remote: String, files: [String]) async -> Bool
    /// Decrypt one original to a plaintext temp file (caller deletes).
    func plaintextTempFile(remote: String, filePath: String) async throws -> URL
    /// Decrypt one original entirely in memory, refusing anything over
    /// `maxBytes`. Used for work that only needs to *look* at a file (still
    /// fingerprinting) — writing a plaintext temp file for that dirties the
    /// original's full size on disk, per item, every pass.
    func plaintextData(remote: String, filePath: String, maxBytes: Int) async throws -> Data?
}

extension WatchSyncSourceReading {
    /// Default keeps existing sources and tests source-compatible: assume the
    /// mirror is available (the historical behaviour) unless a source opts in
    /// to reporting outages. The real phone source overrides this.
    func sourceAvailable(remote: String, underPath path: String) async -> Bool { true }

    /// Default: everything the source has on the remote, narrowed to the list.
    func mediaFiles(remote: String, files: [String]) async -> [WatchSyncSourceFile] {
        let wanted = Set(files)
        return await mediaFiles(remote: remote, underPath: "").filter { wanted.contains(OfflinePin.normalize($0.path)) }
    }

    func sourceAvailable(remote: String, files: [String]) async -> Bool { true }

    /// Default routes through the temp file so mocks and older sources stay
    /// source-compatible; the mirror-backed source overrides it with a
    /// decrypt that never touches the disk.
    func plaintextData(remote: String, filePath: String, maxBytes: Int) async throws -> Data? {
        let url = try await plaintextTempFile(remote: remote, filePath: filePath)
        defer { try? FileManager.default.removeItem(at: url) }
        let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int) ?? nil
        if let size, size > maxBytes { return nil }
        return try? Data(contentsOf: url, options: .mappedIfSafe)
    }
}

// MARK: - Publish cadence

/// When the engine republishes the full sealed manifest during the upload
/// loop. A publish costs O(library) (rebuild + JSON-encode + AES-seal +
/// transport upload), so the policy bounds how often that price is paid;
/// per-item durability is unaffected (see `onItemUploaded`).
struct WatchSyncPublishPolicy: Sendable {
    /// Publish once this many items have landed since the last publish.
    var maxPendingItems: Int
    /// ... or once this much time has passed since the last publish (checked
    /// as each item lands, so a slow transcode stream still publishes every
    /// item, and with any finite interval the FIRST item of a pass publishes
    /// immediately).
    var maxInterval: TimeInterval

    /// The historical behaviour: a fresh manifest after EVERY item. O(N²)
    /// over a large pass — for tests pinning per-item mechanics.
    static let perItem = WatchSyncPublishPolicy(maxPendingItems: 1, maxInterval: 0)
    /// Production default: fast streams coalesce (at most one full republish
    /// per interval), slow transcode streams still land one by one.
    static let debounced = WatchSyncPublishPolicy(maxPendingItems: 25, maxInterval: 5)
}

// MARK: - Result

struct WatchSyncEngineResult {
    var uploaded = 0
    var deleted = 0
    var unchanged = 0
    var failed = 0
    var firstError: String?
    /// The manifest as published (nil when publishing itself failed).
    var manifest: WatchManifest?
    /// New uploaded-item index to persist.
    var uploadedIndex: [String: WatchUploadedItem] = [:]
    /// Per-selection rollups (selection id → (items, encrypted bytes)).
    var perSelection: [UUID: (items: Int, bytes: Int64)] = [:]
    /// The first item failure of each selection ("name: reason"), so a bad
    /// file in one folder is not reported against every other selection.
    var selectionErrors: [UUID: String] = [:]
}

// MARK: - Engine

struct WatchSyncEngine {
    let uplink: WatchSyncUplink
    let key: SymmetricKey
    let transcoder: WatchMediaTranscoding
    /// Paired watch screen class; per-selection quality tiers derive
    /// their transcode plan from it (WatchTranscodePlan.plan(for:quality:)).
    let screenClass: WatchScreenClass
    /// Ciphertext blob cache directory ("<id>.esw"). Uploaded blobs stay
    /// cached here so WatchConnectivity can serve them without a
    /// re-transcode; deletes prune the cache.
    let blobCacheDirectory: URL
    /// Favorite check, injected (FavoritesManager on the phone).
    let isFavorite: @Sendable (String, String) -> Bool
    /// Hidden-remote check, injected (`SharedData.isRemoteHidden` on the
    /// phone). When the item's source remote is hidden, the manifest entry
    /// is tagged `hidden` so the watch excludes it from the normal listing
    /// until the user reveals it with the custom passcode. Defaults to a
    /// "nothing hidden" closure so existing call sites + tests opt in.
    var isRemoteHidden: @Sendable (String) -> Bool = { _ in false }
    /// How often the full manifest republish happens during the upload loop.
    /// Defaults to the debounced production cadence; tests that pin per-item
    /// publish mechanics pass `.perItem`.
    var publishPolicy: WatchSyncPublishPolicy = .debounced
    /// The Music playlists to list in the manifest, given the items it is
    /// about to carry. Nil (the default, and in tests) publishes none.
    var playlists: (@Sendable ([WatchManifestEntry]) async -> [WatchPlaylist])?
    /// The album cover for a song that carries none of its own (the cover is
    /// often embedded in only one song of an album), already watch-sized.
    /// Nil (the default, and in tests) leaves such a song without a cover.
    var albumCover: (@Sendable (_ remote: String, _ path: String) async -> Data?)?

    func sync(
        selections: [WatchSyncSelection],
        source: WatchSyncSourceReading,
        previousUploads: [String: WatchUploadedItem],
        previousRev: Int,
        progress: (@Sendable (Int, Int) -> Void)? = nil,
        /// Invoked for EVERY item the moment its media + sealed meta are on
        /// the transport — BEFORE any manifest publish. This is the O(1)
        /// durability hook: the caller persists this single row so a crash
        /// mid-pass resumes with the item already uploaded (no re-transcode),
        /// regardless of how far behind the debounced manifest publish is.
        onItemUploaded: (@Sendable (WatchUploadedItem) -> Void)? = nil,
        /// Invoked AFTER each successful (debounced) manifest publish with the
        /// fresh rev, the cumulative published totals (items + encrypted bytes
        /// over the whole uploaded index), and the running PER-SELECTION
        /// rollup (selection id → items + encrypted bytes). The phone-side
        /// manager uses it to advance the live "Published to Watch" count and
        /// climb each folder's row count/size/time during the pass. The sealed
        /// manifest bytes are NOT passed — the engine itself caches them at
        /// `blobCacheDirectory/manifest.esw` (the same bytes it uploaded), so
        /// the caller never re-encodes or re-encrypts the manifest.
        onItemPublished: (@Sendable (_ rev: Int, _ published: (items: Int, bytes: Int64), _ liveRollup: [UUID: (items: Int, bytes: Int64)]) -> Void)? = nil
    ) async -> WatchSyncEngineResult {
        var result = WatchSyncEngineResult()
        try? FileManager.default.createDirectory(at: blobCacheDirectory, withIntermediateDirectories: true)

        // 1. Desired entries (selection id remembered for rollups and the
        // per-selection transcode plan). The selection's SYNC FILTERS are
        // applied here: media-kind toggles, original-size cap, subfolder
        // inclusion.
        var desired: [WatchManifestEntry] = []
        var selectionForItem: [String: UUID] = [:]
        var selectionById: [UUID: WatchSyncSelection] = [:]
        // Remotes whose mirror could NOT be read this pass. Their previously
        // synced items must be protected from deletion — an unreadable mirror
        // enumerates empty, which looks identical to "user removed everything"
        // but isn't. Protect at the remote level (conservative: a transient
        // outage defers, never destroys).
        var unavailableRemotes: Set<String> = []
        for selection in selections {
            selectionById[selection.id] = selection
            let files: [WatchSyncSourceFile]
            if let listed = selection.files {
                // A music selection: exactly these songs, wherever they are pinned.
                if await !source.sourceAvailable(remote: selection.remote, files: listed) {
                    unavailableRemotes.insert(selection.remote)
                }
                files = await source.mediaFiles(remote: selection.remote, files: listed)
            } else {
                if await !source.sourceAvailable(remote: selection.remote, underPath: selection.path) {
                    unavailableRemotes.insert(selection.remote)
                }
                files = await source.mediaFiles(remote: selection.remote, underPath: selection.path)
            }
            for file in files {
                guard let kind = WatchMediaKind.from(mimeType: file.mimeType) else { continue }
                guard selection.includesFile(path: file.path, size: file.size, kind: kind) else { continue }
                let id = WatchManifestEntry.itemID(remote: selection.remote, path: file.path)
                let parent = (file.path as NSString).deletingLastPathComponent
                // Path under the synced ROOT — lets the watch build a folder
                // tree when the selection is in PRESERVE-STRUCTURE mode. Carried
                // even in flat mode (cheap, backward-compatible) so toggling the
                // mode never needs a re-sync.
                let relative = selection.relativePath(forFilePath: file.path)
                let entry = WatchManifestEntry(
                    id: id,
                    remote: selection.remote,
                    path: file.path,
                    name: file.name,
                    folder: parent.isEmpty ? "\(selection.remote):" : "\(selection.remote):\(parent)",
                    kind: kind,
                    version: WatchManifestEntry.version(size: file.size, modTime: file.modTime),
                    encryptedBytes: previousUploads[id]?.entry.encryptedBytes ?? 0,
                    originalBytes: file.size,
                    isFavorite: isFavorite(selection.remote, file.path),
                    // Tag hidden when the SOURCE remote is hidden on the
                    // phone. The item still syncs through the same encrypted
                    // pipeline — the watch hides it from the normal listing.
                    hidden: isRemoteHidden(selection.remote),
                    relativePath: relative,
                    // Only meaningful with recursion on — a single-level
                    // selection has no tree to preserve.
                    browseStructured: selection.browseMode == .structured && selection.includeSubfolders,
                    // Source mod-time as epoch so the watch can sort by date.
                    sourceModified: Double(WatchManifestEntry.normalizedModTime(file.modTime))
                )
                desired.append(entry)
                if selectionForItem[id] == nil { selectionForItem[id] = selection.id }
            }
        }

        // 1b. Watch-suitability filter: drop VR/360 clips (the watch can't render
        // spherical/stereoscopic projection) and visually-duplicate items (keep
        // one). Excluded items fall out of `desired`, so the reconciler also
        // DELETES any that were synced before this filter existed — cleaning the
        // wrist library of unplayable + duplicate media automatically.
        desired = await filteredForWatch(desired, source: source)

        // 2. Reconcile.
        let diff = WatchSyncReconciler.diff(
            desired: desired,
            uploaded: previousUploads.mapValues { $0.version }
        )
        result.unchanged = diff.unchanged.count

        // 2a. Protect items the reconciler wants to DELETE only because their
        // source remote was unreadable this pass (not because the user removed
        // them). These are carried forward unchanged — never deleted from the
        // transport, never dropped from the published manifest — so the watch
        // keeps the media instead of pruning it and re-syncing from scratch.
        let protectedDeletes = Set(diff.deletes.filter { id in
            guard let remote = previousUploads[id]?.entry.remote else { return false }
            return unavailableRemotes.contains(remote)
        })

        var newIndex = previousUploads
        // BROWSE-METADATA REFRESH (no re-transcode): browse mode / relative
        // path are NOT part of the source `version`, so toggling FLAT⇄
        // STRUCTURED on the phone leaves every item "unchanged" — yet the
        // watch must see the new mode. Re-stamp the already-uploaded entries'
        // browse fields (and favourite/hidden, which can also change without a
        // source edit) from the freshly-built desired list so the republished
        // manifest carries the current choice without moving any media.
        let desiredByID = Dictionary(desired.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        for (id, uploaded) in newIndex {
            guard let want = desiredByID[id] else { continue }
            var refreshed = uploaded.entry
            refreshed.relativePath = want.relativePath
            refreshed.browseStructured = want.browseStructured
            refreshed.isFavorite = want.isFavorite
            refreshed.hidden = want.hidden
            refreshed.folder = want.folder
            refreshed.sourceModified = want.sourceModified
            newIndex[id] = WatchUploadedItem(entry: refreshed)
        }
        // Running manifest revision. Starts at previousRev and increments by
        // one for EVERY successful publish (per item, plus the post-delete
        // publish). The watch skips refresh work when rev is unchanged, so
        // strict monotonicity per published manifest is what lets it pull each
        // new item as it lands.
        var rev = previousRev
        // Debounce state: items landed since the last successful publish, and
        // when that publish happened. `distantPast` makes the FIRST item of a
        // pass publish immediately (the watch shows something right away); a
        // failed publish leaves both untouched so the next item retries.
        var pendingPublishCount = 0
        var lastPublishDate = Date.distantPast

        /// Build + seal + upload a manifest covering every desired item that is
        /// CURRENTLY uploaded (`newIndex`), bumping `rev` only on success. A
        /// publish failure is isolated: tallied, surfaced as firstError, and
        /// the pass continues — the rev does NOT advance, so the next publish
        /// retries at the same number and we never reference un-uploaded media.
        func publishManifest() async {
            var entries = desired.compactMap { newIndex[$0.id]?.entry }
            // Carry forward protected items (sources unreadable this pass) that
            // aren't in `desired` — without this they'd silently fall out of the
            // manifest and the watch would prune them anyway.
            for id in protectedDeletes where !desiredByID.keys.contains(id) {
                if let entry = newIndex[id]?.entry { entries.append(entry) }
            }
            entries.sort { ($0.folder, $0.name) < ($1.folder, $1.name) }
            let lists = await playlists?(entries)
            let candidate = WatchManifest(rev: rev + 1, entries: entries,
                                          playlists: (lists?.isEmpty ?? true) ? nil : lists)
            do {
                let sealed = try WatchMediaCrypto.encrypt(
                    WatchSyncJSON.encoder().encode(candidate), key: key)
                try await uplink.uploadManifest(rev: candidate.rev, ciphertext: sealed)
                rev = candidate.rev
                result.manifest = candidate
                pendingPublishCount = 0
                lastPublishDate = Date()
                // Cache the sealed manifest for WatchConnectivity serving —
                // the SAME bytes just uploaded, so no caller ever pays a
                // second encode + encrypt of the whole library.
                try? sealed.write(
                    to: blobCacheDirectory.appendingPathComponent("manifest.esw"),
                    options: .atomic)
                // Running PER-SELECTION rollup over everything published so far,
                // using the SAME accounting as the final rollup (step 5) so the
                // live row values match the end-of-pass totals. Keyed off the
                // published manifest's entries → their owning selection.
                var liveRollup: [UUID: (items: Int, bytes: Int64)] = [:]
                for entry in candidate.entries {
                    guard let selId = selectionForItem[entry.id] else { continue }
                    var roll = liveRollup[selId] ?? (0, 0)
                    roll.items += 1
                    roll.bytes += entry.encryptedBytes
                    liveRollup[selId] = roll
                }
                let published = (
                    items: newIndex.count,
                    bytes: newIndex.values.reduce(Int64(0)) { $0 + $1.entry.encryptedBytes })
                onItemPublished?(candidate.rev, published, liveRollup)
            } catch {
                result.failed += 1
                if result.firstError == nil { result.firstError = error.localizedDescription }
            }
        }

        // 3. Uploads, published ONE BY ONE. Progress is (items completed,
        // items to upload) — it drives the determinate bar on the Apple
        // Watch settings screen so a long transcode+upload pass is visibly
        // working through the queue. After EACH item that successfully
        // transcodes+encrypts+uploads, we re-publish the sealed manifest at
        // a fresh rev so the watch can pull that item immediately rather than
        // waiting for the whole 45-item batch. Per-item failures are isolated
        // (try/catch per item) and never abort the remaining items.
        // MIGRATION: re-transcode already-uploaded items whose watch blob is
        // larger than the source — they were synced before the "never bigger
        // than the source" rule and bloat the user's library. The diff calls
        // them "unchanged" (the source version didn't change), so detect them by
        // comparing the stored encrypted blob size against what a fresh encrypt
        // of the ORIGINAL would produce, and fold them into this pass. Re-
        // uploading overwrites the bloated blob (same item id + blob path).
        //
        // The threshold is the ENCRYPTED size of the original (plaintext +
        // ESWMED01 chunk framing), not the raw source size: AES-GCM + the
        // chunk headers add a roughly FIXED overhead, so a small file always
        // encrypts to several times its plaintext size. Comparing against the
        // raw source with a ratio (the old `originalBytes * 1.1`) therefore
        // flagged every small file as "bloated" on EVERY pass — re-uploading
        // the whole small-file library forever. Comparing against the expected
        // encrypted size, then allowing a 1.1x margin, only catches genuinely
        // oversized old transcodes and converges in one pass.
        let uploadIDs = Set(diff.uploads.map { $0.id })
        let oversized = desired.filter { entry in
            guard !uploadIDs.contains(entry.id), entry.originalBytes > 0,
                  let prev = previousUploads[entry.id]?.entry, prev.encryptedBytes > 0 else { return false }
            let expectedEncrypted = WatchMediaCrypto.encryptedSize(forPlaintextBytes: entry.originalBytes)
            return prev.encryptedBytes > Int64(Double(expectedEncrypted) * 1.1)
        }
        if !oversized.isEmpty {
            result.unchanged = max(0, result.unchanged - oversized.count)
        }

        // WHAT THE WEARER CAN SEE GOES FIRST: music, then photos, then videos,
        // and only then anything hidden behind the passcode (WatchSyncPriority;
        // the watch downloads in the same order). Uploads used to be dealt out
        // round-robin by kind with hidden items mixed in, so a large hidden
        // folder shared the queue with the songs someone was waiting for.
        let orderedUploads = WatchSyncPriority.ordered(diff.uploads + oversized)
        let totalUploads = orderedUploads.count
        progress?(0, totalUploads)
        for (uploadIndex, entry) in orderedUploads.enumerated() {
            progress?(uploadIndex, totalUploads)
            // If iOS is signalling memory pressure, pause between items so the
            // system (and any concurrent pass that just finished) can reclaim
            // before we decode/transcode the next original. Bounded wait so a
            // stuck pressure flag can't stall the batch forever.
            var pressureWaits = 0
            while BackgroundMemory.shared.underPressure && pressureWaits < 10 {
                try? await Task.sleep(nanoseconds: 1_500_000_000)
                pressureWaits += 1
            }
            do {
                var published = entry
                let plaintext = try await source.plaintextTempFile(remote: entry.remote, filePath: entry.path)
                defer { try? FileManager.default.removeItem(at: plaintext) }

                // Capture playback DURATION (video/audio) and AUDIO-PRESENCE
                // (video) from the full-quality source so the watch can show the
                // length + a "has sound" glyph while browsing, without ever
                // downloading the blob. Best-effort — never fails the item.
                if entry.kind == .video || entry.kind == .audio {
                    let probe = await WatchMediaProbe.inspect(plaintext)
                    published.durationSeconds = probe.duration
                    if entry.kind == .video { published.hasAudio = probe.hasAudio }
                } else if entry.kind == .photo {
                    published.isAnimated = WatchMediaProbe.isAnimatedImage(plaintext)
                }
                let quality = selectionForItem[entry.id]
                    .flatMap { selectionById[$0]?.quality } ?? .balanced
                let plan = WatchTranscodePlan.plan(for: screenClass, quality: quality)
                let transcoded = try await transcoder.transcode(input: plaintext, kind: entry.kind, plan: plan)
                defer { try? FileManager.default.removeItem(at: transcoded) }

                // GUARANTEE: never ship a watch blob bigger than the source.
                // Already-efficient sources (HEVC / VR-180 video, or a tiny photo
                // that re-encodes larger as HEIC) can transcode to MORE bytes than
                // the original — in which case the original is the better "compact"
                // copy. Pick whichever is smaller on disk.
                let fileSize: (URL) -> Int64 = { url in
                    ((try? FileManager.default.attributesOfItem(atPath: url.path)[.size]) as? NSNumber)?.int64Value ?? 0
                }
                let transcodedSize = fileSize(transcoded)
                let sourceSize = fileSize(plaintext)
                let blobSource = (sourceSize > 0 && transcodedSize > sourceSize) ? plaintext : transcoded

                // Watch list poster: a representative frame for video, a
                // downscaled image for photos, nil for audio. Best-effort —
                // generated from the ALREADY-TRANSCODED watch-scale media
                // (cheap, no second decode of the original) and carried
                // inside the sealed manifest. Never fails the item.
                published.thumbnail = await transcoder.posterImage(input: transcoded, kind: entry.kind)
                // Songs: read the tags (and the cover) from the ORIGINAL now —
                // the re-encoded watch copy does not keep them — so the watch
                // can sort its music by artist and album. Best-effort.
                if entry.kind == .audio {
                    let song = await WatchMusicTagging.read(plaintext)
                    published.music = song.tags
                    if published.thumbnail == nil { published.thumbnail = song.cover }
                    if published.thumbnail == nil, let albumCover {
                        published.thumbnail = await albumCover(entry.remote, entry.path)
                    }
                }

                let ciphertextURL = blobCacheDirectory.appendingPathComponent("\(entry.id).esw")
                try WatchMediaCrypto.encryptFile(at: blobSource, to: ciphertextURL, key: key)
                let attrs = try? FileManager.default.attributesOfItem(atPath: ciphertextURL.path)
                published.encryptedBytes = (attrs?[.size] as? Int64) ?? 0

                let sealedMeta = try WatchMediaCrypto.encrypt(JSONEncoder().encode(published), key: key)
                try await uplink.uploadItem(
                    id: published.id,
                    version: published.version,
                    sealedMeta: sealedMeta,
                    ciphertextFile: ciphertextURL
                )
                // Item's media is now on the transport. Add it to the index,
                // hand the caller the single row to persist (O(1) durability:
                // a crash from here on resumes without re-transcoding this
                // item), then republish the manifest on the debounced cadence
                // so the watch sees items land without paying an O(library)
                // rebuild + seal + upload for every single item.
                let uploadedItem = WatchUploadedItem(entry: published)
                newIndex[published.id] = uploadedItem
                result.uploaded += 1
                onItemUploaded?(uploadedItem)
                pendingPublishCount += 1
                if pendingPublishCount >= publishPolicy.maxPendingItems
                    || Date().timeIntervalSince(lastPublishDate) >= publishPolicy.maxInterval {
                    await publishManifest()
                }
            } catch {
                // FAILURE ISOLATION: one bad item (transcode/encrypt/upload)
                // is tallied and skipped; the loop continues with the rest and
                // the manifest never references its (absent) media.
                result.failed += 1
                if result.firstError == nil { result.firstError = error.localizedDescription }
                if let owner = selectionForItem[entry.id], result.selectionErrors[owner] == nil {
                    result.selectionErrors[owner] = "\(entry.name): \(error.localizedDescription)"
                }
            }
        }

        progress?(totalUploads, totalUploads)

        // 4. Deletes. Skip items protected by an unreadable source this pass —
        // they stay on the transport and in the manifest (carried forward above)
        // so the watch never prunes media just because a mirror blinked out.
        var didDelete = false
        for id in diff.deletes where !protectedDeletes.contains(id) {
            do {
                try await uplink.deleteItem(id: id)
                newIndex.removeValue(forKey: id)
                try? FileManager.default.removeItem(
                    at: blobCacheDirectory.appendingPathComponent("\(id).esw"))
                result.deleted += 1
                didDelete = true
            } catch {
                result.failed += 1
                if result.firstError == nil { result.firstError = error.localizedDescription }
            }
        }

        // 5. Final publish. The FLUSH of the debounced cadence: covers any
        // items uploaded since the last publish, guarantees a published
        // manifest even when there were no uploads (an all-unchanged pass
        // still bumps rev so the watch re-validates), and folds in any
        // deletes from step 4.
        if pendingPublishCount > 0 || didDelete || result.uploaded == 0 || result.manifest == nil {
            await publishManifest()
        }

        // Rollups over the final published set.
        let entries = result.manifest?.entries
            ?? desired.compactMap { newIndex[$0.id]?.entry }
        for entry in entries {
            guard let selId = selectionForItem[entry.id] else { continue }
            var roll = result.perSelection[selId] ?? (0, 0)
            roll.items += 1
            roll.bytes += entry.encryptedBytes
            result.perSelection[selId] = roll
        }
        result.uploadedIndex = newIndex
        return result
    }

    /// Drop VR/360 clips and visual duplicates from the watch sync set.
    /// Fingerprints (VR flag + perceptual hash) are cached on disk keyed by
    /// item+version so the decode is paid once. Favorited items win ties so a
    /// "starred" copy is never the one dropped from a duplicate pair.
    private func filteredForWatch(_ items: [WatchManifestEntry], source: WatchSyncSourceReading) async -> [WatchManifestEntry] {
        let cacheURL = blobCacheDirectory.appendingPathComponent("fingerprints.json")
        var cache: [String: WatchMediaFingerprint] =
            (try? JSONDecoder().decode([String: WatchMediaFingerprint].self,
                                       from: Data(contentsOf: cacheURL))) ?? [:]
        var changed = false
        // Fingerprinting a cold library is the most expensive thing this pass
        // does, and it used to bank NONE of it until the very last item: the
        // cache was written once at the end, so a pass cut short — the user
        // backgrounding the app, or RunningBoard reclaiming it, which it does
        // BECAUSE of this work — threw away every decode and the next pass
        // started from zero. That loop is what dirtied gigabytes a day. Flush
        // periodically so progress always survives.
        var unsaved = 0
        func flushCache(force: Bool = false) {
            guard changed, force || unsaved >= 32 else { return }
            try? JSONEncoder().encode(cache).write(to: cacheURL, options: .atomic)
            unsaved = 0
        }

        // 1. Fingerprint (cached) + drop VR. Filename VR markers are free; only
        //    non-VR items are decoded for a perceptual hash.
        var nonVR: [WatchManifestEntry] = []
        var liveKeys = Set<String>()
        for entry in items {
            let key = "\(entry.id)|\(entry.version)"
            liveKeys.insert(key)
            let fp: WatchMediaFingerprint
            if let cached = cache[key] {
                fp = cached
            } else if WatchMediaFingerprinter.filenameSuggestsVR(entry.name) {
                fp = WatchMediaFingerprint(isVR: true, phash: 0)
                cache[key] = fp; changed = true; unsaved += 1; flushCache()
            } else {
                var computed = WatchMediaFingerprint(isVR: false, phash: 0)
                if entry.kind == .video {
                    // A video needs a seekable file for AVFoundation, so this
                    // is the one case that still costs a plaintext temp file.
                    // Fetching a multi-GB original just to hash one frame isn't
                    // worth it — large VR is already caught by filename, and
                    // large unique videos rarely have visual duplicates.
                    let videoCap: Int64 = 300 * 1024 * 1024
                    if entry.originalBytes <= videoCap,
                       let temp = try? await source.plaintextTempFile(remote: entry.remote, filePath: entry.path) {
                        computed = await WatchMediaFingerprinter.fingerprint(
                            fileURL: temp, name: entry.name, kind: entry.kind)
                        try? FileManager.default.removeItem(at: temp)
                    }
                } else {
                    // Stills: ImageIO only reads the header and one downsampled
                    // thumbnail, so decrypt in memory and write nothing.
                    let stillCap = 256 * 1024 * 1024
                    if let data = try? await source.plaintextData(
                        remote: entry.remote, filePath: entry.path, maxBytes: stillCap), !data.isEmpty {
                        computed = WatchMediaFingerprinter.fingerprint(
                            data: data, name: entry.name, kind: entry.kind)
                    }
                }
                fp = computed
                cache[key] = fp; changed = true; unsaved += 1; flushCache()
            }
            if !fp.isVR { nonVR.append(entry) }
        }

        // 2. Visual de-dup. Deterministic order so the SAME item always wins
        //    across syncs (no flip-flopping); favorites sort first so a starred
        //    duplicate is the keeper. phash 0 = "uncomputable" → never deduped.
        let ordered = nonVR.sorted { a, b in
            if a.isFavorite != b.isFavorite { return a.isFavorite }
            return a.id < b.id
        }
        var kept: [WatchManifestEntry] = []
        var keptHashes: [UInt64] = []
        let threshold = 8
        for entry in ordered {
            let h = cache["\(entry.id)|\(entry.version)"]?.phash ?? 0
            if h != 0, keptHashes.contains(where: { WatchMediaFingerprinter.hamming($0, h) <= threshold }) {
                continue
            }
            kept.append(entry)
            if h != 0 { keptHashes.append(h) }
        }

        // Prune cache to the live key set so it can't grow unbounded, then save.
        if cache.count != liveKeys.count {
            cache = cache.filter { liveKeys.contains($0.key) }
            changed = true
        }
        flushCache(force: true)
        return kept
    }
}
