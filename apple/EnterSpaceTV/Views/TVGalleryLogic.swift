//
//  TVGalleryLogic.swift
//  EnterSpaceTV
//
//  The decisions behind the Apple TV media gallery, pulled out of
//  TVMediaGalleryView so they can be unit tested without a Siri Remote:
//  next / previous navigation (plain, looped, shuffled), the loop-mode cycle,
//  what happens when a clip ends, scrub-step velocity scaling, the flat-crop
//  layer frame for SBS / TB video, and the small formatters. The view keeps
//  its @State and calls these with a snapshot, so behaviour is unchanged.
//

import Foundation
import CoreGraphics
import MediaStream

/// Snapshot of the gallery's navigation @State.
struct TVGalleryNavState: Equatable {
    var count: Int
    var currentIndex: Int
    var shuffleEnabled: Bool = false
    var shuffledOrder: [Int] = []
    var shufflePosition: Int = 0
    var loopMode: TVMediaGalleryView.LoopMode = .off
}

enum TVGalleryNav {

    /// What `navigateNext` should do after the state was advanced.
    enum Forward: Equatable {
        /// Loop-one: replay the current item.
        case restart
        /// End of the list with no loop: stop the slideshow, stay put.
        case stop
        /// Show the item at this index.
        case move(Int)
    }

    /// Index of the item after the current one, honouring shuffle and loop-all.
    /// Equals `currentIndex` when there is no next item. Used to preload the
    /// next still image.
    static func peekNext(_ s: TVGalleryNavState) -> Int {
        if s.shuffleEnabled {
            let nextPos = s.shufflePosition + 1
            if nextPos < s.shuffledOrder.count {
                return s.shuffledOrder[nextPos]
            } else if s.loopMode == .all {
                return s.shuffledOrder.first ?? s.currentIndex
            }
            return s.currentIndex
        }
        if s.currentIndex < s.count - 1 {
            return s.currentIndex + 1
        } else if s.loopMode == .all {
            return 0
        }
        return s.currentIndex
    }

    /// Advance. Mutates only the shuffle bookkeeping; the caller applies the
    /// returned action (and `setIndex`) itself. `makeOrder` builds a fresh
    /// shuffled order when a loop-all shuffle wraps; injectable for tests.
    static func forward(
        _ s: inout TVGalleryNavState,
        makeOrder: (Int) -> [Int] = { Array(0..<$0).shuffled() }
    ) -> Forward {
        if s.loopMode == .one { return .restart }

        if s.shuffleEnabled {
            s.shufflePosition += 1
            if s.shufflePosition >= s.shuffledOrder.count {
                guard s.loopMode == .all, s.count > 0 else { return .stop }
                s.shuffledOrder = makeOrder(s.count)
                s.shufflePosition = 0
            }
            return .move(s.shuffledOrder[s.shufflePosition])
        }
        if s.currentIndex < s.count - 1 {
            return .move(s.currentIndex + 1)
        } else if s.loopMode == .all {
            return .move(0)
        }
        return .stop
    }

    /// Step back. nil = already at the start with no wrap-around.
    static func backward(_ s: inout TVGalleryNavState) -> Int? {
        if s.shuffleEnabled {
            guard !s.shuffledOrder.isEmpty else { return nil }
            s.shufflePosition = max(0, min(s.shufflePosition - 1, s.shuffledOrder.count - 1))
            return s.shuffledOrder[s.shufflePosition]
        }
        if s.currentIndex > 0 {
            return s.currentIndex - 1
        } else if s.loopMode == .all {
            return s.count - 1
        }
        return nil
    }

    /// Fresh shuffled order plus the position of the current item inside it.
    static func shuffle(count: Int, currentIndex: Int,
                        makeOrder: (Int) -> [Int] = { Array(0..<$0).shuffled() }) -> (order: [Int], position: Int) {
        let order = makeOrder(count)
        return (order, order.firstIndex(of: currentIndex) ?? 0)
    }

    static func nextLoopMode(_ mode: TVMediaGalleryView.LoopMode) -> TVMediaGalleryView.LoopMode {
        switch mode {
        case .off: return .all
        case .all: return .one
        case .one: return .off
        }
    }

    static func loopIcon(_ mode: TVMediaGalleryView.LoopMode) -> String {
        switch mode {
        case .off, .all: return "repeat"
        case .one: return "repeat.1"
        }
    }

    // MARK: Start index

    /// Pre-built sessions (comics): the resolver's bookmark, clamped.
    static func clampedStartIndex(resolved: Int?, count: Int) -> Int {
        max(0, min(resolved ?? 0, count - 1))
    }

    /// Remote-file sessions: the tapped file's index when it survived
    /// companion filtering, else the requested index clamped to the list.
    static func startIndex(requested: Int, startFilename: String?, filenames: [String]) -> Int {
        if let name = startFilename, let found = filenames.firstIndex(of: name) {
            return found
        }
        return min(requested, max(filenames.count - 1, 0))
    }

    // MARK: Playback end / auto-loop

    enum PlaybackEnd: Equatable {
        /// Picker open: pause instead of looping so the dialog survives.
        case pause
        /// Seek to zero and play again.
        case replay
        case advance
        case none
    }

    static func playbackEnd(loopMode: TVMediaGalleryView.LoopMode,
                            slideshowActive: Bool,
                            projectionPickerOpen: Bool) -> PlaybackEnd {
        if projectionPickerOpen { return .pause }
        switch loopMode {
        case .one: return .replay
        case .all: return .advance
        case .off: return slideshowActive ? .advance : .none
        }
    }

    /// Clips under two minutes loop until the user navigates away.
    static let autoLoopCeiling: Double = 120

    static func shouldAutoLoop(duration: Double, alreadyApplied: Bool) -> Bool {
        !alreadyApplied && duration > 0 && duration < autoLoopCeiling
    }

    // MARK: Formatting

    /// "m:ss" or "h:mm:ss". Non-finite or negative input reads "0:00".
    static func formatTime(_ seconds: Double) -> String {
        guard seconds.isFinite && seconds >= 0 else { return "0:00" }
        let hrs = Int(seconds) / 3600
        let mins = (Int(seconds) % 3600) / 60
        let secs = Int(seconds) % 60
        if hrs > 0 {
            return "\(hrs):\(String(format: "%02d", mins)):\(String(format: "%02d", secs))"
        }
        return "\(mins):\(String(format: "%02d", secs))"
    }

    /// The scrub bar's own label: minutes keep counting past 59.
    static func formatScrubTime(_ seconds: Double) -> String {
        guard seconds.isFinite && seconds >= 0 else { return "0:00" }
        let mins = Int(seconds) / 60
        let secs = Int(seconds) % 60
        return "\(mins):\(String(format: "%02d", secs))"
    }

    /// "Track 2 — EN". Undetermined ("und") and empty tags are omitted.
    static func rawTrackLabel(index: Int, language: String?) -> String {
        var parts = ["Track \(index + 1)"]
        if let lang = language, !lang.isEmpty, lang != "und" {
            parts.append(lang.uppercased())
        }
        return parts.joined(separator: " — ")
    }

    // MARK: Scrubbing

    /// Seconds to move per left/right event. The step grows with how fast
    /// the Siri Remote is swiping (small gap between events = big step) and
    /// is capped at half the duration.
    static func scrubStep(interval: TimeInterval, duration: Double) -> Double {
        let base = max(duration * 0.005, 1.0)
        let multiplier: Double
        switch interval {
        case ..<0.04:  multiplier = 60
        case ..<0.08:  multiplier = 30
        case ..<0.15:  multiplier = 12
        case ..<0.30:  multiplier = 4
        default:       multiplier = 1
        }
        return min(base * multiplier, duration * 0.5)
    }

    /// Fraction of the bar to fill, 0...unbounded (callers clamp by width).
    static func scrubProgress(displayTime: Double, duration: Double) -> Double {
        guard duration > 0 else { return 0 }
        return displayTime / duration
    }
}

/// Layer frame for flat-crop stereo video (SBS / TB / half variants): the
/// wanted eye is aspect-fitted and centred, the other eye overflows and is
/// clipped. Non-crop projections and degenerate sizes return the bounds.
func tvCropLayerFrame(crop: VRProjection, viewBounds: CGRect, naturalSize: CGSize?) -> CGRect {
    let vw = viewBounds.width
    let vh = viewBounds.height
    guard vw > 0, vh > 0 else { return viewBounds }

    let ns = naturalSize ?? CGSize(width: 1920, height: 1080)
    guard ns.width > 0, ns.height > 0 else { return viewBounds }

    let eyeAspect: CGFloat
    switch crop {
    case .sbs:
        eyeAspect = (ns.width / 2) / ns.height
    case .hsbs:
        eyeAspect = ns.width / ns.height
    case .tb:
        eyeAspect = ns.width / (ns.height / 2)
    case .htb:
        eyeAspect = ns.width / ns.height
    default:
        return viewBounds
    }

    let displayW: CGFloat
    let displayH: CGFloat
    if eyeAspect > vw / vh {
        displayW = vw
        displayH = vw / eyeAspect
    } else {
        displayH = vh
        displayW = vh * eyeAspect
    }

    let offsetX = (vw - displayW) / 2
    let offsetY = (vh - displayH) / 2

    switch crop {
    case .sbs, .hsbs:
        return CGRect(x: offsetX, y: offsetY, width: displayW * 2, height: displayH)
    case .tb, .htb:
        return CGRect(x: offsetX, y: offsetY, width: displayW, height: displayH * 2)
    default:
        return viewBounds
    }
}
