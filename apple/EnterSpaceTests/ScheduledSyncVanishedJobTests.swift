//
//  ScheduledSyncVanishedJobTests.swift
//  EnterSpaceTests
//
//  A job the RC server no longer knows. Real rclone answers it with HTTP 500 and
//  its error shape (no `finished`); the poll loop used to skip every non-2xx answer as
//  "busy", so a forgotten job was polled until the hours-long ceiling.
//

import XCTest
@testable import EnterSpace

final class ScheduledSyncVanishedJobTests: StubJobRunCase {

    func testErrorShapeDetectionOnlyClaimsRcloneErrorAnswers() {
        func data(_ json: Any) -> Data { try! JSONSerialization.data(withJSONObject: json) }
        XCTAssertTrue(ScheduledSyncManager.isJobStateErrorAnswer(data(["error": "job not found", "status": 500])))
        XCTAssertFalse(ScheduledSyncManager.isJobStateErrorAnswer(data(["finished": false, "error": ""])),
                       "a healthy answer is never the error shape")
        XCTAssertFalse(ScheduledSyncManager.isJobStateErrorAnswer(Data("<html>502</html>".utf8)), "a proxy page is a busy server")
        XCTAssertFalse(ScheduledSyncManager.isJobStateErrorAnswer(data(["status": 500])), "no error text, no claim")
        XCTAssertFalse(ScheduledSyncManager.isJobStateErrorAnswer(data([1, 2])))
    }


    /// Failing-first: real rclone answers an unknown job with HTTP 500 AND the error
    /// shape (see ScheduledSyncEngineRunTests). The poll loop skipped every non-2xx
    /// answer as "busy", so a forgotten job was polled until the hours-long ceiling.
    func testVanishedJobAnsweredWithAnHTTPErrorStatusStillEndsTheRun() async throws {
        arm(status: [running(), StubRCServer.Reply.error("job not found", path: "job/status", status: 500)])
        let sync = remoteSync()
        let execution = try await run(sync, timeout: 20)
        XCTAssertNotEqual(execution.status, .running)
        XCTAssertGreaterThanOrEqual(stub.callCount("job/stopgroup"), 1)
        XCTAssertGreaterThanOrEqual(stub.callCount("job/status"), 1 + ScheduledSyncManager.maxUnhealthyPollStrikes)
    }

}
