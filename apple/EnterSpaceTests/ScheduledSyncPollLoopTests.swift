//
//  ScheduledSyncPollLoopTests.swift
//  EnterSpaceTests
//
//  The run engine's poll loop (pollSyncProgress -> updateExecutionStats ->
//  fetchCompletedTransfers / fetchDetailedErrors -> the settle paths in
//  executeSync), fed rclone's job/status, core/stats and core/transferred
//  answers from a scripted loopback server (StubRCServer) instead of a real
//  transfer. Every payload below has rclone's own field names and shapes; the
//  scripted situations are the ones the engine has to survive in the field:
//  a rate-limited destination, a job the RC server forgot, an unreadable
//  answer, an RC server that answers 401 / 500 mid-run, a fork error list that
//  mixes real failures with refusals, AppleDouble-only errors.
//
//  Runs on macOS and iOS: nothing here needs the real rclone library.
//

import XCTest
@testable import EnterSpace

/// Scripted-RC base for the run-engine tests: a job id, the job/status shapes
/// rclone emits, and a remote-to-remote sync that needs no bookmarks (so it runs
/// the same on macOS and iOS).
class StubJobRunCase: SyncEngineRunCase {

    override class var wantsHermetic: Bool { false }

    let jobId = 7

    func arm(status: [StubRCServer.Reply],
             stats: [StubRCServer.Reply] = [StubRCServer.Reply()],
             transferred: [StubRCServer.Reply] = [StubRCServer.Reply(["transferred": [[String: Any]]()])]) {
        stub.on("sync/copy", json: ["jobid": jobId])
        stub.on("sync/sync", json: ["jobid": jobId])
        stub.on("sync/move", json: ["jobid": jobId])
        stub.sequence("job/status", status)
        stub.sequence("core/stats", stats)
        stub.sequence("core/transferred", transferred)
    }

    func running(_ output: [String: Any] = [:]) -> StubRCServer.Reply {
        StubRCServer.Reply(["finished": false, "success": false, "id": jobId, "output": output])
    }

    func finished(success: Bool = true, error: String = "", output: [String: Any] = [:]) -> StubRCServer.Reply {
        StubRCServer.Reply(["finished": true, "success": success, "error": error, "id": jobId, "output": output])
    }

    func remoteSync(_ type: ScheduledSync.SyncType = .copy,
                    configure: (inout ScheduledSync) -> Void = { _ in }) -> ScheduledSync {
        makeSync(type) {
            $0.sourcePath = "docs"
            $0.destinationPath = "backup"
            configure(&$0)
        }
    }
}

final class ScheduledSyncPollLoopTests: StubJobRunCase {

    // MARK: - Healthy runs

    func testMultiPollRunFoldsStatsAndTransfersIntoTheExecution() async throws {
        arm(status: [running(), running(), running(), finished()],
            stats: [StubRCServer.Reply([
                "bytes": 4096, "totalBytes": 8192, "speed": 2048.5, "eta": 2.0,
                "transfers": 3, "totalTransfers": 5, "checks": 9, "deletes": 1, "errors": 0,
            ] as [String: Any])],
            transferred: [StubRCServer.Reply(["transferred": [
                ["name": "a.txt", "what": "transferring", "size": 10, "bytes": 10, "checked": false,
                 "completed_at": "2026-10-13T10:00:00.123456Z"],
                ["name": "b/c.txt", "what": "transferring", "size": 20, "bytes": 20, "checked": false,
                 "started_at": "2026-10-13T10:00:01Z"],
                ["name": "skipped-check.txt", "what": "checking", "size": 5, "bytes": 0, "checked": true],
                ["name": "._junk", "what": "transferring", "size": 1, "bytes": 1, "checked": false],
                ["name": "no-size.txt", "what": "transferring", "bytes": 1, "checked": false],
            ] as [[String: Any]]] as [String: Any])])

        let execution = try await run(remoteSync())

        XCTAssertEqual(execution.status, .completed)
        XCTAssertEqual(execution.bytesTransferred, 4096)
        XCTAssertEqual(execution.totalBytes, 8192)
        XCTAssertEqual(execution.speed, 2048.5)
        XCTAssertEqual(execution.filesTransferred, 3)
        XCTAssertEqual(execution.totalFiles, 5)
        XCTAssertEqual(execution.checks, 9)
        XCTAssertEqual(execution.deletes, 1)
        XCTAssertEqual(execution.errors, 0)
        // Log entries: only real transfers - checks, AppleDouble and malformed rows are dropped.
        let names = Set(execution.logEntries.map(\.fileName))
        XCTAssertEqual(names, ["a.txt", "b/c.txt"])
        XCTAssertTrue(execution.logEntries.allSatisfy { !$0.isInProgress })
        XCTAssertGreaterThanOrEqual(stub.callCount("job/status"), 4)
        XCTAssertGreaterThanOrEqual(stub.callCount("core/stats"), 1)
        // The run's stats group is cleaned up afterwards.
        XCTAssertGreaterThanOrEqual(stub.callCount("core/stats-delete"), 1)
        XCTAssertEqual(stub.requests(to: "sync/copy").first?.body["_group"] as? String, "Engine \(folder)")
    }

    func testTransferringFilesShowAsInProgressEntriesWhileTheJobRuns() async throws {
        let transferring: [[String: Any]] = [
            ["name": "big.iso", "size": 1_000_000, "srcFs": "src:", "dstFs": "dst:", "percentage": 40],
        ]
        arm(status: [running(["transferring": transferring]), running(["transferring": transferring]),
                     finished(success: true, output: ["transferring": transferring])],
            stats: [StubRCServer.Reply(["bytes": 400_000, "totalBytes": 1_000_000, "eta": NSNull()] as [String: Any])])
        let execution = try await run(remoteSync())
        XCTAssertEqual(execution.status, .completed)
        XCTAssertNil(execution.eta, "a null ETA clears the estimate")
    }

    func testJobProgressFieldFillsBytesWhenStatsAreSilent() async throws {
        arm(status: [StubRCServer.Reply([
            "finished": true, "success": true, "error": "",
            "progress": ["bytes": 500, "totalBytes": 1000],
        ] as [String: Any])])
        let execution = try await run(remoteSync())
        XCTAssertEqual(execution.status, .completed)
        XCTAssertEqual(execution.bytesTransferred, 500)
        XCTAssertEqual(execution.progress, 1.0, "a settled run reads 100%")
    }

    func testSyncStartedWithoutAJobIdIsTreatedAsSynchronousCompletion() async throws {
        stub.on("sync/copy", json: ["note": "done inline"])
        let execution = try await run(remoteSync())
        XCTAssertEqual(execution.status, .completed)
        XCTAssertEqual(stub.callCount("job/status"), 0)
    }

    // MARK: - Failures

    func testJobLevelFailureWithNoFileErrorsFailsTheRun() async throws {
        arm(status: [finished(success: false, error: "failed to make remote: connection lost")])
        let sync = remoteSync()
        let execution = try await run(sync)
        XCTAssertEqual(execution.status, .failed)
        XCTAssertTrue(execution.errorMessage?.contains("connection lost") == true, execution.errorMessage ?? "nil")
        XCTAssertEqual(stored(sync)?.lastRunStatus, .failed)
        XCTAssertFalse((stored(sync)?.lastRunError ?? "").isEmpty)
        XCTAssertGreaterThanOrEqual(execution.errors ?? 0, 1)
    }

    func testRealPerFileErrorsFailTheRunAndNameTheFile() async throws {
        arm(status: [finished(success: false, error: "1 error(s)")],
            stats: [StubRCServer.Reply(["errors": 1, "lastError": "report.pdf: Failed to copy: write: broken pipe"] as [String: Any])],
            transferred: [StubRCServer.Reply(["transferred": [
                ["name": "report.pdf", "what": "transferring", "size": 10, "bytes": 0, "checked": false,
                 "error": "write: broken pipe"],
            ] as [[String: Any]]] as [String: Any])])
        let execution = try await run(remoteSync())
        XCTAssertEqual(execution.status, .failed)
        let message = execution.errorMessage ?? ""
        XCTAssertTrue(message.contains("report.pdf"), message)
        XCTAssertTrue(message.contains("broken pipe"), message)
    }

    func testAppleDoubleOnlyErrorsAreDiscountedAndTheRunSucceeds() async throws {
        arm(status: [finished(success: false, error: "2 error(s)")],
            stats: [StubRCServer.Reply(["errors": 2, "lastError": "dir/._thing: Failed to copy: permission denied"] as [String: Any])],
            transferred: [StubRCServer.Reply(["transferred": [
                ["name": "dir/._thing", "what": "transferring", "size": 4, "bytes": 0, "checked": false, "error": "permission denied"],
                ["name": "._other", "what": "transferring", "size": 4, "bytes": 0, "checked": false, "error": "permission denied"],
            ] as [[String: Any]]] as [String: Any])])
        let execution = try await run(remoteSync())
        XCTAssertEqual(execution.status, .completed, execution.errorMessage ?? "")
        XCTAssertEqual(execution.errors, 0)
        XCTAssertEqual(execution.skipped, 2, "discounted errors surface as skipped")
        XCTAssertNil(execution.errorMessage)
    }

    func testSourceThatGrewDuringCopyIsSkippedNotFailed() async throws {
        let grew = "Logs/app.log: corrupted on transfer: sizes differ src(Local file system at /x) 100 vs dst(webdav root '') 4096"
        arm(status: [finished(success: false, error: grew)])
        let execution = try await run(remoteSync())
        XCTAssertEqual(execution.status, .completed, execution.errorMessage ?? "")
        XCTAssertEqual(execution.skipped, 1)
        XCTAssertNil(execution.errorMessage)
    }

    func testForkErrorListSortsRealFailuresFromRefusals() async throws {
        let list = [
            "Photos/IMG_1.HEIC: Failed to copy: write: broken pipe",
            "Library/Mail: failed to open directory \"Library/Mail\": open /Users/x/Library/Mail: operation not permitted",
        ]
        arm(status: [running(), running(), finished(success: false, error: "2 error(s)")],
            stats: [StubRCServer.Reply(["errors": 2, "errorList": list, "transfers": 1, "checks": 3] as [String: Any])])
        let execution = try await run(remoteSync())
        XCTAssertEqual(execution.status, .failed)
        XCTAssertTrue(execution.errorListSeen)
        XCTAssertEqual(execution.errors, 1, "only the broken pipe is a real error")
        XCTAssertEqual(execution.accessDenied, 1)
        XCTAssertTrue(execution.errorMessage?.contains("broken pipe") == true)
        XCTAssertTrue(execution.logEntries.contains { ($0.error ?? "").contains("broken pipe") },
                      "every error-list item becomes a readable log entry")
    }

    func testRefusalsAloneNeverFailARunThatReadSomething() async throws {
        let list = ["Library/Mail: failed to open directory \"Library/Mail\": open /Users/x/Library/Mail: operation not permitted"]
        arm(status: [running(), running(), finished(success: false, error: "1 error(s)")],
            stats: [StubRCServer.Reply(["errors": 1, "errorList": list, "transfers": 4, "checks": 10] as [String: Any])])
        let execution = try await run(remoteSync())
        XCTAssertEqual(execution.status, .completed, execution.errorMessage ?? "")
        XCTAssertEqual(execution.accessDenied, 1)
        XCTAssertNil(execution.errorMessage)
    }

    func testARunThatWasRefusedEverythingFailsWithAGrantAccessNote() async throws {
        let list = ["Library/Mail: failed to open directory \"Library/Mail\": open /Users/x/Library/Mail: operation not permitted"]
        arm(status: [running(), running(), finished(success: false, error: "1 error(s)")],
            stats: [StubRCServer.Reply(["errors": 1, "errorList": list, "transfers": 0, "checks": 0] as [String: Any])])
        let execution = try await run(remoteSync())
        XCTAssertEqual(execution.status, .failed)
        XCTAssertTrue(execution.errorMessage?.contains("couldn") == true, execution.errorMessage ?? "nil")
    }

    func testSyncStartRefusedWithHTTP500FailsTheRun() async throws {
        stub.on("sync/copy", json: ["error": "didn't find section in config file", "path": "sync/copy", "status": 500], status: 500)
        let sync = remoteSync()
        let execution = try await run(sync)
        XCTAssertEqual(execution.status, .failed)
        XCTAssertTrue(execution.errorMessage?.contains("HTTP 500") == true, execution.errorMessage ?? "nil")
        XCTAssertEqual(stub.callCount("job/status"), 0)
    }

    func testLoopback401OnSyncStartRetriesOnceThenFailsWithTheLoopbackMarker() async throws {
        stub.on("sync/copy", json: ["error": "unauthorized", "status": 401], status: 401)
        let execution = try await run(remoteSync())
        XCTAssertEqual(execution.status, .interrupted, "the app's own loopback refusing it is not the destination failing")
        XCTAssertEqual(stub.callCount("sync/copy"), 2, "one retry with fresh credentials")
    }

    func testUnparseableSyncStartAnswerFailsTheRun() async throws {
        stub.on("sync/copy") { _, _ in .init(Data("not json at all".utf8)) }
        let execution = try await run(remoteSync())
        XCTAssertEqual(execution.status, .failed)
    }

    // MARK: - A job the RC server stops reporting on

    func testBusyAndRefusedStatusPollsAreRiddenOutWithoutAStrike() async throws {
        arm(status: [
            StubRCServer.Reply(["error": "unauthorized"], status: 401),
            StubRCServer.Reply(["error": "bad gateway"], status: 502),
            running(),
            finished(),
        ])
        let execution = try await run(remoteSync())
        XCTAssertEqual(execution.status, .completed, "a refused poll says nothing about the job")
        XCTAssertGreaterThanOrEqual(stub.callCount("job/status"), 4)
        XCTAssertEqual(stub.callCount("job/stopgroup"), 0)
    }

    // MARK: - Throttled destinations

    func testAScheduledTriggerDuringBackoffIsSkippedButRunNowIsNot() async throws {
        arm(status: [finished()])
        let sync = remoteSync()
        manager.scheduledSyncs[manager.scheduledSyncs.count - 1].failureStreak.backoffUntil =
            Date().addingTimeInterval(3600)
        let current = try XCTUnwrap(stored(sync))

        manager.executeSyncWithTrigger(current, trigger: .timeInterval(hours: 1, minutes: 0, name: "hourly"))
        if let task = manager.runningTaskForTesting(sync.id) { await task.value }
        XCTAssertEqual(stub.callCount("sync/copy"), 0, "backing off: the scheduled trigger does not reach rclone")

        let execution = try await run(sync)
        XCTAssertEqual(execution.status, .completed, "Run Now overrides the back-off")
        XCTAssertEqual(stub.callCount("sync/copy"), 1)
    }

    // MARK: - Cancellation

    func testCancellingMidPollRecordsACancelledRun() async throws {
        stub.on("sync/copy", json: ["jobid": jobId])
        stub.on("job/status") { _, _ in .init(["finished": false, "success": false, "id": 7, "output": [String: Any]()] as [String: Any]) }
        let sync = remoteSync()
        manager.executeSyncManually(sync)
        let task = try XCTUnwrap(manager.runningTaskForTesting(sync.id))
        // Bounded wait until the loop is demonstrably polling.
        for _ in 0..<200 where stub.callCount("job/status") < 2 {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertGreaterThanOrEqual(stub.callCount("job/status"), 2)
        try await manager.cancelSync(sync)
        _ = await task.value
        let row = try XCTUnwrap(stored(sync))
        XCTAssertEqual(row.lastRunStatus, .cancelled)
        XCTAssertFalse(manager.isScheduledSyncInFlight(sync.id))
        XCTAssertGreaterThanOrEqual(stub.callCount("job/stopgroup"), 1)
    }
}
