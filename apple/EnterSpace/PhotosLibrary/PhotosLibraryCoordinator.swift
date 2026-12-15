//
//  PhotosLibraryCoordinator.swift
//  Enter Space
//
//  @MainActor view-model backing the Photos Library host UI. It:
//    * lazily creates + owns the shared encrypted `MediaIndexStore`
//      (app-group DB path + stable "media-index" KEK — same triple-tier
//      durability the Theater/ArtworkCache caches use),
//    * manages linked source folders (add/remove/list) directly in the
//      store's `sources` table (the index is the source of truth — no
//      separate defaults copy like Theater, since the store already
//      persists sources),
//    * scans each source with `MediaIndexScanner` over the production
//      `RcloneMediaSourceListing`, publishing per-source progress + summary
//      counts so the UI can show a progress chip like Theater's,
//    * tracks whether the index currently holds any items so the host can
//      pick the right of its three states.
//
//  iOS/macOS only — excluded from the EnterSpaceTV target (membership
//  exception + the `#if !os(tvOS)` guard below), mirroring TheaterLibrary.
//

#if !os(tvOS)

import Foundation
import SwiftUI
import Combine
#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif

@MainActor
final class PhotosLibraryCoordinator: ObservableObject {

    // Linked source folders (mirrors the store's `sources` table).
    @Published private(set) var sources: [MediaIndexSource] = []

    /// True once we've confirmed the index holds ≥1 item — drives the host's
    /// "has sources but nothing scanned yet" vs. "browse" split.
    @Published private(set) var hasItems = false

    /// Running total of items currently in the index — surfaced in the
    /// floating progress pill so the user sees the library growing live.
    @Published private(set) var indexedItemCount = 0

    /// Bumped every time the index gains items while a scan is live. The
    /// browse view observes this to re-query the timeline sections so newly
    /// scanned media appears without the user waiting for the whole scan.
    @Published private(set) var liveReloadToken = 0

    // Scan progress — parallels TheaterLibrary.Phase.
    enum Phase: Equatable {
        case idle
        case scanning(source: String)
        case failed(String)
    }
    @Published private(set) var phase: Phase = .idle
    @Published private(set) var hasScannedOnce = false

    /// True while `scanAll`/`scan` is running — drives the floating pill and
    /// the "don't show the empty state yet" guard.
    var isScanning: Bool {
        if case .scanning = phase { return true }
        return false
    }

    /// The floating pill's headline while scanning; nil when idle/failed.
    /// Live scan progress, or nil when idle.
    @Published private(set) var scanProgress: MediaIndexScanProgress?

    /// 0…1 for a determinate bar, nil while there's no denominator.
    var scanFraction: Double? { scanProgress?.fraction }

    var scanProgressText: String? {
        switch phase {
        case .scanning(let source):
            // Say what it's DOING and how far along. The old readout was
            // "N indexed" — a count of DB rows, which tells you nothing about
            // how much is left and, on a rescan of an unchanged library,
            // never moves at all.
            guard let p = scanProgress else { return "Scanning \(source)…" }
            switch p.stage {
            case .listing:
                // One recursive listing; it genuinely can't report partials.
                return "Scanning \(source) — listing files…"
            case .ingesting:
                return "Scanning \(source) — adding \(p.done.formatted()) of \(p.total.formatted())"
            case .sidecars:
                return "Scanning \(source) — metadata \(p.done.formatted()) of \(p.total.formatted())"
            case .reading:
                guard p.total > 0 else { return "Scanning \(source)…" }
                let pct = Int((p.fraction ?? 0) * 100)
                return "Scanning \(source) — \(p.done.formatted()) of \(p.total.formatted()) (\(pct)%)"
            }
        case .failed, .idle:
            return nil
        }
    }

    /// The shared encrypted index. Created lazily on first access so opening
    /// the window doesn't touch the DB until we actually need it; nil until
    /// then. Errors leave it nil and surface as a `.failed` phase.
    private var storeCache: MediaIndexStore?
    private var storeInitFailure: String?

    private var scanTask: Task<Void, Never>?
    /// Polls the item count while a scan runs so the timeline grows live.
    private var livePollTask: Task<Void, Never>?

    /// The E2EE cross-device remote cache (publishes after a scan, pulls on
    /// load). Nil until the store + remote-cache key both resolve; when the
    /// key can't be read (device locked) or the feature is globally off, this
    /// stays nil and the coordinator runs local-only. Built lazily so the
    /// local DB remains the source of truth + offline fallback.
    private var remoteCacheBuilt = false
    private var remoteCacheValue: RemoteIndexCache?

    /// iCloud KVS external-change subscription — adopts a newer roamed
    /// source list published by another device (Mac/iPhone/Apple TV) live,
    /// and re-pulls sources another device POKED after publishing a slice
    /// (partial mid-scan heartbeats included), so this device's timeline
    /// grows while a peer's scan is still running.
    private var roamingObserver: AnyCancellable?
    /// Diff tracker over the Photos poke dict — pulls only changed sources.
    private let pokeTracker = RemoteCachePokeTracker(namespace: RemoteIndexCache.namespace)
    /// App-activation subscription — belt-and-braces re-probe of every
    /// source's `manifest.meta` on foreground (iCloud KVS pokes can lag).
    private var foregroundObserver: AnyCancellable?
    /// Floor between foreground-triggered probe passes (Cmd-Tab on the Mac
    /// fires activation constantly; the probe is tiny but not free).
    private var lastForegroundPull = Date.distantPast
    private static let foregroundPullFloor: TimeInterval = 30

    /// When this coordinator was built — app launch, in practice.
    private let launchedAt = Date()

    /// How long after launch the first foreground pull waits.
    ///
    /// The FIRST activation of a process is the launch itself, and the pull it
    /// fires is the most expensive thing this coordinator does: it merges the
    /// published slices into `media-index.sqlite` and rebuilds their FTS5 rows.
    /// Sampling a launch showed it holding ~250% CPU with 873 of 896 frames
    /// inside that merge, which is what made the app feel frozen for its first
    /// minute — every media query queues behind the store while it runs.
    ///
    /// Nothing is skipped: the pull still happens, just after the app is up and
    /// interactive. Later activations (Cmd-Tab) are already past the grace
    /// window and pull immediately, subject to `foregroundPullFloor`.
    private static let launchPullGrace: TimeInterval = 20

    /// A scheduled sync wrote files — rescan any source it landed in.
    /// Complements (not replaces) `PhotosScanTrigger`: this arm handles the
    /// window-open case immediately; the trigger records a durable hint for the
    /// window-closed case. Both firing is harmless — `drain()` makes the hint a
    /// no-op once this has already scanned.
    private var syncWriteObserver: AnyCancellable?

    /// Sources whose scan failed this session, with the time of the failure.
    /// Deliberately NOT persisted: a failed scan never writes `lastScan`, so
    /// without this an unreachable remote would re-attempt a 600s-timeout
    /// listing on every single window open. A relaunch should still retry —
    /// the user has probably fixed the remote by then.
    private var scanFailureBackoff: [String: Date] = [:]
    private static let scanFailureBackoffInterval: TimeInterval = 5 * 60

    /// How stale a source's last completed scan must be before the library
    /// re-lists it. Per-source (the stamp lives in `scan_state`), so a small
    /// source going stale can't force a 63k-file source to re-walk.
    static let autoScanCooldown = MediaLibraryScanPolicy.autoScanCooldown

    /// APP-LIFETIME. Photos indexing must not require the Photos WINDOW to be
    /// open — this is a menu-bar app, and a library that only updates while
    /// you're staring at it isn't automatic in any useful sense.
    ///
    /// This used to be a per-window `@StateObject`, which meant the coordinator
    /// (and with it the cooldown scan, the sync-write scan, and the thumbnail
    /// backfill's kick) simply didn't exist while the window was closed — which
    /// is most of the time. `PhotosScanTrigger` papered over it by recording
    /// durable hints for next open; now it can just scan.
    ///
    /// Hosts observe this with `@ObservedObject`, NOT `@StateObject` —
    /// @StateObject would have the view claim ownership of an instance it
    /// doesn't own.
    static let shared = PhotosLibraryCoordinator()

    /// True while a Photos window is up. Drives how hard we're willing to work:
    /// a scan the user is watching gets foreground concurrency; a background
    /// one stays out of the way.
    private var windowIsOpen = false

    init() {
        roamingObserver = NotificationCenter.default
            .publisher(for: NSUbiquitousKeyValueStore.didChangeExternallyNotification)
            .receive(on: RunLoop.main)
            .sink { [weak self] notification in
                guard let self else { return }
                let sourcesChanged = MediaSourceRoaming.changedDomains(in: notification).contains(.photos)
                let poked = RemoteCachePoke.changedNamespaces(in: notification)
                    .contains(RemoteIndexCache.namespace)
                guard sourcesChanged || poked else { return }
                Task { [weak self] in
                    guard let self else { return }
                    var adopted = false
                    if sourcesChanged {
                        adopted = await self.adoptRoamedSourcesIfNewer()
                    }
                    guard adopted || poked else { return }
                    // A newer source LIST pulls everything; a bare poke pulls
                    // just the sources whose published generation moved.
                    let only = adopted ? nil : self.pokeTracker.changedSourceKeys()
                    await self.pullRemoteCache(only: only)
                    await self.refreshHasItems(bumpLiveToken: true)
                }
            }
        #if canImport(UIKit)
        let activationNote = UIApplication.willEnterForegroundNotification
        #elseif canImport(AppKit)
        let activationNote = NSApplication.didBecomeActiveNotification
        #endif
        foregroundObserver = NotificationCenter.default
            .publisher(for: activationNote)
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                guard let self,
                      Date().timeIntervalSince(self.lastForegroundPull) >= Self.foregroundPullFloor,
                      !self.sources.isEmpty else { return }
                self.lastForegroundPull = Date()
                let settle = Self.launchPullGrace - Date().timeIntervalSince(self.launchedAt)
                Task { [weak self] in
                    guard let self else { return }
                    if settle > 0 {
                        try? await Task.sleep(nanoseconds: UInt64(settle * 1_000_000_000))
                        guard !Task.isCancelled else { return }
                    }
                    await self.pullRemoteCache()
                    await self.refreshHasItems(bumpLiveToken: true)
                }
            }
        syncWriteObserver = NotificationCenter.default
            .publisher(for: .scheduledSyncDidWriteFiles)
            // Syncs often complete in bursts; debounce so a batch produces one
            // scan pass instead of a train of cancel-and-restart.
            .debounce(for: .seconds(2), scheduler: RunLoop.main)
            .sink { [weak self] note in
                guard let self, !self.isScanning else { return }
                let remote = note.userInfo?["remote"] as? String
                guard let path = note.userInfo?["path"] as? String else { return }
                let targets = self.sources.filter {
                    PhotosPathMatch.overlaps(
                        writeRemote: remote, writePath: path,
                        sourceRemote: $0.remote, sourcePath: $0.path
                    )
                }
                guard !targets.isEmpty else { return }
                self.scanTask?.cancel()
                self.scanTask = Task { [weak self] in
                    await self?.performScan(targets: targets)
                }
            }
    }

    // MARK: - Store

    /// The encrypted index store, built on first use. Nil only if init failed
    /// (bad KEK / unwritable container) — callers treat nil as "unavailable".
    var store: MediaIndexStore? {
        if let storeCache { return storeCache }
        if storeInitFailure != nil { return nil }
        do {
            let url = MediaIndexStore.defaultURL()
            try? FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            let store = try MediaIndexStore(
                at: url,
                kekSource: MediaIndexStore.defaultKEKSource()
            )
            storeCache = store
            // Once-per-launch junk repair: purge dot-directory rows that
            // pre-exclusion scans ingested (own `.enterspace/` thumbnails).
            store.scheduleExcludedPathRepair()
            return store
        } catch {
            storeInitFailure = error.localizedDescription
            phase = .failed(String(localized: "Couldn't open the photo index: \(error.localizedDescription)"))
            return nil
        }
    }

    /// The remote index cache, built on first use. Nil when the feature is
    /// globally disabled, the store is unavailable, or the remote-cache key
    /// can't be resolved yet (device locked) — all treated as "local-only".
    private var remoteCache: RemoteIndexCache? {
        if remoteCacheBuilt { return remoteCacheValue }
        remoteCacheBuilt = true
        guard RemoteIndexCachePreferences.globalEnabled,
              let store,
              let key = MediaIndexStore.remoteCacheKey() else {
            return nil
        }
        remoteCacheValue = RemoteIndexCache(
            store: store,
            key: key,
            thumbnailSource: PhotosRemoteThumbnailSource()
        )
        return remoteCacheValue
    }

    // MARK: - Lifecycle

    /// Load persisted sources + prime `hasItems`. Call from the host's `.task`.
    ///
    /// Ordering matters: we pull the encrypted remote cache slice for each
    /// source FIRST so the timeline fills from a peer device's scan instantly,
    /// then `refreshHasItems` reflects the merged rows. A later light scan only
    /// reconciles deltas. The local DB is always the source of truth/fallback,
    /// so a failed/absent pull just leaves the local state untouched.
    /// A Photos window appeared. Only affects how hard scans work — the
    /// coordinator itself is app-lifetime now.
    func windowDidOpen() { windowIsOpen = true }
    func windowDidClose() { windowIsOpen = false }

    func load() async {
        await refreshSources()
        // Drop rows no linked folder claims any more (orphaned sources, and
        // peer rows imported under the publisher's remote nickname). Must run
        // AFTER refreshSources so `sources` is authoritative, and BEFORE the
        // counts below so the timeline never shows the inflated total.
        await purgeUnclaimedItems()
        // LOCAL truth first: hasItems from the on-device index is a cheap
        // SQLite query — publish it before any network so the window jumps
        // straight into the already-scanned library instead of flashing the
        // welcome/folder picker while a slow remote pull round-trips.
        await refreshHasItems()
        // Adopt a newer roamed source list (or bootstrap-publish a local
        // list that pre-dates roaming) BEFORE pulling, so the pull covers
        // folders linked on another device.
        _ = await adoptRoamedSourcesIfNewer()
        MediaSourceRoaming.bootstrapPublishIfUnpublished(roamedSnapshot(), domain: .photos)
        await pullRemoteCache()
        await refreshHasItems()
        // Proactively pre-generate thumbnails for indexed items the user
        // hasn't scrolled to (mirror-checkpointed, so this resumes wherever
        // the last launch stopped). Runs in the app process — it keeps going
        // after the Photos window closes — and parks itself while a scan is
        // live, so kicking here is safe even when scanAll follows.
        startThumbnailBackfill()
        // Finally, re-list anything stale (or that a sync wrote into while this
        // window was closed). Last, so the timeline is already populated from
        // local + peer data before the network walk starts.
        await autoScanIfNeeded()
    }

    /// Hand the store to the app-lifetime backfill orchestrator (no-op when
    /// the feature is toggled off or the store is unavailable).
    private func startThumbnailBackfill() {
        guard let store else { return }
        PhotosThumbnailBackfill.shared.kick(store: store)
    }

    /// Start pre-generating thumbnails without a window.
    ///
    /// The backfill is already app-lifetime, power-gated (external power on iOS
    /// unless `allowOnBattery`; never in Low Power Mode) and mirror-checkpointed
    /// — it just had no way to START until the Photos window opened and the
    /// coordinator kicked it. So thumbnails were only ever "warmed up" for
    /// people who'd already opened the thing they were being warmed for.
    func startBackgroundThumbnails() async {
        if sources.isEmpty { await refreshSources() }
        guard !sources.isEmpty else { return }
        startThumbnailBackfill()
    }

    /// Pull linked sources' slices (if present) and merge them. `only`
    /// restricts the pass to specific source ids (the poke path); nil pulls
    /// everything. Absent `.enterspace/` folders are graceful no-ops. Runs at
    /// low priority and never blocks the UI beyond the merge itself.
    private func pullRemoteCache(only: Set<String>? = nil) async {
        guard let remoteCache else { return }
        let targets = sources.filter { only?.contains($0.id) ?? true }
        // A pull writes into `media-index.sqlite`, which lives in the App
        // Group — so it must never be mid-transaction when the process
        // suspends (0xdead10cc). The assertion buys the runway to reach a
        // commit boundary; `importSlice` then stops at that boundary and
        // leaves the rest for the next pull. Without it, the most common
        // sequence in the wild — foreground, pull starts, user switches away
        // seconds later — killed the app, which is what App Review saw.
        // fputs, NOT print: StderrCapture redirects STDERR_FILENO only, and
        // print() goes to stdout — which nothing captures, so print diagnostics
        // are invisible in stderr.log and in a sysdiagnose.
        fputs("📥 Photos: remote-cache pull starting for \(targets.count) source(s)\n", stderr)
        await AppSuspensionGate.withAssertion("PhotosRemoteCachePull") {
            for source in targets {
                let merged = await remoteCache.pull(source: source)
                if merged > 0 { liveReloadToken &+= 1 }
                fputs("📥 Photos: pulled \(source.remote) — merged \(merged) item(s)\n", stderr)
                if AppSuspensionGate.isSuspending {
                    // The interesting line: proof we walked away from the
                    // write lock instead of being killed holding it.
                    fputs("⏸️ Photos: pull stopped early — app is suspending\n", stderr)
                    break
                }
            }
        }
        fputs("📥 Photos: remote-cache pull finished\n", stderr)
    }

    /// The storage this library is made of, read from the index without
    /// opening the library; nil when the index is unavailable.
    func linkedRemotes() async -> [String]? {
        guard store != nil else { return nil }
        if sources.isEmpty { await refreshSources() }
        return sources.map(\.remote)
    }

    private func refreshSources() async {
        guard let store else { sources = []; return }
        do {
            sources = try await store.sources()
        } catch {
            sources = []
        }
    }

    /// Purge index rows no linked folder claims. Best-effort: a failure here
    /// must never block the library from opening — the rows are wrong, not
    /// dangerous, and the next open retries.
    private func purgeUnclaimedItems() async {
        guard let store else { return }
        do {
            let removed = try await store.purgeUnclaimedItems()
            if removed > 0 {
                print("🧹 Photos: purged \(removed) unclaimed index row(s)")
            }
        } catch {
            print("⚠️ Photos: unclaimed-row purge failed: \(error.localizedDescription)")
        }
    }

    /// Sum section item counts at month zoom to learn whether anything has been
    /// indexed yet + the running total.
    ///
    /// NOT for the live poll — `sections` selects and sorts EVERY dated row and
    /// buckets it in Swift. Use `refreshItemCount` for anything that repeats;
    /// this is for load and scan-end boundaries only.
    private func refreshHasItems(bumpLiveToken: Bool = false) async {
        guard let store else { hasItems = false; indexedItemCount = 0; return }
        do {
            let sections = try await store.sections(zoom: .month, filter: .all)
            let total = sections.reduce(0) { $0 + $1.itemCount }
            apply(total: total, bumpLiveToken: bumpLiveToken)
        } catch {
            hasItems = false
        }
    }

    /// The cheap heartbeat: a COUNT(*) instead of a full sort+bucket of the
    /// table. The 500ms live poll ran `refreshHasItems` twice a second on the
    /// same actor the scan was writing to — on a 63k-item library that was the
    /// single largest avoidable cost in the scan path.
    ///
    /// Equivalent by construction: `sections(filter: .all)` appends a "No Date"
    /// bucket for null capture_ts, so its counts sum to `itemCount()`.
    private func refreshItemCount(bumpLiveToken: Bool = false) async {
        guard let store else { hasItems = false; indexedItemCount = 0; return }
        do {
            apply(total: try await store.itemCount(), bumpLiveToken: bumpLiveToken)
        } catch {
            hasItems = false
        }
    }

    private func apply(total: Int, bumpLiveToken: Bool) {
        let grew = total != indexedItemCount
        indexedItemCount = total
        hasItems = total > 0
        if bumpLiveToken && grew {
            liveReloadToken &+= 1
        }
    }

    // MARK: - Sources

    func addSource(remote: String, path: String) {
        guard let store else { return }
        Task {
            do {
                _ = try await store.addSource(remote: remote, path: path)
                await refreshSources()
                publishRoamedSources()
            } catch {
                phase = .failed("Couldn't add folder: \(error.localizedDescription)")
            }
        }
    }

    func removeSource(_ source: MediaIndexSource) {
        guard let store else { return }
        // Unlinking a folder unlinks its mirrors too.
        MediaMirrorConfigStore.shared.removeGroup(primaryRemote: source.remote, path: source.path,
                                                  domain: .photos)
        Task {
            do {
                try await store.removeSource(id: source.id)
                await refreshSources()
                await refreshHasItems()
                publishRoamedSources()
            } catch {
                phase = .failed("Couldn't remove folder: \(error.localizedDescription)")
            }
        }
    }

    // MARK: - Roamed source list (iCloud KVS)

    /// The current store sources as the roamed payload shape.
    private func roamedSnapshot() -> [MediaSourceRoaming.Source] {
        sources.map { MediaSourceRoaming.Source(remote: $0.remote, path: $0.path) }
    }

    /// Publish the source list after an intentional add/remove so every
    /// other device (Mac/iPhone/Apple TV) mirrors it.
    private func publishRoamedSources() {
        MediaSourceRoaming.publish(roamedSnapshot(), domain: .photos)
    }

    /// Whole-list LWW adoption: when a NEWER roamed list exists, make the
    /// store's `sources` table match it — add missing folders, remove ones
    /// no longer in the list (which prunes their indexed rows, same as a
    /// manual remove). Returns true when anything was applied.
    @discardableResult
    private func adoptRoamedSourcesIfNewer() async -> Bool {
        guard let store,
              let pending = MediaSourceRoaming.pendingAdoption(.photos) else { return false }
        let desired = Set(pending.sources.map(\.normalizedID))
        let localByID = Dictionary(
            sources.map { (MediaSourceRoaming.Source(remote: $0.remote, path: $0.path).normalizedID, $0) },
            uniquingKeysWith: { first, _ in first }
        )
        do {
            for source in sources where !desired.contains(
                MediaSourceRoaming.Source(remote: source.remote, path: source.path).normalizedID) {
                try await store.removeSource(id: source.id)
            }
            for roamedSource in pending.sources where localByID[roamedSource.normalizedID] == nil {
                _ = try await store.addSource(remote: roamedSource.remote, path: roamedSource.path)
            }
        } catch {
            // Leave the adopted marker untouched — retry on the next pass.
            await refreshSources()
            return false
        }
        MediaSourceRoaming.markAdopted(pending.generation, domain: .photos)
        await refreshSources()
        return true
    }

    // MARK: - Scanning

    var isBusy: Bool {
        if case .scanning = phase { return true }
        return false
    }

    /// Poll the index size roughly twice a second while a scan runs so the
    /// timeline sections grow live (the scanner writes to the store off the
    /// main actor; this is the cheap "did anything land yet?" heartbeat).
    private func startLivePolling() {
        livePollTask?.cancel()
        livePollTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 500_000_000)
                if Task.isCancelled { return }
                await self?.refreshItemCount(bumpLiveToken: true)
            }
        }
    }

    private func stopLivePolling() {
        livePollTask?.cancel()
        livePollTask = nil
    }

    // MARK: - Mid-scan publish heartbeat

    /// New-item growth that triggers a partial publish before the 60s
    /// heartbeat interval does (whichever comes first).
    private static let heartbeatItemThreshold = 1_000

    /// While `source` is scanning, watch the live item count (maintained by
    /// the 500ms poll above) and schedule a partial `.enterspace/` publish
    /// every ~1,000 newly indexed items or ~60s — only when the count grew.
    /// Rides the same debounced low-QoS path as the completion publish; the
    /// 5s tick keeps it far above the publisher's 4s debounce so heartbeats
    /// never starve a pending upload. nil when the remote cache is off.
    private func startPublishHeartbeat(for source: MediaIndexSource) -> Task<Void, Never>? {
        guard let remoteCache else { return nil }
        let baseline = indexedItemCount
        return Task { [weak self] in
            // Publish whatever is ALREADY indexed the moment the scan starts.
            // A resumed/incremental scan over a large existing index adds few
            // or no NEW items (the cursor skips unchanged files), so the
            // growth-gated heartbeat below stays silent and peers would see
            // nothing until full completion — e.g. an interrupted first scan
            // leaves tens of thousands of indexed items unpublished. The
            // generation gate makes this free when the manifest is current.
            if baseline > 0 {
                await remoteCache.schedulePublishPartial(source: source)
            }
            var heartbeat = RemoteCacheHeartbeat(
                itemThreshold: Self.heartbeatItemThreshold, baselineCount: baseline)
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 5_000_000_000)
                guard let self, !Task.isCancelled else { return }
                guard heartbeat.shouldPublish(count: self.indexedItemCount) else { continue }
                await remoteCache.schedulePublishPartial(source: source)
            }
        }
    }

    /// Scan every linked source. Safe to call repeatedly — a running scan is
    /// cancelled and replaced. Used for the first scan of newly added folders
    /// (incremental: unchanged files are skipped).
    func scanAll() {
        scanTask?.cancel()
        scanTask = Task { [weak self] in
            guard let self else { return }
            await self.performScan(targets: self.sources, deepRescan: false)
        }
    }

    /// Full reprocess of the EXISTING index — the "Rescan" toolbar action.
    ///
    /// This is the user-facing fix for the meta-bug: incremental scans skip
    /// unchanged files via the mtime cursor, so a classifier/sidecar change
    /// (360 detection, Apple-Photos favorites) never reaches already-indexed
    /// items. A deep rescan ignores the cursor and re-derives kind + re-applies
    /// every sidecar's favorite/date/GPS over ALL items.
    ///
    /// For instant feedback it first runs the cheap in-place `reclassifyPano360`
    /// (no remote reads) so existing 360s flip immediately, then kicks the full
    /// deep rescan which also re-applies favorites from sidecars.
    func rescanDeep() {
        scanTask?.cancel()
        scanTask = Task { [weak self] in
            guard let self else { return }
            // Fast path: correct 360 kinds in-place before the (slower) full
            // reprocess, so the grid updates the moment the user hits Rescan.
            if let store = self.store {
                if let promoted = try? await store.reclassifyPano360(), promoted > 0 {
                    self.liveReloadToken &+= 1
                }
            }
            await self.performScan(targets: self.sources, deepRescan: true)
        }
    }

    /// Scan-on-open, cooldown-gated.
    ///
    /// Photos never used to scan by itself — opening the library only pulled
    /// peers' published slices, so media added by a sync (or by another app, or
    /// on another device) sat invisible until the user found "Scan Now". Theater
    /// has self-kicked on first appearance for ages; this is the Photos
    /// equivalent, plus a cooldown because a scan here is a full recursive
    /// listing of the tree, not a cheap probe.
    ///
    /// Sources flagged by a sync while this window was closed bypass the
    /// cooldown — we know something changed, so staleness is beside the point.
    func autoScanIfNeeded() async {
        guard !isScanning, store != nil else { return }
        // Windowless callers never ran `load()`, so `sources` would still be
        // empty and the guard below would silently bail — the whole point is to
        // work with no window, so populate it here. Cheap (one SQLite read) and
        // idempotent when the window already did it.
        if sources.isEmpty {
            await refreshSources()
        }
        guard !sources.isEmpty else { return }

        let hints = PhotosPendingScan.drain()
        var targets = await staleSources()
        for source in sources where !targets.contains(where: { $0.id == source.id }) {
            let hinted = hints.contains {
                PhotosPathMatch.overlaps(
                    writeRemote: $0.remote, writePath: $0.path,
                    sourceRemote: source.remote, sourcePath: source.path
                )
            }
            if hinted { targets.append(source) }
        }
        guard !targets.isEmpty else { return }

        scanTask?.cancel()
        scanTask = Task { [weak self] in
            await self?.performScan(targets: targets)
        }
    }

    /// Sources whose last completed scan is missing or older than the cooldown,
    /// excluding any that failed recently enough to still be backing off.
    private func staleSources() async -> [MediaIndexSource] {
        guard let store else { return [] }
        let now = Date()
        var stale: [MediaIndexSource] = []
        for source in sources {
            if let failedAt = scanFailureBackoff[source.id],
               now.timeIntervalSince(failedAt) < Self.scanFailureBackoffInterval {
                continue
            }
            let lastScan = (try? await store.scanState(sourceID: source.id))??.lastScan
            guard let lastScan else { stale.append(source); continue }
            if now.timeIntervalSince(lastScan) >= Self.autoScanCooldown {
                stale.append(source)
            }
        }
        return stale
    }

    /// Scan a single source (used by the per-source menu, if desired).
    func scan(source: MediaIndexSource) {
        scanTask?.cancel()
        scanTask = Task { [weak self] in
            await self?.performScan(targets: [source], deepRescan: false)
        }
    }

    private func performScan(targets: [MediaIndexSource], deepRescan: Bool = false) async {
        // A scan writes the App Group SQLite index for minutes. Without a
        // background assertion the app could be suspended mid-transaction, and
        // iOS kills a process that suspends holding that lock (0xdead10cc, seen
        // on 7.6.2 build 1229 after a long background). The assertion gives an
        // in-flight chunk the runway to COMMIT; the store's scan writes then
        // stop at the next boundary once `AppSuspensionGate.isSuspending`.
        await AppSuspensionGate.withAssertion("PhotosScan") {
            await self.performScanBody(targets: targets, deepRescan: deepRescan)
        }
    }

    private func performScanBody(targets: [MediaIndexSource], deepRescan: Bool) async {
        guard let store else { return }
        guard !targets.isEmpty else {
            phase = .idle
            return
        }
        // The SCAN YIELDS TO THE USER, not the other way round.
        //
        // A window being open means someone is BROWSING, and the grid fetches
        // every uncached thumbnail through the same rclone listener the deep
        // pass reads through. Four concurrent 256KB scan reads simply outbid
        // the cells the user is looking at, and the grid goes sluggish.
        // Windowless there's nobody to starve, so the scan can have the pipe.
        //
        // (This started out backwards — "window open, they're watching it fill,
        // spend the bandwidth" — which optimised for the progress pill over the
        // photos.)
        let concurrentReads = windowIsOpen ? 2 : 4
        let progressGate = ScanProgressGate()

        // The listing/scanner are Sendable; scan work happens off the main
        // actor (RcloneMediaSourceListing hops to @MainActor only for the
        // rclone RC calls themselves — the heavy diffing/reads are on its
        // own queues + the store actor).
        let scanner = MediaIndexScanner(
            store: store,
            // Mirrored folders list as ONE folder (every copy merged, each
            // file once) and read from the fastest reachable copy.
            listing: MirroredMediaSourceListing(base: RcloneMediaSourceListing()),
            maxConcurrentReads: concurrentReads
        ) { [weak self] progress in
            // Fires off the scan's executor — once PER FILE during the EXIF
            // read phase (hundreds/sec). Every publish re-evaluates the host
            // view, the library root and the timeline under it on the main
            // thread, so a raw per-file feed starved scrolling while a scan
            // ran. The pill only needs a few updates a second; stage changes
            // and the finish always go through.
            guard progressGate.shouldPublish(progress) else { return }
            Task { @MainActor [weak self] in self?.scanProgress = progress }
        }

        startLivePolling()
        // Park the thumbnail backfill while the scan saturates the store +
        // RC listener; resume (and sweep the newly indexed items) when the
        // scan ends — success, failure, or cancellation alike.
        PhotosThumbnailBackfill.shared.setScanning(true)
        defer {
            stopLivePolling()
            scanProgress = nil
            PhotosThumbnailBackfill.shared.setScanning(false)
            startThumbnailBackfill()
        }

        for source in targets {
            if Task.isCancelled { return }
            phase = .scanning(source: source.displayName)
            // Heartbeat: while THIS source scans, ship partial (light,
            // metadata-only) slices so peer devices' timelines grow live —
            // no waiting for scan completion. The final full publish below
            // still delivers thumbnails + GC.
            let heartbeat = startPublishHeartbeat(for: source)
            do {
                _ = try await scanner.scan(source: source, deepRescan: deepRescan)
                scanFailureBackoff[source.id] = nil
            } catch MediaIndexError.suspended {
                // Backgrounded mid-scan: stopped on purpose at a write boundary.
                // NOT a failure (no backoff, no error banner): `lastScan` is
                // unstamped, so the source is stale and the next foreground
                // auto-scan resumes it.
                heartbeat?.cancel()
                phase = .idle
                return
            } catch {
                heartbeat?.cancel()
                // A failed scan never stamps `lastScan`, so this source stays
                // "stale" forever — back it off so opening the library doesn't
                // re-attempt a 600s-timeout listing every time.
                scanFailureBackoff[source.id] = Date()
                phase = .failed("Scan failed for \(source.displayName): \(error.localizedDescription)")
                await refreshHasItems(bumpLiveToken: true)
                return
            }
            heartbeat?.cancel()
            // Surface each source's results the moment it finishes.
            await refreshHasItems(bumpLiveToken: true)
            // Publish this source's freshly-scanned slice to its remote
            // `.enterspace/` cache (debounced, skipped if generation unchanged,
            // low QoS) so paired devices — especially the tvOS viewer — load it
            // without rescanning. No-op when the feature/remote is disabled.
            if let remoteCache {
                await remoteCache.schedulePublish(source: source)
            }
        }

        if Task.isCancelled { return }
        phase = .idle
        hasScannedOnce = true
        await refreshHasItems(bumpLiveToken: true)
    }

    // MARK: - Deletion (selection actions)

    /// Reconcile the index after files were deleted from the remote.
    ///
    /// Removal is driven by a rescan: the scanner diffs the fresh listing
    /// against its cursor and deletes the ids that vanished. We rescan only the
    /// source(s) the deleted items belonged to so a small delete doesn't
    /// trigger a full-library walk, and the live poll makes the disappearance
    /// visible without blocking.
    func reconcileAfterDelete(items: [MediaIndexItem]) {
        guard !items.isEmpty else { return }
        // Map the deleted items back to their linked sources by remote+path
        // prefix; rescan the union (falls back to all sources if unmatched).
        let affected = sources.filter { source in
            items.contains { item in
                item.remote == source.remote &&
                PhotosPathMatch.hasPathPrefix(item.path, source.path)
            }
        }
        let targets = affected.isEmpty ? sources : affected

        scanTask?.cancel()
        scanTask = Task { [weak self] in
            guard let self else { return }
            await self.performScan(targets: targets)
        }
    }
}

// MARK: - Remote thumbnail source (publish side)

/// Renders a thumbnail JPEG for the remote cache to upload, via the shared
/// `PhotosThumbnailPipeline` (the exact loader + encode the grid and the
/// proactive backfill use; iOS/macOS only — tvOS never publishes). Returns
/// nil for kinds the loader can't render, in which case the item ships
/// without a cached thumb and the viewer falls back to on-the-fly generation
/// for that one. Internal (not private): the thumbnail backfill's publish
/// nudge constructs its own `RemoteIndexCache` around the same source.
struct PhotosRemoteThumbnailSource: RemoteThumbnailSource {
    func thumbnailJPEG(itemID: String, remote: String, path: String) async -> Data? {
        await PhotosThumbnailPipeline.generateJPEG(remote: remote, path: path)
    }
}

// NOTE: `MediaIndexSource.displayName` moved to
// EnterSpaceShared/MediaSourceRoaming.swift so the tvOS target shares it.

/// Rate limiter for scan progress (see the scanner callback). Thread-safe: the
/// callback fires from the scan's executor.
private final class ScanProgressGate: @unchecked Sendable {
    private let lock = NSLock()
    private var lastStage: MediaIndexScanProgress.Stage?
    private var lastPublish = Date.distantPast
    private let minInterval: TimeInterval = 0.25

    func shouldPublish(_ progress: MediaIndexScanProgress) -> Bool {
        lock.lock(); defer { lock.unlock() }
        let now = Date()
        let finished = progress.total > 0 && progress.done >= progress.total
        if progress.stage != lastStage || finished || now.timeIntervalSince(lastPublish) >= minInterval {
            lastStage = progress.stage
            lastPublish = now
            return true
        }
        return false
    }
}

#endif

