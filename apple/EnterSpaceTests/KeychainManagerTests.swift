//
//  KeychainManagerTests.swift
//  EnterSpaceTests
//
//  KeychainManager and the stores built on it, against ESKeychain's in-memory
//  store (which every SecItem call is routed to under XCTest, so the owner's
//  real keychain is never reached), plus the DEBUG `TestKeychainStore` for the
//  "locked keychain" behaviours that decide whether a credential may be
//  regenerated.
//

import XCTest
@testable import EnterSpace

@MainActor
final class KeychainManagerTests: XCTestCase {

    private let km = KeychainManager.shared
    private var previousStore: KeychainManager.TestKeychainStore?

    override func setUp() {
        super.setUp()
        previousStore = KeychainManager.testStore
        KeychainManager.testStore = nil
        ESKeychain.resetInMemoryStore()
    }

    override func tearDown() {
        KeychainManager.testStore = previousStore
        ESKeychain.resetInMemoryStore()
        XCTAssertEqual(ESKeychain.realCallCount, 0)
        super.tearDown()
    }

    private func key(_ hint: String = "k") -> String { "kmtest-\(hint)-\(UUID().uuidString)" }

    // MARK: - Shared (app group) items

    func testStringAndDataRoundTripWithOverwriteAndDelete() {
        let k = key()
        XCTAssertNil(km.getString(forKey: k))
        XCTAssertFalse(km.exists(forKey: k))
        guard case .absent = km.availability(forKey: k) else { return XCTFail("expected absent") }

        XCTAssertTrue(km.setString("one", forKey: k))
        XCTAssertEqual(km.getString(forKey: k), "one")
        XCTAssertTrue(km.exists(forKey: k))
        guard case .available = km.availability(forKey: k) else { return XCTFail("expected available") }

        XCTAssertTrue(km.setString("two", forKey: k), "second write takes the update path")
        XCTAssertEqual(km.getString(forKey: k), "two")

        let blob = Data([0, 1, 2, 255])
        XCTAssertTrue(km.setData(blob, forKey: k))
        XCTAssertEqual(km.getData(forKey: k), blob)

        XCTAssertTrue(km.delete(forKey: k))
        XCTAssertNil(km.getData(forKey: k))
        XCTAssertTrue(km.delete(forKey: k), "deleting an absent item succeeds")
    }

    func testKeysAreIndependent() {
        let a = key("a"), b = key("b")
        _ = km.setString("A", forKey: a)
        _ = km.setString("B", forKey: b)
        _ = km.delete(forKey: a)
        XCTAssertNil(km.getString(forKey: a))
        XCTAssertEqual(km.getString(forKey: b), "B")
    }

    // MARK: - Synchronizable + device-local

    func testSynchronizableRoundTrip() {
        let k = key("sync")
        XCTAssertNil(km.getStringSynchronizable(forKey: k))
        XCTAssertTrue(km.setStringSynchronizable("s1", forKey: k))
        XCTAssertTrue(km.setStringSynchronizable("s2", forKey: k))
        XCTAssertEqual(km.getStringSynchronizable(forKey: k), "s2")
        XCTAssertTrue(km.deleteSynchronizable(forKey: k))
        XCTAssertNil(km.getStringSynchronizable(forKey: k))
        XCTAssertTrue(km.deleteSynchronizable(forKey: k))
    }

    func testDeviceLocalRoundTripReplacesAndDoesNotLeakIntoSharedItems() {
        let k = key("local")
        XCTAssertNil(km.getStringDeviceLocal(forKey: k))
        XCTAssertTrue(km.setStringDeviceLocal("d1", forKey: k))
        XCTAssertTrue(km.setStringDeviceLocal("d2", forKey: k))
        XCTAssertEqual(km.getStringDeviceLocal(forKey: k), "d2")
        XCTAssertTrue(km.setDataDeviceLocal(Data([9, 8]), forKey: k, accessible: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly))
        XCTAssertEqual(km.getDataDeviceLocal(forKey: k), Data([9, 8]))
    }

    // MARK: - Password history

    func testPasswordHistoryIsMostRecentFirstDedupedAndCapped() {
        XCTAssertTrue(km.passwordHistory().isEmpty)
        km.pushPasswordHistory("")
        XCTAssertTrue(km.passwordHistory().isEmpty, "empty passwords are never recorded")
        km.pushPasswordHistory("a")
        km.pushPasswordHistory("b")
        km.pushPasswordHistory("a")
        XCTAssertEqual(km.passwordHistory(), ["a", "b"], "re-pushing moves to the front, no duplicate")
        for i in 0..<30 { km.pushPasswordHistory("pw\(i)") }
        let history = km.passwordHistory()
        XCTAssertEqual(history.count, 20)
        XCTAssertEqual(history.first, "pw29")
        XCTAssertEqual(history.last, "pw10")
    }

    // MARK: - rclone environment variables

    func testRcloneEnvironmentVariables() {
        XCTAssertTrue(km.getRcloneEnvironmentVariables().isEmpty)
        XCTAssertEqual(km.getRcloneEnvironmentVariablesJSON(), "")
        XCTAssertTrue(km.setRcloneEnvironmentVariables([("RCLONE_A", "1"), ("RCLONE_B", "2"), ("RCLONE_A", "3")]))
        let vars = km.getRcloneEnvironmentVariables()
        XCTAssertEqual(vars.map(\.key), ["RCLONE_A", "RCLONE_B", "RCLONE_A"], "order is preserved for the UI")
        let json = km.getRcloneEnvironmentVariablesJSON()
        let dict = try? JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: String]
        XCTAssertEqual(dict, ["RCLONE_A": "3", "RCLONE_B": "2"], "later duplicates win")
        XCTAssertTrue(km.setRcloneEnvironmentVariables([]))
        XCTAssertEqual(km.getRcloneEnvironmentVariablesJSON(), "")
    }

    func testMalformedEnvVarBlobReadsAsEmpty() {
        _ = km.setStringDeviceLocal("{not json", forKey: KeychainManager.rcloneEnvVarsKey)
        XCTAssertTrue(km.getRcloneEnvironmentVariables().isEmpty)
        _ = km.setStringDeviceLocal(#"[{"key":"only-key"},{"key":"K","value":"V"}]"#, forKey: KeychainManager.rcloneEnvVarsKey)
        XCTAssertEqual(km.getRcloneEnvironmentVariables().map(\.key), ["K"], "entries missing a field are skipped")
        _ = km.delete(forKey: KeychainManager.rcloneEnvVarsKey)
    }

    // MARK: - Blocked-read bookkeeping

    func testBlockedStatusSet() {
        XCTAssertTrue(KeychainManager.blockedStatuses.contains(errSecInteractionNotAllowed))
        XCTAssertTrue(KeychainManager.blockedStatuses.contains(errSecAuthFailed))
        XCTAssertTrue(KeychainManager.blockedStatuses.contains(errSecUserCanceled))
        XCTAssertTrue(KeychainManager.blockedStatuses.contains(errSecNotAvailable))
        XCTAssertFalse(KeychainManager.blockedStatuses.contains(errSecItemNotFound))
    }

    func testFailureLoggingCoalescesRepeatsWithoutCrashing() {
        for _ in 0..<5 { km.logKeychainFailure(operation: "retrieve", key: "k", status: errSecInteractionNotAllowed) }
        km.logKeychainFailure(operation: "retrieve", key: "other", status: errSecAuthFailed)
    }

    func testAMissingItemIsNotABlockedRead() {
        _ = km.getString(forKey: key())
        XCTAssertFalse(km.lastReadWasBlocked)
    }

    // MARK: - TestKeychainStore (locked-keychain simulation)

    func testLockedKeychainIsReportedAsInaccessibleNotAbsent() {
        let store = KeychainManager.TestKeychainStore()
        KeychainManager.testStore = store
        let k = key("locked")
        XCTAssertTrue(km.setString("v", forKey: k))
        XCTAssertEqual(store.string(k), "v")

        store.refuseReads = true
        XCTAssertNil(km.getString(forKey: k))
        XCTAssertTrue(km.lastReadWasBlocked, "callers must be able to tell 'locked' from 'missing'")
        guard case .inaccessible(let status) = km.availability(forKey: k) else { return XCTFail("expected inaccessible") }
        XCTAssertEqual(status, errSecInteractionNotAllowed)

        store.refuseReads = false
        XCTAssertEqual(km.getString(forKey: k), "v")
        XCTAssertFalse(km.lastReadWasBlocked)

        store.refuseWrites = true
        XCTAssertFalse(km.setString("w", forKey: k))
        XCTAssertFalse(km.setStringSynchronizable("w", forKey: k))
        XCTAssertFalse(km.setStringDeviceLocal("w", forKey: k))
        store.refuseWrites = false

        XCTAssertTrue(km.setStringSynchronizable("sync", forKey: k))
        XCTAssertEqual(km.getStringSynchronizable(forKey: k), "sync")
        XCTAssertEqual(store.string(k, .synchronizable), "sync")
        XCTAssertTrue(km.setStringDeviceLocal("loc", forKey: k))
        XCTAssertEqual(km.getStringDeviceLocal(forKey: k), "loc")
        XCTAssertTrue(km.exists(forKey: k))
        XCTAssertTrue(km.delete(forKey: k))
        XCTAssertTrue(km.deleteSynchronizable(forKey: k))
        XCTAssertFalse(km.exists(forKey: k))
        guard case .absent = km.availability(forKey: k) else { return XCTFail("expected absent") }
    }
}
