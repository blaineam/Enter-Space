//
//  BcryptHtpasswdTests.swift
//  EnterSpaceTests
//
//  Every loopback request the app makes to its own rclone RC/serve server is
//  authenticated against an htpasswd file written by `updateHtpasswdFile`
//  using the vendored swift-bcrypt. If the hash format drifted from what
//  rclone's Go bcrypt accepts, every RC call would 401.
//
//  The $2a vectors are OpenWall crypt_blowfish fixtures; the $2b vectors were
//  produced with PHP's crypt() (libxcrypt) for this file.
//

import XCTest
@testable import EnterSpace

final class BcryptHtpasswdTests: XCTestCase {

    private var dir: URL!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("htpasswd-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: dir)
    }

    // MARK: - Known-answer vectors

    func testVerifiesOpenWall2aVectors() throws {
        XCTAssertTrue(try Bcrypt.verify(password: "U*U", hash: "$2a$05$CCCCCCCCCCCCCCCCCCCCC.E5YPO9kmyuRGyh0XouQYb4YMJKvyOeW"))
        XCTAssertTrue(try Bcrypt.verify(password: "U*U*", hash: "$2a$05$CCCCCCCCCCCCCCCCCCCCC.VGOzA784oUp/Z0DY336zx7pLYAy0lwK"))
        XCTAssertTrue(try Bcrypt.verify(password: "U*U*U", hash: "$2a$05$XXXXXXXXXXXXXXXXXXXXXOAcXxm9kjPGEMsLznoKqmqw7tc8WCx4a"))
    }

    func testVerifiesExternally2bVectors() throws {
        XCTAssertTrue(try Bcrypt.verify(password: "correct horse battery staple",
                                        hash: "$2b$04$abcdefghijklmnopqrstuu7EJV7kdjBBQxyb0HjTh9KS7.Lah/6CG"))
        XCTAssertTrue(try Bcrypt.verify(password: "pässwörd",
                                        hash: "$2b$06$0123456789abcdefghijkeu.tgUN0xh788MBe8FGdt5iIDg2nLkQa"))
    }

    func testWrongPasswordFails() throws {
        XCTAssertFalse(try Bcrypt.verify(password: "U*U ", hash: "$2a$05$CCCCCCCCCCCCCCCCCCCCC.E5YPO9kmyuRGyh0XouQYb4YMJKvyOeW"))
        XCTAssertFalse(try Bcrypt.verify(password: "Correct horse battery staple",
                                         hash: "$2b$04$abcdefghijklmnopqrstuu7EJV7kdjBBQxyb0HjTh9KS7.Lah/6CG"))
    }

    func testHashIsSaltedAndVerifiable() throws {
        let a = try Bcrypt.hash(password: "s3cret", cost: 4)
        let b = try Bcrypt.hash(password: "s3cret", cost: 4)
        XCTAssertNotEqual(a, b, "fresh random salt per hash")
        XCTAssertTrue(a.hasPrefix("$2b$04$"))
        XCTAssertEqual(a.count, 60)
        XCTAssertTrue(try Bcrypt.verify(password: "s3cret", hash: a))
        XCTAssertFalse(try Bcrypt.verify(password: "s3cret!", hash: a))
    }

    /// `Rclone.htpasswdAccepts` feeds whatever is on disk after "admin:" into
    /// verify. A truncated or hand-edited file must read as "doesn't accept"
    /// (so the app rewrites it), never trap.
    func testMalformedHashIsRejectedNotTrapped() {
        for bad in ["", "x", "$2b$", "$2b$04$short", "$2z$04$abcdefghijklmnopqrstuu7EJV7kdjBBQxyb0HjTh9KS7.Lah/6CG", "$2y$04$abcdefghijklmnopqrstuu7EJV7kdjBBQxyb0HjTh9KS7.Lah/6CG",
                    "$2b$xx$abcdefghijklmnopqrstuu7EJV7kdjBBQxyb0HjTh9KS7.Lah/6CG"] {
            XCTAssertFalse((try? Bcrypt.verify(password: "pw", hash: bad)) ?? false, "accepted \(bad)")
        }
    }

    // MARK: - htpasswd file maintenance

    func testCreatesFileWithOwnerOnlyPermissionsAndVerifiableEntry() throws {
        let path = dir.appendingPathComponent(".htpasswd").path
        try updateHtpasswdFile("admin", "hunter2", path)

        let lines = try String(contentsOfFile: path, encoding: .utf8).split(separator: "\n")
        XCTAssertEqual(lines.count, 1)
        XCTAssertTrue(lines[0].hasPrefix("admin:$2b$04$"), "loopback auth uses minimum cost 4: \(lines[0])")
        let hash = String(lines[0].dropFirst("admin:".count))
        XCTAssertTrue(try Bcrypt.verify(password: "hunter2", hash: hash))

        let perms = try FileManager.default.attributesOfItem(atPath: path)[.posixPermissions] as? NSNumber
        XCTAssertEqual(perms?.intValue, 0o600)
    }

    func testUpdatesExistingUserInPlaceAndKeepsOthers() throws {
        let path = dir.appendingPathComponent(".htpasswd").path
        try "bob:$2b$04$abcdefghijklmnopqrstuu7EJV7kdjBBQxyb0HjTh9KS7.Lah/6CG\nadmin:old\n"
            .write(toFile: path, atomically: true, encoding: .utf8)

        try updateHtpasswdFile("admin", "newpass", path)

        let lines = try String(contentsOfFile: path, encoding: .utf8).split(separator: "\n").map(String.init)
        XCTAssertEqual(lines.count, 2, "no duplicate admin entry: \(lines)")
        XCTAssertEqual(lines[0], "bob:$2b$04$abcdefghijklmnopqrstuu7EJV7kdjBBQxyb0HjTh9KS7.Lah/6CG")
        XCTAssertTrue(lines[1].hasPrefix("admin:$2b$04$"))
        XCTAssertTrue(try Bcrypt.verify(password: "newpass", hash: String(lines[1].dropFirst(6))))
    }

    func testUsernamePrefixDoesNotClobberOtherUser() throws {
        let path = dir.appendingPathComponent(".htpasswd").path
        try "administrator:keepme\n".write(toFile: path, atomically: true, encoding: .utf8)
        try updateHtpasswdFile("admin", "pw", path)
        let lines = try String(contentsOfFile: path, encoding: .utf8).split(separator: "\n").map(String.init)
        XCTAssertEqual(lines.first, "administrator:keepme")
        XCTAssertEqual(lines.count, 2)
    }

    func testEmptyCredentialsThrow() {
        let path = dir.appendingPathComponent(".htpasswd").path
        XCTAssertThrowsError(try updateHtpasswdFile("", "pw", path))
        XCTAssertThrowsError(try updateHtpasswdFile("admin", "", path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: path))
    }
}
