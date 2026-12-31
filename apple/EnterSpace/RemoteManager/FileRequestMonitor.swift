//
//  FileRequestMonitor.swift
//  Enter Space
//
//  Watches the destination folders of ACTIVE file requests and notifies the
//  requester when files arrive — tapping the notification deep-links into
//  the folder (enterspace:<remote>/<path>).
//
//  Zero-infrastructure detection, two tiers:
//    • S3 grants: the uploader page writes a completion marker
//      (_enterspace-received-<epoch>.json) after the whole batch lands —
//      seeing a new marker fires an immediate "all files received" ping.
//    • Dropbox / pCloud (provider-hosted pages can't write markers): the
//      poll compares folder item counts; growth that then holds steady for
//      one full poll interval fires a "files received" ping.
//
//  Polling runs only while requests are active (registry auto-expires
//  entries past their link expiry + 1 day grace).
//

import Foundation
import UserNotifications

struct ActiveFileRequest: Codable, Identifiable {
    let id: UUID
    let remote: String
    let folderPath: String       // remote-relative folder being watched
    let title: String
    let expiry: Date
    let usesMarker: Bool         // S3 grants: completion marker expected
    var seenMarkers: Set<String> = []
    var lastItemCount: Int = -1  // -1 = not yet baselined
    var pendingGrowth: Bool = false
    var notifiedAt: Date?

    /// S3 PUT-zip requests: each uploaded batch is an `enterspace-batch-*.zip`
    /// the app downloads, unpacks into the folder, then deletes. When true,
    /// pollOnce runs that processing instead of marker/count watching.
    var zipBatch: Bool = false
    var processedZips: Set<String> = []

    /// P2P (providerType "p2p") requests: the WebRTC signaling room URL the
    /// app listens on while the request is active.
    var signalURL: String = ""

    // Persisted so the request can be re-shared and managed later.
    // (All optional/defaulted → back-compatible Codable decode of old records.)
    var linkString: String = ""
    var providerType: String = ""          // "s3" | "dropbox" | "pcloud"
    var providerId: String?                // Dropbox request id / pCloud uploadlinkid
    var requesterName: String = ""
    var message: String = ""
    var createdAt: Date = Date()

    var link: URL? { URL(string: linkString) }
    var isExpired: Bool { expiry < Date() }

    /// Provider-hosted requests (Dropbox/pCloud) can be revoked server-side;
    /// S3 presigned grants can't (they only expire).
    var canRevokeServerSide: Bool {
        (providerType == "dropbox" || providerType == "pcloud") && providerId != nil
    }

    /// Tolerant decode: fields added after the first release fall back to
    /// their defaults — synthesized Codable would fail the WHOLE registry
    /// when it meets a record persisted by an older build.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        remote = try c.decode(String.self, forKey: .remote)
        folderPath = try c.decode(String.self, forKey: .folderPath)
        title = try c.decode(String.self, forKey: .title)
        expiry = try c.decode(Date.self, forKey: .expiry)
        usesMarker = try c.decodeIfPresent(Bool.self, forKey: .usesMarker) ?? false
        seenMarkers = try c.decodeIfPresent(Set<String>.self, forKey: .seenMarkers) ?? []
        lastItemCount = try c.decodeIfPresent(Int.self, forKey: .lastItemCount) ?? -1
        pendingGrowth = try c.decodeIfPresent(Bool.self, forKey: .pendingGrowth) ?? false
        notifiedAt = try c.decodeIfPresent(Date.self, forKey: .notifiedAt)
        zipBatch = try c.decodeIfPresent(Bool.self, forKey: .zipBatch) ?? false
        processedZips = try c.decodeIfPresent(Set<String>.self, forKey: .processedZips) ?? []
        signalURL = try c.decodeIfPresent(String.self, forKey: .signalURL) ?? ""
        linkString = try c.decodeIfPresent(String.self, forKey: .linkString) ?? ""
        providerType = try c.decodeIfPresent(String.self, forKey: .providerType) ?? ""
        providerId = try c.decodeIfPresent(String.self, forKey: .providerId)
        requesterName = try c.decodeIfPresent(String.self, forKey: .requesterName) ?? ""
        message = try c.decodeIfPresent(String.self, forKey: .message) ?? ""
        createdAt = try c.decodeIfPresent(Date.self, forKey: .createdAt) ?? Date()
    }

    init(id: UUID = UUID(), remote: String, folderPath: String, title: String,
         expiry: Date, usesMarker: Bool, zipBatch: Bool = false, linkString: String = "",
         providerType: String = "", providerId: String? = nil,
         requesterName: String = "", message: String = "", signalURL: String = "") {
        self.id = id
        self.remote = remote
        self.folderPath = folderPath
        self.title = title
        self.expiry = expiry
        self.usesMarker = usesMarker
        self.zipBatch = zipBatch
        self.linkString = linkString
        self.providerType = providerType
        self.providerId = providerId
        self.requesterName = requesterName
        self.message = message
        self.signalURL = signalURL
    }
}

@MainActor
final class FileRequestMonitor: ObservableObject {
    static let shared = FileRequestMonitor()

    private static let storageKey = "activeFileRequests"
    private static let pollInterval: TimeInterval = 120

    @Published private(set) var requests: [ActiveFileRequest] = []
    private var timer: Timer?
    private var polling = false
    /// Per-run unpack failure counts (zip name → attempts) — not persisted.
    private var zipFailureCounts: [String: Int] = [:]

    private init() {
        load()
    }

    // MARK: - Registry

    func register(remote: String, folderPath: String, title: String, expiry: Date,
                  usesMarker: Bool, zipBatch: Bool = false, linkString: String = "", providerType: String = "",
                  providerId: String? = nil, requesterName: String = "", message: String = "",
                  signalURL: String = "") {
        var request = ActiveFileRequest(
            remote: remote, folderPath: folderPath, title: title, expiry: expiry,
            usesMarker: usesMarker, zipBatch: zipBatch, linkString: linkString, providerType: providerType,
            providerId: providerId, requesterName: requesterName, message: message,
            signalURL: signalURL)
        // Replace an existing watch on the same folder — regenerating a link
        // for the same destination shouldn't double-notify.
        requests.removeAll { $0.remote == remote && $0.folderPath == folderPath }
        // Baseline the count on the next poll so pre-existing files never
        // read as "arrived".
        request.lastItemCount = -1
        requests.append(request)
        save()
        startIfNeeded()
        Task { await self.pollOnce() }
    }

    /// Active requests for a remote, newest first — drives the sheet's list.
    func requests(forRemote remote: String) -> [ActiveFileRequest] {
        requests.filter { $0.remote == remote }.sorted { $0.createdAt > $1.createdAt }
    }

    /// Remove a request from the registry (does NOT revoke server-side).
    func forget(_ id: UUID) {
        requests.removeAll { $0.id == id }
        save()
        if requests.isEmpty { stop() }
    }

    /// Revoke a provider-hosted request server-side (Dropbox close / pCloud
    /// delete) using the remote's config, then forget it. S3 grants aren't
    /// revocable — callers should use forget() for those.
    func revoke(_ request: ActiveFileRequest, config: [String: String]) async throws {
        guard let providerId = request.providerId else { forget(request.id); return }
        switch request.providerType {
        case "dropbox":
            try await FileRequestService.closeDropboxFileRequest(config: config, requestId: providerId)
        case "pcloud":
            try await FileRequestService.deletePCloudUploadLink(config: config, uploadLinkId: providerId)
        default:
            break
        }
        forget(request.id)
    }

    func startIfNeeded() {
        pruneExpired()
        // File requests are a paid tool. Without a plan nothing is received or
        // processed; the requests and what was uploaded to them are kept.
        guard FreeAccess.automationAllowed else {
            stop()
            P2PFileRequestHost.shared.sync([])
            return
        }
        P2PFileRequestHost.shared.sync(requests)
        guard !requests.isEmpty else { stop(); return }
        guard timer == nil else { return }
        let timer = Timer.scheduledTimer(withTimeInterval: Self.pollInterval, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                await self?.pollOnce()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    private func stop() {
        timer?.invalidate()
        timer = nil
    }

    private func pruneExpired() {
        let cutoff = Date()
        let before = requests.count
        requests.removeAll { $0.expiry.addingTimeInterval(86_400) < cutoff }
        if requests.count != before { save() }
    }

    private func load() {
        guard let data = UserDefaults.appGroup.data(forKey: Self.storageKey),
              let decoded = try? JSONDecoder().decode([ActiveFileRequest].self, from: data) else { return }
        requests = decoded
    }

    private func save() {
        if let data = try? JSONEncoder().encode(requests) {
            UserDefaults.appGroup.set(data, forKey: Self.storageKey)
        }
        P2PFileRequestHost.shared.sync(FreeAccess.automationAllowed ? requests : [])
    }

    /// Called by P2PFileRequestHost after a sender's batch has fully landed
    /// on disk and been forwarded to the destination remote.
    func p2pBatchReceived(requestID: UUID, fileCount: Int) {
        guard let index = requests.firstIndex(where: { $0.id == requestID }) else { return }
        requests[index].notifiedAt = Date()
        save()
        notifyFilesReceived(for: requests[index], batchComplete: true)
    }

    // MARK: - Polling

    func pollOnce() async {
        guard FreeAccess.automationAllowed, !polling else { return }
        polling = true
        defer { polling = false }
        pruneExpired()
        guard !requests.isEmpty else { stop(); return }

        for index in requests.indices {
            var request = requests[index]
            // P2P requests don't poll — the WebRTC host receives directly.
            guard request.providerType != "p2p" else { continue }
            // zipBatch requests keep processing forever (each batch is a new
            // zip); marker/count requests stop after the first notification.
            guard request.zipBatch || request.notifiedAt == nil || request.usesMarker else { continue }

            let listing: [DirectRemoteFile]? = await withCheckedContinuation { continuation in
                DirectRcloneInterface.shared.listFiles(remote: request.remote, path: request.folderPath) { result in
                    switch result {
                    case .success(let files): continuation.resume(returning: files)
                    case .failure: continuation.resume(returning: nil)
                    }
                }
            }
            // Folder may not exist until the first upload creates it.
            guard let files = listing else { continue }

            if request.zipBatch {
                let zips = files.filter { !$0.isDirectory
                    && $0.name.hasPrefix(FileRequestService.zipObjectPrefix)
                    && $0.name.hasSuffix(".zip")
                    && !request.processedZips.contains($0.name) }
                for zip in zips {
                    // Cap retries per app run (transient failures get another
                    // shot after relaunch; only success is persisted).
                    if zipFailureCounts[zip.name, default: 0] >= 3 { continue }
                    let ok = await processZipBatch(request: request, zipName: zip.name)
                    if ok {
                        request.processedZips.insert(zip.name)
                        request.notifiedAt = Date()
                        notifyFilesReceived(for: request, batchComplete: true)
                    } else {
                        zipFailureCounts[zip.name, default: 0] += 1
                    }
                }
            } else if request.usesMarker {
                let markers = files
                    .filter { !$0.isDirectory && $0.name.hasPrefix(FileRequestService.completionMarkerPrefix) }
                    .map(\.name)
                let fresh = markers.filter { !request.seenMarkers.contains($0) }
                if request.lastItemCount == -1 {
                    // First look: anything already there predates this watch.
                    request.seenMarkers.formUnion(markers)
                    request.lastItemCount = files.count
                } else if !fresh.isEmpty {
                    request.seenMarkers.formUnion(fresh)
                    request.notifiedAt = Date()
                    notifyFilesReceived(for: request, batchComplete: true)
                }
            } else {
                let count = files.filter { !$0.isDirectory }.count
                if request.lastItemCount == -1 {
                    request.lastItemCount = count
                } else if count > request.lastItemCount {
                    // Growth seen — wait one interval for the batch to settle.
                    if request.pendingGrowth {
                        request.lastItemCount = count
                    } else {
                        request.pendingGrowth = true
                        request.lastItemCount = count
                    }
                } else if request.pendingGrowth {
                    // Stable for a full interval → batch finished.
                    request.pendingGrowth = false
                    request.notifiedAt = Date()
                    notifyFilesReceived(for: request, batchComplete: true)
                }
            }
            requests[index] = request
        }
        save()
    }

    /// Download an uploaded batch zip, unpack it into the request folder, and
    /// delete the zip. Returns true if at least one file was placed.
    private func processZipBatch(request: ActiveFileRequest, zipName: String) async -> Bool {
        let folder = request.folderPath
        let zipRemotePath = folder.isEmpty ? zipName : "\(folder)/\(zipName)"
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("filereq-\(UUID().uuidString)", isDirectory: true)
        let zipLocal = tmp.appendingPathComponent(zipName)
        defer { try? FileManager.default.removeItem(at: tmp) }

        do {
            try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
            // IgnoreChecksum: several S3 providers (iDrive E2 among them)
            // return an ETag for presigned-PUT objects that is NOT the
            // content md5, so rclone's post-transfer verification always
            // fails. The zip's own structure validates the payload instead.
            try await Self.downloadIgnoringChecksum(
                remote: request.remote, remotePath: zipRemotePath, localPath: zipLocal.path)

            let extractDir = tmp.appendingPathComponent("out", isDirectory: true)
            try FileManager.default.createDirectory(at: extractDir, withIntermediateDirectories: true)
            let written = try await Task.detached { try CBZArchive.extractAll(zipURL: zipLocal, into: extractDir) }.value
            guard !written.isEmpty else { return false }

            for rel in written {
                let localFile = extractDir.appendingPathComponent(rel)
                let remoteDir = folder.isEmpty
                    ? (rel as NSString).deletingLastPathComponent
                    : "\(folder)/\((rel as NSString).deletingLastPathComponent)"
                let cleanRemoteDir = remoteDir.hasSuffix("/") ? String(remoteDir.dropLast()) : remoteDir
                try await Self.copyFileIgnoringChecksum(
                    srcFs: localFile.deletingLastPathComponent().path,
                    srcRemote: localFile.lastPathComponent,
                    dstFs: "\(request.remote):\(cleanRemoteDir)",
                    dstRemote: (rel as NSString).lastPathComponent)
            }
            // Remove the zip now that its contents are unpacked in place.
            try? await DirectRcloneInterface.shared.delete(
                remote: request.remote, path: zipRemotePath, isDirectory: false)
            print("📦 [FileRequest] Unpacked \(written.count) file(s) from \(zipName) into \(folder)")
            return true
        } catch {
            print("⚠️ [FileRequest] Failed to unpack \(zipName): \(error.localizedDescription)")
            return false
        }
    }

    /// operations/copyfile with _config.IgnoreChecksum. The plain librclone
    /// copyTo binding has no config hook and always checksum-verifies, which
    /// can't succeed on S3 providers whose ETags aren't content md5s (iDrive
    /// E2, some B2 configs) — the transfer is fine, the *verification* is
    /// bogus and rclone aborts with "corrupted on transfer". Skipping the
    /// compare is safe here: the ZIP's own CRCs validate the payload on the
    /// way in, and per-file integrity is preserved end to end.
    static func copyFileIgnoringChecksum(srcFs: String, srcRemote: String,
                                         dstFs: String, dstRemote: String) async throws {
        try await DirectRcloneInterface.shared.copyFileIgnoreChecksum(
            srcFs: srcFs, srcRemote: srcRemote, dstFs: dstFs, dstRemote: dstRemote)
    }

    private static func downloadIgnoringChecksum(remote: String, remotePath: String, localPath: String) async throws {
        let localDir = (localPath as NSString).deletingLastPathComponent
        try? FileManager.default.createDirectory(atPath: localDir, withIntermediateDirectories: true)
        try await copyFileIgnoringChecksum(
            srcFs: "\(remote):\((remotePath as NSString).deletingLastPathComponent)",
            srcRemote: (remotePath as NSString).lastPathComponent,
            dstFs: localDir,
            dstRemote: (localPath as NSString).lastPathComponent)
    }

    private func notifyFilesReceived(for request: ActiveFileRequest, batchComplete: Bool) {
        let content = UNMutableNotificationContent()
        content.title = batchComplete ? "Files Received" : "Files Arriving"
        content.body = "\(request.title): uploads for your file request have arrived in \(request.folderPath)."
        content.sound = .default
        // The notification-tap handler opens userInfo["url"] — the existing
        // enterspace: deep link lands directly in the destination folder.
        let deepLink = "enterspace:\(request.remote)/\(request.folderPath)"
        content.userInfo = ["url": deepLink]
        let unRequest = UNNotificationRequest(identifier: "filerequest-\(request.id.uuidString)",
                                              content: content, trigger: nil)
        UNUserNotificationCenter.current().add(unRequest) { error in
            if let error {
                print("❌ [FileRequest] Failed to send arrival notification: \(error)")
            } else {
                print("✅ [FileRequest] Arrival notification sent for '\(request.title)'")
            }
        }
    }
}
