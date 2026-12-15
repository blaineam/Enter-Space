//
//  TVHiddenRemotesUnlockModelTests.swift
//  EnterSpaceTests
//
//  The value types behind Apple TV hidden-remote unlocking. The KVS-backed
//  registry itself talks to the owner's real iCloud store and is deliberately
//  not exercised here; what matters in isolation is the expiry rule that stops
//  a stale unlock request being approved, and the "(Unconfirmed)" label that
//  lets a user spot a TV impersonating another.
//

import XCTest
@testable import EnterSpace

final class TVHiddenRemotesUnlockModelTests: XCTestCase {

    private func request(expiresIn: TimeInterval) -> TVHiddenRemotesUnlock.UnlockRequest {
        let now = Date().timeIntervalSince1970
        return TVHiddenRemotesUnlock.UnlockRequest(
            deviceId: "tv-1", claimedName: "Living Room",
            timestamp: now, expiresAt: now + expiresIn)
    }

    func testRequestExpiresAtItsDeadline() {
        XCTAssertFalse(request(expiresIn: 60).isExpired)
        XCTAssertTrue(request(expiresIn: -1).isExpired)
        XCTAssertTrue(request(expiresIn: 0).isExpired, "the deadline itself counts as expired")
    }

    func testRequestRoundTripsThroughJSON() throws {
        let r = request(expiresIn: TVHiddenRemotesUnlock.unlockRequestTTL)
        let back = try JSONDecoder().decode(TVHiddenRemotesUnlock.UnlockRequest.self,
                                            from: JSONEncoder().encode(r))
        XCTAssertEqual(back, r)
    }

    func testTimingConstants() {
        XCTAssertEqual(TVHiddenRemotesUnlock.unlockRequestTTL, 90)
        XCTAssertEqual(TVHiddenRemotesUnlock.defaultUnlockDuration, 3 * 3600,
                       "long enough that an unlock does not expire mid-film")
    }

    func testUnconfirmedDeviceIsLabelled() {
        let d = TVHiddenRemotesUnlock.TVDevice(id: "1", name: "Den")
        XCTAssertFalse(d.isConfirmed)
        XCTAssertEqual(d.displayName, "Den (Unconfirmed)")
    }

    func testConfirmedDeviceShowsItsPlainName() {
        let d = TVHiddenRemotesUnlock.TVDevice(id: "1", name: "Den", confirmedName: "Den")
        XCTAssertTrue(d.isConfirmed)
        XCTAssertEqual(d.displayName, "Den")
    }

    func testRenamedDeviceLosesItsConfirmation() {
        var d = TVHiddenRemotesUnlock.TVDevice(id: "1", name: "Den", confirmedName: "Den")
        d.name = "Bedroom"
        XCTAssertFalse(d.isConfirmed, "a rename must be re-ratified by an iPhone or Mac")
        XCTAssertEqual(d.displayName, "Bedroom (Unconfirmed)")
    }

    func testDeviceRoundTripsThroughJSON() throws {
        let when = Date(timeIntervalSince1970: 1_700_000_000)
        let d = TVHiddenRemotesUnlock.TVDevice(id: "1", name: "Den", confirmedName: nil, lastSeen: when)
        let back = try JSONDecoder().decode(TVHiddenRemotesUnlock.TVDevice.self,
                                            from: JSONEncoder().encode(d))
        XCTAssertEqual(back, d)
    }
}
