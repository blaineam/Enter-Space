//
//  PublicLinkStorageTests.swift
//  EnterSpaceTests
//
//  The stored public-link records (what the "Public Link" sheet and the File
//  Provider extension share through the App Group) and the expiry parser. The
//  storage is exercised against a throwaway UserDefaults suite, never the real
//  App Group store.
//

import XCTest
@testable import EnterSpace

final class PublicLinkStorageTests: XCTestCase {

    private var suite = ""
    private var defaults: UserDefaults!
    private var storage: PublicLinkStorage!

    override func setUp() {
        super.setUp()
        suite = "PublicLinkStorageTests-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suite)
        storage = PublicLinkStorage(defaults: defaults)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suite)
        super.tearDown()
    }

    private func link(_ url: String, remote: String = "gdrive", path: String = "/a.txt",
                      expires: Date? = nil) -> StoredPublicLink {
        StoredPublicLink(url: url, remote: remote, path: path, createdAt: Date(), expiresAt: expires)
    }

    // MARK: - StoredPublicLink

    func testExpiryAndFileKey() {
        XCTAssertFalse(link("u").isExpired, "no expiry never expires")
        XCTAssertFalse(link("u", expires: Date().addingTimeInterval(3600)).isExpired)
        XCTAssertTrue(link("u", expires: Date().addingTimeInterval(-1)).isExpired)
        XCTAssertEqual(link("u", remote: "box", path: "/d/f.txt").fileKey, "box:/d/f.txt")
    }

    func testCodableRoundTripKeepsSecureDropFields() throws {
        let entry = UUID()
        let original = StoredPublicLink(url: "https://x/y", remote: "r", path: "/p", createdAt: Date(timeIntervalSince1970: 100),
                                        expiresAt: nil, isSecureDrop: true, secureDropEntryId: entry)
        let back = try JSONDecoder().decode(StoredPublicLink.self, from: JSONEncoder().encode(original))
        XCTAssertEqual(back.id, original.id)
        XCTAssertEqual(back.isSecureDrop, true)
        XCTAssertEqual(back.secureDropEntryId, entry)
        XCTAssertNil(back.expiresAt)
    }

    // MARK: - Storage

    func testEmptyStoreAndCorruptStore() {
        XCTAssertTrue(storage.getAllLinks().isEmpty)
        defaults.set(Data("not json".utf8), forKey: "StoredPublicLinks")
        XCTAssertTrue(storage.getAllLinks().isEmpty, "a corrupt blob reads as empty instead of crashing")
    }

    func testSaveDedupesByURLAndAllowsSeveralLinksPerFile() {
        storage.saveLink(link("https://a/1"))
        storage.saveLink(link("https://a/1"))
        storage.saveLink(link("https://a/2"))
        XCTAssertEqual(storage.getAllLinks().map(\.url), ["https://a/1", "https://a/2"])
        XCTAssertEqual(storage.getLinks(remote: "gdrive", path: "/a.txt").count, 2)
        XCTAssertEqual(storage.getLink(remote: "gdrive", path: "/a.txt")?.url, "https://a/1")
        XCTAssertNil(storage.getLink(remote: "gdrive", path: "/other"))
    }

    func testExpiredLinksAreHiddenFromLookupsAndSweptOnRequest() {
        storage.saveLink(link("https://live", expires: Date().addingTimeInterval(600)))
        storage.saveLink(link("https://dead", expires: Date().addingTimeInterval(-600)))
        XCTAssertEqual(storage.getLinks(remote: "gdrive", path: "/a.txt").map(\.url), ["https://live"])
        XCTAssertEqual(storage.getAllLinks().count, 2, "lookup filters, it does not delete")
        storage.removeExpiredLinks()
        XCTAssertEqual(storage.getAllLinks().map(\.url), ["https://live"])
    }

    func testRemoveByIdByFileAndLegacyRemove() {
        let first = link("https://1")
        storage.saveLink(first)
        storage.saveLink(link("https://2"))
        storage.saveLink(link("https://3", remote: "box", path: "/b"))
        storage.removeLinkById(first.id)
        XCTAssertEqual(storage.getAllLinks().map(\.url), ["https://2", "https://3"])
        storage.removeAllLinks(remote: "gdrive", path: "/a.txt")
        XCTAssertEqual(storage.getAllLinks().map(\.url), ["https://3"])
        storage.removeLink(remote: "box", path: "/b")
        XCTAssertTrue(storage.getAllLinks().isEmpty)
    }

    func testSeparateInstancesOnTheSameSuiteShareState() {
        storage.saveLink(link("https://shared"))
        let other = PublicLinkStorage(defaults: UserDefaults(suiteName: suite))
        XCTAssertEqual(other.getAllLinks().map(\.url), ["https://shared"])
    }

    // MARK: - Expiration parsing

    func testParseExpirationUnits() throws {
        let base = Date(timeIntervalSince1970: 1_700_000_000)
        let cal = Calendar.current
        XCTAssertEqual(PublicLinkStorage.parseExpiration("1h", from: base), cal.date(byAdding: .hour, value: 1, to: base))
        XCTAssertEqual(PublicLinkStorage.parseExpiration("7d", from: base), cal.date(byAdding: .day, value: 7, to: base))
        XCTAssertEqual(PublicLinkStorage.parseExpiration("3M", from: base), cal.date(byAdding: .month, value: 3, to: base))
        XCTAssertEqual(PublicLinkStorage.parseExpiration("90d", from: base), cal.date(byAdding: .day, value: 90, to: base))
    }

    func testParseExpirationNoneNilAndUnknownUnit() {
        let base = Date()
        XCTAssertNil(PublicLinkStorage.parseExpiration(nil, from: base))
        XCTAssertNil(PublicLinkStorage.parseExpiration("none", from: base))
        XCTAssertNil(PublicLinkStorage.parseExpiration("5y", from: base), "unknown unit means no expiry")
        XCTAssertNil(PublicLinkStorage.parseExpiration("", from: base))
    }
}
