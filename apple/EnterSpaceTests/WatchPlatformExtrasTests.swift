//
//  WatchPlatformExtrasTests.swift
//  EnterSpaceTests
//
//  Pure tests for the Apple Watch "platform extras" (Phase 3):
//    - Now Playing info population (title/elapsed/duration/rate/mediaType),
//    - complication timeline advancing through a folder's images (cycling,
//      reload date, resume index),
//    - complication source building from manifest entries (folder grouping,
//      image-only filtering, hidden exclusion).
//
//  All logic lives in WatchSyncKit (compiled into the EnterSpace app target)
//  and is reached here via @testable import.
//

import XCTest
@testable import EnterSpace

final class WatchPlatformExtrasTests: XCTestCase {

    // MARK: Now Playing info

    func testNowPlaying_audioPopulatesCoreFields() {
        let state = WatchNowPlayingState(
            title: "Song", albumTitle: "Album", duration: 200, elapsed: 50,
            isPlaying: true, isAudio: true)
        let info = WatchNowPlayingInfo.dictionary(for: state)
        XCTAssertEqual(info[WatchNowPlayingKey.title.rawValue] as? String, "Song")
        XCTAssertEqual(info[WatchNowPlayingKey.albumTitle.rawValue] as? String, "Album")
        XCTAssertEqual(info[WatchNowPlayingKey.playbackDuration.rawValue] as? Double, 200)
        XCTAssertEqual(info[WatchNowPlayingKey.elapsedTime.rawValue] as? Double, 50)
        XCTAssertEqual(info[WatchNowPlayingKey.playbackRate.rawValue] as? Double, 1.0)
        XCTAssertEqual(info[WatchNowPlayingKey.mediaType.rawValue] as? Int,
                       WatchNowPlayingMediaType.audio.rawValue)
    }

    func testNowPlaying_pausedRateIsZero() {
        let state = WatchNowPlayingState(
            title: "X", duration: 10, elapsed: 1, isPlaying: false, isAudio: false)
        let info = WatchNowPlayingInfo.dictionary(for: state)
        XCTAssertEqual(info[WatchNowPlayingKey.playbackRate.rawValue] as? Double, 0.0)
        XCTAssertEqual(info[WatchNowPlayingKey.mediaType.rawValue] as? Int,
                       WatchNowPlayingMediaType.video.rawValue)
    }

    func testNowPlaying_elapsedClampedToDuration() {
        let state = WatchNowPlayingState(
            title: "X", duration: 30, elapsed: 999, isPlaying: true, isAudio: true)
        let info = WatchNowPlayingInfo.dictionary(for: state)
        XCTAssertEqual(info[WatchNowPlayingKey.elapsedTime.rawValue] as? Double, 30)
    }

    func testNowPlaying_omitsNonFiniteDuration() {
        let state = WatchNowPlayingState(
            title: "X", duration: .infinity, elapsed: 0, isPlaying: true, isAudio: true)
        let info = WatchNowPlayingInfo.dictionary(for: state)
        XCTAssertNil(info[WatchNowPlayingKey.playbackDuration.rawValue])
    }

    func testNowPlaying_omitsEmptyAlbum() {
        let state = WatchNowPlayingState(
            title: "X", albumTitle: "", duration: 1, elapsed: 0, isPlaying: true, isAudio: true)
        let info = WatchNowPlayingInfo.dictionary(for: state)
        XCTAssertNil(info[WatchNowPlayingKey.albumTitle.rawValue])
    }

    // MARK: Complication timeline

    func testTimeline_cyclesThroughImages() {
        let ids = ["a", "b", "c"]
        let start = Date(timeIntervalSince1970: 0)
        let frames = WatchComplicationTimeline.frames(
            imageIDs: ids, start: start, interval: 60, count: 7)
        XCTAssertEqual(frames.count, 7)
        // a,b,c,a,b,c,a
        XCTAssertEqual(frames.map(\.imageID), ["a", "b", "c", "a", "b", "c", "a"])
        // Dates advance by the interval.
        XCTAssertEqual(frames[1].date.timeIntervalSince(start), 60, accuracy: 1e-9)
        XCTAssertEqual(frames[6].date.timeIntervalSince(start), 360, accuracy: 1e-9)
    }

    func testTimeline_startIndexOffsetsRotation() {
        let ids = ["a", "b", "c"]
        let frames = WatchComplicationTimeline.frames(
            imageIDs: ids, start: Date(), interval: 60, count: 3, startIndex: 1)
        XCTAssertEqual(frames.map(\.imageID), ["b", "c", "a"])
    }

    func testTimeline_negativeStartIndexNormalised() {
        let ids = ["a", "b", "c"]
        let frames = WatchComplicationTimeline.frames(
            imageIDs: ids, start: Date(), interval: 60, count: 1, startIndex: -1)
        XCTAssertEqual(frames.first?.imageID, "c")
    }

    func testTimeline_emptyFolderYieldsPlaceholder() {
        let frames = WatchComplicationTimeline.frames(imageIDs: [], start: Date())
        XCTAssertEqual(frames.count, 1)
        XCTAssertNil(frames.first?.imageID)
        XCTAssertNil(frames.first?.imageIndex)
    }

    func testTimeline_resumeIndexAdvancesAcrossReloads() {
        // 3 images, 3 frames per timeline → next start is (0+3) % 3 = 0,
        // i.e. a clean wrap; with 4 images it advances to (0+3)%4 = 3.
        XCTAssertEqual(WatchComplicationTimeline.resumeIndex(
            imageCount: 4, framesPerTimeline: 3, previousStartIndex: 0), 3)
        XCTAssertEqual(WatchComplicationTimeline.resumeIndex(
            imageCount: 4, framesPerTimeline: 3, previousStartIndex: 3), 2)
    }

    func testTimeline_reloadDateIsAfterLastFrame() {
        let start = Date(timeIntervalSince1970: 0)
        let frames = WatchComplicationTimeline.frames(
            imageIDs: ["a", "b"], start: start, interval: 60, count: 4)
        let reload = WatchComplicationTimeline.reloadDate(afterLastFrame: frames, interval: 60)
        // last frame at 180; reload one interval later.
        XCTAssertEqual(reload.timeIntervalSince(start), 240, accuracy: 1e-9)
    }

    // MARK: Complication source building

    private func photo(_ id: String, name: String, folder: String,
                       hidden: Bool = false, hasThumb: Bool = true) -> WatchManifestEntry {
        WatchManifestEntry(
            id: id, remote: "r", path: folder + "/" + name, name: name, folder: folder,
            kind: .photo, version: "1", hidden: hidden,
            thumbnail: hasThumb ? Data([0xFF, 0xD8]) : nil)
    }

    private func keyTitle(_ e: WatchManifestEntry) -> (key: String, title: String) {
        ("flat:" + e.folder, e.folder)
    }

    func testSource_buildsImagesForChosenFolderOnly() {
        let entries = [
            photo("1", name: "b.jpg", folder: "Vacation"),
            photo("2", name: "a.jpg", folder: "Vacation"),
            photo("3", name: "x.jpg", folder: "Other"),
        ]
        let src = WatchComplicationBuilder.buildSource(
            entries: entries, folderKey: "flat:Vacation", rev: 5,
            revealedHidden: false, keyTitle: keyTitle)
        // Only Vacation, sorted by name (a before b).
        XCTAssertEqual(src.images.map(\.name), ["a.jpg", "b.jpg"])
        XCTAssertEqual(src.rev, 5)
        XCTAssertEqual(src.imageIDs, ["2", "1"])
    }

    func testSource_excludesPhotosNotYetDownloaded() {
        let entries = [
            photo("1", name: "a.jpg", folder: "F"),
            photo("2", name: "b.jpg", folder: "F"),
            photo("3", name: "c.jpg", folder: "F"),
        ]
        // Only "1" and "3" are on the watch — "2" must not enter the rotation
        // (it would otherwise render as a blank face frame).
        let src = WatchComplicationBuilder.buildSource(
            entries: entries, folderKey: "flat:F", rev: 1,
            revealedHidden: false, keyTitle: keyTitle,
            downloadedIDs: ["1", "3"])
        XCTAssertEqual(src.imageIDs, ["1", "3"])
    }

    func testSource_nilDownloadedIDsKeepsLegacyNoFilter() {
        let entries = [photo("1", name: "a.jpg", folder: "F"),
                       photo("2", name: "b.jpg", folder: "F")]
        let src = WatchComplicationBuilder.buildSource(
            entries: entries, folderKey: "flat:F", rev: 1,
            revealedHidden: false, keyTitle: keyTitle)  // downloadedIDs defaults to nil
        XCTAssertEqual(src.imageIDs, ["1", "2"])
    }

    func testSource_excludesHiddenWhenNotRevealed() {
        let entries = [
            photo("1", name: "a.jpg", folder: "F"),
            photo("2", name: "b.jpg", folder: "F", hidden: true),
        ]
        let hiddenOut = WatchComplicationBuilder.buildSource(
            entries: entries, folderKey: "flat:F", rev: 1,
            revealedHidden: false, keyTitle: keyTitle)
        XCTAssertEqual(hiddenOut.images.map(\.id), ["1"])
        let revealed = WatchComplicationBuilder.buildSource(
            entries: entries, folderKey: "flat:F", rev: 1,
            revealedHidden: true, keyTitle: keyTitle)
        XCTAssertEqual(revealed.images.map(\.id), ["1", "2"])
    }

    func testFolderOptions_onlyImageFoldersWithThumbnails() {
        let entries = [
            photo("1", name: "a.jpg", folder: "Pics"),
            photo("2", name: "b.jpg", folder: "NoThumb", hasThumb: false),
            WatchManifestEntry(id: "3", remote: "r", path: "Songs/s.m4a",
                               name: "s.m4a", folder: "Songs", kind: .audio, version: "1"),
        ]
        let options = WatchComplicationBuilder.folderOptions(
            entries: entries, revealedHidden: false, keyTitle: keyTitle)
        // Only "Pics" qualifies (NoThumb has no poster, Songs is audio).
        XCTAssertEqual(options.map(\.key), ["flat:Pics"])
        XCTAssertEqual(options.first?.imageCount, 1)
    }

    func testSource_roundTripsThroughSharedCoder() throws {
        let src = WatchComplicationSource(
            folderKey: "flat:F", folderTitle: "F", rev: 2,
            images: [WatchComplicationImage(id: "1", name: "a.jpg", poster: Data([1, 2, 3]))])
        let data = try WatchComplicationSharing.encode(src)
        let back = WatchComplicationSharing.decode(data)
        XCTAssertEqual(back, src)
    }
}
