//
//  RemoteLockdownTests.swift
//  EnterSpaceTests
//
//  Which remotes lockdown keeps closed: layered remotes, unlock expiry, and
//  what happens when the secure store cannot be read. Storage is in memory.
//

import XCTest
@testable import EnterSpace

final class RemoteLockdownStateTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 2_000_000)

    private let config = """
    [base]
    type = s3

    [secret]
    type = crypt
    remote = base:bucket/enc

    [shortcut]
    type = alias
    remote = secret:Photos

    [pool]
    type = union
    upstreams = other:one "secret:with space":ro /local/path

    [joined]
    type = combine
    upstreams = a=shortcut: b=other:

    [tuned]
    type = alias
    remote = secret,filename_encryption=off:x

    [other]
    type = sftp
    host = example.invalid

    [folder]
    type = alias
    remote = /Users/someone/Documents
    """

    private func state(locked: Set<String>) -> RemoteLockdownState {
        var state = RemoteLockdownState()
        state.locked = locked
        state.layers = RemoteLockdownState.layers(inConfig: config)
        return state
    }

    func testReadsWhatEachLayeredRemoteIsBuiltOn() {
        let layers = RemoteLockdownState.layers(inConfig: config)
        XCTAssertEqual(layers["secret"], ["base"])
        XCTAssertEqual(layers["shortcut"], ["secret"])
        XCTAssertEqual(layers["pool"], ["other", "secret"])
        XCTAssertEqual(layers["joined"], ["shortcut", "other"])
        XCTAssertEqual(layers["tuned"], ["secret"])
        XCTAssertNil(layers["folder"], "a local path is not a remote")
        XCTAssertNil(layers["other"])
    }

    func testEverythingBuiltOnALockedRemoteIsLockedAndNothingUnderIt() {
        let state = state(locked: ["secret"])
        for name in ["secret", "shortcut", "pool", "joined", "tuned"] {
            XCTAssertTrue(state.isLocked(name, now: now), name)
        }
        for name in ["base", "other", "folder", "unknown"] {
            XCTAssertFalse(state.isLocked(name, now: now), name)
        }
    }

    func testALayerSeenOnlyInTheLiveConfigStillCounts() {
        var state = RemoteLockdownState()
        state.locked = ["secret"]
        XCTAssertTrue(state.isLocked("added-since", live: ["added-since": ["secret"]], now: now))
    }

    func testDevicePrefixedAndBareNamesAreTheSameRemote() {
        var state = RemoteLockdownState()
        state.locked = ["__device_ABC-123__Vault"]
        state.layers = ["peek": ["Vault"]]
        XCTAssertTrue(state.isLocked("Vault", now: now))
        XCTAssertTrue(state.isLocked("peek", now: now))
    }

    func testACycleOfLayersEnds() {
        var state = RemoteLockdownState()
        state.locked = ["z"]
        state.layers = ["a": ["b"], "b": ["a"]]
        XCTAssertFalse(state.isLocked("a", now: now))
    }

    func testAnUnlockLastsOneTimeout() {
        var state = state(locked: ["secret"])
        state.timeoutSeconds = LockTimeout.fiveMinutes.rawValue
        state.unlock("secret", now: now)
        XCTAssertFalse(state.isLocked("shortcut", now: now.addingTimeInterval(299)))
        XCTAssertTrue(state.isLocked("shortcut", now: now.addingTimeInterval(300)))
        XCTAssertEqual(state.nextExpiry(now: now), now.addingTimeInterval(300))
        XCTAssertNil(state.nextExpiry(now: now.addingTimeInterval(301)))
    }

    func testUnlockingALayeredRemoteUnlocksWhatGuardsIt() {
        var state = state(locked: ["secret", "shortcut"])
        state.unlock("secret", now: now)
        XCTAssertFalse(state.isLocked("secret", now: now))
        XCTAssertTrue(state.isLocked("shortcut", now: now), "its own lockdown still holds")
        state.unlock("shortcut", now: now)
        XCTAssertFalse(state.isLocked("shortcut", now: now))
        state.lockAgain("shortcut")
        XCTAssertTrue(state.isLocked("secret", now: now))
    }

    func testAClockSetBackAFewMinutesCannotStretchAShortUnlock() {
        var state = state(locked: ["secret"])
        state.timeoutSeconds = LockTimeout.fiveMinutes.rawValue
        state.unlock("secret", now: now)
        XCTAssertTrue(state.isLocked("secret", now: now.addingTimeInterval(-600)))
    }

    func testSettingTheClockBackDoesNotKeepAnUnlockOpen() {
        var state = state(locked: ["secret"])
        state.timeoutSeconds = LockTimeout.oneHour.rawValue
        state.unlock("secret", now: now)
        XCTAssertTrue(state.isLocked("secret", now: now.addingTimeInterval(-86_400)))
    }

    func testAnythingLockedCountsUntilAllAreUnlocked() {
        var state = state(locked: ["secret", "base"])
        XCTAssertTrue(state.anyLocked(now: now))
        state.unlock("base", now: now)
        XCTAssertTrue(state.anyLocked(now: now))
        state.unlock("secret", now: now)
        XCTAssertFalse(state.anyLocked(now: now))
        XCTAssertTrue(state.anyLocked(now: now.addingTimeInterval(7_200)))
        XCTAssertFalse(RemoteLockdownState().anyLocked(now: now))
    }

    func testOnlyTheNamedAccountSurvivesInAPasswordFile() {
        let file = "web:$2a$04$aaa\nenter-space:$2a$04$bbb\nenter-space-2:$2a$04$ccc\n\nold:$2a$04$ddd\n"
        XCTAssertEqual(RemoteLockdownState.htpasswd(file, keepingOnly: "enter-space"), "enter-space:$2a$04$bbb\n")
        XCTAssertEqual(RemoteLockdownState.htpasswd("web:x\n", keepingOnly: "enter-space"), "")
    }

    func testARenameCarriesTheLockAndItsWrappers() {
        var state = state(locked: ["secret"])
        state.rename("secret", to: "vault")
        for name in ["vault", "shortcut", "tuned"] {
            XCTAssertTrue(state.isLocked(name, now: now), name)
        }
        XCTAssertFalse(state.isLocked("secret", now: now))
        state.forget("vault")
        XCTAssertFalse(state.isLocked("shortcut", now: now))
    }

    func testChangingLockdownAndLockingAllEndUnlocks() {
        var state = state(locked: ["secret"])
        state.unlock("secret", now: now)
        state.lockAll()
        XCTAssertTrue(state.isLocked("secret", now: now))
        state.unlock("secret", now: now)
        state.setLockdown(true, for: "secret")
        XCTAssertTrue(state.isLocked("secret", now: now))
        state.setLockdown(false, for: "secret")
        XCTAssertFalse(state.isLocked("secret", now: now))
    }
}

final class RemoteLockdownStorageTests: XCTestCase {
    private final class Memory: @unchecked Sendable {
        var secure: Data?
        var mirror: Data?
        var secureReadable = true
        var secureWritable = true
    }

    private func lockdown(_ memory: Memory) -> RemoteLockdown {
        RemoteLockdown(storage: .init(
            readSecure: { memory.secureReadable ? memory.secure : nil },
            writeSecure: { if memory.secureWritable { memory.secure = $0 }; return memory.secureWritable },
            readMirror: { memory.mirror },
            writeMirror: { memory.mirror = $0 }), cacheLifetime: 0)
    }

    func testAnUnreadableSecureStoreLeavesLockedRemotesLocked() {
        let memory = Memory()
        let store = lockdown(memory)
        store.update { $0.setLockdown(true, for: "secret"); $0.layers = ["peek": ["secret"]] }
        store.update { $0.unlock("secret", now: Date()) }
        XCTAssertFalse(store.isLocked("peek"))
        memory.secureReadable = false
        XCTAssertTrue(store.isLocked("secret"))
        XCTAssertTrue(store.isLocked("peek"))
    }

    func testEditingOrDeletingTheMirrorCannotUnlock() {
        let memory = Memory()
        let store = lockdown(memory)
        store.update { $0.setLockdown(true, for: "secret") }
        memory.mirror = nil
        XCTAssertTrue(store.isLocked("secret"))
        var forged = RemoteLockdownState()
        forged.locked = ["secret"]
        forged.unlockedUntil = ["secret": Date().addingTimeInterval(60)]
        memory.mirror = try? JSONEncoder().encode(forged)
        XCTAssertTrue(store.isLocked("secret"), "the mirror grants no unlock")
    }

    func testTheMirrorNeverHoldsAnUnlock() throws {
        let memory = Memory()
        let store = lockdown(memory)
        store.update { $0.setLockdown(true, for: "secret"); $0.unlock("secret", now: Date()) }
        let mirrored = try JSONDecoder().decode(RemoteLockdownState.self, from: XCTUnwrap(memory.mirror))
        XCTAssertTrue(mirrored.unlockedUntil.isEmpty)
    }

    func testAChangeThatCannotBeKeptIsReportedAndNotApplied() {
        let memory = Memory()
        let store = lockdown(memory)
        memory.secureWritable = false
        XCTAssertFalse(store.update { $0.setLockdown(true, for: "secret") })
        XCTAssertFalse(store.isLocked("secret"))
        XCTAssertNil(memory.mirror)
    }
}

#if !os(tvOS)
/// Authentication and the effects of a lock are stubs.
@MainActor
final class RemoteLockdownControllerTests: XCTestCase {
    private final class Box: @unchecked Sendable {
        var secure: Data?
        var mirror: Data?
        var allow = true
        var prompts = 0
        var enforced: [[String]] = []
    }

    private func controller(_ box: Box) -> RemoteLockdownController {
        let lockdown = RemoteLockdown(storage: .init(
            readSecure: { box.secure }, writeSecure: { box.secure = $0; return true },
            readMirror: { box.mirror }, writeMirror: { box.mirror = $0 }), cacheLifetime: 0)
        return RemoteLockdownController(
            lockdown: lockdown,
            authenticate: { _ in box.prompts += 1; return box.allow },
            layers: { ["peek": ["secret"]] },
            enforce: { box.enforced.append($0) })
    }

    func testOnOffAndUnlockNeedThePersonAndLockingDoesNot() async {
        let box = Box()
        let controller = controller(box)
        box.allow = false
        var done = await controller.setLockdown(true, for: "secret")
        XCTAssertFalse(done)
        XCTAssertFalse(controller.isGuarded("secret"))
        box.allow = true
        done = await controller.setLockdown(true, for: "secret")
        XCTAssertTrue(done)
        XCTAssertTrue(controller.isLocked("peek"))
        XCTAssertEqual(box.enforced.last, ["peek", "secret"])

        box.allow = false
        done = await controller.unlock("peek")
        XCTAssertFalse(done)
        XCTAssertTrue(controller.isLocked("secret"))
        done = await controller.setLockdown(false, for: "secret")
        XCTAssertFalse(done)
        box.allow = true
        done = await controller.unlock("peek")
        XCTAssertTrue(done)
        XCTAssertFalse(controller.isLocked("secret"))
        XCTAssertEqual(box.enforced.last, [])

        let prompts = box.prompts
        controller.lockNow("peek")
        XCTAssertTrue(controller.isLocked("secret"))
        controller.lockAll()
        XCTAssertEqual(box.prompts, prompts, "locking never asks")
    }

    func testUnlockingALibrarysStorageAsksOnceAndLeavesTheRestLocked() async {
        let box = Box()
        let controller = controller(box)
        for name in ["secret", "photos", "elsewhere"] {
            await controller.setLockdown(true, for: name)
        }
        let prompts = box.prompts
        let done = await controller.unlock(allOf: ["peek", "photos", "open"])
        XCTAssertTrue(done)
        XCTAssertEqual(box.prompts, prompts + 1)
        XCTAssertFalse(controller.isLocked("secret"))
        XCTAssertFalse(controller.isLocked("photos"))
        XCTAssertTrue(controller.isLocked("elsewhere"))
        box.allow = false
        controller.lockAll()
        let refused = await controller.unlock(allOf: ["peek", "photos"])
        XCTAssertFalse(refused)
        XCTAssertTrue(controller.isLocked("photos"))
    }

    func testALibraryWithAnyLockedStorageIsLocked() async {
        let box = Box()
        let controller = controller(box)
        XCTAssertFalse(MediaLibraryLockdown.isLocked(.theater, controller: controller))
        let saved = MediaLibraryLockdown.savedRemotes(.theater)
        await controller.setLockdown(true, for: "secret")
        XCTAssertEqual(MediaLibraryLockdown.isLocked(.theater, controller: controller),
                       saved.contains { controller.isLocked($0) })
    }

    func testUnlockAllAsksOnceAndOpensEverything() async {
        let box = Box()
        let controller = controller(box)
        await controller.setLockdown(true, for: "secret")
        await controller.setLockdown(true, for: "other")
        XCTAssertTrue(controller.anyLocked)
        let prompts = box.prompts
        let done = await controller.unlockAll()
        XCTAssertTrue(done)
        XCTAssertEqual(box.prompts, prompts + 1)
        XCTAssertFalse(controller.anyLocked)
    }

    func testOnlyALongerTimeoutNeedsThePerson() async {
        let box = Box()
        let controller = controller(box)
        await controller.setLockdown(true, for: "secret")
        box.allow = false
        var done = await controller.setTimeout(.oneMinute)
        XCTAssertTrue(done)
        done = await controller.setTimeout(.oneHour)
        XCTAssertFalse(done)
        XCTAssertEqual(controller.timeout, .oneMinute)
    }
}
#endif

/// Shortcuts' file operations, over a stub that records what got through.
final class IntentLockdownTests: XCTestCase {
    private final class Recorder: IntentFileOperating, @unchecked Sendable {
        var calls: [String] = []
        func ensureReady() async throws {}
        func copy(srcRemote: String, srcPath: String, dstRemote: String, dstPath: String) async throws { calls.append("copy") }
        func move(srcRemote: String, srcPath: String, dstRemote: String, dstPath: String) async throws { calls.append("move") }
        func deleteFile(remote: String, path: String) async throws { calls.append("delete") }
        func mkdir(remote: String, path: String) async throws { calls.append("mkdir") }
        func upload(remote: String, destinationPath: String, sourceFile: URL) async throws { calls.append("upload") }
        func download(remote: String, path: String, to destination: URL) async throws { calls.append("download") }
        func publicLink(remote: String, path: String, expire: String?) async throws -> String { calls.append("link"); return "" }
        func writeText(remote: String, path: String, text: String) async throws { calls.append("write") }
        func sizeOf(remote: String, path: String) async throws -> (count: Int, bytes: Int64) { calls.append("size"); return (0, 0) }
        func fileInfo(remote: String, path: String) async throws -> (size: Int64, modTime: Date?, isDir: Bool)? { calls.append("info"); return nil }
        func flatSizeTree(remote: String, path: String) async throws -> [(path: String, bytes: Int64)] { calls.append("tree"); return [] }
        func remoteSHA256(remote: String, path: String) async throws -> String? { calls.append("hash"); return nil }
    }

    override func tearDown() {
        IntentLockdown.isLocked = IntentLockdown.defaultIsLocked
        super.tearDown()
    }

    private func everyOperation(_ ops: any IntentFileOperating, remote: String, other: String) async -> Int {
        let url = URL(fileURLWithPath: "/dev/null")
        let attempts: [() async throws -> Void] = [
            { try await ops.copy(srcRemote: remote, srcPath: "a", dstRemote: other, dstPath: "b") },
            { try await ops.copy(srcRemote: other, srcPath: "a", dstRemote: remote, dstPath: "b") },
            { try await ops.move(srcRemote: remote, srcPath: "a", dstRemote: other, dstPath: "b") },
            { try await ops.deleteFile(remote: remote, path: "a") },
            { try await ops.mkdir(remote: remote, path: "a") },
            { try await ops.upload(remote: remote, destinationPath: "a", sourceFile: url) },
            { try await ops.download(remote: remote, path: "a", to: url) },
            { _ = try await ops.publicLink(remote: remote, path: "a", expire: nil) },
            { try await ops.writeText(remote: remote, path: "a", text: "") },
            { _ = try await ops.sizeOf(remote: remote, path: "a") },
            { _ = try await ops.fileInfo(remote: remote, path: "a") },
            { _ = try await ops.flatSizeTree(remote: remote, path: "a") },
            { _ = try await ops.remoteSHA256(remote: remote + ":", path: "a") },
        ]
        var refused = 0
        for attempt in attempts {
            do { try await attempt() } catch { refused += 1 }
        }
        return refused
    }

    func testEveryFileOperationIsRefusedForALockedRemoteAndNoneReachesIt() async {
        IntentLockdown.isLocked = { $0 == "vault" }
        let recorder = Recorder()
        let refused = await everyOperation(LockdownFileOperations(base: recorder), remote: "vault", other: "open")
        XCTAssertEqual(refused, 13)
        XCTAssertEqual(recorder.calls, [])
    }

    func testOpenStorageIsUnaffected() async {
        IntentLockdown.isLocked = { $0 == "vault" }
        let recorder = Recorder()
        let refused = await everyOperation(LockdownFileOperations(base: recorder), remote: "open", other: "open2")
        XCTAssertEqual(refused, 0)
        XCTAssertEqual(recorder.calls.count, 13)
    }
}

/// What lockdown keeps out of the local browser and out of search.
final class LockdownVisibilityTests: XCTestCase {
    override func tearDown() {
        SpotlightIndexPolicy.isInLockdown = SpotlightIndexPolicy.defaultIsInLockdown
        super.tearDown()
    }

    func testConfigFilesAndTheirCopiesAreRecognized() {
        for name in ["rclone.conf", "RClone.Conf", "rclone.conf.bak", "old-rclone.conf", "rclone-2026.conf"] {
            XCTAssertTrue(LocalFilesLogic.holdsConfig(name: name, isDirectory: false), name)
        }
        XCTAssertTrue(LocalFilesLogic.holdsConfig(name: "backups", isDirectory: true))
        for name in ["notes.conf", "rclone.log", "backups.txt", "photo.jpg"] {
            XCTAssertFalse(LocalFilesLogic.holdsConfig(name: name, isDirectory: false), name)
        }
        XCTAssertFalse(LocalFilesLogic.holdsConfig(name: "Documents", isDirectory: true))
    }

    func testAListingLeavesThemOutOnlyWhenAsked() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("lockdown-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder.appendingPathComponent("backups"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        for name in ["rclone.conf", "notes.txt"] {
            try Data().write(to: folder.appendingPathComponent(name))
        }
        XCTAssertEqual(try LocalFilesLogic.listEntries(at: folder, hidingConfig: true).map(\.name), ["notes.txt"])
        XCTAssertEqual(Set(try LocalFilesLogic.listEntries(at: folder, hidingConfig: false).map(\.name)),
                       ["rclone.conf", "notes.txt", "backups"])
    }

    @MainActor func testOnlyTheGitCopiesFolderIsKeptOutWithThem() {
        let name = LocalFilesLogic.mirrorsFolderName
        XCTAssertEqual(GitMirrorManager.defaultLocalDestination(remoteName: "r", remoteFolder: "f")
            .deletingLastPathComponent().deletingLastPathComponent().lastPathComponent, name)
        XCTAssertTrue(LocalFilesLogic.isKeptOut(name: name, isDirectory: true, hidingConfig: false, hidingMirrors: true))
        XCTAssertFalse(LocalFilesLogic.isKeptOut(name: name, isDirectory: true, hidingConfig: true, hidingMirrors: false))
        XCTAssertFalse(LocalFilesLogic.isKeptOut(name: name, isDirectory: false, hidingConfig: false, hidingMirrors: true))
    }

    func testReadsWhichStorageHasGitCopies() throws {
        let suite = "lockdown-mirrors-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        XCTAssertEqual(LocalFilesLogic.savedMirrorRemotes(in: defaults), [])
        defaults.set(Data(#"[{"remoteName":"vault","remoteFolder":"repo"}]"#.utf8), forKey: "gitMirrors.v1")
        XCTAssertEqual(LocalFilesLogic.savedMirrorRemotes(in: defaults), ["vault"])
    }

    func testStorageInLockdownIsNeverIndexed() {
        let source = SpotlightSource(name: "vault", displayName: "Vault", type: "s3",
                                     localPath: nil, isEncrypted: false, isPrivate: false)
        SpotlightIndexPolicy.isInLockdown = { _ in true }
        XCTAssertFalse(SpotlightIndexPolicy.shouldIndexSource(source))
    }
}
