//
//  MountHelperCoreTests.swift
//  EnterSpaceMount
//
//  The helper mounts whatever a loopback RPC frame tells it to, so the frame
//  crypto is the access control and the sanitizers are the only thing between
//  a request's `name` and a filesystem path or an /etc/hosts line.
//
//  The interop vector was produced by Node's crypto module (an independent
//  HMAC-SHA256 + AES-256-GCM implementation) with a fixed nonce, so a drift
//  between the helper and the app's ServeManager framing shows up here.
//

import XCTest
import CryptoKit
@testable import MountHelperCore

final class HelperFrameCryptoTests: XCTestCase {

    private let secret = SymmetricKey(data: Data((1...32).map { UInt8($0) }))
    private func date(step: UInt64, offset: TimeInterval = 0) -> Date {
        Date(timeIntervalSince1970: TimeInterval(step * 30) + offset)
    }

    func testDecryptsIndependentlyProducedFrame() throws {
        // secret = 01..20, step = 58_000_000, nonce = a0..ab, plaintext {"action":"ping"}
        let frame = try XCTUnwrap(Data(base64Encoded: "AAAAAAN1AoCgoaKjpKWmp6ipqqvXTA3QPcFQ07s5WS1PqLMOZUnDSWDWT0YWedJ4sjTE6y0="))
        let plain = try HelperFrameCrypto(secret: secret).decrypt(frame, at: date(step: 58_000_000, offset: 12))
        XCTAssertEqual(String(decoding: plain, as: UTF8.self), #"{"action":"ping"}"#)
    }

    func testRoundTripAndStepHeader() throws {
        let c = HelperFrameCrypto(secret: secret)
        let now = date(step: 1_000, offset: 5)
        let frame = try c.encrypt(Data("hello".utf8), at: now)
        XCTAssertEqual(frame.prefix(8), Data([0, 0, 0, 0, 0, 0, 0x03, 0xE8]), "big-endian step 1000")
        XCTAssertEqual(try c.decrypt(frame, at: now), Data("hello".utf8))
    }

    func testAcceptsOneStepClockSkewEitherWayButNotTwo() throws {
        let c = HelperFrameCrypto(secret: secret)
        let frame = try c.encrypt(Data("x".utf8), at: date(step: 500))
        XCTAssertNoThrow(try c.decrypt(frame, at: date(step: 499)))
        XCTAssertNoThrow(try c.decrypt(frame, at: date(step: 501)))
        XCTAssertThrowsError(try c.decrypt(frame, at: date(step: 502)), "replay after ~60-90 s must fail")
        XCTAssertThrowsError(try c.decrypt(frame, at: date(step: 498)))
    }

    func testWrongSecretTamperAndShortFramesAreRejected() throws {
        let c = HelperFrameCrypto(secret: secret)
        let now = date(step: 77)
        var frame = try c.encrypt(Data("mount".utf8), at: now)

        let other = HelperFrameCrypto(secret: SymmetricKey(data: Data(repeating: 9, count: 32)))
        XCTAssertThrowsError(try other.decrypt(frame, at: now))

        frame[frame.count - 1] ^= 0x80
        XCTAssertThrowsError(try c.decrypt(frame, at: now), "GCM tag must catch tampering")

        // Rewriting the step header to a valid-looking step changes the key → fails.
        var restepped = try c.encrypt(Data("mount".utf8), at: now)
        restepped[7] &+= 1
        XCTAssertThrowsError(try c.decrypt(restepped, at: now))

        XCTAssertThrowsError(try c.decrypt(Data(count: 8), at: now))
        XCTAssertThrowsError(try c.decrypt(Data(), at: now))
    }

    func testDecryptHandlesUnalignedSlices() throws {
        let c = HelperFrameCrypto(secret: secret)
        let now = date(step: 9)
        let frame = try c.encrypt(Data("y".utf8), at: now)
        let padded = Data([0xFF]) + frame
        XCTAssertEqual(try c.decrypt(padded.dropFirst(), at: now), Data("y".utf8))
    }

    func testFrameLengthBounds() {
        XCTAssertFalse(HelperFrame.isAcceptableLength(0))
        XCTAssertTrue(HelperFrame.isAcceptableLength(1))
        XCTAssertTrue(HelperFrame.isAcceptableLength(999_999))
        XCTAssertFalse(HelperFrame.isAcceptableLength(1_000_000))
        XCTAssertFalse(HelperFrame.isAcceptableLength(.max))
    }
}

final class MountNamesTests: XCTestCase {

    func testMountNameCannotTraverseOrHide() {
        XCTAssertEqual(MountNames.sanitizeMountName("../../etc"), "-..-etc")
        XCTAssertFalse(MountNames.sanitizeMountName("a/b").contains("/"))
        XCTAssertEqual(MountNames.sanitizeMountName(".."), "Enter Space")
        XCTAssertEqual(MountNames.sanitizeMountName("."), "Enter Space")
        XCTAssertEqual(MountNames.sanitizeMountName("   "), "Enter Space")
        XCTAssertEqual(MountNames.sanitizeMountName(".hidden"), "hidden")
        XCTAssertEqual(MountNames.sanitizeMountName("na\0me"), "name")
        XCTAssertEqual(MountNames.sanitizeMountName("My Drive"), "My Drive", "spaces are fine for /Volumes names")
        XCTAssertEqual(MountNames.sanitizeMountName(String(repeating: "x", count: 400)).count, 255)
    }

    func testNFSMountNameIsASinglePathSafeComponent() {
        let hostile = ["../../Library/LaunchAgents", "a/b", "$(rm -rf ~)", "name;reboot", "`id`", "..", "-rf", "x\ny"]
        for raw in hostile {
            let s = MountNames.sanitizeNFSMountName(raw)
            XCTAssertFalse(s.contains("/"), raw)
            XCTAssertFalse(s.hasPrefix(".") || s.hasPrefix("-"), raw)
            XCTAssertTrue(s.unicodeScalars.allSatisfy {
                CharacterSet.alphanumerics.contains($0) || "-_ ".unicodeScalars.contains($0)
            }, "\(raw) → \(s)")
        }
        XCTAssertEqual(MountNames.sanitizeNFSMountName("Photos NAS_1"), "Photos NAS_1")
        XCTAssertEqual(MountNames.sanitizeNFSMountName("///"), "Enter Space")
        XCTAssertEqual(MountNames.sanitizeNFSMountName(String(repeating: "y", count: 300)).count, 200)
    }

    func testHostnameIsShellAndHostsFileSafe() {
        XCTAssertEqual(MountNames.sanitizeHostname("My NAS!!"), "my-nas")
        XCTAssertEqual(MountNames.sanitizeHostname("--a--b--"), "a-b")
        XCTAssertEqual(MountNames.sanitizeHostname("evil; rm -rf / #"), "evil-rm-rf")
        XCTAssertEqual(MountNames.sanitizeHostname("127.0.0.1 attacker.com"), "127-0-0-1-attacker-com")
        XCTAssertEqual(MountNames.sanitizeHostname("!!!"), "enter-space")
        for raw in ["a'b", "a\"b", "a$(x)", "a\nb", "a\tb"] {
            let h = MountNames.sanitizeHostname(raw)
            XCTAssertFalse(h.contains { "'\"$()\n\t ;#".contains($0) }, "\(raw) → \(h)")
        }
    }
}
