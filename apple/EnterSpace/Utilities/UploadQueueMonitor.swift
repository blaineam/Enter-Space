//
//  UploadQueueMonitor.swift
//  Enter Space
//
//  What is still waiting to upload from the Enter Space volume.
//
//  A write to the volume lands in a local cache and uploads in the background. The bridge
//  (rclone-fork `librclone/vfsbridge`) now makes closing a file wait for its upload, so a
//  finished copy is on the remote; this is the part the person can SEE: how many files are
//  still going, how much is left, how fast, and, when a file keeps failing, a way to save
//  copies of it somewhere safe so nothing is ever stranded.
//
//  Reads the bridge in-process through the gomobile exports; nothing here is in the FSKit
//  extension.
//

#if os(macOS)
import AppKit
import Foundation
import Network
import Rclone
@preconcurrency import UserNotifications

// MARK: - Models (mirror the bridge's JSON)

nonisolated struct UploadQueueItem: Codable, Equatable, Identifiable, Sendable {
    let remote: String
    let path: String
    let size: Int64
    let uploading: Bool
    let tries: Int
    /// Seconds until the next attempt; negative means due now.
    let retryIn: Double
    /// True once the bridge has given up reporting success for this file's close: it has
    /// failed three times and keeps retrying in the background.
    let failing: Bool

    var id: String { remote + "/" + path }
    var fileName: String { (path as NSString).lastPathComponent }
}

nonisolated struct RemoteUploads: Codable, Equatable, Sendable {
    let remote: String
    let queuedFiles: Int
    let uploadingFiles: Int
    let queuedBytes: Int64
    let failingFiles: Int
    let items: [UploadQueueItem]
}

nonisolated struct UploadQueueStatus: Codable, Equatable, Sendable {
    let remotes: [RemoteUploads]
    let queuedFiles: Int
    let queuedBytes: Int64
    let failingFiles: Int

    static let empty = UploadQueueStatus(remotes: [], queuedFiles: 0, queuedBytes: 0, failingFiles: 0)

    var items: [UploadQueueItem] { remotes.flatMap(\.items) }
    var failingItems: [UploadQueueItem] { items.filter(\.failing) }
    var uploadingItems: [UploadQueueItem] { items.filter(\.uploading) }
    var isEmpty: Bool { queuedFiles == 0 }
}

nonisolated struct RescuedUpload: Codable, Equatable, Sendable {
    let remote: String
    let path: String
    let dest: String?
    let size: Int64
    let error: String?
}

nonisolated struct UploadRescueResult: Codable, Equatable, Sendable {
    let dest: String
    let rescued: [RescuedUpload]
    let skipped: [RescuedUpload]
}

/// One in-flight transfer from rclone's own accounting: the only source of bytes sent so far.
nonisolated struct UploadTransfer: Equatable, Sendable {
    let name: String
    let size: Int64
    let bytes: Int64
    let speed: Double
}

// MARK: - Source

nonisolated protocol UploadQueueSource: Sendable {
    func status() -> UploadQueueStatus?
    func transfers() -> [UploadTransfer]
    func rescue(into destination: URL, onlyFailing: Bool) -> UploadRescueResult?
}

/// The real source: the in-process bridge.
nonisolated struct BridgeUploadQueueSource: UploadQueueSource {
    func status() -> UploadQueueStatus? {
        let json = RcloneVFSBridgeUploadStatus()
        return try? JSONDecoder().decode(UploadQueueStatus.self, from: Data(json.utf8))
    }

    func transfers() -> [UploadTransfer] {
        guard let result = RcloneRPC("core/stats", "{}"), result.status == 200,
              let object = try? JSONSerialization.jsonObject(with: Data(result.output.utf8)) as? [String: Any],
              let list = object["transferring"] as? [[String: Any]] else { return [] }
        return list.compactMap { entry in
            guard let name = entry["name"] as? String else { return nil }
            return UploadTransfer(
                name: name,
                size: (entry["size"] as? NSNumber)?.int64Value ?? 0,
                bytes: (entry["bytes"] as? NSNumber)?.int64Value ?? 0,
                speed: (entry["speed"] as? NSNumber)?.doubleValue ?? 0)
        }
    }

    func rescue(into destination: URL, onlyFailing: Bool) -> UploadRescueResult? {
        let json = RcloneRescueVFSBridgePendingUploads(destination.path, onlyFailing)
        guard !json.hasPrefix("error:") else { return nil }
        return try? JSONDecoder().decode(UploadRescueResult.self, from: Data(json.utf8))
    }
}

#if DEBUG
/// A fixed queue for UI tests.
nonisolated struct DemoUploadQueueSource: UploadQueueSource {
    enum Scenario { case uploading, failing }
    let scenario: Scenario

    func status() -> UploadQueueStatus? {
        var items = [
            UploadQueueItem(remote: "Media Library", path: "Videos/holiday.mov", size: 400_000_000,
                            uploading: true, tries: 1, retryIn: 0, failing: false),
            UploadQueueItem(remote: "Media Library", path: "Videos/birthday.mov", size: 100_000_000,
                            uploading: false, tries: 0, retryIn: 0, failing: false),
        ]
        if scenario == .failing {
            items.append(UploadQueueItem(remote: "Media Library", path: "Docs/report.pdf", size: 2_000_000,
                                         uploading: false, tries: 3, retryIn: 20, failing: true))
        }
        return UploadQueueStatus(
            remotes: [RemoteUploads(remote: "Media Library", queuedFiles: items.count,
                                    uploadingFiles: 1, queuedBytes: items.reduce(0) { $0 + $1.size },
                                    failingFiles: items.filter(\.failing).count, items: items)],
            queuedFiles: items.count, queuedBytes: items.reduce(0) { $0 + $1.size },
            failingFiles: items.filter(\.failing).count)
    }

    func transfers() -> [UploadTransfer] {
        [UploadTransfer(name: "Videos/holiday.mov", size: 400_000_000, bytes: 120_000_000, speed: 4_000_000)]
    }

    func rescue(into destination: URL, onlyFailing: Bool) -> UploadRescueResult? {
        UploadRescueResult(
            dest: destination.path,
            rescued: [RescuedUpload(remote: "Media Library", path: "Docs/report.pdf",
                                    dest: destination.appendingPathComponent("Media Library/Docs/report.pdf").path,
                                    size: 2_000_000, error: nil)],
            skipped: [])
    }
}
#endif

// MARK: - Network stability

/// Whether the Mac has been online long enough that a failing upload is the remote's problem
/// and not a passing outage.
@MainActor
protocol NetworkStabilityProviding: AnyObject {
    /// When the network last came (back) online, or nil while it is down.
    var onlineSince: Date? { get }
}

@MainActor
final class NetworkPathStability: NetworkStabilityProviding {
    private let monitor = NWPathMonitor()
    private(set) var onlineSince: Date?

    init() {
        monitor.pathUpdateHandler = { [weak self] path in
            let online = path.status == .satisfied
            Task { @MainActor in
                guard let self else { return }
                if online { if self.onlineSince == nil { self.onlineSince = Date() } } else { self.onlineSince = nil }
            }
        }
        monitor.start(queue: DispatchQueue(label: "uploadqueue.network"))
    }

    deinit { monitor.cancel() }
}

// MARK: - Decisions (pure, tested)

nonisolated enum UploadQueuePhase: Equatable, Sendable {
    case idle
    case uploading
    /// Something has failed repeatedly. Takes priority over uploading.
    case failing
}

nonisolated enum UploadQueueRules {
    /// How long the network must have been up, with a file still failing, before the person
    /// is told. Shorter than this is an outage passing, not a problem.
    static let stableNetworkFor: TimeInterval = 120
    /// A failure already announced is not announced again for the same files before this.
    static let renotifyAfter: TimeInterval = 6 * 3600

    static func phase(of status: UploadQueueStatus) -> UploadQueuePhase {
        if status.failingFiles > 0 { return .failing }
        return status.queuedFiles > 0 ? .uploading : .idle
    }

    /// Polling cadence: fast while there is anything to watch or someone is looking.
    static func pollInterval(status: UploadQueueStatus, watching: Bool) -> TimeInterval {
        if watching || !status.isEmpty { return 1 }
        return 5
    }

    /// Whether to raise the failure notification now.
    ///
    /// Files that keep failing while the network has been stable for a while: the remote is
    /// refusing them (storage full, auth expired, blocked name), and the person should
    /// know, with a way to keep copies. Announces new failing files; the same files again
    /// only after `renotifyAfter`.
    static func shouldNotifyFailure(
        failing: [UploadQueueItem], alreadyAnnounced: Set<String>, lastAnnounced: Date?,
        onlineSince: Date?, now: Date
    ) -> Bool {
        guard !failing.isEmpty, let onlineSince, now.timeIntervalSince(onlineSince) >= stableNetworkFor else { return false }
        let keys = Set(failing.map(\.id))
        if !keys.isSubset(of: alreadyAnnounced) { return true }
        if let lastAnnounced { return now.timeIntervalSince(lastAnnounced) >= renotifyAfter }
        return true
    }

    /// Uploads that ran at least this long get a "finished" notice. A copy that finished
    /// inside a close's wait needs none: Finder already said so, truthfully.
    static let finishedNoticeAfter: TimeInterval = 20

    static func shouldAnnounceFinish(activeFor: TimeInterval, files: Int) -> Bool {
        files > 0 && activeFor >= finishedNoticeAfter
    }

    /// "Uploading 3 files · 840 MB left · 4.1 MB/s"
    static func summary(_ status: UploadQueueStatus, bytesPerSecond: Double) -> String {
        let files = status.queuedFiles
        let noun = files == 1 ? "file" : "files"
        let size = ByteCountFormatter.string(fromByteCount: status.queuedBytes, countStyle: .file)
        switch phase(of: status) {
        case .idle:
            return "Everything is uploaded"
        case .failing:
            let failing = status.failingFiles
            return "\(failing) \(failing == 1 ? "file" : "files") couldn't upload · \(files) \(noun) waiting"
        case .uploading:
            var line = "Uploading \(files) \(noun) · \(size) left"
            if bytesPerSecond >= 1024 {
                line += " · " + ByteCountFormatter.string(fromByteCount: Int64(bytesPerSecond), countStyle: .file) + "/s"
            }
            return line
        }
    }

    /// What quitting does to files still waiting to upload.
    enum QuitAdvice: Equatable {
        case quit
        /// Ask: `files` files and `bytes` bytes are still going.
        case ask(files: Int, bytes: Int64)
    }

    static func quitAdvice(_ status: UploadQueueStatus) -> QuitAdvice {
        status.isEmpty ? .quit : .ask(files: status.queuedFiles, bytes: status.queuedBytes)
    }

    /// Where recovered copies go by default: inside the app's own container, so no
    /// permission prompt can stand between a person and their files.
    static func defaultRecoveryFolder(now: Date = Date(), base: URL? = nil) -> URL {
        let root = base ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let stamp = ISO8601DateFormatter().string(from: now).replacingOccurrences(of: ":", with: "-")
        return root.appendingPathComponent("Enter Space/Upload Recovery/\(stamp)", isDirectory: true)
    }
}

// MARK: - Monitor

@MainActor
final class UploadQueueMonitor: ObservableObject {
    static let shared = UploadQueueMonitor(source: defaultSource(), network: NetworkPathStability())

    /// The bridge, except in UI-test mode, which feeds a fixed queue so the row can be tested
    /// without a mounted volume (`-UITestUploadsUploading`, `-UITestUploadsFailing`).
    private static func defaultSource() -> UploadQueueSource {
        #if DEBUG
        if ESUITestMode.flag("-UITestUploadsUploading") { return DemoUploadQueueSource(scenario: .uploading) }
        if ESUITestMode.flag("-UITestUploadsFailing") { return DemoUploadQueueSource(scenario: .failing) }
        #endif
        return BridgeUploadQueueSource()
    }

    @Published private(set) var status: UploadQueueStatus = .empty
    @Published private(set) var bytesPerSecond: Double = 0
    /// Set by the popover while it is on screen, so it refreshes every second.
    var isBeingWatched = false

    /// When true, quit as soon as the queue has drained (the person chose "Wait, then quit").
    var quitWhenDrained = false

    var phase: UploadQueuePhase { UploadQueueRules.phase(of: status) }
    var summary: String { UploadQueueRules.summary(status, bytesPerSecond: bytesPerSecond) }

    private let source: UploadQueueSource
    private let network: NetworkStabilityProviding?
    private var task: Task<Void, Never>?
    private var announced: Set<String> = []
    private var lastAnnounced: Date?
    /// One stretch of uploading, from the queue becoming non-empty to it draining: when it
    /// started and what went through it, so the finish can be announced.
    private var activeSince: Date?
    private var seenSizes: [String: Int64] = [:]
    private let now: () -> Date

    init(source: UploadQueueSource = BridgeUploadQueueSource(),
         network: NetworkStabilityProviding? = nil,
         now: @escaping () -> Date = Date.init) {
        self.source = source
        self.network = network
        self.now = now
    }

    func start() {
        guard task == nil else { return }
        task = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                await self.refresh()
                let interval = UploadQueueRules.pollInterval(status: self.status, watching: self.isBeingWatched)
                try? await Task.sleep(nanoseconds: UInt64(interval * 1_000_000_000))
            }
        }
    }

    func stop() {
        task?.cancel()
        task = nil
    }

    /// Read the bridge once and update everything derived from it.
    func refresh() async {
        let source = self.source
        let (fresh, transfers) = await Task.detached(priority: .utility) { () -> (UploadQueueStatus?, [UploadTransfer]) in
            let s = source.status()
            return (s, (s?.isEmpty ?? true) ? [] : source.transfers())
        }.value
        apply(status: fresh ?? .empty, transfers: transfers)
    }

    /// Separated from `refresh` so tests can drive it without a bridge.
    func apply(status fresh: UploadQueueStatus, transfers: [UploadTransfer]) {
        if fresh != status { status = fresh }

        // Speed is the sum over transfers that are OUR queued files; a sync running at the
        // same time must not be mistaken for upload speed.
        let queued = Set(fresh.items.map(\.path))
        let ours = transfers.filter { queued.contains($0.name) }
        let speed = ours.reduce(0) { $0 + $1.speed }
        bytesPerSecond = bytesPerSecond == 0 ? speed : bytesPerSecond * 0.5 + speed * 0.5
        if ours.isEmpty { bytesPerSecond = 0 }

        trackUploadPeriod(fresh)
        evaluateFailureNotification()

        if quitWhenDrained, fresh.isEmpty {
            quitWhenDrained = false
            NSApp.terminate(nil)
        }
    }

    // MARK: Finish notice

    private func trackUploadPeriod(_ fresh: UploadQueueStatus) {
        let current = now()
        if !fresh.isEmpty {
            if activeSince == nil { activeSince = current; seenSizes = [:] }
            for item in fresh.items { seenSizes[item.id] = item.size }
            return
        }
        guard let since = activeSince else { return }
        activeSince = nil
        let files = seenSizes.count
        let bytes = seenSizes.values.reduce(0, +)
        seenSizes = [:]
        guard UploadQueueRules.shouldAnnounceFinish(activeFor: current.timeIntervalSince(since), files: files) else { return }
        postFinishedNotification(files: files, bytes: bytes)
    }

    private func postFinishedNotification(files: Int, bytes: Int64) {
        let content = UNMutableNotificationContent()
        content.title = "Upload finished"
        let size = ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
        content.body = "\(files) \(files == 1 ? "file" : "files") · \(size) reached the remote."
        UNUserNotificationCenter.current().add(
            // Fixed id: a later finish replaces this one instead of stacking.
            UNNotificationRequest(identifier: "upload-finished", content: content, trigger: nil))
    }

    // MARK: Failure notification

    private func evaluateFailureNotification() {
        let failing = status.failingItems
        if failing.isEmpty { announced = []; lastAnnounced = nil; return }
        let current = now()
        guard UploadQueueRules.shouldNotifyFailure(
            failing: failing, alreadyAnnounced: announced, lastAnnounced: lastAnnounced,
            onlineSince: network?.onlineSince, now: current) else { return }
        announced.formUnion(failing.map(\.id))
        lastAnnounced = current
        postFailureNotification(failing)
    }

    nonisolated static let notificationCategory = "UPLOAD_FAILED"
    nonisolated static let saveCopiesAction = "SAVE_UPLOAD_COPIES"
    nonisolated static let notificationID = "upload-failed"

    private func postFailureNotification(_ failing: [UploadQueueItem]) {
        let remotes = Set(failing.map(\.remote)).sorted()
        let content = UNMutableNotificationContent()
        content.title = failing.count == 1 ? "A file couldn't upload" : "\(failing.count) files couldn't upload"
        content.body = "To \(remotes.joined(separator: ", ")). They're safe on this Mac and Enter Space keeps retrying. Save copies to keep them anyway."
        content.categoryIdentifier = Self.notificationCategory

        let save = UNNotificationAction(identifier: Self.saveCopiesAction, title: "Save Copies", options: [.foreground])
        let category = UNNotificationCategory(identifier: Self.notificationCategory, actions: [save], intentIdentifiers: [], options: [])
        let center = UNUserNotificationCenter.current()
        // Merge: other code registers categories too, and setNotificationCategories replaces the set.
        center.getNotificationCategories { existing in
            var merged = existing.filter { $0.identifier != Self.notificationCategory }
            merged.insert(category)
            center.setNotificationCategories(merged)
            center.add(UNNotificationRequest(identifier: Self.notificationID, content: content, trigger: nil))
        }
    }

    // MARK: Recovery

    /// Copy pending files out of the cache, keeping their folder structure. Copies only: the
    /// files stay queued and keep retrying. Returns nil if the bridge could not do it.
    @discardableResult
    func saveCopies(to folder: URL? = nil, onlyFailing: Bool = true) async -> UploadRescueResult? {
        let destination = folder ?? UploadQueueRules.defaultRecoveryFolder()
        let source = self.source
        return await Task.detached(priority: .userInitiated) {
            source.rescue(into: destination, onlyFailing: onlyFailing)
        }.value
    }
}
#endif
