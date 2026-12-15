//
//  WatchSyncPromptView.swift
//  Enter Space
//
//  build-854 #3: the media-type PROMPT shown when the user taps
//  "Sync to Watch" on a folder. Before this, "Sync to Watch" silently
//  synced every media kind recursively; the user must now choose which
//  media types (photos / videos / audio / all) and whether to recurse
//  into subfolders, then the engine transcodes/optimizes only those.
//
//  The watch pipeline is media-only by design (it downscales photos →
//  HEIC, video → HEVC, audio → AAC for watch-sized playback); plain
//  documents are not part of it, so the prompt offers the three media
//  kinds plus an "All media" shortcut. The chosen filters flow straight
//  into WatchSyncManager.syncToWatch(...).
//

import SwiftUI

/// Identifies the folder a Sync-to-Watch prompt is being shown for.
struct WatchSyncPromptTarget: Identifiable, Equatable {
    let id = UUID()
    let remote: String
    let path: String
    let folderName: String
}

extension View {
    /// Cross-platform entry point for the Sync-to-Watch prompt. On iOS it
    /// attaches `WatchSyncPromptModifier`; on macOS/tvOS (where the watch
    /// pipeline doesn't exist) it's a no-op so callers in shared views
    /// compile on every platform without their own `#if os(iOS)`.
    @ViewBuilder
    func watchSyncPromptIfAvailable(target: Binding<WatchSyncPromptTarget?>) -> some View {
        #if os(iOS)
        modifier(WatchSyncPromptModifier(target: target))
        #else
        self
        #endif
    }
}

#if os(iOS)
/// Attaches the Sync-to-Watch media-type prompt sheet to any view.
struct WatchSyncPromptModifier: ViewModifier {
    @Binding var target: WatchSyncPromptTarget?

    func body(content: Content) -> some View {
        content.sheet(item: $target) { current in
            WatchSyncPromptView(target: current) { target = nil }
        }
    }
}

/// The media-type chooser. "Start Syncing" creates the watch selection
/// with the picked filters (which kicks off the pin + transcode pipeline).
struct WatchSyncPromptView: View {
    let target: WatchSyncPromptTarget
    let onDismiss: () -> Void

    @State private var syncPhotos = true
    @State private var syncVideos = true
    @State private var syncAudio = true
    @State private var includeSubfolders = true
    @State private var quality: WatchSyncQuality = .balanced
    @State private var browseMode: WatchFolderBrowseMode = .flat

    @Environment(\.dismiss) private var dismiss

    private var nothingSelected: Bool {
        !syncPhotos && !syncVideos && !syncAudio
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Text("Choose which media to optimize and sync to your Apple Watch from \u{201C}\(target.folderName)\u{201D}. Selected media is downscaled and re-encoded for the watch, encrypted, and delivered through your private iCloud.")
                        .font(.footnote)
                        .foregroundColor(.secondary)
                }

                Section("Media Types") {
                    Toggle("Photos", isOn: $syncPhotos)
                    Toggle("Videos", isOn: $syncVideos)
                    Toggle("Audio", isOn: $syncAudio)
                    Button("All Media") {
                        syncPhotos = true; syncVideos = true; syncAudio = true
                    }
                    .font(.callout)
                }

                Section("Options") {
                    Toggle("Include Subfolders", isOn: $includeSubfolders)
                    if includeSubfolders {
                        Picker("Watch Browsing", selection: $browseMode) {
                            ForEach(WatchFolderBrowseMode.allCases) { mode in
                                Text(mode.displayName).tag(mode)
                            }
                        }
                        .pickerStyle(.segmented)
                        Text(browseMode == .structured
                             ? "Your watch shows a navigable folder hierarchy."
                             : "Your watch shows every synced item in one flat list/grid.")
                            .font(.caption2)
                            .foregroundColor(.secondary)
                    }
                    Picker("Quality", selection: $quality) {
                        ForEach(WatchSyncQuality.allCases) { tier in
                            Text(tier.displayName).tag(tier)
                        }
                    }
                    .pickerStyle(.segmented)
                }
            }
            .navigationTitle("Sync to Watch")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { finish() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Start Syncing") {
                        WatchSyncManager.traceLogger.notice("➡️ option-pick 'Start Syncing' tapped — remote=\(LogRedaction.text(target.remote), privacy: .public) path=\(LogRedaction.name(target.path), privacy: .public) photos=\(syncPhotos) videos=\(syncVideos) audio=\(syncAudio) subfolders=\(includeSubfolders)")
                        WatchSyncManager.shared.syncToWatch(
                            remote: target.remote,
                            path: target.path,
                            photos: syncPhotos,
                            videos: syncVideos,
                            audio: syncAudio,
                            includeSubfolders: includeSubfolders,
                            quality: quality,
                            browseMode: browseMode
                        )
                        finish()
                    }
                    .disabled(nothingSelected)
                }
            }
        }
    }

    private func finish() {
        dismiss()
        onDismiss()
    }
}
#endif // os(iOS)
