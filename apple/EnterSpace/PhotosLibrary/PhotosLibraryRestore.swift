//
//  PhotosLibraryRestore.swift
//  Enter Space
//
//  "Restore to Photos": rebuild Apple Photos assets from a backup.
//
//  For each selected item the restorer
//    1. RESOLVES the asset's files on the remote — still + Live motion, RAW +
//       JPEG, rendered edit + adjustment data — from the format-2 sidecar
//       manifest, or by Photos Backup / Apple export naming when there is no
//       manifest (PhotosAssetBundleResolver),
//    2. SKIPS it when Photos already has it, cheapest check first: this
//       device's restore ledger, the sidecar's localIdentifier, its iCloud
//       identifier, then capture date + size/filename. All of that happens
//       before a single byte of media is downloaded, so no work is wasted on
//       duplicates,
//    3. DOWNLOADS the files and creates ONE asset from them with
//       PHAssetCreationRequest (Live Photo, RAW+JPEG and edits become what
//       Photos itself would have),
//    4. puts it back in its ALBUMS, recreating folders and albums as needed,
//       and records it in the ledger.
//
//  PhotoKit restore works the same on iOS and macOS. Not built for tvOS.
//

#if !os(tvOS)

import Foundation
import CoreLocation
import ImageIO
import UniformTypeIdentifiers
@preconcurrency import Photos
#if os(iOS)
import UIKit
#endif

// MARK: - Plan

/// One selected item, resolved and checked against the Photos library.
nonisolated struct PhotosRestoreCandidate: Identifiable, Sendable {
    enum Status: Sendable, Equatable {
        case ready
        /// Already in Photos (the reason says how we know).
        case alreadyInLibrary(String)
        /// The files couldn't be found or read.
        case unavailable(String)
    }

    let id: String
    let item: MediaIndexItem
    var bundle: PhotosAssetBundle
    var sidecar: PhotosBackupSidecar?
    var status: Status

    var isLivePhoto: Bool { bundle.isLivePhoto }
    var hasRAW: Bool { bundle.hasRAW }
    var hasEdits: Bool { bundle.hasEdits }
}

nonisolated struct PhotosRestorePlan: Sendable {
    var candidates: [PhotosRestoreCandidate] = []

    var ready: [PhotosRestoreCandidate] { candidates.filter { $0.status == .ready } }
    var alreadyInLibrary: Int {
        candidates.filter { if case .alreadyInLibrary = $0.status { return true } else { return false } }.count
    }
    var unavailable: [PhotosRestoreCandidate] {
        candidates.filter { if case .unavailable = $0.status { return true } else { return false } }
    }
    var liveCount: Int { ready.filter(\.isLivePhoto).count }
    var rawCount: Int { ready.filter(\.hasRAW).count }
    var editedCount: Int { ready.filter(\.hasEdits).count }
    var hasAlbums: Bool {
        ready.contains { !($0.sidecar?.albumPaths.isEmpty ?? true) || !($0.sidecar?.albums.isEmpty ?? true) }
    }
    var totalBytes: Int64 { ready.reduce(0) { $0 + $1.bundle.totalSize } }
}

nonisolated struct PhotosRestoreOptions: Sendable {
    var includeEdits = true
    var restoreAlbums = true
}

nonisolated struct PhotosRestoreSummary: Sendable {
    var restored = 0
    var skippedDuplicates = 0
    var failed: [(name: String, reason: String)] = []
    /// Restored, but not completely (e.g. a Live Photo that came back as a still).
    var warnings: [(name: String, reason: String)] = []
}

// MARK: - Source

/// One entry of a folder listing on the restore source.
nonisolated struct PhotosRestoreSourceEntry: Sendable {
    var path: String
    var name: String
    var size: Int64
    var isDirectory: Bool
}

/// Where backed-up files are read from. Production reads the remote through
/// rclone; tests read a local folder laid out the same way.
nonisolated protocol PhotosRestoreSource: Sendable {
    func list(remote: String, path: String) async throws -> [PhotosRestoreSourceEntry]
    /// `offlineItemID` names an index item whose bytes may already be in the
    /// on-device offline store.
    func download(remote: String, path: String, to destination: URL, offlineItemID: String?) async throws
}

/// Reads through rclone's RC server — the same concurrent HTTP path the
/// library scanner and the photo viewer use.
///
/// NOT `DirectRcloneInterface`: its downloads run on ONE serial operations
/// queue, so a restore's sidecar and file downloads queued behind whatever
/// rclone was already doing (a scan's reads, a sync, thumbnails) and the
/// sheet sat on "Checking what's already in your Photos library…" for
/// minutes. The RC server serves these concurrently.
nonisolated struct RclonePhotosRestoreSource: PhotosRestoreSource {
    func list(remote: String, path: String) async throws -> [PhotosRestoreSourceEntry] {
        // Cheap when it's already up; restore can be the first thing to need it.
        guard await Rclone.getInstance().ensureServerRunning() else { throw URLError(.cannotConnectToHost) }
        let clean = path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        struct ListResp: Decodable { let list: [Item]? }
        struct Item: Decodable {
            let path: String
            let name: String
            let size: Int64
            let isDir: Bool
            enum CodingKeys: String, CodingKey {
                case path = "Path", name = "Name", size = "Size", isDir = "IsDir"
            }
        }
        let body = try JSONSerialization.data(withJSONObject: [
            "fs": "\(remote):",
            "remote": clean,
            "opt": ["recurse": false, "noModTime": true, "noMimeType": true],
        ] as [String: Any])
        let response: ListResp? = try await withCheckedThrowingContinuation { continuation in
            Task { @MainActor in
                Rclone.getInstance().request(queryString: "operations/list", jsonData: body,
                                             timeout: 120, decodeAs: ListResp.self) { decoded, error in
                    if let error { continuation.resume(throwing: error) } else { continuation.resume(returning: decoded) }
                }
            }
        }
        return (response?.list ?? []).map { item in
            // Alias backends return paths that already include the listing
            // root (same rule as RcloneMediaSourceListing).
            let full = clean.isEmpty || item.path == clean || item.path.hasPrefix(clean + "/")
                ? item.path : "\(clean)/\(item.path)"
            return PhotosRestoreSourceEntry(path: full, name: item.name, size: item.size, isDirectory: item.isDir)
        }
    }

    func download(remote: String, path: String, to destination: URL, offlineItemID: String?) async throws {
        // Offline-first, like Share: no network round-trip for bytes that are
        // already on the device.
        if let offlineItemID {
            let store = PhotosOfflineMedia.manager.store
            if await store.isStored(offlineItemID) {
                try? await store.export(offlineItemID, to: destination)
                if FileManager.default.fileExists(atPath: destination.path) { return }
            }
        }
        let (port, password) = await MainActor.run {
            (Rclone.getInstance().httpsPort, Rclone.getInstance().sharedPassword)
        }
        let clean = path.hasPrefix("/") ? String(path.dropFirst()) : path
        var components = URLComponents()
        components.scheme = "https"
        components.host = "127.0.0.1"
        components.port = Int(port)
        components.percentEncodedPath = "/%5B\(remote.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? remote):%5D/"
            + (clean.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? clean)
        guard let url = components.url else { throw URLError(.badURL) }
        guard !password.isEmpty, let credentials = "\(defaultUser):\(password)".data(using: .utf8) else {
            throw URLError(.userAuthenticationRequired)
        }
        var request = URLRequest(url: url)
        request.timeoutInterval = 120
        request.setValue("Basic \(credentials.base64EncodedString())", forHTTPHeaderField: "Authorization")
        // Streamed to disk: a Live Photo's movie or a RAW never sits in memory.
        let (temporary, response) = try await CertificateTrustHelper.sharedTrustingSession.download(for: request)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
            try? FileManager.default.removeItem(at: temporary)
            throw URLError(.badServerResponse)
        }
        try? FileManager.default.removeItem(at: destination)
        try FileManager.default.moveItem(at: temporary, to: destination)
    }
}

/// A backup laid out in a local folder (paths are relative to `root`; the
/// remote name is ignored).
nonisolated struct LocalFolderPhotosRestoreSource: PhotosRestoreSource {
    let root: URL

    func list(remote: String, path: String) async throws -> [PhotosRestoreSourceEntry] {
        let folder = path.isEmpty ? root : root.appendingPathComponent(path)
        let urls = try FileManager.default.contentsOfDirectory(
            at: folder, includingPropertiesForKeys: [.fileSizeKey, .isDirectoryKey])
        return urls.map { url in
            let values = try? url.resourceValues(forKeys: [.fileSizeKey, .isDirectoryKey])
            let name = url.lastPathComponent
            return PhotosRestoreSourceEntry(path: path.isEmpty ? name : "\(path)/\(name)", name: name,
                                            size: Int64(values?.fileSize ?? 0),
                                            isDirectory: values?.isDirectory ?? false)
        }
    }

    func download(remote: String, path: String, to destination: URL, offlineItemID: String?) async throws {
        try FileManager.default.copyItem(at: root.appendingPathComponent(path), to: destination)
    }
}

// MARK: - Folder listings

/// Folder listings for one restore pass, shared by the items being prepared
/// in parallel: a folder is listed once even when several of its items ask
/// at the same moment. nil = the listing failed.
actor PhotosRestoreFolderCache {
    private let source: any PhotosRestoreSource
    private var listings: [String: Task<[PhotosRestoreSourceEntry]?, Never>] = [:]

    init(source: any PhotosRestoreSource) {
        self.source = source
    }

    func listing(remote: String, path: String) async -> [PhotosRestoreSourceEntry]? {
        let key = remote + "|" + path
        if let inFlight = listings[key] { return await inFlight.value }
        let source = self.source
        let task = Task { try? await source.list(remote: remote, path: path) }
        listings[key] = task
        return await task.value
    }
}

// MARK: - Ledger

/// What this device has restored: backup file → the Photos asset it became.
///
/// The first dedupe check, and the only one that works for media that never
/// came from Photos (no sidecar, no identifiers). Lives in Application
/// Support, per device: a localIdentifier means nothing on another device.
actor PhotosRestoreLedger {
    static let shared = PhotosRestoreLedger(fileURL: FileManager.default
        .urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("PhotosRestoreLedger.json"))

    private var entries: [String: String] = [:]
    private var loaded = false
    private let fileURL: URL

    init(fileURL: URL) {
        self.fileURL = fileURL
    }

    static func key(remote: String, path: String) -> String { "\(remote)|\(path)" }

    func localIdentifier(for key: String) -> String? {
        loadIfNeeded()
        return entries[key]
    }

    func record(_ localIdentifier: String, for keys: [String]) {
        loadIfNeeded()
        for key in keys { entries[key] = localIdentifier }
        save()
    }

    private func loadIfNeeded() {
        guard !loaded else { return }
        loaded = true
        if let data = try? Data(contentsOf: fileURL),
           let decoded = try? JSONDecoder().decode([String: String].self, from: data) {
            entries = decoded
        }
    }

    private func save() {
        try? FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(),
                                                 withIntermediateDirectories: true)
        if let data = try? JSONEncoder().encode(entries) {
            try? data.write(to: fileURL, options: .atomic)
        }
    }
}

// MARK: - PhotoKit queue

/// PhotoKit fetches crash (NSXPCStore `_flattenPlist`) when they hop between
/// cooperative-pool threads; every fetch here runs on one serial queue, the
/// same discipline PhotosBackupManager uses.
private let photosRestoreQueue = DispatchQueue(label: "com.enterspace.photosRestore", qos: .userInitiated)

private nonisolated func onPhotosQueue<T: Sendable>(_ work: @escaping @Sendable () -> T) async -> T {
    await withCheckedContinuation { continuation in
        photosRestoreQueue.async { continuation.resume(returning: work()) }
    }
}

/// Reference box for values produced inside a `performChanges` block.
private nonisolated final class PhotoKitBox<T>: @unchecked Sendable {
    var value: T?
}

// MARK: - Keep awake

/// Holds the device awake while a restore is checking or restoring.
///
/// On iPhone the screen auto-locked partway through a check, the app was
/// suspended, and the work was lost. While a pass runs: the idle timer is
/// off (the screen stays on, like a video playing), and a background-task
/// assertion buys time to finish the current item if the user locks the
/// phone anyway. On the Mac, idle sleep is held off for the same span.
@MainActor
final class PhotosRestoreKeepAwake {
    private var held = false
    #if os(iOS)
    private var idleTimerWasDisabled = false
    private var backgroundTask: UIBackgroundTaskIdentifier = .invalid
    #elseif os(macOS)
    private var activity: NSObjectProtocol?
    #endif

    func hold() {
        guard !held else { return }
        held = true
        #if os(iOS)
        idleTimerWasDisabled = UIApplication.shared.isIdleTimerDisabled
        UIApplication.shared.isIdleTimerDisabled = true
        backgroundTask = UIApplication.shared.beginBackgroundTask(withName: "Restore to Photos") { [weak self] in
            self?.endBackgroundTask()
        }
        #elseif os(macOS)
        activity = ProcessInfo.processInfo.beginActivity(
            options: [.userInitiated, .idleSystemSleepDisabled], reason: "Restore to Photos")
        #endif
    }

    func release() {
        guard held else { return }
        held = false
        #if os(iOS)
        UIApplication.shared.isIdleTimerDisabled = idleTimerWasDisabled
        endBackgroundTask()
        #elseif os(macOS)
        if let activity { ProcessInfo.processInfo.endActivity(activity) }
        activity = nil
        #endif
    }

    #if os(iOS)
    private func endBackgroundTask() {
        guard backgroundTask != .invalid else { return }
        UIApplication.shared.endBackgroundTask(backgroundTask)
        backgroundTask = .invalid
    }
    #endif
}

// MARK: - Restorer

@MainActor
final class PhotosLibraryRestorer: ObservableObject {

    enum Phase: Equatable {
        case idle
        case preparing(done: Int, total: Int)
        case planned
        case restoring(done: Int, total: Int)
        case finished
        case failed(String)
    }

    @Published private(set) var phase: Phase = .idle {
        didSet {
            switch phase {
            case .preparing, .restoring: keepAwake.hold()
            case .idle, .planned, .finished, .failed: keepAwake.release()
            }
        }
    }
    private let keepAwake = PhotosRestoreKeepAwake()
    @Published private(set) var plan = PhotosRestorePlan()
    @Published private(set) var summary = PhotosRestoreSummary()
    /// Name of the item currently being worked on.
    @Published private(set) var currentName = ""
    /// The library is in "Selected Photos" mode: dedupe can only see what the
    /// user shared with us, so duplicates are possible.
    @Published private(set) var limitedAccess = false

    private var task: Task<Void, Never>?
    private let source: any PhotosRestoreSource
    private let ledger: PhotosRestoreLedger

    init(source: any PhotosRestoreSource = RclonePhotosRestoreSource(),
         ledger: PhotosRestoreLedger = .shared) {
        self.source = source
        self.ledger = ledger
    }

    /// Resolves when the current prepare/restore pass finishes (tests).
    func waitUntilIdle() async {
        await task?.value
    }

    // MARK: Preparing

    func prepare(_ items: [MediaIndexItem]) {
        task?.cancel()
        summary = PhotosRestoreSummary()
        plan = PhotosRestorePlan()
        phase = .preparing(done: 0, total: items.count)
        task = Task { [weak self] in
            guard let self else { return }
            let status = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
            guard status == .authorized || status == .limited else {
                self.phase = .failed(String(localized: "Enter Space needs access to your Photos library to restore. You can allow it in Settings › Privacy & Security › Photos."))
                return
            }
            self.limitedAccess = status == .limited
            await self.buildPlan(items)
        }
    }

    /// How many items are prepared at once. Preparing is mostly waiting on
    /// the remote (a folder listing, a sidecar download), so a handful in
    /// flight hides that latency without flooding the RC server.
    private static let preparationConcurrency = 6

    private func buildPlan(_ items: [MediaIndexItem]) async {
        let folders = PhotosRestoreFolderCache(source: source)
        var prepared = [PhotosRestoreCandidate?](repeating: nil, count: items.count)
        var finished = 0

        await withTaskGroup(of: (Int, PhotosRestoreCandidate).self) { group in
            var next = 0
            func enqueue() {
                guard next < items.count else { return }
                let index = next
                let item = items[index]
                next += 1
                group.addTask { (index, await self.prepareCandidate(item, folders: folders)) }
            }
            for _ in 0..<Self.preparationConcurrency { enqueue() }
            while let (index, candidate) = await group.next() {
                if Task.isCancelled {
                    group.cancelAll()
                    return
                }
                prepared[index] = candidate
                finished += 1
                phase = .preparing(done: finished, total: items.count)
                currentName = items[index].name
                enqueue()
            }
        }
        if Task.isCancelled { return }

        // Two selected rows for one asset (a legacy RAW tile and its JPEG)
        // restore once.
        var seenPrimaries = Set<String>()
        let candidates = prepared.compactMap { $0 }.filter {
            seenPrimaries.insert($0.item.remote + "|" + $0.bundle.primary.path).inserted
        }
        currentName = ""
        plan = PhotosRestorePlan(candidates: candidates)
        phase = .planned
    }

    /// Resolve and check one item, cheapest first.
    ///
    /// LOCAL BEFORE REMOTE. The index already knows the item's capture moment,
    /// size and name, and Photos can answer "do you have this?" from those in
    /// milliseconds. Only an item that isn't plainly there costs remote round
    /// trips (a folder listing, the edits folder, the sidecar) — so restoring
    /// a selection that's mostly already in Photos no longer waits on the
    /// remote for every item.
    private func prepareCandidate(_ item: MediaIndexItem,
                                  folders: PhotosRestoreFolderCache) async -> PhotosRestoreCandidate {
        let indexed = PhotosAssetBundle(primary: PhotosAssetComponent(
            role: item.kind == .video ? .video : .photo, path: item.path, size: item.size))
        var started = Date()
        let localReason = await existingAssetReasonFromIndex(for: item)
        Self.logStage("local library check", item: item, since: started)
        if let reason = localReason {
            return PhotosRestoreCandidate(id: item.id, item: item, bundle: indexed, sidecar: nil,
                                          status: .alreadyInLibrary(reason))
        }

        let folder = (item.path as NSString).deletingLastPathComponent
        // The sidecar's path follows from the item's own, so fetch it WHILE
        // the folder lists rather than after: one round trip instead of two.
        let guessedSidecarPath = (item.path as NSString).deletingPathExtension + ".json"
        async let guessedSidecar = downloadSidecar(remote: item.remote, path: guessedSidecarPath)
        started = Date()
        let folderListing = await folders.listing(remote: item.remote, path: folder)
        Self.logStage("folder listing", item: item, since: started)
        guard let siblings = folderListing, !siblings.isEmpty else {
            return PhotosRestoreCandidate(id: item.id, item: item, bundle: indexed, sidecar: nil,
                                          status: .unavailable(String(localized: "Couldn't read the folder on the remote.")))
        }
        let listing = siblings.filter { !$0.isDirectory }
            .map { PhotosAssetBundleResolver.ListingFile(path: $0.path, size: $0.size) }

        // The asset's stem — via a first resolve, since the indexed path may
        // be a legacy RAW or "IMG_E" row whose stem isn't the asset's.
        let first = PhotosAssetBundleResolver.resolve(primaryPath: item.path, siblings: listing)
        let stem = (first.primary.name as NSString).deletingPathExtension

        // Edits folder ("<stem> Edits/") and sidecar, side by side.
        let editsName = PhotosAssetBundleResolver.editsFolderName(forStem: stem)
        let editsDir = siblings.first {
            $0.isDirectory && $0.name.caseInsensitiveCompare(editsName) == .orderedSame
        }
        async let editsListing: [PhotosRestoreSourceEntry]? = editsDir == nil
            ? nil : folders.listing(remote: item.remote, path: editsDir!.path)
        // Already fetched above unless the asset's stem differs from the
        // indexed file's (a legacy RAW or IMG_E row).
        let prefetched = await guessedSidecar
        async let sidecarDownload: PhotosBackupSidecar? = first.sidecarPath == nil ? nil
            : (first.sidecarPath == guessedSidecarPath ? prefetched
               : downloadSidecar(remote: item.remote, path: first.sidecarPath!))
        started = Date()
        let editsFiles = (await editsListing ?? []).filter { !$0.isDirectory }
            .map { PhotosAssetBundleResolver.ListingFile(path: $0.path, size: $0.size) }
        let sidecar = await sidecarDownload
        Self.logStage("edits folder + sidecar", item: item, since: started)

        let bundle = PhotosAssetBundleResolver.resolve(
            primaryPath: item.path, siblings: listing, editsFolderFiles: editsFiles, sidecar: sidecar)
        var candidate = PhotosRestoreCandidate(id: item.id, item: item, bundle: bundle, sidecar: sidecar,
                                               status: .ready)
        if !listing.contains(where: { $0.path == bundle.primary.path }) {
            candidate.status = .unavailable(String(localized: "The file is no longer on the remote."))
        } else {
            started = Date()
            let reason = await existingAssetReason(for: candidate)
            Self.logStage("library check", item: item, since: started)
            if let reason { candidate.status = .alreadyInLibrary(reason) }
        }
        return candidate
    }

    /// The no-network checks: this device's restore ledger, then the index's
    /// own capture moment + name (+ size) against the library.
    private func existingAssetReasonFromIndex(for item: MediaIndexItem) async -> String? {
        if let restored = await ledger.localIdentifier(for: PhotosRestoreLedger.key(remote: item.remote, path: item.path)),
           await Self.assetExists(restored) {
            return String(localized: "Restored earlier")
        }
        guard let date = item.captureDate else { return nil }
        if await Self.matchingAssetExists(date: date, isVideo: item.kind == .video,
                                          width: item.width, height: item.height, filename: item.name) {
            return String(localized: "A matching photo is in your library")
        }
        return nil
    }

    private func list(remote: String, path: String) async throws -> [PhotosRestoreSourceEntry] {
        try await source.list(remote: remote, path: path)
    }

    private func downloadSidecar(remote: String, path: String) async -> PhotosBackupSidecar? {
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("restore-sidecar-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: tmp) }
        do {
            try await source.download(remote: remote, path: path, to: tmp, offlineItemID: nil)
        } catch {
            return nil
        }
        return (try? Data(contentsOf: tmp)).flatMap(PhotosBackupSidecar.parse)
    }

    // MARK: Dedupe

    /// Why Photos already has this asset, or nil. Cheapest evidence first.
    private func existingAssetReason(for candidate: PhotosRestoreCandidate) async -> String? {
        let item = candidate.item
        let ledgerKey = PhotosRestoreLedger.key(remote: item.remote, path: candidate.bundle.primary.path)
        if let restored = await ledger.localIdentifier(for: ledgerKey),
           await Self.assetExists(restored) {
            return String(localized: "Restored earlier")
        }
        if let local = candidate.sidecar?.localIdentifier, await Self.assetExists(local) {
            return String(localized: "Still in your library")
        }
        if let date = candidate.sidecar?.creationDate ?? item.captureDate {
            let isVideo = candidate.bundle.primary.role == .video
            let width = candidate.sidecar?.pixelWidth ?? item.width
            let height = candidate.sidecar?.pixelHeight ?? item.height
            let filename = candidate.sidecar?.originalFilename ?? candidate.bundle.primary.name
            if await Self.matchingAssetExists(date: date, isVideo: isVideo, width: width, height: height,
                                              filename: filename) {
                return String(localized: "A matching photo is in your library")
            }
        }
        // LAST: mapping an iCloud identifier asks Photos' cloud layer and can
        // take many seconds on a large iCloud library — only worth it when the
        // instant checks above found nothing.
        if let cloud = candidate.sidecar?.cloudIdentifier {
            let started = Date()
            let mapped = await Self.localIdentifier(forCloud: cloud)
            Self.logStage("iCloud identifier mapping", item: item, since: started)
            if let mapped, await Self.assetExists(mapped) {
                return String(localized: "In your iCloud Photos library")
            }
        }
        return nil
    }

    /// One line per slow stage in EnterSpace.log, so a slow check can be
    /// traced to its cause from a device log instead of guessed at.
    nonisolated private static func logStage(_ stage: String, item: MediaIndexItem, since started: Date) {
        let ms = Int(Date().timeIntervalSince(started) * 1000)
        if ms >= 250 { print("[PhotosRestore] \(stage) took \(ms) ms for \(item.name)") }
    }

    nonisolated private static func assetExists(_ localIdentifier: String) async -> Bool {
        await onPhotosQueue {
            PHAsset.fetchAssets(withLocalIdentifiers: [localIdentifier], options: nil).count > 0
        }
    }

    nonisolated private static func localIdentifier(forCloud cloud: String) async -> String? {
        await onPhotosQueue {
            let identifier = PHCloudIdentifier(stringValue: cloud)
            let mappings = PHPhotoLibrary.shared().localIdentifierMappings(for: [identifier])
            if case .success(let local) = mappings[identifier] { return local }
            return nil
        }
    }

    /// Same capture moment (±1 s) and media type, plus matching pixel size or
    /// original filename. Both are needed: burst frames share a second, and
    /// different cameras reuse names.
    nonisolated static func matchingAssetExists(date: Date, isVideo: Bool, width: Int?, height: Int?,
                                                        filename: String) async -> Bool {
        await onPhotosQueue {
            let options = PHFetchOptions()
            options.predicate = NSPredicate(
                format: "creationDate >= %@ AND creationDate <= %@ AND mediaType == %d",
                date.addingTimeInterval(-1) as NSDate, date.addingTimeInterval(1) as NSDate,
                (isVideo ? PHAssetMediaType.video : PHAssetMediaType.image).rawValue)
            options.includeHiddenAssets = true
            let result = PHAsset.fetchAssets(with: options)
            var found = false
            result.enumerateObjects { asset, _, stop in
                let sizeMatches: Bool
                if let width, let height, width > 0, height > 0 {
                    sizeMatches = (asset.pixelWidth == width && asset.pixelHeight == height)
                        || (asset.pixelWidth == height && asset.pixelHeight == width)
                } else {
                    sizeMatches = false
                }
                let nameMatches = PHAssetResource.assetResources(for: asset).contains {
                    $0.originalFilename.caseInsensitiveCompare(filename) == .orderedSame
                }
                // Name is required (burst frames share a second and a size
                // but never a name); size confirms it when it's known.
                let sizeKnown = width != nil && height != nil
                if nameMatches && (sizeMatches || !sizeKnown) {
                    found = true
                    stop.pointee = true
                }
            }
            return found
        }
    }

    // MARK: Restoring

    func restore(options: PhotosRestoreOptions) {
        let ready = plan.ready
        guard !ready.isEmpty else { return }
        task?.cancel()
        summary = PhotosRestoreSummary()
        summary.skippedDuplicates = plan.alreadyInLibrary
        phase = .restoring(done: 0, total: ready.count)
        task = Task { [weak self] in
            guard let self else { return }
            let albums = PhotosAlbumRebuilder()
            let smartTitles = await onPhotosQueue { PhotosAlbumRebuilder.formatOneSmartAlbumTitles() }
            for (index, candidate) in ready.enumerated() {
                if Task.isCancelled { break }
                self.phase = .restoring(done: index, total: ready.count)
                self.currentName = candidate.bundle.primary.name
                await self.restoreOne(candidate, options: options, albums: albums, smartTitles: smartTitles)
            }
            if options.restoreAlbums {
                self.currentName = String(localized: "Adding to albums…")
                if let failure = await albums.commit() {
                    self.summary.warnings.append((String(localized: "Albums"), failure))
                }
            }
            self.currentName = ""
            self.phase = .finished
        }
    }

    func cancel() {
        task?.cancel()
        switch phase {
        case .restoring: phase = .finished
        case .preparing: phase = .idle
        default: break
        }
    }

    private func restoreOne(_ candidate: PhotosRestoreCandidate, options: PhotosRestoreOptions,
                            albums: PhotosAlbumRebuilder, smartTitles: Set<String>) async {
        let name = candidate.bundle.primary.name
        let workDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("photos-restore-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: workDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: workDir) }

        // Download every component (in parallel; they're independent files).
        let components = candidate.bundle.allComponents.filter { options.includeEdits || !$0.role.isEditComponent }
        var files: [PhotosAssetRole: URL] = [:]
        await withTaskGroup(of: (PhotosAssetRole, URL?).self) { group in
            for (index, component) in components.enumerated() {
                let destination = workDir.appendingPathComponent("\(index)-\(component.name)")
                let remote = candidate.item.remote
                let itemID = candidate.item.id
                // The offline store holds the INDEXED file's bytes — which is
                // the primary only when the selected row is the primary (a
                // legacy RAW or IMG_E row resolves to a different file).
                let isPrimary = component.path == candidate.item.path
                let source = self.source
                group.addTask {
                    do {
                        try await source.download(remote: remote, path: component.path, to: destination,
                                                  offlineItemID: isPrimary ? itemID : nil)
                    } catch {
                        return (component.role, nil)
                    }
                    let ok = FileManager.default.fileExists(atPath: destination.path)
                    return (component.role, ok ? destination : nil)
                }
            }
            for await (role, url) in group {
                if let url { files[role] = url }
            }
        }
        guard files[candidate.bundle.primary.role] != nil else {
            summary.failed.append((name, String(localized: "Couldn't download it from the remote.")))
            return
        }

        let creation = await PhotosAssetCreator.create(
            files: files, primaryRole: candidate.bundle.primary.role,
            sidecar: candidate.sidecar, fallbackDate: candidate.item.captureDate,
            fallbackLocation: candidate.item.latitude.flatMap { lat in
                candidate.item.longitude.map { CLLocation(latitude: lat, longitude: $0) }
            },
            fallbackFavorite: candidate.item.favorite,
            originalFilename: candidate.sidecar?.originalFilename ?? name)

        switch creation {
        case .failure(let reason):
            summary.failed.append((name, reason))
        case .success(let localIdentifier, let warnings):
            summary.restored += 1
            for warning in warnings { summary.warnings.append((name, warning)) }
            var keys = [PhotosRestoreLedger.key(remote: candidate.item.remote, path: candidate.bundle.primary.path)]
            if candidate.item.path != candidate.bundle.primary.path {
                keys.append(PhotosRestoreLedger.key(remote: candidate.item.remote, path: candidate.item.path))
            }
            await ledger.record(localIdentifier, for: keys)
            if options.restoreAlbums, let sidecar = candidate.sidecar {
                await albums.add(localIdentifier, to: PhotosAlbumRebuilder.albumPaths(from: sidecar,
                                                                                       smartTitles: smartTitles))
            }
        }
    }

}

// MARK: - Asset creation

nonisolated enum PhotosAssetCreation: Sendable {
    case success(localIdentifier: String, warnings: [String])
    case failure(String)
}

/// Builds one Photos asset from downloaded files.
nonisolated enum PhotosAssetCreator {

    static func create(files: [PhotosAssetRole: URL], primaryRole: PhotosAssetRole,
                       sidecar: PhotosBackupSidecar?, fallbackDate: Date?,
                       fallbackLocation: CLLocation?, fallbackFavorite: Bool,
                       originalFilename: String) async -> PhotosAssetCreation {
        var warnings: [String] = []
        var files = files
        let editRoles: [PhotosAssetRole] = [.adjustmentData, .fullSizePhoto, .fullSizeVideo, .fullSizePairedVideo]

        // An edited Live Photo only stays Live in Photos with its rendered
        // motion. Backups made before 7.1 never saved that, so applying the
        // still render alone would turn the Live Photo into a still. Keep it
        // Live and restore the original instead — and say so.
        if files[.pairedVideo] != nil, files[.fullSizePhoto] != nil, files[.fullSizePairedVideo] == nil {
            for role in editRoles { files[role] = nil }
            warnings.append(String(localized: "Its edit wasn't restored because the backup doesn't have the edited motion; the original Live Photo was restored instead."))
        }

        let hasEdit = files[.adjustmentData] != nil
            && (files[.fullSizePhoto] != nil || files[.fullSizeVideo] != nil)

        // Edits ride in the creation request when PhotoKit accepts that
        // resource combination; otherwise they're applied right after.
        var creationRoles: [PhotosAssetRole] = files.keys.filter { !editRoles.contains($0) }
        if hasEdit {
            let withEdits = files.keys.filter { $0 != .fullSizePairedVideo || files[.pairedVideo] != nil }
            if PHAssetCreationRequest.supportsAssetResourceTypes(withEdits.map { NSNumber(value: resourceType($0).rawValue) }) {
                creationRoles = withEdits
            }
        }

        // Attempts, best first. A Live Photo whose halves don't share a
        // pairing identifier, or a RAW PhotoKit won't take, fails the whole
        // request — so retry without the part that can't go in, and say so.
        var attempts: [[PhotosAssetRole]] = [creationRoles]
        if creationRoles.contains(where: editRoles.contains) {
            attempts.append(creationRoles.filter { !editRoles.contains($0) })
        }
        let core = [primaryRole] + (files[.pairedVideo] != nil ? [.pairedVideo] : [])
        attempts.append(core)
        attempts.append([primaryRole])
        var tried = Set<[PhotosAssetRole]>()
        attempts = attempts.filter { tried.insert($0.sorted { $0.rawValue < $1.rawValue }).inserted }

        var lastError = ""
        for roles in attempts {
            switch await createAsset(files: files, roles: roles, sidecar: sidecar,
                                     fallbackDate: fallbackDate, fallbackLocation: fallbackLocation,
                                     fallbackFavorite: fallbackFavorite, originalFilename: originalFilename) {
            case .failure(let message):
                lastError = message
            case .success(let localIdentifier, _):
                if files[.pairedVideo] != nil, !roles.contains(.pairedVideo) {
                    warnings.append(String(localized: "Its Live Photo motion couldn't be paired, so it was restored as a still."))
                }
                if files[.alternatePhoto] != nil, !roles.contains(.alternatePhoto) {
                    warnings.append(String(localized: "Its RAW couldn't be added, so only the JPEG was restored."))
                }
                if hasEdit, !roles.contains(.adjustmentData) {
                    if let failure = await applyEdit(to: localIdentifier, files: files) {
                        warnings.append(failure)
                    }
                }
                return .success(localIdentifier: localIdentifier, warnings: warnings)
            }
        }
        return .failure(lastError.isEmpty ? String(localized: "Photos didn't accept it.") : lastError)
    }

    private static func resourceType(_ role: PhotosAssetRole) -> PHAssetResourceType {
        switch role {
        case .photo: return .photo
        case .video: return .video
        case .pairedVideo: return .pairedVideo
        case .alternatePhoto: return .alternatePhoto
        case .fullSizePhoto: return .fullSizePhoto
        case .fullSizeVideo: return .fullSizeVideo
        case .fullSizePairedVideo: return .fullSizePairedVideo
        case .adjustmentData: return .adjustmentData
        }
    }

    private static func createAsset(files: [PhotosAssetRole: URL], roles: [PhotosAssetRole],
                                    sidecar: PhotosBackupSidecar?, fallbackDate: Date?,
                                    fallbackLocation: CLLocation?, fallbackFavorite: Bool,
                                    originalFilename: String) async -> PhotosAssetCreation {
        let ordered = PhotosAssetRole.allCases.filter { roles.contains($0) }
        let placeholder = PhotoKitBox<String>()
        let creationDate = sidecar?.creationDate ?? fallbackDate
        let location: CLLocation? = {
            if let lat = sidecar?.latitude, let lon = sidecar?.longitude {
                return CLLocation(coordinate: CLLocationCoordinate2D(latitude: lat, longitude: lon),
                                  altitude: sidecar?.altitude ?? 0, horizontalAccuracy: 0,
                                  verticalAccuracy: sidecar?.altitude == nil ? -1 : 0,
                                  timestamp: creationDate ?? Date())
            }
            return fallbackLocation
        }()
        let favorite = sidecar?.isFavorite ?? fallbackFavorite
        let hidden = sidecar?.isHidden ?? false
        let resourceNames: [PhotosAssetRole: String] = Dictionary(uniqueKeysWithValues: ordered.compactMap { role in
            guard let url = files[role] else { return nil }
            // Downloads are named "<n>-<name>"; hand Photos the real name.
            let name = sidecar?.resources.first { $0.role == role }?.originalFilename
                ?? (role == .photo || role == .video ? originalFilename : nil)
                ?? String(url.lastPathComponent.drop { $0 != "-" }.dropFirst())
            return (role, name)
        })
        do {
            try await PHPhotoLibrary.shared().performChanges {
                let request = PHAssetCreationRequest.forAsset()
                for role in ordered {
                    guard let url = files[role] else { continue }
                    let options = PHAssetResourceCreationOptions()
                    options.originalFilename = resourceNames[role]
                    request.addResource(with: resourceType(role), fileURL: url, options: options)
                }
                if let creationDate { request.creationDate = creationDate }
                if let location { request.location = location }
                request.isFavorite = favorite
                request.isHidden = hidden
                placeholder.value = request.placeholderForCreatedAsset?.localIdentifier
            }
        } catch {
            return .failure(error.localizedDescription)
        }
        guard let localIdentifier = placeholder.value else {
            return .failure(String(localized: "Photos didn't return the new item."))
        }
        return .success(localIdentifier: localIdentifier, warnings: [])
    }

    /// Apply a backed-up edit to an asset that was created without it: the
    /// adjustment envelope plus the rendered result, as a content edit.
    private static func applyEdit(to localIdentifier: String, files: [PhotosAssetRole: URL]) async -> String? {
        let couldNot = String(localized: "Its edit couldn't be restored, so the original was restored without it.")
        guard let adjustmentsURL = files[.adjustmentData],
              let envelope = try? Data(contentsOf: adjustmentsURL),
              let plist = try? PropertyListSerialization.propertyList(from: envelope, format: nil) as? [String: Any],
              let formatIdentifier = plist["adjustmentFormatIdentifier"] as? String,
              let formatVersion = plist["adjustmentFormatVersion"] as? String
                ?? (plist["adjustmentFormatVersion"] as? NSNumber)?.stringValue,
              let adjustmentData = plist["adjustmentData"] as? Data,
              let render = files[.fullSizePhoto] ?? files[.fullSizeVideo] else {
            return couldNot
        }
        let asset: PHAsset? = await onPhotosQueue {
            PHAsset.fetchAssets(withLocalIdentifiers: [localIdentifier], options: nil).firstObject
        }
        guard let asset else { return couldNot }
        let input: PHContentEditingInput? = await withCheckedContinuation { continuation in
            let options = PHContentEditingInputRequestOptions()
            options.isNetworkAccessAllowed = true
            options.canHandleAdjustmentData = { _ in false }
            asset.requestContentEditingInput(with: options) { input, _ in
                continuation.resume(returning: input)
            }
        }
        guard let input else { return couldNot }
        let output = PHContentEditingOutput(contentEditingInput: input)
        output.adjustmentData = PHAdjustmentData(formatIdentifier: formatIdentifier,
                                                 formatVersion: formatVersion, data: adjustmentData)
        do {
            if asset.mediaType == .image {
                // The render must be in a type Photos accepts for this asset;
                // re-encode when the backup's render isn't one.
                let renderType = UTType(filenameExtension: render.pathExtension) ?? .jpeg
                if output.supportedRenderedContentTypes.contains(renderType) {
                    try FileManager.default.copyItem(at: render, to: try output.renderedContentURL(for: renderType))
                } else {
                    guard let source = CGImageSourceCreateWithURL(render as CFURL, nil),
                          let destination = CGImageDestinationCreateWithURL(
                              output.renderedContentURL as CFURL, UTType.jpeg.identifier as CFString, 1, nil) else {
                        return couldNot
                    }
                    CGImageDestinationAddImageFromSource(destination, source, 0, nil)
                    guard CGImageDestinationFinalize(destination) else { return couldNot }
                }
            } else {
                try FileManager.default.copyItem(at: render, to: output.renderedContentURL)
            }
            try await PHPhotoLibrary.shared().performChanges {
                PHAssetChangeRequest(for: asset).contentEditingOutput = output
            }
        } catch {
            return couldNot
        }
        return nil
    }
}

// MARK: - Albums

/// Recreates album folders and albums, and fills them at the end of a run
/// (one change per album rather than one per photo).
actor PhotosAlbumRebuilder {
    private var pending: [[String]: [String]] = [:]
    private var albums: [[String]: String] = [:]

    /// Albums to restore from a sidecar.
    ///
    /// Format 2 records user albums with their folders. Album names in the
    /// flat list that aren't covered by one (format 1, or added later in
    /// Enter Space's library) become top-level albums — except Photos' own
    /// smart albums, which format 1 listed too and which Photos maintains
    /// itself.
    static func albumPaths(from sidecar: PhotosBackupSidecar, smartTitles: Set<String>) -> [[String]] {
        var paths = sidecar.albumPaths
        let covered = Set(paths.compactMap { $0.last?.lowercased() })
        let managed = Set(sidecar.otherAlbums.map { $0.lowercased() })
        for title in sidecar.albums where !covered.contains(title.lowercased()) {
            // Format 2 says exactly which titles are Photos' own; format 1
            // can only be matched against smart-album names.
            if managed.contains(title.lowercased()) { continue }
            if sidecar.formatVersion < 2, smartTitles.contains(title.lowercased()) { continue }
            paths.append([title])
        }
        var seen = Set<[String]>()
        return paths.filter { seen.insert($0).inserted }
    }

    /// Titles of the smart albums format 1 listed in `albums` (Favorites,
    /// Screenshots, Selfies, Panoramas, Live Photos, Portrait, Bursts), in
    /// English — the language a backup may have been written in — and this
    /// device's language. Only those subtypes: a format-1 user album called,
    /// say, "Videos" is a real album and is restored.
    /// Run on the PhotoKit queue.
    nonisolated static func formatOneSmartAlbumTitles() -> Set<String> {
        var titles: Set<String> = ["favorites", "favourites", "screenshots", "selfies", "panoramas",
                                   "live photos", "portrait", "bursts"]
        let recorded: [PHAssetCollectionSubtype] = [
            .smartAlbumFavorites, .smartAlbumScreenshots, .smartAlbumSelfPortraits,
            .smartAlbumPanoramas, .smartAlbumLivePhotos, .smartAlbumDepthEffect, .smartAlbumBursts,
        ]
        for subtype in recorded {
            PHAssetCollection.fetchAssetCollections(with: .smartAlbum, subtype: subtype, options: nil)
                .enumerateObjects { collection, _, _ in
                    if let title = collection.localizedTitle { titles.insert(title.lowercased()) }
                }
        }
        return titles
    }

    func add(_ localIdentifier: String, to paths: [[String]]) {
        for path in paths where !path.isEmpty {
            pending[path, default: []].append(localIdentifier)
        }
    }

    /// Create what's missing and add the restored assets. Returns a failure
    /// message, or nil.
    func commit() async -> String? {
        var failures = 0
        for (path, identifiers) in pending {
            guard let albumID = await album(at: path) else { failures += 1; continue }
            do {
                try await PHPhotoLibrary.shared().performChanges {
                    guard let album = PHAssetCollection.fetchAssetCollections(
                        withLocalIdentifiers: [albumID], options: nil).firstObject,
                          let change = PHAssetCollectionChangeRequest(for: album) else { return }
                    let assets = PHAsset.fetchAssets(withLocalIdentifiers: identifiers, options: nil)
                    change.addAssets(assets)
                }
            } catch {
                failures += 1
            }
        }
        pending = [:]
        guard failures > 0 else { return nil }
        return failures == 1
            ? String(localized: "1 album couldn't be updated.")
            : String(localized: "\(failures) albums couldn't be updated.")
    }

    /// Find or create the album at `path` (folders first). Returns its localIdentifier.
    private func album(at path: [String]) async -> String? {
        if let known = albums[path] { return known }
        var parentID: String?
        for (depth, title) in path.enumerated() {
            let isAlbum = depth == path.count - 1
            let parent = parentID
            let existing: String? = await onPhotosQueue {
                let children: PHFetchResult<PHCollection>
                if let parent, let list = PHCollectionList.fetchCollectionLists(
                    withLocalIdentifiers: [parent], options: nil).firstObject {
                    children = PHCollection.fetchCollections(in: list, options: nil)
                } else {
                    children = PHCollection.fetchTopLevelUserCollections(with: nil)
                }
                var match: String?
                children.enumerateObjects { collection, _, stop in
                    guard collection.localizedTitle == title else { return }
                    let rightKind = isAlbum ? collection is PHAssetCollection : collection is PHCollectionList
                    if rightKind {
                        match = collection.localIdentifier
                        stop.pointee = true
                    }
                }
                return match
            }
            if let existing {
                parentID = existing
                continue
            }
            let created = PhotoKitBox<String>()
            do {
                try await PHPhotoLibrary.shared().performChanges {
                    let placeholder: PHObjectPlaceholder?
                    if isAlbum {
                        placeholder = PHAssetCollectionChangeRequest
                            .creationRequestForAssetCollection(withTitle: title).placeholderForCreatedAssetCollection
                    } else {
                        placeholder = PHCollectionListChangeRequest
                            .creationRequestForCollectionList(withTitle: title).placeholderForCreatedCollectionList
                    }
                    if let placeholder, let parent,
                       let list = PHCollectionList.fetchCollectionLists(withLocalIdentifiers: [parent], options: nil).firstObject {
                        PHCollectionListChangeRequest(for: list)?.addChildCollections([placeholder] as NSArray)
                    }
                    created.value = placeholder?.localIdentifier
                }
            } catch {
                return nil
            }
            guard let id = created.value else { return nil }
            parentID = id
        }
        albums[path] = parentID
        return parentID
    }
}

#endif
