//
//  ScheduledSyncFinalStatsTests.swift
//  EnterSpaceTests
//
//  Run counts for jobs that finish before the poll loop's first stats read: a small
//  incremental sync is the common case and used to settle as 0 files, 0 bytes,
//  0 deletes (and never posted the "something changed" notification).
//

import XCTest
@testable import EnterSpace

final class ScheduledSyncFinalStatsTests: StubJobRunCase {

    /// Failing-first: a job that finished on its first poll never got a stats read
    /// (stats were read on every 2nd poll and never on the final one), so a small
    /// incremental sync settled as "0 files, 0 bytes, 0 deletes".
    /// The final stats read must not pre-empt the verdict of a job that FAILED: a missing
    /// source is a job-level failure whose only trace in the fork's error list is
    /// "directory not found", which that list sorts as a skipped item.
    func testAFailedFirstPollJobKeepsItsFailureVerdict() async throws {
        arm(status: [finished(success: false, error: "directory not found")],
            stats: [StubRCServer.Reply(["errors": 1, "errorList": ["directory not found"]] as [String: Any])])
        let sync = remoteSync { $0.name = "Missing source" }
        let execution = try await run(sync)
        XCTAssertEqual(execution.status, .failed)
        XCTAssertTrue(execution.errorMessage?.contains("directory not found") == true, execution.errorMessage ?? "nil")
        XCTAssertEqual(stored(sync)?.lastRunStatus, .failed)
    }

    func testRunThatFinishesOnItsFirstPollStillReportsItsCounts() async throws {
        arm(status: [finished()],
            stats: [StubRCServer.Reply(["bytes": 1234, "totalBytes": 1234, "transfers": 2, "totalTransfers": 2,
                                        "checks": 5, "deletes": 1, "errors": 0] as [String: Any])])
        let execution = try await run(remoteSync())
        XCTAssertEqual(execution.status, .completed)
        XCTAssertEqual(execution.filesTransferred, 2)
        XCTAssertEqual(execution.bytesTransferred, 1234)
        XCTAssertEqual(execution.checks, 5)
        XCTAssertEqual(execution.deletes, 1)
    }

}

/// The same defect end to end against the real in-process rclone (macOS).
final class ScheduledSyncFinalStatsHermeticTests: SyncEngineRunCase {

    func testCopyRunTransfersFilesAndRecordsTheExecution() async throws {
        try src("a.txt", "alpha")
        try src("nested/deeper/b.txt", "bravo bravo")
        let sync = makeSync(.copy)

        let execution = try await run(sync)

        XCTAssertEqual(readDst("a.txt"), "alpha")
        XCTAssertEqual(readDst("nested/deeper/b.txt"), "bravo bravo")
        XCTAssertEqual(execution.status, .completed)
        XCTAssertEqual(execution.triggeredBy, .manual)
        XCTAssertEqual(execution.filesTransferred, 2)
        XCTAssertEqual(execution.bytesTransferred, Int64("alpha".utf8.count + "bravo bravo".utf8.count))
        XCTAssertNotNil(execution.endDate)
        XCTAssertEqual(execution.progress, 1.0)
        XCTAssertNil(execution.errorMessage)
        let row = try XCTUnwrap(stored(sync))
        XCTAssertEqual(row.lastRunStatus, .completed)
        XCTAssertNil(row.lastRunError)
        XCTAssertNotNil(row.lastRunDate)
        XCTAssertFalse(manager.activeExecutions.contains { $0.syncId == sync.id }, "settled runs leave the active list")
        XCTAssertFalse(manager.isScheduledSyncInFlight(sync.id), "the in-flight gate is released")
        // Persisted through the throwaway store, not the App Group.
        XCTAssertNotNil(stores.defaults.data(forKey: ScheduledSyncManager.storageKey))
    }


    func testMirrorSyncDeletesDestinationOnlyFilesAndCountsThem() async throws {
        try src("keep.txt", "kept")
        try dst("stray.txt", "should be removed")
        let sync = makeSync(.sync)

        let execution = try await run(sync)

        XCTAssertEqual(readDst("keep.txt"), "kept")
        XCTAssertNil(readDst("stray.txt"))
        XCTAssertEqual(execution.status, .completed)
        XCTAssertEqual(execution.deletes, 1)
    }

}
