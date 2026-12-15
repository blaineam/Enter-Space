//
//  RcloneConfEncryptionSection.swift
//  EnterSpace
//
//  Settings UI for the user-supplied rclone.conf encryption password.
//
//  See `RcloneConfPasswordManager` for the storage / cache plumbing — this
//  view only handles input + persistence + status. The actual decrypt path
//  (rclone Go-side scryptcache integration) is a separate workstream.
//

import SwiftUI

struct RcloneConfEncryptionSectionContent: View {
    @State private var password: String = ""
    @State private var isStored: Bool = RcloneConfPasswordManager.isSet
    @State private var showPassword: Bool = false
    @State private var saveError: String?
    @State private var justSaved: Bool = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("This option allows you to encrypt your rclone.conf so that all rclone calls use the standard rclone config password to encrypt all of your remotes credentials for both internal and external rclone calls increasing the security of your use so that all secrets are stored securely in the Keychain.")
                .font(.caption)
                .foregroundStyle(.secondary)

            HStack(spacing: 8) {
                // Status indicator
                Image(systemName: isStored ? "lock.fill" : "lock.open")
                    .foregroundStyle(isStored ? .green : .secondary)
                    .frame(width: 16)

                // Password input with visibility toggle
                ZStack(alignment: .trailing) {
                    Group {
                        if showPassword {
                            TextField("Config password", text: $password)
                        } else {
                            SecureField("Config password", text: $password)
                        }
                    }
                    #if os(iOS)
                    .textFieldStyle(CapsuleInputStyle())
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    #else
                    .textFieldStyle(.plain)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .background(Color.primary.opacity(0.05))
                    .clipShape(Capsule())
                    .overlay(Capsule().stroke(Color.secondary.opacity(0.3), lineWidth: 0.5))
                    #endif
                    .onSubmit { if !password.isEmpty { save() } }

                    // Visibility toggle
                    Button {
                        showPassword.toggle()
                    } label: {
                        Image(systemName: showPassword ? "eye.slash" : "eye")
                            .foregroundStyle(.secondary)
                            .font(.system(size: 14))
                    }
                    .buttonStyle(.plain)
                    .padding(.trailing, 12)
                }

                // Save button
                Button {
                    save()
                } label: {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundColor(password.isEmpty ? .secondary : .green)
                }
                .buttonStyle(.plain)
                .disabled(password.isEmpty)

                // Clear button
                if isStored {
                    Button(role: .destructive) {
                        clear()
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(.red.opacity(0.7))
                    }
                    .buttonStyle(.plain)
                }

                if justSaved {
                    Text("Saved")
                        .font(.caption)
                        .foregroundStyle(.green)
                        .transition(.opacity)
                }
            }

            if let error = saveError {
                Text(error)
                    .font(.caption)
                    .foregroundStyle(.red)
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: RcloneConfPasswordManager.didChangeNotification)) { _ in
            isStored = RcloneConfPasswordManager.isSet
        }
    }

    private func save() {
        do {
            try RcloneConfPasswordManager.setPassword(password)
            saveError = nil
            password = ""
            isStored = true
            justSaved = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                withAnimation { justSaved = false }
            }
        } catch {
            saveError = error.localizedDescription
        }
    }

    private func clear() {
        do {
            try RcloneConfPasswordManager.clearPassword()
            password = ""
            isStored = false
            saveError = nil
        } catch {
            // Decrypt-and-save failed, but we already wiped keychain.
            // Surface the error so the user knows the file may still be
            // encrypted; next save attempt with the password re-entered
            // will re-converge.
            saveError = error.localizedDescription
            isStored = false
        }
    }
}
