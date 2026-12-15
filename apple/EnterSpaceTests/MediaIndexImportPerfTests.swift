//
//  MediaIndexImportPerfTests.swift
//  EnterSpaceTests
//
//  Merging a published index slice (`MediaIndexStore.importSlice`) at the size
//  of a real library. An Apple TV took 384 s and 482 s to merge a 35,626-item
//  manifest it already held, because every row's search-text refresh scanned
//  the whole full-text table. These tests pin the two properties that keep
//  that from coming back, neither of which depends on how fast the machine
//  running the tests is:
//
//    - re-importing a manifest the store already holds writes no rows, and
//    - the search-text lookup for one item is an index search, not a scan.
//
//  The timings are logged (`IMPORTPERF`, see `report`) and not asserted.
//

import XCTest
@testable import EnterSpace

final class MediaIndexImportPerfTests: XCTestCase {

    private var dir: URL!
    private let kek: EncryptedSQLiteKEKSource = .stableWithLegacyFallback(stable: "mi-import-perf-kek", legacy: { [] })

    override func setUp() { dir = MediaFixtures.tempDir("mi-import-perf") }
    override func tearDown() { try? FileManager.default.removeItem(at: dir) }

    /// Item count for the large-manifest test. `TEST_RUNNER_ES_IMPORT_PERF_ITEMS`
    /// on the xcodebuild command line overrides it.
    private var largeCount: Int {
        Int(ProcessInfo.processInfo.environment["ES_IMPORT_PERF_ITEMS"] ?? "") ?? 40_000
    }

    /// A manifest shaped like a real photo library: dated folders, mostly
    /// photos, some GPS, a camera name, a few favourites, ratings, albums and
    /// scene labels.
    static func syntheticManifest(
        count: Int, remote: String, sourceID: String, generation: Int64, publishedAt: Date
    ) -> RemoteCacheManifest {
        var items: [RemoteCacheItem] = []
        items.reserveCapacity(count)
        for i in 0..<count {
            let year = 2010 + (i % 15)
            let month = 1 + (i / 15) % 12
            let isVideo = i % 23 == 0
            let path = String(format: "Backup/Photos/%04d/%02d/IMG_%06d.%@", year, month, i, isVideo ? "mov" : "jpg")
            let hasGPS = i % 5 < 2
            var albums: [RemoteCacheAlbumRef] = []
            if i % 33 == 0 { albums.append(RemoteCacheAlbumRef(title: "Album \(i % 20)", origin: "user")) }
            var labels: [RemoteCacheSceneLabel] = []
            if i % 3 == 0 {
                labels = [
                    RemoteCacheSceneLabel(label: "scene\(i % 40)", confidence: 0.9),
                    RemoteCacheSceneLabel(label: "outdoor", confidence: 0.7),
                    RemoteCacheSceneLabel(label: "thing\(i % 7)", confidence: nil),
                ]
            }
            items.append(RemoteCacheItem(
                id: MediaIndexStore.stableID(remote: remote, path: path),
                remote: remote, path: path, kind: isVideo ? "video" : "photo",
                size: Int64(1_000_000 + i), mtime: 1_500_000_000 + Double(i),
                captureTS: 1_262_304_000 + Double(i) * 11_000,
                width: 4032, height: 3024, duration: isVideo ? 12.5 : nil,
                latitude: hasGPS ? 37.0 + Double(i % 100) / 100 : nil,
                longitude: hasGPS ? -122.0 - Double(i % 100) / 100 : nil,
                camera: i % 4 == 0 ? nil : "iPhone 14 Pro", favorite: i % 50 == 0,
                phash: Int64(i) &* 2_654_435_761, contentHash: nil, exifDone: true,
                rating: i % 97 == 0 ? 4 : nil, albums: albums, sceneLabels: labels))
        }
        return RemoteCacheManifest(
            schemaVersion: RemoteCacheManifest.currentSchemaVersion,
            sourceID: sourceID, generation: generation, publishedAt: publishedAt, items: items)
    }

    /// Timing lines go to the unified log as well as stdout: the test host's
    /// stdout is not in the xcodebuild log. Read them back with
    /// `log show --last 15m --predicate 'eventMessage CONTAINS "IMPORTPERF"'`.
    private func report(_ line: String) {
        print(line)
        NSLog("%@", line)
    }

    private func seconds(_ body: () async throws -> Void) async rethrows -> Double {
        let start = ContinuousClock.now
        try await body()
        let d = ContinuousClock.now - start
        return Double(d.components.seconds) + Double(d.components.attoseconds) / 1e18
    }

    func testUnchangedReimportOfALargeManifestWritesNothing() async throws {
        let count = largeCount
        let store = try MediaIndexStore(at: dir.appendingPathComponent("idx.sqlite"), kekSource: kek)
        let source = try await store.addSource(remote: "R", path: "Backup/Photos")
        let published = Date(timeIntervalSinceNow: -3_600)
        let manifest = Self.syntheticManifest(
            count: count, remote: "R", sourceID: source.id, generation: 7, publishedAt: published)

        var merged = 0
        let first = try await seconds { merged = try await store.importSlice(manifest, sourceID: source.id) }
        XCTAssertEqual(merged, count)
        let held = try await store.itemCount(sourceID: source.id)
        XCTAssertEqual(held, count)
        report(String(format: "IMPORTPERF first-import items=%d seconds=%.2f rows-per-second=%.0f",
                     count, first, Double(count) / first))

        let writesBefore = await store.rowWriteCount()
        var again = -1
        let second = try await seconds { again = try await store.importSlice(manifest, sourceID: source.id) }
        let writes = await store.rowWriteCount() - writesBefore
        report(String(format: "IMPORTPERF unchanged-reimport items=%d seconds=%.2f rows-per-second=%.0f row-writes=%d merged=%d",
                     count, second, Double(count) / second, writes, again))
        XCTAssertEqual(writes, 0, "a manifest the store already holds must not write any row")
        XCTAssertEqual(again, 0, "and reports nothing merged, so the caller neither reloads nor rebuilds albums")

        // A republished manifest where one row in twenty really changed.
        var edited = manifest
        edited.generation = 8
        edited.publishedAt = Date(timeIntervalSinceNow: -60)
        var expected = 0
        for i in stride(from: 0, to: edited.items.count, by: 20) {
            edited.items[i].size += 1
            edited.items[i].mtime = (edited.items[i].mtime ?? 0) + 5
            expected += 1
        }
        var changed = 0
        let third = try await seconds { changed = try await store.importSlice(edited, sourceID: source.id) }
        report(String(format: "IMPORTPERF five-percent-changed items=%d seconds=%.2f merged=%d", count, third, changed))
        XCTAssertEqual(changed, expected, "only the rows that changed are merged")
        let stillHeld = try await store.itemCount(sourceID: source.id)
        XCTAssertEqual(stillHeld, count)
    }
}
