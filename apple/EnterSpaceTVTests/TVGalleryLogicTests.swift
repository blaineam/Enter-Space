//
//  TVGalleryLogicTests.swift
//  EnterSpaceTVTests
//
//  The gallery's navigation, loop, shuffle, scrub and crop decisions. A wrong
//  one strands the viewer on the last photo, replays the wrong clip, or
//  crops the wrong eye of a stereo video, none of which a hosted render can
//  see, so they are pinned directly.
//

import Testing
import CoreGraphics
import MediaStream
@testable import EnterSpaceTV

@MainActor
struct TVGalleryLogicTests {

    private typealias State = TVGalleryNavState

    // MARK: Forward

    @Test func forwardWalksTheListThenStopsAtTheEnd() {
        var s = State(count: 3, currentIndex: 0)
        #expect(TVGalleryNav.forward(&s) == .move(1))
        s.currentIndex = 2
        #expect(TVGalleryNav.forward(&s) == .stop, "no loop at the end stops the slideshow")
    }

    @Test func forwardWrapsToTheStartOnLoopAll() {
        var s = State(count: 3, currentIndex: 2, loopMode: .all)
        #expect(TVGalleryNav.forward(&s) == .move(0))
    }

    @Test func forwardOnLoopOneReplaysWithoutMoving() {
        var s = State(count: 3, currentIndex: 1, shuffleEnabled: true, shuffledOrder: [2, 0, 1], loopMode: .one)
        #expect(TVGalleryNav.forward(&s) == .restart)
        #expect(s.shufflePosition == 0, "replaying must not advance the shuffle")
    }

    @Test func forwardFollowsTheShuffledOrder() {
        var s = State(count: 3, currentIndex: 2, shuffleEnabled: true, shuffledOrder: [2, 0, 1], shufflePosition: 0)
        #expect(TVGalleryNav.forward(&s) == .move(0))
        #expect(s.shufflePosition == 1)
        #expect(TVGalleryNav.forward(&s) == .move(1))
        #expect(TVGalleryNav.forward(&s) == .stop, "end of the shuffled order without loop-all stops")
    }

    @Test func shuffleWrapReshufflesAndRestartsTheOrder() {
        var s = State(count: 3, currentIndex: 1, shuffleEnabled: true, shuffledOrder: [0, 2, 1],
                      shufflePosition: 2, loopMode: .all)
        let action = TVGalleryNav.forward(&s, makeOrder: { n in Array((0..<n).reversed()) })
        #expect(s.shuffledOrder == [2, 1, 0])
        #expect(s.shufflePosition == 0)
        #expect(action == .move(2))
    }

    @Test func forwardOnAnEmptyShuffleNeverIndexesOutOfRange() {
        var s = State(count: 0, currentIndex: 0, shuffleEnabled: true, shuffledOrder: [], loopMode: .all)
        #expect(TVGalleryNav.forward(&s) == .stop)
    }

    // MARK: Backward

    @Test func backwardStepsBackAndStopsAtTheStart() {
        var s = State(count: 3, currentIndex: 2)
        #expect(TVGalleryNav.backward(&s) == 1)
        s.currentIndex = 0
        #expect(TVGalleryNav.backward(&s) == nil)
    }

    @Test func backwardWrapsOnLoopAllOnly() {
        var s = State(count: 4, currentIndex: 0, loopMode: .all)
        #expect(TVGalleryNav.backward(&s) == 3)
        var one = State(count: 4, currentIndex: 0, loopMode: .one)
        #expect(TVGalleryNav.backward(&one) == nil, "loop-one does not wrap backwards")
    }

    @Test func backwardInShuffleRewindsThePositionAndClampsAtZero() {
        var s = State(count: 3, currentIndex: 1, shuffleEnabled: true, shuffledOrder: [2, 0, 1], shufflePosition: 2)
        #expect(TVGalleryNav.backward(&s) == 0)
        #expect(s.shufflePosition == 1)
        s.shufflePosition = 0
        #expect(TVGalleryNav.backward(&s) == 2, "position clamps at 0 and re-shows the first entry")
        #expect(s.shufflePosition == 0)
        var empty = State(count: 0, currentIndex: 0, shuffleEnabled: true)
        #expect(TVGalleryNav.backward(&empty) == nil)
    }

    // MARK: Peek

    @Test func peekNextMatchesWhatForwardWouldShow() {
        #expect(TVGalleryNav.peekNext(State(count: 3, currentIndex: 0)) == 1)
        #expect(TVGalleryNav.peekNext(State(count: 3, currentIndex: 2)) == 2, "nothing next → stay")
        #expect(TVGalleryNav.peekNext(State(count: 3, currentIndex: 2, loopMode: .all)) == 0)

        let shuffled = State(count: 3, currentIndex: 2, shuffleEnabled: true, shuffledOrder: [2, 0, 1])
        #expect(TVGalleryNav.peekNext(shuffled) == 0)
        let atEnd = State(count: 3, currentIndex: 1, shuffleEnabled: true, shuffledOrder: [2, 0, 1], shufflePosition: 2)
        #expect(TVGalleryNav.peekNext(atEnd) == 1)
        var wrapping = atEnd
        wrapping.loopMode = .all
        #expect(TVGalleryNav.peekNext(wrapping) == 2, "loop-all shuffle peeks at the head of the order")
    }

    @Test func shuffleReportsWhereTheCurrentItemLandedInTheOrder() {
        let built = TVGalleryNav.shuffle(count: 4, currentIndex: 2, makeOrder: { _ in [3, 2, 0, 1] })
        #expect(built.order == [3, 2, 0, 1])
        #expect(built.position == 1)
        let real = TVGalleryNav.shuffle(count: 50, currentIndex: 7)
        #expect(Set(real.order) == Set(0..<50), "a shuffle is a permutation")
        #expect(real.order[real.position] == 7)
    }

    // MARK: Loop

    @Test func loopModeCyclesOffAllOneOff() {
        typealias L = TVMediaGalleryView.LoopMode
        #expect(TVGalleryNav.nextLoopMode(.off) == L.all)
        #expect(TVGalleryNav.nextLoopMode(.all) == L.one)
        #expect(TVGalleryNav.nextLoopMode(.one) == L.off)
        #expect(TVGalleryNav.loopIcon(.off) == "repeat")
        #expect(TVGalleryNav.loopIcon(.all) == "repeat")
        #expect(TVGalleryNav.loopIcon(.one) == "repeat.1")
    }

    // MARK: Start index

    @Test func comicBookmarkIsClampedIntoTheListThenDefaultsToZero() {
        #expect(TVGalleryNav.clampedStartIndex(resolved: 4, count: 10) == 4)
        #expect(TVGalleryNav.clampedStartIndex(resolved: 99, count: 10) == 9)
        #expect(TVGalleryNav.clampedStartIndex(resolved: -3, count: 10) == 0)
        #expect(TVGalleryNav.clampedStartIndex(resolved: nil, count: 10) == 0)
        #expect(TVGalleryNav.clampedStartIndex(resolved: 2, count: 0) == 0)
    }

    @Test func tappedFileWinsOverTheRequestedIndex() {
        let names = ["a.jpg", "b.jpg", "c.jpg"]
        #expect(TVGalleryNav.startIndex(requested: 0, startFilename: "c.jpg", filenames: names) == 2)
        #expect(TVGalleryNav.startIndex(requested: 1, startFilename: "gone.jpg", filenames: names) == 1,
                "a file removed by companion filtering falls back to the index")
        #expect(TVGalleryNav.startIndex(requested: 9, startFilename: nil, filenames: names) == 2)
        #expect(TVGalleryNav.startIndex(requested: 3, startFilename: nil, filenames: []) == 0)
    }

    // MARK: Playback end

    @Test func clipEndDependsOnLoopSlideshowAndThePickerDialog() {
        #expect(TVGalleryNav.playbackEnd(loopMode: .one, slideshowActive: false, projectionPickerOpen: false) == .replay)
        #expect(TVGalleryNav.playbackEnd(loopMode: .all, slideshowActive: false, projectionPickerOpen: false) == .advance)
        #expect(TVGalleryNav.playbackEnd(loopMode: .off, slideshowActive: true, projectionPickerOpen: false) == .advance)
        #expect(TVGalleryNav.playbackEnd(loopMode: .off, slideshowActive: false, projectionPickerOpen: false) == .none)
        #expect(TVGalleryNav.playbackEnd(loopMode: .one, slideshowActive: true, projectionPickerOpen: true) == .pause,
                "an open projection picker pauses instead of looping")
    }

    @Test func onlyShortClipsAutoLoopAndOnlyOnce() {
        #expect(TVGalleryNav.shouldAutoLoop(duration: 30, alreadyApplied: false))
        #expect(TVGalleryNav.shouldAutoLoop(duration: 119.9, alreadyApplied: false))
        #expect(!TVGalleryNav.shouldAutoLoop(duration: 120, alreadyApplied: false))
        #expect(!TVGalleryNav.shouldAutoLoop(duration: 0, alreadyApplied: false))
        #expect(!TVGalleryNav.shouldAutoLoop(duration: 30, alreadyApplied: true))
    }

    // MARK: Formatting

    @Test func timeFormattingHandlesHoursAndGarbage() {
        #expect(TVGalleryNav.formatTime(0) == "0:00")
        #expect(TVGalleryNav.formatTime(65) == "1:05")
        #expect(TVGalleryNav.formatTime(3600) == "1:00:00")
        #expect(TVGalleryNav.formatTime(3725) == "1:02:05")
        #expect(TVGalleryNav.formatTime(-1) == "0:00")
        #expect(TVGalleryNav.formatTime(.nan) == "0:00")
        #expect(TVGalleryNav.formatTime(.infinity) == "0:00")
        #expect(TVGalleryNav.formatScrubTime(3725) == "62:05", "the scrub bar keeps counting minutes")
        #expect(TVGalleryNav.formatScrubTime(-4) == "0:00")
    }

    @Test func rawAudioTrackLabelsOmitUndeterminedLanguage() {
        #expect(TVGalleryNav.rawTrackLabel(index: 0, language: nil) == "Track 1")
        #expect(TVGalleryNav.rawTrackLabel(index: 1, language: "") == "Track 2")
        #expect(TVGalleryNav.rawTrackLabel(index: 1, language: "und") == "Track 2")
        #expect(TVGalleryNav.rawTrackLabel(index: 2, language: "eng") == "Track 3 — ENG")
    }

    // MARK: Scrubbing

    @Test func scrubStepGrowsWithSwipeSpeedAndIsCappedAtHalfTheClip() {
        let hour: Double = 3600
        let base = hour * 0.005
        #expect(TVGalleryNav.scrubStep(interval: 1.0, duration: hour) == base, "a fresh press is one base step")
        #expect(TVGalleryNav.scrubStep(interval: 0.2, duration: hour) == base * 4)
        #expect(TVGalleryNav.scrubStep(interval: 0.1, duration: hour) == base * 12)
        #expect(TVGalleryNav.scrubStep(interval: 0.05, duration: hour) == base * 30)
        #expect(TVGalleryNav.scrubStep(interval: 0.01, duration: hour) == base * 60)
        #expect(TVGalleryNav.scrubStep(interval: 0.01, duration: 10) == 5, "capped at 50% of a 10s clip")
        #expect(TVGalleryNav.scrubStep(interval: 5, duration: 10) == 1, "short clips keep a 1s floor")
    }

    @Test func scrubProgressIsAFractionAndSafeForUnknownDuration() {
        #expect(TVGalleryNav.scrubProgress(displayTime: 30, duration: 120) == 0.25)
        #expect(TVGalleryNav.scrubProgress(displayTime: 30, duration: 0) == 0)
    }

    // MARK: Crop frame

    private let screen = CGRect(x: 0, y: 0, width: 1920, height: 1080)

    @Test func nonCropProjectionsAndDegenerateBoundsReturnTheBounds() {
        #expect(tvCropLayerFrame(crop: .equirectangular360, viewBounds: screen, naturalSize: nil) == screen)
        #expect(tvCropLayerFrame(crop: .flat, viewBounds: screen, naturalSize: nil) == screen)
        #expect(tvCropLayerFrame(crop: .sbs, viewBounds: .zero, naturalSize: nil) == .zero)
        #expect(tvCropLayerFrame(crop: .sbs, viewBounds: screen, naturalSize: CGSize(width: 0, height: 100)) == screen)
    }

    private func expectFrame(_ got: CGRect, _ want: CGRect, sourceLocation: SourceLocation = #_sourceLocation) {
        #expect(abs(got.origin.x - want.origin.x) < 0.001, sourceLocation: sourceLocation)
        #expect(abs(got.origin.y - want.origin.y) < 0.001, sourceLocation: sourceLocation)
        #expect(abs(got.width - want.width) < 0.001, sourceLocation: sourceLocation)
        #expect(abs(got.height - want.height) < 0.001, sourceLocation: sourceLocation)
    }

    @Test func fullSideBySideFitsOneEyeAndOverflowsTheOther() {
        // 3840x1080 SBS → each eye is 1920x1080 = 16:9, fills the screen exactly.
        let frame = tvCropLayerFrame(crop: .sbs, viewBounds: screen, naturalSize: CGSize(width: 3840, height: 1080))
        expectFrame(frame, CGRect(x: 0, y: 0, width: 3840, height: 1080))
    }

    @Test func halfSideBySideUsesTheSourceAspectAndCentersHorizontally() {
        let exact = tvCropLayerFrame(crop: .hsbs, viewBounds: screen, naturalSize: CGSize(width: 1920, height: 1080))
        expectFrame(exact, CGRect(x: 0, y: 0, width: 3840, height: 1080))
        // A 4:3 source in a 16:9 view pillarboxes: eye is 1080 tall, 1440 wide.
        let boxed = tvCropLayerFrame(crop: .hsbs, viewBounds: screen, naturalSize: CGSize(width: 1440, height: 1080))
        expectFrame(boxed, CGRect(x: 240, y: 0, width: 2880, height: 1080))
    }

    @Test func topBottomFitsOneEyeAndOverflowsDownward() {
        // 1920x2160 TB → eye 1920x1080.
        let frame = tvCropLayerFrame(crop: .tb, viewBounds: screen, naturalSize: CGSize(width: 1920, height: 2160))
        expectFrame(frame, CGRect(x: 0, y: 0, width: 1920, height: 2160))
        // A 2:1 eye letterboxes in a 16:9 view: 1920x960 centred, layer twice as tall.
        let wide = tvCropLayerFrame(crop: .htb, viewBounds: screen, naturalSize: CGSize(width: 2160, height: 1080))
        expectFrame(wide, CGRect(x: 0, y: 60, width: 1920, height: 1920))
    }

    @Test func missingNaturalSizeAssumes1080p() {
        let frame = tvCropLayerFrame(crop: .htb, viewBounds: screen, naturalSize: nil)
        expectFrame(frame, CGRect(x: 0, y: 0, width: 1920, height: 2160))
    }
}
