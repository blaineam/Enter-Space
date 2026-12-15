//
//  RecoverRemotesBanner.swift
//  Enter Space
//
//  "Remotes from an older copy of your config": shown at the top of Storage
//  when a kept config, a synced copy or an on-disk copy holds remotes the
//  config in use doesn't. The user picks which to put back; the rest are
//  not offered again. See `RcloneConfigHistory`.
//

import SwiftUI

struct RecoverRemotesBanner: View {
    @State private var items: [RcloneConfigHistory.Recoverable] = []
    @State private var showingSheet = false

    var body: some View {
        // A VStack, not a Group: with nothing to show, a Group has no view
        // for `.task` to run on, and the check would never happen.
        VStack(spacing: 0) {
            if !items.isEmpty {
                Button {
                    showingSheet = true
                } label: {
                    HStack(spacing: 10) {
                        Image(systemName: "arrow.uturn.backward.circle.fill")
                            .foregroundStyle(.orange)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(items.count == 1
                                 ? "1 remote is missing from your config"
                                 : "\(items.count) remotes are missing from your config")
                                .font(.subheadline.weight(.semibold))
                            Text("An older copy still has them. Review to restore.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer(minLength: 0)
                        Image(systemName: "chevron.right")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 6)
                    #if os(iOS)
                    .padding(.horizontal, 4)
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .padding(.horizontal, 16)
                    .padding(.vertical, 6)
                    #endif
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .task { await refresh() }
        .onReceive(NotificationCenter.default.publisher(for: .rcloneConfigChanged)) { _ in
            Task { await refresh() }
        }
        .sheet(isPresented: $showingSheet) {
            RecoverRemotesSheet(items: items) {
                Task { await refresh() }
            }
        }
    }

    private func refresh() async {
        let found = await Task.detached(priority: .utility) {
            Rclone.getInstance().recoverableRemotes()
        }.value
        items = found
    }
}

struct RecoverRemotesSheet: View {
    let items: [RcloneConfigHistory.Recoverable]
    let onDone: () -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var selected: Set<String>
    @State private var isRestoring = false
    @State private var failed = false

    init(items: [RcloneConfigHistory.Recoverable], onDone: @escaping () -> Void) {
        self.items = items
        self.onDone = onDone
        _selected = State(initialValue: Set(items.map(\.name)))
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    ForEach(items) { item in
                        Toggle(isOn: Binding(
                            get: { selected.contains(item.name) },
                            set: { if $0 { selected.insert(item.name) } else { selected.remove(item.name) } }
                        )) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(item.name)
                                Text([item.type, "from \(item.source)"].compactMap { $0 }.joined(separator: " · "))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                } footer: {
                    Text("These remotes aren't in the config Enter Space is using, but an older copy of it still has them. Restoring puts them back on all your devices. Ones you leave unticked won't be offered again.")
                }
                if failed {
                    Section {
                        Text("Couldn't save the config. Try again in a moment.")
                            .foregroundStyle(.red)
                    }
                }
            }
            #if os(macOS)
            .formStyle(.grouped)
            #endif
            .navigationTitle("Missing Remotes")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Not Now") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(selected.isEmpty ? "Don't Restore" : "Restore \(selected.count)") { restore() }
                        .disabled(isRestoring)
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 440, minHeight: 360)
        #endif
    }

    private func restore() {
        isRestoring = true
        let chosen = items.filter { selected.contains($0.name) }
        let declined = Set(items.map(\.name)).subtracting(selected)
        Task {
            let ok = chosen.isEmpty ? true : await Task.detached(priority: .userInitiated) {
                Rclone.getInstance().restoreRemotes(chosen)
            }.value
            if !declined.isEmpty { RcloneConfigHistory.dismiss(declined) }
            isRestoring = false
            guard ok else { failed = true; return }
            NotificationCenter.default.post(name: .rcloneConfigChanged, object: nil)
            onDone()
            dismiss()
        }
    }
}
