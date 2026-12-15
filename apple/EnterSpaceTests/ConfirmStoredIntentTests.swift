//
//  ConfirmStoredIntentTests.swift
//  EnterSpaceTests
//
//  "Confirm File Stored": a file counts as stored only when the remote has
//  it at the size (and checksum) the caller wrote. Hermetic: mocked file
//  operations, no rclone, no network.
//

import XCTest
@testable import EnterSpace

private final class StatOps: IntentFileOperating, @unchecked Sendable {
    var info: (size: Int64, modTime: Date?, isDir: Bool)?
    var hash: String?
    var failStat = false
    var hashCalls = 0

    func ensureReady() async throws {}
    func copy(srcRemote: String, srcPath: String, dstRemote: String, dstPath: String) async throws {}
    func move(srcRemote: String, srcPath: String, dstRemote: String, dstPath: String) async throws {}
    func deleteFile(remote: String, path: String) async throws {}
    func mkdir(remote: String, path: String) async throws {}
    func upload(remote: String, destinationPath: String, sourceFile: URL) async throws {}
    func download(remote: String, path: String, to destination: URL) async throws {}
    func publicLink(remote: String, path: String, expire: String?) async throws -> String { "" }
    func writeText(remote: String, path: String, text: String) async throws {}
    func sizeOf(remote: String, path: String) async throws -> (count: Int, bytes: Int64) { (0, 0) }
    func fileInfo(remote: String, path: String) async throws -> (size: Int64, modTime: Date?, isDir: Bool)? {
        if failStat { throw EnterSpaceIntentError.message("offline") }
        return info
    }
    func remoteSHA256(remote: String, path: String) async throws -> String? {
        hashCalls += 1
        return hash
    }
}

final class ConfirmStoredIntentTests: XCTestCase {

    private func check(_ ops: StatOps, bytes: Int64 = 100, sha: String? = nil) async -> StoredStatusAppEnum {
        await StoredConfirmation.check(
            remote: "dav", path: "Photos/a.heic", expectedBytes: bytes, expectedSHA256: sha, using: ops)
    }

    func testMissingFileIsNotStored() async {
        let ops = StatOps()
        let status = await check(ops)
        XCTAssertEqual(status, .missing)
    }

    func testFolderInPlaceOfFileIsNotStored() async {
        let ops = StatOps()
        ops.info = (0, nil, true)
        let status = await check(ops)
        XCTAssertEqual(status, .missing)
    }

    func testMatchingSizeIsStored() async {
        let ops = StatOps()
        ops.info = (100, nil, false)
        let status = await check(ops)
        XCTAssertEqual(status, .stored)
        XCTAssertEqual(ops.hashCalls, 0, "no hash is fetched when none was asked for")
    }

    func testWrongSizeIsRefusedWithoutHashing() async {
        let ops = StatOps()
        ops.info = (40, nil, false)
        let status = await check(ops, sha: "ab")
        XCTAssertEqual(status, .sizeMismatch)
        XCTAssertEqual(ops.hashCalls, 0)
    }

    func testChecksumMustMatchWhenGiven() async {
        let ops = StatOps()
        ops.info = (100, nil, false)
        ops.hash = "ABCD"
        let same = await check(ops, sha: "abcd")
        XCTAssertEqual(same, .stored)
        ops.hash = "ffff"
        let different = await check(ops, sha: "abcd")
        XCTAssertEqual(different, .hashMismatch)
        ops.hash = nil
        let unknown = await check(ops, sha: "abcd")
        XCTAssertEqual(unknown, .unreachable, "a hash that can't be had never confirms")
    }

    func testUnreachableRemoteNeverConfirms() async {
        let ops = StatOps()
        ops.failStat = true
        let status = await check(ops)
        XCTAssertEqual(status, .unreachable)
    }
}

/// rclone's stat answers lowercase keys; reading `Size` made every file 0 bytes.
final class FileInfoParsingTests: XCTestCase {
    func testLowercaseKeysFromRclone() {
        let info = LiveIntentFileOperations.parseFileInfo(
            ["exists": true, "name": "a.jpg", "size": NSNumber(value: 937068), "modTime": "2026-12-05T10:11:12Z"])
        XCTAssertEqual(info.size, 937068)
        XCTAssertFalse(info.isDir)
        XCTAssertNotNil(info.modTime)
    }

    func testCapitalizedKeysStillWork() {
        let info = LiveIntentFileOperations.parseFileInfo(["Size": 12, "IsDir": false])
        XCTAssertEqual(info.size, 12)
    }

    func testFractionalModTime() {
        let info = LiveIntentFileOperations.parseFileInfo(["size": 1, "modTime": "2026-12-05T10:11:12.123456789Z"])
        XCTAssertNotNil(info.modTime)
    }
}
