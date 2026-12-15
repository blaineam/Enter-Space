//
//  RemoteFilesNativeListingTests.swift
//  EnterSpaceTests
//
//  The File Provider extension's listing path, minus the Go library: the JSONL
//  files a native listing is written to, their temp-file encryption, the
//  streaming and whole-file parsers, the rclone.conf chain walk that finds the
//  local folder behind a remote, and the stored folder bookmarks. Everything
//  reads files this test writes into its own temp directory.
//

import XCTest
import CryptoKit
import FileProvider
@testable import EnterSpace

final class RemoteFilesNativeListingTests: XCTestCase {

    private var dir: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("rf-parse-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        // With the QA override set the shared password is empty and the
        // keychain is never read, so the parsers see "no key".
        let dead = try XCTUnwrap(HermeticRclone.freeLoopbackPort())
        Rclone.qaRcUrlOverride = URL(string: "http://127.0.0.1:\(dead)/")
    }

    override func tearDownWithError() throws {
        Rclone.qaRcUrlOverride = nil
        try? FileManager.default.removeItem(at: dir)
        try super.tearDownWithError()
    }

    // MARK: - Fixtures

    private func line(_ name: String, dir isDir: Bool = false, size: Int64 = 1, mod: String = "2026-01-01T00:00:00Z") -> String {
        "{\"name\":\"\(name)\",\"isDir\":\(isDir),\"size\":\(size),\"modTime\":\"\(mod)\"}"
    }

    @discardableResult
    private func jsonl(_ lines: [String], name: String = "list.jsonl", trailingNewline: Bool = true) throws -> URL {
        let url = dir.appendingPathComponent(name)
        try Data((lines.joined(separator: "\n") + (trailingNewline ? "\n" : "")).utf8).write(to: url)
        return url
    }

    private func encrypt(_ plain: String, key: SymmetricKey) throws -> Data {
        let box = try AES.GCM.seal(Data(plain.utf8), using: key)
        return Data(box.combined!.base64EncodedString().utf8)
    }

    private let key = tempFileDecryptionKey(password: "correct horse")

    // MARK: - Temp-file encryption

    func testTheKeyIsDerivedFromThePasswordAndSalt() throws {
        XCTAssertNil(tempFileDecryptionKey(password: ""))
        let a = try XCTUnwrap(tempFileDecryptionKey(password: "pw"))
        let b = try XCTUnwrap(tempFileDecryptionKey(password: "pw"))
        let c = try XCTUnwrap(tempFileDecryptionKey(password: "other"))
        let bytes = { (k: SymmetricKey) in k.withUnsafeBytes { Data($0) } }
        XCTAssertEqual(bytes(a), bytes(b))
        XCTAssertNotEqual(bytes(a), bytes(c))
        XCTAssertEqual(bytes(a), Data(SHA256.hash(data: Data("pwenter-space-temp-files-v1".utf8))))
    }

    func testPlainJSONLinesPassThroughWithoutAskingForAKey() {
        let plain = Data(line("a.txt").utf8)
        let out = decryptLine(plain, key: { XCTFail("a plain JSON line must not need a key"); return nil })
        XCTAssertEqual(out, plain)
    }

    func testNonBase64LinesPassThrough() {
        let junk = Data("not base64 at all !!".utf8)
        XCTAssertEqual(decryptLine(junk, key: { self.key }), junk)
    }

    func testEncryptedLineRoundTrips() throws {
        let cipher = try encrypt(line("secret.txt"), key: XCTUnwrap(key))
        XCTAssertEqual(String(decoding: decryptLine(cipher, key: { self.key }), as: UTF8.self), line("secret.txt"))
    }

    func testEncryptedLineWithoutAKeyOrWithTheWrongKeyIsReturnedUntouched() throws {
        let cipher = try encrypt(line("secret.txt"), key: XCTUnwrap(key))
        XCTAssertEqual(decryptLine(cipher, key: { nil }), cipher)
        let wrong = tempFileDecryptionKey(password: "wrong")
        XCTAssertEqual(decryptLine(cipher, key: { wrong }), cipher)
        // Valid base64 that is not a sealed box (too short) is also left alone.
        let shortB64 = Data("QUJD".utf8)
        XCTAssertEqual(decryptLine(shortB64, key: { self.key }), shortB64)
    }

    func testProgressDataDecryptsPlainAndCipher() throws {
        let plain = "file.bin|50|100|50.0"
        XCTAssertEqual(decryptProgressData(Data(plain.utf8), key: { self.key }), plain, "plaintext with separators is not base64")
        let cipher = try encrypt(plain, key: XCTUnwrap(key))
        XCTAssertEqual(decryptProgressData(cipher, key: { self.key }), plain)
        XCTAssertEqual(decryptProgressData(cipher, key: { nil }), String(decoding: cipher, as: UTF8.self))
        let wrong = tempFileDecryptionKey(password: "wrong")
        XCTAssertEqual(decryptProgressData(cipher, key: { wrong }), String(decoding: cipher, as: UTF8.self))
        XCTAssertNil(decryptProgressData(Data([0xFF, 0xFE, 0xFD]), key: { self.key }), "not UTF-8")
    }

    // MARK: - parseNativeFileList

    func testNativeListAtTheRootKeepsNamesAsPaths() throws {
        let json = "[" + [line("a.txt", size: 3), line("sub", dir: true, size: -1)].joined(separator: ",") + "]"
        let files = try XCTUnwrap(parseNativeFileList(json))
        XCTAssertEqual(files.map(\.path), ["a.txt", "sub"])
        XCTAssertEqual(files[0].size, 3)
        XCTAssertFalse(files[0].isDir)
        XCTAssertTrue(files[1].isDir)
        XCTAssertEqual(files[1].mimeType, "inode/directory")
    }

    func testNativeListUnderAFolderRebasesTheLastComponent() throws {
        let json = "[" + [line("mirror/privuma/crypt", dir: true), line("plain.txt")].joined(separator: ",") + "]"
        let files = try XCTUnwrap(parseNativeFileList(json, basePath: "mirror/privuma"))
        XCTAssertEqual(files.map(\.path), ["mirror/privuma/crypt", "mirror/privuma/plain.txt"])
        XCTAssertEqual(files.map(\.name), ["crypt", "plain.txt"])
    }

    func testNativeListRejectsMalformedJSON() {
        XCTAssertNil(parseNativeFileList("{ nope"))
        XCTAssertNil(parseNativeFileList("[{\"name\":\"x\"}]"), "missing fields")
        XCTAssertEqual(parseNativeFileList("[]")?.count, 0)
    }

    // MARK: - parseNativeFileListFromFile

    func testWholeFileParseReadsEveryLineAndSkipsBadOnes() throws {
        let url = try jsonl([line("a.txt"), "", "garbage", line("b/c.txt", size: 9), line("d", dir: true)])
        let files = try XCTUnwrap(parseNativeFileListFromFile(url.path))
        XCTAssertEqual(files.map(\.path), ["a.txt", "b/c.txt", "d"])
        XCTAssertEqual(files[1].name, "c.txt")
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path), "the caller deletes the file, not the parser")
    }

    func testWholeFileParseRebasesUnderAFolderAndHandlesNoTrailingNewline() throws {
        let url = try jsonl([line("x/one.txt"), line("two.txt")], trailingNewline: false)
        let files = try XCTUnwrap(parseNativeFileListFromFile(url.path, basePath: "Photos"))
        XCTAssertEqual(files.map(\.path), ["Photos/one.txt", "Photos/two.txt"])
    }

    func testWholeFileParseOfAnEmptyOrMissingFile() throws {
        let empty = dir.appendingPathComponent("empty.jsonl")
        try Data().write(to: empty)
        XCTAssertEqual(parseNativeFileListFromFile(empty.path)?.count, 0)
        XCTAssertNil(parseNativeFileListFromFile(dir.appendingPathComponent("missing.jsonl").path))
    }

    func testWholeFileParseSeesEncryptedLines() throws {
        // With no shared password in the test host the line is returned as-is
        // and fails to decode; the plain line next to it still parses.
        let cipher = try encrypt(line("hidden.txt"), key: XCTUnwrap(key))
        let url = dir.appendingPathComponent("mixed.jsonl")
        var data = cipher; data.append(0x0A); data.append(Data((line("plain.txt") + "\n").utf8))
        try data.write(to: url)
        let files = try XCTUnwrap(parseNativeFileListFromFile(url.path))
        XCTAssertTrue(files.map(\.name).contains("plain.txt"))
    }

    // MARK: - parseAndStreamFile

    private final class Collector: @unchecked Sendable {
        let lock = NSLock()
        var batches: [[RemoteFile]] = []
        var completed: [Error?] = []
        func add(_ b: [RemoteFile]) { lock.lock(); batches.append(b); lock.unlock() }
        func done(_ e: Error?) { lock.lock(); completed.append(e); lock.unlock() }
    }

    func testStreamingDeliversFullBatchesThenTheRemainderAndDeletesTheFile() throws {
        let url = try jsonl((0..<7).map { line("f\($0).txt") })
        let c = Collector()
        parseAndStreamFile(url.path, basePath: "", batchSize: 3, onBatch: c.add, onComplete: c.done)
        XCTAssertEqual(c.batches.map(\.count), [3, 3, 1])
        XCTAssertEqual(c.batches.flatMap { $0 }.map(\.name), (0..<7).map { "f\($0).txt" })
        XCTAssertEqual(c.completed.count, 1)
        XCTAssertNil(c.completed[0])
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path), "streamed temp files are deleted as soon as they are open")
    }

    func testStreamingExactMultipleOfTheBatchSizeSendsNoEmptyTail() throws {
        let url = try jsonl((0..<4).map { line("f\($0)") })
        let c = Collector()
        parseAndStreamFile(url.path, batchSize: 2, onBatch: c.add, onComplete: c.done)
        XCTAssertEqual(c.batches.map(\.count), [2, 2])
    }

    func testStreamingSkipsMalformedLinesAndRebasesPaths() throws {
        let url = try jsonl([line("a/one.txt"), "{broken", "", line("two.txt", dir: true)])
        let c = Collector()
        parseAndStreamFile(url.path, basePath: "Docs", batchSize: 100, onBatch: c.add, onComplete: c.done)
        XCTAssertEqual(c.batches.count, 1)
        XCTAssertEqual(c.batches[0].map(\.path), ["Docs/one.txt", "Docs/two.txt"])
        XCTAssertEqual(c.batches[0].map(\.isDir), [false, true])
        XCTAssertNil(c.completed.first ?? nil)
    }

    func testStreamingAnEmptyFileCompletesWithoutBatches() throws {
        let url = dir.appendingPathComponent("empty.jsonl")
        try Data().write(to: url)
        let c = Collector()
        parseAndStreamFile(url.path, onBatch: c.add, onComplete: c.done)
        XCTAssertTrue(c.batches.isEmpty)
        XCTAssertEqual(c.completed.count, 1)
    }

    func testStreamingAMissingFileReportsServerUnreachable() {
        let c = Collector()
        parseAndStreamFile(dir.appendingPathComponent("gone.jsonl").path, onBatch: c.add, onComplete: c.done)
        XCTAssertTrue(c.batches.isEmpty)
        XCTAssertEqual(c.completed.count, 1)
        XCTAssertEqual((c.completed[0] as? NSFileProviderError)?.code, .serverUnreachable)
    }

    // MARK: - underlyingLocalPath

    private let conf = """
    [home]
    type = alias
    remote = /Users/me/Shared Docs

    [quoted]
    type = alias
    remote = "/Users/me/With Spaces"

    [viaAlias]
    type = alias
    remote = home:sub

    [vault]
    type = crypt
    remote = home:vault
    password = x

    [vault2]
    type = crypt
    remote = viaAlias:more

    [badcrypt]
    type = crypt
    remote = nocolon

    [cloud]
    type = s3
    remote = bucket

    [cryptOnCloud]
    type = crypt
    remote = cloud:enc

    [notype]
    remote = /x

    [noremote]
    type = alias

    [loopA]
    type = alias
    remote = loopB:

    [loopB]
    type = alias
    remote = loopA:

    [bare]
    type = alias
    remote = home
    """

    func testAnAliasOfAnAbsolutePathIsLocal() {
        XCTAssertEqual(underlyingLocalPath(inConfig: conf, for: "home"), "/Users/me/Shared Docs")
        XCTAssertEqual(underlyingLocalPath(inConfig: conf, for: "quoted"), "/Users/me/With Spaces")
    }

    func testChainsFollowAliasesAndCrypts() {
        XCTAssertEqual(underlyingLocalPath(inConfig: conf, for: "viaAlias"), "/Users/me/Shared Docs")
        XCTAssertEqual(underlyingLocalPath(inConfig: conf, for: "vault"), "/Users/me/Shared Docs")
        XCTAssertEqual(underlyingLocalPath(inConfig: conf, for: "vault2"), "/Users/me/Shared Docs")
        XCTAssertEqual(underlyingLocalPath(inConfig: conf, for: "bare"), "/Users/me/Shared Docs", "an alias to a bare remote name")
    }

    func testNonLocalAndBrokenChainsAreNil() {
        for name in ["cloud", "cryptOnCloud", "badcrypt", "notype", "noremote", "missing"] {
            XCTAssertNil(underlyingLocalPath(inConfig: conf, for: name), name)
        }
        XCTAssertNil(underlyingLocalPath(inConfig: conf, for: "loopA"), "a cycle stops after ten hops")
        XCTAssertNil(underlyingLocalPath(inConfig: "", for: "home"))
    }

    // MARK: - Folder bookmarks

    func testABookmarkResolvesBackToItsFolder() throws {
        let folder = dir.appendingPathComponent("granted", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let data = try folder.bookmarkData()
        let bookmark = LocalBookmarkData(name: "granted", bookmarkData: data)
        let resolved = try XCTUnwrap(bookmark.resolveURL())
        XCTAssertEqual(resolved.resolvingSymlinksInPath().path, folder.resolvingSymlinksInPath().path)
        XCTAssertFalse(bookmark.isStale)

        // The record is what the app stores in its defaults.
        let roundTrip = try JSONDecoder().decode(LocalBookmarkData.self, from: JSONEncoder().encode(bookmark))
        XCTAssertEqual(roundTrip.id, bookmark.id)
        XCTAssertEqual(roundTrip.name, "granted")
    }

    func testAnUnresolvableBookmarkIsNil() {
        let bookmark = LocalBookmarkData(name: "broken", bookmarkData: Data("not a bookmark".utf8))
        XCTAssertNil(bookmark.resolveURL())
    }
}
