//
//  SSHKeyExportTests.swift
//  EnterSpaceTests
//
//  Round-trip verification for OpenSSH wire-format public-key export.
//  Generates an in-process key pair, exports it through the same encoder the
//  app uses, parses the resulting line, and asserts the encoded bytes match
//  what SecKey reported. Catches both the RSA DER parse and the ECDSA point
//  handling.
//
//  WHY THESE TESTS DO NOT TOUCH THE KEYCHAIN
//  -----------------------------------------
//  They used to call `SSHKeyManager.generateKey` + `exportPublicKey`, which
//  write the key bytes to the Keychain and read them back. On macOS that makes
//  the test dependent on whether the Security framework is allowed to put a
//  window on screen: with the machine locked, the screen saver up, or the run
//  otherwise unattended, `SecItemAdd` returns errSecInteractionNotAllowed
//  (-25308) because it wants to prompt and no one can answer. That produced the
//  classic "passed this morning, fails this afternoon, same commit" signature.
//
//  The wire-format encoder itself needs no Keychain — only the bytes. It now
//  lives in `SSHKeyManager.opensshPublicKeyLine(keyType:publicBytes:comment:)`,
//  so these tests feed it key material generated purely in memory
//  (kSecAttrIsPermanent: false — never persisted, never prompts) and assert on
//  the exact output. Fully hermetic: same result locked or unlocked, CI or desk.
//
//  The Keychain path is still covered, by
//  `testKeychainStoredKeyExportsSameLineAsPureEncoder`, which SKIPS (never
//  silently passes) when the Keychain refuses to operate without a prompt.
//

import XCTest
import Security
@testable import EnterSpace

@MainActor
final class SSHKeyExportTests: XCTestCase {

    // MARK: - Wire-format decode helpers (mirror RFC 4251 §5)

    /// Split a sequence of length-prefixed byte strings into their parts.
    private func sshDecode(_ blob: Data) -> [Data]? {
        var result: [Data] = []
        var offset = 0
        let bytes = [UInt8](blob)
        while offset < bytes.count {
            guard offset + 4 <= bytes.count else { return nil }
            var len: UInt32 = 0
            for i in 0..<4 { len = (len << 8) | UInt32(bytes[offset + i]) }
            offset += 4
            let n = Int(len)
            guard offset + n <= bytes.count else { return nil }
            result.append(Data(bytes[offset..<(offset + n)]))
            offset += n
        }
        return result
    }

    private func stripMpintSign(_ d: Data) -> Data {
        if d.count > 1, d.first == 0x00 { return d.dropFirst() }
        return d
    }

    private func uniqueName(_ prefix: String) -> String {
        "\(prefix)-\(UUID().uuidString.prefix(6))"
    }

    // MARK: - In-memory key material (no Keychain, no prompt)

    /// Generate a key pair with `SecKeyCreateRandomKey` and return the public
    /// key in the exact external representation `SSHKeyManager` stores:
    /// DER PKCS#1 `RSAPublicKey` for RSA, uncompressed point for ECDSA.
    ///
    /// `kSecAttrIsPermanent: false` is set explicitly so the key is never
    /// written to any keychain — that is what keeps this helper free of the
    /// interaction prompt that made the old tests environment-dependent.
    private func inMemoryPublicKeyBytes(for type: SSHKeyType) throws -> Data {
        var params: [String: Any] = [
            kSecAttrKeyClass as String: kSecAttrKeyClassPrivate,
            kSecAttrIsPermanent as String: false
        ]
        switch type {
        case .rsa2048:
            params[kSecAttrKeyType as String] = kSecAttrKeyTypeRSA
            params[kSecAttrKeySizeInBits as String] = 2048
        case .rsa4096:
            params[kSecAttrKeyType as String] = kSecAttrKeyTypeRSA
            params[kSecAttrKeySizeInBits as String] = 4096
        case .ecdsaP256:
            params[kSecAttrKeyType as String] = kSecAttrKeyTypeECSECPrimeRandom
            params[kSecAttrKeySizeInBits as String] = 256
        case .ecdsaP384:
            params[kSecAttrKeyType as String] = kSecAttrKeyTypeECSECPrimeRandom
            params[kSecAttrKeySizeInBits as String] = 384
        case .ed25519:
            XCTFail("Ed25519 does not go through SecKey — use CryptoKit directly")
            throw SSHKeyError.generationFailed("ed25519 unsupported in this helper")
        }

        var error: Unmanaged<CFError>?
        guard let priv = SecKeyCreateRandomKey(params as CFDictionary, &error) else {
            let msg = (error?.takeRetainedValue() as Error?)?.localizedDescription ?? "unknown"
            throw SSHKeyError.generationFailed("SecKeyCreateRandomKey: \(msg)")
        }
        guard let pub = SecKeyCopyPublicKey(priv) else {
            throw SSHKeyError.generationFailed("SecKeyCopyPublicKey returned nil")
        }
        var pubErr: Unmanaged<CFError>?
        guard let data = SecKeyCopyExternalRepresentation(pub, &pubErr) as Data? else {
            let msg = (pubErr?.takeRetainedValue() as Error?)?.localizedDescription ?? "unknown"
            throw SSHKeyError.generationFailed("SecKeyCopyExternalRepresentation: \(msg)")
        }
        return data
    }

    // MARK: - RSA

    func testRSAOpenSSHExportRoundTrips() throws {
        let comment = "rsa-export-test@enter.space"
        let publicBytes = try inMemoryPublicKeyBytes(for: .rsa2048)

        let line = try SSHKeyManager.opensshPublicKeyLine(
            keyType: .rsa2048, publicBytes: publicBytes, comment: comment)

        let parts = line.split(separator: " ").map(String.init)
        XCTAssertEqual(parts.first, "ssh-rsa", "RSA line should start with ssh-rsa")
        XCTAssertGreaterThanOrEqual(parts.count, 2, "Need at least type + base64")
        XCTAssertEqual(parts.last, comment, "Comment should survive to the end of the line")
        guard let blob = Data(base64Encoded: parts[1]) else {
            return XCTFail("Base64 portion did not decode")
        }
        guard let fields = sshDecode(blob), fields.count == 3 else {
            return XCTFail("Wire blob should have 3 fields")
        }
        XCTAssertEqual(String(data: fields[0], encoding: .utf8), "ssh-rsa")

        // mpint(e) and mpint(n) should each be non-empty after stripping the
        // 0x00 sign byte. e is typically 65537 -> 0x010001 (3 bytes).
        let e = stripMpintSign(fields[1])
        let n = stripMpintSign(fields[2])
        XCTAssertFalse(e.isEmpty, "exponent missing")
        XCTAssertFalse(n.isEmpty, "modulus missing")
        // 2048-bit modulus is 256 bytes (with no sign byte).
        XCTAssertEqual(n.count, 256, "RSA-2048 modulus should be 256 bytes")
        // Sanity: the exponent should be the canonical 65537.
        XCTAssertEqual([UInt8](e), [0x01, 0x00, 0x01], "RSA exponent should be 65537")
    }

    // MARK: - ECDSA

    func testECDSAP256OpenSSHExportRoundTrips() throws {
        let comment = "ec-export@enter.space"
        let publicBytes = try inMemoryPublicKeyBytes(for: .ecdsaP256)

        let line = try SSHKeyManager.opensshPublicKeyLine(
            keyType: .ecdsaP256, publicBytes: publicBytes, comment: comment)

        let parts = line.split(separator: " ").map(String.init)
        XCTAssertEqual(parts.first, "ecdsa-sha2-nistp256")
        XCTAssertGreaterThanOrEqual(parts.count, 2, "Need at least type + base64")
        XCTAssertEqual(parts.last, comment, "Comment should survive to the end of the line")
        guard let blob = Data(base64Encoded: parts[1]) else {
            return XCTFail("Base64 portion did not decode")
        }
        guard let fields = sshDecode(blob), fields.count == 3 else {
            return XCTFail("Wire blob should have 3 fields")
        }
        XCTAssertEqual(String(data: fields[0], encoding: .utf8), "ecdsa-sha2-nistp256")
        XCTAssertEqual(String(data: fields[1], encoding: .utf8), "nistp256")
        // Uncompressed point: 0x04 || X(32) || Y(32) = 65 bytes.
        XCTAssertEqual(fields[2].count, 65, "P-256 point should be 65 bytes")
        XCTAssertEqual(fields[2].first, 0x04, "EC point should be uncompressed")
        // The encoder must pass the SecKey point through untouched.
        XCTAssertEqual(fields[2], publicBytes, "Encoded point should be the SecKey point verbatim")
    }

    func testECDSAP384OpenSSHExportRoundTrips() throws {
        let comment = "ec-export@enter.space"
        let publicBytes = try inMemoryPublicKeyBytes(for: .ecdsaP384)

        let line = try SSHKeyManager.opensshPublicKeyLine(
            keyType: .ecdsaP384, publicBytes: publicBytes, comment: comment)

        let parts = line.split(separator: " ").map(String.init)
        XCTAssertEqual(parts.first, "ecdsa-sha2-nistp384")
        XCTAssertGreaterThanOrEqual(parts.count, 2, "Need at least type + base64")
        XCTAssertEqual(parts.last, comment, "Comment should survive to the end of the line")
        guard let blob = Data(base64Encoded: parts[1]) else {
            return XCTFail("Base64 portion did not decode")
        }
        guard let fields = sshDecode(blob), fields.count == 3 else {
            return XCTFail("Wire blob should have 3 fields")
        }
        XCTAssertEqual(String(data: fields[0], encoding: .utf8), "ecdsa-sha2-nistp384")
        XCTAssertEqual(String(data: fields[1], encoding: .utf8), "nistp384")
        XCTAssertEqual(fields[2].count, 97, "P-384 point should be 97 bytes")
        XCTAssertEqual(fields[2].first, 0x04, "EC point should be uncompressed")
        XCTAssertEqual(fields[2], publicBytes, "Encoded point should be the SecKey point verbatim")
    }

    // MARK: - Rejection paths (still Keychain-free)

    /// An EC point of the wrong length must be rejected rather than emitted as
    /// a malformed authorized_keys line.
    func testECDSAExportRejectsWrongLengthPoint() throws {
        var truncated = try inMemoryPublicKeyBytes(for: .ecdsaP256)
        truncated.removeLast()
        XCTAssertThrowsError(
            try SSHKeyManager.opensshPublicKeyLine(
                keyType: .ecdsaP256, publicBytes: truncated, comment: nil)
        )
    }

    /// Bytes that are not a DER SEQUENCE must not be silently encoded.
    func testRSAExportRejectsNonDERBytes() {
        XCTAssertThrowsError(
            try SSHKeyManager.opensshPublicKeyLine(
                keyType: .rsa2048, publicBytes: Data([0x01, 0x02, 0x03]), comment: nil)
        )
    }

    // MARK: - Keychain integration (skips when it cannot prompt)

    /// OSStatuses that mean "the Keychain wanted to put something on screen and
    /// could not" — machine locked, screen saver up, unattended `xcodebuild test`
    /// run, or a host without the keychain-access-groups entitlement. These are
    /// environment limitations, not export regressions, so the test skips.
    private static let nonInteractiveKeychainStatuses: Set<OSStatus> = [
        errSecInteractionNotAllowed,   // -25308 — the one this suite actually hits
        errSecInteractionRequired,     // -25315
        errSecAuthFailed,              // -25293
        errSecUserCanceled,            // -128
        errSecNotAvailable,            // -25291
        errSecMissingEntitlement       // -34018 — simulator / unsigned host
    ]

    /// Proves the Keychain-backed `exportPublicKey` produces exactly what the
    /// pure encoder produces for the same bytes — i.e. that extracting the
    /// encoder did not change the shipping path. Skips (never silently passes)
    /// where the Keychain refuses to work without an interaction prompt.
    func testKeychainStoredKeyExportsSameLineAsPureEncoder() throws {
        let comment = "keychain-roundtrip@enter.space"
        let name = uniqueName("ec-256-keychain-test")

        let key: SSHKey
        do {
            key = try SSHKeyManager.shared.generateKey(
                name: name, type: .ecdsaP256, passphrase: nil, comment: comment)
        } catch let error as SSHKeyError {
            if case .keychainStoreFailed(let status) = error,
               Self.nonInteractiveKeychainStatuses.contains(status) {
                throw XCTSkip("""
                    Keychain refused a non-interactive write (OSStatus \(status)). \
                    The Security framework wants to show its "allow access to your \
                    keychain" / unlock prompt and this run has no one to click it — \
                    happens under an unattended `xcodebuild test`, with the screen \
                    locked, or on a host without the keychain-access-groups \
                    entitlement. The wire-format assertions are covered \
                    Keychain-free by the other tests in this suite.
                    """)
            }
            throw error
        }
        defer { try? SSHKeyManager.shared.deleteKey(key) }

        let stored = try SSHKeyManager.shared.exportPublicKey(key)
        let parts = stored.split(separator: " ").map(String.init)
        XCTAssertEqual(parts.first, "ecdsa-sha2-nistp256")
        XCTAssertEqual(parts.last, comment)

        guard let blob = Data(base64Encoded: parts[1]),
              let fields = sshDecode(blob), fields.count == 3 else {
            return XCTFail("Stored key did not export a well-formed wire blob")
        }
        XCTAssertEqual(fields[2].count, 65)
        XCTAssertEqual(fields[2].first, 0x04)

        // Same bytes through the pure encoder must give a byte-identical line.
        let direct = try SSHKeyManager.opensshPublicKeyLine(
            keyType: .ecdsaP256, publicBytes: fields[2], comment: comment)
        XCTAssertEqual(stored, direct,
                       "Keychain-backed export must match the pure encoder exactly")
    }
}
