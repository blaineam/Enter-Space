//
//  DoppelHashingTests.swift
//  EnterSpaceTests
//
//  Doppel's perceptual hashers, media probe, watermark gate, exact-group
//  store and similarity collector against generated fixtures (temp dirs only).
//

import XCTest
import CoreGraphics
@testable import EnterSpace

final class DoppelHashingTests: XCTestCase {

    private var dir: URL!
    override func setUp() { dir = MediaFixtures.tempDir("doppel") }
    override func tearDown() { try? FileManager.default.removeItem(at: dir) }

    // MARK: Hash value types

    func testPHashDistanceIsHammingAndSymmetric() {
        let a = DoppelPHash(bits: 0b1010), b = DoppelPHash(bits: 0b0110)
        XCTAssertEqual(a.distance(to: b), 2)
        XCTAssertEqual(b.distance(to: a), 2)
        XCTAssertEqual(a.distance(to: a), 0)
        XCTAssertEqual(DoppelPHash(bits: 0).distance(to: DoppelPHash(bits: .max)), 64)
    }

    func testVideoHashDistanceIsWorseOfTwoFrames() {
        let a = DoppelVideoHash(start: DoppelPHash(bits: 0), end: DoppelPHash(bits: 0))
        let b = DoppelVideoHash(start: DoppelPHash(bits: 0b1), end: DoppelPHash(bits: 0b1111))
        XCTAssertEqual(a.distance(to: b), 4)
    }

    func testAudioFingerprintDistanceAndBitCount() {
        let a = DoppelAudioFingerprint(words: [0, 0, 0])
        let b = DoppelAudioFingerprint(words: [1, 3, 7, 99])
        XCTAssertEqual(a.bitCount, 192)
        // Only the common prefix of words is compared.
        XCTAssertEqual(a.distance(to: b), 1 + 2 + 3)
    }

    // MARK: Image hashing

    func testImageHashIsStableAndSurvivesRescale() throws {
        let small = MediaFixtures.cgImage(.blocks(seed: 1), size: 64)
        let big = MediaFixtures.cgImage(.blocks(seed: 1), size: 256)
        let h1 = try XCTUnwrap(DoppelImageHasher.hash(cgImage: small))
        XCTAssertEqual(h1, DoppelImageHasher.hash(cgImage: small))
        let h2 = try XCTUnwrap(DoppelImageHasher.hash(cgImage: big))
        XCTAssertLessThanOrEqual(h1.distance(to: h2), 10, "a rescale must stay within the default image threshold")
    }

    func testDifferentImagesAreFarApart() throws {
        let a = try XCTUnwrap(DoppelImageHasher.hash(cgImage: MediaFixtures.cgImage(.blocks(seed: 1))))
        let b = try XCTUnwrap(DoppelImageHasher.hash(cgImage: MediaFixtures.cgImage(.blocks(seed: 2))))
        let checker = try XCTUnwrap(DoppelImageHasher.hash(cgImage: MediaFixtures.cgImage(.checker)))
        XCTAssertGreaterThan(a.distance(to: b), 10)
        XCTAssertGreaterThan(a.distance(to: checker), 10)
    }

    func testImageHashFromFileMatchesCGImageHashAndMissingFileIsNil() throws {
        let img = MediaFixtures.cgImage(.checker)
        let url = MediaFixtures.writePNG(img, to: dir.appendingPathComponent("c.png"))
        XCTAssertEqual(DoppelImageHasher.hash(localFile: url), DoppelImageHasher.hash(cgImage: img))
        XCTAssertNil(DoppelImageHasher.hash(localFile: dir.appendingPathComponent("nope.png")))
        let junk = dir.appendingPathComponent("junk.png")
        try Data("not an image".utf8).write(to: junk)
        XCTAssertNil(DoppelImageHasher.hash(localFile: junk))
    }

    // MARK: Audio hashing

    func testAudioHashSameSignalMatchesAndReversedSweepDiffers() async throws {
        let a = dir.appendingPathComponent("a.wav"), a2 = dir.appendingPathComponent("a2.wav")
        let b = dir.appendingPathComponent("b.wav")
        try MediaFixtures.writeWAV(to: a, seconds: 3, frequency: 300, endFrequency: 6_000)
        try MediaFixtures.writeWAV(to: a2, seconds: 3, frequency: 300, endFrequency: 6_000)
        try MediaFixtures.writeWAV(to: b, seconds: 3, frequency: 6_000, endFrequency: 300)
        let ha = try await XCTUnwrapAsync(await DoppelAudioHasher.hash(localFile: a))
        let ha2 = try await XCTUnwrapAsync(await DoppelAudioHasher.hash(localFile: a2))
        let hb = try await XCTUnwrapAsync(await DoppelAudioHasher.hash(localFile: b))
        XCTAssertEqual(ha.bitCount, DoppelAudioHasher.bitCount)
        XCTAssertEqual(ha.distance(to: ha2), 0)
        XCTAssertGreaterThan(ha.distance(to: hb), 32, "a time-reversed sweep has a very different spectrogram")
    }

    func testAudioHashSurvivesSampleRateChange() async throws {
        let lo = dir.appendingPathComponent("lo.wav"), hi = dir.appendingPathComponent("hi.wav")
        try MediaFixtures.writeWAV(to: lo, seconds: 3, frequency: 300, endFrequency: 6_000, sampleRate: 16_000)
        try MediaFixtures.writeWAV(to: hi, seconds: 3, frequency: 300, endFrequency: 6_000, sampleRate: 44_100)
        let hl = try await XCTUnwrapAsync(await DoppelAudioHasher.hash(localFile: lo))
        let hh = try await XCTUnwrapAsync(await DoppelAudioHasher.hash(localFile: hi))
        XCTAssertLessThanOrEqual(hl.distance(to: hh), 64, "same source at another sample rate stays within the default audio threshold")
    }

    func testAudioHashRejectsMissingTooShortAndGarbage() async throws {
        let missing = await DoppelAudioHasher.hash(localFile: dir.appendingPathComponent("none.wav"))
        XCTAssertNil(missing)
        let tiny = dir.appendingPathComponent("tiny.wav")
        try MediaFixtures.writeWAV(to: tiny, seconds: 0.1, frequency: 440)
        let tinyHash = await DoppelAudioHasher.hash(localFile: tiny)
        XCTAssertNil(tinyHash)
        let junk = dir.appendingPathComponent("junk.wav")
        try Data("RIFFnope".utf8).write(to: junk)
        let junkHash = await DoppelAudioHasher.hash(localFile: junk)
        XCTAssertNil(junkHash)
    }

    // MARK: Video hashing + probing

    func testVideoHashAndProbe() async throws {
        let url = dir.appendingPathComponent("v.mov")
        try MediaFixtures.writeBlocksClip(to: url)
        let vh = try await XCTUnwrapAsync(await DoppelVideoHasher.hash(localFile: url))
        let still = try XCTUnwrap(DoppelImageHasher.hash(cgImage: MediaFixtures.cgImage(.blocks(seed: 7))))
        XCTAssertLessThanOrEqual(vh.start.distance(to: still), 10, "the decoded first frame hashes like the source image")
        XCTAssertLessThanOrEqual(vh.start.distance(to: vh.end), 4, "a static clip has matching start and end frames")

        let info = await DoppelMediaProbe.probeVideo(localFile: url)
        XCTAssertEqual(info.codec, .h264)
        XCTAssertEqual(info.width, 64)
        XCTAssertEqual(info.height, 64)
        XCTAssertEqual(info.pixelArea, 4096)
        XCTAssertGreaterThan(info.durationSeconds ?? 0, 2)
        XCTAssertEqual(info.hasAudibleAudio, false, "no audio track means not audible")
    }

    func testVideoHashRejectsNonVideo() async {
        let junk = dir.appendingPathComponent("x.mov")
        try? Data("nope".utf8).write(to: junk)
        let h = await DoppelVideoHasher.hash(localFile: junk)
        XCTAssertNil(h)
        let f = await DoppelVideoHasher.hashFrame(localFile: junk, atSeconds: 0)
        XCTAssertNil(f)
    }

    func testProbeImageReportsDimensions() {
        let url = MediaFixtures.writePNG(MediaFixtures.cgImage(.solid(10), size: 48),
                                         to: dir.appendingPathComponent("p.png"))
        let info = DoppelMediaProbe.probeImage(localFile: url, fileExtension: "png")
        XCTAssertEqual(info.width, 48)
        XCTAssertEqual(info.height, 48)
        XCTAssertEqual(info.codec, .unknown)
        let none = DoppelMediaProbe.probeImage(localFile: dir.appendingPathComponent("zz.png"), fileExtension: "png")
        XCTAssertEqual(none.pixelArea, 0)
    }

    func testProbeAudioReportsAudibility() async throws {
        let loud = dir.appendingPathComponent("loud.wav"), quiet = dir.appendingPathComponent("quiet.wav")
        try MediaFixtures.writeWAV(to: loud, seconds: 1, frequency: 440, amplitude: 0.6)
        try MediaFixtures.writeWAV(to: quiet, seconds: 1, frequency: 440, amplitude: 0)
        let l = await DoppelMediaProbe.probeAudio(localFile: loud)
        XCTAssertEqual(l.codec, .wav)
        XCTAssertEqual(l.hasAudibleAudio, true)
        XCTAssertEqual(l.durationSeconds ?? 0, 1, accuracy: 0.1)
        let q = await DoppelMediaProbe.probeAudio(localFile: quiet)
        XCTAssertEqual(q.hasAudibleAudio, false)
        let m = await DoppelMediaProbe.probeAudio(localFile: dir.appendingPathComponent("gone.wav"))
        XCTAssertEqual(m.codec, .unknown)
    }

    func testCodecRankingPrefersModernAndLossless() {
        XCTAssertLessThan(DoppelCodec.av1.defaultRank, DoppelCodec.h264.defaultRank)
        XCTAssertLessThan(DoppelCodec.flac.defaultRank, DoppelCodec.mp3.defaultRank)
        XCTAssertLessThan(DoppelCodec.mp3.defaultRank, DoppelCodec.unknown.defaultRank)
        for c in DoppelCodec.allCases { XCTAssertFalse(c.displayName.isEmpty) }
        XCTAssertEqual(DoppelMediaInfo.unknown.codec, .unknown)
    }

    // MARK: Watermark

    func testWatermarkScoreThreshold() {
        XCTAssertFalse(DoppelWatermark.clean.isLikelyWatermarked)
        XCTAssertTrue(DoppelWatermark(score: 0.5).isLikelyWatermarked)
        XCTAssertFalse(DoppelWatermark(score: 0.49, reason: "x").isLikelyWatermarked)
    }

    func testWatermarkDetectorCleanForBlankTinyAndUnreadable() async {
        let blank = await DoppelWatermarkDetector.detect(cgImage: MediaFixtures.cgImage(.solid(200), size: 128))
        XCTAssertFalse(blank.isLikelyWatermarked)
        let tiny = await DoppelWatermarkDetector.detect(cgImage: MediaFixtures.cgImage(.solid(0), size: 16))
        XCTAssertEqual(tiny, .clean)
        let missing = await DoppelWatermarkDetector.detect(localFile: dir.appendingPathComponent("nope.png"))
        XCTAssertEqual(missing, .clean)
        let url = MediaFixtures.writePNG(MediaFixtures.cgImage(.solid(128), size: 96), to: dir.appendingPathComponent("w.png"))
        let fromFile = await DoppelWatermarkDetector.detect(localFile: url)
        XCTAssertFalse(fromFile.isLikelyWatermarked)
    }

    // MARK: Exact group store

    private func file(_ name: String, size: Int64) -> DoppelFile {
        DoppelFile(path: "/d/\(name)", name: name, size: size, modTime: nil,
                   extension: "bin", mediaType: .other)
    }

    func testExactStoreGroupsByHashAndIgnoresSingletons() throws {
        let store = try DoppelExactGroupStore()
        defer { store.close() }
        store.withTransaction {
            store.addCandidate(file: file("a", size: 10), hashKey: "SHA-1:aa|10", hashType: "SHA-1")
            store.addCandidate(file: file("b", size: 10), hashKey: "SHA-1:aa|10", hashType: "SHA-1")
            store.addCandidate(file: file("c", size: 10), hashKey: "SHA-1:bb|10", hashType: "SHA-1")
            store.addCandidate(file: file("d", size: 20), hashKey: "MD5:cc|20", hashType: "MD5")
            store.addCandidate(file: file("e", size: 20), hashKey: "MD5:cc|20", hashType: nil)
        }
        let groups = store.duplicateGroups()
        XCTAssertEqual(groups.count, 2)
        let g1 = try XCTUnwrap(groups.first { $0.hashType == "SHA-1" })
        XCTAssertEqual(Set(g1.files.map(\.name)), ["a", "b"])
        XCTAssertEqual(g1.size, 10)
        XCTAssertNotEqual(g1.hashKey, "SHA-1:aa|10", "the literal backend hash must not be the group key")
        XCTAssertEqual(g1.hashKey.count, 64, "the key is the hex of an HMAC-SHA-256")
        let g2 = try XCTUnwrap(groups.first { $0.size == 20 })
        XCTAssertEqual(Set(g2.files.map(\.name)), ["d", "e"])
    }

    func testExactStoreSizeCollisionsThenUpdateHashJoinsGroup() throws {
        let store = try DoppelExactGroupStore()
        defer { store.close() }
        store.addCandidate(file: file("a", size: 7), hashKey: nil, hashType: nil)
        store.addCandidate(file: file("b", size: 7), hashKey: nil, hashType: nil)
        store.addCandidate(file: file("lonely", size: 9), hashKey: nil, hashType: nil)
        XCTAssertEqual(store.sizeCollisionTotal(), 2)
        let collisions = store.sizeCollisions()
        XCTAssertEqual(collisions.count, 1)
        XCTAssertEqual(collisions[0].size, 7)
        XCTAssertEqual(Set(collisions[0].files.map(\.file.name)), ["a", "b"])
        XCTAssertTrue(store.duplicateGroups().isEmpty, "unhashed rows are never reported as duplicates")

        for c in collisions[0].files { store.updateHash(rowid: c.rowid, hashKey: "MD5:zz|7", hashType: "MD5") }
        XCTAssertEqual(store.sizeCollisionTotal(), 0)
        XCTAssertTrue(store.sizeCollisions().isEmpty)
        let groups = store.duplicateGroups()
        XCTAssertEqual(groups.count, 1)
        XCTAssertEqual(groups[0].hashType, "MD5")
        XCTAssertEqual(groups[0].files.count, 2)
    }

    func testExactStoreCloseIsIdempotentAndEmptiesResults() throws {
        let store = try DoppelExactGroupStore()
        store.addCandidate(file: file("a", size: 1), hashKey: "k", hashType: "MD5")
        store.close()
        store.close()
        XCTAssertTrue(store.duplicateGroups().isEmpty)
        XCTAssertTrue(store.sizeCollisions().isEmpty)
        XCTAssertEqual(store.sizeCollisionTotal(), 0)
        store.addCandidate(file: file("late", size: 1), hashKey: "k", hashType: "MD5")
        store.updateHash(rowid: 1, hashKey: "k", hashType: "MD5")
    }

    // MARK: Similarity collector

    func testSimilarityCollectorRoundTripsAllThreeKinds() async {
        let c = SimilarityCollector()
        let f1 = file("img", size: 1), f2 = file("vid", size: 2), f3 = file("aud", size: 3)
        await c.addImage(file: f1, hash: DoppelPHash(bits: .max))
        await c.addVideo(file: f2, hash: DoppelVideoHash(start: DoppelPHash(bits: 5), end: DoppelPHash(bits: 9)))
        await c.addAudio(file: f3, hash: DoppelAudioFingerprint(words: [1, 2, .max]))
        await c.bump()
        let s = await c.snapshot()
        XCTAssertEqual(s.processed, 4)
        XCTAssertEqual(s.images.map(\.file.name), ["img"])
        XCTAssertEqual(s.images[0].hash.bits, .max, "UInt64 bits survive the signed SQLite column")
        XCTAssertEqual(s.videos[0].hash.end.bits, 9)
        XCTAssertEqual(s.audios[0].hash.words, [1, 2, .max])
        XCTAssertEqual(s.audios[0].file.name, "aud")
    }

    // MARK: Models + helpers

    func testDateParserHandlesFractionalPlainAndGarbage() {
        XCTAssertNotNil(DoppelDateParser.parse("2024-05-01T10:20:30Z"))
        let frac = DoppelDateParser.parse("2024-05-01T10:20:30.250Z")
        XCTAssertEqual(frac?.timeIntervalSince1970 ?? 0, 1_714_558_830.25, accuracy: 0.001)
        XCTAssertNil(DoppelDateParser.parse("yesterday"))
    }

    func testScanErrorDescriptions() {
        XCTAssertEqual(DoppelScanError.cancelled.errorDescription, "Scan cancelled.")
        XCTAssertTrue(DoppelScanError.listFailed("boom").errorDescription!.contains("boom"))
        XCTAssertTrue(DoppelScanError.decodeFailed("bad").errorDescription!.contains("bad"))
        XCTAssertNotNil(DoppelScanError.rcUnavailable.errorDescription)
    }

    func testMatchTypeAndMediaTypeLabels() {
        for t in DoppelMatchType.allCases { XCTAssertFalse(t.displayName.isEmpty); XCTAssertFalse(t.shortTag.isEmpty) }
        for m in DoppelScanMode.allCases { XCTAssertFalse(m.displayName.isEmpty) }
        for m in DoppelMediaType.allCases { XCTAssertFalse(m.iconName.isEmpty) }
        XCTAssertEqual(DoppelMediaType(extension: "JPG"), .image)
        XCTAssertEqual(DoppelMediaType(extension: "mp4"), .video)
        XCTAssertEqual(DoppelMediaType(extension: "mp3"), .audio)
        XCTAssertEqual(DoppelMediaType(extension: "weird"), .other)
    }
}

/// `XCTUnwrap` with an async autoclosure.
func XCTUnwrapAsync<T>(_ expr: @autoclosure () async throws -> T?, file: StaticString = #filePath, line: UInt = #line) async throws -> T {
    let v = try await expr()
    return try XCTUnwrap(v, file: file, line: line)
}
