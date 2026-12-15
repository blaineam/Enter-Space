//
//  TVMusicDucking.swift
//  EnterSpaceTV
//
//  Lowers the Music player to almost silent while something else needs to be
//  heard (a video inside a Photos slideshow), then brings it back gradually.
//
//  The player keeps playing while ducked: only its volume moves, so the song
//  is where the listener expects it when the video ends. Several callers may
//  duck at once; the music comes back when the last of them lets go.
//

import AVFoundation
import Combine
import Foundation
import MediaStream

/// One volume move, from where the player is to where it should be.
nonisolated struct TVMusicVolumeRamp: Equatable, Sendable {
    var from: Float
    var to: Float
    /// Seconds.
    var duration: TimeInterval

    /// The volume `elapsed` seconds into the move. Eased at both ends so the
    /// start and finish are not heard as steps.
    func volume(atElapsed elapsed: TimeInterval) -> Float {
        guard duration > 0, elapsed < duration else { return to }
        guard elapsed > 0 else { return from }
        let t = Float(elapsed / duration)
        let eased = t * t * (3 - 2 * t)
        return from + (to - from) * eased
    }

    func isFinished(atElapsed elapsed: TimeInterval) -> Bool { elapsed >= duration }
}

nonisolated enum TVMusicDucking {
    /// Almost silent: still audible in a quiet room, never over speech.
    static let duckedVolume: Float = 0.04
    static let fullVolume: Float = 1
    /// Down quickly, so the video's first words are not covered.
    static let duckDuration: TimeInterval = 0.4
    /// Back up slowly.
    static let restoreDuration: TimeInterval = 2.5
    /// Seconds between volume updates.
    static let step: TimeInterval = 1.0 / 30.0

    /// The move from `current` towards ducked or full volume. A move that
    /// starts part-way (a restore interrupted by the next video) takes the
    /// matching share of the time, so the rate of change stays the same.
    static func ramp(from current: Float, ducked: Bool) -> TVMusicVolumeRamp {
        let target = ducked ? duckedVolume : fullVolume
        let full = ducked ? duckDuration : restoreDuration
        let span = fullVolume - duckedVolume
        let share = span > 0 ? min(1, abs(target - current) / span) : 0
        return TVMusicVolumeRamp(from: current, to: target, duration: full * TimeInterval(share))
    }
}

@MainActor
final class TVMusicDucker: ObservableObject {
    /// Drives the shared Music player.
    static let shared = TVMusicDucker(
        apply: { volume in MediaPlaybackService.shared.sharedAudioPlayer?.volume = volume },
        observesPlayer: true)

    /// True from the first `duck` until the last `restore`.
    @Published private(set) var isDucked = false
    /// The volume most recently sent to the player, 0...1.
    private(set) var volume: Float = TVMusicDucking.fullVolume

    private let apply: (Float) -> Void
    private let sleep: (TimeInterval) async -> Void
    private var owners: Set<String> = []
    private var rampTask: Task<Void, Never>?
    private var playerObserver: AnyCancellable?

    /// `apply` sets the player's volume. `sleep` waits between updates (tests
    /// pass one that returns at once).
    init(apply: @escaping (Float) -> Void,
         sleep: @escaping (TimeInterval) async -> Void = { seconds in
             try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
         },
         observesPlayer: Bool = false) {
        self.apply = apply
        self.sleep = sleep
        if observesPlayer {
            // The player is created with the first song; a song that starts
            // while ducked must start quiet.
            playerObserver = MediaPlaybackService.shared.$currentAudioMediaItem
                .receive(on: DispatchQueue.main)
                .sink { [weak self] _ in self?.reapply() }
        }
    }

    /// Lowers the music for `owner`. Safe to call repeatedly.
    func duck(for owner: String) {
        owners.insert(owner)
        update()
    }

    /// Lets go for `owner`; the music comes back once nobody is ducking.
    func restore(for owner: String) {
        owners.remove(owner)
        update()
    }

    /// Sends the current volume to the player again.
    func reapply() { apply(volume) }

    /// Resolves when the volume has stopped moving (tests).
    func awaitRamp() async { await rampTask?.value }

    private func update() {
        let ducked = !owners.isEmpty
        guard ducked != isDucked || rampTask == nil else { return }
        isDucked = ducked
        rampTask?.cancel()
        let ramp = TVMusicDucking.ramp(from: volume, ducked: ducked)
        rampTask = Task { [weak self] in
            var elapsed: TimeInterval = 0
            while !ramp.isFinished(atElapsed: elapsed) {
                await self?.sleep(TVMusicDucking.step)
                if Task.isCancelled { return }
                elapsed += TVMusicDucking.step
                self?.set(ramp.volume(atElapsed: elapsed))
            }
            self?.set(ramp.to)
        }
    }

    private func set(_ value: Float) {
        volume = value
        apply(value)
    }
}
