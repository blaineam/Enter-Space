//
//  RcloneConfPasswordTierTests.swift
//  EnterSpaceTests
//
//  Which config password a device uses. It syncs between devices through
//  iCloud Keychain; clearing it must stick everywhere, which it didn't while
//  each device's own copy (and older keychain locations) kept answering.
//

import XCTest
@testable import EnterSpace

@MainActor
final class RcloneConfPasswordTierTests: XCTestCase {

    private var previousStore: KeychainManager.TestKeychainStore?
    private var store: KeychainManager.TestKeychainStore!
    private let key = KeychainManager.rcloneConfPasswordKey

    override func setUp() {
        super.setUp()
        previousStore = KeychainManager.testStore
        store = KeychainManager.TestKeychainStore()
        KeychainManager.testStore = store
    }

    override func tearDown() {
        KeychainManager.testStore = previousStore
        super.tearDown()
    }

    func testASyncedPasswordIsUsed() {
        KeychainManager.shared.setString("from-iphone", forKey: key)
        XCTAssertEqual(RcloneConfPasswordManager.password, "from-iphone")
        XCTAssertTrue(RcloneConfPasswordManager.isSet)
    }

    func testTheDeviceCopyAnswersWhileICloudHasNoneYet() {
        KeychainManager.shared.setStringDeviceLocal("set-here", forKey: key)
        XCTAssertEqual(RcloneConfPasswordManager.password, "set-here")
    }

    func testClearedOnAnotherDeviceBeatsThisDevicesCopy() {
        // This device still holds its own copy of the old password; another
        // device cleared it, and the marker synced here.
        KeychainManager.shared.setStringDeviceLocal("old", forKey: key)
        KeychainManager.shared.setString(RcloneConfPasswordManager.clearedMarker, forKey: key)
        XCTAssertNil(RcloneConfPasswordManager.password)
        XCTAssertFalse(RcloneConfPasswordManager.isSet)
    }

    func testANewPasswordReplacesTheMarker() {
        KeychainManager.shared.setString(RcloneConfPasswordManager.clearedMarker, forKey: key)
        KeychainManager.shared.setString("new", forKey: key)
        XCTAssertEqual(RcloneConfPasswordManager.password, "new")
    }

    func testNoPasswordAnywhere() {
        XCTAssertNil(RcloneConfPasswordManager.password)
    }

    func testDeleteEverywhereLeavesNoCopy() {
        KeychainManager.shared.setString("synced", forKey: key)
        KeychainManager.shared.setStringDeviceLocal("local", forKey: key)
        KeychainManager.shared.deleteEverywhere(forKey: key)
        XCTAssertNil(store.string(key, .shared))
        XCTAssertNil(store.string(key, .deviceLocal))
        XCTAssertNil(RcloneConfPasswordManager.password)
    }

    func testSlowRemoteRetryBacksOffToThirtySeconds() {
        XCTAssertEqual((0..<7).map(RcloneManager.slowRemoteRetryDelay(attempt:)), [2, 4, 8, 16, 30, 30, 30])
    }
}
