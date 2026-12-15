//
//  RcloneObscureTests.swift
//  EnterSpaceTests
//
//  `RcloneObscure.reveal` is a hand port of rclone's fs/config/obscure. It
//  decides whether two crypt remotes share a password (SyncRemoteAdvisor, the
//  encrypted-remote setup flow), so a drift from rclone's byte format would
//  silently report "different password" for every pair. The vectors below are
//  rclone's own TestObscure/TestReveal fixtures (obscure_test.go), produced by
//  the Go implementation with a fixed IV.
//

import XCTest
@testable import EnterSpace

final class RcloneObscureTests: XCTestCase {

    // rclone obscure_test.go: {"potato", "YWFhYWFhYWFhYWFhYWFhYXMaGgIlEQ", iv "aaaaaaaaaaaaaaaa"}
    func testRevealsRcloneVectorWithIVa() {
        XCTAssertEqual(RcloneObscure.reveal("YWFhYWFhYWFhYWFhYWFhYXMaGgIlEQ"), "potato")
    }

    // Same plaintext, different IV → different obscured string, same plaintext.
    func testRevealsRcloneVectorWithIVb() {
        XCTAssertEqual(RcloneObscure.reveal("YmJiYmJiYmJiYmJiYmJiYp3gcEWbAw"), "potato")
    }

    func testEmptyPayloadRevealsEmptyString() {
        // {"", "YWFhYWFhYWFhYWFhYWFhYQ", "aaaaaaaaaaaaaaaa"} — IV only, no ciphertext.
        XCTAssertEqual(RcloneObscure.reveal("YWFhYWFhYWFhYWFhYWFhYQ"), "")
    }

    func testRejectsTooShortAndNonBase64Input() {
        XCTAssertNil(RcloneObscure.reveal("YWFh"), "shorter than the 16-byte IV must not decode")
        XCTAssertNil(RcloneObscure.reveal("!!!not base64!!!"))
    }

    func testRevealedEqualComparesPlaintextNotCiphertext() {
        // Two different obscured strings of the same password must compare equal —
        // this is the whole reason the port exists.
        XCTAssertTrue(RcloneObscure.revealedEqual("YWFhYWFhYWFhYWFhYWFhYXMaGgIlEQ",
                                                  "YmJiYmJiYmJiYmJiYmJiYp3gcEWbAw"))
        // Different plaintexts ("potato" vs "") must not.
        XCTAssertFalse(RcloneObscure.revealedEqual("YWFhYWFhYWFhYWFhYWFhYXMaGgIlEQ",
                                                   "YWFhYWFhYWFhYWFhYWFhYQ"))
    }

    func testRevealedEqualEmptinessRules() {
        XCTAssertTrue(RcloneObscure.revealedEqual(nil, ""), "both absent counts as a match")
        XCTAssertFalse(RcloneObscure.revealedEqual(nil, "YWFhYWFhYWFhYWFhYWFhYXMaGgIlEQ"),
                       "one-sided password must not match")
        XCTAssertFalse(RcloneObscure.revealedEqual("garbage!!", "garbage!!"),
                       "undecodable values must not be treated as equal")
    }
}
