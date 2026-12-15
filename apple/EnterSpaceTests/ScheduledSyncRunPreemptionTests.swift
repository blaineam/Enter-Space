//
//  ScheduledSyncRunPreemptionTests.swift
//  EnterSpaceTests
//
//  Run Now while a run is in flight (last click wins). The ending run used to clear
//  the activeSyncTasks handle that already belonged to its replacement, leaving the
//  fresh run impossible to cancel.
//

import XCTest
@testable import EnterSpace

final class ScheduledSyncRunPreemptionTests: StubJobRunCase {

    func testRunNowPreemptsAnInFlightRunAndStopsItsJobGroup() async throws {
        stub.on("sync/copy", json: ["jobid": 21])
        stub.on("job/status", json: ["finished": false, "success": false, "id": 21, "output": [String: Any]()] as [String: Any])
        stub.on("job/stopgroup", json: [:])
        let sync = makeSync(.copy)
        manager.executeSyncManually(sync)
        let first = try XCTUnwrap(manager.runningTaskForTesting(sync.id))
        for _ in 0..<200 where stub.callCount("job/status") < 2 { try await Task.sleep(nanoseconds: 20_000_000) }

        manager.executeSyncManually(sync)          // last click wins
        let second = try XCTUnwrap(manager.runningTaskForTesting(sync.id))
        XCTAssertNotEqual(first.hashValue, second.hashValue)
        _ = await first.value
        for _ in 0..<200 where stub.callCount("job/stopgroup") < 1 { try await Task.sleep(nanoseconds: 20_000_000) }
        XCTAssertGreaterThanOrEqual(stub.callCount("job/stopgroup"), 1)

        try await manager.cancelSync(sync)
        _ = await second.value
    }

}
