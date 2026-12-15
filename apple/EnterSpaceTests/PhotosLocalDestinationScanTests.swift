//
//  PhotosLocalDestinationScanTests.swift
//  EnterSpaceTests
//
//  The local-folder destination scan used by force / verify passes. It listed the
//  destination's FOLDERS as if they were backed-up files (every year / month / day
//  folder became an entry with the folder's own size), inflating the "found N files"
//  count, the path index written to the backup database and the destination-file
//  table the verify pass compares against.
//

import XCTest
@testable import EnterSpace

final class PhotosLocalDestinationScanTests: PhotosRunCase {

    private func populate(_ dest: URL) throws {
        for name in ["2021/04/17/IMG_1.HEIC", "2021/04/17/IMG_2.HEIC", "2022/01/02/Clip.MOV"] {
            let url = dest.appendingPathComponent(name)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("12345".utf8).write(to: url)
        }
        // A sidecar, and a hidden file the scan must ignore.
        try Data("{\"expectedFileSize\": 5}".utf8).write(to: dest.appendingPathComponent("2021/04/17/IMG_1.HEIC.json"))
        try Data("x".utf8).write(to: dest.appendingPathComponent(".hidden"))
    }

    func testAForcePassReadsTheDestinationBeforeLookingAtAnyPhoto() async throws {
        let dest = try tempDir()
        try populate(dest)
        let result = try await execute(photosSync(path: dest.path), local: dest, force: true)
        XCTAssertTrue(result.logEntries.contains { $0.fileName == "Force mode: found 3 files, will verify all photos" },
                      "\(result.logEntries.map(\.fileName))")
    }

    func testTheScanListsFilesAndSidecarMarkersButNeverFolders() async throws {
        let dest = try tempDir()
        try populate(dest)
        let found = await manager.scanDestinationFilesWithSizes(at: dest)
        let media = found.filter { !DestinationSidecarKey.isMarker($0.key) }
        XCTAssertEqual(Set(media.keys), ["2021/04/17/img_1.heic", "2021/04/17/img_2.heic", "2022/01/02/clip.mov"],
                       "folders are not backed-up files")
        XCTAssertEqual(media["2021/04/17/img_1.heic"]?.fileSize, 5)
        XCTAssertEqual(media["2021/04/17/img_1.heic"]?.expectedFileSize, 5, "the sidecar's expected size rides along")
        XCTAssertEqual(found.count - media.count, 1, "one sidecar marker")
    }

    func testAMissingDestinationScansAsEmpty() async throws {
        let missing = FileManager.default.temporaryDirectory.appendingPathComponent("es-nope-\(UUID().uuidString.prefix(8))")
        let found = await manager.scanDestinationFilesWithSizes(at: missing)
        XCTAssertTrue(found.isEmpty)
    }
}
