//
//  SyncIntegrity.swift
//  EnterSpace
//
//  Integrity reports: "is everything that should be at the destination
//  actually there, and the right size?" — for any sync, on demand or on a
//  schedule, with an optional repair.
//
//  This is NOT the recovery drill (`BackupVerification`), which restores a
//  sample and hash-compares it to prove the backup is restorable. A drill
//  answers "can I get files back"; this answers "is anything missing".
//
//    • Photos Backup  — runs the Photos engine's force pass in verify-only
//      mode: ignore the database, scan every destination path, and check every
//      library item's still, edited version, Live Photo motion, RAW companion
//      and metadata sidecar. Nothing is exported.
//    • Copy / Sync    — rclone `operations/check`, one-way (source files must
//      exist at the destination), with the sync's own filters.
//    • Move / BiSync  — not supported. A move deletes its source, so there is
//      nothing to compare; a two-way sync has no single "should be there" side.
//
//  Repair re-exports exactly the items a report lists (Photos: those assets via
//  the force pass; files: `operations/copyfile` per path), then re-checks them.
//

import Foundation
import Combine
import UserNotifications

// MARK: - Model

struct IntegrityIssue: Codable, Identifiable, Hashable {
    enum Kind: String, Codable {
        case missing
        case sizeMismatch
        case contentMismatch
        case unreadable
        case sidecarMissing

        var title: String {
            switch self {
            case .missing: return "Missing"
            case .sizeMismatch: return "Wrong size"
            case .contentMismatch: return "Different content"
            case .unreadable: return "Could not check"
            case .sidecarMissing: return "Metadata missing"
            }
        }
    }

    var id = UUID()
    var kind: Kind
    var path: String
    var detail: String
    /// Photos only: the library item this row belongs to, which is what repair needs.
    var localIdentifier: String?
    var repaired: Bool = false
}

/// Live progress of a check or repair, for the progress bar.
///
/// RULE: a percentage is only ever shown when the total is FINAL. rclone's own
/// "total checks" counter grows as items are discovered, so while it is still
/// listing, done == total at every instant and the bar sits at 100%. Until the
/// total is final (`totalIsFinal`), progress is indeterminate: it can say how
/// many items have been found so far, and how big the last run was, but never
/// a fraction and never a time left.
struct IntegrityProgress: Equatable, Sendable {
    enum Unit: Sendable { case items, bytes }
    var phase: String
    var done: Int64 = 0
    var total: Int64 = 0
    /// True only when `total` can no longer grow.
    var totalIsFinal = false
    var unit: Unit = .items
    /// "files", "photos and videos"… for the count lines.
    var noun: String = "items"
    /// Items discovered so far while the total is not final.
    var found: Int64?
    /// How many there were last time, shown while the total is not final.
    var estimate: Int64?
    /// An extra line under the count ("48,210 files found").
    var detail: String?
    var startedAt = Date()

    var fraction: Double? {
        guard totalIsFinal, total > 0 else { return nil }
        return min(1, max(0, Double(done) / Double(total)))
    }

    var countLine: String? {
        if totalIsFinal, total > 0 {
            switch unit {
            case .items:
                return "\(min(done, total).formatted()) of \(total.formatted()) \(noun)"
            case .bytes:
                let f = ByteCountFormatter()
                return "\(f.string(fromByteCount: min(done, total))) of \(f.string(fromByteCount: total))"
            }
        }
        if let found, found > 0 { return "Found \(found.formatted()) \(noun) so far…" }
        return nil
    }

    /// "About 120,000 files last time", only while the total is unknown.
    var estimateLine: String? {
        guard !totalIsFinal, let estimate, estimate > 0 else { return nil }
        return "About \(estimate.formatted()) \(noun) last time"
    }

    /// Time left: only once the total is final, and only with real elapsed time.
    var remaining: TimeInterval? {
        guard let fraction, fraction > 0.03, fraction < 1 else { return nil }
        let elapsed = Date().timeIntervalSince(startedAt)
        guard elapsed > 5 else { return nil }
        return elapsed / fraction * (1 - fraction)
    }

    /// Progress of the compare phase, from rclone's check stats.
    /// `knownTotal` is the source's item count from a finished counting phase. Without it the stats'
    /// own total is just "found so far", and the result is indeterminate.
    static func compare(checks: Int, totalChecks: Int, knownTotal: Int64?, noun: String, startedAt: Date) -> IntegrityProgress {
        var p = IntegrityProgress(phase: "Comparing files", noun: noun)
        p.startedAt = startedAt
        if let knownTotal, knownTotal > 0 {
            p.done = Int64(checks)
            p.total = max(knownTotal, 1)
            p.totalIsFinal = true
        } else {
            p.done = Int64(checks)
            p.total = Int64(totalChecks)
            p.totalIsFinal = false
            p.found = Int64(totalChecks)
        }
        return p
    }
}

/// How many items a target had the last time it was counted, so the next run can
/// say "about N" straight away instead of a blank wait.
enum IntegrityTotalsCache {
    private static func key(_ id: UUID) -> String { "integrity.lastItemCount.\(id.uuidString)" }
    static func get(_ id: UUID) -> Int64? {
        let v = UserDefaults.standard.object(forKey: key(id)) as? Int64
        return (v ?? 0) > 0 ? v : nil
    }
    static func set(_ id: UUID, _ count: Int64) {
        guard count > 0 else { return }
        UserDefaults.standard.set(count, forKey: key(id))
    }
}

typealias IntegrityProgressHandler = @Sendable (IntegrityProgress) -> Void

actor PhotosIntegrityCollector {
    private var issues: [IntegrityIssue] = []
    func add(_ new: [IntegrityIssue]) { issues.append(contentsOf: new) }
    func all() -> [IntegrityIssue] { issues }
}

struct IntegrityReport: Codable, Identifiable, Hashable {
    enum RepairState: String, Codable { case notStarted, running, finished }

    var id = UUID()
    var syncID: UUID
    var syncName: String
    var isPhotos: Bool
    var startedAt: Date
    var finishedAt: Date?
    /// Files the check looked at (rclone's own count); 0 when the engine doesn't say.
    var checked: Int = 0
    var issues: [IntegrityIssue] = []
    /// Rows beyond the stored cap. The count is real, the rows are dropped.
    var droppedIssues: Int = 0
    /// Set when the check itself could not run to the end.
    var failure: String?
    var wasScheduled = false
    var repairState: RepairState = .notStarted
    var repairedAt: Date?

    static let issueCap = 5000

    var openIssues: [IntegrityIssue] { issues.filter { !$0.repaired } }
    var isClean: Bool { failure == nil && openIssues.isEmpty && droppedIssues == 0 }
    var totalProblemCount: Int { openIssues.count + droppedIssues }
}

// MARK: - Service

@MainActor
final class SyncIntegrityService: ObservableObject {
    static let shared = SyncIntegrityService()

    @Published private(set) var reports: [IntegrityReport] = []
    /// syncID → what it is doing right now.
    @Published private(set) var activity: [UUID: String] = [:]
    /// syncID → live progress while a check or repair runs.
    @Published private(set) var progress: [UUID: IntegrityProgress] = [:]

    private var schedulerTimer: Timer?
    private var cancelHandlers: [UUID: () -> Void] = [:]
    private var cancelRequested: Set<UUID> = []
    private let storeURL: URL

    private static func defaultStoreURL() -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let dir = base.appendingPathComponent("EnterSpace", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("IntegrityReports.json")
    }

    private convenience init() { self.init(storeURL: Self.defaultStoreURL()) }

    /// Testability seam: a service with its own report file, so a test never reads or
    /// writes the real `IntegrityReports.json`.
    init(storeURL: URL) {
        self.storeURL = storeURL
        load()
    }

    #if DEBUG
    /// Testability seam: put the service into a given state without running an engine.
    func seedForTesting(reports: [IntegrityReport]? = nil,
                        activity: [UUID: String]? = nil,
                        progress: [UUID: IntegrityProgress]? = nil,
                        cancelling: Set<UUID>? = nil) {
        if let reports { self.reports = reports }
        if let activity { self.activity = activity }
        if let progress { self.progress = progress }
        if let cancelling { cancelRequested = cancelling }
    }
    #endif

    // MARK: Queries

    func reports(for syncID: UUID) -> [IntegrityReport] {
        reports.filter { $0.syncID == syncID }.sorted { $0.startedAt > $1.startedAt }
    }

    func latest(for syncID: UUID) -> IntegrityReport? { reports(for: syncID).first }

    func isBusy(_ syncID: UUID) -> Bool { activity[syncID] != nil }

    private func setPhase(_ syncID: UUID, _ phase: String, noun: String = "items") {
        activity[syncID] = phase
        progress[syncID] = IntegrityProgress(phase: phase, noun: noun)
    }

    private func handler(for syncID: UUID) -> IntegrityProgressHandler {
        { [weak self] p in
            Task { @MainActor in
                guard let self, self.activity[syncID] != nil else { return }
                var p = p
                // Keep the phase's own start time, so the time-left estimate spans the phase.
                if let old = self.progress[syncID], old.phase == p.phase { p.startedAt = old.startedAt }
                self.progress[syncID] = p
                self.activity[syncID] = p.phase
            }
        }
    }

    private func clearBusy(_ syncID: UUID) {
        activity[syncID] = nil
        progress[syncID] = nil
        cancelHandlers[syncID] = nil
        cancelRequested.remove(syncID)
    }

    /// Stop a running check or repair. A cancelled check files no report: a
    /// half-finished comparison would list everything it hadn't reached yet as missing.
    func cancel(_ syncID: UUID) {
        guard activity[syncID] != nil else { return }
        cancelRequested.insert(syncID)
        activity[syncID] = "Cancelling…"
        cancelHandlers[syncID]?()
        Task { @MainActor in PhotosBackupManager.shared.cancelExport() }
    }

    func isCancelling(_ syncID: UUID) -> Bool { cancelRequested.contains(syncID) }

    nonisolated static func supports(_ sync: ScheduledSync) -> Bool {
        switch sync.syncType {
        case .photosBackup, .copy, .sync: return true
        case .move, .bisync: return false
        }
    }

    // MARK: Verify

    @discardableResult
    func verify(_ sync: ScheduledSync, scheduled: Bool = false, autoRepair: Bool = false) async -> IntegrityReport? {
        guard Self.supports(sync), !isBusy(sync.id) else { return nil }
        if ScheduledSyncManager.shared.isRunning(syncID: sync.id) { return nil }

        setPhase(sync.id, sync.syncType == .photosBackup ? "Reading the destination" : "Comparing with the source",
                 noun: sync.syncType == .photosBackup ? "photos and videos" : "files")
        let onProgress = handler(for: sync.id)

        var report = IntegrityReport(
            syncID: sync.id, syncName: sync.name,
            isPhotos: sync.syncType == .photosBackup, startedAt: Date()
        )
        report.wasScheduled = scheduled

        let isPhotos = sync.syncType == .photosBackup
        let engine = Task<Found, Error> {
            isPhotos ? try await Self.verifyPhotos(sync, progress: onProgress)
                     : try await Self.verifyFiles(sync, progress: onProgress)
        }
        cancelHandlers[sync.id] = { engine.cancel() }
        do {
            let found = try await withTaskCancellationHandler {
                try await engine.value
            } onCancel: {
                engine.cancel()
            }
            report.issues = found.issues
            report.checked = found.checked
        } catch {
            report.failure = error.localizedDescription
        }
        if cancelRequested.contains(sync.id) {
            clearBusy(sync.id)
            return nil
        }

        if report.issues.count > IntegrityReport.issueCap {
            report.droppedIssues = report.issues.count - IntegrityReport.issueCap
            report.issues = Array(report.issues.prefix(IntegrityReport.issueCap))
        }
        report.finishedAt = Date()
        ScheduledSyncManager.shared.updateMaintenance(syncID: sync.id) { $0.lastIntegrityCheckAt = Date() }
        store(report)
        // Not a `defer`: repair refuses a sync that is still marked busy, so the
        // check has to let go of it before handing over.
        clearBusy(sync.id)

        if autoRepair, report.failure == nil, !report.openIssues.isEmpty {
            await repair(reportID: report.id)
            report = reports.first { $0.id == report.id } ?? report
        }
        if scheduled { notify(report) }
        return report
    }

    // MARK: Repair

    func repair(reportID: UUID) async {
        guard let idx = reports.firstIndex(where: { $0.id == reportID }) else { return }
        let report = reports[idx]
        guard !isBusy(report.syncID), report.repairState != .running else { return }
        guard let sync = ScheduledSyncManager.shared.scheduledSyncs.first(where: { $0.id == report.syncID }) else { return }
        if ScheduledSyncManager.shared.isRunning(syncID: sync.id) { return }

        setPhase(sync.id, "Preparing the repair", noun: report.isPhotos ? "photos and videos" : "files")
        print("🧰 Integrity: repair of \(report.openIssues.count) findings started for \(sync.name)")
        defer { clearBusy(sync.id); print("🧰 Integrity: repair of \(sync.name) ended") }
        let onProgress = handler(for: sync.id)
        reports[idx].repairState = .running
        persist()

        let open = report.openIssues
        var fixedIDs = Set<UUID>()
        let isPhotos = report.isPhotos
        let work = Task<Set<UUID>, Error> {
            if isPhotos {
                let ids = Set(open.compactMap(\.localIdentifier))
                guard !ids.isEmpty else { return [] }
                try await Self.repairPhotos(sync, identifiers: ids, issues: open, progress: onProgress)
                // Don't take the export's word for it: look again at just those items.
                print("🧰 Integrity: repair uploads done; re-checking \(ids.count) items")
                onProgress(IntegrityProgress(phase: "Re-checking the repaired items", noun: "photos and videos"))
                let after = try await Self.verifyPhotos(sync, onlyIdentifiers: ids, progress: onProgress)
                let stillBroken = Set(after.issues.map { "\($0.localIdentifier ?? "")|\($0.path)" })
                return Set(open.filter { !stillBroken.contains("\($0.localIdentifier ?? "")|\($0.path)") }.map(\.id))
            }
            return try await Self.repairFiles(sync, issues: open, progress: onProgress)
        }
        cancelHandlers[sync.id] = { work.cancel() }
        do {
            fixedIDs = try await withTaskCancellationHandler { try await work.value } onCancel: { work.cancel() }
        } catch {
            if !cancelRequested.contains(sync.id), let i = reports.firstIndex(where: { $0.id == reportID }) {
                reports[i].failure = "Repair stopped: \(error.localizedDescription)"
            }
        }
        if cancelRequested.contains(sync.id) {
            // Stopped on purpose: nothing is claimed as repaired, and it can be run again.
            if let i = reports.firstIndex(where: { $0.id == reportID }) { reports[i].repairState = .notStarted }
            persist()
            return
        }

        if let i = reports.firstIndex(where: { $0.id == reportID }) {
            for j in reports[i].issues.indices where fixedIDs.contains(reports[i].issues[j].id) {
                reports[i].issues[j].repaired = true
            }
            reports[i].repairState = .finished
            reports[i].repairedAt = Date()
        }
        persist()
    }

    func delete(_ reportID: UUID) {
        reports.removeAll { $0.id == reportID }
        persist()
    }

    // MARK: Scheduler

    /// Starts the due-check loop. Cheap: one timer, and `runDue` does nothing
    /// unless a sync has a maintenance interval that has elapsed.
    func startScheduler() {
        guard schedulerTimer == nil else { return }
        let t = Timer(timeInterval: 15 * 60, repeats: true) { [weak self] _ in
            Task { @MainActor in await self?.runDue() }
        }
        RunLoop.main.add(t, forMode: .common)
        schedulerTimer = t
        Task { await runDue() }
    }

    /// Also called when the app comes to the foreground and from background tasks.
    func runDue() async {
        guard FreeAccess.automationAllowed else { return }
        let manager = ScheduledSyncManager.shared
        guard manager.hasAttemptedInitialLoad else { return }
        for sync in manager.scheduledSyncs where sync.isEnabled && sync.maintenance.isActive {
            if manager.isRunning(syncID: sync.id) || isBusy(sync.id) { continue }

            if sync.syncType == .photosBackup, sync.maintenance.fullBackupDue() {
                manager.updateMaintenance(syncID: sync.id) { $0.lastFullBackupAt = Date() }
                manager.runPhotosBackupWithForce(sync)
                continue // one heavy job per sync per tick
            }
            if sync.maintenance.integrityCheckDue(), Self.supports(sync) {
                await verify(sync, scheduled: true, autoRepair: sync.maintenance.autoRepair)
            }
        }
    }

    // MARK: Notification

    /// Testability seam: receives (title, body) instead of the notification center.
    nonisolated(unsafe) static var notificationSinkForTesting: ((String, String) -> Void)?

    private func notify(_ report: IntegrityReport) {
        let content = UNMutableNotificationContent()
        if let failure = report.failure {
            content.title = "\(report.syncName): check could not finish"
            content.body = failure
        } else if report.repairState == .finished {
            // Checked BEFORE the clean test: a repair that fixed everything leaves a clean
            // report, and "it was broken and is fixed now" is exactly what the user should hear.
            content.title = "\(report.syncName): repaired"
            let left = report.totalProblemCount
            content.body = left == 0
                ? "Everything that was missing is back."
                : (left == 1 ? "1 item still needs attention." : "\(left) items still need attention.")
        } else if report.isClean {
            return // a clean scheduled check is good news, not an interruption
        } else {
            content.title = "\(report.syncName): \(report.totalProblemCount) item\(report.totalProblemCount == 1 ? "" : "s") missing or wrong"
            content.body = "Open the integrity report to review or repair."
        }
        if let sink = Self.notificationSinkForTesting {
            sink(content.title, content.body)
            return
        }
        content.sound = .default
        UNUserNotificationCenter.current().add(
            UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
        ) { _ in }
    }

    // MARK: Persistence

    private func store(_ report: IntegrityReport) {
        reports.append(report)
        // Keep the last 10 per sync, 100 overall.
        let grouped = Dictionary(grouping: reports, by: \.syncID)
        reports = grouped.values.flatMap { $0.sorted { $0.startedAt > $1.startedAt }.prefix(10) }
            .sorted { $0.startedAt > $1.startedAt }
        reports = Array(reports.prefix(100))
        persist()
    }

    private func persist() {
        if let data = try? JSONEncoder().encode(reports) {
            try? data.write(to: storeURL, options: .atomic)
        }
    }

    private func load() {
        guard let data = try? Data(contentsOf: storeURL),
              var decoded = try? JSONDecoder().decode([IntegrityReport].self, from: data) else { return }
        // A report left mid-repair by a quit is not still repairing.
        for i in decoded.indices where decoded[i].repairState == .running {
            decoded[i].repairState = .finished
        }
        reports = decoded
    }
}

// MARK: - Engines

extension SyncIntegrityService {

    struct Found { var issues: [IntegrityIssue]; var checked: Int }

    // MARK: Photos

    /// A value written from the engine's callbacks and read from others.
    private final class CountBox: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: Int64 = 0
        var value: Int64 { lock.lock(); defer { lock.unlock() }; return stored }
        func set(_ v: Int64) { lock.lock(); stored = v; lock.unlock() }
    }

    nonisolated static func verifyPhotos(
        _ sync: ScheduledSync, onlyIdentifiers: Set<String>? = nil,
        progress: IntegrityProgressHandler? = nil
    ) async throws -> Found {
        let (destURL, release) = try resolveLocalPhotosDestination(sync)
        defer { release() }
        let collector = PhotosIntegrityCollector()
        let manager = await PhotosBackupManager.shared
        let noun = "photos and videos"
        let began = Date()
        let lastTime = onlyIdentifiers == nil ? IntegrityTotalsCache.get(sync.id) : nil
        // The library's item count is only known once the engine has fetched it,
        // which happens AFTER the destination scan. Never guess it earlier: a guess
        // that tracks the running count reads as 100% forever.
        let libraryCount = CountBox()

        let result = try await manager.executePhotosBackup(
            sync: sync,
            destinationURL: destURL,
            destinationRemote: sync.destinationRemote,
            destinationPath: sync.destinationPath,
            forceBackup: true,
            onlyLocalIdentifiers: onlyIdentifiers,
            verifyOnly: true,
            integrityCollector: collector,
            scanProgress: { found, step, steps in
                // Reading the destination: years are known up front, so this is a
                // real fraction when the destination has them.
                var p = IntegrityProgress(phase: "Reading the destination", noun: steps > 0 ? "years" : "files")
                p.startedAt = began
                if steps > 0 {
                    p.done = Int64(step); p.total = Int64(steps); p.totalIsFinal = true
                    p.detail = "\(found.formatted()) files found so far"
                } else {
                    p.found = Int64(found)
                    p.estimate = lastTime
                }
                progress?(p)
            },
            assetCountHandler: { count in
                libraryCount.set(Int64(count))
                var p = IntegrityProgress(phase: "Checking every item", done: 0, total: Int64(count),
                                          totalIsFinal: true, noun: noun)
                p.startedAt = Date()
                progress?(p)
            },
            logWriter: nil
        ) { result in
            guard result.checked > 0, libraryCount.value > 0 else { return }
            var p = IntegrityProgress(phase: "Checking every item", done: Int64(result.checked),
                                      total: libraryCount.value, totalIsFinal: true, noun: noun)
            p.startedAt = began
            progress?(p)
        }
        if let message = result.errorMessage, result.checked == 0 {
            throw NSError(domain: "SyncIntegrity", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
        }
        if onlyIdentifiers == nil { IntegrityTotalsCache.set(sync.id, libraryCount.value) }
        return Found(issues: await collector.all(), checked: result.checked)
    }

    /// What a repair needs from the check's rows, as normalized destination keys.
    nonisolated static func repairPlan(for issues: [IntegrityIssue]) -> PhotosRepairPlan {
        var plan = PhotosRepairPlan()
        for issue in issues {
            let key = DestinationKey.normalize(issue.path)
            switch issue.kind {
            case .missing: plan.missing.insert(key)
            case .sizeMismatch, .contentMismatch: plan.wrongSize.insert(key)
            case .sidecarMissing: plan.missing.insert(DestinationSidecarKey.key(forLowercasedPath: key))
            case .unreadable: break
            }
        }
        return plan
    }

    /// Re-sends the assets named by `identifiers`. With `issues` (the check's rows) it
    /// skips reading the destination and re-sends exactly what the check found; a
    /// finding can only cause an upload of the Photos original to its own path, never
    /// a delete, and nothing else is touched.
    nonisolated static func repairPhotos(
        _ sync: ScheduledSync, identifiers: Set<String>, issues: [IntegrityIssue]? = nil,
        progress: IntegrityProgressHandler? = nil
    ) async throws {
        let (destURL, release) = try resolveLocalPhotosDestination(sync)
        defer { release() }
        let manager = await PhotosBackupManager.shared
        let began = Date()
        _ = try await manager.executePhotosBackup(
            sync: sync,
            destinationURL: destURL,
            destinationRemote: sync.destinationRemote,
            destinationPath: sync.destinationPath,
            forceBackup: true,
            onlyLocalIdentifiers: identifiers,
            repairPlan: issues.map { repairPlan(for: $0) },
            scanProgress: { found, step, steps in
                var p = IntegrityProgress(phase: "Reading the destination", noun: "folders")
                p.startedAt = began
                if steps > 0 { p.done = Int64(step); p.total = Int64(steps); p.totalIsFinal = true }
                p.detail = "\(found.formatted()) files found so far"
                progress?(p)
            },
            phaseHandler: { name in
                var p = IntegrityProgress(phase: name, noun: "photos and videos")
                p.startedAt = began
                p.detail = "Preparing \(identifiers.count.formatted()) items"
                progress?(p)
            },
            logWriter: nil
        ) { result in
            // Counted in items, against the number we asked it to repair: that total
            // is final. (The engine's byte total grows as it queues work.)
            let total = Int64(identifiers.count)
            guard total > 0 else { return }
            var p = IntegrityProgress(phase: "Re-sending missing items", done: min(Int64(result.exported), total),
                                      total: total, totalIsFinal: true, noun: "photos and videos")
            p.startedAt = began
            if let current = result.logEntries.last(where: { $0.isInProgress || $0.operation == "uploading" || $0.operation == "exporting" }) {
                p.detail = "Sending \(current.fileName)"
            }
            if result.bytesTransferred > 0 {
                let sent = ByteCountFormatter.string(fromByteCount: result.bytesTransferred, countStyle: .file)
                let elapsed = max(1, Date().timeIntervalSince(began))
                let speed = ByteCountFormatter.string(fromByteCount: Int64(Double(result.bytesTransferred) / elapsed), countStyle: .file)
                p.detail = [p.detail, "\(sent) sent (\(speed)/s)"].compactMap { $0 }.joined(separator: " · ")
            }
            progress?(p)
        }
    }

    private nonisolated static func resolveLocalPhotosDestination(_ sync: ScheduledSync) throws -> (URL?, () -> Void) {
        guard sync.destinationRemote == nil else { return (nil, {}) }
        guard let bookmark = sync.destinationBookmarkData else {
            return (URL(fileURLWithPath: sync.destinationPath), {})
        }
        var stale = false
        let url = try URL(resolvingBookmarkData: bookmark, bookmarkDataIsStale: &stale)
        let started = url.startAccessingSecurityScopedResource()
        return (url, { if started { url.stopAccessingSecurityScopedResource() } })
    }

    // MARK: Files (Copy / Sync)

    private struct Endpoints {
        var src: String
        var dst: String
        var release: () -> Void
    }

    private nonisolated static func localFs(
        remote: String?, path: String, bookmark: Data?, linksMode: ScheduledSync.LinksMode, side: String
    ) throws -> (String, () -> Void) {
        if let remote { return ("\(remote):\(path)", {}) }
        var release: () -> Void = {}
        if let bookmark {
            var stale = false
            #if os(macOS)
            let external = path.hasPrefix("/Volumes/")
            let options: URL.BookmarkResolutionOptions = external ? [] : .withSecurityScope
            #else
            let options = URL.BookmarkResolutionOptions(rawValue: 1 << 10)
            #endif
            let url = try URL(resolvingBookmarkData: bookmark, options: options, bookmarkDataIsStale: &stale)
            let started = url.startAccessingSecurityScopedResource()
            release = { if started { url.stopAccessingSecurityScopedResource() } }
            #if os(macOS)
            if !started {
                throw NSError(domain: "SyncIntegrity", code: 2, userInfo: [NSLocalizedDescriptionKey:
                    "Could not open the \(side) folder \(path). Edit the sync and choose it again."])
            }
            #endif
        }
        return (ScheduledSync.localFsString(path: path, linksMode: linksMode), release)
    }

    private nonisolated static func endpoints(for sync: ScheduledSync) throws -> Endpoints {
        let srcPath = sync.effectiveSingleFile ? ScheduledSync.splitParent(sync.sourcePath).directory : sync.sourcePath
        let (src, relSrc) = try localFs(remote: sync.sourceRemote, path: srcPath,
                                        bookmark: sync.sourceBookmarkData, linksMode: sync.linksMode, side: "source")
        let (dst, relDst) = try localFs(remote: sync.destinationRemote, path: sync.destinationPath,
                                        bookmark: sync.destinationBookmarkData, linksMode: sync.linksMode, side: "destination")
        return Endpoints(src: src, dst: dst, release: { relSrc(); relDst() })
    }

    nonisolated static func verifyFiles(_ sync: ScheduledSync, progress: IntegrityProgressHandler? = nil) async throws -> Found {
        let ep = try endpoints(for: sync)
        defer { ep.release() }

        var filter: [String: Any]?
        if let f = sync.getRcloneFilterDict(), !f.isEmpty { filter = f }

        // PHASE 1: count the source. rclone's check only learns its own total as
        // it discovers files, so it cannot give a real percentage; a separate
        // count can. It is the same listing the check will do, so it costs one
        // extra pass, and the answer is cached for next time.
        let counting = Date()
        var counted = IntegrityProgress(phase: "Counting files", noun: "files")
        counted.startedAt = counting
        counted.estimate = IntegrityTotalsCache.get(sync.id)
        progress?(counted)
        var knownTotal: Int64?
        do {
            var sizeBody: [String: Any] = ["fs": ep.src, "remote": ""]
            if let filter { sizeBody["_filter"] = filter }
            let size = try await runJob(endpoint: "operations/size", body: sizeBody,
                                        group: "integrity-count-\(sync.id.uuidString)")
            if let n = (size.output["count"] as? NSNumber)?.int64Value, n >= 0 {
                knownTotal = n
                IntegrityTotalsCache.set(sync.id, n)
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            // Counting failing must not fail the check: it just stays indeterminate.
            knownTotal = nil
        }

        // PHASE 2: compare, against the now-final total.
        var body: [String: Any] = [
            "srcFs": ep.src,
            "dstFs": ep.dst,
            "oneWay": true,        // source files must exist at the destination
            "missingOnDst": true,
            "differ": true,
            "error": true,
            "missingOnSrc": false,
            "match": false,
            "combined": false,
        ]
        if let filter { body["_filter"] = filter }
        if sync.useSizeOnly { body["_config"] = ["SizeOnly": true] }

        let began = Date()
        let finalTotal = knownTotal   // a `let` copy: the closure below runs concurrently
        let job = try await runJob(endpoint: "operations/check", body: body, group: "integrity-\(sync.id.uuidString)") { checks, totalChecks in
            progress?(IntegrityProgress.compare(checks: checks, totalChecks: totalChecks,
                                                knownTotal: finalTotal, noun: "files", startedAt: began))
        }
        let output = job.output

        func list(_ key: String) -> [String] { (output[key] as? [String]) ?? [] }
        var issues: [IntegrityIssue] = []
        for p in list("missingOnDst") {
            issues.append(IntegrityIssue(kind: .missing, path: p, detail: "Not at the destination"))
        }
        for p in list("differ") {
            issues.append(IntegrityIssue(kind: .contentMismatch, path: p, detail: "Destination copy does not match the source"))
        }
        for p in list("error") {
            issues.append(IntegrityIssue(kind: .unreadable, path: p, detail: "Could not be read to compare"))
        }
        return Found(issues: issues, checked: knownTotal.map(Int.init) ?? job.checks)
    }

    /// Returns the ids of the rows it fixed.
    nonisolated static func repairFiles(
        _ sync: ScheduledSync, issues: [IntegrityIssue], progress: IntegrityProgressHandler? = nil
    ) async throws -> Set<UUID> {
        let ep = try endpoints(for: sync)
        defer { ep.release() }
        let fixable = issues.filter { $0.kind == .missing || $0.kind == .contentMismatch || $0.kind == .sizeMismatch }
        var fixed = Set<UUID>()
        let began = Date()
        func report(_ done: Int) {
            var p = IntegrityProgress(phase: "Re-sending missing files", done: Int64(done),
                                      total: Int64(fixable.count), totalIsFinal: true, noun: "files")
            p.startedAt = began
            progress?(p)
        }
        report(0)
        // A handful at a time: enough to be quick, few enough to stay a good citizen.
        let width = 4
        var index = 0
        while index < fixable.count {
            try Task.checkCancellation()
            let slice = fixable[index..<min(index + width, fixable.count)]
            index += width
            await withTaskGroup(of: UUID?.self) { group in
                for issue in slice {
                    group.addTask {
                        let body: [String: Any] = [
                            "srcFs": ep.src, "srcRemote": issue.path,
                            "dstFs": ep.dst, "dstRemote": issue.path,
                        ]
                        do {
                            _ = try await rcPost("operations/copyfile", body: body, timeout: 3600)
                            return issue.id
                        } catch {
                            return nil
                        }
                    }
                }
                for await id in group { if let id { fixed.insert(id) } }
            }
            report(min(index, fixable.count))
        }
        return fixed
    }

    // MARK: RC plumbing

    /// How long a check or repair job waits between polls of rclone. A var so a test does not
    /// pay 1.5 s per job.
    nonisolated(unsafe) static var pollNanos: UInt64 = 1_500_000_000

    private struct JobResult { var output: [String: Any]; var checks: Int }

    private nonisolated static func rcPost(_ endpoint: String, body: [String: Any], timeout: TimeInterval = 60) async throws -> [String: Any] {
        let url = await Rclone.getInstance().getRcUrl().appendingPathComponent(endpoint)
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = timeout
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let password = Rclone.getInstance().sharedPassword
        if !password.isEmpty, let data = "\(defaultUser):\(password)".data(using: .utf8) {
            req.setValue("Basic \(data.base64EncodedString())", forHTTPHeaderField: "Authorization")
        }
        req.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (data, response) = try await CertificateTrustHelper.sharedTrustingSession.data(for: req)
        let json = (try? JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
        if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            let message = (json["error"] as? String) ?? String(data: data, encoding: .utf8) ?? "HTTP \(http.statusCode)"
            throw NSError(domain: "SyncIntegrity", code: http.statusCode, userInfo: [NSLocalizedDescriptionKey: message])
        }
        return json
    }

    /// Run an RC call as an async job and wait for it. Cancelling the task stops the job.
    private nonisolated static func runJob(
        endpoint: String, body: [String: Any], group: String,
        onStats: (@Sendable (_ checks: Int, _ totalChecks: Int) -> Void)? = nil
    ) async throws -> JobResult {
        _ = await Rclone.getInstance().ensureServerRunning()
        var body = body
        body["_async"] = true
        body["_group"] = group
        let started = try await rcPost(endpoint, body: body)
        guard let jobID = started["jobid"] as? Int else {
            throw NSError(domain: "SyncIntegrity", code: 3, userInfo: [NSLocalizedDescriptionKey: "rclone did not start the check."])
        }

        let began = Date()
        while true {
            if Task.isCancelled {
                _ = try? await rcPost("job/stop", body: ["jobid": jobID])
                throw CancellationError()
            }
            if Date().timeIntervalSince(began) > 12 * 3600 {
                _ = try? await rcPost("job/stop", body: ["jobid": jobID])
                throw NSError(domain: "SyncIntegrity", code: 4, userInfo: [NSLocalizedDescriptionKey: "The check ran for 12 hours and was stopped."])
            }
            try await Task.sleep(nanoseconds: pollNanos)
            let status = try await rcPost("job/status", body: ["jobid": jobID])
            if let onStats, let stats = try? await rcPost("core/stats", body: ["group": group]) {
                onStats((stats["checks"] as? Int) ?? 0, (stats["totalChecks"] as? Int) ?? 0)
            }
            guard (status["finished"] as? Bool) == true else { continue }
            if let error = status["error"] as? String, !error.isEmpty,
               (status["output"] as? [String: Any]) == nil {
                throw NSError(domain: "SyncIntegrity", code: 5, userInfo: [NSLocalizedDescriptionKey: error])
            }
            let output = (status["output"] as? [String: Any]) ?? [:]
            var checks = 0
            if let stats = try? await rcPost("core/stats", body: ["group": group]) {
                checks = (stats["checks"] as? Int) ?? 0
            }
            return JobResult(output: output, checks: checks)
        }
    }
}
