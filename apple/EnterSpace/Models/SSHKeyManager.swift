//
//  SSHKeyManager.swift
//  EnterSpace
//
//  Shared SSH key store backed by Keychain. Holds metadata in-memory and
//  encrypted private/public bytes in the device-local Keychain. Public keys
//  are exported in OpenSSH wire format for paste-into-GitHub workflows.
//
//  v1 scope: Ed25519 fully working (gen + import + OpenSSH export).
//  RSA + ECDSA (P-256, P-384) export now produces proper OpenSSH wire format
//  lines suitable for authorized_keys / GitHub paste.
//

import Foundation
import CryptoKit
import CommonCrypto
import Security
import os.log

#if canImport(UIKit)
import UIKit
#endif
#if canImport(AppKit)
import AppKit
#endif

private let sshLogger = os.Logger(subsystem: "com.blainemiller.ReSpace", category: "SSHKeyManager")

// MARK: - Errors

public enum SSHKeyError: LocalizedError {
    case duplicateName
    case keychainStoreFailed(OSStatus)
    case keychainReadFailed(OSStatus)
    case keychainDeleteFailed(OSStatus)
    case generationFailed(String)
    case importInvalid(String)
    case wrongPassphrase
    case decryptFailed
    case exportNotImplemented(String)
    case keyNotFound
    case keyExportNotSupported

    public var errorDescription: String? {
        switch self {
        case .duplicateName:
            return "A key with that name already exists."
        case .keychainStoreFailed(let s):
            return "Could not save key to Keychain (status \(s))."
        case .keychainReadFailed(let s):
            return "Could not read key from Keychain (status \(s))."
        case .keychainDeleteFailed(let s):
            return "Could not delete key from Keychain (status \(s))."
        case .generationFailed(let msg):
            return "Key generation failed: \(msg)"
        case .importInvalid(let msg):
            return "Could not import key: \(msg)"
        case .wrongPassphrase:
            return "Incorrect passphrase."
        case .decryptFailed:
            return "Could not decrypt private key."
        case .exportNotImplemented(let kind):
            return "OpenSSH public-key export for \(kind) is not implemented yet."
        case .keyNotFound:
            return "Key not found."
        case .keyExportNotSupported:
            return "This key was generated in-app — OpenSSH PEM export for generated keys lands in a follow-up. Imported keys can be exported as-is."
        }
    }
}

// MARK: - Key Type

public enum SSHKeyType: String, Codable, CaseIterable, Identifiable {
    case ed25519
    case rsa2048
    case rsa4096
    case ecdsaP256
    case ecdsaP384

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .ed25519: return "Ed25519"
        case .rsa2048: return "RSA 2048"
        case .rsa4096: return "RSA 4096"
        case .ecdsaP256: return "ECDSA P-256"
        case .ecdsaP384: return "ECDSA P-384"
        }
    }

    /// OpenSSH key-type string used as the first token in an authorized_keys line.
    public var opensshKeyTypeString: String {
        switch self {
        case .ed25519: return "ssh-ed25519"
        case .rsa2048, .rsa4096: return "ssh-rsa"
        case .ecdsaP256: return "ecdsa-sha2-nistp256"
        case .ecdsaP384: return "ecdsa-sha2-nistp384"
        }
    }
}

// MARK: - Metadata Model

public struct SSHKey: Identifiable, Codable, Hashable {
    public let id: UUID
    public var name: String
    public let keyType: SSHKeyType
    public let createdDate: Date
    public var comment: String?
    public let hasPassphrase: Bool

    /// Short fingerprint preview (first 16 chars of SHA256 of the public key bytes).
    /// Stored alongside metadata so the list view can render without touching Keychain.
    public var fingerprintPreview: String

    public init(id: UUID = UUID(),
                name: String,
                keyType: SSHKeyType,
                createdDate: Date = Date(),
                comment: String? = nil,
                hasPassphrase: Bool,
                fingerprintPreview: String) {
        self.id = id
        self.name = name
        self.keyType = keyType
        self.createdDate = createdDate
        self.comment = comment
        self.hasPassphrase = hasPassphrase
        self.fingerprintPreview = fingerprintPreview
    }
}

// MARK: - Manager

@MainActor
public final class SSHKeyManager: ObservableObject {

    public static let shared = SSHKeyManager()

    @Published public private(set) var keys: [SSHKey] = []

    private let service = "com.blainemiller.ReSpace.sshkeys"
    private let metadataKey = "enter-space-ssh-keys-metadata"
    private let accessGroup = ESAppGroup.id

    /// Temp files we materialized this session — cleaned up on app exit.
    private var materializedTempFiles: [URL] = []

    private init() {
        loadMetadata()
        registerForAppExitCleanup()
    }

    // MARK: - Public API

    public func generateKey(name: String,
                            type: SSHKeyType,
                            passphrase: String?,
                            comment: String?) throws -> SSHKey {
        try validateName(name)
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedComment = comment?.trimmingCharacters(in: .whitespacesAndNewlines)

        let (privateBytes, publicBytes) = try generateRawKeyPair(type: type)
        let storedPrivate = try maybeEncrypt(privateBytes, passphrase: passphrase)
        let fingerprint = makeFingerprintPreview(publicBytes: publicBytes)

        let metadata = SSHKey(
            name: trimmedName,
            keyType: type,
            comment: (trimmedComment?.isEmpty == false) ? trimmedComment : nil,
            hasPassphrase: passphrase?.isEmpty == false,
            fingerprintPreview: fingerprint
        )

        try storeKeyBytes(id: metadata.id, privateData: storedPrivate, publicData: publicBytes)
        keys.append(metadata)
        try persistMetadata()
        return metadata
    }

    public func importKey(name: String,
                          privateKeyData: Data,
                          publicKeyData: Data?,
                          passphrase: String?,
                          comment: String?) throws -> SSHKey {
        try validateName(name)
        guard privateKeyData.count > 16, privateKeyData.count < 64 * 1024 else {
            throw SSHKeyError.importInvalid("Private key data is implausibly small or large.")
        }
        // Basic format sniff — OpenSSH-formatted private keys start with this header.
        if let s = String(data: privateKeyData, encoding: .utf8) {
            let trimmed = s.trimmingCharacters(in: .whitespacesAndNewlines)
            // Accept any of the common PEM-style private key headers; we don't
            // parse them, we just store the bytes the user pasted.
            let acceptablePrefixes = [
                "-----BEGIN OPENSSH PRIVATE KEY-----",
                "-----BEGIN RSA PRIVATE KEY-----",
                "-----BEGIN EC PRIVATE KEY-----",
                "-----BEGIN PRIVATE KEY-----",
                "-----BEGIN ENCRYPTED PRIVATE KEY-----"
            ]
            if !acceptablePrefixes.contains(where: { trimmed.hasPrefix($0) }) {
                throw SSHKeyError.importInvalid("Private key does not look like an OpenSSH/PEM private key.")
            }
        } else {
            throw SSHKeyError.importInvalid("Private key data is not UTF-8 text.")
        }

        // Public key is optional — if not supplied, we cannot OpenSSH-export it,
        // but we can still store the private bytes for later use.
        let publicBytes = publicKeyData ?? Data()
        if publicBytes.isEmpty == false, publicBytes.count > 64 * 1024 {
            throw SSHKeyError.importInvalid("Public key data is implausibly large.")
        }

        // Imported keys: we don't know the actual key type from a stored private
        // OpenSSH blob without parsing it. Default to ed25519 for the metadata
        // label; this is informational only (the real bytes are what matter).
        let inferredType = inferKeyType(from: publicBytes) ?? .ed25519
        let storedPrivate = try maybeEncrypt(privateKeyData, passphrase: passphrase)

        // If user pasted only the private key, leave publicBytes empty so we
        // don't claim to know the public key.
        let fingerprint = publicBytes.isEmpty
            ? "imported"
            : makeFingerprintPreview(publicBytes: publicBytes)

        let metadata = SSHKey(
            name: name.trimmingCharacters(in: .whitespacesAndNewlines),
            keyType: inferredType,
            comment: comment?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty,
            hasPassphrase: passphrase?.isEmpty == false,
            fingerprintPreview: fingerprint
        )

        try storeKeyBytes(id: metadata.id, privateData: storedPrivate, publicData: publicBytes)
        keys.append(metadata)
        try persistMetadata()
        return metadata
    }

    public func deleteKey(_ key: SSHKey) throws {
        try deleteKeyBytes(id: key.id)
        keys.removeAll { $0.id == key.id }
        try persistMetadata()
    }

    /// Returns an OpenSSH-format public key line, e.g. `ssh-ed25519 AAAA... user@host`.
    ///
    /// This is the Keychain-backed entry point: it fetches the stored public
    /// bytes and hands them to `opensshPublicKeyLine(keyType:publicBytes:comment:)`,
    /// which does all of the actual encoding. The split exists so the wire-format
    /// logic can be exercised without a Keychain round-trip — an automated test
    /// run has no one to answer the Keychain's interaction prompt, so any
    /// SecItem call there fails with errSecInteractionNotAllowed (-25308).
    public func exportPublicKey(_ key: SSHKey) throws -> String {
        guard let publicBytes = readPublicBytes(id: key.id), !publicBytes.isEmpty else {
            throw SSHKeyError.keyNotFound
        }
        return try Self.opensshPublicKeyLine(
            keyType: key.keyType, publicBytes: publicBytes, comment: key.comment)
    }

    /// Pure OpenSSH wire-format encoder for a public key.
    ///
    /// `publicBytes` is whatever `generateRawKeyPair` stored for the key type:
    /// the raw 32-byte seed for Ed25519, the DER PKCS#1 `RSAPublicKey` that
    /// `SecKeyCopyExternalRepresentation` hands back for RSA, and the
    /// uncompressed EC point (`0x04 || X || Y`) for ECDSA. Touches no Keychain,
    /// no singleton, and no instance state — same bytes in, same line out.
    nonisolated public static func opensshPublicKeyLine(
        keyType: SSHKeyType,
        publicBytes: Data,
        comment: String?
    ) throws -> String {
        switch keyType {
        case .ed25519:
            // Stored publicBytes is the raw 32-byte Ed25519 public key.
            // OpenSSH wire format: string("ssh-ed25519") + string(pubkey)
            let blob = SSHWire.encode(fields: [Data("ssh-ed25519".utf8), publicBytes])
            let b64 = blob.base64EncodedString()
            let commentText = comment ?? ""
            return ["ssh-ed25519", b64, commentText]
                .filter { !$0.isEmpty }
                .joined(separator: " ")

        case .rsa2048, .rsa4096:
            // SecKey returns ASN.1 DER PKCS#1 RSAPublicKey:
            //   SEQUENCE { modulus INTEGER, publicExponent INTEGER }
            // OpenSSH wire framing reorders to (e, n) and prepends a 0x00 sign
            // byte when the high bit of either integer is set, so receivers
            // parse them as positive mpints (RFC 4251 §5).
            guard let (modulus, exponent) = parseRSAPublicKeyDER(publicBytes) else {
                throw SSHKeyError.exportNotImplemented("RSA (could not parse SecKey DER)")
            }
            let blob = SSHWire.encode(fields: [
                Data("ssh-rsa".utf8),
                SSHWire.mpint(exponent),
                SSHWire.mpint(modulus)
            ])
            let b64 = blob.base64EncodedString()
            let commentText = comment ?? ""
            return ["ssh-rsa", b64, commentText]
                .filter { !$0.isEmpty }
                .joined(separator: " ")

        case .ecdsaP256, .ecdsaP384:
            // SecKey returns the uncompressed EC point already (0x04 || X || Y).
            // P-256: 65 bytes total. P-384: 97 bytes total.
            let curveName = (keyType == .ecdsaP256) ? "nistp256" : "nistp384"
            let typeString = "ecdsa-sha2-\(curveName)"
            let expectedLen = (keyType == .ecdsaP256) ? 65 : 97
            guard publicBytes.count == expectedLen, publicBytes.first == 0x04 else {
                throw SSHKeyError.exportNotImplemented("ECDSA (unexpected SecKey representation)")
            }
            let blob = SSHWire.encode(fields: [
                Data(typeString.utf8),
                Data(curveName.utf8),
                publicBytes
            ])
            let b64 = blob.base64EncodedString()
            let commentText = comment ?? ""
            return [typeString, b64, commentText]
                .filter { !$0.isEmpty }
                .joined(separator: " ")
        }
    }

    // MARK: - DER parsing for RSA SecKey export
    //
    // The shape we expect (from SecKeyCopyExternalRepresentation on an RSA SecKey):
    //   SEQUENCE {
    //     INTEGER modulus
    //     INTEGER publicExponent
    //   }
    // We don't pull in a full ASN.1 library because this is the only DER shape
    // we ever consume — the parser below is intentionally narrow.
    nonisolated private static func parseRSAPublicKeyDER(_ data: Data) -> (modulus: Data, exponent: Data)? {
        let bytes = [UInt8](data)
        var index = 0

        guard index < bytes.count, bytes[index] == 0x30 else { return nil }
        index += 1
        guard let seqLen = readDERLength(bytes, &index) else { return nil }
        let seqEnd = index + seqLen
        guard seqEnd <= bytes.count else { return nil }

        guard let modulus = readDERInteger(bytes, &index, end: seqEnd) else { return nil }
        guard let exponent = readDERInteger(bytes, &index, end: seqEnd) else { return nil }
        return (modulus, exponent)
    }

    nonisolated private static func readDERLength(_ bytes: [UInt8], _ index: inout Int) -> Int? {
        guard index < bytes.count else { return nil }
        let first = bytes[index]
        index += 1
        if first & 0x80 == 0 {
            return Int(first)
        }
        let count = Int(first & 0x7F)
        guard count > 0, count <= 4, index + count <= bytes.count else { return nil }
        var len = 0
        for _ in 0..<count {
            len = (len << 8) | Int(bytes[index])
            index += 1
        }
        return len
    }

    nonisolated private static func readDERInteger(_ bytes: [UInt8], _ index: inout Int, end: Int) -> Data? {
        guard index < end, bytes[index] == 0x02 else { return nil }
        index += 1
        guard let intLen = readDERLength(bytes, &index) else { return nil }
        guard index + intLen <= end else { return nil }
        // DER INTEGERs may carry a leading 0x00 sign byte to keep the value positive.
        // Strip it; SSHWire.mpint will reapply the same rule on the way out.
        var slice = Array(bytes[index..<(index + intLen)])
        index += intLen
        while slice.count > 1 && slice.first == 0x00 {
            slice.removeFirst()
        }
        return Data(slice)
    }

    /// Decrypts the private key and returns it as a UTF-8 string suitable for
    /// pasting into an OpenSSH-style file or an `id_ed25519` slot. Works for
    /// keys whose stored bytes are already PEM / OpenSSH text (any imported
    /// key). Throws `keyExportNotSupported` for keys whose stored bytes are
    /// raw (e.g. generated Ed25519 — emitting OpenSSH PEM for those needs the
    /// encoder which lands as a follow-up task).
    public func exportPrivateKey(_ key: SSHKey, passphrase: String?) throws -> String {
        guard let bytes = getPrivateKey(key, passphrase: passphrase) else {
            throw SSHKeyError.keyNotFound
        }
        guard let text = String(data: bytes, encoding: .utf8),
              text.contains("-----BEGIN") && text.contains("PRIVATE KEY") else {
            throw SSHKeyError.keyExportNotSupported
        }
        return text
    }

    /// Decrypts the private key (verifying passphrase if set) and returns raw bytes.
    /// Returns nil when the passphrase is wrong (caller should re-prompt).
    public func getPrivateKey(_ key: SSHKey, passphrase: String?) -> Data? {
        guard let stored = readPrivateBytes(id: key.id) else {
            sshLogger.error("getPrivateKey: no stored bytes for id")
            return nil
        }
        if key.hasPassphrase {
            guard let passphrase, !passphrase.isEmpty else { return nil }
            guard let (plain, wasLegacy) = Self.decryptBlobDetailed(stored, passphrase: passphrase) else {
                sshLogger.info("decrypt failed (wrong passphrase or corrupt data)")
                return nil
            }
            if wasLegacy { upgradeLegacyBlob(id: key.id, original: stored, plain: plain, passphrase: passphrase) }
            return plain
        }
        return stored
    }

    // MARK: - rclone integration helper

    /// Decrypts the private key and writes it to a temp file inside the app group
    /// container. Returns the URL or nil on failure. The file is registered for
    /// cleanup at app exit. This is the foundation for wiring the SSH Key Manager
    /// into rclone SFTP remote configuration (key_file). The actual remote-config
    /// glue is a follow-up task.
    ///
    /// TODO(keystone-v2): wire the materialized URL into RemoteOptionsView /
    /// NewRemoteView for SFTP remotes, and arrange to scrub the file as soon
    /// as the remote stops needing it (rather than at app exit).
    public func materializeKeyToTempFile(_ key: SSHKey, passphrase: String?) -> URL? {
        guard let bytes = getPrivateKey(key, passphrase: passphrase) else { return nil }

        let containerURL = FileManager.default.containerURL(
            forSecurityApplicationGroupIdentifier: accessGroup
        ) ?? FileManager.default.temporaryDirectory

        let dir = containerURL.appendingPathComponent("ssh-key-cache", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        let url = dir.appendingPathComponent("\(key.id.uuidString).key")
        do {
            try bytes.write(to: url, options: [.atomic, .completeFileProtection])
            // Lock down to owner-only on platforms where we can.
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
            materializedTempFiles.append(url)
            return url
        } catch {
            sshLogger.error("materializeKeyToTempFile write failed: \(LogRedaction.text(error.localizedDescription), privacy: .public)")
            return nil
        }
    }

    // MARK: - Generation

    private func generateRawKeyPair(type: SSHKeyType) throws -> (privateBytes: Data, publicBytes: Data) {
        switch type {
        case .ed25519:
            let priv = Curve25519.Signing.PrivateKey()
            // Store the raw representation — 32 bytes private, 32 bytes public.
            return (priv.rawRepresentation, priv.publicKey.rawRepresentation)

        case .rsa2048, .rsa4096:
            let bits = (type == .rsa2048) ? 2048 : 4096
            return try secKeyPair(
                bits: bits,
                attrs: [
                    kSecAttrKeyType as String: kSecAttrKeyTypeRSA,
                    kSecAttrKeyClass as String: kSecAttrKeyClassPrivate
                ]
            )

        case .ecdsaP256, .ecdsaP384:
            let bits = (type == .ecdsaP256) ? 256 : 384
            return try secKeyPair(
                bits: bits,
                attrs: [
                    kSecAttrKeyType as String: kSecAttrKeyTypeECSECPrimeRandom,
                    kSecAttrKeyClass as String: kSecAttrKeyClassPrivate
                ]
            )
        }
    }

    private func secKeyPair(bits: Int, attrs: [String: Any]) throws -> (Data, Data) {
        var params = attrs
        params[kSecAttrKeySizeInBits as String] = bits

        var error: Unmanaged<CFError>?
        guard let priv = SecKeyCreateRandomKey(params as CFDictionary, &error) else {
            let msg = (error?.takeRetainedValue() as Error?)?.localizedDescription ?? "unknown"
            throw SSHKeyError.generationFailed(msg)
        }
        guard let pub = SecKeyCopyPublicKey(priv) else {
            throw SSHKeyError.generationFailed("Could not extract public key.")
        }
        var pubErr: Unmanaged<CFError>?
        var privErr: Unmanaged<CFError>?
        guard let pubData = SecKeyCopyExternalRepresentation(pub, &pubErr) as Data? else {
            let msg = (pubErr?.takeRetainedValue() as Error?)?.localizedDescription ?? "pub export failed"
            throw SSHKeyError.generationFailed(msg)
        }
        guard let privData = SecKeyCopyExternalRepresentation(priv, &privErr) as Data? else {
            let msg = (privErr?.takeRetainedValue() as Error?)?.localizedDescription ?? "priv export failed"
            throw SSHKeyError.generationFailed(msg)
        }
        return (privData, pubData)
    }

    private func inferKeyType(from publicBytes: Data) -> SSHKeyType? {
        guard let s = String(data: publicBytes, encoding: .utf8) else { return nil }
        if s.hasPrefix("ssh-ed25519") { return .ed25519 }
        if s.hasPrefix("ssh-rsa") { return .rsa2048 }
        if s.hasPrefix("ecdsa-sha2-nistp256") { return .ecdsaP256 }
        if s.hasPrefix("ecdsa-sha2-nistp384") { return .ecdsaP384 }
        return nil
    }

    // MARK: - Passphrase encryption

    private func maybeEncrypt(_ bytes: Data, passphrase: String?) throws -> Data {
        guard let passphrase, !passphrase.isEmpty else { return bytes }
        return try Self.encryptBlob(bytes, passphrase: passphrase)
    }

    /// A successful unlock through the legacy (SHA-256) path re-encrypts the key
    /// under PBKDF2 (v2). The store is delete-then-add, so the new blob is only
    /// kept if it reads back and decrypts; otherwise the original is restored.
    private func upgradeLegacyBlob(id: UUID, original: Data, plain: Data, passphrase: String) {
        guard let upgraded = try? Self.encryptBlob(plain, passphrase: passphrase) else { return }
        do {
            try storeData(upgraded, account: privateAccount(for: id))
            if let back = readPrivateBytes(id: id),
               let (check, legacy) = Self.decryptBlobDetailed(back, passphrase: passphrase),
               check == plain, !legacy {
                sshLogger.info("upgraded legacy key blob to v2")
                return
            }
        } catch {
            sshLogger.error("legacy blob upgrade store failed")
        }
        try? storeData(original, account: privateAccount(for: id))
    }

    // Versioned blob (v2): "ESK2" | iterations (UInt32 BE) | salt (16) | AES-GCM combined.
    // Key = PBKDF2-HMAC-SHA256(passphrase, random salt, iterations).
    // Legacy blobs (no magic) are bare AES-GCM under SHA-256(passphrase + fixed salt) and
    // still decrypt through the fallback; they are rewritten as v2 only on re-save.
    nonisolated static let blobMagic = Data("ESK2".utf8)
    nonisolated static let pbkdf2Iterations: UInt32 = 600_000
    nonisolated private static let saltLength = 16

    nonisolated static func encryptBlob(_ bytes: Data, passphrase: String,
                                        iterations: UInt32 = pbkdf2Iterations) throws -> Data {
        var salt = Data(count: saltLength)
        let rc = salt.withUnsafeMutableBytes { SecRandomCopyBytes(kSecRandomDefault, saltLength, $0.baseAddress!) }
        guard rc == errSecSuccess else {
            throw SSHKeyError.generationFailed("Could not generate a random salt.")
        }
        guard let key = pbkdf2Key(passphrase: passphrase, salt: salt, iterations: iterations) else {
            throw SSHKeyError.generationFailed("Key derivation failed.")
        }
        do {
            let sealed = try AES.GCM.seal(bytes, using: key)
            guard let combined = sealed.combined else {
                throw SSHKeyError.generationFailed("AES-GCM seal produced no combined output.")
            }
            var iterBE = iterations.bigEndian
            var out = blobMagic
            out.append(Data(bytes: &iterBE, count: 4))
            out.append(salt)
            out.append(combined)
            return out
        } catch let err as SSHKeyError {
            throw err
        } catch {
            throw SSHKeyError.generationFailed("Encryption failed: \(error.localizedDescription)")
        }
    }

    nonisolated static func decryptBlob(_ bytes: Data, passphrase: String) -> Data? {
        decryptBlobDetailed(bytes, passphrase: passphrase)?.0
    }

    /// Returns the plaintext and whether it came through the legacy path.
    nonisolated static func decryptBlobDetailed(_ bytes: Data, passphrase: String) -> (Data, Bool)? {
        let headerLen = blobMagic.count + 4 + saltLength
        if bytes.count > headerLen, bytes.prefix(blobMagic.count) == blobMagic {
            let b = Data(bytes)
            let iterData = b.subdata(in: blobMagic.count..<(blobMagic.count + 4))
            let iterations = iterData.reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
            let salt = b.subdata(in: (blobMagic.count + 4)..<headerLen)
            // Bound the cost a stored blob can demand.
            if iterations >= 1, iterations <= 10_000_000,
               let key = pbkdf2Key(passphrase: passphrase, salt: salt, iterations: iterations),
               let box = try? AES.GCM.SealedBox(combined: b.subdata(in: headerLen..<b.count)),
               let out = try? AES.GCM.open(box, using: key) {
                return (out, false)
            }
            // Fall through: a legacy blob could in theory start with the magic.
        }
        let legacy = legacyKey(from: passphrase)
        guard let box = try? AES.GCM.SealedBox(combined: bytes) else { return nil }
        guard let out = try? AES.GCM.open(box, using: legacy) else { return nil }
        return (out, true)
    }

    nonisolated static func pbkdf2Key(passphrase: String, salt: Data, iterations: UInt32) -> SymmetricKey? {
        var derived = [UInt8](repeating: 0, count: 32)
        let pw = Array(passphrase.utf8)
        let status = pw.withUnsafeBufferPointer { pwp in
            salt.withUnsafeBytes { sp in
                CCKeyDerivationPBKDF(
                    CCPBKDFAlgorithm(kCCPBKDF2),
                    pwp.baseAddress.map { UnsafeRawPointer($0).assumingMemoryBound(to: Int8.self) },
                    pw.count,
                    sp.bindMemory(to: UInt8.self).baseAddress, salt.count,
                    CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA256),
                    iterations, &derived, derived.count)
            }
        }
        guard status == kCCSuccess else { return nil }
        return SymmetricKey(data: derived)
    }

    /// Legacy v1 derivation (SHA-256 over passphrase + fixed salt). Read-only fallback.
    nonisolated static func legacyKey(from passphrase: String) -> SymmetricKey {
        let h = SHA256.hash(data: Data((passphrase + "enter-space-ssh-key-v1").utf8))
        return SymmetricKey(data: h)
    }

#if DEBUG
    /// Test seams (debug builds only).
    func debugStoredPrivate(_ key: SSHKey) -> Data? { readPrivateBytes(id: key.id) }
    func debugSetStoredPrivate(_ key: SSHKey, _ data: Data) throws {
        try storeData(data, account: privateAccount(for: key.id))
    }
#endif

    // MARK: - Validation / fingerprint

    private func validateName(_ name: String) throws {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= 64 else {
            throw SSHKeyError.importInvalid("Name must be 1–64 characters.")
        }
        if keys.contains(where: { $0.name.caseInsensitiveCompare(trimmed) == .orderedSame }) {
            throw SSHKeyError.duplicateName
        }
    }

    private func makeFingerprintPreview(publicBytes: Data) -> String {
        let h = SHA256.hash(data: publicBytes)
        let hex = h.map { String(format: "%02x", $0) }.joined()
        return "SHA256:" + String(hex.prefix(16))
    }

    // MARK: - Keychain storage (private + public bytes)

    private func privateAccount(for id: UUID) -> String { "ssh-private-\(id.uuidString)" }
    private func publicAccount(for id: UUID) -> String { "ssh-public-\(id.uuidString)" }

    private func storeKeyBytes(id: UUID, privateData: Data, publicData: Data) throws {
        try storeData(privateData, account: privateAccount(for: id))
        try storeData(publicData, account: publicAccount(for: id))
    }

    private func deleteKeyBytes(id: UUID) throws {
        try deleteData(account: privateAccount(for: id))
        try deleteData(account: publicAccount(for: id))
    }

    private func readPrivateBytes(id: UUID) -> Data? {
        readData(account: privateAccount(for: id))
    }

    private func readPublicBytes(id: UUID) -> Data? {
        readData(account: publicAccount(for: id))
    }

    /// Public-API check used by the row context menu so we don't show
    /// "Copy Public Key" actions for keys whose public component never
    /// landed in the keychain (e.g. paste-imported private without sibling
    /// .pub).
    public func hasPublicKey(_ key: SSHKey) -> Bool {
        guard let bytes = readPublicBytes(id: key.id) else { return false }
        return !bytes.isEmpty
    }

    private func storeData(_ data: Data, account: String) throws {
        // Delete-then-add. We use kSecAttrSynchronizableAny on delete so the
        // operation removes BOTH a legacy device-only entry (if any) and the
        // new iCloud-synced entry, keeping a single source of truth.
        try? deleteData(account: account)

        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecValueData as String: data,
            // `WhenUnlocked` (vs WhenUnlockedThisDeviceOnly) is required for
            // iCloud Keychain replication. The device must be unlocked to
            // read, but the secret rides Apple's E2E sync between the user's
            // signed-in devices — so an SSH key imported on macOS shows up
            // on iPhone / iPad without re-importing.
            kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlocked,
            // Honors the user's iCloud opt-out. When OFF, the new SSH key
            // writes locally-only (won't replicate to other Apple devices).
            // Existing iCloud-replicated keys remain accessible because
            // reads use kSecAttrSynchronizableAny.
            kSecAttrSynchronizable as String: SharedData.iCloudSyncEnabled,
            // Route through the macOS data-protection keychain so access is
            // governed by our keychain-access-groups entitlement, not a
            // per-app ACL that prompts on every new build signature. No-op
            // off macOS (data-protection is already the only keychain).
            kSecUseDataProtectionKeychain as String: true
        ]
        // Drop the App Group access group — App Group-scoped Keychain items
        // do NOT participate in iCloud Keychain sync. The trade is that the
        // file-provider extension can no longer read SSH keys directly out
        // of the keychain; it never did so for git purposes anyway, and
        // sftp-via-FPE is a separate path. If extension-side access becomes
        // necessary we'll dual-write.
        #if !os(tvOS)
        // intentionally NOT setting kSecAttrAccessGroup — iCloud sync needs
        // the default access group.
        #endif

        let status = ESKeychain.add(query as CFDictionary, nil)
        if status != errSecSuccess {
            sshLogger.error("storeData SecItemAdd failed status=\(LogRedaction.text(status), privacy: .public)")
            throw SSHKeyError.keychainStoreFailed(status)
        }
    }

    private func readData(account: String) -> Data? {
        // Read with `Any` so we surface both the new iCloud-synced entry and
        // any legacy device-only entry left over from pre-v5 builds. The
        // first match wins; on a fresh device only the iCloud entry will be
        // present, on the original device the iCloud entry takes precedence
        // because we deleted the device-only one in `storeData` going
        // forward.
        func read(dataProtection: Bool) -> (data: Data?, status: OSStatus) {
            var query: [String: Any] = [
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: service,
                kSecAttrAccount as String: account,
                kSecReturnData as String: true,
                kSecMatchLimit as String: kSecMatchLimitOne,
                kSecAttrSynchronizable as String: kSecAttrSynchronizableAny
            ]
            // No access group — see storeData rationale.
            if dataProtection { query[kSecUseDataProtectionKeychain as String] = true }
            var result: AnyObject?
            let status = ESKeychain.copyMatching(query as CFDictionary, &result)
            return (result as? Data, status)
        }

        // Canonical location: data-protection keychain.
        let primary = read(dataProtection: true)
        if let data = primary.data { return data }

        #if os(macOS)
        // Self-heal any item still in the legacy login keychain (reading it may
        // trigger the one-time ACL prompt; we then promote it so it's the last).
        if primary.status == errSecItemNotFound {
            let legacy = read(dataProtection: false)
            if let data = legacy.data {
                try? storeData(data, account: account)   // re-store into data-protection keychain
                return data
            }
            if legacy.status != errSecItemNotFound {
                sshLogger.error("readData (legacy) failed status=\(LogRedaction.text(legacy.status), privacy: .public)")
            }
            return nil
        }
        #endif

        if primary.status != errSecSuccess && primary.status != errSecItemNotFound {
            sshLogger.error("readData SecItemCopyMatching failed status=\(LogRedaction.text(primary.status), privacy: .public)")
        }
        return nil
    }

    private func deleteData(account: String) throws {
        // Delete BOTH the iCloud-synced and any legacy device-only entry —
        // `kSecAttrSynchronizableAny` matches either flavor — and from BOTH
        // the data-protection and legacy login keychains, so a stale legacy
        // copy can't be promoted back by readData's self-healing fallback.
        for dataProtection in [true, false] {
            var query: [String: Any] = [
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: service,
                kSecAttrAccount as String: account,
                kSecAttrSynchronizable as String: kSecAttrSynchronizableAny
            ]
            if dataProtection { query[kSecUseDataProtectionKeychain as String] = true }

            let status = ESKeychain.delete(query as CFDictionary)
            if status != errSecSuccess && status != errSecItemNotFound {
                sshLogger.error("deleteData SecItemDelete failed status=\(LogRedaction.text(status), privacy: .public)")
                throw SSHKeyError.keychainDeleteFailed(status)
            }
        }
    }

    // MARK: - Metadata persistence

    private func loadMetadata() {
        guard let data = readData(account: metadataKey) else {
            sshLogger.info("[SSH] loadMetadata: no metadata in keychain (yet — iCloud Keychain may still be syncing)")
            return
        }
        do {
            let decoded = try JSONDecoder().decode([SSHKey].self, from: data)
            keys = decoded
            sshLogger.info("[SSH] loadMetadata: \(LogRedaction.text(decoded.count), privacy: .public) key(s) loaded")
        } catch {
            sshLogger.error("loadMetadata decode failed: \(LogRedaction.text(error.localizedDescription), privacy: .public)")
        }
    }

    /// Force a re-read of the metadata blob from the Keychain. Triggered
    /// from the SSH Key Manager UI's "Refresh from iCloud" button so
    /// the user can pick up keys synced from another device without
    /// quitting + relaunching the app. iCloud Keychain replication
    /// happens in the background and there's no notification when a
    /// remote write lands locally.
    @MainActor
    public func reloadFromKeychain() {
        diagnoseSyncability()
        loadMetadata()
    }

    /// Print every keychain item we own so we can confirm whether they
    /// are actually flagged synchronizable AND which access group they
    /// live in. macOS apps with an App Group entitlement sometimes get
    /// stored under that App Group's keychain access group instead of
    /// the default team-prefixed group — and App Group items do NOT
    /// participate in iCloud Keychain sync. The diagnostic logs the
    /// answer directly so we can debug "keys aren't syncing" without
    /// needing to attach Keychain Access to a sandboxed binary.
    private func diagnoseSyncability() {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrSynchronizable as String: kSecAttrSynchronizableAny,
            kSecMatchLimit as String: kSecMatchLimitAll,
            kSecReturnAttributes as String: true,
            kSecUseDataProtectionKeychain as String: true
        ]
        var result: AnyObject?
        let status = ESKeychain.copyMatching(query as CFDictionary, &result)
        guard status == errSecSuccess, let items = result as? [[String: Any]] else {
            sshLogger.info("[SSH-sync-diag] no items found (status=\(LogRedaction.text(status), privacy: .public))")
            return
        }
        for item in items {
            let account = item[kSecAttrAccount as String] as? String ?? "?"
            let sync = item[kSecAttrSynchronizable as String] as? Bool ?? false
            let group = item[kSecAttrAccessGroup as String] as? String ?? "(default)"
            let accessible = item[kSecAttrAccessible as String] as? String ?? "?"
            sshLogger.info("[SSH-sync-diag] account=\(LogRedaction.text(account), privacy: .public) sync=\(LogRedaction.text(sync), privacy: .public) group=\(LogRedaction.text(group), privacy: .public) accessible=\(LogRedaction.text(accessible), privacy: .public)")
        }
        _ = query
    }

    private func persistMetadata() throws {
        let data = try JSONEncoder().encode(keys)
        try storeData(data, account: metadataKey)
    }

    // MARK: - Cleanup

    private func registerForAppExitCleanup() {
        #if canImport(UIKit)
        NotificationCenter.default.addObserver(
            forName: UIApplication.willTerminateNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.cleanupTempFiles()
            }
        }
        #elseif canImport(AppKit)
        NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.cleanupTempFiles()
            }
        }
        #endif
    }

    private func cleanupTempFiles() {
        for url in materializedTempFiles {
            try? FileManager.default.removeItem(at: url)
        }
        materializedTempFiles.removeAll()
    }
}

// MARK: - SSH wire format (RFC 4251 §5)

private enum SSHWire {
    /// Encode a sequence of byte-strings prefixed by their big-endian uint32 length,
    /// per RFC 4251 §5.
    static func encode(fields: [Data]) -> Data {
        var out = Data()
        for d in fields {
            var lenBE = UInt32(d.count).bigEndian
            withUnsafeBytes(of: &lenBE) { out.append(contentsOf: $0) }
            out.append(d)
        }
        return out
    }

    /// SSH "mpint" framing: prepend a 0x00 sign byte when the high bit of the
    /// first byte is set, so receivers parse the value as positive. Empty input
    /// is encoded as the empty mpint (length 0).
    static func mpint(_ value: Data) -> Data {
        guard let first = value.first else { return Data() }
        if first & 0x80 != 0 {
            var prefixed = Data([0x00])
            prefixed.append(value)
            return prefixed
        }
        return value
    }
}

// MARK: - Tiny convenience

private extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}
