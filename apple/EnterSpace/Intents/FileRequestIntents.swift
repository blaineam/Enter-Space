//
//  FileRequestIntents.swift
//  Enter Space
//
//  "Create File Request" for Shortcuts: produces an upload link strangers
//  can use to send files into a folder on a supported remote (S3-compatible
//  via presigned POST, Dropbox/pCloud via their native request links) and
//  registers the arrival watch, exactly like the in-app sheet.
//

import Foundation
import AppIntents
import Rclone

struct CreateFileRequestIntent: AppIntent {
    static var title: LocalizedStringResource = "Create File Request"
    static var description = IntentDescription(
        "Creates an upload link anyone can use to send files into a folder on a storage source — no account needed on their end. Works with S3-compatible storage, Dropbox, and pCloud.",
        categoryName: "Sharing"
    )

    @Parameter(title: "Storage Source")
    var remote: RemoteEntity

    @Parameter(title: "Folder", description: "Destination folder (for S3-compatible sources: bucket/path). Created automatically if missing.")
    var folder: String

    @Parameter(title: "Your Name", description: "Shown to the sender so they know who's asking.", default: "")
    var requesterName: String

    @Parameter(title: "Instructions", description: "Optional note shown to the sender.", default: "")
    var message: String

    @Parameter(title: "Expires In (days)", default: 3, inclusiveRange: (1, 7))
    var expiryDays: Int

    static var parameterSummary: some ParameterSummary {
        Summary("Request files into \(\.$folder) on \(\.$remote)") {
            \.$requesterName
            \.$message
            \.$expiryDays
        }
    }

    func perform() async throws -> some IntentResult & ReturnsValue<String> & ProvidesDialog {
        try IntentPlan.require()
        try IntentLockdown.require(remote.id)
        try await IntentServices.fileOps.ensureReady()
        let config = try await Self.remoteConfig(name: remote.id)
        let remoteType = (config["type"] ?? "").lowercased()
        guard FileRequestService.supportsFileRequests(remoteType: remoteType) else {
            throw EnterSpaceIntentError.message("File requests aren't available for \(remote.displayName) on this platform.")
        }

        let expiry = Date().addingTimeInterval(TimeInterval(expiryDays) * 86_400)
        let link: URL
        var signalURL = ""
        var providerType = remoteType

        // Same routing as the sheet: S3 → presigned-PUT ZIP (no app needed);
        // everything else → P2P where WebRTC exists (Dropbox/pCloud included,
        // since their native links are unreliable); tvOS falls back to the
        // provider-native path for Dropbox/pCloud.
        if remoteType == "s3" {
            let grant = try FileRequestService.makeS3PutGrant(
                config: config, folderPath: folder, expiry: expiry,
                maxBytes: 5 * 1_073_741_824)
            _ = await FileRequestService.ensureBucketCORS(config: config, folderPath: folder)
            if let failure = await FileRequestService.verifyPutGrant(grant) {
                throw EnterSpaceIntentError.message("Can't create a request here — \(failure)")
            }
            try? await DirectRcloneInterface.shared.delete(
                remote: remote.id, path: grant.probeObjectPath, isDirectory: false)
            let pageURLString = SharedData.fileRequestUploaderPageURL ?? FileRequestService.defaultUploaderPageURL
            guard let pageURL = URL(string: pageURLString),
                  let built = FileRequestService.link(
                    forPut: grant, uploaderPageURL: pageURL,
                    from: requesterName, message: message) else {
                throw EnterSpaceIntentError.message("Couldn't build the request link — check the uploader page URL in Request Files settings.")
            }
            link = built
        } else if P2PFileRequestHost.isSupported {
            let grant = FileRequestService.makeP2PGrant(expiry: expiry, maxBytes: 5 * 1_073_741_824)
            let pageURLString = SharedData.fileRequestUploaderPageURL ?? FileRequestService.defaultUploaderPageURL
            guard let pageURL = URL(string: pageURLString),
                  let built = FileRequestService.link(
                    forP2P: grant, uploaderPageURL: pageURL,
                    from: requesterName, message: message) else {
                throw EnterSpaceIntentError.message("Couldn't build the request link — check the uploader page URL in Request Files settings.")
            }
            link = built
            signalURL = grant.signalURL
            providerType = "p2p"
        } else if remoteType == "dropbox" {
            link = try await FileRequestService.createDropboxFileRequest(
                config: config, folderPath: folder,
                title: requesterName.isEmpty ? "File request" : "Files for \(FileRequestService.sanitizeDisplayText(requesterName, maxLength: 60))",
                description: message, deadline: expiry).url
        } else if remoteType == "pcloud" {
            link = try await FileRequestService.createPCloudUploadLink(
                config: config, folderPath: folder, title: "",
                from: requesterName, message: message, expiry: expiry).url
        } else {
            throw EnterSpaceIntentError.message("File requests aren't available for this remote on this platform.")
        }

        let finalProviderType = providerType
        let finalSignalURL = signalURL
        await MainActor.run {
            FileRequestMonitor.shared.register(
                remote: remote.id, folderPath: folder,
                title: requesterName.isEmpty ? folder : "For \(requesterName)",
                expiry: expiry, usesMarker: false, zipBatch: finalProviderType == "s3",
                linkString: link.absoluteString, providerType: finalProviderType,
                requesterName: requesterName, message: message, signalURL: finalSignalURL)
        }

        return .result(value: link.absoluteString, dialog: "File request ready — the link is in the result.")
    }

    /// config/get through the RC layer (same call RcloneManager uses) — the
    /// on-disk rclone.conf may be encrypted, so it's never parsed directly.
    private static func remoteConfig(name: String) async throws -> [String: String] {
        try await withCheckedThrowingContinuation { continuation in
            let params = try? JSONSerialization.data(withJSONObject: ["name": name])
            Rclone.getInstance().request(queryString: "config/get", jsonData: params, timeout: 30, decodeAs: [String: String].self) { result, error in
                if let error {
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume(returning: result ?? [:])
                }
            }
        }
    }
}
