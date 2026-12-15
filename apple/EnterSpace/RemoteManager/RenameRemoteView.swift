//
//  RenameRemoteView.swift
//  Enter Space
//
//  Created by Blaine Miller on 1/21/26.
//

import SwiftUI

/// Target for opening Rename Remote window on macOS
struct RenameRemoteTarget: Hashable, Codable {
    let remoteName: String
}

/// View for renaming a remote - used as sheet on iOS, window on macOS
struct RenameRemoteView: View {
    /// The actual remote name in rclone.conf (may include device prefix)
    let currentName: String
    let onRename: (String) -> Void
    let onCancel: () -> Void

    @State private var newName: String = ""
    @State private var isRenaming = false
    @State private var errorMessage: String?
    @EnvironmentObject private var rcloneManager: RcloneManager

    /// The user-visible display name (device prefix stripped)
    private var currentDisplayName: String {
        DeviceIdentifier.displayName(for: currentName)
    }

    /// Whether this remote has a device prefix that should be preserved
    private var isDeviceSpecificRemote: Bool {
        DeviceIdentifier.isDeviceSpecificRemote(currentName)
    }

    var body: some View {
        RemoteLockdownGate(remote: currentName) {
            unlockedBody
        }
    }

    @ViewBuilder
    private var unlockedBody: some View {
        #if os(macOS)
        VStack(alignment: .leading, spacing: 16) {
            // Text field section
            VStack(alignment: .leading, spacing: 8) {
                Text("New Name")
                    .font(.headline)

                TextField("", text: $newName, prompt: Text("Remote Name").foregroundColor(.secondary))
                    .textFieldStyle(.roundedBorder)
                    .autocorrectionDisabled()

                Text("Remote names must be unique and cannot contain colons, slashes, or line breaks.")
                    .font(.caption)
                    .foregroundColor(.secondary)

                if let error = errorMessage {
                    Text(error)
                        .foregroundColor(.red)
                        .font(.caption)
                }
            }

            Text("Current name: \(currentDisplayName)")
                .font(.callout)
                .foregroundColor(.secondary)

            Spacer()
        }
        .padding(20)
        .frame(minWidth: 350, idealWidth: 400, minHeight: 150, idealHeight: 180)
        .navigationTitle("Rename Remote")
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("Cancel") {
                    onCancel()
                }
                .disabled(isRenaming)
            }
            ToolbarItem(placement: .confirmationAction) {
                if isRenaming {
                    ProgressView()
                        .scaleEffect(0.7)
                } else {
                    Button("Rename") {
                        performRename()
                    }
                    .disabled(!isValidName)
                }
            }
        }
        .onAppear {
            newName = currentDisplayName
        }
        #else
        NavigationStack {
            Form {
                Section {
                    TextField("Remote Name", text: $newName)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)

                    if let error = errorMessage {
                        Text(error)
                            .foregroundColor(.red)
                            .font(.caption)
                    }
                } header: {
                    Text("New Name")
                } footer: {
                    Text("Remote names must be unique and cannot contain colons, slashes, or line breaks.")
                }

                Section {
                    Text("Current name: \(currentDisplayName)")
                        .foregroundColor(.secondary)
                }
            }
            .navigationTitle("Rename Remote")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") {
                        onCancel()
                    }
                    .disabled(isRenaming)
                }
                ToolbarItem(placement: .confirmationAction) {
                    if isRenaming {
                        ProgressView()
                    } else {
                        Button("Rename") {
                            performRename()
                        }
                        .disabled(!isValidName)
                    }
                }
            }
            .onAppear {
                newName = currentDisplayName
            }
            .interactiveDismissDisabled(isRenaming)
        }
        #endif
    }

    private var isValidName: Bool {
        let trimmed = newName.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return false }
        guard trimmed != currentDisplayName else { return false }

        // Check for invalid characters. rclone permits spaces inside a remote name
        // (leading/trailing spaces are already stripped by `trimmed`), but the
        // separator/path characters below would corrupt the config and references.
        let invalidChars = CharacterSet.newlines.union(CharacterSet(charactersIn: ":/\\"))
        guard trimmed.rangeOfCharacter(from: invalidChars) == nil else { return false }

        // Check if name already exists (compare display names to avoid conflicts)
        let existingDisplayNames = rcloneManager.remotes.compactMap { $0.displayName }
        guard !existingDisplayNames.contains(trimmed) else { return false }

        return true
    }

    private func performRename() {
        let trimmed = newName.trimmingCharacters(in: .whitespaces)
        errorMessage = nil
        isRenaming = true

        // If the original remote had a device prefix, preserve it with the new name
        let actualNewName: String
        if isDeviceSpecificRemote {
            actualNewName = DeviceIdentifier.shared.addPrefix(to: trimmed)
        } else {
            actualNewName = trimmed
        }

        print("🔄 [RenameRemoteView] Starting rename from '\(currentName)' to '\(actualNewName)' (display: '\(trimmed)')")

        Task {
            do {
                try await rcloneManager.renameRemote(from: currentName, to: actualNewName)
                print("✅ [RenameRemoteView] Rename successful")
                await MainActor.run {
                    #if os(macOS)
                    // Edits the live FSKit volume in place: the old remote is
                    // removed from the bridge and the new one added, which bumps
                    // the remote-set generation the module keys its root names
                    // on, so the folder shows the new display name at once.
                    FSKitMountManager.shared.reconcile()
                    #endif
                    isRenaming = false
                    onRename(actualNewName)
                }
            } catch {
                print("❌ [RenameRemoteView] Rename failed: \(error)")
                await MainActor.run {
                    isRenaming = false
                    errorMessage = error.localizedDescription
                }
            }
        }
    }
}

/// Window wrapper for macOS
#if os(macOS)
struct RenameRemoteWindow: View {
    let target: RenameRemoteTarget
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var rcloneManager: RcloneManager

    var body: some View {
        RenameRemoteView(
            currentName: target.remoteName,
            onRename: { _ in
                dismiss()
            },
            onCancel: {
                dismiss()
            }
        )
        .environmentObject(rcloneManager)
    }
}
#endif
