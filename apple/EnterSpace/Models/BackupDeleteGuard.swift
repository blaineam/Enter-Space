//
//  BackupDeleteGuard.swift
//  Enter Space
//
//  Refuses to let a backup run destroy the thing it is supposed to protect.
//
//  THE HAZARD
//  ----------
//  Both `HomeBackupTemplate` and `ICloudDriveBackupTemplate` create syncs with
//  `syncType: .sync` — a MIRROR. Mirroring is the right default: it keeps the
//  destination honest and it's what makes a restore reproduce the source. But
//  it means a source that reads as EMPTY or MOSTLY-EMPTY propagates as mass
//  deletion at the destination.
//
//  Ways a source reads empty without anything being actually wrong:
//    - an external volume that isn't mounted, so the path is a stub or absent
//    - a security-scoped bookmark that went stale, so enumeration returns
//      nothing rather than an error
//    - an iCloud tree whose contents are all evicted placeholders
//    - a network mount that dropped
//
//  `--max-delete` existed in the codebase for bisync only. One-way syncs — the
//  ones the backup templates actually create — had no guard at all. If the
//  destination has version history the deleted files land in the backup dir,
//  and if retention later prunes that dir they are simply gone.
//
//  POLICY
//  ------
//  Two independent brakes, because they fail differently:
//    1. A PRE-FLIGHT check on the source, before rclone is invoked. Catches
//       the unmounted-volume case cheaply and precisely.
//    2. `--max-delete` / `--max-delete-size` passed to rclone, so even if the
//       pre-flight is fooled, the transfer itself stops rather than completing
//       a mass deletion.
//
//  Both are advisory-by-default in the sense that the user can raise the
//  thresholds, but neither may be silently absent. A tripped guard aborts the
//  run, records an `.aborted` manifest with the reason, and raises a
//  user-visible alert — a backup that refused to run is a state the user must
//  be told about, not a silent no-op.
//
//  CALIBRATION — READ BEFORE CHANGING A DEFAULT
//  -------------------------------------------
//  A guard that fires on normal churn gets switched off by the user, and a
//  switched-off guard protects nothing. So every rule here is written to be
//  SILENT under uncertainty:
//
//    - `nil` counts mean "unknown", never "zero". An unknown is not evidence
//      of a problem and must never trip anything.
//    - The ratio brake needs BOTH counts and a destination large enough that a
//      ratio means something (`minimumFilesForRatioCheck`). Deleting 2 of 3
//      files is 66% and completely routine.
//    - The source count the caller can cheaply produce (a pre-scan walk) counts
//      DIRECTORIES as well as files, while the destination count is files only.
//      That skews the estimate upward on the source side, i.e. toward NOT
//      firing. That's the right direction for the error to point.
//

import Foundation

// NOTE ON WHERE `BackupDeleteGuardPolicy` LIVES
// ---------------------------------------------
// The policy struct itself is declared in `ScheduledSync.swift`, not here,
// even though this is its conceptual home. `ScheduledSync.swift` is a member
// of the File Provider extension and TV targets, which do NOT compile this
// file — a stored property whose type lives here would simply fail to resolve
// in those targets, and target membership is decided in project.pbxproj.
// Declaring a persisted model type next to the model that persists it is the
// version of this that needs no project file surgery. Everything that is
// actually GUARD LOGIC stays below.

/// Outcome of a pre-flight check.
enum BackupDeleteGuardVerdict: Hashable {
    case proceed
    /// Stop before invoking rclone. `reason` is user-facing copy — it goes in
    /// the notification, the manifest's `abortReason`, and the health banner.
    case abort(reason: String)

    var isAbort: Bool { if case .abort = self { return true }; return false }

    /// The reason string, or nil for `.proceed`.
    var abortReason: String? {
        if case .abort(let reason) = self { return reason }
        return nil
    }
}

/// Thrown by `ScheduledSyncManager` when the pre-flight refuses a run, so the
/// normal failure path can recognise it and report an abort rather than a
/// generic "Sync Failed".
struct BackupDeleteGuardAbort: LocalizedError {
    let reason: String
    var errorDescription: String? { reason }
}

enum BackupDeleteGuard {

    /// Pre-flight, run immediately before a sync executes.
    ///
    /// `sourceFileCount` / `destinationFileCount` come from the pre-scan and
    /// the catalog's most recent live-entry count respectively. Either being
    /// nil means "unknown" and must NOT trip the guard — an unknown is not
    /// evidence of a problem, and false aborts are as corrosive as no guard.
    ///
    /// - Parameter sourceIsReachable: false when the source path does not
    ///   exist, is an unmounted volume stub, or its bookmark failed to resolve.
    ///   Callers that cannot establish reachability must pass `true`; there is
    ///   deliberately no "unknown" case here, because "we didn't look" has to
    ///   mean "proceed", not "abort".
    static func preflight(
        policy: BackupDeleteGuardPolicy,
        syncType: ScheduledSync.SyncType,
        sourceIsReachable: Bool,
        sourceFileCount: Int?,
        destinationFileCount: Int?
    ) -> BackupDeleteGuardVerdict {

        // Sync shapes that cannot remove data at the far end are none of this
        // function's business. `.move` deletes at the SOURCE by design, and
        // `.photosBackup` isn't an rclone job at all.
        guard deletesAtFarEnd(syncType) else { return .proceed }
        guard policy.isEnabled else { return .proceed }

        // 1. Unreachable source. This is the unmounted-volume / dead-bookmark
        //    signature, and it is the single case where we abort without any
        //    counts at all: mirroring FROM something we cannot read is exactly
        //    the catastrophe this file exists to prevent. Tied to
        //    `abortOnEmptySource` because it is the same failure class, so a
        //    user who opted out of that brake opts out of this one too.
        if policy.abortOnEmptySource && !sourceIsReachable {
            return .abort(reason: unreachableSourceReason())
        }

        // 2. Source enumerated to nothing while the destination holds files.
        //    Both counts must be KNOWN — a nil source count means the pre-scan
        //    didn't run, not that the source is empty.
        if policy.abortOnEmptySource,
           let source = sourceFileCount, source == 0,
           let destination = destinationFileCount, destination > 0 {
            return .abort(reason: emptySourceReason(destinationFileCount: destination))
        }

        // 3. Ratio brake. `destination - source` is a PROJECTION, not a plan:
        //    filters can legitimately shrink what the source contributes, and a
        //    destination can hold files no source produced. That's why the
        //    threshold is loose (25% by default) and floored at
        //    `minimumFilesForRatioCheck` — it is meant to catch "the source came
        //    back 5% of its usual size", not to audit each run's arithmetic.
        if policy.maxDeleteFraction > 0,
           let source = sourceFileCount,
           let destination = destinationFileCount,
           destination >= max(1, policy.minimumFilesForRatioCheck),
           source < destination {
            let projectedDeletes = destination - source
            let fraction = Double(projectedDeletes) / Double(destination)
            if fraction > policy.maxDeleteFraction {
                return .abort(reason: shortSourceReason(
                    projectedDeletes: projectedDeletes,
                    destinationFileCount: destination,
                    fraction: fraction
                ))
            }
        }

        return .proceed
    }

    /// rclone config overrides implementing the in-transfer brake.
    /// Keys go straight into the RC job's `_config` dictionary alongside
    /// `BackupDir` — see `ScheduledSyncManager`'s job builder.
    ///
    /// Returns an empty dictionary for sync types that never delete (`.copy`)
    /// or when the policy is disabled — passing `--max-delete` to a copy is
    /// noise that shows up in logs and confuses debugging.
    static func rcloneConfigOverrides(
        policy: BackupDeleteGuardPolicy,
        syncType: ScheduledSync.SyncType,
        destinationFileCount: Int?
    ) -> [String: Any] {

        // Only the one-way mirror gets the config-level brake.
        //
        //  - `.copy` / `.move` / `.photosBackup` never delete at the far end.
        //  - `.bisync` already carries its own `maxDelete` REQUEST parameter
        //    (a percentage, wired around the bisync options block in the job
        //    builder). rclone's bisync reads that parameter, not `ci.MaxDelete`,
        //    and stacking a second absolute cap underneath it produces a brake
        //    whose threshold nobody can explain from the UI. bisync is still
        //    covered by the pre-flight above.
        guard syncType == .sync, policy.isEnabled else { return [:] }

        var overrides: [String: Any] = [:]

        // The effective cap is the STRICTEST armed brake. Both are optional, so
        // collect and take the minimum rather than letting one silently win.
        var caps: [Int] = []

        if policy.maxDeletedFiles > 0 {
            caps.append(policy.maxDeletedFiles)
        }

        // Ratio → absolute, because rclone's --max-delete is a count. Needs a
        // known destination size; without one there is no ratio to convert and
        // we leave this brake off rather than inventing a number.
        if policy.maxDeleteFraction > 0,
           let destination = destinationFileCount,
           destination >= max(1, policy.minimumFilesForRatioCheck) {
            let ratioCap = Int((Double(destination) * policy.maxDeleteFraction).rounded(.down))
            // Floor at 1: a cap of 0 means "--max-delete 0", which fails any run
            // that deletes a single file — the false-positive machine.
            caps.append(max(1, ratioCap))
        }

        if let cap = caps.min() {
            overrides["MaxDelete"] = cap
        }

        // rclone parses SizeSuffix from a string ("50G") or a byte count; the
        // policy stores the human form so it round-trips through the UI intact.
        if let size = policy.maxDeletedSize, !size.isEmpty {
            overrides["MaxDeleteSize"] = size
        }

        return overrides
    }

    /// Recognises the rclone error text produced when `--max-delete` trips, so
    /// the manager can turn an opaque job failure into the real explanation.
    /// rclone reports this as a fatal error mentioning "max delete".
    ///
    /// Matched loosely on purpose. rclone's own wording has been
    /// "--max-delete threshold reached" and "--max-delete-size threshold
    /// reached"; bisync says something different again. The input here is an
    /// ERROR string, not a log line, so the flag name only ever appears in it
    /// when this brake is what stopped the run — a missed match costs the user
    /// a real explanation, while a loose match costs nothing.
    static func isMaxDeleteTripped(errorText: String) -> Bool {
        guard !errorText.isEmpty else { return false }
        let text = errorText.lowercased()
        return text.contains("max-delete")
            || text.contains("max delete")
            || text.contains("maxdelete")
    }

    /// User-facing explanation for a tripped in-transfer brake.
    static func maxDeleteAbortReason(syncName: String, destinationFileCount: Int?) -> String {
        var reason = "“\(syncName)” was stopped part-way because it tried to delete more files at the destination than its delete guard allows."
        if let destination = destinationFileCount, destination > 0 {
            reason += " The destination held about \(destination) file\(destination == 1 ? "" : "s") at the last successful run."
        }
        reason += " Nothing further was removed. Check that the source is fully available — an unmounted drive, a stale folder permission, or offloaded iCloud files can all make a healthy source look empty. Re-run the sync once the source looks right, or raise the guard's threshold in this sync's settings if the deletion was intended."
        return reason
    }

    // MARK: - Reasons

    /// Whether this sync shape can remove data at the destination (path2 for
    /// bisync). Only these are worth pre-flighting.
    private static func deletesAtFarEnd(_ syncType: ScheduledSync.SyncType) -> Bool {
        switch syncType {
        case .sync, .bisync:
            return true
        case .copy, .move, .photosBackup:
            return false
        }
    }

    private static func unreachableSourceReason() -> String {
        "The source folder could not be read, so this backup was stopped before it ran. Mirroring from an unreadable source would delete everything at the destination. Check that the drive is connected and that Enter Space still has permission to the folder, then run the sync again."
    }

    private static func emptySourceReason(destinationFileCount: Int) -> String {
        "The source folder looked empty while the destination still holds about \(destinationFileCount) file\(destinationFileCount == 1 ? "" : "s"), so this backup was stopped before it ran. An unmounted drive, a folder permission that expired, or an entirely offloaded iCloud folder all look like this. Nothing was deleted. Check the source, then run the sync again."
    }

    private static func shortSourceReason(
        projectedDeletes: Int,
        destinationFileCount: Int,
        fraction: Double
    ) -> String {
        let percent = Int((fraction * 100).rounded())
        return "This backup was stopped before it ran: the source is missing about \(projectedDeletes) of the \(destinationFileCount) files at the destination (\(percent)%), which the run would have deleted. Nothing was deleted. Check that the source is fully available, then run the sync again — or raise this sync's delete guard threshold if the removal was intended."
    }
}
