//
//  RcloneConfCrypto.swift
//  EnterSpaceShared
//
//  Encrypt / decrypt helpers for password-protected `rclone.conf` files
//  (those starting with `RCLONE_ENCRYPT_V0:`). Used by the in-app code
//  editor's Option 1 flow: decrypt-on-open, re-encrypt-on-save, raw text
//  in between.
//
//  Format (matches rclone's own encryption):
//
//      RCLONE_ENCRYPT_V0:
//      <base64( nonce[24] || ciphertext )>
//
//  Where:
//   - key  = scrypt(password, salt=fixed16, N=16384, r=8, p=1) → 32 bytes
//   - cipher = NaCl secretbox (XSalsa20 + Poly1305) over plaintext
//   - nonce  = 24-byte cryptographically-random per-encryption value
//
//  The salt is hardcoded to match rclone's behavior — the password is the
//  only secret, the encrypted file is portable across devices.
//
//  Implementation: rather than reimplementing scrypt + XSalsa20-Poly1305
//  in Swift, we delegate to the rclone Go layer's already-correct config
//  package. The editor's "decrypt-on-open" reads the in-memory loaded
//  config (which rclone decrypted at startup with `RCLONE_CONFIG_PASS`)
//  via `RcloneDumpConfigPlaintext`. The "re-encrypt-on-save" round-trip
//  writes the plaintext buffer to the on-disk path, asks rclone to
//  reload it from there, and then calls `RcloneEncryptConfig` to rewrite
//  encrypted. Single source of truth for the crypto, no duplicate
//  primitives, no risk of byte-format drift from rclone's own files.
//

import Foundation
import Rclone

public enum RcloneConfCrypto {
    /// The marker every encrypted rclone.conf starts with.
    public static let marker = "RCLONE_ENCRYPT_V0:"

    public enum CryptoError: Error, LocalizedError {
        case missingPassword
        case malformedHeader
        case decryptionFailed(String)
        case encryptionFailed(String)
        case invalidUTF8

        public var errorDescription: String? {
            switch self {
            case .missingPassword:
                return "This rclone.conf is encrypted. Set the password in Settings → Config Encryption before opening it in the editor."
            case .malformedHeader:
                return "The file starts with RCLONE_ENCRYPT_V0: but the body isn't a valid encrypted blob."
            case .decryptionFailed(let detail):
                return "Decryption failed: \(detail)"
            case .encryptionFailed(let detail):
                return "Encryption failed: \(detail)"
            case .invalidUTF8:
                return "Decrypted bytes are not valid UTF-8 — the conf may be corrupted."
            }
        }
    }

    /// Returns true if `data` looks like an encrypted rclone.conf.
    /// Mirrors rclone's own detection: skips leading blank lines and
    /// `#`/`;` comments and treats the file as encrypted iff the first
    /// non-comment, non-blank line equals `RCLONE_ENCRYPT_V0:`. rclone's
    /// SaveConfig writes `# Encrypted rclone configuration File\n\nRCLONE_ENCRYPT_V0:\n…`,
    /// so a simple prefix check on the raw bytes misses real encrypted
    /// files.
    public static func isEncrypted(_ data: Data) -> Bool {
        // Cap how far we look so we don't scan a multi-MB plaintext
        // searching for a marker that won't be there.
        let probe = data.prefix(8 * 1024)
        guard let text = String(data: Data(probe), encoding: .utf8) else {
            return false
        }
        return isEncrypted(text)
    }

    /// Same check on a string snapshot. Walks lines skipping blanks and
    /// `#`/`;` comments — the first content line decides.
    public static func isEncrypted(_ text: String) -> Bool {
        for rawLine in text.split(separator: "\n", omittingEmptySubsequences: false) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.isEmpty { continue }
            if line.hasPrefix("#") || line.hasPrefix(";") { continue }
            return line == marker
        }
        return false
    }

    /// Decrypt the file at `url` (which must start with the
    /// `RCLONE_ENCRYPT_V0:` marker) into a plaintext UTF-8 INI string.
    /// Backed by `RcloneDumpConfigPlaintext` — rclone has already loaded
    /// the conf in memory at startup using the password from Keychain
    /// (via `RCLONE_CONFIG_PASS`), so we just ask it to serialize the
    /// in-memory state back to INI rather than re-running the crypto.
    ///
    /// The `password` parameter is required (errors if empty) but isn't
    /// consumed here — the in-memory state is already decrypted. We keep
    /// it in the signature so callers can't forget the precondition.
    public static func decrypt(at url: URL, password: String) throws -> String {
        let data = try Data(contentsOf: url)
        guard isEncrypted(data) else {
            throw CryptoError.malformedHeader
        }
        guard !password.isEmpty else { throw CryptoError.missingPassword }
        var nsErr: NSError?
        let plaintext = RcloneDumpConfigPlaintext(&nsErr)
        if let nsErr = nsErr {
            throw CryptoError.decryptionFailed(nsErr.localizedDescription)
        }
        if plaintext.isEmpty {
            throw CryptoError.decryptionFailed("rclone returned an empty config — daemon may not be running")
        }
        return plaintext
    }

    /// Persist the editor's plaintext INI back to `url` in encrypted
    /// form. Strategy: write the plaintext to the conf path, ask rclone
    /// to reload its in-memory state from that file, then call
    /// `RcloneEncryptConfig(password)` so rclone rewrites the file
    /// encrypted in-place. The brief plaintext-on-disk window is
    /// acceptable for an interactive editor save (single-threaded, the
    /// re-encrypt completes before the editor returns).
    public static func encryptAndSave(plaintext: String, to url: URL, password: String) throws {
        guard !password.isEmpty else { throw CryptoError.missingPassword }
        // Step 1: overwrite the on-disk file with the user's edits in
        // plaintext form. rclone's _check() compares mtime/size and
        // reloads automatically on the next config access — but we
        // explicitly trigger a reload below so it's deterministic.
        do {
            try plaintext.write(to: url, atomically: true, encoding: .utf8)
        } catch {
            throw CryptoError.encryptionFailed("failed to write plaintext for round-trip: \(error.localizedDescription)")
        }
        // Step 2: tell rclone to reload from this path. SetConfigPath
        // also re-installs the configfile storage; LoadConfig parses
        // the (now plaintext) file. Pass an empty customEnvVars so we
        // don't re-apply the env stack here.
        var setErr: NSError?
        if !RcloneSetConfigPath(url.path, &setErr) {
            throw CryptoError.encryptionFailed("SetConfigPath failed: \(setErr?.localizedDescription ?? "unknown")")
        }
        var loadErr: NSError?
        if !RcloneLoadConfig(url.path, NSTemporaryDirectory(), "", &loadErr) {
            throw CryptoError.encryptionFailed("LoadConfig failed: \(loadErr?.localizedDescription ?? "unknown")")
        }
        // Step 3: re-encrypt and save. EncryptConfig uses rclone's own
        // SetConfigPassword + SaveConfig pair, which writes the
        // RCLONE_ENCRYPT_V0: framed bytes to the configured path.
        var encErr: NSError?
        if !RcloneEncryptConfig(password, &encErr) {
            throw CryptoError.encryptionFailed(encErr?.localizedDescription ?? "unknown")
        }
    }
}
