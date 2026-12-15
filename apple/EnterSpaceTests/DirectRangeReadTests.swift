//
//  DirectRangeReadTests.swift
//  EnterSpaceTests
//
//  In-process ranged reads (`DirectRcloneInterface.readRange` / `fileSize`) and
//  the end-to-end path AVPlayer uses for background audio: an `espace-direct://`
//  asset served by MediaStream's loader through those reads, no RC server.
//

import XCTest
import AVFoundation
import MediaStream
@testable import EnterSpace

final class DirectRangeReadTests: XCTestCase {

    private var harness: HermeticRclone { HermeticRclone.shared }
    private var direct: DirectRcloneInterface!
    private var instanceDir: URL!
    private var folder = ""

    override func setUpWithError() throws {
        try super.setUpWithError()
        try harness.requireRunning()
        instanceDir = harness.root.appendingPathComponent("direct-\(UUID().uuidString.prefix(8))", isDirectory: true)
        let text = harness.configText
        let sources = DirectRcloneInterface.Sources(
            config: { text },
            scryptCacheDirectory: instanceDir.appendingPathComponent("scrypt").path)
        direct = DirectRcloneInterface(configPath: instanceDir.appendingPathComponent("rclone.conf"),
                                       tempDirectory: instanceDir.appendingPathComponent("temp"),
                                       sources: sources)
        folder = harness.uniqueFolder("range")
    }

    override func tearDownWithError() throws {
        MediaStreamConfiguration.directRangeReader = nil
        MediaStreamConfiguration.directSizeProvider = nil
        direct = nil
        if let instanceDir { try? FileManager.default.removeItem(at: instanceDir) }
        harness.reloadConfig()
        try super.tearDownWithError()
    }

    private func put(_ name: String, _ data: Data) throws {
        let dir = harness.localDir.appendingPathComponent(folder)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try data.write(to: dir.appendingPathComponent(name))
    }

    func testReadRangeWindowsAndEOF() async throws {
        let file = Data((0..<10_000).map { UInt8($0 % 251) })
        try put("a.bin", file)
        let path = "\(folder)/a.bin"
        let mid = try await direct.readRange(remote: "qa_local", path: path, offset: 4321, length: 777)
        XCTAssertEqual(mid, file.subdata(in: 4321..<5098))
        let tail = try await direct.readRange(remote: "qa_local", path: "/" + path, offset: 9990, length: 500)
        XCTAssertEqual(tail, file.subdata(in: 9990..<10_000))
        let past = try await direct.readRange(remote: "qa_local", path: path, offset: 20_000, length: 10)
        XCTAssertTrue(past.isEmpty)
    }

    func testReadRangeMissingFileThrowsAndFileSizeReportsNil() async throws {
        do {
            _ = try await direct.readRange(remote: "qa_local", path: "\(folder)/none.bin", offset: 0, length: 10)
            XCTFail("expected a throw")
        } catch {}
        let size = try await direct.fileSize(remote: "qa_local", path: "\(folder)/none.bin")
        XCTAssertNil(size)
    }

    func testFileSize() async throws {
        try put("s.bin", Data(count: 1234))
        let size = try await direct.fileSize(remote: "qa_local", path: "\(folder)/s.bin")
        XCTAssertEqual(size, 1234)
    }

    func testConcurrentReadsAreAllCorrect() async throws {
        let file = Data((0..<200_000).map { UInt8($0 % 241) })
        try put("c.bin", file)
        let path = "\(folder)/c.bin"
        let d = direct!
        try await withThrowingTaskGroup(of: (Int, Data).self) { group in
            for i in 0..<20 {
                group.addTask { (i, try await d.readRange(remote: "qa_local", path: path, offset: Int64(i * 10_000), length: 10_000)) }
            }
            for try await (i, data) in group {
                XCTAssertEqual(data, file.subdata(in: i * 10_000..<(i + 1) * 10_000))
            }
        }
    }

    /// The whole point: AVFoundation plays/loads a file that only exists behind
    /// the in-process reader.
    func testAVAssetLoadsThroughDirectLoader() async throws {
        try put("tone.wav", Self.wav(seconds: 3))
        let d = direct!
        MediaStreamConfiguration.directRangeReader = { r, p, o, l in try await d.readRange(remote: r, path: p, offset: o, length: l) }
        MediaStreamConfiguration.directSizeProvider = { r, p in try await d.fileSize(remote: r, path: p) }
        let url = try XCTUnwrap(DirectStreamingURL.make(remote: "qa_local", path: "\(folder)/tone.wav"))
        let asset = AVURLAsset.makeForRCStream(url: url)
        let duration = try await asset.load(.duration)
        XCTAssertEqual(CMTimeGetSeconds(duration), 3.0, accuracy: 0.1)
        let playable = try await asset.load(.isPlayable)
        XCTAssertTrue(playable)
    }

    static func wav(seconds: Int, rate: Int = 8000) -> Data {
        let samples = seconds * rate
        var d = Data()
        func u32(_ v: Int) { var x = UInt32(v).littleEndian; d.append(Data(bytes: &x, count: 4)) }
        func u16(_ v: Int) { var x = UInt16(v).littleEndian; d.append(Data(bytes: &x, count: 2)) }
        d.append("RIFF".data(using: .ascii)!); u32(36 + samples * 2)
        d.append("WAVEfmt ".data(using: .ascii)!); u32(16); u16(1); u16(1); u32(rate); u32(rate * 2); u16(2); u16(16)
        d.append("data".data(using: .ascii)!); u32(samples * 2)
        for i in 0..<samples { u16(Int(Double(i % 80) / 80 * 20000)) }
        return d
    }

    // MARK: - StreamRetryPolicy

    private func err(_ text: String) -> NSError { NSError(domain: "t", code: 1, userInfo: [NSLocalizedDescriptionKey: text]) }

    func testRetriesTimeoutsUpToFiveAttemptsWithGrowingDelays() {
        let timeout = err("failed to get object: read metadata failed: Propfind \"https://x/y.mp3\": context deadline exceeded")
        let delays = (1...5).map { StreamRetryPolicy.delay(afterFailedAttempt: $0, error: timeout, jitter: 1) }
        XCTAssertEqual(delays[0], 1); XCTAssertEqual(delays[1], 2); XCTAssertEqual(delays[2], 4); XCTAssertEqual(delays[3], 8)
        XCTAssertNil(delays[4], "the fifth failure is the last: give up")
    }

    func testDoesNotRetryWhatRetryingCannotFix() {
        for text in ["failed to get object: object not found", "directory not found", "permission denied", "401 Unauthorized",
                     "didn't find section in config file (\"S3\")", "Your rclone configuration is encrypted and its password could not be read"] where !text.contains("encrypted") {
            XCTAssertNil(StreamRetryPolicy.delay(afterFailedAttempt: 1, error: err(text), jitter: 1), text)
        }
        XCTAssertNil(StreamRetryPolicy.delay(afterFailedAttempt: 1, error: CancellationError(), jitter: 1))
    }

    func testAWordInsideAFileNameDoesNotMakeATimeoutPermanent() {
        // The quoted URL contains "not found" and "20260401"; the failure itself is a timeout.
        let e = err("failed to get object: read metadata failed: Propfind \"https://x/Sermon not found 20260401.mp3\": context deadline exceeded")
        XCTAssertNotNil(StreamRetryPolicy.delay(afterFailedAttempt: 1, error: e, jitter: 1))
    }

    // MARK: - RangeReadLimiter

    func testLimiterNeverRunsMoreThanItsLimitAndDrainsEveryWaiter() async throws {
        let limiter = RangeReadLimiter(limit: 3)
        let probe = ConcurrencyProbe()
        try await withThrowingTaskGroup(of: Void.self) { group in
            for _ in 0..<40 {
                group.addTask {
                    try await limiter.acquire()
                    await probe.enter()
                    try? await Task.sleep(nanoseconds: 2_000_000)
                    await probe.leave()
                    await limiter.release()
                }
            }
            try await group.waitForAll()
        }
        let peak = await probe.peak
        let active = await limiter.activeCount
        let waiting = await limiter.waitingCount
        XCTAssertLessThanOrEqual(peak, 3)
        XCTAssertEqual(active, 0)
        XCTAssertEqual(waiting, 0)
    }

    func testCancelledWaiterGivesUpWithoutTakingASlot() async throws {
        let limiter = RangeReadLimiter(limit: 1)
        try await limiter.acquire()                       // hold the only slot
        let waiter = Task { try await limiter.acquire() }
        try await Task.sleep(nanoseconds: 50_000_000)     // let it queue
        let queued = await limiter.waitingCount
        XCTAssertEqual(queued, 1)
        waiter.cancel()
        do { try await waiter.value; XCTFail("a cancelled waiter must throw") } catch is CancellationError {}
        let after = await limiter.waitingCount
        XCTAssertEqual(after, 0)
        await limiter.release()
        let active = await limiter.activeCount
        XCTAssertEqual(active, 0)                         // the cancelled waiter never took the slot
    }
}

private actor ConcurrencyProbe {
    private var current = 0
    private(set) var peak = 0
    func enter() { current += 1; peak = max(peak, current) }
    func leave() { current -= 1 }
}
