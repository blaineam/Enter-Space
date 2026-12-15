//
//  WatchSyncCoordinator.swift
//  EnterSpaceWatch
//
//  Watch-side sync orchestration:
//    - key: iCloud Keychain (synchronizable item written by the phone)
//      with a WatchConnectivity applicationContext seed as fallback,
//    - manifest + blobs: CloudKit private database first (works fully
//      phone-free), WatchConnectivity request second (phone nearby),
//    - receives WC file transfers (seeded blobs).
//

import Foundation
import Combine
import CryptoKit
import WatchConnectivity
import OSLog

/// Overall watch-sync progress (cached items / total synced items that carry a
/// blob). Drives the persistent progress bar so the user can check how far the
/// sync got at any time.
struct WatchSyncProgress: Equatable {
    let done: Int
    let total: Int
    var fraction: Double { total > 0 ? Double(done) / Double(total) : 0 }
    var isComplete: Bool { total > 0 && done >= total }
}

/// Thread-safe single-fire guard so a continuation resumes EXACTLY once across
/// the WCSession reply/error callbacks (background queue) and a main-queue
/// timeout. `fire()` returns true only the first time.
private final class ResumeOnce: @unchecked Sendable {
    private var fired = false
    private let lock = NSLock()
    func fire() -> Bool {
        lock.lock(); defer { lock.unlock() }
        if fired { return false }
        fired = true
        return true
    }
}

@MainActor
final class WatchSyncCoordinator: NSObject, ObservableObject {

    static let shared = WatchSyncCoordinator()

    /// How many download passes `refresh()` makes over still-missing items
    /// before giving up for this run, and how long it waits between passes for
    /// in-flight WCSession arrivals to land. Bounded so it can't spin the
    /// battery, but enough to ride through a transient CloudKit miss or a blob
    /// the phone is still pushing — the "keep trying" the user asked for.
    private static let maxDownloadRounds = 4
    private static let roundDelaySeconds: UInt64 = 6

    /// How many CloudKit blob downloads to keep in flight at once. Item sync is
    /// network-latency-bound, so overlapping fetches is the main throughput
    /// lever for large libraries. Kept modest so we don't overrun CloudKit's
    /// per-app throttle or the watch's battery/thermal budget.
    private static let maxConcurrentDownloads = 4

    // nonisolated so the nonisolated WCSession delegate callbacks can log too.
    nonisolated private static let logger = os.Logger(subsystem: "com.blainemiller.ReSpace.watch", category: "WatchSync")

    @Published private(set) var isRefreshing = false
    @Published private(set) var statusMessage: String?
    @Published private(set) var hasKey = false
    @Published private(set) var phoneReachable = false
    /// itemIDs currently downloading (either transport).
    @Published private(set) var downloading: Set<String> = []

    // MARK: Visible WCSession diagnostics (PRIORITY 1)
    //
    // Surfaced on the watch so the user can tell us what's failing without a
    // console. Updated from the WCSession delegate + each download attempt.

    /// One-line WCSession readiness summary ("activated, reachable", etc.).
    /// RAW jargon — shown ONLY in the gesture-activated diagnostic, never in
    /// the everyday UI (PRIORITY 5).
    @Published private(set) var wcStateSummary = "WCSession: not activated"
    /// PLAIN-LANGUAGE everyday status ("Synced", "Sending to Watch…",
    /// "Waiting for iPhone"), or nil when there's nothing worth showing. This
    /// is what the normal UI surfaces — no WCSession jargon (PRIORITY 5).
    @Published private(set) var friendlyStatus: String? = nil
    /// How many file transfers the watch has RECEIVED this session
    /// (`didReceive file:` fires). The phone PUSHES blobs via transferFile;
    /// this is the watch-side count of arrivals.
    @Published private(set) var receivedFileCount = 0
    /// itemID of the most recently received WC file (last arrival).
    @Published private(set) var lastReceivedItemID: String?
    /// Last per-item transport used to bring a blob local: "WCSession",
    /// "iCloud", or "none". Drives the per-item diagnostic line.
    @Published private(set) var lastTransport: [String: String] = [:]
    /// Last decrypt / play error string per item, surfaced in the player
    /// diagnostic.
    @Published var lastError: [String: String] = [:]

    /// OVERALL sync progress — cached items / total synced items needing a blob,
    /// recomputed as blobs land (download loop, WCSession arrivals, manifest
    /// updates). Drives the watch progress bar; nil when there's no synced
    /// library yet. Persists between refreshes so the user can open the watch
    /// app any time and see how far the sync got.
    @Published private(set) var syncProgress: WatchSyncProgress?

    private let store: WatchLibraryStore
    private let downlink = CloudKitWatchTransport()

    override init() {
        self.store = WatchLibraryStore.shared
        super.init()
        hasKey = WatchMediaKeyStore.loadKey() != nil
        // Seed the progress bar from the persisted library so reopening the app
        // shows how far the last sync got, before any refresh runs.
        recomputeProgress()
        // Activate WCSession + register the delegate AT LAUNCH (not lazily) so
        // `didReceive file:` is wired before the phone pushes anything. A lazily
        // activated session is the classic "phone transfers but watch never
        // receives" cause; this object is created eagerly by the App's
        // @StateObject so activation happens on the first launch tick.
        if WCSession.isSupported() {
            WCSession.default.delegate = self
            WCSession.default.activate()
            Self.logger.notice("⌚️ WCSession.activate() called at launch (delegate=\(String(describing: type(of: self)), privacy: .public))")
        } else {
            Self.logger.error("⌚️ WCSession NOT supported on this device")
        }
    }

    /// Recompute the visible WCSession state summary + the outstanding-transfer
    /// count for the diagnostic, from whatever the session currently reports.
    func refreshWCDiagnostics() {
        guard WCSession.isSupported() else {
            wcStateSummary = "WCSession: unsupported"
            friendlyStatus = nil
            return
        }
        let s = WCSession.default
        let activated = s.activationState == .activated
        let pending = s.outstandingFileTransfers.count
        let reach = s.isReachable ? "reachable" : "not reachable"
        wcStateSummary = activated
            ? "WCSession: activated, \(reach), \(pending) pending, \(receivedFileCount) received"
            : "WCSession: activating…"
        // PRIORITY 5: derive the plain-language everyday status (the raw
        // summary above stays for the diagnostic only).
        friendlyStatus = WatchSyncStatusText.friendly(
            supported: true,
            activated: activated,
            reachable: s.isReachable,
            pending: pending,
            received: receivedFileCount)
        Self.logger.notice("⌚️ WC diag — activated=\(activated, privacy: .public) reachable=\(s.isReachable, privacy: .public) outstanding=\(pending) received=\(self.receivedFileCount)")
    }

    /// What was last reported to the phone, so an unchanged set is not resent.
    private static var reportedHeldItems: Set<String>?

    /// Tells the phone which items this watch holds. Application context
    /// keeps only the newest value and is delivered when the phone is next
    /// reachable, so this is cheap to call after every arrival.
    func reportHeldItemsToPhone() {
        guard WCSession.isSupported(), WCSession.default.activationState == .activated else { return }
        let held = Set(store.downloadedBytes.keys)
        guard held != Self.reportedHeldItems else { return }
        do {
            try WCSession.default.updateApplicationContext(
                [WatchSyncSchema.wcHeldItemsField: held.sorted()])
            Self.reportedHeldItems = held
        } catch {
            Self.logger.error("⌚️ could not report held items to the phone: \(error.localizedDescription, privacy: .public)")
        }
    }

    /// Recompute overall sync progress from the manifest + what's cached.
    /// Total = synced items that carry a transcoded blob; done = those present
    /// on this watch. Cheap; safe to call after every blob arrival. Keeps the
    /// progress bar live during a sync and accurate when the app is reopened.
    func recomputeProgress() {
        reportHeldItemsToPhone()
        guard store.manifest != nil else { syncProgress = nil; return }
        // COUNT ONLY WHAT THE USER IS ALLOWED TO SEE.
        //
        // The library already gates hidden entries behind the passcode, but
        // this counted `manifest.entries` directly — so "47 of 52 synced"
        // silently disclosed that five items exist which the gate refuses to
        // show, and the totals moved when hidden items downloaded. A count is
        // a disclosure: it is the difference between "there is nothing here"
        // and "there is something here you are not being shown".
        //
        // The DOWNLOADS deliberately still cover hidden items — they have to be
        // on the watch before a passcode can reveal them. Only the number
        // changes.
        let visible = store.visibleEntries(revealed: WatchHiddenReveal.shared.isRevealed)
        let relevant = visible.filter { $0.encryptedBytes > 0 }
        guard !relevant.isEmpty else { syncProgress = nil; return }
        let done = relevant.reduce(0) { $0 + (store.isDownloaded(id: $1.id) ? 1 : 0) }
        // ALL SYNCED = NOTHING TO REPORT.
        //
        // A full bar is not information; it is a permanent widget saying
        // "finished". Requested directly: "when all items are synced dont show
        // the synced item progress bar".
        guard done < relevant.count else { syncProgress = nil; return }
        syncProgress = WatchSyncProgress(done: done, total: relevant.count)
    }

    func currentKey() -> SymmetricKey? {
        if WatchScreenshotDemo.isActive { return WatchScreenshotDemo.demoKey }
        return WatchMediaKeyStore.loadKey()
    }

    // MARK: Refresh (manifest + missing blobs)

    func refresh() async {
        // Screenshot demo mode promises the user's real iCloud/CloudKit is
        // never touched — and an unsigned sim build makes CKContainer(init:)
        // a hard SIGTRAP besides (crashed the capture rig twice, 2026-09-01).
        guard !WatchScreenshotDemo.isActive else { return }
        guard !isRefreshing else { return }
        isRefreshing = true
        statusMessage = nil
        defer { isRefreshing = false }

        let maybeKey = currentKey()
        hasKey = maybeKey != nil
        guard let key = maybeKey else {
            statusMessage = "Waiting for the media key — open Enter Space on your iPhone once, or wait for iCloud Keychain."
            return
        }

        // Manifest: CloudKit first (works phone-free — this is the path
        // that was broken when the transport gated on ubiquityIdentityToken),
        // WatchConnectivity fallback only when the phone is nearby.
        let cloudKitReady = await downlink.accountAvailable()
        var manifestCiphertext: Data?
        do {
            manifestCiphertext = try await downlink.fetchManifestCiphertext()
        } catch {
            Self.logger.info("⌚️ CloudKit manifest fetch failed (ready=\(cloudKitReady, privacy: .public)): \(error.localizedDescription, privacy: .public)")
        }
        if manifestCiphertext == nil, phoneReachable {
            manifestCiphertext = await requestManifestOverWC()
        }
        if let ciphertext = manifestCiphertext {
            if !store.updateManifest(ciphertext: ciphertext, key: key) {
                statusMessage = "Could not decrypt the media library — the key may still be syncing."
                return
            }
        } else if store.manifest == nil {
            statusMessage = "No synced media yet. Use \u{201C}Sync to Watch\u{201D} on a folder in Enter Space on your iPhone."
            return
        }

        // Download everything missing (cap-aware: stop once the cap is
        // hit; on-demand taps can still fetch + evict LRU). This is what
        // makes tapping an item play instantly offline — the blobs are
        // pulled from the user's private CloudKit database and cached,
        // decrypted, locally. Previously none of this ran on the watch
        // because the transport's ubiquity-token gate made CloudKit appear
        // unavailable, so every item stayed un-downloaded.
        guard let manifest = store.manifest else { return }

        // BLOB-CHANGED EVICTION (also the migration path): the watch only
        // downloads items it doesn't already have (by id), so a re-transcoded
        // blob would never replace the stale copy on its own. When the phone
        // re-encodes an item — e.g. recompacting media that violated the
        // "never bigger than the source" rule — the manifest's encryptedBytes
        // changes. If our cached blob's size no longer matches, drop it so the
        // loop below re-downloads the new (smaller) one. Stable: after the
        // re-download the sizes match again, so this never loops.
        for entry in manifest.entries {
            guard entry.encryptedBytes > 0,
                  let have = store.downloadedBytes[entry.id], have != entry.encryptedBytes else { continue }
            store.removeDownload(id: entry.id)
        }

        // Reflect the freshly-loaded manifest in the progress bar right away —
        // before any downloads — so reopening the app shows where the sync is.
        recomputeProgress()

        // Download everything missing, RETRYING across a few bounded rounds:
        //   - per-item failures are tallied and SKIPPED; the loop never aborts
        //     the whole sync on one error (the "keep trying" the user asked for),
        //   - between rounds we wait a beat for in-flight WCSession blob arrivals
        //     (they land asynchronously via `didReceive file`) and re-attempt any
        //     still-missing item — recovering transient CloudKit misses and blobs
        //     the phone is still pushing.
        // `recomputeProgress()` after every item keeps the progress bar live.
        func fits(_ entry: WatchManifestEntry) -> Bool {
            store.capBytes <= 0 || store.totalBytes + entry.encryptedBytes <= store.capBytes
        }
        var lastFailures = 0
        for round in 0..<Self.maxDownloadRounds {
            var failures = 0
            var progressedThisRound = false

            // CONCURRENT DOWNLOADS. Each item spends almost all of its time
            // waiting on a CloudKit network round-trip, not on CPU, so pulling
            // them strictly one-at-a-time left the radio mostly idle and made a
            // large library (e.g. 1100 items / 20 GB) crawl. We now keep up to
            // `maxConcurrentDownloads` fetches in flight: the network waits
            // overlap while every state mutation still happens on the main actor
            // (this type is @MainActor, and only the `await fetchItemCiphertext`
            // suspension points interleave), so there are no data races.
            //
            // Build this round's work list HERE on the main actor, applying the
            // same sequential cap accounting the old serial loop did (skip items
            // that would overflow the cap, keep scanning) so concurrency can't
            // overshoot `capBytes`. The resulting array + the cap are the only
            // things the task group captures — both Sendable — and `addTask`
            // hops each `download(_:)` back onto the main actor.
            var projected = store.totalBytes
            var admit: [WatchManifestEntry] = []
            // Visible music first, then photos, then videos, then hidden items
            // (WatchSyncPriority). The cap is spent in that order too.
            for entry in WatchSyncPriority.ordered(manifest.entries) where !store.isDownloaded(id: entry.id) {
                if store.capBytes > 0 && projected + entry.encryptedBytes > store.capBytes { continue }
                projected += entry.encryptedBytes
                admit.append(entry)
            }
            let cap = Self.maxConcurrentDownloads
            let tally = await withTaskGroup(of: Bool.self) { group -> (ok: Int, fail: Int) in
                var next = 0, ok = 0, fail = 0
                while next < cap && next < admit.count {
                    let entry = admit[next]; next += 1
                    group.addTask { await self.download(entry: entry) }
                }
                while let didDownload = await group.next() {
                    if didDownload { ok += 1 } else { fail += 1 }
                    if next < admit.count {
                        let entry = admit[next]; next += 1
                        group.addTask { await self.download(entry: entry) }
                    }
                }
                return (ok, fail)
            }
            failures = tally.fail
            progressedThisRound = tally.ok > 0
            recomputeProgress()
            lastFailures = failures
            let stillMissing = manifest.entries.contains {
                !store.isDownloaded(id: $0.id) && $0.encryptedBytes > 0 && fits($0)
            }
            if !stillMissing { break }
            if round < Self.maxDownloadRounds - 1 {
                // If a whole round made no progress AND there's no live transport
                // to wait on (no nearby phone, no iCloud), stop rather than spin.
                if !progressedThisRound && !phoneReachable && !cloudKitReady { break }
                try? await Task.sleep(nanoseconds: Self.roundDelaySeconds * 1_000_000_000)
            }
        }
        recomputeProgress()
        if lastFailures > 0 && !cloudKitReady && !phoneReachable {
            statusMessage = "Sign in to iCloud on your Apple Watch to download your synced media for offline playback."
        } else {
            statusMessage = nil
        }
    }

    /// Fetch one item now (library tap on a not-downloaded item).
    /// Returns true when the encrypted blob is now cached locally (offline
    /// playback ready); false when it couldn't be downloaded from CloudKit
    /// (and a WatchConnectivity request was queued, if the phone is nearby).
    @discardableResult
    func download(entry: WatchManifestEntry) async -> Bool {
        guard !downloading.contains(entry.id) else { return false }
        // Already cached (e.g. a prior pass) — nothing to do, it'll play
        // offline.
        if store.isDownloaded(id: entry.id) { return true }
        downloading.insert(entry.id)
        defer { downloading.remove(entry.id) }
        do {
            let url = try await downlink.fetchItemCiphertext(id: entry.id)
            store.adoptBlob(id: entry.id, from: url)
            let ok = store.isDownloaded(id: entry.id)
            if ok {
                lastTransport[entry.id] = "iCloud"
                lastError[entry.id] = nil
                recomputeProgress()
                Self.logger.notice("⌚️ download(\(entry.id, privacy: .public)) via iCloud — cached \(self.store.downloadedBytes[entry.id] ?? 0) bytes")
            }
            return ok
        } catch {
            // CloudKit miss (not yet uploaded, or watch signed out of
            // iCloud) — ask the phone if it's nearby. The blob arrives via
            // file transfer (didReceive file), keyed by id. "Requesting from
            // iPhone" is ONLY ever this fallback now; a CloudKit-reachable
            // watch downloads + caches + plays the item fully offline.
            lastError[entry.id] = error.localizedDescription
            if phoneReachable {
                WCSession.default.sendMessage(
                    [WatchSyncSchema.wcRequestField: WatchSyncSchema.wcRequestItem,
                     WatchSyncSchema.wcItemIdField: entry.id],
                    replyHandler: nil, errorHandler: nil)
                lastTransport[entry.id] = "WCSession (requested)"
                statusMessage = "Requesting from iPhone…"
                Self.logger.notice("⌚️ download(\(entry.id, privacy: .public)) — CloudKit miss, requested over WCSession (phone reachable)")
            } else {
                lastTransport[entry.id] = "none"
                statusMessage = "Couldn’t download this item. \(error.localizedDescription)"
                Self.logger.error("⌚️ download(\(entry.id, privacy: .public)) FAILED — \(error.localizedDescription, privacy: .public); phone not reachable")
            }
            return false
        }
    }

    /// RETRY DELIVERY (B1): ask the phone (over WCSession) for EVERY manifest
    /// item this watch doesn't yet have a local blob for. Each arrives via
    /// `didReceive file:` and is adopted into the player cache. This is the
    /// watch-side "request specific missing blobs" the user asked for — it
    /// recovers a watch that updated/reinstalled and is missing media the
    /// phone's ledger still thinks was delivered.
    func requestAllMissingOverWC() {
        guard WCSession.isSupported() else { return }
        let session = WCSession.default
        guard session.activationState == .activated, session.isReachable else {
            statusMessage = "Open Enter Space on your iPhone and keep it nearby to retry delivery."
            Self.logger.notice("⌚️ requestAllMissingOverWC — phone not reachable; cannot request")
            return
        }
        guard let manifest = store.manifest else { return }
        // Request everything that is missing, hidden included — they must be on
        // the watch before a passcode can reveal them. But COUNT only what the
        // user may see, for the same reason `recomputeProgress` does: a number
        // that includes concealed items discloses that they exist.
        let missing = manifest.entries.filter { !store.isDownloaded(id: $0.id) }
        let visibleMissing = store.visibleEntries(revealed: WatchHiddenReveal.shared.isRevealed)
            .filter { !store.isDownloaded(id: $0.id) }
        guard !missing.isEmpty else {
            statusMessage = "All synced items are already on this watch."
            return
        }
        Self.logger.notice("⌚️ requestAllMissingOverWC — requesting \(missing.count) missing item(s) from iPhone")
        for entry in missing {
            session.sendMessage(
                [WatchSyncSchema.wcRequestField: WatchSyncSchema.wcRequestItem,
                 WatchSyncSchema.wcItemIdField: entry.id],
                replyHandler: nil, errorHandler: nil)
            lastTransport[entry.id] = "WCSession (requested)"
        }
        statusMessage = visibleMissing.isEmpty
            ? "Requesting the remaining items from iPhone…"
            : "Requesting \(visibleMissing.count) item(s) from iPhone…"
        refreshWCDiagnostics()
    }

    // MARK: WC requests

    private func requestManifestOverWC() async -> Data? {
        await withCheckedContinuation { (cont: CheckedContinuation<Data?, Never>) in
            let once = ResumeOnce()
            WCSession.default.sendMessage(
                [WatchSyncSchema.wcRequestField: WatchSyncSchema.wcRequestManifest],
                replyHandler: { reply in
                    if once.fire() { cont.resume(returning: reply[WatchSyncSchema.wcManifestDataField] as? Data) }
                },
                errorHandler: { _ in if once.fire() { cont.resume(returning: nil) } }
            )
            // HARD TIMEOUT: a phone that receives the message but never replies
            // (and whose errorHandler doesn't fire) must not hang refresh()
            // forever — that left `isRefreshing` stuck true and the sync looked
            // frozen mid-run. After 8s, give up the WC manifest and move on.
            DispatchQueue.main.asyncAfter(deadline: .now() + 8) {
                if once.fire() { cont.resume(returning: nil) }
            }
        }
    }

}

// MARK: - WCSessionDelegate

extension WatchSyncCoordinator: WCSessionDelegate {

    #if os(iOS)
    // iOS-only WCSessionDelegate requirements (they don't exist on watchOS):
    // the phone must survive an unpaired/switched watch. Re-activate after a
    // deactivation so the session keeps working when the user switches watches.
    nonisolated func sessionDidBecomeInactive(_ session: WCSession) {}
    nonisolated func sessionDidDeactivate(_ session: WCSession) {
        session.activate()
    }
    #endif

    nonisolated func session(_ session: WCSession, activationDidCompleteWith activationState: WCSessionActivationState, error: Error?) {
        let reachable = session.isReachable
        let context = session.receivedApplicationContext
        Self.logger.notice("⌚️ activationDidComplete — state=\(activationState.rawValue) reachable=\(reachable, privacy: .public) error=\(error?.localizedDescription ?? "nil", privacy: .public)")
        Task { @MainActor in
            self.phoneReachable = reachable
            self.refreshWCDiagnostics()
            self.importContext(context)
        }
    }

    nonisolated func sessionReachabilityDidChange(_ session: WCSession) {
        let reachable = session.isReachable
        Self.logger.notice("⌚️ reachabilityDidChange — reachable=\(reachable, privacy: .public)")
        Task { @MainActor in
            self.phoneReachable = reachable
            self.refreshWCDiagnostics()
            // The phone just came back within range — KEEP TRYING: resume the
            // sync for anything still missing instead of waiting for the next
            // manual/launch refresh.
            if reachable, let p = self.syncProgress, !p.isComplete, !self.isRefreshing {
                Task { await self.refresh() }
            }
        }
    }

    nonisolated func session(_ session: WCSession, didReceiveApplicationContext applicationContext: [String: Any]) {
        Task { @MainActor in
            self.importContext(applicationContext)
            self.reportHeldItemsToPhone()
        }
    }

    @MainActor
    private func importContext(_ context: [String: Any]) {
        if let keyData = context[WatchSyncSchema.wcKeyField] as? Data {
            if WatchMediaKeyStore.importKey(keyData) {
                hasKey = true
            }
        }
        if let rev = context[WatchSyncSchema.wcManifestRevField] as? Int,
           rev > (store.manifest?.rev ?? 0) {
            Task { await self.refresh() }
        }
    }

    nonisolated func session(_ session: WCSession, didReceive file: WCSessionFile) {
        let metadata = file.metadata ?? [:]
        guard let id = metadata[WatchSyncSchema.wcItemIdField] as? String else {
            Self.logger.error("⌚️ didReceive file: — arrival with NO item id in metadata; ignored")
            return
        }
        // The inbox file is reaped when this delegate returns — move it
        // out synchronously, then hand off to the main actor.
        let holding = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("wc-arrival-\(UUID().uuidString).esw")
        do {
            try FileManager.default.moveItem(at: file.fileURL, to: holding)
        } catch {
            Self.logger.error("⌚️ didReceive file:(\(id, privacy: .public)) — could not move inbox file: \(error.localizedDescription, privacy: .public)")
            return
        }
        Self.logger.notice("⌚️ didReceive file:(\(id, privacy: .public)) — adopting WC arrival into the player cache")
        Task { @MainActor in
            self.store.adoptBlob(id: id, from: holding)
            self.downloading.remove(id)
            self.receivedFileCount += 1
            self.lastReceivedItemID = id
            self.lastTransport[id] = "WCSession"
            self.lastError[id] = nil
            self.recomputeProgress()   // a pushed blob just landed — advance the bar
            self.refreshWCDiagnostics()
        }
    }
}
