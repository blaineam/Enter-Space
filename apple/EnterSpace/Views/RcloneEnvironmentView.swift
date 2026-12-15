//
//  RcloneEnvironmentView.swift
//  Enter Space
//
//  UI for managing user-defined rclone environment variables.
//  Variables are stored in the device-local Keychain (not synced via iCloud)
//  and injected into every rclone process at startup.
//

import SwiftUI

// MARK: - Model

/// A single environment variable entry, with a stable identity for list binding.
struct RcloneEnvVar: Identifiable {
    let id: UUID
    var key: String
    var value: String

    init(id: UUID = UUID(), key: String = "", value: String = "") {
        self.id = id
        self.key = key
        self.value = value
    }
}

// MARK: - Section Content View

/// Embeddable content for the "Environment" settings section.
/// Handles its own Keychain load/save cycle.
struct RcloneEnvironmentSectionContent: View {
    @State private var envVars: [RcloneEnvVar] = []
    @State private var needsRestart = false
    @State private var restartTask: Task<Void, Never>?
    @FocusState private var focusedField: UUID?
    @EnvironmentObject var rcloneManager: RcloneManager

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {

            Text("Environment Variables")
                .font(.headline)

            // Variable rows
            if envVars.isEmpty {
                Text("No variables defined.")
                    .font(.subheadline)
                    .foregroundStyle(.tertiary)
                    .padding(.vertical, 4)
            } else {
                VStack(spacing: 10) {
                    ForEach($envVars) { $envVar in
                        EnvVarRow(envVar: $envVar, focusedField: $focusedField) {
                            remove(id: envVar.id)
                        }
                    }
                }
            }

            // Add button
            Button {
                envVars.append(RcloneEnvVar())
            } label: {
                Label("Add Variable", systemImage: "plus")
                    .font(.subheadline)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 10)
                    .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .glassEffect(.regular, in: .capsule)
        }
        .onAppear(perform: load)
        .onChange(of: envVars.map { $0.key + $0.value }) { _, _ in
            save()
        }
        .onChange(of: focusedField) { _, newValue in
            if newValue == nil && needsRestart {
                // All fields blurred — restart after brief delay to allow
                // focus to move to another field in the same section
                restartTask?.cancel()
                restartTask = Task {
                    try? await Task.sleep(for: .milliseconds(300))
                    guard !Task.isCancelled else { return }
                    needsRestart = false
                    await rcloneManager.restartServer()
                }
            } else if newValue != nil {
                restartTask?.cancel()
            }
        }
    }

    // MARK: - Persistence

    private func load() {
        let stored = KeychainManager.shared.getRcloneEnvironmentVariables()
        envVars = stored.map { RcloneEnvVar(key: $0.key, value: $0.value) }
    }

    private func save() {
        let pairs = envVars
            .filter { !$0.key.trimmingCharacters(in: .whitespaces).isEmpty }
            .map { (key: $0.key, value: $0.value) }

        KeychainManager.shared.setRcloneEnvironmentVariables(pairs)
        needsRestart = true
    }

    private func remove(id: UUID) {
        envVars.removeAll { $0.id == id }
    }
}

// MARK: - Row View

private struct EnvVarRow: View {
    @Binding var envVar: RcloneEnvVar
    var focusedField: FocusState<UUID?>.Binding
    let onDelete: () -> Void

    @State private var showValue = false

    private let buttonSize: CGFloat = 36

    var body: some View {
        HStack(alignment: .center, spacing: 8) {

            // Left column: KEY field (top) + VALUE field (bottom)
            VStack(spacing: 6) {
                TextField("KEY", text: $envVar.key)
                    .font(.system(.subheadline, design: .monospaced))
                    #if os(iOS)
                    .textInputAutocapitalization(.never)
                    #endif
                    .autocorrectionDisabled()
                    .textFieldStyle(CapsuleInputStyle())
                    .focused(focusedField, equals: envVar.id)

                Group {
                    if showValue {
                        TextField("value", text: $envVar.value)
                    } else {
                        SecureField("value", text: $envVar.value)
                    }
                }
                .font(.system(.subheadline, design: .monospaced))
                #if os(iOS)
                .textInputAutocapitalization(.never)
                #endif
                .autocorrectionDisabled()
                .textFieldStyle(CapsuleInputStyle())
                .focused(focusedField, equals: envVar.id)
            }

            // Right column: delete (top, aligned to KEY) + show/hide (bottom, aligned to VALUE)
            VStack(spacing: 6) {
                Button(role: .destructive, action: onDelete) {
                    Image(systemName: "xmark")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: buttonSize, height: buttonSize)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .glassEffect(.regular, in: .circle)
                .help("Remove variable")

                Button {
                    showValue.toggle()
                } label: {
                    Image(systemName: showValue ? "eye.slash" : "eye")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .frame(width: buttonSize, height: buttonSize)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .glassEffect(.regular, in: .circle)
                .help(showValue ? "Hide value" : "Show value")
            }
        }
    }
}

