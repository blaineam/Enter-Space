//
//  TVTheaterScanFailureTests.swift
//  EnterSpaceTVTests
//
//  A scan that fails, or only half succeeds, says so and why, and never takes
//  a title, a folder or a saved copy away. Every store is a throwaway:
//  in-memory keychain and iCloud KVS, temp directories, private defaults
//  suite, a fake folder listing and no network.
//

import XCTest
@testable import EnterSpaceTV

private final class ScanKVS: LocalOnlyKVS {}

/// Folders by "remote/path". A folder listed in `failures` throws instead.
private nonisolated final class FakeFolders: TheaterSourceListing, @unchecked Sendable {
    private let lock = NSLock()
    private var files: [String: [String]] = [:]
    private var failures: [String: String] = [:]

    func set(_ folder: String, _ names: [String]) {
        lock.lock(); defer { lock.unlock() }
        files[folder] = names
        failures[folder] = nil
    }

    func fail(_ folder: String, _ message: String) {
        lock.lock(); defer { lock.unlock() }
        failures[folder] = message
    }

    private func contents(_ folder: String) throws -> [String] {
        lock.lock(); defer { lock.unlock() }
        if let message = failures[folder] {
            throw NSError(domain: "test", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
        }
        return files[folder] ?? []
    }

    func listRecursive(remote: String, path: String) async throws -> [TheaterListingEntry] {
        try contents("\(remote)/\(path)").map { TheaterListingEntry(path: $0, size: 1_000) }
    }

    func readFile(remote: String, path: String, maximumSize: Int64) async throws -> Data { Data() }
}

private nonisolated struct NoNetwork: TMDBTransport {
    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        throw URLError(.notConnectedToInternet)
    }
}

@MainActor
final class TVTheaterScanFailureTests: XCTestCase {

    private var dir: URL!
    private var suiteName: String!
    private var defaults: UserDefaults!
    private let keychain = KeychainManager.TestKeychainStore()
    private let kvs = ScanKVS.make()
    private let folders = FakeFolders()
    private let remote = "tvscan-\(UUID().uuidString.prefix(8))"
    private let films = "Films"
    private let more = "Other Films"

    override func setUp() async throws {
        dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("tv-scan-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(
            at: dir.appendingPathComponent("server"), withIntermediateDirectories: true)
        suiteName = "tv-scan-\(UUID().uuidString)"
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

    private func makeLibrary() -> TheaterLibrary {
        TheaterLibrary(listing: folders,
                       transport: NoNetwork(),
                       overrides: AppGroupMatchOverrideStore(defaults: defaults),
                       artworkCache: ArtworkCache(directory: dir.appendingPathComponent("art")),
                       defaults: defaults,
                       watchStore: TheaterWatchStore(defaults: defaults),
                       remoteCacheDisabled: true)
    }

    private func scan(_ library: TheaterLibrary) async {
        library.scanAll()
        await library.awaitScan()
        await library.awaitPersistedLibrary()
    }

    private func titles(_ library: TheaterLibrary) -> Set<String> {
        Set(library.shelves.flatMap(\.entries).map(\.title))
    }

    /// Two linked folders, scanned once successfully.
    private func scannedLibrary() async -> TheaterLibrary {
        folders.set("\(remote)/\(films)", ["Alpha (1999).mkv"])
        folders.set("\(remote)/\(more)", ["Bravo (2001).mkv"])
        let library = makeLibrary()
        library.addSource(remote: remote, path: films)
        library.addSource(remote: remote, path: more)
        await scan(library)
        XCTAssertTrue(titles(library).isSuperset(of: ["Alpha", "Bravo"]), "\(titles(library))")
        XCTAssertNil(library.scanFailure)
        return library
    }

    func testAFailedScanIsNotAnEmptyLibrary() async {
        folders.fail("\(remote)/\(films)",
                     "failed to create filesystem: didn't find section in config file (\"x\")")
        let library = makeLibrary()
        library.addSource(remote: remote, path: films)

        await scan(library)

        XCTAssertEqual(library.scanFailure?.reason, .missingRemote)
        XCTAssertEqual(library.scanFailure?.folder, "\(remote)/\(films)")
        XCTAssertTrue(library.scanProgress.isError)
        XCTAssertFalse(library.hasScannedOnce)
        XCTAssertFalse(library.isBusy)
    }

    func testAFailedScanKeepsEveryTitleFolderAndSavedCopy() async {
        let library = await scannedLibrary()
        let before = titles(library)
        folders.fail("\(remote)/\(films)", "dial tcp: lookup example: no such host")
        folders.fail("\(remote)/\(more)", "dial tcp: lookup example: no such host")

        await scan(library)

        XCTAssertEqual(library.scanFailure?.reason, .network)
        XCTAssertEqual(library.scanFailure?.othersListed, false)
        XCTAssertEqual(titles(library), before)
        XCTAssertEqual(library.sources.count, 2)
        XCTAssertEqual(titles(makeLibrary()), before, "the saved copy is untouched")
    }

    func testOneBrokenFolderKeepsItsTitlesWhileTheOthersUpdate() async {
        let library = await scannedLibrary()
        folders.fail("\(remote)/\(films)", "failed to list: directory not found")
        folders.set("\(remote)/\(more)", ["Charlie (2003).mkv"])

        await scan(library)

        XCTAssertEqual(library.scanFailure?.reason, .folderNotFound)
        XCTAssertEqual(library.scanFailure?.othersListed, true)
        XCTAssertTrue(titles(library).isSuperset(of: ["Alpha", "Charlie"]), "\(titles(library))")
        XCTAssertFalse(titles(library).contains("Bravo"), "a folder that did list is believed")
        XCTAssertEqual(titles(makeLibrary()), titles(library))

        folders.set("\(remote)/\(films)", [])
        await scan(library)
        XCTAssertNil(library.scanFailure)
        XCTAssertFalse(titles(library).contains("Alpha"), "a clean scan removes what is gone")
    }

    func testAShowKeepsTheEpisodesOfAFolderThatDidNotList() {
        func show(_ folders: [String]) -> TheaterEntry {
            TheaterEntry(
                id: "show", kind: .show, title: "Harbor", year: nil, tmdbID: nil,
                posterPath: nil, backdropPath: nil, genreIDs: [],
                remote: nil, path: nil, overridePath: nil,
                episodeFiles: folders.map {
                    TheaterEpisodeFile(season: 1, episode: 1, remote: remote,
                                       fullPath: "\($0)/e.mkv", fileSize: 1)
                },
                modified: nil, fileSize: nil, duration: nil, width: nil, height: nil)
        }
        let unlisted = [MediaMirrorRoot(remote: remote, path: films)]

        let kept = TheaterLibrary.retaining(
            ["show": show([films, more])], under: unlisted, in: ["show": show([more])])
        XCTAssertEqual(Set(kept["show"]?.episodeFiles.map(\.fullPath) ?? []),
                       ["\(films)/e.mkv", "\(more)/e.mkv"])

        let alone = TheaterLibrary.retaining(["show": show([films, more])], under: unlisted, in: [:])
        XCTAssertEqual(alone["show"]?.episodeFiles.map(\.fullPath), ["\(films)/e.mkv"])
    }

    func testAMirrorCopyThatCannotBeListedIsReported() async throws {
        let config = MediaMirrorConfigStore(defaults: nil, roams: false)
        config.addMirror(MediaMirrorRoot(remote: "\(remote)-copy", path: films),
                         toPrimaryRemote: remote, path: films, domain: .theater)
        let router = MediaMirrorRouter(config: config, cacheDirectory: dir)
        router.health.recordSuccess(remote, latency: 0.01)
        router.health.recordSuccess("\(remote)-copy", latency: 0.01)
        folders.set("\(remote)/\(films)", ["Alpha (1999).mkv"])
        folders.fail("\(remote)-copy/\(films)", "401 Unauthorized")

        let reported = expectation(description: "the unreadable copy")
        var mirrored = MirroredTheaterListing(
            base: folders, router: router, config: config,
            snapshots: MediaMirrorSnapshotStore(directory: dir))
        mirrored.onUnreadableCopy = { _ in reported.fulfill() }
        let listed = try await mirrored.listRecursive(remote: remote, path: films)

        XCTAssertEqual(listed.map(\.path), ["Alpha (1999).mkv"])
        await fulfillment(of: [reported], timeout: 5)
    }

    func testReasonsAreNamedFromRcloneErrors() {
        func reason(_ message: String) -> TVScanFailure.Reason {
            .init(NSError(domain: "test", code: 1, userInfo: [NSLocalizedDescriptionKey: message]))
        }
        XCTAssertEqual(reason("oauth2: \"invalid_grant\""), .signIn)
        XCTAssertEqual(reason("pcloud error: Log in failed. (2000)"), .signIn)
        XCTAssertEqual(reason("couldn't fetch token: Post: dial tcp: i/o timeout"), .network)
        XCTAssertEqual(reason("failed to list: directory not found"), .folderNotFound)
        XCTAssertEqual(reason("something else"), .other)
        XCTAssertEqual(TVScanFailure.Reason(NSError(domain: "DirectRcloneInterface", code: -2)), .lockedConfig)
    }

    func testTheLoggedErrorCarriesNoCredentials() {
        let raw = #"Get "https://user:hunter2@host.example/x?access_token=abc123": "#
            + #"{"refresh_token":"r-9999","password": "pw-7777"} Authorization: Bearer zzz.yyy "#
            + "AbCdEfGhIjKlMnOpQrStUvWxYz0123456789"
        let clean = TVScanFailure.sanitized(raw)
        for secret in ["hunter2", "abc123", "r-9999", "pw-7777", "zzz.yyy", "AbCdEfGhIjKl", "host.example"] {
            XCTAssertFalse(clean.contains(secret), "\(secret) in \(clean)")
        }
    }
}
