//
//  MusicPlayer.swift
//  Enter Space
//
//  Plays a queue of Music library songs. It owns no audio engine of its own:
//  the queue is handed to MediaStream's `MediaPlaybackService`, the same
//  shared player the file browser uses, so songs stream through the in-process
//  ranged reader (and keep playing in the background or with the screen
//  locked), and the lock screen, Control Center, headphone buttons and CarPlay
//  Now Playing all work without a second set of remote-command handlers.
//
//  What this adds is the Music library's view of that player: which indexed
//  song is playing, the queue as tracks, and titles/covers taken from the
//  index instead of being re-read from the file.
//

import Combine
import CoreGraphics
import Foundation
import MediaPlayer
import MediaStream

#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif

/// One queued song, as the shared playback service sees it.
struct MusicTrackMediaItem: MediaItem {
    let id = UUID()
    let track: MusicTrack

    var type: MediaType { .audio }

    /// Identifies the song to the playback service across queue rebuilds.
    var diskCacheKey: String? { "music|\(track.id)|\(track.version)" }

    func loadAudioURL() async -> URL? {
        DirectStreamingURL.make(remote: track.remote, path: track.path)
    }

    func getAudioDuration() async -> TimeInterval? { track.duration }

    func getAudioMetadata() async -> AudioMetadata? {
        AudioMetadata(title: track.title, artist: track.artist, album: track.album,
                      trackNumber: track.trackNumber, year: track.year)
    }

    func loadImage() async -> PlatformImage? {
        guard let image = await MusicLibrary.shared.artwork(for: track) else { return nil }
        #if canImport(UIKit)
        return UIImage(cgImage: image)
        #else
        return NSImage(cgImage: image, size: NSSize(width: image.width, height: image.height))
        #endif
    }

    func loadVideoURL() async -> URL? { nil }
    func getAnimatedImageDuration() async -> TimeInterval? { nil }
    func getVideoDuration() async -> TimeInterval? { nil }
    func getShareableItem() async -> Any? { nil }
    func getCaption() async -> String? { track.title }
    func hasAudioTrack() async -> Bool { true }
}

@MainActor
final class MusicPlayer: ObservableObject {
    static let shared = MusicPlayer()

    /// The queue most recently started from the Music library, in the order
    /// it will play (already shuffled when shuffle is on).
    @Published private(set) var queue: [MusicTrack] = []
    /// Shuffle is owned here, not by the shared player: the queue handed to
    /// it is put in play order up front, so what plays next never depends on
    /// that player's own shuffle state.
    @Published private(set) var isShuffled = false {
        didSet {
            MPRemoteCommandCenter.shared().changeShuffleModeCommand.currentShuffleType = isShuffled ? .items : .off
        }
    }
    /// The queue as it was started, for turning shuffle back off.
    private var orderedQueue: [MusicTrack] = []
    /// The Music library song in the shared player, or nil when it is idle or
    /// playing something from elsewhere in the app.
    @Published private(set) var currentTrack: MusicTrack? {
        didSet { if oldValue?.id != currentTrack?.id { countedCurrentPlay = false } }
    }
    /// Whether the song now playing has already been counted as a play.
    private var countedCurrentPlay = false

    /// How far into a song counts as having played it: half of it, but no
    /// more than thirty seconds and no less than five.
    nonisolated static func playThreshold(duration: Double?) -> Double {
        min(30, max(5, (duration ?? 60) / 2))
    }

    let service = MediaPlaybackService.shared
    private var cancellables: Set<AnyCancellable> = []

    private init() {
        service.$currentAudioMediaItem
            .receive(on: DispatchQueue.main)
            .sink { [weak self] item in
                self?.currentTrack = (item as? MusicTrackMediaItem)?.track
            }
            .store(in: &cancellables)

        service.$currentTime
            .receive(on: DispatchQueue.main)
            .sink { [weak self] time in
                guard let self, !self.countedCurrentPlay, let track = self.currentTrack,
                      time >= Self.playThreshold(duration: track.duration) else { return }
                self.countedCurrentPlay = true
                MusicLibrary.shared.recordPlay(of: track)
            }
            .store(in: &cancellables)

        // CarPlay's shuffle and repeat buttons (and Control Center's) draw
        // their on/off state from these two system commands, and may send the
        // change through them instead of the button's own handler. Keep both
        // directions in step with the shared player.
        let center = MPRemoteCommandCenter.shared()
        center.changeShuffleModeCommand.isEnabled = true
        center.changeShuffleModeCommand.addTarget { [weak self] event in
            guard let event = event as? MPChangeShuffleModeCommandEvent else { return .commandFailed }
            Task { @MainActor in self?.setShuffled(event.shuffleType != .off) }
            return .success
        }
        center.changeRepeatModeCommand.isEnabled = true
        center.changeRepeatModeCommand.addTarget { [weak self] event in
            guard let event = event as? MPChangeRepeatModeCommandEvent else { return .commandFailed }
            Task { @MainActor in self?.setRepeat(Self.loopMode(for: event.repeatType)) }
            return .success
        }
        center.changeShuffleModeCommand.currentShuffleType = .off
        service.$loopMode
            .receive(on: DispatchQueue.main)
            .sink { mode in
                MPRemoteCommandCenter.shared().changeRepeatModeCommand.currentRepeatType = Self.repeatType(for: mode)
            }
            .store(in: &cancellables)
    }

    nonisolated static func repeatType(for mode: PlaybackLoopMode) -> MPRepeatType {
        switch mode {
        case .off: return .off
        case .all: return .all
        case .one: return .one
        }
    }

    nonisolated static func loopMode(for type: MPRepeatType) -> PlaybackLoopMode {
        switch type {
        case .off: return .off
        case .one: return .one
        case .all: return .all
        @unknown default: return .off
        }
    }

    /// Idempotent, unlike a toggle: a tap that reaches the app both through
    /// CarPlay's button and through the system command lands on one state.
    func setShuffled(_ shuffled: Bool) {
        lastModeChange = Date()
        guard isShuffled != shuffled else { return }
        isShuffled = shuffled
        // Re-order what is left around the song that is playing, without
        // interrupting it.
        guard let current = currentTrack, orderedQueue.contains(where: { $0.id == current.id }) else { return }
        applyQueue(startingWith: current, restart: false)
    }

    /// Song-by-song shuffle: random, then spread so songs from one album do
    /// not bunch together when the queue allows it. `first` leads.
    nonisolated static func shuffledOrder(_ tracks: [MusicTrack], first: MusicTrack?) -> [MusicTrack] {
        var pool = tracks.shuffled()
        var result: [MusicTrack] = []
        result.reserveCapacity(pool.count)
        if let first, let index = pool.firstIndex(where: { $0.id == first.id }) {
            result.append(pool.remove(at: index))
        }
        func albumKey(_ track: MusicTrack) -> String {
            MusicLibraryGrouping.normalized(track.album ?? "") + "\u{1}" + MusicLibraryGrouping.normalized(track.albumArtist ?? track.artist ?? "")
        }
        var remaining: [String: Int] = [:]
        for track in pool { remaining[albumKey(track), default: 0] += 1 }
        while !pool.isEmpty {
            let last = result.last.map(albumKey)
            // Among songs from a different album than the one just played,
            // take one from the album with the most songs still to come (the
            // random order breaks ties); that keeps a big album from being
            // left to play out in a row at the end.
            var pick = 0
            var best = -1
            for (index, track) in pool.enumerated() {
                let key = albumKey(track)
                guard key != last else { continue }
                let count = remaining[key] ?? 0
                if count > best { best = count; pick = index }
            }
            let chosen = pool.remove(at: pick)
            remaining[albumKey(chosen), default: 1] -= 1
            result.append(chosen)
        }
        return result
    }

    /// Hands the shared player the queue in play order. Its own shuffle stays
    /// off; `restart` false keeps the current song playing where it is.
    private func applyQueue(startingWith track: MusicTrack, restart: Bool) {
        if service.isShuffled { service.toggleShuffle() }
        let index: Int
        if isShuffled {
            queue = Self.shuffledOrder(orderedQueue, first: track)
            index = 0
        } else {
            queue = orderedQueue
            index = orderedQueue.firstIndex(where: { $0.id == track.id }) ?? 0
        }
        service.setPlaylist(queue.map(MusicTrackMediaItem.init(track:)), startIndex: index)
        if restart { Task { await service.jumpToIndex(index) } }
    }

    func setRepeat(_ mode: PlaybackLoopMode) {
        lastModeChange = Date()
        if service.loopMode != mode { service.loopMode = mode }
    }

    private var lastModeChange = Date.distantPast

    /// A toggle that lands right after the mode was just set is the same tap
    /// arriving a second way (CarPlay button handler and system command).
    private var modeJustChanged: Bool { Date().timeIntervalSince(lastModeChange) < 0.3 }

    var isActive: Bool { currentTrack != nil }

    /// Starts `tracks` at `index`. With `shuffled`, the chosen song plays
    /// first and the rest follow in random order.
    func play(_ tracks: [MusicTrack], startAt index: Int = 0, shuffled: Bool? = nil) {
        guard !tracks.isEmpty else { return }
        // CarPlay and the system's controls start songs without the library on screen.
        #if !os(tvOS)
        guard !MediaLibraryLockdown.isLocked(.music) else { return }
        #endif
        let start = min(max(index, 0), tracks.count - 1)

        #if os(iOS)
        // Only one thing plays at a time: a Theater title on the car screen stops.
        CarPlayTheaterPlayer.shared.stopIfPlaying()
        #endif
        // The background-capable audio session is keyed off this flag, and the
        // app turns it off when it goes to the background idle — which is
        // exactly the state CarPlay starts a song from.
        MediaStreamConfiguration.backgroundAudioEnabled = true
        service.reconfigureAudioSession()

        if let shuffled, shuffled != isShuffled {
            lastModeChange = Date()
            isShuffled = shuffled
        }
        orderedQueue = tracks
        applyQueue(startingWith: tracks[start], restart: true)
    }

    func playShuffled(_ tracks: [MusicTrack]) {
        guard !tracks.isEmpty else { return }
        play(tracks, startAt: Int.random(in: 0..<tracks.count), shuffled: true)
    }

    func togglePlayPause() { service.togglePlayPause() }
    func next() { service.nextTrack() }
    func previous() { service.previousTrack() }
    func seek(to seconds: Double) { service.seek(to: seconds) }
    func toggleShuffle() {
        guard !modeJustChanged else { return }
        setShuffled(!isShuffled)
    }

    func cycleRepeat() {
        guard !modeJustChanged else { return }
        setRepeat(service.loopMode.next())
    }

    /// Jumps to a song in the current queue.
    func jump(to track: MusicTrack) {
        guard let index = queue.firstIndex(where: { $0.id == track.id }) else { return }
        Task { await service.jumpToIndex(index) }
    }

    /// Ends playback and forgets the queue.
    func stop() {
        service.clearPlaylist()
        orderedQueue = []
        queue = []
        currentTrack = nil
    }

    /// Pauses Music playback (a video is about to take over the audio session).
    func pause() {
        if isActive, service.isPlaying { service.pause() }
    }
}
