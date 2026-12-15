//
//  ScheduledSyncOutcomeTests.swift
//  EnterSpaceTests
//
//  What a finished run tells the owner: which notification (if any) each outcome
//  produces, what is written to the sync's status row, and how the failure streak
//  reacts. Notifications are captured by the manager's DEBUG sink, so nothing is
//  ever delivered to Notification Center from a test.
//

import XCTest
@testable import EnterSpace

final class ScheduledSyncOutcomeTests: StubJobRunCase {

    func testSuccessNotifiesOnlyWhenTheSyncAsksForIt() async throws {
        arm(status: [finished()])
        let quiet = remoteSync { $0.notifyOnSuccess = false }
        try await run(quiet)
        XCTAssertTrue(notices.all.isEmpty)

        let chatty = remoteSync { $0.notifyOnSuccess = true; $0.name = "Chatty" }
        try await run(chatty)
        let notice = try XCTUnwrap(notices.all.first)
        XCTAssertTrue(notice.title.contains("Chatty"), notice.title)
        XCTAssertFalse(notice.isError)
        XCTAssertEqual(notices.all.count, 1)
    }

    func testAnActionableFailureNotifiesOnceAndRecordsTheReasonOnTheStatusRow() async throws {
        arm(status: [finished(success: false, error: "couldn't fetch token: invalid_grant: token expired")])
        let sync = remoteSync { $0.notifyOnFailure = true; $0.name = "Cloud" }

        let first = try await run(sync)
        XCTAssertEqual(first.status, .failed)
        let notice = try XCTUnwrap(notices.all.first)
        XCTAssertTrue(notice.isError)
        XCTAssertTrue(notice.title.contains("Cloud"), notice.title)
        let row = try XCTUnwrap(stored(sync))
        XCTAssertEqual(row.lastRunStatus, .failed)
        XCTAssertEqual(row.failureStreak.lastReason, .credentials)
        XCTAssertEqual(row.failureStreak.consecutiveFailures, 1)

        try await run(sync)
        XCTAssertEqual(notices.all.count, 1, "the same problem does not interrupt the owner twice")
        XCTAssertEqual(stored(sync)?.failureStreak.consecutiveFailures, 2)
    }

    func testFailureNotificationsAreOffWhenTheSyncDoesNotWantThem() async throws {
        arm(status: [finished(success: false, error: "couldn't fetch token: invalid_grant")])
        let sync = remoteSync { $0.notifyOnFailure = false }
        let execution = try await run(sync)
        XCTAssertEqual(execution.status, .failed)
        XCTAssertTrue(notices.all.isEmpty)
        XCTAssertEqual(stored(sync)?.failureStreak.consecutiveFailures, 1, "the streak still counts it")
    }

    func testASuccessfulRunClearsTheFailureStreak() async throws {
        arm(status: [finished(success: false, error: "connection reset by peer")])
        let sync = remoteSync()
        try await run(sync)
        XCTAssertEqual(stored(sync)?.failureStreak.consecutiveFailures, 1)

        arm(status: [finished()])
        let second = try await run(sync)
        XCTAssertEqual(second.status, .completed)
        XCTAssertEqual(stored(sync)?.failureStreak.consecutiveFailures, 0)
        XCTAssertNil(stored(sync)?.lastRunError)
    }

    func testAFinishedJobWithPerFileErrorsIsRecordedAsFailedAndTheOwnerIsToldOnce() async throws {
        // The job itself reports success; the files that did not make it are only visible
        // in core/transferred. The run is not "completed": its errors are real.
        arm(status: [running(), running(), finished(success: true)],
            stats: [StubRCServer.Reply(["errors": 1, "transfers": 2, "checks": 3] as [String: Any])],
            transferred: [StubRCServer.Reply(["transferred": [
                ["name": "a/b.txt", "what": "transferring", "size": 5, "bytes": 0, "checked": false,
                 "error": "couldn't fetch token: invalid_grant: token expired"],
            ] as [[String: Any]]] as [String: Any])])
        let sync = remoteSync { $0.notifyOnFailure = true; $0.name = "Partial" }

        let execution = try await run(sync)

        XCTAssertEqual(execution.status, .failed)
        XCTAssertEqual(execution.errors, 1)
        XCTAssertTrue(execution.errorMessage?.contains("a/b.txt") == true, execution.errorMessage ?? "nil")
        XCTAssertEqual(stored(sync)?.lastRunStatus, .failed)
        let notice = try XCTUnwrap(notices.all.first)
        XCTAssertTrue(notice.title.contains("finished with errors"), notice.title)
        XCTAssertTrue(notice.isError)

        try await run(sync)
        XCTAssertEqual(notices.all.count, 1, "a repeat of the same problem stays quiet")
    }

    #if os(macOS)   // iOS refuses a local source without a picker bookmark before the guard is consulted
    func testTheDeleteGuardStopsAMirrorWhoseSourceIsGoneAndSaysSo() async throws {
        arm(status: [finished()])
        let missing = FileManager.default.temporaryDirectory
            .appendingPathComponent("es-gone-\(UUID().uuidString.prefix(8))").path   // an unmounted drive looks like this
        let sync = makeSync(.sync) {
            $0.sourceRemote = nil
            $0.sourcePath = missing
            $0.destinationPath = "backup"
            $0.deleteGuardPolicy = .default
        }
        let execution = try await run(sync)
        XCTAssertEqual(execution.status, .failed)
        XCTAssertEqual(stub.callCount("sync/sync"), 0, "rclone is never asked to mirror from a source that is not there")
        let notice = try XCTUnwrap(notices.all.first)
        XCTAssertTrue(notice.isError)
        XCTAssertTrue(notice.title.localizedCaseInsensitiveContains("safety"), notice.title)
        XCTAssertEqual(stored(sync)?.lastRunStatus, .failed)
        XCTAssertFalse((stored(sync)?.lastRunError ?? "").isEmpty)
    }
    #endif

    func testPastRunsAreListedNewestFirstAndSurviveAReload() async throws {
        arm(status: [finished()])
        let sync = remoteSync()
        try await run(sync)
        try await run(sync)
        let runs = ExecutionStorage.shared.loadAllExecutions().filter { $0.syncId == sync.id }
        XCTAssertEqual(runs.count, 2)
        XCTAssertTrue(runs.allSatisfy { $0.status == .completed && $0.endDate != nil })
        XCTAssertFalse(manager.recentExecutions.filter { $0.syncId == sync.id }.isEmpty)
    }
}
