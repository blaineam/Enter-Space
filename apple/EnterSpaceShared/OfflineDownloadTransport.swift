//
//  OfflineDownloadTransport.swift
//  EnterSpaceShared
//
//  How an offline download actually moves bytes — and why it is no longer
//  `rclone_copyTo`.
//
//  THE OLD PATH AND ITS THREE DEAD ENDS
//  `OfflineDownloadManager` used to call
//  `DirectRcloneInterface.downloadFile(remote:remotePath:localPath:)`, which
//  is `rclone_copyTo` on `goOperationsQueue`. That queue is SERIAL and every
//  Go call in the app funnels through it (see the comment block at
//  DirectRcloneInterface.swift:266). So:
//    1. downloads could never run in parallel — two would simply stack;
//    2. worse, one running download blocked every OTHER rclone call in the
//       app (listings, thumbnails, scans) for its whole duration;
//    3. `rclone_copyTo` is a blocking C call with no context: it cannot be
//       cancelled, cannot be paused, and reports no progress, which is why
//       progress used to be inferred by polling a temp directory's size and
//       why cancelling the active item could only DISCARD it after the fact.
//
//  THE PATH TAKEN INSTEAD — already shipping, twice
//  Theater plays remote video by pointing AVPlayer at the loopback rclone RC
//  server (`https://127.0.0.1:<httpsPort>/[remote:]/path`, basic auth) on
//  iOS, macOS AND tvOS, and `OfflineMirrorEngine.downloadFile` pulls whole
//  files from that same endpoint in bounded HTTP Range windows. rclone serves
//  it with `http.ServeContent`, which honours `Range` and answers 206.
//
//  Everything the feature needed falls out of that:
//    • PARALLEL — URLSession, not the serial Go queue.
//    • PAUSE/RESUME — a resume is just the next `Range: bytes=<offset>-`;
//      bytes already on disk are kept, never re-fetched locally.
//    • CANCEL — cancelling the Swift task cancels the transfer mid-window.
//    • PROGRESS — real byte counts, polled off the live task, so speed and
//      "412 MB of 1.2 GB" are measured rather than guessed.
//
//  WHAT A PAUSE ACTUALLY COSTS. A window is appended to the part file only
//  once it has fully arrived, so pausing loses the window in flight — at most
//  16 MiB, a couple of seconds on any link worth downloading over. It is not
//  hidden: the paused row reports the bytes that are genuinely on disk
//  ("Paused · 412 MB of 1.2 GB kept"), so the figure the user reads is the
//  figure the resume starts from, never a rounded-up promise.
//
//  AND WHAT IT COSTS ON THE WIRE. rclone opens the object with a RangeOption;
//  backends that can seek (nearly all of them — S3 Range, Drive Range, SFTP
//  seek, FTP REST) serve the tail directly. A backend that cannot makes
//  rclone read and discard up to the offset on ITS side. Either way we ask
//  for and receive only the tail, and the local partial is always reused —
//  the difference is the provider's time, not the user's bytes.
//
//  WINDOWS ARE NOT OPTIONAL. A single un-ranged GET makes the in-process
//  rclone server materialize the ENTIRE object in its Go heap — a 3.3 GB mp4
//  pushed the app straight past the per-process limit. The 16 MiB window is
//  carried over verbatim from the reader that fixed that.
//
//  Compiles on iOS, macOS AND tvOS; value types are explicitly `nonisolated`
//  for the tvOS default-MainActor target.
//

#if !FILE_PROVIDER_EXTENSION

import Foundation

// MARK: - Window result

/// What one Range window learned. The manager keeps `totalBytes` and
/// `validator` on the part's sidecar so a later resume can prove it is still
/// appending to the same object.
public nonisolated struct OfflineWindowResult: Sendable, Equatable {
    /// Bytes appended to the part file by this window.
    public var bytesWritten: Int64
    /// Object length the response could vouch for (`Content-Range`'s total,
    /// else `Content-Length` on a 200), or nil when the server said neither.
    public var totalBytes: Int64?
    /// The server answered 206 to our ranged ask — a resume from a byte
    /// offset genuinely continues rather than restarting.
    ///
    /// rclone serves with `http.ServeContent`, which honours Range for every
    /// backend, so this is true in practice; false is the guard against a
    /// server that does not, and in THAT case the body restarts at byte zero,
    /// which must never be appended to a partial.
    public var honoredRange: Bool
    /// `ETag`, else `Last-Modified` — the weak validator used to notice the
    /// object changing underneath a paused download.
    public var validator: String?
    /// This window ran to the end of the object.
    public var reachedEnd: Bool

    public init(bytesWritten: Int64, totalBytes: Int64?, honoredRange: Bool,
                validator: String?, reachedEnd: Bool) {
        self.bytesWritten = bytesWritten
        self.totalBytes = totalBytes
        self.honoredRange = honoredRange
        self.validator = validator
        self.reachedEnd = reachedEnd
    }
}

/// The byte-moving seam. Production is `RcloneRangeTransport`; the queue
/// tests drive a fake so the state machine can be exercised with no rclone,
/// no network and no remote.
public protocol OfflineDownloadTransport: Sendable {
    /// Append at most `maxBytes` starting at `offset` to `partURL`, creating
    /// it if absent. `onProgress` receives the running byte count for THIS
    /// window (not the whole file) and may be called from any thread.
    ///
    /// Throws `CancellationError` when the surrounding task is cancelled;
    /// the part file is left holding whatever landed before that, which is a
    /// valid prefix and is exactly what a resume picks up from.
    func fetchWindow(
        remote: String,
        path: String,
        offset: Int64,
        maxBytes: Int64,
        appendingTo partURL: URL,
        onProgress: @escaping @Sendable (Int64) -> Void
    ) async throws -> OfflineWindowResult
}

public nonisolated enum OfflineTransportError: LocalizedError {
    case badURL(String)
    case httpStatus(Int, String)
    case noResponse(String)
    /// The object changed on the remote while a download was paused.
    case objectChanged(String)

    public var errorDescription: String? {
        switch self {
        case .badURL(let path):
            return String(localized: "Couldn't build a download address for \(path).",
                          comment: "Offline download failure: the loopback URL could not be constructed")
        case .httpStatus(let code, let path):
            return String(localized: "The download of \(path) failed (HTTP \(code)).",
                          comment: "Offline download failure: server returned an error status")
        case .noResponse(let path):
            return String(localized: "No response while downloading \(path).",
                          comment: "Offline download failure: no HTTP response")
        case .objectChanged(let path):
            return String(localized: "\(path) changed on the remote, so the partial download was discarded and started over.",
                          comment: "Offline download notice: the remote file changed under a paused download")
        }
    }
}

// MARK: - Loopback endpoint

/// Where to ask for bytes, and how to authenticate — resolved together
/// because both halves come off `Rclone`.
public nonisolated struct RcloneServeAddress: Sendable {
    public var url: URL
    public var authorization: String?
}

/// `Rclone` is main-actor isolated on the tvOS target
/// (SWIFT_DEFAULT_ACTOR_ISOLATION = MainActor), so resolving the endpoint has
/// to happen there. It lives in its OWN `@MainActor` type rather than as a
/// member of the transport: a `nonisolated` struct makes its members
/// nonisolated by default and the per-member `@MainActor` did not survive
/// that, which the tvOS build caught and the Mac build did not.
@MainActor
public enum RcloneServeEndpoint {
    /// `https://127.0.0.1:<httpsPort>/[remote:]/path` — the byte-serving
    /// endpoint of the in-process RC server, identical to what the Theater
    /// players hand AVPlayer on all three platforms.
    public static func resolve(remote: String, path: String) -> RcloneServeAddress? {
        // Mirrored library folder: download from the fastest reachable copy.
        let routed = MediaMirrorRouter.shared.preferred(remote: remote, path: path)
        let remote = routed.remote
        let path = routed.path
        let clean = path.hasPrefix("/") ? String(path.dropFirst()) : path
        let rclone = Rclone.getInstance()
        let encodedPath = clean.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? clean
        let encodedRemote = remote.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? remote
        var components = URLComponents()
        components.scheme = "https"
        components.host = "127.0.0.1"
        components.port = Int(rclone.httpsPort)
        #if DEBUG
        // Same QA routing as `Rclone.appRcUrl`: the hermetic loopback RC the
        // tests start, plain HTTP, never the production server.
        if let qa = Rclone.qaOverrideURL {
            components.scheme = qa.scheme
            components.port = qa.port
        }
        #endif
        components.percentEncodedPath = "/%5B\(encodedRemote):%5D/\(encodedPath)"
        guard let url = components.url else { return nil }

        let password = rclone.sharedPassword
        var authorization: String?
        if !password.isEmpty, let data = "\(defaultUser):\(password)".data(using: .utf8) {
            authorization = "Basic \(data.base64EncodedString())"
        }
        return RcloneServeAddress(url: url, authorization: authorization)
    }
}

// MARK: - rclone RC range transport

/// Pulls one window over HTTP from the in-process rclone RC server.
public nonisolated struct RcloneRangeTransport: OfflineDownloadTransport {

    /// 16 MiB per request — the bound that keeps rclone's Go heap flat.
    /// Carried over from `OfflineMirrorEngine.downloadFile`, where a whole
    /// file in one GET reproducibly blew past the per-process memory limit.
    public static let windowBytes: Int64 = 16 * 1024 * 1024

    /// How often the live byte count is sampled off the in-flight task.
    private static let progressInterval: UInt64 = 250_000_000

    public init() {}

    private nonisolated static func reportMirrorFailure(_ url: URL) {
        guard let (remote, path) = MediaMirrorRouter.parseLoopback(url),
              MediaMirrorRouter.shared.match(remote: remote, path: path) != nil else { return }
        MediaMirrorRouter.shared.reportFailure(remote: remote)
    }

    /// Explicitly `nonisolated`: the tvOS target defaults every unannotated
    /// declaration to the main actor, and a 16 MiB transfer running there
    /// would block the UI for its whole duration.
    public nonisolated func fetchWindow(
        remote: String,
        path: String,
        offset: Int64,
        maxBytes: Int64,
        appendingTo partURL: URL,
        onProgress: @escaping @Sendable (Int64) -> Void
    ) async throws -> OfflineWindowResult {
        // The port and the shared password live on `Rclone`, which the tvOS
        // target treats as main-actor isolated (SWIFT_DEFAULT_ACTOR_ISOLATION
        // = MainActor). Read them in one hop, then do every byte of the
        // transfer off the main actor.
        guard let endpoint = await RcloneServeEndpoint.resolve(remote: remote, path: path) else {
            throw OfflineTransportError.badURL(path)
        }

        var request = URLRequest(url: endpoint.url)
        request.timeoutInterval = 3600
        // Ask rclone to tear the serve handle (and the reader it opened) down
        // as soon as the window is delivered, rather than letting it linger on
        // a kept-alive connection.
        request.setValue("close", forHTTPHeaderField: "Connection")
        request.setValue("bytes=\(offset)-\(offset + maxBytes - 1)",
                         forHTTPHeaderField: "Range")
        if let auth = endpoint.authorization {
            request.setValue(auth, forHTTPHeaderField: "Authorization")
        }

        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        config.httpMaximumConnectionsPerHost = 1
        // A fresh session per window, invalidated right after, so nothing is
        // retained across windows and rclone releases the handle each time.
        let session = URLSession(configuration: config,
                                 delegate: SelfSignedCertificateTrustDelegate(),
                                 delegateQueue: nil)

        // Live progress without a custom delegate class: this session has
        // exactly one task, so its `countOfBytesReceived` is unambiguous.
        // (A URLSessionDownloadDelegate subclass would have to be explicitly
        // de-isolated for the tvOS default-MainActor target; this needs no
        // new type at all.)
        let poll = Task.detached(priority: .utility) {
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: Self.progressInterval)
                if Task.isCancelled { return }
                let received = await session.allTasks.first?.countOfBytesReceived ?? 0
                if received > 0 { onProgress(received) }
            }
        }

        let downloaded: (URL, URLResponse)
        do {
            // The async download(for:) cancels its URLSessionTask when this
            // Swift task is cancelled. Do NOT invalidate the session from an
            // onCancel handler: a cancel that lands before the task exists
            // makes URLSession raise NSGenericException ("Task created in a
            // session that has been invalidated"), which crashes the process.
            try Task.checkCancellation()
            downloaded = try await session.download(for: request)
        } catch {
            poll.cancel()
            session.invalidateAndCancel()
            if Task.isCancelled { throw CancellationError() }
            // Demote this copy of a mirrored folder so the retry of this
            // window resolves to another one.
            Self.reportMirrorFailure(endpoint.url)
            throw error
        }
        poll.cancel()
        session.invalidateAndCancel()

        let (tempURL, response) = downloaded
        defer { try? FileManager.default.removeItem(at: tempURL) }

        guard let http = response as? HTTPURLResponse else {
            throw OfflineTransportError.noResponse(path)
        }
        // 416 = we asked past the end: the object is already complete.
        if http.statusCode == 416 {
            return OfflineWindowResult(bytesWritten: 0, totalBytes: nil,
                                       honoredRange: true, validator: nil,
                                       reachedEnd: true)
        }
        guard http.statusCode == 206 || http.statusCode == 200 else {
            Self.reportMirrorFailure(endpoint.url)
            throw OfflineTransportError.httpStatus(http.statusCode, path)
        }

        let honored = http.statusCode == 206
        // A 200 means the server ignored Range and is streaming from byte 0.
        // Splicing that onto a partial would corrupt the file, so the caller
        // is told (`honoredRange == false`) and restarts the part from empty.
        if !honored && offset > 0 {
            throw OfflineTransportError.httpStatus(200, path)
        }

        let written = try Self.append(contentsOf: tempURL, to: partURL)
        onProgress(written)

        return OfflineWindowResult(
            bytesWritten: written,
            totalBytes: Self.totalLength(from: http),
            honoredRange: honored,
            validator: Self.validator(from: http),
            // A short window is the last one; a 200 delivered everything.
            reachedEnd: !honored || written < maxBytes
        )
    }

    // MARK: - Response reading

    /// Object length from `Content-Range: bytes a-b/TOTAL`, else the
    /// `Content-Length` of an un-ranged 200.
    static func totalLength(from http: HTTPURLResponse) -> Int64? {
        if let range = http.value(forHTTPHeaderField: "Content-Range"),
           let slash = range.lastIndex(of: "/") {
            let tail = range[range.index(after: slash)...]
            if tail != "*", let total = Int64(tail) { return total }
        }
        if http.statusCode == 200, http.expectedContentLength > 0 {
            return http.expectedContentLength
        }
        return nil
    }

    /// `ETag` when the server offers one, else `Last-Modified`.
    static func validator(from http: HTTPURLResponse) -> String? {
        if let etag = http.value(forHTTPHeaderField: "ETag"), !etag.isEmpty { return etag }
        if let modified = http.value(forHTTPHeaderField: "Last-Modified"), !modified.isEmpty {
            return modified
        }
        return nil
    }

    // MARK: - Part file append

    /// Append a window to the part file, streamed in 1 MiB reads so a 16 MiB
    /// window never becomes a 16 MiB `Data`. Returns bytes appended.
    @discardableResult
    static func append(contentsOf source: URL, to partURL: URL) throws -> Int64 {
        let fm = FileManager.default
        try fm.createDirectory(at: partURL.deletingLastPathComponent(),
                               withIntermediateDirectories: true)
        if !fm.fileExists(atPath: partURL.path) {
            guard fm.createFile(atPath: partURL.path, contents: nil) else {
                throw OfflineMediaError.ioFailure("create \(partURL.lastPathComponent)")
            }
        }
        guard let input = FileHandle(forReadingAtPath: source.path),
              let output = FileHandle(forWritingAtPath: partURL.path) else {
            throw OfflineMediaError.ioFailure("open \(partURL.lastPathComponent)")
        }
        defer {
            try? input.close()
            try? output.close()
        }
        try output.seekToEnd()
        var written: Int64 = 0
        while true {
            let chunk = try autoreleasepool { try input.read(upToCount: 1024 * 1024) }
            guard let chunk, !chunk.isEmpty else { break }
            try output.write(contentsOf: chunk)
            written += Int64(chunk.count)
        }
        return written
    }
}

// MARK: - Part files on disk

/// Where a half-finished download lives, and the sidecar that lets a later
/// launch prove the bytes still belong to the object being resumed.
///
/// Parts sit in `offline-media/.parts/<namespace>/`, a SIBLING of the sealed
/// store — deliberately not inside it. `OfflineMediaStore` only ever lists
/// registry entries backed by an `<id>.esoff` blob, so a part file is not
/// merely unlikely to be mistaken for a finished download: it is not on any
/// code path that reads the store at all. The `.parts` name cannot collide
/// with a namespace directory (namespaces are the compile-time constants
/// "photos" and "theater"), and the tree inherits the store's
/// excluded-from-backup marker.
public nonisolated struct OfflinePartStore: Sendable {

    public let namespace: String
    public let directory: URL

    public init(namespace: String, directory: URL? = nil) {
        self.namespace = namespace
        self.directory = directory ?? Self.defaultDirectory(namespace: namespace)
    }

    public static func defaultDirectory(namespace: String) -> URL {
        OfflineMediaStore.defaultDirectory(namespace: namespace)
            .deletingLastPathComponent()
            .appendingPathComponent(".parts", isDirectory: true)
            .appendingPathComponent(namespace, isDirectory: true)
    }

    /// What we knew about the object when the part was last appended to.
    public nonisolated struct Sidecar: Codable, Sendable, Equatable {
        public var remote: String
        public var path: String
        public var totalBytes: Int64
        public var validator: String?
        /// False once a server has answered a ranged ask with 200 — the row
        /// then says "Stop"/"Restart" instead of "Pause"/"Resume".
        public var resumable: Bool

        public init(remote: String, path: String, totalBytes: Int64,
                    validator: String?, resumable: Bool) {
            self.remote = remote
            self.path = path
            self.totalBytes = totalBytes
            self.validator = validator
            self.resumable = resumable
        }
    }

    public func partURL(_ id: String) -> URL {
        directory.appendingPathComponent(id).appendingPathExtension("part")
    }

    public func sidecarURL(_ id: String) -> URL {
        directory.appendingPathComponent(id).appendingPathExtension("partmeta")
    }

    /// Bytes already on disk. THE FILE IS THE TRUTH — never a remembered
    /// count, which is how a half-written append would otherwise be read as
    /// complete after a kill.
    public func bytesOnDisk(_ id: String) -> Int64 {
        let attrs = try? FileManager.default.attributesOfItem(atPath: partURL(id).path)
        return (attrs?[.size] as? NSNumber)?.int64Value ?? 0
    }

    public func sidecar(_ id: String) -> Sidecar? {
        guard let data = try? Data(contentsOf: sidecarURL(id)) else { return nil }
        return try? JSONDecoder().decode(Sidecar.self, from: data)
    }

    public func writeSidecar(_ sidecar: Sidecar, for id: String) {
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        guard let data = try? JSONEncoder().encode(sidecar) else { return }
        try? data.write(to: sidecarURL(id), options: .atomic)
    }

    /// Throw the partial bytes away (cancel, or an object that changed).
    public func discard(_ id: String) {
        try? FileManager.default.removeItem(at: partURL(id))
        try? FileManager.default.removeItem(at: sidecarURL(id))
    }

    /// Delete every part not claimed by a live queue entry — debris from a
    /// kill, or from an item cancelled while its ledger write was in flight.
    public func sweep(keeping ids: Set<String>) {
        let fm = FileManager.default
        guard let names = try? fm.contentsOfDirectory(atPath: directory.path) else { return }
        for name in names {
            let stem = (name as NSString).deletingPathExtension
            guard !ids.contains(stem) else { continue }
            try? fm.removeItem(at: directory.appendingPathComponent(name))
        }
    }
}

#endif // !FILE_PROVIDER_EXTENSION
