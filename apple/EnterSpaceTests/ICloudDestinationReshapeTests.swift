//
//  ICloudDestinationReshapeTests.swift
//  EnterSpaceTests
//
//  Reshaping a SEEDED iCloud destination so the two-job split can be merged.
//
//  The fixtures are the shapes on the machine that motivated the change — five
//  destinations, each with a narrow `com~apple~CloudDocs` job at `<dest>` and
//  an app-data job at `<dest>/Apps`:
//
//      PCloud Syncs:iCloud Drive       + PCloud Syncs:iCloud Drive/Apps
//      Fortified:Backup/iCloud Drive   + Fortified:Backup/iCloud Drive/Apps
//      Stronghold:Backup/iCloud Drive  + Stronghold:Backup/iCloud Drive/Apps
//
//  Two of these tests matter more than the rest:
//
//  `testOrderingIsSoundForEveryRealWorldShape` — the ONE bug this subsystem can
//  produce that no error message anywhere would surface is a promotion that
//  runs before a demotion, so an app container gets swept into
//  `com~apple~CloudDocs` behind it and is silently filed as iCloud Drive
//  content. There is no error, no failed verification, and no way to tell
//  afterwards. It has to be caught here or not at all.
//
//  `testEveryRefusalLeavesTheDestinationAlone` — every refusal path must emit
//  ZERO operations. A refusal that still returned work to do would be worse
//  than no refusal at all, because the plan text says nothing will change.
//
//  `testShallowObservationPlansIdenticallyToTheDeepOne` — the probe stopped
//  walking these trees recursively and now reads two directory levels, because
//  the deep walk cost minutes per destination for information no decision used.
//  That claim is only worth as much as its proof, so EVERY fixture in this file
//  is planned both ways and the two plans are required to agree on every
//  refusal and every operation. Sizes are the one permitted difference, and
//  they are permitted because an unmeasured size renders as "size not measured"
//  rather than as zero.
//

import XCTest
@testable import EnterSpace

final class ICloudDestinationReshapeTests: XCTestCase {

    private typealias Reshape = ICloudDestinationReshape
    private typealias Entry = ICloudDestinationReshape.RemoteEntry

    private let home = URL(fileURLWithPath: "/Users/blaine")
    private let homeBookmark = Data("mobile-documents-bookmark".utf8)
    private let cloudDocsBookmark = Data("clouddocs-bookmark".utf8)

    private var cloudDocsURL: URL {
        home.appendingPathComponent("Library/Mobile Documents/com~apple~CloudDocs")
    }
    private var mobileDocumentsURL: URL {
        ICloudDriveBackupTemplate.mobileDocumentsURL(homeURL: home)
    }

    // MARK: - Fixtures: sync pairs

    private func primary(remote: String, destination: String, hasRun: Bool = true) -> ScheduledSync {
        var sync = ICloudDriveBackupTemplate.make(
            sourceICloudURL: cloudDocsURL,
            sourceBookmarkData: cloudDocsBookmark,
            destinationRemote: remote,
            destinationPath: destination
        )
        if hasRun {
            sync.lastRunDate = Date(timeIntervalSince1970: 1_750_000_000)
            sync.lastRunStatus = .completed
        }
        return sync
    }

    private func companion(to parent: ScheduledSync, hasRun: Bool = true) -> ScheduledSync {
        var sync = ICloudDriveBackupTemplate.makeAppContainersSync(
            mobileDocumentsURL: mobileDocumentsURL,
            sourceBookmarkData: homeBookmark,
            destinationRemote: parent.destinationRemote,
            destinationPath: parent.destinationPath
        )
        sync.name = "\(parent.name) — App Data"
        if hasRun {
            sync.lastRunDate = Date(timeIntervalSince1970: 1_750_000_100)
            sync.lastRunStatus = .completed
        }
        return sync
    }

    /// The three shapes named in the file header, all long since seeded.
    private static let realWorldShapes: [(remote: String, destination: String)] = [
        ("PCloud Syncs", "iCloud Drive"),
        ("Fortified", "Backup/iCloud Drive"),
        ("Stronghold", "Backup/iCloud Drive"),
    ]

    private func realWorldSyncs() -> [ScheduledSync] {
        Self.realWorldShapes.flatMap { shape -> [ScheduledSync] in
            let parent = primary(remote: shape.remote, destination: shape.destination)
            return [parent, companion(to: parent)]
        }
    }

    // MARK: - Fixtures: destination trees

    /// A destination in the OLD two-job shape: CloudDocs content loose at
    /// `<dest>`, app containers under `<dest>/Apps`.
    ///
    /// Paths are relative to `<dest>`, exactly as
    /// `listBackupContentsChecked` reports them.
    private func seededTree() -> [Entry] {
        [
            Entry(path: "Documents", isDirectory: true),
            Entry(path: "Documents/Taxes", isDirectory: true),
            Entry(path: "Documents/Taxes/2024.pdf", isDirectory: false, size: 2_000_000),
            Entry(path: "Documents/notes.md", isDirectory: false, size: 4_096),
            Entry(path: "Desktop", isDirectory: true),
            Entry(path: "Desktop/shot.png", isDirectory: false, size: 900_000),
            Entry(path: "readme.txt", isDirectory: false, size: 512),
            Entry(path: "Apps", isDirectory: true),
            Entry(path: "Apps/iCloud~com~blainemiller~Ari", isDirectory: true),
            Entry(path: "Apps/iCloud~com~blainemiller~Ari/db.sqlite", isDirectory: false, size: 10_000_000),
            Entry(path: "Apps/com~apple~Pages", isDirectory: true),
            Entry(path: "Apps/com~apple~Pages/Letter.pages", isDirectory: false, size: 30_000),
        ]
    }

    /// The same destination after a completed reshape.
    private func reshapedTree() -> [Entry] {
        [
            Entry(path: "com~apple~CloudDocs", isDirectory: true),
            Entry(path: "com~apple~CloudDocs/Documents", isDirectory: true),
            Entry(path: "com~apple~CloudDocs/Documents/Taxes/2024.pdf", isDirectory: false, size: 2_000_000),
            Entry(path: "com~apple~CloudDocs/Desktop/shot.png", isDirectory: false, size: 900_000),
            Entry(path: "com~apple~CloudDocs/readme.txt", isDirectory: false, size: 512),
            Entry(path: "iCloud~com~blainemiller~Ari", isDirectory: true),
            Entry(path: "iCloud~com~blainemiller~Ari/db.sqlite", isDirectory: false, size: 10_000_000),
            Entry(path: "com~apple~Pages", isDirectory: true),
            Entry(path: "com~apple~Pages/Letter.pages", isDirectory: false, size: 30_000),
        ]
    }

    private func layout(
        remote: String = "PCloud Syncs",
        destination: String = "iCloud Drive",
        backend: String = "pcloud",
        entries: [Entry],
        complete: Bool = true
    ) -> ICloudDestinationReshape.DestinationLayout {
        Reshape.makeLayout(
            remote: remote,
            destinationPath: destination,
            backendType: backend,
            entries: entries,
            listingComplete: complete
        )
    }

    private func reasons(_ plan: ICloudDestinationReshape.Plan) -> String {
        plan.refusals.map(\.explanation).joined(separator: " / ")
    }

    // MARK: - Fixtures: the SHALLOW observation the probe actually makes

    /// Project a whole-tree fixture down to the ONE-LEVEL listing rclone would
    /// return for `prefix`, which is what `DirectRcloneInterface.listFiles`
    /// hands the probe.
    ///
    /// A name is reported as a directory when the backend's own row says so OR
    /// when it has descendants — the two ways a real listing can know. Sizes on
    /// directory rows are dropped, because rclone reports 0 or -1 there and
    /// never a subtree total; that is precisely the information the shallow
    /// probe does not have and must not pretend to.
    private func oneLevel(_ entries: [Entry], under prefix: String) -> [Reshape.DirectoryEntry] {
        let base = prefix.isEmpty
            ? []
            : prefix.components(separatedBy: "/").filter { !$0.isEmpty }
        var order: [String] = []
        var isDirectory: [String: Bool] = [:]
        var size: [String: Int64] = [:]

        for entry in entries {
            let parts = entry.path
                .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
                .components(separatedBy: "/")
                .filter { !$0.isEmpty }
            guard parts.count > base.count, Array(parts.prefix(base.count)) == base else { continue }
            let name = parts[base.count]
            let hasDescendants = parts.count > base.count + 1
            if isDirectory[name] == nil {
                order.append(name)
                isDirectory[name] = hasDescendants || entry.isDirectory
                size[name] = hasDescendants ? 0 : entry.size
            } else if hasDescendants {
                isDirectory[name] = true
            } else if entry.isDirectory {
                isDirectory[name] = true
            } else {
                size[name] = entry.size
            }
        }

        return order.map { name in
            let directory = isDirectory[name] ?? false
            return Reshape.DirectoryEntry(name: name, isDirectory: directory,
                                          size: directory ? 0 : (size[name] ?? 0))
        }
    }

    /// The layout the probe builds: one listing of `<dest>`, and one of
    /// `<dest>/Apps` ONLY when the first says `Apps` is a directory. Mirrors
    /// `ICloudReshapeRunner.probePlan` exactly — if the two ever diverge this
    /// helper is lying and the comparison tests below are worthless.
    private func shallowLayout(
        remote: String = "PCloud Syncs",
        destination: String = "iCloud Drive",
        backend: String = "pcloud",
        entries: [Entry],
        complete: Bool = true
    ) -> ICloudDestinationReshape.DestinationLayout {
        let root = oneLevel(entries, under: "")
        let appsRow = root.first { $0.name == Reshape.appsFolderName }
        let apps = appsRow?.isDirectory == true ? oneLevel(entries, under: Reshape.appsFolderName) : nil
        return Reshape.makeShallowLayout(
            remote: remote,
            destinationPath: destination,
            backendType: backend,
            rootEntries: root,
            appsEntries: apps,
            listingComplete: complete
        )
    }

    /// Everything about a plan EXCEPT what it costs. Two plans that agree here
    /// do the same thing to the destination, in the same order, or refuse for
    /// the same reasons.
    private func decisions(_ plan: ICloudDestinationReshape.Plan) -> String {
        var parts = [
            "refusals=\(plan.refusals.map { "\($0)" }.sorted().joined(separator: ","))",
            "reshaped=\(plan.alreadyReshaped)",
            "resumed=\(plan.resumed)",
            "done=\(plan.alreadyDoneCount)",
            "left=\(plan.leftInPlace.joined(separator: ","))",
        ]
        parts += plan.operations.map {
            "\($0.kind.rawValue):\($0.id)|\($0.sourcePath)>\($0.targetPath ?? "-")|dir=\($0.isDirectory)"
        }
        return parts.joined(separator: "\n")
    }

    // MARK: - A clean reshape

    func testCleanReshapePlanForPCloudSyncs() {
        let plan = Reshape.plan(layout: layout(entries: seededTree()))

        XCTAssertTrue(plan.refusals.isEmpty, "Unexpected refusal: \(reasons(plan))")
        XCTAssertFalse(plan.alreadyReshaped)
        XCTAssertTrue(plan.willRun)
        XCTAssertEqual(plan.capability, .serverSideRename)

        let kinds = plan.operations.map(\.kind)
        XCTAssertEqual(kinds.first, .createCloudDocsFolder)
        XCTAssertEqual(kinds.last, .removeAppsFolder)
        // Three CloudDocs children (Desktop, Documents, readme.txt) demoted,
        // two containers promoted.
        XCTAssertEqual(kinds.filter { $0 == .demote }.count, 3)
        XCTAssertEqual(kinds.filter { $0 == .promote }.count, 2)
        XCTAssertEqual(plan.moveCount, 5)

        // Every path is remote-relative and rooted at the destination.
        for operation in plan.operations {
            XCTAssertFalse(operation.sourcePath.hasPrefix("/"), operation.sourcePath)
            XCTAssertTrue(operation.sourcePath.hasPrefix("iCloud Drive"), operation.sourcePath)
        }

        let demoted = plan.operations.filter { $0.kind == .demote }
        XCTAssertEqual(
            Set(demoted.map(\.targetPath)),
            ["iCloud Drive/com~apple~CloudDocs/Desktop",
             "iCloud Drive/com~apple~CloudDocs/Documents",
             "iCloud Drive/com~apple~CloudDocs/readme.txt"]
        )
        let promoted = plan.operations.filter { $0.kind == .promote }
        XCTAssertEqual(
            Set(promoted.map(\.targetPath)),
            ["iCloud Drive/iCloud~com~blainemiller~Ari", "iCloud Drive/com~apple~Pages"]
        )
        XCTAssertEqual(Set(promoted.map(\.sourcePath)),
                       ["iCloud Drive/Apps/iCloud~com~blainemiller~Ari",
                        "iCloud Drive/Apps/com~apple~Pages"])
    }

    func testPlanRollsUpFilesAndBytesPerSubtree() {
        let plan = Reshape.plan(layout: layout(entries: seededTree()))

        // Every leaf in the tree, once — nothing double-counted through the
        // directory entries, nothing dropped.
        XCTAssertEqual(plan.totalFiles, 6)
        XCTAssertEqual(plan.totalBytes, 2_000_000 + 4_096 + 900_000 + 512 + 10_000_000 + 30_000)

        let documents = plan.operations.first { $0.sourcePath.hasSuffix("/Documents") }
        XCTAssertEqual(documents?.fileCount, 2)
        XCTAssertEqual(documents?.byteCount, 2_004_096)
        XCTAssertEqual(documents?.isDirectory, true)

        let loose = plan.operations.first { $0.sourcePath.hasSuffix("/readme.txt") }
        XCTAssertEqual(loose?.isDirectory, false, "A loose file at the root of iCloud Drive is CloudDocs content")
        XCTAssertEqual(loose?.fileCount, 1)
    }

    func testNestedDestinationPathsKeepTheirPrefix() {
        for shape in Self.realWorldShapes {
            let plan = Reshape.plan(layout: layout(
                remote: shape.remote, destination: shape.destination, entries: seededTree()
            ))
            XCTAssertTrue(plan.refusals.isEmpty, "\(shape.remote): \(reasons(plan))")
            XCTAssertEqual(plan.destinationKey, "\(shape.remote):\(shape.destination)")
            for operation in plan.operations {
                XCTAssertTrue(operation.sourcePath.hasPrefix(shape.destination + "/")
                              || operation.sourcePath == shape.destination,
                              "\(shape.remote) — \(operation.sourcePath)")
            }
            XCTAssertEqual(
                plan.operations.first?.targetPath,
                "\(shape.destination)/com~apple~CloudDocs"
            )
        }
    }

    func testDestinationAtRemoteRootDoesNotGainALeadingSlash() {
        let plan = Reshape.plan(layout: layout(destination: "", entries: seededTree()))
        XCTAssertTrue(plan.refusals.isEmpty, reasons(plan))
        XCTAssertEqual(plan.operations.first?.targetPath, "com~apple~CloudDocs")
        for operation in plan.operations {
            XCTAssertFalse(operation.sourcePath.hasPrefix("/"), operation.sourcePath)
            XCTAssertFalse((operation.targetPath ?? "").hasPrefix("/"), operation.targetPath ?? "")
        }
    }

    // MARK: - Ordering: the invariant that has no error message

    func testOrderingIsSoundForEveryRealWorldShape() {
        for shape in Self.realWorldShapes {
            let plan = Reshape.plan(layout: layout(
                remote: shape.remote, destination: shape.destination, entries: seededTree()
            ))
            XCTAssertEqual(Reshape.validateOrdering(plan), [], "\(shape.remote)")

            // Restated directly, so this test still fails if validateOrdering
            // itself is weakened: every demote strictly precedes every promote.
            let kinds = plan.operations.map(\.kind)
            let lastDemote = kinds.lastIndex(of: .demote) ?? -1
            let firstPromote = kinds.firstIndex(of: .promote) ?? Int.max
            XCTAssertLessThan(lastDemote, firstPromote,
                              "\(shape.remote): a promoted container would be swept into com~apple~CloudDocs")
        }
    }

    func testOrderingValidatorCatchesAScrambledPlan() {
        var plan = Reshape.plan(layout: layout(entries: seededTree()))
        // Move the first promote to the front, ahead of every demote — the
        // exact mistake that loses data silently.
        guard let promoteIndex = plan.operations.firstIndex(where: { $0.kind == .promote }) else {
            return XCTFail("fixture has no promote")
        }
        let promote = plan.operations.remove(at: promoteIndex)
        plan.operations.insert(promote, at: 0)

        let problems = Reshape.validateOrdering(plan)
        XCTAssertFalse(problems.isEmpty)
        XCTAssertTrue(problems.contains { $0.contains("swept into") }, "\(problems)")
    }

    func testNoStepDestroysDataThatALaterStepNeeds() {
        let plan = Reshape.plan(layout: layout(entries: seededTree()))
        let sources = plan.operations.map(\.sourcePath)

        // A step consumes its source. So no earlier step's source may CONTAIN a
        // later step's source — that would mean the later step reads from a
        // path the earlier one already moved or removed. This is what puts the
        // `Apps` rmdir after every promotion out of it.
        for (i, earlier) in sources.enumerated() {
            for later in sources[(i + 1)...] {
                XCTAssertFalse(later == earlier || later.hasPrefix(earlier + "/"),
                               "step \(i) consumes ‘\(earlier)’, which step for ‘\(later)’ still needs")
            }
        }

        // Nothing is both moved from and moved to, and no target is written
        // twice — either would be one step landing on another's result.
        var produced = Set<String>()
        for operation in plan.operations where operation.kind == .demote || operation.kind == .promote {
            guard let target = operation.targetPath else { continue }
            XCTAssertTrue(produced.insert(target).inserted, "\(target) is written twice")
        }
        XCTAssertTrue(produced.intersection(Set(sources)).isEmpty)
        XCTAssertEqual(Reshape.validateOrdering(plan), [])
    }

    // MARK: - Idempotence

    func testReplanningAReshapedDestinationIsANoOp() {
        let plan = Reshape.plan(layout: layout(entries: reshapedTree()))
        XCTAssertTrue(plan.alreadyReshaped)
        XCTAssertTrue(plan.isNoOp)
        XCTAssertEqual(plan.operations, [])
        XCTAssertTrue(plan.refusals.isEmpty, reasons(plan))
        XCTAssertFalse(plan.willRun, "A finished reshape must not be runnable again")
    }

    func testAReshapedDestinationStaysANoOpEvenWithAFinishedJournal() {
        var journal = Reshape.Journal(destinationKey: "PCloud Syncs:iCloud Drive")
        journal.createdCloudDocsFolder = true
        journal.finishedAt = Date()

        let plan = Reshape.plan(layout: layout(entries: reshapedTree()), journal: journal)
        XCTAssertTrue(plan.alreadyReshaped)
        XCTAssertTrue(plan.isNoOp)
    }

    // MARK: - Resume from partial

    /// Interrupted after `Documents` was demoted and nothing else.
    private func halfDemotedTree() -> [Entry] {
        [
            Entry(path: "com~apple~CloudDocs", isDirectory: true),
            Entry(path: "com~apple~CloudDocs/Documents/Taxes/2024.pdf", isDirectory: false, size: 2_000_000),
            Entry(path: "com~apple~CloudDocs/Documents/notes.md", isDirectory: false, size: 4_096),
            Entry(path: "Desktop", isDirectory: true),
            Entry(path: "Desktop/shot.png", isDirectory: false, size: 900_000),
            Entry(path: "readme.txt", isDirectory: false, size: 512),
            Entry(path: "Apps", isDirectory: true),
            Entry(path: "Apps/iCloud~com~blainemiller~Ari/db.sqlite", isDirectory: false, size: 10_000_000),
            Entry(path: "Apps/com~apple~Pages/Letter.pages", isDirectory: false, size: 30_000),
        ]
    }

    private func resumeJournal(demoted: [String] = ["Documents"]) -> ICloudDestinationReshape.Journal {
        var journal = Reshape.Journal(destinationKey: "PCloud Syncs:iCloud Drive")
        journal.createdCloudDocsFolder = true
        journal.completedOperationIDs = ["mkdir:com~apple~CloudDocs"] + demoted.map { "demote:\($0)" }
        return journal
    }

    func testResumePicksUpExactlyTheRemainingWork() {
        let plan = Reshape.plan(layout: layout(entries: halfDemotedTree()), journal: resumeJournal())

        XCTAssertTrue(plan.refusals.isEmpty, reasons(plan))
        XCTAssertTrue(plan.resumed)
        XCTAssertEqual(plan.alreadyDoneCount, 2)

        // No second mkdir — the folder is already there and ours.
        XCTAssertFalse(plan.operations.contains { $0.kind == .createCloudDocsFolder })
        // Only the two children still at the top level get demoted.
        XCTAssertEqual(
            Set(plan.operations.filter { $0.kind == .demote }.map(\.sourcePath)),
            ["iCloud Drive/Desktop", "iCloud Drive/readme.txt"]
        )
        // Nothing already under com~apple~CloudDocs is touched again.
        XCTAssertFalse(plan.operations.contains { $0.sourcePath.contains("com~apple~CloudDocs/") })
        // Both containers still need promoting, and Apps still needs removing.
        XCTAssertEqual(plan.operations.filter { $0.kind == .promote }.count, 2)
        XCTAssertEqual(plan.operations.last?.kind, .removeAppsFolder)
        XCTAssertEqual(Reshape.validateOrdering(plan), [])
    }

    func testResumeAfterEveryPromotionAcceptsAnEmptyAppsFolder() {
        let entries: [Entry] = [
            Entry(path: "com~apple~CloudDocs", isDirectory: true),
            Entry(path: "com~apple~CloudDocs/readme.txt", isDirectory: false, size: 512),
            Entry(path: "iCloud~com~blainemiller~Ari/db.sqlite", isDirectory: false, size: 10_000_000),
            Entry(path: "Apps", isDirectory: true),
        ]
        var journal = resumeJournal(demoted: ["Documents", "Desktop", "readme.txt"])
        journal.demotePhaseCompletedAt = Date()
        journal.completedOperationIDs.append("promote:iCloud~com~blainemiller~Ari")

        let plan = Reshape.plan(layout: layout(entries: entries), journal: journal)
        XCTAssertTrue(plan.refusals.isEmpty, reasons(plan))
        XCTAssertEqual(plan.operations.map(\.kind), [.removeAppsFolder])
    }

    /// THE resume hazard. Once containers start being promoted, one sitting at
    /// `<dest>` looks exactly like a CloudDocs child that has not been demoted
    /// yet. Demoting it back would refile app data as iCloud Drive content with
    /// no error, no failed verification, and nothing afterwards to notice it.
    func testResumeAfterTheDemotePhaseNeverDemotesAPromotedContainer() {
        // Crashed after promoting Ari, before promoting Pages.
        let entries: [Entry] = [
            Entry(path: "com~apple~CloudDocs/readme.txt", isDirectory: false, size: 512),
            Entry(path: "iCloud~com~blainemiller~Ari/db.sqlite", isDirectory: false, size: 10_000_000),
            Entry(path: "Apps/com~apple~Pages/Letter.pages", isDirectory: false, size: 30_000),
        ]
        var journal = resumeJournal(demoted: ["Documents", "Desktop", "readme.txt"])
        journal.demotePhaseCompletedAt = Date()
        journal.completedOperationIDs.append("promote:iCloud~com~blainemiller~Ari")

        let plan = Reshape.plan(layout: layout(entries: entries), journal: journal)
        XCTAssertTrue(plan.refusals.isEmpty, reasons(plan))
        XCTAssertFalse(plan.operations.contains { $0.kind == .demote },
                       "a promoted container must never be demoted on resume")
        XCTAssertEqual(plan.operations.map(\.sourcePath),
                       ["iCloud Drive/Apps/com~apple~Pages", "iCloud Drive/Apps"])
    }

    /// The same hazard with the journal write for the promotion itself lost to
    /// the crash. `demotePhaseCompletedAt` is written BEFORE the first
    /// promotion runs precisely so this case is still safe.
    func testResumeIsSafeEvenWhenAPromotionsJournalWriteWasLost() {
        let entries: [Entry] = [
            Entry(path: "com~apple~CloudDocs/readme.txt", isDirectory: false, size: 512),
            Entry(path: "iCloud~com~blainemiller~Ari/db.sqlite", isDirectory: false, size: 10_000_000),
            Entry(path: "Apps/com~apple~Pages/Letter.pages", isDirectory: false, size: 30_000),
        ]
        var journal = resumeJournal(demoted: ["Documents", "Desktop", "readme.txt"])
        journal.demotePhaseCompletedAt = Date()
        // NOTE: no `promote:` entry — the container moved, the record didn't.

        let plan = Reshape.plan(layout: layout(entries: entries), journal: journal)
        XCTAssertTrue(plan.refusals.isEmpty, reasons(plan))
        XCTAssertFalse(plan.operations.contains { $0.kind == .demote })
        XCTAssertEqual(plan.operations.filter { $0.kind == .promote }.count, 1)
    }

    func testAJournalForADifferentDestinationIsIgnored() {
        var journal = resumeJournal()
        journal.destinationKey = "Fortified:Backup/iCloud Drive"

        // The CloudDocs folder at PCloud Syncs is now unexplained, so refuse.
        let plan = Reshape.plan(layout: layout(entries: halfDemotedTree()), journal: journal)
        XCTAssertEqual(plan.refusals, [.cloudDocsFolderAlreadyExists])
        XCTAssertFalse(plan.resumed)
        XCTAssertTrue(plan.isNoOp)
    }

    func testJournalThatContradictsTheTreeRefuses() {
        // Journal claims `Desktop` was demoted, but `Desktop` is still at the
        // top level — so either the record is wrong or two copies exist.
        let plan = Reshape.plan(
            layout: layout(entries: halfDemotedTree()),
            journal: resumeJournal(demoted: ["Documents", "Desktop"])
        )
        guard case .journalContradictsTree(let details)? = plan.refusals.first else {
            return XCTFail("expected journalContradictsTree, got \(plan.refusals)")
        }
        XCTAssertTrue(details.contains { $0.contains("Desktop") }, "\(details)")
        XCTAssertTrue(plan.isNoOp)
    }

    // MARK: - Refusals

    func testAppsFolderMissingRefuses() {
        let entries = seededTree().filter { !$0.path.hasPrefix("Apps") }
        XCTAssertEqual(Reshape.plan(layout: layout(entries: entries)).refusals, [.appsFolderMissing])
    }

    func testAppsAsAFileRefuses() {
        var entries = seededTree().filter { !$0.path.hasPrefix("Apps") }
        entries.append(Entry(path: "Apps", isDirectory: false, size: 12))
        XCTAssertEqual(Reshape.plan(layout: layout(entries: entries)).refusals, [.appsIsNotADirectory])
    }

    func testPreexistingCloudDocsFolderRefuses() {
        var entries = seededTree()
        entries.append(Entry(path: "com~apple~CloudDocs", isDirectory: true))
        entries.append(Entry(path: "com~apple~CloudDocs/mystery.txt", isDirectory: false, size: 1))
        XCTAssertEqual(Reshape.plan(layout: layout(entries: entries)).refusals,
                       [.cloudDocsFolderAlreadyExists])
    }

    func testNameCollisionBetweenAContainerAndACloudDocsChildRefuses() {
        var entries = seededTree()
        entries.append(Entry(path: "Apps/Desktop", isDirectory: true))
        entries.append(Entry(path: "Apps/Desktop/thing.txt", isDirectory: false, size: 3))

        let plan = Reshape.plan(layout: layout(entries: entries))
        XCTAssertEqual(plan.refusals, [.nameCollision(names: ["Desktop"])])
        XCTAssertTrue(plan.isNoOp)
    }

    func testCloudDocsNamedContainerInsideAppsRefuses() {
        var entries = seededTree()
        entries.append(Entry(path: "Apps/com~apple~CloudDocs", isDirectory: true))
        entries.append(Entry(path: "Apps/com~apple~CloudDocs/x.txt", isDirectory: false, size: 1))
        XCTAssertEqual(Reshape.plan(layout: layout(entries: entries)).refusals,
                       [.cloudDocsContainerInsideApps])
    }

    /// The refusal this replaces stopped a real repair over `Apps/.DS_Store`.
    /// A Finder view file is not data and must never be what blocks one: it is
    /// parked (not deleted, not promoted onto the `.DS_Store` iCloud Drive may
    /// have at the top level) and `Apps` is still removed at the end.
    func testDSStoreInsideAppsIsSetAsideNotRefused() throws {
        var entries = seededTree()
        entries.append(Entry(path: "Apps/.DS_Store", isDirectory: false, size: 6148))
        entries.append(Entry(path: "Apps/._Ari", isDirectory: false, size: 4096))
        entries.append(Entry(path: ".DS_Store", isDirectory: false, size: 6148))
        let plan = Reshape.plan(layout: layout(entries: entries))

        XCTAssertEqual(plan.refusals, [])
        XCTAssertEqual(Reshape.validateOrdering(plan), [])

        let parked = plan.operations.filter { $0.kind == .setAsideSystemFile }
        XCTAssertEqual(parked.map(\.sourcePath).sorted(),
                       ["iCloud Drive/Apps/.DS_Store", "iCloud Drive/Apps/._Ari"])
        XCTAssertEqual(parked.map { $0.targetPath ?? "" }.sorted(),
                       ["iCloud Drive/.enterspace/system-files-from-Apps/.DS_Store",
                        "iCloud Drive/.enterspace/system-files-from-Apps/._Ari"])
        XCTAssertTrue(parked.allSatisfy { !$0.isDirectory })

        XCTAssertFalse(plan.operations.contains { $0.kind == .promote && $0.sourcePath.hasSuffix(".DS_Store") },
                       "promoting it would land on the top-level one")
        XCTAssertEqual(plan.operations.last?.kind, .removeAppsFolder)
        let lastPark = try XCTUnwrap(plan.operations.lastIndex { $0.kind == .setAsideSystemFile })
        XCTAssertEqual(lastPark, plan.operations.count - 2,
                       "parked after every promotion and before the removal that needs Apps empty")
        XCTAssertTrue(plan.notes.contains { $0.contains(".DS_Store") }, "and the plan says so")
    }

    /// `Apps` holding nothing BUT system files is still repairable.
    func testAppsHoldingOnlyADSStoreStillPlans() {
        var entries = seededTree().filter { !$0.path.hasPrefix("Apps/") }
        entries.append(Entry(path: "Apps/.DS_Store", isDirectory: false, size: 6148))
        let plan = Reshape.plan(layout: layout(entries: entries))
        XCTAssertEqual(plan.refusals, [])
        XCTAssertEqual(plan.operations.suffix(2).map(\.kind), [.setAsideSystemFile, .removeAppsFolder])
    }

    /// Any other loose file is the user's, and we do know where it belongs:
    /// `Apps` mirrors `~/Library/Mobile Documents`, which the merged job backs
    /// up to the destination root. So it moves up exactly as a container does.
    func testLooseFileInsideAppsIsPromotedAsAFile() throws {
        var entries = seededTree()
        entries.append(Entry(path: "Apps/stray.log", isDirectory: false, size: 77))
        let plan = Reshape.plan(layout: layout(entries: entries))
        XCTAssertEqual(plan.refusals, [])
        XCTAssertEqual(Reshape.validateOrdering(plan), [])
        let move = try XCTUnwrap(plan.operations.first { $0.sourcePath == "iCloud Drive/Apps/stray.log" })
        XCTAssertEqual(move.kind, .promote)
        XCTAssertEqual(move.targetPath, "iCloud Drive/stray.log")
        XCTAssertFalse(move.isDirectory)
    }

    // MARK: - Reserved names: left in place, never demoted, never refused for
    //         merely being there
    //
    //  THE BUG THIS SECTION EXISTS FOR
    //  -------------------------------
    //  `iCloud - Offsite` refused with "the destination holds folders that
    //  aren't iCloud Drive content and must not be moved into it: .enterspace".
    //  `.enterspace` is OURS — `BackupRunRecorder` writes a manifest copy to
    //  `<dest>/.enterspace/manifests/<syncID>/` on every single run, on purpose,
    //  so a fresh Mac can rebuild the catalog from the destination alone. The
    //  repair was refusing the destinations that had been backed up the longest
    //  because of the app's own bookkeeping.
    //
    //  The protection was right about the DEMOTE and wrong about the REFUSAL.
    //  `<dest>` is the destination root before the repair and still the
    //  destination root after it, so a folder that belongs at the destination
    //  root is already exactly where the merged layout wants it. Every test
    //  below pins the same pair of facts: it is never demoted, and it never
    //  costs the destination its repair.

    /// The regression. Each of these folders at `<dest>` used to refuse the
    /// whole destination; none of them may now, and none of them may move.
    func testReservedFoldersAtTheDestinationAreLeftInPlaceRatherThanRefused() {
        for reserved in [".previous-versions", ".enterspace", "__external_symlink_targets__",
                         ".rclone-versions", ".previous-versions-iCloud Drive"] {
            var entries = seededTree()
            entries.append(Entry(path: reserved, isDirectory: true))
            entries.append(Entry(path: "\(reserved)/inside.bin", isDirectory: false, size: 9))
            let plan = Reshape.plan(layout: layout(entries: entries))

            XCTAssertTrue(plan.refusals.isEmpty, "‘\(reserved)’ still refuses: \(reasons(plan))")
            XCTAssertTrue(plan.willRun, reserved)
            XCTAssertEqual(plan.leftInPlace, [reserved], reserved)

            // The protection itself: never a demote, never a move of any kind,
            // never named as the source or the target of anything.
            for operation in plan.operations {
                XCTAssertFalse(operation.sourcePath.hasSuffix("/\(reserved)"),
                               "‘\(reserved)’ is moved by \(operation.id)")
                XCTAssertFalse(operation.targetPath?.contains("/\(reserved)") == true,
                               "something is moved into ‘\(reserved)’ by \(operation.id)")
            }
            // …and the plan SAYS so, rather than silently skipping it.
            let text = Reshape.render(plan).joined(separator: "\n")
            XCTAssertTrue(text.contains(reserved), text)
            XCTAssertTrue(text.contains("Left exactly where"), text)
        }
    }

    /// The exact destination from the bug report: `.enterspace` at `<dest>` and
    /// the ordinary two-job shape around it. It repairs, and the manifest folder
    /// is untouched.
    func testEnterspaceAtTheDestinationDoesNotBlockTheRepair() {
        var entries = seededTree()
        entries.append(Entry(path: ".enterspace/manifests/\(UUID().uuidString)/run.json.deflate",
                             isDirectory: false, size: 4_096))
        let plan = Reshape.plan(layout: layout(entries: entries))

        XCTAssertTrue(plan.refusals.isEmpty, reasons(plan))
        XCTAssertEqual(plan.leftInPlace, [".enterspace"])
        XCTAssertEqual(Reshape.validateOrdering(plan), [])
        XCTAssertFalse(plan.operations.contains { $0.id == "demote:.enterspace" },
                       "the app's own manifest folder must never be filed as iCloud Drive content")
        // Everything that IS CloudDocs content is still demoted.
        for name in ["Documents", "Desktop", "readme.txt"] {
            XCTAssertTrue(plan.operations.contains { $0.id == "demote:\(name)" }, name)
        }
    }

    /// BOTH sides. The primary writes `<dest>/.enterspace`, the companion writes
    /// `<dest>/Apps/.enterspace`, and the promotion phase would move the second
    /// onto the first. Neither sync's manifests may be lost, and nothing may be
    /// written over anything.
    func testEnterspaceOnBothSidesKeepsBothSetsOfManifests() {
        let primaryID = UUID().uuidString
        let companionID = UUID().uuidString
        var entries = seededTree()
        entries.append(Entry(path: ".enterspace/manifests/\(primaryID)/a.json.deflate",
                             isDirectory: false, size: 2_048))
        entries.append(Entry(path: "Apps/.enterspace/manifests/\(companionID)/b.json.deflate",
                             isDirectory: false, size: 1_024))

        let plan = Reshape.plan(layout: layout(entries: entries))
        XCTAssertTrue(plan.refusals.isEmpty, reasons(plan))
        XCTAssertEqual(plan.leftInPlace, [".enterspace"])

        // The one at `<dest>` does not move at all.
        XCTAssertFalse(plan.operations.contains { $0.sourcePath == "iCloud Drive/.enterspace" },
                       "the destination's own manifest folder was moved")

        // The one inside `Apps` is promoted ASIDE — same folder, new name, so
        // it cannot be renamed onto the one already there.
        guard let promotion = plan.operations.first(where: { $0.id == "promote:.enterspace" }) else {
            return XCTFail("the companion's manifest folder was left inside ‘Apps’, which is then removed")
        }
        XCTAssertEqual(promotion.sourcePath, "iCloud Drive/Apps/.enterspace")
        XCTAssertEqual(promotion.targetPath, "iCloud Drive/.enterspace-from-Apps")
        XCTAssertTrue(promotion.isRenamedAside)
        XCTAssertNotEqual(promotion.targetPath, "iCloud Drive/.enterspace")

        // Nothing writes over anything, and the folder that stays put is never
        // the target of a move.
        XCTAssertEqual(Reshape.validateOrdering(plan), [])
        let targets = plan.operations.compactMap(\.targetPath)
        XCTAssertEqual(Set(targets).count, targets.count, "two operations write the same path")
        XCTAssertFalse(targets.contains("iCloud Drive/.enterspace"))

        // `Apps` still ends up empty and removed — the sidecar is what makes
        // that possible without deleting the companion's manifests.
        XCTAssertEqual(plan.operations.last?.kind, .removeAppsFolder)

        // And the plan says, in words, why the name changed.
        let text = Reshape.render(plan).joined(separator: "\n")
        XCTAssertTrue(text.contains(".enterspace-from-Apps"), text)
        XCTAssertTrue(text.contains("can’t write over"), text)
    }

    /// A repair that has already moved the companion's folder aside must not
    /// discover the sidecar as new content and demote it. The sidecar matches
    /// the same reserved prefix, so it is left in place forever.
    func testTheSidecarIsItselfLeftInPlaceOnEveryLaterPlan() {
        XCTAssertEqual(Reshape.reservedRole(".enterspace-from-Apps"), .appOwned)
        XCTAssertEqual(Reshape.reservedRole("__external_symlink_targets__-from-Apps"), .appOwned)

        var entries = seededTree()
        entries.append(Entry(path: ".enterspace/manifests/x/a.json", isDirectory: false, size: 1))
        entries.append(Entry(path: ".enterspace-from-Apps/manifests/y/b.json", isDirectory: false, size: 1))
        let plan = Reshape.plan(layout: layout(entries: entries))

        XCTAssertTrue(plan.refusals.isEmpty, reasons(plan))
        XCTAssertEqual(plan.leftInPlace, [".enterspace", ".enterspace-from-Apps"])
        XCTAssertFalse(plan.operations.contains { $0.id.hasPrefix("demote:.enterspace") })
    }

    /// When `<dest>` has no folder of that name, the companion's lands under its
    /// own name — which is exactly where the manifest reader looks.
    func testEnterspaceInsideAppsAloneIsPromotedUnderItsOwnName() {
        var entries = seededTree()
        entries.append(Entry(path: "Apps/.enterspace/manifests/z/c.json", isDirectory: false, size: 1))
        let plan = Reshape.plan(layout: layout(entries: entries))

        XCTAssertTrue(plan.refusals.isEmpty, reasons(plan))
        XCTAssertTrue(plan.leftInPlace.isEmpty)
        let promotion = plan.operations.first { $0.id == "promote:.enterspace" }
        XCTAssertEqual(promotion?.targetPath, "iCloud Drive/.enterspace")
        XCTAssertEqual(promotion?.isRenamedAside, false)
    }

    /// The refusal that keeps its full force. A version store cannot be promoted
    /// out of `Apps`: every recorded version is a fully-qualified pointer at
    /// those exact bytes and nothing here could rewrite them.
    func testAVersionStoreInsideAppsStillRefuses() {
        for store in [".previous-versions", ".rclone-versions", ".previous-versions-iCloud Drive-Apps"] {
            var entries = seededTree()
            entries.append(Entry(path: "Apps/\(store)/2026-01-01/a.txt", isDirectory: false, size: 5))
            let plan = Reshape.plan(layout: layout(entries: entries))
            XCTAssertEqual(plan.refusals, [.versionStoreInsideAppsFolder(names: [store])], store)
            XCTAssertEqual(plan.operations, [], "\(store) refused but still emitted work")
        }
    }

    /// The one case left where two reserved folders cannot be separated: the
    /// shared name AND its sidecar are both already occupied. Nothing is written
    /// over anything, so nothing is done.
    func testReservedFoldersWithNoFreeLandingNameStillRefuse() {
        var entries = seededTree()
        entries.append(Entry(path: ".enterspace/a", isDirectory: false, size: 1))
        entries.append(Entry(path: ".enterspace-from-Apps/b", isDirectory: false, size: 1))
        entries.append(Entry(path: "Apps/.enterspace/c", isDirectory: false, size: 1))

        let plan = Reshape.plan(layout: layout(entries: entries))
        XCTAssertEqual(plan.refusals, [.reservedNameAtDestination(names: [".enterspace"])])
        XCTAssertEqual(plan.operations, [])
        XCTAssertTrue(plan.refusals[0].explanation.contains("writing one over the other"),
                      plan.refusals[0].explanation)
    }

    /// Two reserved folders inside `Apps` competing for one free name. The
    /// second must not be sent to the sidecar the first already claimed — two
    /// moves onto one path is the one thing `validateOrdering` calls out, and
    /// the planner must not emit it in the first place.
    func testTwoReservedFoldersInsideAppsNeverLandOnTheSamePath() {
        var entries = seededTree()
        entries.append(Entry(path: ".enterspace/a", isDirectory: false, size: 1))
        entries.append(Entry(path: "Apps/.enterspace/b", isDirectory: false, size: 1))
        entries.append(Entry(path: "Apps/.enterspace-from-Apps/c", isDirectory: false, size: 1))

        let plan = Reshape.plan(layout: layout(entries: entries))
        let targets = plan.operations.compactMap(\.targetPath)
        XCTAssertEqual(Set(targets).count, targets.count,
                       "two operations write the same path: \(targets)")
        XCTAssertEqual(Reshape.validateOrdering(plan), [])
        // Whatever it decides, it never writes over the folder already there.
        XCTAssertFalse(targets.contains("iCloud Drive/.enterspace"))
    }

    /// A completed repair of a destination that holds `.enterspace` reads back
    /// as done rather than as refused. The old refusal ran BEFORE the
    /// already-reshaped check, so `iCloud - Offsite` could never report
    /// "already merged" either.
    func testAReshapedDestinationHoldingEnterspaceReadsBackAsDone() {
        var entries = reshapedTree()
        entries.append(Entry(path: ".enterspace/manifests/x/a.json", isDirectory: false, size: 1))
        let plan = Reshape.plan(layout: layout(entries: entries))

        XCTAssertTrue(plan.refusals.isEmpty, reasons(plan))
        XCTAssertTrue(plan.alreadyReshaped)
        XCTAssertTrue(plan.isNoOp)
        XCTAssertEqual(plan.leftInPlace, [".enterspace"])
    }

    /// Roles are a pure function of the name, and the two that differ must not
    /// blur: an app-owned folder can be moved aside, a version store never can.
    func testEveryReservedNameHasTheRoleItsHandlingAssumes() {
        XCTAssertEqual(Reshape.reservedRole("Documents"), .content)
        XCTAssertEqual(Reshape.reservedRole("readme.txt"), .content)
        XCTAssertEqual(Reshape.reservedRole(".enterspace"), .appOwned)
        XCTAssertEqual(Reshape.reservedRole(".enterspace/theater"), .appOwned)
        XCTAssertEqual(Reshape.reservedRole("__external_symlink_targets__"), .appOwned)
        XCTAssertEqual(Reshape.reservedRole(".previous-versions"), .versionStore)
        XCTAssertEqual(Reshape.reservedRole(".previous-versions-iCloud Drive"), .versionStore)
        XCTAssertEqual(Reshape.reservedRole(".rclone-versions"), .versionStore)

        // The legacy predicate still answers the question it always answered.
        for name in [".enterspace", ".previous-versions", "__external_symlink_targets__", ".rclone-versions"] {
            XCTAssertTrue(Reshape.isReservedDestinationChild(name), name)
        }
        XCTAssertFalse(Reshape.isReservedDestinationChild("Documents"))
    }

    func testEmptyAppsFolderRefusesWithoutAJournal() {
        let entries = seededTree().filter { !$0.path.hasPrefix("Apps/") }
        XCTAssertEqual(Reshape.plan(layout: layout(entries: entries)).refusals, [.appsFolderEmpty])
    }

    func testEmptyDestinationRefuses() {
        XCTAssertEqual(Reshape.plan(layout: layout(entries: [])).refusals, [.destinationEmpty])
    }

    func testIncompleteListingRefusesBeforeAnythingElseIsConsidered() {
        let plan = Reshape.plan(layout: layout(entries: seededTree(), complete: false))
        XCTAssertEqual(plan.refusals, [.listingIncomplete])
        XCTAssertTrue(plan.isNoOp)
    }

    func testBackendThatCannotMoveServerSideRefuses() {
        let plan = Reshape.plan(layout: layout(backend: "http", entries: seededTree()))
        XCTAssertEqual(plan.refusals, [.backendCannotMoveServerSide(type: "http")])
    }

    func testUnrecognisedBackendRefusesRatherThanGuessing() {
        let plan = Reshape.plan(layout: layout(backend: "brandnewcloud", entries: seededTree()))
        XCTAssertEqual(plan.refusals, [.backendUnrecognized(type: "brandnewcloud")])
    }

    func testCopyThenDeleteBackendIsAllowedButSaysSo() {
        let plan = Reshape.plan(layout: layout(backend: "s3", entries: seededTree()))
        XCTAssertTrue(plan.refusals.isEmpty, reasons(plan))
        XCTAssertEqual(plan.capability, .serverSideCopyThenDelete)

        let text = Reshape.render(plan).joined(separator: "\n")
        XCTAssertTrue(text.contains("server-side copy followed by a delete"), text)
        XCTAssertTrue(text.contains("re-written at the provider"), text)
    }

    /// Every refusal path emits ZERO operations. A plan that refuses but still
    /// returns work would contradict its own rendered text.
    func testEveryRefusalLeavesTheDestinationAlone() {
        var cases: [(String, [Entry], String, Bool)] = []
        cases.append(("no Apps", seededTree().filter { !$0.path.hasPrefix("Apps") }, "pcloud", true))
        cases.append(("empty", [], "pcloud", true))
        cases.append(("incomplete", seededTree(), "pcloud", false))
        cases.append(("bad backend", seededTree(), "http", true))
        cases.append(("unknown backend", seededTree(), "somethingelse", true))
        cases.append(("collision", seededTree() + [Entry(path: "Apps/Desktop/x", isDirectory: false, size: 1)], "pcloud", true))
        cases.append(("version store inside Apps",
                      seededTree() + [Entry(path: "Apps/.previous-versions/2026/a", isDirectory: false, size: 1)],
                      "pcloud", true))
        cases.append(("reserved with nowhere to land",
                      seededTree() + [Entry(path: ".enterspace/a", isDirectory: false, size: 1),
                                      Entry(path: ".enterspace-from-Apps/b", isDirectory: false, size: 1),
                                      Entry(path: "Apps/.enterspace/c", isDirectory: false, size: 1)],
                      "pcloud", true))
        cases.append(("preexisting CloudDocs", seededTree() + [Entry(path: "com~apple~CloudDocs/x", isDirectory: false, size: 1)], "pcloud", true))
        cases.append(("empty Apps", seededTree().filter { !$0.path.hasPrefix("Apps/") }, "pcloud", true))

        for (label, entries, backend, complete) in cases {
            let plan = Reshape.plan(layout: layout(backend: backend, entries: entries, complete: complete))
            XCTAssertFalse(plan.refusals.isEmpty, "\(label) should refuse")
            XCTAssertEqual(plan.operations, [], "\(label) refused but still emitted work")
            XCTAssertFalse(plan.willRun, "\(label)")
            for refusal in plan.refusals {
                XCTAssertFalse(refusal.explanation.isEmpty, "\(label) has no explanation")
            }
        }
    }

    // MARK: - The shallow observation: same decisions, a fraction of the work

    /// Every fixture in this file, with the journal it belongs to. One table so
    /// a new fixture cannot be added without the shallow/deep comparison
    /// picking it up.
    private func allFixtures() -> [(label: String, entries: [Entry], backend: String,
                                    complete: Bool, journal: ICloudDestinationReshape.Journal?)] {
        var promotedJournal = resumeJournal(demoted: ["Documents", "Desktop", "readme.txt"])
        promotedJournal.demotePhaseCompletedAt = Date()
        promotedJournal.completedOperationIDs.append("promote:iCloud~com~blainemiller~Ari")

        var foreignJournal = resumeJournal()
        foreignJournal.destinationKey = "Fortified:Backup/iCloud Drive"

        var finishedJournal = Reshape.Journal(destinationKey: "PCloud Syncs:iCloud Drive")
        finishedJournal.createdCloudDocsFolder = true
        finishedJournal.finishedAt = Date()

        let midPromotion: [Entry] = [
            Entry(path: "com~apple~CloudDocs/readme.txt", isDirectory: false, size: 512),
            Entry(path: "iCloud~com~blainemiller~Ari/db.sqlite", isDirectory: false, size: 10_000_000),
            Entry(path: "Apps/com~apple~Pages/Letter.pages", isDirectory: false, size: 30_000),
        ]
        let everythingPromoted: [Entry] = [
            Entry(path: "com~apple~CloudDocs", isDirectory: true),
            Entry(path: "com~apple~CloudDocs/readme.txt", isDirectory: false, size: 512),
            Entry(path: "iCloud~com~blainemiller~Ari/db.sqlite", isDirectory: false, size: 10_000_000),
            Entry(path: "Apps", isDirectory: true),
        ]

        return [
            ("seeded", seededTree(), "pcloud", true, nil),
            ("seeded on s3", seededTree(), "s3", true, nil),
            ("reshaped", reshapedTree(), "pcloud", true, nil),
            ("reshaped with a finished journal", reshapedTree(), "pcloud", true, finishedJournal),
            ("half demoted", halfDemotedTree(), "pcloud", true, resumeJournal()),
            ("mid promotion", midPromotion, "pcloud", true, promotedJournal),
            ("everything promoted", everythingPromoted, "pcloud", true, promotedJournal),
            ("journal for another destination", halfDemotedTree(), "pcloud", true, foreignJournal),
            ("journal contradicts the tree", halfDemotedTree(), "pcloud", true,
             resumeJournal(demoted: ["Documents", "Desktop"])),
            ("no Apps", seededTree().filter { !$0.path.hasPrefix("Apps") }, "pcloud", true, nil),
            ("Apps is a file",
             seededTree().filter { !$0.path.hasPrefix("Apps") } + [Entry(path: "Apps", isDirectory: false, size: 12)],
             "pcloud", true, nil),
            ("empty Apps", seededTree().filter { !$0.path.hasPrefix("Apps/") }, "pcloud", true, nil),
            ("empty destination", [], "pcloud", true, nil),
            ("incomplete listing", seededTree(), "pcloud", false, nil),
            ("streaming-only backend", seededTree(), "http", true, nil),
            ("unrecognised backend", seededTree(), "brandnewcloud", true, nil),
            ("preexisting CloudDocs",
             seededTree() + [Entry(path: "com~apple~CloudDocs", isDirectory: true),
                             Entry(path: "com~apple~CloudDocs/mystery.txt", isDirectory: false, size: 1)],
             "pcloud", true, nil),
            ("name collision",
             seededTree() + [Entry(path: "Apps/Desktop", isDirectory: true),
                             Entry(path: "Apps/Desktop/thing.txt", isDirectory: false, size: 3)],
             "pcloud", true, nil),
            ("CloudDocs container inside Apps",
             seededTree() + [Entry(path: "Apps/com~apple~CloudDocs", isDirectory: true),
                             Entry(path: "Apps/com~apple~CloudDocs/x.txt", isDirectory: false, size: 1)],
             "pcloud", true, nil),
            ("loose file inside Apps",
             seededTree() + [Entry(path: "Apps/stray.log", isDirectory: false, size: 77)],
             "pcloud", true, nil),
            ("system file inside Apps",
             seededTree() + [Entry(path: "Apps/.DS_Store", isDirectory: false, size: 6148)],
             "pcloud", true, nil),
            ("reserved name at the destination",
             seededTree() + [Entry(path: ".enterspace/idx", isDirectory: false, size: 1)],
             "pcloud", true, nil),
            ("namespaced versions folder at the destination",
             seededTree() + [Entry(path: ".previous-versions-iCloud Drive/2026-01-01/a.txt",
                                   isDirectory: false, size: 5)],
             "pcloud", true, nil),
            ("reserved name on both sides",
             seededTree() + [Entry(path: ".enterspace/manifests/p/a.json", isDirectory: false, size: 1),
                             Entry(path: "Apps/.enterspace/manifests/c/b.json", isDirectory: false, size: 1)],
             "pcloud", true, nil),
            ("reserved name inside Apps only",
             seededTree() + [Entry(path: "Apps/.enterspace/manifests/c/b.json", isDirectory: false, size: 1)],
             "pcloud", true, nil),
            ("reserved name with nowhere to land",
             seededTree() + [Entry(path: ".enterspace/a", isDirectory: false, size: 1),
                             Entry(path: ".enterspace-from-Apps/b", isDirectory: false, size: 1),
                             Entry(path: "Apps/.enterspace/c", isDirectory: false, size: 1)],
             "pcloud", true, nil),
            ("version store inside Apps",
             seededTree() + [Entry(path: "Apps/.previous-versions/2026-01-01/a.txt", isDirectory: false, size: 5)],
             "pcloud", true, nil),
            ("reshaped destination holding our own folder",
             reshapedTree() + [Entry(path: ".enterspace/manifests/p/a.json", isDirectory: false, size: 1)],
             "pcloud", true, nil),
            ("directories that report a size",
             [Entry(path: "Documents", isDirectory: true, size: 4_096),
              Entry(path: "Documents/a.txt", isDirectory: false, size: 100),
              Entry(path: "Apps", isDirectory: true, size: 4_096),
              Entry(path: "Apps/com~apple~Pages", isDirectory: true, size: 4_096),
              Entry(path: "Apps/com~apple~Pages/b.pages", isDirectory: false, size: 200)],
             "pcloud", true, nil),
            ("directories seen only through their children",
             [Entry(path: "Documents/a.txt", isDirectory: false, size: 100),
              Entry(path: "Apps/com~apple~Pages/b.pages", isDirectory: false, size: 200)],
             "pcloud", true, nil),
        ]
    }

    /// THE claim the shallow probe rests on: reading two directory levels
    /// instead of walking the whole tree changes nothing about what happens.
    /// Same refusals, same operations, same order, same targets — for every
    /// fixture this file knows about, including all eleven tree-derived
    /// refusals and all four resume states.
    func testShallowObservationPlansIdenticallyToTheDeepOne() {
        for fixture in allFixtures() {
            let deep = Reshape.plan(
                layout: layout(backend: fixture.backend, entries: fixture.entries, complete: fixture.complete),
                journal: fixture.journal
            )
            let shallow = Reshape.plan(
                layout: shallowLayout(backend: fixture.backend, entries: fixture.entries, complete: fixture.complete),
                journal: fixture.journal
            )
            XCTAssertEqual(decisions(deep), decisions(shallow), "‘\(fixture.label)’ plans differently when observed shallowly")
            XCTAssertEqual(Reshape.validateOrdering(shallow), [], "‘\(fixture.label)’")
        }
    }

    /// Stated separately from the plan comparison so a weakening of `decisions`
    /// cannot hide it: a refusal the deep observation reached must still be
    /// reached, case for case, and must still emit nothing.
    func testShallowObservationRefusesForExactlyTheSameReasons() {
        for fixture in allFixtures() {
            let deep = Reshape.plan(
                layout: layout(backend: fixture.backend, entries: fixture.entries, complete: fixture.complete),
                journal: fixture.journal
            )
            let shallow = Reshape.plan(
                layout: shallowLayout(backend: fixture.backend, entries: fixture.entries, complete: fixture.complete),
                journal: fixture.journal
            )
            XCTAssertEqual(deep.refusals, shallow.refusals, "‘\(fixture.label)’")
            if !shallow.refusals.isEmpty {
                XCTAssertEqual(shallow.operations, [], "‘\(fixture.label)’ refused but still emitted work")
                XCTAssertFalse(shallow.willRun, "‘\(fixture.label)’")
            }
        }
    }

    /// The three refusals whose correctness depends on knowing what is DIRECTLY
    /// inside `Apps` — the ones most plausibly damaged by not walking deeper.
    /// Each is reached from the two-listing observation alone.
    func testTheAppsFolderRefusalsSurviveWithoutASubtreeWalk() {
        var collision = seededTree()
        collision.append(Entry(path: "Apps/Desktop/thing.txt", isDirectory: false, size: 3))
        XCTAssertEqual(Reshape.plan(layout: shallowLayout(entries: collision)).refusals,
                       [.nameCollision(names: ["Desktop"])])

        var container = seededTree()
        container.append(Entry(path: "Apps/com~apple~CloudDocs/x.txt", isDirectory: false, size: 1))
        XCTAssertEqual(Reshape.plan(layout: shallowLayout(entries: container)).refusals,
                       [.cloudDocsContainerInsideApps])

        var loose = seededTree()
        loose.append(Entry(path: "Apps/stray.log", isDirectory: false, size: 77))
        XCTAssertEqual(Reshape.plan(layout: shallowLayout(entries: loose)).refusals, [],
                       "a loose file is typed off the listing row and promoted as a file")
    }

    /// An EMPTY directory inside `Apps` is the case the recursive walk got
    /// wrong and the one-level listing gets right: with no descendants to infer
    /// from, the old builder fell back to the entry's own flag, so a backend
    /// that typed it loosely could turn an empty container into a "loose file"
    /// refusal. The backend's own row for the child settles it now.
    func testAnEmptyContainerInsideAppsIsADirectoryNotALooseFile() {
        let root = [
            Reshape.DirectoryEntry(name: "Documents", isDirectory: true),
            Reshape.DirectoryEntry(name: "Apps", isDirectory: true),
        ]
        let apps = [
            Reshape.DirectoryEntry(name: "com~apple~Pages", isDirectory: true),
            Reshape.DirectoryEntry(name: "iCloud~com~blainemiller~Empty", isDirectory: true),
        ]
        let built = Reshape.makeShallowLayout(
            remote: "PCloud Syncs", destinationPath: "iCloud Drive", backendType: "pcloud",
            rootEntries: root, appsEntries: apps, listingComplete: true
        )
        let plan = Reshape.plan(layout: built)
        XCTAssertTrue(plan.refusals.isEmpty, reasons(plan))
        XCTAssertEqual(plan.operations.filter { $0.kind == .promote }.count, 2)
        XCTAssertTrue(plan.operations.allSatisfy { $0.kind != .promote || $0.isDirectory })
    }

    /// A truncated listing is still `listingIncomplete`. Only its DEFINITION
    /// moved — from "the recursive walk was capped" to "one of the two
    /// directory listings may be missing names" — because a name missing from
    /// the top level is a child that never gets demoted and then reads back as
    /// a promoted container.
    func testAnIncompleteDirectoryListingStillRefuses() {
        let plan = Reshape.plan(layout: shallowLayout(entries: seededTree(), complete: false))
        XCTAssertEqual(plan.refusals, [.listingIncomplete])
        XCTAssertTrue(plan.isNoOp)
    }

    /// `Apps` reported as a file is refused without the probe ever listing it —
    /// which matters, because listing a path that is a file would surface as
    /// `destinationUnreadable` and bury the refusal that actually describes the
    /// shape. Modelled here by passing nil for the second listing, exactly as
    /// the probe does.
    func testAppsAsAFileIsRefusedWithoutEverListingIt() {
        let root = [
            Reshape.DirectoryEntry(name: "Documents", isDirectory: true),
            Reshape.DirectoryEntry(name: "Apps", isDirectory: false, size: 12),
        ]
        let plan = Reshape.plan(layout: Reshape.makeShallowLayout(
            remote: "PCloud Syncs", destinationPath: "iCloud Drive", backendType: "pcloud",
            rootEntries: root, appsEntries: nil, listingComplete: true
        ))
        XCTAssertEqual(plan.refusals, [.appsIsNotADirectory])
    }

    // MARK: - Unknown sizes are stated, never implied to be zero

    func testShallowPlanKnowsFileSizesAndAdmitsFolderSizesAreUnmeasured() {
        let plan = Reshape.plan(layout: shallowLayout(entries: seededTree()))
        XCTAssertTrue(plan.refusals.isEmpty, reasons(plan))
        XCTAssertFalse(plan.sizesAreMeasured)

        // `readme.txt` is a file at the top level: one row, one size, measured.
        let loose = plan.operations.first { $0.sourcePath.hasSuffix("/readme.txt") }
        XCTAssertEqual(loose?.sizeKnown, true)
        XCTAssertEqual(loose?.fileCount, 1)
        XCTAssertEqual(loose?.byteCount, 512)

        // Every folder move is unmeasured, and says so rather than saying zero.
        let documents = plan.operations.first { $0.sourcePath.hasSuffix("/Documents") }
        XCTAssertEqual(documents?.sizeKnown, false)
        XCTAssertTrue(documents?.describe(capability: .serverSideRename).contains("size not measured") == true,
                      documents?.describe(capability: .serverSideRename) ?? "")

        // Four folders (Documents, Desktop, and the two containers) unmeasured.
        XCTAssertEqual(plan.unmeasuredMoveCount, 4)
    }

    func testRenderedShallowPlanSaysTheSizesAreUnknown() {
        let text = Reshape.render(Reshape.plan(layout: shallowLayout(entries: seededTree())))
            .joined(separator: "\n")
        XCTAssertTrue(text.contains("NOT been measured"), text)
        XCTAssertTrue(text.contains("Measuring is optional"), text)
        XCTAssertTrue(text.contains("size not measured"), text)
        // The one thing it must never do: print the placeholder as a total.
        XCTAssertFalse(text.contains("Zero KB in total"), text)
    }

    /// On a copy-then-delete backend the byte total is the PRICE, so an
    /// unmeasured plan must not read like a known one. It is INFORMATION now,
    /// not a gate: the warning is as loud as it ever was, and the plan is still
    /// runnable without a size walk that changes none of its moves.
    func testCopyThenDeleteBackendWithUnmeasuredSizesWarnsWithoutBlocking() {
        let plan = Reshape.plan(layout: shallowLayout(backend: "s3", entries: seededTree()))
        XCTAssertTrue(plan.refusals.isEmpty, reasons(plan))
        XCTAssertEqual(plan.capability, .serverSideCopyThenDelete)
        XCTAssertTrue(plan.costIsUnmeasured)
        XCTAssertTrue(plan.willRun, "an unmeasured cost must not stop the repair from running")

        let text = Reshape.render(plan).joined(separator: "\n")
        XCTAssertTrue(text.contains("server-side copy followed by a delete"), text)
        XCTAssertTrue(text.contains("billed and rate-limited"), text)
        XCTAssertTrue(text.contains("HAS NOT BEEN MEASURED"), text)
        XCTAssertTrue(text.contains("Measuring is optional"), text)
        XCTAssertFalse(text.contains("cannot be confirmed"), text)
        XCTAssertFalse(text.contains("Zero KB is re-written"), text)
    }

    /// A rename backend moves a folder of unknown size for free, so an
    /// unmeasured plan there is merely less descriptive, not less safe.
    func testRenameBackendDoesNotTreatUnmeasuredSizesAsAnUnknownCost() {
        let plan = Reshape.plan(layout: shallowLayout(entries: seededTree()))
        XCTAssertEqual(plan.capability, .serverSideRename)
        XCTAssertFalse(plan.costIsUnmeasured)
        XCTAssertTrue(Reshape.render(plan).joined().contains("No file data is transferred"))
    }

    /// Measuring a plan changes what the user is agreeing to on a metered
    /// backend, so it must invalidate an approval that was given without it.
    func testMeasuringSizesChangesTheFingerprint() {
        let unmeasured = Reshape.plan(layout: shallowLayout(backend: "s3", entries: seededTree()))
        let measured = Reshape.plan(layout: layout(backend: "s3", entries: seededTree()))

        XCTAssertEqual(unmeasured.operations.map(\.id), measured.operations.map(\.id),
                       "the moves themselves must be identical — only their stated size differs")
        XCTAssertNotEqual(unmeasured.fingerprint, measured.fingerprint,
                          "an approval given without the cost must not survive learning it")
        XCTAssertTrue(measured.sizesAreMeasured)
        XCTAssertFalse(measured.costIsUnmeasured)
    }

    // MARK: - Preflight (configuration, not bytes)

    func testPreflightAllowsASeededPairWhoseCollapseWouldFollow() {
        let syncs = realWorldSyncs()
        let refusals = Reshape.preflight(
            syncs: syncs,
            destinationKey: "PCloud Syncs:iCloud Drive",
            runningSyncIDs: [],
            mobileDocumentsBookmark: homeBookmark
        )
        XCTAssertEqual(refusals, [], refusals.map(\.explanation).joined(separator: " / "))
    }

    func testPreflightRefusesWhenEitherHalfOfThePairIsRunning() {
        let syncs = realWorldSyncs()
        guard let pair = Reshape.pair(in: syncs, destinationKey: "PCloud Syncs:iCloud Drive") else {
            return XCTFail("no pair")
        }
        for (label, id) in [("primary", pair.primary.id), ("companion", pair.companion.id)] {
            let refusals = Reshape.preflight(
                syncs: syncs,
                destinationKey: "PCloud Syncs:iCloud Drive",
                runningSyncIDs: [id],
                mobileDocumentsBookmark: homeBookmark
            )
            XCTAssertTrue(refusals.contains { if case .syncIsRunning = $0 { return true } else { return false } },
                          "\(label): \(refusals)")
        }
    }

    func testPreflightRefusesWhenTheCollapseCouldNotFollow() {
        // No bookmark anywhere reaches Mobile Documents, so the merge would
        // produce a job that cannot read its own source.
        var syncs = realWorldSyncs()
        for index in syncs.indices { syncs[index].sourceBookmarkData = nil }

        let refusals = Reshape.preflight(
            syncs: syncs,
            destinationKey: "PCloud Syncs:iCloud Drive",
            runningSyncIDs: [],
            mobileDocumentsBookmark: nil
        )
        XCTAssertTrue(refusals.contains { if case .collapseWouldNotFollow = $0 { return true } else { return false } },
                      "\(refusals)")
    }

    func testPreflightRefusesADestinationWithNoPair() {
        let syncs = realWorldSyncs()
        XCTAssertEqual(
            Reshape.preflight(syncs: syncs, destinationKey: "Nowhere:Backup",
                              runningSyncIDs: [], mobileDocumentsBookmark: homeBookmark),
            [.pairNotFound]
        )
    }

    func testCandidateKeysAreExactlyTheSeededPairs() {
        var syncs = realWorldSyncs()
        // A lone primary with no companion is not a candidate: there is no
        // `Apps` folder for the reshape to promote out of.
        syncs.append(primary(remote: "Lonely", destination: "iCloud Drive"))

        XCTAssertEqual(
            Reshape.candidateDestinationKeys(in: syncs),
            ["PCloud Syncs:iCloud Drive",
             "Fortified:Backup/iCloud Drive",
             "Stronghold:Backup/iCloud Drive"]
        )
    }

    func testTwoCompanionsForOneDestinationIsNotACandidate() {
        var syncs = realWorldSyncs()
        let parent = primary(remote: "PCloud Syncs", destination: "iCloud Drive")
        syncs.append(companion(to: parent))   // a second claimant on the same Apps path
        XCTAssertNil(Reshape.pair(in: syncs, destinationKey: "PCloud Syncs:iCloud Drive"))
    }

    // MARK: - Handing the result to ICloudBackupMigration

    func testSeededPairStaysRefusedUntilItsDestinationIsReshaped() {
        let syncs = realWorldSyncs()

        let before = ICloudBackupMigration.plan(for: syncs, mobileDocumentsBookmark: homeBookmark)
        XCTAssertTrue(before.collapses.isEmpty)
        XCTAssertEqual(before.refusals.count, 3)
        XCTAssertTrue(before.refusals.allSatisfy { $0.reason == .destinationAlreadySeeded })

        let after = ICloudBackupMigration.plan(
            for: syncs,
            mobileDocumentsBookmark: homeBookmark,
            reshapedDestinations: ["PCloud Syncs:iCloud Drive"]
        )
        XCTAssertEqual(after.collapses.count, 1)
        XCTAssertEqual(after.refusals.count, 2, "the two un-reshaped destinations must still be refused")
        XCTAssertEqual(after.collapses.first?.destinationDescription, "PCloud Syncs:iCloud Drive")
    }

    func testCollapsingAReshapedPairRetiresTheCompanionAndIsIdempotent() {
        let syncs = realWorldSyncs()
        let keys: Set<String> = ["PCloud Syncs:iCloud Drive"]

        let plan = ICloudBackupMigration.plan(
            for: syncs, mobileDocumentsBookmark: homeBookmark, reshapedDestinations: keys
        )
        let result = ICloudBackupMigration.apply(plan, to: syncs)
        XCTAssertEqual(result.count, syncs.count - 1)

        let survivor = result.first { $0.id == plan.collapses.first?.survivingSyncID }
        XCTAssertNotNil(survivor)
        XCTAssertTrue(ICloudDriveBackupTemplate.isMobileDocumentsRooted(survivor!.sourcePath))
        XCTAssertFalse(ICloudDriveBackupTemplate.excludesCloudDocs(survivor!.filters))
        XCTAssertEqual(survivor!.destinationPath, "iCloud Drive", "the destination must not move")
        XCTAssertTrue(survivor!.evictMaterializedICloudFiles)

        // Re-planning the result — with the same reshaped set — changes nothing.
        let second = ICloudBackupMigration.plan(
            for: result, mobileDocumentsBookmark: homeBookmark, reshapedDestinations: keys
        )
        XCTAssertTrue(second.collapses.isEmpty)
        XCTAssertEqual(ICloudBackupMigration.apply(second, to: result).count, result.count)
    }

    func testReshapedDestinationsNeverAffectAnUnrelatedPair() {
        let syncs = realWorldSyncs()
        let plan = ICloudBackupMigration.plan(
            for: syncs,
            mobileDocumentsBookmark: homeBookmark,
            reshapedDestinations: ["SomewhereElse:Backup"]
        )
        XCTAssertTrue(plan.collapses.isEmpty)
        XCTAssertEqual(plan.refusals.count, 3)
    }

    func testDestinationKeysAgreeAcrossBothFiles() {
        for shape in Self.realWorldShapes {
            let sync = primary(remote: shape.remote, destination: "/\(shape.destination)/")
            XCTAssertEqual(
                ICloudBackupMigration.destinationKey(for: sync),
                Reshape.destinationKey(for: sync),
                "a disagreement here silently reads as ‘never reshaped’"
            )
            XCTAssertEqual(Reshape.destinationKey(for: sync), "\(shape.remote):\(shape.destination)")
        }
    }

    // MARK: - Backend classification

    func testCryptOverPCloudResolvesToPCloud() {
        let config = """
        [pcloud-raw]
        type = pcloud
        token = {}

        [PCloud Syncs]
        type = crypt
        remote = pcloud-raw:Backups
        password = xxx
        """
        XCTAssertEqual(Reshape.resolveBackendType(config: config, remoteName: "PCloud Syncs"), "pcloud")
        XCTAssertEqual(Reshape.capability(forBackendType: "pcloud"), .serverSideRename)
    }

    func testCryptOverS3ResolvesToS3AndIsCopyThenDelete() {
        let config = """
        [b2-raw]
        type = s3
        provider = Other

        [Fortified]
        type = crypt
        remote = b2-raw:vault
        """
        XCTAssertEqual(Reshape.resolveBackendType(config: config, remoteName: "Fortified"), "s3")
        XCTAssertEqual(Reshape.capability(forBackendType: "s3"), .serverSideCopyThenDelete)
    }

    func testAliasOverALocalPathResolvesToLocal() {
        let config = """
        [__device_ABC__Ark]
        type = alias
        remote = /Volumes/Ark/Backups
        """
        XCTAssertEqual(Reshape.resolveBackendType(config: config, remoteName: "__device_ABC__Ark"), "local")
        XCTAssertEqual(Reshape.capability(forBackendType: "local"), .serverSideRename)
    }

    func testACircularConfigTerminatesRatherThanHanging() {
        let config = """
        [A]
        type = crypt
        remote = B:x

        [B]
        type = crypt
        remote = A:y
        """
        XCTAssertEqual(Reshape.capability(forBackendType: Reshape.resolveBackendType(config: config, remoteName: "A")),
                       .unknown)
    }

    func testAMissingRemoteSectionIsUnknownNotAssumedLocal() {
        XCTAssertEqual(Reshape.resolveBackendType(config: "", remoteName: "Ghost"), "")
        XCTAssertEqual(Reshape.capability(forBackendType: ""), .unknown)
    }

    // MARK: - Layout construction

    func testDirectoriesContributeNoBytesAndNoFileCount() {
        // A backend that reports a size on directory entries must not inflate
        // the totals the user is asked to approve.
        let entries = [
            Entry(path: "Documents", isDirectory: true, size: 4_096),
            Entry(path: "Documents/a.txt", isDirectory: false, size: 100),
            Entry(path: "Apps", isDirectory: true, size: 4_096),
            Entry(path: "Apps/com~apple~Pages", isDirectory: true, size: 4_096),
            Entry(path: "Apps/com~apple~Pages/b.pages", isDirectory: false, size: 200),
        ]
        let plan = Reshape.plan(layout: layout(entries: entries))
        XCTAssertEqual(plan.totalBytes, 300)
        XCTAssertEqual(plan.totalFiles, 2)
    }

    func testANameSeenOnlyThroughItsChildrenIsStillADirectory() {
        // Some backends omit the directory entries entirely.
        let entries = [
            Entry(path: "Documents/a.txt", isDirectory: false, size: 100),
            Entry(path: "Apps/com~apple~Pages/b.pages", isDirectory: false, size: 200),
        ]
        let built = layout(entries: entries)
        XCTAssertEqual(built.rootChildren.first { $0.name == "Documents" }?.isDirectory, true)
        XCTAssertEqual(built.appsChildren?.first?.isDirectory, true)
        XCTAssertTrue(built.appsIsDirectory)
        XCTAssertTrue(Reshape.plan(layout: built).refusals.isEmpty)
    }

    // MARK: - Rendering, fingerprints and the history statement

    func testRenderedPlanNamesEverySingleOperation() {
        let plan = Reshape.plan(layout: layout(entries: seededTree()))
        let text = Reshape.render(plan).joined(separator: "\n")
        for operation in plan.operations {
            XCTAssertTrue(text.contains(operation.sourcePath), "plan text omits \(operation.sourcePath)")
        }
        XCTAssertTrue(text.contains("No file data is transferred"), text)
        XCTAssertTrue(text.contains("Each move is checked at its destination"), text)
    }

    func testRefusedPlanTextSaysNothingWillChange() {
        let plan = Reshape.plan(layout: layout(entries: seededTree().filter { !$0.path.hasPrefix("Apps") }))
        let text = Reshape.render(plan).joined(separator: "\n")
        XCTAssertTrue(text.contains("NOTHING WILL BE CHANGED"), text)
        XCTAssertFalse(text.contains("Move iCloud Drive/"), text)
    }

    func testFingerprintChangesWhenThePlanChanges() {
        let a = Reshape.plan(layout: layout(entries: seededTree()))
        var extra = seededTree()
        extra.append(Entry(path: "Movies/clip.mov", isDirectory: false, size: 5))
        let b = Reshape.plan(layout: layout(entries: extra))
        XCTAssertNotEqual(a.fingerprint, b.fingerprint,
                          "an approval must not survive a change to the plan it approved")
        XCTAssertEqual(a.fingerprint, Reshape.plan(layout: layout(entries: seededTree())).fingerprint)
    }

    func testHistoryStatementNamesBothBackupDirsAndTheConsequence() {
        let lines = Reshape.historyConsequence(
            remote: "PCloud Syncs",
            primaryName: "iCloud Drive — PCloud Syncs",
            primaryBackupDir: ".previous-versions/iCloud Drive",
            companionName: "iCloud Drive — PCloud Syncs — App Data",
            companionBackupDir: ".previous-versions/iCloud Drive-Apps"
        )
        let text = lines.joined(separator: "\n")
        XCTAssertTrue(text.contains("NOT moved, merged or deleted"), text)
        XCTAssertTrue(text.contains(".previous-versions/iCloud Drive/"), text)
        XCTAssertTrue(text.contains(".previous-versions/iCloud Drive-Apps/"), text)
        XCTAssertTrue(text.contains("Time Portal will stop finding pre-reshape versions"), text)
        XCTAssertTrue(text.contains("still on PCloud Syncs"), text)
    }

    func testHistoryStatementIsStillHonestWithVersioningOff() {
        let lines = Reshape.historyConsequence(
            remote: "Stronghold", primaryName: "A", primaryBackupDir: nil,
            companionName: "B", companionBackupDir: nil
        )
        XCTAssertFalse(lines.isEmpty)
        XCTAssertTrue(lines.joined().contains("NOT moved, merged or deleted"))
    }

    // MARK: - Journal bookkeeping

    func testJournalRecordsCompletionOnceAndFlagsTheFolderItCreated() {
        var journal = Reshape.Journal(destinationKey: "PCloud Syncs:iCloud Drive")
        let mkdir = Reshape.Operation(
            id: Reshape.Operation.makeID(kind: .createCloudDocsFolder, name: "com~apple~CloudDocs"),
            kind: .createCloudDocsFolder, sourcePath: "iCloud Drive/com~apple~CloudDocs",
            targetPath: "iCloud Drive/com~apple~CloudDocs", isDirectory: true, byteCount: 0, fileCount: 0
        )
        XCTAssertFalse(journal.createdCloudDocsFolder)
        journal.markCompleted(mkdir)
        journal.markCompleted(mkdir)
        XCTAssertTrue(journal.createdCloudDocsFolder)
        XCTAssertEqual(journal.completedOperationIDs, ["mkdir:com~apple~CloudDocs"])
        XCTAssertFalse(journal.isFinished)
    }

    func testJournalRoundTripsThroughItsStore() {
        let suiteName = "ICloudDestinationReshapeTests-\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suiteName) else { return XCTFail("no suite") }
        defer { defaults.removePersistentDomain(forName: suiteName) }

        var journal = Reshape.Journal(destinationKey: "Fortified:Backup/iCloud Drive")
        journal.createdCloudDocsFolder = true
        journal.completedOperationIDs = ["mkdir:com~apple~CloudDocs", "demote:Documents"]
        ICloudReshapeJournalStore.save(journal, defaults: defaults)

        XCTAssertEqual(ICloudReshapeJournalStore.journal(for: journal.destinationKey, defaults: defaults), journal)
        XCTAssertNil(ICloudReshapeJournalStore.journal(for: "Nowhere:x", defaults: defaults))

        XCTAssertTrue(ICloudReshapeJournalStore.completedKeys(defaults: defaults).isEmpty)
        ICloudReshapeJournalStore.markCompleted(journal.destinationKey, defaults: defaults)
        ICloudReshapeJournalStore.markCompleted(journal.destinationKey, defaults: defaults)
        XCTAssertEqual(ICloudReshapeJournalStore.completedKeys(defaults: defaults), [journal.destinationKey])
    }

    // MARK: - Unreachable destinations
    //
    //  The field report these exist for: the dry run sat on "Reading
    //  destination 1 of 5" forever with the other four on "waiting", because
    //  the first destination was a `__device_…` remote — a folder on a Mac —
    //  that was not answering. One unreachable destination gated four healthy
    //  ones and the user could not tell hung from slow.
    //
    //  Two properties are being pinned here, and they pull in opposite
    //  directions, which is exactly why both need a test:
    //
    //    1. a destination that cannot be read is a REFUSAL and the sweep
    //       CONTINUES — refusing is what this whole subsystem does with
    //       anything it cannot prove, and stopping the run over one of them
    //       loses the other four plans;
    //    2. …unless the abandoned listing is still holding the one serial queue
    //       every rclone call in the app shares, in which case asking the next
    //       destination would block for exactly as long and then report a
    //       HEALTHY destination as unreachable. A false accusation about
    //       somebody's backup is worse than the hang it replaced, so the
    //       remaining destinations are recorded as not-read instead.

    /// Records what a sweep did, so the assertions can be about the policy
    /// rather than about plumbing.
    @MainActor
    private final class SweepRecorder {
        var attempted: [String] = []
        var skipped: [(key: String, reason: ICloudDestinationReshape.ProbeSkipReason)] = []
        var skippedKeys: [String] { skipped.map(\.key) }
    }

    private let sweepKeys = [
        "PCloud Syncs:iCloud Drive",
        "Fortified:Backup/iCloud Drive",
        "Stronghold:Backup/iCloud Drive",
    ]

    /// PROPERTY 1. The first destination never answers; the queue behind it
    /// comes back free. Every remaining destination is still read, and the
    /// unreachable one is a refusal that changes nothing.
    @MainActor
    func testAnUnreachableDestinationRefusesAndTheProbeReadsTheRest() async {
        let recorder = SweepRecorder()
        let sweep = Reshape.BoundedProbeSweep(
            attempt: { key in
                recorder.attempted.append(key)
                return key == self.sweepKeys[0] ? .timedOut : .planned
            },
            // The abandoned Go call came back: the queue is free.
            queueIsStillHeld: { false },
            isCancelled: { false },
            isOutOfTime: { false },
            skip: { key, reason in recorder.skipped.append((key, reason)) }
        )

        await sweep.run(keys: sweepKeys)

        XCTAssertEqual(recorder.attempted, sweepKeys,
                       "one unreachable destination must not gate the ones behind it")
        XCTAssertTrue(recorder.skipped.isEmpty, "nothing should have been skipped: \(recorder.skippedKeys)")

        // …and what the unreadable one produces is a refusal with zero
        // operations, exactly like every other refusal in this file.
        var plan = Reshape.Plan(
            destinationKey: sweepKeys[0], remote: "PCloud Syncs", destinationPath: "iCloud Drive",
            backendType: "pcloud", capability: .serverSideRename
        )
        plan.refusals = [Reshape.listingTimedOutRefusal(path: "iCloud Drive", seconds: 45)]
        XCTAssertTrue(plan.isNoOp)
        XCTAssertFalse(plan.willRun)
        let text = Reshape.render(plan).joined(separator: "\n")
        XCTAssertTrue(text.contains("NOTHING WILL BE CHANGED"), text)
        XCTAssertTrue(text.contains("45 seconds"), text)
    }

    /// PROPERTY 2. The first destination never answers AND its Go call still
    /// holds the shared queue. Nothing else may be asked — and every
    /// destination that was not asked says so, by name, rather than vanishing
    /// from the list or reading as fine.
    @MainActor
    func testAWedgedQueueStopsTheProbeAskingRatherThanBlamingHealthyDestinations() async {
        let recorder = SweepRecorder()
        let sweep = Reshape.BoundedProbeSweep(
            attempt: { key in
                recorder.attempted.append(key)
                return key == self.sweepKeys[0] ? .timedOut : .planned
            },
            queueIsStillHeld: { true },
            isCancelled: { false },
            isOutOfTime: { false },
            skip: { key, reason in recorder.skipped.append((key, reason)) }
        )

        await sweep.run(keys: sweepKeys)

        XCTAssertEqual(recorder.attempted, [sweepKeys[0]],
                       "no further Go call may be issued behind a wedged queue")
        XCTAssertEqual(recorder.skippedKeys, Array(sweepKeys.dropFirst()))
        for entry in recorder.skipped {
            XCTAssertEqual(entry.reason, .blocked(by: sweepKeys[0]))
        }

        // The refusal names the blocker, so the user knows which destination to
        // go and look at rather than which four to distrust.
        let refusal = Reshape.listingBlockedRefusal(by: "iCloud - Ark")
        XCTAssertTrue(refusal.explanation.contains("iCloud - Ark"), refusal.explanation)
        XCTAssertTrue(refusal.explanation.contains("never read"), refusal.explanation)
    }

    /// A queue already wedged by a PREVIOUS run — a Cancel or a timeout whose
    /// Go call never came back — means this run issues nothing at all.
    @MainActor
    func testAQueueWedgedByAnEarlierRunMeansNothingIsAsked() async {
        let recorder = SweepRecorder()
        let sweep = Reshape.BoundedProbeSweep(
            attempt: { key in
                recorder.attempted.append(key)
                return .planned
            },
            queueIsStillHeld: { true },
            isCancelled: { false },
            isOutOfTime: { false },
            skip: { key, reason in recorder.skipped.append((key, reason)) }
        )

        await sweep.run(keys: sweepKeys, initiallyBlockedBy: "Stronghold:Backup/iCloud Drive")

        XCTAssertTrue(recorder.attempted.isEmpty)
        XCTAssertEqual(recorder.skippedKeys, sweepKeys)
    }

    /// Cancel lands DURING a listing now, not between two of them. The
    /// destination being read is cancelled, and so is everything after it.
    @MainActor
    func testCancellingMidListingCancelsThatDestinationAndTheRest() async {
        let recorder = SweepRecorder()
        var cancelled = false
        let sweep = Reshape.BoundedProbeSweep(
            attempt: { key in
                recorder.attempted.append(key)
                // The user presses Cancel while the FIRST destination is being
                // listed; the runner abandons the wait and reports it.
                cancelled = true
                return .cancelled
            },
            queueIsStillHeld: { false },
            isCancelled: { cancelled },
            isOutOfTime: { false },
            skip: { key, reason in recorder.skipped.append((key, reason)) }
        )

        await sweep.run(keys: sweepKeys)

        XCTAssertEqual(recorder.attempted, [sweepKeys[0]])
        XCTAssertEqual(recorder.skippedKeys, sweepKeys)
        XCTAssertTrue(recorder.skipped.allSatisfy { $0.reason == .cancelled })
    }

    /// The whole-run budget is a backstop: destinations it did not reach are
    /// recorded as not read, never as read-and-fine.
    @MainActor
    func testTheProbeBudgetStopsTheSweepAndSaysWhichDestinationsWentUnread() async {
        let recorder = SweepRecorder()
        let sweep = Reshape.BoundedProbeSweep(
            attempt: { key in
                recorder.attempted.append(key)
                return .planned
            },
            queueIsStillHeld: { false },
            isCancelled: { false },
            isOutOfTime: { recorder.attempted.count >= 2 },
            skip: { key, reason in recorder.skipped.append((key, reason)) }
        )

        await sweep.run(keys: sweepKeys)

        XCTAssertEqual(recorder.attempted, Array(sweepKeys.prefix(2)))
        XCTAssertEqual(recorder.skippedKeys, [sweepKeys[2]])
        XCTAssertEqual(recorder.skipped.first?.reason, .outOfTime)
        XCTAssertTrue(Reshape.listingOutOfTimeRefusal(seconds: 240).explanation.contains("240-second limit"))
    }

    /// Every timeout-shaped refusal is a `destinationUnreadable`, which is an
    /// EXISTING refusal with existing behaviour — it emits no operations and
    /// its plan text says nothing will change. A new refusal case would have
    /// needed every consumer of `Refusal` re-checked.
    func testEveryUnreadableRefusalIsTheSameOldRefusalAndPlansNothing() {
        let refusals = [
            Reshape.listingTimedOutRefusal(path: "iCloud Drive", seconds: 45),
            Reshape.listingBlockedRefusal(by: "iCloud - Ark"),
            Reshape.listingOutOfTimeRefusal(seconds: 240),
        ]
        for refusal in refusals {
            guard case .destinationUnreadable = refusal else {
                return XCTFail("\(refusal) is not a destinationUnreadable")
            }
            var plan = Reshape.Plan(
                destinationKey: "PCloud Syncs:iCloud Drive", remote: "PCloud Syncs",
                destinationPath: "iCloud Drive", backendType: "pcloud", capability: .serverSideRename
            )
            plan.refusals = [refusal]
            XCTAssertTrue(plan.operations.isEmpty)
            XCTAssertFalse(plan.willRun)
            XCTAssertTrue(Reshape.render(plan).contains { $0.contains("NOTHING WILL BE CHANGED") })
            XCTAssertTrue(refusal.explanation.hasSuffix("Nothing was changed."), refusal.explanation)
        }
    }

    // MARK: - Probe order

    /// The order is a heuristic about WHO GOES FIRST and nothing else. Every
    /// key handed in comes back out exactly once — a destination that is
    /// probably dead is read last, never dropped, never hidden.
    func testProbeOrderReadsPeerDeviceDestinationsLastWithoutDroppingAny() {
        let own = "__device_11111111-1111-1111-1111-111111111111__"
        let peer = "__device_A97A4AF2-E262-4B74-AB54-8EE375EE1026__"
        let keys = [
            "\(peer)Ark-crypt-encrypted:iCloud Drive",
            "\(own)Local Vault:iCloud Drive",
            "PCloud Syncs:iCloud Drive",
            "\(peer)Other Mac:Backup/iCloud Drive",
            "Stronghold:Backup/iCloud Drive",
        ]

        let ordered = Reshape.probeOrder(keys: keys, ownDevicePrefix: own)

        XCTAssertEqual(Set(ordered), Set(keys), "probeOrder must not add or drop destinations")
        XCTAssertEqual(ordered.count, keys.count)
        XCTAssertEqual(ordered, [
            "PCloud Syncs:iCloud Drive",
            "Stronghold:Backup/iCloud Drive",
            "\(own)Local Vault:iCloud Drive",
            "\(peer)Ark-crypt-encrypted:iCloud Drive",
            "\(peer)Other Mac:Backup/iCloud Drive",
        ])
    }

    func testProbeOrderIsStableWithinATierAndSurvivesAnUnknownDevicePrefix() {
        let keys = ["A:one", "B:two", "C:three"]
        XCTAssertEqual(Reshape.probeOrder(keys: keys, ownDevicePrefix: ""), keys)
        XCTAssertEqual(Reshape.probeOrder(keys: [], ownDevicePrefix: "__device_x__"), [])
    }

    /// The row's headline comes from the sync name; the fs string is split for
    /// the quiet second line. rclone remote names cannot contain a colon, so
    /// the FIRST one is the separator — a destination path certainly can.
    func testDestinationKeysSplitAtTheFirstColon() {
        let key = "__device_A97A4AF2__Ark-crypt-encrypted:iCloud Drive/Apps"
        XCTAssertEqual(Reshape.remoteName(ofKey: key), "__device_A97A4AF2__Ark-crypt-encrypted")
        XCTAssertEqual(Reshape.path(ofKey: key), "iCloud Drive/Apps")
        XCTAssertEqual(Reshape.remoteName(ofKey: "local:"), "local")
        XCTAssertEqual(Reshape.path(ofKey: "local:"), "")
        XCTAssertEqual(Reshape.remoteName(ofKey: "no-colon"), "no-colon")
        XCTAssertEqual(Reshape.path(ofKey: "no-colon"), "")
    }

    // MARK: - Repair progress
    //
    //  The requirement in the owner's words: "a progress bar showing overall
    //  repair progress to prevent the feeling of it being infinitely stuck".
    //  Two properties make that true and neither is free:
    //
    //    1. it is DETERMINATE — both numbers are known before the first move,
    //       so the bar has a real fraction rather than a spinner;
    //    2. it only ever moves FORWARD. A bar that jumps backwards at a
    //       destination boundary is worse than no bar, and the boundary is
    //       exactly where a naive per-destination fraction resets to zero.

    /// The schedule for the three real-world destinations, sized the way the
    /// runner sizes it: every operation, plus the verify-and-merge tail.
    private func schedule(operationCounts: [Int]) -> Reshape.RepairSchedule {
        Reshape.RepairSchedule(plans: Self.realWorldShapes.enumerated().map { index, shape in
            (key: "\(shape.remote):\(shape.destination)",
             name: shape.remote,
             operationCount: operationCounts[index])
        })
    }

    /// THE property. Walk every step of every destination in the order the
    /// runner walks them and require the progress never to go backwards, never
    /// to leave 0…1, and to arrive at exactly 1.
    func testProgressIsMonotonicAcrossAMultiDestinationRepair() {
        let counts = [22, 4, 9]
        let schedule = schedule(operationCounts: counts)

        // operations + 1 tail per destination.
        XCTAssertEqual(schedule.totalSteps, counts.reduce(0) { $0 + $1 + 1 })
        XCTAssertEqual(schedule.destinationCount, 3)

        var previousCompleted = -1
        var previousFraction = -1.0
        var seen = 0

        for (destinationIndex, count) in counts.enumerated() {
            // Every operation, then the tail step the runner publishes after
            // the last one.
            for stepIndex in 0...count {
                guard let progress = schedule.progress(
                    destinationIndex: destinationIndex,
                    stepIndex: stepIndex,
                    description: "Moving something"
                ) else {
                    return XCTFail("no progress for destination \(destinationIndex) step \(stepIndex)")
                }
                seen += 1

                XCTAssertGreaterThan(progress.completedSteps, previousCompleted,
                                     "progress went backwards at destination \(destinationIndex), step \(stepIndex)")
                XCTAssertGreaterThanOrEqual(progress.fraction, previousFraction,
                                            "the bar went backwards at destination \(destinationIndex)")
                XCTAssertGreaterThanOrEqual(progress.fraction, 0)
                XCTAssertLessThanOrEqual(progress.fraction, 1)
                XCTAssertEqual(progress.totalSteps, schedule.totalSteps,
                               "the total must not move once the repair has started")
                XCTAssertEqual(progress.destinationNumber, destinationIndex + 1)
                XCTAssertEqual(progress.stepNumber, stepIndex + 1)
                XCTAssertEqual(progress.stepCount, count + 1)

                previousCompleted = progress.completedSteps
                previousFraction = progress.fraction
            }
        }

        XCTAssertEqual(seen, schedule.totalSteps, "every step must be reachable")

        // The bar reaches its end rather than stopping one step short of it.
        let done = schedule.completed()
        XCTAssertEqual(done.completedSteps, schedule.totalSteps)
        XCTAssertEqual(done.fraction, 1, accuracy: 0.000_001)
        XCTAssertGreaterThanOrEqual(done.completedSteps, previousCompleted)
    }

    /// The crossing itself, stated on its own: the first step of destination 2
    /// must be further along than the LAST step of destination 1, which is the
    /// thing a per-destination fraction gets wrong.
    func testProgressDoesNotResetAtADestinationBoundary() {
        let schedule = schedule(operationCounts: [3, 3, 3])
        let lastOfFirst = schedule.progress(destinationIndex: 0, stepIndex: 3, description: "x")
        let firstOfSecond = schedule.progress(destinationIndex: 1, stepIndex: 0, description: "y")

        XCTAssertEqual(lastOfFirst?.completedSteps, 3)
        XCTAssertEqual(firstOfSecond?.completedSteps, 4)
        XCTAssertGreaterThan(firstOfSecond?.fraction ?? 0, lastOfFirst?.fraction ?? 1)
        XCTAssertEqual(schedule.stepsBefore(destinationIndex: 2), 8)
    }

    /// The line under the bar names the step, the destination and where it sits
    /// — "Moving Documents on Stronghold — 4 of 22" — because "Repairing…" with
    /// no number is the thing that feels infinitely stuck.
    func testProgressSaysWhatIsHappeningAndHowFarAlong() {
        let schedule = Reshape.RepairSchedule(
            plans: [(key: "Stronghold:Backup/iCloud Drive", name: "Stronghold", operationCount: 21)]
        )
        let progress = schedule.progress(destinationIndex: 0, stepIndex: 3,
                                         description: "Moving ‘Documents’")
        XCTAssertEqual(progress?.headline, "Moving ‘Documents’ on Stronghold — 4 of 22")
        XCTAssertEqual(progress?.overallLine, "Step 4 of 22 overall")
    }

    /// Every step of a real plan has words a person can read, and none of them
    /// is an operation id.
    func testEveryOperationHasAStepDescriptionInPlainWords() {
        let plan = Reshape.plan(layout: layout(entries: seededTree()))
        XCTAssertFalse(plan.operations.isEmpty)
        for operation in plan.operations {
            let step = operation.stepDescription
            XCTAssertFalse(step.isEmpty, operation.id)
            XCTAssertFalse(step.contains(":"), "‘\(step)’ reads like an operation id")
            XCTAssertFalse(step.contains("→"), step)
        }
    }

    /// An empty schedule must not divide by zero — the window renders the bar
    /// before the first step is published.
    func testAnEmptyScheduleIsHarmless() {
        let schedule = Reshape.RepairSchedule()
        XCTAssertEqual(schedule.totalSteps, 0)
        XCTAssertNil(schedule.progress(destinationIndex: 0, stepIndex: 0, description: "x"))
        XCTAssertEqual(schedule.completed().fraction, 0)
    }

    // MARK: - Failure is loud, specific and actionable

    /// A mid-repair failure has to answer four questions without the user
    /// opening a log: which destination, which step, what state it is in now,
    /// and what to do about it.
    func testAMidRepairFailureNamesTheStepTheStateAndTheWayForward() {
        let failure = Reshape.repairFailure(
            destinationKey: "Stronghold:Backup/iCloud Drive",
            destinationName: "iCloud Drive — Stronghold",
            stepDescription: "Moving app data ‘com~apple~Pages’ up",
            stepNumber: 12,
            stepCount: 23,
            completedSteps: 11,
            sourcePath: "Backup/iCloud Drive/Apps/com~apple~Pages",
            targetPath: "Backup/iCloud Drive/com~apple~Pages",
            reason: "rate limited by the provider",
            pausedSyncNames: ["iCloud Drive — Stronghold", "iCloud Drive — Stronghold — App Data"]
        )

        XCTAssertTrue(failure.headline.contains("iCloud Drive — Stronghold"), failure.headline)
        XCTAssertTrue(failure.headline.contains("step 12 of 23"), failure.headline)
        XCTAssertTrue(failure.headline.contains("com~apple~Pages"), failure.headline)

        let state = failure.state.joined(separator: " ")
        XCTAssertTrue(state.contains("first 11 steps"), state)
        XCTAssertTrue(state.contains("Backup/iCloud Drive/Apps/com~apple~Pages"), state)
        XCTAssertTrue(state.contains("Backup/iCloud Drive/com~apple~Pages"), state)
        XCTAssertTrue(state.contains("nothing was deleted"), state)
        XCTAssertTrue(state.contains("No later step"), state)
        XCTAssertTrue(state.contains("switched off"), state)

        // Resume is the primary remedy, and it is FIRST. It is now ONE press
        // rather than two — but it is the same remedy, and it still names the
        // re-read, which is the protection that makes resuming safe.
        XCTAssertTrue(failure.remedies.first?.contains("Press ‘Retry’") == true,
                      failure.remedies.first ?? "")
        XCTAssertTrue(failure.remedies.first?.contains("re-reads the destination as it is NOW") == true,
                      failure.remedies.first ?? "")
        XCTAssertTrue(failure.remedies.first?.contains("cannot repeat a step that already finished") == true,
                      failure.remedies.first ?? "")
        // …and a manual path exists, naming both paths rather than telling the
        // user to go and find them.
        let manual = failure.remedies.joined(separator: " ")
        XCTAssertTrue(manual.contains("by hand"), manual)
        XCTAssertTrue(manual.contains("two copies"), manual)
        XCTAssertTrue(manual.contains("Backup/iCloud Drive/Apps/com~apple~Pages"), manual)
        XCTAssertTrue(manual.contains("Do not switch the app-data backup back on"), manual)
        XCTAssertGreaterThanOrEqual(failure.remedies.count, 4)
    }

    /// A failure before the first move says so rather than implying half the
    /// destination has been rearranged.
    func testAFailureBeforeAnythingMovedSaysNothingWasMoved() {
        let failure = Reshape.repairFailure(
            destinationKey: "PCloud Syncs:iCloud Drive",
            destinationName: "iCloud - Offsite",
            stepDescription: "Last-moment safety check",
            stepNumber: 1, stepCount: 8, completedSteps: 0,
            sourcePath: "iCloud Drive", targetPath: nil,
            reason: "a backup started while this was waiting.",
            pausedSyncNames: []
        )
        XCTAssertTrue(failure.state.first?.contains("Nothing at this destination has been moved") == true,
                      failure.state.first ?? "")
        // No manual two-copy instruction when there is no move to reconcile.
        XCTAssertFalse(failure.remedies.joined().contains("two copies"))
        XCTAssertTrue(failure.remedies.first?.contains("Press ‘Retry’") == true)
    }

    // MARK: - The default view is one line per destination

    /// What the window shows before anybody opens the details: a sentence, not
    /// a trace. The trace still exists and is still verbatim — see
    /// `testRenderedPlanNamesEverySingleOperation`.
    func testSummaryLineIsOneReadableSentencePerDestination() {
        let measured = Reshape.plan(layout: layout(entries: seededTree()))
        let line = Reshape.summaryLine(for: measured, name: "iCloud - Offsite")
        XCTAssertTrue(line.hasPrefix("iCloud - Offsite — "), line)
        XCTAssertTrue(line.contains("5 moves"), line)
        XCTAssertFalse(line.contains("Backend:"), line)
        XCTAssertFalse(line.contains("→"), line)

        // A metered backend says so in the same sentence.
        let metered = Reshape.plan(layout: layout(backend: "s3", entries: seededTree()))
        XCTAssertTrue(Reshape.summaryLine(for: metered, name: "Arc").contains("re-written at the provider"))

        // A finished one says it is finished, and says nothing about moves.
        let done = Reshape.plan(layout: layout(entries: reshapedTree()))
        XCTAssertEqual(Reshape.summaryLine(for: done, name: "Ark"), "Ark — already merged, nothing to do.")
    }

    /// A destination that can't be repaired gets ONE line saying why, and stays
    /// visible. The user must know Ark and Arc were skipped.
    func testSkipLineExplainsItselfInOneSentence() {
        let blocked = Reshape.plan(layout: layout(backend: "http", entries: seededTree()))
        let line = Reshape.skipLine(for: "iCloud - Arc", refusals: blocked.refusals)
        XCTAssertTrue(line.hasPrefix("iCloud - Arc — "), line)
        XCTAssertTrue(line.contains("without downloading and re-uploading"), line)

        // More than one reason is counted rather than concatenated into a wall.
        let two = Reshape.skipLine(for: "iCloud - Ark",
                                   refusals: [.appsFolderMissing, .pairNotFound])
        XCTAssertTrue(two.contains("1 more reason in the details"), two)

        // A destination that is skipped for a HAPPY reason has no refusal to
        // quote, and must not read as one.
        let done = Reshape.skipLine(for: "Ark", refusals: [])
        XCTAssertEqual(done, "Ark — nothing to repair.")
    }

    /// The 18 refusals every one of which must still say something. A refusal
    /// with an empty explanation is a destination the user is told nothing
    /// about, which is the failure mode this whole file is written against.
    func testEveryRefusalCaseExplainsItselfIncludingTheNewOnes() {
        let all: [ICloudDestinationReshape.Refusal] = [
            .appsFolderMissing, .appsIsNotADirectory, .cloudDocsFolderAlreadyExists,
            .nameCollision(names: ["Desktop"]), .cloudDocsContainerInsideApps,
            .reservedNameAtDestination(names: [".enterspace"]),
            .versionStoreInsideAppsFolder(names: [".previous-versions"]),
            .appsFolderEmpty, .destinationEmpty, .listingIncomplete,
            .backendCannotMoveServerSide(type: "http"), .backendUnrecognized(type: "new"),
            .journalContradictsTree(details: ["x"]), .syncIsRunning(names: ["A"]),
            .pairNotFound, .collapseWouldNotFollow(reason: "because."),
            .localDestinationNotSupported, .destinationUnreadable(message: "no."),
        ]
        XCTAssertEqual(all.count, 18)
        for refusal in all {
            XCTAssertFalse(refusal.explanation.isEmpty, "\(refusal)")
            XCTAssertTrue(refusal.explanation.count > 30, "\(refusal): \(refusal.explanation)")
        }
        // The two that changed meaning still say what they now protect.
        XCTAssertTrue(ICloudDestinationReshape.Refusal
            .versionStoreInsideAppsFolder(names: [".previous-versions"])
            .explanation.contains("break every one of those records"))
        XCTAssertTrue(ICloudDestinationReshape.Refusal
            .reservedNameAtDestination(names: [".enterspace"])
            .explanation.contains("both at the top of the destination and inside"))
    }
    // MARK: - A loose file at the top level is moved as a file
    //
    // Top-level entries are not all directories. `Desktop.rclonelink` is
    // rclone's placeholder for a symlink, and loose files can sit beside the
    // folders. Running one through the folder path created a DIRECTORY named
    // after the file, moved nothing into it, and then aimed an rmdir at the
    // file's own path — a delete pointed at data, stopped only by the backend
    // declining it. The plan must mark these as files so the executor can
    // branch, and this is the assertion that keeps it doing so.

    func testAnRcloneSymlinkPlaceholderIsPlannedAsAFile() {
        let layout = shallowLayout(entries: [
            Entry(path: "Desktop.rclonelink", isDirectory: false, size: 61),
            Entry(path: "Documents", isDirectory: true),
            Entry(path: Reshape.appsFolderName, isDirectory: true),
            Entry(path: "\(Reshape.appsFolderName)/com~apple~Numbers", isDirectory: true),
        ])
        let plan = Reshape.plan(layout: layout)
        let move = plan.operations.first { $0.sourcePath.hasSuffix("Desktop.rclonelink") }
        let symlink = try? XCTUnwrap(move)
        XCTAssertNotNil(symlink, "the symlink placeholder must still be filed")
        XCTAssertEqual(symlink?.isDirectory, false,
                       "a .rclonelink is a FILE — moving it as a folder rmdirs its own path")
    }

    func testAFolderAtTheTopLevelIsStillPlannedAsAFolder() {
        let layout = shallowLayout(entries: [
            Entry(path: "Documents", isDirectory: true),
            Entry(path: "Documents/notes.md", isDirectory: false, size: 10),
            Entry(path: Reshape.appsFolderName, isDirectory: true),
            Entry(path: "\(Reshape.appsFolderName)/com~apple~Numbers", isDirectory: true),
        ])
        let plan = Reshape.plan(layout: layout)
        let move = plan.operations.first { $0.sourcePath.hasSuffix("Documents") }
        XCTAssertEqual(move?.isDirectory, true)
    }


    // MARK: - An interrupted repair: stale record vs. two copies
    //
    // These need opposite answers, and the planner used to refuse on both
    // because it never looked inside com~apple~CloudDocs. It blocked a whole
    // destination on a record that was simply wrong.

    func testAStaleInterruptedRecordIsResolvedNotRefused() {
        // Recorded as demoted, still at the top level, NOT in CloudDocs: the
        // move never happened. Plan it again.
        let layout = Reshape.makeShallowLayout(
            remote: "Fortified",
            destinationPath: "Backup/iCloud Drive",
            backendType: "sftp",
            rootEntries: [
                .init(name: "Cold Storage", isDirectory: true, size: 0),
                .init(name: Reshape.cloudDocsFolderName, isDirectory: true, size: 0),
                .init(name: Reshape.appsFolderName, isDirectory: true, size: 0),
            ],
            appsEntries: [.init(name: "com~apple~Numbers", isDirectory: true, size: 0)],
            cloudDocsEntries: [],   // looked, and it is not in there
            listingComplete: true)

        var journal = Reshape.Journal(destinationKey: "Fortified:Backup/iCloud Drive")
        // Ours, not the user's — otherwise the planner refuses on
        // `cloudDocsFolderAlreadyExists` and never reaches the journal check.
        journal.createdCloudDocsFolder = true
        journal.completedOperationIDs.append("demote:Cold Storage")

        let plan = Reshape.plan(layout: layout, journal: journal)
        XCTAssertFalse(plan.refusals.contains { if case .journalContradictsTree = $0 { return true }; return false },
                       "a stale record must not block the destination")
        XCTAssertTrue(plan.operations.contains { $0.sourcePath.hasSuffix("Cold Storage") },
                      "the move that never happened is planned again")
        XCTAssertFalse(plan.notes.isEmpty, "and the user is told the record was wrong")
    }

    func testTwoCopiesAreSetAsideRatherThanChosenBetween() {
        // Same record, but the name IS inside CloudDocs as well — the leftover
        // of an interrupted repair. Refusing was safe and a dead end: it left
        // the destination unrepairable until somebody did storage surgery by
        // hand. The third answer is to park the top-level copy: nothing
        // deleted, nothing overwritten, both copies still there, and the
        // decision still available later.
        let layout = Reshape.makeShallowLayout(
            remote: "Fortified",
            destinationPath: "Backup/iCloud Drive",
            backendType: "sftp",
            rootEntries: [
                .init(name: "Cold Storage", isDirectory: true, size: 0),
                .init(name: Reshape.cloudDocsFolderName, isDirectory: true, size: 0),
                .init(name: Reshape.appsFolderName, isDirectory: true, size: 0),
            ],
            appsEntries: [.init(name: "com~apple~Numbers", isDirectory: true, size: 0)],
            cloudDocsEntries: [.init(name: "Cold Storage", isDirectory: true, size: 0)],
            listingComplete: true)

        var journal = Reshape.Journal(destinationKey: "Fortified:Backup/iCloud Drive")
        journal.createdCloudDocsFolder = true
        journal.completedOperationIDs.append("demote:Cold Storage")

        let plan = Reshape.plan(layout: layout, journal: journal)

        XCTAssertTrue(plan.refusals.isEmpty, "a leftover copy must not block the destination for ever")

        let setAside = plan.operations.filter { $0.kind == .setAsideDuplicate }
        XCTAssertEqual(setAside.count, 1)
        XCTAssertEqual(setAside.first?.sourcePath, "Backup/iCloud Drive/Cold Storage",
                       "the TOP-LEVEL copy is the leftover; the one in CloudDocs stays")
        XCTAssertEqual(setAside.first?.targetPath,
                       "Backup/iCloud Drive/\(Reshape.reservedHoldingFolder)/\(Reshape.interruptedRepairFolderName)/Cold Storage")

        // And it must not ALSO be demoted — that would move one copy onto the
        // other, which is the collision this exists to avoid.
        XCTAssertFalse(plan.operations.contains {
            $0.kind == .demote && $0.sourcePath.hasSuffix("Cold Storage")
        })
        XCTAssertFalse(plan.notes.isEmpty, "and the user is told what was parked and where")
    }

    func testNotHavingLookedIsNotTheSameAsNotBeingThere() {
        // `cloudDocsEntries: nil` means the listing was not taken. That must
        // refuse, exactly as before — the whole bug was treating an unknown as
        // an answer.
        let layout = Reshape.makeShallowLayout(
            remote: "Fortified",
            destinationPath: "Backup/iCloud Drive",
            backendType: "sftp",
            rootEntries: [
                .init(name: "Cold Storage", isDirectory: true, size: 0),
                .init(name: Reshape.cloudDocsFolderName, isDirectory: true, size: 0),
                .init(name: Reshape.appsFolderName, isDirectory: true, size: 0),
            ],
            appsEntries: [.init(name: "com~apple~Numbers", isDirectory: true, size: 0)],
            cloudDocsEntries: nil,
            listingComplete: true)

        var journal = Reshape.Journal(destinationKey: "Fortified:Backup/iCloud Drive")
        // Ours, not the user's — otherwise the planner refuses on
        // `cloudDocsFolderAlreadyExists` and never reaches the journal check.
        journal.createdCloudDocsFolder = true
        journal.completedOperationIDs.append("demote:Cold Storage")

        let plan = Reshape.plan(layout: layout, journal: journal)
        XCTAssertTrue(plan.refusals.contains { if case .journalContradictsTree = $0 { return true }; return false })
    }


    // MARK: - Concurrency has to be chosen per backend
    //
    // Every transfer and check against an sftp remote is a CHANNEL on an SSH
    // connection. OpenSSH ships MaxSessions 10; ask for 32 transfers and 64
    // checkers and the daemon refuses connections, and fail2ban reads the
    // pattern as an attack and bans the address. Reported from a real NAS.

    // ICloudReshapeRunner is macOS-only (the reshape runs on the Mac).
    #if os(macOS)
    func testSFTPStaysUnderOpenSSHDefaultSessionLimits() {
        let sftp = ICloudReshapeRunner.syncMoveConcurrency(for: "sftp")
        XCTAssertLessThanOrEqual(sftp.transfers + sftp.checkers, 10,
                                 "peak channels must sit under OpenSSH's default MaxSessions of 10")
        XCTAssertGreaterThan(sftp.transfers, 1, "but not so low the move crawls")
    }

    func testObjectStoresKeepTheWideSettings() {
        // These are HTTP requests, not SSH channels; the server expects volume.
        for backend in ["s3", "b2", "pcloud", "drive", ""] {
            let c = ICloudReshapeRunner.syncMoveConcurrency(for: backend)
            XCTAssertEqual(c.transfers, 32, "\(backend) should keep the wide setting")
            XCTAssertEqual(c.checkers, 64)
        }
    }

    func testCaseDoesNotChangeTheAnswer() {
        XCTAssertEqual(ICloudReshapeRunner.syncMoveConcurrency(for: "SFTP").transfers,
                       ICloudReshapeRunner.syncMoveConcurrency(for: "sftp").transfers)
    }
    #endif

}

// ICloudReshapeRunner (and so everything below) is macOS-only.
#if os(macOS)

// MARK: - Retry
//
//  WHY THIS CLASS EXISTS
//  ---------------------
//  The field report: this user's remotes threw `connection lost`, `pcloud
//  error: Internal error. Try again later. (5000)` and `chtimes …: no such file
//  or directory` several times in a single day. Before retrying existed, any one
//  of those ended a 22-move repair and left the destination half-reshaped, which
//  is the exact state this whole subsystem is built to avoid.
//
//  Retrying is also the most dangerous thing that has been added to this file,
//  because a second attempt at a move is how one folder becomes two. So the
//  properties pinned here pull in opposite directions on purpose:
//
//    1. a transient failure IS retried, and the step then succeeds;
//    2. a structural one is NOT — not once, not ever, whatever its text says;
//    3. a retry RE-OBSERVES before it repeats, so a step that actually landed is
//       recorded rather than performed a second time;
//    4. and the whole thing is bounded, so a permanently failing "transient"
//       error terminates instead of looping.
//
//  All of it is driven through `RetryingStep`, which is pure and takes its
//  effects as closures — exactly like `BoundedProbeSweep` — so every branch is
//  exercised with no remote, no network and no Go library.

final class ICloudReshapeRetryTests: XCTestCase {

    private typealias Reshape = ICloudDestinationReshape
    private typealias Step = ICloudDestinationReshape.RetryingStep

    /// A plain error whose message is what the classifier will read, standing in
    /// for whatever rclone hands back.
    private struct RemoteError: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    /// Records everything one `RetryingStep` run did, so the assertions can be
    /// about the policy rather than about plumbing.
    @MainActor
    private final class StepRecorder {
        var performs = 0
        var observations = 0
        var waits: [TimeInterval] = []
        /// `(attempt, maxAttempts, previousFailure)` for each announcement.
        var announcements: [(attempt: Int, of: Int, previous: String?)] = []
        var announcedAttempts: [Int] { announcements.map(\.attempt) }
    }

    /// Build a step whose effects are entirely scripted.
    ///
    /// - Parameters:
    ///   - results: one entry per `performAndVerify` call. `nil` means success.
    ///   - observations: what the fresh look returns before each repeat.
    ///   - waitSucceeds: false simulates a cancellation during the backoff.
    @MainActor
    private func makeStep(
        recorder: StepRecorder,
        kind: Reshape.Operation.Kind = .promote,
        policy: Reshape.StepRetryPolicy = .standard,
        results: [String?],
        observations: [Result<Reshape.VerificationOutcome, Error>] = [],
        waitSucceeds: Bool = true
    ) -> Step {
        Step(
            policy: policy,
            kind: kind,
            performAndVerify: {
                let index = recorder.performs
                recorder.performs += 1
                let message = index < results.count ? results[index] : results.last ?? nil
                if let message { throw RemoteError(message: message) }
            },
            observe: {
                let index = recorder.observations
                recorder.observations += 1
                guard index < observations.count else { return .targetMissing }
                return try observations[index].get()
            },
            classify: { Reshape.failureKind(forMessage: $0.localizedDescription) },
            wait: { seconds, _ in
                recorder.waits.append(seconds)
                return waitSucceeds
            },
            announce: { attempt, of, previous in
                recorder.announcements.append((attempt, of, previous))
            }
        )
    }

    // MARK: 1. A transient failure is retried, and then succeeds

    /// THE CASE THE OWNER ASKED FOR. One blip must not cost the repair.
    @MainActor
    func testATransientFailureIsRetriedAndTheStepThenSucceeds() async {
        let recorder = StepRecorder()
        let step = makeStep(
            recorder: recorder,
            // Attempt 1 throws the exact string this user's remote threw;
            // attempt 2 succeeds.
            results: ["connection lost", nil],
            // …and the fresh look before the repeat shows nothing landed, so
            // repeating is safe.
            observations: [.success(.targetMissing)]
        )

        let outcome = await step.run()

        XCTAssertEqual(outcome, .succeeded(attempts: 2, reconciled: false))
        XCTAssertEqual(recorder.performs, 2, "the step must actually have been repeated")
        XCTAssertEqual(recorder.observations, 1, "the repeat must be preceded by exactly one fresh look")
        XCTAssertEqual(recorder.waits, [2], "one backoff, of the policy's first delay")
    }

    /// The other two errors from the same day, end to end.
    @MainActor
    func testThePCloudAndChtimesFailuresAreBothRetried() async {
        for message in [
            "pcloud error: Internal error. Try again later. (5000)",
            "chtimes /Volumes/Arc/Backup/x: no such file or directory",
        ] {
            let recorder = StepRecorder()
            let step = makeStep(
                recorder: recorder,
                results: [message, nil],
                observations: [.success(.targetMissing)]
            )
            let outcome = await step.run()
            XCTAssertEqual(outcome, .succeeded(attempts: 2, reconciled: false), message)
            XCTAssertEqual(recorder.performs, 2, message)
        }
    }

    // MARK: 2. Structural failures are never retried

    /// A refusal, a collision, a name already taken. Retrying cannot change any
    /// of them, so it must not delay the honest failure card by eight seconds.
    @MainActor
    func testAStructuralFailureIsNeverRetried() async {
        for message in [
            "‘com~apple~CloudDocs/Documents’ already exists",
            "permission denied",
            "the ‘Apps’ folder still contains one.log, so it will not be removed",
            "something nobody has ever classified",
        ] {
            let recorder = StepRecorder()
            let step = makeStep(recorder: recorder, results: [message, nil, nil])

            let outcome = await step.run()

            XCTAssertEqual(outcome, .failed(reason: message, attempts: 1), message)
            XCTAssertEqual(recorder.performs, 1, "structural: \(message)")
            XCTAssertTrue(recorder.waits.isEmpty, "structural failures must not back off: \(message)")
            XCTAssertEqual(recorder.observations, 0, message)
        }
    }

    /// A VERIFICATION MISMATCH is the one that must never be retried, because
    /// re-issuing a move on top of one is how a folder becomes two divergent
    /// copies. The runner classifies its own `ReshapeError` as structural BY
    /// TYPE, so the message it happens to carry is irrelevant — this pins that
    /// the classifier the runner installs behaves that way even when the text
    /// contains a transient marker.
    @MainActor
    func testAVerificationMismatchIsStructuralEvenWhenItsTextLooksTransient() async {
        let recorder = StepRecorder()
        let step = Step(
            policy: .standard,
            kind: .promote,
            performAndVerify: {
                recorder.performs += 1
                throw ICloudReshapeRunner.ReshapeError.sourceStillPresent(
                    source: "Backup/Apps/Pages", target: "Backup/Pages"
                )
            },
            observe: {
                recorder.observations += 1
                return .targetMissing
            },
            // Exactly the closure the runner installs.
            classify: { error in
                error is ICloudReshapeRunner.ReshapeError
                    ? .structural
                    : Reshape.failureKind(forMessage: error.localizedDescription)
            },
            wait: { seconds, _ in recorder.waits.append(seconds); return true },
            announce: { attempt, of, previous in
                recorder.announcements.append((attempt, of, previous))
            }
        )

        let outcome = await step.run()

        guard case .failed(_, let attempts) = outcome else {
            return XCTFail("a verification mismatch must fail rather than retry: \(outcome)")
        }
        XCTAssertEqual(attempts, 1)
        XCTAssertEqual(recorder.performs, 1, "a move must never be re-issued over a verification mismatch")
        XCTAssertTrue(recorder.waits.isEmpty)
    }

    /// Every `ReshapeError` case is structural, so none of them can be retried
    /// however the message reads.
    @MainActor
    func testEveryReshapeErrorIsStructuralByType() {
        let errors: [ICloudReshapeRunner.ReshapeError] = [
            .malformedOperation("promote:Pages"),
            .notFoundAfterOperation("Backup/Pages"),
            .sourceStillPresent(source: "Backup/Apps/Pages", target: "Backup/Pages"),
            .appsFolderNotEmpty(["one.log"]),
        ]
        for error in errors {
            // Erased first, exactly as the runner sees it at the catch site.
            let erased: Error = error
            let kind: Reshape.StepFailureKind = erased is ICloudReshapeRunner.ReshapeError
                ? .structural
                : Reshape.failureKind(forMessage: erased.localizedDescription)
            XCTAssertEqual(kind, .structural, "\(error)")
        }
    }

    // MARK: 3. A retry re-observes, and never moves the same folder twice

    /// The failure whose reply was lost: the move DID land, and the error said
    /// otherwise. The fresh look is what catches it, and the step is recorded
    /// rather than performed again.
    @MainActor
    func testARetryAcceptsAStepThatHadInFactCompletedRatherThanRepeatingIt() async {
        let recorder = StepRecorder()
        let step = makeStep(
            recorder: recorder,
            results: ["chtimes /x: no such file or directory", nil],
            observations: [.success(.satisfied)]
        )

        let outcome = await step.run()

        XCTAssertEqual(outcome, .succeeded(attempts: 2, reconciled: true))
        XCTAssertEqual(recorder.performs, 1, "THE POINT: a step that already landed must not be performed twice")
        XCTAssertEqual(recorder.observations, 1)
    }

    /// Both paths hold something. Repeating the move would move a folder onto a
    /// folder, so the retry stops instead — structurally, with attempts spent
    /// rather than exhausted.
    @MainActor
    func testAMoveWhoseSourceSurvivesIsNotRepeated() async {
        let recorder = StepRecorder()
        let step = makeStep(
            recorder: recorder,
            kind: .promote,
            results: ["connection lost", nil],
            observations: [.success(.sourceStillPresent)]
        )

        let outcome = await step.run()

        XCTAssertEqual(outcome, .ambiguous(attempts: 2))
        XCTAssertEqual(recorder.performs, 1, "nothing may be moved on top of a possible second copy")
    }

    /// "I could not look" is not "there is nothing there". A failed observation
    /// must never authorise a repeat.
    @MainActor
    func testAFailedLookIsNeverPermissionToRepeat() async {
        let recorder = StepRecorder()
        let step = makeStep(
            recorder: recorder,
            results: ["connection lost", nil, nil],
            observations: [
                .failure(RemoteError(message: "connection lost")),
                .failure(RemoteError(message: "connection lost")),
            ]
        )

        let outcome = await step.run()

        guard case .failed(_, let attempts) = outcome else {
            return XCTFail("an unobservable destination must not be repaired blind: \(outcome)")
        }
        XCTAssertEqual(attempts, 3)
        XCTAssertEqual(recorder.performs, 1, "the step must not be repeated while the destination cannot be read")
        XCTAssertEqual(recorder.observations, 2)
    }

    /// The full reconciliation table, per kind. This is the decision that keeps
    /// a retry from doubling a folder, so every cell is pinned.
    func testReconciliationNeverRepeatsAStepWhoseRepeatCouldDamageAnything() {
        // A move: satisfied is done, a missing target is safe to repeat, and a
        // surviving source is ambiguous — never repeatable.
        for kind in [Reshape.Operation.Kind.demote, .promote] {
            XCTAssertEqual(Reshape.reconciliation(for: kind, outcome: .satisfied), .done)
            XCTAssertEqual(Reshape.reconciliation(for: kind, outcome: .targetMissing), .repeatable)
            XCTAssertEqual(Reshape.reconciliation(for: kind, outcome: .sourceStillPresent), .ambiguous)
            XCTAssertEqual(Reshape.reconciliation(for: kind, outcome: .malformed), .ambiguous)
        }

        // The mkdir: absent means make it, present means it is made.
        XCTAssertEqual(Reshape.reconciliation(for: .createCloudDocsFolder, outcome: .satisfied), .done)
        XCTAssertEqual(Reshape.reconciliation(for: .createCloudDocsFolder, outcome: .targetMissing), .repeatable)

        // The ONE delete. "Still present" here means the rmdir did not happen,
        // and repeating is safe because `perform` re-checks that the folder is
        // empty first — that check is what protects the data, not this one.
        XCTAssertEqual(Reshape.reconciliation(for: .removeAppsFolder, outcome: .satisfied), .done)
        XCTAssertEqual(Reshape.reconciliation(for: .removeAppsFolder, outcome: .sourceStillPresent), .repeatable)
    }

    /// An emptied source folder that the backend would not remove is safe to
    /// repeat for EVERY kind — and must never be reported as "two copies".
    ///
    /// This is the state a whole-folder move leaves when the Go binding's
    /// purge of the source fails: it returns success regardless, so the step
    /// counts itself done and the husk is found later. Treating it like
    /// `sourceStillPresent` made the repair stop dead at step 1 on a
    /// destination where every byte had already arrived, and told the owner of
    /// a backup their data might have forked. An empty folder cannot be a
    /// second copy of anything.
    func testAnEmptiedSourceFolderIsRepeatableRatherThanAmbiguous() {
        for kind in [Reshape.Operation.Kind.demote, .promote,
                     .setAsideDuplicate, .removeAppsFolder] {
            XCTAssertEqual(Reshape.reconciliation(for: kind, outcome: .emptySourceRemains),
                           .repeatable,
                           "\(kind): an empty husk is another rmdir, not a choice between copies")
        }
    }

    /// The two messages must not be confusable: one says data may have forked,
    /// the other says it has not. Getting these the wrong way round is the
    /// difference between "you are fine" and "audit your backup by hand".
    func testTheEmptyHuskMessageDoesNotClaimTwoCopies() throws {
        let husk = ICloudReshapeRunner.ReshapeError.emptySourceRemains(
            source: "Backup/iCloud Drive/Documents",
            target: "Backup/iCloud Drive/com~apple~CloudDocs/Documents")
        let text = try XCTUnwrap(husk.errorDescription)
        XCTAssertFalse(text.lowercased().contains("two copies"),
                       "an empty folder is not a second copy")
        XCTAssertTrue(text.contains("nothing is lost") || text.contains("Nothing is duplicated"),
                      "it has to SAY the data is safe, not merely omit the alarm")

        let real = ICloudReshapeRunner.ReshapeError.sourceStillPresent(
            source: "Backup/iCloud Drive/Documents",
            target: "Backup/iCloud Drive/com~apple~CloudDocs/Documents")
        XCTAssertTrue(try XCTUnwrap(real.errorDescription).contains("two copies"),
                      "the genuinely ambiguous case must keep its warning")
    }

    // MARK: 4. Bounded

    /// A "transient" error that never clears must terminate, not loop.
    @MainActor
    func testRetriesAreBoundedWhenATransientErrorNeverClears() async {
        let recorder = StepRecorder()
        let step = makeStep(
            recorder: recorder,
            results: ["connection lost"],
            observations: [.success(.targetMissing), .success(.targetMissing)]
        )

        let outcome = await step.run()

        XCTAssertEqual(outcome, .failed(reason: "connection lost", attempts: 3))
        XCTAssertEqual(recorder.performs, 3, "three attempts, and not a fourth")
        XCTAssertEqual(recorder.waits, [2, 6], "two backoffs, growing")
        XCTAssertEqual(recorder.announcedAttempts, [1, 2, 3])
    }

    /// The backoff itself: bounded, growing, and capped.
    func testBackoffGrowsAndIsCapped() {
        let policy = Reshape.StepRetryPolicy.standard
        XCTAssertEqual(policy.maxAttempts, 3)
        XCTAssertEqual(policy.delay(beforeAttempt: 1), 0, "the first attempt never waits")
        XCTAssertEqual(policy.delay(beforeAttempt: 2), 2)
        XCTAssertEqual(policy.delay(beforeAttempt: 3), 6)
        // Eight seconds of added wall clock per step in the worst case.
        XCTAssertEqual(policy.delay(beforeAttempt: 2) + policy.delay(beforeAttempt: 3), 8)

        let steep = Reshape.StepRetryPolicy(maxAttempts: 8, firstDelay: 5, multiplier: 10, maxDelay: 20)
        XCTAssertEqual(steep.delay(beforeAttempt: 3), 20, "a long chain cannot compound into minutes")
        XCTAssertEqual(steep.delay(beforeAttempt: 8), 20)

        // A structural failure is refused at EVERY attempt number: the bound is
        // not what protects against them, the classification is.
        for attempt in 1...5 {
            XCTAssertFalse(policy.shouldRetry(afterAttempt: attempt, kind: .structural))
        }
        XCTAssertTrue(policy.shouldRetry(afterAttempt: 1, kind: .transient))
        XCTAssertTrue(policy.shouldRetry(afterAttempt: 2, kind: .transient))
        XCTAssertFalse(policy.shouldRetry(afterAttempt: 3, kind: .transient), "bounded")

        // A policy of one attempt is retrying switched off, not an infinite loop.
        XCTAssertFalse(Reshape.StepRetryPolicy(maxAttempts: 1).shouldRetry(afterAttempt: 1, kind: .transient))
    }

    /// Cancellation lands during the wait, and nothing is repeated after it.
    @MainActor
    func testCancellingDuringBackoffStopsRetryingImmediately() async {
        let recorder = StepRecorder()
        let step = makeStep(
            recorder: recorder,
            results: ["connection lost"],
            waitSucceeds: false
        )

        let outcome = await step.run()

        XCTAssertEqual(outcome, .cancelled(reason: "connection lost", attempts: 1))
        XCTAssertEqual(recorder.performs, 1)
        XCTAssertEqual(recorder.observations, 0)
    }

    // MARK: The classifier itself

    /// The allowlist, the deny pass in front of it, and the default.
    func testTransientClassificationIsConservative() {
        for message in [
            "connection lost",
            "pcloud error: Internal error. Try again later. (5000)",
            "chtimes /Volumes/Arc/x: no such file or directory",
            "read tcp 10.0.0.2:443: connection reset by peer",
            "Post \"https://api.pcloud.com\": net/http: TLS handshake timeout",
            "503 Service Unavailable",
            "429 too many requests",
            "context deadline exceeded",
        ] {
            XCTAssertEqual(Reshape.failureKind(forMessage: message), .transient, message)
        }

        for message in [
            "directory not empty",
            "‘Documents’ already exists",
            "permission denied",
            "403 Forbidden",
            "over quota",
            "this backend can't move server-side",
            "no such file or directory",           // …WITHOUT chtimes: structural.
            "some error nobody has ever seen",     // the default.
            "",
        ] {
            XCTAssertEqual(Reshape.failureKind(forMessage: message), .structural, message)
        }

        // The deny pass runs FIRST, so a structural fact wearing a transient
        // word is not retried three times.
        XCTAssertEqual(
            Reshape.failureKind(forMessage: "Internal error: ‘com~apple~CloudDocs’ already exists"),
            .structural
        )
    }

    // MARK: Progress accounting across retries

    private func schedule() -> Reshape.RepairSchedule {
        Reshape.RepairSchedule(plans: [
            (key: "PCloud Syncs:iCloud Drive", name: "iCloud - Offsite", operationCount: 5),
            (key: "Stronghold:Backup/iCloud Drive", name: "iCloud Drive — Stronghold", operationCount: 21),
        ])
    }

    /// A BAR THAT GOES BACKWARDS IS WORSE THAN NO BAR, and a retry is exactly
    /// the situation that would push one backwards. A step being tried again
    /// holds its position: same completed count, same fraction, all three times.
    func testProgressIsMonotonicAcrossRetries() {
        let schedule = self.schedule()
        var fractions: [Double] = []
        var completed: [Int] = []

        for destinationIndex in 0..<schedule.destinationCount {
            for stepIndex in 0..<schedule.entries[destinationIndex].stepCount {
                for attempt in 1...3 {
                    guard let progress = schedule.progress(
                        destinationIndex: destinationIndex,
                        stepIndex: stepIndex,
                        description: "Moving Documents",
                        attempt: attempt,
                        maxAttempts: 3,
                        retryDelayRemaining: attempt > 1 ? 6 : nil
                    ) else { return XCTFail("no progress for \(destinationIndex)/\(stepIndex)") }
                    fractions.append(progress.fraction)
                    completed.append(progress.completedSteps)
                }
            }
        }

        XCTAssertEqual(fractions, fractions.sorted(), "progress went backwards across retries")
        XCTAssertEqual(completed, completed.sorted())
        XCTAssertEqual(fractions.first, 0)
        XCTAssertTrue(fractions.allSatisfy { $0 >= 0 && $0 <= 1 })

        // …and the three attempts at ONE step are the same position exactly,
        // not merely non-decreasing: a failed attempt must not advance the bar.
        let attempts = (1...3).map {
            schedule.progress(destinationIndex: 1, stepIndex: 4,
                              description: "Moving Documents", attempt: $0, maxAttempts: 3)
        }
        XCTAssertEqual(Set(attempts.map { $0?.completedSteps }).count, 1)
        XCTAssertEqual(Set(attempts.map { $0?.fraction }).count, 1)
        XCTAssertEqual(Set(attempts.map { $0?.stepNumber }).count, 1)
    }

    /// What the window actually says while a step is being retried. The stated
    /// requirement for this feature is that it never looks stuck.
    func testTheProgressLineSaysWhichAttemptIsRunning() {
        let schedule = Reshape.RepairSchedule(plans: [
            (key: "Stronghold:Backup/iCloud Drive", name: "iCloud Drive — Stronghold", operationCount: 21),
        ])

        guard let first = schedule.progress(destinationIndex: 0, stepIndex: 3,
                                            description: "Moving Documents") else {
            return XCTFail("no progress")
        }
        XCTAssertFalse(first.isRetrying)
        XCTAssertNil(first.retryLine, "an ordinary first attempt says nothing about retries")
        XCTAssertNil(first.retryWaitLine)

        guard let retrying = schedule.progress(
            destinationIndex: 0, stepIndex: 3, description: "Moving Documents",
            attempt: 2, maxAttempts: 3, retryDelayRemaining: 6
        ) else { return XCTFail("no progress") }

        XCTAssertTrue(retrying.isRetrying)
        XCTAssertEqual(retrying.retryLine, "Retrying step 4 of 22 — attempt 2 of 3")
        XCTAssertEqual(retrying.retryWaitLine, "Waiting 6 seconds before trying again.")
        // The step's own sentence is unchanged — it is the same step.
        XCTAssertEqual(retrying.headline, first.headline)
        XCTAssertEqual(retrying.overallLine, first.overallLine)

        // Once it is working again, it stops claiming to be waiting.
        guard let working = schedule.progress(
            destinationIndex: 0, stepIndex: 3, description: "Moving Documents",
            attempt: 2, maxAttempts: 3, retryDelayRemaining: nil
        ) else { return XCTFail("no progress") }
        XCTAssertNil(working.retryWaitLine)
        XCTAssertEqual(working.retryLine, "Retrying step 4 of 22 — attempt 2 of 3")
    }

    /// A step that was given up on after three tries says so, because "it
    /// failed" and "it failed three times over eight seconds" are different
    /// facts and only the second one tells the user the blip was not a blip.
    func testAFailureCardSaysHowManyTimesTheStepWasTried() {
        let once = Reshape.repairFailure(
            destinationKey: "Stronghold:Backup/iCloud Drive",
            destinationName: "iCloud Drive — Stronghold",
            stepDescription: "Moving Documents", stepNumber: 4, stepCount: 22, completedSteps: 3,
            sourcePath: "Backup/iCloud Drive/Documents",
            targetPath: "Backup/iCloud Drive/com~apple~CloudDocs/Documents",
            reason: "‘Documents’ already exists", pausedSyncNames: []
        )
        XCTAssertFalse(once.state.joined().contains("was tried"))

        let thrice = Reshape.repairFailure(
            destinationKey: "Stronghold:Backup/iCloud Drive",
            destinationName: "iCloud Drive — Stronghold",
            stepDescription: "Moving Documents", stepNumber: 4, stepCount: 22, completedSteps: 3,
            sourcePath: "Backup/iCloud Drive/Documents",
            targetPath: "Backup/iCloud Drive/com~apple~CloudDocs/Documents",
            reason: "connection lost", pausedSyncNames: [], attempts: 3
        )
        XCTAssertTrue(thrice.state.joined(separator: " ").contains("tried 3 times"),
                      thrice.state.joined(separator: " "))
        XCTAssertTrue(thrice.state.joined(separator: " ").contains("not a momentary blip"))

        // Retry is the primary remedy, and it is still FIRST.
        XCTAssertTrue(thrice.remedies.first?.contains("Press ‘Retry’") == true, thrice.remedies.first ?? "")
        // …and it still promises the re-read, which is the protection.
        XCTAssertTrue(thrice.remedies.first?.contains("re-reads the destination as it is NOW") == true)
    }

    // MARK: Retry after the repair has stopped

    private func plan(refusals: [Reshape.Refusal] = [], operations: Int = 3,
                      alreadyReshaped: Bool = false) -> Reshape.Plan {
        var plan = Reshape.Plan(
            destinationKey: "Stronghold:Backup/iCloud Drive",
            remote: "Stronghold",
            destinationPath: "Backup/iCloud Drive",
            backendType: "pcloud",
            capability: .serverSideRename
        )
        plan.refusals = refusals
        plan.alreadyReshaped = alreadyReshaped
        plan.operations = (0..<operations).map { index in
            Reshape.Operation(
                id: "promote:app\(index)", kind: .promote,
                sourcePath: "Backup/iCloud Drive/Apps/app\(index)",
                targetPath: "Backup/iCloud Drive/app\(index)",
                isDirectory: true, byteCount: 0, fileCount: 0
            )
        }
        return plan
    }

    /// A fresh read that shows outstanding work is the ONLY thing that lets a
    /// post-failure Retry continue into a repair.
    func testRetryProceedsOnlyOnAFreshlyObservedRepairablePlan() {
        XCTAssertEqual(
            Reshape.resumeAfterFailure(
                destinationName: "iCloud Drive — Stronghold",
                readCompleted: true,
                freshPlan: plan(),
                preflightRefusals: []
            ),
            .proceed
        )
    }

    /// THE PROTECTION THE OWNER ASKED TO KEEP. If the re-check refuses, the
    /// repair does not continue — the refusal is exactly what the user needs to
    /// see, and continuing past it would make re-checking ceremonial.
    func testARecheckThatRefusesStopsTheRetryAndSaysWhy() {
        // Every family of refusal, from both sources: the plan's own, and the
        // configuration preflight's.
        let planRefusals: [Reshape.Refusal] = [
            .cloudDocsFolderAlreadyExists,
            .nameCollision(names: ["Documents"]),
            .journalContradictsTree(details: ["‘Apps’ is gone but two containers are missing"]),
            .listingIncomplete,
            .destinationUnreadable(message: "it did not answer."),
        ]
        for refusal in planRefusals {
            let decision = Reshape.resumeAfterFailure(
                destinationName: "iCloud Drive — Stronghold",
                readCompleted: true,
                freshPlan: plan(refusals: [refusal]),
                preflightRefusals: []
            )
            guard case .stop(let reason) = decision else {
                return XCTFail("a refused re-read must not continue into a repair: \(refusal)")
            }
            XCTAssertTrue(reason.contains(refusal.explanation), reason)
            XCTAssertTrue(reason.contains("iCloud Drive — Stronghold"), reason)
        }

        // A sync that started between the failure and the retry is a preflight
        // refusal rather than a plan refusal, and it stops it just the same.
        let decision = Reshape.resumeAfterFailure(
            destinationName: "iCloud Drive — Stronghold",
            readCompleted: true,
            freshPlan: plan(),
            preflightRefusals: [.syncIsRunning(names: ["iCloud Drive — Stronghold"])]
        )
        guard case .stop(let reason) = decision else {
            return XCTFail("a preflight refusal must stop the retry too")
        }
        XCTAssertTrue(reason.contains("running"), reason)
    }

    /// The other three ways a re-read can come back without work to do. None of
    /// them may start moving folders.
    func testRetryStopsWhenTheFreshReadHasNothingToRun() {
        // Cancelled read: a partial picture, and a Cancel is not an instruction
        // to start moving folders.
        guard case .stop(let cancelled) = Reshape.resumeAfterFailure(
            destinationName: "iCloud Drive — Stronghold",
            readCompleted: false, freshPlan: plan(), preflightRefusals: []
        ) else { return XCTFail("a cancelled re-read must not continue") }
        XCTAssertTrue(cancelled.contains("cancelled"), cancelled)

        // No longer a candidate at all.
        guard case .stop(let gone) = Reshape.resumeAfterFailure(
            destinationName: "iCloud Drive — Stronghold",
            readCompleted: true, freshPlan: nil, preflightRefusals: []
        ) else { return XCTFail("a vanished destination must not continue") }
        XCTAssertTrue(gone.contains("no longer"), gone)

        // The happy ending: the failure was in the tail, and the destination is
        // in fact already merged. Nothing to repair is not a reason to repair.
        guard case .stop(let done) = Reshape.resumeAfterFailure(
            destinationName: "iCloud Drive — Stronghold",
            readCompleted: true, freshPlan: plan(operations: 0, alreadyReshaped: true),
            preflightRefusals: []
        ) else { return XCTFail("an already-merged destination must not be repaired again") }
        XCTAssertTrue(done.contains("already in the merged layout"), done)

        // A plan with no operations left.
        guard case .stop(let empty) = Reshape.resumeAfterFailure(
            destinationName: "iCloud Drive — Stronghold",
            readCompleted: true, freshPlan: plan(operations: 0), preflightRefusals: []
        ) else { return XCTFail("an empty plan must not be run") }
        XCTAssertTrue(empty.contains("no outstanding work"), empty)
    }

    /// THE STALE-PLAN PROTECTION ITSELF. Retry re-probes, and the fingerprint
    /// gate is what makes that matter: the plan from before the failure cannot
    /// authorise the plan built after it, because a destination that has partly
    /// moved produces a different plan and therefore a different fingerprint.
    func testAPlanFromBeforeTheFailureCannotAuthoriseTheOneAfterIt() {
        let before = plan(operations: 5)
        // What the SAME destination plans after two of those five promotions
        // have landed: the resume is re-observation, so the plan is shorter.
        let after = plan(operations: 3)

        XCTAssertNotEqual(before.fingerprint, after.fingerprint,
                          "a half-reshaped destination must not fingerprint the same as an untouched one")

        // `isConfirmed` compares exactly these two strings, so an approval
        // stamped for `before` cannot let `after` run — which is why Retry
        // re-stamps from what the fresh read produced rather than carrying the
        // old confirmation forward.
        let confirmed = [before.destinationKey: before.fingerprint]
        XCTAssertNotEqual(confirmed[after.destinationKey], after.fingerprint)
        XCTAssertEqual(confirmed[before.destinationKey], before.fingerprint)
    }

    /// NOTHING AUTO-RUNS. With no failure on the board, Retry does nothing at
    /// all — it does not read, it does not repair, and it does not touch a
    /// remote.
    @MainActor
    func testRetryDoesNothingWhenNoRepairHasFailed() async {
        let runner = ICloudReshapeRunner.shared
        guard runner.phase == .idle else {
            // Another test in this bundle has driven the shared runner; the
            // guard being tested is about `.failed` specifically, and asserting
            // on a dirtied singleton would be a false green either way.
            return
        }
        let logBefore = runner.log.count

        await runner.retryAfterFailure()

        XCTAssertEqual(runner.phase, .idle, "Retry must not start anything from an idle window")
        XCTAssertEqual(runner.log.count, logBefore, "nothing was read and nothing was run")
        XCTAssertNil(runner.repairProgress)
    }

    // MARK: - "Already done" must not read as failure, and a failed look must
    //         not read as "already done"
    //
    // Resume re-runs steps whose work may be finished: folders that are gone
    // because a previous attempt moved them, folders that deleted themselves
    // when emptied, files a parallel batch already relocated. Each of those
    // arrives as an ERROR from the provider, and telling them apart from a
    // real failure is the whole of this. Getting it wrong in one direction
    // stops a healthy repair; getting it wrong in the other lets a sweep
    // delete a folder it could not actually see.

    private struct Failure: LocalizedError {
        let text: String
        var errorDescription: String? { text }
    }

    func testMissingDirectoryPhrasingsAreRecognised() {
        let missing = [
            "pcloud error: Directory does not exist. (2005)",
            "couldn't list files: directory not found",
            "failed to open source: couldn't find directory",
            "no such directory",
        ]
        for text in missing {
            XCTAssertTrue(
                ICloudReshapeRunner.describesAMissingDirectory(Failure(text: text)),
                "should recognise absence: \(text)")
        }
    }

    func testFailedLooksAreNeverTreatedAsAbsence() {
        // Every one of these means "I could not find out", and every one of
        // them precedes a delete. None may be swallowed.
        let notAbsence = [
            "permission denied",
            "403 Forbidden",
            "too many requests, please try again later",
            "dial tcp: i/o timeout",
            "unexpected EOF",
            "couldn't list files: authentication failed",
            "quota exceeded",
        ]
        for text in notAbsence {
            XCTAssertFalse(
                ICloudReshapeRunner.describesAMissingDirectory(Failure(text: text)),
                "must NOT be read as an empty folder: \(text)")
            XCTAssertFalse(
                ICloudReshapeRunner.describesAMissingObject(Failure(text: text)),
                "must NOT be read as an already-moved item: \(text)")
        }
    }

    func testAFailedReadIsNotAnAbsence() {
        // "failed to list directory" is the Go binding saying it could not
        // READ something. It used to be in the missing-object list, and a file
        // whose move failed that way was counted as moved — still at the
        // source, never at the destination, skipped by the sweep, and finally
        // reported as an unreconcilable leftover. Absence is now established by
        // looking, never by reading an error string.
        let couldNotRead = Failure(text: "failed to list directory: some backend noise")
        XCTAssertFalse(ICloudReshapeRunner.describesAMissingObject(couldNotRead),
                       "a failed read must never mean the file has gone")
        XCTAssertFalse(ICloudReshapeRunner.describesAMissingDirectory(couldNotRead))
    }

    func testMissingObjectIsWiderThanMissingDirectory() {
        let objectOnly = Failure(text: "move failed: object not found")
        XCTAssertTrue(ICloudReshapeRunner.describesAMissingObject(objectOnly))
        XCTAssertFalse(ICloudReshapeRunner.describesAMissingDirectory(objectOnly))
        // …and the directory phrasings still count as a missing object.
        let dir = Failure(text: "Directory does not exist. (2005)")
        XCTAssertTrue(ICloudReshapeRunner.describesAMissingObject(dir))
    }

    func testAMatchIsCaseInsensitive() {
        XCTAssertTrue(ICloudReshapeRunner.describesAMissingDirectory(
            Failure(text: "PCLOUD ERROR: DIRECTORY DOES NOT EXIST. (2005)")))
    }



}

#endif
