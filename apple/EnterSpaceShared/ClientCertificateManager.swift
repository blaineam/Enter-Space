//
//  ClientCertificateManager.swift
//  EnterSpace
//
//  Client-certificate (mTLS) identities for rclone remotes. A certificate +
//  private key pair is imported once (PEM files, or a PKCS#12 .p12/.pfx
//  bundle), kept in the Keychain (iCloud-synced when the user has iCloud sync
//  on, like SSH keys), and written to the App Group container so rclone, the
//  File Provider extension and the FSKit mount can read it by path.
//
//  A remote selects an identity by writing rclone's own options into its
//  config section: `override.client_cert` / `override.client_key` /
//  `override.client_pass` / `override.ca_cert` (FTP uses its own plain
//  `client_cert` / `client_key`). Nothing here changes how rclone talks TLS.
//

import Foundation
import Combine
import Security
import os.log

private let certLogger = os.Logger(subsystem: "com.blainemiller.ReSpace", category: "ClientCertificateManager")

// MARK: - Errors

public enum ClientCertificateError: LocalizedError, Equatable {
    case duplicateName
    case noCertificate
    case noPrivateKey
    case unreadable
    case wrongPassphrase
    case keyNotExportable
    case unsupportedKey
    case keychainFailed(OSStatus)
    case writeFailed(String)

    public var errorDescription: String? {
        switch self {
        case .duplicateName: return String(localized: "A certificate with that name already exists.")
        case .noCertificate: return String(localized: "No certificate found. Expected a PEM file containing BEGIN CERTIFICATE.")
        case .noPrivateKey: return String(localized: "No private key found. Expected a PEM file containing BEGIN PRIVATE KEY.")
        case .unreadable: return String(localized: "That file could not be read.")
        case .wrongPassphrase: return String(localized: "Incorrect passphrase, or the file is not a valid PKCS#12 bundle.")
        case .keyNotExportable: return String(localized: "The private key in this bundle is marked non-exportable.")
        case .unsupportedKey: return String(localized: "This private key type is not supported.")
        case .keychainFailed(let s): return String(localized: "Keychain error (status \(s)).")
        case .writeFailed(let m): return String(localized: "Could not write certificate files: \(m)")
        }
    }
}

// MARK: - Model

public struct ClientCertificate: Identifiable, Codable, Hashable {
    public let id: UUID
    public var name: String
    /// Subject summary of the leaf certificate (e.g. its common name).
    public var subject: String
    public let createdDate: Date
    /// True when the stored private key is passphrase-encrypted PEM; the
    /// passphrase is kept in the Keychain payload and handed to rclone as an
    /// obscured `client_pass`.
    public let keyEncrypted: Bool
    /// Optional private CA bundle (PEM) used to verify the server.
    public var hasCABundle: Bool
    /// End of the leaf certificate's validity (nil for identities stored by an older build).
    public var notAfter: Date?
}

/// What is kept in the Keychain for one identity.
struct ClientCertificatePayload: Codable, Equatable {
    var certPEM: String
    var keyPEM: String
    var keyPassphrase: String?
    var caPEM: String?
}

/// Config values for a materialized identity. Paths are RELATIVE to the App
/// Group container (see `Rclone.activateClientCertificateRoot`) so the synced
/// rclone.conf reads the same on every device.
public struct ClientCertificatePaths: Equatable {
    public let cert: String
    public let key: String
    public let ca: String?
}

// MARK: - Pure logic (PEM / DER / option mapping)

enum ClientCertificateLogic {

    struct PEMBlock: Equatable {
        let label: String
        let headers: [String]
        let body: Data
        let text: String
    }

    static func pemBlocks(in text: String) -> [PEMBlock] {
        var blocks: [PEMBlock] = []
        let lines = text.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
        var label: String?
        var collected: [String] = []
        for raw in lines {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if label == nil {
                if line.hasPrefix("-----BEGIN "), line.hasSuffix("-----") {
                    label = String(line.dropFirst(11).dropLast(5))
                    collected = []
                }
            } else if line.hasPrefix("-----END ") {
                let headers = collected.filter { $0.contains(":") }
                let b64 = collected.filter { !$0.contains(":") }.joined()
                if let l = label, let data = Data(base64Encoded: b64) {
                    let textBlock = "-----BEGIN \(l)-----\n"
                        + (headers.isEmpty ? "" : headers.joined(separator: "\n") + "\n\n")
                        + wrap64(b64) + "\n-----END \(l)-----\n"
                    blocks.append(PEMBlock(label: l, headers: headers, body: data, text: textBlock))
                }
                label = nil
            } else if !line.isEmpty {
                collected.append(line)
            }
        }
        return blocks
    }

    static func wrap64(_ s: String) -> String {
        var out: [String] = []
        var i = s.startIndex
        while i < s.endIndex {
            let j = s.index(i, offsetBy: 64, limitedBy: s.endIndex) ?? s.endIndex
            out.append(String(s[i..<j]))
            i = j
        }
        return out.joined(separator: "\n")
    }

    static func pem(label: String, der: Data) -> String {
        "-----BEGIN \(label)-----\n" + wrap64(der.base64EncodedString()) + "\n-----END \(label)-----\n"
    }

    static let privateKeyLabels: Set<String> = ["PRIVATE KEY", "RSA PRIVATE KEY", "EC PRIVATE KEY", "ENCRYPTED PRIVATE KEY"]

    static func isEncrypted(_ block: PEMBlock) -> Bool {
        block.label == "ENCRYPTED PRIVATE KEY" || block.headers.contains { $0.contains("ENCRYPTED") }
    }

    /// Validate and normalize a PEM cert chain + PEM private key.
    static func validate(certPEM: String, keyPEM: String) throws -> (cert: String, key: String, encrypted: Bool, subject: String) {
        let certs = pemBlocks(in: certPEM).filter { $0.label == "CERTIFICATE" }
        guard !certs.isEmpty else { throw ClientCertificateError.noCertificate }
        // Accept the key in the same file as the cert (a combined PEM).
        let keys = (pemBlocks(in: keyPEM) + pemBlocks(in: certPEM)).filter { privateKeyLabels.contains($0.label) }
        guard let key = keys.first else { throw ClientCertificateError.noPrivateKey }
        let subject = SecCertificateCreateWithData(nil, certs[0].body as CFData)
            .flatMap { SecCertificateCopySubjectSummary($0) as String? } ?? "Certificate"
        return (certs.map(\.text).joined(), key.text, isEncrypted(key), subject)
    }

    /// Validate an optional CA bundle; returns normalized PEM.
    static func validateCA(_ text: String) throws -> String {
        let certs = pemBlocks(in: text).filter { $0.label == "CERTIFICATE" }
        guard !certs.isEmpty else { throw ClientCertificateError.noCertificate }
        return certs.map(\.text).joined()
    }

    // MARK: DER

    static func derLength(_ n: Int) -> Data {
        if n < 0x80 { return Data([UInt8(n)]) }
        var bytes: [UInt8] = []
        var v = n
        while v > 0 { bytes.insert(UInt8(v & 0xff), at: 0); v >>= 8 }
        return Data([0x80 | UInt8(bytes.count)] + bytes)
    }

    static func der(_ tag: UInt8, _ content: Data) -> Data {
        Data([tag]) + derLength(content.count) + content
    }

    /// SEC1 `ECPrivateKey` from an Apple X9.63 external representation
    /// (04 || X || Y || K).
    static func sec1ECPrivateKey(fromX963 x963: Data) throws -> Data {
        let coordLen: Int
        let oid: [UInt8]
        switch x963.count {
        case 1 + 32 * 3: coordLen = 32; oid = [0x06, 0x08, 0x2A, 0x86, 0x48, 0xCE, 0x3D, 0x03, 0x01, 0x07]
        case 1 + 48 * 3: coordLen = 48; oid = [0x06, 0x05, 0x2B, 0x81, 0x04, 0x00, 0x22]
        case 1 + 66 * 3: coordLen = 66; oid = [0x06, 0x05, 0x2B, 0x81, 0x04, 0x00, 0x23]
        default: throw ClientCertificateError.unsupportedKey
        }
        guard x963.first == 0x04 else { throw ClientCertificateError.unsupportedKey }
        let pub = x963.prefix(1 + coordLen * 2)
        let d = x963.suffix(coordLen)
        var body = Data()
        body += der(0x02, Data([0x01]))
        body += der(0x04, Data(d))
        body += der(0xA0, Data(oid))
        body += der(0xA1, der(0x03, Data([0x00]) + pub))
        return der(0x30, body)
    }

    // MARK: X.509 validity

    private static func tlv(_ d: [UInt8], _ i: Int) -> (tag: UInt8, start: Int, end: Int)? {
        guard i + 2 <= d.count else { return nil }
        let tag = d[i]
        var len = Int(d[i + 1])
        var p = i + 2
        if len & 0x80 != 0 {
            let n = len & 0x7f
            guard n > 0, n <= 4, p + n <= d.count else { return nil }
            len = 0
            for _ in 0..<n { len = (len << 8) | Int(d[p]); p += 1 }
        }
        guard p + len <= d.count else { return nil }
        return (tag, p, p + len)
    }

    /// `notAfter` of a DER X.509 certificate, read straight from the validity
    /// field (portable: `SecCertificateCopyValues` is macOS-only).
    static func notAfter(fromCertificateDER der: Data) -> Date? {
        let d = [UInt8](der)
        guard let cert = tlv(d, 0), cert.tag == 0x30,
              let tbs = tlv(d, cert.start), tbs.tag == 0x30 else { return nil }
        var i = tbs.start
        if let f = tlv(d, i), f.tag == 0xA0 { i = f.end }          // [0] version
        for _ in 0..<3 {                                            // serial, signature, issuer
            guard let f = tlv(d, i) else { return nil }
            i = f.end
        }
        guard let validity = tlv(d, i), validity.tag == 0x30,
              let notBefore = tlv(d, validity.start),
              let after = tlv(d, notBefore.end) else { return nil }
        return parseTime(Array(d[after.start..<after.end]), generalized: after.tag == 0x18)
    }

    private static func parseTime(_ bytes: [UInt8], generalized: Bool) -> Date? {
        guard var s = String(bytes: bytes, encoding: .ascii), s.hasSuffix("Z") else { return nil }
        s.removeLast()
        if !generalized {
            guard s.count >= 10 else { return nil }
            let yy = Int(s.prefix(2)) ?? 0
            s = (yy >= 50 ? "19" : "20") + s
        }
        guard s.count >= 12, let year = Int(s.prefix(4)) else { return nil }
        func part(_ from: Int, _ len: Int) -> Int? {
            let a = s.index(s.startIndex, offsetBy: from)
            let b = s.index(a, offsetBy: len)
            return Int(s[a..<b])
        }
        var c = DateComponents()
        c.timeZone = TimeZone(identifier: "UTC")
        c.year = year; c.month = part(4, 2); c.day = part(6, 2)
        c.hour = part(8, 2); c.minute = part(10, 2)
        c.second = s.count >= 14 ? part(12, 2) : 0
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "UTC")!
        return cal.date(from: c)
    }

    enum ExpiryState: Equatable {
        case unknown
        case valid
        case expiresSoon(days: Int)
        case expired
    }

    static func expiryState(notAfter: Date?, now: Date = Date(), warnDays: Int = 30) -> ExpiryState {
        guard let notAfter else { return .unknown }
        if notAfter <= now { return .expired }
        let days = Calendar.current.dateComponents([.day], from: now, to: notAfter).day ?? 0
        return days <= warnDays ? .expiresSoon(days: days) : .valid
    }

    // MARK: Portable paths + config normalization

    static func relativePath(id: UUID, ext: String) -> String {
        "\(ClientCertificateManager.directoryName)/\(id.uuidString).\(ext)"
    }

    /// The portable form of a managed path (absolute or relative); nil when
    /// `path` is not one of ours.
    static func portablePath(_ path: String) -> String? {
        guard let id = managedID(fromPath: path) else { return nil }
        let name = URL(fileURLWithPath: path).lastPathComponent
        // `<uuid>.crt`, `<uuid>.key`, `<uuid>.ca.crt`
        let ext = String(name.dropFirst(id.uuidString.count + 1))
        guard ["crt", "key", "ca.crt"].contains(ext) else { return nil }
        return relativePath(id: id, ext: ext)
    }

    /// Option values in `config` that point at one of our files by a
    /// non-portable (absolute) path, mapped to their portable replacement.
    /// This both migrates configs written by early builds and repairs any
    /// that picked up a device-specific path.
    static func portableUpdates(config: [String: String], remoteType: String) -> [String: String] {
        let k = optionKeys(remoteType: remoteType)
        var out: [String: String] = [:]
        for key in [k.cert, k.key, k.ca] {
            if let v = config[key], let portable = portablePath(v), portable != v { out[key] = portable }
        }
        return out
    }

    /// Names of the remotes in `configs` (name → section) that use `id`.
    static func remotes(using id: UUID, in configs: [String: [String: String]]) -> [String] {
        configs.compactMap { name, section in
            let type = section["type"] ?? ""
            let k = optionKeys(remoteType: type)
            guard let path = section[k.cert], managedID(fromPath: path) == id else { return nil }
            return name
        }.sorted()
    }

    // MARK: rclone option mapping

    /// Backends that don't go through rclone's shared HTTP transport, or have
    /// no TLS client at all, so a client certificate would be ignored.
    static let unsupportedTypes: Set<String> = [
        "local", "sftp", "alias", "crypt", "union", "combine", "chunker",
        "compress", "hasher", "cache", "memory", "smb", "netstorage", "internetarchive"
    ]

    static func supports(remoteType: String) -> Bool {
        let t = remoteType.lowercased()
        return !t.isEmpty && !unsupportedTypes.contains(t)
    }

    /// FTP carries its own TLS options; everything else uses `override.`.
    static func optionPrefix(remoteType: String) -> String {
        remoteType.lowercased() == "ftp" ? "" : "override."
    }

    static func optionKeys(remoteType: String) -> (cert: String, key: String, pass: String, ca: String) {
        let p = optionPrefix(remoteType: remoteType)
        return (p + "client_cert", p + "client_key", p + "client_pass", p + "ca_cert")
    }

    /// The `<uuid>` of a path produced by `materialize`, regardless of which
    /// device's container it points into (configs sync between devices).
    static func managedID(fromPath path: String) -> UUID? {
        let url = URL(fileURLWithPath: path)
        guard url.deletingLastPathComponent().lastPathComponent == ClientCertificateManager.directoryName else { return nil }
        // `<uuid>.crt`, `<uuid>.key` and `<uuid>.ca.crt`: the UUID is the first 36 characters.
        return UUID(uuidString: String(url.lastPathComponent.prefix(36)))
    }
}

// MARK: - Manager

@MainActor
public final class ClientCertificateManager: ObservableObject {

    public static let shared = ClientCertificateManager()
    nonisolated static let directoryName = "client-certs"

    @Published public private(set) var certificates: [ClientCertificate] = []

    private let service = "com.blainemiller.ReSpace.clientcerts"
    private let metadataAccount = "enter-space-client-certs-metadata"

    private init() { loadMetadata() }

    // MARK: Import

    @discardableResult
    public func importPEM(name: String, certPEM: String, keyPEM: String, keyPassphrase: String?, caPEM: String?) throws -> ClientCertificate {
        try validateName(name)
        let v = try ClientCertificateLogic.validate(certPEM: certPEM, keyPEM: keyPEM)
        let ca = try caPEM.flatMap { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : try ClientCertificateLogic.validateCA($0) }
        let pass = (keyPassphrase?.isEmpty == false) ? keyPassphrase : nil
        return try store(name: name, subject: v.subject,
                         payload: ClientCertificatePayload(certPEM: v.cert, keyPEM: v.key,
                                                           keyPassphrase: v.encrypted ? pass : nil, caPEM: ca),
                         encrypted: v.encrypted)
    }

    @discardableResult
    public func importPKCS12(name: String, data: Data, passphrase: String, caPEM: String?) throws -> ClientCertificate {
        try validateName(name)
        let (certPEM, keyPEM) = try Self.convertPKCS12(data: data, passphrase: passphrase)
        return try importPEM(name: name, certPEM: certPEM, keyPEM: keyPEM, keyPassphrase: nil, caPEM: caPEM)
    }

    /// PKCS#12 → PEM chain + unencrypted PEM key (rclone reads PEM only).
    nonisolated static func convertPKCS12(data: Data, passphrase: String) throws -> (cert: String, key: String) {
        var items: CFArray?
        var options: [String: Any] = [kSecImportExportPassphrase as String: passphrase]
        #if os(macOS)
        // Without this, macOS imports the identity into the user's login keychain
        // (a side effect we must not have) and marks the private key non-exportable,
        // so we could not write it out for rclone.
        options[kSecImportToMemoryOnly as String] = true
        #endif
        let status = SecPKCS12Import(data as CFData, options as CFDictionary, &items)
        guard status == errSecSuccess,
              let first = (items as? [[String: Any]])?.first else {
            throw ClientCertificateError.wrongPassphrase
        }
        guard let identityRef = first[kSecImportItemIdentity as String] else { throw ClientCertificateError.noPrivateKey }
        let identity = identityRef as! SecIdentity

        var chain: [SecCertificate] = (first[kSecImportItemCertChain as String] as? [SecCertificate]) ?? []
        if chain.isEmpty {
            var cert: SecCertificate?
            SecIdentityCopyCertificate(identity, &cert)
            if let cert { chain = [cert] }
        }
        guard !chain.isEmpty else { throw ClientCertificateError.noCertificate }
        let certPEM = chain.map { ClientCertificateLogic.pem(label: "CERTIFICATE", der: SecCertificateCopyData($0) as Data) }.joined()

        var privateKey: SecKey?
        SecIdentityCopyPrivateKey(identity, &privateKey)
        guard let privateKey else { throw ClientCertificateError.noPrivateKey }
        var err: Unmanaged<CFError>?
        guard let raw = SecKeyCopyExternalRepresentation(privateKey, &err) as Data? else {
            throw ClientCertificateError.keyNotExportable
        }
        let attrs = SecKeyCopyAttributes(privateKey) as? [String: Any] ?? [:]
        let keyType = attrs[kSecAttrKeyType as String] as? String
        let keyPEM: String
        if keyType == (kSecAttrKeyTypeRSA as String) {
            keyPEM = ClientCertificateLogic.pem(label: "RSA PRIVATE KEY", der: raw)
        } else if keyType == (kSecAttrKeyTypeECSECPrimeRandom as String) {
            keyPEM = ClientCertificateLogic.pem(label: "EC PRIVATE KEY",
                                                der: try ClientCertificateLogic.sec1ECPrivateKey(fromX963: raw))
        } else {
            throw ClientCertificateError.unsupportedKey
        }
        return (certPEM, keyPEM)
    }

    public func delete(_ cert: ClientCertificate) throws {
        try deleteData(account: payloadAccount(cert.id))
        certificates.removeAll { $0.id == cert.id }
        try persistMetadata()
        removeFiles(for: cert.id)
    }

    // MARK: Materialize

    /// Where the files live: `<working-config directory>/client-certs`, the
    /// directory `Rclone.activateClientCertificateRoot` makes the process's
    /// working directory (so the relative paths in rclone.conf resolve).
    nonisolated static func directory() -> URL {
        rootDirectory().appendingPathComponent(directoryName, isDirectory: true)
    }

    nonisolated static func rootDirectory() -> URL {
        RcloneWorkingConfig.directoryURL ?? FileManager.default.temporaryDirectory
    }

    /// Write the identity into the App Group container (idempotent) and return
    /// the paths to put into the remote's config.
    public func materialize(_ cert: ClientCertificate) throws -> ClientCertificatePaths {
        guard let payload = readPayload(cert.id) else { throw ClientCertificateError.keychainFailed(errSecItemNotFound) }
        let dir = Self.directory()
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let certURL = dir.appendingPathComponent("\(cert.id.uuidString).crt")
            let keyURL = dir.appendingPathComponent("\(cert.id.uuidString).key")
            try write(payload.certPEM, to: certURL)
            try write(payload.keyPEM, to: keyURL)
            var caPath: String?
            if let ca = payload.caPEM {
                let caURL = dir.appendingPathComponent("\(cert.id.uuidString).ca.crt")
                try write(ca, to: caURL)
                caPath = caURL.path
            }
            _ = certURL; _ = keyURL
            return ClientCertificatePaths(
                cert: ClientCertificateLogic.relativePath(id: cert.id, ext: "crt"),
                key: ClientCertificateLogic.relativePath(id: cert.id, ext: "key"),
                ca: caPath == nil ? nil : ClientCertificateLogic.relativePath(id: cert.id, ext: "ca.crt"))
        } catch let e as ClientCertificateError {
            throw e
        } catch {
            throw ClientCertificateError.writeFailed(error.localizedDescription)
        }
    }

    /// The (clear) key passphrase, for obscuring into `client_pass`.
    public func keyPassphrase(for cert: ClientCertificate) -> String? {
        readPayload(cert.id)?.keyPassphrase
    }

    /// The managed identity a stored cert path refers to, if any.
    public func certificate(forPath path: String) -> ClientCertificate? {
        guard let id = ClientCertificateLogic.managedID(fromPath: path) else { return nil }
        return certificates.first { $0.id == id }
    }

    private func write(_ text: String, to url: URL) throws {
        #if os(iOS) || os(tvOS) || os(watchOS)
        let opts: Data.WritingOptions = [.atomic, .completeFileProtectionUntilFirstUserAuthentication]
        #else
        let opts: Data.WritingOptions = [.atomic]
        #endif
        try Data(text.utf8).write(to: url, options: opts)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    private func removeFiles(for id: UUID) {
        let dir = Self.directory()
        for ext in ["crt", "key", "ca.crt"] {
            try? FileManager.default.removeItem(at: dir.appendingPathComponent("\(id.uuidString).\(ext)"))
        }
    }

    // MARK: Keychain

    private func store(name: String, subject: String, payload: ClientCertificatePayload, encrypted: Bool) throws -> ClientCertificate {
        let leaf = ClientCertificateLogic.pemBlocks(in: payload.certPEM).first { $0.label == "CERTIFICATE" }
        let cert = ClientCertificate(id: UUID(), name: name, subject: subject, createdDate: Date(),
                                     keyEncrypted: encrypted, hasCABundle: payload.caPEM != nil,
                                     notAfter: leaf.flatMap { ClientCertificateLogic.notAfter(fromCertificateDER: $0.body) })
        try storeData(try JSONEncoder().encode(payload), account: payloadAccount(cert.id))
        certificates.append(cert)
        do { try persistMetadata() } catch {
            certificates.removeAll { $0.id == cert.id }
            try? deleteData(account: payloadAccount(cert.id))
            throw error
        }
        return cert
    }

    private func validateName(_ name: String) throws {
        let trimmed = name.trimmingCharacters(in: .whitespaces)
        if certificates.contains(where: { $0.name.caseInsensitiveCompare(trimmed) == .orderedSame }) {
            throw ClientCertificateError.duplicateName
        }
    }

    private func payloadAccount(_ id: UUID) -> String { "clientcert-\(id.uuidString)" }

    private func readPayload(_ id: UUID) -> ClientCertificatePayload? {
        guard let data = readData(account: payloadAccount(id)) else { return nil }
        return try? JSONDecoder().decode(ClientCertificatePayload.self, from: data)
    }

    private func storeData(_ data: Data, account: String) throws {
        try? deleteData(account: account)
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlocked,
            kSecAttrSynchronizable as String: SharedData.iCloudSyncEnabled,
            kSecUseDataProtectionKeychain as String: true
        ]
        let status = ESKeychain.add(query as CFDictionary, nil)
        if status != errSecSuccess {
            certLogger.error("storeData failed status=\(LogRedaction.text(status), privacy: .public)")
            throw ClientCertificateError.keychainFailed(status)
        }
    }

    private func readData(account: String) -> Data? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
            kSecAttrSynchronizable as String: kSecAttrSynchronizableAny,
            kSecUseDataProtectionKeychain as String: true
        ]
        var result: AnyObject?
        guard ESKeychain.copyMatching(query as CFDictionary, &result) == errSecSuccess else { return nil }
        return result as? Data
    }

    private func deleteData(account: String) throws {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecAttrSynchronizable as String: kSecAttrSynchronizableAny,
            kSecUseDataProtectionKeychain as String: true
        ]
        let status = ESKeychain.delete(query as CFDictionary)
        if status != errSecSuccess && status != errSecItemNotFound {
            throw ClientCertificateError.keychainFailed(status)
        }
    }

    private func loadMetadata() {
        guard let data = readData(account: metadataAccount),
              let decoded = try? JSONDecoder().decode([ClientCertificate].self, from: data) else { return }
        certificates = decoded
    }

    /// Pick up identities synced from another device, and write every
    /// identity's files so remotes whose config arrived by sync can connect.
    public func reloadFromKeychain() {
        loadMetadata()
        materializeAll()
    }

    /// Write the files for every known identity (idempotent). Run at launch
    /// and after a Keychain sync: the File Provider extension can't read the
    /// Keychain, so the app is what puts the files on disk.
    @discardableResult
    public func materializeAll() -> Int {
        var written = 0
        for cert in certificates {
            do { _ = try materialize(cert); written += 1 } catch {
                certLogger.error("materializeAll failed for \(LogRedaction.text(cert.id.uuidString), privacy: .public): \(LogRedaction.text(error.localizedDescription), privacy: .public)")
            }
        }
        return written
    }

    private func persistMetadata() throws {
        try storeData(try JSONEncoder().encode(certificates), account: metadataAccount)
    }
}
