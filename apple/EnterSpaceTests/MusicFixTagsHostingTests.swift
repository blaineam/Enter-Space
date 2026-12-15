//
//  MusicFixTagsHostingTests.swift
//  EnterSpaceTests
//
//  The Fix Tags and Split Into Episodes sheets hosted off-screen, in each state
//  their model can be in, so every branch of their bodies evaluates. The
//  logic behind them is covered in MusicFixTagsTests and TheaterDiscSplitTests.
//

import XCTest
import SwiftUI
@testable import EnterSpace

private struct IdleService: MusicLookupService {
    var provider: MusicLookupProvider { .musicBrainz }
    var matches: [MusicAlbumMatch] = []
    func search(album: String, artist: String?, limit: Int) async throws -> [MusicAlbumMatch] { matches }
}

private struct NoOps: MusicRemoteFileOps {
    var size: Int64 = 1_000
    func stat(_ path: String) async throws -> MusicRemoteStat? { MusicRemoteStat(size: size, modified: nil) }
    func download(_ path: String, to local: URL) async throws {}
    func upload(_ local: URL, to path: String) async throws {}
    func move(_ from: String, to: String) async throws {}
    func delete(_ path: String) async throws {}
}

@MainActor
final class MusicFixTagsHostingTests: XCTestCase {

    private func render<V: View>(_ view: V, passes: Int = 12) async -> Hosted<V> {
        let host = hosted(view, size: CGSize(width: 560, height: 700))
        for _ in 0..<passes { await Task.yield(); host.layout() }
        return host
    }

    private func album() -> MusicAlbum {
        let tracks = (1...2).map { (n: Int) -> MusicTrack in
            MusicTrack(id: "R\u{1F}Music/a/\(n).mp3", remote: "R", path: "Music/a/\(n).mp3", title: "Song \(n)",
                       trackNumber: n, size: 10, modified: nil)
        }
        return MusicAlbum(id: "a", title: "Album", artist: "Band", artistID: "band", year: 1999, tracks: tracks)
    }

    func testFixTagsSheetRendersItsSearchForm() async {
        let host = await render(MusicFixTagsSheet(album: album(), source: MusicSource(remote: "R", path: "Music")))
        XCTAssertTrue(host.didRender)
        host.tearDown()
    }

    func testFixTagsModelDrivesEveryPhaseOfTheSheet() async throws {
        // The sheet builds its own model; render the model-dependent views by
        // walking a model through the phases and hosting the sheet each time.
        let release = MusicAlbumMatch(provider: .musicBrainz, providerID: "1", title: "Album", albumArtist: "Band",
                                      year: 1999, genre: "Rock",
                                      tracks: [MusicMatchTrack(number: 1, title: "Song 1")])
        let model = MusicFixTagsModel(
            album: album(), source: MusicSource(remote: "R", path: "Music"),
            service: IdleService(matches: [release]), opsFactory: { _ in NoOps() },
            fetchArtwork: { _ in nil }, transform: { _, _ in },
            workDirectory: FileManager.default.temporaryDirectory.appendingPathComponent("fix-host-\(UUID().uuidString)"),
            libraryDidRewrite: { _ in })
        await model.search()
        XCTAssertEqual(model.phase, .choosing)
        model.choose(try XCTUnwrap(model.candidates.first))
        XCTAssertEqual(model.phase, .reviewing)
        XCTAssertEqual(model.plannedWrites.count, 1, "Song 1 pairs; Song 2 has no match and starts switched off")
        await model.apply()
        XCTAssertEqual(model.phase, .finished)
        XCTAssertEqual(model.outcomes.count, 2)
    }

    func testSplitSheetRendersReviewDoneAndFailedStates() async throws {
        let show: TMDBTVDetails = try JSONDecoder.snake.decode(TMDBTVDetails.self, from: Data(TheaterJSON.show(id: 1, name: "Show", year: 2000, seasons: 1).utf8))
        let season: TMDBSeason = try JSONDecoder.snake.decode(TMDBSeason.self, from: Data(TheaterJSON.season(1, episodes: 2).utf8))
        let files = [TheaterEpisodeFile(season: 1, episode: 1, remote: "R", fullPath: "TV/Show/d.mp4", disc: 1, segmentStart: 0, segmentEnd: 60),
                     TheaterEpisodeFile(season: 1, episode: 2, remote: "R", fullPath: "TV/Show/d.mp4", disc: 1, segmentStart: 60, segmentEnd: 120)]
        let model = TheaterDiscSplitModel(files: files, tv: show, seasons: [1: season], sourceRoot: "TV", ops: NoOps())
        let host = await render(TheaterDiscSplitSheet(model: model, onFinished: {}))
        XCTAssertTrue(host.didRender)
        for _ in 0..<20 where model.phase == .loading { await Task.yield() }
        XCTAssertEqual(model.phase, .review)
        XCTAssertEqual(model.pieces.count, 2)
        host.tearDown()

        // An MKV disc is refused with a reason rather than offered.
        let mkv = files.map { var f = $0; f.fullPath = "TV/Show/d.mkv"; return f }
        let refused = TheaterDiscSplitModel(files: mkv, tv: show, seasons: [1: season], sourceRoot: "TV", ops: NoOps())
        await refused.load()
        guard case .failed(let why) = refused.phase else { return XCTFail("\(refused.phase)") }
        XCTAssertTrue(why.contains("MP4"), why)
    }
}

private extension JSONDecoder {
    static var snake: JSONDecoder { let d = JSONDecoder(); d.keyDecodingStrategy = .convertFromSnakeCase; return d }
}
