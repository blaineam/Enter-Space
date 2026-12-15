//
//  WatchSyncStatusTextTests.swift
//  EnterSpaceTests
//
//  PRIORITY 5: the everyday watch UI must show PLAIN-LANGUAGE sync status,
//  never raw WCSession jargon. These pin the mapping in WatchSyncStatusText.
//

import XCTest
@testable import EnterSpace

final class WatchSyncStatusTextTests: XCTestCase {

    func testUnsupportedHasNoStatus() {
        XCTAssertNil(WatchSyncStatusText.friendly(
            supported: false, activated: false, reachable: false, pending: 0, received: 0))
    }

    func testConnectingBeforeActivation() {
        XCTAssertEqual(
            WatchSyncStatusText.friendly(
                supported: true, activated: false, reachable: false, pending: 0, received: 0),
            "Connecting…")
    }

    func testSendingSingularAndPlural() {
        XCTAssertEqual(
            WatchSyncStatusText.friendly(
                supported: true, activated: true, reachable: true, pending: 1, received: 0),
            "Sending to Watch…")
        XCTAssertEqual(
            WatchSyncStatusText.friendly(
                supported: true, activated: true, reachable: true, pending: 3, received: 1),
            "Sending 3 to Watch…")
    }

    // 886: settled states now yield NO status at all — the banner should show
    // NOTHING when synced/idle, and a phrase ONLY while a sync is actively in
    // flight. The empty-library case is covered by the Home empty-state banner,
    // not this line.
    func testNoStatusWhenUnreachableAndNothingReceived() {
        XCTAssertNil(WatchSyncStatusText.friendly(
            supported: true, activated: true, reachable: false, pending: 0, received: 0))
    }

    func testNoStatusWhenUnreachableButMediaAlreadyReceived() {
        XCTAssertNil(WatchSyncStatusText.friendly(
            supported: true, activated: true, reachable: false, pending: 0, received: 5))
    }

    func testNoStatusWhenActivatedReachableIdle() {
        XCTAssertNil(WatchSyncStatusText.friendly(
            supported: true, activated: true, reachable: true, pending: 0, received: 0))
    }

    func testNoRawWCSessionJargonEverLeaks() {
        // Whatever the inputs, the everyday string must never contain the raw
        // "WCSession" jargon or internal counters phrasing.
        for activated in [true, false] {
            for reachable in [true, false] {
                for pending in [0, 1, 4] {
                    for received in [0, 2] {
                        let s = WatchSyncStatusText.friendly(
                            supported: true, activated: activated,
                            reachable: reachable, pending: pending, received: received) ?? ""
                        XCTAssertFalse(s.contains("WCSession"))
                        XCTAssertFalse(s.lowercased().contains("reachable"))
                        XCTAssertFalse(s.lowercased().contains("activated"))
                    }
                }
            }
        }
    }
}
