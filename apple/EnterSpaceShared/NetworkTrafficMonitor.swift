//
//  NetworkTrafficMonitor.swift
//  Enter Space
//
//  Tracks real network I/O using Darwin getifaddrs() interface counters.
//  Captures ALL traffic (file transfers, API calls, directory listings, checksums)
//  by snapshotting interface byte counters before and after sync operations.
//
//  Handles parallel syncs: when multiple syncs overlap, each sync's share
//  of the interface delta is computed proportionally using core/stats bytes
//  as weights. When only one sync is active, it gets the full delta.
//

import Foundation
import Darwin

// MARK: - Interface byte snapshot

struct InterfaceBytes {
    var bytesIn: UInt64 = 0
    var bytesOut: UInt64 = 0

    var total: UInt64 { bytesIn + bytesOut }

    static func - (lhs: InterfaceBytes, rhs: InterfaceBytes) -> InterfaceBytes {
        // Saturating subtraction: if counters decreased (interface reset, counter
        // wrap, or different interface set between snapshots), treat delta as 0
        // rather than attempting wrap arithmetic that can overflow.
        let inDelta = lhs.bytesIn >= rhs.bytesIn ? lhs.bytesIn - rhs.bytesIn : 0
        let outDelta = lhs.bytesOut >= rhs.bytesOut ? lhs.bytesOut - rhs.bytesOut : 0
        return InterfaceBytes(bytesIn: inDelta, bytesOut: outDelta)
    }
}

// MARK: - Monitor

final class NetworkTrafficMonitor {
    static let shared = NetworkTrafficMonitor()
    private init() {}

    /// Reads current cumulative byte counters from all active network interfaces.
    func snapshot() -> InterfaceBytes {
        var result = InterfaceBytes()
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let first = ifaddr else { return result }
        defer { freeifaddrs(first) }

        var cursor: UnsafeMutablePointer<ifaddrs>? = first
        while let ifa = cursor {
            defer { cursor = ifa.pointee.ifa_next }

            guard let addr = ifa.pointee.ifa_addr else { continue }
            // AF_LINK gives us the data-link layer stats with byte counters
            guard addr.pointee.sa_family == UInt8(AF_LINK) else { continue }

            let name = String(cString: ifa.pointee.ifa_name)
            // en* = Wi-Fi/Ethernet, pdp_ip* = cellular (iOS), utun* = VPN, lo* = loopback (skip)
            guard name.hasPrefix("en") || name.hasPrefix("pdp_ip") || name.hasPrefix("utun") else { continue }

            guard let data = ifa.pointee.ifa_data else { continue }
            let ifData = data.assumingMemoryBound(to: if_data.self).pointee
            result.bytesIn += UInt64(ifData.ifi_ibytes)
            result.bytesOut += UInt64(ifData.ifi_obytes)
        }
        return result
    }

    // MARK: - Per-sync tracking

    private let lock = NSLock()
    private var activeSnapshots: [UUID: InterfaceBytes] = [:]

    /// Number of syncs currently being tracked.
    var activeSyncCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return activeSnapshots.count
    }

    /// Call at the start of a sync to capture the baseline network counters.
    func beginTracking(syncId: UUID) {
        let snap = snapshot()
        lock.lock()
        activeSnapshots[syncId] = snap
        lock.unlock()
    }

    /// Call at the end of a sync to get total bytes consumed.
    ///
    /// - Parameter coreStatsBytes: The file transfer bytes reported by rclone core/stats
    ///   for this sync. Used for proportional allocation when multiple syncs overlap.
    /// - Returns: Estimated real bytes for this sync (in + out), accounting for API overhead.
    ///
    /// When this sync was the only one active for its entire duration, returns the
    /// full interface delta. When other syncs overlapped, returns the larger of:
    ///   - core/stats bytes (known accurate for this sync's file transfers)
    ///   - interface delta / concurrent count (fair share of total traffic)
    ///
    /// The return value is now informational only — BandwidthStore drives the
    /// chart from rclone's core/stats (no group) sampler, so most callers
    /// invoke this just to release the per-sync baseline and ignore the result.
    @discardableResult
    func endTracking(syncId: UUID, coreStatsBytes: Int64 = 0) -> Int64 {
        let current = snapshot()
        lock.lock()
        let baseline = activeSnapshots.removeValue(forKey: syncId)
        // Count remaining active syncs (after removing this one)
        let othersActive = activeSnapshots.count
        lock.unlock()

        guard let baseline else {
            print("⚠️ NetworkTrafficMonitor: no baseline snapshot for sync \(syncId) — returning coreStatsBytes (\(coreStatsBytes))")
            return coreStatsBytes
        }
        let delta = current - baseline
        let rawDelta = Int64(clamping: delta.total)
        print("📊 NetworkTrafficMonitor: sync \(syncId) interface delta = \(rawDelta) bytes (in=\(delta.bytesIn), out=\(delta.bytesOut)), coreStats=\(coreStatsBytes), othersActive=\(othersActive)")

        if othersActive == 0 {
            // Only sync running — full delta is ours
            return max(rawDelta, coreStatsBytes)
        }

        // Multiple syncs overlapped. The raw delta includes other syncs' traffic.
        // Use core/stats as the baseline (accurate per-sync) and add a fair share
        // of the overhead (API calls, listings, checksums that core/stats misses).
        let concurrentCount = Int64(othersActive + 1) // +1 for this sync
        let fairShare = rawDelta / concurrentCount
        // Return the larger of: fair share of interface traffic, or core/stats bytes
        // This ensures we never undercount file transfers, and we pick up API overhead
        // when it's the dominant cost (which is the whole point of this monitor).
        return max(fairShare, coreStatsBytes)
    }

    /// Call to get current in-progress bytes for a running sync (approximate).
    func currentBytes(for syncId: UUID) -> Int64 {
        let current = snapshot()
        lock.lock()
        let baseline = activeSnapshots[syncId]
        let totalActive = max(activeSnapshots.count, 1)
        lock.unlock()

        guard let baseline else { return 0 }
        let delta = current - baseline
        // Divide by active count for a rough per-sync estimate
        return Int64(clamping: delta.total) / Int64(totalActive)
    }

    /// Total in-progress bytes summed across all active syncs.
    /// Uses the oldest baseline so the delta covers the entire window
    /// in which any sync has been running. This is the right number to
    /// surface in a "data used during this app session" chart while
    /// syncs are still in flight — at completion it gets reconciled
    /// against `endTracking`'s recorded bytes.
    func totalInProgressBytes() -> Int64 {
        let current = snapshot()
        lock.lock()
        guard !activeSnapshots.isEmpty,
              let oldest = activeSnapshots.values.min(by: { $0.total < $1.total }) else {
            lock.unlock()
            return 0
        }
        lock.unlock()
        let delta = current - oldest
        return Int64(clamping: delta.total)
    }
}
