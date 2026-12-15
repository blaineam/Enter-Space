//
//  RemoteFilesTransfersTests.swift
//  EnterSpaceTests
//
//  Paste, cut-and-move, file-import and drop-staging against the hermetic
//  harness's temp remotes (qa_local / qa_other, aliases onto temp directories)
//  through the app's real RC request layer. macOS only: the iOS test host's
//  own rclone server cannot be pointed at the harness.
//
//  Versioning settings live in throwaway stores; the transfer list is reset
//  around every test.
//

import XCTest
import Combine
@testable import EnterSpace

final class RemoteFilesTransfersTests: HermeticRCTestCase {

    private var folder = ""
    private var stores: TestSharedStores!

    override func setUp() async throws {
        try await super.setUp()
        folder = harness.uniqueFolder("xfer")
        stores = TestSharedStores()
        await MainActor.run { FileCopyManager.shared.clearAll() }
    }

    override func tearDown() async throws {
        await MainActor.run { FileCopyManager.shared.clearAll() }
        stores?.uninstall()
        try await super.tearDown()
    }

    // MARK: - Helpers

    private func item(_ path: String, from remote: String, temporary: Bool = false, size: Int64 = 5, dir: Bool = false) -> ClipboardItem {
        let name = (path as NSString).lastPathComponent
        return ClipboardItem(
            file: RemoteFile(path: path, name: name, size: size, mimeType: "", modTime: "2026-01-01T00:00:00Z", isDir: dir),
            sourceRemote: remote, isTemporaryImport: temporary)
    }

    private func run(_ body: (@escaping (Error?) -> Void) -> Void) async -> Error? {
        await withCheckedContinuation { cont in body { cont.resume(returning: $0) } }
    }

    @MainActor
    private func copy(_ clip: ClipboardItem, to dest: String, on remote: String) async -> Error? {
        await run { RemoteFilesTransfers.copy(clipboardItem: clip, destinationPath: URL(fileURLWithPath: dest),
                                              destinationRemote: remote, completion: $0) }
    }

    @MainActor
    private func move(_ clip: ClipboardItem, to dest: String, on remote: String) async -> Error? {
        await run { RemoteFilesTransfers.move(clipboardItem: clip, destinationPath: URL(fileURLWithPath: dest),
                                              destinationRemote: remote, completion: $0) }
    }

    /// Resolve once the transfer list holds no copying or pending rows.
    @MainActor
    private func waitForTransfersToSettle(file: StaticString = #filePath, line: UInt = #line) async {
        let done = expectation(description: "transfers settle")
        done.assertForOverFulfill = false
        let sub = FileCopyManager.shared.$operations.sink { ops in
            if !ops.isEmpty, ops.allSatisfy({ $0.status != .copying && $0.status != .pending }) { done.fulfill() }
        }
        await fulfillment(of: [done], timeout: 30)
        sub.cancel()
    }

    // MARK: - copy

    @MainActor
    func testPastingALocalImportUploadsItAndKeepsTheImport() async throws {
        let source = try harness.writeLocal("imp-\(folder).txt", "imported", in: harness.scratchDir)
        let clip = item(source.path, from: "local", temporary: true)
        let error = await copy(clip, to: "/\(folder)/imp.txt", on: "qa_local")
        XCTAssertNil(error)
        XCTAssertEqual(harness.readLocal("\(folder)/imp.txt"), "imported")
        XCTAssertTrue(FileManager.default.fileExists(atPath: source.path), "a temporary import stays for further pastes")
    }

    @MainActor
    func testPastingALocalFileThatIsGoneExplainsWhatHappened() async {
        let gone = harness.scratchDir.appendingPathComponent("never-\(folder).txt")
        let error = await copy(item(gone.path, from: "local"), to: "/\(folder)/x.txt", on: "qa_local") as NSError?
        XCTAssertEqual(error?.domain, NSCocoaErrorDomain)
        XCTAssertEqual(error?.code, NSFileReadNoSuchFileError)
        XCTAssertTrue(error?.localizedDescription.contains("never-\(folder).txt") ?? false)
        XCTAssertNotNil(error?.localizedRecoverySuggestion)
        XCTAssertFalse(harness.localExists("\(folder)/x.txt"))
    }

    @MainActor
    func testPastingAFileURLStyleLocalPath() async throws {
        let source = try harness.writeLocal("furl-\(folder).txt", "via file url", in: harness.scratchDir)
        let clip = item(source.absoluteString, from: "local", temporary: true)
        // `file://` paths go through percent-encoding first; the staged URL must still resolve.
        let error = await copy(clip, to: "/\(folder)/furl.txt", on: "qa_local")
        XCTAssertNil(error)
        XCTAssertEqual(harness.readLocal("\(folder)/furl.txt"), "via file url")
    }

    @MainActor
    func testPastingARemoteFileCopiesAcrossRemotesAndKeepsTheSource() async throws {
        try harness.writeLocal("\(folder)/src.txt", "remote bytes")
        let error = await copy(item("\(folder)/src.txt", from: "qa_local"), to: "/\(folder)-dst/copy.txt", on: "qa_other")
        XCTAssertNil(error)
        XCTAssertEqual(harness.readLocal("\(folder)-dst/copy.txt", in: harness.otherDir), "remote bytes")
        XCTAssertEqual(harness.readLocal("\(folder)/src.txt"), "remote bytes")
    }

    @MainActor
    func testPastingAFolderCopiesItsContents() async throws {
        try harness.writeLocal("\(folder)/d/one.txt", "1")
        try harness.writeLocal("\(folder)/d/inner/two.txt", "2")
        let error = await copy(item("\(folder)/d", from: "qa_local", dir: true), to: "/\(folder)-out/d", on: "qa_other")
        XCTAssertNil(error)
        XCTAssertEqual(harness.readLocal("\(folder)-out/d/one.txt", in: harness.otherDir), "1")
        XCTAssertEqual(harness.readLocal("\(folder)-out/d/inner/two.txt", in: harness.otherDir), "2")
    }

    @MainActor
    func testPastingAMissingRemoteFileFails() async {
        let error = await copy(item("\(folder)/nope.txt", from: "qa_local"), to: "/\(folder)-x/nope.txt", on: "qa_other")
        XCTAssertNotNil(error)
        XCTAssertFalse(harness.localExists("\(folder)-x/nope.txt", in: harness.otherDir))
    }

    // MARK: - move

    @MainActor
    func testCuttingARemoteFileMovesItAcrossRemotes() async throws {
        try harness.writeLocal("\(folder)/moved.txt", "payload")
        let error = await move(item("\(folder)/moved.txt", from: "qa_local"), to: "/\(folder)-m/moved.txt", on: "qa_other")
        XCTAssertNil(error)
        XCTAssertEqual(harness.readLocal("\(folder)-m/moved.txt", in: harness.otherDir), "payload")
        XCTAssertFalse(harness.localExists("\(folder)/moved.txt"), "a move leaves nothing behind")
    }

    @MainActor
    func testCuttingAMissingRemoteFileFails() async {
        let error = await move(item("\(folder)/absent.txt", from: "qa_local"), to: "/\(folder)-m/absent.txt", on: "qa_other")
        XCTAssertNotNil(error)
    }

    @MainActor
    func testMovingALocalFileUploadsThenDeletesIt() async throws {
        let source = try harness.writeLocal("mv-\(folder).txt", "local move", in: harness.scratchDir)
        let error = await move(item(source.path, from: "local"), to: "/\(folder)/mv.txt", on: "qa_local")
        XCTAssertNil(error)
        XCTAssertEqual(harness.readLocal("\(folder)/mv.txt"), "local move")
        XCTAssertFalse(FileManager.default.fileExists(atPath: source.path), "the local original is deleted after a move")
    }

    @MainActor
    func testMovingATemporaryImportKeepsTheFile() async throws {
        let source = try harness.writeLocal("keep-\(folder).txt", "temp import", in: harness.scratchDir)
        let error = await move(item(source.path, from: "local", temporary: true), to: "/\(folder)/keep.txt", on: "qa_local")
        XCTAssertNil(error)
        XCTAssertEqual(harness.readLocal("\(folder)/keep.txt"), "temp import")
        XCTAssertTrue(FileManager.default.fileExists(atPath: source.path))
    }

    @MainActor
    func testMovingALocalFileThatIsGoneReportsTheMissingFileAndUploadsNothing() async {
        let gone = harness.scratchDir.appendingPathComponent("vanished-\(folder).txt")
        let error = await move(item(gone.path, from: "local"), to: "/\(folder)/v.txt", on: "qa_local")
        XCTAssertNotNil(error)
        XCTAssertFalse(harness.localExists("\(folder)/v.txt"))
    }

    // MARK: - import

    @MainActor
    func testImportingPickedFilesUploadsEachAndTracksThemInTheTransferList() async throws {
        let a = try harness.writeLocal("pick-a-\(folder).txt", "AAA", in: harness.scratchDir)
        let b = try harness.writeLocal("pick-b-\(folder).txt", "BB", in: harness.scratchDir)
        let result = await RemoteFilesTransfers.uploadImported(urls: [a, b], remote: "qa_local",
                                                               directory: URL(fileURLWithPath: "/\(folder)"))
        XCTAssertEqual(result.success, 2)
        XCTAssertEqual(result.failed, 0)
        XCTAssertEqual(harness.readLocal("\(folder)/pick-a-\(folder).txt"), "AAA")
        XCTAssertEqual(harness.readLocal("\(folder)/pick-b-\(folder).txt"), "BB")
        let rows = FileCopyManager.shared.operations(forContext: "qa_local")
        XCTAssertEqual(rows.count, 2)
        XCTAssertEqual(Set(rows.map(\.totalBytes)), [3, 2])
    }

    @MainActor
    func testImportingCountsFailuresSeparately() async throws {
        let good = try harness.writeLocal("pick-good-\(folder).txt", "ok", in: harness.scratchDir)
        let missing = harness.scratchDir.appendingPathComponent("pick-missing-\(folder).txt")
        let result = await RemoteFilesTransfers.uploadImported(urls: [missing, good], remote: "qa_local",
                                                               directory: URL(fileURLWithPath: "/\(folder)"))
        XCTAssertEqual(result.success, 1)
        XCTAssertEqual(result.failed, 1)
        XCTAssertEqual(FileCopyManager.shared.failedOperationsCount(forContext: "qa_local"), 1)
        XCTAssertEqual(harness.readLocal("\(folder)/pick-good-\(folder).txt"), "ok")
    }

    @MainActor
    func testImportingNothingIsZeroAndZero() async {
        let result = await RemoteFilesTransfers.uploadImported(urls: [], remote: "qa_local", directory: URL(fileURLWithPath: "/"))
        XCTAssertEqual(result.success, 0)
        XCTAssertEqual(result.failed, 0)
    }

    // MARK: - drop staging

    @MainActor
    func testADroppedFileIsStagedQueuedAndUploaded() async throws {
        let dropped = try harness.writeLocal("drop-\(folder).txt", "dropped bytes", in: harness.scratchDir)
        let queued = await RemoteFilesTransfers.stageDroppedItem(
            url: dropped, suggestedName: "renamed-\(folder).txt", remote: "qa_local", destination: URL(fileURLWithPath: "/\(folder)"))
        XCTAssertTrue(queued)
        XCTAssertEqual(FileCopyManager.shared.operations.first?.fileName, "renamed-\(folder).txt")
        XCTAssertEqual(FileCopyManager.shared.operations.first?.totalBytes, 13)
        await waitForTransfersToSettle()
        XCTAssertEqual(FileCopyManager.shared.failedOperationsCount(forContext: "qa_local"), 0)
        XCTAssertEqual(harness.readLocal("\(folder)/renamed-\(folder).txt"), "dropped bytes")
    }

    @MainActor
    func testADroppedFolderIsCopiedToTempSizedAndQueued() async throws {
        let dir = harness.scratchDir.appendingPathComponent("dropdir-\(folder)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir.appendingPathComponent("inner"), withIntermediateDirectories: true)
        try Data(repeating: 1, count: 40).write(to: dir.appendingPathComponent("a.bin"))
        try Data(repeating: 1, count: 2).write(to: dir.appendingPathComponent("inner/b.bin"))
        let queued = await RemoteFilesTransfers.stageDroppedItem(
            url: dir, suggestedName: nil, remote: "qa_local", destination: URL(fileURLWithPath: "/\(folder)"))
        XCTAssertTrue(queued)
        let row = try XCTUnwrap(FileCopyManager.shared.operations.first)
        XCTAssertTrue(row.isDirectory)
        XCTAssertEqual(row.fileName, "dropdir-\(folder)")
        XCTAssertEqual(row.totalBytes, 42)
        await waitForTransfersToSettle()
        XCTAssertEqual(harness.readLocal("\(folder)/dropdir-\(folder)/inner/b.bin")?.count, 2)
    }

    @MainActor
    func testDroppingSomethingThatDoesNotExistStagesNothing() async {
        let ghost = harness.scratchDir.appendingPathComponent("ghost-\(folder)")
        let queued = await RemoteFilesTransfers.stageDroppedItem(
            url: ghost, suggestedName: nil, remote: "qa_local", destination: URL(fileURLWithPath: "/\(folder)"))
        XCTAssertFalse(queued)
        XCTAssertTrue(FileCopyManager.shared.operations.isEmpty)
    }
}
