//
//  ICloudIncrementalEvictor.swift
//  Enter Space
//
//  Evict each iCloud file as soon as the sync has finished reading it, rather
//  than letting the whole materialized set pile up until the run ends.
//
//  The first cut of self-eviction was a single post-sync pass. That is fine
//  arithmetically — the same files get evicted either way — but it inverts the
//  feature's entire purpose in the one case it exists for. Backing up an
//  offloaded iCloud tree materializes every file rclone reads, so a post-sync
//  pass holds ALL of it: measured on one real container tree, 28.83 GB across
//  6,389 files with a ~20 hour first run. On a Mac that only has "Optimize
//  Storage" enabled because it is short of space, that fills the disk for the
//  duration and only hands it back at the very end — or never, if the run is
//  interrupted before the pass runs at all.
//
//  Bounded instead: peak extra disk is roughly what rclone has in flight, not
//  the size of the source.
//

import Foundation
import OSLog

/// Per-file eviction driven by rclone's own completed-transfer reports.
///
/// Thread-safety: the poll loop touches this from whatever executor it happens
/// to be on, so every access is behind a lock. Deliberately NOT an actor — the
/// call site is a synchronous parse loop and hopping executors per completed
/// file would serialize the poll behind eviction I/O.
final class ICloudIncrementalEvictor: @unchecked Sendable {

    private let lock = NSLock()
    /// Path relative to the scan root → absolute URL. Shrinks as files are
    /// evicted, so the work per sweep is bounded by what actually completed.
    private var pending: [String: URL]
    private var summary = ICloudMaterializer.EvictionSummary()
    private let scanRoot: URL

    init(candidates: [URL], scanRoot: URL) {
        self.scanRoot = scanRoot.standardizedFileURL
        let rootPath = self.scanRoot.path
        var map: [String: URL] = [:]
        map.reserveCapacity(candidates.count)
        for url in candidates {
            let p = url.standardizedFileURL.path
            guard p.hasPrefix(rootPath + "/") else { continue }
            map[String(p.dropFirst(rootPath.count + 1))] = url
        }
        self.pending = map
    }

    var pendingCount: Int {
        lock.lock(); defer { lock.unlock() }
        return pending.count
    }

    /// rclone has finished with `relativePath`. If it was one of ours, put it
    /// back now — the transfer is complete, so nothing is still reading it.
    ///
    /// Safe to call with names that aren't candidates (the common case); those
    /// are a dictionary miss and cost nothing.
    func noteCompleted(_ relativePath: String) {
        lock.lock()
        guard let url = pending.removeValue(forKey: relativePath) else {
            lock.unlock()
            return
        }
        lock.unlock()

        let result = ICloudMaterializer.evictRematerialized([url])
        lock.lock()
        summary.evicted += result.evicted
        summary.untouched += result.untouched
        summary.skipped += result.skipped
        summary.reclaimedBytes += result.reclaimedBytes
        lock.unlock()
    }

    /// Everything rclone never reported as completed — skipped by filters,
    /// unchanged and therefore never read, or left over because the run was
    /// cancelled. Evicting is still correct: the pass only touches files that
    /// were dataless before the run and are materialized now.
    func drainRemaining() -> ICloudMaterializer.EvictionSummary {
        lock.lock()
        let leftovers = Array(pending.values)
        pending.removeAll()
        lock.unlock()

        if !leftovers.isEmpty {
            let result = ICloudMaterializer.evictRematerialized(leftovers)
            lock.lock()
            summary.evicted += result.evicted
            summary.untouched += result.untouched
            summary.skipped += result.skipped
            summary.reclaimedBytes += result.reclaimedBytes
            lock.unlock()
        }

        lock.lock(); defer { lock.unlock() }
        return summary
    }

    // MARK: - Registry
    //
    // The completed-transfer parse loop lives in fetchCompletedTransfers, which
    // only knows the sync's group name. Rather than thread an evictor through
    // three call sites and several signatures, active runs register here by
    // group.

    private static let registryLock = NSLock()
    nonisolated(unsafe) private static var registry: [String: ICloudIncrementalEvictor] = [:]

    static func register(_ evictor: ICloudIncrementalEvictor, forGroup group: String) {
        registryLock.lock(); defer { registryLock.unlock() }
        registry[group] = evictor
    }

    static func registered(forGroup group: String) -> ICloudIncrementalEvictor? {
        registryLock.lock(); defer { registryLock.unlock() }
        return registry[group]
    }

    @discardableResult
    static func unregister(group: String) -> ICloudIncrementalEvictor? {
        registryLock.lock(); defer { registryLock.unlock() }
        return registry.removeValue(forKey: group)
    }
}
