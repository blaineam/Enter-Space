//
//  SubscriptionRulesTests.swift
//  EnterSpaceTests
//
//  The paywall decision: who paid for the app before subscriptions (lifetime
//  access, never shown a paywall), which StoreKit entitlement unlocks it, and
//  the HMAC-signed Keychain cache that keeps grandfathered users unlocked when
//  AppTransaction is transiently unavailable. A regression here either locks
//  out paying users or unlocks everyone.
//

import CryptoKit
import XCTest
@testable import EnterSpace

final class SubscriptionRulesTests: XCTestCase {
    private let testKey = SymmetricKey(data: Data(repeating: 7, count: 32))
    private let otherKey = SymmetricKey(data: Data(repeating: 9, count: 32))

    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    func testGrandfatheringByMarketingVersion() {
        XCTAssertTrue(SubscriptionRules.isGrandfathered(originalAppVersion: "3.9.9"))
        XCTAssertTrue(SubscriptionRules.isGrandfathered(originalAppVersion: "1.0"))
        XCTAssertFalse(SubscriptionRules.isGrandfathered(originalAppVersion: "4.0.0"))
        XCTAssertFalse(SubscriptionRules.isGrandfathered(originalAppVersion: "7.0.12"))
        // Numeric, not lexicographic: "10.0" is after "4.0.0".
        XCTAssertFalse(SubscriptionRules.isGrandfathered(originalAppVersion: "10.0"))
    }

    /// KNOWN BUG (reported, not fixed — it changes who gets lifetime access):
    /// `String.compare(_:options: .numeric)` orders "4.0" BEFORE "4.0.0", so a
    /// purchase recorded with the two-component marketing version "4.0" (the
    /// release that introduced subscriptions) is treated as grandfathered.
    func testIntroVersionWithoutPatchComponentIsNotGrandfathered() {
        XCTExpectFailure("\"4.0\" compares before \"4.0.0\" with .numeric; see SubscriptionRules.isGrandfathered")
        XCTAssertFalse(SubscriptionRules.isGrandfathered(originalAppVersion: "4.0"),
                       "4.0 is the intro version, not before it")
    }

    func testGrandfatheringByBuildNumber() {
        // iOS AppTransaction reports CFBundleVersion (a bare build number).
        XCTAssertTrue(SubscriptionRules.isGrandfathered(originalAppVersion: "524"))
        XCTAssertTrue(SubscriptionRules.isGrandfathered(originalAppVersion: "99"),
                       "numeric compare: 99 < 525 even though '9' > '5'")
        XCTAssertFalse(SubscriptionRules.isGrandfathered(originalAppVersion: "525"))
        XCTAssertFalse(SubscriptionRules.isGrandfathered(originalAppVersion: "1150"))
    }

    func testEntitlementDecision() {
        let monthly = SubscriptionProduct.monthly.rawValue
        let yearly = SubscriptionProduct.yearly.rawValue
        let lifetime = SubscriptionProduct.lifetime.rawValue

        XCTAssertTrue(SubscriptionRules.grantsAccess(productID: monthly, expirationDate: now.addingTimeInterval(60), now: now))
        XCTAssertTrue(SubscriptionRules.grantsAccess(productID: yearly, expirationDate: now.addingTimeInterval(86_400 * 300), now: now))
        XCTAssertFalse(SubscriptionRules.grantsAccess(productID: monthly, expirationDate: now, now: now),
                       "expiring exactly now is expired")
        XCTAssertFalse(SubscriptionRules.grantsAccess(productID: yearly, expirationDate: now.addingTimeInterval(-1), now: now))
        XCTAssertTrue(SubscriptionRules.grantsAccess(productID: lifetime, expirationDate: nil, now: now),
                      "non-consumable lifetime has no expiration")
        XCTAssertFalse(SubscriptionRules.grantsAccess(productID: "com.other.app.pro", expirationDate: nil, now: now),
                       "someone else's product must never unlock")
        XCTAssertFalse(SubscriptionRules.grantsAccess(productID: "com.blainemiller.ReSpace.monthly.old", expirationDate: nil, now: now))
    }

    func testProductIdentifiersAreStable() {
        // These must match App Store Connect and EnterSpaceSubscriptions.storekit.
        XCTAssertEqual(SubscriptionRules.subscriptionProductIDs, [
            "com.blainemiller.ReSpace.monthly",
            "com.blainemiller.ReSpace.yearly",
            "com.blainemiller.ReSpace.lifetime",
        ])
    }

    func testStoreKitConfigurationDeclaresEveryProduct() throws {
        // The local StoreKit configuration used for testing purchases must
        // offer every product the app asks StoreKit for.
        //
        // Read the copy the EnterSpace target bundles (the file sits in its
        // synchronized group), NOT the source tree via #filePath: the test host
        // is the sandboxed app, and a source tree under iCloud Documents is
        // TCC-protected / possibly dataless, so that read stalled for minutes
        // and then failed in the Soren gate on both macOS and iOS.
        let url = try XCTUnwrap(
            Bundle.main.url(forResource: "EnterSpaceSubscriptions", withExtension: "storekit"),
            "EnterSpaceSubscriptions.storekit is not in the test host's bundle")
        let text = try String(contentsOf: url, encoding: .utf8)
        for id in SubscriptionRules.subscriptionProductIDs {
            XCTAssertTrue(text.contains("\"\(id)\""), "\(id) missing from the .storekit file")
        }
    }

    func testSignedCacheRoundTripAndTamperDetection() {
        let payload = SubscriptionRules.signedCachePayload(version: "3.2.1", key: testKey)
        XCTAssertTrue(payload.hasPrefix("3.2.1:"))
        XCTAssertEqual(payload.count, "3.2.1:".count + 64, "hex SHA-256 HMAC")
        XCTAssertEqual(SubscriptionRules.verifiedCachedVersion(payload, key: testKey), "3.2.1")

        // Upgrading the version in place (to forge grandfathering) breaks the HMAC.
        let forged = payload.replacingOccurrences(of: "3.2.1:", with: "1.0.0:")
        XCTAssertNil(SubscriptionRules.verifiedCachedVersion(forged, key: testKey))
        XCTAssertNil(SubscriptionRules.verifiedCachedVersion("3.2.1:deadbeef", key: testKey))
        XCTAssertNil(SubscriptionRules.verifiedCachedVersion("no-separator", key: testKey))
        XCTAssertNil(SubscriptionRules.verifiedCachedVersion("", key: testKey))
        // A payload signed on another install (another key) is refused.
        XCTAssertNil(SubscriptionRules.verifiedCachedVersion(payload, key: otherKey))
    }

    func testStatusUnlocking() {
        XCTAssertTrue(SubscriptionStatus.subscribed.isUnlocked)
        XCTAssertTrue(SubscriptionStatus.grandfathered.isUnlocked)
        XCTAssertFalse(SubscriptionStatus.notSubscribed.isUnlocked)
        XCTAssertFalse(SubscriptionStatus.loading.isUnlocked, "never unlocked before StoreKit answers")
    }
}
