//
//  SecureDropView.swift
//  Enter Space
//
//  Sheet UI for creating a Secure Drop (encrypted file share via public link).
//

#if !FILE_PROVIDER_EXTENSION
import SwiftUI

struct SecureDropView: View {
    let file: RemoteFile
    let sourceRemote: String
    let sourcePath: String  // Full path to the file
    /// When non-nil, the source bytes live on the LOCAL device (via the
    /// iOS Share Extension) instead of an existing remote. The
    /// startSecureDrop path branches on this — a local source skips
    /// the "download from source remote" stage entirely.
    let localSourceURL: URL?

    @EnvironmentObject private var rcloneManager: RcloneManager
    @StateObject private var dropManager = SecureDropManager.shared
    @Environment(\.dismiss) private var dismiss

    /// Standard remote-source initializer (file browser context menu).
    init(file: RemoteFile, sourceRemote: String, sourcePath: String) {
        self.file = file
        self.sourceRemote = sourceRemote
        self.sourcePath = sourcePath
        self.localSourceURL = nil
    }

    /// Local-source initializer used by the iOS Share Extension's
    /// "Send via Secure Drop" action. The view picks a destination
    /// remote/path + password and uploads the local file as an
    /// encrypted Secure Drop in one shot — no manual upload step.
    init(localURL: URL, isDirectory: Bool) {
        self.file = RemoteFile(
            path: localURL.path,
            name: localURL.lastPathComponent,
            size: 0,
            mimeType: "",
            modTime: "",
            isDir: isDirectory
        )
        self.sourceRemote = ""
        self.sourcePath = localURL.path
        self.localSourceURL = localURL
    }

    @State private var selectedDestRemote: String = ""
    @State private var destPath: String = ""
    @State private var destLocationType: LocationType = .local
    @State private var destRemoteName: String? = nil
    @State private var password = ""
    @State private var confirmPassword = ""
    @State private var generatedLink: String?
    @State private var linkSharingRemotes: [String] = []
    @State private var linkSharingRemoteObjects: [Remote] = []
    @State private var isLoadingRemotes = true

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    // File info
                    sectionView("Source File") {
                        HStack {
                            Image(systemName: file.isDir ? "folder.fill" : iconForFile(file.name))
                                .foregroundColor(file.isDir ? .blue : .gray)
                            VStack(alignment: .leading) {
                                Text(file.decodedDisplayName)
                                    .font(.headline)
                                // Local source shows just the on-disk
                                // path; remote source uses `<remote>:<path>`
                                // notation matching the rest of the
                                // app's UI.
                                Text(localSourceURL != nil
                                     ? sourcePath
                                     : "\(sourceRemote):\(sourcePath)")
                                    .font(.caption)
                                    .foregroundColor(.secondary)
                                    .lineLimit(1)
                            }
                        }
                    }

                    if case .completed(let link) = dropManager.status {
                        // Success state
                        sectionView("Secure Drop Link") {
                            VStack(alignment: .leading, spacing: 8) {
                                Text(link)
                                    .font(.system(.caption, design: .monospaced))
                                    .textSelection(.enabled)

                                HStack {
                                    Button {
                                        copyToClipboard(link)
                                    } label: {
                                        Label("Copy Link", systemImage: "doc.on.doc")
                                    }

                                    #if os(iOS)
                                    if let url = URL(string: link) {
                                        ShareLink(item: url) {
                                            Label("Share", systemImage: "square.and.arrow.up")
                                        }
                                    }
                                    #endif
                                }

                                Label("Link expires in 7 days", systemImage: "clock")
                                    .font(.caption)
                                    .foregroundColor(.secondary)

                                Label("Encrypted with your chosen password", systemImage: "lock.shield.fill")
                                    .font(.caption)
                                    .foregroundColor(.secondary)
                            }
                        }
                    } else if dropManager.status.isInProgress {
                        // Progress state
                        sectionView("Progress") {
                            VStack(alignment: .leading, spacing: 12) {
                                ProgressView(value: dropManager.status.progress)
                                    .progressViewStyle(.linear)

                                Text(dropManager.status.displayText)
                                    .font(.subheadline)
                                    .foregroundColor(.secondary)
                            }
                        }
                    } else {
                        // Configuration state
                        sectionView("Destination") {
                            if isLoadingRemotes {
                                ProgressView("Loading remotes...")
                            } else if linkSharingRemotes.isEmpty {
                                Label("No remotes support public links", systemImage: "exclamationmark.triangle")
                                    .foregroundColor(.orange)
                            } else {
                                LocationPathPicker(
                                    label: "",
                                    locationType: $destLocationType,
                                    path: $destPath,
                                    remoteName: $destRemoteName,
                                    volumePath: .constant(nil),
                                    remotes: linkSharingRemoteObjects,
                                    showLocationPicker: linkSharingRemoteObjects.count > 1
                                )
                                .onChange(of: destRemoteName) { _, newName in
                                    if let name = newName {
                                        selectedDestRemote = name
                                    }
                                }
                            }
                        }

                        sectionView("Encryption Password") {
                            VStack(spacing: 12) {
                                SecureInputField("Password", text: $password)
                                SecureInputField("Confirm Password", text: $confirmPassword)

                                if !password.isEmpty && !confirmPassword.isEmpty && password != confirmPassword {
                                    Label("Passwords do not match", systemImage: "exclamationmark.triangle")
                                        .font(.caption)
                                        .foregroundColor(.red)
                                }
                            }
                        }

                        if case .failed(let msg) = dropManager.status {
                            Label(msg, systemImage: "exclamationmark.triangle.fill")
                                .foregroundColor(.red)
                                .font(.caption)
                                .padding(.horizontal, 8)
                        }

                        Button {
                            startSecureDrop()
                        } label: {
                            HStack {
                                Image(systemName: "lock.shield.fill")
                                Text("Start Secure Drop")
                            }
                            .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(!canStartDrop)
                        .padding(.horizontal, 8)
                    }
                }
                .padding(8)
            }
            .navigationTitle("Secure Drop")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") {
                        dismiss()
                    }
                    .disabled(dropManager.status.isInProgress)
                }

                if case .completed = dropManager.status {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Done") {
                            dropManager.status = .idle
                            dismiss()
                        }
                    }
                }
            }
            .task {
                await loadLinkSharingRemotes()
            }
        }
    }

    // MARK: - Section Helper

    private func sectionView<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title)
                .font(.subheadline)
                .foregroundColor(.secondary)
                .textCase(.uppercase)
            content()
        }
        .padding(8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10))
    }

    // MARK: - Computed Properties

    private var canStartDrop: Bool {
        !selectedDestRemote.isEmpty &&
        !password.isEmpty &&
        password == confirmPassword &&
        password.count >= 4 &&
        !dropManager.status.isInProgress
    }

    // MARK: - Actions

    private func startSecureDrop() {
        Task {
            do {
                let link: String
                if let localURL = localSourceURL {
                    // Share-extension flow: zip + upload local bytes
                    // straight into the Secure Drop, no manual upload
                    // step needed first.
                    let started = localURL.startAccessingSecurityScopedResource()
                    defer { if started { localURL.stopAccessingSecurityScopedResource() } }
                    link = try await dropManager.createSecureDropFromLocal(
                        localURL: localURL,
                        isDirectory: file.isDir,
                        destRemote: selectedDestRemote,
                        destPath: destPath,
                        password: password
                    )
                } else {
                    link = try await dropManager.createSecureDrop(
                        sourceRemote: sourceRemote,
                        sourcePath: sourcePath,
                        sourceIsDir: file.isDir,
                        destRemote: selectedDestRemote,
                        destPath: destPath,
                        password: password
                    )
                }

                // Remember chosen destination for next time
                SharedData.lastSecureDropRemote = selectedDestRemote
                SharedData.lastSecureDropPath = destPath

                // Store as a public link for the shared links UI
                let storedLink = StoredPublicLink(
                    url: link,
                    remote: selectedDestRemote,
                    path: destPath,
                    createdAt: Date(),
                    expiresAt: Calendar.current.date(byAdding: .day, value: 7, to: Date()),
                    isSecureDrop: true,
                    secureDropEntryId: nil
                )
                PublicLinkStorage.shared.saveLink(storedLink)
            } catch {
                print("❌ [SecureDrop] Failed: \(error.localizedDescription)")
            }
        }
    }

    private func loadLinkSharingRemotes() async {
        isLoadingRemotes = true
        var sharingRemotes: [String] = []
        var sharingRemoteObjects: [Remote] = []

        for remote in rcloneManager.remotes {
            guard let name = remote.name else { continue }
            // Sharing into locked storage would browse and write it.
            if ESLockdown.isLocked(name) { continue }
            if await rcloneManager.supportsLinkSharingAsync(remoteName: name) {
                sharingRemotes.append(name)
                sharingRemoteObjects.append(remote)
            }
        }

        linkSharingRemotes = sharingRemotes
        linkSharingRemoteObjects = sharingRemoteObjects
        if selectedDestRemote.isEmpty {
            // Restore last-used destination if it's still available
            let savedRemote = SharedData.lastSecureDropRemote
            if let saved = savedRemote, sharingRemotes.contains(saved) {
                selectedDestRemote = saved
                destRemoteName = saved
                destLocationType = .remote(name: saved)
                destPath = SharedData.lastSecureDropPath ?? ""
            } else if let first = sharingRemotes.first {
                selectedDestRemote = first
                destRemoteName = first
                destLocationType = .remote(name: first)
            }
        }
        isLoadingRemotes = false
    }

    private func copyToClipboard(_ text: String) {
        #if os(macOS)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        #elseif os(iOS)
        UIPasteboard.general.string = text
        #endif
    }

    private func iconForFile(_ name: String) -> String {
        let ext = (name as NSString).pathExtension.lowercased()
        switch ext {
        case "jpg", "jpeg", "png", "gif", "bmp", "tiff", "webp", "heic", "svg":
            return "photo"
        case "mp4", "mov", "m4v", "mkv", "avi", "wmv":
            return "film"
        case "mp3", "m4a", "flac", "wav", "aac", "ogg":
            return "music.note"
        case "pdf":
            return "doc.richtext"
        case "zip", "tar", "gz", "7z", "rar":
            return "doc.zipper"
        default:
            return "doc"
        }
    }
}
#endif
