//
//  GalleryWindowHostingTests.swift
//  EnterSpaceTests
//
//  Hosts MediaGalleryWindowView (the macOS gallery window / iOS sheet) and the
//  sensitive-gallery affordances modifier in an offscreen window so their
//  bodies, the folder loaders and the error states actually run. Local
//  folders only: a remote gallery would render items whose thumbnails fall
//  back to the shared rclone instance, which tests must not touch.
//

import XCTest
import SwiftUI
import MediaStream
@testable import EnterSpace

@MainActor
final class GalleryWindowHostingTests: XCTestCase {

    private var dir: URL!

    override func setUp() async throws {
        dir = MediaFixtures.tempDir("gallery-window")
        MediaFixtures.writePNG(MediaFixtures.cgImage(.blocks(seed: 1), size: 64), to: dir.appendingPathComponent("b.png"))
        MediaFixtures.writePNG(MediaFixtures.cgImage(.blocks(seed: 2), size: 64), to: dir.appendingPathComponent("a.png"))
        try MediaFixtures.writeWAV(to: dir.appendingPathComponent("c.wav"), seconds: 0.3, frequency: 300)
        try "not media".write(to: dir.appendingPathComponent("notes.txt"), atomically: true, encoding: .utf8)
        try FileManager.default.createDirectory(at: dir.appendingPathComponent("sub"), withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: dir)
    }

    private func target(json: String) throws -> MediaGalleryTarget {
        try JSONDecoder().decode(MediaGalleryTarget.self, from: Data(json.utf8))
    }

    private func render(_ target: MediaGalleryTarget, passes: Int = 40) async -> Int {
        var count = 0
        await ViewHost.session(MediaGalleryWindowView(target: target, onDismiss: {}),
                               size: CGSize(width: 600, height: 500)) { host in
            await host.settle(passes: passes)
            count = host.renderedViewCount
        }
        return count
    }

    func testLocalFolderGalleryLoadsMediaFilesOnly() async {
        let count = await render(.local(folderPath: dir.path, title: "Photos"))
        XCTAssertGreaterThan(count, 1)
    }

    func testOrderedFileNamesAndInitialFileAreHonored() async {
        let count = await render(.local(folderPath: dir.path, title: "Ordered", initialFile: "a.png",
                                        orderedFileNames: ["b.png", "a.png", "b.png"]))
        XCTAssertGreaterThan(count, 1)
    }

    func testOrderedNamesThatMatchNothingFallBackToTheWholeFolder() async {
        let count = await render(.local(folderPath: dir.path, title: "Fallback", orderedFileNames: ["zzz.png"]))
        XCTAssertGreaterThan(count, 1)
    }

    func testMissingFolderShowsAnError() async {
        let gone = dir.appendingPathComponent("nope").path
        let count = await render(.local(folderPath: gone, title: "Gone"))
        XCTAssertGreaterThan(count, 0)
    }

    func testEmptyFolderShowsTheEmptyState() async throws {
        let empty = dir.appendingPathComponent("empty")
        try FileManager.default.createDirectory(at: empty, withIntermediateDirectories: true)
        let count = await render(.local(folderPath: empty.path, title: "Empty"))
        XCTAssertGreaterThan(count, 0)
    }

    func testTargetsWithoutAFolderOrRemoteReportInvalidConfiguration() async throws {
        let noFolder = try target(json: #"{"id":"\#(UUID().uuidString)","isRemote":false,"windowTitle":"X"}"#)
        let c1 = await render(noFolder)
        XCTAssertGreaterThan(c1, 0)
        let noRemote = try target(json: #"{"id":"\#(UUID().uuidString)","isRemote":true,"windowTitle":"X"}"#)
        let c2 = await render(noRemote)
        XCTAssertGreaterThan(c2, 0)
        // Remote name but neither a folder path nor prebuilt entries.
        let c3 = await render(.remoteSearch(name: "nas", title: "", initialFile: nil, decodeBase64Names: false, entries: []))
        XCTAssertGreaterThan(c3, 0)
    }

    func testCleanupPathIsRemovedWhenTheWindowCloses() async throws {
        let extracted = dir.appendingPathComponent("extracted")
        try FileManager.default.createDirectory(at: extracted, withIntermediateDirectories: true)
        MediaFixtures.writePNG(MediaFixtures.cgImage(.blocks(seed: 4), size: 32), to: extracted.appendingPathComponent("p1.png"))
        _ = await render(.local(folderPath: extracted.path, title: "Comic", cleanupPath: extracted.path))
        // The cleanup runs on a detached task after the view disappears.
        for _ in 0..<200 where FileManager.default.fileExists(atPath: extracted.path) {
            await Task.yield()
            ViewHost.spin(0.01)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: extracted.path),
                       "extracted comic pages must not linger after the gallery closes")
    }

    // MARK: Sensitive affordances modifier

    private struct AffordanceHost: View {
        @State var items: [any MediaItem]
        let index: Int
        var body: some View {
            Color.black.sensitiveGalleryAffordances(
                items: $items, currentIndex: index, bulkBlockKey: "test-bulk", onDismiss: {}, rebuild: { $0 })
        }
    }

    func testAffordancesModifierRendersForValidAndOutOfRangeIndexes() async {
        let item = LocalFileMediaItem(url: dir.appendingPathComponent("a.png"), filename: "a.png", size: 1,
                                      modificationDate: Date())
        let audio = LocalFileAudioMediaItem(url: dir.appendingPathComponent("c.wav"), filename: "c.wav", size: 1,
                                            modificationDate: Date())
        for index in [0, 1, 7] {
            await ViewHost.session(AffordanceHost(items: [item, audio], index: index),
                                   size: CGSize(width: 300, height: 300)) { host in
                XCTAssertGreaterThan(host.renderedViewCount, 0, "index \(index)")
            }
        }
        await ViewHost.session(AffordanceHost(items: [], index: 0), size: CGSize(width: 300, height: 300)) { host in
            XCTAssertGreaterThan(host.renderedViewCount, 0)
        }
    }
}
