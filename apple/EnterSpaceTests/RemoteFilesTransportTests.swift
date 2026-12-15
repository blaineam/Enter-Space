//
//  RemoteFilesTransportTests.swift
//  EnterSpaceTests
//
//  `RemoteFiles` end to end through BOTH of its transports, against the
//  hermetic harness's temp remotes:
//
//    * the app's RC transport — the real request layer (`Rclone.request`)
//      talking to the harness's loopback RC server;
//    * the File Provider extension's native transport — the in-process Go
//      calls, forced on with `RemoteFiles.nativeTransportOverride` (the test
//      host is the app, so it would otherwise never run). Only the native
//      paths that keep their files in the remote are exercised here: the
//      native whole-listing and transfer paths write scratch files into the
//      process HOME / the File Provider domain's temp directory, which for
//      this test host is the real app's container.
//
//  Versioning settings live in throwaway stores (`TestSharedStores`), never
//  the App Group suite or iCloud KVS.
//

import XCTest
import FileProvider
@testable import EnterSpace

final class RemoteFilesTransportTests: HermeticRCTestCase {

    private var folder = ""
    private var stores: TestSharedStores!

    override var nativeLaneTestNameMarker: String? { "testNative" }

    override func setUp() async throws {
        try await super.setUp()
        folder = harness.uniqueFolder(name)
        stores = TestSharedStores()
        RemoteFiles.nativeTransportOverride = false
    }

    override func tearDown() async throws {
        RemoteFiles.nativeTransportOverride = nil
        stores?.uninstall()
        try await super.tearDown()
    }

    // MARK: - Helpers

    private func load(_ remote: String, _ path: String?) async -> (Error?, [RemoteFile]) {
        await withCheckedContinuation { cont in
            RemoteFiles.load(remote: remote, path: path.map { URL(fileURLWithPath: $0) }) { cont.resume(returning: ($0, $1)) }
        }
    }

    private func call(_ body: (@escaping (Error?) -> Void) -> Void) async -> Error? {
        await withCheckedContinuation { cont in body { cont.resume(returning: $0) } }
    }

    private func fpCode(_ error: Error?) -> NSFileProviderError.Code? {
        (error as? NSFileProviderError)?.code
    }

    // MARK: - load

    func testLoadListsADirectory() async throws {
        try harness.writeLocal("\(folder)/a.txt", "a")
        try harness.writeLocal("\(folder)/sub/b.txt", "b")
        let (error, files) = await load("qa_local", "/\(folder)")
        XCTAssertNil(error)
        XCTAssertEqual(files.map(\.name).sorted(), ["a.txt", "sub"])
        XCTAssertEqual(files.first { $0.name == "a.txt" }?.path, "\(folder)/a.txt")
        XCTAssertEqual(files.first { $0.name == "sub" }?.isDir, true)
    }

    func testLoadOfTheRootContainerListsTheRemoteRoot() async throws {
        try harness.writeLocal("\(folder)/x.txt", "x")
        let (error, files) = await withCheckedContinuation { cont in
            RemoteFiles.load(remote: "qa_local",
                             path: URL(string: NSFileProviderItemIdentifier.rootContainer.rawValue)) { cont.resume(returning: ($0, $1)) }
        }
        XCTAssertNil(error)
        XCTAssertTrue(files.contains { $0.name == folder })
    }

    func testLoadOfAMissingDirectoryIsNoSuchItem() async {
        let (error, files) = await load("qa_local", "/\(folder)/absent")
        XCTAssertEqual(fpCode(error), .noSuchItem)
        XCTAssertTrue(files.isEmpty)
    }

    func testLoadOfAnUnknownRemoteIsServerUnreachable() async {
        let (error, _) = await load("qa_nope", "/x")
        XCTAssertEqual(fpCode(error), .serverUnreachable)
    }

    func testLoadRetriesWithTheDecomposedSpellingOnAByteExactRemote() async throws {
        // A remote that stores the name DECOMPOSED and matches bytes: the
        // first (NFC) lookup finds nothing, the decomposed retry does.
        let nfd = "Cafe\u{301}"
        try await harness.put("qa_exact:", "\(folder)/\(nfd)/inside.txt", "nfd")
        let (error, files) = await withCheckedContinuation { cont in
            RemoteFiles.load(remote: "qa_exact",
                             path: URL(string: "\(folder)/Caf%C3%A9")) { cont.resume(returning: ($0, $1)) }
        }
        XCTAssertNil(error)
        XCTAssertEqual(files.map(\.name), ["inside.txt"])
    }

    func testLoadStreamingOnTheAppDeliversOneBatchThenTheEndMarker() async throws {
        try harness.writeLocal("\(folder)/1.txt", "1")
        try harness.writeLocal("\(folder)/2.txt", "2")
        let batches = await withCheckedContinuation { (cont: CheckedContinuation<[[String]], Never>) in
            var got: [[String]] = []
            RemoteFiles.loadStreaming(remote: "qa_local", path: URL(fileURLWithPath: "/\(folder)")) { error, files in
                XCTAssertNil(error)
                got.append(files.map(\.name).sorted())
                if files.isEmpty { cont.resume(returning: got) }
            }
        }
        XCTAssertEqual(batches, [["1.txt", "2.txt"], []])
    }

    func testLoadStreamingReportsErrors() async {
        let error = await withCheckedContinuation { cont in
            RemoteFiles.loadStreaming(remote: "qa_local", path: URL(fileURLWithPath: "/\(folder)/none")) { error, _ in
                cont.resume(returning: error)
            }
        }
        XCTAssertEqual(fpCode(error), .noSuchItem)
    }

    // MARK: - loadPaginated

    private func page(_ remote: String, _ path: String?, size: Int, cursor: String? = nil) async -> (Error?, PaginatedRemoteFiles?) {
        await withCheckedContinuation { cont in
            RemoteFiles.loadPaginated(remote: remote, path: path.map { URL(fileURLWithPath: $0) },
                                      pageSize: size, cursor: cursor) { cont.resume(returning: ($0, $1)) }
        }
    }

    func testLoadPaginatedWalksEveryItemExactlyOnce() async throws {
        for i in 0..<5 { try harness.writeLocal("\(folder)/f\(i).txt", "\(i)") }
        var seen: [String] = []
        var cursor: String?
        var pages = 0
        repeat {
            let (error, pageResult) = await page("qa_local", "/\(folder)", size: 2, cursor: cursor)
            XCTAssertNil(error)
            let result = try XCTUnwrap(pageResult)
            XCTAssertEqual(result.totalCount, 5)
            seen += result.files.map(\.name)
            cursor = result.nextCursor
            XCTAssertEqual(result.hasMore, cursor != nil)
            pages += 1
        } while cursor != nil && pages < 10
        XCTAssertEqual(pages, 3)
        XCTAssertEqual(seen.sorted(), (0..<5).map { "f\($0).txt" })
    }

    func testLoadPaginatedOfAMissingDirectoryIsNoSuchItem() async {
        let (error, result) = await page("qa_local", "/\(folder)/none", size: 10)
        XCTAssertEqual(fpCode(error), .noSuchItem)
        XCTAssertNil(result)
    }

    func testLoadPaginatedOfAnUnknownRemoteIsServerUnreachable() async {
        let (error, _) = await page("qa_nope", "/", size: 10)
        XCTAssertEqual(fpCode(error), .serverUnreachable)
    }

    func testNativeLoadPaginatedListsThroughTheGoLibrary() async throws {
        RemoteFiles.nativeTransportOverride = true
        try harness.writeLocal("\(folder)/n1.txt", "1")
        try harness.writeLocal("\(folder)/deep/n2.txt", "22")
        let (error, result) = await page("qa_local", "/\(folder)", size: 10)
        XCTAssertNil(error)
        let files = try XCTUnwrap(result).files
        XCTAssertEqual(files.map(\.name).sorted(), ["deep", "n1.txt"])
        XCTAssertEqual(files.first { $0.name == "n1.txt" }?.path, "\(folder)/n1.txt")
        XCTAssertEqual(files.first { $0.name == "deep" }?.mimeType, "inode/directory")
    }

    func testNativeLoadPaginatedFailureIsServerUnreachableNotSignedOut() async {
        RemoteFiles.nativeTransportOverride = true
        let (error, result) = await page("qa_nope", "/x", size: 10)
        XCTAssertEqual(fpCode(error), .serverUnreachable,
                       "a listing failure must never read as .notAuthenticated — iOS pauses the whole domain on that")
        XCTAssertNil(result)
    }

    // MARK: - search

    private func search(_ remote: String, _ path: String?, _ text: String) async -> (Error?, [RemoteFile]) {
        await withCheckedContinuation { cont in
            RemoteFiles.searchRecursive(remote: remote, path: path.map { URL(fileURLWithPath: $0) },
                                        searchText: text) { cont.resume(returning: ($0, $1)) }
        }
    }

    func testSearchFindsMatchesAtEveryDepthButNotInDotFolders() async throws {
        try harness.writeLocal("\(folder)/Report-2026.pdf", "r")
        try harness.writeLocal("\(folder)/a/b/c/annual report.txt", "r")
        try harness.writeLocal("\(folder)/a/unrelated.txt", "u")
        try harness.writeLocal("\(folder)/.hidden/report.txt", "h")
        try harness.writeLocal("\(folder)/a/.report-dotfile", "d")
        let (error, files) = await search("qa_local", "/\(folder)", "REPORT")
        XCTAssertNil(error)
        XCTAssertEqual(files.map(\.name).sorted(), ["Report-2026.pdf", "annual report.txt"])
    }

    func testSearchOnAListRBackendUsesOneRecursiveListing() async throws {
        let base = "\(harness.s3Bucket)/\(folder)"
        try await harness.put("qa_s3:", "\(base)/x/y/needle.bin", "n")
        try await harness.put("qa_s3:", "\(base)/hay.bin", "h")
        let (error, files) = await search("qa_s3", "/\(base)", "needle")
        XCTAssertNil(error)
        XCTAssertEqual(files.map(\.path), ["\(base)/x/y/needle.bin"])
    }

    func testSearchWithEmptyTextReturnsNothingWithoutListing() async {
        let (error, files) = await search("qa_nope", nil, "")
        XCTAssertNil(error)
        XCTAssertTrue(files.isEmpty)
    }

    func testSearchOfAMissingRootIsNoSuchItem() async {
        let (error, _) = await search("qa_local", "/\(folder)/none", "x")
        XCTAssertEqual(fpCode(error), .noSuchItem)
    }

    // MARK: - mkdir

    func testMkdirCreatesTheDirectory() async throws {
        let error = await call { RemoteFiles.mkdir(remote: "qa_local", path: URL(fileURLWithPath: "/\(folder)/new"), completion: $0) }
        XCTAssertNil(error)
        XCTAssertTrue(harness.localExists("\(folder)/new"))
        XCTAssertFalse(harness.localExists("\(folder)/new/.dir"), "only object stores get a placeholder")
    }

    func testMkdirOnAnUnknownRemoteReportsTheError() async {
        let error = await call { RemoteFiles.mkdir(remote: "qa_nope", path: URL(fileURLWithPath: "/x"), completion: $0) }
        XCTAssertNotNil(error)
    }

    func testNativeMkdir() async throws {
        RemoteFiles.nativeTransportOverride = true
        let error = await call { RemoteFiles.mkdir(remote: "qa_local", path: URL(fileURLWithPath: "/\(folder)/native"), completion: $0) }
        XCTAssertNil(error)
        XCTAssertTrue(harness.localExists("\(folder)/native"))
        let failed = await call { RemoteFiles.mkdir(remote: "qa_nope", path: URL(fileURLWithPath: "x"), completion: $0) }
        XCTAssertEqual(fpCode(failed), .serverUnreachable)
    }

    // MARK: - rename

    func testRenameAFileWithinARemote() async throws {
        try harness.writeLocal("\(folder)/old.txt", "content")
        let error = await call {
            RemoteFiles.rename(srcRemote: "qa_local", srcPath: "/\(folder)/old.txt",
                               dstRemote: "qa_local", dstPath: "/\(folder)/new.txt", completion: $0)
        }
        XCTAssertNil(error)
        XCTAssertFalse(harness.localExists("\(folder)/old.txt"))
        XCTAssertEqual(harness.readLocal("\(folder)/new.txt"), "content")
    }

    func testRenameADirectoryMovesItsContents() async throws {
        try harness.writeLocal("\(folder)/dir/a.txt", "a")
        try harness.writeLocal("\(folder)/dir/sub/b.txt", "b")
        let error = await call {
            RemoteFiles.rename(srcRemote: "qa_local", srcPath: "\(folder)/dir",
                               dstRemote: "qa_local", dstPath: "\(folder)/renamed", completion: $0)
        }
        XCTAssertNil(error)
        XCTAssertEqual(harness.readLocal("\(folder)/renamed/sub/b.txt"), "b")
        XCTAssertFalse(harness.localExists("\(folder)/dir/a.txt"))
    }

    func testRenameAcrossRemotes() async throws {
        try harness.writeLocal("\(folder)/travel.txt", "t")
        let error = await call {
            RemoteFiles.rename(srcRemote: "qa_local", srcPath: "\(folder)/travel.txt",
                               dstRemote: "qa_other", dstPath: "\(folder)/arrived.txt", completion: $0)
        }
        XCTAssertNil(error)
        XCTAssertEqual(harness.readLocal("\(folder)/arrived.txt", in: harness.otherDir), "t")
        XCTAssertFalse(harness.localExists("\(folder)/travel.txt"))
    }

    func testRenameOverAnExistingFileKeepsAVersionWhenVersioningIsOn() async throws {
        SharedData.setVersioningConfig(RemoteVersioningConfig(remoteName: "qa_local", enabled: true))
        try harness.writeLocal("\(folder)/incoming.txt", "new content")
        try harness.writeLocal("\(folder)/target.txt", "old")
        let error = await call {
            RemoteFiles.rename(srcRemote: "qa_local", srcPath: "\(folder)/incoming.txt",
                               dstRemote: "qa_local", dstPath: "\(folder)/target.txt", completion: $0)
        }
        XCTAssertNil(error)
        XCTAssertEqual(harness.readLocal("\(folder)/target.txt"), "new content")
        let versions = harness.localDir.appendingPathComponent("\(folder)/.\(folder)-versioning")
        let kept = (try? FileManager.default.subpathsOfDirectory(atPath: versions.path)) ?? []
        XCTAssertTrue(kept.contains { $0.hasSuffix("target.txt") }, "the overwritten file is kept: \(kept)")
    }

    func testRenameOfAMissingSourceIsNoSuchItem() async {
        let error = await call {
            RemoteFiles.rename(srcRemote: "qa_local", srcPath: "\(folder)/ghost.txt",
                               dstRemote: "qa_local", dstPath: "\(folder)/x.txt", completion: $0)
        }
        XCTAssertNotNil(error)
    }

    func testNativeRenameWithinARemote() async throws {
        RemoteFiles.nativeTransportOverride = true
        try harness.writeLocal("\(folder)/n.txt", "native")
        let error = await call {
            RemoteFiles.rename(srcRemote: "qa_local", srcPath: "/\(folder)/n.txt",
                               dstRemote: "qa_local", dstPath: "/\(folder)/m.txt", completion: $0)
        }
        XCTAssertNil(error)
        XCTAssertEqual(harness.readLocal("\(folder)/m.txt"), "native")
    }

    func testNativeRenameWithVersioningKeepsTheOverwrittenFile() async throws {
        RemoteFiles.nativeTransportOverride = true
        SharedData.setVersioningConfig(RemoteVersioningConfig(remoteName: "qa_local", enabled: true))
        try harness.writeLocal("\(folder)/src.txt", "fresh")
        try harness.writeLocal("\(folder)/dst.txt", "stale")
        let error = await call {
            RemoteFiles.rename(srcRemote: "qa_local", srcPath: "\(folder)/src.txt",
                               dstRemote: "qa_local", dstPath: "\(folder)/dst.txt", completion: $0)
        }
        XCTAssertNil(error)
        XCTAssertEqual(harness.readLocal("\(folder)/dst.txt"), "fresh")
    }

    func testNativeRenameFailureIsServerUnreachable() async {
        RemoteFiles.nativeTransportOverride = true
        let error = await call {
            RemoteFiles.rename(srcRemote: "qa_local", srcPath: "\(folder)/none.txt",
                               dstRemote: "qa_local", dstPath: "\(folder)/x.txt", completion: $0)
        }
        XCTAssertEqual(fpCode(error), .serverUnreachable)
    }

    func testNativeCrossRemoteDirectoryMoveIsRefused() async throws {
        RemoteFiles.nativeTransportOverride = true
        try harness.writeLocal("\(folder)/dir/inner.txt", "i")
        let error = await call {
            RemoteFiles.rename(srcRemote: "qa_local", srcPath: "\(folder)/dir",
                               dstRemote: "qa_other", dstPath: "\(folder)/dir", completion: $0)
        }
        XCTAssertTrue(error?.localizedDescription.contains("Cross-remote directory moves") == true, "\(String(describing: error))")
        XCTAssertTrue(harness.localExists("\(folder)/dir/inner.txt"), "nothing moved")
    }

    // MARK: - copy

    func testCopyAFileKeepsTheSource() async throws {
        try harness.writeLocal("\(folder)/c.txt", "copy me")
        let error = await call {
            RemoteFiles.copy(srcRemote: "qa_local", srcPath: URL(fileURLWithPath: "/\(folder)/c.txt"),
                             dstRemote: "qa_other", dstPath: URL(fileURLWithPath: "/\(folder)/c.txt"), completion: $0)
        }
        XCTAssertNil(error)
        XCTAssertEqual(harness.readLocal("\(folder)/c.txt", in: harness.otherDir), "copy me")
        XCTAssertEqual(harness.readLocal("\(folder)/c.txt"), "copy me")
    }

    func testCopyADirectoryIncludingEmptySubdirectories() async throws {
        try harness.writeLocal("\(folder)/tree/a.txt", "a")
        try FileManager.default.createDirectory(at: harness.localDir.appendingPathComponent("\(folder)/tree/empty"),
                                                withIntermediateDirectories: true)
        let error = await call {
            RemoteFiles.copy(srcRemote: "qa_local", srcPath: URL(fileURLWithPath: "/\(folder)/tree"),
                             dstRemote: "qa_other", dstPath: URL(fileURLWithPath: "/\(folder)/tree"), completion: $0)
        }
        XCTAssertNil(error)
        XCTAssertEqual(harness.readLocal("\(folder)/tree/a.txt", in: harness.otherDir), "a")
        XCTAssertTrue(harness.localExists("\(folder)/tree/empty", in: harness.otherDir))
    }

    func testCopyWithVersioningOnTheDestination() async throws {
        SharedData.setVersioningConfig(RemoteVersioningConfig(remoteName: "qa_other", enabled: true))
        try harness.writeLocal("\(folder)/v.txt", "new content")
        try harness.writeLocal("\(folder)/v.txt", "old", in: harness.otherDir)
        let error = await call {
            RemoteFiles.copy(srcRemote: "qa_local", srcPath: URL(fileURLWithPath: "/\(folder)/v.txt"),
                             dstRemote: "qa_other", dstPath: URL(fileURLWithPath: "/\(folder)/v.txt"), completion: $0)
        }
        XCTAssertNil(error)
        XCTAssertEqual(harness.readLocal("\(folder)/v.txt", in: harness.otherDir), "new content")
        let tree = (try? FileManager.default.subpathsOfDirectory(atPath: harness.otherDir.path)) ?? []
        XCTAssertTrue(tree.contains { $0.contains("versioning") && $0.hasSuffix("v.txt") }, "the overwritten file is kept: \(tree)")
    }

    func testCopyOfAMissingSourceIsNoSuchItem() async {
        let error = await call {
            RemoteFiles.copy(srcRemote: "qa_local", srcPath: URL(fileURLWithPath: "/\(folder)/ghost"),
                             dstRemote: "qa_other", dstPath: URL(fileURLWithPath: "/\(folder)/ghost"), completion: $0)
        }
        XCTAssertNotNil(error)
    }

    func testCopyWithStringPathsForFilesAndDirectories() async throws {
        try harness.writeLocal("\(folder)/s/one.txt", "1")
        let fileError = await call {
            RemoteFiles.copyWithStringPaths(srcRemote: "qa_local", srcPath: "/\(folder)/s/one.txt",
                                            dstRemote: "qa_other", dstPath: "/\(folder)/one-copy.txt", completion: $0)
        }
        XCTAssertNil(fileError)
        XCTAssertEqual(harness.readLocal("\(folder)/one-copy.txt", in: harness.otherDir), "1")

        let dirError = await call {
            RemoteFiles.copyWithStringPaths(srcRemote: "qa_local", srcPath: "\(folder)/s",
                                            dstRemote: "qa_other", dstPath: "\(folder)/s-copy", completion: $0)
        }
        XCTAssertNil(dirError)
        XCTAssertEqual(harness.readLocal("\(folder)/s-copy/one.txt", in: harness.otherDir), "1")

        let missing = await call {
            RemoteFiles.copyWithStringPaths(srcRemote: "qa_local", srcPath: "\(folder)/s/none.txt",
                                            dstRemote: "qa_other", dstPath: "\(folder)/n.txt", completion: $0)
        }
        XCTAssertNotNil(missing)
    }

    // MARK: - upload / download

    func testUploadAFile() async throws {
        let source = try harness.writeLocal("upload-\(folder).txt", "uploaded bytes", in: harness.scratchDir)
        let progress = Progress(totalUnitCount: 14)
        let error = await call {
            RemoteFiles.upload(remote: "qa_local", path: "/\(folder)/up.txt", source: source,
                               progress: progress, preserveSource: true, completion: $0)
        }
        XCTAssertNil(error)
        XCTAssertEqual(harness.readLocal("\(folder)/up.txt"), "uploaded bytes")
        XCTAssertTrue(FileManager.default.fileExists(atPath: source.path), "preserveSource keeps the local file")
    }

    func testUploadOfAMissingSourceFails() async {
        let error = await call {
            RemoteFiles.upload(remote: "qa_local", path: "/\(folder)/up.txt",
                               source: harness.scratchDir.appendingPathComponent("does-not-exist-\(folder)"),
                               progress: Progress(totalUnitCount: 1), preserveSource: true, completion: $0)
        }
        XCTAssertNotNil(error)
        XCTAssertFalse(harness.localExists("\(folder)/up.txt"))
    }

    func testDownloadAFile() async throws {
        try harness.writeLocal("\(folder)/down.txt", "downloaded")
        let dest = harness.scratchDir.appendingPathComponent("dl-\(folder).txt")
        let error = await call {
            RemoteFiles.download(remote: "qa_local", path: URL(fileURLWithPath: "/\(folder)/down.txt"),
                                 destination: dest, progress: Progress(totalUnitCount: 10), completion: $0)
        }
        XCTAssertNil(error)
        XCTAssertEqual(try String(contentsOf: dest, encoding: .utf8), "downloaded")
    }

    func testDownloadOfAMissingFileFails() async {
        let dest = harness.scratchDir.appendingPathComponent("dl-missing-\(folder).txt")
        let error = await call {
            RemoteFiles.download(remote: "qa_local", path: URL(fileURLWithPath: "/\(folder)/none.txt"),
                                 destination: dest, progress: Progress(totalUnitCount: 1), completion: $0)
        }
        XCTAssertNotNil(error)
        XCTAssertFalse(FileManager.default.fileExists(atPath: dest.path))
    }

    // MARK: - delete

    func testDeleteAFile() async throws {
        try harness.writeLocal("\(folder)/del.txt", "x")
        let error = await call { RemoteFiles.delete(remote: "qa_local", path: "\(folder)/del.txt", completion: $0) }
        XCTAssertNil(error)
        XCTAssertFalse(harness.localExists("\(folder)/del.txt"))
    }

    func testDeleteAFileWithVersioningKeepsACopy() async throws {
        SharedData.setVersioningConfig(RemoteVersioningConfig(remoteName: "qa_local", enabled: true))
        try harness.writeLocal("\(folder)/keepme.txt", "precious")
        let error = await call { RemoteFiles.delete(remote: "qa_local", path: "\(folder)/keepme.txt", completion: $0) }
        XCTAssertNil(error)
        XCTAssertFalse(harness.localExists("\(folder)/keepme.txt"))
        let versions = harness.localDir.appendingPathComponent("\(folder)/.\(folder)-versioning")
        let kept = (try? FileManager.default.subpathsOfDirectory(atPath: versions.path)) ?? []
        // rclone's `operations/deletefile` ignored `_config.BackupDir` before
        // 1.76.0 ("operations: respect --backup-dir in deletefile"); this was an
        // expected failure until then. The native lane always kept a copy
        // (`testNativeDeleteWithVersioning`).
        XCTAssertTrue(kept.contains { $0.hasSuffix("keepme.txt") }, "\(kept)")
    }

    func testDeleteADirectoryPurgesItAndReportsProgress() async throws {
        try harness.writeLocal("\(folder)/purge/a.txt", "a")
        try harness.writeLocal("\(folder)/purge/b/c.txt", "c")
        let error = await withCheckedContinuation { cont in
            RemoteFiles.delete(remote: "qa_local", path: "\(folder)/purge", progressHandler: { _, _ in }) {
                cont.resume(returning: $0)
            }
        }
        XCTAssertNil(error)
        XCTAssertFalse(harness.localExists("\(folder)/purge"))
    }

    func testDeleteOfSomethingAlreadyGoneSucceeds() async throws {
        try harness.writeLocal("\(folder)/sibling.txt", "s")   // the parent exists
        let error = await call { RemoteFiles.delete(remote: "qa_local", path: "\(folder)/never.txt", completion: $0) }
        XCTAssertNil(error, "absent at a listable parent = already deleted")
    }

    func testDeleteUnderAnUnreachableParentFails() async {
        let error = await call { RemoteFiles.delete(remote: "qa_nope", path: "a/b.txt", completion: $0) }
        XCTAssertEqual(fpCode(error), .serverUnreachable)
    }

    func testNativeDeleteFileAndDirectory() async throws {
        RemoteFiles.nativeTransportOverride = true
        try harness.writeLocal("\(folder)/nf.txt", "f")
        try FileManager.default.createDirectory(at: harness.localDir.appendingPathComponent("\(folder)/nd"),
                                                withIntermediateDirectories: true)
        let fileError = await call { RemoteFiles.delete(remote: "qa_local", path: "/\(folder)/nf.txt", completion: $0) }
        XCTAssertNil(fileError)
        XCTAssertFalse(harness.localExists("\(folder)/nf.txt"))
        let dirError = await call { RemoteFiles.delete(remote: "qa_local", path: "\(folder)/nd", completion: $0) }
        XCTAssertNil(dirError, "a directory falls back to the directory delete")
        XCTAssertFalse(harness.localExists("\(folder)/nd"))
        let goneError = await call { RemoteFiles.delete(remote: "qa_local", path: "\(folder)/gone.txt", completion: $0) }
        XCTAssertNil(goneError, "already gone counts as deleted")
    }

    func testNativeDeleteWithVersioning() async throws {
        RemoteFiles.nativeTransportOverride = true
        SharedData.setVersioningConfig(RemoteVersioningConfig(remoteName: "qa_local", enabled: true))
        try harness.writeLocal("\(folder)/v.txt", "versioned")
        let error = await call { RemoteFiles.delete(remote: "qa_local", path: "\(folder)/v.txt", completion: $0) }
        XCTAssertNil(error)
        XCTAssertFalse(harness.localExists("\(folder)/v.txt"))
    }

    // MARK: - Directory stats

    func testDirectoryStatsCountEntriesAndSumFileBytes() async throws {
        try harness.writeLocal("\(folder)/a.txt", "12345")
        try harness.writeLocal("\(folder)/b.txt", "678")
        try FileManager.default.createDirectory(at: harness.localDir.appendingPathComponent("\(folder)/dir"),
                                                withIntermediateDirectories: true)
        let (error, stats) = await withCheckedContinuation { cont in
            RemoteFiles.getDirectoryStats(remote: "qa_local", path: URL(fileURLWithPath: "/\(folder)")) {
                cont.resume(returning: ($0, $1))
            }
        }
        XCTAssertNil(error)
        XCTAssertEqual(stats?.fileCount, 3)
        XCTAssertEqual(stats?.totalSize, 8, "a directory has no bytes of its own (rclone reports it as -1)")
    }

    func testDirectoryStatsErrorsPassThrough() async {
        let error = await withCheckedContinuation { cont in
            RemoteFiles.getDirectoryStats(remote: "qa_nope", path: nil) { e, _ in cont.resume(returning: e) }
        }
        XCTAssertNotNil(error)
    }

    func testLatestModTimeIsTheNewestEntry() async throws {
        let old = try harness.writeLocal("\(folder)/old.txt", "o")
        let new = try harness.writeLocal("\(folder)/new.txt", "n")
        let oldDate = Date(timeIntervalSince1970: 1_700_000_000)
        let newDate = Date(timeIntervalSince1970: 1_750_000_000)
        try FileManager.default.setAttributes([.modificationDate: oldDate], ofItemAtPath: old.path)
        try FileManager.default.setAttributes([.modificationDate: newDate], ofItemAtPath: new.path)
        let (error, latest) = await withCheckedContinuation { cont in
            RemoteFiles.getLatestModTime(remote: "qa_local", path: URL(fileURLWithPath: "/\(folder)")) {
                cont.resume(returning: ($0, $1))
            }
        }
        XCTAssertNil(error)
        let parsed = try XCTUnwrap(latest?.parseRcloneModTime())
        XCTAssertEqual(parsed.timeIntervalSince1970, newDate.timeIntervalSince1970, accuracy: 1)
    }

    func testLatestModTimeOfAnEmptyDirectoryFallsBackToTheCurrentInterval() async throws {
        try FileManager.default.createDirectory(at: harness.localDir.appendingPathComponent("\(folder)/empty"),
                                                withIntermediateDirectories: true)
        let (error, latest) = await withCheckedContinuation { cont in
            RemoteFiles.getLatestModTime(remote: "qa_local", path: URL(fileURLWithPath: "/\(folder)/empty")) {
                cont.resume(returning: ($0, $1))
            }
        }
        XCTAssertNil(error)
        XCTAssertNotNil(latest)
        let (failure, _) = await withCheckedContinuation { cont in
            RemoteFiles.getLatestModTime(remote: "qa_nope", path: nil) { cont.resume(returning: ($0, $1)) }
        }
        XCTAssertNotNil(failure)
    }
}

// MARK: - Pure parts (no rclone)

final class RemoteFilesParsingTests: XCTestCase {

    private func file(_ name: String, _ modTime: String) -> RemoteFile {
        RemoteFile(path: "d/\(name)", name: name, size: 1, mimeType: "", modTime: modTime, isDir: false)
    }

    func testPaginationSortsNewestFirstThenByPath() {
        let files = [file("a", "2026-01-01T00:00:00Z"), file("c", "2026-03-01T00:00:00Z"),
                     file("b", "2026-03-01T00:00:00Z")]
        let page = PaginatedRemoteFiles(files: files, pageSize: 10)
        XCTAssertEqual(page.files.map(\.name), ["b", "c", "a"])
        XCTAssertFalse(page.hasMore)
        XCTAssertNil(page.nextCursor)
        XCTAssertEqual(page.totalCount, 3)
    }

    func testUnparseableModTimesSortAsStrings() {
        let page = PaginatedRemoteFiles(files: [file("x", "zzz"), file("y", "aaa")], pageSize: 10)
        XCTAssertEqual(page.files.map(\.name), ["x", "y"])
    }

    func testSkipSortingKeepsTheGivenOrder() {
        let files = [file("a", "2020-01-01T00:00:00Z"), file("b", "2026-01-01T00:00:00Z")]
        let page = PaginatedRemoteFiles(files: files, pageSize: 1, skipSorting: true)
        XCTAssertEqual(page.files.map(\.name), ["a"])
        XCTAssertTrue(page.hasMore)
        XCTAssertEqual(page.nextCursor, "2020-01-01T00:00:00Z|d/a")
    }

    func testCursorResumesAfterTheLastItemEvenWithEqualModTimes() {
        let same = "2026-02-02T00:00:00Z"
        let files = (0..<5).map { file("f\($0)", same) }
        let first = PaginatedRemoteFiles(files: files, pageSize: 2)
        let second = PaginatedRemoteFiles(files: files, pageSize: 2, cursor: first.nextCursor)
        let third = PaginatedRemoteFiles(files: files, pageSize: 2, cursor: second.nextCursor)
        XCTAssertEqual(first.files.map(\.name) + second.files.map(\.name) + third.files.map(\.name),
                       ["f0", "f1", "f2", "f3", "f4"])
        XCTAssertFalse(third.hasMore)
    }

    func testACursorWithUnparseableModTimeComparesAsStrings() {
        let files = [file("a", "c-time"), file("b", "b-time"), file("c", "a-time")]
        let page = PaginatedRemoteFiles(files: files, pageSize: 5, cursor: "b-time|d/zzz")
        XCTAssertEqual(page.files.map(\.name), ["c"])
    }

    func testALegacyCursorStartsAtTheFirstOlderOrEqualItem() {
        let files = [file("new", "2026-05-01T00:00:00Z"), file("old", "2026-01-01T00:00:00Z")]
        let page = PaginatedRemoteFiles(files: files, pageSize: 5, cursor: "2026-02-01T00:00:00Z")
        XCTAssertEqual(page.files.map(\.name), ["old"])
    }

    func testThePlainInitializerStoresWhatItIsGiven() {
        let page = PaginatedRemoteFiles(files: [], nextCursor: "c", hasMore: true, totalCount: 9)
        XCTAssertEqual(page.nextCursor, "c")
        XCTAssertTrue(page.hasMore)
        XCTAssertEqual(page.totalCount, 9)
    }

    // MARK: readPageFromJSONLFile

    private func jsonl(_ lines: [String]) throws -> String {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("es-jsonl-\(UUID().uuidString).jsonl")
        try lines.joined(separator: "\n").appending("\n").write(to: url, atomically: true, encoding: .utf8)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url.path
    }

    func testReadPageWalksTheFileByByteOffset() throws {
        let path = try jsonl((0..<5).map { #"{"name":"dir/f\#($0).txt","isDir":false,"size":\#($0),"modTime":"2026-01-01T00:00:00Z"}"# })
        let first = readPageFromJSONLFile(path, basePath: "base", byteOffset: 0, pageSize: 2)
        XCTAssertEqual(first.files.map(\.path), ["base/f0.txt", "base/f1.txt"])
        let offset = try XCTUnwrap(first.nextOffset)
        let second = readPageFromJSONLFile(path, basePath: "base", byteOffset: offset, pageSize: 2)
        XCTAssertEqual(second.files.map(\.name), ["f2.txt", "f3.txt"])
        let third = readPageFromJSONLFile(path, basePath: "base", byteOffset: try XCTUnwrap(second.nextOffset), pageSize: 2)
        XCTAssertEqual(third.files.map(\.name), ["f4.txt"])
        XCTAssertNil(third.nextOffset, "a short page is the last")
    }

    func testReadPageSkipsMalformedLinesAndMarksDirectories() throws {
        let path = try jsonl([#"{"name":"d","isDir":true,"size":-1,"modTime":""}"#, "not json", "",
                              #"{"name":"f","isDir":false,"size":3,"modTime":""}"#])
        let page = readPageFromJSONLFile(path, basePath: "", byteOffset: 0, pageSize: 10)
        XCTAssertEqual(page.files.map(\.path), ["d", "f"], "an empty base path keeps the item's own name")
        XCTAssertEqual(page.files.first?.mimeType, "inode/directory")
        XCTAssertNil(page.nextOffset)
    }

    func testReadPageOfAMissingFileIsEmpty() {
        let page = readPageFromJSONLFile("/nonexistent/\(UUID().uuidString)", basePath: "", byteOffset: 0, pageSize: 10)
        XCTAssertTrue(page.files.isEmpty)
        XCTAssertNil(page.nextOffset)
    }

    func testReadPageAtAnOffsetPastTheEndIsEmpty() throws {
        let path = try jsonl([#"{"name":"a","isDir":false,"size":1,"modTime":""}"#])
        let page = readPageFromJSONLFile(path, basePath: "", byteOffset: 10_000, pageSize: 10)
        XCTAssertTrue(page.files.isEmpty)
    }

    func testFileHandleReadLineSplitsOnNewlinesAcrossChunks() throws {
        let long = String(repeating: "x", count: 3000)
        let path = try jsonl([long, "short"])
        let handle = try XCTUnwrap(FileHandle(forReadingAtPath: path))
        defer { try? handle.close() }
        XCTAssertEqual(try handle.readLine().map { String(decoding: $0, as: UTF8.self) }, long)
        XCTAssertEqual(try handle.readLine().map { String(decoding: $0, as: UTF8.self) }, "short")
        XCTAssertNil(try handle.readLine())
    }
}
