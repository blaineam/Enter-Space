//
//  TheaterSubtitleRendererTests.swift
//  EnterSpaceTVTests
//
//  The Theater player's own subtitle drawing: decoding 3GPP timed-text
//  samples, finding the line on screen, grouping nearby samples into one
//  fetch, and end to end on a small subtitled MP4 (the player's subtitle
//  track stays off while the renderer follows the selection).
//

import AVFoundation
import Foundation
import Testing
@testable import EnterSpaceTV

private final class FixtureBundleToken {}

struct TheaterTimedTextDecoderTests {

    /// A sample: big-endian length, text, then boxes.
    private func sample(_ text: [UInt8], boxes: [[UInt8]] = []) -> Data {
        var bytes = [UInt8(text.count >> 8), UInt8(text.count & 0xFF)] + text
        for box in boxes { bytes += box }
        return Data(bytes)
    }

    private func box(_ type: String, _ payload: [UInt8]) -> [UInt8] {
        let size = 8 + payload.count
        return [UInt8(size >> 24), UInt8(size >> 16 & 0xFF), UInt8(size >> 8 & 0xFF), UInt8(size & 0xFF)]
            + Array(type.utf8) + payload
    }

    @Test func plainUTF8() {
        let cue = TheaterTimedTextDecoder.decode(sample(Array("Hello there".utf8)))
        #expect(cue == TheaterSubtitleCue(text: "Hello there", italic: false, forced: false))
    }

    @Test func emptySampleIsNoCue() {
        #expect(TheaterTimedTextDecoder.decode(Data([0, 0])) == nil)
        #expect(TheaterTimedTextDecoder.decode(Data()) == nil)
        #expect(TheaterTimedTextDecoder.decode(sample(Array("  \n ".utf8))) == nil)
    }

    @Test func lineBreaksAreNormalised() {
        let cue = TheaterTimedTextDecoder.decode(sample(Array("One\r\nTwo\rThree".utf8)))
        #expect(cue?.text == "One\nTwo\nThree")
    }

    @Test func utf16WithByteOrderMark() {
        let text: [UInt8] = [0xFE, 0xFF] + Array("Olé".utf16.flatMap { [UInt8($0 >> 8), UInt8($0 & 0xFF)] })
        #expect(TheaterTimedTextDecoder.decode(sample(text))?.text == "Olé")
    }

    @Test func wholeLineItalicStyle() {
        let text = Array("Whisper".utf8)
        // One style record: chars 0..7, font 1, face italic, size 18, white.
        let record: [UInt8] = [0, 0, 0, 7, 0, 1, 0x02, 18, 0xFF, 0xFF, 0xFF, 0xFF]
        let cue = TheaterTimedTextDecoder.decode(sample(text, boxes: [box("styl", [0, 1] + record)]))
        #expect(cue?.italic == true)
    }

    @Test func partialItalicIsNotWholeLine() {
        let text = Array("Mostly plain".utf8)
        let record: [UInt8] = [0, 0, 0, 3, 0, 1, 0x02, 18, 0xFF, 0xFF, 0xFF, 0xFF]
        let cue = TheaterTimedTextDecoder.decode(sample(text, boxes: [box("styl", [0, 1] + record)]))
        #expect(cue?.italic == false)
    }

    @Test func forcedFlag() {
        let cue = TheaterTimedTextDecoder.decode(sample(Array("Ciao".utf8), boxes: [box("frcd", [])]))
        #expect(cue?.forced == true)
    }

    @Test func truncatedSampleIsRejected() {
        // Claims 10 bytes of text, carries 3.
        #expect(TheaterTimedTextDecoder.decode(Data([0, 10, 0x41, 0x42, 0x43])) == nil)
    }
}

struct TheaterSubtitleScheduleTests {
    private let samples = [
        TheaterSubtitleSample(start: 1, end: 3, offset: 1_000, length: 20),
        TheaterSubtitleSample(start: 4, end: 6, offset: 50_000, length: 20),
        TheaterSubtitleSample(start: 7, end: 9, offset: 900_000, length: 20),
    ]

    @Test func lineOnScreen() {
        #expect(TheaterSubtitleSchedule.index(at: 0.5, in: samples) == nil)
        #expect(TheaterSubtitleSchedule.index(at: 1, in: samples) == 0)
        #expect(TheaterSubtitleSchedule.index(at: 2.9, in: samples) == 0)
        #expect(TheaterSubtitleSchedule.index(at: 3, in: samples) == nil)
        #expect(TheaterSubtitleSchedule.index(at: 5, in: samples) == 1)
        #expect(TheaterSubtitleSchedule.index(at: 8.5, in: samples) == 2)
        #expect(TheaterSubtitleSchedule.index(at: 20, in: samples) == nil)
        #expect(TheaterSubtitleSchedule.index(at: 1, in: []) == nil)
    }

    @Test func nearbySamplesShareAFetch() {
        let batches = TheaterSubtitleSchedule.batches([2, 0, 1], in: samples)
        // 0 and 1 are 49 KB apart (one request); 2 is far away.
        #expect(batches == [[0, 1], [2]])
    }

    @Test func spanLimitSplitsBatches() {
        let batches = TheaterSubtitleSchedule.batches([0, 1], in: samples, maxGap: 64 << 10, maxSpan: 10_000)
        #expect(batches == [[0], [1]])
    }
}

@MainActor
struct TheaterSubtitleRendererPlaybackTests {

    private func fixtureURL() throws -> URL {
        try #require(Bundle(for: FixtureBundleToken.self).url(forResource: "subtitle-fixture", withExtension: "mp4"),
                     "subtitle-fixture.mp4 must be in the test bundle")
    }

    private func waitFor(_ timeout: TimeInterval = 10, _ condition: () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            if Date() > deadline { return false }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        return true
    }

    @Test func drawsTheSelectedSubtitleWhileThePlayerHasNoSubtitleTrack() async throws {
        let url = try fixtureURL()
        let asset = AVURLAsset(url: url)
        let prepared = try #require(await TheaterSubtitleComposition.prepare(asset))
        // The player's asset holds video (and audio) only.
        let playerTracks = try await prepared.composition.load(.tracks)
        #expect(playerTracks.contains { $0.mediaType == .video })
        #expect(!playerTracks.contains { [.subtitle, .text, .closedCaption].contains($0.mediaType) })
        // Like the player on its own: the forced-only option in the
        // viewer's language, which shows only lines marked forced.
        #expect(prepared.selection.subtitle?.hasMediaCharacteristic(.containsOnlyForcedSubtitles) == true)

        let item = AVPlayerItem(asset: prepared.composition)
        let player = AVPlayer(playerItem: item)
        player.isMuted = true
        let renderer = TheaterSubtitleRenderer()
        renderer.attach(item: item, player: player, asset: asset,
                        selection: prepared.selection, source: .local(url))
        defer { renderer.detach(); player.replaceCurrentItem(with: nil) }
        #expect(await waitFor { item.status == .readyToPlay })

        let group = try #require(prepared.selection.legible)
        let english = try #require(group.options.first { !$0.hasMediaCharacteristic(.containsOnlyForcedSubtitles) })

        await player.seek(to: CMTime(seconds: 4.5, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
        // No forced lines in the fixture: nothing shows yet.
        try? await Task.sleep(nanoseconds: 300_000_000)
        #expect(renderer.cue == nil)
        prepared.selection.selectSubtitle(english)
        #expect(await waitFor { renderer.cue?.text == "Italic line" })
        #expect(renderer.cue?.italic == true)

        await player.seek(to: CMTime(seconds: 7.5, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
        #expect(await waitFor { renderer.cue?.text == "First row\nSecond row" })

        // Between lines: nothing.
        await player.seek(to: CMTime(seconds: 3.5, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
        #expect(await waitFor { renderer.cue == nil })

        // Subtitles off while paused: the line goes at once.
        await player.seek(to: CMTime(seconds: 1.5, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
        #expect(await waitFor { renderer.cue?.text == "Plain line" })
        prepared.selection.selectSubtitle(nil)
        #expect(await waitFor { renderer.cue == nil })
    }

    @Test func subtitleMenuAndPicksGoThroughTheDetachedSelection() async throws {
        let url = try fixtureURL()
        let asset = AVURLAsset(url: url)
        let prepared = try #require(await TheaterSubtitleComposition.prepare(asset))
        let item = AVPlayerItem(asset: prepared.composition)
        let player = AVPlayer(playerItem: item)
        defer { player.replaceCurrentItem(with: nil) }
        let suite = "tv-subtitle-detached-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let applier = TheaterPlaybackPreferenceApplier(store: TheaterWatchStore(defaults: defaults))
        applier.detached = prepared.selection
        applier.itemLoaded(item, player: player, scope: "fixture")
        #expect(await waitFor { applier.applyStage == "baselined" }, "stage: \(applier.applyStage)")

        let options = applier.legibleMenuOptions(player: player)
        #expect(options.first?.title == "Off")
        #expect(options.first?.isCurrent == true)
        let english = try #require(options.first { $0.index != nil })
        applier.userPickLegible(index: english.index, player: player)
        #expect(prepared.selection.subtitle != nil)
        #expect(applier.legibleMenuOptions(player: player).first { $0.index == english.index }?.isCurrent == true)
        applier.userPickLegible(index: nil, player: player)
        #expect(prepared.selection.subtitle == nil)
        applier.playerClosing()
    }

    /// Audio tracks still switch, and a remembered audio and subtitle pick
    /// comes back on the next movie, while the player plays a composition.
    @Test func audioTracksSwitchAndPicksAreRememberedWithAComposition() async throws {
        let url = try #require(Bundle(for: FixtureBundleToken.self)
            .url(forResource: "subtitle-audio-fixture", withExtension: "mp4"))
        let suite = "tv-subtitle-audio-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = TheaterWatchStore(defaults: defaults)

        // Audio tracks by position: 0 is English, 1 is French.
        func enabledAudio(_ item: AVPlayerItem) -> [String] {
            let audio = item.tracks.filter { $0.assetTrack?.mediaType == .audio }
            return audio.indices.filter { audio[$0].isEnabled }.map { ["eng", "fra"][$0] }
        }

        // First movie: English plays; pick French audio and English subtitles.
        let first = try #require(await TheaterSubtitleComposition.prepare(AVURLAsset(url: url)))
        let firstItem = AVPlayerItem(asset: first.composition)
        let player = AVPlayer(playerItem: firstItem)
        player.isMuted = true
        defer { player.replaceCurrentItem(with: nil) }
        let applier = TheaterPlaybackPreferenceApplier(store: store)
        applier.detached = first.selection
        applier.itemLoaded(firstItem, player: player, scope: "series")
        #expect(await waitFor { applier.applyStage == "baselined" }, "stage: \(applier.applyStage)")
        #expect(enabledAudio(firstItem) == ["eng"])
        let audio = applier.audioMenuOptions()
        #expect(audio.count == 2)
        #expect(audio.first?.isCurrent == true)
        applier.userPickAudio(index: 1, player: player)
        #expect(enabledAudio(firstItem) == ["fra"])
        #expect(applier.audioMenuOptions().last?.isCurrent == true)
        let subtitle = try #require(applier.legibleMenuOptions(player: player).first { $0.index != nil })
        applier.userPickLegible(index: subtitle.index, player: player)
        #expect(first.selection.subtitle?.hasMediaCharacteristic(.containsOnlyForcedSubtitles) == false)

        // Next movie in the same scope: both picks come back.
        let second = try #require(await TheaterSubtitleComposition.prepare(AVURLAsset(url: url)))
        let secondItem = AVPlayerItem(asset: second.composition)
        player.replaceCurrentItem(with: secondItem)
        applier.detached = second.selection
        applier.itemLoaded(secondItem, player: player, scope: "series")
        // The stage still reads "baselined" from the first movie until the
        // second one's pass starts.
        #expect(await waitFor { applier.applyStage != "baselined" })
        #expect(await waitFor { applier.applyStage == "baselined" }, "stage: \(applier.applyStage)")
        #expect(enabledAudio(secondItem) == ["fra"])
        #expect(second.selection.subtitle != nil)
        #expect(second.selection.subtitle?.hasMediaCharacteristic(.containsOnlyForcedSubtitles) == false)
        applier.playerClosing()
    }
}
