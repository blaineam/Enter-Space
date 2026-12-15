//
//  CacheManager.swift
//  EnterSpace
//
//  Utility class for clearing all app caches including WebView, MediaStream, and rclone caches.
//

import Foundation
import WebKit
import MediaStream

/// Manages cache clearing for the entire app
class CacheManager {
    static let shared = CacheManager()

    private init() {}

    // MARK: - Cache Statistics

    struct CacheStats {
        var webViewCacheCleared: Bool = false
        var mediaStreamCacheCleared: Bool = false
        var rcloneFSCacheCleared: Bool = false
        var rcloneRemotesCacheCleared: Int = 0
        var scryptCacheCleared: Int = 0
        var errors: [String] = []
    }

    // MARK: - Clear All Caches

    /// Clears all app caches: WebView, MediaStream, and rclone caches
    /// - Returns: Statistics about what was cleared
    @MainActor
    func clearAllCaches() async -> CacheStats {
        var stats = CacheStats()

        print("🧹 [CacheManager] Starting to clear all caches...")

        // 1. Clear WebView cache (iOS only - macOS uses system browser)
        #if os(iOS)
        do {
            try await clearWebViewCache()
            stats.webViewCacheCleared = true
            print("✅ [CacheManager] WebView cache cleared")
        } catch {
            stats.errors.append("WebView: \(error.localizedDescription)")
            print("❌ [CacheManager] Failed to clear WebView cache: \(error)")
        }
        #endif

        // 2. Clear MediaStream cache (thumbnails and metadata)
        MediaStreamCache.clearAll()
        stats.mediaStreamCacheCleared = true
        print("✅ [CacheManager] MediaStream cache cleared")

        // 3. Clear rclone fscache
        do {
            try await clearRcloneFSCache()
            stats.rcloneFSCacheCleared = true
            print("✅ [CacheManager] Rclone fscache cleared")
        } catch {
            stats.errors.append("rclone fscache: \(error.localizedDescription)")
            print("❌ [CacheManager] Failed to clear rclone fscache: \(error)")
        }

        // 4. Clear rclone cache/expire for each remote
        let remotesCleared = await clearRcloneRemoteCaches()
        stats.rcloneRemotesCacheCleared = remotesCleared
        print("✅ [CacheManager] Cleared cache for \(remotesCleared) remotes")

        // 5. Clear scrypt key cache (encrypted remote decryption keys)
        let scryptCleared = clearScryptCache()
        stats.scryptCacheCleared = scryptCleared
        if scryptCleared > 0 {
            print("✅ [CacheManager] Cleared \(scryptCleared) scrypt cache key(s)")
        }

        print("🧹 [CacheManager] Cache clearing complete. Errors: \(stats.errors.count)")
        return stats
    }

    // MARK: - WebView Cache

    /// Clears all WebView/WKWebView cached data
    @MainActor
    private func clearWebViewCache() async throws {
        let websiteDataTypes = WKWebsiteDataStore.allWebsiteDataTypes()
        await WKWebsiteDataStore.default().removeData(
            ofTypes: websiteDataTypes,
            modifiedSince: Date(timeIntervalSince1970: 0)
        )
    }

    // MARK: - Rclone FS Cache

    /// Clears the rclone filesystem cache using fscache/clear
    private func clearRcloneFSCache() async throws {
        return try await withCheckedThrowingContinuation { continuation in
            // Empty JSON object for fscache/clear
            let jsonData = "{}".data(using: .utf8)!

            Rclone.getInstance().request(
                queryString: "fscache/clear",
                jsonData: jsonData,
                timeout: 30,
                decodeAs: EmptyResponse.self
            ) { (_, error) in
                if let error = error {
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume(returning: ())
                }
            }
        }
    }

    // MARK: - Rclone Remote Caches

    /// Clears cache for each configured remote using cache/expire
    /// - Returns: Number of remotes successfully cleared
    private func clearRcloneRemoteCaches() async -> Int {
        // First get list of remotes
        let remotes = await getRemoteNames()
        var clearedCount = 0

        for remote in remotes {
            do {
                try await expireRemoteCache(remote: remote)
                clearedCount += 1
            } catch {
                print("⚠️ [CacheManager] Failed to expire cache for \(remote): \(error)")
            }
        }

        return clearedCount
    }

    /// Get list of remote names from rclone config
    private func getRemoteNames() async -> [String] {
        return await withCheckedContinuation { continuation in
            Rclone.getInstance().request(
                queryString: "config/listremotes",
                jsonData: nil,
                timeout: 30,
                decodeAs: ListRemotesResponse.self
            ) { (response, error) in
                if let remotes = response?.remotes {
                    continuation.resume(returning: remotes)
                } else {
                    continuation.resume(returning: [])
                }
            }
        }
    }

    /// Expire cache for a specific remote using cache/expire
    private func expireRemoteCache(remote: String) async throws {
        return try await withCheckedThrowingContinuation { continuation in
            let request = CacheExpireRequest(remote: "\(remote):", withData: true)

            guard let jsonData = try? JSONEncoder().encode(request) else {
                continuation.resume(throwing: NSError(
                    domain: "CacheManager",
                    code: -1,
                    userInfo: [NSLocalizedDescriptionKey: "Failed to encode request"]
                ))
                return
            }

            Rclone.getInstance().request(
                queryString: "cache/expire",
                jsonData: jsonData,
                timeout: 30,
                decodeAs: EmptyResponse.self
            ) { (_, error) in
                if let error = error {
                    // cache/expire may fail for non-cache remotes, which is OK
                    if error.localizedDescription.contains("not a cache") ||
                       error.localizedDescription.contains("unknown") {
                        continuation.resume(returning: ())
                    } else {
                        continuation.resume(throwing: error)
                    }
                } else {
                    continuation.resume(returning: ())
                }
            }
        }
    }

    // MARK: - Scrypt Key Cache

    /// Clears all cached scrypt-derived encryption keys.
    /// After clearing, encrypted remotes will need to be reopened in the main app
    /// to re-derive and cache their keys (triggers FPE .notAuthenticated flow).
    /// - Returns: Number of key files removed
    private func clearScryptCache() -> Int {
        guard let appGroupURL = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: ESAppGroup.id) else {
            print("⚠️ [CacheManager] Could not get app group container for scrypt cache")
            return 0
        }

        // Saved Filen sessions are account keys too; opening the storage in the
        // app saves them again.
        SavedFilenSessions.removeAll()

        // Keys are kept under `scryptCacheDirectoryPath`; the container's top
        // level is where some earlier builds put them.
        var removed = 0
        for base in [URL(fileURLWithPath: scryptCacheDirectoryPath), appGroupURL] {
            let scryptCacheDir = base.appendingPathComponent("scrypt_cache")
            let files = (try? FileManager.default.contentsOfDirectory(atPath: scryptCacheDir.path)) ?? []
            for file in files where file.hasSuffix(".key") {
                do {
                    try FileManager.default.removeItem(at: scryptCacheDir.appendingPathComponent(file))
                    removed += 1
                } catch {
                    print("❌ [CacheManager] Failed to remove a cached key: \(error)")
                }
            }
        }
        return removed
    }

    // MARK: - Response Types

    private struct EmptyResponse: Codable {}

    private struct ListRemotesResponse: Codable {
        let remotes: [String]
    }

    private struct CacheExpireRequest: Codable {
        let remote: String
        let withData: Bool
    }
}
