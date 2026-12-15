//
//  LocalFilesDropTests.swift
//  EnterSpaceTests
//
//  Dropping items on the local browser: file URLs are copied in (whether the
//  provider hands over a URL or, as Finder does, the URL's data), raw data is
//  written under a derived name, and one bad item never stops the rest. A
//  dropped file URL delivered as data used to be written out as a file of URL
//  text instead of being copied.
//

import UniformTypeIdentifiers
import XCTest
@testable import EnterSpace

@MainActor
final class LocalFilesDropTests: XCTestCase {

    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("local-files-drop-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: root.appendingPathComponent("dest"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: root.appendingPathComponent("out"), withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    /// Dragging a row out of App Documents did nothing: the provider offered a
    /// file representation typed `public.file-url`, i.e. "a file whose content
    /// is a URL", which Finder and every other receiver decline. It has to
    /// offer the file under its real type, and its URL.
    func testDragProviderOffersTheFileItselfAndItsURL() async throws {
        let fileURL = root.appendingPathComponent("out/notes.txt")
        try "dragged".write(to: fileURL, atomically: true, encoding: .utf8)

        let provider = LocalFilesLogic.dragProvider(for: fileURL)

        XCTAssertTrue(provider.hasItemConformingToTypeIdentifier(UTType.plainText.identifier),
                      "registered: \(provider.registeredTypeIdentifiers)")
        XCTAssertTrue(provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier))
        XCTAssertFalse(provider.registeredTypeIdentifiers.isEmpty)

        let contents: String = try await withCheckedThrowingContinuation { continuation in
            _ = provider.loadFileRepresentation(forTypeIdentifier: UTType.plainText.identifier) { url, error in
                if let url, let text = try? String(contentsOf: url, encoding: .utf8) {
                    continuation.resume(returning: text)
                } else {
                    continuation.resume(throwing: error ?? NSError(domain: "test", code: 2))
                }
            }
        }
        XCTAssertEqual(contents, "dragged")

        // And what it hands over is something this app's own drop path takes.
        let dest = root.appendingPathComponent("dest")
        let outcome = await LocalFilesLogic.ingestDropped(providers: [provider], into: dest)
        XCTAssertTrue(outcome.errors.isEmpty, "\(outcome.errors)")
        XCTAssertEqual(try String(contentsOf: dest.appendingPathComponent("notes.txt"), encoding: .utf8), "dragged")
    }

    func testDragProviderOffersAFolderAsAFolder() throws {
        let folder = root.appendingPathComponent("out/Album", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let provider = LocalFilesLogic.dragProvider(for: folder)
        XCTAssertTrue(provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier))
        XCTAssertFalse(provider.registeredTypeIdentifiers.contains { $0.hasPrefix("dyn.") },
                       "a folder must not be offered as a file of an invented type: "
                       + "\(provider.registeredTypeIdentifiers)")
    }

    func testDroppingADraggedFolderCopiesItWhole() async throws {
        let folder = root.appendingPathComponent("out/Album", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try "track".write(to: folder.appendingPathComponent("one.txt"), atomically: true, encoding: .utf8)

        let dest = root.appendingPathComponent("dest")
        let outcome = await LocalFilesLogic.ingestDropped(
            providers: [LocalFilesLogic.dragProvider(for: folder)], into: dest)
        XCTAssertTrue(outcome.errors.isEmpty, "\(outcome.errors)")
        XCTAssertEqual(try String(contentsOf: dest.appendingPathComponent("Album/one.txt"), encoding: .utf8), "track")
    }

    @MainActor
    func testIngestDroppedCopiesFilesWritesDataAndReportsFailures() async throws {
        let dest = root.appendingPathComponent("dest")
        let fileURL = root.appendingPathComponent("out/dropped.txt")
        try "dropped".write(to: fileURL, atomically: true, encoding: .utf8)

        // What Finder hands over: the file URL as its data representation.
        func fileURLProvider(_ url: URL) -> NSItemProvider {
            let provider = NSItemProvider()
            provider.registerDataRepresentation(forTypeIdentifier: UTType.fileURL.identifier, visibility: .all) { completion in
                completion(url.dataRepresentation, nil)
                return nil
            }
            return provider
        }
        let fileProvider = fileURLProvider(fileURL)
        let dataProvider = NSItemProvider()
        dataProvider.registerDataRepresentation(forTypeIdentifier: UTType.plainText.identifier, visibility: .all) { completion in
            completion(Data("raw".utf8), nil)
            return nil
        }
        dataProvider.suggestedName = "scrap"
        let failing = NSItemProvider()
        failing.registerDataRepresentation(forTypeIdentifier: UTType.data.identifier, visibility: .all) { completion in
            completion(nil, NSError(domain: "test", code: 1))
            return nil
        }
        let missingURL = fileURLProvider(root.appendingPathComponent("out/not-there.txt"))

        let outcome = await LocalFilesLogic.ingestDropped(providers: [fileProvider, dataProvider, failing, missingURL], into: dest)
        XCTAssertEqual(outcome.copiedFiles.map(\.lastPathComponent), ["dropped.txt"], "\(outcome.errors) \(outcome.writtenFiles)")
        XCTAssertEqual(try String(contentsOf: dest.appendingPathComponent("dropped.txt"), encoding: .utf8), "dropped",
                       "the file's own bytes, not text describing its location")
        XCTAssertEqual(outcome.writtenFiles.map(\.lastPathComponent), ["scrap.txt"])
        XCTAssertEqual(try String(contentsOf: dest.appendingPathComponent("scrap.txt"), encoding: .utf8), "raw")
        XCTAssertEqual(outcome.errors.count, 2, "the failing provider and the vanished file are reported, the rest still land")
    }

}
