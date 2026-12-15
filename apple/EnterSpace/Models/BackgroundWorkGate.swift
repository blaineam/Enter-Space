//
//  BackgroundWorkGate.swift
//  Enter Space
//
//  Serializes the app's memory-HEAVY background pipelines so they never run at
//  the same time and blow past iOS's per-process memory limit. The app was
//  jetsam-killed at ~3.3 GB (reason: per-process-limit) when the offline mirror
//  sync (rclone, ~1.5 GB), the watch media transcode/encrypt pass, and the
//  Spotlight content-extraction crawl all overlapped — each loads/transcodes/
//  encrypts media, and their footprints stacked.
//
//  With the gate, only ONE of those passes runs at a time; the others await
//  their turn. Peak memory becomes ≈ the largest single pass instead of the sum.
//  A memory-pressure monitor lets long passes bail early when the system is
//  already tight.
//

import Foundation

/// FIFO async mutual-exclusion gate for heavy background passes. Not reentrant —
/// never call `run` from inside another `run` on the same logical pass.
actor BackgroundWorkGate {
    static let shared = BackgroundWorkGate()

    private var busy = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    /// Run `work` while holding the gate, serialized against every other heavy
    /// pass. Returns the work's result; rethrows its errors. The gate is always
    /// released, even on throw/cancellation of `work`.
    func run<T>(_ label: String, _ work: () async throws -> T) async rethrows -> T {
        await acquire()
        defer { release() }
        return try await work()
    }

    /// Acquire the gate (suspends until free). Pair with EXACTLY one `release()`.
    /// Prefer `run` where the work is a single expression; use acquire/release
    /// for large inline blocks that can't easily be wrapped in a closure.
    func acquire() async {
        if !busy {
            busy = true
            return
        }
        await withCheckedContinuation { waiters.append($0) }
        // Resumed by release() — gate ownership handed directly to us, stays busy.
    }

    func release() {
        if let next = waiters.first {
            waiters.removeFirst()
            next.resume()           // hand ownership to the next waiter
        } else {
            busy = false
        }
    }
}

extension Notification.Name {
    /// Posted when iOS signals memory pressure (warning/critical) — heavy passes
    /// should stop fetching new work and release what they can.
    static let esMemoryPressure = Notification.Name("EnterSpaceMemoryPressure")
}

/// Watches system memory pressure via a dispatch source and exposes a simple
/// `underPressure` flag plus an `.esMemoryPressure` notification. Heavy loops
/// check `BackgroundMemory.underPressure` and bail between items.
final class BackgroundMemory: @unchecked Sendable {
    static let shared = BackgroundMemory()

    private let lock = NSLock()
    private var _underPressure = false
    private var source: DispatchSourceMemoryPressure?

    var underPressure: Bool {
        lock.lock(); defer { lock.unlock() }
        return _underPressure
    }

    /// Begin monitoring. Idempotent; call once at launch.
    func start() {
        guard source == nil else { return }
        let src = DispatchSource.makeMemoryPressureSource(
            eventMask: [.warning, .critical], queue: .global(qos: .utility))
        src.setEventHandler { [weak self] in
            guard let self else { return }
            self.lock.lock(); self._underPressure = true; self.lock.unlock()
            NotificationCenter.default.post(name: .esMemoryPressure, object: nil)
            // Clear the flag after a cool-down so paused work can resume once the
            // system recovers (a fresh event re-sets it).
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 15) {
                self.lock.lock(); self._underPressure = false; self.lock.unlock()
            }
        }
        src.resume()
        source = src
    }
}
