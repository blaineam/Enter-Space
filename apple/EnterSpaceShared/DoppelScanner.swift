//
//  DoppelScanner.swift
//  EnterSpaceShared
//
//  Walks a remote subtree, computes (or fetches) per-file content hashes,
//  and groups files by exact match. v1 only — no perceptual similarity.
//
//  Strategy:
//    1. Recursively list the tree using `operations/list` with `showHash=true`.
//       Backends that expose a native hash (S3 MD5, Drive MD5, OneDrive
//       quickXorHash, etc.) return it inline — this is essentially free.
//    2. Group files by `(size, hash)` when a hash is present. Files where
//       the backend did NOT return a hash get held aside in a "by-size" pool.
//    3. For size collisions in the by-size pool with 2+ members, fall back
//       to `operations/hashsumfile` with `download=true` to force a content
//       hash. This is the slow path — only entered for backends without
//       native hashes (FTP, plain WebDAV, etc.) AND only for size-colliding files.
//    4. Single-file groups (no duplicates) are pruned out of the result set.
//

import Foundation
import SQLite3
import CryptoKit
import os.log

private let doppelLogger = os.Logger(subsystem: "com.blainemiller.ReSpace", category: "Doppel")

/// SQLite TRANSIENT destructor sentinel — used by SimilarityCollector and
/// DoppelExactGroupStore. Both files compile in the same module.
internal let DOPPEL_SQLITE_TRANSIENT = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

/// Errors surfaced by the scanner.
public enum DoppelScanError: LocalizedError {
    case cancelled
    case rcUnavailable
    case listFailed(String)
    case decodeFailed(String)

    public var errorDescription: String? {
        switch self {
        case .cancelled:               return "Scan cancelled."
        case .rcUnavailable:           return "rclone RC server is not available."
        case .listFailed(let m):       return "List failed: \(m)"
        case .decodeFailed(let m):     return "Failed to decode response: \(m)"
        }
    }
}

/// Scans a remote subtree and produces duplicate groups.
///
/// Usage:
///   let scanner = DoppelScanner(remote: "MyDrive", path: "Photos")
///   let groups = try await scanner.scan { progress in /* update UI */ }
///
/// Cancellation: call `cancel()` from any thread to stop in-flight work.
public final class DoppelScanner: @unchecked Sendable {

    public let remote: String
    public let path: String
    /// Maximum file size we'll download for video-frame hashing. Skips bigger
    /// files so an accidental scan over a remote with raw 4K masters doesn't
    /// hammer bandwidth. Configurable via init.
    public let videoSizeLimit: Int64

    /// Hamming-distance threshold for image pHash matches. Lower = stricter.
    /// 10 is a reasonable balance: catches resized / re-encoded images while
    /// keeping false-positives between unrelated photos low.
    public var imageThreshold: Int = 10
    /// Hamming-distance threshold for video frame matches (per-frame). Both
    /// the start AND end frame must be within this distance.
    public var videoThreshold: Int = 8
    /// Hamming-distance threshold for the 256-bit audio fingerprint
    /// (32 frames × 8 bands). ~25% — same ratio as prior designs. Random
    /// fingerprints sit ~50% (128 bits) apart; same-source re-encodes
    /// land in the 20-50 bit range empirically.
    public var audioThreshold: Int = 64

    private var cancelled: Bool = false
    private let cancelLock = NSLock()
    /// Shared download manager + hash store across exact + similarity scans
    /// of this scanner instance. Cleared (purged) at deinit.
    private let downloads = DoppelDownloadManager()
    private let store = DoppelHashStore()

    public init(remote: String, path: String, videoSizeLimit: Int64 = 500 * 1024 * 1024) {
        self.remote = remote
        self.path = path
        self.videoSizeLimit = videoSizeLimit
    }

    deinit {
        downloads.purge()
    }

    public func cancel() {
        cancelLock.lock()
        cancelled = true
        cancelLock.unlock()
    }

    private var isCancelled: Bool {
        cancelLock.lock()
        defer { cancelLock.unlock() }
        return cancelled
    }

    // MARK: - Public entry

    /// Scan the subtree and return duplicate groups, sorted by descending wasted bytes.
    /// `progress` is invoked on a background queue.
    public func scan(progress: @escaping @Sendable (DoppelScanProgress) -> Void) async throws -> [DoppelGroup] {
        var p = DoppelScanProgress()
        p.phase = .listing
        progress(p)

        doppelLogger.info("[Doppel] Scan starting remote=\(LogRedaction.text(self.remote), privacy: .public) path=\(LogRedaction.name(self.path), privacy: .public)")

        // Phase 1: recursive list with hashes
        let items = try await recursiveList(remote: remote, path: path) { listed, bytes, currentPath in
            if self.isCancelled { return }
            p.filesDiscovered = listed
            p.bytesDiscovered = bytes
            p.currentPath = currentPath
            progress(p)
        }

        try checkCancelled()

        p.phase = .grouping
        p.filesDiscovered = items.count
        progress(p)

        // Phase 2: bucket by hash where available, by size otherwise. The
        // grouping table lives in an ephemeral encrypted SQLite tempfile
        // — for huge scans (100K+ files) this used to pin 60–100 MB of
        // dictionaries; now memory is constant regardless of tree size.
        let groupStore = try DoppelExactGroupStore()
        defer { groupStore.close() }

        groupStore.withTransaction {
            for raw in items {
                if Task.isCancelled || self.isCancelled { return }
                let file = raw.toDoppelFile()
                if let (htype, hval) = raw.preferredHash() {
                    let key = "\(htype):\(hval)|\(file.size)"
                    groupStore.addCandidate(file: file, hashKey: key, hashType: htype)
                } else {
                    groupStore.addCandidate(file: file, hashKey: nil, hashType: nil)
                }
            }
        }
        try checkCancelled()

        // Phase 3: for size-collisions in the by-size pool, force-hash via RC.
        let collisions = groupStore.sizeCollisions()
        let collisionTotal = collisions.reduce(0) { $0 + $1.files.count }
        if collisionTotal > 0 {
            p.phase = .hashing
            p.hashTotal = collisionTotal
            p.hashedFiles = 0
            progress(p)

            for (size, candidates) in collisions {
                try checkCancelled()
                for candidate in candidates {
                    try checkCancelled()
                    if let (htype, hval) = await DoppelScanner.fetchHash(
                        fs: "\(remote):", remotePath: candidate.file.path
                    ) {
                        let key = "\(htype):\(hval)|\(size)"
                        groupStore.updateHash(rowid: candidate.rowid, hashKey: key, hashType: htype)
                    } else {
                        // Hash unavailable even via download — group on (size + content-unknown).
                        // This is a best-effort fallback so 2+ same-sized files don't disappear.
                        let key = "SIZE+UNKNOWN:\(size)"
                        groupStore.updateHash(rowid: candidate.rowid, hashKey: key, hashType: "SIZE+CONTENT")
                    }
                    p.hashedFiles += 1
                    p.currentPath = candidate.file.path
                    progress(p)
                }
            }
        }

        try checkCancelled()
        p.phase = .finalizing
        progress(p)

        // Pull each duplicate group out of the SQLite store one at a time
        // and probe its members in place if we're scanning an alias-to-
        // local remote (zero network cost, but per-group only — singleton
        // hashes never get probed).
        let aliasLocalRoot = DirectRcloneInterface.shared.localPathForAliasRemote(remote)

        var groups: [DoppelGroup] = []
        for exact in groupStore.duplicateGroups() {
            try checkCancelled()
            var members = exact.files.map { f -> DoppelFile in
                var m = f
                m.distance = 0
                return m
            }
            if let aliasLocalRoot {
                try await probeFilesInPlace(
                    files: &members,
                    aliasLocalRoot: aliasLocalRoot,
                    aliasName: remote
                )
            }
            groups.append(DoppelGroup(
                hash: exact.hashKey,
                hashType: exact.hashType,
                size: exact.size,
                members: members,
                matchType: .exact
            ))
        }
        groups.sort { $0.wastedBytes > $1.wastedBytes }

        p.phase = .done
        progress(p)
        doppelLogger.info("[Doppel] Scan complete: \(groups.count) duplicate groups, \(items.count) files")
        return groups
    }

    // MARK: - Perceptual scan

    /// Run a similarity-based scan over the same subtree.
    ///
    /// - `.visual`: image pHash on every image file; AVAsset frame matching
    ///   on every video file <= `videoSizeLimit`. Returns one bag of groups
    ///   covering both branches.
    /// - `.audio`: audio fingerprint on every audio file.
    ///
    /// For `.exact`, callers should use `scan(progress:)` directly — exposing
    /// it through this method too is intentional so the UI has a single
    /// entry point keyed by mode.
    public func scanSimilar(
        mode: DoppelScanMode,
        progress: @escaping @Sendable (DoppelScanProgress) -> Void
    ) async throws -> [DoppelGroup] {
        if mode == .exact {
            return try await scan(progress: progress)
        }

        var p = DoppelScanProgress()
        p.phase = .listing
        progress(p)

        doppelLogger.info("[Doppel] Similar scan starting mode=\(LogRedaction.text(mode.rawValue), privacy: .public) remote=\(LogRedaction.text(self.remote), privacy: .public) path=\(LogRedaction.name(self.path), privacy: .public)")

        // Phase 1: list (we don't need backend hashes for similarity)
        let items = try await recursiveList(remote: remote, path: path) { listed, bytes, currentPath in
            if self.isCancelled { return }
            p.filesDiscovered = listed
            p.bytesDiscovered = bytes
            p.currentPath = currentPath
            progress(p)
        }
        try checkCancelled()

        // Filter to candidates for the selected mode.
        let candidates: [RawListItem]
        switch mode {
        case .visual:
            candidates = items.filter { raw in
                let mt = DoppelMediaType(extension: (raw.path as NSString).pathExtension)
                if mt == .image { return true }
                if mt == .video { return raw.size <= self.videoSizeLimit }
                return false
            }
        case .audio:
            let exts = items.prefix(10).map { ($0.path as NSString).pathExtension }
            // print() bypasses the unified-log buffering that was apparently
            // dropping our doppelLogger.info() lines on this codepath.
            print("🔊 [DoppelAudio] \(items.count) items in tree, sample exts=\(exts)")
            candidates = items.filter {
                DoppelMediaType(extension: ($0.path as NSString).pathExtension) == .audio
            }
            print("🔊 [DoppelAudio] \(candidates.count) candidates passed the audio filter")
        case .exact:
            candidates = items
        }

        if candidates.isEmpty {
            p.phase = .done
            progress(p)
            return []
        }

        // Phase 2: hash each candidate. Bounded concurrency lives inside
        // DoppelDownloadManager — TaskGroup just submits work.
        p.phase = .hashing
        p.hashTotal = candidates.count
        p.hashedFiles = 0
        progress(p)

        // Final per-file results indexed by path.
        var imageHashes: [(file: DoppelFile, hash: DoppelPHash)] = []
        var videoHashes: [(file: DoppelFile, hash: DoppelVideoHash)] = []
        var audioHashes: [(file: DoppelFile, hash: DoppelAudioFingerprint)] = []

        // Use a serialised Actor to coalesce results from the parallel tasks.
        let collector = SimilarityCollector()

        try await withThrowingTaskGroup(of: Void.self) { gg in
            for raw in candidates {
                if self.isCancelled { break }
                // .utility priority — yields to UI but actually gets CPU
                // time. .background was causing the scan to STARVE
                // entirely under any concurrent UI activity (macOS heavily
                // deprioritizes background tasks).
                gg.addTask(priority: .utility) { [weak self] in
                    guard let self else { return }
                    if self.isCancelled { return }
                    await self.hashOne(raw: raw, mode: mode, into: collector)
                }
            }
            // Drain — propagate first error.
            for try await _ in gg { }
        }

        try checkCancelled()

        let snap = await collector.snapshot()
        imageHashes = snap.images
        videoHashes = snap.videos
        audioHashes = snap.audios
        p.hashedFiles = snap.processed
        progress(p)

        try checkCancelled()
        p.phase = .grouping
        progress(p)

        // Phase 3: cluster.
        var groups: [DoppelGroup] = []
        switch mode {
        case .visual:
            let imgGroups = clusterImages(imageHashes, threshold: imageThreshold)
            let vidGroups = clusterVideos(videoHashes, threshold: videoThreshold)
            groups = imgGroups + vidGroups
        case .audio:
            groups = clusterAudio(audioHashes, threshold: audioThreshold)
        case .exact:
            break
        }

        // Also surface byte-identical groups within the same media class so the
        // user sees them in Visual / Audio mode too — they badge as EXACT and
        // take priority over perceptual matches that share any of their files.
        // (The user explicitly asked: "exact matches should take preference
        // over visually similar".)
        let exactGroups = try await scan(progress: progress)
        let exactInScope = exactGroups.filter { g in
            g.members.allSatisfy { m in
                let mt = DoppelMediaType(extension: m.extension)
                switch mode {
                case .visual: return mt == .image || mt == .video
                case .audio: return mt == .audio
                case .exact: return true
                }
            }
        }
        // Drop perceptual matches whose files all appear in some exact group;
        // those would just be redundant with the EXACT row right next to them.
        let exactPaths: Set<String> = Set(exactInScope.flatMap { $0.members.map { $0.path } })
        let nonRedundantPerceptual = groups.filter { g in
            !g.members.allSatisfy { exactPaths.contains($0.path) }
        }
        groups = exactInScope + nonRedundantPerceptual

        groups.sort { $0.wastedBytes > $1.wastedBytes }

        p.phase = .done
        progress(p)
        doppelLogger.info("[Doppel] Similar scan complete: \(groups.count) groups (mode=\(LogRedaction.text(mode.rawValue), privacy: .public))")
        return groups
    }

    /// Hash a single candidate file according to `mode`. Updates the
    /// supplied collector; never throws — failures are swallowed and logged.
    private func hashOne(
        raw: RawListItem,
        mode: DoppelScanMode,
        into collector: SimilarityCollector
    ) async {
        if isCancelled { return }
        let file = raw.toDoppelFile()
        let mt = file.mediaType

        let key = DoppelHashCacheKey(
            remote: remote, path: file.path,
            modTime: file.modTime, size: file.size
        )

        // Check the in-memory cache first — re-running the scan is cheap.
        // We also re-attach the cached probe info so the inline metadata
        // strip (codec / resolution / duration / bitrate / audio) keeps
        // populating on subsequent scans without re-downloading.
        if mt == .image, let cached = store.image(for: key) {
            var f = file
            f.watermark = store.watermark(for: key)
            f.mediaInfo = store.mediaInfo(for: key)
            await collector.addImage(file: f, hash: cached)
            return
        }
        if mt == .video, let cached = store.video(for: key) {
            var f = file
            f.mediaInfo = store.mediaInfo(for: key)
            await collector.addVideo(file: f, hash: cached)
            return
        }
        if mt == .audio, let cached = store.audio(for: key) {
            print("🔊 [DoppelAudio] CACHE HIT: \(file.name) → bits=\(cached.words.reduce(0) { $0 + $1.nonzeroBitCount })")
            var f = file
            f.mediaInfo = store.mediaInfo(for: key)
            await collector.addAudio(file: f, hash: cached)
            return
        }

        if mt == .audio { print("🔊 [DoppelAudio] downloading: \(file.name)") }
        // Need to download to local temp.
        guard let local = await downloads.download(remote: remote, path: file.path) else {
            if mt == .audio { print("🔊 [DoppelAudio] DOWNLOAD FAILED: \(file.name)") }
            await collector.bump()
            return
        }
        if mt == .audio { print("🔊 [DoppelAudio] downloaded \(file.name) → \(local.path)") }
        defer { downloads.discard(local) }

        // Probe metadata (codec / resolution / creation date) opportunistically
        // — cheap once we have the bytes locally and surfaces info for rules.
        var info: DoppelMediaInfo?

        switch mode {
        case .visual:
            switch mt {
            case .image:
                info = DoppelMediaProbe.probeImage(localFile: local, fileExtension: file.extension)
                if let info { store.setMediaInfo(info, for: key) }
                if let h = DoppelImageHasher.hash(localFile: local) {
                    store.setImage(h, for: key)
                    // Watermark probe runs on the same downloaded bytes —
                    // no extra network. Cached hit short-circuits Vision.
                    let wm: DoppelWatermark
                    if let cached = store.watermark(for: key) {
                        wm = cached
                    } else {
                        wm = await DoppelWatermarkDetector.detect(localFile: local)
                        store.setWatermark(wm, for: key)
                    }
                    var withInfo = file
                    withInfo.mediaInfo = info
                    withInfo.watermark = wm
                    await collector.addImage(file: withInfo, hash: h)
                } else {
                    await collector.bump()
                }
            case .video:
                #if canImport(AVFoundation)
                info = await DoppelMediaProbe.probeVideo(localFile: local)
                if let info { store.setMediaInfo(info, for: key) }
                if let h = await DoppelVideoHasher.hash(localFile: local) {
                    store.setVideo(h, for: key)
                    var withInfo = file
                    withInfo.mediaInfo = info
                    await collector.addVideo(file: withInfo, hash: h)
                } else {
                    await collector.bump()
                }
                #else
                await collector.bump()
                #endif
            default:
                await collector.bump()
            }
        case .audio:
            #if canImport(AVFoundation)
            print("🔊 [DoppelAudio] entered audio branch: \(file.name)")
            let t0 = Date()
            // Skip probeAudio for now — it does its own AVURLAsset reads
            // including a full 5s audible-audio decode. The hash itself
            // needs the audio bytes anyway; doing it twice doubles the
            // already-slow decode cost. Probe info will be nil for this
            // run; a follow-up can fold the probe into the hash pass.
            // info = await DoppelMediaProbe.probeAudio(localFile: local)
            let tProbe = Date().timeIntervalSince(t0)
            print("🔊 [DoppelAudio] starting hash for \(file.name) (probe skipped)")
            if let h = await DoppelAudioHasher.hash(localFile: local) {
                let tHash = Date().timeIntervalSince(t0) - tProbe
                print("🔊 [DoppelAudio] hashed OK: \(file.name) → probe=\(Int(tProbe*1000))ms hash=\(Int(tHash*1000))ms bits=\(h.words.reduce(0) { $0 + $1.nonzeroBitCount })")
                store.setAudio(h, for: key)
                var withInfo = file
                withInfo.mediaInfo = info
                await collector.addAudio(file: withInfo, hash: h)
            } else {
                print("🔊 [DoppelAudio] hash FAILED for: \(file.name)  local=\(local.path)")
                await collector.bump()
            }
            #else
            await collector.bump()
            #endif
        case .exact:
            await collector.bump()
        }
    }

    // MARK: - Clustering

    /// Greedy single-link clustering: walk hashes in input order; each new
    /// item joins the first existing cluster whose representative is within
    /// `threshold`, otherwise it starts a new cluster. O(N * K) where K is
    /// the number of clusters — fine for the scales we care about (typical
    /// scans see hundreds to low-thousands of files per run).
    private func clusterImages(
        _ items: [(file: DoppelFile, hash: DoppelPHash)],
        threshold: Int
    ) -> [DoppelGroup] {
        // Drop all-zero (or all-one) hashes BEFORE clustering — these come
        // from images that failed to decode, broken/encrypted files, fully
        // black/white slates, etc. Keeping them clusters every failure
        // together as a giant "PHASH:0" group of unrelated files with a
        // bogus 1.00 visual-match score. Pop-count threshold of 4 catches
        // both extremes (a real image always has more bit variation).
        let cleaned = items.filter { (_, hash) in
            let pop = hash.bits.nonzeroBitCount
            return pop > 4 && pop < 60
        }
        var clusters: [(rep: DoppelPHash, members: [(DoppelFile, Int)])] = []
        for (file, hash) in cleaned {
            var assigned = false
            for ci in clusters.indices {
                let d = clusters[ci].rep.distance(to: hash)
                if d <= threshold {
                    clusters[ci].members.append((file, d))
                    assigned = true
                    break
                }
            }
            if !assigned {
                clusters.append((rep: hash, members: [(file, 0)]))
            }
        }
        var groups: [DoppelGroup] = []
        for c in clusters where c.members.count > 1 {
            let members = c.members.map { (f, d) -> DoppelFile in
                var m = f
                m.distance = d
                return m
            }
            let totalSize = members.reduce(Int64(0)) { $0 + $1.size } / Int64(members.count)
            let key = "PHASH:\(String(c.rep.bits, radix: 16))"
            groups.append(DoppelGroup(
                hash: key, hashType: "PHASH",
                size: totalSize, members: members,
                matchType: .imagePHash
            ))
        }
        return groups
    }

    private func clusterVideos(
        _ items: [(file: DoppelFile, hash: DoppelVideoHash)],
        threshold: Int
    ) -> [DoppelGroup] {
        var clusters: [(rep: DoppelVideoHash, members: [(DoppelFile, Int)])] = []
        for (file, hash) in items {
            var assigned = false
            for ci in clusters.indices {
                let d = clusters[ci].rep.distance(to: hash)
                if d <= threshold {
                    clusters[ci].members.append((file, d))
                    assigned = true
                    break
                }
            }
            if !assigned {
                clusters.append((rep: hash, members: [(file, 0)]))
            }
        }
        var groups: [DoppelGroup] = []
        for c in clusters where c.members.count > 1 {
            let members = c.members.map { (f, d) -> DoppelFile in
                var m = f
                m.distance = d
                return m
            }
            let totalSize = members.reduce(Int64(0)) { $0 + $1.size } / Int64(members.count)
            let key = "VHASH:\(String(c.rep.start.bits, radix: 16))-\(String(c.rep.end.bits, radix: 16))"
            groups.append(DoppelGroup(
                hash: key, hashType: "VHASH",
                size: totalSize, members: members,
                matchType: .videoFrame
            ))
        }
        return groups
    }

    private func clusterAudio(
        _ items: [(file: DoppelFile, hash: DoppelAudioFingerprint)],
        threshold: Int
    ) -> [DoppelGroup] {
        doppelLogger.info("[AudioCluster] Starting with \(LogRedaction.text(items.count), privacy: .public) candidates, threshold=\(LogRedaction.text(threshold), privacy: .public) bits")
        for (idx, item) in items.enumerated() {
            let popcount = item.hash.words.reduce(0) { $0 + $1.nonzeroBitCount }
            doppelLogger.info("[AudioCluster] [\(LogRedaction.text(idx), privacy: .public)] \(LogRedaction.name(item.file.name), privacy: .public): popcount=\(LogRedaction.text(popcount), privacy: .public)/1600")
        }
        var clusters: [(rep: DoppelAudioFingerprint, members: [(DoppelFile, Int)])] = []
        for (file, hash) in items {
            var assigned = false
            for ci in clusters.indices {
                let d = clusters[ci].rep.distance(to: hash)
                doppelLogger.info("[AudioCluster] candidate=\(LogRedaction.name(file.name), privacy: .public) vs cluster[\(LogRedaction.text(ci), privacy: .public)]rep=\(LogRedaction.name(clusters[ci].members.first?.0.name ?? "?"), privacy: .public): distance=\(LogRedaction.text(d), privacy: .public)\(LogRedaction.text(d <= threshold ? " ✓ join" : ""), privacy: .public)")
                if d <= threshold {
                    clusters[ci].members.append((file, d))
                    assigned = true
                    break
                }
            }
            if !assigned {
                doppelLogger.info("[AudioCluster] no cluster matched \(LogRedaction.name(file.name), privacy: .public) — starting new cluster")
                clusters.append((rep: hash, members: [(file, 0)]))
            }
        }
        doppelLogger.info("[AudioCluster] Done: \(LogRedaction.text(clusters.count), privacy: .public) clusters total, \(LogRedaction.text(clusters.filter { $0.members.count > 1 }.count), privacy: .public) with >1 member")
        var groups: [DoppelGroup] = []
        for (idx, c) in clusters.enumerated() where c.members.count > 1 {
            let members = c.members.map { (f, d) -> DoppelFile in
                var m = f
                m.distance = d
                return m
            }
            let totalSize = members.reduce(Int64(0)) { $0 + $1.size } / Int64(members.count)
            let key = "AHASH:\(idx)-\(c.rep.words.first ?? 0)"
            groups.append(DoppelGroup(
                hash: key, hashType: "AHASH",
                size: totalSize, members: members,
                matchType: .audioFingerprint
            ))
        }
        return groups
    }

    private func checkCancelled() throws {
        if isCancelled { throw DoppelScanError.cancelled }
    }

    /// Walk the in-place hash buckets and probe each member that lives under
    /// an alias-to-local remote. Only buckets with >1 file participate (no
    /// point probing singletons that get pruned anyway). Probe results are
    /// written back into the file struct AND into the persistent hash store
    /// so subsequent re-scans hit the cache.
    /// Probe a single duplicate group's members in place. Operates on the
    /// per-group array we've already extracted from the SQLite store, so
    /// memory stays bounded to one group at a time (typically 2–10 files).
    private func probeFilesInPlace(
        files: inout [DoppelFile],
        aliasLocalRoot: String,
        aliasName: String
    ) async throws {
        let base = aliasLocalRoot.hasSuffix("/") ? String(aliasLocalRoot.dropLast()) : aliasLocalRoot
        let leadingPrefix = "\(aliasName)/"
        var updated: [DoppelFile] = []
        updated.reserveCapacity(files.count)
        for var f in files {
            try checkCancelled()
            let cacheKey = DoppelHashCacheKey(
                remote: aliasName, path: f.path, modTime: f.modTime, size: f.size
            )
            if let cached = store.mediaInfo(for: cacheKey) {
                f.mediaInfo = cached
                updated.append(f)
                continue
            }
            var rel = f.path
            while rel.hasPrefix("/") { rel.removeFirst() }
            if rel.hasPrefix(leadingPrefix) { rel = String(rel.dropFirst(leadingPrefix.count)) }
            // An entry that would leave the alias folder is kept unprobed.
            guard let fullPath = DoppelAliasPath.join(base: base, relative: rel) else {
                updated.append(f)
                continue
            }
            let url = URL(fileURLWithPath: fullPath)
            guard FileManager.default.fileExists(atPath: url.path) else {
                updated.append(f)
                continue
            }
            let info: DoppelMediaInfo
            switch f.mediaType {
            case .image:
                info = DoppelMediaProbe.probeImage(localFile: url, fileExtension: f.extension)
            case .video:
                #if canImport(AVFoundation)
                info = await DoppelMediaProbe.probeVideo(localFile: url)
                #else
                updated.append(f); continue
                #endif
            case .audio:
                #if canImport(AVFoundation)
                info = await DoppelMediaProbe.probeAudio(localFile: url)
                #else
                updated.append(f); continue
                #endif
            default:
                updated.append(f)
                continue
            }
            store.setMediaInfo(info, for: cacheKey)
            f.mediaInfo = info
            updated.append(f)
        }
        files = updated
    }

    // MARK: - Recursive listing

    /// Lightweight wrapper over the rclone JSON list item — keeps the raw
    /// hashes around so we can pick the strongest one.
    private struct RawListItem {
        let path: String
        let name: String
        let size: Int64
        let modTime: String?
        let hashes: [String: String]?

        func preferredHash() -> (type: String, value: String)? {
            guard let h = hashes, !h.isEmpty else { return nil }
            // Preference order: SHA-1, MD5, then anything else (e.g. quickXorHash).
            // SHA-1 first because it's the most collision-resistant of the
            // common backend hashes; MD5 is universal.
            let order = ["SHA-1", "sha1", "MD5", "md5"]
            for key in order {
                if let v = h[key], !v.isEmpty { return (key.uppercased(), v) }
            }
            // Fall through: take any non-empty hash.
            for (k, v) in h where !v.isEmpty { return (k.uppercased(), v) }
            return nil
        }

        func toDoppelFile() -> DoppelFile {
            let url = URL(fileURLWithPath: path)
            let ext = url.pathExtension
            let media = DoppelMediaType(extension: ext)
            let mtime = modTime.flatMap { DoppelDateParser.parse($0) }
            return DoppelFile(
                path: path, name: name, size: size, modTime: mtime,
                extension: ext, mediaType: media
            )
        }
    }

    /// Recursive list using `operations/list` with `recurse=true` and `showHash=true`.
    /// Falls back to a tiered per-folder walk if the recursive call fails — some
    /// backends balk at deep recursion via `fast-list=false`.
    private func recursiveList(
        remote: String,
        path: String,
        progress: @escaping (Int, Int64, String) -> Void
    ) async throws -> [RawListItem] {
        let cleanPath = path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let fsKey = "\(remote):"

        struct ListResp: Decodable { let list: [Item]? }
        struct Item: Decodable {
            let path: String
            let name: String
            let size: Int64
            let modTime: String?
            let isDir: Bool
            let hashes: [String: String]?

            enum CodingKeys: String, CodingKey {
                case path = "Path"
                case name = "Name"
                case size = "Size"
                case modTime = "ModTime"
                case isDir = "IsDir"
                case hashes = "Hashes"
            }
        }

        let opts: [String: Any] = [
            "fs": fsKey,
            "remote": cleanPath,
            "opt": [
                "recurse": true,
                "noModTime": false,
                "noMimeType": true,
                "showHash": true,
                // Don't restrict hashTypes — let the backend return all natively-cheap
                // hashes; we'll pick the best one.
                "filesOnly": true
            ]
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: opts) else {
            throw DoppelScanError.decodeFailed("opts serialization")
        }

        // Use a long timeout — recursive listings can take minutes on big trees.
        let resp: ListResp? = try await withCheckedThrowingContinuation { (cont: CheckedContinuation<ListResp?, Error>) in
            Rclone.getInstance().request(
                queryString: "operations/list",
                jsonData: data,
                timeout: 600,
                decodeAs: ListResp.self
            ) { decoded, err in
                if let err = err {
                    cont.resume(throwing: DoppelScanError.listFailed(err.localizedDescription))
                } else {
                    cont.resume(returning: decoded)
                }
            }
        }

        guard let list = resp?.list else { return [] }

        var items: [RawListItem] = []
        items.reserveCapacity(list.count)
        var bytes: Int64 = 0
        for it in list where !it.isDir {
            // Most rclone backends return paths relative to the listing
            // root, so we re-prefix with cleanPath. BUT alias backends in
            // particular have been observed returning paths that already
            // include the listing root — re-prefixing yields
            // `cleanPath/cleanPath/file.mp3` which then 404s in download.
            // Guard against that by checking if it.path already starts
            // with cleanPath.
            let fullPath: String
            if cleanPath.isEmpty {
                fullPath = it.path
            } else if it.path == cleanPath || it.path.hasPrefix(cleanPath + "/") {
                fullPath = it.path
            } else {
                fullPath = "\(cleanPath)/\(it.path)"
            }
            items.append(RawListItem(
                path: fullPath,
                name: it.name,
                size: it.size,
                modTime: it.modTime,
                hashes: it.hashes
            ))
            bytes += it.size
            if items.count.isMultiple(of: 200) {
                progress(items.count, bytes, fullPath)
            }
        }
        progress(items.count, bytes, "")
        return items
    }

    // MARK: - Forced hashing fallback

    /// Force-hash a single remote file via `operations/hashsumfile` with
    /// `download=true`. Returns nil if the call fails.
    private static func fetchHash(fs: String, remotePath: String) async -> (type: String, value: String)? {
        // Try MD5 first — universally supported, smallest payload.
        if let md5 = await rcHashsumFile(fs: fs, remote: remotePath, hashType: "MD5") {
            return ("MD5", md5)
        }
        // Some backends only support SHA-1.
        if let sha1 = await rcHashsumFile(fs: fs, remote: remotePath, hashType: "SHA-1") {
            return ("SHA-1", sha1)
        }
        return nil
    }

    private static func rcHashsumFile(fs: String, remote: String, hashType: String) async -> String? {
        struct Resp: Decodable { let hex: String? }
        let body: [String: Any] = [
            "fs": fs,
            "remote": remote,
            "hashType": hashType,
            "download": true
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: body) else { return nil }

        return await withCheckedContinuation { (cont: CheckedContinuation<String?, Never>) in
            Rclone.getInstance().request(
                queryString: "operations/hashsumfile",
                jsonData: data,
                timeout: 600,
                decodeAs: Resp.self
            ) { decoded, err in
                if let err = err {
                    doppelLogger.warning("[Doppel] hashsumfile failed for \(LogRedaction.text(remote), privacy: .public): \(LogRedaction.text(err.localizedDescription), privacy: .public)")
                    cont.resume(returning: nil)
                } else {
                    cont.resume(returning: decoded?.hex)
                }
            }
        }
    }
}

// MARK: - Similarity collector

/// Serialises results from N parallel hashing tasks into a SQLite-backed
/// store that survives the entire (potentially multi-minute) hashing
/// phase without keeping them resident in RAM. At snapshot time the
/// rows are decoded once for the clustering pass; peak memory is that
/// one decoded sweep, not the whole scan duration.
///
/// The DEK is per-instance random (`.ephemeral`-equivalent semantics);
/// the tempfile is deleted when the actor deinitializes. File blobs are
/// AES-GCM encrypted; hash bytes live as plaintext BLOBs because they're
/// just opaque digests with no recoverable meaning outside this scan.
actor SimilarityCollector {
    private var processedCount: Int = 0

    private let dbURL: URL
    private var db: OpaquePointer?
    private let dataKey: SymmetricKey
    private var stmtInsertImage: OpaquePointer?
    private var stmtInsertVideo: OpaquePointer?
    private var stmtInsertAudio: OpaquePointer?

    init() {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("DoppelSimilarity", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        self.dbURL = dir.appendingPathComponent("\(UUID().uuidString).sqlite")
        self.dataKey = SymmetricKey(size: .bits256)

        var handle: OpaquePointer?
        let flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX
        guard sqlite3_open_v2(dbURL.path, &handle, flags, nil) == SQLITE_OK, handle != nil else {
            return
        }
        sqlite3_exec(handle, "PRAGMA journal_mode=WAL;", nil, nil, nil)
        sqlite3_exec(handle, "PRAGMA synchronous=NORMAL;", nil, nil, nil)
        sqlite3_exec(handle, "PRAGMA temp_store=MEMORY;", nil, nil, nil)
        let create = """
        CREATE TABLE IF NOT EXISTS images (id INTEGER PRIMARY KEY, file_blob BLOB NOT NULL, bits INTEGER NOT NULL);
        CREATE TABLE IF NOT EXISTS videos (id INTEGER PRIMARY KEY, file_blob BLOB NOT NULL, start_bits INTEGER NOT NULL, end_bits INTEGER NOT NULL);
        CREATE TABLE IF NOT EXISTS audios (id INTEGER PRIMARY KEY, file_blob BLOB NOT NULL, words_blob BLOB NOT NULL);
        """
        sqlite3_exec(handle, create, nil, nil, nil)
        self.db = handle

        sqlite3_prepare_v2(handle, "INSERT INTO images(file_blob, bits) VALUES (?, ?)", -1, &stmtInsertImage, nil)
        sqlite3_prepare_v2(handle, "INSERT INTO videos(file_blob, start_bits, end_bits) VALUES (?, ?, ?)", -1, &stmtInsertVideo, nil)
        sqlite3_prepare_v2(handle, "INSERT INTO audios(file_blob, words_blob) VALUES (?, ?)", -1, &stmtInsertAudio, nil)
    }

    deinit {
        if let stmtInsertImage { sqlite3_finalize(stmtInsertImage) }
        if let stmtInsertVideo { sqlite3_finalize(stmtInsertVideo) }
        if let stmtInsertAudio { sqlite3_finalize(stmtInsertAudio) }
        if let db { sqlite3_close_v2(db) }
        try? FileManager.default.removeItem(at: dbURL)
        try? FileManager.default.removeItem(at: dbURL.appendingPathExtension("wal"))
        try? FileManager.default.removeItem(at: dbURL.appendingPathExtension("shm"))
    }

    private func encryptedBlob(_ file: DoppelFile) -> Data? {
        guard let plain = try? JSONEncoder().encode(file),
              let sealed = try? AES.GCM.seal(plain, using: dataKey),
              let combined = sealed.combined else { return nil }
        return combined
    }

    private func decryptedFile(_ blob: Data) -> DoppelFile? {
        guard let sealed = try? AES.GCM.SealedBox(combined: blob),
              let plain = try? AES.GCM.open(sealed, using: dataKey) else { return nil }
        return try? JSONDecoder().decode(DoppelFile.self, from: plain)
    }

    func addImage(file: DoppelFile, hash: DoppelPHash) {
        processedCount += 1
        guard let stmt = stmtInsertImage, let blob = encryptedBlob(file) else { return }
        defer { sqlite3_reset(stmt); sqlite3_clear_bindings(stmt) }
        blob.withUnsafeBytes { raw in
            _ = sqlite3_bind_blob(stmt, 1, raw.baseAddress, Int32(raw.count), DOPPEL_SQLITE_TRANSIENT)
        }
        sqlite3_bind_int64(stmt, 2, Int64(bitPattern: hash.bits))
        _ = sqlite3_step(stmt)
    }

    func addVideo(file: DoppelFile, hash: DoppelVideoHash) {
        processedCount += 1
        guard let stmt = stmtInsertVideo, let blob = encryptedBlob(file) else { return }
        defer { sqlite3_reset(stmt); sqlite3_clear_bindings(stmt) }
        blob.withUnsafeBytes { raw in
            _ = sqlite3_bind_blob(stmt, 1, raw.baseAddress, Int32(raw.count), DOPPEL_SQLITE_TRANSIENT)
        }
        sqlite3_bind_int64(stmt, 2, Int64(bitPattern: hash.start.bits))
        sqlite3_bind_int64(stmt, 3, Int64(bitPattern: hash.end.bits))
        _ = sqlite3_step(stmt)
    }

    func addAudio(file: DoppelFile, hash: DoppelAudioFingerprint) {
        processedCount += 1
        guard let stmt = stmtInsertAudio, let blob = encryptedBlob(file) else { return }
        defer { sqlite3_reset(stmt); sqlite3_clear_bindings(stmt) }
        blob.withUnsafeBytes { raw in
            _ = sqlite3_bind_blob(stmt, 1, raw.baseAddress, Int32(raw.count), DOPPEL_SQLITE_TRANSIENT)
        }
        // Pack the words array into a blob — order matters for the
        // similarity comparison so we can't sort/reduce it.
        var wordsBlob = Data(capacity: hash.words.count * 8)
        for w in hash.words {
            var le = w.littleEndian
            withUnsafeBytes(of: &le) { wordsBlob.append(contentsOf: $0) }
        }
        wordsBlob.withUnsafeBytes { raw in
            _ = sqlite3_bind_blob(stmt, 2, raw.baseAddress, Int32(raw.count), DOPPEL_SQLITE_TRANSIENT)
        }
        _ = sqlite3_step(stmt)
    }

    /// Bump the processed counter without recording a hash — used when a
    /// download or hash failed for a particular file.
    func bump() { processedCount += 1 }

    struct Snapshot {
        var images: [(file: DoppelFile, hash: DoppelPHash)]
        var videos: [(file: DoppelFile, hash: DoppelVideoHash)]
        var audios: [(file: DoppelFile, hash: DoppelAudioFingerprint)]
        var processed: Int
    }
    func snapshot() -> Snapshot {
        let imgs = readImages()
        let vids = readVideos()
        let auds = readAudios()
        return Snapshot(images: imgs, videos: vids, audios: auds, processed: processedCount)
    }

    private func readImages() -> [(file: DoppelFile, hash: DoppelPHash)] {
        var result: [(file: DoppelFile, hash: DoppelPHash)] = []
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT file_blob, bits FROM images", -1, &stmt, nil) == SQLITE_OK else { return [] }
        defer { sqlite3_finalize(stmt) }
        while sqlite3_step(stmt) == SQLITE_ROW {
            guard let p = sqlite3_column_blob(stmt, 0) else { continue }
            let n = Int(sqlite3_column_bytes(stmt, 0))
            let blob = Data(bytes: p, count: n)
            guard let file = decryptedFile(blob) else { continue }
            let bits = UInt64(bitPattern: sqlite3_column_int64(stmt, 1))
            result.append((file, DoppelPHash(bits: bits)))
        }
        return result
    }

    private func readVideos() -> [(file: DoppelFile, hash: DoppelVideoHash)] {
        var result: [(file: DoppelFile, hash: DoppelVideoHash)] = []
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT file_blob, start_bits, end_bits FROM videos", -1, &stmt, nil) == SQLITE_OK else { return [] }
        defer { sqlite3_finalize(stmt) }
        while sqlite3_step(stmt) == SQLITE_ROW {
            guard let p = sqlite3_column_blob(stmt, 0) else { continue }
            let n = Int(sqlite3_column_bytes(stmt, 0))
            let blob = Data(bytes: p, count: n)
            guard let file = decryptedFile(blob) else { continue }
            let start = UInt64(bitPattern: sqlite3_column_int64(stmt, 1))
            let end = UInt64(bitPattern: sqlite3_column_int64(stmt, 2))
            result.append((file, DoppelVideoHash(start: DoppelPHash(bits: start), end: DoppelPHash(bits: end))))
        }
        return result
    }

    private func readAudios() -> [(file: DoppelFile, hash: DoppelAudioFingerprint)] {
        var result: [(file: DoppelFile, hash: DoppelAudioFingerprint)] = []
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT file_blob, words_blob FROM audios", -1, &stmt, nil) == SQLITE_OK else { return [] }
        defer { sqlite3_finalize(stmt) }
        while sqlite3_step(stmt) == SQLITE_ROW {
            guard let p1 = sqlite3_column_blob(stmt, 0),
                  let p2 = sqlite3_column_blob(stmt, 1) else { continue }
            let n1 = Int(sqlite3_column_bytes(stmt, 0))
            let n2 = Int(sqlite3_column_bytes(stmt, 1))
            let blob = Data(bytes: p1, count: n1)
            guard let file = decryptedFile(blob) else { continue }
            let wordsData = Data(bytes: p2, count: n2)
            var words: [UInt64] = []
            words.reserveCapacity(n2 / 8)
            var i = 0
            while i + 8 <= n2 {
                let w: UInt64 = wordsData.withUnsafeBytes { raw in
                    raw.loadUnaligned(fromByteOffset: i, as: UInt64.self).littleEndian
                }
                words.append(w)
                i += 8
            }
            result.append((file, DoppelAudioFingerprint(words: words)))
        }
        return result
    }
}

// MARK: - Bulk delete helper

public enum DoppelDeleter {

    public struct DeleteResult: Sendable {
        public var deleted: Int = 0
        public var failed: Int = 0
        public var errors: [String] = []
    }

    /// Delete every member with `keep == false` across the supplied groups.
    /// `progress` is fired (deletedSoFar, totalToDelete) on each completion.
    /// Returns a summary of successes / failures.
    public static func deleteNonKept(
        remote: String,
        in groups: [DoppelGroup],
        progress: @escaping @Sendable (Int, Int) -> Void
    ) async -> DeleteResult {
        var result = DeleteResult()

        // Flatten the work list first so the progress total is correct.
        var targets: [DoppelFile] = []
        for g in groups {
            for m in g.members where !m.keep {
                targets.append(m)
            }
        }
        let total = targets.count
        progress(0, total)

        for (i, file) in targets.enumerated() {
            let ok = await deleteOne(remote: remote, path: file.path)
            if ok {
                result.deleted += 1
            } else {
                result.failed += 1
                result.errors.append(file.path)
            }
            progress(i + 1, total)
        }
        return result
    }

    private static func deleteOne(remote: String, path: String) async -> Bool {
        struct Empty: Decodable {}
        let body: [String: String] = [
            "fs": "\(remote):",
            "remote": path.precomposedStringWithCanonicalMapping
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: body) else { return false }
        return await withCheckedContinuation { (cont: CheckedContinuation<Bool, Never>) in
            Rclone.getInstance().request(
                queryString: "operations/deletefile",
                jsonData: data,
                timeout: 60,
                decodeAs: Empty.self
            ) { _, err in
                if let err = err {
                    doppelLogger.error("[Doppel] delete failed for \(LogRedaction.name(path), privacy: .public): \(LogRedaction.text(err.localizedDescription), privacy: .public)")
                    cont.resume(returning: false)
                } else {
                    cont.resume(returning: true)
                }
            }
        }
    }
}

// MARK: - Date parsing

/// Tolerant ISO8601 parser used for rclone-returned modTimes. Some backends
/// emit fractional seconds, some don't. Tries the fractional formatter first.
enum DoppelDateParser {
    static let withFraction: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()

    static let plain: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f
    }()

    static func parse(_ string: String) -> Date? {
        if let d = withFraction.date(from: string) { return d }
        return plain.date(from: string)
    }
}

