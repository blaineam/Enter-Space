//
//  SSHKeyManagerView.swift
//  EnterSpace
//
//  Browser + management UI for the shared SSH key store. Add (generate or
//  import) via the toolbar, copy or delete via the row context menu.
//

import SwiftUI
#if canImport(UIKit)
import UIKit
#endif
#if canImport(AppKit)
import AppKit
#endif

struct SSHKeyManagerView: View {
    @StateObject private var manager = SSHKeyManager.shared

    /// Drives the add sheet via .sheet(item:) so the sheet body actually re-evaluates
    /// when the user picks Generate vs. Import. With a separate Bool + enum the
    /// body would capture whichever mode happened to be set on the first open.
    @State private var addSheet: AddMode?

    @State private var pendingDelete: SSHKey?
    @State private var copyConfirmation: String?
    @State private var errorMessage: String?

    enum AddMode: String, Identifiable {
        case generate, importExisting
        var id: String { rawValue }
    }

    var body: some View {
        Group {
            if manager.keys.isEmpty {
                emptyState
            } else {
                List {
                    ForEach(manager.keys) { key in
                        row(for: key)
                    }
                    .onDelete { indexSet in
                        // Map back to actual keys to delete safely.
                        let toDelete = indexSet.map { manager.keys[$0] }
                        for k in toDelete { tryDelete(k) }
                    }
                }
                #if os(macOS)
                .listStyle(.inset(alternatesRowBackgrounds: true))
                #endif
            }
        }
        .navigationTitle("SSH Keys")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .toolbar {
            ToolbarItemGroup(placement: .primaryAction) {
                // Manual iCloud Keychain refresh — replication happens
                // in the background and there's no notification when a
                // remote write lands. Without this the user has to
                // force-quit + relaunch to see keys synced from another
                // device.
                Button {
                    manager.reloadFromKeychain()
                } label: {
                    Label("Refresh from iCloud", systemImage: "arrow.clockwise.icloud")
                }
                .help("Re-read keys from iCloud Keychain")

                Menu {
                    Button {
                        addSheet = .generate
                    } label: {
                        Label("Generate New Key", systemImage: "wand.and.stars")
                    }
                    Button {
                        addSheet = .importExisting
                    } label: {
                        Label("Import Existing Key", systemImage: "square.and.arrow.down")
                    }
                } label: {
                    Label("Add", systemImage: "plus")
                }
            }
        }
        .sheet(item: $addSheet) { mode in
            switch mode {
            case .generate:
                GenerateSSHKeyView { name, type, passphrase, comment in
                    do {
                        _ = try manager.generateKey(
                            name: name,
                            type: type,
                            passphrase: passphrase,
                            comment: comment
                        )
                        addSheet = nil
                    } catch {
                        errorMessage = error.localizedDescription
                    }
                }
            case .importExisting:
                ImportSSHKeyView { name, privateKeyData, publicKeyData, passphrase, comment in
                    do {
                        _ = try manager.importKey(
                            name: name,
                            privateKeyData: privateKeyData,
                            publicKeyData: publicKeyData,
                            passphrase: passphrase,
                            comment: comment
                        )
                        addSheet = nil
                    } catch {
                        errorMessage = error.localizedDescription
                    }
                }
            }
        }
        .confirmationDialog(
            pendingDelete.map { "Delete '\($0.name)'?" } ?? "Delete?",
            isPresented: Binding(
                get: { pendingDelete != nil },
                set: { if !$0 { pendingDelete = nil } }
            ),
            titleVisibility: .visible
        ) {
            Button("Delete", role: .destructive) {
                if let k = pendingDelete { tryDelete(k) }
                pendingDelete = nil
            }
            Button("Cancel", role: .cancel) { pendingDelete = nil }
        } message: {
            Text("This permanently removes the key from this device's Keychain. This cannot be undone.")
        }
        .alert("Error", isPresented: Binding(
            get: { errorMessage != nil },
            set: { if !$0 { errorMessage = nil } }
        )) {
            Button("OK", role: .cancel) { errorMessage = nil }
        } message: {
            Text(errorMessage ?? "")
        }
        .overlay(alignment: .bottom) {
            if let msg = copyConfirmation {
                Text(msg)
                    .font(.subheadline)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .background(.regularMaterial, in: Capsule())
                    .padding(.bottom, 16)
                    .transition(.opacity)
            }
        }
        .animation(.easeInOut(duration: 0.2), value: copyConfirmation)
    }

    // MARK: - Subviews

    private var emptyState: some View {
        ContentUnavailableView {
            Label("No SSH Keys", systemImage: "key.horizontal")
        } description: {
            Text("Generate or import a key to use it for SSH-based remotes and (later) git operations.")
        } actions: {
            HStack {
                Button {
                    addSheet = .generate
                } label: {
                    Label("Generate", systemImage: "wand.and.stars")
                }
                .buttonStyle(.borderedProminent)
                Button {
                    addSheet = .importExisting
                } label: {
                    Label("Import", systemImage: "square.and.arrow.down")
                }
            }
        }
    }

    private func row(for key: SSHKey) -> some View {
        HStack(alignment: .center, spacing: 12) {
            Image(systemName: "key.horizontal.fill")
                .foregroundColor(.accentColor)
                .font(.title3)
                .frame(width: 28)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(key.name)
                        .font(.headline)
                    if key.hasPassphrase {
                        Image(systemName: "lock.fill")
                            .font(.caption)
                            .foregroundColor(.secondary)
                            .help("Encrypted with passphrase")
                    }
                }
                Text("\(key.keyType.displayName) · \(key.fingerprintPreview)")
                    .font(.caption)
                    .foregroundColor(.secondary)
                if let comment = key.comment, !comment.isEmpty {
                    Text(comment)
                        .font(.caption2)
                        .foregroundColor(.secondary)
                }
            }
            Spacer()
            Text(formatted(key.createdDate))
                .font(.caption2)
                .foregroundColor(.secondary)
        }
        .padding(.vertical, 2)
        .contextMenu {
            // Only show public-key actions when the key actually has a
            // public component stored — generated keys without a stored
            // public part would otherwise hand the user an error toast for
            // a button that should never have been clickable.
            if SSHKeyManager.shared.hasPublicKey(key) {
                Button {
                    copyPublicKey(key)
                } label: {
                    Label("Copy Public Key (clipboard)", systemImage: "doc.on.doc")
                }
                Button {
                    savePublicKeyToFile(key)
                } label: {
                    Label("Save Public Key as File…", systemImage: "square.and.arrow.down")
                }
            }
            Button {
                copyPrivateKey(key)
            } label: {
                Label("Copy Private Key (clipboard)", systemImage: "key.fill")
            }
            Button {
                savePrivateKeyToFile(key)
            } label: {
                Label("Save Private Key as File…", systemImage: "square.and.arrow.down.fill")
            }
            Button(role: .destructive) {
                pendingDelete = key
            } label: {
                Label("Delete", systemImage: "trash")
            }
        }
    }

    // MARK: - Actions

    private func tryDelete(_ key: SSHKey) {
        do {
            try manager.deleteKey(key)
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func copyPublicKey(_ key: SSHKey) {
        do {
            let line = try SSHKeyManager.shared.exportPublicKey(key)
            copyToPasteboard(line)
            flashCopyConfirmation("Public key copied")
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    /// Copy the private key to the pasteboard. Passphrase prompt is a TODO —
    /// for now, passphrase-protected keys throw and we show that to the user.
    /// User confirms intent via the explicit menu choice; pasteboard contains
    /// secret material so the surrounding flash copy hint flags it.
    private func copyPrivateKey(_ key: SSHKey) {
        do {
            // TODO: prompt for passphrase when key.hasPassphrase. For now we
            // pass nil and surface "decryptFailed" / "wrongPassphrase".
            let pem = try SSHKeyManager.shared.exportPrivateKey(key, passphrase: nil)
            copyToPasteboard(pem)
            flashCopyConfirmation("Private key copied — handle with care")
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    /// Save the public key as `<name>.pub` via the system save panel.
    private func savePublicKeyToFile(_ key: SSHKey) {
        do {
            let line = try SSHKeyManager.shared.exportPublicKey(key)
            saveTextToFile(text: line, suggestedName: "\(safeFileName(key.name)).pub")
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    /// Save the private key as `<name>` via the system save panel. PEM-only
    /// for now (generated raw-byte keys throw `keyExportNotSupported`).
    private func savePrivateKeyToFile(_ key: SSHKey) {
        do {
            let pem = try SSHKeyManager.shared.exportPrivateKey(key, passphrase: nil)
            saveTextToFile(text: pem, suggestedName: safeFileName(key.name))
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func safeFileName(_ name: String) -> String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_."))
        return name.unicodeScalars
            .map { allowed.contains($0) ? String($0) : "_" }
            .joined()
    }

    /// Cross-platform "save text to a file the user picks". macOS uses
    /// NSSavePanel directly so we get a proper file extension. iOS routes
    /// through a UIDocumentPickerViewController via a temp file.
    private func saveTextToFile(text: String, suggestedName: String) {
        #if canImport(AppKit)
        let panel = NSSavePanel()
        panel.nameFieldStringValue = suggestedName
        panel.canCreateDirectories = true
        panel.begin { response in
            guard response == .OK, let url = panel.url else { return }
            do {
                try text.write(to: url, atomically: true, encoding: .utf8)
                flashCopyConfirmation("Saved \(url.lastPathComponent)")
            } catch {
                errorMessage = error.localizedDescription
            }
        }
        #elseif canImport(UIKit)
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent(suggestedName)
        do {
            try text.write(to: tmp, atomically: true, encoding: .utf8)
            // iOS share sheet — user picks where to save.
            let av = UIActivityViewController(activityItems: [tmp], applicationActivities: nil)
            UIApplication.shared.connectedScenes
                .compactMap { ($0 as? UIWindowScene)?.keyWindow?.rootViewController }
                .first?
                .present(av, animated: true)
            flashCopyConfirmation("Sharing \(suggestedName)…")
        } catch {
            errorMessage = error.localizedDescription
        }
        #endif
    }

    private func copyToPasteboard(_ string: String) {
        #if canImport(UIKit)
        UIPasteboard.general.string = string
        #elseif canImport(AppKit)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(string, forType: .string)
        #endif
    }

    private func flashCopyConfirmation(_ message: String) {
        copyConfirmation = message
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.6) {
            copyConfirmation = nil
        }
    }

    private func formatted(_ date: Date) -> String {
        let f = DateFormatter()
        f.dateStyle = .short
        f.timeStyle = .none
        return f.string(from: date)
    }
}

#Preview {
    NavigationStack {
        SSHKeyManagerView()
    }
}
