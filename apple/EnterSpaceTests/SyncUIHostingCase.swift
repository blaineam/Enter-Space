//
//  SyncUIHostingCase.swift
//  EnterSpaceTests
//
//  Shared set-up for the tests that host the scheduled-sync / backup views:
//
//    * `SharedData` points at a throwaway defaults suite, so developer-mode,
//      hidden-sync and wizard flags never read or write the owner's App Group;
//    * `ExecutionStorage` points at a temp directory, so the history list reads
//      (and the quarantine-undecryptable path would rename) fixture files only;
//    * `Rclone.qaRcUrlOverride` points at a closed loopback port, so a view
//      that asks rclone for something fails fast instead of reaching the real
//      RC server;
//    * the shared manager's in-memory `scheduledSyncs` / `activeExecutions` are
//      stashed and restored. They are `@Published` only: nothing here calls a
//      save path, and the fixtures a test installs are always DISABLED with no
//      timer trigger, so the manager's scheduler has nothing to fire.
//

import XCTest
import SwiftUI
@testable import EnterSpace

@MainActor
class SyncUIHostingCase: XCTestCase {
    var stores: TestSharedStores!
    var execDir: URL!
    var rcloneManager: RcloneManager!
    private var savedSyncs: [ScheduledSync] = []
    private var savedActive: [SyncExecution] = []
    private var savedBandwidth = false

    override func setUp() async throws {
        try await super.setUp()
        stores = TestSharedStores()
        execDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("es-sync-ui-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: execDir, withIntermediateDirectories: true)
        ExecutionStorage.directoryOverride = execDir
        let dead = try XCTUnwrap(HermeticRclone.freeLoopbackPort())
        Rclone.qaRcUrlOverride = URL(string: "http://127.0.0.1:\(dead)/")
        let manager = ScheduledSyncManager.shared
        savedSyncs = manager.scheduledSyncs
        savedActive = manager.activeExecutions
        rcloneManager = RcloneManager()
        rcloneManager.remotes = [Self.remote("s3main", type: "s3"),
                                 Self.remote("pcloud", type: "pcloud"),
                                 Self.remote("vault", type: "crypt", target: "s3main:vault")]
    }

    override func tearDown() async throws {
        let manager = ScheduledSyncManager.shared
        manager.scheduledSyncs = savedSyncs
        manager.activeExecutions = savedActive
        ExecutionStorage.directoryOverride = nil
        Rclone.qaRcUrlOverride = nil
        try? FileManager.default.removeItem(at: execDir)
        stores?.uninstall()
        rcloneManager = nil
        try await super.tearDown()
    }

    // MARK: - Fixtures

    static func remote(_ name: String, type: String, target: String? = nil) -> Remote {
        var json = "{\"type\":\"\(type)\""
        if let target { json += ",\"remote\":\"\(target)\"" }
        json += "}"
        var r = try! JSONDecoder().decode(Remote.self, from: Data(json.utf8))
        r.name = name
        return r
    }

    /// Fixed clock for every fixture date.
    static let t0 = Date(timeIntervalSince1970: 1_780_000_000)

    static func sync(
        _ name: String = "Docs",
        type: ScheduledSync.SyncType = .sync,
        sourceRemote: String? = nil,
        source: String = "/Users/qa/Documents",
        destinationRemote: String? = "s3main",
        destination: String = "backups/docs",
        triggers: [SyncTrigger] = [.manual],
        enabled: Bool = false,
        status: ScheduledSync.SyncStatus? = nil,
        lastRun: Date? = nil
    ) -> ScheduledSync {
        ScheduledSync(
            name: name, sourcePath: source, sourceRemote: sourceRemote,
            destinationPath: destination, destinationRemote: destinationRemote,
            syncType: type, triggers: triggers, isEnabled: enabled,
            lastRunDate: lastRun, lastRunStatus: status, createdDate: t0)
    }

    static func execution(
        for sync: ScheduledSync,
        status: ScheduledSync.SyncStatus,
        trigger: SyncTrigger = .manual,
        offset: TimeInterval = 0,
        duration: TimeInterval? = 95,
        bytes: Int64 = 5_000_000,
        totalBytes: Int64 = 10_000_000,
        files: Int = 12,
        totalFiles: Int = 20,
        error: String? = nil,
        log: [SyncLogEntry] = []
    ) -> SyncExecution {
        let start = t0.addingTimeInterval(offset)
        var e = SyncExecution(
            syncId: sync.id, startDate: start,
            endDate: duration.map { start.addingTimeInterval($0) },
            status: status,
            progress: totalBytes > 0 ? Double(bytes) / Double(totalBytes) : 0,
            bytesTransferred: bytes, totalBytes: totalBytes,
            filesTransferred: files, totalFiles: totalFiles,
            errorMessage: error, triggeredBy: trigger,
            speed: 1_200_000, eta: 125, checks: 40, deletes: 2, errors: 1, logEntries: log)
        e.skipped = 3
        e.accessDenied = 2
        e.accessNote = "/Library/Mail: operation not permitted"
        return e
    }

    static func logEntries() -> [SyncLogEntry] {
        let t = t0
        return [
            SyncLogEntry(timestamp: t, fileName: "a.txt", fileSize: 10, bytesTransferred: 10, operation: "uploaded"),
            SyncLogEntry(timestamp: t, fileName: "big.mov", fileSize: 9_000_000, bytesTransferred: 4_000_000, operation: "transferring", isInProgress: true),
            SyncLogEntry(timestamp: t, fileName: "bad.bin", fileSize: 5, bytesTransferred: 0, operation: "failed", error: "permission denied"),
            SyncLogEntry(timestamp: t, fileName: "skip.tmp", fileSize: 1, bytesTransferred: 0, operation: "skipped"),
            SyncLogEntry(timestamp: t, fileName: "old.log", fileSize: 1, bytesTransferred: 0, operation: "deleted", checked: true),
            SyncLogEntry(timestamp: t, fileName: "noacc", fileSize: 0, bytesTransferred: 0, operation: "no access"),
        ]
    }

    /// Size used for hosted views; wide enough that nothing truncates differently per platform.
    var size: CGSize { CGSize(width: 760, height: 1000) }
}
