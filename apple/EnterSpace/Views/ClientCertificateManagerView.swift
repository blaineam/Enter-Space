//
//  ClientCertificateManagerView.swift
//  EnterSpace
//
//  Lists the client-certificate (mTLS) identities, shows their expiry, lets
//  the user import new ones and delete old ones. Deleting an identity that
//  remotes still use asks first and names them.
//

import SwiftUI

struct ClientCertificateManagerView: View {
    @ObservedObject private var manager = ClientCertificateManager.shared
    @EnvironmentObject private var rcloneManager: RcloneManager

    @State private var showingImport = false
    @State private var pendingDelete: ClientCertificate?
    @State private var usedBy: [String] = []
    @State private var errorText: String?

    var body: some View {
        List {
            if manager.certificates.isEmpty {
                Section {
                    Text("No client certificates yet. Import one to connect to servers that require mutual TLS.")
                        .font(.callout)
                        .foregroundColor(.secondary)
                }
            }
            ForEach(manager.certificates) { cert in
                ClientCertificateRow(cert: cert)
                    .swipeActions {
                        Button("Delete", role: .destructive) { requestDelete(cert) }
                    }
                    .contextMenu {
                        Button("Delete", role: .destructive) { requestDelete(cert) }
                    }
            }
            Section {
                Button("Refresh from iCloud") { manager.reloadFromKeychain() }
            } footer: {
                Text("Certificates sync between your devices through iCloud Keychain when iCloud sync is on. Choose one for a remote in its Edit screen.")
            }
        }
        .navigationTitle("Client Certificates")
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button("Import…") { showingImport = true }
            }
        }
        .sheet(isPresented: $showingImport) {
            ImportClientCertificateView { _ in }
        }
        .alert("Delete Certificate?", isPresented: .init(get: { pendingDelete != nil },
                                                         set: { if !$0 { pendingDelete = nil } })) {
            Button("Delete", role: .destructive) { confirmDelete() }
            Button("Cancel", role: .cancel) { pendingDelete = nil }
        } message: {
            Text(deleteMessage)
        }
        .alert("Could Not Delete", isPresented: .init(get: { errorText != nil },
                                                      set: { if !$0 { errorText = nil } })) {
            Button("OK") { errorText = nil }
        } message: { Text(errorText ?? "") }
        #if os(macOS)
        .frame(minWidth: 480, minHeight: 360)
        #endif
    }

    private var deleteMessage: String {
        guard let cert = pendingDelete else { return "" }
        if usedBy.isEmpty {
            return String(localized: "“\(cert.name)” will be removed from your Keychain.")
        }
        let names = usedBy.joined(separator: ", ")
        return String(localized: "“\(cert.name)” is used by \(names). Those remotes will stop connecting until you choose another certificate.")
    }

    private func requestDelete(_ cert: ClientCertificate) {
        Task {
            usedBy = await ClientCertificateReconciler.remotesUsing(cert, rcloneManager: rcloneManager)
            pendingDelete = cert
        }
    }

    private func confirmDelete() {
        guard let cert = pendingDelete else { return }
        pendingDelete = nil
        do { try manager.delete(cert) } catch { errorText = error.localizedDescription }
    }
}

struct ClientCertificateRow: View {
    let cert: ClientCertificate

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "lock.shield.fill").foregroundColor(.secondary)
            VStack(alignment: .leading, spacing: 2) {
                Text(cert.name).font(.body)
                Text(cert.subject).font(.caption).foregroundColor(.secondary)
                ClientCertificateExpiryLabel(notAfter: cert.notAfter)
            }
        }
    }
}

struct ClientCertificateExpiryLabel: View {
    let notAfter: Date?

    var body: some View {
        switch ClientCertificateLogic.expiryState(notAfter: notAfter) {
        case .unknown:
            EmptyView()
        case .valid:
            if let notAfter {
                Text("Expires \(notAfter.formatted(date: .abbreviated, time: .omitted))")
                    .font(.caption2).foregroundColor(.secondary)
            }
        case .expiresSoon(let days):
            Text("Expires in \(days) days")
                .font(.caption2).foregroundColor(.orange)
        case .expired:
            Text("Expired — servers will reject it")
                .font(.caption2).foregroundColor(.red)
        }
    }
}
