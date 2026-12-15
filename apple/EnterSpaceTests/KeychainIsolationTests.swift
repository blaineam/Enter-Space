//
//  KeychainIsolationTests.swift
//  EnterSpaceTests
//
//  Guards the QA invariant: a unit-test host (the Debug build of the production
//  app) must NEVER reach the owner's real keychain items. A real SecItem call
//  with a Debug signature pops "Enter Space wants to use your confidential
//  information stored in 'com.blainemiller.ReSpace' in your keychain" on the
//  owner's desktop. Every SecItem call goes through ESKeychain, which serves
//  from memory under XCTest; these tests fail if any call reaches the real
//  Security framework.
//

import XCTest
@testable import EnterSpace

@MainActor
final class KeychainIsolationTests: XCTestCase {

    override func setUp() {
        super.setUp()
        ESKeychain.resetInMemoryStore()
    }

    func testTestProcessUsesInMemoryStore() {
        XCTAssertTrue(ESKeychain.isTestProcess)
        XCTAssertTrue(ESKeychain.usesInMemoryStore)
    }

    func testNoRealSecItemCallEverReachedSecurityFramework() {
        // Touch every wrapper surface that production code uses.
        let km = KeychainManager.shared
        let key = "isolation-probe-\(UUID().uuidString)"
        XCTAssertTrue(km.setString("v1", forKey: key))
        XCTAssertEqual(km.getString(forKey: key), "v1")
        XCTAssertTrue(km.setString("v2", forKey: key))          // update path
        XCTAssertEqual(km.getString(forKey: key), "v2")
        XCTAssertTrue(km.exists(forKey: key))
        XCTAssertTrue(km.delete(forKey: key))
        XCTAssertNil(km.getString(forKey: key))                 // would fall through to the legacy login keychain
        XCTAssertFalse(km.exists(forKey: key))
        km.migrateLegacyKeychainToDataProtection()              // enumerates the production services
        _ = GitCredentialStore.shared.storedHosts()

        XCTAssertEqual(ESKeychain.realCallCount, 0,
                       "A test reached the real keychain for services \(ESKeychain.realServicesTouched)")
        XCTAssertTrue(ESKeychain.realServicesTouched.isEmpty)
    }

    func testInMemoryStoreRoundTripsDeviceLocalAndSynchronizableFlavours() {
        let km = KeychainManager.shared
        let a = "iso-local-\(UUID().uuidString)"
        let b = "iso-sync-\(UUID().uuidString)"
        XCTAssertTrue(km.setStringDeviceLocal("local", forKey: a))
        XCTAssertEqual(km.getStringDeviceLocal(forKey: a), "local")
        XCTAssertTrue(km.setStringSynchronizable("sync", forKey: b))
        XCTAssertEqual(km.getStringSynchronizable(forKey: b), "sync")
        XCTAssertTrue(km.deleteSynchronizable(forKey: b))
        XCTAssertNil(km.getStringSynchronizable(forKey: b))
        XCTAssertEqual(ESKeychain.realCallCount, 0)
    }

    func testPassThroughIsUsedOutsideTests() {
        // Flipping the switch off must route to the real framework (counted),
        // using a query for a service no real item can have, then restore.
        ESKeychain.usesInMemoryStore = false
        defer { ESKeychain.usesInMemoryStore = true }
        let q: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: ESKeychain.probeService,
            kSecAttrAccount as String: "none",
            kSecMatchLimit as String: kSecMatchLimitOne,
            kSecUseDataProtectionKeychain as String: true
        ]
        let before = ESKeychain.probeCalls
        // The real framework answered. A signed host reports not-found; an unsigned
        // simulator test host (CODE_SIGNING_ALLOWED=NO, no keychain-access-groups
        // entitlement) reports errSecMissingEntitlement for the data-protection keychain.
        let status = ESKeychain.copyMatching(q as CFDictionary, nil)
        XCTAssertTrue(status == errSecItemNotFound || status == errSecMissingEntitlement,
                      "unexpected real-keychain status \(status)")
        XCTAssertEqual(ESKeychain.probeCalls, before + 1)
    }
}
