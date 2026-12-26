//
//  MusicLibrary.swift
//  Enter Space
//
//  The Music library: the chosen remote folders, the scanned index grouped
//  into Artists / Albums / Songs, scan progress, and album covers. One shared
//  instance backs the iPhone/iPad/Mac views and CarPlay, so a scan started in
//  one place shows everywhere and survives closing the Music screen.
//
//  Modeled on `TheaterLibrary`, minus everything that needs the internet:
//  all metadata comes from the files' own tags.
//

import Combine
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

@MainActor
final class MusicLibrary: ObservableObject {

    struct ScanProgress: Equatable {
        var isActive = false
        var fraction: Double?
        var message = ""
        var isError = false
    }

    @Published private(set) var sources: [MusicSource] = []
    @Published private(set) var index: MusicLibraryIndex = .empty
    @Published private(set) var scanProgress = ScanProgress()
    @Published private(set) var hasLoaded = false
    /// Bumped whenever a cover lands, so visible artwork views refresh.
    @Published private(set) var artworkGeneration = 0
    /// Playlists to show: made in the app and found as files, by name.
    @Published private(set) var playlists: [MusicPlaylist] = []
    /// Automatic playlists built from what has been played and added.
    @Published private(set) var smartPlaylists: [MusicSmartPlaylist] = []

    static let shared = MusicLibrary(roamsSources: true)

    private static let sourcesKey = "musicSources"
    private static let lastScanKey = "musicLastScan"
    /// Longest edge of a stored cover, in pixels.
    private static let artworkPixels = 600
    /// Covers larger than this are not fetched.
    private static let artworkByteLimit = 12 * 1024 * 1024

    typealias StoreProvider = @MainActor () async -> MusicIndexStore?
    typealias RemoteCacheProvider = @MainActor (MusicLibrary) async -> MusicRemoteCache?
    /// Writes a local file to `remote:remotePath`.
    typealias Uploader = @Sendable (_ local: URL, _ remote: String, _ remotePath: String) async throws -> Void

    /// How play history reaches the user's other devices: one small file per
    /// device beside the music (see MusicPlayHistory). Nil keeps it local
    /// (tests, screenshots).
    struct PlayHistoryIO: Sendable {
        /// This device's id: the name of the file it writes.
        var device: String
        /// Files in a folder of a remote, as (name, a stamp that changes when the file does).
        var list: @Sendable (_ remote: String, _ folder: String) async -> [(name: String, stamp: String)]
        var download: @Sendable (_ remote: String, _ path: String) async -> Data?
        var upload: @Sendable (_ data: Data, _ remote: String, _ path: String) async -> Bool
        #if os(tvOS)
        /// Everything in a folder, folders included. Nil when it could not be
        /// listed, which proves nothing about what is there.
        var names: @Sendable (_ remote: String, _ folder: String) async -> [String]? = { _, _ in nil }
        #endif
    }
    typealias PlayHistoryIOProvider = @MainActor () -> PlayHistoryIO?

    /// Songs in an automatic playlist.
    static let smartPlaylistLength = 50
    /// Playlist files larger than this are not read.
    private static let playlistFileByteLimit: Int64 = 4 * 1024 * 1024

    private let scanner: MusicScanner
    private let defaults: UserDefaults?
    private let storeProvider: StoreProvider
    private var store: MusicIndexStore?
    private var tracksBySource: [String: [MusicTrack]] = [:]
    private var scanTask: Task<Void, Never>?
    private var loadTask: Task<Void, Never>?
    private var artworkCache: [String: CGImage] = [:]
    private var artworkMisses: Set<String> = []
    private var artworkTasks: [String: Task<CGImage?, Never>] = [:]
    /// Cover JPEGs kept in memory only when there is no index to hold them.
    private var artworkJPEGs: [String: Data] = [:]

    private let remoteCacheProvider: RemoteCacheProvider
    private var remoteCacheValue: MusicRemoteCache?
    private var remoteCacheResolved = false
    private let uploader: Uploader
    private let now: @Sendable () -> Date
    /// Every playlist by id, tombstones included.
    fileprivate var allPlaylists: [String: MusicPlaylist] = [:]
    /// Plays by track-id digest, then by year.
    fileprivate var plays: [String: [Int: (count: Int, last: Date)]] = [:]
    fileprivate var digestByTrackID: [String: MusicTrack]?
    /// What the user's other devices counted: song, then device, then year.
    fileprivate var peerPlays: MusicPlayHistory.PeerCounts = [:]
    private let playHistoryIOProvider: PlayHistoryIOProvider
    /// Play-history files already merged, by remote path, with the stamp seen.
    private var playHistoryStamps: [String: String] = [:]
    /// What this device last published for each music folder.
    private var publishedPlayHistory: [String: Data] = [:]
    private var playHistoryPublishTask: Task<Void, Never>?
    private var lastPlayHistorySync = Date.distantPast
    /// Tests publish straight away instead of after the debounce.
    var publishesImmediately = false
    private let roamsSources: Bool
    private var roamingObserver: AnyCancellable?

    /// `roamsSources`: share the folder list with the user's other devices
    /// through iCloud. Only the shared instance does; tests pass their own
    /// defaults and stay local.
    init(scanner: MusicScanner = MusicLibrary.productionScanner(),
         defaults: UserDefaults? = UserDefaults(suiteName: ESAppGroup.id),
         storeProvider: @escaping StoreProvider = MusicLibrary.productionStore,
         remoteCacheProvider: @escaping RemoteCacheProvider = MusicLibrary.productionRemoteCache,
         uploader: @escaping Uploader = MusicLibrary.productionUploader,
         now: @escaping @Sendable () -> Date = { Date() },
         roamsSources: Bool = false,
         playHistoryIO: PlayHistoryIOProvider? = nil) {
        // Only the shared library talks to the user's storage about plays.
        let ownPlayHistory: PlayHistoryIOProvider = { roamsSources ? MusicLibrary.productionPlayHistoryIO() : nil }
        self.playHistoryIOProvider = playHistoryIO ?? ownPlayHistory
        self.scanner = scanner
        self.defaults = defaults
        self.storeProvider = storeProvider
        self.remoteCacheProvider = remoteCacheProvider
        self.uploader = uploader
        self.now = now
        self.roamsSources = roamsSources
        if roamsSources, Self.usesDemoLibrary {
            // The UI suites (and tvOS screenshots): a fixed, fictional library.
            installDemoLibrary()
            return
        }
        loadSources()
        if roamsSources {
            adoptRoamedSourcesIfNewer()
            MediaSourceRoaming.bootstrapPublishIfUnpublished(roamedSnapshot(), domain: .music)
            roamingObserver = NotificationCenter.default
                .publisher(for: NSUbiquitousKeyValueStore.didChangeExternallyNotification)
                .receive(on: RunLoop.main)
                .sink { [weak self] notification in
                    guard let self,
                          MediaSourceRoaming.changedDomains(in: notification).contains(.music),
                          self.adoptRoamedSourcesIfNewer() else { return }
                    self.scanAll()
                }
        }
        loadTask = Task { [weak self] in await self?.loadIndex() }
    }

    static func productionPlayHistoryIO() -> PlayHistoryIO? {
        guard !EnterSpaceScreenshotMode.isActive, MusicRemoteCachePreferences.enabled else { return nil }
        let base = PlayHistoryIO(
            device: DeviceIdentifier.shared.id,
            list: { remote, folder in
                await withCheckedContinuation { continuation in
                    Task { @MainActor in
                        DirectRcloneInterface.shared.listFiles(remote: remote, path: folder) { result in
                            let files = (try? result.get()) ?? []
                            continuation.resume(returning: files.filter { !$0.isDirectory }
                                .map { (name: $0.name, stamp: "\($0.size)|\($0.modTime)") })
                        }
                    }
                }
            },
            download: { remote, path in
                let local = FileManager.default.temporaryDirectory
                    .appendingPathComponent("plays-\(UUID().uuidString).json")
                defer { try? FileManager.default.removeItem(at: local) }
                do {
                    try await DirectRcloneInterface.shared.downloadFile(
                        remote: remote, remotePath: path, localPath: local.path)
                    return try Data(contentsOf: local)
                } catch {
                    return nil
                }
            },
            upload: { data, remote, path in
                let local = FileManager.default.temporaryDirectory
                    .appendingPathComponent("plays-\(UUID().uuidString).json")
                defer { try? FileManager.default.removeItem(at: local) }
                do {
                    try data.write(to: local, options: .atomic)
                    try await DirectRcloneInterface.shared.uploadFile(
                        localPath: local.path, remote: remote, remotePath: path)
                    return true
                } catch {
                    return false
                }
            })
        #if os(tvOS)
        var io = base
        io.names = { remote, folder in
            try? await RcloneRemoteIndexTransport().listEntryNames(remote: remote, remotePath: folder)
        }
        return io
        #else
        return base
        #endif
    }

    static func productionRemoteCache(_ library: MusicLibrary) async -> MusicRemoteCache? {
        guard !EnterSpaceScreenshotMode.isActive, let key = await MusicRemoteCache.resolveMirrorKey() else { return nil }
        return MusicRemoteCache(mirrorKey: key) { [weak library] albumID in
            await library?.coverJPEG(forAlbumID: albumID)
        }
    }

    nonisolated static let productionUploader: Uploader = { local, remote, remotePath in
        try await DirectRcloneInterface.shared.uploadFile(localPath: local.path, remote: remote, remotePath: remotePath)
    }

    nonisolated static func productionScanner() -> MusicScanner {
        MusicScanner(listing: RcloneTheaterListing(), byteSource: { remote, path, size in
            MusicByteSource(size: size) { offset, length in
                try await DirectRcloneInterface.shared.readRange(
                    remote: remote, path: path, offset: offset, length: Int64(length))
            }
        })
    }

    static func productionStore() async -> MusicIndexStore? {
        guard let kek = try? MusicIndexStore.defaultKEKSource() else { return nil }
        return try? MusicIndexStore(at: MusicIndexStore.defaultURL(), kekSource: kek)
    }

    // MARK: Sources

    private func loadSources() {
        guard let data = defaults?.data(forKey: Self.sourcesKey),
              let decoded = try? JSONDecoder().decode([MusicSource].self, from: data) else { return }
        sources = decoded
    }

    private func persistSources() {
        guard let data = try? JSONEncoder().encode(sources) else { return }
        defaults?.set(data, forKey: Self.sourcesKey)
    }

    func addSource(remote: String, path: String) {
        // Take in what another device published first: publishing below
        // replaces the whole roamed list, and a list this device had not
        // caught up with would erase the other devices' folders.
        adoptRoamedSourcesIfNewer()
        let source = MusicSource(remote: remote, path: MusicScanner.normalize(path))
        guard !sources.contains(where: { $0.id == source.id }) else { return }
        sources.append(source)
        persistSources()
        #if os(tvOS)
        editRoamedSources(adding: [.init(remote: source.remote, path: source.path)])
        #else
        publishRoamedSources()
        #endif
    }

    func removeSource(_ source: MusicSource) {
        scanTask?.cancel()
        adoptRoamedSourcesIfNewer()
        sources.removeAll { $0.id == source.id }
        persistSources()
        #if os(tvOS)
        editRoamedSources(removing: [.init(remote: source.remote, path: source.path)])
        #else
        publishRoamedSources()
        #endif
        tracksBySource[source.id] = nil
        let orphaned = allPlaylists.values.filter { playlist in
            guard let file = playlist.file else { return false }
            return file.remote == source.remote && !sources.contains { $0.containsPath(file.path, onRemote: file.remote) }
        }
        for playlist in orphaned { allPlaylists[playlist.id] = nil }
        rebuildIndex()
        if sources.isEmpty { scanProgress = ScanProgress() }
        Task { [weak self] in
            guard let self, let store = await self.openStore() else { return }
            await store.removeTracks(ofSource: source.id)
            for playlist in orphaned { await store.removePlaylist(id: playlist.id) }
            await store.pruneArtwork(keepingAlbums: self.index.albums.map(\.id))
        }
    }

    // MARK: Roamed folder list (iCloud)
    //
    // The chosen folders roam like the Theater and Photos folder lists do, so
    // an Apple TV (or a second iPhone) shows the library without the user
    // picking the folders again. Only the list roams: each device reads the
    // songs' tags for itself.

    private func roamedSnapshot() -> [MediaSourceRoaming.Source] {
        sources.map { .init(remote: $0.remote, path: $0.path) }
    }

    #if os(tvOS)
    /// Change one folder in the roamed list without dropping any other, then
    /// hold the merged list here.
    private func editRoamedSources(adding: [MediaSourceRoaming.Source] = [],
                                   removing: [MediaSourceRoaming.Source] = []) {
        guard roamsSources else { return }
        MediaSourceRoaming.edit(.music, adding: adding, removing: removing,
                                local: roamedSnapshot()) { [weak self] merged in
            self?.replaceSources(Self.sources(fromRoamed: merged))
        }
    }
    #else
    private func publishRoamedSources() {
        guard roamsSources else { return }
        MediaSourceRoaming.publish(roamedSnapshot(), domain: .music)
    }
    #endif

    /// Replaces the local list with a newer one another device published
    /// (removals included). True when the list changed.
    @discardableResult
    private func adoptRoamedSourcesIfNewer() -> Bool {
        guard roamsSources,
              let pending = MediaSourceRoaming.listToApply(.music, localIsEmpty: sources.isEmpty)
        else { return false }
        MediaSourceRoaming.markAdopted(pending.generation, domain: .music)
        return replaceSources(Self.sources(fromRoamed: pending.sources))
    }

    @discardableResult
    private func replaceSources(_ adopted: [MusicSource]) -> Bool {
        guard adopted != sources else { return false }
        let removed = sources.filter { old in !adopted.contains(where: { $0.id == old.id }) }
        sources = adopted
        persistSources()
        for source in removed { tracksBySource[source.id] = nil }
        rebuildIndex()
        if !removed.isEmpty {
            Task { [weak self] in
                guard let self, let store = await self.openStore() else { return }
                for source in removed { await store.removeTracks(ofSource: source.id) }
            }
        }
        return true
    }

    /// A roamed list as local sources: paths normalized, duplicates dropped.
    nonisolated static func sources(fromRoamed roamed: [MediaSourceRoaming.Source]) -> [MusicSource] {
        var seen: Set<String> = []
        var result: [MusicSource] = []
        for entry in roamed {
            let source = MusicSource(remote: entry.remote, path: MusicScanner.normalize(entry.path))
            if !entry.remote.isEmpty, seen.insert(source.id).inserted { result.append(source) }
        }
        return result
    }

    /// tvOS: the UI suite and screenshots. Elsewhere: the UI suite only
    /// (always false in a release build).
    private static var usesDemoLibrary: Bool {
        #if os(tvOS)
        EnterSpaceScreenshotMode.isActive
        #else
        ESUITestMode.isActive
        #endif
    }

    /// True while the fictional UI-suite library is installed: there is no
    /// remote behind it, so nothing may scan.
    private var isDemoLibrary = false

    private func installDemoLibrary() {
        isDemoLibrary = true
        let source = MusicSource(remote: "Media Library", path: "Music")
        sources = [source]
        let tracks = MusicDemoLibrary.tracks(remote: source.remote, root: source.path)
        tracksBySource[source.id] = tracks
        // A playlist as it would arrive from the user's iPhone.
        let picks = [2, 7, 11, 0, 14, 5].compactMap { tracks.indices.contains($0) ? tracks[$0].id : nil }
        allPlaylists["demo-evening"] = MusicPlaylist(id: "demo-evening", name: "Evening Drive", trackIDs: picks,
                                                     modified: Date(timeIntervalSince1970: 1_760_000_000))
        rebuildIndex()
        hasLoaded = true
    }

    // MARK: Index

    private func openStore() async -> MusicIndexStore? {
        if let store { return store }
        store = await storeProvider()
        return store
    }

    /// False until the saved library has been read. It cannot be read when
    /// the app is started in the background with the device locked (a watch
    /// sync, CarPlay): the key is unavailable then, and the library would
    /// look empty until the app was restarted. `reloadIfNeeded` tries again.
    private var readSavedIndex = false

    /// Reads the saved folders and songs again if the first try could not
    /// (see `readSavedIndex`). Called when Music is opened, when the app
    /// comes forward, and before a scan.
    func reloadIfNeeded() async {
        guard !isDemoLibrary else { return }
        await loadTask?.value
        guard !readSavedIndex else { return }
        if sources.isEmpty {
            loadSources()
            adoptRoamedSourcesIfNewer()
        }
        await loadIndex()
    }

    private func loadIndex() async {
        defer { hasLoaded = true }
        if let store = await openStore() {
            readSavedIndex = true
            let tracks = await store.allTracks()
            var grouped: [String: [MusicTrack]] = [:]
            for track in tracks {
                guard let source = sources.first(where: { $0.contains(track) }) else { continue }
                grouped[source.id, default: []].append(track)
            }
            // A scan that finished first is newer than what was on disk.
            for (id, tracks) in grouped where tracksBySource[id] == nil { tracksBySource[id] = tracks }
            for playlist in await store.allPlaylists() where allPlaylists[playlist.id] == nil {
                allPlaylists[playlist.id] = playlist
            }
            for count in await store.allPlayCounts() {
                plays[count.id, default: [:]][count.year] = (count.count, count.last)
            }
            for row in await store.allPeerPlays() {
                peerPlays[row.id, default: [:]][row.device, default: [:]][row.year] = (row.count, row.last)
            }
            rebuildIndex()
        }
        // What the user's other devices published into the music folders.
        await pullRemoteCaches()
    }

    /// Resolves once the stored index has been read (tests, CarPlay launch).
    func awaitLoad() async { await loadTask?.value }

    private func rebuildIndex() {
        var seen: Set<String> = []
        var all: [MusicTrack] = []
        for source in sources {
            for track in tracksBySource[source.id] ?? [] where seen.insert(track.id).inserted {
                all.append(track)
            }
        }
        index = MusicLibraryGrouping.build(all)
        matcherValue = nil
        digestByTrackID = nil
        refreshPlaylists()
    }

    private var matcherValue: MusicPlaylistMatcher?
    private var matcher: MusicPlaylistMatcher {
        if let matcherValue { return matcherValue }
        let built = MusicPlaylistMatcher(tracks: index.songs)
        matcherValue = built
        return built
    }

    private func refreshPlaylists() {
        playlists = allPlaylists.values.filter { !$0.isDeleted }
            .sorted { MusicLibraryGrouping.ordered($0.name, $1.name) || ($0.name == $1.name && $0.id < $1.id) }
        rebuildSmartPlaylists()
    }

    // MARK: Scanning

    var isScanning: Bool { scanProgress.isActive }

    func scanAll() {
        guard !isDemoLibrary else { return }
        scanTask?.cancel()
        scanTask = Task { [weak self] in await self?.performScan() }
    }

    func awaitScan() async { await scanTask?.value }

    /// Rescans when the library is opened and the last scan is stale.
    func autoScanIfNeeded() {
        guard !isScanning, !sources.isEmpty else { return }
        if let last = defaults?.object(forKey: Self.lastScanKey) as? Date,
           Date().timeIntervalSince(last) < MediaLibraryScanPolicy.autoScanCooldown { return }
        scanAll()
    }

    private func performScan() async {
        await loadTask?.value
        await reloadIfNeeded()
        guard !sources.isEmpty else {
            scanProgress = ScanProgress(isActive: false, fraction: nil,
                                        message: String(localized: "Add a folder first."), isError: true)
            return
        }
        let store = await openStore()
        // A folder another device already indexed: take its published songs
        // first, so the scan below only has to confirm the files are there.
        await pullRemoteCaches()
        var failures: [String] = []
        for source in sources {
            if Task.isCancelled { break }
            scanProgress = ScanProgress(
                isActive: true, fraction: nil,
                message: String(localized: "Looking through \(source.displayName)…"), isError: false)
            var known: [String: MusicTrack] = [:]
            for track in tracksBySource[source.id] ?? [] { known[track.id] = track }
            do {
                let found = FoundPlaylistFiles()
                let tracks = try await scanner.scan(source: source, known: known, playlistFiles: { found.set($0) },
                                                    progress: { [weak self] done, total in
                    Task { @MainActor [weak self] in self?.reportProgress(done: done, total: total) }
                })
                if Task.isCancelled { break }
                tracksBySource[source.id] = tracks
                rebuildIndex()
                try await store?.replaceTracks(ofSource: source.id, with: tracks)
                await refreshFilePlaylists(found.files, source: source)
                await publishRemoteCache(for: source)
            } catch is CancellationError {
                break
            } catch MusicIndexError.suspended {
                // The in-memory library is complete; the rest is saved next scan.
                break
            } catch {
                failures.append(source.displayName)
            }
        }
        guard !Task.isCancelled else {
            scanProgress = ScanProgress()
            return
        }
        if failures.isEmpty {
            defaults?.set(Date(), forKey: Self.lastScanKey)
            scanProgress = ScanProgress()
            await store?.pruneArtwork(keepingAlbums: index.albums.map(\.id))
        } else {
            scanProgress = ScanProgress(
                isActive: false, fraction: nil,
                message: String(localized: "Couldn't reach \(failures.joined(separator: ", "))."), isError: true)
        }
    }

    private func reportProgress(done: Int, total: Int) {
        guard scanProgress.isActive, total > 0 else { return }
        scanProgress.fraction = Double(done) / Double(total)
        scanProgress.message = String(localized: "Reading songs \(done) of \(total)")
    }

    func dismissScanError() {
        if scanProgress.isError { scanProgress = ScanProgress() }
    }

    // MARK: Artwork

    /// A cover already in memory, without starting a fetch.
    func cachedArtwork(forAlbum albumID: String) -> CGImage? { artworkCache[albumID] }

    /// The album's cover: memory, then the encrypted index, then the copy
    /// another device published beside the music, then the embedded image of
    /// the first track that has one (fetched once, stored small).
    func artwork(for album: MusicAlbum) async -> CGImage? {
        await artwork(for: album, usePublished: true)
    }

    private func artwork(for album: MusicAlbum, usePublished: Bool) async -> CGImage? {
        if let cached = artworkCache[album.id] { return cached }
        if artworkMisses.contains(album.id) { return nil }
        if let running = artworkTasks[album.id] { return await running.value }
        let source = album.artworkTrack
        let folder = (source ?? album.tracks.first).flatMap { track in sources.first { $0.contains(track) } }
        let task = Task { [weak self] () -> CGImage? in
            guard let self else { return nil }
            let store = await self.openStore()
            if let stored = await store?.artwork(forAlbum: album.id), let image = Self.decode(stored) {
                return image
            }
            if usePublished, let folder, let cache = await self.remoteCache(),
               let published = await cache.cover(forAlbum: album.id, source: folder),
               let image = Self.decode(published) {
                await self.keepCover(published, forAlbum: album.id, in: store)
                return image
            }
            guard let source, let offset = source.artworkOffset, let length = source.artworkLength,
                  length <= Self.artworkByteLimit,
                  let raw = await self.coverFetcher(source.remote, source.path, offset, length),
                  let (image, jpeg) = Self.thumbnail(raw, pixels: Self.artworkPixels) else { return nil }
            await self.keepCover(jpeg, forAlbum: album.id, in: store)
            return image
        }
        artworkTasks[album.id] = task
        let image = await task.value
        artworkTasks[album.id] = nil
        if let image {
            artworkCache[album.id] = image
            artworkGeneration &+= 1
        } else {
            artworkMisses.insert(album.id)
        }
        return image
    }

    func artwork(for track: MusicTrack) async -> CGImage? {
        guard let album = index.album(containing: track) else { return nil }
        return await artwork(for: album)
    }

    /// Tags in these albums' files were rewritten (Fix Tags). Forgets their
    /// covers, so the next draw reads the embedded image the file has now
    /// (covers are kept by album id, so a rewritten cover would otherwise stay
    /// stale), and scans again so the index reads the new tags: a rewritten
    /// file has a new size and time, which is what the scan keys on.
    func tagsWereRewritten(albumIDs: Set<String>) {
        for id in albumIDs {
            artworkTasks[id]?.cancel()
            artworkTasks[id] = nil
            artworkCache[id] = nil
            artworkMisses.remove(id)
            artworkJPEGs[id] = nil
        }
        artworkGeneration &+= 1
        let keep = index.albums.map(\.id).filter { !albumIDs.contains($0) }
        Task { [weak self] in
            guard let self else { return }
            await self.openStore()?.pruneArtwork(keepingAlbums: keep)
            self.scanAll()
        }
    }

    /// Reads an embedded cover's bytes; replaceable in tests.
    var coverFetcher: @Sendable (_ remote: String, _ path: String, _ offset: Int64, _ length: Int) async -> Data? = {
        await MusicLibrary.fetch(remote: $0, path: $1, offset: $2, length: $3)
    }

    private func keepCover(_ jpeg: Data, forAlbum albumID: String, in store: MusicIndexStore?) async {
        if let store { await store.setArtwork(jpeg, forAlbum: albumID) } else { artworkJPEGs[albumID] = jpeg }
    }

    /// The cover this device has for an album, as the JPEG it stores — what
    /// gets published beside the music. Never looks at the published copy.
    func coverJPEG(forAlbumID albumID: String) async -> Data? {
        guard let album = index.album(id: albumID) else { return nil }
        artworkMisses.remove(albumID)
        guard await artwork(for: album, usePublished: false) != nil else { return nil }
        if let store = await openStore() { return await store.artwork(forAlbum: albumID) }
        return artworkJPEGs[albumID]
    }

    /// The cover of the album a song belongs to, sized for Apple Watch. For
    /// songs that carry no cover of their own.
    func watchCover(remote: String, path: String) async -> Data? {
        let wanted = MusicScanner.normalize(path)
        guard let track = index.songs.first(where: { $0.remote == remote && MusicScanner.normalize($0.path) == wanted }),
              let album = index.album(containing: track),
              let jpeg = await coverJPEG(forAlbumID: album.id) else { return nil }
        return Self.thumbnail(jpeg, pixels: 160)?.1
    }

    /// Reads the embedded image in modest ranges; one huge range would hold a
    /// streaming slot for the whole download.
    nonisolated private static func fetch(remote: String, path: String, offset: Int64, length: Int) async -> Data? {
        var data = Data()
        data.reserveCapacity(length)
        let step = 512 * 1024
        while data.count < length {
            let want = min(step, length - data.count)
            guard let chunk = try? await DirectRcloneInterface.shared.readRange(
                remote: remote, path: path, offset: offset + Int64(data.count), length: Int64(want)),
                  !chunk.isEmpty else { return nil }
            data.append(chunk)
        }
        return data
    }

    nonisolated static func decode(_ data: Data) -> CGImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        return CGImageSourceCreateImageAtIndex(source, 0, nil)
    }

    /// Downscales an embedded cover and re-encodes it as JPEG for the index.
    nonisolated static func thumbnail(_ data: Data, pixels: Int) -> (CGImage, Data)? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: pixels,
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
        let output = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(
            output, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, image,
                                   [kCGImageDestinationLossyCompressionQuality: 0.82] as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return (image, output as Data)
    }
}

// MARK: - Supporting types

/// An automatic playlist: computed, never stored or edited.
nonisolated struct MusicSmartPlaylist: Identifiable, Hashable, Sendable {
    var id: String
    var name: String
    var systemImage: String
    var tracks: [MusicTrack]
}

/// Carries the playlist files a scan found back out of its sendable callback.
nonisolated private final class FoundPlaylistFiles: @unchecked Sendable {
    private let lock = NSLock()
    private var value: [MusicPlaylistFile] = []
    func set(_ files: [MusicPlaylistFile]) { lock.lock(); value = files; lock.unlock() }
    var files: [MusicPlaylistFile] { lock.lock(); defer { lock.unlock() }; return value }
}

// MARK: - Playlists

extension MusicLibrary {

    func playlist(id: String) -> MusicPlaylist? {
        guard let playlist = allPlaylists[id], !playlist.isDeleted else { return nil }
        return playlist
    }

    /// The playlist's songs that are in the library, in order.
    func tracks(in playlist: MusicPlaylist) -> [MusicTrack] {
        let matcher = self.matcher
        return playlist.trackIDs.compactMap { matcher.track(id: $0) }
    }

    @discardableResult
    func createPlaylist(named name: String, tracks: [MusicTrack] = []) -> MusicPlaylist {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let playlist = MusicPlaylist(
            id: UUID().uuidString,
            name: MusicPlaylistNaming.unique(trimmed.isEmpty ? String(localized: "New Playlist") : trimmed,
                                             among: playlists.map(\.name)),
            trackIDs: tracks.map(\.id), modified: now())
        commit(playlist)
        return playlist
    }

    func renamePlaylist(id: String, to name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard var playlist = editable(id), !trimmed.isEmpty, trimmed != playlist.name else { return }
        playlist.name = MusicPlaylistNaming.unique(trimmed, among: playlists.filter { $0.id != id }.map(\.name))
        commit(playlist)
    }

    /// App-made playlists leave a tombstone so the deletion reaches other
    /// devices; a playlist that came from a file is only hidden until the
    /// file is next read.
    func deletePlaylist(id: String) {
        guard var playlist = allPlaylists[id] else { return }
        if playlist.isEditable {
            playlist.isDeleted = true
            playlist.trackIDs = []
            commit(playlist)
        } else {
            allPlaylists[id] = nil
            refreshPlaylists()
            Task { [weak self] in await self?.openStore()?.removePlaylist(id: id) }
        }
    }

    func add(_ tracks: [MusicTrack], toPlaylist id: String) {
        guard var playlist = editable(id), !tracks.isEmpty else { return }
        playlist.trackIDs.append(contentsOf: tracks.map(\.id))
        commit(playlist)
    }

    func removeTracks(at offsets: IndexSet, fromPlaylist id: String) {
        guard var playlist = editable(id) else { return }
        // Offsets index the songs on screen, which skip any no longer in the library.
        let visible = playlist.trackIDs.enumerated().filter { matcher.track(id: $0.element) != nil }.map(\.offset)
        let doomed = Set(offsets.compactMap { visible.indices.contains($0) ? visible[$0] : nil })
        playlist.trackIDs = playlist.trackIDs.enumerated().filter { !doomed.contains($0.offset) }.map(\.element)
        commit(playlist)
    }

    func moveTracks(from offsets: IndexSet, to destination: Int, inPlaylist id: String) {
        guard var playlist = editable(id) else { return }
        // Reorder what is on screen; songs missing from the library drop out.
        let visible = playlist.trackIDs.filter { matcher.track(id: $0) != nil }
        // Same result as SwiftUI's move(fromOffsets:toOffset:), without
        // needing SwiftUI in a file the Apple TV target also compiles.
        let moving = offsets.sorted().compactMap { visible.indices.contains($0) ? visible[$0] : nil }
        var reordered = visible.enumerated().filter { !offsets.contains($0.offset) }.map(\.element)
        let insertAt = destination - offsets.filter { $0 < destination }.count
        reordered.insert(contentsOf: moving, at: min(max(insertAt, 0), reordered.count))
        playlist.trackIDs = reordered
        commit(playlist)
    }

    /// An editable copy of a playlist that came from a file.
    @discardableResult
    func copyToMyPlaylists(_ playlist: MusicPlaylist) -> MusicPlaylist {
        createPlaylist(named: playlist.name, tracks: tracks(in: playlist))
    }

    private func editable(_ id: String) -> MusicPlaylist? {
        guard let playlist = allPlaylists[id], playlist.isEditable, !playlist.isDeleted else { return nil }
        return playlist
    }

    private func commit(_ playlist: MusicPlaylist) {
        var playlist = playlist
        playlist.modified = now()
        allPlaylists[playlist.id] = playlist
        refreshPlaylists()
        Task { [weak self] in
            guard let self else { return }
            await self.openStore()?.savePlaylist(playlist)
            await self.publishRemoteCaches()
        }
    }

    // MARK: Import

    struct PlaylistImportSummary: Equatable {
        var playlists = 0
        var songs = 0
        /// Entries that named no song in the library.
        var missing = 0
    }

    /// Imports an `.m3u` / `.m3u8` file or an iTunes Library XML export
    /// picked from anywhere. Entries are matched to library songs by path
    /// tail, then by title and artist.
    @discardableResult
    func importPlaylists(from data: Data, fileName: String) -> PlaylistImportSummary {
        let imported: [MusicImportedPlaylist]
        if let lists = ITunesLibraryXML.playlists(from: data) {
            imported = lists
        } else {
            imported = [MusicImportedPlaylist(name: MusicPlaylistNaming.displayName(forFile: fileName),
                                              entries: M3UPlaylist.parse(data))]
        }
        var summary = PlaylistImportSummary()
        for list in imported {
            let matched = matcher.match(list.entries)
            summary.missing += list.entries.count - matched.count
            guard !matched.isEmpty else { continue }
            createPlaylist(named: list.name, tracks: matched)
            summary.playlists += 1
            summary.songs += matched.count
        }
        return summary
    }

    // MARK: Files in the music folders

    /// Brings the read-only playlists for one music folder in line with the
    /// `.m3u` / `.m3u8` files a scan just found there.
    private func refreshFilePlaylists(_ files: [MusicPlaylistFile], source: MusicSource) async {
        let exported = Set(allPlaylists.values.compactMap { playlist -> String? in
            guard let origin = playlist.exportedTo, !playlist.isDeleted else { return nil }
            return origin.remote + "\u{1F}" + origin.path
        })
        var present: Set<String> = []
        var changed: [MusicPlaylist] = []
        for file in files {
            // A file this app wrote is already here as the playlist it came from.
            if exported.contains(file.remote + "\u{1F}" + file.path) { continue }
            let id = MusicPlaylist.fileID(remote: file.remote, path: file.path)
            present.insert(id)
            if let existing = allPlaylists[id], existing.file?.version == file.version { continue }
            guard let data = try? await scanner.listing.readFile(
                remote: file.remote, path: file.path, maximumSize: Self.playlistFileByteLimit),
                  !data.isEmpty else { continue }
            let matched = matcher.match(M3UPlaylist.parse(data), remote: file.remote, folder: file.folder)
            let playlist = MusicPlaylist(
                id: id, name: MusicPlaylistNaming.displayName(forFile: file.name), trackIDs: matched.map(\.id),
                modified: now(),
                file: .init(remote: file.remote, path: file.path, version: file.version))
            allPlaylists[id] = playlist
            changed.append(playlist)
        }
        let gone = allPlaylists.values.filter { playlist in
            guard let origin = playlist.file else { return false }
            return source.containsPath(origin.path, onRemote: origin.remote) && !present.contains(playlist.id)
        }
        for playlist in gone { allPlaylists[playlist.id] = nil }
        guard !changed.isEmpty || !gone.isEmpty else { return }
        refreshPlaylists()
        if let store = await openStore() {
            for playlist in changed { await store.savePlaylist(playlist) }
            for playlist in gone { await store.removePlaylist(id: playlist.id) }
        }
    }

    // MARK: Export

    enum PlaylistExportError: LocalizedError {
        case nothingToSave
        var errorDescription: String? { String(localized: "This playlist has no songs to save.") }
    }

    /// Writes the playlist as `Playlists/<name>.m3u8` inside the music folder
    /// its first song lives in, with paths relative to that file, so any
    /// player pointed at the folder can open it. Songs on other remotes are
    /// left out. Returns where it was written.
    @discardableResult
    func saveToMusicFolder(playlistID id: String) async throws -> String {
        guard let playlist = playlist(id: id) else { throw PlaylistExportError.nothingToSave }
        let songs = tracks(in: playlist)
        guard let first = songs.first, let source = sources.first(where: { $0.contains(first) }) else {
            throw PlaylistExportError.nothingToSave
        }
        let folder = MusicScanner.join(source.path, "Playlists")
        let entries = songs.filter { $0.remote == source.remote }.map { track in
            MusicPlaylistEntry(path: M3UPlaylist.relativePath(of: track.path, fromFolder: folder),
                               title: track.title, artist: track.artist, duration: track.duration)
        }
        // Keep writing to the same file once one exists, even after a rename.
        let remotePath = playlist.exportedTo.flatMap { $0.remote == source.remote ? $0.path : nil }
            ?? MusicScanner.join(folder, MusicPlaylistNaming.fileName(for: playlist.name))
        let local = FileManager.default.temporaryDirectory
            .appendingPathComponent("music-playlist-\(UUID().uuidString).m3u8")
        try Data(M3UPlaylist.serialize(entries).utf8).write(to: local)
        defer { try? FileManager.default.removeItem(at: local) }
        try await uploader(local, source.remote, remotePath)

        if var saved = allPlaylists[id] {
            saved.exportedTo = .init(remote: source.remote, path: remotePath, version: "")
            allPlaylists[id] = saved
            // The file must not also show up as a second, read-only playlist.
            let duplicate = MusicPlaylist.fileID(remote: source.remote, path: remotePath)
            allPlaylists[duplicate] = nil
            refreshPlaylists()
            if let store = await openStore() {
                await store.savePlaylist(saved)
                await store.removePlaylist(id: duplicate)
            }
        }
        return "\(source.remote):\(remotePath)"
    }

    // MARK: Play counts and automatic playlists

    /// Counts one play of `track` now. Called by the player once a song has
    /// been listened to for long enough to count.
    func recordPlay(of track: MusicTrack) {
        let date = now()
        let year = Calendar.current.component(.year, from: date)
        let digest = MusicIndexStore.digest(track.id)
        let existing = plays[digest]?[year]
        plays[digest, default: [:]][year] = ((existing?.count ?? 0) + 1, date)
        rebuildSmartPlaylists()
        Task { [weak self] in
            await self?.openStore()?.recordPlay(trackID: track.id, year: year, at: date)
        }
        schedulePlayHistoryPublish()
    }

    /// Plays of a song on all of the user's devices.
    func playCount(of track: MusicTrack) -> Int {
        let digest = MusicIndexStore.digest(track.id)
        let own = plays[digest]?.values.reduce(0) { $0 + $1.count } ?? 0
        let others = peerPlays[digest]?.values.reduce(0) { $0 + $1.values.reduce(0) { $0 + $1.count } } ?? 0
        return own + others
    }

    // MARK: Play history shared between devices

    /// Publish this device's counts a minute after the last play, so a
    /// listening session is one small upload, not one per song.
    private func schedulePlayHistoryPublish() {
        guard playHistoryIOProvider() != nil else { return }
        playHistoryPublishTask?.cancel()
        playHistoryPublishTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 60_000_000_000)
            guard !Task.isCancelled else { return }
            await self?.publishPlayHistory()
        }
    }

    private static func playHistoryFolder(for source: MusicSource) -> String {
        MusicScanner.join(source.path, MusicPlayHistory.folder)
    }

    /// Song (digest) for a path below a music folder, on this device.
    private static func songDigest(path: String, source: MusicSource) -> String {
        MusicIndexStore.digest(MusicTrack.makeID(remote: source.remote, path: MusicScanner.join(source.path, path)))
    }

    /// Path below the music folder for each of the folder's songs, by digest.
    private func relativePaths(in source: MusicSource) -> [String: String] {
        let root = MusicScanner.normalize(source.path)
        var map: [String: String] = [:]
        for track in tracksBySource[source.id] ?? [] {
            let relative: String
            if root.isEmpty {
                relative = track.path
            } else if track.path.hasPrefix(root + "/") {
                relative = String(track.path.dropFirst(root.count + 1))
            } else {
                continue
            }
            map[MusicIndexStore.digest(track.id)] = relative
        }
        return map
    }

    /// Writes this device's own counts to its own file in each music folder.
    /// Unchanged counts are not uploaded again.
    func publishPlayHistory() async {
        guard let io = playHistoryIOProvider(), !plays.isEmpty else { return }
        for source in sources {
            let paths = relativePaths(in: source)
            let file = MusicPlayHistory.file(device: io.device, own: plays) { paths[$0] }
            guard !file.plays.isEmpty, let data = MusicPlayHistory.encode(file),
                  publishedPlayHistory[source.id] != data else { continue }
            let path = Self.playHistoryFolder(for: source) + "/" + MusicPlayHistory.fileName(device: io.device)
            #if os(tvOS)
            // The TV may hold only part of the history: add to the published
            // file, never replace it.
            guard let whole = await Self.addingPublished(to: file, io: io, source: source),
                  let outgoing = MusicPlayHistory.encode(whole) else { continue }
            #else
            let outgoing = data
            #endif
            if await io.upload(outgoing, source.remote, path) {
                publishedPlayHistory[source.id] = data
            }
        }
    }

    #if os(tvOS)
    /// `file` plus what this device already published for `source`. Nil when
    /// that copy exists or may exist but cannot be read.
    static func addingPublished(to file: MusicPlayHistoryFile, io: PlayHistoryIO,
                                source: MusicSource) async -> MusicPlayHistoryFile? {
        let name = MusicPlayHistory.fileName(device: io.device)
        let folder = playHistoryFolder(for: source)
        if let data = await io.download(source.remote, folder + "/" + name) {
            return MusicPlayHistory.decode(data).map { MusicPlayHistory.union(file, with: $0) }
        }
        // A failed download proves nothing: confirm absence by listing its
        // folder, or the nearest parent that can be listed.
        let levels = [
            (folder: folder, child: name),
            (folder: MusicScanner.join(source.path, ".enterspace/music"), child: "plays"),
            (folder: MusicScanner.join(source.path, ".enterspace"), child: "music"),
            (folder: MusicScanner.normalize(source.path), child: ".enterspace"),
        ]
        for level in levels {
            guard let names = await io.names(source.remote, level.folder) else { continue }
            return names.contains(level.child) ? nil : file
        }
        return nil
    }
    #endif

    /// Reads what every device published into each music folder: other
    /// devices' counts are added to the totals, and this device's own file
    /// restores counts it lost. Then publishes anything of its own that is
    /// newer. At most once every five minutes unless `force`.
    func syncPlayHistory(force: Bool = false) async {
        guard let io = playHistoryIOProvider(), !sources.isEmpty else { return }
        guard force || now().timeIntervalSince(lastPlayHistorySync) > 300 else { return }
        lastPlayHistorySync = now()

        var changed = false
        var peerRows: [MusicIndexStore.PeerPlayCount] = []
        var restored: [(id: String, year: Int)] = []
        for source in sources {
            let folder = Self.playHistoryFolder(for: source)
            for entry in await io.list(source.remote, folder) {
                guard let device = MusicPlayHistory.device(fromFileName: entry.name) else { continue }
                let path = folder + "/" + entry.name
                // Same size and date as last time: nothing new in it.
                if playHistoryStamps[source.remote + ":" + path] == entry.stamp { continue }
                guard let data = await io.download(source.remote, path),
                      let file = MusicPlayHistory.decode(data) else { continue }
                playHistoryStamps[source.remote + ":" + path] = entry.stamp
                let song: (String) -> String? = { Self.songDigest(path: $0, source: source) }
                if entry.name == MusicPlayHistory.fileName(device: io.device) {
                    let result = MusicPlayHistory.restore(file, into: &plays, song: song)
                    restored.append(contentsOf: result.changed.map { ($0.song, $0.year) })
                    if !result.changed.isEmpty { changed = true }
                } else {
                    var named = file
                    named.device = device
                    let result = MusicPlayHistory.merge(named, into: &peerPlays, song: song)
                    for row in result.changed {
                        guard let tally = peerPlays[row.song]?[device]?[row.year] else { continue }
                        peerRows.append(.init(id: row.song, device: device, year: row.year,
                                              count: tally.count, last: tally.last))
                    }
                    if !result.changed.isEmpty { changed = true }
                }
            }
        }
        if changed {
            rebuildSmartPlaylists()
            if let store = await openStore() {
                await store.savePeerPlays(peerRows)
                for row in restored {
                    guard let tally = plays[row.id]?[row.year] else { continue }
                    await store.restorePlay(id: row.id, year: row.year, count: tally.count, last: tally.last)
                }
            }
        }
        await publishPlayHistory()
    }

    private func rebuildSmartPlaylists() {
        guard !index.isEmpty else { smartPlaylists = []; return }
        let limit = Self.smartPlaylistLength
        var result: [MusicSmartPlaylist] = []

        // Every device's plays, added up.
        let plays = MusicPlayHistory.totals(own: self.plays, peers: peerPlays)
        if !plays.isEmpty {
            if digestByTrackID == nil {
                var map: [String: MusicTrack] = [:]
                for track in index.songs { map[MusicIndexStore.digest(track.id)] = track }
                digestByTrackID = map
            }
            let byDigest = digestByTrackID ?? [:]
            // Most played first; ties go to the more recently played, then by title.
            func top(_ totals: [(track: MusicTrack, count: Int, last: Date)]) -> [MusicTrack] {
                totals.sorted {
                    if $0.count != $1.count { return $0.count > $1.count }
                    if $0.last != $1.last { return $0.last > $1.last }
                    return MusicLibraryGrouping.ordered($0.track.title, $1.track.title)
                }.prefix(limit).map(\.track)
            }
            var overall: [(MusicTrack, Int, Date)] = []
            var byYear: [Int: [(MusicTrack, Int, Date)]] = [:]
            for (digest, years) in plays {
                guard let track = byDigest[digest] else { continue }
                var total = 0
                var last = Date.distantPast
                for (year, entry) in years {
                    total += entry.count
                    last = max(last, entry.last)
                    byYear[year, default: []].append((track, entry.count, entry.last))
                }
                overall.append((track, total, last))
            }
            if !overall.isEmpty {
                result.append(MusicSmartPlaylist(
                    id: "smart:most-played", name: String(localized: "Most Played"),
                    systemImage: "chart.bar.fill", tracks: top(overall.map { ($0.0, $0.1, $0.2) })))
                result.append(MusicSmartPlaylist(
                    id: "smart:recently-played", name: String(localized: "Recently Played"),
                    systemImage: "clock.arrow.circlepath",
                    tracks: overall.sorted { $0.2 > $1.2 }.prefix(limit).map(\.0)))
            }
            // One list per year, kept as each year closes.
            for year in byYear.keys.sorted(by: >) {
                result.append(MusicSmartPlaylist(
                    id: "smart:most-played-\(year)", name: String(localized: "Most Played \(String(year))"),
                    systemImage: "calendar", tracks: top((byYear[year] ?? []).map { ($0.0, $0.1, $0.2) })))
            }
        }

        let dated = index.songs.filter { $0.modified != nil }
        if !dated.isEmpty {
            result.append(MusicSmartPlaylist(
                id: "smart:recently-added", name: String(localized: "Recently Added"),
                systemImage: "sparkles",
                tracks: Array(dated.sorted { ($0.modified ?? .distantPast) > ($1.modified ?? .distantPast) }.prefix(limit))))
        }
        smartPlaylists = result
    }

    // MARK: Remote cache (.enterspace/music)

    private func remoteCache() async -> MusicRemoteCache? {
        if remoteCacheResolved { return remoteCacheValue }
        remoteCacheResolved = true
        remoteCacheValue = await remoteCacheProvider(self)
        return remoteCacheValue
    }

    /// Publishes every music folder's slice (debounced; unchanged content is skipped).
    func publishRemoteCaches() async {
        for source in sources { await publishRemoteCache(for: source) }
    }

    private func publishRemoteCache(for source: MusicSource) async {
        guard let cache = await remoteCache(), let tracks = tracksBySource[source.id],
              let slice = MusicRemoteCache.makeSlice(source: source, tracks: tracks,
                                                     playlists: Array(allPlaylists.values),
                                                     albums: index.albums) else { return }
        if publishesImmediately {
            await cache.publishNow(source: source, slice: slice)
        } else {
            await cache.schedulePublish(source: source, slice: slice)
        }
    }

    /// Merges what other devices published into each music folder.
    func pullRemoteCaches() async {
        guard !sources.isEmpty, let cache = await remoteCache() else { return }
        for source in sources {
            await cache.pull(source: source) { [weak self] body in
                guard let self else { return (0, 0) }
                return try await self.applyPulledManifest(body, source: source)
            }
        }
        // After the songs, so another device's plays find their songs.
        await syncPlayHistory()
    }

    private func applyPulledManifest(_ body: Data, source: MusicSource) async throws -> (merged: Int, generation: Int64) {
        let manifest = try await Task.detached(priority: .utility) {
            try JSONDecoder().decode(MusicCacheManifest.self, from: body)
        }.value
        // Written by a newer version of the app: leave it alone.
        guard manifest.schemaVersion <= MusicCacheSchema.version else { return (0, manifest.generation) }

        var merged = 0
        // Songs: fill in what this device has not read itself. Its own scan
        // stays the authority on what exists, and reuses these when the size
        // and date still match, so nothing has to be read twice.
        var local: [String: MusicTrack] = [:]
        for track in tracksBySource[source.id] ?? [] { local[track.id] = track }
        var tracksChanged = false
        for cached in manifest.tracks {
            let track = MusicRemoteCache.track(from: cached, source: source)
            if let existing = local[track.id], existing.tagsRead { continue }
            local[track.id] = track
            tracksChanged = true
            merged += 1
        }
        if tracksChanged { tracksBySource[source.id] = Array(local.values) }

        // Playlists: the most recently changed copy wins, deletions included.
        var changedPlaylists: [MusicPlaylist] = []
        for cached in manifest.playlists {
            var incoming = MusicRemoteCache.playlist(from: cached, source: source)
            if let existing = allPlaylists[incoming.id] {
                guard incoming.modified > existing.modified else { continue }
                incoming.exportedTo = existing.exportedTo
            }
            allPlaylists[incoming.id] = incoming
            changedPlaylists.append(incoming)
            merged += 1
        }

        if tracksChanged { rebuildIndex() } else if !changedPlaylists.isEmpty { refreshPlaylists() }
        if let store = await openStore() {
            if tracksChanged { try? await store.replaceTracks(ofSource: source.id, with: tracksBySource[source.id] ?? []) }
            for playlist in changedPlaylists { await store.savePlaylist(playlist) }
        }
        return (merged, manifest.generation)
    }
}
/// The fictional library the UI suites and tvOS screenshots browse. Nothing
/// here is read from, or written to, a remote.
nonisolated enum MusicDemoLibrary {
    static let albums: [(artist: String, album: String, year: Int, songs: [String])] = [
        ("Harbor Lights", "Low Tide", 2019, ["Breakwater", "Salt Air", "Lanterns", "Low Tide", "Gulls at Noon"]),
        ("Harbor Lights", "Night Ferry", 2022, ["Departure", "Wake", "Night Ferry", "Far Shore"]),
        ("Juniper Row", "Field Notes", 2021, ["Meadowlark", "Fence Line", "Field Notes", "After Rain", "Dusk"]),
        ("The Paper Kites Club", "Small Hours", 2018, ["Small Hours", "Streetlamp", "Attic Window"]),
    ]

    static func tracks(remote: String, root: String) -> [MusicTrack] {
        var tracks: [MusicTrack] = []
        for entry in albums {
            for (index, song) in entry.songs.enumerated() {
                let number = index + 1
                let path = "\(root)/\(entry.artist)/\(entry.album)/\(String(format: "%02d", number)) \(song).mp3"
                tracks.append(MusicTrack(
                    id: MusicTrack.makeID(remote: remote, path: path), remote: remote, path: path,
                    title: song, artist: entry.artist, album: entry.album, albumArtist: entry.artist,
                    trackNumber: number, discNumber: 1, year: entry.year,
                    duration: Double(150 + 23 * number), size: 4_000_000,
                    // Dated, so "Recently Added" has something to list.
                    modified: Date(timeIntervalSince1970: 1_750_000_000 + Double(entry.year * 100 + number))))
            }
        }
        return tracks
    }
}
