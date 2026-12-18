//
//  FileProviderVersioningTests.swift
//  EnterSpaceTests
//
//  Version identity, conflict detection and native object-version history for
//  the File Provider extension (EnterSpaceShared/FileProviderVersioning.swift).
//

import XCTest
@testable import EnterSpace

final class FileProviderVersioningTests: XCTestCase {

    typealias V = FileProviderVersioning

    private let t1 = "2026-10-20T10:00:00Z"
    private let t2 = "2026-10-20T10:00:05Z"

    // MARK: - Identity

    func testVersionIsTheServerModTimeByteForByte() {
        XCTAssertEqual(V.versionData(modTime: t1), Data(t1.utf8))
        // Reformatting reads as a change to the system, so it is never normalised.
        XCTAssertNotEqual(V.versionData(modTime: "2026-10-20T10:00:00.000Z"), V.versionData(modTime: t1))
    }

    func testVersionRoundTripsThroughTheBaseVersionTheSystemEchoes() {
        XCTAssertEqual(V.modTime(fromVersion: V.versionData(modTime: t1)), t1)
    }

    func testPlaceholdersAndTemplatesCarryNoModTime() {
        XCTAssertNil(V.modTime(fromVersion: Data()))
        XCTAssertNil(V.modTime(fromVersion: Data("NSFileProviderEmptyItemVersionBeforeFirstSyncComponent".utf8)))
        XCTAssertNil(V.modTime(fromVersion: Data([0xFF, 0xFE])))
    }

    func testAnOversizedComponentIsShortenedStablyUnderTheSystemLimit() {
        let long = String(repeating: "x", count: 400)
        let a = V.versionData(modTime: long)
        XCTAssertLessThanOrEqual(a.count, V.maxVersionBytes)
        XCTAssertEqual(a, V.versionData(modTime: long), "equal inputs must stay equal or the item re-downloads forever")
        XCTAssertNotEqual(a, V.versionData(modTime: long + "y"))
    }

    func testAnOversizedNonASCIIComponentStaysUnderTheByteLimit() {
        // Four bytes per character: a prefix counted in characters would be
        // several times over the limit.
        let long = String(repeating: "\u{1F600}", count: 200)
        let a = V.versionData(modTime: long)
        XCTAssertLessThanOrEqual(a.count, V.maxVersionBytes)
        XCTAssertNotNil(String(data: a, encoding: .utf8), "the cut never splits a character")
        XCTAssertEqual(a, V.versionData(modTime: long))
        XCTAssertNotEqual(a, V.versionData(modTime: long + "y"))
    }

    func testAliasPathsNeverLeaveTheAliasFolder() {
        XCTAssertEqual(DoppelAliasPath.join(base: "/Volumes/Media", relative: ""), "/Volumes/Media")
        XCTAssertEqual(DoppelAliasPath.join(base: "/Volumes/Media", relative: "a/b..c/file.mp3"), "/Volumes/Media/a/b..c/file.mp3")
        XCTAssertNil(DoppelAliasPath.join(base: "/Volumes/Media", relative: "../secret"))
        XCTAssertNil(DoppelAliasPath.join(base: "/Volumes/Media", relative: "a/../../secret"))
        XCTAssertNil(DoppelAliasPath.join(base: "/Volumes/Media", relative: "a/.."))
    }

    // MARK: - Conflict detection

    func testUnchangedServerIsNotAConflict() {
        XCTAssertFalse(V.serverChanged(base: t1, baseSize: 10, server: .init(modTime: t1, size: 10)))
    }

    func testNewerServerModTimeIsAConflict() {
        XCTAssertTrue(V.serverChanged(base: t1, baseSize: 10, server: .init(modTime: t2, size: 10)))
    }

    func testOlderServerModTimeIsAConflictToo() {
        // A restore on the service moves the time back: still not the base.
        XCTAssertTrue(V.serverChanged(base: t2, baseSize: nil, server: .init(modTime: t1, size: 10)))
    }

    func testSameSecondOverwriteWithADifferentSizeIsAConflict() {
        XCTAssertTrue(V.serverChanged(base: t1, baseSize: 10, server: .init(modTime: t1, size: 11)))
    }

    func testUnknownBaseSizeNeverCountsAsAChange() {
        XCTAssertFalse(V.serverChanged(base: t1, baseSize: nil, server: .init(modTime: t1, size: 99)))
        XCTAssertFalse(V.serverChanged(base: t1, baseSize: -1, server: .init(modTime: t1, size: 99)))
        XCTAssertFalse(V.serverChanged(base: t1, baseSize: 10, server: .init(modTime: t1, size: -1)), "a backend that reports no size")
    }

    func testNothingToCompareIsNeverAConflict() {
        XCTAssertFalse(V.serverChanged(base: nil, baseSize: 10, server: .init(modTime: t2, size: 1)), "template / placeholder base")
        XCTAssertFalse(V.serverChanged(base: t1, baseSize: 10, server: nil), "file gone or unreadable: the upload recreates or fails on its own")
        XCTAssertFalse(V.serverChanged(base: t1, baseSize: 10, server: .init(modTime: "garbage", size: 10)))
    }

    func testEquivalentTimestampSpellingsAreTheSameInstant() {
        XCTAssertFalse(V.serverChanged(base: "2026-10-20T10:00:00Z", baseSize: 10, server: .init(modTime: "2026-10-20T10:00:00.000Z", size: 10)))
        XCTAssertFalse(V.serverChanged(base: "2026-10-20T12:00:00+02:00", baseSize: 10, server: .init(modTime: "2026-10-20T10:00:00Z", size: 10)))
    }

    func testBackendsWithoutModTimesCompareOnSize() {
        let zero = "0001-01-01T00:00:00Z"
        XCTAssertFalse(V.serverChanged(base: zero, baseSize: 10, server: .init(modTime: zero, size: 10)))
        XCTAssertTrue(V.serverChanged(base: zero, baseSize: 10, server: .init(modTime: zero, size: 12)))
    }

    func testResolutionFollowsTheSystemsFailOnConflictRequest() {
        let moved = V.ServerState(modTime: t2, size: 10)
        XCTAssertEqual(V.resolveModify(base: t1, baseSize: 10, server: moved, failOnConflict: true), .failUpload)
        XCTAssertEqual(V.resolveModify(base: t1, baseSize: 10, server: moved, failOnConflict: false), .keepBoth)
        XCTAssertEqual(V.resolveModify(base: t1, baseSize: 10, server: .init(modTime: t1, size: 10), failOnConflict: true), .upload)
        XCTAssertEqual(V.resolveModify(base: nil, baseSize: nil, server: moved, failOnConflict: true), .upload)
    }

    func testConflictCopyNameKeepsTheExtensionAndNamesTheDevice() {
        let date = Date(timeIntervalSince1970: 1_792_504_805) // 2026-10-20 14:00:05 UTC
        XCTAssertEqual(V.conflictCopyName(filename: "Report.docx", deviceName: "Blaine's iPhone", date: date),
                       "Report (Conflict Blaine's iPhone 2026-10-20 140005).docx")
        XCTAssertEqual(V.conflictCopyName(filename: "Makefile", deviceName: "", date: date), "Makefile (Conflict 2026-10-20 140005)")
        XCTAssertEqual(V.conflictCopyName(filename: "a.tar.gz", deviceName: "Mac/Studio", date: date), "a.tar (Conflict Mac-Studio 2026-10-20 140005).gz")
    }

    // MARK: - Native history

    func testObjectVersionsAreOfferedForS3FamilyAndB2Only() {
        XCTAssertEqual(V.historySupport(backendType: "b2", s3Provider: nil), .objectVersions)
        XCTAssertEqual(V.historySupport(backendType: "s3", s3Provider: "AWS"), .objectVersions)
        XCTAssertEqual(V.historySupport(backendType: "s3", s3Provider: "Wasabi"), .objectVersions)
        XCTAssertEqual(V.historySupport(backendType: "s3", s3Provider: nil), .objectVersions)
        XCTAssertEqual(V.historySupport(backendType: "S3", s3Provider: "Minio"), .objectVersions)
        for type in ["drive", "dropbox", "onedrive", "box", "sftp", "webdav", "azureblob", "gcs", "crypt", "alias", "local", "pcloud", "smb"] {
            XCTAssertEqual(V.historySupport(backendType: type, s3Provider: nil), .none, type)
        }
    }

    func testS3ServicesWithoutObjectVersioningAreExcluded() {
        for provider in ["Cloudflare", "DigitalOcean", "IDrive", "Storj"] {
            XCTAssertEqual(V.historySupport(backendType: "s3", s3Provider: provider), .none, provider)
        }
    }

    func testConfigValueReadsOnlyTheNamedSection() {
        let config = """
        [one]
        type = s3
        provider = AWS

        [two]
        type = b2
        provider = Other
        """
        XCTAssertEqual(V.configValue(config: config, section: "one", key: "provider"), "AWS")
        XCTAssertEqual(V.configValue(config: config, section: "two", key: "provider"), "Other")
        XCTAssertNil(V.configValue(config: config, section: "two", key: "region"))
        XCTAssertNil(V.configValue(config: config, section: "three", key: "type"))
    }

    func testVersionsRemoteIsAConnectionStringOverTheConfiguredRemote() {
        XCTAssertEqual(V.versionsRemote("bucket"), "bucket,versions")
        XCTAssertEqual(V.versionsRemote("bucket:"), "bucket,versions")
    }

    func testVersionedNamesSplitTheWayRcloneAddsThem() throws {
        let split = try XCTUnwrap(V.splitVersionedName("report-v2026-01-02-030405-123.docx"))
        XCTAssertEqual(split.original, "report.docx")
        XCTAssertEqual(split.date.timeIntervalSince1970, 1_767_323_045.123, accuracy: 0.001) // 2026-01-02 03:04:05.123 UTC

        XCTAssertEqual(V.splitVersionedName("notes-v2026-01-02-030405-123")?.original, "notes")
        XCTAssertEqual(V.splitVersionedName("a.tar-v2026-01-02-030405-123.gz")?.original, "a.tar.gz")
        XCTAssertEqual(V.splitVersionedName(".env-v2026-01-02-030405-123")?.original, ".env")
        XCTAssertNil(V.splitVersionedName("report.docx"))
        XCTAssertNil(V.splitVersionedName("report-v2026-13-45-030405-123.docx"), "not a date")
        XCTAssertNil(V.splitVersionedName("report-v2026-01-02-030405.docx"), "no milliseconds")
    }

    func testListingYieldsLiveFirstThenNewestOldVersionsOfThatFileOnly() {
        let listing: [(name: String, isDir: Bool, size: Int64, modTime: String)] = [
            ("report-v2026-01-02-030405-123.docx", false, 10, t1),
            ("report.docx", false, 30, t2),
            ("other-v2026-01-02-030405-123.docx", false, 99, t1),
            ("report-v2026-03-04-050607-000.docx", false, 20, t1),
            ("report-v2026-03-04-050607-000.docx.bak", false, 1, t1),
            ("report-v2026-05-05-050505-000.docx", true, 0, t1),
        ]
        let versions = V.objectVersions(of: "report.docx", in: listing)
        XCTAssertEqual(versions.map(\.listedName), ["report.docx", "report-v2026-03-04-050607-000.docx", "report-v2026-01-02-030405-123.docx"])
        XCTAssertEqual(versions.map(\.isCurrent), [true, false, false])
        XCTAssertEqual(versions.map(\.size), [30, 20, 10])
    }

    func testBucketWithoutVersioningListsOnlyTheLiveFile() {
        let versions = V.objectVersions(of: "a.txt", in: [("a.txt", false, 1, t1)])
        XCTAssertEqual(versions.count, 1)
        XCTAssertTrue(versions[0].isCurrent)
    }

    func testNamesMatchAcrossUnicodeNormalisation() {
        let decomposed = "re\u{0301}sume\u{0301}.txt"
        let composed = "r\u{00E9}sum\u{00E9}.txt"
        let versions = V.objectVersions(of: composed, in: [(decomposed, false, 1, t1)])
        XCTAssertEqual(versions.count, 1)
    }
}
