//
//  UploadLedgerTests.swift
//  EnterSpaceTests
//
//  The upload ledger the File Provider extension writes for other apps in
//  the App Group. Hermetic: a temp folder stands in for the container.
//

import XCTest
@testable import EnterSpace

final class UploadLedgerTests: XCTestCase {
    private var dir: URL!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ledger-\(UUID().uuidString)", isDirectory: true)
    }
    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: dir) }

    private func entry(_ key: String, _ state: UploadLedgerEntry.State = .uploaded,
                       size: Int64 = 10, at date: Date = Date(), error: String? = nil) -> UploadLedgerEntry {
        UploadLedgerEntry(key: key, state: state, size: size, remoteModTime: "2026-10-19T10:00:00Z",
                          sha256: "ab", updatedAt: date, error: error)
    }

    func testRecordedEntryReadsBack() throws {
        XCTAssertTrue(UploadLedger.record(entry("pcloud/Photos/a.heic"), in: dir))
        let read = try XCTUnwrap(UploadLedger.entry(forKey: "pcloud/Photos/a.heic", in: dir))
        XCTAssertEqual(read.state, .uploaded)
        XCTAssertEqual(read.size, 10)
        XCTAssertEqual(read.sha256, "ab")
        XCTAssertNil(UploadLedger.entry(forKey: "pcloud/other", in: dir))
    }

    func testStatesReplaceEachOtherForOneKey() throws {
        UploadLedger.recordPending(key: "r/a", size: 5, in: dir)
        XCTAssertEqual(UploadLedger.entry(forKey: "r/a", in: dir)?.state, .pending)
        UploadLedger.recordFailed(key: "r/a", size: 5, error: "offline", in: dir)
        XCTAssertEqual(UploadLedger.entry(forKey: "r/a", in: dir)?.state, .failed)
        XCTAssertEqual(UploadLedger.entry(forKey: "r/a", in: dir)?.error, "offline")
        UploadLedger.recordUploaded(key: "r/a", size: 5, remoteModTime: nil, sha256: nil, in: dir)
        XCTAssertEqual(UploadLedger.entry(forKey: "r/a", in: dir)?.state, .uploaded)
        XCTAssertEqual(UploadLedger.entries(in: dir).count, 1)
    }

    func testLongErrorsAreBounded() throws {
        UploadLedger.recordFailed(key: "r/a", size: 1, error: String(repeating: "x", count: 5000), in: dir)
        XCTAssertEqual(UploadLedger.entry(forKey: "r/a", in: dir)?.error?.count, UploadLedger.maxErrorLength)
    }

    func testNoContainerIsHarmless() {
        XCTAssertFalse(UploadLedger.record(entry("r/a"), in: nil))
        XCTAssertNil(UploadLedger.entry(forKey: "r/a", in: nil))
        XCTAssertTrue(UploadLedger.entries(in: nil).isEmpty)
    }

    func testConcurrentWritersNeverCorruptAnEntry() throws {
        DispatchQueue.concurrentPerform(iterations: 200) { index in
            // Eight keys, many writers each, mixed states.
            let state: UploadLedgerEntry.State = index % 3 == 0 ? .pending : (index % 3 == 1 ? .failed : .uploaded)
            UploadLedger.record(entry("r/file-\(index % 8)", state, size: Int64(index)), in: dir)
        }
        let all = UploadLedger.entries(in: dir)
        XCTAssertEqual(all.count, 8, "every entry decodes, none is half-written")
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: dir.path)
            .filter { !$0.hasSuffix(".json") }
        XCTAssertTrue(leftovers.isEmpty, "no temp files left behind: \(leftovers)")
    }

    func testOldEntriesArePruned() throws {
        let now = Date()
        UploadLedger.record(entry("r/old"), in: dir)
        let oldDate = now.addingTimeInterval(-(UploadLedger.maxAge + 100))
        try FileManager.default.setAttributes(
            [.modificationDate: oldDate],
            ofItemAtPath: dir.appendingPathComponent(UploadLedger.fileName(forKey: "r/old")).path)
        UploadLedger.record(entry("r/new"), in: dir, now: now)
        UploadLedger.prune(in: dir, now: now)
        XCTAssertNil(UploadLedger.entry(forKey: "r/old", in: dir))
        XCTAssertNotNil(UploadLedger.entry(forKey: "r/new", in: dir))
    }

    /// Recording must not scan the whole ledger each time: after one prune, writes within the
    /// interval leave an over-full directory alone, and the next due prune bounds it again.
    func testRecordingDoesNotPruneOnEveryWrite() throws {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let now = Date()
        UploadLedger.pruneIfDue(in: dir, now: now)          // first call is due, marks the time
        let extra = 5
        for index in 0..<(UploadLedger.maxEntries + extra) {
            let url = dir.appendingPathComponent(UploadLedger.fileName(forKey: "r/g\(index)"))
            try JSONEncoder().encode(["x": index]).write(to: url)
        }
        UploadLedger.record(entry("r/after"), in: dir, now: now.addingTimeInterval(1))
        let during = try FileManager.default.contentsOfDirectory(atPath: dir.path).count
        XCTAssertGreaterThan(during, UploadLedger.maxEntries, "no scan inside the interval")
        UploadLedger.record(entry("r/later"), in: dir, now: now.addingTimeInterval(UploadLedger.pruneInterval + 1))
        let after = try FileManager.default.contentsOfDirectory(atPath: dir.path).count
        XCTAssertLessThanOrEqual(after, UploadLedger.maxEntries, "a due prune bounds it again")
    }

    func testCountIsBoundedKeepingTheNewest() throws {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let now = Date()
        let extra = 25
        for index in 0..<(UploadLedger.maxEntries + extra) {
            let url = dir.appendingPathComponent(UploadLedger.fileName(forKey: "r/f\(index)"))
            try JSONEncoder().encode(["x": index]).write(to: url)
            try FileManager.default.setAttributes(
                [.modificationDate: now.addingTimeInterval(Double(index) - 100_000)], ofItemAtPath: url.path)
        }
        UploadLedger.prune(in: dir, now: now)
        let remaining = try FileManager.default.contentsOfDirectory(atPath: dir.path)
        XCTAssertEqual(remaining.count, UploadLedger.maxEntries)
        XCTAssertFalse(remaining.contains(UploadLedger.fileName(forKey: "r/f0")), "the oldest went")
        XCTAssertTrue(remaining.contains(UploadLedger.fileName(forKey: "r/f\(UploadLedger.maxEntries + extra - 1)")))
    }

    func testSHA256OfFile() throws {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let file = dir.appendingPathComponent("f.bin")
        try Data("abc".utf8).write(to: file)
        XCTAssertEqual(UploadLedger.sha256(ofFileAt: file),
                       "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
        XCTAssertNil(UploadLedger.sha256(ofFileAt: file, maxBytes: 2), "too large to hash cheaply")
    }
}
