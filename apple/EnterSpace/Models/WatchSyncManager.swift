//
//  WatchSyncManager.swift
//  Enter Space
//
//  Phone-side orchestrator for "Sync to Watch":
//    - owns the encrypted selection registry + uploaded-item index
//      (WatchSyncStore) and the ciphertext blob cache,
//    - selections ride on Keep Offline pins — "Sync to Watch" pins the
//      folder first if needed, then the pin's encrypted mirror is the
//      transcode source (nothing is downloaded twice),
//    - runs WatchSyncEngine passes: transcode → encrypt → upload to the
//      user's private CloudKit database (primary transport, watch
//      fetches phone-free),
//    - WatchConnectivity (iOS only): pushes the media key + manifest
//      rev as applicationContext seed and serves manifest/blob requests
//      when the watch prefers the local hop. (The old "stream originals
//      from the phone" path was removed per user decision — the synced,
//      transcoded library is the watch experience.)
//
//  Privacy: every byte leaving this device for the watch pipeline is
//  AES-GCM ciphertext under the watch media key (iCloud-Keychain-
//  synchronized; see WatchMediaKeyStore). The blob cache holds only
//  ciphertext. Nothing here touches Spotlight.
//

import Foundation
import Combine
import CryptoKit
import OSLog
#if os(iOS)
import UIKit
#endif
#if canImport(WatchConnectivity)
import WatchConnectivity
#endif

extension Notification.Name {
    /// Posted after any watch-sync selection change or finished pass.
    static let watchSyncChanged = Notification.Name("EnterSpaceWatchSyncChanged")
}

/// The slice of the Keep Offline pin manager Sync to Watch uses (it pins a
/// folder first so its encrypted mirror becomes the transcode source).
/// `OfflinePinManager` conforms; unit tests substitute a fake that never
/// touches the pin registry.
@MainActor
protocol WatchSyncPinning: AnyObject {
    var lastPinError: String? { get }
    func pinCovering(remote: String, path: String) -> OfflinePin?
    @discardableResult
    func pin(remote: String, path: String, wifiOnly: Bool) -> OfflinePin?
    /// Keep single files offline; returns the paths newly pinned.
    @discardableResult
    func pinFiles(remote: String, paths: [String], wifiOnly: Bool) -> [String]
    func unpinFiles(remote: String, paths: [String])
}

extension WatchSyncPinning {
    @discardableResult
    func pinFiles(remote: String, paths: [String], wifiOnly: Bool) -> [String] {
        paths.filter { pinCovering(remote: remote, path: $0) == nil && pin(remote: remote, path: $0, wifiOnly: wifiOnly) != nil }
    }
    func unpinFiles(remote: String, paths: [String]) {}
}

extension OfflinePinManager: WatchSyncPinning {}

@MainActor
final class WatchSyncManager: NSObject, ObservableObject {

    static let shared = WatchSyncManager()

    private static let logger = os.Logger(subsystem: "com.blainemiller.ReSpace", category: "WatchSync")
    /// Dedicated device-trace logger for the on-device "Sync to Watch"
    /// path (option-pick → startOptimizePass → syncNow → engine → WC send).
    /// Logged at .notice/.error so it survives in RELEASE — the round-9
    /// device capture filters to JUST this category to see why nothing
    /// happens after the media-type pick.
    static let traceLogger = os.Logger(subsystem: "com.blainemiller.ReSpace", category: "watchSync")

    @Published private(set) var selections: [WatchSyncSelection] = []
    @Published private(set) var isSyncing = false
    @Published private(set) var lastSyncDate: Date?
    @Published private(set) var lastErrorMessage: String?
    @Published private(set) var publishedItemCount = 0
    @Published private(set) var publishedEncryptedBytes: Int64 = 0
    /// Live upload progress for the in-flight pass (items completed /
    /// items to upload) — drives the determinate bar in the Apple Watch
    /// settings section. nil while idle or before the plan is known.
    @Published private(set) var syncProgress: WatchSyncProgress?

    /// LIVE per-selection rollup for the in-flight pass: selection id →
    /// (items published, encrypted bytes, lastUpdated). The Apple Watch
    /// settings row reads these so each folder's item count + size + sync
    /// time CLIMB as items land one-by-one during a pass, instead of jumping
    /// only at the end (the persisted `WatchSyncSelection.itemCount`/
    /// `encryptedBytes`/`lastSyncedDate` are still written accurately at pass
    /// end). Populated from the engine's `onItemPublished` running rollup,
    /// THROTTLED to avoid flooding the main actor; cleared at pass start.
    @Published private(set) var liveSelectionRollups: [UUID: LiveSelectionRollup] = [:]

    struct LiveSelectionRollup: Equatable {
        var items: Int
        var bytes: Int64
        var lastUpdated: Date
    }

    /// Throttle gate for `liveSelectionRollups` so a fast item-publish stream
    /// doesn't invalidate the settings list on every single item. Mirrors the
    /// OfflinePinManager progress throttle: emit the first + last, and at most
    /// ~every 0.3s in between.
    private var lastRollupPublish: Date = .distantPast

    /// LIVE Apple Watch link status, independent of the last sync pass — moves
    /// off "watch app not installed" the moment WCSession reports the watch app
    /// present/reachable (FIX 2(b), es.watch.diagnostic-stale). Updated on
    /// activation, watch-state, and reachability delegate callbacks so the
    /// settings screen reflects the watch being installed without waiting for a
    /// fresh pass. nil until the first WCSession state is known.
    @Published private(set) var watchLinkStatus: String?
    /// Ids of the items the watch says it holds. Nil until a watch app new
    /// enough to report has done so; then the app can tell "prepared for the
    /// watch" from "on the watch".
    @Published private(set) var watchHeldItems: Set<String>?

    /// On-screen diagnostic for the LAST sync pass — captures exactly why a
    /// pass did or didn't publish, so the failure point is observable in the
    /// Apple Watch settings section WITHOUT a console (round-10 user ask).
    /// Persisted across launches in UserDefaults so the last failure is still
    /// visible after the app is reopened.
    @Published private(set) var diagnostic: WatchSyncDiagnostic?

    struct WatchSyncProgress: Equatable {
        var completed: Int
        var total: Int
        var fraction: Double {
            total > 0 ? Double(completed) / Double(total) : 1
        }
    }

    /// A human-readable account of the most recent pass: where it got to and
    /// why it stopped. `headline` is the single line shown in the UI; the
    /// finer fields back the expandable detail.
    struct WatchSyncDiagnostic: Equatable, Codable {
        var date: Date
        var trigger: String
        var selectionCount: Int
        var sourceFileCount: Int          // media files found in the mirrors
        var mirroredEntryCount: Int       // ALL mirrored entries (any kind)
        var uplinkMode: String            // "iCloud" / "local-only"
        var wcState: String               // WCSession readiness summary
        var uploaded: Int
        var unchanged: Int
        var failed: Int
        var firstError: String?
        /// One-line headline for the UI, computed at capture time so the
        /// view stays dumb.
        var headline: String
        /// true when the pass genuinely published something (or had nothing
        /// new to do but a non-empty library); drives icon color.
        var isHealthy: Bool

        static let storageKey = "watchSync.lastDiagnostic.v1"
    }

    /// Optional external progress observer (build-854 #3): the
    /// continued-processing BG task installs this to forward optimize
    /// progress to the system progress pill. nil otherwise.
    var onProgress: ((_ completed: Int, _ total: Int) -> Void)?

    private var store: WatchSyncStore?
    /// Re-sync soon after pins finish refreshing (a just-pinned folder's
    /// mirror fills in asynchronously; this picks the media up).
    private var pinsObserver: NSObjectProtocol?
    private var pendingAutoSync = false
    /// Observes ActiveUseGate so a pass deferred during foreground media/
    /// browser use resumes when that surface closes.
    private var activeUseCancellable: AnyCancellable?
    /// A pass was skipped because the user was actively using media/the
    /// browser; re-run it (preserving the trigger) when the gate clears.
    private var pendingActiveUseTrigger: String?

    #if os(iOS)
    /// Finite-runway background assertion held for the duration of a sync
    /// pass. The continued-processing task is the PREFERRED keep-alive, but
    /// its submission can be rejected (or the API absent pre-iOS 26), and the
    /// in-process pass runs regardless — without any assertion the process was
    /// suspended abruptly the moment the user backgrounded mid-transcode and
    /// then reclaimed ("the app crashed in the background"). This assertion
    /// buys the standard runway; its expiration checkpoints the pass as
    /// resumable and releases cleanly so iOS SUSPENDS instead of terminating.
    private var passBackgroundTask: UIBackgroundTaskIdentifier = .invalid

    private func beginPassBackgroundTask() {
        endPassBackgroundTask()
        passBackgroundTask = UIApplication.shared.beginBackgroundTask(withName: "WatchSyncPass") { [weak self] in
            // Documented to run on the main thread as the runway expires.
            MainActor.assumeIsolated {
                // The engine's persisted upload index IS the checkpoint —
                // mark the pass resumable so the next foreground re-runs the
                // remainder (resumeIfNeeded), then drop the assertion so the
                // process suspends cleanly mid-pass rather than being killed.
                WatchOptimizeBackgroundRunner.optimizeResumeNeeded = true
                Self.traceLogger.notice("⏸️ watch-sync background runway expired — checkpointed as resumable; releasing assertion")
                self?.endPassBackgroundTask()
            }
        }
    }

    private func endPassBackgroundTask() {
        guard passBackgroundTask != .invalid else { return }
        UIApplication.shared.endBackgroundTask(passBackgroundTask)
        passBackgroundTask = .invalid
    }
    #endif

    /// DIRECT-PUSH delivery ledger (PRIORITY 1): itemID → version last handed
    /// to `WCSession.transferFile`. The watch gets transcoded+encrypted media
    /// (especially video, which fails as a CKAsset download on watchOS) pushed
    /// PROACTIVELY over WatchConnectivity whenever it's reachable; this ledger
    /// makes the push idempotent (a same-version item is never re-sent). The
    /// watch's `didReceive file:` adopts each blob into the same local cache
    /// the player decrypts-on-tap and plays offline from. Persisted so a
    /// re-launched phone doesn't re-push the whole library.
    private static let deliveryLedgerKey = "watchSync.wcDeliveryLedger.v1"
    private var deliveryLedger: WatchWCDeliveryLedger = .init()

    // MARK: Paths

    static func defaultBaseDirectory() -> URL {
        let appSupport = (try? FileManager.default.url(
            for: .applicationSupportDirectory, in: .userDomainMask,
            appropriateFor: nil, create: true))
            ?? URL(fileURLWithPath: NSTemporaryDirectory())
        return appSupport.appendingPathComponent("Enter Space/WatchSync", isDirectory: true)
    }

    private let baseDirectory: URL
    /// Where the last-pass diagnostic and the WC delivery ledger persist.
    private let defaults: UserDefaults
    /// Resolves the encrypted store's key; nil = "stable KEK unavailable".
    private let kekSourceProvider: () -> EncryptedSQLiteKEKSource?
    private let pinner: WatchSyncPinning
    /// The watch media key (create == true on the phone's first pass).
    private let mediaKey: (_ create: Bool) -> SymmetricKey?
    /// The transport a pass uploads through, and whether it is the real CloudKit
    /// one (false = local-only pass, cloud copy pending).
    private let uplinkResolver: () async -> (uplink: WatchSyncUplink, cloudKitReady: Bool)
    /// Unit tests only: record requested passes in `scheduledPassTriggers`
    /// instead of running them (a real pass touches the keychain, CloudKit and
    /// the shared pin registry).
    private let recordsPassesInsteadOfRunning: Bool
    private(set) var scheduledPassTriggers: [String] = []
    private var registryURL: URL { baseDirectory.appendingPathComponent("watchsync.sqlite") }
    /// Ciphertext-only cache: uploaded blobs ("<id>.esw") + the sealed
    /// manifest ("manifest.esw"), kept for WatchConnectivity serving.
    var blobCacheDirectory: URL { baseDirectory.appendingPathComponent("blobs", isDirectory: true) }

    private static func defaultKEKSource() -> EncryptedSQLiteKEKSource? {
        // ROUND-9: same root-cause fix as the offline registry — derive the
        // watch-sync store KEK from a STABLE, app-owned secret instead of
        // the rolling `Rclone.sharedPassword`. Returns nil when the stable
        // KEK cannot be resolved so we never mint a replacement key or
        // orphan+empty-recreate the store.
        StableLocalDBKEK.durableKEKSource(for: .watchSync)
    }

    // MARK: Init

    private override convenience init() {
        self.init(baseDirectory: Self.defaultBaseDirectory(), defaults: .standard,
                  kekSourceProvider: { Self.defaultKEKSource() },
                  pinner: OfflinePinManager.shared,
                  mediaKey: { create in create ? WatchMediaKeyStore.loadOrCreateKey() : WatchMediaKeyStore.loadKey() },
                  uplinkResolver: Self.liveUplink,
                  recordsPassesInsteadOfRunning: false, live: true)
    }

    /// CloudKit when the account is usable, otherwise the local-only uplink
    /// (the pass still builds the optimized library on disk).
    private static func liveUplink() async -> (uplink: WatchSyncUplink, cloudKitReady: Bool) {
        let cloudKit = CloudKitWatchTransport()
        // Authoritative signed-in check (entitlement + account), NOT the
        // old ubiquity-token gate. On the phone this is normally true; when
        // signed out we degrade to the local-only pass (transcode + cache,
        // served over WatchConnectivity) and push to CloudKit next pass.
        if await cloudKit.accountAvailable() { return (cloudKit, true) }
        Self.logger.info("⌚️ Watch sync — CloudKit unavailable, running LOCAL transcode pass (served over WatchConnectivity)")
        return (LocalOnlyWatchUplink(), false)
    }

    #if DEBUG
    /// Unit tests only: a manager over a throwaway directory and defaults
    /// suite, with no WatchConnectivity activation, no observers, and passes
    /// recorded rather than run.
    convenience init(testingBaseDirectory: URL, defaults: UserDefaults,
                     kekSourceProvider: @escaping () -> EncryptedSQLiteKEKSource?,
                     pinner: WatchSyncPinning,
                     mediaKey: @escaping (_ create: Bool) -> SymmetricKey?,
                     uplinkResolver: @escaping () async -> (uplink: WatchSyncUplink, cloudKitReady: Bool)
                         = { (LocalOnlyWatchUplink(), false) }) {
        self.init(baseDirectory: testingBaseDirectory, defaults: defaults,
                  kekSourceProvider: kekSourceProvider, pinner: pinner,
                  mediaKey: mediaKey, uplinkResolver: uplinkResolver,
                  recordsPassesInsteadOfRunning: true, live: false)
    }
    #endif

    private init(baseDirectory: URL, defaults: UserDefaults,
                 kekSourceProvider: @escaping () -> EncryptedSQLiteKEKSource?,
                 pinner: WatchSyncPinning,
                 mediaKey: @escaping (_ create: Bool) -> SymmetricKey?,
                 uplinkResolver: @escaping () async -> (uplink: WatchSyncUplink, cloudKitReady: Bool),
                 recordsPassesInsteadOfRunning: Bool, live: Bool) {
        self.baseDirectory = baseDirectory
        self.defaults = defaults
        self.kekSourceProvider = kekSourceProvider
        self.pinner = pinner
        self.mediaKey = mediaKey
        self.uplinkResolver = uplinkResolver
        self.recordsPassesInsteadOfRunning = recordsPassesInsteadOfRunning
        super.init()
        loadPersistedDiagnostic()
        #if os(iOS)
        // The WC delivery ledger is iOS-only (the watch sync transport lives
        // behind #if os(iOS)); macOS has no watch pairing, so skip it there.
        loadDeliveryLedger()
        #endif
        loadWatchHeldItems()
        openStore()
        guard live else { return }
        #if canImport(WatchConnectivity)
        activateWCSession()
        #endif
        pinsObserver = NotificationCenter.default.addObserver(
            forName: .offlinePinsChanged, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.autoSyncAfterPinChange() }
        }
        // Resume a watch-sync pass deferred during foreground media/browser use
        // when ActiveUseGate goes inactive.
        activeUseCancellable = ActiveUseGate.shared.$isActive
            .removeDuplicates()
            .sink { [weak self] active in
                guard !active else { return }
                Task { @MainActor in self?.resumeDeferredForActiveUse() }
            }
    }

    /// Triggers that represent BACKGROUND/automatic passes — these are paused
    /// while the user is actively using media/the browser. Explicit user
    /// actions (adding/re-selecting a folder, changing filters, manual push)
    /// are NOT gated: the user asked for them right now.
    private static let backgroundTriggers: Set<String> = [
        "pins-changed", "deferred", "continued-processing", "foreground", "timer",
    ]

    /// Re-run a watch-sync pass that was deferred because the user was using
    /// media/the browser. Called when ActiveUseGate flips inactive.
    private func resumeDeferredForActiveUse() {
        guard let trigger = pendingActiveUseTrigger else { return }
        pendingActiveUseTrigger = nil
        schedulePass(trigger)
    }

    /// Run a pass in the background (or, for the test instance, just record
    /// that one was requested).
    private func schedulePass(_ trigger: String) {
        if recordsPassesInsteadOfRunning {
            scheduledPassTriggers.append(trigger)
            return
        }
        Task { @MainActor in await self.syncNow(trigger: trigger) }
    }

    private func openStore() {
        guard let kekSource = kekSourceProvider() else {
            Self.logger.error("❌ Could not open watch sync store: stable KEK unavailable — leaving watchsync.sqlite untouched")
            Self.traceLogger.error("❌ openStore() deferred: stable KEK unavailable — will not orphan or recreate")
            return
        }
        do {
            let store = try WatchSyncStore(at: registryURL, kekSource: kekSource)
            self.store = store
            self.selections = store.loadSelections()
            recomputePublishedTotals(store.loadUploads())
        } catch {
            Self.logger.error("❌ Could not open watch sync store: \(LogRedaction.text(error.localizedDescription), privacy: .public)")
            Self.traceLogger.error("❌ openStore() failed: \(LogRedaction.text(error.localizedDescription), privacy: .public)")
            // Durable index: NEVER orphan + empty-recreate. Leave an
            // unreadable file in place for a future open that recovers the
            // real KEK. Only create fresh when no file exists yet.
            if FileManager.default.fileExists(atPath: registryURL.path) {
                Self.traceLogger.error("❌ openStore() leaving unreadable watchsync.sqlite in place — not recreating empty history")
                return
            }
            if let fresh = try? WatchSyncStore(at: registryURL, kekSource: kekSource) {
                self.store = fresh
                self.selections = fresh.loadSelections()
                recomputePublishedTotals(fresh.loadUploads())
                Self.traceLogger.notice("✅ openStore() created first-ever watch-sync store")
            } else {
                Self.logger.error("❌ openStore() could not create a fresh watch-sync store either")
            }
        }
    }

    private func recomputePublishedTotals(_ uploads: [String: WatchUploadedItem]) {
        publishedItemCount = uploads.count
        publishedEncryptedBytes = uploads.values.reduce(0) { $0 + $1.entry.encryptedBytes }
    }

    // MARK: Visible diagnostic

    private func loadPersistedDiagnostic() {
        guard let data = defaults.data(forKey: WatchSyncDiagnostic.storageKey),
              let decoded = try? JSONDecoder().decode(WatchSyncDiagnostic.self, from: data) else { return }
        diagnostic = decoded
    }

    /// Record + persist the on-screen diagnostic and mirror it to the trace
    /// log so the exact same story shows on-device and in the console.
    private func setDiagnostic(_ value: WatchSyncDiagnostic) {
        diagnostic = value
        if let data = try? JSONEncoder().encode(value) {
            defaults.set(data, forKey: WatchSyncDiagnostic.storageKey)
        }
        Self.traceLogger.notice("🩺 diagnostic — \(LogRedaction.text(value.headline), privacy: .public) [src=\(value.sourceFileCount) mirror=\(value.mirroredEntryCount) uplink=\(LogRedaction.text(value.uplinkMode), privacy: .public) wc=\(LogRedaction.text(value.wcState), privacy: .public) up=\(value.uploaded) unchanged=\(value.unchanged) failed=\(value.failed)]")
        NotificationCenter.default.post(name: .watchSyncChanged, object: nil)
    }

    /// Drop the on-screen diagnostic + last-error so a NEW pass doesn't render
    /// a stale failure next to live progress (FIX 2(a), es.watch.diagnostic-stale).
    /// Clears both the in-memory value and the persisted copy so the stale pass
    /// can't reappear on the next launch either.
    private func clearDiagnostic() {
        diagnostic = nil
        lastErrorMessage = nil
        defaults.removeObject(forKey: WatchSyncDiagnostic.storageKey)
        NotificationCenter.default.post(name: .watchSyncChanged, object: nil)
    }

    // MARK: Selection CRUD

    func isSelected(remote: String, path: String) -> Bool {
        let normalized = OfflinePin.normalize(path)
        return selections.contains { !$0.isMusic && $0.remote == remote && $0.path == normalized }
    }

    // MARK: Music selections (an artist, an album or a playlist)

    /// The songs behind a music key right now, or nil when they cannot be
    /// told (the library is not loaded, or the artist / album / playlist is
    /// gone). Checked at the start of every pass so a playlist that gained a
    /// song, or an artist that gained an album, follows on the watch.
    var musicResolver: @MainActor (String) -> (title: String, files: [(remote: String, path: String)])? = { key in
        MusicWatchSync.resolve(key: key)
    }

    func isMusicSelected(_ key: String) -> Bool {
        selections.contains { $0.musicKey == key }
    }

    /// Put exactly these songs on the watch under `key`. Each song is kept
    /// offline as a single file (unless a pin already covers it), so nothing
    /// else in its folder is downloaded.
    func syncMusicToWatch(key: String, title: String, files: [(remote: String, path: String)],
                          quality: WatchSyncQuality = .balanced) {
        if store == nil { openStore() }
        guard store != nil else {
            lastErrorMessage = "Couldn’t save the watch-sync selection. Unlock the app and try again."
            return
        }
        applyMusic(key: key, title: title, files: files, quality: quality)
        NotificationCenter.default.post(name: .watchSyncChanged, object: nil)
        startOptimizePass(trigger: "selection-added")
    }

    func removeMusicFromWatch(key: String) {
        let removed = selections.filter { $0.musicKey == key }
        guard !removed.isEmpty else { return }
        for selection in removed {
            store?.deleteSelection(id: selection.id)
            selections.removeAll { $0.id == selection.id }
        }
        for selection in removed {
            releasePins(remote: selection.remote, paths: selection.ownedPinPaths ?? [])
        }
        NotificationCenter.default.post(name: .watchSyncChanged, object: nil)
        schedulePass("selection-removed")
    }

    /// Bring every music selection up to date with the library. Returns
    /// whether anything changed.
    @discardableResult
    func refreshMusicSelections() -> Bool {
        var changed = false
        for key in Set(selections.compactMap(\.musicKey)) {
            guard let current = musicResolver(key), !current.files.isEmpty else { continue }
            if applyMusic(key: key, title: current.title, files: current.files, quality: nil) { changed = true }
        }
        if changed { NotificationCenter.default.post(name: .watchSyncChanged, object: nil) }
        return changed
    }

    /// Create or update the selections of one key (one per remote), pin the
    /// songs that need it and release pins no longer needed. `quality` nil
    /// keeps an existing selection's.
    @discardableResult
    private func applyMusic(key: String, title: String, files: [(remote: String, path: String)],
                            quality: WatchSyncQuality?) -> Bool {
        var byRemote: [String: Set<String>] = [:]
        for file in files {
            let path = OfflinePin.normalize(file.path)
            if !path.isEmpty { byRemote[file.remote, default: []].insert(path) }
        }
        var changed = false
        // A remote the key no longer has songs on.
        for stale in selections where stale.musicKey == key && byRemote[stale.remote] == nil {
            store?.deleteSelection(id: stale.id)
            selections.removeAll { $0.id == stale.id }
            releasePins(remote: stale.remote, paths: stale.ownedPinPaths ?? [])
            changed = true
        }
        for remote in byRemote.keys.sorted() {
            let paths = (byRemote[remote] ?? []).sorted()
            let existing = selections.first { $0.musicKey == key && $0.remote == remote }
            if let existing, existing.files == paths, existing.title == title,
               quality == nil || quality == existing.quality {
                continue
            }
            var selection = existing ?? WatchSyncSelection(
                remote: remote, path: "",
                syncPhotos: false, syncVideos: false, syncAudio: true,
                includeSubfolders: true, quality: quality ?? .balanced, browseMode: .flat,
                musicKey: key)
            selection.title = title
            selection.path = WatchSyncSelection.commonFolder(of: paths)
            selection.files = paths
            if let quality { selection.quality = quality }

            let wanted = Set(paths)
            var owned = Set(selection.ownedPinPaths ?? [])
            let dropped = owned.subtracting(wanted)
            owned.subtract(dropped)
            owned.formUnion(pinner.pinFiles(remote: remote, paths: paths, wifiOnly: true))
            selection.ownedPinPaths = owned.sorted()

            guard store?.upsertSelection(selection) == true else {
                lastErrorMessage = "Couldn’t save the watch-sync selection. Unlock the app and try again."
                continue
            }
            if let index = selections.firstIndex(where: { $0.id == selection.id }) {
                selections[index] = selection
            } else {
                selections.append(selection)
            }
            releasePins(remote: remote, paths: Array(dropped))
            changed = true
            Self.logger.notice("⌚️ Sync to Watch: \(LogRedaction.text(key), privacy: .public) → \(paths.count) song(s) on \(LogRedaction.text(remote), privacy: .public)")
        }
        return changed
    }

    /// Where an artist, album or playlist stands on its way to the watch.
    struct MusicWatchStatus: Equatable {
        var total = 0
        /// Songs kept offline on this device (the transcode source).
        var downloaded = 0
        /// Songs whose download failed on the last try.
        var downloadFailed = 0
        /// Songs prepared and published for the watch.
        var onWatch = 0
        /// Songs the watch itself reports holding. Nil when the watch has
        /// never reported (an older watch app, or none installed).
        var received: Int?
        var isSyncing = false
        /// A song that could not be prepared, "name: reason".
        var error: String?

        enum Stage: Equatable { case downloading, sending, waitingForWatch, done, failed }

        var stage: Stage {
            if total > 0, onWatch >= total {
                return (received ?? total) >= total ? .done : .waitingForWatch
            }
            if downloaded + downloadFailed < total { return .downloading }
            if downloaded == 0 { return .failed }
            if onWatch < downloaded { return error != nil && !isSyncing ? .failed : .sending }
            return .failed // what could be downloaded is on the watch; the rest failed
        }

        /// 0…1 across both halves: downloading, then sending.
        var fraction: Double {
            guard total > 0 else { return 0 }
            guard let received else {
                return min(1, (Double(downloaded) + Double(onWatch)) / Double(total * 2))
            }
            return min(1, (Double(downloaded) + Double(onWatch) + Double(received)) / Double(total * 3))
        }
    }

    /// Nil when `key` is not synced.
    func musicStatus(key: String) -> MusicWatchStatus? {
        let mine = selections.filter { $0.musicKey == key }
        guard !mine.isEmpty else { return nil }
        var status = MusicWatchStatus(isSyncing: isSyncing)
        for selection in mine {
            let files = selection.files ?? []
            status.total += files.count
            status.downloaded += files.filter { OfflinePinManager.shared.mirroredFile(remote: selection.remote, filePath: $0) != nil }.count
            let failedPins = Set(OfflinePinManager.shared.pins
                .filter { $0.remote == selection.remote && $0.lastSyncStatus == .failed }.map(\.path))
            status.downloadFailed += files.filter { failedPins.contains($0) }.count
            status.onWatch += liveSelectionRollups[selection.id]?.items ?? selection.itemCount
            if status.error == nil, let error = selection.lastErrorMessage, !error.hasPrefix("Downloading ") {
                status.error = error
            }
        }
        status.onWatch = min(status.onWatch, status.total)
        if let held = watchHeldItems {
            status.received = mine.reduce(0) { count, selection in
                count + (selection.files ?? []).filter {
                    held.contains(WatchManifestEntry.itemID(remote: selection.remote, path: $0))
                }.count
            }
        }
        return status
    }

    private static let watchHeldItemsKey = "watchSync.watchHeldItems.v1"

    /// The watch's own report of what it holds (see `watchHeldItems`).
    func adoptWatchHeldItems(_ ids: [String]) {
        let held = Set(ids)
        guard held != watchHeldItems else { return }
        watchHeldItems = held
        UserDefaults.standard.set(ids, forKey: Self.watchHeldItemsKey)
    }

    private func loadWatchHeldItems() {
        if let ids = UserDefaults.standard.stringArray(forKey: Self.watchHeldItemsKey) {
            watchHeldItems = Set(ids)
        }
    }

    /// Where one song of a music selection stands on its way to this device.
    enum MusicFileState: Equatable { case waiting, downloading, onPhone, failed, waitingForWiFi, paused }

    static func musicFileKey(remote: String, path: String) -> String {
        remote + "\u{1F}" + OfflinePin.normalize(path)
    }

    /// The songs of `key`, in a steady order.
    func musicFiles(key: String) -> [(remote: String, path: String)] {
        selections.filter { $0.musicKey == key }
            .sorted { $0.remote < $1.remote }
            .flatMap { selection in (selection.files ?? []).map { (remote: selection.remote, path: $0) } }
    }

    /// Every song of `key` by `musicFileKey`, for the live list in the sheet.
    func musicFileStates(key: String) -> [String: MusicFileState] {
        let offline = OfflinePinManager.shared
        var pinByFile: [String: OfflinePin] = [:]
        for pin in offline.pins { pinByFile[Self.musicFileKey(remote: pin.remote, path: pin.path)] = pin }
        var states: [String: MusicFileState] = [:]
        for selection in selections where selection.musicKey == key {
            for path in selection.files ?? [] {
                let id = Self.musicFileKey(remote: selection.remote, path: path)
                if offline.mirroredFile(remote: selection.remote, filePath: path) != nil {
                    states[id] = .onPhone
                } else if let pin = pinByFile[id] {
                    if offline.syncingPinIds.contains(pin.id) {
                        states[id] = .downloading
                    } else {
                        switch pin.lastSyncStatus {
                        case .failed: states[id] = .failed
                        case .skippedNetwork: states[id] = .waitingForWiFi
                        case .paused: states[id] = .paused
                        case .syncing: states[id] = .downloading
                        case .never, .upToDate: states[id] = .waiting
                        }
                    }
                } else {
                    states[id] = .waiting
                }
            }
        }
        return states
    }

    /// What to say under a music selection whose songs are not all on this
    /// device yet (they download one after another, then the next pass sends
    /// them). Nil for folder selections and once every song is here.
    nonisolated static func pendingMusicMessage(
        for selection: WatchSyncSelection, isOffline: (String, String) -> Bool
    ) -> String? {
        guard let files = selection.files, !files.isEmpty else { return nil }
        let missing = files.filter { !isOffline(selection.remote, $0) }.count
        guard missing > 0 else { return nil }
        return "Downloading \(missing) of \(files.count) songs to this device first. They go to the watch as they arrive."
    }

    /// Give up single-file pins a music selection created. A song another
    /// music selection still lists is handed to that selection instead of
    /// being removed.
    private func releasePins(remote: String, paths: [String]) {
        var unpin: [String] = []
        for path in paths {
            if let index = selections.firstIndex(where: { $0.isMusic && $0.remote == remote && ($0.files ?? []).contains(path) }) {
                var heir = selections[index]
                if !(heir.ownedPinPaths ?? []).contains(path) {
                    heir.ownedPinPaths = ((heir.ownedPinPaths ?? []) + [path]).sorted()
                    if store?.upsertSelection(heir) == true { selections[index] = heir }
                }
            } else {
                unpin.append(path)
            }
        }
        if !unpin.isEmpty { pinner.unpinFiles(remote: remote, paths: unpin) }
    }

    /// Mark (remote, path) for watch sync. The folder is pinned for
    /// Keep Offline first when it isn't already — the encrypted mirror
    /// is the watch pipeline's source of truth.
    ///
    /// `photos`/`videos`/`audio`/`includeSubfolders`/`quality` are the
    /// media-type choices the user makes in the Sync-to-Watch prompt
    /// (build-854 #3). The defaults are the historical "sync everything,
    /// recursively, balanced" behavior so existing callers (and the
    /// auto-pin re-runs) are unchanged. The watch pipeline is media-only
    /// (it transcodes photos/videos/audio); the `includeSubfolders` flag
    /// is honored RECURSIVELY by the engine when true.
    @discardableResult
    func syncToWatch(
        remote: String,
        path: String,
        photos: Bool = true,
        videos: Bool = true,
        audio: Bool = true,
        includeSubfolders: Bool = true,
        quality: WatchSyncQuality = .balanced,
        browseMode: WatchFolderBrowseMode = .flat
    ) -> WatchSyncSelection? {
        let normalized = OfflinePin.normalize(path)
        if let existing = selections.first(where: { !$0.isMusic && $0.remote == remote && $0.path == normalized }) {
            // Already selected — re-run the pass so an existing selection
            // that previously published nothing (mirror was still
            // downloading) gets another chance instead of silently
            // returning. This is the build-865 "Start Syncing is a no-op
            // on an already-marked folder" fix.
            Self.traceLogger.notice("⌚️ syncToWatch — selection already exists for \(LogRedaction.name(existing.locationDescription), privacy: .public); re-running pass")
            startOptimizePass(trigger: "selection-reselected")
            return existing
        }
        // ROUND-12 DEVICE FIX — PERSIST THE SELECTION FIRST, unconditionally.
        //
        // Build 864 ordered this pin-first, persist-second, with an early
        // `return nil` if either the pin() OR the store upsert failed. On
        // the user's REAL rclone content that early-return was the
        // "SAVE IS A NO-OP" bug: when the folder couldn't be pinned
        // synchronously (huge folder, transient registry/key state, or an
        // ancestor pin race) the method bailed BEFORE appending anything,
        // so the selection never stuck, the Apple Watch settings list stayed
        // empty, and no pass ever ran. The selection registry is the source
        // of truth the engine enumerates from, so it MUST persist whether or
        // not the pin lands this instant — the offlinePinsChanged observer
        // (and the explicit pass below) pick the media up once the mirror
        // fills in.
        if store == nil {
            // The store can fail to open at launch (the rolling app password
            // may not be available yet during early startup) and was never
            // retried — the toggle then silently did nothing. Retry on demand.
            Self.logger.notice("⌚️ Watch sync store not open — retrying before selection add")
            openStore()
        }
        let selection = WatchSyncSelection(
            remote: remote, path: normalized,
            syncPhotos: photos, syncVideos: videos, syncAudio: audio,
            includeSubfolders: includeSubfolders, quality: quality,
            browseMode: browseMode
        )
        Self.logger.notice("⌚️ Sync to Watch prompt → photos=\(photos) videos=\(videos) audio=\(audio) subfolders=\(includeSubfolders) quality=\(LogRedaction.text(quality.rawValue), privacy: .public)")
        guard store?.upsertSelection(selection) == true else {
            Self.logger.error("❌ Sync to Watch: could not persist selection for \(LogRedaction.text(remote), privacy: .public):\(LogRedaction.text(normalized), privacy: .public)")
            Self.traceLogger.error("❌ syncToWatch — upsertSelection FAILED (store nil or DB write failed). Selection NOT saved.")
            // Never a silent no-op: surface why the save didn't stick.
            lastErrorMessage = "Couldn’t save the watch-sync selection. Unlock the app and try again."
            setDiagnostic(WatchSyncDiagnostic(
                date: Date(), trigger: "selection-add", selectionCount: selections.count,
                sourceFileCount: 0, mirroredEntryCount: 0,
                uplinkMode: "—", wcState: wcStateSummary(),
                uploaded: 0, unchanged: 0, failed: 0,
                firstError: "watch-sync database write failed",
                headline: "Couldn’t save the folder for watch sync (encrypted database write failed). Try again.",
                isHealthy: false))
            return nil
        }
        // Selection is now durable. Publish it to the UI immediately so the
        // Apple Watch settings list reflects it even before the mirror lands.
        selections.append(selection)
        NotificationCenter.default.post(name: .watchSyncChanged, object: nil)
        Self.logger.notice("⌚️ Sync to Watch: added \(LogRedaction.name(selection.locationDescription), privacy: .public)")

        // NOW ensure the Keep Offline mirror exists — the transcode source.
        // This is best-effort: a pin failure no longer discards the saved
        // selection; the pass below + the offlinePinsChanged observer will
        // pick the media up once any covering pin's mirror fills in.
        if pinner.pinCovering(remote: remote, path: normalized) == nil {
            if pinner.pin(remote: remote, path: normalized, wifiOnly: true) == nil {
                let reason = pinner.lastPinError
                Self.logger.error("❌ Sync to Watch: could not pin \(LogRedaction.text(remote), privacy: .public):\(LogRedaction.text(normalized), privacy: .public) — selection KEPT")
                Self.traceLogger.error("⚠️ syncToWatch — pin() failed but selection is saved; \(LogRedaction.text(reason ?? "no reason"), privacy: .public). Pass will publish 0 until a mirror covers it.")
                lastErrorMessage = reason ?? "Couldn’t start the offline mirror for this folder; watch sync will resume once it’s available."
            }
        }
        startOptimizePass(trigger: "selection-added")
        return selection
    }

    /// Kick off the optimize/transcode pass for the current selections.
    ///
    /// ROUND-8 DEVICE FIX: the pass now ALWAYS starts in-process
    /// immediately, and the `BGContinuedProcessingTask` is submitted only
    /// as a keep-alive WRAPPER so the work survives the user leaving the
    /// app. Previously, when `requestOptimizePass` returned true we
    /// `return`ed and relied SOLELY on the continued-processing launch
    /// handler to drive `syncNow`. But `submit()` can SUCCEED (request
    /// accepted) while the task's launch handler never actually fires
    /// (system declines to schedule it: nearby-watch absent, low power,
    /// pill dismissed, etc.). The result was the exact device symptom the
    /// user reported — pick media types, tap Start Syncing, and NOTHING
    /// runs and NOTHING shows. By always running in-process, the
    /// transcode→encrypt→cache pipeline (and its progress) is guaranteed;
    /// `syncNow`'s `!isSyncing` guard coalesces the BG handler's later
    /// `syncNow` so there is no double-work.
    func startOptimizePass(trigger: String) {
        Self.logger.notice("⌚️ startOptimizePass(\(LogRedaction.text(trigger), privacy: .public)) — starting in-process pass now (BG keep-alive submitted alongside)")
        Self.traceLogger.notice("➡️ startOptimizePass(\(LogRedaction.text(trigger), privacy: .public)) — selections=\(self.selections.count) store=\(self.store != nil); dispatching in-process syncNow")
        #if os(iOS)
        // Best-effort: keep the in-process work alive past foreground.
        // Failure/rejection is fine — the in-process Task below does the
        // real work regardless.
        if !recordsPassesInsteadOfRunning {
            WatchOptimizeBackgroundRunner.requestOptimizePass(trigger: trigger)
        }
        #endif
        #if os(iOS)
        if !recordsPassesInsteadOfRunning {
            Task { @MainActor in
                await self.syncNow(trigger: trigger)
                WatchOptimizeBackgroundRunner.passFinishedInProcess()
            }
            return
        }
        #endif
        schedulePass(trigger)
    }

    /// Remove the selection; the next pass deletes its items from
    /// CloudKit and the watch prunes them off the manifest. The Keep
    /// Offline pin is left alone (it predates / outlives watch sync).
    func removeFromWatch(remote: String, path: String) {
        let normalized = OfflinePin.normalize(path)
        guard let index = selections.firstIndex(where: { !$0.isMusic && $0.remote == remote && $0.path == normalized }) else { return }
        let selection = selections[index]
        store?.deleteSelection(id: selection.id)
        selections.remove(at: index)
        NotificationCenter.default.post(name: .watchSyncChanged, object: nil)
        Self.logger.notice("⌚️ Sync to Watch: removed \(LogRedaction.name(selection.locationDescription), privacy: .public)")
        schedulePass("selection-removed")
    }

    func removeSelection(id: UUID) {
        guard let selection = selections.first(where: { $0.id == id }) else { return }
        if let key = selection.musicKey {
            removeMusicFromWatch(key: key)
            return
        }
        removeFromWatch(remote: selection.remote, path: selection.path)
    }

    /// Persist edited SYNC FILTERS (media kinds, size cap, subfolders,
    /// quality) for a selection and re-run the pass — the reconciler
    /// removes now-excluded items and uploads newly included ones.
    func updateSelection(_ selection: WatchSyncSelection) {
        guard let index = selections.firstIndex(where: { $0.id == selection.id }) else { return }
        guard store?.upsertSelection(selection) == true else { return }
        selections[index] = selection
        NotificationCenter.default.post(name: .watchSyncChanged, object: nil)
        schedulePass("filters-changed")
    }

    // MARK: Sync pass

    private func autoSyncAfterPinChange() {
        guard !selections.isEmpty, !isSyncing else {
            pendingAutoSync = !selections.isEmpty && isSyncing
            return
        }
        schedulePass("pins-changed")
    }

    func syncNow(trigger: String) async {
        guard FreeAccess.automationAllowed else { return }
        Self.logger.notice("⌚️ syncNow(\(LogRedaction.text(trigger), privacy: .public)) entry — isSyncing=\(self.isSyncing) selections=\(self.selections.count) store=\(self.store != nil)")
        Self.traceLogger.notice("➡️ syncNow(\(LogRedaction.text(trigger), privacy: .public)) entry — isSyncing=\(self.isSyncing) selections=\(self.selections.count) store=\(self.store != nil)")
        guard !isSyncing else {
            Self.logger.notice("⌚️ syncNow — already syncing, coalescing")
            Self.traceLogger.notice("⏳ syncNow GUARD — already syncing, coalescing this trigger")
            return
        }
        guard !selections.isEmpty else {
            // Not an early-return bug per se, but make the "nothing to do"
            // case explicit on device so an empty selection list isn't
            // mistaken for a silent failure deeper in the pipeline.
            Self.traceLogger.notice("ℹ️ syncNow — no selections to sync (nothing was picked / selection didn't persist)")
            // B2: if the LAST synced folder was just removed, the watch must
            // SHRINK to empty. Publish an EMPTY manifest (rev bumped) + prune
            // every uploaded row, cached blob, and ledger entry, so the watch's
            // next refresh drops all media. Without this the watch kept showing
            // the old library after the user unsynced everything.
            if trigger == "selection-removed", let store, !store.loadUploads().isEmpty {
                await publishEmptyManifestAndPrune(store: store)
            }
            setDiagnostic(WatchSyncDiagnostic(
                date: Date(), trigger: trigger, selectionCount: 0,
                sourceFileCount: 0, mirroredEntryCount: 0,
                uplinkMode: "—", wcState: wcStateSummary(),
                uploaded: 0, unchanged: 0, failed: 0, firstError: nil,
                headline: "No folders are marked Sync to Watch yet.",
                isHealthy: false))
            return
        }
        // ACTIVE-USE GATE: a watch sync pass transcodes + encrypts media, which
        // is memory-heavy. Don't run an automatic/background pass while the user
        // is playing media or browsing in the in-app browser — defer it and
        // resume when that surface closes (resumeDeferredForActiveUse). Explicit
        // user actions (selection-added, filters-changed, manual push, …) are
        // not background triggers and proceed.
        if Self.backgroundTriggers.contains(trigger), ActiveUseGate.shared.isActive {
            pendingActiveUseTrigger = trigger
            Self.traceLogger.notice("⏸️ syncNow(\(LogRedaction.text(trigger), privacy: .public)) DEFERRED — user is using media/browser; will resume when that surface closes")
            return
        }

        // Store can fail to open at launch if the rolling app password
        // wasn't available yet — retry on demand so the pass isn't a
        // silent no-op (mirrors the OfflinePinManager / selection-add fix).
        if store == nil {
            Self.logger.notice("⌚️ syncNow — store nil, retrying openStore()")
            openStore()
        }
        guard let store else {
            Self.logger.error("⌚️ syncNow ABORT — watch sync store could not be opened (encryption locked / password unavailable)")
            Self.traceLogger.error("❌ syncNow ABORT — watch-sync store nil after retry (DB-open/key failure). Round-9 stable-KEK fix should prevent this.")
            lastErrorMessage = "Couldn’t open the watch-sync database. Please try again."
            setDiagnostic(WatchSyncDiagnostic(
                date: Date(), trigger: trigger, selectionCount: selections.count,
                sourceFileCount: 0, mirroredEntryCount: 0,
                uplinkMode: "—", wcState: wcStateSummary(),
                uploaded: 0, unchanged: 0, failed: 0,
                firstError: "watch-sync database could not be opened",
                headline: "Couldn’t open the watch-sync database (encryption locked). Unlock the app and try again.",
                isHealthy: false))
            return
        }
        guard let key = mediaKey(true) else {
            Self.logger.error("⌚️ syncNow ABORT — watch media key could not be created in the Keychain")
            Self.traceLogger.error("❌ syncNow ABORT — watch media key could not be created in the Keychain")
            lastErrorMessage = "Could not create the watch media key in the Keychain."
            setDiagnostic(WatchSyncDiagnostic(
                date: Date(), trigger: trigger, selectionCount: selections.count,
                sourceFileCount: 0, mirroredEntryCount: 0,
                uplinkMode: "—", wcState: wcStateSummary(),
                uploaded: 0, unchanged: 0, failed: 0,
                firstError: "watch media key unavailable",
                headline: "Couldn’t create the watch media key in the Keychain.",
                isHealthy: false))
            return
        }
        // CloudKit is the PRIMARY transport (watch pulls phone-free), but
        // it is NOT a prerequisite for doing the work. When iCloud is
        // unavailable (simulator, signed-out, or missing entitlement) we
        // must still run the real transcode/encrypt/cache pipeline — the
        // optimized library is built on disk and served to a nearby watch
        // over WatchConnectivity, and the CloudKit push happens on the
        // next pass once signed in. Build-852..855 bug: this method
        // hard-returned here, so "Sync to Watch" did NOTHING on any device
        // without iCloud (and surfaced no progress).
        let (uplink, cloudKitReady) = await uplinkResolver()

        // NOTE: this pass runs CONCURRENTLY with the offline mirror sync and
        // Spotlight indexing again. The earlier hard serialization (a shared
        // gate) prevented the OOM but also blocked watch sync from running while
        // a long offline/Spotlight pass held the gate — items never reached the
        // watch. The real OOM cause (async-loop autorelease accumulation) is now
        // fixed with per-item autoreleasepool drains in the transcoder, so each
        // pass holds only one media item in flight. Memory stays bounded; the
        // per-item BackgroundMemory.underPressure backoff inside the upload loop
        // is the adaptive guard if the system does get tight.

        // An artist that gained an album, a playlist that gained a song.
        refreshMusicSelections()

        isSyncing = true
        #if os(iOS)
        // Hold a finite background runway for the whole pass so the user
        // leaving the app mid-transcode suspends the work cleanly (and
        // checkpoints it) instead of getting the process reclaimed.
        beginPassBackgroundTask()
        #endif
        lastErrorMessage = nil
        syncProgress = nil
        // Start the live per-folder breakdown from a clean slate; the engine's
        // per-item publishes refill it as items land (throttled below).
        liveSelectionRollups = [:]
        lastRollupPublish = .distantPast
        // FIX 2(a) — diagnostic-stale: clear the LAST pass's diagnostic the
        // instant a NEW pass starts, so the settings screen never shows a stale
        // 2h-old orange failure next to a live "Syncing N of M" bar. A fresh
        // diagnostic is set at the end of this pass (success or failure).
        clearDiagnostic()
        defer {
            isSyncing = false
            #if os(iOS)
            endPassBackgroundTask()
            #endif
            syncProgress = nil
            // Drop the live rollup overlay; the rows fall back to the accurate
            // persisted per-selection values written at the end of this pass.
            liveSelectionRollups = [:]
            NotificationCenter.default.post(name: .watchSyncChanged, object: nil)
        }
        Self.logger.info("⌚️ Watch sync pass starting (\(LogRedaction.text(trigger), privacy: .public)) — \(self.selections.count) selection(s)")

        var engine = WatchSyncEngine(
            uplink: uplink,
            key: key,
            transcoder: WatchMediaTranscoder(),
            screenClass: Self.pairedScreenClass(),
            blobCacheDirectory: blobCacheDirectory,
            isFavorite: { remote, path in
                let normalized = OfflinePin.normalize(path)
                return FavoritesManager.shared.favorites.contains {
                    $0.remoteName == remote && OfflinePin.normalize($0.path) == normalized
                }
            },
            // Mirror the shared-surface hidden model onto the watch: an item
            // whose source remote is hidden on the phone is tagged hidden in
            // the manifest so the watch app excludes it by default.
            //
            // PRIORITY 2 FIX: use the PREVIEW-MODE-INDEPENDENT membership check.
            // The old `SharedData.isRemoteHidden` returns FALSE whenever preview/
            // developer mode is on — which is precisely the state the user is in
            // while browsing a hidden folder to sync it — so every entry was
            // tagged hidden=false and no gating could ever work. We also fold in
            // the SEPARATE "hidden from TV/watch" flag (FavoritesManager), which
            // the prior closure ignored entirely. Either kind of hidden-source
            // remote now yields hidden=true on every resulting manifest entry.
            isRemoteHidden: { remote in
                SharedData.isRemoteHiddenSource(remote)
                    || FavoritesManager.shared.isRemoteHiddenFromTV(remote)
            }
        )
        // Music playlists ride in the manifest, cut down to the songs that are
        // actually going to the watch, so the watch can list them as playlists.
        engine.playlists = { entries in
            await MainActor.run {
                let library = MusicLibrary.shared
                let lists = library.smartPlaylists.map { (id: $0.id, name: $0.name, tracks: $0.tracks, automatic: true) }
                    + library.playlists.map { (id: $0.id, name: $0.name, tracks: library.tracks(in: $0), automatic: false) }
                return WatchMusicPlaylists.build(lists, entries: entries)
            }
        }
        engine.albumCover = { remote, path in
            await MusicLibrary.shared.watchCover(remote: remote, path: path)
        }
        // Trace the SOURCE enumeration up front — this reads from the
        // Keep Offline mirrors, so if bug #1 (offline DB couldn't open)
        // is in play the source is empty and the whole pass produces
        // nothing. Logging the count here pinpoints that case on device.
        var sourceFileCount = 0   // mirrored files of any kind under the selections
        var sourceMediaCount = 0  // of those, ones that are photo/video/audio
        for selection in selections {
            let mirrored = selection.files.map { listed in
                listed.compactMap { OfflinePinManager.shared.mirroredFile(remote: selection.remote, filePath: $0) }
            } ?? OfflinePinManager.shared.mirroredFiles(
                remote: selection.remote, underPath: selection.path)
            let media = mirrored.filter {
                $0.fileType == .image || $0.fileType == .video || $0.fileType == .audio
            }
            sourceFileCount += mirrored.count
            sourceMediaCount += media.count
            Self.traceLogger.notice("📂 syncNow source — \(LogRedaction.name(selection.locationDescription), privacy: .public): \(mirrored.count) mirrored file(s), \(media.count) media available to transcode")
        }
        if sourceFileCount == 0 {
            Self.traceLogger.error("⚠️ syncNow — 0 mirrored source files across \(self.selections.count) selection(s). The pin mirror is empty (still downloading, or the offline DB couldn't open). Nothing to optimize this pass.")
        } else if sourceMediaCount == 0 {
            Self.traceLogger.error("⚠️ syncNow — \(sourceFileCount) mirrored file(s) but 0 are photo/video/audio. The watch pipeline is media-only; this folder has no syncable media.")
        }

        let result = await engine.sync(
            selections: selections,
            source: OfflineMirrorSourceReader(),
            previousUploads: store.loadUploads(),
            previousRev: store.manifestRev,
            progress: { [self] completed, total in
                Task { @MainActor [weak self] in
                    self?.syncProgress = WatchSyncProgress(completed: completed, total: total)
                    // Forward to the continued-processing BG task's pill, if armed.
                    self?.onProgress?(completed, total)
                }
            },
            // FIX 1 — incremental "one by one" publish, now O(1) per item:
            // durability is the per-item row upsert below; the full manifest
            // republish is DEBOUNCED inside the engine (WatchSyncPublishPolicy),
            // which also caches the sealed manifest bytes it uploaded — so this
            // side never re-encodes, re-encrypts, or re-upserts the whole
            // library per landed item (the old O(N²)-over-a-big-pass cost).
            onItemUploaded: { item in
                // Persist the ONE new row the moment its media is on the
                // transport (store is thread-safe; called from the engine's
                // context). A crash mid-pass resumes with this item counted
                // as uploaded instead of re-transcoding it.
                store.upsertUpload(item)
            },
            onItemPublished: { [self] rev, published, liveRollup in
                // Durable rev advance first (thread-safe store), then hop to
                // the main actor with only the small values the UI needs.
                store.setManifestRev(rev)
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.publishedItemCount = published.items
                    self.publishedEncryptedBytes = published.bytes
                    // LIVE per-folder breakdown: push the running per-selection
                    // rollup into the @Published overlay the rows read, so each
                    // folder's item count + size + sync time climb during the
                    // pass. THROTTLED to ~one update / 0.3s to keep a fast
                    // publish stream from flooding the main actor / settings list.
                    let now = Date()
                    if now.timeIntervalSince(self.lastRollupPublish) >= 0.3 {
                        self.lastRollupPublish = now
                        self.liveSelectionRollups = liveRollup.mapValues {
                            LiveSelectionRollup(items: $0.items, bytes: $0.bytes, lastUpdated: now)
                        }
                    }
                    NotificationCenter.default.post(name: .watchSyncChanged, object: nil)
                }
            }
        )

        // Persist the new uploaded index.
        let previous = store.loadUploads()
        for id in previous.keys where result.uploadedIndex[id] == nil {
            store.deleteUpload(itemId: id)
        }
        for item in result.uploadedIndex.values {
            store.upsertUpload(item)
        }
        if let manifest = result.manifest {
            store.setManifestRev(manifest.rev)
            // No sealed-manifest write here: the engine cached the exact bytes
            // of its last successful publish at blobCacheDirectory/manifest.esw.
        }
        recomputePublishedTotals(result.uploadedIndex)

        // Per-selection rollups + status.
        lastSyncDate = Date()
        if result.failed > 0 {
            lastErrorMessage = result.firstError
        } else if !cloudKitReady && result.uploaded + result.unchanged > 0 {
            // Local-only pass succeeded: the optimized media is on disk and
            // serveable to a nearby watch; only the cloud copy is pending.
            lastErrorMessage = "Optimized \(result.uploaded + result.unchanged) item(s) for your watch. Sign in to iCloud to sync them when your watch is away from this \(Self.deviceNoun)."
        }
        for index in selections.indices {
            let roll = result.perSelection[selections[index].id] ?? (0, 0)
            selections[index].itemCount = roll.items
            selections[index].encryptedBytes = roll.bytes
            selections[index].lastSyncedDate = Date()
            selections[index].lastErrorMessage = result.selectionErrors[selections[index].id]
                ?? Self.pendingMusicMessage(for: selections[index]) { remote, path in
                    OfflinePinManager.shared.mirroredFile(remote: remote, filePath: path) != nil
                }
            store.upsertSelection(selections[index])
        }
        Self.logger.notice("⌚️ Watch sync: \(result.uploaded) uploaded, \(result.deleted) deleted, \(result.unchanged) unchanged, \(result.failed) failed (rev \(result.manifest?.rev ?? -1))")
        Self.traceLogger.notice("📦 syncNow engine done — uploaded=\(result.uploaded) unchanged=\(result.unchanged) deleted=\(result.deleted) failed=\(result.failed) firstError=\(LogRedaction.text(result.firstError ?? "nil"), privacy: .public)")

        // Visible diagnostic: explain on-screen exactly where the pass landed.
        let published = result.uploaded + result.unchanged
        refreshWatchLinkStatus()
        let wc = wcStateSummary()
        let uplinkMode = cloudKitReady ? "iCloud" : "local-only"
        let headline: String
        let healthy: Bool
        if sourceFileCount == 0 {
            headline = "0 source files — the offline mirror for the synced folder is empty (still downloading, or it has no files). Make sure Keep Offline finished, then Sync Now."
            healthy = false
        } else if sourceMediaCount == 0 {
            headline = "\(sourceFileCount) offline file(s), but none are photos, videos, or audio. The watch only syncs media — pick a folder with media or adjust the media-type filters."
            healthy = false
        } else if result.failed > 0 && published == 0 {
            headline = "All \(result.failed) item(s) failed: \(result.firstError ?? "unknown error")."
            healthy = false
        } else if published == 0 {
            headline = "Found \(sourceMediaCount) media file(s) but published 0 — \(result.firstError ?? "the media-type or size filters excluded everything")."
            healthy = false
        } else if !cloudKitReady {
            headline = "Optimized \(published) item(s) on this device. Sign in to iCloud to deliver them to the watch when it’s away."
            healthy = true
        } else {
            headline = "Published \(published) item(s) to your watch via iCloud (\(result.uploaded) new, \(result.unchanged) unchanged)."
            healthy = true
        }
        setDiagnostic(WatchSyncDiagnostic(
            date: Date(), trigger: trigger, selectionCount: selections.count,
            sourceFileCount: sourceMediaCount, mirroredEntryCount: sourceFileCount,
            uplinkMode: uplinkMode, wcState: wc,
            uploaded: result.uploaded, unchanged: result.unchanged,
            failed: result.failed, firstError: result.firstError,
            headline: headline, isHealthy: healthy))

        #if canImport(WatchConnectivity)
        pushSeedContext()
        // PRIORITY 1: proactively push every newly-cached encrypted blob to the
        // watch over WatchConnectivity so video reaches the wrist without
        // relying on the flaky watchOS CloudKit download. Idempotent + ledgered.
        pushPendingBlobsToWatch(trigger: "post-pass")
        #endif

        if pendingAutoSync {
            pendingAutoSync = false
            schedulePass("deferred")
        }
    }

    /// B2 — propagate a FULL unsync to the watch. Publishes an EMPTY manifest
    /// (rev bumped), deletes every uploaded record + cached blob from CloudKit
    /// and the phone cache, clears the delivery ledger, and bumps the WC seed so
    /// the watch refreshes to an empty library and prunes its local blobs.
    private func publishEmptyManifestAndPrune(store: WatchSyncStore) async {
        let previous = store.loadUploads()
        // Delete CloudKit copies (best-effort).
        let (uplink, cloudKitReady) = await uplinkResolver()
        if cloudKitReady {
            for id in previous.keys {
                try? await uplink.deleteItem(id: id)
            }
        }
        // Drop the phone-side rows + cached blobs.
        for id in previous.keys {
            store.deleteUpload(itemId: id)
            try? FileManager.default.removeItem(
                at: blobCacheDirectory.appendingPathComponent("\(id).esw"))
        }
        // Publish an empty, rev-bumped manifest and cache + upload it.
        let emptyManifest = WatchManifest(rev: store.manifestRev + 1, entries: [])
        store.setManifestRev(emptyManifest.rev)
        if let key = mediaKey(false),
           let data = try? WatchSyncJSON.encoder().encode(emptyManifest),
           let sealed = try? WatchMediaCrypto.encrypt(data, key: key) {
            try? FileManager.default.createDirectory(at: blobCacheDirectory, withIntermediateDirectories: true)
            try? sealed.write(to: blobCacheDirectory.appendingPathComponent("manifest.esw"))
            try? await uplink.uploadManifest(rev: emptyManifest.rev, ciphertext: sealed)
        }
        recomputePublishedTotals([:])
        #if canImport(WatchConnectivity)
        deliveryLedger = .init()
        persistDeliveryLedger()
        pushSeedContext()  // bumps wmRev → watch refreshes → pruneRemovedItems()
        #endif
        Self.traceLogger.notice("🧹 publishEmptyManifestAndPrune — published empty manifest rev \(emptyManifest.rev); watch will drop all media on next refresh")
    }

    /// Recompute + publish the LIVE Apple Watch link status from the current
    /// WCSession state (FIX 2(b)). Called on activation/watch-state/reachability
    /// changes so the link line tracks the watch app being installed and the
    /// watch becoming reachable WITHOUT waiting for the next sync pass.
    func refreshWatchLinkStatus() {
        watchLinkStatus = wcStateSummary()
    }

    /// One-line WCSession readiness summary for the visible diagnostic.
    /// "no WatchConnectivity" on platforms without it.
    private func wcStateSummary() -> String {
        #if canImport(WatchConnectivity)
        guard WCSession.isSupported() else { return "WCSession unsupported" }
        let s = WCSession.default
        if s.activationState != .activated { return "WCSession not activated" }
        if !s.isPaired { return "no watch paired" }
        if !s.isWatchAppInstalled { return "watch app not installed" }
        return s.isReachable ? "watch paired & reachable" : "watch paired (not reachable)"
        #else
        return "no WatchConnectivity"
        #endif
    }

    /// The paired watch's screen class. WatchConnectivity exposes no
    /// display metrics, so default to .regular (45/46mm — the most
    /// common panels). Photos for a compact watch are then ~10% larger
    /// than strictly needed; never smaller.
    static func pairedScreenClass() -> WatchScreenClass {
        .regular
    }

    /// "iPhone"/"iPad"/"Mac" for the local-only status string.
    private static var deviceNoun: String {
        #if os(macOS)
        return "Mac"
        #else
        return "device"
        #endif
    }

    // MARK: - WatchConnectivity (iOS only)

    #if canImport(WatchConnectivity)

    private func activateWCSession() {
        guard WCSession.isSupported() else { return }
        let session = WCSession.default
        session.delegate = self
        session.activate()
        // Seed the live link status from whatever state is already known so the
        // settings screen has something before the first delegate callback.
        refreshWatchLinkStatus()
    }

    /// Seed the watch with the media key + current manifest revision.
    /// applicationContext survives app termination and delivers on the
    /// watch's schedule — perfect for "newest state only" data.
    private func pushSeedContext() {
        let session = WCSession.default
        Self.traceLogger.notice("⌚️ pushSeedContext — activation=\(session.activationState.rawValue) paired=\(session.isPaired) watchAppInstalled=\(session.isWatchAppInstalled) reachable=\(session.isReachable)")
        guard session.activationState == .activated, session.isPaired, session.isWatchAppInstalled else {
            Self.traceLogger.error("⚠️ pushSeedContext SKIPPED — WCSession not ready (activation/paired/watch-app-installed gate). The optimized library is built on disk but the watch seed wasn't pushed; it'll deliver on the next pass when the session is ready.")
            return
        }
        var context: [String: Any] = [
            WatchSyncSchema.wcManifestRevField: store?.manifestRev ?? 0
        ]
        if let keyData = WatchMediaKeyStore.keyData() {
            context[WatchSyncSchema.wcKeyField] = keyData
        }
        do {
            try session.updateApplicationContext(context)
        } catch {
            Self.logger.error("⌚️ WC applicationContext push failed: \(LogRedaction.text(error.localizedDescription), privacy: .public)")
        }
    }

    // MARK: WC request handlers (run on MainActor)

    /// Sealed manifest bytes for a WC manifest request, if cached.
    fileprivate func cachedManifestCiphertext() -> Data? {
        try? Data(contentsOf: blobCacheDirectory.appendingPathComponent("manifest.esw"))
    }

    /// Queue a cached blob transfer for a WC item request.
    @discardableResult
    fileprivate func transferCachedBlob(id: String) -> Bool {
        let url = blobCacheDirectory.appendingPathComponent("\(id).esw")
        guard FileManager.default.fileExists(atPath: url.path) else { return false }
        let version = store?.loadUploads()[id]?.version ?? ""
        WCSession.default.transferFile(url, metadata: [
            WatchSyncSchema.wcItemIdField: id,
            WatchSyncSchema.wcVersionField: version
        ])
        deliveryLedger.markEnqueued(id: id, version: version)
        return true
    }

    /// PRIORITY 1 — PROACTIVE media push (phone → watch over WatchConnectivity).
    ///
    /// This is now the PRIMARY way the transcoded+encrypted media (especially
    /// video) reaches the watch: rather than waiting for the watch to PULL each
    /// item from CloudKit (large video CKAsset downloads are unreliable on
    /// watchOS — they stall/time out), the phone PUSHES every cached blob with
    /// `WCSession.transferFile`, which queues and delivers in the background.
    /// The watch's `didReceive file:` adopts each blob into the same local
    /// cache the player reads, so a synced video plays offline from disk.
    ///
    /// Idempotent via `deliveryLedger`: an item already handed to transferFile
    /// at its current version is skipped, so a no-change pass (or a reachability
    /// flap) never re-sends the whole library. Pruned to the current manifest
    /// so deletes drop out of the ledger.
    ///
    /// Best-effort: requires the watch app installed (transferFile queues even
    /// when not reachable this instant and delivers when it next is). CloudKit
    /// remains the phone-OFF fallback, so nothing is lost if the watch is away.
    /// MANUAL "Push to Watch now" (B1): re-push every cached blob the watch
    /// doesn't have at its current version. Surfaced as a button in the Apple
    /// Watch settings so the user can force delivery on demand rather than
    /// waiting for a pass / reachability flap.
    func pushToWatchNow() {
        pushPendingBlobsToWatch(trigger: "manual-push")
        refreshWatchLinkStatus()
    }

    /// FORCE RE-SEND (B1): clear the delivery ledger so EVERY cached blob is
    /// re-handed to `transferFile`, then push. This is the recovery for a watch
    /// that was updated/reinstalled and is missing media the ledger still marks
    /// "delivered" (the prior-version mismatch the user hit). After this the
    /// watch receives the whole library fresh over WatchConnectivity.
    func forceResendAllToWatch() {
        deliveryLedger = .init()
        persistDeliveryLedger()
        Self.traceLogger.notice("🔁 forceResendAllToWatch — delivery ledger reset; re-pushing the full cached library")
        pushPendingBlobsToWatch(trigger: "force-resend")
        refreshWatchLinkStatus()
    }

    /// Outstanding file transfers still queued on the phone side — surfaced in
    /// the settings diagnostic so the user can see a push actually fired (B1).
    var outstandingTransferCount: Int {
        #if canImport(WatchConnectivity)
        guard WCSession.isSupported() else { return 0 }
        return WCSession.default.outstandingFileTransfers.count
        #else
        return 0
        #endif
    }

    func pushPendingBlobsToWatch(trigger: String) {
        let session = WCSession.default
        guard session.activationState == .activated,
              session.isPaired, session.isWatchAppInstalled else {
            Self.traceLogger.notice("📤 pushPendingBlobsToWatch(\(LogRedaction.text(trigger), privacy: .public)) SKIPPED — watch app not installed/paired; CloudKit fallback covers phone-off delivery")
            return
        }
        guard let store else { return }
        let uploads = store.loadUploads()
        let entries = uploads.values.map(\.entry)
        let validIDs = Set(entries.map(\.id))
        deliveryLedger.prune(keepingOnly: validIDs)

        // Only blobs that actually exist on disk can be transferred. The existence
        // checks (one stat per manifest entry) ran on the main thread and stalled it
        // for over a second, so they run off it and the rest resumes on the main actor.
        let ids = entries.map(\.id)
        let cacheDir = blobCacheDirectory
        Task.detached(priority: .utility) { [weak self] in
            let cachedIDs = Set(ids.filter {
                FileManager.default.fileExists(atPath: cacheDir.appendingPathComponent("\($0).esw").path)
            })
            await self?.finishPushPendingBlobs(trigger: trigger, entries: entries, cachedIDs: cachedIDs)
        }
    }

    private func finishPushPendingBlobs(trigger: String, entries: [WatchManifestEntry], cachedIDs: Set<String>) {
        let session = WCSession.default
        // Manifest-ordered for a stable, predictable push sequence.
        let ordered = entries.sorted { ($0.folder, $0.name) < ($1.folder, $1.name) }
        let pending = WatchWCPushReconciler.pendingTransfers(
            manifestEntries: ordered,
            cachedItemIDs: cachedIDs,
            ledger: deliveryLedger
        )
        guard !pending.isEmpty else {
            Self.traceLogger.notice("📤 pushPendingBlobsToWatch(\(LogRedaction.text(trigger), privacy: .public)) — nothing new to push (\(cachedIDs.count) cached, all delivered)")
            return
        }
        Self.traceLogger.notice("📤 pushPendingBlobsToWatch(\(LogRedaction.text(trigger), privacy: .public)) — transferring \(pending.count) blob(s) over WatchConnectivity")
        for id in pending {
            transferCachedBlob(id: id)
        }
        persistDeliveryLedger()
        // Instrument: log the queue depth so the device trace shows the
        // transfers actually fired (outstandingFileTransfers > 0) — B1.
        Self.traceLogger.notice("📤 pushPendingBlobsToWatch(\(LogRedaction.text(trigger), privacy: .public)) DONE — \(session.outstandingFileTransfers.count) outstanding file transfer(s) queued")
    }

    private func loadDeliveryLedger() {
        guard let data = defaults.data(forKey: Self.deliveryLedgerKey),
              let decoded = try? JSONDecoder().decode(WatchWCDeliveryLedger.self, from: data) else { return }
        deliveryLedger = decoded
    }

    private func persistDeliveryLedger() {
        if let data = try? JSONEncoder().encode(deliveryLedger) {
            defaults.set(data, forKey: Self.deliveryLedgerKey)
        }
    }

    #endif
}

// MARK: - Mirror source adapter

/// Engine source reader backed by the Keep Offline mirrors (MainActor
/// hops happen here; the engine itself is actor-agnostic).
struct OfflineMirrorSourceReader: WatchSyncSourceReading {

    func mediaFiles(remote: String, underPath path: String) async -> [WatchSyncSourceFile] {
        await MainActor.run {
            OfflinePinManager.shared.mirroredFiles(remote: remote, underPath: path).compactMap { file in
                // Trust the RemoteFile classifier (mime + extension
                // fallback) — rclone often reports octet-stream for
                // media, so synthesize a kind-bearing mime when needed.
                let effectiveMime: String
                switch file.fileType {
                case .image: effectiveMime = file.mimeType.hasPrefix("image/") ? file.mimeType : "image/*"
                case .video: effectiveMime = file.mimeType.hasPrefix("video/") ? file.mimeType : "video/*"
                case .audio: effectiveMime = file.mimeType.hasPrefix("audio/") ? file.mimeType : "audio/*"
                default: return nil
                }
                return WatchSyncSourceFile(
                    path: file.path,
                    name: file.name,
                    size: file.size,
                    modTime: file.modTime,
                    mimeType: effectiveMime
                )
            }
        }
    }

    func sourceAvailable(remote: String, underPath path: String) async -> Bool {
        await MainActor.run {
            OfflinePinManager.shared.mirrorReadable(remote: remote, underPath: path)
        }
    }

    func mediaFiles(remote: String, files: [String]) async -> [WatchSyncSourceFile] {
        await MainActor.run {
            files.compactMap { path -> WatchSyncSourceFile? in
                guard let file = OfflinePinManager.shared.mirroredFile(remote: remote, filePath: path),
                      file.fileType == .audio else { return nil }
                return WatchSyncSourceFile(
                    path: file.path, name: file.name, size: file.size, modTime: file.modTime,
                    mimeType: file.mimeType.hasPrefix("audio/") ? file.mimeType : "audio/*")
            }
        }
    }

    /// Nothing readable although songs were asked for: the mirrors are locked
    /// or still downloading, so what is already on the watch must stay.
    func sourceAvailable(remote: String, files: [String]) async -> Bool {
        await MainActor.run {
            files.isEmpty || files.contains { OfflinePinManager.shared.mirroredFile(remote: remote, filePath: $0) != nil }
        }
    }

    func plaintextTempFile(remote: String, filePath: String) async throws -> URL {
        // Cheap pin/mirror registry lookups on the main actor…
        let handle = try await MainActor.run {
            try OfflinePinManager.shared.mirrorHandle(remote: remote, filePath: filePath)
        }
        // …then the streaming decrypt of the (possibly multi-GB) original OFF
        // the main actor. Running the whole decrypt inside MainActor.run
        // pegged the main thread for every item of a pass, so backgrounding
        // the app mid-sync tripped the scene-transition watchdog
        // (0x8badf00d) — the "crashes when it enters the background while
        // syncing to the watch". OfflineMirrorStore is internally locked, so
        // the off-main decrypt is safe by the type's own contract.
        return try handle.mirror.decryptToTemporaryFile(relPath: handle.relPath)
    }

    func plaintextData(remote: String, filePath: String, maxBytes: Int) async throws -> Data? {
        let handle = try await MainActor.run {
            try OfflinePinManager.shared.mirrorHandle(remote: remote, filePath: filePath)
        }
        var out = Data()
        var overflowed = false
        try handle.mirror.streamDecrypted(relPath: handle.relPath) { chunk in
            guard !overflowed else { return }
            if out.count + chunk.count > maxBytes {
                // Give up rather than grow: the caller only wants a header +
                // thumbnail, and an original this big is not worth buffering.
                overflowed = true
                out.removeAll(keepingCapacity: false)
                return
            }
            out.append(chunk)
        }
        return overflowed ? nil : out
    }
}

// MARK: - WCSessionDelegate

#if canImport(WatchConnectivity)
extension WatchSyncManager: WCSessionDelegate {

    nonisolated func session(_ session: WCSession, activationDidCompleteWith activationState: WCSessionActivationState, error: Error?) {
        guard activationState == .activated else { return }
        let held = session.receivedApplicationContext[WatchSyncSchema.wcHeldItemsField] as? [String]
        Task { @MainActor in
            if let held { self.adoptWatchHeldItems(held) }
            self.refreshWatchLinkStatus()
            self.pushSeedContext()
        }
    }

    nonisolated func session(_ session: WCSession, didReceiveApplicationContext applicationContext: [String: Any]) {
        guard let held = applicationContext[WatchSyncSchema.wcHeldItemsField] as? [String] else { return }
        Task { @MainActor in self.adoptWatchHeldItems(held) }
    }

    nonisolated func sessionDidBecomeInactive(_ session: WCSession) {}

    nonisolated func sessionDidDeactivate(_ session: WCSession) {
        // Re-activate after a watch switch, per Apple guidance.
        session.activate()
    }

    /// The watch app being installed / the pairing changing — push the live
    /// link status so the settings screen moves off "watch app not installed"
    /// the moment the watch app is present (FIX 2(b)).
    nonisolated func sessionWatchStateDidChange(_ session: WCSession) {
        Task { @MainActor in
            self.refreshWatchLinkStatus()
            self.pushSeedContext()
            // Watch app just became installed — push any already-optimized media
            // it doesn't have yet (PRIORITY 1).
            self.pushPendingBlobsToWatch(trigger: "watch-state-changed")
        }
    }

    /// Reachability flapping — reflect it live in the link status. When the
    /// watch comes back into range, push anything not yet delivered (PRIORITY 1)
    /// — transferFile would queue regardless, but pushing on reachability gets
    /// pending video onto the wrist as soon as the link is up.
    nonisolated func sessionReachabilityDidChange(_ session: WCSession) {
        let reachable = session.isReachable
        Task { @MainActor in
            self.refreshWatchLinkStatus()
            if reachable { self.pushPendingBlobsToWatch(trigger: "reachable") }
        }
    }

    /// The watch asks for ITEMS with `replyHandler: nil`
    /// (`WatchSyncCoordinator`), and WatchConnectivity delivers those to THIS
    /// method. Only the reply-taking variant below existed, so every such
    /// request was dropped: the watch sat at "Requesting from iPhone…" for
    /// items CloudKit had not delivered (91 of 160 in one report) and nothing
    /// ever arrived. Same handling, reply discarded.
    nonisolated func session(_ session: WCSession, didReceiveMessage message: [String: Any]) {
        handleWatchRequest(message, reply: { _ in })
    }

    nonisolated func session(
        _ session: WCSession,
        didReceiveMessage message: [String: Any],
        replyHandler: @escaping ([String: Any]) -> Void
    ) {
        handleWatchRequest(message, reply: replyHandler)
    }

    private nonisolated func handleWatchRequest(
        _ message: [String: Any],
        reply replyHandler: @escaping ([String: Any]) -> Void
    ) {
        guard let request = message[WatchSyncSchema.wcRequestField] as? String else {
            replyHandler([WatchSyncSchema.wcErrorField: "unknown request"])
            return
        }
        Task { @MainActor in
            switch request {
            case WatchSyncSchema.wcRequestManifest:
                if let sealed = self.cachedManifestCiphertext() {
                    replyHandler([WatchSyncSchema.wcManifestDataField: sealed])
                } else {
                    replyHandler([WatchSyncSchema.wcErrorField: "no manifest"])
                }
            case WatchSyncSchema.wcRequestItem:
                let id = message[WatchSyncSchema.wcItemIdField] as? String ?? ""
                if self.transferCachedBlob(id: id) {
                    replyHandler([:])
                } else {
                    replyHandler([WatchSyncSchema.wcErrorField: "not cached"])
                }
            default:
                replyHandler([WatchSyncSchema.wcErrorField: "unknown request"])
            }
        }
    }
}
#endif
