//
//  TVStorageSafetyTests.swift
//  EnterSpaceTVTests
//
//  What a real Apple TV showed: storage must lie in the app's own Caches, the
//  user-scope stamp must persist, a picture that cannot be saved is still
//  shown, and a TV holding part of a library must never replace the whole.
//

import XCTest
import CryptoKit
@testable import EnterSpaceTV

private final class StorageKVS: LocalOnlyKVS {}

/// One remote in memory: files by path, with a switch for "cannot be reached".
private nonisolated final class FakeRemote: RemoteIndexTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var files: [String: Data] = [:]
    private var uploads: [String] = []
    private var deletes = 0
    var downloadFails = false
    var listingFails = false

    private struct Failure: Error {}

    func put(_ data: Data, at path: String) { lock.withLock { files[path] = data } }
    var uploadedPaths: [String] { lock.withLock { uploads } }
    var deleteCount: Int { lock.withLock { deletes } }

    func upload(localPath: String, remote: String, remotePath: String) async throws {
        let data = try Data(contentsOf: URL(fileURLWithPath: localPath))
        lock.withLock {
            files[remotePath] = data
            uploads.append(remotePath)
        }
    }

    func download(remote: String, remotePath: String, localPath: String) async throws {
        guard !downloadFails, let data = lock.withLock({ files[remotePath] }) else { throw Failure() }
        try data.write(to: URL(fileURLWithPath: localPath))
    }

    private func names(under folder: String, filesOnly: Bool) throws -> [String] {
        if listingFails { throw Failure() }
        let prefix = folder.isEmpty ? "" : folder + "/"
        let below = lock.withLock { files.keys.filter { $0.hasPrefix(prefix) } }
            .map { String($0.dropFirst(prefix.count)) }
        // A folder with nothing in it does not exist.
        if below.isEmpty, !folder.isEmpty { throw Failure() }
        return Array(Set(below.compactMap { path in
            if filesOnly { return path.contains("/") ? nil : path }
            return path.split(separator: "/").first.map(String.init)
        }))
    }

    func listFileNames(remote: String, remotePath: String) async throws -> [String] {
        try names(under: remotePath, filesOnly: true)
    }

    func listEntryNames(remote: String, remotePath: String) async throws -> [String] {
        try names(under: remotePath, filesOnly: false)
    }

    func deleteFile(remote: String, remotePath: String) async throws {
        lock.withLock {
            files[remotePath] = nil
            deletes += 1
        }
    }
}

private nonisolated struct OnePicture: TMDBTransport {
    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        let response = HTTPURLResponse(url: request.url!, statusCode: 200,
                                       httpVersion: nil, headerFields: nil)!
        return (Data("picture".utf8), response)
    }
}

// MARK: - Where files go

@MainActor
final class TVStoragePathTests: XCTestCase {

    /// No test overrides: the paths the app really uses.
    func testEveryStorageFolderIsInTheAppsCachesAndWritable() throws {
        XCTAssertNil(RcloneWorkingConfig.testDirectory, "left set by another test")
        XCTAssertNil(TheaterBlobStore.testDirectory, "left set by another test")
        let caches = try XCTUnwrap(
            FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first)
            .standardizedFileURL.path
        let folders: [(String, URL?)] = [
            ("working", RcloneWorkingConfig.directoryURL),
            ("certificates", RCCertificateBootstrap.certificatesDirectory),
            ("configHistory", RcloneConfigHistory.realDirectory),
            ("artwork", ArtworkCache.defaultDirectory()),
            ("tmdb", TheaterTMDBResponseStore.defaultDirectory()),
            ("theaterThumbs", TheaterRemoteCache.mirrorDirectory()),
            ("musicThumbs", MusicRemoteCache.defaultMirrorDirectory()),
            ("photoThumbs", RemoteThumbnailMirror.defaultDirectory()),
            ("photoIndex", MediaIndexStore.defaultURL().deletingLastPathComponent()),
            ("musicIndex", MusicIndexStore.defaultURL().deletingLastPathComponent()),
            ("mirrorListings", MediaMirrorRouter.defaultCacheDirectory()),
            ("theaterState", TheaterBlobStore.rootURL),
            ("uploadLedger", UploadLedger.defaultDirectory()),
        ]
        for (name, url) in folders {
            let url = try XCTUnwrap(url, name)
            XCTAssertTrue(url.standardizedFileURL.path.hasPrefix(caches + "/"), "\(name): \(url.path)")
            XCTAssertTrue(TVStorage.isWritable(url), name)
        }
        XCTAssertNotEqual(RcloneWorkingConfig.confURL?.standardizedFileURL.path,
                          caches + "/rclone.conf", "the working copy is not the server's file")
    }

    func testTheWipeNeverNamesCachesOrTheCertificate() {
        let caches = TVStorage.cachesDirectory.standardizedFileURL.path
        let wiped = TVUserScope.otherUserCopies.map { $0.standardizedFileURL.path }
        XCTAssertFalse(wiped.contains(caches))
        XCTAssertFalse(wiped.contains(TVStorage.url(.certificates).standardizedFileURL.path))
        for folder in TVStorage.Folder.allCases where folder.holdsUserContent {
            XCTAssertTrue(wiped.contains(TVStorage.url(folder).standardizedFileURL.path), folder.rawValue)
        }
    }

    /// The stamp persists, so the second launch keeps what the first left.
    /// Simulator only: the first call may wipe the app's saved files.
    func testTwoLaunchesKeepTheSecondTime() throws {
        #if targetEnvironment(simulator)
        XCTAssertNil(RcloneWorkingConfig.testDirectory, "left set by another test")
        TVUserScope.enforceAtLaunch()
        XCTAssertEqual(TVUserScope.enforceAtLaunch(), .keep)
        #else
        throw XCTSkip("would wipe this Apple TV's saved files")
        #endif
    }

    /// The first launch after an update finds no stamp; that must not cost
    /// the play counts. Another user's stamp still removes them.
    /// Simulator only: it wipes the app's saved files.
    func testOnlyAnotherUsersStampRemovesTheMusicIndex() throws {
        #if targetEnvironment(simulator)
        let work = FileManager.default.temporaryDirectory
            .appendingPathComponent("tv-music-scope-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        let suite = "tv-music-scope-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let marker = TVStorage.url(.musicIndex).appendingPathComponent("scope-marker-\(UUID().uuidString)")
        XCTAssertNil(RcloneWorkingConfig.testDirectory, "left set by another test")
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: work)
            try? FileManager.default.removeItem(at: marker)
        }
        try FileManager.default.createDirectory(at: TVStorage.url(.musicIndex), withIntermediateDirectories: true)
        try Data("plays".utf8).write(to: marker)

        let stamp = RcloneWorkingConfig.directoryURL?.appendingPathComponent(".tv-user-scope")
        if let stamp { try? FileManager.default.removeItem(at: stamp) }
        XCTAssertEqual(TVUserScope.enforceAtLaunch(defaults: defaults), .wipeAndStamp)
        XCTAssertTrue(FileManager.default.fileExists(atPath: marker.path), "no stamp: kept")

        try "someone-else".write(to: XCTUnwrap(stamp), atomically: true, encoding: .utf8)
        XCTAssertEqual(TVUserScope.enforceAtLaunch(defaults: defaults), .wipeAndStamp)
        XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path), "another user: removed")
        #else
        throw XCTSkip("would wipe this Apple TV's saved files")
        #endif
    }

    func testAPictureThatCannotBeSavedIsStillReturned() async throws {
        let blocker = FileManager.default.temporaryDirectory
            .appendingPathComponent("tv-blocker-\(UUID().uuidString)")
        try Data().write(to: blocker)
        defer { try? FileManager.default.removeItem(at: blocker) }
        // A folder under a file cannot be created.
        let cache = ArtworkCache(directory: blocker.appendingPathComponent("art"),
                                 keyProvider: FixedArtworkKeyProvider(key: SymmetricKey(size: .bits256)))

        let data = try await cache.fetch(path: "/poster.jpg", size: .w342, transport: OnePicture())

        XCTAssertEqual(data, Data("picture".utf8))
        let kept = await cache.data(forPath: "/poster.jpg", size: .w342)
        XCTAssertEqual(kept, data, "held in memory for this run")
    }
}

// MARK: - Publishing to remotes

final class TVPublishRuleTests: XCTestCase {

    private func manifest(_ ids: [String]) -> Data {
        let entries = ids.map { "{\"id\":\"\($0)\",\"episodeFiles\":[]}" }.joined(separator: ",")
        return Data("{\"schemaVersion\":1,\"entries\":[\(entries)]}".utf8)
    }

    private func may(_ new: [String], over existing: TVManifestGuard.Existing) -> Bool {
        TVManifestGuard.mayPublish(manifest(new), over: existing, namespace: "theater", schemaVersion: 1)
    }

    func testOnlyAbsentOrASupersetMayBePublished() {
        XCTAssertTrue(may(["a"], over: .absent))
        XCTAssertTrue(may(["a", "b"], over: .manifest(manifest(["a"]))))
        XCTAssertTrue(may(["a"], over: .manifest(manifest(["a"]))))
        XCTAssertFalse(may([], over: .manifest(manifest(["a"]))), "empty")
        XCTAssertFalse(may([], over: .absent), "nothing to share")
        XCTAssertFalse(may(["a"], over: .manifest(manifest(["a", "b"]))), "partial")
        XCTAssertFalse(may(["a"], over: .unknown), "error")
        XCTAssertFalse(may(["a"], over: .manifest(Data("junk".utf8))), "undecodable")
    }

    func testAShowWithFewerEpisodesIsPartial() {
        func show(_ paths: [String]) -> Data {
            let files = paths.map { "{\"remote\":\"r\",\"fullPath\":\"\($0)\"}" }.joined(separator: ",")
            return Data("{\"schemaVersion\":1,\"entries\":[{\"id\":\"s\",\"episodeFiles\":[\(files)]}]}".utf8)
        }
        XCTAssertFalse(TVManifestGuard.mayPublish(show(["1"]), over: .manifest(show(["1", "2"])),
                                                  namespace: "theater", schemaVersion: 1))
    }

    private func may(_ new: String, over old: String, namespace: String) -> Bool {
        TVManifestGuard.mayPublish(Data(new.utf8), over: .manifest(Data(old.utf8)),
                                   namespace: namespace, schemaVersion: 2)
    }

    func testTheSameIDsWithLessKnownAboutThemArePartial() {
        func theater(_ fields: String) -> String {
            "{\"schemaVersion\":1,\"entries\":[{\"id\":\"a\"\(fields),\"episodeFiles\":[]}]}"
        }
        let matched = theater(",\"tmdbID\":1,\"posterPath\":\"/p.jpg\",\"matchPinnedAt\":5")
        XCTAssertFalse(may(theater(""), over: matched, namespace: "theater"))
        XCTAssertFalse(may(theater(",\"tmdbID\":1"), over: matched, namespace: "theater"))
        XCTAssertTrue(may(matched, over: theater(""), namespace: "theater"))

        func photos(_ fields: String) -> String {
            "{\"schemaVersion\":2,\"items\":[{\"id\":\"a\"\(fields)}]}"
        }
        let rich = photos(",\"captureTS\":1,\"favorite\":true,\"albums\":[{\"title\":\"T\",\"origin\":\"user\"}]")
        XCTAssertFalse(may(photos(",\"favorite\":false,\"albums\":[]"), over: rich, namespace: "media-index"))
        XCTAssertFalse(may(photos(",\"captureTS\":1,\"favorite\":true"), over: rich, namespace: "media-index"))
        XCTAssertTrue(may(rich, over: photos(",\"favorite\":false"), namespace: "media-index"))
    }

    func testPlaylistsKeepTheirSongsUnlessDeletedLater() {
        func music(_ tracks: String, modified: Int, deleted: Bool = false) -> String {
            "{\"schemaVersion\":1,\"tracks\":[{\"path\":\"x\"}],\"playlists\":[{\"id\":\"p\","
                + "\"tracks\":[\(tracks)],\"modified\":\(modified),\"isDeleted\":\(deleted)}]}"
        }
        let live = music("\"x\",\"y\"", modified: 10)
        XCTAssertFalse(may(music("\"x\"", modified: 20), over: live, namespace: "music"), "fewer songs")
        XCTAssertFalse(may(music("", modified: 5, deleted: true), over: live, namespace: "music"))
        XCTAssertTrue(may(music("", modified: 20, deleted: true), over: live, namespace: "music"))
    }

    func testAShowWithFewerSegmentsIsPartial() {
        func show(_ starts: [Int]) -> String {
            let files = starts.map { "{\"remote\":\"r\",\"fullPath\":\"d\",\"segmentStart\":\($0)}" }
                .joined(separator: ",")
            return "{\"schemaVersion\":1,\"entries\":[{\"id\":\"s\",\"episodeFiles\":[\(files)]}]}"
        }
        XCTAssertFalse(may(show([0]), over: show([0, 600]), namespace: "theater"))
    }

    /// The published play history is added to, and left alone when it may
    /// exist but cannot be read.
    @MainActor
    func testPlayHistoryIsNeverReplacedWithLess() async throws {
        func record(_ path: String, _ count: Int) -> MusicPlayRecord {
            MusicPlayRecord(path: path, year: 2026, count: count, last: Double(count))
        }
        let old = MusicPlayHistoryFile(version: 1, device: "tv", plays: [record("a", 5), record("b", 2)])
        let new = MusicPlayHistoryFile(version: 1, device: "tv", plays: [record("a", 1), record("c", 1)])
        let published = try XCTUnwrap(MusicPlayHistory.encode(old))
        let source = MusicSource(remote: "nas", path: "Music")

        func result(download: Data?, names: [String]?) async -> MusicPlayHistoryFile? {
            var io = MusicLibrary.PlayHistoryIO(
                device: "tv", list: { _, _ in [] }, download: { _, _ in download },
                upload: { _, _, _ in true })
            io.names = { _, _ in names }
            return await MusicLibrary.addingPublished(to: new, io: io, source: source)
        }
        let whole = await result(download: published, names: nil)
        XCTAssertEqual(whole?.plays, [record("a", 5), record("b", 2), record("c", 1)])
        let absent = await result(download: nil, names: [])
        XCTAssertEqual(absent, new)
        let listedButUnread = await result(download: nil, names: ["tv.json"])
        XCTAssertNil(listedButUnread)
        let unreachable = await result(download: nil, names: nil)
        XCTAssertNil(unreachable)
        let damaged = await result(download: Data("junk".utf8), names: [])
        XCTAssertNil(damaged)
    }

    private func publish(to remote: FakeRemote, ids: [String],
                         mode: RemoteCachePublishMode = .full) async {
        let mirror = RemoteThumbnailMirror(
            directory: FileManager.default.temporaryDirectory
                .appendingPathComponent("tv-publish-\(UUID().uuidString)"),
            crypto: RemoteCacheCrypto(key: SymmetricKey(size: .bits256)))
        let cache = RemoteSliceCache(namespace: "theater", schemaVersion: 1,
                                     transport: remote, mirror: mirror)
        let slice = RemoteCacheSlice(generation: 7, isEmpty: ids.isEmpty,
                                     body: manifest(ids), thumbs: [])
        await cache.publishNow(sourceKey: "k", remote: "tv-publish-test", sourcePath: "Films",
                               mode: mode) { slice }
    }

    private let path = "Films/.enterspace/theater/manifest.json"

    func testPublishingFollowsTheRuleAndDeletesNothing() async {
        let fresh = FakeRemote()
        fresh.put(Data("x".utf8), at: "Films/movie.mkv")
        await publish(to: fresh, ids: ["a"])
        XCTAssertTrue(fresh.uploadedPaths.contains(path), "verified absent")

        for mode in [RemoteCachePublishMode.full, .light] {
            let fuller = FakeRemote()
            fuller.put(manifest(["a", "b"]), at: path)
            fuller.put(Data("x".utf8), at: "Films/.enterspace/theater/thumbs/old.jpg")
            await publish(to: fuller, ids: ["a"], mode: mode)
            XCTAssertEqual(fuller.uploadedPaths, [])
            XCTAssertEqual(fuller.deleteCount, 0)
        }

        let unreadable = FakeRemote()
        unreadable.put(manifest(["a"]), at: path)
        unreadable.downloadFails = true
        await publish(to: unreadable, ids: ["a", "b"])
        XCTAssertEqual(unreadable.uploadedPaths, [], "listed but not readable")

        let unreachable = FakeRemote()
        unreachable.downloadFails = true
        unreachable.listingFails = true
        await publish(to: unreachable, ids: ["a"])
        XCTAssertEqual(unreachable.uploadedPaths, [])

        let grown = FakeRemote()
        grown.put(manifest(["a"]), at: path)
        grown.put(Data("x".utf8), at: "Films/.enterspace/theater/thumbs/old.jpg")
        await publish(to: grown, ids: ["a", "b"])
        XCTAssertTrue(grown.uploadedPaths.contains(path))
        XCTAssertEqual(grown.deleteCount, 0)
    }
}

// MARK: - Folder lists

@MainActor
final class TVFolderListTests: XCTestCase {

    private var dir: URL!
    private var suiteName: String!
    private var defaults: UserDefaults!
    private let keychain = KeychainManager.TestKeychainStore()
    private let kvs = StorageKVS.make()

    override func setUp() async throws {
        dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("tv-folders-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(
            at: dir.appendingPathComponent("server"), withIntermediateDirectories: true)
        suiteName = "tv-folders-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
        RcloneWorkingConfig.testDirectory = dir
        Rclone.testConfigPath = dir.appendingPathComponent("server/rclone.conf")
        KeychainManager.testStore = keychain
        ICloudKVSGate.testStoreOverride = kvs
        SharedData.testStoresOverride = (defaults, kvs)
        TheaterBlobStore.testDirectory = dir.appendingPathComponent("blobs", isDirectory: true)
        TheaterDefaults.testGroup = defaults
        Rclone.resetSharedInstanceForTesting()
    }

    override func tearDown() async throws {
        Rclone.resetSharedInstanceForTesting()
        TheaterDefaults.testGroup = nil
        TheaterBlobStore.testDirectory = nil
        SharedData.testStoresOverride = nil
        ICloudKVSGate.testStoreOverride = nil
        KeychainManager.testStore = nil
        Rclone.testConfigPath = nil
        RcloneWorkingConfig.testDirectory = nil
        defaults.removePersistentDomain(forName: suiteName)
        try? FileManager.default.removeItem(at: dir)
    }

    private let key = MediaSourceRoaming.payloadKey(.theater)

    private func roam(_ paths: [String], generation: Int64) throws {
        let list = paths.map { MediaSourceRoaming.Source(remote: "nas", path: $0) }
        kvs.set(try JSONEncoder().encode(list), forKey: key)
        kvs.set(String(generation), forKey: MediaSourceRoaming.generationKey(.theater))
    }

    private func roamedPaths() throws -> [String] {
        try JSONDecoder().decode([MediaSourceRoaming.Source].self,
                                 from: XCTUnwrap(kvs.data(forKey: key))).map(\.path)
    }

    private func makeLibrary() -> TheaterLibrary {
        TheaterLibrary(overrides: AppGroupMatchOverrideStore(defaults: defaults),
                       defaults: defaults,
                       watchStore: TheaterWatchStore(defaults: defaults),
                       remoteCacheDisabled: true)
    }

    func testAnAddNeverDropsARoamedFolder() throws {
        let library = makeLibrary()
        // Published by another device, not yet applied here.
        try roam(["Films"], generation: 9)

        library.addSource(remote: "nas", path: "Shows")

        XCTAssertEqual(try roamedPaths(), ["Films", "Shows"])
        XCTAssertEqual(library.sources.map(\.path), ["Films", "Shows"])
    }

    func testATVOnlyHouseholdSavesItsFirstFolder() throws {
        makeLibrary().addSource(remote: "nas", path: "Films")
        XCTAssertEqual(try roamedPaths(), ["Films"])
    }

    func testARemovalChangesOnlyThatFolder() throws {
        try roam(["Films", "Shows"], generation: 3)
        let library = makeLibrary()
        try roam(["Films", "Shows", "Kids"], generation: 4)

        library.removeSource(TheaterSource(remote: "nas", path: "Shows"))

        XCTAssertEqual(try roamedPaths(), ["Films", "Kids"])
    }

    func testAnEmptyStoreTakesTheRoamedListDespiteAStaleMarker() throws {
        try roam(["Films"], generation: 5)
        MediaSourceRoaming.markAdopted(5, domain: .theater)

        XCTAssertEqual(makeLibrary().sources.map(\.path), ["Films"])
    }
}
