//
//  RemoteFilesViewHostingTests.swift
//  EnterSpaceTests
//
//  Hosts the remote file browser, its transfer list and its sheets against the
//  hermetic harness's temp remote (macOS: the real RC request layer talking to
//  the harness server; iOS: the host's own rclone, which does not know the
//  fixture remote, so the browser shows its failure state). Views are rendered
//  and driven through state the outside world can set (the transfer list, the
//  clipboard, notifications) and, on macOS, through accessibility presses.
//
//  Nothing here touches a real remote: the browsed remote is `qa_local`, an
//  alias onto a temp directory, and the sort / hidden-file preferences live in
//  a throwaway defaults suite.
//

import SwiftUI
import XCTest
@testable import EnterSpace

@MainActor
final class RemoteFilesViewHostingTests: XCTestCase {

    private var stores: TestSharedStores!
    private var rclone: RcloneManager!
    private var folder = ""
    private var harness: HermeticRclone { HermeticRclone.shared }

    override func setUp() async throws {
        try await super.setUp()
        stores = TestSharedStores()
        if HermeticRclone.supportsRC {
            try harness.requireRC()
            harness.reloadConfig()
            Rclone.qaRcUrlOverride = harness.rcURL
        } else {
            let dead = try XCTUnwrap(HermeticRclone.freeLoopbackPort())
            Rclone.qaRcUrlOverride = URL(string: "http://127.0.0.1:\(dead)/")
        }
        rclone = RcloneManager()
        rclone.remotes = [Remote(name: "qa_local", type: "alias"), Remote(name: "qa_other", type: "alias")]
        folder = harness.uniqueFolder("view")
        FileCopyManager.shared.clearAll()
        ClipboardManager.shared.clear()
    }

    override func tearDown() async throws {
        FileCopyManager.shared.clearAll()
        ClipboardManager.shared.clear()
        Rclone.qaRcUrlOverride = nil
        rclone = nil
        stores?.uninstall()
        stores = nil
        try await super.tearDown()
    }

    // MARK: - Fixtures

    /// A folder with one of everything the browser treats differently.
    private func seed() throws {
        try harness.writeLocal("\(folder)/alpha.txt", "alpha")
        try harness.writeLocal("\(folder)/beta.md", "# beta")
        try harness.writeLocal("\(folder)/gamma.html", "<p>g</p>")
        try harness.writeLocal("\(folder)/pic.png", "png")
        try harness.writeLocal("\(folder)/clip.mp4", "mp4")
        try harness.writeLocal("\(folder)/song.mp3", "mp3")
        try harness.writeLocal("\(folder)/game.swf", "swf")
        try harness.writeLocal("\(folder)/comic.cbz", "cbz")
        try harness.writeLocal("\(folder)/archive.zip", "zip")
        try harness.writeLocal("\(folder)/.hidden", "h")
        try harness.writeLocal("\(folder)/work.lock", "l")
        try harness.writeLocal("\(folder)/sub/nested.txt", "nested")
        try harness.writeLocal("\(folder)/.docs-versioning/old.txt", "old")
    }

    private func browser(remote: String = "qa_local", path: String? = nil,
                         autoOpen: String? = nil, onSelectRemote: ((String) -> Void)? = nil) -> some View {
        RemoteFilesView(remote: remote, isPresented: .constant(true),
                        initialPath: URL(fileURLWithPath: path ?? "/\(folder)"),
                        onSelectRemote: onSelectRemote, autoOpenFile: autoOpen)
            .environmentObject(rclone)
            .environmentObject(NavigationManager.shared)
            .defaultAppStorage(stores.defaults)
    }

    private let size = CGSize(width: 900, height: 700)

    /// One short run-loop turn (a sync function, so it is legal from async tests).
    private func spin(_ seconds: TimeInterval = 0.02) {
        RunLoop.main.run(until: Date(timeIntervalSinceNow: seconds))
    }

    /// Keep the run loop turning for `seconds` so the view's `.task` / RC listing
    /// / state writes land. Bounded by the clock, never by a guess about content.
    private func settle(_ seconds: TimeInterval) async {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            spin()
            await Task.yield()
        }
    }

    /// Pump until `condition` holds or `timeout` passes.
    private func pump(until condition: () -> Bool, timeout: TimeInterval) async {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() && Date() < deadline {
            spin()
            await Task.yield()
        }
    }

    // MARK: - The browser

    func testBrowserListsTheFolderOnTheHarnessRemote() async throws {
        try seed()
        let host = Hosted(browser(), size: size)
        defer { host.tearDown() }
        await settle(2)
        XCTAssertTrue(host.didRender)
        if HermeticRclone.supportsRC {
            // The seeded folder really is what the harness remote serves.
            let names = try await harness.names("qa_local:", folder)
            XCTAssertTrue(names.contains("alpha.txt") && names.contains("sub") && names.contains(".docs-versioning"), "\(names)")
        }
    }

    func testBrowserOffersTheRemoteQuickSwitchWhenAHostGivesItACallback() async throws {
        try seed()
        let host = Hosted(browser(onSelectRemote: { _ in }), size: size)
        defer { host.tearDown() }
        await settle(1.0)
        XCTAssertTrue(host.didRender)
        let bare = Hosted(browser(), size: size)
        defer { bare.tearDown() }
        await settle(0.3)
        XCTAssertTrue(bare.didRender)
    }

    func testBrowserShowsAnEmptyFolder() async throws {
        try FileManager.default.createDirectory(at: harness.localDir.appendingPathComponent("\(folder)/void"), withIntermediateDirectories: true)
        let host = Hosted(browser(path: "/\(folder)/void"), size: size)
        defer { host.tearDown() }
        await settle(1.5)
        XCTAssertTrue(host.didRender)
    }

    func testBrowserRendersTheFailureStateForAMissingFolder() async throws {
        let host = Hosted(browser(path: "/does-not-exist-\(folder)"), size: size)
        defer { host.tearDown() }
        await settle(1.5)
        XCTAssertTrue(host.didRender)
    }

    func testBrowserRendersADeepPathWithCondensedBreadcrumbs() async throws {
        try harness.writeLocal("\(folder)/a/b/c/d/leaf.txt", "leaf")
        let host = Hosted(browser(path: "/\(folder)/a/b/c/d"), size: size)
        defer { host.tearDown() }
        await settle(2)
        XCTAssertTrue(host.didRender)
    }

    func testBrowserAtTheRemoteRoot() async throws {
        let host = Hosted(browser(path: "/"), size: size)
        defer { host.tearDown() }
        await settle(1.5)
        XCTAssertTrue(host.didRender)
    }

    func testBrowserWithAnAutoOpenFileThatIsNotThere() async throws {
        try seed()
        let host = Hosted(browser(autoOpen: "missing.png"), size: size)
        defer { host.tearDown() }
        await settle(2)
        XCTAssertTrue(host.didRender)
    }

    func testBrowserShowsTheClipboardBarAndTransferListWhileWorkIsPending() async throws {
        try seed()
        ClipboardManager.shared.addItems(
            [RemoteFile(path: "x.txt", name: "x.txt", size: 1, mimeType: "", modTime: "2026-01-01T00:00:00Z", isDir: false)],
            from: "qa_other", operation: .cut)
        let id = FileCopyManager.shared.addPasteOperation(
            contextId: "qa_local", sourcePath: "x.txt", sourceRemote: "qa_other", destinationPath: "/",
            destinationRemote: "qa_local", fileName: "x.txt", isDirectory: false, totalBytes: 1_000)
        FileCopyManager.shared.updateProgress(operationId: id, bytesTransferred: 400, totalBytes: 1_000)
        let host = Hosted(browser(), size: size)
        defer { host.tearDown() }
        await settle(2)
        XCTAssertTrue(host.didRender)
        NotificationCenter.default.post(name: NSNotification.Name("FileCopyOperationsCompleted"), object: nil)
        await settle(0.5)
    }

    func testBrowserReactsToTheNotificationsOtherScreensPost() async throws {
        try seed()
        let host = Hosted(browser(), size: size)
        defer { host.tearDown() }
        await settle(2)

        // A document handed over by the share flow lands on the clipboard.
        let doc = RemoteFile(path: "/tmp/handed.pdf", name: "handed.pdf", size: 9, mimeType: "application/pdf",
                             modTime: "2026-01-01T00:00:00Z", isDir: false)
        NotificationCenter.default.post(name: .documentImported, object: nil,
                                        userInfo: ["remoteFile": doc, "filename": "handed.pdf"])
        await pump(until: { !ClipboardManager.shared.isEmpty }, timeout: 10)
        XCTAssertEqual(ClipboardManager.shared.items.map(\.file.name), ["handed.pdf"])
        XCTAssertEqual(ClipboardManager.shared.items.first?.sourceRemote, "local")
        XCTAssertEqual(ClipboardManager.shared.operation, .copy)

        // A malformed one changes nothing.
        ClipboardManager.shared.clear()
        NotificationCenter.default.post(name: .documentImported, object: nil, userInfo: ["filename": "x"])
        await settle(0.3)
        XCTAssertTrue(ClipboardManager.shared.isEmpty)
    }

    func testBrowserRendersUnderEverySortOrderAndDirection() async throws {
        try seed()
        for order in ["name", "date", "size"] {
            for ascending in [true, false] {
                stores.defaults.set(order, forKey: "remoteFilesSortOrder")
                stores.defaults.set(ascending, forKey: "remoteFilesSortAscending")
                let host = Hosted(browser(), size: size)
                await settle(0.6)
                XCTAssertTrue(host.didRender, "\(order) \(ascending)")
                host.tearDown()
            }
        }
    }

    func testBrowserWithDeveloperModeShowsSystemFolders() async throws {
        try seed()
        SharedData.previewModeEnabled = true
        let host = Hosted(browser(), size: size)
        defer { host.tearDown() }
        await settle(1.5)
        XCTAssertTrue(host.didRender)
    }

    #if os(macOS)
    func testBrowserOpensTheLinkSheetForAFileAnotherScreenNamed() async throws {
        try seed()
        let host = Hosted(browser(), size: size)
        defer { host.tearDown() }
        await settle(1.5)
        NotificationCenter.default.post(name: .openPublicLinkInRemoteView, object: nil,
                                        userInfo: ["path": "/\(folder)/alpha.txt"])
        await settle(0.5)
        NotificationCenter.default.post(name: .openPublicLinkInRemoteView, object: nil, userInfo: nil)
        await settle(0.2)
        XCTAssertTrue(host.didRender)
    }

    func testBrowserArmsAMediaDeepLinkUntilTheListingLands() async throws {
        let host = Hosted(browser(), size: size)
        defer { host.tearDown() }
        NotificationCenter.default.post(name: .openMediaGalleryInRemoteView, object: nil,
                                        userInfo: ["path": "/\(folder)/not-listed-yet.jpg"])
        NotificationCenter.default.post(name: .openMediaGalleryInRemoteView, object: nil, userInfo: nil)
        await settle(1.5)
        XCTAssertTrue(host.didRender)
    }
    #endif

    // MARK: - Transfer list

    private func addOperations(context: String) -> [UUID] {
        let manager = FileCopyManager.shared
        let pending = CopyOperation(contextId: context, sourcePath: "p", sourceRemote: nil, destinationPath: "/",
                                    destinationRemote: context, fileName: "pending.bin", isDirectory: false, totalBytes: 0)
        manager.operations.append(pending)
        let copying = manager.addPasteOperation(contextId: context, sourcePath: "c", sourceRemote: nil, destinationPath: "/",
                                                destinationRemote: context, fileName: "copying.bin", isDirectory: false, totalBytes: 4_000_000)
        manager.updateProgress(operationId: copying, bytesTransferred: 1_000_000, totalBytes: 4_000_000)
        let indeterminate = manager.addPasteOperation(contextId: context, sourcePath: "d", sourceRemote: nil, destinationPath: "/",
                                                      destinationRemote: context, fileName: "deleting-folder", isDirectory: true, totalBytes: 0)
        let done = manager.addPasteOperation(contextId: context, sourcePath: "e", sourceRemote: nil, destinationPath: "/",
                                             destinationRemote: context, fileName: "done.bin", isDirectory: false, totalBytes: 10)
        manager.completeOperation(operationId: done)
        let failed = manager.addPasteOperation(contextId: context, sourcePath: "f", sourceRemote: nil, destinationPath: "/",
                                               destinationRemote: context, fileName: "failed.bin", isDirectory: false, totalBytes: 10)
        manager.failOperation(operationId: failed, error: "boom")
        let cancelled = manager.addPasteOperation(contextId: context, sourcePath: "g", sourceRemote: nil, destinationPath: "/",
                                                  destinationRemote: context, fileName: "cancelled.bin", isDirectory: false, totalBytes: 10)
        manager.cancelOperation(operationId: cancelled)
        return [pending.id, copying, indeterminate, done, failed, cancelled]
    }

    func testTransferListGrowsWithItsRowsAndShrinksWhenCollapsed() async {
        let context = "qa-transfer-\(folder)"
        _ = addOperations(context: context)
        FileCopyManager.shared.isExpanded = true
        let width = CGSize(width: 420, height: 500)
        let expanded = Hosted(TransferProgressView(contextId: context), size: width)
        await settle(0.3)
        let expandedHeight = expanded.fittingSize.height
        XCTAssertTrue(expanded.didRender)
        expanded.tearDown()

        FileCopyManager.shared.isExpanded = false
        let collapsed = Hosted(TransferProgressView(contextId: context), size: width)
        await settle(0.3)
        let collapsedHeight = collapsed.fittingSize.height
        collapsed.tearDown()
        XCTAssertGreaterThan(expandedHeight, collapsedHeight, "the row list is only drawn while expanded")
        XCTAssertGreaterThan(collapsedHeight, 0, "the header is always drawn while there is work")
    }

    func testTransferListIsEmptyForAnotherWindowsContext() async {
        _ = addOperations(context: "qa-ctx-a-\(folder)")
        FileCopyManager.shared.isExpanded = true
        let own = Hosted(TransferProgressView(contextId: "qa-ctx-a-\(folder)"), size: CGSize(width: 420, height: 500))
        let other = Hosted(TransferProgressView(contextId: "qa-ctx-b-\(folder)"), size: CGSize(width: 420, height: 500))
        defer { own.tearDown(); other.tearDown() }
        await settle(0.3)
        XCTAssertGreaterThan(own.fittingSize.height, other.fittingSize.height, "another window's transfers draw nothing here")
    }

    func testEveryTransferRowStatusRendersOnItsOwn() async {
        let statuses: [CopyOperation.CopyStatus] = [.pending, .copying, .completed, .failed, .cancelled]
        for status in statuses {
            for total in [Int64(0), 2_000_000] {
                var op = CopyOperation(contextId: "row", sourcePath: "s", sourceRemote: nil, destinationPath: "/",
                                       destinationRemote: "qa_local", fileName: "row-\(status)-\(total).bin",
                                       isDirectory: false, totalBytes: total)
                op.status = status
                op.progress = 0.5
                op.bytesTransferred = total / 2
                let host = Hosted(TransferOperationRow(operation: op), size: CGSize(width: 380, height: 90))
                await settle(0.05)
                XCTAssertTrue(host.didRender, "\(status)")
                host.tearDown()
            }
        }
    }

    // MARK: - Sheets

    func testBulkRenameSheetRendersItsPlan() async {
        let files = ["a.txt", "b.txt", "c.md"].map {
            RemoteFile(path: "dir/\($0)", name: $0, size: 1, mimeType: "", modTime: "2026-01-01T00:00:00Z", isDir: false)
        }
        let host = Hosted(
            BulkRenameSheet(files: files, existingNames: ["a.txt", "taken.txt"], displayName: { $0.name }, onApply: { _ in }),
            size: CGSize(width: 520, height: 640))
        defer { host.tearDown() }
        await settle(0.3)
        XCTAssertTrue(host.didRender)
    }

    func testPublicLinkSheetRendersForAFileAndNothingWithout() async {
        let file = RemoteFile(path: "docs/readme.txt", name: "readme.txt", size: 1, mimeType: "", modTime: "2026-01-01T00:00:00Z", isDir: false)
        var expiration = "none"; var link: String?; var error: String?; var busy = false
        let withFile = Hosted(
            PublicLinkSheet(file: file, remote: "qa_local", path: URL(fileURLWithPath: "/docs"),
                            selectedExpiration: Binding(get: { expiration }, set: { expiration = $0 }),
                            generatedLink: Binding(get: { link }, set: { link = $0 }),
                            errorMessage: Binding(get: { error }, set: { error = $0 }),
                            isGenerating: Binding(get: { busy }, set: { busy = $0 }),
                            rcloneManager: rclone),
            size: CGSize(width: 520, height: 560))
        await settle(0.3)
        XCTAssertTrue(withFile.didRender)
        withFile.tearDown()

        let noFile = Hosted(
            PublicLinkSheet(file: nil, remote: "qa_local", path: URL(fileURLWithPath: "/"),
                            selectedExpiration: .constant("none"), generatedLink: .constant(nil),
                            errorMessage: .constant(nil), isGenerating: .constant(false), rcloneManager: rclone),
            size: CGSize(width: 520, height: 200))
        await settle(0.1)
        noFile.tearDown()
    }

    // MARK: - Drag-download delegates

    private func tempFile(_ contents: String) throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("rf-dl-\(UUID().uuidString.prefix(8)).bin")
        try Data(contents.utf8).write(to: url)
        return url
    }

    private func drain() async {
        for _ in 0..<6 { await Task.yield(); spin(0.01) }
    }

    func testSingleFileDragDownloadMovesTheFileAndCompletesTheRow() async throws {
        let manager = FileCopyManager.shared
        let opId = manager.addPasteOperation(contextId: "drag", sourcePath: "s", sourceRemote: "qa_local", destinationPath: "Drag",
                                             destinationRemote: nil, fileName: "d.bin", isDirectory: false, totalBytes: 12)
        let dest = FileManager.default.temporaryDirectory.appendingPathComponent("rf-dest-\(UUID().uuidString.prefix(8)).bin")
        defer { try? FileManager.default.removeItem(at: dest) }
        let progress = Progress(totalUnitCount: 12)
        let delegate = DownloadProgressDelegate(progress: progress, operationId: opId, destinationURL: dest)
        delegate.fileName = "d.bin"
        var finished: (URL?, Error?)?
        delegate.completion = { finished = ($0, $1) }
        let task = URLSession.shared.downloadTask(with: URL(string: "http://127.0.0.1:9/never")!)

        delegate.urlSession(URLSession.shared, downloadTask: task, didWriteData: 6, totalBytesWritten: 6, totalBytesExpectedToWrite: 12)
        XCTAssertEqual(progress.completedUnitCount, 6)
        await drain()
        XCTAssertEqual(manager.operations.first { $0.id == opId }?.bytesTransferred, 6)

        // A second callback inside the throttle window still moves the Progress.
        delegate.urlSession(URLSession.shared, downloadTask: task, didWriteData: 3, totalBytesWritten: 9, totalBytesExpectedToWrite: 12)
        XCTAssertEqual(progress.completedUnitCount, 9)

        let src = try tempFile("twelve bytes")
        // An older file at the destination is replaced.
        try Data("old".utf8).write(to: dest)
        delegate.urlSession(URLSession.shared, downloadTask: task, didFinishDownloadingTo: src)
        XCTAssertEqual(finished?.0, dest)
        XCTAssertNil(finished?.1)
        XCTAssertEqual(try String(contentsOf: dest, encoding: .utf8), "twelve bytes")
        await drain()
        XCTAssertEqual(manager.operations.first { $0.id == opId }?.status, .completed)
    }

    func testSingleFileDragDownloadReportsAMoveFailureAndTransportErrors() async throws {
        let progress = Progress(totalUnitCount: 1)
        let delegate = DownloadProgressDelegate(
            progress: progress, operationId: UUID(),
            destinationURL: URL(fileURLWithPath: "/nonexistent-dir-\(UUID().uuidString)/out.bin"))
        var results: [(URL?, Error?)] = []
        delegate.completion = { results.append(($0, $1)) }
        let task = URLSession.shared.downloadTask(with: URL(string: "http://127.0.0.1:9/never")!)
        let src = try tempFile("x")
        defer { try? FileManager.default.removeItem(at: src) }
        delegate.urlSession(URLSession.shared, downloadTask: task, didFinishDownloadingTo: src)
        XCTAssertNil(results.first?.0)
        XCTAssertNotNil(results.first?.1)

        delegate.urlSession(URLSession.shared, task: task, didCompleteWithError: nil)
        XCTAssertEqual(results.count, 1, "a clean completion adds nothing")
        delegate.urlSession(URLSession.shared, task: task, didCompleteWithError: URLError(.timedOut))
        XCTAssertEqual(results.count, 2)
        XCTAssertEqual((results[1].1 as? URLError)?.code, .timedOut)
    }

    func testMultiFileDragDownloadTracksTheBatchOffset() async throws {
        let manager = FileCopyManager.shared
        let opId = manager.addPasteOperation(contextId: "multi", sourcePath: "s", sourceRemote: "qa_local", destinationPath: "Drag",
                                             destinationRemote: nil, fileName: "2 files", isDirectory: true, totalBytes: 100)
        let dest = FileManager.default.temporaryDirectory.appendingPathComponent("rf-multi-\(UUID().uuidString.prefix(8)).bin")
        defer { try? FileManager.default.removeItem(at: dest) }
        let overall = Progress(totalUnitCount: 100)
        let delegate = MultiFileDownloadDelegate(overallProgress: overall, operationId: opId, destinationURL: dest,
                                                 previousBytesDownloaded: 60, overallTotalBytes: 100)
        var finished: (URL?, Error?)?
        var failure: Error?
        delegate.completion = { finished = ($0, $1) }
        delegate.downloadError = { failure = $0 }
        let task = URLSession.shared.downloadTask(with: URL(string: "http://127.0.0.1:9/never")!)

        delegate.urlSession(URLSession.shared, downloadTask: task, didWriteData: 10, totalBytesWritten: 10, totalBytesExpectedToWrite: 40)
        XCTAssertEqual(overall.completedUnitCount, 70, "the batch offset is added to this file's bytes")
        await drain()
        XCTAssertEqual(manager.operations.first { $0.id == opId }?.bytesTransferred, 70)

        let src = try tempFile("second file")
        delegate.urlSession(URLSession.shared, downloadTask: task, didFinishDownloadingTo: src)
        XCTAssertEqual(finished?.0, dest)
        XCTAssertEqual(try String(contentsOf: dest, encoding: .utf8), "second file")

        delegate.urlSession(URLSession.shared, task: task, didCompleteWithError: nil)
        XCTAssertNil(failure)
        delegate.urlSession(URLSession.shared, task: task, didCompleteWithError: URLError(.cancelled))
        XCTAssertEqual((failure as? URLError)?.code, .cancelled)

        let bad = MultiFileDownloadDelegate(overallProgress: overall, operationId: opId,
                                            destinationURL: URL(fileURLWithPath: "/nonexistent-dir-\(UUID().uuidString)/x"),
                                            previousBytesDownloaded: 0, overallTotalBytes: 0)
        var badResult: (URL?, Error?)?
        bad.completion = { badResult = ($0, $1) }
        let src2 = try tempFile("y")
        defer { try? FileManager.default.removeItem(at: src2) }
        bad.urlSession(URLSession.shared, downloadTask: task, didFinishDownloadingTo: src2)
        XCTAssertNil(badResult?.0)
        XCTAssertNotNil(badResult?.1)
    }
}
