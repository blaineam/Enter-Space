//
//  MusicPlayerModeTests.swift
//  EnterSpaceTests
//
//  Shuffle and repeat: the Music player's state must reach the system remote
//  commands (CarPlay and Control Center draw their buttons from them), and a
//  tap delivered twice must toggle once.
//
//  Kept apart from MusicLibraryTests: importing MediaPlayer brings in
//  AudioToolbox's own `MusicTrack`, which collides with the library's.
//

import MediaPlayer
import MediaStream
import XCTest
@testable import EnterSpace

@MainActor
final class MusicPlayerModeTests: XCTestCase {
    func testRepeatModesMapBothWays() {
        for mode in [PlaybackLoopMode.off, .all, .one] {
            XCTAssertEqual(MusicPlayer.loopMode(for: MusicPlayer.repeatType(for: mode)), mode)
        }
    }

    func testShuffleAndRepeatReachTheSystemCommandsAndDoubleDeliveryTogglesOnce() async throws {
        let player = MusicPlayer.shared
        let center = MPRemoteCommandCenter.shared()
        let startShuffle = player.isShuffled, startRepeat = player.service.loopMode
        defer { player.setShuffled(startShuffle); player.setRepeat(startRepeat) }

        player.setShuffled(true)
        player.setRepeat(.one)
        // The same tap arriving a second way must not undo the first. Sent
        // with no wait between: a busy machine can stretch a short sleep past
        // the player's 0.3 s window.
        player.toggleShuffle()
        XCTAssertTrue(player.isShuffled)

        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertTrue(player.isShuffled)
        XCTAssertEqual(center.changeShuffleModeCommand.currentShuffleType, .items)
        XCTAssertEqual(center.changeRepeatModeCommand.currentRepeatType, .one)

        try await Task.sleep(nanoseconds: 400_000_000)
        player.toggleShuffle()
        XCTAssertFalse(player.isShuffled)
        XCTAssertEqual(center.changeShuffleModeCommand.currentShuffleType, .off)
    }

    private func song(_ n: Int, album: String) -> EnterSpace.MusicTrack {
        EnterSpace.MusicTrack(id: "\(album)-\(n)", remote: "r", path: "\(album)/\(n).mp3", title: "\(album) \(n)",
                   artist: "A", album: album, albumArtist: "A", trackNumber: n)
    }

    func testShuffleIsSongBySongNotAlbumByAlbum() {
        // Three albums of ten, in album order — the order an artist page plays.
        let tracks = ["X", "Y", "Z"].flatMap { album in (1...10).map { song($0, album: album) } }
        for _ in 0..<25 {
            let order = MusicPlayer.shuffledOrder(tracks, first: tracks[4])
            XCTAssertEqual(order.first?.id, tracks[4].id, "the chosen song plays first")
            XCTAssertEqual(Set(order.map(\.id)), Set(tracks.map(\.id)), "every song plays exactly once")
            XCTAssertEqual(order.count, tracks.count)
            var neighbours = 0
            for (a, b) in zip(order, order.dropFirst()) where a.album == b.album { neighbours += 1 }
            XCTAssertEqual(neighbours, 0, "songs from one album must not run together")
            XCTAssertNotEqual(order.map(\.id), tracks.map(\.id))
        }
        // One album only: still a full shuffle, nothing lost.
        let single = (1...12).map { song($0, album: "Solo") }
        XCTAssertEqual(Set(MusicPlayer.shuffledOrder(single, first: nil).map(\.id)), Set(single.map(\.id)))
        XCTAssertTrue(MusicPlayer.shuffledOrder([], first: nil).isEmpty)
    }
}
