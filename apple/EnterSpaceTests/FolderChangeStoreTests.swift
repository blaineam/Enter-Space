//
//  FolderChangeStoreTests.swift
//  EnterSpaceTests
//
//  FolderChangeStore is the File Provider's memory of folder listings
//  (FolderChangeTracker): what a folder held last time, and when it is next
//  due for a check. It has to survive the extension being killed (the system
//  ends idle extension processes), stay bounded, and never compare a folder
//  against another folder's listing. Every test uses its own temp directory.
//

import XCTest
@testable import EnterSpace

final class FolderChangeStoreTests: XCTestCase {

    typealias E = FolderChangeLogic.Entry

    private var dir: URL!
    private let now = Date(timeIntervalSince1970: 2_000_000_000)

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("FolderChangeStoreTests-\(UUID().uuidString)", isDirectory: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: dir)
    }

    private func listing(_ names: String...) -> [String: E] {
        Dictionary(uniqueKeysWithValues: names.map { ($0, E(isDir: false, modTime: "2026-01-01T00:00:00Z", size: 1)) })
    }

    func testForgettingARemoteLeavesSimilarlyNamedRemotes() {
        let store = FolderChangeStore(directory: dir)
        for folder in ["nas", "nas/Docs", "nas-crypt", "nas-crypt/Docs"] {
            store.recordListing(folder: folder, entries: listing("a"), openedByUser: true, now: now)
        }
        store.forget(remote: "nas")
        XCTAssertFalse(store.isTracked("nas"))
        XCTAssertFalse(store.isTracked("nas/Docs"))
        XCTAssertFalse(store.hasSnapshot("nas/Docs"))
        XCTAssertTrue(store.isTracked("nas-crypt"))
        XCTAssertTrue(store.isTracked("nas-crypt/Docs"))
    }

    func testAListingIsRememberedAndSurvivesARestart() {
        let store = FolderChangeStore(directory: dir)
        store.recordListing(folder: "r/Docs", entries: listing("a", "b"), openedByUser: true, now: now)
        XCTAssertTrue(store.isTracked("r/Docs"))
        XCTAssertTrue(store.hasSnapshot("r/Docs"))
        XCTAssertEqual(store.record("r/Docs")?.activeAt, now, "opened by the user: active now")

        // A new extension process.
        let reopened = FolderChangeStore(directory: dir)
        XCTAssertEqual(reopened.snapshot("r/Docs"), listing("a", "b"))
        XCTAssertEqual(reopened.record("r/Docs"), store.record("r/Docs"))
        XCTAssertTrue(FileManager.default.fileExists(atPath: dir.appendingPathComponent("index.json").path))
    }

    func testListingsTooBigToTrackAreNotRemembered() {
        let store = FolderChangeStore(directory: dir, maxEntries: 2)
        store.recordListing(folder: "r/Big", entries: listing("a", "b", "c"), openedByUser: true, now: now)
        XCTAssertFalse(store.isTracked("r/Big"))
        XCTAssertNil(store.snapshot("r/Big"))
    }

    func testASnapshotFileOfAnotherFolderIsNeverUsed() throws {
        let store = FolderChangeStore(directory: dir)
        store.recordListing(folder: "r/A", entries: listing("from-A"), openedByUser: false, now: now)
        // Put A's listing where B's would be (a hash collision, or a stale file).
        let a = try XCTUnwrap(store.snapshotURL("r/A"))
        let b = try XCTUnwrap(store.snapshotURL("r/B"))
        XCTAssertNotEqual(a, b)
        try FileManager.default.copyItem(at: a, to: b)
        XCTAssertNil(store.snapshot("r/B"))
        XCTAssertEqual(store.snapshot("r/A"), listing("from-A"))
    }

    func testSnapshotFileNamesAreStableAndOpaque() throws {
        let store = FolderChangeStore(directory: dir)
        let url = try XCTUnwrap(store.snapshotURL("r/Private Folder/Taxes 2025"))
        XCTAssertEqual(url, FolderChangeStore(directory: dir).snapshotURL("r/Private Folder/Taxes 2025"))
        XCTAssertFalse(url.lastPathComponent.contains("Taxes"), "folder names are not written as file names")
        XCTAssertEqual(url.lastPathComponent.count, 32 + ".json".count)
    }

    func testRefreshAdoptAndFailureMoveTheRecord() {
        let store = FolderChangeStore(directory: dir)
        store.adopt(folder: "r/Old", now: now)
        XCTAssertEqual(store.record("r/Old")?.hasSnapshot, false)
        XCTAssertEqual(store.record("r/Old")?.activeAt, now.addingTimeInterval(FolderChangeLogic.idleActivity))
        store.recordListing(folder: "r/Old", entries: listing("x"), openedByUser: true, now: now)
        store.adopt(folder: "r/Old", now: now.addingTimeInterval(5))
        XCTAssertEqual(store.record("r/Old")?.hasSnapshot, true, "adopting never resets a tracked folder")

        store.requestRefresh(folder: "r/Old", now: now.addingTimeInterval(10))
        XCTAssertEqual(store.record("r/Old")?.forced, true)
        XCTAssertEqual(store.dueFolders(now: now.addingTimeInterval(11), limit: 16), ["r/Old"])

        store.listingFailed("r/Old", now: now.addingTimeInterval(12))
        XCTAssertEqual(store.record("r/Old")?.forced, false)
        XCTAssertEqual(store.record("r/Old")?.scannedAt, now.addingTimeInterval(12))
        XCTAssertEqual(store.dueFolders(now: now.addingTimeInterval(13), limit: 16), [], "not due again until its interval passes")

        store.listingFailed("r/Untracked", now: now)
        XCTAssertFalse(store.isTracked("r/Untracked"), "a failure doesn't start tracking a folder")
    }

    func testCommitStoresTheNewListing() {
        let store = FolderChangeStore(directory: dir)
        store.recordListing(folder: "r/Docs", entries: listing("a"), openedByUser: false, now: now)
        store.commit(folder: "r/Docs", entries: listing("a", "b"), diffIsEmpty: false, deletedIdentifiers: [], now: now.addingTimeInterval(60))
        XCTAssertEqual(store.snapshot("r/Docs"), listing("a", "b"))
        XCTAssertEqual(store.record("r/Docs")?.scannedAt, now.addingTimeInterval(60))
        XCTAssertEqual(store.record("r/Docs")?.activeAt, now.addingTimeInterval(60), "a change makes the folder active")
    }

    func testCommittingADeletedFolderForgetsItsWholeSubtree() {
        let store = FolderChangeStore(directory: dir)
        for folder in ["r/Docs", "r/Docs/Gone", "r/Docs/Gone/Deeper", "r/Docs/Gone2"] {
            store.recordListing(folder: folder, entries: listing("x"), openedByUser: false, now: now)
        }
        store.commit(folder: "r/Docs", entries: listing("Gone2"), diffIsEmpty: false, deletedIdentifiers: ["r/Docs/Gone"], now: now)
        XCTAssertFalse(store.isTracked("r/Docs/Gone"))
        XCTAssertFalse(store.isTracked("r/Docs/Gone/Deeper"))
        XCTAssertNil(store.snapshot("r/Docs/Gone/Deeper"), "the subtree's listings are deleted too")
        XCTAssertTrue(store.isTracked("r/Docs/Gone2"), "a sibling sharing the prefix stays")
        XCTAssertNotNil(store.snapshot("r/Docs/Gone2"))
    }

    func testAFolderThatGrewTooBigStopsBeingTracked() {
        let store = FolderChangeStore(directory: dir, maxEntries: 2)
        store.recordListing(folder: "r/Docs", entries: listing("a"), openedByUser: false, now: now)
        store.commit(folder: "r/Docs", entries: listing("a", "b", "c"), diffIsEmpty: false, deletedIdentifiers: [], now: now)
        XCTAssertFalse(store.isTracked("r/Docs"))
        XCTAssertNil(store.snapshot("r/Docs"), "no stale listing left behind")
    }

    func testTheLeastRecentlyActiveFoldersAreEvictedPastTheCap() {
        let store = FolderChangeStore(directory: dir, maxFolders: 2)
        store.recordListing(folder: "r/oldest", entries: listing("x"), openedByUser: true, now: now)
        store.recordListing(folder: "r/middle", entries: listing("x"), openedByUser: true, now: now.addingTimeInterval(1))
        store.recordListing(folder: "r/newest", entries: listing("x"), openedByUser: true, now: now.addingTimeInterval(2))
        XCTAssertFalse(store.isTracked("r/oldest"))
        XCTAssertNil(store.snapshot("r/oldest"))
        XCTAssertTrue(store.isTracked("r/middle"))
        XCTAssertTrue(store.isTracked("r/newest"))
    }

    func testForgetDropsTheRecordAndTheListing() {
        let store = FolderChangeStore(directory: dir)
        store.recordListing(folder: "r/Docs", entries: listing("a"), openedByUser: false, now: now)
        store.forget("r/Docs")
        XCTAssertFalse(store.isTracked("r/Docs"))
        XCTAssertNil(store.snapshot("r/Docs"))
        XCTAssertFalse(FolderChangeStore(directory: dir).isTracked("r/Docs"))
    }

    func testACorruptIndexStartsEmpty() throws {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try Data("not json".utf8).write(to: dir.appendingPathComponent("index.json"))
        let store = FolderChangeStore(directory: dir)
        XCTAssertFalse(store.isTracked("r/Docs"))
        store.recordListing(folder: "r/Docs", entries: listing("a"), openedByUser: false, now: now)
        XCTAssertTrue(FolderChangeStore(directory: dir).isTracked("r/Docs"), "and is rewritten whole")
    }

    func testWithoutADirectoryItStillTracksInMemory() {
        let store = FolderChangeStore(directory: nil)
        store.requestRefresh(folder: "r/Docs", now: now)
        XCTAssertTrue(store.isTracked("r/Docs"))
        XCTAssertNil(store.snapshotURL("r/Docs"))
        XCTAssertNil(store.snapshot("r/Docs"))
    }

    func testClearingAfterADomainResetLeavesNothingToReportForFoldersTheSystemNoLongerHolds() {
        let store = FolderChangeStore(directory: dir)
        store.recordListing(folder: "r/Backup", entries: listing("Photos"), openedByUser: true, now: now)
        XCTAssertTrue(store.hasSnapshot("r/Backup"))

        FolderChangeStore.clearAllOnDisk(directory: dir)

        let afterRestart = FolderChangeStore(directory: dir)
        XCTAssertFalse(afterRestart.isTracked("r/Backup"))
        XCTAssertFalse(afterRestart.hasSnapshot("r/Backup"))
        XCTAssertTrue(afterRestart.dueFolders(now: now.addingTimeInterval(86_400), limit: 10).isEmpty)
    }
}
