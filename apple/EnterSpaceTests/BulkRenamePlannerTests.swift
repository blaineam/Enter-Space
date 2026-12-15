//
//  BulkRenamePlannerTests.swift
//  EnterSpaceTests
//
//  Bulk rename runs real `RemoteFiles.rename` calls one after another, so the
//  plan has to be right BEFORE the first call goes out. These tests pin the
//  naming rules (tokens, padding, extension handling, find & replace) and, more
//  importantly, every way a plan can be unsafe: duplicate targets, collisions
//  with untouched files, empty names, and the shift/swap/chain hazard where a
//  target is another selected item's current name.
//
//  Pure value tests — no rclone, no network, no UI.
//

import XCTest
@testable import EnterSpace

final class BulkRenamePlannerTests: XCTestCase {

    private typealias Planner = BulkRenamePlanner

    // MARK: - Fixtures

    private func file(_ name: String, path: String? = nil) -> Planner.Item {
        Planner.Item(displayName: name, isDir: false, path: path ?? name)
    }

    private func folder(_ name: String, path: String? = nil) -> Planner.Item {
        Planner.Item(displayName: name, isDir: true, path: path ?? name)
    }

    /// Plans against a listing that, like the real sheet, already contains the
    /// selection itself; pass `existing` to add untouched neighbours.
    private func plan(_ mode: Planner.Mode,
                      _ items: [Planner.Item],
                      existing: Set<String> = []) -> Planner.Plan {
        Planner.plan(mode: mode, items: items, existingNames: existing.union(items.map(\.displayName)))
    }

    private func targets(_ plan: Planner.Plan) -> [String] {
        plan.entries.map(\.newDisplayName)
    }

    private func numbered(_ count: Int, ext: String = "txt") -> [Planner.Item] {
        (1...count).map { file("f\($0).\(ext)") }
    }

    // MARK: - Splitting

    func testSplitFollowsPathExtensionSemantics() {
        let cases: [(name: String, isDir: Bool, base: String, ext: String)] = [
            ("photo.jpg", false, "photo", "jpg"),
            ("photo.JPG", false, "photo", "JPG"),
            ("archive.tar.gz", false, "archive.tar", "gz"),
            ("README", false, "README", ""),
            (".gitignore", false, ".gitignore", ""),
            (".hidden.txt", false, ".hidden", "txt"),
            ("name.", false, "name.", ""),
            ("my.folder", true, "my.folder", ""),
            ("dir.tar.gz", true, "dir.tar.gz", ""),
        ]
        for c in cases {
            let split = Planner.split(displayName: c.name, isDir: c.isDir)
            XCTAssertEqual(split.base, c.base, "base of \(c.name)")
            XCTAssertEqual(split.ext, c.ext, "ext of \(c.name)")
        }
    }

    // MARK: - Token substitution

    func testNameTokenAloneIsIdentity() {
        let p = plan(.pattern("{name}", counterStart: 1), [file("photo.jpg"), folder("docs"), file("README")])
        XCTAssertEqual(targets(p), ["photo.jpg", "docs", "README"])
        XCTAssertEqual(p.changedCount, 0)
        XCTAssertTrue(p.conflicts.isEmpty)
        XCTAssertFalse(p.canApply, "nothing to rename must not be applicable")
    }

    func testNameTokenWithSuffixReappendsExtension() {
        let p = plan(.pattern("{name}_copy", counterStart: 1), [file("photo.jpg")])
        XCTAssertEqual(targets(p), ["photo_copy.jpg"])
    }

    func testCounterAndNameTokensCombine() {
        let p = plan(.pattern("{name}_{n}", counterStart: 1), [file("a.jpg"), file("b.jpg")])
        XCTAssertEqual(targets(p), ["a_1.jpg", "b_2.jpg"])
    }

    func testTokensMayRepeatAndUnknownBracesStayVerbatim() {
        let p = plan(.pattern("{n}-{n}-{foo}{name}", counterStart: 1), [file("a.txt")])
        XCTAssertEqual(targets(p), ["1-1-{foo}a.txt"])
    }

    func testPatternWithoutTokensIsLiteralPlusExtension() {
        let p = plan(.pattern("constant", counterStart: 1), [file("a.txt")])
        XCTAssertEqual(targets(p), ["constant.txt"])
    }

    func testCounterFollowsSelectionOrder() {
        let items = [file("zeta.txt"), file("alpha.txt"), file("mid.txt")]
        let p = plan(.pattern("{n}", counterStart: 1), items)
        XCTAssertEqual(p.entries.map(\.item), items, "entries keep the input order")
        XCTAssertEqual(targets(p), ["1.txt", "2.txt", "3.txt"])
    }

    // MARK: - Counter padding (width of the largest number in the batch)

    func testCounterWidthSingleItemStartZero() {
        XCTAssertEqual(targets(plan(.pattern("{n}", counterStart: 0), [file("a.txt")])), ["0.txt"])
    }

    func testCounterWidthSingleItemStartOne() {
        XCTAssertEqual(targets(plan(.pattern("{n}", counterStart: 1), [file("a.txt")])), ["1.txt"])
    }

    func testCounterWidthSingleItemStart999() {
        XCTAssertEqual(targets(plan(.pattern("{n}", counterStart: 999), [file("a.txt")])), ["999.txt"])
    }

    func testCounterWidthNineItemsStartOneIsUnpadded() {
        let p = plan(.pattern("{n}", counterStart: 1), numbered(9))
        XCTAssertEqual(targets(p), (1...9).map { "\($0).txt" })
    }

    func testCounterWidthTenItemsStartOnePadsToTwo() {
        let p = plan(.pattern("{n}", counterStart: 1), numbered(10))
        XCTAssertEqual(targets(p).first, "01.txt")
        XCTAssertEqual(targets(p)[8], "09.txt")
        XCTAssertEqual(targets(p).last, "10.txt")
        XCTAssertTrue(p.conflicts.isEmpty)
    }

    func testCounterWidthTenItemsStartZeroStaysSingleDigit() {
        let p = plan(.pattern("{n}", counterStart: 0), numbered(10))
        XCTAssertEqual(targets(p), (0...9).map { "\($0).txt" })
    }

    func testCounterWidthHundredItemsStartOnePadsToThree() {
        let p = plan(.pattern("{n}", counterStart: 1), numbered(100))
        XCTAssertEqual(targets(p).first, "001.txt")
        XCTAssertEqual(targets(p)[9], "010.txt")
        XCTAssertEqual(targets(p)[98], "099.txt")
        XCTAssertEqual(targets(p).last, "100.txt")
        XCTAssertEqual(Set(targets(p)).count, 100, "every target unique")
        XCTAssertTrue(p.conflicts.isEmpty)
    }

    func testCounterWidthHundredItemsStartZeroPadsToTwo() {
        let p = plan(.pattern("{n}", counterStart: 0), numbered(100))
        XCTAssertEqual(targets(p).first, "00.txt")
        XCTAssertEqual(targets(p).last, "99.txt")
    }

    func testCounterWidthTenItemsStart999PadsToFourAcrossTheThousandBoundary() {
        let p = plan(.pattern("{n}", counterStart: 999), numbered(10))
        XCTAssertEqual(targets(p).first, "0999.txt")
        XCTAssertEqual(targets(p)[1], "1000.txt")
        XCTAssertEqual(targets(p).last, "1008.txt")
    }

    func testCounterWidthCountsFoldersAndUnchangedItemsToo() {
        // Width comes from the whole selection, not just the files that change.
        var items = numbered(9)
        items.append(folder("dir"))
        let p = plan(.pattern("{n}", counterStart: 1), items)
        XCTAssertEqual(targets(p).first, "01.txt")
        XCTAssertEqual(targets(p).last, "10", "folders get the counter but no extension")
    }

    // MARK: - {ext}

    func testExtTokenPresentSuppressesAutomaticReappend() {
        let p = plan(.pattern("{ext}_{name}", counterStart: 1), [file("a.txt")])
        XCTAssertEqual(targets(p), ["txt_a"])
    }

    func testExtTokenInNaturalPositionRoundTrips() {
        let p = plan(.pattern("{name}.{ext}", counterStart: 1), [file("a.txt")])
        XCTAssertEqual(targets(p), ["a.txt"])
        XCTAssertEqual(p.changedCount, 0)
    }

    func testExtOmittedIsReappendedOnlyWhenThereIsOne() {
        let p = plan(.pattern("{name}_{n}", counterStart: 1), [file("a.txt"), file("README")])
        XCTAssertEqual(targets(p), ["a_1.txt", "README_2"], "no trailing dot for extensionless files")
    }

    func testExtTokenOnExtensionlessFileSubstitutesEmptyString() {
        // Documents current behaviour: the literal dot in the pattern survives.
        let p = plan(.pattern("{name}.{ext}", counterStart: 1), [file("README")])
        XCTAssertEqual(targets(p), ["README."])
    }

    func testMultiDotNamesSplitAtTheLastDot() {
        let p = plan(.pattern("{name}-v2", counterStart: 1), [file("archive.tar.gz"), file("a.b.c.d")])
        XCTAssertEqual(targets(p), ["archive.tar-v2.gz", "a.b.c-v2.d"])
    }

    func testDotfilesHaveNoExtension() {
        let p = plan(.pattern("{name}.bak", counterStart: 1), [file(".gitignore"), file(".hidden.txt"), file(".a")])
        XCTAssertEqual(targets(p), [".gitignore.bak", ".hidden.bak.txt", ".a.bak"])
    }

    func testTrailingDotNameHasNoExtension() {
        let p = plan(.pattern("{name}_x", counterStart: 1), [file("name.")])
        XCTAssertEqual(targets(p), ["name._x"])
    }

    func testFoldersKeepTheirFullNameInPatternMode() {
        let p = plan(.pattern("{name}_old", counterStart: 1), [folder("my.folder"), folder("backup.tar.gz")])
        XCTAssertEqual(targets(p), ["my.folder_old", "backup.tar.gz_old"])
    }

    func testFoldersGetNoExtensionEvenWhenExtTokenIsUsed() {
        let p = plan(.pattern("{name}{ext}", counterStart: 1), [folder("my.folder")])
        XCTAssertEqual(targets(p), ["my.folder"])
    }

    // MARK: - Find & replace

    func testReplaceTouchesTheBaseNameOnly() {
        let p = plan(.replace(find: "txt", with: "doc"), [file("report.txt")])
        XCTAssertEqual(targets(p), ["report.txt"], "the extension is never searched")
        XCTAssertEqual(p.changedCount, 0)
    }

    func testReplacePreservesExtension() {
        let p = plan(.replace(find: "rep", with: "Rep"), [file("report.txt"), file("prep.tar.gz")])
        XCTAssertEqual(targets(p), ["Report.txt", "pRep.tar.gz"])
    }

    func testReplaceReplacesEveryOccurrence() {
        let p = plan(.replace(find: "a", with: "b"), [file("a-a-a.txt")])
        XCTAssertEqual(targets(p), ["b-b-b.txt"])
    }

    func testReplaceEmptyFindChangesNothing() {
        let items = [file("a.txt"), folder("dir"), file("README")]
        let p = plan(.replace(find: "", with: "anything"), items)
        XCTAssertEqual(targets(p), items.map(\.displayName))
        XCTAssertEqual(p.changedCount, 0)
        XCTAssertTrue(p.applicable.isEmpty)
        XCTAssertFalse(p.canApply)
    }

    func testReplaceIsCaseSensitive() {
        let lower = plan(.replace(find: "img", with: "photo"), [file("IMG_1.jpg")])
        XCTAssertEqual(targets(lower), ["IMG_1.jpg"])
        XCTAssertEqual(lower.changedCount, 0)

        let upper = plan(.replace(find: "IMG", with: "photo"), [file("IMG_1.jpg")])
        XCTAssertEqual(targets(upper), ["photo_1.jpg"])
        XCTAssertEqual(upper.changedCount, 1)
    }

    func testReplaceOnFolderUsesTheWholeName() {
        let p = plan(.replace(find: ".backup", with: ""), [folder("v1.backup")])
        XCTAssertEqual(targets(p), ["v1"])
    }

    func testReplaceIgnoresCounterAndCanIntroduceDots() {
        let p = plan(.replace(find: "a", with: "b.c"), [file("a.txt")])
        XCTAssertEqual(targets(p), ["b.c.txt"])
    }

    func testReplaceRemovingTheWholeBaseLeavesOnlyTheExtension() {
        // Documents current behaviour: ".txt" is a (dot)file name, not empty.
        let p = plan(.replace(find: "foo", with: ""), [file("foo.txt")])
        XCTAssertEqual(targets(p), [".txt"])
        XCTAssertTrue(p.conflicts.isEmpty)
    }

    // MARK: - Conflicts

    func testDuplicateTargetsWithinTheBatchConflict() {
        let p = plan(.pattern("same", counterStart: 1), [file("a.txt"), file("b.txt")])
        XCTAssertEqual(targets(p), ["same.txt", "same.txt"])
        XCTAssertEqual(p.conflicts, ["same.txt"])
        XCTAssertEqual(p.changedCount, 2, "the count reports changes even while blocked")
        XCTAssertFalse(p.canApply)
    }

    func testCollisionWithAnUntouchedExistingNameConflicts() {
        let p = plan(.pattern("b", counterStart: 1), [file("a.txt")], existing: ["b.txt", "c.txt"])
        XCTAssertEqual(targets(p), ["b.txt"])
        XCTAssertEqual(p.conflicts, ["b.txt"])
        XCTAssertFalse(p.canApply)
    }

    func testTargetsOutsideTheListingDoNotConflict() {
        let p = plan(.pattern("{n}", counterStart: 1), [file("a.txt"), file("b.txt")], existing: ["c.txt"])
        XCTAssertEqual(targets(p), ["1.txt", "2.txt"])
        XCTAssertTrue(p.conflicts.isEmpty)
        XCTAssertTrue(p.canApply)
    }

    func testOwnCurrentNameIsNeverAConflict() {
        let p = plan(.pattern("{name}", counterStart: 1), [file("a.txt")], existing: ["a.txt"])
        XCTAssertTrue(p.conflicts.isEmpty)
        XCTAssertEqual(p.changedCount, 0)
    }

    func testEmptyTargetConflicts() {
        let p = plan(.pattern("", counterStart: 1), [folder("dir"), file("README")])
        XCTAssertEqual(targets(p), ["", ""])
        XCTAssertTrue(p.conflicts.contains(""))
        XCTAssertFalse(p.canApply)
    }

    func testReplaceEmptyingAnExtensionlessNameConflicts() {
        let p = plan(.replace(find: "README", with: ""), [file("README")])
        XCTAssertEqual(targets(p), [""])
        XCTAssertEqual(p.conflicts, [""])
    }

    func testConflictSetContainsOnlyTheBadTargets() {
        let p = plan(.pattern("same", counterStart: 1), [file("a.txt"), file("b.txt"), file("c.md")])
        XCTAssertEqual(p.conflicts, ["same.txt"])
        XCTAssertFalse(p.conflicts.contains("same.md"))
    }

    // MARK: - Shift / swap / chain hazard (target = another selected item's current name)

    func testSwapIsAConflict() {
        // "2.txt" → "1.txt" and "1.txt" → "2.txt": each target is the other's
        // current name. Sequential renames cannot do this without a temp name.
        let p = plan(.pattern("{n}", counterStart: 1), [file("2.txt"), file("1.txt")])
        XCTAssertEqual(targets(p), ["1.txt", "2.txt"])
        XCTAssertEqual(p.conflicts, ["1.txt", "2.txt"])
        XCTAssertFalse(p.canApply)
    }

    func testChainIsAConflict() {
        // Shifting numbers by one: 1→2 while 2 still exists (and 2→3, 3→4).
        let p = plan(.pattern("{n}", counterStart: 2), [file("1.jpg"), file("2.jpg"), file("3.jpg")])
        XCTAssertEqual(targets(p), ["2.jpg", "3.jpg", "4.jpg"])
        XCTAssertEqual(p.conflicts, ["2.jpg", "3.jpg"], "only the occupied targets are flagged")
        XCTAssertFalse(p.conflicts.contains("4.jpg"))
        XCTAssertFalse(p.canApply)
    }

    func testTargetEqualToAnotherSelectedItemThatIsItselfRenamedAwayStillConflicts() {
        // "b.txt" → "1.txt" would run while "1.txt" (→ "2.txt") is still there.
        let p = plan(.pattern("{n}", counterStart: 1), [file("b.txt"), file("1.txt")])
        XCTAssertEqual(targets(p), ["1.txt", "2.txt"])
        XCTAssertEqual(p.conflicts, ["1.txt"])
    }

    func testTargetEqualToAnUnchangedSelectedItemConflicts() {
        let p = plan(.replace(find: "a", with: "b"), [file("a.txt"), file("b.txt")])
        XCTAssertEqual(targets(p), ["b.txt", "b.txt"])
        XCTAssertEqual(p.conflicts, ["b.txt"])
        XCTAssertEqual(p.changedCount, 1)
        XCTAssertFalse(p.canApply)
    }

    func testHazardIsDetectedEvenWhenTheListingOmitsTheSelection() {
        // The planner unions the selection into the listing itself.
        let p = Planner.plan(mode: .pattern("{n}", counterStart: 2),
                             items: [file("1.jpg"), file("2.jpg")],
                             existingNames: [])
        XCTAssertEqual(p.conflicts, ["2.jpg"])
    }

    func testDisjointTargetsAreSafe() {
        let p = plan(.pattern("{name}_{n}", counterStart: 1), [file("1.jpg"), file("2.jpg"), file("3.jpg")])
        XCTAssertEqual(targets(p), ["1_1.jpg", "2_2.jpg", "3_3.jpg"])
        XCTAssertTrue(p.conflicts.isEmpty)
        XCTAssertTrue(p.canApply)
    }

    // MARK: - Apply set

    func testApplicableExcludesUnchangedItems() {
        let items = [file("a.txt"), file("b.txt"), folder("dir")]
        let p = plan(.replace(find: "a", with: "z"), items)
        XCTAssertEqual(targets(p), ["z.txt", "b.txt", "dir"])
        XCTAssertEqual(p.applicable, [Planner.Entry(item: items[0], newDisplayName: "z.txt")])
        XCTAssertEqual(p.changedCount, 1)
        XCTAssertTrue(p.canApply)
        XCTAssertEqual(p.entries.count, 3, "the preview still lists every item")
    }

    func testUnchangedEntriesAreFlaggedAsSuch() {
        let p = plan(.pattern("{name}", counterStart: 1), [file("a.txt")])
        XCTAssertFalse(p.entries[0].isChanged)
        let q = plan(.pattern("{name}2", counterStart: 1), [file("a.txt")])
        XCTAssertTrue(q.entries[0].isChanged)
    }

    func testCanApplyRequiresChangesAndNoConflicts() {
        XCTAssertFalse(plan(.pattern("{name}", counterStart: 1), [file("a.txt")]).canApply)
        XCTAssertFalse(plan(.pattern("x", counterStart: 1), [file("a.txt"), file("b.txt")]).canApply)
        XCTAssertTrue(plan(.pattern("x{n}", counterStart: 1), [file("a.txt"), file("b.txt")]).canApply)
    }

    func testEmptySelectionPlansToNothing() {
        let p = plan(.pattern("{n}", counterStart: 1), [])
        XCTAssertTrue(p.entries.isEmpty)
        XCTAssertTrue(p.conflicts.isEmpty)
        XCTAssertFalse(p.canApply)
    }

    // MARK: - Idempotence

    func testPlanningTwiceGivesTheSamePlan() {
        let items = [file("IMG_0001.jpg"), file("IMG_0002.jpg"), folder("Raw"), file("notes.txt")]
        let existing: Set<String> = ["untouched.jpg"]
        for mode in [Planner.Mode.pattern("{name}_{n}", counterStart: 7),
                     .replace(find: "IMG_", with: "Holiday ")] {
            let first = Planner.plan(mode: mode, items: items, existingNames: existing)
            let second = Planner.plan(mode: mode, items: items, existingNames: existing)
            XCTAssertEqual(first, second)
            XCTAssertEqual(first.applicable, second.applicable)
        }
    }

    // MARK: - Paths

    func testNewPathReplacesLastComponentOfNestedPath() {
        XCTAssertEqual(Planner.newPath(replacingLastComponentOf: "folder/sub/file.txt", with: "new.txt"),
                       "folder/sub/new.txt")
    }

    func testNewPathAtRootIsJustTheName() {
        XCTAssertEqual(Planner.newPath(replacingLastComponentOf: "file.txt", with: "new.txt"), "new.txt")
    }

    func testNewPathForDirectory() {
        XCTAssertEqual(Planner.newPath(replacingLastComponentOf: "folder/sub", with: "renamed"), "folder/renamed")
    }

    func testNewPathKeepsSpacesAndUnicode() {
        XCTAssertEqual(Planner.newPath(replacingLastComponentOf: "my folder/ünïcode/file name.txt",
                                       with: "näme 2.txt"),
                       "my folder/ünïcode/näme 2.txt")
    }

    func testNewPathNormalisesLeadingAndTrailingSlashesLikeSingleRename() {
        // Listing paths are relative; stray slashes are dropped by the split.
        XCTAssertEqual(Planner.newPath(replacingLastComponentOf: "/folder/file.txt", with: "new.txt"),
                       "folder/new.txt")
        XCTAssertEqual(Planner.newPath(replacingLastComponentOf: "folder/sub/", with: "new"), "folder/new")
    }

    // MARK: - Remote name (base64 mode)

    func testRemoteNamePassesThroughWhenDecodingIsOff() {
        let name = Planner.remoteName(forNewDisplayName: "world.txt",
                                      originalRawName: "aGVsbG8=.txt",
                                      isDir: false,
                                      decodeBase64Names: false)
        XCTAssertEqual(name, "world.txt")
    }

    func testRemoteNameReencodesWhenOriginalWasBase64() {
        // "aGVsbG8=" is "hello"; "d29ybGQ=" is "world".
        let name = Planner.remoteName(forNewDisplayName: "world.txt",
                                      originalRawName: "aGVsbG8=.txt",
                                      isDir: false,
                                      decodeBase64Names: true)
        XCTAssertEqual(name, "d29ybGQ=.txt")
    }

    func testRemoteNameLeavesPlainOriginalsAlone() {
        let name = Planner.remoteName(forNewDisplayName: "world.txt",
                                      originalRawName: "hello.txt",
                                      isDir: false,
                                      decodeBase64Names: true)
        XCTAssertEqual(name, "world.txt", "never encode a file that was not encoded")
    }

    func testRemoteNameEncodesWholeFolderName() {
        let name = Planner.remoteName(forNewDisplayName: "my.dir",
                                      originalRawName: "aGVsbG8=",
                                      isDir: true,
                                      decodeBase64Names: true)
        XCTAssertEqual(name, "bXkuZGly")
    }

    func testRemoteNameRoundTripsToTheOriginalRawName() {
        // An unchanged decoded name maps back to the exact raw name, which is
        // what lets performBulkRename skip the no-op rename.
        let name = Planner.remoteName(forNewDisplayName: "hello.txt",
                                      originalRawName: "aGVsbG8=.txt",
                                      isDir: false,
                                      decodeBase64Names: true)
        XCTAssertEqual(name, "aGVsbG8=.txt")
    }

    func testBase64HelperUnderneathAgreesWithThePlanner() {
        XCTAssertEqual(
            Base64FileNameHelper.remoteNameForRename(newDisplayName: "world.txt",
                                                     originalRawName: "aGVsbG8=.txt",
                                                     isDir: false),
            "d29ybGQ=.txt")
    }

    // MARK: - End to end: plan → remote names → paths

    func testAppliedEntriesMapToRemoteNamesAndPaths() {
        let items = [file("hello.txt", path: "docs/hello.txt"), file("keep.txt", path: "docs/keep.txt")]
        let p = plan(.replace(find: "hello", with: "world"), items)
        XCTAssertEqual(p.applicable.count, 1)
        let entry = p.applicable[0]
        let remote = Planner.remoteName(forNewDisplayName: entry.newDisplayName,
                                        originalRawName: "aGVsbG8=.txt",
                                        isDir: entry.item.isDir,
                                        decodeBase64Names: true)
        XCTAssertEqual(Planner.newPath(replacingLastComponentOf: entry.item.path, with: remote),
                       "docs/d29ybGQ=.txt")
    }
}
