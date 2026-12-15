//
//  FSKitConsentStateTests.swift
//  EnterSpaceTests
//
//  The FSKit consent gate's classification surface: which states send the
//  user to System Settings and which let a mount proceed, plus the
//  onboarding window's parked remote. The detection path itself
//  (`refresh`, the stamp comparison) reads and writes the app's real
//  UserDefaults and asks the live FSKit daemon, so it is not driven from here.
//

import XCTest
@testable import EnterSpace

final class FSKitConsentStateTests: XCTestCase {

    func testOnboardingWindowIdentityAndNotificationNameAreStable() {
        XCTAssertEqual(FSKitOnboardingWindow.id, "fskit-onboarding-window")
        XCTAssertEqual(Notification.Name.fskitConsentNeeded.rawValue, "es.fskit.consentNeeded")
    }

    #if os(macOS)

    func testOnlyStatesTheUserCanFixNeedAction() {
        XCTAssertFalse(FSKitConsentState.ready.needsUserAction)
        XCTAssertFalse(FSKitConsentState.indeterminate("FSKit unavailable").needsUserAction,
                       "not knowing is not a reason to send the user to Settings")
        for state in [FSKitConsentState.notRegistered, .disabled, .resetByUpdate, .enabledButRefused] {
            XCTAssertTrue(state.needsUserAction, "\(state)")
        }
    }

    func testStatesAreDistinctAndIndeterminateCarriesItsReason() {
        XCTAssertNotEqual(FSKitConsentState.disabled, .resetByUpdate)
        XCTAssertNotEqual(FSKitConsentState.enabledButRefused, .ready)
        XCTAssertEqual(FSKitConsentState.indeterminate("a"), .indeterminate("a"))
        XCTAssertNotEqual(FSKitConsentState.indeterminate("a"), .indeterminate("b"))
    }

    @MainActor
    func testBeginOnboardingParksTheRemoteAndEmptyClearsIt() {
        let consent = FSKitConsent.shared
        consent.beginOnboarding(remote: "Vault")
        XCTAssertEqual(consent.onboardingRemote, "Vault")
        consent.beginOnboarding(remote: "Photos")
        XCTAssertEqual(consent.onboardingRemote, "Photos", "a second block re-titles the open window")
        consent.beginOnboarding(remote: "")
        XCTAssertNil(consent.onboardingRemote)
    }

    @MainActor
    func testTakingAnEmptyPendingLatchReturnsNil() {
        // Nothing latched in a fresh host (latching posts a real user notification, so it is not driven here).
        XCTAssertNil(FSKitConsent.shared.takePendingConsentRemote())
    }

    #endif
}
