//
//  FileLockManagerTests.swift
//  EnterSpaceTests
//
//  The advisory remote lock + version-conflict tracker, run against the
//  hermetic harness's `qa_local:` remote (an alias onto a temp directory), so
//  the lock files are real files the tests can read and plant. The "locks I
//  created" list is redirected to a temp file (`trackingFileURLOverride`),
//  never the App Group container.
//

import XCTest
@testable import EnterSpace

final class FileLockManagerTests: HermeticRCTestCase {

    private var locks: FileLockManager!
    private var trackingURL: URL!
    private var folder = ""
    private let remote = "qa_local"

    override func setUp() async throws {
        try await super.setUp()
        locks = FileLockManager()
        trackingURL = harness.scratchDir.appendingPathComponent("locks-\(UUID().uuidString).json")
        FileLockManager.trackingFileURLOverride = trackingURL
        folder = harness.uniqueFolder(name)
        try FileManager.default.createDirectory(at: harness.localDir.appendingPathComponent(folder),
                                                withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        FileLockManager.trackingFileURLOverride = nil
        // setUp skips before trackingURL exists when the harness is unavailable;
        // tearDown still runs then, so don't force-unwrap it.
        if let trackingURL { try? FileManager.default.removeItem(at: trackingURL) }
        try await super.tearDown()
    }

    private var me: String { DeviceIdentifier.shared.id }
    private var myName: String { DeviceIdentifier.shared.deviceName }

    private func lockFile(_ file: String) -> String { "\(folder)/.\(file).enterspace-lock" }

    private func plant(_ file: String, by id: String, name: String, expiresIn: TimeInterval) throws {
        let lock = FileLockManager.RemoteLock(lockedBy: id, deviceName: name, lockedAt: Date(),
                                              expiresAt: Date().addingTimeInterval(expiresIn),
                                              filePath: "\(folder)/\(file)", appVersion: "t")
        try harness.writeLocal(lockFile(file), String(decoding: try JSONEncoder().encode(lock), as: UTF8.self))
    }

    private func decodeLock(_ file: String) throws -> FileLockManager.RemoteLock {
        let text = try XCTUnwrap(harness.readLocal(lockFile(file)))
        return try JSONDecoder().decode(FileLockManager.RemoteLock.self, from: Data(text.utf8))
    }

    // MARK: - Acquire / release

    func testAcquireWritesAHiddenLockFileOwnedByThisDevice() async throws {
        let path = "\(folder)/doc.txt"
        let result = await locks.acquireLock(remote: remote, path: path)
        guard case .success = result else { return XCTFail("\(result)") }
        let lock = try decodeLock("doc.txt")
        XCTAssertEqual(lock.lockedBy, me)
        XCTAssertEqual(lock.deviceName, myName)
        XCTAssertEqual(lock.filePath, path)
        XCTAssertGreaterThan(lock.expiresAt, Date())
        XCTAssertEqual(locks.getCachedLockInfo(remote: remote, path: path)?.lockedBy, me)
        XCTAssertFalse(locks.isLockedByOther(remote: remote, path: path), "my own lock never blocks me")
        let tracked = try JSONDecoder().decode([String].self, from: Data(contentsOf: trackingURL))
        XCTAssertEqual(tracked, ["\(remote):\(lockFile("doc.txt"))"])
    }

    func testAcquireAtTheRemoteRootUsesADotPrefixedName() async throws {
        let file = "root-\(UUID().uuidString.prefix(6)).txt"
        defer { try? FileManager.default.removeItem(at: harness.localDir.appendingPathComponent(".\(file).enterspace-lock")) }
        let result = await locks.acquireLock(remote: remote, path: file)
        guard case .success = result else { return XCTFail("\(result)") }
        XCTAssertTrue(harness.localExists(".\(file).enterspace-lock"))
    }

    func testAcquireIsIdempotentForTheSameDevice() async throws {
        let path = "\(folder)/again.txt"
        _ = await locks.acquireLock(remote: remote, path: path)
        locks.clearCache()
        let second = await locks.acquireLock(remote: remote, path: path)
        guard case .success = second else { return XCTFail("\(second)") }
        let tracked = try JSONDecoder().decode([String].self, from: Data(contentsOf: trackingURL))
        XCTAssertEqual(tracked.count, 1, "one lock, tracked once")
    }

    func testIdMatchIgnoresCaseAndWhitespace() async throws {
        try plant("ci.txt", by: " \(me.lowercased()) \n", name: "Some Other Name", expiresIn: 600)
        let result = await locks.acquireLock(remote: remote, path: "\(folder)/ci.txt")
        guard case .success = result else { return XCTFail("\(result)") }
    }

    func testAnotherDevicesLiveLockBlocksAcquire() async throws {
        try plant("busy.txt", by: "OTHER-DEVICE-ID", name: "Grace's iPad", expiresIn: 600)
        let path = "\(folder)/busy.txt"
        let result = await locks.acquireLock(remote: remote, path: path)
        guard case .failure(let error) = result, case .lockedByOther(let held) = error else {
            return XCTFail("expected lockedByOther, got \(result)")
        }
        XCTAssertEqual(held.deviceName, "Grace's iPad")
        XCTAssertEqual(error.errorDescription, "File is being edited by Grace's iPad")
        XCTAssertTrue(locks.isLockedByOther(remote: remote, path: path))
        XCTAssertEqual(try decodeLock("busy.txt").lockedBy, "OTHER-DEVICE-ID", "the foreign lock is left alone")
    }

    func testSameNameDifferentIdIsAdoptedAsThisDevice() async throws {
        try plant("restart.txt", by: "STALE-ID-FROM-BEFORE-RESTART", name: myName, expiresIn: 600)
        let result = await locks.acquireLock(remote: remote, path: "\(folder)/restart.txt")
        guard case .success = result else { return XCTFail("\(result)") }
        XCTAssertEqual(try decodeLock("restart.txt").lockedBy, me, "the lock file is re-stamped with the current ID")
    }

    func testExpiredLockIsSweptAndTreatedAsFree() async throws {
        try plant("old.txt", by: "OTHER", name: "Gone", expiresIn: -60)
        let path = "\(folder)/old.txt"
        let seen = await locks.checkLock(remote: remote, path: path)
        XCTAssertNil(seen)
        XCTAssertFalse(harness.localExists(lockFile("old.txt")), "expired lock file deleted")
        let result = await locks.acquireLock(remote: remote, path: path)
        guard case .success = result else { return XCTFail("\(result)") }
    }

    func testCheckLockCachesTheAnswerAndInvalidateRefetches() async throws {
        let path = "\(folder)/cache.txt"
        let none = await locks.checkLock(remote: remote, path: path)
        XCTAssertNil(none)
        try plant("cache.txt", by: "OTHER", name: "Late", expiresIn: 600)
        let cached = await locks.checkLock(remote: remote, path: path)
        XCTAssertNil(cached, "a cached 'unlocked' answer is served for 30 s")
        locks.invalidateCache(remote: remote, path: path)
        let fresh = await locks.checkLock(remote: remote, path: path)
        XCTAssertEqual(fresh?.deviceName, "Late")
        let again = await locks.checkLock(remote: remote, path: path)
        XCTAssertEqual(again?.deviceName, "Late", "positive answers are cached too")
    }

    func testGarbageLockFileCountsAsUnlocked() async throws {
        try harness.writeLocal(lockFile("junk.txt"), "{ not a lock")
        let seen = await locks.checkLock(remote: remote, path: "\(folder)/junk.txt")
        XCTAssertNil(seen)
    }

    func testReleaseDeletesTheFileClearsCacheAndUntracks() async throws {
        let path = "\(folder)/rel.txt"
        _ = await locks.acquireLock(remote: remote, path: path)
        await locks.releaseLock(remote: remote, path: path)
        XCTAssertFalse(harness.localExists(lockFile("rel.txt")))
        XCTAssertNil(locks.getCachedLockInfo(remote: remote, path: path))
        let tracked = try JSONDecoder().decode([String].self, from: Data(contentsOf: trackingURL))
        XCTAssertTrue(tracked.isEmpty)
        await locks.releaseLock(remote: remote, path: path) // already gone: must not throw or hang
    }

    func testRenewExtendsTheLock() async throws {
        let path = "\(folder)/renew.txt"
        try plant("renew.txt", by: me, name: myName, expiresIn: 5)
        let before = try decodeLock("renew.txt").expiresAt
        let result = await locks.renewLock(remote: remote, path: path)
        guard case .success = result else { return XCTFail("\(result)") }
        XCTAssertGreaterThan(try decodeLock("renew.txt").expiresAt, before)
    }

    func testForceUnlockRemovesSomeoneElsesLock() async throws {
        try plant("stuck.txt", by: "OTHER", name: "Crashed", expiresIn: 600)
        await locks.forceUnlock(remote: remote, path: "\(folder)/stuck.txt")
        XCTAssertFalse(harness.localExists(lockFile("stuck.txt")))
    }

    func testClearAllMyLocksDeletesOnlyTrackedLocks() async throws {
        _ = await locks.acquireLock(remote: remote, path: "\(folder)/a.txt")
        _ = await locks.acquireLock(remote: remote, path: "\(folder)/b.txt")
        try plant("theirs.txt", by: "OTHER", name: "Them", expiresIn: 600)
        let cleared = await locks.clearAllMyLocks(remotes: [remote])
        XCTAssertEqual(cleared, 2)
        XCTAssertFalse(harness.localExists(lockFile("a.txt")))
        XCTAssertFalse(harness.localExists(lockFile("b.txt")))
        XCTAssertTrue(harness.localExists(lockFile("theirs.txt")), "another device's lock is not ours to clear")
        let tracked = try JSONDecoder().decode([String].self, from: Data(contentsOf: trackingURL))
        XCTAssertTrue(tracked.isEmpty)
        let again = await locks.clearAllMyLocks(remotes: [])
        XCTAssertEqual(again, 0)
    }

    func testClearAllSkipsMalformedTrackingKeysAndResetsTheList() async throws {
        try Data(JSONEncoder().encode(["no-colon-here"])).write(to: trackingURL)
        let cleared = await locks.clearAllMyLocks(remotes: [])
        XCTAssertEqual(cleared, 0)
        let tracked = try JSONDecoder().decode([String].self, from: Data(contentsOf: trackingURL))
        XCTAssertTrue(tracked.isEmpty)
    }

    // MARK: - Cache helpers

    func testCachedRemoteLockDrivesTheQuickChecks() {
        let path = "\(folder)/cached.txt"
        XCTAssertFalse(locks.isLockedByOther(remote: remote, path: path))
        XCTAssertNil(locks.getCachedLockInfo(remote: remote, path: path))
        let foreign = FileLockManager.RemoteLock(lockedBy: "X", deviceName: "X", lockedAt: Date(),
                                                 expiresAt: Date().addingTimeInterval(60), filePath: path, appVersion: "t")
        locks.cacheRemoteLock(remote: remote, path: path, lock: foreign)
        XCTAssertTrue(locks.isLockedByOther(remote: remote, path: path))
        XCTAssertEqual(locks.getCachedLockInfo(remote: remote, path: path)?.lockedBy, "X")
        locks.clearCache()
        XCTAssertFalse(locks.isLockedByOther(remote: remote, path: path))
    }

    // MARK: - Version tracking

    private func remoteModTime(_ path: String) async throws -> String {
        let out = try await harness.rc("operations/stat", ["fs": "\(remote):", "remote": path])
        return try XCTUnwrap((out["item"] as? [String: Any])?["ModTime"] as? String)
    }

    func testEditSessionLifecycle() {
        XCTAssertNil(locks.getEditSession(identifier: "id1"))
        locks.startEditSession(identifier: "id1", remote: remote, path: "p", modTime: "t", size: 4, hasLock: true)
        let session = locks.getEditSession(identifier: "id1")
        XCTAssertEqual(session?.originalModTime, "t")
        XCTAssertEqual(session?.originalSize, 4)
        XCTAssertEqual(session?.hasLock, true)
        locks.endEditSession(identifier: "id1")
        XCTAssertNil(locks.getEditSession(identifier: "id1"))
        locks.endEditSession(identifier: "id1") // idempotent
    }

    func testConflictCheckClassifiesEveryOutcome() async throws {
        let file = "\(folder)/versioned.txt"
        try harness.writeLocal(file, "v1")
        let stamp = try await remoteModTime(file)

        guard case .noSession = await locks.checkForConflict(identifier: "ghost") else { return XCTFail("noSession") }

        locks.startEditSession(identifier: "ok", remote: remote, path: file, modTime: stamp, size: 2, hasLock: false)
        guard case .noConflict(let s) = await locks.checkForConflict(identifier: "ok") else { return XCTFail("noConflict") }
        XCTAssertEqual(s.path, file)

        locks.startEditSession(identifier: "old", remote: remote, path: file, modTime: "2000-01-01T00:00:00Z", size: 2, hasLock: false)
        guard case .conflict(let original, let current, _) = await locks.checkForConflict(identifier: "old") else {
            return XCTFail("conflict")
        }
        XCTAssertEqual(original, "2000-01-01T00:00:00Z")
        XCTAssertEqual(current, stamp)

        locks.startEditSession(identifier: "gone", remote: remote, path: "\(folder)/never-existed.txt", modTime: stamp, size: 0, hasLock: false)
        guard case .checkFailed = await locks.checkForConflict(identifier: "gone") else { return XCTFail("checkFailed") }
    }

    // MARK: - Conflict names

    func testConflictFilenameKeepsDirectoryAndExtension() {
        let withExt = locks.generateConflictFilename(originalPath: "a/b/report.final.txt")
        XCTAssertTrue(withExt.hasPrefix("a/b/report.final (Conflict "), withExt)
        XCTAssertTrue(withExt.hasSuffix(").txt"), withExt)
        let noExt = locks.generateConflictFilename(originalPath: "notes")
        XCTAssertTrue(noExt.hasPrefix("notes (Conflict "), noExt)
        XCTAssertTrue(noExt.hasSuffix(")"), noExt)
        XCTAssertFalse(noExt.contains("/"), "no directory component for a bare name")
        XCTAssertFalse(withExt.dropFirst(4).contains(":"), "timestamp must be filename-safe")
    }

    func testLockErrorDescriptions() {
        XCTAssertEqual(FileLockManager.LockError.expired.errorDescription, "Lock expired")
        let wrapped = FileLockManager.LockError.networkError(NSError(domain: "d", code: 1, userInfo: [NSLocalizedDescriptionKey: "boom"]))
        XCTAssertEqual(wrapped.errorDescription, "Network error: boom")
    }
}
