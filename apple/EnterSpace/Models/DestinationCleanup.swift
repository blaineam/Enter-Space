//
//  DestinationCleanup.swift
//  Enter Space
//
//  Finds junk that is ALREADY on a destination and offers to remove it.
//
//  WHY A SEPARATE PASS EXISTS
//  --------------------------
//  `DefaultSyncExcludes` and `SparseFileGuard` are both FORWARD-only. They stop the next run from
//  uploading something; neither can remove what an earlier run already put there. And an excluded
//  path is not "destination-only" from rclone's point of view — it is filtered out of the run
//  entirely, on both sides, so even a MIRROR (`syncType: .sync`) never proposes deleting it. The
//  junk is invisible to every subsequent sync and sits on the remote forever, being paid for.
//
//  Two incidents produced exactly that state on real destinations:
//
//    - 2026-08-13 (6.3.3/6.3.4): 411 GB of `~/Library/Containers/*/Data/tmp` NSItemProvider
//      staging. `DefaultSyncExcludes.temporary` now stops it; the 411 GB stayed.
//    - 2026-08-14 (6.3.5): Docker Desktop's `Docker.raw`, uploaded at its SPARSE APPARENT SIZE —
//      3.6 TiB claimed against 4.5 GiB of real data. `DefaultSyncExcludes.virtualMachineDisks`
//      and `SparseFileGuard` now stop it; the 3.6 TiB stayed.
//
//  THE BRAKES — READ BEFORE CHANGING ANYTHING HERE
//  -----------------------------------------------
//  This file deletes user data from a backup. `BackupDeleteGuard` is the house position on that,
//  and it applies here with one important difference: its brakes are STATISTICAL (ratios, counts)
//  because a mirror's deletions have no individual justification. Here every deletion does, so the
//  brakes are per-object and evidentiary instead:
//
//    1. NOTHING IS DELETED BY A SCAN. `scan(sync:)` only reads. Deletion is a second call that
//       takes an explicit set of approved paths.
//    2. EVERY DELETION CARRIES A REASON, and that reason is RE-VERIFIED at delete time — see
//       `reverify(_:patterns:sourceRoot:)`. A plan can go stale, a selection can outlive the sync
//       it was built from; a path that no longer justifies itself is refused, not deleted.
//    3. FILES ONLY, ONE AT A TIME, via `operations/deletefile`. Never `operations/purge`. A purge
//       aimed at a wrong path is unbounded; a deletefile is bounded to exactly one object. The
//       size-limit sweep in `ScheduledSyncManager` purges because it is deleting whole timestamped
//       snapshot directories it created itself. This pass has no such claim on anything.
//    4. A RATIO BRAKE IS DELIBERATELY ABSENT. It would be precisely backwards: in the 6.3.3
//       incident 39,013 of 40,718 files were junk, so a "refuse if >25% matches" rule would have
//       fired hardest in the case it exists to help. Provenance replaces proportion.
//    5. THE VERSION STORE IS OFF LIMITS. A backup dir is a REVERSE DELTA — deleting an object
//       inside it does not reclaim junk, it destroys the point-in-time restore that object is a
//       part of. `refusal(for:)` declines outright rather than trying to be clever.
//
//  ON THE SPARSE HALF
//  ------------------
//  A sparse file is the single biggest win available here — `Docker.raw` alone outweighs the
//  entire 6.3.3 incident — and it is also the one this pass cannot detect on its own. Sparseness
//  is a LOCAL filesystem property (`st_blocks` against `st_size`); a remote reports one number,
//  the apparent size, which is exactly the number that is lying. No name pattern catches it
//  either, by design — see `DefaultSyncExcludes.virtualMachineDisks` on why hand-built VMs are not
//  name-excluded.
//
//  So this pass does not guess from size. It measures the LOCAL COUNTERPART: the destination
//  supplies the path and what it is costing, `SparseFileGuard.measure` supplies the verdict. That
//  is real evidence for the file that matters, and for the Docker case it is available — the image
//  is still on disk. When there is no counterpart to measure, the object is reported as
//  `.largeUnexplainedObject`: listed, never pre-selected, and deletable only when the caller
//  explicitly opts in. Size alone is a prompt to look, not grounds to delete.
//

import Foundation
import OSLog

// `os.Logger` explicitly: `EnterSpaceShared` declares a `Logger` of its own that shadows it, the
// same reason `syncScanLog` in `ScheduledSyncManager` spells it out.
private let cleanupLog = os.Logger(subsystem: "com.blainemiller.ReSpace.sync", category: "cleanup")

// MARK: - What the destination reports

/// One object as the remote lists it. Deliberately just the two fields a remote can actually
/// supply — `size` is the APPARENT size, which for an uploaded sparse file is the whole problem.
struct DestinationObject: Equatable, Sendable {
    /// Path relative to the sync's destination root, which mirrors the source root, which is what
    /// `DefaultSyncExcludes` patterns are written against.
    var relativePath: String
    var size: Int64
}

// MARK: - Why an object is a candidate

/// The justification for proposing an object for deletion. There is no unjustified candidate.
enum DestinationCleanupReason: Equatable, Sendable {
    /// The path matches a built-in exclusion. `pattern` is the specific rule, kept so the UI can
    /// say *which* one and so `reverify` can re-check that exact rule rather than the whole set.
    case defaultExclude(pattern: String)

    /// The local counterpart was measured and is wastefully sparse. The destination is storing
    /// `measurement.apparentBytes` for `measurement.allocatedBytes` of real content.
    case sparseAtSource(SparseFileGuard.Measurement)

    /// Big, and nothing here explains it. No pattern matched and there was no local file to
    /// measure (a remote source, or a file since deleted locally). Informational: this is what a
    /// stranded disk image looks like from the far end, but so does a legitimate archive.
    case largeUnexplainedObject

    /// Whether the reason is evidence or merely a prompt. Only confident reasons are pre-selected,
    /// and only confident reasons delete without an explicit opt-in.
    var isConfident: Bool {
        switch self {
        case .defaultExclude, .sparseAtSource: return true
        case .largeUnexplainedObject: return false
        }
    }
}

/// One proposed deletion.
struct DestinationCleanupCandidate: Equatable, Identifiable, Sendable {
    var relativePath: String
    /// What the destination is storing for it. For a sparse upload this is the inflated figure,
    /// which is the point — it is what deleting actually reclaims.
    var size: Int64
    var reason: DestinationCleanupReason

    var id: String { relativePath }
    var isConfident: Bool { reason.isConfident }
}

// MARK: - The plan

/// The read-only result of a scan. Holding one deletes nothing.
struct DestinationCleanupPlan: Equatable, Sendable {
    /// Every proposal, largest first — the ordering the UI wants and the order deletion runs in,
    /// so an interrupted pass has already reclaimed the most it could.
    var candidates: [DestinationCleanupCandidate] = []

    /// How much was looked at, so a plan with nothing in it can say "scanned 812,004 objects and
    /// found none" instead of an ambiguous empty screen.
    var objectsScanned: Int = 0
    var bytesScanned: Int64 = 0

    /// Things the user should know before acting — a sync configured so the junk would simply come
    /// back, a peer-to-peer shape where deletion propagates. Never fatal; refusals are separate.
    var warnings: [String] = []

    var confidentCandidates: [DestinationCleanupCandidate] { candidates.filter(\.isConfident) }
    var unexplainedCandidates: [DestinationCleanupCandidate] { candidates.filter { !$0.isConfident } }

    /// Bytes the confident half would reclaim.
    var confidentBytes: Int64 { confidentCandidates.reduce(0) { $0 + $1.size } }

    /// What a "Select all" should pre-tick: the evidence, never the prompts.
    var defaultSelection: Set<String> { Set(confidentCandidates.map(\.relativePath)) }

    var isEmpty: Bool { candidates.isEmpty }

    /// Total for an arbitrary selection, for the confirmation copy.
    func bytes(for selection: Set<String>) -> Int64 {
        candidates.reduce(0) { $0 + (selection.contains($1.relativePath) ? $1.size : 0) }
    }
}

// MARK: - Refusals

/// A sync this pass declines to scan at all. Each case is a state where a cleanup would be
/// meaningless or actively harmful, so it is better to say so than to present an empty screen.
enum DestinationCleanupRefusal: Equatable, Sendable, LocalizedError {
    /// The sync has the built-in exclusions turned OFF, i.e. it carries this content deliberately.
    /// Offering to delete it would be the app arguing with a choice the user already made.
    case defaultExcludesDisabled
    /// A Photos backup's destination is a managed asset store, not a mirror of a home folder. The
    /// patterns are home-relative and would mean nothing against it.
    case unsupportedSyncType
    /// The destination is (or sits inside) a version store. See brake 5 in the header.
    case destinationIsVersionStore
    /// Nothing to scan.
    case noDestination

    var errorDescription: String? {
        switch self {
        case .defaultExcludesDisabled:
            return "This sync has “Skip temporary files and caches” turned off, so the files this cleanup looks for are ones it is backing up on purpose. Turn that on first if you want them treated as junk."
        case .unsupportedSyncType:
            return "Photos backups store assets in a layout of their own, so the built-in exclusion rules don’t describe anything at that destination."
        case .destinationIsVersionStore:
            return "This destination is a previous-versions store. Files in it are pieces of point-in-time restores rather than copies you can remove individually, so this cleanup won’t touch it."
        case .noDestination:
            return "This sync has no destination path set."
        }
    }
}

// MARK: - Outcome

/// What a deletion pass actually did. Refusals are reported, never swallowed — an object the
/// runner declined to delete is something the user asked for and did not get.
struct DestinationCleanupOutcome: Equatable, Sendable {

    /// Approved, then declined at delete time. Brake 2 in the header.
    struct Refusal: Equatable, Sendable {
        var path: String
        /// User-facing, and phrased to complete "…wasn't removed because <reason>".
        var reason: String
    }

    /// Approved, attempted, and the remote said no.
    struct Failure: Equatable, Sendable {
        var path: String
        var error: String
    }

    var deletedPaths: [String] = []
    var deletedBytes: Int64 = 0
    var refusedPaths: [Refusal] = []
    var failedPaths: [Failure] = []

    var deletedCount: Int { deletedPaths.count }
}

// MARK: - The remote

/// The two operations this pass needs, behind a protocol so the classification and the brakes are
/// testable without an rclone daemon — the same shape `OfflineRemoteInterface` uses.
protocol DestinationCleanupRemote: Sendable {
    /// Recursive, files only, paths relative to `fs`.
    func listObjects(fs: String) async throws -> [DestinationObject]
    /// Delete exactly one object. `remote` is a single file name relative to `fs`.
    func deleteObject(fs: String, remote: String) async throws
}

// MARK: - Classification

enum DestinationCleanup {

    /// Floor for `.largeUnexplainedObject`.
    ///
    /// Much higher than `SparseFileGuard.minimumApparentBytes` (1 GiB) on purpose. That threshold
    /// guards a MEASUREMENT, which can then disqualify what it caught; this one guards a LIST the
    /// user has to read, and a list that includes every 1 GiB video is a list nobody reads. 8 GiB
    /// is above anything a home backup holds by the thousand and far below `Docker.raw`.
    static let largeObjectFloor: Int64 = 8 << 30

    /// Build a plan from a listing.
    ///
    /// Pure: no filesystem beyond the optional sparse measurement, no network. `measureLocal` is
    /// injected so tests can supply measurements without creating sparse files, and so the
    /// production path can pass `SparseFileGuard.measure`.
    ///
    /// - Parameters:
    ///   - objects: destination-relative paths and their stored sizes.
    ///   - patterns: the built-in exclusion set (`DefaultSyncExcludes.all`).
    ///   - userFilters: the sync's own filters. Includes VETO a candidate — see below.
    ///   - measureLocal: maps a destination-relative path to the local counterpart's measurement,
    ///     or nil when there is no counterpart to measure.
    static func classify(
        objects: [DestinationObject],
        patterns: [String] = DefaultSyncExcludes.all,
        userFilters: [SyncFilter] = [],
        measureLocal: (String) -> SparseFileGuard.Measurement? = { _ in nil }
    ) -> DestinationCleanupPlan {

        var plan = DestinationCleanupPlan()
        plan.objectsScanned = objects.count
        plan.bytesScanned = objects.reduce(0) { $0 + $1.size }

        // rclone takes the FIRST matching rule and the sync appends the built-in excludes AFTER
        // the user's own (see ScheduledSyncManager's filter merge), so a user include rule beats
        // every default. Someone who wrote `+ Library/Caches/Important/**` is keeping that
        // directory, and this pass must not delete out from under them what their sync deliberately
        // uploads. User EXCLUDE rules are not treated as licence to delete: the sync merely never
        // sent those files, which says nothing about whatever is already sitting there.
        let includePatterns = userFilters.filter { $0.type == .include }.map(\.pattern)

        for object in objects {
            let path = normalize(object.relativePath)
            guard !path.isEmpty else { continue }

            if matchesAny(path, includePatterns) { continue }

            if let pattern = matchingPattern(path, patterns) {
                plan.candidates.append(DestinationCleanupCandidate(
                    relativePath: path,
                    size: object.size,
                    reason: .defaultExclude(pattern: pattern)
                ))
                continue
            }

            // Below the floor there is nothing worth measuring or reporting, and the measurement
            // costs a syscall per file. `SparseFileGuard` would reject anything smaller anyway.
            guard object.size >= largeObjectFloor else { continue }

            switch measureLocal(path) {
            case .some(let measurement) where SparseFileGuard.isWastefullySparse(measurement):
                plan.candidates.append(DestinationCleanupCandidate(
                    relativePath: path,
                    size: object.size,
                    reason: .sparseAtSource(measurement)
                ))
            case .some:
                // Measured, and it is real data. A large file that is genuinely large is not this
                // pass's business — silence is the whole point of measuring.
                break
            case .none:
                // No counterpart to measure. Report it; claim nothing about it.
                plan.candidates.append(DestinationCleanupCandidate(
                    relativePath: path,
                    size: object.size,
                    reason: .largeUnexplainedObject
                ))
            }
        }

        // Largest first: the order the user wants to read, and the order deletion runs in, so an
        // interrupted pass has already reclaimed as much as it could. Path breaks size ties so the
        // ordering is stable across scans.
        plan.candidates.sort {
            $0.size == $1.size ? $0.relativePath < $1.relativePath : $0.size > $1.size
        }
        return plan
    }

    /// Whether a sync can be scanned at all, and why not when it cannot.
    static func refusal(for sync: ScheduledSync) -> DestinationCleanupRefusal? {
        if sync.syncType == .photosBackup { return .unsupportedSyncType }
        if !sync.applyDefaultExcludes { return .defaultExcludesDisabled }
        if sync.destinationPath.isEmpty && sync.destinationRemote == nil { return .noDestination }
        if destinationIsVersionStore(sync) { return .destinationIsVersionStore }
        return nil
    }

    /// True when the destination IS the version store, or sits inside one.
    ///
    /// rclone requires `--backup-dir` to be outside the destination, so this normally cannot
    /// happen for the sync's own backup dir. It can happen the other way round: someone points a
    /// second sync's destination at another sync's `previous-versions` tree. Deleting there
    /// dismantles a reverse delta rather than reclaiming junk.
    static func destinationIsVersionStore(_ sync: ScheduledSync) -> Bool {
        guard let base = sync.getBackupDirBasePath(), !base.isEmpty else { return false }
        let destination = normalize(sync.destinationPath)
        let backupBase = normalize(base)
        guard !backupBase.isEmpty else { return false }
        return destination == backupBase || destination.hasPrefix(backupBase + "/")
    }

    /// Things worth saying before the user acts. None of them block.
    static func warnings(for sync: ScheduledSync, plan: DestinationCleanupPlan) -> [String] {
        var warnings: [String] = []

        // Deleting a sparse upload while the guard that caused it is still off just buys a
        // repeat performance on the next run.
        if !sync.skipSparseFiles,
           plan.candidates.contains(where: { if case .sparseAtSource = $0.reason { return true }; return false }) {
            warnings.append("“Skip mostly-empty disk images” is turned off for this sync, so these files will be uploaded again on the next run. Turn it on before cleaning up.")
        }

        // bisync's destination is a peer, not a mirror. A deletion there is a real change that
        // the next run reconciles — which is what we want, but it is not a one-sided edit and the
        // user should know that before agreeing to it.
        if sync.syncType == .bisync {
            warnings.append("This is a two-way sync. Removing these files at the destination is a change bisync will reconcile on its next run, and it may report an unexpected change until then.")
        }

        return warnings
    }

    // MARK: - Re-verification (brake 2)

    /// Why a candidate was refused at delete time, or nil when it still justifies itself.
    ///
    /// Runs against FRESH inputs — the current pattern set and a fresh measurement — because the
    /// plan it is checking may be minutes old and was built from a snapshot. A pattern can be
    /// removed by an app update between scan and confirm; a local file can be replaced by a real
    /// one. Neither is exotic, and both would otherwise delete something on stale grounds.
    static func reverify(
        _ candidate: DestinationCleanupCandidate,
        patterns: [String] = DefaultSyncExcludes.all,
        measureLocal: (String) -> SparseFileGuard.Measurement? = { _ in nil }
    ) -> String? {

        let path = normalize(candidate.relativePath)

        // An empty or upward-traversing path could address something outside the destination.
        // No legitimate listing produces one.
        guard !path.isEmpty else { return "empty path" }
        guard !path.split(separator: "/").contains("..") else { return "path escapes the destination" }

        switch candidate.reason {
        case .defaultExclude(let pattern):
            guard patterns.contains(pattern) else {
                return "the built-in rule that matched it (\(pattern)) no longer exists"
            }
            guard DefaultSyncExcludes.matches(path, patterns: [pattern]) else {
                return "it no longer matches \(pattern)"
            }
            return nil

        case .sparseAtSource:
            // Re-measure rather than trusting the stored measurement. If the local file is gone
            // there is nothing left that proves the remote copy is mostly holes, and "we can't
            // check any more" has to mean refuse — this is the one reason whose evidence lives
            // somewhere that can change without the destination changing at all.
            guard let fresh = measureLocal(path) else {
                return "its local copy is no longer there to measure, so there is nothing left to confirm it is mostly empty"
            }
            guard SparseFileGuard.isWastefullySparse(fresh) else {
                return "its local copy now measures as real data, not empty space"
            }
            return nil

        case .largeUnexplainedObject:
            // Handled by the caller's explicit opt-in; nothing here can confirm it.
            return nil
        }
    }

    // MARK: - Matching

    /// The first built-in pattern that matches, or nil.
    ///
    /// Note this uses `DefaultSyncExcludes.matches`, which anchors at the destination root, while
    /// rclone treats an unanchored pattern as matching at any depth. That makes this pass STRICTLY
    /// NARROWER than the filter that produced the exclusion — it will decline to propose a file
    /// rclone would have skipped. For a delete pass that is the correct direction for the
    /// difference to point.
    static func matchingPattern(_ path: String, _ patterns: [String]) -> String? {
        patterns.first { DefaultSyncExcludes.matches(path, patterns: [$0]) }
    }

    private static func matchesAny(_ path: String, _ patterns: [String]) -> Bool {
        guard !patterns.isEmpty else { return false }
        return DefaultSyncExcludes.matches(path, patterns: patterns)
    }

    static func normalize(_ path: String) -> String {
        var trimmed = path.trimmingCharacters(in: .whitespaces)
        while trimmed.hasPrefix("/") { trimmed.removeFirst() }
        while trimmed.hasSuffix("/") { trimmed.removeLast() }
        return trimmed
    }
}

// MARK: - The runner

/// Scans a destination and, separately and only when told to, deletes from it.
///
/// Split into two calls on purpose: a scan is safe to run on a hunch, a deletion is not, and a
/// single "clean up" entry point would make them the same gesture.
struct DestinationCleanupRunner {

    let remote: DestinationCleanupRemote
    /// Injected so tests need no filesystem. Production passes `SparseFileGuard.measure`.
    let measure: @Sendable (URL) -> SparseFileGuard.Measurement?

    init(remote: DestinationCleanupRemote,
         measure: @escaping @Sendable (URL) -> SparseFileGuard.Measurement? = { SparseFileGuard.measure(url: $0) }) {
        self.remote = remote
        self.measure = measure
    }

    /// The rclone fs string for a sync's destination.
    static func destinationFs(for sync: ScheduledSync) -> String {
        guard let remoteName = sync.destinationRemote else { return sync.destinationPath }
        let path = DestinationCleanup.normalize(sync.destinationPath)
        return path.isEmpty ? "\(remoteName):" : "\(remoteName):\(path)"
    }

    /// Local source root, when there is one. Nil for a remote source — which is exactly when the
    /// sparse half has nothing to measure and everything large falls to `.largeUnexplainedObject`.
    static func localSourceRoot(for sync: ScheduledSync) -> URL? {
        guard sync.sourceRemote == nil, !sync.sourcePath.isEmpty else { return nil }
        return URL(fileURLWithPath: sync.sourcePath, isDirectory: true)
    }

    /// READ ONLY. Lists the destination and classifies it. Deletes nothing, ever.
    func scan(sync: ScheduledSync) async throws -> DestinationCleanupPlan {
        if let refusal = DestinationCleanup.refusal(for: sync) { throw refusal }

        let fs = Self.destinationFs(for: sync)
        let objects = try await remote.listObjects(fs: fs)

        let measurer = Self.measurer(for: sync, measure: measure)
        var plan = DestinationCleanup.classify(
            objects: objects,
            userFilters: sync.filters,
            measureLocal: measurer
        )
        plan.warnings = DestinationCleanup.warnings(for: sync, plan: plan)

        cleanupLog.notice("""
            🧹 [\(LogRedaction.name(sync.name), privacy: .public)] Destination scan: \
            \(LogRedaction.text(plan.objectsScanned), privacy: .public) object(s), \
            \(LogRedaction.text(plan.candidates.count), privacy: .public) candidate(s) \
            (\(LogRedaction.text(plan.confidentCandidates.count), privacy: .public) confident), \
            \(LogRedaction.text(ByteCountFormatter.string(fromByteCount: plan.confidentBytes, countStyle: .file)), privacy: .public) reclaimable
            """)
        return plan
    }

    /// DESTRUCTIVE. Deletes exactly the approved subset of `plan`, and only what still justifies
    /// itself.
    ///
    /// - Parameters:
    ///   - approving: relative paths the user ticked. A path not in the plan is refused — the
    ///     approved set is never treated as an independent instruction to delete something.
    ///   - allowUnexplained: opt-in for `.largeUnexplainedObject` candidates, which have no
    ///     evidence behind them. Defaults to false so a caller cannot include them by accident;
    ///     the UI requires a second, separate gesture to set it.
    func delete(
        plan: DestinationCleanupPlan,
        approving: Set<String>,
        sync: ScheduledSync,
        allowUnexplained: Bool = false
    ) async -> DestinationCleanupOutcome {

        var outcome = DestinationCleanupOutcome()

        // A refusal that applied at scan time applies at delete time. Re-checking costs nothing
        // and covers a sync edited between the two calls.
        if let refusal = DestinationCleanup.refusal(for: sync) {
            for path in approving.sorted() {
                outcome.refusedPaths.append(.init(
                    path: path,
                    reason: refusal.errorDescription ?? "this sync can no longer be cleaned up"))
            }
            return outcome
        }

        let fs = Self.destinationFs(for: sync)
        let measurer = Self.measurer(for: sync, measure: measure)
        let approvedInPlanOrder = plan.candidates.filter { approving.contains($0.relativePath) }

        // Anything approved that the plan does not contain. Reported rather than ignored: the
        // caller asked for it and is not getting it.
        let known = Set(plan.candidates.map(\.relativePath))
        for stray in approving.subtracting(known).sorted() {
            outcome.refusedPaths.append(.init(
                path: stray, reason: "it is not one of the files this scan found"))
        }

        for candidate in approvedInPlanOrder {
            if !candidate.isConfident && !allowUnexplained {
                outcome.refusedPaths.append(.init(
                    path: candidate.relativePath,
                    reason: "nothing confirms this file is junk, so it has to be confirmed separately"))
                continue
            }

            if let why = DestinationCleanup.reverify(candidate, measureLocal: measurer) {
                cleanupLog.notice("""
                    🛑 [\(LogRedaction.name(sync.name), privacy: .public)] Refused to delete \
                    \(LogRedaction.name(candidate.relativePath), privacy: .public): \(LogRedaction.text(why), privacy: .public)
                    """)
                outcome.refusedPaths.append(.init(path: candidate.relativePath, reason: why))
                continue
            }

            // One object, by name, in its own directory. See brake 3.
            let path = candidate.relativePath
            let fileURL = URL(fileURLWithPath: "/" + path)
            let fileName = fileURL.lastPathComponent
            let parent = DestinationCleanup.normalize(fileURL.deletingLastPathComponent().path)
            let objectFs = parent.isEmpty ? fs : joinFs(fs, parent)

            do {
                try await remote.deleteObject(fs: objectFs, remote: fileName)
                outcome.deletedPaths.append(path)
                outcome.deletedBytes += candidate.size
                cleanupLog.notice("""
                    🗑️ [\(LogRedaction.name(sync.name), privacy: .public)] Deleted \(LogRedaction.name(path), privacy: .public) \
                    (\(LogRedaction.text(ByteCountFormatter.string(fromByteCount: candidate.size, countStyle: .file)), privacy: .public))
                    """)
            } catch {
                outcome.failedPaths.append(.init(path: path, error: error.localizedDescription))
                cleanupLog.error("""
                    ❌ [\(LogRedaction.name(sync.name), privacy: .public)] Failed to delete \(LogRedaction.name(path), privacy: .public): \
                    \(LogRedaction.text(error.localizedDescription), privacy: .public)
                    """)
            }
        }

        cleanupLog.notice("""
            🧹 [\(LogRedaction.name(sync.name), privacy: .public)] Cleanup finished: \
            deleted \(LogRedaction.text(outcome.deletedCount), privacy: .public), \
            refused \(LogRedaction.text(outcome.refusedPaths.count), privacy: .public), \
            failed \(LogRedaction.text(outcome.failedPaths.count), privacy: .public), \
            reclaimed \(LogRedaction.text(ByteCountFormatter.string(fromByteCount: outcome.deletedBytes, countStyle: .file)), privacy: .public)
            """)
        return outcome
    }

    /// Appends a destination-relative directory to an fs string, handling the `remote:` form where
    /// there is no path yet and so no separator to add.
    private func joinFs(_ fs: String, _ relativeDirectory: String) -> String {
        if fs.hasSuffix(":") || fs.hasSuffix("/") { return fs + relativeDirectory }
        return fs + "/" + relativeDirectory
    }

    /// Maps a destination-relative path to its local counterpart's measurement.
    ///
    /// Returns a closure that always yields nil when the source is remote — there is nothing local
    /// to measure, and the sparse half correctly finds nothing rather than guessing from size.
    private static func measurer(
        for sync: ScheduledSync,
        measure: @escaping @Sendable (URL) -> SparseFileGuard.Measurement?
    ) -> (String) -> SparseFileGuard.Measurement? {
        guard let root = localSourceRoot(for: sync) else { return { _ in nil } }
        return { relativePath in
            let normalized = DestinationCleanup.normalize(relativePath)
            // `..` would walk out of the source root. Nothing legitimate produces it, and this is
            // the only place a destination-supplied string reaches the local filesystem.
            guard !normalized.isEmpty,
                  !normalized.split(separator: "/").contains("..") else { return nil }
            return measure(root.appendingPathComponent(normalized))
        }
    }
}

// MARK: - Production remote

/// `DestinationCleanupRemote` over the embedded rclone RC server — the same endpoints, auth and
/// session every other transfer surface in the app uses.
struct RcloneDestinationCleanupRemote: DestinationCleanupRemote {

    private struct ListResponse: Decodable {
        struct Item: Decodable {
            let Path: String
            let Size: Int64
            let IsDir: Bool
        }
        let list: [Item]
    }

    private struct EmptyResponse: Decodable {}

    /// One recursive listing. `filesOnly` because this pass never deletes a directory, so a
    /// directory entry is not something it could act on.
    ///
    /// IMPORTANT: rclone reads listing options from a nested `opt` object. A top-level `recurse`
    /// key is silently ignored — the bug that once made Keep Offline mirror only a pin's loose
    /// files. Same shape as `RcloneOfflineRemote.listPayload`.
    func listObjects(fs: String) async throws -> [DestinationObject] {
        let payload: [String: Any] = [
            "fs": fs,
            "remote": "",
            "opt": [
                "recurse": true,
                "filesOnly": true,
                "noModTime": true,
                "noMimeType": true,
            ],
        ]
        let jsonData = try JSONSerialization.data(withJSONObject: payload)
        let decoded = try await Rclone.getInstance().requestAsync(
            queryString: "operations/list",
            jsonData: jsonData,
            timeout: 600,
            decodeAs: ListResponse.self
        )
        guard let decoded else { return [] }
        return decoded.list
            .filter { !$0.IsDir }
            .map { DestinationObject(relativePath: $0.Path, size: $0.Size) }
    }

    func deleteObject(fs: String, remote: String) async throws {
        let payload: [String: Any] = ["fs": fs, "remote": remote]
        let jsonData = try JSONSerialization.data(withJSONObject: payload)
        _ = try await Rclone.getInstance().requestAsync(
            queryString: "operations/deletefile",
            jsonData: jsonData,
            timeout: 120,
            decodeAs: EmptyResponse.self
        )
    }
}
