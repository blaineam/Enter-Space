//
//  SpotlightIndexManager.swift
//  Enter Space
//
//  Full-content Core Spotlight indexing for Enter Space.
//
//  What gets indexed
//  -----------------
//  NAMES FIRST, ALWAYS: every listed file of every allowed source gets a
//  names-and-details item as soon as a crawl sees it — local sources from
//  a disk walk, cloud sources from a capped rclone listing. Content is
//  NEVER downloaded just to index it.
//  CONTENT WHEN LOCAL: text/PDF (and, opt-in, visual) content upgrades
//  ride on bytes that are already on this device —
//  - local-backed sources: eager, in a second crawl pass right after the
//    names pass,
//  - Keep Offline pinned mirrors: eager, after each pin refresh,
//  - everything else: lazily, when the user opens/previews/downloads the
//    file (noteFileAccessed upgrades the existing item in place).
//
//  Crawls run at app launch, when a source is added, on foregrounding,
//  and on an hourly timer (each throttled by minCrawlInterval).
//
//  How it's indexed
//  ----------------
//  - A dedicated CSSearchableIndex client ("enter-space-files") with one
//    domainIdentifier per storage source, so disabling/deleting a source
//    purges exactly its items.
//  - Batched (100 items/batch) with client state after every batch, so an
//    interrupted crawl is resumable; an inter-batch sleep keeps the crawl
//    from hammering the index or the disk.
//  - A persisted catalog (identifier → size/modTime) skips unchanged files
//    on re-crawls and detects deletions (anything in the catalog that the
//    crawl didn't see gets removed from the index).
//  - CSSearchableIndexDelegate callbacks (reindexAll / reindexItems) are
//    served by this same manager.
//  - Each searchable item is associated with a FileEntity (AppEntity /
//    IndexedEntity) so entities land in Spotlight's semantic index alongside
//    the items.
//

import Foundation
import OSLog
#if canImport(CoreSpotlight)
import CoreSpotlight
import UniformTypeIdentifiers
#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif

// MARK: - Source model

/// A storage source as seen by the Spotlight indexer.
struct SpotlightSource: Identifiable, Equatable {
    /// rclone remote name (config section name), the stable identity.
    let name: String
    /// Name without the per-device prefix, for UI.
    let displayName: String
    /// rclone backend type ("alias", "drive", "crypt", ...).
    let type: String
    /// Absolute on-disk folder when the source is a plain local folder
    /// (alias → /path chains). nil for cloud/crypt sources.
    let localPath: String?
    /// Encrypted source (rclone crypt anywhere in the wrapper chain).
    /// DEFAULT NOT INDEXED — requires explicit per-remote opt-in.
    let isEncrypted: Bool
    /// Source the user marked private (hidden-remotes list). NEVER indexed.
    let isPrivate: Bool

    init(
        name: String,
        displayName: String,
        type: String,
        localPath: String?,
        isEncrypted: Bool = false,
        isPrivate: Bool = false
    ) {
        self.name = name
        self.displayName = displayName
        self.type = type
        self.localPath = localPath
        self.isEncrypted = isEncrypted
        self.isPrivate = isPrivate
    }

    var id: String { name }
    /// Only local-backed sources get full-content extraction.
    var isLocalBacked: Bool { localPath != nil }
}

// MARK: - Rebuild progress (observable)

/// Live progress of a Rebuild Index pass, so the Settings button shows a
/// REAL indicator (current source + items emitted so far) and only
/// returns to idle when the recursive crawl actually finishes — instead
/// of the old hard-coded 2.5-second timer that made Rebuild Index look
/// like an instant no-op even while a long recursive remote listing was
/// still running.
@MainActor
final class SpotlightRebuildProgress: ObservableObject {
    static let shared = SpotlightRebuildProgress()

    /// True from the moment a crawl is scheduled until it completes.
    @Published private(set) var isRunning = false
    /// Human label for the source currently being crawled ("Drive", …).
    @Published private(set) var currentSource: String = ""
    /// Total CSSearchableItems emitted into the index this pass.
    @Published private(set) var itemsEmitted = 0
    /// Sources completed / total sources to crawl (drives a determinate bar).
    @Published private(set) var sourcesCompleted = 0
    @Published private(set) var totalSources = 0

    func begin(totalSources: Int) {
        isRunning = true
        currentSource = ""
        itemsEmitted = 0
        sourcesCompleted = 0
        self.totalSources = totalSources
    }

    func enterSource(_ name: String) { currentSource = name }
    func addEmitted(_ n: Int) { itemsEmitted += n }
    func finishSource() { sourcesCompleted += 1 }

    func end() {
        isRunning = false
        currentSource = ""
    }
}

// MARK: - Searchable-index abstraction

/// The slice of CSSearchableIndex the manager talks to, expressed as a
/// protocol so unit tests can substitute an in-memory mock and NEVER touch
/// the real on-device Spotlight index. Signatures mirror CSSearchableIndex
/// exactly, so the real class conforms with an empty extension.
protocol SearchableIndexing: AnyObject {
    var indexDelegate: CSSearchableIndexDelegate? { get set }
    func beginBatch()
    func indexSearchableItems(_ items: [CSSearchableItem], completionHandler: (@Sendable (Error?) -> Void)?)
    func endBatch(withClientState clientState: Data, completionHandler: (@Sendable (Error?) -> Void)?)
    func deleteSearchableItems(withIdentifiers identifiers: [String], completionHandler: (@Sendable (Error?) -> Void)?)
    func deleteSearchableItems(withDomainIdentifiers domainIdentifiers: [String], completionHandler: (@Sendable (Error?) -> Void)?)
    func deleteAllSearchableItems(completionHandler: (@Sendable (Error?) -> Void)?)
    func fetchLastClientState(completionHandler: @escaping @Sendable (Data?, Error?) -> Void)
}

extension CSSearchableIndex: SearchableIndexing {}

/// Crawl-level failure that must NOT mark a source as completed —
/// previously a not-yet-running rclone server silently skipped every
/// cloud source AND stamped it "done" for an hour, which on iOS (where
/// the server comes up after the crawl's launch delay) meant cloud
/// sources were essentially never indexed.
struct SpotlightCrawlError: Error, CustomStringConvertible {
    let reason: String
    var description: String { reason }
}

// MARK: - Manager

final class SpotlightIndexManager: NSObject {

    static let shared = SpotlightIndexManager()

    /// Unified-log mirror of the crawl prints so `log show` can dump what
    /// a Rebuild Index pass actually emitted (runtime evidence).
    static let spotlightLogger = os.Logger(subsystem: "com.blainemiller.ReSpace", category: "Spotlight")

    // MARK: Tunables

    /// Dedicated index client name (shows up in Spotlight diagnostics).
    static let indexName = "enter-space-files"
    /// Items per indexSearchableItems batch.
    private static let batchSize = 100
    /// Sleep between batches so we don't hammer the index or disk.
    private static let interBatchDelayNs: UInt64 = 200_000_000 // 0.2 s
    /// Caps so a runaway source can't swamp the index. Cloud matches
    /// local now — names-only items are cheap and the user policy is
    /// "filenames indexed for ALL listed files".
    private static let maxFilesPerLocalSource = 20_000
    private static let maxFilesPerCloudSource = 20_000
    /// Re-crawl a source at most this often unless forced.
    private static let minCrawlInterval: TimeInterval = 60 * 60 // 1 h
    /// Items are refreshed on every crawl; keep them alive well past that.
    private static let itemLifetime: TimeInterval = 365 * 24 * 60 * 60

    // MARK: State

    /// The searchable index this manager writes to. The app uses the real
    /// CSSearchableIndex client; tests inject a MockSearchableIndex so the
    /// real on-device Spotlight index is never touched.
    let index: any SearchableIndexing

    /// identifier → bookkeeping for change detection & deletion cleanup.
    struct CatalogEntry: Codable, Equatable {
        var remote: String
        var path: String        // rclone-relative, no leading slash
        var name: String
        var size: Int64
        var modTime: TimeInterval
        var contentIndexed: Bool
    }

    private struct Catalog: Codable {
        var settingsHash: String = ""
        /// source name → epoch of last completed crawl
        var sourceCompletedAt: [String: TimeInterval] = [:]
        var entries: [String: CatalogEntry] = [:]
    }

    private var catalog = Catalog()
    private let catalogURL: URL
    private var started = false
    private var crawlTask: Task<Void, Never>?
    private var pendingForcedCrawl = false
    private var periodicTimer: Timer?
    /// A crawl was requested while the user was actively using media/the
    /// browser (ActiveUseGate). Remembered here and re-scheduled when the gate
    /// goes inactive, so the memory-heavy content-extraction pass never runs
    /// concurrently with a foreground media decoder. `force` is OR-folded so a
    /// deferred forced rebuild stays forced.
    private var pendingActiveUseCrawl = false
    private var pendingActiveUseForce = false
    /// Serializes on-access / pinned-mirror content upgrades.
    private let upgradeQueue = DispatchQueue(label: "es.spotlight.content-upgrade", qos: .utility)

    // MARK: Init

    override convenience init() {
        self.init(indexName: Self.indexName)
    }

    /// Designated initializer. Tests pass a MockSearchableIndex plus a temp
    /// catalog directory so they are fully hermetic — no real Spotlight
    /// index, no files in the app-group container.
    init(
        indexName: String,
        index: (any SearchableIndexing)? = nil,
        catalogDirectory: URL? = nil
    ) {
        self.index = index ?? CSSearchableIndex(name: indexName)
        let baseDir = catalogDirectory
            ?? FileManager.default
                .containerURL(forSecurityApplicationGroupIdentifier: ESAppGroup.id)?
                .appendingPathComponent("Library/SpotlightIndex", isDirectory: true)
            ?? FileManager.default.temporaryDirectory.appendingPathComponent("SpotlightIndex", isDirectory: true)
        try? FileManager.default.createDirectory(at: baseDir, withIntermediateDirectories: true)
        self.catalogURL = baseDir.appendingPathComponent("catalog-\(indexName).json")
        super.init()
        loadCatalog()
    }

    // MARK: Lifecycle

    /// Call once services are up (post-subscription-gate). Installs the
    /// reindex delegate, starts observing settings changes, and kicks off an
    /// initial crawl.
    func start() {
        guard !started else { return }
        // Never start the shared manager inside a unit-test host: tests
        // drive their own instances against mock indexes, and the real
        // manager reacting to test-fired settings notifications would make
        // the suite slow and nondeterministic.
        guard NSClassFromString("XCTestCase") == nil else {
            print("🔍 [Spotlight] Test host detected — not starting the shared index manager")
            return
        }
        guard CSSearchableIndex.isIndexingAvailable() else {
            print("🔍 [Spotlight] Indexing unavailable on this device — not starting")
            return
        }
        started = true
        index.indexDelegate = self

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(settingsChanged),
            name: .spotlightIndexingSettingsChanged,
            object: nil
        )

        // Re-crawl when the app comes back to the foreground (cheap: the
        // per-source minCrawlInterval throttle still applies) — iOS app
        // sessions are short, and a launch-only crawl missed everything
        // that changed while backgrounded.
        #if canImport(UIKit) && !os(watchOS)
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(appReturnedToForeground),
            name: UIApplication.willEnterForegroundNotification,
            object: nil
        )
        #elseif canImport(AppKit)
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(appReturnedToForeground),
            name: NSApplication.didBecomeActiveNotification,
            object: nil
        )
        #endif

        // Periodic re-crawl while the app is alive (long macOS sessions,
        // iOS foreground marathons). Source-level throttling makes this
        // a metadata no-op when nothing changed.
        let timer = Timer(timeInterval: Self.minCrawlInterval, repeats: true) { [weak self] _ in
            self?.scheduleCrawl(force: false, reason: "periodic")
        }
        timer.tolerance = 5 * 60
        RunLoop.main.add(timer, forMode: .common)
        periodicTimer = timer

        // Eagerly upgrade pinned-mirror media/text with content once a
        // Keep Offline pin finishes refreshing — those bytes are local.
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(offlinePinsChanged),
            name: .offlinePinsChanged,
            object: nil
        )

        // Resume any crawl deferred while the user was using a media/browser
        // surface, the moment ActiveUseGate changes (we re-check the snapshot,
        // so only an inactive gate actually re-schedules).
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(activeUseChanged),
            name: .esActiveUseChanged,
            object: nil
        )

        print("🔍 [Spotlight] Index manager started (index: \(Self.indexName))")
        runPrivacyMigrationIfNeeded()
        scheduleCrawl(force: false, reason: "startup")
    }

    /// Re-schedule a crawl that was deferred because the user was actively
    /// using media/the browser. Fires when ActiveUseGate changes; only acts
    /// once the gate is actually inactive again.
    @objc private func activeUseChanged() {
        guard started, pendingActiveUseCrawl, !ActiveUseGate.isActiveSnapshot else { return }
        let force = pendingActiveUseForce
        pendingActiveUseCrawl = false
        pendingActiveUseForce = false
        scheduleCrawl(force: force, reason: "active-use ended")
    }

    @objc private func appReturnedToForeground() {
        guard started else { return }
        scheduleCrawl(force: false, reason: "foreground")
    }

    @objc private func offlinePinsChanged() {
        guard started else { return }
        schedulePinnedMirrorContentUpgrade()
    }

    /// App-side hook: a remote was just created/connected. Names of its
    /// files should land in Spotlight immediately, not at next launch.
    func remoteWasAdded(_ name: String) {
        guard started else { return }
        print("🔍 [Spotlight] Source added (\(name)) — scheduling crawl")
        scheduleCrawl(force: true, reason: "source connected")
    }

    // MARK: Privacy migration (one-shot purge after update)

    /// UserDefaults flag: the one-time privacy purge below has run.
    static let privacyMigrationKey = "spotlightPrivacyPurgeV1"

    /// One-shot purge pass for installs whose index predates the privacy
    /// rules: evicts (1) everything from sources the gate now blocks —
    /// most importantly encrypted remotes, which earlier builds indexed by
    /// name/metadata but are now strictly opt-in — and (2) any already-
    /// indexed hidden items (dotfiles / files under dot-directories).
    /// `sources`/`defaults` are injectable so tests can drive the migration
    /// hermetically; production callers use the defaults.
    func runPrivacyMigrationIfNeeded(
        sources injectedSources: [SpotlightSource]? = nil,
        defaults: UserDefaults = .appGroup
    ) {
        guard !defaults.bool(forKey: Self.privacyMigrationKey) else { return }
        defaults.set(true, forKey: Self.privacyMigrationKey)
        print("🔍 [Spotlight] Running one-time privacy purge")

        let sources = injectedSources ?? Self.discoverSources()

        // 1. Blocked sources — purge via catalog bookkeeping…
        purgeBlockedSources(sources: sources)
        // …and ALSO by domain identifier, catalog-independent, so items
        // from an interrupted earlier crawl can't survive.
        let blockedDomains = sources
            .filter { !SpotlightIndexPolicy.shouldIndexSource($0) }
            .map { Self.domainIdentifier(for: $0.name) }
        if !blockedDomains.isEmpty {
            index.deleteSearchableItems(withDomainIdentifiers: blockedDomains) { error in
                if let error { print("❌ [Spotlight] privacy purge (domains) failed: \(error)") }
            }
        }

        // 2. Hidden items inside still-allowed sources.
        let hiddenIDs = catalog.entries
            .filter { SpotlightIndexPolicy.isHiddenPath($0.value.path) }
            .map(\.key)
        if !hiddenIDs.isEmpty {
            for id in hiddenIDs { catalog.entries.removeValue(forKey: id) }
            index.deleteSearchableItems(withIdentifiers: hiddenIDs) { error in
                if let error { print("❌ [Spotlight] privacy purge (hidden items) failed: \(error)") }
            }
        }
        saveCatalog()
    }

    @objc private func settingsChanged() {
        guard started else { return }
        applySettings()
    }

    /// React to a settings change: purge what was turned off, rebuild what
    /// was turned on. Purges happen immediately; rebuilds go through the
    /// normal (forced) crawl.
    func applySettings() {
        if !SpotlightSettings.indexingEnabled {
            purgeAll(reason: "indexing disabled")
            return
        }

        // Purge whatever the privacy/settings gate now blocks (sources the
        // user disabled, encrypted sources whose opt-in was revoked,
        // sources marked private).
        purgeBlockedSources(sources: Self.discoverSources())

        // Everything else (master re-enabled, names-only toggled, sources
        // re-enabled): rebuild. The settings hash mismatch forces items to
        // be re-emitted even when files are unchanged.
        scheduleCrawl(force: true, reason: "settings changed")
    }

    /// Purge every indexed source the SpotlightIndexPolicy gate blocks.
    /// Internal so tests can drive it with injected sources.
    /// Returns the purged source names.
    @discardableResult
    func purgeBlockedSources(sources: [SpotlightSource]) -> [String] {
        let indexedSources = Set(catalog.entries.values.map(\.remote))
        var purged: [String] = []

        for source in sources
        where indexedSources.contains(source.name) && !SpotlightIndexPolicy.shouldIndexSource(source) {
            purgeSource(source.name, reason: "blocked by privacy/settings gate")
            purged.append(source.name)
        }

        // Disabled remotes that no longer show up in discovery still need
        // purging by name.
        for name in indexedSources.intersection(SpotlightSettings.disabledSources)
        where !purged.contains(name) {
            purgeSource(name, reason: "source disabled")
            purged.append(name)
        }
        return purged
    }

    // MARK: Purging

    /// Remove every item Enter Space put in Spotlight and reset bookkeeping.
    func purgeAll(reason: String) {
        print("🔍 [Spotlight] Purging ALL indexed items (\(reason))")
        crawlTask?.cancel()
        catalog = Catalog()
        saveCatalog()
        index.deleteAllSearchableItems { error in
            if let error { print("❌ [Spotlight] deleteAllSearchableItems failed: \(error)") }
        }
    }

    /// Remove a single storage source's items — used when the user toggles a
    /// source off or deletes/disconnects the remote entirely.
    func purgeSource(_ name: String, reason: String) {
        print("🔍 [Spotlight] Purging source '\(name)' (\(reason))")
        catalog.entries = catalog.entries.filter { $0.value.remote != name }
        catalog.sourceCompletedAt.removeValue(forKey: name)
        saveCatalog()
        index.deleteSearchableItems(withDomainIdentifiers: [Self.domainIdentifier(for: name)]) { error in
            if let error { print("❌ [Spotlight] purge of '\(name)' failed: \(error)") }
        }
    }

    /// App-side hook: a remote was deleted in the UI. Purges its items and
    /// forgets any encrypted-indexing opt-in so a future remote reusing the
    /// name doesn't inherit the consent.
    func remoteWasDeleted(_ name: String) {
        guard started else { return }
        purgeSource(name, reason: "remote deleted")
        if SpotlightSettings.isEncryptedSourceOptedIn(name) {
            SpotlightSettings.setEncryptedSource(name, enabled: false)
        }
    }

    /// App-side hook: a file was deleted in the UI.
    func fileWasDeleted(remote: String, path: String) {
        guard started else { return }
        let cleanPath = path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        // Could be a folder: drop the item itself plus anything beneath it.
        let prefix = cleanPath + "/"
        var matched = catalog.entries.values
            .filter { $0.remote == remote && ($0.path == cleanPath || $0.path.hasPrefix(prefix)) }
            .map { Self.identifier(remote: $0.remote, path: $0.path) }
        if matched.isEmpty { matched = [Self.identifier(remote: remote, path: cleanPath)] }
        let ids = matched
        for id in ids { catalog.entries.removeValue(forKey: id) }
        saveCatalog()
        index.deleteSearchableItems(withIdentifiers: ids) { error in
            if let error { print("❌ [Spotlight] delete of \(ids.count) item(s) failed: \(error)") }
        }
    }

    // MARK: Identifiers & deep links

    /// uniqueIdentifier format: "esfile|<remote>|<relative path>"
    static func identifier(remote: String, path: String) -> String {
        "esfile|\(remote)|\(path)"
    }

    static func parseIdentifier(_ identifier: String) -> (remote: String, path: String)? {
        let parts = identifier.split(separator: "|", maxSplits: 2, omittingEmptySubsequences: false)
        guard parts.count == 3, parts[0] == "esfile", !parts[1].isEmpty else { return nil }
        return (String(parts[1]), String(parts[2]))
    }

    static func domainIdentifier(for source: String) -> String {
        "es.source.\(source)"
    }

    /// In-app navigation for a Spotlight tap / OpenFile intent: open the
    /// file's containing folder in the file browser.
    @MainActor
    static func navigate(toRemote remote: String, path: String) {
        navigate(toRemote: remote, folder: (path as NSString).deletingLastPathComponent)
    }

    /// Open `folder` (remote-relative, "" = remote root) of `remote` in
    /// the file browser. Also used by Offline Files to jump to a pin.
    @MainActor
    static func navigate(toRemote remote: String, folder: String) {
        let parent = folder.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        #if os(iOS)
        NotificationCenter.default.post(
            name: .openRemoteWindow,
            object: nil,
            userInfo: ["remote": remote, "path": "/" + parent]
        )
        #elseif os(macOS)
        // Reuse the AppDelegate's enterspace:// URL routing — it opens a
        // RemoteFilesView window directly, independent of whether the
        // menu-bar popover is mounted.
        var components = URLComponents()
        components.scheme = "enterspace"
        components.host = remote
        components.path = parent.isEmpty ? "/" : "/" + parent
        if let url = components.url, let delegate = AppDelegate.shared {
            delegate.application(NSApplication.shared, open: [url])
        }
        #endif
    }

    /// Entry point for CSSearchableItemActionType user activities.
    /// Returns true when the activity was a Spotlight tap we handled.
    @MainActor
    @discardableResult
    static func handleSpotlightUserActivity(_ userActivity: NSUserActivity) -> Bool {
        guard userActivity.activityType == CSSearchableItemActionType,
              let id = userActivity.userInfo?[CSSearchableItemActivityIdentifier] as? String,
              let (remote, path) = parseIdentifier(id) else {
            return false
        }
        print("🔍 [Spotlight] Result tapped: \(remote):\(path)")
        navigate(toRemote: remote, path: path)
        return true
    }

    // MARK: Crawling

    /// Manual "Rebuild Index Now". A plain forced crawl still skips every
    /// file whose catalog entry says "unchanged" — so when Spotlight's
    /// actual index had lost items (system purge, a failed batch, an
    /// earlier buggy crawl) the button LOOKED like it did nothing: the
    /// crawl ran, compared 20k unchanged entries, and emitted zero items.
    /// A rebuild must re-emit EVERYTHING: forget per-file freshness and
    /// the per-source completion stamps first, then crawl.
    func rebuildIndex(reason: String = "manual rebuild") {
        markCatalogStaleForRebuild()
        scheduleCrawl(force: true, reason: reason)
    }

    /// Catalog half of rebuildIndex — internal so tests can verify the
    /// re-emit behavior hermetically (rebuildIndex itself crawls the
    /// real configured sources).
    func markCatalogStaleForRebuild() {
        catalog.entries = catalog.entries.mapValues { entry in
            var entry = entry
            entry.size = -1 // force "changed" on the next crawl
            return entry
        }
        catalog.sourceCompletedAt = [:]
        saveCatalog()
    }

    /// Schedule a crawl; coalesces with any crawl already running.
    func scheduleCrawl(force: Bool, reason: String) {
        guard SpotlightSettings.indexingEnabled else { return }
        // ACTIVE-USE GATE: don't START a crawl while the user is actively using
        // a foreground media/browser surface — PASS-2 content extraction decodes
        // whole files (PDFKit/Vision/NSAttributedString) and would stack on top
        // of the foreground media decoder. Remember the request and re-schedule
        // it the moment the gate goes inactive (resumeDeferredActiveUseCrawl).
        if ActiveUseGate.isActiveSnapshot {
            pendingActiveUseCrawl = true
            pendingActiveUseForce = pendingActiveUseForce || force
            print("🔍 [Spotlight] Crawl deferred (\(reason)) — user is using media/browser; will run when that closes")
            return
        }
        if let task = crawlTask, !task.isCancelled {
            // A crawl is running; remember that another (forced) pass was
            // requested so settings changes aren't lost.
            pendingForcedCrawl = pendingForcedCrawl || force
            return
        }
        print("🔍 [Spotlight] Crawl scheduled (\(reason), force: \(force))")
        crawlTask = Task(priority: .utility) { [weak self] in
            // Runs concurrently with offline / watch sync again. The crawl's
            // PASS-2 content extraction drains per file (autoreleasepool) and
            // backs off on BackgroundMemory.underPressure, so it no longer needs
            // to hard-serialize behind a gate (which used to block the other
            // passes from running at all).
            await self?.crawl(force: force)
            guard let self else { return }
            let rerun = self.pendingForcedCrawl
            self.pendingForcedCrawl = false
            self.crawlTask = nil
            if rerun && !Task.isCancelled {
                self.scheduleCrawl(force: true, reason: "coalesced settings change")
            }
        }
    }

    /// Full crawl across all enabled sources.
    func crawl(force: Bool) async {
        guard SpotlightSettings.indexingEnabled else { return }

        let settingsHash = Self.currentSettingsHash()
        let settingsDirty = catalog.settingsHash != settingsHash
        if settingsDirty {
            // Names-only (or similar) changed: every item must be re-emitted
            // so stale textContent is replaced. Forget per-file freshness.
            catalog.entries = catalog.entries.mapValues { entry in
                var entry = entry
                entry.size = -1 // force "changed"
                return entry
            }
            catalog.sourceCompletedAt = [:]
            catalog.settingsHash = settingsHash
            saveCatalog()
        }

        // Resumability: consult the index's last client state — if the index
        // acknowledged our last batch, trust the catalog; if it's behind
        // (e.g. the app was killed mid-crawl), drop completion stamps so the
        // affected sources are re-walked.
        let lastState = await fetchLastClientState()
        if let lastState, lastState.settingsHash != settingsHash {
            catalog.sourceCompletedAt = [:]
        }

        let sources = Self.discoverSources()
        print("🔍 [Spotlight] Crawl starting — \(sources.count) source(s)")
        Self.spotlightLogger.notice("🔍 [Spotlight] Crawl starting — \(sources.count) source(s): \(LogRedaction.text(sources.map { "\($0.name)(\($0.type), enc:\($0.isEncrypted), priv:\($0.isPrivate), enabled:\(SpotlightIndexPolicy.shouldIndexSource($0)))" }.joined(separator: ", ")), privacy: .public)")

        // Drive the observable progress so the Rebuild Index button shows a
        // REAL indicator and stays "Rebuilding…" for the whole recursive
        // crawl, not a fixed 2.5 s. Only the indexable sources count.
        let indexableSources = sources.filter { SpotlightIndexPolicy.shouldIndexSource($0) }
        await MainActor.run { SpotlightRebuildProgress.shared.begin(totalSources: indexableSources.count) }
        defer { Task { @MainActor in SpotlightRebuildProgress.shared.end() } }

        // Purge sources that vanished from the configuration.
        let known = Set(sources.map(\.name))
        let indexed = Set(catalog.entries.values.map(\.remote))
        for gone in indexed.subtracting(known) {
            purgeSource(gone, reason: "source no longer configured")
        }

        // Purge sources the privacy gate blocks (disabled, encrypted
        // without opt-in, private) that somehow still have indexed items.
        purgeBlockedSources(sources: sources)

        for source in sources {
            if Task.isCancelled { return }
            guard SpotlightIndexPolicy.shouldIndexSource(source) else { continue }

            if !force,
               let completed = catalog.sourceCompletedAt[source.name],
               Date().timeIntervalSince1970 - completed < Self.minCrawlInterval {
                continue
            }

            await MainActor.run { SpotlightRebuildProgress.shared.enterSource(source.displayName) }
            do {
                if let localPath = source.localPath {
                    try await crawlLocalSource(source, rootPath: localPath)
                } else {
                    try await crawlRemoteSource(source)
                }
                catalog.sourceCompletedAt[source.name] = Date().timeIntervalSince1970
                saveCatalog()
            } catch is CancellationError {
                return
            } catch {
                print("⚠️ [Spotlight] Crawl of '\(source.name)' failed: \(error.localizedDescription)")
            }
            await MainActor.run { SpotlightRebuildProgress.shared.finishSource() }
        }
        print("🔍 [Spotlight] Crawl finished — \(catalog.entries.count) item(s) cataloged")
        Self.spotlightLogger.notice("🔍 [Spotlight] Crawl finished — \(self.catalog.entries.count) item(s) cataloged")
    }

    // MARK: Local-source crawl (names first, then content)

    /// Walk a local folder: PASS 1 puts a names-and-details item in the
    /// index for EVERY file immediately (discoverability never waits on
    /// extraction); PASS 2 upgrades extractable files with their actual
    /// content (text/PDF always, visual media behind the opt-in toggle).
    /// Internal so tests can drive it against a temp directory.
    func crawlLocalSource(_ source: SpotlightSource, rootPath: String) async throws {
        // Engine-level gate: a blocked source produces nothing, no matter
        // who calls this.
        guard SpotlightIndexPolicy.shouldIndexSource(source) else { return }
        let rootURL = URL(fileURLWithPath: rootPath, isDirectory: true)

        // Local-folder bookmarks need security-scoped access outside our
        // sandbox; resolve the matching bookmark when one exists.
        let scopedURL = Self.resolveBookmarkURL(named: source.name)
        let scoped = scopedURL?.startAccessingSecurityScopedResource() ?? false
        defer { if scoped { scopedURL?.stopAccessingSecurityScopedResource() } }

        // Directory walk happens in a synchronous helper (NSEnumerator's
        // iterator is unavailable from async contexts).
        let fileURLs = Self.collectRegularFileURLs(under: rootURL, limit: Self.maxFilesPerLocalSource)

        var seen = Set<String>()
        var batch: [CSSearchableItem] = []
        let namesOnly = SpotlightSettings.namesOnly
        /// Files PASS 2 should upgrade: (id, fileURL, relPath, size, modDate).
        var contentCandidates: [(id: String, fileURL: URL, relPath: String, size: Int64, modDate: Date?)] = []

        // PASS 1 — names & details for everything, immediately.
        for fileURL in fileURLs {
            if Task.isCancelled { throw CancellationError() }

            let values = try? fileURL.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])

            let relPath = Self.relativePath(of: fileURL, under: rootURL)
            guard !relPath.isEmpty else { continue }

            // Privacy gate: hidden files (dot-names, hidden flag, hidden
            // ancestors) are NEVER indexed. The enumerator already skips
            // most of these; the gate makes it a guarantee.
            guard SpotlightIndexPolicy.shouldIndex(
                source: source, relativePath: relPath,
                localFileURL: fileURL, localRootURL: rootURL
            ) else { continue }

            let id = Self.identifier(remote: source.name, path: relPath)
            seen.insert(id)

            let size = Int64(values?.fileSize ?? 0)
            let modTime = values?.contentModificationDate?.timeIntervalSince1970 ?? 0

            // Skip files that haven't changed since the last crawl.
            if let existing = catalog.entries[id], existing.size == size, existing.modTime == modTime {
                continue
            }

            let item = Self.makeItem(
                source: source,
                relPath: relPath,
                name: fileURL.lastPathComponent,
                size: size,
                modDate: values?.contentModificationDate,
                textContent: nil,
                localURL: fileURL
            )
            batch.append(item)
            catalog.entries[id] = CatalogEntry(
                remote: source.name, path: relPath, name: fileURL.lastPathComponent,
                size: size, modTime: modTime, contentIndexed: false
            )
            if !namesOnly, Self.canExtractAnyContent(from: fileURL) {
                contentCandidates.append((id, fileURL, relPath, size, values?.contentModificationDate))
            }

            if batch.count >= Self.batchSize {
                try await flushBatch(batch, source: source.name)
                batch.removeAll(keepingCapacity: true)
                try await Task.sleep(nanoseconds: Self.interBatchDelayNs)
            }
        }

        if !batch.isEmpty {
            try await flushBatch(batch, source: source.name)
            batch.removeAll(keepingCapacity: true)
        }
        try await removeVanishedEntries(for: source.name, seen: seen)
        saveCatalog()

        // PASS 2 — eager content upgrades (local bytes, zero downloads).
        for candidate in contentCandidates {
            if Task.isCancelled { throw CancellationError() }
            // Under memory pressure, pause before pulling the next file's bytes
            // into a PDF/Vision extractor — let the system reclaim first.
            var pressureWaits = 0
            while BackgroundMemory.shared.underPressure && pressureWaits < 8 {
                try await Task.sleep(nanoseconds: 1_500_000_000)
                pressureWaits += 1
            }
            // autoreleasepool: extractors decode whole files (PDFKit, Vision,
            // NSAttributedString) into autoreleased buffers; draining per file
            // keeps the crawl's peak flat instead of climbing across the source.
            let extracted: String? = autoreleasepool { Self.extractAnyContent(from: candidate.fileURL) }
            guard let text = extracted, !text.isEmpty else { continue }
            let item = Self.makeItem(
                source: source,
                relPath: candidate.relPath,
                name: candidate.fileURL.lastPathComponent,
                size: candidate.size,
                modDate: candidate.modDate,
                textContent: text,
                localURL: candidate.fileURL
            )
            batch.append(item)
            catalog.entries[candidate.id]?.contentIndexed = true

            if batch.count >= Self.batchSize {
                try await flushBatch(batch, source: source.name)
                batch.removeAll(keepingCapacity: true)
                try await Task.sleep(nanoseconds: Self.interBatchDelayNs)
            }
        }
        if !batch.isEmpty { try await flushBatch(batch, source: source.name) }
        saveCatalog()
    }

    /// Text extractors always; visual extractor only when the opt-in
    /// "Index image contents" toggle is ON.
    static func canExtractAnyContent(from url: URL) -> Bool {
        let ext = url.pathExtension
        if SpotlightContentExtractors.canExtract(fileExtension: ext) { return true }
        if SpotlightSettings.indexImageContents, SpotlightVisualExtractor.canExtract(fileExtension: ext) { return true }
        return false
    }

    static func extractAnyContent(from url: URL) -> String? {
        if let text = SpotlightContentExtractors.extractText(from: url) { return text }
        return SpotlightVisualExtractor.extractVisualText(from: url)
    }

    // MARK: Cloud-source crawl (names & details only)

    /// rclone operations/list response shapes. Tolerant on purpose:
    /// Size/IsDir/ModTime are optional with safe defaults so one odd
    /// backend field can't fail the decode and silently skip the whole
    /// source.
    private struct RemoteListResponse: Decodable { let list: [RemoteListItem]? }
    /// Internal (not fileprivate) so the remote-crawl integration test can
    /// construct fixtures and inject them through `remoteListerOverride`.
    struct RemoteListItem: Decodable {
        let Path: String
        let Name: String
        let Size: Int64?
        let ModTime: String?
        let IsDir: Bool?

        init(Path: String, Name: String, Size: Int64? = nil,
             ModTime: String? = nil, IsDir: Bool? = nil) {
            self.Path = Path; self.Name = Name; self.Size = Size
            self.ModTime = ModTime; self.IsDir = IsDir
        }
    }

    /// TEST SEAM (QA round-5 #6): the remote crawl normally hits the live
    /// rclone RC server (operations/list), which can't run in a hermetic
    /// test — which is exactly why 852's "recursive remote crawl" fix was
    /// never actually verified. When set, `crawlRemoteSource` lists through
    /// THIS closure instead of the RC server, so a test can feed a nested
    /// remote fixture and assert the emitted CSSearchableItem NAMES.
    /// `recurse` is honored: a recursive call returns the whole subtree.
    nonisolated(unsafe) static var remoteListerOverride:
        (@Sendable (_ fs: String, _ directory: String, _ recurse: Bool) async throws -> [RemoteListItem])?

    /// Index a cloud (or crypt) source by metadata only — every FILE AND
    /// FOLDER name under the remote, recursively. This is strictly a
    /// listing operation: file content is never transferred.
    func crawlRemoteSource(_ source: SpotlightSource) async throws {
        // Engine-level gate: blocked sources (encrypted without opt-in,
        // private, disabled) are never listed, let alone indexed.
        guard SpotlightIndexPolicy.shouldIndexSource(source) else { return }
        // The RC server may still be starting up around app launch. Wait
        // for it (bounded), and THROW when it never comes up — a silent
        // return here used to stamp the source "completed" for an hour,
        // which is why cloud sources were never indexed on iOS.
        // (The test seam lists without the RC server, so skip the wait.)
        if Self.remoteListerOverride == nil {
            var serverReady = await Rclone.getInstance().ensureServerRunning()
            var attempts = 0
            while !serverReady && attempts < 4 {
                attempts += 1
                try await Task.sleep(nanoseconds: 2_000_000_000)
                if Task.isCancelled { throw CancellationError() }
                serverReady = await Rclone.getInstance().ensureServerRunning()
            }
            guard serverReady else {
                throw SpotlightCrawlError(reason: "rclone server unavailable — source '\(source.name)' will be re-crawled")
            }
        }

        // Names-first listing. Preferred: ONE recursive list (rclone
        // walks — or ListR's server-side — the whole tree). Fallback:
        // when that single shot fails (big remotes can exceed the
        // timeout; some backends choke on recursive walks), do our own
        // breadth-first walk of per-directory listings so the source
        // still gets indexed instead of failing wholesale — the
        // build-851 "Rebuild Index never surfaces my remotes" report.
        //
        // The recursive shot is now CAPABILITY-GATED. A recursive
        // `operations/list` is only cheap when the backend implements native
        // ListR; without it rclone falls back to fs/walk.listRwalk, which
        // spawns a goroutine per directory blocked on a `--checkers`-sized
        // channel. Indexing whole crypt/sftp/OneDrive/Dropbox remotes that way
        // is what parked 31,454 goroutines and grew a 54 GB Go heap. Those
        // backends go straight to the bounded BFS walk instead — which was
        // already here as the failure fallback, just never reached in time.
        let listing: [RemoteListItem]
        // The test seam lists without a live RC server, so it keeps the
        // single-shot path; real backends must prove they have native ListR.
        // Not `a || await b` — `||` takes an autoclosure, which can't be async.
        let canListRecursively: Bool
        if Self.remoteListerOverride != nil {
            canListRecursively = true
        } else {
            canListRecursively = await Rclone.getInstance().backendSupportsListR(remote: source.name)
        }
        if !canListRecursively {
            Self.spotlightLogger.notice("🔍 [Spotlight] '\(LogRedaction.name(source.name), privacy: .public)' has no native ListR — walking breadth-first instead of a recursive list")
            listing = try await Self.listRemoteBreadthFirst(
                fs: "\(source.name):", limit: Self.maxFilesPerCloudSource)
            Self.spotlightLogger.notice("🔍 [Spotlight] BFS walk of '\(LogRedaction.name(source.name), privacy: .public)' returned \(listing.count) entr(ies)")
        } else {
            var recursed: [RemoteListItem]
            do {
                recursed = try await Self.listRemote(fs: "\(source.name):", directory: "", recurse: true)
                Self.spotlightLogger.notice("🔍 [Spotlight] Recursive listing of '\(LogRedaction.name(source.name), privacy: .public)' returned \(recursed.count) entr(ies)")
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                print("⚠️ [Spotlight] Recursive listing of '\(source.name)' failed (\(error.localizedDescription)) — falling back to a directory walk")
                Self.spotlightLogger.notice("⚠️ [Spotlight] Recursive listing of '\(LogRedaction.name(source.name), privacy: .public)' failed (\(LogRedaction.text(error.localizedDescription), privacy: .public)) — falling back to BFS walk")
                recursed = try await Self.listRemoteBreadthFirst(
                    fs: "\(source.name):", limit: Self.maxFilesPerCloudSource)
                Self.spotlightLogger.notice("🔍 [Spotlight] BFS walk of '\(LogRedaction.name(source.name), privacy: .public)' returned \(recursed.count) entr(ies)")
            }
            listing = recursed
        }

        var seen = Set<String>()
        var batch: [CSSearchableItem] = []

        for entry in listing.prefix(Self.maxFilesPerCloudSource) {
            if Task.isCancelled { throw CancellationError() }

            let relPath = entry.Path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            guard !relPath.isEmpty else { continue }

            // Privacy gate: dotfiles and anything under a hidden directory
            // never reach the index, on any backend.
            guard SpotlightIndexPolicy.shouldIndex(source: source, relativePath: relPath) else { continue }

            let isDir = entry.IsDir ?? false
            let size = max(entry.Size ?? 0, 0) // rclone reports -1 for dirs
            let id = Self.identifier(remote: source.name, path: relPath)
            seen.insert(id)

            let modDate = entry.ModTime?.parseRcloneModTime()
            let modTime = modDate?.timeIntervalSince1970 ?? 0
            if let existing = catalog.entries[id], existing.size == size, existing.modTime == modTime {
                continue
            }

            let item = Self.makeItem(
                source: source,
                relPath: relPath,
                name: entry.Name,
                size: size,
                modDate: modDate,
                textContent: nil, // not locally available — metadata only
                localURL: nil,
                isDir: isDir
            )
            batch.append(item)
            catalog.entries[id] = CatalogEntry(
                remote: source.name, path: relPath, name: entry.Name,
                size: size, modTime: modTime, contentIndexed: false
            )

            if batch.count >= Self.batchSize {
                try await flushBatch(batch, source: source.name)
                batch.removeAll(keepingCapacity: true)
                try await Task.sleep(nanoseconds: Self.interBatchDelayNs)
            }
        }

        if !batch.isEmpty { try await flushBatch(batch, source: source.name) }
        try await removeVanishedEntries(for: source.name, seen: seen)
        saveCatalog()
    }

    /// One operations/list call. `recurse` must live inside rclone's
    /// nested "opt" object (a top-level key is silently ignored — the
    /// classic Keep Offline build-849 bug). Returned paths are relative
    /// to `fs`. Metadata only; mime types are skipped (unused here).
    private static func listRemote(
        fs: String, directory: String, recurse: Bool
    ) async throws -> [RemoteListItem] {
        // Test seam: bypass the live RC server when an override is installed.
        if let override = remoteListerOverride {
            return try await override(fs, directory, recurse)
        }
        let payload: [String: Any] = [
            "fs": fs,
            "remote": directory,
            "opt": [
                "recurse": recurse,
                "filesOnly": false, // folders are indexed by name too
                "noMimeType": true,
                "noModTime": false,
            ],
        ]
        let body = try JSONSerialization.data(withJSONObject: payload)
        let response: RemoteListResponse? = try await withCheckedThrowingContinuation { continuation in
            Rclone.getInstance().request(
                queryString: "operations/list",
                jsonData: body,
                timeout: 300,
                decodeAs: RemoteListResponse.self
            ) { decoded, error in
                if let error { continuation.resume(throwing: error) }
                else { continuation.resume(returning: decoded) }
            }
        }
        return response?.list ?? []
    }

    /// Manual recursion fallback: breadth-first walk with one
    /// NON-recursive listing per directory. Slower than a single
    /// recursive list but resilient — one huge/slow/unlistable subtree
    /// can't take the whole source down with it. Bounded by the item
    /// cap, a directory cap, and the hidden-path gate (hidden subtrees
    /// are never descended into; their items would be dropped anyway).
    private static func listRemoteBreadthFirst(
        fs: String, limit: Int, maxDirectories: Int = 2_000
    ) async throws -> [RemoteListItem] {
        var out: [RemoteListItem] = []
        var queue: [String] = [""]
        var visited = Set<String>()
        while !queue.isEmpty, out.count < limit, visited.count < maxDirectories {
            if Task.isCancelled { throw CancellationError() }
            let dir = queue.removeFirst()
            guard visited.insert(dir).inserted else { continue }
            let entries: [RemoteListItem]
            do {
                entries = try await listRemote(fs: fs, directory: dir, recurse: false)
            } catch {
                // The ROOT failing means the source is unreachable —
                // propagate so the crawl is retried later instead of
                // stamping the source "completed" with zero items.
                if dir.isEmpty { throw error }
                print("⚠️ [Spotlight] Skipping unlistable directory '\(dir)': \(error.localizedDescription)")
                continue
            }
            for entry in entries {
                out.append(entry)
                if entry.IsDir ?? false {
                    let rel = entry.Path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
                    if !SpotlightIndexPolicy.isHiddenPath(rel) {
                        queue.append(entry.Path)
                    }
                }
            }
        }
        return out
    }

    // MARK: Lazy content upgrades (on access / pinned mirrors)

    /// On-access hook: the user opened/previewed/downloaded a file and its
    /// PLAINTEXT bytes are sitting at `localFileURL`. Upgrade the file's
    /// existing names-only Spotlight item with extracted content (text/PDF
    /// always; visual media behind the "Index image contents" toggle).
    /// Every privacy gate still applies; names-only mode disables this
    /// entirely. Extraction runs off-thread; safe to call from UI paths.
    func noteFileAccessed(remote: String, path: String, localFileURL: URL) {
        guard started else { return }
        upgradeQueue.async { [weak self] in
            guard let self else { return }
            // Never START an extract → encode → write cycle on the way to the
            // background. `catalogURL` lives in the App Group container, and
            // iOS SIGKILLs a process that holds a lock on an App Group file as
            // it suspends (RUNNINGBOARD 0xdead10cc) — the same kill that takes
            // out MediaIndexStore's write transactions. Two device logs caught
            // this queue inside `saveCatalog()`'s JSONEncoder.
            //
            // Skipping costs nothing: the entry keeps `contentIndexed == false`,
            // so the next access or crawl upgrades it. See AppSuspensionGate.
            if AppSuspensionGate.isSuspending { return }
            if self.upgradeItemWithLocalContent(
                remote: remote, path: path, localFileURL: localFileURL,
                sources: Self.discoverSources()
            ) {
                print("🔍 [Spotlight] Upgraded with content on access: \(remote):\(path)")
            }
        }
    }

    /// TEST SUPPORT: drive the on-open trigger the same way `noteFileAccessed`
    /// does (the `started` guard + the upgrade-queue hop), but with INJECTED
    /// sources so the test never has to parse a real rclone.conf. Returns the
    /// upgrade result after the queued work drains. Mirrors production code so
    /// the test actually exercises the trigger, not just the core.
    @discardableResult
    func noteFileAccessedForTesting(
        remote: String, path: String, localFileURL: URL, sources: [SpotlightSource]
    ) -> Bool {
        guard started else { return false }
        var didUpgrade = false
        upgradeQueue.sync {
            didUpgrade = self.upgradeItemWithLocalContent(
                remote: remote, path: path, localFileURL: localFileURL, sources: sources
            )
        }
        return didUpgrade
    }

    /// TEST SUPPORT: flip the `started` gate so the on-open trigger runs
    /// without a full `start()` (which would kick off real crawls).
    func markStartedForTesting() { started = true }

    /// Synchronous upgrade core (internal so tests drive it hermetically
    /// with injected sources). Returns true when the item was re-emitted
    /// with content.
    @discardableResult
    func upgradeItemWithLocalContent(
        remote: String,
        path: String,
        localFileURL: URL,
        sources: [SpotlightSource]
    ) -> Bool {
        guard SpotlightSettings.indexingEnabled, !SpotlightSettings.namesOnly else { return false }
        let cleanPath = path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard !cleanPath.isEmpty else { return false }
        let id = Self.identifier(remote: remote, path: cleanPath)
        // Only upgrade files the crawl already cataloged (so a private /
        // encrypted / disabled source can never sneak in through access).
        guard let entry = catalog.entries[id], !entry.contentIndexed else { return false }
        guard Self.canExtractAnyContent(from: localFileURL) else { return false }
        guard let source = sources.first(where: { $0.name == remote }),
              SpotlightIndexPolicy.shouldIndex(source: source, relativePath: cleanPath) else { return false }
        guard let text = Self.extractAnyContent(from: localFileURL), !text.isEmpty else { return false }

        let item = Self.makeItem(
            source: source,
            relPath: cleanPath,
            name: entry.name,
            size: entry.size,
            modDate: entry.modTime > 0 ? Date(timeIntervalSince1970: entry.modTime) : nil,
            textContent: text,
            localURL: nil
        )
        index.indexSearchableItems([item]) { error in
            if let error { print("❌ [Spotlight] on-access upgrade failed: \(error)") }
        }
        catalog.entries[id]?.contentIndexed = true
        saveCatalog()
        return true
    }

    /// Cap on content upgrades per pinned-mirror pass (decrypting mirrors
    /// is not free; the next pin refresh picks up where this left off).
    private static let maxPinnedUpgradesPerPass = 100

    /// Eagerly extract content for Keep Offline pinned files: their bytes
    /// are already on this device (encrypted mirrors), so "pinned = local"
    /// gets the same treatment as local folders.
    ///
    /// This fires after every offline-pin sync, so it MUST NOT block the UI.
    /// It snapshots the pins + their (thread-safe) mirror stores on the main
    /// actor — cheap, no decrypt — then runs the whole-index read, per-file
    /// decrypt, and content extraction OFF the main thread on `upgradeQueue`.
    /// Previously the entire loop (including per-file decryption) ran on the
    /// main actor, which made scrolling/swiping choppy during a sync.
    func schedulePinnedMirrorContentUpgrade() {
        guard SpotlightSettings.indexingEnabled, !SpotlightSettings.namesOnly else { return }
        Task { @MainActor [weak self] in
            guard let self else { return }
            // Main-actor snapshot only (resolves pins → mirror stores; no I/O),
            // then hand the heavy work to a nonisolated runner that hops to the
            // background upgrade queue. (Capturing self in the @Sendable queue
            // closure has to happen from a nonisolated context, not inside this
            // @MainActor Task — same pattern as noteFileAccessed.)
            self.runPinnedMirrorUpgrade(inputs: OfflinePinManager.shared.resolvedMirrors())
        }
    }

    /// Off-main worker for `schedulePinnedMirrorContentUpgrade`: parses sources,
    /// reads each mirror index, and decrypts + extracts content for pinned files
    /// that aren't content-indexed yet — all on `upgradeQueue`, never main.
    private func runPinnedMirrorUpgrade(inputs: [(pin: OfflinePin, mirror: OfflineMirrorStore)]) {
        upgradeQueue.async { [weak self] in
            guard let self else { return }
            if AppSuspensionGate.isSuspending { return }
            let sources = Self.discoverSources()
            var upgraded = 0
            for (pin, mirror) in inputs {
                guard let source = sources.first(where: { $0.name == pin.remote }),
                      SpotlightIndexPolicy.shouldIndexSource(source) else { continue }
                for entry in mirror.entries() {
                    guard upgraded < Self.maxPinnedUpgradesPerPass else { return }
                    // Checked per file for the same reason as `noteFileAccessed`:
                    // this pass fires after every pin sync and each upgraded file
                    // ends in a catalog write to the App Group. Stop before
                    // starting another rather than mid-write; the next pin
                    // refresh resumes where this left off.
                    if AppSuspensionGate.isSuspending { return }
                    // Back off under memory pressure rather than decrypting +
                    // extracting the next pinned file while the system is tight.
                    if BackgroundMemory.shared.underPressure { return }
                    // autoreleasepool: decrypt-to-temp + content extraction
                    // allocate autoreleased buffers per file; drain each one so
                    // a large pinned mirror doesn't ramp this serial pass's peak.
                    autoreleasepool {
                        let fullPath = pin.path.isEmpty ? entry.relPath : "\(pin.path)/\(entry.relPath)"
                        let cleanPath = fullPath.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
                        let id = Self.identifier(remote: pin.remote, path: cleanPath)
                        guard let cat = self.catalog.entries[id], !cat.contentIndexed else { return }
                        guard SpotlightIndexPolicy.shouldIndex(source: source, relativePath: cleanPath) else { return }
                        let ext = (cleanPath as NSString).pathExtension
                        let textCapable = SpotlightContentExtractors.canExtract(fileExtension: ext)
                        let visualCapable = SpotlightSettings.indexImageContents
                            && SpotlightVisualExtractor.canExtract(fileExtension: ext)
                        guard textCapable || visualCapable else { return }
                        guard let temp = try? mirror.decryptToTemporaryFile(relPath: entry.relPath) else { return }
                        upgraded += 1
                        self.noteFileAccessedConsumingTemp(remote: pin.remote, path: cleanPath, tempFileURL: temp)
                    }
                }
            }
        }
    }

    /// noteFileAccessed variant that owns (and deletes) a decrypted temp.
    private func noteFileAccessedConsumingTemp(remote: String, path: String, tempFileURL: URL) {
        noteFileAccessed(remote: remote, path: path, localFileURL: tempFileURL)
        upgradeQueue.async {
            try? FileManager.default.removeItem(at: tempFileURL.deletingLastPathComponent())
        }
    }

    /// Delete index items for files that existed last crawl but not now.
    private func removeVanishedEntries(for sourceName: String, seen: Set<String>) async throws {
        let vanished = catalog.entries.filter { $0.value.remote == sourceName && !seen.contains($0.key) }
        guard !vanished.isEmpty else { return }
        for key in vanished.keys { catalog.entries.removeValue(forKey: key) }
        try await deleteItems(identifiers: Array(vanished.keys))
    }

    // MARK: Item construction

    static func makeItem(
        source: SpotlightSource,
        relPath: String,
        name: String,
        size: Int64,
        modDate: Date?,
        textContent: String?,
        localURL: URL?,
        isDir: Bool = false
    ) -> CSSearchableItem {
        let displayName = Base64FileNameHelper.displayName(for: name, isDir: isDir)
        let contentType: UTType = isDir
            ? .folder
            : (UTType(filenameExtension: (name as NSString).pathExtension.lowercased()) ?? .data)

        let attributes = CSSearchableItemAttributeSet(contentType: contentType)
        attributes.displayName = displayName
        attributes.title = displayName
        if !isDir { attributes.fileSize = NSNumber(value: size) }
        attributes.contentModificationDate = modDate
        attributes.contentURL = localURL
        let folder = (relPath as NSString).deletingLastPathComponent
        let detail = isDir ? "Folder" : ByteCountFormatter.string(fromByteCount: size, countStyle: .file)
        attributes.contentDescription = folder.isEmpty
            ? "\(source.displayName) — \(detail)"
            : "\(source.displayName)/\(folder) — \(detail)"
        attributes.keywords = [source.displayName, "Enter Space"]
        if let textContent, !textContent.isEmpty {
            attributes.textContent = textContent
        }

        let item = CSSearchableItem(
            uniqueIdentifier: identifier(remote: source.name, path: relPath),
            domainIdentifier: domainIdentifier(for: source.name),
            attributeSet: attributes
        )
        item.expirationDate = Date().addingTimeInterval(itemLifetime)

        // Donate the matching AppEntity into the semantic index alongside
        // the searchable item (App Intents ↔ Spotlight association).
        let entity = FileEntity(
            id: identifier(remote: source.name, path: relPath),
            name: displayName,
            remote: source.name,
            remoteDisplayName: source.displayName,
            path: relPath,
            size: size,
            modificationDate: modDate,
            isLocallyIndexed: textContent != nil
        )
        item.associateAppEntity(entity, priority: 0)

        return item
    }

    // MARK: Batch plumbing

    private struct ClientState: Codable {
        var settingsHash: String
        var lastSource: String
        var timestamp: TimeInterval
    }

    private func flushBatch(_ items: [CSSearchableItem], source: String) async throws {
        // Index-dump logging: every flushed item is visible in `log show`
        // so a Rebuild Index pass can be VERIFIED to have emitted nested
        // remote paths (QA round-5 evidence requirement).
        Self.spotlightLogger.notice("🔍 [Spotlight] Flushing \(items.count) item(s) for '\(LogRedaction.name(source), privacy: .public)': \(LogRedaction.text(items.prefix(50).map(\.uniqueIdentifier).joined(separator: " | ")), privacy: .public)")
        let state = ClientState(
            settingsHash: Self.currentSettingsHash(),
            lastSource: source,
            timestamp: Date().timeIntervalSince1970
        )
        let stateData = (try? JSONEncoder().encode(state)) ?? Data()

        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            index.beginBatch()
            index.indexSearchableItems(items, completionHandler: nil)
            index.endBatch(withClientState: stateData) { error in
                if let error { continuation.resume(throwing: error) }
                else { continuation.resume() }
            }
        }
        let emitted = items.count
        await MainActor.run { SpotlightRebuildProgress.shared.addEmitted(emitted) }
    }

    private func deleteItems(identifiers: [String]) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            index.deleteSearchableItems(withIdentifiers: identifiers) { error in
                if let error { continuation.resume(throwing: error) }
                else { continuation.resume() }
            }
        }
    }

    private func fetchLastClientState() async -> ClientState? {
        await withCheckedContinuation { continuation in
            index.fetchLastClientState { data, _ in
                guard let data, !data.isEmpty,
                      let state = try? JSONDecoder().decode(ClientState.self, from: data) else {
                    continuation.resume(returning: nil)
                    return
                }
                continuation.resume(returning: state)
            }
        }
    }

    private static func currentSettingsHash() -> String {
        let optIns = SpotlightSettings.enabledEncryptedSources.sorted().joined(separator: ",")
        return "v3|namesOnly=\(SpotlightSettings.namesOnly)|encOptIn=\(optIns)|visual=\(SpotlightSettings.indexImageContents)"
    }

    // MARK: Catalog persistence

    private func loadCatalog() {
        guard let data = try? Data(contentsOf: catalogURL),
              let decoded = try? JSONDecoder().decode(Catalog.self, from: data) else { return }
        catalog = decoded
    }

    private func saveCatalog() {
        guard let data = try? JSONEncoder().encode(catalog) else { return }
        try? data.write(to: catalogURL, options: .atomic)
    }

    /// Snapshot of the catalog for App Intents queries (name search,
    /// suggested entities). Cheap: in-memory dictionary copy.
    func catalogEntries() -> [CatalogEntry] {
        Array(catalog.entries.values)
    }

    func catalogEntry(forIdentifier id: String) -> CatalogEntry? {
        catalog.entries[id]
    }

    /// TEST SUPPORT: seed catalog entries directly, simulating an index
    /// state left behind by an earlier build (e.g. pre-privacy-rules items
    /// that the one-shot migration must purge).
    func seedCatalogEntriesForTesting(_ entries: [String: CatalogEntry]) {
        for (id, entry) in entries { catalog.entries[id] = entry }
        saveCatalog()
    }

    // MARK: Source discovery

    /// Storage sources eligible for indexing: parsed from rclone.conf
    /// (works without the rclone server), filtered the same way the
    /// Storage list filters remotes (no internal/serve/preview remotes, no
    /// other devices' local-folder bookmarks).
    static func discoverSources() -> [SpotlightSource] {
        let sections = parseRcloneConf()
        guard !sections.isEmpty else { return [] }

        let privateNames = SpotlightIndexPolicy.privateSourceNames()
        var sources: [SpotlightSource] = []
        for (name, config) in sections {
            guard let type = config["type"] else { continue }

            // Internal machinery, never user-facing.
            if name.hasSuffix(".flash-previewer") { continue }
            if name.hasPrefix(".enter-space-serve-") { continue }
            // Local-folder bookmarks from OTHER devices can't resolve here.
            if DeviceIdentifier.isDeviceSpecificRemote(name),
               !DeviceIdentifier.shared.belongsToThisDevice(name) {
                continue
            }

            let display = DeviceIdentifier.shared.removePrefix(from: name) ?? name
            let localPath = resolveLocalPath(for: name, in: sections)
            sources.append(SpotlightSource(
                name: name,
                displayName: display,
                type: type,
                localPath: localPath,
                isEncrypted: SpotlightIndexPolicy.isEncryptedSource(name, in: sections),
                isPrivate: privateNames.contains(name) || privateNames.contains(display)
            ))
        }
        return sources.sorted { $0.displayName.localizedCaseInsensitiveCompare($1.displayName) == .orderedAscending }
    }

    /// Follows alias chains to an absolute local path. Returns nil for
    /// cloud remotes and for crypt anywhere in the chain (files on disk are
    /// ciphertext — direct reads would index garbage).
    static func resolveLocalPath(for remoteName: String, in sections: [String: [String: String]]) -> String? {
        var current = remoteName
        for _ in 0..<10 {
            guard let config = sections[current], let type = config["type"] else { return nil }
            guard type == "alias" else { return nil }
            guard let target = config["remote"]?.trimmingCharacters(in: CharacterSet(charactersIn: "\"")) else { return nil }
            if target.hasPrefix("/") { return target }
            if let colon = target.firstIndex(of: ":") {
                current = String(target[..<colon])
            } else {
                current = target
            }
        }
        return nil
    }

    /// Minimal INI parse of rclone.conf from the app group. An ENCRYPTED
    /// conf is decrypted through the in-process rclone layer (which loaded
    /// it at startup with the Keychain password) — this used to return [:]
    /// for encrypted configs, which meant source discovery found ZERO
    /// sources and Spotlight indexed nothing at all for any user with
    /// Config Encryption enabled. (The old marker check also used a raw
    /// `hasPrefix`, which missed rclone's comment-headed encrypted files.)
    static func parseRcloneConf() -> [String: [String: String]] {
        guard let appGroupURL = FileManager.default.containerURL(
            forSecurityApplicationGroupIdentifier: ESAppGroup.id
        ) else { return [:] }
        let confURL = appGroupURL.appendingPathComponent("Documents/rclone.conf")
        guard let content = try? String(contentsOf: confURL, encoding: .utf8) else { return [:] }
        if RcloneConfCrypto.isEncrypted(content) {
            guard let password = RcloneConfPasswordManager.password,
                  let plaintext = try? RcloneConfCrypto.decrypt(at: confURL, password: password) else {
                print("⚠️ [Spotlight] rclone.conf is encrypted and no password is available — no sources discovered")
                return [:]
            }
            return parseConfString(plaintext)
        }
        return parseConfString(content)
    }

    static func parseConfString(_ content: String) -> [String: [String: String]] {
        var sections: [String: [String: String]] = [:]
        var current: String?
        for line in content.components(separatedBy: .newlines) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("#") || trimmed.hasPrefix(";") { continue }
            if trimmed.hasPrefix("["), trimmed.hasSuffix("]") {
                current = String(trimmed.dropFirst().dropLast())
                sections[current!] = [:]
            } else if let eq = trimmed.firstIndex(of: "="), let section = current {
                let key = String(trimmed[..<eq]).trimmingCharacters(in: .whitespaces)
                let value = String(trimmed[trimmed.index(after: eq)...]).trimmingCharacters(in: .whitespaces)
                sections[section]?[key] = value
            }
        }
        return sections
    }

    // MARK: Helpers

    /// Synchronous bounded directory walk — NSEnumerator iteration is not
    /// allowed directly in async contexts.
    private static func collectRegularFileURLs(under rootURL: URL, limit: Int) -> [URL] {
        guard let enumerator = FileManager.default.enumerator(
            at: rootURL,
            includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey],
            options: [.skipsHiddenFiles, .skipsPackageDescendants]
        ) else {
            return []
        }
        var urls: [URL] = []
        for case let url as URL in enumerator {
            guard (try? url.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true else { continue }
            urls.append(url)
            if urls.count >= limit { break }
        }
        return urls
    }

    private static func relativePath(of fileURL: URL, under rootURL: URL) -> String {
        let filePath = fileURL.standardizedFileURL.path
        let rootPath = rootURL.standardizedFileURL.path
        guard filePath.hasPrefix(rootPath) else { return "" }
        return String(filePath.dropFirst(rootPath.count)).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
    }

    /// Resolve the security-scoped bookmark stored for a local-folder
    /// bookmark source, if one exists (same store BookmarkManager writes).
    private static func resolveBookmarkURL(named name: String) -> URL? {
        struct StoredBookmark: Codable {
            var name: String
            var bookmarkData: Data
        }
        guard let data = UserDefaults.appGroup.data(forKey: "LocalFolderBookmarks"),
              let bookmarks = try? JSONDecoder().decode([StoredBookmark].self, from: data),
              let match = bookmarks.first(where: { $0.name == name }) else { return nil }
        var isStale = false
        #if os(macOS)
        let options: URL.BookmarkResolutionOptions = [.withSecurityScope]
        #else
        let options: URL.BookmarkResolutionOptions = ProcessInfo.processInfo.isiOSAppOnMac
            ? [URL.BookmarkResolutionOptions(rawValue: 1 << 10)] : []
        #endif
        return try? URL(resolvingBookmarkData: match.bookmarkData, options: options, relativeTo: nil, bookmarkDataIsStale: &isStale)
    }
}

// MARK: - CSSearchableIndexDelegate

extension SpotlightIndexManager: CSSearchableIndexDelegate {

    func searchableIndex(
        _ searchableIndex: CSSearchableIndex,
        reindexAllSearchableItemsWithAcknowledgementHandler acknowledgementHandler: @escaping () -> Void
    ) {
        print("🔍 [Spotlight] System requested reindex of ALL items")
        Task(priority: .utility) { [weak self] in
            // Forget freshness so everything is re-emitted.
            self?.catalog.sourceCompletedAt = [:]
            self?.catalog.entries = [:]
            await self?.crawl(force: true)
            acknowledgementHandler()
        }
    }

    func searchableIndex(
        _ searchableIndex: CSSearchableIndex,
        reindexSearchableItemsWithIdentifiers identifiers: [String],
        acknowledgementHandler: @escaping () -> Void
    ) {
        print("🔍 [Spotlight] System requested reindex of \(identifiers.count) item(s)")
        Task(priority: .utility) { [weak self] in
            guard let self else { acknowledgementHandler(); return }
            let sources = Self.discoverSources()
            var items: [CSSearchableItem] = []
            var deletions: [String] = []

            for id in identifiers {
                guard let (remote, path) = Self.parseIdentifier(id),
                      let source = sources.first(where: { $0.name == remote }),
                      SpotlightIndexPolicy.shouldIndex(source: source, relativePath: path) else {
                    deletions.append(id)
                    continue
                }

                if let rootPath = source.localPath {
                    let rootURL = URL(fileURLWithPath: rootPath, isDirectory: true)
                    let fileURL = rootURL.appendingPathComponent(path)
                    guard SpotlightIndexPolicy.shouldIndex(
                        source: source, relativePath: path,
                        localFileURL: fileURL, localRootURL: rootURL
                    ) else {
                        deletions.append(id)
                        self.catalog.entries.removeValue(forKey: id)
                        continue
                    }
                    let values = try? fileURL.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey])
                    guard values?.isRegularFile == true else {
                        deletions.append(id)
                        self.catalog.entries.removeValue(forKey: id)
                        continue
                    }
                    let text = SpotlightSettings.namesOnly ? nil : SpotlightContentExtractors.extractText(from: fileURL)
                    items.append(Self.makeItem(
                        source: source,
                        relPath: path,
                        name: fileURL.lastPathComponent,
                        size: Int64(values?.fileSize ?? 0),
                        modDate: values?.contentModificationDate,
                        textContent: text,
                        localURL: fileURL
                    ))
                } else if let entry = self.catalogEntry(forIdentifier: id) {
                    items.append(Self.makeItem(
                        source: source,
                        relPath: entry.path,
                        name: entry.name,
                        size: entry.size,
                        modDate: entry.modTime > 0 ? Date(timeIntervalSince1970: entry.modTime) : nil,
                        textContent: nil,
                        localURL: nil
                    ))
                }
            }

            if !items.isEmpty { try? await self.flushBatch(items, source: "reindex") }
            if !deletions.isEmpty { try? await self.deleteItems(identifiers: deletions) }
            self.saveCatalog()
            acknowledgementHandler()
        }
    }
}

#endif // canImport(CoreSpotlight)
