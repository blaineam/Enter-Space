//
//  SSHKeyManagerTests.swift
//  EnterSpaceTests
//
//  SSHKeyManager's generate / import / passphrase / export / delete life
//  cycle. Key bytes go through ESKeychain, which is served from memory under
//  XCTest, so nothing reaches the owner's keychain and nothing prompts.
//  Every test deletes the keys it created (the manager is a singleton).
//

import XCTest
import CryptoKit
@testable import EnterSpace

@MainActor
final class SSHKeyManagerTests: XCTestCase {

    private let mgr = SSHKeyManager.shared
    private var created: [SSHKey] = []

    override func tearDown() {
        for key in created { try? mgr.deleteKey(key) }
        created.removeAll()
        super.tearDown()
    }

    private func name(_ hint: String = "key") -> String { "\(hint)-\(UUID().uuidString.prefix(8))" }

    @discardableResult
    private func generate(_ type: SSHKeyType = .ed25519, passphrase: String? = nil, comment: String? = nil,
                          name explicit: String? = nil) throws -> SSHKey {
        let k = try mgr.generateKey(name: explicit ?? name(), type: type, passphrase: passphrase, comment: comment)
        created.append(k)
        return k
    }

    private let pemHeader = "-----BEGIN OPENSSH PRIVATE KEY-----\nAAAAAAAAAAAAAAAAAAAAAAAA\n-----END OPENSSH PRIVATE KEY-----\n"

    // MARK: - Types

    func testKeyTypeLabelsAndWireNames() {
        XCTAssertEqual(SSHKeyType.allCases.count, 5)
        XCTAssertEqual(SSHKeyType.ed25519.displayName, "Ed25519")
        XCTAssertEqual(SSHKeyType.rsa2048.opensshKeyTypeString, "ssh-rsa")
        XCTAssertEqual(SSHKeyType.rsa4096.opensshKeyTypeString, "ssh-rsa")
        XCTAssertEqual(SSHKeyType.ecdsaP256.opensshKeyTypeString, "ecdsa-sha2-nistp256")
        XCTAssertEqual(SSHKeyType.ecdsaP384.opensshKeyTypeString, "ecdsa-sha2-nistp384")
        XCTAssertEqual(SSHKeyType.rsa4096.displayName, "RSA 4096")
        XCTAssertEqual(SSHKeyType.ecdsaP256.displayName, "ECDSA P-256")
        XCTAssertEqual(SSHKeyType.ecdsaP384.displayName, "ECDSA P-384")
        XCTAssertEqual(SSHKeyType.rsa2048.displayName, "RSA 2048")
        XCTAssertEqual(SSHKeyType.ed25519.id, "ed25519")
    }

    func testErrorDescriptionsAreAllPopulated() {
        let errors: [SSHKeyError] = [.duplicateName, .keychainStoreFailed(-1), .keychainReadFailed(-2), .keychainDeleteFailed(-3),
                                     .generationFailed("g"), .importInvalid("i"), .wrongPassphrase, .decryptFailed,
                                     .exportNotImplemented("RSA"), .keyNotFound, .keyExportNotSupported]
        for e in errors { XCTAssertFalse((e.errorDescription ?? "").isEmpty, "\(e)") }
        XCTAssertTrue(SSHKeyError.keychainStoreFailed(-25308).errorDescription!.contains("-25308"))
        XCTAssertEqual(SSHKeyError.duplicateName.errorDescription, "A key with that name already exists.")
    }

    // MARK: - Generation

    func testGenerateEveryTypeAndExportAMatchingPublicLine() throws {
        for type in [SSHKeyType.ed25519, .ecdsaP256, .ecdsaP384, .rsa2048] {
            let key = try generate(type, comment: "  me@host \n")
            XCTAssertEqual(key.keyType, type)
            XCTAssertEqual(key.comment, "me@host", "comment is trimmed")
            XCTAssertFalse(key.hasPassphrase)
            XCTAssertTrue(key.fingerprintPreview.hasPrefix("SHA256:"))
            XCTAssertEqual(key.fingerprintPreview.count, "SHA256:".count + 16)
            XCTAssertTrue(mgr.hasPublicKey(key))
            let line = try mgr.exportPublicKey(key)
            XCTAssertTrue(line.hasPrefix(type.opensshKeyTypeString + " "), line)
            XCTAssertTrue(line.hasSuffix(" me@host"), line)
        }
        XCTAssertEqual(mgr.keys.filter { k in created.contains(where: { $0.id == k.id }) }.count, 4)
    }

    func testBlankCommentIsStoredAsNil() throws {
        let key = try generate(comment: "   ")
        XCTAssertNil(key.comment)
        let line = try mgr.exportPublicKey(key)
        XCTAssertEqual(line.split(separator: " ").count, 2, "no trailing comment token")
    }

    func testNameValidation() throws {
        XCTAssertThrowsError(try mgr.generateKey(name: "   ", type: .ed25519, passphrase: nil, comment: nil))
        XCTAssertThrowsError(try mgr.generateKey(name: String(repeating: "x", count: 65), type: .ed25519, passphrase: nil, comment: nil))
        let unique = name("dup")
        try generate(name: unique)
        do {
            _ = try mgr.generateKey(name: unique.uppercased(), type: .ed25519, passphrase: nil, comment: nil)
            XCTFail("names are unique case-insensitively")
        } catch SSHKeyError.duplicateName {
        }
        do {
            _ = try mgr.importKey(name: " \(unique) ", privateKeyData: Data(pemHeader.utf8), publicKeyData: nil, passphrase: nil, comment: nil)
            XCTFail("import also checks for duplicates")
        } catch SSHKeyError.duplicateName {
        }
    }

    // MARK: - Passphrase

    func testPassphraseProtectsThePrivateBytes() throws {
        let key = try generate(passphrase: "correct horse")
        XCTAssertTrue(key.hasPassphrase)
        XCTAssertNil(mgr.getPrivateKey(key, passphrase: nil), "a protected key needs its passphrase")
        XCTAssertNil(mgr.getPrivateKey(key, passphrase: ""))
        XCTAssertNil(mgr.getPrivateKey(key, passphrase: "wrong"))
        let right = try XCTUnwrap(mgr.getPrivateKey(key, passphrase: "correct horse"))
        XCTAssertEqual(right.count, 32, "Ed25519 raw seed")
        let plain = try generate()
        XCTAssertEqual(mgr.getPrivateKey(plain, passphrase: nil)?.count, 32)
        XCTAssertEqual(mgr.getPrivateKey(plain, passphrase: "ignored")?.count, 32)
    }

    // MARK: - Import + export

    func testImportRoundTripsAndExportsThePEMVerbatim() throws {
        let pub = Data("ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIExample imported@laptop".utf8)
        let key = try mgr.importKey(name: name("imp"), privateKeyData: Data(pemHeader.utf8), publicKeyData: pub,
                                    passphrase: nil, comment: " from laptop ")
        created.append(key)
        XCTAssertEqual(key.keyType, .ed25519, "inferred from the .pub text")
        XCTAssertEqual(key.comment, "from laptop")
        XCTAssertTrue(key.fingerprintPreview.hasPrefix("SHA256:"))
        XCTAssertEqual(try mgr.exportPrivateKey(key, passphrase: nil), pemHeader)
        XCTAssertTrue(mgr.hasPublicKey(key))
    }

    func testImportInfersTypeFromPublicKeyPrefix() throws {
        let cases: [(String, SSHKeyType)] = [("ssh-rsa AAAA", .rsa2048), ("ecdsa-sha2-nistp256 AAAA", .ecdsaP256),
                                              ("ecdsa-sha2-nistp384 AAAA", .ecdsaP384), ("mystery AAAA", .ed25519)]
        for (text, expected) in cases {
            let key = try mgr.importKey(name: name("inf"), privateKeyData: Data(pemHeader.utf8), publicKeyData: Data(text.utf8),
                                        passphrase: nil, comment: nil)
            created.append(key)
            XCTAssertEqual(key.keyType, expected, text)
        }
    }

    func testImportWithoutAPublicKeyHasNoPublicExport() throws {
        let key = try mgr.importKey(name: name("nopub"), privateKeyData: Data(pemHeader.utf8), publicKeyData: nil,
                                    passphrase: nil, comment: nil)
        created.append(key)
        XCTAssertEqual(key.fingerprintPreview, "imported")
        XCTAssertFalse(mgr.hasPublicKey(key))
        XCTAssertThrowsError(try mgr.exportPublicKey(key)) { error in
            guard case SSHKeyError.keyNotFound = error else { return XCTFail("\(error)") }
        }
    }

    func testImportRejectsBadMaterial() {
        func importing(_ data: Data, pub: Data? = nil) -> Error? {
            do { _ = try mgr.importKey(name: name("bad"), privateKeyData: data, publicKeyData: pub, passphrase: nil, comment: nil); return nil }
            catch { return error }
        }
        XCTAssertNotNil(importing(Data("tiny".utf8)))
        XCTAssertNotNil(importing(Data(repeating: 65, count: 70_000)), "implausibly large")
        XCTAssertNotNil(importing(Data("this is a long line of text that is not a key at all".utf8)))
        XCTAssertNotNil(importing(Data([0xFF, 0xFE, 0xFD, 0xFC] + [UInt8](repeating: 0xFF, count: 40))), "not UTF-8")
        XCTAssertNotNil(importing(Data(pemHeader.utf8), pub: Data(repeating: 65, count: 70_000)))
    }

    func testImportAcceptsEveryCommonPEMHeader() throws {
        for header in ["-----BEGIN RSA PRIVATE KEY-----", "-----BEGIN EC PRIVATE KEY-----",
                       "-----BEGIN PRIVATE KEY-----", "-----BEGIN ENCRYPTED PRIVATE KEY-----"] {
            let key = try mgr.importKey(name: name("pem"), privateKeyData: Data("\(header)\nQUJDREVGR0hJSktMTU5PUA==\n".utf8),
                                        publicKeyData: nil, passphrase: nil, comment: nil)
            created.append(key)
        }
    }

    func testImportedKeyWithPassphraseEncryptsTheBlobButExportNeedsThePassphrase() throws {
        let key = try mgr.importKey(name: name("pp"), privateKeyData: Data(pemHeader.utf8), publicKeyData: nil,
                                    passphrase: "pw", comment: nil)
        created.append(key)
        XCTAssertTrue(key.hasPassphrase)
        XCTAssertThrowsError(try mgr.exportPrivateKey(key, passphrase: "nope"))
        XCTAssertEqual(try mgr.exportPrivateKey(key, passphrase: "pw"), pemHeader)
    }

    func testGeneratedKeysCannotExportAPEM() throws {
        let key = try generate()
        XCTAssertThrowsError(try mgr.exportPrivateKey(key, passphrase: nil)) { error in
            guard case SSHKeyError.keyExportNotSupported = error else { return XCTFail("\(error)") }
        }
    }

    // MARK: - Delete + reload

    func testDeleteRemovesKeyBytesAndMetadata() throws {
        let key = try generate()
        XCTAssertTrue(mgr.keys.contains(where: { $0.id == key.id }))
        try mgr.deleteKey(key)
        created.removeAll { $0.id == key.id }
        XCTAssertFalse(mgr.keys.contains(where: { $0.id == key.id }))
        XCTAssertNil(mgr.getPrivateKey(key, passphrase: nil))
        XCTAssertFalse(mgr.hasPublicKey(key))
        XCTAssertThrowsError(try mgr.exportPublicKey(key))
    }

    func testReloadFromKeychainRestoresPersistedMetadata() throws {
        let key = try generate()
        mgr.reloadFromKeychain()
        XCTAssertTrue(mgr.keys.contains(where: { $0.id == key.id && $0.name == key.name }))
    }

    func testMetadataIsCodableAndHashable() throws {
        let key = SSHKey(name: "n", keyType: .rsa4096, createdDate: Date(timeIntervalSince1970: 5), comment: nil,
                         hasPassphrase: true, fingerprintPreview: "SHA256:abc")
        let back = try JSONDecoder().decode(SSHKey.self, from: JSONEncoder().encode(key))
        XCTAssertEqual(back, key)
        XCTAssertEqual(Set([key, back]).count, 1)
    }

    // MARK: - Passphrase KDF (versioned blob)

    func testNewBlobIsVersionedAndRoundTrips() throws {
        let secret = Data("private-key-bytes".utf8)
        let blob = try SSHKeyManager.encryptBlob(secret, passphrase: "pw", iterations: 1_000)
        XCTAssertEqual(blob.prefix(4), SSHKeyManager.blobMagic)
        XCTAssertEqual(SSHKeyManager.decryptBlob(blob, passphrase: "pw"), secret)
        XCTAssertNil(SSHKeyManager.decryptBlob(blob, passphrase: "wrong"))
    }

    func testBlobsUseRandomSalt() throws {
        let secret = Data("x".utf8)
        let a = try SSHKeyManager.encryptBlob(secret, passphrase: "pw", iterations: 1_000)
        let b = try SSHKeyManager.encryptBlob(secret, passphrase: "pw", iterations: 1_000)
        XCTAssertNotEqual(a, b)
    }

    func testLegacyBlobStillDecrypts() throws {
        let secret = Data("legacy-key".utf8)
        let legacy = Self.legacyBlob(secret, passphrase: "old")
        XCTAssertEqual(SSHKeyManager.decryptBlob(legacy, passphrase: "old"), secret)
        XCTAssertNil(SSHKeyManager.decryptBlob(legacy, passphrase: "nope"))
    }

    private static func legacyBlob(_ bytes: Data, passphrase: String) -> Data {
        let key = SymmetricKey(data: SHA256.hash(data: Data((passphrase + "enter-space-ssh-key-v1").utf8)))
        return try! AES.GCM.seal(bytes, using: key).combined!
    }

    func testLegacyBlobBecomesV2AfterOneUnlockAndWrongPassphraseChangesNothing() throws {
        let key = try mgr.generateKey(name: "legacy-upgrade-\(UUID().uuidString.prefix(6))",
                                      type: .ed25519, passphrase: "pw", comment: nil)
        defer { try? mgr.deleteKey(key) }
        let plain = try XCTUnwrap(mgr.getPrivateKey(key, passphrase: "pw"))
        let legacy = Self.legacyBlob(plain, passphrase: "pw")
        try mgr.debugSetStoredPrivate(key, legacy)

        XCTAssertNil(mgr.getPrivateKey(key, passphrase: "wrong"))
        XCTAssertEqual(mgr.debugStoredPrivate(key), legacy, "wrong passphrase must not touch the stored blob")

        XCTAssertEqual(mgr.getPrivateKey(key, passphrase: "pw"), plain)
        let after = try XCTUnwrap(mgr.debugStoredPrivate(key))
        XCTAssertEqual(after.prefix(4), SSHKeyManager.blobMagic)
        XCTAssertEqual(mgr.getPrivateKey(key, passphrase: "pw"), plain)
    }

    func testDefaultIterationCountIsStrong() {
        XCTAssertGreaterThanOrEqual(SSHKeyManager.pbkdf2Iterations, 600_000)
    }

    func testTamperedBlobFails() throws {
        var blob = try SSHKeyManager.encryptBlob(Data("x".utf8), passphrase: "pw", iterations: 1_000)
        blob[blob.count - 1] ^= 0xFF
        XCTAssertNil(SSHKeyManager.decryptBlob(blob, passphrase: "pw"))
    }
}
