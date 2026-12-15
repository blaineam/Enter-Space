//
//  ICloudKVSGate.swift
//  Enter Space
//
//  Centralized gate for `NSUbiquitousKeyValueStore.default`.
//
//  WHY THIS EXISTS
//  ---------------
//  Merely *accessing* `NSUbiquitousKeyValueStore.default` — even just reading
//  it as a stored property — causes the iCloud KVS daemon to evaluate the
//  signed-in Apple Account. On a fresh simulator with no Apple Account, that
//  raises the system-modal "Sign in to Apple Account" alert, which blocks the
//  entire UI behind it. This made live UI testing of the running app
//  impossible (build 863's prior agent could not drive the app for exactly
//  this reason and fell back to code-tracing, which produced fixes that did
//  not actually work on device).
//
//  A previous attempt gated only four call sites behind `-uiTestNoICloud`,
//  but there are ~38 accesses across the app/shared singletons (Rclone,
//  FavoritesManager, ServeManager, SharedData, PlaybackPositionStore,
//  VRProjectionStore, BookmarkManager, StableLocalDBKEK, etc.), many of which
//  are `static let` / `lazy var` evaluated at launch — so the modal still
//  appeared.
//
//  This gate funnels every access through ONE place. In production it returns
//  the real `.default` store and behaves identically. When the process was
//  launched with `-uiTestNoICloud` (UI-test / live-verification launches
//  only; production launches never pass it) it returns `nil` and the iCloud
//  KVS subsystem is never touched, so the modal never appears.
//
//  A SECOND JOB: THE MAIN THREAD MUST SURVIVE A WEDGED DAEMON
//  ----------------------------------------------------------
//  Every read and write on an `NSUbiquitousKeyValueStore` is a synchronous XPC
//  call to syncdefaultsd, even once the store has been used. Measured against a
//  stopped daemon on 2026-11-08: `string(forKey:)`, `dictionaryRepresentation`
//  and `set` all block for as long as the daemon does, on `.default` and on a
//  plain `NSUbiquitousKeyValueStore()` alike. Only merely obtaining `.default`,
//  and calling `init` on a subclass, stay out of the daemon. syncdefaultsd
//  itself asks tccd about every client message, so one slow answer from tccd
//  parks every KVS client on the Mac (seen: 70 daemon threads, an hour).
//
//  So on the main thread `gatedDefault` first checks, with a short bound, that
//  the daemon is answering. When it is, callers get the real store and nothing
//  about their behaviour changes. When it is not, they get a stand-in that
//  answers like a device iCloud has not reached yet: reads come back empty,
//  writes are held and sent, last value per key, when the daemon recovers.
//  Background threads always get the real store; they are allowed to wait.
//
//  Call-site guidance:
//    - For OPTIONAL-friendly sites, use `ICloudKVSGate.store` (an optional).
//    - For sites that need a concrete non-optional store and have a sensible
//      "do nothing" path under the flag, branch on `ICloudKVSGate.isSuppressed`.
//    - An empty read is only safe where "nothing in iCloud yet" is safe. A site
//      that would ACT on absence (mint a key, seed iCloud from a local copy, or
//      rewrite a whole list it just read) must check
//      `ICloudKVSGate.shouldAvoidOnThisThread`, or use `whenResponsive`.
//    - `authoritative` skips the health check for the rclone.conf write path,
//      whose generation arithmetic has to see the real KVS tier or wait for it.
//

import Foundation
import os

nonisolated enum ICloudKVSGate {

    /// True when the current process should NOT touch iCloud KVS at all
    /// (live-UI-test launches pass `-uiTestNoICloud`). Always false in
    /// production — the flag is never passed by the shipping app.
    static let isSuppressed: Bool =
        ProcessInfo.processInfo.arguments.contains("-uiTestNoICloud")
        || ESUITestMode.isActive

    /// True inside an XCTest host. The host runs under the production identity,
    /// whose KVS is the user's — and every one of their devices' — so a test must
    /// never reach it, and a host must not depend on syncdefaultsd to launch. A
    /// test that needs a store sets `testStoreOverride`.
    static let isXCTestProcess: Bool =
        ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
        || ProcessInfo.processInfo.environment["XCTestBundlePath"] != nil

    /// The shared iCloud key-value store, or `nil` when iCloud access is
    /// suppressed for live UI testing. Accessing this property does NOT touch
    /// `NSUbiquitousKeyValueStore.default` when suppressed, so the
    /// "Sign in to Apple Account" modal is never raised.
    static var store: NSUbiquitousKeyValueStore? {
        #if DEBUG
        if let testStore = testStoreOverride { return testStore }
        #endif
        if isSuppressed { return nil }
        return NSUbiquitousKeyValueStore.gatedDefault
    }

    /// The store for a process that must stay out of iCloud. It used to be a
    /// plain `NSUbiquitousKeyValueStore()`, which still reaches the daemon: test
    /// hosts hung behind it on 2026-11-08. Never `.default`, so it does not
    /// trigger the Apple-Account sign-in evaluation either.
    static let localOnly: NSUbiquitousKeyValueStore = LocalOnlyKVS.make()

    /// The stand-in main-thread callers get while the daemon is not answering.
    private static let deferred = DeferredWriteKVS.make()

    /// The real store with no health check. For a caller that must see the real
    /// value or wait for it, having decided that for itself.
    static var authoritative: NSUbiquitousKeyValueStore {
        #if DEBUG
        if let testStore = testStoreOverride { return testStore }
        #endif
        return usesLiveStore ? liveStore : localOnly
    }

    private static var usesLiveStore: Bool {
        #if DEBUG
        if testLiveStore != nil { return true }
        #endif
        // The user's "keep everything on this device" choice (onboarding or
        // Advanced settings) must also keep rclone.conf, its generation and
        // the playback positions out of iCloud key-value storage, not just
        // the Keychain items. Everything reaches KVS through this gate, so
        // the opt-out lives here: the in-memory store never leaves the process.
        return !isSuppressed && !isXCTestProcess && SharedData.iCloudSyncEnabled
    }

    private static var liveStore: NSUbiquitousKeyValueStore {
        #if DEBUG
        if let testLiveStore { return testLiveStore }
        #endif
        return NSUbiquitousKeyValueStore.default
    }

    #if DEBUG
    /// Unit tests only: a store every `gatedDefault` read and write goes to
    /// instead of iCloud. The test host runs under the production identity,
    /// whose KVS is the user's — and every one of their devices'.
    nonisolated(unsafe) static var testStoreOverride: NSUbiquitousKeyValueStore?

    /// Unit tests only: stands in for `.default` and switches the health check
    /// on, so a test can wedge "the daemon" with a store that does not return.
    nonisolated(unsafe) static var testLiveStore: NSUbiquitousKeyValueStore?

    static func _resetHealthForTests() { health.withLock { $0 = HealthState() } }
    /// Blocks until every queued KVS operation has run.
    static func _drainForTests() { queue.sync {} }
    #endif
}

extension NSUbiquitousKeyValueStore {
    /// Drop-in replacement for `NSUbiquitousKeyValueStore.default` that is
    /// safe under `-uiTestNoICloud`, inside a test host, and on the main thread
    /// while syncdefaultsd is wedged (see the file header). Otherwise it IS
    /// `.default`. Use this anywhere code previously said
    /// `NSUbiquitousKeyValueStore.default` and treated it as a concrete
    /// (non-optional) store, and fetch it where it is used: a store saved in a
    /// `static let` would keep whichever answer it got first.
    nonisolated static var gatedDefault: NSUbiquitousKeyValueStore {
        ICloudKVSGate.shouldAvoidOnThisThread
            ? ICloudKVSGate.deferredStore : ICloudKVSGate.authoritative
    }
}

// MARK: - Daemon health

nonisolated extension ICloudKVSGate {

    /// How long the main thread may wait to learn the daemon is answering. It
    /// answers in milliseconds when healthy, and only the first check of a wedge
    /// pays this: later ones return at once while that probe is still stuck.
    private static let responseBound: TimeInterval = 1.0
    /// How long an answer stands. Short, because a wedge that starts inside this
    /// window still blocks the next caller; it only has to stop a view body that
    /// reads KVS from paying for a thread hop every time.
    private static let answerLifetime: TimeInterval = 1.0

    private struct HealthState {
        var lastAnswer: Date?
        var probe: DispatchGroup?
        var wedged = false
        var heldWrites: [String: HeldValue] = [:]
        var heldSynchronize = false
        var drainScheduled = false
        var recoveryWork: [@MainActor () -> Void] = []
    }

    /// `Any` from a store write. Only ever handed to the live store.
    private struct HeldValue: @unchecked Sendable { let value: Any? }

    private static let health = OSAllocatedUnfairLock(initialState: HealthState())
    private static let queue = DispatchQueue(label: "es.icloud-kvs", qos: .userInitiated)
    private static let log = os.Logger(subsystem: "com.blainemiller.ReSpace", category: "ICloudKVSGate")

    fileprivate static var deferredStore: NSUbiquitousKeyValueStore { deferred }

    /// True when this thread should not make a KVS call right now: it is the
    /// main thread, and the daemon is not answering. Costs at most
    /// `responseBound`, once per wedge.
    static var shouldAvoidOnThisThread: Bool {
        #if DEBUG
        if testStoreOverride != nil { return false }
        #endif
        guard usesLiveStore, Thread.isMainThread else { return false }
        return !isResponsive
    }

    /// True on any thread when the daemon is not answering. For work a background
    /// thread could wait out but should not, because something depends on it
    /// finishing: reconciling rclone.conf stands between launch and the RC server.
    static var daemonIsSilent: Bool {
        #if DEBUG
        if testStoreOverride != nil { return false }
        #endif
        guard usesLiveStore else { return false }
        return !isResponsive
    }

    /// Whether syncdefaultsd answers within `responseBound`.
    private static var isResponsive: Bool {
        let check: DispatchGroup? = health.withLock { state in
            if !state.wedged, let last = state.lastAnswer,
               Date().timeIntervalSince(last) < answerLifetime { return nil }
            if let running = state.probe { return running }
            let group = DispatchGroup()
            group.enter()
            state.probe = group
            queue.async { runProbe(group) }
            return group
        }
        guard let check else { return true }
        if health.withLock({ $0.wedged }) { return false }
        if check.wait(timeout: .now() + responseBound) == .success { return true }
        let firstNotice: Bool = health.withLock { state in
            // The probe may have landed between the timeout and this lock.
            guard state.probe === check, !state.wedged else { return false }
            state.wedged = true
            return true
        }
        if firstNotice {
            log.fault("syncdefaultsd has not answered in \(LogRedaction.text(responseBound), privacy: .public)s; holding iCloud KVS writes and serving the main thread empty reads until it does")
            fputs("[ICloudKVSGate] syncdefaultsd not answering; deferring iCloud KVS on the main thread\n", stderr)
        }
        return !firstNotice && !health.withLock { $0.wedged }
    }

    private static func runProbe(_ group: DispatchGroup) {
        // Any read will do: every one is a round trip to the daemon. The key is
        // never written, so this reads nothing of the user's.
        _ = liveStore.string(forKey: "enter-space-kvs-gate-probe")
        let recovered: Bool = health.withLock { state in
            let wasWedged = state.wedged
            state.wedged = false
            state.probe = nil
            state.lastAnswer = Date()
            return wasWedged
        }
        group.leave()
        if recovered {
            // Writes first: an observer woken below must read them back, not the
            // value they replaced.
            drainHeldWrites()
            announceRecovery()
        }
    }

    /// Hand every caller that got an empty answer during the wedge the same event
    /// a real iCloud delivery raises. Each observer already re-reads and merges on
    /// that event, by key, with its generation and newest-wins rules intact.
    private static func announceRecovery() {
        log.notice("syncdefaultsd is answering again")
        fputs("[ICloudKVSGate] syncdefaultsd answering again\n", stderr)
        let keys = Array(liveStore.dictionaryRepresentation.keys)
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                let work = health.withLock { state in
                    defer { state.recoveryWork = [] }
                    return state.recoveryWork
                }
                work.forEach { $0() }
                NotificationCenter.default.post(
                    name: NSUbiquitousKeyValueStore.didChangeExternallyNotification,
                    object: liveStore,
                    userInfo: [
                        NSUbiquitousKeyValueStoreChangeReasonKey: NSUbiquitousKeyValueStoreServerChange,
                        NSUbiquitousKeyValueStoreChangedKeysKey: keys,
                    ])
            }
        }
    }

    /// A roaming blob that view bodies read, with a copy kept in the App Group for
    /// when the daemon is silent. Its absence there would change what a list shows
    /// rather than just delay an update.
    static func dataFallingBackToAppGroup(forKey key: String) -> Data? {
        let group = UserDefaults(suiteName: ESAppGroup.id)
        let kvs = NSUbiquitousKeyValueStore.gatedDefault
        kvs.synchronize()
        if shouldAvoidOnThisThread { return group?.data(forKey: key) }
        guard let data = kvs.data(forKey: key) else { return nil }
        if group?.data(forKey: key) != data { group?.set(data, forKey: key) }
        return data
    }

    /// Run `body` now, or once the daemon answers again. For read-modify-write
    /// work, which an empty read would turn into overwriting iCloud with a
    /// shorter list. Queued work runs in order on the main thread, and does not
    /// outlive the process: the next launch starts from what iCloud holds.
    @MainActor static func whenResponsive(_ body: @escaping @MainActor () -> Void) {
        guard shouldAvoidOnThisThread else { body(); return }
        health.withLock { $0.recoveryWork.append(body) }
    }

    /// `whenResponsive` for code that is not on the main actor. Runs in line on the
    /// caller's thread, or on the main thread after recovery.
    static func runWhenResponsive(_ body: @escaping @Sendable () -> Void) {
        guard shouldAvoidOnThisThread else { body(); return }
        health.withLock { $0.recoveryWork.append { body() } }
    }

    fileprivate static func holdWrite(_ value: Any?, forKey key: String) {
        health.withLock { state in
            state.heldWrites[key] = HeldValue(value: value)
            state.heldSynchronize = true
        }
        scheduleDrain()
    }

    fileprivate static func holdSynchronize() {
        health.withLock { $0.heldSynchronize = true }
        scheduleDrain()
    }

    /// Sends held writes from the KVS queue, which stays parked behind the stuck
    /// probe until the daemon answers. One block at a time, last value per key,
    /// so a long wedge costs a small dictionary rather than a growing backlog.
    private static func scheduleDrain() {
        let schedule: Bool = health.withLock { state in
            guard !state.drainScheduled else { return false }
            state.drainScheduled = true
            return true
        }
        guard schedule else { return }
        queue.async { drainHeldWrites() }
    }

    /// Runs on `queue` only.
    private static func drainHeldWrites() {
        let (writes, sync) = health.withLock { state in
            defer {
                state.heldWrites = [:]
                state.heldSynchronize = false
                state.drainScheduled = false
            }
            return (state.heldWrites, state.heldSynchronize)
        }
        let store = liveStore
        for (key, held) in writes {
            if let value = held.value {
                store.set(value, forKey: key)
            } else {
                store.removeObject(forKey: key)
            }
        }
        if sync { store.synchronize() }
    }
}

// MARK: - Stand-in stores

/// An `NSUbiquitousKeyValueStore` answered entirely from memory. Nothing it holds
/// reaches iCloud or outlives the process.
///
/// Create one with `make()`, never `init()`. `-[NSUbiquitousKeyValueStore init]`
/// opens a connection to syncdefaultsd and messages it, which does not block the
/// caller but does queue behind whatever the daemon is stuck on: one test host
/// left 69 of those on a wedged daemon. So `make()` stops at `alloc`, and because
/// no initializer runs, neither this class nor a subclass may have stored
/// properties: values live in a side table.
nonisolated class LocalOnlyKVS: NSUbiquitousKeyValueStore {
    private static let table = OSAllocatedUnfairLock<[ObjectIdentifier: [String: Any]]>(uncheckedState: [:])

    static func make() -> Self {
        let allocated = (self as AnyObject).perform(NSSelectorFromString("alloc"))!.takeRetainedValue()
        return unsafeDowncast(allocated, to: self)
    }

    deinit {
        let id = ObjectIdentifier(self)
        Self.table.withLockUnchecked { $0[id] = nil }
    }

    private func get(_ key: String) -> Any? {
        let id = ObjectIdentifier(self)
        return Self.table.withLockUnchecked { $0[id]?[key] }
    }

    /// Every write funnels here.
    func put(_ value: Any?, _ key: String) {
        let id = ObjectIdentifier(self)
        Self.table.withLockUnchecked { table in
            table[id, default: [:]][key] = value
        }
    }

    override func object(forKey aKey: String) -> Any? { get(aKey) }
    override func set(_ anObject: Any?, forKey aKey: String) { put(anObject, aKey) }
    override func removeObject(forKey aKey: String) { put(nil, aKey) }
    override func string(forKey aKey: String) -> String? { get(aKey) as? String }
    override func array(forKey aKey: String) -> [Any]? { get(aKey) as? [Any] }
    override func dictionary(forKey aKey: String) -> [String: Any]? { get(aKey) as? [String: Any] }
    override func data(forKey aKey: String) -> Data? { get(aKey) as? Data }
    override func longLong(forKey aKey: String) -> Int64 { (get(aKey) as? NSNumber)?.int64Value ?? 0 }
    override func double(forKey aKey: String) -> Double { (get(aKey) as? NSNumber)?.doubleValue ?? 0 }
    override func bool(forKey aKey: String) -> Bool { (get(aKey) as? NSNumber)?.boolValue ?? false }
    override func set(_ aString: String?, forKey aKey: String) { put(aString, aKey) }
    override func set(_ aData: Data?, forKey aKey: String) { put(aData, aKey) }
    override func set(_ anArray: [Any]?, forKey aKey: String) { put(anArray, aKey) }
    override func set(_ aDictionary: [String: Any]?, forKey aKey: String) { put(aDictionary, aKey) }
    override func set(_ value: Int64, forKey aKey: String) { put(NSNumber(value: value), aKey) }
    override func set(_ value: Double, forKey aKey: String) { put(NSNumber(value: value), aKey) }
    override func set(_ value: Bool, forKey aKey: String) { put(NSNumber(value: value), aKey) }
    override var dictionaryRepresentation: [String: Any] {
        let id = ObjectIdentifier(self)
        return Self.table.withLockUnchecked { $0[id] ?? [:] }
    }
    override func synchronize() -> Bool { true }
}

/// What the main thread talks to during a wedge: its own writes read back, so a
/// set-then-get in one pass still works, and they are also held for the daemon.
private nonisolated final class DeferredWriteKVS: LocalOnlyKVS {
    override func put(_ value: Any?, _ key: String) {
        super.put(value, key)
        ICloudKVSGate.holdWrite(value, forKey: key)
    }

    override func synchronize() -> Bool {
        ICloudKVSGate.holdSynchronize()
        return true
    }
}
