//
//  SyncIntegrityServiceTests.swift
//  EnterSpaceTests
//
//  The integrity service end to end over a scripted rclone RC server: a check
//  of a Copy / Sync (count phase, compare phase, issue roll-up, caps), the
//  repair that re-sends exactly the listed paths, cancel, the scheduler's
//  due-check loop, the notification the scheduled path raises, and the report
//  store's persistence rules.
//
//  Hermetic: every service here has its own report file in a temp directory
//  (never the real IntegrityReports.json), rclone is a loopback stub, the
//  shared manager's syncs are stashed by `SyncUIHostingCase`, and
//  notifications go to a sink instead of the notification center. Photos
//  backups are not exercised: their check drives PhotoKit.
//

import XCTest
@testable import EnterSpace

@MainActor
final class SyncIntegrityServiceTests: SyncUIHostingCase {

    private var stub: StubRCServer!
    private var reportDir: URL!
    private var service: SyncIntegrityService!
    private var notes: [(title: String, body: String)] = []
    private var savedLoaded = false
    private var savedPoll: UInt64 = 0

    override func setUp() async throws {
        try await super.setUp()
        stub = try StubRCServer()
        Rclone.qaRcUrlOverride = stub.url
        reportDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("es-integrity-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: reportDir, withIntermediateDirectories: true)
        service = SyncIntegrityService(storeURL: reportDir.appendingPathComponent("reports.json"))
        notes = []
        SyncIntegrityService.notificationSinkForTesting = { [weak self] title, body in
            MainActor.assumeIsolated { self?.notes.append((title, body)) }
        }
        savedPoll = SyncIntegrityService.pollNanos
        SyncIntegrityService.pollNanos = 5_000_000
        savedLoaded = ScheduledSyncManager.shared.hasAttemptedInitialLoad
    }

    override func tearDown() async throws {
        SyncIntegrityService.notificationSinkForTesting = nil
        SyncIntegrityService.pollNanos = savedPoll
        ScheduledSyncManager.shared.hasAttemptedInitialLoad = savedLoaded
        stub.stop()
        stub = nil
        try? FileManager.default.removeItem(at: reportDir)
        service = nil
        try await super.tearDown()
    }

    // MARK: Fixtures

    private func copySync(_ name: String = "Docs", type: ScheduledSync.SyncType = .copy) -> ScheduledSync {
        var s = Self.sync(name, type: type, source: "/Users/qa/Documents", destinationRemote: "s3main", destination: "backups/docs")
        s.maintenance = SyncMaintenance()
        return s
    }

    /// Script the RC calls a files check makes. Job 1 is the count, job 2 is the compare.
    private func scriptCheck(count: Int? = 10, missing: [String] = [], differ: [String] = [], unreadable: [String] = [],
                             checks: Int = 5) {
        stub.on("operations/size") { _, _ in
            count == nil ? .error("count failed", path: "operations/size") : .init(["jobid": 1])
        }
        stub.on("operations/check", json: ["jobid": 2])
        stub.on("job/status") { req, _ in
            let id = req.body["jobid"] as? Int ?? 0
            if id == 1 { return .init(["finished": true, "output": ["count": count ?? 0, "bytes": 1000]]) }
            return .init(["finished": true,
                          "output": ["missingOnDst": missing, "differ": differ, "error": unreadable]])
        }
        stub.on("core/stats", json: ["checks": checks, "totalChecks": checks + 2])
        stub.on("operations/copyfile", json: [:])
        stub.on("job/stop", json: [:])
    }

    private func install(_ sync: ScheduledSync) {
        ScheduledSyncManager.shared.scheduledSyncs = [sync]
    }

    // MARK: Verify

    func testCleanCheckFilesAReportAndStampsTheMaintenanceClock() async throws {
        let sync = copySync()
        install(sync)
        scriptCheck(count: 10, checks: 10)
        let reportOpt = await service.verify(sync)
        let report = try XCTUnwrap(reportOpt)
        XCTAssertTrue(report.isClean)
        XCTAssertEqual(report.checked, 10, "the counted total wins over the engine's own count")
        XCTAssertFalse(report.isPhotos)
        XCTAssertFalse(report.wasScheduled)
        XCTAssertNotNil(report.finishedAt)
        XCTAssertEqual(service.latest(for: sync.id)?.id, report.id)
        XCTAssertFalse(service.isBusy(sync.id), "busy is released once the report is filed")
        XCTAssertNil(service.progress[sync.id])
        XCTAssertNotNil(ScheduledSyncManager.shared.scheduledSyncs.first?.maintenance.lastIntegrityCheckAt)
        XCTAssertEqual(IntegrityTotalsCache.get(sync.id), 10)
        UserDefaults.standard.removeObject(forKey: "integrity.lastItemCount.\(sync.id.uuidString)")

        let size = try XCTUnwrap(stub.requests(to: "operations/size").first)
        XCTAssertEqual(size.body["fs"] as? String, ScheduledSync.localFsString(path: "/Users/qa/Documents", linksMode: sync.linksMode))
        let check = try XCTUnwrap(stub.requests(to: "operations/check").first)
        XCTAssertEqual(check.body["dstFs"] as? String, "s3main:backups/docs")
        XCTAssertEqual(check.body["oneWay"] as? Bool, true)
        XCTAssertEqual(check.body["missingOnDst"] as? Bool, true)
        XCTAssertEqual(check.body["missingOnSrc"] as? Bool, false)
        XCTAssertEqual(check.body["_async"] as? Bool, true)
        XCTAssertNil(check.body["_config"])
    }

    func testTheSyncsOwnFiltersRideAlongOnBothCalls() async throws {
        var sync = copySync()
        sync.filters = [SyncFilter(type: .exclude, pattern: "*.tmp")]
        install(sync)
        scriptCheck()
        _ = await service.verify(sync)
        let size = try XCTUnwrap(stub.requests(to: "operations/size").first)
        let check = try XCTUnwrap(stub.requests(to: "operations/check").first)
        XCTAssertNotNil(size.body["_filter"])
        XCTAssertNotNil(check.body["_filter"])
    }

    func testSizeOnlySyncSendsTheConfigOverride() async throws {
        var sync = copySync()
        sync.useSizeOnly = true
        install(sync)
        scriptCheck()
        _ = await service.verify(sync)
        let check = try XCTUnwrap(stub.requests(to: "operations/check").first)
        XCTAssertEqual((check.body["_config"] as? [String: Any])?["SizeOnly"] as? Bool, true)
    }

    func testFindingsRollUpByKind() async throws {
        let sync = copySync("Mirror", type: .sync)
        install(sync)
        scriptCheck(missing: ["a.txt", "b/c.txt"], differ: ["d.bin"], unreadable: ["locked.db"])
        let reportOpt = await service.verify(sync)
        let report = try XCTUnwrap(reportOpt)
        XCTAssertFalse(report.isClean)
        XCTAssertEqual(report.issues.map(\.kind), [.missing, .missing, .contentMismatch, .unreadable])
        XCTAssertEqual(report.issues.map(\.path), ["a.txt", "b/c.txt", "d.bin", "locked.db"])
        XCTAssertEqual(report.totalProblemCount, 4)
        XCTAssertTrue(notes.isEmpty, "an on-demand check never raises a notification")
    }

    func testACountThatFailsOnlyMakesTheProgressIndeterminate() async throws {
        let sync = copySync()
        install(sync)
        scriptCheck(count: nil, missing: ["x"], checks: 7)
        let reportOpt = await service.verify(sync)
        let report = try XCTUnwrap(reportOpt)
        XCTAssertNil(report.failure, "counting failing must not fail the check")
        XCTAssertEqual(report.checked, 7, "falls back to rclone's own checks counter")
        XCTAssertEqual(report.issues.count, 1)
    }

    func testAJobThatErrorsFilesAFailedReport() async throws {
        let sync = copySync()
        install(sync)
        scriptCheck()
        stub.on("job/status") { req, _ in
            let id = req.body["jobid"] as? Int ?? 0
            if id == 1 { return .init(["finished": true, "output": ["count": 4]]) }
            return .init(["finished": true, "error": "directory not found"])
        }
        let reportOpt = await service.verify(sync)
        let report = try XCTUnwrap(reportOpt)
        XCTAssertEqual(report.failure, "directory not found")
        XCTAssertFalse(report.isClean)
        XCTAssertTrue(report.issues.isEmpty)
    }

    func testAnHTTPErrorFromRcloneIsReportedWithItsMessage() async throws {
        let sync = copySync()
        install(sync)
        scriptCheck()
        stub.on("operations/check") { _, _ in .error("remote is offline", path: "operations/check", status: 500) }
        let reportOpt = await service.verify(sync)
        let report = try XCTUnwrap(reportOpt)
        XCTAssertEqual(report.failure, "remote is offline")
    }

    func testAJobThatNeverStartsIsReported() async throws {
        let sync = copySync()
        install(sync)
        scriptCheck()
        stub.on("operations/check", json: ["oops": true])
        let reportOpt = await service.verify(sync)
        let report = try XCTUnwrap(reportOpt)
        XCTAssertEqual(report.failure, "rclone did not start the check.")
    }

    func testAnUnresolvableBookmarkFailsTheCheckBeforeTouchingRclone() async throws {
        var sync = copySync()
        sync.destinationRemote = nil
        sync.destinationPath = "/Users/qa/Backup"
        sync.destinationBookmarkData = Data([1, 2, 3])
        install(sync)
        scriptCheck()
        let reportOpt = await service.verify(sync)
        let report = try XCTUnwrap(reportOpt)
        XCTAssertNotNil(report.failure)
        XCTAssertEqual(stub.callCount("operations/check"), 0)
    }

    func testMoveAndBisyncCannotBeVerified() async {
        for type in [ScheduledSync.SyncType.move, .bisync] {
            let sync = copySync(type: type)
            let report = await service.verify(sync)
            XCTAssertNil(report)
            XCTAssertFalse(service.isBusy(sync.id))
        }
        XCTAssertEqual(stub.requests(to: "operations/check").count, 0)
    }

    func testABusyOrRunningSyncIsLeftAlone() async throws {
        let sync = copySync()
        install(sync)
        scriptCheck()
        service.seedForTesting(activity: [sync.id: "Comparing with the source"])
        let busy = await service.verify(sync)
        XCTAssertNil(busy)
        service.seedForTesting(activity: [:])
        ScheduledSyncManager.shared.activeExecutions = [Self.execution(for: sync, status: .running)]
        let running = await service.verify(sync)
        XCTAssertNil(running, "checks wait for a running sync to finish")
        XCTAssertEqual(stub.callCount("operations/check"), 0)
    }

    func testRowsBeyondTheCapAreCountedNotStored() async throws {
        let sync = copySync()
        install(sync)
        let paths = (0..<(IntegrityReport.issueCap + 25)).map { "f\($0).txt" }
        scriptCheck(missing: paths)
        let reportOpt = await service.verify(sync)
        let report = try XCTUnwrap(reportOpt)
        XCTAssertEqual(report.issues.count, IntegrityReport.issueCap)
        XCTAssertEqual(report.droppedIssues, 25)
        XCTAssertEqual(report.totalProblemCount, IntegrityReport.issueCap + 25)
    }

    // MARK: Cancel

    func testCancellingARunningCheckFilesNoReport() async throws {
        let sync = copySync()
        install(sync)
        scriptCheck()
        stub.on("job/status", json: ["finished": false])
        let task = Task { await self.service.verify(sync) }
        for _ in 0..<2000 where !service.isBusy(sync.id) { await Task.yield() }
        XCTAssertTrue(service.isBusy(sync.id))
        service.cancel(sync.id)
        XCTAssertTrue(service.isCancelling(sync.id))
        XCTAssertEqual(service.activity[sync.id], "Cancelling…")
        let result = await task.value
        XCTAssertNil(result)
        XCTAssertTrue(service.reports.isEmpty, "a half-finished comparison would list everything unreached as missing")
        XCTAssertFalse(service.isBusy(sync.id))
        XCTAssertFalse(service.isCancelling(sync.id))
    }

    func testCancelWhenNothingIsRunningDoesNothing() {
        let id = UUID()
        service.cancel(id)
        XCTAssertFalse(service.isCancelling(id))
        XCTAssertNil(service.activity[id])
    }

    // MARK: Repair

    func testRepairResendsEachListedFileThenMarksThemRepaired() async throws {
        let sync = copySync()
        install(sync)
        scriptCheck(missing: ["a.txt", "dir/b.txt"], differ: ["c.bin"], unreadable: ["locked.db"])
        let reportOpt = await service.verify(sync)
        let report = try XCTUnwrap(reportOpt)
        await service.repair(reportID: report.id)

        let sent = stub.requests(to: "operations/copyfile").map { $0.body["srcRemote"] as? String ?? "" }.sorted()
        XCTAssertEqual(sent, ["a.txt", "c.bin", "dir/b.txt"], "unreadable rows are not re-sent")
        let first = try XCTUnwrap(stub.requests(to: "operations/copyfile").first)
        XCTAssertEqual(first.body["dstFs"] as? String, "s3main:backups/docs")
        XCTAssertEqual(first.body["srcRemote"] as? String, first.body["dstRemote"] as? String)

        let after = try XCTUnwrap(service.latest(for: sync.id))
        XCTAssertEqual(after.repairState, .finished)
        XCTAssertNotNil(after.repairedAt)
        XCTAssertEqual(after.openIssues.map(\.kind), [.unreadable])
        XCTAssertFalse(service.isBusy(sync.id))
    }

    func testAFailedCopyLeavesThatRowOpen() async throws {
        let sync = copySync()
        install(sync)
        scriptCheck(missing: ["ok.txt", "bad.txt"])
        stub.on("operations/copyfile") { req, _ in
            (req.body["srcRemote"] as? String) == "bad.txt"
                ? .error("quota exceeded", path: "operations/copyfile") : .init([:])
        }
        let reportOpt = await service.verify(sync)
        let report = try XCTUnwrap(reportOpt)
        await service.repair(reportID: report.id)
        let after = try XCTUnwrap(service.latest(for: sync.id))
        XCTAssertEqual(after.openIssues.map(\.path), ["bad.txt"])
        XCTAssertEqual(after.repairState, .finished)
    }

    func testRepairIgnoresUnknownReportsMissingSyncsAndRunningSyncs() async throws {
        let sync = copySync()
        install(sync)
        scriptCheck(missing: ["a"])
        let reportOpt = await service.verify(sync)
        let report = try XCTUnwrap(reportOpt)

        await service.repair(reportID: UUID())
        XCTAssertEqual(stub.callCount("operations/copyfile"), 0)

        ScheduledSyncManager.shared.activeExecutions = [Self.execution(for: sync, status: .running)]
        await service.repair(reportID: report.id)
        XCTAssertEqual(stub.callCount("operations/copyfile"), 0, "a running sync blocks the repair")
        ScheduledSyncManager.shared.activeExecutions = []

        ScheduledSyncManager.shared.scheduledSyncs = []
        await service.repair(reportID: report.id)
        XCTAssertEqual(stub.callCount("operations/copyfile"), 0, "the sync was deleted")
        XCTAssertEqual(service.latest(for: sync.id)?.repairState, .notStarted)
    }

    func testRepairWithNoEndpointFailsWithTheReason() async throws {
        var sync = copySync()
        install(sync)
        scriptCheck(missing: ["a"])
        let reportOpt = await service.verify(sync)
        let report = try XCTUnwrap(reportOpt)
        // The sync's folder bookmark goes stale after the check.
        sync.destinationRemote = nil
        sync.destinationPath = "/Users/qa/Backup"
        sync.destinationBookmarkData = Data([9, 9])
        install(sync)
        await service.repair(reportID: report.id)
        let after = try XCTUnwrap(service.latest(for: sync.id))
        XCTAssertTrue(after.failure?.hasPrefix("Repair stopped:") == true, after.failure ?? "nil")
        XCTAssertEqual(after.repairState, .finished)
        XCTAssertTrue(after.issues.allSatisfy { !$0.repaired })
    }

    func testAutoRepairHandsOverAndANotificationReportsTheOutcome() async throws {
        var sync = copySync()
        sync.maintenance = SyncMaintenance(integrityCheckEveryHours: 24, autoRepair: true)
        install(sync)
        scriptCheck(missing: ["a.txt", "b.txt"])
        let reportOpt = await service.verify(sync, scheduled: true, autoRepair: true)
        let report = try XCTUnwrap(reportOpt)
        XCTAssertTrue(report.wasScheduled)
        XCTAssertEqual(report.repairState, .finished)
        XCTAssertTrue(report.isClean)
        XCTAssertEqual(notes.count, 1)
        XCTAssertEqual(notes.first?.title, "Docs: repaired")
        XCTAssertEqual(notes.first?.body, "Everything that was missing is back.")
    }

    func testAutoRepairThatLeavesRowsSaysHowManyRemain() async throws {
        let sync = copySync()
        install(sync)
        scriptCheck(missing: ["a.txt", "b.txt"])
        stub.on("operations/copyfile") { req, _ in
            (req.body["srcRemote"] as? String) == "b.txt" ? .error("nope", path: "x") : .init([:])
        }
        _ = await service.verify(sync, scheduled: true, autoRepair: true)
        XCTAssertEqual(notes.first?.title, "Docs: repaired")
        XCTAssertEqual(notes.first?.body, "1 item still needs attention.")
    }

    // MARK: Notifications

    func testScheduledNotificationsByOutcome() async throws {
        let sync = copySync()
        install(sync)

        scriptCheck()
        _ = await service.verify(sync, scheduled: true)
        XCTAssertTrue(notes.isEmpty, "a clean scheduled check is good news, not an interruption")

        scriptCheck(missing: ["one"])
        _ = await service.verify(sync, scheduled: true)
        XCTAssertEqual(notes.last?.title, "Docs: 1 item missing or wrong")
        XCTAssertEqual(notes.last?.body, "Open the integrity report to review or repair.")

        scriptCheck(missing: ["one", "two"])
        _ = await service.verify(sync, scheduled: true)
        XCTAssertEqual(notes.last?.title, "Docs: 2 items missing or wrong")

        stub.on("operations/check", json: ["oops": true])
        _ = await service.verify(sync, scheduled: true)
        XCTAssertEqual(notes.last?.title, "Docs: check could not finish")
        XCTAssertEqual(notes.last?.body, "rclone did not start the check.")
        XCTAssertEqual(notes.count, 3)
    }

    // MARK: Scheduler

    func testRunDueChecksOnlyEnabledSyncsWhoseIntervalHasElapsed() async throws {
        ScheduledSyncManager.shared.hasAttemptedInitialLoad = true
        scriptCheck()

        var due = copySync("Due")
        due.isEnabled = true
        due.maintenance = SyncMaintenance(integrityCheckEveryHours: 24)
        var recent = copySync("Recent")
        recent.isEnabled = true
        recent.maintenance = SyncMaintenance(integrityCheckEveryHours: 24)
        recent.maintenance.lastIntegrityCheckAt = Date()
        var off = copySync("Off")
        off.isEnabled = true
        var disabled = copySync("Disabled")
        disabled.maintenance = SyncMaintenance(integrityCheckEveryHours: 24)
        var move = copySync("Move", type: .move)
        move.isEnabled = true
        move.maintenance = SyncMaintenance(integrityCheckEveryHours: 24)
        var busy = copySync("Busy")
        busy.isEnabled = true
        busy.maintenance = SyncMaintenance(integrityCheckEveryHours: 24)
        ScheduledSyncManager.shared.scheduledSyncs = [due, recent, off, disabled, move, busy]
        service.seedForTesting(activity: [busy.id: "Comparing with the source"])

        await service.runDue()
        XCTAssertEqual(service.reports.map(\.syncName), ["Due"])
        XCTAssertEqual(service.reports.first?.wasScheduled, true)
    }

    func testRunDueWaitsForTheInitialLoad() async throws {
        ScheduledSyncManager.shared.hasAttemptedInitialLoad = false
        var due = copySync("Due")
        due.isEnabled = true
        due.maintenance = SyncMaintenance(integrityCheckEveryHours: 24)
        install(due)
        scriptCheck()
        await service.runDue()
        XCTAssertTrue(service.reports.isEmpty)
        XCTAssertEqual(stub.callCount("operations/check"), 0)
    }

    func testStartSchedulerIsIdempotent() async {
        ScheduledSyncManager.shared.hasAttemptedInitialLoad = false
        service.startScheduler()
        service.startScheduler()
        await Task.yield()
        XCTAssertTrue(service.reports.isEmpty)
    }

    // MARK: Store

    func testReportsPersistAcrossInstancesAndDeleteRemovesThem() async throws {
        let sync = copySync()
        install(sync)
        scriptCheck(missing: ["a"])
        let reportOpt = await service.verify(sync)
        let report = try XCTUnwrap(reportOpt)

        let reopened = SyncIntegrityService(storeURL: reportDir.appendingPathComponent("reports.json"))
        XCTAssertEqual(reopened.reports.map(\.id), [report.id])
        XCTAssertEqual(reopened.reports(for: sync.id).count, 1)
        XCTAssertTrue(reopened.reports(for: UUID()).isEmpty)

        reopened.delete(report.id)
        XCTAssertTrue(reopened.reports.isEmpty)
        let again = SyncIntegrityService(storeURL: reportDir.appendingPathComponent("reports.json"))
        XCTAssertTrue(again.reports.isEmpty)
    }

    func testAReportLeftMidRepairByAQuitLoadsAsFinished() throws {
        let url = reportDir.appendingPathComponent("mid.json")
        var r = IntegrityReport(syncID: UUID(), syncName: "S", isPhotos: false, startedAt: Date())
        r.repairState = .running
        try JSONEncoder().encode([r]).write(to: url)
        let loaded = SyncIntegrityService(storeURL: url)
        XCTAssertEqual(loaded.reports.first?.repairState, .finished)
    }

    func testAnUnreadableStoreLoadsEmpty() throws {
        let url = reportDir.appendingPathComponent("junk.json")
        try Data("not json".utf8).write(to: url)
        XCTAssertTrue(SyncIntegrityService(storeURL: url).reports.isEmpty)
        XCTAssertTrue(SyncIntegrityService(storeURL: reportDir.appendingPathComponent("absent.json")).reports.isEmpty)
    }

    func testOnlyTheLatestTenReportsPerSyncAreKept() async throws {
        let sync = copySync()
        install(sync)
        scriptCheck()
        for _ in 0..<12 { _ = await service.verify(sync) }
        XCTAssertEqual(service.reports(for: sync.id).count, 10)
        let times = service.reports(for: sync.id).map(\.startedAt)
        XCTAssertEqual(times, times.sorted(by: >), "newest first")
    }

    func testPhaseHandlerCopiesProgressOnlyWhileBusy() async throws {
        // The repair's progress handler is the same closure the check uses; here the
        // observable contract is that a finished run leaves no live progress behind.
        let sync = copySync()
        install(sync)
        scriptCheck(missing: ["a"])
        let reportOpt = await service.verify(sync)
        let report = try XCTUnwrap(reportOpt)
        await service.repair(reportID: report.id)
        XCTAssertTrue(service.progress.isEmpty)
        XCTAssertTrue(service.activity.isEmpty)
    }
}
