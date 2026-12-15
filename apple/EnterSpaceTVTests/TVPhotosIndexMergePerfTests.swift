//
//  TVPhotosIndexMergePerfTests.swift
//  EnterSpaceTVTests
//
//  The Apple TV is a client of the photo index a Mac or iPhone publishes, so
//  merging that index is the TV's main cost. This runs the merge the Photos
//  tab runs on launch (decode the manifest, `MediaIndexStore.mergeSlice`,
//  re-derive timelapse albums) at the size of a real library, in the tvOS
//  build of the store, and pins that a manifest the TV already holds is
//  merged without writing a row. Timings are logged (`TVMERGEPERF`, see `report`),
//  not asserted: the simulator runs on the Mac's CPU, so they bound the work,
//  not the speed of an Apple TV.
//

import Testing
import Foundation
@testable import EnterSpaceTV

@MainActor
@Suite(.serialized)
struct TVPhotosIndexMergePerfTests {

    private let kek: EncryptedSQLiteKEKSource = .stableWithLegacyFallback(
        stable: "tv-photos-merge-perf-kek", legacy: { [] }
    )

    private var itemCount: Int {
        Int(ProcessInfo.processInfo.environment["ES_IMPORT_PERF_ITEMS"] ?? "") ?? 40_000
    }

    private func manifest(count: Int, remote: String, sourceID: String, generation: Int64) -> RemoteCacheManifest {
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
            sourceID: sourceID, generation: generation,
            publishedAt: Date(timeIntervalSinceNow: -3_600), items: items)
    }

    /// Timing lines go to the unified log as well as stdout; read them with
    /// `xcrun simctl spawn <udid> log show --last 15m --predicate
    /// 'eventMessage CONTAINS "TVMERGEPERF"'`.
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

    /// What `RemoteIndexCache.pull(source:)` does with a downloaded manifest.
    private func pullBody(_ body: Data, into store: MediaIndexStore, sourceID: String) async throws -> MediaIndexSliceMergeOutcome {
        let manifest = try JSONDecoder().decode(RemoteCacheManifest.self, from: body)
        let outcome = try await store.mergeSlice(manifest, sourceID: sourceID)
        if outcome.changed > 0 {
            _ = try? await store.rebuildTimelapseAlbums(sourceID: sourceID)
        }
        return outcome
    }

    @Test func mergingAPublishedIndexTheTVAlreadyHoldsWritesNothing() async throws {
        let count = itemCount
        let dir = TVFixtures.tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = try MediaIndexStore(at: dir.appendingPathComponent("index.sqlite"), kekSource: kek)
        let source = try await store.addSource(remote: "R", path: "Backup/Photos")
        let published = manifest(count: count, remote: "R", sourceID: source.id, generation: 7)
        let body = try JSONEncoder().encode(published)

        var outcome = MediaIndexSliceMergeOutcome?.none
        let first = try await seconds { outcome = try await pullBody(body, into: store, sourceID: source.id) }
        #expect(outcome?.changed == count)
        #expect(outcome?.complete == true)
        report(String(format: "TVMERGEPERF first-import items=%d manifest-bytes=%d seconds=%.2f rows-per-second=%.0f",
                     count, body.count, first, Double(count) / first))

        let writesBefore = await store.rowWriteCount()
        let second = try await seconds { outcome = try await pullBody(body, into: store, sourceID: source.id) }
        let writes = await store.rowWriteCount() - writesBefore
        report(String(format: "TVMERGEPERF unchanged-reimport items=%d seconds=%.2f rows-per-second=%.0f row-writes=%d",
                     count, second, Double(count) / second, writes))
        #expect(outcome?.changed == 0)
        #expect(outcome?.complete == true)
        #expect(writes == 0, "a manifest the TV already holds must not write any row")

        // The Mac scanned again: one item in twenty changed, 200 are new.
        var edited = manifest(count: count + 200, remote: "R", sourceID: source.id, generation: 8)
        var expected = 200
        for i in stride(from: 0, to: count, by: 20) {
            edited.items[i].size += 1
            edited.items[i].mtime = (edited.items[i].mtime ?? 0) + 5
            expected += 1
        }
        let editedBody = try JSONEncoder().encode(edited)
        let third = try await seconds { outcome = try await pullBody(editedBody, into: store, sourceID: source.id) }
        report(String(format: "TVMERGEPERF republished-five-percent-changed items=%d seconds=%.2f merged=%d",
                     count + 200, third, outcome?.changed ?? -1))
        #expect(outcome?.changed == expected)
        let held = try await store.itemCount(sourceID: source.id)
        #expect(held == count + 200)
    }
}
