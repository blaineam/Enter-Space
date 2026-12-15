//
//  WatchNowPlayingController.swift
//  EnterSpaceWatch
//
//  Bridges the PURE Now Playing payload (WatchSyncKit/WatchNowPlayingInfo)
//  to the watchOS runtime: MPNowPlayingInfoCenter (the system Now Playing
//  card + face complication) and MPRemoteCommandCenter (play/pause/next/
//  previous from the system controls and BT remotes).
//
//  WHY (Phase 3 — platform extras):
//    1. BACKGROUND AUDIO — together with the `audio` UIBackgroundMode and
//       the `.playback` AVAudioSession category (already configured in
//       WatchPlayerModel), populating Now Playing is what lets the system
//       keep audio running with the wrist down and surface the controls.
//    2. OUTPUT ROUTE — watchOS exposes NO public programmatic output-route
//       picker (AVRoutePickerView is UIKit/iOS-only; there is no watchOS
//       API to PRESENT the route sheet). The supported path to the system
//       output-route control is the Now Playing card, so wiring Now Playing
//       is what makes that route button reachable for the user.
//
//  The remote-command targets call back into the WatchPlayerModel; the
//  model owns all transport state. This object is a thin adapter.
//

import Foundation
import MediaPlayer
import UIKit

@MainActor
final class WatchNowPlayingController {

    private let center = MPNowPlayingInfoCenter.default()
    private let commands = MPRemoteCommandCenter.shared()
    private var wired = false

    /// Install remote-command handlers. `model` is held weakly inside the
    /// closures so the controller never retains the player.
    func attachCommands(
        play: @escaping () -> Void,
        pause: @escaping () -> Void,
        toggle: @escaping () -> Void,
        next: @escaping () -> Void,
        previous: @escaping () -> Void,
        seek: @escaping (TimeInterval) -> Void
    ) {
        guard !wired else { return }
        wired = true

        commands.playCommand.isEnabled = true
        commands.playCommand.addTarget { _ in play(); return .success }

        commands.pauseCommand.isEnabled = true
        commands.pauseCommand.addTarget { _ in pause(); return .success }

        commands.togglePlayPauseCommand.isEnabled = true
        commands.togglePlayPauseCommand.addTarget { _ in toggle(); return .success }

        commands.nextTrackCommand.isEnabled = true
        commands.nextTrackCommand.addTarget { _ in next(); return .success }

        commands.previousTrackCommand.isEnabled = true
        commands.previousTrackCommand.addTarget { _ in previous(); return .success }

        commands.changePlaybackPositionCommand.isEnabled = true
        commands.changePlaybackPositionCommand.addTarget { event in
            guard let e = event as? MPChangePlaybackPositionCommandEvent else { return .commandFailed }
            seek(e.positionTime)
            return .success
        }
    }

    /// Translate the pure layer's string keys to the real MediaPlayer
    /// property constants. (The raw values are documented to equal these
    /// constants, but mapping explicitly insulates us from any SDK drift.)
    private static func systemKey(_ key: String) -> String {
        switch WatchNowPlayingKey(rawValue: key) {
        case .title:            return MPMediaItemPropertyTitle
        case .albumTitle:       return MPMediaItemPropertyAlbumTitle
        case .playbackDuration: return MPMediaItemPropertyPlaybackDuration
        case .elapsedTime:      return MPNowPlayingInfoPropertyElapsedPlaybackTime
        case .playbackRate:     return MPNowPlayingInfoPropertyPlaybackRate
        case .mediaType:        return MPNowPlayingInfoPropertyMediaType
        case .none:             return key
        }
    }

    /// Publish the current Now Playing info (built by the pure layer) plus
    /// artwork. Pass `artwork` nil to leave any existing artwork unchanged
    /// for a metadata-only refresh (e.g. elapsed/rate ticks).
    func update(state: WatchNowPlayingState, artwork: UIImage?, replaceArtwork: Bool) {
        var info: [String: Any] = [:]
        for (k, v) in WatchNowPlayingInfo.dictionary(for: state) {
            info[Self.systemKey(k)] = v
        }
        if replaceArtwork {
            if let artwork {
                let mp = MPMediaItemArtwork(boundsSize: artwork.size) { _ in artwork }
                info[MPMediaItemPropertyArtwork] = mp
            }
        } else if let existing = center.nowPlayingInfo?[MPMediaItemPropertyArtwork] {
            info[MPMediaItemPropertyArtwork] = existing
        }
        center.nowPlayingInfo = info
        center.playbackState = state.isPlaying ? .playing : .paused
    }

    /// Lightweight refresh of just the transport-sensitive fields (elapsed
    /// time + rate) without rebuilding artwork — used on play/pause/seek.
    func refreshTransport(state: WatchNowPlayingState) {
        update(state: state, artwork: nil, replaceArtwork: false)
    }

    /// Tear down: clear Now Playing and disable the commands so a finished
    /// player doesn't keep a stale card or eat remote events.
    func clear() {
        center.nowPlayingInfo = nil
        center.playbackState = .stopped
        commands.playCommand.removeTarget(nil)
        commands.pauseCommand.removeTarget(nil)
        commands.togglePlayPauseCommand.removeTarget(nil)
        commands.nextTrackCommand.removeTarget(nil)
        commands.previousTrackCommand.removeTarget(nil)
        commands.changePlaybackPositionCommand.removeTarget(nil)
        wired = false
    }
}
