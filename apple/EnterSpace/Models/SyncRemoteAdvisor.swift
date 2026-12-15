import Foundation

/// Fetches remote configuration from the rclone RC server and computes
/// performance recommendations for a scheduled sync's source/destination pair.
///
/// Detects known issues (modtime precision, checksum download requirements, crypt-to-crypt
/// expense) and surfaces recommended flag values and warnings to the sync editor UI.
final class SyncRemoteAdvisor: ObservableObject {

    // MARK: - Backend knowledge base

    /// Backends that store modtimes at 1-second (or coarser) precision. Sub-second local
    /// modtimes will appear "different" on these backends, causing rclone to re-transfer
    /// every unchanged file on every sync cycle unless a modify-window is set.
    static let oneSecondPrecisionTypes: Set<String> = [
        "pcloud", "box", "dropbox", "ftp", "sftp", "mega",
        "onedrive", "webdav", "azureblob", "azurefiles", "chunker", "mailru",
    ]

    /// Backends where computing a file checksum requires downloading the full content.
    /// The remote API provides no hash — rclone must read and decrypt each file locally.
    static let downloadForChecksumTypes: Set<String> = ["crypt"]

    /// Backends whose listing API does not return file hashes, forcing rclone to make
    /// an individual API call per file (/checksumfile for pCloud) when checksums are enabled.
    /// This creates a massive API bandwidth storm for large file sets.
    static let expensivePerFileChecksumTypes: Set<String> = ["pcloud"]

    /// Backends that may report NO checksum at all, depending on the server.
    ///
    /// Neither protocol carries a hash, so rclone derives one by running
    /// `md5sum`/`sha1sum` over the connection. A server that will not run
    /// commands — a locked-down NAS, a chroot/rssh shell, a hosted SFTP
    /// endpoint — answers with an empty hash for every file. rclone then
    /// compares the real source hash against "" and calls the transfer
    /// "corrupted on transfer", which reads as data damage and is not: the
    /// bytes arrived, the verification simply could not run.
    ///
    /// Unlike the sets above this is a property of the SERVER, not the backend,
    /// so it cannot be decided from the config alone — it is a warning that
    /// names the symptom and the fix, not a recommendation applied on sight.
    static let mayNotSupportChecksumTypes: Set<String> = ["sftp", "ftp"]

    static let displayNames: [String: String] = [
        "pcloud": "pCloud", "box": "Box", "dropbox": "Dropbox",
        "onedrive": "OneDrive", "drive": "Google Drive",
        "b2": "Backblaze B2", "s3": "Amazon S3 (or compatible)",
        "ftp": "FTP", "sftp": "SFTP", "webdav": "WebDAV",
        "azureblob": "Azure Blob Storage", "azurefiles": "Azure Files",
        "mega": "MEGA", "crypt": "Encrypted (Crypt)",
        "alias": "Alias", "local": "Local", "mailru": "Mail.ru Cloud",
    ]

    // MARK: - RemoteInfo

    struct RemoteInfo {
        let name: String
        /// Type as declared in rclone config (may be "alias" or "crypt")
        let type: String
        /// Resolved underlying backend type (follows alias → crypt → actual provider)
        let resolvedType: String
        /// Crypt-only: the underlying remote name we wrap (e.g. "s3" for "s3:bucket/path").
        let cryptUnderlyingName: String?
        /// Crypt-only: the underlying-remote-relative path (e.g. "bucket/path").
        let cryptUnderlyingPath: String?
        /// Crypt-only: obscured `password` from rclone config. Don't compare
        /// these directly across remotes — rclone obscures with a random
        /// nonce. Use `cryptKeyMatches(_:)` which deobscures both first.
        let obscuredPassword: String?
        /// Crypt-only: obscured `password2` from rclone config.
        let obscuredPassword2: String?

        var isCrypt: Bool { type == "crypt" }

        var hasModtimePrecisionIssue: Bool {
            SyncRemoteAdvisor.oneSecondPrecisionTypes.contains(resolvedType)
        }

        var checksumRequiresDownload: Bool {
            SyncRemoteAdvisor.downloadForChecksumTypes.contains(type)
        }

        var hasExpensivePerFileChecksum: Bool {
            SyncRemoteAdvisor.expensivePerFileChecksumTypes.contains(resolvedType)
        }

        var mayNotSupportChecksums: Bool {
            SyncRemoteAdvisor.mayNotSupportChecksumTypes.contains(resolvedType)
        }

        var resolvedDisplayName: String {
            SyncRemoteAdvisor.displayNames[resolvedType]
                ?? SyncRemoteAdvisor.displayNames[type]
                ?? resolvedType.capitalized
        }

        /// Verified key-match state for two crypts. `match` and `differ`
        /// are both confident verdicts (the password Reveal succeeded on
        /// both sides and the plaintexts were compared). `unknown` means
        /// we couldn't decide — most likely because one of the obscured
        /// values failed to deobscure, or one side simply didn't return
        /// the password field via `config/get`. Callers should treat
        /// `unknown` as "no useful information either way" rather than
        /// implicit pass or fail.
        enum CryptKeyComparison {
            case match
            case differ
            case unknown
        }

        func compareCryptKeys(_ other: RemoteInfo) -> CryptKeyComparison {
            guard isCrypt && other.isCrypt else { return .unknown }

            // Compare the primary password first. Both empty would imply
            // a config without a data key on either side, which isn't a
            // valid crypt setup — treat as `unknown`.
            let p1 = obscuredPassword ?? ""
            let p2 = other.obscuredPassword ?? ""
            if p1.isEmpty && p2.isEmpty { return .unknown }
            if p1.isEmpty != p2.isEmpty { return .differ }   // one-sided absence is a real diff
            guard let pl1 = RcloneObscure.reveal(p1),
                  let pl2 = RcloneObscure.reveal(p2) else {
                return .unknown
            }
            if pl1 != pl2 { return .differ }

            // Primary password matched — now compare password2 (rclone's
            // optional salt). Different salts → different scrypt-derived
            // key, so blobs are still not interchangeable.
            let s1 = obscuredPassword2 ?? ""
            let s2 = other.obscuredPassword2 ?? ""
            if s1.isEmpty && s2.isEmpty { return .match }
            if s1.isEmpty != s2.isEmpty { return .differ }
            guard let sl1 = RcloneObscure.reveal(s1),
                  let sl2 = RcloneObscure.reveal(s2) else {
                return .unknown
            }
            return sl1 == sl2 ? .match : .differ
        }

        /// Convenience for callers that only care about the "we know
        /// they match" case (e.g. gating the blob-sync optimization).
        func cryptKeyMatches(_ other: RemoteInfo) -> Bool {
            return compareCryptKeys(other) == .match
        }
    }

    // MARK: - Recommendation

    struct Recommendation: Equatable {
        var modifyWindow: String    // "" = off; "1s", "2s", etc.
        var useSizeOnly: Bool
        var ignoreChecksum: Bool

        var warnings: [PerformanceWarning]

        var isCryptToCrypt: Bool
        /// True ONLY when both crypts are confirmed to share the same
        /// plaintext encryption key (`password` and `password2`). Gated
        /// by `RcloneObscure.reveal` — never set on the basis of obscured
        /// ciphertext comparisons, which are unreliable.
        var encryptedBlobSyncAvailable: Bool
        var blobSourceRemote: String?
        var blobSourcePath: String?
        var blobDestRemote: String?
        var blobDestPath: String?

        static func == (lhs: Recommendation, rhs: Recommendation) -> Bool {
            lhs.modifyWindow == rhs.modifyWindow &&
            lhs.useSizeOnly == rhs.useSizeOnly &&
            lhs.ignoreChecksum == rhs.ignoreChecksum &&
            lhs.isCryptToCrypt == rhs.isCryptToCrypt &&
            lhs.encryptedBlobSyncAvailable == rhs.encryptedBlobSyncAvailable
        }

        static var none: Recommendation {
            Recommendation(modifyWindow: "", useSizeOnly: false, ignoreChecksum: false,
                           warnings: [], isCryptToCrypt: false,
                           encryptedBlobSyncAvailable: false)
        }

        var hasRecommendations: Bool {
            !warnings.isEmpty
        }
    }

    struct PerformanceWarning: Identifiable, Equatable {
        enum Category: Equatable {
            case modtimePrecision
            case checksumDownload
            case cryptToCryptExpensive
            case cryptToCryptSameKey
            /// Both crypts decrypted successfully via `RcloneObscure.reveal`
            /// and the plaintext passwords differ. Useful for catching the
            /// "I thought these crypts were the same" misconfiguration.
            case cryptToCryptDifferentKey
            /// The destination may report no checksum at all, which rclone
            /// reports as "corrupted on transfer" rather than as a check it
            /// could not run.
            case checksumUnavailable
        }
        let id: UUID
        let category: Category
        let message: String

        init(category: Category, message: String) {
            self.id = UUID()
            self.category = category
            self.message = message
        }

        var iconName: String {
            switch category {
            case .modtimePrecision: return "clock.badge.exclamationmark"
            case .checksumDownload: return "arrow.down.circle.fill"
            case .cryptToCryptExpensive: return "exclamationmark.triangle.fill"
            case .cryptToCryptSameKey: return "checkmark.seal.fill"
            case .cryptToCryptDifferentKey: return "key.slash"
            case .checksumUnavailable: return "checkmark.circle.badge.questionmark"
            }
        }

        var iconColor: String {
            switch category {
            case .cryptToCryptSameKey: return "green"
            case .cryptToCryptDifferentKey: return "red"
            default: return "orange"
            }
        }

        static func == (lhs: PerformanceWarning, rhs: PerformanceWarning) -> Bool {
            lhs.category == rhs.category && lhs.message == rhs.message
        }
    }

    // MARK: - Published state

    @Published var sourceInfo: RemoteInfo? = nil
    @Published var destInfo: RemoteInfo? = nil
    @Published var recommendation: Recommendation = .none
    @Published var isLoading = false

    private var currentTask: Task<Void, Never>?

    // MARK: - Public API

    func refresh(sourceRemote: String?, sourcePath: String,
                 destRemote: String?, destPath: String) {
        currentTask?.cancel()
        currentTask = Task { [weak self] in
            guard let self else { return }
            await MainActor.run { self.isLoading = true }

            async let src = self.resolveInfo(remoteName: sourceRemote)
            async let dst = self.resolveInfo(remoteName: destRemote)
            let (srcInfo, dstInfo) = await (src, dst)

            guard !Task.isCancelled else { return }

            var rec = self.computeRecommendation(
                source: srcInfo, sourcePath: sourcePath,
                dest: dstInfo, destPath: destPath
            )

            guard !Task.isCancelled else { return }

            // For the blob-sync optimization the user's plaintext sourcePath
            // (e.g. "Documents/Photos") must be translated to the encrypted
            // path stored on the underlying remote. We only do this when
            // `encryptedBlobSyncAvailable == true` — which now only fires
            // when the deobscured passwords actually match.
            if rec.encryptedBlobSyncAvailable {
                if let srcName = sourceRemote, !sourcePath.isEmpty {
                    if let encrypted = await self.encryptPath(sourcePath, cryptRemote: srcName) {
                        rec.blobSourcePath = self.joinPaths(srcInfo?.cryptUnderlyingPath, encrypted)
                    }
                }
                if let dstName = destRemote, !destPath.isEmpty {
                    if let encrypted = await self.encryptPath(destPath, cryptRemote: dstName) {
                        rec.blobDestPath = self.joinPaths(dstInfo?.cryptUnderlyingPath, encrypted)
                    }
                }
            }

            let finalRec = rec
            await MainActor.run {
                self.sourceInfo = srcInfo
                self.destInfo = dstInfo
                self.recommendation = finalRec
                self.isLoading = false
            }
        }
    }

    private func joinPaths(_ base: String?, _ suffix: String) -> String {
        let parts = [base ?? "", suffix].filter { !$0.isEmpty }
        return parts.joined(separator: "/")
    }

    // MARK: - Recommendation engine

    func computeRecommendation(source: RemoteInfo?, sourcePath: String,
                                        dest: RemoteInfo?, destPath: String) -> Recommendation {
        var rec = Recommendation.none
        var warnings: [PerformanceWarning] = []

        let srcCrypt = source?.isCrypt ?? false
        let dstCrypt = dest?.isCrypt ?? false
        rec.isCryptToCrypt = srcCrypt && dstCrypt

        // Modify window: recommend "1s" whenever either backend has 1s-precision modtimes.
        // Crypt inherits the precision of its underlying backend, so it also gets the window.
        let srcNeedsWindow = (source?.hasModtimePrecisionIssue ?? false) || srcCrypt
        let dstNeedsWindow = (dest?.hasModtimePrecisionIssue ?? false) || dstCrypt
        if srcNeedsWindow || dstNeedsWindow {
            rec.modifyWindow = "1s"
            var affected: [String] = []
            if srcNeedsWindow { affected.append(source?.resolvedDisplayName ?? "source") }
            if dstNeedsWindow { affected.append(dest?.resolvedDisplayName ?? "destination") }
            warnings.append(PerformanceWarning(
                category: .modtimePrecision,
                message: "\(affected.joined(separator: " and ")) stores modification times with 1-second precision. Without a Modify Window, a 0.123-second difference looks like a change and causes rclone to re-transfer every file on every sync run even when no data has changed."
            ))
        }

        // Recommend IgnoreChecksum for backends with expensive per-file hash lookups.
        // pCloud's /listfolder doesn't return file hashes, so rclone calls /checksumfile
        // individually for every file that differs by modtime — a massive API bandwidth storm.
        // Crypt remotes return hash.ErrUnsupported so checksum is irrelevant for them.
        let srcExpensive = (source?.hasExpensivePerFileChecksum ?? false) || srcCrypt
        let dstExpensive = (dest?.hasExpensivePerFileChecksum ?? false) || dstCrypt
        if srcExpensive || dstExpensive {
            rec.ignoreChecksum = true
            if !srcCrypt && !dstCrypt { // Only warn for non-crypt (crypt never has hashes anyway)
                var affected: [String] = []
                if source?.hasExpensivePerFileChecksum == true { affected.append(source?.resolvedDisplayName ?? "source") }
                if dest?.hasExpensivePerFileChecksum == true { affected.append(dest?.resolvedDisplayName ?? "destination") }
                warnings.append(PerformanceWarning(
                    category: .checksumDownload,
                    message: "\(affected.joined(separator: " and ")) requires individual API calls per file for hash verification. Ignoring checksums avoids this overhead — file equality falls back to size and modification time."
                ))
            }
        }

        // A destination that may not be able to hash at all.
        //
        // SFTP and FTP carry no hash in the protocol, so rclone derives one by
        // running `md5sum` over the connection. A server that will not run
        // commands answers with an empty hash for every file — and rclone
        // compares the real source hash against "" and calls the transfer
        // "corrupted on transfer". The bytes arrived; only the verification is
        // impossible. Whether a given server can do it is not knowable from the
        // config, so this NAMES the symptom rather than pre-applying a flag.
        if dest?.mayNotSupportChecksums == true, !dstCrypt {
            warnings.append(PerformanceWarning(
                category: .checksumUnavailable,
                message: "\(dest?.resolvedDisplayName ?? "This destination") has no checksum of its own — rclone asks the server to compute one. If the server won't, transfers are reported as “corrupted on transfer” even though the files are fine. Turn on Ignore checksum if you see that."
            ))
        }

        // Crypt-to-crypt: full decrypt+re-encrypt through this device on every changed file.
        if rec.isCryptToCrypt {
            rec.useSizeOnly = true

            // Earlier versions compared the obscured `password` strings as if
            // they were content-hashes; that was wrong because rclone obscures
            // with a random nonce. We now deobscure both sides via the Reveal
            // port (`RcloneObscure`) and compare plaintexts. Three verdicts:
            //   .match   → green badge; safe to offer blob-sync optimization
            //   .differ  → red badge; surface explicitly so the user can
            //              catch a "I thought these were the same" config
            //              bug before the sync goes wrong
            //   .unknown → reveal failed or password fields missing; fall
            //              back to the generic expense warning
            let comparison: RemoteInfo.CryptKeyComparison =
                (source != nil && dest != nil) ? source!.compareCryptKeys(dest!) : .unknown

            switch comparison {
            case .match:
                warnings.append(PerformanceWarning(
                    category: .cryptToCryptSameKey,
                    message: "Both remotes use the same encryption key. You can sync the underlying encrypted blobs directly — bypassing decrypt and re-encrypt entirely — which is much faster and uses far less bandwidth."
                ))
            case .differ:
                warnings.append(PerformanceWarning(
                    category: .cryptToCryptDifferentKey,
                    message: "These two encrypted remotes use DIFFERENT passwords — their ciphertexts are not interchangeable. Rclone will decrypt every file on this device and re-encrypt it under the destination's key, consuming full bandwidth in both directions. Double-check this is intended; if you meant the destination to be a mirror of the source's encryption, recreate it with the same password."
                ))
            case .unknown:
                warnings.append(PerformanceWarning(
                    category: .cryptToCryptExpensive,
                    message: "Syncing between two encrypted remotes requires rclone to fully decrypt every file on this device and re-encrypt it for the destination, consuming full bandwidth in both directions."
                ))
            }

            // Offer the encrypted-blob optimization ONLY when keys are
            // verified to match. `.differ` and `.unknown` both block the
            // offer — the earlier behavior of offering it for any crypt
            // pair with discoverable underlying remotes was unsafe and
            // broke real-world syncs of mismatched-password crypts.
            if comparison == .match,
               let srcName = source?.cryptUnderlyingName,
               let dstName = dest?.cryptUnderlyingName {
                rec.encryptedBlobSyncAvailable = true
                rec.blobSourceRemote = srcName
                rec.blobSourcePath = source?.cryptUnderlyingPath ?? ""
                rec.blobDestRemote = dstName
                rec.blobDestPath = dest?.cryptUnderlyingPath ?? ""
            }
        }

        rec.warnings = warnings
        return rec
    }

    // MARK: - RC fetching

    private func resolveInfo(remoteName: String?) async -> RemoteInfo? {
        guard let name = remoteName, !name.isEmpty else { return nil }
        return await fetchInfo(name: name, depth: 0)
    }

    private func fetchInfo(name: String, depth: Int) async -> RemoteInfo? {
        guard depth < 4, let config = await getRCConfig(for: name) else { return nil }
        let type = config["type"] ?? "unknown"

        switch type {
        case "alias":
            let aliasTarget = config["remote"] ?? ""
            let targetName = aliasTarget.components(separatedBy: ":").first ?? ""
            if !targetName.isEmpty, let resolved = await fetchInfo(name: targetName, depth: depth + 1) {
                return RemoteInfo(name: name, type: "alias", resolvedType: resolved.resolvedType,
                                  cryptUnderlyingName: resolved.cryptUnderlyingName,
                                  cryptUnderlyingPath: resolved.cryptUnderlyingPath,
                                  obscuredPassword: resolved.obscuredPassword,
                                  obscuredPassword2: resolved.obscuredPassword2)
            }
            return RemoteInfo(name: name, type: "alias", resolvedType: "alias",
                              cryptUnderlyingName: nil, cryptUnderlyingPath: nil,
                              obscuredPassword: nil, obscuredPassword2: nil)

        case "crypt":
            let remoteField = config["remote"] ?? ""
            var underlyingName: String? = nil
            var underlyingPath: String? = nil
            var resolvedType = "crypt"

            if let colonIdx = remoteField.firstIndex(of: ":") {
                let uName = String(remoteField[remoteField.startIndex..<colonIdx])
                let uPath = String(remoteField[remoteField.index(after: colonIdx)...])
                underlyingName = uName.isEmpty ? nil : uName
                underlyingPath = uPath.isEmpty ? nil : uPath
                if let uName = underlyingName,
                   let underlyingConfig = await getRCConfig(for: uName) {
                    resolvedType = underlyingConfig["type"] ?? "crypt"
                }
            } else if !remoteField.isEmpty {
                underlyingName = remoteField
                if let underlyingConfig = await getRCConfig(for: remoteField) {
                    resolvedType = underlyingConfig["type"] ?? "crypt"
                }
            }

            return RemoteInfo(name: name, type: "crypt", resolvedType: resolvedType,
                              cryptUnderlyingName: underlyingName,
                              cryptUnderlyingPath: underlyingPath,
                              obscuredPassword: config["password"],
                              obscuredPassword2: config["password2"])

        default:
            return RemoteInfo(name: name, type: type, resolvedType: type,
                              cryptUnderlyingName: nil, cryptUnderlyingPath: nil,
                              obscuredPassword: nil, obscuredPassword2: nil)
        }
    }

    /// Encrypts a plaintext path using the crypt remote's `backend/command encode`.
    /// Returns the encrypted path (e.g. "Documents/Photos" → "abc123/def456") or nil on failure.
    func encryptPathPublic(_ path: String, cryptRemote: String) async -> String? {
        return await encryptPath(path, cryptRemote: cryptRemote)
    }

    private func encryptPath(_ path: String, cryptRemote: String) async -> String? {
        guard !path.isEmpty else { return nil }

        // backend/command expects: fs = "remoteName:", command = "encode", arg = [path]
        let params: [String: Any] = [
            "fs": "\(cryptRemote):",
            "command": "encode",
            "arg": [path]
        ]
        guard let jsonData = try? JSONSerialization.data(withJSONObject: params) else {
            return nil
        }

        let rcUrl = await Rclone.getInstance().getRcUrl()
            .appendingPathComponent("backend/command")
        var req = URLRequest(url: rcUrl)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.timeoutInterval = 8
        req.httpBody = jsonData

        let password = Rclone.getInstance().sharedPassword
        if !password.isEmpty {
            let creds = "\(defaultUser):\(password)"
            if let data = creds.data(using: .utf8) {
                req.setValue("Basic \(data.base64EncodedString())", forHTTPHeaderField: "Authorization")
            }
        }

        do {
            let (data, _) = try await CertificateTrustHelper.sharedTrustingSession.data(for: req)
            // Response is {"result": ["encrypted/path"]}
            if let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let result = json["result"] as? [String],
               let encrypted = result.first {
                return encrypted
            }
        } catch {
            print("⚠️ SyncRemoteAdvisor: failed to encrypt path '\(path)' for \(cryptRemote): \(error)")
        }
        return nil
    }

    private func getRCConfig(for name: String) async -> [String: String]? {
        guard let jsonData = try? JSONSerialization.data(withJSONObject: ["name": name]) else {
            return nil
        }
        let rcUrl = await Rclone.getInstance().getRcUrl()
            .appendingPathComponent("config/get")
        var req = URLRequest(url: rcUrl)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.timeoutInterval = 8
        req.httpBody = jsonData

        let password = Rclone.getInstance().sharedPassword
        if !password.isEmpty {
            let creds = "\(defaultUser):\(password)"
            if let data = creds.data(using: .utf8) {
                req.setValue("Basic \(data.base64EncodedString())", forHTTPHeaderField: "Authorization")
            }
        }

        do {
            let (data, _) = try await CertificateTrustHelper.sharedTrustingSession.data(for: req)
            if let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                return json.compactMapValues { $0 as? String }
            }
        } catch {
            // RC not running or remote not found — silently ignore
        }
        return nil
    }
}

// MARK: - Settings match check

extension SyncRemoteAdvisor.Recommendation {
    /// True when the provided settings fully satisfy (or exceed) all recommendations.
    func isOptimal(modifyWindow: String, useSizeOnly: Bool, ignoreChecksum: Bool) -> Bool {
        if !self.modifyWindow.isEmpty && modifyWindow != self.modifyWindow { return false }
        if self.useSizeOnly && !useSizeOnly { return false }
        if self.ignoreChecksum && !ignoreChecksum { return false }
        return true
    }
}
