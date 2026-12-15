//
//  FolderBookmarkTests.swift
//  EnterSpaceTests
//
//  `FolderBookmark` (the persisted security-scoped bookmark record) and the
//  static helpers of `BookmarkManager`. These deliberately never touch
//  `BookmarkManager.shared`: constructing it loads the user's real bookmark
//  list and creates rclone aliases for them.
//

import XCTest
@testable import EnterSpace

final class FolderBookmarkTests: XCTestCase {

    private var dir: URL!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("FolderBookmarkTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        dir = dir.resolvingSymlinksInPath()
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: dir)
    }

    private func makeBookmark(_ name: String = "Docs") throws -> FolderBookmark {
        try XCTUnwrap(FolderBookmark.createBookmark(for: dir, name: name), "bookmark for a temp directory")
    }

    func testCreateBookmarkRecordsNameAndData() throws {
        let b = try makeBookmark("Projects")
        XCTAssertEqual(b.name, "Projects")
        XCTAssertFalse(b.bookmarkData.isEmpty)
        XCTAssertFalse(b.isStale)
    }

    func testResolveReturnsTheOriginalFolder() throws {
        let b = try makeBookmark()
        XCTAssertEqual(b.resolveURLReadOnly()?.resolvingSymlinksInPath().path, dir.path)
        XCTAssertEqual(b.resolveURL()?.resolvingSymlinksInPath().path, dir.path)
        XCTAssertEqual(b.resolveURL(timeout: 5)?.resolvingSymlinksInPath().path, dir.path)
    }

    func testCreateBookmarkForAMissingPathFails() {
        let gone = dir.appendingPathComponent("not-here")
        XCTAssertNil(FolderBookmark.createBookmark(for: gone, name: "x"))
    }

    func testGarbageBookmarkDataResolvesToNil() {
        let bad = FolderBookmark(name: "bad", bookmarkData: Data([1, 2, 3]))
        XCTAssertNil(bad.resolveURLReadOnly())
        XCTAssertNil(bad.resolveURL(timeout: 2))
        XCTAssertNil(BookmarkManager.recordedPath(for: bad))
    }

    func testStuckQuarantineShortCircuitsResolveUntilCleared() throws {
        let b = try makeBookmark()
        XCTAssertFalse(BookmarkManager.isStuckBookmark(b.id))
        BookmarkManager.markStuckBookmark(b.id)
        defer { BookmarkManager.clearStuckBookmark(b.id) }
        XCTAssertTrue(BookmarkManager.isStuckBookmark(b.id))
        XCTAssertNil(b.resolveURL(timeout: 5), "a quarantined bookmark never resolves, so it can never hang a caller twice")
        BookmarkManager.clearStuckBookmark(b.id)
        XCTAssertFalse(BookmarkManager.isStuckBookmark(b.id))
        XCTAssertNotNil(b.resolveURL(timeout: 5))
    }

    func testRecordedPathReadsTheBlobWithoutResolving() throws {
        let b = try makeBookmark()
        XCTAssertEqual(BookmarkManager.recordedPath(for: b).map { URL(fileURLWithPath: $0).resolvingSymlinksInPath().path }, dir.path)
    }

    func testMountedVolumesIncludeTheBootVolume() {
        #if os(macOS)
        XCTAssertTrue(BookmarkManager.mountedVolumePaths().contains("/"))
        #endif
        XCTAssertEqual(BookmarkManager.mountedVolumePaths(), BookmarkManager.mountedVolumePaths(), "cached read is stable")
    }

    func testCodableRoundTrip() throws {
        let b = try makeBookmark("Round")
        let back = try JSONDecoder().decode(FolderBookmark.self, from: JSONEncoder().encode(b))
        XCTAssertEqual(back.id, b.id)
        XCTAssertEqual(back.name, "Round")
        XCTAssertEqual(back.bookmarkData, b.bookmarkData)
    }
}
