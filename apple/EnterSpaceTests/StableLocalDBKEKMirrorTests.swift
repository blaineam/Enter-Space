//
//  StableLocalDBKEKMirrorTests.swift
//  EnterSpaceTests
//
//  `resolve(for:)` runs on whatever thread opens an encrypted store, which
//  at launch is the MAIN thread. Its Keychain-hit path used to mirror the
//  KEK to iCloud KVS (`set` + `synchronize`) on every call, and those are
//  synchronous XPC calls to syncdefaultsd. A wedged daemon therefore froze
//  the app at launch (beachball, 7.2.3 (1178)): the main thread sat in
//  ScheduledSyncManager.loadScheduledSyncs -> StableLocalDBKEK.mirror.
//
//  Hermetic: the KVS write is a hook, the Keychain is the in-memory test
//  store, and a "wedged daemon" is a writer that blocks on a semaphore.
//

import XCTest
@testable import EnterSpace

final class StableLocalDBKEKMirrorTests: XCTestCase {

    private let purpose = StableLocalDBKEK.Purpose.theaterArtwork
    private var savedWriter: ((String, String) -> Void)?

    override func setUp() {
        super.setUp()
        savedWriter = StableLocalDBKEK.kvsWriter
        StableLocalDBKEK._resetMirrorStateForTests()
    }

    override func tearDown() {
        StableLocalDBKEK.kvsWriter = savedWriter
        StableLocalDBKEK._resetMirrorStateForTests()
        super.tearDown()
    }

    private func seedKeychain(_ value: String) {
        KeychainManager.shared.setStringDeviceLocal(value, forKey: purpose.keychainKey)
    }

    /// Hands out a writer that records calls and optionally blocks.
    private final class Recorder: @unchecked Sendable {
        private let lock = NSLock()
        private var _calls: [(key: String, value: String)] = []
        let gate = DispatchSemaphore(value: 0)
        let blocks: Bool
        init(blocks: Bool) { self.blocks = blocks }
        var calls: [(key: String, value: String)] { lock.lock(); defer { lock.unlock() }; return _calls }
        func write(_ key: String, _ value: String) {
            lock.lock(); _calls.append((key, value)); lock.unlock()
            if blocks { gate.wait() }
        }
    }

    func testResolveDoesNotWaitOnAWedgedKVSDaemon() {
        seedKeychain("kek-a")
        let daemon = Recorder(blocks: true)
        StableLocalDBKEK.kvsWriter = { daemon.write($0, $1) }
        addTeardownBlock { for _ in 0..<8 { daemon.gate.signal() } }   // free the blocked writer

        let returned = expectation(description: "resolve returned")
        DispatchQueue.global().async {
            XCTAssertEqual(StableLocalDBKEK.resolve(for: self.purpose), .ready("kek-a"))
            returned.fulfill()
        }
        wait(for: [returned], timeout: 2)
    }

    func testKVSMirroredOncePerKEKValue() {
        seedKeychain("kek-a")
        let rec = Recorder(blocks: false)
        StableLocalDBKEK.kvsWriter = { rec.write($0, $1) }

        for _ in 0..<3 { _ = StableLocalDBKEK.resolve(for: purpose) }
        StableLocalDBKEK._drainMirrorQueueForTests()

        XCTAssertEqual(rec.calls.count, 1, "an unchanged KEK is mirrored to KVS once, not on every resolve")
        XCTAssertEqual(rec.calls.first?.key, purpose.kvsKey)
        XCTAssertEqual(rec.calls.first?.value, "kek-a")
    }

    func testChangedKEKIsMirroredAgain() {
        let rec = Recorder(blocks: false)
        StableLocalDBKEK.kvsWriter = { rec.write($0, $1) }

        seedKeychain("kek-a")
        _ = StableLocalDBKEK.resolve(for: purpose)
        seedKeychain("kek-b")
        _ = StableLocalDBKEK.resolve(for: purpose)
        StableLocalDBKEK._drainMirrorQueueForTests()

        XCTAssertEqual(rec.calls.map(\.value), ["kek-a", "kek-b"])
    }
}
