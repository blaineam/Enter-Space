//
//  SyncPreScanTests.swift
//  EnterSpaceTests
//
//  `SyncPreScan.run` over real temp trees: what the source walk excludes,
//  records and refuses, and `FilterPruner`'s rclone-glob semantics.
//
//    * Apple's per-item "exclude from backup" flag becomes a transient
//      exclude (and an excluded directory is not descended into);
//    * a file this process can't open is excluded AND recorded, never left
//      for rclone to fail the whole run on; an unlistable directory is
//      recorded as refused;
//    * a symlink or Finder alias whose target is outside the source and not
//      covered by another sync becomes a follow-once target — inside the
//      source, covered elsewhere, or dangling, it does not;
//    * the sync's own excludes prune whole subtrees (an include can veto),
//      and the app's own File Provider domain is never walked;
//    * cancellation returns a partial result marked aborted.
//
//  Every tree lives under a per-test temp directory.
//

import XCTest
@testable import EnterSpace

final class SyncPreScanTests: XCTestCase {

    private var root: URL!
    private var outside: URL!
    private var lockedPaths: [URL] = []

    override func setUpWithError() throws {
        try super.setUpWithError()
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("SyncPreScanTests-\(UUID().uuidString)", isDirectory: true)
        root = base.appendingPathComponent("Source", isDirectory: true)
        outside = base.appendingPathComponent("Elsewhere", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        for url in lockedPaths {
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        }
        try? FileManager.default.removeItem(at: root.deletingLastPathComponent())
        try super.tearDownWithError()
    }

    // MARK: - Helpers

    @discardableResult
    private func file(_ relative: String, under base: URL? = nil, _ content: String = "data") throws -> URL {
        let url = (base ?? root).appendingPathComponent(relative)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(content.utf8).write(to: url)
        return url
    }

    @discardableResult
    private func dir(_ relative: String, under base: URL? = nil) throws -> URL {
        let url = (base ?? root).appendingPathComponent(relative, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func options(
        honorExclude: Bool = false, symlinks: Bool = false, others: [String] = [],
        excludes: [String] = [], includes: [String] = []
    ) -> SyncPreScan.Options {
        var o = SyncPreScan.Options(detectMountBoundaries: true, honorExcludeFromBackupAttr: honorExclude,
                                    collectExternalSymlinks: symlinks, otherSyncSources: others)
        o.excludeFilters = excludes
        o.includeFilters = includes
        return o
    }

    private func markExcludedFromBackup(_ url: URL) throws {
        var u = url
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try u.setResourceValues(values)
    }

    // MARK: - Exclude-from-backup attribute

    func testTheExcludeFromBackupFlagBecomesATransientExclude() throws {
        try file("keep.txt")
        let cache = try dir("Caches/App")
        try file("Caches/App/blob.bin")
        try file("Caches/App/deeper/more.bin")
        let scratch = try file("scratch.tmp")
        try markExcludedFromBackup(cache)
        try markExcludedFromBackup(scratch)

        let result = SyncPreScan.run(sourceURL: root, options: options(honorExclude: true))
        XCTAssertEqual(Set(result.transientExcludePatterns), ["Caches/App/**", "scratch.tmp"])
        XCTAssertEqual(Set(result.excludeFromBackupHits.map(\.lastPathComponent)), ["App", "scratch.tmp"])
        XCTAssertFalse(result.wasAborted)
        // root contents: keep.txt, Caches, Caches/App, scratch.tmp — App's children are never visited.
        XCTAssertEqual(result.entriesVisited, 4)
    }

    func testTheFlagIsIgnoredWhenTheSyncDoesNotHonourIt() throws {
        let scratch = try file("scratch.tmp")
        try markExcludedFromBackup(scratch)
        let result = SyncPreScan.run(sourceURL: root, options: options(honorExclude: false))
        XCTAssertTrue(result.transientExcludePatterns.isEmpty)
        XCTAssertTrue(result.excludeFromBackupHits.isEmpty)
    }

    // MARK: - Refusals

    func testAFileThisProcessCannotOpenIsExcludedAndRecorded() throws {
        try XCTSkipIf(getuid() == 0, "root can read a 000 file")
        try file("Prefs/readable.plist")
        let locked = try file("Prefs/ByHost/com.apple.MobileSMS.plist")
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: locked.path)
        lockedPaths.append(locked)

        let result = SyncPreScan.run(sourceURL: root, options: options())
        XCTAssertEqual(result.transientExcludePatterns, ["Prefs/ByHost/com.apple.MobileSMS.plist"])
        XCTAssertEqual(result.permissionDeniedPaths.map { $0.standardizedFileURL.path }, [locked.standardizedFileURL.path])
    }

    func testAnUnlistableDirectoryIsRecordedAsRefused() throws {
        try XCTSkipIf(getuid() == 0, "root can list a 000 directory")
        try file("open/a.txt")
        let closed = try dir("closed")
        try file("closed/secret.txt")
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: closed.path)
        lockedPaths.append(closed)

        let result = SyncPreScan.run(sourceURL: root, options: options())
        XCTAssertTrue(result.permissionDeniedPaths.contains { $0.lastPathComponent == "closed" },
                      "\(result.permissionDeniedPaths)")
        XCTAssertFalse(result.transientExcludePatterns.contains("closed/**"),
                       "a refused folder is reported, not silently filtered")
    }

    func testPermissionErrorClassification() {
        XCTAssertTrue(SyncPreScan.isPermissionError(NSError(domain: NSCocoaErrorDomain, code: NSFileReadNoPermissionError)))
        XCTAssertTrue(SyncPreScan.isPermissionError(NSError(domain: NSCocoaErrorDomain, code: NSFileWriteNoPermissionError)))
        XCTAssertTrue(SyncPreScan.isPermissionError(NSError(domain: NSPOSIXErrorDomain, code: Int(EPERM))))
        XCTAssertTrue(SyncPreScan.isPermissionError(NSError(domain: NSPOSIXErrorDomain, code: Int(EACCES))))
        XCTAssertFalse(SyncPreScan.isPermissionError(NSError(domain: NSCocoaErrorDomain, code: NSFileReadNoSuchFileError)),
                       "a vanished file is not a refusal")
        XCTAssertFalse(SyncPreScan.isPermissionError(NSError(domain: NSPOSIXErrorDomain, code: Int(ENOENT))))
        XCTAssertFalse(SyncPreScan.isPermissionError(NSError(domain: NSURLErrorDomain, code: NSURLErrorNotConnectedToInternet)))
    }

    // MARK: - External links

    func testOnlyUncoveredTargetsOutsideTheSourceAreFollowed() throws {
        let fm = FileManager.default
        let external = try dir("Project", under: outside)
        try file("Project/main.swift", under: outside)
        let externalFile = try file("notes.txt", under: outside)
        let covered = try dir("Covered", under: outside)
        try file("inside.txt")

        try fm.createSymbolicLink(at: root.appendingPathComponent("project-link"), withDestinationURL: external)
        try fm.createSymbolicLink(at: root.appendingPathComponent("notes-link"), withDestinationURL: externalFile)
        try fm.createSymbolicLink(atPath: root.appendingPathComponent("relative-inside").path, withDestinationPath: "inside.txt")
        try fm.createSymbolicLink(at: root.appendingPathComponent("covered-link"), withDestinationURL: covered)
        try fm.createSymbolicLink(atPath: root.appendingPathComponent("dangling").path, withDestinationPath: "/nonexistent-\(UUID().uuidString)")

        let result = SyncPreScan.run(sourceURL: root, options: options(symlinks: true, others: [covered.path]))
        let byLink = Dictionary(uniqueKeysWithValues: result.externalSymlinkTargets.map { ($0.linkPath, $0) })
        XCTAssertEqual(Set(byLink.keys.map { ($0 as NSString).lastPathComponent }), ["project-link", "notes-link"])
        let project = try XCTUnwrap(byLink.values.first { ($0.linkPath as NSString).lastPathComponent == "project-link" })
        XCTAssertEqual(project.targetPath, external.standardizedFileURL.path)
        XCTAssertTrue(project.targetIsDirectory)
        let notes = try XCTUnwrap(byLink.values.first { ($0.linkPath as NSString).lastPathComponent == "notes-link" })
        XCTAssertFalse(notes.targetIsDirectory)
    }

    func testAFinderAliasIsResolvedLikeASymlink() throws {
        let target = try dir("AliasTarget", under: outside)
        let bookmark = try target.bookmarkData(options: .suitableForBookmarkFile, includingResourceValuesForKeys: nil, relativeTo: nil)
        try URL.writeBookmarkData(bookmark, to: root.appendingPathComponent("Target alias"))

        let result = SyncPreScan.run(sourceURL: root, options: options(symlinks: true))
        XCTAssertEqual(result.externalSymlinkTargets.count, 1)
        let followed = try XCTUnwrap(result.externalSymlinkTargets.first)
        // The alias resolver may report /private/var for /var: compare the tail.
        XCTAssertTrue(followed.targetPath.hasSuffix("/Elsewhere/AliasTarget"), followed.targetPath)
        XCTAssertTrue(followed.targetIsDirectory)
        XCTAssertTrue(followed.linkPath.hasSuffix("/Source/Target alias"), followed.linkPath)
        _ = target
    }

    func testLinksAreNotResolvedUnlessAsked() throws {
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("link"), withDestinationURL: outside)
        XCTAssertTrue(SyncPreScan.run(sourceURL: root, options: options(symlinks: false)).externalSymlinkTargets.isEmpty)
    }

    // MARK: - Pruning

    func testTheSyncsOwnExcludesPruneWholeSubtrees() throws {
        try file("src/app.swift")
        for i in 0..<5 { try file("node_modules/pkg\(i)/index.js") }
        try file("build.log")
        try file("src/debug.log")

        let result = SyncPreScan.run(sourceURL: root, options: options(excludes: ["node_modules/**", "*.log"]))
        XCTAssertEqual(result.directoriesPrunedByFilter, 1)
        // src, src/app.swift, src/debug.log(skipped after visit), node_modules(pruned), build.log(skipped)
        XCTAssertEqual(result.entriesVisited, 5)
        XCTAssertTrue(result.transientExcludePatterns.isEmpty, "the user's own filters already cover these")
    }

    func testAnIncludeInsideAnExcludedTreeVetoesThePrune() throws {
        try file("Library/Caches/keep/me.txt")
        try file("Library/Caches/other/x.txt")
        let result = SyncPreScan.run(sourceURL: root,
                                     options: options(excludes: ["Library/Caches/**"], includes: ["Library/Caches/keep/**"]))
        XCTAssertEqual(result.directoriesPrunedByFilter, 0)
        XCTAssertEqual(result.entriesVisited, 6)
    }

    func testTheAppsOwnFileProviderDomainIsNeverWalked() throws {
        for i in 0..<3 { try file("Library/CloudStorage/EnterSpace-Vault/f\(i).txt") }
        try file("Library/CloudStorage/OtherProvider/f.txt")
        let result = SyncPreScan.run(sourceURL: root, options: options())
        XCTAssertEqual(result.directoriesPrunedByFilter, 1)
        // Library, CloudStorage, EnterSpace-Vault (pruned), OtherProvider, OtherProvider/f.txt
        XCTAssertEqual(result.entriesVisited, 5)
    }

    // MARK: - Cancellation

    func testCancellationReturnsAPartialAbortedResult() throws {
        for i in 0..<300 { try file("f\(i).txt") }
        var o = options()
        o.shouldCancel = { true }
        let result = SyncPreScan.run(sourceURL: root, options: o)
        XCTAssertTrue(result.wasAborted)
        XCTAssertEqual(result.entriesVisited, 256, "polled every 256 entries")

        let flag = PreScanCancelFlag()
        XCTAssertFalse(flag.isCancelled)
        flag.cancel()
        XCTAssertTrue(flag.isCancelled)
    }

    func testAMissingSourceYieldsAnEmptyResult() {
        let result = SyncPreScan.run(sourceURL: root.appendingPathComponent("gone"), options: .homeBackup)
        XCTAssertEqual(result.entriesVisited, 0)
        XCTAssertFalse(result.wasAborted)
    }

    // MARK: - FilterPruner

    func testFilterPrunerGlobSemantics() {
        let p = FilterPruner(excludePatterns: ["/Library/Caches/**", "**/.Trash/**", "*.tmp", "Logs/?.log", " ", "node_modules/**"],
                             includePatterns: [])
        XCTAssertTrue(p.shouldPruneDirectory("Library/Caches"))
        XCTAssertFalse(p.shouldPruneDirectory("Projects/Library/Caches"), "a leading slash anchors to the root")
        XCTAssertTrue(p.shouldPruneDirectory(".Trash"), "**/ matches zero directories")
        XCTAssertTrue(p.shouldPruneDirectory("a/b/.Trash"))
        XCTAssertTrue(p.shouldPruneDirectory("web/node_modules"), "unanchored matches at any element boundary")
        XCTAssertFalse(p.shouldPruneDirectory("web/my_node_modules"))
        XCTAssertFalse(p.shouldPruneDirectory(""))

        XCTAssertTrue(p.matchesExcludedFile("x.tmp"))
        XCTAssertTrue(p.matchesExcludedFile("deep/dir/x.tmp"))
        XCTAssertFalse(p.matchesExcludedFile("x.tmp.keep"))
        XCTAssertTrue(p.matchesExcludedFile("Logs/a.log"))
        XCTAssertFalse(p.matchesExcludedFile("Logs/ab.log"), "? is one character")
        XCTAssertFalse(p.matchesExcludedFile(""))
    }

    func testIncludePrefixesVetoPruning() {
        let wildcardInclude = FilterPruner(excludePatterns: ["Library/**"], includePatterns: ["*.pdf"])
        XCTAssertFalse(wildcardInclude.shouldPruneDirectory("Library"),
                       "an include that starts with a wildcard could match anywhere — never prune")

        let literal = FilterPruner(excludePatterns: ["Library/**"], includePatterns: ["/Library/Preferences/com.app.plist"])
        XCTAssertFalse(literal.shouldPruneDirectory("Library"))

        let sibling = FilterPruner(excludePatterns: ["Library/**", "Music/**"], includePatterns: ["Library/Keep*/x"])
        XCTAssertFalse(sibling.shouldPruneDirectory("Library"))
        XCTAssertTrue(sibling.shouldPruneDirectory("Music"))

        let exact = FilterPruner(excludePatterns: ["Library/**"], includePatterns: ["Library"])
        XCTAssertFalse(exact.shouldPruneDirectory("Library"))
    }

    func testChangedFileExclusionChecksEveryAncestor() {
        let p = FilterPruner(excludePatterns: ["Library/Caches/**", "*.swp"], includePatterns: [])
        XCTAssertTrue(p.excludesChangedFile("Library/Caches/com.app/blob"))
        XCTAssertTrue(p.excludesChangedFile("Documents/.notes.txt.swp"))
        XCTAssertFalse(p.excludesChangedFile("Library/Preferences/a.plist"))
        XCTAssertFalse(p.excludesChangedFile("Library/Caches"), "the directory name itself, as a file, is not inside it")
    }

    /// File-change runs copy straight from FSEvents, outside rclone's filter,
    /// so the own-state guard has to hold here too — and an include rule,
    /// which can veto ordinary pruning, must not veto it.
    func testOwnStateNeverTravelsOnTheFileChangePathEvenWithAnIncludeAll() {
        let p = FilterPruner(excludePatterns: [], includePatterns: ["**"])
        let cached = CachedChangedPathFilter(p)
        for path in [".enterspace/manifests/X/run.json.deflate", "Music/.enterspace/music/plays/a.json"] {
            XCTAssertTrue(p.excludesChangedFile(path), path)
            XCTAssertTrue(cached.excludesChangedFile(path), path)
        }
        for path in ["enterspace/photo.jpg", "Docs/.enterspace-backup/x", "Docs/a.txt"] {
            XCTAssertFalse(p.excludesChangedFile(path), path)
            XCTAssertFalse(cached.excludesChangedFile(path), path)
        }
    }

    // MARK: - CachedChangedPathFilter

    /// The cached filter must answer exactly like FilterPruner.excludesChangedFile for every path,
    /// in any order, however many times a path or its directory repeats.
    func testCachedChangedPathFilterAgreesWithTheUncachedPruner() {
        let pruner = FilterPruner(
            excludePatterns: ["/Library/Caches/**", "**/.Trash/**", "*.tmp", "Logs/?.log", "node_modules/**", "build/**"],
            includePatterns: ["/build/keep/**", "*.pdf"])
        let paths = [
            "Library/Caches/com.app/blob", "Library/Caches", "Library/Preferences/a.plist",
            "Documents/.Trash/old/x.txt", ".Trash/x", "a/b/c/node_modules/pkg/index.js", "node_modules/x",
            "Logs/1.log", "Logs/12.log", "Logs/sub/1.log", "notes.tmp", "deep/dir/notes.tmp",
            "build/out/a.o", "build/keep/a.o", "build/x", "readme.pdf", "docs/readme.pdf", "plain/file.txt",
            "Library/Caches/com.app/blob", "a/b/c/node_modules/pkg/other.js",
        ]
        let cached = CachedChangedPathFilter(pruner)
        for round in 0..<3 {
            for path in paths + paths.reversed() {
                XCTAssertEqual(cached.excludesChangedFile(path), pruner.excludesChangedFile(path),
                               "round \(round): \(path)")
            }
        }
    }

    func testCachedChangedPathFilterDecidesEachDirectoryOnce() {
        // A directory that is excluded is answered from the cache for every file inside it.
        let pruner = FilterPruner(excludePatterns: ["junk/**"], includePatterns: [])
        let cached = CachedChangedPathFilter(pruner)
        for n in 0..<5_000 { XCTAssertTrue(cached.excludesChangedFile("junk/sub/file\(n).dat")) }
        for n in 0..<5_000 { XCTAssertFalse(cached.excludesChangedFile("keep/sub/file\(n).dat")) }
    }
}
