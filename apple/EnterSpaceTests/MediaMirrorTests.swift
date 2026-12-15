//
//  MediaMirrorTests.swift
//  EnterSpaceTests
//
//  Mirrors for Photos + Theater: merging copies into one logical listing,
//  partial-mirror availability, health ranking, routing, and the scanners'
//  view of a mirrored folder (each file once, primary coordinates, offline
//  mirrors never prune).
//

import XCTest
@testable import EnterSpace

final class MediaMirrorMergeTests: XCTestCase {

    private func rec(_ path: String, _ size: Int64, _ modified: TimeInterval? = nil) -> MediaMirrorFileRecord {
        MediaMirrorFileRecord(relativePath: path, size: size,
                              modified: modified.map(Date.init(timeIntervalSince1970:)))
    }

    func testIdenticalMirrorsMergeToOneCopyEach() {
        let a = [rec("2024/a.jpg", 10), rec("2024/b.jpg", 20)]
        let result = MediaMirrorMerge.merge(listings: [a, a], rootIDs: ["P", "M"])
        XCTAssertEqual(result.files.map(\.relativePath), ["2024/a.jpg", "2024/b.jpg"])
        XCTAssertEqual(result.availability.missing["P"], [])
        XCTAssertEqual(result.availability.missing["M"], [])
    }

    func testPartialMirrorIsMarkedMissingButItemStays() {
        let primary = [rec("a.jpg", 10), rec("b.jpg", 20)]
        let mirror = [rec("a.jpg", 10)]
        let result = MediaMirrorMerge.merge(listings: [primary, mirror], rootIDs: ["P", "M"])
        XCTAssertEqual(Set(result.files.map(\.relativePath)), ["a.jpg", "b.jpg"])
        XCTAssertEqual(result.availability.holds("M", "b.jpg"), false)
        XCTAssertEqual(result.availability.holds("M", "a.jpg"), true)
    }

    func testItemOnlyOnMirrorStillAppears() {
        // The PRIMARY is the partial one.
        let result = MediaMirrorMerge.merge(listings: [[rec("a.jpg", 1)], [rec("a.jpg", 1), rec("new.mov", 9)]],
                                            rootIDs: ["P", "M"])
        XCTAssertEqual(Set(result.files.map(\.relativePath)), ["a.jpg", "new.mov"])
        XCTAssertEqual(result.availability.holds("P", "new.mov"), false)
        XCTAssertEqual(result.files.first { $0.relativePath == "new.mov" }?.rootIndex, 1)
    }

    func testTruncatedCopyLosesAndIsNotRoutable() {
        // An interrupted copy on the primary is smaller than the real file.
        let result = MediaMirrorMerge.merge(listings: [[rec("movie.mkv", 500)], [rec("movie.mkv", 9_000)]],
                                            rootIDs: ["P", "M"])
        XCTAssertEqual(result.files.count, 1)
        XCTAssertEqual(result.files[0].size, 9_000)
        XCTAssertEqual(result.availability.holds("P", "movie.mkv"), false)
        XCTAssertEqual(result.availability.holds("M", "movie.mkv"), true)
    }

    func testRearrangedMirrorCollapsesByNameAndSize() {
        let primary = [rec("2024/07/IMG_1.HEIC", 1234)]
        let mirror = [rec("Camera Roll/img_1.heic", 1234)]
        let result = MediaMirrorMerge.merge(listings: [primary, mirror], rootIDs: ["P", "M"])
        XCTAssertEqual(result.files.map(\.relativePath), ["2024/07/IMG_1.HEIC"])
        XCTAssertEqual(result.availability.holds("M", "2024/07/IMG_1.HEIC"), true)
        XCTAssertEqual(result.availability.actualPath("M", "2024/07/IMG_1.HEIC"), "Camera Roll/img_1.heic")
    }

    func testAmbiguousNameAndSizeDoesNotCollapse() {
        // Two different same-named, same-size files on the primary: matching
        // either would be a guess, so the mirror's copy stays separate.
        let primary = [rec("a/IMG_1.JPG", 100), rec("b/IMG_1.JPG", 100)]
        let mirror = [rec("c/IMG_1.JPG", 100)]
        let result = MediaMirrorMerge.merge(listings: [primary, mirror], rootIDs: ["P", "M"])
        XCTAssertEqual(result.files.count, 3)
    }

    func testDifferentSizeSameNameIsNotTheSameFile() {
        let result = MediaMirrorMerge.merge(listings: [[rec("a/IMG_1.JPG", 100)], [rec("b/IMG_1.JPG", 101)]],
                                            rootIDs: ["P", "M"])
        XCTAssertEqual(result.files.count, 2)
    }

    func testPartialTransferNamesAreIgnored() {
        let result = MediaMirrorMerge.merge(listings: [[rec("a.mkv", 1)], [rec("a.mkv", 1), rec("b.mkv.partial", 5)]],
                                            rootIDs: ["P", "M"])
        XCTAssertEqual(result.files.map(\.relativePath), ["a.mkv"])
    }

    func testUnlistableRootIsUnknownNotEmpty() {
        let result = MediaMirrorMerge.merge(listings: [[rec("a.jpg", 1)], nil], rootIDs: ["P", "M"])
        XCTAssertTrue(result.availability.unknown.contains("M"))
        XCTAssertNil(result.availability.holds("M", "a.jpg"))
    }
}

final class MediaMirrorHealthTests: XCTestCase {

    func testReachableRanksByLatencyAndFailedGoesLast() {
        let health = MediaMirrorHealth()
        health.recordSuccess("cloud", latency: 0.400)
        health.recordSuccess("nas", latency: 0.010)
        health.recordFailure("drive")
        // Configured order: drive, cloud, nas.
        XCTAssertEqual(health.rank(["drive", "cloud", "nas"]), [2, 1, 0])
    }

    func testNearEqualLatenciesKeepConfiguredOrder() {
        let health = MediaMirrorHealth()
        health.recordSuccess("a", latency: 0.050)
        health.recordSuccess("b", latency: 0.045)
        XCTAssertEqual(health.rank(["a", "b"]), [0, 1], "within hysteresis — no flapping")
    }

    func testUntestedRanksBetweenReachableAndFailed() {
        let health = MediaMirrorHealth()
        health.recordFailure("lan")
        health.recordSuccess("cloud", latency: 0.3)
        XCTAssertEqual(health.rank(["lan", "new", "cloud"]), [2, 1, 0])
    }

    func testFailureBacksOffThenExpires() {
        final class Clock: @unchecked Sendable {
            private let lock = NSLock()
            private var value = Date(timeIntervalSince1970: 1_000)
            var now: Date { lock.withLock { value } }
            func advance(_ seconds: TimeInterval) { lock.withLock { value += seconds } }
        }
        let clock = Clock()
        let health = MediaMirrorHealth(now: { clock.now })
        health.recordFailure("lan")
        XCTAssertTrue(health.isCoolingDown("lan"))
        clock.advance(MediaMirrorHealth.baseBackoff + 1)
        XCTAssertFalse(health.isCoolingDown("lan"))
    }

    func testResetForgetsFailures() {
        let health = MediaMirrorHealth()
        health.recordFailure("lan")
        health.reset()
        XCTAssertFalse(health.isCoolingDown("lan"))
        XCTAssertEqual(health.snapshot("lan").state, .unknown)
    }

    func testRemoteNameIgnoresTrailingColon() {
        let health = MediaMirrorHealth()
        health.recordFailure("nas:")
        XCTAssertTrue(health.isCoolingDown("nas"))
    }
}

final class MediaMirrorRouterTests: XCTestCase {

    private var tempDir: URL!

    override func setUp() {
        super.setUp()
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("MediaMirrorRouterTests-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: tempDir)
        super.tearDown()
    }

    private func makeRouter(_ groups: [MediaMirrorGroup], domain: MediaMirrorDomain = .theater)
        -> (MediaMirrorRouter, MediaMirrorConfigStore) {
        let store = MediaMirrorConfigStore(defaults: nil, roams: false)
        store.replaceForTesting(MediaMirrorConfig(groups: [domain: groups], updatedAt: Date()))
        let router = MediaMirrorRouter(config: store, health: MediaMirrorHealth(), cacheDirectory: tempDir)
        router.prober = { _ in nil }   // never reach the real rclone
        return (router, store)
    }

    private let group = MediaMirrorGroup(
        primary: MediaMirrorRoot(remote: "nas", path: "Media/Movies"),
        mirrors: [MediaMirrorRoot(remote: "b2:", path: "/backup/Movies/")])

    func testUnmirroredPathPassesThrough() {
        let (router, _) = makeRouter([group])
        XCTAssertEqual(router.candidates(remote: "nas", path: "Other/x.mkv"),
                       [MediaMirrorLocation(remote: "nas", path: "Other/x.mkv")])
    }

    func testMatchIsComponentAnchored() {
        let (router, _) = makeRouter([group])
        XCTAssertNil(router.match(remote: "nas", path: "Media/MoviesOld/x.mkv"))
        XCTAssertEqual(router.match(remote: "nas", path: "Media/Movies/Heat/x.mkv")?.relativePath, "Heat/x.mkv")
    }

    func testCandidatesFollowHealth() {
        let (router, _) = makeRouter([group])
        let path = "Media/Movies/Heat (1995)/Heat.mkv"
        // Unknown health: configured order, primary first.
        XCTAssertEqual(router.candidates(remote: "nas", path: path).map(\.remote), ["nas", "b2"])
        // Away from the LAN: the NAS fails, the cloud copy leads.
        router.health.recordFailure("nas")
        router.health.recordSuccess("b2", latency: 0.2)
        let routed = router.candidates(remote: "nas", path: path)
        XCTAssertEqual(routed.first, MediaMirrorLocation(remote: "b2", path: "backup/Movies/Heat (1995)/Heat.mkv"))
        XCTAssertEqual(routed.count, 2, "a failed copy is still a last resort")
    }

    func testPartialMirrorSkipsMissingFile() {
        let (router, _) = makeRouter([group])
        var availability = MediaMirrorAvailability()
        availability.missing = [group.primary.id: [], group.mirrors[0].id: ["New/new.mkv"]]
        router.updateAvailability(availability, for: group)
        router.health.recordSuccess("b2", latency: 0.001)
        router.health.recordFailure("nas")
        XCTAssertEqual(router.candidates(remote: "nas", path: "Media/Movies/New/new.mkv").map(\.remote), ["nas"])
    }

    func testRemappedPathIsUsedOnMirror() {
        let (router, _) = makeRouter([group])
        var availability = MediaMirrorAvailability()
        availability.missing = [group.primary.id: [], group.mirrors[0].id: []]
        availability.remapped = [group.mirrors[0].id: ["a/IMG.JPG": "flat/img.jpg"]]
        router.updateAvailability(availability, for: group)
        router.health.recordSuccess("b2", latency: 0.001)
        router.health.recordFailure("nas")
        XCTAssertEqual(router.preferred(remote: "nas", path: "Media/Movies/a/IMG.JPG"),
                       MediaMirrorLocation(remote: "b2", path: "backup/Movies/flat/img.jpg"))
    }

    func testAvailabilityPersistsAcrossRouters() {
        let (router, store) = makeRouter([group])
        var availability = MediaMirrorAvailability()
        availability.missing = [group.mirrors[0].id: ["x.mkv"]]
        router.updateAvailability(availability, for: group)
        let fresh = MediaMirrorRouter(config: store, health: MediaMirrorHealth(), cacheDirectory: tempDir)
        XCTAssertEqual(fresh.availability(for: group), availability)
    }

    func testLoopbackParseAndRebuildRoundTrip() throws {
        var components = URLComponents()
        components.scheme = "https"
        components.host = "127.0.0.1"
        components.port = 5572
        components.percentEncodedPath = "/%5Bnas:%5D/Media/Movies/Heat%20(1995)/Heat.mkv"
        let url = try XCTUnwrap(components.url)
        let parsed = try XCTUnwrap(MediaMirrorRouter.parseLoopback(url))
        XCTAssertEqual(parsed.remote, "nas")
        XCTAssertEqual(parsed.path, "Media/Movies/Heat (1995)/Heat.mkv")

        let (router, _) = makeRouter([group])
        router.health.recordFailure("nas")
        router.health.recordSuccess("b2", latency: 0.1)
        let candidates = router.loopbackCandidates(for: url)
        XCTAssertEqual(candidates.count, 2)
        XCTAssertEqual(MediaMirrorRouter.parseLoopback(candidates[0])?.remote, "b2")
        XCTAssertEqual(MediaMirrorRouter.parseLoopback(candidates[0])?.path, "backup/Movies/Heat (1995)/Heat.mkv")
        XCTAssertEqual(candidates[0].port, 5572)
    }

    func testConfigStoreEdits() {
        let store = MediaMirrorConfigStore(defaults: nil, roams: false)
        store.addMirror(MediaMirrorRoot(remote: "b2", path: "x"), toPrimaryRemote: "nas:", path: "/x/", domain: .photos)
        store.addMirror(MediaMirrorRoot(remote: "b2", path: "x"), toPrimaryRemote: "nas", path: "x", domain: .photos)
        XCTAssertEqual(store.mirrors(primaryRemote: "nas", path: "x", domain: .photos).count, 1, "no duplicates")
        XCTAssertTrue(store.mirrors(primaryRemote: "nas", path: "x", domain: .theater).isEmpty, "domains are separate")
        store.removeGroup(primaryRemote: "nas", path: "x", domain: .photos)
        XCTAssertTrue(store.groups(for: .photos).isEmpty)
    }
}

// MARK: - Listings

private final class FakeMirrorPhotosListing: MediaSourceListing, @unchecked Sendable {
    private let lock = NSLock()
    var files: [String: [MediaSourceListingEntry]] = [:]   // "remote:path" → entries
    var failingRemotes: Set<String> = []
    var prefixReads: [String] = []

    func isFailing(_ remote: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return failingRemotes.contains(remote)
    }

    func listRecursive(remote: String, path: String) async throws -> [MediaSourceListingEntry] {
        let (failing, listed) = lock.withLock { (failingRemotes.contains(remote), files["\(remote):\(path)"]) }
        if failing { throw URLError(.cannotConnectToHost) }
        return listed ?? []
    }

    func readPrefix(remote: String, path: String, maxBytes: Int) async throws -> Data {
        let failing = lock.withLock {
            prefixReads.append("\(remote):\(path)")
            return failingRemotes.contains(remote)
        }
        if failing { throw URLError(.cannotConnectToHost) }
        return Data("\(remote)".utf8)
    }
}

final class MirroredListingTests: XCTestCase {

    private var tempDir: URL!

    override func setUp() {
        super.setUp()
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("MirroredListingTests-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: tempDir)
        super.tearDown()
    }

    private func entry(_ path: String, _ size: Int64) -> MediaSourceListingEntry {
        MediaSourceListingEntry(path: path, name: (path as NSString).lastPathComponent, size: size,
                                modTime: nil, mimeType: "image/jpeg")
    }

    private func makePhotos(_ base: FakeMirrorPhotosListing) -> (MirroredMediaSourceListing, MediaMirrorRouter) {
        let store = MediaMirrorConfigStore(defaults: nil, roams: false)
        store.replaceForTesting(MediaMirrorConfig(groups: [.photos: [MediaMirrorGroup(
            primary: MediaMirrorRoot(remote: "nas", path: "Photos"),
            mirrors: [MediaMirrorRoot(remote: "cloud", path: "Backup/Photos")])]], updatedAt: Date()))
        let router = MediaMirrorRouter(config: store, health: MediaMirrorHealth(), cacheDirectory: tempDir)
        // Hermetic probe: answers like the fake backend (never the real
        // rclone). Reachable unless the fake is failing that remote.
        router.prober = { [base] root in base.isFailing(root.remote) ? nil : 0.01 }
        let listing = MirroredMediaSourceListing(base: base, router: router, config: store,
                                                 snapshots: MediaMirrorSnapshotStore(directory: tempDir))
        return (listing, router)
    }

    func testPhotosListingMergesIntoPrimaryCoordinates() async throws {
        let base = FakeMirrorPhotosListing()
        base.files["nas:Photos"] = [entry("Photos/2024/a.jpg", 10)]
        base.files["cloud:Backup/Photos"] = [entry("Backup/Photos/2024/a.jpg", 10),
                                             entry("Backup/Photos/2024/b.jpg", 20)]
        let (listing, _) = makePhotos(base)
        let merged = try await listing.listRecursive(remote: "nas", path: "Photos")
        XCTAssertEqual(Set(merged.map(\.path)), ["Photos/2024/a.jpg", "Photos/2024/b.jpg"])
        XCTAssertEqual(merged.first { $0.path.hasSuffix("a.jpg") }?.mimeType, "image/jpeg")
    }

    func testUnmirroredFolderPassesThrough() async throws {
        let base = FakeMirrorPhotosListing()
        base.files["other:Pics"] = [entry("Pics/x.jpg", 1)]
        let (listing, _) = makePhotos(base)
        let listed = try await listing.listRecursive(remote: "other", path: "Pics")
        XCTAssertEqual(listed.map(\.path), ["Pics/x.jpg"])
    }

    func testOfflineMirrorUsesSnapshotSoNothingIsPruned() async throws {
        let base = FakeMirrorPhotosListing()
        base.files["nas:Photos"] = [entry("Photos/a.jpg", 10), entry("Photos/home-only.jpg", 30)]
        base.files["cloud:Backup/Photos"] = [entry("Backup/Photos/a.jpg", 10)]
        let (listing, router) = makePhotos(base)
        _ = try await listing.listRecursive(remote: "nas", path: "Photos")

        // Leave the LAN: the NAS can't be listed.
        base.failingRemotes = ["nas"]
        router.health.reset()
        let away = try await listing.listRecursive(remote: "nas", path: "Photos")
        XCTAssertEqual(Set(away.map(\.path)), ["Photos/a.jpg", "Photos/home-only.jpg"],
                       "items only the offline copy holds must not vanish")
    }

    func testEveryRootFailingWithNoSnapshotThrows() async {
        let base = FakeMirrorPhotosListing()
        base.failingRemotes = ["nas", "cloud"]
        let (listing, _) = makePhotos(base)
        do {
            _ = try await listing.listRecursive(remote: "nas", path: "Photos")
            XCTFail("expected a throw — same as an unreachable unmirrored folder")
        } catch {}
    }

    func testReadPrefixFailsOverToNextCopy() async throws {
        let base = FakeMirrorPhotosListing()
        base.failingRemotes = ["nas"]
        let (listing, router) = makePhotos(base)
        let data = try await listing.readPrefix(remote: "nas", path: "Photos/a.jpg", maxBytes: 16)
        XCTAssertEqual(String(data: data, encoding: .utf8), "cloud")
        XCTAssertEqual(base.prefixReads, ["nas:Photos/a.jpg", "cloud:Backup/Photos/a.jpg"])
        XCTAssertTrue(router.health.isCoolingDown("nas"))
    }
}

// MARK: - Theater

private struct FakeMirrorTheaterListing: TheaterSourceListing {
    var trees: [String: [TheaterListingEntry]]     // "remote:path" → root-relative entries
    var nfo: [String: Data] = [:]                  // "remote:fullPath" → bytes

    func listRecursive(remote: String, path: String) async throws -> [TheaterListingEntry] {
        guard let tree = trees["\(remote):\(path)"] else { throw URLError(.cannotConnectToHost) }
        return tree
    }

    /// STRICT: only the remote-root-relative path finds the file.
    func readFile(remote: String, path: String, maximumSize: Int64) async throws -> Data {
        guard let data = nfo["\(remote):\(path)"] else { throw URLError(.fileDoesNotExist) }
        return data
    }
}

final class TheaterMirrorScanTests: XCTestCase {

    func testMirroredTheaterFolderScansEachTitleOnce() async throws {
        let tree = [
            TheaterListingEntry(path: "Heat (1995)", isDirectory: true),
            TheaterListingEntry(path: "Heat (1995)/Heat (1995).mkv", size: 4_000),
        ]
        let fake = FakeMirrorTheaterListing(trees: ["nas:Movies": tree, "b2:Movies": tree])
        let store = MediaMirrorConfigStore(defaults: nil, roams: false)
        store.replaceForTesting(MediaMirrorConfig(groups: [.theater: [MediaMirrorGroup(
            primary: MediaMirrorRoot(remote: "nas", path: "Movies"),
            mirrors: [MediaMirrorRoot(remote: "b2", path: "Movies")])]], updatedAt: Date()))
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let router = MediaMirrorRouter(config: store, health: MediaMirrorHealth(), cacheDirectory: dir)
        router.prober = { _ in 0.01 }   // hermetic: both copies reachable
        let listing = MirroredTheaterListing(
            base: fake, router: router,
            config: store, snapshots: MediaMirrorSnapshotStore(directory: dir))

        let result = try await TheaterScanner(listing: listing).scan(remote: "nas", path: "Movies")
        XCTAssertEqual(result.items.count, 1)
        XCTAssertEqual(result.items.first?.remote, "nas", "identity stays on the primary")
    }

    /// Pins the .nfo path fix: reads must carry the source folder.
    func testNFOReadUsesRemoteRootRelativePath() async throws {
        let nfo = """
        <movie><title>Heat</title><year>1995</year><uniqueid type="tmdb">949</uniqueid></movie>
        """
        let fake = FakeMirrorTheaterListing(
            trees: ["nas:Library/Movies": [
                TheaterListingEntry(path: "Heat", isDirectory: true),
                TheaterListingEntry(path: "Heat/Heat.mkv", size: 1),
                TheaterListingEntry(path: "Heat/Heat.nfo", size: Int64(nfo.utf8.count)),
            ]],
            nfo: ["nas:Library/Movies/Heat/Heat.nfo": Data(nfo.utf8)])
        let result = try await TheaterScanner(listing: fake).scan(remote: "nas", path: "Library/Movies")
        XCTAssertEqual(result.items.first?.match.tmdbID, 949)
    }
}

// MARK: - Theater keeps only titles from linked folders

/// A peer's published library can still hold the second copy of every movie
/// from a folder that has since become a mirror. Pulls only add, so those
/// titles must be filtered against the linked folders or they come back.
final class TheaterLinkedSourceFilterTests: XCTestCase {

    private let roots = [MediaMirrorRoot(remote: "nas:", path: "Movies")]

    private func movie(_ remote: String?, _ path: String?) -> TheaterEntry {
        TheaterEntry(id: "\(remote ?? "")/\(path ?? "")", kind: .movie, title: "M", year: nil, tmdbID: nil,
                     posterPath: nil, backdropPath: nil, genreIDs: [], remote: remote, path: path,
                     overridePath: nil, episodeFiles: [], modified: nil, fileSize: nil)
    }

    private func show(_ files: [(String, String)]) -> TheaterEntry {
        TheaterEntry(id: "show", kind: .show, title: "S", year: nil, tmdbID: nil, posterPath: nil,
                     backdropPath: nil, genreIDs: [], remote: nil, path: nil, overridePath: nil,
                     episodeFiles: files.map { TheaterEpisodeFile(season: 1, episode: 1, remote: $0.0, fullPath: $0.1) },
                     modified: nil, fileSize: nil)
    }

    func testMovieUnderALinkedFolderIsKept() {
        XCTAssertNotNil(TheaterLibrary.restricted(movie("nas", "Movies/A (2001)/a.mkv"), to: roots))
    }

    func testMovieFromTheMergedCopyIsDropped() {
        XCTAssertNil(TheaterLibrary.restricted(movie("pcloud", "Movies/A (2001)/a.mkv"), to: roots))
        XCTAssertNil(TheaterLibrary.restricted(movie("nas", "Movies2/a.mkv"), to: roots),
                     "a sibling folder whose name starts the same is not inside the linked one")
    }

    func testShowKeepsOnlyEpisodesFromLinkedFolders() {
        let kept = TheaterLibrary.restricted(show([("nas", "Movies/S/e1.mkv"), ("pcloud", "Movies/S/e1.mkv")]), to: roots)
        XCTAssertEqual(kept?.episodeFiles.map(\.remote), ["nas"])
        XCTAssertNil(TheaterLibrary.restricted(show([("pcloud", "Movies/S/e1.mkv")]), to: roots))
    }

    func testEntriesNamingNoFileAreKept() {
        XCTAssertNotNil(TheaterLibrary.restricted(movie(nil, nil), to: roots))
        XCTAssertNotNil(TheaterLibrary.restricted(show([]), to: roots))
    }
}

// MARK: - Mirror edits shared by the iOS/macOS sheet and the Apple TV screen

final class MediaMirrorEditingTests: XCTestCase {

    private let nas = MediaMirrorRoot(remote: "nas", path: "Movies")
    private let cloud = MediaMirrorRoot(remote: "pcloud", path: "Movies")
    private let drive = MediaMirrorRoot(remote: "drive", path: "Backup/Movies")

    private func store() -> MediaMirrorConfigStore {
        MediaMirrorConfigStore(defaults: nil, roams: false)
    }

    func testAddingAnUnlinkedFolderJustAddsAMirror() {
        let s = store()
        let unlink = MediaMirrorEditing.addMirror(cloud, to: nas, linked: [nas], domain: .theater, store: s)
        XCTAssertNil(unlink)
        XCTAssertEqual(s.mirrors(primaryRemote: "nas", path: "Movies", domain: .theater), [cloud])
    }

    func testAddingALinkedFolderMergesItWithItsMirrorsAndAsksToUnlinkIt() {
        let s = store()
        s.addMirror(drive, toPrimaryRemote: "pcloud", path: "Movies", domain: .theater)
        let unlink = MediaMirrorEditing.addMirror(cloud, to: nas, linked: [nas, cloud], domain: .theater, store: s)
        XCTAssertEqual(unlink, cloud)
        XCTAssertEqual(s.mirrors(primaryRemote: "nas", path: "Movies", domain: .theater), [cloud, drive])
    }

    func testAFolderIsNeverItsOwnMirror() {
        let s = store()
        XCTAssertNil(MediaMirrorEditing.addMirror(nas, to: nas, linked: [nas], domain: .theater, store: s))
        XCTAssertTrue(s.mirrors(primaryRemote: "nas", path: "Movies", domain: .theater).isEmpty)
    }

    func testStatusLine() {
        let reachable = MediaMirrorEditing.status(.init(state: .reachable(latency: 0.042)), isServing: true)
        XCTAssertEqual(reachable.kind, .reachable)
        XCTAssertTrue(reachable.text.contains("42 ms"), reachable.text)
        XCTAssertEqual(MediaMirrorEditing.status(.init(state: .unreachable(since: Date())), isServing: false).kind,
                       .unreachable)
    }
}

// MARK: - One card per movie

final class TheaterOneEntryPerTitleTests: XCTestCase {

    private func movie(_ id: String, tmdb: Int?, title: String = "The Incredibles", year: Int? = 2004,
                       poster: String? = nil, size: Int64? = nil) -> TheaterEntry {
        TheaterEntry(id: id, kind: .movie, title: title, year: year, tmdbID: tmdb, posterPath: poster,
                     backdropPath: nil, genreIDs: [], remote: "nas", path: "Movies/\(id).mkv",
                     overridePath: nil, episodeFiles: [], modified: nil, fileSize: size)
    }

    func testTwoFilesOfTheSameResolvedMovieShowOnce() {
        let kept = TheaterLibrary.oneEntryPerTitle([
            movie("1080p", tmdb: 9806, poster: "/p.jpg", size: 4_000),
            movie("4k", tmdb: 9806, poster: "/p.jpg", size: 40_000),
        ])
        XCTAssertEqual(kept.map(\.id), ["4k"], "same metadata: the larger file wins")
    }

    func testUnresolvedCopiesGroupByTitleAndYear() {
        let kept = TheaterLibrary.oneEntryPerTitle([
            movie("a", tmdb: nil), movie("b", tmdb: nil), movie("c", tmdb: nil, year: 2018),
        ])
        XCTAssertEqual(kept.count, 2, "Incredibles (2004) once, Incredibles (2018) is a different film")
    }

    func testMetadataBeatsSize() {
        let kept = TheaterLibrary.oneEntryPerTitle([
            movie("bare", tmdb: 9806, size: 90_000), movie("art", tmdb: 9806, poster: "/p.jpg", size: 1),
        ])
        XCTAssertEqual(kept.map(\.id), ["art"])
    }

    func testDifferentMoviesStay() {
        XCTAssertEqual(TheaterLibrary.oneEntryPerTitle([
            movie("x", tmdb: 1, title: "Up"), movie("y", tmdb: 2, title: "Cars"),
        ]).count, 2)
    }
}

// MARK: - Stream connections per backend

final class StreamConnectionPolicyTests: XCTestCase {

    override func tearDown() {
        StreamConnectionPolicy.update([])
        super.tearDown()
    }

    func testFileSharesGetFewConnectionsCloudsTheDefault() {
        StreamConnectionPolicy.update([
            (name: "FORTRESS", type: "sftp", target: nil),
            (name: "Vault", type: "crypt", target: "FORTRESS:enc"),
            (name: "Movies", type: "alias", target: "Vault:films"),
            (name: "pcloud", type: "pcloud", target: nil),
        ])
        XCTAssertEqual(StreamConnectionPolicy.connectionLimit(forRemote: "FORTRESS"), 2)
        XCTAssertEqual(StreamConnectionPolicy.connectionLimit(forRemote: "Movies:"), 2,
                       "alias → crypt → sftp counts as sftp")
        XCTAssertNil(StreamConnectionPolicy.connectionLimit(forRemote: "pcloud"))
        XCTAssertNil(StreamConnectionPolicy.connectionLimit(forRemote: "unknown"))
    }

    func testLoopbackURL() {
        StreamConnectionPolicy.update([(name: "FORTRESS", type: "sftp", target: nil)])
        let url = URL(string: "https://127.0.0.1:5572/%5BFORTRESS:%5D/Movies/The%20Incredibles.mp4")!
        XCTAssertEqual(StreamConnectionPolicy.connectionLimit(for: url), 2)
    }

    func testCircularPassThroughIsUnknown() {
        StreamConnectionPolicy.update([
            (name: "a", type: "alias", target: "b:"), (name: "b", type: "alias", target: "a:"),
        ])
        XCTAssertNil(StreamConnectionPolicy.connectionLimit(forRemote: "a"))
    }
}
