//
//  OfflineMirrorEngine.swift
//  Enter Space
//
//  Mirror reconciliation + sync engine for offline pins.
//
//  Layering (kept deliberately mock-friendly):
//    OfflineRemoteInterface  — the two rclone capabilities the engine
//                              needs (recursive list, streamed file
//                              download), expressed as a protocol so
//                              tests run against an in-memory fake and
//                              never touch the network or RC server.
//    OfflineMirrorReconciler — pure diff: remote listing vs mirror
//                              index → (download set, delete set).
//                              Change detection mirrors how the app's
//                              scheduled syncs let rclone compare:
//                              size + modtime, with a modify-window so
//                              1-second-precision backends (pCloud,
//                              Dropbox, crypt) don't re-download
//                              everything.
//    OfflinePinSyncEngine    — drives one pin's sync: list, plan,
//                              stream-download added/changed files into
//                              the encrypted mirror, remove deleted
//                              ones. One-way remote → local; the mirror
//                              is a read replica, never a write source.
//
//  The production OfflineRemoteInterface (RcloneOfflineRemote) reuses
//  the same rclone machinery the rest of the app drives:
//    - POST operations/list {fs, remote, opt:{recurse:true}} for
//      listings (identical to RemoteFiles.load, plus recursion — the
//      recurse flag MUST live inside "opt" or rclone ignores it),
//    - GET /[remote:]/path on the embedded RC server for content —
//      the exact endpoint the in-app browser/preview already streams
//      from — with bytes encrypted as they arrive, so a pinned file is
//      NEVER written to disk in plaintext, even transiently. This is
//      what makes "pin a folder of an encrypted remote" safe: rclone
//      decrypts in transit over loopback, Enter Space re-encrypts
//      under the mirror DEK before anything rests.
//

import Foundation

// MARK: - Remote abstraction

/// One file or directory as the remote reports it, path relative to the
/// pin root.
struct OfflineRemoteEntry: Codable, Equatable {
    let relPath: String
    let size: Int64
    let modTime: String
    let isDir: Bool
    let mimeType: String

    init(relPath: String, size: Int64, modTime: String, isDir: Bool, mimeType: String = "application/octet-stream") {
        self.relPath = relPath
        self.size = size
        self.modTime = modTime
        self.isDir = isDir
        self.mimeType = mimeType
    }
}

/// The slice of rclone the offline engine needs. Mocked in unit tests.
protocol OfflineRemoteInterface: Sendable {
    /// Recursively list everything under `path` (remote-relative folder,
    /// "" = remote root). Returned paths are relative to `path`.
    func listRecursive(remote: String, path: String) async throws -> [OfflineRemoteEntry]

    /// Stream the content of one file. `relPath` is relative to `path`.
    /// `chunkHandler` is called with consecutive byte ranges in order.
    func downloadFile(
        remote: String,
        path: String,
        relPath: String,
        chunkHandler: (Data) throws -> Void
    ) async throws

    /// Ask the backend to release any memory it can (for the in-process
    /// rclone server: force a Go GC + return freed pages to the OS). The
    /// Go runtime holds freed pages as RSS by default, which reads as a
    /// linear memory climb across a long folder sync and OOM-kills the
    /// app. Called periodically by the sync loop. Default: no-op.
    func freeMemory() async
}

extension OfflineRemoteInterface {
    func freeMemory() async {}
}

// MARK: - Reconciler (pure)

enum OfflineMirrorReconciler {

    struct Plan: Equatable {
        /// Remote files to (re-)download: new or changed.
        var downloads: [OfflineRemoteEntry] = []
        /// Mirror relPaths to remove: gone from the remote.
        var deletions: [String] = []
        /// Files already up to date (skipped).
        var unchangedCount: Int = 0
    }

    /// Diff the remote truth against the mirror index.
    /// A file is "changed" when its size differs, or its modtime differs
    /// by more than `modifyWindow` seconds (default 1 s — matches the
    /// app-wide default the scheduled-sync engine passes to rclone).
    /// Unparseable modtimes fall back to exact string comparison.
    static func plan(
        remoteEntries: [OfflineRemoteEntry],
        localEntries: [OfflineMirrorEntry],
        modifyWindow: TimeInterval = 1.0
    ) -> Plan {
        var plan = Plan()
        let localByPath = Dictionary(uniqueKeysWithValues: localEntries.map { ($0.relPath, $0) })
        var remotePaths = Set<String>()

        for remote in remoteEntries where !remote.isDir {
            remotePaths.insert(remote.relPath)
            guard let local = localByPath[remote.relPath] else {
                plan.downloads.append(remote) // added
                continue
            }
            if local.size != remote.size || modTimesDiffer(local.modTime, remote.modTime, window: modifyWindow) {
                plan.downloads.append(remote) // changed
            } else {
                plan.unchangedCount += 1
            }
        }

        for local in localEntries where !remotePaths.contains(local.relPath) {
            plan.deletions.append(local.relPath) // removed remotely
        }
        plan.deletions.sort()
        return plan
    }

    static func modTimesDiffer(_ a: String, _ b: String, window: TimeInterval) -> Bool {
        if a == b { return false }
        guard let da = parseModTime(a), let db = parseModTime(b) else {
            return true // strings differ and at least one is unparseable
        }
        return abs(da.timeIntervalSince(db)) > window
    }

    /// rclone emits RFC 3339 timestamps, with or without fractional
    /// seconds depending on the backend.
    static func parseModTime(_ s: String) -> Date? {
        if let d = Self.fractionalFormatter.date(from: s) { return d }
        return Self.plainFormatter.date(from: s)
    }

    private static let fractionalFormatter: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()

    private static let plainFormatter: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f
    }()
}

// MARK: - Sync engine

struct OfflinePinSyncResult: Equatable {
    var downloaded: Int = 0
    var deleted: Int = 0
    var unchanged: Int = 0
    var failed: Int = 0
    var fileCount: Int = 0
    var totalBytes: Int64 = 0
    var firstError: String?
}

/// Runs one full reconcile-and-mirror pass for a pin. Stateless between
/// runs; all persistent state lives in the OfflineMirrorStore.
struct OfflinePinSyncEngine {
    let remoteInterface: OfflineRemoteInterface

    /// One-way sync: remote → encrypted mirror.
    /// - downloads added/changed files (streamed, encrypted at rest),
    /// - removes mirror entries deleted remotely,
    /// - per-file failures are recorded but don't abort the pass
    ///   (matching rclone's own keep-going semantics).
    /// One-way sync: remote → encrypted mirror.
    /// - `progress` reports, throttled by the caller, the live state of the
    ///   pass: (files completed, files to download, running file count in the
    ///   mirror, running encrypted/source bytes in the mirror). The last two
    ///   let the UI show the folder's count + size CLIMBING as files land,
    ///   instead of staying at zero until the whole folder finishes.
    func sync(
        pin: OfflinePin,
        mirror: OfflineMirrorStore,
        isCancelled: () -> Bool = { false },
        progress: (@Sendable (_ completed: Int, _ total: Int, _ runningFiles: Int, _ runningBytes: Int64) -> Void)? = nil
    ) async throws -> OfflinePinSyncResult {
        let listed = try await remoteInterface.listRecursive(remote: pin.remote, path: pin.path)
        // Media-kind filters apply to the LISTING: kinds the user
        // toggled off are treated as absent from the remote, so the
        // reconciler both skips downloading them AND prunes any
        // already-mirrored files of that kind.
        let remoteEntries = pin.syncsAllMediaKinds
            ? listed
            : listed.filter { $0.isDir || pin.includesFile(relPath: $0.relPath, mimeType: $0.mimeType) }
        let plan = OfflineMirrorReconciler.plan(
            remoteEntries: remoteEntries,
            localEntries: mirror.entries()
        )

        var result = OfflinePinSyncResult()
        result.unchanged = plan.unchangedCount

        // Deletions first — frees space before new bytes land.
        for relPath in plan.deletions {
            if isCancelled() { break }
            mirror.removeFile(relPath: relPath)
            result.deleted += 1
        }

        let totalWork = plan.downloads.count
        // Running mirror totals, advanced as each file lands so the caller can
        // publish a CLIMBING count + size mid-sync. Baseline = whatever already
        // survived in the mirror after deletions (unchanged files); each
        // successful download adds its own file + bytes on top. The final
        // values below are still recomputed from the mirror, so a mid-sync
        // estimate never leaks into the persisted totals.
        var runningFiles = mirror.fileCount()
        var runningBytes = mirror.entries().reduce(0) { $0 + $1.size }
        // Force the in-process rclone server to return freed pages to the OS
        // every N files. The Go runtime otherwise holds them as RSS, producing
        // a linear memory climb across a large folder sync that OOM-kills the
        // app (the offline-pinning leak). 16 keeps the call cheap while capping
        // how far RSS can drift between reclaims.
        let freeMemoryEvery = 16
        // A download is either a brand-new file or a re-download of a changed
        // one. For the running totals, a NEW file adds its bytes; a CHANGED
        // file's old bytes are already in `runningBytes`, so we adjust by the
        // delta. Snapshot the pre-sync sizes so the delta is exact.
        let baselineSizes: [String: Int64] = Dictionary(
            mirror.entries().map { ($0.relPath, $0.size) }, uniquingKeysWith: { a, _ in a })
        for (i, entry) in plan.downloads.enumerated() {
            if isCancelled() { break }
            progress?(i, totalWork, runningFiles, runningBytes)

            // Under memory pressure, pause before pulling the next file so the
            // system can reclaim. Bounded so a stuck flag can't stall the sync.
            var pressureWaits = 0
            while BackgroundMemory.shared.underPressure && pressureWaits < 10 {
                if isCancelled() { break }
                try? await Task.sleep(nanoseconds: 1_500_000_000)
                pressureWaits += 1
            }
            // If we backed off for pressure, reclaim before continuing.
            if pressureWaits > 0 { await remoteInterface.freeMemory() }

            let mirrorEntry = OfflineMirrorEntry(
                relPath: entry.relPath,
                size: entry.size,
                modTime: entry.modTime,
                mimeType: entry.mimeType
            )
            do {
                let writer = try mirror.makeWriter(for: mirrorEntry)
                do {
                    try await remoteInterface.downloadFile(
                        remote: pin.remote,
                        path: pin.path,
                        relPath: entry.relPath
                    ) { chunk in
                        try writer.append(chunk)
                    }
                    try writer.finish()
                    result.downloaded += 1
                    // Advance the live mirror totals for this freshly-landed
                    // file: a new file adds one to the count, a re-download of
                    // a changed file only adjusts bytes by the size delta.
                    if let oldSize = baselineSizes[entry.relPath] {
                        runningBytes += entry.size - oldSize
                    } else {
                        runningFiles += 1
                        runningBytes += entry.size
                    }
                } catch {
                    writer.abort()
                    throw error
                }
            } catch {
                result.failed += 1
                if result.firstError == nil {
                    result.firstError = "\(entry.relPath): \(error.localizedDescription)"
                }
            }

            // Periodic reclaim so rclone's RSS can't ramp across the batch.
            if (i + 1) % freeMemoryEvery == 0 {
                await remoteInterface.freeMemory()
            }
        }
        progress?(totalWork, totalWork, runningFiles, runningBytes)
        // Final reclaim after the whole pass.
        await remoteInterface.freeMemory()

        result.fileCount = mirror.fileCount()
        result.totalBytes = mirror.entries().reduce(0) { $0 + $1.size }
        return result
    }
}

// MARK: - Production rclone-backed remote

/// Real OfflineRemoteInterface speaking to the embedded rclone RC
/// server — the same server, auth, and endpoints every other transfer
/// surface in the app already uses.
struct RcloneOfflineRemote: OfflineRemoteInterface {

    /// rclone listing entry as returned by operations/list.
    private struct ListResponse: Decodable {
        let list: [Item]
        struct Item: Decodable {
            let Path: String
            let Name: String
            let Size: Int64
            let MimeType: String?
            let ModTime: String
            let IsDir: Bool
        }
    }

    /// The operations/list request body. IMPORTANT: rclone's RC API reads
    /// listing options from a nested "opt" object (camelCase keys) — a
    /// top-level "recurse" key is silently IGNORED, which made every pin
    /// mirror only the loose files at the pin root (subfolders never
    /// downloaded; the build-849 "Keep Offline doesn't download the
    /// folder" bug). Same shape as SpotlightIndexManager / SecureDrop /
    /// PhotosBackupManager use.
    static func listPayload(remote: String, path: String) -> [String: Any] {
        [
            "fs": "\(remote):",
            "remote": OfflinePin.normalize(path),
            "opt": [
                "recurse": true,
                "filesOnly": true,
                "noModTime": false,
                "noMimeType": false,
            ],
        ]
    }

    /// True when (pinPath, relPath) has the shape of a single-file pin: the
    /// mirrored name is the pin's own last path component.
    static func mayBeSingleFilePin(pinPath: String, relPath: String) -> Bool {
        !pinPath.isEmpty && !relPath.contains("/") && (pinPath as NSString).lastPathComponent == relPath
    }

    /// Remote-relative path to fetch for a mirrored entry.
    static func downloadPath(pinPath: String, relPath: String, pinIsFile: Bool) -> String {
        if pinIsFile { return pinPath }
        return pinPath.isEmpty ? relPath : "\(pinPath)/\(relPath)"
    }

    func listRecursive(remote: String, path: String) async throws -> [OfflineRemoteEntry] {
        let pinPath = OfflinePin.normalize(path)
        let opts = Self.listPayload(remote: remote, path: pinPath)
        let jsonData = try JSONSerialization.data(withJSONObject: opts)
        // Retry the listing on transient backend hiccups (flaky providers like
        // pCloud intermittently return "Internal error. Try again later. (5000)")
        // so one blip doesn't abort the entire pin sync before it starts.
        var decoded: ListResponse?
        var lastError: Error?
        for attempt in 0..<3 {
            do {
                decoded = try await Rclone.getInstance().requestAsync(
                    queryString: "operations/list",
                    jsonData: jsonData,
                    timeout: 300,
                    decodeAs: ListResponse.self
                )
                if decoded != nil { lastError = nil; break }
            } catch {
                lastError = error
            }
            if attempt < 2 { try? await Task.sleep(nanoseconds: UInt64(attempt + 1) * 2_000_000_000) }
        }
        // SINGLE-FILE PINS on backends that refuse to list a file at all (local,
        // SFTP, SMB: "not a directory") rather than returning nothing.
        if decoded == nil, !pinPath.isEmpty, let single = try? await statSingleFile(remote: remote, path: pinPath) {
            return [single]
        }
        if let lastError, decoded == nil { throw lastError }
        guard let decoded else {
            throw NSError(domain: "OfflinePin", code: -1,
                          userInfo: [NSLocalizedDescriptionKey: "Empty listing response for \(remote):\(pinPath)"])
        }
        // operations/list returns Path relative to `fs` (i.e. including
        // the pin path prefix). Strip it so the engine sees pin-relative
        // paths.
        let prefix = pinPath.isEmpty ? "" : pinPath + "/"
        let entries: [OfflineRemoteEntry] = decoded.list.compactMap { item in
            var rel = item.Path
            if !prefix.isEmpty {
                guard rel.hasPrefix(prefix) || rel == pinPath else { return nil }
                rel = rel == pinPath ? "" : String(rel.dropFirst(prefix.count))
            }
            guard !rel.isEmpty else { return nil }
            return OfflineRemoteEntry(
                relPath: rel,
                size: item.Size,
                modTime: item.ModTime,
                isDir: item.IsDir,
                mimeType: item.MimeType ?? "application/octet-stream"
            )
        }
        // SINGLE-FILE PINS: listing a FILE path returns nothing (operations/list
        // lists a directory's contents). When the pin is a lone file, fall back
        // to stat-ing it and mirroring just that one file under its own name.
        if entries.isEmpty, !pinPath.isEmpty, let single = try? await statSingleFile(remote: remote, path: pinPath) {
            return [single]
        }
        return entries
    }

    /// Resolve a single FILE pin via operations/stat → a one-item mirror list
    /// (relPath = the file's own name). Returns nil for folders / non-existent.
    private func statSingleFile(remote: String, path: String) async throws -> OfflineRemoteEntry? {
        struct StatResponse: Decodable {
            struct Item: Decodable {
                let Size: Int64
                let MimeType: String?
                let ModTime: String
                let IsDir: Bool
            }
            let item: Item?
        }
        let opts: [String: Any] = ["fs": "\(remote):", "remote": path]
        let jsonData = try JSONSerialization.data(withJSONObject: opts)
        let decoded: StatResponse? = try await Rclone.getInstance().requestAsync(
            queryString: "operations/stat", jsonData: jsonData, timeout: 60,
            decodeAs: StatResponse.self)
        guard let item = decoded?.item, !item.IsDir else { return nil }
        return OfflineRemoteEntry(
            relPath: (path as NSString).lastPathComponent,
            size: item.Size,
            modTime: item.ModTime,
            isDir: false,
            mimeType: item.MimeType ?? "application/octet-stream")
    }

    func downloadFile(
        remote: String,
        path: String,
        relPath: String,
        chunkHandler: (Data) throws -> Void
    ) async throws {
        let pinPath = OfflinePin.normalize(path)
        // A single-FILE pin mirrors its file under the file's own name
        // (statSingleFile), so `relPath` repeats the pin's last component and
        // the file is the pin path itself — not "<file>/<file>", which no
        // remote has. Only that name coincidence costs a stat.
        var pinIsFile = false
        if Self.mayBeSingleFilePin(pinPath: pinPath, relPath: relPath) {
            pinIsFile = (try? await statSingleFile(remote: remote, path: pinPath)) != nil
        }
        let fullPath = Self.downloadPath(pinPath: pinPath, relPath: relPath, pinIsFile: pinIsFile)

        // Build the rclone HTTP-serve URL: GET {rc}/[remote:]/full/path.
        let rcUrl = await Rclone.getInstance().getRcUrl()
        guard var components = URLComponents(url: rcUrl, resolvingAgainstBaseURL: false) else {
            throw NSError(domain: "OfflinePin", code: -2,
                          userInfo: [NSLocalizedDescriptionKey: "Bad RC URL"])
        }
        let encodedPath = fullPath.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? fullPath
        let encodedRemote = remote.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? remote
        components.percentEncodedPath = "/%5B\(encodedRemote):%5D/\(encodedPath)"
        guard let url = components.url else {
            throw NSError(domain: "OfflinePin", code: -2,
                          userInfo: [NSLocalizedDescriptionKey: "Could not build download URL for \(fullPath)"])
        }

        let password = Rclone.getInstance().sharedPassword
        let authHeader: String? = {
            guard !password.isEmpty,
                  let loginData = "\(defaultUser):\(password)".data(using: .utf8) else { return nil }
            return "Basic \(loginData.base64EncodedString())"
        }()

        // A single GET for the whole file makes the IN-PROCESS rclone server
        // materialize the ENTIRE object in its Go heap before/while serving it —
        // a 3.3 GB .mp4 pushed the app straight past the per-process limit
        // (confirmed: footprint spiked to ≈ file size, no per-byte buffering on
        // our side could've caused it). Both the HTTP-serve GET and the
        // readFileNative bridge hit this.
        //
        // Fix: pull the file in bounded WINDOWS via HTTP Range. rclone serves
        // with http.ServeContent, which honors Range and returns 206 — reading
        // only the requested slice, so rclone (and us) only ever hold one window.
        // Each window streams to a temp file (download(for:)), gets read into the
        // encrypting writer in 1 MiB chunks, and is deleted before the next.
        let windowSize: Int64 = 16 * 1024 * 1024 // 16 MiB per range
        var offset: Int64 = 0
        var windowIndex = 0

        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        config.httpMaximumConnectionsPerHost = 1

        while true {
            // Download one window, retrying transient backend hiccups (flaky
            // providers like pCloud return intermittent 5xx "try again later").
            var http: HTTPURLResponse!
            var tempURL: URL!
            var lastError: Error?
            var got = false
            for attempt in 0..<3 {
                var request = URLRequest(url: url)
                request.timeoutInterval = 3600
                if let authHeader { request.setValue(authHeader, forHTTPHeaderField: "Authorization") }
                // Ask rclone to close the connection after each window so its serve
                // handler (and the crypt reader it opened) is torn down immediately
                // rather than lingering on a kept-alive connection.
                request.setValue("close", forHTTPHeaderField: "Connection")
                request.setValue("bytes=\(offset)-\(offset + windowSize - 1)", forHTTPHeaderField: "Range")

                // Fresh session per window, invalidated right after, so rclone
                // releases the serve handle and nothing is retained across windows.
                let session = URLSession(
                    configuration: config,
                    delegate: SelfSignedCertificateTrustDelegate(),
                    delegateQueue: nil)
                do {
                    let (t, response) = try await session.download(for: request)
                    session.invalidateAndCancel()
                    guard let h = response as? HTTPURLResponse else {
                        try? FileManager.default.removeItem(at: t)
                        throw NSError(domain: "OfflinePin", code: -4,
                                      userInfo: [NSLocalizedDescriptionKey: "No HTTP response for \(fullPath)"])
                    }
                    // 5xx = transient server/backend error → back off and retry.
                    if h.statusCode >= 500, attempt < 2 {
                        try? FileManager.default.removeItem(at: t)
                        lastError = NSError(domain: "OfflinePin", code: h.statusCode,
                                            userInfo: [NSLocalizedDescriptionKey: "HTTP \(h.statusCode) for \(fullPath)"])
                        try? await Task.sleep(nanoseconds: UInt64(attempt + 1) * 1_000_000_000)
                        continue
                    }
                    http = h; tempURL = t; got = true
                    break
                } catch {
                    session.invalidateAndCancel()
                    lastError = error
                    if attempt < 2 { try? await Task.sleep(nanoseconds: UInt64(attempt + 1) * 1_000_000_000) }
                }
            }
            guard got else { throw lastError ?? OfflineMirrorError.missingFile(fullPath) }
            defer { try? FileManager.default.removeItem(at: tempURL) }

            // 206 = partial (expected). 200 = server ignored Range and sent
            // the whole file from the start. 416 = the RFC answer to a range
            // that starts past EOF — kept for servers that give it, but NOT
            // how this loop actually ends against rclone: measured on 1.75.0,
            // a window starting exactly at EOF comes back 206 with an EMPTY
            // body and a backwards Content-Range
            // ("bytes 33554432-33554431/33554432"), so the short-window rule
            // further down is what terminates a file whose size is an exact
            // multiple of windowSize. Covered live by
            // RealRcloneRemoteTests.testRealRangedWindowDownloadStitchesWindowsByteExact.
            if http.statusCode == 416 { break }
            guard http.statusCode == 206 || http.statusCode == 200 else {
                throw NSError(domain: "OfflinePin", code: http.statusCode,
                              userInfo: [NSLocalizedDescriptionKey: "Download failed (HTTP \(http.statusCode)) for \(fullPath)"])
            }

            // Stream this window's bytes into the encrypting writer (1 MiB reads).
            // F_NOCACHE so reading the temp file back doesn't populate the buffer
            // cache (clean file pages still count against the jetsam footprint).
            let handle = try FileHandle(forReadingFrom: tempURL)
            _ = fcntl(handle.fileDescriptor, F_NOCACHE, 1)
            var windowBytes: Int64 = 0
            while true {
                let chunk = try autoreleasepool { try handle.read(upToCount: 1024 * 1024) }
                guard let chunk, !chunk.isEmpty else { break }
                windowBytes += Int64(chunk.count)
                try chunkHandler(chunk)
            }
            try? handle.close()

            // 200 = whole file delivered in one shot (small file, or server
            // without Range support); we're done. A short 206 = last window.
            if http.statusCode == 200 || windowBytes < windowSize { break }
            offset += windowBytes
            windowIndex += 1

            // Periodically nudge the in-process rclone server to GC between
            // windows (cheap; keeps its serve-side memory tidy on a long file).
            if windowIndex % 8 == 0 { await freeMemory() }
        }
    }

    /// Force the in-process rclone server to GC freed memory. Best-effort —
    /// failures are ignored. `core/gc` is the rclone RC garbage-collect command
    /// (verified present in the embedded build); it triggers a runtime GC so the
    /// scavenger can return pages to the OS between batches.
    func freeMemory() async {
        struct Empty: Decodable {}
        _ = try? await Rclone.getInstance().requestAsync(
            queryString: "core/gc",
            jsonData: nil,
            timeout: 20,
            decodeAs: Empty.self)
    }
}
