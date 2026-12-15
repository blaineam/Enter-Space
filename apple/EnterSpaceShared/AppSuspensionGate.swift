//
//  AppSuspensionGate.swift
//  Enter Space
//
//  0xdead10cc defence.
//
//  iOS SIGKILLs a process that is holding a file or SQLite lock on a file in a
//  SHARED (App Group) container at the moment it suspends. `media-index.sqlite`
//  lives in the App Group so the widgets, the share sheet and the File Provider
//  can read it, which puts EVERY write transaction inside that window. The kill
//  arrives as RUNNINGBOARD code 0xdead10cc, which is indistinguishable from a
//  crash to App Review — it is what rejected 6.1.8 (1027) with "the app crashed
//  after the initial launch".
//
//  The device log put it exactly here:
//
//      sqlite3_step
//      MediaIndexStore.refreshSearchText(itemID:filename:)
//      closure #4 in MediaIndexStore.importSlice(_:sourceID:)
//      EncryptedSQLiteStore.withTransaction(_:)        <- BEGIN IMMEDIATE
//      RemoteSliceCache.pull(sourceKey:remote:sourcePath:apply:)
//      PhotosLibraryCoordinator.pullRemoteCache(only:)
//
//  A foreground pull starts, the user switches away seconds later, and the
//  write lock is still held when the process suspends. It is NOT a memory or
//  disk-write kill — 6.1.8 read the same RunningBoard terminations as disk
//  writes and batched the FTS refreshes into ONE transaction, which lengthened
//  the lock hold and widened the very window that was killing us.
//
//  Two halves, and a long write loop wants both:
//
//    - `isSuspending` is the STOP signal. A chunked loop checks it at a chunk
//      boundary — between COMMIT and the next BEGIN — and bails, so a lock is
//      never held into suspension. Every loop that bails must be resumable.
//    - `withAssertion` buys the standard background runway, so work already
//      under way reaches that boundary and COMMITs instead of being cut off
//      mid-transaction.
//
//  Other platforms have no such kill: `isSuspending` is always false there and
//  `withAssertion` is a straight pass-through.
//

import Foundation

#if os(iOS)
import UIKit
#endif

public enum AppSuspensionGate {

    /// nonisolated for the same reason as the members below — under
    /// SWIFT_DEFAULT_ACTOR_ISOLATION = MainActor even the lock itself becomes
    /// MainActor-isolated, which makes the whole type unusable off the main actor.
    private nonisolated static let lock = NSLock()

    /// nonisolated(unsafe): every access goes through `lock`.
    private nonisolated(unsafe) static var suspending = false
    private nonisolated(unsafe) static var installed = false
    private nonisolated(unsafe) static var releasePending = false

    /// True from `didEnterBackground` (or an expired background runway) until
    /// the next `willEnterForeground`.
    ///
    /// Readable from ANY thread by design — it is the one thing a background
    /// write loop needs, and making it await an actor hop would defeat the
    /// purpose of checking it between chunks.
    // `nonisolated` on every member, deliberately.
    //
    // Some targets build with SWIFT_DEFAULT_ACTOR_ISOLATION = MainActor, which
    // silently makes these MainActor-isolated and breaks the contract three
    // lines up: a background write loop checks `isSuspending` BETWEEN a COMMIT
    // and the next BEGIN, and an actor hop there would defeat the entire point
    // — the lock would still be held across the await. It also fails to build:
    //     Main actor-isolated static property 'isSuspending' can not be
    //     referenced on a nonisolated actor instance
    // (Xcode Cloud #1029, Archive - tvOS). Every member below is either
    // lock-guarded or hops to MainActor itself where it touches UIKit, so
    // stating nonisolated restores the intent and makes it immune to whatever
    // a target's default isolation happens to be.

    public nonisolated static var isSuspending: Bool {
        #if os(iOS)
        lock.lock()
        defer { lock.unlock() }
        return suspending
        #else
        return false
        #endif
    }

    /// Install the lifecycle observers. Idempotent — call once at launch,
    /// before anything opens a store in the App Group.
    public nonisolated static func install() {
        #if os(iOS)
        lock.lock()
        if installed { lock.unlock(); return }
        installed = true
        lock.unlock()

        // A store reopened by background work after the release below would
        // otherwise stay open (holding its -shm lock) until the next suspension.
        EncryptedSQLiteStore.suspendingProbe = { isSuspending }
        EncryptedSQLiteStore.reopenWhileSuspendingHandler = {
            releaseSharedStoresForSuspension(afterGrace: 2_000_000_000)
        }

        let center = NotificationCenter.default
        // `didEnterBackground` is the right edge, not `willResignActive`:
        // resigning active also fires for a pulled-down notification shade, an
        // incoming call or the app switcher, none of which suspend the process.
        // Treating those as "stop" would abort pulls the user never left.
        center.addObserver(
            forName: UIApplication.didEnterBackgroundNotification,
            object: nil, queue: nil
        ) { _ in
            setSuspending(true)
            releaseSharedStoresForSuspension()
        }

        center.addObserver(
            forName: UIApplication.willEnterForegroundNotification,
            object: nil, queue: nil
        ) { _ in setSuspending(false) }
        #endif
    }

    #if os(iOS)
    /// Close every shared-container SQLite connection (idle WAL connections
    /// hold a file lock — see EncryptedSQLiteStore.releaseForSuspension).
    /// Holds a background assertion while it retries stores that are mid-
    /// transaction; loops that watch `isSuspending` commit and stop at their
    /// next boundary, after which the release goes through.
    private nonisolated static func releaseSharedStoresForSuspension(afterGrace grace: UInt64 = 0) {
        // One release task at a time: every reopen while suspending asks for one.
        lock.lock()
        if releasePending { lock.unlock(); return }
        releasePending = true
        lock.unlock()

        Task.detached {
            defer { clearReleasePending() }
            await withAssertion("ReleaseSharedStores") {
                // Reopen path: let the background work that just touched the
                // store finish its burst instead of closing it between statements.
                if grace > 0 { try? await Task.sleep(nanoseconds: grace) }
                var attempts = 0
                while attempts < 40 {
                    if !isSuspending { return }          // came back to foreground
                    if EncryptedSQLiteStore.releaseAllForSuspension() { return }
                    attempts += 1
                    try? await Task.sleep(nanoseconds: 250_000_000)
                }
            }
        }
    }
    #endif

    private nonisolated static func clearReleasePending() {
        lock.lock()
        releasePending = false
        lock.unlock()
    }

    private nonisolated static func setSuspending(_ value: Bool) {
        lock.lock()
        suspending = value
        lock.unlock()
    }

    /// How long the expiration handler waits for writers to let go. iOS kills
    /// an app whose handler does not return promptly, so this stays short.
    private nonisolated static let expiryDrainLimit: TimeInterval = 2

    /// Runway is up. Tell the loops to stop at their next boundary, WAIT for
    /// them to get there and close the stores, then drop the assertion.
    ///
    /// iOS suspends as soon as the assertion ends. Dropping it right after
    /// raising the flag left a writer no time to commit or roll back, so it was
    /// suspended still holding the lock: 0xdead10cc. Blocking is deliberate —
    /// returning from the handler is what lets suspension proceed.
    nonisolated static func expireRunway(endAssertion: () -> Void) {
        setSuspending(true)
        let deadline = Date().addingTimeInterval(expiryDrainLimit)
        // Never blocks on a store: one long statement must not hang the handler.
        while !EncryptedSQLiteStore.releaseAllForSuspension(waiting: false),
              Date() < deadline {
            Thread.sleep(forTimeInterval: 0.02)
        }
        endAssertion()
    }

    #if os(iOS)
    /// Box so the expiration handler can end the very assertion it belongs to.
    private final class AssertionToken: @unchecked Sendable {
        var id: UIBackgroundTaskIdentifier = .invalid
    }
    #endif

    /// Run `body` under a background-task assertion, so a lock-holding loop
    /// gets the standard runway to reach a commit boundary after the user
    /// leaves. Releasing the assertion cleanly makes iOS SUSPEND us rather
    /// than terminate us.
    @discardableResult
    public nonisolated static func withAssertion<T>(
        _ name: String,
        _ body: () async throws -> T
    ) async rethrows -> T {
        #if os(iOS)
        let token = AssertionToken()
        token.id = await MainActor.run {
            UIApplication.shared.beginBackgroundTask(withName: name) {
                expireRunway {
                    let expired = token.id
                    token.id = .invalid
                    if expired != .invalid {
                        UIApplication.shared.endBackgroundTask(expired)
                    }
                }
            }
        }
        defer {
            let held = token.id
            token.id = .invalid
            if held != .invalid {
                Task { @MainActor in UIApplication.shared.endBackgroundTask(held) }
            }
        }
        return try await body()
        #else
        return try await body()
        #endif
    }
}
