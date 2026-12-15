//
//  TheaterDiscLibraryTests.swift
//  EnterSpaceTests
//
//  Season-set discs through the whole library: scan, TMDB match, the
//  background split, and the show's episode rows. File reads are stubbed
//  with each disc's running time.
//

import XCTest
@testable import EnterSpace

@MainActor
final class TheaterDiscLibraryTests: XCTestCase {

    private var rig: TheaterTestRig!

    override func setUp() async throws {
        try await super.setUp()
        let dead = try XCTUnwrap(HermeticRclone.freeLoopbackPort())
        Rclone.qaRcUrlOverride = URL(string: "http://127.0.0.1:\(dead)/")
        TheaterDefaults.group?.removeObject(forKey: TheaterLibrary.discLayoutsKey)
        TheaterDefaults.group?.removeObject(forKey: TheaterLibrary.refinedLayoutsKey)
    }

    override func tearDown() async throws {
        TheaterLibrary.discProbeForTesting = nil
        if let rig {
            await rig.library.awaitScan()
            await rig.library.awaitDiscLayout()
            rig.tearDown()
        }
        rig = nil
        Rclone.qaRcUrlOverride = nil
        TheaterDefaults.group?.removeObject(forKey: TheaterLibrary.discLayoutsKey)
        TheaterDefaults.group?.removeObject(forKey: TheaterLibrary.refinedLayoutsKey)
        try await super.tearDown()
    }

    private static func season(_ number: Int, minutes: [Int]) -> String {
        let eps = minutes.enumerated().map { i, m in
            "{\"id\":\(number * 100 + i + 1),\"episode_number\":\(i + 1),\"season_number\":\(number),"
                + "\"name\":\"Episode \(i + 1)\",\"runtime\":\(m)}"
        }.joined(separator: ",")
        return "{\"id\":\(number),\"name\":\"Season \(number)\",\"season_number\":\(number),\"episodes\":[\(eps)]}"
    }

    func testChuckDiscsSplitIntoTheirEpisodes() async throws {
        let minutes = [44, 43, 44, 44, 44, 42, 43, 44, 44, 43, 43, 44, 43]
        let sizes: [Int64] = [1_900_000_000, 1_390_000_000, 1_420_000_000, 1_410_000_000]
        let listing = TheaterFakeListing(entries: [TheaterListingEntry(path: "Chuck Series", isDirectory: true)]
            + sizes.enumerated().map { i, size in
                TheaterListingEntry(path: "Chuck Series/CHUCK SEASON 1 D\(i + 1).mp4", size: size,
                                    modified: Date(timeIntervalSince1970: 1_780_000_000))
            })
        rig = TheaterTestRig(listing: listing, standardRoutes: false)
        rig.transport.route("/search/tv", """
            {"page":1,"results":[{"id":1404,"name":"Chuck","first_air_date":"2007-09-24","popularity":40}],\
            "total_pages":1,"total_results":1}
            """)
        rig.transport.route("/tv/1404", TheaterJSON.show(id: 1404, name: "Chuck", year: 2007, seasons: 1))
        rig.transport.route("/tv/1404/season/1", Self.season(1, minutes: minutes))

        // Each disc runs as long as its size says, the set 1% short of TMDB.
        let total = Double(minutes.reduce(0, +)) * 60 * 0.99
        let sum = Double(sizes.reduce(0, +))
        TheaterLibrary.discProbeForTesting = { file in
            .init(duration: Double(file.size) / sum * total, chapters: [])
        }

        await rig.scan()
        await rig.library.awaitDiscLayout()

        let show = try XCTUnwrap(rig.library.shelves.flatMap(\.entries).first { $0.kind == .show })
        XCTAssertEqual(show.tmdbID, 1404)
        let rows = show.episodeFiles
        XCTAssertEqual(rows.compactMap(\.episode).sorted(), Array(1...13), "\(rows.map { ($0.fileName, $0.episode) })")
        XCTAssertFalse(rows.contains(where: \.isUnsplitDisc))
        let disc2 = rows.filter { $0.fileName == "CHUCK SEASON 1 D2.mp4" }
        XCTAssertEqual(disc2.compactMap(\.episode), [5, 6, 7])
        XCTAssertEqual(disc2.first?.segmentStart, 0)
    }

    func testAnUnreadableDiscSaysWhy() async throws {
        let minutes = Array(repeating: 43, count: 8)
        let listing = TheaterFakeListing(entries: (1...2).map { n in
            TheaterListingEntry(path: "Chuck Series/CHUCK SEASON 1 D\(n).mp4", size: Int64(n) * 1_000,
                                modified: Date(timeIntervalSince1970: 1_780_000_000))
        })
        rig = TheaterTestRig(listing: listing, standardRoutes: false)
        rig.transport.route("/search/tv", """
            {"page":1,"results":[{"id":1404,"name":"Chuck","first_air_date":"2007-09-24","popularity":40}],\
            "total_pages":1,"total_results":1}
            """)
        rig.transport.route("/tv/1404", TheaterJSON.show(id: 1404, name: "Chuck", year: 2007, seasons: 1))
        rig.transport.route("/tv/1404/season/1", Self.season(1, minutes: minutes))
        // Disc 1 reads; disc 2's stream never answers.
        TheaterLibrary.discProbeForTesting = { file in
            file.fullPath.hasSuffix("D1.mp4") ? .init(duration: 4 * 43 * 60, chapters: []) : nil
        }

        await rig.scan()
        await rig.library.awaitDiscLayout()

        let show = try XCTUnwrap(rig.library.shelves.flatMap(\.entries).first { $0.kind == .show })
        XCTAssertEqual(show.episodeFiles.compactMap(\.episode), [1, 2, 3, 4])
        let unread = try XCTUnwrap(show.episodeFiles.first { $0.isUnsplitDisc })
        XCTAssertEqual(rig.library.discStatus(for: unread, inShow: show.id),
                       "Theater couldn't read this file's running time.")
        XCTAssertFalse(rig.library.isFindingEpisodes)
        XCTAssertFalse(rig.library.scanProgress.isActive)
    }
}
