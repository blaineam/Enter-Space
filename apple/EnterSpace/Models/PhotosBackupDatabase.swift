//
//  PhotosBackupDatabase.swift
//  Enter Space
//
//  SQLite-backed photos-backup database (`.pbsdb`). Replaces the legacy
//  in-memory `.pbson` JSON layout, which pinned tens to hundreds of MB
//  of identifier/path Sets in RAM during sync.
//
//  The legacy `PhotosBackupDatabase` JSON struct below is retained ONLY
//  to migrate existing destinations from `.pbson` -> `.pbsdb`. Once the
//  migration runs, `.pbson` is no longer read.
//

import Foundation
import SQLite3

/// A single backed-up photo. Same field set as before so existing call
/// sites work unchanged.
struct PhotosBackupEntry: Codable {
    let path: String
    let exportedDate: Date
    let fileSize: Int64
    let originalFilename: String
    let mediaType: String

    init(path: String, exportedDate: Date = Date(), fileSize: Int64,
         originalFilename: String, mediaType: String) {
        self.path = path
        self.exportedDate = exportedDate
        self.fileSize = fileSize
        self.originalFilename = originalFilename
        self.mediaType = mediaType
    }
}

/// Legacy JSON database — read-only at this point. Used solely to migrate
/// from `.pbson` to `.pbsdb` the first time a sync runs after this update.
struct PhotosBackupDatabase: Codable {
    static let legacyFilename = ".pbson"
    static let legacySqlitePath = "db/pba.sqlite"

    var version: Int = 1
    var lastUpdated: Date = Date()
    var syncId: UUID?
    var entries: [String: PhotosBackupEntry]
    var allPaths: Set<String>?

    init(syncId: UUID? = nil) {
        self.syncId = syncId
        self.entries = [:]
        self.allPaths = []
    }

    static func load(from url: URL) throws -> PhotosBackupDatabase {
        let data = try Data(contentsOf: url)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(PhotosBackupDatabase.self, from: data)
    }
}

/// Thread-safe wrapper for backup database operations. Internally backed
/// by a SQLite file rather than an in-memory dict, so the working set is
/// just the SQLite page cache instead of the entire library's identifiers.
actor BackupDatabaseSession {
    private let store: PhotosBackupSQLiteStore
    private let localPath: URL
    private var entriesSinceLastSave: Int = 0
    private var entriesSinceLastUpload: Int = 0
    private let saveInterval: Int = 100   // checkpoint WAL every N entries
    private let uploadInterval: Int = 200 // upload to remote every N entries

    /// Wall-clock backstop for the count-based upload above.
    ///
    /// A COUNT ALONE LOSES EVERYTHING ON AN INTERRUPTED RUN. `.pbsdb` is the
    /// record of what has already been backed up, and it only reaches the
    /// destination after 200 new entries. A run that is killed before then —
    /// iOS suspending or watchdog-killing the app — uploads nothing, so the
    /// NEXT run reads a stale database, concludes those photos were never
    /// backed up, and re-uploads them. That loop is self-sustaining: it never
    /// gets far enough to save, so it never stops starting over.
    ///
    /// Observed on 2026-08-22: 86 successful exports and ZERO database uploads
    /// in a 25-minute window, because 86 < 200. The library was being
    /// re-queued in full on every launch.
    ///
    /// 90s bounds the loss to something a run can actually reach. Uploading
    /// `.pbsdb` is one file, so the cost of doing it a bit more often is small
    /// next to re-sending the photo library.
    private var lastUploadAt: Date = .distantPast
    private let uploadMaxAge: TimeInterval = 90

    private var databaseManager: PhotosBackupDatabaseManager?
    private var destinationRemote: String?
    private var destinationPath: String = ""

    init(store: PhotosBackupSQLiteStore, localPath: URL) {
        self.store = store
        self.localPath = localPath
    }

    func configurePeriodicUpload(databaseManager: PhotosBackupDatabaseManager,
                                 remote: String?, path: String) {
        self.databaseManager = databaseManager
        self.destinationRemote = remote
        self.destinationPath = path
    }

    // MARK: - Per-asset queries (replace old Set-based preload)

    /// Single-row PRIMARY KEY lookup. Cheap even with millions of rows;
    /// the entire identifier set never needs to live in RAM.
    func hasIdentifier(_ identifier: String) async -> Bool {
        await store.hasIdentifier(identifier)
    }

    func hasPath(_ path: String) async -> Bool {
        await store.hasPath(path)
    }

    // MARK: - Mutations

    func addEntry(_ entry: PhotosBackupEntry, forLocalIdentifier identifier: String) async {
        await store.addEntry(
            identifier: identifier,
            path: entry.path,
            fileSize: entry.fileSize,
            originalFilename: entry.originalFilename,
            mediaType: entry.mediaType,
            exportedAt: entry.exportedDate
        )
        entriesSinceLastSave += 1
        entriesSinceLastUpload += 1

        if entriesSinceLastSave >= saveInterval {
            await store.checkpoint()
            entriesSinceLastSave = 0
        }
        // Either trigger is enough: enough entries, or enough time. The clock
        // is what makes progress survive a run that never reaches 200.
        let staleByTime = entriesSinceLastUpload > 0
            && Date().timeIntervalSince(lastUploadAt) >= uploadMaxAge
        // Suspension is the other deadline that matters, but this file also
        // builds into the File Provider extension, which does not compile
        // AppSuspensionGate. The app-side manager calls `flushToRemote()` on
        // suspension instead — see PhotosBackupManager.
        if entriesSinceLastUpload >= uploadInterval || staleByTime {
            await uploadToRemote()
            entriesSinceLastUpload = 0
        }
    }

    /// Bulk insert under a single transaction — every periodic upload from
    /// the checker's path-match collection runs through this.
    func addEntriesBatch(_ batch: [(identifier: String, entry: PhotosBackupEntry)]) async {
        let prepared = batch.map { (identifier, entry) in
            PhotosBackupSQLiteStore.BatchEntry(
                identifier: identifier,
                path: entry.path,
                fileSize: entry.fileSize,
                originalFilename: entry.originalFilename,
                mediaType: entry.mediaType,
                exportedAt: entry.exportedDate
            )
        }
        await store.addEntriesBatch(prepared)

        // Counted like single inserts. This path used to update NOTHING, so a
        // bulk import could write tens of thousands of rows and still never
        // trigger an upload — the 2026-08-22 log shows "Imported 16960 scanned
        // paths into .pbsdb path index" followed by no database upload at all,
        // and the very next run read 0 tracked entries again.
        //
        // A rebuilt path index is the MOST valuable thing to persist: it is
        // the work that just proved which files already exist at the
        // destination, and losing it is what re-queues the whole library.
        entriesSinceLastSave += prepared.count
        entriesSinceLastUpload += prepared.count
        if entriesSinceLastSave >= saveInterval {
            await store.checkpoint()
            entriesSinceLastSave = 0
        }
        let staleByTime = entriesSinceLastUpload > 0
            && Date().timeIntervalSince(lastUploadAt) >= uploadMaxAge
        if entriesSinceLastUpload >= uploadInterval || staleByTime {
            await uploadToRemote()
            entriesSinceLastUpload = 0
        }
    }

    // MARK: - Backup format

    func assetFormatSignature(_ identifier: String) async -> String? {
        await store.assetFormatSignature(identifier: identifier)
    }

    func pathOwner(_ path: String) async -> String? {
        await store.pathOwner(path)
    }

    func recordedFileSize(identifier: String, path: String) async -> Int64? {
        await store.recordedFileSize(identifier: identifier, path: path)
    }

    /// Mark `identifier` as an asset of this device's library (see
    /// `PhotosBackupSQLiteStore.claimEntry`). Written once per asset; later
    /// runs only read.
    func claimIfNeeded(_ identifier: String, deviceID: String) async {
        guard await store.entryDevice(identifier: identifier) != deviceID else { return }
        await store.claimEntry(identifier: identifier, deviceID: deviceID)
        entriesSinceLastUpload += 1
    }

    func entryDevice(_ identifier: String) async -> String? {
        await store.entryDevice(identifier: identifier)
    }

    /// Record that an asset now has the current backup layout. Counted like
    /// an entry so a long migration reaches the destination as it goes: a run
    /// killed halfway resumes where it stopped instead of starting over.
    func markAssetFormat(_ identifier: String, signature: String) async {
        await store.setAssetFormatSignature(identifier: identifier, signature: signature)
        entriesSinceLastSave += 1
        entriesSinceLastUpload += 1
        if entriesSinceLastSave >= saveInterval {
            await store.checkpoint()
            entriesSinceLastSave = 0
        }
        let staleByTime = entriesSinceLastUpload > 0
            && Date().timeIntervalSince(lastUploadAt) >= uploadMaxAge
        if entriesSinceLastUpload >= uploadInterval || staleByTime {
            await uploadToRemote()
            entriesSinceLastUpload = 0
        }
    }

    func clearAllEntries() async {
        await store.clearAll()
    }

    /// Flush the WAL to the main DB file. Call before uploading so the
    /// upload sees a consistent snapshot.
    func saveDatabase() async {
        await store.checkpoint()
    }

    func count() async -> Int {
        await store.count()
    }

    /// Snapshot all entries — used only by the (opt-in) deletion-sync path
    /// to find orphans. Not on the hot per-asset check path.
    func allEntries() async -> [PhotosBackupSQLiteStore.StoredEntry] {
        await store.allEntries()
    }

    func removeEntry(forLocalIdentifier identifier: String) async {
        await store.removeEntry(identifier: identifier)
    }

    func getLocalPath() -> URL { localPath }

    func getStats() async -> (total: Int, photos: Int, videos: Int) {
        // Count is enough for now; the photo/video split was only used in
        // log lines and isn't worth a second query per stat call.
        let total = await store.count()
        return (total, total, 0)
    }

    private func uploadToRemote() async {
        guard let manager = databaseManager else { return }
        await store.checkpoint()
        // Stamped even on failure. Otherwise a destination that is refusing
        // uploads makes every subsequent entry look overdue, and the run
        // retries the whole database on each one.
        lastUploadAt = Date()
        let success = await manager.uploadDatabase(
            fromLocalPath: localPath,
            toRemote: destinationRemote,
            path: destinationPath
        )
        if !success {
            print("⚠️ Periodic upload of .pbsdb failed")
        }
    }

    /// Force the database to the destination now, whatever the counters say.
    ///
    /// For the end of a run and for anything that knows the process is about
    /// to lose the CPU. Cheap to call when there is nothing pending.
    func flushToRemote() async {
        guard entriesSinceLastUpload > 0 else { return }
        await uploadToRemote()
        entriesSinceLastUpload = 0
    }
}

/// Errors this layer raises on its own.
///
/// Deliberately declared HERE rather than reusing `PhotosBackupError`: that
/// type lives in PhotosBackupManager.swift, which is not a member of the File
/// Provider extension or EnterSpaceFilesUI — both of which DO compile this
/// file. Referencing it built fine for the app and broke those two targets.
enum PhotosBackupDatabaseError: LocalizedError {
    /// We could not establish whether a photo-backup database exists.
    case existenceIndeterminate(String)

    var errorDescription: String? {
        switch self {
        case .existenceIndeterminate(let detail): return detail
        }
    }
}

/// Manages download/upload of the `.pbsdb` SQLite file to/from the
/// destination remote. Includes one-shot migration from the legacy
/// `.pbson` JSON format.
actor PhotosBackupDatabaseManager {
    private lazy var databaseSession: URLSession = {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 300
        config.timeoutIntervalForResource = 600
        config.waitsForConnectivity = false
        // .pbsdb upload/download goes through the loopback RC over HTTPS;
        // attach the self-signed-cert trust delegate so it isn't rejected.
        return URLSession(
            configuration: config,
            delegate: SelfSignedCertificateTrustDelegate(),
            delegateQueue: nil
        )
    }()

    private func localCacheDirectory() -> URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        let dir = appSupport.appendingPathComponent("PhotosBackupDatabaseCache", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    func localCachePath(forSyncId syncId: UUID) -> URL {
        localCacheDirectory().appendingPathComponent("PhotosBackupDB-\(syncId.uuidString).pbsdb")
    }

    private func authHeader() -> String? {
        let password = Rclone.getInstance().sharedPassword
        guard !password.isEmpty,
              let data = "\(defaultUser):\(password)".data(using: .utf8) else { return nil }
        return "Basic \(data.base64EncodedString())"
    }

    /// Download `.pbsdb` from the remote into a local file. If `.pbsdb` is
    /// absent but `.pbson` (legacy JSON) exists, the JSON is downloaded
    /// and converted into a fresh SQLite file at `localTempPath`.
    /// Returns the local path to a usable SQLite file, or nil if nothing
    /// could be obtained.
    /// Throws when it cannot establish whether a database exists — see the
    /// refusal at the end of the remote branch. Returning nil is reserved for
    /// "there genuinely is not one", which is safe and means a fresh start.
    func downloadDatabase(fromRemote remote: String?, path: String,
                          syncId: UUID? = nil) async throws -> URL? {
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("PhotosBackupDB-\(UUID().uuidString).pbsdb")

        if let remote = remote {
            let rclone = Rclone.getInstance()
            guard await rclone.ensureServerRunning() else {
                print("⚠️ Rclone server not running; cannot download .pbsdb")
                return nil
            }

            let dbRemote = path.isEmpty
                ? PhotosBackupSQLiteStore.filename
                : "\(path)/\(PhotosBackupSQLiteStore.filename)"

            // 1. Try the new SQLite file first.
            let probe = await probeRemote(remote: remote, remotePath: dbRemote)
            if probe != .absent {
                // Attempted on `.unknown` too: a stat that failed says nothing
                // about whether the file is there, and a successful copy
                // settles the question far better than a second stat would.
                if await copyFromRemote(remote: remote, srcRemote: dbRemote, to: tmp) {
                    if let id = syncId { saveToLocalCache(fromPath: tmp, syncId: id) }
                    return tmp
                }
            }

            // 2. Fall back to migrating the legacy .pbson JSON.
            if let migrated = await migrateLegacyPBSON(remote: remote, path: path, into: tmp) {
                if let id = syncId { saveToLocalCache(fromPath: migrated, syncId: id) }
                return migrated
            }

            // 3. Local cache as last resort (offline, network blip, etc).
            if let id = syncId {
                let cache = localCachePath(forSyncId: id)
                if FileManager.default.fileExists(atPath: cache.path) {
                    do {
                        try FileManager.default.copyItem(at: cache, to: tmp)
                        return tmp
                    } catch {
                        print("⚠️ Failed to load .pbsdb from local cache: \(error)")
                    }
                }
            }

            // NOTHING WORKED. Whether that is safe depends entirely on WHY.
            //
            // `.absent` is a fresh destination: there is genuinely no database,
            // an empty one is correct, and the run should proceed.
            //
            // `.unknown` means we never established anything. Returning nil
            // here hands the caller an empty database, which reads as "nothing
            // has ever been backed up" — and re-uploads the entire photo
            // library over someone's cellular connection. Refuse instead. The
            // caller already aborts this way when a destination scan fails, for
            // exactly this reason.
            if probe == .unknown {
                throw PhotosBackupDatabaseError.existenceIndeterminate(
                    "Could not determine whether a photo-backup database exists on '\(remote)'. "
                    + "Refusing to continue: treating this as an empty database would re-upload "
                    + "every photo. Check the remote is reachable and try again."
                )
            }
            return nil
        }

        // Local-destination path: copy directly from the destination dir.
        let localDB = URL(fileURLWithPath: path).appendingPathComponent(PhotosBackupSQLiteStore.filename)
        if FileManager.default.fileExists(atPath: localDB.path) {
            try? FileManager.default.copyItem(at: localDB, to: tmp)
            return tmp
        }
        // Migrate from local-destination .pbson if present.
        let localJSON = URL(fileURLWithPath: path).appendingPathComponent(PhotosBackupDatabase.legacyFilename)
        if FileManager.default.fileExists(atPath: localJSON.path) {
            do {
                let store = try PhotosBackupSQLiteStore(at: tmp)
                let imported = try await store.importFromJSON(at: localJSON)
                print("📦 Migrated \(imported) entries from local .pbson to .pbsdb")
                return tmp
            } catch {
                print("⚠️ Local .pbson migration failed: \(error)")
            }
        }
        return nil
    }

    /// Upload the local SQLite file to the destination. Caller must already
    /// hold the remote lock (see `PhotosBackupLock`).
    func uploadDatabase(fromLocalPath localPath: URL, toRemote remote: String?,
                        path: String, syncId: UUID? = nil) async -> Bool {
        guard FileManager.default.fileExists(atPath: localPath.path) else {
            print("⚠️ .pbsdb not found at \(localPath.path)")
            return false
        }

        if let id = syncId { saveToLocalCache(fromPath: localPath, syncId: id) }

        if let remote = remote {
            let rclone = Rclone.getInstance()
            guard await rclone.ensureServerRunning() else { return false }

            let dbRemote = path.isEmpty
                ? PhotosBackupSQLiteStore.filename
                : "\(path)/\(PhotosBackupSQLiteStore.filename)"
            return await copyToRemote(localPath: localPath, remote: remote, dstRemote: dbRemote)
        }

        let dst = URL(fileURLWithPath: path).appendingPathComponent(PhotosBackupSQLiteStore.filename)
        do {
            if FileManager.default.fileExists(atPath: dst.path) {
                try FileManager.default.removeItem(at: dst)
            }
            try FileManager.default.copyItem(at: localPath, to: dst)
            return true
        } catch {
            print("⚠️ Failed to copy .pbsdb to local destination: \(error)")
            return false
        }
    }

    func saveToLocalCache(fromPath localPath: URL, syncId: UUID) {
        let dst = localCachePath(forSyncId: syncId)
        do {
            if FileManager.default.fileExists(atPath: dst.path) {
                try FileManager.default.removeItem(at: dst)
            }
            try FileManager.default.copyItem(at: localPath, to: dst)
        } catch {
            print("⚠️ Failed to update local .pbsdb cache: \(error)")
        }
    }

    // MARK: - Private rclone helpers

    /// What a stat was able to establish. The third case is the whole point.
    ///
    /// This used to return `Bool`, and every failure — a network blip, a 500, a
    /// body that would not parse — came back `false`, i.e. "the database is not
    /// there". That is the most dangerous possible reading: `.pbsdb` is the
    /// record of everything already backed up, so "not there" means "nothing
    /// has ever been uploaded", and the run re-uploads the ENTIRE photo
    /// library.
    ///
    /// rclone gives us enough to tell these apart and we were throwing it away.
    /// `operations/stat` answers HTTP 200 with `item: null` when the file is
    /// genuinely absent (`StatJSON` returns nil,nil for ErrorObjectNotFound)
    /// and only fails the request on a real error. So absent and broken are
    /// distinguishable — they just have to be kept apart.
    enum RemoteFileProbe {
        /// rclone answered, and the file is there.
        case present
        /// rclone answered, definitively: no such file. A fresh destination.
        case absent
        /// We could not find out. NEVER treat this as `absent`.
        case unknown
    }

    private func probeRemote(remote: String, remotePath: String) async -> RemoteFileProbe {
        let rclone = Rclone.getInstance()
        let url = await rclone.getRcUrl().appendingPathComponent("operations/stat")
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if let auth = authHeader() { req.setValue(auth, forHTTPHeaderField: "Authorization") }
        let body: [String: Any] = ["fs": "\(remote):", "remote": remotePath]
        req.httpBody = try? JSONSerialization.data(withJSONObject: body)
        guard let (data, response) = try? await databaseSession.data(for: req),
              let http = response as? HTTPURLResponse else {
            return .unknown
        }
        guard http.statusCode == 200,
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            // A 500 here is rclone reporting that the stat FAILED, not that the
            // file is missing. One NAS answers path stats with a status code
            // outside the range SFTP defines, which surfaces exactly this way —
            // and used to be read as "no database, upload everything".
            return .unknown
        }
        // Key present and null => rclone looked and found nothing.
        if json["item"] is [String: Any] { return .present }
        if json.keys.contains("item") { return .absent }
        return .unknown
    }

    private func copyFromRemote(remote: String, srcRemote: String, to localPath: URL) async -> Bool {
        let rclone = Rclone.getInstance()
        let url = await rclone.getRcUrl().appendingPathComponent("operations/copyfile")
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if let auth = authHeader() { req.setValue(auth, forHTTPHeaderField: "Authorization") }
        req.timeoutInterval = 600
        let body: [String: Any] = [
            "srcFs": "\(remote):",
            "srcRemote": srcRemote,
            "dstFs": localPath.deletingLastPathComponent().path,
            "dstRemote": localPath.lastPathComponent
        ]
        req.httpBody = try? JSONSerialization.data(withJSONObject: body)
        guard let (_, response) = try? await databaseSession.data(for: req),
              let http = response as? HTTPURLResponse, http.statusCode == 200 else {
            return false
        }
        return FileManager.default.fileExists(atPath: localPath.path)
    }

    private func copyToRemote(localPath: URL, remote: String, dstRemote: String) async -> Bool {
        let rclone = Rclone.getInstance()
        let url = await rclone.getRcUrl().appendingPathComponent("operations/copyfile")
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if let auth = authHeader() { req.setValue(auth, forHTTPHeaderField: "Authorization") }
        req.timeoutInterval = 600
        let body: [String: Any] = [
            "srcFs": localPath.deletingLastPathComponent().path,
            "srcRemote": localPath.lastPathComponent,
            "dstFs": "\(remote):",
            "dstRemote": dstRemote
        ]
        req.httpBody = try? JSONSerialization.data(withJSONObject: body)
        do {
            let (_, response) = try await databaseSession.data(for: req)
            if let http = response as? HTTPURLResponse, http.statusCode == 200 {
                return true
            }
            let status = (response as? HTTPURLResponse)?.statusCode ?? -1
            print("⚠️ .pbsdb upload failed (status \(status))")
            return false
        } catch {
            print("⚠️ .pbsdb upload failed: \(error)")
            return false
        }
    }

    /// One-shot migration of legacy `.pbson` JSON into a fresh SQLite file.
    /// On success, returns the local SQLite path. Does NOT delete the
    /// remote `.pbson` — keep it as a safety net for one cycle.
    private func migrateLegacyPBSON(remote: String, path: String, into localSQLite: URL) async -> URL? {
        let pbsonRemote = path.isEmpty
            ? PhotosBackupDatabase.legacyFilename
            : "\(path)/\(PhotosBackupDatabase.legacyFilename)"

        // `.unknown` falls through to an attempted copy for the same reason as
        // the .pbsdb path above: only `.absent` is a real answer.
        guard await probeRemote(remote: remote, remotePath: pbsonRemote) != .absent else { return nil }

        let pbsonLocal = FileManager.default.temporaryDirectory
            .appendingPathComponent("legacy-pbson-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: pbsonLocal) }

        guard await copyFromRemote(remote: remote, srcRemote: pbsonRemote, to: pbsonLocal) else {
            return nil
        }

        do {
            let store = try PhotosBackupSQLiteStore(at: localSQLite)
            let imported = try await store.importFromJSON(at: pbsonLocal)
            await store.checkpoint()
            print("📦 Migrated \(imported) entries from .pbson to .pbsdb")
            return localSQLite
        } catch {
            print("⚠️ .pbson → .pbsdb migration failed: \(error)")
            return nil
        }
    }
}
