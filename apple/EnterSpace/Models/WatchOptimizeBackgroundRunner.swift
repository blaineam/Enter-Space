//
//  WatchOptimizeBackgroundRunner.swift
//  Enter Space
//
//  build-854 #3: keeps the "Sync to Watch" OPTIMIZE pass (downscale /
//  transcode photos → HEIC, video → HEVC, audio → AAC) alive when the
//  user leaves the app, using an iOS 26 `BGContinuedProcessingTask` — the
//  system progress pill keeps the user informed and the process keeps
//  running past the foreground.
//
//  Shape mirrors Pano Owl's ContinuedStitchRunner / IntentStitchActivity
//  (BGContinuedProcessingTask with real progress + graceful fallback):
//    • a single submit on the main queue while foregrounded,
//    • the launch handler drives WatchSyncManager.syncNow and reports
//      determinate progress to the task,
//    • GRACEFUL FALLBACK: when continued-processing is unavailable (older
//      OS, scheduler rejects the submission, or the task never fires),
//      the optimize pass still runs in-process so sync is never silently
//      dropped — exactly Pano Owl's foreground-hop fallback.
//
//  Unlike Pano Owl this is CPU/AVFoundation work, so it needs neither the
//  continued-processing.gpu entitlement nor a GPU resource request.
//

#if os(iOS)
import Foundation
import BackgroundTasks
import os

@MainActor
enum WatchOptimizeBackgroundRunner {

    static let taskIdentifier = "com.blainemiller.ReSpace.watchOptimize"

    /// True from the moment the system launches the continued-processing handler until it
    /// completes the task. Lets the in-process pass know whether a request is still pending.
    private static var handlerActive = false

    /// Called when the in-process pass has finished. If the system never launched the continued
    /// task for this pass (it was still pending), withdraw the request so its pill does not sit
    /// in the Dynamic Island for a pass that no longer exists. When the handler IS running it
    /// notices the pass ended and completes the task itself.
    static func passFinishedInProcess() {
        guard #available(iOS 26.0, *), !handlerActive else { return }
        BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: taskIdentifier)
        logger.notice("⌚️ [WatchOptimize] pass finished before the continued task started — request withdrawn")
    }
    private static let logger = os.Logger(subsystem: "com.blainemiller.ReSpace", category: "WatchOptimize")

    /// PRIORITY 3 — resumable checkpoint. Set when a continued task expires
    /// mid-pass (device lock / system reclaim) with items still to optimize, so
    /// the next app-foreground re-submits a fresh continued task to finish the
    /// remainder instead of waiting for the user to tap Sync again. The
    /// watch-sync engine is incremental (already-uploaded items skip via the
    /// persisted upload index — that index IS the checkpoint), so a resume just
    /// re-runs the pass and picks up where it left off. Persisted so a cold
    /// launch still resumes.
    private static let resumeNeededKey = "watchSync.optimizeResumeNeeded.v1"

    static var optimizeResumeNeeded: Bool {
        get { UserDefaults.standard.bool(forKey: resumeNeededKey) }
        set { UserDefaults.standard.set(newValue, forKey: resumeNeededKey) }
    }

    /// True when this OS can run a continued-processing task at all. The API
    /// landed in iOS 26; below that we always fall back to the in-process
    /// pass.
    static var isContinuedProcessingAvailable: Bool {
        if #available(iOS 26.0, *) { return true }
        return false
    }

    /// Registered once at launch (alongside the other BG tasks). The handler
    /// drives the watch sync pass and reports determinate progress to the
    /// system pill. Safe to call when the API is unavailable (no-op).
    static func register() {
        guard #available(iOS 26.0, *) else { return }
        BGTaskScheduler.shared.register(
            forTaskWithIdentifier: taskIdentifier,
            using: nil
        ) { task in
            guard let continued = task as? BGContinuedProcessingTask else {
                task.setTaskCompleted(success: false)
                return
            }
            handle(continued)
        }
        logger.notice("⌚️ [WatchOptimize] continued-processing task registered")
    }

    /// Request a backgrounded optimize pass. Returns true when the request
    /// was accepted (the launch handler will run); false when the caller
    /// should run the pass in-process instead (the graceful fallback).
    @discardableResult
    static func requestOptimizePass(trigger: String) -> Bool {
        guard #available(iOS 26.0, *) else { return false }
        // The submission must happen while foregrounded (same constraint
        // Pano Owl documents); the caller only invokes this from a
        // user-initiated Start-Syncing tap, which is foregrounded.
        let request = BGContinuedProcessingTaskRequest(
            identifier: taskIdentifier,
            title: "Optimizing for Apple Watch",
            subtitle: "Preparing your media…"
        )
        // CPU/AVFoundation transcode — no GPU resource requested.
        request.strategy = .fail   // don't queue indefinitely; fall back if rejected
        do {
            try BGTaskScheduler.shared.submit(request)
            logger.notice("⌚️ [WatchOptimize] submitted continued-processing request (\(LogRedaction.text(trigger), privacy: .public))")
            return true
        } catch {
            logger.notice("⌚️ [WatchOptimize] submit rejected (\(LogRedaction.text(error.localizedDescription), privacy: .public)) — running in-process")
            return false
        }
    }

    @available(iOS 26.0, *)
    private static func handle(_ task: BGContinuedProcessingTask) {
        logger.notice("⌚️ [WatchOptimize] continued-processing task FIRED — starting optimize pass")
        handlerActive = true
        let handlerStart = Date()

        // Latest real (completed,total) the engine has reported, so the
        // KEEPALIVE can nudge progress between ticks without ever overtaking
        // the encoder. `units` scales each item to 100 sub-units so a single
        // nudge reads as steady forward motion within one long transcode.
        let unitsPerItem: Int64 = 100
        let liveProgress = LiveProgress()

        // KEEPALIVE (Sami/Pano-Owl lesson a): dasd force-expires a continued
        // task whose progress hasn't moved for ~30 s, and a long single-video
        // transcode legitimately goes quiet between items — that silent
        // reclaim is exactly why the task "failed when run from background".
        // Nudge one unit every 20 s, clamped one unit below the next item
        // boundary so it can never pass the real encoder or report the pass
        // done early. Real updates always move further forward.
        let keepalive = Task { @MainActor in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(WatchOptimizeKeepalivePolicy.keepaliveInterval))
                if Task.isCancelled { break }
                let total = max(task.progress.totalUnitCount, unitsPerItem)
                // Ceiling: one unit below the current item's completion so the
                // pill never finishes an item the engine hasn't.
                let itemCeiling = (Int64(liveProgress.completedItems) + 1) * unitsPerItem - 1
                let ceiling = min(WatchOptimizeKeepalivePolicy.keepaliveCeiling(total: total), itemCeiling)
                let next = WatchOptimizeKeepalivePolicy.keepaliveNudge(
                    current: task.progress.completedUnitCount, ceiling: ceiling)
                task.progress.completedUnitCount = next
            }
        }

        let work = Task { @MainActor in
            // Bridge the watch sync engine's (completed,total) callback to the
            // system progress pill so the user sees real optimize progress.
            WatchSyncManager.shared.onProgress = { completed, total in
                guard total > 0 else { return }
                liveProgress.completedItems = completed
                liveProgress.lastRealProgress = Date()
                liveProgress.totalItems = total
                task.progress.totalUnitCount = Int64(total) * unitsPerItem
                task.progress.completedUnitCount = Int64(completed) * unitsPerItem
            }
            await WatchSyncManager.shared.syncNow(trigger: "bg-continued")
            // COALESCE-AWARE COMPLETION: `startOptimizePass` always starts the
            // pass in-process, so by the time this handler fires the syncNow
            // above usually hits the `isSyncing` guard and returns IMMEDIATELY.
            // Completing the task here dropped the keep-alive while the real
            // pass was still mid-transcode — the app then suspended with no
            // assertion the moment the user left it and got reclaimed
            // ("crashed in the background while syncing to the watch"). Stay
            // alive until the in-flight pass — whichever task drives it —
            // actually finishes; the onProgress bridge above keeps the pill's
            // progress honest either way.
            var abandoned = false
            while WatchSyncManager.shared.isSyncing, !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                // A hung pass must not hold the pill forever: the keepalive alone keeps the
                // system from expiring the task, so stop waiting when nothing has finished for a
                // long time (or the task has simply been up too long).
                if WatchOptimizeKeepalivePolicy.shouldAbandon(
                    sinceRealProgress: Date().timeIntervalSince(liveProgress.lastRealProgress),
                    sinceStart: Date().timeIntervalSince(handlerStart)) {
                    abandoned = true
                    break
                }
            }
            WatchSyncManager.shared.onProgress = nil
            keepalive.cancel()
            if abandoned {
                // Resumable: the next foreground re-runs the pass (the upload index is the checkpoint).
                optimizeResumeNeeded = true
                handlerActive = false
                logger.error("⌚️ [WatchOptimize] pass made no progress — releasing the continued task (will resume on next foreground)")
                task.setTaskCompleted(success: false)
                return
            }
            // Only a NON-expired completion may mark the pass done — after an
            // expiration cancel, the pass is still mid-flight and the
            // expiration handler has already checkpointed it as resumable.
            guard !Task.isCancelled else { return }
            // Pass ran to completion — no resume needed.
            optimizeResumeNeeded = false
            handlerActive = false
            task.setTaskCompleted(success: true)
            logger.notice("⌚️ [WatchOptimize] continued-processing task completed")
        }

        // The system calls this on an arbitrary queue, so it must not touch main-actor state
        // directly: with strict isolation checking that traps ("incorrect actor executor
        // assumption"), and a crashed app leaves the pill behind. Complete the task FIRST (the
        // system requires it promptly and the call is thread-safe), then do the bookkeeping on main.
        task.expirationHandler = { [unowned task] in
            task.setTaskCompleted(success: false)
            Task { @MainActor in
                handlerActive = false
                keepalive.cancel()
                work.cancel()
                WatchSyncManager.shared.onProgress = nil
                // CHECKPOINT the pass as resumable when items still need optimizing (the persisted
                // upload index is the checkpoint — the engine skips already-uploaded items), so the
                // next foreground re-submits a fresh task for the remainder.
                let remaining = max(0, liveProgress.totalItems - liveProgress.completedItems)
                if WatchOptimizeKeepalivePolicy.shouldResume(itemsRemaining: remaining) {
                    optimizeResumeNeeded = true
                    logger.notice("⌚️ [WatchOptimize] task EXPIRED with \(remaining) item(s) left — marked RESUMABLE; will re-submit on next foreground")
                } else {
                    optimizeResumeNeeded = false
                    logger.notice("⌚️ [WatchOptimize] task EXPIRED with nothing left to optimize")
                }
            }
        }
    }

    /// FOREGROUND RESUME (Sami/Pano-Owl lesson b): the app just came forward, so
    /// a fresh continued-processing submission is legal again. If a prior task
    /// expired mid-pass, re-run the optimize pass — guaranteed in-process via
    /// `startOptimizePass`, with the continued-processing keep-alive submitted
    /// alongside. Best-effort: clears the flag so we don't loop. Called on
    /// scene-phase `.active`.
    static func resumeIfNeeded() {
        guard optimizeResumeNeeded else { return }
        optimizeResumeNeeded = false
        guard !WatchSyncManager.shared.selections.isEmpty else { return }
        logger.notice("⌚️ [WatchOptimize] foreground resume — re-running optimize pass for the work an expired task left behind")
        WatchSyncManager.shared.startOptimizePass(trigger: "bg-resume")
    }

    /// Tiny main-actor box shared between the engine progress callback and the
    /// keepalive so the keepalive knows the current real item index.
    @MainActor
    private final class LiveProgress {
        var completedItems = 0
        var totalItems = 0
        var lastRealProgress = Date()
    }
}
#endif // os(iOS)
