//
//  RecoveryGuideView.swift
//  Enter Space
//
//  Static educational sheet that walks the user through the 3-2-1 backup
//  strategy and disaster recovery — how to get your data back after losing a
//  device. Reached from:
//    - The wizard's final step ("Read the Recovery guide" CTA)
//    - The ⋯ menu in Scheduled Syncs (planned)
//    - The Help tab (planned)
//
//  Content is intentionally flat (no app state, no async work) so it loads
//  instantly on any device and can be shown even when the rclone server isn't
//  reachable — useful when the user is actually IN a recovery scenario.
//

import SwiftUI

struct RecoveryGuideView: View {
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {

                    // Hero
                    VStack(alignment: .leading, spacing: 10) {
                        Image(systemName: "lifepreserver.fill")
                            .font(.system(size: 48))
                            .foregroundStyle(.tint)
                        Text("Recovery Guide")
                            .font(.largeTitle.weight(.bold))
                        Text("How to recover your data on a new device, and how the 3-2-1 strategy makes sure you can.")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }

                    Divider()

                    // 3-2-1 explainer
                    SectionBlock(
                        icon: "externaldrive.connected.to.line.below",
                        title: "The 3-2-1 strategy",
                        bullets: [
                            "**3 copies** of important data (the live copy + 2 backups).",
                            "**2 different media types** — a USB SSD plus a cloud, for instance. Doesn't have to be 'tape vs disk'; the point is no single failure mode kills both.",
                            "**1 copy offsite** — physically separate from the live copy. A cloud backup is offsite by default; a local-only backup is not.",
                            "Encrypt destinations you don't control. Use rclone crypt (the Enter Space wizard's encrypted remote helper sets this up in one screen)."
                        ]
                    )

                    // Restoring on a new Mac/iPhone
                    SectionBlock(
                        icon: "laptopcomputer.and.iphone",
                        title: "Recovering on a fresh device",
                        bullets: [
                            "Install Enter Space from the App Store on the new device.",
                            "Set the same rclone config password (you saved it somewhere safe, right?). Enter Space's encrypted rclone.conf travels with the user — same password unlocks remotes everywhere.",
                            "Sign in to any OAuth-based remotes again (Dropbox, Google Drive, etc.) — tokens don't transfer.",
                            "For crypt remotes, enter the same encryption password you used at setup. **There is no recovery** for a forgotten crypt password.",
                            "Browse your remotes in Files (iOS) / Finder (macOS) via Enter Space's File Provider, or in the Enter Space app directly. Drag what you need to local storage.",
                            "For files that were edited and you need an OLDER version: right-click the path → Open Time Portal → pick a date."
                        ]
                    )

                    // Time Portal
                    SectionBlock(
                        icon: "clock.arrow.circlepath",
                        title: "Using Time Portal",
                        bullets: [
                            "Time Portal browses the `.previous-versions/<date>/` snapshots produced by every backup-dir-enabled sync.",
                            "Right-click a file or folder in Enter Space → **Open Time Portal**. The view shows every snapshot that touched that path.",
                            "Pick a date from the timeline and **restore the files or folders to any location you want, including their original location** if that's where you need them.",
                            "Snapshot retention is set per-sync — default 30 days. Tighten or extend in the sync's editor.",
                            "For a backed-up path, you can also right-click outside Enter Space (Finder share menu) → Enter Space → **Open in Time Portal** to jump straight to that file's history."
                        ]
                    )

                    // What's NOT recoverable
                    SectionBlock(
                        icon: "exclamationmark.triangle.fill",
                        title: "What this WON'T restore",
                        tintColor: .orange,
                        bullets: [
                            "**iCloud Photos** can't be restored automatically — Apple syncs whatever's on your account. If you set up the Photos Backup sync, your originals + edits + metadata are at the destination; copy them back into Photos manually.",
                            "**iCloud Drive** files are sync, not backup. The iCloud Drive backup sync gives you a way to retrieve files, but you import them yourself.",
                            "**System settings, login items, keychain** — not covered by file-level backups. Use Time Machine or migration assistant for those if you want full restore."
                        ]
                    )

                    // Save your config!
                    SectionBlock(
                        icon: "key.fill",
                        title: "Save your config password",
                        tintColor: .red,
                        bullets: [
                            "Enter Space encrypts your rclone.conf with a password you set. Without that password, none of your remotes will unlock on a new device.",
                            "Store it in a password manager (1Password, Bitwarden, Apple Passwords). Don't only keep it on the device that holds the backup.",
                            "For crypt remotes, your encryption password is **separate** from the rclone.conf password. Save both."
                        ]
                    )

                    Spacer(minLength: 12)
                }
                .padding(20)
                .frame(maxWidth: 700)
                .frame(maxWidth: .infinity, alignment: .center)
            }
            .navigationTitle("Recovery")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            // iOS sheets need their own dismiss affordance — macOS uses the
            // window's native close button instead.
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
            #endif
        }
    }
}

// MARK: - Section block helper

private struct SectionBlock: View {
    let icon: String
    let title: String
    var tintColor: Color = .accentColor
    let bullets: [String]

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                Image(systemName: icon)
                    .font(.title3)
                    .foregroundStyle(tintColor)
                // title/bullets are English catalog keys held as String —
                // resolve through the string catalog at display time.
                Text(verbatim: NSLocalizedString(title, tableName: "Localizable", bundle: .main, value: title, comment: ""))
                    .font(.title3.weight(.semibold))
            }
            VStack(alignment: .leading, spacing: 6) {
                ForEach(bullets.indices, id: \.self) { i in
                    HStack(alignment: .top, spacing: 8) {
                        Image(systemName: "circle.fill")
                            .font(.system(size: 6))
                            .foregroundStyle(tintColor)
                            .padding(.top, 6)
                        // NSLocalizedString: reliable variable-key catalog lookup
                        Text(.init(NSLocalizedString(bullets[i], tableName: "Localizable", bundle: .main, value: bullets[i], comment: "")))
                            .font(.callout)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
        }
        .padding(14)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(.regularMaterial)
        )
    }
}
