//
//  SpotlightSettingsSection.swift
//  Enter Space
//
//  The "Spotlight" settings section (iOS + macOS): master content-indexing
//  toggle (default ON), "Names & details only" mode, and per-storage-source
//  toggles. Turning anything off purges the affected items immediately via
//  SpotlightIndexManager.
//
//  Privacy posture (enforced by SpotlightIndexPolicy, not just here):
//  - Hidden files and private (hidden-list) remotes are never indexed and
//    never appear in this section.
//  - Encrypted remotes are listed separately and are OFF by default — each
//    one requires an explicit opt-in, with a warning that opting in makes
//    its file names and details visible in device-wide search.
//

import SwiftUI
#if canImport(CoreSpotlight)
import CoreSpotlight

struct SpotlightSettingsSectionContent: View {
    @State private var indexingEnabled = SpotlightSettings.indexingEnabled
    @State private var namesOnly = SpotlightSettings.namesOnly
    @State private var indexImageContents = SpotlightSettings.indexImageContents
    @State private var disabledSources = SpotlightSettings.disabledSources
    @State private var enabledEncryptedSources = SpotlightSettings.enabledEncryptedSources
    @State private var sources: [SpotlightSource] = []
    @State private var rebuildRequested = false
    @ObservedObject private var rebuildProgress = SpotlightRebuildProgress.shared

    /// Plain (non-encrypted, non-private) sources: opt-OUT toggles.
    private var regularSources: [SpotlightSource] {
        sources.filter { !$0.isEncrypted && !$0.isPrivate }
    }

    /// Encrypted sources: opt-IN toggles, default OFF. Private sources are
    /// never indexed and never listed at all.
    private var encryptedSources: [SpotlightSource] {
        sources.filter { $0.isEncrypted && !$0.isPrivate }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Toggle(isOn: $indexingEnabled) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Index File Contents")
                    Text("Find files in Spotlight by what's inside them. Names and details are indexed up front; file contents are indexed when you open or download a file. Cloud files are never downloaded just to index them.")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
            }
            .onChange(of: indexingEnabled) { _, newValue in
                guard newValue != SpotlightSettings.indexingEnabled else { return }
                SpotlightSettings.indexingEnabled = newValue
            }

            Toggle(isOn: $namesOnly) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Names & Details Only")
                    Text("Keep files findable by name, size, and date, but never index their contents.")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
            }
            .disabled(!indexingEnabled)
            .onChange(of: namesOnly) { _, newValue in
                guard newValue != SpotlightSettings.namesOnly else { return }
                SpotlightSettings.namesOnly = newValue
            }

            Toggle(isOn: $indexImageContents) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Index Image Contents")
                    Text("Find photos and videos by text in the picture and what's in the scene. Analysis runs on-device, only on media already on this device. Off by default.")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
            }
            .disabled(!indexingEnabled || namesOnly)
            .onChange(of: indexImageContents) { _, newValue in
                guard newValue != SpotlightSettings.indexImageContents else { return }
                SpotlightSettings.indexImageContents = newValue
            }

            if !regularSources.isEmpty {
                Divider()

                Text("Storage Sources")
                    .font(.subheadline.weight(.semibold))

                ForEach(regularSources) { source in
                    Toggle(isOn: sourceBinding(source)) {
                        HStack(spacing: 6) {
                            Image(systemName: source.isLocalBacked ? "internaldrive" : "cloud")
                                .foregroundColor(.secondary)
                                .font(.caption)
                            VStack(alignment: .leading, spacing: 0) {
                                Text(source.displayName)
                                Text(source.isLocalBacked ? "Local folder — contents indexed" : "Cloud — names indexed up front; contents indexed when you open or download a file")
                                    .font(.caption2)
                                    .foregroundColor(.secondary)
                            }
                        }
                    }
                    .disabled(!indexingEnabled)
                }

                Text("Hidden files and folders are never indexed.")
                    .font(.caption2)
                    .foregroundColor(.secondary)
            }

            if !encryptedSources.isEmpty {
                Divider()

                Text("Encrypted Remotes")
                    .font(.subheadline.weight(.semibold))

                ForEach(encryptedSources) { source in
                    Toggle(isOn: encryptedSourceBinding(source)) {
                        HStack(spacing: 6) {
                            Image(systemName: "lock.shield")
                                .foregroundColor(.secondary)
                                .font(.caption)
                            VStack(alignment: .leading, spacing: 0) {
                                Text("Index encrypted remote “\(source.displayName)”")
                                Text("Off by default — nothing from this remote is indexed")
                                    .font(.caption2)
                                    .foregroundColor(.secondary)
                            }
                        }
                    }
                    .disabled(!indexingEnabled)
                }

                Text("Encrypted remotes are excluded from Spotlight by default. Turning one on makes its file names and details visible in device-wide search; turning it off removes them again immediately.")
                    .font(.caption2)
                    .foregroundColor(.secondary)
            }

            Divider()

            // A rebuild is "active" while EITHER the user just tapped (the
            // crawl Task is still spinning up) OR the index manager reports
            // a live crawl. This replaces the old fixed 2.5-second timer
            // that made Rebuild Index look like an instant no-op while a
            // long recursive remote listing was still running.
            let rebuildActive = rebuildRequested || rebuildProgress.isRunning

            VStack(alignment: .leading, spacing: 8) {
                Button {
                    rebuildRequested = true
                    // rebuildIndex (not a plain forced crawl): forgets per-file
                    // freshness so every name is RE-EMITTED, then recursively
                    // re-lists every source — local walks and remote listings.
                    SpotlightIndexManager.shared.rebuildIndex()
                    // Safety latch: if a crawl never actually starts (e.g. no
                    // enabled sources, or indexing disabled mid-flight), don't
                    // leave the button stuck on "Rebuilding…".
                    DispatchQueue.main.asyncAfter(deadline: .now() + 3.0) {
                        if !rebuildProgress.isRunning { rebuildRequested = false }
                    }
                } label: {
                    HStack(spacing: 6) {
                        if rebuildActive {
                            ProgressView().controlSize(.small)
                        } else {
                            Image(systemName: "arrow.clockwise")
                        }
                        Text(rebuildActive ? "Rebuilding…" : "Rebuild Index Now")
                    }
                }
                .disabled(!indexingEnabled || rebuildActive)

                // Live progress: source-by-source bar + running item count,
                // visible for the WHOLE crawl (real time), so the user sees
                // the recursive listing actually working.
                if rebuildActive {
                    if rebuildProgress.totalSources > 0 {
                        ProgressView(
                            value: Double(rebuildProgress.sourcesCompleted),
                            total: Double(rebuildProgress.totalSources)
                        )
                        .progressViewStyle(.linear)
                    }
                    let label: String = {
                        if !rebuildProgress.currentSource.isEmpty {
                            return "Indexing “\(rebuildProgress.currentSource)” — \(rebuildProgress.itemsEmitted) item(s) so far"
                        }
                        return "Listing storage sources…"
                    }()
                    Text(label)
                        .font(.caption2)
                        .foregroundColor(.secondary)
                }
            }
            // Once the manager reports the crawl has finished, clear the
            // just-tapped latch so the button returns to idle.
            .onChange(of: rebuildProgress.isRunning) { _, running in
                if !running { rebuildRequested = false }
            }
        }
        .onAppear {
            indexingEnabled = SpotlightSettings.indexingEnabled
            namesOnly = SpotlightSettings.namesOnly
            indexImageContents = SpotlightSettings.indexImageContents
            disabledSources = SpotlightSettings.disabledSources
            enabledEncryptedSources = SpotlightSettings.enabledEncryptedSources
            sources = SpotlightIndexManager.discoverSources()
        }
    }

    private func sourceBinding(_ source: SpotlightSource) -> Binding<Bool> {
        Binding(
            get: { !disabledSources.contains(source.name) },
            set: { enabled in
                if enabled { disabledSources.remove(source.name) } else { disabledSources.insert(source.name) }
                SpotlightSettings.setSource(source.name, enabled: enabled)
            }
        )
    }

    /// Opt-IN binding for an encrypted remote (inverse polarity of the
    /// regular sources). Toggling OFF purges the remote's items
    /// immediately via the settings-changed notification.
    private func encryptedSourceBinding(_ source: SpotlightSource) -> Binding<Bool> {
        Binding(
            get: { enabledEncryptedSources.contains(source.name) },
            set: { enabled in
                if enabled { enabledEncryptedSources.insert(source.name) } else { enabledEncryptedSources.remove(source.name) }
                SpotlightSettings.setEncryptedSource(source.name, enabled: enabled)
            }
        )
    }
}
#endif
