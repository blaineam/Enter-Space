//
//  BandwidthStore.swift
//  Enter Space
//
//  Per-sync bandwidth accounting with 90-day rolling retention.
//  Backed by EncryptedSQLiteStore under a STABLE, never-rolling KEK
//  (`StableLocalDBKEK.bandwidth`). Older builds wrapped the DEK under the
//  rolling rclone RC password (or a half-migrated "stable then rewrap to
//  RC password" path) — those DBs are opened once via
//  `.stableWithLegacyFallback` and re-keyed in place. We never re-wrap
//  back onto the rolling password, never mint a replacement KEK while the
//  real one might still exist, and never orphan/recreate an unreadable
//  history DB into an empty one (that was the multi-month orphan pile).
//
//  Schema:
//    records(id, day_key TEXT, payload BLOB)
//      day_key  — YYYY-MM-DD in plaintext (needed for date-range
//                 queries and 90-day pruning; not sensitive on its own).
//      payload  — AES-GCM({ syncId, syncName, date, bytes }) sealed
//                 under the store DEK.
//

import Foundation
import Combine
import CryptoKit
import OSLog
import SQLite3
#if os(iOS) || os(tvOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif

private let bandwidthLogger = os.Logger(subsystem: "com.blainemiller.ReSpace", category: "BandwidthStore")

// MARK: - Record

private struct BandwidthRecord: Codable {
    let syncId: UUID
    let syncName: String
    let date: Date
    let bytes: Int64
}

// MARK: - Store

final class BandwidthStore: ObservableObject, @unchecked Sendable {
    static let shared = BandwidthStore()

    @Published var isBandwidthCapReached: Bool = false
    @Published var todayBytesTotal: Int64 = 0
    @Published var monthBytesTotal: Int64 = 0
    @Published var last30DaysSeries: [(date: Date, bytes: Int64)] = []
    @Published var last30DaysTotal: Int64 = 0
    @Published var todayHourlySeries: [(date: Date, bytes: Int64)] = []

    // MARK: - Private

    private var store: EncryptedSQLiteStore?
    private let lock = NSLock()

    /// Per-day aggregates so queries don't decrypt + JSON-decode every
    /// record on every call (the decoder's .iso8601 strategy made each
    /// row cost a Calendar copy — with a month of sampler rows queried
    /// per UI tick this pinned a core). Past days are immutable, so each
    /// day is decoded at most once; inserts update the entry in place.
    /// Guarded by `lock`. Invalidated by prune.
    private struct DayAggregate {
        var globalBytes: Int64 = 0            // global-sampler rows only
        var perSync: [UUID: Int64] = [:]      // non-sampler rows
        var perName: [String: Int64] = [:]    // non-sampler rows
    }
    private var dayAggregates: [String: DayAggregate] = [:]
    private let encoder: JSONEncoder
    private let decoder: JSONDecoder
    private let queue = DispatchQueue(label: "com.blainemiller.ReSpace.BandwidthStore",
                                      qos: .utility)
    private let retentionDays = 90
    private var refreshTimer: Timer?
    private var foregroundObserver: Any?
    private var syncObserver: Any?
    private var serverReadyObserver: Any?
    /// Coalesces rapid-fire refresh requests so only one query runs at a time.
    private var refreshPending = false

    // MARK: - Global rclone byte sampling

    /// Last absolute byte count seen from rclone's `core/stats` (no group),
    /// covering all rclone activity since the RC server started — scheduled
    /// syncs, manual transfers, photos backup, server-side ops, etc. We
    /// compute deltas between samples and persist those as records so the
    /// chart captures EVERYTHING rclone moves, not just scheduled syncs.
    /// Persisted across launches via App Group UserDefaults. Lost-on-restart
    /// in-memory state was the root cause of multi-GB gaps in the chart:
    /// when the app exits but the rclone server keeps running (e.g. in the
    /// FPE), the next launch saw `lastGlobalAbsoluteBytes = 0` and would
    /// either over-count (records `current` as the full delta from zero)
    /// or under-count (when paired with a server restart in the same gap).
    /// Now we keep the (absolute counter, server-start-epoch) tuple in
    /// UserDefaults so we can correctly decide whether a "counter went
    /// backwards" event was a server restart or just a stale local copy.
    private var lastGlobalAbsoluteBytes: Int64 = 0
    /// Approximate rclone-server start time from a previous sample, used
    /// to detect actual server restarts vs. just app restarts. Persisted.
    private var lastServerStartEpoch: TimeInterval = 0
    private var globalSampleTimer: Timer?
    /// Sample every 2 s instead of 10 s — keeps the worst-case "missed
    /// bytes during a server crash window" to ~2 seconds × bandwidth
    /// instead of 10 s. Cheap call (a few-counter JSON response over
    /// loopback HTTPS).
    private let globalSampleInterval: TimeInterval = 2
    private static let lastBytesKey = "enter-space-bandwidth-last-absolute-bytes"
    private static let lastServerStartKey = "enter-space-bandwidth-last-server-start-epoch"
    /// Special syncId used for samples that aren't attributable to a single
    /// scheduled sync (manual transfers, listings, etc.). UUID is deterministic
    /// so queries can filter it out of per-sync top-consumer reports.
    private static let globalSampleSyncId = UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
    private static let globalSampleSyncName = "rclone (overall)"

    private static let dbSchema = """
    CREATE TABLE IF NOT EXISTS records (
        id      INTEGER PRIMARY KEY AUTOINCREMENT,
        day_key TEXT    NOT NULL,
        payload BLOB    NOT NULL
    );
    CREATE INDEX IF NOT EXISTS idx_records_day ON records(day_key);
    """

    // MARK: - Init

    private init() {
        let enc = JSONEncoder()
        enc.dateEncodingStrategy = .iso8601
        self.encoder = enc

        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        self.decoder = dec

        // Store starts nil — initialized when the rclone server is ready
        // and the shared password (KEK source) is available.
        self.store = nil

        // Wait for the RC server to be healthy before opening the encrypted
        // database. The sharedPassword used as KEK is only reliably available
        // after RcloneManager.setupServer() has run.
        // Dispatch openStore() through the serial queue so that self.store is
        // written on the same queue that record() and refreshPublishedTotals()
        // read it from — eliminates cross-thread visibility races.
        serverReadyObserver = NotificationCenter.default.addObserver(
            forName: .rcloneServerReady,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            guard let self else { return }
            if let obs = self.serverReadyObserver {
                NotificationCenter.default.removeObserver(obs)
                self.serverReadyObserver = nil
            }
            self.queue.async { [weak self] in
                self?.openStore()
            }
        }

        startAutoRefresh()
    }

    /// Legacy KEK key used by the pre-StableLocalDBKEK BandwidthStore. Still
    /// read so an existing DEK wrapped under that secret migrates once into
    /// `StableLocalDBKEK.bandwidth`.
    private static let legacyBandwidthKEKKey = "enter-space-bandwidth-kek"
    private static let legacyBandwidthKEKKVSKey = "enter-space-bandwidth-kek-v1"

    /// All candidate legacy wrapping secrets, in try order, for one-shot
    /// migration into the stable bandwidth purpose.
    private static func legacyKEKCandidates() -> [String] {
        var keys = StableLocalDBKEK.legacyRollingPasswords()
        // Pre-shared-StableLocalDBKEK bandwidth secret (triple-tiered under
        // its own keys — import into the new purpose's tiers when found).
        if let kc = KeychainManager.shared.getStringDeviceLocal(forKey: legacyBandwidthKEKKey),
           !kc.isEmpty, !keys.contains(kc) {
            keys.append(kc)
        }
        if let ud = UserDefaults.appGroup.string(forKey: legacyBandwidthKEKKey),
           !ud.isEmpty, !keys.contains(ud) {
            keys.append(ud)
        }
        if let kvs = ICloudKVSGate.store {
            kvs.synchronize()
            if let cloud = kvs.string(forKey: legacyBandwidthKEKKVSKey),
               !cloud.isEmpty, !keys.contains(cloud) {
                keys.append(cloud)
            }
        }
        if let salt = UserDefaults.appGroup.string(forKey: "bandwidthStoreEncryptionSalt"),
           !salt.isEmpty, !keys.contains(salt) {
            keys.append(salt)
        }
        return keys
    }

    /// Candidate DB files, newest durable location first. Includes the
    /// historical sandbox path and any orphaned v3 files left by the old
    /// "can't unwrap → rename + empty recreate" path so they can be
    /// recovered once, not re-orphaned.
    private static func candidateDatabaseURLs() -> [URL] {
        var urls: [URL] = []
        let primary = databaseURL()
        urls.append(primary)

        // Prior half-migration: sandbox Application Support bandwidth_v*.db
        let sandboxSupport = FileManager.default
            .urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
            .appendingPathComponent("com.blainemiller.ReSpace", isDirectory: true)
        for name in ["bandwidth_v3.db", "bandwidth_v2.db", "bandwidth.db"] {
            let u = sandboxSupport.appendingPathComponent(name)
            if u.path != primary.path { urls.append(u) }
        }

        // Orphans next to sandbox files (and next to primary, if any).
        for dir in [sandboxSupport, primary.deletingLastPathComponent()] {
            guard let entries = try? FileManager.default.contentsOfDirectory(atPath: dir.path) else { continue }
            let orphans = entries
                .filter { $0.hasPrefix("bandwidth_v3.db.orphaned-")
                    && !$0.contains("-shm") && !$0.contains("-wal") }
                .sorted()
                .reversed()
            for name in orphans {
                urls.append(dir.appendingPathComponent(name))
            }
        }
        // De-dupe while preserving order.
        var seen = Set<String>()
        return urls.filter { seen.insert($0.path).inserted }
    }

    /// Opens the encrypted bandwidth database under the stable KEK.
    /// Called once when the RC server becomes healthy (password/keychain
    /// plumbing is then available for *legacy* unwrap only).
    ///
    /// Failure modes:
    ///   * stable KEK unavailable (Keychain locked) → leave `store` nil,
    ///     sampler off; retry is via next launch / next server-ready.
    ///   * no existing file opens → create a *new* DB only at the App Group
    ///     path under the stable KEK (true first-ever install).
    ///   * existing file fails unwrap under stable + all legacy keys → leave
    ///     the file in place (never orphan, never empty-replace). Log and
    ///     disable tracking for this session.
    private func openStore() {
        guard case .ready(let stable) = StableLocalDBKEK.resolve(for: .bandwidth),
              !stable.isEmpty else {
            bandwidthLogger.error("❌ BandwidthStore: stable KEK unavailable — leaving history untouched, tracking deferred")
            return
        }
        let effectiveSource: EncryptedSQLiteKEKSource = .stableWithLegacyFallback(
            stable: stable,
            legacy: { Self.legacyKEKCandidates() }
        )

        let primaryURL = Self.databaseURL()
        try? FileManager.default.createDirectory(
            at: primaryURL.deletingLastPathComponent(),
            withIntermediateDirectories: true)

        // 1. Try every candidate path that might hold recoverable history.
        for url in Self.candidateDatabaseURLs() {
            guard FileManager.default.fileExists(atPath: url.path) else { continue }
            do {
                let s = try EncryptedSQLiteStore(
                    at: url,
                    schema: Self.dbSchema,
                    kekSource: effectiveSource
                )
                // If we opened a non-primary path (sandbox / orphan), copy
                // it into the App Group primary so future launches hit one
                // location. Re-open primary after a best-effort copy.
                if url.path != primaryURL.path {
                    s.close()
                    Self.promoteDatabase(from: url, to: primaryURL)
                    if let promoted = try? EncryptedSQLiteStore(
                        at: primaryURL,
                        schema: Self.dbSchema,
                        kekSource: effectiveSource
                    ) {
                        self.store = promoted
                        bandwidthLogger.notice("✅ BandwidthStore: recovered \(LogRedaction.name(url.lastPathComponent), privacy: .public) → App Group primary under stable KEK")
                    } else {
                        self.store = try EncryptedSQLiteStore(
                            at: url, schema: Self.dbSchema, kekSource: effectiveSource)
                        bandwidthLogger.notice("✅ BandwidthStore: opened recovered \(LogRedaction.name(url.lastPathComponent), privacy: .public) under stable KEK (promotion skipped)")
                    }
                } else {
                    self.store = s
                    bandwidthLogger.notice("✅ BandwidthStore: opened \(LogRedaction.name(url.lastPathComponent), privacy: .public) under stable KEK")
                }
                UserDefaults.appGroup.removeObject(forKey: "bandwidthStoreEncryptionSalt")
                refreshPublishedTotals()
                startGlobalRcloneSampler()
                return
            } catch {
                bandwidthLogger.error("⚠️ BandwidthStore: could not open \(LogRedaction.name(url.lastPathComponent), privacy: .public): \(LogRedaction.text(error.localizedDescription), privacy: .public)")
                // Continue — try next candidate. Never rename/orphan here.
            }
        }

        // 2. No existing file opened. Create fresh primary only when none
        // of the candidate files exist (true first install). If candidates
        // exist but none decrypt, leave them alone and stay offline.
        let anyCandidateExists = Self.candidateDatabaseURLs().contains {
            FileManager.default.fileExists(atPath: $0.path)
        }
        if anyCandidateExists {
            bandwidthLogger.error("❌ BandwidthStore: history files exist but no KEK opens them — leaving files untouched; tracking disabled this session")
            return
        }

        do {
            self.store = try EncryptedSQLiteStore(
                at: primaryURL,
                schema: Self.dbSchema,
                kekSource: effectiveSource
            )
            bandwidthLogger.notice("✅ BandwidthStore: created fresh App Group store under stable KEK")
            refreshPublishedTotals()
            startGlobalRcloneSampler()
        } catch {
            bandwidthLogger.error("❌ BandwidthStore: could not create store — \(LogRedaction.text(error.localizedDescription), privacy: .public)")
        }
    }

    /// Best-effort copy of a recovered DB (and WAL/SHM sidecars) into the
    /// App Group primary path. Overwrites an empty/stale primary only.
    private static func promoteDatabase(from source: URL, to dest: URL) {
        let fm = FileManager.default
        for ext in ["", "-wal", "-shm"] {
            let src = URL(fileURLWithPath: source.path + ext)
            let dst = URL(fileURLWithPath: dest.path + ext)
            guard fm.fileExists(atPath: src.path) else { continue }
            try? fm.removeItem(at: dst)
            try? fm.copyItem(at: src, to: dst)
        }
    }

    /// Starts a timer that polls rclone's `core/stats` (no group) every
    /// `globalSampleInterval` seconds. Each delta from the prior sample is
    /// persisted as a record so the chart reflects every byte rclone moves,
    /// not just bytes attributed to a scheduled sync. Handles RC server
    /// restarts (counter resets to 0) without losing or duplicating data.
    private func startGlobalRcloneSampler() {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.globalSampleTimer?.invalidate()
            self.globalSampleTimer = Timer.scheduledTimer(
                withTimeInterval: self.globalSampleInterval, repeats: true
            ) { [weak self] _ in
                Task { [weak self] in
                    await self?.sampleGlobalRcloneBytes()
                }
            }
            bandwidthLogger.notice("⏱️ BandwidthStore: started global rclone sampler (every \(LogRedaction.text(self.globalSampleInterval), privacy: .public)s)")
        }
    }

    /// Polls `core/stats` (no group) and persists the delta since the last
    /// sample. Distinguishes a *server* restart (rclone process restarted,
    /// counter genuinely zeroed) from an *app* restart (in-memory state
    /// lost but the server still has accumulated bytes from before) by
    /// comparing rclone's `elapsedTime` field against the persisted
    /// server-start epoch from the previous sample.
    private func sampleGlobalRcloneBytes() async {
        guard let stats = await Self.queryGlobalRcloneStats() else { return }
        let current = stats.bytes
        let serverStartEpoch = Date().timeIntervalSince1970 - stats.elapsedTime

        // Rehydrate persisted state on the first sample after a launch.
        if lastGlobalAbsoluteBytes == 0 && lastServerStartEpoch == 0 {
            lastGlobalAbsoluteBytes = Int64(UserDefaults.appGroup.integer(forKey: Self.lastBytesKey))
            lastServerStartEpoch = UserDefaults.appGroup.double(forKey: Self.lastServerStartKey)
        }

        let serverRestarted: Bool
        if lastServerStartEpoch == 0 {
            // First-ever sample on a fresh install — no prior state.
            serverRestarted = false
        } else {
            // Allow ~3 s of wobble between captures (network jitter, clock
            // adjustments). If the recomputed start epoch jumped more than
            // that, it's a different process and the counter is fresh.
            serverRestarted = abs(serverStartEpoch - lastServerStartEpoch) > 3.0
        }

        let delta: Int64
        if serverRestarted {
            // Counter zeroed — record only what's accumulated since the
            // new server started. We can't recover what was transferred
            // during the crash window, but at least we don't double-count
            // earlier bytes the previous server had already reported.
            bandwidthLogger.notice("🔄 BandwidthStore: rclone server restart detected (lastEpoch=\(self.lastServerStartEpoch) currentEpoch=\(serverStartEpoch)) — recording \(current) bytes from new session")
            delta = current
        } else if current >= lastGlobalAbsoluteBytes {
            // Normal forward progression.
            delta = current - lastGlobalAbsoluteBytes
        } else {
            // Server didn't restart per elapsedTime, but counter went
            // backwards. Treat as a recoverable glitch — log and skip
            // this sample so we don't record a negative or wildly wrong
            // delta.
            bandwidthLogger.error("⚠️ BandwidthStore: counter went backwards without server restart (last=\(self.lastGlobalAbsoluteBytes) current=\(current)) — skipping sample")
            return
        }

        lastGlobalAbsoluteBytes = current
        lastServerStartEpoch = serverStartEpoch
        UserDefaults.appGroup.set(Int(current), forKey: Self.lastBytesKey)
        UserDefaults.appGroup.set(serverStartEpoch, forKey: Self.lastServerStartKey)

        guard delta > 0 else { return }
        let rec = BandwidthRecord(
            syncId: Self.globalSampleSyncId,
            syncName: Self.globalSampleSyncName,
            date: Date(),
            bytes: delta
        )
        queue.async { [weak self] in
            guard let self else { return }
            self.insertRecord(rec, dayKey: self.isoDateKey(for: rec.date))
            self.pruneOldRecords()
            self.refreshPublishedTotals()
        }
    }

    /// Server-stat snapshot: total bytes + how long the server has been
    /// running. Used together to detect a fresh-start counter reset.
    private struct GlobalStatsSnapshot {
        let bytes: Int64
        let elapsedTime: TimeInterval
    }

    /// Hits `core/stats` (no group) and returns the byte counter and
    /// elapsedTime. Includes server-side copy/move bytes which rclone
    /// tracks separately.
    private static func queryGlobalRcloneStats() async -> GlobalStatsSnapshot? {
        let baseUrl = await Rclone.getInstance().getRcUrl()
        let url = baseUrl.appendingPathComponent("core/stats")

        let password = Rclone.getInstance().sharedPassword
        guard !password.isEmpty else { return nil }
        let auth = "Basic \("\(defaultUser):\(password)".data(using: .utf8)!.base64EncodedString())"

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(auth, forHTTPHeaderField: "Authorization")
        // No `group` parameter → totals across all groups
        request.httpBody = try? JSONSerialization.data(withJSONObject: ["short": true] as [String: Any])

        do {
            let (data, _) = try await CertificateTrustHelper.sharedTrustingSession.data(for: request)
            guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                return nil
            }
            let bytes = (json["bytes"] as? Int64) ?? 0
            let serverCopy = (json["serverSideCopyBytes"] as? Int64) ?? 0
            let serverMove = (json["serverSideMoveBytes"] as? Int64) ?? 0
            let elapsed = (json["elapsedTime"] as? Double) ?? 0
            return GlobalStatsSnapshot(bytes: bytes + serverCopy + serverMove,
                                       elapsedTime: elapsed)
        } catch {
            bandwidthLogger.error("⚠️ BandwidthStore: core/stats poll failed: \(LogRedaction.text(error.localizedDescription), privacy: .public)")
            return nil
        }
    }

    private func startAutoRefresh() {
        DispatchQueue.main.async { [weak self] in
            self?.refreshTimer = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in
                self?.refreshPublishedTotals()
            }
        }

        // Refresh immediately when any sync finishes
        syncObserver = NotificationCenter.default.addObserver(
            forName: .syncExecutionStateChanged,
            object: nil, queue: .main
        ) { [weak self] _ in
            self?.refreshPublishedTotals()
        }

        #if os(iOS) || os(tvOS)
        foregroundObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.willEnterForegroundNotification,
            object: nil, queue: .main
        ) { [weak self] _ in
            self?.refreshPublishedTotals()
        }
        #elseif os(macOS)
        foregroundObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.willBecomeActiveNotification,
            object: nil, queue: .main
        ) { [weak self] _ in
            self?.refreshPublishedTotals()
        }
        #endif
    }

    // MARK: - Storage URL

    /// Durable location: App Group container (survives the same way as
    /// Media Index / conf). Not the sandbox Application Support path the
    /// pre-stable builds used.
    private static func databaseURL() -> URL {
        let base = FileManager.default.containerURL(
            forSecurityApplicationGroupIdentifier: ESAppGroup.id)
            ?? FileManager.default.urls(for: .applicationSupportDirectory,
                                        in: .userDomainMask).first!
        let folder = base.appendingPathComponent("Bandwidth", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder,
                                                 withIntermediateDirectories: true)
        return folder.appendingPathComponent("bandwidth.sqlite")
    }

    // MARK: - Write

    /// Record bytes transferred for a completed sync run. Thread-safe.
    /// Published totals are refreshed automatically via the syncExecutionStateChanged
    /// notification observer (the caller posts that notification after calling this).
    func record(syncId: UUID, syncName: String, bytes: Int64, date: Date = Date()) {
        #if DEBUG
        // Unit tests run production-identity hosts: a fixture sync's run must not
        // land in the owner's bandwidth history.
        if SharedData.testStoresOverride != nil { return }
        #endif
        guard bytes > 0 else {
            print("📊 BandwidthStore: skipping record for '\(syncName)' — bytes=\(bytes)")
            return
        }
        print("📊 BandwidthStore: recording \(bytes) bytes for '\(syncName)' (store=\(store != nil ? "ready" : "nil"))")
        queue.async { [weak self] in
            guard let self else { return }
            self.insertRecord(BandwidthRecord(syncId: syncId,
                                             syncName: syncName,
                                             date: date,
                                             bytes: bytes),
                              dayKey: self.isoDateKey(for: date))
            self.pruneOldRecords()
        }
    }

    // MARK: - Query

    // The chart-driving totals sum records authored by the global rclone
    // sampler (syncId == globalSampleSyncId). Per-sync records are also
    // stored — but only consulted by the per-sync attribution APIs below
    // — so we never double-count bytes that the global sampler already
    // captured.

    func todayBytes() -> Int64 {
        lock.lock()
        defer { lock.unlock() }
        return aggregateLocked(forDayKey: isoDateKey(for: Date())).globalBytes
    }

    func thisMonthBytes() -> Int64 {
        let cal = Calendar.current
        let now = Date()
        guard let monthStart = cal.date(from: cal.dateComponents([.year, .month], from: now)) else {
            return todayBytes()
        }
        let keys = dayKeys(from: monthStart, to: now)
        lock.lock()
        defer { lock.unlock() }
        return keys.reduce(0) { $0 + aggregateLocked(forDayKey: $1).globalBytes }
    }

    /// Returns the top bandwidth consumers aggregated over the last `days` calendar days.
    /// Excludes the global sampler so this only shows scheduled-sync attribution.
    func topConsumers(limit: Int = 5, inLast days: Int = 30) -> [(name: String, bytes: Int64)] {
        let cutoff = Calendar.current.date(byAdding: .day, value: -days, to: Date()) ?? Date()
        let keys = dayKeys(from: cutoff, to: Date())
        lock.lock()
        var totals: [String: Int64] = [:]
        for key in keys {
            for (name, bytes) in aggregateLocked(forDayKey: key).perName {
                totals[name, default: 0] += bytes
            }
        }
        lock.unlock()
        return totals.map { ($0.key, $0.value) }
            .sorted { $0.1 > $1.1 }
            .prefix(limit)
            .map { $0 }
    }

    /// Returns total bytes consumed by a specific sync over a time window.
    func bytesForSync(syncId: UUID, inLast days: Int = 30) -> Int64 {
        let cutoff = Calendar.current.date(byAdding: .day, value: -days, to: Date()) ?? Date()
        let keys = dayKeys(from: cutoff, to: Date())
        lock.lock()
        defer { lock.unlock() }
        return keys.reduce(0) { sum, key in
            let agg = aggregateLocked(forDayKey: key)
            let bytes = syncId == Self.globalSampleSyncId
                ? agg.globalBytes
                : agg.perSync[syncId, default: 0]
            return sum + bytes
        }
    }

    /// Returns today's bytes for a specific sync.
    func todayBytesForSync(syncId: UUID) -> Int64 {
        lock.lock()
        defer { lock.unlock() }
        let agg = aggregateLocked(forDayKey: isoDateKey(for: Date()))
        return syncId == Self.globalSampleSyncId
            ? agg.globalBytes
            : agg.perSync[syncId, default: 0]
    }

    /// Returns per-day totals for the last `days` calendar days, oldest first.
    /// Uses only the global sampler — accurate overall rclone activity total.
    func dailySeries(forLast days: Int = 30) -> [(date: Date, bytes: Int64)] {
        let cal = Calendar.current
        let today = cal.startOfDay(for: Date())
        let dayList: [(Date, String)] = (0..<days).reversed().compactMap { offset in
            guard let day = cal.date(byAdding: .day, value: -offset, to: today) else { return nil }
            return (day, isoDateKey(for: day))
        }
        lock.lock()
        defer { lock.unlock() }
        return dayList.map { ($0.0, aggregateLocked(forDayKey: $0.1).globalBytes) }
    }

    /// Returns per-hour totals for today (hours 0–23), oldest first.
    /// Uses only the global sampler — accurate overall rclone activity total.
    func hourlySeriesToday() -> [(date: Date, bytes: Int64)] {
        let cal = Calendar.current
        let now = Date()
        let startOfDay = cal.startOfDay(for: now)
        let todayRecords = records(forDayKey: isoDateKey(for: now))
            .filter { $0.syncId == Self.globalSampleSyncId }
        var buckets = [Int: Int64]()
        for rec in todayRecords {
            let hour = cal.component(.hour, from: rec.date)
            buckets[hour, default: 0] += rec.bytes
        }
        let currentHour = cal.component(.hour, from: now)
        return (0...currentHour).compactMap { hour -> (Date, Int64)? in
            guard let hourDate = cal.date(byAdding: .hour, value: hour, to: startOfDay) else { return nil }
            return (hourDate, buckets[hour, default: 0])
        }
    }

    // MARK: - Cap evaluation

    func isOverDailyCap() -> Bool {
        guard let capBytes = SharedData.parseCap(SharedData.bandwidthDailyCap), capBytes > 0 else { return false }
        return todayBytes() >= capBytes
    }

    func isOverMonthlyCap() -> Bool {
        guard let capBytes = SharedData.parseCap(SharedData.bandwidthMonthlyCap), capBytes > 0 else { return false }
        return thisMonthBytes() >= capBytes
    }

    /// Refreshes @Published totals and cap state from stored records.
    /// Coalesced: if a refresh is already queued, additional calls are no-ops
    /// so the serial queue doesn't back up with redundant work.
    func refreshPublishedTotals() {
        lock.lock()
        if refreshPending {
            lock.unlock()
            return
        }
        refreshPending = true
        lock.unlock()

        queue.async { [weak self] in
            guard let self else { return }
            let today = self.todayBytes()
            let month = self.thisMonthBytes()
            let series = self.dailySeries(forLast: 30)
            let hourly = self.hourlySeriesToday()
            let seriesTotal = series.reduce(0) { $0 + $1.bytes }
            let capped = self.isOverCap(todayBytes: today, monthBytes: month)

            bandwidthLogger.notice("🔄 refresh: today=\(today) store=\(self.store != nil ? "ok" : "nil")")

            self.lock.lock()
            self.refreshPending = false
            self.lock.unlock()

            DispatchQueue.main.async {
                // Only publish when something ACTUALLY changed. The 5s refresh
                // timer fires regardless of activity; blindly reassigning these
                // @Published values made objectWillChange fire every 5s, which
                // re-rendered the entire ContentView tree (it @ObservedObject's
                // this store) — collapsing open ••• context menus and snapping
                // the file browser's scroll to the top. When idle, today/month/
                // totals/counts are unchanged → no-op → no re-render.
                let changed = self.todayBytesTotal != today
                    || self.monthBytesTotal != month
                    || self.isBandwidthCapReached != capped
                    || self.last30DaysTotal != seriesTotal
                    || self.last30DaysSeries.count != series.count
                    || self.todayHourlySeries.count != hourly.count
                guard changed else { return }
                self.todayBytesTotal = today
                self.monthBytesTotal = month
                self.isBandwidthCapReached = capped
                self.last30DaysSeries = series
                self.last30DaysTotal = seriesTotal
                self.todayHourlySeries = hourly
            }
        }
    }

    // MARK: - Private helpers

    private func isOverCap(todayBytes: Int64, monthBytes: Int64) -> Bool {
        if let dailyCap = SharedData.parseCap(SharedData.bandwidthDailyCap), dailyCap > 0 {
            if todayBytes >= dailyCap { return true }
        }
        if let monthlyCap = SharedData.parseCap(SharedData.bandwidthMonthlyCap), monthlyCap > 0 {
            if monthBytes >= monthlyCap { return true }
        }
        return false
    }

    private func isoDateKey(for date: Date) -> String {
        let cal = Calendar.current
        let c = cal.dateComponents([.year, .month, .day], from: date)
        // Hand-rolled rather than `String(format:)`: the 30-day series calls
        // this per day on every refresh, and CFString's format path (validate →
        // spec-buffer setup → UTF-16 conversion) dominated the refresh in the
        // 17.8 GB sample. Plain concatenation of zero-padded ints is the same
        // output for the 4/2/2-digit ranges a calendar can produce.
        func pad(_ value: Int, _ width: Int) -> String {
            let digits = String(value)
            return digits.count >= width
                ? digits
                : String(repeating: "0", count: width - digits.count) + digits
        }
        return "\(pad(c.year ?? 0, 4))-\(pad(c.month ?? 0, 2))-\(pad(c.day ?? 0, 2))"
    }

    // MARK: - SQLite read helpers

    private func records(forDayKey key: String) -> [BandwidthRecord] {
        lock.lock()
        defer { lock.unlock() }
        return recordsLocked(forDayKey: key)
    }

    /// Caller must hold `lock`.
    private func recordsLocked(forDayKey key: String) -> [BandwidthRecord] {
        guard let store else { return [] }
        var stmt: OpaquePointer?
        guard store.prepare("SELECT payload FROM records WHERE day_key = ? ORDER BY id", &stmt) == SQLITE_OK else { return [] }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, key, -1, ENC_SQLITE_TRANSIENT)
        return decodeRows(stmt: stmt, store: store)
    }

    /// Aggregate for one day, built at most once per day key (past days
    /// are immutable; today's entry is kept current by insertRecord).
    /// Caller must hold `lock`.
    private func aggregateLocked(forDayKey key: String) -> DayAggregate {
        if let cached = dayAggregates[key] { return cached }
        var agg = DayAggregate()
        for rec in recordsLocked(forDayKey: key) {
            if rec.syncId == Self.globalSampleSyncId {
                agg.globalBytes += rec.bytes
            } else {
                agg.perSync[rec.syncId, default: 0] += rec.bytes
                agg.perName[rec.syncName, default: 0] += rec.bytes
            }
        }
        dayAggregates[key] = agg
        return agg
    }

    /// Day keys from `start` through `end`, inclusive.
    private func dayKeys(from start: Date, to end: Date) -> [String] {
        let cal = Calendar.current
        var keys: [String] = []
        var day = cal.startOfDay(for: start)
        let last = cal.startOfDay(for: end)
        while day <= last, keys.count < 400 {
            keys.append(isoDateKey(for: day))
            guard let next = cal.date(byAdding: .day, value: 1, to: day) else { break }
            day = next
        }
        return keys
    }


    private func decodeRows(stmt: OpaquePointer?, store: EncryptedSQLiteStore) -> [BandwidthRecord] {
        var results: [BandwidthRecord] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            guard let blobPtr = sqlite3_column_blob(stmt, 0) else { continue }
            let n = Int(sqlite3_column_bytes(stmt, 0))
            let blob = Data(bytes: blobPtr, count: n)
            guard let plain = store.decrypt(blob),
                  let rec = try? decoder.decode(BandwidthRecord.self, from: plain) else { continue }
            results.append(rec)
        }
        return results
    }

    // MARK: - SQLite write helpers

    private func insertRecord(_ rec: BandwidthRecord, dayKey: String) {
        guard let store else {
            print("⚠️ BandwidthStore: insertRecord failed — store is nil (database not initialized)")
            return
        }
        guard let plain = try? encoder.encode(rec) else {
            print("⚠️ BandwidthStore: insertRecord failed — could not encode record")
            return
        }
        guard let blob = store.encrypt(plain) else {
            print("⚠️ BandwidthStore: insertRecord failed — encryption failed")
            return
        }
        lock.lock()
        defer { lock.unlock() }
        var stmt: OpaquePointer?
        guard store.prepare("INSERT INTO records(day_key, payload) VALUES (?, ?)", &stmt) == SQLITE_OK else { return }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, dayKey, -1, ENC_SQLITE_TRANSIENT)
        blob.withUnsafeBytes { raw in
            _ = sqlite3_bind_blob(stmt, 2, raw.baseAddress,
                                  Int32(raw.count), ENC_SQLITE_TRANSIENT)
        }
        guard sqlite3_step(stmt) == SQLITE_DONE else { return }
        // Keep the day's cached aggregate current (only if already built —
        // an unbuilt day will aggregate lazily from SQLite on first query).
        if var agg = dayAggregates[dayKey] {
            if rec.syncId == Self.globalSampleSyncId {
                agg.globalBytes += rec.bytes
            } else {
                agg.perSync[rec.syncId, default: 0] += rec.bytes
                agg.perName[rec.syncName, default: 0] += rec.bytes
            }
            dayAggregates[dayKey] = agg
        }
    }

    private func pruneOldRecords() {
        guard let store else { return }
        let cutoff = Calendar.current.date(byAdding: .day,
                                           value: -retentionDays,
                                           to: Date()) ?? Date()
        let cutoffKey = isoDateKey(for: cutoff)
        lock.lock()
        defer { lock.unlock() }
        var stmt: OpaquePointer?
        guard store.prepare("DELETE FROM records WHERE day_key < ?", &stmt) == SQLITE_OK else { return }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, cutoffKey, -1, ENC_SQLITE_TRANSIENT)
        _ = sqlite3_step(stmt)
        // String day keys sort lexicographically in date order.
        dayAggregates = dayAggregates.filter { $0.key >= cutoffKey }
    }
}
