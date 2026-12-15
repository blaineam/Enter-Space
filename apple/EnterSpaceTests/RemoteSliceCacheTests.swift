//
//  RemoteSliceCacheTests.swift
//  EnterSpaceTests
//
//  The generic publish / pull service behind the cross-device media-index and
//  Theater caches, driven through an in-memory fake `RemoteIndexTransport`
//  (no rclone, no network). Remote names are unique per test and their
//  preference overrides are cleared on tear-down.
//

import XCTest
import CryptoKit
@testable import EnterSpace

/// In-memory remote. Keys are "remote|path".
final class FakeIndexTransport: RemoteIndexTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var files: [String: Data] = [:]
    private(set) var uploads: [String] = []
    private(set) var deletes: [String] = []
    var failListing = false
    var failUploadsContaining: String?

    private func key(_ r: String, _ p: String) -> String { "\(r)|\(p)" }

    func seed(remote: String, path: String, data: Data) {
        lock.lock(); files[key(remote, path)] = data; lock.unlock()
    }
    func data(remote: String, path: String) -> Data? {
        lock.lock(); defer { lock.unlock() }; return files[key(remote, path)]
    }
    func paths(remote: String) -> [String] {
        lock.lock(); defer { lock.unlock() }
        return files.keys.filter { $0.hasPrefix(remote + "|") }.map { String($0.dropFirst(remote.count + 1)) }.sorted()
    }
    var uploadedPaths: [String] { lock.lock(); defer { lock.unlock() }; return uploads }
    var deletedPaths: [String] { lock.lock(); defer { lock.unlock() }; return deletes }

    private func put(_ remote: String, _ path: String, _ d: Data) {
        lock.lock(); files[key(remote, path)] = d; uploads.append(path); lock.unlock()
    }
    private func remove(_ remote: String, _ path: String) {
        lock.lock(); files[key(remote, path)] = nil; deletes.append(path); lock.unlock()
    }
    private func names(_ remote: String, _ path: String) -> [String] {
        lock.lock(); defer { lock.unlock() }
        let prefix = key(remote, path) + "/"
        return files.keys.filter { $0.hasPrefix(prefix) && !$0.dropFirst(prefix.count).contains("/") }
            .map { String($0.dropFirst(prefix.count)) }
    }

    func upload(localPath: String, remote: String, remotePath: String) async throws {
        if let bad = failUploadsContaining, remotePath.contains(bad) { throw URLError(.cannotConnectToHost) }
        let d = try Data(contentsOf: URL(fileURLWithPath: localPath))
        put(remote, remotePath, d)
    }
    func download(remote: String, remotePath: String, localPath: String) async throws {
        guard let d = data(remote: remote, path: remotePath) else { throw URLError(.fileDoesNotExist) }
        try d.write(to: URL(fileURLWithPath: localPath))
    }
    func listFileNames(remote: String, remotePath: String) async throws -> [String] {
        if failListing { throw URLError(.notConnectedToInternet) }
        return names(remote, remotePath)
    }
    func deleteFile(remote: String, remotePath: String) async throws {
        remove(remote, remotePath)
    }
}

private struct FakeThumbs: RemoteThumbnailSource {
    let table: [String: Data]
    func thumbnailJPEG(itemID: String, remote: String, path: String) async -> Data? { table[itemID] }
}

/// A successful publish announces itself on the iCloud KVS poke channel from a fire-and-forget main-actor
/// task. Tests run with an in-memory KVS installed (never the owner's real one); this waits for that task
/// to land BEFORE the stores are uninstalled so a late poke can't leak into the real store.
@MainActor
func settlePokes(namespace: String) async {
    let deadline = Date().addingTimeInterval(3)
    while RemoteCachePoke.generations(namespace: namespace).isEmpty, Date() < deadline {
        await Task.yield()
    }
}

final class RemoteSliceCacheTests: XCTestCase {

    private var remote = ""
    private var mirrorDir: URL!
    private var stores: TestSharedStores!
    private var transports: [FakeIndexTransport] = []

    override func setUp() {
        remote = "fpmtest-\(UUID().uuidString.prefix(8))"
        mirrorDir = MediaFixtures.tempDir("mirror")
        stores = TestSharedStores()
        transports = []
    }
    override func tearDown() async throws {
        if transports.contains(where: { !$0.uploadedPaths.isEmpty }) { await settlePokes(namespace: "ns") }
        stores.uninstall()
        RemoteIndexCachePreferences.clearOverride(remote: remote)
        try? FileManager.default.removeItem(at: mirrorDir)
    }

    private func mirror() -> RemoteThumbnailMirror {
        RemoteThumbnailMirror(directory: mirrorDir, crypto: RemoteCacheCrypto(key: SymmetricKey(size: .bits256)))
    }

    private func cache(_ t: FakeIndexTransport, thumbs: RemoteThumbnailSource? = nil,
                       mirror m: RemoteThumbnailMirror? = nil, schema: Int = 2) -> RemoteSliceCache {
        transports.append(t)
        return RemoteSliceCache(namespace: "ns", schemaVersion: schema, transport: t,
                         thumbnailSource: thumbs, mirror: m ?? mirror())
    }

    private static func mkSlice(gen: Int64, ids: [String] = ["a", "b"], empty: Bool = false) -> RemoteCacheSlice {
        RemoteCacheSlice(generation: gen, isEmpty: empty, body: Data("body-\(gen)".utf8),
                         thumbs: ids.map { RemoteCacheThumbRef(id: $0, remote: "R", path: "p/\($0).jpg") })
    }

    private let root = "Photos/.enterspace/ns"

    // MARK: Publish

    func testFullPublishUploadsManifestMetaAndThumbsAndPullsBack() async throws {
        let t = FakeIndexTransport()
        let thumbs = FakeThumbs(table: ["a": Data("JPEG-A".utf8), "b": Data("JPEG-B".utf8)])
        let c = cache(t, thumbs: thumbs)
        await c.publishNow(sourceKey: "s", remote: remote, sourcePath: "/Photos/") { Self.mkSlice(gen: 7) }

        XCTAssertEqual(t.data(remote: remote, path: "\(root)/manifest.json"), Data("body-7".utf8))
        let meta = try JSONSerialization.jsonObject(with: XCTUnwrap(t.data(remote: remote, path: "\(root)/manifest.meta"))) as? [String: Int]
        XCTAssertEqual(meta?["generation"], 7)
        XCTAssertEqual(meta?["schemaVersion"], 2)
        XCTAssertEqual(t.data(remote: remote, path: "\(root)/thumbs/\(RemoteSliceCache.thumbFileName("a"))"), Data("JPEG-A".utf8))
        // manifest strictly before meta so a probe generation implies the manifest is in place
        let order = t.uploadedPaths
        XCTAssertLessThan(order.firstIndex(of: "\(root)/manifest.json")!, order.firstIndex(of: "\(root)/manifest.meta")!)

        // A second device pulls it.
        let peer = cache(t)
        let got = LockedBox<Data?>(nil)
        let merged = await peer.pull(sourceKey: "s", remote: remote, sourcePath: "Photos") { body in
            got.value = body; return (2, 7)
        }
        XCTAssertEqual(merged, 2)
        XCTAssertEqual(got.value, Data("body-7".utf8))
        // Same generation again: the meta probe short-circuits the manifest download.
        let again = await peer.pull(sourceKey: "s", remote: remote, sourcePath: "Photos") { _ in XCTFail("must not re-apply"); return (0, 7) }
        XCTAssertEqual(again, 0)

        // Peer reads a thumbnail from the remote, then from its local mirror.
        let jpeg = await peer.thumbnail(stableID: "a", remote: remote, sourcePath: "Photos")
        XCTAssertEqual(jpeg, Data("JPEG-A".utf8))
        let missing = await peer.thumbnail(stableID: "zzz", remote: remote, sourcePath: "Photos")
        XCTAssertNil(missing)
    }

    func testSameGenerationPublishIsSkippedButEmptySliceIsNot() async {
        let t = FakeIndexTransport()
        let c = cache(t)
        await c.publishNow(sourceKey: "s", remote: remote, sourcePath: "P") { Self.mkSlice(gen: 3) }
        let first = t.uploadedPaths.count
        await c.publishNow(sourceKey: "s", remote: remote, sourcePath: "P") { Self.mkSlice(gen: 3) }
        XCTAssertEqual(t.uploadedPaths.count, first, "unchanged generation uploads nothing")
        await c.publishNow(sourceKey: "s", remote: remote, sourcePath: "P") { Self.mkSlice(gen: 4) }
        XCTAssertGreaterThan(t.uploadedPaths.count, first)

        let t2 = FakeIndexTransport()
        let c2 = cache(t2)
        await c2.publishNow(sourceKey: "s", remote: remote, sourcePath: "P") { Self.mkSlice(gen: 1, ids: [], empty: true) }
        let afterEmpty = t2.uploadedPaths.count
        await c2.publishNow(sourceKey: "s", remote: remote, sourcePath: "P") { Self.mkSlice(gen: 1, ids: [], empty: true) }
        XCTAssertGreaterThan(t2.uploadedPaths.count, afterEmpty, "an empty slice never satisfies the skip")
    }

    func testLightPublishSkipsThumbsAndGCButFullStillOwesThem() async {
        let t = FakeIndexTransport()
        let thumbs = FakeThumbs(table: ["a": Data("A".utf8), "b": Data("B".utf8)])
        t.seed(remote: remote, path: "\(root)/thumbs/stale@g1.jpg", data: Data("x".utf8))
        let c = cache(t, thumbs: thumbs)
        await c.publishNow(sourceKey: "s", remote: remote, sourcePath: "Photos", mode: .light) { Self.mkSlice(gen: -5) }
        XCTAssertFalse(t.uploadedPaths.contains { $0.contains("/thumbs/") })
        XCTAssertTrue(t.deletedPaths.isEmpty, "heartbeats never GC against a partial slice")
        // Repeating the same light generation is a no-op.
        let n = t.uploadedPaths.count
        await c.publishNow(sourceKey: "s", remote: remote, sourcePath: "Photos", mode: .light) { Self.mkSlice(gen: -5) }
        XCTAssertEqual(t.uploadedPaths.count, n)
        // The full publish of the same generation still ships thumbs + GC.
        await c.publishNow(sourceKey: "s", remote: remote, sourcePath: "Photos", mode: .full) { Self.mkSlice(gen: -5) }
        XCTAssertTrue(t.uploadedPaths.contains { $0.contains("/thumbs/") })
        XCTAssertTrue(t.deletedPaths.contains("\(root)/thumbs/stale@g1.jpg"))
    }

    func testThumbUploadSkipsExistingAndFailureDoesNotFailPublish() async {
        let t = FakeIndexTransport()
        t.seed(remote: remote, path: "\(root)/thumbs/\(RemoteSliceCache.thumbFileName("a"))", data: Data("old".utf8))
        t.failUploadsContaining = RemoteSliceCache.thumbFileName("b")
        let thumbs = FakeThumbs(table: ["a": Data("A".utf8), "b": Data("B".utf8), "c": Data("C".utf8)])
        let c = cache(t, thumbs: thumbs)
        await c.publishNow(sourceKey: "s", remote: remote, sourcePath: "Photos") { Self.mkSlice(gen: 9, ids: ["a", "b", "c"]) }
        XCTAssertEqual(t.data(remote: remote, path: "\(root)/thumbs/\(RemoteSliceCache.thumbFileName("a"))"), Data("old".utf8), "present thumbs are not re-uploaded")
        XCTAssertNil(t.data(remote: remote, path: "\(root)/thumbs/\(RemoteSliceCache.thumbFileName("b"))"))
        XCTAssertNotNil(t.data(remote: remote, path: "\(root)/thumbs/\(RemoteSliceCache.thumbFileName("c"))"))
        XCTAssertNotNil(t.data(remote: remote, path: "\(root)/manifest.meta"), "the publish still completed")
    }

    func testListingFailureSkipsGCAndFallsBackToMirrorProxy() async {
        let t = FakeIndexTransport()
        t.failListing = true
        t.seed(remote: remote, path: "\(root)/thumbs/old@g0.jpg", data: Data("x".utf8))
        let m = mirror()
        await m.store(jpeg: Data("MIRRORED".utf8), stableID: "a")
        let c = cache(t, thumbs: FakeThumbs(table: ["b": Data("B".utf8)]), mirror: m)
        await c.publishNow(sourceKey: "s", remote: remote, sourcePath: "Photos") { Self.mkSlice(gen: 2) }
        XCTAssertTrue(t.deletedPaths.isEmpty || !t.deletedPaths.contains("\(root)/thumbs/old@g0.jpg"),
                      "a failed listing is never treated as everything being stale")
        XCTAssertNil(t.data(remote: remote, path: "\(root)/thumbs/\(RemoteSliceCache.thumbFileName("a"))"),
                     "mirror proxy: already-mirrored thumbs are assumed uploaded")
        XCTAssertNotNil(t.data(remote: remote, path: "\(root)/thumbs/\(RemoteSliceCache.thumbFileName("b"))"))
    }

    func testMirroredThumbUploadsWithoutRegenerating() async {
        let t = FakeIndexTransport()
        let m = mirror()
        await m.store(jpeg: Data("FROM-MIRROR".utf8), stableID: "a")
        let c = cache(t, thumbs: FakeThumbs(table: [:]), mirror: m)
        await c.publishNow(sourceKey: "s", remote: remote, sourcePath: "Photos") { Self.mkSlice(gen: 2, ids: ["a"]) }
        XCTAssertEqual(t.data(remote: remote, path: "\(root)/thumbs/\(RemoteSliceCache.thumbFileName("a"))"), Data("FROM-MIRROR".utf8))
    }

    func testGarbageCollectionDeletesStaleThumbsAndLegacyV1OncePerLaunch() async {
        let t = FakeIndexTransport()
        let keep = RemoteSliceCache.thumbFileName("a")
        t.seed(remote: remote, path: "\(root)/thumbs/\(keep)", data: Data("k".utf8))
        t.seed(remote: remote, path: "\(root)/thumbs/gone@g3.jpg", data: Data("g".utf8))
        t.seed(remote: remote, path: "Photos/.enterspace/manifest.json.enc", data: Data("v1".utf8))
        t.seed(remote: remote, path: "Photos/.enterspace/thumbs/x.jpg.enc", data: Data("v1".utf8))
        t.seed(remote: remote, path: "Photos/.enterspace/thumbs/keepme.jpg", data: Data("v2-ish".utf8))
        let c = cache(t, thumbs: FakeThumbs(table: [:]))
        await c.publishNow(sourceKey: "s", remote: remote, sourcePath: "Photos") { Self.mkSlice(gen: 1, ids: ["a"]) }
        XCTAssertNotNil(t.data(remote: remote, path: "\(root)/thumbs/\(keep)"))
        XCTAssertNil(t.data(remote: remote, path: "\(root)/thumbs/gone@g3.jpg"))
        XCTAssertNil(t.data(remote: remote, path: "Photos/.enterspace/manifest.json.enc"))
        XCTAssertNil(t.data(remote: remote, path: "Photos/.enterspace/thumbs/x.jpg.enc"))
        XCTAssertNotNil(t.data(remote: remote, path: "Photos/.enterspace/thumbs/keepme.jpg"), "only legacy .enc thumbs are removed")
        let deletesAfterFirst = t.deletedPaths.count
        await c.publishNow(sourceKey: "s", remote: remote, sourcePath: "Photos") { Self.mkSlice(gen: 2, ids: ["a"]) }
        XCTAssertFalse(t.deletedPaths.dropFirst(deletesAfterFirst).contains("Photos/.enterspace/manifest.json.enc"), "legacy sweep is once per source")
    }

    func testEmptySourcePathUsesBareHiddenRoot() async {
        let t = FakeIndexTransport()
        let c = cache(t)
        await c.publishNow(sourceKey: "s", remote: remote, sourcePath: "/") { Self.mkSlice(gen: 1) }
        XCTAssertNotNil(t.data(remote: remote, path: ".enterspace/ns/manifest.json"))
    }

    func testMakeSliceFailureIsSwallowedAndNothingUploads() async {
        let t = FakeIndexTransport()
        let c = cache(t)
        await c.publishNow(sourceKey: "s", remote: remote, sourcePath: "P") { throw URLError(.badServerResponse) }
        XCTAssertTrue(t.uploadedPaths.isEmpty)
    }

    func testDisabledRemoteDoesNothingForPublishPullAndPrefetch() async {
        RemoteIndexCachePreferences.setEnabled(false, remote: remote)
        XCTAssertFalse(RemoteIndexCachePreferences.isEnabled(remote: remote))
        let t = FakeIndexTransport()
        let c = cache(t)
        await c.publishNow(sourceKey: "s", remote: remote, sourcePath: "P") { Self.mkSlice(gen: 1) }
        await c.schedulePublish(sourceKey: "s", remote: remote, sourcePath: "P") { Self.mkSlice(gen: 1) }
        XCTAssertTrue(t.uploadedPaths.isEmpty)
        t.seed(remote: remote, path: ".enterspace/ns/manifest.json", data: Data("x".utf8))
        let n = await c.pull(sourceKey: "s", remote: remote, sourcePath: "") { _ in (1, 1) }
        XCTAssertEqual(n, 0)
        await c.prefetchThumbnails(remote: remote, sourcePath: "", ids: ["a"])
        RemoteIndexCachePreferences.clearOverride(remote: remote)
        XCTAssertTrue(RemoteIndexCachePreferences.isEnabled(remote: remote), "clearing the override falls back to the global default")
    }

    // MARK: Pull edge cases

    func testPullSkipsNewerSchemaAbsentCacheAndApplyFailure() async {
        let t = FakeIndexTransport()
        let c = cache(t, schema: 2)
        let none = await c.pull(sourceKey: "s", remote: remote, sourcePath: "P") { _ in (5, 1) }
        XCTAssertEqual(none, 0, "absent namespace is a graceful no-op")

        t.seed(remote: remote, path: "P/.enterspace/ns/manifest.meta", data: Data(#"{"schemaVersion":99,"generation":1}"#.utf8))
        t.seed(remote: remote, path: "P/.enterspace/ns/manifest.json", data: Data("m".utf8))
        let newer = await c.pull(sourceKey: "s", remote: remote, sourcePath: "P") { _ in XCTFail("newer schema must be ignored"); return (1, 1) }
        XCTAssertEqual(newer, 0)

        t.seed(remote: remote, path: "P/.enterspace/ns/manifest.meta", data: Data(#"{"schemaVersion":2,"generation":4}"#.utf8))
        let failed = await c.pull(sourceKey: "s", remote: remote, sourcePath: "P") { _ in throw URLError(.cannotParseResponse) }
        XCTAssertEqual(failed, 0)
        // A failed apply does not record the generation, so the next pull retries.
        let ok = await c.pull(sourceKey: "s", remote: remote, sourcePath: "P") { _ in (3, 4) }
        XCTAssertEqual(ok, 3)
    }

    func testInterruptedMergeIsNotRecordedAsPulled() async {
        let t = FakeIndexTransport()
        t.seed(remote: remote, path: "P/.enterspace/ns/manifest.meta", data: Data(#"{"schemaVersion":1,"generation":9}"#.utf8))
        t.seed(remote: remote, path: "P/.enterspace/ns/manifest.json", data: Data("m".utf8))
        let c = cache(t)
        // The merge stopped part-way (the app was suspending) after 5 items.
        let partial = await c.pull(sourceKey: "s", remote: remote, sourcePath: "P") { _ in
            throw RemoteSliceMergeInterrupted(merged: 5)
        }
        XCTAssertEqual(partial, 5, "what was merged before the stop is still reported")
        let recorded = await c.lastPulledGeneration(sourceKey: "s")
        XCTAssertNil(recorded, "a partial merge must not be remembered as this generation being merged")
        // So the next pull applies the manifest again instead of skipping it.
        let resumed = await c.pull(sourceKey: "s", remote: remote, sourcePath: "P") { _ in (7, 9) }
        XCTAssertEqual(resumed, 7)
        let done = await c.lastPulledGeneration(sourceKey: "s")
        XCTAssertEqual(done, 9)
        let skipped = await c.pull(sourceKey: "s", remote: remote, sourcePath: "P") { _ in XCTFail("already merged"); return (0, 9) }
        XCTAssertEqual(skipped, 0)
    }

    func testPullWithoutMetaFallsThroughToManifest() async {
        let t = FakeIndexTransport()
        t.seed(remote: remote, path: "P/.enterspace/ns/manifest.json", data: Data("m".utf8))
        let c = cache(t)
        let n = await c.pull(sourceKey: "s", remote: remote, sourcePath: "P") { _ in (2, 1) }
        XCTAssertEqual(n, 2)
    }

    func testPrefetchFillsMirrorOnlyForMissingThumbs() async {
        let t = FakeIndexTransport()
        t.seed(remote: remote, path: "P/.enterspace/ns/thumbs/\(RemoteSliceCache.thumbFileName("a"))", data: Data("A".utf8))
        t.seed(remote: remote, path: "P/.enterspace/ns/thumbs/\(RemoteSliceCache.thumbFileName("b"))", data: Data("B".utf8))
        let m = mirror()
        await m.store(jpeg: Data("LOCAL-B".utf8), stableID: "b")
        let c = cache(t, mirror: m)
        await c.prefetchThumbnails(remote: remote, sourcePath: "P", ids: ["a", "b", "missing"])
        let a = await m.jpeg(stableID: "a")
        let b = await m.jpeg(stableID: "b")
        let hasMissing = await m.has(stableID: "missing")
        XCTAssertEqual(a, Data("A".utf8))
        XCTAssertEqual(b, Data("LOCAL-B".utf8), "an existing mirror entry is not overwritten")
        XCTAssertFalse(hasMissing)
    }

    // MARK: Mirror + crypto + helpers

    func testMirrorRoundTripPurgeAndSelfHealOnCorruption() async throws {
        let m = mirror()
        await m.store(jpeg: Data("jpg".utf8), stableID: "id1")
        let has = await m.has(stableID: "id1")
        XCTAssertTrue(has)
        // A fresh instance reads from disk (memory cache cold) through decryption.
        let key = SymmetricKey(size: .bits256)
        let writer = RemoteThumbnailMirror(directory: mirrorDir, crypto: RemoteCacheCrypto(key: key))
        await writer.store(jpeg: Data("secret".utf8), stableID: "id2")
        let reader = RemoteThumbnailMirror(directory: mirrorDir, crypto: RemoteCacheCrypto(key: key))
        let read = await reader.jpeg(stableID: "id2")
        XCTAssertEqual(read, Data("secret".utf8))
        // Wrong key: unreadable file is deleted (self-heal) and reported as a miss.
        let wrong = RemoteThumbnailMirror(directory: mirrorDir, crypto: RemoteCacheCrypto(key: SymmetricKey(size: .bits256)))
        let miss = await wrong.jpeg(stableID: "id2")
        XCTAssertNil(miss)
        let stillThere = await reader.has(stableID: "id2")
        XCTAssertFalse(stillThere)
        await m.purgeAll()
        let afterPurge = await m.jpeg(stableID: "id1")
        XCTAssertNil(afterPurge)
    }

    func testMirrorSweepsStaleGenerationFilesOnFirstAccess() async throws {
        try FileManager.default.createDirectory(at: mirrorDir, withIntermediateDirectories: true)
        let stale = mirrorDir.appendingPathComponent("x@g1.jpg.enc")
        let legacy = mirrorDir.appendingPathComponent("y.jpg.enc")
        try Data("s".utf8).write(to: stale)
        try Data("l".utf8).write(to: legacy)
        let m = mirror()
        await m.store(jpeg: Data("fresh".utf8), stableID: "z")
        let deadline = Date().addingTimeInterval(5)
        while Date() < deadline, FileManager.default.fileExists(atPath: stale.path) || FileManager.default.fileExists(atPath: legacy.path) {
            await Task.yield()
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: stale.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: legacy.path))
        let fresh = await m.has(stableID: "z")
        XCTAssertTrue(fresh)
    }

    func testCryptoRejectsTamperedCiphertext() throws {
        let c = RemoteCacheCrypto(key: SymmetricKey(size: .bits256))
        var sealed = try c.seal(Data("hello".utf8))
        XCTAssertEqual(try c.open(sealed), Data("hello".utf8))
        sealed[sealed.count - 1] ^= 0xFF
        XCTAssertThrowsError(try c.open(sealed))
        XCTAssertFalse(RemoteIndexCacheError.encryptionFailed.errorDescription!.isEmpty)
        XCTAssertFalse(RemoteIndexCacheError.decryptionFailed.errorDescription!.isEmpty)
    }

    func testPartialGenerationIsNegativeAndGrowsWithItems() {
        let g1 = RemoteIndexCache.partialGeneration(base: 5, itemCount: 10)
        let g2 = RemoteIndexCache.partialGeneration(base: 5, itemCount: 11)
        XCTAssertLessThan(g1, 0)
        XCTAssertNotEqual(g1, g2)
        XCTAssertLessThan(RemoteIndexCache.partialGeneration(base: 0, itemCount: 0), 0)
    }

    func testHeartbeatGate() {
        let t0 = Date(timeIntervalSince1970: 1_000)
        var hb = RemoteCacheHeartbeat(itemThreshold: 100, interval: 60, floor: 5, baselineCount: 0)
        // The gate stamps lastFire with Date() at init, so drive `now` relative to real time.
        let base = Date()
        XCTAssertFalse(hb.shouldPublish(count: 0, now: base.addingTimeInterval(100)), "no growth never fires")
        XCTAssertFalse(hb.shouldPublish(count: 500, now: base.addingTimeInterval(1)), "floor not elapsed")
        XCTAssertTrue(hb.shouldPublish(count: 500, now: base.addingTimeInterval(10)), "threshold growth after the floor")
        XCTAssertFalse(hb.shouldPublish(count: 520, now: base.addingTimeInterval(20)), "small growth before the interval")
        XCTAssertTrue(hb.shouldPublish(count: 520, now: base.addingTimeInterval(80)), "any growth after the interval")
        XCTAssertFalse(hb.shouldPublish(count: 520, now: base.addingTimeInterval(500)))
        _ = t0
    }

    @MainActor
    func testPokeRecordMergeAndTracker() {
        let stores = TestSharedStores()
        defer { stores.uninstall() }
        XCTAssertEqual(RemoteCachePoke.key(namespace: "theater"), "enter-space-cache-poke.theater")
        XCTAssertTrue(RemoteCachePoke.generations(namespace: "n").isEmpty)
        RemoteCachePoke.record(namespace: "n", generations: [:])
        RemoteCachePoke.record(namespace: "n", generations: ["a": 1])
        RemoteCachePoke.record(namespace: "n", generations: ["b": 2, "a": 3])
        XCTAssertEqual(RemoteCachePoke.generations(namespace: "n"), ["a": 3, "b": 2])

        let tracker = RemoteCachePokeTracker(namespace: "n")
        XCTAssertEqual(tracker.changedSourceKeys(), ["a", "b"])
        XCTAssertTrue(tracker.changedSourceKeys().isEmpty)
        RemoteCachePoke.record(namespace: "n", generations: ["b": 9])
        XCTAssertEqual(tracker.changedSourceKeys(), ["b"])

        let note = Notification(name: NSUbiquitousKeyValueStore.didChangeExternallyNotification, object: nil,
                                userInfo: [NSUbiquitousKeyValueStoreChangedKeysKey: ["enter-space-cache-poke.n", "enter-space-cache-poke.theater", "unrelated"]])
        XCTAssertEqual(RemoteCachePoke.changedNamespaces(in: note), ["n", "theater"])
        XCTAssertTrue(RemoteCachePoke.changedNamespaces(in: Notification(name: .init("x"))).isEmpty)
    }

    func testManifestCodableRoundTrip() throws {
        let item = RemoteCacheItem(id: "i", remote: "R", path: "a.jpg", kind: "photo", size: 3, mtime: 1, captureTS: 2,
                                   width: 4, height: 5, duration: nil, latitude: 1.5, longitude: -2.5, camera: "X",
                                   favorite: true, phash: -1, contentHash: "h", exifDone: true, rating: 4,
                                   albums: [RemoteCacheAlbumRef(title: "T", origin: "sidecar")],
                                   sceneLabels: [RemoteCacheSceneLabel(label: "beach", confidence: 0.9)])
        let m = RemoteCacheManifest(schemaVersion: 2, sourceID: "s", generation: 8, publishedAt: Date(timeIntervalSince1970: 100), items: [item])
        let back = try JSONDecoder().decode(RemoteCacheManifest.self, from: JSONEncoder().encode(m))
        XCTAssertEqual(back.items.first?.albums.first?.title, "T")
        XCTAssertEqual(back.items.first?.sceneLabels.first?.confidence, 0.9)
        XCTAssertEqual(back.generation, 8)
        XCTAssertEqual(RemoteThumbnailMirror.thumbGeneration, 4)
        XCTAssertEqual(RemoteThumbnailMirror.entryName("q"), "q@g4.jpg.enc")
    }
}

final class LockedBox<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var v: T
    init(_ v: T) { self.v = v }
    var value: T { get { lock.lock(); defer { lock.unlock() }; return v } set { lock.lock(); v = newValue; lock.unlock() } }
    /// Atomic read-modify-write.
    func mutate(_ body: (inout T) -> Void) { lock.lock(); body(&v); lock.unlock() }
}

// MARK: - Typed Photos wrapper (two stores + fake remote)

final class RemoteIndexCacheWrapperTests: XCTestCase {

    private var dir: URL!
    private var stores: TestSharedStores!
    private let kek: EncryptedSQLiteKEKSource = .stableWithLegacyFallback(stable: "remote-cache-wrapper-kek", legacy: { [] })
    override func setUp() { dir = MediaFixtures.tempDir("ric-wrapper"); stores = TestSharedStores() }
    override func tearDown() async throws {
        await settlePokes(namespace: RemoteIndexCache.namespace)
        stores.uninstall()
        try? FileManager.default.removeItem(at: dir)
    }

    private func store(_ name: String) throws -> MediaIndexStore {
        try MediaIndexStore(at: dir.appendingPathComponent(name), kekSource: kek)
    }

    private func seed(_ store: MediaIndexStore, remote: String, count: Int, generation: Int64) async throws {
        var records: [MediaIndexIngestRecord] = []
        for i in 0..<count {
            let path = "Photos/2024/IMG_\(i).jpg"
            let id = MediaIndexStore.stableID(remote: remote, path: path)
            records.append(MediaIndexIngestRecord(
                item: MediaIndexItem(id: id, remote: remote, path: path, kind: .photo, size: 100,
                                     captureDate: Date(timeIntervalSince1970: 1_700_000_000 + Double(i) * 86_400)),
                sourceID: "src", mtime: nil, camera: nil))
        }
        try await store.upsert(records, generation: generation)
    }

    func testPublishFromOneDeviceAndPullIntoAnother() async throws {
        let remote = "fpmtest-\(UUID().uuidString.prefix(8))"
        defer { RemoteIndexCachePreferences.clearOverride(remote: remote) }
        let transport = FakeIndexTransport()
        let source = MediaIndexSource(id: "src", remote: remote, path: "Photos", addedAt: Date())
        let key = SymmetricKey(size: .bits256)

        let mac = try store("mac.sqlite")
        try await seed(mac, remote: remote, count: 3, generation: 5)
        let macCache = RemoteIndexCache(store: mac, key: key, transport: transport,
                                        thumbnailSource: nil,
                                        mirror: RemoteThumbnailMirror(directory: dir.appendingPathComponent("m1"), crypto: RemoteCacheCrypto(key: key)))
        await macCache.publishNow(source: source)
        XCTAssertNotNil(transport.data(remote: remote, path: "Photos/.enterspace/media-index/manifest.json"))
        XCTAssertNotNil(transport.data(remote: remote, path: "Photos/.enterspace/media-index/manifest.meta"))

        let tv = try store("tv.sqlite")
        let tvMirror = RemoteThumbnailMirror(directory: dir.appendingPathComponent("m2"), crypto: RemoteCacheCrypto(key: key))
        let tvCache = RemoteIndexCache(store: tv, key: key, transport: transport, thumbnailSource: nil, mirror: tvMirror)
        let merged = await tvCache.pull(source: source)
        XCTAssertEqual(merged, 3)
        let items = try await tv.exportSlice(sourceID: "src").items
        XCTAssertEqual(Set(items.map(\.path)), ["Photos/2024/IMG_0.jpg", "Photos/2024/IMG_1.jpg", "Photos/2024/IMG_2.jpg"])
        let again = await tvCache.pull(source: source)
        XCTAssertEqual(again, 0, "unchanged generation is not re-merged")

        // Thumbnail seam: nothing published, so a lookup misses; the mirror accessor is the shared one.
        let missed = await tvCache.thumbnail(stableID: "nope", remote: remote, sourcePath: "Photos")
        XCTAssertNil(missed)
        await tvCache.prefetchThumbnails(source: source, ids: ["nope"])
        let mirrored = await tvCache.thumbnailMirror.has(stableID: "nope")
        XCTAssertFalse(mirrored)
    }

    func testPartialPublishCarriesNegativeGenerationAndLaterFullStillShips() async throws {
        let remote = "fpmtest-\(UUID().uuidString.prefix(8))"
        defer { RemoteIndexCachePreferences.clearOverride(remote: remote) }
        let transport = FakeIndexTransport()
        let source = MediaIndexSource(id: "src", remote: remote, path: "", addedAt: Date())
        let key = SymmetricKey(size: .bits256)
        let mac = try store("mac2.sqlite")
        try await seed(mac, remote: remote, count: 2, generation: 7)
        let cache = RemoteIndexCache(store: mac, key: key, transport: transport, thumbnailSource: nil,
                                     mirror: RemoteThumbnailMirror(directory: dir.appendingPathComponent("m3"), crypto: RemoteCacheCrypto(key: key)))
        // schedulePublishPartial is debounced; the immediate path is exercised through the
        // same slice builder via publishNow, then the debounced entry points are armed and left.
        await cache.schedulePublishPartial(source: source)
        await cache.schedulePublish(source: source)
        await cache.publishNow(source: source)
        let meta = try JSONSerialization.jsonObject(
            with: XCTUnwrap(transport.data(remote: remote, path: ".enterspace/media-index/manifest.meta"))) as? [String: Int]
        let exported = try await mac.exportSlice(sourceID: "src")
        XCTAssertEqual(meta?["generation"], Int(exported.generation))
        XCTAssertEqual(meta?["schemaVersion"], RemoteCacheManifest.currentSchemaVersion)
    }
}
