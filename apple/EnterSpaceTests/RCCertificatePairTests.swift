//
//  RCCertificatePairTests.swift
//  EnterSpaceTests
//
//  The RC server's certificate and key must be one pair. Two processes
//  rotating at once could save one's certificate beside the other's key;
//  rclone then refused to start ("tls: private key does not match public
//  key") on every launch and no remotes loaded.
//

import XCTest
@testable import EnterSpace

final class RCCertificatePairTests: XCTestCase {

    func testGeneratedPairsMustShareAGeneration() {
        XCTAssertTrue(RCCertificateBootstrap.isMatchedPair(
            certPath: "/c/cert_1700000000_ab12cd34.pem", keyPath: "/c/key_1700000000_ab12cd34.pem"))
        XCTAssertFalse(RCCertificateBootstrap.isMatchedPair(
            certPath: "/c/cert_1700000000_ab12cd34.pem", keyPath: "/c/key_1700000000_ffff0000.pem"))
        XCTAssertFalse(RCCertificateBootstrap.isMatchedPair(
            certPath: "/c/cert_1700000001.pem", keyPath: "/c/key_1700000000.pem"))
    }

    func testImportedPairsAreLeftToRclonesOwnCheck() {
        XCTAssertTrue(RCCertificateBootstrap.isMatchedPair(
            certPath: "/c/imported_cert_1.pem", keyPath: "/c/imported_key_2.pem"))
    }
}
