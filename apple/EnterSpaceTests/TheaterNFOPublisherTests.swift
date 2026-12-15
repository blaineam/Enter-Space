//
//  TheaterNFOPublisherTests.swift
//  EnterSpaceTests
//
//  What "Save NFO to Folder" writes and where, and that an NFO already on the
//  remote is kept rather than lost. Media files are never in the plan.
//

import XCTest
@testable import EnterSpace

private final class NFORemote: MusicRemoteFileOps, @unchecked Sendable {
    private let lock = NSLock()
    private var files: [String: (Data, Date)] = [:]
    struct Boom: Error {}
    func put(_ p: String, _ d: Data) { lock.lock(); files[p] = (d, Date(timeIntervalSince1970: 1_700_000_000)); lock.unlock() }
    func data(_ p: String) -> Data? { lock.lock(); defer { lock.unlock() }; return files[p]?.0 }
    var paths: [String] { lock.lock(); defer { lock.unlock() }; return files.keys.sorted() }
    private func statNow(_ p: String) -> MusicRemoteStat? {
        lock.withLock { files[p].map { MusicRemoteStat(size: Int64($0.0.count), modified: $0.1) } }
    }
    func stat(_ p: String) async throws -> MusicRemoteStat? { statNow(p) }
    func download(_ p: String, to l: URL) async throws { guard let d = data(p) else { throw Boom() }; try d.write(to: l) }
    func upload(_ l: URL, to p: String) async throws { put(p, try Data(contentsOf: l)) }
    private func moveNow(_ f: String, _ t: String) throws {
        try lock.withLock {
            guard let v = files[f], files[t] == nil else { throw Boom() }
            files[t] = v; files[f] = nil
        }
    }
    func move(_ f: String, to t: String) async throws { try moveNow(f, t) }
    private func deleteNow(_ p: String) { lock.withLock { files[p] = nil } }
    func delete(_ p: String) async throws { deleteNow(p) }
}

final class TheaterNFOPublisherTests: XCTestCase {

    private func decode<T: Decodable>(_ json: String) throws -> T {
        let d = JSONDecoder(); d.keyDecodingStrategy = .convertFromSnakeCase
        return try d.decode(T.self, from: Data(json.utf8))
    }

    private func movieEntry() -> TheaterEntry {
        TheaterEntry(id: "m", kind: .movie, title: "Heat", year: 1995, tmdbID: 949, posterPath: nil, backdropPath: nil,
                     genreIDs: [], remote: "nas", path: "Movies/Heat (1995)/Heat.mkv", overridePath: nil,
                     episodeFiles: [], modified: nil, fileSize: nil)
    }

    private func showEntry(_ files: [TheaterEpisodeFile]) -> TheaterEntry {
        TheaterEntry(id: "s", kind: .show, title: "Show", year: 2008, tmdbID: 1396, posterPath: nil, backdropPath: nil,
                     genreIDs: [], remote: nil, path: nil, overridePath: nil, episodeFiles: files, modified: nil, fileSize: nil)
    }

    func testMoviePlanIsOneSidecarBesideTheFile() throws {
        let details: TMDBMovieDetails = try decode(TheaterJSON.movie(id: 949, title: "Heat", year: 1995))
        let plan = TheaterNFOPlanner.plan(entry: movieEntry(), movie: details, tv: nil, seasons: [:])
        XCTAssertEqual(plan.map(\.path), ["Movies/Heat (1995)/Heat.nfo"])
        XCTAssertTrue(plan[0].content.contains("<uniqueid type=\"tmdb\" default=\"true\">949</uniqueid>"))
    }

    func testShowPlanHasATVShowNFOAndOneNFOPerMediaFile() throws {
        let show: TMDBTVDetails = try decode(TheaterJSON.show(id: 1396, name: "Show", year: 2008, seasons: 1))
        let season: TMDBSeason = try decode(TheaterJSON.season(1, episodes: 3))
        let files = [
            TheaterEpisodeFile(season: 1, episode: 1, remote: "nas", fullPath: "TV/Show/Season 1/e1.mkv"),
            // One file holding two episodes: one NFO, two episodedetails.
            TheaterEpisodeFile(season: 1, episode: 2, remote: "nas", fullPath: "TV/Show/Season 1/e2-3.mkv"),
            TheaterEpisodeFile(season: 1, episode: 3, remote: "nas", fullPath: "TV/Show/Season 1/e2-3.mkv"),
        ]
        let plan = TheaterNFOPlanner.plan(entry: showEntry(files), movie: nil, tv: show, seasons: [1: season])
        XCTAssertEqual(plan.map(\.path), ["TV/Show/tvshow.nfo", "TV/Show/Season 1/e1.nfo", "TV/Show/Season 1/e2-3.nfo"])
        XCTAssertEqual(NFOReader.readAll(Data(plan[2].content.utf8)).map(\.episode), [2, 3])
    }

    func testAnUnsplitDiscAndASegmentedFileAreLeftOut() throws {
        let show: TMDBTVDetails = try decode(TheaterJSON.show(id: 1, name: "Show", year: 2008, seasons: 1))
        let season: TMDBSeason = try decode(TheaterJSON.season(1, episodes: 4))
        let files = [
            TheaterEpisodeFile(season: 1, episode: 1, remote: "nas", fullPath: "TV/Show/Disc1.iso.mkv", disc: 1),
            TheaterEpisodeFile(season: 1, episode: 2, remote: "nas", fullPath: "TV/Show/cut.mkv", segmentStart: 0, segmentEnd: 100),
            TheaterEpisodeFile(season: 1, episode: 3, remote: "nas", fullPath: "TV/Show/cut.mkv", segmentStart: 100, segmentEnd: 200),
        ]
        let plan = TheaterNFOPlanner.plan(entry: showEntry(files), movie: nil, tv: show, seasons: [1: season])
        XCTAssertEqual(plan.map(\.path), ["TV/Show/tvshow.nfo"], "an NFO for part of a file would be wrong")
    }

    func testPublishCreatesNewFilesAndKeepsAnExistingNFO() async throws {
        let remote = NFORemote()
        remote.put("Movies/Heat (1995)/Heat.nfo", Data("<movie><title>old</title></movie>".utf8))
        let work = FileManager.default.temporaryDirectory.appendingPathComponent("nfo-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: work) }
        let plan = [
            PlannedNFO(path: "Movies/Heat (1995)/Heat.nfo", content: "<movie><title>new</title></movie>"),
            PlannedNFO(path: "Movies/Heat (1995)/other.nfo", content: "<movie><title>other</title></movie>"),
        ]
        let report = await TheaterNFOPublisher.publish(plan, sourceRoot: "Movies", ops: remote, workDirectory: work,
                                                       now: Date(timeIntervalSince1970: 0))
        XCTAssertEqual(report.replaced, ["Movies/Heat (1995)/Heat.nfo"])
        XCTAssertEqual(report.written, ["Movies/Heat (1995)/other.nfo"])
        XCTAssertTrue(report.failed.isEmpty)
        XCTAssertEqual(remote.data("Movies/Heat (1995)/Heat.nfo"), Data("<movie><title>new</title></movie>".utf8))
        let kept = remote.paths.first { $0.contains(".enterspace-originals") }
        XCTAssertEqual(remote.data(kept ?? ""), Data("<movie><title>old</title></movie>".utf8), "the old NFO is kept")
        XCTAssertFalse(remote.paths.contains { $0.contains(".es-tmp-") }, "no temporary file is left")
    }

    func testCreateRefusesToOverwriteAFileThatAppearedFirst() async throws {
        let remote = NFORemote()
        remote.put("a.nfo", Data("x".utf8))
        let work = FileManager.default.temporaryDirectory.appendingPathComponent("nfo-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: work) }
        do {
            try await MusicFileSwap.create(path: "a.nfo", data: Data("y".utf8), ops: remote, workDirectory: work)
            XCTFail("must refuse")
        } catch { XCTAssertEqual(remote.data("a.nfo"), Data("x".utf8)) }
    }
}
