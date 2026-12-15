//
//  PhotosAdapterTests.swift
//  EnterSpaceTests
//
//  Photos Library glue: the data source over a real (temp) Media Index store,
//  the user-state overlay, and the kind / zoom / section / filter helpers the
//  grid and viewer share.
//

import XCTest
@testable import EnterSpace

final class PhotosAdapterTests: XCTestCase {

    private var dir: URL!
    private let kek: EncryptedSQLiteKEKSource = .stableWithLegacyFallback(stable: "photos-adapter-kek", legacy: { [] })
    override func setUp() { dir = MediaFixtures.tempDir("photos-adapter") }
    override func tearDown() { try? FileManager.default.removeItem(at: dir) }

    private func item(_ id: String, kind: MediaIndexItem.Kind = .photo, duration: Double? = nil,
                      lat: Double? = nil, lon: Double? = nil) -> MediaIndexItem {
        MediaIndexItem(id: id, remote: "R", path: "dir/\(id).jpg", kind: kind, size: 1,
                       latitude: lat, longitude: lon, duration: duration)
    }

    // MARK: Conveniences

    func testKindLabelsAndSymbolsAreDefinedForEveryKind() {
        for k in MediaIndexItem.Kind.allCases {
            XCTAssertFalse(k.symbolName.isEmpty)
            XCTAssertFalse(k.displayName.isEmpty)
            XCTAssertFalse(k.emptyStateNoun.isEmpty)
        }
        XCTAssertEqual(MediaIndexItem.Kind.live.symbolName, "livephoto")
        XCTAssertEqual(MediaIndexItem.Kind.panorama.symbolName, "pano")
        for z in TimelineZoom.allCases { XCTAssertFalse(z.displayName.isEmpty) }
    }

    func testItemConveniences() {
        XCTAssertEqual(item("a").fileName, "a.jpg")
        XCTAssertFalse(item("a").hasGPS)
        XCTAssertFalse(item("a", lat: 1).hasGPS)
        XCTAssertTrue(item("a", lat: 1, lon: 2).hasGPS)
        XCTAssertNil(item("a").formattedDuration)
        XCTAssertEqual(item("a", duration: 5.4).formattedDuration, "0:05")
        XCTAssertEqual(item("a", duration: 125).formattedDuration, "2:05")
        XCTAssertEqual(item("a", duration: 3_725).formattedDuration, "1:02:05")
    }

    func testSectionDateRangeIsNeverEmptyAndNoDateSortsLast() {
        let start = Date(timeIntervalSince1970: 1_000)
        let single = TimelineSection(id: "s", title: "T", startDate: start, endDate: start, itemCount: 1)
        XCTAssertTrue(single.dateRange.contains(start), "a single-instant section still contains its own date")
        let span = TimelineSection(id: "s2", title: "T", startDate: start, endDate: start.addingTimeInterval(500), itemCount: 2)
        XCTAssertEqual(span.dateRange.upperBound, start.addingTimeInterval(500))
        let open = TimelineSection(id: "s3", title: "T", startDate: start, endDate: nil, itemCount: 1)
        XCTAssertEqual(open.dateRange.lowerBound, start)
        let none = TimelineSection(id: TimelineSection.noDateID, title: "No Date", startDate: nil, endDate: nil, itemCount: 3)
        XCTAssertFalse(none.dateRange.contains(Date()))
        XCTAssertEqual(none.dateRange.lowerBound, Date.distantFuture)
    }

    func testFilterTriviality() {
        XCTAssertTrue(MediaFilter().isTrivial)
        XCTAssertTrue(MediaFilter(kinds: Set(MediaIndexItem.Kind.allCases)).isTrivial)
        XCTAssertFalse(MediaFilter(kinds: [.video]).isTrivial)
        XCTAssertFalse(MediaFilter(favoritesOnly: true).isTrivial)
        XCTAssertFalse(MediaFilter(searchText: "beach").isTrivial)
        XCTAssertTrue(MediaFilter(searchText: "   ").isTrivial, "whitespace-only search is no restriction")
    }

    // MARK: User-state overlay

    private actor RecordingMutator: PhotosLibraryMutating {
        private(set) var favorites: [String: Bool] = [:]
        private(set) var ratingCalls: [String] = []
        func setFavorite(_ favorite: Bool, itemID: MediaIndexItem.ID) { favorites[itemID] = favorite }
        func setRating(_ rating: Int?, itemID: MediaIndexItem.ID) { ratingCalls.append(itemID) }
        func snapshot() -> ([String: Bool], [String]) { (favorites, ratingCalls) }
    }

    @MainActor
    func testOverlayAppliesInstantlyAndForwardsToMutator() async throws {
        let m = RecordingMutator()
        let overlay = PhotosUserStateStore(mutator: m)
        let base = item("x")
        XCTAssertEqual(overlay.resolve(base), base, "untouched items resolve to themselves")
        overlay.setFavorite(true, for: base)
        overlay.setRating(4, for: base)
        XCTAssertTrue(overlay.resolve(base).favorite)
        XCTAssertEqual(overlay.resolve(base).rating, 4)
        overlay.setRating(nil, for: base)
        var withRating = base; withRating.rating = 5
        XCTAssertNil(overlay.resolve(withRating).rating, "an explicit clear overrides the stored rating")
        // The forwarding tasks are unstructured; poll for them to land.
        let deadline = Date().addingTimeInterval(5)
        var snap = await m.snapshot()
        while snap.0["x"] == nil || snap.1.count < 2, Date() < deadline {
            await Task.yield()
            snap = await m.snapshot()
        }
        XCTAssertEqual(snap.0["x"], true)
        XCTAssertEqual(snap.1, ["x", "x"], "both rating edits reached the mutator")
    }

    // MARK: Data source over a real store

    private func seededStore() async throws -> (MediaIndexStore, [String]) {
        let store = try MediaIndexStore(at: dir.appendingPathComponent("i.sqlite"), kekSource: kek)
        var ids: [String] = []
        for (i, (lat, lon)) in [(10.0, 20.0), (nil, nil), (30.0, 40.0)].enumerated() {
            let path = "Photos/\(i).jpg"
            let id = MediaIndexStore.stableID(remote: "R", path: path)
            ids.append(id)
            try await store.upsert([MediaIndexIngestRecord(
                item: MediaIndexItem(id: id, remote: "R", path: path, kind: .photo, size: 5,
                                     captureDate: Date(timeIntervalSince1970: 1_700_000_000 + Double(i) * 86_400 * 40),
                                     latitude: lat, longitude: lon),
                sourceID: "src", mtime: nil, camera: nil)], generation: 1)
        }
        return (store, ids)
    }

    func testDataSourceSectionsItemsGPSAndAlbums() async throws {
        let (store, ids) = try await seededStore()
        let source = MediaIndexDataSource(store: store)
        let sections = await source.sections(zoom: .month, filter: MediaFilter())
        XCTAssertEqual(sections.map(\.itemCount).reduce(0, +), 3)
        let first = try XCTUnwrap(sections.first)
        let got = await source.items(inSection: first, filter: MediaFilter())
        XCTAssertEqual(got.count, first.itemCount)
        let gps = await source.allGPSItems(filter: MediaFilter())
        XCTAssertEqual(Set(gps.map(\.id)), [ids[0], ids[2]])

        let album = try await store.ensureAlbum(title: "Trip", origin: .user)
        try await store.addToAlbum(albumID: album, itemIDs: [ids[1]])
        let albums = await source.albums()
        XCTAssertEqual(albums.count, 1)
        XCTAssertEqual(albums.first?.title, "Trip")
        XCTAssertEqual(albums.first?.itemCount, 1)
        XCTAssertEqual(albums.first?.keyItem?.id, ids[1], "the cover is the album's first member")
        let members = await source.items(inAlbum: album)
        XCTAssertEqual(members.map(\.id), [ids[1]])

        await source.setFavorite(true, itemID: ids[0])
        await source.setRating(3, itemID: ids[0])
        let updated = try await store.item(id: ids[0])
        XCTAssertEqual(updated?.favorite, true)
        XCTAssertEqual(updated?.rating, 3)
        await source.setRating(nil, itemID: ids[0])
        let cleared = try await store.item(id: ids[0])
        XCTAssertNil(cleared?.rating)
    }
}
