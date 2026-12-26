//
//  TVRemoteSafetyTests.swift
//  EnterSpaceTVTests
//
//  Nothing Theater does, and no empty answer from rclone, may clear the saved
//  remotes; Theater's blobs stay out of UserDefaults. Every store is a
//  throwaway: in-memory keychain and iCloud KVS, temp directories, private
//  defaults suite.
//

import XCTest
@testable import EnterSpaceTV

private final class SafetyKVS: LocalOnlyKVS {}

@MainActor
final class TVRemoteSafetyTests: XCTestCase {

    /// Holds everything below. The working config's folder (`dir`) sits beside
    /// the server's copy and Theater's files, as on the device, so wiping one
    /// can't pass for wiping the others.
    private var base: URL!
    private var dir: URL { base.appendingPathComponent("working", isDirectory: true) }
    private var suiteName: String!
    private var defaults: UserDefaults!
    private let keychain = KeychainManager.TestKeychainStore()
    private let kvs = SafetyKVS.make()
    private var rclone: Rclone { Rclone.getInstance() }
    private var serverCopy: URL { base.appendingPathComponent("server/rclone.conf") }
    private var workingCopy: URL { dir.appendingPathComponent("rclone.conf") }

    override func setUp() async throws {
        base = FileManager.default.temporaryDirectory
            .appendingPathComponent("tv-safety-\(UUID().uuidString)", isDirectory: true)
        for folder in [dir, serverCopy.deletingLastPathComponent()] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        suiteName = "tv-safety-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
        RcloneWorkingConfig.testDirectory = dir
        Rclone.testConfigPath = serverCopy
        KeychainManager.testStore = keychain
        ICloudKVSGate.testStoreOverride = kvs
        SharedData.testStoresOverride = (defaults, kvs)
        TheaterBlobStore.testDirectory = base.appendingPathComponent("blobs", isDirectory: true)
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
        try? FileManager.default.removeItem(at: base)
    }

    private func conf(_ names: [String]) -> String {
        names.map { "[\($0)]\ntype = local\n" }.joined(separator: "\n")
    }

    private func names(_ url: URL) -> [String] {
        Rclone.ConfigReconcile.sections((try? String(contentsOf: url, encoding: .utf8)) ?? "")
            .map(\.name).sorted()
    }

    private func save(_ remotes: [String]) {
        XCTAssertTrue(rclone.updateConfig(conf(remotes), intent: .creating(Set(remotes))))
    }

    // MARK: - Saved remotes

    func testAWriteWithNoRemotesIsRefused() {
        save(["a", "b"])
        XCTAssertFalse(rclone.updateConfig(""))
        XCTAssertFalse(rclone.updateConfig("", deletingRemote: "a"), "b would be lost too")
        XCTAssertEqual(names(serverCopy), ["a", "b"])
        XCTAssertEqual(names(workingCopy), ["a", "b"])
        XCTAssertEqual(kvs.string(forKey: Rclone.kvsConfKey), conf(["a", "b"]))
    }

    func testDeletingTheLastRemoteIsAllowedAndRecorded() {
        save(["a"])
        XCTAssertTrue(rclone.updateConfig("", deletingRemote: "a"))
        XCTAssertEqual(names(serverCopy), [])
        XCTAssertTrue(rclone.tvStoredRemoteNames.isEmpty)
        XCTAssertFalse(rclone.tvSeedConfigFileIfNeeded(), "a deleted remote is not seeded back")
        let tombstones = kvs.string(forKey: Rclone.kvsConfTombstonesKey) ?? ""
        XCTAssertTrue(tombstones.contains("\"d\":true"), tombstones)
    }

    func testAPurgedOrEmptiedServerFileIsSeeded() throws {
        save(["a", "b"])
        try FileManager.default.removeItem(at: serverCopy)
        XCTAssertTrue(rclone.tvSeedConfigFileIfNeeded())
        XCTAssertEqual(names(serverCopy), ["a", "b"])

        try "".write(to: serverCopy, atomically: true, encoding: .utf8)
        try FileManager.default.removeItem(at: workingCopy)
        XCTAssertTrue(rclone.tvSeedConfigFileIfNeeded(), "the keychain is the last resort")
        XCTAssertEqual(names(serverCopy), ["a", "b"])
    }

    func testAnEmptyAnswerDoesNotReplaceTheShownRemotes() async throws {
        save(["a", "b"])
        try FileManager.default.removeItem(at: serverCopy)
        let manager = RcloneManager()
        let asked = expectation(description: "asks rclone again")
        XCTAssertTrue(manager.tvIgnoreEmptyAnswer(retry: { asked.fulfill() }))
        XCTAssertEqual(names(serverCopy), ["a", "b"])
        await fulfillment(of: [asked], timeout: 10)
    }

    func testAnEmptyAnswerIsBelievedWhenNothingIsStored() {
        XCTAssertFalse(RcloneManager().tvIgnoreEmptyAnswer(retry: {}))
    }

    func testAFailedOrEmptyDumpNeverBecomesAWrite() throws {
        let failed = NSError(domain: "test", code: 1)
        let answers: [(String?, Error?)] = [(nil, failed), (nil, nil), ("not json", nil), ("{}", nil)]
        for (dump, error) in answers {
            XCTAssertThrowsError(try RcloneManager.tvConfigDictionary(
                fromDump: dump, error: error, hasStoredRemotes: true))
        }
        XCTAssertTrue(try RcloneManager.tvConfigDictionary(
            fromDump: "{}", error: nil, hasStoredRemotes: false).isEmpty, "first remote")
    }

    // MARK: - Reloading

    func testReloadingFromDiskSeedsAPurgedServerFile() throws {
        save(["a", "b"])
        try FileManager.default.removeItem(at: serverCopy)
        rclone.reloadConfigFromDisk()
        XCTAssertEqual(names(serverCopy), ["a", "b"])
    }

    func testRefreshingTheManagerSeedsAPurgedServerFile() throws {
        save(["a", "b"])
        try FileManager.default.removeItem(at: serverCopy)
        RcloneManager().reloadConfig()
        XCTAssertEqual(names(serverCopy), ["a", "b"])
    }

    func testWhenRetriesRunOutOnlyAShownListIsKept() {
        save(["a"])
        let manager = RcloneManager()
        for _ in 0..<3 {
            XCTAssertTrue(manager.tvIgnoreEmptyAnswer(retry: {}))
        }
        XCTAssertFalse(manager.tvIgnoreEmptyAnswer(retry: {}), "nothing on screen to keep")
        manager.remotes = [Remote(name: "a", type: "local")]
        XCTAssertTrue(manager.tvIgnoreEmptyAnswer(retry: {}))
    }

    func testCreatingARemoteNeverDropsStoredOnes() async {
        save(["a", "b"])
        // With no server it throws; with one it adds. Either way both stay.
        try? await RcloneManager().createRemoteDirect(name: "c", type: "local")
        XCTAssertTrue(rclone.tvStoredRemoteNames.isSuperset(of: ["a", "b"]))
    }

    func testARemoteBeingDeletedIsNotSeededBack() throws {
        save(["a"])
        rclone.tvBeginDelete("a")
        try "".write(to: serverCopy, atomically: true, encoding: .utf8)
        XCTAssertFalse(rclone.tvSeedConfigFileIfNeeded())
        rclone.reloadConfigFromDisk()
        XCTAssertEqual(names(serverCopy), [])
        XCTAssertTrue(rclone.tvStoredRemoteNames.isEmpty)
        rclone.tvEndDelete("a")
        XCTAssertTrue(rclone.tvSeedConfigFileIfNeeded(), "a delete that failed restores it")
    }

    func testARemoteDeletedOnAnotherDeviceIsNotSeeded() throws {
        save(["a", "b"])
        let deleted = ["b": Rclone.ConfigReconcile.Presence(deleted: true, generation: .max)]
        kvs.set(String(decoding: try JSONEncoder().encode(deleted), as: UTF8.self),
                forKey: Rclone.kvsConfTombstonesKey)
        try FileManager.default.removeItem(at: serverCopy)
        XCTAssertTrue(rclone.tvSeedConfigFileIfNeeded())
        XCTAssertEqual(names(serverCopy), ["a"])
    }

    // MARK: - Direct reads

    private func list(_ remote: String) async throws -> [String] {
        try await withCheckedThrowingContinuation { continuation in
            DirectRcloneInterface.shared.listFiles(remote: remote, path: "") { result in
                continuation.resume(with: result.map { $0.map(\.name) })
            }
        }
    }

    func testADirectReadUsesTheSeededServerFile() async throws {
        let folder = dir.appendingPathComponent("listed", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("x".utf8).write(to: folder.appendingPathComponent("marker.txt"))
        let remote = "direct-\(UUID().uuidString.prefix(8))"
        XCTAssertTrue(rclone.updateConfig("[\(remote)]\ntype = alias\nremote = \(folder.path)\n",
                                          intent: .creating([remote])))
        try FileManager.default.removeItem(at: serverCopy)

        let listed = try await list(remote)

        XCTAssertEqual(listed, ["marker.txt"])
        XCTAssertEqual(names(serverCopy), [remote])
    }

    func testADirectReadSaysWhenTheEncryptedConfigCannotBeRead() async throws {
        try "# Encrypted rclone configuration File\n\nRCLONE_ENCRYPT_V0:\nAAAA\n"
            .write(to: serverCopy, atomically: true, encoding: .utf8)
        do {
            _ = try await list("a")
            XCTFail("an unreadable config cannot be listed")
        } catch {
            XCTAssertEqual((error as NSError).code, -2, error.localizedDescription)
        }
    }

    // MARK: - Another Apple TV user

    func testAnotherUserDoesNotSeeTheServerFileOrTheaterFiles() throws {
        let other = "\(suiteName!)-other"
        let otherDefaults = try XCTUnwrap(UserDefaults(suiteName: other))
        defer { otherDefaults.removePersistentDomain(forName: other) }
        TVUserScope.enforceAtLaunch(defaults: defaults)
        try conf(["a"]).write(to: serverCopy, atomically: true, encoding: .utf8)
        let file = TheaterBlobStore.fileURL(forKey: "theaterLibraryCacheV1", in: defaults)
        XCTAssertTrue(TheaterBlobStore.set(Data("x".utf8), forKey: "theaterLibraryCacheV1", in: defaults))

        XCTAssertEqual(TVUserScope.enforceAtLaunch(defaults: defaults), .keep)
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
        XCTAssertEqual(TVUserScope.enforceAtLaunch(defaults: otherDefaults), .wipeAndStamp)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: serverCopy.path))
    }

    // MARK: - Theater

    private struct Snapshot: Encodable {
        struct Entry: Encodable {
            var id: String
            var kind = "movie"
            var title: String
            var genreIDs: [Int] = []
            var episodeFiles: [String] = []
            var duration = 1.0
        }
        var entries: [Entry]
        var genreNames: [String: String] = [:]
    }

    private func makeLibrary() -> TheaterLibrary {
        TheaterLibrary(overrides: AppGroupMatchOverrideStore(defaults: defaults),
                       defaults: defaults,
                       watchStore: TheaterWatchStore(defaults: defaults),
                       remoteCacheDisabled: true)
    }

    private func largestDefaultsValue() -> Int {
        (defaults.persistentDomain(forName: suiteName) ?? [:]).values
            .map { ($0 as? Data)?.count ?? 0 }.max() ?? 0
    }

    private func library(of count: Int) throws -> Data {
        try JSONEncoder().encode(Snapshot(entries: (0..<count).map {
            Snapshot.Entry(id: "movie-\($0)", title: String(repeating: "t", count: 200) + "\($0)")
        }))
    }

    func testALargeLibraryWritesNoOversizedDefaultsValue() async throws {
        let file = TheaterBlobStore.fileURL(forKey: "theaterLibraryCacheV1", in: defaults)
        try FileManager.default.createDirectory(
            at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try library(of: 5000).write(to: file)

        let loaded = makeLibrary()
        try FileManager.default.removeItem(at: file)
        loaded.persistLibrary()
        await loaded.persistTask?.value

        // Over tvOS's 1 MB defaults limit, all of it in the file.
        XCTAssertGreaterThan(try Data(contentsOf: file).count, 1_048_576)
        XCTAssertLessThanOrEqual(largestDefaultsValue(), TheaterBlobStore.smallChoiceLimit)
    }

    func testAnOldDefaultsLibraryIsMovedToAFile() throws {
        // Well under the limit: writing 1 MB here would end the test host.
        let old = try library(of: 500)
        defaults.set(old, forKey: "theaterLibraryCacheV1")

        _ = makeLibrary()

        XCTAssertNil(defaults.data(forKey: "theaterLibraryCacheV1"))
        let file = TheaterBlobStore.fileURL(forKey: "theaterLibraryCacheV1", in: defaults)
        XCTAssertEqual(try Data(contentsOf: file), old)
    }

    func testSmallChoicesStayInDefaultsAndLargeOnesMoveToAFile() {
        let key = "theaterEpisodeChoices.v1"
        let limit = TheaterBlobStore.smallChoiceLimit
        TheaterBlobStore.set(Data(count: 10), forKey: key, in: defaults, keepInDefaultsUpTo: limit)
        XCTAssertEqual(defaults.data(forKey: key)?.count, 10)
        TheaterBlobStore.set(Data(count: limit + 1), forKey: key, in: defaults, keepInDefaultsUpTo: limit)
        XCTAssertNil(defaults.data(forKey: key))
        XCTAssertEqual(TheaterBlobStore.data(forKey: key, in: defaults, keepInDefaultsUpTo: limit)?.count,
                       limit + 1)
    }

    func testRecentWatchRecordsSurviveAPurge() throws {
        TheaterWatchStore(defaults: defaults).record(id: "movie-1", position: 90, duration: 600)
        try FileManager.default.removeItem(at: base.appendingPathComponent("blobs"))
        kvs.removeObject(forKey: "theaterWatchRecords.v1")

        let reloaded = TheaterWatchStore(defaults: defaults)

        XCTAssertEqual(reloaded.record(for: "movie-1")?.positionSeconds, 90)
    }

    func testCancelledGrabWaitersGiveUpTheirPlace() async {
        let gate = TheaterGrabGate(limit: 1)
        let first = await gate.acquire()
        XCTAssertTrue(first)
        let waiting = Task { await gate.acquire() }
        await Task.yield()
        waiting.cancel()
        let second = await waiting.value
        XCTAssertFalse(second)
        gate.release()
        XCTAssertEqual(gate.active, 0)
    }
}
