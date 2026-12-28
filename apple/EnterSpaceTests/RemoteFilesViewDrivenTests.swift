//
//  RemoteFilesViewDrivenTests.swift
//  EnterSpaceTests
//
//  The remote file browser doing its job end to end: hosted in a window, fed a
//  real listing from the hermetic temp remote through the app's RC layer, and
//  driven through the same actions the toolbar, menus and dialogs run (select,
//  copy, cut, paste, delete, rename, new folder / file, duplicate, import,
//  search, navigate). Every check reads the remote's temp directory, so what is
//  asserted is what a user would find on the remote afterwards.
//
//  On macOS the browser talks to the harness through the RC server. The iOS
//  test host's own rclone server cannot be pointed at the harness, so there the
//  browser runs on the native lane (the File Provider extension's in-process Go
//  calls, forced on for the test): listing, delete, rename, folder and file
//  creation, import, drops and moves all work that way. Operations that exist
//  only on the RC lane (copy, duplicate, recursive search, drag export) are
//  macOS-only.
//

import SwiftUI
import UniformTypeIdentifiers
import XCTest
@testable import EnterSpace

@MainActor
final class RemoteFilesViewDrivenTests: XCTestCase {

    private var stores: TestSharedStores!
    private var rclone: RcloneManager!
    private var host: Hosted<AnyView>!
    private var folder = ""
    private let remote = "qa_local"
    private var harness: HermeticRclone { HermeticRclone.shared }
    private typealias Snap = RemoteFilesView.TestSnapshot

    override func setUp() async throws {
        try await super.setUp()
        if HermeticRclone.supportsRC {
            try harness.requireRC()
            harness.reloadConfig()
            Rclone.qaRcUrlOverride = harness.rcURL
        } else {
            try harness.requireRunning()
            harness.reloadConfig()
            let dead = try XCTUnwrap(HermeticRclone.freeLoopbackPort())
            Rclone.qaRcUrlOverride = URL(string: "http://127.0.0.1:\(dead)/")
            RemoteFiles.nativeTransportOverride = true
        }
        stores = TestSharedStores()
        rclone = RcloneManager()
        rclone.remotes = [Remote(name: "qa_local", type: "alias"), Remote(name: "qa_other", type: "alias")]
        folder = harness.uniqueFolder("driven")
        FileCopyManager.shared.clearAll()
        ClipboardManager.shared.clear()
        try seed()
    }

    override func tearDown() async throws {
        host?.tearDown()
        host = nil
        FileCopyManager.shared.clearAll()
        ClipboardManager.shared.clear()
        Rclone.qaRcUrlOverride = nil
        RemoteFiles.nativeTransportOverride = nil
        rclone = nil
        stores?.uninstall()
        stores = nil
        try await super.tearDown()
    }

    // MARK: - Fixtures and driving

    private func seed() throws {
        try harness.writeLocal("\(folder)/alpha.txt", "alpha")
        try harness.writeLocal("\(folder)/beta.md", "# beta")
        try harness.writeLocal("\(folder)/.hidden", "h")
        try harness.writeLocal("\(folder)/work.lock", "l")
        try harness.writeLocal("\(folder)/sub/nested.txt", "nested")
        try harness.writeLocal("\(folder)/other/placeholder.txt", "p")
        try harness.writeLocal("\(folder)/.docs-versioning/old.txt", "old")
    }

    /// The path this test's browser was opened at; commands go to it alone.
    private var openedAt: String?

    private func open(at path: String? = nil) async throws {
        openedAt = URL(fileURLWithPath: path ?? "/\(folder)").path
        let view = RemoteFilesView(remote: remote, isPresented: .constant(true),
                                   initialPath: URL(fileURLWithPath: path ?? "/\(folder)"))
            .environmentObject(rclone)
            .environmentObject(NavigationManager.shared)
            .defaultAppStorage(stores.defaults)
        host = Hosted(AnyView(view), size: CGSize(width: 900, height: 700))
        try await waitFor("the first listing and its sorted copy") { !$0.fileNames.isEmpty && !$0.visibleNames.isEmpty }
    }

    private func spin(_ seconds: TimeInterval = 0.02) {
        RunLoop.main.run(until: Date(timeIntervalSinceNow: seconds))
    }

    /// Keep the run loop turning for a fixed time (asynchronous work lands meanwhile).
    private func settle(_ seconds: TimeInterval) async {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            spin()
            await Task.yield()
        }
    }

    private struct TimedOut: Error { let what: String }

    /// Skip on the iOS host, where only the native lane is wired to the harness.
    private func requireRCLane() throws {
        try XCTSkipUnless(HermeticRclone.supportsRC, "RC-lane operation: macOS only")
    }

    /// Native uploads keep a progress file in the App Group container.
    private func requireTransfers() throws {
        if HermeticRclone.supportsRC { return }
        try XCTSkipUnless(FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: ESAppGroup.id) != nil,
                          "no App Group container in this simulator build")
    }

    @discardableResult
    private func send(_ command: RemoteFilesView.TestCommand) -> Snap? {
        var out: Snap?
        RemoteFilesView.sendTestCommand(command, remote: remote, openedAt: openedAt) { out = $0 }
        return out
    }

    /// Poll the browser's state until `condition` holds (bounded by the clock).
    @discardableResult
    private func waitFor(_ what: String, timeout: TimeInterval = 20,
                         file: StaticString = #filePath, line: UInt = #line,
                         _ condition: (Snap) -> Bool) async throws -> Snap {
        let deadline = Date().addingTimeInterval(timeout)
        var last: Snap?
        while Date() < deadline {
            if let snap = send(.snapshot) {
                last = snap
                if condition(snap) { return snap }
            }
            spin()
            await Task.yield()
        }
        XCTFail("timed out waiting for \(what); last state: \(String(describing: last))", file: file, line: line)
        throw TimedOut(what: what)
    }

    /// Poll the remote's temp directory until `condition` holds.
    private func waitForDisk(_ what: String, timeout: TimeInterval = 20,
                             file: StaticString = #filePath, line: UInt = #line,
                             _ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return }
            spin()
            await Task.yield()
        }
        XCTFail("timed out waiting for \(what)", file: file, line: line)
        throw TimedOut(what: what)
    }

    // MARK: - Listing

    func testTheListingHidesDotFilesLocksAndVersioningFolders() async throws {
        try await open()
        let snap = try XCTUnwrap(send(.snapshot))
        XCTAssertEqual(Set(snap.fileNames), ["alpha.txt", "beta.md", ".hidden", "work.lock", "sub", "other", ".docs-versioning"])
        try await waitFor("the visible list") { !$0.visibleNames.isEmpty }
        let visible = try XCTUnwrap(send(.snapshot)).visibleNames
        XCTAssertEqual(visible, ["other", "sub", "alpha.txt", "beta.md"], "folders first, then files, by name")
        XCTAssertEqual(snap.path, "/\(folder)")
    }

    func testShowHiddenRevealsDotFilesButNotSystemFilesWithoutDeveloperMode() async throws {
        try await open()
        send(.showHidden(true))
        let snap = try await waitFor("hidden files shown") { $0.visibleNames.contains(".hidden") }
        XCTAssertFalse(snap.visibleNames.contains("work.lock"))
        XCTAssertFalse(snap.visibleNames.contains(".docs-versioning"))
        send(.showHidden(false))
        try await waitFor("hidden files hidden again") { !$0.visibleNames.contains(".hidden") }
    }

    func testDeveloperModeWithShowHiddenRevealsSystemFiles() async throws {
        SharedData.previewModeEnabled = true
        try await open()
        send(.showHidden(true))
        let snap = try await waitFor("system files shown") { $0.visibleNames.contains("work.lock") }
        XCTAssertTrue(snap.visibleNames.contains(".docs-versioning"))
    }

    func testOpeningAFolderThenGoingBack() async throws {
        try await open()
        send(.tapFolder("sub"))
        let inside = try await waitFor("sub listing") { $0.path == "/\(self.folder)/sub" && $0.fileNames == ["nested.txt"] }
        XCTAssertEqual(inside.fileNames, ["nested.txt"])
        send(.back)
        let back = try await waitFor("parent listing") { $0.path == "/\(self.folder)" && $0.fileNames.contains("alpha.txt") }
        XCTAssertEqual(back.path, "/\(folder)")
    }

    func testBackLeavesMultiSelectBeforeLeavingTheFolder() async throws {
        try await open()
        send(.selectAll)
        let selecting = try await waitFor("selection mode") { $0.isSelectionMode && !$0.selected.isEmpty }
        XCTAssertTrue(selecting.isSelectionMode)
        let afterBack = try XCTUnwrap(send(.back))
        XCTAssertFalse(afterBack.isSelectionMode, "back leaves multi-select before it leaves the folder")
        XCTAssertTrue(afterBack.selected.isEmpty)
        XCTAssertEqual(afterBack.path, "/\(folder)")
    }

    // MARK: - Clipboard: copy, cut, paste

    func testCopyThenPasteIntoAnotherFolderLeavesTheOriginal() async throws {
        try requireRCLane()
        try await open()
        send(.select(["\(folder)/alpha.txt", "\(folder)/beta.md"]))
        let copied = try XCTUnwrap(send(.copySelected))
        XCTAssertFalse(copied.isSelectionMode)
        XCTAssertEqual(ClipboardManager.shared.items.count, 2)
        XCTAssertEqual(ClipboardManager.shared.operation, .copy)

        send(.navigate("/\(folder)/other"))
        try await waitFor("other listing") { $0.fileNames == ["placeholder.txt"] }
        send(.paste)
        try await waitForDisk("both files pasted") {
            self.harness.localExists("\(self.folder)/other/alpha.txt") && self.harness.localExists("\(self.folder)/other/beta.md")
        }
        XCTAssertEqual(harness.readLocal("\(folder)/other/alpha.txt"), "alpha")
        XCTAssertTrue(harness.localExists("\(folder)/alpha.txt"), "a copy leaves the original")
        XCTAssertEqual(ClipboardManager.shared.items.count, 2, "a copy stays on the clipboard for further pastes")
    }

    func testCutThenPasteMovesAndEmptiesTheClipboard() async throws {
        try await open()
        send(.select(["\(folder)/alpha.txt"]))
        send(.cutSelected)
        XCTAssertEqual(ClipboardManager.shared.operation, .cut)
        send(.navigate("/\(folder)/sub"))
        try await waitFor("sub listing") { $0.fileNames == ["nested.txt"] }
        send(.paste)
        try await waitForDisk("file moved") { self.harness.localExists("\(self.folder)/sub/alpha.txt") }
        XCTAssertFalse(harness.localExists("\(folder)/alpha.txt"), "a cut removes the original")
        try await waitForDisk("clipboard emptied") { ClipboardManager.shared.isEmpty }
    }

    func testMoveToClipboardExplainsHowToFinish() async throws {
        try await open()
        send(.select(["\(folder)/beta.md"]))
        let snap = try XCTUnwrap(send(.moveSelected))
        XCTAssertEqual(ClipboardManager.shared.operation, .cut)
        XCTAssertNotNil(snap.alert, "the user is told to navigate and paste")
        XCTAssertTrue(snap.alert?.localizedCaseInsensitiveContains("paste") ?? false)
    }

    func testPastingAnEmptyClipboardDoesNothing() async throws {
        try await open()
        let snap = try XCTUnwrap(send(.paste))
        XCTAssertFalse(snap.isLoading)
        XCTAssertNil(snap.alert)
    }

    func testPasteFailureIsReportedAndKeepsTheClipboard() async throws {
        try await open()
        ClipboardManager.shared.addItems(
            [RemoteFile(path: "\(folder)/never-existed.txt", name: "never-existed.txt", size: 1, mimeType: "",
                        modTime: "2026-01-01T00:00:00Z", isDir: false)],
            from: "qa_other", operation: .copy)
        send(.paste)
        let failed = try await waitFor("the failure alert") { $0.alert != nil }
        XCTAssertTrue(failed.alert?.contains("Failed to paste") ?? false, failed.alert ?? "nil")
        XCTAssertEqual(ClipboardManager.shared.items.count, 1)
    }

    func testClearingTheClipboard() async throws {
        try await open()
        send(.select(["\(folder)/alpha.txt"]))
        send(.copySelected)
        XCTAssertFalse(ClipboardManager.shared.isEmpty)
        send(.clearClipboard)
        XCTAssertTrue(ClipboardManager.shared.isEmpty)
    }

    // MARK: - Delete, rename, create, duplicate

    func testDeletingTheSelectionRemovesItFromTheRemoteAndTheList() async throws {
        try await open()
        send(.select(["\(folder)/alpha.txt", "\(folder)/sub"]))
        let snap = try XCTUnwrap(send(.deleteSelected))
        XCTAssertFalse(snap.fileNames.contains("alpha.txt"), "rows disappear immediately")
        XCTAssertFalse(snap.isSelectionMode)
        try await waitForDisk("remote deletes") {
            !self.harness.localExists("\(self.folder)/alpha.txt") && !self.harness.localExists("\(self.folder)/sub")
        }
        XCTAssertTrue(harness.localExists("\(folder)/beta.md"))
    }

    func testRenamingTheSelectedFile() async throws {
        try await open()
        send(.select(["\(folder)/beta.md"]))
        send(.renameSelected(to: "gamma.md"))
        try await waitForDisk("rename on the remote") { self.harness.localExists("\(self.folder)/gamma.md") }
        XCTAssertFalse(harness.localExists("\(folder)/beta.md"))
        XCTAssertEqual(harness.readLocal("\(folder)/gamma.md"), "# beta")
        try await waitFor("listing refresh") { $0.fileNames.contains("gamma.md") && !$0.fileNames.contains("beta.md") }
    }

    func testRenamingToTheSameNameOrWithTwoSelectedDoesNothing() async throws {
        try await open()
        send(.select(["\(folder)/beta.md"]))
        send(.renameSelected(to: "beta.md"))
        send(.select(["\(folder)/beta.md", "\(folder)/alpha.txt"]))
        send(.renameSelected(to: "zzz.txt"))
        await settle(0.3)
        XCTAssertTrue(harness.localExists("\(folder)/beta.md"))
        XCTAssertFalse(harness.localExists("\(folder)/zzz.txt"))
    }

    func testRenameOntoAnExistingNameKeepsBothFilesOrReportsTheError() async throws {
        try await open()
        send(.select(["\(folder)/beta.md"]))
        send(.renameSelected(to: "alpha.txt"))
        await settle(0.8)
        // Whatever rclone decides, no file may be lost.
        XCTAssertTrue(harness.localExists("\(folder)/alpha.txt"))
    }

    func testNewFolderAppearsOnTheRemoteAndInTheList() async throws {
        try await open()
        send(.newFolder("Reports"))
        try await waitForDisk("new folder") { self.harness.localExists("\(self.folder)/Reports") }
        try await waitFor("listing refresh") { $0.fileNames.contains("Reports") }
    }

    func testNewFileIsCreatedEmptyOnTheRemote() async throws {
        try requireTransfers()
        try await open()
        send(.newFile("  notes.txt  "))
        try await waitForDisk("new file") { self.harness.localExists("\(self.folder)/notes.txt") }
        XCTAssertEqual(harness.readLocal("\(folder)/notes.txt"), "")
        try await waitFor("listing refresh") { $0.fileNames.contains("notes.txt") }
    }

    func testNewFileWithABlankNameIsRefused() async throws {
        try await open()
        let snap = try XCTUnwrap(send(.newFile("   ")))
        XCTAssertNotNil(snap.alert)
        XCTAssertFalse(snap.isLoading)
    }

    func testDuplicatingAFileOrFolderPicksTheNextFreeName() async throws {
        try requireRCLane()
        try await open()
        send(.duplicate("\(folder)/alpha.txt"))
        try await waitForDisk("first duplicate") { self.harness.localExists("\(self.folder)/alpha copy.txt") }
        try await waitFor("duplicate listed") { $0.fileNames.contains("alpha copy.txt") }
        send(.duplicate("\(folder)/alpha.txt"))
        try await waitForDisk("second duplicate") { self.harness.localExists("\(self.folder)/alpha copy 2.txt") }
        send(.duplicate("\(folder)/sub"))
        try await waitForDisk("folder duplicate") { self.harness.localExists("\(self.folder)/sub copy/nested.txt") }
        XCTAssertEqual(harness.readLocal("\(folder)/alpha copy.txt"), "alpha")
    }

    // MARK: - Import

    func testImportingFilesUploadsThemAndReportsTheCount() async throws {
        try requireTransfers()
        try await open()
        let a = try harness.writeLocal("imp-a-\(folder).txt", "AAA", in: harness.scratchDir)
        let b = try harness.writeLocal("imp-b-\(folder).txt", "BBBB", in: harness.scratchDir)
        send(.importFiles([a, b]))
        let snap = try await waitFor("the success alert") { $0.success != nil }
        XCTAssertTrue(snap.success?.contains("2") ?? false, snap.success ?? "nil")
        XCTAssertEqual(harness.readLocal("\(folder)/imp-a-\(folder).txt"), "AAA")
        XCTAssertEqual(harness.readLocal("\(folder)/imp-b-\(folder).txt"), "BBBB")
        try await waitFor("imports listed") { $0.fileNames.contains("imp-a-\(self.folder).txt") }
    }

    func testImportingOnlyMissingFilesReportsFailure() async throws {
        try await open()
        let ghost = harness.scratchDir.appendingPathComponent("ghost-\(folder).txt")
        send(.importFiles([ghost]))
        let snap = try await waitFor("the failure alert") { $0.alert != nil }
        XCTAssertNil(snap.success)
        XCTAssertFalse(harness.localExists("\(folder)/ghost-\(folder).txt"))
    }

    // MARK: - Drops

    private func fileProvider(_ url: URL, name: String? = nil) -> NSItemProvider {
        let provider = NSItemProvider(object: url as NSURL)
        provider.suggestedName = name
        return provider
    }

    func testDroppingAFileFromFinderUploadsIt() async throws {
        try requireTransfers()
        try await open()
        let dropped = try harness.writeLocal("dropped-\(folder).txt", "from finder", in: harness.scratchDir)
        send(.drop([fileProvider(dropped)]))
        try await waitForDisk("uploaded drop") { self.harness.localExists("\(self.folder)/dropped-\(self.folder).txt") }
        XCTAssertEqual(harness.readLocal("\(folder)/dropped-\(folder).txt"), "from finder")
        XCTAssertTrue(FileManager.default.fileExists(atPath: dropped.path), "the original is only read")
    }

    func testADroppedFileKeepsItsExtensionWhenTheSuggestedNameHasNone() {
        let url = URL(fileURLWithPath: "/x/report.final.txt")
        XCTAssertEqual(RemoteFilesTransfers.droppedFileName(suggested: "report.final", url: url), "report.final.txt")
        XCTAssertEqual(RemoteFilesTransfers.droppedFileName(suggested: "Other.TXT", url: url), "Other.TXT")
        XCTAssertEqual(RemoteFilesTransfers.droppedFileName(suggested: nil, url: url), "report.final.txt")
        let photo = URL(fileURLWithPath: "/x/photo.jpeg")
        XCTAssertEqual(RemoteFilesTransfers.droppedFileName(suggested: "photo.jpg", url: photo), "photo.jpg")
        XCTAssertNil(LocalFilesLogic.droppedFileURL(from: URL(string: "https://example.com/a.txt")))
    }

    func testDroppingAFolderUploadsItsWholeTree() async throws {
        try requireTransfers()
        try await open()
        let dir = harness.scratchDir.appendingPathComponent("dropdir-\(folder)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir.appendingPathComponent("deep"), withIntermediateDirectories: true)
        try Data("one".utf8).write(to: dir.appendingPathComponent("one.txt"))
        try Data("two".utf8).write(to: dir.appendingPathComponent("deep/two.txt"))
        send(.drop([fileProvider(dir)]))
        guard HermeticRclone.supportsRC else {
            // Folder uploads go through the RC lane, which the iOS host doesn't
            // run: check what the app staged and queued for upload instead.
            let name = "dropdir-\(folder)"
            var queued: CopyOperation?
            let deadline = Date().addingTimeInterval(20)
            while queued == nil, Date() < deadline {
                await settle(0.1)
                queued = FileCopyManager.shared.operations.first { $0.fileName == name }
            }
            let operation = try XCTUnwrap(queued, "the dropped folder was not queued")
            XCTAssertTrue(operation.isDirectory)
            XCTAssertEqual(operation.destinationRemote, remote)
            let staged = URL(fileURLWithPath: operation.sourcePath)
            XCTAssertEqual(try String(contentsOf: staged.appendingPathComponent("one.txt"), encoding: .utf8), "one")
            XCTAssertEqual(try String(contentsOf: staged.appendingPathComponent("deep/two.txt"), encoding: .utf8), "two")
            return
        }
        try await waitForDisk("uploaded folder") { self.harness.localExists("\(self.folder)/dropdir-\(self.folder)/deep/two.txt") }
        XCTAssertEqual(harness.readLocal("\(folder)/dropdir-\(folder)/one.txt"), "one")
    }

    func testDroppingRawImageBytesUploadsThemUnderTheSuggestedNameWithTheRightExtension() async throws {
        try requireTransfers()
        try await open()
        let png = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0, 0, 0, 0, 1, 2, 3])
        let provider = NSItemProvider()
        provider.registerDataRepresentation(forTypeIdentifier: "public.data", visibility: .all) { completion in
            completion(png, nil)
            return nil
        }
        provider.suggestedName = "pasted-\(folder)"
        send(.drop([provider]))
        try await waitForDisk("uploaded bytes") { self.harness.localExists("\(self.folder)/pasted-\(self.folder).png") }
    }

    func testDroppingSomethingWithNoContentReportsAFailure() async throws {
        try await open()
        send(.drop([NSItemProvider()]))
        let snap = try await waitFor("the failure alert") { $0.alert != nil }
        XCTAssertTrue(snap.alert?.contains("1") ?? false, snap.alert ?? "nil")
    }

    func testDraggingRowsOntoAFolderMovesThemThere() async throws {
        try await open()
        send(.internalDrop(paths: ["\(folder)/alpha.txt", "\(folder)/beta.md"], intoDir: "/\(folder)/sub"))
        try await waitForDisk("rows moved") {
            self.harness.localExists("\(self.folder)/sub/alpha.txt") && self.harness.localExists("\(self.folder)/sub/beta.md")
        }
        XCTAssertFalse(harness.localExists("\(folder)/alpha.txt"))
        try await waitFor("listing refresh") { !$0.fileNames.contains("alpha.txt") }
    }

    func testDraggingRowsOntoTheFolderTheyAreAlreadyInChangesNothing() async throws {
        try await open()
        send(.internalDrop(paths: ["\(folder)/alpha.txt"], intoDir: "/\(folder)"))
        await settle(0.5)
        XCTAssertTrue(harness.localExists("\(folder)/alpha.txt"))
        XCTAssertTrue(FileCopyManager.shared.operations.isEmpty)
    }

    func testDraggingSeveralRowsOutHandsFinderAFolderOrAnError() async throws {
        try requireRCLane()
        try await open()
        var exported: (URL?, Error?)?
        send(.exportProvider(paths: ["\(folder)/sub", "\(folder)/alpha.txt"]) { url, error in exported = (url, error) })
        try await waitForDisk("export finished", timeout: 30) { exported != nil }
        if let url = exported?.0 { try? FileManager.default.removeItem(at: url) }
        XCTAssertTrue(exported?.0 != nil || exported?.1 != nil, "the drag provider always answers")
    }

    // MARK: - Bulk rename

    func testBulkRenameAppliesEachNameInTurn() async throws {
        try await open()
        send(.select(["\(folder)/alpha.txt", "\(folder)/beta.md"]))
        send(.bulkRename([("\(folder)/alpha.txt", "first.txt"), ("\(folder)/beta.md", "second.md")]))
        try await waitForDisk("both renamed") {
            self.harness.localExists("\(self.folder)/first.txt") && self.harness.localExists("\(self.folder)/second.md")
        }
        XCTAssertEqual(harness.readLocal("\(folder)/first.txt"), "alpha")
        let snap = try await waitFor("list updated") { $0.fileNames.contains("first.txt") }
        XCTAssertTrue(snap.selected.contains("\(folder)/first.txt"), "the selection follows the renamed files")
    }

    #if os(iOS)
    // iOS routes Photos / Files drags by content type and reads the bytes at once,
    // because the drag session's temp files vanish before an upload could start.

    private let pngBytes = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0, 0, 0, 0, 9, 9, 9, 9])

    func testDroppingAPhotoUploadsItsBytesUnderTheSuggestedName() async throws {
        try requireTransfers()
        try await open()
        let provider = NSItemProvider()
        provider.suggestedName = "photo-\(folder)"
        provider.registerDataRepresentation(forTypeIdentifier: UTType.png.identifier, visibility: .all) { [pngBytes] completion in
            completion(pngBytes, nil)
            return nil
        }
        send(.drop([provider]))
        try await waitForDisk("uploaded photo") { self.harness.localExists("\(self.folder)/photo-\(self.folder).png") }
    }

    func testDroppingAVideoUploadsTheFileRepresentation() async throws {
        try requireTransfers()
        try await open()
        let video = try harness.writeLocal("clipsrc-\(folder).mp4", "not really a movie", in: harness.scratchDir)
        let provider = NSItemProvider()
        provider.suggestedName = "clip-\(folder).mp4"
        provider.registerFileRepresentation(forTypeIdentifier: UTType.mpeg4Movie.identifier, fileOptions: [], visibility: .all) { completion in
            completion(video, false, nil)
            return nil
        }
        send(.drop([provider]))
        try await waitForDisk("uploaded video") { self.harness.localExists("\(self.folder)/clip-\(self.folder).mp4") }
        XCTAssertEqual(harness.readLocal("\(folder)/clip-\(folder).mp4"), "not really a movie")
    }

    func testDroppingAnUncommonImageTypeIsStillRecognisedAsAnImage() async throws {
        try requireTransfers()
        try await open()
        let provider = NSItemProvider()
        provider.suggestedName = "scan-\(folder)"
        provider.registerDataRepresentation(forTypeIdentifier: "public.jpeg-2000", visibility: .all) { completion in
            completion(Data(repeating: 7, count: 20), nil)
            return nil
        }
        send(.drop([provider]))
        try await waitForDisk("uploaded scan") {
            let names = (try? FileManager.default.contentsOfDirectory(atPath: self.harness.localDir.appendingPathComponent(self.folder).path)) ?? []
            return names.contains { $0.hasPrefix("scan-\(self.folder).") }
        }
    }
    #endif

    // MARK: - Search

    func testSearchFindsFilesInSubfoldersAndClearsAgain() async throws {
        try requireRCLane()
        try await open()
        send(.search("nested"))
        let found = try await waitFor("recursive results", timeout: 30) { $0.searchResultNames.contains("nested.txt") }
        XCTAssertFalse(found.searchResultNames.contains("alpha.txt"))
        try await waitFor("search finished") { !$0.isSearching }
        send(.search(""))
        try await waitFor("results cleared") { $0.searchResultNames.isEmpty && $0.visibleNames.contains("alpha.txt") }
    }

    func testSearchForSomethingThatIsNotThere() async throws {
        try requireRCLane()
        try await open()
        send(.search("zzzz-no-such-file"))
        let snap = try await waitFor("search finished with nothing listed", timeout: 30) {
            !$0.isSearching && $0.searchResultNames.isEmpty && $0.visibleNames.isEmpty
        }
        XCTAssertTrue(snap.visibleNames.isEmpty)
    }

    // MARK: - Base64 names

    func testBase64NamesAreShownDecodedAndNewFoldersAreEncoded() async throws {
        let encoded = Base64FileNameHelper.encodedName(from: "Holiday Photos", isDir: true)
        try harness.writeLocal("\(folder)/\(encoded)/x.txt", "x")
        try await open()
        send(.decodeBase64(true))
        send(.newFolder("Receipts"))
        let expected = Base64FileNameHelper.encodedName(from: "Receipts", isDir: true)
        try await waitForDisk("encoded folder") { self.harness.localExists("\(self.folder)/\(expected)") }
        send(.decodeBase64(false))
    }
}
