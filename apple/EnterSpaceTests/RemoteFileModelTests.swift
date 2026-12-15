//
//  RemoteFileModelTests.swift
//  EnterSpaceTests
//
//  Unit tests for RemoteFile model
//

import XCTest
@testable import EnterSpace

final class RemoteFileModelTests: XCTestCase {

    override func setUpWithError() throws {
        try super.setUpWithError()
    }

    override func tearDownWithError() throws {
        try super.tearDownWithError()
    }

    // MARK: - Initialization Tests

    func testRemoteFileInitialization() {
        let file = RemoteFile(
            path: "/folder/test.txt",
            name: "test.txt",
            size: 1024,
            mimeType: "text/plain",
            modTime: "2025-01-15T12:00:00Z",
            isDir: false
        )

        XCTAssertEqual(file.path, "/folder/test.txt")
        XCTAssertEqual(file.name, "test.txt")
        XCTAssertEqual(file.size, 1024)
        XCTAssertEqual(file.mimeType, "text/plain")
        XCTAssertEqual(file.modTime, "2025-01-15T12:00:00Z")
        XCTAssertFalse(file.isDir)
    }

    func testRemoteFileDirectory() {
        let folder = RemoteFile(
            path: "/folder",
            name: "folder",
            size: 0,
            mimeType: "",
            modTime: "2025-01-15T12:00:00Z",
            isDir: true
        )

        XCTAssertTrue(folder.isDir)
        XCTAssertEqual(folder.fileType, .directory)
    }

    // MARK: - File Type Detection Tests

    func testFileTypeDirectory() {
        let folder = RemoteFile(
            path: "/folder",
            name: "folder",
            size: 0,
            mimeType: "inode/directory",
            modTime: "2025-01-15T12:00:00Z",
            isDir: true
        )

        XCTAssertEqual(folder.fileType, .directory)
    }

    func testFileTypeImage() {
        let imageFiles = [
            ("photo.jpg", "image/jpeg"),
            ("picture.png", "image/png"),
            ("graphic.gif", "image/gif"),
            ("raw.heic", "image/heic"),
            ("bitmap.bmp", "image/bmp"),
            ("webimage.webp", "image/webp")
        ]

        for (name, mimeType) in imageFiles {
            let file = RemoteFile(
                path: "/images/\(name)",
                name: name,
                size: 1024,
                mimeType: mimeType,
                modTime: "2025-01-15T12:00:00Z",
                isDir: false
            )
            XCTAssertEqual(file.fileType, .image, "Should detect image type for \(name)")
        }
    }

    func testFileTypeVideo() {
        let videoFiles = [
            ("movie.mp4", "video/mp4"),
            ("video.mov", "video/quicktime"),
            ("clip.m4v", "video/x-m4v"),
            ("film.avi", "video/x-msvideo"),
            ("recording.mkv", "video/x-matroska")
        ]

        for (name, mimeType) in videoFiles {
            let file = RemoteFile(
                path: "/videos/\(name)",
                name: name,
                size: 10240,
                mimeType: mimeType,
                modTime: "2025-01-15T12:00:00Z",
                isDir: false
            )
            XCTAssertEqual(file.fileType, .video, "Should detect video type for \(name)")
        }
    }

    func testFileTypeAudio() {
        let audioFiles = [
            ("song.mp3", "audio/mpeg"),
            ("music.m4a", "audio/x-m4a"),
            ("sound.wav", "audio/wav"),
            ("track.aac", "audio/aac"),
            ("lossless.flac", "audio/flac")
        ]

        for (name, mimeType) in audioFiles {
            let file = RemoteFile(
                path: "/audio/\(name)",
                name: name,
                size: 5120,
                mimeType: mimeType,
                modTime: "2025-01-15T12:00:00Z",
                isDir: false
            )
            XCTAssertEqual(file.fileType, .audio, "Should detect audio type for \(name)")
        }
    }

    func testFileTypeDocument() {
        let docFiles = [
            ("readme.txt", "text/plain"),
            ("script.js", "text/javascript"),
            ("code.py", "text/x-python"),
            ("config.json", "application/json"),
            ("document.pdf", "application/pdf")
        ]

        for (name, mimeType) in docFiles {
            let file = RemoteFile(
                path: "/docs/\(name)",
                name: name,
                size: 2048,
                mimeType: mimeType,
                modTime: "2025-01-15T12:00:00Z",
                isDir: false
            )
            XCTAssertEqual(file.fileType, .document, "Should detect document type for \(name)")
        }
    }

    func testFileTypeUnknown() {
        let file = RemoteFile(
            path: "/unknown/file.xyz",
            name: "file.xyz",
            size: 512,
            mimeType: "application/octet-stream",
            modTime: "2025-01-15T12:00:00Z",
            isDir: false
        )

        XCTAssertEqual(file.fileType, .unknown)
    }

    /// Regression for the "Sync to Watch published 0 items" blocker: rclone
    /// frequently reports `application/octet-stream` for media, so RemoteFile
    /// must fall back to the path EXTENSION. The fallback previously used
    /// `URL(string:)`, which returns nil for any path containing a space (or
    /// other non-percent-encoded character) — extremely common in real file
    /// names — so those media files classified as `.unknown` and were
    /// silently excluded from the watch pipeline. They must now classify
    /// correctly via the file-URL extension fallback.
    func testFileTypeExtensionFallbackHandlesSpacesAndOctetStream() {
        let cases: [(String, fileTypes)] = [
            ("Family Vacation/My Sunset Photo.jpg", .image),
            ("OT/Big Buck Bunny (1080p).mp4", .video),
            ("Live Sets/DJ Mix — 2024.mp3", .audio),
            ("Reports/Q3 Report Final.pdf", .document),
        ]
        for (path, expected) in cases {
            let file = RemoteFile(
                path: path,
                name: (path as NSString).lastPathComponent,
                size: 1024,
                mimeType: "application/octet-stream", // rclone's common report
                modTime: "2025-01-15T12:00:00Z",
                isDir: false
            )
            XCTAssertEqual(file.fileType, expected,
                "octet-stream media with spaces in the path must classify by extension (\(path))")
        }
    }

    // MARK: - JSON Decoding Tests

    func testRemoteFileJSONDecoding() throws {
        let jsonData = """
        {
            "Path": "/test/document.pdf",
            "Name": "document.pdf",
            "Size": 5242880,
            "MimeType": "application/pdf",
            "ModTime": "2025-06-15T10:30:00Z",
            "IsDir": false
        }
        """.data(using: .utf8)!

        let decoder = JSONDecoder()
        let file = try decoder.decode(RemoteFile.self, from: jsonData)

        XCTAssertEqual(file.path, "/test/document.pdf")
        XCTAssertEqual(file.name, "document.pdf")
        XCTAssertEqual(file.size, 5242880)
        XCTAssertEqual(file.mimeType, "application/pdf")
        XCTAssertEqual(file.modTime, "2025-06-15T10:30:00Z")
        XCTAssertFalse(file.isDir)
    }

    func testRemoteFileJSONDecodingDirectory() throws {
        let jsonData = """
        {
            "Path": "/my-folder",
            "Name": "my-folder",
            "Size": -1,
            "MimeType": "inode/directory",
            "ModTime": "2025-01-01T00:00:00Z",
            "IsDir": true
        }
        """.data(using: .utf8)!

        let decoder = JSONDecoder()
        let folder = try decoder.decode(RemoteFile.self, from: jsonData)

        XCTAssertTrue(folder.isDir)
        XCTAssertEqual(folder.fileType, .directory)
    }

    func testRemoteFileJSONDecodingArray() throws {
        let jsonData = """
        [
            {
                "Path": "/file1.txt",
                "Name": "file1.txt",
                "Size": 100,
                "MimeType": "text/plain",
                "ModTime": "2025-01-15T12:00:00Z",
                "IsDir": false
            },
            {
                "Path": "/file2.txt",
                "Name": "file2.txt",
                "Size": 200,
                "MimeType": "text/plain",
                "ModTime": "2025-01-15T12:00:00Z",
                "IsDir": false
            }
        ]
        """.data(using: .utf8)!

        let decoder = JSONDecoder()
        let files = try decoder.decode([RemoteFile].self, from: jsonData)

        XCTAssertEqual(files.count, 2)
        XCTAssertEqual(files[0].name, "file1.txt")
        XCTAssertEqual(files[1].name, "file2.txt")
    }

    // MARK: - Identifiable Tests

    func testRemoteFileIdentifiable() {
        let file1 = RemoteFile(
            path: "/path/to/file.txt",
            name: "file.txt",
            size: 100,
            mimeType: "text/plain",
            modTime: "2025-01-15T12:00:00Z",
            isDir: false
        )

        let file2 = RemoteFile(
            path: "/path/to/file.txt",
            name: "file.txt",
            size: 100,
            mimeType: "text/plain",
            modTime: "2025-01-15T12:00:00Z",
            isDir: false
        )

        // ID should be based on path
        XCTAssertEqual(file1.id, file2.id)
    }

    func testRemoteFileDifferentPaths() {
        let file1 = RemoteFile(
            path: "/path1/file.txt",
            name: "file.txt",
            size: 100,
            mimeType: "text/plain",
            modTime: "2025-01-15T12:00:00Z",
            isDir: false
        )

        let file2 = RemoteFile(
            path: "/path2/file.txt",
            name: "file.txt",
            size: 100,
            mimeType: "text/plain",
            modTime: "2025-01-15T12:00:00Z",
            isDir: false
        )

        XCTAssertNotEqual(file1.id, file2.id)
    }

    // MARK: - Edge Cases

    func testRemoteFileEmptyMimeType() {
        let file = RemoteFile(
            path: "/file.unknown",
            name: "file.unknown",
            size: 100,
            mimeType: "",
            modTime: "2025-01-15T12:00:00Z",
            isDir: false
        )

        // Empty MIME type should result in unknown file type
        XCTAssertEqual(file.fileType, .unknown)
    }

    func testRemoteFileZeroSize() {
        let file = RemoteFile(
            path: "/empty.txt",
            name: "empty.txt",
            size: 0,
            mimeType: "text/plain",
            modTime: "2025-01-15T12:00:00Z",
            isDir: false
        )

        XCTAssertEqual(file.size, 0)
        XCTAssertFalse(file.isDir)
    }

    func testRemoteFileLargeSize() {
        let file = RemoteFile(
            path: "/large.iso",
            name: "large.iso",
            size: 50_000_000_000, // 50GB
            mimeType: "application/x-iso9660-image",
            modTime: "2025-01-15T12:00:00Z",
            isDir: false
        )

        XCTAssertEqual(file.size, 50_000_000_000)
    }

    func testRemoteFileSpecialCharactersInName() {
        let specialNames = [
            "file with spaces.txt",
            "文件.txt",
            "archivo-español.txt",
            "file(1).txt",
            "file[2].txt"
        ]

        for name in specialNames {
            let file = RemoteFile(
                path: "/\(name)",
                name: name,
                size: 100,
                mimeType: "text/plain",
                modTime: "2025-01-15T12:00:00Z",
                isDir: false
            )
            XCTAssertEqual(file.name, name, "Should handle special characters: \(name)")
        }
    }

    func testRemoteFileDotFiles() {
        let dotFiles = [".gitignore", ".env", ".hidden"]

        for name in dotFiles {
            let file = RemoteFile(
                path: "/\(name)",
                name: name,
                size: 50,
                mimeType: "text/plain",
                modTime: "2025-01-15T12:00:00Z",
                isDir: false
            )
            XCTAssertEqual(file.name, name, "Should handle dot files: \(name)")
        }
    }
}

// MARK: - Scroll-Preservation / Row-Identity Diffing Tests

/// Regression coverage for the RemoteFilesView scroll-reset bug (v5.6.0 build
/// 855). A periodic/background refresh (a completed transfer re-posting
/// `FileCopyOperationsCompleted`, an observed-object republish, navigation
/// re-entry) used to blank `files` and tear down the list's ScrollView,
/// snapping the user back to the top. The fix keeps the rows mounted and lets
/// SwiftUI diff in place using the stable `\.path` id. These tests pin the two
/// invariants that make that diff — and therefore the scroll preservation —
/// correct:
///   1. The `ForEach` key (`RemoteFile.id == path`) is stable across a refresh
///      tick for every row that survives, so SwiftUI reuses the existing rows.
///   2. An unchanged listing returns an `Equatable`-equal array, so
///      `onChange(of: files)` doesn't even fire (no re-filter, no rebuild).
final class RemoteFilesRefreshIdentityTests: XCTestCase {

    private func makeFile(_ name: String, size: Int64 = 100, modTime: String = "2025-01-15T12:00:00Z") -> RemoteFile {
        RemoteFile(
            path: "/folder/\(name)",
            name: name,
            size: size,
            mimeType: "text/plain",
            modTime: modTime,
            isDir: false
        )
    }

    /// A refresh tick that returns the identical listing must yield an
    /// Equatable-equal array, so SwiftUI's `onChange(of: files)` short-circuits
    /// and nothing rebuilds — the list (and its scroll offset) is untouched.
    func testUnchangedRefreshProducesEqualArray() {
        let names = (0..<200).map { "file\($0).txt" }
        let before = names.map { makeFile($0) }
        let afterTick = names.map { makeFile($0) } // freshly constructed, same data

        XCTAssertEqual(before, afterTick,
            "An unchanged background refresh must produce an Equatable-equal array so onChange(of:files) does not fire and the ScrollView is never rebuilt.")
    }

    /// The id the `ForEach` keys on is the path, and it must be identical for
    /// freshly-decoded instances of the same row across a refresh tick. This is
    /// what lets SwiftUI reuse the row (and preserve scroll) instead of
    /// treating it as brand-new.
    func testRowIdentityStableAcrossTick() {
        let names = (0..<200).map { "file\($0).txt" }
        let before = names.map { makeFile($0) }
        // Simulate the next tick: new instances, some metadata churn (modTime),
        // but the same set of paths in the same order.
        let afterTick = names.map { makeFile($0, modTime: "2025-01-15T12:00:05Z") }

        XCTAssertEqual(before.map { $0.id }, afterTick.map { $0.id },
            "Row ids (paths) must be identical across a refresh tick so SwiftUI reuses rows and keeps the scroll position.")
        // Order preserved too — a reorder would also visually jump the list.
        XCTAssertEqual(before.map { $0.path }, afterTick.map { $0.path })
    }

    /// When the listing genuinely changes, only the changed rows get new
    /// identity; the surviving rows keep their ids so SwiftUI diffs in place
    /// (added rows inserted, removed rows deleted) rather than rebuilding the
    /// whole list and resetting scroll.
    func testInPlaceDiffPreservesSurvivingRowIdentity() {
        let before = (0..<100).map { makeFile("file\($0).txt") }
        // Remove one in the middle, append one new at the end.
        var afterNames = (0..<100).map { "file\($0).txt" }
        afterNames.remove(at: 50)
        afterNames.append("file100.txt")
        let after = afterNames.map { makeFile($0) }

        let beforeIDs = Set(before.map { $0.id })
        let afterIDs = Set(after.map { $0.id })

        // The removed row's id is gone, the new row's id is present, and every
        // other row's id survives unchanged — exactly the in-place diff that
        // keeps the user's scroll offset.
        XCTAssertFalse(afterIDs.contains("/folder/file50.txt"), "Removed row id should be gone.")
        XCTAssertTrue(afterIDs.contains("/folder/file100.txt"), "Added row id should be present.")
        let survivors = beforeIDs.intersection(afterIDs)
        XCTAssertEqual(survivors.count, 99,
            "All non-removed rows must keep their stable id so SwiftUI reuses them and preserves scroll.")
    }

    /// Dedupe by path (the list pre-dedupes to avoid LazyVStack id collisions)
    /// must keep ids unique, otherwise SwiftUI would thrash identity and reset
    /// scroll on every tick.
    func testPathsAreUniqueAfterDedupe() {
        let withDupes = [
            makeFile("a.txt"), makeFile("b.txt"), makeFile("a.txt"), makeFile("c.txt")
        ]
        var seen = Set<String>()
        let deduped = withDupes.filter { seen.insert($0.path).inserted }
        XCTAssertEqual(deduped.count, 3)
        XCTAssertEqual(Set(deduped.map { $0.id }).count, deduped.count,
            "Row ids must be unique after dedupe so SwiftUI identity is stable.")
    }
}

// MARK: - fileTypes Enum Tests

final class FileTypesEnumTests: XCTestCase {

    func testFileTypesValues() {
        // Verify all file types exist
        let types: [fileTypes] = [.directory, .image, .video, .audio, .document, .unknown]
        XCTAssertEqual(types.count, 6)
    }

    func testFileTypesDistinct() {
        XCTAssertNotEqual(fileTypes.directory, fileTypes.image)
        XCTAssertNotEqual(fileTypes.image, fileTypes.video)
        XCTAssertNotEqual(fileTypes.video, fileTypes.audio)
        XCTAssertNotEqual(fileTypes.audio, fileTypes.document)
        XCTAssertNotEqual(fileTypes.document, fileTypes.unknown)
    }

    // MARK: - Identity stability (Bug B, build-865 device scroll-reset guard)

    /// RemoteFile.id MUST be the file PATH — stable across re-listings of the
    /// same file — so the ForEach in RemoteFilesView keeps row identity and a
    /// background refresh never re-creates rows (which resets scroll).
    func testRemoteFileIdIsStablePath() {
        let a = RemoteFile(path: "Drive/With Spaces/clip.mov", name: "clip.mov",
                           size: 10, mimeType: "video/quicktime",
                           modTime: "2025-01-15T12:00:00Z", isDir: false)
        // A second listing of the SAME file with drifted metadata formatting.
        let b = RemoteFile(path: "Drive/With Spaces/clip.mov", name: "clip.mov",
                           size: 10, mimeType: "application/octet-stream",
                           modTime: "2025-01-15T12:00:00.000+00:00", isDir: false)
        XCTAssertEqual(a.id, "Drive/With Spaces/clip.mov")
        XCTAssertEqual(a.id, b.id, "RemoteFile.id must be path-stable across re-listings")
    }

    /// modTime formatting drift (same INSTANT, different string) must NOT count
    /// as a visible change — that drift on real rclone content was the
    /// device-only cause of the list reassigning + scroll snapping to top.
    func testVisiblyEqualIgnoresModTimeFormattingDrift() {
        let fractional = RemoteFile(path: "r/a.jpg", name: "a.jpg", size: 1,
                                    mimeType: "image/jpeg",
                                    modTime: "2025-01-15T12:00:00.000+00:00", isDir: false)
        let plain = RemoteFile(path: "r/a.jpg", name: "a.jpg", size: 1,
                               mimeType: "image/jpeg",
                               modTime: "2025-01-15T12:00:00Z", isDir: false)
        XCTAssertTrue(fractional.visiblyEqual(to: plain),
            "Same instant in different ISO8601 formatting must be visibly equal")
        XCTAssertTrue(RemoteFile.listingsVisiblyEqual([fractional], [plain]))
    }

    /// A genuine change (different size / name / instant / path) MUST be seen,
    /// so real updates still render.
    func testVisiblyEqualDetectsRealChanges() {
        let base = RemoteFile(path: "r/a.jpg", name: "a.jpg", size: 1,
                              mimeType: "image/jpeg",
                              modTime: "2025-01-15T12:00:00Z", isDir: false)
        let biggerSize = RemoteFile(path: "r/a.jpg", name: "a.jpg", size: 2,
                                    mimeType: "image/jpeg",
                                    modTime: "2025-01-15T12:00:00Z", isDir: false)
        let laterInstant = RemoteFile(path: "r/a.jpg", name: "a.jpg", size: 1,
                                      mimeType: "image/jpeg",
                                      modTime: "2025-01-15T12:05:00Z", isDir: false)
        let renamed = RemoteFile(path: "r/b.jpg", name: "b.jpg", size: 1,
                                 mimeType: "image/jpeg",
                                 modTime: "2025-01-15T12:00:00Z", isDir: false)
        XCTAssertFalse(base.visiblyEqual(to: biggerSize))
        XCTAssertFalse(base.visiblyEqual(to: laterInstant))
        XCTAssertFalse(base.visiblyEqual(to: renamed))
        XCTAssertFalse(RemoteFile.listingsVisiblyEqual([base], [base, renamed]),
            "Different counts are never visibly equal")
    }

    /// Bug B (build-867 device fix): the build-865 ScrollViewReader anchor that
    /// re-applied `proxy.scrollTo(...)` was removed because on real hardware it
    /// fought user scrolling (scrolling down snapped back to the top, taking
    /// open menus with it). Scroll survival now rests ENTIRELY on the
    /// reassignment-suppression invariant: when a background refresh returns a
    /// visibly-equal listing, RemoteFilesView must NOT reassign the array, so
    /// the stable `\.path` identities are unchanged and SwiftUI keeps the
    /// ScrollView offset without any programmatic scroll.
    ///
    /// This pins the contract the device fix depends on: a refresh that only
    /// drifts metadata formatting across MANY rows (the real-content case the
    /// simulator couldn't reproduce) is still visibly equal end-to-end, so the
    /// guard holds and nothing re-scrolls. A real content change is still seen.
    func testEqualRefreshNeedsNoReScrollAcrossLargeListing() {
        // A realistic listing: 200 rows.
        let original: [RemoteFile] = (0..<200).map { i in
            RemoteFile(path: "r/file-\(i).jpg", name: "file-\(i).jpg", size: Int64(i + 1),
                       mimeType: "image/jpeg",
                       modTime: "2025-01-15T12:00:00Z", isDir: false)
        }
        // Same instant on every row, re-serialized with fractional seconds +
        // numeric offset, and octet-stream mime drift — exactly the rclone
        // jitter that used to reassign the array on device.
        let refreshed: [RemoteFile] = original.map { f in
            RemoteFile(path: f.path, name: f.name, size: f.size,
                       mimeType: "application/octet-stream",
                       modTime: "2025-01-15T12:00:00.000+00:00", isDir: false)
        }
        XCTAssertTrue(RemoteFile.listingsVisiblyEqual(original, refreshed),
            "A whole-listing metadata-formatting refresh must be visibly equal so the array is NOT reassigned — that is the ONLY thing preserving scroll now that the re-anchor was removed.")
        // Row identities are byte-identical, which is what lets SwiftUI keep
        // the offset with no scrollTo call.
        XCTAssertEqual(original.map(\.id), refreshed.map(\.id))

        // A genuine change (one file grew) breaks visible-equality, so the
        // listing legitimately reassigns and re-renders that row.
        var changed = refreshed
        changed[100] = RemoteFile(path: "r/file-100.jpg", name: "file-100.jpg", size: 99_999,
                                  mimeType: "image/jpeg",
                                  modTime: "2025-01-15T12:00:00Z", isDir: false)
        XCTAssertFalse(RemoteFile.listingsVisiblyEqual(original, changed))
    }
}
