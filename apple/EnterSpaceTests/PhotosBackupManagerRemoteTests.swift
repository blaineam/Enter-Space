//
//  PhotosBackupManagerRemoteTests.swift
//  EnterSpaceTests
//
//  PhotosBackupManager's remote-destination helpers against the hermetic
//  rclone (temp `qa_local` alias, loopback RC): the year-by-year scan, the
//  full-recursive fallback, the month-targeted re-check, a single listing,
//  upload (success and rclone's own error text), mkdir and remote delete. (The
//  remote companion lookup goes through the process-wide DirectRcloneInterface,
//  which loads the owner's real config, so it is not exercised here.) A failed listing must read as
//  "unknown" (nil), never as an empty backup.
//

import XCTest
@testable import EnterSpace

final class PhotosBackupManagerRemoteTests: HermeticRCTestCase {

    private var folder = ""
    @MainActor private var manager: PhotosBackupManager { PhotosBackupManager.shared }

    override func setUp() async throws {
        try await super.setUp()
        folder = harness.uniqueFolder("pbm")
    }

    private func put(_ relative: String, _ contents: String = "x") throws {
        try harness.writeLocal("\(folder)/\(relative)", contents)
    }

    // MARK: - Year scan

    @MainActor func testYearScanKeysEveryFileAndSidecarMarker() async throws {
        try put("2021/04/17/IMG_1.HEIC", "12345")
        try put("2021/04/17/IMG_1.json", "{}")
        try put("2022/01/02/Clip.MOV", "1234567")
        try put("notes.txt", "ignored-at-top-level")   // a loose file next to the years

        let steps = ProgressBox<[Int]>()
        let foundRaw = await manager.scanRemoteDestinationFiles(remote: "qa_local", path: folder) { _, step, total in
            steps.add([step, total])
        }
        let found = try XCTUnwrap(foundRaw)
        let img = try XCTUnwrap(found["2021/04/17/img_1.heic"])
        XCTAssertEqual(img.fileSize, 5)
        XCTAssertEqual(img.relativePath, "2021/04/17/IMG_1.HEIC")
        XCTAssertNotNil(img.modificationDate)
        XCTAssertEqual(found["2022/01/02/clip.mov"]?.fileSize, 7)
        XCTAssertNotNil(found[DestinationSidecarKey.key(forLowercasedPath: "2021/04/17/img_1.json")])
        XCTAssertNil(found["2021/04/17/img_1.json"], "a sidecar is a marker only")
        XCTAssertNil(found["notes.txt"], "only year folders are walked")
        XCTAssertEqual(steps.all.last, [2, 2])
    }

    @MainActor func testScanWithoutYearFoldersFallsBackToAFullRecursiveListing() async throws {
        try put("Album/a.jpg", "abc")
        try put("Album/a.json", "{}")
        let foundRaw = await manager.scanRemoteDestinationFiles(remote: "qa_local", path: folder)
        let found = try XCTUnwrap(foundRaw)
        XCTAssertEqual(found["album/a.jpg"]?.fileSize, 3)
        XCTAssertNotNil(found[DestinationSidecarKey.key(forLowercasedPath: "album/a.json")])
    }

    @MainActor func testScanOfAnUnreadableDestinationIsNilNotEmpty() async {
        let found = await manager.scanRemoteDestinationFiles(remote: "qa_missing_remote", path: "x")
        XCTAssertNil(found)
        let recursive = await manager.scanRemoteDestinationFilesFullRecursive(remote: "qa_missing_remote", path: "x")
        XCTAssertNil(recursive)
    }

    @MainActor func testFullRecursiveScanReadsModTimesAndSizes() async throws {
        try put("a/b.bin", "1234")
        let foundRaw = await manager.scanRemoteDestinationFilesFullRecursive(remote: "qa_local", path: folder)
        let found = try XCTUnwrap(foundRaw)
        let info = try XCTUnwrap(found["a/b.bin"])
        XCTAssertEqual(info.fileSize, 4)
        XCTAssertNotNil(info.modificationDate)
    }

    // MARK: - Listing and month scan

    @MainActor func testListDirectoryReturnsEntriesAndNilOnFailure() async throws {
        try put("2021/a.bin", "1")
        let topRaw = await manager.rcListDirectory(fs: "qa_local:\(folder)", recurse: false)
        let top = try XCTUnwrap(topRaw)
        XCTAssertEqual(top.compactMap { $0["Path"] as? String }, ["2021"])
        XCTAssertEqual(top.first?["IsDir"] as? Bool, true)
        let missing = await manager.rcListDirectory(fs: "qa_missing_remote:", recurse: false)
        XCTAssertNil(missing)
    }

    @MainActor func testMonthScanReadsOnlyTheRequestedMonths() async throws {
        try put("2021/04/17/a.heic", "aa")
        try put("2021/04/17/a.json", "{}")
        try put("2021/05/01/b.heic", "bbb")
        try put("2020/12/31/c.heic", "c")
        let progress = ProgressBox<[Int]>()
        let foundRaw = await manager.scanRemoteMonths(remote: "qa_local", path: folder, months: ["2021/04", "2019/01"]) { f, s, t in
            progress.add([f, s, t])
        }
        let found = try XCTUnwrap(foundRaw)
        XCTAssertEqual(found["2021/04/17/a.heic"]?.fileSize, 2)
        XCTAssertNotNil(found[DestinationSidecarKey.key(forLowercasedPath: "2021/04/17/a.json")])
        XCTAssertNil(found["2021/05/01/b.heic"], "May was not asked for")
        XCTAssertNil(found["2020/12/31/c.heic"])
        XCTAssertEqual(Array(progress.all.last?.dropFirst() ?? []), [2, 2])
    }

    @MainActor func testMonthScanOfAnUnreadableRootIsNil() async {
        let found = await manager.scanRemoteMonths(remote: "qa_missing_remote", path: "x", months: ["2021/04"])
        XCTAssertNil(found)
    }

    // MARK: - Upload, mkdir, delete

    @MainActor func testUploadCopiesTheFileAndReportsRcloneErrorsVerbatim() async throws {
        let src = harness.scratchDir.appendingPathComponent("up-\(folder).bin")
        try Data("payload".utf8).write(to: src)
        defer { try? FileManager.default.removeItem(at: src) }

        let ok = await manager.uploadToRemote(localFile: src, remote: "qa_local", remotePath: "\(folder)/2021/04")
        XCTAssertNil(ok)
        XCTAssertEqual(harness.readLocal("\(folder)/2021/04/\(src.lastPathComponent)"), "payload")

        let rootOK = await manager.uploadToRemote(localFile: src, remote: "qa_local", remotePath: "")
        XCTAssertNil(rootOK)
        XCTAssertEqual(harness.readLocal(src.lastPathComponent), "payload")
        try? FileManager.default.removeItem(at: harness.localDir.appendingPathComponent(src.lastPathComponent))

        let failed = await manager.uploadToRemote(localFile: src, remote: "qa_missing_remote", remotePath: "x")
        XCTAssertNotNil(failed)
        XCTAssertFalse(failed?.isEmpty ?? true)

        let missingSource = await manager.uploadToRemote(
            localFile: harness.scratchDir.appendingPathComponent("does-not-exist.bin"), remote: "qa_local", remotePath: folder)
        XCTAssertNotNil(missingSource)
    }

    @MainActor func testUploadAgainstADeadServerReturnsTheTransportError() async throws {
        let src = harness.scratchDir.appendingPathComponent("dead-\(folder).bin")
        try Data("x".utf8).write(to: src)
        defer { try? FileManager.default.removeItem(at: src) }
        let dead = try XCTUnwrap(HermeticRclone.freeLoopbackPort())
        let base = try XCTUnwrap(URL(string: "http://127.0.0.1:\(dead)/"))
        let reason = await manager.uploadToRemote(localFile: src, remote: "qa_local", remotePath: folder, rcBaseUrl: base)
        XCTAssertNotNil(reason)
    }

    @MainActor func testCreateRemoteDirectoryMakesTheFolder() async throws {
        let ok = await manager.createRemoteDirectory(remote: "qa_local", path: "\(folder)/new/deep")
        XCTAssertTrue(ok)
        XCTAssertTrue(harness.localExists("\(folder)/new/deep"))
        let bad = await manager.createRemoteDirectory(remote: "qa_missing_remote", path: "x")
        XCTAssertFalse(bad)
    }

    @MainActor func testDeleteRemoteFileRemovesOnlyThatFile() async throws {
        try put("keep.bin"); try put("drop.bin")
        let removed = await manager.deleteRemoteFile(remote: "qa_local", path: "\(folder)/drop.bin")
        XCTAssertTrue(removed)
        XCTAssertFalse(harness.localExists("\(folder)/drop.bin"))
        XCTAssertTrue(harness.localExists("\(folder)/keep.bin"))
        let missing = await manager.deleteRemoteFile(remote: "qa_missing_remote", path: "x")
        XCTAssertFalse(missing)
    }
}
