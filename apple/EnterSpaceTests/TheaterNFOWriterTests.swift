//
//  TheaterNFOWriterTests.swift
//  EnterSpaceTests
//
//  NFO files built from TMDB data must read back, through the reader the
//  scanner uses, as the same title, year, genres and ids; that round trip is
//  what makes a correction survive a library rebuild.
//

import XCTest
@testable import EnterSpace

final class TheaterNFOWriterTests: XCTestCase {

    private func decode<T: Decodable>(_ json: String) throws -> T {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return try decoder.decode(T.self, from: Data(json.utf8))
    }

    private func movie() throws -> TMDBMovieDetails {
        try decode(TheaterJSON.movie(id: 550, title: "Fight & Club <1999>", year: 1999, genres: [(18, "Drama"), (53, "Thriller")]))
    }

    func testMovieRoundTripsThroughTheReader() throws {
        var details = try movie()
        details.imdbId = "tt0137523"
        let xml = TheaterNFOWriter.movie(details)
        let meta = try XCTUnwrap(NFOReader.read(xml))
        XCTAssertEqual(meta.kind, .movie)
        XCTAssertEqual(meta.title, "Fight & Club <1999>", "markup characters survive escaping")
        XCTAssertEqual(meta.year, 1999)
        XCTAssertEqual(meta.genres, ["Drama", "Thriller"])
        XCTAssertEqual(meta.tmdbID, 550)
        XCTAssertEqual(meta.imdbID, "tt0137523")
        XCTAssertTrue(meta.plot?.contains("About") ?? false)
    }

    func testCastIsListedInOrderAndCapped() throws {
        let people = (0..<20).map { "{\"id\":\($0),\"name\":\"Actor \($0)\",\"character\":\"Role \($0)\",\"order\":\($0)}" }.joined(separator: ",")
        let details: TMDBMovieDetails = try decode(
            "{\"id\":1,\"title\":\"T\",\"release_date\":\"2001-01-01\",\"credits\":{\"cast\":[\(people)],\"crew\":[{\"id\":99,\"name\":\"A Director\",\"job\":\"Director\"},{\"id\":98,\"name\":\"A Grip\",\"job\":\"Grip\"}]}}")
        let xml = TheaterNFOWriter.movie(details)
        XCTAssertEqual(xml.components(separatedBy: "<actor>").count - 1, TheaterNFOWriter.castLimit)
        XCTAssertTrue(xml.contains("<name>Actor 0</name>"))
        XCTAssertFalse(xml.contains("Actor 15"))
        XCTAssertTrue(xml.contains("<director>A Director</director>"))
        XCTAssertFalse(xml.contains("A Grip"))
    }

    func testShowAndEpisodeNFOs() throws {
        let show: TMDBTVDetails = try decode(TheaterJSON.show(id: 1396, name: "Some Show", year: 2008, seasons: 5))
        let showMeta = try XCTUnwrap(NFOReader.read(TheaterNFOWriter.tvShow(show)))
        XCTAssertEqual(showMeta.kind, .tvshow)
        XCTAssertEqual(showMeta.title, "Some Show")
        XCTAssertEqual(showMeta.tmdbID, 1396)

        let season: TMDBSeason = try decode(TheaterJSON.season(2, episodes: 3))
        let two = Array((season.episodes ?? []).prefix(2))
        let xml = TheaterNFOWriter.episodes(two, showTitle: "Some Show", showID: 1396)
        let all = NFOReader.readAll(Data(xml.utf8))
        XCTAssertEqual(all.count, 2, "a two-episode rip gets one episodedetails per episode")
        XCTAssertEqual(all.map(\.episode), [1, 2])
        XCTAssertEqual(all.map(\.season), [2, 2])
        XCTAssertEqual(all.first?.title, "Episode 1")
    }

    func testControlCharactersAreDroppedSoTheFileStaysValidXML() throws {
        var details = try movie()
        details.overview = "Line one\u{0}\u{8} and\nline two"
        let xml = TheaterNFOWriter.movie(details)
        XCTAssertFalse(xml.unicodeScalars.contains { $0.value < 0x20 && $0 != "\n" && $0 != "\t" && $0 != "\r" })
        XCTAssertNotNil(NFOReader.read(xml))
    }

    func testSidecarAndShowFolderPlacement() {
        XCTAssertEqual(TheaterNFOWriter.sidecarPath(forMediaAt: "Movies/Heat (1995)/Heat.mkv"), "Movies/Heat (1995)/Heat.nfo")
        XCTAssertEqual(TheaterNFOWriter.showNFOPath(forEpisodeAt: "TV/Show/Season 2/S02E01.mkv"), "TV/Show/tvshow.nfo")
        XCTAssertEqual(TheaterNFOWriter.showNFOPath(forEpisodeAt: "TV/Show/S02E01.mkv"), "TV/Show/tvshow.nfo")
        XCTAssertEqual(TheaterNFOWriter.showNFOPath(forEpisodeAt: "TV/Show/Specials/x.mkv"), "TV/Show/tvshow.nfo")
        XCTAssertEqual(TheaterNFOWriter.showNFOPath(forEpisodeAt: "x.mkv"), "tvshow.nfo")
    }
}
