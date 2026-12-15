//
//  LiveUIVerificationTests.swift
//  EnterSpaceUITests
//
//  Regression guards for bugs that were once only code-traced (build 863/870):
//  the iCloud modal, the Apple Watch settings entry, context-menu/scroll
//  stability under background refresh, banner alignment and the gallery's
//  sensitive-content cover. They drive the real app UI through XCUITest.
//
//  They now run on the deterministic `-UITestMode` demo world (DEBUG only):
//  no iCloud KVS (so no "Sign in to Apple Account" modal), no restored
//  share/deep-link, seeded App Documents fixtures — instead of whatever state
//  the simulator happened to hold. No fixed sleeps: every wait is a
//  condition with a timeout.
//
//  Extra flags still used here (inert in production):
//    -uiTestPulseRefresh     re-post FileCopyOperationsCompleted every 2s so
//                            the background refresh fires during the test
//    -ESSensitiveDebugFlagAll flag every gallery item sensitive (bulk cover)
//

#if os(iOS)
import XCTest

final class LiveUIVerificationTests: ESUITestCase {

    // MARK: - STEP 0: no iCloud modal, app reaches UI

    func test0_LaunchReachesUIWithoutICloudModal() throws {
        launch()
        XCTAssertTrue(app.tabBars.firstMatch.waitForExistence(timeout: 20)
                      || app.buttons["storage.row.Home NAS"].waitForExistence(timeout: 10),
                      "App did not reach a usable UI surface (tab bar)")
        XCTAssertFalse(text("Sign in to Apple Account").exists,
                       "iCloud 'Sign in to Apple Account' modal must NOT appear in UI-test mode")
        XCTAssertTrue(app.buttons["header.settings"].isHittable, "something is covering the root UI")
    }

    // MARK: - Bug A: Apple Watch sync entry + progress

    func testA_WatchSyncEntryAndProgress() throws {
        launch()
        app.buttons["header.settings"].waitToAppear(20).tap()
        XCTAssertTrue(app.navigationBars["Settings"].waitForExistence(timeout: 20))

        // The Settings sheet is a long lazy List; the Apple Watch disclosure is
        // below the fold until scrolled near.
        let watch = app.buttons["settings.appleWatch.disclosure"].firstMatch
        reveal(watch)
        watch.tap()

        // The always-present "Published to Watch" row proves the tap navigated
        // INTO the area (Bug A: the entry used to be a no-op).
        let published = app.descendants(matching: .any)["watchSync.publishedRow"].firstMatch
        var n = 0
        while !published.exists && n < 6 { app.swipeUp(velocity: .slow); n += 1 }
        XCTAssertTrue(published.waitForExistence(timeout: 8),
                      "Tapping Apple Watch did not reveal the watch-sync settings content (Bug A: no-op entry)")

        // Sync Now must be tappable and give VISIBLE feedback — progress, or the
        // "No folders are marked Sync to Watch yet" diagnostic — never silence.
        let syncNow = app.buttons["watchSync.syncNowButton"].firstMatch
        reveal(syncNow)
        XCTAssertTrue(syncNow.isEnabled, "Sync Now must be tappable to give feedback (Bug A)")
        syncNow.tap()
        let status = app.staticTexts.containing(NSPredicate(format:
            "label CONTAINS[c] 'Syncing' OR label CONTAINS[c] 'Preparing' OR label CONTAINS[c] 'No folders are marked' OR label CONTAINS[c] 'No folders are synced'")).firstMatch
        XCTAssertTrue(status.waitForExistence(timeout: 20),
                      "Sync Now produced no visible progress/status/empty-state (Bug A: dead silence)")
    }

    // MARK: - Bug B: context menu + scroll survive the background refresh

    func testB_MenuAndScrollSurviveBackgroundRefresh() throws {
        launch(nil, ["-uiTestPulseRefresh"])
        openStorageTab()
        app.buttons["storage.row.appDocuments"].tap()
        XCTAssertTrue(app.searchFields["Search files"].waitForExistence(timeout: 30),
                      "Could not reach the App Documents file browser")

        // Seeded fixtures: 52 space-named files and folders.
        XCTAssertTrue(app.staticTexts.containing(NSPredicate(format: "label CONTAINS 'With Spaces'"))
            .firstMatch.waitForExistence(timeout: 20), "Seeded space-named rows not found in browser")
        for _ in 0..<3 { app.swipeUp(velocity: .slow) }

        // Anchor on a visible space-named row that is NOT at the top.
        let visible = app.staticTexts.matching(NSPredicate(format: "label CONTAINS 'With Spaces'"))
            .allElementsBoundByIndex.filter { $0.isHittable && $0.frame.minY > 200 }
        guard let anchor = visible.first else { return XCTFail("No visible space-named row to anchor on") }
        let anchorLabel = anchor.label
        let anchorYBefore = anchor.frame.minY

        anchor.press(forDuration: 1.2)
        let menuAction = app.buttons.containing(NSPredicate(format:
            "label CONTAINS[c] 'Rename' OR label CONTAINS[c] 'Copy' OR label CONTAINS[c] 'Delete'")).firstMatch
        XCTAssertTrue(menuAction.waitForExistence(timeout: 10), "Context menu did not open on long-press")

        // Let at least two pulse-driven refreshes (2s cadence) fire while the
        // menu is open: wait for a condition that never becomes true.
        let never = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"), object: menuAction)
        _ = XCTWaiter().wait(for: [never], timeout: 5)
        XCTAssertTrue(menuAction.exists, "Open context menu collapsed on background refresh (Bug B)")

        // Dismiss the menu; the anchor must still be on screen near where it was.
        dismissPopover()
        if menuAction.exists { app.tap() }
        XCTAssertTrue(menuAction.waitToDisappear(), "context menu did not close")
        let anchorAfter = app.staticTexts[anchorLabel].firstMatch
        XCTAssertTrue(anchorAfter.exists, "Anchor row '\(anchorLabel)' disappeared after refresh — scroll likely jumped (Bug B)")
        XCTAssertLessThanOrEqual(abs(anchorAfter.frame.minY - anchorYBefore), 140.0,
            "Anchor row moved \(abs(anchorAfter.frame.minY - anchorYBefore))pt after refresh — scroll reset (Bug B)")
    }

    // MARK: - Bug C: home banner width matches cards

    func testC_HomeBannerWidthMatchesCards() throws {
        launch()
        tab("Home")
        let scheduled = app.buttons["home.scheduledSyncs"]
        XCTAssertTrue(scheduled.waitForExistence(timeout: 20))
        // The demo syncs were never restore-tested, so a backup-health banner
        // is always present above the cards.
        XCTAssertTrue(button("No backup has been restore-tested yet").waitForExistence(timeout: 20),
                      "backup-health banner missing")
        // Compare the List rows (cards), not the inset content inside them.
        let bannerCard = app.cells.containing(NSPredicate(format: "label == 'No backup has been restore-tested yet'")).firstMatch
        let syncsCard = app.cells.containing(.button, identifier: "home.scheduledSyncs").firstMatch
        XCTAssertTrue(bannerCard.exists && syncsCard.exists)
        XCTAssertEqual(bannerCard.frame.minX, syncsCard.frame.minX, accuracy: 1,
            "Home banner card leading edge (\(bannerCard.frame.minX)) misaligned with card (\(syncsCard.frame.minX)) — Bug C")
        XCTAssertEqual(bannerCard.frame.width, syncsCard.frame.width, accuracy: 1,
            "Home banner card width (\(bannerCard.frame.width)) differs from card (\(syncsCard.frame.width)) — Bug C")
    }

    // MARK: - Bug: gallery sensitive-content cover must be dismissable (build 870)

    /// Regression guard for es.guards.gallery-cover-dismiss: the bulk
    /// "Sensitive Content" cover must carry a Done that LEAVES the gallery
    /// without revealing anything.
    func testD_GallerySensitiveCoverIsDismissable() throws {
        launch("gallery", ["-ESSensitiveDebugFlagAll"])
        let coverHeading = text("Sensitive Content")
        XCTAssertTrue(coverHeading.waitForExistence(timeout: 25),
                      "Full-screen sensitive-content cover never appeared over the gallery")
        let done = app.buttons["sensitiveCoverDoneButton"].firstMatch
        XCTAssertTrue(done.waitForExistence(timeout: 10),
                      "Sensitive-content cover has NO Done control — user is trapped (es.guards.gallery-cover-dismiss)")
        XCTAssertEqual(done.label, "Done")
        XCTAssertTrue(coverHeading.exists, "Cover should still be shielding before Done is tapped")
        XCTAssertTrue(done.isHittable, "Done control is not hittable over the cover")
        done.tap()
        XCTAssertTrue(coverHeading.waitToDisappear(), "Tapping Done did not dismiss the sensitive-content cover/gallery")
        XCTAssertTrue(app.navigationBars["Media Library"].waitForExistence(timeout: 20)
                      || app.tabBars.firstMatch.waitForExistence(timeout: 3),
                      "After dismiss the app did not return to a usable surface")
    }
}
#endif
