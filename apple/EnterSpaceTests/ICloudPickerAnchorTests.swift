//
//  ICloudPickerAnchorTests.swift
//  EnterSpaceTests
//
//  The folder-picker anchor for an iCloud backup, and the one property that
//  makes the whole "one grant, one job" design work at all.
//
//  Every iCloud setup entry point anchors NSOpenPanel at
//  `ICloudDriveBackupTemplate.conventionalMobileDocumentsPath` so the user can
//  press the button immediately and still be granting
//  `~/Library/Mobile Documents` — the ubiquity-container parent that covers
//  iCloud Drive AND every app's iCloud documents from a single bookmark.
//
//  That property used to be built from
//  `FileManager.default.homeDirectoryForCurrentUser`, which inside the App
//  Sandbox is the CONTAINER (`~/Library/Containers/<bundleId>/Data`), not
//  `/Users/<user>`. The anchor therefore resolved to
//  `…/Containers/com.blainemiller.ReSpace/Data/Library/Mobile Documents`, a
//  path that does not exist. NSOpenPanel silently ignores a directoryURL it
//  can't resolve, so the panel opened wherever it was last and the sidebar's
//  "iCloud Drive" — which is the NARROW `com~apple~CloudDocs` — was one click
//  away. The narrow selection then seeded a legacy "(App Data)" companion, and
//  a setup that was supposed to produce ONE sync produced two.
//
//  The bug is invisible at every level except this one: the code reads
//  correctly, the panel shows a plausible folder, and the resulting pair looks
//  like the legacy shape it was designed to replace. So the test is about the
//  path, not the picker.
//

import XCTest
@testable import EnterSpace

final class ICloudPickerAnchorTests: XCTestCase {

    #if os(macOS)

    /// The regression itself: the anchor must never point inside the sandbox
    /// container, where `Mobile Documents` cannot exist.
    func testAnchorIsNotInsideTheSandboxContainer() {
        guard let anchor = ICloudDriveBackupTemplate.conventionalMobileDocumentsPath else {
            return XCTFail("macOS must always be able to compute the anchor")
        }
        XCTAssertFalse(
            anchor.path.contains("/Library/Containers/"),
            """
            Anchor resolved to \(anchor.path) — a sandbox container path. \
            NSOpenPanel ignores an unresolvable directoryURL, so the picker \
            lands on the sidebar's "iCloud Drive" and every new setup produces \
            a narrow job plus an "(App Data)" companion.
            """
        )
    }

    /// It must be the real user home from directory services — the same source
    /// `BackupHealth.realUserHomeDirectory()` uses, and for the same reason.
    func testAnchorIsRootedAtTheRealUserHome() {
        guard let anchor = ICloudDriveBackupTemplate.conventionalMobileDocumentsPath,
              let realHome = BackupHealth.realUserHomeDirectory() else {
            return XCTFail("macOS must always be able to compute both")
        }
        XCTAssertEqual(anchor.path, "\(realHome)/Library/Mobile Documents")
    }

    /// The anchor is the PARENT, not the Finder-visible folder inside it.
    /// Anchoring on `com~apple~CloudDocs` would make the default selection the
    /// narrow one, which is the same two-row outcome by a different route.
    func testAnchorIsTheContainerParentNotCloudDocs() {
        guard let anchor = ICloudDriveBackupTemplate.conventionalMobileDocumentsPath else {
            return XCTFail("macOS must always be able to compute the anchor")
        }
        XCTAssertTrue(ICloudDriveBackupTemplate.isMobileDocumentsRooted(anchor.path))
        XCTAssertFalse(ICloudDriveBackupTemplate.isCloudDocsRooted(anchor.path))
    }

    /// The narrow-folder helper had the identical defect and documented it in
    /// its own comment while walking into it. It is the fallback for older
    /// entry points, so it has to resolve too.
    func testNarrowHelperAlsoEscapesTheContainer() {
        guard let narrow = ICloudDriveBackupTemplate.conventionalMacOSPath,
              let realHome = BackupHealth.realUserHomeDirectory() else {
            return XCTFail("macOS must always be able to compute both")
        }
        XCTAssertEqual(narrow.path, "\(realHome)/Library/Mobile Documents/com~apple~CloudDocs")
        XCTAssertTrue(ICloudDriveBackupTemplate.isCloudDocsRooted(narrow.path))
    }

    /// A sync built from the anchor is UNIFIED — one job, no companion. This is
    /// the property the whole fix exists to restore, stated end to end:
    /// what the picker hands back must be what `makeAll` refuses to split.
    func testASyncBuiltFromTheAnchorNeedsNoCompanion() {
        guard let anchor = ICloudDriveBackupTemplate.conventionalMobileDocumentsPath else {
            return XCTFail("macOS must always be able to compute the anchor")
        }
        let jobs = ICloudDriveBackupTemplate.makeAll(
            sourceICloudURL: anchor,
            sourceBookmarkData: Data([0x01]),
            destinationRemote: "FORTRESS",
            destinationPath: "FORTRESS/Backup/iCloud"
        )
        XCTAssertEqual(jobs.count, 1, "The parent grant is the whole backup — nothing to pair it with")
        XCTAssertFalse(ICloudDriveBackupTemplate.excludesCloudDocs(jobs[0].filters))
    }

    #endif
}
