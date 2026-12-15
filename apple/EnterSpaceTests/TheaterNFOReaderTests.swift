//
//  TheaterNFOReaderTests.swift
//  EnterSpaceTests
//
//  Fixture-based tests for NFOReader: well-formed Kodi/Jellyfin movie,
//  tvshow, and episodedetails documents, plus the hostile real-world
//  shapes — trailing URLs, concatenated multi-episode roots, junk-only
//  stub files, and malformed XML.
//

import XCTest
@testable import EnterSpace

final class TheaterNFOReaderTests: XCTestCase {

    // MARK: - Movie

    private let movieNFO = """
    <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
    <movie>
        <title>Fight Club</title>
        <sorttitle>Fight Club</sorttitle>
        <year>1999</year>
        <plot>An insomniac office worker and a devil-may-care soap maker form an underground fight club.</plot>
        <genre>Drama</genre>
        <genre>Thriller</genre>
        <uniqueid type="imdb">tt0137523</uniqueid>
        <uniqueid type="tmdb" default="true">550</uniqueid>
        <set>
            <title>Some Collection</title>
        </set>
        <ratings>
            <rating name="imdb" max="10" default="true">
                <value>8.8</value>
                <votes>2000000</votes>
            </rating>
        </ratings>
        <actor>
            <name>Brad Pitt</name>
            <role>Tyler Durden</role>
            <thumb>https://image.tmdb.org/t/p/original/actor.jpg</thumb>
        </actor>
        <thumb aspect="poster">https://image.tmdb.org/t/p/original/pB8BM7pdSp6B6Ih7QZ4DrQ3PmJK.jpg</thumb>
        <fanart>
            <thumb>https://image.tmdb.org/t/p/original/hZkgoQYus5vegHoetLkCJzb17zJ.jpg</thumb>
        </fanart>
    </movie>
    """

    func testMovieNFO() throws {
        let meta = try XCTUnwrap(NFOReader.read(movieNFO))
        XCTAssertEqual(meta.kind, .movie)
        XCTAssertEqual(meta.title, "Fight Club")
        XCTAssertEqual(meta.year, 1999)
        XCTAssertEqual(meta.genres, ["Drama", "Thriller"])
        XCTAssertEqual(meta.imdbID, "tt0137523")
        XCTAssertEqual(meta.tmdbID, 550)
        XCTAssertTrue(meta.plot?.contains("underground fight club") ?? false)
        // The <set>'s <title> and the actor's <name>/<thumb> must NOT leak
        // into the top-level fields.
        XCTAssertEqual(meta.posterRefs, ["https://image.tmdb.org/t/p/original/pB8BM7pdSp6B6Ih7QZ4DrQ3PmJK.jpg"])
        XCTAssertEqual(meta.fanartRefs, ["https://image.tmdb.org/t/p/original/hZkgoQYus5vegHoetLkCJzb17zJ.jpg"])
    }

    func testMovieNFOWithLegacyIDElement() throws {
        let nfo = """
        <movie>
            <title>The Matrix</title>
            <year>1999</year>
            <id>tt0133093</id>
        </movie>
        """
        let meta = try XCTUnwrap(NFOReader.read(nfo))
        XCTAssertEqual(meta.imdbID, "tt0133093")
        XCTAssertNil(meta.tmdbID)
    }

    func testMovieNFOSlashSeparatedGenres() throws {
        let nfo = """
        <movie>
            <title>Die Hard</title>
            <genre>Action / Thriller</genre>
        </movie>
        """
        let meta = try XCTUnwrap(NFOReader.read(nfo))
        XCTAssertEqual(meta.genres, ["Action", "Thriller"])
    }

    func testMovieNFOCDATAPlot() throws {
        let nfo = """
        <movie>
            <title>Alien</title>
            <plot><![CDATA[In space, no one can hear you scream & that's a problem.]]></plot>
        </movie>
        """
        let meta = try XCTUnwrap(NFOReader.read(nfo))
        XCTAssertTrue(meta.plot?.contains("no one can hear you scream") ?? false)
    }

    // MARK: - TV show

    private let tvshowNFO = """
    <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
    <tvshow>
        <title>Breaking Bad</title>
        <premiered>2008-01-20</premiered>
        <plot>A chemistry teacher diagnosed with cancer turns to making meth.</plot>
        <genre>Drama</genre>
        <genre>Crime</genre>
        <uniqueid type="tvdb">81189</uniqueid>
        <uniqueid type="tmdb" default="true">1396</uniqueid>
        <uniqueid type="imdb">tt0903747</uniqueid>
        <episodeguide>
            <url cache="auth.json">https://api.thetvdb.com/login</url>
        </episodeguide>
        <thumb aspect="poster" season="1" type="season">season01-poster.jpg</thumb>
    </tvshow>
    """

    func testTVShowNFO() throws {
        let meta = try XCTUnwrap(NFOReader.read(tvshowNFO))
        XCTAssertEqual(meta.kind, .tvshow)
        XCTAssertEqual(meta.title, "Breaking Bad")
        // No <year> element — falls back to the premiered date's year.
        XCTAssertEqual(meta.year, 2008)
        XCTAssertEqual(meta.tmdbID, 1396)
        XCTAssertEqual(meta.imdbID, "tt0903747")
        XCTAssertEqual(meta.uniqueIDs["tvdb"], "81189")
        XCTAssertEqual(meta.genres, ["Drama", "Crime"])
    }

    // MARK: - Episode

    private let episodeNFO = """
    <episodedetails>
        <title>Gray Matter</title>
        <season>1</season>
        <episode>5</episode>
        <aired>2008-02-24</aired>
        <plot>Walter reconnects with old friends.</plot>
        <uniqueid type="tmdb" default="true">62089</uniqueid>
    </episodedetails>
    """

    func testEpisodeNFO() throws {
        let meta = try XCTUnwrap(NFOReader.read(episodeNFO))
        XCTAssertEqual(meta.kind, .episode)
        XCTAssertEqual(meta.title, "Gray Matter")
        XCTAssertEqual(meta.season, 1)
        XCTAssertEqual(meta.episode, 5)
        XCTAssertEqual(meta.year, 2008)
        XCTAssertEqual(meta.tmdbID, 62089)
    }

    /// Multi-episode files ship several concatenated <episodedetails>
    /// roots in one file — invalid as a single XML document.
    func testConcatenatedEpisodeDetails() {
        let nfo = """
        <episodedetails>
            <title>Part One</title>
            <season>1</season>
            <episode>1</episode>
        </episodedetails>
        <episodedetails>
            <title>Part Two</title>
            <season>1</season>
            <episode>2</episode>
        </episodedetails>
        """
        let all = NFOReader.readAll(Data(nfo.utf8))
        XCTAssertEqual(all.count, 2)
        XCTAssertEqual(all.map(\.episode), [1, 2])
        XCTAssertEqual(all.map(\.title), ["Part One", "Part Two"])
    }

    // MARK: - Hostile real-world shapes

    /// Kodi tolerates a bare URL appended after the closing root tag.
    func testTrailingJunkAfterXML() throws {
        let nfo = movieNFO + "\nhttps://www.imdb.com/title/tt0137523/\n"
        let meta = try XCTUnwrap(NFOReader.read(nfo))
        XCTAssertEqual(meta.title, "Fight Club")
        XCTAssertEqual(meta.tmdbID, 550)
    }

    /// Stub files that are ONLY a URL still yield the imdb id.
    func testURLOnlyStubFile() throws {
        let meta = try XCTUnwrap(NFOReader.read("https://www.imdb.com/title/tt0137523/"))
        XCTAssertEqual(meta.imdbID, "tt0137523")
    }

    func testTMDBURLOnlyStubFilePicksTVKind() throws {
        let meta = try XCTUnwrap(NFOReader.read("https://www.themoviedb.org/tv/1396-breaking-bad"))
        XCTAssertEqual(meta.tmdbID, 1396)
        XCTAssertEqual(meta.kind, .tvshow)
    }

    func testMalformedXMLWithoutIDsReturnsNothing() {
        XCTAssertNil(NFOReader.read("<movie><title>Broken"))
        XCTAssertNil(NFOReader.read(""))
        XCTAssertNil(NFOReader.read("complete garbage, no ids here"))
    }

    func testEmptyAndOversizedData() {
        XCTAssertTrue(NFOReader.readAll(Data()).isEmpty)
        // Oversized "nfo" (mislabeled media file) is rejected outright.
        let huge = Data(repeating: 0x41, count: 5 * 1024 * 1024)
        XCTAssertTrue(NFOReader.readAll(huge).isEmpty)
    }

    func testMoviesetPrefixDoesNotMatchMovieRoot() throws {
        // "<movieset>" must not be sliced as a "<movie…" block.
        let nfo = """
        <movieset><title>Wrong</title></movieset>
        <movie><title>Right</title></movie>
        """
        let meta = try XCTUnwrap(NFOReader.read(nfo))
        XCTAssertEqual(meta.title, "Right")
    }

    func testUniqueIDDefaultAttributeWins() throws {
        let nfo = """
        <movie>
            <title>Example</title>
            <uniqueid type="tmdb">111</uniqueid>
            <uniqueid type="tmdb" default="true">222</uniqueid>
        </movie>
        """
        let meta = try XCTUnwrap(NFOReader.read(nfo))
        XCTAssertEqual(meta.tmdbID, 222)
    }

    func testLatin1FallbackDecoding() throws {
        let xml = "<movie><title>Am\u{E9}lie</title><year>2001</year></movie>"
        let latin1 = xml.data(using: .isoLatin1)!
        // Not valid UTF-8 (0xE9 alone) — must fall back to Latin-1.
        XCTAssertNil(String(data: latin1, encoding: .utf8))
        let meta = try XCTUnwrap(NFOReader.read(latin1))
        XCTAssertEqual(meta.title, "Amélie")
        XCTAssertEqual(meta.year, 2001)
    }
}
