//
//  TheaterNFOPublisher.swift
//  EnterSpace
//
//  "Save NFO to Folder": turns what Theater matched (TMDB movie / show /
//  season data) into .nfo files beside the media and puts them on the remote.
//  An NFO already there is kept in the hidden originals folder, never lost; the
//  media files are never touched. The next scan reads the NFO back with full
//  confidence, so a corrected match survives a library rebuild.
//

import Foundation

struct PlannedNFO: Equatable, Sendable {
    /// Path from the remote root.
    var path: String
    var content: String
}

enum TheaterNFOPlanner {

    /// The NFO files a detail page would write.
    static func plan(entry: TheaterEntry,
                     movie: TMDBMovieDetails?,
                     tv: TMDBTVDetails?,
                     seasons: [Int: TMDBSeason]) -> [PlannedNFO] {
        switch entry.kind {
        case .movie:
            guard let movie, let path = entry.path else { return [] }
            return [PlannedNFO(path: TheaterNFOWriter.sidecarPath(forMediaAt: path),
                               content: TheaterNFOWriter.movie(movie))]
        case .show:
            guard let tv else { return [] }
            var planned: [PlannedNFO] = []
            let files = entry.episodeFiles.filter { !$0.isUnsplitDisc }
            if let first = files.first {
                planned.append(PlannedNFO(path: TheaterNFOWriter.showNFOPath(forEpisodeAt: first.fullPath),
                                          content: TheaterNFOWriter.tvShow(tv)))
            }
            // One NFO per media file; a multi-episode file lists each episode.
            var order: [String] = []
            var byPath: [String: [TheaterEpisodeFile]] = [:]
            for file in files {
                if byPath[file.fullPath] == nil { order.append(file.fullPath) }
                byPath[file.fullPath, default: []].append(file)
            }
            for path in order {
                let group = byPath[path] ?? []
                // A file cut into segments by a disc layout shares one path; its
                // NFO would describe only part of it, so it is left out.
                if group.contains(where: { $0.segmentStart != nil }) && group.count > 1 { continue }
                let episodes: [TMDBEpisode] = group.compactMap { file in
                    guard let season = file.season, let number = file.episode else { return nil }
                    return seasons[season]?.episodes?.first { $0.episodeNumber == number }
                }
                guard !episodes.isEmpty else { continue }
                planned.append(PlannedNFO(
                    path: TheaterNFOWriter.sidecarPath(forMediaAt: path),
                    content: TheaterNFOWriter.episodes(episodes, showTitle: tv.name, showID: tv.id)))
            }
            return planned
        }
    }
}

enum TheaterNFOPublisher {

    struct Report: Equatable, Sendable {
        var written: [String] = []
        /// Files that already had an NFO, now kept in the originals folder.
        var replaced: [String] = []
        var failed: [(path: String, reason: String)] = []

        static func == (a: Report, b: Report) -> Bool {
            a.written == b.written && a.replaced == b.replaced
                && a.failed.map(\.path) == b.failed.map(\.path)
        }
    }

    static func publish(_ files: [PlannedNFO],
                        sourceRoot: String,
                        ops: MusicRemoteFileOps,
                        workDirectory: URL = FileManager.default.temporaryDirectory.appendingPathComponent("theater-nfo-write"),
                        now: Date = Date()) async -> Report {
        var report = Report()
        for file in files {
            let data = Data(file.content.utf8)
            do {
                if let existing = try await ops.stat(file.path) {
                    // Identical already: nothing to do, nothing to keep.
                    let holding = MusicFileSwap.holdingPath(for: file.path, root: sourceRoot, at: now)
                    _ = try await MusicFileSwap.replace(
                        path: file.path, baseline: existing, holdingPath: holding, ops: ops,
                        workDirectory: workDirectory,
                        transform: { _, destination in try data.write(to: destination) })
                    report.replaced.append(file.path)
                } else {
                    try await MusicFileSwap.create(path: file.path, data: data, ops: ops, workDirectory: workDirectory)
                    report.written.append(file.path)
                }
            } catch {
                report.failed.append((file.path, (error as? LocalizedError)?.errorDescription ?? error.localizedDescription))
            }
        }
        return report
    }
}
