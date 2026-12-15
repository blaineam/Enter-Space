//
//  ICloudReshapeEnvironment.swift
//  EnterSpace
//
//  Everything `ICloudReshapeRunner` asks of the world outside itself, in one
//  place: the in-process rclone bridge, the rclone RC server, the sync list,
//  and the App Group defaults the reshape journal lives in.
//
//  WHY THIS EXISTS
//  ---------------
//  The runner used to reach for `DirectRcloneInterface.shared`,
//  `Rclone.getInstance()` and `ScheduledSyncManager.shared` directly, so the
//  only way to exercise its executor was against the owner's real syncs and
//  real remotes — which is to say, never. Every decision the runner makes is
//  already pure and tested in `ICloudDestinationReshape`; what was untested is
//  the part that carries those decisions out (verify-then-continue, the pause,
//  the journal written after every step, the merge walk's leftovers). This
//  seam lets a test hand the runner an in-memory destination instead.
//
//  The live implementation is a straight pass-through: no behaviour lives
//  here, and nothing about production changes by going through it.
//

import Foundation

#if os(macOS)

@MainActor
protocol ICloudReshapeEnvironment: AnyObject, Sendable {
    // MARK: rclone, in process

    /// What is holding the shared serial Go queue right now, if anything.
    var goQueueOccupant: DirectRcloneInterface.GoQueueOccupant? { get }

    /// One directory listing. `onStart` fires when the call's turn on the
    /// queue begins; `completion` fires once, on the main thread.
    func listFiles(remote: String, path: String,
                   onStart: (() -> Void)?,
                   completion: @escaping (Result<[DirectRemoteFile], Error>) -> Void)
    func createDirectory(remote: String, path: String) async throws
    func moveServerSide(remote: String, sourcePath: String, targetPath: String) async throws
    func delete(remote: String, path: String, isDirectory: Bool) async throws
    func listBackupContents(remote: String, snapshotPath: String,
                            maxEntries: Int) async throws -> DirectRcloneInterface.CheckedBackupContents
    func loadConfig() -> String

    // MARK: rclone RC server

    func ensureServerRunning() async -> Bool
    /// One RC call. `completion` fires at most once, on any thread.
    func rcRequest<T: Decodable>(_ query: String, json: Data?, timeout: TimeInterval,
                                 decodeAs: T.Type,
                                 completion: @escaping (T?, Error?) -> Void)

    // MARK: Syncs and storage

    var scheduledSyncs: [ScheduledSync] { get }
    var runningSyncIDs: Set<UUID> { get }
    func updateScheduledSync(_ sync: ScheduledSync)
    func applyICloudUnificationAfterReshape() -> Bool
    /// The Mobile Documents bookmark a collapse would inherit.
    var homeFolderBookmark: Data? { get }
    /// This Mac's `__device_<uuid>__` remote prefix.
    var ownDevicePrefix: String { get }
    /// Where `ICloudReshapeJournalStore` reads and writes.
    var journalDefaults: UserDefaults { get }
}

/// Production: the shared singletons, unchanged.
@MainActor
final class LiveICloudReshapeEnvironment: ICloudReshapeEnvironment {

    var goQueueOccupant: DirectRcloneInterface.GoQueueOccupant? {
        DirectRcloneInterface.shared.goQueueOccupant
    }

    func listFiles(remote: String, path: String,
                   onStart: (() -> Void)?,
                   completion: @escaping (Result<[DirectRemoteFile], Error>) -> Void) {
        DirectRcloneInterface.shared.listFilesConcurrent(
            remote: remote, path: path, onStart: onStart, completion: completion)
    }

    func createDirectory(remote: String, path: String) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            DirectRcloneInterface.shared.createDirectoryConcurrent(remote: remote, path: path) { result in
                continuation.resume(with: result)
            }
        }
    }

    func moveServerSide(remote: String, sourcePath: String, targetPath: String) async throws {
        try await DirectRcloneInterface.shared.moveServerSideConcurrent(
            remote: remote, sourcePath: sourcePath, targetPath: targetPath)
    }

    func delete(remote: String, path: String, isDirectory: Bool) async throws {
        try await DirectRcloneInterface.shared.deleteConcurrent(
            remote: remote, path: path, isDirectory: isDirectory)
    }

    func listBackupContents(remote: String, snapshotPath: String,
                            maxEntries: Int) async throws -> DirectRcloneInterface.CheckedBackupContents {
        try await DirectRcloneInterface.shared.listBackupContentsChecked(
            remote: remote, snapshotPath: snapshotPath, maxEntries: maxEntries)
    }

    func loadConfig() -> String {
        DirectRcloneInterface.shared.loadConfigFromAllSources()
    }

    func ensureServerRunning() async -> Bool {
        await Rclone.getInstance().ensureServerRunning()
    }

    func rcRequest<T: Decodable>(_ query: String, json: Data?, timeout: TimeInterval,
                                 decodeAs: T.Type,
                                 completion: @escaping (T?, Error?) -> Void) {
        Rclone.getInstance().request(queryString: query, jsonData: json,
                                     timeout: timeout, decodeAs: T.self, completion: completion)
    }

    var scheduledSyncs: [ScheduledSync] { ScheduledSyncManager.shared.scheduledSyncs }

    var runningSyncIDs: Set<UUID> {
        Set(ScheduledSyncManager.shared.activeExecutions.map(\.syncId))
    }

    func updateScheduledSync(_ sync: ScheduledSync) {
        ScheduledSyncManager.shared.updateScheduledSync(sync)
    }

    func applyICloudUnificationAfterReshape() -> Bool {
        ScheduledSyncManager.shared.applyICloudUnificationAfterReshape()
    }

    var homeFolderBookmark: Data? { UserDefaults.appGroup.data(forKey: "HomeFolderBookmark") }

    var ownDevicePrefix: String { DeviceIdentifier.shared.prefix }

    var journalDefaults: UserDefaults { .appGroup }
}

#endif
