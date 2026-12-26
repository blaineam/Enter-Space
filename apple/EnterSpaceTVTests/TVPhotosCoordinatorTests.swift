//
//  TVPhotosCoordinatorTests.swift
//  EnterSpaceTVTests
//
//  The Apple TV Photos tab's view-model: filter changes, section / item
//  queries, the synthetic library, thumbnail caching and source lookup.
//  Runs against an encrypted MediaIndexStore in a temp directory (never the
//  app-group index) or the coordinator's built-in synthetic library, so no
//  remote, rclone server or iCloud state is involved. The network half of
//  the pipeline (pull, discovery, self-scan) needs a live rclone and is not
//  exercised here.
//

import Testing
import UIKit
@testable import EnterSpaceTV

@MainActor
@Suite(.serialized)
struct TVPhotosCoordinatorTests {

    private let kek: EncryptedSQLiteKEKSource = .stableWithLegacyFallback(
        stable: "tv-photos-coordinator-test-kek", legacy: { [] }
    )

    private func tempStore() throws -> (MediaIndexStore, URL) {
        let dir = TVFixtures.tempDir()
        return (try MediaIndexStore(at: dir.appendingPathComponent("index.sqlite"), kekSource: kek), dir)
    }

    private func date(_ year: Int, _ month: Int) -> Date {
        // The 15th at noon: no timezone can push it into a neighbouring month.
        var c = DateComponents()
        c.year = year; c.month = month; c.day = 15; c.hour = 12
        return Calendar.current.date(from: c)!
    }

    @discardableResult
    private func ingest(_ store: MediaIndexStore, _ path: String, kind: MediaIndexItem.Kind = .photo,
                        capture: Date?, favorite: Bool = false, duration: Double? = nil,
                        remote: String = "nas") async throws -> MediaIndexItem {
        let item = MediaIndexItem(
            id: MediaIndexStore.stableID(remote: remote, path: path), remote: remote, path: path,
            kind: kind, size: 1000, captureDate: capture, duration: duration, favorite: favorite)
        try await store.upsert([MediaIndexIngestRecord(item: item, sourceID: "src")], generation: 1)
        return item
    }

    // MARK: Synthetic library

    @Test func syntheticLibraryFillsFortyMonthsAndSettlesTheFilter() async {
        let c = TVPhotosCoordinator()
        c.synthMode = true
        c.loadIfNeeded(remoteNames: [])
        #expect(c.sections.count == 40)
        #expect(c.hasItems)
        #expect(c.settledFilter == .all)
        #expect(c.sections.first?.itemCount == 1000)

        let first = c.sections[0]
        let page = await c.items(in: first.id, limit: 25)
        #expect(page.count == 25)
        let everything = await c.items(in: first.id)
        #expect(everything.count == 1000)
        #expect(await c.items(in: "month:unknown").isEmpty)
    }

    @Test func loadIfNeededRunsOnlyOnce() {
        let c = TVPhotosCoordinator()
        c.synthMode = true
        c.loadIfNeeded(remoteNames: [])
        c.sections = []
        c.loadIfNeeded(remoteNames: [])
        #expect(c.sections.isEmpty, "the second call must not reload")
    }

    @Test func syntheticFiltersRestrictKindsAndFavorites() async {
        let c = TVPhotosCoordinator()
        c.synthMode = true
        c.loadIfNeeded(remoteNames: [])
        let token = c.reloadToken

        c.setFilter(TVPhotosQuickFilter.videos.mediaFilter)
        #expect(c.filter == TVPhotosQuickFilter.videos.mediaFilter)
        await c.awaitFilter()
        #expect(c.settledFilter == c.filter)
        #expect(c.reloadToken == token &+ 1, "a settled filter bumps the shelves' reload token once")
        let videos = await c.items(in: c.sections[0].id)
        #expect(!videos.isEmpty && videos.allSatisfy { $0.kind == .video })
        #expect(c.sections[0].itemCount == videos.count)

        c.setFilter(TVPhotosQuickFilter.favorites.mediaFilter)
        await c.awaitFilter()
        let favs = await c.items(in: c.sections[0].id)
        #expect(!favs.isEmpty && favs.allSatisfy(\.favorite))

        c.setFilter(TVPhotosQuickFilter.pano360.mediaFilter)
        await c.awaitFilter()
        #expect(c.sections.isEmpty, "nothing synthetic is a 360")
        #expect(!c.hasItems)
        #expect(c.settledFilter == c.filter, "an empty-but-settled filter is distinguishable from a pending one")

        c.setFilter(.all)
        await c.awaitFilter()
        #expect(c.sections.count == 40)
    }

    @Test func choosingTheActiveFilterAgainDoesNothing() async {
        let c = TVPhotosCoordinator()
        c.synthMode = true
        c.loadIfNeeded(remoteNames: [])
        let token = c.reloadToken
        c.setFilter(.all)
        await c.awaitFilter()
        #expect(c.reloadToken == token)
    }

    @Test func syntheticThumbnailsAreCachedAfterTheFirstRender() async {
        let c = TVPhotosCoordinator()
        c.synthMode = true
        c.loadIfNeeded(remoteNames: [])
        let item = await c.items(in: c.sections[0].id, limit: 1)[0]
        #expect(c.cachedThumbnail(for: item) == nil)
        let image = await c.thumbnail(for: item)
        #expect(image != nil)
        #expect(c.cachedThumbnail(for: item) === image, "second lookup is a synchronous cache hit")
        c.prefetchThumbnails(for: [item])  // synthetic mode: inert, must not crash
    }

    // MARK: Real store

    @Test func realStoreSectionsReflectIngestedItemsNewestFirst() async throws {
        let (store, dir) = try tempStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        try await ingest(store, "Trips/a.jpg", capture: date(2024, 6))
        try await ingest(store, "Trips/b.mp4", kind: .video, capture: date(2024, 6), duration: 12)
        try await ingest(store, "Old/c.jpg", capture: date(2023, 1), favorite: true)
        try await ingest(store, "Undated/d.jpg", capture: nil)

        let c = TVPhotosCoordinator(store: store)
        #expect(!c.hasItems)
        let changed = await c.refreshSections()
        #expect(changed)
        #expect(c.hasItems)
        #expect(c.sections.map(\.itemCount) == [2, 1, 1], "June 2024, January 2023, then No Date")
        #expect(c.sections.last?.isNoDate == true)
        #expect(c.settledFilter == .all)
        let unchanged = await c.refreshSections()
        #expect(!unchanged, "an identical result reports no change so callers skip reload bumps")

        let june = await c.items(in: c.sections[0].id)
        #expect(Set(june.map(\.path)) == ["Trips/a.jpg", "Trips/b.mp4"])
        let limited = await c.items(in: c.sections[0].id, limit: 1)
        #expect(limited.count == 1)
    }

    @Test func realStoreFilterQueriesAgainstTheIndex() async throws {
        let (store, dir) = try tempStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        try await ingest(store, "a.jpg", capture: date(2024, 6))
        try await ingest(store, "b.mp4", kind: .video, capture: date(2024, 6), duration: 5)
        try await ingest(store, "c.jpg", capture: date(2024, 5), favorite: true)

        let c = TVPhotosCoordinator(store: store)
        _ = await c.refreshSections()
        c.setFilter(TVPhotosQuickFilter.videos.mediaFilter)
        await c.awaitFilter()
        #expect(c.sections.map(\.itemCount) == [1])
        let videos = await c.items(in: c.sections[0].id)
        #expect(videos.map(\.path) == ["b.mp4"])

        c.setFilter(TVPhotosQuickFilter.favorites.mediaFilter)
        await c.awaitFilter()
        #expect(c.sections.map(\.itemCount) == [1])
        #expect(await c.items(in: c.sections[0].id).map(\.path) == ["c.jpg"])

        c.setFilter(TVPhotosQuickFilter.screenshots.mediaFilter)
        await c.awaitFilter()
        #expect(c.sections.isEmpty)
        #expect(c.settledFilter == TVPhotosQuickFilter.screenshots.mediaFilter)
    }

    @Test func sourcesComeFromTheStoreAndItemsMapToTheDeepestOne() async throws {
        let (store, dir) = try tempStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        let root = try await store.addSource(remote: "nas", path: "")
        let trips = try await store.addSource(remote: "nas", path: "/Photos/Trips/")
        let other = try await store.addSource(remote: "cloud", path: "Pics")

        let c = TVPhotosCoordinator(store: store)
        await c.refreshSources()
        #expect(Set(c.sources.map(\.id)) == [root.id, trips.id, other.id])

        func item(_ remote: String, _ path: String) -> MediaIndexItem {
            MediaIndexItem(id: path, remote: remote, path: path, kind: .photo, size: 1)
        }
        #expect(c.source(for: item("nas", "Photos/Trips/a.jpg"))?.id == trips.id, "longest matching prefix wins")
        #expect(c.source(for: item("nas", "Photos/Other/a.jpg"))?.id == root.id, "the empty path source covers the remote")
        #expect(c.source(for: item("cloud", "Pics/x.jpg"))?.id == other.id)
        #expect(c.source(for: item("cloud", "Elsewhere/x.jpg")) == nil)
        #expect(c.source(for: item("unknown", "Pics/x.jpg")) == nil)
        #expect(c.source(for: item("cloud", "PicsExtra/x.jpg")) == nil, "prefix must end at a path boundary")
    }

    @Test func roamedSourceListIsAppliedAtAnyDepth() async throws {
        let (store, dir) = try tempStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        let stale = try await store.addSource(remote: "nas", path: "Old")
        let kept = try await store.addSource(remote: "nas", path: "Photos")

        let c = TVPhotosCoordinator(store: store)
        await c.refreshSources()
        // What a phone publishes: one folder four levels down, which the
        // root-plus-one-level probe could never find, one already linked
        // (written with stray slashes), and "Old" no longer listed.
        let applied = await c.apply(roamedSources: [
            .init(remote: "nas", path: "Archive/Family/2019/Phone Uploads"),
            .init(remote: "nas", path: "/Photos/"),
            .init(remote: "cloud", path: ""),
        ])
        #expect(applied)
        #expect(Set(c.sources.map { "\($0.remote)|\($0.path)" })
                == ["nas|Archive/Family/2019/Phone Uploads", "nas|Photos", "cloud|"])
        #expect(c.sources.contains { $0.id == kept.id }, "an already linked folder is not re-added")
        #expect(!c.sources.contains { $0.id == stale.id })

        let deep = MediaIndexItem(id: "x", remote: "nas", path: "Archive/Family/2019/Phone Uploads/a.jpg",
                                  kind: .photo, size: 1)
        #expect(c.source(for: deep)?.path == "Archive/Family/2019/Phone Uploads")
    }

    @Test func queuedFolderListsAreAppliedInOrder() async throws {
        let (store, dir) = try tempStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        let c = TVPhotosCoordinator(store: store)

        let first = c.enqueueApply([.init(remote: "nas", path: "Cloud"), .init(remote: "nas", path: "A")])
        let second = c.enqueueApply([.init(remote: "nas", path: "Cloud"), .init(remote: "nas", path: "A"),
                                     .init(remote: "nas", path: "B")])
        #expect(await first.value)
        #expect(await second.value)

        #expect(Set(c.sources.map(\.path)) == ["Cloud", "A", "B"])
    }

    @Test func pagedItemQueriesReturnConsecutiveSlices() async throws {
        let (store, dir) = try tempStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        for i in 0..<25 {
            try await ingest(store, "Trips/\(String(format: "%02d", i)).jpg",
                             capture: date(2024, 6).addingTimeInterval(TimeInterval(-i * 60)))
        }
        let c = TVPhotosCoordinator(store: store)
        await c.refreshSections()
        let id = c.sections[0].id
        let all = await c.items(in: id)
        #expect(all.count == 25)
        let first = await c.items(in: id, offset: 0, limit: 10)
        let second = await c.items(in: id, offset: 10, limit: 10)
        let third = await c.items(in: id, offset: 20, limit: 10)
        #expect(first + second + third == all)
        #expect(await c.items(in: id, offset: 30, limit: 10).isEmpty)

        let synth = TVPhotosCoordinator()
        synth.synthMode = true
        synth.loadIfNeeded(remoteNames: [])
        let page = await synth.items(in: synth.sections[0].id, offset: 990, limit: 60)
        #expect(page.count == 10)
        #expect(await synth.items(in: synth.sections[0].id, offset: 1_000, limit: 60).isEmpty)
    }

    @Test func theMergedGenerationIsRememberedOnlyWhileTheSourceHasRows() async throws {
        let (store, dir) = try tempStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        let suite = "tv-photos-pulled-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let source = try await store.addSource(remote: "nas", path: "Photos")

        let c = TVPhotosCoordinator(store: store, pulledGenerationDefaults: defaults)
        #expect(await c.knownPulledGeneration(for: source) == nil, "nothing recorded yet")
        c.recordPulledGeneration(nil, for: source)
        #expect(await c.knownPulledGeneration(for: source) == nil)

        c.recordPulledGeneration(42, for: source)
        #expect(await c.knownPulledGeneration(for: source) == nil,
                "a source with no rows is pulled in full, whatever was recorded (tvOS may clear the index)")

        let item = MediaIndexItem(id: MediaIndexStore.stableID(remote: "nas", path: "Photos/a.jpg"),
                                  remote: "nas", path: "Photos/a.jpg", kind: .photo, size: 1)
        try await store.upsert([MediaIndexIngestRecord(item: item, sourceID: source.id)], generation: 1)
        #expect(try await store.itemCount(sourceID: source.id) == 1)
        #expect(await c.knownPulledGeneration(for: source) == 42)

        // A second launch reads the same record.
        let relaunched = TVPhotosCoordinator(store: store, pulledGenerationDefaults: defaults)
        #expect(await relaunched.knownPulledGeneration(for: source) == 42)
    }

    @Test func olderPublishedThumbnailsAreAcceptedExceptWhereTheyWereWrong() {
        typealias P = TVPhotosCoordinator.PublishedThumbnailPolicy
        #expect(P.current == 4, "the fallback rule below is written for format 4")
        #expect(P.acceptableGenerations(forPath: "Trips/IMG_0001.HEIC") == [4, 3])
        #expect(P.acceptableGenerations(forPath: "Trips/clip.mov") == [4, 3])
        #expect(P.acceptableGenerations(forPath: "Trips/_MG_0042.CR3") == [4],
                "format 3 thumbnails of Canon CR3 portraits were sideways")
    }

    @Test func theFormatThatWorkedIsTriedFirstNextTime() {
        typealias P = TVPhotosCoordinator.PublishedThumbnailPolicy
        var policy = P()
        #expect(policy.generationsToTry(sourceID: "s", path: "a.jpg") == [4, 3])
        policy.found(sourceID: "s", generation: 3)
        #expect(policy.generationsToTry(sourceID: "s", path: "b.jpg") == [3, 4],
                "a source published by an older app: no wasted lookup per photo")
        #expect(policy.generationsToTry(sourceID: "s", path: "c.cr3") == [4])
        #expect(policy.generationsToTry(sourceID: "other", path: "a.jpg") == [4, 3], "per source")
    }

    @Test func aSourceWithNoPublishedThumbnailsIsLeftAlone() {
        typealias P = TVPhotosCoordinator.PublishedThumbnailPolicy
        var policy = P()
        for miss in 1...P.giveUpAfterMisses {
            let gaveUp = policy.missed(sourceID: "bare")
            #expect(gaveUp == (miss == P.giveUpAfterMisses), "reported once, at the limit")
        }
        #expect(policy.generationsToTry(sourceID: "bare", path: "a.jpg").isEmpty)
        let again = policy.missed(sourceID: "bare")
        #expect(!again)

        // A source that has had a hit is never given up on.
        policy.found(sourceID: "good", generation: 4)
        for _ in 0..<40 { _ = policy.missed(sourceID: "good") }
        #expect(policy.generationsToTry(sourceID: "good", path: "a.jpg") == [4, 3])

        policy.reset()
        #expect(policy.generationsToTry(sourceID: "bare", path: "a.jpg") == [4, 3], "Refresh asks again")
    }

    @Test func gridThumbnailsAreSmallAndNotRetainedByTheCoordinator() async {
        let c = TVPhotosCoordinator()
        c.synthMode = true
        c.loadIfNeeded(remoteNames: [])
        let item = await c.items(in: c.sections[0].id, limit: 1)[0]
        let image = await c.gridThumbnail(for: item)
        #expect(image != nil)
        let longest = max(image?.cgImage?.width ?? 0, image?.cgImage?.height ?? 0)
        #expect(longest == TVPhotosCoordinator.decodedThumbnailMaxPixels)
        #expect(TVPhotosGridModel.byteCost(of: image!) < 400 * 1024)
        #expect(c.cachedThumbnail(for: item) == nil, "the grid owns it, so it can release it")
        #expect(c.prefetchTask(for: [item]) == nil, "synthetic mode has nothing to warm")
    }

    @Test func anEmptyStoreLoadsWithoutTouchingTheNetwork() async throws {
        let (store, dir) = try tempStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        let c = TVPhotosCoordinator(store: store)
        c.loadIfNeeded(remoteNames: [])
        await c.awaitLoad()
        #expect(!c.isLoading)
        #expect(c.sections.isEmpty)
        #expect(c.sources.isEmpty)
        #expect(c.settledFilter == .all)
        #expect(c.scanningSourceName == nil)

        c.reload(remoteNames: [])
        await c.awaitLoad()
        #expect(!c.isLoading)
    }

    @Test func thumbnailLookupMissesCleanlyWithoutARemoteCache() async throws {
        let (store, dir) = try tempStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        let c = TVPhotosCoordinator(store: store)
        let ghost = MediaIndexItem(id: "ghost", remote: "nowhere", path: "x.jpg", kind: .photo, size: 1)
        #expect(c.cachedThumbnail(for: ghost) == nil)
        c.prefetchThumbnails(for: [ghost])
    }
}
