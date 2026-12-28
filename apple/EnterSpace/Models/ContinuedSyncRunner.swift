//
//  ContinuedSyncRunner.swift
//  Enter Space
//
//  Keeps a USER-STARTED sync ("Run Now") alive after the user leaves the app,
//  using an iOS 26 `BGContinuedProcessingTask`. Without it the run only gets the
//  ~30 s runway of a plain background-task assertion (`AppSuspensionGate`) and
//  iOS then suspends the process mid-copy — a 50 GB backup to a USB drive
//  never finishes unless the app stays in front.
//
//  Shape mirrors `WatchOptimizeBackgroundRunner`:
//    • submitted on the main actor while the app is foregrounded (the only time
//      the system allows it), from the user's tap,
//    • the launch handler does not run the sync itself — the sync already runs
//      in-process under `ScheduledSyncManager`; the task is the system's
//      permission to keep that process running. The handler mirrors the real
//      run's progress into the system progress pill and completes when the run
//      ends,
//    • GRACEFUL FALLBACK: older OS, a rejected submission, or a task that never
//      fires all leave the sync running exactly as before.
//
//  One fixed identifier (like the watch optimizer's), listed exactly in Info.plist's
//  BGTaskSchedulerPermittedIdentifiers. Several Run Now syncs share one task; it
//  ends when the last of them ends.
//

#if os(iOS)
import Foundation
import BackgroundTasks
import UIKit
import os

@MainActor
enum ContinuedSyncRunner {

    /// Registered once at launch; exactly the entry in Info.plist.
    static let taskIdentifier = "com.blainemiller.ReSpace.syncRun"

    private static let logger = os.Logger(subsystem: "com.blainemiller.ReSpace", category: "ContinuedSync")

    /// Runs started with Run Now that the task is (or will be) covering.
    private static var active: Set<UUID> = []
    /// True while the system has launched the task and it has not ended or expired.
    private static var taskRunning = false

    /// dasd expires a continued task whose progress is flat for ~30 s. A single huge
    /// file legitimately goes quiet that long, so nudge one unit at a time.
    private static let keepaliveInterval: TimeInterval = 20
    private static let totalUnits: Int64 = 1000

    private static var isUnitTestHost: Bool {
        ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
    }

    /// Registered once at launch alongside the other background tasks.
    static func register() {
        guard #available(iOS 26.0, *), !isUnitTestHost else { return }
        BGTaskScheduler.shared.register(forTaskWithIdentifier: taskIdentifier, using: nil) { task in
            guard let continued = task as? BGContinuedProcessingTask else {
                task.setTaskCompleted(success: false)
                return
            }
            handle(continued)
        }
        logger.notice("🔁 [ContinuedSync] registered")
    }

    /// Ask the system to keep this user-started run going in the background.
    /// Returns false when the caller just keeps the in-process run (always safe).
    @discardableResult
    static func requestKeepAlive(syncID: UUID, name: String) -> Bool {
        guard #available(iOS 26.0, *), !isUnitTestHost else { return false }
        // Submission is only legal while foregrounded; an intent or other background
        // launch simply keeps today's behaviour.
        guard UIApplication.shared.applicationState == .active else { return false }
        active.insert(syncID)
        // The task is already up: it covers this run too.
        if taskRunning { return true }
        BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: taskIdentifier)
        let request = BGContinuedProcessingTaskRequest(
            identifier: taskIdentifier,
            title: String(localized: "Syncing \(name)"),
            subtitle: String(localized: "Enter Space is copying your files…")
        )
        request.strategy = .fail   // never queue: fall back to the in-process run if refused
        do {
            try BGTaskScheduler.shared.submit(request)
            logger.notice("🔁 [ContinuedSync] submitted for \(LogRedaction.text(name), privacy: .public)")
            return true
        } catch {
            active.remove(syncID)
            logger.notice("🔁 [ContinuedSync] submit rejected (\(LogRedaction.text(error.localizedDescription), privacy: .public)) — staying in-process")
            return false
        }
    }

    /// The run ended. When the task has not fired yet and no other run needs it,
    /// withdraw the request; when it is running it notices and completes itself.
    static func runFinished(syncID: UUID) {
        guard #available(iOS 26.0, *), active.remove(syncID) != nil else { return }
        if active.isEmpty, !taskRunning {
            BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: taskIdentifier)
        }
    }

    @available(iOS 26.0, *)
    private static func handle(_ task: BGContinuedProcessingTask) {
        guard task.identifier == taskIdentifier else {
            task.setTaskCompleted(success: false)
            return
        }
        taskRunning = true
        logger.notice("🔁 [ContinuedSync] task FIRED")

        task.progress.totalUnitCount = totalUnits
        task.progress.completedUnitCount = 0

        let manager = ScheduledSyncManager.shared
        let work = Task { @MainActor in
            var lastNudge = Date()
            // The run may finish its bookkeeping a beat before/after the task fires.
            var waited = 0
            while !Task.isCancelled {
                if active.isEmpty && waited >= 2 { break }
                waited += 1

                let execs = manager.activeExecutions.filter { active.contains($0.syncId) }
                if !execs.isEmpty {
                    let fractions = execs.map { exec -> Double in
                        var f = exec.progress
                        if f <= 0, exec.totalBytes > 0 { f = Double(exec.bytesTransferred) / Double(exec.totalBytes) }
                        return max(0, min(f, 1))
                    }
                    let fraction = fractions.reduce(0, +) / Double(fractions.count)
                    // Never report completion while a run is still alive.
                    let target = min(Int64(fraction * Double(totalUnits)), totalUnits - 1)
                    if target > task.progress.completedUnitCount {
                        task.progress.completedUnitCount = target
                        lastNudge = Date()
                    }
                }
                if Date().timeIntervalSince(lastNudge) >= keepaliveInterval {
                    let next = min(task.progress.completedUnitCount + 1, totalUnits - 1)
                    task.progress.completedUnitCount = next
                    lastNudge = Date()
                }
                try? await Task.sleep(for: .seconds(1))
            }
            guard !Task.isCancelled else { return }
            taskRunning = false
            task.progress.completedUnitCount = totalUnits
            task.setTaskCompleted(success: true)
            logger.notice("🔁 [ContinuedSync] task completed")
        }

        // Arbitrary queue: complete first (thread-safe), then do bookkeeping on main.
        // The sync itself is NOT cancelled — it keeps running under the normal
        // background-task assertion until iOS suspends the app.
        task.expirationHandler = { [unowned task] in
            task.setTaskCompleted(success: false)
            Task { @MainActor in
                work.cancel()
                taskRunning = false
                logger.notice("🔁 [ContinuedSync] task EXPIRED — run continues until the app is suspended")
            }
        }
    }
}
#endif // os(iOS)
