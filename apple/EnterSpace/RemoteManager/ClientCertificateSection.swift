//
//  ClientCertificateSection.swift
//  EnterSpace
//
//  "Client Certificate (mTLS)" block of the Edit Remote screen, plus the sheet
//  that imports an identity (PEM cert + key, or a PKCS#12 bundle). The section
//  only edits a `ClientCertificateChoice`; `ClientCertificateApply` writes it
//  into the remote's config when the user taps Save.
//

import SwiftUI
import UniformTypeIdentifiers

// MARK: - Choice + apply

enum ClientCertificateChoice: Equatable {
    /// Leave the config exactly as it is (also used for options set outside the app).
    case unchanged
    case none
    case managed(UUID)
}

/// The slice of the config engine this feature needs. `RcloneRemoteConfigStore`
/// is the real one; tests substitute a recording fake so nothing reaches the
/// user's rclone.conf, Keychain or iCloud.
@MainActor
protocol RemoteConfigStore {
    var remoteList: [(name: String, type: String)] { get }
    func config(of name: String) async throws -> [String: String]
    func update(_ name: String, parameters: [String: Any]) async throws
    func removeKeys(_ name: String, keys: [String]) async throws
    func obscure(_ clear: String) async throws -> String
}

@MainActor
struct RcloneRemoteConfigStore: RemoteConfigStore {
    let rcloneManager: RcloneManager

    var remoteList: [(name: String, type: String)] {
        rcloneManager.remotes.compactMap { r in r.name.map { ($0, r.type) } }
    }
    func config(of name: String) async throws -> [String: String] {
        try await rcloneManager.getRemoteConfig(name: name)
    }
    func update(_ name: String, parameters: [String: Any]) async throws {
        try await rcloneManager.updateRemoteConfigDirect(name: name, parameters: parameters)
    }
    func removeKeys(_ name: String, keys: [String]) async throws {
        try await rcloneManager.deleteRemoteConfigKeys(name: name, keys: keys)
    }

    private struct ObscureResult: Decodable { let obscured: String }

    /// rclone stores `client_pass` obscured; ask the engine to do it.
    func obscure(_ clear: String) async throws -> String {
        let body = try JSONSerialization.data(withJSONObject: ["clear": clear])
        guard let out = try await Rclone.getInstance().requestAsync(
            queryString: "core/obscure", jsonData: body, timeout: 15, decodeAs: ObscureResult.self) else {
            throw ClientCertificateError.writeFailed("could not obscure passphrase")
        }
        return out.obscured
    }
}

enum ClientCertificateApply {

    /// Config keys this feature owns for a remote of `remoteType`.
    static func ownedKeys(remoteType: String) -> [String] {
        let k = ClientCertificateLogic.optionKeys(remoteType: remoteType)
        return [k.cert, k.key, k.pass, k.ca]
    }

    /// Initial choice for a loaded remote config.
    @MainActor
    static func initialChoice(remoteType: String, config: [String: String],
                              manager: ClientCertificateManager? = nil) -> ClientCertificateChoice {
        let manager = manager ?? ClientCertificateManager.shared
        let k = ClientCertificateLogic.optionKeys(remoteType: remoteType)
        guard let path = config[k.cert], !path.isEmpty else { return .none }
        if let id = ClientCertificateLogic.managedID(fromPath: path),
           manager.certificates.contains(where: { $0.id == id }) {
            return .managed(id)
        }
        return .unchanged   // set by hand / by another device we can't see yet
    }

    @MainActor
    static func apply(_ choice: ClientCertificateChoice, remoteName: String, remoteType: String,
                      rcloneManager: RcloneManager) async throws {
        try await apply(choice, remoteName: remoteName, remoteType: remoteType,
                        store: RcloneRemoteConfigStore(rcloneManager: rcloneManager))
    }

    /// Persist `choice` into `name`'s config. Throws on failure; call after the
    /// regular config update so these keys are not clobbered.
    @MainActor
    static func apply(_ choice: ClientCertificateChoice, remoteName: String, remoteType: String,
                      store: RemoteConfigStore, manager: ClientCertificateManager? = nil) async throws {
        let manager = manager ?? ClientCertificateManager.shared
        let k = ClientCertificateLogic.optionKeys(remoteType: remoteType)
        switch choice {
        case .unchanged:
            return
        case .none:
            // Nothing to clear on a remote that never had a certificate.
            let existing = (try? await store.config(of: remoteName)) ?? [:]
            let present = ownedKeys(remoteType: remoteType).filter { existing[$0] != nil }
            if !present.isEmpty {
                try await store.removeKeys(remoteName, keys: present)
            }
        case .managed(let id):
            guard let cert = manager.certificates.first(where: { $0.id == id }) else {
                throw ClientCertificateError.keychainFailed(errSecItemNotFound)
            }
            let paths = try manager.materialize(cert)
            var set: [String: Any] = [k.cert: paths.cert, k.key: paths.key]
            var remove: [String] = []
            if let ca = paths.ca { set[k.ca] = ca } else { remove.append(k.ca) }
            if let pass = manager.keyPassphrase(for: cert) {
                set[k.pass] = try await store.obscure(pass)
            } else {
                remove.append(k.pass)
            }
            try await store.update(remoteName, parameters: set)
            // Only keys that are actually there need removing.
            let existing = (try? await store.config(of: remoteName)) ?? [:]
            let stale = remove.filter { existing[$0] != nil }
            if !stale.isEmpty { try await store.removeKeys(remoteName, keys: stale) }
        }
    }
}

// MARK: - Section

struct ClientCertificateSection: View {
    let remoteType: String
    @Binding var choice: ClientCertificateChoice

    @ObservedObject private var manager = ClientCertificateManager.shared
    @State private var showingImport = false

    private var selectionBinding: Binding<String> {
        Binding(
            get: {
                switch choice {
                case .unchanged: return "unchanged"
                case .none: return "none"
                case .managed(let id): return id.uuidString
                }
            },
            set: { value in
                switch value {
                case "unchanged": choice = .unchanged
                case "none": choice = .none
                default: if let id = UUID(uuidString: value) { choice = .managed(id) }
                }
            })
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Client Certificate (mTLS)").font(.title)

            Text("Present a client certificate when connecting, for servers that require mutual TLS. The same options rclone calls client_cert, client_key and ca_cert.")
                .font(.caption)
                .foregroundColor(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            HStack {
                Picker("Certificate", selection: selectionBinding) {
                    Text("None").tag("none")
                    if choice == .unchanged {
                        Text("Custom (set outside the app)").tag("unchanged")
                    }
                    ForEach(manager.certificates) { cert in
                        Text(cert.name).tag(cert.id.uuidString)
                    }
                }
                Spacer()
                Button("Import…") { showingImport = true }
            }

            if case .managed(let id) = choice, let cert = manager.certificates.first(where: { $0.id == id }) {
                HStack(spacing: 8) {
                    Image(systemName: "lock.shield.fill").foregroundColor(.secondary)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(cert.subject).font(.subheadline)
                        Text(cert.hasCABundle ? "With custom CA bundle" : "System trust store")
                            .font(.caption).foregroundColor(.secondary)
                        ClientCertificateExpiryLabel(notAfter: cert.notAfter)
                    }
                }
            }
        }
        .sheet(isPresented: $showingImport) {
            ImportClientCertificateView { cert in choice = .managed(cert.id) }
        }
    }
}

// MARK: - Import sheet

struct ImportClientCertificateView: View {
    @Environment(\.dismiss) private var dismiss

    enum Mode: String, CaseIterable, Identifiable {
        case pem = "PEM Files"
        case p12 = "PKCS#12"
        var id: String { rawValue }
    }
    private enum Picker_ { case cert, key, p12, ca }

    let onImported: (ClientCertificate) -> Void

    @State private var mode: Mode = .pem
    @State private var name = ""
    @State private var certPEM: String?
    @State private var certFile: String?
    @State private var keyPEM: String?
    @State private var keyFile: String?
    @State private var p12Data: Data?
    @State private var p12File: String?
    @State private var caPEM: String?
    @State private var caFile: String?
    @State private var passphrase = ""
    @State private var picking: Picker_?
    @State private var showingPicker = false
    @State private var errorText: String?

    private var canImport: Bool {
        guard !name.trimmingCharacters(in: .whitespaces).isEmpty else { return false }
        switch mode {
        case .pem: return certPEM != nil && (keyPEM != nil || (certPEM ?? "").contains("PRIVATE KEY"))
        case .p12: return p12Data != nil
        }
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Name", text: $name)
                    Picker("Format", selection: $mode) {
                        ForEach(Mode.allCases) { Text($0.rawValue).tag($0) }
                    }
                    .pickerStyle(.segmented)
                }

                Section {
                    switch mode {
                    case .pem:
                        pickRow("Certificate (.pem, .crt)", file: certFile) { pick(.cert) }
                        pickRow("Private key (.key, .pem)", file: keyFile) { pick(.key) }
                        SecureField("Key passphrase (if encrypted)", text: $passphrase)
                    case .p12:
                        pickRow("Bundle (.p12, .pfx)", file: p12File) { pick(.p12) }
                        SecureField("Bundle passphrase", text: $passphrase)
                    }
                } footer: {
                    Text("The private key is stored in your Keychain and never shown again.")
                }

                Section {
                    pickRow("CA certificate (optional)", file: caFile) { pick(.ca) }
                } footer: {
                    Text("Only needed when the server uses a private certificate authority.")
                }

                if let errorText {
                    Section { Text(errorText).foregroundColor(.red).font(.caption) }
                }
            }
            .formStyle(.grouped)
            .navigationTitle("Import Certificate")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Import") { performImport() }.disabled(!canImport)
                }
            }
            .fileImporter(isPresented: $showingPicker, allowedContentTypes: [.item, .data, .text],
                          allowsMultipleSelection: false, onCompletion: handlePick)
        }
        #if os(macOS)
        .frame(minWidth: 460, minHeight: 440)
        #endif
    }

    private func pickRow(_ title: String, file: String?, action: @escaping () -> Void) -> some View {
        HStack {
            Text(title)
            Spacer()
            Button(file ?? "Choose…", action: action).buttonStyle(.borderless)
        }
    }

    private func pick(_ kind: Picker_) {
        picking = kind
        showingPicker = true
    }

    private func handlePick(_ result: Result<[URL], Error>) {
        let kind = picking
        defer { picking = nil }
        guard case .success(let urls) = result, let url = urls.first, let kind else { return }
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        guard let data = try? Data(contentsOf: url), data.count < 1_000_000 else {
            errorText = ClientCertificateError.unreadable.localizedDescription
            return
        }
        errorText = nil
        let text = String(data: data, encoding: .utf8)
        if name.isEmpty { name = url.deletingPathExtension().lastPathComponent }
        switch kind {
        case .cert: certPEM = text; certFile = url.lastPathComponent
        case .key: keyPEM = text; keyFile = url.lastPathComponent
        case .p12: p12Data = data; p12File = url.lastPathComponent
        case .ca: caPEM = text; caFile = url.lastPathComponent
        }
    }

    private func performImport() {
        do {
            let mgr = ClientCertificateManager.shared
            let trimmed = name.trimmingCharacters(in: .whitespaces)
            let cert: ClientCertificate
            switch mode {
            case .pem:
                cert = try mgr.importPEM(name: trimmed, certPEM: certPEM ?? "", keyPEM: keyPEM ?? (certPEM ?? ""),
                                         keyPassphrase: passphrase, caPEM: caPEM)
            case .p12:
                cert = try mgr.importPKCS12(name: trimmed, data: p12Data ?? Data(), passphrase: passphrase, caPEM: caPEM)
            }
            onImported(cert)
            dismiss()
        } catch {
            errorText = error.localizedDescription
        }
    }
}
