//
//  MediaSidecarResolverTests.swift
//  EnterSpaceTests
//
//  The media gallery hides "companion" files (a video's poster JPG, an
//  animated image's still, a JSON sidecar) and attaches them to the main item.
//  Getting a pairing wrong either shows duplicates or — worse — hides a real
//  photo the user wanted to see.
//

import XCTest
@testable import EnterSpace

final class MediaSidecarResolverTests: XCTestCase {

    func testVideoTakesJPGThumbnailAndJSONSidecar() {
        let r = MediaSidecarResolver.resolve(filenames: ["clip.MP4", "clip.jpg", "clip.json", "other.mp4"])
        XCTAssertEqual(r["clip.MP4"]?.thumbnailFilename, "clip.jpg")
        XCTAssertEqual(r["clip.MP4"]?.sidecarFilename, "clip.json")
        XCTAssertEqual(r["clip.MP4"]?.isCompanionFile, false)
        XCTAssertEqual(r["clip.jpg"]?.isCompanionFile, true)
        XCTAssertEqual(r["clip.json"]?.isCompanionFile, true)
        XCTAssertNil(r["other.mp4"]?.thumbnailFilename)
        XCTAssertEqual(r["other.mp4"]?.isCompanionFile, false)
    }

    func testVideoThumbnailPreferenceJPGThenPNGThenWebP() {
        let r = MediaSidecarResolver.resolve(filenames: ["v.mov", "v.webp", "v.png"])
        XCTAssertEqual(r["v.mov"]?.thumbnailFilename, "v.png")
        XCTAssertTrue(r["v.webp"]!.isCompanionFile, "alternate animated thumbnails are hidden too")
        let r2 = MediaSidecarResolver.resolve(filenames: ["v.mov", "v.webp"])
        XCTAssertEqual(r2["v.mov"]?.thumbnailFilename, "v.webp")
    }

    func testAnimatedImageTakesJPGStill() {
        let r = MediaSidecarResolver.resolve(filenames: ["loop.gif", "loop.jpeg"])
        XCTAssertEqual(r["loop.gif"]?.thumbnailFilename, "loop.jpeg")
        XCTAssertEqual(r["loop.jpeg"]?.isCompanionFile, true)
        XCTAssertEqual(r["loop.gif"]?.isCompanionFile, false)
    }

    func testStemMatchingIsCaseInsensitiveButDifferentStemsNeverPair() {
        let r = MediaSidecarResolver.resolve(filenames: ["IMG_1.MOV", "img_1.JPG", "IMG_10.jpg"])
        XCTAssertEqual(r["IMG_1.MOV"]?.thumbnailFilename, "img_1.JPG")
        XCTAssertEqual(r["IMG_10.jpg"]?.isCompanionFile, false)
    }

    func testLonePhotosAndJSONOnlyPairsArentHidden() {
        let r = MediaSidecarResolver.resolve(filenames: ["a.jpg", "b.heic", "b.json", "notes.txt"])
        XCTAssertEqual(r["a.jpg"]?.isCompanionFile, false)
        XCTAssertEqual(r["b.heic"]?.isCompanionFile, false)
        XCTAssertEqual(r["b.heic"]?.sidecarFilename, "b.json")
        XCTAssertEqual(r["b.json"]?.isCompanionFile, true)
        XCTAssertEqual(r.count, 4, "every input gets a result")
    }

    func testSidecarMetadataKeyVariants() throws {
        func decode(_ json: String) throws -> MediaSidecarMetadata {
            try JSONDecoder().decode(MediaSidecarMetadata.self, from: Data(json.utf8))
        }
        let a = try decode(#"{"metadata":"Beach day","sound":true,"duration":12.5}"#)
        XCTAssertEqual(a.caption, "Beach day")
        XCTAssertEqual(a.hasAudio, true)
        XCTAssertEqual(a.duration, 12.5)

        let b = try decode(#"{"caption":"Alt","has_audio":0}"#)
        XCTAssertEqual(b.caption, "Alt")
        XCTAssertEqual(b.hasAudio, false)
        XCTAssertNil(b.duration)

        XCTAssertEqual(try decode(#"{"hasAudio":false}"#).hasAudio, false)
        XCTAssertEqual(try decode(#"{"sound":1}"#).hasAudio, true)
        XCTAssertNil(try decode("{}").hasAudio)

        // Round trip through the canonical keys.
        let back = try decode(String(decoding: try JSONEncoder().encode(a), as: UTF8.self))
        XCTAssertEqual(back.caption, "Beach day")
        XCTAssertEqual(back.hasAudio, true)
        XCTAssertEqual(back.duration, 12.5)
    }
}
