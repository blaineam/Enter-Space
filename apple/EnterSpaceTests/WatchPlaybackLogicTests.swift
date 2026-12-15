//
//  WatchPlaybackLogicTests.swift
//  EnterSpaceTests
//
//  Pure tests for the Apple Watch player's playback logic (Phase 1):
//    - animated-image whole-loop cover duration math (≥ one full loop),
//    - repeat-mode next-index selection (off / all / one),
//    - shuffle order stability within a session + re-shuffle on loop,
//    - wait-for-end auto-advance gating (static vs play-to-end).
//
//  The logic lives in WatchSyncKit/WatchPlaybackLogic.swift, compiled
//  into the EnterSpace app target and reached here via @testable import.
//

import XCTest
@testable import EnterSpace

final class WatchPlaybackLogicTests: XCTestCase {

    // MARK: Animated-image duration math

    func testAnimated_multipleLoopsCoverDwell() {
        // One loop = 2s, dwell = 5s → ceil(5/2) = 3 loops = 6s.
        let d = WatchAnimatedImage.displayDuration(loopDuration: 2.0, slideshowDuration: 5.0)
        XCTAssertEqual(d, 6.0, accuracy: 1e-9)
        XCTAssertEqual(WatchAnimatedImage.loopCount(loopDuration: 2.0, slideshowDuration: 5.0), 3)
        XCTAssertGreaterThanOrEqual(d, 5.0, "must cover the dwell")
    }

    func testAnimated_exactMultipleStaysWholeLoops() {
        // dwell is an exact multiple of the loop → no extra loop, no cut.
        let d = WatchAnimatedImage.displayDuration(loopDuration: 2.5, slideshowDuration: 5.0)
        XCTAssertEqual(d, 5.0, accuracy: 1e-9)
        XCTAssertEqual(WatchAnimatedImage.loopCount(loopDuration: 2.5, slideshowDuration: 5.0), 2)
    }

    func testAnimated_loopLongerThanDwellPlaysOneFullLoop() {
        // One loop (8s) is longer than the dwell (5s) → play exactly ONE
        // full loop; never cut it short.
        let d = WatchAnimatedImage.displayDuration(loopDuration: 8.0, slideshowDuration: 5.0)
        XCTAssertEqual(d, 8.0, accuracy: 1e-9)
        XCTAssertEqual(WatchAnimatedImage.loopCount(loopDuration: 8.0, slideshowDuration: 5.0), 1)
        XCTAssertGreaterThanOrEqual(d, 8.0)
    }

    func testAnimated_alwaysWholeLoopMultiple() {
        // For any positive loop/dwell, the result is an integer multiple of
        // the loop length (clean whole-loop boundary).
        for loop in stride(from: 0.3, through: 4.0, by: 0.37) {
            for dwell in [1.0, 3.0, 5.0, 10.0, 20.0] {
                let d = WatchAnimatedImage.displayDuration(loopDuration: loop, slideshowDuration: dwell)
                let loops = d / loop
                XCTAssertEqual(loops, loops.rounded(), accuracy: 1e-6,
                               "loop=\(loop) dwell=\(dwell) → \(d) not a whole-loop multiple")
                XCTAssertGreaterThanOrEqual(d, min(loop, dwell) - 1e-9)
                XCTAssertGreaterThanOrEqual(loops, 1.0 - 1e-9, "at least one loop")
            }
        }
    }

    func testAnimated_nonPositiveLoopFallsBackToDwell() {
        XCTAssertEqual(WatchAnimatedImage.displayDuration(loopDuration: 0, slideshowDuration: 7.0), 7.0)
        XCTAssertEqual(WatchAnimatedImage.displayDuration(loopDuration: -1, slideshowDuration: 7.0), 7.0)
        XCTAssertEqual(WatchAnimatedImage.loopCount(loopDuration: 0, slideshowDuration: 7.0), 1)
    }

    // MARK: Repeat-mode next-index selection

    func testRepeatOff_stopsAtEnd() {
        var nav = WatchPlaylistNavigator(count: 3, startIndex: 0, repeatMode: .off)
        XCTAssertEqual(nav.advance(), .move(to: 1))
        XCTAssertEqual(nav.advance(), .move(to: 2))
        XCTAssertEqual(nav.advance(), .stop)
        XCTAssertEqual(nav.index, 2, "index unchanged on stop")
    }

    func testRepeatAll_wrapsToZero() {
        var nav = WatchPlaylistNavigator(count: 3, startIndex: 2, repeatMode: .all)
        XCTAssertEqual(nav.advance(), .move(to: 0))
        XCTAssertEqual(nav.advance(), .move(to: 1))
        XCTAssertEqual(nav.advance(), .move(to: 2))
        XCTAssertEqual(nav.advance(), .move(to: 0))
    }

    func testRepeatOne_repeatsCurrent() {
        var nav = WatchPlaylistNavigator(count: 3, startIndex: 1, repeatMode: .one)
        XCTAssertEqual(nav.advance(), .repeatCurrent)
        XCTAssertEqual(nav.advance(), .repeatCurrent)
        XCTAssertEqual(nav.index, 1, "stays on the current item")
    }

    func testRepeatAll_singleItemRepeats() {
        var nav = WatchPlaylistNavigator(count: 1, startIndex: 0, repeatMode: .all)
        XCTAssertEqual(nav.advance(), .repeatCurrent)
    }

    func testCycleRepeatMode_offAllOne() {
        var nav = WatchPlaylistNavigator(count: 2, repeatMode: .off)
        nav.cycleRepeatMode(); XCTAssertEqual(nav.repeatMode, .all)
        nav.cycleRepeatMode(); XCTAssertEqual(nav.repeatMode, .one)
        nav.cycleRepeatMode(); XCTAssertEqual(nav.repeatMode, .off)
    }

    func testPrevious_wrapsUnderRepeatAll_andClampsUnderOff() {
        var all = WatchPlaylistNavigator(count: 3, startIndex: 0, repeatMode: .all)
        XCTAssertEqual(all.back(), .move(to: 2))

        var off = WatchPlaylistNavigator(count: 3, startIndex: 0, repeatMode: .off)
        XCTAssertEqual(off.back(), .repeatCurrent, "can't go before the first item")
        XCTAssertEqual(off.index, 0)
    }

    // MARK: Shuffle stability

    /// Deterministic RNG so shuffles are reproducible in tests.
    private struct SeededRNG: RandomNumberGenerator {
        var state: UInt64
        init(seed: UInt64) { state = seed &* 0x9E3779B97F4A7C15 | 1 }
        mutating func next() -> UInt64 {
            state ^= state << 13; state ^= state >> 7; state ^= state << 17
            return state
        }
    }

    func testShuffle_isStableWithinSession() {
        var nav = WatchPlaylistNavigator(count: 6, startIndex: 0, repeatMode: .off)
        var rng = SeededRNG(seed: 42)
        nav.setShuffled(true, using: &rng)

        let order = nav.shuffledOrder
        XCTAssertEqual(order.count, 6)
        XCTAssertEqual(Set(order), Set(0..<6), "is a permutation of all indices")
        XCTAssertEqual(order.first, 0, "current item pinned to front on enable")

        // Walking the whole list visits the SAME order it committed to.
        var visited = [order[0]]
        for _ in 1..<6 {
            if case let .move(to: i) = nav.advance() { visited.append(i) }
        }
        XCTAssertEqual(visited, order, "session order is stable while walking")
    }

    func testShuffle_reshufflesOnRepeatAllWrap() {
        var nav = WatchPlaylistNavigator(count: 5, startIndex: 0, repeatMode: .all)
        var rng = SeededRNG(seed: 7)
        nav.setShuffled(true, using: &rng)
        let firstOrder = nav.shuffledOrder

        // Walk to the end of the first shuffled pass.
        for _ in 1..<5 { _ = nav.advance(using: &rng) }
        // Next advance wraps → re-shuffle for the new loop.
        _ = nav.advance(using: &rng)
        let secondOrder = nav.shuffledOrder

        XCTAssertEqual(Set(secondOrder), Set(0..<5))
        XCTAssertEqual(nav.shufflePosition, 0, "restarts at the front of the new order")
        // Stable WITHIN each pass (not asserting the two passes differ — a
        // valid shuffle may coincide — only that each pass is a full perm).
        XCTAssertEqual(firstOrder.count, 5)
    }

    func testShuffle_repeatOffStopsAfterFullPass() {
        var nav = WatchPlaylistNavigator(count: 4, startIndex: 0, repeatMode: .off)
        var rng = SeededRNG(seed: 99)
        nav.setShuffled(true, using: &rng)
        for _ in 1..<4 { _ = nav.advance(using: &rng) }
        XCTAssertEqual(nav.advance(using: &rng), .stop, "stops after one full shuffled pass")
    }

    func testShuffle_toggleOffRestoresSequential() {
        var nav = WatchPlaylistNavigator(count: 4, startIndex: 2, repeatMode: .all)
        nav.setShuffled(true)
        nav.setShuffled(false)
        XCTAssertFalse(nav.isShuffled)
        // Sequential advance from wherever the index landed.
        let before = nav.index
        if case let .move(to: i) = nav.advance() {
            XCTAssertEqual(i, (before + 1) % 4)
        }
    }

    // MARK: Wait-for-end advance gating

    func testGate_staticAdvancesOnDwellOnly() {
        XCTAssertTrue(WatchAdvanceGate.mayAdvance(nature: .staticImage, dwellElapsed: true, playbackCompleted: false))
        XCTAssertFalse(WatchAdvanceGate.mayAdvance(nature: .staticImage, dwellElapsed: false, playbackCompleted: true))
    }

    func testGate_playsToEndWaitsForCompletion() {
        // A video/audio/animated item must NOT advance just because a dwell
        // elapsed — only on playback completion.
        XCTAssertFalse(WatchAdvanceGate.mayAdvance(nature: .playsToEnd, dwellElapsed: true, playbackCompleted: false))
        XCTAssertTrue(WatchAdvanceGate.mayAdvance(nature: .playsToEnd, dwellElapsed: false, playbackCompleted: true))
    }

    func testRepeatMode_iconsMatchPhoneParity() {
        XCTAssertEqual(WatchRepeatMode.off.systemImageName, "repeat.circle")
        XCTAssertEqual(WatchRepeatMode.all.systemImageName, "repeat")
        XCTAssertEqual(WatchRepeatMode.one.systemImageName, "repeat.1")
    }
}
