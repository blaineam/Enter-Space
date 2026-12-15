//
//  FSKitOnboarding.swift
//  Enter Space
//
//  First-run guidance for the FSKit consent gate.
//
//  WHY THIS EXISTS
//  ---------------
//  An FSKit module cannot mount until the user enables it in
//
//      System Settings → General → Login Items & Extensions
//                      → File System Extensions
//
//  There is no API to flip that switch, and that is deliberate: loading a
//  filesystem module is privileged, so the gate belongs to the person at the
//  keyboard. `pluginkit -e use` is NOT an equivalent — it returns 0 and flips
//  the module to `+` in `pluginkit -m` while FSKit still refuses the mount
//  (docs/FSKIT.md §3.6, §5.6). FSKit keeps its own enablement state.
//
//  Until now the app said nothing about any of this. Setting a remote to
//  "FSKit (POSIX)" simply did nothing, and the failure surfaced — if at all —
//  as one of:
//
//      mount: Unable to invoke task
//      Module com.blainemiller.ReSpace.FSKit is disabled!
//      loadResource … Error Domain=NSPOSIXErrorDomain Code=35   (EAGAIN)
//
//  none of which names the switch that fixes it. That gap cost seven separate
//  trips to System Settings during development. This file closes it.
//
//  THE ROW IS NOT LABELLED "ENTER SPACE"
//  -------------------------------------
//  Worth stating loudly, because the previous error copy in FSKitDirectMount
//  got this wrong and sent the user looking for a row that does not exist. The
//  File System Extensions list labels each row with the **module bundle's
//  CFBundleDisplayName**, which for us is set by
//  `INFOPLIST_KEY_CFBundleDisplayName = EnterSpaceFSKit` — so the row reads
//  "EnterSpaceFSKit", and in the isolated test variant "Enter Space FSKit
//  Test" (Scripts/build-fskit-test-variant.sh:149). Neither says "Enter Space".
//
//  Among Apple's own entries — exfat, msdos, ftp, DeviceFS — a row named after
//  a build target is genuinely easy to miss, so `moduleDisplayName` reads the
//  real value off the embedded appex at runtime rather than hardcoding it, and
//  the sheet draws a picture of the row.
//

import Foundation

/// Identity of the onboarding WINDOW.
///
/// This flow used to be a `.sheet(item:)` on ContentView, and on macOS
/// ContentView renders inside the `MenuBarExtra` popover — so the whole thing
/// appeared clipped inside a menu-bar panel. For most sheets that is merely
/// cramped. For THIS one it is fatal: every step sends the user to System
/// Settings, and a popover dismisses the instant focus leaves the app. The
/// instructions disappeared at the exact moment the user left to follow them,
/// and there was nothing to come back to. Same reasoning that moved Recovery
/// Confidence and Time Portal out of sheets, with the popover making it worse.
///
/// Declared outside the `os(macOS)` gate below because ContentView's body is
/// shared with iOS; the window scene itself is macOS-only.
enum FSKitOnboardingWindow {
    static let id = "fskit-onboarding-window"
}

extension Notification.Name {
    /// Posted when something outside the UI — currently the launch-time
    /// reconcile — finds that FSKit consent is missing and a remote is waiting
    /// on it. `userInfo["remote"]` names one such remote, for the window's copy.
    static let fskitConsentNeeded = Notification.Name("es.fskit.consentNeeded")
}

#if os(macOS)

import SwiftUI
import AppKit
import UserNotifications

// MARK: - Consent state

/// What is standing between the user and a working FSKit mount.
///
/// These are deliberately distinct rather than collapsed into "not enabled".
/// The repair differs per state, and three of them are indistinguishable from
/// the errors the system produces — which is exactly why this feature exists.
enum FSKitConsentState: Equatable {
    /// Installed, enabled, and not known to be refusing. Mounting can proceed.
    case ready

    /// FSKit does not know about our module at all. `installedExtensions` does
    /// not list it.
    case notRegistered

    /// FSKit knows about the module and reports it turned off. The ordinary
    /// first-run state: the user has simply never flipped the switch.
    case disabled

    /// The module was enabled at some earlier build of this app and is not
    /// enabled now.
    ///
    /// This is its own state because the cause is not the user's doing and the
    /// instructions differ. Rewriting the appex changes its code signature,
    /// which **resets FSKit enablement** (docs/FSKIT.md §6.1) — so every app
    /// update silently revokes consent. Worse, the extension only re-registers
    /// when the app is launched, and System Settings caches the extension list
    /// when its pane opens, so a user who updates and goes straight to the pane
    /// can find no row at all and no error anywhere.
    case resetByUpdate

    /// FSKit reports the module as **enabled** and the system refused to start
    /// it anyway.
    ///
    /// Not hypothetical and not rare — it has bitten three times. fskitd logs
    /// `Attempt to start disabled extension` while both System Settings and
    /// `pluginkit` show the module enabled. The two consent stores genuinely
    /// disagree and the only known repair is toggling the switch off and back
    /// on. A user cannot possibly infer that from "Operation not permitted".
    case enabledButRefused

    /// FSKit could not be asked. Payload is the underlying reason.
    case indeterminate(String)

    /// True when the user has to do something before a mount can succeed.
    var needsUserAction: Bool {
        switch self {
        case .ready, .indeterminate: return false
        case .notRegistered, .disabled, .resetByUpdate, .enabledButRefused: return true
        }
    }
}

// MARK: - Detection

/// Detects the consent state and remembers just enough history to tell
/// "never enabled" apart from "was enabled until this app updated".
///
/// Deliberately thin: the authoritative check is `FSKitDirectMount.moduleState()`,
/// which asks FSKit directly via `FSModuleIdentity.isEnabled` (macOS 15.4+, no
/// selector shim needed). This type does not re-implement any of that — it adds
/// the two things FSKit cannot tell us: whether consent was lost to an update,
/// and whether a mount was refused despite FSKit claiming the module is on.
@MainActor
final class FSKitConsent: ObservableObject {
    static let shared = FSKitConsent()

    @Published private(set) var state: FSKitConsentState = .indeterminate("not yet checked")

    /// True when System Settings was already running at the moment we sent the
    /// user there.
    ///
    /// This matters because the File System Extensions pane snapshots the
    /// extension list when it opens and does not refresh it. An already-open
    /// System Settings can therefore show a stale list with our row missing,
    /// with nothing on screen to suggest anything is wrong. When this is true
    /// the sheet tells the user to quit and reopen System Settings.
    @Published private(set) var settingsWasAlreadyOpen = false

    /// Remote whose mount is blocked waiting for the user to enable the module,
    /// latched until something presents the onboarding sheet for it.
    ///
    /// `.fskitConsentNeeded` is a plain notification, and the launch-time mount
    /// posts it long before any UI exists to observe it — the only observer
    /// lives in ContentView, which does not instantiate until the menu-bar
    /// popover first renders. So the launch post went nowhere, every time, and
    /// the volume just never appeared. Latching it here makes the signal
    /// survive until there is somebody to receive it: whoever presents the
    /// sheet drains this, so opening the popover minutes later still explains
    /// the problem instead of showing a silently absent volume.
    @Published private(set) var pendingConsentRemote: String?

    /// Latch a blocked mount and tell the user now, without requiring them to
    /// open the popover to find out.
    func noteConsentBlocked(remote: String) {
        pendingConsentRemote = remote
        postConsentUserNotification()
    }

    /// Consume the latch. Returns the remote if one was waiting.
    func takePendingConsentRemote() -> String? {
        defer { pendingConsentRemote = nil }
        return pendingConsentRemote
    }

    /// Remote the onboarding window is currently explaining.
    ///
    /// A window scene is built by SwiftUI, not by the call site, so it cannot
    /// be handed the remote name the way `.sheet(item:)` handed it to the
    /// sheet. The opener parks it here and the window reads it. Published so a
    /// second consent block for a different remote re-titles the window that is
    /// already open rather than opening a second one.
    @Published private(set) var onboardingRemote: String?

    /// Park the remote for the window, then open it.
    func beginOnboarding(remote: String) {
        onboardingRemote = remote.isEmpty ? nil : remote
    }

    /// A menu-bar app that fails to mount at launch has no window to put an
    /// error in, so without this the failure is genuinely undiscoverable — the
    /// user just finds a missing folder some time later.
    private func postConsentUserNotification() {
        let content = UNMutableNotificationContent()
        content.title = "Enter Space can't mount your volume"
        content.body = "Turn on \"\(moduleDisplayName)\" in System Settings → General → "
            + "Login Items & Extensions → File System Extensions, then open Enter Space."
        content.sound = nil
        UNUserNotificationCenter.current().add(
            UNNotificationRequest(
                // Fixed identifier: re-posting on every launch coalesces into
                // one notification rather than stacking a new one each time.
                identifier: "fskit-consent-needed", content: content, trigger: nil))
    }

    private let defaults = UserDefaults.standard

    /// Identity of the build whose module we last observed enabled.
    private static let lastEnabledStampKey = "fskit.consent.lastEnabledStamp"
    /// Build identity for which we saw the enabled-but-refused divergence.
    /// Stamped rather than a plain flag so it clears itself on the next build.
    private static let refusedStampKey = "fskit.consent.refusedStamp"

    private init() {}

    // MARK: Build identity

    /// A value that changes whenever the embedded appex changes on disk.
    ///
    /// CFBundleVersion alone is not enough. A shipped update always bumps it,
    /// but a **local rebuild usually does not** — and a local rebuild resets
    /// FSKit consent just as thoroughly, because what actually invalidates
    /// consent is the appex's code signature changing. Folding in the appex
    /// Info.plist's modification date catches both cases with one comparison.
    private var appexStamp: String {
        let version = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "?"
        guard let plist = appexBundleURL?.appendingPathComponent("Contents/Info.plist"),
              let attrs = try? FileManager.default.attributesOfItem(atPath: plist.path),
              let modified = attrs[.modificationDate] as? Date else {
            return version
        }
        return "\(version)|\(Int(modified.timeIntervalSince1970))"
    }

    /// URL of the embedded EnterSpaceFSKit appex, located by bundle identifier
    /// rather than by filename.
    ///
    /// Identifier-matching is what makes this correct in the isolated test
    /// variant, where every target is re-identified under `…ReSpace.fskittest`
    /// but the appex keeps its original filename.
    private var appexBundleURL: URL? {
        let extensionsDir = Bundle.main.bundleURL
            .appendingPathComponent("Contents/Extensions", isDirectory: true)
        guard let entries = try? FileManager.default.contentsOfDirectory(
            at: extensionsDir, includingPropertiesForKeys: nil) else { return nil }
        return entries.first { url in
            Bundle(url: url)?.bundleIdentifier == FSKitDirectMount.extensionBundleID
        }
    }

    /// The label the File System Extensions list will actually show for our
    /// module — read from the embedded appex, not assumed.
    ///
    /// See the file header: this is "EnterSpaceFSKit" in production and "Enter
    /// Space FSKit Test" in the isolated variant, and never "Enter Space". The
    /// fallback matches the value in project.pbxproj.
    var moduleDisplayName: String {
        guard let url = appexBundleURL, let bundle = Bundle(url: url) else {
            return "EnterSpaceFSKit"
        }
        let info = bundle.infoDictionary
        return (info?["CFBundleDisplayName"] as? String)
            ?? (info?["CFBundleName"] as? String)
            ?? "EnterSpaceFSKit"
    }

    // MARK: Detection

    /// Ask FSKit what the current state is, and classify it.
    ///
    /// Deliberately NOT gated on `FSKitDirectMount.isSupportedOS` (macOS 27).
    /// That check answers "can the app mount its own volume without the
    /// helper?", which is a different question. The consent gate applies to
    /// **both** mount routes: the helper's `mount -F` is refused just as flatly
    /// when the module is disabled — that is precisely how the gate was first
    /// hit, on the helper route (docs/FSKIT.md §3.5, §3.6). Gating here would
    /// have left every pre-27 user with the exact silent failure this whole
    /// feature exists to remove.
    ///
    /// `FSModuleIdentity.isEnabled` is macOS 15.4+ and needs no shim, so
    /// detection works everywhere FSKit does; `moduleState()` reports
    /// `.unknown` below that and we surface it as indeterminate.
    @discardableResult
    func refresh() async -> FSKitConsentState {
        let stamp = appexStamp
        let previouslyEnabledStamp = defaults.string(forKey: Self.lastEnabledStampKey)
        // "Consent was lost to an update" is only a claim we can make if we
        // ever actually saw it enabled, and saw it at a *different* build.
        let consentLostToUpdate = previouslyEnabledStamp != nil && previouslyEnabledStamp != stamp

        // Log the INPUTS, not just the verdict. When a user reports "it stopped
        // mounting", the stamp comparison is the whole story — `.resetByUpdate`
        // vs `.disabled` is decided entirely by these two strings, and without
        // them in the log the classification cannot be second-guessed.
        FSKitLog.info(
            "consent: appexStamp=\(stamp) lastEnabledStamp=\(previouslyEnabledStamp ?? "<none>") "
            + "refusedStamp=\(defaults.string(forKey: Self.refusedStampKey) ?? "<none>") "
            + "consentLostToUpdate=\(consentLostToUpdate) "
            + "appexFound=\(appexBundleURL != nil) moduleDisplayName=\"\(moduleDisplayName)\" "
            + "extensionBundleID=\(FSKitDirectMount.extensionBundleID)")

        FSKitLog.info("consent: asking FSKit for module state (FSClient.installedExtensions)…")
        let module = await FSKitDirectMount.moduleState()
        FSKitLog.info("consent: FSKit module state = \(module)")

        switch module {
        case .enabled:
            if defaults.string(forKey: Self.refusedStampKey) == stamp {
                state = .enabledButRefused
            } else {
                defaults.set(stamp, forKey: Self.lastEnabledStampKey)
                state = .ready
            }

        case .disabled:
            state = consentLostToUpdate ? .resetByUpdate : .disabled

        case .notInstalled:
            // Registration is driven by LaunchServices seeing the app, so a
            // freshly-updated app can briefly report this even while running.
            // If we have prior history at another build, that is the update
            // path, and the advice ("relaunch, then re-enable") is the same.
            state = consentLostToUpdate ? .resetByUpdate : .notRegistered

        case .unknown(let why):
            state = .indeterminate(why)
        }
        FSKitLog.info("consent: resolved state = \(state)")
        return state
    }

    /// Record that a mount was refused with a permission error while FSKit
    /// reported the module as enabled.
    ///
    /// Called from the mount path, which is the only place with the evidence:
    /// the divergence is invisible to `isEnabled` by definition. Stamped
    /// against the current build so a rebuild clears it rather than leaving the
    /// user permanently told to re-toggle.
    func noteMountRefusedWhileEnabled() {
        defaults.set(appexStamp, forKey: Self.refusedStampKey)
        state = .enabledButRefused
    }

    /// Clear the refusal stamp after a mount succeeds.
    func noteMountSucceeded() {
        defaults.removeObject(forKey: Self.refusedStampKey)
        defaults.set(appexStamp, forKey: Self.lastEnabledStampKey)
        state = .ready
    }

    // MARK: Sending the user to System Settings

    /// Open System Settings at the File System Extensions list.
    ///
    /// Notes whether System Settings was already running first — see
    /// `settingsWasAlreadyOpen` for why a stale pane is a real failure mode
    /// rather than a cosmetic one.
    func openSettings() {
        settingsWasAlreadyOpen = NSWorkspace.shared.runningApplications.contains {
            $0.bundleIdentifier == "com.apple.systempreferences"
        }
        FSKitDirectMount.openExtensionSettings()
    }
}

// MARK: - The onboarding window

/// Explains the consent gate and walks the user through it.
///
/// Re-checks whenever the app comes back to the front, which is the natural
/// moment: the user has just been in System Settings. On success it calls
/// `onReady` — the caller uses that to go ahead with the mount the user
/// originally asked for, so enabling the extension completes the action they
/// started rather than leaving them to repeat it.
struct FSKitEnableView: View {
    /// Remote the user was switching when this came up, for context in the copy.
    /// Empty when the block was latched at launch and the remote is unknown.
    let remoteName: String
    /// Invoked once the module is confirmed usable.
    let onReady: () -> Void

    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var consent = FSKitConsent.shared
    @State private var isChecking = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header

            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    Text(explanation)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)

                    if consent.state == .disabled || consent.state == .resetByUpdate {
                        FileSystemExtensionsRowPreview(
                            moduleName: consent.moduleDisplayName,
                            isOn: false
                        )
                    }

                    if consent.settingsWasAlreadyOpen {
                        calloutBox(
                            icon: "exclamationmark.triangle.fill",
                            tint: .orange,
                            text: "System Settings was already open. It caches the extension "
                                + "list when the pane opens, so \"\(consent.moduleDisplayName)\" "
                                + "may not appear even though it is installed. Quit System "
                                + "Settings completely and reopen it."
                        )
                    }

                    if case .indeterminate(let why) = consent.state {
                        calloutBox(icon: "questionmark.circle.fill", tint: .secondary,
                                   text: "Could not read the extension's state: \(why)")
                    }
                }
                .padding(20)
            }

            Divider()
            footer
        }
        .frame(width: 480)
        .frame(minHeight: 420)
        .task { await recheck() }
        // The user leaves for System Settings and comes back. That return is
        // the signal — no polling, no "I've done it" button to get wrong.
        .onReceive(NotificationCenter.default.publisher(
            for: NSApplication.didBecomeActiveNotification)) { _ in
            Task { await recheck() }
        }
    }

    // MARK: Pieces

    private var header: some View {
        HStack(alignment: .top, spacing: 14) {
            Image(systemName: headerIcon)
                .font(.system(size: 30))
                .foregroundStyle(headerTint)
                .frame(width: 38)
            VStack(alignment: .leading, spacing: 4) {
                Text(title).font(.headline)
                Text(subjectLine)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
        }
        .padding(20)
    }

    /// Reads as a sentence either way. The launch-time latch can arrive without
    /// a remote name, and "\u{00A0}is set to mount as a POSIX volume." was the
    /// result.
    private var subjectLine: String {
        remoteName.isEmpty
            ? "A remote is set to mount as a POSIX volume."
            : "\(remoteName) is set to mount as a POSIX volume."
    }

    private var footer: some View {
        HStack {
            if isChecking {
                ProgressView().controlSize(.small)
                Text("Checking…").font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            Button("Not Now") { dismiss() }
                .keyboardShortcut(.cancelAction)
            if consent.state.needsUserAction {
                Button(primaryButtonTitle) { consent.openSettings() }
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(16)
    }

    private func calloutBox(icon: String, tint: Color, text: String) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: icon).foregroundStyle(tint)
            Text(text)
                .font(.callout)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(tint.opacity(0.10), in: RoundedRectangle(cornerRadius: 8))
    }

    // MARK: Copy, per state

    private var title: String {
        switch consent.state {
        case .ready:             return "File System Extension Enabled"
        case .disabled:          return "Enable the Enter Space File System Extension"
        case .notRegistered:     return "File System Extension Not Registered"
        case .resetByUpdate:     return "Re-enable After Updating"
        case .enabledButRefused: return "The System Refused to Start the Extension"
        case .indeterminate:     return "Checking the File System Extension"
        }
    }

    private var headerIcon: String {
        switch consent.state {
        case .ready:             return "checkmark.circle.fill"
        case .indeterminate:     return "hourglass.circle.fill"
        default:                 return "exclamationmark.triangle.fill"
        }
    }

    private var headerTint: Color {
        switch consent.state {
        case .ready:                          return .green
        case .indeterminate:                  return .secondary
        default:                              return .orange
        }
    }

    private var primaryButtonTitle: String {
        consent.state == .notRegistered ? "Open System Settings Anyway" : "Open System Settings"
    }

    /// The body copy. Each state names its actual cause and its actual repair —
    /// the whole point of separating them.
    private var explanation: String {
        let name = consent.moduleDisplayName
        switch consent.state {
        case .ready:
            return "The extension is enabled. \(remoteName) will be mounted as a POSIX "
                + "volume under /Volumes."

        case .disabled:
            return """
            macOS requires your permission before an app can provide a file system. There \
            is no way for Enter Space to grant this itself — the switch is the security \
            gate, so it has to be you.

            Open System Settings → General → Login Items & Extensions, click the ⓘ next to \
            File System Extensions, and turn on the row named "\(name)".

            The row is labelled after the extension, not "Enter Space", and it sits among \
            Apple's own entries (exfat, msdos, ftp, DeviceFS) — it is easy to scroll past.
            """

        case .notRegistered:
            return """
            macOS has no record of the Enter Space file system extension, so no row for it \
            will appear in System Settings yet.

            The extension registers when Enter Space launches from its installed location. \
            Quit Enter Space and open it again from the Applications folder, then try this \
            once more. If the app was moved or copied recently, moving it back to \
            /Applications and relaunching is what re-registers it.
            """

        case .resetByUpdate:
            return """
            Updating Enter Space re-signs the file system extension, and macOS treats a \
            re-signed extension as a new one — so the permission you granted before was \
            reset. Nothing is wrong with your Mac, and there is no error to find.

            Two things to know, because together they make this confusing:

            • The extension only re-registers when Enter Space is launched. If you have not \
            relaunched since updating, quit and reopen it first.

            • System Settings caches the extension list when the pane opens. If it is \
            already open, quit System Settings completely and reopen it, or the row will \
            not be there.

            Then turn "\(name)" back on.
            """

        case .enabledButRefused:
            return """
            System Settings reports "\(name)" as enabled, but macOS refused to start it — \
            fskitd logged "Attempt to start disabled extension". macOS keeps two separate \
            records of this permission and they have fallen out of step. This is a known \
            macOS quirk, not a problem with your settings or with Enter Space.

            The fix is to force them back into agreement: in System Settings → General → \
            Login Items & Extensions → File System Extensions, turn "\(name)" OFF, then ON \
            again. Toggling it is what re-syncs the two records; simply checking that it \
            looks enabled will not.
            """

        case .indeterminate:
            return "Enter Space is asking macOS about the file system extension."
        }
    }

    // MARK: Behaviour

    /// Re-detect, and if we are good, do the thing the user actually asked for.
    ///
    /// Proceeding automatically is the point of re-checking here. The user set
    /// a remote to FSKit; being sent to System Settings was an interruption, so
    /// coming back should finish the job rather than hand them a second button.
    private func recheck() async {
        isChecking = true
        let result = await consent.refresh()
        isChecking = false

        if result == .ready {
            onReady()
            dismiss()
        }
    }
}

// MARK: - Window host

/// Scene content for `FSKitOnboardingWindow`.
///
/// Exists so the window can be a plain `Window` (singleton, focused on repeat
/// opens) while still showing the right remote: the opener parks the name on
/// `FSKitConsent` and this reads it, because a scene cannot be handed
/// arguments the way `.sheet(item:)` handed them to the old sheet.
struct FSKitOnboardingWindowView: View {
    @ObservedObject private var consent = FSKitConsent.shared

    var body: some View {
        FSKitEnableView(remoteName: consent.onboardingRemote ?? "") {
            // Consent confirmed — carry out the mount the user asked for, so
            // enabling the extension finishes the action they started instead
            // of making them set the mode again.
            FSKitMountManager.shared.reconcile(force: true)
        }
    }
}

// MARK: - Row illustration

/// A drawing of the File System Extensions list, with our row called out.
///
/// This exists because "turn on the row named EnterSpaceFSKit" is still hard to
/// act on when the list is four Apple entries with similar-looking names and no
/// icons. Showing the shape of the thing to look for is faster to act on than
/// any sentence, and it makes the point that the row is *not* called
/// "Enter Space" without having to belabour it in prose.
private struct FileSystemExtensionsRowPreview: View {
    let moduleName: String
    let isOn: Bool

    /// Apple's own modules, shown greyed out for context. These are the entries
    /// actually present on a stock macOS 26/27 system (docs/FSKIT.md §3.5).
    private let systemModules = ["DeviceFS", "exfat", "ftp", "msdos"]

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Look for this row:")
                .font(.caption.weight(.medium))
                .foregroundStyle(.secondary)

            VStack(spacing: 0) {
                row(name: moduleName, on: isOn, highlighted: true)
                ForEach(systemModules, id: \.self) { name in
                    Divider().padding(.leading, 12)
                    row(name: name, on: true, highlighted: false)
                }
            }
            .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 8))
            .overlay(
                RoundedRectangle(cornerRadius: 8)
                    .stroke(.quaternary, lineWidth: 1)
            )
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(
            "Illustration of the File System Extensions list. The row to turn on is named "
            + "\(moduleName), shown above Apple's own entries: "
            + systemModules.joined(separator: ", ")
        )
    }

    private func row(name: String, on: Bool, highlighted: Bool) -> some View {
        HStack {
            Text(name)
                .font(.callout)
                .fontWeight(highlighted ? .semibold : .regular)
                .foregroundStyle(highlighted ? .primary : .secondary)
            Spacer()
            // A non-interactive stand-in for the switch. Deliberately not a real
            // Toggle: nothing here can change the setting, and offering a
            // control that looks like it can would be a lie.
            Capsule()
                .fill(on ? Color.accentColor : Color(nsColor: .quaternaryLabelColor))
                .frame(width: 26, height: 15)
                .overlay(
                    Circle()
                        .fill(.white)
                        .padding(1.5)
                        .frame(width: 15, height: 15)
                        .offset(x: on ? 5.5 : -5.5)
                )
                .opacity(highlighted ? 1 : 0.5)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(highlighted ? Color.accentColor.opacity(0.12) : .clear)
    }
}

#endif // os(macOS)
