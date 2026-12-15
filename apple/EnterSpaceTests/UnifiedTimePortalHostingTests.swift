//
//  UnifiedTimePortalHostingTests.swift
//  EnterSpaceTests
//
//  The cross-destination Time Portal window, hosted over a REAL catalog in a
//  temp directory (`BackupRunRecorder.catalogOverrideForTesting` keeps it off
//  the owner's shared catalog): the model's load / navigate / scrub cycle, and
//  the screen in each state it can reach with data — nothing catalogued,
//  browsing, a folder inspected, the coverage footnote, a deleted file, and
//  the restore sheet. The catalog-unavailable and timeout states need the
//  shared catalog to fail or a 20 s deadline to pass and are not reachable
//  without touching the real one.
//

import XCTest
import SwiftUI
@testable import EnterSpace

@MainActor
final class UnifiedTimePortalHostingTests: SyncUIHostingCase {

    private var tempDir: URL!
    private var catalog: BackupCatalog!
    private let kek: EncryptedSQLiteKEKSource = .rotatingPassword { "unified-portal-hosting-password" }

    /// Recent on purpose: the catalog's retention pass drops runs older than 90 days.
    private let epoch = Date().addingTimeInterval(-30 * 86_400)
    private func day(_ n: Int) -> Date { epoch.addingTimeInterval(TimeInterval(n) * 86_400) }
    private var home: String { BackupHealth.realUserHomeDirectory() ?? "/Users/qa" }

    private let strongholdID = UUID()
    private let fortifiedID = UUID()

    override func setUp() async throws {
        try await super.setUp()
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("UnifiedPortalHosting-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        catalog = try BackupCatalog(at: tempDir.appendingPathComponent("catalog.sqlite"), kekSource: kek)
        BackupRunRecorder.catalogOverrideForTesting = catalog
    }

    override func tearDown() async throws {
        BackupRunRecorder.catalogOverrideForTesting = nil
        catalog?.close()
        catalog = nil
        try? FileManager.default.removeItem(at: tempDir)
        try await super.tearDown()
    }

    // MARK: - Fixture

    private func entry(_ path: String, size: Int64 = 100, mod: Date) -> BackupManifest.Entry {
        BackupManifest.Entry(path: path, size: size, modTime: mod, presence: .present)
    }

    private func record(id: UUID, name: String, destination: String, started: Date, finished: Date,
                        backupDir: String?, live: [BackupManifest.Entry], versioned: [BackupManifest.Entry] = []) {
        let manifest = BackupManifest(
            runID: UUID(), syncID: id, syncName: name, startedAt: started, finishedAt: finished,
            sourceFs: home, destinationFs: destination, backupDirFs: backupDir, outcome: .completed,
            stats: BackupManifest.Stats(filesTransferred: 1), versionedEntries: versioned,
            liveEntries: live, treeCoverage: .full)
        XCTAssertTrue(catalog.record(manifest))
    }

    /// Stronghold has full history; Fortified only started late (a shallow destination).
    private func buildHistory() {
        let files = [
            entry("Documents/Taxes/2024.pdf", size: 1000, mod: day(0)),
            entry("Documents/notes.txt", size: 20, mod: day(0)),
            entry("Documents/gone.txt", size: 30, mod: day(0)),
            entry("Pictures/a.heic", size: 4000, mod: day(0)),
        ]
        record(id: strongholdID, name: "Stronghold", destination: "/Volumes/Stronghold/Home",
               started: day(0), finished: day(1), backupDir: "/Volumes/Stronghold/.versions/d1", live: files)
        record(id: strongholdID, name: "Stronghold", destination: "/Volumes/Stronghold/Home",
               started: day(11), finished: day(12), backupDir: "/Volumes/Stronghold/.versions/d12",
               live: [entry("Documents/Taxes/2024.pdf", size: 1000, mod: day(0)),
                      entry("Documents/notes.txt", size: 21, mod: day(11)),
                      entry("Pictures/a.heic", size: 4000, mod: day(0))],
               versioned: [entry("Documents/notes.txt", size: 20, mod: day(0)),
                           entry("Documents/gone.txt", size: 30, mod: day(0))])
        record(id: fortifiedID, name: "Fortified", destination: "b2:Fortified/Home",
               started: day(20), finished: day(21), backupDir: nil,
               live: files.filter { !$0.path.hasSuffix("gone.txt") })
    }

    /// Polls a condition, yielding to the main actor between looks; no fixed wait.
    private func until(_ what: String, _ condition: () -> Bool,
                       file: StaticString = #filePath, line: UInt = #line) async {
        for _ in 0..<3_000 {
            if condition() { return }
            try? await Task.sleep(nanoseconds: 2_000_000)
        }
        XCTFail("timed out waiting for \(what)", file: file, line: line)
    }

    private func loadedModel() async -> UnifiedTimePortalModel {
        let model = UnifiedTimePortalModel()
        model.loadRoots()
        await until("roots and first listing") { model.roots != nil && model.listing != nil && !model.isLoading }
        return model
    }

    private let winSize = CGSize(width: 900, height: 700)

    // MARK: - Model

    func testEmptyCatalogLoadsAnEmptyRootList() async {
        let model = UnifiedTimePortalModel()
        model.loadRoots()
        await until("roots") { model.roots != nil }
        XCTAssertEqual(model.roots?.isEmpty, true)
        XCTAssertFalse(model.catalogUnavailable)
        XCTAssertFalse(model.loadTimedOut)
        let h = hosted(UnifiedTimePortalView(model: model), size: winSize)
        XCTAssertGreaterThan(h.fittingSize.height, 0)
        h.tearDown()
    }

    func testLoadSelectsTheHomeRootAndListsItsChildren() async throws {
        buildHistory()
        let model = await loadedModel()
        let root = try XCTUnwrap(model.currentRoot)
        XCTAssertEqual(root.path, UnifiedRecoveryPath.normalize(home))
        #if os(macOS)
        XCTAssertTrue(root.isHome, "the home root is flagged so it sorts first and reads Home")
        #endif
        let listing = try XCTUnwrap(model.listing)
        XCTAssertEqual(Set(listing.items.map(\.name)), ["Documents", "Pictures"])
        XCTAssertTrue(listing.hasCatalogData)
        XCTAssertFalse(model.canGoUp, "the browse root is the top")
        XCTAssertTrue(model.breadcrumb.isEmpty)
        XCTAssertGreaterThanOrEqual(model.timelineStops.count, 2, "Now plus at least one run boundary")
        XCTAssertEqual(model.timelineStops.first?.id, TimelineStop.nowID)
        XCTAssertTrue(model.timelineCaption.contains("backup"))
    }

    func testOpeningAFolderBuildsABreadcrumbAndGoingUpReturns() async throws {
        buildHistory()
        let model = await loadedModel()
        let docs = UnifiedRecoveryPath.join(model.currentRoot!.path, "Documents")
        model.open(directory: docs)
        await until("Documents listing") { model.listing?.sourceDirectory == docs && !model.isLoading }
        XCTAssertEqual(model.breadcrumb.map(\.name), ["Documents"])
        XCTAssertTrue(model.canGoUp)
        let names = Set(model.listing?.items.map(\.name) ?? [])
        XCTAssertTrue(names.isSuperset(of: ["Taxes", "notes.txt"]), "\(names)")
        XCTAssertNotNil(model.timelineCaption.range(of: "destination"), "two destinations protect this folder")

        let taxes = UnifiedRecoveryPath.join(docs, "Taxes")
        model.open(directory: taxes)
        await until("Taxes listing") { model.listing?.sourceDirectory == taxes && !model.isLoading }
        XCTAssertEqual(model.breadcrumb.map(\.name), ["Documents", "Taxes"])

        model.goUp()
        await until("back in Documents") { model.listing?.sourceDirectory == docs && !model.isLoading }
        XCTAssertEqual(model.breadcrumb.map(\.name), ["Documents"])
    }

    func testScrubbingToAnEarlierRunShowsFilesDeletedSinceThen() async throws {
        buildHistory()
        let model = await loadedModel()
        let docs = UnifiedRecoveryPath.join(model.currentRoot!.path, "Documents")
        model.open(directory: docs)
        await until("Documents listing") { model.listing?.sourceDirectory == docs && !model.isLoading }
        // Now: gone.txt was displaced into the version store and is in no live tree.
        XCTAssertNil(model.listing?.items.first { $0.name == "gone.txt" })
        XCTAssertNotNil(model.listing?.items.first { $0.name == "notes.txt" })

        // The earliest run boundary is a real stop, so the scrubber does not snap away from it.
        let earliest = try XCTUnwrap(model.timelinePoints.min())
        model.selectedStopID = TimelineStop.run(earliest).id
        model.selectInstant(earliest)
        await until("earlier listing") { model.listing?.asOf == earliest && !model.isLoading }
        let then = try XCTUnwrap(model.listing?.items.first { $0.name == "gone.txt" },
                                 "at that moment the file existed")
        XCTAssertTrue(then.isDeletedEverywhere, "and it has been deleted since")
    }

    func testSelectNowReturnsToTheLiveState() async throws {
        buildHistory()
        let model = await loadedModel()
        let earliest = try XCTUnwrap(model.timelinePoints.min())
        model.selectedStopID = TimelineStop.run(earliest).id
        model.selectInstant(earliest)
        await until("scrubbed") { model.listing?.asOf == earliest && !model.isLoading }
        XCTAssertNotEqual(model.selectedStopID, TimelineStop.nowID)
        model.selectNow()
        XCTAssertEqual(model.selectedStopID, TimelineStop.nowID)
        await until("live") { (model.listing?.asOf ?? .distantPast) > Date().addingTimeInterval(-60) && !model.isLoading }
    }

    // MARK: - Screen states

    func testScreenRendersEveryListingStateWithData() async throws {
        buildHistory()
        let model = await loadedModel()
        // Top level (aliases / directories, partial protectors).
        var h = hosted(UnifiedTimePortalView(model: model), size: winSize)
        XCTAssertGreaterThan(h.fittingSize.height, 0)
        h.tearDown()

        // A folder with a deleted row and a coverage footnote (Fortified is shallow).
        let docs = UnifiedRecoveryPath.join(model.currentRoot!.path, "Documents")
        model.open(directory: docs)
        await until("Documents") { model.listing?.sourceDirectory == docs && !model.isLoading }
        let listing = try XCTUnwrap(model.listing)
        XCTAssertFalse(listing.warnings.isEmpty, "the late-starting destination is flagged")
        h = hosted(UnifiedTimePortalView(model: model), size: winSize)
        XCTAssertGreaterThan(h.fittingSize.height, 0)
        h.tearDown()

        // Each row inspected in turn (files, folders, deleted).
        for item in listing.items {
            h = hosted(UnifiedTimePortalView(model: model, inspectedPath: item.sourcePath), size: winSize)
            XCTAssertGreaterThan(h.fittingSize.height, 0, item.name)
            h.tearDown()
        }
    }

    func testScreenShowsTheNothingCataloguedStateForAnUnprotectedFolder() async {
        buildHistory()
        let model = await loadedModel()
        model.open(directory: "/opt/not-protected-by-anything")
        await until("unprotected listing") { model.listing?.sourceDirectory == "/opt/not-protected-by-anything" && !model.isLoading }
        XCTAssertEqual(model.listing?.hasCatalogData, false)
        XCTAssertEqual(model.listing?.items.isEmpty, true)
        let h = hosted(UnifiedTimePortalView(model: model), size: winSize)
        XCTAssertGreaterThan(h.fittingSize.height, 0)
        h.tearDown()
    }

    func testOpeningNothingIsATerminalStateNotASpinner() async {
        buildHistory()
        let model = await loadedModel()
        model.open(directory: "")
        XCTAssertTrue(model.noDirectorySelected)
        XCTAssertNil(model.listing)
        XCTAssertFalse(model.isLoading)
        let h = hosted(UnifiedTimePortalView(model: model), size: winSize)
        XCTAssertGreaterThan(h.fittingSize.height, 0)
        h.tearDown()
    }

    func testRowInspectorAndRestoreSheetRenderForEveryItem() async throws {
        buildHistory()
        let model = await loadedModel()
        let docs = UnifiedRecoveryPath.join(model.currentRoot!.path, "Documents")
        model.open(directory: docs)
        await until("Documents") { model.listing?.sourceDirectory == docs && !model.isLoading }
        let items = try XCTUnwrap(model.listing?.items)
        XCTAssertFalse(items.isEmpty)
        for item in items {
            for inspected in [false, true] {
                let row = hosted(UnifiedRecoveryRow(item: item, isInspected: inspected, onOpen: {}, onInspect: {}, onRestore: {}),
                                 size: CGSize(width: 800, height: 120))
                XCTAssertGreaterThan(row.fittingSize.height, 0, item.name)
                row.tearDown()
            }
            let inspector = hosted(UnifiedRecoveryInspector(item: item, asOf: model.asOf, onRestore: {}, onClose: {}),
                                   size: CGSize(width: 800, height: 400))
            XCTAssertGreaterThan(inspector.fittingSize.height, 0, item.name)
            inspector.tearDown()
            let sheet = hosted(UnifiedRestoreSheet(item: item, asOf: model.asOf), size: CGSize(width: 700, height: 600))
            XCTAssertGreaterThan(sheet.fittingSize.height, 0, item.name)
            sheet.tearDown()
        }
    }
}
