//
//  WatchComplicationSettingsView.swift
//  EnterSpaceWatch
//
//  Lets the user pick WHICH synced folder the watch-face image
//  complication flips through (Phase 3). Only folders that hold at least
//  one poster image are offered. Choosing a folder writes the App-Group
//  snapshot and reloads the complication; "None" turns it off.
//

import SwiftUI

struct WatchComplicationSettingsView: View {
    @EnvironmentObject private var store: WatchLibraryStore
    @EnvironmentObject private var reveal: WatchHiddenReveal
    @EnvironmentObject private var complications: WatchComplicationManager

    private var entries: [WatchManifestEntry] {
        store.visibleEntries(revealed: reveal.isRevealed)
    }
    private var rev: Int { store.manifest?.rev ?? 0 }

    var body: some View {
        List {
            Section {
                Button {
                    complications.setSelectedFolder(
                        "", entries: entries, revealedHidden: reveal.isRevealed, rev: rev)
                } label: {
                    HStack {
                        Label("None", systemImage: "nosign")
                        Spacer()
                        if complications.selectedFolderKey.isEmpty {
                            Image(systemName: "checkmark").foregroundStyle(.tint)
                        }
                    }
                }
            } footer: {
                Text("Pick a synced folder to flip through on your watch face. Add the “Synced Photos” complication to a face to see it.")
            }

            if complications.folderOptions.isEmpty {
                Section {
                    Text("No synced folders with images yet.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            } else {
                Section("Folders") {
                    ForEach(complications.folderOptions) { option in
                        Button {
                            complications.setSelectedFolder(
                                option.key, entries: entries,
                                revealedHidden: reveal.isRevealed, rev: rev)
                        } label: {
                            HStack {
                                VStack(alignment: .leading) {
                                    Text(option.title).lineLimit(1)
                                    Text("\(option.imageCount) images")
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                }
                                Spacer()
                                if complications.selectedFolderKey == option.key {
                                    Image(systemName: "checkmark").foregroundStyle(.tint)
                                }
                            }
                        }
                        .accessibilityIdentifier("complication-folder-\(option.key)")
                    }
                }
            }
        }
        .navigationTitle("Watch Face")
        .onAppear {
            complications.refresh(
                entries: entries, revealedHidden: reveal.isRevealed, rev: rev)
        }
    }
}
