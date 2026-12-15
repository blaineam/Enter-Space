//
//  RcloneConfigSyncTests.swift
//  EnterSpaceTests
//
//  The cross-device rclone config sync chain — `Rclone.updateConfig`,
//  `materializeConfigFromMasterIfAvailable` and their idempotence gates —
//  run for real across all three tiers, each one a throwaway:
//
//    keychain master  → `KeychainManager.testStore` (in memory)
//    iCloud KVS       → `ICloudKVSGate.testStoreOverride` (in memory)
//    working copy     → `RcloneWorkingConfig.testDirectory` (temp dir)
//    RC server copy   → `Rclone.testConfigPath` (temp dir)
//
//  `RcloneConfigReconcileTests` pins the pure resolver; this pins the code
//  that READS the tiers, stamps generations, writes every tier and refuses
//  the writes and adoptions that would lose remotes. Nothing here reaches the
//  user's keychain, iCloud or App Group, and nothing rolls the shared
//  password (that posts a notification real stores in this host react to).
//

import XCTest
@testable import EnterSpace

/// Installs the four throwaway tiers and a fresh `Rclone` instance.
final class ConfigSandbox {
    let dir: URL
    let keychain = KeychainManager.TestKeychainStore()
    let stores = TestSharedStores()
    var kvs: InMemoryKVS { stores.kvs }
    var workingCopy: URL { dir.appendingPathComponent("rclone.conf") }
    var rcCopy: URL { dir.appendingPathComponent("Documents/rclone.conf") }

    init() throws {
        dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("es-confsync-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: dir.appendingPathComponent("Documents"), withIntermediateDirectories: true)
        RcloneWorkingConfig.testDirectory = dir
        Rclone.testConfigPath = rcCopy
        KeychainManager.testStore = keychain
        Rclone.resetSharedInstanceForTesting()
    }

    func uninstall() {
        Rclone.resetSharedInstanceForTesting()
        KeychainManager.testStore = nil
        Rclone.testConfigPath = nil
        RcloneWorkingConfig.testDirectory = nil
        stores.uninstall()
        try? FileManager.default.removeItem(at: dir)
    }

    func read(_ url: URL) -> String? { try? String(contentsOf: url, encoding: .utf8) }
    var keychainConf: String? { keychain.string(KeychainManager.rcloneConfigKey) }
    var keychainGen: String? { keychain.string(KeychainManager.rcloneConfigKey + ".gen") }
    var keychainTombstones: String? { keychain.string(KeychainManager.rcloneConfigKey + ".tombstones") }
    var kvsConf: String? { kvs.string(forKey: Rclone.kvsConfKey) }
    var kvsGen: String? { kvs.string(forKey: Rclone.kvsConfGenKey) }
    var diskGen: String? { read(workingCopy.appendingPathExtension("gen")) }
}

func conf(_ names: [String]) -> String {
    names.map { "[\($0)]\ntype = local\n" }.joined(separator: "\n")
}

final class RcloneConfigSyncTests: XCTestCase {

    private var box: ConfigSandbox!
    private var rclone: Rclone { Rclone.getInstance() }

    override func setUpWithError() throws {
        try super.setUpWithError()
        box = try ConfigSandbox()
    }

    override func tearDownWithError() throws {
        box.uninstall()
        // updateConfig may have re-pointed the Go library at the sandbox copy.
        HermeticRclone.shared.reloadConfig()
        try super.tearDownWithError()
    }

    private func sectionNames(_ text: String?) -> [String] {
        Rclone.ConfigReconcile.sections(text ?? "").map(\.name).sorted()
    }

    // MARK: - Explicit writes

    func testAnExplicitWriteLandsInEveryTierWithAFreshGeneration() throws {
        let posted = expectation(forNotification: Rclone.configDidChangeNotification, object: nil)
        XCTAssertTrue(rclone.updateConfig(conf(["a", "b"]) + "# caf\u{E9}\n", intent: .creating(["a", "b"])))
        wait(for: [posted], timeout: 5)

        let persisted = conf(["a", "b"]) + "# caf\n"
        XCTAssertEqual(box.keychainConf, persisted, "non-ASCII is filtered before anything is written")
        XCTAssertEqual(box.kvsConf, persisted)
        XCTAssertEqual(box.read(box.workingCopy), persisted)
        XCTAssertEqual(box.read(box.rcCopy), persisted)
        XCTAssertEqual(box.keychainGen, "1")
        XCTAssertEqual(box.kvsGen, "1")
        XCTAssertEqual(box.diskGen, "1")
        let perms = try FileManager.default.attributesOfItem(atPath: box.workingCopy.path)[.posixPermissions] as? NSNumber
        XCTAssertEqual(perms?.intValue, 0o600)
        XCTAssertTrue(rclone.isCanonicalConfigFile(box.rcCopy))
        XCTAssertFalse(rclone.isCanonicalConfigFile(box.workingCopy), "a file merely called rclone.conf is not the config")
    }

    func testEachIntentionalWriteOutranksEverythingSynced() {
        box.kvs.set("41", forKey: Rclone.kvsConfGenKey)
        XCTAssertTrue(rclone.updateConfig(conf(["a"]), intent: .authored))
        XCTAssertEqual(box.kvsGen, "42")
        XCTAssertEqual(box.keychainGen, "42")
    }

    func testAnIdenticalSecondWriteIsSkippedButStillReportsSuccess() {
        XCTAssertTrue(rclone.updateConfig(conf(["a"]), intent: .creating(["a"])))
        box.kvs.set("stale-marker", forKey: Rclone.kvsConfKey)   // would be overwritten by a real pass
        XCTAssertTrue(rclone.updateConfig(conf(["a"])))
        XCTAssertEqual(box.kvsConf, "stale-marker", "the write-skip gate touched nothing")
        XCTAssertEqual(box.keychainGen, "1", "no fresh generation for unchanged bytes")

        // A missing on-disk copy defeats the gate: the files must be rewritten.
        try? FileManager.default.removeItem(at: box.rcCopy)
        XCTAssertTrue(rclone.updateConfig(conf(["a"])))
        XCTAssertNotNil(box.read(box.rcCopy))
        XCTAssertEqual(box.keychainGen, "2")
    }

    func testForceBypassesTheGates() {
        XCTAssertTrue(rclone.updateConfig(conf(["a"]), intent: .creating(["a"])))
        XCTAssertTrue(rclone.updateConfig(conf(["a"]), force: true))
        XCTAssertEqual(box.keychainGen, "2")
    }

    func testDroppingARemoteRecordsATombstoneThatOutlivesAStaleTier() throws {
        XCTAssertTrue(rclone.updateConfig(conf(["a", "b", "c", "d"]), intent: .creating(["a", "b", "c", "d"])))
        XCTAssertTrue(rclone.updateConfig(conf(["a", "c", "d"])))
        let tomb = try XCTUnwrap(box.keychainTombstones)
        XCTAssertTrue(tomb.contains("\"b\""), tomb)

        // A stale tier (an older device) still carries b at an OLD generation.
        box.kvs.set(conf(["a", "b", "c", "d"]), forKey: Rclone.kvsConfKey)
        box.kvs.set("1", forKey: Rclone.kvsConfGenKey)
        Rclone.resetSharedInstanceForTesting()   // a fresh launch: no gate memory
        XCTAssertTrue(rclone.updateConfig())
        XCTAssertEqual(sectionNames(box.read(box.workingCopy)), ["a", "c", "d"], "a deleted remote does not come back")
    }

    func testADerivedWriteCannotResurrectADeletedRemoteButCreatingCan() {
        XCTAssertTrue(rclone.updateConfig(conf(["a", "b", "c", "d"]), intent: .creating(["a", "b", "c", "d"])))
        XCTAssertTrue(rclone.updateConfig(conf(["a", "c", "d"])))
        // A stale config/dump round-trip still holding b:
        XCTAssertTrue(rclone.updateConfig(conf(["a", "b", "c", "d", "e"])))
        XCTAssertEqual(sectionNames(box.keychainConf), ["a", "c", "d", "e"], "the corpse is stripped, the new remote kept")
        // The user re-creates b on purpose:
        XCTAssertTrue(rclone.updateConfig(conf(["a", "b", "c", "d", "e"]), intent: .creating(["b"])))
        XCTAssertEqual(sectionNames(box.keychainConf), ["a", "b", "c", "d", "e"])
    }

    func testAMassDropIsWrittenButNotTombstoned() throws {
        let many = (0..<10).map { "r\($0)" }
        XCTAssertTrue(rclone.updateConfig(conf(many), intent: .creating(Set(many))))
        XCTAssertTrue(rclone.updateConfig(conf(["r0"])))
        let tomb = box.keychainTombstones ?? "{}"
        // The map also carries LIVE entries (`d:false`); a buried remote is `d:true`.
        let map = (try? JSONSerialization.jsonObject(with: Data(tomb.utf8))) as? [String: [String: Any]] ?? [:]
        let buried = map.filter { ($0.value["d"] as? Bool) == true }.keys.sorted()
        XCTAssertEqual(buried, [], "a partial config must not bury nine remotes on every device: \(tomb)")
        // …and it must not be PERSISTED either. `resolve` only unions the tiers
        // at the top generation, and this write becomes the top generation in
        // every tier, so a smaller config written here is the config.
        XCTAssertEqual(sectionNames(box.keychainConf), many.sorted(), "the dropped remotes stay in the bytes we write")
        XCTAssertEqual(sectionNames(box.kvsConf), many.sorted())
        XCTAssertEqual(sectionNames(box.read(box.workingCopy)), many.sorted())
    }

    /// A hand edit or backup restore is the user speaking: removing many
    /// remotes that way is allowed, and is tombstoned like any delete.
    func testAnAuthoredMassRemovalIsHonoured() {
        let many = (0..<10).map { "r\($0)" }
        XCTAssertTrue(rclone.updateConfig(conf(many), intent: .creating(Set(many))))
        XCTAssertTrue(rclone.updateConfig(conf(["r0", "r1", "r2", "r3"]), intent: .authored))
        XCTAssertEqual(sectionNames(box.keychainConf), ["r0", "r1", "r2", "r3"])
    }

    // MARK: - Reconcile passes

    func testReconcileAdoptsTheNewestGenerationIntoEveryTier() {
        box.kvs.set(conf(["x", "y"]), forKey: Rclone.kvsConfKey)
        box.kvs.set("7", forKey: Rclone.kvsConfGenKey)
        XCTAssertTrue(box.keychain.write(Data(conf(["x"]).utf8), KeychainManager.rcloneConfigKey, .shared))
        XCTAssertTrue(box.keychain.write(Data("3".utf8), KeychainManager.rcloneConfigKey + ".gen", .shared))

        XCTAssertTrue(rclone.updateConfig())
        XCTAssertEqual(sectionNames(box.keychainConf), ["x", "y"])
        XCTAssertEqual(box.keychainGen, "7", "a reconcile propagates, it does not re-stamp")
        XCTAssertEqual(sectionNames(box.read(box.workingCopy)), ["x", "y"])
        XCTAssertEqual(box.diskGen, "7")

        // Nothing moved since: gate 1 answers without touching a tier.
        box.keychain.remove(KeychainManager.rcloneConfigKey, .shared)
        XCTAssertFalse(rclone.updateConfig())
        XCTAssertNil(box.keychainConf, "the fast path read and wrote nothing")
    }

    func testReconcileWithNothingAnywhereSavesNothing() {
        XCTAssertFalse(rclone.updateConfig())
        XCTAssertNil(box.read(box.rcCopy))
    }

    func testReconcileRefusesAStaleTierThatSilentlyDropsMostRemotes() {
        let many = (0..<8).map { "keep\($0)" }
        try? conf(many).write(to: box.workingCopy, atomically: true, encoding: .utf8)
        try? "1".write(to: box.workingCopy.appendingPathExtension("gen"), atomically: true, encoding: .utf8)
        box.kvs.set(conf(["keep0"]), forKey: Rclone.kvsConfKey)
        box.kvs.set("9", forKey: Rclone.kvsConfGenKey)

        XCTAssertTrue(rclone.updateConfig(), "the pass runs — on the working copy, not the stale winner")
        XCTAssertEqual(sectionNames(box.read(box.workingCopy)), many.sorted())
        XCTAssertEqual(sectionNames(box.keychainConf), many.sorted())
    }

    func testAnEncryptedTierIsNeverAdopted() {
        box.kvs.set("RCLONE_ENCRYPT_V0:\nAAAA", forKey: Rclone.kvsConfKey)
        box.kvs.set("99", forKey: Rclone.kvsConfGenKey)
        XCTAssertTrue(box.keychain.write(Data(conf(["plain"]).utf8), KeychainManager.rcloneConfigKey, .shared))
        XCTAssertTrue(rclone.updateConfig())
        XCTAssertEqual(sectionNames(box.read(box.rcCopy)), ["plain"])
    }

    // MARK: - Crash-loop guard

    func testThreeRecentCrashesSkipOneWriteThenRecover() {
        rclone.recordCrash()
        rclone.recordCrash()
        rclone.recordCrash()
        XCTAssertFalse(rclone.updateConfig(conf(["a"]), intent: .authored), "skipped during crash recovery")
        XCTAssertNil(box.keychainConf)
        XCTAssertEqual(box.stores.defaults.integer(forKey: "consecutiveCrashCount"), 0, "the counter is reset, the config preserved")
        XCTAssertTrue(rclone.updateConfig(conf(["a"]), intent: .authored))
    }

    func testCrashBookkeeping() {
        let defaults = box.stores.defaults
        rclone.recordCrash()
        XCTAssertEqual(defaults.integer(forKey: "consecutiveCrashCount"), 1)
        rclone.resetCrashCountAfterSuccessfulUptime()
        XCTAssertEqual(defaults.integer(forKey: "consecutiveCrashCount"), 0)

        rclone.checkForPreviousCrash()   // no clean-shutdown marker → a crash
        XCTAssertEqual(defaults.integer(forKey: "consecutiveCrashCount"), 1)
        rclone.recordSuccessfulShutdown()
        XCTAssertTrue(defaults.bool(forKey: "didShutdownProperly"))
        rclone.checkForPreviousCrash()
        XCTAssertEqual(defaults.integer(forKey: "consecutiveCrashCount"), 0)
        XCTAssertFalse(defaults.bool(forKey: "didShutdownProperly"), "the marker is cleared for this session")
        rclone.recordSuccessfulStartup()
        XCTAssertGreaterThan(defaults.double(forKey: "lastCrashTime"), 0)
    }

    func testAStaleCrashCounterIsForgotten() {
        box.stores.defaults.set(5, forKey: "consecutiveCrashCount")
        box.stores.defaults.set(Date().timeIntervalSince1970 - 600, forKey: "lastCrashTime")
        XCTAssertTrue(rclone.updateConfig(conf(["a"]), intent: .authored), "crashes long ago are not a loop")
    }

    // MARK: - Materialize (the File Provider extension's pull)

    func testMaterializeWritesTheMasterIntoTheWorkingCopy() throws {
        XCTAssertTrue(box.keychain.write(Data(conf(["m1", "m2"]).utf8), KeychainManager.rcloneConfigKey, .shared))
        XCTAssertTrue(box.keychain.write(Data("4".utf8), KeychainManager.rcloneConfigKey + ".gen", .shared))
        XCTAssertTrue(rclone.materializeConfigFromMasterIfAvailable())
        XCTAssertEqual(sectionNames(box.read(box.workingCopy)), ["m1", "m2"])
        XCTAssertEqual(box.diskGen, "4")
        XCTAssertNotNil(box.read(box.workingCopy.appendingPathExtension("tombstones")))

        // Already current: nothing to do.
        XCTAssertFalse(rclone.materializeConfigFromMasterIfAvailable())

        // Same content, newer generation: only the sidecar moves.
        XCTAssertTrue(box.keychain.write(Data("5".utf8), KeychainManager.rcloneConfigKey + ".gen", .shared))
        XCTAssertFalse(rclone.materializeConfigFromMasterIfAvailable())
        XCTAssertEqual(box.diskGen, "5")
    }

    func testMaterializeKeepsABackupOfWhatItReplaces() throws {
        try conf(["old"]).write(to: box.workingCopy, atomically: true, encoding: .utf8)
        XCTAssertTrue(box.keychain.write(Data(conf(["old", "new"]).utf8), KeychainManager.rcloneConfigKey, .shared))
        XCTAssertTrue(box.keychain.write(Data("2".utf8), KeychainManager.rcloneConfigKey + ".gen", .shared))
        XCTAssertTrue(rclone.materializeConfigFromMasterIfAvailable())
        let backups = try FileManager.default.contentsOfDirectory(atPath: box.dir.appendingPathComponent("backups").path)
        XCTAssertEqual(backups.count, 1)
        XCTAssertEqual(box.read(box.dir.appendingPathComponent("backups/\(backups[0])")), conf(["old"]))
    }

    func testMaterializeRefusesAnUnexplainedMassLoss() throws {
        let many = (0..<8).map { "w\($0)" }
        try conf(many).write(to: box.workingCopy, atomically: true, encoding: .utf8)
        XCTAssertTrue(box.keychain.write(Data(conf(["w0"]).utf8), KeychainManager.rcloneConfigKey, .shared))
        XCTAssertTrue(box.keychain.write(Data("9".utf8), KeychainManager.rcloneConfigKey + ".gen", .shared))
        XCTAssertFalse(rclone.materializeConfigFromMasterIfAvailable())
        XCTAssertEqual(sectionNames(box.read(box.workingCopy)), many.sorted())
    }

    func testMaterializeWithNoMasterDoesNothing() {
        XCTAssertFalse(rclone.materializeConfigFromMasterIfAvailable())
        XCTAssertNil(box.read(box.workingCopy))
    }

    func testBackupsArePrunedToTheNewestTen() throws {
        for i in 0..<12 {
            RcloneWorkingConfig.backupBeforeReplace(oldContent: "v\(i)", newContent: "v\(i + 1)")
        }
        RcloneWorkingConfig.backupBeforeReplace(oldContent: "", newContent: "x")
        RcloneWorkingConfig.backupBeforeReplace(oldContent: "same", newContent: "same")
        let backups = try FileManager.default.contentsOfDirectory(atPath: box.dir.appendingPathComponent("backups").path)
        XCTAssertLessThanOrEqual(backups.count, 10)
        XCTAssertGreaterThan(backups.count, 0)
    }

    // MARK: - Reading the shared password (never rolling it)

    func testSharedPasswordComesFromTheKeychainAndFeedsTheExtensionCache() {
        XCTAssertTrue(box.keychain.write(Data("pw-123".utf8), KeychainManager.sharedPasswordKey, .shared))
        XCTAssertEqual(rclone.sharedPassword, "pw-123")
        XCTAssertNotNil(box.stores.defaults.data(forKey: "enter-space-user-password-enc"),
                        "the extension's encrypted copy is refreshed")
        XCTAssertNil(box.stores.defaults.string(forKey: "enter-space-user-password"), "never in plaintext")
    }

    func testALegacyKVSPasswordIsMigratedIntoTheKeychain() {
        box.kvs.set("legacy-pw", forKey: "enter-space-user-password")
        XCTAssertEqual(rclone.sharedPassword, "legacy-pw")
        XCTAssertEqual(box.keychain.string(KeychainManager.sharedPasswordKey), "legacy-pw")
        XCTAssertNil(box.kvs.string(forKey: "enter-space-user-password"), "removed from the insecure store")
    }

    func testTheExtensionCacheRefillsAnEmptyKeychain() {
        XCTAssertTrue(box.keychain.write(Data("cached-pw".utf8), KeychainManager.sharedPasswordKey, .shared))
        _ = rclone.sharedPassword                      // seals the extension copy
        box.keychain.remove(KeychainManager.sharedPasswordKey, .shared)
        Rclone.resetSharedInstanceForTesting()         // forget the in-process memo
        XCTAssertEqual(rclone.sharedPassword, "cached-pw")
        XCTAssertEqual(box.keychain.string(KeychainManager.sharedPasswordKey), "cached-pw", "written back as the source of truth")
    }

    func testARefusedKeychainIsNotAMissingPassword() {
        box.keychain.refuseReads = true
        XCTAssertEqual(rclone.sharedPassword, "")
        XCTAssertTrue(rclone.keychainIsUnavailable)
        XCTAssertNil(box.keychain.string(KeychainManager.sharedPasswordKey), "nothing was minted on a refused read")
        box.keychain.refuseReads = false
    }

    func testARefusedKeychainKeepsThePasswordAlreadyLoaded() {
        XCTAssertTrue(box.keychain.write(Data("session-pw".utf8), KeychainManager.sharedPasswordKey, .shared))
        XCTAssertEqual(rclone.sharedPassword, "session-pw")
        box.keychain.refuseReads = true
        XCTAssertEqual(rclone.sharedPassword, "session-pw", "the memo answers within its window")
        box.keychain.refuseReads = false
    }

    // MARK: - Keychain test store sanity (the seam itself)

    func testTheKeychainSeamCoversEveryFlavor() {
        let km = KeychainManager.shared
        XCTAssertTrue(km.setString("v", forKey: "k"))
        XCTAssertEqual(km.getString(forKey: "k"), "v")
        XCTAssertTrue(km.exists(forKey: "k"))
        guard case .available = km.availability(forKey: "k") else { return XCTFail("present item reads available") }
        XCTAssertTrue(km.delete(forKey: "k"))
        guard case .absent = km.availability(forKey: "k") else { return XCTFail("deleted item reads absent") }
        XCTAssertTrue(km.setStringSynchronizable("s", forKey: "k"))
        XCTAssertEqual(km.getStringSynchronizable(forKey: "k"), "s")
        XCTAssertTrue(km.deleteSynchronizable(forKey: "k"))
        XCTAssertNil(km.getStringSynchronizable(forKey: "k"))
        XCTAssertTrue(km.setStringDeviceLocal("d", forKey: "k"))
        XCTAssertEqual(km.getStringDeviceLocal(forKey: "k"), "d")
        XCTAssertTrue(km.setRcloneEnvironmentVariables([(key: "RCLONE_X", value: "1")]))
        XCTAssertEqual(km.getRcloneEnvironmentVariablesJSON(), #"{"RCLONE_X":"1"}"#)
        km.pushPasswordHistory("old1")
        km.pushPasswordHistory("old2")
        km.pushPasswordHistory("old1")
        XCTAssertEqual(km.passwordHistory(), ["old1", "old2"])
        XCTAssertNil(box.keychain.string("k"), "device-local and shared are separate")
    }
}
