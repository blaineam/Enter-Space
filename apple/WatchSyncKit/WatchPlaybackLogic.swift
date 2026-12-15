//
//  WatchPlaybackLogic.swift
//  WatchSyncKit
//
//  PURE, dependency-free playback logic for the Apple Watch media
//  player (Phase 1 — MediaStream parity). Foundation only: no
//  SwiftUI / AVFoundation / ImageIO, so the EnterSpaceWatch player view
//  stays a thin shell over decisions made (and unit-tested) here.
//
//  Mirrors the phone's MediaStream MediaGalleryView slideshow engine:
//    - repeat (loop) modes off / all / one,
//    - shuffle order that is STABLE for a session (computed once, walked
//      by position), re-shuffled only when looping the whole list,
//    - wait-for-end auto-advance gating (video / audio / animated images
//      play to their END; static images advance after the dwell time),
//    - animated-image whole-loop cover duration math.
//
//  Keep this file Foundation-only (matches WatchSyncModels.swift) so it
//  compiles into the phone app, the watch app, and the test target.
//

import Foundation

// MARK: - Repeat (loop) mode

/// Slideshow repeat mode. Raw values + ordering match the phone's
/// `LoopMode` so behaviour reads identically across devices.
public enum WatchRepeatMode: Int, CaseIterable, Sendable {
    /// Stop at the end of the list.
    case off
    /// Loop the entire list.
    case all
    /// Repeat the current item forever.
    case one

    /// Spelled out, for the player's overlay menu — a menu row carries a
    /// sentence, not a 13pt glyph the user has to decode.
    public var menuTitle: String {
        switch self {
        case .off: return "Repeat off"
        case .all: return "Repeat all"
        case .one: return "Repeat one"
        }
    }

    /// SF Symbol for the cycle control (parity with the phone).
    public var systemImageName: String {
        switch self {
        case .off: return "repeat.circle"
        case .all: return "repeat"
        case .one: return "repeat.1"
        }
    }

    public var label: String {
        switch self {
        case .off: return "Repeat Off"
        case .all: return "Repeat All"
        case .one: return "Repeat One"
        }
    }

    /// Cycle off → all → one → off.
    public func next() -> WatchRepeatMode {
        let all = WatchRepeatMode.allCases
        let i = all.firstIndex(of: self) ?? 0
        return all[(i + 1) % all.count]
    }
}

// MARK: - Per-item playback nature

/// Whether an item must play to its end before auto-advance, or advances
/// after a fixed dwell. Derived purely from `WatchMediaKind` plus an
/// "is animated image" flag the view computes from the file.
public enum WatchPlaybackNature: Equatable, Sendable {
    /// Static image: advance after the chosen slideshow dwell time.
    case staticImage
    /// Video / audio / animated image: advance only when playback of the
    /// item completes (its natural end, or — for animated images — the end
    /// of the computed whole-loop window).
    case playsToEnd
}

// MARK: - Animated-image duration math

public enum WatchAnimatedImage {
    /// Compute how long an animated image should be shown so it repeats
    /// CLEANLY to a whole-loop boundary and covers the chosen dwell:
    ///
    ///   - play an INTEGER number of full loops,
    ///   - that number is the smallest integer whose total ≥ the dwell,
    ///   - if ONE loop is already longer than the dwell, play exactly ONE
    ///     full loop (never cut a loop short).
    ///
    /// `loopDuration` is the length of one full animation loop (sum of the
    /// frame durations). A non-positive loop duration (not actually
    /// animated / undecodable) falls back to the dwell so the caller still
    /// advances. Mirrors `AnimatedImageHelper.calculateSlideshowDuration`.
    public static func displayDuration(
        loopDuration: TimeInterval,
        slideshowDuration: TimeInterval
    ) -> TimeInterval {
        guard loopDuration > 0 else { return slideshowDuration }
        let loops = max(1, Int(ceil(slideshowDuration / loopDuration)))
        return loopDuration * Double(loops)
    }

    /// The integer number of full loops chosen for the dwell (≥ 1).
    /// Exposed for tests / diagnostics.
    public static func loopCount(
        loopDuration: TimeInterval,
        slideshowDuration: TimeInterval
    ) -> Int {
        guard loopDuration > 0 else { return 1 }
        return max(1, Int(ceil(slideshowDuration / loopDuration)))
    }
}

// MARK: - Auto-advance gating

public enum WatchAdvanceGate {
    /// Whether the slideshow may auto-advance OFF the current item right
    /// now. Static images advance once their dwell has elapsed; play-to-end
    /// items advance only once their playback has reported completion —
    /// never mid-playback. This is the "wait for end" rule.
    ///
    /// - Parameters:
    ///   - nature: the current item's playback nature.
    ///   - dwellElapsed: for static images, whether the dwell timer fired.
    ///   - playbackCompleted: for play-to-end items, whether playback hit
    ///     its end (video/audio reached the end, or the animated-image
    ///     whole-loop window elapsed).
    public static func mayAdvance(
        nature: WatchPlaybackNature,
        dwellElapsed: Bool,
        playbackCompleted: Bool
    ) -> Bool {
        switch nature {
        case .staticImage: return dwellElapsed
        case .playsToEnd:  return playbackCompleted
        }
    }
}

// MARK: - Playlist navigation (repeat + shuffle)

/// Pure index navigator over a fixed-size playlist. Holds the current
/// position, the repeat mode, and (when shuffled) a stable shuffled order
/// for the session. All transitions — auto-advance, manual next/previous —
/// route through here so the watch view never re-implements the rules.
///
/// Shuffle stability: the shuffled order is generated ONCE (seedable for
/// tests) and walked by position; it is regenerated only when the list
/// loops in repeat-all, exactly like the phone.
public struct WatchPlaylistNavigator: Equatable, Sendable {

    public let count: Int
    public private(set) var index: Int
    public var repeatMode: WatchRepeatMode
    public private(set) var isShuffled: Bool
    /// Permutation of 0..<count when shuffled; empty otherwise.
    public private(set) var shuffledOrder: [Int]
    /// Position within `shuffledOrder` matching `index`.
    public private(set) var shufflePosition: Int

    public init(count: Int, startIndex: Int = 0, repeatMode: WatchRepeatMode = .all) {
        self.count = max(0, count)
        self.index = self.count == 0 ? 0 : min(max(0, startIndex), self.count - 1)
        self.repeatMode = repeatMode
        self.isShuffled = false
        self.shuffledOrder = []
        self.shufflePosition = 0
    }

    /// Outcome of an advance/back request.
    public enum Step: Equatable, Sendable {
        /// Move to a (possibly identical) index — used for sequential and
        /// shuffled moves and for wrap-around.
        case move(to: Int)
        /// Repeat the SAME current item (repeat-one, or a single-item list
        /// looping). The view replays the current item.
        case repeatCurrent
        /// End of the list reached with repeat off — stop the slideshow.
        case stop
    }

    // MARK: Shuffle

    /// Turn shuffle on/off. When turning on, the current item is pinned to
    /// the FRONT of the shuffled order (so playback continues from where
    /// the user is), exactly like the phone. `rng` is injectable for
    /// deterministic tests.
    public mutating func setShuffled<R: RandomNumberGenerator>(_ on: Bool, using rng: inout R) {
        isShuffled = on
        guard on, count > 0 else {
            shuffledOrder = []
            shufflePosition = 0
            return
        }
        var order = Array(0..<count)
        order.shuffle(using: &rng)
        if let pos = order.firstIndex(of: index) {
            order.remove(at: pos)
            order.insert(index, at: 0)
        }
        shuffledOrder = order
        shufflePosition = 0
    }

    public mutating func setShuffled(_ on: Bool) {
        var rng = SystemRandomNumberGenerator()
        setShuffled(on, using: &rng)
    }

    /// Re-shuffle for the next loop iteration (repeat-all wrap). Does NOT
    /// pin the current item — the next loop starts fresh, matching the
    /// phone's `reshuffleIndices`.
    private mutating func reshuffle<R: RandomNumberGenerator>(using rng: inout R) {
        var order = Array(0..<count)
        order.shuffle(using: &rng)
        shuffledOrder = order
    }

    // MARK: Cycle repeat

    public mutating func cycleRepeatMode() {
        repeatMode = repeatMode.next()
    }

    // MARK: Advance / back

    /// Compute the next step when AUTO-advancing (slideshow) or pressing
    /// the Next transport button. `rng` is used only when a repeat-all
    /// wrap re-shuffles. Mutates position state to match the returned step
    /// (except `.stop`, which leaves state untouched).
    public mutating func advance<R: RandomNumberGenerator>(using rng: inout R) -> Step {
        guard count > 0 else { return .stop }
        if repeatMode == .one { return .repeatCurrent }

        if isShuffled {
            let nextPos = shufflePosition + 1
            if nextPos >= shuffledOrder.count {
                switch repeatMode {
                case .off: return .stop
                case .all:
                    reshuffle(using: &rng)
                    shufflePosition = 0
                    let target = shuffledOrder.isEmpty ? index : shuffledOrder[0]
                    if target == index, count == 1 { return .repeatCurrent }
                    index = target
                    return .move(to: target)
                case .one: return .repeatCurrent
                }
            }
            shufflePosition = nextPos
            let target = shuffledOrder[nextPos]
            index = target
            return .move(to: target)
        }

        let nextIndex = index + 1
        if nextIndex >= count {
            switch repeatMode {
            case .off: return .stop
            case .all:
                if count == 1 { return .repeatCurrent }
                index = 0
                return .move(to: 0)
            case .one: return .repeatCurrent
            }
        }
        index = nextIndex
        return .move(to: nextIndex)
    }

    public mutating func advance() -> Step {
        var rng = SystemRandomNumberGenerator()
        return advance(using: &rng)
    }

    /// Move to the previous item (Previous transport button). Repeat-one is
    /// treated like repeat-all for manual back-navigation so the user can
    /// always step backwards (parity with the phone's previousItem, which
    /// returns early on .one — here we let the user move; auto-advance still
    /// honours .one via `advance`). Wraps under repeat-all.
    public mutating func back() -> Step {
        guard count > 0 else { return .stop }

        if isShuffled {
            let prevPos = shufflePosition - 1
            if prevPos < 0 {
                switch repeatMode {
                case .off, .one: return .repeatCurrent
                case .all:
                    shufflePosition = max(0, shuffledOrder.count - 1)
                    let target = shuffledOrder.isEmpty ? index : shuffledOrder[shufflePosition]
                    index = target
                    return .move(to: target)
                }
            }
            shufflePosition = prevPos
            let target = shuffledOrder[prevPos]
            index = target
            return .move(to: target)
        }

        let prevIndex = index - 1
        if prevIndex < 0 {
            switch repeatMode {
            case .off, .one: return .repeatCurrent
            case .all:
                index = count - 1
                return .move(to: count - 1)
            }
        }
        index = prevIndex
        return .move(to: prevIndex)
    }
}
