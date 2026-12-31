//
//  VersioningMaintenanceManager.swift
//  EnterSpaceShared
//
//  Handles automatic cleanup of versioned files based on retention and size limits
//
//  RETENTION IS NOT ALLOWED TO MAKE A FILE UNRECOVERABLE
//  ----------------------------------------------------
//  `performRetentionCleanup` used to be four lines of logic: list the dated
//  directories under the backup dir, parse a date out of each name, and purge
//  every one older than N days. It had no concept of what those directories
//  CONTAINED, which meant it could not distinguish
//
//     "this is the June copy of a file that's still sitting in the live
//      destination and in eleven newer snapshots"        — safe to delete
//
//  from
//
//     "this is the ONLY remaining copy of a file the user deleted in June"
//                                                        — deleting it is the
//                                                          data loss the backup
//                                                          existed to prevent
//
//  and it treated both the same. A user who deleted something by mistake and
//  came looking for it 31 days later found the version history had helpfully
//  cleaned it up. Worse, it was silent: nothing recorded that a version had
//  ever been there, so Time Portal showed an empty history rather than
//  "a version existed here and was pruned".
//
//  The rule now is: a dated directory is purged only once every path inside it
//  is proven to survive somewhere else — the live destination, or a snapshot
//  we are keeping. Anything else is kept, past its retention window or not.
//  Retention reclaims space; it does not get to destroy the last copy.
//

import Foundation

/// Manages versioning retention and storage limit enforcement
public class VersioningMaintenanceManager {
    public static let shared = VersioningMaintenanceManager()

    private let maintenanceQueue = DispatchQueue(label: "com.enterspace.versioning.maintenance", qos: .utility)
    private var lastMaintenanceDate: [String: Date] = [:]  // remoteName -> last maintenance date
    /// Backup dirs with a retention pass in flight. A first pass over a large
    /// history can outlast the interval between syncs.
    private var retentionInFlight: Set<String> = []
    private let inFlightLock = NSLock()
    private let minimumMaintenanceInterval: TimeInterval = 3600  // 1 hour minimum between maintenance runs

    private init() {}

    // MARK: - Public API

    /// Perform versioning maintenance for a scheduled sync after completion
    /// - Parameters:
    ///   - sync: The scheduled sync that completed
    ///   - rcloneInterface: Interface for rclone operations
    ///   - syncID: identifies this sync in `BackupCatalog`. Optional only so
    ///     older callers keep compiling; without it retention cannot mark
    ///     pruned versions in the catalog and falls back to live listings for
    ///     its safety analysis.
    ///   - destinationFs: the sync's live destination as an rclone fs string.
    ///     This is the primary evidence that a versioned file still exists
    ///     somewhere — without it, retention can prove almost nothing and
    ///     deliberately keeps more than it deletes.
    public func performMaintenanceAfterSync(
        syncName: String,
        remoteName: String,
        backupDirPath: String?,
        retentionDays: Int?,
        sizeLimit: String?,
        syncID: UUID? = nil,
        destinationFs: String? = nil
    ) async {
        guard let backupPath = backupDirPath, !backupPath.isEmpty else { return }

        // Check if retention or size limit is configured
        guard (retentionDays != nil && retentionDays! > 0) || (sizeLimit != nil && !sizeLimit!.isEmpty) else {
            return
        }

        print("[VersioningMaintenance] Starting maintenance for sync '\(syncName)' on remote '\(remoteName)'")

        // Perform retention cleanup if configured
        if let days = retentionDays, days > 0 {
            await performRetentionCleanup(
                remoteName: remoteName,
                backupPath: backupPath,
                retentionDays: days,
                syncID: syncID,
                destinationFs: destinationFs
            )
        }

        // Size limit is already handled by ScheduledSyncManager.cleanupBackupDirectory()
        // before the sync runs, so we don't need to duplicate that here
    }

    /// Perform versioning maintenance for a remote's versioning config
    /// Should be called periodically (e.g., on app launch, daily)
    public func performMaintenanceForRemote(
        remoteName: String,
        config: RemoteVersioningConfig
    ) async {
        // Pruning deletes old versions; without a plan nothing is deleted.
        guard FreeAccess.automationAllowed else { return }
        // FSKit test variant: no purge, from any caller (launch sweep or the
        // per-remote button in RemoteVersioningView). See the note on
        // `performMaintenanceForAllRemotes`.
        if ESAppGroup.isFSKitTestVariant {
            fputs("[ES_FSKIT_TEST] versioning maintenance suppressed for '\(remoteName)'\n", stderr)
            return
        }

        guard config.enabled else { return }

        // Throttle maintenance to avoid excessive operations
        if let lastDate = lastMaintenanceDate[remoteName],
           Date().timeIntervalSince(lastDate) < minimumMaintenanceInterval {
            print("[VersioningMaintenance] Skipping maintenance for '\(remoteName)' - too soon since last run")
            return
        }

        print("[VersioningMaintenance] Starting maintenance for remote '\(remoteName)'")
        lastMaintenanceDate[remoteName] = Date()

        // Perform retention cleanup
        if let days = config.retentionDays, days > 0 {
            await performRemoteVersioningRetention(
                remoteName: remoteName,
                backupDirPattern: config.backupDirPattern,
                retentionDays: days
            )
        }

        // Perform size limit enforcement
        if let limit = config.sizeLimit, !limit.isEmpty {
            await performRemoteVersioningSizeLimit(
                remoteName: remoteName,
                backupDirPattern: config.backupDirPattern,
                sizeLimit: limit
            )
        }
    }

    /// Perform maintenance for all configured remotes
    /// Call this on app launch or periodically
    public func performMaintenanceForAllRemotes() async {
        // Pruning deletes old versions; without a plan nothing is deleted.
        guard FreeAccess.automationAllowed else { return }
        // FSKit test variant: never run versioning maintenance.
        //
        // This path runs ~5s after services start and `operations/purge`s
        // anything in `.previous-versions` past the retention window — i.e. it
        // DELETES REMOTE DATA with no user action, and no local config backup
        // covers that. Suppressed structurally in the throwaway variant.
        //
        // Expressed as a runtime check on a compile-time constant rather than
        // `#if`: an unconditional `return` inside `#if` makes the rest of the
        // body unreachable, which this project builds as an error. The constant
        // is `false` in every shipping configuration, so production behaviour
        // is unchanged.
        if ESAppGroup.isFSKitTestVariant {
            fputs("[ES_FSKIT_TEST] versioning maintenance suppressed (no purge will run)\n", stderr)
            return
        }

        let configs = SharedData.allVersioningConfigs()

        for config in configs where config.enabled {
            await performMaintenanceForRemote(remoteName: config.remoteName, config: config)
        }
    }

    // MARK: - Internal Implementation

    private func performRetentionCleanup(
        remoteName: String,
        backupPath: String,
        retentionDays: Int,
        syncID: UUID? = nil,
        destinationFs: String? = nil
    ) async {
        let passKey = "\(remoteName):\(backupPath)"
        guard inFlightLock.withLock({ retentionInFlight.insert(passKey).inserted }) else { return }
        defer { inFlightLock.withLock { _ = retentionInFlight.remove(passKey) } }

        print("[VersioningMaintenance] Cleaning up versions older than \(retentionDays) days in '\(remoteName):\(backupPath)'")

        do {
            // List backup directories
            let backupDirs = try await listBackupDirectories(remoteName: remoteName, path: backupPath)

            let cutoffDate = Calendar.current.date(byAdding: .day, value: -retentionDays, to: Date())!

            // Split by the retention window. Directories whose name doesn't
            // parse as a date are left strictly alone — that was already the
            // behaviour and it's the right one: an unparseable name is
            // something we don't understand, and we don't purge those.
            var expiredDirs: [(name: String, date: Date)] = []
            var retainedDirs: [String] = []
            for dir in backupDirs {
                guard let dirDate = parseBackupDirectoryDate(dir.name) else { continue }
                if dirDate < cutoffDate {
                    expiredDirs.append((dir.name, dirDate))
                } else {
                    retainedDirs.append(dir.name)
                }
            }

            guard !expiredDirs.isEmpty else {
                print("[VersioningMaintenance] Retention cleanup complete. Nothing past the \(retentionDays)-day window.")
                return
            }

            // Contents of each expiring snapshot, always listed. The catalog
            // cannot stand in: watcher runs share one folder per hour and each
            // records only its own paths, so no single run says what it holds.
            var expiring: [RetentionSnapshot] = []
            for dir in expiredDirs {
                let fs = snapshotFsString(remoteName: remoteName, backupPath: backupPath, dirName: dir.name)
                guard let paths = await listFilePaths(fs: fs) else {
                    // Could not read the snapshot at all. Keeping it costs disk;
                    // purging it unread costs data.
                    print("[VersioningMaintenance] Keeping '\(dir.name)': its contents could not be listed")
                    continue
                }
                expiring.append(RetentionSnapshot(name: dir.name, date: dir.date, paths: paths))
            }

            // ── Establish what survives OUTSIDE the expiring snapshots ──────
            //
            // The live destination is the cheap, high-value half of the answer:
            // nearly every versioned file is a superseded copy of something
            // still in the live tree. It is asked about ONE DIRECTORY AT A TIME,
            // and only for directories that hold an expiring version. A single
            // recursive listing of a home-folder backup takes many minutes, so
            // the request timed out and retention never deleted anything.
            //
            // If the destination can't be read we can prove nothing, and
            // "proves nothing" must mean "deletes nothing" — see the header.
            guard let destinationFs, !destinationFs.isEmpty,
                  await listFileNames(fs: destinationFs, directory: "") != nil else {
                print("""
                    [VersioningMaintenance] ⚠️ Skipping retention for '\(backupPath)': \
                    could not read the live destination, so there is no way to tell whether a version \
                    about to be deleted is the last copy of its file. \
                    \(expiredDirs.count) expired directory/directories kept.
                    """)
                return
            }
            let versionedPaths = expiring.reduce(into: Set<String>()) { $0.formUnion($1.paths) }
            var survivingPaths = await Self.livePaths(among: versionedPaths) { directory in
                await self.listFileNames(fs: destinationFs, directory: directory)
            }

            var plan = Self.planRetention(expiring: expiring, survivingPaths: survivingPaths)

            // Only NOW, and only if something was rescued, is it worth paying
            // for the retained snapshots. They can only ever ALLOW more
            // deletion, never less, so the common case (everything covered by
            // the live tree) never issues these listings at all.
            if !plan.keepNames.isEmpty && !retainedDirs.isEmpty {
                for name in retainedDirs {
                    let fs = snapshotFsString(remoteName: remoteName, backupPath: backupPath, dirName: name)
                    if let paths = await listFilePaths(fs: fs) {
                        survivingPaths.formUnion(paths)
                    }
                }
                plan = Self.planRetention(expiring: expiring, survivingPaths: survivingPaths)
            }

            if !plan.rescuedPaths.isEmpty {
                print("""
                    [VersioningMaintenance] 🛟 Kept \(plan.keepNames.count) expired directory/directories \
                    holding \(plan.rescuedPaths.count) file(s) that exist nowhere else
                    """)
            }

            var deletedCount = 0
            for name in plan.pruneNames {
                let fs = snapshotFsString(remoteName: remoteName, backupPath: backupPath, dirName: name)

                // BEFORE the delete, never after. If the purge succeeds and the
                // process dies before we get back here, the catalog would go on
                // advertising bytes that no longer exist — a restore that fails
                // at the last step is worse than one the UI honestly refuses.
                // Marking first can at worst mark something we then failed to
                // delete, which self-corrects on the next run's manifest.
                if let syncID {
                    let marked = BackupCatalog.shared?.markPruned(
                        syncID: syncID,
                        snapshotFs: fs,
                        prunedAt: Date()
                    ) ?? 0
                    if marked > 0 {
                        print("[VersioningMaintenance] Marked \(marked) catalog entry/entries pruned for \(name)")
                    }
                }

                do {
                    try await deleteDirectory(remoteName: remoteName, path: "\(backupPath)/\(name)")
                    deletedCount += 1
                    print("[VersioningMaintenance] Deleted old backup: \(name)")
                } catch {
                    print("[VersioningMaintenance] Failed to delete \(name): \(error)")
                }
            }

            print("[VersioningMaintenance] Retention cleanup complete. Deleted \(deletedCount) old backup directories, kept \(plan.keepNames.count) for safety.")
        } catch {
            print("[VersioningMaintenance] Retention cleanup failed: \(error)")
        }
    }

    // MARK: - Retention Safety

    /// One dated snapshot directory, with the tree-relative paths it holds.
    public struct RetentionSnapshot: Hashable {
        public var name: String
        public var date: Date
        public var paths: Set<String>

        public init(name: String, date: Date, paths: Set<String>) {
            self.name = name
            self.date = date
            self.paths = paths
        }
    }

    /// What retention decided, and why.
    public struct RetentionPlan: Hashable {
        /// Directories every one of whose paths survives elsewhere.
        public var pruneNames: [String]
        /// Directories held back past their retention window.
        public var keepNames: [String]
        /// The specific paths that forced those directories to be kept. Empty
        /// whenever retention was able to run to completion.
        public var rescuedPaths: Set<String>

        public init(pruneNames: [String], keepNames: [String], rescuedPaths: Set<String>) {
            self.pruneNames = pruneNames
            self.keepNames = keepNames
            self.rescuedPaths = rescuedPaths
        }
    }

    /// Decides which expired snapshots may be purged.
    ///
    /// Pure and total — no I/O, no clock — so the rule that actually protects
    /// the user's data is testable without a remote. `survivingPaths` is every
    /// tree-relative path proven to exist outside the expiring set (the live
    /// destination, plus any retained snapshot the caller chose to consult).
    ///
    /// Processed NEWEST FIRST. When several expired snapshots are the only
    /// remaining home for a path, this keeps the newest of them — a versioned
    /// entry is the content that was live BEFORE its snapshot's instant, so the
    /// newest copy is the one closest to what the user last had.
    public static func planRetention(
        expiring: [RetentionSnapshot],
        survivingPaths: Set<String>
    ) -> RetentionPlan {
        var survivors = survivingPaths
        var prune: [String] = []
        var keep: [String] = []
        var rescued: Set<String> = []

        for snapshot in expiring.sorted(by: { $0.date > $1.date }) {
            let orphans = snapshot.paths.subtracting(survivors)
            if orphans.isEmpty {
                prune.append(snapshot.name)
            } else {
                keep.append(snapshot.name)
                rescued.formUnion(orphans)
                // Keeping this snapshot makes everything in it a survivor, so
                // an OLDER expired snapshot holding the same paths becomes
                // prunable. Without this, one orphaned file would pin every
                // snapshot that ever held it.
                survivors.formUnion(snapshot.paths)
            }
        }

        return RetentionPlan(pruneNames: prune, keepNames: keep, rescuedPaths: rescued)
    }

    /// The subset of `paths` present in the live tree, found by listing only the
    /// directories those paths sit in. A directory that can't be listed (gone,
    /// or a failed request) proves nothing, so its paths are left out and the
    /// snapshots holding them are kept.
    static func livePaths(
        among paths: Set<String>,
        width: Int = 4,
        listFileNames: @escaping @Sendable (String) async -> Set<String>?
    ) async -> Set<String> {
        let byDirectory = Dictionary(grouping: paths) { path -> String in
            guard let slash = path.lastIndex(of: "/") else { return "" }
            return String(path[..<slash])
        }
        return await withTaskGroup(of: [String].self) { group in
            var pending = byDirectory.makeIterator()
            func addNext() {
                guard let (directory, members) = pending.next() else { return }
                group.addTask {
                    guard let names = await listFileNames(directory) else { return [] }
                    return members.filter { path in
                        names.contains(String(path.split(separator: "/").last ?? ""))
                    }
                }
            }
            for _ in 0..<max(1, width) { addNext() }
            var live: Set<String> = []
            for await found in group {
                live.formUnion(found)
                addNext()
            }
            return live
        }
    }

    /// Names of the files directly inside `directory` of `fs`; nil on failure.
    private func listFileNames(fs: String, directory: String) async -> Set<String>? {
        await listFilePaths(fs: fs, directory: directory, recurse: false)
            .map { Set($0.map { String($0.split(separator: "/").last ?? "") }) }
    }

    /// Recursive, files-only listing of an fs as a set of tree-relative paths.
    /// nil on any failure — callers must not read that as "empty".
    private func listFilePaths(fs: String, directory: String = "", recurse: Bool = true) async -> Set<String>? {
        guard let rcUrl = await getRcloneUrl()?.appendingPathComponent("operations/list") else {
            return nil
        }

        let params: [String: Any] = [
            "fs": fs,
            "remote": directory,
            "opt": ["recurse": recurse, "filesOnly": true]
        ]

        struct ListResponse: Decodable {
            struct Item: Decodable {
                let Path: String?
                let IsDir: Bool?
            }
            let list: [Item]?
        }

        do {
            let (data, _) = try await makeRcloneRequest(url: rcUrl, params: params)
            let response = try JSONDecoder().decode(ListResponse.self, from: data)
            guard let list = response.list else { return nil }
            return Set(list.compactMap { item -> String? in
                guard item.IsDir != true, let path = item.Path, !path.isEmpty else { return nil }
                return path
            })
        } catch {
            print("[VersioningMaintenance] Could not list '\(fs)': \(error)")
            return nil
        }
    }

    /// Fs string for one dated snapshot. Goes through `BackupFs` so a LOCAL
    /// destination (empty remote name) produces a path rather than the
    /// malformed `":/path"` that naive interpolation yields.
    private func snapshotFsString(remoteName: String, backupPath: String, dirName: String) -> String {
        BackupFs.make(
            remote: remoteName.isEmpty ? nil : remoteName,
            path: "\(backupPath)/\(dirName)"
        )
    }

    private func performRemoteVersioningRetention(
        remoteName: String,
        backupDirPattern: String,
        retentionDays: Int
    ) async {
        print("[VersioningMaintenance] Scanning for versioning directories matching '\(backupDirPattern)' on '\(remoteName)'")

        // For remote-based versioning, we need to find all directories matching the pattern
        // This is a recursive operation that could be slow on large remotes
        // For now, we'll log that this feature is planned but not fully implemented

        print("[VersioningMaintenance] Remote-wide versioning cleanup not yet implemented - versioning cleanup happens per-sync")
    }

    private func performRemoteVersioningSizeLimit(
        remoteName: String,
        backupDirPattern: String,
        sizeLimit: String
    ) async {
        print("[VersioningMaintenance] Size limit enforcement for '\(remoteName)' with limit '\(sizeLimit)'")

        // Similar to retention - this requires scanning the entire remote
        // which could be slow. Per-sync size limits are handled by ScheduledSyncManager.

        print("[VersioningMaintenance] Remote-wide size limit not yet implemented - size limits are enforced per-sync")
    }

    // MARK: - Rclone Operations

    private func listBackupDirectories(remoteName: String, path: String) async throws -> [BackupDirectory] {
        guard let rcUrl = await getRcloneUrl()?.appendingPathComponent("operations/list") else {
            throw MaintenanceError.rcloneNotAvailable
        }

        let params: [String: Any] = [
            "fs": "\(remoteName):\(path)",
            "remote": "",
            "opt": ["dirsOnly": true, "recurse": false]
        ]

        let (data, _) = try await makeRcloneRequest(url: rcUrl, params: params)

        struct ListResponse: Decodable {
            let list: [DirectoryItem]?

            struct DirectoryItem: Decodable {
                let Name: String
                let ModTime: String?
                let IsDir: Bool?
            }
        }

        let response = try JSONDecoder().decode(ListResponse.self, from: data)
        return response.list?.compactMap { item in
            guard item.IsDir == true else { return nil }
            return BackupDirectory(name: item.Name, modTime: item.ModTime)
        } ?? []
    }

    private func deleteDirectory(remoteName: String, path: String) async throws {
        guard let rcUrl = await getRcloneUrl()?.appendingPathComponent("operations/purge") else {
            throw MaintenanceError.rcloneNotAvailable
        }

        let params: [String: Any] = [
            "fs": "\(remoteName):\(path)",
            "remote": ""
        ]

        let _ = try await makeRcloneRequest(url: rcUrl, params: params)
    }

    private func getRcloneUrl() async -> URL? {
        await Rclone.getInstance().getRcUrl()
    }

    private func makeRcloneRequest(url: URL, params: [String: Any]) async throws -> (Data, URLResponse) {
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        // rclone answers a list or purge only when it has finished, which on a
        // slow remote is well past URLSession's 60-second default.
        request.timeoutInterval = 600
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")

        // Add auth header
        if let authHeader = getRcloneAuthHeader() {
            request.setValue(authHeader, forHTTPHeaderField: "Authorization")
        }

        request.httpBody = try JSONSerialization.data(withJSONObject: params)

        return try await CertificateTrustHelper.sharedTrustingSession.data(for: request)
    }

    private func getRcloneAuthHeader() -> String? {
        let password = Rclone.getInstance().sharedPassword
        guard !password.isEmpty else { return nil }
        let loginString = "\(defaultUser):\(password)"
        guard let loginData = loginString.data(using: .utf8) else { return nil }
        return "Basic \(loginData.base64EncodedString())"
    }

    private func parseBackupDirectoryDate(_ name: String) -> Date? {
        // Try common date formats used in backup directory names
        let formats = [
            "yyyy-MM-dd_HH-mm-ss",
            "yyyyMMdd-HHmmss",
            "yyyy-MM-dd",
            "MM-dd-yyyy_HH-mm",
            "dd-MM-yyyy_HH-mm"
        ]

        for format in formats {
            let formatter = DateFormatter()
            formatter.dateFormat = format
            if let date = formatter.date(from: name) {
                return date
            }
        }

        return nil
    }

    // MARK: - Types

    struct BackupDirectory {
        let name: String
        let modTime: String?
    }

    enum MaintenanceError: Error {
        case rcloneNotAvailable
        case listFailed(String)
        case deleteFailed(String)
    }
}

// MARK: - SharedData Extension for All Configs

extension SharedData {
    /// Get all versioning configurations
    public static func allVersioningConfigs() -> [RemoteVersioningConfig] {
        guard let data = defaultsGroup?.data(forKey: "RemoteVersioningConfigs"),
              let configs = try? JSONDecoder().decode([String: RemoteVersioningConfig].self, from: data) else {
            return []
        }
        return Array(configs.values)
    }
}
