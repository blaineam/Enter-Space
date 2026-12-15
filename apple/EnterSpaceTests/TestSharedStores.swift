//
//  TestSharedStores.swift
//  EnterSpaceTests
//
//  Throwaway stand-ins for the two stores `SharedData` persists to: a private
//  UserDefaults suite for the App Group suite, and an in-memory key-value
//  store for iCloud KVS. Installed through `SharedData.testStoresOverride`, so
//  a test that changes a setting never reaches the user's live App Group
//  preferences or (through KVS) their other devices.
//

import Foundation
@testable import EnterSpace

/// A fresh in-memory store per test, so one test's values never reach the next.
final class InMemoryKVS: LocalOnlyKVS {}

/// Installs fresh throwaway stores for one test; `uninstall()` removes them
/// and deletes the defaults suite.
final class TestSharedStores {
    let suiteName = "com.blainemiller.ReSpace.unit-tests.\(UUID().uuidString)"
    let defaults: UserDefaults
    let kvs = InMemoryKVS.make()

    init() {
        defaults = UserDefaults(suiteName: suiteName)!
        SharedData.testStoresOverride = (defaults, kvs)
        ICloudKVSGate.testStoreOverride = kvs
    }

    func uninstall() {
        SharedData.testStoresOverride = nil
        ICloudKVSGate.testStoreOverride = nil
        defaults.removePersistentDomain(forName: suiteName)
    }
}
