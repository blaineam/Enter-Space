//
//  TheaterDiscLayoutTests.swift
//  EnterSpaceTests
//
//  Season-set disc rips: one file per disc, several episodes back to back.
//  Covers reading the disc from the name, working out which episodes each
//  disc holds from the running times, finding where each episode starts,
//  and cutting the player down to one episode.
//

import AVFoundation
import XCTest
@testable import EnterSpace

final class TheaterDiscLayoutTests: XCTestCase {

    // MARK: Names

    func testDiscNamesParseAsASeasonDisc() throws {
        let cases: [(String, [String], String, Int, Int)] = [
            ("Chuck Season 1 Disc 2.mp4", [], "Chuck", 1, 2),
            ("Chuck - Season 1 - Disc 2.mp4", [], "Chuck", 1, 2),
            ("Chuck S02D03.mp4", [], "Chuck", 2, 3),
            ("Chuck S2 Disk 3.mp4", [], "Chuck", 2, 3),
            ("Disc 4.mp4", ["Season 3", "Chuck"], "Chuck", 3, 4),
            ("title_t00.mp4", ["Disc 2", "Season 1", "Chuck"], "Chuck", 1, 2),
            // "D" is a disc the way "E" is an episode; spelling is loose.
            ("Chuck S1D1.mp4", [], "Chuck", 1, 1),
            ("Chuck S01D01.mp4", [], "Chuck", 1, 1),
            ("Chuck S1 D2.mp4", [], "Chuck", 1, 2),
            ("Chuck.S01.D03.mp4", [], "Chuck", 1, 3),
            ("Chuck S01 - Disc 2.mp4", [], "Chuck", 1, 2),
            ("Chuck S1 Disc1.mp4", [], "Chuck", 1, 1),
            ("Chuck Season 1 Disc 01.mp4", [], "Chuck", 1, 1),
            ("Chuck Season1Disc2.mp4", [], "Chuck", 1, 2),
            ("Chuck_S02_Disk_04.mp4", [], "Chuck", 2, 4),
            ("Chuck D2.mp4", ["Season 1", "Chuck"], "Chuck", 1, 2),
            ("t00.mp4", ["D1", "S01", "Chuck"], "Chuck", 1, 1),
            // A season and nothing else: the whole season in one file.
            ("Chuck Season 1.mp4", [], "Chuck", 1, 1),
            ("Chuck S03.mp4", [], "Chuck", 3, 1),
        ]
        for (name, hints, title, season, disc) in cases {
            let c = try XCTUnwrap(MediaNameParser.parse(filename: name, directoryHints: hints), name)
            XCTAssertEqual(c.kind, .episode, name)
            XCTAssertEqual(c.title, title, name)
            XCTAssertEqual(c.season, season, name)
            XCTAssertEqual(c.disc, disc, name)
            XCTAssertEqual(c.episodes, [], name)
        }
    }

    func testDiscWithoutASeasonAndOrdinaryEpisodesAreNotDiscs() throws {
        // A movie's second disc is not a season set.
        let movie = try XCTUnwrap(MediaNameParser.parse(filename: "The Abyss Disc 2.mp4"))
        XCTAssertEqual(movie.kind, .movie)
        XCTAssertNil(movie.disc)
        for name in ["Ocean's 11.mp4", "Ocean's Eleven (2001).mp4", "Apollo 13.mp4", "R2-D2 Story.mp4"] {
            let c = try XCTUnwrap(MediaNameParser.parse(filename: name), name)
            XCTAssertNil(c.disc, name)
        }
        let episode = try XCTUnwrap(MediaNameParser.parse(filename: "Chuck S01E04.mp4"))
        XCTAssertEqual(episode.episodes, [4])
        XCTAssertNil(episode.disc)
        let multi = try XCTUnwrap(MediaNameParser.parse(filename: "Chuck S01E01-E02.mkv"))
        XCTAssertEqual(multi.episodes, [1, 2])
        XCTAssertNil(multi.disc)
    }

    // MARK: Which episodes each disc holds

    private func episodes(_ minutes: [Double]) -> [TheaterDiscLayout.Episode] {
        minutes.enumerated().map { .init(number: $0.offset + 1, runtime: $0.element * 60) }
    }

    /// The disc's real running time: the episodes' real lengths, which run
    /// a little over TMDB's whole-minute runtimes.
    private func disc(_ n: Int, _ eps: ClosedRange<Int>, _ minutes: [Double], stretch: Double = 1.03) -> TheaterDiscLayout.Disc {
        .init(key: "d\(n)", number: n, duration: eps.map { minutes[$0 - 1] * 60 }.reduce(0, +) * stretch)
    }

    func testDiscsTakeAsManyEpisodesAsFitInOrder() {
        let minutes: [Double] = [22, 21, 22, 23, 22, 22, 21, 22, 22, 23, 22, 21, 22]
        let discs = [disc(1, 1...4, minutes), disc(2, 5...8, minutes), disc(3, 9...13, minutes)]
        let result = TheaterDiscLayout.assignEpisodes(discs: discs.shuffled(), episodes: episodes(minutes))
        XCTAssertEqual(result["d1"], [1, 2, 3, 4])
        XCTAssertEqual(result["d2"], [5, 6, 7, 8])
        XCTAssertEqual(result["d3"], [9, 10, 11, 12, 13])
    }

    func testHourLongEpisodesWithRuntimesShortOfTheDiscs() {
        let minutes = Array(repeating: 43.0, count: 22)
        let discs = [disc(1, 1...4, minutes, stretch: 1.06), disc(2, 5...8, minutes, stretch: 0.95),
                     disc(3, 9...12, minutes), disc(4, 13...16, minutes),
                     disc(5, 17...19, minutes), disc(6, 20...22, minutes)]
        let result = TheaterDiscLayout.assignEpisodes(discs: discs, episodes: episodes(minutes))
        XCTAssertEqual(result["d5"], [17, 18, 19])
        XCTAssertEqual(result["d6"], [20, 21, 22])
    }

    func testABonusDiscIsLeftUnsplitAndDoesNotMoveTheOthers() {
        let minutes = Array(repeating: 22.0, count: 8)
        var discs = [disc(1, 1...4, minutes), disc(2, 5...8, minutes)]
        discs.append(.init(key: "d3", number: 3, duration: 37 * 60))   // extras
        let result = TheaterDiscLayout.assignEpisodes(discs: discs, episodes: episodes(minutes))
        XCTAssertEqual(result["d1"], [1, 2, 3, 4])
        XCTAssertEqual(result["d2"], [5, 6, 7, 8])
        XCTAssertNil(result["d3"])
    }

    func testAMissingDiscSkipsWhatItHeld() {
        let minutes = Array(repeating: 22.0, count: 12)
        let result = TheaterDiscLayout.assignEpisodes(
            discs: [disc(1, 1...4, minutes), disc(3, 9...12, minutes)], episodes: episodes(minutes))
        XCTAssertEqual(result["d1"], [1, 2, 3, 4])
        XCTAssertEqual(result["d3"], [9, 10, 11, 12])
        // Without disc 1, disc 2 still starts where a disc 1 would end.
        XCTAssertEqual(TheaterDiscLayout.assignEpisodes(
            discs: [disc(2, 5...8, minutes)], episodes: episodes(minutes))["d2"], [5, 6, 7, 8])
    }

    func testALongEpisodeFileHoldsItsEpisodeAndTheNextOnes() {
        let minutes = Array(repeating: 22.0, count: 10)
        // Named E05 but runs as long as three episodes.
        let run = TheaterDiscLayout.episodesStarting(at: 5, duration: 66 * 60 * 1.04,
                                                     episodes: episodes(minutes))
        XCTAssertEqual(run, [5, 6, 7])
        // About one episode long: nothing to split.
        XCTAssertNil(TheaterDiscLayout.episodesStarting(at: 5, duration: 23 * 60, episodes: episodes(minutes)))
        // Fits no whole number of episodes.
        XCTAssertNil(TheaterDiscLayout.episodesStarting(at: 5, duration: 55 * 60, episodes: episodes(minutes)))
    }

    func testOrdinaryAndSplittableFiles() {
        let plain = TheaterSplittableFile(remote: "r", fullPath: "a", size: 1, season: 1, disc: nil, episodes: [3])
        let disc = TheaterSplittableFile(remote: "r", fullPath: "b", size: 1, season: 1, disc: 2, episodes: [])
        let multi = TheaterSplittableFile(remote: "r", fullPath: "c", size: 1, season: 1, disc: nil, episodes: [1, 2])
        XCTAssertTrue(plain.isOrdinary)
        XCTAssertFalse(disc.isOrdinary)
        XCTAssertFalse(multi.isOrdinary)
        // A season is measured again when its files change.
        let before = TheaterLibrary.lengthCheckSignature(showID: "s", season: 1, files: [plain])
        var bigger = plain
        bigger.size = 2
        XCTAssertNotEqual(before, TheaterLibrary.lengthCheckSignature(showID: "s", season: 1, files: [bigger]))
    }

    // MARK: Where each episode starts

    func testExpectedBoundariesStretchRuntimesToTheFile() {
        let b = TheaterDiscLayout.expectedBoundaries(duration: 4400, runtimes: [1000, 1000, 1000, 1000])
        XCTAssertEqual(b, [1100, 2200, 3300])
        // No runtimes at all: equal parts.
        XCTAssertEqual(TheaterDiscLayout.expectedBoundaries(duration: 300, runtimes: [0, 0, 0]), [100, 200])
    }

    func testChaptersSnapToTheNearestEpisodeStart() {
        // Six chapters an episode, episodes really starting at 1312 and 2650.
        let chapters: [Double] = [200, 450, 700, 900, 1100, 1312, 1500, 1800, 2100, 2300, 2500, 2650, 2900]
        let snapped = TheaterDiscLayout.snap(expected: [1330, 2640], to: chapters, window: 90)
        XCTAssertEqual(snapped, [1312, 2650])
        XCTAssertEqual(TheaterDiscLayout.snap(expected: [1330], to: [600, 2000], window: 90), [nil])
    }

    func testBoundaryIsTheSilenceNearestTheExpectedStart() {
        let silences: [ClosedRange<Double>] = [1201...1201.4, 1318...1319.2, 1500...1502]
        let picked = TheaterDiscLayout.pickBoundary(expected: 1330, silences: silences, window: 120)
        XCTAssertEqual(try XCTUnwrap(picked), 1318.95, accuracy: 0.01)
        XCTAssertNil(TheaterDiscLayout.pickBoundary(expected: 1330, silences: [1600...1601], window: 120))
    }

    func testSilentRunsFromLevels() {
        let levels: [Float] = [0.2, 0.2, 0.001, 0.001, 0.001, 0.001, 0.001, 0.001, 0.3, 0.001, 0.2]
        let runs = TheaterDiscLayout.silentRuns(levels: levels, frameSeconds: 0.05, startTime: 100,
                                                minimumLength: 0.25)
        XCTAssertEqual(runs.count, 1)
        XCTAssertEqual(runs[0].lowerBound, 100.1, accuracy: 0.001)
        XCTAssertEqual(runs[0].upperBound, 100.4, accuracy: 0.001)
    }

    func testSegmentsAndRows() {
        let segments = TheaterDiscLayout.segments(episodes: [5, 6, 7], duration: 3900, boundaries: [1300, 2610])
        XCTAssertEqual(segments, [.init(episode: 5, start: 0, end: 1300),
                                  .init(episode: 6, start: 1300, end: 2610),
                                  .init(episode: 7, start: 2610, end: 3900)])
        let disc = TheaterEpisodeFile(season: 1, episode: nil, remote: "r", fullPath: "Chuck/S1D2.mp4",
                                      fileSize: 9, disc: 2)
        XCTAssertTrue(disc.isUnsplitDisc)
        let rows = TheaterDiscLayout.files(for: disc, segments: segments)
        XCTAssertEqual(rows.map(\.episode), [5, 6, 7])
        XCTAssertEqual(Set(rows.map(\.id)).count, 3, "each episode row needs its own id")
        // Downloading the season stores the disc once.
        XCTAssertEqual(TheaterOfflineMedia.uniqueFiles(rows).count, 1)

        // Each episode keeps its own place, matched or not.
        let matched = rows.map { TheaterPlayItem.episode($0, showTitle: "Chuck", tmdbID: 1404) }
        let unmatched = rows.map { TheaterPlayItem.episode($0, showTitle: "Chuck", tmdbID: nil) }
        XCTAssertEqual(Set(matched.flatMap(\.watchIDs)).count, 6)
        XCTAssertEqual(Set(unmatched.map(\.id)).count, 3)
        XCTAssertEqual(matched[1].segment, 1300...2610)
    }

    func testAPeersSplitReplacesAnUnsplitDisc() {
        let unsplit = TheaterEpisodeFile(season: 1, episode: nil, remote: "r", fullPath: "S1D1.mp4", disc: 1)
        let other = TheaterEpisodeFile(season: 1, episode: 9, remote: "r", fullPath: "e9.mp4")
        let split = TheaterDiscLayout.files(for: unsplit, segments: [.init(episode: 1, start: 0, end: 10),
                                                                    .init(episode: 2, start: 10, end: 20)])
        let adopted = TheaterDiscLayout.adoptingSplits([unsplit, other], from: split)
        XCTAssertEqual(adopted.map(\.episode), [1, 2, 9])
        XCTAssertEqual(TheaterDiscLayout.adoptingSplits(split, from: [unsplit]), split)
    }

    // MARK: Real media

    func testSilenceIsFoundInRealAudio() async throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("disc-\(UUID().uuidString).m4a")
        defer { try? FileManager.default.removeItem(at: url) }
        try writeToneSilenceTone(to: url)
        let asset = AVURLAsset(url: url)
        let found = await TheaterDiscProbe.silences(in: asset, from: 0, to: 7)
        let runs = try XCTUnwrap(found)
        let gap = try XCTUnwrap(runs.first { $0.upperBound - $0.lowerBound > 0.5 })
        XCTAssertEqual(gap.lowerBound, 3, accuracy: 0.15)
        XCTAssertEqual(gap.upperBound, 4, accuracy: 0.15)
        let start = TheaterDiscLayout.pickBoundary(expected: 3.6, silences: runs, window: 2)
        XCTAssertEqual(try XCTUnwrap(start), 3.75, accuracy: 0.2)
    }

    func testPlayerIsCutDownToTheEpisode() async throws {
        let url = try await makeVideo(seconds: 10)
        defer { try? FileManager.default.removeItem(at: url) }
        let asset = AVURLAsset(url: url)
        let probed = await TheaterDiscProbe.info(of: asset)
        let info = try XCTUnwrap(probed)
        XCTAssertEqual(info.duration, 10.5, accuracy: 0.2)   // last frame lasts 0.5 s
        let cut = await TheaterSubtitleComposition.prepare(asset, segment: 3...7)
        let prepared = try XCTUnwrap(cut)
        XCTAssertEqual(prepared.composition.duration.seconds, 4, accuracy: 0.1)
        let track = try XCTUnwrap(prepared.composition.tracks(withMediaType: .video).first)
        XCTAssertEqual(track.timeRange.start.seconds, 0, accuracy: 0.01)
        // No cut and no subtitles: the file plays as it is.
        let plain = await TheaterSubtitleComposition.prepare(asset)
        XCTAssertNil(plain)
    }

    /// 3 s of tone, 1 s of silence, 3 s of tone. The file is closed (and
    /// so finished) when this returns.
    private func writeToneSilenceTone(to url: URL) throws {
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 44_100, channels: 2))
        let file = try AVAudioFile(forWriting: url, settings: [
            AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 44_100, AVNumberOfChannelsKey: 2,
        ])
        // 3 s of tone, 1 s of silence, 3 s of tone.
        for (seconds, loud) in [(3.0, true), (1.0, false), (3.0, true)] {
            let frames = AVAudioFrameCount(seconds * 44_100)
            let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames))
            buffer.frameLength = frames
            for ch in 0..<2 {
                let data = buffer.floatChannelData![ch]
                for i in 0..<Int(frames) {
                    data[i] = loud ? 0.4 * sin(Float(i) * 2 * .pi * 440 / 44_100) : 0
                }
            }
            try file.write(from: buffer)
        }
    }

    /// A small silent H.264 video, `seconds` long.
    private func makeVideo(seconds: Int) async throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("disc-\(UUID().uuidString).mp4")
        let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: 64, AVVideoHeightKey: 64,
        ])
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: 64, kCVPixelBufferHeightKey as String: 64,
        ])
        writer.add(input)
        XCTAssertTrue(writer.startWriting())
        writer.startSession(atSourceTime: .zero)
        for frame in 0...(seconds * 2) {
            while !input.isReadyForMoreMediaData { try await Task.sleep(nanoseconds: 5_000_000) }
            var buffer: CVPixelBuffer?
            CVPixelBufferCreate(nil, 64, 64, kCVPixelFormatType_32BGRA, nil, &buffer)
            let pixels = try XCTUnwrap(buffer)
            adaptor.append(pixels, withPresentationTime: CMTime(value: CMTimeValue(frame), timescale: 2))
        }
        input.markAsFinished()
        await writer.finishWriting()
        XCTAssertEqual(writer.status, .completed)
        return url
    }
}

// MARK: - A real library's discs

/// Names and disc sizes from a real library of season-set rips (Chuck, The
/// Big Bang Theory, Scrubs, Quantum Leap, Get Smart…), and TMDB's runtimes
/// for those seasons. The running times are the disc sizes scaled to the
/// season: within a set the bitrate is about the same disc to disc.
extension TheaterDiscLayoutTests {

    private struct Expected {
        var title: String
        var season: Int
        var disc: Int?
        var part: Int? = nil
        var episodes: [Int] = []
        var name: String? = nil
    }

    func testRippersNamesFromARealLibrary() throws {
        let bbt = ["The Big Bang Theory"]
        let cases: [(String, [String], Expected)] = [
            // A running disc count in front isn't the disc, nor the title.
            ("D19_THE_BIG_BANG_THEORY_S6_D3.Title1.2023.12.7.mp4", ["Season 6"] + bbt,
             .init(title: "THE BIG BANG THEORY", season: 6, disc: 3, part: 1)),
            ("THE_BIG_BANG_THEORY_S2_D2.Title1.2023.10.15.m4v", ["Season 2"] + bbt,
             .init(title: "THE BIG BANG THEORY", season: 2, disc: 2, part: 1)),
            // The volume label ran out before the disc number.
            ("THE_BIG_BANG_THEORY_SEASON_1_DIS.Title1.2023.10.14.mp4", ["Season 1"] + bbt,
             .init(title: "THE BIG BANG THEORY", season: 1, disc: 0, part: 1)),
            ("THE_BIG_BANG_THEORY_SEASON_1_DISc 2.mp4", ["Season 1"] + bbt,
             .init(title: "THE BIG BANG THEORY", season: 1, disc: 2)),
            ("Scrubs S5 Disc.mp4", ["Scrubs"], .init(title: "Scrubs", season: 5, disc: 0)),
            ("CHUCK SEASON 1 D1.mp4", ["Chuck Series"], .init(title: "CHUCK", season: 1, disc: 1)),
            ("PUSHING DAISIES SEASON2D3.mp4", [], .init(title: "PUSHING DAISIES", season: 2, disc: 3)),
            ("SCRUBS S1DISC1.mp4", [], .init(title: "SCRUBS", season: 1, disc: 1)),
            ("CHINA BEACH S2D5.mp4", [], .init(title: "CHINA BEACH", season: 2, disc: 5)),
            // One file per title of the disc, or per side.
            ("SCRUBS  S8 D2.Title79.mp4", [], .init(title: "SCRUBS", season: 8, disc: 2, part: 79)),
            ("Scrubs_S5 Disc1_DES.Title10.mp4", [], .init(title: "Scrubs", season: 5, disc: 1, part: 10)),
            ("GREATEST AMERICAN HERO S2D1.Title3.mp4", [],
             .init(title: "GREATEST AMERICAN HERO", season: 2, disc: 1, part: 3)),
            ("QUANTUM LEAP S2D1A.mp4", [], .init(title: "QUANTUM LEAP", season: 2, disc: 1, part: 1)),
            ("QUANTUM LEAP S2D1B.mp4", [], .init(title: "QUANTUM LEAP", season: 2, disc: 1, part: 2)),
            // The episode named after the disc: by number, else by name.
            ("GET_SMART_S4_D2 Ep. 13 Schwartz's Island.mp4", [],
             .init(title: "GET SMART", season: 4, disc: nil, episodes: [13], name: "Schwartz's Island")),
            ("GET_SMART_S4_D2 ERp. 14 One Nation Invisible.mp4", [],
             .init(title: "GET SMART", season: 4, disc: nil, episodes: [14], name: "One Nation Invisible")),
            ("GET_SMART_SEASON1_DISC2 Too Many Chiefs.mp4", [],
             .init(title: "GET SMART", season: 1, disc: 2, name: "Too Many Chiefs")),
            ("Quantum Leap - S1D1 Genesis (1 and 2).mp4", [],
             .init(title: "Quantum Leap", season: 1, disc: 1, name: "Genesis (1 and 2)")),
            // A bonus disc: extras, listed with its season.
            ("D37_THE_BIG_BANG_THEORY_S12_BONU.Title1.2023.12.9.mp4", ["Bonus Disc"] + bbt,
             .init(title: "THE BIG BANG THEORY", season: 12, disc: nil, name: "Bonus")),
            // "Season 5" in front of the marker isn't part of the show's name.
            ("Scrubs Season 5 - S05E10 - Her Story II.mp4", [],
             .init(title: "Scrubs", season: 5, disc: nil, episodes: [10], name: "Her Story II")),
        ]
        for (file, hints, want) in cases {
            let c = try XCTUnwrap(MediaNameParser.parse(filename: file, directoryHints: hints), file)
            XCTAssertEqual(c.kind, .episode, file)
            XCTAssertEqual(c.title, want.title, file)
            XCTAssertEqual(c.season, want.season, file)
            XCTAssertEqual(c.disc, want.disc, file)
            XCTAssertEqual(c.part, want.part, file)
            XCTAssertEqual(c.episodes, want.episodes, file)
            XCTAssertEqual(c.episodeTitle, want.name, file)
        }
    }

    /// Discs whose running times are `sizes` scaled so the set runs `fill`
    /// of the season's summed runtimes.
    private func discs(sizes: [Double], minutes: [Double], fill: Double) -> [TheaterDiscLayout.Disc] {
        let total = minutes.reduce(0, +) * 60 * fill
        let sum = sizes.reduce(0, +)
        return sizes.enumerated().map { i, size in
            .init(key: "d\(i + 1)", number: i + 1, duration: size / sum * total)
        }
    }

    func testChuckSeasonOne() {
        // TMDB: Chuck season 1. Discs of 1.90, 1.39, 1.42 and 1.41 GB.
        let minutes: [Double] = [44, 43, 44, 44, 44, 42, 43, 44, 44, 43, 43, 44, 43]
        let result = TheaterDiscLayout.assignEpisodes(
            discs: discs(sizes: [1.90, 1.39, 1.42, 1.41], minutes: minutes, fill: 0.99),
            episodes: episodes(minutes))
        XCTAssertEqual(result["d1"], [1, 2, 3, 4])
        XCTAssertEqual(result["d2"], [5, 6, 7])
        XCTAssertEqual(result["d3"], [8, 9, 10])
        XCTAssertEqual(result["d4"], [11, 12, 13])
    }

    func testChuckSeasonTwoEndsOnAHalfDisc() {
        let minutes = Array(repeating: 43.0, count: 22)
        let result = TheaterDiscLayout.assignEpisodes(
            discs: discs(sizes: [1.90, 1.88, 1.89, 1.89, 1.89, 0.94], minutes: minutes, fill: 1.01),
            episodes: episodes(minutes))
        XCTAssertEqual(result["d1"], [1, 2, 3, 4])
        XCTAssertEqual(result["d5"], [17, 18, 19, 20])
        XCTAssertEqual(result["d6"], [21, 22])
    }

    func testEightSitcomEpisodesADiscThatRunShortOfTMDB() {
        // TMDB: The Big Bang Theory season 6, 19–21 minutes an episode. The
        // discs play about 9% shorter than that (shorter cuts, PAL speed):
        // by the runtimes alone each disc would look like 7 episodes.
        let minutes: [Double] = [21, 21, 19, 21, 21, 21, 21, 21, 20, 21, 21, 21,
                                 21, 20, 21, 21, 19, 20, 20, 19, 20, 21, 21, 20]
        let result = TheaterDiscLayout.assignEpisodes(
            discs: discs(sizes: [2.28, 2.25, 2.17], minutes: minutes, fill: 0.91),
            episodes: episodes(minutes))
        XCTAssertEqual(result["d1"], Array(1...8))
        XCTAssertEqual(result["d2"], Array(9...16))
        XCTAssertEqual(result["d3"], Array(17...24))
    }

    func testADiscRippedAsOneFilePerTitle() {
        // Greatest American Hero season 1: the two-hour pilot on disc 1,
        // disc 2 ripped title by title with a short extra as title 5.
        let minutes: [Double] = [94, 47, 47, 47, 47, 47, 47, 47]
        let units: [TheaterDiscLayout.Disc] = [
            .init(key: "d1", number: 1, duration: 93 * 60),
            .init(key: "t3", number: 2, part: 3, duration: 46 * 60),
            .init(key: "t1", number: 2, part: 1, duration: 46.5 * 60),
            .init(key: "t2", number: 2, part: 2, duration: 46 * 60),
            .init(key: "t4", number: 2, part: 4, duration: 46.5 * 60),
            .init(key: "t5", number: 2, part: 5, duration: 19 * 60),
        ]
        let result = TheaterDiscLayout.assignEpisodes(discs: units, episodes: episodes(minutes))
        XCTAssertEqual(result["d1"], [1])
        XCTAssertEqual(result["t1"], [2])
        XCTAssertEqual(result["t2"], [3])
        XCTAssertEqual(result["t3"], [4])
        XCTAssertEqual(result["t4"], [5])
        XCTAssertNil(result["t5"])
    }

    func testADiscWhoseNumberWasLostGoesWhereItFits() {
        let minutes = Array(repeating: 22.0, count: 16)
        var units = [disc(1, 1...4, minutes), disc(3, 9...12, minutes)]
        units.append(.init(key: "lost", number: 0, duration: 88 * 60 * 1.02))
        var result = TheaterDiscLayout.assignEpisodes(discs: units, episodes: episodes(minutes))
        XCTAssertEqual(result["lost"], [5, 6, 7, 8])
        XCTAssertEqual(result["d3"], [9, 10, 11, 12])

        // Two lost ones around a numbered disc 2, told apart by length.
        units = [disc(2, 4...7, minutes),
                 .init(key: "a", number: 0, duration: 66 * 60 * 1.02),
                 .init(key: "b", number: 0, duration: 110 * 60 * 1.02)]
        result = TheaterDiscLayout.assignEpisodes(discs: units, episodes: episodes(Array(minutes.prefix(12))))
        XCTAssertEqual(result["a"], [1, 2, 3])
        XCTAssertEqual(result["d2"], [4, 5, 6, 7])
        XCTAssertEqual(result["b"], [8, 9, 10, 11, 12])
    }

    func testLostDiscNumberings() {
        XCTAssertEqual(TheaterDiscLayout.unknownNumberings(known: [1, 3], count: 1), [[2], [4]])
        // Disc 2 known, three lost: 1, 3, 4 and one past the end.
        XCTAssertEqual(TheaterDiscLayout.unknownNumberings(known: [2], count: 3).count, 24)
        XCTAssertEqual(TheaterDiscLayout.unknownNumberings(known: [], count: 0), [])
        // Too many ways to try: left unsplit.
        XCTAssertEqual(TheaterDiscLayout.unknownNumberings(known: [], count: 7), [])
    }

    func testDiscTitlesMatchedByEpisodeName() {
        let names = [1: "Mr. Big", 2: "Diplomat's Daughter", 3: "Kaos in Control",
                     4: "The Day Smart Turned Chicken", 5: "Washington 4, Indians 3"]
        XCTAssertEqual(TheaterDiscLayout.episode(named: "Mr Big", in: names), 1)
        XCTAssertEqual(TheaterDiscLayout.episode(named: "KAOS IN CONTROL", in: names), 3)
        XCTAssertEqual(TheaterDiscLayout.episode(named: "Washington 4,  Indians 3", in: names), 5)
        XCTAssertNil(TheaterDiscLayout.episode(named: "Our Man in Toyland", in: names))
        XCTAssertEqual(TheaterDiscLayout.episode(named: "Genesis (1 and 2)", in: [1: "Genesis", 2: "How the Tess Was Won"]), 1)
        // Ambiguous: two names inside it.
        XCTAssertNil(TheaterDiscLayout.episode(named: "Smart", in: [1: "Smart, the Assassin", 2: "Smartacus"]))
    }

    func testAQuickCutIsSettledOnlyByChapters() {
        let runtimes: [Int: Double] = [1: 1320, 2: 1320, 3: 1320]
        let plain = TheaterLibrary.quickCut(
            episodes: [1, 2, 3], info: .init(duration: 3960, chapters: []), runtimes: runtimes)
        XCTAssertEqual(plain.segments.map(\.start), [0, 1320, 2640])
        XCTAssertFalse(plain.settled)
        let marked = TheaterLibrary.quickCut(
            episodes: [1, 2, 3], info: .init(duration: 3960, chapters: [400, 1290, 1800, 2700]),
            runtimes: runtimes)
        XCTAssertEqual(marked.segments.map(\.start), [0, 1290, 2700])
        XCTAssertTrue(marked.settled)
    }
}
