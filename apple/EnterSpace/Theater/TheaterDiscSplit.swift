//
//  TheaterDiscSplit.swift
//  EnterSpace
//
//  Turns a season-disc backup that holds several episodes in one file into one
//  tagged, fast-start file per episode, on the remote.
//
//  Theater already works out which episodes a file holds and where each starts
//  (`TheaterDiscLayout`: chapters, silence, TMDB runtimes), but only as a
//  virtual split: playback seeks inside the one file. This makes it real:
//
//    1. plan    names and tags per episode from TMDB            (pure, tested)
//    2. check   the disc file is unchanged and there is room to work
//    3. fetch   download the disc file
//    4. cut     Lathe's `SegmentCutter`: passthrough, every track kept
//    5. publish upload each piece under a hidden temp name, verify, rename
//    6. NFOs    one per piece, with the episode's TMDB id
//    7. keep    the original goes to the hidden originals folder, never deleted
//
//  If any piece fails, every piece already uploaded is removed and the original
//  is untouched. Only MP4 / M4V / MOV discs can be cut (AVFoundation reads
//  them); Matroska, ISO and BDMV are refused up front, by Lathe, with a reason.
//

import Foundation
import LatheMeta

// MARK: - Plan

struct DiscSplitPiece: Equatable, Sendable {
    var season: Int
    var episode: Int
    var segment: CutSegment
    /// The episode's NFO, ready to publish beside the piece.
    var nfo: String
}

enum TheaterDiscSplitPlanner {

    enum PlanError: LocalizedError, Equatable {
        case noSegments
        case missingEpisodeData(season: Int, episode: Int)

        var errorDescription: String? {
            switch self {
            case .noSegments: return "This file has no episode boundaries to cut at yet."
            case .missingEpisodeData(let season, let episode):
                return "No TMDB data for season \(season), episode \(episode)."
            }
        }
    }

    /// - Parameter files: the entry's episode files that share one `fullPath`,
    ///   each with `segmentStart` / `segmentEnd`.
    static func plan(files: [TheaterEpisodeFile],
                     tv: TMDBTVDetails,
                     seasons: [Int: TMDBSeason],
                     fileExtension: String) throws -> [DiscSplitPiece] {
        let segmented = files.filter { $0.segmentStart != nil && $0.segmentEnd != nil }
            .sorted { ($0.segmentStart ?? 0) < ($1.segmentStart ?? 0) }
        guard !segmented.isEmpty else { throw PlanError.noSegments }

        return try segmented.map { file in
            guard let season = file.season, let number = file.episode,
                  let episode = seasons[season]?.episodes?.first(where: { $0.episodeNumber == number }) else {
                throw PlanError.missingEpisodeData(season: file.season ?? 0, episode: file.episode ?? 0)
            }
            var meta = MediaMetadata()
            meta.title = episode.name
            meta.summary = episode.overview.map { String($0.prefix(255)) }
            meta.longDescription = episode.overview
            meta.kind = .tvShow
            meta.show = ShowInfo(seriesName: tv.name, seasonNumber: season, episodeNumber: number,
                                 episodeID: String(format: "S%02dE%02d", season, number))
            meta.date = episode.airDate.flatMap(MetadataDates.parse)
            meta.identifiers = ["tmdb": String(episode.id), "tmdbshow": String(tv.id)]
            let segment = CutSegment(
                start: file.segmentStart ?? 0, end: file.segmentEnd ?? 0,
                fileName: fileName(show: tv.name, season: season, episode: number, title: episode.name, ext: fileExtension),
                metadata: meta)
            return DiscSplitPiece(
                season: season, episode: number, segment: segment,
                nfo: TheaterNFOWriter.episodes([episode], showTitle: tv.name, showID: tv.id))
        }
    }

    /// `Show - S01E02 - Title.mp4`: the pattern Plex, Jellyfin, Kodi and
    /// Theater's own parser all read, with characters a remote may refuse removed.
    static func fileName(show: String, season: Int, episode: Int, title: String?, ext: String) -> String {
        var parts = [show, String(format: "S%02dE%02d", season, episode)]
        if let title, !title.isEmpty { parts.append(title) }
        let joined = parts.joined(separator: " - ")
        let banned = CharacterSet(charactersIn: "/\\:?*\"<>|").union(.controlCharacters)
        var cleaned = String(String.UnicodeScalarView(joined.unicodeScalars.map { banned.contains($0) ? " " : $0 }))
        cleaned = cleaned.split(separator: " ", omittingEmptySubsequences: true).joined(separator: " ")
        cleaned = cleaned.trimmingCharacters(in: CharacterSet(charactersIn: ". "))
        if cleaned.count > 120 { cleaned = String(cleaned.prefix(120)).trimmingCharacters(in: .whitespaces) }
        return cleaned + (ext.isEmpty ? "" : "." + ext)
    }
}

// MARK: - Run

struct TheaterDiscSplitter: Sendable {

    enum SplitError: LocalizedError, Equatable {
        case notEnoughSpace(needed: Int64, available: Int64)
        case pieceFailed(name: String, reason: String)
        case nameTaken(String)

        var errorDescription: String? {
            switch self {
            case .notEnoughSpace(let needed, let available):
                let f = ByteCountFormatter()
                return "Splitting needs about \(f.string(fromByteCount: needed)) of free space on this device and \(f.string(fromByteCount: available)) is available."
            case .pieceFailed(let name, let reason):
                return "\(name) could not be saved: \(reason). Nothing was changed on the remote."
            case .nameTaken(let name):
                return "\(name) already exists next to the disc file, so nothing was written."
            }
        }
    }

    struct Result: Equatable, Sendable {
        /// Remote paths of the episode files created.
        var created: [String]
        var nfos: [String]
        /// Where the original disc file was kept.
        var originalKeptAt: String
        /// Pieces that came out longer or shorter than planned by more than a
        /// few seconds (passthrough starts on a sync sample).
        var looseCuts: [String]
    }

    /// One cut piece, as far as the split needs to know.
    struct Cut: Equatable, Sendable {
        var output: URL
        /// Written length minus planned length, seconds.
        var drift: TimeInterval
    }

    typealias Cutter = @Sendable (_ source: URL, _ segments: [CutSegment], _ directory: URL) async throws -> [Cut]

    var cutter: Cutter = { source, segments, directory in
        try await SegmentCutter().cut(source, into: segments, directory: directory)
            .map { Cut(output: $0.output, drift: $0.drift) }
    }
    /// Free bytes on the working volume; nil when unknown (then the check is skipped).
    var freeSpace: @Sendable () -> Int64? = {
        let values = try? FileManager.default.temporaryDirectory.resourceValues(
            forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        return values?.volumeAvailableCapacityForImportantUsage
    }
    var workDirectory: URL = FileManager.default.temporaryDirectory.appendingPathComponent("theater-disc-split")
    var now: @Sendable () -> Date = { Date() }
    /// Loose-cut threshold, seconds.
    var looseThreshold: TimeInterval = 4

    func split(sourcePath: String,
               baseline: MusicRemoteStat,
               pieces: [DiscSplitPiece],
               sourceRoot: String,
               ops: MusicRemoteFileOps,
               progress: @Sendable (String) -> Void = { _ in }) async throws -> Result {
        // 2. check
        guard let current = try await ops.stat(sourcePath), current.sameFile(as: baseline) else {
            throw MusicSwapError.sourceChanged(sourcePath)
        }
        let needed = baseline.size * 2 + 256 * 1024 * 1024
        if let available = freeSpace(), available < needed {
            throw SplitError.notEnoughSpace(needed: needed, available: available)
        }
        let directory = (sourcePath as NSString).deletingLastPathComponent
        func remote(_ name: String) -> String { directory.isEmpty ? name : directory + "/" + name }
        for piece in pieces {
            let name = pieceName(piece)
            if try await ops.stat(remote(name)) != nil { throw SplitError.nameTaken(name) }
        }

        let work = workDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: work) }

        // 3. fetch
        progress("Downloading the disc file")
        let local = work.appendingPathComponent("disc." + ((sourcePath as NSString).pathExtension.lowercased()))
        try await ops.download(sourcePath, to: local)

        // 4. cut
        progress("Cutting episodes")
        let outDirectory = work.appendingPathComponent("out", isDirectory: true)
        let cuts = try await cutter(local, pieces.map(\.segment), outDirectory)

        // 5. publish, with rollback
        var uploaded: [String] = []
        var tempNames: [String] = []
        func rollback() async {
            for path in uploaded + tempNames { try? await ops.delete(path) }
        }
        for (index, cut) in cuts.enumerated() {
            let name = cut.output.lastPathComponent
            progress("Uploading \(index + 1) of \(cuts.count)")
            let final = remote(name)
            let ext = (name as NSString).pathExtension
            let temp = remote(".es-tmp-\(UUID().uuidString)" + (ext.isEmpty ? "" : "." + ext))
            let attributes = try? FileManager.default.attributesOfItem(atPath: cut.output.path)
            let size = (attributes?[.size] as? NSNumber)?.int64Value ?? 0
            do {
                tempNames.append(temp)
                try await ops.upload(cut.output, to: temp)
                let stat = try? await ops.stat(temp)
                guard stat?.size == size else {
                    throw MusicSwapError.uploadMismatch(expected: size, got: stat?.size)
                }
                try await ops.move(temp, to: final)
                tempNames.removeAll { $0 == temp }
                uploaded.append(final)
            } catch {
                await rollback()
                throw SplitError.pieceFailed(
                    name: name, reason: (error as? LocalizedError)?.errorDescription ?? error.localizedDescription)
            }
        }

        // 6. NFOs: a failure here is reported but does not undo the split.
        var nfos: [String] = []
        for (piece, cut) in zip(pieces, cuts) {
            let nfoPath = remote(((cut.output.lastPathComponent as NSString).deletingPathExtension) + ".nfo")
            if (try? await ops.stat(nfoPath)) != nil { continue }
            if (try? await MusicFileSwap.create(path: nfoPath, data: Data(piece.nfo.utf8), ops: ops,
                                                workDirectory: workDirectory)) != nil {
                nfos.append(nfoPath)
            }
        }

        // 7. keep the original
        let holding = MusicFileSwap.holdingPath(for: sourcePath, root: sourceRoot, at: now())
        do {
            guard let again = try await ops.stat(sourcePath), again.sameFile(as: baseline) else {
                throw MusicSwapError.sourceChanged(sourcePath)
            }
            try await ops.move(sourcePath, to: holding)
        } catch {
            // The episodes are good, so they stay; only the tidy-up failed.
            return Result(created: uploaded, nfos: nfos, originalKeptAt: sourcePath,
                          looseCuts: loose(cuts))
        }
        return Result(created: uploaded, nfos: nfos, originalKeptAt: holding, looseCuts: loose(cuts))
    }

    private func pieceName(_ piece: DiscSplitPiece) -> String { piece.segment.fileName }

    private func loose(_ cuts: [Cut]) -> [String] {
        cuts.filter { abs($0.drift) > looseThreshold }.map { $0.output.lastPathComponent }
    }
}
