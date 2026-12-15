//
//  TVMusicPlayHistoryTests.swift
//  EnterSpaceTVTests
//
//  Play counts shared between devices: each device's own file, the merge
//  that only moves counts up, and the totals the automatic playlists use.
//  Pure functions; nothing here touches a remote or a store.
//

import Foundation
import Testing
@testable import EnterSpaceTV

@MainActor
struct TVMusicPlayHistoryTests {
    private typealias H = MusicPlayHistory

    private func date(_ seconds: Double) -> Date { Date(timeIntervalSince1970: seconds) }

    /// Songs are "song:<path>" on this device.
    private func song(_ path: String) -> String? { path.hasPrefix("missing") ? nil : "song:\(path)" }

    @Test func aSongsPlaysAreTheSumOfWhatEachDeviceCounted() {
        let own: H.Counts = ["a": [2026: (3, date(100))], "b": [2026: (1, date(50))]]
        let peers: H.PeerCounts = [
            "a": ["phone": [2026: (5, date(400)), 2025: (2, date(10))],
                  "mac": [2026: (1, date(90))]],
            "c": ["phone": [2026: (7, date(300))]],
        ]
        let totals = H.totals(own: own, peers: peers)
        #expect(totals["a"]?[2026]?.count == 9)
        #expect(totals["a"]?[2026]?.last == date(400), "the latest play on any device")
        #expect(totals["a"]?[2025]?.count == 2)
        #expect(totals["b"]?[2026]?.count == 1)
        #expect(totals["c"]?[2026]?.count == 7, "a song only another device played still counts")
    }

    @Test func aDevicePublishesOnlyItsOwnCountsForThatFolder() {
        let own: H.Counts = [
            "in-folder": [2026: (4, date(200)), 2025: (1, date(20))],
            "elsewhere": [2026: (9, date(300))],
            "zero": [2026: (0, date(1))],
        ]
        let file = H.file(device: "TV-1", own: own) { id in
            ["in-folder": "Album/01 Song.mp3", "zero": "Album/02 Quiet.mp3"][id]
        }
        #expect(file.device == "TV-1")
        #expect(file.plays == [
            MusicPlayRecord(path: "Album/01 Song.mp3", year: 2025, count: 1, last: 20),
            MusicPlayRecord(path: "Album/01 Song.mp3", year: 2026, count: 4, last: 200),
        ], "sorted, this folder only, nothing with no plays")

        let data = H.encode(file)!
        #expect(H.decode(data) == file)
        #expect(H.encode(file) == data, "the same counts always make the same file")
    }

    @Test func mergingADevicesFileOnlyMovesCountsUp() {
        var peers: H.PeerCounts = [:]
        let first = MusicPlayHistoryFile(version: 1, device: "phone", plays: [
            MusicPlayRecord(path: "a.mp3", year: 2026, count: 5, last: 500),
            MusicPlayRecord(path: "missing.mp3", year: 2026, count: 3, last: 100),
        ])
        let changed = H.merge(first, into: &peers, song: song)
        #expect(changed.changed.count == 1, "a song this device does not have is skipped")
        #expect(peers["song:a.mp3"]?["phone"]?[2026]?.count == 5)

        // The same file again: nothing changes.
        #expect(H.merge(first, into: &peers, song: song).changed.isEmpty)

        // An OLDER copy of the phone's file can never undo a newer one.
        let stale = MusicPlayHistoryFile(version: 1, device: "phone", plays: [
            MusicPlayRecord(path: "a.mp3", year: 2026, count: 2, last: 200),
        ])
        #expect(H.merge(stale, into: &peers, song: song).changed.isEmpty)
        #expect(peers["song:a.mp3"]?["phone"]?[2026]?.count == 5)
        #expect(peers["song:a.mp3"]?["phone"]?[2026]?.last == date(500))

        // A newer one moves it up; another device is kept separately.
        let newer = MusicPlayHistoryFile(version: 1, device: "phone", plays: [
            MusicPlayRecord(path: "a.mp3", year: 2026, count: 6, last: 900),
        ])
        H.merge(newer, into: &peers, song: song)
        H.merge(MusicPlayHistoryFile(version: 1, device: "mac", plays: [
            MusicPlayRecord(path: "a.mp3", year: 2026, count: 1, last: 50),
        ]), into: &peers, song: song)
        #expect(H.totals(own: [:], peers: peers)["song:a.mp3"]?[2026]?.count == 7)
    }

    @Test func mergingTheSameFilesInAnyOrderGivesTheSameCounts() {
        let files = [
            MusicPlayHistoryFile(version: 1, device: "phone", plays: [.init(path: "a.mp3", year: 2026, count: 5, last: 500)]),
            MusicPlayHistoryFile(version: 1, device: "phone", plays: [.init(path: "a.mp3", year: 2026, count: 8, last: 800)]),
            MusicPlayHistoryFile(version: 1, device: "mac", plays: [.init(path: "a.mp3", year: 2026, count: 2, last: 600)]),
        ]
        var forward: H.PeerCounts = [:]
        var backward: H.PeerCounts = [:]
        for file in files { H.merge(file, into: &forward, song: song) }
        for file in files.reversed() { H.merge(file, into: &backward, song: song) }
        #expect(H.totals(own: [:], peers: forward)["song:a.mp3"]?[2026]?.count == 10)
        #expect(H.totals(own: [:], peers: backward)["song:a.mp3"]?[2026]?.count == 10)
    }

    @Test func aDeviceThatLostItsStoreGetsItsOwnCountsBack() {
        var own: H.Counts = ["song:a.mp3": [2026: (1, date(950))]]  // one play since the loss
        let published = MusicPlayHistoryFile(version: 1, device: "TV-1", plays: [
            MusicPlayRecord(path: "a.mp3", year: 2026, count: 12, last: 900),
            MusicPlayRecord(path: "b.mp3", year: 2025, count: 3, last: 100),
        ])
        H.restore(published, into: &own, song: song)
        #expect(own["song:a.mp3"]?[2026]?.count == 12, "back to what it had published")
        #expect(own["song:a.mp3"]?[2026]?.last == date(950), "keeping the newer play time")
        #expect(own["song:b.mp3"]?[2025]?.count == 3)
        // Restoring again changes nothing, so it can run on every launch.
        #expect(H.restore(published, into: &own, song: song).changed.isEmpty)
    }

    @Test func fileNamesAreOneSafeNamePerDevice() {
        #expect(H.fileName(device: "3F2A-01") == "3F2A-01.json")
        #expect(H.fileName(device: "a/b c") == "a_b_c.json", "nothing that could leave the folder")
        #expect(H.device(fromFileName: "3F2A-01.json") == "3F2A-01")
        #expect(H.device(fromFileName: "manifest.meta") == nil)
        #expect(H.device(fromFileName: ".json") == nil)
    }

    @Test func aFileFromANewerVersionOrADamagedOneIsLeftAlone() {
        let newer = Data(#"{"version":99,"device":"phone","plays":[]}"#.utf8)
        #expect(H.decode(newer) == nil)
        #expect(H.decode(Data("not json".utf8)) == nil)
    }
}
