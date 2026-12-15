//
//  EncryptedSQLiteStoreTests.swift
//  EnterSpaceTests
//
//  EncryptedSQLiteStore holds the app's encrypted local caches (media index,
//  backup catalog, offline files…). The properties that matter:
//    - records written under one open decrypt after a reopen with the same
//      stable KEK (otherwise every relaunch wipes the cache),
//    - a wrong KEK FAILS CLOSED without deleting the file (a transient
//      keychain miss must not destroy the data),
//    - a DB wrapped under a legacy rolling password migrates to the stable KEK
//      in place, keeping every existing record readable,
//    - ciphertext is authenticated (tamper → nil, never garbage).
//
//  Hermetic: every store lives in a temp dir and uses explicit KEK strings,
//  never the real Keychain / App Group.
//

import XCTest
import SQLite3
@testable import EnterSpace

final class EncryptedSQLiteStoreTests: XCTestCase {

    private var dir: URL!
    private let schema = "CREATE TABLE IF NOT EXISTS items (id TEXT PRIMARY KEY, blob BLOB);"

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("encsqlite-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: dir)
    }

    private func open(_ name: String = "db.sqlite", stable: String, legacy: [String] = []) throws -> EncryptedSQLiteStore {
        try EncryptedSQLiteStore(at: dir.appendingPathComponent(name), schema: schema,
                                 kekSource: .stableWithLegacyFallback(stable: stable, legacy: { legacy }))
    }

    private func put(_ store: EncryptedSQLiteStore, _ id: String, _ blob: Data) {
        var stmt: OpaquePointer?
        XCTAssertEqual(sqlite3_prepare_v2(store.handleForTesting, "INSERT OR REPLACE INTO items(id, blob) VALUES (?, ?)", -1, &stmt, nil), SQLITE_OK)
        sqlite3_bind_text(stmt, 1, id, -1, ENC_SQLITE_TRANSIENT)
        _ = blob.withUnsafeBytes { sqlite3_bind_blob(stmt, 2, $0.baseAddress, Int32($0.count), ENC_SQLITE_TRANSIENT) }
        XCTAssertEqual(sqlite3_step(stmt), SQLITE_DONE)
        sqlite3_finalize(stmt)
    }

    private func get(_ store: EncryptedSQLiteStore, _ id: String) -> Data? {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(store.handleForTesting, "SELECT blob FROM items WHERE id = ?", -1, &stmt, nil) == SQLITE_OK else { return nil }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, id, -1, ENC_SQLITE_TRANSIENT)
        guard sqlite3_step(stmt) == SQLITE_ROW, let p = sqlite3_column_blob(stmt, 0) else { return nil }
        return Data(bytes: p, count: Int(sqlite3_column_bytes(stmt, 0)))
    }

    func testRoundTripAndCiphertextIsNotPlaintext() throws {
        let store = try open(stable: "kek-A")
        let secret = Data("/Users/me/Taxes/2025.pdf".utf8)
        let sealed = try XCTUnwrap(store.encrypt(secret))
        XCTAssertNil(sealed.range(of: secret), "plaintext must not appear in the sealed blob")
        XCTAssertEqual(sealed.count, secret.count + 12 + 16, "AES-GCM combined = nonce + ct + tag")
        XCTAssertEqual(store.decrypt(sealed), secret)
        XCTAssertNotEqual(store.encrypt(secret), sealed, "fresh nonce per encryption")
    }

    func testRecordsSurviveReopenWithSameStableKEK() throws {
        var store: EncryptedSQLiteStore? = try open(stable: "kek-A")
        put(store!, "a", try XCTUnwrap(store!.encrypt(Data("hello".utf8))))
        store!.close()
        store = nil

        let reopened = try open(stable: "kek-A")
        let blob = try XCTUnwrap(get(reopened, "a"))
        XCTAssertEqual(reopened.decrypt(blob), Data("hello".utf8))
    }

    func testWrongStableKEKFailsClosedAndPreservesFile() throws {
        var store: EncryptedSQLiteStore? = try open(stable: "kek-A")
        put(store!, "a", try XCTUnwrap(store!.encrypt(Data("keep me".utf8))))
        store!.close(); store = nil

        XCTAssertThrowsError(try open(stable: "kek-WRONG")) { err in
            guard case EncryptedSQLiteError.dekUnwrapFailed = err else {
                return XCTFail("expected dekUnwrapFailed, got \(err)")
            }
        }
        // The failed open must not have destroyed or rewrapped anything.
        let again = try open(stable: "kek-A")
        XCTAssertEqual(again.decrypt(try XCTUnwrap(get(again, "a"))), Data("keep me".utf8))
    }

    func testLegacyPasswordMigratesToStableKEKInPlace() throws {
        // An old build wrapped the DEK under the rolling app password.
        var legacyStore: EncryptedSQLiteStore? = try open(stable: "old-rolling-pw")
        put(legacyStore!, "a", try XCTUnwrap(legacyStore!.encrypt(Data("old record".utf8))))
        legacyStore!.close(); legacyStore = nil

        // New build: stable KEK differs; legacy list contains the old password.
        var migrated: EncryptedSQLiteStore? = try open(stable: "stable-new", legacy: ["", "nope", "old-rolling-pw"])
        XCTAssertEqual(migrated!.decrypt(try XCTUnwrap(get(migrated!, "a"))), Data("old record".utf8))
        migrated!.close(); migrated = nil

        // After migration the stable KEK alone opens it (fast path), no legacy needed.
        let fast = try open(stable: "stable-new", legacy: [])
        XCTAssertEqual(fast.decrypt(try XCTUnwrap(get(fast, "a"))), Data("old record".utf8))
    }

    func testTamperedCiphertextIsRejected() throws {
        let store = try open(stable: "kek-A")
        var sealed = try XCTUnwrap(store.encrypt(Data("payload".utf8)))
        sealed[sealed.count / 2] ^= 0x01
        XCTAssertNil(store.decrypt(sealed))
        XCTAssertNil(store.decrypt(Data([1, 2, 3])), "short garbage must not decode")
    }

    func testDifferentStoresHaveIndependentDEKs() throws {
        let a = try open("a.sqlite", stable: "same-kek")
        let b = try open("b.sqlite", stable: "same-kek")
        let sealed = try XCTUnwrap(a.encrypt(Data("x".utf8)))
        XCTAssertNil(b.decrypt(sealed), "each DB gets its own random DEK")
    }

    func testEphemeralStoreCannotBeReopened() throws {
        let url = dir.appendingPathComponent("eph.sqlite")
        let eph = try EncryptedSQLiteStore(at: url, schema: schema, kekSource: .ephemeral)
        let sealed = try XCTUnwrap(eph.encrypt(Data("scan".utf8)))
        eph.close()
        let eph2 = try EncryptedSQLiteStore(at: url, schema: schema, kekSource: .ephemeral)
        XCTAssertNil(eph2.decrypt(sealed), "ephemeral DEK is never persisted")
    }
}
