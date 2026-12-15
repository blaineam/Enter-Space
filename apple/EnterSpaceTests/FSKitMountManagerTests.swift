//
//  FSKitMountManagerTests.swift
//  EnterSpaceTests
//
//  The decision logic around the FSKit volume that does not touch a real mount:
//  which remotes the volume should serve, how the volume is recognised in the
//  mount table, and the identity constants the module and the app agree on.
//
//  Deliberately NOT here: reconcile / teardown / clearStaleBridgeStateAtLaunch.
//  They unmount volumes and delete the bridge address in the App Group, and in
//  a test host that would be the owner's real data. Those belong to the
//  FSKit variant harness (docs/QA-FPE-FSKIT-SYNC.md).
//

#if os(macOS)
import XCTest
@testable import EnterSpace

@MainActor
final class FSKitMountManagerTests: XCTestCase {

    private var stores: TestSharedStores!

    override func setUp() async throws {
        try await super.setUp()
        stores = TestSharedStores()
    }

    override func tearDown() async throws {
        stores.uninstall()
        stores = nil
        try await super.tearDown()
    }

    private func optIn(_ names: [String], mode: FilesystemIntegrationMode = .fskit) {
        for name in names { SharedData.setFilesystemIntegrationMode(mode, for: name) }
    }

    // MARK: desiredFSKitRemotes

    func testNothingIsDesiredUntilARemoteOptsIn() {
        XCTAssertEqual(FSKitMountManager.desiredFSKitRemotes(), [])
    }

    func testFSKitAndBothRemotesAreDesiredButFileProviderOnlyAreNot() {
        optIn(["a"], mode: .fskit)
        optIn(["b"], mode: .both)
        optIn(["c"], mode: .fpe)
        XCTAssertEqual(Set(FSKitMountManager.desiredFSKitRemotes()), ["a", "b"])
    }

    func testHiddenRemotesAreLeftOutOfTheVolume() {
        optIn(["a", "b"])
        SharedData.hiddenRemoteNames = ["b"]
        XCTAssertEqual(FSKitMountManager.desiredFSKitRemotes(), ["a"])
    }

    func testServeCombineRemotesAndEmptyNamesAreNeverMounted() {
        optIn(["real", ".enter-space-serve-combine", ""])
        XCTAssertEqual(FSKitMountManager.desiredFSKitRemotes(), ["real"])
    }

    func testProviderIconOffMeansNotMountedWhateverTheMode() {
        optIn(["a", "b"], mode: .both)
        SharedData.setRemoteFilesystemExposed(false, for: "b")
        XCTAssertEqual(FSKitMountManager.desiredFSKitRemotes(), ["a"])
        SharedData.setRemoteFilesystemExposed(true, for: "b")
        XCTAssertEqual(Set(FSKitMountManager.desiredFSKitRemotes()), ["a", "b"])
    }

    func testAnotherDevicesLocalFolderIsNotDesiredButThisDevicesIs() {
        let mine = DeviceIdentifier.shared.addPrefix(to: "Docs")
        let theirs = "__device_FFFFFFFF-0000__Docs"
        XCTAssertNotEqual(mine, theirs)
        optIn([mine, theirs])
        XCTAssertEqual(FSKitMountManager.desiredFSKitRemotes(), [mine])
    }

    // MARK: Volume identity

    func testVolumeConstantsAgreeWithEachOther() {
        XCTAssertTrue(FSKitMountManager.resourceString.hasPrefix("enterspace:"))
        XCTAssertFalse(FSKitMountManager.volumeName.isEmpty)
        XCTAssertTrue(FSKitMountManager.fsShortName.hasPrefix("EnterSpaceFSKit"))
        XCTAssertTrue(FSKitMountManager.testVariantVolumeRoot.hasPrefix("/Volumes/"))
        XCTAssertEqual(FSKitMountManager.bridgeAddrKey, "fskitBridgeAddr")
    }

    func testOnlyTheModulesOwnFilesystemTypeCountsAsOurVolume() {
        let path = "/Volumes/\(FSKitMountManager.volumeName)"
        XCTAssertTrue(FSKitMountManager.isOurVolume(fsType: "EnterSpaceFSKit", mountedOn: path)
                      || FSKitMountManager.isOurVolume(fsType: "EnterSpaceFSKit", mountedOn: FSKitMountManager.testVariantVolumeRoot))
        for foreign in ["apfs", "hfs", "smbfs", "nfs", ""] {
            XCTAssertFalse(FSKitMountManager.isOurVolume(fsType: foreign, mountedOn: path), foreign)
        }
    }

    func testBridgeAddressFileLivesInsideTheAppGroupWhenOneIsReachable() {
        guard let url = FSKitMountManager.bridgeAddressFileURL() else { return }   // no group container: nothing to pin
        XCTAssertEqual(url.lastPathComponent, BridgeAddrPublication.fileName)
        XCTAssertTrue(url.path.contains(ESAppGroup.id))
    }

    // MARK: Failure copy

    func testMountFailureMessagePointsAtTheRightRemedyPerRoute() {
        let direct = FSKitMountManager.mountFailureMessage(route: .appDirect, directNote: "EBUSY")
        XCTAssertTrue(direct.contains("EBUSY"))
        XCTAssertFalse(direct.contains("EnterSpaceMount helper"), "macOS 27 never consults the helper")
        let helper = FSKitMountManager.mountFailureMessage(route: .helper, directNote: "EBUSY")
        XCTAssertTrue(helper.contains("EnterSpaceMount helper"))
        XCTAssertFalse(helper.contains("EBUSY"))
    }

    // MARK: Alias access

    func testAliasAccessIsANoOpForRemotesWithoutABookmark() {
        // Cloud remotes and unknown names have no bookmark to re-open; this must not throw or prompt.
        FSKitMountManager.ensureAliasAccessIfNeeded(remoteName: "plain-cloud")
        FSKitMountManager.ensureAliasAccessIfNeeded(remoteName: DeviceIdentifier.shared.addPrefix(to: "NoSuchBookmark"))
    }

    // MARK: Notice

    func testFilesystemNoticeCarriesWhatTheRowNeeds() {
        let refusal = FilesystemNotice(remote: "nas", message: ESFilesystemExposure.refusalMessage(.localFolder), isRefusal: true)
        XCTAssertTrue(refusal.isRefusal)
        XCTAssertEqual(refusal.remote, "nas")
        XCTAssertFalse(refusal.message.isEmpty)
    }
}
#endif
