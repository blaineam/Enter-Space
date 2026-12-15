//
//  WriteRoutingSettingsView.swift
//  Enter Space
//
//  Per-platform-agnostic SwiftUI section for configuring the FPE write-routing
//  feature. Embed inside either the iOS settings list or the macOS advanced
//  settings panel — it is a pure section, no navigation chrome.
//
//  What the user can do here:
//    1. Toggle the feature on/off (SharedData.writeRoutingEnabled).
//    2. Pick a destination remote + subpath via LocationPathPicker — the
//       SAME component used in the Add/Edit scheduled sync flow, so the
//       experience matches the rest of the app (capsule path field, glass-
//       effect browse button, remote/local picker).
//    3. Hit "Test destination" to verify the path is reachable.
//
//  Persisted state lives in SharedData (App Group UserDefaults). We mirror
//  it into @State here ONLY for editing snappiness; commits flow through
//  SharedData setters, which synchronize + bump shouldRefresh so the FPE
//  re-enumerates root.
//

import SwiftUI

/// Notification used by macOS to open the dedicated routing-settings window.
/// Posted from the Advanced Settings tile; ContentView observes and calls
/// `openWindow(id: "write-routing-settings-window")`.
extension Notification.Name {
    static let launchWriteRoutingSettings = Notification.Name("launchWriteRoutingSettings")
}

#if os(macOS)
/// Window host wrapping WriteRoutingSettingsView for the dedicated routing
/// settings window. The native macOS window already has traffic-light buttons,
/// so we deliberately don't add an inline close — duplicate close affordances
/// look amateur and were called out as such. Title sits in the window title
/// bar via SwiftUI's `navigationTitle`; the content area is just the settings.
struct WriteRoutingSettingsWindowHost: View {
    var body: some View {
        ScrollView {
            WriteRoutingSettingsView()
                .padding(20)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(minWidth: 520, minHeight: 460)
        .navigationTitle("Files App: Save to Enter Space")
    }
}
#endif

struct WriteRoutingSettingsView: View {
    @EnvironmentObject private var rcloneManager: RcloneManager

    // Master gate
    @State private var isEnabled: Bool = SharedData.writeRoutingEnabled

    // LocationPathPicker bindings. We keep ALL of locationType, remoteName,
    // pathInput, and volumePath in sync — LocationPathPicker mutates them as
    // the user moves between Local/Remote/Volume modes; we only persist
    // remoteName + pathInput.
    @State private var locationType: LocationType = .remote(name: "")
    @State private var selectedRemote: String? = SharedData.writeRoutingRemote
    @State private var pathInput: String = SharedData.writeRoutingPath
    @State private var volumePath: String? = nil

    // Test-destination UI state.
    @State private var testStatus: TestStatus = .idle
    @State private var lastTestMessage: String = ""

    private enum TestStatus { case idle, running, success, failure }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {

            // ─── Enable toggle ──────────────────────────────────────────
            Toggle(isOn: $isEnabled) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Enable write routing")
                        .font(.body)
                    Text("Lets other apps save to Enter Space's root by transparently storing those files in the remote folder you choose below.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .onChange(of: isEnabled) { _, newValue in
                SharedData.writeRoutingEnabled = newValue
            }

            // ─── Destination — LocationPathPicker (same component as
            //     AddScheduledSyncView source/destination pickers). We pass
            //     volumes=[] so the picker only offers Local + remotes; the
            //     user can't get into a half-valid External Volume state in
            //     this settings surface.
            VStack(alignment: .leading, spacing: 6) {
                Text("Destination")
                    .font(.footnote.weight(.medium))
                    .foregroundStyle(.secondary)

                LocationPathPicker(
                    label: "",
                    locationType: $locationType,
                    path: $pathInput,
                    remoteName: $selectedRemote,
                    volumePath: $volumePath,
                    remotes: rcloneManager.remotes,
                    volumes: [],
                    showLocationPicker: true,
                    onBookmarkCreated: nil
                )

                Text("Leave the path blank to use the remote's root. The folder must exist — use the folder button to browse and confirm.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .disabled(!isEnabled)
            .opacity(isEnabled ? 1.0 : 0.55)
            .onChange(of: locationType) { _, newValue in
                // Persist whatever the picker resolved to. Only `.remote`
                // counts as valid routing; Local/Volume falls through to
                // "no remote selected" (the SharedData setter clears in
                // that case).
                if case .remote(let name) = newValue {
                    SharedData.writeRoutingRemote = name
                } else {
                    SharedData.writeRoutingRemote = nil
                }
                // Clear stale test result when destination changes.
                testStatus = .idle
                lastTestMessage = ""
            }
            .onChange(of: pathInput) { _, newValue in
                // Normalize on commit, but only persist when the user stops
                // typing — onSubmit isn't available on the wrapped TextField,
                // so we save eagerly and accept the slight churn.
                SharedData.writeRoutingPath = newValue
            }

            // ─── Test destination ───────────────────────────────────────
            HStack(spacing: 12) {
                Button {
                    runTestDestination()
                } label: {
                    if testStatus == .running {
                        HStack(spacing: 6) {
                            ProgressView().scaleEffect(0.7)
                            Text("Testing…")
                        }
                    } else {
                        Label("Test destination", systemImage: "checkmark.shield")
                    }
                }
                .disabled(!canTest)
                .buttonStyle(.bordered)

                if testStatus == .success {
                    Label("Reachable", systemImage: "checkmark.circle.fill")
                        .foregroundStyle(.green)
                        .font(.caption)
                } else if testStatus == .failure {
                    Label(lastTestMessage, systemImage: "xmark.octagon.fill")
                        .foregroundStyle(.red)
                        .font(.caption)
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .disabled(!isEnabled)

            // ─── Footer preview ─────────────────────────────────────────
            if isEnabled, let remote = selectedRemote, !remote.isEmpty {
                let pathPreview = WriteRoutingConfig.normalize(path: pathInput)
                let dest = pathPreview.isEmpty ? "\(remote):/" : "\(remote):/\(pathPreview)"
                Text("Files saved at the Enter Space root will land in **\(dest)**.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(.top, 2)
            }
        }
        .onAppear {
            // Re-seed from persisted values — another panel (or another
            // device, via iCloud KV) may have changed things since the view
            // was last opened.
            isEnabled = SharedData.writeRoutingEnabled
            selectedRemote = SharedData.writeRoutingRemote
            pathInput = SharedData.writeRoutingPath
            volumePath = nil
            // Seed locationType to match the persisted remote so the picker
            // opens already-selected on the chosen remote.
            if let name = selectedRemote, !name.isEmpty {
                locationType = .remote(name: name)
            } else {
                locationType = .local
            }
        }
    }

    // MARK: - Helpers

    /// Whether the Test button can fire — feature on AND a remote selected.
    private var canTest: Bool {
        guard isEnabled, testStatus != .running else { return false }
        if case .remote(let name) = locationType, !name.isEmpty { return true }
        return false
    }

    /// Issue a lightweight directory listing against the configured destination.
    /// Reuses RemoteFiles.loadStreaming — the same API the FPE root enumerator
    /// uses — so a passing test is a faithful prediction of what the FPE will
    /// do at run time.
    private func runTestDestination() {
        guard case .remote(let remote) = locationType, !remote.isEmpty else { return }
        let path = WriteRoutingConfig.normalize(path: pathInput)
        SharedData.writeRoutingPath = path
        pathInput = path

        testStatus = .running
        lastTestMessage = ""

        DispatchQueue.global(qos: .userInitiated).async {
            let pathArg = path.isEmpty ? nil : URL(string: path)
            var resolved = false
            RemoteFiles.loadStreaming(remote: remote, path: pathArg) { error, _ in
                guard !resolved else { return }
                resolved = true
                DispatchQueue.main.async {
                    if let error = error {
                        testStatus = .failure
                        lastTestMessage = error.localizedDescription
                    } else {
                        testStatus = .success
                        lastTestMessage = "Last checked just now"
                    }
                }
            }
        }
    }
}
