//
//  PhotosBackupManager.swift
//  Enter Space
//
//  Manages backup of photos from the iOS/macOS Photos library
//

import Foundation
@preconcurrency import Photos
import Combine

/// Dedicated serial queue for all Photos framework work. See PhotosBackupManager for rationale.
private let photosWorkQueue = DispatchQueue(label: "com.enterspace.photosAlbumCache", qos: .utility)

/// Metadata structure for preserving photo library information
struct PhotoMetadata: Codable {
    let localIdentifier: String
    let originalFilename: String
    let creationDate: Date?
    let modificationDate: Date?
    let isFavorite: Bool
    let mediaType: String // "photo" or "video"
    let albums: [String] // Names of albums containing this asset
    let location: PhotoLocation?
    let pixelWidth: Int
    let pixelHeight: Int
    let duration: Double? // For videos
    let hasAdjustments: Bool
    let burstIdentifier: String? // For burst photos
    let representsBurst: Bool // If this is the representative photo of a burst
    let expectedFileSize: Int64? // Expected file size for validation

    // Format 2 (7.1+). All optional and omitted when nil, so a format-1
    // reader — AppleSidecarIngestion and older Enter Space builds parse these
    // files as loose dictionaries — just sees extra keys. Field names are the
    // contract `PhotosBackupSidecar.parse` reads.
    var formatVersion: Int? = nil
    /// `PHCloudIdentifier.stringValue`: the same on every device signed in to
    /// the iCloud Photos library, unlike `localIdentifier`.
    var cloudIdentifier: String? = nil
    var isHidden: Bool? = nil
    var mediaSubtypes: [String]? = nil
    /// User albums only, each as its folder path ending in the album title.
    var albumPaths: [[String]]? = nil
    /// Albums Photos manages itself (smart, shared, synced) — in `albums` for
    /// the library sidebar, but never recreated by a restore.
    var otherAlbums: [String]? = nil
    /// Every file that makes up the asset, relative to this sidecar's folder.
    var resources: [PhotosBackupSidecar.Resource]? = nil
}

struct PhotoLocation: Codable {
    let latitude: Double
    let longitude: Double
    let altitude: Double?
}

/// Result of a photos backup operation with detailed stats
struct PhotosBackupResult {
    var exported: Int = 0
    var skipped: Int = 0  // Already exists and valid
    var checked: Int = 0  // Files verified at destination
    var errors: Int = 0
    var totalBytes: Int64 = 0
    var bytesTransferred: Int64 = 0
    var logEntries: [SyncLogEntry] = []
    var errorMessage: String?
}

/// Reports the destination scan: files found so far, and which of how many
/// top-level steps (years) is being read. `steps == 0` means the scan can't say.
typealias PhotosScanProgress = @Sendable (_ found: Int, _ step: Int, _ steps: Int) -> Void

/// Info about an existing file at destination
/// Sidecars (`<stem>.json`) are not media, so the destination scans fold them
/// into the media entry's expected size and drop them. An integrity check needs
/// to know a sidecar is actually THERE, so each scan also records one marker
/// per sidecar under this prefix. The marker can never collide with a real
/// path and is never iterated except to be filtered back out.
/// How every destination path is keyed for comparison: lowercased AND
/// canonically composed (NFC). PhotoKit hands back NFC names; a backup written
/// from a Mac folder, or listed back by some backends, can carry NFD ones. The
/// two spellings are the same file to a person, so they must be the same key.
enum DestinationKey {
    static func normalize(_ path: String) -> String {
        path.precomposedStringWithCanonicalMapping.lowercased()
    }
}

/// What a targeted repair already knows from the check's report, so it need not
/// re-read the destination: the normalized keys of the paths that were found
/// missing (sidecars as `DestinationSidecarKey` markers) and of those that had
/// the wrong size.
struct PhotosRepairPlan: Sendable {
    var missing: Set<String> = []
    var wrongSize: Set<String> = []
}

enum DestinationSidecarKey {
    static let prefix = "sidecar:"
    static func key(forLowercasedPath path: String) -> String { prefix + path }
    static func isMarker(_ key: String) -> Bool { key.hasPrefix(prefix) }
}

struct DestinationFileInfo {
    let relativePath: String
    let fileSize: Int64
    let modificationDate: Date?
    let expectedFileSize: Int64? // From metadata sidecar, if available
}

/// Item queued for export - stores index into PHFetchResult to avoid Sendable issues with PHAsset
struct PhotoExportItem {
    let assetIndex: Int
    let localIdentifier: String  // PhotoKit local identifier for database tracking
    let originalFilename: String
    let originalFileSize: Int64
    let localFolderPath: URL
    let relativeFolderPath: String
    let originalRelativePath: String
    let needsOriginal: Bool
    let needsEdited: Bool
    /// Refresh the `<stem>.json` sidecar WITHOUT re-exporting the media.
    ///
    /// Sidecars used to be written only alongside an upload, so a photo you
    /// favorited (or re-albumed) AFTER its first backup kept a sidecar saying
    /// `isFavorite: false` forever — and Enter Space's photo library, which
    /// reads those sidecars, never learned about it. PhotoKit bumps
    /// `modificationDate` on exactly those edits, so we can refresh just the
    /// affected sidecars without touching the media.
    let needsSidecarRefresh: Bool
    /// `expectedFileSize` to preserve when refreshing a sidecar in place.
    ///
    /// LOAD-BEARING: the destination scan reads this key back out of the
    /// sidecar to decide whether the remote file is intact. Writing a fresh
    /// (or absent) value here would make the NEXT run think every photo is the
    /// wrong size and re-upload the entire library — so a refresh carries the
    /// existing value through rather than inventing one.
    let existingExpectedFileSize: Int64?
    let editedFilename: String
    let editedFileSize: Int64
    let editsFolderName: String
    let editedRelativePath: String
    let editsFolderRelativePath: String
    let mediaType: String  // "photo" or "video" for database entry
    /// Filename of the Live Photo's motion component (e.g. "IMG_1234.MOV"), if this
    /// asset is a Live Photo and has a `.pairedVideo` resource. Uploaded alongside
    /// the still image whenever `needsOriginal` is true.
    let pairedVideoFilename: String?
    let pairedVideoFileSize: Int64
    /// The RAW half of a RAW+JPEG capture (`.alternatePhoto`), uploaded next
    /// to the primary whenever `needsOriginal` is true. Format 1 never saved it.
    var alternatePhotoFilename: String? = nil
    var alternatePhotoFileSize: Int64 = 0
    /// Already backed up, but not yet in the format-2 layout: fill in missing
    /// companions and rewrite the sidecar (see PhotosBackupFormat.swift).
    var needsFormatUpgrade: Bool = false
}

/// Simple thread-safe counter for debugging
actor Counter {
    private var value: Int = 0
    func increment() { value += 1 }
    func add(_ amount: Int) { value += amount }
    func get() -> Int { return value }
}

/// Collects identifier-to-path mappings for batch database update
/// This avoids slow per-item database writes during the check phase
actor IdentifierMappingCollector {
    private var mappings: [(identifier: String, entry: PhotosBackupEntry)] = []

    func add(identifier: String, entry: PhotosBackupEntry) {
        mappings.append((identifier, entry))
    }

    func getAll() -> [(identifier: String, entry: PhotosBackupEntry)] {
        return mappings
    }

    var count: Int {
        return mappings.count
    }
}

/// Thread-safe export queue
actor ExportQueue {
    private var items: [PhotoExportItem] = []
    private var isFinished = false

    func enqueue(_ item: PhotoExportItem) {
        items.append(item)
    }

    func dequeue() -> PhotoExportItem? {
        guard !items.isEmpty else { return nil }
        return items.removeFirst()
    }

    func markFinished() {
        isFinished = true
    }

    var isDone: Bool {
        return isFinished && items.isEmpty
    }

    var isCheckerFinished: Bool {
        return isFinished
    }

    var pendingCount: Int {
        return items.count
    }
}

/// Thread-safe result accumulator for parallel operations
actor ResultAccumulator {
    var checked: Int = 0
    var skipped: Int = 0
    var exported: Int = 0
    var errors: Int = 0
    var bytesTransferred: Int64 = 0
    var totalBytes: Int64 = 0
    var logEntries: [SyncLogEntry] = []
    var errorMessage: String?

    // In-memory tail only — full history goes to logWriter on disk.
    private let maxLogEntries = 200
    private var logWriter: SyncLogWriter?

    private var lastProgressUpdate: Date = .distantPast
    private let progressUpdateInterval: TimeInterval = 1.0

    func setLogWriter(_ writer: SyncLogWriter) {
        self.logWriter = writer
    }

    /// Check if enough time has passed for a progress update (call this before creating Task for UI update)
    func shouldUpdateProgress() -> Bool {
        // DON'T DRIVE THE UI WHILE BACKGROUNDED.
        //
        // Every "true" here ends in `MainActor.run { onProgressUpdate?(...) }`,
        // which republishes SwiftUI state and costs a UIKit layout pass — for a
        // view nobody can see. Over a long run that keeps the main thread
        // continuously busy, and the app then cannot finish exiting inside
        // iOS's 5-second termination budget.
        //
        // That is the 0x8BADF00D watchdog kill observed on 6.4.2 (1066):
        // "Failed to terminate gracefully after 5.0s", 22.6s of CPU, and a main
        // thread sitting in a CATransaction commit doing
        // `-[UIView _traitCollectionForChildEnvironment:]` — layout, not I/O.
        //
        // Progress keeps ACCUMULATING; only the notification is skipped. The
        // timestamp is deliberately NOT advanced, so the first call after
        // returning to the foreground fires immediately and the user sees
        // current state rather than a stale figure.
        if AppSuspensionGate.isSuspending { return false }

        let now = Date()
        if now.timeIntervalSince(lastProgressUpdate) >= progressUpdateInterval {
            lastProgressUpdate = now
            return true
        }
        return false
    }

    func incrementChecked() { checked += 1 }
    func incrementSkipped() { skipped += 1 }
    func addBatchStats(checked: Int, skipped: Int) {
        self.checked += checked
        self.skipped += skipped
    }
    func incrementExported() { exported += 1 }
    func incrementErrors() { errors += 1 }
    func addBytes(_ bytes: Int64) { bytesTransferred += bytes }
    func setTotalBytes(_ bytes: Int64) { totalBytes = bytes }
    func addToTotalBytes(_ bytes: Int64) { totalBytes += bytes }
    func subtractFromTotalBytes(_ bytes: Int64) { totalBytes = max(0, totalBytes - bytes) }
    func setErrorMessage(_ msg: String) {
        if errorMessage == nil {
            errorMessage = msg
        } else {
            errorMessage! += "\n" + msg
        }
    }

    func addLogEntry(_ entry: SyncLogEntry) {
        logEntries.append(entry)
        if logEntries.count > maxLogEntries {
            logEntries.removeFirst(logEntries.count - maxLogEntries)
        }
        // Flush every entry to the on-disk JSONL log so the full history is
        // preserved without pinning memory.
        if let writer = logWriter {
            Task { await writer.append(entry) }
        }
    }

    func removeInProgressEntries(for fileName: String) {
        logEntries.removeAll { $0.fileName == fileName && $0.isInProgress }
        if let writer = logWriter {
            Task { await writer.removeInProgressEntries(matching: fileName) }
        }
    }

    func getResult() -> PhotosBackupResult {
        var result = PhotosBackupResult()
        result.checked = checked
        result.skipped = skipped
        result.exported = exported
        result.errors = errors
        result.bytesTransferred = bytesTransferred
        result.totalBytes = totalBytes
        result.logEntries = logEntries
        result.errorMessage = errorMessage
        return result
    }

    func getStats() -> (checked: Int, skipped: Int, exported: Int, errors: Int, bytesTransferred: Int64) {
        return (checked, skipped, exported, errors, bytesTransferred)
    }
}

/// Throttles progress updates to reduce MainActor contention
actor ProgressThrottler {
    private var lastUpdate = Date.distantPast
    private let minInterval: TimeInterval = 0.5

    func shouldUpdate() -> Bool {
        let now = Date()
        if now.timeIntervalSince(lastUpdate) >= minInterval {
            lastUpdate = now
            return true
        }
        return false
    }

    func forceUpdate() {
        lastUpdate = Date.distantPast
    }
}

/// Manages photo library backup operations
@MainActor
class PhotosBackupManager: ObservableObject {
    static let shared = PhotosBackupManager()

    @Published var authorizationStatus: PHAuthorizationStatus = .notDetermined
    @Published var isExporting: Bool = false
    @Published var exportProgress: Double = 0.0
    @Published var exportedCount: Int = 0
    @Published var skippedCount: Int = 0
    @Published var totalCount: Int = 0
    @Published var currentFileName: String = ""
    @Published var errorMessage: String?

    // Album membership for sidecars, built once per run (see PhotosAlbumCatalog).
    private var albumCatalog: PhotosAlbumCatalog = .empty


    private var cancellables = Set<AnyCancellable>()
    private var exportTask: Task<Void, Error>?

    /// Flag to signal cancellation to running backup tasks
    /// This is checked by internal tasks in addition to Task.isCancelled
    private var backupCancelled: Bool = false

    // Callback for progress updates during backup
    var onProgressUpdate: ((PhotosBackupResult) -> Void)?

    // Database manager for tracking backed up photos
    private let databaseManager = PhotosBackupDatabaseManager()

    private init() {
        checkAuthorization()
    }

    // MARK: - Authorization

    func checkAuthorization() {
        authorizationStatus = PHPhotoLibrary.authorizationStatus(for: .readWrite)
    }

    func requestAuthorization() async -> PHAuthorizationStatus {
        let status = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
        await MainActor.run {
            self.authorizationStatus = status
        }
        return status
    }

    // MARK: - Export for Scheduled Sync

    /// Exports photos to destination (local folder or rclone remote), only exporting files that don't exist or are invalid
    /// Uses parallel checking and exporting for better performance
    /// - Parameter forceBackup: If true, re-exports all files regardless of whether they exist at destination
    nonisolated func executePhotosBackup(
        sync: ScheduledSync,
        destinationURL: URL? = nil,
        destinationRemote: String? = nil,
        destinationPath: String? = nil,
        forceBackup: Bool = false,
        onlyLocalIdentifiers: Set<String>? = nil,
        verifyOnly: Bool = false,
        repairPlan: PhotosRepairPlan? = nil,
        integrityCollector: PhotosIntegrityCollector? = nil,
        scanProgress: PhotosScanProgress? = nil,
        assetCountHandler: (@Sendable (Int) -> Void)? = nil,
        phaseHandler: (@Sendable (String) -> Void)? = nil,
        logWriter: SyncLogWriter? = nil,
        progressCallback: ((PhotosBackupResult) -> Void)? = nil
    ) async throws -> PhotosBackupResult {
        guard FreeAccess.automationAllowed else { throw FreeAccess.Refusal(feature: .automation) }
        // Check authorization on main actor
        let authStatus = await MainActor.run { self.authorizationStatus }
        guard authStatus == .authorized || authStatus == .limited else {
            throw PhotosBackupError.notAuthorized
        }
        // A verify pass IS a force pass that stops short of exporting: it has to
        // ignore the database and read the destination, or it proves nothing.
        // Targeted force = a repair (a force pass over a handful of items).
        let isTargetedForce = forceBackup && onlyLocalIdentifiers != nil
        let forceBackup = forceBackup || verifyOnly
        let runStarted = Date()
        // Every phase is logged with its time since the start, so a slow run says where.
        let phase: @Sendable (String) -> Void = { name in
            print("⏱️ Photos pass +\(String(format: "%.1f", Date().timeIntervalSince(runStarted)))s: \(name)")
            phaseHandler?(name)
        }
        phase("starting (force \(forceBackup), verifyOnly \(verifyOnly), items \(onlyLocalIdentifiers?.count ?? -1))")
        // A check or a targeted repair is not a backup run: it must never replace
        // the destination's .pbsdb (a force pass starts from an EMPTY database, so
        // uploading it would swap the real record of what is backed up for a
        // partial one) and never runs deletion sync (its asset list is partial).
        let touchesDatabase = !verifyOnly && !isTargetedForce

        // Update UI state on main actor and reset cancellation flag
        await MainActor.run {
            self.isExporting = true
            self.exportProgress = 0.0
            self.exportedCount = 0
            self.skippedCount = 0
            self.errorMessage = nil
            self.onProgressUpdate = progressCallback
            self.backupCancelled = false  // Reset cancellation flag for new backup
        }

        defer {
            Task { @MainActor in
                self.isExporting = false
                self.onProgressUpdate = nil
            }
        }

        // This device's id: deletion sync only removes entries this device
        // has seen in its own library (see PhotosBackupSQLiteStore.claimEntry).
        let deviceID = await MainActor.run { DeviceIdentifier.shared.id }

        // Create thread-safe shared state for parallel operations
        let exportQueue = ExportQueue()
        let resultAccumulator = ResultAccumulator()
        if let writer = logWriter {
            await resultAccumulator.setLogWriter(writer)
        }

        // Create progress throttler to reduce MainActor contention during backup
        let progressThrottler = ProgressThrottler()

        // Determine if this is a remote or local destination
        let isRemoteDestination = destinationRemote != nil
        let effectiveDestPath = destinationPath ?? destinationURL?.path ?? ""

        // ============================================
        // DATABASE SETUP - SQLite-backed, on-disk membership tests
        // ============================================
        //
        // Replaces the previous in-memory `Set<String>` of identifiers/paths
        // (which pinned tens to hundreds of MB for large libraries) with a
        // SQLite file. Membership checks become O(log n) prepared-statement
        // queries; only the page cache stays resident.

        let dbLocalPath = FileManager.default.temporaryDirectory
            .appendingPathComponent("PhotosBackupDB-\(sync.id.uuidString)")
            .appendingPathExtension("pbsdb")
        try? FileManager.default.removeItem(at: dbLocalPath)
        // WAL companions from a prior aborted run would otherwise be merged
        // into the freshly-opened DB and bring stale rows back.
        try? FileManager.default.removeItem(at: dbLocalPath.appendingPathExtension("wal"))
        try? FileManager.default.removeItem(at: dbLocalPath.appendingPathExtension("shm"))

        // Acquire the remote lock BEFORE downloading the SQLite file so two
        // devices can't both pull, mutate, and upload-clobber the same DB.
        // The lock has a 5-minute TTL via heartbeat; a crashed holder is
        // automatically stolen.
        var backupLock: PhotosBackupLock? = nil
        // Always release on function exit (success, error, cancellation).
        // The TTL would eventually steal a leaked lock anyway, but we
        // shouldn't depend on that — release explicitly.
        defer {
            if let lock = backupLock {
                Task { await lock.release() }
            }
        }
        if let remote = destinationRemote {
            phase("Taking the destination lock")
            let lock = PhotosBackupLock(
                remote: remote,
                basePath: effectiveDestPath,
                executionId: sync.id,
                deviceId: DeviceIdentifier.shared.id,
                deviceName: DeviceIdentifier.shared.id
            )
            do {
                let appVersion = (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) ?? "unknown"
                try await lock.acquire(appVersion: appVersion)
                backupLock = lock
                print("🔒 Acquired remote .pbsdb lock for sync \(sync.name)")
            } catch {
                throw PhotosBackupError.lockAcquisitionFailed(error.localizedDescription)
            }
        }

        var existingFiles: [String: DestinationFileInfo] = [:]
        let sqliteStore: PhotosBackupSQLiteStore

        if forceBackup {
            await MainActor.run {
                self.currentFileName = "Force mode: scanning destination files..."
            }
            let forceEntry = SyncLogEntry(
                timestamp: Date(),
                fileName: "Force backup: scanning destination for verification...",
                fileSize: 0,
                bytesTransferred: 0,
                operation: "scanning",
                isInProgress: true
            )
            await resultAccumulator.addLogEntry(forceEntry)
            if await resultAccumulator.shouldUpdateProgress() {
                let forceResult = await resultAccumulator.getResult()
                await MainActor.run { self.onProgressUpdate?(forceResult) }
            }

            print("🔄 Force backup: scanning destination for file verification...")
            if verifyOnly, onlyLocalIdentifiers != nil, isRemoteDestination {
                // Re-checking a few items: read only the months they live in (below,
                // once the items are known), not the whole destination.
                print("🧰 Re-check of \(onlyLocalIdentifiers?.count ?? 0) items: month-scoped destination read")
            } else if repairPlan != nil {
                // A repair already knows exactly what is wrong (the check's findings);
                // re-reading the whole destination first cost minutes of silence.
                print("🧰 Repair: using the check's findings, no destination scan")
            } else if isRemoteDestination, let remote = destinationRemote, let path = destinationPath {
                guard let scannedFiles = await scanRemoteDestinationFiles(remote: remote, path: path, progress: scanProgress) else {
                    await backupLock?.release()
                    throw PhotosBackupError.remoteAccessFailed(
                        "Cannot access remote '\(remote)'. The remote may be offline, credentials may have expired, or the network is unavailable. Aborting backup to prevent re-uploading all files."
                    )
                }
                existingFiles = scannedFiles
            } else if let localURL = destinationURL {
                existingFiles = await scanDestinationFilesWithSizes(at: localURL, progress: scanProgress)
            }

            await resultAccumulator.removeInProgressEntries(for: "Force backup: scanning destination for verification...")

            do {
                sqliteStore = try PhotosBackupSQLiteStore(at: dbLocalPath)
            } catch {
                await backupLock?.release()
                throw error
            }
            let scannedFileCount = existingFiles.keys.filter { !DestinationSidecarKey.isMarker($0) }.count
            print("🔄 Force backup: starting with fresh .pbsdb, found \(scannedFileCount) files at destination")

            // Push the scan results into the SQLite store so we can
            // release the in-memory dict — for a million-photo backup
            // this is the difference between ~150 MB pinned for the
            // duration of the scan and ~0 MB.
            let destBatch: [(path: String, fileSize: Int64)] = existingFiles.map {
                ($0.key, $0.value.fileSize)
            }
            await sqliteStore.addDestScanBatch(destBatch)
            existingFiles = [:]

            let scanCompleteEntry = SyncLogEntry(
                timestamp: Date(),
                fileName: "Force mode: found \(scannedFileCount) files, will verify all photos",
                fileSize: 0,
                bytesTransferred: 0,
                operation: "scanned",
                isInProgress: false
            )
            await resultAccumulator.addLogEntry(scanCompleteEntry)
        } else {
            await MainActor.run {
                self.currentFileName = "Loading backup database..."
            }
            let dbEntry = SyncLogEntry(
                timestamp: Date(),
                fileName: "Loading backup database...",
                fileSize: 0,
                bytesTransferred: 0,
                operation: "scanning",
                isInProgress: true
            )
            await resultAccumulator.addLogEntry(dbEntry)
            if await resultAccumulator.shouldUpdateProgress() {
                let dbStartResult = await resultAccumulator.getResult()
                await MainActor.run { self.onProgressUpdate?(dbStartResult) }
            }

            // Download existing .pbsdb (or migrate a legacy .pbson if found).
            // `try`, not `try?`: a database whose existence could not be
            // established must ABORT the run. Swallowing it would hand us an
            // empty database, which reads as "nothing was ever backed up" and
            // re-uploads the entire library.
            let downloaded: URL?
            do {
                downloaded = try await databaseManager.downloadDatabase(
                    fromRemote: destinationRemote,
                    path: effectiveDestPath,
                    syncId: sync.id)
            } catch {
                await backupLock?.release()
                throw error
            }
            if let downloadedDbPath = downloaded {
                // Move into our working location so the SQLite store opens
                // the same file the manager will upload back at the end.
                try? FileManager.default.removeItem(at: dbLocalPath)
                do {
                    try FileManager.default.moveItem(at: downloadedDbPath, to: dbLocalPath)
                } catch {
                    print("⚠️ Failed to move downloaded .pbsdb into working location: \(error)")
                }
            }

            do {
                sqliteStore = try PhotosBackupSQLiteStore(at: dbLocalPath)
            } catch {
                await backupLock?.release()
                throw error
            }
            let existingDBCount = await sqliteStore.count()
            print("📊 Loaded backup database with \(existingDBCount) entries")

            // If coverage seems too low, scan the destination so we don't
            // accidentally re-upload everything.
            let fetchOptions = PHFetchOptions()
            let roughAssetCount: Int = await withCheckedContinuation { cont in
                photosWorkQueue.async {
                    cont.resume(returning: PHAsset.fetchAssets(with: fetchOptions).count)
                }
            }
            let dbCoverage = roughAssetCount > 0
                ? Double(existingDBCount) / Double(roughAssetCount) : 1.0
            if dbCoverage < 0.90 && roughAssetCount > 100 {
                print("⚠️ Database coverage low (\(Int(dbCoverage * 100))%) - scanning destination for accurate file list...")
                await MainActor.run {
                    self.currentFileName = "Database incomplete, scanning destination (this may take a while)..."
                }
                if isRemoteDestination, let remote = destinationRemote {
                    guard let scannedFiles = await scanRemoteDestinationFiles(remote: remote, path: effectiveDestPath, progress: scanProgress) else {
                        await backupLock?.release()
                        throw PhotosBackupError.remoteAccessFailed(
                            "Cannot access remote '\(remote)'. The remote may be offline, credentials may have expired, or the network is unavailable. Aborting backup to prevent re-uploading all files."
                        )
                    }
                    existingFiles = scannedFiles
                } else if let localURL = destinationURL {
                    existingFiles = await scanDestinationFilesWithSizes(at: localURL, progress: scanProgress)
                }
                let scannedFileCount = existingFiles.keys.filter { !DestinationSidecarKey.isMarker($0) }.count
                print("📂 Found \(scannedFileCount) existing files at destination")
                // Push the scanned paths into the SQLite path_alias table so
                // cross-device matches still work without an in-memory set.
                let scannedPaths = existingFiles.keys.filter { !DestinationSidecarKey.isMarker($0) }
                await sqliteStore.addPathAliasesBatch(scannedPaths)
                // Also push (path, fileSize) into dest_scan so the per-asset
                // size verification check can run against SQLite instead of
                // keeping a million-entry dict resident.
                let destBatch: [(path: String, fileSize: Int64)] = existingFiles.map {
                    ($0.key, $0.value.fileSize)
                }
                await sqliteStore.addDestScanBatch(destBatch)
                existingFiles = [:]
                print("📂 Imported \(scannedPaths.count) scanned paths into .pbsdb path index")
            }

            await resultAccumulator.removeInProgressEntries(for: "Loading backup database...")
            let finalCount = await sqliteStore.count()
            let dbCompleteEntry = SyncLogEntry(
                timestamp: Date(),
                fileName: "Database loaded: \(finalCount) previously backed up",
                fileSize: 0,
                bytesTransferred: 0,
                operation: "scanned",
                isInProgress: false
            )
            await resultAccumulator.addLogEntry(dbCompleteEntry)
            if await resultAccumulator.shouldUpdateProgress() {
                let dbCompleteResult = await resultAccumulator.getResult()
                await MainActor.run { self.onProgressUpdate?(dbCompleteResult) }
            }
        }

        // Track the existing entry count once for the few diagnostic prints
        // that previously hit `backupDatabase.totalEntries` directly.
        let dbEntryCount = await sqliteStore.count()

        let dbSession = BackupDatabaseSession(store: sqliteStore, localPath: dbLocalPath)
        // With no manager configured the session never uploads: a check or repair
        // works on a scratch database that must not reach the destination.
        if touchesDatabase {
            await dbSession.configurePeriodicUpload(
                databaseManager: databaseManager,
                remote: destinationRemote,
                path: effectiveDestPath
            )
        }

        if dbEntryCount > 0 {
            print("📋 .pbsdb has \(dbEntryCount) tracked entries")
        }

        // Note: result.checked will be incremented for each photo we process from the library

        // Fetch all assets based on sync configuration
        let fetchOptions = PHFetchOptions()
        fetchOptions.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: true)]

        // Build predicate based on settings
        var predicates: [NSPredicate] = []
        if sync.photosIncludePhotos && !sync.photosIncludeVideos {
            predicates.append(NSPredicate(format: "mediaType == %d", PHAssetMediaType.image.rawValue))
        } else if sync.photosIncludeVideos && !sync.photosIncludePhotos {
            predicates.append(NSPredicate(format: "mediaType == %d", PHAssetMediaType.video.rawValue))
        } else if sync.photosIncludePhotos && sync.photosIncludeVideos {
            predicates.append(NSPredicate(format: "mediaType == %d OR mediaType == %d",
                                         PHAssetMediaType.image.rawValue,
                                         PHAssetMediaType.video.rawValue))
        }

        if !predicates.isEmpty {
            fetchOptions.predicate = NSCompoundPredicate(andPredicateWithSubpredicates: predicates)
        }

        // Fetch assets and pre-load them into a Swift array on the dedicated Photos queue.
        // PHFetchResult is lazy — accessing .object(at:) triggers Photos' NSXPCStore batch
        // fetching, which crashes (_flattenPlist / CF_IS_OBJC) when called from arbitrary
        // Swift cooperative-pool threads. Pre-loading on the stable serial photosWorkQueue
        // gives Photos' XPC connection consistent thread affinity and avoids those crashes.
        phase("Reading your Photos library")
        let allAssets: [PHAsset] = await withCheckedContinuation { cont in
            photosWorkQueue.async {
                let result: PHFetchResult<PHAsset>
                if let ids = onlyLocalIdentifiers, !ids.isEmpty {
                    result = PHAsset.fetchAssets(withLocalIdentifiers: Array(ids), options: fetchOptions)
                } else {
                    result = PHAsset.fetchAssets(with: fetchOptions)
                }
                var list: [PHAsset] = []
                list.reserveCapacity(result.count)
                for i in 0..<result.count {
                    list.append(result.object(at: i))
                }
                cont.resume(returning: list)
            }
        }
        let assetCount = allAssets.count
        assetCountHandler?(assetCount)
        phase("Library read: \(assetCount) items")

        if verifyOnly, onlyLocalIdentifiers != nil, isRemoteDestination, let remote = destinationRemote {
            let calendar = Calendar.current
            var months = Set<String>()
            for asset in allAssets {
                guard let d = asset.creationDate else { continue }
                months.insert(String(format: "%04d/%02d", calendar.component(.year, from: d), calendar.component(.month, from: d)))
            }
            guard let scanned = await scanRemoteMonths(remote: remote, path: effectiveDestPath,
                                                       months: months.sorted(), progress: scanProgress) else {
                await backupLock?.release()
                throw PhotosBackupError.remoteAccessFailed("Could not read the destination to re-check the repaired items.")
            }
            await sqliteStore.addDestScanBatch(scanned.map { ($0.key, $0.value.fileSize) })
        }

        await MainActor.run {
            self.totalCount = assetCount
            self.currentFileName = onlyLocalIdentifiers != nil
                ? "Processing \(assetCount) changed item(s)"
                : "Found \(assetCount) items in Photos library"
        }

        // Log the photo count
        let photoCountEntry = SyncLogEntry(
            timestamp: Date(),
            fileName: "Found \(assetCount) items in Photos library to process",
            fileSize: 0,
            bytesTransferred: 0,
            operation: "info",
            isInProgress: false
        )
        await resultAccumulator.addLogEntry(photoCountEntry)
        let initialResult = await resultAccumulator.getResult()
        await MainActor.run { self.onProgressUpdate?(initialResult) }

        if assetCount == 0 {
            print("📸 No photos in library matching criteria")
            return await resultAccumulator.getResult()
        }

        print("📸 Processing \(assetCount) items from Photos library")

        let fileManager = FileManager.default

        // Membership checks happen against the SQLite store directly via
        // dbSession.hasIdentifier / dbSession.hasPath. No giant Set<String>
        // is preloaded into memory — that was the whole point of moving to
        // SQLite.
        if !forceBackup && dbEntryCount > 0 {
            print("📊 Database has \(dbEntryCount) tracked entries (checks done via SQLite)")
            let dbCheckEntry = SyncLogEntry(
                timestamp: Date(),
                fileName: "Database has \(dbEntryCount) tracked entries",
                fileSize: 0,
                bytesTransferred: 0,
                operation: "info",
                isInProgress: false
            )
            await resultAccumulator.addLogEntry(dbCheckEntry)
            if await resultAccumulator.shouldUpdateProgress() {
                let preCheckResult = await resultAccumulator.getResult()
                await MainActor.run { self.onProgressUpdate?(preCheckResult) }
            }
        }

        // Build the album catalog for metadata export
        if sync.photosExportMetadata {
            await MainActor.run {
                self.currentFileName = "Building album cache..."
            }
            phase("Reading your albums")
            await buildAlbumCatalog()
            phase("Albums read")
        }

        // Total bytes will grow dynamically as items are queued for export
        // This avoids expensive pre-calculation and shows intuitive "growing" progress
        print("📊 Using dynamic size tracking - total will grow as items are queued")
        await resultAccumulator.setTotalBytes(0)

        // ============================================
        // PARALLEL PHASE 1: CHECKER TASK
        // Goes through all photos, checks if they need export, queues them
        // ============================================

        // Capture values needed by parallel tasks
        let syncPhotosBackupOriginals = sync.photosBackupOriginals
        let syncPhotosBackupEdited = sync.photosBackupEdited
        let syncPhotosExportMetadata = sync.photosExportMetadata
        let syncPhotosSkipSizeCheck = sync.photosSkipSizeCheck

        // Capture the album catalog once to avoid repeated main actor access during export
        let capturedAlbumCatalog = await MainActor.run { self.albumCatalog }

        print("🚀 Starting parallel checker and exporter tasks...")
        print("📊 Photo library: \(assetCount) items, .pbsdb: \(dbEntryCount) tracked entries")

        // Collect identifier mappings for batch update at end (avoids slow per-item db writes)
        let identifierMappings = IdentifierMappingCollector()

        // Where the checker asks "is this file at the destination, and how big?".
        // A repair answers from the check's findings; everything else from the scan.
        let destSize: @Sendable (String, Int64) async -> Int64? = { key, expected in
            if let plan = repairPlan {
                if plan.missing.contains(key) { return nil }
                if plan.wrongSize.contains(key) { return -1 }
                return expected
            }
            return await sqliteStore.destScanFileSize(forPath: key)
        }

        // Start the checker task with background priority to avoid UI contention
        let checkerTask = Task(priority: .utility) { [self] in
            // Cache values outside the loop to avoid per-item overhead
            let calendar = Calendar.current
            let stagingFolder = FileManager.default.temporaryDirectory.appendingPathComponent("PhotosBackup-\(UUID().uuidString)")

            // Local counters to avoid actor hops on every iteration
            // "batch" counters accumulate since last flush; "total" counters track overall
            var localChecked = 0
            var localSkipped = 0
            var localQueued = 0
            var localBytesToAdd: Int64 = 0
            var totalSkipped = 0
            var totalQueued = 0

            // Batch flush interval - flush local counters to actors periodically
            let flushInterval = 200

            for (i, asset) in allAssets.enumerated() {
                // Check for cancellation periodically (every 100 items instead of every item)
                if i % 100 == 0 {
                    let isCancelled = await isBackupCancelled()
                    if Task.isCancelled || isCancelled {
                        print("🛑 Checker task cancelled")
                        break
                    }
                }

                localChecked += 1

                // FAST PATH: In normal mode, check the pre-loaded Set (O(1) lookup, no actor overhead)
                // This is the most common case - most photos are already backed up
                // Check both full identifier AND UUID-only prefix (for legacy SQLite imports)
                let localIdentifier = asset.localIdentifier
                let uuidPrefix = localIdentifier.components(separatedBy: "/").first ?? localIdentifier

                // SQLite-backed membership test: a single PRIMARY KEY lookup
                // per identifier instead of pre-loading every identifier into
                // a Set<String>.
                let identifierMatched: Bool
                if forceBackup {
                    identifierMatched = false
                } else {
                    let fullMatch = await dbSession.hasIdentifier(localIdentifier)
                    if fullMatch {
                        identifierMatched = true
                        await dbSession.claimIfNeeded(localIdentifier, deviceID: deviceID)
                    } else if uuidPrefix != localIdentifier {
                        identifierMatched = await dbSession.hasIdentifier(uuidPrefix)
                        if identifierMatched {
                            await dbSession.claimIfNeeded(uuidPrefix, deviceID: deviceID)
                        }
                    } else {
                        identifierMatched = false
                    }
                    if i < 5 {
                        print("🔍 Photo[\(i)] identifier: '\(localIdentifier)' (uuid: '\(uuidPrefix)') -> matched: \(identifierMatched)")
                    }
                }

                // FORMAT MIGRATION. An asset already backed up may still be in
                // the format-1 layout (no RAW, no manifest, no cloud id). One
                // indexed lookup tells us; only those fall through to the
                // path computation below, everything current keeps the fast
                // skip. See PhotosBackupFormat.swift.
                let formatSignature = Self.formatSignature(for: asset)
                var formatIsCurrent = true
                if syncPhotosBackupOriginals {
                    formatIsCurrent = await dbSession.assetFormatSignature(localIdentifier) == formatSignature
                }

                if identifierMatched && formatIsCurrent {
                    // Already backed up (identifier match) - skip without doing any further processing
                    localSkipped += 1
                    totalSkipped += 1

                    // Log occasional skipped samples to verify skip logic is working
                    if totalSkipped <= 3 || totalSkipped % 1000 == 0 {
                        print("⏭️ Skipped[\(totalSkipped)] by ID: '\(localIdentifier)'")
                    }

                    // Flush counters and update UI periodically
                    if i % flushInterval == 0 {
                        let skippedSnapshot = localSkipped
                        await resultAccumulator.addBatchStats(checked: localChecked, skipped: localSkipped)
                        localChecked = 0
                        localSkipped = 0
                        let progress = Double(i + 1) / Double(assetCount)
                        Task { @MainActor in
                            self.exportProgress = progress
                            self.skippedCount += skippedSnapshot
                        }
                    }
                    continue
                }

                // Get creation date for folder structure
                guard let creationDate = asset.creationDate else {
                    print("⚠️ Skipping asset with no creation date")
                    localSkipped += 1
                    totalSkipped += 1
                    let logEntry = SyncLogEntry(
                        timestamp: Date(),
                        fileName: "Unknown (no creation date)",
                        fileSize: 0,
                        bytesTransferred: 0,
                        operation: "skipped",
                        error: "Asset has no creation date",
                        checked: true,
                        isInProgress: false
                    )
                    await resultAccumulator.addLogEntry(logEntry)
                    continue
                }

                let year = calendar.component(.year, from: creationDate)
                let month = calendar.component(.month, from: creationDate)
                let day = calendar.component(.day, from: creationDate)

                // Create relative folder path: year/month/day
                let yearStr = String(format: "%04d", year)
                let monthStr = String(format: "%02d", month)
                let dayStr = String(format: "%02d", day)
                let relativeFolderPath = "\(yearStr)/\(monthStr)/\(dayStr)"

                // Determine local folder path (reuse single staging folder)
                let localFolderPath: URL
                if let localURL = destinationURL {
                    localFolderPath = localURL
                        .appendingPathComponent(yearStr)
                        .appendingPathComponent(monthStr)
                        .appendingPathComponent(dayStr)
                } else {
                    localFolderPath = stagingFolder
                        .appendingPathComponent(yearStr)
                        .appendingPathComponent(monthStr)
                        .appendingPathComponent(dayStr)
                }

                // Get original filename and expected sizes
                let resources = PHAssetResource.assetResources(for: asset)
                var originalFilename = "photo"
                var originalFileSize: Int64 = 0
                var editedFileSize: Int64 = 0

                if let primaryResource = resources.first(where: { $0.type == .photo || $0.type == .video }) {
                    originalFilename = primaryResource.originalFilename
                    originalFileSize = self.getResourceFileSize(primaryResource)
                } else if let firstResource = resources.first {
                    originalFilename = firstResource.originalFilename
                    originalFileSize = self.getResourceFileSize(firstResource)
                }

                if asset.hasAdjustments {
                    if let adjustedResource = resources.first(where: {
                        $0.type == .fullSizePhoto || $0.type == .adjustmentData || $0.type == .fullSizeVideo
                    }) {
                        editedFileSize = self.getResourceFileSize(adjustedResource)
                    }
                }

                // Live Photos carry their motion component as a separate
                // `.pairedVideo` resource — the still image resource above
                // never includes it, so without this the MOV never gets queued.
                var pairedVideoFilename: String? = nil
                var pairedVideoFileSize: Int64 = 0
                if asset.mediaSubtypes.contains(.photoLive),
                   let pairedVideoResource = resources.first(where: { $0.type == .pairedVideo }) {
                    pairedVideoFilename = pairedVideoResource.originalFilename
                    pairedVideoFileSize = self.getResourceFileSize(pairedVideoResource)
                }

                // RAW+JPEG: the RAW is a separate `.alternatePhoto` resource,
                // same story as the Live Photo motion above.
                var alternatePhotoFilename: String? = nil
                var alternatePhotoFileSize: Int64 = 0
                if let rawResource = resources.first(where: { $0.type == .alternatePhoto }),
                   rawResource.originalFilename.lowercased() != originalFilename.lowercased() {
                    alternatePhotoFilename = rawResource.originalFilename
                    alternatePhotoFileSize = self.getResourceFileSize(rawResource)
                }

                // Capture final filename value for use in async contexts (Swift 6 concurrency safety)
                let finalOriginalFilename = originalFilename

                let baseName = (finalOriginalFilename as NSString).deletingPathExtension
                let ext = (finalOriginalFilename as NSString).pathExtension
                let editsFolderName = "\(baseName) Edits"
                let editedFilename = "FullSizeRender.\(ext)"

                let originalRelativePath = "\(relativeFolderPath)/\(finalOriginalFilename)"
                let editsFolderRelativePath = "\(relativeFolderPath)/\(editsFolderName)"
                let editedRelativePath = "\(editsFolderRelativePath)/\(editedFilename)"

                // Get asset media type for database entry
                let mediaType = asset.mediaType == .image ? "photo" : "video"

                // Update UI with current file being checked (non-blocking, batched)
                if i % 200 == 0 {
                    let filename = finalOriginalFilename
                    Task { @MainActor in
                        self.currentFileName = "Checking: \(filename)"
                    }
                }

                // Determine what needs to be exported
                var needsOriginal = false
                var needsEdited = false
                // What a force/verify pass found wrong with THIS asset; becomes
                // the integrity report's rows when running verify-only.
                var assetIssues: [IntegrityIssue] = []
                func noteIssue(_ kind: IntegrityIssue.Kind, _ path: String, _ detail: String) {
                    assetIssues.append(IntegrityIssue(
                        kind: kind, path: path, detail: detail, localIdentifier: localIdentifier
                    ))
                }

                if identifierMatched {
                    // Backed up already; only here for the format migration.
                } else if syncPhotosBackupOriginals {
                    if forceBackup {
                        // FORCE MODE: Check actual file existence at destination.
                        // Backed by SQLite `dest_scan` table — was a giant
                        // in-memory dict that pinned ~150 MB on million-photo
                        // backups for the duration of the scan.
                        let lookupKey = DestinationKey.normalize(originalRelativePath)
                        if let existingSize = await destSize(lookupKey, originalFileSize) {
                            if existingSize == originalFileSize || syncPhotosSkipSizeCheck {
                                localSkipped += 1
                                totalSkipped += 1

                                let entry = PhotosBackupEntry(
                                    path: originalRelativePath,
                                    fileSize: existingSize,
                                    originalFilename: finalOriginalFilename,
                                    mediaType: mediaType
                                )
                                await dbSession.addEntry(entry, forLocalIdentifier: localIdentifier)
                                await dbSession.claimIfNeeded(localIdentifier, deviceID: deviceID)

                                // The still is there. Its companions ride along with it
                                // and have no check of their own, so a missing Live Photo
                                // motion or RAW went unnoticed forever. Check them here;
                                // if one is gone, re-export the whole asset.
                                if let paired = pairedVideoFilename {
                                    let key = DestinationKey.normalize("\(relativeFolderPath)/\(paired)")
                                    if await destSize(key, pairedVideoFileSize) == nil {
                                        needsOriginal = true
                                        noteIssue(.missing, "\(relativeFolderPath)/\(paired)", "Live Photo motion is not at the destination")
                                    }
                                }
                                if let raw = alternatePhotoFilename {
                                    let key = DestinationKey.normalize("\(relativeFolderPath)/\(raw)")
                                    if await destSize(key, alternatePhotoFileSize) == nil {
                                        needsOriginal = true
                                        noteIssue(.missing, "\(relativeFolderPath)/\(raw)", "RAW companion is not at the destination")
                                    }
                                }
                            } else {
                                // Size mismatch - re-export
                                needsOriginal = true
                                noteIssue(.sizeMismatch, originalRelativePath,
                                          "Destination has \(existingSize) bytes, Photos has \(originalFileSize)")
                            }
                        } else {
                            // File doesn't exist - export it
                            needsOriginal = true
                            noteIssue(.missing, originalRelativePath, "Not at the destination")
                        }
                    } else {
                        // NORMAL MODE: Check path-based fallback for cross-device scenarios
                        // PhotoKit identifiers are device-specific, but paths are consistent.
                        // Single SQLite lookup against the path_alias index.
                        let pathToCheck = DestinationKey.normalize(originalRelativePath)
                        let pathMatched = await dbSession.hasPath(pathToCheck)

                        if totalQueued < 5 && !pathMatched {
                            print("🔍 Path miss[\(totalQueued)]: generated='\(pathToCheck)' not in .pbsdb")
                        }

                        if pathMatched {
                            // Path exists in database - already backed up from different device
                            localSkipped += 1
                            totalSkipped += 1
                            if totalSkipped <= 5 || totalSkipped % 1000 == 0 {
                                print("⏭️ Skipped[\(localSkipped)] by path: '\(originalRelativePath)'")
                            }
                            // Collect mapping for batch update at end (keeps check phase fast)
                            let entry = PhotosBackupEntry(
                                path: originalRelativePath,
                                fileSize: originalFileSize,
                                originalFilename: finalOriginalFilename,
                                mediaType: mediaType
                            )
                            await identifierMappings.add(identifier: localIdentifier, entry: entry)
                        } else {
                            needsOriginal = true
                        }
                    }
                }

                if syncPhotosBackupEdited && asset.hasAdjustments && !identifierMatched {
                    // Edited versions are tracked under the same identifier as originals

                    if forceBackup {
                        // FORCE MODE: Check actual file existence via SQLite
                        // dest_scan (was an in-memory dict — see explanation
                        // on the originals branch above).
                        let lookupKey = DestinationKey.normalize(editedRelativePath)
                        if let existingSize = await destSize(lookupKey, editedFileSize) {
                            if existingSize == editedFileSize || syncPhotosSkipSizeCheck {
                                localSkipped += 1
                                totalSkipped += 1
                            } else {
                                needsEdited = true
                                noteIssue(.sizeMismatch, editedRelativePath,
                                          "Edited version: destination has \(existingSize) bytes, Photos has \(editedFileSize)")
                            }
                        } else {
                            needsEdited = true
                            noteIssue(.missing, editedRelativePath, "Edited version is not at the destination")
                        }
                    } else {
                        // NORMAL MODE: Check path-based fallback for cross-device scenarios
                        if await dbSession.hasPath(DestinationKey.normalize(editedRelativePath)) {
                            localSkipped += 1
                            totalSkipped += 1
                            // Collect mapping for batch update
                            let entry = PhotosBackupEntry(
                                path: editedRelativePath,
                                fileSize: editedFileSize,
                                originalFilename: finalOriginalFilename,
                                mediaType: mediaType
                            )
                            await identifierMappings.add(identifier: localIdentifier, entry: entry)
                        } else {
                            needsEdited = true
                        }
                    }
                }

                // The media may be present and correct while its SIDECAR is
                // stale: favoriting or re-albuming a photo changes no bytes, so
                // the skip branches above (rightly) don't re-upload it — but
                // the sidecar written at first upload still says otherwise, and
                // that sidecar is the ONLY channel those flags have to reach a
                // scanned photo library.
                //
                // PhotoKit bumps `modificationDate` for exactly those edits, so
                // compare against the sync's last run. `forceBackup` refreshes
                // everything, which is the backfill for libraries whose
                // favorites predate this fix (their modificationDate is older
                // than every run, so the date test alone can never catch them).
                var needsSidecarRefresh = false
                var existingExpectedFileSize: Int64?
                // A verify report lists every gap. When the media itself is being
                // flagged, the sidecar is still its own finding (a repair would
                // rewrite it, but the owner should see that it was gone).
                if verifyOnly && syncPhotosExportMetadata && (needsOriginal || needsEdited) {
                    let sidecarPath = "\(relativeFolderPath)/\(baseName).json"
                    if await sqliteStore.destScanFileSize(
                        forPath: DestinationSidecarKey.key(forLowercasedPath: DestinationKey.normalize(sidecarPath))) == nil {
                        noteIssue(.sidecarMissing, sidecarPath, "Metadata sidecar is not at the destination")
                    }
                }
                if syncPhotosExportMetadata && !needsOriginal && !needsEdited {
                    if forceBackup && verifyOnly {
                        // A verify pass must not rewrite what is already right: only a
                        // sidecar that is actually gone counts.
                        let sidecarPath = "\(relativeFolderPath)/\(baseName).json"
                        if await sqliteStore.destScanFileSize(forPath: DestinationSidecarKey.key(forLowercasedPath: DestinationKey.normalize(sidecarPath))) == nil {
                            needsSidecarRefresh = true
                            noteIssue(.sidecarMissing, sidecarPath, "Metadata sidecar is not at the destination")
                        }
                    } else if forceBackup {
                        needsSidecarRefresh = true
                    } else if let modified = asset.modificationDate,
                              let lastRun = sync.lastRunDate,
                              modified > lastRun {
                        needsSidecarRefresh = true
                    }
                    if needsSidecarRefresh {
                        // Carry the sidecar's own expectedFileSize forward — see
                        // the field's note on why inventing one is dangerous.
                        existingExpectedFileSize = await sqliteStore
                            .destScanFileSize(forPath: DestinationKey.normalize(originalRelativePath))
                    }
                }

                // Format migration for anything already at the destination.
                // A fresh export (needsOriginal) writes the format-2 layout
                // itself, so it never needs this.
                let needsFormatUpgrade = !formatIsCurrent && !needsOriginal
                if needsFormatUpgrade {
                    // The upgrade rewrites the sidecar itself.
                    needsSidecarRefresh = false
                }

                // Verify-only: report what is wrong and move on. Nothing is queued,
                // so nothing is exported, and the destination is not touched.
                if verifyOnly {
                    if let integrityCollector, !assetIssues.isEmpty {
                        await integrityCollector.add(assetIssues)
                    }
                } else if needsOriginal || needsEdited || needsSidecarRefresh || needsFormatUpgrade {
                    localQueued += 1
                    totalQueued += 1

                    // Track bytes locally for batch flush
                    if needsOriginal {
                        localBytesToAdd += originalFileSize
                        // The paired video rides along with the still image —
                        // it has no independent skip/needs check, so count its
                        // bytes whenever the still image itself needs export.
                        if pairedVideoFilename != nil { localBytesToAdd += pairedVideoFileSize }
                        if alternatePhotoFilename != nil { localBytesToAdd += alternatePhotoFileSize }
                    }
                    if needsEdited { localBytesToAdd += editedFileSize }

                    // Debug: Log items being queued for export (first 10 and periodic samples)
                    if totalQueued <= 10 || totalQueued % 500 == 0 {
                        print("📤 Queuing[\(totalQueued)] for export: '\(finalOriginalFilename)' id: '\(localIdentifier)' needsOrig: \(needsOriginal), needsEdit: \(needsEdited)")
                    }
                    let exportItem = PhotoExportItem(
                        assetIndex: i,
                        localIdentifier: localIdentifier,
                        originalFilename: originalFilename,
                        originalFileSize: originalFileSize,
                        localFolderPath: localFolderPath,
                        relativeFolderPath: relativeFolderPath,
                        originalRelativePath: originalRelativePath,
                        needsOriginal: needsOriginal,
                        needsEdited: needsEdited,
                        needsSidecarRefresh: needsSidecarRefresh,
                        existingExpectedFileSize: existingExpectedFileSize,
                        editedFilename: editedFilename,
                        editedFileSize: editedFileSize,
                        editsFolderName: editsFolderName,
                        editedRelativePath: editedRelativePath,
                        editsFolderRelativePath: editsFolderRelativePath,
                        mediaType: mediaType,
                        pairedVideoFilename: needsOriginal ? pairedVideoFilename : nil,
                        pairedVideoFileSize: pairedVideoFileSize,
                        alternatePhotoFilename: needsOriginal ? alternatePhotoFilename : nil,
                        alternatePhotoFileSize: alternatePhotoFileSize,
                        needsFormatUpgrade: needsFormatUpgrade
                    )
                    await exportQueue.enqueue(exportItem)
                }

                // Flush local counters and update UI periodically
                if i % flushInterval == 0 && i > 0 {
                    if localBytesToAdd > 0 {
                        await resultAccumulator.addToTotalBytes(localBytesToAdd)
                        localBytesToAdd = 0
                    }
                    await resultAccumulator.addBatchStats(checked: localChecked, skipped: localSkipped)
                    localChecked = 0
                    localSkipped = 0

                    if await resultAccumulator.shouldUpdateProgress() {
                        let currentResult = await resultAccumulator.getResult()
                        let pendingExports = await exportQueue.pendingCount
                        let progress = Double(i + 1) / Double(assetCount)
                        let filename = finalOriginalFilename
                        Task { @MainActor in
                            self.exportProgress = progress
                            self.currentFileName = "Checked: \(filename) (\(pendingExports) queued for export)"
                            self.onProgressUpdate?(currentResult)
                        }
                    }
                }
            }

            // Final flush of remaining local counters
            if localChecked > 0 || localSkipped > 0 {
                await resultAccumulator.addBatchStats(checked: localChecked, skipped: localSkipped)
            }
            if localBytesToAdd > 0 {
                await resultAccumulator.addToTotalBytes(localBytesToAdd)
            }

            // Mark checker as finished
            await exportQueue.markFinished()
            let finalSkipped = totalSkipped
            let finalQueued = totalQueued
            let mappingCount = await identifierMappings.count
            print("✅ Checker finished - \(assetCount) photos checked: \(finalSkipped) skipped, \(finalQueued) queued, \(mappingCount) new ID mappings")

            // Batch update database with new identifier mappings (from path-based skips)
            // This makes future runs on this device use fast identifier lookup
            if mappingCount > 0 {
                print("📝 Adding \(mappingCount) identifier mappings to database...")
                let allMappings = await identifierMappings.getAll()
                await dbSession.addEntriesBatch(allMappings)
                for mapping in allMappings {
                    await dbSession.claimIfNeeded(mapping.identifier, deviceID: deviceID)
                }
                print("✅ Identifier mappings added (will save with final upload)")
            }
        }

        // ============================================
        // PARALLEL PHASE 2: EXPORTER TASK
        // Processes items from the export queue
        // ============================================

        let exporterTask = Task(priority: .utility) { [self] in
            // Check rclone server once at the start, not for every upload
            var cachedRcUrl: URL? = nil
            if isRemoteDestination {
                let serverReady = await Rclone.getInstance().ensureServerRunning()
                if serverReady {
                    cachedRcUrl = await Rclone.getInstance().getRcUrl()
                    print("✅ Rclone server verified, caching URL for batch uploads")
                } else {
                    print("❌ Rclone server not running, cannot proceed with uploads")
                    return
                }
            }

            // Destination listings for the format-2 migration, one day folder
            // at a time (see PhotosBackupFolderLister).
            let folderLister = PhotosBackupFolderLister(
                remote: destinationRemote,
                basePath: destinationPath ?? "",
                localRoot: isRemoteDestination ? nil : destinationURL
            )

            while true {
                // Check for cancellation (both Task.isCancelled and our explicit flag)
                let isCancelled = await isBackupCancelled()
                if Task.isCancelled || isCancelled {
                    print("🛑 Exporter task cancelled")
                    break
                }

                // Try to get an item from the queue
                if let item = await exportQueue.dequeue() {
                    // Get the asset from the pre-loaded array
                    let asset = allAssets[item.assetIndex]

                    // Update UI non-blocking (throttled)
                    if await progressThrottler.shouldUpdate() {
                        let exportFilename = item.originalFilename
                        Task { @MainActor in
                            self.currentFileName = "Exporting: \(exportFilename)"
                        }
                    }

                    // FORMAT MIGRATION: already backed up in the format-1
                    // layout. Fill in what's missing (RAW, edited Live motion,
                    // non-original stills) and rewrite the sidecar. Never
                    // deletes and never re-sends a file that's already right.
                    if item.needsFormatUpgrade {
                        await self.runFormatUpgrade(
                            asset: asset,
                            item: item,
                            includeEdits: syncPhotosBackupEdited,
                            writeSidecar: syncPhotosExportMetadata,
                            lister: folderLister,
                            destinationRemote: destinationRemote,
                            destinationPath: destinationPath,
                            destinationURL: isRemoteDestination ? nil : destinationURL,
                            rcBaseUrl: cachedRcUrl,
                            albumCatalog: capturedAlbumCatalog,
                            dbSession: dbSession,
                            resultAccumulator: resultAccumulator,
                            isRemoteDestination: isRemoteDestination
                        )
                        continue
                    }

                    // METADATA-ONLY REFRESH: the media is already at the
                    // destination and correct; only its sidecar is stale
                    // (favorited / re-albumed since the last run). Deliberately
                    // does NOT call exportAsset — fetching full-resolution
                    // originals just to rewrite a few KB of JSON would make
                    // this cost the same as a full re-backup.
                    if item.needsSidecarRefresh {
                        let staged = item.localFolderPath
                            .appendingPathComponent(item.originalFilename)
                        do {
                            try fileManager.createDirectory(
                                at: item.localFolderPath, withIntermediateDirectories: true
                            )
                        } catch {
                            print("⚠️ Sidecar refresh: couldn't stage dir: \(error)")
                        }
                        // Carry the existing expectedFileSize; fall back to the
                        // size we already know for this asset when the prior
                        // sidecar had none. NEVER a fresh/absent value — see
                        // PhotoExportItem.existingExpectedFileSize.
                        await exportMetadataSidecar(
                            asset: asset,
                            filename: item.originalFilename,
                            expectedSize: item.existingExpectedFileSize ?? item.originalFileSize,
                            to: staged,
                            albumCatalog: capturedAlbumCatalog,
                            includeEdits: syncPhotosBackupEdited
                        )
                        let metadataURL = staged.deletingPathExtension().appendingPathExtension("json")
                        if fileManager.fileExists(atPath: metadataURL.path) {
                            if isRemoteDestination, let remote = destinationRemote, let basePath = destinationPath {
                                let remoteFolderPath = basePath.isEmpty
                                    ? item.relativeFolderPath
                                    : "\(basePath)/\(item.relativeFolderPath)"
                                _ = await uploadToRemote(
                                    localFile: metadataURL, remote: remote,
                                    remotePath: remoteFolderPath, rcBaseUrl: cachedRcUrl
                                )
                                try? fileManager.removeItem(at: metadataURL)
                            }
                            // Local destinations: the sidecar is already written
                            // in place next to the media — nothing to upload.
                        }
                        await resultAccumulator.incrementSkipped()
                    }

                    // Export original if needed
                    if item.needsOriginal {
                        do {
                            try fileManager.createDirectory(at: item.localFolderPath, withIntermediateDirectories: true)
                        } catch {
                            print("⚠️ Failed to create directory: \(error)")
                        }

                        // Add in-progress log entry
                        let inProgressEntry = SyncLogEntry(
                            timestamp: Date(),
                            fileName: item.originalRelativePath,
                            fileSize: item.originalFileSize,
                            bytesTransferred: 0,
                            operation: isRemoteDestination ? "uploading" : "exporting",
                            isInProgress: true
                        )
                        await resultAccumulator.addLogEntry(inProgressEntry)
                        if await resultAccumulator.shouldUpdateProgress() {
                            let progressResult = await resultAccumulator.getResult()
                            Task { @MainActor in self.onProgressUpdate?(progressResult) }
                        }

                        let exportResult = await exportAsset(asset, to: item.localFolderPath, filename: item.originalFilename, exportEdited: false)

                        // Remove in-progress entry
                        await resultAccumulator.removeInProgressEntries(for: item.originalRelativePath)

                        if let (localURL, exportedSize) = exportResult {
                            var uploadFailure: String? = nil

                            // If remote destination, upload to remote and clean up local file
                            if isRemoteDestination, let remote = destinationRemote, let basePath = destinationPath {
                                let remoteFolderPath = basePath.isEmpty ? item.relativeFolderPath : "\(basePath)/\(item.relativeFolderPath)"
                                uploadFailure = await uploadToRemote(localFile: localURL, remote: remote, remotePath: remoteFolderPath, rcBaseUrl: cachedRcUrl)

                                // Upload metadata sidecar if needed
                                if uploadFailure == nil && syncPhotosExportMetadata {
                                    await exportMetadataSidecar(asset: asset, filename: item.originalFilename, expectedSize: exportedSize, to: localURL, albumCatalog: capturedAlbumCatalog, includeEdits: syncPhotosBackupEdited)
                                    let metadataURL = localURL.deletingPathExtension().appendingPathExtension("json")
                                    if fileManager.fileExists(atPath: metadataURL.path) {
                                        _ = await uploadToRemote(localFile: metadataURL, remote: remote, remotePath: remoteFolderPath, rcBaseUrl: cachedRcUrl)
                                        try? fileManager.removeItem(at: metadataURL)
                                    }
                                }

                                // Clean up local staging file
                                try? fileManager.removeItem(at: localURL)
                            } else if syncPhotosExportMetadata {
                                // Local destination - export metadata sidecar directly
                                await exportMetadataSidecar(asset: asset, filename: item.originalFilename, expectedSize: exportedSize, to: localURL, albumCatalog: capturedAlbumCatalog, includeEdits: syncPhotosBackupEdited)
                            }

                            // Live Photo: upload the motion component (.MOV) alongside the
                            // still image. Piggybacks on the HEIC's needsOriginal decision —
                            // see PhotoExportItem.pairedVideoFilename for why there's no
                            // independent skip check for it.
                            // A companion that didn't make it leaves the asset
                            // unrecorded for the format check, so the next
                            // run's migration fills it in.
                            var companionFailed = false
                            if uploadFailure == nil, let pairedVideoFilename = item.pairedVideoFilename {
                                if let (pairedVideoURL, _) = await exportPairedVideo(asset, to: item.localFolderPath, filename: pairedVideoFilename) {
                                    if isRemoteDestination, let remote = destinationRemote, let basePath = destinationPath {
                                        let remoteFolderPath = basePath.isEmpty ? item.relativeFolderPath : "\(basePath)/\(item.relativeFolderPath)"
                                        if let failure = await uploadToRemote(localFile: pairedVideoURL, remote: remote, remotePath: remoteFolderPath, rcBaseUrl: cachedRcUrl) {
                                            print("⚠️ Failed to upload Live Photo video '\(pairedVideoFilename)': \(failure)")
                                            companionFailed = true
                                        }
                                        try? fileManager.removeItem(at: pairedVideoURL)
                                    }
                                    // Local destination: exportPairedVideo already wrote it in place.
                                } else {
                                    print("⚠️ Failed to export Live Photo video '\(pairedVideoFilename)'")
                                    companionFailed = true
                                }
                            }

                            // RAW+JPEG: the RAW rides along exactly like the
                            // Live Photo motion above.
                            if uploadFailure == nil, let rawFilename = item.alternatePhotoFilename,
                               let rawResource = PHAssetResource.assetResources(for: asset)
                                .first(where: { $0.type == .alternatePhoto }) {
                                let rawURL = item.localFolderPath.appendingPathComponent(rawFilename)
                                if await writeResource(rawResource, to: rawURL) != nil {
                                    if isRemoteDestination, let remote = destinationRemote, let basePath = destinationPath {
                                        let remoteFolderPath = basePath.isEmpty ? item.relativeFolderPath : "\(basePath)/\(item.relativeFolderPath)"
                                        if let failure = await uploadToRemote(localFile: rawURL, remote: remote, remotePath: remoteFolderPath, rcBaseUrl: cachedRcUrl) {
                                            print("⚠️ Failed to upload RAW '\(rawFilename)': \(failure)")
                                            companionFailed = true
                                        }
                                        try? fileManager.removeItem(at: rawURL)
                                    }
                                } else {
                                    print("⚠️ Failed to export RAW '\(rawFilename)'")
                                    companionFailed = true
                                }
                            }

                            if uploadFailure == nil {
                                await resultAccumulator.incrementExported()
                                // Use estimated size (same as what we added to totalBytes) for consistent progress tracking
                                await resultAccumulator.addBytes(item.originalFileSize)

                                // Add to database for future duplicate detection (use actual size for accuracy)
                                let dbEntry = PhotosBackupEntry(
                                    path: item.originalRelativePath,
                                    fileSize: exportedSize,
                                    originalFilename: item.originalFilename,
                                    mediaType: item.mediaType
                                )
                                await dbSession.addEntry(dbEntry, forLocalIdentifier: item.localIdentifier)
                                await dbSession.claimIfNeeded(item.localIdentifier, deviceID: deviceID)
                                // A fresh export is written in the current
                                // layout, so it never needs the migration.
                                if !companionFailed {
                                    await dbSession.markAssetFormat(
                                        item.localIdentifier, signature: Self.formatSignature(for: asset))
                                }

                                // GET THE DATABASE OUT BEFORE THE PROCESS DOES.
                                //
                                // `.pbsdb` records what is already backed up.
                                // Losing an in-flight run's worth means the
                                // next run believes those photos were never
                                // uploaded and sends them all again — and that
                                // run gets killed too, so it never stops.
                                //
                                // The session's count and time triggers cannot
                                // help here: iOS is taking the CPU away NOW.
                                // Observed 2026-08-22: 86 exports, zero
                                // database uploads, the library re-queued in
                                // full on every launch.
                                //
                                // Lives here rather than in the session because
                                // that file also builds into the File Provider
                                // extension, which does not compile
                                // AppSuspensionGate.
                                if AppSuspensionGate.isSuspending {
                                    await dbSession.flushToRemote()
                                }

                                let logEntry = SyncLogEntry(
                                    timestamp: Date(),
                                    fileName: item.originalRelativePath,
                                    fileSize: exportedSize,
                                    bytesTransferred: exportedSize,
                                    operation: isRemoteDestination ? "uploaded" : "exported",
                                    isInProgress: false
                                )
                                await resultAccumulator.addLogEntry(logEntry)

                                let stats = await resultAccumulator.getStats()
                                if await progressThrottler.shouldUpdate() {
                                    Task { @MainActor in
                                        self.exportedCount = stats.exported
                                        self.currentFileName = item.originalFilename
                                    }
                                }
                            } else {
                                await resultAccumulator.incrementErrors()
                                let logEntry = SyncLogEntry(
                                    timestamp: Date(),
                                    fileName: item.originalRelativePath,
                                    fileSize: item.originalFileSize,
                                    bytesTransferred: 0,
                                    operation: "failed",
                                    error: "Failed to upload to remote: \(uploadFailure ?? "unknown error")",
                                    isInProgress: false
                                )
                                await resultAccumulator.addLogEntry(logEntry)
                                await resultAccumulator.setErrorMessage("Failed to upload: \(item.originalFilename)")
                            }
                        } else {
                            await resultAccumulator.incrementErrors()
                            let logEntry = SyncLogEntry(
                                timestamp: Date(),
                                fileName: item.originalRelativePath,
                                fileSize: item.originalFileSize,
                                bytesTransferred: 0,
                                operation: "failed",
                                error: "Failed to export original",
                                isInProgress: false
                            )
                            await resultAccumulator.addLogEntry(logEntry)
                            await resultAccumulator.setErrorMessage("Failed to export: \(item.originalFilename)")
                        }

                        if await resultAccumulator.shouldUpdateProgress() {
                            let currentResult = await resultAccumulator.getResult()
                            Task { @MainActor in self.onProgressUpdate?(currentResult) }
                        }
                    }

                    // Export edited version if needed (Apple Photos-style folder structure)
                    if item.needsEdited {
                        // Create the edits folder: "<basename> Edits/"
                        let localEditsFolderPath = item.localFolderPath.appendingPathComponent(item.editsFolderName)
                        do {
                            try fileManager.createDirectory(at: localEditsFolderPath, withIntermediateDirectories: true)
                        } catch {
                            print("⚠️ Failed to create edits directory: \(error)")
                        }

                        // Add in-progress log entry
                        let inProgressEntry = SyncLogEntry(
                            timestamp: Date(),
                            fileName: item.editedRelativePath,
                            fileSize: item.editedFileSize,
                            bytesTransferred: 0,
                            operation: isRemoteDestination ? "uploading" : "exporting",
                            isInProgress: true
                        )
                        await resultAccumulator.addLogEntry(inProgressEntry)
                        if await resultAccumulator.shouldUpdateProgress() {
                            let progressResult = await resultAccumulator.getResult()
                            Task { @MainActor in self.onProgressUpdate?(progressResult) }
                        }

                        // Export the rendered edited file into the edits folder
                        let exportResult = await exportAsset(asset, to: localEditsFolderPath, filename: item.editedFilename, exportEdited: true)

                        // Remove in-progress entry
                        await resultAccumulator.removeInProgressEntries(for: item.editedRelativePath)

                        if let (localURL, exportedSize) = exportResult {
                            var uploadFailure: String? = nil

                            // If remote destination, upload to remote and clean up local files
                            if isRemoteDestination, let remote = destinationRemote, let basePath = destinationPath {
                                let remoteEditsFolderPath = basePath.isEmpty ? item.editsFolderRelativePath : "\(basePath)/\(item.editsFolderRelativePath)"

                                // Upload the edited file
                                uploadFailure = await uploadToRemote(localFile: localURL, remote: remote, remotePath: remoteEditsFolderPath, rcBaseUrl: cachedRcUrl)

                                if uploadFailure == nil {
                                    // Export and upload adjustment data
                                    await exportAdjustmentData(asset: asset, to: localEditsFolderPath)
                                    let adjustmentsURL = localEditsFolderPath.appendingPathComponent("Adjustments.plist")
                                    if fileManager.fileExists(atPath: adjustmentsURL.path) {
                                        _ = await uploadToRemote(localFile: adjustmentsURL, remote: remote, remotePath: remoteEditsFolderPath, rcBaseUrl: cachedRcUrl)
                                        try? fileManager.removeItem(at: adjustmentsURL)
                                    }

                                    // Export and upload AAE files
                                    await exportAAEFiles(asset: asset, to: localEditsFolderPath)
                                    if let contents = try? fileManager.contentsOfDirectory(at: localEditsFolderPath, includingPropertiesForKeys: nil) {
                                        for file in contents where file.pathExtension.lowercased() == "aae" {
                                            _ = await uploadToRemote(localFile: file, remote: remote, remotePath: remoteEditsFolderPath, rcBaseUrl: cachedRcUrl)
                                            try? fileManager.removeItem(at: file)
                                        }
                                    }

                                    // Edited Live Photo: its rendered motion.
                                    if let motionRender = PHAssetResource.assetResources(for: asset)
                                        .first(where: { $0.type == .fullSizePairedVideo }) {
                                        let motionURL = localEditsFolderPath.appendingPathComponent("FullSizeRender.mov")
                                        if await writeResource(motionRender, to: motionURL) != nil {
                                            if let failure = await uploadToRemote(localFile: motionURL, remote: remote, remotePath: remoteEditsFolderPath, rcBaseUrl: cachedRcUrl) {
                                                print("⚠️ Failed to upload edited Live Photo motion: \(failure)")
                                            }
                                            try? fileManager.removeItem(at: motionURL)
                                        }
                                    }

                                    // The ORIGINAL's sidecar, in the day folder: an
                                    // edit changes hasAdjustments and the manifest.
                                    // (Format 1 wrote a FullSizeRender.json into the
                                    // edits folder instead, which nothing reads.)
                                    if syncPhotosExportMetadata {
                                        let originalURL = item.localFolderPath.appendingPathComponent(item.originalFilename)
                                        await exportMetadataSidecar(asset: asset, filename: item.originalFilename, expectedSize: item.originalFileSize, to: originalURL, albumCatalog: capturedAlbumCatalog, includeEdits: syncPhotosBackupEdited)
                                        let metadataURL = originalURL.deletingPathExtension().appendingPathExtension("json")
                                        if fileManager.fileExists(atPath: metadataURL.path) {
                                            let remoteDayFolder = basePath.isEmpty ? item.relativeFolderPath : "\(basePath)/\(item.relativeFolderPath)"
                                            _ = await uploadToRemote(localFile: metadataURL, remote: remote, remotePath: remoteDayFolder, rcBaseUrl: cachedRcUrl)
                                            try? fileManager.removeItem(at: metadataURL)
                                        }
                                    }
                                }

                                // Clean up local staging file
                                try? fileManager.removeItem(at: localURL)
                            } else {
                                // Local destination - export adjustment data and AAE files directly
                                await exportAdjustmentData(asset: asset, to: localEditsFolderPath)
                                await exportAAEFiles(asset: asset, to: localEditsFolderPath)
                                if let motionRender = PHAssetResource.assetResources(for: asset)
                                    .first(where: { $0.type == .fullSizePairedVideo }) {
                                    _ = await writeResource(motionRender, to: localEditsFolderPath.appendingPathComponent("FullSizeRender.mov"))
                                }

                                if syncPhotosExportMetadata {
                                    await exportMetadataSidecar(asset: asset, filename: item.originalFilename, expectedSize: item.originalFileSize, to: item.localFolderPath.appendingPathComponent(item.originalFilename), albumCatalog: capturedAlbumCatalog, includeEdits: syncPhotosBackupEdited)
                                }
                            }

                            if uploadFailure == nil {
                                await resultAccumulator.incrementExported()
                                // Use estimated size (same as what we added to totalBytes) for consistent progress tracking
                                await resultAccumulator.addBytes(item.editedFileSize)

                                // Add to database - same identifier as original (use actual size for accuracy)
                                let dbEntry = PhotosBackupEntry(
                                    path: item.editedRelativePath,
                                    fileSize: exportedSize,
                                    originalFilename: item.originalFilename,
                                    mediaType: item.mediaType
                                )
                                await dbSession.addEntry(dbEntry, forLocalIdentifier: item.localIdentifier)
                                await dbSession.claimIfNeeded(item.localIdentifier, deviceID: deviceID)

                                // GET THE DATABASE OUT BEFORE THE PROCESS DOES.
                                //
                                // `.pbsdb` records what is already backed up.
                                // Losing an in-flight run's worth means the
                                // next run believes those photos were never
                                // uploaded and sends them all again — and that
                                // run gets killed too, so it never stops.
                                //
                                // The session's count and time triggers cannot
                                // help here: iOS is taking the CPU away NOW.
                                // Observed 2026-08-22: 86 exports, zero
                                // database uploads, the library re-queued in
                                // full on every launch.
                                //
                                // Lives here rather than in the session because
                                // that file also builds into the File Provider
                                // extension, which does not compile
                                // AppSuspensionGate.
                                if AppSuspensionGate.isSuspending {
                                    await dbSession.flushToRemote()
                                }

                                let logEntry = SyncLogEntry(
                                    timestamp: Date(),
                                    fileName: item.editedRelativePath,
                                    fileSize: exportedSize,
                                    bytesTransferred: exportedSize,
                                    operation: isRemoteDestination ? "uploaded" : "exported",
                                    isInProgress: false
                                )
                                await resultAccumulator.addLogEntry(logEntry)

                                let stats = await resultAccumulator.getStats()
                                let editedFilename = item.editedFilename
                                if await progressThrottler.shouldUpdate() {
                                    Task { @MainActor in
                                        self.exportedCount = stats.exported
                                        self.currentFileName = editedFilename
                                    }
                                }
                            } else {
                                await resultAccumulator.incrementErrors()
                                let logEntry = SyncLogEntry(
                                    timestamp: Date(),
                                    fileName: item.editedRelativePath,
                                    fileSize: item.editedFileSize,
                                    bytesTransferred: 0,
                                    operation: "failed",
                                    error: "Failed to upload edited version to remote: \(uploadFailure ?? "unknown error")",
                                    isInProgress: false
                                )
                                await resultAccumulator.addLogEntry(logEntry)
                                await resultAccumulator.setErrorMessage("Failed to upload: \(item.editedFilename)")
                            }
                        } else {
                            await resultAccumulator.incrementErrors()
                            let logEntry = SyncLogEntry(
                                timestamp: Date(),
                                fileName: item.editedRelativePath,
                                fileSize: item.editedFileSize,
                                bytesTransferred: 0,
                                operation: "failed",
                                error: "Failed to export edited version",
                                isInProgress: false
                            )
                            await resultAccumulator.addLogEntry(logEntry)
                            await resultAccumulator.setErrorMessage("Failed to export: \(item.editedFilename)")
                        }

                        if await resultAccumulator.shouldUpdateProgress() {
                            let currentResult = await resultAccumulator.getResult()
                            Task { @MainActor in self.onProgressUpdate?(currentResult) }
                        }
                    }

                    // Update skipped count on main actor (non-blocking, throttled)
                    if await progressThrottler.shouldUpdate() {
                        let stats = await resultAccumulator.getStats()
                        Task { @MainActor in
                            self.skippedCount = stats.skipped
                        }
                    }
                } else {
                    // No item available - check if we're done
                    if await exportQueue.isDone {
                        break
                    }
                    // Queue is empty but checker not finished - wait then retry
                    try? await Task.sleep(nanoseconds: 500_000_000) // 500ms
                }
            }
            print("✅ Exporter finished")
        }

        // Wait for both tasks to complete
        await checkerTask.value
        await exporterTask.value

        // Check if we were cancelled (either via Task cancellation or explicit flag)
        let wasCancelled = await isBackupCancelled()
        if Task.isCancelled || wasCancelled {
            print("🛑 Backup was cancelled")

            // Still save the database with what we have so far (for resumability)
            await dbSession.saveDatabase()

            // Try to upload what we have
            let dbUploadPath = await dbSession.getLocalPath()
            if touchesDatabase {
                _ = await databaseManager.uploadDatabase(
                    fromLocalPath: dbUploadPath,
                    toRemote: destinationRemote,
                    path: effectiveDestPath,
                    syncId: sync.id
                )
            }

            // Clean up
            try? FileManager.default.removeItem(at: dbUploadPath)

            let cancelledResult = await resultAccumulator.getResult()
            print("🛑 Backup cancelled: \(cancelledResult.exported) exported, \(cancelledResult.skipped) skipped before cancellation")
            return cancelledResult
        }

        // ============================================
        // FINAL DATABASE SAVE AND UPLOAD
        // ============================================
        print("🔄 Starting final database save and upload...")

        await MainActor.run {
            self.currentFileName = "Saving backup database..."
        }

        // Final save of database
        print("💾 Calling dbSession.saveDatabase()...")
        await dbSession.saveDatabase()

        // Upload database to destination
        let dbStats = await dbSession.getStats()
        print("📊 Uploading backup database with \(dbStats.total) entries (\(dbStats.photos) photos, \(dbStats.videos) videos)")

        let uploadDbEntry = SyncLogEntry(
            timestamp: Date(),
            fileName: "Uploading backup database...",
            fileSize: 0,
            bytesTransferred: 0,
            operation: "uploading",
            isInProgress: true
        )
        await resultAccumulator.addLogEntry(uploadDbEntry)
        let uploadResult = await resultAccumulator.getResult()
        await MainActor.run { self.onProgressUpdate?(uploadResult) }

        let dbUploadPath = await dbSession.getLocalPath()
        if !touchesDatabase {
            await resultAccumulator.removeInProgressEntries(for: "Uploading backup database...")
            try? FileManager.default.removeItem(at: dbUploadPath)
            return await resultAccumulator.getResult()
        }
        print("📤 Calling databaseManager.uploadDatabase(fromLocalPath: \(dbUploadPath.path), toRemote: \(destinationRemote ?? "nil"), path: \(effectiveDestPath))")
        let uploadSuccess = await databaseManager.uploadDatabase(
            fromLocalPath: dbUploadPath,
            toRemote: destinationRemote,
            path: effectiveDestPath,
            syncId: sync.id
        )
        print("📤 Upload result: \(uploadSuccess ? "SUCCESS" : "FAILED")")

        await resultAccumulator.removeInProgressEntries(for: "Uploading backup database...")

        if uploadSuccess {
            let dbUploadCompleteEntry = SyncLogEntry(
                timestamp: Date(),
                fileName: "Backup database saved (\(dbStats.total) entries)",
                fileSize: 0,
                bytesTransferred: 0,
                operation: "completed",
                isInProgress: false
            )
            await resultAccumulator.addLogEntry(dbUploadCompleteEntry)
        } else {
            let dbUploadFailedEntry = SyncLogEntry(
                timestamp: Date(),
                fileName: "Failed to save backup database",
                fileSize: 0,
                bytesTransferred: 0,
                operation: "failed",
                error: "Could not upload database to destination",
                isInProgress: false
            )
            await resultAccumulator.addLogEntry(dbUploadFailedEntry)
        }

        // Clean up temp database file
        try? FileManager.default.removeItem(at: dbUploadPath)

        // ============================================
        // DELETION SYNC - Remove files from destination if deleted from Photos library
        // ============================================
        if sync.photosSyncDeletions && touchesDatabase {
            await MainActor.run {
                self.currentFileName = "Checking for deleted photos..."
            }

            // Build the set of current library identifiers once.
            var currentIdentifiers = Set<String>()
            currentIdentifiers.reserveCapacity(allAssets.count)
            for asset in allAssets {
                currentIdentifiers.insert(asset.localIdentifier)
            }

            // Stream all backed-up entries from SQLite (one query, then the
            // rows live for as long as this opt-in code path runs).
            let allBackedUp = await dbSession.allEntries()
            // Legacy rows are keyed by the bare UUID ("ABC" for "ABC/L0/001").
            var currentPrefixes = Set<String>()
            for identifier in currentIdentifiers {
                if let prefix = identifier.components(separatedBy: "/").first { currentPrefixes.insert(prefix) }
            }
            // An entry is only an orphan if THIS device saw it in its own
            // library and it's gone now. Rows another device wrote (local
            // identifiers are per device) and rows never matched here are
            // not evidence of a deletion — they used to be deleted anyway
            // for backups at the remote root, which removed photos that were
            // still in another device's library.
            var orphans: [PhotosBackupSQLiteStore.StoredEntry] = []
            for entry in allBackedUp
            where !currentIdentifiers.contains(entry.identifier) && !currentPrefixes.contains(entry.identifier) {
                if await dbSession.entryDevice(entry.identifier) == deviceID {
                    orphans.append(entry)
                }
            }

            if !orphans.isEmpty {
                print("🗑️ Found \(orphans.count) deleted photos to sync")
                var deletedCount = 0

                for entry in orphans {
                    let cancelled = await MainActor.run { self.backupCancelled }
                    if cancelled {
                        print("⚠️ Deletion sync cancelled by user")
                        break
                    }

                    // `entry.path` is relative to the backup folder. The
                    // remote branch used to delete `remote:<entry.path>`,
                    // ignoring the destination folder entirely, so for any
                    // backup not at the remote root it aimed at the wrong path
                    // and the photo stayed in the backup forever.
                    let basePath = destinationPath ?? ""
                    let fullPath: (String) -> String = { relative in
                        basePath.isEmpty ? relative : "\(basePath)/\(relative)"
                    }
                    // Format 2 sidecars list every file the asset has (Live
                    // motion, RAW, edits); take those with it. Format 1 assets
                    // have no manifest, so only their recorded file goes.
                    let companions = await deletionCompanions(
                        for: entry, remote: destinationRemote, basePath: basePath, localRoot: destinationURL)

                    let deleted: Bool
                    if isRemoteDestination, let remote = destinationRemote {
                        deleted = await deleteRemoteFile(remote: remote, path: fullPath(entry.path))
                        for companion in companions where companion.lowercased() != entry.path.lowercased() {
                            _ = await deleteRemoteFile(remote: remote, path: fullPath(companion))
                        }
                    } else if let localURL = destinationURL {
                        let fileURL = localURL.appendingPathComponent(entry.path)
                        deleted = await deleteLocalFile(at: fileURL)
                        for companion in companions where companion.lowercased() != entry.path.lowercased() {
                            _ = await deleteLocalFile(at: localURL.appendingPathComponent(companion))
                        }
                    } else {
                        deleted = false
                    }

                    if deleted {
                        deletedCount += 1
                        await dbSession.removeEntry(forLocalIdentifier: entry.identifier)

                        let deleteEntry = SyncLogEntry(
                            timestamp: Date(),
                            fileName: entry.originalFilename,
                            fileSize: entry.fileSize,
                            bytesTransferred: 0,
                            operation: "deleted",
                            isInProgress: false
                        )
                        await resultAccumulator.addLogEntry(deleteEntry)

                        if await progressThrottler.shouldUpdate() {
                            await MainActor.run {
                                self.currentFileName = "Deleted: \(entry.originalFilename)"
                            }
                        }
                    }
                }

                if deletedCount > 0 {
                    print("📊 Uploading updated .pbsdb after \(deletedCount) deletions")
                    await dbSession.saveDatabase()
                    let uploadSuccess = await databaseManager.uploadDatabase(
                        fromLocalPath: dbLocalPath,
                        toRemote: destinationRemote,
                        path: effectiveDestPath,
                        syncId: sync.id
                    )
                    if uploadSuccess {
                        print("✅ Updated .pbsdb uploaded successfully")
                    } else {
                        print("⚠️ Failed to upload updated .pbsdb")
                    }
                }

                print("✅ Deletion sync completed: \(deletedCount) files deleted")
            } else {
                print("ℹ️ No deleted photos to sync")
            }
        }

        // Force final UI update to ensure completion state is shown
        await progressThrottler.forceUpdate()
        let finalResult = await resultAccumulator.getResult()
        await MainActor.run {
            self.exportProgress = 1.0
            self.exportedCount = finalResult.exported
            self.skippedCount = finalResult.skipped
            self.onProgressUpdate?(finalResult)
        }

        print("✅ Photo backup completed: \(finalResult.exported) exported, \(finalResult.skipped) skipped, \(finalResult.errors) errors")
        return finalResult
    }

    // MARK: - Helper Methods

    /// Get file size from a PHAssetResource
    nonisolated func getResourceFileSize(_ resource: PHAssetResource) -> Int64 {
        if let size = resource.value(forKey: "fileSize") as? Int64 {
            return size
        }
        return 0
    }

    /// Calculate total bytes to be transferred
    private nonisolated func calculateTotalBytes(assets: PHFetchResult<PHAsset>, sync: ScheduledSync) async -> Int64 {
        var total: Int64 = 0

        for i in 0..<assets.count {
            let asset = assets.object(at: i)
            let resources = PHAssetResource.assetResources(for: asset)

            if sync.photosBackupOriginals {
                if let primaryResource = resources.first(where: { $0.type == .photo || $0.type == .video }) {
                    total += getResourceFileSize(primaryResource)
                } else if let firstResource = resources.first {
                    total += getResourceFileSize(firstResource)
                }
            }

            if sync.photosBackupEdited && asset.hasAdjustments {
                if let adjustedResource = resources.first(where: {
                    $0.type == .fullSizePhoto || $0.type == .fullSizeVideo
                }) {
                    total += getResourceFileSize(adjustedResource)
                }
            }
        }

        return total
    }

    /// Calculate total bytes excluding items already in the backup database
    /// Uses both identifier and path-based lookup for cross-device compatibility
    // MARK: - Destination Scanning

    /// Scan destination folder recursively to find all existing files with their sizes
    /// Also reads metadata sidecars to get expected file sizes for verification
    nonisolated func scanDestinationFilesWithSizes(at url: URL, progress: PhotosScanProgress? = nil) async -> [String: DestinationFileInfo] {
        var existingFiles: [String: DestinationFileInfo] = [:]
        var metadataSidecars: [String: Int64] = [:] // path (without .json) -> expectedFileSize
        let fileManager = FileManager.default

        guard fileManager.fileExists(atPath: url.path) else {
            return existingFiles
        }

        let enumerator = fileManager.enumerator(
            at: url,
            includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey],
            options: [.skipsHiddenFiles]
        )

        // The enumerator reports canonical paths (/private/var/...) even when the folder
        // was handed over through a symlink (/var/...); strip whichever spelling it used,
        // or every key comes out as "/private<real path>" and matches nothing.
        let canonicalBase = (try? url.resourceValues(forKeys: [.canonicalPathKey]).canonicalPath) ?? url.path
        func relative(_ path: String) -> String {
            for base in [url.path, canonicalBase] where path.hasPrefix(base + "/") {
                return String(path.dropFirst(base.count + 1))
            }
            return path
        }

        // First pass: collect all files and read metadata sidecars
        var mediaFiles: [(URL, String)] = [] // (fileURL, relativePath)

        var seen = 0
        while let fileURL = enumerator?.nextObject() as? URL {
            seen += 1
            if seen % 500 == 0 { progress?(seen, 0, 0) }
            // Folders are not backed-up files. They used to be listed as media entries (with
            // the folder's own size), inflating the file count and the path index.
            guard (try? fileURL.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else { continue }
            let relativePath = relative(fileURL.path)

            if relativePath.hasSuffix(".json") {
                existingFiles[DestinationSidecarKey.key(forLowercasedPath: DestinationKey.normalize(relativePath))] =
                    DestinationFileInfo(relativePath: relativePath, fileSize: 0, modificationDate: nil, expectedFileSize: nil)
                // This is a metadata sidecar - read it to get expectedFileSize
                if let data = try? Data(contentsOf: fileURL),
                   let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                   let expectedSize = json["expectedFileSize"] as? Int64 {
                    // Key is the path without .json extension
                    let mediaPath = String(relativePath.dropLast(5)) // remove ".json"
                    metadataSidecars[DestinationKey.normalize(mediaPath)] = expectedSize
                }
            } else {
                // This is a media file - collect for second pass
                mediaFiles.append((fileURL, relativePath))
            }
        }

        // Second pass: create DestinationFileInfo for each media file
        for (fileURL, relativePath) in mediaFiles {
            do {
                let resourceValues = try fileURL.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
                let fileSize = Int64(resourceValues.fileSize ?? 0)
                let modDate = resourceValues.contentModificationDate

                // Look up expected size from metadata sidecar
                let expectedSize = metadataSidecars[DestinationKey.normalize(relativePath)]

                existingFiles[DestinationKey.normalize(relativePath)] = DestinationFileInfo(
                    relativePath: relativePath,
                    fileSize: fileSize,
                    modificationDate: modDate,
                    expectedFileSize: expectedSize
                )
            } catch {
                // If we can't get the attributes, still track the file
                existingFiles[DestinationKey.normalize(relativePath)] = DestinationFileInfo(
                    relativePath: relativePath,
                    fileSize: 0,
                    modificationDate: nil,
                    expectedFileSize: metadataSidecars[DestinationKey.normalize(relativePath)]
                )
            }
        }

        return existingFiles
    }

    /// Scan remote destination using rclone - lists year directories first, then each year with delays
    /// This gentler approach avoids overwhelming the remote server.
    /// Returns nil if the remote cannot be accessed (caller should abort the backup).
    nonisolated func scanRemoteDestinationFiles(remote: String, path: String, progress: PhotosScanProgress? = nil) async -> [String: DestinationFileInfo]? {
        var existingFiles: [String: DestinationFileInfo] = [:]

        // Ensure rclone server is running
        let serverReady = await Rclone.getInstance().ensureServerRunning()
        guard serverReady else {
            print("⚠️ Rclone server not running, cannot scan remote destination")
            return nil
        }

        let rcUrl = await Rclone.getInstance().getRcUrl()
        let password = Rclone.getInstance().sharedPassword

        // Helper to make a list request
        func listDirectory(remotePath: String, recurse: Bool) async -> [[String: Any]]? {
            var request = URLRequest(url: rcUrl.appendingPathComponent("operations/list"))
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.timeoutInterval = 900  // a year of a crypt remote is tens of thousands of entries

            if !password.isEmpty {
                let loginString = "\(defaultUser):\(password)"
                if let loginData = loginString.data(using: .utf8) {
                    request.setValue("Basic \(loginData.base64EncodedString())", forHTTPHeaderField: "Authorization")
                }
            }

            let params: [String: Any] = [
                "fs": "\(remote):\(remotePath)",
                "remote": "",
                "opt": [
                    "recurse": recurse,
                    "filesOnly": recurse,  // Only files when recursing
                    "noMimeType": true,
                    "noModTime": false
                ]
            ]

            guard let jsonData = try? JSONSerialization.data(withJSONObject: params) else { return nil }
            request.httpBody = jsonData

            do {
                let (data, response) = try await CertificateTrustHelper.sharedTrustingSession.data(for: request)
                guard let httpResponse = response as? HTTPURLResponse, 200..<300 ~= httpResponse.statusCode else {
                    return nil
                }
                if let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                   let list = json["list"] as? [[String: Any]] {
                    return list
                }
            } catch {
                print("⚠️ Error listing \(remotePath): \(error.localizedDescription)")
            }
            return nil
        }

        // First, list the top-level to find year directories (non-recursive)
        print("📂 Scanning remote: listing top-level directories...")
        guard let topLevel = await listDirectory(remotePath: path, recurse: false) else {
            print("❌ Failed to list remote destination — remote may be inaccessible. Aborting scan.")
            return nil
        }

        // Extract year directories (4-digit folders like 2020, 2021, etc.)
        let yearDirs = topLevel.compactMap { item -> String? in
            guard let name = item["Path"] as? String,
                  item["IsDir"] as? Bool == true,
                  name.count == 4,
                  Int(name) != nil else { return nil }
            return name
        }.sorted()

        if yearDirs.isEmpty {
            print("📂 No year directories found, falling back to full recursive scan")
            return await scanRemoteDestinationFilesFullRecursive(remote: remote, path: path) ?? [:]
        }

        print("📂 Found \(yearDirs.count) year directories: \(yearDirs.prefix(5).joined(separator: ", "))\(yearDirs.count > 5 ? "..." : "")")

        let dateFormatter = ISO8601DateFormatter()
        dateFormatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let fallbackFormatter = ISO8601DateFormatter()

        // List each year directory with a delay between requests
        for (index, year) in yearDirs.enumerated() {
            let yearPath = path.isEmpty ? year : "\(path)/\(year)"
            print("📂 Scanning year \(year) (\(index + 1)/\(yearDirs.count))...")
            progress?(existingFiles.count, index, yearDirs.count)

            // A year that cannot be read must NEVER read as an empty year: every
            // item in it would then look missing (a check) or be re-uploaded (a
            // force backup). Retry, then abort the scan so the caller says so.
            var yearListing: [[String: Any]]?
            for attempt in 1...3 {
                yearListing = await listDirectory(remotePath: yearPath, recurse: true)
                if yearListing != nil { break }
                print("⚠️ Listing year \(year) failed (attempt \(attempt)/3)")
                try? await Task.sleep(nanoseconds: UInt64(attempt) * 2_000_000_000)
            }
            guard let files = yearListing else {
                print("❌ Could not read year \(year) of \(remote):\(path); aborting the scan")
                return nil
            }
            do {
                for item in files {
                    if let itemPath = item["Path"] as? String, itemPath.hasSuffix(".json") {
                        let fullPath = "\(year)/\(itemPath)"
                        existingFiles[DestinationSidecarKey.key(forLowercasedPath: DestinationKey.normalize(fullPath))] =
                            DestinationFileInfo(relativePath: fullPath, fileSize: 0, modificationDate: nil, expectedFileSize: nil)
                    }
                    if let itemPath = item["Path"] as? String,
                       let size = item["Size"] as? Int64,
                       !itemPath.hasSuffix(".json") {
                        var modDate: Date? = nil
                        if let modTimeStr = item["ModTime"] as? String {
                            modDate = dateFormatter.date(from: modTimeStr) ?? fallbackFormatter.date(from: modTimeStr)
                        }
                        let fullPath = "\(year)/\(itemPath)"
                        existingFiles[DestinationKey.normalize(fullPath)] = DestinationFileInfo(
                            relativePath: fullPath,
                            fileSize: size,
                            modificationDate: modDate,
                            expectedFileSize: nil
                        )
                    }
                }
                print("📂 Year \(year): found \(files.count) files (total: \(existingFiles.count))")
            }

            // Add a small delay between year directories to avoid overwhelming the server
            progress?(existingFiles.count, index + 1, yearDirs.count)
            if index < yearDirs.count - 1 {
                try? await Task.sleep(nanoseconds: 50_000_000)
            }
        }

        print("📂 Scan complete: found \(existingFiles.count) files at \(remote):\(path)")
        return existingFiles
    }

    /// One `operations/list`. nil = the call failed (never "empty").
    nonisolated func rcListDirectory(fs: String, recurse: Bool, timeout: TimeInterval = 900) async -> [[String: Any]]? {
        let rcUrl = await Rclone.getInstance().getRcUrl()
        let password = Rclone.getInstance().sharedPassword
        var request = URLRequest(url: rcUrl.appendingPathComponent("operations/list"))
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.timeoutInterval = timeout
        if !password.isEmpty, let data = "\(defaultUser):\(password)".data(using: .utf8) {
            request.setValue("Basic \(data.base64EncodedString())", forHTTPHeaderField: "Authorization")
        }
        let params: [String: Any] = [
            "fs": fs, "remote": "",
            "opt": ["recurse": recurse, "filesOnly": recurse, "noMimeType": true, "noModTime": true],
        ]
        guard let body = try? JSONSerialization.data(withJSONObject: params) else { return nil }
        request.httpBody = body
        do {
            let (data, response) = try await CertificateTrustHelper.sharedTrustingSession.data(for: request)
            guard let http = response as? HTTPURLResponse, 200..<300 ~= http.statusCode else { return nil }
            return (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["list"] as? [[String: Any]]
        } catch {
            return nil
        }
    }

    /// Read just the given `yyyy/MM` folders of a backup (a re-check of a few items
    /// has no business listing the other years). Keys match the full scan's.
    nonisolated func scanRemoteMonths(remote: String, path: String, months: [String],
                                      progress: PhotosScanProgress? = nil) async -> [String: DestinationFileInfo]? {
        guard await Rclone.getInstance().ensureServerRunning() else { return nil }
        var existing: [String: DestinationFileInfo] = [:]
        let base = path.isEmpty ? "\(remote):" : "\(remote):\(path)"
        // A year or month that was never written has no folder; that is "empty" only
        // when its parent says so. Any failure to list is a failure, never "empty".
        guard let top = await rcListDirectory(fs: base, recurse: false) else { return nil }
        let years = Set(top.compactMap { ($0["IsDir"] as? Bool) == true ? $0["Path"] as? String : nil })
        for (index, month) in months.enumerated() {
            progress?(existing.count, index, months.count)
            guard years.contains(String(month.prefix(4))) else { continue }
            let yearFs = "\(base)\(base.hasSuffix(":") ? "" : "/")\(month.prefix(4))"
            var listing: [[String: Any]]?
            for attempt in 1...3 {
                listing = await rcListDirectory(fs: "\(yearFs)/\(month.suffix(2))", recurse: true)
                if listing != nil { break }
                // Failed: is the month simply not there? The year's own listing says.
                guard let siblings = await rcListDirectory(fs: yearFs, recurse: false) else { continue }
                if !siblings.contains(where: { ($0["Path"] as? String) == String(month.suffix(2)) }) { break }
                try? await Task.sleep(nanoseconds: UInt64(attempt) * 1_000_000_000)
            }
            if listing == nil {
                guard let siblings = await rcListDirectory(fs: yearFs, recurse: false) else { return nil }
                if siblings.contains(where: { ($0["Path"] as? String) == String(month.suffix(2)) }) { return nil }
                continue
            }
            for item in listing ?? [] {
                guard let itemPath = item["Path"] as? String else { continue }
                let full = "\(month)/\(itemPath)"
                let key = DestinationKey.normalize(full)
                if itemPath.hasSuffix(".json") {
                    existing[DestinationSidecarKey.key(forLowercasedPath: key)] =
                        DestinationFileInfo(relativePath: full, fileSize: 0, modificationDate: nil, expectedFileSize: nil)
                } else if let size = (item["Size"] as? NSNumber)?.int64Value {
                    existing[key] = DestinationFileInfo(relativePath: full, fileSize: size, modificationDate: nil, expectedFileSize: nil)
                }
            }
        }
        progress?(existing.count, months.count, months.count)
        return existing
    }

    /// Fallback: Full recursive scan (original behavior).
    /// Returns nil if the remote cannot be accessed (caller should abort the backup).
    nonisolated func scanRemoteDestinationFilesFullRecursive(remote: String, path: String) async -> [String: DestinationFileInfo]? {
        var existingFiles: [String: DestinationFileInfo] = [:]

        let rcUrl = await Rclone.getInstance().getRcUrl().appendingPathComponent("operations/list")
        var request = URLRequest(url: rcUrl)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.timeoutInterval = 300  // 5 minute timeout for full recursive

        let password = Rclone.getInstance().sharedPassword
        if !password.isEmpty {
            let loginString = "\(defaultUser):\(password)"
            if let loginData = loginString.data(using: .utf8) {
                request.setValue("Basic \(loginData.base64EncodedString())", forHTTPHeaderField: "Authorization")
            }
        }

        let params: [String: Any] = [
            "fs": "\(remote):\(path)",
            "remote": "",
            "opt": [
                "recurse": true,
                "filesOnly": true,
                "noMimeType": true,
                "noModTime": false
            ]
        ]

        guard let jsonData = try? JSONSerialization.data(withJSONObject: params) else { return nil }
        request.httpBody = jsonData

        do {
            let (data, response) = try await CertificateTrustHelper.sharedTrustingSession.data(for: request)
            guard let httpResponse = response as? HTTPURLResponse, 200..<300 ~= httpResponse.statusCode else {
                print("❌ Remote listing returned HTTP \((response as? HTTPURLResponse)?.statusCode ?? -1) — remote may be inaccessible")
                return nil
            }

            if let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let list = json["list"] as? [[String: Any]] {
                let dateFormatter = ISO8601DateFormatter()
                dateFormatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]

                for item in list {
                    if let itemPath = item["Path"] as? String, itemPath.hasSuffix(".json") {
                        existingFiles[DestinationSidecarKey.key(forLowercasedPath: DestinationKey.normalize(itemPath))] =
                            DestinationFileInfo(relativePath: itemPath, fileSize: 0, modificationDate: nil, expectedFileSize: nil)
                    }
                    if let itemPath = item["Path"] as? String,
                       let size = item["Size"] as? Int64,
                       !itemPath.hasSuffix(".json") {
                        var modDate: Date? = nil
                        if let modTimeStr = item["ModTime"] as? String {
                            modDate = dateFormatter.date(from: modTimeStr)
                            if modDate == nil {
                                modDate = ISO8601DateFormatter().date(from: modTimeStr)
                            }
                        }
                        existingFiles[DestinationKey.normalize(itemPath)] = DestinationFileInfo(
                            relativePath: itemPath,
                            fileSize: size,
                            modificationDate: modDate,
                            expectedFileSize: nil
                        )
                    }
                }
                print("📂 Full recursive scan: found \(existingFiles.count) files")
            }
        } catch {
            print("❌ Error in full recursive scan: \(error.localizedDescription)")
            return nil
        }

        return existingFiles
    }

    /// Upload a local file to a remote destination using rclone
    /// Note: Caller should ensure server is running before calling this in a loop
    /// Upload one staged file. Returns nil on success, otherwise the reason —
    /// rclone's own error text when it gave one, so the activity log can say
    /// WHY instead of a bare "Failed to upload to remote".
    nonisolated func uploadToRemote(localFile: URL, remote: String, remotePath: String, rcBaseUrl: URL? = nil) async -> String? {
        // Use provided URL or get it (but skip server check - caller should verify once before batch uploads)
        let rcUrl: URL
        if let baseUrl = rcBaseUrl {
            rcUrl = baseUrl.appendingPathComponent("operations/copyfile")
        } else {
            rcUrl = await Rclone.getInstance().getRcUrl().appendingPathComponent("operations/copyfile")
        }
        var request = URLRequest(url: rcUrl)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")

        // Add basic auth
        let password = Rclone.getInstance().sharedPassword
        if !password.isEmpty {
            let user = defaultUser
            let loginString = "\(user):\(password)"
            if let loginData = loginString.data(using: .utf8) {
                request.setValue("Basic \(loginData.base64EncodedString())", forHTTPHeaderField: "Authorization")
            }
        }

        // dstFs is the remote ROOT and dstRemote the full path — the same shape
        // as manual uploads and the .pbsdb lock write. Rooting the Fs at the
        // date folder ("remote:Photos/2021/04/17") made rclone open a new Fs per
        // day, and on S3 that means HEAD-probing the folder key to see whether
        // it is really a file. Some S3-compatible providers (Volcengine TOS,
        // 7.0.10) answer that probe in a way that failed every photo upload
        // while manual uploads to the same remote worked; crypt inherits it.
        let params: [String: Any] = [
            "srcFs": localFile.deletingLastPathComponent().path,
            "srcRemote": localFile.lastPathComponent,
            "dstFs": "\(remote):",
            "dstRemote": remotePath.isEmpty ? localFile.lastPathComponent : "\(remotePath)/\(localFile.lastPathComponent)"
        ]

        guard let jsonData = try? JSONSerialization.data(withJSONObject: params) else {
            print("⚠️ Failed to serialize rclone upload request")
            return "Could not build the upload request"
        }
        request.httpBody = jsonData

        do {
            let (data, response) = try await CertificateTrustHelper.sharedTrustingSession.data(for: request)
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            guard 200..<300 ~= status else {
                // rclone RC errors are {"error": "...", "status": 500, ...}
                let rcloneError = (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["error"] as? String
                let reason = rcloneError.flatMap { $0.isEmpty ? nil : $0 } ?? "HTTP \(status)"
                print("⚠️ Failed to upload file: \(reason)")
                return reason
            }
            return nil
        } catch {
            print("⚠️ Error uploading file: \(error.localizedDescription)")
            return error.localizedDescription
        }
    }

    /// Create a directory on a remote using rclone
    nonisolated func createRemoteDirectory(remote: String, path: String) async -> Bool {
        let serverReady = await Rclone.getInstance().ensureServerRunning()
        guard serverReady else { return false }

        let rcUrl = await Rclone.getInstance().getRcUrl().appendingPathComponent("operations/mkdir")
        var request = URLRequest(url: rcUrl)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")

        let password = Rclone.getInstance().sharedPassword
        if !password.isEmpty {
            let user = defaultUser
            let loginString = "\(user):\(password)"
            if let loginData = loginString.data(using: .utf8) {
                request.setValue("Basic \(loginData.base64EncodedString())", forHTTPHeaderField: "Authorization")
            }
        }

        let params: [String: Any] = [
            "fs": "\(remote):\(path)",
            "remote": ""
        ]

        guard let jsonData = try? JSONSerialization.data(withJSONObject: params) else { return false }
        request.httpBody = jsonData

        do {
            let (_, response) = try await CertificateTrustHelper.sharedTrustingSession.data(for: request)
            return (response as? HTTPURLResponse)?.statusCode == 200
        } catch {
            return false
        }
    }

    // MARK: - Asset Export

    /// Export a single asset to the specified folder, returns URL and file size
    private nonisolated func exportAsset(_ asset: PHAsset, to folderPath: URL, filename: String, exportEdited: Bool) async -> (URL, Int64)? {
        let destinationURL = folderPath.appendingPathComponent(filename)

        // Check if file already exists (shouldn't happen due to pre-scan, but safety check)
        if FileManager.default.fileExists(atPath: destinationURL.path) {
            // Get existing file size
            if let attrs = try? FileManager.default.attributesOfItem(atPath: destinationURL.path),
               let size = attrs[.size] as? Int64 {
                print("⏭️ File already exists: \(filename)")
                return (destinationURL, size)
            }
            return (destinationURL, 0)
        }

        // EXACT BYTES FIRST. The resource is the file Photos holds; copying it
        // keeps everything a faithful restore depends on (a Live Photo still's
        // pairing identifier, the RAW's own data, the render Photos made).
        // PHImageManager below is the fallback for assets without the usual
        // resources.
        let resources = PHAssetResource.assetResources(for: asset)
        let wanted: [PHAssetResourceType] = exportEdited ? [.fullSizePhoto, .fullSizeVideo] : [.photo, .video]
        if let resource = resources.first(where: { wanted.contains($0.type) }),
           let size = await writeResource(resource, to: destinationURL) {
            print("✅ Exported: \(destinationURL.lastPathComponent) (\(size) bytes)")
            return (destinationURL, size)
        }

        // Request image/video data
        if asset.mediaType == .image {
            return await exportImage(asset, to: destinationURL, exportEdited: exportEdited)
        } else if asset.mediaType == .video {
            return await exportVideo(asset, to: destinationURL, exportEdited: exportEdited)
        }

        return nil
    }

    // MARK: - Adjustment Data Export

    /// Export adjustment data as Adjustments.plist (Apple Photos format)
    private nonisolated func exportAdjustmentData(asset: PHAsset, to folderPath: URL) async {
        guard asset.hasAdjustments else { return }

        let resources = PHAssetResource.assetResources(for: asset)

        // Find the adjustment data resource
        guard let adjustmentResource = resources.first(where: { $0.type == .adjustmentData }) else {
            print("⚠️ No adjustment data resource found for asset")
            return
        }

        let plistURL = folderPath.appendingPathComponent("Adjustments.plist")

        // Skip if already exists
        guard !FileManager.default.fileExists(atPath: plistURL.path) else { return }

        // Export adjustment data using PHAssetResourceManager
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let resourceManager = PHAssetResourceManager.default()
            let options = PHAssetResourceRequestOptions()
            options.isNetworkAccessAllowed = true

            resourceManager.writeData(for: adjustmentResource, toFile: plistURL, options: options) { error in
                if let error = error {
                    print("⚠️ Failed to export adjustment data: \(error.localizedDescription)")
                } else {
                    print("✅ Exported Adjustments.plist")
                }
                continuation.resume()
            }
        }
    }

    /// Export AAE (Apple Adjustment Envelope) files if present
    private nonisolated func exportAAEFiles(asset: PHAsset, to folderPath: URL) async {
        let resources = PHAssetResource.assetResources(for: asset)

        // Find any adjustment base photo or video resources (these may have AAE data)
        let aaeResources = resources.filter { resource in
            // AAE files are typically associated with adjustmentBasePhoto or adjustmentBaseVideo
            resource.type == .adjustmentBasePhoto ||
            resource.type == .adjustmentBaseVideo ||
            resource.type == .adjustmentBasePairedVideo
        }

        for resource in aaeResources {
            // Get original filename to create AAE filename
            let originalName = resource.originalFilename
            let baseName = (originalName as NSString).deletingPathExtension

            // AAE files have a specific naming pattern
            let aaeFilename = "\(baseName).AAE"
            let aaeURL = folderPath.appendingPathComponent(aaeFilename)

            // Skip if already exists
            guard !FileManager.default.fileExists(atPath: aaeURL.path) else { continue }

            // Check if there's adjustment data that should go into an AAE file
            // The adjustment data for sidecar AAE is often stored in a separate resource
            if let adjustmentResource = resources.first(where: { $0.type == .adjustmentData }) {
                await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                    let resourceManager = PHAssetResourceManager.default()
                    let options = PHAssetResourceRequestOptions()
                    options.isNetworkAccessAllowed = true

                    // Export to temporary location first, then check if it's AAE format
                    let tempURL = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".aae")

                    resourceManager.writeData(for: adjustmentResource, toFile: tempURL, options: options) { error in
                        if error == nil {
                            // Check if the file is valid XML/plist (AAE format)
                            if let data = try? Data(contentsOf: tempURL),
                               let content = String(data: data, encoding: .utf8),
                               content.contains("<?xml") || content.contains("<!DOCTYPE plist") {
                                // It's an AAE/plist file, copy to destination
                                try? FileManager.default.copyItem(at: tempURL, to: aaeURL)
                                print("✅ Exported \(aaeFilename)")
                            }
                            try? FileManager.default.removeItem(at: tempURL)
                        }
                        continuation.resume()
                    }
                }
            }
        }
    }

    // MARK: - Album Catalog

    /// Build the album catalog for this run on the Photos work queue.
    ///
    /// PHFetchResult lazily batch-fetches objects through NSXPCStore. That path
    /// crashes (_flattenPlist / CF_IS_OBJC) on arbitrary Swift cooperative-pool
    /// threads, and enumerating a large library on the main thread blocks it for
    /// minutes; the dedicated serial queue gives consistent affinity without
    /// either. Built on iOS too now — see PhotosAlbumCatalog for why the old
    /// per-asset lazy lookup had to go.
    private nonisolated func buildAlbumCatalog() async {
        print("📂 Building album catalog...")
        let catalog: PhotosAlbumCatalog = await withCheckedContinuation { continuation in
            photosWorkQueue.async {
                continuation.resume(returning: PhotosAlbumCatalog.build())
            }
        }
        await MainActor.run { self.albumCatalog = catalog }
        print("📂 Album catalog built with \(catalog.albums.count) albums")
    }

    // MARK: - Metadata Export

    /// Write the `<stem>.json` sidecar next to `mediaURL`.
    ///
    /// `layout` is the asset's resource layout when the caller already has it;
    /// otherwise it's derived here. Its entries become the format-2 manifest a
    /// restore uses to put the asset back together.
    nonisolated func exportMetadataSidecar(asset: PHAsset, filename: String, expectedSize: Int64, to mediaURL: URL,
                                           albumCatalog: PhotosAlbumCatalog,
                                           layout: PhotosBackupResourceLayout? = nil,
                                           includeEdits: Bool = true) async {
        let localIdentifier = asset.localIdentifier

        var location: PhotoLocation? = nil
        if let loc = asset.location {
            location = PhotoLocation(
                latitude: loc.coordinate.latitude,
                longitude: loc.coordinate.longitude,
                altitude: loc.altitude
            )
        }

        let resolvedLayout = layout ?? PhotosBackupResourceLayout.make(
            asset: asset, resources: PHAssetResource.assetResources(for: asset),
            originalFilename: filename, includeEdits: includeEdits)
        let cloudIdentifier = await withCheckedContinuation { continuation in
            photosWorkQueue.async {
                continuation.resume(returning: Self.cloudIdentifier(for: localIdentifier))
            }
        }
        let albumPaths = albumCatalog.userAlbumPaths(for: localIdentifier)

        var metadata = PhotoMetadata(
            localIdentifier: localIdentifier,
            originalFilename: filename,
            creationDate: asset.creationDate,
            modificationDate: asset.modificationDate,
            isFavorite: asset.isFavorite,
            mediaType: asset.mediaType == .image ? "photo" : "video",
            albums: albumCatalog.titles(for: localIdentifier),
            location: location,
            pixelWidth: asset.pixelWidth,
            pixelHeight: asset.pixelHeight,
            duration: asset.mediaType == .video ? asset.duration : nil,
            hasAdjustments: asset.hasAdjustments,
            burstIdentifier: asset.burstIdentifier,
            representsBurst: asset.representsBurst,
            expectedFileSize: expectedSize
        )
        metadata.formatVersion = PhotosBackupSidecar.currentFormatVersion
        metadata.cloudIdentifier = cloudIdentifier
        metadata.isHidden = asset.isHidden
        metadata.mediaSubtypes = Self.mediaSubtypeNames(asset.mediaSubtypes)
        metadata.albumPaths = albumPaths
        metadata.otherAlbums = albumCatalog.otherAlbumTitles(for: localIdentifier)
        metadata.resources = resolvedLayout.sidecarResources

        let sidecarURL = mediaURL.deletingPathExtension().appendingPathExtension("json")

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601

        do {
            let data = try encoder.encode(metadata)
            try data.write(to: sidecarURL)
        } catch {
            print("❌ Failed to export metadata: \(error)")
        }
    }

    /// Export image asset, returns URL and file size
    private nonisolated func exportImage(_ asset: PHAsset, to destinationURL: URL, exportEdited: Bool) async -> (URL, Int64)? {
        let options = PHImageRequestOptions()
        options.isNetworkAccessAllowed = true
        options.deliveryMode = .highQualityFormat
        options.isSynchronous = false

        if exportEdited {
            options.version = .current
        } else {
            options.version = .original
        }

        return await withCheckedContinuation { continuation in
            PHImageManager.default().requestImageDataAndOrientation(for: asset, options: options) { data, uti, orientation, info in
                if let data = data {
                    do {
                        try data.write(to: destinationURL)
                        let fileSize = Int64(data.count)
                        print("✅ Exported: \(destinationURL.lastPathComponent) (\(fileSize) bytes)")
                        continuation.resume(returning: (destinationURL, fileSize))
                    } catch {
                        print("❌ Failed to write image: \(error)")
                        continuation.resume(returning: nil)
                    }
                } else if let error = info?[PHImageErrorKey] as? Error {
                    print("❌ Failed to request image: \(error)")
                    continuation.resume(returning: nil)
                } else {
                    continuation.resume(returning: nil)
                }
            }
        }
    }

    /// Export video asset, returns URL and file size
    private nonisolated func exportVideo(_ asset: PHAsset, to destinationURL: URL, exportEdited: Bool) async -> (URL, Int64)? {
        let options = PHVideoRequestOptions()
        options.isNetworkAccessAllowed = true
        options.deliveryMode = .highQualityFormat

        if exportEdited {
            options.version = .current
        } else {
            options.version = .original
        }

        return await withCheckedContinuation { continuation in
            PHImageManager.default().requestAVAsset(forVideo: asset, options: options) { avAsset, audioMix, info in
                guard let urlAsset = avAsset as? AVURLAsset else {
                    print("❌ Failed to get video URL asset")
                    continuation.resume(returning: nil)
                    return
                }

                do {
                    try FileManager.default.copyItem(at: urlAsset.url, to: destinationURL)

                    // Get file size after copy
                    let attrs = try FileManager.default.attributesOfItem(atPath: destinationURL.path)
                    let fileSize = attrs[.size] as? Int64 ?? 0

                    print("✅ Exported video: \(destinationURL.lastPathComponent) (\(fileSize) bytes)")
                    continuation.resume(returning: (destinationURL, fileSize))
                } catch {
                    print("❌ Failed to copy video: \(error)")
                    continuation.resume(returning: nil)
                }
            }
        }
    }

    /// Export a Live Photo's motion component (the `.pairedVideo` resource), returns URL and file size.
    /// Unlike `exportVideo`, this reads a resource directly via `PHAssetResourceManager` rather than
    /// requesting an `AVAsset` — a Live Photo's video track isn't reachable through `requestAVAsset`.
    private nonisolated func exportPairedVideo(_ asset: PHAsset, to folderPath: URL, filename: String) async -> (URL, Int64)? {
        let destinationURL = folderPath.appendingPathComponent(filename)

        if FileManager.default.fileExists(atPath: destinationURL.path) {
            if let attrs = try? FileManager.default.attributesOfItem(atPath: destinationURL.path),
               let size = attrs[.size] as? Int64 {
                return (destinationURL, size)
            }
            return (destinationURL, 0)
        }

        let resources = PHAssetResource.assetResources(for: asset)
        guard let pairedVideoResource = resources.first(where: { $0.type == .pairedVideo }) else {
            return nil
        }

        do {
            try FileManager.default.createDirectory(at: folderPath, withIntermediateDirectories: true)
        } catch {
            print("⚠️ Failed to create directory for Live Photo video: \(error)")
        }

        return await withCheckedContinuation { continuation in
            let resourceManager = PHAssetResourceManager.default()
            let options = PHAssetResourceRequestOptions()
            options.isNetworkAccessAllowed = true

            resourceManager.writeData(for: pairedVideoResource, toFile: destinationURL, options: options) { error in
                if let error = error {
                    print("❌ Failed to export Live Photo video: \(error.localizedDescription)")
                    continuation.resume(returning: nil)
                    return
                }
                let attrs = try? FileManager.default.attributesOfItem(atPath: destinationURL.path)
                let fileSize = attrs?[.size] as? Int64 ?? 0
                print("✅ Exported Live Photo video: \(destinationURL.lastPathComponent) (\(fileSize) bytes)")
                continuation.resume(returning: (destinationURL, fileSize))
            }
        }
    }

    // MARK: - Cancel

    func cancelExport() {
        print("🛑 PhotosBackupManager.cancelExport() called")
        backupCancelled = true
        exportTask?.cancel()
        exportTask = nil
        isExporting = false
    }

    /// Check if backup has been cancelled (for use by internal tasks)
    nonisolated func isBackupCancelled() async -> Bool {
        await backupCancelled
    }

    // MARK: - Statistics

    func getPhotoLibraryStats() async -> (photos: Int, videos: Int, total: Int) {
        guard authorizationStatus == .authorized || authorizationStatus == .limited else {
            return (0, 0, 0)
        }

        let photoOptions = PHFetchOptions()
        photoOptions.predicate = NSPredicate(format: "mediaType == %d", PHAssetMediaType.image.rawValue)
        let photos = PHAsset.fetchAssets(with: photoOptions)

        let videoOptions = PHFetchOptions()
        videoOptions.predicate = NSPredicate(format: "mediaType == %d", PHAssetMediaType.video.rawValue)
        let videos = PHAsset.fetchAssets(with: videoOptions)

        return (photos.count, videos.count, photos.count + videos.count)
    }

    /// Delete a file from a remote destination
    nonisolated func deleteRemoteFile(remote: String, path: String) async -> Bool {
        print("🗑️ Deleting remote file: \(remote):\(path)")

        let result = await Task.detached {
            let remotePath = "\(remote):\(path)"
            let error = Rclone.getInstance().deleteFileNative(remotePath: remotePath, isDir: false)
            return error == nil
        }.value

        if result {
            print("✅ Successfully deleted remote file: \(path)")
        } else {
            print("❌ Failed to delete remote file: \(path)")
        }

        return result
    }

    /// Every other file a deleted asset left in the backup, from its format-2
    /// sidecar: its manifest entries plus the sidecar itself. Empty for a
    /// format-1 asset — without a manifest there's no safe way to tell its
    /// companions from a different photo that happens to share the name.
    nonisolated func deletionCompanions(
        for entry: PhotosBackupSQLiteStore.StoredEntry,
        remote: String?, basePath: String, localRoot: URL?
    ) async -> [String] {
        // The recorded path may be the edited render inside "<stem> Edits/";
        // the sidecar always sits next to the original in the day folder.
        var dayFolder = (entry.path as NSString).deletingLastPathComponent
        if (dayFolder as NSString).lastPathComponent.hasSuffix(PhotosAssetBundleResolver.editsFolderSuffix) {
            dayFolder = (dayFolder as NSString).deletingLastPathComponent
        }
        let stem = (entry.originalFilename as NSString).deletingPathExtension
        let sidecarRelative = dayFolder.isEmpty ? "\(stem).json" : "\(dayFolder)/\(stem).json"

        let data: Data?
        if let localRoot {
            data = try? Data(contentsOf: localRoot.appendingPathComponent(sidecarRelative))
        } else if let remote {
            let tmp = FileManager.default.temporaryDirectory
                .appendingPathComponent("deleted-sidecar-\(UUID().uuidString).json")
            defer { try? FileManager.default.removeItem(at: tmp) }
            let remotePath = basePath.isEmpty ? sidecarRelative : "\(basePath)/\(sidecarRelative)"
            do {
                try await DirectRcloneInterface.shared.downloadFile(
                    remote: remote, remotePath: remotePath, localPath: tmp.path)
                data = try? Data(contentsOf: tmp)
            } catch {
                data = nil
            }
        } else {
            data = nil
        }
        guard let data, let sidecar = PhotosBackupSidecar.parse(data),
              sidecar.formatVersion >= 2, !sidecar.resources.isEmpty,
              sidecar.localIdentifier == nil || sidecar.localIdentifier == entry.identifier
                || sidecar.localIdentifier?.hasPrefix(entry.identifier) == true else {
            return []
        }
        let files = sidecar.resources.map { dayFolder.isEmpty ? $0.filename : "\(dayFolder)/\($0.filename)" }
        return files + [sidecarRelative]
    }

    /// Delete a file from a local destination
    nonisolated func deleteLocalFile(at url: URL) async -> Bool {
        print("🗑️ Deleting local file: \(url.path)")

        do {
            try FileManager.default.removeItem(at: url)
            print("✅ Successfully deleted local file: \(url.lastPathComponent)")
            return true
        } catch {
            print("❌ Failed to delete local file: \(url.lastPathComponent) - \(error.localizedDescription)")
            return false
        }
    }
}

// MARK: - Errors

enum PhotosBackupError: LocalizedError {
    case notAuthorized
    case exportFailed(String)
    case cancelled
    case invalidDestination
    case remoteAccessFailed(String)
    /// The remote `.pbsdb.lock` could not be acquired this run (held by another
    /// device, race verification lost, rclone unreachable, etc.). ScheduledSync
    /// suppresses notifications for the first few of these in a row — they're
    /// usually transient and resolve on the next scheduled tick.
    case lockAcquisitionFailed(String)

    var errorDescription: String? {
        switch self {
        case .notAuthorized:
            return "Photos library access not authorized. Please grant access in Settings."
        case .exportFailed(let reason):
            return "Export failed: \(reason)"
        case .cancelled:
            return "Export was cancelled"
        case .invalidDestination:
            return "Invalid destination: either local URL or remote must be specified"
        case .remoteAccessFailed(let reason):
            return reason
        case .lockAcquisitionFailed(let reason):
            return "Could not acquire backup lock: \(reason)"
        }
    }
}
