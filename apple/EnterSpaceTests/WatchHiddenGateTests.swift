//
//  WatchHiddenGateTests.swift
//  EnterSpaceTests
//
//  Pure tests for the watch hidden-content gating (PRIORITY 2):
//    - hidden items are EXCLUDED by default,
//    - a reveal includes them for the session,
//    - a LOCK (and conceal) re-excludes them,
//  plus the WatchRevealState reveal → lock → conceal transitions.
//
//  Logic lives in WatchSyncKit (compiled into the EnterSpace app target) and
//  is reached here via @testable import. The reveal affordance is UI (the
//  Storage-toolbar lock button) and is screenshot-verified separately.
//

import XCTest
@testable import EnterSpace

final class WatchHiddenGateTests: XCTestCase {

    private func entry(_ id: String, hidden: Bool) -> WatchManifestEntry {
        WatchManifestEntry(
            id: id, remote: "r", path: "F/\(id).heic", name: "\(id).heic",
            folder: "F", kind: .photo, version: "1", hidden: hidden)
    }

    private lazy var mixed: [WatchManifestEntry] = [
        entry("a", hidden: false),
        entry("b", hidden: true),
        entry("c", hidden: false),
        entry("d", hidden: true),
    ]

    // MARK: visibleEntries

    func testHiddenExcludedByDefault() {
        let visible = WatchHiddenGate.visibleEntries(mixed, revealed: false)
        XCTAssertEqual(visible.map(\.id), ["a", "c"])
        XCTAssertFalse(visible.contains { $0.hidden })
    }

    func testRevealIncludesHidden() {
        let visible = WatchHiddenGate.visibleEntries(mixed, revealed: true)
        XCTAssertEqual(visible.map(\.id), ["a", "b", "c", "d"])
    }

    func testNoHiddenItems_revealMakesNoDifference() {
        let plain = [entry("a", hidden: false), entry("c", hidden: false)]
        XCTAssertEqual(
            WatchHiddenGate.visibleEntries(plain, revealed: false).map(\.id),
            WatchHiddenGate.visibleEntries(plain, revealed: true).map(\.id))
    }

    func testHasHiddenEntries() {
        XCTAssertTrue(WatchHiddenGate.hasHiddenEntries(mixed))
        XCTAssertFalse(WatchHiddenGate.hasHiddenEntries([entry("a", hidden: false)]))
        XCTAssertFalse(WatchHiddenGate.hasHiddenEntries([]))
    }

    // MARK: RevealState transitions

    func testRevealStateStartsConcealed() {
        XCTAssertFalse(WatchRevealState().isRevealed)
    }

    func testRevealThenLockReConceals() {
        var state = WatchRevealState()
        state.reveal()
        XCTAssertTrue(state.isRevealed)
        state.lock()
        XCTAssertFalse(state.isRevealed, "Lock must re-conceal on demand")
    }

    func testRevealThenConcealReConceals() {
        var state = WatchRevealState()
        state.reveal()
        state.conceal()
        XCTAssertFalse(state.isRevealed, "Backgrounding must re-conceal")
    }

    func testGateReflectsRevealStateAcrossLifecycle() {
        var state = WatchRevealState()
        // Default: hidden excluded.
        XCTAssertEqual(WatchHiddenGate.visibleEntries(mixed, revealed: state.isRevealed).count, 2)
        // Reveal: all shown.
        state.reveal()
        XCTAssertEqual(WatchHiddenGate.visibleEntries(mixed, revealed: state.isRevealed).count, 4)
        // Lock: hidden excluded again.
        state.lock()
        XCTAssertEqual(WatchHiddenGate.visibleEntries(mixed, revealed: state.isRevealed).count, 2)
    }

    // MARK: Hidden ABSENT until BOTH set AND unlocked (PRIORITY 3)

    func testHiddenAbsentBeforePasscodeSetAndWhileLocked() {
        // No passcode set, locked → hidden absent (the default).
        XCTAssertFalse(WatchHiddenGate.visibleEntries(mixed, revealed: false).contains { $0.hidden })
        // Passcode set but still locked → hidden STILL absent.
        XCTAssertFalse(WatchHiddenGate.visibleEntries(mixed, revealed: false).contains { $0.hidden })
        // Only a reveal (set + unlocked) surfaces them.
        XCTAssertTrue(WatchHiddenGate.visibleEntries(mixed, revealed: true).contains { $0.hidden })
    }

    // MARK: Privacy-menu visibility (PRIORITY 3)

    func testPrivacyMenuShownWhenNoPasscodeSet() {
        XCTAssertTrue(WatchHiddenGate.showPrivacyMenu(passcodeConfigured: false, revealed: false))
        XCTAssertTrue(WatchHiddenGate.showPrivacyMenu(passcodeConfigured: false, revealed: true))
    }

    func testPrivacyMenuHiddenWhenConfiguredAndLocked() {
        XCTAssertFalse(WatchHiddenGate.showPrivacyMenu(passcodeConfigured: true, revealed: false),
                       "A configured, locked watch must hide the passcode UI entirely")
    }

    func testPrivacyMenuShownWhenConfiguredAndUnlocked() {
        XCTAssertTrue(WatchHiddenGate.showPrivacyMenu(passcodeConfigured: true, revealed: true))
    }

    // MARK: Unlock-affordance visibility (PRIORITY 3)

    func testUnlockAffordanceOnlyWhenHiddenSetAndLocked() {
        // The one case it shows: hidden content + passcode set + locked.
        XCTAssertTrue(WatchHiddenGate.showUnlockAffordance(
            hasHidden: true, passcodeConfigured: true, revealed: false))
        // Hidden but no passcode yet → handled by the Privacy "set one" path.
        XCTAssertFalse(WatchHiddenGate.showUnlockAffordance(
            hasHidden: true, passcodeConfigured: false, revealed: false))
        // Already unlocked → nothing to unlock.
        XCTAssertFalse(WatchHiddenGate.showUnlockAffordance(
            hasHidden: true, passcodeConfigured: true, revealed: true))
        // No hidden content → never.
        XCTAssertFalse(WatchHiddenGate.showUnlockAffordance(
            hasHidden: false, passcodeConfigured: true, revealed: false))
    }
}
