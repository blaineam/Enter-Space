//
//  CBZGalleryOpener.swift
//  Enter Space
//
//  Bridges the Media Gallery surface to CBZ comic archives. Opening a CBZ
//  extracts it under a temp cache directory and constructs a
//  `MediaGalleryTarget.local(…)` whose `orderedFileNames` is the
//  natural-sorted page list — the existing gallery loader then renders
//  the pages in proper reading order.
//

import Foundation
import SwiftUI
import CryptoKit
import os.log

#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif

/// Subsystem-tagged log so iOS unified-log search by category can pull
/// just the comic-archive flow when diagnosing remote-open failures.
private let cbzLog = OSLog(subsystem: "com.blainemiller.ReSpace", category: "ComicArchive")

/// Lightweight info-level logger for the comic-archive flow. Searchable
/// in Console.app / `log show` via subsystem=com.blainemiller.ReSpace
/// category=ComicArchive. Cheap; safe to leave in production.
private func cbzDiag(_ msg: String) {
    os_log("%{public}@", log: cbzLog, type: .info, msg)
}

/// Cross-platform handle to a freshly-extracted comic archive. Carries
/// everything a presenter needs to drive a paging gallery and persist
/// per-page bookmarks. iOS/macOS callers convert this into a
/// `MediaGalleryTarget`; tvOS uses it directly via `TVComicGalleryView`.
public struct ComicSession {
    /// On-disk folder containing the encrypted page files.
    public let folderURL: URL
    /// Page filenames in natural reading order. Each maps to a file in
    /// `folderURL` containing AES-GCM ciphertext.
    public let pages: [String]
    /// `ComicSessionRegistry` handle — look up the in-memory session key
    /// via `ComicSessionRegistry.shared.session(for: sessionID)`.
    public let sessionID: UUID
    /// Same folder as `folderURL`; surfaced separately so presenters
    /// have a clear "wipe this on close" path (and so the field name
    /// matches `MediaGalleryTarget.cleanupPath`).
    public let cleanupPath: String
    /// Display title for the gallery (typically the archive's basename).
    public let title: String
    /// Stable cross-device identity for `PlaybackPositionStore` bookmarks.
    public let sourceRemote: String
    public let sourcePath: String
}

enum CBZGalleryOpener {

    /// Recognised comic-archive extensions we can extract today. CB7 uses
    /// PLzmaSDK (Apache 2.0 / LZMA SDK public domain). CBR uses the
    /// vendored UnrarKit (BSD-2-clause Obj-C wrapper around RARLAB unrar,
    /// which is permissively licensed for decompression-only use).
    static let supportedExtensions: Set<String> = ["cbz", "cbt", "cb7", "cbr"]

    /// Extensions we *show* as comic archives in the UI, even if some
    /// aren't supported yet (so the user knows what they are looking at).
    static let knownComicExtensions: Set<String> = ["cbz", "cbr", "cb7", "cbt"]

    static func isComicArchiveFile(_ filename: String) -> Bool {
        let ext = (filename as NSString).pathExtension.lowercased()
        return knownComicExtensions.contains(ext)
    }

    static func isSupportedComicArchive(_ filename: String) -> Bool {
        let ext = (filename as NSString).pathExtension.lowercased()
        return supportedExtensions.contains(ext)
    }

    // MARK: - Local

    /// Build a gallery target for a local comic archive (.cbz / .cbt /
    /// .cb7 / .cbr). Extraction runs on a background queue. The pages
    /// are AES-256-GCM-sealed with a freshly generated session key — no
    /// plaintext page bytes touch disk. The key lives only in memory,
    /// registered with `ComicSessionRegistry`, and is released when the
    /// gallery window closes. The resulting target carries:
    ///   - `cleanupPath` → the encrypted-pages folder, wiped on close
    ///   - `comicSessionID` → handle the gallery loader uses to look up
    ///     the session key + page list and build EncryptedComicPageMediaItems
    ///   - `comicSourceRemote/Path` → stable cross-device identity used
    ///     by PlaybackPositionStore to persist the current page across
    ///     devices via iCloud KVS. Defaults to ("local", url.path) for
    ///     local files; callers opening a remote-downloaded archive
    ///     should pass the SOURCE remote+path via `sourceRemote`/`sourcePath`.
    static func openLocal(url: URL,
                          title: String? = nil,
                          sourceRemote: String? = nil,
                          sourcePath: String? = nil) async throws -> ComicSession {
        let ext = url.pathExtension.lowercased()
        let sessionKey = SymmetricKey(size: .bits256)

        let (folderURL, pages) = try await Task.detached(priority: .userInitiated) {
            () -> (URL, [String]) in
            switch ext {
            case "cbz":
                return try CBZArchive.extract(zipURL: url, encryptionKey: sessionKey)
            case "cbt":
                return try CBTArchive.extract(tarURL: url, encryptionKey: sessionKey)
            case "cb7":
                return try CB7Archive.extract(sevenZipURL: url, encryptionKey: sessionKey)
            case "cbr":
                return try CBRArchive.extract(rarURL: url, encryptionKey: sessionKey)
            default:
                throw NSError(domain: "CBZGalleryOpener", code: -3,
                              userInfo: [NSLocalizedDescriptionKey: "Unsupported comic archive: .\(ext)"])
            }
        }.value

        let comicTitle = title ?? url.deletingPathExtension().lastPathComponent
        let registryPages = pages.map { name in
            ComicSessionRegistry.Page(
                encryptedURL: folderURL.appendingPathComponent(name),
                displayFilename: name
            )
        }
        let sessionID = ComicSessionRegistry.shared.register(key: sessionKey, pages: registryPages)

        // Bookmark identity. Defaults to ("local", url.path) when no
        // explicit source is provided (i.e. LocalFilesView tap). Remote
        // callers pass through the actual source remote+path so the
        // iCloud KVS bookmark follows the file across devices.
        let bookmarkRemote = sourceRemote ?? "local"
        let bookmarkPath = sourcePath ?? url.path

        return ComicSession(
            folderURL: folderURL,
            pages: pages,
            sessionID: sessionID,
            cleanupPath: folderURL.path,
            title: comicTitle,
            sourceRemote: bookmarkRemote,
            sourcePath: bookmarkPath
        )
    }

    // MARK: - Remote

    /// Download a remote comic archive to a one-shot temp file, extract it
    /// (encrypting pages in memory as it goes), and immediately wipe the
    /// downloaded plaintext archive. The plaintext archive lives on disk
    /// ONLY during the extract step, and is deleted before this function
    /// returns — success or failure.
    static func openRemote(remote: String,
                           file: RemoteFile,
                           decodeBase64Names: Bool = false,
                           progress: Progress? = nil) async throws -> ComicSession {
        cbzDiag("openRemote START remote=\(remote) path=\(file.path) name=\(file.name) size=\(file.size)")
        let downloadedURL = try await downloadRemoteCBZ(remote: remote, file: file, progress: progress)
        let downloadedExists = FileManager.default.fileExists(atPath: downloadedURL.path)
        let downloadedSize = (try? FileManager.default.attributesOfItem(atPath: downloadedURL.path)[.size] as? Int64) ?? nil
        cbzDiag("openRemote download returned localURL=\(downloadedURL.path) exists=\(downloadedExists) size=\(downloadedSize ?? -1)")
        // Guarantee the plaintext download is removed regardless of how we
        // exit (extract throws, openLocal throws, etc.).
        defer {
            try? FileManager.default.removeItem(at: downloadedURL)
        }
        let display = decodeBase64Names ? file.decodedDisplayName : file.name
        let title = ((display as NSString).deletingPathExtension)
        do {
            // Pass the SOURCE remote+path through so the gallery's page
            // bookmark is keyed by the user-facing archive identity, not
            // the per-open random-UUID temp file we just downloaded into.
            let session = try await openLocal(
                url: downloadedURL,
                title: title.isEmpty ? file.name : title,
                sourceRemote: remote,
                sourcePath: file.path
            )
            cbzDiag("openRemote openLocal SUCCESS — gallery target ready")
            return session
        } catch {
            let stillExists = FileManager.default.fileExists(atPath: downloadedURL.path)
            let siblings = (try? FileManager.default.contentsOfDirectory(atPath: downloadedURL.deletingLastPathComponent().path)) ?? []
            cbzDiag("openRemote openLocal THREW: \(error) downloadedExists=\(stillExists) path=\(downloadedURL.path) siblings=\(siblings)")
            throw error
        }
    }

    /// Download the comic archive into the flat `CBZDownloads/` folder
    /// under the system temp directory. Filenames carry a short UUID
    /// prefix so concurrent opens (rare) can't trample each other and
    /// each call's `defer` deletes exactly its own file.
    ///
    /// Earlier builds (804–810) created a fresh UUID-named *subfolder*
    /// per download. That broke remote CBZ open on iOS — the rclone
    /// Go-side write to a brand-new subdir created moments earlier from
    /// Swift's FileManager returned success but the file wasn't visible
    /// to a follow-up `FileManager.fileExists` check (Swift/Go process
    /// boundary or sandbox sync issue). Match QuickLook's flat layout
    /// (`getQuickLookTempDirectory()`) which is the known-good iOS
    /// rclone download pattern in this app.
    ///
    /// Cleanup story:
    ///   - openRemote's `defer` deletes this download's file as soon
    ///     as the extract step returns
    ///   - app launch sweeps the whole `CBZDownloads/` folder
    ///     (see `configureMediaStreamHeaders`) for any orphans from
    ///     crash-interrupted opens
    private static func downloadRemoteCBZ(remote: String,
                                          file: RemoteFile,
                                          progress: Progress?) async throws -> URL {
        let downloadsRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("CBZDownloads", isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: downloadsRoot, withIntermediateDirectories: true)
        } catch {
            os_log("downloadRemoteCBZ: createDirectory failed for %{public}@ err=%{public}@",
                   log: cbzLog, type: .error, downloadsRoot.path, String(describing: error))
            throw NSError(domain: "CBZGalleryOpener", code: -4,
                          userInfo: [NSLocalizedDescriptionKey: "Could not create temp folder for download: \(error.localizedDescription)"])
        }

        // ASCII-only filename. Earlier revisions interpolated `file.name`
        // into the on-disk path, which exposes us to NFC/NFD normalisation
        // drift between Swift's `appendingPathComponent` and the iOS rclone
        // Go-side write — the bytes would land at one normalisation form
        // and Swift's later `fileExists` check would look at the other.
        // Using a pure-hex UUID filename keeps both sides byte-identical.
        let ext = (file.name as NSString).pathExtension.lowercased()
        let onDiskName = "\(UUID().uuidString).\(ext.isEmpty ? "cbz" : ext)"
        let localURL = downloadsRoot.appendingPathComponent(onDiskName)

        // Build the rclone RC URL directly so we can capture the real
        // failure cause. `RemoteFiles.download` collapses every URLError
        // into NSFileProviderError(.noSuchItem) ("The file doesn't
        // exist") which gives us zero diagnostic value — we need the
        // underlying error (HTTP status, network error, etc.).
        let rcUrl = await Rclone.getInstance().getRcUrl()
        let remotePathClean = file.path.trimmingCharacters(in: ["/"]).precomposedStringWithCanonicalMapping
        guard var components = URLComponents(url: rcUrl, resolvingAgainstBaseURL: false) else {
            cbzDiag("URLComponents failed for rcUrl=\(rcUrl)")
            throw NSError(domain: "CBZGalleryOpener", code: -2,
                          userInfo: [NSLocalizedDescriptionKey: "Invalid rclone RC URL"])
        }
        let encodedRemote = remote.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? remote
        let encodedRemotePath = remotePathClean.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? remotePathClean
        components.percentEncodedPath = "/%5B\(encodedRemote):%5D/\(encodedRemotePath)"
        guard let targetURL = components.url else {
            cbzDiag("Failed to build targetURL from rcUrl=\(rcUrl) remote=\(remote) path=\(remotePathClean)")
            throw NSError(domain: "CBZGalleryOpener", code: -2,
                          userInfo: [NSLocalizedDescriptionKey: "Failed to construct download URL"])
        }

        cbzDiag("downloadRemoteCBZ remote=\(remote) targetURL=\(targetURL.absoluteString) localURL=\(localURL.path)")

        // Direct URLSession download — mirrors `URL.streamData` but
        // inline so we catch and surface the actual error.
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 120
        config.timeoutIntervalForResource = 3600
        config.waitsForConnectivity = true
        let session = URLSession(configuration: config,
                                  delegate: SelfSignedCertificateTrustDelegate(),
                                  delegateQueue: nil)
        var request = URLRequest(url: targetURL)
        let loginString = "\(defaultUser):\(Rclone.getInstance().sharedPassword)"
        if let loginData = loginString.data(using: .utf8) {
            request.setValue("Basic \(loginData.base64EncodedString())", forHTTPHeaderField: "Authorization")
        }
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.setValue("keep-alive", forHTTPHeaderField: "Connection")

        let downloadProgress = progress ?? Progress(totalUnitCount: 100)
        downloadProgress.kind = .file
        downloadProgress.fileOperationKind = .downloading

        // Explicit URLSessionDownloadTask + KVO on `task.progress` + move
        // inside the completion handler. We tried
        // `session.download(for:delegate:)` first but its task delegate
        // never received `didWriteData` callbacks for our self-signed-
        // cert session on iOS, so the HUD sat at 0% until the download
        // finished. KVO on the task's built-in NSProgress is the older
        // but rock-solid path: the system updates that progress as bytes
        // arrive, regardless of the async API surface.
        //
        // CRITICAL: URLSessionDownloadTask deletes the downloaded temp
        // file the moment the completion handler returns. The moveItem
        // MUST happen inside the handler — not after the await — or
        // we'd be moving an already-deleted file.
        let response: URLResponse
        do {
            response = try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<URLResponse, Error>) in
                var observation: NSKeyValueObservation? = nil
                let task = session.downloadTask(with: request) { url, resp, err in
                    observation?.invalidate()
                    observation = nil
                    if let err = err {
                        continuation.resume(throwing: err)
                        return
                    }
                    guard let url = url, let resp = resp else {
                        continuation.resume(throwing: NSError(
                            domain: "CBZGalleryOpener", code: -6,
                            userInfo: [NSLocalizedDescriptionKey: "Download returned neither URL nor error"]
                        ))
                        return
                    }
                    // Move BEFORE returning so the temp file isn't reaped.
                    do {
                        try? FileManager.default.removeItem(at: localURL)
                        try FileManager.default.moveItem(at: url, to: localURL)
                        continuation.resume(returning: resp)
                    } catch {
                        continuation.resume(throwing: NSError(
                            domain: "CBZGalleryOpener", code: -8,
                            userInfo: [NSLocalizedDescriptionKey:
                                "Could not move downloaded file: \(error.localizedDescription)"]))
                    }
                }
                // Mirror task.progress.fractionCompleted into the caller's
                // Progress. URLSession updates task.progress with real
                // byte counts as data arrives; we forward that so the
                // HUD reflects the actual download.
                observation = task.progress.observe(\.fractionCompleted, options: [.new]) { tp, _ in
                    let total = tp.totalUnitCount > 0 ? tp.totalUnitCount : 100
                    if downloadProgress.totalUnitCount != total {
                        downloadProgress.totalUnitCount = total
                    }
                    downloadProgress.completedUnitCount = Int64(tp.fractionCompleted * Double(total))
                }
                task.resume()
            }
        } catch {
            cbzDiag("URLSession download THREW \(String(describing: error))")
            try? FileManager.default.removeItem(at: localURL)
            throw NSError(domain: "CBZGalleryOpener", code: -6,
                          userInfo: [NSLocalizedDescriptionKey: "Download failed: \(error.localizedDescription)"])
        }

        guard let http = response as? HTTPURLResponse else {
            cbzDiag("non-HTTP response: \(response)")
            try? FileManager.default.removeItem(at: localURL)
            throw NSError(domain: "CBZGalleryOpener", code: -6,
                          userInfo: [NSLocalizedDescriptionKey: "Non-HTTP response from rclone"])
        }
        cbzDiag("HTTP status=\(http.statusCode) content-length=\(http.value(forHTTPHeaderField: "Content-Length") ?? "?")")

        guard (200...299).contains(http.statusCode) else {
            let bodyData = (try? Data(contentsOf: localURL)) ?? Data()
            let bodySnippet = String(data: bodyData.prefix(500), encoding: .utf8) ?? "<binary \(bodyData.count) bytes>"
            cbzDiag("HTTP error \(http.statusCode) body: \(bodySnippet)")
            try? FileManager.default.removeItem(at: localURL)
            throw NSError(domain: "CBZGalleryOpener", code: -7,
                          userInfo: [NSLocalizedDescriptionKey: "rclone returned HTTP \(http.statusCode): \(bodySnippet)"])
        }

        let size = (try? FileManager.default.attributesOfItem(atPath: localURL.path)[.size] as? Int64) ?? nil
        cbzDiag("download SUCCESS localURL=\(localURL.path) size=\(size ?? -1)")
        return localURL
    }

}


