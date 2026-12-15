//
//  TailscaleEndpointTests.swift
//  EnterSpaceTests
//
//  This decides when the app will speak cleartext. Every assertion below is
//  really the same one: the exception is for a network that is already
//  encrypted, and for nothing that merely looks like it.
//

import XCTest
import Network
@testable import EnterSpace

final class TailscaleEndpointTests: XCTestCase {

    private typealias TS = TailscaleEndpoint

    // MARK: - The CGNAT range, at its edges
    //
    // 100.64.0.0/10 is 100.64.0.0 through 100.127.255.255. The boundaries are
    // where an off-by-one lives, and an off-by-one here either blocks the
    // user's own network or opens cleartext to a stranger's.

    func testTheRangeIncludesItsFirstAndLastAddress() {
        XCTAssertTrue(TS.isTailscaleAddress("100.64.0.0"))
        XCTAssertTrue(TS.isTailscaleAddress("100.127.255.255"))
        XCTAssertTrue(TS.isTailscaleAddress("100.101.102.103"))
    }

    func testTheRangeExcludesTheAddressesJustOutsideIt() {
        XCTAssertFalse(TS.isTailscaleAddress("100.63.255.255"), "one below the range")
        XCTAssertFalse(TS.isTailscaleAddress("100.128.0.0"), "one above the range")
    }

    func testOtherPrivateRangesAreNotTailscale() {
        // These are private, but they are not Tailscale, and the exception is
        // not "anything that looks internal".
        for address in ["192.168.1.10", "10.0.0.5", "172.16.4.4", "169.254.1.1"] {
            XCTAssertFalse(TS.isTailscaleAddress(address), "\(address) is not Tailscale")
        }
    }

    func testPublicAddressesAreNeverTailscale() {
        for address in ["1.1.1.1", "8.8.8.8", "100.200.1.1", "99.64.0.1", "101.64.0.1"] {
            XCTAssertFalse(TS.isTailscaleAddress(address), "\(address) is public")
        }
    }

    // MARK: - IPv6

    func testTheTailscaleULAPrefixIsRecognised() {
        XCTAssertTrue(TS.isTailscaleAddress("fd7a:115c:a1e0::1"))
        XCTAssertTrue(TS.isTailscaleAddress("fd7a:115c:a1e0:ab12:4843:cd96:6249:1"))
        XCTAssertTrue(TS.isTailscaleAddress("[fd7a:115c:a1e0::1]"), "brackets are stripped")
    }

    func testOtherIPv6AddressesAreNot() {
        for address in ["fd00::1", "fe80::1", "2001:4860:4860::8888", "::1"] {
            XCTAssertFalse(TS.isTailscaleAddress(address), "\(address) is not Tailscale")
        }
    }

    func testGarbageIsNotAnAddress() {
        for text in ["", "not-an-ip", "100.64", "100.64.0", "100.64.0.0.1", "999.64.0.1"] {
            XCTAssertFalse(TS.isTailscaleAddress(text))
        }
    }

    // MARK: - MagicDNS

    func testMagicDNSNamesAreRecognisedWithoutALookup() {
        XCTAssertTrue(TS.isMagicDNSName("fort.tail1234.ts.net"))
        XCTAssertTrue(TS.isMagicDNSName("FORT.TAIL1234.TS.NET"), "case does not matter")
        XCTAssertFalse(TS.isMagicDNSName("ts.net.example.com"),
                       "suffix, not substring — this one is somebody else's domain")
        XCTAssertFalse(TS.isMagicDNSName("nots.net"))
    }

    // MARK: - A public name that points into Tailscale
    //
    // The owner's case: `fort.wemiller.com` published on public DNS, resolving
    // to their `100.x` node. It is classified by where it leads.

    func testAPublicNameResolvingIntoTailscaleIsAllowed() {
        XCTAssertTrue(TS.resolvesIntoTailscale(host: "fort.wemiller.com",
                                               resolver: { _ in ["100.101.102.103"] }))
    }

    func testAPublicNameResolvingElsewhereIsNot() {
        XCTAssertFalse(TS.resolvesIntoTailscale(host: "fort.wemiller.com",
                                                resolver: { _ in ["93.184.216.34"] }))
    }

    func testASplitAnswerIsRefused() {
        // Tailscale AND public. Which one a connection reaches is not something
        // this can promise, and a cleartext exception must not rest on a coin
        // flip — so the answer is no.
        XCTAssertFalse(TS.resolvesIntoTailscale(host: "fort.wemiller.com",
                                                resolver: { _ in ["100.64.1.1", "93.184.216.34"] }))
    }

    func testANameThatResolvesToNothingIsRefused() {
        XCTAssertFalse(TS.resolvesIntoTailscale(host: "fort.wemiller.com", resolver: { _ in [] }),
                       "no answer is not a yes")
    }

    // MARK: - The question callers actually ask

    func testHTTPSIsAlwaysAllowedAndNeverResolved() {
        var asked = false
        let url = URL(string: "https://example.com/x")!
        XCTAssertTrue(TS.allowsCleartext(url, resolver: { _ in asked = true; return [] }))
        XCTAssertFalse(asked, "https needs no exception, so it needs no lookup")
    }

    func testCleartextIsAllowedOnlyIntoTailscale() {
        let tailscale = URL(string: "http://fort.wemiller.com:9000/bucket")!
        XCTAssertTrue(TS.allowsCleartext(tailscale, resolver: { _ in ["100.64.5.5"] }))

        let public_ = URL(string: "http://fort.wemiller.com:9000/bucket")!
        XCTAssertFalse(TS.allowsCleartext(public_, resolver: { _ in ["93.184.216.34"] }))
    }

    func testLoopbackIsAllowedWithoutALookup() {
        for text in ["http://localhost:9983/", "http://127.0.0.1:9983/"] {
            XCTAssertTrue(TS.allowsCleartext(URL(string: text)!, resolver: { _ in [] }))
        }
    }

    func testNonWebSchemesAreNotThisFunctionsBusiness() {
        // rclone's own transports are not fetched through URLSession and are
        // not subject to ATS; answering "true" for them would be claiming an
        // authority this does not have.
        for text in ["sftp://user@nas.example.com:722", "file:///tmp/x", "ftp://host/x"] {
            XCTAssertFalse(TS.allowsCleartext(URL(string: text)!, resolver: { _ in ["100.64.1.1"] }))
        }
    }
}
