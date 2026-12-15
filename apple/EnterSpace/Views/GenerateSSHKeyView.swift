//
//  GenerateSSHKeyView.swift
//  EnterSpace
//
//  Sheet for creating a brand-new SSH key. Calls back with the user's choices;
//  the parent view performs the actual generation through SSHKeyManager.
//

import SwiftUI

struct GenerateSSHKeyView: View {
    @Environment(\.dismiss) private var dismiss

    @State private var name: String = ""
    @State private var keyType: SSHKeyType = .ed25519
    @State private var passphrase: String = ""
    @State private var passphraseConfirm: String = ""
    @State private var comment: String = ""

    /// (name, type, passphrase, comment)
    let onGenerate: (String, SSHKeyType, String?, String?) -> Void

    private var passphraseMatches: Bool {
        passphrase == passphraseConfirm
    }

    private var canSubmit: Bool {
        !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && passphraseMatches
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("Identity") {
                    TextField("Name (e.g. github-personal)", text: $name)
                        #if os(iOS)
                        .autocapitalization(.none)
                        .disableAutocorrection(true)
                        #endif
                    TextField("Comment (optional, e.g. user@host)", text: $comment)
                        #if os(iOS)
                        .autocapitalization(.none)
                        .disableAutocorrection(true)
                        #endif
                }

                Section("Algorithm") {
                    Picker("Key Type", selection: $keyType) {
                        ForEach(SSHKeyType.allCases) { t in
                            Text(t.displayName).tag(t)
                        }
                    }
                    if keyType != .ed25519 {
                        Text("Note: OpenSSH public-key export for \(keyType.displayName) is not yet implemented in this build. The key will be generated and stored, but copying its public key will report an error until that lands.")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                }

                Section {
                    SecureField("Passphrase (optional)", text: $passphrase)
                    SecureField("Confirm Passphrase", text: $passphraseConfirm)
                    if !passphrase.isEmpty && !passphraseMatches {
                        Text("Passphrases do not match.")
                            .font(.caption)
                            .foregroundColor(.red)
                    }
                } header: {
                    Text("Encryption")
                } footer: {
                    Text("Passphrases never leave the device. We use them to AES-GCM encrypt the private key bytes before storing in the Keychain.")
                }
            }
            .navigationTitle("Generate SSH Key")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Generate") {
                        onGenerate(
                            name.trimmingCharacters(in: .whitespacesAndNewlines),
                            keyType,
                            passphrase.isEmpty ? nil : passphrase,
                            comment.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : comment
                        )
                    }
                    .disabled(!canSubmit)
                }
            }
            #if os(macOS)
            .frame(minWidth: 460, minHeight: 420)
            #endif
        }
    }
}

#Preview {
    GenerateSSHKeyView { _, _, _, _ in }
}
