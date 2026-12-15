//
//  TimePortalLogic.swift
//  Enter Space
//
//  The non-UI half of the Time Portal screen: where a destination's backups
//  live and how much space they take. Split out of `TimePortalView` so the
//  base-path rules and the running size total can be tested without a view.
//

import Foundation
import os.log

private let tplLogger = os.Logger(subsystem: "com.blainemiller.ReSpace", category: "TimePortal")

enum TimePortalLogic {

    /// The rclone fs that contains all date-stamped snapshot folders, or nil
    /// when no single path can be named.
    static func backupBaseFs(
        destination: TimePortalDestination,
        isBackupDirectoryPath: Bool,
        currentPath: String,
        versioningConfig: RemoteVersioningConfig?
    ) -> String? {
        if isBackupDirectoryPath {
            // currentPath IS the backup directory itself (scheduled-sync entry).
            // Works for a local destination too: `destination.fs` is just the
            // absolute path in that case.
            return destination.fs
        }

        // Per-folder versioning is a remote-only convention (it's keyed on a
        // remote name), so a local destination has no versioning base to size.
        guard let remote = destination.remote else { return nil }

        // Per-folder versioning: <topLevelFolder>/.<topLevelFolder>-versioning
        let trimmed = currentPath.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let topFolder = trimmed.split(separator: "/").first.map(String.init) ?? ""
        guard !topFolder.isEmpty else { return nil }

        let versioningDirName: String
        if let cfg = versioningConfig {
            versioningDirName = cfg.backupDirName(for: topFolder)
        } else {
            versioningDirName = ".\(topFolder)-versioning"
        }
        return "\(remote):\(topFolder)/\(versioningDirName)"
    }

    /// Bytes under `fs` via the RC `operations/size`, or nil on any failure.
    static func sizeOf(fs: String, timeout: TimeInterval) async -> Int64? {
        struct SizeResp: Decodable { let bytes: Int64; let count: Int64? }
        return await withCheckedContinuation { (cont: CheckedContinuation<Int64?, Never>) in
            guard let payload = try? JSONSerialization.data(withJSONObject: ["fs": fs]) else {
                cont.resume(returning: nil); return
            }
            Rclone.getInstance().request(
                queryString: "operations/size",
                jsonData: payload,
                timeout: timeout,
                decodeAs: SizeResp.self
            ) { resp, err in
                if let err {
                    tplLogger.error("[TimePortal] operations/size failed for \(LogRedaction.text(fs), privacy: .public): \(LogRedaction.text(err.localizedDescription), privacy: .public)")
                }
                cont.resume(returning: resp?.bytes)
            }
        }
    }

    /// Total bytes across all backup snapshots.
    ///
    /// Instead of one giant operations/size on the backup root (no progress
    /// while it churns), walk the snapshots one at a time and report the
    /// running total after each, so the number visibly grows. With no
    /// snapshots known, fall back to one size of `baseFs`. A snapshot whose
    /// size cannot be read is skipped, never counted as zero-and-done.
    /// Returns the final total (nil when there was nothing to measure).
    @discardableResult
    static func totalBackupBytes(
        snapshots: [BackupSnapshot],
        destination: TimePortalDestination,
        baseFs: String?,
        onProgress: @escaping (Int64?) async -> Void
    ) async -> Int64? {
        // No snapshots discovered (yet): one operations/size on the base path.
        if snapshots.isEmpty {
            guard let fs = baseFs else { return nil }
            let bytes = await sizeOf(fs: fs, timeout: 600)
            await onProgress(bytes)
            return bytes
        }

        var running: Int64 = 0
        for snapshot in snapshots {
            if Task.isCancelled { break }
            // Snapshot paths are remote-relative for remotes and absolute for
            // local destinations, so one fs join covers both.
            let snapFs = TimePortalFs.make(remote: destination.remote, path: snapshot.path)
            if let s = await sizeOf(fs: snapFs, timeout: 120) {
                running += s
                await onProgress(running)
            }
        }
        return running
    }
}
