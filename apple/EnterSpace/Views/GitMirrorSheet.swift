//
//  GitMirrorSheet.swift
//  EnterSpace
//
//  Setup wizard for a Local Mirror. Surfaces remote:folder, lets the user
//  pick a local destination, lets them choose direction (pull-only / sync-up
//  / bisync), kicks the initial copy, and calls back with the new local URL
//  for the file the editor was trying to open.
//

import SwiftUI
import os.log

#if !FILE_PROVIDER_EXTENSION

private let sheetLogger = os.Logger(subsystem: "com.blainemiller.ReSpace", category: "GitMirrorSheet")

struct GitMirrorSheet: View {

    /// Remote name being mirrored.
    let remoteName: String
    /// Folder on the remote that should be mirrored (typically the parent
    /// folder of the file the user opened).
    let remoteFolder: String
    /// File the user was originally trying to open inside `remoteFolder`. Used
    /// only to compute the path inside the local mirror to hand back.
    let openingRemoteFilePath: String?

    /// Called on success with (mirror, localFileURL). `localFileURL` is nil if
    /// no `openingRemoteFilePath` was supplied.
    let onComplete: (GitMirror, URL?) -> Void

    @Environment(\.dismiss) private var dismiss

    @State private var localDest: URL = GitMirrorManager.defaultLocalDestination(remoteName: "", remoteFolder: "")
    @State private var direction: GitMirror.Direction = .remoteToLocal
    @State private var autoSyncOnSave: Bool = false
    @State private var showingFolderPicker = false
    @State private var inProgress = false
    @State private var errorMessage: String?

    var body: some View {
        #if os(iOS)
        NavigationStack { content }
        #else
        content.frame(minWidth: 520, minHeight: 460)
        #endif
    }

    @ViewBuilder
    private var content: some View {
        VStack(alignment: .leading, spacing: 14) {
            header
            Divider()
            sourceSection
            destSection
            directionSection
            if direction == .localToRemote || direction == .bisync {
                autoSyncToggle
            }
            if let errorMessage {
                Text(errorMessage)
                    .font(.callout)
                    .foregroundColor(.red)
                    .multilineTextAlignment(.leading)
            }
            Spacer()
            footerButtons
        }
        .padding(20)
        .onAppear {
            localDest = GitMirrorManager.defaultLocalDestination(
                remoteName: remoteName,
                remoteFolder: remoteFolder
            )
        }
        .fileImporter(
            isPresented: $showingFolderPicker,
            allowedContentTypes: [.folder],
            allowsMultipleSelection: false
        ) { result in
            switch result {
            case .success(let urls):
                if let url = urls.first {
                    localDest = url
                }
            case .failure(let err):
                errorMessage = String(localized: "Folder pick failed: \(err.localizedDescription)")
            }
        }
        #if os(iOS)
        .navigationTitle("Set Up Local Mirror")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("Cancel") { dismiss() }.disabled(inProgress)
            }
        }
        #endif
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Set Up Local Mirror")
                .font(.title3.weight(.semibold))
            Text("Mirror a remote folder to local storage so you can edit, run git, and sync changes back.")
                .font(.callout)
                .foregroundColor(.secondary)
        }
    }

    private var sourceSection: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Remote source")
                .font(.caption.weight(.semibold))
                .foregroundColor(.secondary)
            Text("\(remoteName):\(remoteFolder.isEmpty ? "/" : remoteFolder)")
                .font(.system(.body, design: .monospaced))
                .lineLimit(2)
                .truncationMode(.middle)
        }
    }

    private var destSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Local destination")
                .font(.caption.weight(.semibold))
                .foregroundColor(.secondary)
            HStack {
                Text(localDest.path)
                    .font(.system(.body, design: .monospaced))
                    .lineLimit(2)
                    .truncationMode(.middle)
                Spacer()
                Button("Choose…") { showingFolderPicker = true }
                    .disabled(inProgress)
            }
        }
    }

    private var directionSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Sync direction")
                .font(.caption.weight(.semibold))
                .foregroundColor(.secondary)
            ForEach(GitMirror.Direction.allCases, id: \.self) { d in
                directionRow(d)
            }
        }
    }

    private func directionRow(_ d: GitMirror.Direction) -> some View {
        let isOn = direction == d
        return Button {
            direction = d
        } label: {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: isOn ? "largecircle.fill.circle" : "circle")
                    .foregroundColor(isOn ? .accentColor : .secondary)
                VStack(alignment: .leading, spacing: 2) {
                    Text(d.displayName).font(.body)
                    Text(directionDescription(d))
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
                Spacer()
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(inProgress)
    }

    private func directionDescription(_ d: GitMirror.Direction) -> String {
        switch d {
        case .remoteToLocal:
            return "Read-only locally. You can edit, but pushes back happen only when you click Sync Up."
        case .localToRemote:
            return "Pushes local changes to the remote (rclone sync). Deletes extra files at remote — risky if anything else writes there."
        case .bisync:
            return "Two-way (rclone bisync). Safest with multiple writers, but the first run does a full --resync."
        }
    }

    private var autoSyncToggle: some View {
        VStack(alignment: .leading, spacing: 6) {
            Toggle("Auto-sync on save", isOn: $autoSyncOnSave).disabled(inProgress)
            if autoSyncOnSave {
                Text("Only enable if no other device is editing this remote — silent overwrite risk.")
                    .font(.caption)
                    .foregroundColor(.orange)
            }
        }
    }

    private var footerButtons: some View {
        HStack {
            #if os(macOS)
            Button("Cancel") { dismiss() }.disabled(inProgress)
            #endif
            Spacer()
            Button(action: setUp) {
                if inProgress {
                    HStack(spacing: 6) {
                        ProgressView().controlSize(.small)
                        Text(direction == .bisync ? "Initial bisync resync…" : "Copying down…")
                    }
                } else {
                    Text("Set Up Mirror")
                }
            }
            .keyboardShortcut(.defaultAction)
            .buttonStyle(.borderedProminent)
            .disabled(inProgress)
        }
    }

    private func setUp() {
        inProgress = true
        errorMessage = nil
        let dest = localDest
        Task {
            do {
                let mirror = try await GitMirrorManager.shared.setupNew(
                    remoteName: remoteName,
                    remoteFolder: remoteFolder,
                    localDest: dest,
                    direction: direction,
                    autoSyncOnSave: autoSyncOnSave
                )
                // For bisync, also kick the initial --resync on top of the copy
                // so subsequent calls are normal bisync runs.
                if direction == .bisync {
                    do {
                        try await GitMirrorManager.shared.bisync(mirror, resync: true)
                    } catch {
                        sheetLogger.error("initial bisync resync failed: \(LogRedaction.text(error.localizedDescription), privacy: .public)")
                    }
                }

                let localFileURL = openingRemoteFilePath.map { remoteFilePath -> URL in
                    let folderTrim: String = {
                        var s = mirror.normalisedRemoteFolder
                        if !s.isEmpty { s += "/" }
                        return s
                    }()
                    var rel = remoteFilePath
                    while rel.hasPrefix("/") { rel.removeFirst() }
                    if !folderTrim.isEmpty, rel.hasPrefix(folderTrim) {
                        rel = String(rel.dropFirst(folderTrim.count))
                    }
                    return mirror.localFolderURL.appendingPathComponent(rel)
                }

                await MainActor.run {
                    inProgress = false
                    onComplete(mirror, localFileURL)
                    dismiss()
                }
            } catch {
                await MainActor.run {
                    inProgress = false
                    errorMessage = error.localizedDescription
                }
            }
        }
    }
}

#endif // !FILE_PROVIDER_EXTENSION
