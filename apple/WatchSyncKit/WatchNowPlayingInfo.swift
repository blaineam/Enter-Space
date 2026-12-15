//
//  WatchNowPlayingInfo.swift
//  WatchSyncKit
//
//  PURE builder for the watch player's Now Playing payload (Phase 3 —
//  platform extras). Produces the key/value dictionary the runtime hands
//  to MPNowPlayingInfoCenter, keyed by the SAME string constants
//  MediaPlayer uses, but WITHOUT importing MediaPlayer here so this stays
//  Foundation-only and compiles into the phone app + watch app + tests.
//
//  Why this matters on watchOS:
//    - Populating MPNowPlayingInfoCenter is what makes synced audio show
//      up in the system Now Playing card (and on the watch face's
//      Now Playing complication), and it is the supported surface that
//      exposes the SYSTEM OUTPUT-ROUTE control — watchOS has no public
//      AVRoutePickerView equivalent, so Now Playing is the route path.
//    - The runtime layer (WatchNowPlayingController) maps these keys onto
//      the real MPMediaItemProperty* / MPNowPlayingInfoProperty* constants
//      and sets the center. Keeping the SHAPE here lets us unit-test the
//      population logic (title/elapsed/duration/rate) deterministically.
//

import Foundation

/// The MediaPlayer dictionary keys we populate, spelled out so this file
/// needn't import MediaPlayer. The runtime maps these to the real
/// `MPMediaItemPropertyTitle` etc. — which are documented to equal these
/// literal strings — via `WatchNowPlayingKey.systemKey`.
public enum WatchNowPlayingKey: String, CaseIterable, Sendable {
    case title          = "MPMediaItemPropertyTitle"
    case albumTitle     = "MPMediaItemPropertyAlbumTitle"
    case playbackDuration = "MPMediaItemPropertyPlaybackDuration"
    case elapsedTime    = "MPNowPlayingInfoPropertyElapsedPlaybackTime"
    case playbackRate   = "MPNowPlayingInfoPropertyPlaybackRate"
    case mediaType      = "MPNowPlayingInfoPropertyMediaType"
}

/// MPNowPlayingInfoMediaType raw values (audio = 1, video = 2). Kept as a
/// plain Int so this file stays MediaPlayer-free.
public enum WatchNowPlayingMediaType: Int, Sendable {
    case audio = 1
    case video = 2
}

/// Immutable description of what the player is currently showing, from
/// which the Now Playing dictionary is derived. The runtime fills this in
/// from the AVPlayer / current manifest entry.
public struct WatchNowPlayingState: Equatable, Sendable {
    public var title: String
    public var albumTitle: String?
    public var duration: TimeInterval
    public var elapsed: TimeInterval
    public var isPlaying: Bool
    public var isAudio: Bool

    public init(
        title: String,
        albumTitle: String? = nil,
        duration: TimeInterval,
        elapsed: TimeInterval,
        isPlaying: Bool,
        isAudio: Bool
    ) {
        self.title = title
        self.albumTitle = albumTitle
        self.duration = duration
        self.elapsed = elapsed
        self.isPlaying = isPlaying
        self.isAudio = isAudio
    }
}

public enum WatchNowPlayingInfo {

    /// Build the Now Playing info dictionary (string-keyed) for a state.
    /// Only finite, non-negative time values are emitted; the playback
    /// rate is 1.0 when playing and 0.0 when paused (the system reads this
    /// to drive the scrubber and the play/pause glyph). Artwork is set
    /// separately by the runtime (it needs MPMediaItemArtwork / UIImage).
    public static func dictionary(for state: WatchNowPlayingState) -> [String: Any] {
        var info: [String: Any] = [:]
        info[WatchNowPlayingKey.title.rawValue] = state.title
        if let album = state.albumTitle, !album.isEmpty {
            info[WatchNowPlayingKey.albumTitle.rawValue] = album
        }
        if state.duration.isFinite, state.duration > 0 {
            info[WatchNowPlayingKey.playbackDuration.rawValue] = state.duration
        }
        if state.elapsed.isFinite, state.elapsed >= 0 {
            // Clamp to duration so a stale elapsed can't exceed the bar.
            let clamped = state.duration > 0 ? min(state.elapsed, state.duration) : state.elapsed
            info[WatchNowPlayingKey.elapsedTime.rawValue] = clamped
        }
        info[WatchNowPlayingKey.playbackRate.rawValue] = state.isPlaying ? 1.0 : 0.0
        info[WatchNowPlayingKey.mediaType.rawValue] =
            (state.isAudio ? WatchNowPlayingMediaType.audio : WatchNowPlayingMediaType.video).rawValue
        return info
    }
}
