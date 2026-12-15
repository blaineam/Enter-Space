//
//  TheaterCachePhotosInfoTests.swift
//  EnterSpaceTests
//
//  - TMDB response disk cache + caching transport (fake inner transport,
//    temp directory, fixed key — nothing touches the shared Caches pool).
//  - Photos video-info formatting / parsing helpers and the track reader on a
//    generated clip.
//  - Doppel rule model labels.
//

import XCTest
import AVFoundation
import CryptoKit
@testable import EnterSpace

// MARK: - TMDB cache

private final class CountingTMDBTransport: TMDBTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var _calls = 0
    var status = 200
    var body = Data(#"{"ok":true}"#.utf8)
    var shouldThrow = false
    var calls: Int { lock.lock(); defer { lock.unlock() }; return _calls }
    private func bump() { lock.lock(); _calls += 1; lock.unlock() }
    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        bump()
        if shouldThrow { throw URLError(.notConnectedToInternet) }
        let resp = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!
        return (body, resp)
    }
}

final class TheaterTMDBDiskCacheTests: XCTestCase {

    private var dir: URL!
    private let key = SymmetricKey(size: .bits256)
    override func setUp() { dir = MediaFixtures.tempDir("tmdbcache") }
    override func tearDown() { try? FileManager.default.removeItem(at: dir) }

    private func store(key k: SymmetricKey? = nil) -> TheaterTMDBResponseStore {
        TheaterTMDBResponseStore(directory: dir, keyProvider: FixedArtworkKeyProvider(key: k ?? key))
    }
    private func req(_ s: String, method: String? = nil) -> URLRequest {
        var r = URLRequest(url: URL(string: s)!)
        if let method { r.httpMethod = method }
        return r
    }

    func testCacheKeyIgnoresApiKeyAndQueryOrder() {
        let a = TheaterCachingTMDBTransport.cacheKey(for: URL(string: "https://api.themoviedb.org/3/search/movie?query=x&api_key=SECRET1&year=1999")!)
        let b = TheaterCachingTMDBTransport.cacheKey(for: URL(string: "https://api.themoviedb.org/3/search/movie?year=1999&api_key=OTHER&query=x")!)
        let c = TheaterCachingTMDBTransport.cacheKey(for: URL(string: "https://api.themoviedb.org/3/search/movie?query=y&year=1999")!)
        XCTAssertEqual(a, b)
        XCTAssertNotEqual(a, c)
        XCTAssertEqual(a.count, 64)
        XCTAssertFalse(a.contains("SECRET"))
    }

    func testOnlyGetsToTheAPIHostAreCacheable() {
        XCTAssertTrue(TheaterCachingTMDBTransport.isCacheable(req("https://api.themoviedb.org/3/movie/1")))
        XCTAssertTrue(TheaterCachingTMDBTransport.isCacheable(req("https://api.themoviedb.org/3/movie/1", method: "get")))
        XCTAssertFalse(TheaterCachingTMDBTransport.isCacheable(req("https://api.themoviedb.org/3/movie/1", method: "POST")))
        XCTAssertFalse(TheaterCachingTMDBTransport.isCacheable(req("https://image.tmdb.org/t/p/w500/x.jpg")))
    }

    func testStoreRoundTripAgeAndDiskUsage() async throws {
        let s = store()
        let missing = await s.entry(forKey: "k")
        XCTAssertNil(missing)
        await s.store(Data("payload".utf8), forKey: "k")
        let e = try await XCTUnwrapAsync(await s.entry(forKey: "k"))
        XCTAssertEqual(e.body, Data("payload".utf8))
        XCTAssertLessThan(e.age(), 5)
        XCTAssertEqual(e.age(now: Date(timeIntervalSinceNow: -10_000)), 0, "age never goes negative")
        let used = await s.diskUsage()
        XCTAssertGreaterThan(used, 0)
        await s.purgeAll()
        let afterPurge = await s.entry(forKey: "k")
        XCTAssertNil(afterPurge)
        let emptyUsage = await s.diskUsage()
        XCTAssertEqual(emptyUsage, 0)
    }

    func testWrongKeyOrCorruptFileSelfHealsByDeletion() async throws {
        let s = store()
        await s.store(Data("x".utf8), forKey: "k")
        let file = dir.appendingPathComponent("k.enc")
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
        let other = store(key: SymmetricKey(size: .bits256))
        let miss = await other.entry(forKey: "k")
        XCTAssertNil(miss)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path), "undecryptable entries are deleted")
    }

    private struct NoKey: ArtworkKeyProvider {
        func artworkKey() async throws -> SymmetricKey { throw ArtworkCacheError.keyUnavailable }
    }

    func testUnavailableKeyDegradesToNoop() async {
        let s = TheaterTMDBResponseStore(directory: dir, keyProvider: NoKey())
        await s.store(Data("x".utf8), forKey: "k")
        let e = await s.entry(forKey: "k")
        XCTAssertNil(e)
        let used = await s.diskUsage()
        XCTAssertEqual(used, 0)
    }

    func testTransportServesFreshHitsWithoutNetwork() async throws {
        let inner = CountingTMDBTransport()
        let t = TheaterCachingTMDBTransport(wrapping: inner, store: store(), ttl: 3600)
        let r = req("https://api.themoviedb.org/3/movie/603?api_key=K")
        let (d1, _) = try await t.data(for: r)
        let (d2, resp2) = try await t.data(for: r)
        XCTAssertEqual(d1, d2)
        XCTAssertEqual(inner.calls, 1, "the second request is a disk hit")
        XCTAssertEqual((resp2 as? HTTPURLResponse)?.statusCode, 200)
    }

    func testNonCacheableRequestsPassStraightThrough() async throws {
        let inner = CountingTMDBTransport()
        let t = TheaterCachingTMDBTransport(wrapping: inner, store: store(), ttl: 3600)
        let r = req("https://image.tmdb.org/t/p/w500/a.jpg")
        _ = try await t.data(for: r)
        _ = try await t.data(for: r)
        XCTAssertEqual(inner.calls, 2)
    }

    func testExpiredEntryRevalidatesAndServerErrorFallsBackToStale() async throws {
        let inner = CountingTMDBTransport()
        let s = store()
        let t = TheaterCachingTMDBTransport(wrapping: inner, store: s, ttl: 0)   // always stale
        let r = req("https://api.themoviedb.org/3/tv/1")
        _ = try await t.data(for: r)
        inner.status = 429
        inner.body = Data("rate limited".utf8)
        let (d, resp) = try await t.data(for: r)
        XCTAssertEqual(d, Data(#"{"ok":true}"#.utf8), "a 429 prefers the stale cached body")
        XCTAssertEqual((resp as? HTTPURLResponse)?.statusCode, 200)
        XCTAssertEqual(inner.calls, 2)

        // Offline also serves the cache.
        inner.shouldThrow = true
        let (offline, _) = try await t.data(for: r)
        XCTAssertEqual(offline, Data(#"{"ok":true}"#.utf8))

        // Nothing cached + failing network surfaces the failure.
        await s.purgeAll()
        do { _ = try await t.data(for: r); XCTFail("expected a throw") } catch {}
        inner.shouldThrow = false
        let (raw, rawResp) = try await t.data(for: r)
        XCTAssertEqual((rawResp as? HTTPURLResponse)?.statusCode, 429, "no cache: the error response is passed through")
        XCTAssertEqual(raw, Data("rate limited".utf8))
    }

    func testErrorResponsesAreNeverCached() async throws {
        let inner = CountingTMDBTransport()
        inner.status = 500
        let s = store()
        let t = TheaterCachingTMDBTransport(wrapping: inner, store: s, ttl: 3600)
        _ = try await t.data(for: req("https://api.themoviedb.org/3/x"))
        let used = await s.diskUsage()
        XCTAssertEqual(used, 0)
    }
}

// MARK: - Photos video info

final class PhotosVideoInfoTests: XCTestCase {

    func testISO6709DecimalDegreesWithAltitudeAndSuffix() throws {
        let c = try XCTUnwrap(PhotosVideoInfoLoader.parseISO6709("+34.0595-118.4460+091.541/"))
        XCTAssertEqual(c.lat, 34.0595, accuracy: 1e-9)
        XCTAssertEqual(c.lon, -118.4460, accuracy: 1e-9)
        let south = try XCTUnwrap(PhotosVideoInfoLoader.parseISO6709("-33.8688+151.2093/"))
        XCTAssertEqual(south.lat, -33.8688, accuracy: 1e-9)
        XCTAssertEqual(south.lon, 151.2093, accuracy: 1e-9)
    }

    func testISO6709DegreesMinutesAreConverted() throws {
        let c = try XCTUnwrap(PhotosVideoInfoLoader.parseISO6709("+4807.038+01131.000/"))
        XCTAssertEqual(c.lat, 48 + 7.038 / 60, accuracy: 1e-9)
        XCTAssertEqual(c.lon, 11 + 31.0 / 60, accuracy: 1e-9)
        let neg = try XCTUnwrap(PhotosVideoInfoLoader.parseISO6709("-4807.038-01131.000/"))
        XCTAssertLessThan(neg.lat, 0)
        XCTAssertLessThan(neg.lon, 0)
    }

    func testISO6709RejectsGarbageOriginAndSingleGroup() {
        XCTAssertNil(PhotosVideoInfoLoader.parseISO6709(""))
        XCTAssertNil(PhotosVideoInfoLoader.parseISO6709("+34.0595/"))
        XCTAssertNil(PhotosVideoInfoLoader.parseISO6709("+0.0+0.0/"), "null island is treated as missing GPS")
        XCTAssertNil(PhotosVideoInfoLoader.parseISO6709("hello"))
    }

    func testFormatters() {
        XCTAssertEqual(PhotosVideoInfoLoader.formattedDuration(59.6), "1:00")
        XCTAssertEqual(PhotosVideoInfoLoader.formattedDuration(75), "1:15")
        XCTAssertEqual(PhotosVideoInfoLoader.formattedDuration(3_725), "1:02:05")
        XCTAssertEqual(PhotosVideoInfoLoader.formattedBitrate(2_500_000), "2.5 Mbps")
        XCTAssertEqual(PhotosVideoInfoLoader.formattedBitrate(640_000), "640 kbps")
        XCTAssertEqual(PhotosVideoInfoLoader.aspectString(width: 1920, height: 1080), "16:9")
        XCTAssertEqual(PhotosVideoInfoLoader.aspectString(width: 1080, height: 1920), "9:16")
        XCTAssertEqual(PhotosVideoInfoLoader.aspectString(width: 2391, height: 1000), "2.39:1", "odd ratios fall back to decimals")
        XCTAssertNil(PhotosVideoInfoLoader.aspectString(width: 0, height: 10))
    }

    private func fourCC(_ s: String) -> FourCharCode {
        s.utf8.reduce(FourCharCode(0)) { ($0 << 8) | FourCharCode($1) }
    }

    func testCodecNamesForKnownAndUnknownFourCCs() {
        XCTAssertEqual(PhotosVideoInfoLoader.codecName(fourCC: fourCC("avc1"), video: true), "H.264")
        XCTAssertEqual(PhotosVideoInfoLoader.codecName(fourCC: fourCC("hvc1"), video: true), "HEVC")
        XCTAssertEqual(PhotosVideoInfoLoader.codecName(fourCC: fourCC("ap4h"), video: true), "ProRes 4444")
        XCTAssertEqual(PhotosVideoInfoLoader.codecName(fourCC: fourCC("aac "), video: false), "AAC")
        XCTAssertEqual(PhotosVideoInfoLoader.codecName(fourCC: fourCC("ec-3"), video: false), "Dolby Digital Plus")
        XCTAssertEqual(PhotosVideoInfoLoader.codecName(fourCC: fourCC("xyz1"), video: true), "XYZ1")
        // An audio code is not a video code and vice versa.
        XCTAssertEqual(PhotosVideoInfoLoader.codecName(fourCC: fourCC("avc1"), video: false), "AVC1")
        XCTAssertEqual(PhotosVideoInfoLoader.fourCCString(fourCC("hev1")), "hev1")
    }

    func testProvidesVideoInfoByKind() {
        func item(_ kind: MediaIndexItem.Kind, _ path: String) -> MediaIndexItem {
            MediaIndexItem(id: "i", remote: "R", path: path, kind: kind, size: 1)
        }
        XCTAssertTrue(PhotosVideoInfoLoader.providesVideoInfo(for: item(.video, "a.mp4")))
        XCTAssertTrue(PhotosVideoInfoLoader.providesVideoInfo(for: item(.live, "a.heic")))
        XCTAssertTrue(PhotosVideoInfoLoader.providesVideoInfo(for: item(.pano360, "a.INSV")))
        XCTAssertFalse(PhotosVideoInfoLoader.providesVideoInfo(for: item(.pano360, "a.jpg")))
        XCTAssertFalse(PhotosVideoInfoLoader.providesVideoInfo(for: item(.photo, "a.jpg")))
        XCTAssertFalse(PhotosVideoInfoLoader.providesVideoInfo(for: item(.raw, "a.dng")))
    }

    func testTransportRowsReadGeneratedClip() async throws {
        let dir = MediaFixtures.tempDir("vinfo")
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("clip.mov")
        try MediaFixtures.writeBlocksClip(to: url)
        let asset = AVURLAsset(url: url)

        // Indexed duration/dimensions missing → the track's fill the gap.
        let bare = MediaIndexItem(id: "i", remote: "R", path: "clip.mov", kind: .video, size: 400_000)
        let rows: [PhotosExifRow] = await PhotosVideoInfoLoader.transportRows(asset: asset, item: bare)
        let byKey = Dictionary(rows.map { ($0.key, $0.value) }, uniquingKeysWith: { a, _ in a })
        XCTAssertEqual(byKey["Dimensions"], "64 × 64")
        XCTAssertEqual(byKey["Aspect Ratio"], "1:1")
        XCTAssertEqual(byKey["Codec"], "H.264")
        XCTAssertNotNil(byKey["Duration"])
        XCTAssertNotNil(byKey["Bitrate"])
        XCTAssertNil(byKey["Audio"], "no audio track, no audio row")

        // Already-indexed fields are not repeated.
        let indexed = MediaIndexItem(id: "i", remote: "R", path: "clip.mov", kind: .video, size: 1,
                                     width: 64, height: 64, duration: 2)
        let rows2 = await PhotosVideoInfoLoader.transportRows(asset: asset, item: indexed)
        XCTAssertFalse(rows2.contains { $0.key == "Duration" })
        XCTAssertFalse(rows2.contains { $0.key == "Dimensions" })
        XCTAssertTrue(rows2.contains { $0.key == "Aspect Ratio" })

        // Container metadata on a file without tags is simply empty.
        let meta = await PhotosVideoInfoLoader.metadataDetails(asset: asset)
        XCTAssertNil(meta.coordinate)
    }

    func testTransportRowsForUnreadableAssetIsEmpty() async {
        let asset = AVURLAsset(url: URL(fileURLWithPath: "/nonexistent/clip-\(UUID().uuidString).mov"))
        let item = MediaIndexItem(id: "i", remote: "R", path: "c.mov", kind: .video, size: 10)
        let rows = await PhotosVideoInfoLoader.transportRows(asset: asset, item: item)
        XCTAssertTrue(rows.isEmpty)
    }
}

// MARK: - Doppel rule labels

final class DoppelRuleLabelTests: XCTestCase {

    func testEveryFactorHasLabelsHelpAndAtLeastOneValidOrder() {
        for f in DoppelRule.Factor.allCases {
            XCTAssertFalse(f.displayName.isEmpty)
            XCTAssertFalse(f.helpText.isEmpty)
            XCTAssertTrue(f.isV1Supported)
            let orders = DoppelRule.Order.valid(for: f)
            XCTAssertFalse(orders.isEmpty, "\(f) must offer an order")
            for o in orders { XCTAssertFalse(o.displayName(for: f).isEmpty) }
        }
        for o in DoppelRule.Order.allCases { XCTAssertFalse(o.displayName.isEmpty) }
    }

    func testFactorSpecificOrderWording() {
        XCTAssertEqual(DoppelRule.Order.preferSmaller.displayName(for: .watermarkScore), "Without Watermark")
        XCTAssertEqual(DoppelRule.Order.preferLarger.displayName(for: .audioContent), "With Sound")
        XCTAssertEqual(DoppelRule.Order.preferSmaller.displayName(for: .mediaSimilarityType), "Prefer Exact Match")
        XCTAssertEqual(DoppelRule.Order.preferLarger.displayName(for: .bitrate), "Higher Bitrate (Better Quality)")
        XCTAssertEqual(DoppelRule.Order.preferLarger.displayName(for: .size), "Prefer Larger")
    }

    func testProbeRequirementAndDefaultRules() {
        XCTAssertTrue(DoppelRule.Factor.codec.requiresMediaProbe)
        XCTAssertTrue(DoppelRule.Factor.bitrate.requiresMediaProbe)
        XCTAssertFalse(DoppelRule.Factor.size.requiresMediaProbe)
        XCTAssertFalse(DoppelRule.Factor.fileNameLength.requiresMediaProbe)
        XCTAssertEqual(DoppelRuleSet().rules.first?.factor, .watermarkScore)
        XCTAssertEqual(DoppelRuleSet.defaultRules.count, 4)
    }

    func testGroupWastedBytesAndScanProgressDefaults() {
        func f(_ n: String, _ size: Int64) -> DoppelFile {
            DoppelFile(path: n, name: n, size: size, modTime: nil, extension: "jpg", mediaType: .image)
        }
        let g = DoppelGroup(hash: "h", hashType: "MD5", size: 10, members: [f("a", 10), f("b", 40), f("c", 25)])
        XCTAssertEqual(g.wastedBytes, 35, "everything except the largest member")
        XCTAssertEqual(DoppelGroup(hash: "h", hashType: "MD5", size: 1, members: [f("a", 1)]).wastedBytes, 0)
        XCTAssertEqual(g.id, "h")
        let p = DoppelScanProgress()
        XCTAssertEqual(p.phase, .idle)
        XCTAssertEqual(DoppelScanProgress.Phase.hashing.rawValue, "Computing hashes")
    }
}
