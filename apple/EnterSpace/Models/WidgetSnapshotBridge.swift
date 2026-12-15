//
//  WidgetSnapshotBridge.swift
//  Enter Space
//
//  The MAIN-APP side of the home-screen widget bridge. It distils the app's
//  live stores into the tiny App-Group snapshots the EnterSpaceWidgets
//  extension reads (see EnterSpaceWidgetsShared/WidgetSnapshots.swift), then
//  asks WidgetKit to reload the timelines.
//
//  Kept light + best-effort: a failed widget write must never disrupt a sync.
//  Reads:
//    • Bandwidth → BandwidthStore + SharedData caps
//    • Storage   → RemoteSpaceStore.byRemote (+ enabled remotes order), with
//                  each remote's provider icon rasterised into the app group
//    • Sync      → ScheduledSyncManager.scheduledSyncs (the SCHEDULED SYNC
//                  tasks: name, last-run status/time, next run, items/bytes)
//    • Photos    → FavoritesManager favorite media, rendered from the already
//                  on-disk DiskThumbnailCache (no network, no decrypt of originals)
//
//  Invoked from EnterSpaceApp on launch, on scene-background, on the
//  watch-sync / offline-pin change notifications, and on a coarse timer.
//

import Foundation
import WidgetKit
import ImageIO
import UniformTypeIdentifiers
import MediaStream
#if canImport(AVFoundation)
import AVFoundation
#endif
#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif

@MainActor
enum WidgetSnapshotBridge {

    private static var observersInstalled = false

    /// Wire up notification + timer-driven refreshes. Idempotent.
    static func start() {
        guard !observersInstalled else { return }
        observersInstalled = true

        let nc = NotificationCenter.default
        nc.addObserver(forName: .watchSyncChanged, object: nil, queue: .main) { _ in
            Task { @MainActor in writeSyncSnapshot(); writeBandwidthSnapshot() }
        }
        nc.addObserver(forName: .offlinePinsChanged, object: nil, queue: .main) { _ in
            Task { @MainActor in writeSyncSnapshot() }
        }
        // Scheduled-sync state changes (start / finish / cancel) — refresh the
        // sync widget so its scheduled-sync summary stays current.
        nc.addObserver(forName: .syncExecutionStateChanged, object: nil, queue: .main) { _ in
            Task { @MainActor in writeSyncSnapshot() }
        }

        // Coarse periodic refresh so bandwidth/storage stay reasonably current
        // while the app is foregrounded.
        Timer.scheduledTimer(withTimeInterval: 300, repeats: true) { _ in
            Task { @MainActor in refreshAll() }
        }
    }

    /// Write all four snapshots and reload every widget timeline.
    static func refreshAll() {
        guard WidgetSharing.isAvailable else { return }
        writeBandwidthSnapshot()
        writeSyncSnapshot()
        // Storage snapshot is async: it PROACTIVELY queries rclone `about` for
        // each enabled remote so the widget has data even if the in-app storage
        // list was never opened. It writes its own snapshot + reloads the
        // storage timeline when finished.
        Task { @MainActor in await writeStorageSnapshot() }
        // Photo snapshot is async (it may generate thumbnails on demand for
        // never-browsed favorites / images inside favorited folders). It writes
        // its own snapshot + reloads the photo timeline when finished.
        Task { @MainActor in await writePhotoSnapshot() }
        WidgetCenter.shared.reloadAllTimelines()
    }

    // MARK: - 3. Bandwidth

    static func writeBandwidthSnapshot() {
        guard WidgetSharing.isAvailable else { return }
        let store = BandwidthStore.shared
        let snap = WidgetBandwidthSnapshot(
            todayBytes: store.todayBytesTotal,
            monthBytes: store.monthBytesTotal,
            dailyCapBytes: SharedData.parseCap(SharedData.bandwidthDailyCap),
            monthlyCapBytes: SharedData.parseCap(SharedData.bandwidthMonthlyCap))
        WidgetSharing.write(snap, to: .bandwidth)
        WidgetCenter.shared.reloadTimelines(ofKind: "EnterSpaceBandwidth")
    }

    // MARK: - 2. Storage

    /// Which remotes the storage widget may ask for their space. Asking logs in
    /// to the server, so nothing the user switched off may come back from here.
    ///
    /// An empty `enabled` list is a real answer once it has been written: the
    /// last-known figures (`cached`) only stand in before then, or for remotes
    /// that surface through FSKit alone and so are never in that list.
    /// `cached` never brings back a deleted, hidden or switched-off remote.
    nonisolated static func storageSnapshotRemotes(
        enabled: [String], enabledInitialized: Bool, cached: [String],
        configured: Set<String>, switchedOff: Set<String>,
        usesFSKit: (String) -> Bool
    ) -> [String] {
        func eligible(_ name: String) -> Bool {
            configured.contains(name) && !switchedOff.contains(name)
        }
        let listed = enabled.filter(eligible)
        if !listed.isEmpty { return Array(listed.prefix(8)) }
        let fallback = cached.filter { eligible($0) && (!enabledInitialized || usesFSKit($0)) }
        return Array(fallback.sorted().prefix(8))
    }

    static func writeStorageSnapshot() async {
        guard WidgetSharing.isAvailable else { return }
        let store = RemoteSpaceStore.shared
        // Map remote name → rclone backend type so we can render each row's
        // provider icon. loadFilteredRemotesForDisplay() applies the same
        // filtering/type-parsing the in-app remote list uses.
        let typeByRemote: [String: String] = Dictionary(
            SharedData.loadFilteredRemotesForDisplay().compactMap { r in
                r.name.map { ($0, r.type) }
            },
            uniquingKeysWith: { first, _ in first })

        // Top locations in the user's enabled-remotes order, capped at 8 queried
        // (6 shown).
        let remotes = storageSnapshotRemotes(
            enabled: SharedData.enabledRemotes,
            enabledInitialized: SharedData.enabledRemotesInitialized,
            cached: Array(store.byRemote.keys),
            configured: Set(typeByRemote.keys),
            switchedOff: SharedData.filesystemDisabledRemoteNames,
            usesFSKit: { SharedData.filesystemIntegrationMode(for: $0).usesFSKit })

        // PROACTIVELY fetch space for each target remote in parallel (bounded by
        // the slice above) so the widget has data even if the in-app storage
        // list was never opened — byRemote is otherwise only filled on view.
        var infoByRemote: [String: RemoteSpaceInfo] = [:]
        await withTaskGroup(of: (String, RemoteSpaceInfo).self) { group in
            for remote in remotes {
                group.addTask { @MainActor in
                    (remote, await store.fetchInfo(for: remote))
                }
            }
            for await (remote, info) in group {
                infoByRemote[remote] = info
            }
        }

        var locations: [WidgetStorageLocation] = []
        var keptIconFiles = Set<String>()
        for remote in remotes {
            guard let info = infoByRemote[remote] else { continue }
            // Include a location whenever there's a usable readout (covers
            // free-only backends) or a used fraction. Skip genuinely-unsupported
            // backends that report nothing.
            guard info.usedFraction != nil || info.readout != nil else { continue }
            let providerType = typeByRemote[remote]
            // Rasterise this provider's icon into the app-group dir so the
            // widget (which can't read the app asset catalog) can load it.
            let iconFile = providerType.flatMap { renderProviderIcon(forType: $0) }
            if let iconFile { keptIconFiles.insert(iconFile) }
            locations.append(WidgetStorageLocation(
                remote: remote, used: info.used, free: info.free, total: info.total,
                deepLink: storageDeepLink(remote: remote),
                providerType: providerType, iconFile: iconFile))
            if locations.count >= 6 { break }
        }

        // Prune stale provider-icon PNGs no longer referenced by any location.
        if let dir = WidgetSharing.storageIconsDirectory(),
           let existing = try? FileManager.default.contentsOfDirectory(atPath: dir.path) {
            for f in existing where f.hasSuffix(".png") && !keptIconFiles.contains(f) {
                try? FileManager.default.removeItem(at: dir.appendingPathComponent(f))
            }
        }

        WidgetSharing.write(WidgetStorageSnapshot(locations: locations), to: .storage)
        WidgetCenter.shared.reloadTimelines(ofKind: "EnterSpaceStorageDashboard")
    }

    /// Rasterise a provider's icon (branded asset when `Provider.hasBrandedIcon`,
    /// else the `Provider.fallbackIcon` SF Symbol drawn template-style) into a
    /// small PNG inside the App-Group storage-icons dir, returning the file name
    /// (not full path). The PNG is white so it reads on the widget's dark star
    /// field. Deterministic file name per provider type so the prune set is
    /// stable and we skip re-rendering an already-written icon.
    private static func renderProviderIcon(forType providerType: String) -> String? {
        guard let dir = WidgetSharing.storageIconsDirectory() else { return nil }
        let key = providerType.lowercased()
        let fileName = "prov_\(fnv1a(key)).png"
        let dest = dir.appendingPathComponent(fileName)
        // Reuse an already-rendered icon for this provider type.
        if FileManager.default.fileExists(atPath: dest.path) { return fileName }

        let side: CGFloat = 96
        guard let png = providerIconPNG(forType: providerType, side: side) else { return nil }
        guard (try? png.write(to: dest, options: .atomic)) != nil else { return nil }
        return fileName
    }

    /// Produce white PNG bytes for a provider icon at `side`×`side` points.
    /// Branded asset → drawn as a template (recolored white); otherwise the
    /// fallback SF Symbol rendered white.
    private static func providerIconPNG(forType providerType: String, side: CGFloat) -> Data? {
        #if canImport(UIKit)
        let size = CGSize(width: side, height: side)
        let renderer = UIGraphicsImageRenderer(size: size)
        let img = renderer.image { _ in
            let rect = CGRect(origin: .zero, size: size).insetBy(dx: side * 0.08, dy: side * 0.08)
            if Provider.hasBrandedIcon(for: providerType),
               let asset = UIImage(named: Provider.iconAsset(for: providerType)) {
                let tinted = asset.withRenderingMode(.alwaysTemplate)
                UIColor.white.set()
                tinted.draw(in: rect)
            } else {
                let symbolName = Provider.fallbackIcon(for: providerType)
                let cfg = UIImage.SymbolConfiguration(pointSize: side * 0.7, weight: .regular)
                if let sym = UIImage(systemName: symbolName, withConfiguration: cfg)?
                    .withTintColor(.white, renderingMode: .alwaysOriginal) {
                    // Center the symbol in the rect, preserving aspect.
                    let s = sym.size
                    let scale = min(rect.width / s.width, rect.height / s.height)
                    let drawSize = CGSize(width: s.width * scale, height: s.height * scale)
                    let origin = CGPoint(
                        x: rect.midX - drawSize.width / 2,
                        y: rect.midY - drawSize.height / 2)
                    sym.draw(in: CGRect(origin: origin, size: drawSize))
                }
            }
        }
        return img.pngData()
        #elseif canImport(AppKit)
        let size = NSSize(width: side, height: side)
        let image = NSImage(size: size)
        image.lockFocus()
        let rect = NSRect(origin: .zero, size: size).insetBy(dx: side * 0.08, dy: side * 0.08)
        if Provider.hasBrandedIcon(for: providerType),
           let asset = NSImage(named: Provider.iconAsset(for: providerType)) {
            let tinted = NSImage(size: asset.size, flipped: false) { r in
                asset.draw(in: r)
                NSColor.white.set()
                r.fill(using: .sourceAtop)
                return true
            }
            tinted.draw(in: rect)
        } else {
            let symbolName = Provider.fallbackIcon(for: providerType)
            let cfg = NSImage.SymbolConfiguration(pointSize: side * 0.7, weight: .regular)
            if let sym = NSImage(systemSymbolName: symbolName, accessibilityDescription: nil)?
                .withSymbolConfiguration(cfg) {
                let white = NSImage(size: sym.size, flipped: false) { r in
                    sym.draw(in: r)
                    NSColor.white.set()
                    r.fill(using: .sourceAtop)
                    return true
                }
                let s = white.size
                let scale = min(rect.width / s.width, rect.height / s.height)
                let drawSize = NSSize(width: s.width * scale, height: s.height * scale)
                let origin = NSPoint(
                    x: rect.midX - drawSize.width / 2,
                    y: rect.midY - drawSize.height / 2)
                white.draw(in: NSRect(origin: origin, size: drawSize))
            }
        }
        image.unlockFocus()
        guard let tiff = image.tiffRepresentation,
              let rep = NSBitmapImageRep(data: tiff),
              let png = rep.representation(using: .png, properties: [:]) else { return nil }
        return png
        #else
        return nil
        #endif
    }

    // MARK: - 4. Sync status

    /// Build the sync widget snapshot from the SCHEDULED SYNC tasks (the same
    /// list the Scheduled Syncs screen shows) — NOT the background offline /
    /// watch sync. Each entry carries the sync's name, last-run outcome + time,
    /// next scheduled run, items/bytes moved in the most recent execution, and a
    /// per-sync deep link. Ordered running-first then by soonest next-run.
    ///
    /// COALESCED + OFF-MAIN. This fires on every sync start/finish/cancel, so a
    /// launch that starts many syncs at once used to decrypt + JSON-decode the
    /// whole execution history (up to 50 files incl. their log entries) on the
    /// main thread once per event. Now one pending write absorbs a burst (state
    /// is read when it fires, not when it was requested) and the history read
    /// happens on a background executor.
    private static var syncSnapshotPending = false

    static func writeSyncSnapshot() {
        guard WidgetSharing.isAvailable, !syncSnapshotPending else { return }
        syncSnapshotPending = true
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            syncSnapshotPending = false
            await performSyncSnapshot()
        }
    }

    private static func performSyncSnapshot() async {
        guard WidgetSharing.isAvailable else { return }
        // Most-recent execution per sync id, for items/bytes moved last pass.
        let latestExecution: [UUID: SyncExecution] = await Task.detached(priority: .utility) {
            var latest: [UUID: SyncExecution] = [:]
            for exec in ExecutionStorage.shared.loadAllExecutions() {
                if let existing = latest[exec.syncId], existing.startDate >= exec.startDate { continue }
                latest[exec.syncId] = exec
            }
            return latest
        }.value

        // Read live state AFTER the await so the snapshot reflects now.
        let m = ScheduledSyncManager.shared
        let now = Date()

        // Set of sync ids currently executing, for the .running result.
        let runningIds = Set(m.activeExecutions.map { $0.syncId })

        var entries: [WidgetScheduledSync] = []
        for sync in m.scheduledSyncs where sync.isEnabled {
            let isRunning = runningIds.contains(sync.id)
            let result: WidgetSyncResult = {
                if isRunning { return .running }
                switch sync.lastRunStatus {
                case .completed: return .success
                case .failed:    return .failure
                case .running:   return .running
                // Rate limited is not a failure: the destination is busy, the
                // backup isn't broken. Showing it as a red failure on the
                // widget would be the same false alarm the notifications now
                // avoid.
                case .rateLimited: return .idle
                // Interrupted is the same shape: result unknown, nothing
                // known to be broken. A red widget for a closed lid is the
                // exact false alarm this mapping exists to avoid.
                case .interrupted: return .idle
                case .cancelled, .pending, .none: return .idle
                }
            }()

            // Items/bytes from the most recent execution for this sync, when
            // it lines up with the recorded last-run time.
            let exec = latestExecution[sync.id]
            let itemsMoved = exec?.filesTransferred
            let bytesMoved = exec?.bytesTransferred

            entries.append(WidgetScheduledSync(
                id: sync.id.uuidString,
                name: sync.name,
                result: result,
                lastRunDate: sync.lastRunDate,
                nextRunDate: isRunning ? nil : nextRunDate(for: sync, now: now),
                itemsMoved: itemsMoved,
                bytesMoved: bytesMoved,
                deepLink: scheduledSyncDeepLink(id: sync.id.uuidString)))
        }

        // Relevance order: running first, then soonest next-run, then by name.
        entries.sort { a, b in
            if (a.result == .running) != (b.result == .running) {
                return a.result == .running
            }
            switch (a.nextRunDate, b.nextRunDate) {
            case let (x?, y?): return x < y
            case (_?, nil):    return true
            case (nil, _?):    return false
            case (nil, nil):   return a.name.localizedCaseInsensitiveCompare(b.name) == .orderedAscending
            }
        }

        WidgetSharing.write(WidgetSyncSnapshot(syncs: entries), to: .sync)
        WidgetCenter.shared.reloadTimelines(ofKind: "EnterSpaceSyncStatus")
    }

    /// Next scheduled run for a single sync: the soonest (lastRun + interval)
    /// across its enabled interval triggers, rolled forward past missed
    /// intervals. nil when the sync has no interval trigger.
    static func nextRunDate(for sync: ScheduledSync, now: Date) -> Date? {
        let interval = sync.triggers.compactMap { $0.intervalInSeconds }
            .filter { $0 > 0 }
            .min()
        guard let interval else { return nil }
        let base = sync.lastRunDate ?? now
        var next = base.addingTimeInterval(interval)
        if next < now {
            let missed = (now.timeIntervalSince(next) / interval).rounded(.up)
            next = next.addingTimeInterval(missed * interval)
        }
        return next
    }

    /// `enterspace://scheduled-sync?id=<url-encoded id>` opening THIS sync's
    /// detail / most-recent-run page. The app-side route reads `id` from
    /// `queryItems` (already percent-decoded). nil only if URLComponents fails.
    static func scheduledSyncDeepLink(id: String) -> String? {
        var c = URLComponents()
        c.scheme = "enterspace"
        c.host = "scheduled-sync"
        c.queryItems = [URLQueryItem(name: "id", value: id)]
        return c.url?.absoluteString
    }

    // MARK: - 1. Photo slideshow

    /// Max number of photos the slideshow snapshot carries. Bounds both the
    /// candidate gather (so we never recurse a huge favorited folder) and the
    /// number of on-demand thumbnails we generate per refresh.
    private static let maxPhotoCandidates = 12

    /// One resolved image candidate for the slideshow: enough to fetch a
    /// thumbnail and build the snapshot item. `id` is stable per (remote,path)
    /// so the on-disk thumbnail file name (and the prune set) stays consistent
    /// across refreshes.
    private struct PhotoCandidate {
        let id: String
        let remoteName: String
        let path: String
        let name: String
        let fileSize: Int64?
        /// Whether the file lives in an offline-pinned mirror (decrypt locally)
        /// vs. only on the remote (fetch via the rclone HTTPS server).
        let isPinned: Bool
        let dateAdded: Date
    }

    /// Build the photo snapshot. Async because for never-browsed favorites and
    /// images inside favorited FOLDERS we generate thumbnails on demand
    /// (decrypt-from-mirror for pinned, rclone HTTPS fetch otherwise). Writes
    /// the snapshot + reloads the photo timeline when done. Best-effort: any
    /// candidate whose thumbnail can't be produced is skipped; zero images
    /// writes the empty snapshot (the widget shows its placeholder).
    static func writePhotoSnapshot() async {
        guard WidgetSharing.isAvailable,
              let dir = WidgetSharing.photoThumbsDirectory() else { return }

        let candidates = await gatherPhotoCandidates()

        var items: [WidgetPhotoItem] = []
        var keptFiles = Set<String>()

        for cand in candidates {
            guard let jpeg = await thumbnailJPEG(for: cand, maxPixel: 600) else { continue }

            let fileName = "\(cand.id).jpg"
            let dest = dir.appendingPathComponent(fileName)
            guard (try? jpeg.write(to: dest, options: .atomic)) != nil else { continue }
            keptFiles.insert(fileName)

            let remotePath = "\(cand.remoteName):\(cand.path)"
            items.append(WidgetPhotoItem(
                id: cand.id,
                name: cand.name,
                thumbFile: fileName,
                deepLink: mediaGalleryDeepLink(remotePath: remotePath)))
            if items.count >= maxPhotoCandidates { break }
        }

        // Prune stale thumbnail files no longer referenced.
        if let existing = try? FileManager.default.contentsOfDirectory(atPath: dir.path) {
            for f in existing where f.hasSuffix(".jpg") && !keptFiles.contains(f) {
                try? FileManager.default.removeItem(at: dir.appendingPathComponent(f))
            }
        }

        WidgetSharing.write(WidgetPhotoSnapshot(items: items), to: .photo)
        WidgetCenter.shared.reloadTimelines(ofKind: "EnterSpacePhotoSlideshow")
    }

    // MARK: Candidate gather

    /// Up to `maxPhotoCandidates` image candidates, most-recently-favorited
    /// first, drawn from BOTH directly-favorited media files AND images that
    /// live inside favorited folders. De-duplicated by (remote, path).
    private static func gatherPhotoCandidates() async -> [PhotoCandidate] {
        let fm = FavoritesManager.shared
        let pinMgr = OfflinePinManager.shared
        var byKey: [String: PhotoCandidate] = [:]

        func stableID(remote: String, path: String) -> String {
            // Deterministic per (remote,path) so the thumb file name is stable.
            "p_" + Self.fnv1a("\(remote):\(path)")
        }

        // 1. Directly-favorited image files.
        for fav in fm.favoriteMedia where isImageFavorite(fav) {
            let key = "\(fav.remoteName)|\(fav.path)"
            byKey[key] = PhotoCandidate(
                id: fav.id.uuidString,
                remoteName: fav.remoteName,
                path: fav.path,
                name: fav.name,
                fileSize: fav.fileSize,
                isPinned: pinMgr.pinCovering(remote: fav.remoteName, path: fav.path) != nil,
                dateAdded: fav.dateAdded)
        }

        // 2. Images inside favorited folders. Newest-favorited folder first so
        //    a recently-favorited folder's photos surface even if older folders
        //    would otherwise fill the cap.
        let folders = fm.favoriteFolders.sorted { $0.dateAdded > $1.dateAdded }
        for folder in folders {
            // Stop once we comfortably have enough distinct candidates.
            if byKey.count >= maxPhotoCandidates * 2 { break }

            let pinned = pinMgr.pinCovering(remote: folder.remoteName, path: folder.path) != nil
            let images = await imagesInFolder(folder, pinned: pinned, limit: maxPhotoCandidates)
            for file in images {
                let key = "\(folder.remoteName)|\(file.path)"
                if byKey[key] != nil { continue }
                byKey[key] = PhotoCandidate(
                    id: stableID(remote: folder.remoteName, path: file.path),
                    remoteName: folder.remoteName,
                    path: file.path,
                    name: file.name.isEmpty ? (file.path as NSString).lastPathComponent : file.name,
                    fileSize: file.size,
                    isPinned: pinned,
                    // Folder-derived images inherit the folder's favorite time so
                    // they sort sensibly against directly-favorited media.
                    dateAdded: folder.dateAdded)
            }
        }

        return Array(byKey.values)
            .sorted { $0.dateAdded > $1.dateAdded }
            .prefix(maxPhotoCandidates)
            .map { $0 }
    }

    /// Image files inside a favorited folder. Pinned folders read from the
    /// encrypted offline mirror (no network); non-pinned folders list via
    /// rclone, bounded to the folder's top level plus one level of
    /// subdirectories so we never recurse a huge tree.
    private static func imagesInFolder(_ folder: FavoriteItem, pinned: Bool, limit: Int) async -> [RemoteFile] {
        if pinned {
            // Mirror enumeration is recursive but local + cheap; cap the result.
            let mirrored = OfflinePinManager.shared
                .mirroredFiles(remote: folder.remoteName, underPath: folder.path)
                .filter { !$0.isDir && isImagePath($0.path, mimeType: $0.mimeType) }
                .sorted { $0.modTime > $1.modTime }
            return Array(mirrored.prefix(limit))
        }

        // Non-pinned: list the folder top level, collect images, and descend
        // ONE level into subfolders if we still need more.
        let topLevel = await listFolder(remote: folder.remoteName, path: folder.path)
        var images = topLevel.filter { !$0.isDir && isImagePath($0.path, mimeType: $0.mimeType) }
        if images.count < limit {
            let subdirs = topLevel.filter { $0.isDir }.prefix(4)
            for sub in subdirs {
                if images.count >= limit { break }
                let inner = await listFolder(remote: folder.remoteName, path: sub.path)
                images.append(contentsOf: inner.filter { !$0.isDir && isImagePath($0.path, mimeType: $0.mimeType) })
            }
        }
        return Array(images.sorted { $0.modTime > $1.modTime }.prefix(limit))
    }

    /// Async wrapper over the callback-based RemoteFiles.load for a single
    /// directory level. Returns [] on any error.
    private static func listFolder(remote: String, path: String) async -> [RemoteFile] {
        let url = path.isEmpty ? nil : URL.remotePath(path)
        return await withCheckedContinuation { cont in
            RemoteFiles.load(remote: remote, path: url) { _, files in
                cont.resume(returning: files)
            }
        }
    }

    // MARK: On-demand thumbnail

    /// Produce a small JPEG for a candidate. Order: existing disk-cache hit →
    /// offline-mirror decrypt + downscale → remote rclone HTTPS fetch. On
    /// success the thumbnail is also written into DiskThumbnailCache so it's
    /// cached next time. Returns nil when no thumbnail can be produced.
    private static func thumbnailJPEG(for cand: PhotoCandidate, maxPixel: CGFloat) async -> Data? {
        let cache = DiskThumbnailCache.shared
        let remotePath = "\(cand.remoteName):\(cand.path)"
        let key = cache.cacheKey(for: remotePath, modificationDate: nil)

        // 1. Already-cached thumbnail (the legacy fast path).
        if cache.hasThumbnail(for: key), let image = cache.loadThumbnail(for: key),
           let jpeg = jpegData(from: image, maxPixel: maxPixel) {
            return jpeg
        }

        // 2. Generate one. CGImage either from the decrypted mirror copy or a
        //    remote fetch.
        guard let cg = await generateThumbnailCGImage(for: cand, maxPixel: maxPixel) else {
            return nil
        }

        // Populate DiskThumbnailCache for next time (best-effort).
        cache.saveThumbnail(platformImage(from: cg), for: key)

        return jpegData(from: cg, maxPixel: maxPixel)
    }

    /// Decode a downscaled CGImage for a candidate without requiring a
    /// pre-cached thumbnail. Pinned → decrypt a temp from the mirror and
    /// thumbnail it with ImageIO. Non-pinned → fetch via the rclone HTTPS
    /// server (the same path the file browser's RemoteThumbnailView uses).
    private static func generateThumbnailCGImage(for cand: PhotoCandidate, maxPixel: CGFloat) async -> CGImage? {
        if cand.isPinned {
            // Decrypt the mirror copy to a temp on the main actor (same contract
            // the preview lifecycle uses), then downscale off-main.
            guard let tmp = try? OfflinePinManager.shared.decryptedTempFile(
                remote: cand.remoteName, filePath: cand.path) else {
                // Mirror copy missing (folder pinned but this file not yet
                // materialized) — fall back to a remote fetch.
                return await fetchRemoteThumbnailCGImage(for: cand, maxPixel: maxPixel)
            }
            return await Task.detached(priority: .utility) { () -> CGImage? in
                defer { try? FileManager.default.removeItem(at: tmp) }
                guard let data = try? Data(contentsOf: tmp) else { return nil }
                return thumbnailCGImage(from: data, maxPixel: maxPixel)
            }.value
        }
        return await fetchRemoteThumbnailCGImage(for: cand, maxPixel: maxPixel)
    }

    /// Fetch + downscale an image thumbnail from the rclone local HTTPS server.
    /// Mirrors RemoteThumbnailView.fetchImageThumbnail: try a 256 KB range
    /// request first (cameras embed a thumbnail at the head of the file), fall
    /// back to a full GET. Skips files above a sane size ceiling.
    private static func fetchRemoteThumbnailCGImage(for cand: PhotoCandidate, maxPixel: CGFloat) async -> CGImage? {
        if let s = cand.fileSize, s == 0 { return nil }
        if let s = cand.fileSize, s > 25 * 1024 * 1024 { return nil }
        guard let url = rcloneFileURL(remote: cand.remoteName, path: cand.path),
              let auth = rcloneAuthHeader() else { return nil }

        // Range-fetch first 256 KB.
        if let data = await rcloneFetch(url: url, auth: auth, rangePrefixBytes: 256 * 1024),
           let cg = thumbnailCGImage(from: data, maxPixel: maxPixel) {
            return cg
        }
        // Full fetch fallback.
        if let data = await rcloneFetch(url: url, auth: auth, rangePrefixBytes: nil),
           let cg = thumbnailCGImage(from: data, maxPixel: maxPixel) {
            return cg
        }
        return nil
    }

    /// GET the file (optionally only a byte-range prefix) from the rclone
    /// loopback HTTPS server via the self-signed-cert-trusting session.
    private static func rcloneFetch(url: URL, auth: String, rangePrefixBytes: Int?) async -> Data? {
        var request = URLRequest(url: url)
        request.timeoutInterval = 15
        request.setValue(auth, forHTTPHeaderField: "Authorization")
        if let n = rangePrefixBytes {
            request.setValue("bytes=0-\(n - 1)", forHTTPHeaderField: "Range")
        }
        do {
            let (data, response) = try await CertificateTrustHelper.sharedTrustingSession.data(for: request)
            guard let http = response as? HTTPURLResponse,
                  http.statusCode == 200 || http.statusCode == 206 else { return nil }
            return data
        } catch {
            return nil
        }
    }

    /// Build the rclone RC URL for a remote file. Same scheme/percent-encoding
    /// RemoteThumbnailView.buildHTTPURL uses (HTTPS loopback, htpasswd auth).
    private static func rcloneFileURL(remote: String, path: String) -> URL? {
        let rclone = Rclone.getInstance()
        let cleanPath = path.hasPrefix("/") ? String(path.dropFirst()) : path
        let encodedPath = cleanPath.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? cleanPath
        let encodedRemote = remote.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? remote
        var components = URLComponents()
        components.scheme = "https"
        components.host = "127.0.0.1"
        components.port = Int(rclone.httpsPort)
        components.percentEncodedPath = "/%5B\(encodedRemote):%5D/\(encodedPath)"
        return components.url
    }

    private static func rcloneAuthHeader() -> String? {
        let pw = Rclone.getInstance().sharedPassword
        guard !pw.isEmpty, let data = "\(defaultUser):\(pw)".data(using: .utf8) else { return nil }
        return "Basic \(data.base64EncodedString())"
    }

    // MARK: Image helpers

    /// ImageIO thumbnail from encoded image data (JPEG/PNG/HEIC/GIF/TIFF/…),
    /// applying EXIF orientation. nil when the bytes can't be decoded.
    private nonisolated static func thumbnailCGImage(from data: Data, maxPixel: CGFloat) -> CGImage? {
        let sourceOpts: [CFString: Any] = [kCGImageSourceShouldCache: false]
        guard let source = CGImageSourceCreateWithData(data as CFData, sourceOpts as CFDictionary) else {
            return nil
        }
        let opts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixel
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, opts as CFDictionary)
    }

    /// FNV-1a hash → hex, for stable folder-image thumbnail file names.
    static func fnv1a(_ s: String) -> String {
        var hash: UInt64 = 0xcbf29ce484222325
        for byte in s.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 0x100000001b3
        }
        return String(hash, radix: 16)
    }

    private static func platformImage(from cg: CGImage) -> PlatformImage {
        #if canImport(UIKit)
        return UIImage(cgImage: cg)
        #elseif canImport(AppKit)
        return NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
        #endif
    }

    /// `enterspace://<remote>/` folder-navigation deep-link for the Storage
    /// widget. Matches the navigation parser in EnterSpaceApp.processDeepLink:
    /// it takes host + path, splits on "/", and percent-DECODES each component.
    /// So the remote name must be percent-ENCODED here (a remote like "My
    /// Drive" or "a/b" otherwise breaks host parsing or the "/" split). Falls
    /// back to the raw scheme string if URLComponents can't form a URL.
    static func storageDeepLink(remote: String) -> String {
        let encoded = remote.addingPercentEncoding(
            withAllowedCharacters: .urlHostAllowed) ?? remote
        return "enterspace://\(encoded)/"
    }

    /// `enterspace://media-gallery?path=<remote:path>` with the path value
    /// correctly percent-encoded (the app reads it back via `queryItems`).
    static func mediaGalleryDeepLink(remotePath: String) -> String? {
        var c = URLComponents()
        c.scheme = "enterspace"
        c.host = "media-gallery"
        c.queryItems = [URLQueryItem(name: "path", value: remotePath)]
        return c.url?.absoluteString
    }

    private static let imageExtensions: Set<String> =
        ["jpg", "jpeg", "png", "heic", "heif", "gif", "webp", "tiff", "tif", "bmp"]

    private static func isImageFavorite(_ fav: FavoriteItem) -> Bool {
        if let mime = fav.mimeType, mime.hasPrefix("image/") { return true }
        let ext = (fav.name as NSString).pathExtension.lowercased()
        return imageExtensions.contains(ext)
    }

    /// Image classification for a folder-listing entry by mime first,
    /// extension fallback (rclone often reports application/octet-stream).
    static func isImagePath(_ path: String, mimeType: String?) -> Bool {
        if let mime = mimeType, mime.hasPrefix("image/") { return true }
        let ext = (path as NSString).pathExtension.lowercased()
        return imageExtensions.contains(ext)
    }

    /// Re-encode a cached thumbnail image to a downscaled JPEG via ImageIO
    /// (cross-platform, no UIKit/AppKit jpegData split).
    private static func jpegData(from image: PlatformImage, maxPixel: CGFloat) -> Data? {
        guard let cg = cgImage(from: image) else { return nil }
        return jpegData(from: cg, maxPixel: maxPixel)
    }

    /// Downscale a CGImage and JPEG-encode it via ImageIO.
    private nonisolated static func jpegData(from cg: CGImage, maxPixel: CGFloat) -> Data? {
        let src = downscale(cg, maxPixel: maxPixel)
        let out = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(
            out, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(dest, src, [kCGImageDestinationLossyCompressionQuality: 0.8] as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { return nil }
        return out as Data
    }

    private static func cgImage(from image: PlatformImage) -> CGImage? {
        #if canImport(UIKit)
        return image.cgImage
        #elseif canImport(AppKit)
        var rect = CGRect(origin: .zero, size: image.size)
        return image.cgImage(forProposedRect: &rect, context: nil, hints: nil)
        #else
        return nil
        #endif
    }

    private nonisolated static func downscale(_ cg: CGImage, maxPixel: CGFloat) -> CGImage {
        let w = CGFloat(cg.width), h = CGFloat(cg.height)
        let longest = max(w, h)
        guard longest > maxPixel else { return cg }
        let scale = maxPixel / longest
        let nw = Int(w * scale), nh = Int(h * scale)
        guard let ctx = CGContext(
            data: nil, width: nw, height: nh, bitsPerComponent: 8, bytesPerRow: 0,
            space: cg.colorSpace ?? CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return cg }
        ctx.interpolationQuality = .high
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: nw, height: nh))
        return ctx.makeImage() ?? cg
    }
}
