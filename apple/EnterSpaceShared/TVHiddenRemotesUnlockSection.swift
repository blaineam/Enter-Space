//
//  TVHiddenRemotesUnlockSection.swift
//  Enter Space
//
//  iPhone/Mac UI to grant individual Apple TVs temporary access to hidden
//  remotes. Each registered TV is listed with its name, unlock status,
//  and per-device controls.
//

import SwiftUI
#if !os(tvOS)
import LocalAuthentication
#endif

#if !os(tvOS)
struct TVHiddenRemotesUnlockSectionContent: View {
    @State private var devices: [TVHiddenRemotesUnlock.TVDevice] = []
    @State private var deviceExpiries: [String: Date] = [:]
    @State private var libraryModes: [String: [TVLibraryAccess.Library: TVLibraryAccess.Mode]] = [:]
    @State private var authingDeviceId: String?
    @State private var errorMessage: String?

    /// Pending device-name confirmation. Set immediately after a
    /// successful biometric unlock when the TV's currently-claimed name
    /// hasn't been ratified yet. Drives a confirm/decline dialog so the
    /// user explicitly approves the claimed name before it sheds its
    /// "(Unconfirmed)" suffix and the TV's rename gate locks.
    @State private var pendingConfirmation: PendingConfirmation?

    private struct PendingConfirmation: Identifiable {
        let id = UUID()
        let deviceId: String
        let claimedName: String
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Apple TV is typically in a shared space. Hidden remotes stay hidden there by default. Unlock from here (Face ID / Touch ID / passcode) to allow them to be browsed on a specific Apple TV for a limited time.")
                .font(.caption)
                .foregroundStyle(.secondary)

            if devices.isEmpty {
                HStack(spacing: 8) {
                    Image(systemName: "appletv")
                        .foregroundStyle(.secondary)
                    Text("No Apple TVs registered yet. Open Enter Space on your Apple TV to register it.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
            } else {
                ForEach(devices) { device in
                    deviceRow(device)
                }

                if devices.count > 1 {
                    glassPill(
                        label: "Lock All",
                        systemImage: "lock.fill",
                        tint: .red,
                        disabled: false
                    ) {
                        TVHiddenRemotesUnlock.lockAll()
                        refreshExpiries()
                    }
                }
            }

            if let errorMessage {
                Text(errorMessage)
                    .font(.caption)
                    .foregroundStyle(.red)
            }
        }
        .onAppear { refresh() }
        .onReceive(Timer.publish(every: 30, on: .main, in: .common).autoconnect()) { _ in
            refresh()
        }
        #if os(iOS)
        // Post-unlock name confirmation prompt. SwiftUI .confirmationDialog
        // works fine on iOS — macOS uses the imperative MenuBarAlert
        // path in `promptConfirmName(...)` instead because the dialog
        // would die inside the MenuBarExtra popover.
        .confirmationDialog(
            "Confirm Apple TV name?",
            isPresented: Binding(
                get: { pendingConfirmation != nil },
                set: { if !$0 { pendingConfirmation = nil } }
            ),
            titleVisibility: .visible,
            presenting: pendingConfirmation
        ) { confirmation in
            Button("Confirm \"\(confirmation.claimedName)\"") {
                TVHiddenRemotesUnlock.confirmDeviceName(
                    deviceId: confirmation.deviceId,
                    claimedName: confirmation.claimedName
                )
                refresh()
                pendingConfirmation = nil
            }
            Button("Skip", role: .cancel) {
                pendingConfirmation = nil
            }
        } message: { confirmation in
            Text("Confirming \"\(confirmation.claimedName)\" locks the name on the Apple TV — it can only be changed by re-unlocking hidden remotes from this device. Prevents another device on your iCloud account from claiming the same name.")
        }
        #endif
    }

    /// Shown / Locked / Hidden for each library on one Apple TV.
    @ViewBuilder
    private func libraryRows(_ device: TVHiddenRemotesUnlock.TVDevice) -> some View {
        let modes = libraryModes[device.id] ?? TVLibraryAccess.decode(nil)
        VStack(alignment: .leading, spacing: 6) {
            Text("Libraries on this Apple TV")
                .font(.caption)
                .foregroundStyle(.secondary)
            ForEach(TVLibraryAccess.librariesOnAppleTV) { library in
                HStack {
                    Label(library.title, systemImage: library.systemImage)
                        .font(.subheadline)
                    Spacer()
                    Picker(library.title, selection: Binding(
                        get: { modes[library] ?? .shown },
                        set: { newMode in
                            Task { await setLibraryMode(newMode, for: library, deviceId: device.id) }
                        }
                    )) {
                        ForEach(TVLibraryAccess.Mode.allCases) { mode in
                            Text(mode.title).tag(mode)
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.menu)
                }
            }
            Text("Locked needs this Apple TV unlocked from here. Hidden removes the library from it.")
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
    }

    /// Closing a library down applies at once. Opening one up asks for
    /// Face ID / Touch ID / passcode first.
    private func setLibraryMode(_ mode: TVLibraryAccess.Mode, for library: TVLibraryAccess.Library,
                                deviceId: String) async {
        let current = (libraryModes[deviceId] ?? TVLibraryAccess.decode(nil))[library] ?? .shown
        guard mode != current else { return }
        if TVLibraryAccess.changeNeedsOwnerAuthentication(from: current, to: mode) {
            let ok = await authenticateOwner(
                reason: String(localized: "Change which libraries this Apple TV shows."))
            guard ok else {
                await MainActor.run {
                    errorMessage = String(localized: "Authentication failed — the library setting was not changed.")
                }
                return
            }
        }
        await MainActor.run {
            errorMessage = nil
            TVLibraryAccess.setMode(mode, for: library, deviceId: deviceId)
            refreshLibraryModes()
        }
    }

    private func refreshLibraryModes() {
        var map: [String: [TVLibraryAccess.Library: TVLibraryAccess.Mode]] = [:]
        for device in devices {
            map[device.id] = TVLibraryAccess.modes(deviceId: device.id)
        }
        libraryModes = map
    }

    private func authenticateOwner(reason: String) async -> Bool {
        let context = LAContext()
        context.localizedFallbackTitle = "Use Passcode"
        var policyError: NSError?
        let canBiometric = context.canEvaluatePolicy(
            .deviceOwnerAuthenticationWithBiometrics, error: &policyError
        )
        let policy: LAPolicy = canBiometric
            ? .deviceOwnerAuthenticationWithBiometrics
            : .deviceOwnerAuthentication
        return (try? await context.evaluatePolicy(policy, localizedReason: reason)) ?? false
    }

    @ViewBuilder
    private func deviceRow(_ device: TVHiddenRemotesUnlock.TVDevice) -> some View {
        let expiry = deviceExpiries[device.id]
        let unlocked = expiry != nil && expiry! > Date()

        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Image(systemName: unlocked ? "lock.open.fill" : "lock.fill")
                    .foregroundStyle(unlocked ? .green : .secondary)
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(device.name)
                            .font(.subheadline)
                            .fontWeight(.medium)
                        // "(Unconfirmed)" pill — surfaces TVs whose
                        // claimed name has never been ratified by an
                        // iPhone / Mac. Catches impersonation attempts
                        // where a bad-actor TV registers itself with
                        // the same name as your real one — the bad
                        // actor's row will carry this pill.
                        if !device.isConfirmed {
                            Text("Unconfirmed")
                                .font(.caption2)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(Color.orange.opacity(0.18))
                                .foregroundStyle(.orange)
                                .clipShape(Capsule())
                        }
                    }
                    if unlocked, let expiry {
                        Text("Unlocked until \(expiry.formatted(date: .omitted, time: .shortened))")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else if !device.isConfirmed {
                        Text("Name not confirmed — unlock to ratify")
                            .font(.caption)
                            .foregroundStyle(.orange)
                    } else {
                        Text("Locked")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                Spacer()
            }

            HStack(spacing: 12) {
                if unlocked {
                    glassPill(
                        label: "Extend 3 Hours",
                        systemImage: "clock.arrow.circlepath",
                        disabled: authingDeviceId == device.id
                    ) {
                        Task { await unlock(deviceId: device.id) }
                    }
                    glassPill(
                        label: "Lock",
                        systemImage: "lock.fill",
                        tint: .red,
                        disabled: false
                    ) {
                        TVHiddenRemotesUnlock.lock(deviceId: device.id)
                        refreshExpiries()
                    }
                } else {
                    glassPill(
                        label: authingDeviceId == device.id ? "Authenticating…" : "Unlock",
                        systemImage: "lock.open",
                        disabled: authingDeviceId != nil,
                        showProgress: authingDeviceId == device.id
                    ) {
                        Task { await unlock(deviceId: device.id) }
                    }
                }
                Spacer()
            }

            libraryRows(device)
        }
        .padding(.vertical, 4)
    }

    @ViewBuilder
    private func glassPill(
        label: String,
        systemImage: String,
        tint: Color? = nil,
        disabled: Bool,
        showProgress: Bool = false,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 8) {
                if showProgress {
                    ProgressView().controlSize(.small)
                } else {
                    Image(systemName: systemImage)
                }
                Text(label)
            }
            .font(.subheadline)
            .foregroundStyle(tint ?? .primary)
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .glassEffect(.regular.interactive(), in: .capsule)
        .disabled(disabled)
    }

    private func refresh() {
        devices = TVHiddenRemotesUnlock.registeredDevices()
        refreshExpiries()
        refreshLibraryModes()
    }

    private func refreshExpiries() {
        var map: [String: Date] = [:]
        for device in devices {
            map[device.id] = TVHiddenRemotesUnlock.currentExpiry(for: device.id)
        }
        deviceExpiries = map
    }

    private func unlock(deviceId: String) async {
        await MainActor.run {
            authingDeviceId = deviceId
            errorMessage = nil
        }

        let context = LAContext()
        context.localizedFallbackTitle = "Use Passcode"
        var policyError: NSError?
        let canBiometric = context.canEvaluatePolicy(
            .deviceOwnerAuthenticationWithBiometrics, error: &policyError
        )
        let policy: LAPolicy = canBiometric
            ? .deviceOwnerAuthenticationWithBiometrics
            : .deviceOwnerAuthentication
        let reason = "Allow hidden remotes on Apple TV for the next hour."

        var ok = false
        do {
            ok = try await context.evaluatePolicy(policy, localizedReason: reason)
        } catch {
            ok = false
        }

        await MainActor.run {
            authingDeviceId = nil
            if ok {
                TVHiddenRemotesUnlock.unlock(deviceId: deviceId)
                refreshExpiries()

                // Post-unlock: if this TV's claimed name has never been
                // ratified, prompt the user to confirm it now. The
                // biometric we just passed proves the user is the
                // device owner; confirming the claimed name binds it
                // to this device id and locks tvOS's rename field.
                if let device = devices.first(where: { $0.id == deviceId }),
                   !device.isConfirmed {
                    promptConfirmName(deviceId: deviceId, claimedName: device.name)
                }
            } else {
                errorMessage = String(localized: "Authentication failed — Apple TV stays locked.")
            }
        }
    }

    /// Surface the name-confirmation prompt. On macOS this lives in a
    /// MenuBarExtra popover where SwiftUI `.alert` is unreliable, so
    /// we use the AppKit-backed MenuBarAlert helper. On iOS the
    /// confirmation is driven by SwiftUI state — set
    /// `pendingConfirmation` and the embedding view's
    /// `.confirmationDialog` handles the rest.
    private func promptConfirmName(deviceId: String, claimedName: String) {
        #if os(macOS)
        MenuBarAlert.confirm(
            title: "Confirm Apple TV name?",
            message: "Confirming \"\(claimedName)\" as the name for this Apple TV locks the name on the TV — it can only be changed again by re-unlocking hidden remotes from your iPhone or Mac. This prevents another device on your iCloud account from claiming the same name to trick you into unlocking it.",
            confirmLabel: "Confirm \"\(claimedName)\"",
            cancelLabel: "Skip",
            destructive: false
        ) {
            TVHiddenRemotesUnlock.confirmDeviceName(deviceId: deviceId, claimedName: claimedName)
            refresh()
        }
        #else
        pendingConfirmation = PendingConfirmation(deviceId: deviceId, claimedName: claimedName)
        #endif
    }
}

#endif
