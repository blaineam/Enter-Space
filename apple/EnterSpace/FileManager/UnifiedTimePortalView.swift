//
//  UnifiedTimePortalView.swift
//  Enter Space
//
//  Time Portal for the whole Mac: ONE folder tree, unioned across every
//  destination protecting it.
//
//  WHY THIS SCREEN EXISTS
//  ----------------------
//  Time Portal is opened per sync and per destination — from a sync's context
//  menu, or from the file browser on one remote. That shape assumes one backup.
//  The owner of this app backs his Mac's home folder up to THREE destinations
//  independently (`Stronghold`, `Fortified`, `PCloud Syncs`) plus peer devices,
//  and asked the only question that matters after losing a file:
//
//      "How do I access the unified browser for my multi-destination
//       Mac backups?"
//
//  There wasn't one. Answering "where can I get this back from, which copy is
//  freshest, and how far back does each destination go?" meant opening Time
//  Portal three times, scrubbing each to the same instant, and comparing sizes
//  and dates by hand — while nothing on screen mentioned that one of the three
//  only started keeping history in June.
//
//  WHAT THE FIRST VERSION OF THIS SCREEN GOT WRONG
//  ----------------------------------------------
//  It answered the question and invented a new interaction model to do it: a
//  picker of protected SOURCE ROOTS at the top, a dropdown of dates, and a row
//  that carried a destination dot strip, a "2 of 3 · ★ Winner" count, a
//  confidence pill and a best-copy sentence. The owner's verdict, verbatim:
//
//      "i kind of just wanted to be able to browse it like it was a folder tree
//       matching my macs filesystem"
//      "why does it not use the timeline feature of time portal why on earth is
//       it just dropdowns"
//      "it has a bunch of details that dont seem relevant when a user just
//       wants to find their files they want to recover from the date they want
//       them from"
//      "the banners seem excessive like if anything it just proves my point
//       that enter space is not a reliable automatic backup application"
//
//  That last line is the one to internalise. Every caveat on this screen was
//  individually true and individually defensible, and stacked together they
//  read as an admission that the tool does not work. Honesty about coverage
//  gaps is non-negotiable; a WALL of it is not honesty, it is noise that buries
//  the one gap that actually matters today.
//
//  So this version is a file browser first:
//    - navigation is the MAC'S FOLDER TREE, starting at the home folder, with
//      every protected source at or below it merged in. Which sync's silo a
//      folder came from is never something the user has to know to find a file.
//      (`UnifiedRecoveryIndex.browseRoots(homeDirectory:)`.)
//    - the instant comes from `TimelineScrubber`, the same control the
//      per-destination Time Portal uses, over the union of run boundaries
//      across every destination relevant to the folder in view. "Now" is a stop
//      on it, not an escape hatch beside it.
//    - a row is a name, a size, a date and a chevron. Nothing else, unless the
//      row is one of the two exceptions below.
//    - WHICH destination to restore from is asked at RESTORE time, in
//      `UnifiedRestoreSheet`, where it is a decision the user is actually
//      making. While browsing it is noise.
//
//  THE FOUR THINGS THIS SCREEN IS STILL NOT ALLOWED TO DO
//  -----------------------------------------------------
//  1. Render a confident empty list. An unbuilt catalog, a locked Keychain and
//     a genuinely empty folder look identical if you only draw the rows — and
//     the first two are what made users believe their backups were empty. Every
//     empty state below names which of the three it is.
//  2. Hide deleted files. Finding something you deleted is the single most
//     common reason anyone opens Time Portal, and those rows exist in no live
//     tree at all. They keep a loud badge and are never filtered.
//  3. Imply uniform depth, or present a guess as a record. This is the rule the
//     first version obeyed by shouting. It is obeyed here by PROPORTION:
//       - a row whose content cannot actually be produced says so ON THE ROW,
//         because discovering that after choosing to restore is the worst place
//         to discover it;
//       - a reconstruction the resolver had to make ACROSS A GAP (`.uncertain`)
//         carries a small glyph, because that is the weak case;
//       - everything else — which destination holds it, `.inferred` provenance,
//         the ranking and its reasoning — lives in the row's inspector and in
//         the restore sheet, one click away, never deleted;
//       - coverage gaps are ONE line, and only escalate to a banner when EVERY
//         destination that could answer for the folder on screen has a caveat
//         (`UnifiedRecoveryListing.isAnswerUnreliable`). Two of three being
//         thin while the third answers fine is a footnote, not an alarm.
//  4. Move bytes before showing the plan. The `RestorePlan`, INCLUDING its
//     `unavailable` list, is displayed and has to be looked at before the
//     restore button does anything.
//
//  IT LOOKS LIKE FINDER, NOT LIKE THE FILESYSTEM
//  ---------------------------------------------
//  The home folder shows Documents, Downloads and iCloud Drive where Finder
//  shows them, and the iCloud Drive container is labelled the way Finder labels
//  it rather than as `com~apple~CloudDocs`. The owner asked for this knowing
//  exactly what he was asking for:
//
//      "i know filesystem wise thats not super accurate but it mimics the user
//       experience on a mac in finder"
//
//  Where those rows come from — and, crucially, when they are NOT synthesised
//  because the folder genuinely lives in the home folder — is
//  `UnifiedRecoveryIndex.aliasRows`. Every label on this screen goes through
//  `RecoveryDisplayName`; NOTHING that a restore reads does. `item.sourcePath`,
//  the copies and the `RestorePlan` are the real catalogued paths on an alias
//  row exactly as on any other, because a pretty label that changed which bytes
//  came back would be a far worse failure than an ugly one.
//
//  Opened as a real `Window` on macOS (see `EnterSpaceApp`), never a sheet: a
//  sheet clips to the parent window with no title bar and no resize, which was
//  just fixed for Recovery Confidence for exactly this reason. `⇧⌘R` still
//  opens it, but discovery no longer depends on a keyboard shortcut — see
//  `TimePortalEntryButton`, which sits on the dashboard beside the backup
//  section whenever any backup history exists.
//

import SwiftUI
#if os(macOS)
import AppKit
#endif

/// Identifier for the macOS Unified Time Portal window scene, shared between
/// the scene declaration in `EnterSpaceApp` and everything that opens it so the
/// two cannot drift. Same convention as `RecoveryConfidenceWindow`.
enum UnifiedTimePortalWindow {
    static let id = "unified-time-portal-window"
}

// MARK: - Model

/// Everything the screen shows, computed off the main thread.
///
/// The catalog is SQLite behind an `NSLock` and a per-row AES-GCM decrypt; a
/// home-directory level is thousands of children and each one costs an index
/// seek per destination. Doing that on the main actor is how the previous
/// browser earned its beachballs, so every query below hops to a detached task
/// and only the finished value types come back.
@MainActor
final class UnifiedTimePortalModel: ObservableObject {

    /// nil until the first load; empty array means "loaded, nothing protected".
    @Published private(set) var roots: [RecoveryBrowseRoot]?
    @Published private(set) var currentRoot: RecoveryBrowseRoot?
    @Published private(set) var currentDirectory: String = ""
    @Published private(set) var listing: UnifiedRecoveryListing?
    @Published private(set) var timelinePoints: [Date] = []
    @Published var asOf: Date = Date()
    /// Which `TimelineStop` the scrubber's thumb is on. Defaults to "Now",
    /// which is where someone who just opened the window wants to be.
    @Published var selectedStopID: String? = TimelineStop.nowID
    @Published private(set) var isLoading = false

    /// Set when `BackupRunRecorder.catalog()` could not open the store — a
    /// locked Keychain, a missing App Group, a disk that is full. This is NOT
    /// "you have no backups" and must never be presented as such.
    @Published private(set) var catalogUnavailable = false

    /// Set when discovering the roots did not finish in time.
    ///
    /// The window used to have exactly one way to say "not ready yet" — an
    /// unbounded spinner — so anything that blocked underneath it (a wedged
    /// network mount answering a `stat`, most often) left the Time Portal
    /// spinning with no timeout, no error and no way back. Reported as: "the
    /// time portal is just an inf spinner it never loads for my mac... that
    /// should never happen." It cannot now: the load is bounded and every
    /// outcome, including this one, renders something with a Try Again in it.
    @Published private(set) var loadTimedOut = false

    /// Set when listing ONE directory did not finish in time. Distinct from
    /// `loadTimedOut`, which is about discovering the roots at all — the roots
    /// can be fine while a single huge folder is not.
    @Published private(set) var listingTimedOut = false

    /// Set when there is no folder to list — a root with no path, or nothing
    /// selected yet. A real state with a real explanation, rather than the bare
    /// spinner this used to render.
    @Published private(set) var noDirectorySelected = false

    /// Ceiling on root discovery. Well past the worst honest case (a couple of
    /// thousand catalog rows), well short of a user deciding the app is broken.
    static let loadDeadline: TimeInterval = 20

    /// A FIXED instant standing in for "now", re-taken on every query.
    ///
    /// The scrubber needs its stops to be stable values it can compare and
    /// position; a "now" that is literally `Date()` evaluated inside `body`
    /// would move a few milliseconds every render, so the thumb would never
    /// settle and `onChange(of: stops)` would fire forever.
    private var nowAnchor = Date()

    /// The REAL home folder, kept so every `listing` can be asked for Finder's
    /// home-folder shape (see `UnifiedRecoveryIndex.aliasRows`). Resolved once
    /// in `loadRoots`, because it cannot change while the window is open and
    /// `getpwuid` on every keystroke would be silly.
    private var homeDirectory: String?

    private var loadTask: Task<Void, Never>?

    // MARK: Timeline

    /// The stops the scrubber offers: every run boundary across the
    /// destinations relevant to the folder in view, newest first, with "Now"
    /// ahead of all of them.
    ///
    /// "Now" is a genuine point on this timeline, not a shortcut bolted beside
    /// it: any instant at or after the newest run reconstructs to the live
    /// destination, so it is the same KIND of answer as every other stop.
    var timelineStops: [TimelineStop] {
        [TimelineStop.now(nowAnchor)] + timelinePoints.map(TimelineStop.run)
    }

    /// Honest caption for the scrubber. Not "12 runs" — these boundaries come
    /// from several destinations at once and no single one of them ran 12 times.
    var timelineCaption: String {
        let runs = timelinePoints.count
        let destinations = listing?.destinations.count ?? currentRoot?.destinations.count ?? 0
        guard destinations > 1 else {
            return "\(runs) backup\(runs == 1 ? "" : "s")"
        }
        return "\(runs) backup\(runs == 1 ? "" : "s") · \(destinations) destinations"
    }

    // MARK: Loading

    /// Discover the folder tree to browse. Cheap enough to redo on every open;
    /// it is one `knownSyncIDs()` plus one `runs()` per sync.
    func loadRoots() {
        guard let catalog = BackupRunRecorder.catalog() else {
            catalogUnavailable = true
            roots = []
            return
        }
        catalogUnavailable = false
        loadTimedOut = false
        isLoading = true
        loadTask?.cancel()
        // The REAL home folder, not the sandbox container — see
        // `BackupHealth.realUserHomeDirectory`. Passing the container would make
        // `browseRoots` decide nothing is inside the home folder and hand back
        // one root per sync, which is exactly the silo picker this replaced.
        let home = BackupHealth.realUserHomeDirectory()
        homeDirectory = home
        loadTask = Task {
            // Race the discovery against a deadline. Cancelling the loser is
            // not enough on its own — the work is synchronous filesystem and
            // SQLite, so it cannot observe cancellation — but the WINNER is
            // what decides the UI, and that is the part that matters: the
            // window stops waiting even when the filesystem does not.
            let work = Task.detached(priority: .userInitiated) {
                UnifiedRecoveryIndex(catalog: catalog).browseRoots(homeDirectory: home)
            }
            let found: [RecoveryBrowseRoot]? = await withTaskGroup(of: [RecoveryBrowseRoot]?.self) { group in
                group.addTask { await work.value }
                group.addTask {
                    try? await Task.sleep(nanoseconds: UInt64(Self.loadDeadline * 1_000_000_000))
                    return nil
                }
                let first = await group.next() ?? nil
                group.cancelAll()
                return first
            }
            // Superseded by a newer load — that one owns the state now.
            guard !Task.isCancelled else { return }
            guard let found else {
                work.cancel()
                self.roots = []
                self.loadTimedOut = true
                self.isLoading = false
                self.loadTask = nil
                return
            }
            self.roots = found
            if self.currentRoot == nil || !found.contains(where: { $0.id == self.currentRoot?.id }) {
                // Belt and braces: never select a root we cannot list. The
                // index filters empty paths out now, but this window opening on
                // an unlistable root is the exact failure this whole path keeps
                // producing, so it is worth not depending on that alone.
                let selectable = found.first(where: { !$0.path.isEmpty }) ?? found.first
                self.currentRoot = selectable
                self.currentDirectory = selectable?.path ?? ""
            }
            self.isLoading = false
            // Hand the slot over before kicking off the listing: `refresh()`
            // cancels whatever is in `loadTask`, and that is still THIS task.
            self.loadTask = nil
            self.refresh()
        }
    }

    // MARK: Navigation

    func go(to root: RecoveryBrowseRoot) {
        currentRoot = root
        currentDirectory = root.path
        refresh()
    }

    func open(directory: String) {
        currentDirectory = directory
        refresh()
    }

    /// One level up, stopping at the browse root — there is nothing above it
    /// that any destination has anything to say about.
    func goUp() {
        guard let root = currentRoot?.path,
              let parent = UnifiedRecoveryPath.parent(of: currentDirectory, stopAt: root) else { return }
        open(directory: parent)
    }

    var canGoUp: Bool {
        guard let root = currentRoot?.path else { return false }
        return UnifiedRecoveryPath.parent(of: currentDirectory, stopAt: root) != nil
    }

    /// The path from the browse root down to the folder in view, one entry per
    /// real directory, so the breadcrumb is navigable rather than decorative.
    struct Crumb: Identifiable, Hashable {
        var id: String { path }
        var name: String
        var path: String
    }

    var breadcrumb: [Crumb] {
        guard let root = currentRoot?.path,
              let relative = UnifiedRecoveryPath.relative(of: currentDirectory, under: root),
              !relative.isEmpty else { return [] }
        var out: [Crumb] = []
        var accumulated = root
        for component in relative.split(separator: "/") {
            // `path` accumulates the REAL component — it is what the next
            // `listing` is asked for. Only `name` is prettied.
            accumulated = UnifiedRecoveryPath.join(accumulated, String(component))
            out.append(Crumb(name: RecoveryDisplayName.component(String(component)),
                             path: accumulated))
        }
        return out
    }

    // MARK: Querying

    func refresh() {
        guard let catalog = BackupRunRecorder.catalog() else {
            catalogUnavailable = true
            listing = nil
            isLoading = false
            return
        }
        catalogUnavailable = false
        let directory = currentDirectory
        let instant = asOf
        let home = homeDirectory
        // AN EARLY RETURN MUST STILL BE A TERMINAL STATE.
        //
        // This left `listing` nil and returned — and nil listing is exactly
        // what the view's BARE `ProgressView` renders, with no label, no
        // deadline and no way out. That is the spinner in the screenshot: not
        // the roots load, not a slow query, just a directory this function
        // refused to work on while the view went on waiting for it forever.
        //
        // `loadRoots` sets `currentDirectory` from `found.first?.path ?? ""`,
        // so any root whose path is empty lands straight here.
        guard !directory.isEmpty else {
            listing = nil
            isLoading = false
            listingTimedOut = false
            noDirectorySelected = true
            return
        }
        noDirectorySelected = false

        isLoading = true
        listingTimedOut = false
        loadTask?.cancel()
        loadTask = Task {
            // BOUNDED, for the same reason `loadRoots` is.
            //
            // This was the OTHER infinite spinner. `loadRoots` got a deadline
            // and a terminal state, but the view has a second, unconditional
            // `ProgressView` for "roots loaded, listing not yet" — and THIS
            // function had no deadline at all, so anything slow underneath it
            // span forever with no error and no way back. Reported after the
            // first fix as "still gets stuck on an infinite spinner".
            //
            // Slow is the normal case on a large catalog: `listing` queries the
            // entries table, which on the reporting machine holds 2.3 MILLION
            // rows.
            let work = Task.detached(priority: .userInitiated) { () -> (UnifiedRecoveryListing, [Date]) in
                let index = UnifiedRecoveryIndex(catalog: catalog)
                return (index.listing(sourceDirectory: directory, asOf: instant, homeDirectory: home),
                        index.timelinePoints(sourcePath: directory))
            }
            let result: (UnifiedRecoveryListing, [Date])? =
                await withTaskGroup(of: (UnifiedRecoveryListing, [Date])?.self) { group in
                    group.addTask { await work.value }
                    group.addTask {
                        try? await Task.sleep(nanoseconds: UInt64(Self.loadDeadline * 1_000_000_000))
                        return nil
                    }
                    let first = await group.next() ?? nil
                    group.cancelAll()
                    return first
                }
            guard !Task.isCancelled else { return }
            guard let result else {
                work.cancel()
                self.listing = nil
                self.listingTimedOut = true
                self.isLoading = false
                self.loadTask = nil
                return
            }
            self.listing = result.0
            self.timelinePoints = result.1
            self.isLoading = false
            // Hand the slot over BEFORE reconciling: reconciliation can decide
            // the instant has to move, and the `refresh()` that follows cancels
            // whatever is in `loadTask` — which is still THIS task.
            self.loadTask = nil
            self.reconcileTimelineSelection()
            self.supplementFromDestinations(catalog: catalog, directory: directory, home: home)
        }
    }

    /// Bumped by every `supplementFromDestinations`, so a look at the
    /// destination that comes back after the user has moved on is dropped.
    private var supplementGeneration = 0

    /// Add what the catalog never recorded.
    ///
    /// The catalogued listing is already on screen; this runs after it and
    /// only for destinations whose newest picture is known to be incomplete
    /// (see `UnifiedRecoveryIndex.liveObservationTargets`). It asks each of
    /// those for this ONE folder and rebuilds the level with the answer, so
    /// files a cut-short listing never reached appear and can be recovered.
    /// Any failure leaves the catalogued listing exactly as it was.
    private func supplementFromDestinations(catalog: BackupCatalog, directory: String, home: String?) {
        supplementGeneration += 1
        let generation = supplementGeneration
        let instant = asOf
        Task {
            let targets = await Task.detached(priority: .userInitiated) {
                UnifiedRecoveryIndex(catalog: catalog).liveObservationTargets(sourcePath: directory)
            }.value
            guard !targets.isEmpty else { return }

            var live: [UUID: [LiveDestinationEntry]] = [:]
            await withTaskGroup(of: (UUID, [LiveDestinationEntry]?).self) { group in
                for target in targets {
                    group.addTask { (target.syncID, await TimePortalLiveObserver.level(target)) }
                }
                for await (syncID, entries) in group {
                    if let entries { live[syncID] = entries }
                }
            }
            guard !live.isEmpty,
                  generation == self.supplementGeneration,
                  self.currentDirectory == directory, self.asOf == instant else { return }

            let observed = live
            let rebuilt = await Task.detached(priority: .userInitiated) {
                UnifiedRecoveryIndex(catalog: catalog)
                    .listing(sourceDirectory: directory, asOf: instant, homeDirectory: home, live: observed)
            }.value
            guard generation == self.supplementGeneration,
                  self.currentDirectory == directory, self.asOf == instant else { return }
            self.listing = rebuilt
        }
    }

    /// Snap the instant to a real run boundary. A scrubber that offers
    /// arbitrary instants is lying — the reconstruction only changes when a run
    /// finishes somewhere.
    func selectInstant(_ date: Date) {
        asOf = date
        refresh()
    }

    /// Jump back to the live state.
    func selectNow() {
        nowAnchor = Date()
        selectedStopID = TimelineStop.nowID
        selectInstant(nowAnchor)
    }

    /// Walking into a folder can narrow the destination set, which removes
    /// stops from under the thumb. Leaving `selectedStopID` pointing at a stop
    /// that no longer exists would strand the scrubber with no marker lit and
    /// the arrows dead, so the selection snaps to the nearest surviving stop —
    /// and `asOf` moves with it, because the thumb's position and the instant
    /// the list was built for are not allowed to disagree.
    private func reconcileTimelineSelection() {
        // Re-anchor "now" so a window left open overnight does not offer a
        // stale live state. The id is constant, so the selection survives.
        nowAnchor = Date()
        let stops = timelineStops
        if selectedStopID == TimelineStop.nowID {
            asOf = nowAnchor
            return
        }
        guard !stops.contains(where: { $0.id == selectedStopID }) else { return }
        guard let nearest = stops.min(by: {
            abs($0.timestamp.timeIntervalSince(asOf)) < abs($1.timestamp.timeIntervalSince(asOf))
        }) else {
            selectedStopID = nil
            return
        }
        selectedStopID = nearest.id
        if nearest.timestamp != asOf { selectInstant(nearest.timestamp) }
    }

    // MARK: Restore planning

    /// Plans for ONE path from EVERY destination that can produce it, so the
    /// restore sheet can show what each choice would actually do before the
    /// user commits to one.
    ///
    /// - Parameter live: per destination, what a look at the destination
    ///   itself found at and under `sourcePath` — see `liveObservations`.
    nonisolated static func plans(
        catalog: BackupCatalog,
        sourcePath: String,
        asOf: Date,
        recursive: Bool,
        live: [UUID: LiveDestinationObservation] = [:]
    ) -> [UUID: RestorePlan] {
        let index = UnifiedRecoveryIndex(catalog: catalog)
        var out: [UUID: RestorePlan] = [:]
        for destination in index.destinations(protecting: sourcePath) {
            guard let plan = index.restorePlan(sourcePath: sourcePath, asOf: asOf,
                                               from: destination, recursive: recursive,
                                               live: live[destination.syncID]) else { continue }
            out[destination.syncID] = plan
        }
        return out
    }
}

extension UnifiedTimePortalModel {
    /// For a restore plan: look at every destination whose catalogued picture
    /// is incomplete, at and under `sourcePath`. A folder restore planned from
    /// the catalog alone leaves out every file the catalog has no row for, and
    /// says nothing about it.
    nonisolated static func liveObservations(
        catalog: BackupCatalog, sourcePath: String, isDirectory: Bool
    ) async -> [UUID: LiveDestinationObservation] {
        let targets = UnifiedRecoveryIndex(catalog: catalog).liveObservationTargets(sourcePath: sourcePath)
        var out: [UUID: LiveDestinationObservation] = [:]
        await withTaskGroup(of: (UUID, LiveDestinationObservation?).self) { group in
            for target in targets {
                group.addTask {
                    (target.syncID, await TimePortalLiveObserver.subtree(target, isDirectory: isDirectory))
                }
            }
            for await (syncID, observation) in group {
                if let observation { out[syncID] = observation }
            }
        }
        return out
    }
}

// MARK: - Screen

struct UnifiedTimePortalView: View {

    @StateObject private var model: UnifiedTimePortalModel
    @State private var restoreTarget: UnifiedRecoveryItem?

    /// `model` and `inspectedPath` are injectable so a test can host the screen
    /// over a throwaway catalog already opened on a folder with its inspector
    /// showing; the app passes neither.
    init(model: UnifiedTimePortalModel, inspectedPath: String? = nil) {
        _model = StateObject(wrappedValue: model)
        _inspectedPath = State(initialValue: inspectedPath)
    }

    @MainActor init() {
        self.init(model: UnifiedTimePortalModel())
    }

    /// The row whose detail is open in the bottom inspector.
    ///
    /// This is where everything the old row carried inline now lives: which
    /// destinations hold the path, each copy's state and confidence, and the
    /// ranking with its reasoning. Zero cost while scanning the list, one click
    /// away when the answer matters — which is the whole difference between
    /// "discoverable" and "shouted on every line".
    @State private var inspectedPath: String?

    private var listing: UnifiedRecoveryListing? { model.listing }

    private var inspectedItem: UnifiedRecoveryItem? {
        guard let inspectedPath else { return nil }
        return listing?.items.first { $0.sourcePath == inspectedPath }
    }

    /// Per-instant coverage problems for the folder in view.
    private var warnings: [UnifiedRecoveryListing.DestinationWarning] {
        listing?.warnings ?? []
    }

    /// Only when EVERY destination that could answer has a caveat. Below that
    /// bar the gaps are a footnote — see the header's rule 3.
    private var answerIsUnreliable: Bool { listing?.isAnswerUnreliable ?? false }

    /// Separate flags for the banner's inline disclosure and the footnote's
    /// popover. One shared flag would pop the popover open the instant the
    /// answer stopped being unreliable while the banner was expanded.
    @State private var showsBannerDetail = false
    @State private var showsFootnoteDetail = false

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            if model.timelineStops.count > 1 {
                timeline
                Divider()
            }
            if answerIsUnreliable && !warnings.isEmpty {
                coverageBanner
                    .padding(.horizontal, 16)
                    .padding(.vertical, 8)
                Divider()
            }
            content
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            if let inspectedItem {
                Divider()
                UnifiedRecoveryInspector(
                    item: inspectedItem,
                    asOf: model.asOf,
                    onRestore: { restoreTarget = inspectedItem },
                    onClose: { inspectedPath = nil }
                )
            }
            Divider()
            statusBar
        }
        #if os(macOS)
        .frame(minWidth: 720, minHeight: 480)
        #endif
        .navigationTitle("Time Portal")
        .task { model.loadRoots() }
        .sheet(item: $restoreTarget) { item in
            UnifiedRestoreSheet(item: item, asOf: model.asOf)
        }
    }

    // MARK: Header

    /// Back button, root, breadcrumb. Finder's shape, because the owner asked
    /// to "browse it like it was a folder tree matching my macs filesystem" and
    /// that is the shape of every folder tree he already uses.
    private var header: some View {
        HStack(spacing: 8) {
            Button {
                model.goUp()
            } label: {
                Image(systemName: "chevron.left")
                    .font(.caption.weight(.semibold))
                    .frame(width: 24, height: 24)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .glassEffect(.regular, in: .circle)
            .disabled(!model.canGoUp)
            .opacity(model.canGoUp ? 1 : 0.35)
            .help("Up one folder")

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 4) {
                    rootControl
                    ForEach(model.breadcrumb) { crumb in
                        Image(systemName: "chevron.right")
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                        Button(crumb.name) {
                            model.open(directory: crumb.path)
                        }
                        .buttonStyle(.plain)
                        .foregroundStyle(crumb.path == model.currentDirectory ? .primary : Color.accentColor)
                        .lineLimit(1)
                    }
                }
                .font(.subheadline)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .help(RecoveryDisplayName.path(model.currentDirectory))

            if model.isLoading { ProgressView().controlSize(.small) }

            Button {
                model.loadRoots()
            } label: {
                Image(systemName: "arrow.clockwise")
                    .font(.caption.weight(.medium))
                    .frame(width: 24, height: 24)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .glassEffect(.regular, in: .circle)
            .help("Re-read the backup catalog")
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
    }

    /// The root of the tree. A plain button when there is one — normally the
    /// case, since everything inside the home folder collapses into it — and a
    /// menu only when the protected trees genuinely cannot share a root (a
    /// remote-rooted source, an external volume). Deliberately NOT the old
    /// always-present picker of sync roots.
    @ViewBuilder
    private var rootControl: some View {
        let roots = model.roots ?? []
        if roots.count > 1 {
            Menu {
                ForEach(roots) { root in
                    Button {
                        model.go(to: root)
                    } label: {
                        Label("\(root.displayName)  ·  \(root.destinations.count) destination"
                              + (root.destinations.count == 1 ? "" : "s"),
                              systemImage: icon(for: root))
                    }
                }
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: model.currentRoot.map(icon(for:)) ?? "folder")
                    Text(model.currentRoot?.displayName ?? "—")
                        .lineLimit(1)
                }
                .foregroundStyle(model.breadcrumb.isEmpty ? .primary : Color.accentColor)
                .contentShape(Rectangle())
            }
            .menuStyle(.button)
            .buttonStyle(.plain)
            .menuIndicator(.hidden)
            .fixedSize()
            .help("Switch to another backed-up location")
        } else if let root = model.currentRoot {
            Button {
                model.go(to: root)
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: icon(for: root))
                    Text(root.displayName)
                        .lineLimit(1)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .foregroundStyle(model.breadcrumb.isEmpty ? .primary : Color.accentColor)
        }
    }

    private func icon(for root: RecoveryBrowseRoot) -> String {
        if root.isHome { return "house" }
        return BackupFs.isLocal(root.path) ? "externaldrive" : "externaldrive.badge.icloud"
    }

    // MARK: Instant

    /// The Time Portal timeline, not a dropdown. The stops are run boundaries
    /// across every destination relevant to the folder in view, so dragging the
    /// thumb walks the same history the per-destination portal walks — it is
    /// simply the union of three of them.
    private var timeline: some View {
        HStack(spacing: 12) {
            TimelineScrubber(
                stops: model.timelineStops,
                selectedStopID: $model.selectedStopID,
                selectedDate: Binding(
                    get: { model.asOf },
                    set: { model.selectInstant($0) }),
                stopsCaption: model.timelineCaption
            )
            .frame(height: 88)

            Button {
                model.selectNow()
            } label: {
                Text("Now")
                    .font(.caption.weight(.medium))
                    .padding(.horizontal, 12)
                    .padding(.vertical, 5)
                    .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .glassEffect(.regular, in: .capsule)
            .disabled(model.selectedStopID == TimelineStop.nowID)
            .opacity(model.selectedStopID == TimelineStop.nowID ? 0.4 : 1)
            .help("Jump back to the live state")
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 4)
    }

    // MARK: Coverage

    /// The LOUD form, and only when the list on screen is genuinely unreliable.
    /// Same `BackupHealthCardBackground` idiom the dashboard already uses for
    /// alerts, so it reads as the one thing worth reading rather than as more
    /// of the wallpaper the first version put here.
    private var coverageBanner: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.footnote)
                    .foregroundStyle(.orange)
                    .frame(width: 16, height: 16)
                Text(coverageHeadline)
                    .font(.footnote.weight(.medium))
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Image(systemName: "chevron.down")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .rotationEffect(.degrees(showsBannerDetail ? 180 : 0))
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .contentShape(Rectangle())
            .onTapGesture {
                withAnimation(.easeInOut(duration: 0.18)) { showsBannerDetail.toggle() }
            }

            if showsBannerDetail { coverageDetail.padding(.horizontal, 12).padding(.bottom, 10) }
        }
        // The card draws the ONLY background here — nothing is nested inside a
        // second surface.
        .background { BackupHealthCardBackground(accentColor: .orange) }
        .accessibilityElement(children: .contain)
    }

    private var coverageDetail: some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(warnings) { warning in
                VStack(alignment: .leading, spacing: 1) {
                    Text(warning.destinationName)
                        .font(.caption.weight(.semibold))
                    Text(warning.message)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(.top, 2)
        .transition(.opacity.combined(with: .move(edge: .top)))
    }

    private var coverageHeadline: String {
        if warnings.count == 1, let only = warnings.first {
            return "\(only.destinationName): \(only.message)"
        }
        return "Nothing protecting this folder can fully answer for this moment"
    }

    /// The QUIET form. One line, tertiary, at the bottom of the window, stating
    /// only how many destinations fall short — the sentences are behind the
    /// pointer and one click. This is what replaced the stack of orange
    /// paragraphs, and the reason it is allowed to be this small is that the
    /// answer above it is coming from a destination that CAN reach the instant.
    @ViewBuilder
    private var coverageFootnote: some View {
        if !warnings.isEmpty && !answerIsUnreliable {
            let consulted = listing?.consultedDestinations.count ?? warnings.count
            Button {
                showsFootnoteDetail.toggle()
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: "info.circle")
                        .font(.caption2)
                    Text("\(warnings.count) of \(consulted) destinations can't answer for this moment")
                        .font(.caption2)
                        .lineLimit(1)
                }
                .foregroundStyle(.secondary)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(warnings.map { "\($0.destinationName): \($0.message)" }.joined(separator: "\n"))
            .popover(isPresented: $showsFootnoteDetail, arrowEdge: .top) {
                coverageDetail
                    .padding(12)
                    .frame(maxWidth: 380)
            }
        }
    }

    // MARK: Status bar

    private var statusBar: some View {
        HStack(spacing: 10) {
            coverageFootnote
            Spacer(minLength: 8)
            if let listing, listing.hasCatalogData {
                Text(itemSummary(listing))
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 6)
        .frame(minHeight: 24)
    }

    private func itemSummary(_ listing: UnifiedRecoveryListing) -> String {
        let deleted = listing.items.filter(\.isDeletedEverywhere).count
        var text = "\(listing.items.count) item\(listing.items.count == 1 ? "" : "s")"
        if deleted > 0 { text += " · \(deleted) deleted since this moment" }
        return text
    }

    // MARK: Content

    @ViewBuilder
    private var content: some View {
        if model.catalogUnavailable {
            // NOT an empty backup. The catalog is a cache and it failed to
            // open; saying "nothing found" here would be the exact lie this
            // subsystem exists to remove.
            ContentUnavailableView {
                Label("Backup index unavailable", systemImage: "lock.trianglebadge.exclamationmark")
            } description: {
                Text("Enter Space could not open its local backup index. This usually means the "
                     + "Keychain is locked — unlock the Mac and try again. Your backups themselves "
                     + "are unaffected.")
            } actions: {
                Button("Try Again") { model.loadRoots() }
                    .buttonStyle(.borderedProminent)
            }
        } else if model.roots == nil {
            ProgressView("Reading the backup index…")
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if model.loadTimedOut {
            // Checked BEFORE the empty case: a timeout leaves roots empty, and
            // telling someone with 1,500 catalogued runs that they have no
            // backups would be the worst possible thing to say here.
            ContentUnavailableView {
                Label("Couldn't read the backup index in time", systemImage: "clock.badge.exclamationmark")
            } description: {
                Text("Something the index needs is not answering — most often a network "
                     + "or external drive that is mounted but unreachable. Your backups "
                     + "are unaffected. Disconnecting that drive, or trying again, usually clears it.")
            } actions: {
                Button("Try Again") { model.loadRoots() }
                    .buttonStyle(.borderedProminent)
            }
        } else if model.roots?.isEmpty == true {
            ContentUnavailableView {
                Label("No catalogued backups yet", systemImage: "clock.badge.questionmark")
            } description: {
                Text("No backup run has recorded a manifest yet, so there is nothing to browse. "
                     + "Run a scheduled sync once and this fills in.")
            }
        } else if let listing {
            if !listing.hasCatalogData {
                ContentUnavailableView {
                    Label("Nothing catalogued here", systemImage: "questionmark.folder")
                } description: {
                    Text("No backup run covering this folder has been recorded. That is not the same "
                         + "as the folder being empty.")
                }
            } else if listing.items.isEmpty {
                ContentUnavailableView {
                    Label("Nothing here at this moment", systemImage: "clock.arrow.circlepath")
                } description: {
                    Text("This folder held nothing on "
                         + "\(model.asOf.formatted(date: .abbreviated, time: .shortened)). "
                         + "Try an earlier moment on the timeline.")
                }
            } else {
                itemList(listing)
            }
        } else if model.noDirectorySelected {
            ContentUnavailableView {
                Label("Nothing selected to browse", systemImage: "folder.badge.questionmark")
            } description: {
                Text("Enter Space couldn't work out which folder to show. Pick one from the "
                     + "menu above, or try again.")
            } actions: {
                Button("Try Again") { model.loadRoots() }
                    .buttonStyle(.borderedProminent)
            }
        } else if model.listingTimedOut {
            // The last unbounded spinner in this window now has an ending.
            ContentUnavailableView {
                Label("This folder is taking too long to read", systemImage: "clock.badge.exclamationmark")
            } description: {
                Text("The backup index couldn't answer for this folder in time. Your backups are "
                     + "unaffected — this is a local index read. Try again, or pick a different "
                     + "folder or moment.")
            } actions: {
                Button("Try Again") { model.refresh() }
                    .buttonStyle(.borderedProminent)
            }
        } else {
            ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func itemList(_ listing: UnifiedRecoveryListing) -> some View {
        List {
            ForEach(listing.items) { item in
                UnifiedRecoveryRow(
                    item: item,
                    isInspected: item.sourcePath == inspectedPath,
                    onOpen: {
                        inspectedPath = nil
                        model.open(directory: item.sourcePath)
                    },
                    onInspect: {
                        inspectedPath = (inspectedPath == item.sourcePath) ? nil : item.sourcePath
                    },
                    onRestore: { restoreTarget = item }
                )
                .listRowBackground(
                    item.sourcePath == inspectedPath
                        ? Color.accentColor.opacity(0.14)
                        : Color.clear
                )
            }
        }
        .listStyle(.inset)
    }
}

// MARK: - Row

/// One path in the folder being browsed.
///
/// WHAT THIS ROW DELIBERATELY DOES NOT SAY
/// ---------------------------------------
/// No destination dots. No "2 of 3". No star. No "Best copy: … — Same version
/// as the other copies (date)." Those were on every row of the first version,
/// and because they said the SAME thing on every row they carried almost no
/// per-row information while consuming most of the window. A person on this
/// screen is looking for a file; the differences between rows are the name, the
/// size and the date, and burying those under a destination report is how a
/// recovery screen becomes one nobody can scan.
///
/// The three things that DO survive on the row, and why each earns its place:
///   - "Deleted" — the row exists in no live tree at all, and finding something
///     you deleted is the single most common reason this window is open. It is
///     the one badge allowed to be loud.
///   - "Can't be recovered" — every copy is pruned or unknown. Discovering that
///     after choosing to restore is the worst possible place to discover it, so
///     it is stated before the choice rather than after.
///   - a small `questionmark.circle` when the recommended copy is `.uncertain`,
///     i.e. reconstructed ACROSS a gap in version history. That is a guess, and
///     a guess presented as a record is the exact failure this feature exists
///     to remove.
///   - a small `arrowshape.turn.up.left` when the row is an ALIAS — the same
///     item shown at a level it does not physically live at, the way Finder
///     shows Documents in the home folder while the bytes sit in iCloud Drive.
///     Finder badges its aliases and so does this, using the row's existing
///     small-glyph idiom rather than new chrome: a loud capsule would put it on
///     a par with "Deleted", and where a folder really lives is a footnote next
///     to whether it still exists. The tooltip names the real path, so the
///     illusion is never one the user cannot see through.
///
/// Everything else — which destinations hold it, `.inferred` provenance, the
/// ranking and its reasoning — is in `UnifiedRecoveryInspector`, one click
/// away, and in `UnifiedRestoreSheet` at the moment it actually decides
/// something. Demoted, never deleted.
struct UnifiedRecoveryRow: View {
    let item: UnifiedRecoveryItem
    let isInspected: Bool
    let onOpen: () -> Void
    let onInspect: () -> Void
    let onRestore: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: icon)
                .foregroundStyle(iconColor)
                .frame(width: 24)

            Text(item.displayName)
                .lineLimit(1)
                .truncationMode(.middle)

            if item.isAlias {
                Image(systemName: "arrowshape.turn.up.left")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                    // Prettied like every other path on this screen — a tooltip
                    // that spelled `com~apple~CloudDocs` while the breadcrumb
                    // two inches above said "iCloud Drive" would read as two
                    // different folders.
                    .help("Alias — the backed-up copy lives at "
                          + "\(RecoveryDisplayName.path(item.sourcePath)). "
                          + "Recovering from here recovers exactly that folder.")
            }

            if item.isDeletedEverywhere { badge("Deleted", tint: .red) }
            if item.isUnrecoverable { badge("Can't be recovered", tint: .orange) }
            if isUncertain {
                Image(systemName: "questionmark.circle")
                    .font(.caption)
                    .foregroundStyle(.orange)
                    .help("Enter Space can't confirm this one. A backup may have run without "
                          + "version history or missed recording a saved version, or not everything "
                          + "here has been checked. You can still try to recover it.")
            }

            Spacer(minLength: 8)

            if !item.isDirectory {
                Text(ByteCountFormatter.string(fromByteCount: item.displaySize, countStyle: .file))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .frame(width: 76, alignment: .trailing)
            }

            // No date on a folder: the reconstruction only knows the dates of
            // whichever files it happened to check inside it.
            Text(item.isDirectory ? "" : item.displayModTime.map(Self.format) ?? "—")
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
                .frame(width: 106, alignment: .trailing)

            Image(systemName: "chevron.right")
                .font(.caption)
                .foregroundStyle(.tertiary)
                .opacity(item.isDirectory ? 1 : 0)
        }
        .padding(.vertical, 4)
        // Pruned rows stay listed — "this existed and the bytes are gone" is a
        // real answer — but they read as inert. Same treatment as the
        // per-destination browser's unavailable rows.
        .opacity(item.isUnrecoverable ? 0.6 : 1)
        .contentShape(Rectangle())
        .onTapGesture {
            if item.isDirectory { onOpen() } else { onInspect() }
        }
        .contextMenu {
            if item.isDirectory { Button("Open", action: onOpen) }
            Button(isInspected ? "Hide Details" : "Show Details", action: onInspect)
            Button("Recover…", action: onRestore)
                .disabled(item.recommendation == nil)
        }
        .swipeActions(edge: .trailing) {
            Button("Recover", action: onRestore)
                .disabled(item.recommendation == nil)
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(Text(accessibilityLabel))
        .accessibilityAction(named: Text("Show where this can be recovered from"), onInspect)
    }

    /// Only `.uncertain`. `.inferred` is the resolver's SOUND rule — nothing
    /// displaced the file and version history was continuously on — so
    /// stamping it on the row would put a warning glyph on almost every line
    /// and teach the user to ignore all of them, including this one. It stays
    /// visible in the inspector and the restore sheet instead.
    private var isUncertain: Bool { item.recommendedCopy?.confidence == .uncertain }

    private func badge(_ text: String, tint: Color) -> some View {
        Text(text)
            .font(.caption2.weight(.semibold))
            .padding(.horizontal, 6)
            .padding(.vertical, 1)
            .background(Capsule().fill(tint.opacity(0.18)))
            .foregroundStyle(tint)
            .fixedSize(horizontal: true, vertical: false)
    }

    private var icon: String {
        if item.isDirectory { return "folder.fill" }
        if item.isUnrecoverable { return "exclamationmark.triangle" }
        if item.isDeletedEverywhere { return "trash" }
        return fileIcon
    }

    private var iconColor: Color {
        if item.isUnrecoverable { return .orange }
        if item.isDeletedEverywhere { return .red }
        return item.isDirectory ? .blue : .secondary
    }

    /// Same extension map as `VirtualFolderItemRow`, so a file looks the same
    /// in both browsers.
    private var fileIcon: String {
        switch (item.name as NSString).pathExtension.lowercased() {
        case "pdf": return "doc.fill"
        case "doc", "docx": return "doc.text.fill"
        case "xls", "xlsx": return "tablecells.fill"
        case "ppt", "pptx": return "rectangle.on.rectangle.fill"
        case "jpg", "jpeg", "png", "gif", "heic": return "photo.fill"
        case "mp4", "mov", "avi": return "film.fill"
        case "mp3", "wav", "aac", "m4a": return "music.note"
        case "zip", "tar", "gz", "7z": return "doc.zipper"
        case "txt", "md": return "doc.plaintext.fill"
        case "swift", "js", "py", "go", "rs": return "chevron.left.forwardslash.chevron.right"
        default: return "doc.fill"
        }
    }

    static func format(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.setLocalizedDateFormatFromTemplate("MMMdjmm")
        return formatter.string(from: date)
    }

    private var accessibilityLabel: String {
        var parts = [item.displayName]
        if item.isAlias { parts.append("alias") }
        if item.isDeletedEverywhere { parts.append("deleted since this moment") }
        if item.isUnrecoverable { parts.append("no destination can produce it") }
        if isUncertain { parts.append("reconstruction uncertain") }
        if !item.isDirectory {
            parts.append(ByteCountFormatter.string(fromByteCount: item.displaySize, countStyle: .file))
        }
        if let modTime = item.displayModTime { parts.append(Self.format(modTime)) }
        return parts.joined(separator: ", ")
    }
}

// MARK: - Inspector

/// Everything the old row shouted, on demand, for the ONE row the user asked
/// about.
///
/// This is the honest home for provenance. Confidence is not decoration: an
/// `.inferred` copy is the resolver reasoning "nothing displaced this, so it is
/// unchanged", and an `.uncertain` one is that same reasoning across a window
/// where version history was off. Both are stated here, per destination,
/// alongside which copy the ranking picked and the sentences supporting it —
/// so the concept survives at full strength without being stamped on every line
/// of a list somebody is trying to scan.
struct UnifiedRecoveryInspector: View {

    let item: UnifiedRecoveryItem
    let asOf: Date
    let onRestore: () -> Void
    let onClose: () -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            VStack(alignment: .leading, spacing: 5) {
                Text(item.displayName)
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(1)
                    .truncationMode(.middle)

                // An alias's real home, stated the moment the user asks for
                // detail. The row's glyph says "this is not where it lives";
                // this says where it does.
                if item.isAlias {
                    Text("Alias — backed up at \(RecoveryDisplayName.path(item.sourcePath))")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }

                if item.copies.isEmpty && item.partialProtectors.isEmpty {
                    Text("No destination holds this path at this moment.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                ForEach(item.copies) { copy in
                    line(color: stateColor(copy.state), filled: true,
                         name: copy.destinationName,
                         isRecommended: copy.syncID == item.recommendation?.syncID,
                         text: detailText(copy))
                }

                // Listed, never hidden: "Fortified doesn't have it" is a
                // materially different answer from "it isn't backed up".
                ForEach(item.absentFrom) { destination in
                    line(color: .secondary, filled: false, name: destination.syncName,
                         isRecommended: false, text: "nothing recorded here at this moment")
                }

                ForEach(item.partialProtectors) { destination in
                    line(color: .blue, filled: false, name: destination.syncName,
                         isRecommended: false, text: "protects only part of this folder")
                }

                if let recommendation = item.recommendation, !recommendation.reasons.isEmpty {
                    Text("Best copy: \(recommendation.destinationName) — "
                         + recommendation.reasons.joined(separator: " "))
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            VStack(alignment: .trailing, spacing: 8) {
                Button(action: onClose) {
                    Image(systemName: "xmark")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .padding(4)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Close details")

                Button(action: onRestore) {
                    Text("Recover…")
                        .font(.caption.weight(.medium))
                        .padding(.horizontal, 14)
                        .padding(.vertical, 5)
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .glassEffect(.regular, in: .capsule)
                .disabled(item.recommendation == nil)
                .opacity(item.recommendation == nil ? 0.4 : 1)
                .help(item.recommendation == nil
                      ? "Enter Space knows this existed, but no destination can produce it."
                      : "Choose which destination to recover from")
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .contain)
    }

    private func line(color: Color, filled: Bool, name: String,
                      isRecommended: Bool, text: String) -> some View {
        HStack(alignment: .top, spacing: 6) {
            Group {
                if filled {
                    Circle().fill(color)
                } else {
                    Circle().strokeBorder(color.opacity(0.5), lineWidth: 1)
                }
            }
            .frame(width: 6, height: 6)
            .padding(.top, 4)
            .accessibilityHidden(true)

            if isRecommended {
                Image(systemName: "star.fill")
                    .font(.system(size: 8))
                    .foregroundStyle(Color.accentColor)
                    .padding(.top, 3)
            }

            Text(name)
                .font(.caption.weight(isRecommended ? .semibold : .regular))
                .lineLimit(1)

            Text(text)
                .font(.caption2)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            Spacer(minLength: 0)
        }
    }

    private func detailText(_ copy: UnifiedRecoveryCopy) -> String {
        var parts = [copy.stateDescription]
        // The qualifier travels with the copy it qualifies. Dropping it here
        // would leave the ranking's own reasoning as the only place a guess is
        // distinguished from a record.
        if let note = copy.confidenceNote { parts.append(note) }
        if !copy.isDirectory {
            parts.append(ByteCountFormatter.string(fromByteCount: copy.size, countStyle: .file))
        }
        parts.append(copy.modTime.formatted(date: .abbreviated, time: .shortened))
        return parts.joined(separator: " · ")
    }

    private func stateColor(_ state: ResolvedItem.State) -> Color {
        switch state {
        case .unchangedSince, .modifiedSince: return .green
        case .deletedSince: return .red
        case .prunedUnavailable, .unknown: return .orange
        }
    }
}

// MARK: - Restore

/// Pick WHICH destination to restore from, see the plan, then move bytes.
///
/// THIS is where destination choice belongs, and the only place it belongs.
/// While browsing, "which of my three copies would this come from" is noise —
/// the user is looking for a file. At the moment they have chosen one and are
/// about to move bytes it becomes the whole question, and it is asked here with
/// the ranking's reasoning attached: the choice defaults to the recommendation
/// but is never forced, because the user may know something the ranking does
/// not (a remote that is metered, a drive about to be returned). The
/// `RestorePlan` — including its `unavailable` list — is on screen before the
/// button does anything, because a restore that silently skips files is the
/// failure this whole subsystem exists to eliminate.
struct UnifiedRestoreSheet: View {

    let item: UnifiedRecoveryItem
    let asOf: Date

    @Environment(\.dismiss) private var dismiss

    @State private var chosenSyncID: UUID?
    @State private var plans: [UUID: RestorePlan] = [:]
    @State private var isPlanning = true
    @State private var destinationRoot: String = UnifiedRestoreSheet.defaultRestoreRoot()
    @State private var isRestoring = false
    @State private var progressLabel: String = ""
    @State private var progressDone = 0
    @State private var progressTotal = 0
    @State private var result: RestoreExecutionResult?

    private var chosenPlan: RestorePlan? {
        chosenSyncID.flatMap { plans[$0] }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            headerBar
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    destinationChooser
                    planSection
                    targetSection
                    if let result { resultSection(result) }
                }
                .padding(16)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            Divider()
            footer
        }
        .frame(minWidth: 560, minHeight: 520)
        .task { await buildPlans() }
    }

    private var headerBar: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text("Recover “\(item.displayName)”")
                .font(.headline)
            Text("As it was on \(asOf.formatted(date: .abbreviated, time: .shortened))")
                .font(.caption)
                .foregroundStyle(.secondary)
            // Finder's name for the container, on the real path. The plan below
            // is built from `item.sourcePath` itself, untouched — this line is
            // the only thing that is prettied, and only because
            // `com~apple~CloudDocs` tells the user nothing about which folder
            // they are about to get back.
            Text(RecoveryDisplayName.path(item.sourcePath))
                .font(.caption2.monospaced())
                .foregroundStyle(.tertiary)
                .lineLimit(1)
                .truncationMode(.head)
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    // MARK: Which destination

    private var destinationChooser: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Recover from")
                .font(.subheadline.weight(.semibold))

            ForEach(item.copies) { copy in
                let isRecommended = copy.syncID == item.recommendation?.syncID
                Button {
                    chosenSyncID = copy.syncID
                } label: {
                    HStack(alignment: .top, spacing: 10) {
                        Image(systemName: copy.syncID == chosenSyncID
                              ? "largecircle.fill.circle" : "circle")
                            .foregroundStyle(copy.syncID == chosenSyncID ? Color.accentColor : .secondary)
                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 6) {
                                Text(copy.destinationName).font(.callout.weight(.medium))
                                if isRecommended {
                                    Text("Recommended")
                                        .font(.caption2.weight(.semibold))
                                        .padding(.horizontal, 6).padding(.vertical, 1)
                                        .background(Capsule().fill(Color.accentColor.opacity(0.18)))
                                        .foregroundStyle(Color.accentColor)
                                }
                                if !copy.isRestorable {
                                    Text("Cannot produce bytes")
                                        .font(.caption2.weight(.semibold))
                                        .padding(.horizontal, 6).padding(.vertical, 1)
                                        .background(Capsule().fill(Color.orange.opacity(0.18)))
                                        .foregroundStyle(.orange)
                                }
                            }
                            Text("\(copy.stateDescription)"
                                 + (copy.confidenceNote.map { " · \($0)" } ?? "")
                                 + " · \(ByteCountFormatter.string(fromByteCount: copy.size, countStyle: .file))"
                                 + " · \(copy.modTime.formatted(date: .abbreviated, time: .shortened))")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            if let reason = reasonLine(for: copy, isRecommended: isRecommended) {
                                Text(reason)
                                    .font(.caption2)
                                    .foregroundStyle(.tertiary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(isRestoring)
            }

            // Destinations that protect the folder but had nothing at this
            // instant. Listed, not hidden: "Fortified doesn't have it" is a
            // materially different answer from "it isn't backed up".
            ForEach(item.absentFrom) { destination in
                Text("\(destination.syncName) — nothing recorded for this path at this moment"
                     + (destination.coverage.reaches(back: asOf)
                        ? "." : " (its history only goes back to "
                        + "\(RecoveryDestinationCoverage.format(destination.coverage.earliestRunAt ?? asOf)))."))
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    /// The exposed reasoning. The winner gets the supporting sentences; every
    /// other copy gets the concrete rung it lost on.
    private func reasonLine(for copy: UnifiedRecoveryCopy, isRecommended: Bool) -> String? {
        guard let recommendation = item.recommendation else { return nil }
        if isRecommended { return recommendation.reasons.joined(separator: " ") }
        return recommendation.rejections.first { $0.syncID == copy.syncID }?.reason
    }

    // MARK: The plan

    @ViewBuilder
    private var planSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("What this will do")
                .font(.subheadline.weight(.semibold))

            if isPlanning {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("Working out exactly which files come back…")
                        .font(.caption).foregroundStyle(.secondary)
                }
            } else if let plan = chosenPlan {
                Text("\(plan.steps.count) file\(plan.steps.count == 1 ? "" : "s"), "
                     + "\(ByteCountFormatter.string(fromByteCount: plan.totalBytes, countStyle: .file))")
                    .font(.callout)

                if plan.steps.isEmpty {
                    Text("This destination has no bytes to give for this path at this moment.")
                        .font(.caption).foregroundStyle(.orange)
                }

                // MANDATORY. A restore that silently skips files is the exact
                // failure this subsystem exists to eliminate, so the skips are
                // shown BEFORE the button, not in the summary afterwards.
                if !plan.unavailable.isEmpty {
                    VStack(alignment: .leading, spacing: 3) {
                        Label("\(plan.unavailable.count) file\(plan.unavailable.count == 1 ? "" : "s") "
                              + "existed then but cannot be recovered from here",
                              systemImage: "exclamationmark.triangle")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.orange)
                        ForEach(plan.unavailable.prefix(8), id: \.path) { entry in
                            VStack(alignment: .leading, spacing: 0) {
                                Text(entry.path)
                                    .font(.caption2.monospaced())
                                    .lineLimit(1).truncationMode(.middle)
                                Text(entry.reason)
                                    .font(.caption2).foregroundStyle(.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                        if plan.unavailable.count > 8 {
                            Text("…and \(plan.unavailable.count - 8) more.")
                                .font(.caption2).foregroundStyle(.secondary)
                        }
                    }
                    .padding(.top, 2)
                }
            } else {
                Text("Choose a destination above to see what it can give back.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    // MARK: Where it lands

    private var targetSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Restore into")
                .font(.subheadline.weight(.semibold))
            HStack(spacing: 8) {
                TextField("Folder", text: $destinationRoot)
                    .textFieldStyle(.roundedBorder)
                    .disabled(isRestoring)
                #if os(macOS)
                Button("Choose…") { chooseFolder() }
                    .disabled(isRestoring)
                #endif
            }
            Text("Files are written under this folder with their original tree shape. Nothing at the "
                 + "original location is touched, so a recovery can never overwrite something you "
                 + "still wanted.")
                .font(.caption2)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    #if os(macOS)
    private func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = "Choose"
        if panel.runModal() == .OK, let url = panel.url {
            destinationRoot = url.path
        }
    }
    #endif

    // MARK: Result

    private func resultSection(_ result: RestoreExecutionResult) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Label(result.summary,
                  systemImage: result.isFullySuccessful ? "checkmark.circle" : "exclamationmark.triangle")
                .font(.callout.weight(.medium))
                .foregroundStyle(result.isFullySuccessful ? Color.green : Color.orange)
            if !result.unverifiable.isEmpty {
                Text("\(result.unverifiable.count) file(s) could not be checked — the destination "
                     + "offers no hash to compare against. That is normal for encrypted remotes.")
                    .font(.caption2).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            ForEach(result.failed.prefix(6), id: \.path) { failure in
                Text("\(failure.path): \(failure.reason)")
                    .font(.caption2).foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    // MARK: Footer

    private var footer: some View {
        HStack(spacing: 10) {
            if isRestoring {
                ProgressView(value: Double(progressDone), total: Double(max(progressTotal, 1)))
                    .frame(maxWidth: 200)
                Text(progressLabel).font(.caption).foregroundStyle(.secondary)
                    .lineLimit(1).truncationMode(.middle)
            }
            Spacer()
            Button(result == nil ? "Cancel" : "Done") { dismiss() }
                .keyboardShortcut(.cancelAction)
            Button("Recover") {
                Task { await performRestore() }
            }
            .keyboardShortcut(.defaultAction)
            .buttonStyle(.borderedProminent)
            .disabled(isRestoring || result != nil || chosenPlan == nil
                      || chosenPlan?.steps.isEmpty == true
                      || destinationRoot.trimmingCharacters(in: .whitespaces).isEmpty)
        }
        .padding(16)
    }

    // MARK: Work

    private func buildPlans() async {
        guard let catalog = BackupRunRecorder.catalog() else {
            isPlanning = false
            return
        }
        let path = item.sourcePath
        let instant = asOf
        let recursive = item.isDirectory
        let built = await Task.detached(priority: .userInitiated) {
            // The destination is consulted where its catalogued picture is
            // incomplete, so the plan covers files the catalog never recorded.
            let live = await UnifiedTimePortalModel.liveObservations(
                catalog: catalog, sourcePath: path, isDirectory: recursive)
            return UnifiedTimePortalModel.plans(catalog: catalog, sourcePath: path,
                                                asOf: instant, recursive: recursive, live: live)
        }.value
        plans = built
        // Default to the recommendation, but only ever as a DEFAULT — the radio
        // list above lets the user override it with the reasoning in view.
        chosenSyncID = item.recommendation?.syncID ?? item.copies.first?.syncID
        isPlanning = false
    }

    private func performRestore() async {
        guard let plan = chosenPlan else { return }
        isRestoring = true
        progressDone = 0
        progressTotal = plan.steps.count
        let rootFs = TimePortalFs.make(remote: nil, path: destinationRoot)

        let outcome = await RestoreService.shared.execute(
            plan: plan, destinationRootFs: rootFs, verify: true
        ) { done, total, label in
            progressDone = done
            progressTotal = total
            progressLabel = "Restoring \(label)…"
        }

        isRestoring = false
        result = outcome
    }

    /// A folder that always exists and is never the original location. Restores
    /// land beside your data, never on top of it.
    static func defaultRestoreRoot() -> String {
        let base = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory())
        return base.appendingPathComponent("Enter Space Recovered", isDirectory: true).path
    }
}
