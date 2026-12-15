//
//  TheaterSubtitleRendererTests.swift
//  EnterSpaceTests
//
//  The Theater player's own subtitles on iOS/macOS (shared with tvOS): the
//  player gets a composition of just the video and audio, the renderer
//  draws the picked subtitle, and the audio and subtitle menus and
//  remembered picks work through the detached selection.
//

import AVFoundation
import XCTest
@testable import EnterSpace

@MainActor
final class TheaterSubtitleRendererTests: XCTestCase {

    private func fixture(_ name: String) throws -> URL {
        try XCTUnwrap(Bundle(for: Self.self).url(forResource: name, withExtension: "mp4"),
                      "\(name).mp4 must be in the test bundle")
    }

    private func waitFor(_ timeout: TimeInterval = 10, _ condition: () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            if Date() > deadline { return false }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        return true
    }

    func testDrawsTheSelectedSubtitleWhileThePlayerHasNoSubtitleTrack() async throws {
        let url = try fixture("subtitle-fixture")
        let asset = AVURLAsset(url: url)
        let maybePrepared = await TheaterSubtitleComposition.prepare(asset)
        let prepared = try XCTUnwrap(maybePrepared)
        let playerTracks = try await prepared.composition.load(.tracks)
        XCTAssertTrue(playerTracks.contains { $0.mediaType == .video })
        XCTAssertFalse(playerTracks.contains { [.subtitle, .text, .closedCaption].contains($0.mediaType) })

        let item = AVPlayerItem(asset: prepared.composition)
        let player = AVPlayer(playerItem: item)
        player.isMuted = true
        let renderer = TheaterSubtitleRenderer()
        renderer.attach(item: item, player: player, asset: asset,
                        selection: prepared.selection, source: .local(url))
        defer { renderer.detach(); player.replaceCurrentItem(with: nil) }
        let ready = await waitFor { item.status == .readyToPlay }
        XCTAssertTrue(ready)

        let group = try XCTUnwrap(prepared.selection.legible)
        let english = try XCTUnwrap(group.options.first { !$0.hasMediaCharacteristic(.containsOnlyForcedSubtitles) })
        prepared.selection.selectSubtitle(english)
        await player.seek(to: CMTime(seconds: 4.5, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
        let italic = await waitFor { renderer.cue?.text == "Italic line" }
        XCTAssertTrue(italic)
        XCTAssertEqual(renderer.cue?.italic, true)

        await player.seek(to: CMTime(seconds: 7.5, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
        let twoRows = await waitFor { renderer.cue?.text == "First row\nSecond row" }
        XCTAssertTrue(twoRows)

        prepared.selection.selectSubtitle(nil)
        let off = await waitFor { renderer.cue == nil }
        XCTAssertTrue(off)
    }

    func testAudioTracksSwitchAndPicksAreRememberedWithAComposition() async throws {
        let url = try fixture("subtitle-audio-fixture")
        let suite = "theater-subtitle-audio-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = TheaterWatchStore(defaults: defaults)

        // Audio tracks by position: 0 is English, 1 is French.
        func enabledAudio(_ item: AVPlayerItem) -> [String] {
            let audio = item.tracks.filter { $0.assetTrack?.mediaType == .audio }
            return audio.indices.filter { audio[$0].isEnabled }.map { ["eng", "fra"][$0] }
        }

        let firstPrepared = await TheaterSubtitleComposition.prepare(AVURLAsset(url: url))
        let first = try XCTUnwrap(firstPrepared)
        let firstItem = AVPlayerItem(asset: first.composition)
        let player = AVPlayer(playerItem: firstItem)
        player.isMuted = true
        defer { player.replaceCurrentItem(with: nil) }
        let applier = TheaterPlaybackPreferenceApplier(store: store)
        applier.detached = first.selection
        applier.itemLoaded(firstItem, player: player, scope: "series")
        let baselined = await waitFor { applier.applyStage == "baselined" }
        XCTAssertTrue(baselined, "stage: \(applier.applyStage)")
        XCTAssertEqual(enabledAudio(firstItem), ["eng"])
        XCTAssertEqual(applier.audioMenuOptions().count, 2)
        applier.userPickAudio(index: 1, player: player)
        XCTAssertEqual(enabledAudio(firstItem), ["fra"])
        let options = applier.legibleMenuOptions(player: player)
        XCTAssertEqual(options.first?.title, "Off")
        let subtitle = try XCTUnwrap(options.first { $0.index != nil })
        applier.userPickLegible(index: subtitle.index, player: player)
        XCTAssertEqual(first.selection.subtitle?.hasMediaCharacteristic(.containsOnlyForcedSubtitles), false)

        // Next movie in the same scope: both picks come back.
        let secondPrepared = await TheaterSubtitleComposition.prepare(AVURLAsset(url: url))
        let second = try XCTUnwrap(secondPrepared)
        let secondItem = AVPlayerItem(asset: second.composition)
        player.replaceCurrentItem(with: secondItem)
        applier.detached = second.selection
        applier.itemLoaded(secondItem, player: player, scope: "series")
        let restarted = await waitFor { applier.applyStage != "baselined" }
        XCTAssertTrue(restarted)
        let baselinedAgain = await waitFor { applier.applyStage == "baselined" }
        XCTAssertTrue(baselinedAgain, "stage: \(applier.applyStage)")
        XCTAssertEqual(enabledAudio(secondItem), ["fra"])
        XCTAssertEqual(second.selection.subtitle?.hasMediaCharacteristic(.containsOnlyForcedSubtitles), false)
        applier.playerClosing()
    }
}
