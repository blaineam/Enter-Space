//
//  TheaterTrackCaptureTests.swift
//  EnterSpaceTVTests
//
//  End-to-end proof that a user track pick on the Apple TV player reaches the
//  preference store within one periodic tick and is re-applied on the next
//  open — through the PRODUCTION wiring: TVTheaterPlayerModel's periodic time
//  observer → onTick → TheaterPlaybackPreferenceApplier.captureChanges →
//  TheaterWatchStore, then a fresh model's itemLoaded → post-ready apply.
//
//  The fixture is the exact on-device shape that never captured: TWO UNTAGGED
//  audio tracks (no language metadata — they list as bare numbers in the tvOS
//  transport menu, groups=a:2), written as a mutually exclusive alternate
//  group so AVFoundation exposes an audible AVMediaSelectionGroup.
//
//  TWO capture channels are proven, because the two player surfaces express
//  a user pick differently:
//    * `select(option,in:)` on the playing item — the programmatic path
//      (what the sim's transport picker does in manual selection mode).
//    * flipping `AVPlayerItemTrack.isEnabled` directly, NO select() call —
//      what the transport picker on real Apple TV hardware evidently does:
//      device heartbeats showed `currentMediaSelection` NEVER reflecting the
//      audio pick while the picked track was audibly playing. Capture now
//      observes the tracks channel, so this must fire too.
//  Both must round-trip: capture within one tick, re-apply on re-open, and
//  the re-apply must be verifiable through the TRACKS channel (enabled track
//  index), not just currentMediaSelection.
//
//  Serialized: the tests share TheaterWatchStore.shared (scope + GLOBAL
//  records) and the TVTheaterPlayerModel.itemSourceOverride static.
//

import Testing
import AVFoundation
import CoreMedia
@testable import EnterSpaceTV

@MainActor
@Suite(.serialized)
struct TheaterTrackCaptureTests {

    private struct PollTimeout: Error { let what: String }

    @Test(.timeLimit(.minutes(5)))
    func untaggedAudioPickIsCapturedAndReapplied() async throws {
        let fixtureURL = try await Self.makeMultiAudioFixture()
        defer { try? FileManager.default.removeItem(at: fixtureURL) }

        // Unique scope per run so prior app-group state can't satisfy the
        // assertions (a movie item's preference scope is its id). All capture
        // assertions read the SCOPED record directly — the resolved lookup
        // falls back to the GLOBAL record, which earlier runs on this
        // simulator may already have stamped.
        let item = TheaterPlayItem(
            id: "movie:test:\(UUID().uuidString)",
            remote: "capture-test",
            fullPath: "fixture.mov",
            title: "Capture Fixture",
            season: nil,
            episode: nil)
        let scope = item.preferenceScope
        #expect(TheaterWatchStore.shared.playbackPreferences[scope] == nil)
        // Neutralize the GLOBAL record (recordPlaybackPreferences always
        // writes scope + global): earlier runs on this simulator — including
        // the runner's own same-process re-execution — leave a global
        // fingerprint behind that would pre-apply track #2 and turn the
        // "user pick" below into a no-op.
        TheaterWatchStore.shared.recordPlaybackPreferences(
            TheaterPlaybackPreferences(), scope: "test-neutral:\(UUID().uuidString)")

        TVTheaterPlayerModel.itemSourceOverride = { _ in
            AVPlayerItem(asset: AVURLAsset(url: fixtureURL))
        }
        defer { TVTheaterPlayerModel.itemSourceOverride = nil }

        // --- Session 1: open through the production model, wait for the
        // post-ready apply pass to arm capture (baseline set).
        print("[CaptureTest] session-1 start")
        let model = TVTheaterPlayerModel(queue: [item], startIndex: 0)
        // Teardown on EVERY exit path (incl. thrown polls): a leaked model
        // keeps an audio session playing and wedges the NEXT test's fixture
        // writer/readiness on the shared simulator.
        defer { model.teardown() }
        await model.start()
        let player = try #require(model.player)
        try await Self.poll(timeout: 40, "post-ready apply pass arms capture",
                            diagnosis: { "stage=\(model.testPlaybackPreferences.applyStage) itemStatus=\(model.player?.currentItem?.status.rawValue ?? -1) rate=\(model.player?.rate ?? -1)" }) {
            model.testPlaybackPreferences.hasBaseline
        }

        let playerItem = try #require(player.currentItem)
        let group = try #require(try await playerItem.asset.loadMediaSelectionGroup(for: .audible))
        try #require(group.options.count == 2, "fixture must expose a 2-option audible group")

        // Sanity: the asset default (track #1) is selected and playing.
        #expect(playerItem.currentMediaSelection.selectedMediaOption(in: group) == group.options[0])
        #expect(player.rate > 0, "fixture must actually be playing for ticks to fire")

        // --- The user pick: track #2, mid-playback, exactly what the tvOS
        // transport menu does in manual selection mode.
        print("[CaptureTest] selecting untagged audio option #2 mid-playback")
        let picked = Date()
        playerItem.select(group.options[1], in: group)

        // Within ~one 5s tick the periodic observer must capture the change
        // into the store (fingerprint: index 1 of a 2-option group).
        try await Self.poll(timeout: 20, "periodic tick captures the fingerprint") {
            TheaterWatchStore.shared.playbackPreferences[scope]?
                .audioFingerprint?.groupOptionIndex == 1
        }
        print("[CaptureTest] capture landed \(String(format: "%.1f", Date().timeIntervalSince(picked)))s after the pick")
        let stored = try #require(TheaterWatchStore.shared.playbackPreferences[scope])
        #expect(stored.audioFingerprint?.groupOptionCount == 2)
        #expect(stored.audioLanguage == nil, "untagged pick must store a fingerprint, not a language")
        // Order correspondence audio-tracks↔group-options: capture reads the
        // ENABLED audio track now, so a pick of group option #2 must
        // fingerprint as audio-track index 1 carrying track #2's trackID —
        // i.e. the group's option order matches the asset's audio-track order.
        let assetAudio = try await playerItem.asset.loadTracks(withMediaType: .audio)
        try #require(assetAudio.count == 2)
        #expect(stored.audioFingerprint?.trackID == Int(assetAudio[1].trackID),
                "group-option order must correspond to audio-track order")
        model.teardown()

        // --- Session 2: fresh model (relaunch/re-open) — the stored
        // fingerprint must re-apply track #2 via the post-ready pass.
        print("[CaptureTest] session-2 re-open")
        let reopened = TVTheaterPlayerModel(queue: [item], startIndex: 0)
        defer { reopened.teardown() }
        await reopened.start()
        let player2 = try #require(reopened.player)
        try await Self.poll(timeout: 40, "re-open apply pass completes",
                            diagnosis: { "stage=\(reopened.testPlaybackPreferences.applyStage) itemStatus=\(reopened.player?.currentItem?.status.rawValue ?? -1)" }) {
            reopened.testPlaybackPreferences.hasBaseline
        }
        let item2 = try #require(player2.currentItem)
        let group2 = try #require(try await item2.asset.loadMediaSelectionGroup(for: .audible))
        #expect(item2.currentMediaSelection.selectedMediaOption(in: group2) == group2.options[1],
                "stored fingerprint must re-select track #2 on re-open")
        // And the TRACKS channel must confirm it — this is the read-back that
        // is trustworthy on hardware (currentMediaSelection is not).
        let assetAudio2 = try await item2.asset.loadTracks(withMediaType: .audio)
        try #require(assetAudio2.count == 2)
        try await Self.poll(timeout: 10, "re-apply enables track #2 (tracks channel)") {
            Self.itemTrack(in: item2, for: assetAudio2[1])?.isEnabled == true
        }
        reopened.teardown()
        print("[CaptureTest] done")
    }

    /// The HARDWARE-picker shape: the pick arrives as a direct enabled-track
    /// flip on `playerItem.tracks` — NO `select(option,in:)`, and (as on the
    /// device) `currentMediaSelection` never shows it. Capture must fire from
    /// the tracks channel, and the re-open apply (which selects through the
    /// group) must be confirmed enabled through the tracks channel.
    @Test(.timeLimit(.minutes(5)))
    func enabledTrackFlipWithoutSelectIsCapturedAndReapplied() async throws {
        let fixtureURL = try await Self.makeMultiAudioFixture()
        defer { try? FileManager.default.removeItem(at: fixtureURL) }

        let item = TheaterPlayItem(
            id: "movie:test:\(UUID().uuidString)",
            remote: "capture-test",
            fullPath: "fixture.mov",
            title: "Track Flip Fixture",
            season: nil,
            episode: nil)
        let scope = item.preferenceScope
        #expect(TheaterWatchStore.shared.playbackPreferences[scope] == nil)
        // Neutralize the GLOBAL record (see the first test) — an earlier
        // run's global fingerprint would pre-apply track #2 and turn the
        // flip below into a no-op.
        TheaterWatchStore.shared.recordPlaybackPreferences(
            TheaterPlaybackPreferences(), scope: "test-neutral:\(UUID().uuidString)")

        TVTheaterPlayerModel.itemSourceOverride = { _ in
            AVPlayerItem(asset: AVURLAsset(url: fixtureURL))
        }
        defer { TVTheaterPlayerModel.itemSourceOverride = nil }

        // --- Session 1: open through the production model, arm capture.
        print("[CaptureTest] flip-test session-1 start")
        let model = TVTheaterPlayerModel(queue: [item], startIndex: 0)
        // Teardown on EVERY exit path (incl. thrown polls): a leaked model
        // keeps an audio session playing and wedges the NEXT test's fixture
        // writer/readiness on the shared simulator.
        defer { model.teardown() }
        await model.start()
        let player = try #require(model.player)
        try await Self.poll(timeout: 40, "post-ready apply pass arms capture",
                            diagnosis: { "stage=\(model.testPlaybackPreferences.applyStage) itemStatus=\(model.player?.currentItem?.status.rawValue ?? -1) rate=\(model.player?.rate ?? -1)" }) {
            model.testPlaybackPreferences.hasBaseline
        }
        let playerItem = try #require(player.currentItem)
        let assetAudio = try await playerItem.asset.loadTracks(withMediaType: .audio)
        try #require(assetAudio.count == 2, "fixture must expose two audio asset tracks")
        try await Self.poll(timeout: 15, "player item materializes both audio tracks") {
            Self.itemTrack(in: playerItem, for: assetAudio[0]) != nil
                && Self.itemTrack(in: playerItem, for: assetAudio[1]) != nil
        }
        let firstTrack = try #require(Self.itemTrack(in: playerItem, for: assetAudio[0]))
        let secondTrack = try #require(Self.itemTrack(in: playerItem, for: assetAudio[1]))
        #expect(firstTrack.isEnabled, "asset default (track #1) must start enabled")
        #expect(player.rate > 0, "fixture must actually be playing for ticks to fire")

        // --- The "user pick", hardware style: flip enablement directly.
        print("[CaptureTest] flipping enabled audio track 1 -> 2 (no select())")
        let flipped = Date()
        firstTrack.isEnabled = false
        secondTrack.isEnabled = true

        try await Self.poll(timeout: 20, "periodic tick captures the flip via the tracks channel") {
            TheaterWatchStore.shared.playbackPreferences[scope]?
                .audioFingerprint?.groupOptionIndex == 1
        }
        print("[CaptureTest] flip capture landed \(String(format: "%.1f", Date().timeIntervalSince(flipped)))s after the flip")
        let stored = try #require(TheaterWatchStore.shared.playbackPreferences[scope])
        #expect(stored.audioFingerprint?.groupOptionCount == 2)
        #expect(stored.audioFingerprint?.trackID == Int(assetAudio[1].trackID),
                "fingerprint must carry the enabled track's trackID")
        #expect(stored.audioLanguage == nil, "untagged flip must store a fingerprint, not a language")
        model.teardown()

        // --- Session 2: re-open — apply selects through the group, and the
        // read-back through the TRACKS channel must confirm track #2 enabled.
        print("[CaptureTest] flip-test session-2 re-open")
        let reopened = TVTheaterPlayerModel(queue: [item], startIndex: 0)
        defer { reopened.teardown() }
        await reopened.start()
        let player2 = try #require(reopened.player)
        try await Self.poll(timeout: 40, "re-open apply pass completes",
                            diagnosis: { "stage=\(reopened.testPlaybackPreferences.applyStage) itemStatus=\(reopened.player?.currentItem?.status.rawValue ?? -1)" }) {
            reopened.testPlaybackPreferences.hasBaseline
        }
        let item2 = try #require(player2.currentItem)
        let group2 = try #require(try await item2.asset.loadMediaSelectionGroup(for: .audible))
        #expect(item2.currentMediaSelection.selectedMediaOption(in: group2) == group2.options[1],
                "stored trackID fingerprint must re-select track #2 on re-open")
        let assetAudio2 = try await item2.asset.loadTracks(withMediaType: .audio)
        try #require(assetAudio2.count == 2)
        try await Self.poll(timeout: 10, "re-apply enables track #2 (tracks channel)") {
            Self.itemTrack(in: item2, for: assetAudio2[1])?.isEnabled == true
        }
        reopened.teardown()
        print("[CaptureTest] flip-test done")
    }

    // MARK: - Helpers

    /// The player-item track backed by the given asset track (by trackID).
    private static func itemTrack(in playerItem: AVPlayerItem,
                                  for assetTrack: AVAssetTrack) -> AVPlayerItemTrack? {
        playerItem.tracks.first { $0.assetTrack?.trackID == assetTrack.trackID }
    }

    private static func poll(timeout: TimeInterval, _ what: String,
                             diagnosis: @MainActor () -> String = { "" },
                             until condition: @MainActor () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return }
            try await Task.sleep(nanoseconds: 200_000_000)
        }
        let detail = diagnosis()
        Issue.record("timed out waiting for: \(what)\(detail.isEmpty ? "" : " [\(detail)]")")
        throw PollTimeout(what: what)
    }

    /// Write a ~2min .mov with TWO silent, UNTAGGED PCM audio tracks in one
    /// mutually exclusive alternate group (AVAssetWriterInputGroup) — the
    /// device's "bare numbered tracks, groups=a:2" shape.
    private static func makeMultiAudioFixture() async throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("theater-capture-fixture-\(UUID().uuidString).mov")
        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)

        var asbd = AudioStreamBasicDescription(
            mSampleRate: 8000,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kLinearPCMFormatFlagIsSignedInteger | kLinearPCMFormatFlagIsPacked,
            mBytesPerPacket: 2,
            mFramesPerPacket: 1,
            mBytesPerFrame: 2,
            mChannelsPerFrame: 1,
            mBitsPerChannel: 16,
            mReserved: 0)
        var format: CMAudioFormatDescription?
        CMAudioFormatDescriptionCreate(
            allocator: kCFAllocatorDefault, asbd: &asbd,
            layoutSize: 0, layout: nil, magicCookieSize: 0, magicCookie: nil,
            extensions: nil, formatDescriptionOut: &format)
        let formatDesc = try #require(format)

        // No languageCode → the tracks are written untagged ("und").
        let inputs = (0..<2).map { _ -> AVAssetWriterInput in
            let input = AVAssetWriterInput(mediaType: .audio, outputSettings: nil,
                                           sourceFormatHint: formatDesc)
            input.expectsMediaDataInRealTime = false
            return input
        }
        for input in inputs { writer.add(input) }
        writer.add(AVAssetWriterInputGroup(inputs: inputs, defaultInput: inputs[0]))

        try #require(writer.startWriting(), "startWriting: \(String(describing: writer.error))")
        writer.startSession(atSourceTime: .zero)

        let sampleRate = 8000
        let seconds = 120
        let frames = sampleRate * seconds
        let byteCount = frames * 2

        for input in inputs {
            var blockOut: CMBlockBuffer?
            CMBlockBufferCreateWithMemoryBlock(
                allocator: kCFAllocatorDefault, memoryBlock: nil, blockLength: byteCount,
                blockAllocator: kCFAllocatorDefault, customBlockSource: nil,
                offsetToData: 0, dataLength: byteCount, flags: 0, blockBufferOut: &blockOut)
            let block = try #require(blockOut)
            CMBlockBufferFillDataBytes(with: 0, blockBuffer: block,
                                       offsetIntoDestination: 0, dataLength: byteCount)

            var sampleOut: CMSampleBuffer?
            CMAudioSampleBufferCreateReadyWithPacketDescriptions(
                allocator: kCFAllocatorDefault, dataBuffer: block,
                formatDescription: formatDesc, sampleCount: frames,
                presentationTimeStamp: .zero, packetDescriptions: nil,
                sampleBufferOut: &sampleOut)
            let sampleBuffer = try #require(sampleOut)

            while !input.isReadyForMoreMediaData {
                try await Task.sleep(nanoseconds: 50_000_000)
            }
            #expect(input.append(sampleBuffer), "append audio samples")
            input.markAsFinished()
        }
        await writer.finishWriting()
        try #require(writer.status == .completed,
                     "fixture export failed: \(String(describing: writer.error))")
        return url
    }
}
