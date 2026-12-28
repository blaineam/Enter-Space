//
//  RemoteFilesLogicTests.swift
//  EnterSpaceTests
//
//  The decisions behind the remote file browser: which rows show and in what
//  order, back navigation, breadcrumbs, name and format helpers, file kinds,
//  Time Portal applicability and the import alert text. Pure inputs, no rclone.
//

import XCTest
@testable import EnterSpace

@MainActor
final class RemoteFilesLogicTests: XCTestCase {

    // MARK: - Fixtures

    private func file(_ name: String, dir: Bool = false, size: Int64 = 0,
                      mod: String = "2026-01-01T00:00:00Z", path: String? = nil) -> RemoteFile {
        RemoteFile(path: path ?? name, name: name, size: size, mimeType: dir ? "inode/directory" : "",
                   modTime: mod, isDir: dir)
    }

    private func names(_ files: [RemoteFile]) -> [String] { files.map(\.name) }

    private func visible(
        _ files: [RemoteFile], search: String = "", results: [RemoteFile] = [], searching: Bool = false,
        hidden: Bool = false, dev: Bool = false, order: RemoteFilesView.SortOrder = .name,
        ascending: Bool = true, decode: Bool = false
    ) -> [RemoteFile] {
        RemoteFilesLogic.visibleFiles(
            files: files, searchText: search, searchResults: results, isSearching: searching,
            showHidden: hidden, developerMode: dev, sortOrder: order, ascending: ascending,
            decodeBase64Names: decode)
    }

    // MARK: - Visible rows

    func testNameSortKeepsFoldersFirstThenFoldsCase() {
        let rows = [file("banana.txt"), file("Zeta", dir: true), file("apple.txt"), file("alpha", dir: true)]
        XCTAssertEqual(names(visible(rows)), ["alpha", "Zeta", "apple.txt", "banana.txt"])
        XCTAssertEqual(names(visible(rows, ascending: false)), ["Zeta", "alpha", "banana.txt", "apple.txt"],
                       "descending flips the order inside each group; folders stay first")
    }

    func testDateSortMixesFoldersAndFilesAndPutsUnparseableFirstWhenAscending() {
        let rows = [
            file("new.txt", mod: "2026-03-01T00:00:00.123456789Z"),
            file("dir", dir: true, mod: "2026-02-01T00:00:00Z"),
            file("old.txt", mod: "2025-01-01T10:00:00+02:00"),
            file("broken.txt", mod: "yesterday"),
        ]
        XCTAssertEqual(names(visible(rows, order: .date)), ["broken.txt", "old.txt", "dir", "new.txt"])
        XCTAssertEqual(names(visible(rows, order: .date, ascending: false)), ["new.txt", "dir", "old.txt", "broken.txt"])
    }

    func testSizeSort() {
        let rows = [file("b", size: 30), file("a", size: 10), file("c", dir: true, size: 20)]
        XCTAssertEqual(names(visible(rows, order: .size)), ["a", "c", "b"])
        XCTAssertEqual(names(visible(rows, order: .size, ascending: false)), ["b", "c", "a"])
    }

    func testDotFilesNeedShowHidden() {
        let rows = [file(".secret"), file("plain.txt")]
        XCTAssertEqual(names(visible(rows)), ["plain.txt"])
        XCTAssertEqual(names(visible(rows, hidden: true)), [".secret", "plain.txt"].sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending })
    }

    func testVersioningFoldersAndLockFilesNeedDeveloperModeAndShowHidden() {
        let rows = [file(".docs-versioning", dir: true), file("work.lock"), file("keep.txt")]
        XCTAssertEqual(names(visible(rows)), ["keep.txt"])
        XCTAssertEqual(names(visible(rows, hidden: true)), ["keep.txt"], "show hidden alone is not enough")
        XCTAssertEqual(names(visible(rows, dev: true)), ["keep.txt"], "developer mode alone is not enough")
        XCTAssertEqual(Set(names(visible(rows, hidden: true, dev: true))),
                       [".docs-versioning", "work.lock", "keep.txt"])
    }

    func testDuplicatePathsCollapseToTheFirst() {
        let rows = [file("a.txt", size: 1, path: "dir/a.txt"), file("a.txt", size: 2, path: "dir/a.txt")]
        let out = visible(rows)
        XCTAssertEqual(out.count, 1)
        XCTAssertEqual(out.first?.size, 1)
    }

    func testSearchFiltersLocallyWhenNoRecursiveResultsExist() {
        let rows = [file("Report.pdf"), file("notes.txt"), file("REPORT-final.doc")]
        XCTAssertEqual(names(visible(rows, search: "report")), ["REPORT-final.doc", "Report.pdf"])
        XCTAssertEqual(names(visible(rows, search: "zzz")), [])
    }

    func testRecursiveResultsReplaceTheLocalListWhileSearching() {
        let rows = [file("local.txt")]
        let results = [file("deep.txt", path: "a/b/deep.txt")]
        XCTAssertEqual(names(visible(rows, search: "deep", results: results)), ["deep.txt"])
        XCTAssertEqual(names(visible(rows, search: "deep", results: [], searching: true)), [],
                       "a search in flight with nothing found yet shows nothing, not the local list")
        XCTAssertEqual(names(visible(rows, search: "", results: results)), ["local.txt"],
                       "an empty query ignores stale results")
    }

    func testBase64NamesSortAndSearchByTheirDecodedForm() {
        let enc = Base64FileNameHelper.encodeStem("Holiday")
        let other = Base64FileNameHelper.encodeStem("Archive")
        let rows = [file("\(enc).jpg"), file("\(other).jpg")]
        let sorted = visible(rows, decode: true)
        XCTAssertEqual(sorted.map(\.name), ["\(other).jpg", "\(enc).jpg"], "Archive sorts before Holiday")
        XCTAssertEqual(visible(rows, search: "holi", decode: true).map(\.name), ["\(enc).jpg"])
        XCTAssertEqual(visible(rows, search: "holi", decode: false).count, 0)
    }

    func testCancellationReturnsTheFilteredButUnsortedList() {
        let rows = [file("b"), file("a")]
        let out = RemoteFilesLogic.visibleFiles(
            files: rows, searchText: "", searchResults: [], isSearching: false, showHidden: false,
            developerMode: false, sortOrder: .name, ascending: true, decodeBase64Names: false,
            isCancelled: { true })
        XCTAssertEqual(names(out), ["b", "a"])
    }

    func testSelectedFilesKeepListingOrder() {
        let rows = [file("a"), file("b"), file("c")]
        XCTAssertEqual(names(RemoteFilesLogic.selectedFiles(in: rows, paths: ["c", "a", "zzz"])), ["a", "c"])
        XCTAssertTrue(RemoteFilesLogic.selectedFiles(in: rows, paths: []).isEmpty)
    }

    // MARK: - Time Portal

    private func sync(dest: String? = "nas", destPath: String = "backups/docs", source: String? = nil,
                      type: ScheduledSync.SyncType = .sync, backup: Bool = false,
                      bi1: Bool = false, bi2: Bool = false) -> ScheduledSync {
        ScheduledSync(name: "S", sourcePath: "/x", sourceRemote: source, destinationPath: destPath,
                      destinationRemote: dest, syncType: type, triggers: [.manual], isEnabled: false,
                      backupDirEnabled: backup, bisyncBackupDir1Enabled: bi1, bisyncBackupDir2Enabled: bi2)
    }

    func testVersioningFolderDetection() {
        XCTAssertTrue(RemoteFilesLogic.hasVersioningFolders([file(".docs-versioning", dir: true)]))
        XCTAssertFalse(RemoteFilesLogic.hasVersioningFolders([file(".docs-versioning", dir: false)]))
        XCTAssertFalse(RemoteFilesLogic.hasVersioningFolders([file("docs-versioning", dir: true), file(".hidden", dir: true)]))
    }

    func testTimePortalNeverAppliesAtTheRoot() {
        for root in ["/", ""] {
            XCTAssertFalse(RemoteFilesLogic.timePortalAvailable(
                path: root, remote: "nas", versioningEnabled: true, hasVersioningFolders: true, syncs: []))
        }
    }

    func testTimePortalAppliesWhenVersionedOrFoldersAreVisible() {
        XCTAssertTrue(RemoteFilesLogic.timePortalAvailable(
            path: "/docs", remote: "nas", versioningEnabled: true, hasVersioningFolders: false, syncs: []))
        XCTAssertTrue(RemoteFilesLogic.timePortalAvailable(
            path: "/docs", remote: "nas", versioningEnabled: false, hasVersioningFolders: true, syncs: []))
        XCTAssertFalse(RemoteFilesLogic.timePortalAvailable(
            path: "/docs", remote: "nas", versioningEnabled: false, hasVersioningFolders: false, syncs: []))
    }

    func testTimePortalFollowsBackupDirSyncsThatCoverThePath() {
        let covering = [sync(backup: true)]
        func check(_ path: String, _ syncs: [ScheduledSync], remote: String = "nas") -> Bool {
            RemoteFilesLogic.timePortalAvailable(path: path, remote: remote, versioningEnabled: false,
                                                 hasVersioningFolders: false, syncs: syncs)
        }
        XCTAssertTrue(check("/backups/docs", covering), "exactly the destination")
        XCTAssertTrue(check("/backups/docs/2026", covering), "inside the destination")
        XCTAssertTrue(check("/backups", covering), "a parent of the destination")
        XCTAssertFalse(check("/photos", covering), "unrelated path")
        XCTAssertFalse(check("/backups/docs", covering, remote: "other"), "other remote")
        XCTAssertFalse(check("/backups/docs", [sync(backup: false)]), "backup dir off")
    }

    func testTimePortalFollowsBisyncBackupDirectories() {
        func check(_ s: ScheduledSync, remote: String) -> Bool {
            RemoteFilesLogic.timePortalAvailable(path: "/anything", remote: remote, versioningEnabled: false,
                                                 hasVersioningFolders: false, syncs: [s])
        }
        let side1 = sync(dest: "b", source: "a", type: .bisync, bi1: true)
        XCTAssertTrue(check(side1, remote: "a"))
        XCTAssertFalse(check(side1, remote: "b"))
        let side2 = sync(dest: "b", source: "a", type: .bisync, bi2: true)
        XCTAssertTrue(check(side2, remote: "b"))
        XCTAssertFalse(check(side2, remote: "a"))
    }

    func testFolderTimePortalRules() {
        func check(_ folder: String, versioned: Bool = false, folders: Bool = false, syncs: [ScheduledSync] = []) -> Bool {
            RemoteFilesLogic.timePortalAvailable(forFolder: folder, remote: "nas", versioningEnabled: versioned,
                                                 hasVersioningFolders: folders, syncs: syncs)
        }
        XCTAssertFalse(check("", versioned: true), "the root never qualifies")
        XCTAssertTrue(check("docs", versioned: true))
        XCTAssertTrue(check("docs", folders: true))
        XCTAssertFalse(check("docs"))
        XCTAssertTrue(check("docs", syncs: [sync(dest: "other", source: "nas", backup: true)]), "source side counts too")
        XCTAssertFalse(check("docs", syncs: [sync(dest: "other", source: "else", backup: true)]))
        XCTAssertTrue(check("docs", syncs: [sync(dest: "nas", source: "x", type: .bisync, bi1: true)]))
        XCTAssertTrue(check("docs", syncs: [sync(dest: "x", source: "nas", type: .bisync, bi2: true)]))
        XCTAssertFalse(check("docs", syncs: [sync(dest: "x", source: "y", type: .bisync, bi1: true, bi2: true)]))
    }

    // MARK: - Navigation

    func testBreadcrumbsStartAtRootAndKeepEachFolderURL() {
        let trail = RemoteFilesLogic.pathComponents(of: URL(fileURLWithPath: "/a/b/c"), decodeBase64Names: false)
        XCTAssertEqual(trail.map(\.name), ["Root", "a", "b", "c"])
        XCTAssertEqual(trail.last?.url.path, "/a/b/c")
        XCTAssertEqual(trail[1].url.path, "/a")
        XCTAssertEqual(trail[0].url.path, "/")
    }

    func testBreadcrumbsOfTheRootAreJustRoot() {
        let trail = RemoteFilesLogic.pathComponents(of: URL(fileURLWithPath: "/"), decodeBase64Names: false)
        XCTAssertEqual(trail.map(\.name), ["Root"])
    }

    func testBreadcrumbsDecodeBase64FolderNamesOnRequest() {
        let enc = Base64FileNameHelper.encodeStem("Family Photos")
        let url = URL(fileURLWithPath: "/\(enc)")
        XCTAssertEqual(RemoteFilesLogic.pathComponents(of: url, decodeBase64Names: true).map(\.name), ["Root", "Family Photos"])
        XCTAssertEqual(RemoteFilesLogic.pathComponents(of: url, decodeBase64Names: false).map(\.name), ["Root", enc])
    }

    func testBackButton() {
        XCTAssertEqual(RemoteFilesLogic.backAction(path: URL(fileURLWithPath: "/a/b"), isSelectionMode: true), .leaveSelectionMode)
        XCTAssertEqual(RemoteFilesLogic.backAction(path: URL(fileURLWithPath: "/"), isSelectionMode: false), .dismiss)
        guard case .goUp(let parent) = RemoteFilesLogic.backAction(path: URL(fileURLWithPath: "/a/b"), isSelectionMode: false) else {
            return XCTFail("expected goUp")
        }
        XCTAssertEqual(parent.path, "/a")
        guard case .goUp(let top) = RemoteFilesLogic.backAction(path: URL(fileURLWithPath: "/a"), isSelectionMode: false) else {
            return XCTFail("expected goUp")
        }
        XCTAssertEqual(top.path, "/")
    }

    // MARK: - Directory index

    func testIndexFilePrefersTheEarlierNameInThePriorityList() {
        let rows = [file("home.html"), file("default.htm"), file("INDEX.HTM"), file("other.html")]
        XCTAssertEqual(RemoteFilesLogic.indexFile(in: rows)?.name, "INDEX.HTM", "index.* beats default.* and home.*")
        XCTAssertEqual(RemoteFilesLogic.indexFile(in: [file("home.htm"), file("Default.html")])?.name, "Default.html")
        XCTAssertNil(RemoteFilesLogic.indexFile(in: [file("readme.md"), file("index.txt")]))
        XCTAssertNil(RemoteFilesLogic.indexFile(in: []))
    }

    func testAFolderNamedIndexIsNotAnIndexFile() {
        XCTAssertNil(RemoteFilesLogic.indexFile(in: [file("index.html", dir: true)]))
        XCTAssertEqual(RemoteFilesLogic.indexFile(in: [file("index.html", dir: true), file("home.html")])?.name, "home.html")
    }

    /// A remote that distinguishes case can hold both spellings; the lookup
    /// used to trap on the duplicate key ("Duplicate values for key").
    func testNamesThatDifferOnlyByCaseDoNotCrashTheLookup() {
        let rows = [file("Index.html", path: "a/Index.html"), file("index.html", path: "a/index.html"), file("readme.md"), file("README.md")]
        XCTAssertEqual(RemoteFilesLogic.indexFile(in: rows)?.path, "a/Index.html", "the first listed spelling wins")
        XCTAssertEqual(RemoteFilesLogic.indexFile(in: rows.reversed())?.path, "a/index.html")
    }

    // MARK: - Names

    func testDuplicateNamesCountUpAndKeepTheExtension() {
        XCTAssertEqual(RemoteFilesLogic.duplicateName(for: "a.txt", existingNames: ["a.txt"]), "a copy.txt")
        XCTAssertEqual(RemoteFilesLogic.duplicateName(for: "a.txt", existingNames: ["a.txt", "a copy.txt"]), "a copy 2.txt")
        XCTAssertEqual(RemoteFilesLogic.duplicateName(for: "a.txt", existingNames: ["a copy.txt", "a copy 2.txt"]), "a copy 3.txt")
        XCTAssertEqual(RemoteFilesLogic.duplicateName(for: "Folder", existingNames: []), "Folder copy")
        XCTAssertEqual(RemoteFilesLogic.duplicateName(for: "Folder", existingNames: ["Folder copy"]), "Folder copy 2")
        XCTAssertEqual(RemoteFilesLogic.duplicateName(for: "archive.tar.gz", existingNames: []), "archive.tar copy.gz")
    }

    func testDragExportFolderNameStripsSeparators() {
        XCTAssertEqual(RemoteFilesLogic.dragExportFolderName(remoteDisplayName: "NAS", path: URL(fileURLWithPath: "/")), "NAS - Root")
        XCTAssertEqual(RemoteFilesLogic.dragExportFolderName(remoteDisplayName: "NAS", path: URL(fileURLWithPath: "/a/Photos")), "NAS - Photos")
        XCTAssertEqual(RemoteFilesLogic.dragExportFolderName(remoteDisplayName: "a/b:c", path: URL(fileURLWithPath: "/x")), "a-b-c - x")
    }

    func testDragSuggestedNameDropsExtensionTheSystemWillAdd() {
        XCTAssertEqual(RemoteFilesLogic.dragSuggestedName(displayName: "Handout.pdf", isDir: false), "Handout")
        XCTAssertEqual(RemoteFilesLogic.dragSuggestedName(displayName: "Handout.PDF", isDir: false), "Handout")
        XCTAssertEqual(RemoteFilesLogic.dragSuggestedName(displayName: "a.pdf.pdf", isDir: false), "a.pdf")
        XCTAssertEqual(RemoteFilesLogic.dragSuggestedName(displayName: "README", isDir: false), "README")
        XCTAssertEqual(RemoteFilesLogic.dragSuggestedName(displayName: "Notes.v2", isDir: true), "Notes.v2")
        XCTAssertEqual(RemoteFilesLogic.dragSuggestedName(displayName: "x.zzunknownext", isDir: false), "x") // dynamic types still get their extension appended
    }

    func testImportSummaryWording() {
        let ok = RemoteFilesLogic.importSummary(successCount: 3, errorCount: 0)
        XCTAssertEqual(ok.kind, .success)
        XCTAssertTrue(ok.message.contains("3"))
        let mixed = RemoteFilesLogic.importSummary(successCount: 2, errorCount: 1)
        XCTAssertEqual(mixed.kind, .error)
        XCTAssertTrue(mixed.message.contains("2") && mixed.message.contains("1"))
        let none = RemoteFilesLogic.importSummary(successCount: 0, errorCount: 4)
        XCTAssertEqual(none.kind, .error)
        XCTAssertFalse(none.message.contains("4"))
        XCTAssertNotEqual(none.message, mixed.message)
        XCTAssertEqual(RemoteFilesLogic.importSummary(successCount: 0, errorCount: 0).kind, .error)
    }

    // MARK: - File kinds

    func testIcons() {
        let cases: [String: String] = [
            "a.txt": "doc.text", "a.SWIFT": "doc.text", "a.pdf": "doc.fill", "a.PNG": "photo", "a.heic": "photo",
            "a.mov": "video", "a.flac": "music.note", "a.zip": "doc.zipper", "a.log": "list.bullet.rectangle",
            "a.unknown": "doc", "noext": "doc",
        ]
        for (name, icon) in cases { XCTAssertEqual(RemoteFilesLogic.iconForFile(name), icon, name) }
    }

    func testBinaryDetection() {
        for name in ["a.PNG", "movie.mkv", "x.zip", "doc.docx", "lib.dylib", "x.sqlite3", "f.woff2", "a.swf", "a.blend"] {
            XCTAssertTrue(RemoteFilesLogic.isBinaryFile(name), name)
        }
        for name in ["README", "notes.txt", "main.swift", "data.json", "page.html", ".gitignore"] {
            XCTAssertFalse(RemoteFilesLogic.isBinaryFile(name), name)
        }
    }

    func testHTMLAndSWFDetection() {
        XCTAssertTrue(RemoteFilesLogic.isHTMLFile("a.HTML"))
        XCTAssertTrue(RemoteFilesLogic.isHTMLFile("a.htm"))
        XCTAssertFalse(RemoteFilesLogic.isHTMLFile("a.html.bak"))
        XCTAssertTrue(RemoteFilesLogic.isSWFFile("game.SWF"))
        XCTAssertFalse(RemoteFilesLogic.isSWFFile("game.swift"))
    }

    func testMediaKinds() {
        XCTAssertTrue(RemoteFilesLogic.isMediaFile("a.JPG"))
        XCTAssertTrue(RemoteFilesLogic.isMediaFile("a.cr3"))
        XCTAssertTrue(RemoteFilesLogic.isMediaFile("a.mkv"))
        XCTAssertTrue(RemoteFilesLogic.isMediaFile("a.flac"))
        XCTAssertFalse(RemoteFilesLogic.isMediaFile("._a.jpg"), "AppleDouble resource forks are not media")
        XCTAssertFalse(RemoteFilesLogic.isMediaFile("a.txt"))
        XCTAssertTrue(RemoteFilesLogic.isAudioFile("a.M4A"))
        XCTAssertFalse(RemoteFilesLogic.isAudioFile("a.mp4"))
        XCTAssertTrue(RemoteFilesLogic.isVideoFile("a.mp4"))
        XCTAssertFalse(RemoteFilesLogic.isVideoFile("a.mp3"))
        XCTAssertTrue(RemoteFilesLogic.imageExtensions.isDisjoint(with: RemoteFilesLogic.videoExtensions))
        XCTAssertTrue(RemoteFilesLogic.videoExtensions.isDisjoint(with: RemoteFilesLogic.audioExtensions))
    }

    // MARK: - Formatting

    func testSizeFormatting() {
        XCTAssertFalse(RemoteFilesLogic.formatFileSize(0).isEmpty)
        XCTAssertTrue(RemoteFilesLogic.formatFileSize(1_500_000).contains("MB"))
        XCTAssertTrue(RemoteFilesLogic.formatTransferBytes(2_048).contains("KB"))
        XCTAssertTrue(RemoteFilesLogic.formatTransferBytes(5_000_000).contains("MB"))
        XCTAssertTrue(RemoteFilesLogic.formatTransferBytes(3_000_000_000).contains("GB"))
    }

    func testModTimeSpellings() {
        let expected = Date(timeIntervalSince1970: 1_767_225_600) // 2026-01-01T00:00:00Z
        for s in ["2026-01-01T00:00:00Z", "2026-01-01T00:00:00.000Z", "2026-01-01T00:00:00.000000000Z",
                  "2026-01-01T01:00:00+01:00"] {
            let parsed = RemoteFilesLogic.parseModTime(s)
            XCTAssertEqual(parsed.timeIntervalSince1970, expected.timeIntervalSince1970, accuracy: 0.001, s)
        }
        XCTAssertEqual(RemoteFilesLogic.parseModTime("garbage"), Date.distantPast)
        XCTAssertNil(RemoteFilesLogic.parseModTimeIfValid(""))
    }

    func testRowDateIsClockTimeToday() {
        let now = Date()
        let iso = ISO8601DateFormatter().string(from: now)
        let text = RemoteFilesLogic.formatDate(iso, now: now)
        let clock = DateFormatter(); clock.timeStyle = .short
        XCTAssertEqual(text, clock.string(from: now))
    }

    func testRowDateIsRelativeForOlderAndUnknownForGarbage() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let weekAgo = ISO8601DateFormatter().string(from: now.addingTimeInterval(-7 * 86_400 - 3600))
        let text = RemoteFilesLogic.formatDate(weekAgo, now: now)
        XCTAssertFalse(text.isEmpty)
        XCTAssertTrue(text.contains("1") || text.lowercased().contains("week") || text.lowercased().contains("w"), text)
        XCTAssertEqual(RemoteFilesLogic.formatDate("not a date", now: now), "Unknown")
    }

    // MARK: - Dropped data

    func testExtensionFromMagicBytes() {
        func ext(_ bytes: [UInt8], type: String = "public.data") -> String {
            RemoteFilesLogic.detectFileExtension(from: Data(bytes + [UInt8](repeating: 0, count: max(0, 16 - bytes.count))), typeIdentifier: type)
        }
        XCTAssertEqual(ext([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]), "png")
        XCTAssertEqual(ext([0xFF, 0xD8, 0xFF, 0xE0]), "jpg")
        XCTAssertEqual(ext([0x47, 0x49, 0x46, 0x38, 0x39, 0x61]), "gif")
        XCTAssertEqual(ext([0x52, 0x49, 0x46, 0x46, 0, 0, 0, 0, 0x57, 0x45, 0x42, 0x50]), "webp")
        XCTAssertEqual(ext([0x52, 0x49, 0x46, 0x46, 0, 0, 0, 0, 0x41, 0x56, 0x49, 0x20], type: "public.avi"), "avi",
                       "RIFF that is not WebP falls back to the declared type")
        XCTAssertEqual(ext([0, 0, 0, 0x18] + Array("ftypheic".utf8)), "heic")
        XCTAssertEqual(ext([0, 0, 0, 0x18] + Array("ftypmif1".utf8)), "heic")
        XCTAssertEqual(ext([0, 0, 0, 0x18] + Array("ftyphevc".utf8)), "heic")
        XCTAssertEqual(ext([0, 0, 0, 0x18] + Array("ftypisom".utf8)), "mp4")
        XCTAssertEqual(ext([0, 0, 0, 0x18] + Array("ftypqt  ".utf8)), "mov")
        XCTAssertEqual(ext([0x42, 0x4D, 0, 0]), "bmp")
        XCTAssertEqual(ext([0x49, 0x49, 0x2A, 0x00]), "tiff")
        XCTAssertEqual(ext([0x4D, 0x4D, 0x00, 0x2A]), "tiff")
        XCTAssertEqual(ext([0x25, 0x50, 0x44, 0x46, 0x2D]), "pdf")
    }

    func testExtensionFallsBackToTheDeclaredType() {
        XCTAssertEqual(RemoteFilesLogic.detectFileExtension(from: Data([1, 2, 3]), typeIdentifier: "public.png"), "png")
        XCTAssertEqual(RemoteFilesLogic.detectFileExtension(from: Data(repeating: 7, count: 32), typeIdentifier: "public.jpeg"), "jpeg")
        XCTAssertEqual(RemoteFilesLogic.extensionFromTypeIdentifier("com.example.nonsense"), "dat")
        XCTAssertEqual(RemoteFilesLogic.extensionFromTypeIdentifier("public.plain-text"), "txt")
    }

    func testLocalDirectorySizeSumsFilesRecursivelyAndIgnoresFolders() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("rf-size-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: root.appendingPathComponent("sub/deeper"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try Data(repeating: 1, count: 100).write(to: root.appendingPathComponent("a.bin"))
        try Data(repeating: 1, count: 250).write(to: root.appendingPathComponent("sub/b.bin"))
        try Data(repeating: 1, count: 7).write(to: root.appendingPathComponent("sub/deeper/c.bin"))
        XCTAssertEqual(RemoteFilesLogic.localDirectorySize(at: root), 357)
        XCTAssertEqual(RemoteFilesLogic.localDirectorySize(at: root.appendingPathComponent("missing")), 0)
    }

    // MARK: - In-app drag planning

    private func payload(from remote: String, _ items: [(path: String, dir: Bool)]) -> RemoteFilesView.InternalDragPayload {
        .init(sourceRemote: remote, items: items.map {
            .init(path: $0.path, name: ($0.path as NSString).lastPathComponent, isDir: $0.dir, size: 3)
        })
    }

    @MainActor
    func testRemotePathNormalizationAndParents() {
        XCTAssertEqual(RemoteFilesTransfers.normalizedRemotePath("//a/b//"), "a/b")
        XCTAssertEqual(RemoteFilesTransfers.normalizedRemotePath("/"), "")
        XCTAssertEqual(RemoteFilesTransfers.normalizedRemotePath("plain"), "plain")
        XCTAssertEqual(RemoteFilesTransfers.parentRemotePath(of: "a/b/c.txt"), "a/b")
        XCTAssertEqual(RemoteFilesTransfers.parentRemotePath(of: "c.txt"), "")
    }


    @MainActor
    func testDroppingOntoTheFolderAnItemIsAlreadyInIsANoOp() {
        let p = payload(from: "qa_local", [("a/x.txt", false), ("b/y.txt", false)])
        let movable = RemoteFilesTransfers.movableDropItems(payload: p, intoRemote: "qa_local", intoDirPath: "/a")
        XCTAssertEqual(movable.map(\.name), ["y.txt"])
    }

    @MainActor
    func testDroppingAFolderIntoItselfOrItsSubtreeIsRefused() {
        let p = payload(from: "qa_local", [("a/dir", true), ("a/file", false)])
        XCTAssertEqual(RemoteFilesTransfers.movableDropItems(payload: p, intoRemote: "qa_local", intoDirPath: "a/dir").map(\.name), ["file"])
        XCTAssertEqual(RemoteFilesTransfers.movableDropItems(payload: p, intoRemote: "qa_local", intoDirPath: "a/dir/deeper").map(\.name), ["file"])
        XCTAssertEqual(RemoteFilesTransfers.movableDropItems(payload: p, intoRemote: "qa_local", intoDirPath: "a/dirty").map(\.name), ["dir", "file"],
                       "a sibling whose name merely starts the same is not a subtree")
    }

    @MainActor
    func testDropsFromAnotherRemoteAlwaysApply() {
        let p = payload(from: "qa_other", [("a/x.txt", false), ("a/dir", true)])
        XCTAssertEqual(RemoteFilesTransfers.movableDropItems(payload: p, intoRemote: "qa_local", intoDirPath: "a").count, 2)
        XCTAssertEqual(RemoteFilesTransfers.movableDropItems(payload: p, intoRemote: "qa_local", intoDirPath: "a/dir").count, 2)
    }

    // MARK: - Review prompt guard


    func testTestHostsNeverFeedTheReviewPromptCounters() {
        let key = "AppStoreRating_SignificantActionCount"
        let before = UserDefaults.standard.integer(forKey: key)
        AppStoreRatingManager.shared.recordSignificantAction()
        XCTAssertTrue(AppStoreRatingManager.isRunningUnderXCTest)
        XCTAssertEqual(UserDefaults.standard.integer(forKey: key), before)
    }

    // MARK: - Shift-click range selection

    func testRangeSelectionRunsAnchorToTargetInEitherDirection() {
        let shown = ["a", "b", "c", "d", "e"]
        XCTAssertEqual(RemoteFilesLogic.rangeSelection(anchor: "b", target: "d", among: shown), ["b", "c", "d"])
        XCTAssertEqual(RemoteFilesLogic.rangeSelection(anchor: "d", target: "b", among: shown), ["b", "c", "d"])
    }

    func testRangeSelectionWithoutUsableAnchorIsJustTheTarget() {
        let shown = ["a", "b", "c"]
        XCTAssertEqual(RemoteFilesLogic.rangeSelection(anchor: nil, target: "b", among: shown), ["b"])
        XCTAssertEqual(RemoteFilesLogic.rangeSelection(anchor: "gone", target: "c", among: shown), ["c"])
        XCTAssertEqual(RemoteFilesLogic.rangeSelection(anchor: "a", target: "missing", among: shown), ["missing"])
    }
}
