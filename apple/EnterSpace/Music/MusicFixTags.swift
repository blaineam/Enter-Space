//
//  MusicFixTags.swift
//  EnterSpace
//
//  The logic behind "Fix Tags…" on an album: look the album up online, line the
//  release's tracks up with the files, let the user check the result, then write
//  the tags into the files through `MusicFileSwap` (original kept, temporary
//  copy verified). Optional all the way: lookup needs the user's own key where
//  the service wants one, and nothing here is needed to tag by hand.
//
//  The view (MusicFixTagsSheet) only renders `state` and calls these methods.
//

import Foundation
import Combine

@MainActor
final class MusicFixTagsModel: ObservableObject {

    enum Phase: Equatable {
        case idle
        case searching
        case choosing          // candidates listed
        case reviewing         // a candidate picked, pairs shown
        case applying
        case finished
    }

    struct Candidate: Identifiable, Hashable {
        var match: MusicAlbumMatch
        var pairs: [MusicMatchAligner.Pair]
        var id: String { match.id }
        /// 0...1: how well the release fits the files.
        var fit: Double { MusicMatchAligner.fit(pairs) }
    }

    struct Outcome: Identifiable, Equatable {
        enum Result: Equatable { case written, skipped(String), failed(String) }
        var track: MusicTrack
        var result: Result
        var id: String { track.id }
    }

    @Published private(set) var phase: Phase = .idle
    @Published private(set) var candidates: [Candidate] = []
    @Published private(set) var selected: Candidate?
    @Published private(set) var outcomes: [Outcome] = []
    @Published private(set) var progress: (done: Int, total: Int) = (0, 0)
    @Published private(set) var errorMessage: String?
    /// Whether to replace the embedded cover with the release's.
    @Published var replaceCover = true
    /// Pairs the user switched off.
    @Published var excluded: Set<String> = []

    let album: MusicAlbum
    let source: MusicSource

    private var service: MusicLookupService
    private let opsFactory: @Sendable (_ remote: String) -> MusicRemoteFileOps
    private let fetchArtwork: @Sendable (URL) async -> Data?
    private let transform: MusicFileSwap.Transform
    private let workDirectory: URL
    private let now: @Sendable () -> Date
    private let libraryDidRewrite: @MainActor (Set<String>) -> Void

    init(album: MusicAlbum,
         source: MusicSource,
         service: MusicLookupService,
         opsFactory: @escaping @Sendable (String) -> MusicRemoteFileOps = { RcloneMusicFileOps(remote: $0) },
         fetchArtwork: @escaping @Sendable (URL) async -> Data? = { await MusicFixTagsModel.downloadArtwork($0) },
         transform: MusicFileSwap.Transform? = nil,
         workDirectory: URL = FileManager.default.temporaryDirectory.appendingPathComponent("music-fix-tags"),
         now: @escaping @Sendable () -> Date = { Date() },
         libraryDidRewrite: @escaping @MainActor (Set<String>) -> Void = { MusicLibrary.shared.tagsWereRewritten(albumIDs: $0) }) {
        self.album = album
        self.source = source
        self.service = service
        self.opsFactory = opsFactory
        self.fetchArtwork = fetchArtwork
        self.transform = transform ?? { _, _ in }
        self.usesDefaultTransform = transform == nil
        self.workDirectory = workDirectory
        self.now = now
        self.libraryDidRewrite = libraryDidRewrite
    }

    private let usesDefaultTransform: Bool

    // MARK: Search

    func search(album title: String? = nil, artist: String? = nil) async {
        phase = .searching
        errorMessage = nil
        candidates = []
        selected = nil
        let locals = localTracks()
        do {
            let found = try await service.search(
                album: title ?? album.title, artist: artist ?? album.artist, limit: 5)
            candidates = found
                .map { Candidate(match: $0, pairs: MusicMatchAligner.align(local: locals, to: $0)) }
                .sorted { $0.fit > $1.fit }
            if candidates.isEmpty { errorMessage = "No match found. Try a different title or artist." }
            phase = .choosing
        } catch {
            errorMessage = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            phase = .idle
        }
    }

    /// Switches the lookup service (the sheet's picker).
    func useService(_ service: MusicLookupService) { self.service = service }

    func backToSearch() {
        candidates = []
        errorMessage = nil
        phase = .idle
    }

    func choose(_ candidate: Candidate) {
        selected = candidate
        // A pairing the aligner could not defend starts switched off.
        excluded = Set(candidate.pairs.filter { $0.remote == nil }.map(\.local.id))
        phase = .reviewing
    }

    func backToResults() {
        selected = nil
        phase = .choosing
    }

    func toggle(_ trackID: String) {
        if excluded.contains(trackID) { excluded.remove(trackID) } else { excluded.insert(trackID) }
    }

    /// What applying would write: only files that are paired, switched on and of
    /// a type the writer supports.
    var plannedWrites: [(track: MusicTrack, remote: MusicMatchTrack)] {
        guard let selected else { return [] }
        let byID = Dictionary(uniqueKeysWithValues: album.tracks.map { ($0.id, $0) })
        return selected.pairs.compactMap { pair in
            guard let remote = pair.remote, !excluded.contains(pair.local.id),
                  let track = byID[pair.local.id], MusicTagWriter.canWrite(track.path) else { return nil }
            return (track, remote)
        }
    }

    private func localTracks() -> [MusicLocalTrack] {
        album.tracks.map { MusicLocalTrack(id: $0.id, title: $0.title, number: $0.trackNumber, disc: $0.discNumber) }
    }

    // MARK: Apply

    func apply() async {
        guard let selected, phase == .reviewing else { return }
        let plan = plannedWrites
        phase = .applying
        outcomes = []
        progress = (0, plan.count)

        var cover: Data?
        if replaceCover, let url = selected.match.artworkURL { cover = await fetchArtwork(url) }

        let ops = opsFactory(source.remote)
        for (index, item) in plan.enumerated() {
            let track = item.track
            var edit = MusicTagEdit.from(match: selected.match, track: item.remote, artwork: cover)
            // A release that lists no genre or year must not blank the file's.
            if selected.match.genre == nil { edit.genre = nil }
            if selected.match.year == nil { edit.year = nil }
            let result = await write(track, edit: edit, ops: ops)
            outcomes.append(Outcome(track: track, result: result))
            progress = (index + 1, plan.count)
        }

        // Pairs that were left out are reported too, so nothing is silent.
        for pair in selected.pairs where !plan.contains(where: { $0.track.id == pair.local.id }) {
            guard let track = album.tracks.first(where: { $0.id == pair.local.id }) else { continue }
            let reason: String
            if !MusicTagWriter.canWrite(track.path) { reason = "This file type can't be tagged yet." }
            else if pair.remote == nil { reason = "No matching track in the release." }
            else { reason = "Left out." }
            outcomes.append(Outcome(track: track, result: .skipped(reason)))
        }

        let written = Set(outcomes.filter { $0.result == .written }.map(\.track.id))
        if !written.isEmpty { libraryDidRewrite([album.id]) }
        phase = .finished
    }

    private func write(_ track: MusicTrack, edit: MusicTagEdit, ops: MusicRemoteFileOps) async -> Outcome.Result {
        let baseline = MusicRemoteStat(size: track.size, modified: track.modified)
        let holding = MusicFileSwap.holdingPath(for: track.path, root: source.path, at: now())
        let apply: MusicFileSwap.Transform
        if usesDefaultTransform {
            apply = { (src: URL, dst: URL) async throws -> Void in
                try await MusicTagWriter.apply(edit, from: src, to: dst)
            }
        } else {
            apply = transform
        }
        do {
            _ = try await MusicFileSwap.replace(
                path: track.path, baseline: baseline, holdingPath: holding, ops: ops,
                workDirectory: workDirectory, transform: apply)
            return .written
        } catch {
            return .failed((error as? LocalizedError)?.errorDescription ?? error.localizedDescription)
        }
    }

    /// Downloads a cover. Only https, and nothing over 12 MB.
    nonisolated static func downloadArtwork(_ url: URL) async -> Data? {
        guard url.scheme == "https" else { return nil }
        var request = URLRequest(url: url)
        request.timeoutInterval = 30
        guard let (data, response) = try? await URLSession.shared.data(for: request) else { return nil }
        guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else { return nil }
        guard data.count <= 12 * 1024 * 1024 else { return nil }
        return data
    }
}
