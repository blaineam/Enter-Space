//
//  RcloneSharedPasswordTests.swift
//  EnterSpaceTests
//
//  The RC server's shared password: minted once, kept for a day, rolled when it
//  expires, never rolled on the strength of a keychain read that was REFUSED,
//  and mirrored into the htpasswd file the server checks. Everything runs on
//  an in-memory keychain, a throwaway defaults suite and a temp htpasswd — the
//  user's keychain item, App Group and the production server's file are never
//  touched.
//

import XCTest
@testable import EnterSpace

final class RcloneSharedPasswordTests: XCTestCase {

    private var box: ConfigSandbox!
    private var htpasswd: URL!
    private var rclone: Rclone { Rclone.getInstance() }

    override func setUpWithError() throws {
        try super.setUpWithError()
        box = try ConfigSandbox()
        htpasswd = box.dir.appendingPathComponent(".htpasswd")
        Rclone.testHtpasswdURL = htpasswd
    }

    override func tearDownWithError() throws {
        Rclone.testHtpasswdURL = nil
        box.uninstall()
        try super.tearDownWithError()
    }

    private func htpasswdText() -> String { (try? String(contentsOf: htpasswd, encoding: .utf8)) ?? "" }

    private func htpasswdAccepts(_ password: String) -> Bool {
        let user = defaultUser
        guard let line = htpasswdText().components(separatedBy: .newlines).first(where: { $0.hasPrefix("\(user):") }) else {
            return false
        }
        return (try? Bcrypt.verify(password: password, hash: String(line.dropFirst(user.count + 1)))) ?? false
    }

    private var stored: String? { box.keychain.string(KeychainManager.sharedPasswordKey) }

    func testTheFirstCallMintsAPasswordAndEveryStoreHoldsIt() {
        let rolled = expectation(forNotification: Notification.Name("EnterSpacePasswordRolled"), object: nil) { note in
            (note.userInfo?["oldPassword"] as? String) == ""
        }
        let password = rclone.getOrGenerateSharedPassword()
        wait(for: [rolled], timeout: 5)

        XCTAssertEqual(password.count, 16)
        XCTAssertEqual(stored, password, "the keychain is the source of truth")
        XCTAssertNotNil(Double(box.keychain.string(KeychainManager.passwordLastRolledKey) ?? ""), "the roll time is recorded")
        XCTAssertTrue(htpasswdAccepts(password), "the server's file accepts exactly this password")
        XCTAssertFalse(htpasswdAccepts(password + "x"))
        XCTAssertEqual(rclone.sharedPassword, password)
    }

    func testAFreshPasswordIsKeptAndTheHtpasswdIsRepairedAroundIt() throws {
        let password = rclone.getOrGenerateSharedPassword()

        XCTAssertEqual(rclone.getOrGenerateSharedPassword(), password, "inside the day: unchanged")

        // Missing file → recreated.
        try FileManager.default.removeItem(at: htpasswd)
        XCTAssertEqual(rclone.getOrGenerateSharedPassword(), password)
        XCTAssertTrue(htpasswdAccepts(password))

        // A file for some other user → the server's user is added back.
        try "someone:$2y$04$abcdefghijklmnopqrstuuabcdefghijklmnopqrstuvwxyz0123\n"
            .write(to: htpasswd, atomically: true, encoding: .utf8)
        XCTAssertEqual(rclone.getOrGenerateSharedPassword(), password)
        XCTAssertTrue(htpasswdAccepts(password))

        // The right user under a stale password (a roll the keychain refused to
        // persist leaves this behind) → rewritten to match the stored one.
        let stale = try Bcrypt.hash(password: "old-password", cost: 4)
        try "\(defaultUser):\(stale)\n".write(to: htpasswd, atomically: true, encoding: .utf8)
        XCTAssertFalse(htpasswdAccepts(password))
        XCTAssertEqual(rclone.getOrGenerateSharedPassword(), password)
        XCTAssertTrue(htpasswdAccepts(password))

        // A legacy cost-10 hash of the right password → rehashed at cost 4.
        let legacy = try Bcrypt.hash(password: password, cost: 10)
        try "\(defaultUser):\(legacy)\n".write(to: htpasswd, atomically: true, encoding: .utf8)
        XCTAssertFalse(htpasswdText().contains("$04$"))
        XCTAssertEqual(rclone.getOrGenerateSharedPassword(), password)
        XCTAssertTrue(htpasswdText().contains("$04$"), htpasswdText())
        XCTAssertTrue(htpasswdAccepts(password))
    }

    func testAnExpiredPasswordIsRolledAndTheOldOneKeptInHistory() {
        let first = rclone.getOrGenerateSharedPassword()
        _ = box.keychain.write(Data(String(Date().timeIntervalSince1970 - 25 * 3600).utf8),
                           KeychainManager.passwordLastRolledKey, .shared)

        let rolled = expectation(forNotification: Notification.Name("EnterSpacePasswordRolled"), object: nil) { note in
            (note.userInfo?["oldPassword"] as? String) == first
        }
        let second = rclone.getOrGenerateSharedPassword()
        wait(for: [rolled], timeout: 5)

        XCTAssertNotEqual(second, first)
        XCTAssertEqual(second.count, 16)
        XCTAssertEqual(stored, second)
        XCTAssertTrue(KeychainManager.shared.passwordHistory().contains(first), "the old password is kept for decrypting old caches")
        XCTAssertTrue(htpasswdAccepts(second))
        XCTAssertFalse(htpasswdAccepts(first))
    }

    func testAPasswordWithNoRollTimeIsTreatedAsExpired() {
        let first = rclone.getOrGenerateSharedPassword()
        box.keychain.remove(KeychainManager.passwordLastRolledKey, .shared)
        SharedData.defaultsGroup?.removeObject(forKey: "enter-space-password-last-rolled")
        XCTAssertNotEqual(rclone.getOrGenerateSharedPassword(), first)
    }

    func testALegacyRollTimeInDefaultsIsMigratedIntoTheKeychain() {
        let first = rclone.getOrGenerateSharedPassword()
        box.keychain.remove(KeychainManager.passwordLastRolledKey, .shared)
        let recent = Date().timeIntervalSince1970 - 3600
        SharedData.defaultsGroup?.set(recent, forKey: "enter-space-password-last-rolled")

        XCTAssertEqual(rclone.getOrGenerateSharedPassword(), first, "an hour-old legacy timestamp is still fresh")
        XCTAssertEqual(Double(box.keychain.string(KeychainManager.passwordLastRolledKey) ?? ""), recent,
                       "…and now lives in the keychain")
    }

    func testARefusedKeychainReadNeverRollsThePassword() {
        let first = rclone.getOrGenerateSharedPassword()
        box.keychain.refuseReads = true

        // The timestamp read is refused: that is not "expired" — keep what we have.
        XCTAssertEqual(rclone.getOrGenerateSharedPassword(), first)
        box.keychain.refuseReads = false
        XCTAssertEqual(stored, first, "nothing was rewritten while the keychain was locked")
    }

    func testALockedKeychainWithNothingLoadedYieldsNoPasswordAndMintsNothing() {
        box.keychain.refuseReads = true
        XCTAssertEqual(rclone.getOrGenerateSharedPassword(), "")
        box.keychain.refuseReads = false
        XCTAssertNil(stored, "an unanswered question is not an absent password")
        XCTAssertFalse(FileManager.default.fileExists(atPath: htpasswd.path))
    }

    func testARollTheKeychainCannotStoreKeepsTheCurrentPassword() {
        let first = rclone.getOrGenerateSharedPassword()
        // Expire it, then refuse writes by making the test store a no-op writer.
        _ = box.keychain.write(Data(String(Date().timeIntervalSince1970 - 25 * 3600).utf8),
                           KeychainManager.passwordLastRolledKey, .shared)
        box.keychain.refuseWrites = true
        defer { box.keychain.refuseWrites = false }
        XCTAssertEqual(rclone.getOrGenerateSharedPassword(), first, "a rotation that cannot persist is not applied")
        XCTAssertTrue(htpasswdAccepts(first))
    }
}
