//
//  TheaterDiscSplitTests.swift
//  EnterSpaceTests
//
//  Planning names and tags for a disc's episodes, and the split run against an
//  in-memory remote with a stub cutter. The property under test: either every
//  episode file exists and the original is kept, or the remote is exactly as it
//  was.
//

import XCTest
import LatheMeta
@testable import EnterSpace

private final class SplitRemote: MusicRemoteFileOps, @unchecked Sendable {
    private let lock = NSLock()
    private var files: [String: (Data, Date)] = [:]
    var failUploadContaining: String?
    var failMoveFrom: String?
    struct Boom: Error {}
    func put(_ p: String, _ d: Data) { lock.withLock { files[p] = (d, Date(timeIntervalSince1970: 1_700_000_000)) } }
    func data(_ p: String) -> Data? { lock.withLock { files[p]?.0 } }
    var paths: [String] { lock.withLock { files.keys.sorted() } }
    func stat(_ p: String) async throws -> MusicRemoteStat? {
        lock.withLock { files[p].map { MusicRemoteStat(size: Int64($0.0.count), modified: $0.1) } }
    }
    func download(_ p: String, to l: URL) async throws {
        guard let d = data(p) else { throw Boom() }
        try d.write(to: l)
    }
    func upload(_ l: URL, to p: String) async throws {
        if let key = failUploadContaining, l.lastPathComponent.contains(key) { throw Boom() }
        put(p, try Data(contentsOf: l))
    }
    private func moveNow(_ f: String, _ t: String) throws {
        try lock.withLock {
            guard f != failMoveFrom, let v = files[f], files[t] == nil else { throw Boom() }
            files[t] = v; files[f] = nil
        }
    }
    func move(_ f: String, to t: String) async throws { try moveNow(f, t) }
    func delete(_ p: String) async throws { lock.withLock { files[p] = nil } }
}

final class TheaterDiscSplitTests: XCTestCase {

    private func decode<T: Decodable>(_ json: String) throws -> T {
        let d = JSONDecoder(); d.keyDecodingStrategy = .convertFromSnakeCase
        return try d.decode(T.self, from: Data(json.utf8))
    }

    private func files() -> [TheaterEpisodeFile] {
        [TheaterEpisodeFile(season: 1, episode: 1, remote: "nas", fullPath: "TV/Show/Disc1.mp4", disc: 1, segmentStart: 0, segmentEnd: 100),
         TheaterEpisodeFile(season: 1, episode: 2, remote: "nas", fullPath: "TV/Show/Disc1.mp4", disc: 1, segmentStart: 100, segmentEnd: 200)]
    }

    private func plan() throws -> [DiscSplitPiece] {
        let show: TMDBTVDetails = try decode(TheaterJSON.show(id: 1396, name: "Some: Show", year: 2008, seasons: 1))
        let season: TMDBSeason = try decode(TheaterJSON.season(1, episodes: 3))
        return try TheaterDiscSplitPlanner.plan(files: files(), tv: show, seasons: [1: season], fileExtension: "mp4")
    }

    func testPlanNamesAndTagsEachEpisode() throws {
        let pieces = try plan()
        XCTAssertEqual(pieces.map(\.segment.fileName), ["Some Show - S01E01 - Episode 1.mp4", "Some Show - S01E02 - Episode 2.mp4"],
                       "the colon is removed; the pattern is the one media servers read")
        let first = pieces[0].segment
        XCTAssertEqual(first.start, 0); XCTAssertEqual(first.end, 100)
        XCTAssertEqual(first.metadata.title, "Episode 1")
        XCTAssertEqual(first.metadata.kind, .tvShow)
        XCTAssertEqual(first.metadata.show?.seasonNumber, 1)
        XCTAssertEqual(first.metadata.show?.episodeNumber, 1)
        XCTAssertEqual(first.metadata.show?.seriesName, "Some: Show", "the tag keeps the real title")
        XCTAssertEqual(first.metadata.identifiers["tmdb"], "101")
        XCTAssertEqual(first.metadata.identifiers["tmdbshow"], "1396")
        XCTAssertTrue(pieces[1].nfo.contains("<episode>2</episode>"))
    }

    func testPlanRefusesAFileWithNoBoundariesOrNoEpisodeData() throws {
        let show: TMDBTVDetails = try decode(TheaterJSON.show(id: 1, name: "S", year: 2000, seasons: 1))
        let season: TMDBSeason = try decode(TheaterJSON.season(1, episodes: 1))
        XCTAssertThrowsError(try TheaterDiscSplitPlanner.plan(
            files: [TheaterEpisodeFile(season: 1, episode: 1, remote: "n", fullPath: "a.mp4", disc: 1)],
            tv: show, seasons: [1: season], fileExtension: "mp4")) { XCTAssertEqual($0 as? TheaterDiscSplitPlanner.PlanError, .noSegments) }
        XCTAssertThrowsError(try TheaterDiscSplitPlanner.plan(files: files(), tv: show, seasons: [1: season], fileExtension: "mp4")) {
            XCTAssertEqual($0 as? TheaterDiscSplitPlanner.PlanError, .missingEpisodeData(season: 1, episode: 2))
        }
    }

    func testFileNameStripsCharactersARemoteMayRefuse() {
        XCTAssertEqual(TheaterDiscSplitPlanner.fileName(show: "A/B", season: 2, episode: 3, title: "What? Why: *No*", ext: "mkv"),
                       "A B - S02E03 - What Why No.mkv")
        XCTAssertEqual(TheaterDiscSplitPlanner.fileName(show: "Show", season: 1, episode: 1, title: nil, ext: "mp4"), "Show - S01E01.mp4")
        XCTAssertLessThanOrEqual(TheaterDiscSplitPlanner.fileName(show: String(repeating: "x", count: 300), season: 1, episode: 1, title: "t", ext: "mp4").count, 124)
    }

    // MARK: Run

    private let sourcePath = "TV/Show/Disc1.mp4"
    private var work: URL!

    override func setUpWithError() throws {
        work = FileManager.default.temporaryDirectory.appendingPathComponent("split-\(UUID().uuidString)")
    }
    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: work) }

    private func splitter(freeSpace: Int64? = nil, failCut: Bool = false, drift: TimeInterval = 0) -> TheaterDiscSplitter {
        var s = TheaterDiscSplitter()
        s.workDirectory = work
        s.now = { Date(timeIntervalSince1970: 0) }
        s.freeSpace = { freeSpace }
        s.cutter = { _, segments, directory in
            if failCut { throw SplitRemote.Boom() }
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            return try segments.map { segment in
                let url = directory.appendingPathComponent(segment.fileName)
                try Data("CUT-\(segment.fileName)".utf8).write(to: url)
                return TheaterDiscSplitter.Cut(output: url, drift: drift)
            }
        }
        return s
    }

    private func run(_ s: TheaterDiscSplitter, remote: SplitRemote) async throws -> TheaterDiscSplitter.Result {
        let stat = try await remote.stat(sourcePath)
        return try await s.split(sourcePath: sourcePath, baseline: try XCTUnwrap(stat), pieces: try plan(),
                                 sourceRoot: "TV", ops: remote)
    }

    func testSplitCreatesEpisodesAndNFOsAndKeepsTheDisc() async throws {
        let remote = SplitRemote(); remote.put(sourcePath, Data("DISC".utf8))
        let result = try await run(splitter(), remote: remote)

        XCTAssertEqual(result.created, ["TV/Show/Some Show - S01E01 - Episode 1.mp4", "TV/Show/Some Show - S01E02 - Episode 2.mp4"])
        XCTAssertEqual(remote.data(result.created[0]), Data("CUT-Some Show - S01E01 - Episode 1.mp4".utf8))
        XCTAssertEqual(result.nfos, ["TV/Show/Some Show - S01E01 - Episode 1.nfo", "TV/Show/Some Show - S01E02 - Episode 2.nfo"])
        XCTAssertNil(remote.data(sourcePath), "the disc file is moved out of the way")
        XCTAssertEqual(remote.data(result.originalKeptAt), Data("DISC".utf8), "and kept, not deleted")
        XCTAssertTrue(result.originalKeptAt.contains(".enterspace-originals"))
        XCTAssertFalse(remote.paths.contains { $0.contains(".es-tmp-") })
    }

    func testAFailedUploadRemovesEverythingAndLeavesTheDisc() async throws {
        let remote = SplitRemote(); remote.put(sourcePath, Data("DISC".utf8))
        remote.failUploadContaining = "S01E02"
        do { _ = try await run(splitter(), remote: remote); XCTFail("must fail") }
        catch { guard case .pieceFailed = error as? TheaterDiscSplitter.SplitError else { return XCTFail("\(error)") } }
        XCTAssertEqual(remote.paths, [sourcePath], "the remote is exactly as it was: \(remote.paths)")
        XCTAssertEqual(remote.data(sourcePath), Data("DISC".utf8))
    }

    func testACutFailureTouchesNothing() async throws {
        let remote = SplitRemote(); remote.put(sourcePath, Data("DISC".utf8))
        do { _ = try await run(splitter(failCut: true), remote: remote); XCTFail("must fail") } catch {}
        XCTAssertEqual(remote.paths, [sourcePath])
    }

    func testNotEnoughSpaceStopsBeforeDownloading() async throws {
        let remote = SplitRemote(); remote.put(sourcePath, Data("DISC".utf8))
        do { _ = try await run(splitter(freeSpace: 10), remote: remote); XCTFail("must refuse") }
        catch { guard case .notEnoughSpace = error as? TheaterDiscSplitter.SplitError else { return XCTFail("\(error)") } }
        XCTAssertEqual(remote.paths, [sourcePath])
    }

    func testAnExistingEpisodeFileIsNeverOverwritten() async throws {
        let remote = SplitRemote(); remote.put(sourcePath, Data("DISC".utf8))
        remote.put("TV/Show/Some Show - S01E02 - Episode 2.mp4", Data("MINE".utf8))
        do { _ = try await run(splitter(), remote: remote); XCTFail("must refuse") }
        catch { XCTAssertEqual(error as? TheaterDiscSplitter.SplitError, .nameTaken("Some Show - S01E02 - Episode 2.mp4")) }
        XCTAssertEqual(remote.data("TV/Show/Some Show - S01E02 - Episode 2.mp4"), Data("MINE".utf8))
        XCTAssertEqual(remote.paths.count, 2)
    }

    func testADiscChangedSinceItWasPlannedIsNotSplit() async throws {
        let remote = SplitRemote(); remote.put(sourcePath, Data("DISC".utf8))
        let stale = MusicRemoteStat(size: 1, modified: nil)
        do {
            _ = try await splitter().split(sourcePath: sourcePath, baseline: stale, pieces: try plan(), sourceRoot: "TV", ops: remote)
            XCTFail("must refuse")
        } catch { XCTAssertEqual(error as? MusicSwapError, .sourceChanged(sourcePath)) }
    }

    func testLooseCutsAreReported() async throws {
        let remote = SplitRemote(); remote.put(sourcePath, Data("DISC".utf8))
        let result = try await run(splitter(drift: 9), remote: remote)
        XCTAssertEqual(result.looseCuts.count, 2)
    }

    // MARK: Gaps: real cutter, tidy-up failure, existing NFO

    /// The real `SegmentCutter` on a real (tiny) movie, through the whole split.
    func testTheRealCutterProducesPlayableTaggedEpisodes() async throws {
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        let disc = try MediaFixtures.writeBlocksClip(to: work.appendingPathComponent("real-disc.mov"))
        let remotePath = "TV/Show/Disc1.mov"
        let remote = SplitRemote(); remote.put(remotePath, try Data(contentsOf: disc))
        var s = TheaterDiscSplitter()
        s.workDirectory = work.appendingPathComponent("w")
        s.freeSpace = { nil }
        s.looseThreshold = 60
        let show: TMDBTVDetails = try decode(TheaterJSON.show(id: 1396, name: "Some: Show", year: 2008, seasons: 1))
        let season: TMDBSeason = try decode(TheaterJSON.season(1, episodes: 3))
        var f = files()
        f[0].fullPath = remotePath; f[1].fullPath = remotePath
        f[0].segmentStart = 0; f[0].segmentEnd = 2
        f[1].segmentStart = 2; f[1].segmentEnd = 4
        let pieces = try TheaterDiscSplitPlanner.plan(files: f, tv: show, seasons: [1: season], fileExtension: "mov")
        let stat = try await remote.stat(remotePath)
        let result = try await s.split(sourcePath: remotePath, baseline: try XCTUnwrap(stat), pieces: pieces,
                                       sourceRoot: "TV", ops: remote)
        XCTAssertEqual(result.created.count, 2)
        for (path, piece) in zip(result.created, pieces) {
            let local = work.appendingPathComponent(UUID().uuidString + ".mov")
            try XCTUnwrap(remote.data(path)).write(to: local)
            let read = try await MetadataReader().read(local)
            XCTAssertEqual(read.title, piece.segment.metadata.title)
            XCTAssertEqual(read.show?.episodeNumber, piece.episode)
        }
        XCTAssertNil(remote.data(remotePath))
        XCTAssertFalse(remote.paths.contains { $0.contains(".es-tmp-") || $0.contains(".cut-") })
    }

    /// Episodes are good even when the original can't be moved aside: they stay,
    /// and the result says the original is still where it was.
    func testAFailureKeepingTheOriginalLeavesTheEpisodesAndSaysSo() async throws {
        let remote = SplitRemote(); remote.put(sourcePath, Data("DISC".utf8))
        remote.failMoveFrom = sourcePath
        let result = try await run(splitter(), remote: remote)
        XCTAssertEqual(result.originalKeptAt, sourcePath)
        XCTAssertEqual(result.created.count, 2)
        XCTAssertEqual(remote.data(sourcePath), Data("DISC".utf8))
    }

    func testAnExistingNFOIsNotOverwritten() async throws {
        let remote = SplitRemote(); remote.put(sourcePath, Data("DISC".utf8))
        let nfo = "TV/Show/Some Show - S01E01 - Episode 1.nfo"
        remote.put(nfo, Data("MINE".utf8))
        let result = try await run(splitter(), remote: remote)
        XCTAssertEqual(remote.data(nfo), Data("MINE".utf8))
        XCTAssertEqual(result.nfos, ["TV/Show/Some Show - S01E02 - Episode 2.nfo"])
    }
}
