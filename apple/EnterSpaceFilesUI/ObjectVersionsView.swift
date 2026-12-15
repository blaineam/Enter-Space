//
//  ObjectVersionsView.swift
//  EnterSpaceFilesUI
//
//  The "Version History" Files action: the old versions the storage service
//  itself keeps for a file (S3 and compatible, Backblaze B2), with restore.
//  FileProvider has no API for a provider to feed the system's version
//  browser, so this is where those versions are reachable.
//

import SwiftUI

struct ObjectVersionsView: View {
    let remoteName: String
    let filePath: String
    let fileName: String
    let onDismiss: () -> Void

    private enum Phase {
        case loading
        case unsupported
        case loaded([FileProviderVersioning.ObjectVersion])
        case failed(String)
    }

    @State private var phase: Phase = .loading
    @State private var pendingRestore: FileProviderVersioning.ObjectVersion?
    @State private var restoring = false

    var body: some View {
        NavigationStack {
            content
                .navigationTitle(fileName)
                .navigationBarTitleDisplayModeIfAvailable()
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Done", action: onDismiss)
                    }
                }
        }
        .task { await load() }
        .confirmationDialog("Restore this version?", isPresented: Binding(get: { pendingRestore != nil }, set: { if !$0 { pendingRestore = nil } }), titleVisibility: .visible, presenting: pendingRestore) { version in
            Button("Restore") { Task { await restore(version) } }
            Button("Cancel", role: .cancel) {}
        } message: { version in
            Text("The current version is kept in the history. \(Self.title(of: version)) becomes the current file.")
        }
        .disabled(restoring)
    }

    @ViewBuilder
    private var content: some View {
        switch phase {
        case .loading:
            ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
        case .unsupported:
            message(String(localized: "This storage service does not keep old versions Enter Space can list."))
        case .failed(let text):
            message(text)
        case .loaded(let versions):
            if versions.filter({ !$0.isCurrent }).isEmpty {
                message(String(localized: "No earlier versions. Turn on versioning for the bucket to keep a history."))
            } else {
                List(versions) { version in
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(Self.title(of: version))
                            Text(ByteCountFormatter.string(fromByteCount: version.size, countStyle: .file))
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        if !version.isCurrent {
                            Button("Restore") { pendingRestore = version }
                                .buttonStyle(.bordered)
                        }
                    }
                }
            }
        }
    }

    private func message(_ text: String) -> some View {
        Text(verbatim: text)
            .multilineTextAlignment(.center)
            .foregroundStyle(.secondary)
            .padding()
            .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private static func title(of version: FileProviderVersioning.ObjectVersion) -> String {
        guard let date = version.versionDate else { return String(localized: "Current version") }
        return date.formatted(date: .abbreviated, time: .standard)
    }

    private func load() async {
        let remote = remoteName, path = filePath
        let result: Phase = await Task.detached {
            guard DirectRcloneInterface.shared.historySupport(remote: remote) == .objectVersions else { return .unsupported }
            do {
                return .loaded(try DirectRcloneInterface.shared.listObjectVersionsSync(remote: remote, path: path))
            } catch {
                return .failed(error.localizedDescription)
            }
        }.value
        phase = result
    }

    private func restore(_ version: FileProviderVersioning.ObjectVersion) async {
        restoring = true
        let remote = remoteName, path = filePath
        let error: String? = await Task.detached {
            do {
                try DirectRcloneInterface.shared.restoreObjectVersionSync(remote: remote, path: path, version: version)
                return nil
            } catch {
                return error.localizedDescription
            }
        }.value
        restoring = false
        if let error { phase = .failed(error) } else { onDismiss() }
    }
}

private extension View {
    @ViewBuilder
    func navigationBarTitleDisplayModeIfAvailable() -> some View {
        #if os(iOS)
        self.navigationBarTitleDisplayMode(.inline)
        #else
        self
        #endif
    }
}
