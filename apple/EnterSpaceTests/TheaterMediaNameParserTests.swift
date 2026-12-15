//
//  TheaterMediaNameParserTests.swift
//  EnterSpaceTests
//
//  Fixture-driven tests for MediaNameParser: library-style names, ugly
//  scene names, dots-as-spaces, multi-episode files, anime absolute
//  numbering, specials, and directory-hint fallbacks.
//

import XCTest
@testable import EnterSpace

final class TheaterMediaNameParserTests: XCTestCase {

    // MARK: - Movie fixture table

    private struct MovieFixture {
        let filename: String
        let hints: [String]
        let title: String
        let year: Int?
        let edition: String?

        init(_ filename: String, hints: [String] = [], title: String, year: Int?, edition: String? = nil) {
            self.filename = filename
            self.hints = hints
            self.title = title
            self.year = year
            self.edition = edition
        }
    }

    private let movieFixtures: [MovieFixture] = [
        // Library-style "Title (Year)"
        MovieFixture("Up (2009).mkv", title: "Up", year: 2009),
        MovieFixture("Blade Runner 2049 (2017).mp4", title: "Blade Runner 2049", year: 2017),
        MovieFixture("2001 A Space Odyssey (1968).mkv", title: "2001 A Space Odyssey", year: 1968),
        MovieFixture("It (2017).m4v", title: "It", year: 2017),
        MovieFixture("(500) Days of Summer (2009).mkv", title: "(500) Days of Summer", year: 2009),

        // Scene-style dots-as-spaces with quality/source/codec/group tags
        MovieFixture("Avatar.2009.1080p.BluRay.x264-GRP.mkv", title: "Avatar", year: 2009),
        MovieFixture("Inception.2010.mkv", title: "Inception", year: 2010),
        MovieFixture("Se7en.1995.INTERNAL.1080p.BluRay.x264-MOOVEE.mkv", title: "Se7en", year: 1995),
        MovieFixture("Top.Gun.Maverick.2022.REPACK.2160p.WEB-DL.DDP5.1.Atmos.HEVC-CMRG.mkv",
                     title: "Top Gun Maverick", year: 2022),
        MovieFixture("Spirited.Away.2001.JAPANESE.1080p.BluRay.x265-VXT.mkv",
                     title: "Spirited Away", year: 2001),
        MovieFixture("Kill.Bill.Vol.1.2003.720p.BRRip.XviD-AVENGERS.avi", title: "Kill Bill Vol 1", year: 2003),
        MovieFixture("Parasite.2019.KOREAN.2160p.UHD.BluRay.X265-IAMABLE.mkv", title: "Parasite", year: 2019),

        // Numeric titles vs year disambiguation
        MovieFixture("1917.2019.1080p.BluRay.mkv", title: "1917", year: 2019),
        MovieFixture("Blade.Runner.2049.2017.2160p.WEB-DL.DDP5.1.Atmos.HEVC-CMRG.mkv",
                     title: "Blade Runner 2049", year: 2017),
        MovieFixture("Wonder.Woman.1984.2020.IMAX.1080p.WEBRip.x265-RARBG.mp4",
                     title: "Wonder Woman 1984", year: 2020, edition: "IMAX"),

        // Editions
        MovieFixture("Interstellar (2014) Director's Cut.mkv",
                     title: "Interstellar", year: 2014, edition: "Director's Cut"),
        MovieFixture("The.Matrix.1999.REMASTERED.2160p.UHD.BluRay.x265.10bit.HDR.DTS-HD.MA.5.1-SWTYBLZ.mkv",
                     title: "The Matrix", year: 1999, edition: "Remastered"),
        MovieFixture("Leon.The.Professional.1994.EXTENDED.1080p.BluRay.x264.mkv",
                     title: "Leon The Professional", year: 1994, edition: "Extended"),
        MovieFixture("Aliens.1986.Special.Edition.1080p.mkv",
                     title: "Aliens", year: 1986, edition: "Special Edition"),
        // A leading edition word is TITLE, not an edition tag
        MovieFixture("Uncut Gems (2019).mkv", title: "Uncut Gems", year: 2019),

        // Bracketed year/edition
        MovieFixture("The Thing [1982] [Remastered].mkv", title: "The Thing", year: 1982, edition: "Remastered"),

        // No year at all
        MovieFixture("Home Movie Compilation.mp4", title: "Home Movie Compilation", year: nil),

        // Generic filename → parent directory carries the identity
        MovieFixture("movie.mkv", hints: ["Alien (1979)"], title: "Alien", year: 1979),

        // "Part N" belongs to the title, not an episode marker
        MovieFixture("Harry.Potter.and.the.Deathly.Hallows.Part.2.2011.1080p.mkv",
                     title: "Harry Potter and the Deathly Hallows Part 2", year: 2011),

        // Underscores as separators
        MovieFixture("The_Grand_Budapest_Hotel_2014_1080p.mkv", title: "The Grand Budapest Hotel", year: 2014),
    ]

    func testMovieFixtures() {
        for fixture in movieFixtures {
            guard let candidate = MediaNameParser.parse(filename: fixture.filename,
                                                        directoryHints: fixture.hints) else {
                XCTFail("Expected a candidate for \(fixture.filename)")
                continue
            }
            XCTAssertEqual(candidate.kind, .movie, fixture.filename)
            XCTAssertEqual(candidate.title, fixture.title, fixture.filename)
            XCTAssertEqual(candidate.year, fixture.year, fixture.filename)
            XCTAssertEqual(candidate.edition, fixture.edition, fixture.filename)
            XCTAssertTrue(candidate.episodes.isEmpty, fixture.filename)
        }
    }

    // MARK: - Episode fixture table

    private struct EpisodeFixture {
        let filename: String
        let hints: [String]
        let title: String
        let year: Int?
        let season: Int?
        let episodes: [Int]
        let episodeTitle: String?

        init(_ filename: String, hints: [String] = [], title: String, year: Int? = nil,
             season: Int?, episodes: [Int], episodeTitle: String? = nil) {
            self.filename = filename
            self.hints = hints
            self.title = title
            self.year = year
            self.season = season
            self.episodes = episodes
            self.episodeTitle = episodeTitle
        }
    }

    private let episodeFixtures: [EpisodeFixture] = [
        // Library-style "Show - SxxEyy - Name" trees
        EpisodeFixture("Breaking Bad - S01E04 - Cancer Man.mkv",
                       hints: ["Season 01", "Breaking Bad"],
                       title: "Breaking Bad", season: 1, episodes: [4], episodeTitle: "Cancer Man"),
        EpisodeFixture("Avatar - The Last Airbender - S03E20-E21 - Sozin's Comet.mkv",
                       title: "Avatar - The Last Airbender", season: 3, episodes: [20, 21],
                       episodeTitle: "Sozin's Comet"),
        EpisodeFixture("Fargo (2014) - S01E01 - The Crocodile's Dilemma.mkv",
                       title: "Fargo", year: 2014, season: 1, episodes: [1],
                       episodeTitle: "The Crocodile's Dilemma"),

        // Scene-style
        EpisodeFixture("Breaking.Bad.S01E04.720p.HDTV.x264-CTU.mkv",
                       title: "Breaking Bad", season: 1, episodes: [4]),
        EpisodeFixture("Doctor.Who.2005.S04E12.720p.HDTV.mkv",
                       title: "Doctor Who", year: 2005, season: 4, episodes: [12]),
        EpisodeFixture("The.100.S02E08.720p.HDTV.x264-KILLERS.mkv",
                       title: "The 100", season: 2, episodes: [8]),
        EpisodeFixture("The.4400.S01E01.WEB-DL.mkv",
                       title: "The 4400", season: 1, episodes: [1]),
        EpisodeFixture("mr.robot.s01e01.720p.hdtv.x264-killers.mkv",
                       title: "mr robot", season: 1, episodes: [1]),

        // Multi-episode files, every notation
        EpisodeFixture("The.Office.US.S05E12E13.1080p.WEB-DL.mkv",
                       title: "The Office US", season: 5, episodes: [12, 13]),
        EpisodeFixture("Show.S01E01-E02.mkv", title: "Show", season: 1, episodes: [1, 2]),
        EpisodeFixture("Show S01E01-02.mkv", title: "Show", season: 1, episodes: [1, 2]),
        EpisodeFixture("Show.S01E01-S01E02.mkv", title: "Show", season: 1, episodes: [1, 2]),
        EpisodeFixture("Show.1x01-1x02.mkv", title: "Show", season: 1, episodes: [1, 2]),

        // NxNN notation
        EpisodeFixture("Firefly - 1x04 - Shindig.mkv",
                       title: "Firefly", season: 1, episodes: [4], episodeTitle: "Shindig"),
        EpisodeFixture("Buffy.the.Vampire.Slayer.3x09.720p.mkv",
                       title: "Buffy the Vampire Slayer", season: 3, episodes: [9]),

        // Spelled out
        EpisodeFixture("The Wire - Season 3 Episode 8 - Moral Midgetry.mkv",
                       title: "The Wire", season: 3, episodes: [8], episodeTitle: "Moral Midgetry"),

        // Specials (S00)
        EpisodeFixture("Show.Name.S00E03.Special.Name.720p.mkv",
                       title: "Show Name", season: 0, episodes: [3], episodeTitle: "Special Name"),
        EpisodeFixture("Show - E07.mkv", hints: ["Specials", "Show"],
                       title: "Show", season: 0, episodes: [7]),

        // Daily-show year seasons
        EpisodeFixture("The.Daily.Show.S2024E15.720p.WEB.h264.mkv",
                       title: "The Daily Show", season: 2024, episodes: [15]),

        // Anime absolute numbering (season nil = unknown)
        EpisodeFixture("[SubsPlease] Frieren - 04 (1080p) [F02B9CD5].mkv",
                       title: "Frieren", season: nil, episodes: [4]),
        EpisodeFixture("Frieren - Beyond Journey's End - 28 [1080p].mkv",
                       title: "Frieren - Beyond Journey's End", season: nil, episodes: [28]),
        EpisodeFixture("One.Piece.-.1071.[1080p].mkv",
                       title: "One Piece", season: nil, episodes: [1071]),
        EpisodeFixture("[Judas] Anime Show - 04v2 [1080p][HEVC x265 10bit].mkv",
                       title: "Anime Show", season: nil, episodes: [4]),

        // Season directory supplies what the filename lacks
        EpisodeFixture("S02E05.mkv", hints: ["Season 02", "The Wire"],
                       title: "The Wire", season: 2, episodes: [5]),
        EpisodeFixture("04 - The Naming.mkv", hints: ["Season 1", "The Expanse"],
                       title: "The Expanse", season: 1, episodes: [4], episodeTitle: "The Naming"),
        EpisodeFixture("Episode 12.mkv", hints: ["Season 02", "Dark (2017)"],
                       title: "Dark", year: 2017, season: 2, episodes: [12]),
    ]

    func testEpisodeFixtures() {
        for fixture in episodeFixtures {
            guard let candidate = MediaNameParser.parse(filename: fixture.filename,
                                                        directoryHints: fixture.hints) else {
                XCTFail("Expected a candidate for \(fixture.filename)")
                continue
            }
            XCTAssertEqual(candidate.kind, .episode, fixture.filename)
            XCTAssertEqual(candidate.title, fixture.title, fixture.filename)
            XCTAssertEqual(candidate.year, fixture.year, fixture.filename)
            XCTAssertEqual(candidate.season, fixture.season, fixture.filename)
            XCTAssertEqual(candidate.episodes, fixture.episodes, fixture.filename)
            XCTAssertEqual(candidate.episodeTitle, fixture.episodeTitle, fixture.filename)
        }
    }

    // MARK: - Targeted behaviors

    func testSpecialsFlag() {
        let special = MediaNameParser.parse(filename: "Show.S00E03.mkv")
        XCTAssertEqual(special?.isSpecial, true)
        let regular = MediaNameParser.parse(filename: "Show.S01E03.mkv")
        XCTAssertEqual(regular?.isSpecial, false)
        // Unknown season (anime) is NOT a special
        let anime = MediaNameParser.parse(filename: "Show - 03.mkv")
        XCTAssertNil(anime?.season)
        XCTAssertEqual(anime?.isSpecial, false)
    }

    func testDashYearIsMovieNotAnimeEpisode() {
        // A 4-digit dash-number in the year range reads as a movie year.
        let candidate = MediaNameParser.parse(filename: "Show - 2010.mkv")
        XCTAssertEqual(candidate?.kind, .movie)
        XCTAssertEqual(candidate?.title, "Show")
        XCTAssertEqual(candidate?.year, 2010)
    }

    func testResolutionNeverParsesAsYearOrEpisode() {
        let candidate = MediaNameParser.parse(filename: "Some.Documentary.1080p.x264.mkv")
        XCTAssertEqual(candidate?.kind, .movie)
        XCTAssertEqual(candidate?.title, "Some Documentary")
        XCTAssertNil(candidate?.year)

        // 1920x1080 must not read as season 19 / episode 20 / anything
        let dimensioned = MediaNameParser.parse(filename: "Vacation.Video.1920x1080.mp4")
        XCTAssertEqual(dimensioned?.kind, .movie)
    }

    func testUnparseableNameReturnsNil() {
        XCTAssertNil(MediaNameParser.parse(filename: "1080p.mkv"))
        XCTAssertNil(MediaNameParser.parse(filename: ".mkv"))
    }

    func testUnknownExtensionIsNotStripped() {
        // "Show - 04" without a video extension keeps its trailing number.
        let candidate = MediaNameParser.parse(filename: "Show - 04")
        XCTAssertEqual(candidate?.kind, .episode)
        XCTAssertEqual(candidate?.episodes, [4])
    }

    func testMultiEpisodeDoesNotSwallowResolution() {
        // "-720p" after the marker must not extend the episode run.
        let candidate = MediaNameParser.parse(filename: "Show.S01E05-720p.HDTV.mkv")
        XCTAssertEqual(candidate?.episodes, [5])
    }

    func testEpisodeTitleTagStripping() {
        let candidate = MediaNameParser.parse(filename: "Show - S01E04 - Cancer Man 720p HDTV.mkv")
        XCTAssertEqual(candidate?.episodeTitle, "Cancer Man")
    }

    func testNearestSeasonHintWins() {
        let candidate = MediaNameParser.parse(filename: "E03.mkv",
                                              directoryHints: ["Season 04", "Show", "TV"])
        XCTAssertEqual(candidate?.season, 4)
        XCTAssertEqual(candidate?.episodes, [3])
        XCTAssertEqual(candidate?.title, "Show")
    }

    func testCandidateCodableRoundTrip() throws {
        let original = MediaNameParser.parse(filename: "Breaking Bad - S01E04 - Cancer Man.mkv")!
        let data = try JSONEncoder().encode(original)
        let decoded = try JSONDecoder().decode(MediaNameParser.Candidate.self, from: data)
        XCTAssertEqual(decoded, original)
    }
}
