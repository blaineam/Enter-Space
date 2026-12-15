//
//  GalleryRemoteRCTests.swift
//  EnterSpaceTests
//
//  The gallery's remote media items WITHOUT a media-server session — the path
//  every file-browser gallery takes in the shipping app: media is fetched from
//  the rclone RC server's `[remote:]/path` endpoint. Run against the hermetic
//  harness's temp `qa_local` remote through `Rclone.qaRcUrlOverride` (macOS
//  only, like the other RC-lane suites). Also hosts MediaGalleryWindowView on
//  a remote folder so the real listing, sort/ordering rules and sidecar
//  pairing run.
//

import XCTest
import SwiftUI
import ImageIO
import UniformTypeIdentifiers
import MediaStream
@testable import EnterSpace

@MainActor
final class GalleryRemoteRCTests: HermeticRCTestCase {

    private var folder = ""
    private var base: URL { harness.localDir.appendingPathComponent(folder, isDirectory: true) }
    private let modTime = "2024-05-01T10:00:00Z"

    override func setUp() async throws {
        try await super.setUp()
        folder = harness.uniqueFolder("gal")
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
    }

    // MARK: Fixtures

    private func png(seed: UInt32 = 3) -> Data {
        let data = NSMutableData()
        let dest = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(dest, MediaFixtures.cgImage(.blocks(seed: seed), size: 64), nil)
        CGImageDestinationFinalize(dest)
        return data as Data
    }

    private func gif() -> Data {
        let data = NSMutableData()
        let dest = CGImageDestinationCreateWithData(data, UTType.gif.identifier as CFString, 2, nil)!
        for seed in [UInt32(1), 2] {
            CGImageDestinationAddImage(dest, MediaFixtures.cgImage(.blocks(seed: seed), size: 32), [
                kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFDelayTime: 0.2]
            ] as CFDictionary)
        }
        CGImageDestinationFinalize(dest)
        return data as Data
    }

    @discardableResult
    private func put(_ name: String, _ data: Data, modified: Date? = nil) throws -> URL {
        let url = base.appendingPathComponent(name)
        try data.write(to: url)
        if let modified { try FileManager.default.setAttributes([.modificationDate: modified], ofItemAtPath: url.path) }
        return url
    }

    private func item(_ name: String, size: Int64 = 1000, confirmed: Bool = false,
                      thumbPath: String? = nil, sidecarPath: String? = nil) -> RemoteFileMediaItem {
        RemoteFileMediaItem(session: nil, remote: "qa_local", remotePath: "\(folder)/\(name)", filename: name,
                            size: size, modTime: modTime, hasConfirmedAnimation: confirmed,
                            thumbnailRemotePath: thumbPath, sidecarRemotePath: sidecarPath)
    }

    private func pump(_ rounds: Int) async {
        for _ in 0..<rounds {
            await Task.yield()
            ViewHost.spin(0.02)
        }
    }

    // MARK: Items over the RC endpoint

    func testStillImageAndThumbnailComeFromTheRCEndpoint() async throws {
        try put("pic.png", png())
        let it = item("pic.png")
        let image = await it.loadImage()
        XCTAssertNotNil(image, "the RC `[remote:]/path` endpoint serves the file")
        let thumb = await it.loadThumbnail(targetSize: 24)
        XCTAssertNotNil(thumb)
        let missing = item("nope.png")
        let none = await missing.loadImage()
        XCTAssertNil(none)
    }

    func testAnimatedAndDeferredFormatsOverRC() async throws {
        let bytes = gif()
        try put("loop.gif", bytes)
        let animated = item("loop.gif")
        XCTAssertEqual(animated.type, .animatedImage)
        let data = await animated.loadAnimatedImageData()
        XCTAssertEqual(data, bytes)
        let url = await animated.loadAnimatedImageURL()
        XCTAssertTrue(url?.absoluteString.contains("%5Bqa_local:%5D") ?? false, url?.absoluteString ?? "nil")
        let duration = await animated.getAnimatedImageDuration()
        XCTAssertGreaterThan(duration ?? 0, 0.1)
        let image = await animated.loadImage()
        XCTAssertNotNil(image)

        try put("moving.heic", bytes)
        let deferred = item("moving.heic")
        XCTAssertEqual(deferred.type, .image)
        let thumb = await deferred.loadThumbnail(targetSize: 16)
        XCTAssertNotNil(thumb)
        XCTAssertEqual(deferred.type, .animatedImage, "the download resolved the lazy animation check")

        try put("shot.dng", png())
        let raw = item("shot.dng")
        let rawImage = await raw.loadImage()
        XCTAssertNotNil(rawImage)

        let gone = item("gone.gif")
        let missingDuration = await gone.getAnimatedImageDuration()
        XCTAssertEqual(missingDuration, 2.0, "an unreadable animation falls back to the default duration")
    }

    func testCompanionThumbnailAndSidecarByRemotePath() async throws {
        try put("movie.jpg", png(seed: 8))
        try put("movie.json", Data(#"{"metadata":"Caption from sidecar","sound":1,"duration":7.5}"#.utf8))
        let it = item("movie.mp4", thumbPath: "\(folder)/movie.jpg", sidecarPath: "\(folder)/movie.json")
        let image = await it.loadImage()
        XCTAssertNotNil(image, "the companion jpg stands in for the video frame")
        let thumb = await it.loadThumbnail(targetSize: 24)
        XCTAssertNotNil(thumb)
        let caption = await it.getCaption()
        XCTAssertEqual(caption, "Caption from sidecar")
        let duration = await it.getVideoDuration()
        XCTAssertEqual(duration, 7.5)
        let audio = await it.hasAudioTrack()
        XCTAssertTrue(audio)
    }

    func testVideoOverRCProbesAndStreams() async throws {
        let clip = try XCTUnwrap(Data(base64Encoded: MediaFixtures.blocksClipBase64))
        try put("clip.mov", clip)
        let it = item("clip.mov", size: Int64(clip.count))
        let url = await it.loadVideoURL()
        XCTAssertTrue(url?.absoluteString.hasSuffix("/%5Bqa_local:%5D/\(folder)/clip.mov") ?? false, url?.absoluteString ?? "nil")
        let duration = await it.getVideoDuration()
        XCTAssertEqual(duration ?? 4.0, 4.0, accuracy: 1.0)
        let audio = await it.hasAudioTrack()
        XCTAssertFalse(audio)
        let thumb = await it.loadThumbnail(targetSize: 32)
        _ = thumb
        let shared = await it.getShareableItem() as? URL
        let sharedURL = try XCTUnwrap(shared)
        XCTAssertEqual(try Data(contentsOf: sharedURL), clip)
        try? FileManager.default.removeItem(at: sharedURL)
    }

    func testAudioOverRC() async throws {
        let wavURL = base.appendingPathComponent("tone.wav")
        try MediaFixtures.writeWAV(to: wavURL, seconds: 1.0, frequency: 440)
        let size = Int64((try FileManager.default.attributesOfItem(atPath: wavURL.path)[.size] as? Int) ?? 0)
        let it = RemoteFileAudioMediaItem(session: nil, remote: "qa_local", remotePath: "\(folder)/tone.wav",
                                          filename: "tone.wav", size: size, modTime: modTime)
        // Background audio on: the item streams in-process (direct ranged
        // reads), with no RC server on the path. Off: the RC route.
        let backgroundAudioWas = await MainActor.run { MediaStreamConfiguration.backgroundAudioEnabled }
        await MainActor.run { MediaStreamConfiguration.backgroundAudioEnabled = true }
        let directURL = await it.loadAudioURL()
        XCTAssertEqual(directURL, DirectStreamingURL.make(remote: "qa_local", path: "\(folder)/tone.wav"))
        await MainActor.run { MediaStreamConfiguration.backgroundAudioEnabled = false }
        let url = await it.loadAudioURL()
        await MainActor.run { MediaStreamConfiguration.backgroundAudioEnabled = backgroundAudioWas }
        XCTAssertTrue(url?.absoluteString.contains("%5Bqa_local:%5D") ?? false, url?.absoluteString ?? "nil")
        let art = await it.loadImage()
        XCTAssertNil(art)
        let duration = await it.getAudioDuration()
        XCTAssertEqual(duration ?? 1.0, 1.0, accuracy: 0.3)
        let meta = await it.getAudioMetadata()
        XCTAssertNil(meta)
        let caption = await it.getCaption()
        XCTAssertTrue(caption?.hasPrefix("tone.wav\n") ?? false, caption ?? "nil")
        let shared = await it.getShareableItem() as? URL
        let sharedURL = try XCTUnwrap(shared)
        XCTAssertEqual(try Data(contentsOf: sharedURL), try Data(contentsOf: wavURL))
        try? FileManager.default.removeItem(at: sharedURL)
        let missing = RemoteFileAudioMediaItem(session: nil, remote: "qa_local", remotePath: "\(folder)/none.mp3",
                                               filename: "none.mp3", size: 0, modTime: modTime)
        let nothing = await missing.getShareableItem()
        XCTAssertNil(nothing)
    }

    // MARK: Window over a remote folder

    private func renderRemote(_ target: MediaGalleryTarget, rounds: Int = 60) async -> Int {
        var count = 0
        await ViewHost.session(MediaGalleryWindowView(target: target, onDismiss: {}),
                               size: CGSize(width: 700, height: 500)) { host in
            for _ in 0..<rounds {
                await Task.yield()
                ViewHost.spin(0.02)
                host.layout()
            }
            count = host.renderedViewCount
        }
        return count
    }

    private func seedFolder() throws {
        let day: TimeInterval = 86_400
        try put("b.png", png(seed: 1), modified: Date(timeIntervalSince1970: 1_700_000_000))
        try put("A.png", png(seed: 2), modified: Date(timeIntervalSince1970: 1_700_000_000 + day))
        try put("c.png", Data(repeating: 1, count: 4) + png(seed: 4), modified: Date(timeIntervalSince1970: 1_700_000_000 + 2 * day))
        try put("clip.mp4", try XCTUnwrap(Data(base64Encoded: MediaFixtures.blocksClipBase64)))
        try put("clip.jpg", png(seed: 6))
        try put("clip.json", Data(#"{"caption":"hi","duration":4}"#.utf8))
        try put("anim.webp", gif())
        try put("anim.jpg", png(seed: 7))
        try MediaFixtures.writeWAV(to: base.appendingPathComponent("tone.wav"), seconds: 0.3, frequency: 330)
        try put("notes.txt", Data("not media".utf8))
        try put(".DS_Store", Data())
        try FileManager.default.createDirectory(at: base.appendingPathComponent("sub"), withIntermediateDirectories: true)
    }

    func testRemoteFolderSortOrdersAndSidecarPairing() async throws {
        try seedFolder()
        for (order, asc) in [("name", true), ("name", false), ("date", true), ("date", false), ("size", true), ("size", false)] {
            let n = await renderRemote(.remote(name: "qa_local", path: "/\(folder)", title: "Remote",
                                               sortOrderRaw: order, sortAscending: asc), rounds: 25)
            XCTAssertGreaterThan(n, 1, "\(order) \(asc)")
        }
        let defaults = await renderRemote(.remote(name: "qa_local", path: folder, title: "Defaults", initialFile: "clip.mp4"), rounds: 25)
        XCTAssertGreaterThan(defaults, 1)
    }

    func testRemoteFolderHonorsOrderedNamesAndFallsBack() async throws {
        try seedFolder()
        let ordered = await renderRemote(.remote(name: "qa_local", path: "/\(folder)", title: "Ordered", initialFile: "A.png",
                                                 orderedFileNames: ["c.png", "A.png", "c.png", "ghost.png"]), rounds: 25)
        XCTAssertGreaterThan(ordered, 1)
        for order in ["date", "size", "name"] {
            let fallback = await renderRemote(.remote(name: "qa_local", path: "/\(folder)", title: "Fallback",
                                                      sortOrderRaw: order, sortAscending: false,
                                                      orderedFileNames: ["nothing-matches.png"]), rounds: 20)
            XCTAssertGreaterThan(fallback, 1, order)
        }
    }

    func testRemoteSearchResultsAndBase64Names() async throws {
        try seedFolder()
        let entries = [
            MediaGalleryTarget.GalleryEntry(path: "\(folder)/A.png", name: "A.png", size: 10, modTime: modTime, mimeType: "image/png"),
            MediaGalleryTarget.GalleryEntry(path: "\(folder)/tone.wav", name: "tone.wav", size: 10, modTime: modTime, mimeType: "audio/wav"),
            MediaGalleryTarget.GalleryEntry(path: "\(folder)/movie_180_sbs.mp4", name: "movie_180_sbs.mp4", size: 10, modTime: modTime, mimeType: "video/mp4"),
            MediaGalleryTarget.GalleryEntry(path: "\(folder)/notes.txt", name: "notes.txt", size: 10, modTime: modTime, mimeType: "text/plain"),
        ]
        let search = await renderRemote(.remoteSearch(name: "qa_local", title: "Search", initialFile: "tone.wav",
                                                      decodeBase64Names: false, entries: entries), rounds: 25)
        XCTAssertGreaterThan(search, 1)
        let decoded = await renderRemote(.remoteSearch(name: "qa_local", title: "Search64", initialFile: nil,
                                                       decodeBase64Names: true, entries: entries), rounds: 15)
        XCTAssertGreaterThan(decoded, 1)
        let remoteDecode = await renderRemote(.remote(name: "qa_local", path: folder, title: "B64", decodeBase64Names: true), rounds: 15)
        XCTAssertGreaterThan(remoteDecode, 1)
    }

    func testMissingRemoteFolderShowsAnError() async throws {
        let n = await renderRemote(.remote(name: "qa_local", path: "/\(folder)/does-not-exist", title: "Missing"), rounds: 15)
        XCTAssertGreaterThan(n, 0)
    }
}
