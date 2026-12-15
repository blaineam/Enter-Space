//
//  SSHKeyFileOptionView.swift
//  EnterSpace
//
//  Custom renderer for rclone option fields named "key_file" (SFTP, SSH-based
//  S3, etc). Lets the user pick from SSHKeyManager.shared.keys instead of
//  hand-typing a path, and falls back to manual entry for keys stored outside
//  the app. On selection the chosen key is materialized to disk via
//  SSHKeyManager.materializeKeyToTempFile and the resulting URL is written
//  into the rclone params dictionary as a string path.
//
//  Wired in: StringOptionView routes options whose name matches
//  `sshKeyFileOptionNames` (currently {"key_file"}) to this view.
//

import SwiftUI
import os.log

private let logger = os.Logger(subsystem: "com.blainemiller.ReSpace", category: "SSHKeyFileOptionView")

struct SSHKeyFileOptionView: View {
    let optionName: String
    let placeholder: String
    @Binding var text: String
    /// Called whenever the resolved file path changes — caller forwards into the params dict.
    let onChange: (String) -> Void

    @StateObject private var keyManager = SSHKeyManager.shared

    @State private var selection: Selection = .filePath
    @State private var passphrasePromptKey: SSHKey?
    @State private var passphraseInput: String = ""
    @State private var passphraseError: String?
    @State private var lastError: String?

    enum Selection: Hashable {
        case filePath                  // free-form file path (existing behavior)
        case managedKey(UUID)          // pick a key from SSHKeyManager
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(optionName)

                Picker("", selection: $selection) {
                    Text("Use file path…").tag(Selection.filePath)
                    if !keyManager.keys.isEmpty {
                        Section("App Keys") {
                            ForEach(keyManager.keys) { key in
                                Text(key.name).tag(Selection.managedKey(key.id))
                            }
                        }
                    }
                }
                .pickerStyle(.menu)
                .labelsHidden()
            }

            switch selection {
            case .filePath:
                StandardTextField(placeholder, text: $text)
                    .onChange(of: text) { _, new in onChange(new) }
            case .managedKey(let id):
                if let key = keyManager.keys.first(where: { $0.id == id }) {
                    keyDetails(for: key)
                }
            }

            if let error = lastError {
                Text(error)
                    .font(.caption)
                    .foregroundColor(.red)
            }
        }
        .sheet(item: $passphrasePromptKey) { key in
            passphraseSheet(for: key)
        }
        .onAppear {
            // If the existing param value already points at a materialized
            // managed-key file, surface that selection in the picker.
            if let id = managedKeyID(forPath: text),
               keyManager.keys.contains(where: { $0.id == id }) {
                selection = .managedKey(id)
            }
        }
    }

    // MARK: - Detail row

    @ViewBuilder
    private func keyDetails(for key: SSHKey) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                Image(systemName: "key.fill")
                    .foregroundColor(.secondary)
                VStack(alignment: .leading, spacing: 2) {
                    Text(key.name)
                        .font(.subheadline)
                    Text("\(key.keyType.displayName) · \(key.fingerprintPreview)")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
                Spacer()
                Button("Use This Key") {
                    materialize(key: key)
                }
                .buttonStyle(.borderless)
            }

            if !text.isEmpty, let resolvedID = managedKeyID(forPath: text), resolvedID == key.id {
                Text("Materialized at: \(text)")
                    .font(.caption2)
                    .foregroundColor(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
        }
    }

    // MARK: - Passphrase sheet

    private func passphraseSheet(for key: SSHKey) -> some View {
        NavigationStack {
            Form {
                Section {
                    SecureField("Passphrase", text: $passphraseInput)
                    if let error = passphraseError {
                        Text(error)
                            .font(.caption)
                            .foregroundColor(.red)
                    }
                } header: {
                    Text("Unlock \(key.name)")
                } footer: {
                    Text("The decrypted key will be written to the app's secure cache so rclone can read it.")
                        .font(.caption)
                }
            }
            .formStyle(.grouped)
            .navigationTitle("Unlock Key")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") {
                        passphraseInput = ""
                        passphraseError = nil
                        passphrasePromptKey = nil
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Unlock") {
                        attemptMaterialize(key: key, passphrase: passphraseInput)
                    }
                    .disabled(passphraseInput.isEmpty)
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 360, minHeight: 200)
        #endif
    }

    // MARK: - Materialize

    private func materialize(key: SSHKey) {
        lastError = nil
        if key.hasPassphrase {
            passphraseInput = ""
            passphraseError = nil
            passphrasePromptKey = key
            return
        }
        attemptMaterialize(key: key, passphrase: nil)
    }

    private func attemptMaterialize(key: SSHKey, passphrase: String?) {
        guard let url = keyManager.materializeKeyToTempFile(key, passphrase: passphrase) else {
            // Either the passphrase was wrong or write failed. We can't tell
            // which from the API surface, so prefer the more useful message
            // when a passphrase was supplied.
            if key.hasPassphrase {
                passphraseError = "Could not unlock key — check the passphrase."
                logger.error("materialize failed for keyed=\(LogRedaction.text(key.id.uuidString), privacy: .public)")
            } else {
                lastError = "Could not write key to temp file."
            }
            return
        }
        text = url.path
        onChange(url.path)
        passphraseInput = ""
        passphraseError = nil
        passphrasePromptKey = nil
        logger.info("materialized key for option=\(LogRedaction.text(optionName), privacy: .public)")
    }

    // MARK: - Path → managed key id mapping

    /// Recognize paths previously written by SSHKeyManager.materializeKeyToTempFile
    /// so a returning user sees the picker reflect their previous selection.
    private func managedKeyID(forPath path: String) -> UUID? {
        let lastComponent = (path as NSString).lastPathComponent
        let stem = (lastComponent as NSString).deletingPathExtension
        return UUID(uuidString: stem)
    }
}
