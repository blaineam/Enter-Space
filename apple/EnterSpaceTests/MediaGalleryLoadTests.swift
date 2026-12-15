//
//  MediaGalleryLoadTests.swift
//  EnterSpaceTests
//
//  The gallery's local-file load paths against generated files in a temp
//  folder: image and thumbnail decode, the missing-file guard, audio items
//  (no artwork, no tags, duration), and the media-extension predicate.
//  Nothing here touches the disk thumbnail cache (the metadata-caching calls
//  are deliberately not exercised).
//

import XCTest
import MediaStream
@testable import EnterSpace

final class MediaGalleryLoadTests: XCTestCase {

    private var dir: URL!

    override func setUp() { dir = MediaFixtures.tempDir("gallery-load") }
    override func tearDown() { try? FileManager.default.removeItem(at: dir) }

    private func png(_ name: String = "pic.png", size: Int = 80) -> URL {
        MediaFixtures.writePNG(MediaFixtures.cgImage(.blocks(seed: 5), size: size),
                               to: dir.appendingPathComponent(name))
    }

    // MARK: Free helpers

    func testIsMediaFileCoversImageVideoAudioAndSkipsAppleDouble() {
        for name in ["a.JPG", "b.mkv", "c.FLAC", "d.heic", "e.m4a", "f.webm"] {
            XCTAssertTrue(isMediaFile(name), name)
        }
        for name in ["notes.txt", "archive.zip", "._a.jpg", "noext", ""] {
            XCTAssertFalse(isMediaFile(name), name)
        }
    }

    // MARK: Local image item

    func testLocalImageLoadsFullAndThumbnail() async throws {
        let url = png()
        let item = LocalFileMediaItem(url: url, filename: "pic.png", size: 10, modificationDate: Date())
        XCTAssertEqual(item.type, .image)
        let full = await item.loadImage()
        XCTAssertNotNil(full)
        let thumb = await item.loadThumbnail(targetSize: 32)
        XCTAssertNotNil(thumb)
        XCTAssertNil(item.sourceURL, "only animated images expose a source URL")
        XCTAssertEqual(item.sensitiveGateKey, "gallery:\(url.path)")
    }

    func testMissingLocalFileLoadsNothing() async {
        let item = LocalFileMediaItem(url: dir.appendingPathComponent("gone.png"), filename: "gone.png",
                                      size: 0, modificationDate: Date())
        let img = await item.loadImage()
        let thumb = await item.loadThumbnail(targetSize: 32)
        XCTAssertNil(img)
        XCTAssertNil(thumb)
    }

    func testImageItemHasNoVideoOrAudioSurface() async {
        let item = LocalFileMediaItem(url: png(), filename: "pic.png", size: 1, modificationDate: Date())
        let video = await item.loadVideoURL()
        let videoDuration = await item.getVideoDuration()
        let animated = await item.getAnimatedImageDuration()
        let hasAudio = await item.hasAudioTrack()
        XCTAssertNil(video)
        XCTAssertNil(videoDuration)
        XCTAssertNil(animated)
        XCTAssertFalse(hasAudio)
    }

    // MARK: Local audio item

    func testAudioItemWithoutTagsOrArtworkFallsBackToFileInfoCaption() async throws {
        let url = dir.appendingPathComponent("tone.wav")
        try MediaFixtures.writeWAV(to: url, seconds: 0.5, frequency: 440)
        let item = LocalFileAudioMediaItem(url: url, filename: "tone.wav", size: 16_000,
                                           modificationDate: Date(timeIntervalSince1970: 1_700_000_000))
        XCTAssertEqual(item.type, .audio)
        XCTAssertNil(item.sourceURL)
        let image = await item.loadImage()
        let thumb = await item.loadThumbnail(targetSize: 64)
        let audioURL = await item.loadAudioURL()
        let videoURL = await item.loadVideoURL()
        let hasAudio = await item.hasAudioTrack()
        let metadata = await item.getAudioMetadata()
        let maybeCaption = await item.getCaption()
        let caption = try XCTUnwrap(maybeCaption)
        XCTAssertNil(image, "a WAV carries no cover art")
        XCTAssertNil(thumb)
        XCTAssertEqual(audioURL, url)
        XCTAssertNil(videoURL)
        XCTAssertTrue(hasAudio)
        XCTAssertNil(metadata, "untagged audio has no metadata")
        XCTAssertTrue(caption.hasPrefix("tone.wav\n"), caption)
    }

    func testAudioItemForMissingFileHasNoArtwork() async {
        let item = LocalFileAudioMediaItem(url: dir.appendingPathComponent("nope.mp3"), filename: "nope.mp3",
                                           size: 0, modificationDate: Date())
        let img = await item.loadImage()
        XCTAssertNil(img)
    }

    func testAudioDurationAndArtworkFromFileAndFromData() async throws {
        let url = dir.appendingPathComponent("two.wav")
        try MediaFixtures.writeWAV(to: url, seconds: 1.0, frequency: 330)
        let maybeDuration = await fetchAudioDuration(from: url)
        let duration = try XCTUnwrap(maybeDuration)
        XCTAssertEqual(duration, 1.0, accuracy: 0.1)
        let none = await fetchAudioDuration(from: dir.appendingPathComponent("absent.wav"))
        XCTAssertNil(none)
        let art = await extractAudioArtwork(from: url)
        XCTAssertNil(art)
        let fromData = await extractAudioArtwork(from: try Data(contentsOf: url), filename: "two.wav")
        XCTAssertNil(fromData)
        let tags = await extractAudioMetadata(from: url)
        XCTAssertNil(tags)
    }
}
