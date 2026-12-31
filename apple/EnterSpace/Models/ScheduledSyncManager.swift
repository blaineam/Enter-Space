//
//  ScheduledSyncManager.swift
//  Enter Space
//
//  Manages scheduled sync operations and trigger monitoring
//

import Foundation
import Combine
import CryptoKit  // sha256 for external-symlink-target backup subdir naming
import Network
import OSLog
import UserNotifications
import Photos
#if os(iOS)
import UIKit
import BackgroundTasks
#elseif os(macOS)
import AppKit
import IOKit.ps
#endif

/// Pre-scan and self-eviction accounting.
///
/// Deliberately `Logger` rather than `print`. A GUI app launched by
/// LaunchServices has stdout discarded, so every `print` in this file is
/// invisible in normal use — which meant the one number that says whether
/// self-eviction did its job ("N re-evicted, X reclaimed") could only be seen by
/// running the binary from a terminal. A feature whose entire purpose is to give
/// disk space back has to be able to state how much it gave back.
///
/// Read with:
///   /usr/bin/log stream --predicate 'subsystem == "com.blainemiller.ReSpace.sync"'
/// `os.Logger`, explicitly — Enter Space defines its own `Logger` (the
/// main-thread hang watchdog), which is what an unqualified name binds to here.
let syncScanLog = os.Logger(subsystem: "com.blainemiller.ReSpace.sync", category: "prescan")

/// Limits concurrent sync operations to prevent resource exhaustion.
///
/// Every wait is bounded. An unbounded one is what turned a single hung
/// `sync/copy` into an app-wide outage: `fileChangeLimiter` admits one run at
/// a time, so while that run held the slot, every other sync's file-change
/// run parked in `acquire()` — each already holding its own in-flight gate,
/// each therefore dropping its own triggers behind "already queued or
/// running". One stuck remote stopped five syncs for four and a half hours.
///
/// A waiter that gives up takes nothing and must not `release()`; that is
/// what the `Bool` return is for.
///
/// Internal rather than file-private so the bounded wait — the mechanism the
/// outage turned on — can be tested directly.
actor SyncConcurrencyLimiter {
    private let maxConcurrent: Int
    private var activeCount = 0
    private var waiters: [(id: UUID, continuation: CheckedContinuation<Bool, Never>)] = []

    init(maxConcurrent: Int = 2) {
        self.maxConcurrent = maxConcurrent
    }

    /// Takes a slot, waiting at most `timeout` seconds for one.
    ///
    /// Returns false when the wait ran out. The caller holds NOTHING in that
    /// case and must return without calling `release()`.
    func acquire(timeout: TimeInterval) async -> Bool {
        if activeCount < maxConcurrent {
            activeCount += 1
            return true
        }
        let id = UUID()
        let expiry = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(max(0, timeout) * 1_000_000_000))
            await self?.expire(id)
        }
        defer { expiry.cancel() }
        return await withCheckedContinuation { continuation in
            waiters.append((id, continuation))
        }
    }

    /// Hands the timed-out waiter its `false`. Runs on the actor, so it is
    /// serialised against `release()` and the two can never both resume the
    /// same continuation.
    private func expire(_ id: UUID) {
        guard let index = waiters.firstIndex(where: { $0.id == id }) else { return }
        let waiter = waiters.remove(at: index)
        waiter.continuation.resume(returning: false)
    }

    func release() {
        activeCount -= 1
        if !waiters.isEmpty && activeCount < maxConcurrent {
            activeCount += 1
            let waiter = waiters.removeFirst()
            waiter.continuation.resume(returning: true)
        }
    }
}

class ScheduledSyncManager: NSObject, ObservableObject, @unchecked Sendable {
    static let shared = ScheduledSyncManager()

    @MainActor @Published var scheduledSyncs: [ScheduledSync] = []
    @MainActor @Published var activeExecutions: [SyncExecution] = []
    @MainActor @Published var bandwidthCapPaused: Bool = false

    /// Template-driven sync creation: a pre-filled ScheduledSync that the
    /// Scheduled Syncs view should pick up and open in its edit sheet.
    ///
    /// The flow:
    ///   1. Caller (banner CTA, wizard step, etc.) builds a template via one of
    ///      the *Template.make() factories and assigns it here.
    ///   2. Caller opens ScheduledSyncView (sheet on iOS, window on macOS).
    ///   3. ScheduledSyncView observes this property; when non-nil it opens the
    ///      edit sheet pre-filled with the template, then clears the property.
    ///
    /// This avoids leaking template-construction details into ContentView and
    /// keeps the existing "edit sheet saves a not-yet-existing sync as a new
    /// entry" code path as the single creation surface.
    @MainActor @Published var pendingTemplateSync: ScheduledSync?

    // Computed property - always loads from file storage on demand
    @MainActor var recentExecutions: [SyncExecution] {
        executionStorage.loadAllExecutions()
    }

    /// Where the manager persists its config. The App Group in production; a
    /// unit test that installs `TestSharedStores` gets its throwaway suite, so a
    /// test that drives a real run never overwrites the owner's schedule.
    nonisolated static var storageDefaults: UserDefaults {
        #if DEBUG
        if let testDefaults = SharedData.testStoresOverride?.defaults { return testDefaults }
        #endif
        return UserDefaults.appGroup
    }

    private let userDefaultsKey = ScheduledSyncManager.storageKey
    private let recentExecutionsKey = "recentSyncExecutions" // Legacy key for migration
    private let executionStorage = ExecutionStorage.shared

    /// Limits concurrent sync operations (max 2 at a time) to prevent resource exhaustion
    private let syncLimiter = SyncConcurrencyLimiter(maxConcurrent: 2)

    /// File-change batches are serialised against EACH OTHER, on top of
    /// `syncLimiter`. Two configs can watch the same huge tree (a home folder
    /// mirrored to two different remotes), and `syncLimiter`'s slack of 2 let
    /// both run a whole-tree batch at once — doubling rclone's directory walk
    /// and its goroutine high-water mark for no throughput gain, since both
    /// batches contend for the same disk. Always acquired BEFORE `syncLimiter`;
    /// this method is the only place that holds both, so the order is fixed and
    /// cannot deadlock.
    private let fileChangeLimiter = SyncConcurrencyLimiter(maxConcurrent: 1)

    /// Changed files per `sync/copy` batch. Sized so a busy home folder
    /// (~550 changes/minute observed) collapses into one or two RC jobs per
    /// minute rather than 550, while keeping a failed chunk's per-file retry
    /// bounded. See `copyBatchViaFilesFrom`.
    private static let fileChangeBatchSize = 500

    /// Scheduled sync IDs that are queued or running, WITH the instant each
    /// was marked, so a run that never returns can be identified and released.
    ///
    /// The timestamps are the whole point. This set is the gate every
    /// scheduled trigger passes through — while an id is in it, `executeSync`
    /// returns early with "already queued or running" — which is correct
    /// while a run is genuinely in progress and catastrophic when it isn't.
    /// Without them there is no way to tell those apart, which is how one
    /// sync held the gate for five and a half days while every scheduled
    /// trigger and 295 file-change triggers behind it were dropped on the
    /// floor.
    ///
    /// Each entry carries TWO instants, because "how long has this run held
    /// the gate" and "how long has it been silent" are different questions
    /// and only the second one separates a twenty-hour first full backup —
    /// healthy, and not to be touched — from a run that stopped existing
    /// forty minutes ago. See `InFlightRun`.
    private var _inFlightScheduledRuns: [UUID: InFlightRun] = [:]
    private let inFlightQueue = DispatchQueue(label: "com.enterspace.inFlightSync", attributes: .concurrent)

    /// One run's hold on the in-flight gate.
    struct InFlightRun: Equatable, Sendable {
        /// When the run took the gate. Bounds the run absolutely.
        var startedAt: Date
        /// The last time the run showed a sign of life — a poll cycle, a
        /// pre-scan progress tick, a copied chunk. Bounds it by SILENCE,
        /// which is the bound that can be tight without threatening a long
        /// but healthy backup.
        var lastProgressAt: Date
    }

    /// Per-sync `bytesTransferred` (from rclone core/stats), mirrored here in a
    /// non-isolated dictionary so non-main threads (e.g. BandwidthStore's serial
    /// queue) can read the live in-progress total without hopping to MainActor.
    /// Updated every time pollSyncProgress writes a new core/stats response, and
    /// cleared when the sync ends.
    private let activeBytesLock = NSLock()
    private var _activeBytesBySync: [UUID: Int64] = [:]

    /// Thread-safe snapshot of bytes transferred across all currently-running
    /// syncs. Used by BandwidthStore to drive the live in-progress chart.
    func snapshotActiveBytes() -> Int64 {
        activeBytesLock.lock()
        defer { activeBytesLock.unlock() }
        return _activeBytesBySync.values.reduce(0, +)
    }

    /// Update the live bytes counter for a sync. Call from pollSyncProgress
    /// whenever core/stats reports new totals.
    fileprivate func setActiveBytes(_ bytes: Int64, for syncId: UUID) {
        activeBytesLock.lock()
        _activeBytesBySync[syncId] = bytes
        activeBytesLock.unlock()
    }

    /// Drop a sync from the live bytes counter (when it ends).
    fileprivate func clearActiveBytes(for syncId: UUID) {
        activeBytesLock.lock()
        _activeBytesBySync.removeValue(forKey: syncId)
        activeBytesLock.unlock()
    }

    /// Repeating sweep that releases syncs whose run never returned.
    private var staleInFlightTimer: Timer?

    /// Monitors network changes to auto-cancel scheduled syncs on expensive connections
    private var expensiveNetworkMonitor: NWPathMonitor?
    private let expensiveNetworkMonitorQueue = DispatchQueue(label: "com.enterspace.expensiveNetworkMonitor", qos: .background)

    /// Monitors power state changes to auto-cancel scheduled syncs when switching to battery
    #if os(macOS)
    private var powerSourceObserver: Any? // CFRunLoopSource for IOKit power notifications
    #endif

    /// Live Swift Tasks for each running sync, keyed by sync UUID.
    /// Stored so cancelSync() can immediately cancel the polling Task instead of
    /// waiting for a stalled URLSession request to time out (which would keep
    /// isScheduledSyncInFlight = true and block retries until the app is killed).
    @MainActor private var activeSyncTasks: [UUID: Task<Void, Never>] = [:]
    /// Which launch owns the handle in `activeSyncTasks` (see `launchSync`).
    @MainActor private var activeSyncTaskTokens: [UUID: UUID] = [:]

    /// Symlink/alias targets found by SyncPreScan that fall OUTSIDE the source tree
    /// and aren't covered by another sync. Populated by performSync(), drained by
    /// executeSync() after the main sync completes — see `runExternalSymlinkFollowOnce`.
    /// Keyed by sync.id so concurrent runs of different syncs don't collide.
    @MainActor private var pendingExternalSymlinkTargets: [UUID: [ExternalSymlinkTarget]] = [:]

    /// True once `loadScheduledSyncs()` has run at least once (regardless of
    /// whether it succeeded). Views that need to gate "show nothing while
    /// data loads" should observe this — without it, the BackupHealth banner
    /// briefly renders `.noBackupAtAll` on first launch because `scheduledSyncs`
    /// is empty before the load completes.
    @MainActor @Published var hasAttemptedInitialLoad: Bool = false

    /// Dedicated URLSession for RC poll requests with a short per-request timeout.
    /// CertificateTrustHelper.sharedTrustingSession defaults to 60 s per request; when rclone's Go runtime is
    /// CPU-starved by heavy iCloud I/O the localhost HTTP server stops responding,
    /// leaving every poll call blocked for a full minute and freezing the polling loop.
    private lazy var pollingSession: URLSession = {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 15   // give up after 15 s per poll call
        config.timeoutIntervalForResource = 3600
        config.waitsForConnectivity = false
        // The polling session hits the loopback RC over HTTPS; without a
        // trust delegate the self-signed cert would be rejected and every
        // poll would fail under strict ATS.
        return URLSession(
            configuration: config,
            delegate: SelfSignedCertificateTrustDelegate(),
            delegateQueue: nil
        )
    }()

    // Upper bound on in-memory sync log entries per execution. The full
    // history is flushed to a JSONL file on disk via SyncLogWriter, so the
    // in-memory copy only needs to be the recent tail used by the live UI.
    // Smaller cap means cheaper SwiftUI diffs every poll cycle.
    private let maxLogEntries = 200
    // Cap on the dedup set for transfer IDs. Combined with maxLogEntries this
    // bounds per-sync memory regardless of total file count.
    private let maxProcessedTransferIds = 20_000
    // Cap on the accumulated errorMessage string. Prevents O(n) substring
    // dedup checks from running on a multi-MB string.
    private let maxErrorMessageChars = 16_000

    func isScheduledSyncInFlight(_ id: UUID) -> Bool {
        inFlightQueue.sync { _inFlightScheduledRuns[id] != nil }
    }

    /// `startedAt` is injectable so the reaper's behaviour on an ALREADY
    /// wedged run can be exercised without waiting three days for one.
    /// `lastProgressAt` starts equal to it: a run that has done nothing yet
    /// has been silent for exactly as long as it has existed.
    func markScheduledSyncInFlight(_ id: UUID, startedAt: Date = Date()) {
        inFlightQueue.sync(flags: .barrier) { [weak self] in
            self?._inFlightScheduledRuns[id] =
                InFlightRun(startedAt: startedAt, lastProgressAt: startedAt)
        }
    }

    /// Records that a run is still doing something, resetting its silence
    /// clock.
    ///
    /// Called from every place a run can demonstrate forward motion: each
    /// poll cycle, each pre-scan progress tick, each copied batch and each
    /// copied file. Asynchronous on purpose — the per-file call site runs
    /// hundreds of times a second and must not block on a barrier.
    ///
    /// A no-op for an id that is not in flight, so a late call from a run
    /// that has already released the gate cannot resurrect it.
    func noteScheduledSyncProgress(_ id: UUID, at now: Date = Date()) {
        inFlightQueue.async(flags: .barrier) { [weak self] in
            guard self?._inFlightScheduledRuns[id] != nil else { return }
            self?._inFlightScheduledRuns[id]?.lastProgressAt = now
        }
    }

    func clearScheduledSyncInFlight(_ id: UUID) {
        inFlightQueue.async(flags: .barrier) { [weak self] in
            self?._inFlightScheduledRuns.removeValue(forKey: id)
        }
    }

    /// Snapshot of in-flight runs, when they were marked, and when each last
    /// showed a sign of life.
    func inFlightSnapshot() -> [UUID: InFlightRun] {
        inFlightQueue.sync { _inFlightScheduledRuns }
    }

    /// How long a single run may hold the in-flight gate before the reaper
    /// takes it away.
    ///
    /// Deliberately longer than `maxPollWallClock`, so a run whose own poll
    /// loop is about to end it cleanly is never snatched out from under
    /// itself; the margin covers the pre-scan, the concurrency queue and the
    /// post-run catalog work that sit outside the poll loop. Anything still
    /// holding the gate past this has hung somewhere the ceilings don't
    /// reach, and the sync matters more than the run.
    static let staleInFlightCeiling: TimeInterval = 78 * 60 * 60

    /// How long a run may show NO sign of life before the reaper takes the
    /// gate away, regardless of how recently it started.
    ///
    /// The absolute ceiling above is the wrong instrument on its own: it has
    /// to be longer than the longest legitimate backup, which makes it three
    /// days, which makes a four-hour outage invisible. Silence does not have
    /// that problem. A healthy run — of any length — touches its progress
    /// clock every poll cycle, every pre-scan tick and every copied batch, so
    /// this can be tight enough to matter.
    ///
    /// Forty-five minutes is chosen against what actually runs: the longest
    /// legitimate gap between two progress touches is one file-change
    /// `sync/copy` chunk, and `fileChangeRunBudget` already caps that at
    /// thirty. Nothing healthy goes quiet for three quarters of an hour.
    static let staleInFlightSilence: TimeInterval = 45 * 60

    /// How often the reaper sweeps. Five minutes rather than fifteen so the
    /// silence rule detects within an hour of the stall rather than an hour
    /// after it — the sweep is a dictionary scan and costs nothing.
    private static let staleInFlightSweepInterval: TimeInterval = 5 * 60

    /// How long a file-change run may take before it stops of its own accord
    /// and leaves the remainder to the next window.
    ///
    /// A file-change run is incremental by definition — one debounce window's
    /// worth of changes — so giving up costs nothing: FSEvents fires again in
    /// `fileChangeDebounceSeconds` and the unfinished paths come back with it.
    /// Holding on, by contrast, costs everything, because this path holds
    /// `fileChangeLimiter` and therefore every other sync's file-change run.
    static let fileChangeRunBudget: TimeInterval = 30 * 60

    /// How long a file-change run may wait for a concurrency slot before
    /// abandoning the window. Comfortably under `staleInFlightSilence`, so a
    /// run that cannot get in gives up cleanly instead of being reaped.
    static let fileChangeLimiterWait: TimeInterval = 10 * 60

    /// The same bound for a full scheduled run. Longer, because dropping a
    /// scheduled backup matters more than dropping one file-change window —
    /// but still under `staleInFlightSilence` for the same reason.
    static let scheduledLimiterWait: TimeInterval = 30 * 60

    /// Releases syncs whose run is no longer really running.
    ///
    /// Defence in depth behind the poll-loop ceilings: those bound the ONE
    /// place a run was known to hang, and this bounds every other place it
    /// could. A sync that has held the gate past `staleInFlightCeiling` has
    /// its Task cancelled, its execution row closed out as interrupted, and
    /// its gate released, so the next scheduled trigger actually runs.
    ///
    /// Runs on a timer and once at startup, so an install that is ALREADY
    /// wedged heals on upgrade with no action from its owner.
    @MainActor
    func reapStaleInFlightSyncs(now: Date = Date()) {
        let snapshot = inFlightSnapshot()
        for (id, reason) in Self.staleInFlightRuns(from: snapshot, now: now) {
            let name = scheduledSyncs.first(where: { $0.id == id })?.name ?? id.uuidString
            let why = reason.explanation
            syncScanLog.error("""
                🧹 [\(LogRedaction.name(name), privacy: .public)] \(LogRedaction.text(why), privacy: .public) — cancelling it so its \
                schedule can run again
                """)
            print("🧹 Reaping stale in-flight sync '\(name)': \(why)")

            activeSyncTasks[id]?.cancel()
            activeSyncTasks[id] = nil
            clearScheduledSyncInFlight(id)
            clearActiveBytes(for: id)
            activeExecutions.removeAll { $0.syncId == id }
            NotificationCenter.default.post(name: .syncExecutionStateChanged, object: nil)

            let syncName = name
            Task { [weak self] in await self?.stopRcloneJobGroup(named: syncName) }

            if let index = scheduledSyncs.firstIndex(where: { $0.id == id }) {
                scheduledSyncs[index].lastRunDate = now
                scheduledSyncs[index].lastRunStatus = .interrupted
                scheduledSyncs[index].lastRunError = ScheduledSync.truncatedRunError(
                    String(localized: "This run never finished, so Enter Space stopped waiting on it. The next scheduled run will start fresh.")
                )
                // Environmental: a run that hung is not something the owner
                // did or can fix, so it is silent unless it keeps happening.
                scheduledSyncs[index].failureStreak.recordFailure(
                    kind: .interrupted,
                    text: scheduledSyncs[index].lastRunError,
                    at: now
                )
                saveScheduledSyncs()
            }
        }
    }

    // Trigger monitoring
    private var timeIntervalTimers: [UUID: Timer] = [:]
    private let triggerTimesQueue = DispatchQueue(label: "com.enterspace.triggerTimes", attributes: .concurrent)
    private var _lastTriggerTimes: [UUID: Date] = [:] // Track last execution time per sync

    /// Per-sync count of consecutive Photos-Backup lock-acquire failures. Locks
    /// can fail transiently (TTL race after a crash, two devices contending,
    /// rclone server restart) and the next scheduled tick almost always
    /// succeeds, so we suppress the failure notification for the first few in
    /// a row. Reset to 0 on any non-lock outcome (success, cancellation, or a
    /// different failure).
    @MainActor private var consecutiveLockFailures: [UUID: Int] = [:]

    /// Last time the "sync in flight, skipping" watcher log fired per sync —
    /// rate-limits an FSEvents-driven flood during long-running syncs.
    @MainActor private var inFlightSkipLoggedAt: [UUID: Date] = [:]
    /// Notify only after this many lock failures in a row.
    private static let lockFailureNotifyThreshold = 3

    /// Last time a file-change "Sync Error" notification was posted, per sync.
    @MainActor private var fileChangeErrorNotifiedAt: [UUID: Date] = [:]
    /// Post at most one file-change error notification per sync per window. The
    /// watcher fires repeatedly by design, so a source of failures that persists
    /// (an unreadable file, a remote that is refusing writes) would otherwise
    /// produce a notification on every batch for as long as it lasts. A genuine
    /// ongoing problem still surfaces — just once per window instead of endlessly.
    private static let fileChangeErrorNotifyInterval: TimeInterval = 900

    #if os(macOS)
    /// FSEvents-based watchers for local-source syncs with the fileChange trigger.
    /// Each sync may have up to two watchers (source + destination for BiSync).
    private var fileChangeWatchers: [UUID: [FileChangeWatcher]] = [:]
    /// Whether the Photos library observer is currently registered
    private var isPhotosLibraryObserverRegistered = false
    /// Current fetch result for all Photos assets — kept up-to-date via PHPhotoLibraryChangeObserver
    /// so we can extract exactly which assets changed rather than running a full backup scan.
    private var photosAllAssetsFetchResult: PHFetchResult<PHAsset>?
    #endif

    // Thread-safe access to lastTriggerTimes
    private var lastTriggerTimes: [UUID: Date] {
        get {
            triggerTimesQueue.sync { _lastTriggerTimes }
        }
    }

    // MARK: - Trigger-time persistence
    //
    // `_lastTriggerTimes` used to be in-memory ONLY. Every process start began
    // with an empty map, so `getLastTriggerTime` returned nil for every sync and
    // `setupTimeIntervalMonitoring` took its "first time, trigger immediately"
    // branch for EVERY enabled interval sync in one uninterrupted loop. A cold
    // launch therefore fired a full sync pass against every enabled remote with
    // no user action — a stampede whose only backpressure was a 2-wide
    // concurrency limiter, which caps how many run at once but not how many run.
    //
    // Persisting the timestamps makes a cold launch behave like any other
    // moment in an already-running process: a sync runs when its interval has
    // genuinely elapsed, and not otherwise.

    /// App-group key holding `[syncID.uuidString: epochSeconds]`.
    private static let lastTriggerTimesKey = "ScheduledSyncLastTriggerTimes"

    /// Load persisted trigger times into the in-memory map. Call once, before
    /// trigger monitoring is armed.
    private func loadPersistedTriggerTimes() {
        guard let raw = SharedData.defaultsGroup?.dictionary(forKey: Self.lastTriggerTimesKey) else { return }
        var restored: [UUID: Date] = [:]
        for (key, value) in raw {
            guard let id = UUID(uuidString: key), let seconds = value as? Double else { continue }
            // Ignore timestamps in the future: a clock change backwards would
            // otherwise park a sync until the clock caught up, which is a worse
            // failure than running it once.
            let date = Date(timeIntervalSince1970: seconds)
            if date <= Date() { restored[id] = date }
        }
        triggerTimesQueue.sync(flags: .barrier) {
            // Do not clobber anything already recorded in this process.
            for (id, date) in restored where _lastTriggerTimes[id] == nil {
                _lastTriggerTimes[id] = date
            }
        }
        print("⏰ [ScheduledSync] restored \(restored.count) persisted trigger time(s)")
    }

    /// Record that a sync has never been seen before, WITHOUT running it.
    ///
    /// Used for a sync encountered for the first time on this device (a fresh
    /// install, or a newly created schedule). Stamping "now" defers the first
    /// run by one full interval instead of firing immediately. That is the
    /// conservative choice: the cost of deferring is one delayed sync, the cost
    /// of firing is a simultaneous pass over every remote the user owns.
    private func deferFirstRun(for id: UUID) {
        setLastTriggerTime(Date(), for: id)
    }

    private func setLastTriggerTime(_ date: Date, for id: UUID) {
        triggerTimesQueue.async(flags: .barrier) { [weak self] in
            guard let self else { return }
            self._lastTriggerTimes[id] = date
            self.persistTriggerTimesLocked()
        }
    }

    /// Persist from inside the barrier block — the map is already exclusive here,
    /// so re-entering `triggerTimesQueue.sync` would deadlock.
    private func persistTriggerTimesLocked() {
        let encoded = _lastTriggerTimes.reduce(into: [String: Double]()) { acc, entry in
            acc[entry.key.uuidString] = entry.value.timeIntervalSince1970
        }
        SharedData.defaultsGroup?.set(encoded, forKey: Self.lastTriggerTimesKey)
    }

    private func getLastTriggerTime(for id: UUID) -> Date? {
        triggerTimesQueue.sync { _lastTriggerTimes[id] }
    }
    #if os(iOS)
    private var backgroundTaskIdentifier: UIBackgroundTaskIdentifier = .invalid
    /// Token for the battery-state notification observer so it can be removed when suspending monitors.
    private var batteryObserverToken: NSObjectProtocol?
    #endif

    private var bandwidthStoreObserver: AnyCancellable?
    private var serverReadyObserver: NSObjectProtocol?

    /// Fictional scheduled syncs for App Store screenshots (PII-free).
    static func demoSyncs() -> [ScheduledSync] {
        [
            ScheduledSync(name: "Nightly Documents Backup", sourcePath: "/Documents", sourceRemote: "Home NAS",
                destinationPath: "/backup/documents", destinationRemote: "Backups", syncType: .copy,
                triggers: [.timeInterval(hours: 24, minutes: 0, name: "Daily at 2:00 AM")],
                lastRunStatus: .completed),
            ScheduledSync(name: "Photo Library Sync", sourcePath: "/Photos", sourceRemote: "Family Photos",
                destinationPath: "/Photos", destinationRemote: "My Cloud", syncType: .sync,
                triggers: [.fileChange], lastRunStatus: .completed),
            ScheduledSync(name: "Media Mirror", sourcePath: "/Movies", sourceRemote: "Media Library",
                destinationPath: "/Movies", destinationRemote: "Backups", syncType: .bisync,
                triggers: [.timeInterval(hours: 168, minutes: 0, name: "Weekly")],
                lastRunStatus: .completed),
        ]
    }

    /// Internal (not private) so a test can build a throwaway instance over its own
    /// config store and exercise the launch-time load / repair; the app only ever
    /// uses `shared`.
    override init() {
        super.init()

        // Screenshot automation: show fictional demo syncs; never load the user's
        // real syncs (PII) or arm triggers / monitors (which would run a sync
        // against the stopped server and post a "Sync Failed" notification).
        if EnterSpaceScreenshotMode.isActive {
            Task { @MainActor in self.scheduledSyncs = ScheduledSyncManager.demoSyncs() }
            return
        }

        // Load syncs and executions immediately so the UI is populated,
        // but defer trigger monitoring until the RC server is actually healthy.
        // Without this gate, time-interval triggers fire immediately on app launch
        // (before RcloneManager.setupServer() has even been called), causing
        // syncs to start against a server that isn't ready yet.
        Task { @MainActor in
            loadScheduledSyncs()
            loadRecentExecutions()
        }

        // Wait for the RC server to be ready before arming sync triggers
        serverReadyObserver = NotificationCenter.default.addObserver(
            forName: .rcloneServerReady,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            guard let self else { return }
            print("✅ [ScheduledSyncManager] RC server ready — arming sync triggers")
            // Remove the observer so triggers are only armed once
            if let obs = self.serverReadyObserver {
                NotificationCenter.default.removeObserver(obs)
                self.serverReadyObserver = nil
            }
            Task { @MainActor [weak self] in
                self?.setupTriggerMonitoring()
            }
        }

        startExpensiveNetworkMonitor()
        startBatteryPowerMonitor()
        startStaleInFlightReaper()

        // Mirror BandwidthStore.isBandwidthCapReached → bandwidthCapPaused
        bandwidthStoreObserver = BandwidthStore.shared.$isBandwidthCapReached
            .receive(on: DispatchQueue.main)
            .sink { [weak self] reached in
                Task { @MainActor in
                    self?.bandwidthCapPaused = reached
                }
            }
    }

    /// Arms the stale-in-flight sweep: once shortly after launch, then every
    /// `staleInFlightSweepInterval`.
    private func startStaleInFlightReaper() {
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.reapStaleInFlightSyncs()
            self.staleInFlightTimer = Timer.scheduledTimer(
                withTimeInterval: Self.staleInFlightSweepInterval,
                repeats: true
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.reapStaleInFlightSyncs()
                }
            }
        }
    }

    /// Watches for network changes and cancels any running scheduled syncs
    /// when the connection becomes expensive or restricted (cellular, hotspot, Low Data Mode).
    private func startExpensiveNetworkMonitor() {
        expensiveNetworkMonitor = NWPathMonitor()
        expensiveNetworkMonitor?.pathUpdateHandler = { [weak self] path in
            guard let self else { return }
            let isNowExpensive = path.isExpensive || path.isConstrained
            guard isNowExpensive, SharedData.skipScheduledSyncsOnExpensiveNetwork else { return }
            Task { @MainActor [weak self] in
                await self?.cancelScheduledSyncsForExpensiveNetwork()
            }
        }
        expensiveNetworkMonitor?.start(queue: expensiveNetworkMonitorQueue)
    }

    /// Watches for power source changes and cancels running scheduled syncs
    /// when the device switches to battery power.
    private func startBatteryPowerMonitor() {
        #if os(iOS)
        UIDevice.current.isBatteryMonitoringEnabled = true
        batteryObserverToken = NotificationCenter.default.addObserver(
            forName: UIDevice.batteryStateDidChangeNotification,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            guard let self else { return }
            let state = UIDevice.current.batteryState
            let isOnBattery = state == .unplugged
            guard isOnBattery, SharedData.skipScheduledSyncsOnBatteryPower else { return }
            print("🔋 Battery state changed to unplugged — cancelling scheduled syncs")
            Task { @MainActor [weak self] in
                await self?.cancelScheduledSyncsForBatteryPower()
            }
        }
        #elseif os(macOS)
        // Use IOKit run loop source for power source change notifications
        let context = Unmanaged.passUnretained(self).toOpaque()
        if let runLoopSource = IOPSNotificationCreateRunLoopSource({ context in
            guard let context else { return }
            let manager = Unmanaged<ScheduledSyncManager>.fromOpaque(context).takeUnretainedValue()
            guard SharedData.skipScheduledSyncsOnBatteryPower else { return }
            let isOnBattery = !ScheduledSyncManager.isMacConnectedToPower()
            guard isOnBattery else { return }
            print("🔋 Power source changed to battery — cancelling scheduled syncs")
            Task { @MainActor [weak manager] in
                await manager?.cancelScheduledSyncsForBatteryPower()
            }
        }, context)?.takeRetainedValue() {
            CFRunLoopAddSource(CFRunLoopGetMain(), runLoopSource, .defaultMode)
            powerSourceObserver = runLoopSource
        }
        #endif
    }

    /// Cancels all active executions that were started by a scheduled trigger
    /// when the device switches to battery power.
    @MainActor
    private func cancelScheduledSyncsForBatteryPower() async {
        let scheduledExecutions = activeExecutions.filter {
            switch $0.triggeredBy {
            case .timeInterval, .volumeMount, .fileChange: return true
            case .manual, .appIntent: return false
            }
        }
        for execution in scheduledExecutions {
            guard let sync = scheduledSyncs.first(where: { $0.id == execution.syncId }) else { continue }
            print("🔋 Cancelling scheduled sync due to battery power: \(sync.name)")
            try? await cancelSync(sync)
        }
    }

    /// Cancels all active executions that were started by a scheduled trigger
    /// (time interval or volume mount). Manual and App Intent runs are left alone.
    @MainActor
    private func cancelScheduledSyncsForExpensiveNetwork() async {
        let scheduledExecutions = activeExecutions.filter {
            switch $0.triggeredBy {
            case .timeInterval, .volumeMount, .fileChange: return true
            case .manual, .appIntent: return false
            }
        }
        for execution in scheduledExecutions {
            guard let sync = scheduledSyncs.first(where: { $0.id == execution.syncId }) else { continue }
            print("📶 Network switched to expensive — cancelling scheduled sync: \(sync.name)")
            try? await cancelSync(sync)
        }
    }

    // MARK: - iOS Background Lifecycle

    #if os(iOS)
    /// Suspends continuous background monitors when the app enters the background
    /// with no active syncs or media playback. This allows iOS to fully suspend
    /// the process instead of keeping it alive to service monitor callbacks,
    /// which otherwise drains battery for hours with no useful work.
    func suspendBackgroundMonitors() {
        expensiveNetworkMonitor?.cancel()
        expensiveNetworkMonitor = nil

        if let token = batteryObserverToken {
            NotificationCenter.default.removeObserver(token)
            batteryObserverToken = nil
        }
        UIDevice.current.isBatteryMonitoringEnabled = false
    }

    /// Resumes background monitors when the app returns to the foreground.
    func resumeBackgroundMonitors() {
        if expensiveNetworkMonitor == nil {
            startExpensiveNetworkMonitor()
        }
        if batteryObserverToken == nil {
            startBatteryPowerMonitor()
        }
    }
    #endif

    #if os(macOS)
    /// Check if the Mac is connected to power using IOKit
    private static func isMacConnectedToPower() -> Bool {
        // Use IOPSCopyPowerSourcesInfo to check power state
        guard let snapshot = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let sources = IOPSCopyPowerSourcesList(snapshot)?.takeRetainedValue() as? [Any] else {
            return true // Assume plugged in if we can't determine
        }
        // If no battery sources exist (desktop Mac), consider it always powered
        if sources.isEmpty { return true }
        for source in sources {
            if let desc = IOPSGetPowerSourceDescription(snapshot, source as CFTypeRef)?.takeUnretainedValue() as? [String: Any],
               let state = desc[kIOPSPowerSourceStateKey] as? String {
                return state == kIOPSACPowerValue
            }
        }
        return true // Default to plugged in
    }
    #endif

    // MARK: - Scheduled Sync Management

    @MainActor
    func addScheduledSync(_ sync: ScheduledSync) {
        scheduledSyncs.append(sync)
        unifyOrSeedICloudCoverage(for: sync)
        saveScheduledSyncs()
        updateTriggerMonitoring()
        #if os(iOS)
        Task {
            await scheduleBackgroundTasks()
        }
        #endif
    }

    /// "Back up my iCloud Drive" has to mean ALL of it.
    ///
    /// The iCloud template's source is `com~apple~CloudDocs` — only the
    /// folders the user made by hand. Every app's ubiquity container
    /// (`iCloud~com~blainemiller~Ari`, `com~apple~Pages`, …) is a SIBLING of
    /// it, and nothing else covered them either: home backups exclude
    /// `Library/Mobile Documents/**` wholesale to avoid materializing the
    /// tree. So app iCloud documents had no backup at all.
    ///
    /// Seeded as ONE sibling job rather than by re-rooting the primary at
    /// `Mobile Documents`: re-rooting prefixes every already-backed-up path
    /// with a container segment, which moves the whole tree on every
    /// destination already seeded and forces a full re-upload.
    ///
    /// One job, never one per container. Containers are unbounded user data —
    /// this Mac has 364 — so a job-per-container would have multiplied every
    /// iCloud destination into hundreds of rows and hundreds of timers.
    ///
    /// Called from BOTH add and update, so saving a pre-existing iCloud job
    /// backfills the coverage. Idempotent — the source/remote/destination
    /// triple is deduped, so repeated saves add nothing.
    /// A local rclone Fs string with symlink handling pinned ON THE BACKEND.
    ///
    /// Symlink behaviour for local paths is a LOCAL BACKEND option, not a global
    /// one (rclone backend/local/local.go):
    ///
    ///     FollowSymlinks    bool `config:"copy_links"`
    ///     TranslateSymlinks bool `config:"links"`
    ///     SkipSymlinks      bool `config:"skip_links"`
    ///
    /// All are declared `NoPrefix: true`, so `RCLONE_COPY_LINKS=true` — which
    /// EnterSpaceShared/rclone/rclone.go sets process-wide — turns on
    /// `copy_links` for every local Fs in the process. NewFs then does:
    ///
    ///     if ci.Links { opt.TranslateSymlinks = true }
    ///     if opt.TranslateSymlinks && opt.FollowSymlinks { return errLinksAndCopyLinks }
    ///
    /// `ci` is the global config the RC `_config` block writes to, but
    /// `opt.FollowSymlinks` is the BACKEND option, which `_config` cannot
    /// reach. So sending `{"Links": true, "CopyLinks": false}` set the first
    /// half and left the env-driven second half on — the job died at Fs
    /// creation with "can't use -l/--links with -L/--copy-links", transferring
    /// nothing. A connection string is the only way to pin the backend option
    /// per-Fs, so the ambient env can't decide it.
    ///
    /// `.rcloneDefault` is left as a bare path deliberately: those syncs have
    /// run under the global copy-links for their whole life, and pinning
    /// anything here would change what their backups contain.
    nonisolated static func localFsString(path: String, linksMode: ScheduledSync.LinksMode) -> String {
        // One definition, on the model, so the Fs string the job sends and the
        // one the copyable CLI command prints are the same string.
        ScheduledSync.localFsString(path: path, linksMode: linksMode)
    }

    /// "iCloud Drive — Fortified" → "iCloud Drive — Fortified (App Data)".
    /// Derived from the parent so the companion is obviously paired with it and
    /// sorts beside it, rather than being named after a machine-generated remote.
    nonisolated static func appDataCompanionName(forParent parentName: String) -> String {
        "\(parentName) (App Data)"
    }

    /// Cover a saved iCloud job's app data — by WIDENING it where that's free,
    /// and only otherwise by pairing it with an "(App Data)" companion.
    ///
    /// Order matters, and getting it wrong is what produced the bug this
    /// replaces. The companion is the right answer for exactly one population:
    /// a NARROW job (rooted at `com~apple~CloudDocs`) that has ALREADY uploaded
    /// to its destination. Re-rooting one of those reshapes a seeded tree, so
    /// the pair is the only way its app data gets covered at all.
    ///
    /// It is the wrong answer for a job that has never run. That one can just be
    /// re-rooted at the ubiquity-container parent — no bytes exist yet to be in
    /// the wrong place — which is precisely the decision
    /// `ICloudBackupMigration` already makes (`Upgrade`, gated on
    /// `hasNeverRun`). But that decision only ever ran from `loadScheduledSyncs`,
    /// once, behind `unificationMigrationKey`. Add/update called the SEEDER and
    /// never the unifier.
    ///
    /// So the wizard would create a narrow job and this code would pair it on
    /// the spot — two rows, born split, with an empty destination and therefore
    /// trivially collapsible — and nothing ever re-asked, because the run-once
    /// flag was set at the launch before the job existed. The only thing that
    /// closed the loop was the user running the merge tool by hand, to undo a
    /// split the app had manufactured seconds earlier.
    ///
    /// Unify first, seed second. Same order `loadScheduledSyncs` uses, and for
    /// the same stated reason: seeding first would attach a companion to a job
    /// that was one step from absorbing it.
    @MainActor
    private func unifyOrSeedICloudCoverage(for sync: ScheduledSync) {
        #if os(macOS)
        if widenICloudSyncIfFree(sync) { return }
        #endif
        addICloudAppContainerJobsIfNeeded(for: sync)
    }

    /// Re-root `sync` at `~/Library/Mobile Documents` when
    /// `ICloudBackupMigration` says that's free, i.e. its destination provably
    /// holds nothing (or has been reshaped). Returns true when it did, in which
    /// case the caller has nothing left to seed.
    ///
    /// Deliberately reuses the launch-time planner rather than re-deriving
    /// "is this safe": that file is a pure function with the whole geometry
    /// argument in its header and a test suite behind it, and the answer here
    /// is the same question asked at a different moment. No run-once guard —
    /// this is asked about a configuration that did not exist when the guard
    /// was set — and no save, which the caller does.
    ///
    /// A missing `HomeFolderBookmark` yields `.noMobileDocumentsGrant` and we
    /// fall through to the companion, exactly as before. That is not a dead end:
    /// `BackupHealth` raises `.iCloudAppDataNeedsAccess`, and granting runs
    /// `healICloudAppDataCoverageNow()` → `force: true`, which widens then.
    @MainActor
    private func widenICloudSyncIfFree(_ sync: ScheduledSync) -> Bool {
        #if os(macOS)
        let plan = ICloudBackupMigration.plan(
            for: scheduledSyncs,
            mobileDocumentsBookmark: Self.storageDefaults.data(forKey: "HomeFolderBookmark"),
            reshapedDestinations: ICloudReshapeJournalStore.completedKeys()
        )
        // Only act when THIS sync is the one being re-rooted. A plan can also
        // carry decisions about unrelated jobs; applying those as a side effect
        // of saving an unrelated sync is not this method's business.
        let widens = plan.upgrades.contains { $0.syncID == sync.id }
        let collapses = plan.collapses.contains { $0.survivingSyncID == sync.id }
        guard widens || collapses else { return false }

        scheduledSyncs = ICloudBackupMigration.apply(plan, to: scheduledSyncs)
        updateTriggerMonitoring()
        syncScanLog.notice("""
            ☁️ iCloud unification (on save): widened '\(LogRedaction.name(sync.name), privacy: .public)' to all of \
            Mobile Documents instead of seeding an app-data companion
            """)
        print("☁️ iCloud unification (on save): widened '\(sync.name)' — no companion needed")
        return true
        #else
        return false
        #endif
    }

    @MainActor
    private func addICloudAppContainerJobsIfNeeded(for sync: ScheduledSync) {
        #if os(macOS)
        // A destination at the remote root is empty-but-configured, so gate on
        // "has a destination at all" rather than on a non-empty path — otherwise
        // backing iCloud up to the root of a remote silently skips the containers.
        guard sync.sourcePath.hasSuffix(ICloudDriveBackupTemplate.cloudDocsContainerName),
              sync.destinationRemote != nil || !sync.destinationPath.isEmpty else { return }

        let jobs = ICloudDriveBackupTemplate.makeAll(
            sourceICloudURL: URL(fileURLWithPath: sync.sourcePath),
            sourceBookmarkData: sync.sourceBookmarkData,
            destinationRemote: sync.destinationRemote,
            destinationPath: sync.destinationPath,
            destinationBookmarkData: sync.destinationBookmarkData
        ).dropFirst()   // the primary is the caller's own sync, already added

        for job in jobs {
            // Name from the PARENT job, not the remote. Remote names are often
            // machine-generated ("__device_A97A4AF2-…__Ark-crypt-encrypted"),
            // which produces a row nobody can read or match to the backup it
            // belongs to. "<parent> — App Data" sorts next to its parent and
            // says exactly what it is.
            var job = job
            job.name = Self.appDataCompanionName(forParent: sync.name)

            if let idx = scheduledSyncs.firstIndex(where: {
                $0.sourcePath == job.sourcePath
                    && $0.destinationRemote == job.destinationRemote
                    && $0.destinationPath == job.destinationPath
            }) {
                // Already covered. Heal a previously auto-generated unreadable
                // name in place; never touch anything the user renamed.
                let existing = scheduledSyncs[idx].name
                if existing != job.name, existing.hasPrefix("iCloud App Data — ") {
                    scheduledSyncs[idx].name = job.name
                    print("☁️ Renamed iCloud app-data job '\(existing)' → '\(job.name)'")
                }
                continue
            }
            print("☁️ Seeded iCloud app-data job '\(job.name)' → \(job.destinationRemote ?? "local"):\(job.destinationPath)")
            scheduledSyncs.append(job)
        }
        #endif
    }

    @MainActor
    func updateScheduledSync(_ sync: ScheduledSync) {
        if let index = scheduledSyncs.firstIndex(where: { $0.id == sync.id }) {
            let previous = scheduledSyncs[index]
            scheduledSyncs[index] = sync
            // Also on UPDATE, not just add — otherwise an iCloud backup created
            // before app-container coverage existed could never gain it. The
            // health banner that offers the iCloud template only appears when
            // NOTHING covers iCloud, so a user with an existing job had no route
            // to the new containers except adding a second, duplicate primary.
            // Saving the job they already have is now the route.
            unifyOrSeedICloudCoverage(for: sync)
            saveScheduledSyncs()
            updateTriggerMonitoring()
            #if os(iOS)
            Task {
                await scheduleBackgroundTasks()
            }
            #endif

            // If retention/size-limit settings tightened, enforce them right now
            // instead of waiting for the next scheduled run. The user explicitly
            // asked us not to leave old versions sitting around once they shrink
            // the retention window.
            if Self.retentionSettingsTightened(previous: previous, current: sync) {
                Task {
                    await enforceRetentionNow(for: sync)
                }
            }
        }
    }

    /// Returns true if the user reduced the retention window or shrank the size limit
    /// (or newly enabled either) — meaning existing backups may now exceed the policy
    /// and should be cleaned up immediately.
    static func retentionSettingsTightened(previous: ScheduledSync, current: ScheduledSync) -> Bool {
        // Newly turned on, or path changed — treat as a reset
        if current.backupDirEnabled && !previous.backupDirEnabled { return true }
        if current.backupDirPath != previous.backupDirPath { return true }

        // Retention days dropped (lower number = stricter), or newly set
        switch (previous.backupDirRetentionDays, current.backupDirRetentionDays) {
        case (nil, let new?) where new > 0: return true
        case (let old?, let new?) where new > 0 && new < old: return true
        default: break
        }

        // Size limit shrank or newly set
        if let newLimit = current.backupDirSizeLimit, !newLimit.isEmpty {
            let newBytes = ScheduledSync.parseSizeToBytes(newLimit) ?? Int64.max
            let oldBytes = previous.backupDirSizeLimit
                .flatMap(ScheduledSync.parseSizeToBytes) ?? Int64.max
            if newBytes < oldBytes { return true }
        }

        return false
    }

    /// Run retention + size-limit cleanup for a sync immediately.
    /// Safe to call from outside a running sync — used when the user changes
    /// retention settings and wants the policy enforced right away.
    func enforceRetentionNow(for sync: ScheduledSync) async {
        guard sync.backupDirEnabled else { return }

        if let sizeLimit = sync.backupDirSizeLimit, !sizeLimit.isEmpty {
            await cleanupBackupDirectory(sync: sync, sizeLimit: sizeLimit)
        }

        if let days = sync.backupDirRetentionDays, days > 0,
           let backupPath = sync.getBackupDirBasePath(),
           let remote = sync.destinationRemote {
            await VersioningMaintenanceManager.shared.performMaintenanceAfterSync(
                syncName: sync.name,
                remoteName: remote,
                backupDirPath: backupPath,
                retentionDays: days,
                sizeLimit: sync.backupDirSizeLimit,
                // Retention needs both of these to decide whether a version it
                // is about to delete is the LAST copy of that path. Without
                // them it can only prune blind, and blind pruning is how the
                // one version a user actually needed disappeared.
                syncID: sync.id,
                destinationFs: sync.destinationFsString
            )
        }
    }

    @MainActor
    func deleteScheduledSync(_ sync: ScheduledSync) {
        scheduledSyncs.removeAll { $0.id == sync.id }
        saveScheduledSyncs()
        updateTriggerMonitoring()
        #if os(iOS)
        Task {
            await scheduleBackgroundTasks()
        }
        #endif
    }

    @MainActor
    func toggleSync(_ sync: ScheduledSync) {
        if let index = scheduledSyncs.firstIndex(where: { $0.id == sync.id }) {
            scheduledSyncs[index].isEnabled.toggle()
            saveScheduledSyncs()
            updateTriggerMonitoring()
            #if os(iOS)
            Task {
                await scheduleBackgroundTasks()
            }
            #endif
        }
    }

    // MARK: - Sync Execution

    /// Launches a sync Task, stores a handle in activeSyncTasks so cancelSync() can
    /// cancel the Swift Task immediately rather than waiting for a stalled network request.
    ///
    /// User-initiated triggers (`.manual`, `.appIntent`) follow last-in-
    /// wins semantics: any prior task for this sync id is cancelled (and
    /// any rclone-side job group is best-effort stopped in the
    /// background), then a fresh Task is spawned immediately. The new
    /// Task does NOT wait on cancelSync to finish — `executeSync` skips
    /// both the in-flight dedupe and the concurrency limiter for user
    /// triggers, so the user's click runs right now no matter what else
    /// is queued. The original "Run Now silently dropped" bug came from
    /// the dedupe guard + queue limiter combining to swallow clicks.
    @MainActor
    private func launchSync(_ sync: ScheduledSync, triggeredBy trigger: SyncTrigger) {
        let isUserInitiated: Bool
        switch trigger {
        case .manual, .appIntent:
            isUserInitiated = true
        case .timeInterval, .volumeMount, .fileChange:
            isUserInitiated = false
        }

        if isUserInitiated {
            // Tear down any prior instance so its progress UI stops
            // updating. The rclone-side job group is stopped in the
            // background by `stopRcloneJobGroup(named:)` rather than via
            // `cancelSync(_:)` — calling cancelSync here would race with
            // the new Task we install below: cancelSync reads
            // activeSyncTasks[sync.id] AFTER we've installed our new
            // task, so it would cancel the *fresh* task and Run Now
            // would silently die. The user's click was getting eaten by
            // its own preemption.
            if let existing = activeSyncTasks[sync.id] {
                print("⏩ Manual run for '\(sync.name)' preempting in-flight sync (last-in-wins)")
                existing.cancel()
                activeSyncTasks[sync.id] = nil
                Task { [weak self] in await self?.stopRcloneJobGroup(named: sync.name) }
                // Drop the prior execution row immediately so the UI
                // shows the fresh start instead of confusing two rows.
                activeExecutions.removeAll { $0.syncId == sync.id }
                NotificationCenter.default.post(name: .syncExecutionStateChanged, object: nil)
            }
            // Force-clear the in-flight flag so executeSync's dedupe
            // guard (which still applies to scheduled triggers if they
            // race) won't trip on a freshly cancelled run.
            clearScheduledSyncInFlight(sync.id)
        }

        #if os(iOS)
        // Run Now: ask iOS to keep the process alive after the user leaves the app
        // (BGContinuedProcessingTask, iOS 26+). Falls back silently to the old behaviour.
        if trigger == .manual {
            ContinuedSyncRunner.requestKeepAlive(syncID: sync.id, name: sync.name)
        }
        #endif

        let token = UUID()
        let task = Task {
            await executeSync(sync, triggeredBy: trigger)
            #if os(iOS)
            await MainActor.run { ContinuedSyncRunner.runFinished(syncID: sync.id) }
            #endif
            // Drop the handle so cancelSync() doesn't try to cancel a completed task,
            // but ONLY if it is still ours: a preempting Run Now installs its own
            // handle while this (cancelled) run is still unwinding, and clearing
            // that one left the fresh run uncancellable.
            if activeSyncTaskTokens[sync.id] == token {
                activeSyncTasks[sync.id] = nil
                activeSyncTaskTokens[sync.id] = nil
            }
        }
        activeSyncTasks[sync.id] = task
        activeSyncTaskTokens[sync.id] = token
    }

    @MainActor
    func executeSyncManually(_ sync: ScheduledSync) {
        launchSync(sync, triggeredBy: .manual)
    }

    /// Run BiSync with force flag (allows sync even with errors)
    @MainActor
    func runBiSyncWithForce(_ sync: ScheduledSync) {
        guard sync.syncType == .bisync else { return }
        // The run is launched from THIS copy, not re-read from storage, and the
        // caller (ScheduledSyncView) hands us the row as listed — flag off. Set
        // it on the copy too, or the one-shot is stored, cleared after the run,
        // and never seen by rclone.
        var launched = sync
        launched.bisyncForce = true
        if let index = scheduledSyncs.firstIndex(where: { $0.id == sync.id }) {
            scheduledSyncs[index].bisyncForce = true
            saveScheduledSyncs()
        }
        launchSync(launched, triggeredBy: .manual)
    }

    /// Run BiSync with check-sync-only flag (validate without syncing)
    @MainActor
    func runBiSyncCheckOnly(_ sync: ScheduledSync) {
        guard sync.syncType == .bisync else { return }
        // The run is launched from THIS copy, not re-read from storage, and the
        // caller (ScheduledSyncView) hands us the row as listed — flag off. Set
        // it on the copy too, or the one-shot is stored, cleared after the run,
        // and never seen by rclone.
        var launched = sync
        launched.bisyncCheckSyncOnly = true
        if let index = scheduledSyncs.firstIndex(where: { $0.id == sync.id }) {
            scheduledSyncs[index].bisyncCheckSyncOnly = true
            saveScheduledSyncs()
        }
        launchSync(launched, triggeredBy: .manual)
    }

    /// Run BiSync with resync flag (re-initialize sync state)
    @MainActor
    func runBiSyncWithResync(_ sync: ScheduledSync) {
        guard sync.syncType == .bisync else { return }
        // The run is launched from THIS copy, not re-read from storage, and the
        // caller (ScheduledSyncView) hands us the row as listed — flag off. Set
        // it on the copy too, or the one-shot is stored, cleared after the run,
        // and never seen by rclone.
        var launched = sync
        launched.bisyncResync = true
        if let index = scheduledSyncs.firstIndex(where: { $0.id == sync.id }) {
            scheduledSyncs[index].bisyncResync = true
            saveScheduledSyncs()
        }
        launchSync(launched, triggeredBy: .manual)
    }

    /// Run Photos Backup with force flag (re-export all files regardless of whether they exist)
    @MainActor
    func runPhotosBackupWithForce(_ sync: ScheduledSync) {
        guard sync.syncType == .photosBackup else { return }
        if let index = scheduledSyncs.firstIndex(where: { $0.id == sync.id }) {
            scheduledSyncs[index].photosForceBackup = true
            saveScheduledSyncs()
        }
        launchSync(sync, triggeredBy: .manual)
    }

    /// Change one sync's recurring-maintenance record (schedule, last-run stamps)
    /// and persist it. The integrity service stamps `last*At` through here.
    @MainActor
    func updateMaintenance(syncID: UUID, _ mutate: (inout SyncMaintenance) -> Void) {
        guard let index = scheduledSyncs.firstIndex(where: { $0.id == syncID }) else { return }
        mutate(&scheduledSyncs[index].maintenance)
        saveScheduledSyncs()
    }

    /// Whether a sync is mid-run right now.
    @MainActor
    func isRunning(syncID: UUID) -> Bool {
        activeExecutions.contains { $0.syncId == syncID }
    }

    @MainActor
    func executeSyncWithTrigger(_ sync: ScheduledSync, trigger: SyncTrigger) {
        launchSync(sync, triggeredBy: trigger)
    }

    /// Best-effort POST to `job/stopgroup` for a given group name,
    /// without touching `activeSyncTasks` or producing any UI side
    /// effects. Used by `launchSync` when preempting a prior in-flight
    /// instance so we don't conflict with rclone-side state, but we
    /// can't go through `cancelSync` because that races with the new
    /// Task we're installing. Errors are swallowed: failure to stop the
    /// old group is annoying (zombie progress lines) but should never
    /// block the user's fresh Run Now click.
    nonisolated private func stopRcloneJobGroup(named groupName: String) async {
        let rcUrl = await Rclone.getInstance().getRcUrl().appendingPathComponent("job/stopgroup")
        var request = URLRequest(url: rcUrl)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let password = Rclone.getInstance().sharedPassword
        if !password.isEmpty {
            let loginString = "\(defaultUser):\(password)"
            if let data = loginString.data(using: .utf8) {
                request.setValue("Basic \(data.base64EncodedString())", forHTTPHeaderField: "Authorization")
            }
        }
        request.httpBody = try? JSONSerialization.data(withJSONObject: ["group": groupName])
        _ = try? await CertificateTrustHelper.sharedTrustingSession.data(for: request)
    }

    func cancelSync(_ sync: ScheduledSync) async throws {
        print("🛑 Cancelling sync: \(sync.name)")

        // For Photos Backup syncs, cancel via PhotosBackupManager
        if sync.syncType == .photosBackup {
            print("🛑 Cancelling Photos Backup via PhotosBackupManager")
            await PhotosBackupManager.shared.cancelExport()
        }

        // Call job/stopgroup to stop all jobs in this sync's group (for rclone-based syncs)
        let rcUrl = await Rclone.getInstance().getRcUrl().appendingPathComponent("job/stopgroup")

        var request = URLRequest(url: rcUrl)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")

        // Add HTTP Basic Auth
        let password = Rclone.getInstance().sharedPassword
        if !password.isEmpty {
            let user = defaultUser
            let loginString = "\(user):\(password)"
            if let loginData = loginString.data(using: .utf8) {
                let base64LoginString = loginData.base64EncodedString()
                request.setValue("Basic \(base64LoginString)", forHTTPHeaderField: "Authorization")
            }
        }

        let params: [String: Any] = ["group": sync.name]
        request.httpBody = try JSONSerialization.data(withJSONObject: params)

        if DEBUG_MODE {
            // Before stopping, query job/list to see what jobs exist
            let jobListUrl = await Rclone.getInstance().getRcUrl().appendingPathComponent("job/list")
            var jlReq = URLRequest(url: jobListUrl)
            jlReq.httpMethod = "POST"
            jlReq.setValue("application/json", forHTTPHeaderField: "Content-Type")
            if !password.isEmpty {
                let loginString = "\(defaultUser):\(password)"
                if let loginData = loginString.data(using: .utf8) {
                    jlReq.setValue("Basic \(loginData.base64EncodedString())", forHTTPHeaderField: "Authorization")
                }
            }
            jlReq.httpBody = try JSONSerialization.data(withJSONObject: [:] as [String: Any])
            if let (jlData, _) = try? await CertificateTrustHelper.sharedTrustingSession.data(for: jlReq),
               let jlStr = String(data: jlData, encoding: .utf8) {
                print("🐛 [DEBUG] job/list BEFORE stopgroup for '\(sync.name)': \(jlStr)")
            }
        }

        let (stopData, stopResponse) = try await CertificateTrustHelper.sharedTrustingSession.data(for: request)
        _ = stopData; _ = stopResponse  // suppress unused warnings when DEBUG_MODE is off

        if DEBUG_MODE {
            let httpResp = stopResponse as? HTTPURLResponse
            let stopBody = String(data: stopData, encoding: .utf8) ?? "nil"
            print("🐛 [DEBUG] job/stopgroup response HTTP \(httpResp?.statusCode ?? -1): \(stopBody)")
        }

        // Cancel the Swift Task running this sync's polling loop.
        // Without this, the Task stays alive waiting on a stalled URLSession request
        // (60-second default timeout), keeping isScheduledSyncInFlight = true and
        // blocking any retry attempt until the app is force-quit.
        let taskToCancel = await MainActor.run { activeSyncTasks[sync.id] }
        taskToCancel?.cancel()
        await MainActor.run { activeSyncTasks[sync.id] = nil }

        // Fetch final transferred files before deleting stats
        var cancelledExecution: SyncExecution? = nil
        // Get execution in a single MainActor block to avoid race condition with stale index
        if var execution = await MainActor.run(body: { activeExecutions.first(where: { $0.syncId == sync.id }) }) {
            var finalIds = Set<String>()
            await fetchCompletedTransfers(syncName: sync.name, execution: &execution, pollCount: 0, transferringFiles: [], processedTransferIds: &finalIds)

            // Mark as cancelled
            execution.status = .cancelled
            execution.endDate = Date()
            execution.errorMessage = String(localized: "Sync was cancelled")
            execution.progress = 0  // Reset progress for cancelled syncs

            cancelledExecution = execution
            print("✅ Captured final transferred files before stats deletion")
        }

        // Delete stats for this sync group
        await deleteStatsForGroup(sync.name)

        // Save the cancelled execution to file storage and update UI
        if let execution = cancelledExecution {
            // Use rclone's reported bytes only. getifaddrs() is system-wide
            // and gets contaminated by every other process on the device, so
            // we used to over-report by gigabytes whenever any other app was
            // also using the network. rclone's core/stats `bytes` counter is
            // per-sync and deterministic — record that.
            NetworkTrafficMonitor.shared.endTracking(syncId: sync.id)
            let realBytes = execution.bytesTransferred
            let finalExecution = execution
            executionStorage.saveExecution(finalExecution)
            print("📊 Bandwidth (cancel): recorded \(realBytes) bytes from rclone core/stats")
            BandwidthStore.shared.record(syncId: sync.id, syncName: sync.name, bytes: realBytes)
            clearActiveBytes(for: sync.id)

            // Update scheduled sync status on main thread
            await MainActor.run {
                if let index = scheduledSyncs.firstIndex(where: { $0.id == sync.id }) {
                    scheduledSyncs[index].lastRunDate = Date()
                    scheduledSyncs[index].lastRunStatus = .cancelled
                    saveScheduledSyncs()
                }

                // Remove from active executions and trigger UI update
                activeExecutions.removeAll { $0.syncId == sync.id }
                objectWillChange.send()
                NotificationCenter.default.post(name: .syncExecutionStateChanged, object: nil)
            }
        } else {
            // Execution wasn't found (may have already completed), just remove it
            await MainActor.run {
                activeExecutions.removeAll { $0.syncId == sync.id }
                NotificationCenter.default.post(name: .syncExecutionStateChanged, object: nil)
            }
        }

        print("✅ Cancelled sync: \(sync.name)")
    }

    /// rclone CLI's `--max-delete` default for bisync (cmd/bisync DefaultMaxDelete).
    nonisolated static let bisyncDefaultMaxDelete = 50

    /// Sync-engine QA (`Scripts/sync-engine-qa.sh`): the isolated test identity
    /// (ES_FSKIT_TEST App Group, its own bundle id) may run a sync ONLY while
    /// every RC call is routed to the loopback QA daemon serving a temp config.
    /// Always false in Release — the override does not exist there.
    nonisolated static var isolatedSyncQAActive: Bool {
        #if DEBUG
        return Rclone.qaOverrideURL != nil
        #else
        return false
        #endif
    }

    #if DEBUG
    /// Test hooks for the trigger-time map that decides whether an interval has elapsed.
    func setLastTriggerTimeForTesting(_ date: Date, for id: UUID) { setLastTriggerTime(date, for: id) }
    func lastTriggerTimeForTesting(for id: UUID) -> Date? { getLastTriggerTime(for: id) }

    /// Test hook: the Task a manual/scheduled launch installed for `id`, so an
    /// integration test can await the real run instead of polling with sleeps.
    @MainActor func runningTaskForTesting(_ id: UUID) -> Task<Void, Never>? {
        activeSyncTasks[id]
    }

    /// Test hook: drive the file-change path (`executeSyncForChangedPaths`)
    /// with an explicit change list, as a debounced FSEvents batch would,
    /// without arming a real watcher.
    @MainActor func runChangedPathsForTesting(_ sync: ScheduledSync, changedPaths: [String], watchedLocalPath: String) async {
        await executeSyncForChangedPaths(sync, changedPaths: changedPaths, watchedLocalPath: watchedLocalPath)
    }
    #endif

    private func executeSync(_ sync: ScheduledSync, triggeredBy trigger: SyncTrigger) async {
        // Without a plan nothing runs, however it was triggered. The sync stays saved.
        guard FreeAccess.automationAllowed else {
            if trigger == .manual { FreeAccess.requestPaid(.automation) }
            return
        }
        // FSKit test variant: never execute a sync, from any trigger.
        //
        // This is the single chokepoint every trigger funnels through
        // (timeInterval, volumeMount, fileChange, manual, appIntent), so one
        // guard here covers them all — including the "First time, trigger
        // immediately" branch of `setupTimeIntervalMonitoring`, which fires on
        // EVERY cold launch because `_lastTriggerTimes` is in-memory only and
        // therefore always empty at startup. On a build sharing production
        // identity that means every enabled sync runs against real cloud
        // remotes seconds after launch, with no user action. The test variant
        // has its own App Group and so has no saved syncs at all, but this
        // guard makes the guarantee structural rather than incidental.
        if ESAppGroup.isFSKitTestVariant && !Self.isolatedSyncQAActive {
            fputs("[ES_FSKIT_TEST] executeSync suppressed for '\(sync.name)' (trigger: \(trigger))\n", stderr)
            return
        }

        // Network check: skip if on an expensive or restricted network (scheduled triggers only)
        let isScheduledTrigger: Bool
        switch trigger {
        case .manual, .appIntent:
            isScheduledTrigger = false
        case .timeInterval, .volumeMount, .fileChange:
            isScheduledTrigger = true
        }

        // User-initiated runs (Run Now / App Intent) bypass the in-flight
        // dedupe so the latest click always wins. Scheduled triggers keep
        // the dedupe — we don't want a stuck timer firing a parallel run
        // of the same sync. `launchSync` handles preempting any prior
        // user-initiated run for the same id before we get here.
        if isScheduledTrigger && isScheduledSyncInFlight(sync.id) {
            print("⏭️ Skipping duplicate sync '\(sync.name)': already queued or running")
            return
        }

        // A destination that has just throttled us gets a rest before we ask
        // again — hammering it is what earned the throttle. Scheduled triggers
        // only: "Run Now" always means now, and the owner asking for it
        // overrides any back-off we chose for them.
        if isScheduledTrigger {
            let backoffUntil = await MainActor.run {
                scheduledSyncs.first(where: { $0.id == sync.id })?.failureStreak.backoffUntil
            }
            if let backoffUntil, Date() < backoffUntil {
                print("🐌 Skipping scheduled sync '\(sync.name)': backing off after a rate-limited run until \(backoffUntil)")
                return
            }
        }

        if isScheduledTrigger && SharedData.skipScheduledSyncsOnExpensiveNetwork && NetworkStatus.isCurrentNetworkExpensive {
            print("📶 Skipping scheduled sync '\(sync.name)': expensive or restricted network detected")
            return
        }

        // Battery check: skip if on battery power (scheduled triggers only)
        if isScheduledTrigger && SharedData.skipScheduledSyncsOnBatteryPower {
            let isOnBattery: Bool
            #if os(iOS)
            await MainActor.run { UIDevice.current.isBatteryMonitoringEnabled = true }
            let batteryState = await MainActor.run { UIDevice.current.batteryState }
            isOnBattery = batteryState == .unplugged
            print("🔋 [Battery] iOS state: \(batteryState.rawValue), isOnBattery: \(isOnBattery)")
            #elseif os(macOS)
            let isLowPower = ProcessInfo.processInfo.isLowPowerModeEnabled
            let isPluggedIn = Self.isMacConnectedToPower()
            isOnBattery = isLowPower || !isPluggedIn
            print("🔋 [Battery] macOS lowPower: \(isLowPower), pluggedIn: \(isPluggedIn), isOnBattery: \(isOnBattery)")
            #else
            isOnBattery = false
            #endif
            if isOnBattery {
                print("🔋 Skipping scheduled sync '\(sync.name)': device is on battery power")
                return
            } else {
                print("🔋 [Battery] Device is on power, proceeding with sync '\(sync.name)'")
            }
        } else if isScheduledTrigger {
            print("🔋 [Battery] Skip on battery is disabled (setting: \(SharedData.skipScheduledSyncsOnBatteryPower))")
        }

        // Bandwidth cap check: pause scheduled syncs when daily or monthly cap is exceeded.
        if isScheduledTrigger && BandwidthStore.shared.isBandwidthCapReached {
            print("📊 Skipping scheduled sync '\(sync.name)': bandwidth cap reached")
            await MainActor.run { self.bandwidthCapPaused = true }
            return
        }

        // Register as in-flight before entering the concurrency queue
        markScheduledSyncInFlight(sync.id)

        defer {
            clearScheduledSyncInFlight(sync.id)
            // The Task handle is dropped by `launchSync`, which knows whether the
            // handle in `activeSyncTasks` still belongs to the run that is ending.
        }

        // The persisted status now agrees with the gate: while this id is in
        // flight, `lastRunStatus` says so. See `markRunStarted`.
        let statusBeforeRun = await MainActor.run { markRunStarted(syncId: sync.id) }

        // Concurrency limiter (max 2 at once) only applies to scheduled
        // triggers. Run Now means run NOW — making the user wait behind a
        // long backup just because the limiter is full defeats the point.
        let useLimiter = isScheduledTrigger
        var holdsLimiter = false
        if useLimiter {
            // Bounded. An unbounded wait here holds the in-flight gate — and
            // therefore drops every trigger for this sync — for exactly as
            // long as whatever is ahead of it stays stuck.
            holdsLimiter = await syncLimiter.acquire(timeout: Self.scheduledLimiterWait)
            guard holdsLimiter else {
                let minutes = Int(Self.scheduledLimiterWait / 60)
                print("⏳ Skipping scheduled sync '\(sync.name)': no free slot after \(minutes)m — the next trigger will retry")
                syncScanLog.notice("""
                    ⏳ [\(LogRedaction.name(sync.name), privacy: .public)] waited \(LogRedaction.text(minutes), privacy: .public)m for a \
                    concurrency slot and gave up; the next scheduled trigger will retry
                    """)
                await MainActor.run { clearRunStartedIfIdle(syncId: sync.id, previous: statusBeforeRun) }
                return
            }
        }
        defer {
            if holdsLimiter {
                Task { await syncLimiter.release() }
            }
        }

        print("🔄 Executing sync: \(sync.name) (triggered by: \(trigger.displayName))")

        // Update last trigger time
        setLastTriggerTime(Date(), for: sync.id)

        // ONE instant for the whole run.
        //
        // The dated backup dir (`--backup-dir=.../2026-08-03_02-00-00`) used to
        // be derived from an implicit `Date()` inside the job builder, while
        // the catalog recorded its own `Date()` a moment later. A run that
        // straddled a second boundary therefore catalogued a directory rclone
        // never created, and Time Portal would offer a restore from a snapshot
        // that doesn't exist. Everything that needs "when did this run start"
        // — the execution record, the backup dir name, and the manifest — reads
        // this single value.
        let runStartedAt = Date()

        // Create execution record
        var execution = SyncExecution(
            syncId: sync.id,
            startDate: runStartedAt,
            status: .running,
            triggeredBy: trigger
        )

        // Recovery-subsystem bookkeeping. Nothing in BackupRunRecorder may fail
        // a sync (see its header); this is fire-and-hold — we keep the runID so
        // the settle path can close the record out.
        let runID = await BackupRunRecorder.shared.begin(sync: sync, startedAt: runStartedAt)

        // Add to active executions on main thread
        let executionToAdd = execution
        await MainActor.run { [executionToAdd] in
            activeExecutions.append(executionToAdd)
            NotificationCenter.default.post(name: .syncExecutionStateChanged, object: nil)
        }

        do {
            if DEBUG_MODE {
                print("🐛 [DEBUG] ========== SYNC START: '\(sync.name)' ==========")
                print("🐛 [DEBUG] Trigger: \(trigger.displayName)")
                print("🐛 [DEBUG] Timestamp: \(ISO8601DateFormatter().string(from: Date()))")
            }

            // Snapshot network counters before sync to track real bandwidth
            NetworkTrafficMonitor.shared.beginTracking(syncId: sync.id)

            // Perform the sync operation
            try await performSync(sync: sync, execution: &execution, runStartedAt: runStartedAt)
            #if os(macOS)
            // iCloud Drive keeps Desktop and Documents as links into the home folder; the main sync
            // stores a placeholder for a link, so the real folders are backed up here, in the same run.
            try await runICloudDesktopDocumentsPhases(parent: sync, execution: &execution, runStartedAt: runStartedAt)
            #endif

            if DEBUG_MODE {
                print("🐛 [DEBUG] ========== SYNC RETURNED: '\(sync.name)' ==========")
                print("🐛 [DEBUG] bytesTransferred: \(execution.bytesTransferred)")
                print("🐛 [DEBUG] totalBytes: \(execution.totalBytes)")
                print("🐛 [DEBUG] filesTransferred: \(execution.filesTransferred)")
                print("🐛 [DEBUG] totalFiles: \(execution.totalFiles)")
                print("🐛 [DEBUG] checks: \(execution.checks ?? -1)")
                print("🐛 [DEBUG] errors: \(execution.errors ?? -1)")
                print("🐛 [DEBUG] deletes: \(execution.deletes ?? -1)")
                print("🐛 [DEBUG] errorMessage: \(execution.errorMessage ?? "nil")")
                print("🐛 [DEBUG] Timestamp: \(ISO8601DateFormatter().string(from: Date()))")
            }

            // Check for real errors and set appropriate status
            execution.endDate = Date()
            execution.progress = 1.0
            var hasRealErrors = false
            var realErrorCount = 0

            // If there were errors during the sync, fetch detailed error information
            if let errorCount = execution.errors, errorCount > 0 {
                print("📋 Fetching detailed errors for sync '\(sync.name)' - reported error count: \(errorCount)")
                let (detailedErrors, appleDoubleCount) = await fetchDetailedErrors(syncName: sync.name)

                // Adjust error count by subtracting ._ file errors
                realErrorCount = errorCount - appleDoubleCount
                execution.errors = realErrorCount
                // `appleDoubleCount` is really everything discounted — ._ files
                // AND unactionable errors (see fetchDetailedErrors). Surface it
                // as "skipped" rather than letting it vanish.
                if !execution.errorListSeen { execution.skipped = appleDoubleCount > 0 ? appleDoubleCount : nil }
                print("📋 Error count adjustment: \(errorCount) total - \(appleDoubleCount) AppleDouble = \(realErrorCount) real errors")

                if let detailedErrors = detailedErrors {
                    // Real errors occurred (not just ._ files)
                    hasRealErrors = true
                    if execution.errorMessage == nil || execution.errorMessage!.isEmpty {
                        execution.errorMessage = String(localized: "Sync completed with \(realErrorCount) error(s):\n\(detailedErrors)")
                    } else {
                        execution.errorMessage! += "\n\nDetailed Errors:\n\(detailedErrors)"
                    }
                    if appleDoubleCount > 0 {
                        print("⚠️ Sync completed with errors: \(sync.name) - \(realErrorCount) error(s) (\(appleDoubleCount) AppleDouble errors ignored)")
                    } else {
                        print("⚠️ Sync completed with errors: \(sync.name) - \(realErrorCount) error(s)")
                    }
                } else {
                    // Only ._ file errors occurred
                    print("✅ Errors were only AppleDouble (._ file) related (\(appleDoubleCount) files) - marking sync as successful")
                    execution.errorMessage = nil
                }
            } else if execution.errors == 0 && execution.errorMessage != nil {
                // Error count is zero but error message is set - this can happen if errors were
                // adjusted to zero during polling. Clear the error message.
                print("✅ Error count is zero but error message was set - clearing it")
                execution.errorMessage = nil
            }

            // Set status based on whether there were real errors
            if hasRealErrors {
                execution.status = .failed
            } else {
                execution.status = .completed
            }

            // Update scheduled sync on main thread
            let finalStatus: ScheduledSync.SyncStatus = hasRealErrors ? .failed : .completed
            // Snapshot before the hop: `execution` is a var and can't cross an
            // isolation boundary by reference.
            let filesChanged = execution.filesTransferred + (execution.deletes ?? 0)
            // Persisted alongside the status so a relaunch can still say WHY.
            // `nil` on a clean run clears any stale reason from last time.
            let finalRunError = hasRealErrors
                ? ScheduledSync.truncatedRunError(explainedFailure(execution.errorMessage, sync: sync))
                : nil
            // Whether to interrupt the owner about a run that finished WITH
            // errors. Decided inside the same main-actor hop that records the
            // outcome, because the answer depends on what the streak already
            // knows, and returned out of it rather than written through a
            // captured var.
            let runHadRealErrors = hasRealErrors
            let partialFailureDecision: SyncNotificationDecision = await MainActor.run {
                var decision: SyncNotificationDecision = .silent
                if let index = scheduledSyncs.firstIndex(where: { $0.id == sync.id }) {
                    scheduledSyncs[index].lastRunDate = Date()
                    scheduledSyncs[index].lastRunStatus = finalStatus
                    scheduledSyncs[index].lastRunError = finalRunError

                    // Streak bookkeeping. A run that moved data counts as a
                    // success even when some files errored: counting it as a
                    // failure would let three permanently unreadable files trip
                    // the seven-day notification forever, which is the exact
                    // kind of nagging this whole mechanism exists to stop.
                    if runHadRealErrors {
                        decision = scheduledSyncs[index].failureStreak.recordPartialSuccess(
                            kind: SyncFailureClassifier.classify(finalRunError, sourcePath: sync.sourcePath),
                            text: finalRunError
                        )
                    } else {
                        scheduledSyncs[index].failureStreak.recordSuccess()
                    }

                    // After successful BiSync, mark as initialized (no more resync needed by default)
                    if scheduledSyncs[index].syncType == .bisync && !scheduledSyncs[index].bisyncInitialized {
                        scheduledSyncs[index].bisyncInitialized = true
                        print("  - BiSync initialized (first sync complete)")
                    }
                    // Clear one-time BiSync flags
                    if scheduledSyncs[index].bisyncResync {
                        scheduledSyncs[index].bisyncResync = false
                        print("  - BiSync resync flag cleared")
                    }
                    if scheduledSyncs[index].bisyncCheckSyncOnly {
                        scheduledSyncs[index].bisyncCheckSyncOnly = false
                        print("  - BiSync check-sync-only flag cleared")
                    }
                    if scheduledSyncs[index].bisyncForce {
                        scheduledSyncs[index].bisyncForce = false
                        print("  - BiSync force flag cleared")
                    }
                    // Clear one-time Photos Backup force flag
                    if scheduledSyncs[index].photosForceBackup {
                        scheduledSyncs[index].photosForceBackup = false
                        print("  - Photos Backup force flag cleared")
                    }
                    saveScheduledSyncs()
                }
                postSyncWriteNotification(for: sync, filesChanged: filesChanged)
                return decision
            }

            // A run that reached the "completed" branch successfully released
            // the lock, so any prior streak of lock failures is over.
            await MainActor.run { consecutiveLockFailures[sync.id] = 0 }

            // Close out the catalog record. `runStartedAt` is the SAME instant
            // the backup dir was named from, so the manifest points at a
            // directory rclone actually wrote.
            //
            // Detached, deliberately. The close-out enumerates the backup dir
            // and, once a day, the destination's whole live tree — for a home
            // backup on an sftp NAS that is tens of thousands of READDIRs —
            // and it was awaited HERE, on the run's critical path, with the
            // execution still shown as Running at 100 % and the in-flight
            // gate still held. "Home — FORTRESS" sat like that for 48 minutes
            // after rclone had finished, until the reaper cancelled it — and
            // the Go walk, uncancellable, carried on regardless. Bookkeeping
            // does not decide when a backup is done: the run is recorded,
            // released and shown finished first, and the catalog catches up
            // on its own budget (see BackupRunRecorder's enumeration budgets).
            let closeOutFinishedAt = execution.endDate ?? Date()
            let closeOutStats = Self.manifestStats(from: execution, abortReason: finalRunError)
            let closeOutOutcome: BackupManifest.Outcome = hasRealErrors ? .completedWithErrors : .completed
            Task.detached(priority: .utility) {
                await BackupRunRecorder.shared.finish(
                    runID: runID,
                    sync: sync,
                    startedAt: runStartedAt,
                    finishedAt: closeOutFinishedAt,
                    outcome: closeOutOutcome,
                    stats: closeOutStats
                )
            }

            // Send notification based on result
            if hasRealErrors {
                // The run finished, so there is no streak to wait out — but it
                // still speaks at most once per distinct problem rather than
                // once per run. A destination that refuses the same handful of
                // files every night used to produce a notification every
                // night; now it produces one, and the count stays visible in
                // the sync's status row either way.
                if sync.notifyOnFailure, case .actionable(let kind) = partialFailureDecision {
                    sendNotification(
                        title: String(localized: "‘\(sync.name)’ finished with errors"),
                        body: String(localized: "\(realErrorCount) item(s) didn’t transfer. \(kind.advice)"),
                        isError: true
                    )
                } else if sync.notifyOnFailure {
                    print("🔕 [\(sync.name)] completed with \(realErrorCount) error(s) — already reported this problem; see the sync's status")
                }
            } else if sync.notifyOnSuccess {
                // Send success notification only if truly successful
                sendNotification(
                    title: String(localized: "‘\(sync.name)’ finished"),
                    body: String(localized: "Everything is backed up."),
                    isError: false
                )
            }

            // Successful scheduled sync — count as a significant win and maybe ask for a review
            AppStoreRatingManager.shared.recordSignificantAction()

            // Perform versioning maintenance if retention is configured
            if sync.backupDirEnabled && (sync.backupDirRetentionDays ?? 0) > 0 {
                Task.detached(priority: .utility) {
                    await VersioningMaintenanceManager.shared.performMaintenanceAfterSync(
                        syncName: sync.name,
                        remoteName: sync.destinationRemote ?? "",
                        backupDirPath: sync.backupDirPath,
                        retentionDays: sync.backupDirRetentionDays,
                        sizeLimit: sync.backupDirSizeLimit,
                        // See enforceRetentionNow — these two are what let
                        // retention prove a version survives elsewhere before
                        // it deletes the copy it is looking at.
                        syncID: sync.id,
                        destinationFs: sync.destinationFsString
                    )
                }
            }

            // Follow-once external symlink targets. The pre-scan inside performSync
            // collected paths that live outside the source tree and aren't covered by
            // another sync; back them up under sync.externalSymlinkTargetsRoot now.
            // Failure here is non-fatal — the main sync already succeeded.
            let externalTargets = await MainActor.run { [syncId = sync.id] in
                pendingExternalSymlinkTargets.removeValue(forKey: syncId) ?? []
            }
            if !externalTargets.isEmpty && !hasRealErrors {
                do {
                    try await runExternalSymlinkFollowOnce(sync: sync, targets: externalTargets)
                } catch {
                    print("⚠️ External symlink follow-once partial failure: \(error.localizedDescription)")
                }
            }

            print("✅ Sync completed: \(sync.name)")
        } catch is CancellationError {
            print("⚠️ Sync cancelled: \(sync.name)")

            // Mark as cancelled
            execution.status = .cancelled
            execution.endDate = Date()
            execution.errorMessage = String(localized: "Sync was cancelled")

            // Update scheduled sync on main thread
            await MainActor.run {
                if let index = scheduledSyncs.firstIndex(where: { $0.id == sync.id }) {
                    scheduledSyncs[index].lastRunDate = Date()
                    scheduledSyncs[index].lastRunStatus = .cancelled
                    scheduledSyncs[index].lastRunError = "Cancelled."
                    saveScheduledSyncs()
                }
            }

            // Detached: the close-out lists the backup dir.
            Task.detached(priority: .utility) {
                await BackupRunRecorder.shared.abort(
                    sync: sync,
                    startedAt: runStartedAt,
                    reason: "Cancelled."
                )
            }

            // Don't send notification for cancellations - they're normal for background tasks
            // and shouldn't alarm the user
        } catch let guardAbort as BackupDeleteGuardAbort {
            // The delete guard refused the run. This MUST be caught ahead of the
            // generic handler below: that one classifies anything whose message
            // contains "stopped" as a user cancellation, and every guard reason
            // says "was stopped before it ran". Misfiled as a cancellation, the
            // most important refusal the app can make would produce no
            // notification and no record at all.
            //
            // A refused backup is a state the user MUST be told about — a silent
            // no-op here looks identical to a healthy run that had nothing to do.
            print("🛑 Delete guard aborted sync '\(sync.name)': \(guardAbort.reason)")

            execution.status = .failed
            execution.endDate = Date()
            execution.errorMessage = guardAbort.reason

            let abortReason = ScheduledSync.truncatedRunError(guardAbort.reason)
            await MainActor.run {
                if let index = scheduledSyncs.firstIndex(where: { $0.id == sync.id }) {
                    scheduledSyncs[index].lastRunDate = Date()
                    scheduledSyncs[index].lastRunStatus = .failed
                    scheduledSyncs[index].lastRunError = abortReason
                    saveScheduledSyncs()
                }
                // A guard abort is not a lock-contention streak; clear it so the
                // next genuine lock failure starts counting from one.
                consecutiveLockFailures[sync.id] = 0
            }

            // Detached: the close-out lists the backup dir.
            Task.detached(priority: .utility) {
                await BackupRunRecorder.shared.abort(
                    sync: sync,
                    startedAt: runStartedAt,
                    reason: guardAbort.reason
                )
            }

            // Notify unconditionally, NOT gated on `notifyOnFailure`. That
            // setting is about routine sync errors; "your backup refused to run
            // because your source looks wiped" is not routine, and the user
            // silencing per-file failures did not ask to be kept in the dark
            // about a stopped backup.
            sendNotification(
                title: "Backup Stopped for Safety",
                body: guardAbort.reason,
                isError: true
            )
        } catch {
            let errorMessage = error.localizedDescription.lowercased()
            // A deliberate abort carries its own kind (rate limited, interrupted) and
            // its message says "stopped" on purpose - matching on that wording read
            // every one of them as the user pressing Cancel, so a throttled or
            // vanished run was recorded as cancelled, never backed off, and never
            // counted toward the failure streak.
            let isCancellation = !(error is SyncRunAborted) &&
                                (errorMessage.contains("cancel") ||
                                errorMessage.contains("stopped") ||
                                errorMessage.contains("interrupt"))

            if isCancellation {
                print("⚠️ Sync cancelled: \(sync.name)")

                // Mark as cancelled
                execution.status = .cancelled
                execution.endDate = Date()
                execution.errorMessage = String(localized: "Sync was cancelled")

                // Update scheduled sync on main thread
                await MainActor.run {
                    if let index = scheduledSyncs.firstIndex(where: { $0.id == sync.id }) {
                        scheduledSyncs[index].lastRunDate = Date()
                        scheduledSyncs[index].lastRunStatus = .cancelled
                        scheduledSyncs[index].lastRunError = "Cancelled."
                        saveScheduledSyncs()
                    }
                }

                // Detached: the close-out lists the backup dir.
                Task.detached(priority: .utility) {
                    await BackupRunRecorder.shared.abort(
                        sync: sync,
                        startedAt: runStartedAt,
                        reason: "Cancelled."
                    )
                }

                // Don't send notification for cancellations
                print("ℹ️ Cancellation notification suppressed (user-initiated)")
            } else {
                print("❌ Sync failed: \(sync.name) - \(error.localizedDescription)")

                // rclone reports a tripped `--max-delete` as a bare fatal
                // error, which reads to the user as an unexplained failure.
                // Swap in the real explanation before it is stored or shown.
                var failureText = explainedFailure(error.localizedDescription, sync: sync)

                // Say what actually happened. Left alone, a sleep-killed run
                // stores rclone's "job not found" — which is true of the RC
                // server and tells the owner nothing about their backup. The
                // classifier below reaches the same verdict independently;
                // this is only the wording that gets shown and stored.
                if SystemSleepMonitor.didSleep(since: runStartedAt) {
                    failureText = String(localized: "This run was interrupted when the Mac went to sleep, so its result is unknown. The next scheduled run will pick up whatever didn't finish.")
                }

                // What KIND of failure this is decides everything downstream:
                // the status the run is recorded under, and whether the owner
                // is interrupted about it at all. A run this app stopped on
                // purpose already knows its own answer; anything else is read
                // off the error text.
                let failureKind: SyncFailureKind = {
                    if let aborted = error as? SyncRunAborted { return aborted.kind }
                    if case PhotosBackupError.lockAcquisitionFailed = error {
                        // Another device or a stale TTL holds the lock. Nothing
                        // the owner can do, and the next tick usually clears it.
                        return .interrupted
                    }
                    // The machine slept while this run was in flight. Whatever
                    // the error text says, it is describing the sleep: the
                    // sockets died, the post-wake health check restarted the RC
                    // server, and the job the poll loop was watching went with
                    // it ("job not found"). The result is UNKNOWN, not failed,
                    // and accusing the destination — or worse, telling the
                    // owner to go sign in again — is the wrong answer to a
                    // closed lid. Checked BEFORE the text classifier for
                    // exactly that reason.
                    if SystemSleepMonitor.didSleep(since: runStartedAt) {
                        print("🌙 [\(sync.name)] the system slept during this run — recording interrupted, not failed")
                        return .interrupted
                    }
                    return SyncFailureClassifier.classify(failureText, sourcePath: sync.sourcePath)
                }()

                // A throttled run is not a broken one. Recording it under its
                // own status is what lets the status row say "Rate limited"
                // instead of showing the owner a red Failed badge for a
                // destination that is merely busy.
                let recordedStatus: ScheduledSync.SyncStatus = {
                    switch failureKind {
                    case .rateLimited: return .rateLimited
                    // A sleep, a lock held elsewhere, a job the RC lost on
                    // restart: the run did not fail, it did not finish. Its
                    // own status keeps it off the red badge and out of the
                    // failure streak — see SyncFailureStreak.recordInterruption.
                    case .interrupted: return .interrupted
                    default: return .failed
                    }
                }()

                // Mark as failed
                execution.status = recordedStatus
                execution.endDate = Date()
                execution.errorMessage = failureText

                // Update scheduled sync on main thread
                let storedFailure = ScheduledSync.truncatedRunError(failureText)
                await MainActor.run {
                    if let index = scheduledSyncs.firstIndex(where: { $0.id == sync.id }) {
                        scheduledSyncs[index].lastRunDate = Date()
                        scheduledSyncs[index].lastRunStatus = recordedStatus
                        scheduledSyncs[index].lastRunError = storedFailure
                        saveScheduledSyncs()
                    }
                }

                // A run that tripped the in-transfer brake stopped ITSELF; that
                // is an abort, not an ordinary failure, and the catalog should
                // say so.
                let trippedGuard = BackupDeleteGuard.isMaxDeleteTripped(errorText: error.localizedDescription)
                // Detached for the same reason as the success path: a failed
                // run's close-out still walks the destination once a day, and
                // this is the path that held "Home — FORTRESS" open for 48
                // minutes with the streak and reason never updated.
                let closeOutFinishedAt = execution.endDate ?? Date()
                let closeOutStats = Self.manifestStats(from: execution, abortReason: storedFailure)
                Task.detached(priority: .utility) {
                    if trippedGuard {
                        await BackupRunRecorder.shared.abort(
                            sync: sync,
                            startedAt: runStartedAt,
                            reason: failureText
                        )
                    } else {
                        await BackupRunRecorder.shared.finish(
                            runID: runID,
                            sync: sync,
                            startedAt: runStartedAt,
                            finishedAt: closeOutFinishedAt,
                            outcome: .failed,
                            stats: closeOutStats
                        )
                    }
                }

                // Suppress notifications for transient Photos-Backup lock
                // contention. A single lock failure is almost always a TTL
                // race or a brief overlap with another device — the next
                // scheduled tick clears it. Only surface a notification if
                // the same sync has failed to acquire the lock several runs
                // in a row, which is the signal of a genuinely stuck lock.
                let isLockFailure: Bool
                if case PhotosBackupError.lockAcquisitionFailed = error {
                    isLockFailure = true
                } else {
                    isLockFailure = false
                }
                let suppressLockNotification: Bool = await MainActor.run {
                    if isLockFailure {
                        let next = (consecutiveLockFailures[sync.id] ?? 0) + 1
                        consecutiveLockFailures[sync.id] = next
                        let suppress = next < Self.lockFailureNotifyThreshold
                        if suppress {
                            print("🔕 Lock-acquire failure #\(next) for \(sync.name) — suppressing notification (threshold \(Self.lockFailureNotifyThreshold))")
                        } else {
                            print("🔔 Lock-acquire failure #\(next) for \(sync.name) — notifying (threshold reached)")
                        }
                        return suppress
                    } else {
                        // Any non-lock failure resets the streak; the next
                        // lock failure will start counting from 1 again.
                        consecutiveLockFailures[sync.id] = 0
                        return false
                    }
                }

                if trippedGuard {
                    // The in-transfer delete brake fired. Like the pre-flight
                    // guard above, this is never suppressed: "your backup was
                    // about to delete most of your files" is the single most
                    // important thing this app can say.
                    sendNotification(
                        title: String(localized: "Backup stopped for safety"),
                        body: failureText,
                        isError: true
                    )
                } else if suppressLockNotification {
                    print("🔕 [\(sync.name)] lock contention — suppressed ahead of the failure classifier")
                } else {
                    // Everything else goes through the one gate: notify only
                    // when the owner can act on it, or when it has been going
                    // wrong long enough to be real.
                    await recordRunFailure(
                        syncId: sync.id,
                        syncName: sync.name,
                        notifyOnFailure: sync.notifyOnFailure,
                        kind: failureKind,
                        text: storedFailure
                    )
                }
            }
        }

        // Check if execution is still in activeExecutions
        // If not, it means cancelSync already handled it - don't overwrite!
        let executionId = execution.id
        let stillActive = await MainActor.run {
            activeExecutions.contains(where: { $0.id == executionId })
        }

        if stillActive {
            // Fetch final transferred files before deleting stats
            // This ensures we capture all completed transfers in the activity log
            print("📋 Fetching final transferred files before stats deletion...")
            var finalIds = Set<String>()
            await fetchCompletedTransfers(syncName: sync.name, execution: &execution, pollCount: 0, transferringFiles: [], processedTransferIds: &finalIds)
            print("✅ Captured final transferred files")

            // Delete stats for this sync group
            await deleteStatsForGroup(sync.name)

            // Record rclone's per-sync bytes from core/stats. The interface
            // delta from getifaddrs() is system-wide and gets contaminated
            // by every other process's traffic — it routinely over-reported
            // by GB whenever any other app was on the network.
            NetworkTrafficMonitor.shared.endTracking(syncId: sync.id)
            let realBytes = execution.bytesTransferred
            let finalExecution = execution
            executionStorage.saveExecution(finalExecution)
            BandwidthStore.shared.record(syncId: sync.id, syncName: sync.name, bytes: realBytes)
            clearActiveBytes(for: sync.id)
            print("📊 Bandwidth: recorded \(realBytes) bytes from rclone core/stats")

            // Remove from active executions and trigger UI update on main thread
            await MainActor.run { [finalExecution] in
                activeExecutions.removeAll { $0.id == finalExecution.id }
                // Trigger SwiftUI update for recentExecutions computed property
                objectWillChange.send()
                NotificationCenter.default.post(name: .syncExecutionStateChanged, object: nil)
            }
        } else {
            // Execution was already handled by cancelSync - just clean up stats and tracking
            _ = NetworkTrafficMonitor.shared.endTracking(syncId: sync.id) // Clean up tracker
            print("ℹ️ Execution was already finalized by cancelSync - skipping save to preserve cancelled state")
            await deleteStatsForGroup(sync.name)
        }
    }

    private func deleteStatsForGroup(_ groupName: String) async {
        do {
            print("🗑️ Deleting stats group: \(groupName)")

            let rcUrl = await Rclone.getInstance().getRcUrl().appendingPathComponent("core/stats-delete")

            var request = URLRequest(url: rcUrl)
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")

            // Add HTTP Basic Auth
            let password = Rclone.getInstance().sharedPassword
            if !password.isEmpty {
                let user = defaultUser
                let loginString = "\(user):\(password)"
                if let loginData = loginString.data(using: .utf8) {
                    let base64LoginString = loginData.base64EncodedString()
                    request.setValue("Basic \(base64LoginString)", forHTTPHeaderField: "Authorization")
                }
            }

            let params: [String: Any] = ["group": groupName]
            request.httpBody = try JSONSerialization.data(withJSONObject: params)

            let (_, _) = try await CertificateTrustHelper.sharedTrustingSession.data(for: request)

            print("✅ Stats group deleted: \(groupName)")
        } catch {
            print("❌ Failed to delete stats group \(groupName): \(error)")
        }
    }

    // MARK: - RC Helper

    /// Calls a synchronous rclone RC endpoint and throws on HTTP error.
    ///
    /// `timeout` defaults to the shared session's own (60 s), which suits the
    /// single-file endpoints. Batched work must pass something generous — a
    /// `sync/copy` carrying hundreds of files routinely runs for minutes, and
    /// timing out would dump the whole batch into the per-file retry path.
    private func callRcloneRC(endpoint: String, json: [String: Any],
                              timeout: TimeInterval? = nil) async throws {
        _ = try await callRcloneRCReturningData(endpoint: endpoint, json: json, timeout: timeout)
    }

    private func callRcloneRCReturningData(endpoint: String, json: [String: Any],
                                           timeout: TimeInterval? = nil) async throws -> Data {
        let rcUrl = await Rclone.getInstance().getRcUrl().appendingPathComponent(endpoint)
        var request = URLRequest(url: rcUrl)
        if let timeout { request.timeoutInterval = timeout }
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let password = Rclone.getInstance().sharedPassword
        if !password.isEmpty {
            let loginString = "\(defaultUser):\(password)"
            if let loginData = loginString.data(using: .utf8) {
                request.setValue("Basic \(loginData.base64EncodedString())", forHTTPHeaderField: "Authorization")
            }
        }
        request.httpBody = try JSONSerialization.data(withJSONObject: json)
        let (data, response) = try await CertificateTrustHelper.sharedTrustingSession.data(for: request)
        if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            let body = String(data: data, encoding: .utf8) ?? ""
            // Tag auth refusals from the LOOPBACK RC server so the classifier
            // does not read them as the owner's remote credentials failing.
            // Without this a password roll mid-run surfaces as "Sign-in
            // needed" against a remote that is perfectly healthy — see
            // SyncFailureClassifier.rcLoopbackMarker.
            let message = (http.statusCode == 401 || http.statusCode == 403)
                ? "\(SyncFailureClassifier.rcLoopbackMarker) HTTP \(http.statusCode) from the local rclone RC server. \(body)"
                : body
            throw NSError(domain: "ScheduledSyncManager", code: http.statusCode,
                          userInfo: [NSLocalizedDescriptionKey: message])
        }
        return data
    }

    /// Files (relative paths) already in a watcher run's hourly version folder.
    /// Empty when the folder does not exist yet, nil when it could not be read.
    private func heldVersions(in folderFs: String, timeout: TimeInterval) async -> Set<String>? {
        struct Listing: Decodable {
            struct Item: Decodable { let Path: String }
            let list: [Item]
        }
        do {
            let data = try await callRcloneRCReturningData(
                endpoint: "operations/list",
                json: ["fs": folderFs, "remote": "", "opt": ["recurse": true, "filesOnly": true]],
                timeout: timeout)
            let listing = try JSONDecoder().decode(Listing.self, from: data)
            return Set(listing.list.map { FileChangeVersioning.key($0.Path) })
        } catch {
            if error.localizedDescription.contains("directory not found") { return [] }
            print("⚠️ [FileChange] couldn't read \(folderFs): \(error.localizedDescription)")
            return nil
        }
    }

    /// Size of one destination file, nil when there is no file there.
    private func destinationFileSize(fs: String, remote: String, timeout: TimeInterval) async throws -> Int64? {
        struct Stat: Decodable {
            struct Item: Decodable { let Size: Int64; let IsDir: Bool }
            let item: Item?
        }
        let data = try await callRcloneRCReturningData(
            endpoint: "operations/stat", json: ["fs": fs, "remote": remote], timeout: timeout)
        guard let item = try JSONDecoder().decode(Stat.self, from: data).item, !item.IsDir else { return nil }
        return item.Size
    }

    private struct FileChangeRunResult: Sendable {
        var transferred = 0
        var deleted = 0
        var errors = 0
        var saved: [(folderFs: String, paths: Set<String>)]?
        var savedComplete = true
        var guardReason: String?
    }

    /// Copies a whole batch of changed files with ONE `sync/copy` RC job, using
    /// rclone's `--files-from` to name them, instead of one `operations/copyfile`
    /// job per file.
    ///
    /// Two things make this matter beyond the obvious round-trip saving:
    ///
    /// * rclone keeps every finished job in its RC registry. At one job per
    ///   changed file a home-folder watch produced ~195k retained jobs in 14
    ///   hours; batching cuts job creation by ~99.6%.
    /// * `--files-from` implies no-traverse, so rclone never runs the recursive
    ///   `fs/walk` over the destination. That walk is what accumulated 31k
    ///   goroutines blocked on a `--checkers`-sized channel.
    ///
    /// Returns false if the batch failed for any reason. The caller then retries
    /// that chunk file-by-file, so per-file error classification still decides
    /// what counts as an error and what is silently skipped.
    /// The `_config` a WATCHER copy should carry, from the sync's own settings.
    ///
    /// The file-change paths used to send no `_config` at all, so every
    /// real-time copy ran on rclone's global defaults no matter what the sync
    /// was configured to do. Two consequences, both observed against a NAS
    /// over SFTP:
    ///
    ///   * `IgnoreChecksum` never arrived, so rclone hash-verified every
    ///     copied file after transfer. Over SFTP a hash is an `md5sum` run
    ///     over the connection, and on a busy home folder the watcher fires
    ///     continuously — 112 concurrent SSH sessions and a pegged crypto
    ///     daemon, while the owner had explicitly turned checksums OFF and
    ///     watched it change nothing.
    ///   * `Transfers`/`Checkers` never arrived either, so `SyncConcurrencyPolicy`
    ///     — the whole point of which is to spend concurrency only where a
    ///     check is free — was bypassed for real-time copies.
    ///
    /// Deliberately NOT included: `BackupDir`, `DeleteExcluded` and the delete
    /// guard. A watcher copy names specific files and never deletes, so the
    /// delete brakes have nothing to hold, and versioning every keystroke-sized
    /// change into `.previous-versions` is a different feature, not this fix.
    /// `--list-cutoff` for every job this manager starts. Below this many
    /// entries a directory listing is sorted in memory; above it rclone spills
    /// to disk and re-creates each object on read-back — a STAT per file on
    /// sftp, a HEAD per object on S3. The bridge shipped 50 for years, so
    /// nearly every directory paid one extra round trip per entry, and a NAS
    /// that refuses STAT turned each into "sorter: failed to re-create
    /// object". 100k entries is ~50 MB in memory; rclone's default is 1M.
    /// Kept equal to `Rclone.listCutoffFloor`, which pins the global.
    nonisolated static let listCutoff = ScheduledSync.listCutoffForDisplay
    /// Upload chunk size pinned on iOS destinations. Must be a power of two (Google Drive
    /// rejects 10M); 8M keeps per-file memory small and is valid for every backend.
    nonisolated static let iOSUploadChunkSize = "8M"

    private func fileChangeConfigOverrides(for sync: ScheduledSync) -> [String: Any] {
        var overrides: [String: Any] = [:]
        overrides["ListCutoff"] = Self.listCutoff
        if sync.ignoreChecksum { overrides["IgnoreChecksum"] = true }
        if sync.useSizeOnly { overrides["SizeOnly"] = true }
        if !sync.modifyWindow.isEmpty { overrides["ModifyWindow"] = sync.modifyWindow }
        #if os(iOS) || os(macOS)
        overrides["Transfers"] = SyncConcurrencyPolicy.transfers(
            sourceRemote: sync.sourceRemote,
            destinationRemote: sync.destinationRemote
        )
        overrides["Checkers"] = SyncConcurrencyPolicy.checkers(
            sourceRemote: sync.sourceRemote,
            destinationRemote: sync.destinationRemote
        )
        #endif
        return overrides
    }

    private func copyBatchViaFilesFrom(
        relPaths: [String],
        srcFs: String,
        dstFs: String,
        syncName: String,
        configOverrides: [String: Any],
        timeout: TimeInterval
    ) async -> Bool {
        guard !relPaths.isEmpty else { return true }

        let listURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("es-filechange-\(UUID().uuidString).lst")
        defer { try? FileManager.default.removeItem(at: listURL) }
        do {
            // Trailing newline keeps rclone from dropping the last entry.
            try (relPaths.joined(separator: "\n") + "\n")
                .write(to: listURL, atomically: true, encoding: .utf8)
        } catch {
            print("⚠️ [FileChange] \(syncName): couldn't stage files-from list — \(error.localizedDescription)")
            return false
        }

        // FilesFrom must travel ALONE. rclone rejects it alongside any other
        // filter with:
        //   "the usage of --files-from overrides all other filters, it should
        //    be used alone or with --files-from-raw"
        // Sending the sync's FilterRule here as belt-and-braces therefore
        // failed every batch (66 observed on build 1022) and silently fell
        // through to the per-file loop — correct output, but none of the
        // batching win. Dropping the rules is safe rather than merely
        // necessary: FilterPruner.excludesChangedFile already applied this
        // sync's exclude/include rules, in Swift, before any path reached this
        // batch, and --files-from means "exactly these files, nothing else".
        let filter: [String: Any] = ["FilesFrom": [listURL.path]]

        var json: [String: Any] = [
            "srcFs": srcFs,
            "dstFs": dstFs,
            "_filter": filter,
            // Reuse one stats group per sync rather than letting rclone mint a
            // per-job group — MaxStatsGroups is 1000 and auto groups churn it.
            "_group": syncName
        ]
        // The sync's own settings, which this path used to drop on the floor.
        // See fileChangeConfigOverrides.
        if !configOverrides.isEmpty { json["_config"] = configOverrides }

        do {
            // A few hundred files over a slow remote takes far longer than the
            // session's 60 s default; matches SecureDropManager's RC timeout.
            // The caller narrows it further to whatever is left of the run's
            // budget, so no single chunk can outlive the deadline the run is
            // being held to — a request timeout longer than the budget makes
            // the budget a suggestion.
            try await callRcloneRC(endpoint: "sync/copy", json: json, timeout: timeout)
            return true
        } catch {
            print("⚠️ [FileChange] \(syncName): batch of \(relPaths.count) file(s) failed, retrying per-file — \(error.localizedDescription)")
            return false
        }
    }

    // MARK: - Targeted File Change Sync

    /// For `.fileChange` triggers on local-source copy/sync configs: copies only the
    /// specific files that changed rather than running a full rclone scan.
    /// Falls back to a full `executeSync` for bisync, move, and photos backup types.
    @MainActor
    private func executeSyncForChangedPaths(
        _ sync: ScheduledSync,
        changedPaths: [String],
        watchedLocalPath: String
    ) async {
        guard FreeAccess.automationAllowed else { return }
        // Only handle local-source copy/sync — others need full logic.
        //
        // A one-file job is one of those: this path computes each changed
        // file's destination as its path RELATIVE to the watched root, and for
        // a single-file source the watched root is the file's directory, not
        // the sync's source. The full run already resolves the file directly
        // and costs one RC call, so there is nothing to optimise here.
        guard (sync.syncType == .copy || sync.syncType == .sync),
              sync.sourceRemote == nil,
              !sync.effectiveSingleFile else {
            await executeSync(sync, triggeredBy: .fileChange)
            return
        }

        // Network check: skip if on an expensive or restricted network
        if SharedData.skipScheduledSyncsOnExpensiveNetwork && NetworkStatus.isCurrentNetworkExpensive {
            print("📶 Skipping file-change sync '\(sync.name)': expensive or restricted network detected")
            return
        }

        // Battery check: skip if on battery power
        if SharedData.skipScheduledSyncsOnBatteryPower {
            let isOnBattery: Bool
            #if os(iOS)
            UIDevice.current.isBatteryMonitoringEnabled = true
            isOnBattery = UIDevice.current.batteryState == .unplugged
            #elseif os(macOS)
            isOnBattery = ProcessInfo.processInfo.isLowPowerModeEnabled || !Self.isMacConnectedToPower()
            #else
            isOnBattery = false
            #endif
            if isOnBattery {
                print("🔋 Skipping file-change sync '\(sync.name)': device is on battery power")
                return
            }
        }

        // Mark in-flight BEFORE the first await. Multiple watcher Tasks may pass the
        // isScheduledSyncInFlight guard at the callsite before any of them yields, because
        // the guard check and the mark were separated by `await ensureServerRunning()`.
        // By marking here (synchronously, before any yield), subsequent Tasks' guards will
        // call isScheduledSyncInFlight → inFlightQueue.sync, which blocks until this barrier
        // completes, and then returns true — dropping the duplicate.
        markScheduledSyncInFlight(sync.id)
        defer { clearScheduledSyncInFlight(sync.id) }
        let statusBeforeRun = markRunStarted(syncId: sync.id)

        // Everything from here until this function returns holds the gate, so
        // everything from here has a deadline. Without one, the run's only
        // bound was the sum of its RC calls — 34 chunks × a one-hour request
        // timeout for a busy home folder — which is how a watcher run held
        // the gate, and `fileChangeLimiter` behind it, for four and a half
        // hours while five syncs went nowhere.
        let deadline = Date().addingTimeInterval(Self.fileChangeRunBudget)

        let serverReady = await Rclone.getInstance().ensureServerRunning()
        guard serverReady else {
            print("⚠️ [FileChange] Rclone server not ready for '\(sync.name)'")
            clearRunStartedIfIdle(syncId: sync.id, previous: statusBeforeRun)
            return
        }

        // Serialise against other file-change batches first, then take a slot
        // in the general sync limiter. Order matters — see `fileChangeLimiter`.
        guard await fileChangeLimiter.acquire(timeout: Self.fileChangeLimiterWait) else {
            let minutes = Int(Self.fileChangeLimiterWait / 60)
            print("⏳ [FileChange] \(sync.name): no free slot after \(minutes)m — the next window will retry")
            clearRunStartedIfIdle(syncId: sync.id, previous: statusBeforeRun)
            return
        }
        defer { Task { await fileChangeLimiter.release() } }

        guard await syncLimiter.acquire(timeout: Self.fileChangeLimiterWait) else {
            let minutes = Int(Self.fileChangeLimiterWait / 60)
            print("⏳ [FileChange] \(sync.name): no general sync slot after \(minutes)m — the next window will retry")
            clearRunStartedIfIdle(syncId: sync.id, previous: statusBeforeRun)
            return
        }
        defer { Task { await syncLimiter.release() } }
        noteScheduledSyncProgress(sync.id)

        // Recovery-subsystem bookkeeping, exactly as `executeSync` does it.
        //
        // This path was missed when the recorder was wired in, and the omission
        // was invisible: a file-change run completes, sets `lastRunStatus` to
        // completed and notifies — it just catalogues nothing. Every sync
        // carrying a `fileChange` trigger therefore ran successfully forever
        // while never appearing in Time Portal at all. Both Home backups are
        // exactly that shape, which is why "my Mac's home folder" was missing
        // from a recovery browser that was otherwise working.
        //
        // Placed after the limiters, so the in-flight barrier above still marks
        // before the first await, and after security scope is irrelevant — the
        // recorder only needs the run's start instant.
        let runStartedAt = Date()
        // No `await`, unlike the identical call in `executeSync`: this function
        // is already main-actor isolated, so the hop is a no-op and
        // warnings-as-errors rejects the redundant marker.
        let runID = BackupRunRecorder.shared.begin(sync: sync, startedAt: runStartedAt)

        // Activate security-scoped bookmark for the source path
        var sourceURL: URL? = nil
        var didStartAccess = false
        if let bookmarkData = sync.sourceBookmarkData {
            var isStale = false
            #if os(macOS)
            let isExternal = sync.sourcePath.hasPrefix("/Volumes/")
            let resolveOptions: URL.BookmarkResolutionOptions = isExternal ? [] : .withSecurityScope
            sourceURL = try? URL(resolvingBookmarkData: bookmarkData, options: resolveOptions,
                                 bookmarkDataIsStale: &isStale)
            #else
            let iosOption = URL.BookmarkResolutionOptions(rawValue: 1 << 10)
            sourceURL = try? URL(resolvingBookmarkData: bookmarkData, options: [iosOption],
                                 bookmarkDataIsStale: &isStale)
            #endif
            if let url = sourceURL {
                didStartAccess = url.startAccessingSecurityScopedResource()
            }
        }
        defer {
            if didStartAccess { sourceURL?.stopAccessingSecurityScopedResource() }
        }

        // Create execution record
        var execution = SyncExecution(
            syncId: sync.id,
            startDate: Date(),
            status: .running,
            triggeredBy: .fileChange
        )
        activeExecutions.append(execution)
        NotificationCenter.default.post(name: .syncExecutionStateChanged, object: nil)

        // Prepare all values needed for the sync loop, then run it OFF the MainActor
        // to prevent UI freezes during rclone RC calls.
        let dstFsBase: String
        if let remote = sync.destinationRemote {
            let destPath = sync.destinationPath
            dstFsBase = destPath.isEmpty ? "\(remote):" : "\(remote):\(destPath)"
        } else {
            dstFsBase = sync.destinationPath
        }

        let srcBase = watchedLocalPath.hasSuffix("/") ? watchedLocalPath : watchedLocalPath + "/"
        let filterDict = sync.getRcloneFilterDict()
        // Built once per run, not per chunk: resolving the concurrency policy
        // reads (and may decrypt) rclone.conf, and this runs on every batch.
        let watcherConfigOverrides = fileChangeConfigOverrides(for: sync)
        let syncName = sync.name
        let syncType = sync.syncType
        let capturedPaths = changedPaths

        // rclone's operations/copyfile ignores `_filter` entirely (moveOrCopyFile has
        // no filter check), so the sync's exclude rules must be enforced here. Without
        // this, every FSEvents change to an excluded path (Library/Caches/**, etc.)
        // gets copied to the destination anyway — or, for macOS-protected files like
        // fileproviderd's DataVaults, fails with EPERM and fires a "Sync Error"
        // notification on every debounce window, forever.
        // The built-in exclusions must be enforced HERE too. They are merged into `_filter` for the
        // `sync/copy` path, but this watcher path never builds that dict — it prunes locally and
        // then issues copies directly. Leaving them out meant the defaults covered scheduled runs
        // and not file-change runs, which is the worse half to miss: FSEvents fires on exactly the
        // churn these patterns exist to ignore (container tmp, caches, build output), so the junk
        // would stream to the destination continuously between scheduled syncs.
        let defaultExcludePatterns = sync.applyDefaultExcludes ? DefaultSyncExcludes.syncFilters : []
        // Same reasoning for the sparse guard, and it matters more here than anywhere. This path
        // never runs the pre-scan, so the measurement that catches an unlisted sparse file has to
        // happen inline — and a VM disk image is written constantly while the VM runs, which means
        // FSEvents fires on it continuously. Without this, one `Docker.raw` would be re-copied at
        // its claimed size on every debounce window rather than once.
        let guardSparseFiles = sync.skipSparseFiles
        let syncId = sync.id
        let runDeadline = deadline
        let pruner = FilterPruner(
            excludePatterns: sync.filters.filter { $0.type == .exclude }.map(\.pattern)
                + defaultExcludePatterns,
            includePatterns: sync.filters.filter { $0.type == .include }.map(\.pattern)
        )
        // One decision per directory for the whole window, not one per changed file.
        let changedPathFilter = CachedChangedPathFilter(pruner)

        // Snapshot network counters before sync
        NetworkTrafficMonitor.shared.beginTracking(syncId: sync.id)

        // Version history: replaced and deleted files are moved aside, as on a full run.
        let versioning = FileChangeVersioning(sync: sync, runStartedAt: runStartedAt)

        // Delete guard. The same two brakes a full run has: refuse to delete
        // when the source looks gone, and cap how much one run may delete.
        // The newest run that holds a live tree, not the newest by clock: aborted
        // and extra-folder records hold none, and would switch the brake off.
        // An under-count only makes this brake stricter, and what it
        // holds back the next full run decides. Read off the main actor: the
        // catalog's lock can be held by a background retention pass.
        let catalogSyncID = sync.id
        let destinationCount = await Task.detached(priority: .utility) { () -> Int? in
            guard let count = BackupCatalog.shared?.latestRunCarryingLiveTree(syncID: catalogSyncID)?.liveEntryCount,
                  count > 0 else { return nil }
            return count
        }.value
        let (sourceReachable, shallowSourceCount) = Self.sourceReachability(for: sync)
        let deleteRefusal = BackupDeleteGuard.preflight(
            policy: sync.deleteGuardPolicy,
            syncType: syncType,
            sourceIsReachable: sourceReachable,
            sourceFileCount: shallowSourceCount,
            destinationFileCount: destinationCount
        ).abortReason
        let guardOverrides = BackupDeleteGuard.rcloneConfigOverrides(
            policy: sync.deleteGuardPolicy, syncType: syncType, destinationFileCount: destinationCount)
        let startingBudget = FileChangeDeleteBudget(
            maxFiles: guardOverrides["MaxDelete"] as? Int,
            maxBytes: (guardOverrides["MaxDeleteSize"] as? String).flatMap(ScheduledSync.parseSizeToBytes))
        let guardTripReason = BackupDeleteGuard.maxDeleteAbortReason(
            syncName: syncName, destinationFileCount: destinationCount)

        // Run the actual rclone work off MainActor to keep UI responsive
        let result = await Task.detached(priority: .userInitiated) { [weak self] () -> FileChangeRunResult in
            guard let self else { return FileChangeRunResult() }
            let fm = FileManager.default
            var transferred = 0
            var deleted = 0
            var errs = 0

            // ── Batched copy ────────────────────────────────────────────────
            // This used to issue ONE `operations/copyfile` RC job per changed
            // file. On a watch rooted at a home folder that sustained ~550 jobs
            // a minute indefinitely, and rclone retains every finished job in
            // its registry — 195k live jobs and a 54 GB Go heap after 14 hours.
            //
            // Eligible files now ride a single `sync/copy` per chunk via
            // `--files-from`, which also puts rclone in no-traverse mode and so
            // skips the recursive `fs/walk` that piled up 31k blocked
            // goroutines. Anything a chunk can't carry — deletions, unreadable
            // files, or a chunk that outright failed — falls through to the
            // per-file loop below, which keeps the existing error
            // classification (vanished / permission-denied / filtered) and its
            // notification suppression exactly as it was.
            var fallbackPaths: [String] = []
            var batchable: [(abs: String, rel: String)] = []

            // Pruning a debounce window's worth of a busy home folder is tens
            // of thousands of paths. It is fast, but it is not instant, and
            // the reaper has no way to tell "walking a big list" from "gone"
            // unless the walk says so.
            var prunedSinceKeepalive = 0

            for path in capturedPaths {
                prunedSinceKeepalive += 1
                if prunedSinceKeepalive >= 2_000 {
                    prunedSinceKeepalive = 0
                    self.noteScheduledSyncProgress(syncId)
                }
                guard path.hasPrefix(srcBase) else { continue }
                let relPath = String(path.dropFirst(srcBase.count))
                guard !relPath.isEmpty else { continue }
                if changedPathFilter.excludesChangedFile(relPath) {
                    if DEBUG_MODE {
                        print("🐛 [FileChange] \(syncName): skipped \(relPath) (excluded by sync filters)")
                    }
                    continue
                }
                // Mostly-holes check. One `lstat` per changed file, which is affordable here in a
                // way it is not on a full-tree walk — this loop sees a debounce window's worth of
                // changes, not a home folder. Logged at notice rather than DEBUG_MODE: unlike a
                // filter skip, nothing in the UI would otherwise explain why a file the user can
                // see changing never arrives at the destination.
                if guardSparseFiles,
                   let hit = SparseFileGuard.inspect(url: URL(fileURLWithPath: path), relativePath: relPath) {
                    let claimed = ByteCountFormatter.string(fromByteCount: hit.measurement.apparentBytes, countStyle: .file)
                    let real = ByteCountFormatter.string(fromByteCount: hit.measurement.allocatedBytes, countStyle: .file)
                    syncScanLog.notice("""
                        🕳️ [\(LogRedaction.name(syncName), privacy: .public)] Skipped sparse file \
                        \(LogRedaction.name(relPath), privacy: .public): reports \(LogRedaction.text(claimed), privacy: .public) \
                        but holds \(LogRedaction.text(real), privacy: .public).
                        """)
                    continue
                }
                // Only an existing, readable file can ride a files-from batch.
                // Everything else keeps the per-file path so it is reported the
                // same way it always was.
                if fm.fileExists(atPath: path), fm.isReadableFile(atPath: path) {
                    batchable.append((abs: path, rel: relPath))
                } else {
                    fallbackPaths.append(path)
                }
            }

            func listTimeout() -> TimeInterval {
                min(300, Self.remainingBudget(until: runDeadline) ?? 60)
            }
            var held: Set<String>? = []
            if let versioning, versioning.isDated {
                held = await self.heldVersions(in: versioning.hourFs, timeout: listTimeout())
            }
            // What the hourly folder held before this run, to tell apart what it adds.
            let heldAtStart = held
            var usedRunFolder = false

            var batchStart = 0
            while batchStart < batchable.count {
                guard let budget = Self.remainingBudget(until: runDeadline) else {
                    let left = batchable.count - batchStart
                    print("⏱️ [FileChange] \(syncName): out of time with \(left) file(s) left in this window — the next window will pick them up")
                    break
                }
                let batchEnd = min(batchStart + Self.fileChangeBatchSize, batchable.count)
                let chunk = Array(batchable[batchStart..<batchEnd])
                batchStart = batchEnd

                let plan = versioning?.copyPlan(chunk, held: held, path: \.rel)
                    ?? [(backupDir: nil, files: chunk)]
                for part in plan {
                    var overrides = watcherConfigOverrides
                    if let dir = part.backupDir {
                        overrides["BackupDir"] = dir
                        if dir == versioning?.runFs { usedRunFolder = true }
                    }
                    let copied = await self.copyBatchViaFilesFrom(
                        relPaths: part.files.map(\.rel),
                        srcFs: srcBase,
                        dstFs: dstFsBase,
                        syncName: syncName,
                        configOverrides: overrides,
                        timeout: min(3600, Self.remainingBudget(until: runDeadline) ?? budget))
                    self.noteScheduledSyncProgress(syncId)
                    if copied {
                        transferred += part.files.count
                        print("✅ [FileChange] \(syncName): copied \(part.files.count) file(s) in one batch")
                        if part.backupDir == versioning?.hourFs {
                            held?.formUnion(part.files.map { FileChangeVersioning.key($0.rel) })
                        }
                    } else {
                        // Retry the chunk file-by-file so a single bad file doesn't
                        // cost the whole batch, and so its failure is classified.
                        fallbackPaths.append(contentsOf: part.files.map(\.abs))
                        // The failed batch may have saved some of them already.
                        if let versioning, versioning.isDated, held != nil {
                            held = await self.heldVersions(in: versioning.hourFs, timeout: listTimeout())
                        }
                    }
                }
            }

            var deleteBudget = startingBudget
            var heldBack = 0

            var fallbackIndex = 0
            for path in fallbackPaths {
                fallbackIndex += 1
                guard Self.remainingBudget(until: runDeadline) != nil else {
                    let left = fallbackPaths.count - fallbackIndex + 1
                    print("⏱️ [FileChange] \(syncName): out of time with \(left) per-file retr(ies) left — the next window will pick them up")
                    break
                }
                guard path.hasPrefix(srcBase) else { continue }
                let relPath = String(path.dropFirst(srcBase.count))
                guard !relPath.isEmpty else { continue }

                // Skip anything the sync's own filters exclude — the file itself or
                // any ancestor directory. A full rclone run would never touch these.
                if changedPathFilter.excludesChangedFile(relPath) {
                    if DEBUG_MODE {
                        print("🐛 [FileChange] \(syncName): skipped \(relPath) (excluded by sync filters)")
                    }
                    continue
                }

                let fileURL = URL(fileURLWithPath: path)
                let relURL = URL(fileURLWithPath: relPath)
                let relDir = relURL.deletingLastPathComponent().relativePath
                let fileName = fileURL.lastPathComponent
                let srcDir = fileURL.deletingLastPathComponent().path

                let dstFs: String
                if relDir == "." {
                    dstFs = dstFsBase
                } else {
                    dstFs = dstFsBase.hasSuffix("/") ? "\(dstFsBase)\(relDir)" : "\(dstFsBase)/\(relDir)"
                }

                if fm.fileExists(atPath: path) {
                    // macOS DataVaults (fileproviderd internals, CloudKit caches, …)
                    // are unreadable by ANY process, Full Disk Access or not. Copying
                    // can never succeed, so retrying + notifying is pure noise.
                    guard fm.isReadableFile(atPath: path) else {
                        print("⚠️ [FileChange] \(syncName): skipped \(relPath) (source unreadable — macOS-protected)")
                        continue
                    }
                    var json: [String: Any] = [
                        "srcFs": srcDir,
                        "srcRemote": fileName,
                        "dstFs": dstFs,
                        "dstRemote": fileName
                    ]
                    if let filterDict { json["_filter"] = filterDict }
                    // Same settings the batch above carries. This is the retry
                    // path, so it runs on exactly the files a batch failed —
                    // dropping the config here would hash them one by one.
                    var overrides = watcherConfigOverrides
                    if let versioning,
                       let dir = versioning.copyPlan([relPath], held: held, path: { $0 }).first?.backupDir {
                        // This copy is rooted at the file's folder, so the version folder must be too.
                        overrides["BackupDir"] = relDir == "." ? dir : BackupFs.appending(dir, relDir)
                        if dir == versioning.runFs { usedRunFolder = true }
                    }
                    if !overrides.isEmpty { json["_config"] = overrides }
                    do {
                        try await self.callRcloneRC(
                            endpoint: "operations/copyfile",
                            json: json,
                            timeout: min(60, Self.remainingBudget(until: runDeadline) ?? 60))
                        transferred += 1
                        self.noteScheduledSyncProgress(syncId)
                        print("✅ [FileChange] \(syncName): copied \(relPath)")
                    } catch {
                        let desc = error.localizedDescription
                        if desc.contains("didn't match file filter") || desc.contains("filtered") {
                            if DEBUG_MODE {
                                print("🐛 [FileChange] \(syncName): skipped \(relPath) (excluded by filter)")
                            }
                        } else if desc.localizedCaseInsensitiveContains("operation not permitted")
                                    || desc.localizedCaseInsensitiveContains("permission denied") {
                            // Backstop for protected files that pass the readability
                            // probe but still EPERM on open — skip, don't notify.
                            print("⚠️ [FileChange] \(syncName): skipped \(relPath) (macOS denied read access)")
                        } else if !fm.fileExists(atPath: path)
                                    || desc.localizedCaseInsensitiveContains("no such file")
                                    || desc.localizedCaseInsensitiveContains("not found") {
                            // The file disappeared between the existence probe above
                            // and rclone opening it. A home folder churns through
                            // temp files, atomic-save swaps, lock files and SQLite
                            // WALs constantly, so a path that vanishes mid-flight is
                            // normal — not a failure worth counting or notifying on.
                            // Without this, a watch rooted at ~ produced a "Sync
                            // Error" notification on essentially every batch.
                            print("⚠️ [FileChange] \(syncName): skipped \(relPath) (vanished before copy)")
                        } else {
                            errs += 1
                            print("❌ [FileChange] \(syncName): failed to copy \(relPath) — \(desc)")
                        }
                    }
                } else if syncType == .sync {
                    if deleteRefusal != nil {
                        heldBack += 1
                        continue
                    }
                    let timeout = min(60, Self.remainingBudget(until: runDeadline) ?? 60)
                    do {
                        if deleteBudget.isLimited {
                            guard let size = try await self.destinationFileSize(
                                fs: dstFs, remote: fileName, timeout: timeout) else { continue }
                            guard deleteBudget.take(size: size) else {
                                heldBack += 1
                                continue
                            }
                        }
                        var json: [String: Any]
                        let endpoint: String
                        if let versioning {
                            let dir = versioning.deletionDir(for: relPath, held: held)
                            endpoint = "operations/movefile"
                            json = [
                                "srcFs": dstFs,
                                "srcRemote": fileName,
                                "dstFs": relDir == "." ? dir : BackupFs.appending(dir, relDir),
                                "dstRemote": fileName
                            ]
                            if !watcherConfigOverrides.isEmpty { json["_config"] = watcherConfigOverrides }
                            if dir == versioning.runFs { usedRunFolder = true }
                        } else {
                            endpoint = "operations/deletefile"
                            json = ["fs": dstFs, "remote": fileName]
                        }
                        if let filterDict { json["_filter"] = filterDict }
                        try await self.callRcloneRC(endpoint: endpoint, json: json, timeout: timeout)
                        held?.insert(FileChangeVersioning.key(relPath))
                        deleted += 1
                        self.noteScheduledSyncProgress(syncId)
                        print("🗑️ [FileChange] \(syncName): removed \(relPath) from destination")
                    } catch {
                        print("⚠️ [FileChange] \(syncName): delete skipped for \(relPath) (may not exist at destination)")
                    }
                }
            }

            // What this run actually put into version folders, for its record.
            // nil for a single undated folder, which the recorder lists as a whole.
            var saved: [(folderFs: String, paths: Set<String>)]?
            // False when a folder could not be read, so the list may be short.
            var savedComplete = true
            if let versioning, versioning.isDated {
                var folders: [(folderFs: String, paths: Set<String>)] = []
                if let after = await self.heldVersions(in: versioning.hourFs, timeout: listTimeout()) {
                    let added = after.subtracting(heldAtStart ?? after)
                    if !added.isEmpty { folders.append((versioning.hourFs, added)) }
                    if heldAtStart == nil { savedComplete = false }
                } else {
                    savedComplete = false
                }
                if usedRunFolder, versioning.runFs != versioning.hourFs {
                    if let after = await self.heldVersions(in: versioning.runFs, timeout: listTimeout()) {
                        if !after.isEmpty { folders.append((versioning.runFs, after)) }
                    } else {
                        savedComplete = false
                    }
                }
                saved = folders
            }

            var guardReason: String?
            if heldBack > 0 {
                guardReason = deleteRefusal ?? guardTripReason
                errs += 1
                print("🛑 [FileChange] \(syncName): delete guard kept \(heldBack) file(s) — \(guardReason ?? "")")
            }
            return FileChangeRunResult(transferred: transferred, deleted: deleted, errors: errs,
                                       saved: saved, savedComplete: savedComplete,
                                       guardReason: guardReason)
        }.value
        let filesTransferred = result.transferred
        let errors = result.errors

        // Finalise execution (back on MainActor)
        execution.endDate = Date()
        execution.filesTransferred = filesTransferred
        execution.errors = errors
        execution.status = errors > 0 ? .failed : .completed
        execution.progress = 1.0

        if let index = scheduledSyncs.firstIndex(where: { $0.id == sync.id }) {
            scheduledSyncs[index] = Self.applyingFileChangeOutcome(
                to: scheduledSyncs[index], errors: errors
            )
            if let reason = result.guardReason {
                scheduledSyncs[index].lastRunError = ScheduledSync.truncatedRunError(reason)
            }
            saveScheduledSyncs()
        }

        // Catalogue the run. See the matching `begin` above for why this path
        // needs it as much as the scheduled one does.
        var stats = BackupManifest.Stats(filesTransferred: filesTransferred, errors: errors)
        stats.filesDeleted = result.deleted
        stats.abortReason = result.guardReason
        await BackupRunRecorder.shared.finish(
            runID: runID,
            sync: sync,
            startedAt: runStartedAt,
            finishedAt: Date(),
            outcome: errors > 0 ? .completedWithErrors : .completed,
            stats: stats,
            saved: result.saved,
            savedComplete: result.savedComplete
        )

        if let reason = result.guardReason {
            // Not gated on `notifyOnFailure`: a guard that holds deletions back must be seen.
            let now = Date()
            let lastNotified = fileChangeErrorNotifiedAt[sync.id] ?? .distantPast
            if now.timeIntervalSince(lastNotified) >= Self.fileChangeErrorNotifyInterval {
                fileChangeErrorNotifiedAt[sync.id] = now
                sendNotification(title: "Sync Error", body: reason, isError: true)
            }
        } else if filesTransferred > 0 && sync.notifyOnSuccess {
            sendNotification(title: "Sync Updated",
                             body: "\(sync.name): \(filesTransferred) file(s) synced",
                             isError: false)
        } else if errors > 0 && sync.notifyOnFailure {
            let now = Date()
            let lastNotified = fileChangeErrorNotifiedAt[sync.id] ?? .distantPast
            if now.timeIntervalSince(lastNotified) >= Self.fileChangeErrorNotifyInterval {
                fileChangeErrorNotifiedAt[sync.id] = now
                sendNotification(title: "Sync Error",
                                 body: "\(sync.name): \(errors) file(s) failed",
                                 isError: true)
            } else {
                let ago = Int(now.timeIntervalSince(lastNotified))
                print("🔕 [FileChange] \(sync.name): \(errors) file(s) failed — notification suppressed (last sent \(ago)s ago, window \(Int(Self.fileChangeErrorNotifyInterval))s)")
            }
        } else if errors == 0 {
            // A clean pass ends the throttle window, so the next genuine failure
            // notifies immediately instead of waiting out a stale timer.
            fileChangeErrorNotifiedAt[sync.id] = nil
        }

        NetworkTrafficMonitor.shared.endTracking(syncId: sync.id)
        let realBytes = execution.bytesTransferred
        let finalExecution = execution
        executionStorage.saveExecution(finalExecution)
        print("📊 Bandwidth (changedPaths): recorded \(realBytes) bytes from rclone core/stats")
        BandwidthStore.shared.record(syncId: sync.id, syncName: sync.name, bytes: realBytes)
        clearActiveBytes(for: sync.id)
        activeExecutions.removeAll { $0.id == finalExecution.id }
        objectWillChange.send()
        NotificationCenter.default.post(name: .syncExecutionStateChanged, object: nil)
    }

    // MARK: - Targeted Photos Backup

    /// Backs up only the specific assets that changed (inserted or edited) rather than
    /// scanning the full Photos library. Called from `photoLibraryDidChange`.
    @MainActor
    func executeTargetedPhotosSync(_ sync: ScheduledSync, changedIdentifiers: Set<String>) async {
        guard FreeAccess.automationAllowed else { return }
        guard !isScheduledSyncInFlight(sync.id) else { return }

        // Network check: skip if on an expensive or restricted network
        if SharedData.skipScheduledSyncsOnExpensiveNetwork && NetworkStatus.isCurrentNetworkExpensive {
            print("📶 Skipping photos sync '\(sync.name)': expensive or restricted network detected")
            return
        }

        // Battery check: skip if on battery power
        if SharedData.skipScheduledSyncsOnBatteryPower {
            let isOnBattery: Bool
            #if os(iOS)
            UIDevice.current.isBatteryMonitoringEnabled = true
            isOnBattery = UIDevice.current.batteryState == .unplugged
            #elseif os(macOS)
            isOnBattery = ProcessInfo.processInfo.isLowPowerModeEnabled || !Self.isMacConnectedToPower()
            #else
            isOnBattery = false
            #endif
            if isOnBattery {
                print("🔋 Skipping photos sync '\(sync.name)': device is on battery power")
                return
            }
        }

        markScheduledSyncInFlight(sync.id)
        defer { clearScheduledSyncInFlight(sync.id) }
        let statusBeforeRun = markRunStarted(syncId: sync.id)

        guard await syncLimiter.acquire(timeout: Self.fileChangeLimiterWait) else {
            let minutes = Int(Self.fileChangeLimiterWait / 60)
            print("⏳ [Photos] \(sync.name): no free slot after \(minutes)m — the next library change will retry")
            clearRunStartedIfIdle(syncId: sync.id, previous: statusBeforeRun)
            return
        }
        defer { Task { await syncLimiter.release() } }

        var execution = SyncExecution(
            syncId: sync.id,
            startDate: Date(),
            status: .running,
            triggeredBy: .fileChange
        )
        activeExecutions.append(execution)
        NotificationCenter.default.post(name: .syncExecutionStateChanged, object: nil)

        // Snapshot network counters before photos sync
        NetworkTrafficMonitor.shared.beginTracking(syncId: sync.id)

        do {
            try await performPhotosBackup(sync: sync, execution: &execution,
                                          onlyLocalIdentifiers: changedIdentifiers)

            execution.endDate = Date()
            execution.progress = 1.0
            execution.status = (execution.errors ?? 0) > 0 ? .failed : .completed

            await MainActor.run {
                if let index = scheduledSyncs.firstIndex(where: { $0.id == sync.id }) {
                    scheduledSyncs[index].lastRunDate = Date()
                    scheduledSyncs[index].lastRunStatus = execution.status == .failed ? .failed : .completed
                    saveScheduledSyncs()
                }
            }
        } catch {
            execution.endDate = Date()
            execution.status = .failed
            execution.errorMessage = error.localizedDescription
        }

        NetworkTrafficMonitor.shared.endTracking(syncId: sync.id)
        let realBytes = execution.bytesTransferred
        let finalExecution = execution
        executionStorage.saveExecution(finalExecution)
        print("📊 Bandwidth (photos): recorded \(realBytes) bytes from rclone core/stats")
        BandwidthStore.shared.record(syncId: sync.id, syncName: sync.name, bytes: realBytes)
        clearActiveBytes(for: sync.id)
        activeExecutions.removeAll { $0.id == finalExecution.id }
        objectWillChange.send()
        NotificationCenter.default.post(name: .syncExecutionStateChanged, object: nil)
    }

    /// Clean up old backup directories to stay within the size limit
    /// This lists all date-stamped subdirectories in the backup base path,
    /// calculates their total size, and deletes the oldest ones until under the limit
    /// True when a directory name parses as a snapshot timestamp — the sync's
    /// own date format first, then the common fallbacks (mirrors
    /// VersioningMaintenanceManager.parseBackupDirectoryDate).
    static func isTimestampDirName(_ name: String, primaryFormat: String) -> Bool {
        var formats = ["yyyy-MM-dd_HH-mm-ss", "yyyyMMdd-HHmmss", "yyyy-MM-dd", "MM-dd-yyyy_HH-mm", "dd-MM-yyyy_HH-mm"]
        if !primaryFormat.isEmpty && !formats.contains(primaryFormat) {
            formats.insert(primaryFormat, at: 0)
        }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.isLenient = false
        for format in formats {
            formatter.dateFormat = format
            if formatter.date(from: name) != nil { return true }
        }
        return false
    }

    private func cleanupBackupDirectory(sync: ScheduledSync, sizeLimit: String) async {
        guard let basePath = sync.getBackupDirBasePath(),
              let sizeLimitBytes = ScheduledSync.parseSizeToBytes(sizeLimit) else {
            print("⚠️ Cannot cleanup backup directory: invalid configuration")
            return
        }

        let remote = sync.destinationRemote
        let backupFs: String
        if let remote = remote {
            backupFs = "\(remote):\(basePath)"
        } else {
            backupFs = basePath
        }

        print("🧹 Checking backup directory size limit: \(sizeLimit) for \(backupFs)")

        do {
            // List all subdirectories in the backup base path
            let rcUrl = await Rclone.getInstance().getRcUrl().appendingPathComponent("operations/list")

            var request = URLRequest(url: rcUrl)
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")

            // Add HTTP Basic Auth
            let password = Rclone.getInstance().sharedPassword
            if !password.isEmpty {
                let user = defaultUser
                let loginString = "\(user):\(password)"
                if let loginData = loginString.data(using: .utf8) {
                    let base64LoginString = loginData.base64EncodedString()
                    request.setValue("Basic \(base64LoginString)", forHTTPHeaderField: "Authorization")
                }
            }

            let listParams: [String: Any] = [
                "fs": backupFs,
                "remote": "",
                "opt": ["dirsOnly": true, "recurse": false]
            ]
            request.httpBody = try JSONSerialization.data(withJSONObject: listParams)

            let (listData, listResponse) = try await CertificateTrustHelper.sharedTrustingSession.data(for: request)

            guard let httpResponse = listResponse as? HTTPURLResponse,
                  (200...299).contains(httpResponse.statusCode) else {
                print("⚠️ Failed to list backup directories")
                return
            }

            guard let listJson = try? JSONSerialization.jsonObject(with: listData) as? [String: Any],
                  let list = listJson["list"] as? [[String: Any]] else {
                print("⚠️ No backup directories found or parse error")
                return
            }

            // Get size of each directory and sort by name (which includes timestamp)
            var directories: [(name: String, path: String, size: Int64)] = []

            for item in list {
                guard let name = item["Name"] as? String,
                      let path = item["Path"] as? String,
                      let isDir = item["IsDir"] as? Bool, isDir else {
                    continue
                }

                // Only timestamp-named snapshot dirs are ours to purge.
                // Anything else under the base (e.g. another sync's
                // namespaced backup dir after the shared-path migration)
                // must NEVER be size-swept away.
                guard Self.isTimestampDirName(name, primaryFormat: sync.backupDirDateFormat) else {
                    continue
                }

                // Get directory size using operations/size
                let sizeUrl = await Rclone.getInstance().getRcUrl().appendingPathComponent("operations/size")
                var sizeRequest = URLRequest(url: sizeUrl)
                sizeRequest.httpMethod = "POST"
                sizeRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")

                if !password.isEmpty {
                    let user = defaultUser
                    let loginString = "\(user):\(password)"
                    if let loginData = loginString.data(using: .utf8) {
                        let base64LoginString = loginData.base64EncodedString()
                        sizeRequest.setValue("Basic \(base64LoginString)", forHTTPHeaderField: "Authorization")
                    }
                }

                let sizePath = basePath.hasSuffix("/") ? basePath + name : basePath + "/" + name
                let sizeFs: String
                if let remote = remote {
                    sizeFs = "\(remote):\(sizePath)"
                } else {
                    sizeFs = sizePath
                }

                let sizeParams: [String: Any] = ["fs": sizeFs]
                sizeRequest.httpBody = try JSONSerialization.data(withJSONObject: sizeParams)

                let (sizeData, sizeResponse) = try await CertificateTrustHelper.sharedTrustingSession.data(for: sizeRequest)

                if let httpSizeResponse = sizeResponse as? HTTPURLResponse,
                   (200...299).contains(httpSizeResponse.statusCode),
                   let sizeJson = try? JSONSerialization.jsonObject(with: sizeData) as? [String: Any],
                   let bytes = sizeJson["bytes"] as? Int64 {
                    directories.append((name: name, path: path, size: bytes))
                }
            }

            // Sort by name (date-based names will sort chronologically)
            directories.sort { $0.name < $1.name }

            // Calculate total size
            let totalSize = directories.reduce(0) { $0 + $1.size }
            let bytesFormatter = ByteCountFormatter()
            bytesFormatter.countStyle = .file
            print("📊 Total backup size: \(bytesFormatter.string(fromByteCount: totalSize)) in \(directories.count) directories")

            // Delete oldest directories until under limit
            var currentSize = totalSize
            var deletedCount = 0

            while currentSize > sizeLimitBytes && !directories.isEmpty {
                let oldest = directories.removeFirst()
                print("🗑️ Deleting old backup: \(oldest.name) (\(bytesFormatter.string(fromByteCount: oldest.size)))")

                // Delete the directory
                let purgeUrl = await Rclone.getInstance().getRcUrl().appendingPathComponent("operations/purge")
                var purgeRequest = URLRequest(url: purgeUrl)
                purgeRequest.httpMethod = "POST"
                purgeRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")

                if !password.isEmpty {
                    let user = defaultUser
                    let loginString = "\(user):\(password)"
                    if let loginData = loginString.data(using: .utf8) {
                        let base64LoginString = loginData.base64EncodedString()
                        purgeRequest.setValue("Basic \(base64LoginString)", forHTTPHeaderField: "Authorization")
                    }
                }

                let purgePath = basePath.hasSuffix("/") ? basePath + oldest.name : basePath + "/" + oldest.name
                let purgeFs: String
                if let remote = remote {
                    purgeFs = "\(remote):\(purgePath)"
                } else {
                    purgeFs = purgePath
                }

                let purgeParams: [String: Any] = ["fs": purgeFs, "remote": ""]
                purgeRequest.httpBody = try JSONSerialization.data(withJSONObject: purgeParams)

                let (_, purgeResponse) = try await CertificateTrustHelper.sharedTrustingSession.data(for: purgeRequest)

                if let httpPurgeResponse = purgeResponse as? HTTPURLResponse,
                   (200...299).contains(httpPurgeResponse.statusCode) {
                    currentSize -= oldest.size
                    deletedCount += 1
                    print("✅ Deleted backup: \(oldest.name)")
                } else {
                    print("⚠️ Failed to delete backup: \(oldest.name)")
                }
            }

            if deletedCount > 0 {
                print("✅ Cleaned up \(deletedCount) old backup(s), new size: \(bytesFormatter.string(fromByteCount: currentSize))")
            } else {
                print("✅ Backup directory is within size limit")
            }

        } catch {
            print("❌ Error cleaning up backup directory: \(error)")
        }
    }

    /// Re-evict the iCloud files this run materialized just by reading them.
    ///
    /// `candidates` came from the pre-scan and is the exact set that was dataless
    /// before the transfer started, so nothing the user chose to keep downloaded is
    /// in it. See `ICloudMaterializer.evictRematerialized` for the per-file safety
    /// checks. Blocking filesystem work, so it runs on a utility queue rather than
    /// squatting on a cooperative thread.
    /// Finish the run's eviction: most files were already put back as rclone
    /// completed them (see ICloudIncrementalEvictor); this drains whatever is
    /// left — files rclone never reported, because a filter excluded them, they
    /// were unchanged and never read, or the run was cancelled part-way.
    private func evictRematerializedICloudFiles(_ candidates: [URL], syncName: String) async {
        let summary: ICloudMaterializer.EvictionSummary = await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                if let evictor = ICloudIncrementalEvictor.unregister(group: syncName) {
                    continuation.resume(returning: evictor.drainRemaining())
                } else {
                    // No incremental evictor (pre-scan produced no candidates, or
                    // this run never registered one) — fall back to the whole set.
                    continuation.resume(returning: ICloudMaterializer.evictRematerialized(candidates))
                }
            }
        }
        let reclaimed = ByteCountFormatter.string(fromByteCount: summary.reclaimedBytes, countStyle: .file)
        syncScanLog.notice("""
            ☁️ [\(LogRedaction.name(syncName), privacy: .public)] Self-evict TOTAL: \
            \(LogRedaction.text(summary.evicted), privacy: .public) re-evicted (\(LogRedaction.text(reclaimed), privacy: .public) reclaimed), \
            \(LogRedaction.text(summary.untouched), privacy: .public) never materialized, \
            \(LogRedaction.text(summary.skipped), privacy: .public) skipped
            """)
    }

    /// - Parameter runStartedAt: the run's single start instant, captured once
    ///   by `executeSync`. The dated `--backup-dir` is derived from it so the
    ///   manifest the recorder writes names the directory rclone actually used.
    ///   Never substitute a fresh `Date()` in here.
    private func performSync(sync: ScheduledSync, execution: inout SyncExecution, runStartedAt: Date) async throws {
        // Check for cancellation before starting
        try Task.checkCancellation()

        // Handle Photos Backup separately (not an rclone operation)
        if sync.syncType == .photosBackup {
            try await performPhotosBackup(sync: sync, execution: &execution)
            return
        }

        // Ensure rclone server is running before attempting sync
        print("🔍 Checking if rclone server is running...")
        let serverReady = await Rclone.getInstance().ensureServerRunning()
        guard serverReady else {
            throw NSError(
                domain: "ScheduledSyncManager",
                code: -1,
                userInfo: [NSLocalizedDescriptionKey: "Rclone server is not running or not responding. Please ensure the server is started."]
            )
        }
        print("✅ Rclone server is ready for sync operation")

        // Check for cancellation after server check
        try Task.checkCancellation()

        // Variables to track security-scoped resource access
        var sourceURL: URL? = nil
        var destURL: URL? = nil
        var didStartSourceAccess = false
        var didStartDestAccess = false

        // Cleanup helper - will be called explicitly after job completes
        // or automatically if we exit before starting a job
        func cleanupSecurityScope() {
            if didStartSourceAccess, let url = sourceURL {
                url.stopAccessingSecurityScopedResource()
                print("🔐 Stopped accessing source security-scoped resource")
                didStartSourceAccess = false
            }
            if didStartDestAccess, let url = destURL {
                url.stopAccessingSecurityScopedResource()
                print("🔐 Stopped accessing destination security-scoped resource")
                didStartDestAccess = false
            }
        }

        // Use defer for cleanup ONLY if we exit before starting async job
        // (e.g., validation errors, HTTP errors before job starts)
        var jobStarted = false
        defer {
            if !jobStarted {
                cleanupSecurityScope()
            }
            // Leak-guard: any throw before the drain would otherwise strand a
            // registered evictor, and the next run of the same sync would then
            // hand its completed transfers to a stale one. Normal completion has
            // already unregistered, so this is a no-op there.
            ICloudIncrementalEvictor.unregister(group: sync.name)
        }

        // IMPORTANT: Always access security-scoped bookmarks if they exist, even when using remotes/aliases
        // This is because aliases can point to local paths (e.g., external drives) that need security access

        // Helper to check if path is on external volume
        func isExternalDrive(_ path: String) -> Bool {
            return path.hasPrefix("/Volumes/")
        }

        // Access source bookmark if it exists
        if let bookmarkData = sync.sourceBookmarkData {
            print("📖 Attempting to resolve source bookmark for: \(sync.sourcePath)")
            do {
                var isStale = false
                let isExternal = isExternalDrive(sync.sourcePath)

                #if os(macOS)
                // Use appropriate bookmark resolution options based on path type
                // External volumes: Use empty options (PowerBox access from NSOpenPanel)
                // Internal paths: Use .withSecurityScope
                let resolveOptions: URL.BookmarkResolutionOptions = isExternal ? [] : .withSecurityScope
                sourceURL = try URL(resolvingBookmarkData: bookmarkData, options: resolveOptions, bookmarkDataIsStale: &isStale)
                #else
                // iOS: Bookmarks from UIDocumentPicker are security-scoped.
                // Must resolve with security scope option so startAccessingSecurityScopedResource() succeeds.
                let iosSecurityScopeOption = URL.BookmarkResolutionOptions(rawValue: 1 << 10)
                sourceURL = try URL(resolvingBookmarkData: bookmarkData, options: [iosSecurityScopeOption], bookmarkDataIsStale: &isStale)
                #endif
                print("📂 Resolved source bookmark URL: \(sourceURL?.path ?? "nil")")
                print("📂 Bookmark isStale: \(isStale)")
                print("📂 Is external drive: \(isExternal)")
                print("📂 Bookmark resolution options: \(isExternal ? "PowerBox (no security scope)" : "Security-scoped")")

                guard let url = sourceURL else {
                    throw NSError(
                        domain: "ScheduledSyncManager",
                        code: -1,
                        userInfo: [NSLocalizedDescriptionKey: "Failed to resolve bookmark for source: \(sync.sourcePath)"]
                    )
                }

                // If bookmark is stale, try to refresh it
                if isStale {
                    print("⚠️ Bookmark is stale for source: \(sync.sourcePath)")
                    print("🔄 Attempting to refresh stale bookmark...")

                    #if os(macOS)
                    // Try to access the URL path directly to create a new bookmark
                    let refreshedURL = URL(fileURLWithPath: url.path)

                    // For external drives, test direct access via PowerBox (no security scope needed)
                    // For internal paths, use security-scoped access
                    let canAccess = isExternal ? FileManager.default.isWritableFile(atPath: refreshedURL.path) : refreshedURL.startAccessingSecurityScopedResource()

                    if canAccess {
                        do {
                            // Create new bookmark with appropriate options
                            let bookmarkOptions: URL.BookmarkCreationOptions = isExternal ? [] : .withSecurityScope
                            let newBookmarkData = try refreshedURL.bookmarkData(options: bookmarkOptions)
                            print("✅ Successfully refreshed source bookmark")

                            // Update the sync with new bookmark data
                            await MainActor.run {
                                if let index = scheduledSyncs.firstIndex(where: { $0.id == sync.id }) {
                                    scheduledSyncs[index].sourceBookmarkData = newBookmarkData
                                    saveScheduledSyncs()
                                    print("💾 Saved refreshed source bookmark to sync configuration")
                                }
                            }

                            if !isExternal {
                                refreshedURL.stopAccessingSecurityScopedResource()
                            }

                            // Re-resolve with the new bookmark
                            sourceURL = try URL(resolvingBookmarkData: newBookmarkData, options: resolveOptions, bookmarkDataIsStale: &isStale)
                            print("📂 Re-resolved with new bookmark, isStale: \(isStale)")
                        } catch {
                            print("❌ Failed to refresh bookmark: \(error.localizedDescription)")
                            if !isExternal {
                                refreshedURL.stopAccessingSecurityScopedResource()
                            }
                        }
                    } else {
                        print("❌ Could not access path to refresh bookmark")
                    }
                    #endif
                }

                #if os(macOS)
                // Even for external drives, we need to call startAccessingSecurityScopedResource()
                // The PowerBox access from NSOpenPanel is preserved via the bookmark, but must be activated
                print("🔐 Attempting to access security-scoped source resource...")
                didStartSourceAccess = url.startAccessingSecurityScopedResource()
                print("🔐 Source access started: \(didStartSourceAccess)")

                if didStartSourceAccess {
                    let fileManager = FileManager.default
                    let isWritable = fileManager.isWritableFile(atPath: url.path)
                    let isReadable = fileManager.isReadableFile(atPath: url.path)
                    print("✅ Source path access - readable: \(isReadable), writable: \(isWritable)")
                } else {
                    print("⚠️ Could not start accessing security-scoped source resource")
                    throw NSError(
                        domain: "ScheduledSyncManager",
                        code: -1,
                        userInfo: [NSLocalizedDescriptionKey: "Failed to access source resource: \(sync.sourcePath). Please reselect the folder."]
                    )
                }
                #else
                // iOS: Use security-scoped access
                print("🔐 Attempting to access security-scoped source resource...")
                didStartSourceAccess = url.startAccessingSecurityScopedResource()
                print("🔐 Source access started: \(didStartSourceAccess)")

                let fileManager = FileManager.default
                if didStartSourceAccess {
                    let isReadable = fileManager.isReadableFile(atPath: url.path)
                    print("✅ Source path access - readable: \(isReadable)")
                } else {
                    // On iOS, startAccessingSecurityScopedResource may return false for iCloud Documents
                    // (the app already has ubiquity access). Check if the path is actually readable.
                    let isReadable = fileManager.isReadableFile(atPath: url.path)
                    if isReadable {
                        print("📱 Source security scope returned false but path is readable (iCloud/ubiquity access) - proceeding")
                        didStartSourceAccess = true  // mark as accessed so cleanup is attempted
                    } else {
                        print("⚠️ Could not access source resource: not readable via security scope or ubiquity")
                        throw NSError(
                            domain: "ScheduledSyncManager",
                            code: -1,
                            userInfo: [NSLocalizedDescriptionKey: "Failed to access source resource: \(sync.sourcePath). Please reselect the folder."]
                        )
                    }
                }
                #endif
            } catch {
                print("❌ Failed to resolve source bookmark: \(error.localizedDescription)")
                throw error
            }
        } else {
            print("⚠️ No source bookmark data available for: \(sync.sourcePath)")
            #if os(iOS)
            // On iOS, a security-scoped bookmark is required for every local path (including
            // iCloud Documents). Without one, rclone can read locally-cached files but stalls
            // the moment iOS needs to download an evicted file from iCloud.
            if sync.sourceRemote == nil {
                throw NSError(
                    domain: "ScheduledSyncManager",
                    code: -1,
                    userInfo: [NSLocalizedDescriptionKey: "Source folder access has expired. Please edit this sync and re-select the source folder using the folder picker to restore access."]
                )
            }
            #endif
        }

        // Build rclone command with correct path format.
        //
        // For a one-file job the Fs is the file's CONTAINING DIRECTORY and the
        // file travels separately as `srcRemote`/`dstRemote` — the same split
        // rclone's CLI performs on a file argument, and the same one the
        // follow-once symlink copier already uses. Handing rclone the file path
        // as an Fs would come back `ErrorIsFile`.
        let singleFileName = sync.singleFileName
        let sourceFsPath = sync.effectiveSingleFile
            ? ScheduledSync.splitParent(sync.sourcePath).directory
            : sync.sourcePath
        var sourceFs: String
        if let remote = sync.sourceRemote {
            sourceFs = "\(remote):\(sourceFsPath)"
        } else {
            sourceFs = Self.localFsString(path: sourceFsPath, linksMode: sync.linksMode)

            // For local paths, bookmark is required and security-scoped access must be started
            if sync.sourceBookmarkData != nil && !didStartSourceAccess {
                throw NSError(
                    domain: "ScheduledSyncManager",
                    code: -1,
                    userInfo: [NSLocalizedDescriptionKey: "Could not access source directory: \(sync.sourcePath). Please edit this sync and re-select the source directory to grant access."]
                )
            }
        }

        // Access destination bookmark if it exists
        if let bookmarkData = sync.destinationBookmarkData {
            print("📖 Attempting to resolve destination bookmark for: \(sync.destinationPath)")
            do {
                var isStale = false
                let isExternal = isExternalDrive(sync.destinationPath)

                #if os(macOS)
                // Use appropriate bookmark resolution options based on path type
                // External volumes: Use empty options (PowerBox access from NSOpenPanel)
                // Internal paths: Use .withSecurityScope
                let resolveOptions: URL.BookmarkResolutionOptions = isExternal ? [] : .withSecurityScope
                destURL = try URL(resolvingBookmarkData: bookmarkData, options: resolveOptions, bookmarkDataIsStale: &isStale)
                #else
                // iOS: Must resolve with security scope option so startAccessingSecurityScopedResource() succeeds.
                let iosSecurityScopeOption = URL.BookmarkResolutionOptions(rawValue: 1 << 10)
                destURL = try URL(resolvingBookmarkData: bookmarkData, options: [iosSecurityScopeOption], bookmarkDataIsStale: &isStale)
                #endif
                print("📂 Resolved destination bookmark URL: \(destURL?.path ?? "nil")")
                print("📂 Bookmark isStale: \(isStale)")
                print("📂 Is external drive: \(isExternal)")
                print("📂 Bookmark resolution options: \(isExternal ? "PowerBox (no security scope)" : "Security-scoped")")

                guard let url = destURL else {
                    throw NSError(
                        domain: "ScheduledSyncManager",
                        code: -1,
                        userInfo: [NSLocalizedDescriptionKey: "Failed to resolve bookmark for destination: \(sync.destinationPath)"]
                    )
                }

                // If bookmark is stale, try to refresh it
                if isStale {
                    print("⚠️ Bookmark is stale for destination: \(sync.destinationPath)")
                    print("🔄 Attempting to refresh stale bookmark...")

                    #if os(macOS)
                    // Try to access the URL path directly to create a new bookmark
                    let refreshedURL = URL(fileURLWithPath: url.path)

                    // For external drives, test direct access via PowerBox (no security scope needed)
                    // For internal paths, use security-scoped access
                    let canAccess = isExternal ? FileManager.default.isWritableFile(atPath: refreshedURL.path) : refreshedURL.startAccessingSecurityScopedResource()

                    if canAccess {
                        do {
                            // Create new bookmark with appropriate options
                            let bookmarkOptions: URL.BookmarkCreationOptions = isExternal ? [] : .withSecurityScope
                            let newBookmarkData = try refreshedURL.bookmarkData(options: bookmarkOptions)
                            print("✅ Successfully refreshed destination bookmark")

                            // Update the sync with new bookmark data
                            await MainActor.run {
                                if let index = scheduledSyncs.firstIndex(where: { $0.id == sync.id }) {
                                    scheduledSyncs[index].destinationBookmarkData = newBookmarkData
                                    saveScheduledSyncs()
                                    print("💾 Saved refreshed destination bookmark to sync configuration")
                                }
                            }

                            if !isExternal {
                                refreshedURL.stopAccessingSecurityScopedResource()
                            }

                            // Re-resolve with the new bookmark
                            destURL = try URL(resolvingBookmarkData: newBookmarkData, options: resolveOptions, bookmarkDataIsStale: &isStale)
                            print("📂 Re-resolved with new bookmark, isStale: \(isStale)")
                        } catch {
                            print("❌ Failed to refresh bookmark: \(error.localizedDescription)")
                            if !isExternal {
                                refreshedURL.stopAccessingSecurityScopedResource()
                            }
                        }
                    } else {
                        print("❌ Could not access path to refresh bookmark")
                    }
                    #endif
                }

                #if os(macOS)
                // Even for external drives, we need to call startAccessingSecurityScopedResource()
                // The PowerBox access from NSOpenPanel is preserved via the bookmark, but must be activated
                print("🔐 Attempting to access security-scoped destination resource...")
                didStartDestAccess = url.startAccessingSecurityScopedResource()
                print("🔐 Destination access started: \(didStartDestAccess)")

                if didStartDestAccess {
                    let fileManager = FileManager.default
                    let isWritable = fileManager.isWritableFile(atPath: url.path)
                    let isReadable = fileManager.isReadableFile(atPath: url.path)
                    print("✅ Destination path access - readable: \(isReadable), writable: \(isWritable)")
                } else {
                    print("⚠️ Could not start accessing security-scoped destination resource")
                    throw NSError(
                        domain: "ScheduledSyncManager",
                        code: -1,
                        userInfo: [NSLocalizedDescriptionKey: "Failed to access destination resource: \(sync.destinationPath). Please reselect the folder."]
                    )
                }
                #else
                // iOS: Use security-scoped access
                print("🔐 Attempting to access security-scoped destination resource...")
                didStartDestAccess = url.startAccessingSecurityScopedResource()
                print("🔐 Destination access started: \(didStartDestAccess)")

                let destFileManager = FileManager.default
                if didStartDestAccess {
                    let isReadable = destFileManager.isReadableFile(atPath: url.path)
                    print("✅ Destination path access - readable: \(isReadable)")
                } else {
                    // On iOS, startAccessingSecurityScopedResource may return false for iCloud Documents
                    let isReadable = destFileManager.isReadableFile(atPath: url.path)
                    if isReadable {
                        print("📱 Destination security scope returned false but path is readable - proceeding")
                        didStartDestAccess = true
                    } else {
                        print("⚠️ Could not access destination resource: not readable via security scope or ubiquity")
                        throw NSError(
                            domain: "ScheduledSyncManager",
                            code: -1,
                            userInfo: [NSLocalizedDescriptionKey: "Failed to access destination resource: \(sync.destinationPath). Please reselect the folder."]
                        )
                    }
                }
                #endif
            } catch {
                print("❌ Failed to resolve destination bookmark: \(error.localizedDescription)")
                throw error
            }
        } else {
            print("⚠️ No destination bookmark data available for: \(sync.destinationPath)")
            #if os(iOS)
            // Same requirement as source: a bookmark is needed so security-scoped access
            // can be held for the full duration of the sync.
            if sync.destinationRemote == nil {
                throw NSError(
                    domain: "ScheduledSyncManager",
                    code: -1,
                    userInfo: [NSLocalizedDescriptionKey: "Destination folder access has expired. Please edit this sync and re-select the destination folder using the folder picker to restore access."]
                )
            }
            #endif
        }

        var destFs: String
        if let remote = sync.destinationRemote {
            destFs = "\(remote):\(sync.destinationPath)"
        } else {
            // Pinned the same way as the source: a LOCAL destination builds its
            // own local Fs, which reads the same env-driven copy_links and would
            // hit the identical errLinksAndCopyLinks at Fs creation.
            destFs = Self.localFsString(path: sync.destinationPath, linksMode: sync.linksMode)

            // For local paths, bookmark is required and security-scoped access must be started
            if sync.destinationBookmarkData != nil && !didStartDestAccess {
                throw NSError(
                    domain: "ScheduledSyncManager",
                    code: -1,
                    userInfo: [NSLocalizedDescriptionKey: "Could not access destination directory: \(sync.destinationPath). Please edit this sync and re-select the destination directory to grant access."]
                )
            }
        }

        // Device-local ALIAS remotes ("Local Folder" remotes, e.g. iCloud Drive)
        // bypass every bookmark check above because src/dst is a REMOTE name — but
        // the bytes still live on THIS device's filesystem, so the sandbox still
        // requires an active security-scoped grant in this process. Without it,
        // rclone starts fine and then EVERY transfer fails with "operation not
        // permitted". Ensure the grant now and prove it with a real probe, so a
        // dead grant fails the sync immediately with an actionable message.
        let bothEndpointsWritten = sync.syncType == .bisync
        try ensureLocalAliasAccess(remoteName: sync.destinationRemote, needsWrite: true)
        try ensureLocalAliasAccess(remoteName: sync.sourceRemote, needsWrite: bothEndpointsWritten)

        // Same ground-truth probe for a plain local-path destination: a resolved
        // bookmark whose grant turned read-only or stale passes the checks above
        // but still EPERMs on write. Catch that here, not one error per file.
        if sync.destinationRemote == nil, let localDestURL = destURL {
            try probeFilesystemAccess(at: localDestURL, needsWrite: true, displayName: sync.destinationPath)
        }

        print("📋 Sync details:")
        print("  - Type: \(sync.syncType.rcloneCommand)")
        print("  - Source: \(sourceFs)")
        print("  - Destination: \(destFs)")

        if DEBUG_MODE {
            print("🐛 [DEBUG] Sync config dump:")
            print("🐛 [DEBUG]   syncId: \(sync.id)")
            print("🐛 [DEBUG]   syncName: \(sync.name)")
            print("🐛 [DEBUG]   sourceRemote: \(sync.sourceRemote ?? "nil (local)")")
            print("🐛 [DEBUG]   sourcePath: \(sync.sourcePath)")
            print("🐛 [DEBUG]   destinationRemote: \(sync.destinationRemote ?? "nil (local)")")
            print("🐛 [DEBUG]   destinationPath: \(sync.destinationPath)")
            print("🐛 [DEBUG]   syncType: \(sync.syncType) → rcloneCommand: \(sync.syncType.rcloneCommand)")
            print("🐛 [DEBUG]   sourceBookmarkData: \(sync.sourceBookmarkData != nil ? "\(sync.sourceBookmarkData!.count) bytes" : "nil")")
            print("🐛 [DEBUG]   destBookmarkData: \(sync.destinationBookmarkData != nil ? "\(sync.destinationBookmarkData!.count) bytes" : "nil")")
            print("🐛 [DEBUG]   didStartSourceAccess: \(didStartSourceAccess)")
            print("🐛 [DEBUG]   didStartDestAccess: \(didStartDestAccess)")
            // Dump rclone options/get to capture effective config at sync time
            let optionsUrl = await Rclone.getInstance().getRcUrl().appendingPathComponent("options/get")
            var optReq = URLRequest(url: optionsUrl)
            optReq.httpMethod = "POST"
            optReq.setValue("application/json", forHTTPHeaderField: "Content-Type")
            let pw = Rclone.getInstance().sharedPassword
            if !pw.isEmpty {
                let loginStr = "\(defaultUser):\(pw)"
                if let loginData = loginStr.data(using: .utf8) {
                    optReq.setValue("Basic \(loginData.base64EncodedString())", forHTTPHeaderField: "Authorization")
                }
            }
            optReq.httpBody = try? JSONSerialization.data(withJSONObject: [:] as [String: Any])
            if let (optData, _) = try? await CertificateTrustHelper.sharedTrustingSession.data(for: optReq),
               let optJson = try? JSONSerialization.jsonObject(with: optData) as? [String: Any] {
                // Log key sections: main, filter (sanitized to redact secrets)
                if let main = optJson["main"] as? [String: Any] {
                    print("🐛 [DEBUG] options/get → main: \(sanitizeForLogging(main))")
                }
                if let filter = optJson["filter"] as? [String: Any] {
                    print("🐛 [DEBUG] options/get → filter: \(sanitizeForLogging(filter))")
                }
            }
        }

        // A one-file job takes rclone's single-file operation, which is what
        // rclone's own CLI resolves `copyto`/`moveto` to: the Fs is the file's
        // containing directory and the file is named within it. No listing, no
        // march, no filters — `operations/copyfile` ignores `_filter` entirely
        // (see the note on the file-watcher path above), which is exactly why
        // the flag exists: the whole point is not to need filters.
        let rcEndpoint: String
        if sync.effectiveSingleFile {
            rcEndpoint = sync.syncType == .move ? "operations/movefile" : "operations/copyfile"
        } else {
            rcEndpoint = "sync/\(sync.syncType.rcloneCommand)"
        }
        let rcUrl = await Rclone.getInstance().getRcUrl().appendingPathComponent(rcEndpoint)
        print("  - URL: \(rcUrl)")

        var request = URLRequest(url: rcUrl)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")

        // Add HTTP Basic Auth
        let password = Rclone.getInstance().sharedPassword
        if !password.isEmpty {
            let user = defaultUser
            let loginString = "\(user):\(password)"
            if let loginData = loginString.data(using: .utf8) {
                let base64LoginString = loginData.base64EncodedString()
                request.setValue("Basic \(base64LoginString)", forHTTPHeaderField: "Authorization")
            }
        }

        // Start from an empty stats group. rclone creates a group on demand by
        // name, so a cancelled earlier run whose transfers wind down after
        // cancelSync deleted the group re-creates it carrying their errors; the
        // next run of the same name would then refuse to delete ("not deleting
        // files as there were IO errors") and end failed.
        await deleteStatsForGroup(sync.name)

        var params: [String: Any] = [
            "_async": true,
            "_group": sync.name  // Group sync by name for isolated stats tracking
        ]

        // BiSync uses path1/path2, other sync types use srcFs/dstFs
        if sync.syncType == .bisync {
            params["path1"] = sourceFs
            params["path2"] = destFs
        } else if sync.effectiveSingleFile,
                  let fileName = singleFileName,
                  let destinationFileName = sync.singleFileDestinationFileName {
            // `operations/copyfile` / `operations/movefile`: directory Fs on
            // each side plus the file's name within it. The destination stays a
            // FOLDER in the editor — that is what the bookmark grants and what
            // the pre-flight write probe checks — and the owner's "Save as"
            // rides here as `dstRemote`, which is the half of rclone's API that
            // names the written file. Empty "Save as" resolves to the source
            // name, so the default is unchanged.
            params["srcFs"] = sourceFs
            params["srcRemote"] = fileName
            params["dstFs"] = destFs
            params["dstRemote"] = destinationFileName
            if destinationFileName == fileName {
                print("  - Single file: \(fileName)")
            } else {
                print("  - Single file: \(fileName) → saved as \(destinationFileName)")
            }
        } else {
            params["srcFs"] = sourceFs
            params["dstFs"] = destFs
        }

        // Per-sync "Keep Empty Folders" (--create-empty-src-dirs). Not meaningful for a
        // single-file job; for bisync it also syncs creation/deletion of empty directories.
        if sync.createEmptyDirs, !sync.effectiveSingleFile {
            params["createEmptySrcDirs"] = true
            print("  - Create empty source dirs: enabled")
        }

        // Run Enter Space's source-walk pre-scan if the sync opted in. This produces
        // transient exclude patterns (mounts inside source, kCFURLIsExcludedFromBackupKey
        // items) that we merge into the filter dict for THIS run only, plus the list
        // of external symlink targets we'll follow once after the main sync.
        //
        // Pre-scan is only worth running for local sources where we can walk with
        // Foundation APIs. For remote sources rclone does the walking itself.
        var transientExcludeFilters: [SyncFilter] = []
        var datalessICloudItems: [URL] = []
        // Entries the pre-scan actually walked, when it ran. Feeds the delete
        // guard's source-side count below. nil whenever the pre-scan was
        // skipped — which is most syncs, and which the guard reads as "unknown".
        var preScanEntriesVisited: Int? = nil
        // `skipSparseFiles` belongs in this gate: it is the only pre-scan job that a sync can want
        // without wanting any of the others, and a sparse file costs its CLAIMED size whether or
        // not the sync happens to cross a mount boundary. Leaving it out would arm the guard on
        // home-template backups only and silently disarm it everywhere else.
        // `!effectiveSingleFile`: a one-file job has no tree to walk. Every job
        // the pre-scan does — mount boundaries, exclude-from-backup attributes,
        // external symlink targets, sparse-file measurement — is a property of a
        // DIRECTORY being enumerated, and running it against a file's parent
        // would walk a folder the sync was deliberately narrowed away from.
        if sync.sourceRemote == nil,
           !sync.effectiveSingleFile,
           (sync.oneFileSystem || sync.honorExcludeFromBackupAttr || sync.followExternalSymlinks
            || sync.evictMaterializedICloudFiles || sync.skipSparseFiles),
           let url = sourceURL {
            // Other-sync coverage for follow-once: any LOCAL source path of any OTHER
            // sync counts. We don't care about remote sources — a symlink target on
            // the local filesystem can only be covered by a local backup of that path.
            // scheduledSyncs is @MainActor-isolated; capture a snapshot.
            let otherSources: [String] = await MainActor.run { [syncId = sync.id] in
                scheduledSyncs.compactMap { other -> String? in
                    guard other.id != syncId, other.sourceRemote == nil else { return nil }
                    return other.sourcePath
                }
            }

            var opts = SyncPreScan.Options(
                detectMountBoundaries: sync.oneFileSystem,
                honorExcludeFromBackupAttr: sync.honorExcludeFromBackupAttr,
                collectExternalSymlinks: sync.followExternalSymlinks,
                otherSyncSources: otherSources
            )
            // Give the walk the sync's own filters so wholly-excluded subtrees are
            // pruned instead of walked. Without this, a home backup pre-scanned the
            // ENTIRE ~/Library/CloudStorage tree — including Enter Space's own File
            // Provider domain, i.e. the destination remote — one network round-trip
            // per directory, for hours, with the UI showing an idle "running" sync.
            // Built-in exclusions ride along for the same reason, and pay off hardest here: the
            // walk PRUNES these subtrees rather than descending them. The incident tree was 411 GB
            // across ~53k files of container staging — enumerating it cost time and File Provider
            // round-trips before a single byte was transferred, and pruning skips all of that.
            opts.excludeFilters = sync.filters.filter { $0.type == .exclude }.map(\.pattern)
                + (sync.applyDefaultExcludes ? DefaultSyncExcludes.syncFilters : [])
            opts.includeFilters = sync.filters.filter { $0.type == .include }.map(\.pattern)
            // Record which iCloud files are dataless RIGHT NOW, before rclone's read
            // faults them down. The post-run pass evicts exactly this set.
            opts.recordDatalessICloudItems = sync.evictMaterializedICloudFiles
            opts.skipSparseFiles = sync.skipSparseFiles

            // Cooperative cancellation: the walk polls this flag, and cancelSync()
            // (task cancellation) trips it. Previously the walk was uncancellable.
            let cancelFlag = PreScanCancelFlag()
            opts.shouldCancel = { cancelFlag.isCancelled }

            // Surface scan progress in the live execution row so a long pre-scan
            // reads as activity instead of a hung sync.
            let executionId = execution.id
            let preScanSyncId = sync.id
            opts.onProgress = { [weak self] visited in
                // The walk is the longest stretch of a full run that issues no
                // RC calls at all. Without this it reads as silence to the
                // reaper, and a home-folder pre-scan is long enough to be
                // mistaken for a stall.
                self?.noteScheduledSyncProgress(preScanSyncId)
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    if let idx = self.activeExecutions.firstIndex(where: { $0.id == executionId }) {
                        self.activeExecutions[idx].checks = visited
                    }
                }
            }

            // The bookmark grants ACCESS; it does not define the scan root.
            // See SyncPreScan.scanRoot — the app-containers job rides the HOME
            // bookmark, so walking the bookmark's root scanned all of $HOME.
            let scanRoot = SyncPreScan.scanRoot(grantedURL: url, declaredSourcePath: sync.sourcePath)
            if scanRoot != url.standardizedFileURL {
                syncScanLog.notice("🔎 [\(LogRedaction.name(sync.name), privacy: .public)] Pre-scan root narrowed to \(LogRedaction.name(scanRoot.path), privacy: .public) (bookmark grants \(LogRedaction.name(url.standardizedFileURL.path), privacy: .public))")
            }

            let scanStart = Date()
            let scanOptions = opts
            // Run on a plain background queue: the walk is blocking filesystem work
            // and must not squat on a Swift-concurrency cooperative thread.
            let scanResult: SyncPreScanResult = await withTaskCancellationHandler {
                await withCheckedContinuation { continuation in
                    DispatchQueue.global(qos: .utility).async {
                        continuation.resume(returning: SyncPreScan.run(sourceURL: scanRoot, options: scanOptions))
                    }
                }
            } onCancel: {
                cancelFlag.cancel()
            }
            if scanResult.wasAborted {
                throw CancellationError()
            }
            let scanDuration = Date().timeIntervalSince(scanStart)
            syncScanLog.notice("""
                🔎 [\(LogRedaction.name(sync.name), privacy: .public)] Pre-scan: visited \
                \(LogRedaction.text(scanResult.entriesVisited), privacy: .public) entries in \
                \(String(format: "%.2f", scanDuration), privacy: .public)s, \
                pruned=\(LogRedaction.text(scanResult.directoriesPrunedByFilter), privacy: .public) excluded subtree(s), \
                mounts=\(LogRedaction.text(scanResult.detectedMountPoints.count), privacy: .public), \
                excludeFromBackup=\(LogRedaction.text(scanResult.excludeFromBackupHits.count), privacy: .public), \
                permissionDenied=\(LogRedaction.text(scanResult.permissionDeniedPaths.count), privacy: .public), \
                externalLinks=\(LogRedaction.text(scanResult.externalSymlinkTargets.count), privacy: .public), \
                datalessICloud=\(LogRedaction.text(scanResult.datalessICloudItems.count), privacy: .public), \
                sparse=\(LogRedaction.text(scanResult.sparseFileHits.count), privacy: .public)
                """)

            // Each sparse skip gets its own line, with both numbers. A count alone would be
            // useless here: the whole problem is that the size everything reports is not the size
            // the file occupies, so "skipped 1 sparse file" tells the user nothing they can check.
            // Finder and `ls` will keep repeating the claimed size, and this log is the only place
            // the two figures appear side by side.
            for hit in scanResult.sparseFileHits {
                let claimed = ByteCountFormatter.string(fromByteCount: hit.measurement.apparentBytes, countStyle: .file)
                let real = ByteCountFormatter.string(fromByteCount: hit.measurement.allocatedBytes, countStyle: .file)
                let percent = String(format: "%.2f", hit.measurement.allocatedFraction * 100)
                syncScanLog.notice("""
                    🕳️ [\(LogRedaction.name(sync.name), privacy: .public)] Skipped sparse file \
                    \(LogRedaction.name(hit.relativePath), privacy: .public): reports \(LogRedaction.text(claimed), privacy: .public) \
                    but holds \(LogRedaction.text(real), privacy: .public) (\(LogRedaction.text(percent), privacy: .public)% allocated). \
                    Copying it would transfer the reported size as zeros.
                    """)
            }

            transientExcludeFilters = scanResult.transientExcludePatterns.map {
                SyncFilter(type: .exclude, pattern: $0)
            }
            datalessICloudItems = scanResult.datalessICloudItems
            preScanEntriesVisited = scanResult.entriesVisited

            // Evict alongside the transfer, not after it. Registered by group so
            // the completed-transfer poll loop can reach it; drained and
            // unregistered once the job finishes.
            if !datalessICloudItems.isEmpty {
                ICloudIncrementalEvictor.register(
                    ICloudIncrementalEvictor(candidates: datalessICloudItems, scanRoot: scanRoot),
                    forGroup: sync.name
                )
            }

            // Stash external targets for the follow-once executor to pick up after
            // performSync returns. Keyed by sync.id so concurrent runs of different
            // syncs don't collide. Cleared by the executor when it drains.
            if !scanResult.externalSymlinkTargets.isEmpty {
                let targets = scanResult.externalSymlinkTargets
                await MainActor.run { [syncId = sync.id] in
                    pendingExternalSymlinkTargets[syncId] = targets
                }
            }
        }

        // Build filter configuration. If pre-scan added any transient excludes, merge
        // them in by reconstructing the filter dict from sync.filters + transients —
        // can't mutate the dict in place because getRcloneFilterDict serializes filters
        // into a single FilterRule array.
        // Product defaults (OS scratch + regenerable caches) ride along with the pre-scan's
        // transients. See DefaultSyncExcludes for why this exists — a home-rooted backup uploaded
        // 411 GB of NSItemProvider staging because nothing excluded it.
        //
        // APPENDED, not prepended: rclone takes the first matching rule, so anything the user
        // configured themselves is evaluated first and still wins. Someone who deliberately
        // includes a cache directory keeps it.
        let defaultExcludeFilters = sync.applyDefaultExcludes
            ? DefaultSyncExcludes.syncFilters.map { SyncFilter(type: .exclude, pattern: $0) }
            : []
        // Folders another enabled job already backs up (e.g. the iCloud Drive "Desktop" job).
        let coveredExcludes: [SyncFilter] = sync.sourceRemote == nil
            ? await MainActor.run {
                Self.coveredChildExcludes(for: sync, among: scheduledSyncs,
                                          icloudPhasesCanRun: BookmarkManager.shared.resolvedHomeFolderURL != nil)
                    .map { SyncFilter(type: .exclude, pattern: $0) }
            }
            : []
        if !coveredExcludes.isEmpty {
            print("  - Leaving to other backup job(s): \(coveredExcludes.map(\.pattern).joined(separator: ", "))")
        }
        let injectedFilters = transientExcludeFilters + coveredExcludes + defaultExcludeFilters

        let filterDict: [String: Any]
        if injectedFilters.isEmpty {
            filterDict = sync.getRcloneFilterDict() ?? [:]
        } else {
            var augmented = sync
            augmented.filters.append(contentsOf: injectedFilters)
            filterDict = augmented.getRcloneFilterDict() ?? [:]
            if !transientExcludeFilters.isEmpty {
                print("  - Pre-scan added \(transientExcludeFilters.count) transient exclude(s) to this run")
            }
            print("  - Applied \(defaultExcludeFilters.count) default exclude(s) (temp/cache paths)")
        }

        // ── Delete guard, brake #1: pre-flight ──────────────────────────────
        //
        // Runs HERE — after the pre-scan (so its entry count is available) and
        // before the RC job is submitted, which is the last moment at which
        // "don't run at all" is still an option.
        //
        // The counts fed in are deliberately conservative. `shallowEntryCount`
        // only ever reports the zero case; the pre-scan's `entriesVisited`
        // counts directories as well as files, so it over-states the source
        // relative to a files-only destination count and biases the ratio brake
        // toward silence. Both are nil-able and nil means "unknown, proceed".
        let (sourceReachable, shallowSourceCount) = Self.sourceReachability(for: sync)
        let guardSourceCount = preScanEntriesVisited ?? shallowSourceCount
        let guardDestinationCount = catalogDestinationFileCount(for: sync)
        let guardVerdict = BackupDeleteGuard.preflight(
            policy: sync.deleteGuardPolicy,
            syncType: sync.syncType,
            sourceIsReachable: sourceReachable,
            sourceFileCount: guardSourceCount,
            destinationFileCount: guardDestinationCount
        )
        if case .abort(let reason) = guardVerdict {
            // Pre-formatted: the counts are optional and "unknown" is a
            // meaningful value here, not a missing one.
            let sourceCountText = guardSourceCount.map { "\($0)" } ?? "unknown"
            let destCountText = guardDestinationCount.map { "\($0)" } ?? "unknown"
            syncScanLog.error("""
                🛑 [\(LogRedaction.name(sync.name), privacy: .public)] delete guard REFUSED the run \
                (source reachable=\(LogRedaction.text(sourceReachable), privacy: .public), \
                sourceCount=\(LogRedaction.text(sourceCountText), privacy: .public), \
                destCount=\(LogRedaction.text(destCountText), privacy: .public))
                """)
            throw BackupDeleteGuardAbort(reason: reason)
        }

        // Build per-request config overrides
        var configOverrides: [String: Any] = [:]

        // Always disable NoCheckDest so rclone compares files before transferring.
        // A global rclone.conf or env var setting (no_check_dest = true) would otherwise
        // cause copy mode to re-upload every file, ignoring existing destination files.
        configOverrides["NoCheckDest"] = false

        // Per-sync modtime precision window. Non-empty string = pass --modify-window to rclone.
        // Recommended "1s" for pCloud, Dropbox, Box, and any crypt remote — those backends
        // store modtimes at 1-second precision, so a 0.123s local-vs-remote difference
        // would otherwise look like a change and cause every file to be re-transferred.
        if !sync.modifyWindow.isEmpty {
            configOverrides["ModifyWindow"] = sync.modifyWindow
            print("  - Modify window: \(sync.modifyWindow)")
        }

        // Concurrency is NOT one global number — see SyncConcurrencyPolicy.
        // A check costs an API call against a metered cloud and a round trip
        // against a NAS, and those two want opposite answers. The policy
        // resolves both endpoints (following crypt/alias through to whatever
        // backend really does the I/O) and only spends concurrency where it is
        // free. On iOS it returns the conservative numbers unconditionally:
        // rclone's defaults there (4 transfers × upload_concurrency ×
        // chunk_size) can reach 1.5GB+, which triggers extreme I/O throttling
        // — observable as a ~127 B/s stall — so that platform is bounded by
        // memory rather than by latency.
        #if os(iOS) || os(macOS)
        let transfers = SyncConcurrencyPolicy.transfers(
            sourceRemote: sync.sourceRemote,
            destinationRemote: sync.destinationRemote
        )
        let checkers = SyncConcurrencyPolicy.checkers(
            sourceRemote: sync.sourceRemote,
            destinationRemote: sync.destinationRemote
        )
        configOverrides["Transfers"] = transfers
        configOverrides["Checkers"] = checkers
        print("  - Concurrency: \(transfers) transfers / \(checkers) checkers")
        #endif
        // Per-job pin for the same reason as the bridge's global (see
        // RCLONE_LIST_CUTOFF in StartRC): a spilled listing is read back
        // with a STAT/HEAD per entry, and a job inherits whatever global an
        // earlier LoadConfig in this process left behind.
        configOverrides["ListCutoff"] = Self.listCutoff
        #if os(iOS)
        // The other half of the iOS memory mitigation: shrink chunk size and
        // upload concurrency on every remote destination via a connection
        // string. B2, S3, GCS, Azure and others honour these; backends that do
        // not recognise them ignore them gracefully.
        // For all remote destinations: override chunk_size and upload_concurrency via connection string.
        // This reduces per-file memory from e.g. 4 × 96MB = 384MB down to 1 × 8MB = 8MB.
        // The size must be a power of two: Google Drive refuses anything else
        // ("chunk size: 10Mi isn't a power of two"), which failed every iOS sync to Drive.
        if sync.syncType != .bisync, sync.destinationRemote != nil {
            // Connection string syntax inserts parameters between remote name and colon:
            // "myremote:/path" → "myremote,chunk_size=8M,upload_concurrency=1:/path"
            if let colonRange = destFs.range(of: ":") {
                let nameOnly = String(destFs[destFs.startIndex..<colonRange.lowerBound])
                let pathPart  = String(destFs[colonRange.lowerBound...])
                destFs = "\(nameOnly),chunk_size=\(Self.iOSUploadChunkSize),upload_concurrency=1\(pathPart)"
                print("  - iOS connection string: \(destFs)")
                // Update params with the connection-string-modified destFs
                if sync.syncType == .bisync {
                    params["path2"] = destFs
                } else {
                    params["dstFs"] = destFs
                }
            }
        }
        #endif

        // Performance / behavior flags
        //
        // ALWAYS send UseListR, both ways. Sending it only when true left the
        // key absent on an "off" sync, and an absent key in `_config` inherits
        // the GLOBAL — which `startRcloneOptionFloorEnforcer` re-pins to true
        // every 60 seconds. The result was a per-sync setting that could be
        // turned on but never off: "Home — FORTRESS" had fast list disabled
        // and ran with it enabled anyway.
        //
        // Turning it off is safe, whatever the floor's comment says. Both
        // places rclone consults it — `fs/march/march.go:135` for a sync and
        // `fs/walk/walk.go:73` for a listing — gate on
        // `ci.UseListR && f.Features().ListR != nil`, and the FALSE branch is
        // `list.DirSortedFn` / `walkListDirSorted`: bounded, one directory at
        // a time. The `listRwalk` goroutine-per-directory walker behind the
        // 54 GB heap is NOT the false branch of that test. It is reached from
        // `fs/walk/walk.go:160`, whose gate is `doListR == nil ||
        // fi.HaveFilesFrom() || maxLevel >= 0 || ...` and never looks at
        // `ci.UseListR` at all. Forcing UseListR on does not prevent it; only
        // the caller-side `backendSupportsListR` gate does.
        //
        // So this is a performance choice per sync, not a safety interlock,
        // and the owner gets to make it.
        configOverrides["UseListR"] = sync.useFastList
        print("  - Fast list (UseListR): \(sync.useFastList ? "enabled" : "disabled") (per-sync setting)")
        if sync.useSizeOnly {
            configOverrides["SizeOnly"] = true
            print("  - Size only comparison: enabled (skips modtime, compares size only)")
        }
        if sync.ignoreChecksum {
            configOverrides["IgnoreChecksum"] = true
            print("  - Ignore checksum: enabled (skips per-file hash verification)")
        }

        // Rate-limit tuning for backends with dynamic/unpredictable limits (pCloud).
        // --tpslimit throttles request rate to stay under the cap; --low-level-retries
        // governs how hard rclone retries a rate-limited chunk before counting an error.
        if sync.tpsLimit > 0 {
            configOverrides["TPSLimit"] = Double(sync.tpsLimit)
            print("  - TPS limit: \(sync.tpsLimit) transactions/sec")
        }
        if sync.lowLevelRetries > 0 {
            configOverrides["LowLevelRetries"] = sync.lowLevelRetries
            print("  - Low-level retries: \(sync.lowLevelRetries)")
        }

        // Source-walk safety: don't cross mount boundaries.
        // This is the bulletproof fix for the "rclone walks into our own NFS mount and
        // tries to back the cloud up onto itself" failure mode — see the Home Backup
        // template defaults. Maps to rclone --one-file-system.
        if sync.oneFileSystem {
            configOverrides["OneFileSystem"] = true
            print("  - One file system: enabled (rclone will not cross mount boundaries at source)")
        }

        // Symlink / alias handling. rclone honors exactly one of Links / CopyLinks /
        // SkipLinks; setting more than one is undefined. .preserve writes .rclonelink
        // sidecars (recoverable, no linked data duplicated). .follow expands every link
        // to its target's bytes (loses the link, can balloon transfer size for shared
        // targets). .skip silently ignores them.
        // Send ALL THREE explicitly, never just the one we want.
        //
        // The Go layer sets RCLONE_COPY_LINKS=true as a process-wide environment
        // variable (EnterSpaceShared/rclone/rclone.go), so CopyLinks is already
        // true for every job in that process. Setting only Links for .preserve
        // therefore produced BOTH, and rclone refuses that combination outright:
        //
        //     can't use -l/--links with -L/--copy-links
        //
        // The job then failed before touching a single file — 0 transferred, 0
        // checked, nothing written to the destination — and, until the job-level
        // failure fix in pollSyncProgress, was recorded as a COMPLETED backup with
        // a green check. Both backup templates set .preserve, so this hit every
        // Home Backup and every iCloud Drive backup in any process where that env
        // var had been set.
        //
        // Setting the two we don't want to false makes the per-job config
        // authoritative regardless of ambient global/env state.
        // NOTHING is set here on purpose — see SyncPreScan-adjacent note on
        // `localFsString`. Global `_config` writes `ci`, but the values that
        // actually decide symlink behaviour live on the LOCAL BACKEND, and
        // `ci.Links = true` additionally forces `TranslateSymlinks` on EVERY
        // local Fs in the job — which is how a local destination ended up in
        // the same errLinksAndCopyLinks conflict as the source. Links mode is
        // pinned per-Fs via a connection string on srcFs/dstFs instead, which
        // is the only layer the process-wide RCLONE_COPY_LINKS can't override.
        if sync.linksMode != .rcloneDefault {
            print("  - Links mode: \(sync.linksMode) (pinned on the local Fs, not global config)")
        }

        // ── Delete guard, brake #2: in-transfer ─────────────────────────────
        //
        // Merged in alongside BackupDir below so the two backup-safety knobs
        // travel together. This is the brake that still works when the
        // pre-flight was fooled — e.g. the source enumerates fine at start-up
        // and the volume drops out half-way through the run.
        let guardOverrides = BackupDeleteGuard.rcloneConfigOverrides(
            policy: sync.deleteGuardPolicy,
            syncType: sync.syncType,
            destinationFileCount: guardDestinationCount
        )
        for (key, value) in guardOverrides {
            configOverrides[key] = value
        }
        if !guardOverrides.isEmpty {
            print("  - Delete guard: \(guardOverrides)")
        }

        // Add backup-dir if enabled for incremental backups.
        //
        // `runStartedAt` — NOT `Date()`. See the parameter's doc comment: the
        // catalog names this same directory in the run's manifest, and deriving
        // it twice from two different clock reads produced manifests pointing at
        // directories that were never created.
        if sync.backupDirEnabled, let backupPath = sync.getFullBackupDirPath(forDate: runStartedAt) {
            let backupDirFs: String
            if let remote = sync.destinationRemote {
                backupDirFs = "\(remote):\(backupPath)"
            } else {
                backupDirFs = backupPath
            }
            configOverrides["BackupDir"] = backupDirFs
            print("  - Backup dir config: \(backupDirFs)")

            // Note: No exclusion rule needed - rclone requires backup-dir to be outside destination

            // Clean up old backups if size limit is set (before sync starts)
            if let sizeLimit = sync.backupDirSizeLimit, !sizeLimit.isEmpty {
                await cleanupBackupDirectory(sync: sync, sizeLimit: sizeLimit)
            }
        }

        // Apply config overrides if any were set
        if !configOverrides.isEmpty {
            params["_config"] = configOverrides
            print("  - Config overrides: \(configOverrides)")
        }

        // Add filter configuration if present (user filters + hidden backup exclusion).
        //
        // Never for a one-file job: `operations/copyfile` and
        // `operations/movefile` don't consult `_filter` at all (rclone's
        // `moveOrCopyFile` resolves the named object directly), so sending one
        // would put a rule set in the run log that had no effect on the run.
        //
        // `--delete-excluded` is a FILTER option in rclone (`filter.Options`),
        // not a config one: sent under `_config` it was silently ignored and
        // excluded files were never removed from the destination. It only
        // means something to a command that deletes.
        var runFilter = filterDict
        if sync.deleteExcluded, sync.syncType == .sync || sync.syncType == .move {
            runFilter["DeleteExcluded"] = true
            print("  - Delete excluded: enabled")
        }
        if !runFilter.isEmpty, !sync.effectiveSingleFile {
            params["_filter"] = runFilter
            print("  - Filter config: \(runFilter)")
        } else if sync.effectiveSingleFile, !runFilter.isEmpty {
            print("  - Filters skipped: single-file job addresses the file directly")
        }

        // Add BiSync-specific options
        if sync.syncType == .bisync {
            // Use resync for first run (not initialized) or when manually requested
            if !sync.bisyncInitialized || sync.bisyncResync {
                params["resync"] = true
                if !sync.bisyncInitialized {
                    print("  - BiSync resync: enabled (first run initialization)")
                } else {
                    print("  - BiSync resync: enabled (manual resync requested)")
                }
            } else {
                print("  - BiSync resync: disabled (normal operation)")
            }
            if sync.bisyncCheckSyncOnly {
                params["checkSync"] = "only"
                print("  - BiSync check-sync-only: enabled (one-time)")
            } else if sync.bisyncCheckSync {
                // Only set checkSync=true if not in checkSyncOnly mode
                params["checkSync"] = "true"  // rclone expects string, not bool
                print("  - BiSync check-sync: enabled")
            }
            if sync.bisyncForce {
                params["force"] = true
                print("  - BiSync force: enabled (one-time)")
            }
            params["conflictResolve"] = sync.bisyncConflictResolve.rawValue
            print("  - BiSync conflict resolve: \(sync.bisyncConflictResolve.rawValue)")

            // BiSync resilient mode for network issues
            if sync.bisyncResilient {
                params["resilient"] = true
                print("  - BiSync resilient: enabled")
            }

            // BiSync max-delete percentage limit. ALWAYS sent: rclone's
            // `sync/bisync` RC handler leaves MaxDelete at Go's zero value when
            // the parameter is absent (the CLI defaults to 50), so a run without
            // it aborted "too many deletes (>0%)" on the FIRST deletion either
            // side made — every unconfigured BiSync failed as soon as the owner
            // deleted a file. Found by SyncEngineIntegrationTests. Unset = the
            // CLI's documented default.
            let maxDelete = sync.bisyncMaxDelete ?? Self.bisyncDefaultMaxDelete
            params["maxDelete"] = maxDelete
            print("  - BiSync max-delete: \(maxDelete)%\(sync.bisyncMaxDelete == nil ? " (default)" : "")")

            // BiSync backup directories
            if sync.bisyncBackupDir1Enabled, let backupDir1 = sync.bisyncBackupDir1Path, !backupDir1.isEmpty {
                params["backupDir1"] = backupDir1
                print("  - BiSync backupDir1: \(backupDir1)")
            }
            if sync.bisyncBackupDir2Enabled, let backupDir2 = sync.bisyncBackupDir2Path, !backupDir2.isEmpty {
                params["backupDir2"] = backupDir2
                print("  - BiSync backupDir2: \(backupDir2)")
            }
        }

        print("  - Params: \(params)")

        if DEBUG_MODE {
            // Pretty-print the full params JSON for diagnosis
            if let prettyData = try? JSONSerialization.data(withJSONObject: params, options: .prettyPrinted),
               let prettyStr = String(data: prettyData, encoding: .utf8) {
                print("🐛 [DEBUG] Full sync request JSON:\n\(prettyStr)")
            }
        }

        request.httpBody = try JSONSerialization.data(withJSONObject: params)

        // Execute the sync
        var (data, response) = try await CertificateTrustHelper.sharedTrustingSession.data(for: request)

        // The loopback RC password rolls at runtime, and this request built its
        // Authorization header from whatever `sharedPassword` was when the
        // run was assembled. The status-poll loop already handles exactly
        // this — rebuild the header from the CURRENT password, retry, no
        // strike — and on 2026-09-10 sixteen polls in one wave did precisely
        // that and reported "the job is untouched". The one sync START that
        // landed in the same wave had no such path and died with
        // "[rc-loopback] Sync operation failed with HTTP 401". Nothing was
        // wrong with the sync; a request was rejected before it began, which
        // makes a retry both safe and obviously right. One retry: if the
        // fresh password is refused too, the guard below reports it.
        if let http = response as? HTTPURLResponse,
           http.statusCode == 401 || http.statusCode == 403 {
            let fresh = Rclone.getInstance().sharedPassword
            if !fresh.isEmpty,
               let loginData = "\(defaultUser):\(fresh)".data(using: .utf8) {
                request.setValue("Basic \(loginData.base64EncodedString())", forHTTPHeaderField: "Authorization")
            }
            print("🔑 Sync start rejected by the loopback RC server (HTTP \(http.statusCode)) — refreshed credentials and retrying once. No job was started.")
            (data, response) = try await CertificateTrustHelper.sharedTrustingSession.data(for: request)
        }

        if DEBUG_MODE {
            let httpResp = response as? HTTPURLResponse
            print("🐛 [DEBUG] Sync start response HTTP \(httpResp?.statusCode ?? -1)")
            if let rawBody = String(data: data, encoding: .utf8) {
                print("🐛 [DEBUG] Sync start response body: \(rawBody)")
            }
        }

        // Parse response data for error details
        var responseDetails = ""
        if let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            if let error = json["error"] as? String {
                responseDetails = " - \(error)"
            } else if let status = json["status"] as? String {
                responseDetails = " - Status: \(status)"
            }

            // Try to get more detailed error info
            if let path = json["path"] as? String {
                responseDetails += " (path: \(path))"
            }
        } else if let responseString = String(data: data, encoding: .utf8) {
            responseDetails = " - Response: \(responseString)"
        }

        // Check response
        guard let httpResponse = response as? HTTPURLResponse else {
            throw NSError(
                domain: "ScheduledSyncManager",
                code: -1,
                userInfo: [NSLocalizedDescriptionKey: "Invalid HTTP response\(responseDetails)"]
            )
        }

        guard (200...299).contains(httpResponse.statusCode) else {
            // See the note at the other RC error site: a 401/403 here is the
            // app's own loopback server, not the sync's remote.
            let prefix = (httpResponse.statusCode == 401 || httpResponse.statusCode == 403)
                ? "\(SyncFailureClassifier.rcLoopbackMarker) "
                : ""
            throw NSError(
                domain: "ScheduledSyncManager",
                code: httpResponse.statusCode,
                userInfo: [NSLocalizedDescriptionKey: "\(prefix)Sync operation failed with HTTP \(httpResponse.statusCode)\(responseDetails)"]
            )
        }

        // What we actually asked rclone to do, and what it said back. Without this
        // a sync that transfers nothing and still reports "Completed" is
        // indistinguishable from one that had nothing to transfer — which is
        // exactly the state a 74-file run against an EMPTY destination finished
        // in 170ms in.
        syncScanLog.notice("""
            ▶️ [\(LogRedaction.name(sync.name), privacy: .public)] rclone \(LogRedaction.text(rcEndpoint), privacy: .public): \
            srcFs=\(LogRedaction.text(sourceFs), privacy: .public) dstFs=\(LogRedaction.text(destFs), privacy: .public) \
            params=\(String(data: (try? JSONSerialization.data(withJSONObject: params, options: [.sortedKeys])) ?? Data(), encoding: .utf8) ?? "<unencodable>", privacy: .public) \
            → HTTP \(LogRedaction.text(httpResponse.statusCode), privacy: .public) \
            body=\(LogRedaction.text(String(data: data, encoding: .utf8) ?? "<undecodable>"), privacy: .public)
            """)

        // Parse response to get job ID for progress tracking
        if let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            if let jobId = json["jobid"] as? Int {
                print("📊 Sync job started with ID: \(jobId)")
                jobStarted = true  // Mark job as started so defer doesn't cleanup prematurely

                // Poll for completion
                // Keep security-scoped access alive during entire operation
                var pollError: Error? = nil
                do {
                    try await pollSyncProgress(jobId: jobId, syncName: sync.name, execution: &execution, rateLimitAbortStrikes: sync.rateLimitAbortStrikes)
                } catch {
                    // Capture error but don't throw yet - need to cleanup first
                    pollError = error
                }

                // What the job actually did. "Completed" with zero transfers and
                // zero checks means rclone never saw the source.
                // Snapshot first — `execution` is inout and os_log interpolation
                // takes autoclosures, which can't capture an inout parameter.
                let doneChecks = execution.checks.map(String.init) ?? "nil"
                let doneDeletes = execution.deletes.map(String.init) ?? "nil"
                let doneSummary = "transferred=\(execution.filesTransferred) files / \(execution.bytesTransferred) bytes, "
                    + "checks=\(doneChecks), deletes=\(doneDeletes), "
                    + "errors=\(execution.errors.map(String.init) ?? "nil"), err=\(execution.errorMessage ?? "none"), "
                    + "pollError=\(pollError.map { String(describing: $0) } ?? "none")"
                syncScanLog.notice("⏹️ [\(LogRedaction.name(sync.name), privacy: .public)] job \(LogRedaction.text(jobId), privacy: .public) finished: \(LogRedaction.text(doneSummary), privacy: .public)")

                // Put back the iCloud files this run faulted down. Must happen HERE,
                // before cleanupSecurityScope() — evictUbiquitousItem needs the same
                // source scope the walk and the transfer used.
                //
                // Runs even when pollError is set: a sync that failed or was cancelled
                // halfway still materialized everything it read up to that point, and
                // leaving that on disk is the exact disk-filling outcome this exists to
                // prevent. Deliberately not cancellation-checked for the same reason.
                if !datalessICloudItems.isEmpty {
                    await evictRematerializedICloudFiles(datalessICloudItems, syncName: sync.name)
                }

                // NOW stop accessing security-scoped resources (after job completes)
                cleanupSecurityScope()

                // Re-throw error if one occurred
                if let error = pollError {
                    throw error
                }
            } else {
                // No job ID means synchronous completion or error
                if let error = json["error"] as? String {
                    throw NSError(
                        domain: "ScheduledSyncManager",
                        code: -1,
                        userInfo: [NSLocalizedDescriptionKey: "Sync failed: \(error)"]
                    )
                }
                print("⚠️ Sync completed synchronously (no job ID returned)")
                // Same self-eviction as the async path — the deferred cleanup hasn't
                // dropped the source scope yet at this point.
                if !datalessICloudItems.isEmpty {
                    await evictRematerializedICloudFiles(datalessICloudItems, syncName: sync.name)
                }
            }
        } else {
            throw NSError(
                domain: "ScheduledSyncManager",
                code: -1,
                userInfo: [NSLocalizedDescriptionKey: "Failed to parse sync response\(responseDetails)"]
            )
        }
    }

    private func updateExecutionStats(statsUrl: URL, syncName: String, execution: inout SyncExecution, pollCount: Int, cachedAuthHeader: String? = nil, rateLimitMonitor: inout RateLimitMonitor) async {
        var request = URLRequest(url: statsUrl)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")

        if let auth = cachedAuthHeader {
            request.setValue(auth, forHTTPHeaderField: "Authorization")
        } else {
            let password = Rclone.getInstance().sharedPassword
            if !password.isEmpty {
                let loginString = "\(defaultUser):\(password)"
                if let loginData = loginString.data(using: .utf8) {
                    request.setValue("Basic \(loginData.base64EncodedString())", forHTTPHeaderField: "Authorization")
                }
            }
        }

        // Filter stats by group name to get isolated stats for this specific sync
        let params: [String: Any] = ["group": syncName]
        if let httpBody = try? JSONSerialization.data(withJSONObject: params) {
            request.httpBody = httpBody
        }

        do {
            let (data, _) = try await pollingSession.data(for: request)

            if let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                // Debug: show what we got from core/stats
                if pollCount <= 3 || pollCount % 10 == 0 {
                    print("📊 core/stats response: bytes=\(json["bytes"] ?? "nil"), transfers=\(json["transfers"] ?? "nil"), speed=\(json["speed"] ?? "nil")")
                }

                if DEBUG_MODE && (pollCount <= 5 || pollCount % 10 == 0) {
                    // Full stats dump including fields that might reveal why rclone thinks sync is done
                    let fatalError = json["fatalError"] as? Bool ?? false
                    let retryError = json["retryError"] as? Bool ?? false
                    let serverSideCopies = json["serverSideCopies"] as? Int ?? 0
                    let serverSideCopyBytes = json["serverSideCopyBytes"] as? Int64 ?? 0
                    let serverSideMoves = json["serverSideMoves"] as? Int ?? 0
                    let serverSideMoveBytes = json["serverSideMoveBytes"] as? Int64 ?? 0
                    print("🐛 [DEBUG] core/stats extended: fatalError=\(fatalError) retryError=\(retryError) serverSideCopies=\(serverSideCopies)/\(serverSideCopyBytes)B serverSideMoves=\(serverSideMoves)/\(serverSideMoveBytes)B")
                }

                // Update execution with detailed stats
                if let bytes = json["bytes"] as? Int64 {
                    execution.bytesTransferred = bytes
                    // Mirror into non-isolated counter so BandwidthStore can
                    // drive a live chart without hopping to MainActor.
                    self.setActiveBytes(bytes, for: execution.syncId)
                }

                if let totalBytes = json["totalBytes"] as? Int64 {
                    execution.totalBytes = totalBytes
                    if totalBytes > 0 {
                        execution.progress = Double(execution.bytesTransferred) / Double(totalBytes)
                    }
                }

                if let speed = json["speed"] as? Double {
                    execution.speed = speed
                }

                if let eta = json["eta"] as? Double, eta > 0 {
                    execution.eta = TimeInterval(eta)
                } else if json["eta"] is NSNull {
                    execution.eta = nil
                }

                if let transfers = json["transfers"] as? Int {
                    execution.filesTransferred = transfers
                }

                if let totalTransfers = json["totalTransfers"] as? Int {
                    execution.totalFiles = totalTransfers
                }

                if let checks = json["checks"] as? Int {
                    execution.checks = checks
                }

                if let deletes = json["deletes"] as? Int {
                    execution.deletes = deletes
                }

                if let errors = json["errors"] as? Int {
                    execution.errors = errors
                }
                // Our fork's per-run error list (MaxErrorLog in the fork). With
                // it the counts are exact rather than sampled from the last 100
                // transfers, a refusal never masquerades as a broken transfer,
                // and every failure becomes a log entry the owner can read.
                if let errorList = json["errorList"] as? [String] {
                    execution.errorListSeen = true
                    let classified = Self.classifyErrors(errorList)
                    execution.errors = classified.real.count
                    execution.accessDenied = classified.accessDenied.isEmpty ? nil : classified.accessDenied.count
                    execution.accessNote = classified.accessDenied.last.map(Self.pathInError)
                    if !classified.skipped.isEmpty { execution.skipped = classified.skipped.count }
                    if classified.real.isEmpty {
                        execution.errorMessage = nil
                    } else {
                        var joined = ""
                        for text in classified.real where !joined.contains(text) {
                            if joined.count + text.count > maxErrorMessageChars { break }
                            joined += joined.isEmpty ? text : "\n\n" + text
                        }
                        execution.errorMessage = joined
                    }
                    if errorList.count > execution.errorEntriesLogged {
                        let fresh = Self.errorEntries(from: errorList[execution.errorEntriesLogged...], at: Date())
                        execution.errorEntriesLogged = errorList.count
                        execution.logEntries.append(contentsOf: fresh)
                        if execution.logEntries.count > maxLogEntries {
                            execution.logEntries.removeFirst(execution.logEntries.count - maxLogEntries)
                        }
                    }
                }

                // Capture detailed error information from lastError field
                let cycleLastError = json["lastError"] as? String
                if !execution.errorListSeen, let lastError = cycleLastError, !lastError.isEmpty {
                    if execution.errorMessage == nil || execution.errorMessage!.isEmpty {
                        execution.errorMessage = lastError
                    } else if (execution.errorMessage!.count) < maxErrorMessageChars,
                              !execution.errorMessage!.contains(lastError) {
                        execution.errorMessage! += "\n\n" + lastError
                    }
                }

                // Feed the sustained-rate-limit watchdog with this cycle's error
                // count + most-recent error text (used by pollSyncProgress to
                // abort a sync that keeps getting rate-limited).
                rateLimitMonitor.observe(errorCount: execution.errors ?? 0, lastError: cycleLastError)

                // Log formatted stats periodically
                if pollCount % 10 == 0 || pollCount == 1 {
                    var statsComponents: [String] = []

                    // Bytes transferred
                    if execution.totalBytes > 0 {
                        let bytesFormatter = ByteCountFormatter()
                        bytesFormatter.countStyle = .file
                        let transferred = bytesFormatter.string(fromByteCount: execution.bytesTransferred)
                        let total = bytesFormatter.string(fromByteCount: execution.totalBytes)
                        let percentage = Int(execution.progress * 100)
                        statsComponents.append("\(transferred) / \(total) (\(percentage)%)")
                    } else if execution.bytesTransferred > 0 {
                        let bytesFormatter = ByteCountFormatter()
                        bytesFormatter.countStyle = .file
                        let transferred = bytesFormatter.string(fromByteCount: execution.bytesTransferred)
                        statsComponents.append("\(transferred)")
                    }

                    // Speed
                    if let speed = execution.speed, speed > 0 {
                        let bytesFormatter = ByteCountFormatter()
                        bytesFormatter.countStyle = .file
                        let speedStr = bytesFormatter.string(fromByteCount: Int64(speed))
                        statsComponents.append("\(speedStr)/s")
                    }

                    // ETA
                    if let eta = execution.eta, eta > 0 {
                        let hours = Int(eta) / 3600
                        let minutes = (Int(eta) % 3600) / 60
                        let secs = Int(eta) % 60

                        if hours > 0 {
                            statsComponents.append("ETA: \(hours)h \(minutes)m")
                        } else if minutes > 0 {
                            statsComponents.append("ETA: \(minutes)m \(secs)s")
                        } else {
                            statsComponents.append("ETA: \(secs)s")
                        }
                    }

                    // Files transferred
                    if execution.totalFiles > 0 {
                        statsComponents.append("\(execution.filesTransferred)/\(execution.totalFiles) files")
                    } else if execution.filesTransferred > 0 {
                        statsComponents.append("\(execution.filesTransferred) files")
                    }

                    // Checks
                    if let checks = execution.checks, checks > 0 {
                        statsComponents.append("\(checks) checked")
                    }

                    // Deletes
                    if let deletes = execution.deletes, deletes > 0 {
                        statsComponents.append("\(deletes) deleted")
                    }

                    // Errors
                    if let errors = execution.errors, errors > 0 {
                        statsComponents.append("\(errors) errors")
                    }

                    if !statsComponents.isEmpty {
                        print("📊 Sync in progress: \(statsComponents.joined(separator: ", "))")
                    }
                }

                // Note: UI update happens in pollSyncProgress after this function returns
            }
        } catch {
            // Don't fail the sync if stats fetch fails, just log it
            if pollCount == 1 {
                print("⚠️ Failed to fetch core/stats: \(error.localizedDescription)")
            }
        }
    }

    // MARK: - External symlink follow-once

    /// After the main sync completes, back up the symlink/alias targets that fell
    /// OUTSIDE the source tree and weren't covered by any other scheduled sync.
    ///
    /// Layout at the destination:
    ///   <sync.destinationPath>/<externalSymlinkTargetsRoot>/<sha256-of-target-path>/
    ///       …contents of the target…
    ///
    /// And locally (read by restore tooling):
    ///   ~/Library/Application Support/Enter Space/external_symlinks/<sync.id>.json
    ///       — manifest mapping link → target → backup subdir
    ///
    /// Why local-only manifest in v1:
    ///   Writing the manifest to the remote requires either (a) pushing a temp file
    ///   via operations/copyfile or (b) writing through the mounted destination if
    ///   one exists. Both add I/O surface area; deferring until a real restore flow
    ///   needs it. The data is recoverable from the destination subdirs alone.
    /// If `remoteName` is a device-scoped local alias remote (a "Local Folder"
    /// the user added — e.g. iCloud Drive), guarantee this process holds sandbox
    /// access to the underlying folder BEFORE rclone starts, and prove it with a
    /// real probe. Only the per-sync bookmark fields cover local-PATH endpoints;
    /// alias remotes ride on BookmarkManager's shared folder bookmarks, which can
    /// silently lose their grant (quarantined after a slow File Provider resolve,
    /// legacy non-scoped bookmark, revoked scope) — and then every single
    /// transfer fails with "operation not permitted" and no explanation.
    private func ensureLocalAliasAccess(remoteName: String?, needsWrite: Bool) throws {
        guard let remoteName,
              DeviceIdentifier.shared.belongsToThisDevice(remoteName),
              let bookmarkName = DeviceIdentifier.shared.removePrefix(from: remoteName) else {
            // Not this device's remote (another device's alias, or no device
            // prefix at all) — nothing we can enforce here.
            return
        }

        // Only alias remotes backed by a folder bookmark are ours to enforce.
        // Device-prefixed CRYPT remotes (e.g. "Ark-crypt-encrypted") have no
        // bookmark and must pass through untouched — they work via their own
        // wrapped path (often an external volume with PowerBox access).
        guard BookmarkManager.shared.hasBookmark(named: bookmarkName) else { return }

        let displayName = DeviceIdentifier.displayName(for: remoteName)

        guard let url = BookmarkManager.shared.ensureAccess(bookmarkNamed: bookmarkName) else {
            throw NSError(domain: "ScheduledSyncManager", code: -1, userInfo: [
                NSLocalizedDescriptionKey: "The local folder '\(displayName)' can't be accessed right now. If it lives on an external drive, make sure the drive is connected. Otherwise the system has revoked the app's saved permission — remove and re-add the folder under Local Folders, then re-run the sync."
            ])
        }

        try probeFilesystemAccess(at: url, needsWrite: needsWrite, displayName: displayName)
    }

    /// Prove we can actually use `url` the way rclone's local backend will.
    /// For writes this mimics rclone's upload sequence — create, rename, set
    /// modtime, delete — so a dead or read-only grant surfaces as ONE clear,
    /// actionable failure before the job starts instead of one
    /// "operation not permitted" per transferred file.
    private func probeFilesystemAccess(at url: URL, needsWrite: Bool, displayName: String) throws {
        let fm = FileManager.default

        guard needsWrite else {
            guard fm.isReadableFile(atPath: url.path) else {
                throw NSError(domain: "ScheduledSyncManager", code: -1, userInfo: [
                    NSLocalizedDescriptionKey: "Can't read '\(displayName)' (\(url.path)). The app's saved permission for this folder is no longer valid — re-select the folder to grant access again."
                ])
            }
            return
        }

        let token = UUID().uuidString.prefix(8)
        let partial = url.appendingPathComponent(".es-access-probe-\(token).partial")
        let finalFile = url.appendingPathComponent(".es-access-probe-\(token)")
        defer {
            try? fm.removeItem(at: partial)
            try? fm.removeItem(at: finalFile)
        }
        do {
            if !fm.fileExists(atPath: url.path) {
                try fm.createDirectory(at: url, withIntermediateDirectories: true)
            }
            try Data("es".utf8).write(to: partial, options: [])
            try fm.moveItem(at: partial, to: finalFile)
            try fm.setAttributes([.modificationDate: Date()], ofItemAtPath: finalFile.path)
            try fm.removeItem(at: finalFile)
        } catch {
            throw NSError(domain: "ScheduledSyncManager", code: -1, userInfo: [
                NSLocalizedDescriptionKey: "Can't write to '\(displayName)' (\(url.path)): \(error.localizedDescription) The app's saved permission for this folder is no longer valid — re-select the folder (or remove and re-add it under Local Folders) to grant write access again."
            ])
        }
    }

    /// System-software roots follow-once must never back up. A stray symlink into
    /// Xcode, Homebrew, or a simulator runtime would otherwise pull gigabytes of
    /// reinstallable software into every home backup — invisibly, since these copies
    /// run outside the main sync's stats.
    private static let followOnceSkippedRoots: [String] = [
        "/System", "/Library", "/Applications", "/usr", "/bin", "/sbin",
        "/opt", "/private", "/dev", "/cores", "/nix", "/etc", "/var", "/tmp",
    ]

    static func isSystemSoftwarePath(_ path: String) -> Bool {
        followOnceSkippedRoots.contains { root in
            path == root || path.hasPrefix(root + "/")
        }
    }

    /// Upper bound on follow-once targets per run. Real user links number a handful;
    /// hundreds means something degenerate (e.g. a linkfarm) — cap and say so.
    private static let followOnceMaxTargets = 100

    private func runExternalSymlinkFollowOnce(
        sync: ScheduledSync,
        targets: [ExternalSymlinkTarget]
    ) async throws {
        print("🔗 Follow-once: \(targets.count) external symlink target(s) for '\(sync.name)'")

        var manifest: [[String: Any]] = []

        var targets = targets
        if targets.count > Self.followOnceMaxTargets {
            print("⚠️ Follow-once: capping at \(Self.followOnceMaxTargets) targets — \(targets.count - Self.followOnceMaxTargets) dropped this run")
            targets = Array(targets.prefix(Self.followOnceMaxTargets))
        }

        for target in targets {
            try Task.checkCancellation()

            if Self.isSystemSoftwarePath(target.targetPath) {
                print("  ⏭️ Skipping system-software target: \(target.linkPath) -> \(target.targetPath)")
                manifest.append([
                    "linkPath": target.linkPath,
                    "targetPath": target.targetPath,
                    "backupSubdir": NSNull(),
                    "isDirectory": target.targetIsDirectory,
                    "syncedAt": ISO8601DateFormatter().string(from: Date()),
                    "skipped": "system path — reinstallable software is not backed up"
                ])
                continue
            }
            let targetURL = URL(fileURLWithPath: target.targetPath).standardizedFileURL
            // sha256 of the absolute target path keeps subdir names short, stable across
            // runs (so the next sync updates the same subdir, not a new one), and avoids
            // characters that would be problematic on any backend.
            let hash = SHA256.hash(data: Data(target.targetPath.utf8))
            let hashHex = hash.map { String(format: "%02x", $0) }.joined()
            let shortHash = String(hashHex.prefix(16)) // 16 hex chars = 64 bits, plenty for collision avoidance

            let backupRel = "\(sync.externalSymlinkTargetsRoot)/\(shortHash)"
            let backupFullPath: String
            if let remote = sync.destinationRemote {
                backupFullPath = "\(remote):\(sync.destinationPath)/\(backupRel)"
            } else {
                backupFullPath = "\(sync.destinationPath)/\(backupRel)"
            }

            do {
                if target.targetIsDirectory {
                    // Directory target: standard sync/copy of the whole subtree.
                    try await rcloneSyncCopyBlocking(
                        srcFs: targetURL.path,
                        dstFs: backupFullPath,
                        group: sync.name,
                        debugLabel: "external-link-dir"
                    )
                } else {
                    // File target: use operations/copyfile to push just the one file.
                    let parentPath = targetURL.deletingLastPathComponent().path
                    let basename = targetURL.lastPathComponent
                    try await rcloneCopyFileBlocking(
                        srcFs: parentPath,
                        srcRemote: basename,
                        dstFs: backupFullPath,
                        dstRemote: basename,
                        group: sync.name,
                        debugLabel: "external-link-file"
                    )
                }

                manifest.append([
                    "linkPath": target.linkPath,
                    "targetPath": target.targetPath,
                    "backupSubdir": backupRel,
                    "isDirectory": target.targetIsDirectory,
                    "syncedAt": ISO8601DateFormatter().string(from: Date())
                ])
                print("  ✅ \(target.targetPath) → \(backupRel)")
            } catch {
                // Per-target failure is non-fatal — log and continue with the rest so
                // a single broken alias can't kill the whole follow-once pass.
                print("  ⚠️ Failed to back up \(target.targetPath): \(error.localizedDescription)")
                manifest.append([
                    "linkPath": target.linkPath,
                    "targetPath": target.targetPath,
                    "backupSubdir": NSNull(),
                    "isDirectory": target.targetIsDirectory,
                    "syncedAt": ISO8601DateFormatter().string(from: Date()),
                    "error": error.localizedDescription
                ])
            }
        }

        writeExternalSymlinkManifestLocally(syncId: sync.id, syncName: sync.name, manifest: manifest)
    }

    /// Run an rclone sync/copy for a follow-once target and wait for it to finish.
    /// Runs as an ASYNC rc job polled to completion. The old `_async=false` version
    /// hit the URLSession 60 s idle timeout on any non-trivial tree: the app gave up
    /// (and logged a failure) while rclone kept copying invisibly — the "backup says
    /// running for hours but nothing happens" report. The group ties the transfer
    /// into the parent sync's stats so the work is at least attributable.
    private func rcloneSyncCopyBlocking(
        srcFs: String,
        dstFs: String,
        group: String,
        debugLabel: String
    ) async throws {
        let body: [String: Any] = [
            "srcFs": srcFs,
            "dstFs": dstFs,
            "_config": [
                "Transfers": 2,
                "Checkers": 4,
                // Don't get clever with link mode here — the target is an actual filesystem
                // tree, not a tree of symlinks. Default behaviour is correct.
            ]
        ]
        try await startRcJobAndWait(endpoint: "sync/copy", body: body, group: group, debugLabel: debugLabel)
    }

    /// Copy a single follow-once file target via operations/copyfile, run as an
    /// async rc job polled to completion (see rcloneSyncCopyBlocking for why). The
    /// src/dst pair is split into a containing fs + remote-relative path the way
    /// rclone's RC expects (srcFs + srcRemote, dstFs + dstRemote).
    private func rcloneCopyFileBlocking(
        srcFs: String,
        srcRemote: String,
        dstFs: String,
        dstRemote: String,
        group: String,
        debugLabel: String
    ) async throws {
        let body: [String: Any] = [
            "srcFs": srcFs,
            "srcRemote": srcRemote,
            "dstFs": dstFs,
            "dstRemote": dstRemote,
        ]
        try await startRcJobAndWait(endpoint: "operations/copyfile", body: body, group: group, debugLabel: debugLabel)
    }

    /// Start an rclone RC job (`_async=true`) and poll job/status until it finishes.
    /// Throws on start failure, job error, or task cancellation (the job is stopped
    /// via job/stop before rethrowing so no invisible transfer keeps running).
    private func startRcJobAndWait(
        endpoint: String,
        body: [String: Any],
        group: String,
        debugLabel: String
    ) async throws {
        let url = await Rclone.getInstance().getRcUrl().appendingPathComponent(endpoint)
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        attachBasicAuth(to: &req)

        var body = body
        body["_async"] = true
        body["_group"] = group
        req.httpBody = try JSONSerialization.data(withJSONObject: body)

        let (data, resp) = try await CertificateTrustHelper.sharedTrustingSession.data(for: req)
        try throwIfRcloneError(data: data, response: resp, debugLabel: debugLabel)

        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let jobId = json["jobid"] as? Int else {
            throw NSError(domain: "ScheduledSyncManager", code: -1,
                          userInfo: [NSLocalizedDescriptionKey: "[\(debugLabel)] no jobid in \(endpoint) response"])
        }

        let statusUrl = await Rclone.getInstance().getRcUrl().appendingPathComponent("job/status")
        let statusBody = try JSONSerialization.data(withJSONObject: ["jobid": jobId])

        // Same unbounded-wait hazard as the main progress poller: this loop
        // only ever exited on `finished == true`, so an RC server that forgot
        // the job (restart, reap, id reuse) left it spinning for the life of
        // the process. These follow-once copies are small by construction, so
        // the ceiling can be much tighter than the main loop's.
        let waitBegan = Date()
        let maxWait: TimeInterval = 6 * 60 * 60
        var vanishedStrikes = 0

        while true {
            if Date().timeIntervalSince(waitBegan) >= maxWait {
                throw NSError(domain: "ScheduledSyncManager", code: -1,
                              userInfo: [NSLocalizedDescriptionKey:
                                "[\(debugLabel)] gave up waiting after 6 hours"])
            }
            do {
                try Task.checkCancellation()
            } catch {
                // Best-effort stop so cancellation doesn't leave an orphaned job
                // grinding away with no UI attached to it.
                let stopUrl = await Rclone.getInstance().getRcUrl().appendingPathComponent("job/stop")
                var stopReq = URLRequest(url: stopUrl)
                stopReq.httpMethod = "POST"
                stopReq.setValue("application/json", forHTTPHeaderField: "Content-Type")
                attachBasicAuth(to: &stopReq)
                stopReq.httpBody = statusBody
                _ = try? await pollingSession.data(for: stopReq)
                throw error
            }

            var statusReq = URLRequest(url: statusUrl)
            statusReq.httpMethod = "POST"
            statusReq.setValue("application/json", forHTTPHeaderField: "Content-Type")
            attachBasicAuth(to: &statusReq)
            statusReq.httpBody = statusBody

            if let (statusData, _) = try? await pollingSession.data(for: statusReq),
               let status = try? JSONSerialization.jsonObject(with: statusData) as? [String: Any] {
                if let finished = status["finished"] as? Bool {
                    vanishedStrikes = 0
                    if finished {
                        if status["success"] as? Bool == true {
                            return
                        }
                        let message = (status["error"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? "job failed"
                        throw NSError(domain: "ScheduledSyncManager", code: -1,
                                      userInfo: [NSLocalizedDescriptionKey: "[\(debugLabel)] \(message)"])
                    }
                } else {
                    // No `finished` field means rclone answered with its error
                    // shape — "job not found" and friends. Give it a few polls
                    // in case the RC server is restarting, then stop waiting.
                    vanishedStrikes += 1
                    if vanishedStrikes >= Self.maxUnhealthyPollStrikes {
                        let reason = (status["error"] as? String) ?? "job state unavailable"
                        throw NSError(domain: "ScheduledSyncManager", code: -1,
                                      userInfo: [NSLocalizedDescriptionKey:
                                        "[\(debugLabel)] \(reason)"])
                    }
                }
            }
            // Poll request failed or job still running — wait and retry.
            try await Task.sleep(nanoseconds: 5_000_000_000)
        }
    }

    /// Attach HTTP Basic auth to an outgoing rclone RC request using the shared password.
    private func attachBasicAuth(to req: inout URLRequest) {
        let password = Rclone.getInstance().sharedPassword
        guard !password.isEmpty else { return }
        let loginString = "\(defaultUser):\(password)"
        if let loginData = loginString.data(using: .utf8) {
            req.setValue("Basic \(loginData.base64EncodedString())", forHTTPHeaderField: "Authorization")
        }
    }

    /// Validate an rclone RC response and throw with a useful message on error.
    private func throwIfRcloneError(data: Data, response: URLResponse, debugLabel: String) throws {
        guard let http = response as? HTTPURLResponse else {
            throw NSError(domain: "ScheduledSyncManager", code: -1,
                          userInfo: [NSLocalizedDescriptionKey: "[\(debugLabel)] non-HTTP response"])
        }
        if !(200..<300).contains(http.statusCode) {
            var detail = "HTTP \(http.statusCode)"
            if let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let err = json["error"] as? String {
                detail += " — \(err)"
            } else if let body = String(data: data, encoding: .utf8) {
                detail += " — \(body.prefix(200))"
            }
            throw NSError(domain: "ScheduledSyncManager", code: http.statusCode,
                          userInfo: [NSLocalizedDescriptionKey: "[\(debugLabel)] \(detail)"])
        }
    }

    /// Write the follow-once manifest to ~/Library/Application Support/Enter Space/external_symlinks/<id>.json
    /// Failures are logged but never thrown — manifest is best-effort metadata.
    private func writeExternalSymlinkManifestLocally(syncId: UUID, syncName: String, manifest: [[String: Any]]) {
        do {
            let fm = FileManager.default
            let appSupport = try fm.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                        appropriateFor: nil, create: true)
            let dir = appSupport.appendingPathComponent("Enter Space/external_symlinks", isDirectory: true)
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            let file = dir.appendingPathComponent("\(syncId.uuidString).json")

            let wrapper: [String: Any] = [
                "syncId": syncId.uuidString,
                "syncName": syncName,
                "updatedAt": ISO8601DateFormatter().string(from: Date()),
                "entries": manifest
            ]
            let json = try JSONSerialization.data(withJSONObject: wrapper, options: [.prettyPrinted])
            try json.write(to: file, options: [.atomic])
            print("📝 External-symlink manifest written: \(file.path)")
        } catch {
            print("⚠️ Failed to write external-symlink manifest: \(error.localizedDescription)")
        }
    }

    // MARK: -

    /// Errors that describe something no run could have done differently, and
    /// that the owner cannot act on. Counted and reported like AppleDouble
    /// files: subtracted from the total, and a run whose errors are ALL of this
    /// kind finishes as successful.
    ///
    /// The file-change path has treated both of these as benign since it was
    /// written ("not a failure worth counting or notifying on"). A full run
    /// took rclone's tally verbatim instead, so the same events that were
    /// silently skipped on one path failed the run on the other — a home backup
    /// reported 69 errors, headlined by an AddressBook directory macOS will
    /// never open, and buried whatever was actually wrong underneath them.
    /// rclone's `corrupted on transfer: sizes differ src(…) N vs dst(…) M`
    /// with M > N. That is not corruption: the source was appended to while
    /// rclone was reading it, so more bytes arrived than the initial stat
    /// promised. A 3.3 GB file did exactly this on 2026-09-10 — dst came out
    /// 3,067,904 bytes LARGER than src. Live databases, VM disks and logs all
    /// do it, and the next run simply copies the newer length.
    ///
    /// Deliberately one-directional. dst SMALLER than src is a short write,
    /// and that one really is a damaged copy — it stays a real error.
    /// Anything that does not parse stays a real error too.
    /// `stat failed: sftp: "Operation unsupported"` is a server refusing a
    /// request every SFTP server is expected to answer, while answering every
    /// other request in the same run — the FORTRESS NAS did it 44 times
    /// against 147,063 successful checks. rclone needs STAT to create parent
    /// folders and to re-create objects from a spilled listing, so the
    /// affected files fail. Nothing on this Mac changes what the server
    /// answers; the classifier no longer calls it "Destination offline", and
    /// this says what it is.
    static func statRefusedExplanation(errorText: String, destinationName: String) -> String? {
        let s = errorText.lowercased()
        guard s.contains("operation unsupported"), s.contains("stat failed") else { return nil }
        return String(localized: "\(destinationName) answered “Operation unsupported” to a file-status (STAT) request. rclone needs STAT to create parent folders and to read back large listings, so the affected files were skipped this run and will be retried next time. The destination is reachable — it is refusing a request every SFTP server is expected to answer, and nothing on this Mac changes that.")
    }

    /// rclone's per-run `errorList` (our fork; see MaxErrorLog there), sorted
    /// into the three things the owner has to tell apart. `accessDenied` is
    /// every refusal the OS made — App Sandbox, TCC, another app's container
    /// — which is a boundary, not a fault: the backup is complete for
    /// everything Enter Space may read. `skipped` is what the next run will
    /// not repeat as a problem (AppleDouble sidecars, files that vanished or
    /// grew mid-copy). `real` is everything else, and only `real` fails a run.
    struct ClassifiedErrors: Equatable {
        var real: [String] = []
        var accessDenied: [String] = []
        var skipped: [String] = []
    }

    static func isAccessDenied(_ text: String) -> Bool {
        let s = text.lowercased()
        return s.contains("operation not permitted") || s.contains("permission denied")
            || s.contains(": eperm") || s.contains(": eacces")
    }

    static func classifyErrors(_ list: [String]) -> ClassifiedErrors {
        var out = ClassifiedErrors()
        for text in list {
            if text.contains("/._") {
                out.skipped.append(text)
            } else if isAccessDenied(text) {
                out.accessDenied.append(text)
            } else if isUnactionableTransferError(text) {
                out.skipped.append(text)
            } else {
                out.real.append(text)
            }
        }
        return out
    }

    /// The verdict for a finished run, from the classified list and what the
    /// run managed to do. Refusals alone never fail a run that read anything;
    /// a run that could read NOTHING and was refused is the one case where
    /// "no access" is the whole story, and that one the owner can act on.
    enum RunVerdict: Equatable {
        case clean
        case warningsOnly(accessDenied: Int, skipped: Int)
        case nothingReadable(accessDenied: Int)
        case failed(real: Int)
    }

    static func runVerdict(errors: ClassifiedErrors, checks: Int, transfers: Int) -> RunVerdict {
        if !errors.real.isEmpty { return .failed(real: errors.real.count) }
        if !errors.accessDenied.isEmpty, checks + transfers == 0 {
            return .nothingReadable(accessDenied: errors.accessDenied.count)
        }
        if errors.accessDenied.isEmpty, errors.skipped.isEmpty { return .clean }
        return .warningsOnly(accessDenied: errors.accessDenied.count, skipped: errors.skipped.count)
    }

    /// The path an rclone error is about, for the Activity Log's file column:
    /// the quoted path in `failed to open directory "X"`, else rclone's own
    /// `relative/path: message` prefix (the source-relative name every
    /// per-file error carries, which the owner recognises), else the target
    /// of `open /abs/path:` for job-level errors that have no prefix, else
    /// the text.
    static func pathInError(_ text: String) -> String {
        if let open = text.range(of: "\""), let close = text[open.upperBound...].range(of: "\"") {
            let quoted = String(text[open.upperBound..<close.lowerBound])
            if !quoted.isEmpty { return quoted }
        }
        if let colon = text.range(of: ": ") {
            let prefix = String(text[..<colon.lowerBound])
            let lower = prefix.lowercased()
            if !prefix.isEmpty, !lower.hasPrefix("failed"), !lower.hasPrefix("error"), !lower.hasPrefix("couldn't"),
               !prefix.contains("\n") {
                return prefix
            }
        }
        if let open = text.range(of: "open /") {
            let rest = text[text.index(open.lowerBound, offsetBy: 5)...]
            if let colon = rest.range(of: ":") { return String(rest[..<colon.lowerBound]) }
            return String(rest)
        }
        return text
    }

    /// One Activity Log entry per item of rclone's error list, so the
    /// Failures and Warnings tabs show what the counts count, instead of
    /// staying blank beside "8 errors" because only transfers ever made it in.
    static func errorEntries(from list: ArraySlice<String>, at now: Date) -> [SyncLogEntry] {
        list.map { text in
            let path = pathInError(text)
            if text.contains("/._") || (!isAccessDenied(text) && isUnactionableTransferError(text)) {
                return SyncLogEntry(timestamp: now, fileName: path, fileSize: 0, bytesTransferred: 0,
                                    operation: "skipped", error: nil, checked: true)
            }
            if isAccessDenied(text) {
                return SyncLogEntry(timestamp: now, fileName: path, fileSize: 0, bytesTransferred: 0,
                                    operation: "no access", error: nil, checked: true)
            }
            return SyncLogEntry(timestamp: now, fileName: path, fileSize: 0, bytesTransferred: 0,
                                operation: "failed", error: text, checked: false)
        }
    }

    static func sourceGrewDuringCopy(errorText: String) -> Bool {
        guard errorText.contains("sizes differ"),
              let re = try? NSRegularExpression(pattern: #"sizes differ src\(.*?\) (\d+) vs dst\(.*?\) (\d+)"#),
              let m = re.firstMatch(in: errorText, range: NSRange(errorText.startIndex..., in: errorText)),
              let srcR = Range(m.range(at: 1), in: errorText),
              let dstR = Range(m.range(at: 2), in: errorText),
              let src = Int64(errorText[srcR]), let dst = Int64(errorText[dstR]) else { return false }
        return dst > src
    }

    /// The owner-facing sentence for a grew-during-copy error, or nil when the
    /// text is not one. Shared by `explainedFailure` and the job-level branch
    /// of the poll loop so the two cannot drift.
    static func grewDuringCopyExplanation(errorText: String) -> String? {
        guard let grew = sourceGrowthBytes(errorText: errorText) else { return nil }
        let mb = String(format: "%.1f", Double(grew) / 1_048_576)
        return String(localized: "A file was still being written while it was copied — it grew by \(mb) MB during the transfer. Nothing is corrupted; the destination has the file as it was at that moment, and the next run will pick up the newer version.")
    }

    /// Bytes by which the source outgrew its stat, for the explanation. nil if
    /// `sourceGrewDuringCopy` would say false.
    static func sourceGrowthBytes(errorText: String) -> Int64? {
        guard let re = try? NSRegularExpression(pattern: #"sizes differ src\(.*?\) (\d+) vs dst\(.*?\) (\d+)"#),
              let m = re.firstMatch(in: errorText, range: NSRange(errorText.startIndex..., in: errorText)),
              let srcR = Range(m.range(at: 1), in: errorText),
              let dstR = Range(m.range(at: 2), in: errorText),
              let src = Int64(errorText[srcR]), let dst = Int64(errorText[dstR]), dst > src else { return nil }
        return dst - src
    }

    static func isUnactionableTransferError(_ error: String) -> Bool {
        // A file that was still being written when it was read. See
        // sourceGrewDuringCopy — only the grew-larger direction qualifies.
        if sourceGrewDuringCopy(errorText: error) { return true }
        let e = error.lowercased()
        // The source vanished between listing and copy. A home folder churns
        // through temp files, atomic-save swaps, lock files and SQLite WALs
        // constantly, so a path that disappears mid-flight is ordinary.
        if e.contains("no such file or directory") || e.contains("not found") { return true }
        // macOS refused the read and will refuse it again: the TCC-gated
        // subtrees need entitlements a sandboxed build cannot carry.
        // `DefaultSyncExcludes.systemReserved` keeps future runs out of the
        // known ones; this covers the rest, and anything a destination already
        // recorded before that filter existed.
        if e.contains("operation not permitted") || e.contains("permission denied") { return true }
        return false
    }

    private func fetchDetailedErrors(syncName: String) async -> (errors: String?, appleDoubleCount: Int) {
        let transferredUrl = await Rclone.getInstance().getRcUrl().appendingPathComponent("core/transferred")

        var request = URLRequest(url: transferredUrl)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")

        // Add HTTP Basic Auth
        let password = Rclone.getInstance().sharedPassword
        if !password.isEmpty {
            let user = defaultUser
            let loginString = "\(user):\(password)"
            if let loginData = loginString.data(using: .utf8) {
                let base64LoginString = loginData.base64EncodedString()
                request.setValue("Basic \(base64LoginString)", forHTTPHeaderField: "Authorization")
            }
        }

        // Filter by group to get only this sync's transfers
        let params: [String: Any] = ["group": syncName]
        if let httpBody = try? JSONSerialization.data(withJSONObject: params) {
            request.httpBody = httpBody
        }

        do {
            let (data, _) = try await pollingSession.data(for: request)

            if let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let transferred = json["transferred"] as? [[String: Any]] {

                // Extract all errors from failed transfers
                var errorMessages: [String] = []
                var applDoubleErrors: [String] = []  // Track ._ file errors separately
                var unactionableErrors: [String] = []  // Vanished sources and TCC-denied reads

                for transfer in transferred {
                    if let error = transfer["error"] as? String, !error.isEmpty {
                        if let name = transfer["name"] as? String {
                            // Check if this is an AppleDouble ._ metadata file
                            // Check both the filename and any path components for ._ prefix
                            let fileName = (name as NSString).lastPathComponent
                            let pathComponents = name.components(separatedBy: "/")
                            let hasAppleDoubleFile = pathComponents.contains(where: { $0.hasPrefix("._") })

                            print("🔍 Error analysis:")
                            print("   Full path: \(name)")
                            print("   Last component: \(fileName)")
                            print("   Has ._ in path components: \(hasAppleDoubleFile)")
                            print("   Error: \(error)")

                            if fileName.hasPrefix("._") || hasAppleDoubleFile {
                                // This is a macOS metadata file error - track separately
                                applDoubleErrors.append("• \(name): \(error)")
                                print("   ✅ DETECTED AS APPLEDOUBLE - WILL IGNORE")
                            } else if Self.isUnactionableTransferError(error) {
                                unactionableErrors.append("• \(name): \(error)")
                                print("   ✅ DETECTED AS UNACTIONABLE (vanished or denied) - WILL IGNORE")
                            } else {
                                // Real file error
                                errorMessages.append("• \(name): \(error)")
                                print("   ❌ DETECTED AS REAL ERROR - WILL REPORT")
                            }
                        } else if Self.isUnactionableTransferError(error) {
                            unactionableErrors.append("• \(error)")
                            print("⚠️ Unactionable error without name (ignored): \(error)")
                        } else {
                            errorMessages.append("• \(error)")
                            print("⚠️ Error without name: \(error)")
                        }
                    }
                }

                // Only report real errors, not ._ file errors
                let discounted = applDoubleErrors.count + unactionableErrors.count
                print("📊 Error summary: \(errorMessages.count) real, \(applDoubleErrors.count) AppleDouble, \(unactionableErrors.count) unactionable")

                if !errorMessages.isEmpty {
                    // Limit to first 20 errors to avoid overwhelming the UI
                    let displayErrors = Array(errorMessages.prefix(20))
                    var result = displayErrors.joined(separator: "\n")

                    if errorMessages.count > 20 {
                        result += "\n... and \(errorMessages.count - 20) more error(s)"
                    }

                    print("🔴 Returning real errors (will mark sync as failed)")
                    return (result, discounted)
                } else if discounted > 0 {
                    // Nothing actionable happened: only ._ metadata files, files
                    // that vanished mid-flight, or reads macOS will never allow.
                    print("✅ Only discountable errors occurred (\(applDoubleErrors.count) AppleDouble, \(unactionableErrors.count) unactionable) - marking sync successful")
                    return (nil, discounted)
                } else {
                    print("ℹ️ No errors found in transferred data")
                }
            }
        } catch {
            print("⚠️ Failed to fetch detailed errors from core/transferred: \(error)")
        }

        return (nil, 0)
    }

    private func fetchCompletedTransfers(syncName: String, execution: inout SyncExecution, pollCount: Int, transferringFiles: [TransferringFile], processedTransferIds: inout Set<String>, logWriter: SyncLogWriter? = nil) async {
        // Local date formatters — avoids unsafe lazy instance properties on a non-actor class
        let dateFormatter: ISO8601DateFormatter = {
            let f = ISO8601DateFormatter()
            f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            return f
        }()
        let dateFormatterFallback = ISO8601DateFormatter()

        let transferredUrl = await Rclone.getInstance().getRcUrl().appendingPathComponent("core/transferred")

        var request = URLRequest(url: transferredUrl)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")

        // Add HTTP Basic Auth
        let password = Rclone.getInstance().sharedPassword
        if !password.isEmpty {
            let user = defaultUser
            let loginString = "\(user):\(password)"
            if let loginData = loginString.data(using: .utf8) {
                let base64LoginString = loginData.base64EncodedString()
                request.setValue("Basic \(base64LoginString)", forHTTPHeaderField: "Authorization")
            }
        }

        // Filter by group name to get transfers for this specific sync
        let params: [String: Any] = ["group": syncName]
        if let httpBody = try? JSONSerialization.data(withJSONObject: params) {
            request.httpBody = httpBody
        }

        do {
            let (data, _) = try await pollingSession.data(for: request)

            if let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let transferred = json["transferred"] as? [[String: Any]] {

                // Debug: show transferred count periodically
                if pollCount % 5 == 0 || pollCount == 1 {
                    print("📋 [Poll #\(pollCount)] core/transferred returned \(transferred.count) completed transfers, \(transferringFiles.count) in-progress")
                }

                // In-progress entries live at the front of the array (prior iteration's
                // sort put them there). Drop just the prefix — avoids scanning the whole
                // array, which is O(n) in a potentially 500-entry log.
                let inProgressPrefixCount = execution.logEntries.prefix(while: { $0.isInProgress }).count
                if inProgressPrefixCount > 0 {
                    execution.logEntries.removeFirst(inProgressPrefixCount)
                }

                let now = Date()
                let newInProgress: [SyncLogEntry] = transferringFiles.map { file in
                    SyncLogEntry(
                        timestamp: now,
                        fileName: file.name,
                        fileSize: file.size,
                        bytesTransferred: 0,
                        operation: "transferring",
                        error: nil,
                        checked: false,
                        isInProgress: true
                    )
                }

                // Collect new completed entries into a local buffer rather than inserting
                // into execution.logEntries in a loop (each insert(at:) is O(n)).
                // Iterate newest-first — rclone appends to its internal list — and stop
                // once we've gathered enough to fill the in-memory cap. Every entry is
                // also flushed to disk via logWriter so the full history is preserved
                // without pinning memory.
                var newCompleted: [SyncLogEntry] = []
                newCompleted.reserveCapacity(min(transferred.count, maxLogEntries))
                var skippedForCap = 0

                outer: for transfer in transferred.reversed() {
                    guard let name = transfer["name"] as? String,
                          let what = transfer["what"] as? String else { continue }

                    let logId = "\(name)_\(what)"

                    // Skip already-processed transfers (O(1) lookup).
                    if processedTransferIds.contains(logId) { continue }
                    // Cap the dedup set to bound memory; once capped, rely on the
                    // logEntries cap + this iteration's cap to keep work bounded.
                    if processedTransferIds.count < maxProcessedTransferIds {
                        processedTransferIds.insert(logId)
                    }

                    // rclone is done with this file — if the run materialized it
                    // from iCloud, put it back NOW rather than at the end of the
                    // sync. Hoisted above every later `continue`/`break outer`
                    // (which exist for log-entry capping) so eviction can't be
                    // skipped by logging decisions.
                    ICloudIncrementalEvictor.registered(forGroup: syncName)?.noteCompleted(name)

                    let size: Int64
                    if let v = transfer["size"] as? Int64 { size = v }
                    else if let v = transfer["size"] as? Int { size = Int64(v) }
                    else { continue }

                    let bytes: Int64
                    if let v = transfer["bytes"] as? Int64 { bytes = v }
                    else if let v = transfer["bytes"] as? Int { bytes = Int64(v) }
                    else { continue }

                    let checked: Bool
                    if let v = transfer["checked"] as? Bool { checked = v }
                    else if let v = transfer["checked"] as? Int { checked = v != 0 }
                    else { continue }

                    let errorStr = transfer["error"] as? String

                    // Skip items that were only checked/skipped (no actual transfer or error)
                    if checked && (errorStr ?? "").isEmpty { continue }
                    // With the fork's error list every failure already has an
                    // entry (errorEntries); a second one from here would double it.
                    if execution.errorListSeen, let e = errorStr, !e.isEmpty { continue }

                    // Skip AppleDouble ._ metadata files
                    let fileName = (name as NSString).lastPathComponent
                    if fileName.hasPrefix("._") || name.contains("/._") {
                        continue
                    }

                    var timestamp = now
                    if let ts = transfer["completed_at"] as? String ?? transfer["started_at"] as? String {
                        timestamp = dateFormatter.date(from: ts) ?? dateFormatterFallback.date(from: ts) ?? now
                    }

                    let logEntry = SyncLogEntry(
                        timestamp: timestamp,
                        fileName: name,
                        fileSize: size,
                        bytesTransferred: bytes,
                        operation: what,
                        error: errorStr,
                        checked: checked,
                        isInProgress: false
                    )
                    newCompleted.append(logEntry)
                    // Flush to disk — bypasses the in-memory cap, no parsing/dedup
                    // cost on subsequent polls (the file is append-only).
                    if let writer = logWriter {
                        await writer.append(logEntry)
                    }

                    if let error = errorStr, !error.isEmpty,
                       (execution.errorMessage?.count ?? 0) < maxErrorMessageChars {
                        if execution.errorMessage == nil || execution.errorMessage!.isEmpty {
                            execution.errorMessage = String(localized: "Error in \(name): \(error)")
                        } else if !execution.errorMessage!.contains(error) {
                            execution.errorMessage! += "\n\n\(name): \(error)"
                        }
                    }

                    // Stop once we've buffered a full cap's worth of new entries —
                    // anything older will be trimmed below anyway.
                    if newCompleted.count >= maxLogEntries {
                        skippedForCap = transferred.count - newCompleted.count
                        break outer
                    }
                }

                if !newCompleted.isEmpty && (pollCount % 5 == 0 || pollCount <= 3) {
                    print("📋 Added \(newCompleted.count) new completed transfers (tracked: \(processedTransferIds.count)\(skippedForCap > 0 ? ", skipped \(skippedForCap) older for cap" : ""))")
                }

                // Rebuild: in-progress first, then freshly-added newest-first, then
                // the surviving older completed entries (already newest-first from
                // prior polls). Cap to maxLogEntries completed entries.
                let priorCompleted = execution.logEntries // in-progress prefix already removed
                let completedRoom = max(0, maxLogEntries - newCompleted.count)
                let keptPrior = priorCompleted.prefix(completedRoom)

                var rebuilt: [SyncLogEntry] = []
                rebuilt.reserveCapacity(newInProgress.count + newCompleted.count + keptPrior.count)
                rebuilt.append(contentsOf: newInProgress)
                rebuilt.append(contentsOf: newCompleted)
                rebuilt.append(contentsOf: keptPrior)
                execution.logEntries = rebuilt

                // Incremental save throttled to ~every 2 minutes. JSON-encoding the
                // execution (with its logEntries array) and writing to disk is the
                // single biggest I/O hit in the poll loop; doing it every 30s during
                // a large sync was costing real wall-clock time.
                if pollCount % 12 == 0 {
                    executionStorage.saveExecution(execution)
                }
            } else {
                if pollCount <= 3 {
                    print("⚠️ [Poll #\(pollCount)] core/transferred returned no data or invalid format")
                }
            }
        } catch {
            print("⚠️ Failed to fetch completed transfers: \(error)")
        }
    }

    /// Tracks SUSTAINED rate limiting across core/stats samples so a backend
    /// that hard-limits (e.g. pCloud's dynamic, unpredictable limits) doesn't
    /// retry forever. `strikes` rises by 1 per stats cycle that shows NEW
    /// rate-limited errors and decays by 1 on a clean cycle, so only continuous
    /// limiting accumulates toward the abort threshold.
    struct RateLimitMonitor {
        private(set) var strikes = 0
        private var lastErrorCount = 0

        mutating func observe(errorCount: Int, lastError: String?) {
            let newErrors = errorCount - lastErrorCount
            lastErrorCount = errorCount
            if newErrors > 0 {
                if let e = lastError, Self.isRateLimit(e) { strikes += 1 }
                // new errors that aren't rate-limit: leave strikes unchanged
            } else {
                strikes = max(0, strikes - 1)   // calm cycle → decay
            }
        }

        static func isRateLimit(_ s: String) -> Bool {
            let l = s.lowercased()
            return l.contains("429")
                || l.contains("too many requests")
                || l.contains("rate limit") || l.contains("rate-limit") || l.contains("ratelimit")
                || l.contains("rate_limited") || l.contains("rate limited")
                || l.contains("slow down") || l.contains("slowdown")
        }
    }

    /// Watches a transfer that is technically still running but has stopped
    /// being worth running.
    ///
    /// The owner's words: "if a destination becomes so slow (rate limited)
    /// I'd like to just cancel the job as rate limited rather than let it
    /// stall out trying endlessly with only a few bytes per second."
    ///
    /// Every threshold here is chosen so the detector cannot fire on a run
    /// that is merely slow:
    ///
    /// - `throughputFloor` (1 KiB/s) is an order of magnitude below the
    ///   slowest link anyone would deliberately back up over. At this rate a
    ///   single 100 MB file needs more than a day; the transfer is not going
    ///   to finish in any useful time, which is the whole definition of a
    ///   stall.
    /// - `observationWindow` (10 minutes) is measured as ONE complete window,
    ///   not sampled instant by instant, so a burst-and-pause backend and a
    ///   long directory listing both average out inside it. It is short
    ///   enough that an hourly sync loses at most one slot to a wedged run.
    /// - `gracePeriod` (5 minutes from rclone's own `elapsedTime`) covers the
    ///   start of a run, which is spent listing and checking rather than
    ///   transferring.
    /// - A window in which `checks` advanced is treated as productive even if
    ///   no bytes moved. That is the big-file checksum pass and the
    ///   nothing-to-do case, and neither is a stall.
    ///
    /// Only ever consulted while bytes remain OUTSTANDING (`totalBytes >
    /// bytes`). A run with nothing left to send is finishing, not stalling.
    struct StallMonitor {
        static let throughputFloor: Int64 = 1024
        static let observationWindow: TimeInterval = 600
        static let gracePeriod: TimeInterval = 300

        private var windowStart: Date?
        private var windowStartBytes: Int64 = 0
        private var windowStartChecks: Int = 0

        /// Feed one `core/stats` cycle. Returns true exactly once the
        /// transfer has spent a full window below the floor.
        mutating func observe(
            bytes: Int64,
            totalBytes: Int64,
            checks: Int,
            elapsed: TimeInterval,
            now: Date = Date()
        ) -> Bool {
            // Nothing outstanding, or too early to judge.
            guard totalBytes > bytes, elapsed >= Self.gracePeriod else {
                windowStart = nil
                return false
            }

            guard let start = windowStart else {
                openWindow(at: now, bytes: bytes, checks: checks)
                return false
            }

            let span = now.timeIntervalSince(start)
            guard span >= Self.observationWindow else { return false }

            let movedBytes = max(0, bytes - windowStartBytes)
            let movedChecks = max(0, checks - windowStartChecks)
            let rate = Double(movedBytes) / span

            // Productive window — checking counts as progress.
            if rate >= Double(Self.throughputFloor) || movedChecks > 0 {
                openWindow(at: now, bytes: bytes, checks: checks)
                return false
            }
            return true
        }

        private mutating func openWindow(at now: Date, bytes: Int64, checks: Int) {
            windowStart = now
            windowStartBytes = bytes
            windowStartChecks = checks
        }
    }

    /// A run that this app stopped on purpose, carrying the classification
    /// so `executeSync` never has to re-derive it from a string it wrote
    /// itself.
    struct SyncRunAborted: LocalizedError {
        let kind: SyncFailureKind
        let message: String
        var errorDescription: String? { message }
    }

    /// Hard ceiling on how long one poll loop may run before it gives up and
    /// releases the sync.
    ///
    /// A first full multi-terabyte backup to a slow offsite legitimately runs
    /// for a day or more, so this is deliberately generous — but it is
    /// FINITE, which the old loop was not. The wedged "Home  - Offsite" sync
    /// this bound exists for reached poll #47,467 (five and a half days)
    /// while blocking every subsequent scheduled run of the same sync.
    static let maxPollWallClock: TimeInterval = 72 * 60 * 60

    /// Belt-and-braces companion to `maxPollWallClock`, so shortening the
    /// ten-second poll interval can never turn the wall-clock bound into a
    /// runaway loop. ~111 hours at the current interval.
    static let maxPollCount = 40_000

    /// Pauses inside the poll loop. Production values; tests shorten them so a
    /// multi-poll run (stats on the 2nd poll, transfers on the 6th) takes
    /// milliseconds instead of a minute. Never changed outside a test.
    nonisolated(unsafe) static var pollIntervalNanos: UInt64 = 10_000_000_000
    /// After a poll request that failed or was refused (busy / 401 / 5xx).
    nonisolated(unsafe) static var pollRetryNanos: UInt64 = 1_000_000_000
    /// After a status answer that carried no job state.
    nonisolated(unsafe) static var pollUnreadableNanos: UInt64 = 10_000_000_000

    /// Consecutive polls that answer neither "running" nor "finished" before
    /// the run is declared interrupted. Six polls is about a minute — long
    /// enough to ride out an RC server restart, short enough that a truly
    /// vanished job frees the sync within one scheduled interval.
    static let maxUnhealthyPollStrikes = 6

    /// Whether an answer from `job/status` still describes a job the RC server
    /// knows about.
    ///
    /// The discriminator is `finished`: a healthy answer always carries it,
    /// and rclone's error shape — `{"error": "job not found", "path":
    /// "job/status", "status": 500}` — never does. Split out so the exact
    /// payloads observed in the wild can be asserted against directly.
    static func jobStatusReportsState(_ json: [String: Any]) -> Bool {
        json["finished"] is Bool
    }

    /// Whether a (possibly non-2xx) `job/status` body is rclone's error shape -
    /// a JSON object with an `error` string and no job state. The poll loop
    /// treats that as the job having vanished rather than as a busy server.
    static func isJobStateErrorAnswer(_ data: Data) -> Bool {
        guard let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              !jobStatusReportsState(json) else { return false }
        return json["error"] is String
    }

    /// Whether a poll loop has run past its bounds and must give up.
    static func pollCeilingReached(elapsed: TimeInterval, pollCount: Int) -> Bool {
        elapsed >= maxPollWallClock || pollCount > maxPollCount
    }

    /// Records how a finished file-change run ended, INCLUDING what it means
    /// for the sync's failure streak.
    ///
    /// The streak rule, stated deliberately because the code used to have no
    /// opinion and a streak therefore outlived its cause: a clean file-change
    /// run clears the streak, exactly as a clean full run does.
    ///
    /// The streak drives two owner-facing claims — "this can't finish" and
    /// "this hasn't backed up in a week". A file-change run that copied files
    /// without error has just disproved both: it reached the destination,
    /// authenticated, and wrote. Leaving a stale `credentials` streak
    /// standing after that is the app telling its owner something it can
    /// already see is untrue. In the log this was found in, a 401 recorded at
    /// 21:11 survived a clean run at 00:49 for exactly this reason.
    ///
    /// A run WITH errors is deliberately left to record nothing here.
    /// `recordRunFailure`'s notification decision is not consulted on this
    /// path: the file-change path has its own throttle
    /// (`fileChangeErrorNotifyInterval`), sized for a watcher that fires
    /// every debounce window, and running both would double up on the
    /// interruption the whole mechanism exists to ration.
    static func applyingFileChangeOutcome(
        to sync: ScheduledSync,
        errors: Int,
        at now: Date = Date()
    ) -> ScheduledSync {
        var updated = sync
        updated.lastRunDate = now
        updated.lastRunStatus = errors > 0 ? .failed : .completed
        if errors == 0 {
            updated.lastRunError = nil
            updated.failureStreak.recordSuccess(at: now)
        }
        return updated
    }

    /// Rewrites a status left saying `.running` by a process that died
    /// mid-run, or nil when the sync needs no repair.
    ///
    /// Returned rather than mutated so the decision can be exercised without
    /// a live manager and its shared, persisted sync list.
    static func reconcilingInterruptedStatus(
        of sync: ScheduledSync,
        now: Date = Date()
    ) -> ScheduledSync? {
        guard sync.lastRunStatus == .running else { return nil }
        var updated = sync
        updated.lastRunStatus = .interrupted
        updated.lastRunDate = sync.lastRunDate ?? now
        updated.lastRunError = ScheduledSync.truncatedRunError(
            String(localized: "This run was interrupted when Enter Space stopped, so its result is unknown. The next scheduled run will start fresh.")
        )
        return updated
    }

    /// What is left of a run's time budget, or nil when it has run out.
    ///
    /// Returned as an optional rather than a clamped number so callers cannot
    /// accidentally treat "no time left" as "a tiny bit of time left" and
    /// issue one more request against it.
    static func remainingBudget(until deadline: Date, now: Date = Date()) -> TimeInterval? {
        let remaining = deadline.timeIntervalSince(now)
        return remaining > 0 ? remaining : nil
    }

    /// Makes the persisted status agree with the in-flight gate.
    ///
    /// `lastRunStatus` used to describe only the last FINISHED run, which
    /// meant a wedged sync could read "Completed" in the UI and in the plist
    /// while a run had been stuck for four hours — two true statements about
    /// different runs, and no way for anyone reading either one to tell.
    /// The gate is authoritative about what is happening now, so the
    /// persisted status follows it.
    ///
    /// Returns the status it overwrote, so a run that turns out never to have
    /// started can put it back verbatim rather than guessing.
    /// What `markRunStarted` displaced, so a run that never began can put it
    /// back verbatim — the status AND the failure reason that went with it.
    struct DisplacedRunState {
        let status: ScheduledSync.SyncStatus?
        let error: String?
    }

    @MainActor
    @discardableResult
    private func markRunStarted(syncId: UUID) -> DisplacedRunState? {
        guard let index = scheduledSyncs.firstIndex(where: { $0.id == syncId }) else { return nil }
        let previous = DisplacedRunState(status: scheduledSyncs[index].lastRunStatus,
                                         error: scheduledSyncs[index].lastRunError)
        // Cleared BEFORE the transition guard: a status already stuck at
        // `.running` (a previous process died mid-run) is exactly the case that
        // most needs the stale reason gone, and returning early skipped it.
        scheduledSyncs[index].lastRunError = nil
        guard previous.status != .running else {
            saveScheduledSyncs()
            return previous
        }
        scheduledSyncs[index].lastRunStatus = .running
        // The previous run's failure is not this run's failure. Left in place it
        // reads as current — a sync re-run by hand kept showing "Sign-in needed"
        // while it was running and succeeding, describing something that had
        // already been fixed. It comes back only if this run fails too, and
        // `clearRunStartedIfIdle` restores it verbatim if this run never starts.
        saveScheduledSyncs()
        return previous
    }

    /// Undoes `markRunStarted` for a run that never actually began — it gave
    /// up waiting for a concurrency slot, or the server wasn't there. Nothing
    /// ran, so nothing should be reported as running, and nothing failed
    /// either: the status reverts to whatever the last real run left behind.
    @MainActor
    private func clearRunStartedIfIdle(syncId: UUID, previous: DisplacedRunState?) {
        guard let index = scheduledSyncs.firstIndex(where: { $0.id == syncId }) else { return }
        guard scheduledSyncs[index].lastRunStatus == .running else { return }
        scheduledSyncs[index].lastRunStatus = previous?.status
        // Nothing ran, so the previous run is still the last thing that
        // happened — its reason goes back with its status.
        scheduledSyncs[index].lastRunError = previous?.error
        saveScheduledSyncs()
    }

    /// Closes out EXECUTION ROWS left mid-run by a process that died.
    ///
    /// `reconcileRunningStatusesAtLaunch` repairs the sync's own
    /// `lastRunStatus`. It does not touch `SyncExecution`, which is a separate
    /// record with its own `status` and `endDate` — and that is what the run
    /// history lists. A row left at `.running` with no `endDate` therefore kept
    /// rendering "Running…" after the process that owned it was gone, on that
    /// launch and every launch after it: a newer run could finish, be cancelled,
    /// and be listed BELOW a corpse still claiming to be in progress.
    ///
    /// Nothing is in flight this early in a launch, so any row still claiming to
    /// run is describing a run that no longer exists. Same verdict and same
    /// wording as the sync-level repair, so the two agree about what happened.
    @MainActor
    func reconcileOrphanedExecutionsAtLaunch(now: Date = Date()) {
        Self.closeOutOrphanedExecutions(storage: .shared, now: now)
    }

    /// The actual work, off the main actor: reads + decrypts + decodes up to 50
    /// execution files, so launch runs it detached (see `loadScheduledSyncs`).
    nonisolated static func closeOutOrphanedExecutions(storage: ExecutionStorage, now: Date) {
        // `startDate <= now`: this runs detached at launch, so a run that
        // legitimately started after `now` must not be mistaken for a corpse.
        let orphans = storage.loadAllExecutions().filter {
            ($0.status == .running || $0.status == .pending) && $0.startDate <= now
        }
        guard !orphans.isEmpty else { return }

        for var execution in orphans {
            execution.status = .interrupted
            execution.endDate = execution.endDate ?? now
            execution.progress = min(execution.progress, 1.0)
            execution.errorMessage = String(localized: "This run was interrupted when Enter Space stopped, so its result is unknown. The next scheduled run will start fresh.")
            storage.saveExecution(execution)
        }
        print("🩹 Closed out \(orphans.count) execution row(s) still marked running from a previous launch")
    }

    /// Rewrites a `.running` status left behind by a process that died mid-run.
    ///
    /// Called once, from `loadScheduledSyncs`. Nothing is in flight this early
    /// in a launch, so any sync claiming to be running is describing a run
    /// that no longer exists. The reaper handles the in-process case; this
    /// handles the case where the process itself was the thing that stopped.
    @MainActor
    func reconcileRunningStatusesAtLaunch(now: Date = Date()) {
        var changed = false
        for index in scheduledSyncs.indices {
            guard !isScheduledSyncInFlight(scheduledSyncs[index].id),
                  let repaired = Self.reconcilingInterruptedStatus(of: scheduledSyncs[index], now: now)
            else { continue }
            scheduledSyncs[index] = repaired
            changed = true
            print("🩹 '\(repaired.name)' was still marked as running from a previous launch — recorded as interrupted")
        }
        if changed { saveScheduledSyncs() }
    }

    /// Why the reaper took a run's gate away.
    enum StaleReason: Equatable, Sendable {
        /// No sign of life for this long. The rule that catches real stalls.
        case silent(TimeInterval)
        /// Still reporting progress, but has now held the gate for longer
        /// than any run is allowed to. The outer bound.
        case heldTooLong(TimeInterval)

        var explanation: String {
            switch self {
            case .silent(let interval):
                return "has shown no sign of life for \(Int(interval / 60))m while holding the in-flight gate"
            case .heldTooLong(let interval):
                return "has held the in-flight gate for \(Int(interval / 3600))h without finishing"
            }
        }
    }

    /// Which in-flight runs are no longer really running, and why. The whole
    /// reaper decision, as a pure function.
    ///
    /// Silence is checked first because it is the rule that fires in
    /// practice; the absolute ceiling exists for the run that keeps
    /// reporting progress it is not making.
    static func staleInFlightRuns(from snapshot: [UUID: InFlightRun], now: Date) -> [(id: UUID, reason: StaleReason)] {
        snapshot.compactMap { id, run in
            let silentFor = now.timeIntervalSince(run.lastProgressAt)
            if silentFor >= staleInFlightSilence {
                return (id, .silent(silentFor))
            }
            let heldFor = now.timeIntervalSince(run.startedAt)
            if heldFor >= staleInFlightCeiling {
                return (id, .heldTooLong(heldFor))
            }
            return nil
        }
    }

    private func pollSyncProgress(jobId: Int, syncName: String, execution: inout SyncExecution, rateLimitAbortStrikes: Int = 0) async throws {
        let pollingBegan = Date()
        let statusUrl = await Rclone.getInstance().getRcUrl().appendingPathComponent("job/status")
        let statsUrl = await Rclone.getInstance().getRcUrl().appendingPathComponent("core/stats")

        // Local set for incremental tracking — avoids thread safety issues with instance properties
        var processedTransferIds = Set<String>()

        var completed = false
        var pollCount = 0
        var lastError: String? = nil
        // Disk-backed encrypted log writer — keeps a small recent tail in
        // memory and appends every entry as an AES-GCM record to a per-
        // execution file. No cap on total entries; long-running syncs
        // (hours, millions of files) are fine.
        let logWriter = SyncLogWriter(
            executionId: execution.id,
            password: Rclone.getInstance().sharedPassword
        )
        defer { Task { await logWriter.close() } }

        // UI update throttling - update UI every 2 polls (6 seconds)
        var pollsSinceLastUIUpdate = 0
        let uiUpdateInterval = 2
        // core/stats is cheap (a handful of counters) — fetch every 2 polls (~20 s).
        let statsInterval = 2
        // core/transferred returns the FULL history for this sync group and grows
        // with every transferred file. Parsing + deduping a million-item JSON
        // response every 20 s is what pushed CPU to 700% and RAM to 14 GB.
        // Fetch it every 6 polls (~60 s) and only when we actually need fresh
        // per-file entries: errors increased, or we don't yet have a full log cap.
        let transferredInterval = 6
        var lastSeenErrorCount = 0
        // Sustained-rate-limit watchdog (pCloud et al). Fed each stats cycle.
        var rateLimitMonitor = RateLimitMonitor()
        // Throughput watchdog — cancels a run that has degraded into crawling.
        var stallMonitor = StallMonitor()
        // Consecutive polls where the RC server answered neither "running" nor
        // "finished". See `maxUnhealthyPollStrikes`.
        var unhealthyPollStrikes = 0

        // Cache the auth header instead of recomputing every poll cycle.
        //
        // `var`, not `let`: the shared password ROLLS (every 24h, and on any
        // repair that calls rollPassword), which rewrites the RC server's
        // htpasswd. A header captured once before the loop then authenticates
        // against a password the server no longer accepts, and EVERY remaining
        // poll of this run comes back 401 — permanently, because nothing
        // recomputed it. See the 401 handling in the poll body.
        let makeAuthHeader: () -> String? = {
            let password = Rclone.getInstance().sharedPassword
            guard !password.isEmpty else { return nil }
            let loginString = "\(defaultUser):\(password)"
            guard let loginData = loginString.data(using: .utf8) else { return nil }
            return "Basic \(loginData.base64EncodedString())"
        }
        var cachedAuthHeader: String? = makeAuthHeader()

        // Pre-encode the job status body once
        let jobStatusBody = try JSONSerialization.data(withJSONObject: ["jobid": jobId] as [String: Any])

        while !completed {
            // Check for cancellation at the start of each poll iteration
            try Task.checkCancellation()

            pollCount += 1
            // Every cycle of this loop is a sign of life, and it is the one
            // that covers the whole transfer. A run polling normally can take
            // as long as it needs; a run that stops polling is what the
            // silence rule is looking for.
            noteScheduledSyncProgress(execution.syncId)

            // HARD CEILING. There used to be none here, on the reasoning that
            // "a sync runs as long as rclone reports it running" — which is
            // only sound while rclone keeps answering. When it stops knowing
            // about the job, "still running" is an assumption, not a report,
            // and the loop has nothing left to end it. That is exactly how the
            // owner's "Home  - Offsite" sync reached poll #47,467 over five and
            // a half days, holding its in-flight flag the whole time and
            // silently swallowing every scheduled trigger behind
            // "already queued or running".
            //
            // A ceiling cannot make a healthy sync fail — 72 hours is well past
            // any run this app has been observed to make — but it guarantees
            // that no future failure mode can wedge a sync forever.
            let elapsedWallClock = Date().timeIntervalSince(pollingBegan)
            if Self.pollCeilingReached(elapsed: elapsedWallClock, pollCount: pollCount) {
                let hours = Int(elapsedWallClock / 3600)
                syncScanLog.error("""
                    ⏱️ [\(LogRedaction.name(syncName), privacy: .public)] job \(LogRedaction.text(jobId), privacy: .public) hit the poll ceiling \
                    after \(LogRedaction.text(hours), privacy: .public)h / \(LogRedaction.text(pollCount), privacy: .public) polls — abandoning the run
                    """)
                print("⏱️ [\(syncName)] Poll ceiling reached (\(hours)h, \(pollCount) polls) — abandoning run")
                await stopRcloneJobGroup(named: syncName)
                throw SyncRunAborted(
                    kind: .interrupted,
                    message: String(localized: "This run was still going after \(hours) hours with no result, so Enter Space stopped waiting on it. The next scheduled run will start fresh.")
                )
            }

            // Poll job status
            var request = URLRequest(url: statusUrl)
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            if let auth = cachedAuthHeader {
                request.setValue(auth, forHTTPHeaderField: "Authorization")
            }
            request.httpBody = jobStatusBody

            // Use pollingSession (15-second timeout) so a CPU-starved rclone RC server
            // doesn't block this loop for 60 seconds per request.
            // If the request fails (timeout / connection refused), skip this poll cycle
            // rather than throwing — the sync may still be running fine.
            let pollData: Data
            let pollResponse: URLResponse
            do {
                let (d, r) = try await pollingSession.data(for: request)
                pollData = d
                pollResponse = r
            } catch {
                if Task.isCancelled { throw CancellationError() }
                print("⚠️ Poll \(pollCount) failed (RC server busy): \(error.localizedDescription) — skipping cycle")
                if DEBUG_MODE {
                    print("🐛 [DEBUG] Poll failure details: \(error)")
                    // Check if RC server is alive at all
                    let alive = await Rclone.getInstance().testRcloneConnectivity()
                    print("🐛 [DEBUG] RC server connectivity after poll failure: \(alive ? "ALIVE" : "DEAD")")
                }
                try await Task.sleep(nanoseconds: Self.pollRetryNanos)
                continue
            }

            // The LOOPBACK control plane refused us — this says nothing about
            // the job.
            //
            // A 401 here is the app failing to authenticate to its OWN
            // in-process RC server, which happens when the shared password
            // rolls mid-run and this loop is still presenting the header it
            // captured at the start. The body that comes back is rclone's
            // auth error, not job JSON, so it used to fall through to the
            // `else` below and count as an "unreadable status" strike. Six of
            // those and the run was declared interrupted AND actively killed
            // via stopRcloneJobGroup — destroying a transfer that was healthy
            // and, in the run this was found in, 815 MB along.
            //
            // Treat it exactly like the transport failure above: rebuild the
            // header from the CURRENT password and retry, without a strike. A
            // status poll we were not allowed to read is not evidence that the
            // job died.
            if let http = pollResponse as? HTTPURLResponse,
               !(200...299).contains(http.statusCode) {
                if http.statusCode == 401 || http.statusCode == 403 {
                    cachedAuthHeader = makeAuthHeader()
                    print("""
                        🔑 Poll \(pollCount) rejected by the loopback RC server (HTTP \
                        \(http.statusCode)) — refreshed credentials and retrying. \
                        The job is untouched.
                        """)
                    try await Task.sleep(nanoseconds: Self.pollRetryNanos)
                    continue
                } else if Self.isJobStateErrorAnswer(pollData) {
                    // rclone answers an unknown job with a non-2xx status AND its
                    // error shape (`{"error": "job not found", "status": 500}`, no
                    // `finished`). That is the vanished-job signal, not a busy
                    // server: fall through so the strike counter below sees it.
                    // Skipping the cycle here meant a forgotten job was retried
                    // until the hours-long poll ceiling.
                    print("⚠️ Poll \(pollCount) got HTTP \(http.statusCode) with an error body from the RC server")
                } else {
                    print("⚠️ Poll \(pollCount) got HTTP \(http.statusCode) from the RC server — skipping cycle")
                    try await Task.sleep(nanoseconds: Self.pollRetryNanos)
                    continue
                }
            }
            let data = pollData

            // Declare transferringFiles outside so it's accessible later
            var transferringFiles: [TransferringFile] = []

            if let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {

                // Does the RC server still know about this job?
                //
                // A healthy job/status answer ALWAYS carries `finished`.
                // rclone's error shape does not: a reaped job, a restarted RC
                // server, or an id that no longer resolves answers
                //
                //   {"error": "job not found", "path": "job/status", "status": 500}
                //
                // with no `finished` field at all. The loop's only exit
                // condition read `json["finished"] as? Bool`, so on that shape
                // it was never evaluated and every branch below carried on as
                // if the run were still going. Worse, the error branch then
                // announced "Cleared error message and set error count to 0 -
                // sync will be marked as successful" and polled again — which
                // is how the log came to hold thousands of identical success
                // claims about a job that had not existed for days.
                //
                // A vanished job is NOT a success. Its outcome is genuinely
                // unknown: rclone may have finished the transfer or died
                // halfway through it, and nothing reachable from here can tell
                // the difference. So it is recorded as an ABORTED run and
                // retried on the next schedule. rclone syncs are idempotent —
                // repeating a run that had in fact finished costs one
                // comparison pass, while believing a phantom success costs the
                // backup itself.
                guard Self.jobStatusReportsState(json) else {
                    unhealthyPollStrikes += 1
                    let reason = (json["error"] as? String) ?? "no job state in response"
                    if unhealthyPollStrikes == 1 {
                        print("⚠️ [\(syncName)] job \(jobId) stopped reporting state (\(reason)) — retrying up to \(Self.maxUnhealthyPollStrikes) times")
                    }
                    if unhealthyPollStrikes >= Self.maxUnhealthyPollStrikes {
                        syncScanLog.error("""
                            🧟 [\(LogRedaction.name(syncName), privacy: .public)] job \(LogRedaction.text(jobId), privacy: .public) vanished from the RC \
                            server (\(LogRedaction.text(reason), privacy: .public)) — treating the run as interrupted
                            """)
                        print("🧟 [\(syncName)] job \(jobId) vanished (\(reason)) — treating run as interrupted")
                        await stopRcloneJobGroup(named: syncName)
                        throw SyncRunAborted(
                            kind: .interrupted,
                            message: String(localized: "The transfer stopped reporting progress before it finished, so its result is unknown. The next scheduled run will repeat it.")
                        )
                    }
                    try await Task.sleep(nanoseconds: Self.pollUnreadableNanos)
                    continue
                }
                unhealthyPollStrikes = 0

                // Log the job status for debugging (only every 5th poll to avoid spam)
                if pollCount % 5 == 0 || pollCount == 1 {
                    print("📊 Job \(jobId) status (poll #\(pollCount)): \(json)")
                }

                // Debug: Check what fields are available
                if pollCount <= 3 {
                    print("📊 Available fields in response: \(json.keys.sorted())")
                    if let output = json["output"] {
                        print("📊 Output field type: \(type(of: output))")
                        if let outputDict = output as? [String: Any] {
                            print("📊 Output keys: \(outputDict.keys.sorted())")
                        }
                    }
                }

                // In DEBUG_MODE, log EVERY poll response and key fields for stall diagnosis
                if DEBUG_MODE {
                    let finished = json["finished"] as? Bool ?? false
                    let success = json["success"] as? Bool
                    let error = json["error"] as? String
                    let duration = json["duration"] as? Double
                    let group = json["group"] as? String
                    print("🐛 [DEBUG] Poll #\(pollCount) | jobId=\(jobId) | finished=\(finished) | success=\(String(describing: success)) | error=\(error ?? "nil") | duration=\(String(describing: duration)) | group=\(group ?? "nil")")

                    // Log full output stats on every poll
                    if let output = json["output"] as? [String: Any] {
                        let bytes = output["bytes"] as? Int64 ?? 0
                        let totalBytes = output["totalBytes"] as? Int64 ?? 0
                        let transfers = output["transfers"] as? Int ?? 0
                        let totalTransfers = output["totalTransfers"] as? Int ?? 0
                        let checks = output["checks"] as? Int ?? 0
                        let errors = output["errors"] as? Int ?? 0
                        let lastErr = output["lastError"] as? String ?? "nil"
                        let elapsedTime = output["elapsedTime"] as? Double ?? 0
                        let speed = output["speed"] as? Double ?? 0
                        let transferring = output["transferring"] as? [[String: Any]]
                        let transferringCount = transferring?.count ?? 0
                        print("🐛 [DEBUG] Poll #\(pollCount) output: bytes=\(bytes)/\(totalBytes) transfers=\(transfers)/\(totalTransfers) checks=\(checks) errors=\(errors) speed=\(speed) elapsed=\(elapsedTime) transferring=\(transferringCount) lastError=\(lastErr)")

                        // Log individual transferring files
                        if let files = transferring, !files.isEmpty {
                            for (i, file) in files.prefix(5).enumerated() {
                                let name = file["name"] as? String ?? "?"
                                let size = file["size"] as? Int64 ?? 0
                                let percentage = file["percentage"] as? Int ?? 0
                                print("🐛 [DEBUG]   transferring[\(i)]: \(name) \(size)B \(percentage)%")
                            }
                        }
                    } else {
                        print("🐛 [DEBUG] Poll #\(pollCount) — no output field in response")
                    }
                }

                // Extract transferring files from output field
                if let output = json["output"] as? [String: Any] {
                    // Parse transferring files
                    if let transferring = output["transferring"] as? [[String: Any]] {
                        for file in transferring {
                            if let name = file["name"] as? String,
                               let size = file["size"] as? Int64,
                               let srcFs = file["srcFs"] as? String,
                               let dstFs = file["dstFs"] as? String {
                                transferringFiles.append(TransferringFile(
                                    name: name,
                                    size: size,
                                    srcFs: srcFs,
                                    dstFs: dstFs
                                ))
                            }
                        }
                    }
                }

                // NOTE: Log entries are now created in updateExecutionStats() using core/stats data
                // We only extract transferringFiles here from job/status

                // Handle output-specific error tracking
                if let output = json["output"] as? [String: Any] {

                    // Track lastError changes
                    if let currentError = output["lastError"] as? String, !currentError.isEmpty {
                        let isAppleDoubleError = currentError.contains("/._")

                        if lastError != currentError {
                            lastError = currentError

                            if !isAppleDoubleError {
                                if execution.errorMessage == nil || execution.errorMessage!.isEmpty {
                                    execution.errorMessage = currentError
                                } else if (execution.errorMessage!.count) < maxErrorMessageChars,
                                          !execution.errorMessage!.contains(currentError) {
                                    execution.errorMessage! += "\n\n" + currentError
                                }
                            } else {
                                print("ℹ️ Ignoring AppleDouble error in lastError: \(currentError)")
                            }
                        }
                    }

                    // Check if output contains error information
                    if let outputError = output["error"] as? String, !outputError.isEmpty {
                        let isAppleDoubleError = outputError.contains("/._")

                        if !isAppleDoubleError {
                            if execution.errorMessage == nil || execution.errorMessage!.isEmpty {
                                execution.errorMessage = outputError
                            } else if (execution.errorMessage!.count) < maxErrorMessageChars,
                                      !execution.errorMessage!.contains(outputError) {
                                execution.errorMessage! += "\n\n" + outputError
                            }
                        } else {
                            print("ℹ️ Ignoring AppleDouble error in output error: \(outputError)")
                        }
                    }
                }

                // Check for errors in the job status (only if error is non-empty)
                if let error = json["error"] as? String, !error.isEmpty {
                    print("⚠️ Job reports error: \(error)")

                    // Fetch detailed errors to determine if they're real or just AppleDouble
                    let (detailedErrors, appleDoubleCount) = await fetchDetailedErrors(syncName: syncName)

                    // Adjust error count by subtracting ._ file errors if we have a count
                    if let currentErrors = execution.errors {
                        let adjustedCount = max(0, currentErrors - appleDoubleCount)
                        execution.errors = adjustedCount
                        if !execution.errorListSeen { execution.skipped = appleDoubleCount > 0 ? appleDoubleCount : nil }
                        print("📋 Adjusted error count: \(currentErrors) - \(appleDoubleCount) AppleDouble = \(adjustedCount)")
                    }

                    // Forgive the error ONLY when there was something
                    // forgivable to find. `detailedErrors == nil` alone also
                    // covers the opposite case — a job-level error that never
                    // reached a single file — and reading that as "nothing
                    // really went wrong" is how a run whose job had ceased to
                    // exist kept announcing itself as a success.
                    if detailedErrors == nil && appleDoubleCount > 0 {
                        print("✅ Job error was only AppleDouble (._) errors (\(appleDoubleCount)) - ignoring")
                        execution.errors = 0
                        execution.errorMessage = nil
                    } else if detailedErrors == nil {
                        // A job-level error with no per-file errors behind it.
                        // Keep the text and let the `finished` branch decide
                        // the outcome; do NOT claim victory on a run whose
                        // result is not in yet.
                        print("⚠️ Job-level error with no per-file detail - recording it: \(error)")
                        if execution.errorMessage == nil || execution.errorMessage!.isEmpty {
                            execution.errorMessage = error
                        }
                    } else {
                        // Real errors exist - throw the error
                        print("❌ Real errors detected (error count: \(execution.errors ?? 0)) - marking sync as failed")
                        throw NSError(
                            domain: "ScheduledSyncManager",
                            code: -1,
                            userInfo: [NSLocalizedDescriptionKey: "Sync job error: \(error)"]
                        )
                    }
                }

                if let finished = json["finished"] as? Bool {
                    completed = finished

                    // Stats are otherwise read on every 2nd poll and never on the one
                    // that sees the job finish, so a run that completed inside its first
                    // poll or two (a small incremental sync - the common case) settled
                    // with zero files, zero bytes and no deletes, and the "something
                    // changed" notification that refreshes Photos / Theater never fired.
                    //
                    // Only for a job that did not report failure: for a failed one the
                    // fork's error list (read here) would reach the verdict below before
                    // the per-file fallback does, and a source that simply does not exist
                    // ("directory not found") would be sorted as a skipped item and the
                    // run recorded as completed.
                    if finished, json["success"] as? Bool ?? true {
                        await updateExecutionStats(statsUrl: statsUrl, syncName: syncName, execution: &execution, pollCount: pollCount, cachedAuthHeader: cachedAuthHeader, rateLimitMonitor: &rateLimitMonitor)
                    }

                    if DEBUG_MODE && finished {
                        print("🐛 [DEBUG] *** SYNC JOB FINISHED *** jobId=\(jobId) poll=#\(pollCount)")
                        print("🐛 [DEBUG] Final job/status response: \(json)")
                        // Also query job/list to see if any other jobs exist
                        let jobListUrl = await Rclone.getInstance().getRcUrl().appendingPathComponent("job/list")
                        var jlReq = URLRequest(url: jobListUrl)
                        jlReq.httpMethod = "POST"
                        jlReq.setValue("application/json", forHTTPHeaderField: "Content-Type")
                        let jlPw = Rclone.getInstance().sharedPassword
                        if !jlPw.isEmpty {
                            let jlLogin = "\(defaultUser):\(jlPw)"
                            if let jlData = jlLogin.data(using: .utf8) {
                                jlReq.setValue("Basic \(jlData.base64EncodedString())", forHTTPHeaderField: "Authorization")
                            }
                        }
                        jlReq.httpBody = try? JSONSerialization.data(withJSONObject: [:] as [String: Any])
                        if let (jlData, _) = try? await pollingSession.data(for: jlReq),
                           let jlStr = String(data: jlData, encoding: .utf8) {
                            print("🐛 [DEBUG] job/list at completion: \(jlStr)")
                        }
                        // Also dump final core/stats for this group
                        var stReq = URLRequest(url: statsUrl)
                        stReq.httpMethod = "POST"
                        stReq.setValue("application/json", forHTTPHeaderField: "Content-Type")
                        if !jlPw.isEmpty {
                            let stLogin = "\(defaultUser):\(jlPw)"
                            if let stData = stLogin.data(using: .utf8) {
                                stReq.setValue("Basic \(stData.base64EncodedString())", forHTTPHeaderField: "Authorization")
                            }
                        }
                        stReq.httpBody = try? JSONSerialization.data(withJSONObject: ["group": syncName])
                        if let (stData, _) = try? await pollingSession.data(for: stReq),
                           let stStr = String(data: stData, encoding: .utf8) {
                            print("🐛 [DEBUG] Final core/stats for group '\(syncName)': \(stStr)")
                        }
                    }

                    // Check for success flag
                    if finished {
                        if let success = json["success"] as? Bool, !success {
                            // Job finished but not successfully
                            let summaryError = (json["error"] as? String) ?? "Unknown error"
                            print("⚠️ Job marked unsuccessful: \(summaryError)")

                            if execution.errorListSeen {
                                // Exact verdict from the fork's error list (updateExecutionStats
                                // sorted it as it grew): refusals alone never fail a run that read
                                // anything; a run that read NOTHING and was refused is the one case
                                // where "no access" is the whole story — and the one the owner can
                                // act on. Real errors fail the run exactly as before.
                                let real = execution.errors ?? 0
                                let denied = execution.accessDenied ?? 0
                                let readSomething = (execution.checks ?? 0) + execution.filesTransferred > 0
                                if real > 0 {
                                    print("❌ \(real) real error(s) in the run's error list — marking sync as failed")
                                    throw NSError(domain: "ScheduledSyncManager", code: -1,
                                                  userInfo: [NSLocalizedDescriptionKey: execution.errorMessage ?? summaryError])
                                } else if denied > 0, !readSomething {
                                    let note = String(localized: "Enter Space couldn’t read anything under this sync’s source — every attempt was refused with “operation not permitted”. Grant Enter Space access to the folder in System Settings › Privacy & Security, or point the sync at a folder it may read.")
                                    execution.errorMessage = note + "\n\n" + (execution.accessNote ?? summaryError)
                                    execution.errors = denied
                                    print("❌ Nothing readable: every operation was refused — marking sync as failed")
                                    throw NSError(domain: "ScheduledSyncManager", code: -1,
                                                  userInfo: [NSLocalizedDescriptionKey: execution.errorMessage!])
                                } else {
                                    print("✅ Job failure was only refusals (\(denied)) and skipped items (\(execution.skipped ?? 0)) — warnings, not a failed run")
                                    execution.errorMessage = nil
                                }
                            } else {
                                // Fetch detailed errors to determine if they're real or just AppleDouble
                                let (detailedErrors, appleDoubleCount) = await fetchDetailedErrors(syncName: syncName)

                                // Adjust error count by subtracting ._ file errors if we have a count
                                if let currentErrors = execution.errors {
                                    let adjustedCount = max(0, currentErrors - appleDoubleCount)
                                    execution.errors = adjustedCount
                                    if !execution.errorListSeen { execution.skipped = appleDoubleCount > 0 ? appleDoubleCount : nil }
                                    print("📋 Adjusted error count: \(currentErrors) - \(appleDoubleCount) AppleDouble = \(adjustedCount)")
                                }

                                // Forgive the job failure ONLY when there was something
                                // forgivable to find — i.e. rclone reported per-file
                                // errors and every one of them was an AppleDouble (._)
                                // file.
                                //
                                // The old condition was `detailedErrors == nil` alone,
                                // which also swallowed the opposite case: a JOB-LEVEL
                                // failure. When rclone can't even construct the
                                // destination Fs ("failed to make remote ... stat
                                // failed: connection lost") it never reaches a single
                                // file, so there are no per-file errors to fetch — and
                                // "no per-file errors" was read as "nothing really went
                                // wrong". The result was a backup that transferred
                                // nothing, wrote nothing to the destination, and
                                // reported Completed with a green check. Verified
                                // against rclone directly: job/status returned
                                // success:false with that exact error while the app
                                // recorded errors=0 and lastRunStatus=Completed.
                                //
                                // A failure with nothing transferred and nothing to
                                // forgive is the most serious kind, not the least.
                                if detailedErrors == nil && appleDoubleCount > 0 {
                                    print("✅ Job failure was only AppleDouble (._) errors (\(appleDoubleCount)) - considering sync successful")
                                    execution.errors = 0
                                    execution.errorMessage = nil
                                } else if detailedErrors == nil,
                                          let explanation = Self.grewDuringCopyExplanation(errorText: summaryError) {
                                    // The job's only complaint is a file that grew while it
                                    // was being read (see sourceGrewDuringCopy). Every other
                                    // file finished; this one gets the newer length next run.
                                    // Same treatment as the AppleDouble case above: not a
                                    // failure, and no red text. The grey "skipped" count is
                                    // where it shows, and the log keeps the specifics.
                                    print("✅ Job failure was one file growing mid-copy — recording as skipped, not failed: \(explanation)")
                                    execution.errors = 0
                                    execution.errorMessage = nil
                                    execution.skipped = (execution.skipped ?? 0) + 1
                                } else if detailedErrors == nil {
                                    // Job-level failure: rclone failed before touching files.
                                    execution.errorMessage = summaryError
                                    execution.errors = max(execution.errors ?? 0, 1)
                                    syncScanLog.error("""
                                        ❌ [\(LogRedaction.name(syncName), privacy: .public)] job \(LogRedaction.text(jobId), privacy: .public) FAILED before \
                                        transferring anything: \(LogRedaction.text(summaryError), privacy: .public)
                                        """)
                                    print("❌ Job-level failure with no per-file errors - marking sync as failed: \(summaryError)")
                                    throw NSError(
                                        domain: "ScheduledSyncManager",
                                        code: -1,
                                        userInfo: [NSLocalizedDescriptionKey: summaryError]
                                    )
                                } else {
                                    // Real errors occurred (not just ._ files)
                                    execution.errorMessage = "Summary: \(summaryError)\n\nDetailed Errors:\n\(detailedErrors ?? "")"
                                    if appleDoubleCount > 0 {
                                        execution.errorMessage! += "\n\n(\(appleDoubleCount) AppleDouble (._ file) errors ignored)"
                                    }
                                    print("❌ Real errors present - marking sync as failed")
                                    throw NSError(
                                        domain: "ScheduledSyncManager",
                                        code: -1,
                                        userInfo: [NSLocalizedDescriptionKey: execution.errorMessage!]
                                    )
                                }
                            }
                        }
                        if json["success"] as? Bool ?? true {
                            print("✅ Sync job \(jobId) completed successfully")
                        }
                    }

                    // Update progress if available
                    if let progress = json["progress"] as? [String: Any] {
                        if let bytes = progress["bytes"] as? Int64 {
                            execution.bytesTransferred = bytes
                        }
                        if let totalBytes = progress["totalBytes"] as? Int64 {
                            execution.totalBytes = totalBytes
                            if totalBytes > 0 {
                                execution.progress = Double(execution.bytesTransferred) / Double(totalBytes)
                            }
                        }
                    }

                    // Log progress periodically
                    if pollCount % 10 == 0 {
                        print("📊 Sync progress: \(Int(execution.progress * 100))% - \(execution.bytesTransferred) / \(execution.totalBytes) bytes")
                    }
                }
            } else {
                // An unreadable answer is the same class of problem as a
                // vanished job: the loop has no state to act on. Count it
                // toward the same ceiling rather than spinning on it forever.
                unhealthyPollStrikes += 1
                if unhealthyPollStrikes == 1 {
                    print("⚠️ Failed to parse job status response — retrying up to \(Self.maxUnhealthyPollStrikes) times")
                }
                if unhealthyPollStrikes >= Self.maxUnhealthyPollStrikes {
                    print("🧟 [\(syncName)] job \(jobId) status unreadable \(unhealthyPollStrikes) polls running — treating run as interrupted")
                    await stopRcloneJobGroup(named: syncName)
                    throw SyncRunAborted(
                        kind: .interrupted,
                        message: String(localized: "The transfer stopped reporting progress before it finished, so its result is unknown. The next scheduled run will repeat it.")
                    )
                }
            }

            // Fetch detailed stats and transferred files less frequently than job/status
            // to reduce energy impact — these are the most expensive poll operations
            if !completed {
                if pollCount % statsInterval == 0 {
                    await updateExecutionStats(statsUrl: statsUrl, syncName: syncName, execution: &execution, pollCount: pollCount, cachedAuthHeader: cachedAuthHeader, rateLimitMonitor: &rateLimitMonitor)

                    // Abort a sync that's been continuously rate-limited: stop the
                    // rclone job group and fail with a clear message rather than
                    // hammering a backend that's hard-limiting us forever.
                    if rateLimitAbortStrikes > 0, rateLimitMonitor.strikes >= rateLimitAbortStrikes {
                        print("🛑 [\(syncName)] Rate-limit abort: \(rateLimitMonitor.strikes) sustained rate-limited cycles ≥ threshold \(rateLimitAbortStrikes)")
                        await stopRcloneJobGroup(named: syncName)
                        throw SyncRunAborted(
                            kind: .rateLimited,
                            message: String(localized: "The destination kept refusing transfers because of its rate limit, so this run was stopped. Enter Space will wait before trying again.")
                        )
                    }

                    // Throughput watchdog. A destination that has slowed to a
                    // few bytes a second is not going to finish, and letting
                    // the run grind on holds the sync's slot, keeps the disk
                    // and the radio awake, and produces no backup at the end
                    // of it. Stop it, call it rate limited (its own outcome,
                    // not a failure), and back off before the next attempt.
                    //
                    // Uses bytes measured across a whole ten-minute window
                    // rather than rclone's smoothed `speed`, so a bursty
                    // backend averages out instead of tripping on one quiet
                    // sample. See `StallMonitor` for why each threshold is
                    // what it is.
                    if stallMonitor.observe(
                        bytes: execution.bytesTransferred,
                        totalBytes: execution.totalBytes,
                        checks: execution.checks ?? 0,
                        elapsed: Date().timeIntervalSince(pollingBegan)
                    ) {
                        let remaining = max(0, execution.totalBytes - execution.bytesTransferred)
                        syncScanLog.error("""
                            🐌 [\(LogRedaction.name(syncName), privacy: .public)] stalled below \
                            \(LogRedaction.text(StallMonitor.throughputFloor), privacy: .public) B/s for \
                            \(LogRedaction.text(Int(StallMonitor.observationWindow / 60)), privacy: .public) min with \
                            \(LogRedaction.text(remaining), privacy: .public) bytes outstanding — stopping as rate limited
                            """)
                        print("🐌 [\(syncName)] Stalled transfer — stopping run as rate limited (\(remaining) bytes outstanding)")
                        await stopRcloneJobGroup(named: syncName)
                        throw SyncRunAborted(
                            kind: .rateLimited,
                            message: String(localized: "This run was moving almost no data, so Enter Space stopped it instead of letting it crawl. The destination is most likely throttling. Enter Space will wait before trying again.")
                        )
                    }

                    // core/transferred is expensive (full history parse + dedup).
                    // Fetch it only on a slower cadence OR when new errors appear
                    // (so error detail is captured promptly), OR on the very first
                    // stats-capable poll to populate the UI.
                    let currentErrorCount = execution.errors ?? 0
                    let errorsIncreased = currentErrorCount > lastSeenErrorCount
                    let shouldFetchTransferred =
                        pollCount == statsInterval ||
                        pollCount % transferredInterval == 0 ||
                        errorsIncreased
                    if shouldFetchTransferred {
                        await fetchCompletedTransfers(syncName: syncName, execution: &execution, pollCount: pollCount, transferringFiles: transferringFiles, processedTransferIds: &processedTransferIds, logWriter: logWriter)
                        lastSeenErrorCount = currentErrorCount
                    }
                }

                // Update UI with latest stats on main thread (throttled to reduce contention)
                pollsSinceLastUIUpdate += 1
                if pollsSinceLastUIUpdate >= uiUpdateInterval {
                    pollsSinceLastUIUpdate = 0
                    let updatedExecution = execution  // Capture value to avoid inout warning
                    await MainActor.run { [updatedExecution] in
                        if let index = activeExecutions.firstIndex(where: { $0.id == updatedExecution.id }) {
                            activeExecutions[index] = updatedExecution
                        }
                    }
                }
            }

            if !completed {
                try await Task.sleep(nanoseconds: Self.pollIntervalNanos) // 10 seconds between polls
            }
        }

        // Always update UI one final time when sync completes (even if last polls were throttled)
        let finalExecution = execution
        await MainActor.run { [finalExecution] in
            if let index = activeExecutions.firstIndex(where: { $0.id == finalExecution.id }) {
                activeExecutions[index] = finalExecution
            }
        }
    }

    // MARK: - iCloud Materialize & Evict Sync

    /// Performs a file-by-file sync for iCloud Drive sources that don't fit on device.
    /// Downloads files from iCloud one at a time, uploads to remote, then evicts to free space.
    private func performMaterializeSync(sync: ScheduledSync, execution: inout SyncExecution) async throws {
        print("☁️ Starting iCloud Materialize Sync: \(sync.name)")

        // Ensure rclone server is running
        let serverReady = await Rclone.getInstance().ensureServerRunning()
        guard serverReady else {
            throw NSError(domain: "ScheduledSyncManager", code: -1,
                          userInfo: [NSLocalizedDescriptionKey: "Rclone server is not running."])
        }

        try Task.checkCancellation()

        // Resolve source bookmark for security-scoped access
        var sourceURL: URL?
        var didStartAccess = false

        if let bookmarkData = sync.sourceBookmarkData {
            var isStale = false
            #if os(macOS)
            let isExternal = sync.sourcePath.hasPrefix("/Volumes/")
            let resolveOptions: URL.BookmarkResolutionOptions = isExternal ? [] : .withSecurityScope
            sourceURL = try URL(resolvingBookmarkData: bookmarkData, options: resolveOptions, bookmarkDataIsStale: &isStale)
            #else
            let iosSecurityScopeOption = URL.BookmarkResolutionOptions(rawValue: 1 << 10)
            sourceURL = try URL(resolvingBookmarkData: bookmarkData, options: [iosSecurityScopeOption], bookmarkDataIsStale: &isStale)
            #endif

            if let url = sourceURL {
                didStartAccess = url.startAccessingSecurityScopedResource()
                #if os(iOS)
                if !didStartAccess && FileManager.default.isReadableFile(atPath: url.path) {
                    didStartAccess = true
                }
                #endif

                if !didStartAccess {
                    throw NSError(domain: "ScheduledSyncManager", code: -1,
                                  userInfo: [NSLocalizedDescriptionKey: "Failed to access iCloud source: \(sync.sourcePath). Please reselect the folder."])
                }
            }
        }

        let resolvedSourceURL = sourceURL ?? URL(fileURLWithPath: sync.sourcePath)

        defer {
            if didStartAccess, let url = sourceURL {
                url.stopAccessingSecurityScopedResource()
            }
        }

        guard let destRemote = sync.destinationRemote else {
            throw NSError(domain: "ScheduledSyncManager", code: -1,
                          userInfo: [NSLocalizedDescriptionKey: "iCloud Materialize mode requires a remote destination."])
        }

        let materializer = ICloudMaterializer()
        try await materializer.performMaterializeSync(
            sourceURL: resolvedSourceURL,
            destinationRemote: destRemote,
            destinationPath: sync.destinationPath,
            syncType: sync.syncType,
            syncName: sync.name,
            execution: &execution,
            progressCallback: { [self] progress in
                // Update active execution on main thread
                Task { @MainActor [weak self] in
                    guard let self = self else { return }
                    if let index = self.activeExecutions.firstIndex(where: { $0.syncId == sync.id }) {
                        self.activeExecutions[index].bytesTransferred = progress.bytesTransferred
                        self.activeExecutions[index].totalBytes = progress.totalBytes
                        self.activeExecutions[index].filesTransferred = progress.processedFiles
                        self.activeExecutions[index].totalFiles = progress.totalFiles
                        if progress.totalBytes > 0 {
                            self.activeExecutions[index].progress = Double(progress.bytesTransferred) / Double(progress.totalBytes)
                        }
                        // Note: @Published activeExecutions already triggers SwiftUI updates.
                        // No need for NotificationCenter post here — it was causing per-file
                        // notification cascades that hammered CPU during materialize syncs.
                    }
                }
            }
        )

        print("✅ iCloud Materialize Sync complete: \(sync.name)")
    }

    // MARK: - Photos Backup Execution

    private func performPhotosBackup(sync: ScheduledSync, execution: inout SyncExecution,
                                      onlyLocalIdentifiers: Set<String>? = nil) async throws {
        print("📸 Starting Photos Backup: \(sync.name)")

        // Check Photos authorization
        let photosManager = await PhotosBackupManager.shared
        var status = await photosManager.authorizationStatus

        if status != .authorized && status != .limited {
            // Try to request authorization
            status = await photosManager.requestAuthorization()
        }

        guard status == .authorized || status == .limited else {
            throw PhotosBackupError.notAuthorized
        }

        // Determine if this is a remote or local destination
        let isRemoteDestination = sync.destinationRemote != nil

        // For local destination, resolve the URL
        var destinationURL: URL? = nil
        var didStartDestAccess = false

        if !isRemoteDestination {
            // Local destination - resolve from bookmark if available
            if let bookmarkData = sync.destinationBookmarkData {
                var isStale = false
                destinationURL = try URL(resolvingBookmarkData: bookmarkData, bookmarkDataIsStale: &isStale)
                if destinationURL?.startAccessingSecurityScopedResource() == true {
                    didStartDestAccess = true
                    print("🔐 Started accessing destination security-scoped resource")
                }
            } else {
                destinationURL = URL(fileURLWithPath: sync.destinationPath)
            }
        }

        defer {
            if didStartDestAccess, let url = destinationURL {
                url.stopAccessingSecurityScopedResource()
                print("🔐 Stopped accessing destination security-scoped resource")
            }
        }

        // Set up total files count from Photos library
        execution.totalFiles = await photosManager.totalCount
        execution.status = .running

        // Execute the photos backup with progress callback
        let executionId = execution.id
        let forceBackup = sync.photosForceBackup
        var lastLogEntryCount = 0
        // Disk-backed encrypted log writer — full per-file history goes to
        // an AES-GCM file so the in-memory tail stays small even for
        // millions-of-photos backups.
        let logWriter = SyncLogWriter(
            executionId: execution.id,
            password: Rclone.getInstance().sharedPassword
        )
        defer { Task { await logWriter.close() } }
        let result = try await photosManager.executePhotosBackup(
            sync: sync,
            destinationURL: destinationURL,
            destinationRemote: sync.destinationRemote,
            destinationPath: sync.destinationPath,
            forceBackup: forceBackup,
            onlyLocalIdentifiers: onlyLocalIdentifiers,
            logWriter: logWriter
        ) { [weak self] progressResult in
            Task { @MainActor in
                guard let self = self else { return }
                if let index = self.activeExecutions.firstIndex(where: { $0.id == executionId }) {
                    self.activeExecutions[index].bytesTransferred = progressResult.bytesTransferred
                    self.activeExecutions[index].totalBytes = progressResult.totalBytes
                    self.activeExecutions[index].filesTransferred = progressResult.exported
                    self.activeExecutions[index].checks = progressResult.checked
                    self.activeExecutions[index].errors = progressResult.errors
                    if progressResult.totalBytes > 0 {
                        self.activeExecutions[index].progress = Double(progressResult.bytesTransferred) / Double(progressResult.totalBytes)
                    }
                    if let errorMsg = progressResult.errorMessage {
                        self.activeExecutions[index].errorMessage = errorMsg
                    }
                    // Only copy log entries when they actually changed to avoid
                    // expensive SwiftUI diffs on every progress tick
                    if progressResult.logEntries.count != lastLogEntryCount {
                        lastLogEntryCount = progressResult.logEntries.count
                        self.activeExecutions[index].logEntries = progressResult.logEntries
                    }
                }
            }
        }

        // Update execution with final results
        execution.bytesTransferred = result.bytesTransferred
        execution.totalBytes = result.totalBytes
        execution.filesTransferred = result.exported
        execution.totalFiles = result.exported + result.skipped
        execution.checks = result.checked
        execution.errors = result.errors
        execution.logEntries = result.logEntries
        execution.progress = 1.0
        if let errorMsg = result.errorMessage {
            execution.errorMessage = errorMsg
        }

        if isRemoteDestination {
            print("📸 Photos Backup to remote completed: \(result.exported) uploaded, \(result.skipped) skipped, \(result.errors) errors")
        } else {
            print("📸 Photos Backup to local folder completed: \(result.exported) exported, \(result.skipped) skipped, \(result.errors) errors")
        }

        print("✅ Photos Backup completed: \(sync.name)")
    }

    // MARK: - Trigger Monitoring

    @MainActor
    private func setupTriggerMonitoring() {
        // MUST come first: `setupTimeIntervalMonitoring` decides whether each
        // sync has ever run by consulting `getLastTriggerTime`, and an empty map
        // means "never run" for all of them. Restoring the persisted timestamps
        // before that loop is what keeps a cold launch from stampeding.
        loadPersistedTriggerTimes()
        setupTimeIntervalMonitoring()
        setupVolumeMountMonitoring()
        registerBackgroundTasks()
        #if os(macOS)
        setupFileChangeMonitoring()
        #endif
    }

    @MainActor
    private func updateTriggerMonitoring() {
        // Re-evaluate monitoring based on active syncs
        setupTimeIntervalMonitoring()
        #if os(macOS)
        setupFileChangeMonitoring()
        #endif
    }

    private func registerBackgroundTasks() {
        #if os(iOS)
        // Register background task for time-based syncs
        // This will be called from the app delegate
        print("📋 Background tasks registration should be done in AppDelegate")
        #endif
    }

    @MainActor
    private func setupTimeIntervalMonitoring() {
        #if os(macOS)
        // Cancel all existing timers
        for timer in timeIntervalTimers.values {
            timer.invalidate()
        }
        timeIntervalTimers.removeAll()

        // Set up timers for each time interval trigger
        for sync in scheduledSyncs where sync.isEnabled {
            for trigger in sync.triggers {
                if case .timeInterval(let hours, let minutes, _) = trigger {
                    let interval = TimeInterval(hours * 3600 + minutes * 60)

                    // Create a timer that fires at the specified interval
                    let timer = Timer.scheduledTimer(withTimeInterval: interval, repeats: true) { [weak self] _ in
                        Task { [weak self] in
                            guard let self = self else { return }

                            // Check if not already running
                            let isRunning = await MainActor.run {
                                self.activeExecutions.contains(where: { $0.syncId == sync.id })
                            }
                            if !isRunning {
                                print("⏰ Time interval trigger fired for sync: \(sync.name)")
                                await self.executeSync(sync, triggeredBy: trigger)
                            }
                        }
                    }

                    // Store the timer
                    timeIntervalTimers[sync.id] = timer

                    // Fire immediately if this is the first setup or enough time has passed
                    if let lastTriggerTime = getLastTriggerTime(for: sync.id) {
                        let timeSinceLastTrigger = Date().timeIntervalSince(lastTriggerTime)
                        if timeSinceLastTrigger >= interval {
                            // Enough time has passed, trigger immediately
                            Task {
                                let isRunning = await MainActor.run {
                                    self.activeExecutions.contains(where: { $0.syncId == sync.id })
                                }
                                if !isRunning {
                                    print("⏰ Time interval trigger fired immediately for sync: \(sync.name)")
                                    await self.executeSync(sync, triggeredBy: trigger)
                                }
                            }
                        }
                    } else {
                        // Never seen on this device — DEFER, do not run now.
                        //
                        // This branch used to `executeSync` immediately. Because
                        // `_lastTriggerTimes` was in-memory only it was reached
                        // for EVERY enabled sync on EVERY cold launch, so simply
                        // launching the app kicked off a full sync pass against
                        // every remote the user owns, with no user action and no
                        // way to tell it apart from a genuine first run.
                        //
                        // Trigger times are persisted now, so reaching this
                        // branch means a genuinely new schedule (fresh install,
                        // or a sync the user just created). Stamp "now" and let
                        // the normal interval carry it: the first run happens one
                        // interval from now instead of instantly. The cost is a
                        // single deferred sync; the cost of the old behaviour was
                        // a stampede across every remote at once.
                        print("⏰ First sight of sync '\(sync.name)' — deferring first run by one interval")
                        self.deferFirstRun(for: sync.id)
                    }

                    print("⏰ Set up time interval monitoring for sync: \(sync.name) (every \(hours)h \(minutes)m)")
                }
            }
        }
        #endif
    }

    @MainActor
    private func setupVolumeMountMonitoring() {
        #if os(macOS)
        // Set up volume mount notification observer
        NSWorkspace.shared.notificationCenter.removeObserver(self, name: NSWorkspace.didMountNotification, object: nil)
        NSWorkspace.shared.notificationCenter.addObserver(
            self,
            selector: #selector(volumeDidMount(_:)),
            name: NSWorkspace.didMountNotification,
            object: nil
        )
        print("📀 Set up volume mount monitoring")
        #endif
    }

    #if os(macOS)
    @objc private func volumeDidMount(_ notification: Notification) {
        guard let volumeURL = notification.userInfo?[NSWorkspace.volumeURLUserInfoKey] as? URL else {
            return
        }

        let volumePath = volumeURL.path
        print("📀 Volume mounted: \(volumePath)")

        // Check all syncs that have volumeMount trigger and collect them
        Task { @MainActor in
            var syncsToRun: [ScheduledSync] = []

            for sync in scheduledSyncs where sync.isEnabled {
                // Check if this sync has a volumeMount trigger
                guard sync.triggers.contains(.volumeMount) else {
                    continue
                }

                // Check if sync is already running
                if activeExecutions.contains(where: { $0.syncId == sync.id }) {
                    print("📀 Sync '\(sync.name)' already running, skipping volume mount trigger")
                    continue
                }

                // Check if all required local volumes are mounted (both source AND destination if local)
                if await areAllRequiredVolumesMounted(for: sync) {
                    print("📀 All required volumes mounted for sync: \(sync.name)")
                    syncsToRun.append(sync)
                } else {
                    print("📀 Not all required volumes mounted yet for sync: \(sync.name)")
                }
            }

            // Run all qualifying syncs (concurrency limited to 2 at a time)
            if !syncsToRun.isEmpty {
                print("📀 Queuing \(syncsToRun.count) sync(s) (max 2 concurrent)")
                for sync in syncsToRun {
                    // Launch each sync in its own task to run in parallel
                    Task {
                        await executeSync(sync, triggeredBy: .volumeMount)
                    }
                }
            }
        }
    }

    private func areAllRequiredVolumesMounted(for sync: ScheduledSync) async -> Bool {
        var requiredVolumes: Set<String> = []

        // Check source if it's local (no remote configured)
        if sync.sourceRemote == nil {
            if let volumeRoot = getVolumeRoot(sync.sourcePath) {
                print("📀 Sync '\(sync.name)' requires source volume: \(volumeRoot)")
                requiredVolumes.insert(volumeRoot)
            }
        }

        // Check destination if it's local (no remote configured)
        if sync.destinationRemote == nil {
            if let volumeRoot = getVolumeRoot(sync.destinationPath) {
                print("📀 Sync '\(sync.name)' requires destination volume: \(volumeRoot)")
                requiredVolumes.insert(volumeRoot)
            }
        }

        // If no volumes required (all non-external drives), return false (shouldn't trigger on volume mount)
        guard !requiredVolumes.isEmpty else {
            print("📀 Sync '\(sync.name)' has no external volumes - skipping")
            return false
        }

        print("📀 Sync '\(sync.name)' requires \(requiredVolumes.count) volume(s): \(requiredVolumes.sorted())")

        // Check if all required volumes are currently mounted
        let mountedVolumes = FileManager.default.mountedVolumeURLs(
            includingResourceValuesForKeys: nil,
            options: [.skipHiddenVolumes]
        )

        let mountedPaths = Set(mountedVolumes?.map { $0.path } ?? [])
        print("📀 Currently mounted volumes: \(mountedPaths.sorted())")

        // Check each required volume
        for requiredVolume in requiredVolumes {
            if !mountedPaths.contains(requiredVolume) {
                print("📀 ❌ Required volume NOT mounted: \(requiredVolume)")
                return false
            } else {
                print("📀 ✅ Required volume is mounted: \(requiredVolume)")
            }
        }

        print("📀 ✅ All \(requiredVolumes.count) required volume(s) are mounted for sync '\(sync.name)'")
        return true
    }

    private func getVolumeRoot(_ path: String) -> String? {
        // Check if path is on an external drive
        guard path.hasPrefix("/Volumes/") else {
            return nil
        }

        // Extract volume root: /Volumes/DriveName/... -> /Volumes/DriveName
        let components = path.split(separator: "/", omittingEmptySubsequences: true)
        if components.count >= 2 && components[0] == "Volumes" {
            return "/\(components[0])/\(components[1])"
        }
        return nil
    }

    // MARK: - File Change Monitoring (macOS only)

    /// Sets up (or tears down and rebuilds) real-time file-change watchers for all
    /// enabled syncs that have a `.fileChange` trigger.
    ///
    /// - For local-source syncs: starts an FSEvents stream on the source directory.
    /// - For Photos Backup syncs: registers a `PHPhotoLibraryChangeObserver`.
    ///
    /// Called on initial setup and whenever the sync list changes.
    @MainActor
    private func setupFileChangeMonitoring() {
        // Stop and remove all existing watchers
        for watchers in fileChangeWatchers.values {
            watchers.forEach { $0.stop() }
        }
        fileChangeWatchers.removeAll()

        // Unregister Photos observer if no longer needed — we'll re-register below if required
        var needsPhotosObserver = false

        let syncsWithFileChange = scheduledSyncs.filter { sync in
            sync.isEnabled && sync.triggers.contains(.fileChange)
        }

        for sync in syncsWithFileChange {
            if sync.syncType == .photosBackup {
                // Photos Backup: use PHPhotoLibraryChangeObserver instead of FSEvents
                needsPhotosObserver = true
                continue
            }

            // Build a watcher for a given local path that triggers this sync.
            // For copy/sync types the callback receives specific changed paths and
            // routes to targeted per-file operations. BiSync falls back to a full sync.
            //
            // Re-resolve the sync from `scheduledSyncs` on every fire instead of using
            // the captured value: the watcher debounces by `fileChangeDebounceSeconds`,
            // so a watcher installed when the sync was enabled can fire AFTER the user
            // disables it. The callback must consult live state to avoid running
            // disabled syncs.
            func makeWatcher(for localPath: String, label: String) -> FileChangeWatcher {
                let syncId = sync.id
                let syncName = sync.name
                return FileChangeWatcher(path: localPath, debounceSeconds: sync.fileChangeDebounceSeconds) { [weak self] changedPaths in
                    guard let self else { return }
                    Task { @MainActor in
                        guard let liveSync = self.scheduledSyncs.first(where: { $0.id == syncId }) else {
                            print("👁️ File change (\(label)) for '\(syncName)' — sync no longer exists, skipping")
                            return
                        }
                        guard liveSync.isEnabled else {
                            print("👁️ File change (\(label)) for '\(syncName)' — sync is disabled, skipping")
                            return
                        }
                        guard liveSync.triggers.contains(.fileChange) else {
                            print("👁️ File change (\(label)) for '\(syncName)' — fileChange trigger removed, skipping")
                            return
                        }
                        guard !self.isScheduledSyncInFlight(syncId) else {
                            // Rate-limited: during a long sync FSEvents keeps
                            // firing and this line flooded the log (dozens of
                            // lines per second on a busy home folder).
                            let now = Date()
                            if now.timeIntervalSince(self.inFlightSkipLoggedAt[syncId] ?? .distantPast) > 30 {
                                self.inFlightSkipLoggedAt[syncId] = now
                                print("👁️ File change (\(label)) for '\(syncName)' — sync in flight, skipping (log rate-limited)")
                            }
                            return
                        }
                        print("👁️ File change (\(label)) for '\(syncName)': \(changedPaths.count) file(s) changed")
                        await self.executeSyncForChangedPaths(liveSync,
                                                              changedPaths: changedPaths,
                                                              watchedLocalPath: localPath)
                    }
                }
            }

            var watchersForSync: [FileChangeWatcher] = []

            // Watch source if it is a local path.
            //
            // For a one-file job the watch goes on the file's DIRECTORY, not
            // the file. FSEvents reports a path that has been replaced — which
            // is what every atomic save does — as an event on its parent, and a
            // stream rooted at the old inode stops hearing about the new one.
            if sync.sourceRemote == nil && !sync.sourcePath.isEmpty {
                let watchPath = sync.effectiveSingleFile
                    ? ScheduledSync.splitParent(sync.sourcePath).directory
                    : sync.sourcePath
                if !watchPath.isEmpty {
                    watchersForSync.append(makeWatcher(for: watchPath, label: "source"))
                }
            }

            // For BiSync, also watch the destination if it is a local path.
            // Changes on either side should trigger the two-way sync.
            if sync.syncType == .bisync && sync.destinationRemote == nil && !sync.destinationPath.isEmpty {
                watchersForSync.append(makeWatcher(for: sync.destinationPath, label: "destination"))
            }

            if watchersForSync.isEmpty {
                print("👁️ fileChange trigger on '\(sync.name)' skipped — no local paths to watch")
            } else {
                fileChangeWatchers[sync.id] = watchersForSync
            }
        }

        // Register or unregister the Photos library observer as needed
        if needsPhotosObserver && !isPhotosLibraryObserverRegistered {
            PHPhotoLibrary.shared().register(self)
            isPhotosLibraryObserverRegistered = true
            // Snapshot all assets now so photoLibraryDidChange can diff against it
            photosAllAssetsFetchResult = PHAsset.fetchAssets(with: nil)
            print("📷 Registered PHPhotoLibraryChangeObserver for Photos Backup syncs (\(photosAllAssetsFetchResult?.count ?? 0) assets)")
        } else if !needsPhotosObserver && isPhotosLibraryObserverRegistered {
            PHPhotoLibrary.shared().unregisterChangeObserver(self)
            isPhotosLibraryObserverRegistered = false
            photosAllAssetsFetchResult = nil
            print("📷 Unregistered PHPhotoLibraryChangeObserver (no Photos Backup syncs with fileChange trigger)")
        }
    }
    #endif

    // MARK: - Backup Delete Guard Helpers

    /// How many files the catalog believes are live at this sync's destination,
    /// or nil when it can't say.
    ///
    /// nil is the NORMAL answer on a fresh machine, and for every sync that
    /// predates the catalog. That is precisely why `BackupDeleteGuard` treats a
    /// nil count as "unknown, proceed" instead of "zero, abort" — the alternative
    /// is a guard that refuses every first run after a restore.
    private func catalogDestinationFileCount(for sync: ScheduledSync) -> Int? {
        guard let catalog = BackupCatalog.shared,
              let latest = catalog.latestRun(syncID: sync.id) else { return nil }
        switch latest.treeCoverage {
        case .full:
            return latest.liveEntryCount
        case .partial, .none:
            // A partial listing UNDER-counts the destination, and an
            // under-counted destination makes the ratio brake fire early on a
            // perfectly healthy run. No brake beats a brake calibrated against
            // a number we already know is short.
            return nil
        }
    }

    /// Replaces rclone's bare `--max-delete` fatal error with the explanation
    /// the user needs. Everything else passes through unchanged.
    ///
    /// Without this the most important failure the app can report — "I stopped
    /// because your backup was about to delete most of your files" — surfaces
    /// as a one-line rclone string nobody can act on.
    private func explainedFailure(_ text: String?, sync: ScheduledSync) -> String {
        guard let text, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return "Sync failed for an unknown reason."
        }
        // rclone says "corrupted on transfer" for a comparison it could not
        // make: some destinations report no checksum at all, and an empty hash
        // against a real one reads as a mismatch. Saying "corrupted" about a
        // backup is the single most alarming thing this app can say, and here
        // it is describing a verification that never happened rather than
        // damaged data. See SyncFailureClassifier.isMissingDestinationChecksum
        // — a real mismatch, two different non-empty hashes, still passes
        // through untouched.
        if SyncFailureClassifier.isMissingDestinationChecksum(errorText: text) {
            return String(localized: "The destination didn't report checksums, so Enter Space couldn't verify the files it copied — they transferred, but the check couldn't run. Turn on “Ignore checksum” in this sync's settings to stop this being reported as a failure.")
        }

        // Same family as the checksum case above: rclone says "corrupted" about
        // a file that grew while it was being copied. The copy on the
        // destination is a complete snapshot of the file as it was partway
        // through being written to; the next run copies the newer length.
        if let explanation = Self.grewDuringCopyExplanation(errorText: text) {
            return explanation
        }
        if let explanation = Self.statRefusedExplanation(
            errorText: text, destinationName: sync.destinationRemote ?? String(localized: "The destination")) {
            return explanation
        }

        guard BackupDeleteGuard.isMaxDeleteTripped(errorText: text) else { return text }
        return BackupDeleteGuard.maxDeleteAbortReason(
            syncName: sync.name,
            destinationFileCount: catalogDestinationFileCount(for: sync)
        )
    }

    /// Maps this manager's live execution counters onto the manifest's stats.
    /// The optional counters are nil when rclone never reported that field for
    /// the run; zero is the right reading there — nothing was observed.
    static func manifestStats(
        from execution: SyncExecution,
        abortReason: String?
    ) -> BackupManifest.Stats {
        BackupManifest.Stats(
            filesTransferred: execution.filesTransferred,
            filesDeleted: execution.deletes ?? 0,
            filesChecked: execution.checks ?? 0,
            bytesTransferred: execution.bytesTransferred,
            errors: execution.errors ?? 0,
            abortReason: abortReason
        )
    }

    /// Whether a LOCAL source path can actually be read right now.
    ///
    /// The point is to separate "the folder is legitimately empty" from "the
    /// drive isn't plugged in" — those are indistinguishable from a file count
    /// alone, and only one of them should stop a backup. Remote sources always
    /// answer `true`: proving a remote's reachability means a network round
    /// trip, and rclone is about to do that anyway with a real error message.
    static func sourceReachability(for sync: ScheduledSync) -> (reachable: Bool, shallowEntryCount: Int?) {
        guard sync.sourceRemote == nil else { return (true, nil) }
        let path = sync.sourcePath
        guard !path.isEmpty else { return (true, nil) }

        var isDirectory: ObjCBool = false
        let fm = FileManager.default
        guard fm.fileExists(atPath: path, isDirectory: &isDirectory) else {
            // A source that isn't there is the unmounted-volume signature —
            // `/Volumes/Archive` simply stops existing when the drive is
            // unplugged.
            return (false, nil)
        }
        if sync.effectiveSingleFile {
            // A one-file source IS a file. Reachable, and it contributes no
            // entry count: "1" isn't a tree size and the ratio brake compares
            // against a recursive destination count.
            return (!isDirectory.boolValue, nil)
        }
        guard isDirectory.boolValue else { return (false, nil) }

        // A shallow listing is one directory read. It cannot tell us how many
        // FILES the tree holds, so it only ever contributes the zero case —
        // which is the one that matters. Any non-empty result stays "unknown"
        // rather than being passed off as a file count the ratio brake would
        // then compare against a full recursive destination count.
        guard let entries = try? fm.contentsOfDirectory(atPath: path) else {
            // Readable-as-a-directory but not listable: a bookmark whose grant
            // died. Same class of problem as an unmounted drive.
            return (false, nil)
        }
        let visible = entries.filter { $0 != ".DS_Store" }
        return (true, visible.isEmpty ? 0 : nil)
    }

    // MARK: - Helper Methods

    /// Records how a run ended against the sync's failure streak, and posts a
    /// notification ONLY when the owner can act on it or when the problem has
    /// persisted long enough to be real.
    ///
    /// This is the single gate every routine sync failure passes through. The
    /// rule it enforces, in the owner's words: "I don't want to be annoyed
    /// with failures beyond my control as a user."
    ///
    /// Nothing is hidden. A suppressed failure still updates `lastRunStatus`,
    /// `lastRunError` and `failureStreak`, all of which the sync's status row
    /// shows, and it is still written to the log and the run catalog. The only
    /// thing suppression withholds is the interruption.
    @MainActor
    private func recordRunFailure(
        syncId: UUID,
        syncName: String,
        notifyOnFailure: Bool,
        kind: SyncFailureKind,
        text: String?,
        at now: Date = Date()
    ) {
        guard let index = scheduledSyncs.firstIndex(where: { $0.id == syncId }) else { return }
        let decision = scheduledSyncs[index].failureStreak.recordFailure(kind: kind, text: text, at: now)
        let streak = scheduledSyncs[index].failureStreak
        saveScheduledSyncs()

        guard notifyOnFailure else {
            print("🔕 [\(syncName)] failure #\(streak.consecutiveFailures) (\(kind.rawValue)) — notifications off for this sync")
            return
        }

        switch decision {
        case .silent:
            print("🔕 [\(syncName)] failure #\(streak.consecutiveFailures) (\(kind.rawValue)) — not worth an interruption yet; visible in the sync's status")
        case .actionable(let kind):
            sendNotification(
                title: String(localized: "‘\(syncName)’ can’t finish"),
                body: "\(kind.shortDescription). \(kind.advice)",
                isError: true
            )
        case .sustained(let kind, let lastSuccess, let attempts):
            sendNotification(
                title: String(localized: "‘\(syncName)’ hasn’t backed up in a week"),
                body: Self.sustainedFailureBody(kind: kind, lastSuccess: lastSuccess, attempts: attempts),
                isError: true
            )
        }
    }

    /// Body copy for the sustained-failure notification: what happened, since
    /// when, how many times, and what to do about it.
    static func sustainedFailureBody(kind: SyncFailureKind, lastSuccess: Date?, attempts: Int) -> String {
        let lead: String
        if let lastSuccess {
            let formatter = DateFormatter()
            formatter.dateStyle = .medium
            formatter.timeStyle = .none
            lead = String(localized: "\(attempts) runs have failed since it last succeeded on \(formatter.string(from: lastSuccess)).")
        } else {
            lead = String(localized: "\(attempts) runs have failed and it has never completed.")
        }
        return "\(lead) \(kind.shortDescription). \(kind.advice)"
    }

    #if DEBUG
    /// Unit tests only: receives every notification the manager would post, so a
    /// test can assert on them and none ever reaches the owner's Notification Center.
    nonisolated(unsafe) static var notificationSinkForTesting: ((_ title: String, _ body: String, _ isError: Bool) -> Void)?
    #endif

    private func sendNotification(title: String, body: String, isError: Bool) {
        #if DEBUG
        if let sink = Self.notificationSinkForTesting {
            sink(title, body, isError)
            return
        }
        #endif
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body

        #if os(macOS)
        content.sound = isError ? .defaultCritical : .default
        #else
        // iOS doesn't support .defaultCritical in the same way
        content.sound = .default
        #endif

        let request = UNNotificationRequest(
            identifier: UUID().uuidString,
            content: content,
            trigger: nil
        )

        UNUserNotificationCenter.current().add(request) { error in
            if let error = error {
                print("❌ Failed to send notification: \(error)")
            } else {
                print("✅ Notification sent: \(title) - \(body)")
            }
        }
    }

    // MARK: - Persistence

    /// Tracks whether syncs were successfully loaded to prevent overwriting valid data
    private var syncsLoadedSuccessfully = false

    @MainActor
    private func saveScheduledSyncs() {
        // Safety check: Don't save empty array if we failed to load previously
        // This prevents data loss from decode failures
        if scheduledSyncs.isEmpty && !syncsLoadedSuccessfully {
            print("⚠️ Refusing to save empty syncs array - previous load may have failed")
            return
        }

        if let encoded = try? JSONEncoder().encode(scheduledSyncs) {
            Self.storageDefaults.set(encoded, forKey: userDefaultsKey)
            print("💾 Saved \(scheduledSyncs.count) scheduled syncs")

            // Publish the set of LOCAL source paths covered by an enabled,
            // backup-dir-enabled sync. The share extensions read this via
            // ShareInbox.timePortalEligibleSourcePaths() (their target) /
            // SharedData.timePortalEligibleSourcePaths() (ours) — the storage
            // layer is the same App Group UserDefaults key. Crossing the App
            // Group boundary to read scheduledSyncs directly from the
            // extension is too slow because it requires decoding the full
            // JSON blob on every share invocation.
            let coveredPaths: [String] = scheduledSyncs.compactMap { sync in
                guard sync.isEnabled,
                      sync.sourceRemote == nil,
                      sync.backupDirEnabled else { return nil }
                return sync.sourcePath
            }
            SharedData.setTimePortalEligibleSourcePaths(coveredPaths)

            // Auto-backup to iCloud Documents
            SyncConfigBackup.shared.autoBackupToICloud()
        }
    }

    /// Announce that a run actually changed files on disk, so libraries that
    /// index a folder (Photos, Theater) can refresh just that folder.
    ///
    /// Only posts when something CHANGED: a no-op sync must never trigger a
    /// 63k-file re-listing. Deletes count as changes — a `.move` empties its
    /// source, and an index that isn't told will keep serving rows for files
    /// that are gone.
    ///
    /// This manager stays ignorant of both libraries on purpose: it posts a
    /// (remote, path) pair and lets consumers decide whether it's theirs.
    @MainActor
    private func postSyncWriteNotification(for sync: ScheduledSync, filesChanged: Int) {
        guard filesChanged > 0 else { return }

        // Destination is always written. For `.move` the SOURCE is written too
        // (files leave it). `.photosBackup` has no meaningful source path — its
        // source is the local Apple Photos library, not a remote folder.
        var writes: [(String?, String)] = [(sync.destinationRemote, sync.destinationPath)]
        if sync.syncType == .move, sync.syncType.usesSourcePath {
            writes.append((sync.sourceRemote, sync.sourcePath))
        }

        for (remote, path) in writes {
            NotificationCenter.default.post(
                name: .scheduledSyncDidWriteFiles,
                object: nil,
                userInfo: [
                    "remote": remote as Any,
                    "path": path,
                    "syncID": sync.id,
                ]
            )
        }
    }

    /// App-group key the scheduled-sync list is persisted under. Shared with
    /// `loadFromStorage()` so out-of-process callers (App Intents queries)
    /// read the exact same bytes the manager loads.
    nonisolated static let storageKey = "scheduledSyncs"

    /// App-group flag: the one-time iCloud "(App Data)" pair collapse has made
    /// its decision. Versioned in the name so a future migration with different
    /// rules gets its own run rather than being suppressed by this one.
    nonisolated static let unificationMigrationKey = "ICloudBackupUnificationMigrationV1"

    /// Cold-safe, singleton-free read of the persisted scheduled syncs
    /// straight from the App Group. App Intent entity queries can be invoked
    /// in a freshly-launched (background) process where the manager's
    /// deferred `Task`-based load hasn't run yet — reading the singleton's
    /// `scheduledSyncs` there races and returns `[]`, so the Shortcuts picker
    /// comes up empty. This decodes on demand with no dependency on the
    /// initial-load Task, so the picker always reflects the user's real syncs.
    nonisolated static func loadFromStorage() -> [ScheduledSync] {
        guard let data = Self.storageDefaults.data(forKey: storageKey),
              let decoded = try? JSONDecoder().decode([ScheduledSync].self, from: data) else {
            return []
        }
        return decoded
    }

    // MARK: - iCloud backup unification

    /// One-time collapse of the "iCloud Drive" + "… (App Data)" pairs into a
    /// single sync each, where — and only where — that is provably free.
    ///
    /// The whole decision lives in `ICloudBackupMigration`, as a pure function
    /// over the sync list: given the shapes of the jobs and whether either has
    /// ever run, it returns a plan of merges plus an explicit list of what it
    /// refused to touch and why. Read that file's header before changing any of
    /// this; the short version is that a destination which already holds a
    /// backup CANNOT be re-rooted without re-uploading all of it, so seeded
    /// pairs stay split on purpose.
    ///
    /// Runs once (guarded by `unificationMigrationKey`) because a refusal is
    /// permanent — a seeded destination never becomes unseeded — so re-running
    /// at every launch would only re-log the same explanations. `force` is used
    /// by the grant flow, where the answer really can have changed: the user
    /// has just handed us the Mobile Documents bookmark that a
    /// `noMobileDocumentsGrant` refusal was waiting for.
    @MainActor
    private func runICloudBackupUnificationMigration(force: Bool = false) {
        #if os(macOS)
        // The "already decided" short-circuit assumes a refusal is permanent,
        // which it is — UNLESS a reshape has since changed the very fact it was
        // refusing on. Confirmed reshapes therefore re-open the question. The
        // repeat cost is nil: a collapsed pair matches neither list in `plan`,
        // so a second run over an already-merged configuration is a no-op.
        let reshapedDestinations = ICloudReshapeJournalStore.completedKeys()
        if !force, reshapedDestinations.isEmpty,
           Self.storageDefaults.bool(forKey: Self.unificationMigrationKey) { return }

        let plan = ICloudBackupMigration.plan(
            for: scheduledSyncs,
            mobileDocumentsBookmark: Self.storageDefaults.data(forKey: "HomeFolderBookmark"),
            // Belt and braces for the one case this migration's "run once"
            // guard cannot see: a reshape that finished but whose in-turn merge
            // did not land (the app quit between the two). Passing the
            // confirmed set here means the next launch finishes the job.
            reshapedDestinations: reshapedDestinations
        )
        // Marked done even when the plan is pure refusals: that IS the answer
        // for this configuration, and re-deciding it hourly changes nothing.
        Self.storageDefaults.set(true, forKey: Self.unificationMigrationKey)

        for refusal in plan.refusals {
            syncScanLog.notice("☁️ iCloud unification — \(LogRedaction.text(refusal.explanation), privacy: .public)")
            print("☁️ iCloud unification — \(refusal.explanation)")
        }
        guard !plan.isEmpty else { return }

        for collapse in plan.collapses {
            print("☁️ iCloud unification: merged app-data job into \(collapse.destinationDescription)")
        }
        for upgrade in plan.upgrades {
            print("☁️ iCloud unification: widened \(upgrade.destinationDescription) to all of Mobile Documents")
        }

        scheduledSyncs = ICloudBackupMigration.apply(plan, to: scheduledSyncs)
        saveScheduledSyncs()
        updateTriggerMonitoring()
        syncScanLog.notice("☁️ iCloud unification: \(LogRedaction.text(plan.summary), privacy: .public)")
        #endif
    }

    /// Merge the pairs whose destinations `ICloudDestinationReshape` has just
    /// finished reshaping.
    ///
    /// Separate entry point from the launch-time migration on purpose. That one
    /// is guarded by `unificationMigrationKey` because its answer is permanent —
    /// a seeded destination never becomes unseeded on its own. This one is
    /// called when precisely that assumption has been broken by hand: the
    /// destination tree has been moved into the unified geometry and verified,
    /// so the refusal it earned at launch is now the wrong answer.
    ///
    /// Called SYNCHRONOUSLY by the reshape runner the moment a destination
    /// reads back as reshaped, and its result is checked. The window between a
    /// reshaped destination and a collapsed pair is the only window in which
    /// `healICloudAppDataCoverageNow` could re-seed a companion pointing at the
    /// `Apps` folder that no longer exists — so it must not be left open across
    /// a launch, and a failure here must leave both jobs disabled rather than
    /// hand the user a destination in one shape with jobs writing the other.
    ///
    /// - Returns: true when at least one pair was merged, or when there was
    ///   nothing left to merge because a previous call already did it.
    @MainActor
    @discardableResult
    func applyICloudUnificationAfterReshape() -> Bool {
        #if os(macOS)
        let reshaped = ICloudReshapeJournalStore.completedKeys()
        guard !reshaped.isEmpty else { return false }

        let plan = ICloudBackupMigration.plan(
            for: scheduledSyncs,
            mobileDocumentsBookmark: Self.storageDefaults.data(forKey: "HomeFolderBookmark"),
            reshapedDestinations: reshaped
        )
        for refusal in plan.refusals {
            syncScanLog.notice("☁️ iCloud unification (post-reshape) — \(LogRedaction.text(refusal.explanation), privacy: .public)")
            print("☁️ iCloud unification (post-reshape) — \(refusal.explanation)")
        }
        guard !plan.isEmpty else {
            // Nothing to do can mean "already merged", which is success. It can
            // also mean "refused", which is not — so distinguish them.
            let stillSplit = plan.refusals.contains { $0.reason == .destinationAlreadySeeded }
            return !stillSplit
        }

        scheduledSyncs = ICloudBackupMigration.apply(plan, to: scheduledSyncs)
        saveScheduledSyncs()
        updateTriggerMonitoring()
        syncScanLog.notice("☁️ iCloud unification (post-reshape): \(LogRedaction.text(plan.summary), privacy: .public)")
        return true
        #else
        return false
        #endif
    }

    /// Back-fill app-data coverage for iCloud Drive backups that predate it.
    ///
    /// FALLBACK PATH. New setups are a single sync rooted at
    /// `~/Library/Mobile Documents` and never come through here. This still
    /// exists for the population `ICloudBackupMigration` refuses to merge:
    /// an iCloud job rooted at `com~apple~CloudDocs` that has ALREADY uploaded
    /// to its destination. Re-rooting those would reshape a seeded destination
    /// tree, so they stay narrow — and if they stay narrow, the companion job
    /// is the only thing covering their app data. Deleting it here would drop
    /// coverage those users already have.
    ///
    /// "Back up my iCloud Drive" has always meant `com~apple~CloudDocs` — the
    /// folder Finder shows. Every app's iCloud documents live in a SIBLING
    /// ubiquity container under `Library/Mobile Documents`, and nothing covered
    /// those: home backups exclude `Library/Mobile Documents/**` wholesale to
    /// avoid materializing the tree. So an iCloud backup looked complete while
    /// holding none of the user's app data, and Time Portal had nothing to
    /// offer for it.
    ///
    /// Seeding on add/update alone wasn't enough: the health banner that offers
    /// the iCloud template only appears when NOTHING covers iCloud, so a user
    /// with an existing job had no route to the new coverage except re-saving a
    /// job by hand — which nobody would know to do. This runs at load so the
    /// coverage simply appears.
    ///
    /// Idempotent (the source/remote/destination triple is deduped) and
    /// additive: it never touches the existing job, so nothing moves on a
    /// destination that's already seeded and nothing is re-uploaded. There is
    /// no duplication — the companion excludes `com~apple~CloudDocs`, which the
    /// original job owns.
    /// Run the app-data heal on demand — used right after the user grants
    /// access, so coverage appears immediately instead of at next launch.
    @MainActor
    func healICloudAppDataCoverageNow() {
        // Unify FIRST. The grant the user just made is exactly what a
        // `.noMobileDocumentsGrant` refusal was missing, so re-decide with
        // `force` — and do it before the fallback, or we'd seed a companion for
        // a job that was about to absorb it.
        runICloudBackupUnificationMigration(force: true)
        healICloudAppDataCoverage()
        healICloudDesktopDocumentsCoverage()
    }

    @MainActor
    private func healICloudAppDataCoverage() {
        #if os(macOS)
        let cloudDocsSyncs = scheduledSyncs.filter {
            $0.sourcePath.hasSuffix(ICloudDriveBackupTemplate.cloudDocsContainerName)
                && ($0.destinationRemote != nil || !$0.destinationPath.isEmpty)
        }
        guard !cloudDocsSyncs.isEmpty else { return }

        // The companion reads `~/Library/Mobile Documents`, which a bookmark
        // scoped to CloudDocs does NOT grant — it needs the home-folder
        // bookmark. Without it we cannot heal, and saying so beats silently
        // leaving app data unprotected.
        guard BookmarkManager.shared.resolvedHomeFolderURL != nil else {
            syncScanLog.notice("""
                ☁️ iCloud app-data heal SKIPPED for \(LogRedaction.text(cloudDocsSyncs.count), privacy: .public) \
                iCloud backup(s): no home-folder bookmark, so ~/Library/Mobile Documents \
                can't be read. Grant home folder access to cover app iCloud data.
                """)
            return
        }

        // Snapshot ids AND names: this pass both adds missing companions and
        // renames previously auto-generated unreadable ones, and a rename-only
        // pass must still persist.
        let before = scheduledSyncs.count
        let namesBefore = scheduledSyncs.map(\.name)
        for sync in cloudDocsSyncs {
            addICloudAppContainerJobsIfNeeded(for: sync)
        }
        let added = scheduledSyncs.count - before
        let renamed = added == 0 && scheduledSyncs.map(\.name) != namesBefore
        guard added > 0 || renamed else { return }

        saveScheduledSyncs()
        updateTriggerMonitoring()
        syncScanLog.notice("""
            ☁️ iCloud app-data heal: added \(LogRedaction.text(added), privacy: .public) companion job(s)\
            \(LogRedaction.text(renamed ? ", renamed existing" : ""), privacy: .public)
            """)
        print("☁️ iCloud app-data heal: added \(added) companion job(s), renamed=\(renamed)")
        #endif
    }

    @MainActor
    private func loadScheduledSyncs() {
        defer {
            // Always mark the initial load as attempted, even on decode failure.
            // Views that gate on this (e.g. BackupHealthBannerSection) should
            // render nothing until this flips, then render based on whatever
            // data did or didn't load.
            hasAttemptedInitialLoad = true
        }
        guard let data = Self.storageDefaults.data(forKey: userDefaultsKey) else {
            print("⚠️ No scheduled syncs data found in UserDefaults (first run?)")
            syncsLoadedSuccessfully = true  // Empty is valid for first run
            return
        }

        do {
            let decoded = try JSONDecoder().decode([ScheduledSync].self, from: data)
            scheduledSyncs = decoded
            syncsLoadedSuccessfully = true
            print("✅ Loaded \(decoded.count) scheduled syncs")
            // Before anything reads a status: a `.running` that survived a
            // relaunch describes a run that no longer exists.
            reconcileRunningStatusesAtLaunch()
            // Decrypt/decode of the execution history: off the main thread.
            let launchTime = Date()
            Task.detached(priority: .utility) {
                Self.closeOutOrphanedExecutions(storage: .shared, now: launchTime)
            }
            repairBrokenVersioningConfigs()
            repairHomeBackupDesktopDocuments()
            // The iCloud passes enumerate ~/Library/Mobile Documents (hundreds
            // of containers) and resolve the home-folder bookmark — neither
            // belongs in the launch burst. Deferred a few seconds; nothing
            // reads their result at launch.
            // Order matters: merge the pairs we can before the fallback runs,
            // or a job that's one step from absorbing its companion gets a
            // second companion seeded next to it.
            Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: 8_000_000_000)
                guard let self else { return }
                self.runICloudBackupUnificationMigration()
                self.healICloudAppDataCoverage()
                self.healICloudDesktopDocumentsCoverage()
            }
        } catch {
            print("❌ Failed to decode scheduled syncs: \(error)")
            syncsLoadedSuccessfully = false
            // Try to print the raw JSON for debugging
            if let jsonString = String(data: data, encoding: .utf8) {
                print("📄 Raw JSON (first 500 chars): \(String(jsonString.prefix(500)))")
            }
        }
    }

    /// A backup whose source CONTAINS a folder (`<source>/Desktop`, `<source>/Documents`) that another
    /// enabled job already backs up leaves that folder to the other job, so nothing is uploaded
    /// twice. "Another job backs it up" means either that job's source IS that folder, or it is an
    /// iCloud Drive backup whose iCloud Drive keeps that folder as a link into this home folder (the
    /// iCloud job runs it as a phase). Evaluated at run time, so deleting or disabling the other job
    /// makes this one pick the folder up again instead of leaving it protected by nobody.
    /// `icloudPhasesCanRun` is false when the phases could not read the real folders (no home grant).
    static func coveredChildExcludes(for sync: ScheduledSync, among syncs: [ScheduledSync], icloudPhasesCanRun: Bool = true) -> [String] {
        guard sync.sourceRemote == nil else { return [] }
        let rootURL = URL(fileURLWithPath: sync.sourcePath).standardizedFileURL
        let root = rootURL.path
        return ["Desktop", "Documents"].compactMap { name in
            let child = root + "/" + name
            let covered = syncs.contains { other in
                guard other.id != sync.id, other.isEnabled, other.sourceRemote == nil else { return false }
                if URL(fileURLWithPath: other.sourcePath).standardizedFileURL.path == child { return true }
                #if os(macOS)
                return icloudPhasesCanRun && other.coversHomeFolderThroughICloud(name, homeURL: rootURL)
                #else
                return false
                #endif
            }
            return covered ? "\(name)/**" : nil
        }
    }

    /// Keeps the iCloud Drive backups' filters correct for the Desktop/Documents phases, and removes
    /// separate "— Desktop"/"— Documents" jobs an earlier build added for the same purpose.
    @MainActor
    func healICloudDesktopDocumentsCoverage() {
        #if os(macOS)
        if ESAppGroup.isFSKitTestVariant { return }
        var changed = false

        // Separate jobs from the earlier approach: recognisable by name, home-folder source, no filters.
        let before = scheduledSyncs.count
        scheduledSyncs.removeAll { job in
            guard job.sourceRemote == nil, job.filters.isEmpty,
                  job.name.hasSuffix(" — Desktop") || job.name.hasSuffix(" — Documents") else { return false }
            let parentName = job.name.hasSuffix(" — Desktop") ? String(job.name.dropLast(" — Desktop".count)) : String(job.name.dropLast(" — Documents".count))
            return scheduledSyncs.contains { $0.name == parentName && $0.id != job.id && $0.sourceRemote == nil
                && ($0.sourcePath.hasSuffix(ICloudDriveBackupTemplate.cloudDocsContainerName) || ICloudDriveBackupTemplate.isMobileDocumentsRooted($0.sourcePath)) }
        }
        if scheduledSyncs.count != before { changed = true; print("☁️ Removed \(before - scheduledSyncs.count) separate Desktop/Documents job(s); the iCloud Drive backup runs them itself") }

        // The parent is a `sync`: without these excludes it deletes what its Desktop/Documents phases upload.
        for idx in scheduledSyncs.indices where scheduledSyncs[idx].isICloudDriveJob {
            let patterns = ICloudDriveBackupTemplate.symlinkedDesktopDocumentsExcludes(sourceRoot: URL(fileURLWithPath: scheduledSyncs[idx].sourcePath))
            for pattern in patterns where !scheduledSyncs[idx].filters.contains(where: { $0.type == .exclude && $0.pattern == pattern }) {
                scheduledSyncs[idx].filters.append(SyncFilter(type: .exclude, pattern: pattern))
                changed = true
            }
        }
        guard changed else { return }
        saveScheduledSyncs()
        updateTriggerMonitoring()
        #endif
    }

    #if os(macOS)
    /// Runs the Desktop/Documents phases of an iCloud Drive backup right after its main sync and
    /// folds their numbers into the same execution. Failures propagate: a backup that quietly skips
    /// the user's documents is exactly what this exists to prevent.
    private func runICloudDesktopDocumentsPhases(parent: ScheduledSync, execution: inout SyncExecution, runStartedAt: Date) async throws {
        guard parent.isICloudDriveJob, parent.sourceRemote == nil else { return }
        let homeURL: URL? = await MainActor.run { BookmarkManager.shared.resolvedHomeFolderURL }
        guard let homeURL else {
            syncScanLog.notice("☁️ [\(LogRedaction.name(parent.name), privacy: .public)] Desktop/Documents phases skipped: no home-folder access, so the real folders can't be read")
            return
        }
        var bookmark: Data?
        let needsAccess = homeURL.startAccessingSecurityScopedResource()
        bookmark = try? homeURL.bookmarkData(options: [.withSecurityScope, .securityScopeAllowOnlyReadAccess],
                                             includingResourceValuesForKeys: nil, relativeTo: nil)
        if needsAccess { homeURL.stopAccessingSecurityScopedResource() }

        let phases = ICloudDriveBackupTemplate.desktopDocumentsPhases(parent: parent, homeURL: homeURL, homeBookmarkData: bookmark)
        for phase in phases {
            try Task.checkCancellation()
            print("☁️ [\(parent.name)] phase: \(phase.sourcePath) → \(phase.destinationPath)")
            var sub = execution
            sub.bytesTransferred = 0; sub.totalBytes = 0; sub.filesTransferred = 0; sub.totalFiles = 0
            sub.checks = nil; sub.deletes = nil; sub.errors = nil; sub.errorMessage = nil
            try await performSync(sync: phase, execution: &sub, runStartedAt: runStartedAt)
            execution.bytesTransferred += sub.bytesTransferred
            execution.totalBytes += sub.totalBytes
            execution.filesTransferred += sub.filesTransferred
            execution.totalFiles += sub.totalFiles
            execution.checks = (execution.checks ?? 0) + (sub.checks ?? 0)
            execution.deletes = (execution.deletes ?? 0) + (sub.deletes ?? 0)
            execution.errors = (execution.errors ?? 0) + (sub.errors ?? 0)
            execution.skipped = (execution.skipped ?? 0) + (sub.skipped ?? 0)
            execution.accessDenied = (execution.accessDenied ?? 0) + (sub.accessDenied ?? 0)
            if execution.errorMessage == nil { execution.errorMessage = sub.errorMessage }
            execution.logEntries.append(contentsOf: sub.logEntries)

            // The phase has its own versions; apply the same retention as any other job.
            if phase.backupDirEnabled && (phase.backupDirRetentionDays ?? 0) > 0 {
                Task.detached(priority: .utility) {
                    await VersioningMaintenanceManager.shared.performMaintenanceAfterSync(
                        syncName: phase.name,
                        remoteName: phase.destinationRemote ?? "",
                        backupDirPath: phase.backupDirPath,
                        retentionDays: phase.backupDirRetentionDays,
                        sizeLimit: phase.backupDirSizeLimit,
                        syncID: phase.id,
                        destinationFs: phase.destinationFsString)
                }
            }
        }
    }
    #endif

    /// Home-folder backups made by the wizard excluded Desktop and Documents, and the iCloud
    /// backup only stored placeholder links for them (iCloud Drive's Desktop/Documents are
    /// symlinks to the home folders), so neither job backed up those files. Drop the two
    /// exclusions from template-shaped Home syncs; the next run uploads the folders.
    @MainActor
    private func repairHomeBackupDesktopDocuments() {
        if ESAppGroup.isFSKitTestVariant { return }
        var repaired: [String] = []
        for index in scheduledSyncs.indices {
            let sync = scheduledSyncs[index]
            guard sync.sourceRemote == nil, let fixed = HomeBackupTemplate.repairedFilters(sync.filters) else { continue }
            scheduledSyncs[index].filters = fixed
            repaired.append(sync.name)
        }
        if !repaired.isEmpty {
            saveScheduledSyncs()
            print("🔧 Home backup now includes Desktop and Documents: \(repaired.joined(separator: ", "))")
        }
    }

    /// One-time-per-launch, idempotent repair of syncs whose versioning is
    /// configured in a state that can never store or surface versions:
    ///   1. backupDirEnabled with an EMPTY path — getFullBackupDirPath()
    ///      returns nil, so rclone silently runs WITHOUT BackupDir while the
    ///      UI claims versioning is on: no versions are ever written.
    ///   2. backupDir INSIDE the destination subtree — rclone rejects the
    ///      overlap on every run, so the whole sync fails.
    ///   3. Date suffix enabled with an EMPTY format — every run writes into
    ///      the same directory and Time Portal (which parses timestamped
    ///      snapshot dirs) can never surface anything.
    /// All three are normalized to the setup walkthrough's working pattern
    /// (root-level ".previous-versions" with timestamped subdirs).
    @MainActor
    private func repairBrokenVersioningConfigs() {
        // FSKit test variant: never silently rewrite and re-save saved syncs.
        if ESAppGroup.isFSKitTestVariant {
            fputs("[ES_FSKIT_TEST] versioning-config repair suppressed\n", stderr)
            return
        }

        var repaired: [String] = []
        for index in scheduledSyncs.indices {
            var sync = scheduledSyncs[index]
            guard sync.backupDirEnabled else { continue }

            let path = (sync.backupDirPath ?? "").trimmingCharacters(in: CharacterSet(charactersIn: " /"))
            let dest = sync.destinationPath.trimmingCharacters(in: CharacterSet(charactersIn: " /"))

            var changed = false
            if path.isEmpty {
                sync.backupDirPath = ".previous-versions"
                sync.backupDirUseDateSuffix = true
                changed = true
            } else if !dest.isEmpty && (path == dest || path.hasPrefix(dest + "/")) {
                // Overlaps the destination — rclone refuses --backup-dir
                // inside the destination, failing every run.
                sync.backupDirPath = ".previous-versions"
                changed = true
            }
            if sync.backupDirUseDateSuffix && sync.backupDirDateFormat.trimmingCharacters(in: .whitespaces).isEmpty {
                sync.backupDirDateFormat = "yyyy-MM-dd_HH-mm-ss"
                changed = true
            }
            if changed {
                scheduledSyncs[index] = sync
                repaired.append(sync.name)
            }
        }

        // 4. Shared backup-dir migration: multiple syncs writing versions into
        //    the SAME directory collide — same-second runs merge snapshots,
        //    Time Portal attributes every snapshot dir to every sync (wrong
        //    restore mapping), and one sync's size-limit cleanup deletes the
        //    other's versions. The wizard's templates used to share a bare
        //    ".previous-versions" for iCloud + Home backups to one remote.
        //    The sync with the LOWEST id keeps the original path (so its
        //    existing snapshots stay visible and its retention keeps cleaning
        //    them); every other sync moves to a destination-derived namespace
        //    beneath it — deterministic, so all devices converge.
        var byBase: [String: [Int]] = [:]
        for index in scheduledSyncs.indices {
            let sync = scheduledSyncs[index]
            guard sync.backupDirEnabled else { continue }
            let path = (sync.backupDirPath ?? "").trimmingCharacters(in: CharacterSet(charactersIn: " /"))
            guard !path.isEmpty else { continue }
            byBase["\(sync.destinationRemote ?? "<local>")|\(path)", default: []].append(index)
        }
        for (_, indices) in byBase where indices.count > 1 {
            let sorted = indices.sorted { scheduledSyncs[$0].id.uuidString < scheduledSyncs[$1].id.uuidString }
            var usedNamespaces = Set<String>()
            for index in sorted.dropFirst() {
                var sync = scheduledSyncs[index]
                let base = (sync.backupDirPath ?? "").trimmingCharacters(in: CharacterSet(charactersIn: " /"))
                var namespace = ScheduledSync.backupDirNamespace(forDestinationPath: sync.destinationPath, fallback: sync.name)
                if usedNamespaces.contains(namespace) {
                    // Two syncs share BOTH base and destination — disambiguate
                    // with the sync id so they still never collide.
                    namespace += "-\(sync.id.uuidString.prefix(8))"
                }
                usedNamespaces.insert(namespace)
                sync.backupDirPath = "\(base)/\(namespace)"
                scheduledSyncs[index] = sync
                repaired.append("\(sync.name) → \(base)/\(namespace)")
            }
        }

        if !repaired.isEmpty {
            saveScheduledSyncs()
            print("🔧 Repaired versioning config on \(repaired.count) sync(s): \(repaired.joined(separator: "; ")) — versions will be stored correctly from the next run")
        }
    }

    @MainActor
    private func loadRecentExecutions() {
        // One-time migration from UserDefaults to file storage
        if let data = Self.storageDefaults.data(forKey: recentExecutionsKey),
           let decoded = try? JSONDecoder().decode([SyncExecution].self, from: data) {
            print("📦 Found \(decoded.count) executions in UserDefaults, migrating to file storage...")
            executionStorage.migrateFromUserDefaults(executions: decoded)
            // Clear from UserDefaults to prevent future issues
            Self.storageDefaults.removeObject(forKey: recentExecutionsKey)
            print("✅ UserDefaults migration complete and cleared")
        }

        // (No `loadAllExecutions().count` here: that decrypted + decoded up to
        // 50 files on the main thread at launch just to print a number.)
    }
}

// MARK: - Background Task Handling (iOS)

#if os(iOS)
extension ScheduledSyncManager {
    /// Schedule background tasks for time-interval syncs
    func scheduleBackgroundTasks() async {
        // Cancel any existing tasks
        BGTaskScheduler.shared.cancelAllTaskRequests()

        // Find the earliest time interval trigger
        var earliestInterval: TimeInterval?

        let syncs = await MainActor.run {
            scheduledSyncs.filter { $0.isEnabled }
        }

        for sync in syncs {
            for trigger in sync.triggers {
                if case .timeInterval(let hours, let minutes, _) = trigger {
                    let interval = TimeInterval(hours * 3600 + minutes * 60)
                    if earliestInterval == nil || interval < earliestInterval! {
                        earliestInterval = interval
                    }
                }
            }
        }

        guard let interval = earliestInterval else {
            print("📋 No time-interval triggers found, not scheduling background tasks")
            return
        }

        // Schedule processing task for long-running syncs
        let syncRequest = BGProcessingTaskRequest(identifier: "com.blainemiller.ReSpace.sync")
        syncRequest.requiresNetworkConnectivity = true
        syncRequest.requiresExternalPower = false
        syncRequest.earliestBeginDate = Date(timeIntervalSinceNow: interval)

        do {
            try BGTaskScheduler.shared.submit(syncRequest)
            print("✅ Scheduled background sync task to run in \(Int(interval)) seconds")
        } catch {
            print("❌ Failed to schedule background sync task: \(error)")
        }

        // Schedule app refresh task as a backup
        let refreshRequest = BGAppRefreshTaskRequest(identifier: "com.blainemiller.ReSpace.refresh")
        refreshRequest.earliestBeginDate = Date(timeIntervalSinceNow: min(interval, 15 * 60)) // At least every 15 minutes

        do {
            try BGTaskScheduler.shared.submit(refreshRequest)
            print("✅ Scheduled background refresh task")
        } catch {
            print("❌ Failed to schedule background refresh task: \(error)")
        }
    }

    /// Handle background processing task
    func handleBackgroundSyncTask(_ task: BGProcessingTask) async {
        print("🔄 Background sync task started")

        // Block scheduled syncs when there's no active subscription
        guard await SubscriptionManager.shared.status.isUnlocked else {
            print("🔒 Background sync blocked — no active subscription")
            task.setTaskCompleted(success: true)
            return
        }

        // Create a task to handle the work
        let workTask = Task {
            // Schedule the next background task before we start work
            await scheduleBackgroundTasks()

            // Check for cancellation before proceeding
            guard !Task.isCancelled else {
                print("⚠️ Background sync task was cancelled before starting")
                return
            }

            // Ensure rclone server is running before attempting any syncs
            let serverReady = await Rclone.getInstance().ensureServerRunning()
            guard serverReady else {
                print("❌ Background sync: Rclone server is not running, cannot execute syncs")
                return
            }

            // Check for cancellation after server check
            guard !Task.isCancelled else {
                print("⚠️ Background sync task was cancelled after server check")
                return
            }

            // Find all enabled syncs with time interval triggers that are due
            let now = Date()

            let syncs = await MainActor.run {
                scheduledSyncs.filter { $0.isEnabled }
            }

            for sync in syncs {
                // Check for cancellation before each sync
                guard !Task.isCancelled else {
                    print("⚠️ Background sync task was cancelled during sync loop")
                    return
                }

                for trigger in sync.triggers {
                    if case .timeInterval(let hours, let minutes, _) = trigger {
                        let interval = TimeInterval(hours * 3600 + minutes * 60)

                        // Check if enough time has passed since last run
                        if let lastRun = getLastTriggerTime(for: sync.id) {
                            let timeSinceLastRun = now.timeIntervalSince(lastRun)
                            if timeSinceLastRun >= interval {
                                // Time to run this sync
                                let isRunning = await MainActor.run {
                                    activeExecutions.contains(where: { $0.syncId == sync.id })
                                }
                                if !isRunning {
                                    print("⏰ Background: Running sync '\(sync.name)'")
                                    await executeSync(sync, triggeredBy: trigger)
                                }
                            }
                        } else {
                            // Never run before, run now
                            let isRunning = await MainActor.run {
                                activeExecutions.contains(where: { $0.syncId == sync.id })
                            }
                            if !isRunning {
                                print("⏰ Background: Running sync '\(sync.name)' (first time)")
                                await executeSync(sync, triggeredBy: trigger)
                            }
                        }
                    }
                }
            }
        }

        // Set up expiration handler IMMEDIATELY
        task.expirationHandler = {
            print("⚠️ Background sync task expired, canceling...")
            workTask.cancel()
        }

        // Wait for work to complete or cancellation
        let result = await workTask.result

        // Mark task as complete based on result
        switch result {
        case .success:
            task.setTaskCompleted(success: true)
            print("✅ Background sync task completed")
        case .failure:
            task.setTaskCompleted(success: false)
            print("❌ Background sync task failed")
        }
    }

    /// Handle background refresh task
    func handleBackgroundRefreshTask(_ task: BGAppRefreshTask) async {
        print("🔄 Background refresh task started")

        // Wake the Files extension so it re-lists recently used folders; iOS stops it when idle
        // and nothing else can tell it a remote file changed.
        await FileProviderNudge.checkForChanges()

        // Block scheduled syncs when there's no active subscription
        guard await SubscriptionManager.shared.status.isUnlocked else {
            print("🔒 Background refresh blocked — no active subscription")
            task.setTaskCompleted(success: true)
            return
        }

        // Quick check to see if any syncs need to run
        let workTask = Task {
            // Schedule the next background task
            await scheduleBackgroundTasks()

            // Check for cancellation before proceeding
            guard !Task.isCancelled else {
                print("⚠️ Background refresh task was cancelled before starting")
                return
            }

            // Ensure rclone server is running before attempting any syncs
            let serverReady = await Rclone.getInstance().ensureServerRunning()
            guard serverReady else {
                print("❌ Background refresh: Rclone server is not running, cannot execute syncs")
                return
            }

            // Check for cancellation after server check
            guard !Task.isCancelled else {
                print("⚠️ Background refresh task was cancelled after server check")
                return
            }

            let now = Date()
            var ranAnySync = false

            let syncs = await MainActor.run {
                scheduledSyncs.filter { $0.isEnabled }
            }

            for sync in syncs {
                // Check for cancellation before each sync
                guard !Task.isCancelled else {
                    print("⚠️ Background refresh task was cancelled during sync loop")
                    return
                }

                for trigger in sync.triggers {
                    if case .timeInterval(let hours, let minutes, _) = trigger {
                        let interval = TimeInterval(hours * 3600 + minutes * 60)

                        if let lastRun = getLastTriggerTime(for: sync.id) {
                            let timeSinceLastRun = now.timeIntervalSince(lastRun)
                            if timeSinceLastRun >= interval {
                                let isRunning = await MainActor.run {
                                    activeExecutions.contains(where: { $0.syncId == sync.id })
                                }
                                if !isRunning {
                                    print("🔄 Background refresh: Running sync '\(sync.name)'")
                                    await executeSync(sync, triggeredBy: trigger)
                                    ranAnySync = true
                                    break // Only run one sync per refresh
                                }
                            }
                        }
                    }
                }

                if ranAnySync {
                    break
                }
            }
        }

        // Set up expiration handler IMMEDIATELY
        task.expirationHandler = {
            print("⚠️ Background refresh task expired, canceling...")
            workTask.cancel()
        }

        // Wait for work to complete or cancellation
        let result = await workTask.result

        // Mark task as complete based on result
        switch result {
        case .success:
            task.setTaskCompleted(success: true)
            print("✅ Background refresh task completed")
        case .failure:
            task.setTaskCompleted(success: false)
            print("❌ Background refresh task failed")
        }
    }

}
#endif

// MARK: - PHPhotoLibraryChangeObserver (macOS)

#if os(macOS)
extension ScheduledSyncManager: PHPhotoLibraryChangeObserver {
    /// Called by PhotoKit whenever the Photos library changes (imports, edits, deletes, etc.).
    /// Extracts the specific inserted/changed asset identifiers from the change and triggers
    /// targeted Photos Backup syncs for only those assets instead of a full library scan.
    func photoLibraryDidChange(_ changeInstance: PHChange) {
        Task { @MainActor in
            let photosBackupSyncs = scheduledSyncs.filter { sync in
                sync.isEnabled &&
                sync.syncType == .photosBackup &&
                sync.triggers.contains(.fileChange)
            }
            guard !photosBackupSyncs.isEmpty else { return }

            // Diff the change against our stored fetch result to find exactly which
            // assets were added or modified. Update the stored result for next time.
            var changedIdentifiers: Set<String> = []
            if let fetchResult = photosAllAssetsFetchResult,
               let details = changeInstance.changeDetails(for: fetchResult) {
                photosAllAssetsFetchResult = details.fetchResultAfterChanges
                for asset in details.insertedObjects { changedIdentifiers.insert(asset.localIdentifier) }
                for asset in details.changedObjects  { changedIdentifiers.insert(asset.localIdentifier) }
            } else {
                // No prior fetch result or no details — update snapshot and fall back to full sync
                photosAllAssetsFetchResult = PHAsset.fetchAssets(with: nil)
            }

            for sync in photosBackupSyncs {
                guard !isScheduledSyncInFlight(sync.id) else {
                    print("📷 Photos library changed for '\(sync.name)' but sync already in flight, skipping")
                    continue
                }
                if changedIdentifiers.isEmpty {
                    // No net-new or edited assets (e.g. metadata-only or deletion-only change).
                    // Deletions are handled by the periodic full sync when photosyncDeletions is on.
                    print("📷 Photos library changed for '\(sync.name)' — no new/edited assets, skipping targeted sync")
                    continue
                }
                print("📷 Photos library changed, \(changedIdentifiers.count) asset(s) affected — triggering targeted backup '\(sync.name)'")
                let ids = changedIdentifiers
                Task { await self.executeTargetedPhotosSync(sync, changedIdentifiers: ids) }
            }
        }
    }
}
#endif
