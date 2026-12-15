//
//  FileProviderLogicTests.swift
//  EnterSpaceTests
//
//  The File Provider extension (EnterSpaceFiles) is not in the test host, so
//  its decisions live in FileProviderLogic (EnterSpaceShared) and are pinned
//  here: identifier/path mapping, which names never sync, remote gating,
//  createItem/modifyItem routing, versions and dates, listing pages, sync
//  anchors, error reporting, custom actions, and the extension's caches.
//  Each group names the field incident it guards where there was one.
//

import FileProvider
import UniformTypeIdentifiers
import XCTest
@testable import EnterSpace

final class FileProviderLogicTests: XCTestCase {

    typealias L = FileProviderLogic

    // MARK: - Names

    func testPackageNamesAreRecognisedByExtensionCaseInsensitively() {
        XCTAssertTrue(L.isPackageName("Report.pages"))
        XCTAssertTrue(L.isPackageName("Deck.KEY"))
        XCTAssertTrue(L.isPackageName("dir/Notes.rtfd"))
        XCTAssertTrue(L.isPackageName("App.xcodeproj"))
        XCTAssertFalse(L.isPackageName("pages"), "no extension")
        XCTAssertFalse(L.isPackageName("notes.txt"))
        XCTAssertFalse(L.isPackageName("archive.pages.zip"))
    }

    func testOnlyLockMarkersAreInternal() {
        XCTAssertTrue(L.isInternalFile("report.docx.enterspace-lock"))
        XCTAssertFalse(L.isInternalFile("enterspace-lock.txt"))
        XCTAssertFalse(L.isInternalFile("report.docx"))
    }

    func testSystemFilesAndLockMarkersAreNeverUploaded() {
        for name in [".DS_Store", "._Report.pages", ".localized", "Icon\r", "a.txt.enterspace-lock"] {
            XCTAssertTrue(L.isIgnoredForUpload(name), name)
        }
        for name in ["Icon", "DS_Store", "x.DS_Store.txt", "_underscore", ".hidden-but-real"] {
            XCTAssertFalse(L.isIgnoredForUpload(name), name)
        }
    }

    func testOnlyPathsBelowAPackageAreInsideOne() {
        XCTAssertTrue(L.isInsidePackage("r/Docs/Report.pages/Data/preview.jpg"))
        XCTAssertTrue(L.isInsidePackage("r/Report.PAGES/index.xml"), "case-insensitive")
        XCTAssertTrue(L.isInsidePackage("r/Notes.rtfd/TXT.rtf"))
        XCTAssertFalse(L.isInsidePackage("r/Docs/Report.pages"), "the package itself is not inside a package")
        XCTAssertFalse(L.isInsidePackage("r/pages/notes.txt"), "a folder named like an extension is not a package")
        XCTAssertFalse(L.isInsidePackage("r/Report.pagesx/a"))
    }

    func testDisplayNameStripsTheDevicePrefixOnly() {
        XCTAssertEqual(L.displayName(of: "__device_1F2E-AB__Desktop"), "Desktop")
        XCTAssertEqual(L.displayName(of: "__device_1F2E-AB__Desktop/sub/file.txt"), "file.txt")
        XCTAssertEqual(L.displayName(of: "r/__device_X__Shown"), "Shown")
        XCTAssertEqual(L.displayName(of: "__device_without_closing"), "__device_without_closing")
        XCTAssertEqual(L.displayName(of: "pcloud/a/b.txt"), "b.txt")
        XCTAssertEqual(L.displayName(of: "pcloud"), "pcloud")
        XCTAssertEqual(L.stripDevicePrefix("__device_ID____double"), "__double", "the first closing marker ends the prefix")
    }

    // MARK: - Identifiers and paths

    func testParentIdentifierIsTheIdentifierMinusItsLastComponent() {
        XCTAssertEqual(L.parentIdentifier(of: "pcloud/a/b.txt"), "pcloud/a")
        XCTAssertEqual(L.parentIdentifier(of: "pcloud/b.txt"), "pcloud")
        XCTAssertNil(L.parentIdentifier(of: "pcloud"), "a remote's parent is the root container")
        XCTAssertNil(L.parentIdentifier(of: ""))
        XCTAssertEqual(L.parentIdentifier(of: "pcloud//b.txt"), "pcloud", "empty components collapse")
    }

    func testChildIdentifierKeepsTheContainerBytesExactly() {
        // 7.0.2: an NFC-rebuilt parent orphaned the children of an NFD-named folder.
        let nfdFolder = "s3/Universita\u{0300}"
        let child = L.childIdentifier(container: nfdFolder, name: "a.txt")
        XCTAssertTrue(child.utf8.starts(with: nfdFolder.utf8))
        XCTAssertEqual(L.parentIdentifier(of: child).map { Array($0.utf8) }, Array(nfdFolder.utf8))
    }

    func testSplitIdentifierSeparatesTheRemoteFromItsPath() {
        XCTAssertNil(L.splitIdentifier(""))
        XCTAssertEqual(L.splitIdentifier("pcloud")?.remote, "pcloud")
        XCTAssertEqual(L.splitIdentifier("pcloud")?.path, "")
        XCTAssertEqual(L.splitIdentifier("pcloud/a/b.txt")?.remote, "pcloud")
        XCTAssertEqual(L.splitIdentifier("pcloud/a/b.txt")?.path, "a/b.txt")
        XCTAssertEqual(L.remoteComponent(of: "pcloud/a"), "pcloud")
        XCTAssertEqual(L.remoteComponent(of: ""), "")
    }

    func testParentAndLeafOfARemotePath() {
        XCTAssertEqual(L.parentAndLeaf(of: "a/b/c.txt").parent, "a/b")
        XCTAssertEqual(L.parentAndLeaf(of: "a/b/c.txt").leaf, "c.txt")
        XCTAssertEqual(L.parentAndLeaf(of: "c.txt").parent, "")
        XCTAssertEqual(L.parentAndLeaf(of: "c.txt").leaf, "c.txt")
        XCTAssertEqual(L.parentAndLeaf(of: "/a/c").parent, "a")
    }

    func testRenameKeepsTheFolderAndMoveJoinsTheDestination() {
        XCTAssertEqual(L.renameTarget(path: "a/b/old.txt", newName: "new.txt"), "a/b/new.txt")
        XCTAssertEqual(L.renameTarget(path: "old.txt", newName: "new.txt"), "new.txt")
        XCTAssertEqual(L.moveTarget(destinationFolderPath: "/", name: "f.txt"), "f.txt")
        XCTAssertEqual(L.moveTarget(destinationFolderPath: "", name: "f.txt"), "f.txt")
        XCTAssertEqual(L.moveTarget(destinationFolderPath: "/x/y", name: "f.txt"), "x/y/f.txt")
        XCTAssertEqual(L.moveTarget(destinationFolderPath: "x", name: "f.txt"), "x/f.txt")
    }

    func testUncachedLookupsGuessFilesByTheirExtension() {
        XCTAssertFalse(L.syntheticIsDirectory(leaf: "photo.jpg"))
        XCTAssertTrue(L.syntheticIsDirectory(leaf: "Projects"))
        XCTAssertFalse(L.syntheticIsDirectory(leaf: ".bashrc"))
    }

    // MARK: - Remote gating

    func testBlockedRemoteReasonsInPrecedenceOrder() {
        XCTAssertNil(L.blockedRemote(isEnabled: true, isHidden: false, isUnsupported: false))
        XCTAssertEqual(L.blockedRemote(isEnabled: false, isHidden: false, isUnsupported: false), .disabled)
        XCTAssertEqual(L.blockedRemote(isEnabled: false, isHidden: true, isUnsupported: false), .hidden)
        XCTAssertEqual(L.blockedRemote(isEnabled: true, isHidden: true, isUnsupported: true), .unsupported)
    }

    func testRootShowsEnabledVisibleSupportedRemotesInOrder() {
        let shown = L.visibleRootRemotes(enabled: ["b", "filen", "a", "secret"], hidden: ["secret"], isUnsupported: { $0 == "filen" })
        XCTAssertEqual(shown, ["b", "a"])
    }

    // Field report (7.4.0): deleted remotes stayed enabled, so their folders stayed
    // in Finder and every listing failed with "didn't find section in config file".
    func testDeletedRemotesLeaveTheEnabledList() {
        let gone = L.deletedEnabledRemotes(enabled: ["nas", "nas-crypt", "syncin"],
                                           configured: ["syncin"],
                                           deleted: ["nas", "nas-crypt"])
        XCTAssertEqual(gone, ["nas", "nas-crypt"])
    }

    func testRemoteMissingFromAPartialConfigAnswerStaysEnabled() {
        // No tombstone: absence alone never switches a remote off.
        XCTAssertEqual(L.deletedEnabledRemotes(enabled: ["nas"], configured: [], deleted: []), [])
    }

    func testRemoteAddedBackUnderADeletedNameStaysEnabled() {
        // Still configured, so a tombstone that has not cleared yet does not count.
        XCTAssertEqual(L.deletedEnabledRemotes(enabled: ["nas"], configured: ["nas"], deleted: ["nas"]), [])
    }

    func testRootItemsToDeleteSkipsRemotesEnabledAgain() {
        XCTAssertEqual(L.rootItemsToDelete(removed: ["nas", "old"], enabled: ["nas", "syncin"]), ["old"])
        XCTAssertEqual(L.rootItemsToDelete(removed: [], enabled: ["nas"]), [])
    }

    func testRoutedChildrenNeverShadowARemote() {
        XCTAssertEqual(L.routedChildIdentifier(remote: "pcloud", destinationPath: "", name: "a.txt"), "pcloud/a.txt")
        XCTAssertEqual(L.routedChildIdentifier(remote: "pcloud", destinationPath: "Inbox/iOS", name: "a.txt"), "pcloud/Inbox/iOS/a.txt")
        XCTAssertTrue(L.showsRoutedChild(name: "a.txt", remoteNames: ["pcloud"]))
        XCTAssertFalse(L.showsRoutedChild(name: "pcloud", remoteNames: ["pcloud"]))
        XCTAssertFalse(L.showsRoutedChild(name: "", remoteNames: []))
        XCTAssertFalse(L.showsRoutedChild(name: "a.enterspace-lock", remoteNames: []))
    }

    // MARK: - createItem

    func testCreateBelowAFolderLandsInsideItNFCNamed() {
        let decomposed = "Cafe\u{0301}.txt"
        let target = L.createTarget(parent: .folder("pcloud/Docs"), filename: decomposed, isFolder: false,
                                    enabledRemotes: ["pcloud"], nameIsUnsupportedRemote: false, routingDestination: nil)
        XCTAssertEqual(target, .create(identifier: "pcloud/Docs/" + "Caf\u{00E9}.txt"))
        if case .create(let id) = target { XCTAssertEqual(Array(id.utf8), Array("pcloud/Docs/Caf\u{00E9}.txt".utf8)) }
    }

    func testSystemFilesAreAcknowledgedWhereverTheyLand() {
        XCTAssertEqual(L.createTarget(parent: .folder("pcloud/Docs"), filename: ".DS_Store", isFolder: false,
                                      enabledRemotes: [], nameIsUnsupportedRemote: false, routingDestination: nil),
                       .ignore(identifier: "pcloud/Docs/.DS_Store"))
        XCTAssertEqual(L.createTarget(parent: .root, filename: "._x", isFolder: false,
                                      enabledRemotes: [], nameIsUnsupportedRemote: false, routingDestination: "pcloud/In"),
                       .ignore(identifier: "._x"))
    }

    func testRootFoldersNamedAfterRemotes() {
        XCTAssertEqual(L.createTarget(parent: .root, filename: "pcloud", isFolder: true, enabledRemotes: ["pcloud"],
                                      nameIsUnsupportedRemote: false, routingDestination: nil), .existingRemote("pcloud"))
        // A Filen remote's folder is never "existing": without routing it is evicted…
        XCTAssertEqual(L.createTarget(parent: .root, filename: "filen", isFolder: true, enabledRemotes: ["filen"],
                                      nameIsUnsupportedRemote: true, routingDestination: nil), .evictRootFolder("filen"))
        // …and with routing it stays at the root (the remote gate evicts it next).
        XCTAssertEqual(L.createTarget(parent: .root, filename: "filen", isFolder: true, enabledRemotes: ["filen"],
                                      nameIsUnsupportedRemote: true, routingDestination: "pcloud/In"), .create(identifier: "filen"))
        XCTAssertEqual(L.createTarget(parent: .root, filename: "Old Remote", isFolder: true, enabledRemotes: ["pcloud"],
                                      nameIsUnsupportedRemote: false, routingDestination: nil), .evictRootFolder("Old Remote"))
    }

    func testRootCreatesGoToTheRoutingDestinationOrAreRefused() {
        XCTAssertEqual(L.createTarget(parent: .root, filename: "scan.pdf", isFolder: false, enabledRemotes: ["pcloud"],
                                      nameIsUnsupportedRemote: false, routingDestination: "pcloud/Inbox"),
                       .create(identifier: "pcloud/Inbox/scan.pdf"))
        XCTAssertEqual(L.createTarget(parent: .root, filename: "New Folder", isFolder: true, enabledRemotes: ["pcloud"],
                                      nameIsUnsupportedRemote: false, routingDestination: "pcloud"),
                       .create(identifier: "pcloud/New Folder"))
        XCTAssertEqual(L.createTarget(parent: .root, filename: "scan.pdf", isFolder: false, enabledRemotes: ["pcloud"],
                                      nameIsUnsupportedRemote: false, routingDestination: nil), .refuseAtRoot)
        // A file named like a remote never goes to the destination (remote names win).
        XCTAssertEqual(L.createTarget(parent: .root, filename: "pcloud", isFolder: false, enabledRemotes: ["pcloud"],
                                      nameIsUnsupportedRemote: false, routingDestination: "pcloud/Inbox"),
                       .create(identifier: "pcloud"))
    }

    func testWorkingSetAndTrashCreatesHaveNoPrefix() {
        XCTAssertEqual(L.createTarget(parent: .systemContainer, filename: "a.txt", isFolder: false, enabledRemotes: [],
                                      nameIsUnsupportedRemote: false, routingDestination: "pcloud/In"),
                       .create(identifier: "a.txt"))
    }

    // MARK: - modifyItem

    func testModifyOperationOrder() {
        XCTAssertEqual(L.modifyOperation(filenameChanged: true, parentChanged: false, hasContents: true, contentsIsDirectory: false), .rename,
                       "a rename wins over contents")
        XCTAssertEqual(L.modifyOperation(filenameChanged: true, parentChanged: true, hasContents: false, contentsIsDirectory: false), .move,
                       "`mv a dir/b` is one move that also renames")
        XCTAssertEqual(L.modifyOperation(filenameChanged: false, parentChanged: false, hasContents: true, contentsIsDirectory: true), .uploadPackage)
        XCTAssertEqual(L.modifyOperation(filenameChanged: false, parentChanged: true, hasContents: true, contentsIsDirectory: false), .uploadContents)
        XCTAssertEqual(L.modifyOperation(filenameChanged: false, parentChanged: false, hasContents: false, contentsIsDirectory: false), .metadataOnly)
    }

    func testKnownModTimeRejectsTheSystemPlaceholderVersion() {
        let real = "2026-09-16T10:00:00Z"
        XCTAssertEqual(L.knownModTime(baseVersion: Data(real.utf8), cachedModTime: "2020-01-01T00:00:00Z"), real)
        // A fresh extension process / right after a rename hands back this literal.
        XCTAssertEqual(L.knownModTime(baseVersion: Data("NSFileProviderEmptyItemVersionBeforeFirstSyncComponent".utf8), cachedModTime: real), real)
        XCTAssertEqual(L.knownModTime(baseVersion: Data(), cachedModTime: real), real, "a template's empty version")
        XCTAssertNil(L.knownModTime(baseVersion: Data([0xFF, 0xFE]), cachedModTime: nil))
    }

    func testUploadedContentsDatePrefersWhatTheSystemSaid() {
        let remembered = Date(timeIntervalSince1970: 100)
        let staged = Date(timeIntervalSince1970: 200)
        XCTAssertEqual(L.uploadedContentsDate(dateFieldChanged: true, remembered: remembered, staged: staged), remembered)
        XCTAssertEqual(L.uploadedContentsDate(dateFieldChanged: false, remembered: remembered, staged: staged), staged)
        XCTAssertEqual(L.uploadedContentsDate(dateFieldChanged: true, remembered: nil, staged: staged), staged)
        XCTAssertEqual(L.uploadedContentsDate(dateFieldChanged: false, remembered: remembered, staged: nil), remembered)
    }

    func testSameSecondSavesAreStampedOneSecondPastTheVersion() {
        // pCloud rounds to whole seconds: two saves in one second share a version.
        let base = Date(timeIntervalSince1970: 1_000)
        XCTAssertEqual(L.stampedUploadDate(staged: base.addingTimeInterval(0.4), base: base), base.addingTimeInterval(1))
        XCTAssertEqual(L.stampedUploadDate(staged: base.addingTimeInterval(-30), base: base), base.addingTimeInterval(1))
        XCTAssertNil(L.stampedUploadDate(staged: base.addingTimeInterval(1), base: base), "already a new second")
        XCTAssertNil(L.stampedUploadDate(staged: nil, base: base))
        XCTAssertNil(L.stampedUploadDate(staged: base, base: nil))
    }

    func testReimportKeepsTheServiceCopyUnlessLocalIsClearlyNewer() {
        let server = "2026-01-01T00:00:00Z"
        let serverDate = server.parseRcloneModTime()!
        XCTAssertTrue(L.localFileIsNewerEdit(localDate: serverDate.addingTimeInterval(10), localSize: 5, serverModTime: server, serverSize: 4))
        XCTAssertFalse(L.localFileIsNewerEdit(localDate: serverDate.addingTimeInterval(10), localSize: 4, serverModTime: server, serverSize: 4),
                       "same size: keep the service's copy")
        XCTAssertFalse(L.localFileIsNewerEdit(localDate: serverDate.addingTimeInterval(2), localSize: 5, serverModTime: server, serverSize: 4),
                       "within the 2 s slack")
        XCTAssertFalse(L.localFileIsNewerEdit(localDate: nil, localSize: 5, serverModTime: server, serverSize: 4))
        XCTAssertFalse(L.localFileIsNewerEdit(localDate: serverDate.addingTimeInterval(10), localSize: 5, serverModTime: "garbage", serverSize: 4))
        XCTAssertTrue(L.localFileIsNewerEdit(localDate: serverDate.addingTimeInterval(10), localSize: nil, serverModTime: server, serverSize: 4))
    }

    func testOnlyNotFoundMeansTheMoveMayHaveHappened() {
        XCTAssertTrue(L.isSourceNotFound("directory not found"))
        XCTAssertTrue(L.isSourceNotFound("object Not Found"))
        XCTAssertFalse(L.isSourceNotFound("permission denied"))
    }

    // MARK: - Item metadata

    func testDisplayDateHidesUnknownDates() {
        XCTAssertNil(L.displayDate(modTime: "0001-01-01T00:00:00Z"), "Go zero time")
        XCTAssertNil(L.displayDate(modTime: "1969-12-31T23:59:59Z"))
        XCTAssertNil(L.displayDate(modTime: ""))
        XCTAssertNil(L.displayDate(modTime: "not a date"))
        XCTAssertEqual(L.displayDate(modTime: "2026-01-02T03:04:05Z"), Date(timeIntervalSince1970: 1_767_323_045))
    }

    func testContentTypes() {
        let folderPages = L.contentType(name: "Report.pages", isDirectory: true, isRoot: false)
        XCTAssertTrue(folderPages.conforms(to: .package), "a folder-form .pages must report a package type")
        XCTAssertFalse(L.contentType(name: "Notes.rtfd", isDirectory: false, isRoot: false).conforms(to: .directory))
        XCTAssertTrue(L.contentType(name: "Notes.rtfd", isDirectory: true, isRoot: false).conforms(to: .package))
        XCTAssertEqual(L.contentType(name: "Projects", isDirectory: true, isRoot: false), .folder)
        XCTAssertEqual(L.contentType(name: "NSFileProviderRootContainerItemIdentifier", isDirectory: false, isRoot: true), .folder)
        XCTAssertTrue(L.contentType(name: "IMG_1.JPG", isDirectory: false, isRoot: false).conforms(to: .image))
        XCTAssertEqual(L.contentType(name: "Makefile", isDirectory: false, isRoot: false), .plainText)
        XCTAssertEqual(L.contentType(name: "x.zzzunknownzzz", isDirectory: false, isRoot: false).preferredFilenameExtension, "zzzunknownzzz",
                       "an unknown extension still gets its own dynamic type")
    }

    func testMediaAndCodeFileFlags() {
        XCTAssertTrue(L.isMedia(.jpeg, isDirectory: false))
        XCTAssertTrue(L.isMedia(.mpeg4Movie, isDirectory: false))
        XCTAssertTrue(L.isMedia(.mp3, isDirectory: false))
        XCTAssertFalse(L.isMedia(.jpeg, isDirectory: true))
        XCTAssertTrue(L.isCodeFile(.swiftSource, isDirectory: false))
        XCTAssertFalse(L.isCodeFile(.pdf, isDirectory: false))
        XCTAssertFalse(L.isCodeFile(.png, isDirectory: false))
        XCTAssertFalse(L.isCodeFile(.folder, isDirectory: true))
    }

    func testCapabilityClasses() {
        XCTAssertEqual(L.capabilityClass(isRoot: true, isDirectory: true, identifier: "", writeRoutingConfigured: false), .root(acceptsNewItems: false))
        XCTAssertEqual(L.capabilityClass(isRoot: true, isDirectory: true, identifier: "", writeRoutingConfigured: true), .root(acceptsNewItems: true))
        XCTAssertEqual(L.capabilityClass(isRoot: false, isDirectory: true, identifier: "pcloud/Projects", writeRoutingConfigured: false), .folder)
        XCTAssertEqual(L.capabilityClass(isRoot: false, isDirectory: true, identifier: "pcloud/Deck.key", writeRoutingConfigured: false), .file,
                       "a package is a document to the system")
        XCTAssertEqual(L.capabilityClass(isRoot: false, isDirectory: false, identifier: "pcloud/a.txt", writeRoutingConfigured: true), .file)
    }

    func testARemotesOwnFolderCanBeFilledButNotDeletedRenamedOrMoved() {
        // Deleting the remote's folder in Finder/Files sent deleteItem("pcloud"),
        // whose path is the remote's root: the delete purged the whole remote.
        // Renaming it crashed the extension; moving it moved the remote's contents.
        XCTAssertEqual(L.capabilityClass(isRoot: false, isDirectory: true, identifier: "pcloud", writeRoutingConfigured: false), .remoteFolder)
        XCTAssertEqual(L.capabilityClass(isRoot: false, isDirectory: true, identifier: "__device_AB12__Desktop", writeRoutingConfigured: false), .remoteFolder)
        XCTAssertTrue(L.isRemoteRoot("pcloud"))
        XCTAssertFalse(L.isRemoteRoot("pcloud/Docs"))
        XCTAssertFalse(L.isRemoteRoot(""))
        XCTAssertEqual(L.capabilityClass(isRoot: false, isDirectory: false, identifier: "notes.txt", writeRoutingConfigured: false), .file,
                       "a file is never a remote")
    }

    func testDownloadStrategyBoundaries() {
        let mb: Int64 = 1024 * 1024
        XCTAssertEqual(L.downloadStrategy(fileExtension: "HEIC", size: 500 * mb), .imageOptimized)
        XCTAssertEqual(L.downloadStrategy(fileExtension: "mov", size: 51 * mb), .streaming)
        XCTAssertEqual(L.downloadStrategy(fileExtension: "mov", size: 51 * mb - 1), .chunked, "whole megabytes: 50.99 MB is 50")
        XCTAssertEqual(L.downloadStrategy(fileExtension: "zip", size: 2 * mb), .chunked)
        XCTAssertEqual(L.downloadStrategy(fileExtension: "zip", size: 2 * mb - 1), .direct)
        XCTAssertEqual(L.downloadStrategy(fileExtension: "", size: 0), .direct)
    }

    // MARK: - Listing pages

    func testPageTokensRoundTripAndForeignPagesStartAtTheTop() {
        XCTAssertEqual(L.pageOffset(L.pageToken(offset: 5_000)), 5_000)
        XCTAssertEqual(L.pageOffset(L.pageToken(offset: 0)), 0)
        XCTAssertEqual(L.pageOffset(Data("espg:-3".utf8)), 0)
        XCTAssertEqual(L.pageOffset(Data("espg:x".utf8)), 0)
        XCTAssertEqual(L.pageOffset(NSFileProviderPage.initialPageSortedByName as Data), 0)
        XCTAssertEqual(L.pageOffset(NSFileProviderPage.initialPageSortedByDate as Data), 0)
        XCTAssertEqual(L.pageOffset(Data([0xFF])), 0)
    }

    /// Runs a whole listing through the cursor page by page, the way the
    /// enumerator does, and returns every page's emitted names.
    private func pages(of names: [String], pageSize: Int) -> [[String]] {
        var result: [[String]] = []
        var offset: Int? = 0
        while let start = offset, result.count < 100 {
            var cursor = L.PageCursor(startOffset: start, pageSize: pageSize)
            var page: [String] = []
            loop: for name in names {
                switch cursor.step(name: name) {
                case .skip: continue
                case .pageFull: break loop
                case .emit: page.append(name)
                }
            }
            result.append(page)
            offset = cursor.nextOffset
        }
        return result
    }

    func testPagesCoverTheListingOnceAndInOrder() {
        // 2026: folders of thousands of entries crashed the extension
        // (__FILEPROVIDER_OBSERVER_TOO_MANY_ITEMS__) before listings were paged.
        let names = (0..<12).map { "f\($0)" }
        let result = pages(of: names, pageSize: 5)
        XCTAssertEqual(result.map(\.count), [5, 5, 2])
        XCTAssertEqual(result.flatMap { $0 }, names)
    }

    func testAnExactlyFullPageEndsTheListing() {
        let result = pages(of: ["a", "b", "c"], pageSize: 3)
        XCTAssertEqual(result, [["a", "b", "c"]], "no empty extra page when nothing follows")
    }

    func testLockMarkersDoNotShiftPageOffsets() {
        let names = ["a", "a.enterspace-lock", "b", "c", "c.enterspace-lock", "d", "e"]
        let result = pages(of: names, pageSize: 2)
        XCTAssertEqual(result.flatMap { $0 }, ["a", "b", "c", "d", "e"])
        XCTAssertEqual(Set(result.flatMap { $0 }).count, 5, "nothing delivered twice")
    }

    func testEmptyNamesDoNotShiftPageOffsets() {
        // An empty name counted toward the next page's skip but not toward this
        // page's emitted count, so "b" came back on page 2 as well.
        let names = ["a", "", "b", "c", "", "d"]
        let result = pages(of: names, pageSize: 2)
        XCTAssertEqual(result, [["a", "b"], ["c", "d"]])
    }

    func testCursorClampsANegativeStart() {
        var cursor = L.PageCursor(startOffset: -4, pageSize: 1)
        XCTAssertEqual(cursor.step(name: "a"), .emit)
        XCTAssertEqual(cursor.step(name: "b"), .pageFull)
        XCTAssertEqual(cursor.nextOffset, 1)
    }

    // MARK: - Sync anchors

    func testRemotesAnchorTracksEverythingThatShapesTheRoot() {
        let base = L.remotesAnchor(enabledRemotes: ["a", "b"], routingEnabled: false, routingRemote: "", routingPath: "", stableAnchor: "stable-10")
        XCTAssertTrue(base.hasPrefix("ws-"))
        XCTAssertEqual(base, L.remotesAnchor(enabledRemotes: ["b", "a"], routingEnabled: false, routingRemote: "", routingPath: "", stableAnchor: "stable-10"),
                       "order of the enabled list doesn't matter")
        let variants = [
            L.remotesAnchor(enabledRemotes: ["a"], routingEnabled: false, routingRemote: "", routingPath: "", stableAnchor: "stable-10"),
            L.remotesAnchor(enabledRemotes: ["a", "b"], routingEnabled: true, routingRemote: "", routingPath: "", stableAnchor: "stable-10"),
            L.remotesAnchor(enabledRemotes: ["a", "b"], routingEnabled: false, routingRemote: "a", routingPath: "", stableAnchor: "stable-10"),
            L.remotesAnchor(enabledRemotes: ["a", "b"], routingEnabled: false, routingRemote: "", routingPath: "In", stableAnchor: "stable-10"),
            L.remotesAnchor(enabledRemotes: ["a", "b"], routingEnabled: false, routingRemote: "", routingPath: "", stableAnchor: "stable-11"),
        ]
        XCTAssertEqual(Set(variants + [base]).count, 6, "every input moves the anchor")
    }

    func testStableAnchorChangesWithTheBuild() {
        XCTAssertEqual(L.stableAnchor(build: "1043"), "stable-1043")
        XCTAssertEqual(L.stableAnchor(build: nil), "stable-0")
    }

    func testWorkingSetAnchorSurvivesNewGenerationsButNotRemoteChanges() {
        let anchor = Data(L.workingSetAnchor(remotesAnchor: "ws-1", generation: 7).utf8)
        XCTAssertEqual(String(data: anchor, encoding: .utf8), "ws-1#7")
        XCTAssertTrue(L.workingSetAnchorIsCurrent(anchor, remotesAnchor: "ws-1"))
        XCTAssertFalse(L.workingSetAnchorIsCurrent(anchor, remotesAnchor: "ws-2"))
        XCTAssertTrue(L.workingSetAnchorIsCurrent(Data("ws-1".utf8), remotesAnchor: "ws-1"), "a pre-generation anchor")
        XCTAssertFalse(L.workingSetAnchorIsCurrent(Data(), remotesAnchor: "ws-1"))
    }

    // MARK: - Errors

    func testFileProviderErrorCodesMatchTheFramework() {
        XCTAssertEqual(L.fileProviderErrorDomain, NSFileProviderErrorDomain)
        XCTAssertEqual(L.notAuthenticatedCode, NSFileProviderError.Code.notAuthenticated.rawValue)
        XCTAssertEqual(L.insufficientQuotaCode, NSFileProviderError.Code.insufficientQuota.rawValue)
        XCTAssertEqual(L.serverUnreachableCode, NSFileProviderError.Code.serverUnreachable.rawValue)
    }

    func testListingFailureReasonsMatchTheAppsExplanations() {
        XCTAssertEqual(L.listingFailureReason("SCRYPT_CACHE_MISS for remote"), .encryptedRemoteKeyNotCached)
        XCTAssertEqual(L.listingFailureReason("failed to decrypt filename"), .encryptedRemoteKeyNotCached)
        XCTAssertEqual(L.listingFailureReason("EXC_RESOURCE high watermark"), .largeDirectoryMemoryLimit)
        XCTAssertEqual(L.listingFailureReason("didn't find section in config file"), .unknown)
        // The app reads the raw value back through SharedData.FPEAuthReason.
        for reason in [L.ListingFailureReason.encryptedRemoteKeyNotCached, .largeDirectoryMemoryLimit, .unknown] {
            XCTAssertNotNil(SharedData.FPEAuthReason(rawValue: reason.rawValue), reason.rawValue)
        }
    }

    func testOnlyRealAuthProblemsPauseTheDomain() {
        XCTAssertTrue(L.isAuthFailure("HTTP 401 Unauthorized"))
        XCTAssertTrue(L.isAuthFailure("oauth2: token expired"))
        XCTAssertTrue(L.isAuthFailure("Access Denied"))
        XCTAssertFalse(L.isAuthFailure("didn't find section in config file (\"S3\")"),
                       "a listing before the config loaded paused the whole domain")
        XCTAssertFalse(L.isAuthFailure("connection reset by peer"))
    }

    func testRetryableListingErrors() {
        XCTAssertTrue(L.isRetryableListingError(domain: NSFileProviderErrorDomain, code: NSFileProviderError.Code.serverUnreachable.rawValue, description: ""))
        XCTAssertFalse(L.isRetryableListingError(domain: NSFileProviderErrorDomain, code: NSFileProviderError.Code.noSuchItem.rawValue, description: "x"))
        XCTAssertTrue(L.isRetryableListingError(domain: NSURLErrorDomain, code: NSURLErrorTimedOut, description: ""))
        XCTAssertFalse(L.isRetryableListingError(domain: NSURLErrorDomain, code: NSURLErrorBadURL, description: "bad"))
        XCTAssertTrue(L.isRetryableListingError(domain: "rclone", code: 1, description: "Network is unreachable"))
        XCTAssertFalse(L.isRetryableListingError(domain: "rclone", code: 1, description: "permission denied"))
    }

    // MARK: - Custom actions

    func testAppHandledActionsOpenTheAppWithTheIdentifier() throws {
        let url = try XCTUnwrap(L.actionURL(actionID: "com.blainemiller.respace.remote.action.TimePortal", identifier: "pcloud/My Docs/a&b.txt"))
        XCTAssertEqual(url.scheme, "enterspace")
        XCTAssertEqual(url.host, "timeportal")
        let path = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "path" }?.value
        XCTAssertEqual(path, "pcloud/My Docs/a&b.txt", "the identifier survives query encoding")
        XCTAssertEqual(L.actionURL(actionID: "com.blainemiller.respace.remote.action.OpenInCodeEditor", identifier: "r/a")?.host, "code-editor")
        XCTAssertEqual(L.actionURL(actionID: "com.blainemiller.respace.remote.action.RequestFiles", identifier: "r/a")?.host, "request-files")
        XCTAssertEqual(L.actionURL(actionID: "com.blainemiller.respace.remote.action.OpenInMediaGallery", identifier: "r/a")?.host, "media-gallery")
        XCTAssertEqual(L.actionURL(actionID: "com.blainemiller.respace.remote.action.PublicLink", identifier: "r/a")?.host, "public-link")
        XCTAssertNil(L.actionURL(actionID: L.refreshActionID, identifier: "r/a"), "Refresh is handled in the extension")
        XCTAssertNil(L.actionURL(actionID: "com.example.unknown", identifier: "r/a"))
    }

    func testActionIdentifiersMatchTheExtensionPlist() throws {
        // The Info.plist declares the actions Finder shows; an id typo here
        // silently turns an action into a no-op.
        //
        // Read the BUILT extension's Info.plist from the test host's PlugIns,
        // NOT the source tree via #filePath: the host is the sandboxed app,
        // and a checkout under iCloud Documents is TCC-protected / possibly
        // dataless, so that read hung for 3.5 hours in the macOS Soren gate
        // (same trap as SubscriptionRulesTests' .storekit read).
        let plugins = try XCTUnwrap(Bundle.main.builtInPlugInsURL, "test host has no PlugIns folder")
        let appex = try XCTUnwrap(Bundle(url: plugins.appendingPathComponent("EnterSpaceFiles.appex")),
                                  "EnterSpaceFiles.appex is not embedded in the test host")
        let root = try XCTUnwrap(appex.infoDictionary)
        let ext = try XCTUnwrap(root["NSExtension"] as? [String: Any])
        let actions = try XCTUnwrap(ext["NSExtensionFileProviderActions"] as? [[String: Any]])
        let declared = Set(actions.compactMap { $0["NSExtensionFileProviderActionIdentifier"] as? String })
        XCTAssertTrue(declared.contains(L.refreshActionID))
        #if os(macOS)
        // Version History is presented by the Finder UI extension (EnterSpaceFilesUI declares it too),
        // so it is declared here without an app URL host.
        let uiHandled: Set<String> = ["com.blainemiller.respace.remote.action.VersionHistory"]
        XCTAssertEqual(declared, Set(L.actionHosts.keys).union([L.refreshActionID]).union(uiHandled),
                       "every declared macOS action is handled, and every handled one is declared")
        #else
        // The iOS extension declares only Refresh; whatever it declares must be handled.
        XCTAssertTrue(declared.isSubset(of: Set(L.actionHosts.keys).union([L.refreshActionID])),
                      "every declared iOS action is handled")
        #endif
    }

    func testRefreshRelistsFoldersAndTheFolderHoldingAFile() {
        var statted = false
        let stat: () -> Bool = { statted = true; return true }
        XCTAssertTrue(L.refreshRelistsItself(identifier: "pcloud", isTracked: false, cachedIsDirectory: nil, statsAsFile: stat))
        XCTAssertTrue(L.refreshRelistsItself(identifier: "pcloud/Docs", isTracked: true, cachedIsDirectory: false, statsAsFile: stat))
        XCTAssertTrue(L.refreshRelistsItself(identifier: "pcloud/Docs", isTracked: false, cachedIsDirectory: true, statsAsFile: stat))
        XCTAssertFalse(L.refreshRelistsItself(identifier: "pcloud/a.txt", isTracked: false, cachedIsDirectory: false, statsAsFile: stat))
        XCTAssertFalse(statted, "nothing asks the service while the answer is known")
        XCTAssertFalse(L.refreshRelistsItself(identifier: "pcloud/a.txt", isTracked: false, cachedIsDirectory: nil, statsAsFile: stat))
        XCTAssertTrue(statted)
        XCTAssertTrue(L.refreshRelistsItself(identifier: "pcloud/Docs", isTracked: false, cachedIsDirectory: nil, statsAsFile: { false }))
    }

    // MARK: - Item cache

    func testItemCacheExpiresAfterFiveMinutes() {
        var cache = L.ItemCache()
        let entry = L.ItemCache.Entry(isDir: false, modTime: "2026-01-01T00:00:00Z", size: 3)
        cache.put("r/a", entry, now: 1_000)
        XCTAssertEqual(cache.get("r/a", now: 1_000 + 300), entry, "still fresh at exactly the expiry")
        XCTAssertNil(cache.get("r/a", now: 1_000 + 300.5))
        XCTAssertEqual(cache.count, 0, "an expired entry is dropped on lookup")
        XCTAssertNil(cache.get("r/missing", now: 0))
    }

    func testItemCachePrunesOnlyExpiredEntriesPastTheThreshold() {
        var cache = L.ItemCache()
        let entry = L.ItemCache.Entry(isDir: false, modTime: "m", size: 0)
        for i in 0..<L.ItemCache.pruneThreshold { cache.put("old/\(i)", entry, now: 0) }
        XCTAssertEqual(cache.count, L.ItemCache.pruneThreshold)
        cache.put("fresh/0", entry, now: 1_000)
        XCTAssertEqual(cache.count, 1, "past the threshold, the expired entries go")
        for i in 0..<L.ItemCache.pruneThreshold { cache.put("fresh/\(i + 1)", entry, now: 1_001) }
        XCTAssertEqual(cache.count, L.ItemCache.pruneThreshold + 1, "fresh entries are never pruned")
    }

    func testLatestModTimeIsPerRemoteWithAStableFallback() {
        var cache = L.ItemCache()
        cache.put("r1/a", .init(isDir: false, modTime: "2026-01-01T00:00:00Z", size: 0), now: 0)
        cache.put("r1/b", .init(isDir: false, modTime: "2026-03-01T00:00:00Z", size: 0), now: 0)
        cache.put("r10/c", .init(isDir: false, modTime: "2027-01-01T00:00:00Z", size: 0), now: 0)
        XCTAssertEqual(cache.latestModTime(remote: "r1", now: 10), "2026-03-01T00:00:00Z", "r10 is not under r1")
        XCTAssertEqual(cache.latestModTime(remote: "none", now: 10), L.ItemCache.fallbackModTime)
        XCTAssertEqual(cache.latestModTime(remote: "r1", now: 1_000), L.ItemCache.fallbackModTime, "expired entries don't count")
    }

    // MARK: - Rename redirects

    func testRenameRedirectsResolveTheItemAndEverythingBelowIt() {
        var redirects = L.RenameRedirects()
        redirects.track(from: "pcloud/Test folder/Public Folder copy", to: "pcloud/Test folder/the fox'e", now: 0)
        XCTAssertEqual(redirects.newIdentifier(for: "pcloud/Test folder/Public Folder copy", now: 1), "pcloud/Test folder/the fox'e")
        XCTAssertEqual(redirects.newIdentifier(for: "pcloud/Test folder/Public Folder copy/sub/x.txt", now: 1), "pcloud/Test folder/the fox'e/sub/x.txt")
        XCTAssertNil(redirects.newIdentifier(for: "pcloud/Test folder/Public Folder copy 2", now: 1), "a sibling with the same prefix is not below it")
        XCTAssertNil(redirects.newIdentifier(for: "pcloud/Test folder/Public Folder copy", now: 30), "redirects last 30 s")
    }

    func testRenameRedirectsKeepOnlyTheMostRecentEight() {
        var redirects = L.RenameRedirects()
        for i in 0..<10 { redirects.track(from: "r/\(i)", to: "r/n\(i)", now: 0) }
        XCTAssertEqual(redirects.count, L.RenameRedirects.capacity)
        XCTAssertNil(redirects.newIdentifier(for: "r/0", now: 0))
        XCTAssertNil(redirects.newIdentifier(for: "r/1", now: 0))
        XCTAssertEqual(redirects.newIdentifier(for: "r/9", now: 0), "r/n9")
        redirects.track(from: "r/9", to: "r/again", now: 0)
        XCTAssertEqual(redirects.newIdentifier(for: "r/9", now: 0), "r/again", "renaming again replaces the redirect")
        XCTAssertEqual(redirects.count, L.RenameRedirects.capacity)
    }

    // MARK: - Local dates

    func testLocalDatesAreEchoedOnlyWhileTheVersionHolds() {
        var dates = L.LocalDates()
        let date = Date(timeIntervalSince1970: 1_757_000_000.25)
        XCTAssertTrue(dates.remember(date, for: "r/a.rtf", version: "v1"))
        XCTAssertFalse(dates.remember(date, for: "r/a.rtf", version: "v1"), "unchanged: no write needed")
        XCTAssertFalse(dates.remember(nil, for: "r/a.rtf", version: "v2"))
        XCTAssertEqual(dates.date(for: "r/a.rtf", version: "v1"), date)
        XCTAssertNil(dates.date(for: "r/a.rtf", version: "v2"), "a new version is a new file")
        XCTAssertNil(dates.date(for: "r/a.rtf", version: nil))
        XCTAssertNil(dates.date(for: "r/other", version: "v1"))
    }

    func testLocalDatesStartOverPastCapacity() {
        var dates = L.LocalDates()
        for i in 0...L.LocalDates.capacity { dates.remember(Date(timeIntervalSince1970: 1), for: "r/\(i)", version: "v") }
        XCTAssertEqual(dates.entries.count, L.LocalDates.capacity + 1)
        dates.remember(Date(timeIntervalSince1970: 2), for: "r/new", version: "v")
        XCTAssertEqual(dates.entries.count, 1)
        XCTAssertNotNil(dates.date(for: "r/new", version: "v"))
    }

    func testLocalDatesReadTheExistingFileFormat() throws {
        // fpe_local_dates.json from 7.0.x: a bare dictionary.
        let legacy = Data(#"{"r\/a.txt":{"date":1757000000.5,"version":"2026-09-16T10:00:00Z"}}"#.utf8)
        let dates = try JSONDecoder().decode(L.LocalDates.self, from: legacy)
        XCTAssertEqual(dates.date(for: "r/a.txt", version: "2026-09-16T10:00:00Z"), Date(timeIntervalSince1970: 1_757_000_000.5))
        let reencoded = try JSONSerialization.jsonObject(with: JSONEncoder().encode(dates)) as? [String: Any]
        XCTAssertNotNil(reencoded?["r/a.txt"], "written back in the same shape")
    }

    // MARK: - Packages

    private func entry(_ name: String, in folder: String = "Docs/Report.pages", isDir: Bool = false, _ modTime: String) -> L.ListedEntry {
        L.ListedEntry(name: name, path: "\(folder)/\(name)", isDir: isDir, modTime: modTime)
    }

    func testPackageVersionIsTheNewestFileInside() {
        let listing = [
            entry("Index.zip", "2026-09-01T10:00:00Z"),
            entry("Data", isDir: true, "2027-01-01T00:00:00Z"),
            entry("preview.jpg", "2026-09-01T10:00:05.5+02:00"),
            entry("Metadata.plist", "2026-09-01T09:00:00Z"),
            entry("bad", "garbage"),
        ]
        // 10:00:05.5+02:00 is 08:00:05.5Z: older than Index.zip, despite sorting later as text.
        XCTAssertEqual(L.packageVersion(path: "Docs/Report.pages", listing: listing), "2026-09-01T10:00:00Z")
    }

    func testASingleFileDocumentHasNoPackageVersion() {
        let single = [L.ListedEntry(name: "Report.pages", path: "Docs/Report.pages", isDir: false, modTime: "2026-09-01T10:00:00Z")]
        XCTAssertNil(L.packageVersion(path: "Docs/Report.pages", listing: single))
        XCTAssertNil(L.packageVersion(path: "/Docs/Report.pages/", listing: single), "slashes don't matter")
        let nfd = [L.ListedEntry(name: "Re\u{0301}sume\u{0301}.pages", path: "", isDir: false, modTime: "2026-09-01T10:00:00Z")]
        XCTAssertNil(L.packageVersion(path: "Docs/R\u{00E9}sum\u{00E9}.pages", listing: nfd), "names compare in one normalization form")
        XCTAssertNil(L.packageVersion(path: "Docs/Empty.pages", listing: []))
        XCTAssertNil(L.packageVersion(path: "Docs/Only.pages", listing: [entry("Data", in: "Docs/Only.pages", isDir: true, "2026-01-01T00:00:00Z")]))
    }

    func testStalePackageEntriesSkipWhatADeletedFolderTakesAlong() {
        let remote: [(relative: String, isDir: Bool)] = [
            ("Index.zip", false), ("Data", true), ("Data/old.jpg", false), ("Data/keep.jpg", false),
            ("Old", true), ("Old/a", false), ("Old/Deeper", true), ("Old/Deeper/b", false),
            ("Caf\u{00E9}.txt", false),
        ]
        let stale = L.stalePackageEntries(localRelativePaths: ["Index.zip", "Data", "Data/keep.jpg", "Cafe\u{0301}.txt"], remote: remote)
        XCTAssertEqual(stale, ["Data/old.jpg", "Old"])
    }

    // MARK: - Files "paused": domain-level vs transient errors, diagnostics

    func testOnlyAuthAndQuotaAreDomainLevel() {
        XCTAssertTrue(L.isDomainLevel(.notAuthenticated))
        XCTAssertTrue(L.isDomainLevel(.insufficientQuota))
        XCTAssertFalse(L.isDomainLevel(.serverUnreachable))
        XCTAssertFalse(L.isDomainLevel(.cannotSynchronize))
        XCTAssertTrue(L.isTransient(.serverUnreachable))
        XCTAssertTrue(L.isTransient(.cannotSynchronize))
        XCTAssertFalse(L.isTransient(.noSuchItem))
    }

    func testLockedStorageAsksForSignInOnlyWhenSomeoneIsLooking() {
        XCTAssertEqual(L.lockedReadErrorCode(askedBySystem: false, canPrompt: true), .notAuthenticated)
        // the sync system's own checks must not pause every other remote
        XCTAssertEqual(L.lockedReadErrorCode(askedBySystem: true, canPrompt: true), .serverUnreachable)
        XCTAssertEqual(L.lockedReadErrorCode(askedBySystem: false, canPrompt: false), .serverUnreachable)
        XCTAssertEqual(L.lockedReadErrorCode(askedBySystem: true, canPrompt: false), .serverUnreachable)
    }

    func testTransientErrorIsItemLevelNotAFileProviderDomainError() {
        let e = L.transientItemError(underlying: NSError(domain: "x", code: 1))
        XCTAssertNotEqual(e.domain, NSFileProviderErrorDomain)
        XCTAssertEqual(e.domain, NSURLErrorDomain)
        XCTAssertNotNil(e.userInfo[NSUnderlyingErrorKey])
        XCTAssertEqual(L.transientItemError(underlying: nil, timedOut: true).code, NSURLErrorTimedOut)
    }

    func testDomainErrorLogRecordsLevelAndCaps() {
        var lines: [String] = []
        for i in 0..<50 { lines = L.appendDomainErrorLog(lines, code: i, site: "x", now: Date(timeIntervalSince1970: 0)) }
        XCTAssertEqual(lines.count, 40)
        XCTAssertTrue(lines.last!.contains("level=domain"))
        XCTAssertTrue(L.appendDomainErrorLog([], code: 1, site: "x", now: Date(), level: "item")[0].contains("level=item"))
    }

    func testRecordSuccessIsThrottledPerOperation() {
        let t = Date(timeIntervalSince1970: 1000)
        let first = L.recordSuccess([:], op: "createItem(basedOn:)", now: t)
        XCTAssertEqual(first?.keys.first, "createItem")
        XCTAssertNil(L.recordSuccess(first!, op: "createItem", now: t.addingTimeInterval(5)))
        XCTAssertNotNil(L.recordSuccess(first!, op: "createItem", now: t.addingTimeInterval(30)))
        XCTAssertNotNil(L.recordSuccess(first!, op: "deleteItem", now: t.addingTimeInterval(1)))
    }

    func testDiagnosticsReportHasNoPathsNamesOrAddresses() {
        let report = L.diagnosticsReport(
            domainErrors: ["2026-10-12T10:00:00Z code=1 level=domain site=enumerator(for:request:) /Users/me/Secret Plans.pdf me@x.com"],
            lastSuccess: ["fetchContents": "2026-10-12T10:00:00Z"],
            domainState: "registered", appVersion: "7.2.0", build: "1169", osVersion: "iOS 27", generated: Date(timeIntervalSince1970: 0))
        XCTAssertTrue(report.contains("7.2.0 (1169)"))
        XCTAssertTrue(report.contains("site=enumerator"))
        XCTAssertFalse(report.contains("Secret"))
        XCTAssertFalse(report.contains("/Users"))
        XCTAssertFalse(report.contains("me@x.com"))
        XCTAssertTrue(report.contains("fetchContents: 2026-10-12T10:00:00Z"))
        XCTAssertTrue(L.diagnosticsReport(domainErrors: [], lastSuccess: [:], domainState: "s", appVersion: "a", build: "b", osVersion: "o", generated: Date()).contains("none"))
    }

    func testRemoteAuthFailureIsRecordedPerRemoteAndCountedInTheReportOnly() {
        let rec = L.recordRemoteAuthFailure([:], remote: "PCloud Family", now: Date(timeIntervalSince1970: 0))
        XCTAssertEqual(Array(rec.keys), ["PCloud Family"])
        XCTAssertTrue(L.isAuthFailure("pcloud error: Revoked 'access_token' provided (2095)"))
        let report = L.diagnosticsReport(domainErrors: [], lastSuccess: [:], domainState: "s", appVersion: "a", build: "b",
                                         osVersion: "o", generated: Date(), remotesNeedingSignIn: rec.count)
        XCTAssertTrue(report.contains("Remotes needing sign-in again: 1"))
        XCTAssertFalse(report.contains("PCloud"))
    }

    func testFetchBackoffGrowsExponentiallyAndGivesUp() {
        let b = RemoteFetchBackoff(baseDelay: 10, maxDelay: 100, maxFailures: 4)
        let t = Date(timeIntervalSince1970: 0)
        XCTAssertTrue(b.shouldAttempt("k", now: t))
        b.recordFailure("k", now: t)
        XCTAssertFalse(b.shouldAttempt("k", now: t.addingTimeInterval(9)))
        XCTAssertTrue(b.shouldAttempt("k", now: t.addingTimeInterval(10)))
        b.recordFailure("k", now: t)                       // 2 failures -> 20 s
        XCTAssertFalse(b.shouldAttempt("k", now: t.addingTimeInterval(19)))
        XCTAssertEqual(b.delay(afterFailures: 5), 100, "capped")
        b.recordFailure("k", now: t); b.recordFailure("k", now: t)   // 4 failures = cap
        XCTAssertFalse(b.shouldAttempt("k", now: t.addingTimeInterval(1_000_000)), "gave up")
        XCTAssertTrue(b.shouldAttempt("other", now: t))
        b.recordSuccess("k")
        XCTAssertTrue(b.shouldAttempt("k", now: t))
    }

    func testSubscriptionGateAllowsAFlickerButBlocksARealLapse() {
        let now = Date(timeIntervalSince1970: 1_000_000)
        XCTAssertTrue(L.subscriptionGateAllows(flag: true, lastActive: nil, now: now))
        // Flag briefly false/absent right after the app confirmed access: keep serving.
        XCTAssertTrue(L.subscriptionGateAllows(flag: false, lastActive: now.addingTimeInterval(-60), now: now))
        XCTAssertTrue(L.subscriptionGateAllows(flag: nil, lastActive: now.addingTimeInterval(-3600), now: now))
        // Never confirmed, or confirmed longer than the grace ago: block.
        XCTAssertFalse(L.subscriptionGateAllows(flag: false, lastActive: nil, now: now))
        XCTAssertFalse(L.subscriptionGateAllows(flag: nil, lastActive: nil, now: now))
        XCTAssertFalse(L.subscriptionGateAllows(flag: false, lastActive: now.addingTimeInterval(-L.subscriptionGateGrace - 1), now: now))
        // A timestamp from the future (clock change) never grants access.
        XCTAssertFalse(L.subscriptionGateAllows(flag: false, lastActive: now.addingTimeInterval(120), now: now))
    }

    func testTheGateReadsTheKeyTheSubscriptionManagerWrites() {
        XCTAssertEqual(L.subscriptionLastActiveKey, SubscriptionRules.lastActiveKey)
    }
}
