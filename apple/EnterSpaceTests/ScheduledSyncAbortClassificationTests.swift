//
//  ScheduledSyncAbortClassificationTests.swift
//  EnterSpaceTests
//
//  How an aborted run is RECORDED. SyncRunAborted carries its own kind (rate limited,
//  interrupted) and its message says "stopped" on purpose; the generic catch matched
//  that word and recorded every abort as a user cancellation.
//

import XCTest
@testable import EnterSpace

final class ScheduledSyncAbortClassificationTests: StubJobRunCase {

    func testSustainedRateLimitingAbortsTheRunAsRateLimitedAndBacksOff() async throws {
        // Every stats cycle shows a NEW 429: errors climb by one each time.
        stub.on("sync/copy", json: ["jobid": jobId])
        stub.on("job/status") { _, _ in .init(["finished": false, "success": false, "id": 7, "output": [String: Any]()] as [String: Any]) }
        stub.on("core/stats") { _, call in
            .init(["errors": call, "lastError": "pcloud: error 4000: Too many requests (429)"] as [String: Any])
        }
        let sync = remoteSync { $0.rateLimitAbortStrikes = 2 }
        let execution = try await run(sync, timeout: 30)
        XCTAssertEqual(execution.status, .rateLimited)
        XCTAssertEqual(stored(sync)?.lastRunStatus, .rateLimited)
        XCTAssertGreaterThanOrEqual(stub.callCount("job/stopgroup"), 1)
        XCTAssertNotNil(stored(sync)?.failureStreak.backoffUntil, "a throttled destination earns a rest")
    }


    func testUnreadableStatusAnswersEndAsInterruptedAfterTheStrikeLimit() async throws {
        arm(status: [StubRCServer.Reply(Data("<html>proxy error</html>".utf8))])
        let execution = try await run(remoteSync())
        XCTAssertEqual(execution.status, .interrupted)
        XCTAssertGreaterThanOrEqual(stub.callCount("job/status"), ScheduledSyncManager.maxUnhealthyPollStrikes)
    }


    func testVanishedJobIsRecordedAsInterruptedAndTheGroupIsStopped() async throws {
        arm(status: [running(), .error("job not found", path: "job/status")])
        let sync = remoteSync()
        let execution = try await run(sync)
        XCTAssertEqual(execution.status, .interrupted)
        XCTAssertEqual(stored(sync)?.lastRunStatus, .interrupted)
        XCTAssertGreaterThanOrEqual(stub.callCount("job/stopgroup"), 1, "an unknown job is stopped so nothing runs unseen")
        XCTAssertTrue((execution.errorMessage ?? "").contains("result is unknown"), execution.errorMessage ?? "nil")
    }

}
