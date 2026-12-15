//
//  WatchOptimizeKeepalivePolicy.swift
//  WatchSyncKit
//
//  Pure keepalive + resume policy for the "Optimizing for Apple Watch"
//  BGContinuedProcessingTask (PRIORITY 3). Mirrors Sami's working
//  ResumableEncodePolicy so the watch-sync optimize/transcode pass survives
//  backgrounding the same way Sami's and Pano Owl's do:
//
//    (a) KEEPALIVE — `dasd` force-expires a continued task whose `progress`
//        hasn't moved for ~30 s, and a long single-video transcode
//        legitimately goes quiet between items. A tiny periodic nudge keeps
//        the task visibly alive so the system never reclaims it mid-pass
//        (the exact device symptom: the task "fails when run from
//        background"). The nudge is clamped below the real completed count so
//        it can never overtake the engine or report the pass done early.
//
//    (b) RESUME — locking the device / a pass that outlives one continued
//        window WILL expire the task. The watch-sync engine is already
//        incremental (already-uploaded items are skipped via the persisted
//        upload index — that index IS the checkpoint), so on expiration the
//        pass is marked RESUMABLE and the next app-foreground re-submits a
//        fresh continued task that finishes the remaining items, rather than
//        waiting for the user to tap Sync again.
//
//  All pure so the cadence + resume decision are unit-testable without
//  BGTaskScheduler.
//

import Foundation

public enum WatchOptimizeKeepalivePolicy {

    /// `dasd` marks a continued task stalled after ~30 s without progress
    /// movement; nudge well inside that window so a quiet transcode never
    /// looks dead.
    public static let keepaliveInterval: TimeInterval = 20

    /// One keepalive tick: nudge `current` toward `total` by a single unit,
    /// but never to/over `ceiling` (kept one unit shy of `total` so only a
    /// real success can report the pass complete) and never backwards.
    /// Returns the value to write to the progress object.
    public static func keepaliveNudge(current: Int64, ceiling: Int64) -> Int64 {
        guard current < ceiling else { return current }
        return current + 1
    }

    /// The highest a keepalive nudge may push `completed` for a pass of
    /// `total` units — one unit short of the end so the pill never hits 100 %
    /// from a keepalive alone.
    public static func keepaliveCeiling(total: Int64) -> Int64 {
        max(0, total - 1)
    }

    /// When a continued task expires, should the pass be made resumable? Yes
    /// whenever items still need optimizing — the persisted upload index lets
    /// a fresh pass finish the remainder. (If everything published there is
    /// nothing to resume.)
    public static func shouldResume(itemsRemaining: Int) -> Bool {
        itemsRemaining > 0
    }

    /// A pass whose engine has reported no real progress (an item finishing) for this long is
    /// treated as hung. The keepalive above would otherwise hold the system pill — "Optimizing for
    /// Apple Watch" in the Dynamic Island — for up to ~33 minutes per item, forever if the engine
    /// never returns.
    public static let stallLimit: TimeInterval = 10 * 60

    /// Hard ceiling on how long one continued task may stay up, however busy it looks.
    public static let maxTaskDuration: TimeInterval = 2 * 60 * 60

    /// Should the continued task stop waiting and finish (as failed, resumable)?
    public static func shouldAbandon(sinceRealProgress: TimeInterval, sinceStart: TimeInterval) -> Bool {
        sinceRealProgress >= stallLimit || sinceStart >= maxTaskDuration
    }
}
