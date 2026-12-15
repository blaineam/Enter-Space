//
//  MountHelperCore.swift
//  EnterSpaceMount
//
//  The pure, testable parts of the helper: the TOTP-keyed AES-GCM frame
//  crypto shared with the main app (ServeManager / NFSServerManager), the
//  RPC frame-length bound, and the name sanitizers that stand between a
//  request field and a path or /etc/hosts entry. main.swift calls these;
//  behaviour is identical to the code they were lifted from.
//

import Foundation
import CryptoKit

/// TOTP-keyed frame crypto.
///   key(step) = HMAC-SHA256(secret, bigEndian(step))
///   frame     = bigEndian(step)[8] || AES.GCM.combined(nonce || ct || tag)
/// A frame is accepted when its step is within ±1 of the receiver's step.
public struct HelperFrameCrypto {
    public static let stepSeconds: UInt64 = 30

    public let secret: SymmetricKey

    public init(secret: SymmetricKey) {
        self.secret = secret
    }

    public static func step(at date: Date) -> UInt64 {
        UInt64(date.timeIntervalSince1970) / stepSeconds
    }

    public func key(for step: UInt64) -> SymmetricKey {
        var s = step.bigEndian
        let mac = HMAC<SHA256>.authenticationCode(for: Data(bytes: &s, count: 8), using: secret)
        return SymmetricKey(data: Data(mac))
    }

    public func encrypt(_ plain: Data, at date: Date = Date()) throws -> Data {
        let step = Self.step(at: date)
        let sealed = try AES.GCM.seal(plain, using: key(for: step))
        guard let combined = sealed.combined else { throw CocoaError(.coderValueNotFound) }
        var stepBE = step.bigEndian
        var out = Data(bytes: &stepBE, count: 8)
        out.append(combined)
        return out
    }

    public func decrypt(_ data: Data, at date: Date = Date()) throws -> Data {
        guard data.count > 8 else { throw CocoaError(.coderReadCorrupt) }
        let step = data.prefix(8).reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
        let now = Self.step(at: date)
        guard step >= now &- 1 && step <= now &+ 1 else {
            throw CocoaError(.coderReadCorrupt)
        }
        let sealed = try AES.GCM.SealedBox(combined: data.dropFirst(8))
        return try AES.GCM.open(sealed, using: key(for: step))
    }
}

public enum HelperFrame {
    /// Length prefixes outside (0, 1_000_000) are dropped without reading.
    public static func isAcceptableLength(_ length: UInt32) -> Bool {
        length > 0 && length < 1_000_000
    }
}

public enum MountNames {

    /// Sanitize a mount name to prevent path traversal.
    /// Strips path separators, dot-components, and limits length.
    public static func sanitizeMountName(_ name: String) -> String {
        // Remove path separators and null bytes
        var safe = name
            .replacingOccurrences(of: "/", with: "-")
            .replacingOccurrences(of: "\0", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        // Reject pure dot-components that could traverse
        if safe == "." || safe == ".." || safe.isEmpty {
            safe = "Enter Space"
        }
        // Remove leading dots to prevent hidden directories
        while safe.hasPrefix(".") { safe = String(safe.dropFirst()) }
        if safe.isEmpty { safe = "Enter Space" }
        // Limit length (macOS volume names max ~255)
        if safe.count > 255 { safe = String(safe.prefix(255)) }
        return safe
    }

    /// Sanitize a name into a filesystem-safe single path component.
    /// Stricter than `sanitizeMountName` (which keeps spaces for /Volumes/
    /// display names) — disk-path-safe characters only.
    public static func sanitizeNFSMountName(_ raw: String) -> String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_ "))
        var safe = String(raw.unicodeScalars.map { allowed.contains($0) ? Character($0) : "-" })
        safe = safe.trimmingCharacters(in: .whitespacesAndNewlines)
        while safe.hasPrefix(".") || safe.hasPrefix("-") { safe = String(safe.dropFirst()) }
        if safe.isEmpty { safe = "Enter Space" }
        if safe.count > 200 { safe = String(safe.prefix(200)) }
        return safe
    }

    /// Sanitize a name into a valid hostname: lowercase, alphanumeric + hyphens only.
    public static func sanitizeHostname(_ name: String) -> String {
        let cleaned = name.lowercased()
            .map { $0.isLetter || $0.isNumber || $0 == "-" ? $0 : "-" as Character }
            .map(String.init)
            .joined()
        // Trim leading/trailing hyphens, collapse runs
        let collapsed = cleaned
            .components(separatedBy: "-")
            .filter { !$0.isEmpty }
            .joined(separator: "-")
        return collapsed.isEmpty ? "enter-space" : collapsed
    }
}
