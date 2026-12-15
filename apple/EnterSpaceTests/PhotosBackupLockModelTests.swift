//
//  PhotosBackupLockModelTests.swift
//  EnterSpaceTests
//
//  Pins the lock's timing contract (a holder that misses 5 heartbeats is
//  considered dead, never sooner) and the user-facing error text. The network
//  acquire/steal path needs a live rc server and is covered by the sync-engine
//  suite's loopback remote, not here.
//

import XCTest
@testable import EnterSpace

final class PhotosBackupLockModelTests: XCTestCase {

    func testStaleThresholdIsFiveMissedHeartbeats() async {
        let hb = PhotosBackupLock.heartbeatInterval
        let stale = PhotosBackupLock.staleAfter
        XCTAssertEqual(hb, 60)
        XCTAssertEqual(stale, 300)
        XCTAssertGreaterThanOrEqual(stale / hb, 5,
            "stealing before several missed heartbeats could take a live holder's lock")
    }

    func testErrorDescriptions() {
        let held = PhotosBackupLockError.heldByAnotherDevice(deviceName: "iPad", heartbeatAge: 185)
        XCTAssertEqual(held.errorDescription,
                       "Photos backup database is locked by 'iPad' (last heartbeat 3 minute(s) ago). Try again later.")
        XCTAssertTrue(PhotosBackupLockError.verificationFailed.errorDescription?.contains("another device acquired") == true)
        XCTAssertTrue(PhotosBackupLockError.rcServerUnavailable.errorDescription?.contains("rclone server") == true)
        XCTAssertEqual(PhotosBackupLockError.ioError("disk full").errorDescription, "Backup lock I/O error: disk full")
    }

    func testPayloadCodableRoundTrip() throws {
        let p = PhotosBackupLockPayload(deviceId: "d", deviceName: "Mac", executionId: "e",
                                        acquiredAt: Date(timeIntervalSince1970: 100),
                                        lastHeartbeat: Date(timeIntervalSince1970: 160), appVersion: "7.2.1")
        let enc = JSONEncoder()
        enc.dateEncodingStrategy = .iso8601
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        let back = try dec.decode(PhotosBackupLockPayload.self, from: try enc.encode(p))
        XCTAssertEqual(back.deviceId, "d")
        XCTAssertEqual(back.lastHeartbeat, Date(timeIntervalSince1970: 160))
        XCTAssertEqual(back.appVersion, "7.2.1")
    }
}
