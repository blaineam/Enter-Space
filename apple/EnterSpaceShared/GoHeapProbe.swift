//
//  GoHeapProbe.swift
//  Enter Space
//
//  Periodic sample of the Go runtime's heap, written to the app log.
//

import Foundation

// tvOS is excluded, not ported. That target builds with
// SWIFT_DEFAULT_ACTOR_ISOLATION = MainActor, which makes this file's whole
// dependency surface — RcloneWorkingConfig.confURL, RcloneConfCrypto,
// RcloneConfPasswordManager.password, Rclone.getInstance() — MainActor-isolated
// there, so nothing here can reach them synchronously off the main actor. It is
// dead code on tvOS regardless: the target's SwiftFileList compiles this file
// but not one of its callers (no ScheduledSyncManager, ScheduledSyncView,
// ScheduledSync or EnterSpaceApp). Marking the members MainActor instead would
// break the platforms that DO use it, where a sync starts off the main actor.
#if os(iOS) || os(macOS)

/// Reports what the embedded rclone runtime is holding.
///
/// Why this exists: `footprint` measured 3894 MB resident with a 6662 MB peak
/// on a Mac install, and `vmmap` put 3248 MB of it in untagged dirty regions.
/// Untagged was ASSUMED to mean the Go heap. The first sample this probe ever
/// took says otherwise:
///
///     [GoHeap] live=14MB inuse=18MB idle=49MB released=40MB unreturned=9MB
///              heapSys=67MB sys=76MB stacks=1MB objects=63919
///
/// — 76 MB of Go against an 870 MB resident process, with the RC socket
/// confirmed to belong to the main app rather than the File Provider (see
/// `StartRC`, which can run in either). Untagged is not a synonym for Go, and
/// the memory this app is criticised for is somewhere else.
///
/// Keeping the probe anyway, because one sample six minutes into a launch does
/// not describe a process that reached 5.5 GB over twelve hours. What it costs
/// is a line every five minutes; what it buys is knowing which side of the
/// bridge to look at. The two readings that matter:
///
///   * `live` large and staying large = something is RETAINED — the Fs cache
///     holding backends and their connection pools alive would look like this,
///     and so would the 76-87 SSH connections seen open with no sync running.
///   * `live` small while `unreturned` is large = Go is HOLDING SPANS it
///     already freed. Nothing leaked; the runtime simply has no ceiling —
///     nothing in the bridge calls `debug.SetMemoryLimit` or
///     `debug.FreeOSMemory`.
///   * Both small while RSS climbs = it is not Go at all, which is what the
///     first sample suggests and what a longer run needs to confirm.
///
/// `core/memstats` tells them apart. One line every five minutes into
/// `Documents/EnterSpace.log`, so the next time a run stalls the evidence is
/// already on disk instead of being something to go and reproduce.
///
/// One line every five minutes: ~288 lines a day against a log that already
/// carries per-file sync output.
enum GoHeapProbe {

    // `nonisolated` on every member, deliberately — same reason as
    // AppSuspensionGate, which documents it at length. Some targets build with
    // SWIFT_DEFAULT_ACTOR_ISOLATION = MainActor, under which even `lock`
    // becomes MainActor-isolated and the type stops being usable from the
    // background task that is its entire purpose. It fails to build, too:
    //     main actor-isolated static method 'report' cannot be called from
    //     outside of the actor
    // (Archive - tvOS). Every mutable member below is lock-guarded.

    /// rclone's `core/memstats`. Field names are the Go `runtime.MemStats`
    /// names the RC hands back verbatim.
    private struct MemStats: Decodable {
        let HeapAlloc: UInt64
        let HeapSys: UInt64
        let HeapIdle: UInt64
        let HeapInuse: UInt64
        let HeapReleased: UInt64
        let HeapObjects: UInt64
        let StackInuse: UInt64
        let Sys: UInt64
    }

    private nonisolated static let interval: UInt64 = 5 * 60 * 1_000_000_000
    /// The RC has to be up and something has to have run before a sample says
    /// anything, so the first one waits.
    private nonisolated static let firstSampleDelay: UInt64 = 60 * 1_000_000_000

    private nonisolated static let lock = NSLock()
    /// nonisolated(unsafe): every access goes through `lock`.
    private nonisolated(unsafe) static var started = false

    /// Idempotent. Safe to call before the RC server is listening — a failed
    /// sample is skipped, not retried tightly.
    nonisolated static func start() {
        lock.lock()
        if started {
            lock.unlock()
            return
        }
        started = true
        lock.unlock()

        Task.detached(priority: .utility) {
            try? await Task.sleep(nanoseconds: firstSampleDelay)
            while !Task.isCancelled {
                // Never wake the Go layer while the app is being suspended:
                // a request in flight across suspension is how the App Group
                // file lock produced 0xDEAD10CC. See AppSuspensionGate.
                if !AppSuspensionGate.isSuspending {
                    let outcome = await sample()
                    if let stats = outcome.stats {
                        report(stats)
                        noteFailure(nil)
                    } else {
                        // A probe that goes quiet on error is indistinguishable
                        // from a probe that is not running, which is the whole
                        // failure this file exists to avoid. Report on the
                        // transition only, so a wedged RC says so once rather
                        // than every five minutes forever.
                        noteFailure(outcome.failure ?? "unknown")
                    }
                }
                try? await Task.sleep(nanoseconds: interval)
            }
        }
    }

    private nonisolated static func sample() async -> (stats: MemStats?, failure: String?) {
        await withCheckedContinuation { continuation in
            // The callback form, NOT `requestAsync` — that one traps with
            // `fatalError("No data returned")` on an empty body, which is not
            // an acceptable failure mode for a diagnostic that runs forever.
            Rclone.getInstance().request(
                queryString: "core/memstats",
                jsonData: nil,
                timeout: 10,
                decodeAs: MemStats.self
            ) { stats, error in
                if let stats {
                    continuation.resume(returning: (stats, nil))
                } else {
                    // The RC is not up for the first stretch after launch
                    // (measured: still not listening 70 s in), so this is
                    // expected early and interesting later.
                    continuation.resume(returning: (nil, error.map { "\($0)" } ?? "no data and no error"))
                }
            }
        }
    }

    private nonisolated static func report(_ m: MemStats) {
        // `live` is what the last GC could not collect — the number that
        // decides leak vs. allocator retention. `unreturned` is memory Go has
        // finished with but is still charged for by the OS.
        let unreturned = m.HeapIdle >= m.HeapReleased ? m.HeapIdle - m.HeapReleased : 0
        let line = """
            [GoHeap] live=\(mb(m.HeapAlloc)) inuse=\(mb(m.HeapInuse)) \
            idle=\(mb(m.HeapIdle)) released=\(mb(m.HeapReleased)) \
            unreturned=\(mb(unreturned)) heapSys=\(mb(m.HeapSys)) \
            sys=\(mb(m.Sys)) stacks=\(mb(m.StackInuse)) objects=\(m.HeapObjects)
            """
        // The app's own `print` (Logger.swift shadows Swift's) — NOT
        // fputs(stderr). A Finder-launched app's stderr is /dev/null unless
        // StderrCapture installed its redirect, and it does not always win
        // that race: the process running when this was written had fd 2
        // pointing straight at /dev/null, so every byte written here would
        // have gone nowhere and this probe would have looked like it simply
        // never ran. The logger writes Documents/EnterSpace.log
        // unconditionally, timestamps each line, and rotates.
        print(line)
    }

    /// Last reported failure, so repeats stay quiet. Guarded by `lock`.
    private nonisolated(unsafe) static var lastFailure: String?

    private nonisolated static func noteFailure(_ reason: String?) {
        lock.lock()
        let changed = lastFailure != reason
        lastFailure = reason
        lock.unlock()
        guard changed, let reason else { return }
        print("[GoHeap] no sample: \(reason)")
    }

    private nonisolated static func mb(_ bytes: UInt64) -> String {
        String(format: "%.0fMB", Double(bytes) / 1_048_576)
    }
}

#endif
