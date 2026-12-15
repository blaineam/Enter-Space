//
//  EncryptedRemoteSetupView.swift
//  Enter Space
//
//  Guided creation of an rclone `crypt` overlay on top of an existing remote.
//
//  UI style:
//    - Pill-shaped glass-effect text inputs (StandardTextField / SecureInputField
//      from EnterSpaceShared/InputComponents.swift) — same components used in
//      Add Remote, Serve Settings, etc., for visual consistency.
//    - Small labels positioned ABOVE each field (not left-aligned label columns)
//      so wide fields don't leave a gap when no label is present.
//    - Generous vertical padding between sections.
//    - Path selection (when needed) uses RemotePathSelector — the same browser
//      used everywhere else for picking remote folders.
//    - Field ORDER: Name first (it's the new identity being created), then the
//      destination (underlying remote + subpath), then the password + confirm.
//      Filename encryption is ALWAYS on (no toggle); we use the main password
//      for content encryption and rclone's default salt for filenames. Users
//      who want stronger filename keying can later set `password2` directly in
//      rclone.conf — that's an advanced workflow, not a wizard concern.
//

import SwiftUI

struct EncryptedRemoteSetupView: View {
    @EnvironmentObject private var rcloneManager: RcloneManager
    @Environment(\.dismiss) private var dismiss

    // Form state. All local — committed to rclone.conf via createRemote only
    // on a successful submit.
    @State private var newRemoteName: String = ""
    @State private var underlyingSubpath: String = ""
    @State private var password: String = ""
    @State private var passwordConfirm: String = ""

    // LocationPathPicker state. Same triple of bindings the picker uses
    // throughout the app (Add/Edit Sync, Write Routing, etc.) so the UX is
    // identical — provider icons in the dropdown, capsule path field, glass
    // browse button, automatic device-prefix/internal-name filtering.
    @State private var underlyingLocationType: LocationType = .local
    @State private var underlyingRemoteBinding: String? = nil
    @State private var underlyingVolumePath: String? = nil

    // UI state
    @State private var isCreating = false
    @State private var errorMessage: String?

    /// Derived underlying remote string for the rest of the view to read.
    /// Empty when the picker is on Local/External — those aren't valid wrap
    /// targets for a crypt overlay, so we treat them as "not chosen".
    private var underlyingRemote: String {
        if case .remote(let name) = underlyingLocationType { return name }
        return ""
    }

    /// Optional callback fired after a successful create. Carries the new
    /// crypt remote's name so the caller (wizard step, banner handler) can
    /// continue its flow without re-querying RcloneManager.remotes.
    var onCreate: ((String) -> Void)?

    var body: some View {
        VStack(spacing: 0) {
            // Hero header — matches the wizard sheet's vibe; not a navigation bar.
            VStack(spacing: 10) {
                Image(systemName: "lock.shield.fill")
                    .font(.system(size: 40))
                    .foregroundStyle(.tint)
                Text("Create an encrypted remote")
                    .font(.title2.weight(.semibold))
                Text("Wraps an existing remote in rclone crypt. Anyone with access to the underlying storage will only see opaque encrypted blobs.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }
            .padding(.top, 28)
            .padding(.horizontal, 32)
            .padding(.bottom, 20)

            Divider()

            ScrollView {
                VStack(alignment: .leading, spacing: 22) {

                    // ─── Name ───────────────────────────────────────────────
                    field(label: "Name", help: "What this encrypted remote will be called throughout the app.") {
                        StandardTextField(
                            "e.g. UniCrypt, BackupSecure",
                            text: $newRemoteName,
                            autocorrection: false,
                            autocapitalization: .never
                        )
                    }

                    // ─── Destination (remote + subpath) ─────────────────────
                    // Uses LocationPathPicker — the same component used by
                    // Add/Edit Sync and Write Routing — so the user gets the
                    // same provider-icon dropdown, capsule path field, and
                    // glass browse button. Volumes=[] means no External
                    // Volume option (crypt overlays need a real remote).
                    field(label: "Underlying remote", help: "The existing remote to wrap. Your encrypted files will physically live here, but only as opaque blobs.") {
                        LocationPathPicker(
                            label: "",
                            locationType: $underlyingLocationType,
                            path: $underlyingSubpath,
                            remoteName: $underlyingRemoteBinding,
                            volumePath: $underlyingVolumePath,
                            remotes: filteredCryptableRemotes,
                            volumes: [],
                            showLocationPicker: true,
                            onBookmarkCreated: nil
                        )
                    }

                    // ─── Password ───────────────────────────────────────────
                    field(label: "Password", help: "Encrypts file contents AND filenames. **There is no recovery** — save this somewhere safe.") {
                        SecureInputField("Password", text: $password)
                    }

                    // ─── Confirm password ───────────────────────────────────
                    field(label: "Confirm password", help: passwordConfirm.isEmpty || password == passwordConfirm ? nil : "Doesn't match.") {
                        SecureInputField("Confirm password", text: $passwordConfirm)
                    }

                    // Destination preview — shows the user exactly what will be created.
                    // Two separate Texts in the HStack instead of `Text + Text` because
                    // the latter was deprecated in iOS 26 / macOS 26 (the warning
                    // recommends string interpolation, but we need per-segment
                    // formatting — secondary label + monospaced primary path —
                    // which interpolation can't express in a single Text).
                    if !underlyingRemote.isEmpty {
                        HStack(alignment: .firstTextBaseline, spacing: 4) {
                            Image(systemName: "arrow.right")
                                .foregroundStyle(.secondary)
                            Text("Will write encrypted data to")
                                .foregroundStyle(.secondary)
                            Text(destinationPreview)
                                .font(.callout.monospaced())
                                .foregroundStyle(.primary)
                        }
                        .font(.caption)
                        .padding(.top, 4)
                    }

                    if let err = errorMessage {
                        Label(err, systemImage: "exclamationmark.triangle.fill")
                            .foregroundStyle(.red)
                            .font(.callout)
                    }
                }
                .padding(.horizontal, 32)
                .padding(.vertical, 24)
                .frame(maxWidth: .infinity, alignment: .leading)
            }

            Divider()

            // Footer chrome
            HStack {
                Button("Cancel") { dismiss() }
                    .buttonStyle(.bordered)
                    .disabled(isCreating)
                Spacer()
                Button {
                    Task { await createCryptRemote() }
                } label: {
                    HStack(spacing: 6) {
                        if isCreating {
                            ProgressView().scaleEffect(0.6)
                        }
                        Text(isCreating ? "Creating…" : "Create encrypted remote")
                    }
                    .padding(.horizontal, 4)
                }
                .buttonStyle(.borderedProminent)
                .disabled(!canSubmit || isCreating)
            }
            .padding(.horizontal, 32)
            .padding(.vertical, 16)
        }
        // Only force a minimum size on macOS — on iOS the iPhone portrait width
        // is ~390pt, so a 520pt min would extend past the screen edges. iOS
        // sheets size themselves to fit the screen automatically.
        #if os(macOS)
        .frame(minWidth: 520, minHeight: 620)
        #endif
        // LocationPathPicker hosts its own RemotePathSelector sheet for the
        // browse button — no need to manage one here.
    }

    // MARK: - Field helper

    /// Compact field wrapper: small top-anchored label + control + optional help text.
    /// No left-aligned label column — the label sits ABOVE the input so wide
    /// fields go full-width and short ones don't leave a gap.
    @ViewBuilder
    private func field<Content: View>(
        label: String,
        help: String?,
        @ViewBuilder content: () -> Content
    ) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(label)
                .font(.footnote.weight(.medium))
                .foregroundStyle(.secondary)
            content()
            if let help = help {
                Text(.init(help))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    // MARK: - Derived state

    /// Remotes eligible to wrap in crypt. LocationPathPicker has its own
    /// internal filters (device-specific, hidden, `.flash-previewer`, etc.) but
    /// it doesn't know about crypt-specific exclusions — we pass a pre-filtered
    /// list so the dropdown only shows valid wrap targets.
    ///
    /// Drop:
    ///   - other crypt remotes (crypt-in-crypt rarely makes sense)
    ///   - aliases (would just delegate to their target anyway)
    ///   - Filen / unsupported FPE remotes
    ///   - device-specific local-folder bookmarks
    ///   - serve-feature internal remotes (`.enter-space-serve-*`)
    ///   - flash-previewer internals (`*.flash-previewer`)
    private var filteredCryptableRemotes: [Remote] {
        rcloneManager.remotes.filter { remote in
            guard let name = remote.name, !name.isEmpty else { return false }
            if remote.type == "crypt" || remote.type == "alias" { return false }
            if DirectRcloneInterface.shared.isFilenOrWrapsFilenRemote(name) { return false }
            if DeviceIdentifier.isDeviceSpecificRemote(name) { return false }
            if name.hasPrefix(".enter-space-serve-") { return false }
            if name.hasSuffix(".flash-previewer") { return false }
            return true
        }
    }

    /// User-facing preview of where the encrypted data will land. Shown below
    /// the path field so the user can verify the composition before submitting.
    private var destinationPreview: String {
        let path = underlyingSubpath
            .trimmingCharacters(in: .whitespaces)
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        return path.isEmpty ? "\(underlyingRemote):" : "\(underlyingRemote):\(path)"
    }

    /// All required fields present + passwords match + name doesn't collide.
    private var canSubmit: Bool {
        let trimmedName = newRemoteName.trimmingCharacters(in: .whitespaces)
        guard !trimmedName.isEmpty,
              !underlyingRemote.isEmpty,
              password.count >= 1,
              password == passwordConfirm else {
            return false
        }
        // Refuse to overwrite an existing remote with the same name. The user
        // can pick a different one; we don't want a silent clobber.
        if rcloneManager.remotes.contains(where: { $0.name == trimmedName }) {
            return false
        }
        return true
    }

    // MARK: - Submit

    /// Build params + post to rclone's `config/create`. `obscure: true` (set
    /// inside RcloneManager.createRemote) transforms the plaintext password
    /// before it hits disk; the rclone.conf encryption layer on top encrypts
    /// the whole file at rest. Filename encryption is hard-coded to "standard"
    /// because that's the right default and the wizard isn't the place to
    /// expose the tradeoff between "standard" and "obfuscate".
    private func createCryptRemote() async {
        let trimmedName = newRemoteName.trimmingCharacters(in: .whitespaces)
        guard canSubmit else { return }
        await MainActor.run {
            isCreating = true
            errorMessage = nil
        }

        let path = underlyingSubpath
            .trimmingCharacters(in: .whitespaces)
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let remoteField = path.isEmpty ? "\(underlyingRemote):" : "\(underlyingRemote):\(path)"

        let params: [String: Any] = [
            "remote": remoteField,
            "password": password,
            // password2 deliberately omitted — rclone uses a deterministic
            // default salt for filename encryption. Users who want a separate
            // filename key can set it later in rclone.conf.
            "filename_encryption": "standard",
            "directory_name_encryption": true,
        ]

        do {
            try await rcloneManager.createRemote(name: trimmedName, type: "crypt", parameters: params)
            await MainActor.run {
                isCreating = false
                // Crypt remotes are opt-in for Spotlight, so this is a
                // no-op until the user enables indexing for it — the hook
                // keeps the "crawl on source connect" rule uniform.
                SpotlightIndexManager.shared.remoteWasAdded(trimmedName)
                onCreate?(trimmedName)
                dismiss()
            }
        } catch {
            await MainActor.run {
                isCreating = false
                errorMessage = String(localized: "Could not create encrypted remote: \(error.localizedDescription)")
            }
        }
    }
}
