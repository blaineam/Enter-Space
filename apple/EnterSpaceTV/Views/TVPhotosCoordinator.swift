//
//  TVPhotosCoordinator.swift
//  EnterSpaceTV
//
//  @MainActor view-model behind the tvOS Photos tab. The Apple TV is a
//  FIRST-CLASS library device: it learns which folders are libraries from
//  the roamed source list in iCloud KVS (published by any device — see
//  MediaSourceRoaming), lets the user link/unlink folders on the TV itself
//  (publishing the edited list back), and — when no peer has published a
//  `.enterspace/media-index/` slice for a source — scans the folder ITSELF
//  and publishes the result so other devices benefit. This coordinator:
//    * lazily opens the same encrypted `MediaIndexStore` (the stable
//      "media-index" KEK roams to the TV via iCloud KVS),
//    * syncs the store's `sources` table to the roamed source list
//      (whole-list LWW; the legacy root+1-level DISCOVERY probe of the
//      configured remotes remains as a last-resort fallback for peers on
//      builds that pre-date roaming),
//    * pulls every source's slice on load via `RemoteIndexCache` and
//      re-queries the timeline sections after each merge so the shelves
//      fill live,
//    * SELF-SCANS any source whose remote has no published manifest
//      (`MediaIndexScanner` compiles on tvOS; low priority, sections grow
//      live) and publishes the metadata slice (`thumbnailSource` stays nil
//      — thumbs render on demand),
//    * serves thumbnails through the pull cache (encrypted local mirror
//      first, remote `.enterspace/media-index/thumbs/` fetch fallback)
//      with an `NSCache` of decoded images on top.
//

import SwiftUI
import Combine
import UIKit
import ImageIO
import os

@MainActor
final class TVPhotosCoordinator: ObservableObject {

    /// Single shared instance so tab switches don't drop the pulled state
    /// (mirrors `TheaterLibrary.shared` on this platform).
    static let shared = TVPhotosCoordinator()


    // MARK: - Published state
    //
    // These are internal (not private(set)) ONLY so hosted view tests can put the
    // Photos tab into each of its states deterministically; the app writes them
    // from inside this class.

    /// Month-zoom timeline sections for the current filter, newest first.
    @Published var sections: [TimelineSection] = []
    /// Linked sources (the store's `sources` table — discovered or merged).
    @Published var sources: [MediaIndexSource] = []
    /// True while the load pipeline (discover → pull → query) is running.
    @Published var isLoading = false
    /// Active browse filter (quick filter row on the home view).
    @Published var filter: MediaFilter = .all
    /// The filter whose `sections()` query last COMPLETED (macOS
    /// PhotosTimelineView's `settledFilter` concept). The home view compares
    /// it against the live `filter` to distinguish "this filter genuinely has
    /// no items" (inline empty message, filter row stays focusable) from
    /// "the query hasn't settled yet" (inline spinner). Without it, an empty
    /// filtered result (e.g. 360° with nothing indexed) while a sync was
    /// running collapsed the whole tab into a bare full-screen spinner with
    /// ZERO focusable views — dead focus engine, "app froze" on real hardware.
    @Published var settledFilter: MediaFilter?
    /// Bumped after every merge/filter change so shelves re-query their items.
    @Published private(set) var reloadToken = 0
    /// Human-readable failure surfaced by the empty state (store init, etc.).
    @Published var failureMessage: String?
    /// Display name of the source the TV is currently SELF-scanning (no peer
    /// published a slice for it), or nil when not scanning. Drives the
    /// progress line on the home view.
    @Published var scanningSourceName: String?

    var hasItems: Bool { sections.contains { $0.itemCount > 0 } }

    // MARK: - Private state

    private var storeCache: MediaIndexStore?
    private var storeInitFailed = false
    private var remoteCacheBuilt = false
    private var remoteCacheValue: RemoteIndexCache?
    private var loadTask: Task<Void, Never>?
    /// The last queued change of the store's folder list.
    private var applyTask: Task<Bool, Never>?
    /// In-flight filter-change query — cancelled and replaced when the user
    /// moves to another chip before the previous query settles, so stale
    /// results can never clobber the newer filter's sections.
    private var filterTask: Task<Void, Never>?
    private var hasLoadedOnce = false
    /// Discovery probes remotes over the network — once per launch is enough
    /// (a manual Refresh re-runs it).
    private var discoveredThisLaunch = false
    /// The remote names handed to the last load — reused when an external
    /// roamed-list change triggers a re-load.
    private var lastRemoteNames: [String] = []
    /// iCloud KVS external-change subscription — re-syncs the store to a
    /// newer roamed source list published by another device, and re-pulls
    /// sources a peer POKED after publishing a slice (mid-scan partial
    /// heartbeats included) so the TV's timeline grows WHILE a Mac/iPhone
    /// scan is still running.
    private var roamingObserver: AnyCancellable?
    /// Diff tracker over the Photos poke dict — pulls only changed sources.
    private let pokeTracker = RemoteCachePokeTracker(namespace: RemoteIndexCache.namespace)
    /// App-activation subscription — belt-and-braces re-probe of every
    /// source's `manifest.meta` on foreground (iCloud KVS pokes can lag).
    private var foregroundObserver: AnyCancellable?
    private var lastForegroundPull = Date.distantPast
    private static let foregroundPullFloor: TimeInterval = 30

    /// Decoded-UIImage layer over the encrypted mirror, keyed by stable id.
    private let decodedThumbs = NSCache<NSString, UIImage>()
    /// Items whose on-TV generation already failed THIS SESSION (file too
    /// big, undecodable, network error). Without this, every merge/window
    /// re-query re-attempted the same doomed multi-MB fetches forever,
    /// keeping the loopback rclone server and the CPU busy while the user
    /// navigated. Cleared on relaunch so transient failures get retried.
    private var failedThumbGenerations: Set<String> = []
    /// Generations currently running (cell fallback or prefetch) — lets the
    /// prefetch pass skip work a visible cell already started.
    private var inFlightThumbGenerations: Set<String> = []

    #if DEBUG
    /// Whether this instance serves the fabricated library. Defaults to the
    /// env switch; tests flip it per instance.
    var synthMode: Bool = TVPhotosCoordinator.synthEnabled
    /// Perf instrumentation subscription (see init) — debug builds only.
    private var perfObserver: AnyCancellable?
    /// Synthetic-library state (see `loadSynthetic()`) — lets the tvOS
    /// simulator reproduce a 40k-item library without any remotes/KEK, for
    /// focus-navigation perf measurement. Debug builds + env-gated only.
    private var synthItems: [String: [MediaIndexItem]] = [:]
    private var synthChurnTask: Task<Void, Never>?
    private var synthChurnCount = 0
    #endif

    /// Query timing instrumentation — debug level only (`log stream --level
    /// debug` on the TV surfaces it; silent in normal use).
    private static let log = os.Logger(subsystem: "com.blaineam.enterspace", category: "TVPhotos")

    /// Bound on how many top-level folders per remote we probe for a
    /// published `.enterspace/media-index/` slice during discovery.
    private static let maxDiscoveryFoldersPerRemote = 40

    /// `store` is a testability seam: tests hand in a store opened on a temp
    /// directory so nothing touches the app-group index. Production always
    /// uses `shared` (store nil → opened lazily from the defaults).
    init(store: MediaIndexStore? = nil, pulledGenerationDefaults: UserDefaults = .standard) {
        storeCache = store
        self.pulledGenerationDefaults = pulledGenerationDefaults
        // Search results and the viewer's placeholder use this cache. The
        // grid keeps its own byte-capped set (TVPhotosGridModel).
        decodedThumbs.countLimit = 200
        decodedThumbs.totalCostLimit = 48 * 1024 * 1024
        #if DEBUG
        // Perf instrumentation: count every objectWillChange this coordinator
        // emits — each one re-renders every view observing it.
        perfObserver = objectWillChange.sink { _ in
            TVPhotosPerf.shared.tick("coordinatorPublish")
        }
        #endif
        roamingObserver = NotificationCenter.default
            .publisher(for: NSUbiquitousKeyValueStore.didChangeExternallyNotification)
            .receive(on: RunLoop.main)
            .sink { [weak self] notification in
                guard let self, self.hasLoadedOnce else { return }
                if MediaSourceRoaming.changedDomains(in: notification).contains(.photos) {
                    self.reload(remoteNames: self.lastRemoteNames)
                } else if RemoteCachePoke.changedNamespaces(in: notification)
                    .contains(RemoteIndexCache.namespace) {
                    // Lighter than a full reload: pull just the poked
                    // sources and re-query — the shelves grow live while the
                    // peer's scan is still running.
                    Task { [weak self] in
                        await self?.pullPokedSources()
                    }
                }
            }
        foregroundObserver = NotificationCenter.default
            .publisher(for: UIApplication.willEnterForegroundNotification)
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                guard let self, self.hasLoadedOnce,
                      Date().timeIntervalSince(self.lastForegroundPull) >= Self.foregroundPullFloor
                else { return }
                self.lastForegroundPull = Date()
                Task { [weak self] in
                    await self?.pullAllSources()
                }
            }
    }

    // MARK: - Store / remote cache (lazy, mirrors PhotosLibraryCoordinator)

    /// The shared encrypted index store, built on first use. Nil only when
    /// init failed (KEK unresolvable / unwritable container) — treated as
    /// "unavailable, retry next launch".
    private var store: MediaIndexStore? {
        if let storeCache { return storeCache }
        if storeInitFailed { return nil }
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
            // pre-exclusion scans (or stale pulled manifests) left behind —
            // the TV never scans, so without this its index keeps showing
            // the app's own `.enterspace/` thumbnails as photos forever.
            store.scheduleExcludedPathRepair()
            return store
        } catch {
            storeInitFailed = true
            failureMessage = "Couldn't open the photo index: \(error.localizedDescription)"
            return nil
        }
    }

    /// The pull-side remote cache. `thumbnailSource` is nil — the TV never
    /// publishes, only pulls. Nil when the feature is off or the key can't
    /// resolve yet (iCloud KVS hasn't synced) — local-only until then.
    private var remoteCache: RemoteIndexCache? {
        if remoteCacheBuilt { return remoteCacheValue }
        guard let store, let key = MediaIndexStore.remoteCacheKey() else {
            // Don't latch `remoteCacheBuilt` — the KEK may arrive via iCloud
            // KVS moments after first launch; retry on the next load pass.
            return nil
        }
        guard RemoteIndexCachePreferences.globalEnabled else {
            remoteCacheBuilt = true
            return nil
        }
        remoteCacheValue = RemoteIndexCache(store: store, key: key, thumbnailSource: nil)
        remoteCacheBuilt = true
        return remoteCacheValue
    }

    /// One launch line: whether the photo index opens, and how many folders it
    /// holds. Never creates a key, and never leaves a failed open latched.
    func logLaunchEvidence() async {
        guard storeCache != nil || StableLocalDBKEK.existingKEKSource(for: .mediaIndex) != nil else {
            tvEvidenceLog("[Launch] photoIndex opened=no key=none")
            return
        }
        guard let store else {
            storeInitFailed = false
            failureMessage = nil
            tvEvidenceLog("[Launch] photoIndex opened=no")
            return
        }
        let count = (try? await store.sources().count) ?? -1
        tvEvidenceLog("[Launch] photoIndex opened=yes sources=\(count)")
    }

    // MARK: - Load / refresh

    /// First-appearance entry point — runs the full pipeline once. Later tab
    /// visits reuse the in-memory state (Refresh re-runs explicitly).
    func loadIfNeeded(remoteNames: [String]) {
        guard !hasLoadedOnce else { return }
        hasLoadedOnce = true
        #if DEBUG
        if synthMode {
            loadSynthetic()
            return
        }
        #endif
        reload(remoteNames: remoteNames)
    }

    /// Full reload: sync to the roamed list → (last-resort) discover → pull
    /// every slice → self-scan unpublished sources → re-query sections.
    /// Safe to call repeatedly; a running load is replaced.
    func reload(remoteNames: [String]) {
        loadTask?.cancel()
        publishedThumbnailPolicy.reset()
        discoveredThisLaunch = false
        lastRemoteNames = remoteNames
        loadTask = Task { [weak self] in
            await self?.performLoad(remoteNames: remoteNames)
        }
    }

    /// Waits for the load started by `reload` / `loadIfNeeded` to finish.
    /// Test seam; nothing in the app awaits it.
    func awaitLoad() async {
        await loadTask?.value
    }

    /// One line per load stage in the app log (EnterSpace.log), so a stall on
    /// a real Apple TV can be placed from a pulled log. A handful of lines
    /// per load; nothing per item.
    private func logStage(_ message: String, since start: ContinuousClock.Instant) {
        let elapsed = ContinuousClock.now - start
        let seconds = Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18
        print("[TVPhotos] \(message) (+\(String(format: "%.1f", seconds))s)")
    }

    private func performLoad(remoteNames: [String]) async {
        // Screenshot automation never touches the network or the index.
        if EnterSpaceScreenshotMode.isActive { return }
        lastRemoteNames = remoteNames
        isLoading = true
        defer { isLoading = false }
        let start = ContinuousClock.now
        logStage("load start, \(remoteNames.count) remotes", since: start)

        await refreshSources()
        logStage("sources: \(sources.count)", since: start)
        // Show whatever the local store already holds instantly.
        await refreshSections()
        logStage("local sections: \(sections.count), items: \(sections.reduce(0) { $0 + $1.itemCount })", since: start)

        // PRIMARY source of truth: the roamed source list in iCloud KVS
        // (published by any device, including this TV). Whole-list LWW —
        // adds AND removes propagate.
        await adoptRoamedSourcesIfNewer()
        logStage("roamed list checked, sources: \(sources.count)", since: start)

        // Last-resort fallback: when nothing was ever roamed and the store
        // is empty, probe the remotes for published slices (covers peers on
        // builds that pre-date source roaming).
        if sources.isEmpty, MediaSourceRoaming.roamed(.photos) == nil, !discoveredThisLaunch {
            discoveredThisLaunch = true
            logStage("no roamed list: probing remotes", since: start)
            await discoverSources(remoteNames: remoteNames)
            await refreshSources()
            logStage("probe done, sources: \(sources.count)", since: start)
        }
        if Task.isCancelled { return }

        if let cache = remoteCache {
            for source in sources {
                if Task.isCancelled { return }
                logStage("pull \(source.displayName)", since: start)
                let merged = await pull(source, cache: cache)
                logStage("pulled \(source.displayName): merged \(merged)", since: start)
                if merged > 0 {
                    await refreshSections()
                    reloadToken &+= 1
                }
            }
        } else {
            logStage("no remote cache (index sync off, or its key has not arrived from iCloud)", since: start)
        }
        // One final query in case an unchanged-generation pull was skipped
        // but the local store changed since the first snapshot.
        await refreshSections()
        logStage("sections after pull: \(sections.count), items: \(sections.reduce(0) { $0 + $1.itemCount })", since: start)

        // Standalone fallback: sources with NO published `.enterspace`
        // manifest anywhere (no Mac/iPhone ever scanned them) get scanned
        // by the TV itself, then published for every other device.
        await selfScanUnpublishedSources()
        logStage("load done", since: start)
    }

    /// Manual rescan of every folder on this Apple TV (Refresh › Scan
    /// Folders on This Apple TV). Replaces a running load.
    func rescanOnThisDevice() {
        loadTask?.cancel()
        loadTask = Task { [weak self] in
            guard let self else { return }
            self.isLoading = true
            defer { self.isLoading = false }
            await self.refreshSources()
            await self.selfScanUnpublishedSources(force: true)
        }
    }

    // MARK: - Pull, remembering what was merged

    /// Where the generation last merged for a source is kept between
    /// launches. Without it every launch downloaded and re-merged each
    /// source's whole manifest (minutes for a 40,000-item library on an
    /// Apple TV) even when nothing had changed.
    private let pulledGenerationDefaults: UserDefaults
    private static func pulledGenerationKey(_ sourceID: String) -> String {
        "tv-photos-pulled-generation.\(sourceID)"
    }

    /// The generation this device already holds for a source, or nil when
    /// none is recorded or the source has no rows (the index lives in
    /// Caches on tvOS, which the system may clear).
    func knownPulledGeneration(for source: MediaIndexSource) async -> Int64? {
        guard let store,
              let recorded = pulledGenerationDefaults.object(
                forKey: Self.pulledGenerationKey(source.id)) as? NSNumber,
              ((try? await store.itemCount(sourceID: source.id)) ?? 0) > 0 else { return nil }
        return recorded.int64Value
    }

    func recordPulledGeneration(_ generation: Int64?, for source: MediaIndexSource) {
        guard let generation else { return }
        pulledGenerationDefaults.set(NSNumber(value: generation),
                                     forKey: Self.pulledGenerationKey(source.id))
    }

    private func pull(_ source: MediaIndexSource, cache: RemoteIndexCache) async -> Int {
        let known = await knownPulledGeneration(for: source)
        let result = await cache.pull(source: source, knownGeneration: known)
        recordPulledGeneration(result.generation, for: source)
        return result.merged
    }

    // MARK: - Poked / foreground re-pull

    /// Pull just the sources whose poke-channel generation moved (a peer
    /// published — possibly a partial, mid-scan slice) and re-query the
    /// sections so the shelves grow live. Generation-gated: sources whose
    /// slice we already merged are a tiny meta probe each.
    private func pullPokedSources() async {
        guard let cache = remoteCache else { return }
        let changed = pokeTracker.changedSourceKeys()
        guard !changed.isEmpty else { return }
        var merged = 0
        for source in sources where changed.contains(source.id) {
            if Task.isCancelled { return }
            merged += await pull(source, cache: cache)
        }
        if merged > 0 {
            await refreshSections()
            reloadToken &+= 1
        }
    }

    /// Foreground belt-and-braces: re-probe EVERY source's `manifest.meta`
    /// regardless of pokes (iCloud KVS can lag) and merge what changed.
    private func pullAllSources() async {
        guard let cache = remoteCache else { return }
        var merged = 0
        for source in sources {
            if Task.isCancelled { return }
            merged += await pull(source, cache: cache)
        }
        if merged > 0 {
            await refreshSections()
            reloadToken &+= 1
        }
    }

    // MARK: - Roamed source list (iCloud KVS)

    /// Whole-list LWW adoption: when a NEWER roamed list exists, make the
    /// store's `sources` table match it — add missing folders, remove ones
    /// no longer listed (which prunes their indexed rows).
    private func adoptRoamedSourcesIfNewer() async {
        guard store != nil,
              let pending = MediaSourceRoaming.listToApply(.photos, localIsEmpty: sources.isEmpty)
        else { return }
        guard await apply(roamedSources: pending.sources) else {
            // Leave the adopted marker untouched — retry on the next pass.
            return
        }
        MediaSourceRoaming.markAdopted(pending.generation, domain: .photos)
        await refreshSections()
        reloadToken &+= 1
    }

    /// Make the store's source list equal the roamed one: add the folders it
    /// lacks, at any depth on the remote, and remove the ones no longer
    /// listed. Returns false when the store refused a change.
    func apply(roamedSources: [MediaSourceRoaming.Source]) async -> Bool {
        await enqueueApply(roamedSources).value
    }

    /// Lists are applied one at a time, in the order they were queued: two
    /// running together would undo each other's folders.
    func enqueueApply(_ roamedSources: [MediaSourceRoaming.Source]) -> Task<Bool, Never> {
        let previous = applyTask
        let task: Task<Bool, Never> = Task { [weak self] in
            _ = await previous?.value
            return await self?.applyNow(roamedSources) ?? false
        }
        applyTask = task
        return task
    }

    private func applyNow(_ roamedSources: [MediaSourceRoaming.Source]) async -> Bool {
        guard let store else { return false }
        await refreshSources()
        let desired = Set(roamedSources.map(\.normalizedID))
        let localIDs = Set(sources.map {
            MediaSourceRoaming.Source(remote: $0.remote, path: $0.path).normalizedID
        })
        do {
            for source in sources where !desired.contains(
                MediaSourceRoaming.Source(remote: source.remote, path: source.path).normalizedID) {
                try await store.removeSource(id: source.id)
            }
            for roamedSource in roamedSources where !localIDs.contains(roamedSource.normalizedID) {
                _ = try await store.addSource(remote: roamedSource.remote, path: roamedSource.path)
            }
        } catch {
            await refreshSources()
            return false
        }
        await refreshSources()
        return true
    }

    /// Change one folder in the roamed list (the TV is a first-class
    /// publisher) without dropping any other, then make the local store match
    /// the merged list.
    private func editRoamedSources(adding: [MediaSourceRoaming.Source] = [],
                                   removing: [MediaSourceRoaming.Source] = [],
                                   then: @escaping @MainActor () async -> Void) {
        let local = sources.map { MediaSourceRoaming.Source(remote: $0.remote, path: $0.path) }
        // When iCloud is not answering the edit runs later.
        let waiting = ICloudKVSGate.shouldAvoidOnThisThread
        MediaSourceRoaming.edit(.photos, adding: adding, removing: removing, local: local) { [weak self] merged in
            guard let applying = self?.enqueueApply(merged) else { return }
            Task {
                // Not applied: forget the marker so the next load retries.
                if await !applying.value {
                    MediaSourceRoaming.markAdopted(0, domain: .photos)
                }
                await then()
            }
        }
        // Show the local change meanwhile.
        if waiting { Task { await then() } }
    }

    // MARK: - On-TV source editing

    /// Link a folder from the TV: register it, publish the roamed list, and
    /// run the pull → self-scan pipeline for it.
    func addSource(remote: String, path: String) {
        guard let store else { return }
        Task { [weak self] in
            guard let self else { return }
            do {
                _ = try await store.addSource(remote: remote, path: path)
            } catch {
                self.failureMessage = "Couldn't add folder: \(error.localizedDescription)"
                return
            }
            await self.refreshSources()
            self.editRoamedSources(adding: [.init(remote: remote, path: path)]) { [weak self] in
                guard let self else { return }
                self.reload(remoteNames: self.lastRemoteNames)
            }
        }
    }

    /// Unlink a folder from the TV: prunes its indexed rows locally and
    /// publishes the shortened list so every device drops it too.
    func removeSource(_ source: MediaIndexSource) {
        guard let store else { return }
        // Unlinking a folder unlinks its mirrors too.
        MediaMirrorConfigStore.shared.removeGroup(primaryRemote: source.remote, path: source.path,
                                                  domain: .photos)
        Task { [weak self] in
            guard let self else { return }
            do {
                try await store.removeSource(id: source.id)
            } catch {
                self.failureMessage = "Couldn't remove folder: \(error.localizedDescription)"
                return
            }
            await self.refreshSources()
            self.editRoamedSources(removing: [.init(remote: source.remote, path: source.path)]) { [weak self] in
                guard let self else { return }
                await self.refreshSections()
                self.reloadToken &+= 1
            }
        }
    }

    // MARK: - Self-scan fallback (TV as publisher)

    /// The Apple TV is a client: it shows the index a Mac or iPhone
    /// published. It scans a folder itself only when it has nothing for that
    /// folder (no rows here and no published index on the remote), or when
    /// the user asks (`force`, from Refresh › Scan Folders on This Apple TV),
    /// which picks up files added since the last index. The scan publishes
    /// its result so other devices can use it. `thumbnailSource` is nil, so
    /// what the TV publishes is metadata only.
    private func selfScanUnpublishedSources(force: Bool = false) async {
        guard let store else { return }
        for source in sources {
            if Task.isCancelled { return }
            if !force {
                // Rows already here: a peer's index was merged, or this TV
                // scanned the folder before. Never rescan on its own.
                if ((try? await store.itemCount(sourceID: source.id)) ?? 0) > 0 { continue }
                guard await !manifestExists(source: source) else { continue }
            }

            scanningSourceName = source.displayName
            defer { scanningSourceName = nil }
            print("[TVPhotos] no published index for \(source.displayName): scanning it on this Apple TV")

            let scanner = MediaIndexScanner(store: store, listing: MirroredMediaSourceListing(base: RcloneMediaSourceListing()))
            // Cheap heartbeat so the timeline fills while the scan runs —
            // and, every ~1,000 newly indexed items or ~60s, a partial
            // (light) publish of the slice so OTHER devices' timelines grow
            // during the TV's scan too, not just this one's.
            let cache = remoteCache
            let baselineCount = sections.reduce(0) { $0 + $1.itemCount }
            let livePoll = Task(priority: .utility) { [weak self] in
                var publishGate = RemoteCacheHeartbeat(
                    itemThreshold: 1_000, baselineCount: baselineCount)
                while !Task.isCancelled {
                    // 2 s, not 1 s: every tick runs a full sections query on
                    // the store actor, which queues AHEAD of the grid's
                    // focus-driven item queries while a 40k-item scan is
                    // hammering the same actor. Halving the cadence halves
                    // that contention; the timeline still visibly grows.
                    try? await Task.sleep(nanoseconds: 2_000_000_000)
                    if Task.isCancelled { return }
                    guard let self else { return }
                    // Only invalidate the shelves when the scan actually grew
                    // a section — the old unconditional 1 Hz bump made every
                    // instantiated month grid re-query its full item array
                    // every second for the whole scan.
                    if await self.refreshSections() {
                        self.reloadToken &+= 1
                    }
                    let total = self.sections.reduce(0) { $0 + $1.itemCount }
                    if let cache, publishGate.shouldPublish(count: total) {
                        await cache.schedulePublishPartial(source: source)
                    }
                }
            }
            do {
                _ = try await scanner.scan(source: source)
            } catch {
                livePoll.cancel()
                failureMessage = "Scan failed for \(source.displayName): \(error.localizedDescription)"
                continue
            }
            livePoll.cancel()
            await refreshSections()
            reloadToken &+= 1
            // Publish so Macs/iPhones (and future TV launches) pull instead
            // of rescanning. No-op when the feature/remote is disabled.
            if let cache = remoteCache {
                await cache.schedulePublish(source: source)
            }
        }
    }

    /// True when the source's remote already carries a published
    /// `.enterspace/media-index/manifest.json` (same probe discovery uses).
    private func manifestExists(source: MediaIndexSource) async -> Bool {
        let path = Self.normalized(source.path)
        let probe = path.isEmpty
            ? ".enterspace/\(RemoteIndexCache.namespace)"
            : "\(path)/.enterspace/\(RemoteIndexCache.namespace)"
        guard let files = try? await listFiles(remote: source.remote, path: probe) else {
            return false
        }
        return files.contains { $0.name == "manifest.json" }
    }

    // MARK: - Discovery

    /// The TV's source bootstrap: for each visible configured remote, probe
    /// the root and one level of top-level folders for a published
    /// `.enterspace/media-index/manifest.json`, and register hits as sources.
    /// Bounded, best-effort, idempotent (`addSource` is INSERT OR IGNORE).
    private func discoverSources(remoteNames: [String]) async {
        guard let store else { return }
        let hidden = SharedData.hiddenRemoteNames
        let known = Set(sources.map { "\($0.remote)|\(Self.normalized($0.path))" })

        for remote in remoteNames {
            if Task.isCancelled { return }
            guard !remote.isEmpty, !hidden.contains(remote) else { continue }

            var candidates: [String] = [""]
            if let entries = try? await listFiles(remote: remote, path: "") {
                let folders = entries
                    .filter { $0.isDirectory && !$0.name.hasPrefix(".") }
                    .prefix(Self.maxDiscoveryFoldersPerRemote)
                    .map(\.name)
                candidates.append(contentsOf: folders)
            }

            for path in candidates {
                if Task.isCancelled { return }
                if known.contains("\(remote)|\(Self.normalized(path))") { continue }
                let probe = path.isEmpty
                    ? ".enterspace/\(RemoteIndexCache.namespace)"
                    : "\(path)/.enterspace/\(RemoteIndexCache.namespace)"
                guard let files = try? await listFiles(remote: remote, path: probe),
                      files.contains(where: { $0.name == "manifest.json" }) else { continue }
                _ = try? await store.addSource(remote: remote, path: path)
            }
        }
    }

    /// Async wrapper over the completion-based RC listing (absence throws).
    private func listFiles(remote: String, path: String) async throws -> [DirectRemoteFile] {
        try await withCheckedThrowingContinuation { continuation in
            DirectRcloneInterface.shared.listFiles(remote: remote, path: path) { result in
                continuation.resume(with: result)
            }
        }
    }

    private nonisolated static func normalized(_ path: String) -> String {
        var p = path
        while p.hasPrefix("/") { p = String(p.dropFirst()) }
        while p.hasSuffix("/") { p = String(p.dropLast()) }
        return p
    }

    // MARK: - Queries

    func refreshSources() async {
        guard let store else { sources = []; return }
        sources = (try? await store.sources()) ?? []
    }

    /// Re-query the timeline sections for the CURRENT filter. Captures the
    /// filter it answers for and drops the result if a newer filter landed
    /// while the (possibly actor-queued) query was in flight — `settledFilter`
    /// only advances when the result is still current. Returns whether the
    /// sections array actually changed so callers can skip pointless
    /// `reloadToken` bumps (the self-scan livePoll fired one per second,
    /// re-querying EVERY instantiated month grid's items each time).
    @discardableResult
    func refreshSections() async -> Bool {
        #if DEBUG
        if synthMode { return refreshSyntheticSections() }
        #endif
        guard let store else {
            let changed = !sections.isEmpty
            sections = []
            return changed
        }
        let requestFilter = filter
        let start = ContinuousClock.now
        let fresh: [TimelineSection]
        do {
            fresh = try await store.sections(zoom: .month, filter: requestFilter)
        } catch {
            // Keep what is on screen. Treating a failed query as "no photos"
            // swapped the whole tab for the loading screen.
            print("[TVPhotos] sections query failed, keeping \(sections.count) sections: \(error)")
            return false
        }
        Self.log.debug("sections query settled in \(LogRedaction.text((ContinuousClock.now - start).description), privacy: .public) (\(fresh.count) sections)")
        // Stale: the user already moved to another filter — its own query
        // (queued behind this one on the store actor) will settle the state.
        guard requestFilter == filter else { return false }
        let changed = fresh != sections
        if changed { sections = fresh }
        // Only publish when the settled filter actually moved: this method
        // runs once per second from the self-scan livePoll and once per pull
        // merge, and an unconditional re-set fired objectWillChange every
        // time — re-rendering the whole tab at 1+ Hz for the entire duration
        // of a sync while the user was trying to navigate.
        if settledFilter != requestFilter { settledFilter = requestFilter }
        return changed
    }

    /// Items inside one timeline section (newest first, current filter).
    /// `limit` caps the query at the grid's rendered window — SQLite stops at
    /// the LIMIT, so only rendered rows pay the per-row decrypt.
    func items(in sectionID: TimelineSection.ID, limit: Int? = nil) async -> [MediaIndexItem] {
        #if DEBUG
        if synthMode {
            let all = Self.applySynthFilter(synthItems[sectionID] ?? [], filter: filter)
            if let limit { return Array(all.prefix(limit)) }
            return all
        }
        #endif
        guard let store else { return [] }
        let requestFilter = filter
        let start = ContinuousClock.now
        let out: [MediaIndexItem]
        if let limit {
            out = (try? await store.items(inSection: sectionID, filter: requestFilter, limit: limit)) ?? []
        } else {
            out = (try? await store.items(inSection: sectionID, filter: requestFilter)) ?? []
        }
        Self.log.debug("items(\(LogRedaction.text(sectionID), privacy: .public), limit: \(limit ?? -1)) → \(out.count) in \(LogRedaction.text((ContinuousClock.now - start).description), privacy: .public)")
        return out
    }

    /// One page of a section (newest first, current filter) for the windowed
    /// grid. Only the returned rows pay the per-row decrypt.
    func items(in sectionID: TimelineSection.ID, offset: Int, limit: Int) async -> [MediaIndexItem] {
        #if DEBUG
        if synthMode {
            let all = Self.applySynthFilter(synthItems[sectionID] ?? [], filter: filter)
            guard offset < all.count else { return [] }
            return Array(all[offset..<min(all.count, offset + limit)])
        }
        #endif
        guard let store else { return [] }
        return (try? await store.items(
            inSection: sectionID, filter: filter, limit: limit, offset: offset)) ?? []
    }

    /// Apply a quick filter: cancel the in-flight filter query, issue ONE
    /// sections query off-main, and only bump the shelves' reload token once
    /// it settles. The view keeps the filter row focusable throughout (see
    /// `settledFilter`) — the store actor being busy with a pull merge must
    /// never leave the tab without a focus target.
    /// Waits for the filter query started by `setFilter`. Test seam.
    func awaitFilter() async {
        await filterTask?.value
    }

    func setFilter(_ newFilter: MediaFilter) {
        guard newFilter != filter else { return }
        filter = newFilter
        filterTask?.cancel()
        filterTask = Task { [weak self] in
            guard let self else { return }
            await self.refreshSections()
            guard !Task.isCancelled, self.filter == newFilter else { return }
            self.reloadToken &+= 1
        }
    }

    // MARK: - Thumbnails

    /// Decoded thumbnail for an item: NSCache → encrypted local mirror →
    /// remote `.enterspace/media-index/thumbs/<id>.jpg` fetch → GENERATE on
    /// the TV from the original file (light/partial publishes carry no
    /// thumbs and TV self-scans publish metadata-only, so without the final
    /// fallback those grids render placeholders forever).
    /// Synchronous NSCache-only lookup — the grid cell's first render path.
    /// Never touches the mirror or the network.
    func cachedThumbnail(for item: MediaIndexItem) -> UIImage? {
        decodedThumbs.object(forKey: item.id as NSString)
    }

    func thumbnail(for item: MediaIndexItem) async -> UIImage? {
        if let hit = decodedThumbs.object(forKey: item.id as NSString) { return hit }
        guard let image = await loadThumbnail(for: item) else { return nil }
        decodedThumbs.setObject(image, forKey: item.id as NSString,
                                cost: TVPhotosGridModel.byteCost(of: image))
        return image
    }

    /// Thumbnail for a grid cell. Not retained here: the grid model owns
    /// the decoded image and releases it when the row is far from the focus.
    func gridThumbnail(for item: MediaIndexItem) async -> UIImage? {
        if let hit = decodedThumbs.object(forKey: item.id as NSString) { return hit }
        return await loadThumbnail(for: item)
    }

    /// Encrypted local mirror → remote thumbs folder → generate on the TV.
    /// Returns a decoded, display-sized image and keeps no reference to it.
    private func loadThumbnail(for item: MediaIndexItem) async -> UIImage? {
        #if DEBUG
        if synthMode { return await Self.synthThumbnail(id: item.id) }
        #endif
        let cache = remoteCache
        let started = ContinuousClock.now
        if let cache, let source = source(for: item) {
            if let local = await cache.thumbnailMirror.jpeg(stableID: item.id),
               let image = await Self.decodeForDisplay(local) {
                TVPhotosLoadStats.shared.record(.thumbFromDisk, since: started)
                return image
            }
            if let data = await publishedThumbnail(for: item, source: source, cache: cache),
               let image = await Self.decodeForDisplay(data) {
                TVPhotosLoadStats.shared.record(.thumbFromRemote, since: started)
                return image
            }
        }
        if Task.isCancelled { return nil }
        let generated = await generateThumbnail(for: item, cache: cache)
        if !Task.isCancelled {
            TVPhotosLoadStats.shared.record(generated == nil ? .thumbFailed : .thumbGenerated, since: started)
        }
        return generated
    }

    // MARK: - Published thumbnails

    /// Which published thumbnail formats the Apple TV accepts, and when to
    /// stop asking a source that has none.
    ///
    /// A device publishes thumbnails named for the format it writes
    /// (`<id>@g4.jpg`). A Mac or iPhone on an older app version published
    /// format 3, and until it updates and republishes, format 4 names find
    /// nothing: the Apple TV then rebuilt every thumbnail from the original
    /// file, seconds each. Format 3 differs from 4 only for Canon CR3 files
    /// (portrait shots were sideways), so it is accepted for everything else.
    nonisolated struct PublishedThumbnailPolicy: Sendable {
        static let current = RemoteThumbnailMirror.thumbGeneration
        /// Lookups with no hit, for a source that never had one, before the
        /// source is left alone for the rest of the launch.
        static let giveUpAfterMisses = 12

        /// The format that last worked for each source, tried first.
        private var preferred: [String: Int] = [:]
        private var hits: [String: Int] = [:]
        private var misses: [String: Int] = [:]

        static func acceptableGenerations(forPath path: String) -> [Int] {
            let ext = (path as NSString).pathExtension.lowercased()
            guard current == 4, ext != "cr3" else { return [current] }
            return [4, 3]
        }

        /// Formats to try for an item, most likely first; empty when the
        /// source has shown it holds no thumbnails.
        func generationsToTry(sourceID: String, path: String) -> [Int] {
            if hits[sourceID] == nil, (misses[sourceID] ?? 0) >= Self.giveUpAfterMisses { return [] }
            let acceptable = Self.acceptableGenerations(forPath: path)
            guard let first = preferred[sourceID], acceptable.contains(first) else { return acceptable }
            return [first] + acceptable.filter { $0 != first }
        }

        mutating func found(sourceID: String, generation: Int) {
            preferred[sourceID] = generation
            hits[sourceID, default: 0] += 1
        }

        /// Returns true the moment the source is given up on.
        mutating func missed(sourceID: String) -> Bool {
            misses[sourceID, default: 0] += 1
            return hits[sourceID] == nil && misses[sourceID] == Self.giveUpAfterMisses
        }

        mutating func reset() {
            preferred = [:]
            hits = [:]
            misses = [:]
        }
    }

    private var publishedThumbnailPolicy = PublishedThumbnailPolicy()

    /// A thumbnail from the source's published set, in any accepted format.
    /// Saved to the TV's own thumbnail store, so it is asked for once.
    private func publishedThumbnail(for item: MediaIndexItem, source: MediaIndexSource,
                                    cache: RemoteIndexCache) async -> Data? {
        for generation in publishedThumbnailPolicy.generationsToTry(sourceID: source.id, path: item.path) {
            if Task.isCancelled { return nil }
            let data: Data?
            if generation == PublishedThumbnailPolicy.current {
                data = await cache.thumbnail(stableID: item.id, remote: source.remote, sourcePath: source.path)
            } else {
                data = await Self.downloadPublishedThumbnail(
                    stableID: item.id, generation: generation, source: source)
                if let data { await cache.thumbnailMirror.store(jpeg: data, stableID: item.id) }
            }
            if let data {
                if publishedThumbnailPolicy.generationsToTry(sourceID: source.id, path: item.path).first != generation {
                    print("[TVPhotos] published thumbnails for \(source.displayName): using format \(generation)")
                }
                publishedThumbnailPolicy.found(sourceID: source.id, generation: generation)
                return data
            }
        }
        if Task.isCancelled { return nil }
        if publishedThumbnailPolicy.missed(sourceID: source.id) {
            print("[TVPhotos] published thumbnails for \(source.displayName): none found after \(PublishedThumbnailPolicy.giveUpAfterMisses) lookups; making them on this Apple TV")
        }
        return nil
    }

    /// One published thumbnail file of an older format, fetched by name.
    private nonisolated static func downloadPublishedThumbnail(
        stableID: String, generation: Int, source: MediaIndexSource
    ) async -> Data? {
        let path = normalized(source.path)
        let remotePath = (path.isEmpty ? "" : path + "/")
            + ".enterspace/\(RemoteIndexCache.namespace)/thumbs/\(stableID)@g\(generation).jpg"
        let local = FileManager.default.temporaryDirectory
            .appendingPathComponent("tvthumb-\(UUID().uuidString).jpg")
        defer { try? FileManager.default.removeItem(at: local) }
        do {
            try await DirectRcloneInterface.shared.downloadFile(
                remote: source.remote, remotePath: remotePath, localPath: local.path)
            return try Data(contentsOf: local)
        } catch {
            return nil
        }
    }

    /// Longest side, in pixels, of a decoded thumbnail. A grid cell is about
    /// 285 points wide, so this is enough for the grid and keeps each decoded
    /// image under 400 KB (a 512-pixel one is 700 KB).
    nonisolated static let decodedThumbnailMaxPixels = 384

    /// JPEG → small, fully decoded UIImage OFF the main actor. ImageIO
    /// scales while decoding, so the full-size bitmap never exists, and
    /// `ShouldCacheImmediately` does the decode here, not on the main
    /// thread at the first Core Animation commit.
    nonisolated static func decodeForDisplay(_ data: Data) async -> UIImage? {
        await Task.detached(priority: .userInitiated) {
            let sourceOptions = [kCGImageSourceShouldCache: false] as CFDictionary
            guard let source = CGImageSourceCreateWithData(data as CFData, sourceOptions) else {
                return nil
            }
            let options = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceShouldCacheImmediately: true,
                kCGImageSourceThumbnailMaxPixelSize: decodedThumbnailMaxPixels,
            ] as CFDictionary
            guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, options) else {
                return nil
            }
            return UIImage(cgImage: cgImage)
        }.value
    }

    /// Final fallback: render the thumbnail ON the TV (ranged-prefix /
    /// capped-full-fetch for images, first frame for videos — see
    /// TVThumbnailGenerator) and seal it into the encrypted local mirror so
    /// it persists across launches and every later lookup counts as cached.
    /// Cancellable — a cell scrolling off-screen abandons the fetch.
    private func generateThumbnail(for item: MediaIndexItem, cache: RemoteIndexCache?) async -> UIImage? {
        if failedThumbGenerations.contains(item.id) { return nil }
        inFlightThumbGenerations.insert(item.id)
        defer { inFlightThumbGenerations.remove(item.id) }
        guard let jpeg = await TVThumbnailGenerator.thumbnailJPEG(
            remote: item.remote, path: item.path, kind: item.kind, fileSize: item.size)
        else {
            if !Task.isCancelled { failedThumbGenerations.insert(item.id) }
            return nil
        }
        guard let image = await Self.decodeForDisplay(jpeg) else {
            failedThumbGenerations.insert(item.id)
            return nil
        }
        if let cache {
            let stableID = item.id
            Task.detached(priority: .background) {
                await cache.thumbnailMirror.store(jpeg: jpeg, stableID: stableID)
            }
        }
        return image
    }

    /// Background warm-up of a shelf's thumbnails (mirror-skip makes this
    /// cheap on revisit). Grouped per source; low QoS. Items the remote
    /// thumbs pass can't satisfy (no peer ever uploaded a thumb) are
    /// generated on the TV and mirrored, so visible shelves fill in ahead
    /// of the per-cell fallback.
    func prefetchThumbnails(for items: [MediaIndexItem]) {
        #if DEBUG
        if synthMode { return }
        #endif
        guard let cache = remoteCache else { return }
        var bySource: [String: (source: MediaIndexSource, items: [MediaIndexItem])] = [:]
        for item in items {
            guard decodedThumbs.object(forKey: item.id as NSString) == nil,
                  !failedThumbGenerations.contains(item.id),
                  !inFlightThumbGenerations.contains(item.id),
                  let source = source(for: item) else { continue }
            bySource[source.id, default: (source, [])].items.append(item)
        }
        for entry in bySource.values {
            let source = entry.source
            let shelfItems = entry.items
            // DETACHED, not `Task {}`: this coordinator is @MainActor, so a
            // plain Task inherited the main actor and every per-item await in
            // the loop below resumed on the MAIN thread — hundreds of main-
            // queue hops per prefetched shelf, right under the focus engine.
            Task.detached(priority: .background) { [weak self] in
                await cache.prefetchThumbnails(source: source, ids: shelfItems.map(\.id))
                // Generation fallback for whatever the remote pass left
                // unmirrored. The generator's 4-in-flight throttle bounds
                // the loopback-server load.
                var failures: [String] = []
                for item in shelfItems {
                    if Task.isCancelled { return }
                    if await cache.thumbnailMirror.has(stableID: item.id) { continue }
                    if let jpeg = await TVThumbnailGenerator.thumbnailJPEG(
                        remote: item.remote, path: item.path,
                        kind: item.kind, fileSize: item.size) {
                        await cache.thumbnailMirror.store(jpeg: jpeg, stableID: item.id)
                    } else {
                        failures.append(item.id)
                    }
                }
                if !failures.isEmpty, !Task.isCancelled {
                    await self?.recordThumbFailures(failures)
                }
            }
        }
    }

    /// Warm the local mirror for one grid page. One cancellable task: the
    /// grid cancels it when the page is evicted, so holding Down through
    /// thousands of rows does not leave a backlog of downloads running
    /// against the loopback server. Starts after a short pause, so pages the
    /// focus only passes through are never fetched.
    func prefetchTask(for items: [MediaIndexItem]) -> Task<Void, Never>? {
        #if DEBUG
        if synthMode { return nil }
        #endif
        guard let cache = remoteCache else { return nil }
        var work: [(source: MediaIndexSource, item: MediaIndexItem)] = []
        for item in items {
            guard !failedThumbGenerations.contains(item.id),
                  !inFlightThumbGenerations.contains(item.id),
                  let source = source(for: item) else { continue }
            work.append((source, item))
        }
        guard !work.isEmpty else { return nil }
        return Task.detached(priority: .background) { [weak self] in
            try? await Task.sleep(nanoseconds: 600_000_000)
            var failures: [String] = []
            for entry in work {
                if Task.isCancelled { break }
                if await cache.thumbnailMirror.has(stableID: entry.item.id) { continue }
                if await self?.publishedThumbnail(for: entry.item, source: entry.source, cache: cache) != nil {
                    continue
                }
                if Task.isCancelled { break }
                if let jpeg = await TVThumbnailGenerator.thumbnailJPEG(
                    remote: entry.item.remote, path: entry.item.path,
                    kind: entry.item.kind, fileSize: entry.item.size) {
                    await cache.thumbnailMirror.store(jpeg: jpeg, stableID: entry.item.id)
                } else if !Task.isCancelled {
                    failures.append(entry.item.id)
                }
            }
            if !failures.isEmpty {
                await self?.recordThumbFailures(failures)
            }
        }
    }

    /// Merge generation failures reported by a detached prefetch pass into
    /// the session negative-cache.
    private func recordThumbFailures(_ ids: [String]) {
        failedThumbGenerations.formUnion(ids)
    }

    #if DEBUG
    // MARK: - Synthetic library (perf measurement; debug builds, env-gated)

    /// `TVPHOTOS_SYNTH=1` (via `SIMCTL_CHILD_TVPHOTOS_SYNTH=1`) replaces the
    /// whole load pipeline with a fabricated 40-month × 1,000-item library —
    /// no remotes, no KEK, no network — so focus-navigation cost can be
    /// measured in the simulator. `TVPHOTOS_SYNTH_CHURN=1` additionally
    /// replays the publish cadence the REAL pipeline produces while a
    /// sync/self-scan is running (a sections re-query per second plus a
    /// merge-style reload bump every 5 s), which is exactly the regime the
    /// lag was reported under.
    static var synthEnabled: Bool {
        ProcessInfo.processInfo.environment["TVPHOTOS_SYNTH"] == "1"
    }
    private static var synthChurnEnabled: Bool {
        ProcessInfo.processInfo.environment["TVPHOTOS_SYNTH_CHURN"] == "1"
    }
    private static let synthMonths = 40
    private static let synthItemsPerMonth = 1_000

    private func loadSynthetic() {
        var freshSections: [TimelineSection] = []
        var freshItems: [String: [MediaIndexItem]] = [:]
        let calendar = Calendar.current
        let now = Date()
        for month in 0..<Self.synthMonths {
            let start = calendar.date(byAdding: .month, value: -month, to: now) ?? now
            let parts = calendar.dateComponents([.year, .month], from: start)
            let id = String(format: "month:%04d-%02d", parts.year ?? 2000, parts.month ?? 1)
            var items: [MediaIndexItem] = []
            items.reserveCapacity(Self.synthItemsPerMonth)
            for i in 0..<Self.synthItemsPerMonth {
                items.append(MediaIndexItem(
                    id: "synth-\(month)-\(i)",
                    remote: "synth",
                    path: "Photos/\(month)/IMG_\(i).jpg",
                    kind: i % 11 == 0 ? .video : .photo,
                    size: 1_000_000,
                    captureDate: start.addingTimeInterval(TimeInterval(-i * 60)),
                    duration: i % 11 == 0 ? 42 : nil,
                    favorite: i % 17 == 0
                ))
            }
            freshItems[id] = items
            freshSections.append(TimelineSection(
                id: id,
                title: "Synth Month \(month)",
                startDate: start,
                endDate: start,
                itemCount: items.count
            ))
        }
        synthItems = freshItems
        sections = freshSections
        settledFilter = filter
        guard Self.synthChurnEnabled else { return }
        synthChurnTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                guard let self, !Task.isCancelled else { return }
                self.synthChurnTick()
            }
        }
    }

    /// Synth twin of `refreshSections()`: rebuild the section list from the
    /// fabricated items honoring the active filter (kinds + favorites), with
    /// the same publish discipline as the real path.
    private func refreshSyntheticSections() -> Bool {
        let requestFilter = filter
        var fresh: [TimelineSection] = []
        for (index, sectionID) in synthItems.keys.sorted(by: sectionSortKey).enumerated() {
            let matching = Self.applySynthFilter(synthItems[sectionID] ?? [], filter: requestFilter)
            guard !matching.isEmpty else { continue }
            fresh.append(TimelineSection(
                id: sectionID,
                title: "Synth Month \(index)",
                startDate: matching.first?.captureDate,
                endDate: matching.last?.captureDate,
                itemCount: matching.count
            ))
        }
        let changed = fresh != sections
        if changed { sections = fresh }
        if settledFilter != requestFilter { settledFilter = requestFilter }
        return changed
    }

    private func sectionSortKey(_ a: String, _ b: String) -> Bool {
        // "month:YYYY-MM" — descending = newest first.
        a > b
    }

    private nonisolated static func applySynthFilter(
        _ items: [MediaIndexItem], filter: MediaFilter
    ) -> [MediaIndexItem] {
        guard !filter.isEmpty else { return items }
        return items.filter { item in
            if filter.favoritesOnly && !item.favorite { return false }
            if let kinds = filter.kinds, !kinds.contains(item.kind) { return false }
            return true
        }
    }

    /// One tick of simulated sync churn — mirrors what the live pipeline's
    /// livePoll / pull merges do at the PUBLISH level per second.
    private func synthChurnTick() {
        // Matches refreshSections(): the settled filter is re-recorded after
        // every sections re-query (guarded, like the real path, so this
        // publishes only when it actually moved).
        if settledFilter != filter { settledFilter = filter }
        synthChurnCount += 1
        if synthChurnCount % 5 == 0 {
            // A merge landed: every instantiated month grid re-queries.
            reloadToken &+= 1
        }
    }

    /// Deterministic thumbnail the size of a real one (512-pixel JPEG),
    /// rendered off-main and decoded through the real decoder so memory and
    /// decode cost match what the TV pays.
    private nonisolated static func synthThumbnail(id: String) async -> UIImage? {
        let jpeg: Data = await Task.detached(priority: .utility) {
            var seed = UInt64(truncatingIfNeeded: id.hashValue)
            func next() -> CGFloat {
                seed = seed &* 6364136223846793005 &+ 1442695040888963407
                return CGFloat((seed >> 33) % 1000) / 1000
            }
            let size = CGSize(width: 512, height: 341)
            let format = UIGraphicsImageRendererFormat()
            format.scale = 1
            format.opaque = true
            let renderer = UIGraphicsImageRenderer(size: size, format: format)
            return renderer.jpegData(withCompressionQuality: 0.8) { ctx in
                UIColor(hue: next(), saturation: 0.5, brightness: 0.7, alpha: 1).setFill()
                ctx.fill(CGRect(origin: .zero, size: size))
                for _ in 0..<24 {
                    UIColor(hue: next(), saturation: 0.6, brightness: 0.4 + next() * 0.5, alpha: 1).setFill()
                    ctx.fill(CGRect(x: next() * 512, y: next() * 341,
                                    width: 20 + next() * 160, height: 20 + next() * 120))
                }
            }
        }.value
        return await decodeForDisplay(jpeg)
    }

    /// `TVPHOTOS_AUTONAV=1`: measurement only. Moves the focus down one row
    /// every 200 ms, for repeatable numbers.
    nonisolated static var autoNavEnabled: Bool {
        ProcessInfo.processInfo.environment["TVPHOTOS_AUTONAV"] == "1"
    }
    #endif

    /// The source whose folder contains this item (same remote + longest
    /// path prefix) — needed to address the `.enterspace/` cache folder.
    func source(for item: MediaIndexItem) -> MediaIndexSource? {
        var best: MediaIndexSource?
        var bestLength = -1
        for source in sources where source.remote == item.remote {
            let path = Self.normalized(source.path)
            let matches = path.isEmpty
                || item.path == path
                || item.path.hasPrefix(path + "/")
            if matches && path.count > bestLength {
                best = source
                bestLength = path.count
            }
        }
        return best
    }
}

#if DEBUG
// MARK: - Perf instrumentation (debug builds only)

/// Lightweight counters + main-thread hitch meter for the Photos tab.
/// View bodies and the coordinator `tick(_:)` named counters; a display
/// link accumulates dropped-frame time. A rollup logs every 5 s at DEBUG
/// level, category "TVPhotosPerf" (`log stream --level debug` surfaces it).
/// Debug builds only, and inert (no display link, no logging) unless
/// launched with `TVPHOTOS_PERF=1` or the synthetic library env — so
/// ordinary debug runs pay one boolean check per tick and nothing else.
@MainActor
final class TVPhotosPerf {
    static let shared = TVPhotosPerf()

    private static let enabled =
        ProcessInfo.processInfo.environment["TVPHOTOS_PERF"] == "1"
        || TVPhotosCoordinator.synthEnabled

    private let log = os.Logger(subsystem: "com.blaineam.enterspace", category: "TVPhotosPerf")
    private var counts: [String: Int] = [:]
    private var started = false
    private var reportTask: Task<Void, Never>?
    private var frameLink: CADisplayLink?
    private var lastFrameTimestamp: CFTimeInterval = 0
    private var hitchMS: Double = 0
    private var worstFrameMS: Double = 0

    private init() {}

    func tick(_ key: String) {
        guard Self.enabled else { return }
        startIfNeeded()
        counts[key, default: 0] += 1
    }

    private func startIfNeeded() {
        guard !started else { return }
        started = true
        let link = CADisplayLink(target: self, selector: #selector(frame(_:)))
        link.add(to: .main, forMode: .common)
        frameLink = link
        reportTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 5_000_000_000)
                guard let self, !Task.isCancelled else { return }
                self.report()
            }
        }
    }

    @objc private func frame(_ link: CADisplayLink) {
        if lastFrameTimestamp > 0 {
            let deltaMS = (link.timestamp - lastFrameTimestamp) * 1000
            let expectedMS = link.duration * 1000
            if deltaMS > expectedMS * 1.6 {
                hitchMS += deltaMS - expectedMS
                worstFrameMS = max(worstFrameMS, deltaMS)
            }
        }
        lastFrameTimestamp = link.timestamp
    }

    /// The app's memory footprint (what jetsam counts), in MB.
    private static func footprintMB() -> Int {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(
            MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        return result == KERN_SUCCESS ? Int(info.phys_footprint / (1024 * 1024)) : -1
    }

    private func report() {
        let summary = counts
            .sorted { $0.key < $1.key }
            .map { "\($0.key)=\($0.value)" }
            .joined(separator: " ")
        log.debug("PERF \(LogRedaction.text(summary.isEmpty ? "-" : summary), privacy: .public) hitch=\(Int(self.hitchMS))ms worstFrame=\(Int(self.worstFrameMS))ms footprint=\(Self.footprintMB())MB")
        counts = [:]
        hitchMS = 0
        worstFrameMS = 0
    }
}
#endif

// MARK: - Load timing (app log)

/// Counts and average times of thumbnail and full-photo loads, written to
/// the app log as one line every 15 seconds while anything is loading. It
/// says where the time goes on a real Apple TV: thumbnails already on the
/// TV, thumbnails fetched from the remote's published set, thumbnails the
/// TV had to make from the original file, and full photos.
@MainActor
final class TVPhotosLoadStats {
    static let shared = TVPhotosLoadStats()

    enum Kind: String, CaseIterable {
        case thumbFromDisk = "thumbs on TV"
        case thumbFromRemote = "thumbs from remote"
        case thumbGenerated = "thumbs made here"
        case thumbFailed = "thumbs failed"
        case fullImage = "full photos"
        case fullImageCancelled = "full photos skipped past"
        case fullImageFailed = "full photos failed"
    }

    private var counts: [Kind: Int] = [:]
    private var seconds: [Kind: Double] = [:]
    private var slowest: [Kind: Double] = [:]
    private var bytes = 0
    private var flushTask: Task<Void, Never>?

    func record(_ kind: Kind, since start: ContinuousClock.Instant, bytes: Int = 0) {
        let elapsed = ContinuousClock.now - start
        let s = Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18
        counts[kind, default: 0] += 1
        seconds[kind, default: 0] += s
        slowest[kind] = max(slowest[kind] ?? 0, s)
        self.bytes += bytes
        guard flushTask == nil else { return }
        flushTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 15_000_000_000)
            self?.flush()
        }
    }

    /// The summary line for what was recorded, or nil when nothing was.
    func summary() -> String? {
        guard !counts.isEmpty else { return nil }
        let parts = Kind.allCases.compactMap { kind -> String? in
            guard let count = counts[kind], count > 0 else { return nil }
            let average = (seconds[kind] ?? 0) / Double(count)
            return "\(kind.rawValue) \(count) (avg \(String(format: "%.2f", average))s, max \(String(format: "%.1f", slowest[kind] ?? 0))s)"
        }
        let megabytes = bytes > 0 ? ", \(String(format: "%.1f", Double(bytes) / 1_048_576)) MB of photos" : ""
        return "[TVPhotos] loads in 15s: " + parts.joined(separator: "; ") + megabytes
    }

    private func flush() {
        flushTask = nil
        if let line = summary() { print(line) }
        counts = [:]
        seconds = [:]
        slowest = [:]
        bytes = 0
    }
}
