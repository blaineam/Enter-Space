//
//  ScheduledSyncLaunchLoadTests.swift
//  EnterSpaceTests
//
//  What the manager does with the saved schedule when the app starts: decode it,
//  mark runs that were mid-flight when the app quit as interrupted, repair
//  versioning settings that would make every run fail (a backup folder inside the
//  destination, a blank one, two syncs writing snapshots into the same folder),
//  migrate the legacy execution list, and refuse to treat an undecodable schedule
//  as an empty one. Each test builds a throwaway ScheduledSyncManager over a
//  throwaway config store; nothing touches the shared manager or the App Group.
//

import XCTest
@testable import EnterSpace

@MainActor
final class ScheduledSyncLaunchLoadTests: XCTestCase {

    private var stores: TestSharedStores!
    private var execDir: URL!

    override func setUp() async throws {
        try await super.setUp()
        stores = TestSharedStores()
        execDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("es-launch-load-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: execDir, withIntermediateDirectories: true)
        ExecutionStorage.directoryOverride = execDir
    }

    override func tearDown() async throws {
        ExecutionStorage.directoryOverride = nil
        try? FileManager.default.removeItem(at: execDir)
        stores.uninstall()
        try await super.tearDown()
    }

    private func sync(_ id: String, name: String, destination: String = "backup", remote: String? = "nas",
                      configure: (inout ScheduledSync) -> Void = { _ in }) -> ScheduledSync {
        var s = ScheduledSync(
            id: UUID(uuidString: id)!, name: name, sourcePath: "docs", sourceRemote: "src",
            destinationPath: destination, destinationRemote: remote, syncType: .sync, triggers: [.manual],
            isEnabled: false, notifyOnSuccess: false, notifyOnFailure: false)
        configure(&s)
        return s
    }

    private func store(_ syncs: [ScheduledSync]) throws {
        stores.defaults.set(try JSONEncoder().encode(syncs), forKey: ScheduledSyncManager.storageKey)
    }

    /// The load runs in a Task started by init; wait (bounded) for it.
    private func launched() async throws -> ScheduledSyncManager {
        let manager = ScheduledSyncManager()
        for _ in 0..<300 where !manager.hasAttemptedInitialLoad { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertTrue(manager.hasAttemptedInitialLoad, "the launch load never finished")
        return manager
    }

    private func persisted() throws -> [ScheduledSync] {
        let data = try XCTUnwrap(stores.defaults.data(forKey: ScheduledSyncManager.storageKey))
        return try JSONDecoder().decode([ScheduledSync].self, from: data)
    }

    // MARK: - Load

    func testASavedScheduleIsLoadedAndAFirstRunStartsEmpty() async throws {
        let empty = try await launched()
        XCTAssertTrue(empty.scheduledSyncs.isEmpty)

        try store([sync("00000000-0000-0000-0000-000000000001", name: "One"),
                   sync("00000000-0000-0000-0000-000000000002", name: "Two")])
        let loaded = try await launched()
        XCTAssertEqual(loaded.scheduledSyncs.map(\.name), ["One", "Two"])
    }

    func testAnUndecodableScheduleLoadsAsEmptyButIsNeverSavedOverWhileEmpty() async throws {
        stores.defaults.set(Data("{ this is not a schedule".utf8), forKey: ScheduledSyncManager.storageKey)
        let manager = try await launched()
        XCTAssertTrue(manager.scheduledSyncs.isEmpty)

        // A save with nothing in memory must not replace the (possibly recoverable) bytes.
        manager.updateMaintenance(syncID: UUID()) { _ in }
        manager.deleteScheduledSync(sync("00000000-0000-0000-0000-000000000009", name: "Ghost"))
        XCTAssertEqual(stores.defaults.data(forKey: ScheduledSyncManager.storageKey), Data("{ this is not a schedule".utf8))
    }

    func testRunsThatWereInFlightWhenTheAppQuitAreMarkedInterrupted() async throws {
        try store([sync("00000000-0000-0000-0000-000000000001", name: "Was running") { $0.lastRunStatus = .running },
                   sync("00000000-0000-0000-0000-000000000002", name: "Was fine") { $0.lastRunStatus = .completed }])
        let manager = try await launched()
        let byName = Dictionary(uniqueKeysWithValues: manager.scheduledSyncs.map { ($0.name, $0) })
        XCTAssertEqual(byName["Was running"]?.lastRunStatus, .interrupted)
        XCTAssertEqual(byName["Was fine"]?.lastRunStatus, .completed)
    }

    func testTheLegacyExecutionListMovesIntoFileStorageAndIsCleared() async throws {
        let id = UUID()
        let legacy = SyncExecution(syncId: id, startDate: Date(timeIntervalSince1970: 1_780_000_000),
                                   endDate: Date(timeIntervalSince1970: 1_780_000_060), status: .completed,
                                   progress: 1, bytesTransferred: 9, totalBytes: 9, filesTransferred: 1, totalFiles: 1,
                                   errorMessage: nil, triggeredBy: .manual)
        let encoder = JSONEncoder()
        stores.defaults.set(try encoder.encode([legacy]), forKey: "recentSyncExecutions")

        _ = try await launched()
        // loadRecentExecutions runs right after the schedule load in the same Task.
        for _ in 0..<100 where stores.defaults.data(forKey: "recentSyncExecutions") != nil {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertNil(stores.defaults.data(forKey: "recentSyncExecutions"))
        XCTAssertEqual(ExecutionStorage.shared.loadAllExecutions().filter { $0.syncId == id }.count, 1)
    }

    // MARK: - Versioning repair

    func testVersioningSettingsThatWouldFailEveryRunAreRepairedAndSaved() async throws {
        try store([
            sync("00000000-0000-0000-0000-00000000000A", name: "Blank folder", destination: "d1") {
                $0.backupDirEnabled = true; $0.backupDirPath = "  /  "
            },
            sync("00000000-0000-0000-0000-00000000000B", name: "Inside destination", destination: "photos/2026", remote: "r2") {
                $0.backupDirEnabled = true; $0.backupDirPath = "photos/2026/.versions"
            },
            sync("00000000-0000-0000-0000-00000000000C", name: "Blank date format", destination: "d3") {
                $0.backupDirEnabled = true; $0.backupDirPath = "keep-here"
                $0.backupDirUseDateSuffix = true; $0.backupDirDateFormat = "   "
            },
            sync("00000000-0000-0000-0000-00000000000D", name: "Healthy", destination: "d4") {
                $0.backupDirEnabled = true; $0.backupDirPath = "healthy-versions"
            },
            sync("00000000-0000-0000-0000-00000000000E", name: "Versions off", destination: "d5"),
        ])
        let manager = try await launched()
        let byName = Dictionary(uniqueKeysWithValues: manager.scheduledSyncs.map { ($0.name, $0) })

        XCTAssertEqual(byName["Blank folder"]?.backupDirPath, ".previous-versions")
        XCTAssertEqual(byName["Blank folder"]?.backupDirUseDateSuffix, true)
        XCTAssertEqual(byName["Inside destination"]?.backupDirPath, ".previous-versions",
                       "rclone refuses a backup dir inside the destination, which failed every run")
        XCTAssertEqual(byName["Blank date format"]?.backupDirDateFormat, "yyyy-MM-dd_HH-mm-ss")
        XCTAssertEqual(byName["Blank date format"]?.backupDirPath, "keep-here")
        XCTAssertEqual(byName["Healthy"]?.backupDirPath, "healthy-versions")
        XCTAssertNil(byName["Versions off"]?.backupDirPath)

        let saved = Dictionary(uniqueKeysWithValues: try persisted().map { ($0.name, $0) })
        XCTAssertEqual(saved["Inside destination"]?.backupDirPath, ".previous-versions", "the repair is saved")
    }

    func testSyncsSharingOneVersionsFolderEachGetTheirOwnNamespace() async throws {
        try store([
            sync("00000000-0000-0000-0000-000000000001", name: "First", destination: "Home") {
                $0.backupDirEnabled = true; $0.backupDirPath = ".previous-versions"
            },
            sync("00000000-0000-0000-0000-000000000002", name: "Second", destination: "iCloud Drive") {
                $0.backupDirEnabled = true; $0.backupDirPath = ".previous-versions"
            },
            sync("00000000-0000-0000-0000-000000000003", name: "Third", destination: "iCloud Drive") {
                $0.backupDirEnabled = true; $0.backupDirPath = ".previous-versions"
            },
            sync("00000000-0000-0000-0000-000000000004", name: "Other remote", destination: "x", remote: "elsewhere") {
                $0.backupDirEnabled = true; $0.backupDirPath = ".previous-versions"
            },
        ])
        let manager = try await launched()
        let byName = Dictionary(uniqueKeysWithValues: manager.scheduledSyncs.map { ($0.name, $0) })

        XCTAssertEqual(byName["First"]?.backupDirPath, ".previous-versions", "the lowest id keeps the original folder")
        XCTAssertEqual(byName["Second"]?.backupDirPath, ".previous-versions/iCloud Drive")
        XCTAssertEqual(byName["Third"]?.backupDirPath, ".previous-versions/iCloud Drive-00000000",
                       "same base AND destination: the id keeps them apart")
        XCTAssertEqual(byName["Other remote"]?.backupDirPath, ".previous-versions", "a different remote is its own namespace")
    }
}
