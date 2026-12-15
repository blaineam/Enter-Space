import SwiftUI
import MillerKit

// MARK: - Shared feedback plumbing

/// Enter Space's guided feedback templates, shared between the iOS Help sheet,
/// the macOS Help window and the dedicated macOS "Support Enter Space" window.
///
/// Enter Space deliberately keeps its own richer templates instead of
/// MillerKit's generic `SupportSection` rows: a storage app can't diagnose a
/// bug without knowing which remote/provider was involved, and the generic
/// template doesn't ask.
enum EnterSpaceFeedback {

    /// The suite-wide inbox, never a per-app alias. `enter-space@wemiller.com`
    /// was hard-coded here and was never a real mailbox — reports to it bounced
    /// silently and the sender never learned. One address, sorted on the subject
    /// line (which already names the app).
    static let supportEmail = SuiteApp.enterSpace.supportEmail

    enum Kind {
        case bug
        case feature
    }

    /// Build a `mailto:` URL to the support address pre-filled with a guided
    /// template (plus app/version/device context) so reports arrive actionable.
    static func mailtoURL(kind: Kind) -> URL? {
        // Read through AppVersion rather than a raw `Bundle.main` lookup: this
        // template is also reached from the share and Files extensions, whose
        // `Bundle.main` is the *appex*, not the app.
        let version = AppVersion.short()
        let build = AppVersion.build()
        #if os(iOS)
        let device = "\(UIDevice.current.systemName) \(UIDevice.current.systemVersion)"
        #else
        let v = ProcessInfo.processInfo.operatingSystemVersion
        let device = "macOS \(v.majorVersion).\(v.minorVersion).\(v.patchVersion)"
        #endif

        let subject: String
        let body: String
        switch kind {
        case .bug:
            subject = "Enter Space — Bug Report"
            body = """
            Hi Blaine,

            I ran into a problem with Enter Space.

            What went wrong:


            Steps to reproduce:
            1.
            2.
            3.

            What I expected to happen:


            How often it happens (always / sometimes / once):


            Which remote or provider was involved (if any):


            ——————————————
            The details below help diagnose the issue — please leave them in:
            App version: \(version) (\(build))
            Device: \(device)
            """
        case .feature:
            subject = "Enter Space — Feature Suggestion"
            body = """
            Hi Blaine,

            I have an idea for Enter Space.

            What I'd like to be able to do:


            Why it would help / the problem it solves:


            How I imagine it working:


            ——————————————
            App version: \(version) (\(build))
            Device: \(device)
            """
        }

        // Encode for a mailto query. Start from urlQueryAllowed and remove the
        // sub-delimiters that would otherwise terminate or corrupt the query.
        var allowed = CharacterSet.urlQueryAllowed
        allowed.remove(charactersIn: "&=+?#")
        let s = subject.addingPercentEncoding(withAllowedCharacters: allowed) ?? ""
        let b = body.addingPercentEncoding(withAllowedCharacters: allowed) ?? ""
        return URL(string: "mailto:\(supportEmail)?subject=\(s)&body=\(b)")
    }
}

#if os(macOS)

// MARK: - Support window (macOS)

/// The dedicated "Support Enter Space" window (`Window` scene, id `"support"`).
///
/// A real window on purpose: Enter Space can run as a menu-bar app, and a
/// menu-bar popover dismisses the instant focus moves away — which is exactly
/// what happens when a feedback flow opens Mail. Hosting this in a window means
/// the user can come back to it mid-email.
struct SupportWindowView: View {
    @Environment(\.openURL) private var openURL

    var body: some View {
        Form {
            Section {
                feedbackRow(
                    kind: .bug,
                    title: String(localized: "Report an Issue"),
                    icon: "ladybug.fill"
                )
                feedbackRow(
                    kind: .feature,
                    title: String(localized: "Suggest a Feature"),
                    icon: "lightbulb.fill"
                )
                // Renders nothing when the app is running in English, so it can
                // sit here unconditionally. Its sheet attaches to this window,
                // which is why the support UI must be a window and not the
                // menu-bar popover.
                TranslationFeedbackButton(app: .enterSpace)
            } header: {
                Text("Feedback & Support")
            } footer: {
                // The ask, stated plainly: people assume a solo developer
                // already knows the app is broken.
                Text("I can't fix what I don't know about. Questions, bugs, or ideas — email \(EnterSpaceFeedback.supportEmail) and one person reads every message. A fix for you is a fix for everyone.")
            }

            LoveThisAppSection(app: .enterSpace)
            // The support window showed no version or privacy row.
            AboutSection(app: .enterSpace)
        }
        .formStyle(.grouped)
        .frame(minWidth: 420, idealWidth: 480, minHeight: 420)
        .navigationTitle(Text("Support Enter Space"))
    }

    private func feedbackRow(kind: EnterSpaceFeedback.Kind, title: String, icon: String) -> some View {
        Button {
            if let url = EnterSpaceFeedback.mailtoURL(kind: kind) {
                openURL(url)
            }
        } label: {
            HStack {
                Image(systemName: icon)
                    .foregroundColor(.accentColor)
                Text(title)
                    .foregroundColor(.primary)
                Spacer()
                Image(systemName: "envelope")
                    .foregroundColor(.secondary)
                    .font(.caption)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

#endif
