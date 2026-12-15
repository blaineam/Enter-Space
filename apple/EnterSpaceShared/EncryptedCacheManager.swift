//
//  EncryptedCacheManager.swift
//  EnterSpaceShared
//
//  Created by Claude on 1/13/26.
//  Provides encryption for MediaStream cache and manages re-encryption on password roll
//

// This file is only for the main app, not the File Provider Extension
// The FPE doesn't use MediaStream thumbnails
#if !FILE_PROVIDER_EXTENSION

import Foundation
import CryptoKit
import CommonCrypto
import MediaStream

/// Encryption provider for MediaStream cache that uses the shared rotating password
public final class EnterSpaceEncryptionProvider: MediaStreamEncryptionProvider, @unchecked Sendable {

    /// Singleton instance
    public static let shared = EnterSpaceEncryptionProvider()

    private init() {}

    /// Memoized derived key — PBKDF2 at 100k iterations costs ~16ms, far too slow to
    /// re-run per cache read/write. Guarded by `keyLock`; keyed by the password it was
    /// derived from so a rotated password automatically misses the cache.
    private let keyLock = NSLock()
    private var cachedKey: SymmetricKey?
    private var cachedKeyPassword: String?

    /// Derive a 256-bit key from a password using PBKDF2-SHA256
    private static func deriveKey(from password: String, salt: Data) -> SymmetricKey {
        var derivedBytes = [UInt8](repeating: 0, count: 32)
        let passwordData = Array(password.utf8)
        CCKeyDerivationPBKDF(
            CCPBKDFAlgorithm(kCCPBKDF2),
            passwordData, passwordData.count,
            Array(salt), salt.count,
            CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA256),
            100_000,
            &derivedBytes, derivedBytes.count
        )
        return SymmetricKey(data: Data(derivedBytes))
    }

    private static let kdfSalt = Data("enter-space-mediastream-cache-v2".utf8)

    /// Get the current encryption key derived from the STABLE MediaStream
    /// cache KEK. Never uses the rolling RC password — that rotated daily and
    /// left every on-disk thumbnail undecryptable until a full re-encrypt
    /// pass (or, more often, silent cache loss).
    private func getEncryptionKey() throws -> SymmetricKey {
        guard let secret = StableLocalDBKEK.valueIfAvailable(for: .mediaStreamCache),
              !secret.isEmpty else {
            // Fall back to rolling password only so a mid-session password
            // roll still can re-read files sealed under the old scheme while
            // the stable KEK is unavailable (locked Keychain). Prefer stable.
            let password = Rclone.getInstance().sharedPassword
            guard !password.isEmpty else { throw EncryptionError.noPassword }
            return cachedOrDerive(password)
        }
        return cachedOrDerive(secret)
    }

    private func cachedOrDerive(_ material: String) -> SymmetricKey {
        keyLock.lock()
        defer { keyLock.unlock() }
        if let key = cachedKey, cachedKeyPassword == material {
            return key
        }
        let key = Self.deriveKey(from: material, salt: Self.kdfSalt)
        cachedKey = key
        cachedKeyPassword = material
        return key
    }

    /// Drop the memoized key so the next cache IO re-derives from the current password
    private func invalidateCachedKey() {
        keyLock.lock()
        cachedKey = nil
        cachedKeyPassword = nil
        keyLock.unlock()
    }

    /// Encrypt data using AES-GCM
    public func encrypt(_ data: Data) throws -> Data {
        let key = try getEncryptionKey()
        let nonce = AES.GCM.Nonce()
        let sealedBox = try AES.GCM.seal(data, using: key, nonce: nonce)

        guard let combined = sealedBox.combined else {
            throw EncryptionError.encryptionFailed
        }

        return combined
    }

    /// Decrypt data using AES-GCM
    public func decrypt(_ data: Data) throws -> Data {
        let key = try getEncryptionKey()
        let sealedBox = try AES.GCM.SealedBox(combined: data)
        return try AES.GCM.open(sealedBox, using: key)
    }

    /// Decrypt data using a specific password (for re-encryption)
    public func decrypt(_ data: Data, withPassword password: String) throws -> Data {
        guard !password.isEmpty else {
            throw EncryptionError.noPassword
        }

        let key = Self.deriveKey(from: password, salt: Self.kdfSalt)
        let sealedBox = try AES.GCM.SealedBox(combined: data)
        return try AES.GCM.open(sealedBox, using: key)
    }

    /// Re-encrypt all cache files when the password changes
    /// - Parameters:
    ///   - oldProvider: Provider configured with old password (not used, we use oldPassword directly)
    ///   - directories: Cache directories to process
    public func reencryptCaches(from oldProvider: MediaStreamEncryptionProvider, directories: [URL]) async throws {
        // This is called from rollPassword, so we already have oldPassword there
        // This default implementation does nothing - actual work is done in reencryptAllCaches
    }

    /// Re-encrypt all MediaStream cache files from old password to new password.
    /// Also re-encrypts downloaded media files if encryptDownloadedMedia is enabled.
    /// - Parameters:
    ///   - oldPassword: The old password to decrypt with
    ///   - newPassword: The new password to encrypt with
    public func reencryptAllCaches(oldPassword: String, newPassword: String) async {
        print("🔄 [EncryptedCacheManager] Starting cache re-encryption...")

        guard !oldPassword.isEmpty && !newPassword.isEmpty else {
            print("⚠️ [EncryptedCacheManager] Cannot re-encrypt: missing password")
            return
        }

        invalidateCachedKey()

        // Derive keys using PBKDF2 — always fresh here, never the memoized key,
        // since the old and new passwords both differ from what may be cached
        let oldKey = Self.deriveKey(from: oldPassword, salt: Self.kdfSalt)
        let newKey = Self.deriveKey(from: newPassword, salt: Self.kdfSalt)

        // MediaStream thumbnail/metadata cache directories
        var directories = DiskThumbnailCache.shared.cacheDirectories

        // Also re-encrypt downloaded media files if download encryption is enabled
        // tvOS does not support media downloads, so skip this on that platform
        #if !os(tvOS)
        if SharedData.encryptDownloadedMedia {
            let downloadDir = await MainActor.run { MediaDownloadManager.shared.downloadDirectory }
            directories.append(downloadDir)
        }
        #endif

        var reencryptedCount = 0
        var failedCount = 0

        for directory in directories {
            guard let enumerator = FileManager.default.enumerator(
                at: directory,
                includingPropertiesForKeys: nil,
                options: [.skipsHiddenFiles]
            ) else { continue }

            while let fileURL = enumerator.nextObject() as? URL {
                // Only process encrypted files
                guard fileURL.pathExtension == "enc" else { continue }

                do {
                    // Read encrypted data
                    let encryptedData = try Data(contentsOf: fileURL)

                    // Decrypt with old key
                    let sealedBox = try AES.GCM.SealedBox(combined: encryptedData)
                    let decryptedData = try AES.GCM.open(sealedBox, using: oldKey)

                    // Re-encrypt with new key
                    let newNonce = AES.GCM.Nonce()
                    let newSealedBox = try AES.GCM.seal(decryptedData, using: newKey, nonce: newNonce)

                    guard let newEncryptedData = newSealedBox.combined else {
                        throw EncryptionError.encryptionFailed
                    }

                    // Write back
                    try newEncryptedData.write(to: fileURL, options: .atomic)
                    reencryptedCount += 1

                } catch {
                    print("⚠️ [EncryptedCacheManager] Failed to re-encrypt \(fileURL.lastPathComponent): \(error)")
                    // Delete files that can't be re-encrypted (stale data)
                    try? FileManager.default.removeItem(at: fileURL)
                    failedCount += 1
                }
            }
        }

        print("✅ [EncryptedCacheManager] Re-encryption complete: \(reencryptedCount) files re-encrypted, \(failedCount) files removed")
    }
}

/// Encryption errors
public enum EncryptionError: Error, LocalizedError {
    case noPassword
    case encryptionFailed
    case decryptionFailed

    public var errorDescription: String? {
        switch self {
        case .noPassword:
            return "No encryption password available"
        case .encryptionFailed:
            return "Failed to encrypt data"
        case .decryptionFailed:
            return "Failed to decrypt data"
        }
    }
}

// MARK: - Initialization Helper

extension EnterSpaceEncryptionProvider {

    /// Configure MediaStream to use encryption and set up password rotation observer
    /// Call this during app initialization
    public static func configureMediaStream() {
        MediaStreamConfiguration.encryptionProvider = EnterSpaceEncryptionProvider.shared
        print("✅ [EncryptedCacheManager] MediaStream encryption configured")

        // Listen for password rotation notifications
        NotificationCenter.default.addObserver(
            forName: Notification.Name("EnterSpacePasswordRolled"),
            object: nil,
            queue: .main
        ) { notification in
            guard let userInfo = notification.userInfo,
                  let oldPassword = userInfo["oldPassword"] as? String,
                  let newPassword = userInfo["newPassword"] as? String else {
                return
            }

            Task {
                await EnterSpaceEncryptionProvider.shared.reencryptAllCaches(
                    oldPassword: oldPassword,
                    newPassword: newPassword
                )
            }
        }
    }
}

#endif // !FILE_PROVIDER_EXTENSION
