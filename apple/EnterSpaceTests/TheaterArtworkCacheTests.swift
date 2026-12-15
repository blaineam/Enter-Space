//
//  TheaterArtworkCacheTests.swift
//  EnterSpaceTests
//
//  ArtworkCache tests with a temp directory + fixed key (the stable-KEK
//  provider is production-only). The critical assertions: bytes on disk
//  are ciphertext, a different key cannot read them, and the fetch-through
//  path never re-downloads what's cached.
//

import XCTest
import CryptoKit
@testable import EnterSpace

private final class CountingArtworkTransport: TMDBTransport, @unchecked Sendable {
    private let lock = NSLock()
    private(set) var requestCount = 0
    let payload: Data

    init(payload: Data) { self.payload = payload }

    /// Sync helper — NSLock is async-unavailable in Swift 6 mode.
    private func bumpRequestCount() {
        lock.lock(); defer { lock.unlock() }
        requestCount += 1
    }

    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        bumpRequestCount()
        let response = HTTPURLResponse(url: request.url!, statusCode: 200,
                                       httpVersion: nil, headerFields: nil)!
        return (payload, response)
    }
}

final class TheaterArtworkCacheTests: XCTestCase {

    private var directory: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("theater-artwork-tests-\(UUID().uuidString)", isDirectory: true)
    }

    override func tearDownWithError() throws {
        if let directory { try? FileManager.default.removeItem(at: directory) }
        try super.tearDownWithError()
    }

    private func makeCache(key: SymmetricKey = SymmetricKey(size: .bits256)) -> ArtworkCache {
        ArtworkCache(directory: directory, keyProvider: FixedArtworkKeyProvider(key: key))
    }

    /// A 1×1 red PNG (valid image data for the CGImage decode path).
    private let onePixelPNG = Data(base64Encoded:
        "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR4nGP4z8DwHwAFAAH/q842iQAAAABJRU5ErkJggg==")!

    private let posterPath = "/pB8BM7pdSp6B6Ih7QZ4DrQ3PmJK.jpg"

    // MARK: Round trip

    func testStoreAndLoadRoundTrip() async throws {
        let cache = makeCache()
        try await cache.store(onePixelPNG, forPath: posterPath, size: .w342)
        let loaded = await cache.data(forPath: posterPath, size: .w342)
        XCTAssertEqual(loaded, onePixelPNG)
    }

    func testMissReturnsNil() async {
        let cache = makeCache()
        let loaded = await cache.data(forPath: posterPath, size: .w342)
        XCTAssertNil(loaded)
    }

    // MARK: Encryption discipline

    func testBytesOnDiskAreCiphertext() async throws {
        let cache = makeCache()
        try await cache.store(onePixelPNG, forPath: posterPath, size: .w342)

        let fileName = ArtworkCache.fileName(forPath: posterPath, size: .w342)
        XCTAssertTrue(fileName.hasSuffix(".enc"))
        let fileURL = directory.appendingPathComponent(fileName)
        let onDisk = try Data(contentsOf: fileURL)

        XCTAssertNotEqual(onDisk, onePixelPNG)
        // The PNG magic must not appear anywhere in the sealed file.
        XCTAssertNil(onDisk.range(of: Data([0x89, 0x50, 0x4E, 0x47])))
        // AES-GCM combined = 12-byte nonce + ciphertext + 16-byte tag.
        XCTAssertEqual(onDisk.count, onePixelPNG.count + 28)
    }

    func testDifferentKeyCannotReadAndCleansUp() async throws {
        let writer = makeCache(key: SymmetricKey(size: .bits256))
        try await writer.store(onePixelPNG, forPath: posterPath, size: .w342)

        let fileURL = directory.appendingPathComponent(
            ArtworkCache.fileName(forPath: posterPath, size: .w342))
        XCTAssertTrue(FileManager.default.fileExists(atPath: fileURL.path))

        // A cache with a DIFFERENT key must fail closed — and delete the
        // unreadable file so it can re-fetch (EncryptedCacheManager policy).
        let reader = makeCache(key: SymmetricKey(size: .bits256))
        let loaded = await reader.data(forPath: posterPath, size: .w342)
        XCTAssertNil(loaded)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fileURL.path))
    }

    // MARK: Cache keying

    func testSizeTiersAreDistinctEntries() async throws {
        let cache = makeCache()
        let w342Bytes = Data("w342-bytes".utf8)
        let originalBytes = Data("original-bytes".utf8)
        try await cache.store(w342Bytes, forPath: posterPath, size: .w342)
        try await cache.store(originalBytes, forPath: posterPath, size: .original)

        let w342Loaded = await cache.data(forPath: posterPath, size: .w342)
        let originalLoaded = await cache.data(forPath: posterPath, size: .original)
        XCTAssertEqual(w342Loaded, w342Bytes)
        XCTAssertEqual(originalLoaded, originalBytes)
        XCTAssertNotEqual(ArtworkCache.fileName(forPath: posterPath, size: .w342),
                          ArtworkCache.fileName(forPath: posterPath, size: .original))
    }

    // MARK: Fetch-through

    func testFetchThroughDownloadsOnceThenServesCache() async throws {
        let transport = CountingArtworkTransport(payload: onePixelPNG)
        let cache = makeCache()

        let first = try await cache.fetch(path: posterPath, size: .w780, transport: transport)
        XCTAssertEqual(first, onePixelPNG)
        XCTAssertEqual(transport.requestCount, 1)

        let second = try await cache.fetch(path: posterPath, size: .w780, transport: transport)
        XCTAssertEqual(second, onePixelPNG)
        XCTAssertEqual(transport.requestCount, 1, "Cached artwork must not re-download")
    }

    // MARK: Decode

    func testCGImageDecode() async throws {
        let cache = makeCache()
        try await cache.store(onePixelPNG, forPath: posterPath, size: .w342)
        let image = await cache.cgImage(forPath: posterPath, size: .w342)
        XCTAssertEqual(image?.width, 1)
        XCTAssertEqual(image?.height, 1)
    }

    // MARK: Maintenance

    func testRemoveAndPurge() async throws {
        let cache = makeCache()
        try await cache.store(onePixelPNG, forPath: posterPath, size: .w342)
        try await cache.store(onePixelPNG, forPath: "/other.jpg", size: .w342)

        let usage = await cache.diskUsage()
        XCTAssertGreaterThan(usage, 0)

        await cache.remove(forPath: posterPath, size: .w342)
        let removed = await cache.data(forPath: posterPath, size: .w342)
        XCTAssertNil(removed)
        let kept = await cache.data(forPath: "/other.jpg", size: .w342)
        XCTAssertNotNil(kept)

        await cache.purgeAll()
        let afterPurge = await cache.data(forPath: "/other.jpg", size: .w342)
        XCTAssertNil(afterPurge)
        let usageAfter = await cache.diskUsage()
        XCTAssertEqual(usageAfter, 0)
    }
}
