//
//  ICloudKVSGateTests.swift
//  EnterSpaceTests
//
//  Every KVS read and write is a synchronous XPC call to syncdefaultsd, and
//  syncdefaultsd stalls behind tccd. These pin what the gate promises when that
//  happens: the main thread stays free, background threads still get the real
//  store, nothing is lost, and an empty answer is never treated as "iCloud has
//  nothing", which is what would let a local copy overwrite a newer roamed one.
//
//  Hermetic: "the daemon" is an in-memory store whose reads block on a semaphore.
//

import XCTest
@testable import EnterSpace

/// Blocks reads while wedged, which parks the gate's probe the way a stuck
/// syncdefaultsd does. `LocalOnlyKVS` subclasses cannot have stored properties, so
/// the state is held per test here.
private final class WedgeableKVS: LocalOnlyKVS {
    final class State {
        private let lock = NSLock()
        private var wedged = false
        private var mainKeys: Set<String> = []
        private var writeCount = 0
        private let released = DispatchSemaphore(value: 0)

        var keysWrittenOnMain: Set<String> { lock.lock(); defer { lock.unlock() }; return mainKeys }
        var writes: Int { lock.lock(); defer { lock.unlock() }; return writeCount }
        func wedge() { lock.lock(); wedged = true; lock.unlock() }
        func release() {
            lock.lock()
            let wasWedged = wedged
            wedged = false
            lock.unlock()
            if wasWedged { for _ in 0..<8 { released.signal() } }
        }
        func waitIfWedged() {
            lock.lock()
            let isWedged = wedged
            lock.unlock()
            if isWedged { released.wait() }
        }
        func noteWrite(_ key: String) {
            lock.lock()
            writeCount += 1
            if Thread.isMainThread { mainKeys.insert(key) }
            lock.unlock()
        }
    }

    nonisolated(unsafe) static var state = State()

    var keysWrittenOnMain: Set<String> { Self.state.keysWrittenOnMain }
    var writes: Int { Self.state.writes }
    func wedge() { Self.state.wedge() }
    func release() { Self.state.release() }

    override func string(forKey aKey: String) -> String? {
        Self.state.waitIfWedged()
        return super.string(forKey: aKey)
    }

    override func put(_ value: Any?, _ key: String) {
        Self.state.noteWrite(key)
        super.put(value, key)
    }
}

@MainActor
final class ICloudKVSGateTests: XCTestCase {

    private var daemon: WedgeableKVS!

    override func setUp() {
        super.setUp()
        WedgeableKVS.state = .init()
        daemon = WedgeableKVS.make()
        ICloudKVSGate._resetHealthForTests()
        ICloudKVSGate.testLiveStore = daemon
    }

    override func tearDown() {
        // Reset first: a probe released after this finds no wedge to announce.
        ICloudKVSGate._resetHealthForTests()
        daemon.release()
        ICloudKVSGate._drainForTests()
        ICloudKVSGate.testLiveStore = nil
        ICloudKVSGate._resetHealthForTests()
        super.tearDown()
    }

    /// Makes the gate notice a wedge. Only the first check pays the bound.
    private func wedgeDaemon() {
        daemon.wedge()
        _ = NSUbiquitousKeyValueStore.gatedDefault
        XCTAssertTrue(ICloudKVSGate.shouldAvoidOnThisThread)
    }

    private func recoverAndWait(onRecovery: @escaping () -> Void = {}) {
        let recovered = expectation(
            forNotification: NSUbiquitousKeyValueStore.didChangeExternallyNotification, object: daemon
        ) { _ in
            onRecovery()
            return true
        }
        daemon.release()
        wait(for: [recovered], timeout: 10)
    }

    // MARK: - Test host

    func testLocalOnlyStoresKeepSeparateValuesAndForgetThemOnDeinit() {
        let first = InMemoryKVS.make()
        let second = InMemoryKVS.make()
        first.set("a", forKey: "k")
        first.set(true, forKey: "flag")
        XCTAssertEqual(first.string(forKey: "k"), "a")
        XCTAssertTrue(first.bool(forKey: "flag"))
        XCTAssertNil(second.string(forKey: "k"))
        XCTAssertEqual(first.dictionaryRepresentation.count, 2)
        first.removeObject(forKey: "k")
        XCTAssertNil(first.string(forKey: "k"))
        weak var gone: InMemoryKVS?
        autoreleasepool {
            let temporary = InMemoryKVS.make()
            temporary.set("x", forKey: "k")
            gone = temporary
        }
        XCTAssertNil(gone)
    }

    func testATestHostNeverGetsAStoreThatTalksToTheDaemon() {
        ICloudKVSGate.testLiveStore = nil
        XCTAssertTrue(ICloudKVSGate.isXCTestProcess)
        XCTAssertTrue(NSUbiquitousKeyValueStore.gatedDefault is LocalOnlyKVS)
        XCTAssertTrue(ICloudKVSGate.authoritative is LocalOnlyKVS)
        XCTAssertTrue(ICloudKVSGate.store is LocalOnlyKVS)
        XCTAssertFalse(ICloudKVSGate.shouldAvoidOnThisThread)
    }

    // MARK: - Healthy daemon

    func testAnAnsweringDaemonIsUsedDirectly() {
        XCTAssertTrue(NSUbiquitousKeyValueStore.gatedDefault === daemon)
        var ran = false
        ICloudKVSGate.whenResponsive { ran = true }
        XCTAssertTrue(ran, "with a healthy daemon the work runs in line, as it always did")
    }

    // MARK: - Wedged daemon

    func testTheMainThreadStaysFreeOfAWedgedDaemon() {
        daemon.wedge()
        let first = Date()
        let store = NSUbiquitousKeyValueStore.gatedDefault
        XCTAssertFalse(store === daemon)
        XCTAssertNil(store.string(forKey: "anything"))
        XCTAssertLessThan(Date().timeIntervalSince(first), 5, "bounded, not until the daemon recovers")

        let later = Date()
        for _ in 0..<50 { _ = NSUbiquitousKeyValueStore.gatedDefault.string(forKey: "anything") }
        XCTAssertLessThan(Date().timeIntervalSince(later), 0.9, "only the first check of a wedge pays the bound")
    }

    func testABackgroundThreadStillGetsTheRealStoreDuringAWedge() {
        wedgeDaemon()
        let answered = expectation(description: "background answer")
        let expected = ObjectIdentifier(daemon)
        DispatchQueue.global().async {
            XCTAssertEqual(ObjectIdentifier(NSUbiquitousKeyValueStore.gatedDefault), expected)
            XCTAssertFalse(ICloudKVSGate.shouldAvoidOnThisThread)
            XCTAssertTrue(ICloudKVSGate.daemonIsSilent, "work the server waits on can still ask")
            answered.fulfill()
        }
        wait(for: [answered], timeout: 5)
    }

    func testAuthoritativeIgnoresAWedge() {
        wedgeDaemon()
        XCTAssertTrue(ICloudKVSGate.authoritative === daemon,
                      "the rclone.conf write path must see the real KVS tier or wait for it")
    }

    func testWritesAreHeldThenLandOffMainBeforeObserversHearOfRecovery() {
        daemon.set("stale", forKey: "removed")
        wedgeDaemon()
        let writesBeforeWedge = daemon.writes

        let store = NSUbiquitousKeyValueStore.gatedDefault
        store.set("first", forKey: "k")
        store.set("last", forKey: "k")
        store.removeObject(forKey: "removed")
        store.set(Int64(7), forKey: "number")
        XCTAssertTrue(store.synchronize())

        XCTAssertEqual(store.string(forKey: "k"), "last", "a set-then-get in one pass still reads back")
        XCTAssertEqual(daemon.writes, writesBeforeWedge, "nothing reaches a daemon that is not answering")

        var seenByObserver: String?
        let daemon = daemon!
        recoverAndWait { seenByObserver = daemon.object(forKey: "k") as? String }

        XCTAssertEqual(seenByObserver, "last", "observers re-read on this event, so writes must land first")
        XCTAssertNil(daemon.object(forKey: "removed"))
        XCTAssertEqual(daemon.longLong(forKey: "number"), 7)
        XCTAssertTrue(daemon.keysWrittenOnMain.isDisjoint(with: ["k", "number"]),
                      "held writes go out on the KVS queue; a wedge could return at any moment")
        XCTAssertTrue(NSUbiquitousKeyValueStore.gatedDefault === daemon, "back to the real store")
    }

    func testRecoveryAnnouncesEveryKeySoEachObserverReReadsItsOwn() {
        daemon.set("x", forKey: "enter-space-favorites")
        wedgeDaemon()
        var keys: [String] = []
        let recovered = expectation(
            forNotification: NSUbiquitousKeyValueStore.didChangeExternallyNotification, object: daemon
        ) { note in
            keys = note.userInfo?[NSUbiquitousKeyValueStoreChangedKeysKey] as? [String] ?? []
            return true
        }
        daemon.release()
        wait(for: [recovered], timeout: 10)
        XCTAssertTrue(keys.contains("enter-space-favorites"))
    }

    func testReadModifyWriteWorkWaitsForAnAnswerAndRunsInOrderBeforeObservers() {
        wedgeDaemon()
        var order: [String] = []
        ICloudKVSGate.whenResponsive { order.append("first") }
        ICloudKVSGate.whenResponsive { order.append("second") }
        XCTAssertEqual(order, [], "an empty read would turn this work into overwriting iCloud")

        recoverAndWait { order.append("observers") }
        XCTAssertEqual(order, ["first", "second", "observers"])
    }

    // MARK: - Protections an empty read must not get past

    func testABootstrapPublishDoesNotTakeASilentDaemonForAnEmptyICloud() {
        wedgeDaemon()
        let writes = daemon.writes
        MediaSourceRoaming.bootstrapPublishIfUnpublished([.init(remote: "r", path: "p")], domain: .photos)
        MediaSourceRoaming.publish([.init(remote: "r", path: "p")], domain: .theater)
        XCTAssertEqual(daemon.writes, writes)
        // tearDown drops the queued work: running it would write to the App Group.
    }

    func testAKEKIsNotMintedWhileTheDaemonIsSilent() throws {
        let purpose = StableLocalDBKEK.Purpose.backupCatalog
        try XCTSkipIf(UserDefaults.appGroup.string(forKey: purpose.keychainKey) != nil,
                      "this host's App Group already holds the key, so resolve never gets to KVS")
        let keychain = KeychainManager.TestKeychainStore()
        KeychainManager.testStore = keychain
        defer { KeychainManager.testStore = nil }

        wedgeDaemon()
        XCTAssertEqual(StableLocalDBKEK.resolve(for: purpose), .unavailable,
                       "a key on a paired device may still exist; replacing it would orphan its data")
        XCTAssertNil(UserDefaults.appGroup.string(forKey: purpose.keychainKey))
    }

    func testAReconcilePassIsSkippedAndTheWorkingCopyKept() throws {
        let box = try ConfigSandbox()
        defer { box.uninstall(); HermeticRclone.shared.reloadConfig() }
        let rclone = Rclone.getInstance()
        XCTAssertTrue(rclone.updateConfig(conf(["a", "b"]), intent: .creating(["a", "b"])))
        let working = box.read(box.workingCopy)
        let generation = box.diskGen
        let keychain = box.keychainConf

        // From here the sandbox's KVS tier is unreachable, as in a wedge.
        ICloudKVSGate.testStoreOverride = nil
        wedgeDaemon()

        XCTAssertFalse(rclone.updateConfig(), "no pass ran, so nothing changed")
        XCTAssertFalse(rclone.updateConfig(force: true))
        XCTAssertFalse(rclone.materializeConfigFromMasterIfAvailable())

        XCTAssertEqual(box.read(box.workingCopy), working)
        XCTAssertEqual(box.diskGen, generation)
        XCTAssertEqual(box.keychainConf, keychain)
    }
}
