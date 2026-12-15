//
//  TheaterLibraryModelTests.swift
//  EnterSpaceTests
//
//  Value-type and override-store tests: match state, stable item ids,
//  in-memory + app-group persistence, and key hygiene.
//

import XCTest
@testable import EnterSpace

final class TheaterLibraryModelTests: XCTestCase {

    // MARK: Match state

    func testMatchNeedsResolution() {
        let candidate = MediaNameParser.Candidate(kind: .movie, title: "Up", year: 2009)
        var match = TheaterMatch(candidate: candidate)
        XCTAssertTrue(match.needsResolution)
        match.tmdbID = 14160
        XCTAssertFalse(match.needsResolution)
    }

    func testMatchCodableRoundTrip() throws {
        let candidate = MediaNameParser.Candidate(kind: .episode, title: "Breaking Bad",
                                                  year: 2008, season: 1, episodes: [4, 5],
                                                  episodeTitle: "Two Parter")
        let match = TheaterMatch(candidate: candidate, tmdbID: 1396,
                                 confidence: 0.93, userOverride: true)
        let decoded = try JSONDecoder().decode(TheaterMatch.self,
                                               from: JSONEncoder().encode(match))
        XCTAssertEqual(decoded, match)
    }

    func testItemIDIsStableAndCollisionResistant() {
        let candidate = MediaNameParser.Candidate(kind: .movie, title: "Up", year: 2009)
        let match = TheaterMatch(candidate: candidate)
        let a = TheaterItem(remote: "drive", path: "Movies/Up.mkv", size: 1, kind: .movie, match: match)
        let b = TheaterItem(remote: "drive", path: "Movies/Up.mkv", size: 2, kind: .movie, match: match)
        XCTAssertEqual(a.id, b.id, "id must depend only on remote+path")

        // "a" + "b/c" vs "a/b" + "c" must NOT collide — the unit-separator
        // joiner guarantees it where "/" or ":" would not.
        let c = TheaterItem(remote: "a", path: "b/c.mkv", size: 1, kind: .movie, match: match)
        let d = TheaterItem(remote: "a/b", path: "c.mkv", size: 1, kind: .movie, match: match)
        XCTAssertNotEqual(c.id, d.id)
    }

    // MARK: In-memory override store

    func testInMemoryOverrideStore() {
        let store = InMemoryMatchOverrideStore()
        XCTAssertNil(store.pinnedOverride(remote: "drive", path: "Movies/Up.mkv"))

        let pin = TheaterMatchOverride(tmdbID: 14160, kind: .movie)
        store.setPinnedOverride(pin, remote: "drive", path: "Movies/Up.mkv")
        XCTAssertEqual(store.pinnedOverride(remote: "drive", path: "Movies/Up.mkv"), pin)
        XCTAssertEqual(store.allOverrides().count, 1)

        // Different remote, same path → separate entry.
        XCTAssertNil(store.pinnedOverride(remote: "nas", path: "Movies/Up.mkv"))

        store.setPinnedOverride(nil, remote: "drive", path: "Movies/Up.mkv")
        XCTAssertNil(store.pinnedOverride(remote: "drive", path: "Movies/Up.mkv"))
        XCTAssertTrue(store.allOverrides().isEmpty)
    }

    // MARK: App-group override store

    func testAppGroupOverrideStorePersistsAcrossInstances() throws {
        let suiteName = "theater-tests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let storageKey = "theaterMatchOverridesTest"
        let writer = AppGroupMatchOverrideStore(defaults: defaults, storageKey: storageKey)
        let pin = TheaterMatchOverride(tmdbID: 550, kind: .movie)
        writer.setPinnedOverride(pin, remote: "drive", path: "Movies/Fight Club.mkv")

        // A separate instance over the same defaults sees the pin.
        let reader = AppGroupMatchOverrideStore(defaults: defaults, storageKey: storageKey)
        let loaded = reader.pinnedOverride(remote: "drive", path: "Movies/Fight Club.mkv")
        XCTAssertEqual(loaded?.tmdbID, 550)
        XCTAssertEqual(loaded?.kind, .movie)

        // Clearing the last pin removes the blob entirely.
        reader.setPinnedOverride(nil, remote: "drive", path: "Movies/Fight Club.mkv")
        XCTAssertNil(defaults.data(forKey: storageKey))
    }

    func testAppGroupOverrideStoreToleratesCorruptBlob() {
        let suiteName = "theater-tests-\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suiteName) else {
            XCTFail("Could not create test defaults suite"); return
        }
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let storageKey = "theaterMatchOverridesTest"
        defaults.set(Data("not json".utf8), forKey: storageKey)

        let store = AppGroupMatchOverrideStore(defaults: defaults, storageKey: storageKey)
        XCTAssertNil(store.pinnedOverride(remote: "drive", path: "x"))
        // Writing through a corrupt blob resets it cleanly.
        store.setPinnedOverride(TheaterMatchOverride(tmdbID: 1, kind: .episode),
                                remote: "drive", path: "x")
        XCTAssertEqual(store.pinnedOverride(remote: "drive", path: "x")?.tmdbID, 1)
    }
}
