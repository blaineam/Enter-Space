//
//  ScheduledSyncEngineRunTests.swift
//  EnterSpaceTests
//
//  The REAL ScheduledSyncManager run engine (launch -> executeSync ->
//  performSync -> pollSyncProgress -> updateExecutionStats ->
//  fetchCompletedTransfers / fetchDetailedErrors -> settle) driven end to end
//  inside the unit-test host against the hermetic in-process rclone
//  (HermeticRclone: alias remotes onto temp directories, RC on an ephemeral
//  loopback port).
//
//  Isolation, because the host runs under the production identity:
//    * SharedData / the manager's config store point at a throwaway defaults
//      suite (TestSharedStores), so no save ever reaches the owner's App Group
//      and the iCloud config backup + bandwidth history are skipped;
//    * ExecutionStorage writes to a temp directory;
//    * BackupRunRecorder uses a throwaway catalog;
//    * the shared manager's in-memory syncs / executions are stashed and
//      restored, and every fixture sync is manual-only (no timer, no watcher).
//  macOS only: the RC-backed harness skips elsewhere (see HermeticRclone).
//
//  Deliberately NOT here: bisync (the in-process library keeps its work files in
//  the user-level rclone cache, outside any temp root) and a throttled/cancelled
//  transfer (the in-process library does not honour `core/bwlimit` the way an
//  external rcd does). Both are covered against the scripted RC server instead
//  (ScheduledSyncRequestShapeTests, ScheduledSyncPollLoopTests) and by the
//  sync-engine Soren suite.
//

import XCTest
@testable import EnterSpace

@MainActor
class SyncEngineRunCase: XCTestCase {

    var harness: HermeticRclone { HermeticRclone.shared }
    /// Subclasses that script the RC server themselves (StubRCServer) turn the
    /// real in-process rclone off.
    class var wantsHermetic: Bool { true }
    /// The scripted server, for subclasses that opt out of the hermetic one.
    var stub: StubRCServer!

    /// Every notification the manager tried to post during the test (none is delivered).
    final class NoticeLog: @unchecked Sendable {
        struct Notice { let title: String; let body: String; let isError: Bool }
        private let lock = NSLock()
        private var items: [Notice] = []
        func add(_ n: Notice) { lock.lock(); items.append(n); lock.unlock() }
        var all: [Notice] { lock.lock(); defer { lock.unlock() }; return items }
    }
    let notices = NoticeLog()
    var manager: ScheduledSyncManager { ScheduledSyncManager.shared }
    var stores: TestSharedStores!
    var execDir: URL!
    var catalogDir: URL!
    private var savedSyncs: [ScheduledSync] = []
    private var savedActive: [SyncExecution] = []
    /// Per-test folder name under both `qa_local:` and `qa_other:`.
    var folder = ""

    override func setUp() async throws {
        try await super.setUp()
        if Self.wantsHermetic {
            try harness.requireRC()
            harness.resetConfigFile()
        } else {
            stub = try StubRCServer()
        }
        stores = TestSharedStores()
        execDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("es-engine-exec-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: execDir, withIntermediateDirectories: true)
        ExecutionStorage.directoryOverride = execDir
        catalogDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("es-engine-cat-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: catalogDir, withIntermediateDirectories: true)
        BackupRunRecorder.catalogOverrideForTesting = try BackupCatalog(
            at: catalogDir.appendingPathComponent("catalog.sqlite"),
            kekSource: .rotatingPassword { "sync-engine-run-tests" })
        Rclone.qaRcUrlOverride = Self.wantsHermetic ? harness.rcURL : stub.url
        let log = notices
        ScheduledSyncManager.notificationSinkForTesting = { title, body, isError in
            log.add(.init(title: title, body: body, isError: isError))
        }
        ScheduledSyncManager.pollIntervalNanos = 40_000_000
        ScheduledSyncManager.pollRetryNanos = 20_000_000
        ScheduledSyncManager.pollUnreadableNanos = 20_000_000
        savedSyncs = manager.scheduledSyncs
        savedActive = manager.activeExecutions
        // The shared manager may hold the owner's real syncs in memory; nothing in a
        // test may see (or re-arm a timer for) them.
        manager.scheduledSyncs = []
        folder = "\(name.filter { $0.isLetter || $0.isNumber })-\(UUID().uuidString.prefix(8))"
        for dir in Self.wantsHermetic ? [harness.localDir, harness.otherDir] : [] {
            try FileManager.default.createDirectory(
                at: dir.appendingPathComponent(folder, isDirectory: true), withIntermediateDirectories: true)
        }
    }

    override func tearDown() async throws {
        for sync in manager.scheduledSyncs where !savedSyncs.contains(where: { $0.id == sync.id }) {
            if let task = manager.runningTaskForTesting(sync.id) { task.cancel(); _ = await task.value }
        }
        if Self.wantsHermetic, HermeticRclone.supportsRC, harness.rcURL != nil {
            _ = try? await harness.rc("core/bwlimit", ["rate": "off"])
        }
        stub?.stop()
        manager.scheduledSyncs = savedSyncs
        manager.activeExecutions = savedActive
        BackupRunRecorder.catalogOverrideForTesting = nil
        ScheduledSyncManager.notificationSinkForTesting = nil
        ScheduledSyncManager.pollIntervalNanos = 10_000_000_000
        ScheduledSyncManager.pollRetryNanos = 1_000_000_000
        ScheduledSyncManager.pollUnreadableNanos = 10_000_000_000
        ExecutionStorage.directoryOverride = nil
        Rclone.qaRcUrlOverride = nil
        stores?.uninstall()
        var doomed: [URL?] = [execDir, catalogDir]
        if Self.wantsHermetic {
            doomed += [harness.localDir.appendingPathComponent(folder), harness.otherDir.appendingPathComponent(folder)]
        }
        for url in doomed { if let url { try? FileManager.default.removeItem(at: url) } }
        try await super.tearDown()
    }

    // MARK: - Fixtures

    func src(_ rel: String, _ text: String) throws {
        try harness.writeLocal("\(folder)/\(rel)", text)
    }

    func dst(_ rel: String, _ text: String) throws {
        try harness.writeLocal("\(folder)/\(rel)", text, in: harness.otherDir)
    }

    func readDst(_ rel: String) -> String? { harness.readLocal("\(folder)/\(rel)", in: harness.otherDir) }
    func readSrc(_ rel: String) -> String? { harness.readLocal("\(folder)/\(rel)") }

    /// A manual-only local-to-local sync between the two alias remotes.
    func makeSync(_ type: ScheduledSync.SyncType = .copy,
                  configure: (inout ScheduledSync) -> Void = { _ in }) -> ScheduledSync {
        var sync = ScheduledSync(
            name: "Engine \(folder)", sourcePath: folder, sourceRemote: "qa_local",
            destinationPath: folder, destinationRemote: "qa_other",
            syncType: type, triggers: [.manual], isEnabled: false,
            notifyOnSuccess: false, notifyOnFailure: false)
        configure(&sync)
        manager.scheduledSyncs.append(sync)
        return sync
    }

    func stored(_ sync: ScheduledSync) -> ScheduledSync? { manager.scheduledSyncs.first { $0.id == sync.id } }

    /// Runs `sync` through the real manager and waits (bounded) for its Task.
    @discardableResult
    func run(_ sync: ScheduledSync, timeout: TimeInterval = 90,
             file: StaticString = #filePath, line: UInt = #line) async throws -> SyncExecution {
        let current = stored(sync) ?? sync
        let seen = executionIDs(of: sync)
        manager.executeSyncManually(current)
        let task = try XCTUnwrap(manager.runningTaskForTesting(sync.id), "no Task installed", file: file, line: line)
        // The watchdog cancels the run itself: cancelling the group alone would not reach
        // the unstructured Task, and a stuck run would then hang the whole suite.
        let finished = await withTaskGroup(of: Bool.self) { group in
            group.addTask { await task.value; return true }
            group.addTask {
                try? await Task.sleep(nanoseconds: UInt64(timeout * 1e9))
                task.cancel()
                return false
            }
            let first = await group.next() ?? false
            group.cancelAll()
            return first
        }
        if !finished { XCTFail("run did not finish in \(Int(timeout))s", file: file, line: line) }
        return try XCTUnwrap(lastExecution(of: sync, excluding: seen), "no execution was recorded", file: file, line: line)
    }

    /// The execution record a run just wrote. Records are stored with whole-second
    /// dates, so two runs inside one second cannot be told apart by date; compare
    /// against the ids that existed before the run instead.
    func lastExecution(of sync: ScheduledSync, excluding seen: Set<UUID> = []) -> SyncExecution? {
        ExecutionStorage.shared.loadAllExecutions()
            .filter { $0.syncId == sync.id && !seen.contains($0.id) }
            .max { $0.startDate < $1.startDate }
    }

    func executionIDs(of sync: ScheduledSync) -> Set<UUID> {
        Set(ExecutionStorage.shared.loadAllExecutions().filter { $0.syncId == sync.id }.map(\.id))
    }
}

final class ScheduledSyncEngineRunTests: SyncEngineRunCase {

    func testSecondRunOfAnUnchangedTreeChecksButTransfersNothing() async throws {
        try src("a.txt", "alpha")
        try src("b.txt", "bravo")
        let sync = makeSync(.copy)
        try await run(sync)

        let second = try await run(sync)

        XCTAssertEqual(second.status, .completed)
        XCTAssertEqual(second.filesTransferred, 0)
        XCTAssertEqual(second.bytesTransferred, 0)
        XCTAssertEqual(ExecutionStorage.shared.loadAllExecutions().filter { $0.syncId == sync.id }.count, 2)
    }

    func testCopyNeverDeletesDestinationOnlyFiles() async throws {
        try src("keep.txt", "kept")
        try dst("only-at-destination.txt", "survives")
        let execution = try await run(makeSync(.copy))
        XCTAssertEqual(readDst("only-at-destination.txt"), "survives")
        XCTAssertEqual(execution.deletes ?? 0, 0)
    }

    func testMoveEmptiesTheSource() async throws {
        try src("m1.txt", "one")
        try src("sub/m2.txt", "two")
        let execution = try await run(makeSync(.move))
        XCTAssertEqual(execution.status, .completed)
        XCTAssertEqual(readDst("sub/m2.txt"), "two")
        XCTAssertNil(readSrc("m1.txt"), "a move leaves nothing at the source")
        XCTAssertNil(readSrc("sub/m2.txt"))
    }

    func testFilterAndSizeLimitsKeepExcludedFilesAtHome() async throws {
        try src("keep.txt", "kept")
        try src("skip.tmp", "excluded")
        try src("huge.bin", String(repeating: "x", count: 4096))
        let sync = makeSync(.copy) {
            $0.filters = [SyncFilter(type: .exclude, pattern: "*.tmp")]
            $0.maxSize = "1k"
        }
        let execution = try await run(sync)
        XCTAssertEqual(execution.status, .completed)
        XCTAssertEqual(readDst("keep.txt"), "kept")
        XCTAssertNil(readDst("skip.tmp"))
        XCTAssertNil(readDst("huge.bin"))
    }

    func testMissingSourceFailsTheRunWithAnExplanation() async throws {
        let sync = makeSync(.copy) { $0.sourcePath = "\(folder)/does-not-exist" }
        let execution = try await run(sync)
        XCTAssertEqual(execution.status, .failed)
        XCTAssertFalse((execution.errorMessage ?? "").isEmpty)
        let row = try XCTUnwrap(stored(sync))
        XCTAssertEqual(row.lastRunStatus, .failed)
        XCTAssertFalse((row.lastRunError ?? "").isEmpty)
        XCTAssertFalse(manager.isScheduledSyncInFlight(sync.id))
    }

    /// The engine reads a run's counts from `core/stats` for the sync's group and clears
    /// the group afterwards (`core/stats-delete`); a second run must start from zero.
    func testGroupStatsStartFromZeroAfterStatsDeleteAndSkipUnchangedFiles() async throws {
        try src("a.txt", "alpha")
        let params: [String: Any] = ["srcFs": "qa_local:\(folder)", "dstFs": "qa_other:\(folder)", "_group": "probe-\(folder)"]
        _ = try await harness.rc("sync/copy", params)
        let first = try await harness.rc("core/stats", ["group": "probe-\(folder)"])
        XCTAssertEqual((first["transfers"] as? NSNumber)?.intValue, 1, "\(first)")
        _ = try await harness.rc("core/stats-delete", ["group": "probe-\(folder)"])
        let cleared = try await harness.rc("core/stats", ["group": "probe-\(folder)"])
        XCTAssertEqual((cleared["transfers"] as? NSNumber)?.intValue, 0, "\(cleared)")
        _ = try await harness.rc("sync/copy", params)
        let second = try await harness.rc("core/stats", ["group": "probe-\(folder)"])
        XCTAssertEqual((second["transfers"] as? NSNumber)?.intValue, 0, "an unchanged file is checked, not transferred: \(second)")
        XCTAssertEqual((second["checks"] as? NSNumber)?.intValue, 1, "\(second)")
    }

    /// What real rclone says about a job it does not know: the HTTP status and body the
    /// poll loop's vanished-job guard has to cope with.
    func testRealRcloneAnswersAnUnknownJobWithAnErrorBodyAndNoFinishedField() async throws {
        var request = URLRequest(url: harness.rcURL.appendingPathComponent("job/status"))
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: ["jobid": 987_654])
        let (data, response) = try await URLSession.shared.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? -1
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertFalse(ScheduledSyncManager.jobStatusReportsState(json), "no `finished` field: \(json)")
        XCTAssertEqual(status, 500, "HTTP status of rclone's job-not-found answer (body \(json))")
    }
}
