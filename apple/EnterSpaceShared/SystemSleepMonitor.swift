//
//  SystemSleepMonitor.swift
//  Enter Space
//
//  Remembers when the machine last slept, so a run the sleep killed can be
//  told apart from a run that actually failed.
//

import Foundation
#if os(macOS)
import AppKit
#endif

/// When the system last went to sleep and last woke.
///
/// Why this exists: a backup that is running when the Mac sleeps is recorded
/// as FAILED, and on a laptop that means almost every scheduled sync shows a
/// red badge every day. The chain is:
///
///   1. The machine sleeps mid-run. `DisplayAwakeManager` claims to be
///      "keeping display awake" but on macOS it takes no power assertion at
///      all, and a clamshell sleep could not be prevented anyway.
///   2. Every socket dies.
///   3. On wake, `Rclone.setupSystemWakeObserver` probes the RC and, finding
///      it unresponsive, calls `start()` — which restarts the RC server.
///   4. The restarted server has no memory of the running job, so the poll
///      loop gets `{"error": "job not found"}` with no `finished` field,
///      counts its strikes and throws.
///   5. That throw lands in the generic failure path and is recorded as
///      `.failed`, because nothing there knows a sleep happened.
///
/// Only step 5 is wrong. A run whose job vanished because the machine slept
/// has an UNKNOWN result, not a failed one — the same thing
/// `reconcileOrphanedExecutionsAtLaunch` already says about a run that was
/// still marked running at launch. `.interrupted` is that verdict: it is
/// environmental, it never interrupts the owner on a first occurrence, and it
/// does not accuse a destination that was working fine when the lid closed.
///
/// Deliberately NOT trying to keep the machine awake. A user who closes the
/// lid means it; the fix is to report the outcome honestly, not to fight the
/// power manager.
enum SystemSleepMonitor {

    // `nonisolated` on every member, for the same reason AppSuspensionGate
    // documents at length: some targets build with
    // SWIFT_DEFAULT_ACTOR_ISOLATION = MainActor, under which even the lock
    // becomes MainActor-isolated and a sync — which starts off the main actor
    // — could not read this.

    /// nonisolated(unsafe): every access goes through `lock`.
    private nonisolated static let lock = NSLock()
    private nonisolated(unsafe) static var lastSleep: Date?
    private nonisolated(unsafe) static var lastWake: Date?
    private nonisolated(unsafe) static var installed = false

    /// Install the observers. Idempotent; call once at launch.
    nonisolated static func install() {
        #if os(macOS)
        lock.lock()
        if installed {
            lock.unlock()
            return
        }
        installed = true
        lock.unlock()

        let center = NSWorkspace.shared.notificationCenter
        center.addObserver(forName: NSWorkspace.willSleepNotification,
                           object: nil, queue: nil) { _ in
            lock.lock(); lastSleep = Date(); lock.unlock()
            print("🌙 [Sleep] system is going to sleep — runs in flight will be recorded as interrupted, not failed")
        }
        center.addObserver(forName: NSWorkspace.didWakeNotification,
                           object: nil, queue: nil) { _ in
            lock.lock(); lastWake = Date(); lock.unlock()
            print("☀️ [Sleep] system woke")
        }
        #endif
    }

    /// True when the machine slept at any point since `date`.
    ///
    /// The window is deliberately generous at the tail: rclone's job does not
    /// die at the instant of sleep, it dies when something notices the socket
    /// is gone, which can be a minute after the wake. A failure that lands in
    /// that shadow is still the sleep's doing.
    nonisolated static func didSleep(since date: Date) -> Bool {
        #if os(macOS)
        lock.lock()
        defer { lock.unlock() }
        guard let lastSleep else { return false }
        if lastSleep >= date { return true }
        // Slept before the run began, but the wake landed inside it: the run
        // started during a dark wake and the machine went back down.
        if let lastWake, lastWake >= date, lastWake >= lastSleep { return true }
        return false
        #else
        return false
        #endif
    }

    /// For logging: when the last sleep was, if any.
    nonisolated static var lastSleepAt: Date? {
        lock.lock()
        defer { lock.unlock() }
        return lastSleep
    }
}
