//
//  RequestFilesView.swift
//  Enter Space
//
//  "Request Files" sheet — presented from the remote files browser (folder
//  context menu / toolbar ellipsis) with the TARGET FOLDER already chosen.
//  Asks only who's requesting, optional instructions, and an expiry, then
//  produces a shareable link:
//    • S3-compatible: hosted uploader link (default
//      https://wemiller.com/apps/enter-space/send/#<grant>) — the grant rides
//      the #fragment and never reaches the host.
//    • Dropbox / pCloud: their native upload-request links (instructions go
//      to Dropbox's `description` / pCloud's `comment`).
//  Passphrases: neither Dropbox file_requests/create nor pCloud
//  createuploadlink exposes a password parameter, so none is offered —
//  revisit if the providers add one.
//

import SwiftUI
import Rclone

/// Identifiable target for sheet(item:) presentation.
struct RequestFilesTarget: Identifiable, Hashable, Codable {
    let remoteName: String
    let remoteType: String
    /// Remote-relative folder ("bucket/sub/folder" for S3 types).
    let folderPath: String
    var id: String { "\(remoteName)|\(folderPath)" }
}

struct RequestFilesView: View {
    let target: RequestFilesTarget

    @EnvironmentObject private var rcloneManager: RcloneManager
    @Environment(\.dismiss) private var dismiss

    @State private var requesterName = ""
    @State private var message = ""
    @State private var expiryDays = 3

    @State private var isWorking = false
    @State private var resultLink: URL?
    @State private var statusMessage: String?
    @State private var corsNote: String?
    @State private var errorMessage: String?
    @State private var revokingID: UUID?
    @ObservedObject private var monitor = FileRequestMonitor.shared

    private var isS3: Bool { target.remoteType.lowercased() == "s3" }
    private var isPCloud: Bool { target.remoteType.lowercased() == "pcloud" }
    private var isDropbox: Bool { target.remoteType.lowercased() == "dropbox" }
    /// Non-S3 remotes stream peer-to-peer into the app wherever WebRTC is
    /// available (iOS/macOS) — that's every backend, Dropbox and pCloud
    /// included, since their native upload links are unreliable. Only tvOS
    /// (no WebRTC) falls back to the provider-native path for Dropbox/pCloud.
    private var isP2P: Bool { !isS3 && P2PFileRequestHost.isSupported }

    private var folderDisplayName: String {
        (target.folderPath as NSString).lastPathComponent.isEmpty
            ? target.folderPath
            : (target.folderPath as NSString).lastPathComponent
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    LabeledContent("Folder") {
                        Text(target.folderPath)
                            .foregroundColor(.secondary)
                            .lineLimit(2)
                            .truncationMode(.head)
                    }
                    TextField("Your name (shown to the sender)", text: $requesterName)
                    TextField("Instructions for the sender (optional)", text: $message, axis: .vertical)
                        .lineLimit(2...5)
                    Picker("Expires", selection: $expiryDays) {
                        Text("1 day").tag(1)
                        Text("3 days").tag(3)
                        Text("7 days").tag(7)
                    }
                } footer: {
                    if isP2P {
                        Text("Files stream directly and encrypted from the sender's browser to this device, then Enter Space saves them into the folder — works with any storage. Enter Space must be open on this device when they send.")
                    } else if isS3 {
                        Text("Anyone with the link can add files to this folder until it expires. Each batch they send is bundled into one upload and unpacked here automatically — folders and all. You'll be notified when files arrive.")
                    } else {
                        Text("\(isPCloud ? "pCloud" : "Dropbox") hosts the upload page — senders don't need an account. You'll be notified when files arrive.")
                    }
                }

                if let resultLink {
                    Section("Request link") {
                        Text(resultLink.absoluteString)
                            .font(.caption)
                            .lineLimit(3)
                            .truncationMode(.middle)
                            .textSelection(.enabled)
                        HStack {
                            Button {
                                copyToPasteboard(resultLink.absoluteString)
                                statusMessage = String(localized: "Link copied")
                            } label: {
                                Label("Copy Link", systemImage: "doc.on.doc")
                            }
                            ShareLink(item: resultLink) {
                                Label("Share…", systemImage: "square.and.arrow.up")
                            }
                        }
                    }
                }

                // Previously created requests for this remote — re-share or manage.
                let existing = monitor.requests(forRemote: target.remoteName)
                if !existing.isEmpty {
                    Section {
                        ForEach(existing) { req in
                            VStack(alignment: .leading, spacing: 6) {
                                HStack {
                                    Text(req.folderPath).font(.callout).lineLimit(1).truncationMode(.head)
                                    Spacer()
                                    Text(req.isExpired ? "Expired" : "Expires \(req.expiry.formatted(.relative(presentation: .named)))")
                                        .font(.caption2)
                                        .foregroundColor(req.isExpired ? .red : .secondary)
                                }
                                if !req.requesterName.isEmpty || !req.message.isEmpty {
                                    Text([req.requesterName, req.message].filter { !$0.isEmpty }.joined(separator: " — "))
                                        .font(.caption).foregroundColor(.secondary).lineLimit(2)
                                }
                                HStack(spacing: 16) {
                                    if let link = req.link {
                                        Button {
                                            copyToPasteboard(link.absoluteString)
                                            statusMessage = String(localized: "Link copied")
                                        } label: { Label("Copy", systemImage: "doc.on.doc") }
                                        .buttonStyle(.borderless)
                                        ShareLink(item: link) { Label("Share", systemImage: "square.and.arrow.up") }
                                            .buttonStyle(.borderless)
                                    }
                                    Spacer()
                                    if revokingID == req.id {
                                        ProgressView().scaleEffect(0.7)
                                    } else if req.canRevokeServerSide {
                                        Button(role: .destructive) { revoke(req) } label: {
                                            Label("Revoke", systemImage: "xmark.circle")
                                        }.buttonStyle(.borderless)
                                    } else {
                                        Button(role: .destructive) { monitor.forget(req.id) } label: {
                                            Label("Remove", systemImage: "trash")
                                        }.buttonStyle(.borderless)
                                    }
                                }
                                .font(.caption)
                            }
                            .padding(.vertical, 2)
                        }
                    } header: {
                        Text("Your Requests")
                    } footer: {
                        Text("Revoke stops a Dropbox or pCloud request immediately. Removing a direct request also stops it immediately — the app stops listening. S3 links can't be recalled; they stop working at expiry.")
                    }
                }

                if let statusMessage {
                    Section { Text(statusMessage).foregroundColor(.secondary).font(.caption) }
                }
                if let corsNote {
                    Section {
                        Label {
                            Text("Browser uploads may need a one-time CORS rule on the bucket (automatic setup failed: \(corsNote)). Add a rule allowing POST from any origin in your provider's console.")
                                .font(.caption)
                        } icon: {
                            Image(systemName: "exclamationmark.triangle")
                                .foregroundColor(.orange)
                        }
                    }
                }
                if let errorMessage {
                    Section { Text(errorMessage).foregroundColor(.red).font(.caption) }
                }
            }
            .formStyle(.grouped)
            .navigationTitle("Request Files")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    if isWorking {
                        ProgressView().scaleEffect(0.8)
                    } else {
                        Button(resultLink == nil ? "Create Link" : "Regenerate") {
                            createRequest()
                        }
                    }
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 440, minHeight: 420)
        #endif
    }

    private func createRequest() {
        errorMessage = nil
        statusMessage = nil
        resultLink = nil
        corsNote = nil
        isWorking = true

        Task {
            do {
                let config = try await rcloneManager.getRemoteConfig(name: target.remoteName)
                let expiry = Date().addingTimeInterval(TimeInterval(expiryDays) * 86_400)
                let link: URL
                let usesMarker = false  // S3 now uses zip batches, not markers
                var usesZipBatch = false
                var providerId: String?
                var signalURL = ""
                var providerType = target.remoteType.lowercased()

                // Routing:
                //  • S3-compatible → presigned-PUT + client ZIP. Works on
                //    every S3 backend (E2/B2 included) and needs NO app open.
                //  • Everything else → P2P (WebRTC direct-to-app). Provider
                //    "native" upload links are unreliable — pCloud rejects
                //    rclone's OAuth token for createuploadlink, Dropbox needs
                //    a paid account + extra scope — so P2P is the path that
                //    actually works for any folder on any backend. It needs
                //    the app open on this device.
                //  • tvOS (no WebRTC) → fall back to provider-native for
                //    Dropbox/pCloud, since P2P isn't available there.
                if isS3 {
                    let grant = try FileRequestService.makeS3PutGrant(
                        config: config, folderPath: target.folderPath,
                        expiry: expiry, maxBytes: 5 * 1_073_741_824)
                    let corsFailure = await FileRequestService.ensureBucketCORS(
                        config: config, folderPath: target.folderPath)
                    // Validate with a REAL probe PUT from the app before
                    // handing out a link — surfaces region/endpoint problems
                    // that in a browser only look like an opaque CORS error.
                    if let failure = await FileRequestService.verifyPutGrant(grant) {
                        throw FileRequestError.invalidFolder("Can't create a request here — \(failure)")
                    }
                    try? await DirectRcloneInterface.shared.delete(
                        remote: target.remoteName, path: grant.probeObjectPath, isDirectory: false)
                    let pageURLString = SharedData.fileRequestUploaderPageURL
                        ?? FileRequestService.defaultUploaderPageURL
                    guard let pageURL = URL(string: pageURLString),
                          let built = FileRequestService.link(
                            forPut: grant, uploaderPageURL: pageURL,
                            from: requesterName, message: message) else {
                        throw FileRequestError.invalidFolder("Couldn't build the request link.")
                    }
                    link = built
                    usesZipBatch = true
                    await MainActor.run { corsNote = corsFailure }
                } else if P2PFileRequestHost.isSupported {
                    let grant = FileRequestService.makeP2PGrant(
                        expiry: expiry, maxBytes: 5 * 1_073_741_824)
                    let pageURLString = SharedData.fileRequestUploaderPageURL
                        ?? FileRequestService.defaultUploaderPageURL
                    guard let pageURL = URL(string: pageURLString),
                          let built = FileRequestService.link(
                            forP2P: grant, uploaderPageURL: pageURL,
                            from: requesterName, message: message) else {
                        throw FileRequestError.invalidFolder("Couldn't build the request link.")
                    }
                    link = built
                    signalURL = grant.signalURL
                    providerType = "p2p"
                } else if isDropbox {
                    let result = try await FileRequestService.createDropboxFileRequest(
                        config: config, folderPath: target.folderPath,
                        title: requesterName.isEmpty ? "File request" : "Files for \(FileRequestService.sanitizeDisplayText(requesterName, maxLength: 60))",
                        description: message, deadline: expiry)
                    link = result.url
                    providerId = result.providerId
                } else if isPCloud {
                    let result = try await FileRequestService.createPCloudUploadLink(
                        config: config, folderPath: target.folderPath, title: "",
                        from: requesterName, message: message, expiry: expiry)
                    link = result.url
                    providerId = result.providerId
                } else {
                    throw FileRequestError.invalidFolder("File requests aren't available for this remote on this platform.")
                }

                await MainActor.run {
                    resultLink = link
                    statusMessage = String(localized: "Anyone with this link can upload into \(folderDisplayName) until it expires.")
                    FileRequestMonitor.shared.register(
                        remote: target.remoteName, folderPath: target.folderPath,
                        title: requesterName.isEmpty ? folderDisplayName : "For \(requesterName)",
                        expiry: expiry, usesMarker: usesMarker, zipBatch: usesZipBatch,
                        linkString: link.absoluteString, providerType: providerType,
                        providerId: providerId, requesterName: requesterName, message: message,
                        signalURL: signalURL)
                    isWorking = false
                }
            } catch {
                await MainActor.run {
                    errorMessage = error.localizedDescription
                    isWorking = false
                }
            }
        }
    }

    private func revoke(_ req: ActiveFileRequest) {
        revokingID = req.id
        Task {
            do {
                let config = try await rcloneManager.getRemoteConfig(name: req.remote)
                try await monitor.revoke(req, config: config)
                await MainActor.run { statusMessage = "Request revoked"; revokingID = nil }
            } catch {
                await MainActor.run { errorMessage = "Couldn't revoke: \(error.localizedDescription)"; revokingID = nil }
            }
        }
    }

    private func copyToPasteboard(_ string: String) {
        #if os(iOS)
        UIPasteboard.general.string = string
        #else
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(string, forType: .string)
        #endif
    }
}
