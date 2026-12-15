//
//  ICloudChoiceView.swift
//  Enter Space
//
//  Asked once, before the first storage account is added: sync the app's
//  configuration and passwords across Apple devices through iCloud, or keep
//  all of it on this device.
//

import SwiftUI

struct ICloudChoiceView: View {
    /// Called after the choice is stored.
    var onDone: () -> Void

    @State private var useICloud = true
    @State private var showEncryption = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                Image(systemName: "icloud.and.arrow.up.and.arrow.down")
                    .font(.system(size: 38))
                    .foregroundStyle(.tint)
                    .accessibilityHidden(true)

                Text("Use iCloud across your devices?")
                    .font(.title2.bold())

                Text("Choose before you add your first storage account. You can change this later in Advanced settings.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)

                option(
                    selected: useICloud,
                    title: "Sync with iCloud",
                    detail: "Your storage accounts, configuration and passwords are available on every Apple device signed in to your Apple Account, including Apple TV.",
                    symbol: "icloud"
                ) { useICloud = true }

                option(
                    selected: !useICloud,
                    title: "Keep on this device only",
                    detail: "Your configuration and passwords never sync through iCloud. Each device is set up separately, and Apple TV can't see your accounts.",
                    symbol: "internaldrive"
                ) { useICloud = false }

                callout(
                    symbol: "key.fill",
                    title: "Credentials stay in Keychain",
                    text: "Every other sensitive credential, such as SSH keys, access tokens and serve passwords, is stored in the Keychain either way. This choice only decides whether the Keychain syncs it to your other devices."
                )

                callout(
                    symbol: "lock.doc.fill",
                    title: "Add a layer: encrypt your configuration",
                    text: "If you haven't turned on Advanced Data Protection for iCloud, set a configuration password so your rclone.conf is encrypted before it syncs or sits on disk. You can also do this later in Advanced settings."
                )

                DisclosureGroup("Set a configuration password now", isExpanded: $showEncryption) {
                    RcloneConfEncryptionSectionContent()
                        .padding(.top, 8)
                }

                Button {
                    SharedData.iCloudSyncEnabled = useICloud
                    SharedData.iCloudChoiceMade = true
                    onDone()
                } label: {
                    Text("Continue")
                        .font(.headline)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 6)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
            }
            .padding(24)
            .frame(maxWidth: 560)
            .frame(maxWidth: .infinity)
        }
        #if os(macOS)
        .frame(minWidth: 520, minHeight: 560)
        #endif
    }

    private func option(selected: Bool, title: String, detail: String, symbol: String,
                        action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: symbol)
                    .font(.title3)
                    .frame(width: 28)
                VStack(alignment: .leading, spacing: 4) {
                    Text(title).font(.headline)
                    Text(detail)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 8)
                Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                    .foregroundStyle(selected ? AnyShapeStyle(.tint) : AnyShapeStyle(.secondary))
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 14).fill(Color.primary.opacity(selected ? 0.10 : 0.04)))
            .overlay(RoundedRectangle(cornerRadius: 14).stroke(selected ? Color.accentColor : .clear, lineWidth: 1.5))
            .contentShape(RoundedRectangle(cornerRadius: 14))
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func callout(symbol: String, title: String, text: String) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: symbol)
                .frame(width: 28)
                .foregroundStyle(.tint)
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.subheadline.weight(.semibold))
                Text(text)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

extension View {
    /// Shows the iCloud question once, before the first remote is added.
    /// Installs that already hold remotes keep syncing and are not asked.
    func iCloudChoiceGate(existingRemoteCount: Int) -> some View {
        modifier(ICloudChoiceGate(existingRemoteCount: existingRemoteCount))
    }
}

private struct ICloudChoiceGate: ViewModifier {
    let existingRemoteCount: Int
    @State private var asking = false

    func body(content: Content) -> some View {
        // UI-test mode keeps the question out of the add-remote flow (it covers the whole screen);
        // `-UITestShowICloudChoice` brings it back for a test that drives the question itself.
        let skippedForUITests = ESUITestMode.isActive && !ESUITestMode.flag("-UITestShowICloudChoice")
        let needsAnswer = !SharedData.iCloudChoiceMade && existingRemoteCount == 0 && !skippedForUITests
        content
            .onAppear {
                if existingRemoteCount > 0 && !SharedData.iCloudChoiceMade {
                    SharedData.iCloudChoiceMade = true   // already syncing; default stays ON
                } else if needsAnswer {
                    asking = true
                }
            }
            #if os(macOS)
            .sheet(isPresented: $asking) {
                ICloudChoiceView { asking = false }.interactiveDismissDisabled()
            }
            #else
            .fullScreenCover(isPresented: $asking) {
                ICloudChoiceView { asking = false }.interactiveDismissDisabled()
            }
            #endif
    }
}
