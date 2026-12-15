//
//  SyncRemoteAdvisorTests.swift
//  EnterSpaceTests
//
//  The sync editor's advisor recommends flags (modify window, size-only,
//  ignore checksum) and — for crypt→crypt syncs — may offer to copy the
//  ENCRYPTED blobs directly. That shortcut is only safe when both crypts
//  share the same password AND salt; offering it for mismatched keys broke
//  real syncs before. Obscured values below were produced with rclone's
//  obscure algorithm (AES-256-CTR, fixed key, random IV), so equal
//  plaintexts have different obscured strings.
//

import XCTest
@testable import EnterSpace

final class SyncRemoteAdvisorTests: XCTestCase {

    typealias Info = SyncRemoteAdvisor.RemoteInfo

    // "potato" under two different IVs, "tomato", and two salts.
    private let potatoA = "YWFhYWFhYWFhYWFhYWFhYXMaGgIlEQ"
    private let potatoB = "YmJiYmJiYmJiYmJiYmJiYp3gcEWbAw"
    private let tomato = "Y2NjY2NjY2NjY2NjY2NjYxOfNB2vLg"
    private let saltOneD = "ZGRkZGRkZGRkZGRkZGRkZCnS5ZWk9pQO"
    private let saltOneF = "ZmZmZmZmZmZmZmZmZmZmZmCZjuHoATtd"
    private let saltTwo = "ZWVlZWVlZWVlZWVlZWVlZVHHk_CPLvT4"

    private func crypt(_ name: String, over underlying: String = "s3", path: String = "bucket/enc",
                       resolved: String = "s3", pw: String?, pw2: String? = nil) -> Info {
        Info(name: name, type: "crypt", resolvedType: resolved, cryptUnderlyingName: underlying,
             cryptUnderlyingPath: path, obscuredPassword: pw, obscuredPassword2: pw2)
    }

    private func plain(_ name: String, _ type: String) -> Info {
        Info(name: name, type: type, resolvedType: type, cryptUnderlyingName: nil,
             cryptUnderlyingPath: nil, obscuredPassword: nil, obscuredPassword2: nil)
    }

    private func rec(_ s: Info?, _ d: Info?) -> SyncRemoteAdvisor.Recommendation {
        SyncRemoteAdvisor().computeRecommendation(source: s, sourcePath: "Docs", dest: d, destPath: "Docs")
    }

    // MARK: - Key comparison

    func testSamePasswordUnderDifferentNoncesMatches() {
        XCTAssertEqual(crypt("a", pw: potatoA).compareCryptKeys(crypt("b", pw: potatoB)), .match)
        XCTAssertEqual(crypt("a", pw: potatoA, pw2: saltOneD).compareCryptKeys(crypt("b", pw: potatoB, pw2: saltOneF)), .match)
    }

    func testDifferentPasswordOrSaltDiffers() {
        XCTAssertEqual(crypt("a", pw: potatoA).compareCryptKeys(crypt("b", pw: tomato)), .differ)
        XCTAssertEqual(crypt("a", pw: potatoA, pw2: saltOneD).compareCryptKeys(crypt("b", pw: potatoB, pw2: saltTwo)), .differ)
        XCTAssertEqual(crypt("a", pw: potatoA, pw2: saltOneD).compareCryptKeys(crypt("b", pw: potatoB)), .differ,
                       "a salt on one side only is a different key")
        XCTAssertEqual(crypt("a", pw: potatoA).compareCryptKeys(crypt("b", pw: nil)), .differ)
    }

    func testUndecidableComparisonsAreUnknown() {
        XCTAssertEqual(crypt("a", pw: nil).compareCryptKeys(crypt("b", pw: "")), .unknown)
        XCTAssertEqual(crypt("a", pw: potatoA).compareCryptKeys(crypt("b", pw: "!!!garbage!!!")), .unknown)
        XCTAssertEqual(crypt("a", pw: potatoA).compareCryptKeys(plain("b", "s3")), .unknown)
    }

    // MARK: - Recommendations

    func testBlobSyncOfferedOnlyForVerifiedSameKey() {
        let same = rec(crypt("src", over: "s3", path: "bkt/a", pw: potatoA),
                       crypt("dst", over: "b2", path: "bkt2/b", resolved: "b2", pw: potatoB))
        XCTAssertTrue(same.isCryptToCrypt)
        XCTAssertTrue(same.encryptedBlobSyncAvailable)
        XCTAssertEqual(same.blobSourceRemote, "s3")
        XCTAssertEqual(same.blobDestRemote, "b2")
        XCTAssertEqual(same.blobSourcePath, "bkt/a")
        XCTAssertTrue(same.useSizeOnly)
        XCTAssertTrue(same.warnings.contains { $0.category == .cryptToCryptSameKey })

        let differ = rec(crypt("src", pw: potatoA), crypt("dst", pw: tomato))
        XCTAssertFalse(differ.encryptedBlobSyncAvailable, "mismatched keys must never get the blob shortcut")
        XCTAssertTrue(differ.warnings.contains { $0.category == .cryptToCryptDifferentKey })

        let unknown = rec(crypt("src", pw: potatoA), crypt("dst", pw: nil))
        XCTAssertFalse(unknown.encryptedBlobSyncAvailable)
    }

    func testModtimePrecisionAndExpensiveChecksums() {
        let toPCloud = rec(plain("local", "local"), plain("pc", "pcloud"))
        XCTAssertEqual(toPCloud.modifyWindow, "1s")
        XCTAssertTrue(toPCloud.ignoreChecksum, "pCloud hashes cost one API call per file")
        XCTAssertTrue(toPCloud.warnings.contains { $0.category == .modtimePrecision })
        XCTAssertTrue(toPCloud.warnings.contains { $0.category == .checksumDownload })
        XCTAssertFalse(toPCloud.useSizeOnly)

        let toS3 = rec(plain("local", "local"), plain("s3", "s3"))
        XCTAssertEqual(toS3, .none, "nothing to recommend for local → S3")
        XCTAssertFalse(toS3.hasRecommendations)
    }

    func testSFTPDestinationWarnsChecksumMayBeUnavailableButDoesNotForceFlags() {
        let r = rec(plain("local", "local"), plain("nas", "sftp"))
        XCTAssertTrue(r.warnings.contains { $0.category == .checksumUnavailable })
        XCTAssertFalse(r.ignoreChecksum, "it names the symptom; it does not pre-apply the flag")
        XCTAssertEqual(r.modifyWindow, "1s")
    }

    func testIsOptimal() {
        let r = rec(plain("local", "local"), plain("pc", "pcloud"))
        XCTAssertFalse(r.isOptimal(modifyWindow: "", useSizeOnly: false, ignoreChecksum: true))
        XCTAssertFalse(r.isOptimal(modifyWindow: "1s", useSizeOnly: false, ignoreChecksum: false))
        XCTAssertTrue(r.isOptimal(modifyWindow: "1s", useSizeOnly: true, ignoreChecksum: true))
        XCTAssertTrue(SyncRemoteAdvisor.Recommendation.none.isOptimal(modifyWindow: "", useSizeOnly: false, ignoreChecksum: false))
    }
}
