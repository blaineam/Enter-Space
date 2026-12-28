//
//  BackupRunRecorder.swift
//  Enter Space
//
//  Turns a finished sync run into a `BackupManifest`, then persists it to the
//  local `BackupCatalog` and to the destination.
//
//  This is the ONLY glue between the sync engine and the recovery subsystem.
//  `ScheduledSyncManager` calls `begin` / `finish` / `abort` and nothing else;
//  everything about manifests, catalogs and enumeration stays behind here so
//  the sync path can't be broken by a recovery bug.
//
//  HARD RULE: nothing in this file may fail a sync. Every entry point swallows
//  its own errors, logs, and returns. A backup that succeeded but wasn't
//  catalogued is a degraded backup; a backup that FAILED because cataloguing
//  threw is an outage.
//
//  WHY LISTING GOES THROUGH `listBackupContentsChecked`
//  ----------------------------------------------------
//  Enumeration used to walk with `listFiles`, one directory per network
//  round-trip, because the Go side of `listBackupContents` built each item's
//  `path` from `path.Base(entry.Remote())` and then tried to strip the
//  directory prefix off that already-stripped basename — every nested file came
//  back as a bare filename with its structure erased. Survivable for the
//  one-level-at-a-time snapshot browser, fatal for a manifest where the
//  tree-relative path IS the primary key.
//
//  The Go side now accumulates the relative path down the recursion, so one
//  call returns the whole tree correctly and the per-directory walk is gone.
//  We use the `Checked` variant rather than the plain one because a manifest
//  needs two guarantees a bare JSON array cannot give:
//    - an explicit `complete` flag, since the recursive walk skips a
//      subdirectory it cannot list and a short listing would otherwise be
//      indistinguishable from a small snapshot; and
//    - an entry cap, so the Go side stops walking instead of assembling a
//      million-entry tree in memory before we discard the tail.
//
//  A full recursive listing is still a real network cost on a large
//  destination, which is why `finish` has an enumeration policy rather than
//  always taking one.
//
//  WHY RETENTION IS DRIVEN FROM HERE
//  ---------------------------------
//  `record` writes one catalog row per file per run. The live tree is
//  re-photographed in full every time, so the catalog grows as
//  O(files x runs) — measured at 1.53 GB plus a 114 MB WAL after SEVEN runs,
//  with 864,601 of its 864,640 entry rows being `.live` duplicates of each
//  other. `BackupCatalog.compact` existed to bound that and NOTHING IN THE APP
//  EVER CALLED IT.
//
//  The fix is not another maintenance screen. This file is the only thing in
//  the app that makes the catalog bigger, so it is the thing that has to keep
//  it bounded: every `persist` is followed by a retention pass for that sync.
//  Three properties make that safe to do on the hot path:
//    - it never blocks the sync. `HARD RULE` above still holds — the pass runs
//      in a detached utility task and its failures are logged, never thrown;
//    - it is cheap when there is nothing to do: two indexed DELETEs that match
//      no rows;
//    - it is per-sync, so a run of a small sync does not pay for a large one.
//
//  Space reclamation is deliberately SEPARATE from thinning and rarer. SQLite
//  does not shrink on DELETE, and the one-time conversion to incremental
//  auto-vacuum is a full VACUUM — 13 s and a write lock on a 1.5 GB file. That
//  is fine once, after a run has already finished, off the main thread; it
//  would not be fine per run forever, which is what `reclaimEvery` bounds.
//

import Foundation
import os

private let recorderLogger = os.Logger(subsystem: "com.blainemiller.ReSpace", category: "BackupRecorder")

@MainActor
final class BackupRunRecorder {

    static let shared = BackupRunRecorder()

    private init() {}

    /// What `begin` remembers about an in-flight run.
    ///
    /// The dated backup dir MUST be derived from the run's start instant, and
    /// it must be the exact same string rclone was handed — recomputing it from
    /// a slightly different `Date` produces a directory name that is off by a
    /// second and a manifest that points at nothing.
    private struct InFlight {
        let syncID: UUID
        let startedAt: Date
        let backupDirFs: String?
    }

    private var inFlight: [UUID: InFlight] = [:]

    /// Called immediately before a run starts. Returns the run's ID, which the
    /// caller holds and passes back to `finish`.
    func begin(sync: ScheduledSync, startedAt: Date) -> UUID {
        let runID = UUID()
        inFlight[runID] = InFlight(
            syncID: sync.id,
            startedAt: startedAt,
            backupDirFs: sync.backupDirFsString(forDate: startedAt)
        )
        // A crashed or force-quit run leaves an entry behind; bound the map so
        // a long-lived app session can't accumulate them.
        if inFlight.count > 64 {
            let stale = inFlight.sorted { $0.value.startedAt < $1.value.startedAt }
                .prefix(inFlight.count - 64)
            for (key, _) in stale { inFlight.removeValue(forKey: key) }
        }
        return runID
    }

    /// Called after a run settles, whatever the outcome.
    ///
    /// Builds the manifest — which means enumerating the live destination tree
    /// and the run's backup dir — then writes it to the catalog and uploads a
    /// copy to `.enterspace/manifests/…` at the destination.
    ///
    /// ENUMERATION POLICY. A full recursive listing of a large destination is
    /// expensive, so:
    ///   - Always enumerate the backup dir. It is small by construction (this
    ///     run's churn only) and it is the authoritative version record.
    ///   - Enumerate the live tree when the run transferred or deleted
    ///     anything, or when the last full enumeration is older than
    ///     `liveTreeRefreshInterval`. Otherwise carry the previous run's live
    ///     entries forward unchanged and mark coverage accordingly.
    ///   - If enumeration is cut short for any reason, record what was gathered
    ///     with `treeCoverage = .partial`. A partial manifest is useful; a
    ///     missing one is not.
    ///
    /// WHICH RUN "THE PREVIOUS RUN" MEANS
    /// ----------------------------------
    /// The newest run that CARRIES A LIVE TREE — never the newest by clock.
    /// They are different runs far more often than they look: an aborted run,
    /// a run that failed before it could list, and a run whose enumeration
    /// came back empty are all runs, all record a summary with the newest
    /// `finished_at`, and all hold zero entry rows. On the author's machine 17
    /// of 30 recorded runs are of that kind.
    ///
    /// Keying carry-forward on the newest run by clock is what produced the
    /// defect this policy exists to avoid. Sync `5907B6FD`'s newest run held
    /// ZERO rows while its predecessor held 6,965: the newest run inherited
    /// emptiness, recorded `treeCoverage = .none`, and became the source the
    /// next run would have inherited from in turn. Retention already learned
    /// this lesson once — its "dense" set is the newest run carrying a tree,
    /// not the newest by clock (see `RetentionPolicy.standard`, defect 3) —
    /// and that rule is what kept the real tree alive while this one was
    /// wrong. `latestRunCarryingLiveTree` is the same rule, applied at the
    /// place that causes the problem rather than the place that survives it.
    ///
    /// AND IT SAYS SO WHEN IT FAILS. A carry-forward that yields nothing from
    /// a run the catalog says holds thousands of rows is a FAILURE, not an
    /// empty tree, and the two are recorded differently: it logs at error
    /// level with both counts, re-enumerates rather than trusting the empty
    /// answer, and can never come out as `.none` (which means "no live
    /// listing was taken") or `.full` (which means "the destination really is
    /// empty"). `.partial` — "absence proves nothing" — is the only honest
    /// coverage for a listing that was attempted and did not arrive, and it
    /// is also self-healing: the next run sees coverage that is not `.full`
    /// and takes a fresh enumeration.
    func finish(
        runID: UUID,
        sync: ScheduledSync,
        startedAt: Date,
        finishedAt: Date,
        outcome: BackupManifest.Outcome,
        stats: BackupManifest.Stats,
        saved: [(folderFs: String, paths: Set<String>)]? = nil,
        savedComplete: Bool = true
    ) async {
        let remembered = inFlight.removeValue(forKey: runID)
        // `saved` is a watcher run's own account of what it put where. Its
        // folders are shared by the hour, so only those paths are this run's.
        // A run that saved nothing still names its folder: no folder at all
        // reads as "version history was off".
        let savedNothing = saved?.isEmpty == true
        let backupDirFs = saved?.first?.folderFs
            ?? remembered?.backupDirFs ?? sync.backupDirFsString(forDate: startedAt)

        // Everything below is best-effort by construction; the only way this
        // function can hurt a sync is by throwing, and it cannot.
        var versionedEntries: [BackupManifest.Entry] = []
        var versionedComplete: Bool?
        var liveEntries: [BackupManifest.Entry] = []
        var coverage: BackupManifest.TreeCoverage = .none

        if savedNothing, backupDirFs != nil {
            versionedComplete = savedComplete
        } else if let backupDirFs {
            let result = await enumerateVersions(backupDirFs: backupDirFs, destinationFs: sync.destinationFsString)
            versionedEntries = result.entries
            if let paths = saved?.first?.paths {
                versionedEntries = versionedEntries.filter { paths.contains(FileChangeVersioning.key($0.path)) }
            }
            versionedComplete = result.complete && savedComplete
            if !result.complete {
                recorderLogger.warning("Backup-dir enumeration incomplete for \(LogRedaction.name(sync.name), privacy: .public)")
            }
        }

        let catalog = Self.catalog()
        // The run whose tree a carry-forward would inherit. NOT `latestRun`;
        // see the note above `finish`.
        //
        // OFF THE MAIN ACTOR. This type is @MainActor, so every catalog call
        // below used to run on it — and `BackupCatalog` is one NSLock over one
        // SQLite store, shared with the retention pass that
        // `enforceCatalogRetention` deliberately runs in the background. Main
        // therefore blocked on a mutex a background sweep was holding: sampled
        // during a beachball, 714 of 1421 main-thread frames sat in
        // `__psynch_mutexwait` under `runs(syncID:)`, reached from right here.
        // The catalog is `nonisolated ... @unchecked Sendable` precisely so it
        // can be called from background work, which is what these now do.
        let syncID = sync.id
        let treeSource = await Task.detached(priority: .utility) {
            catalog?.latestRunCarryingLiveTree(syncID: syncID)
        }.value

        if Self.shouldEnumerateLiveTree(stats: stats, outcome: outcome, treeSource: treeSource, now: finishedAt) {
            let result = await enumerate(fs: sync.destinationFsString, budget: Self.liveTreeEnumerationBudget)
            (liveEntries, coverage) = recordEnumeration(
                result, sync: sync, treeSource: treeSource)
            lastLiveTreeSource = .enumerated(entries: liveEntries.count, complete: result.complete)
        } else if let treeSource, let catalog {
            // Carry forward. The destination provably did not change this run
            // (nothing transferred, nothing deleted), so re-walking it would
            // buy an identical answer at full network cost. Coverage is
            // inherited, never upgraded.
            // Also off the main actor: this reads the source run's ENTIRE live
            // tree out of the catalog (`allEntries`), which is the largest
            // single read in the file — 400,000 rows on the measured machine.
            let knownStale = stats.filesTransferred > 0 || stats.filesDeleted > 0
            let carried = await Task.detached(priority: .utility) {
                // This run moved files, so whatever we carry is known to be
                // behind the destination — it may not claim `.full`.
                Self.carryForwardLiveTree(
                    catalog: catalog, source: treeSource, knownStale: knownStale)
            }.value
            liveEntries = carried.entries
            coverage = carried.coverage
            lastLiveTreeSource = carried.source

            if case .carryForwardFailed(_, let expected) = carried.source {
                // LOUD, because a run that silently records an empty tree is
                // exactly the failure this subsystem exists to catch, and an
                // absent log line reads the same as a healthy one.
                recorderLogger.error("""
                    Carry-forward for \(LogRedaction.name(sync.name), privacy: .public) produced ZERO live \
                    entries from run \(LogRedaction.text(treeSource.runID.uuidString), privacy: .public), which \
                    the catalog says holds \(LogRedaction.text(expected), privacy: .public). Re-enumerating \
                    rather than recording an empty tree.
                    """)
                let recovery = await enumerate(fs: sync.destinationFsString, budget: Self.liveTreeEnumerationBudget)
                (liveEntries, coverage) = recordEnumeration(
                    recovery, sync: sync, treeSource: treeSource)
                lastLiveTreeSource = .enumerated(entries: liveEntries.count, complete: recovery.complete)
            }
        } else {
            lastLiveTreeSource = .noLiveListing
        }

        let manifest = BackupManifest(
            runID: runID,
            syncID: sync.id,
            syncName: sync.name,
            startedAt: startedAt,
            finishedAt: finishedAt,
            sourceFs: sync.sourceFsString,
            destinationFs: sync.destinationFsString,
            backupDirFs: backupDirFs,
            outcome: outcome,
            stats: stats,
            versionedEntries: versionedEntries,
            versionedComplete: versionedComplete,
            liveEntries: liveEntries,
            treeCoverage: coverage
        )

        await persist(manifest)
        await uploadManifestCopy(manifest, destinationFs: sync.destinationFsString)
        // A second folder (deletions the hourly one could not take) gets a record of its own.
        for extra in (saved ?? []).dropFirst() {
            let listing = await enumerateVersions(backupDirFs: extra.folderFs, destinationFs: sync.destinationFsString)
            let record = BackupManifest(
                syncID: sync.id,
                syncName: sync.name,
                startedAt: startedAt,
                finishedAt: finishedAt,
                sourceFs: sync.sourceFsString,
                destinationFs: sync.destinationFsString,
                backupDirFs: extra.folderFs,
                outcome: outcome,
                stats: BackupManifest.Stats(),
                versionedEntries: listing.entries.filter { extra.paths.contains(FileChangeVersioning.key($0.path)) },
                versionedComplete: listing.complete,
                treeCoverage: .none
            )
            await persist(record)
            await uploadManifestCopy(record, destinationFs: sync.destinationFsString)
        }
        // `--delete-excluded` still moves excluded destination files into the
        // backup dir (rclone has no protect rule), our manifests included.
        if let backupDirFs, !savedNothing {
            let recovered = await recoverDisplacedManifests(sync: sync, from: backupDirFs)
            if recovered > 0 {
                recorderLogger.notice("Recovered \(recovered) displaced run record(s) for \(LogRedaction.name(sync.name), privacy: .public)")
            }
        }
    }

    /// Called when a run refused to start or stopped itself — most importantly
    /// when `BackupDeleteGuard` trips. Records an `.aborted` manifest carrying
    /// `reason` so the watchdog and the health banner can quote it.
    ///
    /// The live tree is not listed. The backup dir is: a run cancelled or
    /// stopped partway has already moved files into it, and those are saved
    /// versions like any other. That listing can wait on the shared rclone
    /// queue, so callers must not hold a run open for it. Also, a
    /// row EXISTS for the attempt — a sync whose last three runs all aborted
    /// looks, without these rows, exactly like a sync that simply never ran.
    func abort(sync: ScheduledSync, startedAt: Date, reason: String) async {
        var stats = BackupManifest.Stats()
        stats.abortReason = reason

        let finishedAt = Date()
        let backupDirFs = sync.backupDirFsString(forDate: startedAt)
        var displaced: Enumeration?
        if let backupDirFs {
            displaced = await enumerateVersions(backupDirFs: backupDirFs, destinationFs: sync.destinationFsString)
        }

        let manifest = BackupManifest(
            syncID: sync.id,
            syncName: sync.name,
            startedAt: startedAt,
            finishedAt: finishedAt,
            sourceFs: sync.sourceFsString,
            destinationFs: sync.destinationFsString,
            backupDirFs: backupDirFs,
            outcome: .aborted,
            stats: stats,
            versionedEntries: displaced?.entries ?? [],
            versionedComplete: displaced?.complete,
            treeCoverage: .none
        )
        await persist(manifest)
        await uploadManifestCopy(manifest, destinationFs: sync.destinationFsString)
    }

    /// How stale a live-tree enumeration may get before the next run refreshes
    /// it even though nothing transferred.
    nonisolated static let liveTreeRefreshInterval: TimeInterval = 24 * 60 * 60

    /// Hard cap on entries gathered in one enumeration. Past this the manifest
    /// is marked `.partial` rather than growing without bound — a manifest that
    /// OOMs the app during a nightly backup would be a self-inflicted outage,
    /// and `.partial` is a first-class, honestly-handled state in the resolver.
    ///
    /// Handed to the Go walk, which stops there. Note it bounds ENTRIES, and
    /// directories count toward it too — the point is bounding what the listing
    /// costs in memory, and a directory entry costs the same as a file entry.
    static let maxEntriesPerEnumeration = 400_000

    /// Wall-clock budgets for the two enumerations. A live tree is a
    /// sequential READDIR per directory: on an sftp NAS a home backup's tens
    /// of thousands of directories is minutes even when every answer is
    /// prompt, and until today each file also cost an `md5sum` on the server.
    /// Past the budget the walk returns what it has and the manifest records
    /// partial coverage — which the catalog already understands — instead of
    /// holding anything open.
    static let liveTreeEnumerationBudget: TimeInterval = 15 * 60
    static let versionedEnumerationBudget: TimeInterval = 5 * 60

    /// Pure, and `static` so it can be tested directly: this decides how often
    /// the app takes a multi-minute exclusive lock on the shared rclone queue,
    /// which makes it worth asserting on rather than inferring from behaviour.
    nonisolated static func shouldEnumerateLiveTree(
        stats: BackupManifest.Stats,
        outcome: BackupManifest.Outcome,
        treeSource: BackupRunSummary?,
        now: Date
    ) -> Bool {
        if outcome == .aborted { return false }
        // A run that moved files USED to force a full re-walk here. On a
        // machine with several active syncs that meant near-continuous
        // whole-tree enumerations — and each one owns the app's single serial
        // Go queue for MINUTES, because every rclone call in the app shares it.
        // Observed 2026-08-05: 'PCloud Syncs:Backup/MacBook Pro/Users/…' held
        // that queue for over fifteen minutes straight, which starved every
        // other rclone-backed feature, the merge check among them.
        //
        // The walk was not buying much for the cost. The half of a manifest
        // that recovery actually depends on is the VERSIONED half, read from
        // the small dated backup-dir, and that is taken on every run either
        // way. The live tree is a picture of the destination, and a picture
        // one refresh old, HONESTLY LABELLED, is worth far more than a fresh
        // one that makes the rest of the app unusable while it is taken.
        //
        // So freshness is now purely time-based, and a tree carried across a
        // run that moved files is recorded `.partial` rather than `.full` —
        // see `carryForwardLiveTree(catalog:source:knownStale:)`. The resolver
        // already distinguishes the two, so nothing downstream is being
        // told a picture is better than it is.
        // `.partial` counts as a tree to carry. It must: a run that moves
        // files now records `.partial`, so demanding `.full` here would put
        // the forced walk straight back — once per transferring run, which is
        // the behaviour being removed. `.none` is the real "nothing to carry".
        guard let treeSource, treeSource.treeCoverage != .none else {
            // No usable previous listing to carry forward — take one now, or
            // the catalog never gets a live tree at all for a destination that
            // simply never changes. Staleness is measured against the run that
            // HOLDS the tree, not against whatever ran most recently: a string
            // of empty runs must not keep resetting the refresh clock on a
            // picture that is genuinely a week old.
            return true
        }
        return now.timeIntervalSince(treeSource.finishedAt) >= Self.liveTreeRefreshInterval
    }

    // MARK: - Live tree provenance

    /// Where the live half of a manifest came from, as a VALUE rather than as
    /// an empty array that could mean either "the destination is empty" or
    /// "we failed to find out". Recorded on `lastLiveTreeSource` after every
    /// `finish` so a test — and anything auditing a run afterwards — can tell
    /// the two apart without reading the log.
    nonisolated enum LiveTreeSource: Equatable, Sendable {
        /// The destination was walked. `complete == false` means the walk was
        /// cut short, which is recorded as `.partial` coverage.
        case enumerated(entries: Int, complete: Bool)
        /// A previous run's tree was copied unchanged.
        case carriedForward(from: UUID, rows: Int)
        /// The source run claims `expected` rows and the catalog returned
        /// none. NOT an empty tree; a failed copy.
        case carryForwardFailed(from: UUID, expected: Int)
        /// No live listing was taken and none was carried — an aborted run
        /// with no tree behind it. The only case `.none` coverage is honest.
        case noLiveListing
    }

    /// The live-tree decision of the most recent `finish`. Diagnostic only,
    /// never persisted.
    private(set) var lastLiveTreeSource: LiveTreeSource = .noLiveListing

    /// The result of copying a run's live tree forward.
    ///
    /// Deliberately NOT `Sendable`: `BackupManifest.Entry` is not, and this
    /// value never leaves the call that produced it.
    nonisolated struct CarriedLiveTree {
        var entries: [BackupManifest.Entry]
        var coverage: BackupManifest.TreeCoverage
        var source: LiveTreeSource
    }

    /// Copy `source`'s live tree into manifest entries.
    ///
    /// Pure with respect to the network and free of the recorder's state, so
    /// the interesting cases — a non-empty predecessor, and a predecessor the
    /// catalog will not hand back — are testable against a real catalog
    /// without a sync engine behind them.
    ///
    /// Coverage rules, in the order they matter:
    ///   * rows carried -> the source's own coverage, INHERITED, never upgraded;
    ///   * no rows, but the source says it holds some -> `.partial` plus a
    ///     `carryForwardFailed` marker. Never `.none`: `.none` means "no live
    ///     listing was taken", and we took one, from a run that says the tree
    ///     is not empty;
    ///   * no rows and the source holds none either -> `.partial` again,
    ///     because a run with no tree is not evidence that there is no tree.
    ///     (`latestRunCarryingLiveTree` will not return such a run, so this
    ///     arm exists to be safe rather than because it is reachable.)
    /// - Parameter knownStale: this run changed the destination, so the
    ///   carried picture is provably behind it. Coverage is capped at
    ///   `.partial`: still usable, never mistakable for a fresh full listing.
    nonisolated static func carryForwardLiveTree(
        catalog: BackupCatalog, source: BackupRunSummary, knownStale: Bool = false
    ) -> CarriedLiveTree {
        let expected = catalog.liveEntryRowCount(runID: source.runID)
        let carried = catalog.allEntries(runID: source.runID, kind: .live)

        guard !carried.isEmpty else {
            return CarriedLiveTree(
                entries: [], coverage: .partial,
                source: .carryForwardFailed(from: source.runID, expected: expected))
        }

        let entries = carried.map {
            BackupManifest.Entry(path: $0.path, size: $0.size, modTime: $0.modTime,
                                 hash: $0.hash, hashKind: $0.hashKind, presence: $0.presence)
        }
        return CarriedLiveTree(
            entries: entries,
            coverage: knownStale ? .partial : source.treeCoverage,
            source: .carriedForward(from: source.runID, rows: entries.count))
    }

    /// Turn an enumeration into the manifest's live half, reporting anything
    /// that deserves reporting on the way past.
    ///
    /// An enumeration that comes back EMPTY is only `.full` when no earlier
    /// run of this sync ever saw a tree. Otherwise it is `.partial` and it is
    /// logged: a destination that listed 6,965 files yesterday and zero today
    /// is overwhelmingly a listing that failed in a way the backend reported
    /// as success — a missing local volume, a remote that vanished from the
    /// config — and recording `.full` would bake "there is nothing here" into
    /// the catalog AND hand the next run an empty tree to carry forward. That
    /// is the chain that produced the zero-entry runs on the real machine.
    private func recordEnumeration(
        _ result: Enumeration, sync: ScheduledSync, treeSource: BackupRunSummary?
    ) -> ([BackupManifest.Entry], BackupManifest.TreeCoverage) {
        if !result.complete {
            recorderLogger.warning("""
                Live-tree enumeration incomplete for \(LogRedaction.name(sync.name), privacy: .public) — \
                recording \(LogRedaction.text(result.entries.count), privacy: .public) entries as partial
                """)
        }

        guard result.entries.isEmpty, let treeSource, treeSource.liveEntryCount > 0 else {
            return (result.entries, result.complete ? .full : .partial)
        }

        recorderLogger.error("""
            Live-tree enumeration of \(LogRedaction.name(sync.name), privacy: .public) returned NO entries, but run \
            \(LogRedaction.text(treeSource.runID.uuidString), privacy: .public) saw \
            \(LogRedaction.text(treeSource.liveEntryCount), privacy: .public). Recording partial coverage rather \
            than an empty tree.
            """)
        return ([], .partial)
    }

    // MARK: - Persistence

    /// Resolve the process-wide catalog, opening it on first use.
    ///
    /// KEK: the catalog's own `StableLocalDBKEK` purpose, so its key rotates
    /// independently of the media and offline caches. That isolation matters
    /// more here than for the other stores — the catalog describes the SHAPE of
    /// the user's entire filesystem (every path, size and mtime ever backed
    /// up), not just cached content.
    ///
    /// `.resolve` is fail-closed by design — `.unavailable` means the real key
    /// may still exist (Keychain locked), and opening under a substitute would
    /// permanently orphan every row already written. So we simply don't open,
    /// and the app falls back to live listings until the next attempt.
    ///
    /// `nonisolated`: the first call does a keychain lookup and opens SQLite, so
    /// launch-time callers (the watchdog) invoke it from a background executor.
    nonisolated static func catalog() -> BackupCatalog? {
        #if DEBUG
        if let override = catalogOverrideForTesting { return override }
        #endif
        if let existing = BackupCatalog.shared { return existing }
        // A test host IS the production app, so this would open the owner's real
        // catalog. Runs that finish after a test's teardown cleared the override
        // recorded rows into it and ran retention over it, and the suspension
        // tests' process-wide release closed its handle mid-sweep. No catalog is a
        // state every caller already has to survive.
        if ESKeychain.isTestProcess { return nil }
        guard let kek = StableLocalDBKEK.durableKEKSource(for: .backupCatalog) else { return nil }
        return BackupCatalog.openShared(kekSource: kek)
    }

    #if DEBUG
    /// Test hook: a throwaway catalog that every recorder entry point uses
    /// INSTEAD of the shared App Group one. Unit tests run inside the
    /// production test host, so without this a recorder test would write runs
    /// into the owner's real catalog.
    nonisolated(unsafe) static var catalogOverrideForTesting: BackupCatalog?
    #endif

    private func persist(_ manifest: BackupManifest) async {
        guard let catalog = Self.catalog() else {
            recorderLogger.notice("Catalog unavailable; run \(LogRedaction.text(manifest.runID.uuidString), privacy: .public) not indexed locally")
            return
        }
        // `record` takes the same catalog lock as the retention pass, so it is
        // awaited off the main actor for the same reason as the reads in
        // `finish`. Retention itself is already detached below.
        let recorded = await Task.detached(priority: .utility) {
            catalog.record(manifest)
        }.value
        if !recorded {
            recorderLogger.error("Failed to record run \(LogRedaction.text(manifest.runID.uuidString), privacy: .public) in catalog")
        }
        enforceCatalogRetention(catalog: catalog, syncID: manifest.syncID)
    }

    // MARK: - Catalog retention

    /// How many recorded runs pass between full space-reclamation attempts.
    ///
    /// Thinning happens on EVERY run — it is two indexed DELETEs and it is what
    /// keeps the row count bounded. Handing the freed pages back to the
    /// filesystem is the expensive half: on a catalog that predates incremental
    /// auto-vacuum the first pass is a full VACUUM, which rewrites the whole
    /// file. Doing that once every 16 runs keeps the amortised cost invisible
    /// while still meaning "the disk gets its space back on its own", which is
    /// the property the user actually asked for.
    ///
    /// The first pass after launch always reclaims (`recordedRuns` starts at 0),
    /// so an existing oversized catalog is converted and shrunk on the very
    /// next backup rather than after sixteen of them.
    private static let reclaimEvery = 16

    private var recordedRuns = 0

    /// Bound the catalog for one sync, off the main actor.
    ///
    /// Fire-and-forget by design. A retention pass that fails, is cancelled, or
    /// is still running when the app quits costs exactly one deferred cleanup —
    /// the next run does it. A retention pass that could fail a sync would
    /// violate this file's hard rule.
    func enforceCatalogRetention(catalog: BackupCatalog, syncID: UUID) {
        let shouldReclaim = recordedRuns % Self.reclaimEvery == 0
        recordedRuns &+= 1

        // ONE PASS AT A TIME. Every recorded run used to start its own detached
        // sweep of every sync, so backups finishing together queued several
        // sweeps on the catalog's single lock (sampled: three at once, one
        // holding it). A request that arrives while a pass is running only
        // marks that one more pass is wanted; however many arrive, they cost
        // one extra pass, which sees every run recorded before it started.
        retentionWantsReclaim = retentionWantsReclaim || shouldReclaim
        if retentionPassActive {
            retentionPassRequested = true
            return
        }
        retentionPassActive = true
        Task { @MainActor in
            while true {
                retentionPassRequested = false
                let reclaim = retentionWantsReclaim
                retentionWantsReclaim = false
                retentionPassesStarted &+= 1
                await Self.retentionPass(catalog: catalog, syncID: syncID, shouldReclaim: reclaim)
                if !retentionPassRequested { break }
            }
            retentionPassActive = false
        }
    }

    private(set) var retentionPassActive = false
    private var retentionPassRequested = false
    private var retentionWantsReclaim = false
    /// Test hook: how many retention passes actually started.
    private(set) var retentionPassesStarted = 0

    private nonisolated static func retentionPass(
        catalog: BackupCatalog, syncID: UUID, shouldReclaim: Bool
    ) async {
        await Task.detached(priority: .utility) {
            let migration = catalog.migrateKeyColumnsToBlobIfNeeded(budget: 120)
            if !migration.alreadyMigrated {
                recorderLogger.notice("Catalog key columns: \(LogRedaction.text(migration.summary), privacy: .public)")
            }

            // EVERY sync, not just the one that just ran. Scoping the pass to
            // the recording sync is what made the first version of this policy
            // invisible: measured on the real 1.73 GB catalog, 100% of the
            // superseded rows in the database belonged to a sync that had not
            // recorded a run since the retention build shipped, so the pass
            // had nothing to look at and said nothing about it.
            let outcome = catalog.enforceRetentionIfNeeded()

            // LOGGED UNCONDITIONALLY. The previous version logged only when
            // `didWork` was true, which meant a policy that thinned zero rows
            // on a 1.73 GB catalog produced an empty log — indistinguishable
            // from a healthy one, and the reason this shipped as working.
            // `RetentionOutcome.summary` always names a decision and, when
            // that decision is "nothing was eligible", names the reason.
            recorderLogger.notice("""
                Catalog retention after \(LogRedaction.text(syncID.uuidString), privacy: .public): \
                \(LogRedaction.text(outcome.summary), privacy: .public)
                """)

            guard shouldReclaim else { return }
            let before = catalog.storageReport()
            let reclaimed = catalog.reclaimSpace()
            let after = catalog.storageReport()
            // Logged unconditionally, and with the BEFORE figure, so that a
            // regression in catalog size is visible in the log of a machine
            // that is behaving normally — not only on the one that filled up.
            recorderLogger.notice("""
                Catalog storage: \(LogRedaction.text(after.summary), privacy: .public) \
                (was \(LogRedaction.text(before.bytes), privacy: .public) bytes; \
                reclaim \(LogRedaction.text(reclaimed ? "ran" : "skipped"), privacy: .public))
                """)
        }.value
    }

    /// Write the destination-side copy. This is the half that survives the
    /// machine dying, so a failure here is worth logging but never worth
    /// surfacing as a sync failure.
    private func uploadManifestCopy(_ manifest: BackupManifest, destinationFs: String) async {
        // Encoding deflates the manifest. This class is @MainActor, and a
        // home-folder manifest took 1–1.6 s to compress: 140 main-thread
        // hangs in one day's log, each one a beachball. Off the main actor.
        let encoded = await Task.detached(priority: .utility) { try? BackupManifestCodec.encode(manifest) }.value
        guard let data = encoded else {
            recorderLogger.error("Manifest encode failed for \(LogRedaction.text(manifest.runID.uuidString), privacy: .public)")
            return
        }
        let relative = BackupManifestCodec.destinationPath(syncID: manifest.syncID, runID: manifest.runID)
        let (remote, basePath) = BackupFs.split(destinationFs)

        guard let remote else {
            // Local destination: no rclone round-trip needed. Deliberately NOT
            // via URL(fileURLWithPath:) round-tripping of a remote-style path —
            // see the NFC trap — but this path IS local, so it is safe.
            let target = URL(fileURLWithPath: basePath).appendingPathComponent(relative)
            do {
                try FileManager.default.createDirectory(
                    at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
                try data.write(to: target, options: .atomic)
            } catch {
                recorderLogger.error("Local manifest write failed: \(LogRedaction.text(error.localizedDescription), privacy: .public)")
            }
            return
        }

        let staging = FileManager.default.temporaryDirectory
            .appendingPathComponent("manifest-\(manifest.runID.uuidString).tmp")
        defer { try? FileManager.default.removeItem(at: staging) }
        do {
            try data.write(to: staging, options: .atomic)
            let remotePath = basePath.isEmpty ? relative : "\(basePath)/\(relative)"
            try await DirectRcloneInterface.shared.uploadFile(
                localPath: staging.path, remote: remote, remotePath: remotePath)
        } catch {
            recorderLogger.error("Manifest upload failed: \(LogRedaction.text(error.localizedDescription), privacy: .public)")
        }
    }

    /// Rebuild the local catalog for a sync by reading the manifest copies
    /// stored at its destination. This is what makes a backup portable: on a
    /// fresh Mac the catalog is empty, and without this Time Portal would
    /// report "no history" for a destination that has years of it.
    ///
    /// Returns the number of runs imported.
    @discardableResult
    func rebuildCatalogFromDestination(sync: ScheduledSync) async -> Int {
        guard let catalog = Self.catalog() else { return 0 }

        // History displaced by earlier runs (see `recoverDisplacedManifests`)
        // sits in the dated backup dirs. Put it back first, so the import
        // below sees every run the destination still holds anywhere.
        let recovered = await recoverAllDisplacedManifests(sync: sync)
        if recovered > 0 {
            recorderLogger.notice("Recovered \(recovered) run record(s) from version history for \(LogRedaction.name(sync.name), privacy: .public)")
        }

        let destinationFs = sync.destinationFsString
        let relativeDirectory = BackupManifestCodec.destinationDirectory(syncID: sync.id)
        let (remote, basePath) = BackupFs.split(destinationFs)

        var imported = 0

        // OFF THE MAIN ACTOR, and only for runs the catalog does not already
        // hold. This type is @MainActor, and `catalog.record` replaces a run
        // wholesale (delete + re-insert every entry in one transaction). The
        // launch-time repair used to do that for EVERY manifest on main, so a
        // backup with years of history pinned the main thread inside
        // `sqlite3_step` (sampled at ~97% CPU, 5.5 GB resident, beachballing)
        // re-writing rows it already had. A run already in the catalog is
        // complete — `record` is one transaction — so there is nothing to
        // repair: skip it before downloading or decoding anything.
        let syncID = sync.id
        let known: Set<UUID> = await Task.detached(priority: .utility) {
            Set(catalog.runs(syncID: syncID).map(\.runID))
        }.value

        guard let remote else {
            let directory = URL(fileURLWithPath: basePath).appendingPathComponent(relativeDirectory)
            let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
            for name in names {
                guard let runID = BackupManifestCodec.runID(fromFileName: name), !known.contains(runID) else { continue }
                let url = directory.appendingPathComponent(name)
                let recorded = await Task.detached(priority: .utility) { () -> Bool in
                    // One manifest at a time, released before the next, so the
                    // import's memory is one run's entries, not the whole history's.
                    autoreleasepool {
                        guard let data = try? Data(contentsOf: url),
                              let manifest = BackupManifestCodec.decode(data) else { return false }
                        return catalog.record(manifest)
                    }
                }.value
                if recorded { imported += 1 }
            }
            recorderLogger.notice("Rebuilt catalog for \(LogRedaction.name(sync.name), privacy: .public): \(imported) runs (local)")
            return imported
        }

        let remoteDirectory = basePath.isEmpty ? relativeDirectory : "\(basePath)/\(relativeDirectory)"
        let listed = await listDirectory(remote: remote, path: remoteDirectory)
        for file in listed where !file.isDirectory {
            guard let runID = BackupManifestCodec.runID(fromFileName: file.name), !known.contains(runID) else { continue }
            let staging = FileManager.default.temporaryDirectory
                .appendingPathComponent("manifest-import-\(UUID().uuidString).tmp")
            defer { try? FileManager.default.removeItem(at: staging) }
            do {
                try await DirectRcloneInterface.shared.downloadFile(
                    remote: remote, remotePath: file.path, localPath: staging.path)
            } catch {
                recorderLogger.error("Manifest download failed for \(LogRedaction.name(file.name), privacy: .public)")
                continue
            }
            let stagingURL = staging
            let recorded = await Task.detached(priority: .utility) { () -> Bool in
                autoreleasepool {
                    guard let data = try? Data(contentsOf: stagingURL),
                          let manifest = BackupManifestCodec.decode(data) else { return false }
                    return catalog.record(manifest)
                }
            }.value
            if recorded { imported += 1 }
        }
        recorderLogger.notice("Rebuilt catalog for \(LogRedaction.name(sync.name), privacy: .public): \(imported) runs")
        return imported
    }

    // MARK: - Displaced manifests

    /// Run records that rclone moved off the destination into a dated backup
    /// dir. Before `ScheduledSync.appStateRule` existed EVERY `sync` did this —
    /// nothing excluded `.enterspace/`, so each run deleted the previous runs'
    /// manifests (into its backup dir) — and `--delete-excluded` still does.
    /// The destination therefore held only the newest manifest, and a catalog
    /// rebuilt from it held one run.
    ///
    /// Copies any that are missing back to `<destination>/.enterspace/manifests/
    /// <sync>/`. Copies, never moves: the displaced copy stays where it is. Once
    /// back, retention sees them as existing outside the dated dir, so those
    /// dirs become prunable again instead of being kept forever for "orphans".
    /// Best-effort; never throws. Returns the number copied back.
    @discardableResult
    func recoverDisplacedManifests(sync: ScheduledSync, from backupDirFs: String) async -> Int {
        let relative = BackupManifestCodec.destinationDirectory(syncID: sync.id)
        let (sourceRemote, sourcePath) = BackupFs.split(BackupFs.appending(backupDirFs, relative))
        let (targetRemote, targetPath) = BackupFs.split(BackupFs.appending(sync.destinationFsString, relative))
        guard sourceRemote == targetRemote else { return 0 }

        guard let remote = sourceRemote else {
            let fm = FileManager.default
            let names = (try? fm.contentsOfDirectory(atPath: sourcePath)) ?? []
            var recovered = 0
            for name in names where BackupManifestCodec.runID(fromFileName: name) != nil {
                let target = URL(fileURLWithPath: targetPath).appendingPathComponent(name)
                guard !fm.fileExists(atPath: target.path) else { continue }
                do {
                    try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
                    try fm.copyItem(at: URL(fileURLWithPath: sourcePath).appendingPathComponent(name), to: target)
                    recovered += 1
                } catch {
                    recorderLogger.error("Recovering a run record failed: \(LogRedaction.text(error.localizedDescription), privacy: .public)")
                }
            }
            return recovered
        }

        let displaced = await listDirectory(remote: remote, path: sourcePath)
            .filter { !$0.isDirectory && BackupManifestCodec.runID(fromFileName: $0.name) != nil }
        guard !displaced.isEmpty else { return 0 }
        let present = Set(await listDirectory(remote: remote, path: targetPath).map(\.name))
        var recovered = 0
        for file in displaced where !present.contains(file.name) {
            let staging = FileManager.default.temporaryDirectory
                .appendingPathComponent("manifest-recover-\(UUID().uuidString).tmp")
            defer { try? FileManager.default.removeItem(at: staging) }
            do {
                try await DirectRcloneInterface.shared.downloadFile(
                    remote: remote, remotePath: file.path, localPath: staging.path)
                try await DirectRcloneInterface.shared.uploadFile(
                    localPath: staging.path, remote: remote,
                    remotePath: targetPath.isEmpty ? file.name : "\(targetPath)/\(file.name)")
                recovered += 1
            } catch {
                recorderLogger.error("Recovering a run record failed: \(LogRedaction.text(error.localizedDescription), privacy: .public)")
            }
        }
        return recovered
    }

    // MARK: - Self-repair

    /// Bumped if the repair ever needs to run again everywhere.
    nonisolated static let historyRepairVersion = 1

    /// Per-device record of which syncs have been repaired. Tests swap it.
    var repairDefaults: UserDefaults = .standard

    nonisolated static func historyRepairKey(_ syncID: UUID) -> String {
        "backupHistoryRepair.v\(historyRepairVersion).\(syncID.uuidString)"
    }

    /// Automatic, once per sync per device, in the background at launch:
    /// repairs backups damaged before `ScheduledSync.appStateRule` existed.
    ///
    ///  * Run records the old rule set let rclone move into the dated backup
    ///    dirs are copied back to the destination, so the backup describes
    ///    its own history again — and those dated dirs, held forever because
    ///    they kept the only copy of a record, become prunable by retention.
    ///  * Any record this device's catalog lacks is imported, so a Mac set up
    ///    after the backups started gets its Time Portal history.
    ///
    /// A destination that cannot be reached right now (an unplugged drive, no
    /// network) is skipped WITHOUT marking it done, so a later launch repairs
    /// it. Returns the number of runs imported, for logging and tests.
    @discardableResult
    func repairDisplacedHistoryIfNeeded(syncs: [ScheduledSync]) async -> Int {
        var imported = 0
        for sync in syncs where sync.isEnabled && sync.backupDirEnabled
            && sync.syncType != .photosBackup && !sync.effectiveSingleFile {
            let key = Self.historyRepairKey(sync.id)
            guard !repairDefaults.bool(forKey: key) else { continue }
            guard await destinationReachable(sync) else {
                recorderLogger.notice("History repair for \(LogRedaction.name(sync.name), privacy: .public) waits: destination not reachable")
                continue
            }
            imported += await rebuildCatalogFromDestination(sync: sync)
            repairDefaults.set(true, forKey: key)
        }
        return imported
    }

    /// Can the destination be listed right now? A failed listing, unlike an
    /// empty one, must not let the repair mark itself done.
    private func destinationReachable(_ sync: ScheduledSync) async -> Bool {
        let (remote, path) = BackupFs.split(sync.destinationFsString)
        guard let remote else {
            var isDirectory: ObjCBool = false
            return FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory) && isDirectory.boolValue
        }
        return await withCheckedContinuation { continuation in
            DirectRcloneInterface.shared.listFiles(remote: remote, path: path) { result in
                if case .success = result { continuation.resume(returning: true) } else { continuation.resume(returning: false) }
            }
        }
    }

    /// `recoverDisplacedManifests` over every dated backup dir of this sync.
    /// One listing per dir, so it belongs in a rebuild, not on every run.
    func recoverAllDisplacedManifests(sync: ScheduledSync) async -> Int {
        guard let baseFs = sync.backupDirBaseFsString else { return 0 }
        let (remote, basePath) = BackupFs.split(baseFs)
        let runDirs: [String]
        if let remote {
            runDirs = await listDirectory(remote: remote, path: basePath)
                .filter(\.isDirectory).map(\.name)
        } else {
            runDirs = ((try? FileManager.default.contentsOfDirectory(
                at: URL(fileURLWithPath: basePath), includingPropertiesForKeys: [.isDirectoryKey])) ?? [])
                .filter { (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true }
                .map(\.lastPathComponent)
        }
        var total = 0
        for dir in runDirs.sorted() {
            total += await recoverDisplacedManifests(sync: sync, from: BackupFs.appending(baseFs, dir))
        }
        return total
    }

    // MARK: - Enumeration

    struct Enumeration {
        var entries: [BackupManifest.Entry] = []
        /// False when a cap was hit or a listing errored — the caller records
        /// `.partial` so the resolver never reads absence as proof.
        var complete: Bool = true
    }

    /// The run's backup dir. rclone only creates it once something is moved
    /// there, so a missing one beside a destination that is present means
    /// nothing was displaced, not that the listing failed.
    private func enumerateVersions(backupDirFs: String, destinationFs: String) async -> Enumeration {
        let (remote, path) = BackupFs.split(backupDirFs)
        if remote == nil, !FileManager.default.fileExists(atPath: path) {
            let destination = BackupFs.split(destinationFs)
            return Enumeration(complete: destination.remote == nil
                               && FileManager.default.fileExists(atPath: destination.path))
        }
        return await enumerate(fs: backupDirFs, budget: Self.versionedEnumerationBudget,
                               missingIsEmpty: true)
    }

    /// Recursively enumerate an fs into manifest entries. Never throws; a
    /// failure anywhere yields `complete == false` and whatever was gathered.
    private func enumerate(fs: String, budget: TimeInterval,
                           missingIsEmpty: Bool = false) async -> Enumeration {
        let (remote, path) = BackupFs.split(fs)
        guard let remote else { return enumerateLocal(rootPath: path) }

        var result = Enumeration()
        let root = path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))

        do {
            let listed = try await DirectRcloneInterface.shared.listBackupContentsChecked(
                remote: remote,
                snapshotPath: root,
                maxEntries: Self.maxEntriesPerEnumeration,
                timeoutSeconds: Int(budget))

            // One unreadable directory does not discard the rest of the tree;
            // the Go walk skips it and reports `complete == false`, which
            // becomes `.partial` at the call site.
            result.complete = listed.complete
            result.entries.reserveCapacity(listed.items.count)
            // Our own bookkeeping at the destination is not backup content.
            // Dropping it here rather than at the reader keeps it out of the
            // manifest AND the catalog: a row we would only ever skip is a row
            // worth not writing. Local enumeration gets this for free via
            // `.skipsHiddenFiles`; a remote listing has no such filter.
            for item in listed.items where !item.isDir && !BackupControlFiles.isOurs(item.path) {
                result.entries.append(BackupManifest.Entry(
                    path: item.path,
                    size: item.size,
                    modTime: Self.parseModTime(item.modTime),
                    hash: item.hash,
                    hashKind: item.hashKind,
                    presence: .present))
            }
        } catch {
            // A listing that failed outright yields no entries AND
            // `complete == false`, never a manifest that quietly claims the
            // destination is empty.
            if missingIsEmpty, Self.isMissingDirectory(error) { return result }
            recorderLogger.error(
                "Enumeration failed for \(LogRedaction.text(fs), privacy: .public): \(LogRedaction.text(error.localizedDescription), privacy: .public)")
            result.complete = false
        }
        return result
    }

    /// The backend answered, and the answer was that there is no such folder.
    nonisolated static func isMissingDirectory(_ error: Error) -> Bool {
        error.localizedDescription.localizedCaseInsensitiveContains("directory not found")
    }

    private func enumerateLocal(rootPath: String) -> Enumeration {
        var result = Enumeration()
        let root = URL(fileURLWithPath: rootPath, isDirectory: true)

        // A root that is not there is a FAILED listing, not an empty tree.
        // `FileManager.enumerator(at:)` is lazy and hands back a perfectly
        // valid enumerator for a directory that does not exist, which then
        // yields nothing — so an unmounted external drive or a destination
        // the user moved produced `complete == true` with zero entries, i.e.
        // a manifest claiming a complete listing of an empty destination.
        // That claim is what the next run then carries forward.
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: root.path, isDirectory: &isDirectory),
              isDirectory.boolValue else {
            recorderLogger.error(
                "Local enumeration root is missing or not a directory; recording partial coverage")
            result.complete = false
            return result
        }

        guard let walker = FileManager.default.enumerator(
            at: root,
            includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey],
            options: [.skipsHiddenFiles, .producesRelativePathURLs]) else {
            result.complete = false
            return result
        }
        for case let url as URL in walker {
            if result.entries.count >= Self.maxEntriesPerEnumeration {
                result.complete = false
                break
            }
            guard let values = try? url.resourceValues(
                forKeys: [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey]),
                  values.isRegularFile == true else { continue }
            // Relative to the walk root BY CONSTRUCTION. Stripping `root.path`
            // from `url.path` instead breaks when the destination sits under a
            // symlinked directory (/tmp, /var, a linked backup folder): the
            // enumerator reports the RESOLVED path, the prefix no longer
            // matches, and every entry was recorded with an absolute path.
            let relative = url.relativePath
            result.entries.append(BackupManifest.Entry(
                path: relative,
                size: Int64(values.fileSize ?? 0),
                modTime: values.contentModificationDate ?? Date(),
                presence: .present))
        }
        return result
    }

    /// `listFiles` with its completion handler adapted, returning [] rather
    /// than throwing. Used only for manifest DISCOVERY — one flat directory of
    /// manifest blobs — where an empty listing and a failed listing are
    /// genuinely equivalent: either way there is nothing to import. Tree
    /// enumeration, which must tell those two apart, goes through
    /// `listBackupContentsChecked` instead.
    private func listDirectory(remote: String, path: String) async -> [DirectRemoteFile] {
        await withCheckedContinuation { continuation in
            DirectRcloneInterface.shared.listFiles(remote: remote, path: path) { result in
                switch result {
                case .success(let files): continuation.resume(returning: files)
                case .failure: continuation.resume(returning: [])
                }
            }
        }
    }

    /// rclone hands back RFC-3339; a few backends omit fractional seconds.
    /// A modTime we cannot parse becomes `.distantPast` rather than "now":
    /// "now" would make an old file look freshly written and the resolver would
    /// conclude it did not exist at any earlier instant, hiding it from every
    /// point-in-time listing. `.distantPast` fails the other way — the file
    /// stays visible.
    private static func parseModTime(_ raw: String) -> Date {
        guard !raw.isEmpty else { return .distantPast }
        if let date = iso8601WithFraction.date(from: raw) { return date }
        if let date = iso8601Plain.date(from: raw) { return date }
        return .distantPast
    }

    private static let iso8601WithFraction: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()

    private static let iso8601Plain: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter
    }()
}

// MARK: - ScheduledSync → fs strings

extension ScheduledSync {

    /// The sync's source as an rclone fs string.
    var sourceFsString: String {
        BackupFs.make(remote: sourceRemote, path: sourcePath)
    }

    /// The sync's destination as an rclone fs string.
    var destinationFsString: String {
        BackupFs.make(remote: destinationRemote, path: destinationPath)
    }

    /// The dated backup dir this run writes to, as an fs string, or nil when
    /// version history is off. `date` must be the run's start instant so the
    /// recorded manifest names the same directory rclone actually wrote to.
    func backupDirFsString(forDate date: Date) -> String? {
        guard let path = getFullBackupDirPath(forDate: date) else { return nil }
        return BackupFs.make(remote: destinationRemote, path: path)
    }

    /// The undated backup dir root, as an fs string, or nil when version
    /// history is off.
    var backupDirBaseFsString: String? {
        guard let base = getBackupDirBasePath() else { return nil }
        return BackupFs.make(remote: destinationRemote, path: base)
    }
}
