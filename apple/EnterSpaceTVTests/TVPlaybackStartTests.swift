//
//  TVPlaybackStartTests.swift
//  EnterSpaceTVTests
//
//  A video that fails or never gets data must say so; a slow one that keeps
//  moving must never be given up on.
//

import AVFoundation
import Testing
@testable import EnterSpaceTV

struct TVPlaybackStartMonitorTests {
    private typealias M = TVPlaybackStartMonitor

    /// Sample `seconds` worth of half-second ticks; the last verdict.
    private func run(_ monitor: inout M, seconds: Double,
                     progress: TVPlaybackProgress = TVPlaybackProgress()) -> M.Verdict {
        var verdict = M.Verdict.waiting
        for _ in 0..<Int(seconds * 2) {
            verdict = monitor.sample(progress, started: false, failed: false, interval: 0.5)
        }
        return verdict
    }

    @Test func waitsThenSaysSlowThenGivesUp() {
        var monitor = M()
        #expect(run(&monitor, seconds: 19.5) == .waiting)
        #expect(run(&monitor, seconds: 0.5) == .slow)
        #expect(run(&monitor, seconds: 54.5) == .slow)
        #expect(run(&monitor, seconds: 0.5) == .gaveUp)
    }

    @Test func anyProgressRestartsTheGiveUpClock() {
        var monitor = M()
        _ = run(&monitor, seconds: 70)
        var moved = TVPlaybackProgress()
        moved.contentLength = 1000
        #expect(run(&monitor, seconds: 74.5, progress: moved) == .slow)
        moved.loadedEnd = 1
        #expect(run(&monitor, seconds: 74.5, progress: moved) == .slow)
        #expect(run(&monitor, seconds: 1, progress: moved) == .gaveUp)
    }

    @Test func slowBufferingNeverFails() {
        var monitor = M()
        var progress = TVPlaybackProgress()
        for step in 0..<3600 {
            progress.bufferedBytes = Int64(step / 100)
            #expect(monitor.sample(progress, started: false, failed: false, interval: 0.5) != .gaveUp)
        }
        var receiving = TVPlaybackProgress()
        receiving.receiving = true
        #expect(run(&monitor, seconds: 600, progress: receiving) == .slow)
    }

    @Test func failureIsImmediateAndStartIsReported() {
        var monitor = M()
        #expect(monitor.sample(TVPlaybackProgress(), started: false, failed: true, interval: 0.5) == .failed)
        #expect(monitor.sample(TVPlaybackProgress(), started: true, failed: false, interval: 0.5) == .started)
    }

    @Test func logLineKeepsStatusAndCodesThroughRedaction() {
        let underlying = NSError(domain: NSOSStatusErrorDomain, code: -12345)
        let error = NSError(domain: NSURLErrorDomain, code: -1004, userInfo: [
            NSUnderlyingErrorKey: underlying,
            NSLocalizedDescriptionKey: "/Shows/My Show.mp4",
        ])
        let line = TVPlaybackWatch.logLine(surface: "theater", failure: .cannotOpen,
                                           status: 2, error: error)
        #expect(!line.contains("/"))
        #expect(LogRedaction.reportsProblem(line))
        #expect(LogRedaction.redact(line) == line)
        #expect(line.contains("status=2 domain=NSURLErrorDomain code=-1004"))
    }
}

// In the capture suite on purpose: it is `.serialized` and owns
// `TVTheaterPlayerModel.itemSourceOverride`, which would feed a fixture to
// these models if the two ran side by side.
extension TheaterTrackCaptureTests {
    private static func missingItem() -> TheaterPlayItem {
        TheaterPlayItem(
            id: "test-\(UUID().uuidString)", remote: "no-such-remote",
            fullPath: "none/\(UUID().uuidString).mp4", title: "Test", season: nil, episode: nil)
    }

    @Test func insecureServerFailsAtOnceAndCanBeRetried() async {
        TVTheaterPlayerModel.rcSchemeOverride = "http"
        defer { TVTheaterPlayerModel.rcSchemeOverride = nil }
        let model = TVTheaterPlayerModel(queue: [Self.missingItem()], startIndex: 0)
        defer { model.teardown() }
        await model.start()
        #expect(model.failure == .serverNotSecure)
        #expect(model.player == nil)
        model.retry()
        #expect(model.failure == nil, "Try Again starts over")
    }

    @Test func emptyQueueShowsTheErrorScreen() async {
        let model = TVTheaterPlayerModel(queue: [], startIndex: 0)
        await model.start()
        #expect(model.failure == .cannotOpen)
    }
}
