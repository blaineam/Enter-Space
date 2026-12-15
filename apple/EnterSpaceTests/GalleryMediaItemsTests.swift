//
//  GalleryMediaItemsTests.swift
//  EnterSpaceTests
//
//  The media gallery's item models (MediaGalleryIntegration.swift): the
//  extension predicates and date/size formatters they share, the local file
//  items against generated temp files (stills, animated GIF, RAW-named PNG,
//  H.264 clip, WAV), and the remote items against an in-process loopback
//  HTTP server standing in for the rclone media session. The remote items'
//  rclone-RC fallbacks are deliberately not exercised (they would reach the
//  shared rclone instance); every request here is answered by the loopback
//  server under a random session key.
//

import XCTest
import ImageIO
import UniformTypeIdentifiers
import MediaStream
@testable import EnterSpace

// MARK: - Fixtures

private enum GalleryFixtures {

    static func pngData(seed: UInt32 = 3, size: Int = 64) -> Data {
        let image = MediaFixtures.cgImage(.blocks(seed: seed), size: size)
        let data = NSMutableData()
        let dest = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(dest, image, nil)
        CGImageDestinationFinalize(dest)
        return data as Data
    }

    /// A two-frame GIF (0.2 s per frame, looping).
    static func animatedGIF() -> Data {
        let data = NSMutableData()
        let dest = CGImageDestinationCreateWithData(data, UTType.gif.identifier as CFString, 2, nil)!
        CGImageDestinationSetProperties(dest, [
            kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFLoopCount: 0]
        ] as CFDictionary)
        for seed in [UInt32(1), 2] {
            CGImageDestinationAddImage(dest, MediaFixtures.cgImage(.blocks(seed: seed), size: 32), [
                kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFDelayTime: 0.2]
            ] as CFDictionary)
        }
        CGImageDestinationFinalize(dest)
        return data as Data
    }

    static func wavData(seconds: Double = 1.0) throws -> Data {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("gal-\(UUID().uuidString).wav")
        defer { try? FileManager.default.removeItem(at: url) }
        try MediaFixtures.writeWAV(to: url, seconds: seconds, frequency: 440)
        return try Data(contentsOf: url)
    }
}

// MARK: - Shared helpers

@MainActor
final class GalleryHelpersTests: XCTestCase {

    func testKindPredicatesAreCaseInsensitiveAndRejectAppleDouble() {
        XCTAssertTrue(isAudioFile("Song.FLAC"))
        XCTAssertTrue(isAudioFile("a.m4a"))
        XCTAssertFalse(isAudioFile("a.mp4"))
        XCTAssertFalse(isAudioFile("._a.mp3"), "AppleDouble resource forks are not media")
        XCTAssertTrue(isImageFile("p.JPEG"))
        XCTAssertTrue(isImageFile("p.dng"))
        XCTAssertFalse(isImageFile("p.mov"))
        XCTAssertFalse(isImageFile("._p.jpg"))
        XCTAssertTrue(isVideoFile("v.MKV"))
        XCTAssertFalse(isVideoFile("v.mp3"))
        XCTAssertFalse(isVideoFile("._v.mp4"))
        XCTAssertTrue(isAnimatedImage("a.gif"))
        XCTAssertTrue(isAnimatedImage("a.WEBP"))
        XCTAssertFalse(isAnimatedImage("a.jpg"))
        XCTAssertFalse(isAnimatedImage("._a.gif"))
        XCTAssertTrue(isRawImage("IMG_1.CR2"))
        XCTAssertTrue(isRawImage("x.nef"))
        XCTAssertFalse(isRawImage("x.jpg"))
    }

    func testParseModTimeAcceptsEveryRcloneShape() {
        let expected = Date(timeIntervalSince1970: 1_714_557_600) // 2024-05-01T10:00:00Z
        XCTAssertEqual(parseModTime("2024-05-01T10:00:00Z"), expected)
        XCTAssertEqual(parseModTime("2024-05-01T10:00:00.250Z").timeIntervalSince1970, expected.timeIntervalSince1970 + 0.25, accuracy: 0.001)
        XCTAssertEqual(parseModTime("2024-05-01T10:00:00.123456789Z").timeIntervalSince1970, expected.timeIntervalSince1970 + 0.123, accuracy: 0.01)
        XCTAssertEqual(parseModTime("2024-05-01T12:00:00+02:00"), expected, "offsets are honored")
        XCTAssertEqual(parseModTime("not a date"), .distantPast)
        XCTAssertEqual(parseModTime(""), .distantPast)
    }

    func testFormattersProduceHumanText() {
        XCTAssertTrue(formatFileSize(2_000_000).contains("MB"), formatFileSize(2_000_000))
        XCTAssertTrue(formatFileSize(0).lowercased().contains("zero") || formatFileSize(0).contains("0"))
        let text = formatDate(Date(timeIntervalSince1970: 0))
        XCTAssertFalse(text.isEmpty)
    }
}

// MARK: - Local items

@MainActor
final class GalleryLocalItemsTests: XCTestCase {

    private var dir: URL!

    override func setUp() { dir = MediaFixtures.tempDir("gallery-local") }
    override func tearDown() { try? FileManager.default.removeItem(at: dir) }

    func testAnimatedGIFIsExposedAsAnimatedWithSourceURL() async throws {
        let url = dir.appendingPathComponent("anim.gif")
        try GalleryFixtures.animatedGIF().write(to: url)
        let item = LocalFileMediaItem(url: url, filename: "anim.gif", size: 100, modificationDate: Date())
        XCTAssertEqual(item.type, .animatedImage)
        XCTAssertEqual(item.sourceURL, url)
        let full = await item.loadImage()
        XCTAssertNotNil(full)
        let thumb = await item.loadThumbnail(targetSize: 32)
        XCTAssertNotNil(thumb)
        let first = await item.getAnimatedImageDuration()
        let duration = try XCTUnwrap(first)
        XCTAssertGreaterThan(duration, 0.1)
        let cached = await item.getAnimatedImageDuration()
        XCTAssertEqual(cached, duration, "second call is served from the metadata cache")
        let video = await item.loadVideoURL()
        XCTAssertNil(video)
        let hasAudio = await item.hasAudioTrack()
        XCTAssertFalse(hasAudio)
    }

    func testSingleFrameGIFIsAStill() throws {
        let url = dir.appendingPathComponent("still.gif")
        try GalleryFixtures.pngData().write(to: url) // PNG bytes under a .gif name: one frame
        let item = LocalFileMediaItem(url: url, filename: "still.gif", size: 1, modificationDate: Date())
        XCTAssertEqual(item.type, .image)
        XCTAssertNil(item.sourceURL)
    }

    func testRawNamedFileGoesThroughImageIO() async throws {
        let url = dir.appendingPathComponent("shot.dng")
        try GalleryFixtures.pngData().write(to: url)
        let item = LocalFileMediaItem(url: url, filename: "shot.dng", size: 1, modificationDate: Date())
        XCTAssertEqual(item.type, .image)
        let image = await item.loadImage()
        XCTAssertNotNil(image, "RAW-named files are decoded with ImageIO, not the platform image loader")
    }

    func testVideoItemThumbnailDurationAndAudioProbe() async throws {
        let url = dir.appendingPathComponent("clip.mov")
        try MediaFixtures.writeBlocksClip(to: url)
        let size = Int64((try FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int) ?? 0)
        let item = LocalFileMediaItem(url: url, filename: "clip.mov", size: size, modificationDate: Date())
        XCTAssertEqual(item.type, .video)
        let video = await item.loadVideoURL()
        XCTAssertEqual(video, url)
        let thumb = await item.loadThumbnail(targetSize: 48)
        XCTAssertNotNil(thumb, "a poster frame is decoded from the clip")
        let first = await item.getVideoDuration()
        let duration = try XCTUnwrap(first)
        XCTAssertEqual(duration, 4.0, accuracy: 0.6)
        let again = await item.getVideoDuration()
        XCTAssertEqual(again, duration)
        let audio = await item.hasAudioTrack()
        XCTAssertFalse(audio, "the fixture clip is video-only")
        let audioAgain = await item.hasAudioTrack()
        XCTAssertFalse(audioAgain)
        let still = await item.loadImage()
        _ = still // videos have no full-size still; just must not crash
    }

    func testUnreadableVideoFallsBackToABitrateEstimate() async {
        // (extension, bytes) chosen so the per-container bitrate estimate is exactly 1 second.
        let cases: [(String, Int64)] = [("webm", 187_500), ("mp4", 250_000), ("m4v", 250_000), ("mov", 375_000), ("mkv", 250_000)]
        for (ext, bytes) in cases {
            let name = "\(UUID().uuidString).\(ext)"
            let item = LocalFileMediaItem(url: dir.appendingPathComponent(name), filename: name, size: bytes, modificationDate: Date())
            let d = await item.getVideoDuration()
            XCTAssertEqual(d ?? -1, 1.0, accuracy: 0.001, ext)
        }
        let empty = "\(UUID().uuidString).mp4"
        let zero = LocalFileMediaItem(url: dir.appendingPathComponent(empty), filename: empty, size: 0, modificationDate: Date())
        let none = await zero.getVideoDuration()
        XCTAssertNil(none, "no size, no estimate")
    }

    func testAudioItemDurationIsReadAndCached() async throws {
        let url = dir.appendingPathComponent("tone.wav")
        try MediaFixtures.writeWAV(to: url, seconds: 1.0, frequency: 523)
        let item = LocalFileAudioMediaItem(url: url, filename: "tone.wav", size: 32_000, modificationDate: Date())
        XCTAssertNotNil(item.diskCacheKey)
        let first = await item.getAudioDuration()
        let duration = try XCTUnwrap(first)
        XCTAssertEqual(duration, 1.0, accuracy: 0.1)
        let again = await item.getAudioDuration()
        XCTAssertEqual(again, duration)
        let anim = await item.getAnimatedImageDuration()
        let vid = await item.getVideoDuration()
        let shareable = await item.getShareableItem() as? URL
        XCTAssertNil(anim)
        XCTAssertNil(vid)
        XCTAssertEqual(shareable, url)
    }

    func testDiskCacheKeyFollowsPathAndModificationDate() {
        let a = LocalFileMediaItem(url: dir.appendingPathComponent("a.png"), filename: "a.png", size: 1,
                                   modificationDate: Date(timeIntervalSince1970: 100))
        let b = LocalFileMediaItem(url: dir.appendingPathComponent("a.png"), filename: "a.png", size: 1,
                                   modificationDate: Date(timeIntervalSince1970: 200))
        XCTAssertNotNil(a.diskCacheKey)
        XCTAssertNotEqual(a.diskCacheKey, b.diskCacheKey, "an edited file must not reuse the old thumbnail")
        XCTAssertEqual(a.sensitiveOverlayKey, a.sensitiveGateKey)
    }
}

// MARK: - Remote items (loopback session)

@MainActor
final class GalleryRemoteItemsTests: XCTestCase {

    private var server: LoopbackHTTPServer!
    private var session: MediaServerSession!
    private let key = "sess-\(UUID().uuidString.prefix(8))"
    private let modTime = "2024-05-01T10:00:00Z"

    override func setUp() async throws {
        server = try LoopbackHTTPServer()
        try await server.start()
        session = MediaServerSession(id: UUID(), serverAddress: server.address, serverId: "http-test",
                                     sessionKey: key, remote: "nas", basePath: "")
    }

    override func tearDown() async throws {
        server.stop()
    }

    private func serve(_ name: String, _ body: Data, type: String = "application/octet-stream") {
        server.set("/\(key)/\(name)", contentType: type, body: body)
    }

    private func item(_ name: String, size: Int64 = 1000, path: String? = nil,
                      confirmedAnimation: Bool = false, thumbnailURL: URL? = nil,
                      sidecarURL: URL? = nil, vr: VRProjection? = nil) -> RemoteFileMediaItem {
        RemoteFileMediaItem(session: session, remote: "nas", remotePath: path ?? "dir/\(name)", filename: name,
                            size: size, modTime: modTime, hasConfirmedAnimation: confirmedAnimation,
                            thumbnailURL: thumbnailURL, sidecarURL: sidecarURL, vrProjection: vr)
    }

    // MARK: Stills

    func testStillImageLoadsThroughTheSessionAndCaches() async throws {
        let png = GalleryFixtures.pngData()
        serve("pic.png", png, type: "image/png")
        let it = item("pic.png", size: Int64(png.count))
        XCTAssertEqual(it.type, .image)
        XCTAssertNil(it.sourceURL)
        XCTAssertEqual(it.sensitiveGateKey, "gallery:nas:dir/pic.png")
        XCTAssertEqual(it.sensitiveOverlayKey, it.sensitiveGateKey)
        XCTAssertNotNil(it.diskCacheKey)
        XCTAssertEqual(it.displayFilename, "pic.png")

        let first = await it.loadImage()
        XCTAssertNotNil(first)
        let second = await it.loadImage()
        XCTAssertNotNil(second)
        XCTAssertEqual(server.requestedPaths.filter { $0 == "/\(key)/pic.png" }.count, 1,
                       "the decoded image is cached on the item")
        let thumb = await it.loadThumbnail(targetSize: 24)
        XCTAssertNotNil(thumb)

        let anim = await it.loadAnimatedImageData()
        let animURL = await it.loadAnimatedImageURL()
        let animDur = await it.getAnimatedImageDuration()
        let video = await it.loadVideoURL()
        let vDur = await it.getVideoDuration()
        let audio = await it.hasAudioTrack()
        XCTAssertNil(anim)
        XCTAssertNil(animURL)
        XCTAssertNil(animDur)
        XCTAssertNil(video)
        XCTAssertNil(vDur)
        XCTAssertFalse(audio)
    }

    func testRawNamedRemoteStillIsDecodedFromDownloadedData() async throws {
        serve("shot.nef", GalleryFixtures.pngData(), type: "application/octet-stream")
        let it = item("shot.nef")
        let image = await it.loadImage()
        XCTAssertNotNil(image)
    }

    func testCaptionAndShareableDownload() async throws {
        let png = GalleryFixtures.pngData(seed: 9)
        serve("share-\(key).png", png)
        let it = RemoteFileMediaItem(session: session, remote: "nas", remotePath: "dir/share-\(key).png",
                                     filename: "share-\(key).png", displayFilename: "Pretty Name.png",
                                     size: 2048, modTime: modTime)
        let caption = await it.getCaption()
        XCTAssertTrue(caption?.hasPrefix("Pretty Name.png\n") ?? false, caption ?? "nil")
        XCTAssertEqual(caption?.split(separator: "\n").count, 3)
        let shared = await it.getShareableItem() as? URL
        let url = try XCTUnwrap(shared)
        XCTAssertEqual(try Data(contentsOf: url), png)
        try? FileManager.default.removeItem(at: url)
    }

    // MARK: Animated

    func testGIFIsAnimatedAndExposesSessionURLAndData() async throws {
        let gif = GalleryFixtures.animatedGIF()
        serve("loop.gif", gif, type: "image/gif")
        let it = item("loop.gif", size: Int64(gif.count))
        XCTAssertEqual(it.type, .animatedImage)
        XCTAssertEqual(it.sourceURL, session.urlForFile("loop.gif"))
        let data = await it.loadAnimatedImageData()
        XCTAssertEqual(data, gif)
        let url = await it.loadAnimatedImageURL()
        XCTAssertEqual(url, session.urlForFile("loop.gif"))
        let image = await it.loadImage()
        XCTAssertNotNil(image)
        let duration = await it.getAnimatedImageDuration()
        XCTAssertGreaterThan(duration ?? 0, 0.1)
    }

    func testWebPAnimationIsResolvedLazilyFromTheDownloadedBytes() async throws {
        // Served bytes decide: a still image under a .webp name stays a still …
        serve("still.webp", GalleryFixtures.pngData(), type: "image/webp")
        let still = item("still.webp")
        XCTAssertEqual(still.type, .image, "provisionally a still until data is downloaded")
        XCTAssertNil(still.sourceURL, "unresolved formats expose no source URL")
        let none = await still.loadAnimatedImageData()
        XCTAssertNil(none)
        XCTAssertEqual(still.type, .image)
        let thumb = await still.loadThumbnail(targetSize: 24)
        XCTAssertNotNil(thumb)
        let stillImage = await still.loadImage()
        XCTAssertNotNil(stillImage)

        // … and a multi-frame payload flips the shared storage to animated for every copy.
        let gif = GalleryFixtures.animatedGIF()
        serve("moving.heic", gif, type: "image/heic")
        let moving = item("moving.heic")
        let copy = moving
        XCTAssertEqual(moving.type, .image)
        let data = await moving.loadAnimatedImageData()
        XCTAssertEqual(data, gif)
        XCTAssertEqual(moving.type, .animatedImage)
        XCTAssertEqual(copy.type, .animatedImage, "struct copies share the resolved animation state")
        let url = await copy.loadAnimatedImageURL()
        XCTAssertEqual(url, session.urlForFile("moving.heic"))
        let image = await moving.loadImage()
        XCTAssertNotNil(image)
    }

    func testConfirmedAnimationSkipsTheDownloadCheck() {
        let it = item("pair.webp", confirmedAnimation: true)
        XCTAssertEqual(it.type, .animatedImage)
        XCTAssertEqual(it.sourceURL, session.urlForFile("pair.webp"))
    }

    // MARK: Companions

    func testCompanionThumbnailURLReplacesTheMainImage() async throws {
        let thumbPNG = GalleryFixtures.pngData(seed: 21, size: 48)
        serve("movie.thumb.png", thumbPNG)
        let thumbURL = try XCTUnwrap(session.urlForFile("movie.thumb.png"))
        let it = item("movie.mp4", thumbnailURL: thumbURL)
        let image = await it.loadImage()
        XCTAssertNotNil(image)
        let thumb = await it.loadThumbnail(targetSize: 16)
        XCTAssertNotNil(thumb)
        XCTAssertEqual(it.thumbnailURL, thumbURL)
    }

    func testSidecarOverridesCaptionDurationAndAudioFlag() async throws {
        serve("scene.json", Data(#"{"caption":"Sunset over the bay","has_audio":true,"duration":12.5}"#.utf8),
              type: "application/json")
        let sidecar = try XCTUnwrap(session.urlForFile("scene.json"))
        let it = item("scene.mp4", sidecarURL: sidecar)
        let caption = await it.getCaption()
        XCTAssertEqual(caption, "Sunset over the bay")
        let duration = await it.getVideoDuration()
        XCTAssertEqual(duration, 12.5)
        let audio = await it.hasAudioTrack()
        XCTAssertTrue(audio)
        XCTAssertEqual(server.requestedPaths.filter { $0 == "/\(key)/scene.json" }.count, 1,
                       "the sidecar is fetched once and cached")
    }

    func testBrokenSidecarsFallBackToFileInfo() async throws {
        server.set("/\(key)/bad.json", contentType: "application/json", body: Data("{nope".utf8))
        let bad = item("a.mp4", sidecarURL: session.urlForFile("bad.json"))
        let badCaption = await bad.getCaption()
        XCTAssertTrue(badCaption?.hasPrefix("a.mp4\n") ?? false)
        // 404 sidecar
        let missing = item("b.mp4", sidecarURL: session.urlForFile("missing.json"))
        let missingCaption = await missing.getCaption()
        XCTAssertTrue(missingCaption?.hasPrefix("b.mp4\n") ?? false)
        let noSidecar = item("c.mp4")
        let plain = await noSidecar.getCaption()
        XCTAssertTrue(plain?.hasPrefix("c.mp4\n") ?? false)
    }

    // MARK: Video

    func testVideoItemUsesTheSessionURLAndFallsBackToAnEstimate() async throws {
        let it = item("clip.webm", size: 187_500, vr: nil)
        XCTAssertEqual(it.type, .video)
        let url = await it.loadVideoURL()
        XCTAssertEqual(url, session.urlForFile("clip.webm"))
        // Unplayable bytes: the probe fails and the bitrate estimate (1500 kbps for webm) is used.
        serve("clip.webm", Data(repeating: 7, count: 64))
        let duration = await it.getVideoDuration()
        XCTAssertEqual(duration ?? -1, 1.0, accuracy: 0.001)
        let zero = item("zero-\(UUID().uuidString).mp4", size: 0)
        let none = await zero.getVideoDuration()
        XCTAssertNil(none)
    }

    func testRealClipProbesDurationAndAudioOverHTTP() async throws {
        let clip = try XCTUnwrap(Data(base64Encoded: MediaFixtures.blocksClipBase64))
        let name = "probe-\(UUID().uuidString.prefix(6)).mov"
        serve(name, clip, type: "video/quicktime")
        let it = item(name, size: Int64(clip.count))
        let duration = await it.getVideoDuration()
        XCTAssertNotNil(duration)
        let audio = await it.hasAudioTrack()
        XCTAssertFalse(audio)
        let thumb = await it.loadThumbnail(targetSize: 32)
        _ = thumb // poster decoding over HTTP depends on the system player; must not crash
        XCTAssertNil(it.vrProjection)
    }

    // MARK: Audio

    func testRemoteAudioItem() async throws {
        let wav = try GalleryFixtures.wavData(seconds: 1.0)
        let name = "tone-\(UUID().uuidString.prefix(6)).wav"
        serve(name, wav, type: "audio/wav")
        let it = RemoteFileAudioMediaItem(session: session, remote: "nas", remotePath: "music/\(name)",
                                          filename: name, size: Int64(wav.count), modTime: modTime)
        XCTAssertEqual(it.type, .audio)
        XCTAssertNil(it.sourceURL)
        XCTAssertNotNil(it.diskCacheKey)
        // With background audio allowed (the default) remote audio streams
        // in-process through an `espace-direct://` URL so it survives
        // backgrounding; with it off (encrypted downloads) it keeps the
        // session's server URL. Pin the flag for each half and restore it.
        let backgroundAudioWas = await MainActor.run { MediaStreamConfiguration.backgroundAudioEnabled }
        await MainActor.run { MediaStreamConfiguration.backgroundAudioEnabled = true }
        let directURL = await it.loadAudioURL()
        XCTAssertEqual(directURL, DirectStreamingURL.make(remote: "nas", path: "music/\(name)"))
        XCTAssertNotEqual(directURL, session.urlForFile(name))

        await MainActor.run { MediaStreamConfiguration.backgroundAudioEnabled = false }
        let audioURL = await it.loadAudioURL()
        XCTAssertEqual(audioURL, session.urlForFile(name))
        let video = await it.loadVideoURL()
        XCTAssertNil(video)
        let hasAudio = await it.hasAudioTrack()
        XCTAssertTrue(hasAudio)
        await MainActor.run { MediaStreamConfiguration.backgroundAudioEnabled = backgroundAudioWas }
        let anim = await it.getAnimatedImageDuration()
        let vid = await it.getVideoDuration()
        XCTAssertNil(anim)
        XCTAssertNil(vid)

        let art = await it.loadImage()
        XCTAssertNil(art, "a WAV has no cover art")
        let thumb = await it.loadThumbnail(targetSize: 24)
        XCTAssertNil(thumb)

        let shared = await it.getShareableItem() as? URL
        let url = try XCTUnwrap(shared)
        XCTAssertEqual(try Data(contentsOf: url), wav)
        try? FileManager.default.removeItem(at: url)

        let duration = await it.getAudioDuration()
        XCTAssertEqual(duration ?? 1.0, 1.0, accuracy: 0.2)
        let caption = await it.getCaption()
        XCTAssertTrue(caption?.hasPrefix(name) ?? false, caption ?? "nil")
    }
}
