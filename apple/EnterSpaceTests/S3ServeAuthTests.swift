//
//  S3ServeAuthTests.swift
//  EnterSpaceTests
//
//  S3 serve authentication: the wire ENCODING, the credential rules, the
//  generator, and the gate that keeps an unauthenticated serve off the LAN.
//
//  Every expectation here was measured against a real `rclone serve s3`
//  (v1.75.1) probed with an independent SigV4 client — see the comments on each
//  group, and S3ServeAuthIntegrationTests for the live version.
//

import XCTest
@testable import EnterSpace

final class S3ServeAuthTests: XCTestCase {

    // MARK: - The feature is on

    func testS3SupportsAuthentication() {
        XCTAssertTrue(ServeType.s3.supportsAuth,
                      "S3 authenticates with an access key pair; it was disabled only because the encoding looked broken")
    }

    func testS3UsesS3VocabularyAndNothingElseDoes() {
        XCTAssertEqual(ServeType.s3.authVocabulary, .s3AccessKeys)
        for type in ServeType.allCases where type != .s3 {
            XCTAssertEqual(type.authVocabulary, .usernamePassword,
                           "\(type.displayName) must keep Username/Password")
        }
    }

    func testTypesWithoutAuthAreUnchanged() {
        XCTAssertFalse(ServeType.nfs.supportsAuth)
        XCTAssertFalse(ServeType.dlna.supportsAuth)
        for type in [ServeType.webdav, .http, .ftp, .sftp, .restic] {
            XCTAssertTrue(type.supportsAuth, "\(type.displayName)")
        }
    }

    // MARK: - Encoding: an ARRAY, never a flat string
    //
    // rclone's rc decodes a flat []string option as CSV, so a flat
    // "KEY,SECRET" arrives as the TWO elements ["KEY","SECRET"] and
    // authlistResolver rejects each one for "invalid auth pair: expecting a
    // single comma". Only the array form starts a server.

    func testAuthKeyPairsIsAnArrayOfOnePair() {
        let pairs = S3ServeCredentials.authKeyPairs(accessKeyID: "AKIAEXAMPLE000000001",
                                                    secretAccessKey: "sEcReT000000000000000000000000000000abcd")
        XCTAssertEqual(pairs.count, 1)
        XCTAssertEqual(pairs[0], "AKIAEXAMPLE000000001,sEcReT000000000000000000000000000000abcd")
    }

    func testAuthKeyOnTheWireIsAJSONArrayAndNotAString() throws {
        let pairs = S3ServeCredentials.authKeyPairs(accessKeyID: "KEYKEYKEYKEYKEYK",
                                                    secretAccessKey: "SECRETSECRETSECRET")
        let data = try JSONSerialization.data(withJSONObject: ["auth_key": pairs] as [String: Any],
                                              options: [.sortedKeys])
        let json = String(decoding: data, as: UTF8.self)
        XCTAssertEqual(json, #"{"auth_key":["KEYKEYKEYKEYKEYK,SECRETSECRETSECRET"]}"#)
        XCTAssertFalse(json.contains(#""auth_key":""#),
                       "a flat string here is the bug this feature was disabled over")
    }

    func testAuthKeyValueSurvivesAsAnArrayInsideAHeterogeneousParamsDictionary() {
        // This is the shape ServeManager hands to serve/start: [String: Any].
        // A String would be silently accepted by the dictionary and rejected by
        // rclone, so assert the dynamic type, not just the contents.
        var params: [String: Any] = ["type": "s3", "addr": "127.0.0.1:8333"]
        params["auth_key"] = S3ServeCredentials.authKeyPairs(accessKeyID: "ABCDEFGH",
                                                             secretAccessKey: "0123456789ABCDEF")
        XCTAssertTrue(params["auth_key"] is [String], "auth_key must be [String]")
        XCTAssertFalse(params["auth_key"] is String, "auth_key must never be a flat String")
    }

    func testPairSeparatorIsTheOnlyCommaInTheEncodedValue() {
        // A comma anywhere else splits the pair into three parts and
        // serve/start fails outright — which is why validate() rejects commas.
        let pairs = S3ServeCredentials.authKeyPairs(accessKeyID: "AKIAEXAMPLE000000001",
                                                    secretAccessKey: "sEcReT000000000000000000000000000000abcd")
        XCTAssertEqual(pairs[0].filter { $0 == "," }.count, 1)
    }

    // MARK: - Validation: accept
    //
    // Measured ACCEPTED by a real serve + independent signer.

    func testGoodPairsAreAccepted() {
        let cases: [(String, String)] = [
            ("AKIAENTERSPACE01XYZQ", "uZ9nQ2pR7sT4vW6xY8zA1bC3dE5fG7hJ9kL0mN2p"),   // AWS shape
            ("enter-space-serve", "0123456789abcdef0123456789abcdef"),               // hyphens
            ("user_name_01", "p4ssw0rd-with_punct.uation~here"),                     // punctuation
            ("ABCDEFGH", "0123456789ABCDEF")                                          // exactly at both floors
        ]
        for (key, secret) in cases {
            XCTAssertNil(S3ServeCredentials.validate(key, as: .accessKeyID), "key \(key)")
            XCTAssertNil(S3ServeCredentials.validate(secret, as: .secretAccessKey), "secret for \(key)")
            XCTAssertTrue(S3ServeCredentials.isValidPair(accessKeyID: key, secretAccessKey: secret))
        }
    }

    // MARK: - Validation: reject

    func testEmptyFieldsAreRejected() {
        XCTAssertEqual(S3ServeCredentials.validate("", as: .accessKeyID), .empty)
        // The dangerous one: rclone STARTS a server with an empty secret and
        // then serves anyone who signs with an empty secret.
        XCTAssertEqual(S3ServeCredentials.validate("", as: .secretAccessKey), .empty)
        XCTAssertFalse(S3ServeCredentials.isValidPair(accessKeyID: "AKIAEXAMPLE000000001",
                                                      secretAccessKey: ""))
    }

    func testShortAccessKeysAreRejected() {
        // Measured: a 2-character key is 403 InvalidAccessKeyId for every
        // client (gofakes3 accessKeyMinLen = 3); the app's own floor is higher.
        XCTAssertEqual(S3ServeCredentials.validate("ab", as: .accessKeyID),
                       .tooShort(minimum: S3ServeCredentials.accessKeyMinimumLength))
        XCTAssertEqual(S3ServeCredentials.validate("abc", as: .accessKeyID),
                       .tooShort(minimum: S3ServeCredentials.accessKeyMinimumLength))
        XCTAssertNil(S3ServeCredentials.validate("abcdefgh", as: .accessKeyID))
        XCTAssertGreaterThan(S3ServeCredentials.accessKeyMinimumLength,
                             S3ServeCredentials.accessKeyProtocolMinimumLength,
                             "the app floor must sit above the measured protocol floor of 3")
    }

    func testShortSecretsAreRejected() {
        // There is no protocol floor at all here — a 1-character secret
        // measured a clean 200 — so this floor is entirely ours.
        XCTAssertEqual(S3ServeCredentials.validate("s", as: .secretAccessKey),
                       .tooShort(minimum: S3ServeCredentials.secretMinimumLength))
        XCTAssertEqual(S3ServeCredentials.validate(String(repeating: "s", count: 15), as: .secretAccessKey),
                       .tooShort(minimum: S3ServeCredentials.secretMinimumLength))
        XCTAssertNil(S3ServeCredentials.validate(String(repeating: "s", count: 16), as: .secretAccessKey))
    }

    func testOverlongFieldsAreRejected() {
        let long = String(repeating: "A", count: S3ServeCredentials.maximumLength + 1)
        XCTAssertEqual(S3ServeCredentials.validate(long, as: .accessKeyID),
                       .tooLong(maximum: S3ServeCredentials.maximumLength))
        XCTAssertEqual(S3ServeCredentials.validate(long, as: .secretAccessKey),
                       .tooLong(maximum: S3ServeCredentials.maximumLength))
        let atLimit = String(repeating: "A", count: S3ServeCredentials.maximumLength)
        XCTAssertNil(S3ServeCredentials.validate(atLimit, as: .accessKeyID))
    }

    func testWhitespaceIsRejectedEverywhere() {
        // Measured: a leading, interior or trailing SPACE in the access key is
        // 403 InvalidAccessKeyId for every client — the Authorization header's
        // Credential= token ends at the space.
        let keys = ["AKIA ENTERSPACE1XYZQ", " AKIAENTERSPACE1XYZQ", "AKIAENTERSPACE1XYZQ ",
                    "AKIA\tENTERSPACE1XYZ", "AKIA\nENTERSPACE1XYZ"]
        for key in keys {
            XCTAssertEqual(S3ServeCredentials.validate(key, as: .accessKeyID), .containsWhitespace,
                           "key \(key.debugDescription)")
        }
        let secrets = ["uZ9nQ2pR7sT4 W6xY8zA1bC3dE5fG7hJ", "uZ9nQ2pR7sT4vW6xY8zA1bC3dE5fG7hJ ",
                       "\tuZ9nQ2pR7sT4vW6xY8zA1bC3dE5fG7h"]
        for secret in secrets {
            XCTAssertEqual(S3ServeCredentials.validate(secret, as: .secretAccessKey), .containsWhitespace,
                           "secret \(secret.debugDescription)")
        }
    }

    func testCommasAreRejectedInBothFields() {
        // Measured: a comma in EITHER field makes serve/start fail with
        // "parsing auth list failed: invalid auth pair: expecting a single
        // comma", because rclone splits the pair on it. There is no escape.
        XCTAssertEqual(S3ServeCredentials.validate("AKIA,ENTERSPACE1XYZQ", as: .accessKeyID), .containsComma)
        XCTAssertEqual(S3ServeCredentials.validate("uZ9nQ2pR7sT4,W6xY8zA1bC3dE5fG7hJ", as: .secretAccessKey), .containsComma)
    }

    func testNonASCIIIsRejected() {
        XCTAssertEqual(S3ServeCredentials.validate("AKIAÉNTERSPACE1XYZQ", as: .accessKeyID), .notPrintableASCII)
        XCTAssertEqual(S3ServeCredentials.validate("uZ9nQ2pR7sT4vW6xY8zé1bC3dE5f", as: .secretAccessKey), .notPrintableASCII)
    }

    func testEveryProblemProducesANonEmptyActionableMessage() {
        let problems: [S3ServeCredentials.Problem] = [
            .empty, .tooShort(minimum: 8), .tooLong(maximum: 128),
            .containsWhitespace, .containsComma, .notPrintableASCII
        ]
        for field in [S3ServeCredentials.Field.accessKeyID, .secretAccessKey] {
            for problem in problems {
                let message = S3ServeCredentials.message(for: problem, field: field)
                XCTAssertFalse(message.isEmpty, "\(field) \(problem)")
                XCTAssertGreaterThan(message.count, 20, "\(field) \(problem): must say what to do")
            }
        }
    }

    func testFirstMessageReportsTheAccessKeyBeforeTheSecret() {
        let message = S3ServeCredentials.firstMessage(accessKeyID: "", secretAccessKey: "")
        XCTAssertEqual(message, S3ServeCredentials.message(for: .empty, field: .accessKeyID))
        XCTAssertNil(S3ServeCredentials.firstMessage(accessKeyID: "AKIAENTERSPACE01XYZQ",
                                                     secretAccessKey: "uZ9nQ2pR7sT4vW6xY8zA1bC3dE5fG7hJ9kL0mN2p"))
    }

    // MARK: - Generation

    func testGeneratedPairHasTheAWSShape() {
        let pair = S3ServeCredentials.generatePair()
        XCTAssertEqual(pair.accessKeyID.count, 20)
        XCTAssertEqual(pair.secretAccessKey.count, 40)
        XCTAssertEqual(S3ServeCredentials.generatedAccessKeyLength, 20)
        XCTAssertEqual(S3ServeCredentials.generatedSecretLength, 40)
    }

    func testGeneratedPairsAlwaysValidate() {
        for _ in 0..<200 {
            let pair = S3ServeCredentials.generatePair()
            XCTAssertNil(S3ServeCredentials.validate(pair.accessKeyID, as: .accessKeyID), pair.accessKeyID)
            XCTAssertNil(S3ServeCredentials.validate(pair.secretAccessKey, as: .secretAccessKey))
        }
    }

    func testGeneratedCredentialsUseOnlySafeCharacters() {
        let keyAllowed = Set("ABCDEFGHJKLMNPQRSTUVWXYZ23456789")
        let secretAllowed = Set("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789")
        for _ in 0..<200 {
            let pair = S3ServeCredentials.generatePair()
            XCTAssertTrue(pair.accessKeyID.allSatisfy { keyAllowed.contains($0) }, pair.accessKeyID)
            XCTAssertTrue(pair.secretAccessKey.allSatisfy { secretAllowed.contains($0) })
        }
    }

    func testGeneratedCredentialsAreUnique() {
        var keys = Set<String>(), secrets = Set<String>()
        for _ in 0..<500 {
            let pair = S3ServeCredentials.generatePair()
            keys.insert(pair.accessKeyID)
            secrets.insert(pair.secretAccessKey)
        }
        XCTAssertEqual(keys.count, 500, "generated access keys must not repeat")
        XCTAssertEqual(secrets.count, 500, "generated secrets must not repeat")
    }

    func testGeneratorCoversItsAlphabetRatherThanAHandfulOfSymbols() {
        // A biased or broken mapping would collapse onto a few characters.
        var seen = Set<Character>()
        for _ in 0..<200 { seen.formUnion(S3ServeCredentials.generateSecretAccessKey()) }
        XCTAssertGreaterThanOrEqual(seen.count, 60, "expected nearly all 62 symbols across 8000 draws")
    }

    // MARK: - The loopback gate
    //
    // Enabling S3 auth makes an S3 serve LAN-reachable for the first time. The
    // rule that an unauthenticated serve never leaves 127.0.0.1 has to hold for
    // every type, including the newly-authenticating one.

    func testUnauthenticatedServesAreNeverExposed() {
        for type in ServeType.allCases {
            let decision = ServeBindPolicy.decide(serveType: type, useAuth: false, bindAllInterfaces: true)
            if type.forceLoopbackOnly {
                XCTAssertEqual(decision, .loopback, "\(type.displayName) is pinned to loopback")
            } else {
                XCTAssertEqual(decision, .refusedUnauthenticatedExposure,
                               "\(type.displayName) must refuse 0.0.0.0 without auth")
            }
            XCTAssertNotEqual(ServeBindPolicy.address(for: decision), "0.0.0.0",
                              "\(type.displayName) must never reach 0.0.0.0 unauthenticated")
        }
    }

    func testS3WithAuthMayBindAllInterfaces() {
        let decision = ServeBindPolicy.decide(serveType: .s3, useAuth: true, bindAllInterfaces: true)
        XCTAssertEqual(decision, .allInterfaces)
        XCTAssertEqual(ServeBindPolicy.address(for: decision), "0.0.0.0")
    }

    func testS3WithUnusableCredentialsMayNotBindAllInterfaces() {
        // "Auth enabled" with a pair no client can use is not authentication.
        let decision = ServeBindPolicy.decide(serveType: .s3, useAuth: true,
                                              bindAllInterfaces: true, credentialsUsable: false)
        XCTAssertEqual(decision, .refusedUnauthenticatedExposure)
        XCTAssertNil(ServeBindPolicy.address(for: decision))
    }

    func testTypesWithNoAuthMechanismStayOnLoopbackEvenWithAuthRequested() {
        for type in ServeType.allCases where !type.supportsAuth {
            let decision = ServeBindPolicy.decide(serveType: type, useAuth: true, bindAllInterfaces: true)
            XCTAssertNotEqual(decision, .allInterfaces, "\(type.displayName) has no auth to enable")
        }
    }

    func testDefaultBindIsAlwaysLoopback() {
        for type in ServeType.allCases {
            XCTAssertEqual(ServeBindPolicy.decide(serveType: type, useAuth: true, bindAllInterfaces: false),
                           .loopback, "\(type.displayName)")
            XCTAssertEqual(ServeBindPolicy.address(for: .loopback), "127.0.0.1")
        }
    }

    // MARK: - Persistence

    func testSecretIsExcludedFromTheEncodedConfiguration() throws {
        // Secrets live in the Keychain. The plist/iCloud copy must not carry them.
        let config = ServeConfiguration(
            name: "S3 Share", serveType: .s3, useAuth: true,
            authUsername: "AKIAENTERSPACE01XYZQ",
            authPassword: "uZ9nQ2pR7sT4vW6xY8zA1bC3dE5fG7hJ9kL0mN2p"
        )
        let json = String(decoding: try JSONEncoder().encode(config), as: UTF8.self)
        XCTAssertFalse(json.contains("uZ9nQ2pR7sT4vW6xY8zA1bC3dE5fG7hJ9kL0mN2p"),
                       "the Secret Access Key must never be encoded into UserDefaults or iCloud")
        XCTAssertTrue(json.contains("AKIAENTERSPACE01XYZQ"),
                      "the Access Key ID is not a secret and stays in the config")

        let decoded = try JSONDecoder().decode(ServeConfiguration.self, from: Data(json.utf8))
        XCTAssertEqual(decoded.authPassword, "", "decoding must not invent a secret")
        XCTAssertEqual(decoded.authUsername, "AKIAENTERSPACE01XYZQ")
    }

    func testServePasswordKeychainRoundTrip() throws {
        let id = UUID()
        let key = ServeManager.servePasswordKey(for: id)
        XCTAssertEqual(key, "enter-space-serve-pass-\(id.uuidString)")

        let secret = S3ServeCredentials.generateSecretAccessKey()
        guard KeychainManager.shared.setString(secret, forKey: key) else {
            // "Refused" and "broken" are different answers. Report the OSStatus
            // so a skip here is diagnosable rather than a shrug — a dev-signed
            // host with no iCloud Keychain session returns -34018/-25308 and
            // that is an environment fact, not a bug in the round-trip.
            throw XCTSkip("Keychain refused a write in this test host (OSStatus \(keychainProbeStatus())) — cannot prove the round-trip here")
        }
        defer { _ = KeychainManager.shared.delete(forKey: key) }

        XCTAssertEqual(KeychainManager.shared.getString(forKey: key), secret)
        XCTAssertTrue(KeychainManager.shared.delete(forKey: key))
        XCTAssertNil(KeychainManager.shared.getString(forKey: key))
    }

    /// The raw OSStatus behind a keychain refusal, for the skip message above.
    private func keychainProbeStatus() -> OSStatus {
        let probe: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "com.blainemiller.ReSpace",
            kSecAttrAccount as String: "enter-space-serve-pass-probe-\(UUID().uuidString)",
            kSecValueData as String: Data("probe".utf8),
            kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlocked,
            kSecAttrAccessGroup as String: ESAppGroup.id,
            kSecUseDataProtectionKeychain as String: true
        ]
        let status = SecItemAdd(probe as CFDictionary, nil)
        if status == errSecSuccess { SecItemDelete(probe as CFDictionary) }
        return status
    }

    func testEveryServeConfigGetsItsOwnKeychainAccount() {
        let a = ServeManager.servePasswordKey(for: UUID())
        let b = ServeManager.servePasswordKey(for: UUID())
        XCTAssertNotEqual(a, b)
        XCTAssertTrue(a.hasPrefix("enter-space-serve-pass-"))
    }
}
