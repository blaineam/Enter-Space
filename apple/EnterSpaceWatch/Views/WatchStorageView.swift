//
//  WatchStorageView.swift
//  EnterSpaceWatch
//
//  Storage management: total encrypted footprint, a footprint cap
//  (LRU eviction — items stay in the manifest and re-download on
//  demand), per-item sizes with removal, and clear-all.
//

import SwiftUI

struct WatchStorageView: View {
    @EnvironmentObject private var store: WatchLibraryStore
    @EnvironmentObject private var reveal: WatchHiddenReveal

    private static let capChoices: [(label: String, bytes: Int64)] = [
        ("No Limit", 0),
        ("250 MB", 250_000_000),
        ("500 MB", 500_000_000),
        ("1 GB", 1_000_000_000),
        ("2 GB", 2_000_000_000),
        ("4 GB", 4_000_000_000)
    ]

    /// Downloaded entries, largest first. Hidden-sourced items are excluded
    /// from this list unless the session is revealed — the Storage screen is
    /// a shared surface too, so a hidden item's name must not leak here.
    private var downloadedEntries: [WatchManifestEntry] {
        store.visibleEntries(revealed: reveal.isRevealed)
            .filter { store.isDownloaded(id: $0.id) }
            .sorted { (store.downloadedBytes[$0.id] ?? 0) > (store.downloadedBytes[$1.id] ?? 0) }
    }

    /// "Used" storage IGNORES hidden items' bytes while the session is locked —
    /// hidden media must leave no trace, including in the storage total.
    private var usedBytes: Int64 {
        if reveal.isRevealed { return store.totalBytes }
        let visibleIDs = Set(store.visibleEntries(revealed: false).map { $0.id })
        return store.downloadedBytes
            .filter { visibleIDs.contains($0.key) }
            .reduce(Int64(0)) { $0 + $1.value }
    }

    var body: some View {
        List {
            // NOTE: there is intentionally NO reveal/lock control here. Hidden
            // media is revealed ONLY by the discreet trick on the Home screen
            // (five taps on the footer note) and re-locked by the Home "Lock"
            // button — advertising an unlock button anywhere defeats the point.

            Section {
                HStack {
                    Text("Used")
                    Spacer()
                    Text(byteString(usedBytes))
                        .foregroundStyle(.secondary)
                }
                Picker("Limit", selection: $store.capBytes) {
                    ForEach(Self.capChoices, id: \.bytes) { choice in
                        Text(choice.label).tag(choice.bytes)
                    }
                }
            } footer: {
                Text("With a limit set, the least recently played items are removed first. They stay in your library and re-download when opened.")
            }

            if !downloadedEntries.isEmpty {
                Section("Downloads") {
                    ForEach(downloadedEntries) { entry in
                        HStack {
                            Image(systemName: entry.kind.systemImageName)
                            VStack(alignment: .leading) {
                                Text(entry.name)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                Text(byteString(store.downloadedBytes[entry.id] ?? 0))
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .swipeActions {
                            Button(role: .destructive) {
                                store.removeDownload(id: entry.id)
                            } label: {
                                Label("Remove", systemImage: "trash")
                            }
                        }
                    }
                }

                Section {
                    Button(role: .destructive) {
                        store.removeAllDownloads()
                    } label: {
                        Label("Remove All Downloads", systemImage: "trash")
                    }
                }
            }
        }
        .navigationTitle("Storage")
    }

    private func byteString(_ bytes: Int64) -> String {
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        return formatter.string(fromByteCount: bytes)
    }
}
