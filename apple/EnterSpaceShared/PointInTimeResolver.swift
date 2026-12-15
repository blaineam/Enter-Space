//
//  PointInTimeResolver.swift
//  Enter Space
//
//  Reconstructs "what did my backup hold at time T" from the catalog.
//
//  THE MODEL
//  ---------
//  rclone's `--backup-dir` is a REVERSE-DELTA store. The live destination
//  holds the current state; each dated backup dir holds the versions that were
//  displaced by the run that created it. So a dated directory is NOT a
//  snapshot of the tree — it is only that run's churn.
//
//  Time Portal used to browse those directories one at a time, which is why it
//  looked empty: a file copied once and never modified appears in no backup
//  dir at all, and a day with three changed files showed three files.
//
//  Reconstruction rule, per path P and instant T:
//
//    1. Let V = the versioned entry from the EARLIEST run strictly after T
//       that displaced P. If V exists, V IS the content at T — it was live at
//       the destination right up until that run replaced or deleted it.
//
//    2. Otherwise nothing displaced P after T, so the LIVE destination copy L
//       is still the content at T — provided P existed at T at all:
//         - L.modTime <= T  → P existed and is unchanged since. Content is L.
//         - L.modTime  > T  → L was written after T and nothing captured a
//                             prior version, so P did not exist at T. Omit it.
//
//    3. If neither V nor L exists, P was deleted at some point and its version
//       has been pruned, or the run that would have recorded it had only
//       partial coverage. Report it as known-but-unavailable — never silently
//       omit it, and never claim it was never backed up.
//
//  Step 2's second branch is an INFERENCE, and it is only sound while version
//  history was actually enabled. If the sync ran without a backup dir for part
//  of the window, a modification would have left no trace, so "no version
//  after T" stops proving "unchanged since T". `Confidence` carries that
//  distinction to the UI rather than hiding it.
//
//  Everything here is pure and synchronous over `BackupCatalog`. No network,
//  no rclone, no main actor — so it is exhaustively unit-testable, which for a
//  recovery engine is the point.
//

import Foundation

// MARK: - Results

/// One reconstructed item in a point-in-time view.
public nonisolated struct ResolvedItem: Identifiable, Hashable {
    public var id: String { path }

    /// Destination-tree-relative path.
    public var path: String
    public var name: String
    public var isDirectory: Bool
    public var size: Int64
    /// Modification time of the content that was live at the requested instant.
    public var modTime: Date

    public var origin: Origin
    public var state: State
    public var confidence: Confidence

    /// Fully-qualified rclone fs for the bytes, ready to restore from.
    /// nil when `state` is `.prunedUnavailable` or `.unknown`.
    public var contentFs: String?

    public enum Origin: Hashable {
        /// The live destination tree still holds this exact content.
        case liveDestination(runID: UUID)
        /// A dated backup dir holds it, because a later run displaced it.
        case snapshot(runID: UUID, capturedAt: Date)
        /// We know the path existed but have no bytes for it.
        case none
    }

    public enum State: String, Hashable {
        /// Existed at T, still live and untouched since.
        case unchangedSince
        /// Existed at T, has been modified since — content comes from a snapshot.
        case modifiedSince
        /// Existed at T, has been deleted since — content comes from a snapshot.
        case deletedSince
        /// Existed at T, but the bytes were removed by retention. Recoverable
        /// only from another copy.
        case prunedUnavailable
        /// The catalog cannot decide. Shown, flagged, never silently dropped.
        case unknown
    }

    public enum Confidence: String, Hashable {
        /// A manifest entry directly supports this.
        case authoritative
        /// Derived via the "nothing displaced it, so it's unchanged" rule,
        /// with version history known to be continuously enabled.
        case inferred
        /// Derived, but with a gap in coverage or version history in the
        /// window. The UI must say so.
        case uncertain
    }

    public init(
        path: String, name: String, isDirectory: Bool, size: Int64, modTime: Date,
        origin: Origin, state: State, confidence: Confidence, contentFs: String?
    ) {
        self.path = path; self.name = name; self.isDirectory = isDirectory
        self.size = size; self.modTime = modTime
        self.origin = origin; self.state = state
        self.confidence = confidence; self.contentFs = contentFs
    }
}

/// One entry seen at the DESTINATION ITSELF just now, as opposed to recorded in
/// the catalog. `path` is relative to the destination tree root, exactly like
/// a catalog path.
public nonisolated struct LiveDestinationEntry: Hashable, Sendable {
    public var path: String
    public var isDirectory: Bool
    public var size: Int64
    public var modTime: Date

    public init(path: String, isDirectory: Bool, size: Int64, modTime: Date) {
        self.path = path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        self.isDirectory = isDirectory
        self.size = size
        self.modTime = modTime
    }
}

/// What a look at the destination found, and whether the look got all the way
/// through. A caller holding an incomplete one must say so.
public nonisolated struct LiveDestinationObservation: Hashable, Sendable {
    public var entries: [LiveDestinationEntry]
    public var complete: Bool

    public init(entries: [LiveDestinationEntry], complete: Bool) {
        self.entries = entries
        self.complete = complete
    }
}

/// One directory level, as of an instant.
public nonisolated struct PointInTimeListing: Hashable {
    public var syncID: UUID
    public var directoryPath: String
    public var asOf: Date
    public var items: [ResolvedItem]
    public var coverage: Coverage

    public enum Coverage: Hashable {
        /// Manifests cover the whole window; the listing is complete.
        case complete
        /// Something is missing — no manifest for part of the window, a run
        /// with `.partial` tree coverage, or version history that was off.
        /// The reason is user-facing copy, shown as a banner above the listing.
        case degraded(reason: String)
        /// Nothing in the catalog for this sync. Caller should fall back to
        /// live listings and offer to build the catalog.
        case noData
    }

    public init(syncID: UUID, directoryPath: String, asOf: Date, items: [ResolvedItem], coverage: Coverage) {
        self.syncID = syncID; self.directoryPath = directoryPath
        self.asOf = asOf; self.items = items; self.coverage = coverage
    }
}

/// What a restore would actually do — computed and shown BEFORE any bytes move.
public nonisolated struct RestorePlan: Hashable {
    public struct Step: Hashable {
        /// Where the bytes are now.
        public var sourceFs: String
        /// Path relative to the restore root the user chose.
        public var relativeDestinationPath: String
        public var size: Int64
        public var modTime: Date

        public init(sourceFs: String, relativeDestinationPath: String, size: Int64, modTime: Date) {
            self.sourceFs = sourceFs
            self.relativeDestinationPath = relativeDestinationPath
            self.size = size
            self.modTime = modTime
        }
    }

    public var asOf: Date
    public var steps: [Step]
    /// Paths that existed at `asOf` but cannot be restored, with the reason.
    /// Surfacing these is mandatory — a restore that silently skips files is
    /// exactly the failure this whole subsystem exists to eliminate.
    public var unavailable: [(path: String, reason: String)]
    public var totalBytes: Int64

    public init(asOf: Date, steps: [Step], unavailable: [(path: String, reason: String)], totalBytes: Int64) {
        self.asOf = asOf; self.steps = steps
        self.unavailable = unavailable; self.totalBytes = totalBytes
    }

    public static func == (lhs: RestorePlan, rhs: RestorePlan) -> Bool {
        lhs.asOf == rhs.asOf && lhs.steps == rhs.steps && lhs.totalBytes == rhs.totalBytes
            && lhs.unavailable.map(\.path) == rhs.unavailable.map(\.path)
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(asOf); hasher.combine(steps); hasher.combine(totalBytes)
    }
}

// MARK: - Resolver

public nonisolated struct PointInTimeResolver {

    private let catalog: BackupCatalog

    public init(catalog: BackupCatalog) {
        self.catalog = catalog
    }

    /// How many descendant paths a directory-existence probe will examine
    /// in each of its two passes before it stops looking.
    ///
    /// Deciding whether a FOLDER existed at T means finding one descendant file
    /// that resolves at T. In the common case that is the first path we try, so
    /// the probe is effectively O(1). The pathological case is a folder that
    /// genuinely did not exist at T and holds a hundred thousand later-created
    /// files: we would walk all of them to prove a negative. The budget caps
    /// that, and a folder that exhausts it is SHOWN, openable and flagged
    /// `.uncertain` — never omit a path we know about (rule 3).
    public static let directoryProbeBudget = 256

    /// The instants worth offering in a timeline scrubber: every run boundary
    /// for the sync, newest first. A scrubber that offers arbitrary instants
    /// is lying — the state only changes at run boundaries.
    public func timelinePoints(syncID: UUID) -> [Date] {
        var seen = Set<Date>()
        var out: [Date] = []
        for run in catalog.runs(syncID: syncID) where !seen.contains(run.finishedAt) {
            seen.insert(run.finishedAt)
            out.append(run.finishedAt)
        }
        return out
    }

    // MARK: - What the catalog never recorded
    //
    // The catalog's picture of a destination is a listing taken after a run,
    // and on a big destination that listing is cut short — by the entry cap or
    // the time budget — on every run. A file past the cut that never changes
    // is never displaced into a version store either, so it gets NO row of any
    // kind. It is sitting in the backup, intact, and the catalog has never
    // heard of it: Time Portal cannot show it and a folder restore silently
    // leaves it out.
    //
    // The only thing that knows about such a file is the destination. So when
    // the catalog's picture is known to be incomplete, the caller looks at the
    // destination and hands the result in as `live`; the functions below fold
    // it in. Rule 2 applies to it unchanged — a live file last written at or
    // before T, with nothing recorded as displacing it, IS the content at T —
    // with `.uncertain` confidence, because no manifest attests to it.

    /// True when this sync's newest picture of its destination is not a
    /// complete one, i.e. when there may be files the catalog has no row for
    /// and a look at the destination is worth its cost.
    public func needsLiveObservation(syncID: UUID) -> Bool {
        let runs = catalog.runs(syncID: syncID)
        guard !runs.isEmpty else { return false }
        return runs.first { $0.treeCoverage != .none }?.treeCoverage != .full
    }

    /// The item for a live entry the catalog cannot place, or nil when the
    /// entry was written after `asOf` (it did not exist at T, as far as
    /// anything can tell — the same answer rule 2 gives a catalogued file).
    private func liveItem(_ entry: LiveDestinationEntry, asOf: Date, window: Window) -> ResolvedItem? {
        guard let newest = window.runs.first else { return nil }
        if entry.isDirectory {
            // Shown without proof it existed at T: proving it means walking
            // the subtree, and opening the folder applies this same rule to
            // what is inside. Hiding it would hide everything under it.
            return ResolvedItem(
                path: entry.path, name: Self.lastComponent(of: entry.path), isDirectory: true,
                size: 0, modTime: entry.modTime == .distantPast ? asOf : entry.modTime,
                origin: .none, state: .unchangedSince, confidence: .uncertain, contentFs: nil)
        }
        guard entry.modTime <= asOf else { return nil }
        return ResolvedItem(
            path: entry.path, name: Self.lastComponent(of: entry.path), isDirectory: false,
            size: entry.size, modTime: entry.modTime,
            origin: .liveDestination(runID: newest.runID),
            state: .unchangedSince, confidence: .uncertain,
            contentFs: BackupFs.appending(newest.destinationFs, entry.path))
    }

    /// Resolve one path at one instant. Returns nil only when the path did not
    /// exist at `asOf` (as opposed to existing-but-unrecoverable, which comes
    /// back as `.prunedUnavailable`).
    public func resolve(syncID: UUID, path: String, asOf: Date) -> ResolvedItem? {
        resolve(syncID: syncID, path: path, asOf: asOf, window: Window(catalog: catalog, syncID: syncID, asOf: asOf))
    }

    /// One directory level as of an instant. `directoryPath` is
    /// destination-relative; "" is the tree root.
    ///
    /// Must include items that no longer exist live (deleted since `asOf`) —
    /// that is the single most common thing a user opens Time Portal to find.
    /// This is why the level is built from `knownChildren` (the UNION of the
    /// level across every run) and not from the newest run's live tree: a file
    /// deleted last Tuesday appears in no live tree at all, only in the
    /// snapshot that caught it on its way out.
    ///
    /// - Parameter live: the destination's own listing of this ONE level, when
    ///   the caller took one (see `needsLiveObservation`). Entries the catalog
    ///   has no row for are added; a path the catalog knows about but cannot
    ///   produce is recovered from the live copy when one is there.
    public func listing(syncID: UUID, directoryPath: String, asOf: Date,
                        live: [LiveDestinationEntry]? = nil) -> PointInTimeListing {
        let window = Window(catalog: catalog, syncID: syncID, asOf: asOf)
        guard !window.runs.isEmpty else {
            // No manifests at all. NOT an empty backup — an unbuilt catalog.
            // Reporting `.complete` with zero items here is precisely the lie
            // that made users believe their backups were empty.
            return PointInTimeListing(syncID: syncID, directoryPath: directoryPath,
                                      asOf: asOf, items: [], coverage: .noData)
        }

        var items: [ResolvedItem] = []
        for child in catalog.knownChildren(syncID: syncID, directoryPath: directoryPath) {
            if child.isDirectory {
                if let item = resolveDirectory(syncID: syncID, path: child.path, asOf: asOf, window: window) {
                    items.append(item)
                }
            } else if let item = resolve(syncID: syncID, path: child.path, asOf: asOf, window: window) {
                items.append(item)
            }
        }

        if let live {
            let level = directoryPath.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            let known = Set(catalog.knownChildren(syncID: syncID, directoryPath: directoryPath).map(\.path))
            for entry in live
            where BackupCatalog.parentPath(of: entry.path) == level && !BackupControlFiles.isOurs(entry.path) {
                if !known.contains(entry.path) {
                    // No row of any kind: the listing never reached it and
                    // nothing ever displaced it.
                    if let item = liveItem(entry, asOf: asOf, window: window) { items.append(item) }
                } else if !entry.isDirectory,
                          let index = items.firstIndex(where: { $0.path == entry.path && !$0.isDirectory }),
                          items[index].state == .unknown,
                          let item = liveItem(entry, asOf: asOf, window: window) {
                    // Known about, no content location recorded — and there it
                    // is at the destination.
                    items[index] = item
                }
            }
        }

        items.sort { lhs, rhs in
            if lhs.isDirectory != rhs.isDirectory { return lhs.isDirectory }
            return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
        }

        return PointInTimeListing(syncID: syncID, directoryPath: directoryPath,
                                  asOf: asOf, items: items, coverage: window.coverage)
    }

    /// Every version of one path the catalog knows, newest first, annotated for
    /// the file-history UI.
    ///
    /// Note the asymmetry with `listing`: history shows every version AS
    /// RECORDED, including versions the reconstruction rule would never pick
    /// for any single instant. That is the point of a history view.
    public func history(syncID: UUID, path: String) -> [ResolvedItem] {
        catalog.versions(syncID: syncID, path: path).map { version in
            let available = version.presence == .present
            let state: ResolvedItem.State
            switch (version.kind, available) {
            case (_, false): state = .prunedUnavailable
            case (.live, true): state = .unchangedSince
            case (.versioned, true): state = .modifiedSince
            }
            let origin: ResolvedItem.Origin = available
                ? (version.kind == .live
                    ? .liveDestination(runID: version.runID)
                    : .snapshot(runID: version.runID, capturedAt: version.capturedAt))
                : .none
            return ResolvedItem(
                path: version.path,
                name: Self.lastComponent(of: version.path),
                isDirectory: false,
                size: version.size,
                modTime: version.modTime,
                origin: origin,
                state: state,
                confidence: .authoritative,
                contentFs: available ? version.contentFs : nil
            )
        }
    }

    /// Build the full restore plan for a path (file or directory) as of an
    /// instant. `recursive` walks the whole subtree.
    ///
    /// Never throws and never partially fails: unrecoverable paths land in
    /// `unavailable` so the caller can show the user exactly what they will and
    /// won't get back before anything is written.
    ///
    /// - Parameter live: the destination's own listing of everything at and
    ///   under `path`, when the caller took one. Without it a folder restore
    ///   can only plan the files the catalog has rows for, which on a
    ///   destination whose listing is cut short leaves real files out with no
    ///   word said. An incomplete observation is reported in `unavailable`.
    public func restorePlan(syncID: UUID, path: String, asOf: Date, recursive: Bool,
                            live: LiveDestinationObservation? = nil) -> RestorePlan {
        let window = Window(catalog: catalog, syncID: syncID, asOf: asOf)
        var liveFiles: [String: LiveDestinationEntry] = [:]
        for entry in live?.entries ?? [] where !entry.isDirectory && !BackupControlFiles.isOurs(entry.path) {
            liveFiles[entry.path] = entry
        }
        /// Every path the catalog had an opinion about, so the live pass below
        /// adds only what the catalog never heard of.
        var considered = Set<String>()
        var steps: [RestorePlan.Step] = []
        var unavailable: [(path: String, reason: String)] = []
        var totalBytes: Int64 = 0

        let root = path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))

        func relative(_ absolute: String) -> String {
            guard !root.isEmpty else { return absolute }
            if absolute == root { return Self.lastComponent(of: absolute) }
            guard absolute.hasPrefix(root + "/") else { return absolute }
            return String(absolute.dropFirst(root.count + 1))
        }

        func take(_ resolved: ResolvedItem) {
            considered.insert(resolved.path)
            var item = resolved
            // Known about but not producible from the catalog — and present at
            // the destination. The live copy is the content.
            if item.state == .unknown, let entry = liveFiles[item.path],
               let fromLive = liveItem(entry, asOf: asOf, window: window) {
                item = fromLive
            }
            switch item.state {
            case .prunedUnavailable:
                unavailable.append((item.path,
                                    "The saved version was removed by version-history retention."))
            case .unknown:
                unavailable.append((item.path,
                                    "Enter Space knows this existed but has no record of its contents."))
            case .unchangedSince, .modifiedSince, .deletedSince:
                guard let contentFs = item.contentFs else {
                    unavailable.append((item.path, "No content location recorded."))
                    return
                }
                steps.append(RestorePlan.Step(sourceFs: contentFs,
                                              relativeDestinationPath: relative(item.path),
                                              size: item.size,
                                              modTime: item.modTime))
                totalBytes += max(0, item.size)
            }
        }

        // A file target resolves directly; a directory target (or a path the
        // catalog only knows as a folder) fans out.
        if let item = resolve(syncID: syncID, path: root, asOf: asOf, window: window) {
            take(item)
        }

        let isDirectoryTarget = root.isEmpty
            || catalog.knownChildren(syncID: syncID, directoryPath: root).isEmpty == false
        if isDirectoryTarget {
            var queue: [String] = [root]
            var guardSeen = Set<String>()
            while let directory = queue.popLast() {
                guard guardSeen.insert(directory).inserted else { continue }
                for child in catalog.knownChildren(syncID: syncID, directoryPath: directory) {
                    if child.isDirectory {
                        if recursive { queue.append(child.path) }
                        continue
                    }
                    if let item = resolve(syncID: syncID, path: child.path, asOf: asOf, window: window) {
                        take(item)
                    }
                }
                if !recursive { break }
            }
        }

        // Files at the destination the catalog has no row for at all.
        if let live {
            for path in liveFiles.keys.sorted() where !considered.contains(path) {
                let inScope: Bool
                if root.isEmpty {
                    inScope = recursive || !path.contains("/")
                } else if path == root {
                    inScope = true
                } else if path.hasPrefix(root + "/") {
                    inScope = recursive || BackupCatalog.parentPath(of: path) == root
                } else {
                    inScope = false
                }
                guard inScope, catalog.versions(syncID: syncID, path: path).isEmpty,
                      let entry = liveFiles[path],
                      let item = liveItem(entry, asOf: asOf, window: window) else { continue }
                take(item)
            }
            if !live.complete {
                unavailable.append((root, "The destination could not be listed all the way through, so "
                                    + "files Enter Space has no record of may be missing from this plan."))
            }
        }

        return RestorePlan(asOf: asOf, steps: steps, unavailable: unavailable, totalBytes: totalBytes)
    }

    // MARK: - Core rule

    private func resolve(syncID: UUID, path: String, asOf: Date, window: Window) -> ResolvedItem? {
        let name = Self.lastComponent(of: path)

        // RULE 1 — something displaced this path after T, so THAT is the
        // content that was sitting there at T.
        if let displaced = catalog.earliestVersionAfter(
            syncID: syncID, path: path, date: Self.displacementCutoff(asOf)) {
            // …unless those bytes were written after T. The first thing
            // displaced after T did not exist at T, so either the path did not
            // either, or the content it held then was changed uncaptured.
            if Self.isWritten(displaced.modTime, after: asOf) {
                return uncapturedItem(
                    path: path, asOf: asOf, window: window,
                    versions: catalog.versions(syncID: syncID, path: path))
            }
            guard displaced.presence == .present else {
                // RULE 3, the honest branch: we know exactly what was here and
                // that it is gone. Say so; do not omit and do not pretend the
                // live copy is a substitute — it is different content.
                return ResolvedItem(
                    path: path, name: name, isDirectory: false,
                    size: displaced.size, modTime: displaced.modTime,
                    origin: .none, state: .prunedUnavailable,
                    confidence: .authoritative, contentFs: nil)
            }

            // Modified vs deleted: if any run AFTER the displacing run still
            // saw the path in the live tree, the displacement was a
            // replacement; if none did, the displacement was the deletion.
            let seenLiveAfter = catalog.versions(syncID: syncID, path: path).contains {
                $0.kind == .live && $0.capturedAt >= displaced.capturedAt
            }
            // "No run saw it afterwards" only proves a DELETION when a run
            // that listed the whole destination is among the ones that did not
            // see it. A listing that was cut short — the entry cap, the time
            // budget, a tree carried across a run that moved files — says
            // nothing about a path it never reached, and on a destination big
            // enough to be cut short on every run that is most paths.
            //
            // Reading that silence as a deletion is what labelled a live
            // Music library "Deleted": its database files are rewritten daily,
            // so every run displaced a version, and the folder sat past the
            // point where the listing stopped, so no run ever sighted the
            // replacement. The displaced bytes are the right answer for T
            // either way; only the claim about what happened since changes.
            //
            // The displacing run counts as itself, by ID. A run summary's
            // `finishedAt` is read back from an ISO 8601 payload and has lost
            // its fraction of a second, while `capturedAt` keeps it, so the
            // run that displaced the file compares as a hair EARLIER than its
            // own displacement and a time-only test never credits it.
            let provenGone = !seenLiveAfter && window.runs.contains {
                $0.treeCoverage == .full
                    && ($0.runID == displaced.runID || $0.finishedAt >= displaced.capturedAt)
            }
            // Whether these are the bytes of T depends only on the runs in
            // between: one that lost a version could have displaced an older
            // one first. What a later listing did or did not reach says
            // nothing about it.
            let contentIsSound = !window.startsAfterAsOf && !window.unrecordedRuns.contains {
                $0.runID != displaced.runID && $0.finishedAt > asOf && $0.finishedAt < displaced.capturedAt
            }
            return ResolvedItem(
                path: path, name: name, isDirectory: false,
                size: displaced.size, modTime: displaced.modTime,
                origin: .snapshot(runID: displaced.runID, capturedAt: displaced.capturedAt),
                state: provenGone ? .deletedSince : .modifiedSince,
                confidence: !contentIsSound ? .uncertain
                    : (seenLiveAfter || provenGone) ? .authoritative : .inferred,
                contentFs: displaced.contentFs)
        }

        // RULE 2 — nothing displaced it, so the live copy is still the content
        // at T, provided it existed at T at all.
        //
        // "The live copy" means the CURRENT destination tree, not merely any
        // past live sighting: a file that was in the tree on day 3 and gone by
        // day 5 is not live now, and treating the stale day-3 row as the live
        // copy would resurrect deleted files into every later instant.
        let allVersions = catalog.versions(syncID: syncID, path: path)
        let newestLiveSighting = allVersions.first { $0.kind == .live }

        // A sighting is stale only once a run that listed the WHOLE
        // destination has finished after it without seeing the path. A newer
        // run whose listing was cut short proves nothing about a path it did
        // not reach, so the last sighting stands — flagged `.uncertain`,
        // because it is no longer backed by the newest look at the tree.
        //
        // Comparing against the newest run of ANY coverage is what turned a
        // file that had been sitting untouched at the destination for months
        // into "Can't be recovered": one truncated listing later, its only
        // sighting was "older than the newest run" and it fell through to
        // rule 3 with no content location at all.
        let contradicted = newestLiveSighting.map { live in
            window.newestFullRun.map { live.capturedAt < $0.finishedAt } ?? false
        } ?? false

        if let live = newestLiveSighting, !contradicted {
            // Replacing or deleting the file since it was last sighted would
            // have saved a version. A run that could lose one, or a version
            // saved after the sighting, leaves that open.
            let unrecordedSinceSighting = window.unrecordedRuns.contains {
                $0.finishedAt > live.capturedAt
                    || ($0.runID == live.runID && !window.fullRunIDs.contains(live.runID))
            }
            let displacedSinceSighting = allVersions.contains {
                $0.kind == .versioned && $0.capturedAt > live.capturedAt
            }
            guard !Self.isWritten(live.modTime, after: asOf) else {
                // Written after T with no prior version captured. With nothing
                // showing the path was there before, it did not exist at T and
                // showing it would invent a file the user never had.
                return uncapturedItem(path: path, asOf: asOf, window: window, versions: allVersions)
            }
            // A run that moved files carries the previous tree forward, so a
            // carried row can still describe the very bytes a run displaced.
            // They are no longer at the live path, and nothing says whether
            // the file was replaced or deleted.
            if !window.fullRunIDs.contains(live.runID),
               let newestDisplaced = allVersions.first(where: { $0.kind == .versioned }),
               Self.isSameContent(newestDisplaced, live) {
                return ResolvedItem(
                    path: path, name: name, isDirectory: false,
                    size: live.size, modTime: live.modTime,
                    origin: .none, state: .unknown,
                    confidence: .uncertain, contentFs: nil)
            }
            guard live.presence == .present else {
                return ResolvedItem(
                    path: path, name: name, isDirectory: false,
                    size: live.size, modTime: live.modTime,
                    origin: .none, state: .prunedUnavailable,
                    confidence: .authoritative, contentFs: nil)
            }
            return ResolvedItem(
                path: path, name: name, isDirectory: false,
                size: live.size, modTime: live.modTime,
                origin: .liveDestination(runID: live.runID),
                state: .unchangedSince,
                confidence: (window.inferenceIsSound && !unrecordedSinceSighting && !displacedSinceSighting)
                    ? .inferred : .uncertain,
                contentFs: live.contentFs)
        }

        // RULE 3 — the path left the live tree, but no snapshot after T holds
        // it. Either it was already gone by T (omit — it genuinely did not
        // exist at the requested instant), or it disappeared after T without
        // version history catching it (report `.unknown`; never claim it was
        // never backed up).
        if let live = newestLiveSighting {
            // Provably absent at T: some run that listed the WHOLE tree ran
            // between the last sighting and T, and did not see it. A partial
            // listing in that gap is not such a run.
            let observedGoneByAsOf = window.runs.contains {
                $0.treeCoverage == .full && $0.finishedAt <= asOf && $0.finishedAt > live.capturedAt
            }
            if observedGoneByAsOf { return nil }
            if live.modTime > asOf { return nil }
            return ResolvedItem(
                path: path, name: name, isDirectory: false,
                size: live.size, modTime: live.modTime,
                origin: .none, state: .unknown,
                confidence: .uncertain, contentFs: nil)
        }

        // Only ever seen as a displaced version, never in a live listing — the
        // destination has never been fully enumerated. We cannot say what was
        // here at T, only that something was.
        if let anyVersion = allVersions.first {
            return ResolvedItem(
                path: path, name: name, isDirectory: false,
                size: anyVersion.size, modTime: anyVersion.modTime,
                origin: .none, state: .unknown,
                confidence: .uncertain, contentFs: nil)
        }

        // Genuinely unknown path — not in the catalog at all.
        return nil
    }

    // MARK: Version graph helpers

    /// The first instant at which a displacement counts as "after T".
    ///
    /// T is a run boundary read from a run summary, which is stored to the
    /// whole second; entry rows keep the fraction. Comparing them directly made
    /// every run look later than itself, so picking a run on the timeline gave
    /// the state from BEFORE it.
    private static func displacementCutoff(_ asOf: Date) -> Date {
        Date(timeIntervalSince1970: asOf.timeIntervalSince1970.rounded(.down) + 0.999_999)
    }

    private static func isWritten(_ modTime: Date, after asOf: Date) -> Bool {
        modTime > displacementCutoff(asOf)
    }

    private static func isSameContent(_ a: CatalogVersion, _ b: CatalogVersion) -> Bool {
        a.size == b.size && abs(a.modTime.timeIntervalSince(b.modTime)) < 1
    }

    /// For a path whose only bytes on hand are newer than T. nil when nothing
    /// shows it existed at T. `.unknown` when it was sighted before T and
    /// nothing shows it left, so it changed without a version being captured.
    private func uncapturedItem(path: String, asOf: Date, window: Window,
                                versions: [CatalogVersion]) -> ResolvedItem? {
        let cutoff = Self.displacementCutoff(asOf)
        guard let seen = versions.first(where: {
            $0.kind == .live && $0.capturedAt <= cutoff && !Self.isWritten($0.modTime, after: asOf)
        }) else { return nil }
        let displacedSince = versions.contains {
            $0.kind == .versioned && $0.capturedAt <= cutoff
                && ($0.capturedAt > seen.capturedAt
                    || (!window.fullRunIDs.contains(seen.runID) && Self.isSameContent($0, seen)))
        }
        let missingSince = window.runs.contains {
            $0.treeCoverage == .full && $0.finishedAt <= asOf && $0.finishedAt > seen.capturedAt
        }
        guard !displacedSince, !missingSince else { return nil }
        return ResolvedItem(
            path: path, name: Self.lastComponent(of: path), isDirectory: false,
            size: seen.size, modTime: seen.modTime,
            origin: .none, state: .unknown, confidence: .uncertain, contentFs: nil)
    }

    /// Does a directory exist at `asOf`, and in what state? Answered by probing
    /// descendants: a folder existed at T iff at least one file under it did.
    ///
    /// The probe short-circuits the moment it finds a descendant that is still
    /// live (`.unchangedSince` / `.modifiedSince`), which is the overwhelmingly
    /// common case and makes this effectively O(1). It only walks the whole
    /// subtree when every descendant it has seen so far was deleted, pruned, or
    /// created after T — i.e. exactly when the answer is interesting.
    /// See `directoryProbeBudget` for the cap.
    private func resolveDirectory(syncID: UUID, path: String, asOf: Date, window: Window) -> ResolvedItem? {
        var examined = Set<String>()
        var newestModTime = Date.distantPast
        var sawDeleted = false
        var sawKnownButUnavailable = false
        var exhaustedBudget = false

        func directoryItem(state: ResolvedItem.State, confidence: ResolvedItem.Confidence) -> ResolvedItem {
            ResolvedItem(
                path: path, name: Self.lastComponent(of: path), isDirectory: true,
                size: 0, modTime: newestModTime == .distantPast ? asOf : newestModTime,
                origin: .none, state: state, confidence: confidence, contentFs: nil)
        }

        /// Breadth first, so one deep dead subtree cannot use up the budget
        /// before its siblings are looked at. Returns the answer as soon as a
        /// surviving file settles it.
        func probe(budget: Int, files: (String, [CatalogChild]) -> [String]) -> ResolvedItem? {
            var queue = [path]
            var next = 0
            var visited = Set<String>()
            var spent = 0
            while next < queue.count {
                let directory = queue[next]
                next += 1
                guard visited.insert(directory).inserted else { continue }
                let children = catalog.knownChildren(syncID: syncID, directoryPath: directory)
                queue.append(contentsOf: children.filter(\.isDirectory).map(\.path))
                for file in files(directory, children) where !examined.contains(file) {
                    guard spent < budget else {
                        exhaustedBudget = true
                        return nil
                    }
                    spent += 1
                    examined.insert(file)
                    guard let item = resolve(syncID: syncID, path: file, asOf: asOf, window: window) else { continue }
                    newestModTime = max(newestModTime, item.modTime)
                    switch item.state {
                    case .unchangedSince, .modifiedSince:
                        // A descendant still exists at the destination, so the
                        // folder does too. Nothing later can change this.
                        return directoryItem(
                            state: .unchangedSince,
                            confidence: item.confidence == .uncertain ? .uncertain : .inferred)
                    case .deletedSince:
                        sawDeleted = true
                    case .prunedUnavailable, .unknown:
                        // A descendant we know existed but cannot produce still
                        // proves the FOLDER existed at T.
                        sawKnownButUnavailable = true
                    }
                }
            }
            return nil
        }

        // First the files in the newest recorded tree: the likeliest survivors.
        // The known-children list also holds everything that EVER lived here,
        // and in a busy folder that is mostly long-dead files.
        if let treeRunID = window.treeRunID,
           let found = probe(budget: Self.directoryProbeBudget, files: { directory, _ in
               catalog.children(runID: treeRunID, kind: .live, directoryPath: directory).map(\.path)
           }) {
            return found
        }
        // Then everything else the catalog knows, for deleted folders.
        exhaustedBudget = false
        if let found = probe(budget: Self.directoryProbeBudget, files: { _, children in
            children.filter { !$0.isDirectory }.map(\.path)
        }) {
            return found
        }

        if exhaustedBudget {
            // Stopped before checking everything. That says nothing about
            // whether the bytes can be had, nor that the folder was deleted:
            // show it as openable and recoverable, flagged. The restore plan
            // walks the whole subtree and settles it file by file.
            return directoryItem(state: .unchangedSince, confidence: .uncertain)
        }
        if sawDeleted {
            // Everything under it is gone from the live tree: the folder itself
            // was deleted after T. This is the case Time Portal exists for.
            return directoryItem(state: .deletedSince, confidence: .authoritative)
        }
        if sawKnownButUnavailable {
            return directoryItem(state: .prunedUnavailable, confidence: .authoritative)
        }
        // Every descendant was created after T → the folder did not exist at T.
        return nil
    }

    static func lastComponent(of path: String) -> String {
        guard let slash = path.lastIndex(of: "/") else { return path }
        return String(path[path.index(after: slash)...])
    }

    // MARK: - Window

    /// Everything about the runs that overlap `(asOf, now]`, computed once per
    /// listing instead of once per path — a home directory level can hold
    /// thousands of children and `runs()` decrypts a row per run.
    private struct Window {
        let runs: [BackupRunSummary]
        /// The newest run that listed the ENTIRE destination. The only kind of
        /// run whose silence about a path is evidence the path is gone; nil
        /// when no run of this sync ever got through a whole listing, in which
        /// case nothing has ever contradicted any sighting.
        let newestFullRun: BackupRunSummary?
        /// Runs whose live rows came with a whole listing.
        let fullRunIDs: Set<UUID>
        /// The newest run that has live rows to browse.
        let treeRunID: UUID?
        /// True when the "nothing displaced it, so it is unchanged" inference
        /// is sound: every run since `asOf` recorded whatever it displaced,
        /// and the catalog actually reaches back to `asOf` in the first place.
        let inferenceIsSound: Bool
        /// Runs that may have displaced something without recording it.
        let unrecordedRuns: [BackupRunSummary]
        let startsAfterAsOf: Bool
        let coverage: PointInTimeListing.Coverage

        init(catalog: BackupCatalog, syncID: UUID, asOf: Date) {
            let all = catalog.runs(syncID: syncID)
            self.runs = all
            self.newestFullRun = all.first { $0.treeCoverage == .full }
            self.fullRunIDs = Set(all.filter { $0.treeCoverage == .full }.map(\.runID))
            self.treeRunID = catalog.latestRunCarryingLiveTree(syncID: syncID)?.runID
            guard let oldest = all.last else {
                self.inferenceIsSound = false
                self.unrecordedRuns = []
                self.startsAfterAsOf = false
                self.coverage = .noData
                return
            }

            // Runs that could have displaced content between `asOf` and now.
            let inWindow = all.filter { $0.finishedAt > asOf }

            let historyOff = inWindow.contains { $0.backupDirFs == nil }
            let lostVersions = inWindow.contains { $0.mayHaveUnrecordedVersions }
            let startsAfterAsOf = oldest.startedAt > asOf
            // A file that sat unchanged since T is in any whole listing taken
            // from T on, so one such listing means the view is not short.
            let listedSinceAsOf = all.contains { $0.treeCoverage == .full && $0.finishedAt >= asOf }

            self.unrecordedRuns = all.filter(\.mayHaveUnrecordedVersions)
            self.startsAfterAsOf = startsAfterAsOf
            self.inferenceIsSound = !lostVersions && !startsAfterAsOf

            if startsAfterAsOf {
                self.coverage = .degraded(reason:
                    "Backup history for this sync only goes back to \(Self.format(oldest.startedAt)). "
                    + "Anything from before then is not catalogued.")
            } else if historyOff {
                self.coverage = .degraded(reason:
                    "Version history was turned off for part of this period, so files changed while it "
                    + "was off cannot be recovered as they were.")
            } else if lostVersions {
                self.coverage = .degraded(reason:
                    "At least one backup in this period could not record all the previous versions it "
                    + "saved, so some files may not be shown as they were.")
            } else if !listedSinceAsOf {
                self.coverage = .degraded(reason:
                    "No backup since this time finished listing the destination, so this view may be "
                    + "missing files.")
            } else {
                self.coverage = .complete
            }
        }

        private static func format(_ date: Date) -> String {
            let formatter = DateFormatter()
            formatter.dateStyle = .medium
            formatter.timeStyle = .short
            return formatter.string(from: date)
        }
    }
}
