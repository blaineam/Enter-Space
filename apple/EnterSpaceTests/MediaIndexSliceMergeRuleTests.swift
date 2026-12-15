//
//  MediaIndexSliceMergeRuleTests.swift
//  EnterSpaceTests
//
//  The rules `MediaIndexStore.mergeSlice` / `importSlice` merges a peer's
//  published index by, pinned one per test, each together with the property
//  that makes the merge cheap: a row the rules would not change is not
//  written.
//
//    - a peer's blanks never erase EXIF-derived fields; a peer's data fills ours
//    - an older manifest never overrides a local favourite or rating, a
//      manifest at least as new as the last scan does, and a missing rating
//      never deletes one
//    - locally newer content is kept, while fresher user state and albums
//      still apply
//    - a merge that stops for suspension says so, adopts nothing, and the next
//      pass finishes it without rewriting what was already merged
//    - search text is found through an index, and an item that lost its search
//      text gets it back even when nothing else about it changed
//

import XCTest
import SQLite3
@testable import EnterSpace

final class MediaIndexSliceMergeRuleTests: XCTestCase {

    private var dir: URL!
    private let kek: EncryptedSQLiteKEKSource = .stableWithLegacyFallback(stable: "mi-merge-rule-kek", legacy: { [] })

    override func setUp() { dir = MediaFixtures.tempDir("mi-merge-rules") }
    override func tearDown() { try? FileManager.default.removeItem(at: dir) }

    private var dbURL: URL { dir.appendingPathComponent("idx.sqlite") }

    private func makeStore() async throws -> (store: MediaIndexStore, sourceID: String) {
        let store = try MediaIndexStore(at: dbURL, kekSource: kek)
        let source = try await store.addSource(remote: "R", path: "Photos")
        return (store, source.id)
    }

    /// 2023-11-14 in every time zone the suite could run in.
    private let capture: Double = 1_700_000_000
    private let section = "year:2023"

    private func row(
        _ path: String, size: Int64 = 100, mtime: Double? = 1_000, captureTS: Double? = 1_700_000_000,
        width: Int? = nil, height: Int? = nil, duration: Double? = nil,
        lat: Double? = nil, lon: Double? = nil, camera: String? = nil, favorite: Bool = false,
        phash: Int64? = nil, contentHash: String? = nil, exifDone: Bool = false, rating: Int? = nil,
        albums: [String] = [], labels: [String] = []
    ) -> RemoteCacheItem {
        RemoteCacheItem(
            id: MediaIndexStore.stableID(remote: "R", path: path), remote: "R", path: path,
            kind: "photo", size: size, mtime: mtime, captureTS: captureTS,
            width: width, height: height, duration: duration, latitude: lat, longitude: lon,
            camera: camera, favorite: favorite, phash: phash, contentHash: contentHash,
            exifDone: exifDone, rating: rating,
            albums: albums.map { RemoteCacheAlbumRef(title: $0, origin: "user") },
            sceneLabels: labels.map { RemoteCacheSceneLabel(label: $0, confidence: 0.8) })
    }

    /// Same generation and publish time unless a test says otherwise, so a
    /// repeat merge has no bookkeeping (generation adoption, last-scan
    /// credit) to write either and "wrote nothing" means exactly that.
    private func manifest(
        _ items: [RemoteCacheItem], sourceID: String, generation: Int64 = 1,
        publishedAt: Date = Date(timeIntervalSince1970: 1_750_000_000)
    ) -> RemoteCacheManifest {
        RemoteCacheManifest(
            schemaVersion: RemoteCacheManifest.currentSchemaVersion,
            sourceID: sourceID, generation: generation, publishedAt: publishedAt, items: items)
    }

    /// Merge and report (items merged, rows written).
    private func merge(_ store: MediaIndexStore, _ manifest: RemoteCacheManifest) async throws -> (merged: Int, writes: Int) {
        let before = await store.rowWriteCount()
        let merged = try await store.importSlice(manifest, sourceID: manifest.sourceID)
        let writes = await store.rowWriteCount() - before
        return (merged, writes)
    }

    private func exported(_ store: MediaIndexStore, _ sourceID: String, _ path: String) async throws -> RemoteCacheItem? {
        try await store.exportSlice(sourceID: sourceID).items.first { $0.path == path }
    }

    private func search(_ store: MediaIndexStore, _ text: String) async throws -> Set<String> {
        Set(try await store.items(inSection: section, filter: MediaFilter(searchText: text)).map(\.path))
    }

    // MARK: EXIF fields

    func testPeerBlanksNeverEraseWhatWeKnowAndPeerDataFillsWhatWeLack() async throws {
        let (store, sourceID) = try await makeStore()
        let full = row("Photos/a.jpg", width: 4032, height: 3024, lat: 37.5, lon: -122.25,
                       camera: "iPhone 14 Pro", phash: 99, contentHash: "abc", exifDone: true)
        let blank = row("Photos/a.jpg")
        let first = try await merge(store, manifest([full], sourceID: sourceID))
        XCTAssertEqual(first.merged, 1)

        // A peer that has not read the file yet publishes blanks and exif_done = 0.
        let downgrade = try await merge(store, manifest([blank], sourceID: sourceID))
        XCTAssertEqual(downgrade.merged, 0)
        XCTAssertEqual(downgrade.writes, 0, "a row that only offers blanks changes nothing, so nothing is written")
        var held = try await exported(store, sourceID, "Photos/a.jpg")
        XCTAssertEqual(held?.width, 4032)
        XCTAssertEqual(held?.height, 3024)
        XCTAssertEqual(held?.latitude, 37.5)
        XCTAssertEqual(held?.longitude, -122.25)
        XCTAssertEqual(held?.camera, "iPhone 14 Pro")
        XCTAssertEqual(held?.phash, 99)
        XCTAssertEqual(held?.contentHash, "abc")
        XCTAssertEqual(held?.exifDone, true, "once either device has read the EXIF, it is read")

        // The other direction: we hold the blank row, the peer read the file.
        let peerBlank = row("Photos/b.jpg")
        let peerFull = row("Photos/b.jpg", width: 800, height: 600, lat: 1.5, lon: 2.5,
                           camera: "Canon", phash: 7, exifDone: true)
        _ = try await merge(store, manifest([peerBlank], sourceID: sourceID, generation: 3))
        let fill = try await merge(store, manifest([peerFull], sourceID: sourceID, generation: 4))
        XCTAssertEqual(fill.merged, 1)
        held = try await exported(store, sourceID, "Photos/b.jpg")
        XCTAssertEqual(held?.width, 800)
        XCTAssertEqual(held?.latitude, 1.5)
        XCTAssertEqual(held?.camera, "Canon")
        XCTAssertEqual(held?.phash, 7)
        XCTAssertEqual(held?.exifDone, true)

        // A different camera or position for the same file is a change, not a blank.
        let moved = row("Photos/b.jpg", width: 800, height: 600, lat: 9.0, lon: 2.5,
                        camera: "Nikon", phash: 7, exifDone: true)
        let update = try await merge(store, manifest([moved], sourceID: sourceID, generation: 5))
        XCTAssertEqual(update.merged, 1)
        held = try await exported(store, sourceID, "Photos/b.jpg")
        XCTAssertEqual(held?.latitude, 9.0)
        XCTAssertEqual(held?.camera, "Nikon")
    }

    // MARK: Favourites and ratings

    func testFavouriteAndRatingAreNewestWinsAndAMissingRatingNeverDeletes() async throws {
        let (store, sourceID) = try await makeStore()
        let path = "Photos/a.jpg"
        let id = MediaIndexStore.stableID(remote: "R", path: path)
        _ = try await merge(store, manifest([row(path)], sourceID: sourceID, publishedAt: Date(timeIntervalSinceNow: -7_200)))
        try await store.setFavorite(itemID: id, favorite: true)
        try await store.setRating(itemID: id, rating: 5)
        let scanned = Date(timeIntervalSinceNow: -600)
        try await store.setScanState(sourceID: sourceID, generation: 3, lastScan: scanned, cursorJSON: nil)

        // Published before our last scan: its favourite and rating lose.
        let stale = manifest([row(path, favorite: false, rating: 2)], sourceID: sourceID, generation: 2,
                             publishedAt: scanned.addingTimeInterval(-60))
        let older = try await merge(store, stale)
        XCTAssertEqual(older.writes, 0, "an older manifest that only disagrees on user state writes nothing")
        var item = try await store.item(id: id)
        XCTAssertEqual(item?.favorite, true)
        XCTAssertEqual(item?.rating, 5)

        // Published after it: its favourite and rating win.
        let fresh = manifest([row(path, favorite: false, rating: 2)], sourceID: sourceID, generation: 4,
                             publishedAt: scanned.addingTimeInterval(60))
        let newer = try await merge(store, fresh)
        XCTAssertEqual(newer.merged, 1)
        item = try await store.item(id: id)
        XCTAssertEqual(item?.favorite, false)
        XCTAssertEqual(item?.rating, 2)

        // No rating in the manifest is not "rating removed".
        let unrated = manifest([row(path, favorite: true, rating: nil)], sourceID: sourceID, generation: 5,
                               publishedAt: scanned.addingTimeInterval(120))
        _ = try await merge(store, unrated)
        item = try await store.item(id: id)
        XCTAssertEqual(item?.favorite, true)
        XCTAssertEqual(item?.rating, 2)

        let again = try await merge(store, unrated)
        XCTAssertEqual(again.writes, 0)
    }

    // MARK: Content LWW

    func testLocallyNewerContentIsKeptWhileFresherUserStateAndAlbumsApply() async throws {
        let (store, sourceID) = try await makeStore()
        let path = "Photos/a.jpg"
        let id = MediaIndexStore.stableID(remote: "R", path: path)
        _ = try await merge(store, manifest([row(path, size: 200, mtime: 2_000, width: 10, height: 10)], sourceID: sourceID))

        let peer = manifest(
            [row(path, size: 100, mtime: 1_000, width: 99, height: 99, favorite: true, rating: 3, albums: ["Trip"])],
            sourceID: sourceID, generation: 2)
        _ = try await merge(store, peer)
        let item = try await store.item(id: id)
        XCTAssertEqual(item?.size, 200, "the manifest's older copy does not replace newer local content")
        XCTAssertEqual(item?.width, 10)
        XCTAssertEqual(item?.favorite, true, "user state from a manifest at least as new as our last scan still applies")
        XCTAssertEqual(item?.rating, 3)
        let albums = try await store.albums()
        XCTAssertEqual(albums.map(\.title), ["Trip"])
        XCTAssertEqual(albums.first?.itemCount, 1)
        let found = try await search(store, "Trip")
        XCTAssertEqual(found, [path], "the album it was just filed under is searchable")

        let again = try await merge(store, peer)
        XCTAssertEqual(again.writes, 0)
    }

    // MARK: Interrupted merge

    /// Answers "stop" once it has been asked `limit` times.
    private final class StopAfter: @unchecked Sendable {
        private let lock = NSLock()
        private var asked = 0
        private let limit: Int
        init(_ limit: Int) { self.limit = limit }
        func callAsFunction() -> Bool {
            lock.lock(); defer { lock.unlock() }
            asked += 1
            return asked > limit
        }
    }

    func testInterruptedMergeIsReportedAdoptsNothingAndResumesWithoutRewriting() async throws {
        let (store, sourceID) = try await makeStore()
        let rows = (0..<1_000).map { row(String(format: "Photos/IMG_%04d.jpg", $0), labels: ["sky"]) }
        let slice = manifest(rows, sourceID: sourceID, generation: 5, publishedAt: Date(timeIntervalSinceNow: -60))

        // One check per row written plus one per 400-row chunk boundary: 450
        // answers of "carry on" lets the first chunk and 49 rows of the second
        // through, then stops in the middle of a chunk.
        let stop = StopAfter(450)
        let partial = try await store.mergeSlice(slice, sourceID: sourceID, shouldStop: { stop() })
        XCTAssertFalse(partial.complete)
        XCTAssertEqual(partial.changed, 449)
        let heldAfterStop = try await store.itemCount(sourceID: sourceID)
        XCTAssertEqual(heldAfterStop, 449, "what was merged before the stop is committed")
        let stateAfterStop = try await store.scanState(sourceID: sourceID)
        XCTAssertNil(stateAfterStop, "a partial merge does not adopt the manifest's generation")

        let rest = try await store.mergeSlice(slice, sourceID: sourceID, shouldStop: { false })
        XCTAssertTrue(rest.complete)
        XCTAssertEqual(rest.changed, 551, "the next pass merges only what the first one did not reach")
        let held = try await store.itemCount(sourceID: sourceID)
        XCTAssertEqual(held, 1_000)
        let state = try await store.scanState(sourceID: sourceID)
        XCTAssertEqual(state?.generation, 5)
        let searchable = try await search(store, "sky")
        XCTAssertEqual(searchable.count, 1_000)

        let before = await store.rowWriteCount()
        let third = try await store.mergeSlice(slice, sourceID: sourceID, shouldStop: { false })
        let writes = await store.rowWriteCount() - before
        XCTAssertTrue(third.complete)
        XCTAssertEqual(third.changed, 0)
        XCTAssertEqual(writes, 0)
    }

    // MARK: Search text

    func testSearchTextLookupIsAnIndexSearchAndLostSearchTextIsRestored() async throws {
        let (store, sourceID) = try await makeStore()
        let slice = manifest([
            row("Photos/beach_day.jpg", albums: ["Holiday"], labels: ["sand"]),
            row("Photos/IMG_2.jpg", labels: ["sand"]),
            row("Photos/IMG_3.jpg"),
        ], sourceID: sourceID)
        _ = try await merge(store, slice)

        let plan = try await store.searchLookupPlanForTesting()
        XCTAssertTrue(plan.contains("idx_search_fts_item"),
                      "refreshing one item's search text must not scan the full-text table; plan was: \(plan)")
        let byName = try await search(store, "beach")
        XCTAssertEqual(byName, ["Photos/beach_day.jpg"])
        let byAlbum = try await search(store, "Holiday")
        XCTAssertEqual(byAlbum, ["Photos/beach_day.jpg"])
        let byLabel = try await search(store, "sand")
        XCTAssertEqual(byLabel, ["Photos/beach_day.jpg", "Photos/IMG_2.jpg"])

        // A later manifest files an item under another album: one row of search text is rewritten.
        var refiled = slice
        refiled.generation = 2
        refiled.items[2].albums = [RemoteCacheAlbumRef(title: "Garden", origin: "user")]
        let added = try await merge(store, refiled)
        XCTAssertEqual(added.merged, 1)
        let byNewAlbum = try await search(store, "Garden")
        XCTAssertEqual(byNewAlbum, ["Photos/IMG_3.jpg"])

        // A merge that died between committing its rows and writing their
        // search text leaves rows with none. Simulate it from outside.
        var raw: OpaquePointer?
        XCTAssertEqual(sqlite3_open(dbURL.path, &raw), SQLITE_OK)
        XCTAssertEqual(sqlite3_exec(raw, "DELETE FROM search_fts", nil, nil, nil), SQLITE_OK)
        sqlite3_close(raw)
        let lost = try await search(store, "sand")
        XCTAssertTrue(lost.isEmpty)

        let healed = try await merge(store, refiled)
        XCTAssertEqual(healed.merged, 0, "nothing about the items changed")
        let restored = try await search(store, "sand")
        XCTAssertEqual(restored, ["Photos/beach_day.jpg", "Photos/IMG_2.jpg"])
        let restoredAlbum = try await search(store, "Garden")
        XCTAssertEqual(restoredAlbum, ["Photos/IMG_3.jpg"])
    }
}
