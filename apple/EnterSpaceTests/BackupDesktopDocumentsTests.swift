import XCTest
@testable import EnterSpace

/// Desktop and Documents were backed up by NEITHER the Home job (excluded them, expecting the
/// iCloud job) nor the iCloud job (iCloud Drive's Desktop/Documents are symlinks, stored as
/// `.rclonelink` placeholders).
final class BackupDesktopDocumentsTests: XCTestCase {

    func testHomeTemplateNoLongerExcludesDesktopOrDocuments() {
        XCTAssertFalse(HomeBackupTemplate.baselineExcludes.contains("Desktop/**"))
        XCTAssertFalse(HomeBackupTemplate.baselineExcludes.contains("Documents/**"))
        // …while the safety exclusions that matter stay.
        XCTAssertTrue(HomeBackupTemplate.baselineExcludes.contains("Library/Application Support/Enter Space/**"))
        XCTAssertTrue(HomeBackupTemplate.baselineExcludes.contains("Library/Mobile Documents/**"))
    }

    func testOldTemplateFiltersAreRepaired() throws {
        let old = (["Desktop/**", "Documents/**"] + HomeBackupTemplate.baselineExcludes)
            .map { SyncFilter(type: .exclude, pattern: $0) }
        let fixed = try XCTUnwrap(HomeBackupTemplate.repairedFilters(old))
        XCTAssertFalse(fixed.contains { $0.pattern == "Desktop/**" || $0.pattern == "Documents/**" })
        XCTAssertEqual(fixed.count, old.count - 2)
    }

    func testRepairLeavesHandBuiltFiltersAlone() {
        let mine = [SyncFilter(type: .exclude, pattern: "Documents/**"), SyncFilter(type: .exclude, pattern: "*.tmp")]
        XCTAssertNil(HomeBackupTemplate.repairedFilters(mine))
        // An older wizard list with only some of the signature rules is still repaired.
        let older = ["Desktop/**", "Documents/**", "Library/CloudStorage/**", "Music/*.bundle/**"].map { SyncFilter(type: .exclude, pattern: $0) }
        XCTAssertEqual(HomeBackupTemplate.repairedFilters(older)?.map(\.pattern), ["Library/CloudStorage/**", "Music/*.bundle/**"])
        // Already-fixed template filters: nothing to do either.
        XCTAssertNil(HomeBackupTemplate.repairedFilters(
            HomeBackupTemplate.baselineExcludes.map { SyncFilter(type: .exclude, pattern: $0) }))
    }

    func testICloudExcludesOnlyTheSymlinkedFolders() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("es-icloud-\(UUID().uuidString)")
        let md = root.appendingPathComponent("Mobile Documents")
        let docs = md.appendingPathComponent("com~apple~CloudDocs")
        try fm.createDirectory(at: docs, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        // Desktop is a symlink (iCloud Desktop & Documents on); Documents is a real folder.
        try fm.createSymbolicLink(at: docs.appendingPathComponent("Desktop"), withDestinationURL: root)
        try fm.createDirectory(at: docs.appendingPathComponent("Documents"), withIntermediateDirectories: true)

        XCTAssertEqual(ICloudDriveBackupTemplate.symlinkedDesktopDocumentsExcludes(sourceRoot: md),
                       ["/com~apple~CloudDocs/Desktop", "/com~apple~CloudDocs/Desktop.rclonelink", "/com~apple~CloudDocs/Desktop/**"])
        XCTAssertEqual(ICloudDriveBackupTemplate.symlinkedDesktopDocumentsExcludes(sourceRoot: docs),
                       ["/Desktop", "/Desktop.rclonelink", "/Desktop/**"])

        let sync = ICloudDriveBackupTemplate.make(sourceICloudURL: md, sourceBookmarkData: nil,
                                                  destinationRemote: "R", destinationPath: "iCloud")
        XCTAssertTrue(sync.filters.contains { $0.pattern == "/com~apple~CloudDocs/Desktop.rclonelink" })
        XCTAssertFalse(sync.filters.contains { $0.pattern.contains("Documents.rclonelink") })
    }

    func testNoSymlinksMeansNoExtraExcludes() throws {
        let fm = FileManager.default
        let docs = fm.temporaryDirectory.appendingPathComponent("es-icloud2-\(UUID().uuidString)/com~apple~CloudDocs")
        try fm.createDirectory(at: docs.appendingPathComponent("Desktop"), withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: docs.deletingLastPathComponent()) }
        XCTAssertEqual(ICloudDriveBackupTemplate.symlinkedDesktopDocumentsExcludes(sourceRoot: docs), [])
    }

    // MARK: - iCloud Desktop/Documents jobs

    private func makeICloudFixture(linked: [String]) throws -> (home: URL, md: URL, cleanup: () -> Void) {
        let fm = FileManager.default
        let home = fm.temporaryDirectory.appendingPathComponent("es-home-\(UUID().uuidString)")
        let md = home.appendingPathComponent("Library/Mobile Documents")
        let docs = md.appendingPathComponent("com~apple~CloudDocs")
        try fm.createDirectory(at: docs, withIntermediateDirectories: true)
        for name in ["Desktop", "Documents"] {
            try fm.createDirectory(at: home.appendingPathComponent(name), withIntermediateDirectories: true)
            if linked.contains(name) {
                try fm.createSymbolicLink(at: docs.appendingPathComponent(name), withDestinationURL: home.appendingPathComponent(name))
            }
        }
        return (home, md, { try? fm.removeItem(at: home) })
    }

    func testPhasesAreMadeForLinkedFoldersAndLandInTheICloudLayout() throws {
        let (home, md, cleanup) = try makeICloudFixture(linked: ["Desktop", "Documents"])
        defer { cleanup() }
        let parent = ICloudDriveBackupTemplate.make(sourceICloudURL: md, sourceBookmarkData: nil,
                                                    destinationRemote: "R", destinationPath: "Backup/iCloud")
        let phases = ICloudDriveBackupTemplate.desktopDocumentsPhases(parent: parent, homeURL: home, homeBookmarkData: nil)
        XCTAssertEqual(phases.map(\.sourcePath), [home.appendingPathComponent("Desktop").path, home.appendingPathComponent("Documents").path])
        XCTAssertEqual(phases.map(\.destinationPath), ["Backup/iCloud/com~apple~CloudDocs/Desktop", "Backup/iCloud/com~apple~CloudDocs/Documents"])
        // Same name as the parent (one backup, one stats group), but their own stable ids and versions.
        XCTAssertTrue(phases.allSatisfy { $0.name == parent.name && $0.id != parent.id && $0.destinationRemote == "R" && $0.filters.isEmpty && $0.backupDirEnabled })
        XCTAssertNotEqual(phases[0].id, phases[1].id)
        XCTAssertNotEqual(phases[0].backupDirPath, phases[1].backupDirPath)
        let again = ICloudDriveBackupTemplate.desktopDocumentsPhases(parent: parent, homeURL: home, homeBookmarkData: nil)
        XCTAssertEqual(phases.map(\.id), again.map(\.id))
        // The parent protects what they upload.
        XCTAssertTrue(parent.filters.contains { $0.pattern == "/com~apple~CloudDocs/Documents/**" })
    }

    func testNoPhaseForAFolderThatIsNotLinkedIntoICloud() throws {
        let (home, md, cleanup) = try makeICloudFixture(linked: ["Documents"])
        defer { cleanup() }
        let parent = ICloudDriveBackupTemplate.make(sourceICloudURL: md, sourceBookmarkData: nil,
                                                    destinationRemote: "R", destinationPath: "")
        let phases = ICloudDriveBackupTemplate.desktopDocumentsPhases(parent: parent, homeURL: home, homeBookmarkData: nil)
        XCTAssertEqual(phases.map(\.destinationPath), ["com~apple~CloudDocs/Documents"])   // root destination
    }

    #if os(macOS)
    func testHomeSkipsFoldersTheICloudBackupCoversAndKeepsThemOtherwise() throws {
        let (home, md, cleanup) = try makeICloudFixture(linked: ["Desktop"])
        defer { cleanup() }
        let homeSync = HomeBackupTemplate.make(sourceHomeURL: home, sourceBookmarkData: nil, destinationRemote: "R", destinationPath: "Home")
        var parent = ICloudDriveBackupTemplate.make(sourceICloudURL: md, sourceBookmarkData: nil, destinationRemote: "R", destinationPath: "iCloud")

        // Desktop is linked into iCloud; Documents is a plain folder, so Home keeps Documents.
        XCTAssertEqual(ScheduledSyncManager.coveredChildExcludes(for: homeSync, among: [homeSync, parent]), ["Desktop/**"])
        // If the phases cannot read the real folders (no home grant), Home must keep them.
        XCTAssertEqual(ScheduledSyncManager.coveredChildExcludes(for: homeSync, among: [homeSync, parent], icloudPhasesCanRun: false), [])
        parent.isEnabled = false
        XCTAssertEqual(ScheduledSyncManager.coveredChildExcludes(for: homeSync, among: [homeSync, parent]), [])
        XCTAssertEqual(ScheduledSyncManager.coveredChildExcludes(for: homeSync, among: [homeSync]), [])
    }
    #endif

    func testASeparateJobWhoseSourceIsTheFolderAlsoCoversIt() throws {
        let (home, _, cleanup) = try makeICloudFixture(linked: [])
        defer { cleanup() }
        let homeSync = HomeBackupTemplate.make(sourceHomeURL: home, sourceBookmarkData: nil, destinationRemote: "R", destinationPath: "Home")
        let mine = HomeBackupTemplate.make(sourceHomeURL: home.appendingPathComponent("Documents"), sourceBookmarkData: nil,
                                           destinationRemote: "R", destinationPath: "Docs")
        XCTAssertEqual(ScheduledSyncManager.coveredChildExcludes(for: homeSync, among: [homeSync, mine]), ["Documents/**"])
    }
}
