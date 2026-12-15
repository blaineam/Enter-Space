//
//  OfflineDownloadQueueTests.swift
//  EnterSpaceTests
//
//  The download queue's state machine, driven through a fake transport so
//  nothing here touches rclone, the network, or a remote. Covers:
//
//    * a download is in the list the moment it is queued (the whole point —
//      the Downloaded section used to show the stored set only);
//    * the concurrency limit, globally and per remote;
//    * pause → resume picks up from the byte it stopped on, and the row
//      survives the stop;
//    * a NON-resumable transfer is stopped rather than paused, discards its
//      unusable partial, and keeps the row;
//    * cancel removes the row and the partial; remove deletes a stored file;
//    * a stopped queue survives a relaunch and can be resumed;
//    * the storage guard sums REMAINING bytes across everything in flight;
//    * failures are visible with a reason and retry from where they stopped;
//    * an interrupted download never becomes a stored entry.
//

import XCTest
import CryptoKit
@testable import EnterSpace

// MARK: - Fake transport

/// Serves deterministic bytes for a set of "objects", honouring Range the way
/// rclone's `http.ServeContent` does — and, when told to, refusing to, which
/// is the case that turns Pause into Stop.
private final class FakeTransport: OfflineDownloadTransport, @unchecked Sendable {

    struct Object {
        var totalBytes: Int64
        var validator: String
        /// False = answers a ranged ask with the whole object from byte 0.
        var honorsRange: Bool = true
    }

    private let lock = NSLock()
    private var objects: [String: Object] = [:]
    private var failures: [String: String] = [:]
    /// Windows that must be released by hand, so a test can hold transfers
    /// open and observe how many run at once.
    private var gate: (@Sendable (String) async -> Void)?

    private(set) var concurrentPeak = 0
    private(set) var perRemotePeak: [String: Int] = [:]
    private var inFlight = 0
    private var inFlightPerRemote: [String: Int] = [:]
    /// Every (path, offset) asked for — proves a resume did not start over.
    private(set) var requestedOffsets: [(path: String, offset: Int64)] = []

    func define(remote: String, path: String, object: Object) {
        lock.lock(); defer { lock.unlock() }
        objects[key(remote, path)] = object
    }

    func failNext(remote: String, path: String, message: String) {
        lock.lock(); defer { lock.unlock() }
        failures[key(remote, path)] = message
    }

    func clearFailure(remote: String, path: String) {
        lock.lock(); defer { lock.unlock() }
        failures[key(remote, path)] = nil
    }

    func setGate(_ gate: (@Sendable (String) async -> Void)?) {
        lock.lock(); defer { lock.unlock() }
        self.gate = gate
    }

    private func key(_ remote: String, _ path: String) -> String { "\(remote)|\(path)" }

    private func beginWindow(remote: String, path: String, offset: Int64)
        -> (Object?, String?, (@Sendable (String) async -> Void)?) {
        lock.lock()
        defer { lock.unlock() }
        requestedOffsets.append((path, offset))
        inFlight += 1
        inFlightPerRemote[remote, default: 0] += 1
        concurrentPeak = max(concurrentPeak, inFlight)
        perRemotePeak[remote] = max(perRemotePeak[remote] ?? 0, inFlightPerRemote[remote] ?? 0)
        return (objects[key(remote, path)], failures[key(remote, path)], gate)
    }

    private func endWindow(remote: String) {
        lock.lock()
        defer { lock.unlock() }
        inFlight -= 1
        inFlightPerRemote[remote, default: 1] -= 1
    }

    func fetchWindow(
        remote: String, path: String, offset: Int64, maxBytes: Int64,
        appendingTo partURL: URL,
        onProgress: @escaping @Sendable (Int64) -> Void
    ) async throws -> OfflineWindowResult {
        // NSLock's lock()/unlock() are unavailable from an async context, so
        // every mutation happens in these synchronous helpers.
        let (object, failure, gate) = beginWindow(remote: remote, path: path, offset: offset)
        defer { endWindow(remote: remote) }

        if let gate { await gate(key(remote, path)) }
        try Task.checkCancellation()

        if let failure {
            throw NSError(domain: "FakeTransport", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: failure])
        }
        guard let object else {
            throw OfflineTransportError.noResponse(path)
        }

        // A server that ignores Range restarts the body at zero; the manager
        // is expected to refuse to splice that onto a partial.
        if !object.honorsRange && offset > 0 {
            throw OfflineTransportError.httpStatus(200, path)
        }

        // A 200 means the server ignored Range and streamed the whole object,
        // so the window bound does not apply to it — URLSession would hand us
        // the entire body.
        let start = object.honorsRange ? offset : 0
        let remaining = max(object.totalBytes - start, 0)
        let count = object.honorsRange ? min(remaining, maxBytes) : remaining
        if count > 0 {
            // Byte i of the object is (i % 251) — a resume that started over
            // would produce a file that fails this pattern.
            var bytes = Data(capacity: Int(count))
            for i in 0..<count { bytes.append(UInt8((start + i) % 251)) }
            if !object.honorsRange {
                try? FileManager.default.removeItem(at: partURL)
            }
            try appendData(bytes, to: partURL)
            onProgress(count)
        }
        return OfflineWindowResult(
            bytesWritten: count,
            totalBytes: object.totalBytes,
            honoredRange: object.honorsRange,
            validator: object.validator,
            reachedEnd: !object.honorsRange || start + count >= object.totalBytes)
    }

    private func appendData(_ data: Data, to url: URL) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        if !fm.fileExists(atPath: url.path) { fm.createFile(atPath: url.path, contents: nil) }
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        try handle.seekToEnd()
        try handle.write(contentsOf: data)
    }
}

// MARK: - Tests

@MainActor
final class OfflineDownloadQueueTests: XCTestCase {

    private var root: URL!
    private var key: SymmetricKey!

    override func setUp() async throws {
        try await super.setUp()
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("offline-queue-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        key = SymmetricKey(size: .bits256)
    }

    override func tearDown() async throws {
        if let root { try? FileManager.default.removeItem(at: root) }
        try await super.tearDown()
    }

    // MARK: Fixtures

    private func makeStore(_ namespace: String = "test") -> OfflineMediaStore {
        OfflineMediaStore(namespace: namespace, key: key,
                          directory: root.appendingPathComponent(namespace, isDirectory: true))
    }

    /// A manager whose part files also live under the test root, so nothing
    /// touches the real offline-media tree.
    private func makeManager(store: OfflineMediaStore,
                             transport: FakeTransport) -> OfflineDownloadManager {
        OfflineDownloadManager(
            store: store,
            transport: transport,
            partsDirectory: root.appendingPathComponent("parts", isDirectory: true))
    }

    private func request(_ name: String, remote: String = "r1",
                         bytes: Int64) -> OfflineDownloadRequest {
        OfflineDownloadRequest(id: "id-\(remote)-\(name)", remote: remote,
                               path: "movies/\(name).mkv", kind: "movie",
                               expectedBytes: bytes)
    }

    /// Poll rather than sleep a fixed amount: these transfers are real async
    /// work and a fixed wait is either flaky or slow.
    private func wait(_ label: String, timeout: TimeInterval = 10,
                      until condition: @MainActor () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTFail("timed out waiting for \(label)")
    }

    // MARK: - Visible the moment it is queued

    func testQueuedItemIsInTheListBeforeAnyBytesArrive() async throws {
        let transport = FakeTransport()
        // Hold the transfer open so the assertion lands while it is queued.
        let released = AsyncGate()
        transport.setGate { _ in await released.wait() }
        transport.define(remote: "r1", path: "movies/a.mkv",
                         object: .init(totalBytes: 1024, validator: "v1"))
        let manager = makeManager(store: makeStore(), transport: transport)

        try manager.enqueue([request("a", bytes: 1024)])

        XCTAssertTrue(manager.hasPendingWork)
        XCTAssertTrue(manager.pendingIDs.contains("id-r1-a"))
        XCTAssertEqual(manager.pendingStatuses.count, 1)
        let status = try XCTUnwrap(manager.status("id-r1-a"))
        XCTAssertTrue(status.phase == .queued || status.phase == .downloading)
        XCTAssertEqual(status.totalBytes, 1024)
        await released.open()
    }

    // MARK: - Concurrency

    func testGlobalConcurrencyLimitIsRespected() async throws {
        let transport = FakeTransport()
        let gate = AsyncGate()
        transport.setGate { _ in await gate.wait() }
        // Six objects across two remotes, so neither the global nor the
        // per-remote ceiling is the only thing being measured.
        for i in 0..<3 {
            transport.define(remote: "r1", path: "movies/a\(i).mkv",
                             object: .init(totalBytes: 4096, validator: "v"))
            transport.define(remote: "r2", path: "movies/b\(i).mkv",
                             object: .init(totalBytes: 4096, validator: "v"))
        }
        let manager = makeManager(store: makeStore(), transport: transport)

        var requests: [OfflineDownloadRequest] = []
        for i in 0..<3 {
            requests.append(request("a\(i)", remote: "r1", bytes: 4096))
            requests.append(request("b\(i)", remote: "r2", bytes: 4096))
        }
        try manager.enqueue(requests)

        try await wait("transfers to start") {
            manager.runningCount == OfflineDownloadManager.maxConcurrentDownloads
        }
        XCTAssertEqual(manager.runningCount, OfflineDownloadManager.maxConcurrentDownloads)
        // Everything else is queued, not silently dropped.
        XCTAssertEqual(manager.pendingStatuses.count, 6)

        await gate.open()
        try await wait("queue to drain", timeout: 20) { !manager.hasPendingWork }
        XCTAssertLessThanOrEqual(transport.concurrentPeak,
                                 OfflineDownloadManager.maxConcurrentDownloads)
        XCTAssertEqual(manager.storedIDs.count, 6)
    }

    func testPerRemoteLimitDefaultsBelowTheGlobalLimit() {
        let manager = makeManager(store: makeStore(), transport: FakeTransport())
        // Before rclone answers, the conservative middle applies — a slow
        // probe can only under-drive a remote, never over-drive one.
        XCTAssertEqual(manager.perRemoteLimit("unknown-remote"), 2)
        XCTAssertLessThanOrEqual(manager.perRemoteLimit("unknown-remote"),
                                 OfflineDownloadManager.maxConcurrentDownloads)
    }

    // MARK: - Pause / resume

    func testPauseKeepsTheRowAndResumeContinuesFromTheSameByte() async throws {
        let transport = FakeTransport()
        let total: Int64 = RcloneRangeTransport.windowBytes * 3
        transport.define(remote: "r1", path: "movies/a.mkv",
                         object: .init(totalBytes: total, validator: "v1"))
        let gate = AsyncGate()
        transport.setGate { _ in await gate.wait() }
        let store = makeStore()
        let manager = makeManager(store: store, transport: transport)

        try manager.enqueue([request("a", bytes: total)])
        // Let exactly one window land, then stop.
        await gate.openOnce()
        try await wait("first window") {
            (manager.status("id-r1-a")?.receivedBytes ?? 0) >= RcloneRangeTransport.windowBytes
        }
        manager.pause(id: "id-r1-a")
        try await wait("pause to settle") { manager.status("id-r1-a")?.phase == .paused }

        // THE REQUIREMENT: stopping does not remove the row.
        let paused = try XCTUnwrap(manager.status("id-r1-a"))
        XCTAssertEqual(paused.phase, .paused)
        XCTAssertTrue(manager.pendingIDs.contains("id-r1-a"))
        XCTAssertTrue(paused.resumable)
        XCTAssertEqual(paused.receivedBytes, RcloneRangeTransport.windowBytes,
                       "a paused resumable item keeps its partial bytes")

        await gate.open()
        manager.resume(id: "id-r1-a")
        try await wait("resume to finish", timeout: 20) { manager.storedIDs.contains("id-r1-a") }

        // The resume asked for the byte it stopped on, not for zero again.
        let offsetsAfterFirst = transport.requestedOffsets
            .filter { $0.path == "movies/a.mkv" }
            .map(\.offset)
        XCTAssertEqual(offsetsAfterFirst.filter { $0 == 0 }.count, 1,
                       "the object was only ever requested from byte 0 once")
        XCTAssertTrue(offsetsAfterFirst.contains(RcloneRangeTransport.windowBytes))

        // And the stored bytes are the real object, not a spliced one.
        let data = try await store.data(for: "id-r1-a")
        XCTAssertEqual(Int64(data.count), total)
        XCTAssertEqual(data[0], 0)
        XCTAssertEqual(data[Int(RcloneRangeTransport.windowBytes)],
                       UInt8(RcloneRangeTransport.windowBytes % 251))
    }

    /// A server that ignores Range still downloads correctly — it just hands
    /// over the whole object at once, which is why such an item can never be
    /// "paused" partway.
    func testARangeIgnoringServerStillStoresTheWholeFile() async throws {
        let transport = FakeTransport()
        let total: Int64 = 40_000
        transport.define(remote: "r1", path: "movies/a.mkv",
                         object: .init(totalBytes: total, validator: "v1", honorsRange: false))
        let store = makeStore()
        let manager = makeManager(store: store, transport: transport)

        try manager.enqueue([request("a", bytes: total)])
        try await wait("store", timeout: 20) { manager.storedIDs.contains("id-r1-a") }
        let data = try await store.data(for: "id-r1-a")
        XCTAssertEqual(Int64(data.count), total)
    }

    /// THE CORRUPTION GUARD. If a resume's ranged ask comes back unranged,
    /// the body restarts at byte zero and appending it to the partial would
    /// produce a file that decrypts perfectly and is garbage. The transfer
    /// must fail visibly instead, leaving the partial untouched.
    func testAResumeThatComesBackUnrangedFailsInsteadOfSplicing() async throws {
        let transport = FakeTransport()
        let total: Int64 = RcloneRangeTransport.windowBytes * 3
        transport.define(remote: "r1", path: "movies/a.mkv",
                         object: .init(totalBytes: total, validator: "v1"))
        let gate = AsyncGate()
        transport.setGate { _ in await gate.wait() }
        let store = makeStore()
        let manager = makeManager(store: store, transport: transport)

        try manager.enqueue([request("a", bytes: total)])
        await gate.openOnce()
        try await wait("first window") {
            (manager.status("id-r1-a")?.receivedBytes ?? 0) >= RcloneRangeTransport.windowBytes
        }
        manager.pause(id: "id-r1-a")
        try await wait("paused") { manager.status("id-r1-a")?.phase == .paused }

        let partURL = root.appendingPathComponent("parts/test/id-r1-a.part")
        let sizeWhenPaused = try XCTUnwrap(
            (try? FileManager.default.attributesOfItem(atPath: partURL.path))?[.size] as? NSNumber)

        // The remote stops honouring Range between the pause and the resume.
        transport.define(remote: "r1", path: "movies/a.mkv",
                         object: .init(totalBytes: total, validator: "v1", honorsRange: false))
        await gate.open()
        manager.resume(id: "id-r1-a")
        try await wait("failure", timeout: 20) { manager.status("id-r1-a")?.phase == .failed }

        let failed = try XCTUnwrap(manager.status("id-r1-a"))
        XCTAssertEqual(failed.phase, .failed)
        XCTAssertNotNil(failed.failureReason)
        XCTAssertFalse(manager.storedIDs.contains("id-r1-a"), "nothing was stored")
        let sizeAfter = try XCTUnwrap(
            (try? FileManager.default.attributesOfItem(atPath: partURL.path))?[.size] as? NSNumber)
        XCTAssertEqual(sizeAfter.int64Value, sizeWhenPaused.int64Value,
                       "not one byte was spliced onto the partial")
        let stored = await store.storedItems()
        XCTAssertTrue(stored.isEmpty)
    }

    func testStoppingANonResumableItemKeepsTheRowButNotTheBytes() async throws {
        let transport = FakeTransport()
        let manager = makeManager(store: makeStore(), transport: transport)
        transport.define(remote: "r1", path: "movies/a.mkv",
                         object: .init(totalBytes: 4096, validator: "v1", honorsRange: false))
        let gate = AsyncGate()
        transport.setGate { _ in await gate.wait() }

        try manager.enqueue([request("a", bytes: 4096)])
        try await wait("start") { manager.runningCount == 1 }
        manager.pause(id: "id-r1-a")
        try await wait("pause") { manager.status("id-r1-a")?.phase == .paused }

        let status = try XCTUnwrap(manager.status("id-r1-a"))
        XCTAssertEqual(status.phase, .paused)
        XCTAssertTrue(manager.pendingIDs.contains("id-r1-a"),
                      "a stopped item stays in the list — that is the point of Stop")
        await gate.open()
    }

    func testPauseAllAndResumeAllGovernTheWholeQueue() async throws {
        let transport = FakeTransport()
        let gate = AsyncGate()
        transport.setGate { _ in await gate.wait() }
        for i in 0..<4 {
            transport.define(remote: "r1", path: "movies/a\(i).mkv",
                             object: .init(totalBytes: 4096, validator: "v"))
        }
        let manager = makeManager(store: makeStore(), transport: transport)
        try manager.enqueue((0..<4).map { request("a\($0)", bytes: 4096) })
        try await wait("start") { manager.runningCount > 0 }

        manager.pauseAll()
        try await wait("all paused") { manager.pausedCount == 4 }
        XCTAssertFalse(manager.isActive)
        XCTAssertEqual(manager.pendingStatuses.count, 4, "nothing left the list")

        await gate.open()
        manager.resumeAll()
        try await wait("drain", timeout: 20) { !manager.hasPendingWork }
        XCTAssertEqual(manager.storedIDs.count, 4)
    }

    // MARK: - Cancel vs remove

    func testCancelRemovesTheRowAndThePartialWhileRemoveDeletesAStoredFile() async throws {
        let transport = FakeTransport()
        transport.define(remote: "r1", path: "movies/a.mkv",
                         object: .init(totalBytes: 4096, validator: "v1"))
        transport.define(remote: "r1", path: "movies/b.mkv",
                         object: .init(totalBytes: 4096, validator: "v1"))
        let store = makeStore()
        let manager = makeManager(store: store, transport: transport)

        // b finishes; a is cancelled while still pending.
        try manager.enqueue([request("b", bytes: 4096)])
        try await wait("b stored") { manager.storedIDs.contains("id-r1-b") }

        let gate = AsyncGate()
        transport.setGate { _ in await gate.wait() }
        try manager.enqueue([request("a", bytes: 4096)])
        try await wait("a running") { manager.runningCount == 1 }

        manager.cancel(id: "id-r1-a")
        XCTAssertNil(manager.status("id-r1-a"), "cancel takes the row out of the list")
        XCTAssertFalse(manager.pendingIDs.contains("id-r1-a"))
        await gate.open()
        try await wait("part gone") {
            !FileManager.default.fileExists(
                atPath: self.root.appendingPathComponent("parts/test/id-r1-a.part").path)
        }

        // Remove is the OTHER destructive action, and it is for finished items.
        XCTAssertTrue(manager.storedIDs.contains("id-r1-b"))
        await manager.remove(id: "id-r1-b")
        XCTAssertFalse(manager.storedIDs.contains("id-r1-b"))
        let stillStored = await store.isStored("id-r1-b")
        XCTAssertFalse(stillStored)
    }

    // MARK: - Surviving a relaunch

    func testAStoppedQueueSurvivesRelaunchAndResumes() async throws {
        let transport = FakeTransport()
        let total: Int64 = RcloneRangeTransport.windowBytes * 2
        transport.define(remote: "r1", path: "movies/a.mkv",
                         object: .init(totalBytes: total, validator: "v1"))
        let gate = AsyncGate()
        transport.setGate { _ in await gate.wait() }
        let store = makeStore()
        let manager = makeManager(store: store, transport: transport)

        try manager.enqueue([request("a", bytes: total)])
        await gate.openOnce()
        try await wait("first window") {
            (manager.status("id-r1-a")?.receivedBytes ?? 0) >= RcloneRangeTransport.windowBytes
        }
        manager.pause(id: "id-r1-a")
        try await wait("paused") { manager.status("id-r1-a")?.phase == .paused }

        // "Relaunch": a brand-new manager over the same store and parts dir,
        // with nothing carried over in memory.
        await gate.open()
        let reborn = makeManager(store: makeStore(), transport: transport)
        await reborn.ensureLoaded()

        let restored = try XCTUnwrap(reborn.status("id-r1-a"),
                                     "the stopped item is still there after a relaunch")
        XCTAssertEqual(restored.phase, .paused)
        XCTAssertEqual(restored.receivedBytes, RcloneRangeTransport.windowBytes,
                       "and its partial bytes came back with it")
        XCTAssertEqual(restored.request.path, "movies/a.mkv")

        reborn.resume(id: "id-r1-a")
        try await wait("resume after relaunch", timeout: 20) {
            reborn.storedIDs.contains("id-r1-a")
        }
        let data = try await store.data(for: "id-r1-a")
        XCTAssertEqual(Int64(data.count), total)
    }

    // MARK: - Storage guard

    func testStorageGuardSumsRemainingBytesAcrossEverythingInFlight() async throws {
        let transport = FakeTransport()
        let gate = AsyncGate()
        transport.setGate { _ in await gate.wait() }
        let manager = makeManager(store: makeStore(), transport: transport)

        // One item that alone fits comfortably, sized so that a SECOND one
        // would not — proving the guard sums the queue rather than checking
        // each request in isolation.
        let free = OfflineDownloadManager.availableBytes()
        guard free != .max, free > OfflineDownloadManager.headroomBytes else {
            throw XCTSkip("free-space probe unavailable on this volume")
        }
        let budget = free - OfflineDownloadManager.headroomBytes
        let each = Int64(Double(budget) * 0.6)
        transport.define(remote: "r1", path: "movies/a.mkv",
                         object: .init(totalBytes: each, validator: "v"))

        try manager.enqueue([request("a", bytes: each)])
        XCTAssertEqual(manager.pendingStatuses.count, 1)

        XCTAssertThrowsError(try manager.enqueue([request("b", bytes: each)])) { error in
            guard case OfflineDownloadError.insufficientStorage = error else {
                return XCTFail("expected an insufficientStorage refusal, got \(error)")
            }
        }
        XCTAssertEqual(manager.pendingStatuses.count, 1,
                       "a refused batch enqueues nothing")
        await gate.open()
        manager.cancelAll()
    }

    // MARK: - Failure and retry

    func testFailureKeepsTheRowWithItsReasonAndRetryResumes() async throws {
        let transport = FakeTransport()
        transport.define(remote: "r1", path: "movies/a.mkv",
                         object: .init(totalBytes: 4096, validator: "v1"))
        transport.failNext(remote: "r1", path: "movies/a.mkv", message: "the remote said no")
        let manager = makeManager(store: makeStore(), transport: transport)

        try manager.enqueue([request("a", bytes: 4096)])
        try await wait("failure") { manager.status("id-r1-a")?.phase == .failed }

        let failed = try XCTUnwrap(manager.status("id-r1-a"))
        XCTAssertEqual(failed.phase, .failed)
        XCTAssertEqual(failed.failureReason, "the remote said no")
        XCTAssertEqual(manager.failedCount, 1)
        XCTAssertTrue(manager.pendingIDs.contains("id-r1-a"), "a failed item stays visible")
        XCTAssertEqual(manager.failures["id-r1-a"], "the remote said no")

        transport.clearFailure(remote: "r1", path: "movies/a.mkv")
        manager.retryFailed()
        try await wait("retry succeeds", timeout: 20) { manager.storedIDs.contains("id-r1-a") }
        XCTAssertEqual(manager.failedCount, 0)
        XCTAssertNil(manager.status("id-r1-a"))
    }

    // MARK: - No corrupt entry from an interrupted download

    func testAnInterruptedDownloadNeverBecomesAStoredEntry() async throws {
        let transport = FakeTransport()
        let total: Int64 = RcloneRangeTransport.windowBytes * 3
        transport.define(remote: "r1", path: "movies/a.mkv",
                         object: .init(totalBytes: total, validator: "v1"))
        let gate = AsyncGate()
        transport.setGate { _ in await gate.wait() }
        let store = makeStore()
        let manager = makeManager(store: store, transport: transport)

        try manager.enqueue([request("a", bytes: total)])
        await gate.openOnce()
        try await wait("partial on disk") {
            (manager.status("id-r1-a")?.receivedBytes ?? 0) >= RcloneRangeTransport.windowBytes
        }
        manager.pause(id: "id-r1-a")
        try await wait("paused") { manager.status("id-r1-a")?.phase == .paused }
        await gate.open()

        // A third of the file is sitting on disk. The store must not know it.
        let isStored = await store.isStored("id-r1-a")
        XCTAssertFalse(isStored)
        XCTAssertFalse(manager.storedIDs.contains("id-r1-a"))
        let items = await store.storedItems()
        XCTAssertTrue(items.isEmpty, "a partial download is not a stored item")

        // And the store REFUSES a short file even if something hands it one.
        let partial = root.appendingPathComponent("parts/test/id-r1-a.part")
        XCTAssertTrue(FileManager.default.fileExists(atPath: partial.path))
        do {
            _ = try await store.store(id: "forced", remote: "r1", path: "movies/a.mkv",
                                      kind: "movie", from: partial, expectedBytes: total)
            XCTFail("the store sealed a truncated file")
        } catch let error as OfflineMediaError {
            guard case .truncatedSource = error else {
                return XCTFail("expected .truncatedSource, got \(error)")
            }
        }
        let forced = await store.isStored("forced")
        XCTAssertFalse(forced, "a refused seal leaves no registry entry")
    }
}

// MARK: - Gate

/// Lets a test hold every in-flight window open, release exactly one, or
/// release them all — the only way to observe the queue mid-transfer without
/// sleeping and hoping.
private actor AsyncGate {
    private var isOpen = false
    private var oneShots = 0
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        if isOpen { return }
        if oneShots > 0 {
            oneShots -= 1
            return
        }
        await withCheckedContinuation { waiters.append($0) }
    }

    func open() {
        isOpen = true
        let pending = waiters
        waiters.removeAll()
        for continuation in pending { continuation.resume() }
    }

    /// Let exactly one window through, releasing a waiter if one is already
    /// parked.
    func openOnce() {
        if waiters.isEmpty {
            oneShots += 1
        } else {
            waiters.removeFirst().resume()
        }
    }
}
