//
//  OfflineDownloadManager.swift
//  EnterSpaceShared
//
//  The offline download QUEUE: what the user has asked to keep on this
//  device, what state each of those asks is in, and the bytes moving for the
//  ones that are running. One manager per store/namespace — the Photos
//  Library owns one over the "photos" store, Theater one over "theater".
//
//  THE LIST IS INTENT, NOT INVENTORY. It used to be the stored set: an item
//  appeared once its bytes were sealed and vanished the moment anything went
//  wrong. It is now every item the user has asked for — queued, downloading,
//  stopped, failed AND stored — because the queue is where downloads are
//  managed from, and an item that falls out of the list the instant it is
//  stopped is an item the user has to go back into the library to find
//  again. Stopping, pausing, failing and retrying all leave the row exactly
//  where it was. Only two actions remove a row: CANCEL (an unfinished item —
//  drops the intent and the partial bytes) and REMOVE (a finished item —
//  deletes the stored file). The intent is sealed into the store's queue
//  ledger, so it survives a relaunch and is sitting there to resume.
//
//  STATE MACHINE
//      enqueue ─────────────► queued
//      queued ── slot free ─► downloading
//      downloading ── ok ───► stored          (leaves `statuses`)
//      downloading ── err ──► failed          (reason kept, retryable)
//      downloading ── user ─► paused | stopped
//      queued      ── user ─► paused | stopped
//      paused/stopped/failed ── resume/retry ─► queued
//      any non-stored ── cancel ─► (gone, part discarded)
//
//  PAUSE VS STOP — the vocabulary is chosen per item and the UI says which.
//  A transfer is a series of HTTP Range windows against the loopback rclone
//  server (see OfflineDownloadTransport.swift), so the normal case is a real
//  pause: bytes already on disk stay there and the next window asks for
//  `bytes=<offset>-`. When a server answers a ranged ask with 200 instead of
//  206 it is streaming from byte zero and the partial cannot be appended to;
//  such an item is marked `resumable == false`, its actions are labelled STOP
//  and RESTART rather than PAUSE and RESUME, and stopping it discards the
//  partial bytes it can no longer use — while keeping the row.
//
//  CONCURRENCY: `maxConcurrentDownloads` globally, plus a per-remote ceiling.
//  See `perRemoteLimit` for why those numbers and not bigger ones.
//
//  STORAGE GUARD: `enqueue` sums the REMAINING bytes of everything already in
//  the queue (total minus what is already on disk) plus the new batch, and
//  refuses unless it fits under free space with 1 GiB of headroom. The same
//  sum is re-checked periodically while transfers run, across all of them at
//  once rather than per item.
//
//  Compiles on iOS, macOS AND tvOS (@MainActor class; value types are
//  explicitly `nonisolated` for the tvOS default-MainActor target).
//

#if !FILE_PROVIDER_EXTENSION

import Foundation
import Combine
import os

// MARK: - Request / errors

/// One file to download for offline use. `id` must be
/// `MediaIndexItem.stableID(remote:path:)` so it lines up with the index and
/// the store.
public nonisolated struct OfflineDownloadRequest: Sendable, Identifiable, Hashable, Codable {
    public let id: String
    public var remote: String
    public var path: String
    /// `MediaIndexItem.Kind.rawValue` (or a Theater-side kind string).
    public var kind: String
    /// Size from the index — seeds the storage guard and the progress bar
    /// before the first response can tell us the real length.
    public var expectedBytes: Int64
    public var captureTS: Double?
    public var duration: Double?

    public var name: String { (path as NSString).lastPathComponent }

    public init(id: String, remote: String, path: String, kind: String,
                expectedBytes: Int64, captureTS: Double? = nil, duration: Double? = nil) {
        self.id = id
        self.remote = remote
        self.path = path
        self.kind = kind
        self.expectedBytes = expectedBytes
        self.captureTS = captureTS
        self.duration = duration
    }
}

public nonisolated enum OfflineDownloadError: LocalizedError {
    /// The batch (plus headroom) doesn't fit in the volume's free space.
    case insufficientStorage(neededBytes: Int64, availableBytes: Int64)

    public var errorDescription: String? {
        switch self {
        case .insufficientStorage(let needed, let available):
            let n = ByteCountFormatter.string(fromByteCount: needed, countStyle: .file)
            let a = ByteCountFormatter.string(fromByteCount: available, countStyle: .file)
            return String(localized: "Not enough free space to download this. It needs about \(n) (including a 1 GB safety margin), but only \(a) is available on this device.",
                          comment: "Offline downloads: storage guard refusal, needed vs available")
        }
    }
}

// MARK: - Phase

/// Where one queued download stands. `stored` is not a phase — a finished
/// item leaves `statuses` and lives in the store's registry instead.
public nonisolated enum OfflineDownloadPhase: String, Sendable, Hashable, Codable {
    /// Waiting for a slot.
    case queued
    /// Bytes are moving right now.
    case downloading
    /// The user stopped it. Partial bytes are kept when the item is
    /// resumable, discarded when it is not — either way the row stays.
    case paused
    /// The transfer ended badly. `failureReason` says why; retry re-queues.
    case failed
}

// MARK: - Status

/// Everything the Downloads UI needs about one pending item.
public nonisolated struct OfflineDownloadStatus: Sendable, Hashable, Identifiable {
    public var id: String { request.id }
    public var request: OfflineDownloadRequest
    public var phase: OfflineDownloadPhase
    /// Bytes on disk in the part file.
    public var receivedBytes: Int64
    /// The length the remote vouched for, falling back to the index's figure
    /// until a response can improve on it. 0 = not known yet.
    public var totalBytes: Int64
    /// Measured over a short trailing window; nil unless bytes are moving.
    public var bytesPerSecond: Double?
    public var failureReason: String?
    /// FALSE means a ranged ask came back unranged: this transfer cannot be
    /// continued from an offset, so its actions read STOP / RESTART and
    /// stopping throws the partial away. TRUE (the normal case) means PAUSE /
    /// RESUME, with the partial kept.
    public var resumable: Bool
    /// Enqueue order — the stable sort key that keeps rows from jumping
    /// around as other items finish.
    public var sequence: Int

    public var remainingBytes: Int64 { max(totalBytes - receivedBytes, 0) }

    /// 0…1, or nil while the length is still unknown (an indeterminate bar).
    public var fraction: Double? {
        guard totalBytes > 0 else { return nil }
        return min(max(Double(receivedBytes) / Double(totalBytes), 0), 1)
    }

    /// True when the partial bytes on disk will be reused by a resume.
    public var keepsPartialWhenStopped: Bool { resumable }
}

// MARK: - Ledger record

/// The durable half of a status: what survives a relaunch. Byte counts are
/// deliberately NOT stored — the part file's length on disk is the only
/// honest count, and a remembered one could outrun a half-written append.
nonisolated struct OfflineQueueRecord: Codable, Sendable {
    var request: OfflineDownloadRequest
    var phase: OfflineDownloadPhase
    var failureReason: String?
    var sequence: Int
}

// MARK: - Manager

@MainActor
public final class OfflineDownloadManager: ObservableObject {

    public let store: OfflineMediaStore
    private let parts: OfflinePartStore
    private let transport: any OfflineDownloadTransport

    /// Every pending item, keyed by id. Finished items leave and appear in
    /// `storedIDs` instead.
    @Published public private(set) var statuses: [String: OfflineDownloadStatus] = [:]
    /// Membership only — the ids with a pending intent. Separate from
    /// `statuses` on purpose: this changes on a state transition, not on
    /// every progress tick, so shelves can rebuild off it without thrashing.
    @Published public private(set) var pendingIDs: Set<String> = []
    /// Per-item download fraction (0…1) for the ring overlays on posters.
    @Published public private(set) var itemFractions: [String: Double] = [:]
    /// Ids currently stored offline — the synchronous UI mirror of the store.
    @Published public private(set) var storedIDs: Set<String> = []
    /// Total ORIGINAL bytes stored offline (Downloads header).
    @Published public private(set) var storedTotalBytes: Int64 = 0
    /// Items finished (stored OR failed) since the queue was last idle.
    @Published public private(set) var batchCompleted = 0
    /// Items asked for since the queue was last idle.
    @Published public private(set) var batchTotal = 0
    /// Storage refusals / mid-queue halts, surfaced by the UI as an alert.
    @Published public var noticeMessage: String?

    /// Pending items in stable enqueue order — the Downloads list's order,
    /// which never reshuffles as neighbours finish.
    public var pendingStatuses: [OfflineDownloadStatus] {
        statuses.values.sorted { $0.sequence < $1.sequence }
    }

    /// Human-readable failure per item id (retryable from the menu).
    public var failures: [String: String] {
        statuses.compactMapValues { $0.phase == .failed ? $0.failureReason : nil }
    }

    // MARK: Internals

    private var runners: [String: Task<Void, Never>] = [:]
    /// Why a runner is being cancelled — a stop keeps the row, a drop does not.
    private enum StopIntent { case pause, drop }
    private var stopIntents: [String: StopIntent] = [:]
    private var rateSamples: [String: [(at: Date, bytes: Int64)]] = [:]
    private var backendTypes: [String: String] = [:]
    private var backendProbes: Set<String> = []
    private var nextSequence = 0
    private var loadedStored = false
    private var windowsSinceSpaceCheck = 0
    /// Serializes ledger writes (see `persistQueue`).
    private var ledgerWrite: Task<Void, Never>?

    /// Free-space safety margin the guard always preserves (1 GiB).
    public static let headroomBytes: Int64 = 1_073_741_824

    /// How many transfers run at once, across every remote.
    ///
    /// THREE, and the number is bounded by memory rather than by taste.
    ///
    /// Each in-flight transfer holds one 16 MiB HTTP Range window open
    /// against the in-process rclone server, which materializes that window
    /// in its Go heap (an un-ranged whole-file GET materializes the WHOLE
    /// object there — a 3.3 GB mp4 walked the app past the per-process limit,
    /// which is why the window exists at all). Three is ~48 MiB of Go heap on
    /// top of everything else the app is holding, and it has to fit inside a
    /// tvOS footprint as well as an iPhone's.
    ///
    /// The other half is that this is BANDWIDTH-bound work, unlike the
    /// latency-bound server-side moves next door in `DirectRcloneInterface`,
    /// which run 40 wide for exactly that reason (files ÷ latency × concurrency,
    /// measured at 779 KB/s on ~146 KB files). Bytes coming down one link do
    /// not go faster because more streams are asking: past two or three the
    /// total is flat and every individual item's ETA gets worse, so the first
    /// episode takes longer to become watchable. This codebase already settled
    /// on small numbers everywhere real bytes move — rclone `Transfers` is 2
    /// for scheduled syncs and 1 under reduce-CPU, and whole-tree reads get a
    /// budget of 2.
    ///
    /// Turn this DOWN, not up, if memory pressure shows up on tvOS.
    public static let maxConcurrentDownloads = 3

    private static let spaceRecheckWindows = 8

    private static let log = os.Logger(subsystem: "com.blaineam.enterspace", category: "OfflineDownloads")

    /// - Parameters:
    ///   - transport: the byte mover. Production is the rclone Range reader;
    ///     the queue tests inject a fake so the state machine is exercised
    ///     with no rclone, no network and no remote.
    ///   - partsDirectory: overrides where half-finished downloads live
    ///     (tests only — production resolves it beside the sealed store).
    public nonisolated init(store: OfflineMediaStore,
                            transport: any OfflineDownloadTransport = RcloneRangeTransport(),
                            partsDirectory: URL? = nil) {
        self.store = store
        self.parts = OfflinePartStore(namespace: store.namespace,
                                      directory: partsDirectory?
                                        .appendingPathComponent(store.namespace, isDirectory: true))
        self.transport = transport
        // Decrypted plaintext scratch never survives an app launch.
        OfflineMediaStore.cleanUpDecryptedScratch()
    }

    // MARK: - Derived state

    /// True while the queue has work that wants a slot — paused and failed
    /// rows are in the list but are not "active".
    public var isActive: Bool {
        statuses.values.contains { $0.phase == .queued || $0.phase == .downloading }
    }

    public var hasPendingWork: Bool { !statuses.isEmpty }

    public var runningCount: Int {
        statuses.values.reduce(0) { $0 + ($1.phase == .downloading ? 1 : 0) }
    }

    public var pausedCount: Int {
        statuses.values.reduce(0) { $0 + ($1.phase == .paused ? 1 : 0) }
    }

    public var failedCount: Int {
        statuses.values.reduce(0) { $0 + ($1.phase == .failed ? 1 : 0) }
    }

    /// True when every pending item can be continued from where it stopped,
    /// so the bulk control can honestly say "Pause All" rather than "Stop All".
    public var allPendingResumable: Bool {
        !statuses.values.contains { !$0.resumable }
    }

    /// Bytes-weighted overall fraction for the aggregate ring.
    public var overallFraction: Double {
        let active = statuses.values.filter { $0.phase == .queued || $0.phase == .downloading }
        let total = active.reduce(Int64(0)) { $0 + max($1.totalBytes, 0) }
        guard total > 0 else { return 0 }
        let done = active.reduce(Int64(0)) { $0 + max($1.receivedBytes, 0) }
        return min(max(Double(done) / Double(total), 0), 1)
    }

    public func isDownloadingOrQueued(_ id: String) -> Bool {
        guard let phase = statuses[id]?.phase else { return false }
        return phase == .queued || phase == .downloading
    }

    public func status(_ id: String) -> OfflineDownloadStatus? { statuses[id] }

    // MARK: - Stored-set upkeep

    /// Prime `storedIDs`/`storedTotalBytes` AND rehydrate the pending queue
    /// from the sealed ledger (idempotent; call from any surface's `.task`).
    public func ensureLoaded() async {
        guard !loadedStored else { return }
        loadedStored = true
        await refreshStored()
        await rehydrateQueue()
    }

    public func refreshStored() async {
        let items = await store.storedItems()
        storedIDs = Set(items.map(\.id))
        storedTotalBytes = items.reduce(0) { $0 + max($1.size, 0) }
    }

    /// Bring back what the user asked for before the app went away.
    ///
    /// Everything comes back PAUSED, including items that were mid-transfer
    /// when the process ended. Silently resuming multi-gigabyte transfers at
    /// launch — possibly on a metered connection the user has since moved to
    /// — is a worse surprise than one tap on Resume All, and the rows are
    /// sitting right there either way.
    private func rehydrateQueue() async {
        await store.sweepStagingDebris()
        guard let data = await store.loadQueueLedger(),
              let records = try? JSONDecoder().decode([OfflineQueueRecord].self, from: data) else {
            parts.sweep(keeping: [])
            return
        }
        var restored: [String: OfflineDownloadStatus] = [:]
        for record in records {
            let id = record.request.id
            guard !storedIDs.contains(id) else { continue }
            let sidecar = parts.sidecar(id)
            var received = parts.bytesOnDisk(id)
            // A part whose sidecar is gone cannot be proved to belong to this
            // object any more, so it is not appended to — the intent survives,
            // the bytes do not.
            if sidecar == nil, received > 0 {
                parts.discard(id)
                received = 0
            }
            restored[id] = OfflineDownloadStatus(
                request: record.request,
                phase: record.phase == .failed ? .failed : .paused,
                receivedBytes: received,
                totalBytes: max(sidecar?.totalBytes ?? 0, record.request.expectedBytes),
                bytesPerSecond: nil,
                failureReason: record.failureReason,
                resumable: sidecar?.resumable ?? true,
                sequence: record.sequence
            )
            nextSequence = max(nextSequence, record.sequence + 1)
        }
        statuses = restored
        syncDerived()
        parts.sweep(keeping: Set(restored.keys))
        Self.log.info("offline queue rehydrated: \(LogRedaction.text(restored.count), privacy: .public) pending item(s)")
    }

    // MARK: - Enqueue (with storage guard)

    /// Queue downloads. Items already stored or already in the queue are
    /// skipped. THROWS `OfflineDownloadError.insufficientStorage` when the
    /// REMAINING bytes of everything pending (new plus what is already
    /// queued, minus what is already on disk) plus 1 GiB headroom exceed free
    /// space — nothing is enqueued in that case.
    public func enqueue(_ requests: [OfflineDownloadRequest]) throws {
        var fresh: [OfflineDownloadRequest] = []
        var seen = Set(statuses.keys)
        for request in requests {
            guard !storedIDs.contains(request.id), !seen.contains(request.id) else { continue }
            seen.insert(request.id)
            fresh.append(request)
        }
        guard !fresh.isEmpty else { return }

        let freshBytes = fresh.reduce(Int64(0)) { $0 + max($1.expectedBytes, 0) }
        let pendingBytes = pendingRemainingBytes()
        let available = Self.availableBytes()
        let needed = freshBytes + pendingBytes + Self.headroomBytes
        if needed > available {
            throw OfflineDownloadError.insufficientStorage(
                neededBytes: needed, availableBytes: available)
        }

        if statuses.isEmpty {
            batchTotal = 0
            batchCompleted = 0
        }
        for request in fresh {
            statuses[request.id] = OfflineDownloadStatus(
                request: request,
                phase: .queued,
                receivedBytes: 0,
                totalBytes: max(request.expectedBytes, 0),
                bytesPerSecond: nil,
                failureReason: nil,
                resumable: true,
                sequence: takeSequence()
            )
            probeBackend(request.remote)
        }
        batchTotal += fresh.count
        syncDerived()
        persistQueue()
        pump()
    }

    private func takeSequence() -> Int {
        defer { nextSequence += 1 }
        return nextSequence
    }

    /// Remaining bytes across every pending item — the number the storage
    /// guard actually cares about, since a half-downloaded item only needs
    /// its tail.
    private func pendingRemainingBytes() -> Int64 {
        statuses.values.reduce(Int64(0)) { $0 + $1.remainingBytes }
    }

    // MARK: - Pause / stop

    /// Stop one item but KEEP it in the list, ready to be resumed.
    ///
    /// Resumable items keep their partial bytes; non-resumable ones cannot
    /// use theirs, so those are discarded (and the UI calls the action Stop
    /// rather than Pause, and says a restart begins from the beginning).
    public func pause(id: String) {
        guard var status = statuses[id], status.phase != .paused else { return }
        stopIntents[id] = .pause
        runners[id]?.cancel()
        status.phase = .paused
        status.bytesPerSecond = nil
        if !status.resumable {
            parts.discard(id)
            status.receivedBytes = 0
        }
        statuses[id] = status
        rateSamples[id] = nil
        syncDerived()
        persistQueue()
        pump()
    }

    /// Stop everything that is running or waiting. Paused and failed rows are
    /// untouched.
    public func pauseAll() {
        let ids = statuses.values
            .filter { $0.phase == .queued || $0.phase == .downloading }
            .map(\.id)
        for id in ids { pause(id: id) }
    }

    // MARK: - Resume / retry

    /// Put a stopped or failed item back in line. A resumable item picks up
    /// at the byte it stopped on; a non-resumable one starts over.
    public func resume(id: String) {
        guard var status = statuses[id],
              status.phase == .paused || status.phase == .failed else { return }
        status.phase = .queued
        status.failureReason = nil
        status.receivedBytes = parts.bytesOnDisk(id)
        statuses[id] = status
        stopIntents[id] = nil
        probeBackend(status.request.remote)
        syncDerived()
        persistQueue()
        pump()
    }

    /// Restart every stopped and failed item.
    public func resumeAll() {
        let ids = statuses.values
            .filter { $0.phase == .paused || $0.phase == .failed }
            .map(\.id)
        for id in ids { resume(id: id) }
    }

    public func retryFailed() {
        let ids = statuses.values.filter { $0.phase == .failed }.map(\.id)
        for id in ids { resume(id: id) }
    }

    // MARK: - Cancel (drops the intent) / remove (deletes a stored file)

    /// Give up on an unfinished item: the row goes away and the partial bytes
    /// are deleted. The destructive counterpart to `pause`.
    public func cancel(id: String) {
        guard statuses[id] != nil else { return }
        stopIntents[id] = .drop
        runners[id]?.cancel()
        statuses.removeValue(forKey: id)
        rateSamples[id] = nil
        parts.discard(id)
        batchTotal = max(batchTotal - 1, batchCompleted)
        syncDerived()
        persistQueue()
        pump()
    }

    public func cancelAll() {
        for id in Array(statuses.keys) { cancel(id: id) }
    }

    /// Delete a FINISHED download's bytes. Distinct from `cancel`, which
    /// abandons one that never finished.
    public func remove(id: String) async {
        await store.remove(id)
        storedIDs.remove(id)
        storedTotalBytes = await store.totalBytes()
    }

    public func removeAll() async {
        await store.removeAll()
        storedIDs = []
        storedTotalBytes = 0
    }

    // MARK: - Scheduling

    /// Fill every free slot, in enqueue order, skipping items whose remote is
    /// already at its own ceiling.
    private func pump() {
        while runners.count < Self.maxConcurrentDownloads {
            guard let next = nextStartable() else { break }
            start(next)
        }
    }

    private func nextStartable() -> OfflineDownloadStatus? {
        var runningPerRemote: [String: Int] = [:]
        for id in runners.keys {
            guard let remote = statuses[id]?.request.remote else { continue }
            runningPerRemote[remote, default: 0] += 1
        }
        // Enqueue order, but a remote at its ceiling does not block the
        // queue: the next item on a different remote starts instead.
        for status in pendingStatuses where status.phase == .queued {
            let remote = status.request.remote
            if runningPerRemote[remote, default: 0] < perRemoteLimit(remote) {
                return status
            }
        }
        return nil
    }

    /// How many transfers one remote may run at once.
    ///
    /// SFTP AND FTP ARE NOT OBJECT STORES. Every sftp transfer is a channel
    /// on one SSH connection and OpenSSH ships `MaxSessions 10`; this app has
    /// already had a user's NAS start refusing it — and then fail2ban ban it —
    /// for asking an sftp daemon for object-store concurrency. It is the same
    /// per-backend split `ICloudDestinationReshape.syncMoveConcurrency` makes,
    /// scaled down because these are byte transfers rather than latency-bound
    /// round trips.
    ///
    /// The type is resolved once per remote through rclone (following crypt /
    /// alias / chunker / compress wrappers to the backend underneath) and
    /// cached; until it answers, the conservative middle value applies, so a
    /// slow probe can only ever under-drive a remote, never over-drive one.
    func perRemoteLimit(_ remote: String) -> Int {
        switch backendTypes[remote] {
        case "sftp", "ftp":
            return 1
        case "webdav", "http", "nextcloud", "owncloud", "smb":
            return 2
        case .some(let type) where !type.isEmpty:
            // Object stores: every request is independent and the server is
            // built for thousands of them, so the global cap is the only
            // binding constraint.
            return Self.maxConcurrentDownloads
        default:
            return 2
        }
    }

    private func start(_ status: OfflineDownloadStatus) {
        let id = status.id
        var updated = status
        updated.phase = .downloading
        updated.failureReason = nil
        statuses[id] = updated
        stopIntents[id] = nil
        rateSamples[id] = [(Date(), updated.receivedBytes)]
        syncDerived()
        runners[id] = Task { [weak self] in
            await self?.run(id: id)
        }
    }

    // MARK: - One transfer

    private func run(id: String) async {
        guard let request = statuses[id]?.request else { return }
        let partURL = parts.partURL(id)

        do {
            try await transfer(id: id, request: request, partURL: partURL)
        } catch is CancellationError {
            finishCancelled(id: id)
            return
        } catch {
            if Task.isCancelled {
                finishCancelled(id: id)
                return
            }
            fail(id: id, reason: error.localizedDescription)
            Self.log.error("offline download failed for \(LogRedaction.text(id), privacy: .public): \(LogRedaction.text(String(describing: error)), privacy: .public)")
            return
        }
        // Success path completed inside `transfer`.
        runners[id] = nil
        pump()
    }

    private func transfer(id: String, request: OfflineDownloadRequest, partURL: URL) async throws {
        // A part left from a previous session is only appended to when its
        // sidecar still describes THIS object. Anything else starts clean.
        var sidecar = parts.sidecar(id)
        if let existing = sidecar,
           existing.remote != request.remote || existing.path != request.path {
            parts.discard(id)
            sidecar = nil
            resetReceived(id: id)
        }

        var total = sidecar?.totalBytes ?? 0
        var validator = sidecar?.validator
        var resumable = sidecar?.resumable ?? true

        while true {
            try Task.checkCancellation()
            try recheckSpaceIfDue()

            let offset = parts.bytesOnDisk(id)
            if total > 0 && offset >= total { break }

            let result = try await transport.fetchWindow(
                remote: request.remote,
                path: request.path,
                offset: offset,
                maxBytes: RcloneRangeTransport.windowBytes,
                appendingTo: partURL,
                onProgress: { [weak self] windowBytes in
                    Task { @MainActor [weak self] in
                        self?.setReceived(id: id, bytes: offset + windowBytes)
                    }
                }
            )

            if let reported = result.totalBytes, reported > 0 { total = reported }
            // The object moving under a paused download is the one way a
            // resume could splice two different files together. A changed
            // validator throws the partial away and starts over rather than
            // producing a container that decrypts perfectly and is garbage.
            if let seen = result.validator {
                if let known = validator, known != seen, offset > 0 {
                    parts.discard(id)
                    resetReceived(id: id)
                    validator = seen
                    Self.log.info("offline part for \(LogRedaction.text(id), privacy: .public) discarded: object changed on the remote")
                    continue
                }
                validator = seen
            }
            if offset == 0 && !result.honoredRange {
                // The server ignored Range: this object can be fetched, but
                // never continued from an offset.
                resumable = false
            }

            parts.writeSidecar(
                OfflinePartStore.Sidecar(remote: request.remote, path: request.path,
                                         totalBytes: total, validator: validator,
                                         resumable: resumable),
                for: id)
            applyWindowOutcome(id: id, total: total, resumable: resumable)

            if result.reachedEnd { break }
            if result.bytesWritten == 0 {
                // No progress and not at the end: refuse to spin.
                throw OfflineTransportError.noResponse(request.path)
            }
        }

        try Task.checkCancellation()

        let onDisk = parts.bytesOnDisk(id)
        if total <= 0 { total = onDisk }
        // Belt to the store's braces: a short part never reaches `store()`.
        guard onDisk == total, onDisk > 0 else {
            throw OfflineMediaError.truncatedSource(expected: total, actual: onDisk)
        }

        try await store.store(
            id: id, remote: request.remote, path: request.path, kind: request.kind,
            captureTS: request.captureTS, duration: request.duration,
            from: partURL, expectedBytes: total
        )
        parts.discard(id)
        statuses.removeValue(forKey: id)
        rateSamples[id] = nil
        stopIntents[id] = nil
        storedIDs.insert(id)
        storedTotalBytes = await store.totalBytes()
        batchCompleted += 1
        syncDerived()
        persistQueue()
    }

    // MARK: - Transfer outcomes

    private func finishCancelled(id: String) {
        runners[id] = nil
        let intent = stopIntents[id] ?? .pause
        stopIntents[id] = nil
        switch intent {
        case .drop:
            statuses.removeValue(forKey: id)
            parts.discard(id)
        case .pause:
            if var status = statuses[id] {
                status.phase = .paused
                status.bytesPerSecond = nil
                status.receivedBytes = parts.bytesOnDisk(id)
                statuses[id] = status
            }
        }
        rateSamples[id] = nil
        syncDerived()
        persistQueue()
        pump()
    }

    private func fail(id: String, reason: String) {
        runners[id] = nil
        if var status = statuses[id] {
            status.phase = .failed
            status.failureReason = reason
            status.bytesPerSecond = nil
            status.receivedBytes = parts.bytesOnDisk(id)
            statuses[id] = status
            batchCompleted += 1
        }
        rateSamples[id] = nil
        syncDerived()
        persistQueue()
        pump()
    }

    private func applyWindowOutcome(id: String, total: Int64, resumable: Bool) {
        guard var status = statuses[id] else { return }
        if total > 0 { status.totalBytes = total }
        status.resumable = resumable
        statuses[id] = status
        windowsSinceSpaceCheck += 1
        syncDerived()
    }

    /// Live byte count plus a rate measured over a short trailing window. A
    /// rate averaged over the whole transfer goes flat and stops describing
    /// what is happening now, which is the one thing a live figure is for.
    private func setReceived(id: String, bytes: Int64) {
        guard var status = statuses[id], status.phase == .downloading else { return }
        guard bytes > status.receivedBytes else { return }
        status.receivedBytes = bytes

        let now = Date()
        var samples = rateSamples[id] ?? []
        samples.append((now, bytes))
        samples.removeAll { now.timeIntervalSince($0.at) > Self.rateWindow }
        rateSamples[id] = samples
        if let first = samples.first, samples.count > 1 {
            let seconds = now.timeIntervalSince(first.at)
            if seconds > 0.5 {
                status.bytesPerSecond = Double(bytes - first.bytes) / seconds
            }
        }
        statuses[id] = status
        if let fraction = status.fraction { itemFractions[id] = fraction }
    }

    /// Back to zero after the partial was thrown away (a changed object, or a
    /// part that can no longer be proved to belong to this file).
    private func resetReceived(id: String) {
        guard var status = statuses[id] else { return }
        status.receivedBytes = 0
        status.bytesPerSecond = nil
        statuses[id] = status
        rateSamples[id] = [(Date(), 0)]
        syncDerived()
    }

    private static let rateWindow: TimeInterval = 8

    /// Re-run the storage guard across everything still in flight, every
    /// `spaceRecheckWindows` windows (~128 MiB of traffic). Per-item checks
    /// would miss the case this exists for: several transfers each fitting on
    /// their own while together they fill the disk.
    private func recheckSpaceIfDue() throws {
        guard windowsSinceSpaceCheck >= Self.spaceRecheckWindows else { return }
        windowsSinceSpaceCheck = 0
        let remaining = pendingRemainingBytes()
        let available = Self.availableBytes()
        guard remaining + Self.headroomBytes > available else { return }
        haltForSpace(remainingBytes: remaining, available: available)
        throw CancellationError()
    }

    /// Out of room mid-queue: stop everything, keep every row (and every
    /// partial), and say why. Nothing is thrown away — the user frees space
    /// and taps Resume All.
    private func haltForSpace(remainingBytes: Int64, available: Int64) {
        let message = OfflineDownloadError.insufficientStorage(
            neededBytes: remainingBytes + Self.headroomBytes,
            availableBytes: available
        ).errorDescription ?? String(localized: "Not enough free space.",
                                     comment: "Offline downloads: short storage-guard message")
        let active = statuses.values.filter { $0.phase == .queued || $0.phase == .downloading }
        for status in active {
            stopIntents[status.id] = .pause
            runners[status.id]?.cancel()
            var paused = status
            paused.phase = .paused
            paused.bytesPerSecond = nil
            statuses[status.id] = paused
        }
        syncDerived()
        persistQueue()
        noticeMessage = String(localized: "Downloads stopped — \(message)",
                               comment: "Offline downloads: queue halted because the disk filled up")
        Self.log.error("offline download queue halted: low disk space")
    }

    // MARK: - Derived publishing

    /// Keep the low-churn mirrors in step with `statuses`.
    private func syncDerived() {
        let ids = Set(statuses.keys)
        if pendingIDs != ids { pendingIDs = ids }
        var fractions: [String: Double] = [:]
        for (id, status) in statuses {
            fractions[id] = status.fraction ?? 0
        }
        if itemFractions != fractions { itemFractions = fractions }
    }

    private func persistQueue() {
        let records = statuses.values
            .sorted { $0.sequence < $1.sequence }
            .map {
                OfflineQueueRecord(request: $0.request,
                                   phase: $0.phase == .downloading ? .queued : $0.phase,
                                   failureReason: $0.failureReason,
                                   sequence: $0.sequence)
            }
        guard let data = try? JSONEncoder().encode(records) else { return }
        // Chained, not fired in parallel: two snapshots racing to the store
        // can land out of order, and the loser would leave a STALE intent on
        // disk — the one thing this ledger exists to get right.
        let previous = ledgerWrite
        ledgerWrite = Task { [store] in
            _ = await previous?.value
            await store.saveQueueLedger(data)
        }
    }

    // MARK: - Backend probe

    /// Ask rclone what a remote actually is, following crypt/alias/chunker/
    /// compress wrappers down to the backend that moves the bytes. Fire and
    /// forget: the answer only ever relaxes or tightens the per-remote limit
    /// for the NEXT scheduling decision.
    private func probeBackend(_ remote: String) {
        guard backendTypes[remote] == nil, !backendProbes.contains(remote) else { return }
        backendProbes.insert(remote)
        Task { [weak self] in
            let type = await Self.resolveBackendType(remote)
            guard let self else { return }
            self.backendProbes.remove(remote)
            guard !type.isEmpty else { return }
            self.backendTypes[remote] = type
            self.pump()
        }
    }

    private nonisolated static func resolveBackendType(_ remote: String) async -> String {
        let passthrough: Set<String> = ["crypt", "alias", "chunker", "compress", "sync"]
        var name = remote.hasSuffix(":") ? String(remote.dropLast()) : remote
        for _ in 0..<8 {
            guard !name.isEmpty,
                  let json = try? JSONSerialization.data(withJSONObject: ["name": name]),
                  let section = await rcConfigGet(json) else { return "" }
            guard let type = section["type"]?.lowercased(), !type.isEmpty else { return "" }
            guard passthrough.contains(type) else { return type }
            guard let wrapped = section["remote"], !wrapped.isEmpty else { return type }
            guard let colon = wrapped.firstIndex(of: ":") else { return "local" }
            name = String(wrapped[wrapped.startIndex..<colon])
            if name.isEmpty { return "local" }
        }
        return ""
    }

    /// `Rclone` is main-actor isolated on tvOS, so the RC call is made from
    /// the main actor and only its RESULT crosses back.
    @MainActor
    private static func rcConfigGet(_ json: Data) async -> [String: String]? {
        await withCheckedContinuation { (continuation: CheckedContinuation<[String: String]?, Never>) in
            let box = OfflineResumeOnce(continuation)
            Rclone.getInstance().request(queryString: "config/get", jsonData: json,
                                         timeout: 20, decodeAs: [String: String].self) { value, error in
                box.resume(error == nil ? value : nil)
            }
        }
    }

    // MARK: - Free space

    /// Volume capacity available for "important" usage (the API Apple says to
    /// use for user-initiated downloads; tvOS lacks it, so it falls back to
    /// the plain available-capacity key). Unknowable → `Int64.max` so a probe
    /// failure never bricks downloads outright.
    public nonisolated static func availableBytes() -> Int64 {
        let probe = URL(fileURLWithPath: NSHomeDirectory())
        #if os(tvOS)
        if let values = try? probe.resourceValues(forKeys: [.volumeAvailableCapacityKey]),
           let capacity = values.volumeAvailableCapacity {
            return Int64(capacity)
        }
        #else
        if let values = try? probe.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]),
           let capacity = values.volumeAvailableCapacityForImportantUsage {
            return capacity
        }
        #endif
        return .max
    }
}

/// A completion handler that never fires must not strand a probe, and one
/// that fires twice must not trap. Same guard the repair path uses.
private final class OfflineResumeOnce: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<[String: String]?, Never>?

    init(_ continuation: CheckedContinuation<[String: String]?, Never>) {
        self.continuation = continuation
    }

    func resume(_ value: [String: String]?) {
        lock.lock()
        let pending = continuation
        continuation = nil
        lock.unlock()
        pending?.resume(returning: value)
    }
}

#endif // !FILE_PROVIDER_EXTENSION
