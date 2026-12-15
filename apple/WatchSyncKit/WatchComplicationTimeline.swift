//
//  WatchComplicationTimeline.swift
//  WatchSyncKit
//
//  PURE timeline logic for the watch-face complication that flips through
//  a folder of synced images (Phase 3 — platform extras). Foundation-only
//  so it compiles into the widget extension AND the test target.
//
//  The complication advances through the chosen folder's images on a fixed
//  cadence. WidgetKit asks a TimelineProvider for an array of dated entries;
//  this type builds that schedule deterministically:
//
//    - given an ordered list of image identifiers and a start date, emit one
//      entry per step, `interval` seconds apart, cycling back to the first
//      image after the last,
//    - `count` entries are produced so WidgetKit has a runway before it must
//      refresh (watchOS budgets complication refreshes, so we hand it a
//      block of upcoming frames rather than one-at-a-time).
//
//  No image DECODING happens here (that's the extension's job, off the
//  cached poster bytes) — only the WHICH-image-WHEN schedule, which is the
//  part worth testing.
//

import Foundation

/// One scheduled complication frame: show image `imageID` at `date`.
public struct WatchComplicationFrame: Equatable, Sendable {
    public let date: Date
    /// Index into the folder's ordered image list (stable, for the provider
    /// to resolve to cached bytes). nil when the folder has no images.
    public let imageIndex: Int?
    public let imageID: String?

    public init(date: Date, imageIndex: Int?, imageID: String?) {
        self.date = date
        self.imageIndex = imageIndex
        self.imageID = imageID
    }
}

public enum WatchComplicationTimeline {

    /// Default seconds between complication image flips. watchOS will not
    /// honour very short intervals for background complication refreshes,
    /// but the entries are pre-baked so each cached frame still flips on
    /// schedule within a single timeline.
    public static let defaultInterval: TimeInterval = 60 * 15  // 15 minutes

    /// Build a deterministic schedule of `count` frames starting at `start`,
    /// `interval` seconds apart, cycling through `imageIDs`.
    ///
    /// - Empty `imageIDs` ⇒ a single placeholder frame at `start` with nil
    ///   image (the provider renders the "no images" state).
    /// - `startIndex` lets the schedule begin partway through the folder
    ///   (e.g. resume where the last timeline left off); it is taken modulo
    ///   the image count so any value is safe.
    public static func frames(
        imageIDs: [String],
        start: Date,
        interval: TimeInterval = defaultInterval,
        count: Int = 12,
        startIndex: Int = 0
    ) -> [WatchComplicationFrame] {
        let safeCount = max(1, count)
        let safeInterval = interval > 0 ? interval : defaultInterval
        guard !imageIDs.isEmpty else {
            return [WatchComplicationFrame(date: start, imageIndex: nil, imageID: nil)]
        }
        let n = imageIDs.count
        let base = ((startIndex % n) + n) % n  // normalise negatives
        return (0..<safeCount).map { step in
            let idx = (base + step) % n
            return WatchComplicationFrame(
                date: start.addingTimeInterval(Double(step) * safeInterval),
                imageIndex: idx,
                imageID: imageIDs[idx])
        }
    }

    /// The image index to RESUME from when the next timeline is requested at
    /// `reloadDate`, given the same schedule parameters. Keeps the rotation
    /// moving forward across WidgetKit reloads instead of restarting at 0.
    public static func resumeIndex(
        imageCount: Int,
        framesPerTimeline: Int,
        previousStartIndex: Int = 0
    ) -> Int {
        guard imageCount > 0 else { return 0 }
        let advanced = previousStartIndex + max(1, framesPerTimeline)
        return ((advanced % imageCount) + imageCount) % imageCount
    }

    /// When WidgetKit should ask for the next timeline: just after the LAST
    /// frame's date, so the rotation continues seamlessly.
    public static func reloadDate(
        afterLastFrame frames: [WatchComplicationFrame],
        interval: TimeInterval = defaultInterval
    ) -> Date {
        let safeInterval = interval > 0 ? interval : defaultInterval
        let last = frames.last?.date ?? Date()
        return last.addingTimeInterval(safeInterval)
    }
}
