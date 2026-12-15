//
//  UnifiedRecoveryIndex.swift
//  Enter Space
//
//  Cross-destination recovery: "I lost this file — where can I get it back
//  from, which copy is freshest, and how far back does each destination go?"
//
//  WHY THIS EXISTS
//  ---------------
//  `PointInTimeResolver` answers the reconstruction question perfectly, but it
//  answers it for ONE sync. Time Portal was therefore opened per sync and per
//  destination: from a sync's context menu, or from the file browser on one
//  remote. That is the wrong shape for the way people actually back up.
//
//  The owner of this app backs his Mac's home folder up to THREE destinations
//  independently — `Stronghold`, `Fortified`, `PCloud Syncs` — plus peer
//  devices. Three separate syncs, three separate `syncID`s, three separate
//  catalogs' worth of runs, all protecting the SAME source tree. Asking "where
//  can I get `~/Documents/Taxes/2024.pdf` back from?" meant opening Time Portal
//  three times, scrubbing each to the same instant, and comparing sizes and
//  dates by hand. Nothing in the app would tell you that Fortified's history
//  only reaches back to June, so a June-1 answer from it was a different KIND of
//  answer than the same question asked of Stronghold — and nothing said so.
//
//  THE KEY STRUCTURAL FACT
//  -----------------------
//  Manifests are per-sync but the resolver is PER-PATH. A cross-destination
//  query is therefore a fan-out over the `syncID`s that share a source, not a
//  rewrite of the reconstruction engine. Everything below is composition:
//
//      source path  ──(prefix match on run.sourceFs)──►  [syncID]
//      syncID + tree-relative path + instant  ──resolver──►  ResolvedItem
//      [ResolvedItem]  ──rank──►  recommendation, with its reasoning exposed
//
//  THE RELATIVE-PATH TRAP
//  ----------------------
//  Two syncs protecting the same file do NOT agree on its tree-relative path.
//  A sync rooted at `/Users/me` records `Documents/Taxes/2024.pdf`; a sync
//  rooted at `/Users/me/Documents` records `Taxes/2024.pdf`. The catalog is
//  keyed on SHA-256 of the tree-relative path, so handing the second sync the
//  first sync's path silently returns "no rows" — indistinguishable from "not
//  backed up", which is exactly the class of lie this whole subsystem exists to
//  remove. Every query below therefore translates the SOURCE path into each
//  destination's own tree-relative path before it touches the catalog, and
//  translates back on the way out.
//
//  BROWSING IS A FILESYSTEM TREE, NOT A LIST OF SILOS
//  --------------------------------------------------
//  `protectedSources()` is the fan-out primitive and stays exactly that. It is
//  NOT the navigation model: presented directly it becomes a picker of sync
//  roots, and the user has to know which sync's root a file falls under before
//  they can go looking for it. `browseRoots(homeDirectory:)` turns the same
//  facts into the tree the user recognises — normally one root, the home folder
//  — with every protected source at or beneath it merged in. `listing` already
//  merges by SOURCE path and already reports syncs rooted below the folder in
//  view, so browsing ABOVE every sync root needs nothing from the resolver: the
//  intermediate directories arrive as partial protectors on the way down.
//
//  HONESTY RULES (same as the resolver's, restated cross-destination)
//  ------------------------------------------------------------------
//    - A destination that does not reach back to the requested instant must SAY
//      so per destination, not be averaged into a single confident answer.
//    - A path that resolves in one destination and not another is reported as
//      "not in that one", never dropped and never silently substituted.
//    - The recommendation is a RANKING with its reasons attached, not an
//      opaque "best copy". If Enter Space picks Stronghold over Fortified the
//      user gets to see that it did so because Fortified is offline, not
//      because Stronghold is somehow blessed.
//
//  Pure and synchronous over `BackupCatalog` + `PointInTimeResolver`. No
//  network, no rclone, no main actor — exhaustively unit-testable, which for a
//  recovery engine is the point.
//
//  `nonisolated` throughout for the same reason as `ResolvedItem` and
//  `TimePortalListingViewState`: the project builds with
//  `SWIFT_DEFAULT_ACTOR_ISOLATION = MainActor`, and the tvOS target compiles
//  `EnterSpaceShared/` in Swift 6 mode where an unannotated type is implicitly
//  main-actor isolated and cannot be touched from nonisolated context.
//
//  NOT reachable from the File Provider extensions — they compile a hand-picked
//  subset of `EnterSpaceShared/` that excludes the catalog entirely, and they
//  have no App Group catalog to consult. That is deliberate; there is no mirror
//  of this file, and there should not be one.
//

import Foundation

// MARK: - Destination description

/// Whether a destination can actually deliver bytes right now.
///
/// `.unknown` is a first-class answer and NOT a soft failure: probing a remote
/// costs a network round-trip, and a recovery screen that blocks on three of
/// them before it will show you anything is a recovery screen you can't use on
/// a bad connection. Only a destination we have positively determined to be
/// absent (an external drive that is not mounted) is `.unreachable`.
public nonisolated enum DestinationReachability: String, Hashable {
    case reachable
    case unreachable
    case unknown

    var note: String? {
        switch self {
        case .reachable: return nil
        case .unreachable: return "not currently available"
        case .unknown: return nil
        }
    }
}

/// How far back one destination's history ACTUALLY reaches, and where it is
/// thin.
///
/// The whole reason this is a struct and not a single `Date` is the
/// "per-destination coverage stated honestly" requirement: three destinations
/// protecting one folder will have three different start dates, three different
/// version-history stories, and possibly a run that never finished listing.
/// Presenting them under one uniform depth is a lie that only shows up at the
/// moment someone needs the data.
public nonisolated struct RecoveryDestinationCoverage: Hashable {

    /// Number of runs the catalog holds for this destination.
    public var runCount: Int
    /// Start of the OLDEST run. Anything before this instant is not catalogued
    /// here, no matter what the destination physically still holds.
    public var earliestRunAt: Date?
    /// Finish of the newest run — how current this destination is.
    public var latestRunAt: Date?
    /// At least one run had a backup dir, so previous versions exist at all.
    public var versionHistoryEverEnabled: Bool
    /// At least one run had NO backup dir: a file changed during that run left
    /// no recoverable previous version.
    public var hasVersionHistoryGap: Bool
    /// At least one run did not finish listing the destination, so absence in
    /// this destination proves nothing.
    public var hasPartialTreeRun: Bool

    public init(
        runCount: Int,
        earliestRunAt: Date?,
        latestRunAt: Date?,
        versionHistoryEverEnabled: Bool,
        hasVersionHistoryGap: Bool,
        hasPartialTreeRun: Bool
    ) {
        self.runCount = runCount
        self.earliestRunAt = earliestRunAt
        self.latestRunAt = latestRunAt
        self.versionHistoryEverEnabled = versionHistoryEverEnabled
        self.hasVersionHistoryGap = hasVersionHistoryGap
        self.hasPartialTreeRun = hasPartialTreeRun
    }

    public static let none = RecoveryDestinationCoverage(
        runCount: 0, earliestRunAt: nil, latestRunAt: nil,
        versionHistoryEverEnabled: false, hasVersionHistoryGap: false,
        hasPartialTreeRun: false)

    /// Does this destination's catalogued history include `instant`?
    public func reaches(back instant: Date) -> Bool {
        guard let earliestRunAt else { return false }
        return earliestRunAt <= instant
    }

    /// One sentence, dates and counts only. Never "healthy", never "complete
    /// coverage" — those are the sentences that made the old screens untrusted.
    public var summary: String {
        guard let earliestRunAt, let latestRunAt, runCount > 0 else {
            return "No backup runs recorded, so nothing can be reconstructed from here."
        }
        var line = "History from \(Self.format(earliestRunAt)) to \(Self.format(latestRunAt))"
        line += " (\(runCount) run\(runCount == 1 ? "" : "s"))."
        if !versionHistoryEverEnabled {
            line += " Version history was never switched on, so only the current copy exists."
        } else if hasVersionHistoryGap {
            line += " Version history was off for part of that period."
        }
        if hasPartialTreeRun {
            line += " At least one run did not finish listing this destination."
        }
        return line
    }

    /// Coverage warning for a SPECIFIC instant, or nil when there is nothing to
    /// warn about. Separate from `summary` because "goes back to June" is only
    /// interesting when the user is asking about May.
    public func warning(asOf instant: Date) -> String? {
        guard runCount > 0 else {
            return "No backup runs are recorded here."
        }
        if !reaches(back: instant), let earliestRunAt {
            return "Only goes back to \(Self.format(earliestRunAt)) — earlier dates are not catalogued here."
        }
        if hasVersionHistoryGap {
            return "Version history was off for part of this period, so changes made then left no previous version."
        }
        if hasPartialTreeRun {
            return "A run here did not finish listing the destination, so this view may be missing files."
        }
        return nil
    }

    static func format(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .none
        return formatter.string(from: date)
    }
}

/// One destination that protects a source path, with everything needed to
/// translate paths into and out of its own tree.
public nonisolated struct RecoveryDestination: Identifiable, Hashable {

    public var id: UUID { syncID }

    public var syncID: UUID
    /// The sync's name, which is what the user calls this destination
    /// ("Stronghold", "Fortified", "PCloud Syncs").
    public var syncName: String
    /// `BackupFs` string of the SOURCE this destination protects, normalised.
    public var sourceFs: String
    /// `BackupFs` string of the destination tree root.
    public var destinationFs: String
    public var reachability: DestinationReachability
    public var coverage: RecoveryDestinationCoverage

    public init(
        syncID: UUID,
        syncName: String,
        sourceFs: String,
        destinationFs: String,
        reachability: DestinationReachability = .unknown,
        coverage: RecoveryDestinationCoverage = .none
    ) {
        self.syncID = syncID
        self.syncName = syncName
        self.sourceFs = UnifiedRecoveryPath.normalize(sourceFs)
        self.destinationFs = destinationFs
        self.reachability = reachability
        self.coverage = coverage
    }

    /// True when the bytes live on this machine's filesystem rather than a
    /// remote. Used as a late tie-break — a local restore needs no network and
    /// no egress bill.
    public var isLocalDestination: Bool { BackupFs.isLocal(destinationFs) }

    /// Human-readable destination, for the coverage strip.
    public var destinationDisplayName: String {
        let split = BackupFs.split(destinationFs)
        guard let remote = split.remote else { return destinationFs }
        return split.path.isEmpty ? remote : "\(remote):\(split.path)"
    }

    /// This destination's own tree-relative path for a SOURCE path, or nil when
    /// the path is outside what this destination protects. See the
    /// relative-path trap in the file header — this translation is the whole
    /// reason a naive fan-out returns empty results.
    public func treeRelativePath(forSourcePath sourcePath: String) -> String? {
        UnifiedRecoveryPath.relative(of: sourcePath, under: sourceFs)
    }

    /// The inverse: a source path from one of this destination's tree-relative
    /// paths, so items from three different destinations collapse onto one row.
    public func sourcePath(forTreeRelativePath relative: String) -> String {
        UnifiedRecoveryPath.join(sourceFs, relative)
    }
}

// MARK: - One destination's answer for one path

/// What ONE destination holds for one source path at one instant.
///
/// Deliberately carries the resolver's own `state`/`confidence` rather than a
/// simplified "have it / don't". A copy that is `.prunedUnavailable` is not the
/// same as a copy that is absent, and a copy resolved by inference is not the
/// same as one a manifest attests to — flattening those is how a recovery UI
/// starts lying.
public nonisolated struct UnifiedRecoveryCopy: Identifiable, Hashable {

    public var id: UUID { syncID }

    public var syncID: UUID
    public var destinationName: String
    public var destinationFs: String
    public var destinationIsLocal: Bool
    public var reachability: DestinationReachability
    /// Path as THIS destination records it — not the source path.
    public var treeRelativePath: String
    public var isDirectory: Bool
    public var size: Int64
    /// Modification time of the content that was live at the requested instant.
    public var modTime: Date
    public var state: ResolvedItem.State
    public var confidence: ResolvedItem.Confidence
    /// Fully-qualified rclone fs for the bytes. nil means this destination
    /// KNOWS about the path but cannot produce it.
    public var contentFs: String?

    public init(
        syncID: UUID, destinationName: String, destinationFs: String,
        destinationIsLocal: Bool, reachability: DestinationReachability,
        treeRelativePath: String, isDirectory: Bool, size: Int64, modTime: Date,
        state: ResolvedItem.State, confidence: ResolvedItem.Confidence, contentFs: String?
    ) {
        self.syncID = syncID
        self.destinationName = destinationName
        self.destinationFs = destinationFs
        self.destinationIsLocal = destinationIsLocal
        self.reachability = reachability
        self.treeRelativePath = treeRelativePath
        self.isDirectory = isDirectory
        self.size = size
        self.modTime = modTime
        self.state = state
        self.confidence = confidence
        self.contentFs = contentFs
    }

    /// Can this copy actually move bytes? Directories have no `contentFs` of
    /// their own but are restorable as a fan-out, so they count when the
    /// destination knows the folder existed and can produce something.
    public var isRestorable: Bool {
        if isDirectory {
            switch state {
            case .unchangedSince, .modifiedSince, .deletedSince: return true
            case .prunedUnavailable, .unknown: return false
            }
        }
        guard let contentFs, !contentFs.isEmpty else { return false }
        switch state {
        case .unchangedSince, .modifiedSince, .deletedSince: return true
        case .prunedUnavailable, .unknown: return false
        }
    }

    /// Short user-facing state, phrased "…since" because the user picked an
    /// instant and the interesting fact is what happened between then and now.
    public var stateDescription: String {
        switch state {
        case .unchangedSince: return String(localized: "Unchanged")
        case .modifiedSince: return String(localized: "Modified since")
        case .deletedSince: return String(localized: "Deleted since")
        case .prunedUnavailable: return String(localized: "Pruned — bytes gone")
        case .unknown: return String(localized: "Unknown")
        }
    }

    /// Qualifier shown next to the state when the resolver had to infer.
    /// Silence means a manifest attests to it.
    public var confidenceNote: String? {
        switch confidence {
        case .authoritative: return nil
        case .inferred: return "inferred"
        case .uncertain: return "uncertain"
        }
    }
}

// MARK: - Recommendation

/// Which copy to restore from, and WHY — with the reasoning exposed rather than
/// hidden.
///
/// An opaque "recommended" badge is worthless when the stakes are "did I get my
/// tax return back or a different tax return". Every ranking decision below
/// produces a sentence, and the UI is expected to show them.
public nonisolated struct RecoveryRecommendation: Hashable {

    /// Why a specific destination did NOT win.
    public struct Rejection: Hashable {
        public var syncID: UUID
        public var destinationName: String
        public var reason: String

        public init(syncID: UUID, destinationName: String, reason: String) {
            self.syncID = syncID
            self.destinationName = destinationName
            self.reason = reason
        }
    }

    public var syncID: UUID
    public var destinationName: String
    /// Ordered, user-facing sentences supporting the choice.
    public var reasons: [String]
    public var rejections: [Rejection]

    public init(syncID: UUID, destinationName: String, reasons: [String], rejections: [Rejection]) {
        self.syncID = syncID
        self.destinationName = destinationName
        self.reasons = reasons
        self.rejections = rejections
    }
}

// MARK: - Finder display names

/// The one place that decides what a path is CALLED on screen, as opposed to
/// what it IS.
///
/// WHY A DISPLAY LAYER EXISTS AT ALL
/// ---------------------------------
/// The owner's request, verbatim:
///
///     "id like it if it created a virtual alias for the users Documents and
///      Downloads folder and labeled the magical clouddocs path iCloud Drive as
///      an alias at the root too... i know filesystem wise thats not super
///      accurate but it mimics the user experience on a mac in finder"
///
/// He is right, and he pre-empted the objection: this is deliberately NOT
/// filesystem-accurate. Finder does not show anybody
/// `~/Library/Mobile Documents/com~apple~CloudDocs`; it shows "iCloud Drive",
/// and with Desktop & Documents Folders sync switched on it shows Documents and
/// Downloads in the home folder even though the bytes live inside that
/// container. This window's whole job is to look like the user's Mac, so it
/// presents what Finder presents.
///
/// THE HARD RULE THIS TYPE OBEYS
/// -----------------------------
/// DISPLAY ONLY. Nothing here ever touches a `BackupFs` string, a catalog key,
/// a `contentFs`, or anything a `RestorePlan` reads. A prettier label must never
/// change which bytes get written where — the moment a display name leaks into a
/// restore path, a recovery screen starts writing one file over another. Every
/// function below takes a path and returns a STRING TO DRAW; none of them
/// returns anything that is subsequently used to look something up.
public nonisolated enum RecoveryDisplayName {

    /// The iCloud Drive ubiquity container's own directory name. This is an
    /// OS-defined identifier, not an assumption about this user's setup — the
    /// app already spells it in `ICloudDriveBackupTemplate` and the sync wizard
    /// for exactly the same reason.
    public static let iCloudDriveComponent = "com~apple~CloudDocs"

    /// What Finder calls that container.
    public static let iCloudDriveLabel = "iCloud Drive"

    /// Where macOS keeps ubiquity containers, relative to the home folder.
    /// Again an OS location rather than a guess about this Mac; whether the
    /// user's Documents actually live under it is DETECTED against the catalog,
    /// never assumed — see `UnifiedRecoveryIndex.aliasRows`.
    public static let ubiquityContainerRelativePath = "Library/Mobile Documents"

    /// The iCloud Drive container, relative to the home folder.
    public static var iCloudDriveRelativePath: String {
        "\(ubiquityContainerRelativePath)/\(iCloudDriveComponent)"
    }

    /// The home-folder names Finder keeps in its sidebar and shows in the home
    /// folder whether or not the bytes are physically there. Desktop is
    /// deliberately absent: the owner asked for Documents and Downloads, and a
    /// sidebar this window invents entries for is a sidebar that stops matching
    /// the Mac it is imitating.
    public static let homeAliasNames = ["Documents", "Downloads"]

    /// Display label for ONE path component.
    public static func component(_ component: String) -> String {
        component == iCloudDriveComponent ? iCloudDriveLabel : component
    }

    /// Display label for a whole path — every component mapped, separators and
    /// any `remote:` prefix preserved exactly. Used for tooltips and the path
    /// line on the restore sheet, i.e. places that DRAW a path. The value is
    /// never fed back into `BackupFs`, `covers`, or the catalog.
    public static func path(_ path: String) -> String {
        guard path.contains(iCloudDriveComponent) else { return path }
        // `omittingEmptySubsequences: false` keeps the leading empty component
        // of an absolute path, so `/Users/…` does not lose its root slash.
        return path
            .split(separator: "/", omittingEmptySubsequences: false)
            .map { component(String($0)) }
            .joined(separator: "/")
    }
}

// MARK: - One row of a unified listing

/// One path, as every destination sees it.
public nonisolated struct UnifiedRecoveryItem: Identifiable, Hashable {

    public var id: String { sourcePath }

    /// The path in the user's own terms — `/Users/me/Documents/Taxes/2024.pdf`
    /// — not any destination's tree-relative path.
    public var sourcePath: String
    public var name: String
    public var isDirectory: Bool
    /// One entry per destination that HAS this path at the instant, ordered
    /// best-first by the same ranking that produced `recommendation`.
    public var copies: [UnifiedRecoveryCopy]
    /// Destinations that protect this folder but do not hold this path at the
    /// instant. Reported, never dropped: "Fortified doesn't have it" is a
    /// materially different answer from "it isn't backed up".
    public var absentFrom: [RecoveryDestination]
    /// Destinations whose source root is BELOW the browsed folder, so they
    /// protect only part of this subtree. Only ever set on directory rows.
    public var partialProtectors: [RecoveryDestination]
    public var recommendation: RecoveryRecommendation?
    /// True when this row is a Finder-style ALIAS: the same item, shown at a
    /// level it does not physically live at (`~/Documents` presented in the home
    /// folder while the bytes are catalogued inside the iCloud Drive container).
    ///
    /// PURELY A BADGE. `sourcePath`, `copies` and `recommendation` — the three
    /// things a restore reads — are the real item's, untouched, so recovering
    /// from an alias row writes exactly the bytes recovering from the real row
    /// would. The flag exists so the UI can mark the row, and for nothing else.
    public var isAlias: Bool

    public init(
        sourcePath: String, name: String, isDirectory: Bool,
        copies: [UnifiedRecoveryCopy], absentFrom: [RecoveryDestination],
        partialProtectors: [RecoveryDestination] = [],
        recommendation: RecoveryRecommendation?,
        isAlias: Bool = false
    ) {
        self.sourcePath = sourcePath
        self.name = name
        self.isDirectory = isDirectory
        self.copies = copies
        self.absentFrom = absentFrom
        self.partialProtectors = partialProtectors
        self.recommendation = recommendation
        self.isAlias = isAlias
    }

    /// What to DRAW for this row. `name` stays the real last path component,
    /// because it is what the catalog and every comparison use; only this is
    /// allowed near a label. See `RecoveryDisplayName`.
    public var displayName: String { RecoveryDisplayName.component(name) }

    /// The same row, marked as an alias. Deliberately a whole-value copy with
    /// ONE field changed: writing out a fresh `UnifiedRecoveryItem` here would
    /// be the place a future edit quietly rewrote `sourcePath` to the pretty
    /// location and sent a restore to the wrong tree.
    public func aliased() -> UnifiedRecoveryItem {
        var copy = self
        copy.isAlias = true
        return copy
    }

    public var recommendedCopy: UnifiedRecoveryCopy? {
        guard let recommendation else { return nil }
        return copies.first { $0.syncID == recommendation.syncID }
    }

    /// The row exists only because a destination remembers it — it is gone from
    /// every live tree. This is the single most common reason anyone opens this
    /// screen, so it gets its own flag rather than being inferred in the view.
    public var isDeletedEverywhere: Bool {
        !copies.isEmpty && copies.allSatisfy { $0.state == .deletedSince }
    }

    /// Known about but producible by nobody.
    public var isUnrecoverable: Bool {
        !copies.isEmpty && copies.allSatisfy { !$0.isRestorable }
    }

    /// Size to display: the recommended copy's, falling back to the first.
    public var displaySize: Int64 { recommendedCopy?.size ?? copies.first?.size ?? 0 }
    public var displayModTime: Date? { recommendedCopy?.modTime ?? copies.first?.modTime }
}

/// One directory level, across every destination, as of an instant.
public nonisolated struct UnifiedRecoveryListing: Hashable {

    public var sourceDirectory: String
    public var asOf: Date
    public var items: [UnifiedRecoveryItem]
    /// Every destination consulted, in display order.
    public var destinations: [RecoveryDestination]
    /// Per-destination coverage warnings for THIS instant, ready to render as
    /// a strip above the list. Empty means every destination reaches back far
    /// enough and had continuous version history.
    public var warnings: [DestinationWarning]
    /// False when NO destination had catalogued data. The caller must not
    /// render an empty list as though the folder was empty — that is precisely
    /// the lie this subsystem exists to remove.
    public var hasCatalogData: Bool

    public struct DestinationWarning: Hashable, Identifiable {
        public var id: UUID { syncID }
        public var syncID: UUID
        public var destinationName: String
        public var message: String

        public init(syncID: UUID, destinationName: String, message: String) {
            self.syncID = syncID
            self.destinationName = destinationName
            self.message = message
        }
    }

    public init(
        sourceDirectory: String, asOf: Date, items: [UnifiedRecoveryItem],
        destinations: [RecoveryDestination], warnings: [DestinationWarning],
        hasCatalogData: Bool
    ) {
        self.sourceDirectory = sourceDirectory
        self.asOf = asOf
        self.items = items
        self.destinations = destinations
        self.warnings = warnings
        self.hasCatalogData = hasCatalogData
    }

    public static func empty(sourceDirectory: String, asOf: Date) -> UnifiedRecoveryListing {
        UnifiedRecoveryListing(sourceDirectory: sourceDirectory, asOf: asOf, items: [],
                               destinations: [], warnings: [], hasCatalogData: false)
    }

    /// The destinations that could actually ANSWER for this folder — the ones
    /// whose own source tree contains it.
    ///
    /// `destinations` deliberately also carries the syncs rooted BELOW this
    /// folder: they contribute the child row on the way down to their own root
    /// (see `listing`), but they were never queried about this level and cannot
    /// be warned about for it. A UI that divides `warnings.count` by
    /// `destinations.count` would therefore under-report how much of the answer
    /// on screen is missing, which is the one direction this subsystem is not
    /// allowed to be wrong in.
    public var consultedDestinations: [RecoveryDestination] {
        destinations.filter { UnifiedRecoveryPath.covers($0.sourceFs, sourceDirectory) }
    }

    /// True when EVERY destination that could answer for this folder has a
    /// caveat for the chosen instant — i.e. the list on screen is not merely
    /// thinner than it could be, it is genuinely unreliable.
    ///
    /// This is the line between the two presentations the recovery screen owes
    /// the user. "Two of my three destinations can't reach back to May, but the
    /// third can and it's what you're looking at" is a footnote. "Nothing that
    /// protects this folder can speak for this moment" is a warning, and has to
    /// look like one.
    public var isAnswerUnreliable: Bool {
        let consulted = consultedDestinations
        guard !consulted.isEmpty else { return false }
        return warnings.count >= consulted.count
    }
}

/// A source tree that at least one destination protects — the top-level choice
/// in the unified browser ("which of my things am I looking for?").
public nonisolated struct ProtectedSource: Identifiable, Hashable {
    public var id: String { sourceFs }
    public var sourceFs: String
    public var destinations: [RecoveryDestination]

    public init(sourceFs: String, destinations: [RecoveryDestination]) {
        self.sourceFs = sourceFs
        self.destinations = destinations
    }

    public var displayName: String {
        let split = BackupFs.split(sourceFs)
        guard let remote = split.remote else { return sourceFs }
        return split.path.isEmpty ? remote : "\(remote):\(split.path)"
    }

    /// Oldest instant ANY destination can reconstruct, and the newest run
    /// across all of them. The pair is the honest headline: "protected by 3
    /// destinations, back to 14 Feb 2026".
    public var earliestRunAt: Date? { destinations.compactMap(\.coverage.earliestRunAt).min() }
    public var latestRunAt: Date? { destinations.compactMap(\.coverage.latestRunAt).max() }
}

// MARK: - Where browsing starts

/// A place the unified browser can START from — and, crucially, ONE place, not
/// one per sync.
///
/// WHY THIS IS NOT `ProtectedSource`
/// ---------------------------------
/// `protectedSources()` answers "which trees does something protect?", which is
/// a fact about the BACKUPS. Presented directly as the top-level navigation it
/// produced a picker of silos — `/Users/me/Library/Mobile Documents — 3
/// destinations`, `FORTRESS:Docker — 1 destination` — and the user had to know
/// which sync's root a file fell under before they could go looking for it.
/// That is the tool's filing system, not the user's, and the whole point of a
/// recovery screen is that the person using it has already lost track of where
/// things are.
///
/// A browse root is a fact about the MAC instead: the folder tree the user
/// recognises, with every protected source at or beneath it merged into it.
/// Three syncs rooted at `~`, `~/Documents` and `~/Pictures` collapse into one
/// root — the home folder — and the user navigates down through real
/// directories exactly as they would in Finder. `UnifiedRecoveryIndex.listing`
/// already merges by SOURCE path and already surfaces syncs rooted below the
/// folder being browsed, so browsing ABOVE every sync root works without any
/// change to the reconstruction: the intermediate folders come through as
/// partial protectors on the way down.
///
/// More than one root only exists when the protected trees genuinely cannot
/// share one — a remote-rooted source (`FORTRESS:Docker`) has no place under
/// `/Users`, and neither does an external volume. Those stay reachable, but
/// they are not the price of admission for finding a file in your home folder.
public nonisolated struct RecoveryBrowseRoot: Identifiable, Hashable {

    public var id: String { path }

    /// `BackupFs` string of the folder to start browsing at.
    public var path: String
    /// True for the root that IS the user's home folder. Sorted first and
    /// labelled "Home", because that is where a person looks first.
    public var isHome: Bool
    /// Every destination protecting anything at or below this root.
    public var destinations: [RecoveryDestination]

    public init(path: String, isHome: Bool, destinations: [RecoveryDestination]) {
        self.path = UnifiedRecoveryPath.normalize(path)
        self.isHome = isHome
        self.destinations = destinations
    }

    /// What to call it in the breadcrumb's root position.
    ///
    /// Runs through `RecoveryDisplayName` for the same reason every other label
    /// does: a root that IS the iCloud Drive container — which happens whenever
    /// the home folder could not be determined, or the container is protected
    /// from outside the home tree — must read "iCloud Drive", not
    /// `com~apple~CloudDocs`. `path` itself is untouched.
    public var displayName: String {
        if isHome { return "Home" }
        let split = BackupFs.split(path)
        guard let remote = split.remote else {
            let leaf = UnifiedRecoveryPath.lastComponent(of: path)
            return leaf.isEmpty ? RecoveryDisplayName.path(path) : RecoveryDisplayName.component(leaf)
        }
        return split.path.isEmpty ? remote : RecoveryDisplayName.path("\(remote):\(split.path)")
    }

    public var earliestRunAt: Date? { destinations.compactMap(\.coverage.earliestRunAt).min() }
    public var latestRunAt: Date? { destinations.compactMap(\.coverage.latestRunAt).max() }
}

// MARK: - Path arithmetic

/// Prefix matching over `BackupFs` strings, with the boundary handling that a
/// naive `hasPrefix` gets wrong.
///
/// `/Users/alex` must NOT be treated as covering `/Users/alexander` — a
/// bare `hasPrefix` says it does, and the resulting cross-destination listing
/// would show one user's files under another's. Every comparison here is
/// therefore on a component boundary.
public nonisolated enum UnifiedRecoveryPath {

    /// Canonical form: no trailing slash (except a bare `/`), no doubled
    /// separators. Remote roots keep their `remote:` prefix.
    public static func normalize(_ fs: String) -> String {
        var result = Substring(fs)
        while result.hasSuffix("/") && result.count > 1 { result = result.dropLast() }
        return String(result)
    }

    /// The separator that must follow `root` for a path to be inside it. A
    /// remote root of `"b2:"` is the remote's own root, so its boundary is the
    /// colon, not a slash.
    private static func boundary(_ root: String) -> String {
        if root.hasSuffix("/") || root.hasSuffix(":") { return root }
        return root + "/"
    }

    /// Is `path` at or below `root`?
    public static func covers(_ root: String, _ path: String) -> Bool {
        let root = normalize(root), path = normalize(path)
        if root == path { return true }
        return path.hasPrefix(boundary(root))
    }

    /// `path` expressed relative to `root`, or nil when it is outside.
    /// Equal paths give `""`, which is how the resolver spells "tree root".
    public static func relative(of path: String, under root: String) -> String? {
        let root = normalize(root), path = normalize(path)
        if root == path { return "" }
        let edge = boundary(root)
        guard path.hasPrefix(edge) else { return nil }
        return String(path.dropFirst(edge.count))
    }

    /// Join a tree-relative path back onto a root. Delegates to `BackupFs` so
    /// the `remote:` and bare-`/` cases have exactly one implementation.
    public static func join(_ root: String, _ relative: String) -> String {
        BackupFs.appending(normalize(root), relative)
    }

    /// Last path component, matching the resolver's own helper.
    public static func lastComponent(of path: String) -> String {
        guard let slash = path.lastIndex(of: "/") else { return path }
        return String(path[path.index(after: slash)...])
    }

    /// Parent of a source path, or nil at the top of the protected tree.
    /// `stopAt` is the source root — browsing must not walk above it, because
    /// no destination has anything to say up there.
    public static func parent(of path: String, stopAt root: String) -> String? {
        let path = normalize(path), root = normalize(root)
        guard path != root, covers(root, path) else { return nil }
        guard let slash = path.lastIndex(of: "/") else { return root }
        let candidate = String(path[path.startIndex..<slash])
        return candidate.isEmpty ? root : (covers(root, candidate) ? candidate : root)
    }
}

// MARK: - Index

/// The cross-destination query layer.
///
/// Built once per browse session: the constructor scans the catalog for every
/// sync it holds runs for and derives the destination set, because
/// `catalog.runs(syncID:)` decrypts a row per run and doing that per keystroke
/// would make the browser feel like the old network-bound Time Portal.
public nonisolated struct UnifiedRecoveryIndex {

    private let catalog: BackupCatalog
    private let resolver: PointInTimeResolver

    /// Every destination the catalog knows about, source-normalised.
    public let allDestinations: [RecoveryDestination]

    /// - Parameter reachability: called once per destination fs at construction
    ///   so the caller decides how much probing it is willing to pay for.
    ///   Default probes local paths only (a `stat`) and reports remotes as
    ///   `.unknown` — see `DestinationReachability`.
    public init(
        catalog: BackupCatalog,
        reachability: (String) -> DestinationReachability = UnifiedRecoveryIndex.probeReachability(destinationFs:)
    ) {
        self.catalog = catalog
        self.resolver = PointInTimeResolver(catalog: catalog)

        var built: [RecoveryDestination] = []
        for syncID in catalog.knownSyncIDs() {
            let runs = catalog.runs(syncID: syncID)
            guard let newest = runs.first, let oldest = runs.last else { continue }

            // The newest run defines the CURRENT source/destination pair: a
            // sync whose source was re-pointed should be browsed under where it
            // points now, not where it pointed in February.
            let coverage = RecoveryDestinationCoverage(
                runCount: runs.count,
                earliestRunAt: oldest.startedAt,
                latestRunAt: newest.finishedAt,
                versionHistoryEverEnabled: runs.contains { $0.backupDirFs != nil },
                hasVersionHistoryGap: runs.contains { $0.backupDirFs == nil },
                hasPartialTreeRun: runs.contains { $0.treeCoverage != .full }
            )
            built.append(RecoveryDestination(
                syncID: syncID,
                syncName: newest.syncName,
                sourceFs: newest.sourceFs,
                destinationFs: newest.destinationFs,
                reachability: reachability(newest.destinationFs),
                coverage: coverage))
        }
        self.allDestinations = built.sorted {
            $0.syncName.localizedStandardCompare($1.syncName) == .orderedAscending
        }
    }

    /// Local paths are cheap to check and worth checking — an unplugged
    /// external drive is the single most common reason a destination cannot
    /// deliver. Remotes are left `.unknown` rather than blocking the UI on
    /// three network probes.
    public static func probeReachability(destinationFs: String) -> DestinationReachability {
        let split = BackupFs.split(destinationFs)
        guard split.remote == nil else { return .unknown }

        // CACHED, because this runs once per destination EVERY TIME an index is
        // constructed — and an index is constructed for every folder the user
        // opens and every point they scrub to. On a machine with 24 syncs that
        // is 24 probes per navigation; at the 2s ceiling each, a worst case of
        // nearly a minute of `stat` before a single row is drawn. That is the
        // Time Portal spinner people actually sit through, and bounding the
        // individual probe only made it a predictable delay instead of an
        // unpredictable one.
        //
        // Two seconds of staleness is nothing here: the answer is "is this
        // drive plugged in", which does not change between two folder clicks,
        // and a wrong answer only mislabels a badge.
        if let hit = reachabilityCache.value(for: split.path) { return hit }

        // BOUNDED, because "local path" does not mean "answers quickly".
        //
        // `fileExists` is a `stat`, and a `stat` into a wedged network mount
        // does not fail — it blocks, for as long as the mount takes to give up.
        // A Time Machine SMB share whose host has gone away is exactly that,
        // and this probe runs once per destination while the Time Portal is
        // still showing its spinner. One unreachable mount therefore hung the
        // whole recovery browser with no timeout anywhere above it: reported as
        // "the time portal is just an inf spinner it never loads for my mac".
        //
        // Unknown is the honest answer when the filesystem will not say. The UI
        // already renders `.unknown` — it is what every remote destination
        // reports — so a slow mount degrades to the same display as a remote
        // instead of taking the window down with it.
        let box = ReachabilityBox()
        let done = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .userInitiated).async {
            var isDirectory: ObjCBool = false
            let exists = FileManager.default.fileExists(atPath: split.path, isDirectory: &isDirectory)
            box.value = exists && isDirectory.boolValue ? .reachable : .unreachable
            done.signal()
        }
        guard done.wait(timeout: .now() + probeTimeout) == .success else {
            // Cache the timeout too. A path that did not answer in 2s will not
            // answer in 2s the next twenty times either, and re-paying that per
            // navigation is exactly the cost this cache exists to remove.
            reachabilityCache.store(.unknown, for: split.path)
            return .unknown
        }
        let answer = box.value ?? .unknown
        reachabilityCache.store(answer, for: split.path)
        return answer
    }

    /// Small TTL cache for `probeReachability`.
    private final class ReachabilityCache: @unchecked Sendable {
        private let lock = NSLock()
        private var entries: [String: (value: DestinationReachability, at: Date)] = [:]
        private let ttl: TimeInterval = 20

        func value(for path: String) -> DestinationReachability? {
            lock.lock(); defer { lock.unlock() }
            guard let e = entries[path], Date().timeIntervalSince(e.at) < ttl else { return nil }
            return e.value
        }

        func store(_ value: DestinationReachability, for path: String) {
            lock.lock(); defer { lock.unlock() }
            entries[path] = (value, Date())
        }
    }

    private static let reachabilityCache = ReachabilityCache()

    /// How long a single local reachability `stat` may take before we stop
    /// waiting on it. Generous enough for a spinning disk, far short of the
    /// ~60s a dead SMB mount takes to time out on its own.
    public static let probeTimeout: TimeInterval = 2

    /// Writes happen-before the semaphore signal and the read happens after the
    /// wait, so access is serialized. Same pattern as `FolderBookmark.ResolveBox`.
    private final class ReachabilityBox: @unchecked Sendable {
        var value: DestinationReachability?
    }

    // MARK: Discovery

    /// Distinct source trees, each with the destinations protecting it. This is
    /// the answer to "which of my things are backed up, and by how many
    /// copies?" — and it is the entry list of the unified browser.
    public func protectedSources() -> [ProtectedSource] {
        var grouped: [String: [RecoveryDestination]] = [:]
        for destination in allDestinations {
            grouped[destination.sourceFs, default: []].append(destination)
        }
        return grouped
            .map { ProtectedSource(sourceFs: $0.key, destinations: $0.value) }
            .sorted { lhs, rhs in
                // Most-protected first: the tree with three copies is the one
                // the user is most likely to be here about.
                if lhs.destinations.count != rhs.destinations.count {
                    return lhs.destinations.count > rhs.destinations.count
                }
                return lhs.sourceFs.localizedStandardCompare(rhs.sourceFs) == .orderedAscending
            }
    }

    /// Where the unified browser starts: the user's folder tree, with every
    /// protected source merged into the root that contains it.
    ///
    /// - Parameter homeDirectory: the REAL user home (`getpwuid`, not
    ///   `NSHomeDirectory()`, which inside the sandbox is the container). Pass
    ///   nil and every maximal protected source becomes its own root, which is
    ///   also what happens when nothing is protected inside the home folder.
    ///
    /// The collapsing happens in two steps, and both matter:
    ///   1. A protected source that is INSIDE another protected source is not a
    ///      root — `~/Documents` disappears into `~`, because a user looking for
    ///      a document opens their home folder, not a sync's root.
    ///   2. Everything remaining that lives inside the home folder collapses
    ///      into ONE root at the home folder itself, even when nothing is rooted
    ///      exactly there. `~/Library/Mobile Documents` protected on its own
    ///      still yields a Home root; the intermediate `Library` folder comes
    ///      through `listing`'s nested-destination path on the way down.
    public func browseRoots(homeDirectory: String?) -> [RecoveryBrowseRoot] {
        // AN EMPTY SOURCE IS NOT A BROWSABLE ROOT.
        //
        // Photos-backup syncs record `sourcePath: ""` — the library is not a
        // path — so they group into a ProtectedSource whose `sourceFs` is the
        // empty string. It then sorted FIRST (most destinations wins, and every
        // such sync lands in the same bucket: 17 of them on the reporting
        // machine), became `currentRoot`, and set `currentDirectory` to "" —
        // which is precisely the case `refresh()` cannot list. The window
        // opened onto a nameless root and could show nothing.
        //
        // Dropped here rather than papered over at the call site, because a
        // root with no path is not a thing the browser can ever display: the
        // menu row had no title either.
        let sourceRoots = protectedSources().map(\.sourceFs).filter { !$0.isEmpty }
        guard !sourceRoots.isEmpty else { return [] }

        // Step 1 — drop anything nested inside another protected source.
        let maximal = sourceRoots.filter { candidate in
            !sourceRoots.contains { other in
                other != candidate && UnifiedRecoveryPath.covers(other, candidate)
            }
        }

        // Step 2 — fold everything under the home folder into one root.
        let home = homeDirectory.map(UnifiedRecoveryPath.normalize).flatMap { $0.isEmpty ? nil : $0 }
        let homeCovers = home.map { h in maximal.contains { UnifiedRecoveryPath.covers(h, $0) } } ?? false

        var paths: [(path: String, isHome: Bool)] = []
        if let home, homeCovers { paths.append((home, true)) }
        for root in maximal where !(homeCovers && UnifiedRecoveryPath.covers(home ?? "", root)) {
            paths.append((root, false))
        }

        return paths
            .map { candidate in
                RecoveryBrowseRoot(
                    path: candidate.path,
                    isHome: candidate.isHome,
                    // At or BELOW: a root exists precisely because something
                    // beneath it is protected, and the coverage headline has to
                    // account for all of it.
                    destinations: allDestinations.filter {
                        UnifiedRecoveryPath.covers(candidate.path, $0.sourceFs)
                    })
            }
            .sorted { lhs, rhs in
                if lhs.isHome != rhs.isHome { return lhs.isHome }
                if lhs.destinations.count != rhs.destinations.count {
                    return lhs.destinations.count > rhs.destinations.count
                }
                return lhs.path.localizedStandardCompare(rhs.path) == .orderedAscending
            }
    }

    /// Destinations whose source tree CONTAINS `sourcePath` — the fan-out set
    /// for any query about that path.
    public func destinations(protecting sourcePath: String) -> [RecoveryDestination] {
        allDestinations.filter { UnifiedRecoveryPath.covers($0.sourceFs, sourcePath) }
    }

    /// Every destination with anything to say about `sourcePath`: the ones
    /// protecting it AND the ones rooted below it.
    ///
    /// The second half is what makes browsing above a sync's root work. Standing
    /// in `~` with only a `~/Documents` sync configured, `destinations(
    /// protecting:)` is empty — so a timeline built from it would be empty too,
    /// and the folder that IS backed up would sit one click away behind a
    /// scrubber with no stops on it.
    public func destinations(relevantTo sourcePath: String) -> [RecoveryDestination] {
        destinations(protecting: sourcePath) + destinations(nestedUnder: sourcePath)
    }

    /// Destinations rooted strictly BELOW `sourceDirectory`. They protect part
    /// of the subtree without protecting the folder itself — e.g. a
    /// Documents-only sync seen while browsing the home folder. Surfaced so the
    /// folder row can say "partly protected" rather than pretending the whole
    /// subtree is covered.
    public func destinations(nestedUnder sourceDirectory: String) -> [RecoveryDestination] {
        allDestinations.filter {
            $0.sourceFs != UnifiedRecoveryPath.normalize(sourceDirectory)
                && UnifiedRecoveryPath.covers(sourceDirectory, $0.sourceFs)
        }
    }

    /// Every instant worth offering in a scrubber for this source path: the
    /// union of run boundaries across every destination RELEVANT to it, newest
    /// first. Union rather than intersection — a run at ANY destination is a
    /// moment the reconstruction can change.
    ///
    /// Relevant, not merely protecting: a sync rooted below the folder being
    /// browsed still changes what that folder's subtree looks like at an
    /// instant, so its runs are real stops. Without them the scrubber goes blank
    /// the moment the user stands above a sync's root — which, now that browsing
    /// starts at the home folder, is the FIRST thing they see.
    public func timelinePoints(sourcePath: String) -> [Date] {
        var seen = Set<Date>()
        var out: [Date] = []
        for destination in destinations(relevantTo: sourcePath) {
            for point in resolver.timelinePoints(syncID: destination.syncID) where !seen.contains(point) {
                seen.insert(point)
                out.append(point)
            }
        }
        return out.sorted(by: >)
    }

    // MARK: Per-path query

    /// What each destination holds for one source path at one instant, ranked
    /// best-first.
    public func copies(sourcePath: String, asOf: Date) -> [UnifiedRecoveryCopy] {
        var out: [UnifiedRecoveryCopy] = []
        for destination in destinations(protecting: sourcePath) {
            guard let relative = destination.treeRelativePath(forSourcePath: sourcePath) else { continue }
            guard let resolved = resolver.resolve(syncID: destination.syncID, path: relative, asOf: asOf) else { continue }
            out.append(copy(from: resolved, destination: destination))
        }
        return Self.ranked(out)
    }

    /// The full cross-destination answer for one path: copies, the ranked
    /// recommendation with its reasoning, and the destinations that protect the
    /// folder but do not hold this path.
    ///
    /// FILES ONLY. `PointInTimeResolver.resolve` answers about file paths; the
    /// directory-existence probe is private to the resolver and only runs as
    /// part of a `listing`. Directory rows therefore come from
    /// `listing(sourceDirectory:asOf:)`, which is where the UI gets them anyway.
    public func item(sourcePath: String, asOf: Date) -> UnifiedRecoveryItem? {
        let protecting = destinations(protecting: sourcePath)
        guard !protecting.isEmpty else { return nil }
        let found = copies(sourcePath: sourcePath, asOf: asOf)
        guard !found.isEmpty else { return nil }
        let haveIt = Set(found.map(\.syncID))
        return UnifiedRecoveryItem(
            sourcePath: sourcePath,
            name: UnifiedRecoveryPath.lastComponent(of: sourcePath),
            isDirectory: found.contains { $0.isDirectory },
            copies: found,
            absentFrom: protecting.filter { !haveIt.contains($0.syncID) },
            recommendation: Self.recommend(found))
    }

    /// Every version of one path, per destination, newest first. The
    /// cross-destination file-history view: three columns of the same file's
    /// life, which is the only way to see that Fortified stopped capturing it
    /// in June.
    public func history(sourcePath: String) -> [(destination: RecoveryDestination, versions: [ResolvedItem])] {
        destinations(protecting: sourcePath).compactMap { destination in
            guard let relative = destination.treeRelativePath(forSourcePath: sourcePath) else { return nil }
            let versions = resolver.history(syncID: destination.syncID, path: relative)
            guard !versions.isEmpty else { return nil }
            return (destination, versions)
        }
    }

    // MARK: Directory listing

    /// One directory level, merged across every destination that protects it.
    ///
    /// The merge is by SOURCE path, so a file present in all three destinations
    /// is one row with three copies rather than three rows — which is the entire
    /// point of this screen.
    ///
    /// - Parameter homeDirectory: pass the real home folder to get Finder's
    ///   home-folder shape when `sourceDirectory` IS that folder: alias rows for
    ///   Documents, Downloads and iCloud Drive, synthesised only where the
    ///   catalog says they belong (`aliasRows`). Pass nil — the default — and
    ///   the listing is exactly what it was before this existed, which is what
    ///   every non-home level, and every caller that does not know the home
    ///   folder, wants.
    /// - Parameter live: per destination (keyed by sync), that destination's
    ///   own listing of this one level — see `liveObservationTargets`. Lets the
    ///   level show files the catalog has no row for.
    public func listing(sourceDirectory: String, asOf: Date,
                        homeDirectory: String? = nil,
                        live: [UUID: [LiveDestinationEntry]] = [:]) -> UnifiedRecoveryListing {
        let directory = UnifiedRecoveryPath.normalize(sourceDirectory)
        let protecting = destinations(protecting: directory)
        let nested = destinations(nestedUnder: directory)

        guard !protecting.isEmpty || !nested.isEmpty else {
            return .empty(sourceDirectory: directory, asOf: asOf)
        }

        var copiesByPath: [String: [UnifiedRecoveryCopy]] = [:]
        var isDirectoryByPath: [String: Bool] = [:]
        var protectorsByPath: [String: Set<UUID>] = [:]
        var warnings: [UnifiedRecoveryListing.DestinationWarning] = []
        var anyData = false

        for destination in protecting {
            guard let relative = destination.treeRelativePath(forSourcePath: directory) else { continue }
            let level = resolver.listing(syncID: destination.syncID, directoryPath: relative, asOf: asOf,
                                         live: live[destination.syncID])

            // At most ONE warning per destination, and the most specific one
            // wins: three stacked banners saying overlapping things about the
            // same destination is how a warning strip becomes wallpaper.
            var message: String?
            switch level.coverage {
            case .complete:
                anyData = true
            case .degraded(let reason):
                anyData = true
                message = reason
            case .noData:
                // NOT an empty folder — an unbuilt catalog for this sync.
                message = "No backup runs are catalogued for this destination yet, so it cannot be searched."
            }
            if let message {
                warnings.append(.init(syncID: destination.syncID,
                                      destinationName: destination.syncName,
                                      message: message))
            }

            for resolved in level.items {
                let sourcePath = destination.sourcePath(forTreeRelativePath: resolved.path)
                copiesByPath[sourcePath, default: []].append(copy(from: resolved, destination: destination))
                // A path recorded as a directory anywhere is shown as a
                // directory: the folder branch is the one that can still show
                // former contents.
                isDirectoryByPath[sourcePath] = (isDirectoryByPath[sourcePath] ?? false) || resolved.isDirectory
                protectorsByPath[sourcePath, default: []].insert(destination.syncID)
            }
        }

        // Destinations rooted below this folder contribute the CHILD on the way
        // down to their own root, flagged as partial. Without this a
        // Documents-only sync would make `~/Documents` invisible while browsing
        // `~` — the folder is protected, just not by anything rooted here.
        var partialByPath: [String: [RecoveryDestination]] = [:]
        for destination in nested {
            guard let relative = UnifiedRecoveryPath.relative(of: destination.sourceFs, under: directory),
                  let first = relative.split(separator: "/").first else { continue }
            let childPath = UnifiedRecoveryPath.join(directory, String(first))
            partialByPath[childPath, default: []].append(destination)
            if isDirectoryByPath[childPath] == nil { isDirectoryByPath[childPath] = true }
            if destination.coverage.runCount > 0 { anyData = true }
        }

        let allPaths = Set(copiesByPath.keys).union(partialByPath.keys)
        var items: [UnifiedRecoveryItem] = []
        items.reserveCapacity(allPaths.count)

        for path in allPaths {
            let found = Self.ranked(copiesByPath[path] ?? [])
            let holders = protectorsByPath[path] ?? []
            // Only destinations that could plausibly have held it — i.e. ones
            // whose source tree contains the path — count as "absent from".
            let couldHold = protecting.filter { UnifiedRecoveryPath.covers($0.sourceFs, path) }
            items.append(UnifiedRecoveryItem(
                sourcePath: path,
                name: UnifiedRecoveryPath.lastComponent(of: path),
                isDirectory: isDirectoryByPath[path] ?? false,
                copies: found,
                absentFrom: couldHold.filter { !holders.contains($0.syncID) },
                partialProtectors: partialByPath[path] ?? [],
                recommendation: Self.recommend(found)))
        }

        // Finder's home folder, not the raw one — see `aliasRows`. Added before
        // the sort so an alias falls into alphabetical order with everything
        // else, exactly as an alias does inside a Finder window.
        if let home = homeDirectory.map(UnifiedRecoveryPath.normalize),
           !home.isEmpty, home == directory {
            items.append(contentsOf: aliasRows(atHome: home, asOf: asOf, existing: items))
        }

        // Sorted on the DISPLAYED name: a row drawn as "iCloud Drive" filed
        // under `c` for `com~apple~CloudDocs` looks like a bug to everyone
        // except the person who wrote the comparator.
        items.sort { lhs, rhs in
            if lhs.isDirectory != rhs.isDirectory { return lhs.isDirectory }
            return lhs.displayName.localizedStandardCompare(rhs.displayName) == .orderedAscending
        }

        return UnifiedRecoveryListing(
            sourceDirectory: directory, asOf: asOf, items: items,
            destinations: protecting + nested,
            warnings: warnings.sorted {
                $0.destinationName.localizedStandardCompare($1.destinationName) == .orderedAscending
            },
            hasCatalogData: anyData)
    }

    // MARK: Finder's home folder

    /// The alias rows that make the home folder look like the one in Finder.
    ///
    /// WHAT IS DETECTED, AND WHAT IS NOT ASSUMED
    /// -----------------------------------------
    /// With Desktop & Documents Folders sync on, macOS firmlinks `~/Documents`
    /// and `~/Downloads` into the iCloud Drive container, and Finder goes on
    /// showing them in the home folder as though nothing happened. Without it
    /// they are ordinary home-folder directories and the container may hold
    /// completely unrelated folders of the same name.
    ///
    /// This code decides which world it is in by ASKING THE CATALOG, never by
    /// assuming, and never by consulting the live filesystem:
    ///
    ///   1. If a row of that name is ALREADY at the home level, the folder is a
    ///      real child of home in the backup. Nothing is synthesised — the plain
    ///      row is the correct and complete answer, and a second row would be a
    ///      duplicate. (This is also the right answer when the two trees are
    ///      genuinely separate: both exist, and each is browsed where it lives.)
    ///   2. Otherwise, look for it inside the iCloud Drive container. Present
    ///      there and absent from home is precisely the observable shadow the
    ///      firmlink casts on a backup, so that is what the alias is built from.
    ///      Absent from both — no alias, no invented row.
    ///
    /// The live filesystem is deliberately not consulted, and inode comparison
    /// deliberately not attempted. This window browses BACKUPS: what matters is
    /// where the catalogued bytes are, which on a restored-to or borrowed Mac
    /// need not agree with what is mounted right now. It also keeps this type
    /// pure and synchronous, which is what makes it testable.
    ///
    /// WHY DUPLICATES ARE ALLOWED ACROSS LEVELS, AND ONLY ACROSS LEVELS
    /// ---------------------------------------------------------------
    /// Within ONE level nothing is ever shown twice — rule 1 above. Across
    /// levels, `Documents` deliberately appears both here and inside iCloud
    /// Drive, because that is exactly what Finder does: the sidebar has
    /// Documents and iCloud Drive, and iCloud Drive contains Documents. Hiding
    /// the real one would mean a folder that exists in the backup cannot be
    /// reached by walking the tree, which is worse than a familiar echo. This is
    /// a considered choice, not an accident.
    ///
    /// Costs at most two extra catalog listings, only at the home level, only
    /// when the caller asked for Finder's shape.
    private func aliasRows(atHome home: String, asOf: Date,
                           existing: [UnifiedRecoveryItem]) -> [UnifiedRecoveryItem] {
        let containerParent = UnifiedRecoveryPath.join(
            home, RecoveryDisplayName.ubiquityContainerRelativePath)
        let container = UnifiedRecoveryPath.join(
            containerParent, RecoveryDisplayName.iCloudDriveComponent)

        // Both a name and a path guard. `UnifiedRecoveryItem.id` is the source
        // path, so two rows sharing one would collapse in any `ForEach`.
        var takenNames = Set(existing.map(\.displayName))
        var takenPaths = Set(existing.map(\.sourcePath))
        var out: [UnifiedRecoveryItem] = []

        func adopt(_ item: UnifiedRecoveryItem) {
            guard !takenNames.contains(item.displayName),
                  !takenPaths.contains(item.sourcePath) else { return }
            takenNames.insert(item.displayName)
            takenPaths.insert(item.sourcePath)
            out.append(item.aliased())
        }

        // iCloud Drive itself, hoisted out of `Library/Mobile Documents`. The
        // real `Library` row stays where it is — Finder shows both.
        // `homeDirectory` is not passed down: these listings are ordinary
        // levels, and letting them synthesise aliases of their own would
        // recurse.
        if let drive = listing(sourceDirectory: containerParent, asOf: asOf)
            .items.first(where: { $0.sourcePath == container && $0.isDirectory }) {
            adopt(drive)
        }

        // Documents and Downloads — step 2 above. Skipped entirely when both
        // are already real children of home, which also skips the listing.
        let missing = RecoveryDisplayName.homeAliasNames.filter { !takenNames.contains($0) }
        if !missing.isEmpty {
            let inside = listing(sourceDirectory: container, asOf: asOf).items
            for name in missing {
                guard let folder = inside.first(where: { $0.name == name && $0.isDirectory })
                else { continue }
                adopt(folder)
            }
        }

        return out
    }

    // MARK: Restore

    /// The plan for restoring `sourcePath` as of `asOf` FROM a specific
    /// destination — shown, `unavailable` list and all, before any bytes move.
    ///
    /// Returns nil when the chosen destination does not protect the path, which
    /// is a programming error at the call site rather than a user-facing state.
    public func restorePlan(
        sourcePath: String,
        asOf: Date,
        from destination: RecoveryDestination,
        recursive: Bool,
        live: LiveDestinationObservation? = nil
    ) -> RestorePlan? {
        guard let relative = destination.treeRelativePath(forSourcePath: sourcePath) else { return nil }
        return resolver.restorePlan(syncID: destination.syncID, path: relative,
                                    asOf: asOf, recursive: recursive, live: live)
    }

    // MARK: Looking at the destination

    /// One destination worth looking at directly for `sourcePath`, and where
    /// in its tree to look.
    public struct LiveObservationTarget: Hashable, Sendable {
        public var syncID: UUID
        /// `BackupFs` string of the destination tree root.
        public var destinationFs: String
        /// `sourcePath`, relative to that root. "" is the root itself.
        public var relativePath: String
    }

    /// The destinations protecting `sourcePath` whose catalogued picture is
    /// known to be incomplete — the ones where files may exist that the
    /// catalog has no row for. Empty for a destination whose newest listing
    /// was complete, so the common case costs no network at all.
    public func liveObservationTargets(sourcePath: String) -> [LiveObservationTarget] {
        let path = UnifiedRecoveryPath.normalize(sourcePath)
        return destinations(protecting: path).compactMap { destination in
            guard destination.reachability != .unreachable,
                  resolver.needsLiveObservation(syncID: destination.syncID),
                  let relative = destination.treeRelativePath(forSourcePath: path) else { return nil }
            return LiveObservationTarget(syncID: destination.syncID,
                                         destinationFs: destination.destinationFs,
                                         relativePath: relative)
        }
    }

    // MARK: Ranking

    /// Best-first order. The comparison ladder is the specification of "which
    /// copy should I restore from", and every rung of it produces a sentence in
    /// `recommend` — nothing here is allowed to be a hidden heuristic.
    ///
    ///   1. CAN it deliver bytes. A copy the catalog knows about but cannot
    ///      produce (pruned, or unknown) is not a candidate at any freshness.
    ///   2. KNOWN-UNAVAILABLE loses. An unplugged drive cannot restore anything
    ///      today, so it drops below every copy that can. Note the asymmetry
    ///      with rung 4: only a POSITIVELY unreachable destination is penalised
    ///      here. `.unknown` is not, and that is deliberate — probing a remote
    ///      costs a round-trip, so every remote is `.unknown` by default, and
    ///      penalising `.unknown` at this rung would make a mounted drive beat
    ///      a fresher cloud copy every single time. Recommending stale content
    ///      is the worse failure: it restores DIFFERENT BYTES, silently.
    ///   3. FRESHEST at-or-before the instant. All resolved content is by
    ///      construction the content that was live at `asOf`, so a NEWER
    ///      modTime means that destination captured a later state of the file
    ///      before the instant — strictly closer to what the user asked for.
    ///   4. CONFIDENCE. A manifest-attested copy beats one derived by the
    ///      "nothing displaced it" inference, which beats one derived across a
    ///      coverage gap.
    ///   5. KNOWN-REACHABLE over unprobed, once the content is equally good.
    ///   6. LOCAL over remote — no network, no egress, faster.
    ///   7. Name, so the order is stable and two runs never disagree.
    public static func ranked(_ copies: [UnifiedRecoveryCopy]) -> [UnifiedRecoveryCopy] {
        copies.sorted { lhs, rhs in
            let l = sortKey(lhs), r = sortKey(rhs)
            if l != r { return l < r }
            return lhs.destinationName.localizedStandardCompare(rhs.destinationName) == .orderedAscending
        }
    }

    /// A tuple, not an array: Swift gives tuples of `Comparable` elements a
    /// lexicographic `<` for free up to arity six, and an `[Double]` would have
    /// needed `lexicographicallyPrecedes` plus a cast of every rung to `Double`.
    private static func sortKey(_ copy: UnifiedRecoveryCopy) -> (Int, Int, Double, Int, Int, Int) {
        (
            copy.isRestorable ? 0 : 1,
            copy.reachability == .unreachable ? 1 : 0,
            -copy.modTime.timeIntervalSince1970,
            confidenceRank(copy.confidence),
            copy.reachability == .reachable ? 0 : 1,
            copy.destinationIsLocal ? 0 : 1
        )
    }

    private static func confidenceRank(_ confidence: ResolvedItem.Confidence) -> Int {
        switch confidence {
        case .authoritative: return 0
        case .inferred: return 1
        case .uncertain: return 2
        }
    }

    /// Pick the copy to restore from and say why, in the user's terms.
    ///
    /// Returns nil when NOTHING can deliver bytes. That is a real answer and the
    /// UI must render it as one ("Enter Space knows this existed but no
    /// destination can produce it") rather than as an absence.
    public static func recommend(_ copies: [UnifiedRecoveryCopy]) -> RecoveryRecommendation? {
        let order = ranked(copies)
        guard let winner = order.first, winner.isRestorable else { return nil }

        var reasons: [String] = []
        let restorable = order.filter(\.isRestorable)

        if restorable.count == 1 && copies.count > 1 {
            reasons.append("The only destination that can still produce these bytes.")
        } else if copies.count == 1 {
            reasons.append("The only destination protecting this path.")
        }
        if winner.reachability != .unreachable && restorable.contains(where: { $0.reachability == .unreachable }) {
            reasons.append("Available right now; at least one other copy is not.")
        }
        if let next = restorable.dropFirst().first {
            if winner.modTime > next.modTime {
                reasons.append("Holds the most recent version at or before this moment "
                               + "(\(Self.format(winner.modTime))).")
            } else if winner.modTime == next.modTime {
                reasons.append("Same version as the other copies (\(Self.format(winner.modTime))).")
            }
            if confidenceRank(winner.confidence) < confidenceRank(next.confidence) {
                reasons.append("A backup manifest attests to this copy directly; "
                               + "the alternatives are reconstructed by inference.")
            }
            if winner.destinationIsLocal && !next.destinationIsLocal
                && winner.modTime == next.modTime
                && confidenceRank(winner.confidence) == confidenceRank(next.confidence) {
                reasons.append("Restores from local storage, so no download is needed.")
            }
        }
        if reasons.isEmpty {
            reasons.append("Holds the version that was live at this moment "
                           + "(\(Self.format(winner.modTime))).")
        }

        let rejections: [RecoveryRecommendation.Rejection] = order.dropFirst().map { loser in
            RecoveryRecommendation.Rejection(
                syncID: loser.syncID,
                destinationName: loser.destinationName,
                reason: rejectionReason(winner: winner, loser: loser))
        }

        return RecoveryRecommendation(
            syncID: winner.syncID,
            destinationName: winner.destinationName,
            reasons: reasons,
            rejections: rejections)
    }

    /// The FIRST rung of the ladder on which the loser lost. Naming one concrete
    /// reason is what makes the ranking auditable; a generic "lower ranked"
    /// would be no better than hiding it.
    private static func rejectionReason(winner: UnifiedRecoveryCopy, loser: UnifiedRecoveryCopy) -> String {
        if !loser.isRestorable {
            switch loser.state {
            case .prunedUnavailable:
                return "The saved version here was removed by version-history retention."
            case .unknown:
                return "This destination knows the path existed but has no record of its contents."
            default:
                return "No content location is recorded here."
            }
        }
        if loser.reachability == .unreachable && winner.reachability != .unreachable {
            return "This destination is not currently available."
        }
        if loser.modTime < winner.modTime {
            return "Holds an older version (\(Self.format(loser.modTime)))."
        }
        if confidenceRank(loser.confidence) > confidenceRank(winner.confidence) {
            switch loser.confidence {
            case .inferred:
                return "Reconstructed by inference rather than attested by a manifest."
            case .uncertain:
                return "Version history had a gap here, so this reconstruction is uncertain."
            case .authoritative:
                break
            }
        }
        if winner.reachability == .reachable && loser.reachability != .reachable {
            return "Equally good, but this one has not been confirmed reachable."
        }
        if winner.destinationIsLocal && !loser.destinationIsLocal {
            return "Equally good, but restoring from it would require a download."
        }
        return "Equally good — either copy would do."
    }

    private static func format(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .short
        return formatter.string(from: date)
    }

    // MARK: Mapping

    private func copy(from resolved: ResolvedItem, destination: RecoveryDestination) -> UnifiedRecoveryCopy {
        UnifiedRecoveryCopy(
            syncID: destination.syncID,
            destinationName: destination.syncName,
            destinationFs: destination.destinationFs,
            destinationIsLocal: destination.isLocalDestination,
            reachability: destination.reachability,
            treeRelativePath: resolved.path,
            isDirectory: resolved.isDirectory,
            size: resolved.size,
            modTime: resolved.modTime,
            state: resolved.state,
            confidence: resolved.confidence,
            contentFs: resolved.contentFs)
    }
}
