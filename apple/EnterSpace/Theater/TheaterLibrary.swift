//
//  TheaterLibrary.swift
//  Enter Space
//
//  @MainActor view-model backing the Theater media-center UI (Phase E:
//  browsing + metadata, NOT playback). It:
//    * persists the user's linked source folders in app-group defaults,
//    * scans each source with `TheaterScanner` over `RcloneTheaterListing`,
//    * resolves every unmatched item against TMDB (honoring pinned
//      "Fix match…" overrides), persisting matches,
//    * publishes Netflix-style shelves (Recently Added, Movies, TV Shows,
//      per-genre) plus scan/resolve progress,
//    * fetches detail payloads (movie/TV details, seasons→episodes) on demand.
//
//  Shared backend — a member of iOS, macOS AND the EnterSpaceTV target. The
//  logic (scan, TMDB resolve, shelves, persistence) is platform-neutral; the
//  Theater *UI* views (root/detail/player/artwork) stay iOS/macOS-only. tvOS
//  builds native SwiftUI views in EnterSpaceTV on top of this same view-model.
//

import Foundation
import SwiftUI
import Combine
import CryptoKit
import AVFoundation
import ImageIO
import UniformTypeIdentifiers
import MediaStream
#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif

// MARK: - Source folder

/// One linked movie/TV source folder: a remote + a path on it.
struct TheaterSource: Codable, Equatable, Identifiable, Sendable {
    var remote: String
    var path: String
    var id: String { remote + "\u{1F}" + path }

    /// Human-friendly label for the shelves' "scanning …" line and source list.
    var displayName: String {
        let cleanRemote = remote.hasSuffix(":") ? String(remote.dropLast()) : remote
        let trimmedPath = path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        return trimmedPath.isEmpty ? cleanRemote : "\(cleanRemote)/\(trimmedPath)"
    }
}

// MARK: - Shelf model

/// A titled row of resolved library entries for the shelf UI.
struct TheaterShelf: Identifiable, Equatable, Codable {
    var id: String
    var title: String
    var entries: [TheaterEntry]
}

/// One playable episode file, mapping a season/episode number to its concrete
/// remote location. Threaded through so the detail view's per-episode Play can
/// open the exact file in the media gallery without another scan.
struct TheaterEpisodeFile: Equatable, Hashable, Sendable, Identifiable, Codable {
    var season: Int?
    var episode: Int?
    /// The remote this file lives on.
    var remote: String
    /// Full path relative to the remote root (source path + scanned path).
    var fullPath: String
    /// File size in bytes from the scanner listing, when known. Drives the
    /// offline-download storage guard + byte progress (nil/0 ⇒ excluded from
    /// the guard sum). Optional so caches persisted before this field decode.
    var fileSize: Int64?
    /// Season-set disc number when this file is a whole disc ("Season 1
    /// Disc 2"). Optional so older caches decode.
    var disc: Int? = nil
    /// For a file holding several episodes (a disc rip, or "S01E01-E02"):
    /// where in the file this episode plays, in seconds. nil for an ordinary
    /// one-episode file, and for a disc not split yet.
    var segmentStart: Double? = nil
    var segmentEnd: Double? = nil
    var id: String {
        guard let segmentStart else { return remote + "\u{1F}" + fullPath }
        return remote + "\u{1F}" + fullPath + "\u{1F}@" + String(Int(segmentStart.rounded()))
    }
    /// True for a disc rip that hasn't been split into its episodes yet.
    var isUnsplitDisc: Bool { disc != nil && segmentStart == nil }

    /// The containing folder (relative to remote root) for the gallery target.
    var folderPath: String { (fullPath as NSString).deletingLastPathComponent }
    /// The file name the gallery slideshow should start on.
    var fileName: String { (fullPath as NSString).lastPathComponent }
}

/// A resolved, displayable library entry — a movie file or a grouped show.
/// Carries the TMDB id and enough parsed metadata to render a poster card and
/// route to a detail view without another scan.
struct TheaterEntry: Identifiable, Equatable, Hashable, Sendable, Codable {
    enum Kind: String, Equatable, Hashable, Sendable, Codable { case movie, show }

    /// Stable identity: for movies the file's override key, for shows the
    /// show grouping title. Used for shelf diffing and navigation.
    var id: String
    var kind: Kind
    var title: String
    var year: Int?
    var tmdbID: Int?
    var posterPath: String?
    var backdropPath: String?
    /// TMDB genre ids (from the resolved detail), used to build genre shelves.
    var genreIDs: [Int]
    /// The concrete file this entry maps to (movies only; shows aggregate many).
    var remote: String?
    /// Full path RELATIVE TO THE REMOTE ROOT of the movie's file (source path +
    /// scanned relative path), so Play can locate it directly. nil for shows.
    var path: String?
    /// Source-relative path of the movie file — the key the scanner's override
    /// store uses. Kept alongside `path` (which is remote-root-relative for
    /// Play) so "Fix match…" pins still resolve. nil for shows.
    var overridePath: String?
    /// Per-episode files for a show entry (empty for movies). Lets the detail
    /// view's episode rows play the exact file.
    var episodeFiles: [TheaterEpisodeFile]
    /// Newest file modified date within the entry (drives "Recently Added").
    var modified: Date?
    /// The movie file's size in bytes from the scanner, when known (nil for
    /// shows — their sizes ride on each episode file). Drives the
    /// offline-download storage guard. Optional so older caches decode.
    var fileSize: Int64?
    /// File-derived metadata, probed from the video itself (moov/AVAsset over
    /// the RC stream) for entries TMDB never resolved — so Theater is fully
    /// usable with no API key. All optional ⇒ older caches/manifests decode,
    /// and they ride the `.enterspace` manifest automatically.
    var duration: Double? = nil
    var width: Int? = nil
    var height: Int? = nil
    /// When the user pinned this entry's match with Fix Match. Pulls from
    /// other devices compare it so the newest correction wins everywhere: the
    /// file's own modified date doesn't change when only its match does, so
    /// the usual newer-file-wins merge kept every peer on its old match.
    /// Optional ⇒ older caches/manifests decode unchanged.
    var matchPinnedAt: Date? = nil

    /// "1h 43m" from the probed duration (nil when unknown).
    var fileDurationText: String? {
        guard let duration, duration > 0 else { return nil }
        let minutes = Int((duration / 60).rounded())
        let h = minutes / 60, m = minutes % 60
        return h > 0 ? "\(h)h \(m)m" : "\(m)m"
    }
    /// "1920 × 1080" from the probed dimensions (nil when unknown).
    var fileResolutionText: String? {
        guard let width, let height, width > 0, height > 0 else { return nil }
        return "\(width) × \(height)"
    }

    /// The containing folder (relative to remote root) for a movie Play target.
    var movieFolderPath: String? {
        guard let path else { return nil }
        return (path as NSString).deletingLastPathComponent
    }
    /// The movie's file name for the gallery slideshow start.
    var movieFileName: String? {
        guard let path else { return nil }
        return (path as NSString).lastPathComponent
    }
}

// MARK: - Library view-model

@MainActor
final class TheaterLibrary: ObservableObject {

    // Persisted state
    @Published private(set) var sources: [TheaterSource] = []

    // Shelves & content
    @Published private(set) var shelves: [TheaterShelf] = []
    @Published private(set) var featured: TheaterEntry?

    // Scan progress
    enum Phase: Equatable {
        case idle
        case scanning(source: String)
        case resolving(done: Int, total: Int)
        case failed(String)
    }
    @Published private(set) var phase: Phase = .idle
    @Published private(set) var hasScannedOnce = false

    /// Fine-grained progress for the floating bottom bar. `fraction` is nil
    /// when we can't yet estimate (still walking folders); `message` is the
    /// human-readable status. Drives the non-blocking overlay while the
    /// shelves render live.
    struct ScanProgress: Equatable {
        var isActive: Bool
        var fraction: Double?
        var message: String
        var isError: Bool
    }
    @Published private(set) var scanProgress = ScanProgress(
        isActive: false, fraction: nil, message: "", isError: false)

    #if os(tvOS)
    /// The first folder the latest scan could not list, or nil. The TV shows
    /// this instead of calling the library empty.
    @Published private(set) var scanFailure: TVScanFailure?
    #endif

    // Shared services (exposed for the UI's artwork loads + search sheet).
    let tmdbClient: TMDBClient
    let artworkCache: ArtworkCache
    let transport: TMDBTransport
    let overrides: MatchOverrideStore

    private let listing: TheaterSourceListing
    private static let sourcesDefaultsKey = "theaterSources"
    /// App-group key for the resolved-library cache (shelves + featured), so a
    /// restart shows the saved library instantly with no scan / TMDB re-hit.
    private static let libraryCacheDefaultsKey = "theaterLibraryCacheV1"

    /// Watch-state store — drives the Continue Watching shelf + resume. Shared
    /// with `TheaterPlayerView` so positions saved during playback reflect here.
    let watchStore: TheaterWatchStore
    /// App-group defaults the source list and library snapshot persist to.
    private let defaults: UserDefaults?
    /// Unit tests only: never build the `.enterspace/theater/` remote cache
    /// (no rclone, no keychain-derived mirror key).
    private let remoteCacheDisabled: Bool
    private var watchObserver: AnyCancellable?
    /// Offline stored-set observer — rebuilds shelves when downloads land or
    /// are removed so the "Downloaded" shelf tracks the store live.
    private var offlineObserver: AnyCancellable?
    private var offlinePendingObserver: AnyCancellable?
    /// iCloud KVS external-change subscription — adopts a newer roamed
    /// source list published by another device (Mac/iPhone/Apple TV) live,
    /// and re-pulls when a peer POKES after publishing a slice (mid-scan
    /// heartbeats included) so shelves grow while the peer is still scanning.
    private var roamingObserver: AnyCancellable?
    /// A scheduled sync wrote files — rescan if it landed in a linked folder.
    /// Unlike Photos, `TheaterLibrary` is a `.shared` singleton and therefore
    /// app-lifetime, so it can observe directly with no durable-hint detour.
    /// iOS/macOS only: an Apple TV never runs a scheduled sync.
    #if !os(tvOS)
    private var syncWriteObserver: AnyCancellable?
    #endif
    /// Diff tracker over the Theater poke dict — pulls only changed sources.
    private let pokeTracker = RemoteCachePokeTracker(namespace: TheaterCacheSchema.namespace)
    /// App-activation subscription — belt-and-braces re-probe of every
    /// source's `manifest.meta` on foreground (iCloud KVS pokes can lag).
    private var foregroundObserver: AnyCancellable?
    private var lastForegroundPull = Date.distantPast
    private static let foregroundPullFloor: TimeInterval = 30
    /// Mid-resolve publish gate: fires every ~10 newly resolved entries or
    /// ~60s (whichever first, growth required) — reset per scan pass.
    private var scanPublishHeartbeat = RemoteCacheHeartbeat(itemThreshold: TheaterLibrary.heartbeatEntryThreshold)
    private static let heartbeatEntryThreshold = 10

    /// All resolved entries, keyed by id — the pool the shelves slice.
    private var resolvedEntries: [String: TheaterEntry] = [:]
    /// Genre id → name, accumulated from resolved details for genre shelves.
    private var genreNames: [Int: String] = [:]
    /// Item id → the source path it was scanned under, so we can rebuild a
    /// full remote-root-relative path for Play.
    private var sourcePathByItemID: [String: String] = [:]

    /// Snapshot of the entry pool taken when a rescan clears it, so probed
    /// file metadata (duration/dimensions) carries into the rebuilt entries.
    private var priorFileMetadata: [String: TheaterEntry] = [:]

    private var scanTask: Task<Void, Never>?
    /// Background warm-up of every TMDB payload/artwork the UI could need
    /// offline (see `startOfflinePrefetch`). Replaced per scan/pull.
    private var prefetchTask: Task<Void, Never>?
    /// Background file-metadata probe + frame-grab pass over unresolved
    /// entries (see `startFileMetadataEnrichment`). Replaced per scan/pull.
    private var enrichTask: Task<Void, Never>?
    /// Background pass that splits disc rips and multi-episode files into
    /// their episodes (see `startDiscLayout`). Replaced per scan/pull.
    private var discLayoutTask: Task<Void, Never>?
    /// Every file holding several episodes, per show entry id, from the last
    /// build. The layout pass needs all of a season's discs, split or not.
    private var splittableFilesByShow: [String: [TheaterSplittableFile]] = [:]
    /// Worked-out splits, keyed by `TheaterSplittableFile.layoutKey` (remote,
    /// path and size, so a replaced file is worked out again). Persisted.
    private var discLayouts: [String: [TheaterSegment]] = TheaterLibrary.loadDiscLayouts()
    /// Splits whose episode starts were already listened for (or came from
    /// chapter marks), by layout key. Persisted; the rest are refined by
    /// the slow second pass of `startDiscLayout`.
    private var discLayoutsRefined: Set<String> = TheaterLibrary.loadRefinedLayouts()
    /// Why a file the automatic match looked at was left unsplit, by layout
    /// key, for the Episodes in This File sheet. This launch only.
    @Published private(set) var discLayoutNotes: [String: String] = [:]
    /// True while the background pass is working out which episodes the
    /// season's discs hold (the quick pass, not the slow listening one).
    @Published private(set) var isFindingEpisodes = false
    /// Seasons already laid out this launch (split or not), so a bonus disc
    /// that fits nothing isn't read again every scan. A season that couldn't
    /// be tried (no episode list yet) isn't in here.
    private var discLayoutFailures: Set<String> = []
    /// Seasons of ordinary episode files already checked for files that run
    /// longer than one episode, by `lengthCheckSignature`. Persisted, so a
    /// season is measured once until its files change.
    private var lengthChecked: Set<String> = TheaterLibrary.loadLengthChecks()
    /// Episodes the user said a file holds, in order, keyed by layout key.
    /// They win over the automatic match. Persisted.
    private(set) var episodeChoices: [String: [Int]] = TheaterLibrary.loadEpisodeChoices()

    /// The `.enterspace/theater/` remote cache, built lazily on first use.
    /// nil when the stable mirror key can't be resolved this launch — the
    /// library then runs local-only (same policy as PhotosLibraryCoordinator).
    private var remoteCacheBuilt = false
    private var remoteCacheValue: TheaterRemoteCache?

    /// Shared instance so the resolved library survives the Theater window
    /// closing and reopening (the menu-bar app stays running). Without this,
    /// each window open created a fresh library → hasScannedOnce reset → a
    /// full re-scan + TMDB re-resolve every time.
    static let shared = TheaterLibrary()

    init(
        listing: TheaterSourceListing = RcloneTheaterListing(),
        transport: TMDBTransport = TheaterCachingTMDBTransport(),
        overrides: MatchOverrideStore = AppGroupMatchOverrideStore(),
        tmdbClient: TMDBClient? = nil,
        artworkCache: ArtworkCache? = nil,
        defaults: UserDefaults? = TheaterDefaults.group,
        watchStore: TheaterWatchStore? = nil,
        remoteCacheDisabled: Bool = false
    ) {
        self.listing = listing
        self.transport = transport
        self.overrides = overrides
        self.tmdbClient = tmdbClient ?? TMDBClient(transport: transport)
        self.artworkCache = artworkCache ?? ArtworkCache()
        self.defaults = defaults
        self.watchStore = watchStore ?? TheaterWatchStore.shared
        self.remoteCacheDisabled = remoteCacheDisabled
        // Screenshot automation: a fixed, PD-art demo library — no sources
        // roaming, no scans, no TMDB, no observers.
        if EnterSpaceScreenshotMode.isActive {
            installScreenshotDemoLibrary()
            return
        }
        loadSources()
        // Roam the source list: adopt a NEWER list another device published
        // to iCloud KVS (whole-list LWW, deletes propagate), or bootstrap-
        // publish a local list that pre-dates roaming so peers — the Apple
        // TV especially — learn the folders without the user re-linking.
        adoptRoamedSourcesIfNewer()
        MediaSourceRoaming.bootstrapPublishIfUnpublished(
            sources.map { .init(remote: $0.remote, path: $0.path) }, domain: .theater)
        // Roam the TMDB key too — without it a standalone Apple TV could
        // never scan/resolve its adopted sources.
        MediaSourceRoaming.syncTMDBKey()
        // Restore the resolved library from disk so opening Theater after an
        // app restart shows the saved shelves instantly — no scan, no TMDB.
        loadPersistedLibrary()
        // Live adoption: when another device publishes a newer source list
        // (or the TMDB key lands), re-adopt, pull the remote caches, and —
        // if nothing resolved yet — kick a scan so a standalone Apple TV
        // fills its shelves without a relaunch. Pokes (a peer just published
        // a slice, possibly a mid-scan partial) re-pull just the changed
        // sources so shelves grow live during the peer's scan.
        roamingObserver = NotificationCenter.default
            .publisher(for: NSUbiquitousKeyValueStore.didChangeExternallyNotification)
            .receive(on: RunLoop.main)
            .sink { [weak self] notification in
                guard let self else { return }
                let hadKey = TheaterConfiguration.tmdbAPIKey != nil
                MediaSourceRoaming.syncTMDBKey()
                // A TMDB key that just roamed in upgrades the file-based
                // library in place — kick the resolve pass (no file rescan
                // needed beyond the normal scan flow).
                if !hadKey { self.tmdbKeyDidChange() }
                let poked = RemoteCachePoke.changedNamespaces(in: notification)
                    .contains(TheaterCacheSchema.namespace)
                let adopted = MediaSourceRoaming.changedDomains(in: notification).contains(.theater)
                    && self.adoptRoamedSourcesIfNewer()
                guard poked || adopted else { return }
                Task(priority: .utility) { [weak self] in
                    guard let self else { return }
                    // A newer source LIST pulls everything; a bare poke pulls
                    // just the sources whose published generation moved.
                    let only = adopted ? nil : self.pokeTracker.changedSourceKeys()
                    await self.pullRemoteCaches(only: only)
                    if adopted, self.resolvedEntries.isEmpty, !self.sources.isEmpty,
                       !self.isBusy {
                        // No TMDB key required — the scan builds file-based
                        // entries and upgrades them once a key roams in.
                        self.scanAll()
                    }
                }
            }
        // Belt-and-braces: on every app foreground/activation re-probe each
        // source's `manifest.meta` (tiny; generation-gated) — iCloud KVS
        // pokes are best-effort and can lag or drop.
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
                Task(priority: .utility) { [weak self] in
                    await self?.pullRemoteCaches()
                }
            }
        // Scheduled syncs are an iOS/macOS concept — `ScheduledSyncManager` and
        // the notification it posts aren't in the TV target, and an Apple TV
        // never runs one. tvOS refreshes via the cooldown + peer pulls instead.
        #if !os(tvOS)
        syncWriteObserver = NotificationCenter.default
            .publisher(for: .scheduledSyncDidWriteFiles)
            // Syncs complete in bursts; one scan per burst, not one per sync.
            .debounce(for: .seconds(2), scheduler: RunLoop.main)
            .sink { [weak self] note in
                guard let self, !self.isBusy else { return }
                let remote = note.userInfo?["remote"] as? String
                guard let path = note.userInfo?["path"] as? String else { return }
                let touchesLibrary = self.sources.contains {
                    PhotosPathMatch.overlaps(
                        writeRemote: remote, writePath: path,
                        sourceRemote: $0.remote, sourcePath: $0.path
                    )
                }
                // Theater scans all sources as one pass, so any hit rescans the
                // library — but only when the write actually landed in it.
                guard touchesLibrary else { return }
                self.scanAll()
            }
        #endif
        // Rebuild shelves whenever watch state changes so Continue Watching
        // updates live (a new resume point, a finished item dropping off).
        watchObserver = self.watchStore.objectWillChange
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.rebuildShelves() }
        // Rebuild shelves when the offline stored-set changes (a download
        // finished, a copy was removed) so the Downloaded shelf stays live.
        // De-duplicated so per-item progress ticks don't thrash the shelves.
        offlineObserver = TheaterOfflineMedia.manager.$storedIDs
            .removeDuplicates()
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.rebuildShelves() }
        // …and when the PENDING set changes, so a title joins the Downloaded
        // shelf on the tap that queued it and stays there once it is stopped.
        // `pendingIDs` is membership only — progress ticks live on `statuses`
        // and never reach here, so this cannot thrash the shelves.
        offlinePendingObserver = TheaterOfflineMedia.manager.$pendingIDs
            .removeDuplicates()
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.rebuildShelves() }
        // Prime the stored-set so the Downloaded shelf appears on first build.
        Task { await TheaterOfflineMedia.manager.ensureLoaded() }
        // Merge any `.enterspace/theater/` slices peer devices published —
        // this is how an Apple TV fills its shelves from a Mac's scan with
        // no local scan and no TMDB key. Low priority; graceful no-op when
        // nothing was ever published.
        Task(priority: .utility) { [weak self] in
            await self?.pullRemoteCaches()
        }
    }

    // MARK: - Sources

    private func loadSources() {
        guard let data = defaults?.data(forKey: Self.sourcesDefaultsKey),
              let decoded = try? JSONDecoder().decode([TheaterSource].self, from: data) else {
            sources = []
            return
        }
        sources = decoded
    }

    private func persistSources() {
        if let data = try? JSONEncoder().encode(sources) {
            defaults?.set(data, forKey: Self.sourcesDefaultsKey)
        }
    }

    func addSource(remote: String, path: String) {
        let source = TheaterSource(remote: remote, path: path)
        guard !sources.contains(where: { $0.id == source.id }) else { return }
        sources.append(source)
        persistSources()
        #if os(tvOS)
        editRoamedSources(adding: [.init(remote: source.remote, path: source.path)])
        #else
        publishRoamedSources()
        #endif
    }

    func removeSource(_ source: TheaterSource) {
        // Unlinking a folder unlinks its mirrors too.
        MediaMirrorConfigStore.shared.removeGroup(primaryRemote: source.remote, path: source.path,
                                                  domain: .theater)
        sources.removeAll { $0.id == source.id }
        persistSources()
        #if os(tvOS)
        editRoamedSources(removing: [.init(remote: source.remote, path: source.path)])
        #else
        publishRoamedSources()
        #endif
        pruneToLinkedSources()
    }

    // MARK: - Entries belong to linked folders

    /// The linked folders as mirror roots (normalized remote + path).
    private var linkedRoots: [MediaMirrorRoot] {
        sources.map { MediaMirrorRoot(remote: $0.remote, path: $0.path) }
    }

    /// `entry` limited to files under one of `roots`, or nil when none of
    /// its files are. Entries that name no file (older caches) are kept.
    nonisolated static func restricted(_ entry: TheaterEntry, to roots: [MediaMirrorRoot]) -> TheaterEntry? {
        func linked(_ remote: String, _ path: String) -> Bool {
            let remote = MediaMirrorRoot.normalizedRemote(remote)
            return roots.contains { $0.remote == remote && $0.relativePath(of: path) != nil }
        }
        switch entry.kind {
        case .movie:
            guard let remote = entry.remote, let path = entry.path else { return entry }
            return linked(remote, path) ? entry : nil
        case .show:
            guard !entry.episodeFiles.isEmpty else { return entry }
            var kept = entry
            kept.episodeFiles = entry.episodeFiles.filter { linked($0.remote, $0.fullPath) }
            return kept.episodeFiles.isEmpty ? nil : kept
        }
    }

    #if os(tvOS)
    /// `pool` plus whatever `previous` held under `unlisted` folders: a folder
    /// that could not be listed says nothing about what it contains.
    nonisolated static func retaining(
        _ previous: [String: TheaterEntry], under unlisted: [MediaMirrorRoot],
        in pool: [String: TheaterEntry]
    ) -> [String: TheaterEntry] {
        guard !unlisted.isEmpty else { return pool }
        var next = pool
        for old in previous.values {
            guard let kept = restricted(old, to: unlisted) else { continue }
            guard var current = next[kept.id] else {
                next[kept.id] = kept
                continue
            }
            // A show spread over several folders keeps the unlisted episodes.
            let listed = Set(current.episodeFiles.map { $0.remote + "\u{1F}" + $0.fullPath })
            let missing = kept.episodeFiles.filter { !listed.contains($0.remote + "\u{1F}" + $0.fullPath) }
            guard !missing.isEmpty else { continue }
            current.episodeFiles += missing
            next[current.id] = current
        }
        return next
    }
    #endif

    /// Drop titles from folders that are no longer linked (unlinked, or
    /// merged in as another folder's mirror), then republish so peers'
    /// pulls stop bringing them back.
    private func pruneToLinkedSources() {
        let roots = linkedRoots
        var pool: [String: TheaterEntry] = [:]
        for entry in resolvedEntries.values {
            guard let kept = Self.restricted(entry, to: roots) else { continue }
            pool[kept.id] = kept
        }
        guard pool != resolvedEntries else { return }
        resolvedEntries = pool
        if let current = featured, pool[current.id] == nil { featured = nil }
        rebuildShelves()
        persistLibrary()
        publishRemoteCaches()
    }

    // MARK: - Roamed source list (iCloud KVS)

    #if os(tvOS)
    /// Change one folder in the roamed list without dropping any other, then
    /// hold the merged list here.
    private func editRoamedSources(adding: [MediaSourceRoaming.Source] = [],
                                   removing: [MediaSourceRoaming.Source] = []) {
        let local = sources.map { MediaSourceRoaming.Source(remote: $0.remote, path: $0.path) }
        MediaSourceRoaming.edit(.theater, adding: adding, removing: removing,
                                local: local) { [weak self] merged in
            self?.replaceSources(merged.map { TheaterSource(remote: $0.remote, path: $0.path) })
        }
    }
    #else
    /// Publish the source list after an intentional add/remove so every
    /// other device (Mac/iPhone/Apple TV) mirrors it.
    private func publishRoamedSources() {
        MediaSourceRoaming.publish(
            sources.map { .init(remote: $0.remote, path: $0.path) },
            domain: .theater
        )
    }
    #endif

    private func replaceSources(_ adopted: [TheaterSource]) {
        guard adopted != sources else { return }
        sources = adopted
        persistSources()
        pruneToLinkedSources()
    }

    /// Whole-list LWW adoption: when a NEWER roamed list exists, replace the
    /// local list with it (deletes propagate — no unioning) and persist.
    /// Returns true when a newer list was applied.
    @discardableResult
    private func adoptRoamedSourcesIfNewer() -> Bool {
        guard let pending = MediaSourceRoaming.listToApply(.theater, localIsEmpty: sources.isEmpty)
        else { return false }
        replaceSources(pending.sources.map { TheaterSource(remote: $0.remote, path: $0.path) })
        MediaSourceRoaming.markAdopted(pending.generation, domain: .theater)
        return true
    }

    // MARK: - Resolved-library cache

    /// On-disk snapshot of the resolved library. We persist the resolved-entry
    /// pool + genre names (not the derived shelves) so that after a restart the
    /// same `rebuildShelves()` path recomputes shelves — including the live
    /// Continue Watching shelf, which is never persisted.
    private nonisolated struct LibraryCache: Codable {
        var entries: [TheaterEntry]
        var genreNames: [Int: String]
        var featured: TheaterEntry?
        /// When the last SUCCESSFUL scan finished, gating the auto-rescan.
        /// Optional so caches written before this field decode unchanged.
        var lastScan: Date?
    }

    /// When the last completed scan finished. Global rather than per-source:
    /// `performScan` scans every source in one indivisible pass into one shared
    /// entry pool, so a per-source stamp would have nothing to gate.
    private var lastScan: Date?

    /// Encode the resolved-entry pool + genre names to the app group. Called at
    /// the end of a successful scan pass (after shelves are built).
    func persistLibrary() {
        let cache = LibraryCache(
            entries: Array(resolvedEntries.values),
            genreNames: genreNames,
            featured: featured,
            lastScan: lastScan
        )
        // Encode + write OFF the main actor: the cache is the whole resolved
        // pool and this runs after every scan/pull/fix-match (and at launch).
        // Writes are chained so an older snapshot can never land after a newer
        // one.
        let defaults = defaults
        let key = Self.libraryCacheDefaultsKey
        let previous = persistTask
        persistTask = Task.detached(priority: .utility) {
            await previous?.value
            if let data = try? JSONEncoder().encode(cache) {
                TheaterBlobStore.set(data, forKey: key, in: defaults)
            }
        }
    }

    private(set) var persistTask: Task<Void, Never>?

    /// Restore the resolved-entry pool + genre names from the app group and
    /// rebuild shelves. A corrupt/absent cache is treated as an empty start —
    /// the normal first-scan path then runs. Sets `hasScannedOnce` when a
    /// non-empty library loaded so the root view skips its auto-scan.
    private func loadPersistedLibrary() {
        guard let data = TheaterBlobStore.data(forKey: Self.libraryCacheDefaultsKey, in: defaults),
              let cache = try? JSONDecoder().decode(LibraryCache.self, from: data),
              !cache.entries.isEmpty else {
            return
        }
        var pool: [String: TheaterEntry] = [:]
        let roots = linkedRoots
        for entry in cache.entries {
            guard let kept = Self.restricted(entry, to: roots) else { continue }
            pool[kept.id] = kept
        }
        resolvedEntries = pool
        genreNames = cache.genreNames
        lastScan = cache.lastScan
        rebuildShelves()
        hasScannedOnce = !shelves.isEmpty
        // Restored entries may still be unresolved (scanned without a TMDB
        // key) — finish probing their file metadata / frame-grab posters.
        startFileMetadataEnrichment()
    }

    // MARK: - Scanning

    var isBusy: Bool {
        switch phase {
        case .scanning, .resolving: return true
        default: return false
        }
    }

    /// Why a scan can't start right now (or `.ready`). The tvOS Scan Now
    /// button routes through this so a user-initiated scan NEVER silently
    /// no-ops — every blocked gate maps to explicit UI (progress line,
    /// "add a folder" sheet).
    ///
    /// A missing TMDB key is deliberately NOT a gate: Theater scans and
    /// builds a fully usable file-based library without one (titles from
    /// filenames/.nfo, art from frame grabs). The key is an advisory
    /// enrichment — see `tmdbKeyMissing`.
    enum ScanGate: Equatable {
        case ready
        /// A scan/resolve pass is already running.
        case busy
        /// No linked source folders — nothing to scan.
        case noSources
    }

    var scanGate: ScanGate {
        if isBusy { return .busy }
        if sources.isEmpty { return .noSources }
        return .ready
    }

    /// Advisory only — never blocks scanning or browsing. UI surfaces show
    /// "Add a TMDB key for artwork & details — your library works without
    /// it" when true.
    var tmdbKeyMissing: Bool { TheaterConfiguration.tmdbAPIKey == nil }

    /// Any entry still waiting on a TMDB identity (the upgrade-in-place
    /// pool a newly added key resolves).
    var hasUnresolvedEntries: Bool {
        resolvedEntries.values.contains { $0.tmdbID == nil }
    }

    /// Call after the TMDB key is saved/changed on THIS device (or adopted
    /// from roaming): kicks the resolve pass so file-based entries upgrade
    /// in place to full TMDB metadata. No-op when nothing would benefit.
    func tmdbKeyDidChange() {
        guard TheaterConfiguration.tmdbAPIKey != nil, !sources.isEmpty else { return }
        guard hasUnresolvedEntries || !hasScannedOnce else { return }
        // forceResolve: this is precisely the case prior-match seeding must
        // NOT short-circuit — the whole point is to upgrade file-based entries
        // now that a key exists.
        if !isBusy { scanAll(forceResolve: true) }
    }

    /// Scan every linked source, resolve unmatched items against TMDB, and
    /// rebuild the shelves. Safe to call repeatedly — a running scan is
    /// cancelled and replaced.
    /// Fixed demo library for App Store screenshots: public-domain classics
    /// with real poster art (see Tools/screenshot-media/SOURCES.md), plus
    /// seeded watch positions so Continue Watching shows progress bars.
    private func installScreenshotDemoLibrary() {
        sources = [TheaterSource(remote: "Home NAS", path: "Media")]
        var stagger = 0.0
        let movies: [TheaterEntry] = EnterSpaceScreenshotMode.theaterMovies.map { m in
            stagger += 1
            return TheaterEntry(
                id: "demo-movie-\(m.slug)", kind: .movie, title: m.title, year: m.year,
                tmdbID: nil, posterPath: "demo:\(m.slug)", backdropPath: "demo:\(m.slug)",
                genreIDs: [], remote: "Home NAS", path: "Media/Movies/\(m.title).mp4",
                overridePath: nil, episodeFiles: [],
                modified: Date(timeIntervalSinceNow: -86_400 * stagger),
                fileSize: 2_400_000_000, duration: 6_300, width: 1920, height: 1080)
        }
        let shows: [TheaterEntry] = EnterSpaceScreenshotMode.theaterShows.map { s in
            stagger += 1
            let episodes = (1...8).map { (e: Int) -> TheaterEpisodeFile in
                let code = String(format: "S%02dE%02d", 1, e)
                return TheaterEpisodeFile(season: 1, episode: e, remote: "Home NAS",
                                          fullPath: "Media/TV/\(s.title)/\(code).mp4",
                                          fileSize: 900_000_000)
            }
            return TheaterEntry(
                id: "demo-show-\(s.slug)", kind: .show, title: s.title, year: s.year,
                tmdbID: nil, posterPath: "demo:\(s.slug)", backdropPath: "demo:\(s.slug)",
                genreIDs: [], remote: nil, path: nil, overridePath: nil,
                episodeFiles: episodes,
                modified: Date(timeIntervalSinceNow: -86_400 * stagger),
                fileSize: nil, duration: 1_500, width: 1280, height: 720)
        }
        let byTitle = Dictionary(uniqueKeysWithValues: (movies + shows).map { ($0.title, $0) })
        func pick(_ titles: [String]) -> [TheaterEntry] { titles.compactMap { byTitle[$0] } }

        // Continue Watching progress (drives the shelf's progress bars).
        for (title, fraction) in [("Metropolis", 0.42), ("Night of the Living Dead", 0.71), ("Charade", 0.18)] {
            guard let entry = byTitle[title] else { continue }
            let id = TheaterWatchStore.movieID(tmdbID: nil, remote: entry.remote, path: entry.path)
            watchStore.record(id: id, position: 6_300 * fraction, duration: 6_300)
        }
        if let sherlock = byTitle["Sherlock Holmes"], let ep = sherlock.episodeFiles.first(where: { $0.episode == 3 }) {
            let id = TheaterWatchStore.episodeID(tmdbID: nil, season: ep.season, episode: ep.episode,
                                                 remote: ep.remote, fullPath: ep.fullPath)
            watchStore.record(id: id, position: 1_500 * 0.55, duration: 1_500)
        }

        shelves = [
            TheaterShelf(id: "continue", title: "Continue Watching",
                         entries: pick(["Metropolis", "Sherlock Holmes", "Night of the Living Dead", "Charade"])),
            TheaterShelf(id: "suggested", title: "Suggested for You",
                         entries: pick(["His Girl Friday", "The General", "Carnival of Souls",
                                        "Dragnet", "The Phantom of the Opera", "Plan 9 from Outer Space"])),
            TheaterShelf(id: "recent", title: "Recently Added",
                         entries: Array((movies + shows)
                             .sorted { ($0.modified ?? .distantPast) > ($1.modified ?? .distantPast) }
                             .prefix(10))),
            TheaterShelf(id: "movies", title: "Movies", entries: movies),
            TheaterShelf(id: "shows", title: "TV Shows", entries: shows),
        ]
        featured = byTitle["Night of the Living Dead"]
        hasScannedOnce = true
    }

    /// Scan every linked folder.
    ///
    /// `forceResolve` re-runs the TMDB identification for EVERY item, ignoring
    /// the ids a previous scan already found. That's what you want when the
    /// resolution inputs changed (a TMDB key was just added, or the user asked
    /// for an explicit Rescan) and what you emphatically don't want otherwise —
    /// see `seedPriorMatches`.
    func scanAll(forceResolve: Bool = false) {
        scanTask?.cancel()
        scanTask = Task { [weak self] in
            await self?.performScan(forceResolve: forceResolve)
        }
    }

    /// Suspends until the scan started by the last `scanAll` has finished
    /// (immediately when none is running). Lets callers and tests wait on the
    /// scan itself rather than polling `phase`.
    func awaitScan() async {
        await scanTask?.value
    }

    /// Waits for the library cache writes queued so far. They run detached, so
    /// reading the cache straight after a scan can see the previous snapshot.
    func awaitPersistedLibrary() async {
        await persistTask?.value
    }

    /// Refresh on view appearance if the library has gone stale.
    ///
    /// Safe to call on every appearance only because a rescan is now genuinely
    /// cheap — one recursive listing plus local parse. Before the prior-match
    /// seeding landed, every scan re-searched TMDB for every item and this
    /// would have been a serious regression.
    ///
    /// Pre-checks `sources.isEmpty`: `performScan` deliberately reports "Add a
    /// folder first" rather than returning silently, which is right for a
    /// user-initiated Scan Now and wrong for an automatic one.
    func autoScanIfNeeded() {
        guard !isBusy, !sources.isEmpty else { return }
        if let lastScan, Date().timeIntervalSince(lastScan) < MediaLibraryScanPolicy.autoScanCooldown,
           hasScannedOnce {
            return
        }
        scanAll()
    }

    private func performScan(forceResolve: Bool = false) async {
        #if os(tvOS)
        scanFailure = nil
        #endif
        // NOTE: no TMDB-key gate — scanning works fully without one. Items
        // that can't resolve (no key, or TMDB unreachable) become file-based
        // entries (parsed title/year/episodes) and upgrade in place on a
        // later pass once a key exists / TMDB recovers.
        guard !sources.isEmpty else {
            // NEVER a silent return — a user-initiated Scan Now with no
            // linked folders must say so (auto-scan callers pre-check
            // `sources.isEmpty`, so they never land here).
            phase = .failed("Add a folder first.")
            scanProgress = ScanProgress(isActive: false, fraction: nil,
                                        message: "Add a folder first — Theater has no linked folders to scan.",
                                        isError: true)
            return
        }

        // The outgoing pool is snapshotted so already-probed file metadata
        // (duration/dimensions) and TMDB matches survive the rescan without
        // re-probing every file.
        //
        // `resolvedEntries` is deliberately NOT cleared here. It used to be,
        // and that emptied the shelves at scan start — so every rescan of an
        // UNCHANGED library tore the UI down and rebuilt it card by card as
        // the resolve loop republished ~40 times. Pure churn: the end state is
        // identical to the start. Mid-scan publishes now MERGE (see
        // `publishEntries`), so untouched cards never move; the final publish
        // is authoritative and drops anything genuinely gone.
        priorFileMetadata = resolvedEntries
        sourcePathByItemID = [:]
        // Per-scan memos: details are stable within a pass, but a new scan
        // should be able to pick up TMDB corrections.
        movieDetailsMemo = [:]
        tvDetailsMemo = [:]
        // Fresh heartbeat gate for the mid-resolve partial publishes.
        scanPublishHeartbeat = RemoteCacheHeartbeat(itemThreshold: Self.heartbeatEntryThreshold)

        // Mirrored folders list as ONE folder (every copy merged, each file
        // once, under the primary's coordinates) — so a mirror never shows
        // up as a second copy of every title — and .nfo reads go to the
        // fastest reachable copy.
        let scanner = TheaterScanner(listing: MirroredTheaterListing(base: listing))
        var allItems: [TheaterItem] = []
        var allShows: [TheaterShow] = []

        scanProgress = ScanProgress(isActive: true, fraction: nil,
                                    message: "Scanning your library…", isError: false)

        // Folders that could not be listed in full. What the library already
        // holds from them stays. Only tvOS adds to this.
        #if os(tvOS)
        var unlisted: [MediaMirrorRoot] = []
        var listedFolders = 0
        #else
        let unlisted: [MediaMirrorRoot] = []
        #endif

        for source in sources {
            if Task.isCancelled { return }
            phase = .scanning(source: source.displayName)
            scanProgress = ScanProgress(isActive: true, fraction: nil,
                                        message: "Scanning \(source.displayName)…", isError: false)
            do {
                #if os(tvOS)
                let unreadable = TVUnreadableCopy()
                var mirrored = MirroredTheaterListing(base: listing)
                mirrored.onUnreadableCopy = { unreadable.record($0) }
                let result = try await TheaterScanner(listing: mirrored)
                    .scan(remote: source.remote, path: source.path)
                // The listing runs on after a cancel; a replaced scan must
                // not report over its successor.
                if Task.isCancelled { return }
                if let error = unreadable.error {
                    noteScanFailure(error, folder: source.displayName)
                    unlisted.append(MediaMirrorRoot(remote: source.remote, path: source.path))
                }
                listedFolders += 1
                #else
                let result = try await scanner.scan(remote: source.remote, path: source.path)
                #endif
                for item in result.items { sourcePathByItemID[item.id] = source.path }
                allItems.append(contentsOf: result.items)
                allShows.append(contentsOf: result.shows)
            } catch {
                #if os(tvOS)
                // A replaced scan must not report over its successor.
                if Task.isCancelled { return }
                // One broken folder must not hide the others.
                noteScanFailure(error, folder: source.displayName)
                unlisted.append(MediaMirrorRoot(remote: source.remote, path: source.path))
                #else
                phase = .failed("Scan failed for \(source.displayName): \(error.localizedDescription)")
                scanProgress = ScanProgress(isActive: false, fraction: nil,
                                            message: "Scan failed for \(source.displayName)", isError: true)
                return
                #endif
            }
        }

        if Task.isCancelled { return }

        #if os(tvOS)
        // Nothing listed: leave the library, its cache and its peers alone.
        if listedFolders == 0, let scanFailure {
            showScanFailure(scanFailure)
            return
        }
        scanFailure?.othersListed = listedFolders > 0
        #endif

        // Carry forward the TMDB ids a previous scan already found, so a
        // rescan only searches genuinely NEW files.
        //
        // Without this every rescan re-searched every item: `resolve` only
        // short-circuits on `match.needsResolution == false` (i.e. tmdbID
        // != nil), and items come off the listing fresh with no id. The
        // 180-day disk cache spared the network but NOT the rate gate, which
        // sleeps before the transport — so a fully-cached 500-item library
        // still burned tens of minutes of pure gate wait on every scan.
        if !forceResolve {
            seedPriorMatches(into: &allItems, shows: &allShows)
        }

        // Resolve every item that still needs a TMDB id. Items with an
        // .nfo-declared id or a pinned override resolve without a search.
        // Without a key the TMDB search throws immediately (no network, no
        // rate-gate wait) and `try?` leaves the item file-based — so this
        // same loop is the no-key catalogue pass. A mid-scan TMDB outage
        // degrades the same way: failed items stay file-based and retry on
        // the next scan, no error spam.
        // Shelves rebuild live in a batched cadence as items resolve so the
        // user browses the already-found library while the rest streams in.
        let total = allItems.count
        var resolvedItems: [TheaterItem] = []
        resolvedItems.reserveCapacity(total)
        // How often to republish the shelves mid-resolve (every N items or on
        // the last one) — cheap enough to feel live, rare enough to stay smooth.
        let publishEvery = max(4, total / 40)
        for (index, item) in allItems.enumerated() {
            if Task.isCancelled { return }
            // Throttle the progress writes. `phase` and `scanProgress` are
            // both @Published, so setting them per item cost TWO SwiftUI
            // invalidations per title — hundreds in a burst now that resolve
            // returns instantly for seeded items. Nobody can read a counter
            // updating 500 times a second; ~20/s looks identical and leaves
            // the main actor free to scroll.
            if index % Self.progressPublishStride == 0 || index == total - 1 {
                phase = .resolving(done: index, total: total)
                scanProgress = ScanProgress(
                    isActive: true,
                    fraction: total > 0 ? Double(index) / Double(total) : nil,
                    message: tmdbKeyMissing
                        ? "Cataloguing \(index + 1) of \(total)…"
                        : "Identifying \(index + 1) of \(total)…",
                    isError: false)
            }
            var resolved = item
            if let match = try? await scanner.resolve(item: item, using: tmdbClient, overrides: overrides) {
                resolved.match = match
            }
            resolvedItems.append(resolved)
            // BREATHE. This whole type is @MainActor, and `resolve` no longer
            // suspends for a seeded item — it returns at the needsResolution
            // guard without touching the network. That's the speedup, and it's
            // also why the loop now runs straight through hundreds of titles
            // without ever letting the run loop service a scroll. The awaits
            // used to yield by accident; do it on purpose.
            await breathe()

            // Live update: rebuild entries from what's resolved so far.
            if index % publishEvery == 0 || index == total - 1 {
                await buildEntries(items: resolvedItems, shows: allShows, keeping: unlisted)
                hasScannedOnce = true
                // Heartbeat: ship the partially-resolved pool to every
                // source's `.enterspace/theater/` cache (light: manifest +
                // meta only, debounced, content-hash-gated) so peer devices'
                // shelves grow WHILE this scan runs. The full publish after
                // the loop still delivers artwork thumbs + GC.
                if scanPublishHeartbeat.shouldPublish(count: resolvedEntries.count) {
                    publishRemoteCaches(mode: .light)
                }
            }
        }

        if Task.isCancelled { return }

        // Authoritative: this pool is the whole library, so it REPLACES —
        // titles missing from it are gone from disk and must leave the shelves.
        await buildEntries(items: resolvedItems, shows: allShows, isFinal: true, keeping: unlisted)
        #if os(tvOS)
        // Replaced while publishing: the successor owns the phase and any
        // failure from here on.
        if Task.isCancelled { return }
        #endif
        phase = .idle
        hasScannedOnce = true
        // Stamp completion HERE, not inside persistLibrary() — that has four
        // callers and only this one means "a scan finished". A scan that
        // missed a folder is not finished, so the next one isn't held back.
        if unlisted.isEmpty { lastScan = Date() }
        // Snapshot the resolved library to disk so the next launch shows it
        // instantly without re-scanning the remote or re-hitting TMDB.
        persistLibrary()
        // Publish the resolved pool to every source's `.enterspace/theater/`
        // cache (debounced, generation-skipped) so paired devices —
        // especially the tvOS viewer — load it without rescanning.
        publishRemoteCaches()
        // Warm every payload/image the UI could need so Theater keeps
        // working fully offline until the next refresh (~6-month TTL).
        startOfflinePrefetch()
        // Opportunistically probe file-level metadata (duration/dimensions)
        // and pre-grab frame posters for entries TMDB didn't resolve.
        startFileMetadataEnrichment()
        // Split disc rips and multi-episode files into their episodes.
        startDiscLayout()
        scanProgress = ScanProgress(isActive: false, fraction: nil, message: "", isError: false)
        #if os(tvOS)
        if let scanFailure { showScanFailure(scanFailure) }
        #endif
    }

    #if os(tvOS)
    // MARK: - Scan failures (Apple TV)

    /// Remember the first failure for the screen and log every one, with
    /// credentials and addresses taken out.
    private func noteScanFailure(_ error: any Error, folder: String) {
        let failure = TVScanFailure(folder: folder, reason: TVScanFailure.Reason(error))
        print("❌ [Theater] folder listing failed (\(failure.reason)): "
            + TVScanFailure.sanitized(error.localizedDescription))
        if scanFailure == nil { scanFailure = failure }
    }

    private func showScanFailure(_ failure: TVScanFailure) {
        let message = failure.title + "\n" + failure.reason.advice
        phase = .failed(message)
        scanProgress = ScanProgress(isActive: false, fraction: nil, message: message, isError: true)
    }
    #endif

    // MARK: - Entry building

    /// Turn resolved items/shows into displayable entries and fetch just
    /// enough detail (genres, artwork paths) to render shelves. Detail views
    /// re-fetch the full payload on demand.
    /// How many resolved items between progress publishes. Two @Published
    /// writes per item is invisible to the user and expensive to SwiftUI.
    private static let progressPublishStride = 8

    /// Items between main-actor yields during the resolve loop.
    private static let resolveYieldStride = 16

    /// Let the run loop breathe mid-loop. @MainActor work that never suspends
    /// blocks scrolling no matter how fast it is — and "fast" is exactly what
    /// removed the incidental awaits that used to save us.
    private var resolvedSinceYield = 0
    private func breathe() async {
        resolvedSinceYield += 1
        if resolvedSinceYield >= Self.resolveYieldStride {
            resolvedSinceYield = 0
            await Task.yield()
        }
    }

    /// Stable entry id for a show, keyed by title+year. MUST match the id
    /// `buildEntries` derives, or seeding silently misses every show.
    private static func showEntryID(title: String, year: Int?) -> String {
        "show\u{1F}" + title + "\u{1F}" + (year.map(String.init) ?? "")
    }

    /// Copy TMDB ids from the previous scan's entry pool onto freshly listed
    /// items, so `resolve` short-circuits instead of re-searching.
    ///
    /// A pinned user override still wins — `resolve` checks overrides BEFORE
    /// `needsResolution`, so seeding can't cement a bad match against the
    /// user's correction. A wrong-but-unpinned match does now survive a plain
    /// rescan; the escape hatch is "Fix match…", same as it already was for
    /// pinned items. `forceResolve` (new TMDB key / explicit Rescan) bypasses
    /// this entirely so the file-based → resolved upgrade path still works.
    private func seedPriorMatches(into items: inout [TheaterItem], shows: inout [TheaterShow]) {
        guard !priorFileMetadata.isEmpty else { return }

        // Movies (and any item): TheaterEntry.id for a movie IS TheaterItem.id
        // (both are the override key), so this maps straight across.
        var seeded = 0
        for index in items.indices where items[index].match.tmdbID == nil {
            if let prior = priorFileMetadata[items[index].id], let tmdbID = prior.tmdbID {
                items[index].match.tmdbID = tmdbID
                seeded += 1
            }
        }

        // Shows are keyed by title+year, not by file id. Seed the show itself,
        // then push its id down onto the episodes so their `resolve` calls
        // short-circuit too (episodes resolve to their show's tmdb id).
        var showIDByEpisodeID: [String: Int] = [:]
        for index in shows.indices where shows[index].tmdbID == nil {
            let key = Self.showEntryID(title: shows[index].title, year: shows[index].year)
            guard let prior = priorFileMetadata[key], let tmdbID = prior.tmdbID else { continue }
            shows[index].tmdbID = tmdbID
            for epID in shows[index].episodeIDs { showIDByEpisodeID[epID] = tmdbID }
        }
        for index in items.indices where items[index].match.tmdbID == nil {
            if let tmdbID = showIDByEpisodeID[items[index].id] {
                items[index].match.tmdbID = tmdbID
                seeded += 1
            }
        }

        if seeded > 0 {
            print("🎬 Theater: reused \(seeded) prior TMDB match(es) — only new files will be identified")
        }
    }

    /// - Parameter isFinal: the authoritative end-of-scan pool (replaces),
    ///   vs a mid-resolve snapshot (merges). See `publishEntries`.
    private func buildEntries(
        items: [TheaterItem], shows: [TheaterShow], isFinal: Bool = false,
        keeping unlisted: [MediaMirrorRoot] = []
    ) async {
        var entries: [String: TheaterEntry] = [:]
        var itemsByID: [String: TheaterItem] = [:]
        for item in items { itemsByID[item.id] = item }
        // This whole type is @MainActor, so every iteration below runs on the
        // main thread. It used to yield implicitly: each entry did `await
        // tmdbClient.movieDetails(...)`, and that suspension let the UI breathe.
        // Memoizing those details removed the awaits — which made the scan much
        // faster AND froze the UI, because the loop now runs straight through
        // without ever suspending. Yield explicitly instead of relying on a
        // network call to do it for us: Theater must stay scrollable while it
        // rescans.
        var sinceYield = 0
        func breatheIfNeeded() async {
            sinceYield += 1
            if sinceYield >= 64 {
                sinceYield = 0
                await Task.yield()
            }
        }

        // Movies: one entry per movie file. Unresolved files (no TMDB id —
        // no key, or TMDB unreachable) STILL become entries: the parsed
        // title/year from the filename render the card, and the entry
        // upgrades in place (same id) once a later pass resolves it.
        for item in items where item.kind == .movie {
            var entry = TheaterEntry(
                id: item.id, kind: .movie,
                title: item.match.candidate.title,
                year: item.match.candidate.year,
                tmdbID: item.match.tmdbID,
                posterPath: nil, backdropPath: nil, genreIDs: [],
                remote: item.remote, path: fullPath(for: item),
                overridePath: item.path,
                episodeFiles: [], modified: item.modified,
                fileSize: item.size > 0 ? item.size : nil
            )
            // Light detail fetch for genres/artwork (cached by TMDB's CDN +
            // the rate gate; failures leave a placeholder-poster entry).
            // Skipped entirely when we already have these details for the same
            // tmdbID — see `carryOverResolved`.
            if !carryOverResolved(into: &entry),
               let tmdbID = entry.tmdbID,
               let details = try? await movieDetailsMemoized(tmdbID) {
                entry.title = details.title
                entry.year = details.year ?? entry.year
                entry.posterPath = details.posterPath
                entry.backdropPath = details.backdropPath
                entry.genreIDs = details.genres?.map(\.id) ?? []
                for g in details.genres ?? [] { genreNames[g.id] = g.name }
            }
            carryOverFileMetadata(into: &entry)
            entries[entry.id] = entry
            await breatheIfNeeded()
        }

        // Shows: one entry per grouped show; id keyed by show title+year.
        for show in shows {
            let showID = "show\u{1F}" + show.title + "\u{1F}" + (show.year.map(String.init) ?? "")
            // Resolve the show id: prefer a tvshow.nfo id, else borrow the
            // resolved SHOW id from any of its episodes (episodes resolve to
            // the show's tmdb id per TheaterScanner).
            // A show the user fixed with Fix Match keeps that match ahead of a
            // tvshow.nfo or any episode's guess, for episodes added later too.
            let pinnedShow = overrides.pinnedOverride(remote: Self.showOverrideRemote, path: showID)
            var tmdbID = pinnedShow?.tmdbID ?? show.tmdbID
            if tmdbID == nil {
                for epID in show.episodeIDs {
                    if let ep = itemsByID[epID], let id = ep.match.tmdbID { tmdbID = id; break }
                }
            }
            // Newest episode modified date drives "Recently Added" for shows.
            let newest = show.episodeIDs.compactMap { itemsByID[$0]?.modified }.max()
            // Map each episode file to its season/episode + concrete location so
            // the detail view can play the exact file.
            // A disc rip or multi-episode file becomes one row per episode
            // once its split is worked out (`startDiscLayout`); until then a
            // disc is one unnumbered row and "S01E01-E02" plays as its first.
            var splittable: [TheaterSplittableFile] = []
            let episodeFiles: [TheaterEpisodeFile] = show.episodeIDs.flatMap { epID -> [TheaterEpisodeFile] in
                guard let ep = itemsByID[epID] else { return [] }
                let candidate = ep.match.candidate
                let file = TheaterEpisodeFile(
                    season: candidate.season,
                    episode: candidate.episodes.first,
                    remote: ep.remote,
                    fullPath: fullPath(for: ep),
                    fileSize: ep.size > 0 ? ep.size : nil,
                    disc: candidate.disc
                )
                // Every numbered file is listed: an ordinary episode file can
                // turn out to hold several (its running time says so).
                guard candidate.disc != nil || !candidate.episodes.isEmpty else { return [file] }
                let source = TheaterSplittableFile(
                    remote: file.remote, fullPath: file.fullPath, size: ep.size,
                    season: candidate.season ?? 1, disc: candidate.disc,
                    episodes: candidate.disc == nil ? candidate.episodes : [],
                    part: candidate.disc == nil ? nil : candidate.part,
                    name: candidate.disc == nil ? nil : candidate.episodeTitle)
                splittable.append(source)
                guard let segments = discLayouts[source.layoutKey], !segments.isEmpty else { return [file] }
                return TheaterDiscLayout.files(for: file, segments: segments)
            }
            splittableFilesByShow[showID] = splittable.isEmpty ? nil : splittable
            var entry = TheaterEntry(
                id: showID, kind: .show,
                title: show.title, year: show.year, tmdbID: tmdbID,
                posterPath: nil, backdropPath: nil, genreIDs: [],
                remote: nil, path: nil, overridePath: nil,
                episodeFiles: episodeFiles, modified: newest
            )
            if !carryOverResolved(into: &entry),
               let tmdbID, let details = try? await tvDetailsMemoized(tmdbID) {
                entry.title = details.name
                entry.year = details.year ?? entry.year
                entry.posterPath = details.posterPath
                entry.backdropPath = details.backdropPath
                entry.genreIDs = details.genres?.map(\.id) ?? []
                for g in details.genres ?? [] { genreNames[g.id] = g.name }
            }
            carryOverFileMetadata(into: &entry)
            entries[entry.id] = entry
            await breatheIfNeeded()
        }

        publishEntries(entries, final: isFinal, keeping: unlisted)
    }

    /// Publish a `buildEntries` result to the UI.
    ///
    /// MID-SCAN publishes MERGE: `entries` only holds what has resolved SO FAR,
    /// so assigning it wholesale would repeatedly shrink the shelves back to a
    /// partial set and let them regrow — cards appearing, reflowing and
    /// flickering for the entire scan, even when nothing about the library
    /// changed. Merging means an untouched card is written with an identical
    /// value and never moves.
    ///
    /// The FINAL publish replaces, because by then `entries` is authoritative:
    /// anything missing from it is genuinely gone from the filesystem and must
    /// leave the shelves.
    ///
    /// Either way, an unchanged pool is not republished at all — `rebuildShelves`
    /// re-sorts and re-filters every entry, and `resolvedEntries` is @Published,
    /// so a no-op assignment still costs a full SwiftUI invalidation.
    private func publishEntries(_ entries: [String: TheaterEntry], final: Bool,
                                keeping unlisted: [MediaMirrorRoot]) {
        let fresh: [String: TheaterEntry]
        if final {
            fresh = entries
        } else {
            var merged = resolvedEntries
            merged.merge(entries) { _, new in new }
            fresh = merged
        }
        #if os(tvOS)
        let next = Self.retaining(resolvedEntries, under: unlisted, in: fresh)
        #else
        let next = fresh
        #endif
        guard next != resolvedEntries else { return }
        resolvedEntries = next
        rebuildShelves()
    }

    /// Reuse the TMDB-derived fields we already hold for this exact id+tmdbID,
    /// returning true when the caller can skip its details fetch entirely.
    ///
    /// This is the fix for a genuinely quadratic scan: `buildEntries` is
    /// re-invoked ~40 times mid-resolve for the live shelf updates, and each
    /// invocation re-fetched details for EVERY entry resolved so far — roughly
    /// O(20·N) rate-gated calls per scan, each paying the gate's pre-transport
    /// sleep even on a cache hit.
    ///
    /// Gated on a matching `tmdbID` AND a non-nil `posterPath`: an entry whose
    /// previous fetch failed (placeholder poster) must be allowed to retry, and
    /// an entry whose id changed must re-fetch against the new id.
    @discardableResult
    private func carryOverResolved(into entry: inout TheaterEntry) -> Bool {
        guard let tmdbID = entry.tmdbID,
              let prior = resolvedEntries[entry.id] ?? priorFileMetadata[entry.id],
              prior.tmdbID == tmdbID,
              prior.posterPath != nil else { return false }
        entry.title = prior.title
        entry.year = prior.year ?? entry.year
        entry.posterPath = prior.posterPath
        entry.backdropPath = prior.backdropPath
        entry.genreIDs = prior.genreIDs
        return true
    }

    /// Per-scan memo over TMDB details, so N entries sharing a tmdbID (and the
    /// repeated mid-resolve rebuilds) hit the gate once, not N times. Belt and
    /// braces behind `carryOverResolved`; cleared at the start of each scan.
    private var movieDetailsMemo: [Int: TMDBMovieDetails] = [:]
    private var tvDetailsMemo: [Int: TMDBTVDetails] = [:]

    private func movieDetailsMemoized(_ id: Int) async throws -> TMDBMovieDetails {
        if let hit = movieDetailsMemo[id] { return hit }
        let details = try await tmdbClient.movieDetails(id: id)
        movieDetailsMemo[id] = details
        return details
    }

    private func tvDetailsMemoized(_ id: Int) async throws -> TMDBTVDetails {
        if let hit = tvDetailsMemo[id] { return hit }
        let details = try await tmdbClient.tvDetails(id: id)
        tvDetailsMemo[id] = details
        return details
    }

    /// Rebuilt entries start with nil file-probed fields — preserve what the
    /// enrichment pass already learned for the same id so a rescan (or the
    /// mid-resolve live rebuilds) never drops duration/dimensions.
    private func carryOverFileMetadata(into entry: inout TheaterEntry) {
        guard let prior = resolvedEntries[entry.id] ?? priorFileMetadata[entry.id] else { return }
        if entry.duration == nil { entry.duration = prior.duration }
        if entry.width == nil { entry.width = prior.width }
        if entry.height == nil { entry.height = prior.height }
        if entry.matchPinnedAt == nil, prior.tmdbID == entry.tmdbID {
            entry.matchPinnedAt = prior.matchPinnedAt
        }
    }

    /// Override-store "remote" for show-level Fix Match pins. Contains the unit
    /// separator, which no rclone remote name can, so it never collides.
    nonisolated static let showOverrideRemote = "\u{1F}show"

    private func rebuildShelves() {
        // Watch history maps onto every entry; shelves show each movie once.
        let pool = Array(resolvedEntries.values)
        let all = Self.oneEntryPerTitle(pool)
        let movies = all.filter { $0.kind == .movie }
        let shows = all.filter { $0.kind == .show }

        var built: [TheaterShelf] = []

        // Recently Added — by newest modified date, across movies + shows.
        let recent = all
            .filter { $0.modified != nil }
            .sorted { ($0.modified ?? .distantPast) > ($1.modified ?? .distantPast) }
        if !recent.isEmpty {
            built.append(TheaterShelf(id: "recent", title: "Recently Added",
                                      entries: Array(recent.prefix(24))))
        }

        // Continue Watching — the FIRST shelf when non-empty. Built from the
        // watch store's in-progress records mapped back to entries, newest
        // first. An entry appears once even if several of its episodes are
        // mid-watch (the show entry resumes at its own in-progress episode).
        let continueEntries = inProgressEntries(from: pool)
        if !continueEntries.isEmpty {
            built.append(TheaterShelf(id: "continue", title: "Continue Watching",
                                      entries: continueEntries))
        }

        // Suggested for You — right after Continue Watching. Fully on-device:
        // scores unwatched entries against a recency-weighted genre profile of
        // the user's watch history (see `suggestedEntries`). Skipped entirely
        // until there is watch history to learn from.
        let suggested = suggestedEntries(from: all)
        if !suggested.isEmpty {
            built.append(TheaterShelf(id: "suggested", title: "Suggested for You",
                                      entries: suggested))
        }

        // Downloaded — the queue AND the library of finished copies, in one
        // place, because that is where downloads are managed from.
        //
        // An entry lands here the moment the user taps Download, not when the
        // bytes finish: anything with an unfinished ask (queued, running,
        // stopped or failed) shows above everything already stored. Within
        // each half the order is fixed — pending by when it was asked for,
        // stored alphabetically — so a card never jumps under the user's
        // finger as its neighbours finish. Rebuilt live via the stored-set
        // AND pending-set observers in init.
        let pending = all.filter { TheaterOfflineMedia.hasPendingMedia($0) }
            .sorted { TheaterOfflineMedia.summary(for: $0).sequence
                    < TheaterOfflineMedia.summary(for: $1).sequence }
        let pendingIDs = Set(pending.map(\.id))
        let stored = all
            .filter { TheaterOfflineMedia.hasStoredMedia($0) && !pendingIDs.contains($0.id) }
            .sorted(by: Self.byTitle)
        let downloaded = pending + stored
        if !downloaded.isEmpty {
            built.append(TheaterShelf(id: "downloaded", title: "Downloaded",
                                      entries: downloaded))
        }

        if !movies.isEmpty {
            built.append(TheaterShelf(id: "movies", title: "Movies",
                                      entries: movies.sorted(by: Self.byTitle)))
        }
        if !shows.isEmpty {
            built.append(TheaterShelf(id: "shows", title: "TV Shows",
                                      entries: shows.sorted(by: Self.byTitle)))
        }

        // Per-genre shelves — a genre earns a shelf once ≥3 entries carry it,
        // in descending shelf size, so the strongest categories surface first.
        // Grouped by NAME, not TMDB id: movie and TV genres have separate
        // ids, and two ids with the same name made two identical shelves.
        var byGenre: [String: (gid: Int, entries: [TheaterEntry], ids: Set<String>)] = [:]
        for entry in all {
            for gid in entry.genreIDs {
                guard let name = genreNames[gid] else { continue }
                let key = name.lowercased()
                var group = byGenre[key] ?? (gid: gid, entries: [], ids: [])
                if group.ids.insert(entry.id).inserted { group.entries.append(entry) }
                group.gid = min(group.gid, gid)
                byGenre[key] = group
            }
        }
        let genreShelves = byGenre.values
            .filter { $0.entries.count >= 3 }
            .sorted { $0.entries.count != $1.entries.count ? $0.entries.count > $1.entries.count : $0.gid < $1.gid }
        for group in genreShelves {
            guard let name = genreNames[group.gid] else { continue }
            built.append(TheaterShelf(id: "genre-\(group.gid)", title: name,
                                      entries: group.entries.sorted(by: Self.byTitle)))
        }

        shelves = built
        // Featured hero: newest backdrop-bearing entry, else first with a backdrop.
        featured = recent.first { $0.backdropPath != nil }
            ?? all.first { $0.backdropPath != nil }
    }

    /// One card per movie. The same film can sit in the library as more than
    /// one file: a 1080p and a 4K copy, a re-encode, or a mirror whose copy
    /// isn't byte-identical (so it wasn't merged as the same file). Movies
    /// group by TMDB id when resolved, else by title + year; the card kept is
    /// the one with the most metadata, then the largest file. Shows are
    /// already one entry per show.
    nonisolated static func oneEntryPerTitle(_ entries: [TheaterEntry]) -> [TheaterEntry] {
        func key(_ e: TheaterEntry) -> String? {
            guard e.kind == .movie else { return nil }
            if let id = e.tmdbID { return "tmdb:\(id)" }
            let title = normalizedTitle(e.title)
            guard !title.isEmpty else { return nil }
            return "title:\(title)|\(e.year.map(String.init) ?? "")"
        }
        func score(_ e: TheaterEntry) -> (Int, Int64, String) {
            let meta = (e.posterPath != nil ? 2 : 0) + (e.backdropPath != nil ? 1 : 0)
            // Highest score wins; the id breaks ties so the pick is stable.
            return (meta, e.fileSize ?? 0, e.id)
        }
        var best: [String: TheaterEntry] = [:]
        var result: [TheaterEntry] = []
        for entry in entries {
            guard let k = key(entry) else { result.append(entry); continue }
            if let current = best[k] {
                let a = score(entry), b = score(current)
                if (a.0, a.1) > (b.0, b.1) || ((a.0, a.1) == (b.0, b.1) && a.2 < b.2) { best[k] = entry }
            } else {
                best[k] = entry
            }
        }
        return result + best.values
    }

    private static func byTitle(_ a: TheaterEntry, _ b: TheaterEntry) -> Bool {
        a.title.localizedCaseInsensitiveCompare(b.title) == .orderedAscending
    }

    // MARK: - Continue Watching

    /// Public in-progress entries (Continue Watching order). Built from the
    /// current shelves' pool.
    var inProgress: [TheaterEntry] {
        inProgressEntries(from: Array(resolvedEntries.values))
    }

    /// Map the watch store's in-progress records back to `TheaterEntry`s,
    /// preserving newest-first order and de-duplicating shows (one card per
    /// show even with multiple mid-watch episodes).
    private func inProgressEntries(from pool: [TheaterEntry]) -> [TheaterEntry] {
        var watched: [(entry: TheaterEntry, at: Date)] = []
        // A movie is on the shelf while it is partway through.
        for record in watchStore.inProgress() where record.id.hasPrefix("movie:") {
            if let entry = entry(forWatchID: record.id, in: pool) {
                watched.append((entry, record.updatedAt))
            }
        }
        // A show stays on it between episodes too, so finished records count.
        // Indexed once: records are never removed, and this runs on every save.
        var showsByTMDB: [Int: TheaterEntry] = [:]
        var showsByFile: [String: TheaterEntry] = [:]
        for entry in pool where entry.kind == .show {
            if let id = entry.tmdbID { showsByTMDB[id] = entry }
            for file in entry.episodeFiles {
                showsByFile["\(file.remote)\u{1F}\(file.fullPath)"] = entry
            }
        }
        var shows = Set<String>()
        for record in watchStore.records.values where record.id.hasPrefix("ep:")
            && (record.finished || record.positionSeconds > TheaterWatchStore.minimumResumeSeconds) {
            let parts = record.id.dropFirst("ep:".count)
            let found: TheaterEntry?
            if parts.hasPrefix("tmdb:") {
                found = parts.dropFirst("tmdb:".count).split(separator: ":").first
                    .flatMap { Int($0) }.flatMap { showsByTMDB[$0] }
            } else if parts.hasPrefix("file:") {
                let file = parts.dropFirst("file:".count).components(separatedBy: "\u{1F}")
                found = file.count >= 2 ? showsByFile["\(file[0])\u{1F}\(file[1])"] : nil
            } else {
                found = nil
            }
            guard let entry = found, shows.insert(entry.id).inserted,
                  let point = continuePoint(in: theaterEpisodeQueue(for: entry)) else { continue }
            watched.append((entry, point.watchedAt))
        }
        watched.sort { $0.at == $1.at ? $0.entry.id < $1.entry.id : $0.at > $1.at }
        return Self.oneCardPerTitleInOrder(watched.map(\.entry))
    }

    private func continuePoint(in queue: [TheaterPlayItem]) -> TheaterContinuePoint? {
        TheaterPlayItem.continuePoint(in: queue) { watchStore.record(for: $0.watchIDs) }
    }

    /// What Continue Watching plays for an entry: the queue, the item in it and
    /// the time in that item (nil ⇒ from its start). nil when there is nothing
    /// to continue.
    func continuation(for entry: TheaterEntry)
        -> (queue: [TheaterPlayItem], startIndex: Int, startAt: Double?)? {
        let queue: [TheaterPlayItem]
        let index: Int
        switch entry.kind {
        case .movie:
            guard let item = TheaterPlayItem.movie(from: entry),
                  watchStore.resumePosition(for: item.watchIDs) != nil else { return nil }
            queue = [item]
            index = 0
        case .show:
            queue = theaterEpisodeQueue(for: entry)
            guard let point = continuePoint(in: queue) else { return nil }
            index = point.index
        }
        return (queue, index, watchStore.resumePosition(for: queue[index].watchIDs))
    }

    /// Continue Watching shows a title once. The same film or show can be in
    /// the library as more than one entry (two copies of the file, or a
    /// mirror that wasn't merged), each with its own watch record, and
    /// de-duplicating by entry id alone put the title on the shelf twice.
    /// The first entry for a title is kept, so the order (newest watched
    /// first) and the copy that was actually being watched are preserved.
    nonisolated static func oneCardPerTitleInOrder(_ entries: [TheaterEntry]) -> [TheaterEntry] {
        var seen = Set<String>()
        return entries.filter { seen.insert(continueWatchingKey($0)).inserted }
    }

    /// Identity of a title on Continue Watching: TMDB id when resolved, else
    /// normalized title + year, per kind. An untitled entry is its own title.
    nonisolated static func continueWatchingKey(_ entry: TheaterEntry) -> String {
        let kind = entry.kind == .movie ? "movie" : "show"
        if let id = entry.tmdbID { return "\(kind):tmdb:\(id)" }
        let title = normalizedTitle(entry.title)
        guard !title.isEmpty else { return "id:\(entry.id)" }
        return "\(kind):title:\(title)|\(entry.year.map(String.init) ?? "")"
    }

    /// Resolve a watch-store id to its owning entry.
    ///   * `movie:tmdb:<id>`      → movie entry with that tmdbID
    ///   * `movie:file:<r>\u1F<p>`→ movie entry with that remote+path
    ///   * `ep:tmdb:<id>:SxxEyy`  → show entry with that tmdbID
    ///   * `ep:file:<r>\u1F<p>`   → show entry that owns that episode file
    private func entry(forWatchID id: String, in pool: [TheaterEntry]) -> TheaterEntry? {
        if id.hasPrefix("movie:tmdb:") {
            let raw = id.dropFirst("movie:tmdb:".count)
            guard let tmdbID = Int(raw) else { return nil }
            return pool.first { $0.kind == .movie && $0.tmdbID == tmdbID }
        }
        if id.hasPrefix("movie:file:") {
            let payload = String(id.dropFirst("movie:file:".count))
            let parts = payload.components(separatedBy: "\u{1F}")
            guard parts.count == 2 else { return nil }
            return pool.first { $0.kind == .movie && $0.remote == parts[0] && $0.path == parts[1] }
        }
        if id.hasPrefix("ep:tmdb:") {
            // ep:tmdb:<id>:SxxEyy — take the numeric id between the prefix and ":S".
            let rest = id.dropFirst("ep:tmdb:".count)
            guard let colon = rest.firstIndex(of: ":"),
                  let tmdbID = Int(rest[rest.startIndex..<colon]) else { return nil }
            return pool.first { $0.kind == .show && $0.tmdbID == tmdbID }
        }
        if id.hasPrefix("ep:file:") {
            let payload = String(id.dropFirst("ep:file:".count))
            let parts = payload.components(separatedBy: "\u{1F}")
            // A third part ("@<seconds>") marks one episode of a shared file.
            guard parts.count == 2 || parts.count == 3 else { return nil }
            return pool.first { entry in
                entry.kind == .show && entry.episodeFiles.contains {
                    $0.remote == parts[0] && $0.fullPath == parts[1]
                }
            }
        }
        return nil
    }

    // MARK: - Suggested for You (on-device)

    /// How many entries the Suggested shelf holds at most.
    private static let suggestedShelfLimit = 20
    /// Genre-profile recency decay: a watch event's influence halves roughly
    /// every this-many days, so recently watched genres count more.
    private static let tasteHalfLifeDays: Double = 30

    /// Compute the "Suggested for You" shelf entirely on device — no network.
    ///
    /// 1. Taste profile: every watch record (in-progress or finished) maps back
    ///    to its library entry; each of that entry's genres accumulates a
    ///    weight that decays with the record's age (recent watches dominate).
    /// 2. Candidates: entries with NO watch activity at all (nothing finished,
    ///    nothing in progress — so Continue Watching items are excluded too).
    /// 3. Score: genre overlap with the profile (primary), plus a small boost
    ///    for recently-added files and a boost for same-franchise/title-prefix
    ///    matches to watched titles.
    /// 4. Top `suggestedShelfLimit` by score, ties broken by newest file.
    ///
    /// Returns [] when there's no watch history yet (nothing to learn from).
    private func suggestedEntries(from pool: [TheaterEntry]) -> [TheaterEntry] {
        let records = Array(watchStore.records.values)
        guard !records.isEmpty else { return [] }

        let now = Date()
        // Genre id → accumulated recency weight, from watched entries.
        var genreWeights: [Int: Double] = [:]
        // Entry ids with ANY watch activity (they never get suggested), and
        // the normalized titles of watched entries for franchise matching.
        var watchedEntryIDs = Set<String>()
        var watchedTitles = Set<String>()
        var sawHistory = false

        for record in records {
            guard let entry = entry(forWatchID: record.id, in: pool) else { continue }
            sawHistory = true
            watchedEntryIDs.insert(entry.id)
            watchedTitles.insert(Self.normalizedTitle(entry.title))
            let ageDays = max(0, now.timeIntervalSince(record.updatedAt)) / 86_400
            let weight = pow(0.5, ageDays / Self.tasteHalfLifeDays)
            for gid in entry.genreIDs {
                genreWeights[gid, default: 0] += weight
            }
        }
        guard sawHistory else { return [] }

        // Score every unwatched entry.
        var scored: [(entry: TheaterEntry, score: Double)] = []
        for entry in pool where !watchedEntryIDs.contains(entry.id) {
            // Genre overlap — the primary signal.
            var score = entry.genreIDs.reduce(0.0) { $0 + (genreWeights[$1] ?? 0) }

            // Small boost for files added in the last 30 days (fades linearly).
            if let modified = entry.modified {
                let ageDays = max(0, now.timeIntervalSince(modified)) / 86_400
                if ageDays <= 30 { score += 0.3 * (1 - ageDays / 30) }
            }

            // Same-franchise boost: normalized-title prefix match against any
            // watched title ("Toy Story" ↔ "Toy Story 2", "Alien" ↔ "Aliens").
            let title = Self.normalizedTitle(entry.title)
            if watchedTitles.contains(where: { Self.isFranchiseMatch(title, $0) }) {
                score += 2.0
            }

            if score > 0 { scored.append((entry, score)) }
        }

        return scored
            .sorted {
                if $0.score != $1.score { return $0.score > $1.score }
                return ($0.entry.modified ?? .distantPast) > ($1.entry.modified ?? .distantPast)
            }
            .prefix(Self.suggestedShelfLimit)
            .map(\.entry)
    }

    /// Lowercased, article-stripped, punctuation-collapsed title for franchise
    /// prefix comparison ("The Matrix Reloaded" → "matrix reloaded").
    nonisolated private static func normalizedTitle(_ title: String) -> String {
        var t = title.lowercased()
        for article in ["the ", "a ", "an "] where t.hasPrefix(article) {
            t.removeFirst(article.count)
            break
        }
        let words = t.split { !$0.isLetter && !$0.isNumber }
        return words.joined(separator: " ")
    }

    /// Two normalized titles look like the same franchise when one is a prefix
    /// of the other and the shared stem is long enough to not be noise.
    private static func isFranchiseMatch(_ a: String, _ b: String) -> Bool {
        guard !a.isEmpty, !b.isEmpty else { return false }
        guard min(a.count, b.count) >= 5 else { return false }
        return a.hasPrefix(b) || b.hasPrefix(a)
    }

    /// Best index to resume a show at within its ordered play queue: where it
    /// continues from (`TheaterPlayItem.continuePoint`), else the first
    /// not-finished episode, else 0.
    func resumeIndex(in queue: [TheaterPlayItem]) -> Int? {
        if let point = continuePoint(in: queue) { return point.index }
        // Else first episode not yet finished.
        for (idx, item) in queue.enumerated() {
            if watchStore.record(for: item.watchIDs)?.finished != true { return idx }
        }
        return 0
    }

    /// Rebuild an item's full path relative to the remote root by joining the
    /// source path it was scanned under (scanner paths are source-relative).
    /// This is what the media gallery expects.
    private func fullPath(for item: TheaterItem) -> String {
        let source = (sourcePathByItemID[item.id] ?? "")
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let rel = item.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        if source.isEmpty { return rel }
        if rel.isEmpty { return source }
        return source + "/" + rel
    }

    // MARK: - Detail

    /// Full movie detail (with credits) for a detail view.
    func movieDetails(id: Int) async throws -> TMDBMovieDetails {
        try await tmdbClient.movieDetails(id: id)
    }

    /// Full TV detail (with credits) for a detail view.
    func tvDetails(id: Int) async throws -> TMDBTVDetails {
        try await tmdbClient.tvDetails(id: id)
    }

    /// Episodes for one season (name/still/overview ride in the payload).
    func season(showID: Int, seasonNumber: Int) async throws -> TMDBSeason {
        try await tmdbClient.season(showID: showID, seasonNumber: seasonNumber)
    }

    // MARK: - Fix match

    /// Pin a user correction for a movie file and rebuild its entry against
    /// the new id. `entry` must be a movie entry (it carries remote/path).
    /// Returns the corrected entry so a detail page can adopt it directly: the
    /// shelves show one card per movie, so when the new match is a film the
    /// library already holds, the corrected entry may not be the card there.
    @discardableResult
    func applyOverride(for entry: TheaterEntry, tmdbID: Int, kind: TheaterMediaKind) async -> TheaterEntry? {
        if entry.kind == .show {
            // A show has no single file: its pin is keyed on the show's own id,
            // which the scan derives from the folder (or tvshow.nfo) title, so
            // it holds across rescans and for episodes added later. Only a TV
            // match makes sense for a folder of episodes.
            guard kind == .episode else { return nil }
            overrides.setPinnedOverride(TheaterMatchOverride(tmdbID: tmdbID, kind: .episode),
                                        remote: Self.showOverrideRemote, path: entry.id)
        } else {
            // The override store keys on the SOURCE-relative path (what the
            // scanner resolved with), not the remote-root path used for Play.
            guard let remote = entry.remote, let path = entry.overridePath ?? entry.path else { return nil }
            overrides.setPinnedOverride(
                TheaterMatchOverride(tmdbID: tmdbID, kind: kind),
                remote: remote, path: path
            )
        }
        // Re-fetch detail and replace the entry in place so the shelves update
        // without a full rescan.
        var updated = resolvedEntries[entry.id] ?? entry
        updated.tmdbID = tmdbID
        updated.matchPinnedAt = Date()
        if kind == .movie, let details = try? await tmdbClient.movieDetails(id: tmdbID) {
            updated.title = details.title
            updated.year = details.year ?? updated.year
            updated.posterPath = details.posterPath
            updated.backdropPath = details.backdropPath
            updated.genreIDs = details.genres?.map(\.id) ?? []
            for g in details.genres ?? [] { genreNames[g.id] = g.name }
        } else if kind == .episode, let details = try? await tmdbClient.tvDetails(id: tmdbID) {
            updated.title = details.name
            updated.year = details.year ?? updated.year
            updated.posterPath = details.posterPath
            updated.backdropPath = details.backdropPath
            updated.genreIDs = details.genres?.map(\.id) ?? []
            for g in details.genres ?? [] { genreNames[g.id] = g.name }
        }
        resolvedEntries[updated.id] = updated
        rebuildShelves()
        // Persist so the corrected match survives a restart without a rescan.
        persistLibrary()
        // Ship the correction to peer devices too (debounced).
        publishRemoteCaches()
        return updated
    }

    // MARK: - Remote `.enterspace/theater/` cache

    /// Build (once) the Theater remote cache. nil when the stable mirror key
    /// can't be resolved this launch — treated as "run local-only", never as
    /// an error. Toggles are re-checked per publish/pull inside the facade.
    private func remoteCache() async -> TheaterRemoteCache? {
        if remoteCacheDisabled { return nil }
        if remoteCacheBuilt { return remoteCacheValue }
        guard let key = await TheaterRemoteCache.resolveMirrorKey() else {
            // Don't latch `remoteCacheBuilt` — on a fresh Apple TV the
            // stable mirror KEK arrives via iCloud KVS moments after first
            // launch, and latching here left Theater local-only (empty!)
            // for the whole session even though peers had published slices.
            // Retried on the next pull/publish pass instead (same policy as
            // TVPhotosCoordinator.remoteCache).
            return nil
        }
        if !remoteCacheBuilt {
            remoteCacheValue = TheaterRemoteCache(
                mirrorKey: key, artworkCache: artworkCache, tmdbTransport: transport)
            remoteCacheBuilt = true
        }
        return remoteCacheValue
    }

    /// First 8 bytes of SHA256 over the deterministically-encoded entry pool
    /// — the manifest generation. Devices skip pulling/merging (and publishes
    /// skip uploading) when the pool hash is unchanged.
    private static func generation(of encodedEntries: Data) -> Int64 {
        let digest = SHA256.hash(data: encodedEntries)
        var value: UInt64 = 0
        for byte in digest.prefix(8) { value = (value << 8) | UInt64(byte) }
        return Int64(bitPattern: value)
    }

    /// Every poster (w342) + backdrop (w780) the entry pool references — the
    /// thumb set published alongside the manifest and seeded after a pull.
    private static func artworkRefs(for entries: [TheaterEntry]) -> [TheaterArtworkRef] {
        var seen = Set<TheaterArtworkRef>()
        var refs: [TheaterArtworkRef] = []
        for entry in entries {
            if let poster = entry.posterPath {
                let ref = TheaterArtworkRef(path: poster, size: .w342)
                if seen.insert(ref).inserted { refs.append(ref) }
            }
            if let backdrop = entry.backdropPath {
                let ref = TheaterArtworkRef(path: backdrop, size: .w780)
                if seen.insert(ref).inserted { refs.append(ref) }
            }
        }
        return refs
    }

    /// Snapshot the resolved pool into a publishable slice: the manifest body
    /// (entries + genre names + featured id), its generation, and the thumb
    /// refs. Built on the main actor so publish tasks never touch live state.
    private func makeRemoteSlice() -> RemoteCacheSlice? {
        let entries = Array(resolvedEntries.values).sorted { $0.id < $1.id }
        guard !entries.isEmpty else { return nil }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let encodedEntries = try? encoder.encode(entries) else { return nil }
        let generation = Self.generation(of: encodedEntries)
        let manifest = TheaterCacheManifest(
            schemaVersion: TheaterCacheSchema.version,
            generation: generation,
            publishedAt: Date(),
            entries: entries,
            genreNames: genreNames,
            featuredID: featured?.id)
        guard let body = try? encoder.encode(manifest) else { return nil }
        let thumbs = Self.artworkRefs(for: entries).map {
            RemoteCacheThumbRef(id: $0.thumbID, remote: "", path: $0.encodedSourcePath)
        }
        return RemoteCacheSlice(generation: generation, isEmpty: false,
                                body: body, thumbs: thumbs)
    }

    /// Publish the current pool to every linked source (debounced per source,
    /// skipped when the generation is unchanged, low QoS). Called after a
    /// successful scan, after a "Fix match…" correction, and — in `.light`
    /// mode — from the mid-resolve heartbeat (manifest + meta only, so
    /// peers' shelves grow without waiting for artwork uploads).
    private func publishRemoteCaches(mode: RemoteCachePublishMode = .full) {
        guard !sources.isEmpty, let slice = makeRemoteSlice() else { return }
        let targets = sources.map { (key: $0.id, remote: $0.remote, path: $0.path) }
        Task(priority: .background) { [weak self] in
            guard let self, let cache = await self.remoteCache() else { return }
            for target in targets {
                await cache.schedulePublish(sourceKey: target.key, remote: target.remote,
                                            sourcePath: target.path, slice: slice, mode: mode)
            }
        }
    }

    /// Pull + merge linked sources' published manifests. `only` restricts the
    /// pass to specific source ids (the poke path); nil pulls everything.
    /// Called from init, pokes, and foreground refresh; absent caches /
    /// unchanged generations are graceful no-ops.
    private func pullRemoteCaches(only: Set<String>? = nil) async {
        guard !sources.isEmpty else { return }
        guard let cache = await remoteCache() else { return }
        for source in sources where only?.contains(source.id) ?? true {
            await cache.pull(sourceKey: source.id, remote: source.remote,
                             sourcePath: source.path) { [weak self] body in
                guard let self else { return (0, 0) }
                return try await self.applyPulledManifest(body, source: source)
            }
        }
    }

    /// Decode + merge one pulled manifest into the resolved pool (union by
    /// entry id, newer file-modified wins, TMDB fields backfilled from the
    /// older side), then rebuild shelves, persist, and seed pulled artwork.
    private func applyPulledManifest(
        _ body: Data, source: TheaterSource
    ) async throws -> (merged: Int, generation: Int64) {
        // Decode OFF the main actor — the manifest is the whole resolved pool
        // (thousands of entries with episode lists) and this runs at launch.
        let manifest = try await Task.detached(priority: .userInitiated) {
            try JSONDecoder().decode(TheaterCacheManifest.self, from: body)
        }.value
        // A NEWER schema means a newer app published it — leave it alone.
        guard manifest.schemaVersion <= TheaterCacheSchema.version else {
            return (0, manifest.generation)
        }
        var merged = 0
        var sinceYield = 0
        let roots = linkedRoots
        for published in manifest.entries {
            // A peer publishes its WHOLE pool, which can still hold titles
            // from a folder that has since been unlinked or merged in as a
            // mirror (the second copy of every movie). Pulls only ever add,
            // so without this they'd come back after every rescan.
            guard let incoming = Self.restricted(published, to: roots) else { continue }
            let local = resolvedEntries[incoming.id]
            let resolved = Self.mergedEntry(local: local, incoming: incoming)
            // A correction made on another device becomes this device's own
            // pin, so its next rescan keeps it instead of re-guessing.
            if let pinned = resolved.matchPinnedAt,
               pinned > (local?.matchPinnedAt ?? .distantPast),
               let tmdbID = resolved.tmdbID {
                if resolved.kind == .show {
                    overrides.setPinnedOverride(TheaterMatchOverride(tmdbID: tmdbID, kind: .episode),
                                                remote: Self.showOverrideRemote, path: resolved.id)
                } else if let remote = resolved.remote,
                          let path = resolved.overridePath ?? resolved.path {
                    overrides.setPinnedOverride(TheaterMatchOverride(tmdbID: tmdbID, kind: .movie),
                                                remote: remote, path: path)
                }
            }
            if resolvedEntries[incoming.id] != resolved {
                resolvedEntries[incoming.id] = resolved
                merged += 1
            }
            // @MainActor loop over the whole pool: let input/rendering run.
            sinceYield += 1
            if sinceYield >= 256 {
                sinceYield = 0
                await Task.yield()
            }
        }
        // A peer finished listing this same remote at `publishedAt`; count it
        // as a scan for the auto-scan cooldown (forward-only, clamped to now
        // for clock skew) so opening Theater doesn't re-walk a tree a peer
        // just walked. Persisted below / here so a relaunch keeps it — the
        // pull itself no-ops next time (generation already merged).
        let peerScan = Swift.min(manifest.publishedAt, Date())
        let advancedLastScan = peerScan > (lastScan ?? .distantPast)
        if advancedLastScan { lastScan = peerScan }
        for (gid, name) in manifest.genreNames where genreNames[gid] == nil {
            genreNames[gid] = name
        }
        if merged > 0 {
            rebuildShelves()
            // Honor the publisher's featured pick only when we have none.
            if featured == nil, let fid = manifest.featuredID {
                featured = resolvedEntries[fid]
            }
            if !shelves.isEmpty { hasScannedOnce = true }
            persistLibrary()
            // Merged entries may reference payloads this device never
            // fetched — warm them (no-op without a TMDB key).
            startOfflinePrefetch()
            // Pulled entries may be unresolved (a keyless peer scanned) —
            // probe file metadata + frame-grab posters for them locally.
            startFileMetadataEnrichment()
        } else if advancedLastScan, !shelves.isEmpty {
            persistLibrary()
        }
        // Seed pulled posters/backdrops into ArtworkCache so the shelf +
        // hero render with zero TMDB traffic (tvOS's only artwork path
        // when no API key is configured).
        scheduleArtworkSeed(entries: manifest.entries, source: source)
        return (merged, manifest.generation)
    }

    /// LWW union: the side with the newer file-modified date wins wholesale;
    /// resolved TMDB id/artwork/genre/episode fields the winner lacks are
    /// backfilled from the loser so a pull never regresses a resolved entry.
    static func mergedEntry(local: TheaterEntry?, incoming: TheaterEntry) -> TheaterEntry {
        guard let local else { return incoming }
        let localWins = (local.modified ?? .distantPast) >= (incoming.modified ?? .distantPast)
        var winner = localWins ? local : incoming
        let loser = localWins ? incoming : local
        if winner.tmdbID == nil { winner.tmdbID = loser.tmdbID }
        if winner.posterPath == nil { winner.posterPath = loser.posterPath }
        if winner.backdropPath == nil { winner.backdropPath = loser.backdropPath }
        if winner.genreIDs.isEmpty { winner.genreIDs = loser.genreIDs }
        if winner.episodeFiles.isEmpty { winner.episodeFiles = loser.episodeFiles }
        winner.episodeFiles = TheaterDiscLayout.adoptingSplits(winner.episodeFiles,
                                                               from: loser.episodeFiles)
        if winner.fileSize == nil { winner.fileSize = loser.fileSize }
        if winner.duration == nil { winner.duration = loser.duration }
        if winner.width == nil { winner.width = loser.width }
        if winner.height == nil { winner.height = loser.height }
        // A newer Fix Match on the losing side carries its match across.
        if let pinned = loser.matchPinnedAt,
           pinned > (winner.matchPinnedAt ?? .distantPast) {
            winner.tmdbID = loser.tmdbID
            winner.title = loser.title
            winner.year = loser.year
            winner.posterPath = loser.posterPath
            winner.backdropPath = loser.backdropPath
            winner.genreIDs = loser.genreIDs
            winner.matchPinnedAt = pinned
        }
        return winner
    }

    /// Background download of published poster/backdrop thumbs into
    /// `ArtworkCache` (skips anything already cached).
    private func scheduleArtworkSeed(entries: [TheaterEntry], source: TheaterSource) {
        let refs = Self.artworkRefs(for: entries)
        guard !refs.isEmpty else { return }
        let remote = source.remote
        let sourcePath = source.path
        Task(priority: .background) { [weak self] in
            guard let self, let cache = await self.remoteCache() else { return }
            await cache.seedArtwork(refs, remote: remote, sourcePath: sourcePath)
        }
    }

    // MARK: - Offline prefetch (6-month TMDB cache)

    /// Opportunistically warm EVERYTHING the Theater UI can show, so one
    /// scan/refresh leaves the app fully usable offline:
    ///   * every entry's detail payload (movie/TV details + credits) into
    ///     the `TheaterCachingTMDBTransport` disk cache (~180-day TTL,
    ///     serve-stale-on-failure),
    ///   * every show's season/episode lists,
    ///   * every poster (w342) + backdrop (w780) into `ArtworkCache`,
    ///   * episode stills (w342) for the seasons the user actually has
    ///     files for, and cast profiles (top 12, matching the detail view).
    /// Sequential at background priority behind the TMDB rate gate; cache
    /// hits short-circuit so re-runs after a rescan are disk-only.
    private func startOfflinePrefetch() {
        guard TheaterConfiguration.tmdbAPIKey != nil else { return }
        prefetchTask?.cancel()
        let entries = Array(resolvedEntries.values)
        guard !entries.isEmpty else { return }
        prefetchTask = Task(priority: .background) { [tmdbClient, artworkCache, transport] in
            for entry in entries {
                if Task.isCancelled { return }
                if let poster = entry.posterPath {
                    _ = try? await artworkCache.fetch(path: poster, size: .w342,
                                                      transport: transport)
                }
                if let backdrop = entry.backdropPath {
                    _ = try? await artworkCache.fetch(path: backdrop, size: .w780,
                                                      transport: transport)
                }
                guard let tmdbID = entry.tmdbID else { continue }
                switch entry.kind {
                case .movie:
                    let details = try? await tmdbClient.movieDetails(id: tmdbID)
                    await Self.prefetchProfiles(details?.credits, cache: artworkCache,
                                                transport: transport)
                case .show:
                    guard let details = try? await tmdbClient.tvDetails(id: tmdbID) else {
                        continue
                    }
                    await Self.prefetchProfiles(details.credits, cache: artworkCache,
                                                transport: transport)
                    guard let seasonCount = details.numberOfSeasons, seasonCount > 0 else {
                        continue
                    }
                    // Every season's episode list (cheap JSON); stills only
                    // for seasons with local files (all, when none declare one).
                    let localSeasons = Set(entry.episodeFiles.compactMap(\.season))
                    for number in 1...seasonCount {
                        if Task.isCancelled { return }
                        guard let season = try? await tmdbClient.season(
                            showID: tmdbID, seasonNumber: number) else { continue }
                        guard localSeasons.isEmpty || localSeasons.contains(number) else {
                            continue
                        }
                        for episode in season.episodes ?? [] {
                            if Task.isCancelled { return }
                            if let still = episode.stillPath {
                                _ = try? await artworkCache.fetch(
                                    path: still, size: .w342, transport: transport)
                            }
                        }
                    }
                }
            }
        }
    }

    /// Warm the cast-strip profile images the detail view renders (top 12).
    private nonisolated static func prefetchProfiles(
        _ credits: TMDBCredits?, cache: ArtworkCache, transport: TMDBTransport
    ) async {
        let cast = (credits?.cast ?? [])
            .sorted { ($0.order ?? .max) < ($1.order ?? .max) }
            .prefix(12)
        for member in cast {
            if Task.isCancelled { return }
            if let profile = member.profilePath {
                _ = try? await cache.fetch(path: profile, size: .w342, transport: transport)
            }
        }
    }

    // MARK: - File-metadata enrichment (no-TMDB fallback)

    /// Opportunistic, low-priority pass over entries TMDB never resolved:
    /// probe each one's video file (over the same RC streaming transport the
    /// players use — byte-range, no full download) for duration + pixel
    /// dimensions, and pre-generate a frame-grab poster (~10% in) into the
    /// encrypted `ArtworkCache`. Failures are memoized per launch and simply
    /// leave the entry file-based — no error surfaces, retried next launch.
    private func startFileMetadataEnrichment() {
        enrichTask?.cancel()
        let candidates = resolvedEntries.values.filter { entry in
            entry.tmdbID == nil &&
            (TheaterFrameGrab.posterSource(for: entry) != nil) &&
            (entry.duration == nil || entry.kind == .show)
        }
        guard !candidates.isEmpty else { return }
        let cache = artworkCache
        enrichTask = Task(priority: .utility) { [weak self] in
            var changed = false
            for entry in candidates {
                if Task.isCancelled { return }
                // Shows only want the frame grab (an aggregate has no one
                // duration) — posterData short-circuits on a cache hit.
                guard entry.kind == .movie else {
                    _ = await TheaterFrameGrab.posterData(for: entry, cache: cache)
                    continue
                }
                guard let source = TheaterFrameGrab.posterSource(for: entry) else { continue }
                guard let probe = await TheaterFrameGrab.probe(
                    remote: source.remote, path: source.path, cache: cache) else { continue }
                guard let self else { return }
                if var current = self.resolvedEntries[entry.id], current.tmdbID == nil {
                    if current.duration == nil { current.duration = probe.duration }
                    if current.width == nil { current.width = probe.width }
                    if current.height == nil { current.height = probe.height }
                    if current != self.resolvedEntries[entry.id] {
                        self.resolvedEntries[entry.id] = current
                        changed = true
                    }
                }
            }
            guard let self, changed, !Task.isCancelled else { return }
            self.rebuildShelves()
            self.persistLibrary()
        }
    }
}

// MARK: - Frame-grab posters & file probing (no-TMDB fallback)

/// Probed file-level metadata for one video file.
struct TheaterFileProbe: Sendable {
    var duration: Double?
    var width: Int?
    var height: Int?
}

/// Frame-grab poster + file-metadata machinery for entries TMDB never
/// resolved (no API key, or TMDB unreachable). Grabs a frame ~10% into the
/// video (frame 0 is often black) over the same RC streaming transport the
/// Theater players use, stores the JPEG in the encrypted `ArtworkCache`
/// under a deterministic synthetic "/framegrab-…" path (the app-group cache
/// is shared, so one grab serves every UI surface), and reports duration +
/// dimensions. TMDB artwork always wins — grabs render only when
/// `posterPath` is nil, so entries upgrade to real posters automatically.
///
/// MainActor-bound: it touches `Rclone`/`theaterEpisodeQueue` (MainActor
/// under the tvOS target's default isolation) and keeps its in-flight /
/// failure memos as plain static vars. The heavy AVFoundation work is
/// async and runs off-thread inside the framework.
@MainActor
enum TheaterFrameGrab {

    /// One in-flight probe per file, so a shelf of cards can't stampede.
    private static var inFlight: [String: Task<TheaterFileProbe?, Never>] = [:]
    /// Files whose probe failed this launch — don't hammer broken files.
    private static var failedKeys: Set<String> = []

    #if os(tvOS)
    /// Apple TV's memory budget fits only a couple of video decodes at once.
    static let gate = TheaterGrabGate(limit: 2)

    /// An in-flight grab and how many callers still want it.
    private final class Grab {
        let task: Task<TheaterFileProbe?, Never>
        var waiters = 1
        init(_ task: Task<TheaterFileProbe?, Never>) { self.task = task }
    }
    private static var grabs: [String: Grab] = [:]

    private static func leave(_ grab: Grab, key: String) {
        grab.waiters -= 1
        guard grab.waiters == 0 else { return }
        grab.task.cancel()
        if grabs[key] === grab { grabs[key] = nil }
    }

    /// `probe` with a concurrency limit; a grab nobody waits for any more
    /// (the card scrolled away) is cancelled.
    private static func limitedProbe(
        remote: String, path: String, key: String, cache: ArtworkCache
    ) async -> TheaterFileProbe? {
        if Task.isCancelled { return nil }
        let grab: Grab
        if let existing = grabs[key] {
            existing.waiters += 1
            grab = existing
        } else {
            grab = Grab(Task(priority: .utility) { () -> TheaterFileProbe? in
                guard await gate.acquire() else { return nil }
                defer { gate.release() }
                if Task.isCancelled { return nil }
                return await generate(remote: remote, path: path, cacheKey: key, cache: cache)
            })
            grabs[key] = grab
        }
        let result = await withTaskCancellationHandler {
            await grab.task.value
        } onCancel: {
            Task { @MainActor in leave(grab, key: key) }
        }
        if grabs[key] === grab { grabs[key] = nil }
        if result == nil, !grab.task.isCancelled { failedKeys.insert(key) }
        return result
    }
    #endif

    /// Deterministic synthetic ArtworkCache path for a file's grabbed
    /// poster. Never collides with real TMDB paths (they're short CDN
    /// hashes); any device can recompute it from the entry alone.
    nonisolated static func cachePath(remote: String, path: String) -> String {
        let digest = SHA256.hash(data: Data((remote + "\u{1F}" + path).utf8))
        let hex = digest.prefix(12).map { String(format: "%02x", $0) }.joined()
        return "/framegrab-\(hex).jpg"
    }

    /// The file whose frame stands in for an entry's poster: the movie's own
    /// file, or the show's first episode in play order.
    static func posterSource(for entry: TheaterEntry) -> (remote: String, path: String)? {
        switch entry.kind {
        case .movie:
            guard let remote = entry.remote, let path = entry.path else { return nil }
            return (remote, path)
        case .show:
            guard let first = theaterEpisodeQueue(for: entry).first else { return nil }
            return (first.remote, first.fullPath)
        }
    }

    /// Cached frame-grab poster bytes for an entry, generating on first
    /// miss. nil ⇒ nothing available (no file, or generation failed) — the
    /// caller shows the monogram placeholder.
    static func posterData(for entry: TheaterEntry, cache: ArtworkCache) async -> Data? {
        guard let source = posterSource(for: entry) else { return nil }
        let key = cachePath(remote: source.remote, path: source.path)
        if let data = await cache.data(forPath: key, size: .w342) { return data }
        guard !failedKeys.contains(key) else { return nil }
        _ = await probe(remote: source.remote, path: source.path, cache: cache)
        return await cache.data(forPath: key, size: .w342)
    }

    /// Probe one file: duration + dimensions, and ensure its frame-grab
    /// poster exists in the cache. Deduplicates concurrent callers; failures
    /// are memoized per launch. Returns nil when the file couldn't be read.
    static func probe(remote: String, path: String, cache: ArtworkCache) async -> TheaterFileProbe? {
        let key = cachePath(remote: remote, path: path)
        if failedKeys.contains(key) { return nil }
        #if os(tvOS)
        return await limitedProbe(remote: remote, path: path, key: key, cache: cache)
        #else
        if let existing = inFlight[key] { return await existing.value }
        let task = Task(priority: .utility) { () -> TheaterFileProbe? in
            await generate(remote: remote, path: path, cacheKey: key, cache: cache)
        }
        inFlight[key] = task
        let result = await task.value
        inFlight[key] = nil
        if result == nil { failedKeys.insert(key) }
        return result
        #endif
    }

    // MARK: Generation

    private static func generate(
        remote: String, path: String, cacheKey: String, cache: ArtworkCache
    ) async -> TheaterFileProbe? {
        guard let asset = await makeAsset(remote: remote, path: path) else { return nil }

        var probe = TheaterFileProbe()
        if let duration = try? await asset.load(.duration),
           duration.isNumeric, duration.seconds > 0 {
            probe.duration = duration.seconds
        }
        if let track = try? await asset.loadTracks(withMediaType: .video).first,
           let size = try? await track.load(.naturalSize),
           let transform = try? await track.load(.preferredTransform) {
            let rect = CGRect(origin: .zero, size: size).applying(transform)
            let w = Int(abs(rect.width).rounded()), h = Int(abs(rect.height).rounded())
            if w > 0, h > 0 { probe.width = w; probe.height = h }
        }

        #if os(tvOS)
        if Task.isCancelled { return nil }
        #endif

        // Frame grab — skipped when a previous pass already cached one.
        if await cache.data(forPath: cacheKey, size: .w342) == nil {
            let generator = AVAssetImageGenerator(asset: asset)
            generator.appliesPreferredTrackTransform = true
            generator.maximumSize = CGSize(width: 800, height: 800)
            // ~10% in (not frame 0, which is often black/studio-card); clamp
            // to at least 1s and fall back to an early frame on failure.
            let target = probe.duration.map { min(max(1, $0 * 0.1), $0) } ?? 10
            var frame = try? await generator.image(
                at: CMTime(seconds: target, preferredTimescale: 600)).image
            if frame == nil, target > 1 {
                frame = try? await generator.image(
                    at: CMTime(seconds: 1, preferredTimescale: 600)).image
            }
            if let frame, let jpeg = jpegData(from: frame) {
                try? await cache.store(jpeg, forPath: cacheKey, size: .w342)
            }
        }

        let hasGrab = (await cache.data(forPath: cacheKey, size: .w342)) != nil
        let gotSomething = probe.duration != nil || probe.width != nil || hasGrab
        return gotSomething ? probe : nil
    }

    /// AVAsset for a Theater file: the offline encrypted copy when one is
    /// stored (free + instant), else the loopback rclone RC HTTPS URL
    /// rewritten by `makeForRCStream` (byte-range, self-signed-cert-safe) —
    /// the same construction as `TheaterPlayerModel.makeStreamAsset` /
    /// `TVTheaterPlayerModel`.
    static func makeAsset(remote: String, path: String) async -> AVURLAsset? {
        if let local = await TheaterOfflineMedia.offlineFileURL(remote: remote, path: path) {
            return AVURLAsset(url: local)
        }
        let rclone = Rclone.getInstance()
        let clean = path.hasPrefix("/") ? String(path.dropFirst()) : path
        let encodedPath = clean.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? clean
        let encodedRemote = remote.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? remote
        var components = URLComponents()
        components.scheme = "https"
        components.host = "127.0.0.1"
        components.port = Int(rclone.httpsPort)
        components.percentEncodedPath = "/%5B\(encodedRemote):%5D/\(encodedPath)"
        guard let url = components.url else { return nil }
        var options: [String: Any] = [AVURLAssetPreferPreciseDurationAndTimingKey: false]
        let password = rclone.sharedPassword
        if !password.isEmpty, let data = "\(defaultUser):\(password)".data(using: .utf8) {
            options["AVURLAssetHTTPHeaderFieldsKey"] =
                ["Authorization": "Basic \(data.base64EncodedString())"]
        }
        return AVURLAsset.makeForRCStream(url: url, options: options)
    }

    nonisolated private static func jpegData(from image: CGImage) -> Data? {
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(
            data, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
        let options = [kCGImageDestinationLossyCompressionQuality: 0.82] as CFDictionary
        CGImageDestinationAddImage(destination, image, options)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return data as Data
    }
}

#if os(tvOS)
/// A small async semaphore whose queued waiters can be cancelled.
@MainActor
final class TheaterGrabGate {
    private let limit: Int
    private(set) var active = 0
    private var waiters: [(id: UUID, continuation: CheckedContinuation<Bool, Never>)] = []

    init(limit: Int) { self.limit = limit }

    /// True once a slot is held (pair with `release`); false when cancelled.
    func acquire() async -> Bool {
        if Task.isCancelled { return false }
        if active < limit {
            active += 1
            return true
        }
        let id = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if Task.isCancelled {
                    continuation.resume(returning: false)
                } else {
                    waiters.append((id, continuation))
                }
            }
        } onCancel: {
            Task { @MainActor in self.drop(id) }
        }
    }

    func release() {
        if waiters.isEmpty {
            active -= 1
        } else {
            waiters.removeFirst().continuation.resume(returning: true)
        }
    }

    private func drop(_ id: UUID) {
        guard let index = waiters.firstIndex(where: { $0.id == id }) else { return }
        waiters.remove(at: index).continuation.resume(returning: false)
    }
}
#endif

// MARK: - Monogram placeholder (no artwork at all)

/// Last-resort poster: the title's initials on a tinted gradient — hue
/// derived deterministically from the title so every device renders the
/// same color and shelves stay visually distinguishable without any art.
/// Shared across iOS/macOS/tvOS (this file is a member of all three).
struct TheaterMonogramView: View {
    let title: String

    private var initials: String {
        let words = title.split { !$0.isLetter && !$0.isNumber }
        let letters = words.prefix(2).compactMap(\.first)
        return letters.isEmpty ? "•" : String(letters).uppercased()
    }

    /// Stable across launches/devices (unlike `hashValue`).
    private var hue: Double {
        var h: UInt64 = 5381
        for scalar in title.unicodeScalars { h = h &* 31 &+ UInt64(scalar.value) }
        return Double(h % 360) / 360
    }

    var body: some View {
        GeometryReader { geo in
            ZStack {
                LinearGradient(
                    colors: [
                        Color(hue: hue, saturation: 0.55, brightness: 0.42),
                        Color(hue: hue, saturation: 0.65, brightness: 0.18),
                    ],
                    startPoint: .topLeading, endPoint: .bottomTrailing)
                Text(initials)
                    .font(.system(size: min(geo.size.width, geo.size.height) * 0.34,
                                  weight: .semibold, design: .rounded))
                    .foregroundStyle(.white.opacity(0.85))
            }
        }
    }
}


// MARK: - Episodes inside one file

extension TheaterLibrary {

    /// Work out, in the background, the split of every file that holds
    /// several episodes and isn't split yet, then put the episodes in place.
    /// Season by season: a disc's episodes depend on the discs before it.
    /// Covers disc rips, files named for several episodes, and ordinary
    /// episode files whose running time shows they hold more than one.
    ///
    /// Two passes. The first is quick (a few small reads per file): which
    /// episodes each file holds, cut at chapter marks or where the runtimes
    /// put each start, saved season by season so the episodes show up at
    /// once and survive the app closing. The second listens for the silence
    /// between episodes, which means reading a minute or two of each file
    /// around every start, and saves file by file.
    func startDiscLayout() {
        discLayoutTask?.cancel()
        var work: [(showID: String, tmdbID: Int?, season: Int, files: [TheaterSplittableFile])] = []
        for (showID, files) in splittableFilesByShow {
            let tmdbID = resolvedEntries[showID]?.tmdbID
            for (season, seasonFiles) in Dictionary(grouping: files, by: \.season)
            where needsLayout(showID: showID, season: season, files: seasonFiles, tmdbID: tmdbID) {
                work.append((showID, tmdbID, season, seasonFiles))
            }
        }
        guard !work.isEmpty || !unrefinedFiles().isEmpty else { return }
        discLayoutTask = Task(priority: .utility) { [weak self] in
            var changed = false
            let pending = work.filter { !(self?.discLayoutFailures.contains($0.showID + "\u{1F}" + String($0.season)) ?? true) }
            defer { self?.endFindingEpisodes() }
            for (index, job) in pending.enumerated() {
                guard let self, !Task.isCancelled else { return }
                let attempt = job.showID + "\u{1F}" + String(job.season)
                let showName = self.resolvedEntries[job.showID]?.title ?? "a show"
                // Only discs and multi-episode files: the length check of
                // ordinary episode files is one quiet read, not worth a line.
                if job.files.contains(where: { !$0.isOrdinary && self.discLayouts[$0.layoutKey] == nil }) {
                    self.showFindingEpisodes(String(localized: "Finding episodes on \(showName) season \(job.season) discs…"),
                                             fraction: Double(index) / Double(max(1, pending.count)))
                }
                print("🎬 Theater discs: laying out \(showName) S\(job.season), \(job.files.count) file(s), tmdb \(job.tmdbID.map(String.init) ?? "none")")
                let result = await self.layOut(showID: job.showID, season: job.season,
                                               files: job.files, tmdbID: job.tmdbID)
                if Task.isCancelled { return }
                print("🎬 Theater discs: \(showName) S\(job.season) → \(result.segments.count) split, \(result.notes.count) unsplit\(result.notes.values.first.map { ": " + $0 } ?? "")")
                if result.attempted { self.discLayoutFailures.insert(attempt) }
                for (key, note) in result.notes { self.discLayoutNotes[key] = note }
                if result.checkedLengths {
                    self.lengthChecked.insert(Self.lengthCheckSignature(
                        showID: job.showID, season: job.season, files: job.files.filter(\.isOrdinary)))
                    Self.saveLengthChecks(self.lengthChecked)
                }
                guard !result.segments.isEmpty else { continue }
                for (key, segments) in result.segments {
                    self.discLayouts[key] = segments
                    self.discLayoutNotes[key] = nil
                    if result.settled.contains(key) {
                        self.discLayoutsRefined.insert(key)
                    } else {
                        self.discLayoutsRefined.remove(key)
                    }
                }
                // Saved season by season: a big library takes a while, and
                // what's done must survive the app closing.
                Self.saveDiscLayouts(self.discLayouts)
                Self.saveRefinedLayouts(self.discLayoutsRefined)
                self.applyDiscLayouts(toShow: job.showID)
                self.rebuildShelves()
                self.persistLibrary()
                changed = true
            }
            guard let self, !Task.isCancelled else { return }
            self.endFindingEpisodes()
            if changed { self.publishRemoteCaches() }
            await self.refineDiscLayouts()
        }
    }

    /// The disc pass's line in the scan progress area, unless a scan has it.
    private func showFindingEpisodes(_ message: String, fraction: Double) {
        isFindingEpisodes = true
        guard !isBusy else { return }
        scanProgress = ScanProgress(isActive: true, fraction: fraction, message: message, isError: false)
    }

    private func endFindingEpisodes() {
        guard isFindingEpisodes else { return }
        isFindingEpisodes = false
        if !isBusy, scanProgress.isActive, !scanProgress.isError {
            scanProgress = ScanProgress(isActive: false, fraction: nil, message: "", isError: false)
        }
    }

    /// The library's current copy of an entry (a detail page refreshes from
    /// it when the library changes underneath, e.g. a disc split finishing).
    func entry(id: String) -> TheaterEntry? {
        resolvedEntries[id]
    }

    /// What an unsplit disc row says under its name: why the automatic
    /// match left it alone, or that it is still looking.
    func discStatus(for file: TheaterEpisodeFile, inShow showID: String) -> String? {
        guard file.isUnsplitDisc else { return nil }
        if let note = layoutNote(for: file, inShow: showID) { return note }
        return isFindingEpisodes ? String(localized: "Finding the episodes on this disc…") : nil
    }

    private func needsLayout(showID: String, season: Int, files: [TheaterSplittableFile],
                             tmdbID: Int?) -> Bool {
        if files.contains(where: { !$0.isOrdinary && discLayouts[$0.layoutKey] == nil }) { return true }
        let ordinary = files.filter(\.isOrdinary)
        return tmdbID != nil && !ordinary.isEmpty
            && !lengthChecked.contains(Self.lengthCheckSignature(showID: showID, season: season, files: ordinary))
    }

    /// Changes when a season's ordinary files change (one added, replaced,
    /// removed), so that season is measured again.
    nonisolated static func lengthCheckSignature(showID: String, season: Int,
                                                 files: [TheaterSplittableFile]) -> String {
        let total = files.reduce(Int64(0)) { $0 + $1.size }
        return [showID, String(season), String(files.count), String(total)].joined(separator: "\u{1F}")
    }

    /// Put a show's files in place as their worked-out episodes: an unsplit
    /// file becomes its episodes, and a split file whose starts moved (or
    /// whose episodes changed) is replaced.
    private func applyDiscLayouts(toShow showID: String) {
        guard var entry = resolvedEntries[showID] else { return }
        var files: [TheaterEpisodeFile] = []
        var handled: Set<String> = []
        for file in entry.episodeFiles {
            let path = file.remote + "\u{1F}" + file.fullPath
            if handled.contains(path) { continue }
            guard let segments = discLayouts[TheaterSplittableFile.layoutKey(
                    remote: file.remote, fullPath: file.fullPath, size: file.fileSize ?? 0)],
                  !segments.isEmpty else {
                files.append(file)
                continue
            }
            handled.insert(path)
            var whole = file
            whole.segmentStart = nil
            whole.segmentEnd = nil
            files.append(contentsOf: TheaterDiscLayout.files(for: whole, segments: segments))
        }
        guard files != entry.episodeFiles else { return }
        entry.episodeFiles = files
        resolvedEntries[showID] = entry
    }

    // MARK: Working it out

    /// A season's episodes from TMDB: runtimes in seconds and names. An
    /// episode listed without a runtime gets the season's typical one.
    private func seasonEpisodes(tmdbID: Int?, season: Int) async -> (runtimes: [Int: Double], names: [Int: String]) {
        guard let tmdbID,
              let payload = try? await self.season(showID: tmdbID, seasonNumber: season) else { return ([:], [:]) }
        let listed = (payload.episodes ?? []).compactMap { ep -> (Int, Double?, String?)? in
            guard let number = ep.episodeNumber else { return nil }
            return (number, ep.runtime.flatMap { $0 > 0 ? Double($0 * 60) : nil }, ep.name)
        }
        let known = listed.compactMap(\.1).sorted()
        let typical = known.isEmpty ? nil : known[known.count / 2]
        var runtimes: [Int: Double] = [:]
        var names: [Int: String] = [:]
        for (number, runtime, name) in listed {
            if let value = runtime ?? typical { runtimes[number] = value }
            if let name, !name.isEmpty { names[number] = name }
        }
        return (runtimes, names)
    }

    /// Reads files' running times and chapters, each file once per pass.
    private final class FileReader {
        private var read: [String: (AVURLAsset, TheaterDiscProbe.Info)?] = [:]

        @MainActor
        func info(_ file: TheaterSplittableFile) async -> (asset: AVURLAsset, info: TheaterDiscProbe.Info)? {
            if let done = read[file.layoutKey] { return done }
            var result: (AVURLAsset, TheaterDiscProbe.Info)?
            #if DEBUG
            if let probe = TheaterLibrary.discProbeForTesting {
                if let info = await probe(file) {
                    result = (AVURLAsset(url: URL(fileURLWithPath: "/dev/null")), info)
                }
                read[file.layoutKey] = result
                return result
            }
            #endif
            if let asset = await TheaterFrameGrab.makeAsset(remote: file.remote, path: file.fullPath) {
                if let info = await TheaterDiscProbe.info(of: asset, timeout: 90) {
                    result = (asset, info)
                } else {
                    print("🎬 Theater discs: couldn't read the running time of \(file.fullPath)")
                }
            } else {
                print("🎬 Theater discs: no stream for \(file.fullPath)")
            }
            read[file.layoutKey] = result
            return result
        }
    }

    private struct LayoutResult {
        var segments: [String: [TheaterSegment]] = [:]
        /// Splits whose starts came from chapter marks: nothing to refine.
        var settled: Set<String> = []
        /// Why a file was left unsplit, by layout key.
        var notes: [String: String] = [:]
        var checkedLengths = false
        /// False when the season couldn't be tried yet (no episode list).
        var attempted = false
    }

    /// The split of one season's files: which episodes each holds, cut at
    /// chapter marks or where the runtimes put each start.
    private func layOut(showID: String, season: Int, files: [TheaterSplittableFile],
                        tmdbID: Int?) async -> LayoutResult {
        var outcome = LayoutResult()
        let (runtimes, names) = await seasonEpisodes(tmdbID: tmdbID, season: season)
        let reader = FileReader()
        var episodesByKey: [String: [Int]] = [:]
        func unsettled(_ file: TheaterSplittableFile) -> Bool {
            discLayouts[file.layoutKey] == nil && episodeChoices[file.layoutKey] == nil
        }

        // What the user said a file holds comes first.
        for file in files where discLayouts[file.layoutKey] == nil {
            if let chosen = episodeChoices[file.layoutKey], !chosen.isEmpty {
                episodesByKey[file.layoutKey] = chosen
            }
        }
        // Files named for several episodes.
        for file in files where file.disc == nil && file.episodes.count > 1 && unsettled(file) {
            episodesByKey[file.layoutKey] = file.episodes
        }
        guard !runtimes.isEmpty else {
            let why = tmdbID == nil
                ? String(localized: "Theater hasn't matched this show yet, so it doesn't know its episodes.")
                : String(localized: "TMDB has no episode list for season \(season).")
            for file in files where !file.isOrdinary && unsettled(file) { outcome.notes[file.layoutKey] = why }
            let cuts = await quickCuts(files: files, episodes: episodesByKey,
                                       runtimes: runtimes, reader: reader, into: &outcome)
            outcome.segments = cuts
            return outcome
        }
        outcome.attempted = true

        // Disc titles named after their episode ("S1_DISC1 Mr. Big").
        var named: Set<String> = []
        for file in files where file.disc != nil {
            guard let name = file.name, let number = TheaterDiscLayout.episode(named: name, in: names)
            else { continue }
            named.insert(file.layoutKey)
            if unsettled(file) { episodesByKey[file.layoutKey] = [number] }
        }
        // Discs: the season's disc files in order, matched against the
        // runtimes. Every disc counts, split already or not.
        let discFiles = files.filter { $0.disc != nil && !named.contains($0.layoutKey) }
        if discFiles.contains(where: unsettled) {
            var units: [TheaterDiscLayout.Disc] = []
            var copies: [String: String] = [:]   // duplicate rip → the copy matched
            for file in discFiles {
                guard let number = file.disc, let probed = await reader.info(file) else {
                    if unsettled(file) {
                        outcome.notes[file.layoutKey] = String(localized: "Theater couldn't read this file's running time.")
                    }
                    continue
                }
                let duration = probed.info.duration
                // The same disc ripped twice: one place in the season, and
                // both copies get its episodes.
                if number > 0, file.part == nil,
                   let twin = units.first(where: { $0.number == number && $0.part == 0
                       && abs($0.duration / duration - 1) < 0.03 }) {
                    copies[file.layoutKey] = twin.key
                    continue
                }
                units.append(.init(key: file.layoutKey, number: number, part: file.part ?? 0,
                                   duration: duration))
            }
            let episodes = runtimes.map { TheaterDiscLayout.Episode(number: $0.key, runtime: $0.value) }
            let assigned = TheaterDiscLayout.assignEpisodes(discs: units, episodes: episodes)
            for file in discFiles where unsettled(file) {
                if let found = assigned[copies[file.layoutKey] ?? file.layoutKey] {
                    episodesByKey[file.layoutKey] = found
                } else if outcome.notes[file.layoutKey] == nil,
                          let unit = units.first(where: { $0.key == (copies[file.layoutKey] ?? file.layoutKey) }) {
                    let length = Self.clock(unit.duration)
                    outcome.notes[file.layoutKey] = String(localized:
                        "Its running time (\(length)) doesn't fit a run of season \(season)'s episodes next to the other discs.")
                }
            }
        }
        // Ordinary episode files that run as long as several episodes.
        let ordinary = files.filter { $0.isOrdinary && unsettled($0) }
        if !ordinary.isEmpty,
           !lengthChecked.contains(Self.lengthCheckSignature(showID: showID, season: season,
                                                             files: files.filter(\.isOrdinary))),
           let found = await longFiles(ordinary, runtimes: runtimes, reader: reader) {
            outcome.checkedLengths = true
            episodesByKey.merge(found) { kept, _ in kept }
        }

        let cuts = await quickCuts(files: files, episodes: episodesByKey,
                                   runtimes: runtimes, reader: reader, into: &outcome)
        outcome.segments = cuts
        return outcome
    }

    /// Cut every file with known episodes at its chapter marks, or where
    /// the runtimes put each start. Files cut wholly at chapters are settled.
    private func quickCuts(files: [TheaterSplittableFile], episodes episodesByKey: [String: [Int]],
                           runtimes: [Int: Double], reader: FileReader,
                           into outcome: inout LayoutResult) async -> [String: [TheaterSegment]] {
        var result: [String: [TheaterSegment]] = [:]
        for file in files {
            guard let episodes = episodesByKey[file.layoutKey], !episodes.isEmpty else { continue }
            if Task.isCancelled { return [:] }
            guard let probed = await reader.info(file) else {
                outcome.notes[file.layoutKey] = String(localized: "Theater couldn't read this file's running time.")
                continue
            }
            let cut = Self.quickCut(episodes: episodes, info: probed.info, runtimes: runtimes)
            guard !cut.segments.isEmpty else { continue }
            result[file.layoutKey] = cut.segments
            if cut.settled { outcome.settled.insert(file.layoutKey) }
        }
        return result
    }

    /// "2 hr 55 min" / "48 min", in the user's language.
    nonisolated static func clock(_ seconds: Double) -> String {
        let formatter = DateComponentsFormatter()
        formatter.allowedUnits = seconds >= 3600 ? [.hour, .minute] : [.minute]
        formatter.unitsStyle = .abbreviated
        let rounded = (seconds / 60).rounded() * 60
        return formatter.string(from: rounded) ?? "\(Int(rounded / 60)) min"
    }

    /// Ordinary episode files that hold several episodes, and which ones.
    /// One read of the season's largest file settles most seasons: when it
    /// runs about as long as its episode, the season is ordinary. nil when
    /// that file couldn't be read (try again another launch).
    private func longFiles(_ files: [TheaterSplittableFile], runtimes: [Int: Double],
                           reader: FileReader) async -> [String: [Int]]? {
        let long = 1.5
        guard let largest = files.max(by: { $0.size < $1.size }),
              let number = largest.episodes.first, let runtime = runtimes[number],
              let probed = await reader.info(largest) else { return nil }
        guard probed.info.duration >= long * runtime else { return [:] }

        var durations: [String: Double] = [:]
        for file in files {
            if Task.isCancelled { return nil }
            if let info = await reader.info(file)?.info { durations[file.layoutKey] = info.duration }
        }
        let isLong: (TheaterSplittableFile) -> Bool = { file in
            guard let d = durations[file.layoutKey], let n = file.episodes.first,
                  let r = runtimes[n] else { return false }
            return d >= long * r
        }
        let longOnes = files.filter(isLong)
        let episodes = runtimes.map { TheaterDiscLayout.Episode(number: $0.key, runtime: $0.value) }

        if longOnes.count * 2 >= files.count {
            // Mostly long: these are discs named like episodes. Take them in
            // the order of their numbers, as discs 1, 2, 3…
            let ordered = files.filter { durations[$0.layoutKey] != nil }
                .sorted { ($0.episodes.first ?? 0, $0.fullPath) < ($1.episodes.first ?? 0, $1.fullPath) }
            let discs = ordered.enumerated().map { index, file in
                TheaterDiscLayout.Disc(key: file.layoutKey, number: index + 1,
                                       duration: durations[file.layoutKey] ?? 0)
            }
            return TheaterDiscLayout.assignEpisodes(discs: discs, episodes: episodes)
        }
        // A few long ones: each holds its own episode and the ones after it.
        var result: [String: [Int]] = [:]
        for file in longOnes {
            guard let first = file.episodes.first, let duration = durations[file.layoutKey],
                  let run = TheaterDiscLayout.episodesStarting(at: first, duration: duration,
                                                               episodes: episodes) else { continue }
            result[file.layoutKey] = run
        }
        return result
    }

    /// Where each episode in a file starts, without reading any of it: the
    /// chapter mark nearest where the runtimes put each start, else that
    /// point itself. `settled` when every start came from a chapter mark.
    nonisolated static func quickCut(episodes: [Int], info: TheaterDiscProbe.Info,
                                     runtimes: [Int: Double]) -> (segments: [TheaterSegment], settled: Bool) {
        let expected = TheaterDiscLayout.expectedBoundaries(
            duration: info.duration, runtimes: episodes.map { runtimes[$0] ?? 0 })
        let window = TheaterDiscLayout.window(duration: info.duration, episodeCount: episodes.count)
        let snapped = TheaterDiscLayout.snap(expected: expected, to: info.chapters, window: window)
        let boundaries = zip(expected, snapped).map { $1 ?? $0 }
        let segments = TheaterDiscLayout.segments(episodes: episodes, duration: info.duration,
                                                  boundaries: boundaries)
        return (segments, !snapped.contains(where: { $0 == nil }))
    }

    /// The same episodes with each start moved to the silence between the
    /// two episodes nearest it. A start with no silence near it stays put.
    nonisolated static func listened(_ segments: [TheaterSegment], asset: AVAsset) async -> [TheaterSegment]? {
        guard segments.count > 1, let last = segments.last else { return segments }
        let duration = last.end
        let window = TheaterDiscLayout.listenWindow(duration: duration, episodeCount: segments.count)
        var boundaries: [Double] = []
        for segment in segments.dropFirst() {
            let target = segment.start
            guard let silences = await TheaterDiscProbe.silences(
                in: asset, from: max(0, target - window), to: min(duration, target + window)) else {
                return nil   // couldn't read the audio: try again another time
            }
            boundaries.append(TheaterDiscLayout.pickBoundary(
                expected: target, silences: silences, window: window) ?? target)
        }
        // Out of order means a wrong pick somewhere; keep what was there.
        if zip(boundaries, boundaries.dropFirst()).contains(where: { $0 >= $1 }) { return segments }
        return TheaterDiscLayout.segments(episodes: segments.map(\.episode), duration: duration,
                                          boundaries: boundaries)
    }

    /// Splits whose starts haven't been listened for yet, with the show
    /// each belongs to.
    private func unrefinedFiles() -> [(showID: String, file: TheaterSplittableFile)] {
        var result: [(String, TheaterSplittableFile)] = []
        for (showID, files) in splittableFilesByShow {
            for file in files where !discLayoutsRefined.contains(file.layoutKey)
                && (discLayouts[file.layoutKey]?.count ?? 0) > 1 {
                result.append((showID, file))
            }
        }
        return result.sorted { ($0.0, $0.1.fullPath) < ($1.0, $1.1.fullPath) }
    }

    /// The slow pass: listen for the silence at every start of every split
    /// not refined yet, saving file by file.
    private func refineDiscLayouts() async {
        var changedShows: Set<String> = []
        for (showID, file) in unrefinedFiles() {
            if Task.isCancelled { break }
            let key = file.layoutKey
            guard let segments = discLayouts[key],
                  let asset = await TheaterFrameGrab.makeAsset(remote: file.remote, path: file.fullPath),
                  let refined = await Self.listened(segments, asset: asset) else { continue }
            if Task.isCancelled { break }
            // The split changed meanwhile (the user set it): leave it.
            guard discLayouts[key] == segments else { continue }
            discLayouts[key] = refined
            discLayoutsRefined.insert(key)
            Self.saveDiscLayouts(discLayouts)
            Self.saveRefinedLayouts(discLayoutsRefined)
            if refined != segments {
                applyDiscLayouts(toShow: showID)
                changedShows.insert(showID)
                persistLibrary()
            }
        }
        if !changedShows.isEmpty {
            rebuildShelves()
            publishRemoteCaches()
        }
    }

    #if DEBUG
    /// Tests: what reading a file's running time and chapters returns.
    static var discProbeForTesting: ((TheaterSplittableFile) async -> TheaterDiscProbe.Info?)?
    #endif

    /// Waits for the background disc layout pass (tests).
    func awaitDiscLayout() async {
        await discLayoutTask?.value
    }

    /// Why the automatic match left this file unsplit, when it looked.
    func layoutNote(for file: TheaterEpisodeFile, inShow showID: String) -> String? {
        guard let source = splittableFile(for: file, inShow: showID) else { return nil }
        return discLayoutNotes[source.layoutKey]
    }

    // MARK: Choosing by hand

    /// The scanned file behind an episode row (split or not).
    func splittableFile(for file: TheaterEpisodeFile, inShow showID: String) -> TheaterSplittableFile? {
        splittableFilesByShow[showID]?.first {
            $0.remote == file.remote && $0.fullPath == file.fullPath
        }
    }

    /// Say which episodes a file holds, in order (`nil` hands it back to the
    /// automatic match). The file is cut at once and the show's updated
    /// entry returned, for the detail page to show.
    @discardableResult
    func setEpisodes(_ episodes: [Int]?, for file: TheaterEpisodeFile,
                     inShow showID: String) async -> TheaterEntry? {
        guard let source = splittableFile(for: file, inShow: showID) else { return nil }
        let key = source.layoutKey
        if let episodes, !episodes.isEmpty {
            episodeChoices[key] = episodes
        } else {
            episodeChoices[key] = nil
        }
        Self.saveEpisodeChoices(episodeChoices)
        discLayouts[key] = nil

        discLayoutNotes[key] = nil
        discLayoutsRefined.remove(key)
        if let episodes, !episodes.isEmpty,
           let asset = await TheaterFrameGrab.makeAsset(remote: source.remote, path: source.fullPath),
           let info = await TheaterDiscProbe.info(of: asset) {
            let runtimes = await seasonEpisodes(tmdbID: resolvedEntries[showID]?.tmdbID,
                                                season: source.season).runtimes
            let cut = Self.quickCut(episodes: episodes, info: info, runtimes: runtimes)
            if !cut.segments.isEmpty {
                discLayouts[key] = cut.segments
                if cut.settled { discLayoutsRefined.insert(key) }
            }
        }
        Self.saveDiscLayouts(discLayouts)
        Self.saveRefinedLayouts(discLayoutsRefined)

        // Put the file back as one row, then split it if it now has a split.
        guard var entry = resolvedEntries[showID] else { return nil }
        var whole = file
        whole.segmentStart = nil
        whole.segmentEnd = nil
        whole.season = source.season
        whole.disc = source.disc
        whole.episode = source.disc == nil ? source.episodes.first : nil
        let index = entry.episodeFiles.firstIndex {
            $0.remote == file.remote && $0.fullPath == file.fullPath
        } ?? entry.episodeFiles.endIndex
        entry.episodeFiles.removeAll { $0.remote == file.remote && $0.fullPath == file.fullPath }
        entry.episodeFiles.insert(whole, at: min(index, entry.episodeFiles.endIndex))
        resolvedEntries[showID] = entry
        applyDiscLayouts(toShow: showID)

        if episodes == nil {
            // Automatic again: let the background pass look at its season.
            discLayoutFailures.remove(showID + "\u{1F}" + String(source.season))
            if source.isOrdinary {
                lengthChecked.remove(Self.lengthCheckSignature(
                    showID: showID, season: source.season,
                    files: (splittableFilesByShow[showID] ?? []).filter { $0.season == source.season && $0.isOrdinary }))
                Self.saveLengthChecks(lengthChecked)
            }
        }
        // Lays out the season again (automatic) or listens for the new
        // split's starts (chosen), in the background.
        startDiscLayout()
        rebuildShelves()
        persistLibrary()
        publishRemoteCaches()
        return resolvedEntries[showID]
    }

    // MARK: Storage

    // v2: the matching changed (title files, missing and unnumbered discs,
    // stretched runtimes), so splits worked out by 7.6.0 build 1214 are
    // worked out again.
    nonisolated static let discLayoutsKey = "theaterDiscLayouts.v2"
    nonisolated static let refinedLayoutsKey = "theaterDiscRefined.v2"
    nonisolated static let lengthChecksKey = "theaterLengthChecks.v1"
    nonisolated static let episodeChoicesKey = "theaterEpisodeChoices.v1"

    nonisolated static func loadDiscLayouts() -> [String: [TheaterSegment]] {
        decoded(forKey: discLayoutsKey) ?? [:]
    }

    nonisolated static func saveDiscLayouts(_ layouts: [String: [TheaterSegment]]) {
        store(layouts, forKey: discLayoutsKey)
    }

    nonisolated static func loadRefinedLayouts() -> Set<String> {
        decoded(forKey: refinedLayoutsKey) ?? []
    }

    nonisolated static func saveRefinedLayouts(_ keys: Set<String>) {
        store(keys, forKey: refinedLayoutsKey)
    }

    nonisolated static func loadLengthChecks() -> Set<String> {
        decoded(forKey: lengthChecksKey) ?? []
    }

    nonisolated static func saveLengthChecks(_ checks: Set<String>) {
        store(checks, forKey: lengthChecksKey)
    }

    nonisolated static func loadEpisodeChoices() -> [String: [Int]] {
        decoded(forKey: episodeChoicesKey) ?? [:]
    }

    nonisolated static func saveEpisodeChoices(_ choices: [String: [Int]]) {
        store(choices, forKey: episodeChoicesKey)
    }

    nonisolated private static func decoded<T: Decodable>(forKey key: String) -> T? {
        guard let data = TheaterBlobStore.data(
            forKey: key, in: TheaterDefaults.group,
            keepInDefaultsUpTo: blobDefaultsLimit(key)) else { return nil }
        return try? JSONDecoder().decode(T.self, from: data)
    }

    nonisolated private static func store<T: Encodable>(_ value: T, forKey key: String) {
        guard let data = try? JSONEncoder().encode(value) else { return }
        TheaterBlobStore.set(data, forKey: key, in: TheaterDefaults.group,
                             keepInDefaultsUpTo: blobDefaultsLimit(key))
    }

    /// tvOS: the user's own episode choices stay in defaults while small; the
    /// rest can be worked out again, so it lives in files.
    nonisolated private static func blobDefaultsLimit(_ key: String) -> Int {
        key == episodeChoicesKey ? TheaterBlobStore.smallChoiceLimit : 0
    }
}

#if os(tvOS)
// MARK: - Apple TV: why a folder could not be scanned

/// A folder a scan could not list, in words the viewer can act on.
nonisolated struct TVScanFailure: Equatable, Sendable {

    nonisolated enum Reason: Equatable, Sendable {
        case missingRemote, lockedConfig, signIn, folderNotFound, network, other

        /// Order matters: a sign-in that failed because the network did is a
        /// network problem.
        init(_ error: any Error) {
            let nsError = error as NSError
            let text = error.localizedDescription.lowercased()
            func says(_ fragments: [String]) -> Bool { fragments.contains { text.contains($0) } }

            if says(["didn't find section in config file", "no rclone configuration found"]) {
                self = .missingRemote
            } else if (nsError.domain == "DirectRcloneInterface" && nsError.code == -2)
                        || says(["couldn't decrypt", "configuration is encrypted"]) {
                self = .lockedConfig
            } else if says(["directory not found", "object not found", "no such file or directory"]) {
                self = .folderNotFound
            } else if nsError.domain == NSURLErrorDomain
                        || says(["no such host", "dial tcp", "i/o timeout", "timed out", "deadline exceeded",
                                 "connection refused", "connection reset", "network is unreachable",
                                 "no route to host", "tls handshake", "x509"]) {
                self = .network
            } else if says(["invalid_grant", "unauthorized", "access denied", "accessdenied", "forbidden",
                            "log in failed", "login failed", "log in required", "access_token",
                            "couldn't fetch token", "token expired", "empty token", "authentication",
                            "invalid credentials", "unable to authenticate"]) {
                self = .signIn
            } else {
                self = .other
            }
        }

        /// What happened and what to do about it.
        var advice: String {
            switch self {
            case .missingRemote:
                return String(localized: "This remote isn’t on this Apple TV. Choose Sync from iCloud in Settings, or add the remote again, then choose Scan Now.")
            case .lockedConfig:
                return String(localized: "The saved remotes are encrypted and their password couldn’t be read on this Apple TV. Restart Enter Space, or choose Sync from iCloud in Settings.")
            case .signIn:
                return String(localized: "The remote refused the sign-in, which may have expired. Sign in to it again in Enter Space on your iPhone or Mac, then choose Sync from iCloud in Settings.")
            case .folderNotFound:
                return String(localized: "The folder wasn’t found. It may have been moved or renamed. Choose it again in Manage Folders.")
            case .network:
                return String(localized: "The server couldn’t be reached. Check the network connection, then choose Scan Now.")
            case .other:
                return String(localized: "The remote returned an error. Check that the folder opens in Enter Space, then choose Scan Now.")
            }
        }
    }

    var folder: String
    var reason: Reason
    /// Other folders did list, so the library was updated and saved.
    var othersListed = false

    var title: String { String(localized: "Couldn’t scan \(folder).") }

    /// An rclone error with addresses, tokens and passwords removed, for the log.
    static func sanitized(_ raw: String) -> String {
        let rules: [(pattern: String, replacement: String)] = [
            (#"[A-Za-z][A-Za-z0-9+.\-]*://[^\s"'\\]+"#, "<url>"),
            (#"(?i)\b(bearer|basic)\s+[^\s"',}]+"#, "$1 <redacted>"),
            (#"(?i)([A-Za-z_\-]*(?:token|secret|password|passwd|pass|authorization|auth|api_?key|key|sig|signature|code))(\\?["']?\s*[:=]\s*\\?["']?)[^\s"'&,}\\]+"#,
             "$1$2<redacted>"),
            (#"[A-Za-z0-9_+=\-]{32,}"#, "<redacted>"),
        ]
        return rules.reduce(raw) {
            $0.replacingOccurrences(of: $1.pattern, with: $1.replacement, options: .regularExpression)
        }
    }
}

/// Holds the error of a mirror copy that could not be listed.
private nonisolated final class TVUnreadableCopy: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: (any Error)?

    var error: (any Error)? {
        lock.lock(); defer { lock.unlock() }
        return stored
    }

    func record(_ error: any Error) {
        lock.lock(); defer { lock.unlock() }
        stored = error
    }
}
#endif
