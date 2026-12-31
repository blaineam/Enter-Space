//
//  FreeAccessTests.swift
//  EnterSpaceTests
//
//  What the app and the File Provider extensions ask before reaching storage:
//  one location without a plan, no copy jobs or automation, and nothing about
//  any of it with a plan.
//

import XCTest
@testable import EnterSpace

final class FreeAccessTests: XCTestCase {

    private let suite = "FreeAccessTests"
    private var defaults: UserDefaults!
    private var now = Date(timeIntervalSince1970: 1_800_000_000)

    private let twoAccounts = """
    [nas]
    type = sftp

    [drive]
    type = drive

    [vault]
    type = crypt
    remote = nas:secret
    """

    override func setUp() {
        super.setUp()
        defaults = UserDefaults(suiteName: suite)
        defaults.removePersistentDomain(forName: suite)
        use(twoAccounts, free: true)
    }

    override func tearDown() {
        FreeAccess.override(nil)
        defaults.removePersistentDomain(forName: suite)
        super.tearDown()
    }

    private func use(_ conf: String, free: Bool?) {
        FreeAccess.override(FreeAccess.Environment(defaults: defaults, kvs: InMemoryKVS(),
                                                   config: { conf },
                                                   now: { [unowned self] in self.now }),
                            isFree: free)
    }

    func testAPlanChangesNothing() {
        use(twoAccounts, free: false)
        XCTAssertTrue(FreeAccess.allows("drive:"))
        XCTAssertTrue(FreeAccess.automationAllowed)
        XCTAssertNil(FreeAccess.refusal(endpoint: "sync/copy?srcFs=nas:&dstFs=drive:"))
        XCTAssertNil(FreeAccess.refusal(endpoint: "core/command"))
    }

    func testOnlyTheChosenLocationAndItsLayersOpen() {
        XCTAssertNoThrow(try FreeAccess.choose("nas").get())
        XCTAssertFalse(FreeAccess.isLocked("nas"))
        XCTAssertFalse(FreeAccess.isLocked("vault"))
        XCTAssertTrue(FreeAccess.isLocked("drive"))
        XCTAssertTrue(FreeAccess.allows("/tmp/file"))
    }

    func testSwitchingIsOnceADay() {
        XCTAssertNoThrow(try FreeAccess.choose("nas").get())
        XCTAssertThrowsError(try FreeAccess.choose("drive").get())
        now.addTimeInterval(2 * 24 * 3600)
        XCTAssertNoThrow(try FreeAccess.choose("drive").get())
        XCTAssertTrue(FreeAccess.isLocked("nas"))
    }

    func testCopyJobsAreRefusedButSavingToTheDeviceIsNot() {
        XCTAssertNoThrow(try FreeAccess.choose("nas").get())
        XCTAssertNoThrow(try FreeAccess.requireTransfer(from: "nas:a", to: "/tmp/a"))
        XCTAssertNoThrow(try FreeAccess.requireTransfer(from: "nas:a", to: "nas:b"))
        XCTAssertThrowsError(try FreeAccess.requireTransfer(from: "/tmp/a", to: "nas:a"))
        XCTAssertNil(FreeAccess.refusal(endpoint: "operations/list?fs=nas:&remote="))
        XCTAssertNotNil(FreeAccess.refusal(endpoint: "operations/list?fs=drive:&remote="))
        XCTAssertNotNil(FreeAccess.refusal(endpoint: "sync/bisync"))
        XCTAssertNotNil(FreeAccess.refusal(endpoint: "core/command"))
    }

    func testASaveFromThisDeviceAndOldVersionsStayInTheFreeLocation() {
        XCTAssertNoThrow(try FreeAccess.choose("nas").get())
        XCTAssertTrue(FreeAccess.allows("nas,versions:dir"))
        XCTAssertFalse(FreeAccess.allows("drive,versions:dir"))
        XCTAssertFalse(FreeAccess.allows("nas,host=elsewhere:dir"))
        XCTAssertFalse(FreeAccess.allows("nas,host=elsewhere,versions:dir"))
    }

    func testPowerToolsNeedAPlanInTheFreeLocationToo() {
        XCTAssertNoThrow(try FreeAccess.choose("nas").get())
        for tool in FreeTierRules.PowerTool.allCases {
            XCTAssertFalse(FreeAccess.allows(tool: tool), tool.rawValue)
        }
        XCTAssertEqual(FreeAccess.refusal(endpoint: "operations/publiclink",
                                          json: Data(#"{"fs":"nas:","remote":"a"}"#.utf8))?.feature, .tools)
        XCTAssertNil(FreeAccess.refusal(endpoint: "operations/publiclink",
                                        json: Data(#"{"fs":"nas:","remote":"a","unlink":true}"#.utf8)),
                     "removing a link stays free")
        XCTAssertNil(FreeAccess.refusal(endpoint: "operations/list?fs=nas:&remote="), "browsing stays free")
        XCTAssertNil(FreeAccess.refusal(endpoint: "serve/start", json: Data(#"{"fs":"nas:"}"#.utf8)),
                     "the app's own media servers are not refused here")

        use(twoAccounts, free: false)
        for tool in FreeTierRules.PowerTool.allCases {
            XCTAssertTrue(FreeAccess.allows(tool: tool), tool.rawValue)
        }
    }

    func testThePaidLabelIsThereOnlyWithoutAPlan() {
        FreeAccess.setPlan(isFree: true)
        XCTAssertNotNil(defaults.string(forKey: FreeAccess.paidLabelKey))
        FreeAccess.setPlan(isFree: false)
        XCTAssertNil(defaults.string(forKey: FreeAccess.paidLabelKey))
    }

    func testAPlanEndingAsksWhichLocationStaysOpen() {
        use(twoAccounts, free: false)
        FreeAccess.setPlan(isFree: false)
        FreeAccess.setPlan(isFree: true)
        XCTAssertTrue(FreeAccess.needsChoice)
        XCTAssertNoThrow(try FreeAccess.choose("drive").get())
        XCTAssertFalse(FreeAccess.needsChoice)
    }

    func testARecentConfirmationOutlastsAFlicker() {
        XCTAssertTrue(FreeAccess.planConfirmed(flag: true, lastActive: nil, now: now))
        XCTAssertTrue(FreeAccess.planConfirmed(flag: false, lastActive: now.addingTimeInterval(-60), now: now))
        XCTAssertFalse(FreeAccess.planConfirmed(flag: nil, lastActive: nil, now: now))
        XCTAssertFalse(FreeAccess.planConfirmed(
            flag: false, lastActive: now.addingTimeInterval(-FreeAccess.confirmationGrace - 1), now: now))
        XCTAssertFalse(FreeAccess.planConfirmed(flag: false, lastActive: now.addingTimeInterval(120), now: now))
    }

    func testTheExtensionsReadTheKeyTheSubscriptionManagerWrites() {
        XCTAssertEqual(FreeAccess.lastActiveKey, SubscriptionRules.lastActiveKey)
    }
}
