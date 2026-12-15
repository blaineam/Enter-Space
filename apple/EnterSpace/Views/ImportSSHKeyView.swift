//
//  ImportSSHKeyView.swift
//  EnterSpace
//
//  Sheet for importing an existing OpenSSH/PEM-format SSH key. Two input modes:
//  pick a file from disk (preferred — auto-detects sibling .pub) or paste the
//  text directly. The private key bytes are never shown back to the user when
//  imported from a file.
//

import SwiftUI
import UniformTypeIdentifiers

struct ImportSSHKeyView: View {
    @Environment(\.dismiss) private var dismiss

    enum InputMode: String, CaseIterable, Identifiable {
        case file = "From File"
        case paste = "Paste Text"
        var id: String { rawValue }
    }

    @State private var inputMode: InputMode = .file

    @State private var name: String = ""
    @State private var comment: String = ""
    @State private var passphrase: String = ""

    // File mode state
    @State private var pickedPrivateName: String?
    @State private var pickedPublicName: String?
    @State private var privateKeyData: Data?
    @State private var publicKeyData: Data?

    // Paste mode state
    @State private var privateKeyText: String = ""
    @State private var publicKeyText: String = ""

    /// Which file picker the user just tapped. We keep this as a *latched*
    /// value that only `handlePick(_:)` clears — the SwiftUI fileImporter
    /// binding sets `showingFilePicker = false` BEFORE calling onCompletion,
    /// so if we nilled the kind from the binding closure the dispatch in
    /// `handlePick` would always see nil and silently drop the result. That
    /// was the "I can pick a key but Import stays disabled" symptom.
    private enum PickerKind { case privateKey, publicKey }
    @State private var pickerKind: PickerKind?
    @State private var showingFilePicker = false
    @State private var importError: String?

    /// (name, privateKeyData, publicKeyData?, passphrase, comment)
    let onImport: (String, Data, Data?, String?, String?) -> Void

    /// Whether enough data is present to attempt import.
    private var canSubmit: Bool {
        guard !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return false }
        switch inputMode {
        case .file:
            guard let pk = privateKeyData else { return false }
            return pk.count > 16 && pk.count < 64 * 1024
        case .paste:
            return privateKeyText.count > 16 && privateKeyText.count < 64 * 1024
        }
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    modePicker
                    identitySection
                    keyInputSection
                    passphraseSection
                }
                .padding(20)
            }
            .navigationTitle("Import SSH Key")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Import") { submit() }
                        .disabled(!canSubmit)
                }
            }
            #if os(macOS)
            // Keep the sheet compact — the inner ScrollView handles overflow
            // so the user isn't stuck with a tall window pinned to the
            // screen even when most fields are empty.
            .frame(minWidth: 480, idealWidth: 540, maxWidth: 720,
                   minHeight: 380, idealHeight: 440, maxHeight: 640)
            #endif
            .fileImporter(
                isPresented: $showingFilePicker,
                allowedContentTypes: importableTypes,
                allowsMultipleSelection: false,
                onCompletion: handlePick
            )
            .alert("Import Error", isPresented: .init(get: { importError != nil },
                                                      set: { if !$0 { importError = nil } })) {
                Button("OK") { importError = nil }
            } message: {
                Text(importError ?? "")
            }
        }
    }

    /// Allow picking literally any file — SSH keys have no consistent UTI on macOS
    /// (often no extension at all, or `.pem`/`.key`), and a narrower list was
    /// making the picker silently filter out valid keys.
    private var importableTypes: [UTType] {
        [.item, .data, .text, .plainText]
    }

    // MARK: - Sections

    private var modePicker: some View {
        Picker("", selection: $inputMode) {
            ForEach(InputMode.allCases) { mode in
                Text(mode.rawValue).tag(mode)
            }
        }
        .pickerStyle(.segmented)
    }

    private var identitySection: some View {
        VStack(alignment: .leading, spacing: 8) {
            sectionTitle("Identity")
            TextField("Name (e.g. work-laptop)", text: $name)
                .textFieldStyle(.roundedBorder)
                #if os(iOS)
                .autocapitalization(.none)
                .disableAutocorrection(true)
                #endif
            TextField("Comment (optional, e.g. user@host)", text: $comment)
                .textFieldStyle(.roundedBorder)
                #if os(iOS)
                .autocapitalization(.none)
                .disableAutocorrection(true)
                #endif
        }
    }

    @ViewBuilder
    private var keyInputSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            sectionTitle("Private Key")
            switch inputMode {
            case .file:
                fileModeSection
            case .paste:
                pasteModeSection
            }
        }
    }

    @ViewBuilder
    private var fileModeSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Button {
                    pickerKind = .privateKey
                    showingFilePicker = true
                } label: {
                    Label(pickedPrivateName == nil
                          ? "Choose Private Key File…"
                          : "Replace Private Key File",
                          systemImage: "doc.badge.arrow.up")
                }
                .buttonStyle(.borderedProminent)
                Spacer()
            }

            if let pickedPrivateName {
                HStack(spacing: 8) {
                    Image(systemName: "checkmark.seal.fill").foregroundColor(.green)
                    Text(pickedPrivateName)
                        .font(.system(.callout, design: .monospaced))
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer()
                    if let pk = privateKeyData {
                        Text("\(pk.count) bytes")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                }
                .padding(10)
                .background(Color.secondary.opacity(0.08))
                .cornerRadius(6)
            }

            Text("Key contents are not displayed for security. Pick the file and the importer reads it directly.")
                .font(.caption)
                .foregroundColor(.secondary)

            Divider().padding(.vertical, 4)

            Text("Public Key (optional)")
                .font(.subheadline)
                .foregroundColor(.secondary)

            HStack {
                Button {
                    pickerKind = .publicKey
                    showingFilePicker = true
                } label: {
                    Label(pickedPublicName == nil
                          ? "Choose Public Key File…"
                          : "Replace Public Key File",
                          systemImage: "doc.badge.arrow.up")
                }
                .buttonStyle(.bordered)
                Spacer()
            }

            if let pickedPublicName {
                HStack(spacing: 8) {
                    Image(systemName: "checkmark.seal").foregroundColor(.secondary)
                    Text(pickedPublicName)
                        .font(.system(.callout, design: .monospaced))
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer()
                }
                .padding(10)
                .background(Color.secondary.opacity(0.08))
                .cornerRadius(6)
            } else {
                Text("If you pick the private key first, a sibling .pub file will be loaded automatically.")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
        }
    }

    @ViewBuilder
    private var pasteModeSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Paste the entire private key including BEGIN/END lines.")
                .font(.caption)
                .foregroundColor(.secondary)
            TextEditor(text: $privateKeyText)
                .font(.system(.caption, design: .monospaced))
                .frame(minHeight: 160, maxHeight: 220)
                .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color.secondary.opacity(0.3)))
                #if os(iOS)
                .autocapitalization(.none)
                .disableAutocorrection(true)
                #endif

            Divider().padding(.vertical, 4)

            Text("Public Key (optional)")
                .font(.subheadline)
                .foregroundColor(.secondary)
            TextEditor(text: $publicKeyText)
                .font(.system(.caption, design: .monospaced))
                .frame(minHeight: 80, maxHeight: 120)
                .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color.secondary.opacity(0.3)))
                #if os(iOS)
                .autocapitalization(.none)
                .disableAutocorrection(true)
                #endif
            Text("If omitted, the OpenSSH public-line export later will not have a comment to attach.")
                .font(.caption)
                .foregroundColor(.secondary)
        }
    }

    private var passphraseSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            sectionTitle("Passphrase (if encrypted)")
            SecureField("Leave blank if the key is unencrypted", text: $passphrase)
                .textFieldStyle(.roundedBorder)
        }
    }

    private func sectionTitle(_ s: String) -> some View {
        Text(s)
            .font(.headline)
            .padding(.bottom, 2)
    }

    // MARK: - File pick handlers

    /// Single dispatch for the unified `.fileImporter`. Reads `pickerKind`
    /// (latched by the button taps) and routes to the per-kind handler. We
    /// only clear `pickerKind` AFTER dispatching — clearing it from the
    /// fileImporter's `isPresented` binding fired before this callback ran
    /// and the dispatch saw nil.
    private func handlePick(_ result: Result<[URL], Error>) {
        let kind = pickerKind
        switch kind {
        case .privateKey: handlePrivatePick(result)
        case .publicKey:  handlePublicPick(result)
        case .none:       break
        }
        pickerKind = nil
    }

    private func handlePrivatePick(_ result: Result<[URL], Error>) {
        guard case .success(let urls) = result, let url = urls.first else { return }
        let didStart = url.startAccessingSecurityScopedResource()
        defer { if didStart { url.stopAccessingSecurityScopedResource() } }
        do {
            let data = try Data(contentsOf: url)
            guard let text = String(data: data, encoding: .utf8) else {
                importError = "Couldn't read \(url.lastPathComponent) — does not appear to be a text key file."
                return
            }
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard trimmed.contains("-----BEGIN") && trimmed.contains("PRIVATE KEY") else {
                importError = "\(url.lastPathComponent) doesn't look like an OpenSSH or PEM private key."
                return
            }
            privateKeyData = data
            pickedPrivateName = url.lastPathComponent
            if name.isEmpty {
                name = url.deletingPathExtension().lastPathComponent
            }
            // Auto-load sibling .pub
            let pubURL = url.deletingPathExtension().appendingPathExtension("pub")
            if publicKeyData == nil,
               FileManager.default.fileExists(atPath: pubURL.path),
               let pubData = try? Data(contentsOf: pubURL) {
                publicKeyData = pubData
                pickedPublicName = pubURL.lastPathComponent
                if comment.isEmpty,
                   let pubText = String(data: pubData, encoding: .utf8),
                   let c = extractComment(fromOpenSSHPublicLine: pubText) {
                    comment = c
                }
            }
        } catch {
            importError = "Failed to read \(url.lastPathComponent): \(error.localizedDescription)"
        }
    }

    private func handlePublicPick(_ result: Result<[URL], Error>) {
        guard case .success(let urls) = result, let url = urls.first else { return }
        let didStart = url.startAccessingSecurityScopedResource()
        defer { if didStart { url.stopAccessingSecurityScopedResource() } }
        do {
            let data = try Data(contentsOf: url)
            guard let text = String(data: data, encoding: .utf8) else {
                importError = "Couldn't read \(url.lastPathComponent) — does not appear to be a text key file."
                return
            }
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            let looksLikePublic = trimmed.hasPrefix("ssh-") || trimmed.hasPrefix("ecdsa-") || trimmed.hasPrefix("sk-")
            guard looksLikePublic else {
                importError = "\(url.lastPathComponent) doesn't look like an OpenSSH public-key file."
                return
            }
            publicKeyData = data
            pickedPublicName = url.lastPathComponent
            if comment.isEmpty, let c = extractComment(fromOpenSSHPublicLine: trimmed) {
                comment = c
            }
        } catch {
            importError = "Failed to read \(url.lastPathComponent): \(error.localizedDescription)"
        }
    }

    /// `ssh-ed25519 AAAA... user@host` → "user@host"
    private func extractComment(fromOpenSSHPublicLine line: String) -> String? {
        let parts = line
            .split(separator: "\n").first.map(String.init)?
            .split(separator: " ", omittingEmptySubsequences: true)
            .map(String.init) ?? []
        return parts.count >= 3 ? parts.dropFirst(2).joined(separator: " ") : nil
    }

    private func submit() {
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedComment = comment.trimmingCharacters(in: .whitespacesAndNewlines)
        let pkData: Data
        let pubData: Data?
        switch inputMode {
        case .file:
            guard let d = privateKeyData else { return }
            pkData = d
            pubData = publicKeyData
        case .paste:
            pkData = Data(privateKeyText.utf8)
            let pubText = publicKeyText.trimmingCharacters(in: .whitespacesAndNewlines)
            pubData = pubText.isEmpty ? nil : Data(pubText.utf8)
        }
        onImport(
            trimmedName,
            pkData,
            pubData,
            passphrase.isEmpty ? nil : passphrase,
            trimmedComment.isEmpty ? nil : trimmedComment
        )
    }
}
