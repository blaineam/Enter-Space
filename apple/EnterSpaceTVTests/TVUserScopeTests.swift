import XCTest
@testable import EnterSpaceTV

final class TVUserScopeTests: XCTestCase {
    func testMatchingTokenKeeps() {
        XCTAssertEqual(TVUserScope.decide(stamp: "a", userToken: "a"), .keep)
    }

    func testDifferentUsersTokenWipes() {
        XCTAssertEqual(TVUserScope.decide(stamp: "moms", userToken: "dads"), .wipeAndStamp)
    }

    func testMissingStampOrTokenWipes() {
        XCTAssertEqual(TVUserScope.decide(stamp: nil, userToken: "a"), .wipeAndStamp)
        XCTAssertEqual(TVUserScope.decide(stamp: "a", userToken: nil), .wipeAndStamp)
        XCTAssertEqual(TVUserScope.decide(stamp: nil, userToken: nil), .wipeAndStamp)
    }

    /// End to end against a temp dir: user A stamps, user B (own defaults)
    /// wipes A's conf, A coming back wipes B's.
    func testSwitchingUsersWipesForeignConf() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("tvscope-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        RcloneWorkingConfig.testDirectory = dir
        defer { RcloneWorkingConfig.testDirectory = nil; try? FileManager.default.removeItem(at: dir) }

        let a = UserDefaults(suiteName: "tvscope-a-\(UUID().uuidString)")!
        let b = UserDefaults(suiteName: "tvscope-b-\(UUID().uuidString)")!
        let conf = dir.appendingPathComponent("rclone.conf")

        XCTAssertEqual(TVUserScope.enforceAtLaunch(defaults: a), .wipeAndStamp)
        try "[a]\n".write(to: conf, atomically: true, encoding: .utf8)
        XCTAssertEqual(TVUserScope.enforceAtLaunch(defaults: a), .keep)
        XCTAssertTrue(FileManager.default.fileExists(atPath: conf.path))

        XCTAssertEqual(TVUserScope.enforceAtLaunch(defaults: b), .wipeAndStamp)
        XCTAssertFalse(FileManager.default.fileExists(atPath: conf.path))

        try "[b]\n".write(to: conf, atomically: true, encoding: .utf8)
        XCTAssertEqual(TVUserScope.enforceAtLaunch(defaults: a), .wipeAndStamp)
        XCTAssertFalse(FileManager.default.fileExists(atPath: conf.path))
    }
}
