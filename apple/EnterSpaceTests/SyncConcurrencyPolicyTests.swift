//
//  SyncConcurrencyPolicyTests.swift
//  EnterSpaceTests
//
//  Scheduled syncs pick --checkers/--transfers from the backend type at each
//  end. Guessing "cheap" for a metered cloud storms the user's API quota (and
//  gets them throttled or banned); guessing "metered" for a LAN NAS or an
//  object store made a crypt-over-s3 sync run at 0.16% of the link. These pin
//  both directions, plus the config parsing and pass-through resolution that
//  decides the type.
//

import XCTest
@testable import EnterSpace

final class SyncConcurrencyPolicyTests: XCTestCase {

    private let conf = """
    # comment
    [pcloud]
    type = pcloud

    [nas]
    type = sftp
    host = 10.0.0.2

    [s3]
    type = s3
    provider = AWS

    [secret]
    type = crypt
    remote = s3:bucket/enc

    [secret-on-nas]
    type = crypt
    remote = nas:/volume1/enc

    [icloud-alias]
    type = alias
    remote = /Users/me/Library/Mobile Documents

    [otf]
    type = crypt
    remote = :s3,provider=Wasabi:bucket

    [loop-a]
    type = alias
    remote = loop-b:x

    [loop-b]
    type = alias
    remote = loop-a:y

    [quoted]
    type = union
    upstreams = \"\"\"PCloud Syncs=PCloud Syncs: PCloud=PCloud:\"\"\"

    [My Drive]
    type = Drive
    """

    private lazy var table = RemoteTypeIndex.parse(conf)
    private func type(_ r: String) -> String? { RemoteTypeIndex.effectiveType(of: r, in: table) }

    // MARK: - Parsing / resolution

    func testParseHandlesCommentsBlankLinesQuotesAndSpacesInNames() {
        XCTAssertEqual(table["nas"]?["host"], "10.0.0.2")
        XCTAssertEqual(table["quoted"]?["upstreams"], "PCloud Syncs=PCloud Syncs: PCloud=PCloud:")
        XCTAssertNotNil(table["My Drive"])
        XCTAssertNil(table["comment"])
    }

    func testPassThroughRemotesResolveToWhatTheyWrap() {
        XCTAssertEqual(type("secret"), "s3")
        XCTAssertEqual(type("secret-on-nas"), "sftp")
        XCTAssertEqual(type("icloud-alias"), "local", "a colon-less target is a local path")
        XCTAssertEqual(type("My Drive"), "drive", "types are lower-cased")
    }

    func testUnresolvableRemotesAreUnknownNotCheap() {
        XCTAssertNil(type("otf"), "on-the-fly ':backend,...' remotes are not in the config")
        XCTAssertNil(type("loop-a"), "a pass-through cycle must terminate as unknown")
        XCTAssertNil(type("missing"))
        XCTAssertEqual(type("quoted"), "union", "union is not followed (ambiguous upstream list)")
    }

    // MARK: - Policy (macOS numbers; iOS is pinned to metered everywhere)

    private func checkers(_ a: String?, _ b: String?) -> Int {
        SyncConcurrencyPolicy.checkers(sourceRemote: a, destinationRemote: b, typeOf: type)
    }
    private func transfers(_ a: String?, _ b: String?) -> Int {
        SyncConcurrencyPolicy.transfers(sourceRemote: a, destinationRemote: b, typeOf: type)
    }

    #if os(macOS)
    func testMeteredEndAlwaysWins() {
        XCTAssertEqual(checkers(nil, "pcloud"), SyncConcurrencyPolicy.meteredCheckers)
        XCTAssertEqual(checkers("s3", "pcloud"), SyncConcurrencyPolicy.meteredCheckers)
        XCTAssertEqual(checkers("nas", "pcloud"), SyncConcurrencyPolicy.meteredCheckers)
        XCTAssertEqual(transfers("nas", "pcloud"), SyncConcurrencyPolicy.meteredTransfers)
    }

    func testUnknownRemotesAreTreatedAsMetered() {
        XCTAssertEqual(checkers(nil, "otf"), SyncConcurrencyPolicy.meteredCheckers)
        XCTAssertEqual(checkers(nil, "quoted"), SyncConcurrencyPolicy.meteredCheckers)
        XCTAssertEqual(checkers(nil, "loop-a"), SyncConcurrencyPolicy.meteredCheckers)
        XCTAssertEqual(transfers(nil, "missing"), SyncConcurrencyPolicy.meteredTransfers)
    }

    func testLANAndObjectStoreAndLocalTiers() {
        XCTAssertEqual(checkers(nil, "nas"), 16)
        XCTAssertEqual(transfers(nil, "secret-on-nas"), 8)
        XCTAssertEqual(checkers(nil, "secret"), 64, "crypt over s3 is an object store")
        XCTAssertEqual(transfers(nil, "s3"), 32)
        XCTAssertEqual(checkers("s3", "nas"), 16, "the LAN box caps an object-store pairing")
        XCTAssertEqual(checkers(nil, nil), 8)
        XCTAssertEqual(checkers(nil, "icloud-alias"), 8)
        XCTAssertEqual(transfers(nil, ""), 4, "empty remote name is a local path")
    }
    #else
    func testIOSStaysMeteredRegardlessOfEndpoint() {
        XCTAssertEqual(checkers(nil, "nas"), SyncConcurrencyPolicy.meteredCheckers)
        XCTAssertEqual(transfers(nil, "s3"), SyncConcurrencyPolicy.meteredTransfers)
    }
    #endif
}
