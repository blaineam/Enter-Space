//
//  OfflinePinManager.swift
//  Enter Space
//
//  Orchestrates "Keep Offline" folder pins:
//    - owns the encrypted pin registry (OfflinePinStore) and one
//      encrypted mirror container per pin (OfflineMirrorStore),
//    - runs mirror syncs through OfflinePinSyncEngine over the live
//      rclone RC server,
//    - freshness: app-foreground refresh, the existing
//      com.blainemiller.ReSpace.refresh / .sync BGTask handlers call in
//      on iOS, and a periodic timer covers macOS,
//    - per-pin "Wi-Fi only" (default ON) + global "pause offline sync",
//    - serves offline listings/previews to the file browser when the
//      remote is unreachable.
//
//  Spotlight interplay: this manager NEVER writes to the Spotlight
//  index. Pinned content is surfaced in search exclusively by the
//  existing SpotlightIndexManager crawl, which routes every item
//  through SpotlightIndexPolicy.shouldIndex — so a pinned folder on an
//  encrypted remote stays out of the index unless that remote was
//  explicitly opted in, and hidden files stay out always. Mirrors live
//  under Application Support and are ciphertext anyway; nothing crawls
//  them.
//

import Foundation
import Combine
import OSLog
#if os(iOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif

extension Notification.Name {
    /// Posted after any pin is added, removed, or finishes a sync.
    static let offlinePinsChanged = Notification.Name("EnterSpaceOfflinePinsChanged")
}

@MainActor
final class OfflinePinManager: ObservableObject {

    static let shared = OfflinePinManager()

    private static let logger = os.Logger(subsystem: "com.blainemiller.ReSpace", category: "OfflinePins")
    /// Dedicated trace logger for the on-device tap → handler → engine
    /// path. Lives at `offlinePin` (singular) so the round-8 device
    /// capture can filter to JUST the "Keep Offline" tap flow without the
    /// noise of the periodic refresh logs above. Logged at .notice/.error
    /// so it survives in RELEASE (default os_log persistence keeps
    /// notice+).
    static let tapLogger = os.Logger(subsystem: "com.blainemiller.ReSpace", category: "offlinePin")

    /// Reason the most recent "Keep Offline" attempt could not proceed —
    /// surfaced to the user as an alert instead of silently dismissing.
    /// Cleared when a pin succeeds. The context menu observes this and
    /// presents it so an encryption-locked / password-unavailable failure
    /// is VISIBLE on device rather than a dead no-op.
    @Published var lastPinError: String?

    @Published private(set) var pins: [OfflinePin] = []
    @Published private(set) var syncingPinIds: Set<UUID> = []
    /// Encrypted on-disk footprint per pin id, refreshed after syncs.
    @Published private(set) var diskBytesByPin: [UUID: Int64] = [:]
    /// Live download progress (files completed / files to fetch) for pins
    /// currently syncing — drives the determinate bar on the Offline
    /// Files screen so the initial bulk download is visibly downloading
    /// the whole folder, not just spinning.
    @Published private(set) var syncProgressByPin: [UUID: OfflineSyncProgress] = [:]

    struct OfflineSyncProgress: Equatable {
        var completed: Int
        var total: Int
        var fraction: Double {
            total > 0 ? Double(completed) / Double(total) : 1
        }
    }
    @Published var globalPauseEnabled: Bool {
        didSet { UserDefaults.standard.set(globalPauseEnabled, forKey: Self.pauseKey) }
    }

    private static let pauseKey = "enter-space-offline-sync-paused"
    /// Minimum gap between automatic (foreground/timer) refresh passes.
    private static let autoRefreshInterval: TimeInterval = 15 * 60

    private var registry: OfflinePinStore?
    private var mirrors: [UUID: OfflineMirrorStore] = [:]
    private let engine: OfflinePinSyncEngine
    private var lastAutoRefresh: Date = .distantPast
    private var foregroundObserver: NSObjectProtocol?
    /// Observes ActiveUseGate so deferred passes resume when the user closes
    /// the foreground media/browser surface.
    private var activeUseCancellable: AnyCancellable?
    /// Pins whose sync was skipped because the user was using media; re-run
    /// when the gate goes inactive.
    private var deferredForActiveUse: Set<UUID> = []
    #if os(macOS)
    private var refreshTimer: Timer?
    #endif

    // MARK: - Paths

    /// The mirrors live in the App Group container, where the File Provider
    /// extension can read them (it serves pinned folders in Files / the Finder
    /// when the remote is unreachable). Builds through 7.7.1 kept them in the
    /// app's own container; that directory is moved over once, by a rename
    /// (see OfflineMirrorLocation.resolve). If the move is refused the old
    /// location stays in use and nothing is lost.
    static func defaultBaseDirectory() -> URL {
        let (url, resolution) = OfflineMirrorLocation.appBaseDirectory()
        switch resolution {
        case .shared(let moved):
            if moved { logger.notice("📦 Moved the Keep Offline mirrors into the shared container") }
        case .legacy(let reason):
            logger.error("⚠️ Keep Offline mirrors stay in the app container: \(LogRedaction.text(reason), privacy: .public)")
        }
        return url
    }

    private let baseDirectory: URL
    private var mirrorsDirectory: URL { baseDirectory.appendingPathComponent("mirrors", isDirectory: true) }
    private var registryURL: URL { baseDirectory.appendingPathComponent("pins.sqlite") }

    /// Test seam: KEK source for the registry + mirrors. `nil` means
    /// production — resolve `StableLocalDBKEK.offlineFiles` at open time
    /// (so a locked Keychain defers open instead of minting a new key).
    private let kekSource: EncryptedSQLiteKEKSource?

    /// Whether to enforce the production "app password must be available
    /// at tap time" precondition in `pin()`. ON only for the production
    /// singleton (which derives its registry KEK from the rolling rclone
    /// password); OFF for hermetic unit tests, which inject a fixed KEK
    /// and must not depend on the Keychain/Rclone singleton.
    private let enforcesAppPasswordGate: Bool

    // MARK: - Init

    private convenience init() {
        self.init(baseDirectory: Self.defaultBaseDirectory(),
                  remoteInterface: RcloneOfflineRemote(),
                  kekSource: nil,
                  installHooks: true)
    }

    /// Designated initializer — internal so unit tests can build a
    /// hermetic manager (temp directory, mocked rclone, fixed KEK, no
    /// foreground/timer hooks) and verify the pin-create → initial bulk
    /// download wiring end to end. `installHooks` doubles as the
    /// production discriminator: only the real singleton installs the
    /// foreground/timer freshness hooks AND enforces the rolling-password
    /// gate in `pin()`.
    init(baseDirectory: URL,
         remoteInterface: OfflineRemoteInterface,
         kekSource: EncryptedSQLiteKEKSource?,
         installHooks: Bool) {
        self.baseDirectory = baseDirectory
        self.kekSource = kekSource
        self.enforcesAppPasswordGate = installHooks
        self.globalPauseEnabled = UserDefaults.standard.bool(forKey: Self.pauseKey)
        self.engine = OfflinePinSyncEngine(remoteInterface: remoteInterface)
        openRegistry()
        if installHooks {
            installFreshnessHooks()
            // Resume any pass deferred while the user was using a foreground
            // media/browser surface, the moment that surface closes.
            activeUseCancellable = ActiveUseGate.shared.$isActive
                .removeDuplicates()
                .sink { [weak self] active in
                    guard !active else { return }
                    Task { @MainActor in self?.resumeDeferredForActiveUse() }
                }
        }
    }

    private func resolvedKEKSource() -> EncryptedSQLiteKEKSource? {
        if let kekSource { return kekSource }
        return StableLocalDBKEK.durableKEKSource(for: .offlineFiles)
    }

    /// Re-run any pin syncs that were skipped because the user was actively
    /// using media/the browser. Called when ActiveUseGate flips inactive.
    private func resumeDeferredForActiveUse() {
        guard !deferredForActiveUse.isEmpty else { return }
        let ids = deferredForActiveUse
        deferredForActiveUse.removeAll()
        for id in ids {
            guard let pin = pins.first(where: { $0.id == id }) else { continue }
            Task { @MainActor in _ = await self.runSync(pin: pin, manual: false) }
        }
    }

    private func openRegistry() {
        guard let source = resolvedKEKSource() else {
            Self.logger.error("❌ Could not open offline pin registry: stable KEK unavailable — leaving pins.sqlite untouched")
            Self.tapLogger.error("❌ openRegistry() deferred: stable KEK unavailable (Keychain locked?) — will not orphan or recreate")
            return
        }
        do {
            let registry = try OfflinePinStore(at: registryURL, kekSource: source)
            self.registry = registry
            self.pins = registry.loadAll()
            refreshDiskAccounting()
        } catch {
            Self.logger.error("❌ Could not open offline pin registry: \(LogRedaction.text(error.localizedDescription), privacy: .public)")
            Self.tapLogger.error("❌ openRegistry() failed: \(LogRedaction.text(error.localizedDescription), privacy: .public)")
            // Durable index: NEVER orphan + empty-recreate. If the file exists
            // but no key unwraps it, leave it in place for a future open that
            // recovers the real KEK. Only create a fresh registry when no
            // file exists yet (first pin ever).
            if FileManager.default.fileExists(atPath: registryURL.path) {
                Self.tapLogger.error("❌ openRegistry() leaving unreadable pins.sqlite in place — not recreating empty history")
                return
            }
            if let fresh = try? OfflinePinStore(at: registryURL, kekSource: source) {
                self.registry = fresh
                self.pins = fresh.loadAll()
                refreshDiskAccounting()
                Self.tapLogger.notice("✅ openRegistry() recovered with a fresh registry — pinning will work now")
            } else {
                Self.logger.error("❌ openRegistry() could not create a fresh registry either")
            }
        }
    }

    private func installFreshnessHooks() {
        #if os(iOS)
        foregroundObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.willEnterForegroundNotification,
            object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in await self?.autoRefreshIfDue(trigger: "foreground") }
        }
        #elseif os(macOS)
        foregroundObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification,
            object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in await self?.autoRefreshIfDue(trigger: "activate") }
        }
        // macOS has no BGTaskScheduler — a 30-minute timer keeps mirrors
        // fresh while the app runs, same approach ScheduledSyncManager
        // takes for interval triggers.
        refreshTimer = Timer.scheduledTimer(withTimeInterval: 30 * 60, repeats: true) { _ in
            Task { @MainActor in await OfflinePinManager.shared.autoRefreshIfDue(trigger: "timer") }
        }
        #endif
    }

    // MARK: - Pin CRUD

    func isPinned(remote: String, path: String) -> Bool {
        let normalized = OfflinePin.normalize(path)
        return pins.contains { $0.remote == remote && $0.path == normalized }
    }

    /// The pin whose subtree contains (remote, path), if any. An exact
    /// pin wins over an ancestor pin.
    func pinCovering(remote: String, path: String) -> OfflinePin? {
        let normalized = OfflinePin.normalize(path)
        let covering = pins.filter { $0.covers(remote: remote, path: normalized) }
        return covering.max { $0.path.count < $1.path.count }
    }

    @discardableResult
    func pin(remote: String, path: String, wifiOnly: Bool = true) -> OfflinePin? {
        // Keeping a folder mirrored is automation. Already mirrored files stay readable.
        guard FreeAccess.require(.automation) else {
            lastPinError = FreeAccess.Refusal(feature: .automation).errorDescription
            return nil
        }
        let normalized = OfflinePin.normalize(path)
        Self.tapLogger.notice("➡️ pin() entry remote=\(LogRedaction.text(remote), privacy: .public) path=\(LogRedaction.text(normalized), privacy: .public) wifiOnly=\(wifiOnly)")
        lastPinError = nil

        guard !isPinned(remote: remote, path: normalized) else {
            Self.tapLogger.notice("ℹ️ pin() already pinned — returning existing pin")
            return pins.first { $0.remote == remote && $0.path == normalized }
        }

        // ROUND-9: the round-7 "shared app password must be present at tap
        // time" gate is GONE. That precondition existed because the
        // registry KEK used to derive from the rolling `sharedPassword`,
        // which is "" while locked — so the gate aborted Keep Offline
        // exactly when the user was locked. The registry now uses a STABLE
        // KEK (StableLocalDBKEK) that is always available, so pinning works
        // whenever browsing works, with no unlock required. We keep the
        // `enforcesAppPasswordGate` flag only as the production discriminator
        // for the freshness hooks; it no longer blocks pinning.
        _ = enforcesAppPasswordGate

        let pin = OfflinePin(remote: remote, path: normalized, wifiOnly: wifiOnly)
        // The registry can fail to open at launch (the rolling app
        // password may not be available yet during early startup) and
        // was never retried — every later toggle then silently did
        // nothing. Retry on demand before giving up.
        if registry == nil {
            Self.tapLogger.notice("📌 pin() registry not open — retrying openRegistry() before pin create")
            openRegistry()
        }
        guard let registry else {
            Self.tapLogger.error("❌ pin() registry STILL nil after retry — cannot persist pin (likely DEK unwrap failure under current password)")
            lastPinError = "Couldn’t open the offline files database. This usually means the app password changed; try locking and unlocking Enter Space, then tap “Keep Offline” again."
            return nil
        }
        Self.tapLogger.notice("💾 pin() writing pin row to encrypted registry…")
        guard registry.upsert(pin) == true else {
            Self.tapLogger.error("❌ pin() registry.upsert FAILED for \(LogRedaction.name(pin.locationDescription), privacy: .public) — encrypt/seal or SQLite write returned false")
            Self.logger.error("❌ Failed to persist pin for \(LogRedaction.name(pin.locationDescription), privacy: .public)")
            lastPinError = "Couldn’t save the offline pin. The encrypted database write failed — please try again."
            return nil
        }
        pins.append(pin)
        NotificationCenter.default.post(name: .offlinePinsChanged, object: nil)
        Self.tapLogger.notice("✅ pin() persisted + appended; pins.count=\(self.pins.count). Kicking off initial bulk download…")
        Self.logger.notice("📌 Pinned \(LogRedaction.name(pin.locationDescription), privacy: .public) for offline use")
        // Initial bulk download: kicks off IMMEDIATELY on pin-create and
        // eagerly mirrors the entire folder (recursive listing + every
        // file body), not just items the user later opens. The task is
        // retained so tests (and "Sync Now" UI) can await completion.
        lastInitialSyncTask = Task { await self.syncNow(pinId: pin.id, manual: true) }
        return pin
    }

    /// Keep several single files offline in one step: one registry pass, one
    /// change notification, and ONE download task that takes them in turn
    /// (pin() starts a task per pin, which for a few hundred songs would run
    /// them all at once). Files a pin already covers are skipped. Returns the
    /// paths that were newly pinned.
    @discardableResult
    func pinFiles(remote: String, paths: [String], wifiOnly: Bool = true) -> [String] {
        lastPinError = nil
        if registry == nil { openRegistry() }
        guard let registry else {
            lastPinError = "Couldn’t open the offline files database. This usually means the app password changed; try locking and unlocking Enter Space, then try again."
            return []
        }
        var created: [OfflinePin] = []
        for path in paths {
            let normalized = OfflinePin.normalize(path)
            guard !normalized.isEmpty, pinCovering(remote: remote, path: normalized) == nil else { continue }
            let pin = OfflinePin(remote: remote, path: normalized, wifiOnly: wifiOnly)
            guard registry.upsert(pin) else {
                lastPinError = "Couldn’t save the offline pin. The encrypted database write failed — please try again."
                continue
            }
            pins.append(pin)
            created.append(pin)
        }
        guard !created.isEmpty else { return [] }
        NotificationCenter.default.post(name: .offlinePinsChanged, object: nil)
        Self.logger.notice("📌 Pinned \(created.count) file(s) on \(LogRedaction.text(remote), privacy: .public) for offline use")
        let ids = created.map(\.id)
        lastInitialSyncTask = Task {
            for id in ids { await self.syncNow(pinId: id, manual: true) }
        }
        return created.map(\.path)
    }

    /// Remove the pins that sit exactly at these paths (and their mirrors).
    func unpinFiles(remote: String, paths: [String]) {
        let wanted = Set(paths.map(OfflinePin.normalize))
        for pin in pins where pin.remote == remote && wanted.contains(pin.path) {
            unpin(id: pin.id)
        }
    }

    /// The most recent pin-create initial sync. Awaitable test seam; also
    /// lets UI flows join an in-flight first download.
    private(set) var lastInitialSyncTask: Task<Void, Never>?

    /// Remove the pin and purge its encrypted mirror from disk.
    func unpin(id: UUID) {
        guard let index = pins.firstIndex(where: { $0.id == id }) else { return }
        let pin = pins[index]
        registry?.delete(id: id)
        pins.remove(at: index)
        if let mirror = mirrors.removeValue(forKey: id) {
            mirror.purge()
        } else {
            // Mirror was never opened this launch — delete the directory
            // directly so unpin always reclaims the space.
            try? FileManager.default.removeItem(
                at: mirrorsDirectory.appendingPathComponent(id.uuidString, isDirectory: true))
        }
        diskBytesByPin.removeValue(forKey: id)
        NotificationCenter.default.post(name: .offlinePinsChanged, object: nil)
        Self.logger.notice("🗑️ Unpinned \(LogRedaction.name(pin.locationDescription), privacy: .public) and purged its mirror")
    }

    func setWifiOnly(_ wifiOnly: Bool, forPin id: UUID) {
        guard let index = pins.firstIndex(where: { $0.id == id }) else { return }
        pins[index].wifiOnly = wifiOnly
        registry?.upsert(pins[index])
    }

    /// Persist edited media-kind SYNC FILTERS for a pin and re-run its
    /// sync: newly excluded kinds are pruned from the mirror, newly
    /// included ones download. The re-sync is user-initiated → manual.
    func setMediaFilters(
        photos: Bool, videos: Bool, audio: Bool, documents: Bool, forPin id: UUID
    ) {
        guard let index = pins.firstIndex(where: { $0.id == id }) else { return }
        pins[index].syncPhotos = photos
        pins[index].syncVideos = videos
        pins[index].syncAudio = audio
        pins[index].syncDocuments = documents
        registry?.upsert(pins[index])
        NotificationCenter.default.post(name: .offlinePinsChanged, object: nil)
        Task { await self.syncNow(pinId: id, manual: true) }
    }

    // MARK: - Mirrors

    private func mirror(for pin: OfflinePin) throws -> OfflineMirrorStore {
        if let existing = mirrors[pin.id] { return existing }
        guard let source = resolvedKEKSource() else {
            throw EncryptedSQLiteError.openFailed("offline-files stable KEK unavailable")
        }
        let mirror = try OfflineMirrorStore(
            pinId: pin.id,
            base: mirrorsDirectory,
            kekSource: source
        )
        mirrors[pin.id] = mirror
        return mirror
    }

    /// Snapshot of every pin paired with its (thread-safe) mirror store.
    /// Resolving the stores needs the main actor (it reads `pins` and caches in
    /// `mirrors`), but the returned stores are safe to read/decrypt OFF the main
    /// thread — they're the same NSLock-guarded stores the sync engine already
    /// uses off-main. Lets heavy consumers (the Spotlight pinned-content
    /// upgrade) do their per-file decrypt without hopping to main per file.
    func resolvedMirrors() -> [(pin: OfflinePin, mirror: OfflineMirrorStore)] {
        pins.compactMap { pin in (try? mirror(for: pin)).map { (pin, $0) } }
    }

    /// Total encrypted bytes across all mirrors (the "Offline Files"
    /// footprint number).
    var totalDiskBytes: Int64 {
        diskBytesByPin.values.reduce(0, +)
    }

    private func refreshDiskAccounting() {
        for pin in pins {
            if let m = try? mirror(for: pin) {
                diskBytesByPin[pin.id] = m.encryptedBytesOnDisk()
            }
        }
    }

    // MARK: - Syncing

    enum SyncSkipReason: String {
        case paused, expensiveNetwork, alreadySyncing
    }

    /// THE Wi-Fi-only / pause gate, extracted pure so it is unit-tested
    /// (es.offline.wifi-only-cellular).
    ///
    /// The QA contract is "nothing downloads on CELLULAR": a Wi-Fi-only
    /// pin never syncs over a cellular path, manual Sync Now included —
    /// that part is a hard data cap.
    ///
    /// Expensive-but-not-cellular paths (personal-hotspot Wi-Fi, Low
    /// Data Mode networks) skip AUTOMATIC refreshes only. A MANUAL sync
    /// — Sync Now, or the initial download right after the user taps
    /// "Keep Offline" — proceeds: the user explicitly asked, and no
    /// cellular data is involved. (Build 851 regression: the hard cap
    /// covered every expensive/constrained path, so on hotspot/Low-Data
    /// networks tapping "Keep Offline" — and therefore "Sync to Watch",
    /// which rides on the pin mirror — silently downloaded NOTHING.)
    static func syncSkipReason(
        pinWifiOnly: Bool,
        globalPaused: Bool,
        networkExpensive: Bool,
        networkCellular: Bool,
        manual: Bool
    ) -> SyncSkipReason? {
        if globalPaused { return .paused }
        guard pinWifiOnly else { return nil }
        // Hard cap: Wi-Fi-only never downloads over cellular, period.
        if networkCellular { return .expensiveNetwork }
        // Soft gate: hotspot / Low Data Mode skip automatic passes only.
        if networkExpensive && !manual { return .expensiveNetwork }
        return nil
    }

    /// Status a skip maps to, so the pin row says WHY nothing synced.
    static func status(for skip: SyncSkipReason) -> OfflinePinSyncStatus? {
        switch skip {
        case .paused: return .paused
        case .expensiveNetwork: return .skippedNetwork
        case .alreadySyncing: return nil
        }
    }

    /// Injectable network seams (tests swap them; production reads NWPath).
    nonisolated(unsafe) static var isNetworkExpensiveProvider: () -> Bool = {
        NetworkStatus.isCurrentNetworkExpensive
    }
    nonisolated(unsafe) static var isNetworkCellularProvider: () -> Bool = {
        NetworkStatus.isCurrentNetworkCellular
    }

    /// Manual "Sync Now" or pin-creation initial sync.
    func syncNow(pinId: UUID, manual: Bool = false) async {
        guard FreeAccess.automationAllowed else {
            if manual { FreeAccess.requestPaid(.automation) }
            return
        }
        Self.tapLogger.notice("➡️ syncNow() entry pinId=\(LogRedaction.text(pinId), privacy: .public) manual=\(manual)")
        guard let pin = pins.first(where: { $0.id == pinId }) else {
            Self.tapLogger.error("❌ syncNow() no pin found for id — aborting (pin removed mid-flight?)")
            return
        }
        _ = await runSync(pin: pin, manual: manual)
    }

    /// Refresh every pin (foreground, BG task, timer). Skips are quiet:
    /// paused or cellular-with-wifiOnly pins keep their previous status.
    func syncAllPins(trigger: String) async {
        guard FreeAccess.automationAllowed else { return }
        guard !globalPauseEnabled else {
            Self.logger.info("⏸️ Offline sync paused — skipping refresh (\(LogRedaction.text(trigger), privacy: .public))")
            return
        }
        Self.logger.info("🔄 Offline refresh pass starting (\(LogRedaction.text(trigger), privacy: .public)) — \(self.pins.count) pin(s)")
        for pin in pins {
            _ = await runSync(pin: pin, manual: false)
        }
    }

    private func autoRefreshIfDue(trigger: String) async {
        guard !pins.isEmpty else { return }
        guard Date().timeIntervalSince(lastAutoRefresh) >= Self.autoRefreshInterval else { return }
        lastAutoRefresh = Date()
        await syncAllPins(trigger: trigger)
    }

    @discardableResult
    private func runSync(pin: OfflinePin, manual: Bool) async -> SyncSkipReason? {
        let expensive = Self.isNetworkExpensiveProvider()
        let cellular = Self.isNetworkCellularProvider()
        Self.tapLogger.notice("➡️ runSync() \(LogRedaction.name(pin.locationDescription), privacy: .public) manual=\(manual) wifiOnly=\(pin.wifiOnly) paused=\(self.globalPauseEnabled) expensive=\(expensive) cellular=\(cellular)")
        if let skip = Self.syncSkipReason(
            pinWifiOnly: pin.wifiOnly,
            globalPaused: globalPauseEnabled,
            networkExpensive: expensive,
            networkCellular: cellular,
            manual: manual
        ) {
            if let status = Self.status(for: skip) {
                updatePin(pin.id) { $0.lastSyncStatus = status }
            }
            Self.tapLogger.notice("📶 runSync() GATE skipped — reason=\(LogRedaction.text(skip.rawValue), privacy: .public). Nothing downloads. (manual=\(manual))")
            // A user-initiated tap that gets gated must EXPLAIN itself
            // instead of looking like a dead no-op.
            if manual {
                switch skip {
                case .paused:
                    lastPinError = "Offline sync is paused. Turn “Sync Offline Folders” back on in Settings to download this folder."
                case .expensiveNetwork:
                    lastPinError = "This folder is set to Wi-Fi-only and you’re on cellular/limited data. Connect to Wi-Fi, or turn off “Wi-Fi Only” for this pin, to download it."
                case .alreadySyncing:
                    break
                }
            }
            Self.logger.info("📶 Skipping \(LogRedaction.name(pin.locationDescription), privacy: .public) — \(LogRedaction.text(skip.rawValue), privacy: .public)")
            return skip
        }
        guard !syncingPinIds.contains(pin.id) else {
            Self.tapLogger.notice("⏳ runSync() already syncing this pin — coalescing")
            return .alreadySyncing
        }

        // ACTIVE-USE GATE: don't start a memory-heavy mirror download while the
        // user is playing media or browsing in the in-app browser — that would
        // stack rclone's footprint on top of the foreground decoder and risk an
        // OOM. Automatic passes are DEFERRED (re-run when the surface closes via
        // resumeDeferredForActiveUse). A MANUAL pass is a deliberate user action
        // and proceeds — the user asked for it right now.
        if !manual && ActiveUseGate.shared.isActive {
            deferredForActiveUse.insert(pin.id)
            Self.tapLogger.notice("⏸️ runSync() DEFERRED — user is actively using media/browser; will resume when that surface closes")
            return nil
        }

        syncingPinIds.insert(pin.id)
        updatePin(pin.id) { $0.lastSyncStatus = .syncing }
        defer {
            syncingPinIds.remove(pin.id)
            syncProgressByPin.removeValue(forKey: pin.id)
            NotificationCenter.default.post(name: .offlinePinsChanged, object: nil)
        }

        do {
            let mirror = try mirror(for: pin)
            let engine = self.engine
            let pinId = pin.id
            Self.tapLogger.notice("🌐 runSync() calling engine.sync → rclone operations/list + streamed downloads for \(LogRedaction.name(pin.locationDescription), privacy: .public)")
            // Runs concurrently with watch sync / Spotlight again — the engine
            // streams each file into a bounded 1 MiB buffer, so its footprint is
            // flat regardless of the other passes (the OOM was autorelease
            // accumulation, now fixed, not legitimate concurrent peak).
            let result = try await engine.sync(pin: pin, mirror: mirror, progress: { [weak self] completed, total, runningFiles, runningBytes in
                // THROTTLE the @Published progress to ~50 updates across the
                // whole download instead of one per file. The engine loop runs
                // off the main actor, but each progress hop mutated a @Published
                // dictionary on main — at one-per-file that flooded SwiftUI with
                // invalidations and made unrelated scrolling/swiping choppy.
                // Stateless: derived from (completed, total) so no shared
                // throttle state is needed. Always emits the first and last.
                let step = max(1, total / 50)
                guard completed == 0 || completed >= total || completed % step == 0 else { return }
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.syncProgressByPin[pinId] = OfflineSyncProgress(completed: completed, total: total)
                    // LIVE folder count + size: advance the pin's published
                    // fileCount/totalBytes (source bytes, matching the final
                    // values) AND its encrypted on-disk footprint as files
                    // land — so the Offline Files row climbs WHILE syncing
                    // rather than jumping from zero only at the end. These are
                    // in-memory @Published updates (not persisted to the
                    // registry); runSync's final block writes the accurate
                    // values through updatePin(). Throttled with the bar above.
                    if let index = self.pins.firstIndex(where: { $0.id == pinId }) {
                        self.pins[index].fileCount = runningFiles
                        self.pins[index].totalBytes = runningBytes
                    }
                    self.diskBytesByPin[pinId] = mirror.encryptedBytesOnDisk()
                }
            })
            Self.tapLogger.notice("📦 runSync() engine returned: downloaded=\(result.downloaded) failed=\(result.failed) unchanged=\(result.unchanged) fileCount=\(result.fileCount)")
            if result.failed > 0, let first = result.firstError {
                lastPinError = "Some files couldn’t download: \(first)"
            }
            updatePin(pin.id) {
                $0.lastSyncedDate = Date()
                $0.fileCount = result.fileCount
                $0.totalBytes = result.totalBytes
                if result.failed > 0 {
                    $0.lastSyncStatus = .failed
                    $0.lastErrorMessage = result.firstError
                } else {
                    $0.lastSyncStatus = .upToDate
                    $0.lastErrorMessage = nil
                }
            }
            diskBytesByPin[pin.id] = mirror.encryptedBytesOnDisk()
            Self.logger.notice("✅ Offline mirror for \(LogRedaction.name(pin.locationDescription), privacy: .public): \(result.downloaded) downloaded, \(result.deleted) removed, \(result.unchanged) unchanged, \(result.failed) failed")
            // First-time / successful offline pin with real downloads is a clear win
            if result.failed == 0, result.downloaded > 0 {
                AppStoreRatingManager.shared.recordSignificantAction()
            }
        } catch {
            updatePin(pin.id) {
                $0.lastSyncStatus = .failed
                $0.lastErrorMessage = error.localizedDescription
            }
            Self.tapLogger.error("❌ runSync() engine THREW for \(LogRedaction.name(pin.locationDescription), privacy: .public): \(LogRedaction.text(error.localizedDescription), privacy: .public) — likely the RC server was unreachable / not running, or the listing failed at tap time.")
            lastPinError = "Couldn’t reach your storage to download this folder: \(error.localizedDescription)"
            Self.logger.error("❌ Offline mirror sync failed for \(LogRedaction.name(pin.locationDescription), privacy: .public): \(LogRedaction.text(error.localizedDescription), privacy: .public)")
        }
        return nil
    }

    private func updatePin(_ id: UUID, mutate: (inout OfflinePin) -> Void) {
        guard let index = pins.firstIndex(where: { $0.id == id }) else { return }
        mutate(&pins[index])
        registry?.upsert(pins[index])
    }

    // MARK: - Offline reading

    /// Listing of the immediate children of (remote, folderPath) built
    /// from the encrypted mirrors — used by the file browser when the
    /// remote is unreachable. Two sources are merged:
    ///   1. the pin COVERING the folder (the folder is the pin root or
    ///      inside it): its mirrored files, with subfolders synthesized
    ///      from deeper file paths (rclone-style listings only record files);
    ///   2. pins BENEATH the folder: the next path component toward each
    ///      one, so a pin at `Documents/Work/Reports` stays reachable by
    ///      walking down from the remote root with no connection.
    /// Returns nil when neither source has anything to show.
    func offlineListing(remote: String, folderPath: String) -> [RemoteFile]? {
        var covering: (pin: OfflinePin, entries: [OfflineMirrorEntry])?
        if let pin = pinCovering(remote: remote, path: folderPath),
           let mirror = try? mirror(for: pin) {
            covering = (pin, mirror.entries())
        }
        let folder = OfflinePin.normalize(folderPath)
        let beneath: [(pin: OfflinePin, singleFile: OfflineMirrorEntry?)] = pins.compactMap { pin in
            guard pin.remote == remote, pin.isStrictlyBeneath(folder: folder) else { return nil }
            return (pin, singleFileEntry(for: pin))
        }
        return Self.offlineListing(folderPath: folderPath, covering: covering, beneath: beneath)
    }

    /// The lone mirrored entry of a SINGLE-FILE pin, nil for folder pins.
    /// A file pin's mirror holds exactly one entry named after the file
    /// itself (see OfflineMirrorEngine.statSingleFile); the pin model
    /// doesn't record file-vs-folder, so that shape is the signal. A
    /// folder whose only content is a file with the folder's own name is
    /// indistinguishable and would be shown as a file.
    private func singleFileEntry(for pin: OfflinePin) -> OfflineMirrorEntry? {
        guard pin.fileCount == 1, !pin.path.isEmpty,
              let mirror = try? mirror(for: pin) else { return nil }
        return mirror.entry(forRelPath: (pin.path as NSString).lastPathComponent)
    }

    /// Folder to open in the file browser for a pin: the pinned folder
    /// itself, or the containing folder when the pin is a single file.
    func browsableFolder(for pin: OfflinePin) -> String {
        singleFileEntry(for: pin) == nil
            ? pin.path
            : (pin.path as NSString).deletingLastPathComponent
    }

    /// Pure listing builder behind `offlineListing(remote:folderPath:)`
    /// (unit tested). `covering` is the pin whose subtree contains the
    /// folder plus its mirror entries; `beneath` are the same-remote pins
    /// strictly below the folder, each with its single-file entry when
    /// the pin is a lone file.
    nonisolated static func offlineListing(
        folderPath: String,
        covering: (pin: OfflinePin, entries: [OfflineMirrorEntry])?,
        beneath: [(pin: OfflinePin, singleFile: OfflineMirrorEntry?)]
    ) -> [RemoteFile]? {
        // The rules live in OfflineMirrorListing, which the File Provider
        // extension uses too: one implementation for the app's browser and
        // for Files / the Finder.
        var listing = OfflineMirrorListing(folderPath: folderPath)
        let folder = listing.folder
        if let covering {
            for entry in covering.entries { listing.add(entry: entry, ofPinAt: covering.pin.path) }
        }
        for item in beneath { listing.add(pinBeneathAt: item.pin.path, singleFile: item.singleFile) }
        guard !listing.isEmpty else { return nil }

        let rows = listing.sorted.map { item -> RemoteFile in
            RemoteFile(path: folder.isEmpty ? item.name : "\(folder)/\(item.name)", name: item.name,
                       size: item.size,
                       mimeType: item.isDir ? "inode/directory" : item.mimeType,
                       modTime: item.isDir ? "" : item.modTime,
                       isDir: item.isDir)
        }
        return rows.sorted { ($0.isDir ? 0 : 1, $0.name.lowercased()) < ($1.isDir ? 0 : 1, $1.name.lowercased()) }
    }

    /// Mirror-relative path of (pin, filePath), nil when the pin holds no
    /// such file. A SINGLE-FILE pin maps its own path to "" (the pin
    /// root), but its mirror stores the file under its own name — resolve
    /// that here so a pinned file opens offline like any mirrored file.
    nonisolated static func mirrorRelPath(
        pin: OfflinePin, filePath: String, hasEntry: (String) -> Bool
    ) -> String? {
        guard let rel = OfflineMirrorListing.mirrorRelPath(pinPath: pin.path, filePath: filePath) else { return nil }
        return hasEntry(rel) ? rel : nil
    }

    /// Every mirrored FILE under (remote, folderPath), recursively, as
    /// RemoteFile rows with full remote-relative paths. Used by the
    /// watch sync pipeline (transcode source enumeration) and the
    /// WatchConnectivity browse/stream server — both read exclusively
    /// from the encrypted mirrors, never the network.
    func mirroredFiles(remote: String, underPath folderPath: String) -> [RemoteFile] {
        guard let pin = pinCovering(remote: remote, path: folderPath),
              let mirror = try? mirror(for: pin),
              let relFolder = pin.relativePath(forRemotePath: folderPath) else { return [] }
        let prefix = relFolder.isEmpty ? "" : relFolder + "/"
        return mirror.entries().compactMap { entry in
            guard prefix.isEmpty || entry.relPath.hasPrefix(prefix) else { return nil }
            let fullRemotePath = pin.path.isEmpty ? entry.relPath : "\(pin.path)/\(entry.relPath)"
            return RemoteFile(
                path: fullRemotePath,
                name: (entry.relPath as NSString).lastPathComponent,
                size: entry.size,
                mimeType: entry.mimeType,
                modTime: entry.modTime,
                isDir: false
            )
        }
    }

    /// One mirrored file by its full remote-relative path, whichever pin holds
    /// it: a folder pin above it, or a single-file pin on the file itself.
    func mirroredFile(remote: String, filePath: String) -> RemoteFile? {
        let normalized = OfflinePin.normalize(filePath)
        guard let pin = pinCovering(remote: remote, path: normalized),
              let mirror = try? mirror(for: pin),
              let rel = Self.mirrorRelPath(pin: pin, filePath: normalized, hasEntry: { mirror.entry(forRelPath: $0) != nil }),
              let entry = mirror.entry(forRelPath: rel) else { return nil }
        return RemoteFile(
            path: normalized,
            name: (normalized as NSString).lastPathComponent,
            size: entry.size,
            mimeType: entry.mimeType,
            modTime: entry.modTime,
            isDir: false
        )
    }

    /// True when a Keep Offline pin covers (remote, folderPath) AND its mirror
    /// currently OPENS. Distinguishes "mirror unreadable right now" (no pin, or
    /// the mirror is locked / mid-rebuild → `mediaFiles` returns [] not because
    /// the folder is empty but because we can't read it) from "mirror readable
    /// and genuinely empty". The watch-sync engine uses this to avoid deleting
    /// already-synced media on a transient mirror outage. Mirrors the exact
    /// guards in `mirroredFiles`, so availability == "mirroredFiles is trustworthy".
    func mirrorReadable(remote: String, underPath folderPath: String) -> Bool {
        guard let pin = pinCovering(remote: remote, path: folderPath),
              (try? mirror(for: pin)) != nil,
              pin.relativePath(forRemotePath: folderPath) != nil else { return false }
        return true
    }

    /// True when (remote, filePath) has a stored offline copy.
    func hasOfflineCopy(remote: String, filePath: String) -> Bool {
        guard let pin = pinCovering(remote: remote, path: filePath),
              let mirror = try? mirror(for: pin) else { return false }
        return Self.mirrorRelPath(pin: pin, filePath: filePath) { mirror.entry(forRelPath: $0) != nil } != nil
    }

    /// Resolve the mirror container + mirror-relative path for one mirrored
    /// file WITHOUT decrypting anything. Lets heavy callers (the watch-sync
    /// transcode source) do these cheap registry lookups on the main actor
    /// and then run the multi-gigabyte streaming decrypt OFF it —
    /// OfflineMirrorStore is internally locked (@unchecked Sendable), so the
    /// returned handle is safe to use from any thread.
    func mirrorHandle(remote: String, filePath: String) throws -> (mirror: OfflineMirrorStore, relPath: String) {
        guard let pin = pinCovering(remote: remote, path: filePath),
              let mirror = try? mirror(for: pin),
              let rel = Self.mirrorRelPath(pin: pin, filePath: filePath, hasEntry: { mirror.entry(forRelPath: $0) != nil }) else {
            throw OfflineMirrorError.missingFile(filePath)
        }
        return (mirror, rel)
    }

    /// Decrypt a mirrored file to a plaintext temp URL for preview.
    /// Caller (the preview lifecycle) deletes it when done — identical
    /// contract to the online QuickLook temp downloads.
    func decryptedTempFile(remote: String, filePath: String) throws -> URL {
        let handle = try mirrorHandle(remote: remote, filePath: filePath)
        return try handle.mirror.decryptToTemporaryFile(relPath: handle.relPath)
    }
}
