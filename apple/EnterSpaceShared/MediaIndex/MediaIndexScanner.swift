//
//  MediaIndexScanner.swift
//  EnterSpaceShared
//
//  Ingestion pipeline for the Media Index Core (Phase A of
//  docs/PHOTOS-AND-THEATER-PLAN.md):
//
//    1. One recursive listing per linked source folder (operations/list
//       with recurse, same as DoppelScanner — crypt remotes stay
//       transparent because everything rides the normal rclone layer).
//    2. Cheap metadata pass: kind classification, Live-Photo/poster
//       pairing, size/mtime, capture fallback — all from the listing. The
//       capture fallback is a LADDER: filename-embedded timestamp first
//       (MediaIndexFilenameDate — sync pipelines stamp the remote mtime
//       with the UPLOAD time, so mtime alone mis-bucketed years-old media
//       under "today"), then mtime as the true last resort.
//    3. Ranged-read deep pass: first 256 KB per new/changed item — EXIF
//       (ImageIO) for stills, moov/mvhd (+ mdta creationdate metadata) for
//       videos whose moov is at the head. Embedded dates OVERRIDE the
//       cheap-pass fallback; when the header has none, the filename date
//       re-applies so tail-moov/EXIF-less files still never surface the
//       upload time as their capture moment.
//    4. Apple Photos sidecar ingestion (AppleSidecarIngestion) — albums
//       materialize as real albums; sidecar dates/GPS/favorites override
//       EXIF.
//    5. Incremental rescans: the listing is diffed against the per-source
//       cursor (size/mtime per item id); unchanged items only get their
//       scan generation touched, and items missing from a completed
//       listing are pruned.
//
//  Listing + ranged fetch are abstracted behind `MediaSourceListing` so
//  unit tests run against in-memory fakes; `RcloneMediaSourceListing` is
//  the production adapter.
//

#if !FILE_PROVIDER_EXTENSION

import Foundation
#if canImport(ImageIO)
import ImageIO
#endif

// MARK: - Listing abstraction

public nonisolated struct MediaSourceListingEntry: Sendable, Equatable {
    /// Path within the remote (source-root-prefixed, no "remote:").
    public var path: String
    public var name: String
    public var size: Int64
    public var modTime: Date?
    public var mimeType: String?
    public var isDir: Bool

    public init(path: String, name: String, size: Int64, modTime: Date?, mimeType: String? = nil, isDir: Bool = false) {
        self.path = path
        self.name = name
        self.size = size
        self.modTime = modTime
        self.mimeType = mimeType
        self.isDir = isDir
    }
}

public nonisolated protocol MediaSourceListing: Sendable {
    /// Recursive listing of every file under `path` on `remote`.
    func listRecursive(remote: String, path: String) async throws -> [MediaSourceListingEntry]
    /// First `maxBytes` of a file (server may return the whole thing when
    /// smaller — callers must tolerate both).
    func readPrefix(remote: String, path: String, maxBytes: Int) async throws -> Data
}

// MARK: - Scan summary

public nonisolated struct MediaIndexScanSummary: Sendable, Equatable {
    public var added = 0
    public var updated = 0
    public var unchanged = 0
    public var removed = 0
    public var deepScanned = 0
    public var sidecarsParsed = 0

    public init() {}
}

// MARK: - Scan progress

/// Where a scan is, for a readout the user can actually judge.
///
/// The pill used to say only "N indexed", counting rows in the DB — which
/// tells you nothing about how far along you are, and on a rescan of an
/// unchanged library never moves at all. A scan has a knowable denominator the
/// moment the listing lands, so report it.
public nonisolated struct MediaIndexScanProgress: Sendable, Equatable {
    public enum Stage: Sendable, Equatable {
        /// Walking the remote. No denominator yet — one recursive listing that
        /// can't report partial counts.
        case listing
        /// Writing the cheap metadata rows.
        case ingesting
        /// Reading sidecars for favorites/albums/dates.
        case sidecars
        /// Ranged EXIF/moov reads. The long pole, and the one worth watching.
        case reading
    }

    public var stage: Stage
    public var done: Int
    public var total: Int

    public init(stage: Stage, done: Int = 0, total: Int = 0) {
        self.stage = stage
        self.done = done
        self.total = total
    }

    /// 0…1, or nil while there's no denominator (the listing walk).
    public var fraction: Double? {
        guard total > 0 else { return nil }
        return min(max(Double(done) / Double(total), 0), 1)
    }
}

// MARK: - Scan errors

public nonisolated enum MediaIndexScanError: Error, LocalizedError {
    /// A listing returned no media for a source we already have rows for.
    /// Removal is driven by "in the cursor but not in the listing", so trusting
    /// this would delete the entire source. A backend answering empty for a
    /// populated folder is a failure wearing a success costume.
    case suspiciousEmptyListing(sourceID: String, known: Int)

    public var errorDescription: String? {
        switch self {
        case let .suspiciousEmptyListing(_, known):
            return "The remote listed no media for a folder with \(known) indexed items, "
                + "so nothing was removed from the index. Check the remote is reachable. "
                + "If you did empty the folder, use Rescan to confirm."
        }
    }
}

// MARK: - Scanner

public nonisolated final class MediaIndexScanner: Sendable {

    private let store: MediaIndexStore
    private let listing: any MediaSourceListing
    /// 256 KB covers JPEG/HEIC EXIF and front-loaded moov boxes.
    private let deepReadBytes: Int
    private let maxConcurrentReads: Int
    /// When a file yields no sidecar/EXIF/QuickTime/filename date, fall back
    /// to its mtime so the timeline stays populated; items with none of
    /// those land in "No Date". LAST resort only — a filename-embedded
    /// timestamp always outranks it (see `MediaIndexFilenameDate`), because
    /// synced/re-uploaded files carry the upload time as their mtime.
    private let captureFallsBackToMTime: Bool

    /// Called as the scan advances. Fires off whatever executor the scan runs
    /// on, so consumers must hop to their own isolation themselves.
    private let onProgress: (@Sendable (MediaIndexScanProgress) -> Void)?

    public init(
        store: MediaIndexStore,
        listing: any MediaSourceListing,
        deepReadBytes: Int = 256 * 1024,
        maxConcurrentReads: Int = 4,
        captureFallsBackToMTime: Bool = true,
        onProgress: (@Sendable (MediaIndexScanProgress) -> Void)? = nil
    ) {
        self.store = store
        self.listing = listing
        self.deepReadBytes = deepReadBytes
        self.maxConcurrentReads = maxConcurrentReads
        self.captureFallsBackToMTime = captureFallsBackToMTime
        self.onProgress = onProgress
    }

    private func report(_ stage: MediaIndexScanProgress.Stage, _ done: Int = 0, _ total: Int = 0) {
        onProgress?(MediaIndexScanProgress(stage: stage, done: done, total: total))
    }

    // MARK: Scan

    /// Standard incremental scan. `deepRescan` forces a full reprocess of the
    /// EXISTING index (see the overload below) — the mtime/generation cursor is
    /// ignored so re-listed items get their classification + sidecar metadata
    /// (kind = pano360, favorites, dates, GPS…) re-derived and upserted. This is
    /// what the "Rescan" toolbar drives after the classifier/sidecar logic
    /// changes, since an already-scanned library would otherwise skip every
    /// unchanged file.
    /// Paths the scanner must NEVER index. `.enterspace/` is the app's own
    /// published cache (manifest + generated thumbnails) — indexing it made
    /// the scan ingest its own thumbnail output, which grew the count, which
    /// triggered another publish, which produced more thumbs to index: an
    /// infinite feedback loop. Dot-directories anywhere in the path are
    /// excluded wholesale (hidden app/system state is never user media).
    ///
    /// THE single shared predicate: besides the scan-time listing filter, the
    /// store's launch repair pass (`purgeExcludedPathItems`), the manifest
    /// import filter (`importSlice`) and the publish filter (`exportSlice`)
    /// all reuse it, so "excluded" means the same thing at every layer.
    static func isExcludedPath(_ path: String) -> Bool {
        for component in path.split(separator: "/") where component.hasPrefix(".") {
            return true
        }
        return false
    }

    @discardableResult
    public func scan(source: MediaIndexSource, deepRescan: Bool = false) async throws -> MediaIndexScanSummary {
        var summary = MediaIndexScanSummary()

        report(.listing)
        let entries = try await listing.listRecursive(remote: source.remote, path: source.path)
            .filter { !$0.isDir && !Self.isExcludedPath($0.path) }
        var classified = Self.classify(entries: entries)
        let cursor = try await store.cursorEntries(sourceID: source.id)

        // LIVE PAIRS THE DEEP PASS DISPROVED. `classify` pairs a still with
        // any same-named `.mov` in its folder, but a photo and an unrelated
        // video can share a name (another device's video on the same day, a
        // camera's DSC_0001.JPG and DSC_0001.MOV from different shoots). The
        // deep pass reads the still's own metadata and demotes it to `.photo`
        // when it provably isn't a Live Photo (`MediaIndexEXIF.liveEvidence`).
        // Keep that verdict here — the cheap pass would otherwise reset the
        // still to `.live` — and give the movie its own timeline item again
        // instead of hiding it inside a photo it doesn't belong to.
        let liveIndices = classified.media.indices.filter { classified.media[$0].kind == .live }
        if !liveIndices.isEmpty {
            let demoted = try await store.itemIDs(sourceID: source.id, kind: .photo)
            var moviesByStem: [String: MediaSourceListingEntry] = [:]
            for entry in entries where (entry.name as NSString).pathExtension.lowercased() == "mov" {
                moviesByStem[Self.stemKey(entry.path)] = entry
            }
            for index in liveIndices {
                let still = classified.media[index].entry
                guard demoted.contains(MediaIndexStore.stableID(remote: source.remote, path: still.path)) else { continue }
                classified.media[index].kind = .photo
                if let movie = moviesByStem[Self.stemKey(still.path)] {
                    classified.media.append(ClassifiedEntry(entry: movie, kind: .video))
                }
            }
        }

        // One-time re-check of stills indexed as Live before the deep pass
        // could demote them (7.1): queue them for the deep pass once per
        // source, so a library's existing false pairs are corrected without
        // a manual deep rescan.
        let liveRecheckKey = "MediaIndex.liveEvidenceChecked.v1.\(source.id)"
        let needsLiveRecheck = !UserDefaults.standard.bool(forKey: liveRecheckKey)
        let previousGeneration = try await store.scanState(sourceID: source.id)?.generation ?? 0
        let generation = previousGeneration + 1

        // --- Diff media entries against the cursor -----------------------
        // A deep rescan treats EVERY item as changed: re-runs the cheap
        // classification (so name/aspect 360 promotions land), re-runs the
        // deep EXIF/moov pass, and — via the cleared sidecar cursor below —
        // re-parses every sidecar so favorites/dates re-apply to items that
        // were indexed before those code paths existed.
        var newOrChanged: [ClassifiedEntry] = []
        var deepRepairTargets: [ClassifiedEntry] = []
        // Files the cursor knows but this listing didn't return = deleted on
        // the remote. Computed here for free from data already in memory; this
        // is exactly the set the old `generation <` prune swept for, minus the
        // 63k UPDATEs it needed to set that generation up.
        var vanished = Set(cursor.keys)
        for media in classified.media {
            let id = MediaIndexStore.stableID(remote: source.remote, path: media.entry.path)
            vanished.remove(id)
            if !deepRescan, let existing = cursor[id], !Self.contentChanged(existing, media.entry) {
                summary.unchanged += 1
                // Cheap pass ran before but the deep pass never finished
                // (interrupted scan, transient read failure) — retry it, but
                // only AFTER the genuinely new media has landed.
                if !existing.exifDone || (needsLiveRecheck && media.kind == .live) {
                    deepRepairTargets.append(media)
                }
            } else {
                summary.added += cursor[id] == nil ? 1 : 0
                summary.updated += cursor[id] == nil ? 0 : 1
                newOrChanged.append(media)
            }
        }
        // Newest-first, so both the cheap upserts and the deep pass surface
        // recent media before working backwards through the archive.
        newOrChanged = Self.sortedNewestFirst(newOrChanged)
        deepRepairTargets = Self.sortedNewestFirst(deepRepairTargets)

        // NO CAP ON THE REPAIR PASS — deliberately, and this was measured.
        //
        // `exif_done == 0` looks like failure and mostly isn't: it's the
        // INITIAL EXIF pass still working through the library. A first scan of
        // a large source rarely finishes its deep reads in one sitting (the
        // window closes, the app quits), so the remainder comes back as
        // "repair" on the next pass. That's the mechanism working, not a bug.
        //
        // It SELF-CONVERGES: every successful read sets exif_done, so the set
        // only shrinks. Measured on a 57k-photo library mid-first-pass: ~55
        // files/second, i.e. ~10 minutes for 33k remaining. Capping it (this
        // code briefly took 2,000/scan) turns a ten-minute convergence into
        // seventeen scans and makes the thing it was meant to fix last longer.
        //
        // Starvation is a real problem but it isn't this one's to solve — the
        // fix is the scan YIELDING to the user (see the coordinator's
        // concurrency choice), not doing less work overall.

        // --- Cheap metadata upserts --------------------------------------
        var records: [MediaIndexIngestRecord] = []
        records.reserveCapacity(newOrChanged.count)
        for media in newOrChanged {
            let entry = media.entry
            let id = MediaIndexStore.stableID(remote: source.remote, path: entry.path)
            // Capture ladder, cheap tier — THE SAME LADDER `ingestOrderKey`
            // sorts by, shared so the two can't drift (they did: the path tier
            // landed here but not there, so ingestion sorted by upload time
            // while storing the real date). The deep pass upgrades this with
            // sidecar/EXIF/QuickTime dates when present.
            let capture = Self.cheapCaptureDate(
                for: entry, fallBackToMTime: captureFallsBackToMTime
            )
            records.append(MediaIndexIngestRecord(
                item: MediaIndexItem(
                    id: id,
                    remote: source.remote,
                    path: entry.path,
                    kind: media.kind,
                    size: entry.size,
                    captureDate: capture
                ),
                sourceID: source.id,
                mtime: entry.modTime,
                exifDone: false
            ))
        }
        var ingested = 0
        report(.ingesting, 0, records.count)
        for chunk in records.chunked(500) {
            try await store.upsert(chunk, generation: generation)
            ingested += chunk.count
            report(.ingesting, ingested, records.count)
        }

        // --- Sidecar ingestion -------------------------------------------
        // Parse a sidecar when it is new/changed itself, or when its paired
        // media just changed (the export may have been refreshed together).
        let previousSidecars = try await Self.decodeSidecarCursor(store: store, sourceID: source.id)
        var sidecarStamps: [String: SidecarStamp] = [:]
        let changedMediaStems = Set(newOrChanged.map { Self.stemKey($0.entry.path) })
        var sidecarDatedItemIDs = Set<String>()

        // Album membership this pass's sidecars declare, keyed by item.
        //
        // ACCUMULATED, then applied once after the loop — not applied per
        // sidecar. Both a per-item `<stem>.json` AND an album-catalog
        // `AlbumData.xml` can name the same item, they're parsed in the same
        // nondeterministically-ordered loop, and membership is now REPLACE
        // rather than union: applying eagerly would let whichever ran last wipe
        // the other's albums.
        //
        // Presence in this map is also the "was re-parsed this pass" signal —
        // items whose sidecar was skipped (unchanged) never appear, so they're
        // never reset. See `setSidecarAlbums`'s caller contract.
        var desiredAlbums: [String: Set<String>] = [:]

        var sidecarsSeen = 0
        report(.sidecars, 0, classified.sidecars.count)
        for sidecar in classified.sidecars {
            sidecarsSeen += 1
            report(.sidecars, sidecarsSeen, classified.sidecars.count)
            let stamp = SidecarStamp(size: sidecar.size, mtime: sidecar.modTime?.timeIntervalSince1970)
            sidecarStamps[sidecar.path] = stamp
            let stem = Self.stemKey(sidecar.path)
            let sidecarChanged = previousSidecars[sidecar.path] != stamp
            guard sidecarChanged || changedMediaStems.contains(stem) else { continue }

            let data: Data
            do {
                // Sidecars are small; read them whole (capped defensively).
                data = try await listing.readPrefix(
                    remote: source.remote, path: sidecar.path,
                    maxBytes: min(Int(sidecar.size), 4 * 1024 * 1024)
                )
            } catch { continue }
            guard let result = AppleSidecarIngestion.parse(data: data, filename: sidecar.name) else { continue }
            summary.sidecarsParsed += 1

            switch result {
            case .itemMetadata(let meta):
                guard let target = classified.mediaByStem[stem] else { continue }
                let itemID = MediaIndexStore.stableID(remote: source.remote, path: target.entry.path)
                try await apply(meta, toItem: itemID)
                desiredAlbums[itemID, default: []].formUnion(meta.albums)
                if meta.captureDate != nil { sidecarDatedItemIDs.insert(itemID) }

            case .albumCatalog(let albums):
                for album in albums {
                    let ids = album.imagePaths.compactMap { catalogPath -> String? in
                        // Catalog paths are absolute source-machine paths;
                        // match by filename against this source's media.
                        let filename = (catalogPath as NSString).lastPathComponent.lowercased()
                        guard let match = classified.mediaByFilename[filename] else { return nil }
                        return MediaIndexStore.stableID(remote: source.remote, path: match.entry.path)
                    }
                    for id in ids {
                        desiredAlbums[id, default: []].insert(album.name)
                    }
                }
            }
        }

        // Apply the accumulated membership — one replace per item, over the
        // union of everything this pass's sidecars said about it.
        for (itemID, titles) in desiredAlbums {
            try await store.setSidecarAlbums(itemID: itemID, titles: Array(titles))
        }

        // --- Ranged-read deep pass (EXIF stills / moov videos) -----------
        // TWO PHASES, in this order deliberately: genuinely new/changed media
        // first, then re-verification of rows a previous scan already covered
        // but whose deep pass never finished. New photos must not queue behind
        // repair work on the existing archive.
        // One denominator across both phases — the user cares how much of the
        // scan is left, not which internal phase it's in.
        let deepTotal = newOrChanged.count + deepRepairTargets.count
        report(.reading, 0, deepTotal)
        try await runDeepPass(
            newOrChanged, source: source,
            sidecarDatedItemIDs: sidecarDatedItemIDs, summary: &summary,
            progressBase: 0, progressTotal: deepTotal
        )
        try await runDeepPass(
            deepRepairTargets, source: source,
            sidecarDatedItemIDs: sidecarDatedItemIDs, summary: &summary,
            progressBase: newOrChanged.count, progressTotal: deepTotal
        )

        // --- Remove vanished files + persist cursor ----------------------
        // Safety: `listRecursive` above throws on failure, so a partial listing
        // aborts the scan before reaching here — `vanished` can only ever be
        // computed from a COMPLETE listing.
        //
        // The remaining hazard is a backend that answers "empty" for a folder
        // that isn't: removal is driven by "in the cursor, not in the listing",
        // so trusting that wipes the entire source in one pass. An empty
        // listing for a source we hold rows for is refused.
        //
        // A DEEP rescan bypasses this — it's the explicit user "Rescan"
        // action, so it doubles as the escape hatch for the genuine case
        // (someone really did empty the folder), which is otherwise
        // indistinguishable from the failure.
        if !deepRescan && classified.media.isEmpty && !cursor.isEmpty {
            throw MediaIndexScanError.suspiciousEmptyListing(sourceID: source.id, known: cursor.count)
        }
        summary.removed = try await store.deleteItems(ids: Array(vanished))

        // --- Timelapse auto-albums ----------------------------------------
        // Store-level post-pass over the source's (now final) rows — pure
        // in-store data, no network. Clear+rebuild keyed by deterministic
        // run ids makes this idempotent across incremental AND deep rescans.
        try await store.rebuildTimelapseAlbums(sourceID: source.id)

        let cursorJSON = try JSONEncoder().encode(SidecarCursor(sidecars: sidecarStamps))
        try await store.setScanState(
            sourceID: source.id, generation: generation,
            lastScan: Date(), cursorJSON: cursorJSON
        )
        if needsLiveRecheck {
            UserDefaults.standard.set(true, forKey: liveRecheckKey)
        }
        return summary
    }

    /// One ranged-read deep pass over `targets`, in the order given.
    ///
    /// SLIDING WINDOW, not chunk-and-barrier: the old form waited for each
    /// chunk's slowest 256KB read before starting the next, so one stalled file
    /// idled the other three workers. This keeps `maxConcurrentReads` in flight
    /// continuously, priming that many tasks and adding one more as each
    /// result lands — same concurrency ceiling, no barriers, and results stream
    /// out in roughly completion order (which, given sorted input, stays
    /// roughly newest-first).
    ///
    /// Patches are flushed in batches so the store actor isn't taken away from
    /// the UI-facing queries once per file.
    private func runDeepPass(
        _ targets: [ClassifiedEntry],
        source: MediaIndexSource,
        sidecarDatedItemIDs: Set<String>,
        summary: inout MediaIndexScanSummary,
        progressBase: Int = 0,
        progressTotal: Int = 0
    ) async throws {
        guard !targets.isEmpty else { return }
        let listing = self.listing
        let deepReadBytes = self.deepReadBytes
        let remote = source.remote
        let window = Swift.max(maxConcurrentReads, 1)
        let flushEvery = 100

        var pending: [(String, MediaIndexMetadataPatch)] = []
        var deepScanned = 0
        var completed = 0

        try await withThrowingTaskGroup(of: (String, MediaIndexMetadataPatch)?.self) { group in
            func addTask(_ media: ClassifiedEntry) {
                let entry = media.entry
                let kind = media.kind
                group.addTask {
                    let id = MediaIndexStore.stableID(remote: remote, path: entry.path)
                    guard let data = try? await listing.readPrefix(
                        remote: remote, path: entry.path, maxBytes: deepReadBytes
                    ), !data.isEmpty else { return nil }
                    var patch = Self.deepPatch(for: kind, data: data, path: entry.path)
                    // Embedded metadata (EXIF / moov) wins; when the header
                    // carries no date, fall back to the filename and then the
                    // path's date folders, so a deep rescan REPAIRS rows whose
                    // capture_ts was poisoned with the upload-time mtime.
                    // Scanned/iPhoto-era photos are exactly the case with no
                    // EXIF date AND no parseable filename — the path is the
                    // only truth they have left.
                    if patch.captureDate == nil {
                        patch.captureDate = MediaIndexFilenameDate.date(from: entry.name)
                            ?? MediaIndexPathDate.date(from: entry.path)
                    }
                    patch.exifDone = true
                    return (id, patch)
                }
            }

            var next = 0
            while next < targets.count && next < window {
                addTask(targets[next])
                next += 1
            }
            while let result = try await group.next() {
                if next < targets.count {
                    addTask(targets[next])
                    next += 1
                }
                // Count every completed read, not just the ones that yielded a
                // patch — an unreadable file is still progress through the
                // queue, and skipping it would stall the readout.
                completed += 1
                if progressTotal > 0 {
                    report(.reading, progressBase + completed, progressTotal)
                }
                guard let (itemID, patchRaw) = result else { continue }
                var patch = patchRaw
                // Sidecar timestamps are authoritative over embedded EXIF.
                if sidecarDatedItemIDs.contains(itemID) { patch.captureDate = nil }
                pending.append((itemID, patch))
                deepScanned += 1
                if pending.count >= flushEvery {
                    try await store.applyPatches(pending)
                    pending.removeAll(keepingCapacity: true)
                }
            }
        }
        if !pending.isEmpty {
            try await store.applyPatches(pending)
        }
        summary.deepScanned += deepScanned
    }

    private func apply(_ meta: AppleSidecarMetadata, toItem itemID: String) async throws {
        var patch = MediaIndexMetadataPatch(
            captureDate: meta.captureDate,
            latitude: meta.latitude,
            longitude: meta.longitude,
            width: meta.pixelWidth,
            height: meta.pixelHeight,
            duration: meta.duration,
            favorite: meta.favorite
        )
        // Only the definitive GPano projection signal (from the sidecar XMP)
        // promotes to 360 — aspect ratio alone mislabels ordinary panoramas.
        if meta.isEquirectangular {
            patch.kind = .pano360
        }
        try await store.applyPatch(itemID: itemID, patch: patch)
        if let rating = meta.rating {
            try await store.setRating(itemID: itemID, rating: rating)
        }
        // Album membership is deliberately NOT written here — the caller
        // accumulates it across every sidecar naming this item and applies it
        // once, so the per-item JSON and the album-catalog XML can't clobber
        // each other. See `desiredAlbums` in `scan`.
    }

    // MARK: - Cursor plumbing

    private struct SidecarStamp: Codable, Equatable {
        var size: Int64
        var mtime: Double?
    }

    private struct SidecarCursor: Codable {
        var sidecars: [String: SidecarStamp]
    }

    private static func decodeSidecarCursor(
        store: MediaIndexStore, sourceID: String
    ) async throws -> [String: SidecarStamp] {
        guard let json = try await store.cursorJSON(sourceID: sourceID),
              let cursor = try? JSONDecoder().decode(SidecarCursor.self, from: json) else { return [:] }
        return cursor.sidecars
    }

    /// Best-available "newness" at LISTING time, for ordering ingestion.
    ///
    /// This is deliberately the IDENTICAL ladder the cheap tier uses at the
    /// ingest site: a timestamp embedded in the file NAME beats the remote
    /// mtime (re-uploads/syncs stamp mtime with the upload time). Because it's
    /// the same value that lands in `capture_ts`, sorting by it descending
    /// ingests media in exactly the order the timeline will render it — so the
    /// newest photos show up first instead of wherever rclone's directory walk
    /// happened to put them.
    /// THE cheap-tier capture ladder, in one place.
    ///
    /// Order is specificity: a timestamp in the file NAME, then the PATH's date
    /// folders, then the remote mtime. mtime is last because for a synced
    /// library it isn't a capture signal at all — it's when the bytes arrived,
    /// which is how a whole archive lands on "today" (the "511 photos taken
    /// today" bug, and `…/2015/03/22/03221508.JPG` claiming 2026).
    ///
    /// Shared by the ingest site and `ingestOrderKey` so the value we SORT by
    /// and the value we STORE can never disagree — they did exactly that when
    /// the path tier was added to one and not the other.
    static func cheapCaptureDate(
        for entry: MediaSourceListingEntry, fallBackToMTime: Bool = true
    ) -> Date? {
        MediaIndexFilenameDate.date(from: entry.name)
            ?? MediaIndexPathDate.date(from: entry.path)
            ?? (fallBackToMTime ? entry.modTime : nil)
    }

    /// Newness at LISTING time, for ordering ingestion. Same ladder as the
    /// ingest site (see `cheapCaptureDate`), so deep-pass order matches the
    /// order the timeline will render. `.distantPast` sorts undateable media
    /// last rather than crashing.
    static func ingestOrderKey(_ entry: MediaSourceListingEntry) -> Date {
        cheapCaptureDate(for: entry) ?? .distantPast
    }

    /// Sort newest-first by `ingestOrderKey`, tie-breaking on path so a tree
    /// whose files share a second (burst exports, mtime-rounded backends)
    /// ingests in a stable order rather than dictionary order.
    ///
    /// Decorate-sort-undecorate: the key is computed ONCE per entry, not
    /// inside the comparator. `ingestOrderKey` runs a regex, and a comparator
    /// that evaluates it would cost O(n log n) regex runs instead of O(n).
    static func sortedNewestFirst(_ entries: [ClassifiedEntry]) -> [ClassifiedEntry] {
        struct Decorated {
            let key: Date
            let path: String
            let value: ClassifiedEntry
        }
        var decorated: [Decorated] = []
        decorated.reserveCapacity(entries.count)
        for entry in entries {
            decorated.append(Decorated(
                key: ingestOrderKey(entry.entry),
                path: entry.entry.path,
                value: entry
            ))
        }
        decorated.sort { a, b in
            if a.key != b.key { return a.key > b.key }
            return a.path > b.path
        }
        return decorated.map(\.value)
    }

    /// 1-second tolerance: several backends round mtimes to whole seconds,
    /// same lesson as the offline-mirror reconciler.
    private static func contentChanged(_ existing: MediaIndexCursorEntry, _ entry: MediaSourceListingEntry) -> Bool {
        if existing.size != entry.size { return true }
        switch (existing.mtime, entry.modTime) {
        case (nil, nil): return false
        case (nil, .some), (.some, nil): return true
        case let (.some(a), .some(b)): return abs(a.timeIntervalSince(b)) > 1.0
        }
    }

    // MARK: - Classification

    static let photoExtensions: Set<String> = [
        "jpg", "jpeg", "png", "heic", "heif", "gif", "webp", "bmp", "tiff", "tif", "avif", "jxl",
    ]
    static let videoExtensions: Set<String> = [
        "mp4", "mov", "m4v", "mkv", "avi", "wmv", "flv", "webm", "ts", "mpg", "mpeg", "3gp", "mts", "m2ts",
    ]
    static let rawExtensions: Set<String> = [
        "dng", "cr2", "cr3", "nef", "arw", "orf", "raf", "rw2", "pef", "srw", "x3f",
    ]
    /// Dedicated 360-camera container extensions — always 360 capture, so
    /// they classify directly as `.pano360` in the cheap pass:
    /// `.insp` = Insta360 still, `.insv` = Insta360 video, `.360` = GoPro MAX
    /// video.
    static let pano360PhotoExtensions: Set<String> = ["insp"]
    static let pano360VideoExtensions: Set<String> = ["insv", "360"]

    /// Insta360 EXPORT naming: stills exported as `.jpg`/`.dng` and videos as
    /// `.mp4` keep the camera's `IMG_YYYYMMDD_HHMMSS_00_NNN` /
    /// `VID_YYYYMMDD_HHMMSS_00_NNN` stems. TOKEN-SAFE: the WHOLE stem must
    /// match — prefix + full timestamp shape + the `_00_` sequence marker +
    /// trailing counter — so a generic `IMG_20230101_120000.jpg` never fires.
    /// HIGH PRECISION CONTRACT for callers: stills only promote when the
    /// pixel dimensions are equirectangular 2:1 (or still unknown); videos
    /// have no parsed dimensions, so the name alone promotes there.
    static func insta360ExportNameHint(path: String) -> Bool {
        let stem = (((path as NSString).lastPathComponent) as NSString).deletingPathExtension
        let range = NSRange(stem.startIndex..., in: stem)
        return Self.insta360ExportStem.firstMatch(in: stem, range: range) != nil
    }

    private static let insta360ExportStem: NSRegularExpression = {
        // Patterns are compile-time constants; a failure is programmer error.
        // swiftlint:disable:next force_try
        try! NSRegularExpression(
            pattern: #"^(?:img|vid)_\d{8}_\d{6}_00_\d{1,4}$"#,
            options: [.caseInsensitive]
        )
    }()

    /// Cheap, name-only 360 heuristic (no reads). HIGH PRECISION: only fires on
    /// unambiguous 360 exporter tokens. The Insta360 container extensions
    /// (`.insp`/`.insv`) are always 360, so they match. Beyond that, only
    /// tokens that can't reasonably appear on an ordinary panorama or photo:
    /// `equirectangular`, `insta360`, `_360photo`, `vr180`, `360sphere`.
    ///
    /// DELIBERATELY DROPPED (caused false positives on ordinary panoramas /
    /// photos): bare `360`, bare `vr`, and the `-360`/`_360` substrings.
    static func pano360NameHint(path: String) -> Bool {
        let lower = path.lowercased()
        let ext = (lower as NSString).pathExtension
        if pano360PhotoExtensions.contains(ext) || pano360VideoExtensions.contains(ext) {
            return true
        }
        // Unambiguous 360 tokens only. Each is specific enough to a 360 exporter
        // that it won't collide with panorama / normal-photo naming.
        for hint in ["equirectangular", "insta360", "_360photo", "vr180", "360sphere"]
        where lower.contains(hint) {
            return true
        }
        return false
    }

    /// Equirectangular aspect ratio: width ≈ 2×height (±5%). NOTE: this alone is
    /// NOT sufficient to classify as 360 — ordinary panoramas also hit ~2:1.
    /// Callers must combine it with a GPano / name hint (see `deepPatch`).
    static func isEquirectangularAspect(width: Int?, height: Int?) -> Bool {
        guard let width, let height, height > 0 else { return false }
        let ratio = Double(width) / Double(height)
        return ratio >= 1.9 && ratio <= 2.1
    }

    /// Panoramic aspect ratio: long side ≥ ~1.9× the short side, in EITHER
    /// orientation (vertical panoramas count via height/width). This is the
    /// `.panorama` signal — the wide stills that were deliberately EXCLUDED
    /// from 360 detection get their own category instead. 360 always wins:
    /// callers must check the GPano / 360 hints FIRST (see `deepPatch`), and
    /// `.panorama` never demotes an existing `.pano360`.
    static func isPanoramicAspect(width: Int?, height: Int?) -> Bool {
        guard let width, let height, width > 0, height > 0 else { return false }
        let ratio = Double(max(width, height)) / Double(min(width, height))
        return ratio >= 1.9
    }

    /// Eligibility gate for ASPECT-based panorama promotion (name-hinted
    /// panoramas skip this — explicit tokens are trusted). Two screenshot
    /// firewalls, because wide monitor captures (3440×1440 ≈ 2.39:1) sail
    /// straight through the aspect test and the name-based screenshot rule
    /// only catches files literally called "screenshot":
    ///   • PNG-family files never qualify — cameras don't emit PNG panoramas,
    ///     screenshots overwhelmingly are PNG.
    ///   • The file must carry camera EXIF (make/model) — a stitched panorama
    ///     from a phone/camera always does; a screen capture never does.
    static func aspectPanoramaEligible(path: String, camera: String?) -> Bool {
        let ext = (path as NSString).pathExtension.lowercased()
        if ["png", "gif", "webp", "bmp"].contains(ext) { return false }
        guard let camera, !camera.trimmingCharacters(in: .whitespaces).isEmpty else { return false }
        return true
    }

    /// Cheap, name-only panorama heuristic (no reads). TOKEN-BOUNDED — the
    /// path is split on non-alphanumeric boundaries so `pano` / `panorama`
    /// only fire as whole tokens ("IMG_pano.jpg", "Panoramas/…",
    /// "trip-panorama-01.heic"), never as substrings of unrelated words.
    /// 360 wins: any `pano360NameHint` match returns false here, so a
    /// name-hinted 360 can never be downgraded to a plain panorama.
    static func panoramaNameHint(path: String) -> Bool {
        guard !pano360NameHint(path: path) else { return false }
        let tokens = path.lowercased().split(whereSeparator: { !$0.isLetter && !$0.isNumber })
        return tokens.contains { $0 == "pano" || $0 == "panorama" || $0 == "panoramas" }
    }

    struct ClassifiedEntry {
        var entry: MediaSourceListingEntry
        var kind: MediaIndexItem.Kind
    }

    struct ClassificationResult {
        var media: [ClassifiedEntry]
        var sidecars: [MediaSourceListingEntry]
        /// Lowercased dir/stem key → media entry (sidecar pairing).
        var mediaByStem: [String: ClassifiedEntry]
        /// Lowercased filename → media entry (album-catalog path matching).
        var mediaByFilename: [String: ClassifiedEntry]
    }

    /// Lowercased path minus extension — the stem key that pairs a sidecar
    /// or Live-Photo movie with its media file (same directory + stem).
    static func stemKey(_ path: String) -> String {
        (path.lowercased() as NSString).deletingPathExtension
    }

    static func classify(entries: [MediaSourceListingEntry]) -> ClassificationResult {
        var stems: [String: [MediaSourceListingEntry]] = [:]
        for entry in entries {
            stems[stemKey(entry.path), default: []].append(entry)
        }

        // Per-folder stems, for folding an asset's companion files (the RAW
        // of a RAW+JPEG pair, Apple's "IMG_E1234" edited copy, and the
        // "<stem> Edits/" render folder Photos Backup writes) into the one
        // timeline item Photos itself would show. See
        // PhotosAssetBundleResolver.isFoldedCompanion.
        var mediaStemsByFolder: [String: Set<String>] = [:]
        var rawStemsByFolder: [String: Set<String>] = [:]
        for entry in entries {
            let lower = entry.path.lowercased()
            let ext = (lower as NSString).pathExtension
            let folder = (lower as NSString).deletingLastPathComponent
            let stem = ((lower as NSString).lastPathComponent as NSString).deletingPathExtension
            if rawExtensions.contains(ext) {
                rawStemsByFolder[folder, default: []].insert(stem)
                mediaStemsByFolder[folder, default: []].insert(stem)
            } else if photoExtensions.contains(ext) || videoExtensions.contains(ext) {
                mediaStemsByFolder[folder, default: []].insert(stem)
            }
        }

        var media: [ClassifiedEntry] = []
        var sidecars: [MediaSourceListingEntry] = []
        var byStem: [String: ClassifiedEntry] = [:]
        var byFilename: [String: ClassifiedEntry] = [:]

        for entry in entries {
            let ext = (entry.name as NSString).pathExtension.lowercased()
            let stem = stemKey(entry.path)
            let group = stems[stem] ?? []

            if PhotosAssetBundleResolver.isFoldedCompanion(
                path: entry.path,
                mediaStemsByFolder: mediaStemsByFolder,
                rawStemsByFolder: rawStemsByFolder
            ) {
                continue
            }

            if AppleSidecarIngestion.sidecarExtensions.contains(ext) {
                sidecars.append(entry)
                continue
            }
            if ext == "aae" { continue } // Photos adjustment data, not media

            var kind: MediaIndexItem.Kind
            if pano360PhotoExtensions.contains(ext) || pano360VideoExtensions.contains(ext) {
                // Insta360 containers are always 360 capture.
                kind = .pano360
            } else if rawExtensions.contains(ext) {
                kind = .raw
            } else if videoExtensions.contains(ext) {
                // A .mov sharing its stem with a still is the motion half of
                // a Live Photo — folded into the still, not indexed itself.
                if ext == "mov", group.contains(where: { sibling in
                    photoExtensions.contains((sibling.name as NSString).pathExtension.lowercased())
                }) {
                    continue
                }
                kind = .video
            } else if photoExtensions.contains(ext) {
                // Still + sibling non-mov video = poster thumbnail for that
                // video (MediaSidecarResolver's pairing rule) — skip the
                // still. Still + sibling .mov = Live Photo (index the still
                // as .live).
                let siblingVideoExts = group.compactMap { sibling -> String? in
                    let siblingExt = (sibling.name as NSString).pathExtension.lowercased()
                    return videoExtensions.contains(siblingExt) ? siblingExt : nil
                }
                if siblingVideoExts.contains("mov") {
                    kind = .live
                } else if !siblingVideoExts.isEmpty {
                    continue
                } else if entry.name.lowercased().contains("screenshot")
                            || entry.name.lowercased().contains("screen shot") {
                    kind = .screenshot
                } else {
                    kind = .photo
                }
            } else {
                continue // not media
            }

            // Name/dir hint promotes stills & videos to 360 (Live Photos and
            // RAW keep their kind — a 360-named Live still is unusual and the
            // motion pairing matters more).
            if (kind == .photo || kind == .video || kind == .screenshot),
               pano360NameHint(path: entry.path) {
                kind = .pano360
            }

            // Panorama name/dir hint (photos only, checked AFTER 360 — a 360
            // hint has already promoted above, and `panoramaNameHint` refuses
            // any path the 360 matcher claims). Dimensions aren't known in
            // the cheap pass; the aspect-ratio promotion happens in
            // `deepPatch` once EXIF pixel sizes are read.
            if kind == .photo, panoramaNameHint(path: entry.path) {
                kind = .panorama
            }

            let classified = ClassifiedEntry(entry: entry, kind: kind)
            media.append(classified)
            byStem[stem] = classified
            byFilename[entry.name.lowercased()] = classified
        }

        return ClassificationResult(
            media: media, sidecars: sidecars,
            mediaByStem: byStem, mediaByFilename: byFilename
        )
    }

    // MARK: - Deep pass parsing

    /// Definitive spherical-video markers, matched ONLY inside the moov box
    /// of the prefix (located via the ISO-BMFF box walk — a whole-prefix scan
    /// could collide with arbitrary mdat sample bytes):
    ///   • `sv3d` / `st3d` — Spherical Video V2 boxes (fourccs in the
    ///     stsd sample-entry tree; a byte scan of the structured moov
    ///     payload is precise enough at these lengths, and the deliberately
    ///     collision-prone bare `proj` fourcc is NOT used — it always rides
    ///     inside `sv3d` anyway),
    ///   • `<GSpherical:Spherical>true` — Spherical Video V1 XML (moov/trak
    ///     `uuid` box),
    ///   • `equirectangular` — the V1 `ProjectionType` value / the same
    ///     definitive projection string the stills path promotes on.
    /// Files whose moov sits at the tail (not in the prefix) return false —
    /// same prefix-only discipline as the date parsing, no extra reads.
    static func sphericalVideoMarker(in data: Data) -> Bool {
        guard let moov = MediaIndexMovParser.moovContentRange(prefix: data),
              !moov.isEmpty else { return false }
        let payload = data.subdata(
            in: (data.startIndex + moov.lowerBound)..<(data.startIndex + moov.upperBound))
        for marker in ["sv3d", "st3d", "<GSpherical:Spherical>true",
                       "equirectangular", "Equirectangular"]
        where payload.range(of: Data(marker.utf8)) != nil {
            return true
        }
        return false
    }

    static func deepPatch(for kind: MediaIndexItem.Kind, data: Data, path: String = "") -> MediaIndexMetadataPatch {
        // Route by CONTAINER, not just kind: a `.pano360` whose file is a
        // video container (.insv, .360, or a name-promoted .mp4) carries its
        // date/duration in the moov box — parsing it as an EXIF still
        // returned nothing.
        let ext = (((path as NSString).lastPathComponent) as NSString).pathExtension.lowercased()
        let isVideoContainer = kind == .video
            || (kind == .pano360
                && (videoExtensions.contains(ext) || pano360VideoExtensions.contains(ext)))
        if isVideoContainer {
            var patch = MediaIndexMetadataPatch()
            if let mov = MediaIndexMovParser.parse(prefix: data) {
                patch.captureDate = mov.creationDate
                patch.duration = mov.duration
            }
            // mvhd creation of 0 is unset-camera noise; Apple devices still
            // stamp `com.apple.quicktime.creationdate` in moov/meta — use it.
            if patch.captureDate == nil {
                patch.captureDate = MediaIndexMovParser.metadataCreationDate(prefix: data)
            }
            // 360 VIDEO detection — HIGH PRECISION, mirroring the stills
            // policy (only definitive markers promote; see below):
            //   • Spherical Video V2 (`sv3d`/`st3d` boxes) or Spherical V1
            //     XML / equirectangular projection strings, all matched ONLY
            //     inside the moov box (`sphericalVideoMarker`) so random
            //     mdat bytes can't collide, or
            //   • the full Insta360 export stem (`VID_…_00_NNN` — exports
            //     lose the .insv container but keep the naming; video
            //     dimensions are never parsed, so the name is the signal).
            // Tail-moov files return no marker and simply stay `.video`.
            // The cheap pass RESET the kind from the listing, so a deep
            // rescan re-promotes only on these markers — prior false
            // positives DEMOTE back to plain video.
            if kind == .video,
               sphericalVideoMarker(in: data) || insta360ExportNameHint(path: path) {
                patch.kind = .pano360
            }
            return patch
        }
        switch kind {
        case .video, .photo, .live, .raw, .screenshot, .pano360, .panorama:
            var patch = MediaIndexEXIF.patch(from: data)
            // 360 detection — HIGH PRECISION. Promote to .pano360 ONLY on
            // definitive equirectangular-projection metadata stamped in the
            // header. A plain-ASCII scan of the prefix is cheap and
            // format-agnostic:
            //
            //   • GPano XMP namespace (`GPano`)
            //   • `ProjectionType` ... `equirectangular`
            //   • `FullPanoWidthPixels` (Google Photo Sphere marker)
            //
            // Equirectangular ASPECT RATIO alone is NOT used — ordinary
            // panoramas also hit ~2:1 and were being mislabeled. Aspect is only
            // allowed to *confirm* when a GPano/name hint is also present.
            //
            // A "Live" still that provably isn't one (see liveEvidence) was
            // paired with an unrelated same-named movie: demote it. Unknown
            // evidence (e.g. a truncated header) keeps the pairing.
            if kind == .live, MediaIndexEXIF.liveEvidence(in: data) == .notLive {
                patch.kind = .photo
            }
            // Live Photos are left alone (the motion pairing matters more than
            // a 360 reclassification of the still).
            if kind != .live {
                // EQUIRECTANGULAR PROJECTION VALUE ONLY. The GPano spec makes
                // `ProjectionType = equirectangular` mandatory for photo
                // spheres, so every genuine 360 carries the string. Bare
                // "GPano" / "FullPanoWidthPixels" substrings are NOT promoted:
                // DJI drones stamp the GPano XMP NAMESPACE DECLARATION into
                // every photo's metadata template — timelapse frames included
                // — which mislabeled ordinary drone shots as 360s.
                let hasEquirect =
                    data.range(of: Data("equirectangular".utf8)) != nil
                    || data.range(of: Data("Equirectangular".utf8)) != nil
                if hasEquirect {
                    patch.kind = .pano360
                } else if insta360ExportNameHint(path: path),
                          patch.width == nil || patch.height == nil
                            || isEquirectangularAspect(width: patch.width, height: patch.height) {
                    // Insta360 EXPORTS (.jpg/.dng stills) keep the camera's
                    // `IMG_…_00_NNN` stem but some pipelines strip the XMP.
                    // The full export-name shape PLUS 2:1 (or unknown)
                    // dimensions is precise enough to promote — a non-2:1
                    // reframed export deliberately stays a plain photo.
                    patch.kind = .pano360
                } else if kind == .photo,
                          isPanoramicAspect(width: patch.width, height: patch.height),
                          aspectPanoramaEligible(path: path, camera: patch.camera) {
                    // Panorama — ORDERED AFTER the 360 checks so a genuine 360
                    // is never demoted. Plain photos whose EXIF pixel sizes
                    // read ≥ ~1.9:1 (either orientation) are the wide stills
                    // that were removed from the too-loose 360 detection.
                    // GATED on `aspectPanoramaEligible` (non-PNG + camera
                    // EXIF present) — ultrawide screenshots hit ~2.4:1 and
                    // were being mislabeled as panoramas. `applyPatch`
                    // additionally refuses to overwrite a stored `.pano360`
                    // with `.panorama` (sidecar GPano promotions land before
                    // this deep pass).
                    patch.kind = .panorama
                }
            }
            return patch
        }
    }
}

// MARK: - EXIF via ImageIO

/// TIMEZONE CONVENTION (the whole capture ladder agrees — divergence here is
/// exactly how "capture time isn't reliable" bugs happen):
///   • ZONE-LESS stamps (EXIF DateTimeOriginal without an OffsetTime tag,
///     filename timestamps, zone-less sidecar dates) are wall-clock-at-
///     capture with no zone information. They parse in `TimeZone.current`
///     (DateFormatter's default — never pinned to UTC) so the displayed
///     time matches what the camera showed, which is what Apple Photos
///     does. KNOWN LIMITATION (industry-standard compromise): a photo shot
///     in another timezone displays its capture-local wall time as if it
///     were home-zone wall time.
///   • ZONED stamps (OffsetTime-paired EXIF, ISO-8601 dates with Z/offset
///     in sidecars and `com.apple.quicktime.creationdate`, filename epoch
///     tokens, mvhd's since-1904-UTC counter) are exact instants and are
///     never re-interpreted in any zone.
/// Timeline bucketing then renders every stored instant through
/// `Calendar.current` (MediaIndexStore's injected calendar), so both
/// classes bucket into the day the user expects. A deep Rescan re-derives
/// `capture_ts` through this ladder, repairing rows indexed by any earlier
/// convention.
nonisolated enum MediaIndexEXIF {

    enum LiveEvidence: Equatable { case live, notLive, unknown }

    /// Whether an image header says its file is the still of a Live Photo.
    ///
    /// A Live Photo still carries Apple's content identifier (maker-note key
    /// 17) that its movie shares. Only CERTAIN negatives return `.notLive`:
    /// Apple's maker note is present but has no identifier, or the camera
    /// isn't Apple's at all (only Apple devices make Live Photos). A header
    /// that doesn't parse, or an Apple photo whose maker note fell outside the
    /// bytes read, is `.unknown` — never demote a real Live Photo on a guess.
    static func liveEvidence(in data: Data) -> LiveEvidence {
        #if canImport(ImageIO)
        let options = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let source = CGImageSourceCreateWithData(data as CFData, options),
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, options) as? [CFString: Any] else {
            return .unknown
        }
        if let maker = props[kCGImagePropertyMakerAppleDictionary] as? [String: Any] {
            return maker["17"] is String ? .live : .notLive
        }
        if let make = (props[kCGImagePropertyTIFFDictionary] as? [CFString: Any])?[kCGImagePropertyTIFFMake] as? String,
           !make.isEmpty, !make.lowercased().contains("apple") {
            return .notLive
        }
        return .unknown
        #else
        return .unknown
        #endif
    }

    /// Extract EXIF-derived metadata from a (possibly truncated) image
    /// prefix. ImageIO parses headers without needing the full payload.
    static func patch(from data: Data) -> MediaIndexMetadataPatch {
        var patch = MediaIndexMetadataPatch()
        #if canImport(ImageIO)
        let options = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let source = CGImageSourceCreateWithData(data as CFData, options),
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, options) as? [CFString: Any] else {
            return patch
        }
        if let width = props[kCGImagePropertyPixelWidth] as? Int { patch.width = width }
        if let height = props[kCGImagePropertyPixelHeight] as? Int { patch.height = height }
        if let exif = props[kCGImagePropertyExifDictionary] as? [CFString: Any] {
            // DateTimeOriginal (capture) beats DateTimeDigitized (scan /
            // import); each pairs with its OffsetTime* zone tag when present
            // so zoned cameras produce an exact instant instead of the
            // capture-local reading.
            let candidates: [(date: CFString, offset: CFString)] = [
                (kCGImagePropertyExifDateTimeOriginal, kCGImagePropertyExifOffsetTimeOriginal),
                (kCGImagePropertyExifDateTimeDigitized, kCGImagePropertyExifOffsetTimeDigitized),
            ]
            for candidate in candidates {
                if let raw = exif[candidate.date] as? String,
                   let date = Self.exifDate(raw, offset: exif[candidate.offset] as? String) {
                    patch.captureDate = date
                    break
                }
            }
        }
        if patch.captureDate == nil,
           let tiff = props[kCGImagePropertyTIFFDictionary] as? [CFString: Any],
           let raw = tiff[kCGImagePropertyTIFFDateTime] as? String,
           let date = Self.exifDate(raw) {
            patch.captureDate = date
        }
        if let tiff = props[kCGImagePropertyTIFFDictionary] as? [CFString: Any],
           let model = tiff[kCGImagePropertyTIFFModel] as? String {
            patch.camera = model
        }
        if let gps = props[kCGImagePropertyGPSDictionary] as? [CFString: Any],
           let latRaw = gps[kCGImagePropertyGPSLatitude] as? Double,
           let lonRaw = gps[kCGImagePropertyGPSLongitude] as? Double {
            let latRef = gps[kCGImagePropertyGPSLatitudeRef] as? String
            let lonRef = gps[kCGImagePropertyGPSLongitudeRef] as? String
            patch.latitude = latRef == "S" ? -latRaw : latRaw
            patch.longitude = lonRef == "W" ? -lonRaw : lonRaw
        }
        #endif
        return patch
    }

    /// "2024:06:15 14:30:00" + optional OffsetTime* tag ("+02:00"). With an
    /// offset the result is an exact instant; without one EXIF carries no
    /// zone, so it stays a capture-local reading. A malformed offset falls
    /// back to the zone-less parse rather than dropping the date.
    static func exifDate(_ raw: String, offset: String? = nil) -> Date? {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        if let offset = offset?.trimmingCharacters(in: .whitespaces), !offset.isEmpty {
            formatter.dateFormat = "yyyy:MM:dd HH:mm:ssZZZZZ"
            if let date = formatter.date(from: raw + offset) { return date }
        }
        formatter.dateFormat = "yyyy:MM:dd HH:mm:ss"
        return formatter.date(from: raw)
    }
}

// MARK: - moov/mvhd parser

/// Minimal ISO-BMFF walk: find `moov` → `mvhd` in a file PREFIX and pull
/// creation time + duration. Files with the moov at the tail simply
/// return nil (mtime/sidecar fallback applies — deliberately no second
/// ranged read; cold cloud backends charge for those).
nonisolated enum MediaIndexMovParser {

    struct Result: Equatable {
        var creationDate: Date?
        var duration: Double?
    }

    /// Seconds between the QuickTime epoch (1904-01-01 UTC) and Unix epoch.
    /// mvhd creation_time is UTC BY SPEC — the subtraction below is the
    /// entire conversion; no local-zone offset is (or may ever be) applied.
    /// (Some cameras write local wall time into the field anyway; treating
    /// it as the spec's UTC is the correct, deterministic reading.)
    private static let qtEpochOffset: Double = 2_082_844_800

    /// Content range of the moov box within the prefix, if present — the
    /// scanner's spherical-video marker scan is bounded to it so mdat bytes
    /// can never masquerade as metadata.
    static func moovContentRange(prefix data: Data) -> Range<Int>? {
        findBox(type: "moov", in: data, range: 0..<data.count)
    }

    static func parse(prefix data: Data) -> Result? {
        guard let moov = findBox(type: "moov", in: data, range: 0..<data.count) else { return nil }
        guard let mvhd = findBox(type: "mvhd", in: data, range: moov) else { return nil }
        var offset = mvhd.lowerBound
        guard let versionByte = byte(data, at: offset) else { return nil }
        let version = Int(versionByte)
        offset += 4 // version + flags

        let creation: UInt64
        let timescale: UInt32
        let duration: UInt64
        if version == 1 {
            guard let c = read64(data, at: offset),
                  let ts = read32(data, at: offset + 16),
                  let d = read64(data, at: offset + 20) else { return nil }
            creation = c; timescale = ts; duration = d
        } else {
            guard let c = read32(data, at: offset),
                  let ts = read32(data, at: offset + 8),
                  let d = read32(data, at: offset + 12) else { return nil }
            creation = UInt64(c); timescale = ts; duration = UInt64(d)
        }

        var result = Result()
        let unixSeconds = Double(creation) - qtEpochOffset
        // Zero / pre-1971 creation times are unset-camera noise, not data.
        if unixSeconds > 31_536_000 {
            result.creationDate = Date(timeIntervalSince1970: unixSeconds)
        }
        if timescale > 0, duration > 0 {
            result.duration = Double(duration) / Double(timescale)
        }
        return (result.creationDate == nil && result.duration == nil) ? nil : result
    }

    // MARK: mdta creation date fallback

    /// `com.apple.quicktime.creationdate` from moov/meta (keys + ilst) —
    /// the metadata Apple devices stamp even when mvhd's creation time is
    /// zero (unset-camera). Same prefix-only discipline as `parse`.
    static func metadataCreationDate(prefix data: Data) -> Date? {
        guard let moov = findBox(type: "moov", in: data, range: 0..<data.count),
              let metaBox = findBox(type: "meta", in: data, range: moov) else { return nil }
        // QuickTime writes `meta` as a plain box (children immediately);
        // ISO-BMFF writes a fullbox (4 version/flags bytes first). Try both.
        var layouts = [metaBox]
        if metaBox.lowerBound + 4 <= metaBox.upperBound {
            layouts.append((metaBox.lowerBound + 4)..<metaBox.upperBound)
        }
        for meta in layouts {
            guard let keys = findBox(type: "keys", in: data, range: meta),
                  let ilst = findBox(type: "ilst", in: data, range: meta),
                  let index = creationDateKeyIndex(in: data, keys: keys),
                  let raw = ilstString(in: data, ilst: ilst, index: index) else { continue }
            if let date = isoDate(raw) { return date }
        }
        return nil
    }

    private static let creationDateKey = Array("com.apple.quicktime.creationdate".utf8)

    /// keys box: fullbox header (4) + entry_count (4), then per entry:
    /// size (4) + namespace (4, "mdta") + key bytes. Index is the 1-based
    /// position — that index IS the matching ilst child's box type.
    private static func creationDateKeyIndex(in data: Data, keys: Range<Int>) -> UInt32? {
        guard let count = read32(data, at: keys.lowerBound + 4) else { return nil }
        var offset = keys.lowerBound + 8
        var index: UInt32 = 0
        while index < count, offset + 8 <= keys.upperBound {
            index += 1
            guard let entrySize = read32(data, at: offset), entrySize >= 8 else { return nil }
            let valueStart = offset + 8
            let valueLength = Int(entrySize) - 8
            if valueLength == creationDateKey.count,
               valueStart + valueLength <= keys.upperBound,
               (0..<valueLength).allSatisfy({ byte(data, at: valueStart + $0) == creationDateKey[$0] }) {
                return index
            }
            offset += Int(entrySize)
        }
        return nil
    }

    /// The ilst child whose 4-byte type is the big-endian key index; its
    /// `data` atom carries type-indicator (4) + locale (4) + UTF-8 value.
    private static func ilstString(in data: Data, ilst: Range<Int>, index: UInt32) -> String? {
        var offset = ilst.lowerBound
        while offset + 8 <= ilst.upperBound {
            guard let size32 = read32(data, at: offset), size32 >= 8 else { return nil }
            let end = min(offset + Int(size32), ilst.upperBound)
            if read32(data, at: offset + 4) == index,
               let dataBox = findBox(type: "data", in: data, range: (offset + 8)..<end) {
                let valueStart = dataBox.lowerBound + 8 // skip type + locale
                guard valueStart <= dataBox.upperBound else { return nil }
                let bytes = data.subdata(
                    in: (data.startIndex + valueStart)..<(data.startIndex + dataBox.upperBound))
                return String(data: bytes, encoding: .utf8)
            }
            offset = end
        }
        return nil
    }

    /// Apple stamps "2023-04-12T12:34:56+0200" (no-colon offset); colon
    /// offsets, Z, and fractional seconds also appear in the wild.
    private static func isoDate(_ raw: String) -> Date? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let formats = [
            "yyyy-MM-dd'T'HH:mm:ssZZZZZ",
            "yyyy-MM-dd'T'HH:mm:ssZ",
            "yyyy-MM-dd'T'HH:mm:ss.SSSZZZZZ",
            "yyyy-MM-dd'T'HH:mm:ss.SSSZ",
        ]
        for format in formats {
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.dateFormat = format
            // Same pre-1971 noise filter as the mvhd path.
            if let date = formatter.date(from: trimmed),
               date.timeIntervalSince1970 > 31_536_000 {
                return date
            }
        }
        return nil
    }

    /// Scan sibling boxes inside `range`; return the CONTENT range of the
    /// first box named `type`.
    private static func findBox(type: String, in data: Data, range: Range<Int>) -> Range<Int>? {
        let typeBytes = Array(type.utf8)
        var offset = range.lowerBound
        while offset + 8 <= range.upperBound {
            guard let size32 = read32(data, at: offset) else { return nil }
            let nameStart = offset + 4
            var headerSize = 8
            var boxSize = Int(size32)
            if boxSize == 1 { // 64-bit largesize
                guard let size64 = read64(data, at: offset + 8), size64 <= Int64.max else { return nil }
                boxSize = Int(size64)
                headerSize = 16
            } else if boxSize == 0 { // "to end of file"
                boxSize = range.upperBound - offset
            }
            guard boxSize >= headerSize else { return nil }
            let matches = (0..<4).allSatisfy { byte(data, at: nameStart + $0) == typeBytes[$0] }
            if matches {
                let contentStart = offset + headerSize
                let contentEnd = min(offset + boxSize, range.upperBound)
                guard contentStart <= contentEnd else { return nil }
                return contentStart..<contentEnd
            }
            offset += boxSize
        }
        return nil
    }

    private static func byte(_ data: Data, at offset: Int) -> UInt8? {
        guard offset >= 0, offset < data.count else { return nil }
        return data[data.startIndex + offset]
    }

    private static func read32(_ data: Data, at offset: Int) -> UInt32? {
        guard offset >= 0, offset + 4 <= data.count else { return nil }
        var value: UInt32 = 0
        for i in 0..<4 { value = (value << 8) | UInt32(data[data.startIndex + offset + i]) }
        return value
    }

    private static func read64(_ data: Data, at offset: Int) -> UInt64? {
        guard offset >= 0, offset + 8 <= data.count else { return nil }
        var value: UInt64 = 0
        for i in 0..<8 { value = (value << 8) | UInt64(data[data.startIndex + offset + i]) }
        return value
    }
}

// MARK: - Filename-embedded capture dates

/// Recovers capture timestamps from the file NAME — the ladder tier between
/// embedded metadata and the mtime fallback (sidecar > EXIF/QuickTime >
/// FILENAME > mtime). Sync pipelines and re-uploads routinely stamp the
/// remote mtime with the UPLOAD time while camera/app naming conventions
/// still encode the real capture moment; without this tier every EXIF-less
/// synced file bucketed under "today".
///
/// Recognized shapes (anywhere in the name; most-specific tier wins):
///   1. Compact date+time  — IMG_20230412_123456, PXL_20230412_123456789
///      (trailing millis), VID_20230412_123456, 20230412-123456,
///      20230412123456
///   2. Dashed date+time   — 2023-04-12 12.34.56, 2023-04-12-123456,
///      Screenshot 2023-04-12 at 12.34.56, signal-2023-04-12-12-34-56
///   3. Unix epoch tokens  — 13-digit millis / 10-digit seconds, accepted
///      only when they land in 2000…2100
///   4. Date only          — IMG-20230412-WA0001 (WhatsApp), 2023-04-12
///      → midnight (time-of-day unknown)
///
/// Every candidate is validated — year 1990…(now + 1 day), real calendar
/// day, sane time-of-day — so digit runs that merely look like dates fall
/// through to the next tier (and ultimately to the mtime fallback).
nonisolated enum MediaIndexFilenameDate {

    /// Filename timestamps are capture-local (same zone-less reading as
    /// EXIF), except epoch tokens which are absolute. `timeZone` / `now`
    /// are injectable for deterministic tests.
    static func date(
        from filename: String,
        timeZone: TimeZone = .current,
        now: Date = Date()
    ) -> Date? {
        let stem = ((filename as NSString).lastPathComponent as NSString).deletingPathExtension
        let range = NSRange(stem.startIndex..., in: stem)

        func component(_ match: NSTextCheckingResult, _ index: Int) -> Int? {
            guard index < match.numberOfRanges,
                  let r = Range(match.range(at: index), in: stem) else { return nil }
            return Int(stem[r])
        }
        func calendarDate(_ match: NSTextCheckingResult, hasTime: Bool) -> Date? {
            guard let year = component(match, 1), let month = component(match, 2),
                  let day = component(match, 3) else { return nil }
            var hour = 0, minute = 0, second = 0
            if hasTime {
                guard let h = component(match, 4), let m = component(match, 5),
                      let s = component(match, 6) else { return nil }
                hour = h; minute = m; second = s
            }
            return validated(year: year, month: month, day: day, hour: hour,
                             minute: minute, second: second,
                             timeZone: timeZone, now: now)
        }

        // Tier order = specificity: full date+time, then absolute epoch
        // tokens, then bare dates (midnight).
        for regex in [Self.compactDateTime, Self.dashedDateTime] {
            for match in regex.matches(in: stem, range: range) {
                if let date = calendarDate(match, hasTime: true) { return date }
            }
        }
        for (regex, divisor) in [(Self.unixMillis, 1000.0), (Self.unixSeconds, 1.0)] {
            for match in regex.matches(in: stem, range: range) {
                guard let r = Range(match.range(at: 1), in: stem),
                      let value = Double(stem[r]) else { continue }
                let date = Date(timeIntervalSince1970: value / divisor)
                // 2000…2100 window — plenty of 10/13-digit numbers aren't epochs.
                if date >= Self.epoch2000,
                   date <= min(now.addingTimeInterval(86_400), Self.epoch2100) {
                    return date
                }
            }
        }
        for regex in [Self.compactDate, Self.dashedDate] {
            for match in regex.matches(in: stem, range: range) {
                if let date = calendarDate(match, hasTime: false) { return date }
            }
        }
        return nil
    }

    // Digit-run boundaries ((?<!\d) / (?!\d)) keep these from firing inside
    // longer numbers — an 8-digit "date" never half-matches a 10-digit
    // epoch, and vice versa.

    /// IMG_20230412_123456 / PXL_20230412_123456789 (optional millis) /
    /// 20230412-123456 / 20230412123456.
    private static let compactDateTime = regex(
        #"(?<!\d)(\d{4})(\d{2})(\d{2})[-_. ]?(\d{2})(\d{2})(\d{2})(?:\d{3})?(?!\d)"#)
    /// 2023-04-12 12.34.56 / Screenshot 2023-04-12 at 12.34.56 /
    /// 2023-04-12-123456 / signal-2023-04-12-12-34-56 / 2023-04-12_12-34-56.
    private static let dashedDateTime = regex(
        #"(?<!\d)(\d{4})-(\d{2})-(\d{2})[-_. ]+(?:at[-_. ]+)?(\d{2})[-_.:]?(\d{2})[-_.:]?(\d{2})(?!\d)"#)
    private static let unixMillis = regex(#"(?<!\d)(\d{13})(?!\d)"#)
    private static let unixSeconds = regex(#"(?<!\d)(\d{10})(?!\d)"#)
    /// IMG-20230412-WA0001 — century-gated so arbitrary 8-digit runs
    /// (serial numbers…) don't fire.
    private static let compactDate = regex(#"(?<!\d)(19\d{2}|20\d{2})(\d{2})(\d{2})(?!\d)"#)
    private static let dashedDate = regex(#"(?<!\d)(19\d{2}|20\d{2})-(\d{2})-(\d{2})(?!\d)"#)

    private static let epoch2000 = Date(timeIntervalSince1970: 946_684_800)
    private static let epoch2100 = Date(timeIntervalSince1970: 4_102_444_800)

    private static func regex(_ pattern: String) -> NSRegularExpression {
        // Patterns are compile-time constants; a failure is programmer error.
        // swiftlint:disable:next force_try
        try! NSRegularExpression(pattern: pattern, options: [.caseInsensitive])
    }

    private static func validated(
        year: Int, month: Int, day: Int, hour: Int, minute: Int, second: Int,
        timeZone: TimeZone, now: Date
    ) -> Date? {
        guard (1990...2100).contains(year), (1...12).contains(month), (1...31).contains(day),
              (0...23).contains(hour), (0...59).contains(minute), (0...59).contains(second)
        else { return nil }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let comps = DateComponents(year: year, month: month, day: day,
                                   hour: hour, minute: minute, second: second)
        guard let date = calendar.date(from: comps) else { return nil }
        // Round-trip: Feb 30 "succeeds" by rolling into March — reject it.
        let roundTrip = calendar.dateComponents([.year, .month, .day], from: date)
        guard roundTrip.year == year, roundTrip.month == month, roundTrip.day == day else { return nil }
        // Future-dated names (beyond mild clock skew) are not capture dates.
        guard date <= now.addingTimeInterval(86_400) else { return nil }
        return date
    }
}

// MARK: - Production adapter

/// `operations/list` response shape. File-scope + `nonisolated` so the decode
/// and the row conversion never pin to the main actor.
private nonisolated struct RcloneListResponse: Decodable, Sendable {
    let list: [Item]?
    struct Item: Decodable, Sendable {
        let path: String
        let name: String
        let size: Int64
        let modTime: String?
        let isDir: Bool
        let mimeType: String?
        enum CodingKeys: String, CodingKey {
            case path = "Path", name = "Name", size = "Size"
            case modTime = "ModTime", isDir = "IsDir", mimeType = "MimeType"
        }
    }
}

/// Listing via in-process librclone `operations/list` (recursive, exactly
/// like DoppelScanner), ranged reads via the local rclone HTTPS serve
/// endpoint (the RemoteThumbnailView 256 KB-prefix pattern).
public struct RcloneMediaSourceListing: MediaSourceListing {

    public init() {}

    // `Rclone` (getInstance/request/httpsPort/sharedPassword) is
    // main-actor-isolated on default-MainActor targets (tvOS), so the calls
    // that touch it hop to the main actor. Everything else — in particular the
    // per-entry conversion of a listing that can be tens of thousands of rows —
    // runs on the caller's (background) executor, NOT the main thread.
    nonisolated public func listRecursive(remote: String, path: String) async throws -> [MediaSourceListingEntry] {
        let cleanPath = path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))

        let opts: [String: Any] = [
            "fs": "\(remote):",
            "remote": cleanPath,
            "opt": [
                "recurse": true,
                "noModTime": false,
                "noMimeType": false,
                "filesOnly": true,
            ],
        ]
        let body = try JSONSerialization.data(withJSONObject: opts)

        let resp = try await Self.requestListing(body: body)

        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let plain = ISO8601DateFormatter()

        return (resp?.list ?? []).map { item in
            // Alias backends return paths that already include the listing
            // root; re-prefixing would 404 downloads (DoppelScanner lesson).
            let fullPath: String
            if cleanPath.isEmpty || item.path == cleanPath || item.path.hasPrefix(cleanPath + "/") {
                fullPath = item.path
            } else {
                fullPath = "\(cleanPath)/\(item.path)"
            }
            let modTime = item.modTime.flatMap { formatter.date(from: $0) ?? plain.date(from: $0) }
            return MediaSourceListingEntry(
                path: fullPath, name: item.name, size: item.size,
                modTime: modTime, mimeType: item.mimeType, isDir: item.isDir
            )
        }
    }

    /// Main-actor hop for the one rclone call. The JSON decode already happens
    /// on URLSession's queue inside `Rclone.request`; only the completion is
    /// delivered here.
    @MainActor
    private static func requestListing(body: Data) async throws -> RcloneListResponse? {
        try await withCheckedThrowingContinuation { cont in
            Rclone.getInstance().request(
                queryString: "operations/list",
                jsonData: body,
                timeout: 600, // recursive listings can take minutes on big trees
                decodeAs: RcloneListResponse.self
            ) { decoded, error in
                if let error {
                    cont.resume(throwing: error)
                } else {
                    cont.resume(returning: decoded)
                }
            }
        }
    }

    @MainActor
    public func readPrefix(remote: String, path: String, maxBytes: Int) async throws -> Data {
        let rclone = Rclone.getInstance()
        let cleanPath = path.hasPrefix("/") ? String(path.dropFirst()) : path
        let encodedPath = cleanPath.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? cleanPath
        let encodedRemote = remote.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? remote

        var components = URLComponents()
        components.scheme = "https"
        components.host = "127.0.0.1"
        components.port = Int(rclone.httpsPort)
        components.percentEncodedPath = "/%5B\(encodedRemote):%5D/\(encodedPath)"
        guard let url = components.url else {
            throw URLError(.badURL)
        }
        let password = rclone.sharedPassword
        guard !password.isEmpty,
              let credentials = "\(defaultUser):\(password)".data(using: .utf8) else {
            throw URLError(.userAuthenticationRequired)
        }

        var request = URLRequest(url: url)
        request.timeoutInterval = 60
        request.setValue("Basic \(credentials.base64EncodedString())", forHTTPHeaderField: "Authorization")
        request.setValue("bytes=0-\(maxBytes - 1)", forHTTPHeaderField: "Range")

        let (data, response) = try await CertificateTrustHelper.sharedTrustingSession.data(for: request)
        guard let http = response as? HTTPURLResponse,
              http.statusCode == 206 || http.statusCode == 200 else {
            throw URLError(.badServerResponse)
        }
        // 200 = server ignored the Range header and sent everything.
        return data.count > maxBytes ? data.prefix(maxBytes) : data
    }
}

// MARK: - Small helpers

private nonisolated extension Array {
    func chunked(_ size: Int) -> [[Element]] {
        guard size > 0, !isEmpty else { return isEmpty ? [] : [self] }
        return stride(from: 0, to: count, by: size).map { Array(self[$0..<Swift.min($0 + size, count)]) }
    }
}

#endif // !FILE_PROVIDER_EXTENSION
