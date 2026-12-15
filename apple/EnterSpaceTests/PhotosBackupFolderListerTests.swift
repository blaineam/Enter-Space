//
//  PhotosBackupFolderListerTests.swift
//  EnterSpaceTests
//
//  The destination folder lister used by the Photos format check (local-root
//  path, no rclone): absent folder = empty (not failure), name lowercasing,
//  written-file notes, subfolder lookups, plus the pure PhotoKit helpers.
//

import XCTest
import Photos
@testable import EnterSpace

final class PhotosBackupFolderListerTests: XCTestCase {

    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("lister-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    private func write(_ rel: String, bytes: Int) throws {
        let url = root.appendingPathComponent(rel)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(repeating: 1, count: bytes).write(to: url)
    }

    private func lister() -> PhotosBackupFolderLister {
        PhotosBackupFolderLister(remote: nil, basePath: "", localRoot: root)
    }

    func testListsFilesLowercasedWithSizesAndFolders() async throws {
        try write("2024/06/IMG_1.HEIC", bytes: 7)
        try write("2024/06/Edits/x.jpg", bytes: 3)
        let l = try await XCTUnwrapAsync(await lister().listing("2024/06"))
        XCTAssertEqual(l.files, ["img_1.heic": 7])
        XCTAssertEqual(l.folders, ["edits"])
    }

    func testMissingFolderIsEmptyNotNil() async throws {
        let l = try await XCTUnwrapAsync(await lister().listing("2030/01"))
        XCTAssertTrue(l.files.isEmpty)
        XCTAssertTrue(l.folders.isEmpty)
    }

    func testRootListingWithEmptyRelativeFolder() async throws {
        try write("top.txt", bytes: 2)
        let l = try await XCTUnwrapAsync(await lister().listing(""))
        XCTAssertEqual(l.files["top.txt"], 2)
    }

    func testListingIsCachedUntilNoteWrittenUpdatesIt() async throws {
        try write("d/a.txt", bytes: 1)
        let lst = lister()
        _ = await lst.listing("d")
        try write("d/b.txt", bytes: 5)  // not visible: cached
        var l = try await XCTUnwrapAsync(await lst.listing("d"))
        XCTAssertNil(l.files["b.txt"])
        await lst.noteWritten("d", name: "B.TXT", size: 5)
        l = try await XCTUnwrapAsync(await lst.listing("d"))
        XCTAssertEqual(l.files["b.txt"], 5)
    }

    func testNoteWrittenForUnlistedFolderIsIgnored() async throws {
        let lst = lister()
        await lst.noteWritten("never-listed", name: "a", size: 1)
        try write("never-listed/real.txt", bytes: 4)
        let l = try await XCTUnwrapAsync(await lst.listing("never-listed"))
        XCTAssertEqual(Set(l.files.keys), ["real.txt"])
    }

    func testCacheEvictsOldestBeyondCapacity() async throws {
        let lst = lister()
        for i in 0..<7 { try write("f\(i)/a.txt", bytes: 1) }
        for i in 0..<7 { _ = await lst.listing("f\(i)") }  // capacity 6 evicts f0
        try write("f0/new.txt", bytes: 1)
        try write("f6/new.txt", bytes: 1)
        let f0 = try await XCTUnwrapAsync(await lst.listing("f0"))
        let f6 = try await XCTUnwrapAsync(await lst.listing("f6"))
        XCTAssertNotNil(f0.files["new.txt"], "evicted folder is re-read")
        XCTAssertNil(f6.files["new.txt"], "recent folder still served from cache")
    }

    func testSubfolderListing() async throws {
        try write("2024/06/Edits/x.jpg", bytes: 3)
        let lst = lister()
        let edits = try await XCTUnwrapAsync(await lst.subfolderListing("2024/06", name: "Edits"))
        XCTAssertEqual(edits.files, ["x.jpg": 3])
        let none = try await XCTUnwrapAsync(await lst.subfolderListing("2024/06", name: "Nope"))
        XCTAssertTrue(none.files.isEmpty && none.folders.isEmpty)
        let top = try await XCTUnwrapAsync(await lst.subfolderListing("", name: "2024"))
        XCTAssertEqual(top.folders, ["06"])
    }

    func testNilWhenNeitherRemoteNorLocalRoot() async {
        let lst = PhotosBackupFolderLister(remote: nil, basePath: "", localRoot: nil)
        let l = await lst.listing("x")
        XCTAssertNil(l)
        let sub = await lst.subfolderListing("x", name: "y")
        XCTAssertNil(sub)
    }

    // MARK: PhotoKit-pure helpers

    func testMediaSubtypeNames() {
        XCTAssertEqual(PhotosBackupManager.mediaSubtypeNames([]), [])
        XCTAssertEqual(PhotosBackupManager.mediaSubtypeNames([.photoHDR, .photoLive]), ["photoHDR", "photoLive"])
        XCTAssertEqual(PhotosBackupManager.mediaSubtypeNames([.videoTimelapse, .videoCinematic, .photoPanorama]),
                       ["photoPanorama", "videoTimelapse", "videoCinematic"])
    }
}
