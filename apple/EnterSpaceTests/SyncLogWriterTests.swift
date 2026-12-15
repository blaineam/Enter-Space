//
//  SyncLogWriterTests.swift
//  EnterSpaceTests
//
//  The encrypted per-execution log: record round trip, bounded in-memory tail,
//  header re-wrap on a password roll (records untouched), and graceful handling
//  of wrong keys / truncated files. Each test uses a random execution id and
//  deletes its own file.
//

import XCTest
import CryptoKit
@testable import EnterSpace

final class SyncLogWriterTests: XCTestCase {

    private var ids: [UUID] = []

    override func tearDown() {
        for id in ids { SyncLogWriter.deleteLog(executionId: id) }
        ids = []
        super.tearDown()
    }

    private func newID() -> UUID {
        let id = UUID()
        ids.append(id)
        return id
    }

    private func entry(_ name: String, op: String = "copied", inProgress: Bool = false, t: TimeInterval = 1_700_000_000) -> SyncLogEntry {
        SyncLogEntry(timestamp: Date(timeIntervalSince1970: t), fileName: name, fileSize: 10,
                     bytesTransferred: 10, operation: op, isInProgress: inProgress)
    }

    /// The writer wraps under the stable KEK when one resolves, else the password.
    private func readPassword(_ fallback: String) -> String {
        SyncLogWriter.preferredKEKMaterial(fallbackPassword: fallback)
    }

    func testDeriveKEKIsDeterministicAndEmptyFallsBack() {
        func bytes(_ k: SymmetricKey) -> Data { k.withUnsafeBytes { Data($0) } }
        XCTAssertEqual(bytes(SyncLogWriter.deriveKEK(from: "a")), bytes(SyncLogWriter.deriveKEK(from: "a")))
        XCTAssertNotEqual(bytes(SyncLogWriter.deriveKEK(from: "a")), bytes(SyncLogWriter.deriveKEK(from: "b")))
        XCTAssertEqual(bytes(SyncLogWriter.deriveKEK(from: "")),
                       bytes(SyncLogWriter.deriveKEK(from: "enterspace-sync-log-fallback")))
        XCTAssertEqual(bytes(SyncLogWriter.deriveKEK(from: "a")).count, 32)
    }

    func testHeaderConstantsMatchDocumentedLayout() {
        XCTAssertEqual(SyncLogWriter.headerTotalSize, 65)
        XCTAssertEqual(SyncLogWriter.wrappedDEKSize, 60)
        XCTAssertEqual(SyncLogWriter.fileFormatVersion, 2)
    }

    func testLogFileURLIsNamedByExecutionId() {
        let id = UUID()
        let url = SyncLogWriter.logFileURL(for: id)
        XCTAssertEqual(url.lastPathComponent, "\(id.uuidString).encjsonl")
        XCTAssertEqual(url.deletingLastPathComponent().lastPathComponent, "sync-logs")
    }

    func testAppendedEntriesRoundTripThroughDisk() async {
        let id = newID()
        let w = SyncLogWriter(executionId: id, password: "pw")
        await w.append(entry("a.txt"))
        await w.appendBatch([entry("b.txt", op: "deleted"), entry("c.txt")])
        await w.close()
        let read = SyncLogWriter.readAllEntries(executionId: id, password: readPassword("pw"))
        XCTAssertEqual(read.map(\.fileName), ["a.txt", "b.txt", "c.txt"])
        XCTAssertEqual(read[1].operation, "deleted")
        XCTAssertEqual(read[0].timestamp, Date(timeIntervalSince1970: 1_700_000_000))
    }

    func testFileIsNotPlaintext() async throws {
        let id = newID()
        let w = SyncLogWriter(executionId: id, password: "pw")
        await w.append(entry("super-secret-name.txt"))
        await w.close()
        let raw = try Data(contentsOf: SyncLogWriter.logFileURL(for: id))
        XCTAssertEqual(raw[0], SyncLogWriter.fileFormatVersion)
        XCTAssertNil(raw.range(of: Data("super-secret-name".utf8)))
    }

    func testNoFileUntilFirstAppend() async {
        let id = newID()
        let w = SyncLogWriter(executionId: id, password: "pw")
        await w.close()
        XCTAssertFalse(FileManager.default.fileExists(atPath: SyncLogWriter.logFileURL(for: id).path))
        XCTAssertTrue(SyncLogWriter.readAllEntries(executionId: id, password: "pw").isEmpty)
    }

    func testRecentTailIsBoundedAndKeepsNewest() async {
        let id = newID()
        let w = SyncLogWriter(executionId: id, password: "pw", maxRecentEntries: 3)
        for i in 0..<5 { await w.append(entry("f\(i)")) }
        let recent = await w.recent()
        let count = await w.recentCount()
        XCTAssertEqual(count, 3)
        XCTAssertEqual(recent.map(\.fileName), ["f2", "f3", "f4"])
        await w.close()
        // Disk keeps everything even though the tail is bounded.
        XCTAssertEqual(SyncLogWriter.readAllEntries(executionId: id, password: readPassword("pw")).count, 5)
    }

    func testRemoveInProgressEntriesOnlyDropsMatchingInProgressRows() async {
        let id = newID()
        let w = SyncLogWriter(executionId: id, password: "pw")
        await w.append(entry("a", op: "transferring", inProgress: true))
        await w.append(entry("a", op: "copied"))
        await w.append(entry("b", op: "transferring", inProgress: true))
        await w.removeInProgressEntries(matching: "a")
        let names = await w.recent().map { "\($0.fileName):\($0.isInProgress)" }
        XCTAssertEqual(names, ["a:false", "b:true"])
        await w.close()
    }

    func testWrongPasswordYieldsNoEntries() async {
        let id = newID()
        let w = SyncLogWriter(executionId: id, password: "pw")
        await w.append(entry("a"))
        await w.close()
        XCTAssertTrue(SyncLogWriter.readAllEntries(executionId: id, password: "definitely-not-it").isEmpty)
    }

    func testRewrapMakesNewPasswordWorkWithoutTouchingRecords() async throws {
        let id = newID()
        let w = SyncLogWriter(executionId: id, password: "old")
        await w.append(entry("a"))
        await w.append(entry("b"))
        await w.rewrap(newPassword: "new-secret")
        await w.append(entry("c"))  // written after the roll, same DEK
        await w.close()
        let read = SyncLogWriter.readAllEntries(executionId: id, password: "new-secret")
        XCTAssertEqual(read.map(\.fileName), ["a", "b", "c"])
        XCTAssertTrue(SyncLogWriter.readAllEntries(executionId: id, password: "old").isEmpty)
    }

    func testRewrapFileMigratesOrphanAndRefusesWrongOldPassword() async throws {
        let id = newID()
        let w = SyncLogWriter(executionId: id, password: "x")
        await w.append(entry("a"))
        await w.close()
        let url = SyncLogWriter.logFileURL(for: id)
        let current = readPassword("x")

        // Wrong old password: file stays readable under the real one.
        SyncLogWriter.rewrapFile(at: url, oldPassword: "nope", newPassword: "zzz")
        XCTAssertEqual(SyncLogWriter.readAllEntries(executionId: id, password: current).count, 1)
        XCTAssertTrue(SyncLogWriter.readAllEntries(executionId: id, password: "zzz").isEmpty)

        SyncLogWriter.rewrapFile(at: url, oldPassword: current, newPassword: "zzz")
        XCTAssertEqual(SyncLogWriter.readAllEntries(executionId: id, password: "zzz").map(\.fileName), ["a"])
        XCTAssertTrue(SyncLogWriter.readAllEntries(executionId: id, password: current).isEmpty)
    }

    func testRewrapFileIgnoresMissingAndGarbageFiles() throws {
        let missing = FileManager.default.temporaryDirectory.appendingPathComponent("nope-\(UUID()).encjsonl")
        SyncLogWriter.rewrapFile(at: missing, oldPassword: "a", newPassword: "b")  // must not crash
        let junk = FileManager.default.temporaryDirectory.appendingPathComponent("junk-\(UUID()).encjsonl")
        defer { try? FileManager.default.removeItem(at: junk) }
        let bytes = Data(repeating: 0x07, count: 100)
        try bytes.write(to: junk)
        SyncLogWriter.rewrapFile(at: junk, oldPassword: "a", newPassword: "b")
        XCTAssertEqual(try Data(contentsOf: junk), bytes, "bad version byte: left untouched")
    }

    func testTruncatedTailKeepsEarlierRecords() async throws {
        let id = newID()
        let w = SyncLogWriter(executionId: id, password: "pw")
        await w.append(entry("a"))
        await w.append(entry("b"))
        await w.close()
        let url = SyncLogWriter.logFileURL(for: id)
        var data = try Data(contentsOf: url)
        data.removeLast(5)  // cut into the last record
        try data.write(to: url)
        let read = SyncLogWriter.readAllEntries(executionId: id, password: readPassword("pw"))
        XCTAssertEqual(read.map(\.fileName), ["a"])
    }

    func testCorruptedMiddleRecordIsSkipped() async throws {
        let id = newID()
        let w = SyncLogWriter(executionId: id, password: "pw")
        await w.append(entry("a"))
        await w.append(entry("b"))
        await w.append(entry("c"))
        await w.close()
        let url = SyncLogWriter.logFileURL(for: id)
        var data = try Data(contentsOf: url)
        // Flip a byte inside record 2's ciphertext (skip its 4-byte length).
        let first = Int(data[65]) | Int(data[66]) << 8 | Int(data[67]) << 16 | Int(data[68]) << 24
        let secondBody = 65 + 4 + first + 4 + 20
        data[secondBody] ^= 0xFF
        try data.write(to: url)
        let read = SyncLogWriter.readAllEntries(executionId: id, password: readPassword("pw"))
        XCTAssertEqual(read.map(\.fileName), ["a", "c"])
    }

    func testDeleteLogRemovesFile() async {
        let id = newID()
        let w = SyncLogWriter(executionId: id, password: "pw")
        await w.append(entry("a"))
        await w.close()
        XCTAssertTrue(FileManager.default.fileExists(atPath: SyncLogWriter.logFileURL(for: id).path))
        SyncLogWriter.deleteLog(executionId: id)
        XCTAssertFalse(FileManager.default.fileExists(atPath: SyncLogWriter.logFileURL(for: id).path))
    }
}
