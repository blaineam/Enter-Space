//
//  LocalFilesLogicTests.swift
//  EnterSpaceTests
//
//  The pure half of the local file browser (listing, sort / filter, back
//  navigation, duplicate / rename / create, recursive search, kind and format
//  helpers), table-driven over a temp directory built in setUp. Nothing here
//  touches the owner's Documents, App Group or rclone.conf.
//

import UniformTypeIdentifiers
import XCTest
@testable import EnterSpace

final class LocalFilesLogicTests: XCTestCase {

    private typealias File = LocalFilesView.LocalFile
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("local-files-logic-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    private func write(_ relative: String, _ text: String = "x") throws {
        let url = root.appendingPathComponent(relative)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try text.write(to: url, atomically: true, encoding: .utf8)
    }

    private func file(_ name: String, size: Int64 = 1, age: TimeInterval = 0, dir: Bool = false) -> File {
        File(url: root.appendingPathComponent(name), name: name, isDirectory: dir, size: size,
             modificationDate: Date(timeIntervalSince1970: 1_780_000_000 - age))
    }

    // MARK: Listing

    func testListEntriesReportsKindSizeAndHiddenFiles() throws {
        try write("a.txt", "hello")
        try write(".hidden", "h")
        try write("sub/inner.txt", "i")
        let entries = try LocalFilesLogic.listEntries(at: root)
        let byName = Dictionary(uniqueKeysWithValues: entries.map { ($0.name, $0) })
        XCTAssertEqual(Set(byName.keys), ["a.txt", ".hidden", "sub"])
        XCTAssertEqual(byName["a.txt"]?.size, 5)
        XCTAssertEqual(byName["a.txt"]?.isDirectory, false)
        XCTAssertEqual(byName["sub"]?.isDirectory, true)
    }

    func testListEntriesOfAMissingFolderThrows() {
        XCTAssertThrowsError(try LocalFilesLogic.listEntries(at: root.appendingPathComponent("nope")))
    }

    func testListEntriesOfAnEmptyFolderIsEmpty() throws {
        XCTAssertTrue(try LocalFilesLogic.listEntries(at: root).isEmpty)
    }

    // MARK: Filter / sort

    private func names(_ files: [File]) -> [String] { files.map(\.name) }

    private func filtered(_ files: [File], search: String = "", results: [File] = [], searching: Bool = false,
                          hidden: Bool = false, order: LocalFilesView.SortOrder = .name, asc: Bool = true) -> [File] {
        LocalFilesLogic.filteredFiles(files: files, searchText: search, searchResults: results, isSearching: searching,
                                      showHidden: hidden, sortOrder: order, ascending: asc)
    }

    func testSortsByNameIgnoringCaseBothDirections() {
        let files = [file("beta"), file("Alpha"), file("gamma")]
        XCTAssertEqual(names(filtered(files)), ["Alpha", "beta", "gamma"])
        XCTAssertEqual(names(filtered(files, asc: false)), ["gamma", "beta", "Alpha"])
    }

    func testSortsByDateAndSize() {
        let files = [file("old", size: 30, age: 1000), file("new", size: 10, age: 1), file("mid", size: 20, age: 500)]
        XCTAssertEqual(names(filtered(files, order: .date)), ["old", "mid", "new"])
        XCTAssertEqual(names(filtered(files, order: .date, asc: false)), ["new", "mid", "old"])
        XCTAssertEqual(names(filtered(files, order: .size)), ["new", "mid", "old"])
        XCTAssertEqual(names(filtered(files, order: .size, asc: false)), ["old", "mid", "new"])
    }

    func testHiddenFilesAreHiddenUnlessAsked() {
        let files = [file(".env"), file("a")]
        XCTAssertEqual(names(filtered(files)), ["a"])
        XCTAssertEqual(names(filtered(files, hidden: true)), [".env", "a"])
    }

    func testSearchFiltersLocallyWhenNoRecursiveResultsExist() {
        let files = [file("Report.pdf"), file("notes.txt"), file("REPORT-2.txt")]
        XCTAssertEqual(names(filtered(files, search: "report")), ["REPORT-2.txt", "Report.pdf"])
    }

    func testSearchPrefersRecursiveResultsWhenPresentOrSearching() {
        let files = [file("here.txt")]
        let deep = [file("deep/found.txt")]
        XCTAssertEqual(names(filtered(files, search: "found", results: deep)), ["deep/found.txt"])
        // Still searching with nothing found yet: show the (empty) result set, not the local list.
        XCTAssertEqual(names(filtered(files, search: "here", results: [], searching: true)), [])
    }

    // MARK: Navigation

    func testPathComponentsStopAtTheHomeRoot() {
        let home = root.appendingPathComponent("Home")
        let deep = home.appendingPathComponent("a/b/c")
        let parts = LocalFilesLogic.pathComponents(path: deep, homeURL: home, stopPaths: [home.path])
        XCTAssertEqual(parts.map(\.name), ["Home", "a", "b", "c"])
        XCTAssertEqual(parts.first?.url, home)
        XCTAssertEqual(parts.last?.url, deep)
    }

    func testPathComponentsAtHomeAreJustHome() {
        let home = root.appendingPathComponent("Home")
        let parts = LocalFilesLogic.pathComponents(path: home, homeURL: home, stopPaths: [home.path, nil])
        XCTAssertEqual(parts.map(\.name), ["Home"])
    }

    func testBackClosesAtTheRootAndClimbsOtherwise() {
        let rootURL = root.appendingPathComponent("R")
        XCTAssertEqual(LocalFilesLogic.backTarget(path: rootURL, rootURL: rootURL), .close)
        let child = rootURL.appendingPathComponent("a/b")
        guard case .go(let parent) = LocalFilesLogic.backTarget(path: child, rootURL: rootURL) else { return XCTFail("expected .go") }
        XCTAssertEqual(parent.standardizedFileURL.path, rootURL.appendingPathComponent("a").path)
        // A folder outside the root (parent shorter than the root) snaps back to the root.
        let outside = URL(fileURLWithPath: "/x")
        XCTAssertEqual(LocalFilesLogic.backTarget(path: outside, rootURL: rootURL), .go(rootURL))
    }

    // MARK: File operations

    func testDuplicateNamesWalkPastExistingCopies() throws {
        try write("doc.txt")
        let first = LocalFilesLogic.generateDuplicateName(for: root.appendingPathComponent("doc.txt"))
        XCTAssertEqual(first.lastPathComponent, "doc copy.txt")
        try write("doc copy.txt")
        XCTAssertEqual(LocalFilesLogic.generateDuplicateName(for: root.appendingPathComponent("doc.txt")).lastPathComponent,
                       "doc copy 2.txt")
        try write("noext")
        XCTAssertEqual(LocalFilesLogic.generateDuplicateName(for: root.appendingPathComponent("noext")).lastPathComponent,
                       "noext copy")
        try write("noext copy")
        XCTAssertEqual(LocalFilesLogic.generateDuplicateName(for: root.appendingPathComponent("noext")).lastPathComponent,
                       "noext copy 2")
    }

    func testDuplicateCopiesFilesAndFolders() throws {
        try write("a.txt", "payload")
        try write("dir/x.txt", "inner")
        let fileCopy = try LocalFilesLogic.duplicate(root.appendingPathComponent("a.txt"))
        XCTAssertEqual(try String(contentsOf: fileCopy, encoding: .utf8), "payload")
        let dirCopy = try LocalFilesLogic.duplicate(root.appendingPathComponent("dir"))
        XCTAssertEqual(dirCopy.lastPathComponent, "dir copy")
        XCTAssertEqual(try String(contentsOf: dirCopy.appendingPathComponent("x.txt"), encoding: .utf8), "inner")
        XCTAssertThrowsError(try LocalFilesLogic.duplicate(root.appendingPathComponent("missing")))
    }

    func testRenameMovesTheFileAndIgnoresNoOps() throws {
        try write("old.txt", "data")
        let old = root.appendingPathComponent("old.txt")
        XCTAssertNil(try LocalFilesLogic.rename(old, to: ""))
        XCTAssertNil(try LocalFilesLogic.rename(old, to: "old.txt"))
        let renamed = try XCTUnwrap(try LocalFilesLogic.rename(old, to: "new.txt"))
        XCTAssertEqual(renamed.lastPathComponent, "new.txt")
        XCTAssertFalse(FileManager.default.fileExists(atPath: old.path))
        XCTAssertEqual(try String(contentsOf: renamed, encoding: .utf8), "data")
    }

    func testRenameOntoAnExistingNameThrows() throws {
        try write("a.txt"); try write("b.txt")
        XCTAssertThrowsError(try LocalFilesLogic.rename(root.appendingPathComponent("a.txt"), to: "b.txt"))
    }

    func testCreateFolderRefusesNestedAndDuplicateNames() throws {
        try LocalFilesLogic.createFolder(named: "fresh", in: root)
        var isDir: ObjCBool = false
        XCTAssertTrue(FileManager.default.fileExists(atPath: root.appendingPathComponent("fresh").path, isDirectory: &isDir))
        XCTAssertTrue(isDir.boolValue)
        XCTAssertThrowsError(try LocalFilesLogic.createFolder(named: "fresh", in: root))
        XCTAssertThrowsError(try LocalFilesLogic.createFolder(named: "a/b", in: root))
    }

    func testCreateEmptyFileOutcomes() throws {
        XCTAssertEqual(try LocalFilesLogic.createEmptyFile(named: "   ", in: root), .emptyName)
        let created = try LocalFilesLogic.createEmptyFile(named: "  .env  ", in: root)
        guard case .created(let url) = created else { return XCTFail("\(created)") }
        XCTAssertEqual(url.lastPathComponent, ".env")
        XCTAssertEqual(try Data(contentsOf: url).count, 0)
        XCTAssertEqual(try LocalFilesLogic.createEmptyFile(named: ".env", in: root), .alreadyExists(".env"))
        XCTAssertThrowsError(try LocalFilesLogic.createEmptyFile(named: "no/such/dir.txt", in: root))
    }

    func testRcloneConfigDetection() {
        // The app's Documents URL carries a trailing slash, as does a parent URL.
        let docs = URL(fileURLWithPath: "/docs/", isDirectory: true)
        let config = URL(fileURLWithPath: "/elsewhere/rclone.conf")
        XCTAssertTrue(LocalFilesLogic.isRcloneConfig(config, configPath: config, documentsPath: docs))
        XCTAssertTrue(LocalFilesLogic.isRcloneConfig(docs.appendingPathComponent("rclone.conf"), configPath: config, documentsPath: docs))
        XCTAssertFalse(LocalFilesLogic.isRcloneConfig(docs.appendingPathComponent("other.conf"), configPath: config, documentsPath: docs))
        XCTAssertFalse(LocalFilesLogic.isRcloneConfig(URL(fileURLWithPath: "/x/rclone.conf"), configPath: config, documentsPath: docs))
        XCTAssertFalse(LocalFilesLogic.isRcloneConfig(URL(fileURLWithPath: "/x/rclone.conf"), configPath: config, documentsPath: nil))
    }

    // MARK: Import / paste / drop

    func testWriteDataReplacesAnExistingFile() throws {
        try write("note.txt", "old")
        let url = try LocalFilesLogic.writeData(Data("new".utf8), named: "note.txt", in: root)
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), "new")
        let fresh = try LocalFilesLogic.writeData(Data("x".utf8), named: "fresh.bin", in: root)
        XCTAssertEqual(fresh.lastPathComponent, "fresh.bin")
        XCTAssertThrowsError(try LocalFilesLogic.writeData(Data(), named: "a.txt", in: root.appendingPathComponent("missing")))
    }

    func testImportFileCopiesAndOverwrites() throws {
        let outside = root.appendingPathComponent("outside"); let dest = root.appendingPathComponent("dest")
        try FileManager.default.createDirectory(at: dest, withIntermediateDirectories: true)
        try write("outside/a.txt", "from outside")
        try write("dest/a.txt", "stale")
        let source = outside.appendingPathComponent("a.txt")
        let imported = try LocalFilesLogic.importFile(from: source, into: dest)
        XCTAssertEqual(imported.lastPathComponent, "a.txt")
        XCTAssertEqual(try String(contentsOf: imported, encoding: .utf8), "from outside")
        XCTAssertTrue(FileManager.default.fileExists(atPath: source.path), "importing copies, never moves")
        XCTAssertThrowsError(try LocalFilesLogic.importFile(from: outside.appendingPathComponent("nope.txt"), into: dest))
    }

    func testPasteCopiesOrMovesAndRefusesToOverwrite() throws {
        let dest = root.appendingPathComponent("dest")
        try FileManager.default.createDirectory(at: dest, withIntermediateDirectories: true)
        try write("src/c.txt", "copy me"); try write("src/m.txt", "move me")
        let copied = try LocalFilesLogic.pasteLocal(sourcePath: root.appendingPathComponent("src/c.txt").path, name: "c.txt", into: dest, copy: true)
        XCTAssertTrue(FileManager.default.fileExists(atPath: copied.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: root.appendingPathComponent("src/c.txt").path))
        let moved = try LocalFilesLogic.pasteLocal(sourcePath: root.appendingPathComponent("src/m.txt").path, name: "m.txt", into: dest, copy: false)
        XCTAssertTrue(FileManager.default.fileExists(atPath: moved.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("src/m.txt").path))
        XCTAssertThrowsError(try LocalFilesLogic.pasteLocal(sourcePath: root.appendingPathComponent("src/c.txt").path, name: "c.txt", into: dest, copy: true),
                             "a second paste of the same name must not clobber the first")
    }

    func testDroppedFileURLAcceptsAURLOrItsDataRepresentation() {
        let url = URL(fileURLWithPath: "/tmp/dropped file.txt")
        XCTAssertEqual(LocalFilesLogic.droppedFileURL(from: url), url)
        XCTAssertEqual(LocalFilesLogic.droppedFileURL(from: url.dataRepresentation), url)
        // The shape iOS delivers: a property list led by the URL string.
        let list = try! PropertyListSerialization.data(
            fromPropertyList: [url.absoluteString, "", [String: String]()] as [Any], format: .binary, options: 0)
        XCTAssertEqual(LocalFilesLogic.droppedFileURL(from: list), url)
        XCTAssertNil(LocalFilesLogic.droppedFileURL(from: "a string"))
        XCTAssertNil(LocalFilesLogic.droppedFileURL(from: nil))
    }

    func testDroppedDataNames() {
        let now = Date(timeIntervalSince1970: 1_780_000_000)
        XCTAssertEqual(LocalFilesLogic.droppedDataName(suggestedName: "photo", typeIdentifier: "public.jpeg", now: now), "photo.jpeg")
        XCTAssertEqual(LocalFilesLogic.droppedDataName(suggestedName: "report.pdf", typeIdentifier: "public.jpeg", now: now), "report.pdf")
        XCTAssertEqual(LocalFilesLogic.droppedDataName(suggestedName: nil, typeIdentifier: "public.png", now: now), "Dropped File 1780000000.png")
        XCTAssertEqual(LocalFilesLogic.droppedDataName(suggestedName: "blob", typeIdentifier: "com.example.not-a-type", now: now), "blob.dat")
    }

    // MARK: Media gallery

    func testMediaFilesAndItems() {
        let listing = [file("a.png"), file("b.txt"), file("c.mp3"), file("d.mov"), file("sub.png", dir: true)]
        let media = LocalFilesLogic.mediaFiles(in: listing)
        XCTAssertEqual(names(media), ["a.png", "c.mp3", "d.mov"])
        let items = LocalFilesLogic.mediaItems(for: media)
        XCTAssertEqual(items.count, 3)
        XCTAssertTrue(items[0] is LocalFileMediaItem)
        XCTAssertTrue(items[1] is LocalFileAudioMediaItem)
        XCTAssertTrue(items[2] is LocalFileMediaItem)
    }

    // MARK: Search

    @MainActor
    func testRecursiveSearchFindsMatchesInSubfoldersAndSkipsHiddenAndDirectories() async throws {
        try write("top/Report.txt")
        try write("top/deep/er/report-final.md")
        try write("top/deep/other.txt")
        try write(".hidden/report.txt")
        try write("reportdir/keep.txt")
        var found: [String] = []
        try await LocalFilesLogic.recursiveSearch(at: root, for: "REPORT") { found.append($0.name) }
        XCTAssertEqual(Set(found), ["Report.txt", "report-final.md"])
    }

    @MainActor
    func testRecursiveSearchOfAMissingFolderThrowsAndACancelledSearchStops() async throws {
        do {
            try await LocalFilesLogic.recursiveSearch(at: root.appendingPathComponent("nope"), for: "x") { _ in }
            XCTFail("expected a throw")
        } catch {}
        try write("a/report.txt")
        var count = 0
        let task = Task { @MainActor in
            withUnsafeCurrentTask { $0?.cancel() }
            try await LocalFilesLogic.recursiveSearch(at: root, for: "report") { _ in count += 1 }
        }
        try await task.value
        XCTAssertEqual(count, 0)
    }

    // MARK: Classification

    func testIconsByExtension() {
        let table: [(String, String)] = [
            ("a.txt", "doc.text"), ("b.SWIFT", "doc.text"), ("c.pdf", "doc.fill"), ("d.PNG", "photo"),
            ("e.mov", "video"), ("f.flac", "music.note"), ("g.7z", "doc.zipper"), ("h.log", "list.bullet.rectangle"),
            ("i.unknown", "doc"), ("noext", "doc")
        ]
        for (name, icon) in table { XCTAssertEqual(LocalFilesLogic.iconForFile(name), icon, name) }
    }

    func testBinaryClassification() {
        for name in ["a.png", "b.MP4", "c.zip", "d.pdf", "e.sqlite", "f.ttf", "g.psd", "h.jar", "i.dat"] {
            XCTAssertTrue(LocalFilesLogic.isBinaryFile(name), name)
        }
        for name in ["a.txt", "README", "b.swift", "c.json", "Makefile", ".gitignore"] {
            XCTAssertFalse(LocalFilesLogic.isBinaryFile(name), name)
        }
    }

    func testMediaClassification() {
        for name in ["a.jpg", "b.MOV", "c.mp3", "d.caf", "e.svg", "f.mkv"] {
            XCTAssertTrue(LocalFilesLogic.isMediaFile(name), name)
        }
        for name in ["a.txt", "b.pdf", "c"] { XCTAssertFalse(LocalFilesLogic.isMediaFile(name), name) }
        XCTAssertTrue(LocalFilesLogic.isAudioFile("a.opus"))
        XCTAssertFalse(LocalFilesLogic.isAudioFile("a.mp4"))
    }

    // MARK: Formatting

    func testFileSizeFormatting() {
        XCTAssertFalse(LocalFilesLogic.formatFileSize(0).isEmpty)
        XCTAssertTrue(LocalFilesLogic.formatFileSize(1_500_000).contains("MB"))
        XCTAssertTrue(LocalFilesLogic.formatFileSize(2_000).contains("KB"))
    }

    func testDateFormattingUsesTimeForTodayAndRelativeTextOtherwise() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        let now = Date(timeIntervalSince1970: 1_780_000_000)
        let today = LocalFilesLogic.formatDate(now.addingTimeInterval(-60), now: now, calendar: calendar)
        XCTAssertFalse(today.contains("ago"), today)
        let older = LocalFilesLogic.formatDate(now.addingTimeInterval(-3 * 86_400), now: now, calendar: calendar)
        XCTAssertTrue(older.contains("3") || older.lowercased().contains("ago"), older)
        // The no-argument form (what the view calls) renders something non-empty.
        XCTAssertFalse(LocalFilesLogic.formatDate(Date()).isEmpty)
    }
}
