//
//  MediaIndexStoreGapTests.swift
//  EnterSpaceTests
//
//  Store behaviours the Media Index suite doesn't pin: source lifecycle,
//  album membership edits, panorama re-derivation and demotion, manifest merge
//  of albums + scene labels, scanner name/aspect hints, and error text.
//  Temp-dir stores with a fixed KEK, like MediaIndexTests.
//

import XCTest
@testable import EnterSpace

final class MediaIndexStoreGapTests: XCTestCase {

    private var dir: URL!
    private let kek: EncryptedSQLiteKEKSource = .stableWithLegacyFallback(stable: "mi-gap-test-kek", legacy: { [] })

    override func setUp() { dir = MediaFixtures.tempDir("mi-gap") }
    override func tearDown() { try? FileManager.default.removeItem(at: dir) }

    private func makeStore(_ name: String = "idx.sqlite") throws -> MediaIndexStore {
        try MediaIndexStore(at: dir.appendingPathComponent(name), kekSource: kek)
    }

    @discardableResult
    private func ingest(_ s: MediaIndexStore, _ path: String, kind: MediaIndexItem.Kind = .photo,
                        width: Int? = nil, height: Int? = nil, camera: String? = nil,
                        source: String = "src") async throws -> String {
        let id = MediaIndexStore.stableID(remote: "R", path: path)
        try await s.upsert([MediaIndexIngestRecord(
            item: MediaIndexItem(id: id, remote: "R", path: path, kind: kind, size: 10,
                                 captureDate: Date(timeIntervalSince1970: 1_700_000_000),
                                 width: width, height: height),
            sourceID: source, mtime: nil, camera: camera)], generation: 1)
        return id
    }

    // MARK: Sources

    func testSourceLifecycleIsIdempotentAndRemovalCascades() async throws {
        let s = try makeStore()
        let a = try await s.addSource(remote: "R", path: "Photos")
        let again = try await s.addSource(remote: "R", path: "Photos")
        XCTAssertEqual(a.id, again.id)
        _ = try await s.addSource(remote: "Q", path: "")
        let listed = try await s.sources()
        XCTAssertEqual(Set(listed.map(\.remote)), ["R", "Q"])
        XCTAssertEqual(listed.first { $0.remote == "R" }?.path, "Photos", "the sealed path decrypts back")
        let remoteName = try await s.sourceRemote(id: a.id)
        XCTAssertEqual(remoteName, "R")

        let id = try await ingest(s, "Photos/a.jpg", source: a.id)
        let albumID = try await s.ensureAlbum(title: "Trip", origin: .user)
        try await s.addToAlbum(albumID: albumID, itemIDs: [id])
        try await s.removeSource(id: a.id)
        let after = try await s.sources()
        XCTAssertEqual(after.map(\.remote), ["Q"])
        let gone = try await s.item(id: id)
        XCTAssertNil(gone, "items of a removed source go with it")
        let albums = try await s.albums()
        XCTAssertEqual(albums.first?.itemCount, 0, "membership rows are removed; the empty album remains")
        let unknown = try await s.sourceRemote(id: "nope")
        XCTAssertNil(unknown)
    }

    // MARK: Albums

    func testAlbumMembershipEditsAndDelete() async throws {
        let s = try makeStore()
        let a = try await ingest(s, "p/1.jpg"), b = try await ingest(s, "p/2.jpg"), c = try await ingest(s, "p/3.jpg")
        let album = try await s.ensureAlbum(title: "Holiday", origin: .user)
        let sameAgain = try await s.ensureAlbum(title: "Holiday", origin: .user)
        XCTAssertEqual(album, sameAgain, "ensureAlbum is idempotent per title+origin")
        let other = try await s.ensureAlbum(title: "Holiday", origin: .sidecar)
        XCTAssertNotEqual(album, other)

        try await s.addToAlbum(albumID: album, itemIDs: [])
        try await s.addToAlbum(albumID: album, itemIDs: [a, b, c])
        try await s.addToAlbum(albumID: album, itemIDs: [a])
        var members = try await s.items(inAlbum: album).map(\.id)
        XCTAssertEqual(Set(members), [a, b, c])
        let searchHit = try await s.items(inSection: "year:2023", filter: MediaFilter(searchText: "Holiday"))
        XCTAssertEqual(Set(searchHit.map(\.id)), [a, b, c], "album titles are searchable text")

        try await s.removeFromAlbum(albumID: album, itemIDs: [])
        try await s.removeFromAlbum(albumID: album, itemIDs: [b])
        members = try await s.items(inAlbum: album).map(\.id)
        XCTAssertEqual(Set(members), [a, c])

        try await s.deleteAlbum(id: album)
        let remaining = try await s.albums()
        XCTAssertEqual(remaining.map(\.id), [other])
        let still = try await s.item(id: a)
        XCTAssertNotNil(still, "deleting an album un-files, it never deletes media")
        let noHit = try await s.items(inSection: "year:2023", filter: MediaFilter(searchText: "Holiday"))
        XCTAssertTrue(noHit.isEmpty, "search text no longer carries the deleted album's title")
    }

    // MARK: Panorama reclassification

    func testReclassifyPanoramaPromotesAndRepairsFalsePositives() async throws {
        let s = try makeStore()
        let named = try await ingest(s, "Trip/IMG_pano_01.jpg")
        let wideCamera = try await ingest(s, "Trip/wide.jpg", width: 8000, height: 2000, camera: "iPhone")
        let widePNG = try await ingest(s, "Trip/wide.png", width: 8000, height: 2000, camera: "iPhone")
        let wideNoCam = try await ingest(s, "Trip/nocam.jpg", width: 8000, height: 2000)
        let normal = try await ingest(s, "Trip/normal.jpg", width: 4000, height: 3000, camera: "iPhone")
        let is360 = try await ingest(s, "Trip/insta360_pano.jpg")
        // A previous build mis-promoted a screenshot and a plain photo.
        let badShot = try await ingest(s, "Shots/Screenshot 1.png", kind: .panorama, width: 3440, height: 1440)
        let badPhoto = try await ingest(s, "Trip/plain.jpg", kind: .panorama, width: 4000, height: 3000)

        let changed = try await s.reclassifyPanorama()
        XCTAssertEqual(changed, 4, "two promotions + two demotions")
        func kind(_ id: String) async throws -> MediaIndexItem.Kind? { try await s.item(id: id)?.kind }
        let kinds = [
            try await kind(named), try await kind(wideCamera), try await kind(widePNG), try await kind(wideNoCam),
            try await kind(normal), try await kind(is360), try await kind(badShot), try await kind(badPhoto),
        ]
        XCTAssertEqual(kinds, [.panorama, .panorama, .photo, .photo, .photo, .photo, .screenshot, .photo])
        let second = try await s.reclassifyPanorama()
        XCTAssertEqual(second, 0, "idempotent")
    }

    // MARK: Manifest merge

    func testImportSliceMaterializesAlbumsAndSceneLabels() async throws {
        let s = try makeStore()
        let id = MediaIndexStore.stableID(remote: "R", path: "Photos/x.jpg")
        let item = RemoteCacheItem(
            id: id, remote: "R", path: "Photos/x.jpg", kind: "photo", size: 5, mtime: 100, captureTS: 1_700_000_000,
            width: 10, height: 10, duration: nil, latitude: nil, longitude: nil, camera: nil, favorite: true,
            phash: nil, contentHash: nil, exifDone: true, rating: 5,
            albums: [RemoteCacheAlbumRef(title: "Beach", origin: "sidecar"), RemoteCacheAlbumRef(title: "Mine", origin: "unknown-origin")],
            sceneLabels: [RemoteCacheSceneLabel(label: "beach", confidence: 0.8), RemoteCacheSceneLabel(label: "sky", confidence: nil)])
        let manifest = RemoteCacheManifest(schemaVersion: 2, sourceID: "src", generation: 4, publishedAt: Date(), items: [item])
        let merged = try await s.importSlice(manifest, sourceID: "src")
        XCTAssertEqual(merged, 1)
        let albums = try await s.albums()
        XCTAssertEqual(Set(albums.map(\.title)), ["Beach", "Mine"])
        XCTAssertEqual(albums.first { $0.title == "Mine" }?.origin, .user, "an unknown origin degrades to a user album")
        let back = try await s.exportSlice(sourceID: "src")
        let row = try XCTUnwrap(back.items.first)
        XCTAssertEqual(row.rating, 5)
        XCTAssertTrue(row.favorite)
        XCTAssertEqual(Set(row.sceneLabels.map(\.label)), ["beach", "sky"])
        XCTAssertEqual(Set(row.albums.map(\.title)), ["Beach", "Mine"])
        // Re-importing the same slice is a no-op on membership (additive-safe).
        _ = try await s.importSlice(manifest, sourceID: "src")
        let albumsAgain = try await s.albums()
        XCTAssertEqual(albumsAgain.map(\.itemCount).reduce(0, +), 2)
    }

    /// A peer's FULL slice counts as a scan for the auto-scan cooldown; a
    /// partial (negative-generation) one, an older one, and a future-dated one
    /// must not fake freshness.
    func testImportSliceCreditsPeerScanToCooldown() async throws {
        let s = try makeStore()
        let old = Date(timeIntervalSinceNow: -86_400)
        try await s.setScanState(sourceID: "src", generation: 1, lastScan: old, cursorJSON: nil)
        func slice(generation: Int64, publishedAt: Date) -> RemoteCacheManifest {
            RemoteCacheManifest(schemaVersion: 2, sourceID: "src", generation: generation,
                                publishedAt: publishedAt, items: [])
        }
        func lastScan() async throws -> Date? { try await s.scanState(sourceID: "src")?.lastScan }

        // Partial heartbeat: no credit.
        _ = try await s.importSlice(slice(generation: -5, publishedAt: Date()), sourceID: "src")
        let afterPartial = try await lastScan()
        XCTAssertEqual(afterPartial?.timeIntervalSince1970 ?? 0, old.timeIntervalSince1970, accuracy: 1)

        // Full slice newer than ours: credited.
        let recent = Date(timeIntervalSinceNow: -60)
        _ = try await s.importSlice(slice(generation: 2, publishedAt: recent), sourceID: "src")
        let afterFull = try await lastScan()
        XCTAssertEqual(afterFull?.timeIntervalSince1970 ?? 0, recent.timeIntervalSince1970, accuracy: 1)

        // Older full slice never moves it backwards.
        _ = try await s.importSlice(slice(generation: 3, publishedAt: old), sourceID: "src")
        let afterOlder = try await lastScan()
        XCTAssertEqual(afterOlder?.timeIntervalSince1970 ?? 0, recent.timeIntervalSince1970, accuracy: 1)

        // Future-dated (clock skew) is clamped to now.
        _ = try await s.importSlice(slice(generation: 4, publishedAt: Date(timeIntervalSinceNow: 86_400)), sourceID: "src")
        let afterFuture = try await lastScan()
        XCTAssertLessThanOrEqual(afterFuture ?? .distantFuture, Date().addingTimeInterval(5))
    }

    // MARK: Scanner hints (pure)

    func testNameAndAspectHints() {
        XCTAssertTrue(MediaIndexScanner.panoramaNameHint(path: "Trip/IMG_pano.jpg"))
        XCTAssertTrue(MediaIndexScanner.panoramaNameHint(path: "Panoramas/a.heic"))
        XCTAssertFalse(MediaIndexScanner.panoramaNameHint(path: "Trip/company.jpg"), "token-bounded: 'pano' inside a word is not a hint")
        XCTAssertFalse(MediaIndexScanner.panoramaNameHint(path: "Trip/insta360_pano.jpg"), "a 360 hint always wins")
        XCTAssertTrue(MediaIndexScanner.pano360NameHint(path: "x.insv"))
        XCTAssertTrue(MediaIndexScanner.pano360NameHint(path: "a/VR180_clip.jpg"))
        XCTAssertFalse(MediaIndexScanner.pano360NameHint(path: "a/360.jpg"), "bare 360 was dropped on purpose")
        XCTAssertTrue(MediaIndexScanner.isPanoramicAspect(width: 4000, height: 2000))
        XCTAssertTrue(MediaIndexScanner.isPanoramicAspect(width: 1000, height: 3000), "vertical panoramas count")
        XCTAssertFalse(MediaIndexScanner.isPanoramicAspect(width: 4000, height: 3000))
        XCTAssertFalse(MediaIndexScanner.isPanoramicAspect(width: nil, height: 10))
        XCTAssertFalse(MediaIndexScanner.isPanoramicAspect(width: 0, height: 10))
        XCTAssertTrue(MediaIndexScanner.aspectPanoramaEligible(path: "a.jpg", camera: "Canon"))
        XCTAssertFalse(MediaIndexScanner.aspectPanoramaEligible(path: "a.PNG", camera: "Canon"))
        XCTAssertFalse(MediaIndexScanner.aspectPanoramaEligible(path: "a.jpg", camera: "  "))
        XCTAssertFalse(MediaIndexScanner.aspectPanoramaEligible(path: "a.jpg", camera: nil))
    }

    func testDeepPatchRoutesByContainer() {
        // Garbage bytes parse to nothing but must not crash for either container kind.
        let junk = Data(repeating: 0xAB, count: 64)
        XCTAssertTrue(MediaIndexScanner.deepPatch(for: .video, data: junk, path: "a.mp4").isEmpty)
        XCTAssertTrue(MediaIndexScanner.deepPatch(for: .photo, data: junk, path: "a.jpg").isEmpty)
        XCTAssertTrue(MediaIndexScanner.deepPatch(for: .pano360, data: junk, path: "a.insv").isEmpty)
    }

    func testErrorDescriptions() {
        XCTAssertTrue(MediaIndexError.statementFailed("boom").errorDescription!.contains("boom"))
        XCTAssertNotNil(MediaIndexError.encryptFailed.errorDescription)
        XCTAssertFalse(MediaIndexError.keyUnavailable.errorDescription!.isEmpty)
    }
}
