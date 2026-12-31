//
//  HelpView.swift
//  EnterSpace
//

import SwiftUI
import MillerKit
#if canImport(UIKit)
import UIKit
#endif

struct HelpView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openWindow) private var openWindow
    @Environment(\.openURL) private var openURL
    @EnvironmentObject private var rcloneManager: RcloneManager
    @Binding var navigationPath: NavigationPath
    var showDoneButton: Bool = true
    @State private var selectedTopic: HelpTopic = .gettingStarted
    @State private var showingWelcomeGuide = false
    @State private var showingRecoveryGuide = false
    @State private var internalNavigationPath = NavigationPath()
    private let usesExternalPath: Bool

    init(navigationPath: Binding<NavigationPath>? = nil, showDoneButton: Bool = true, initialTopic: HelpTopic? = nil) {
        if let externalPath = navigationPath {
            self._navigationPath = externalPath
            self.usesExternalPath = true
        } else {
            self._navigationPath = .constant(NavigationPath())
            self.usesExternalPath = false
        }
        self.showDoneButton = showDoneButton
        if let topic = initialTopic {
            self._selectedTopic = State(initialValue: topic)
        }
    }

    private var effectivePath: Binding<NavigationPath> {
        usesExternalPath ? $navigationPath : $internalNavigationPath
    }

    // MARK: - Feedback & Support

    // The template lives in `EnterSpaceFeedback` (SupportWindowView.swift) so
    // the iOS Help sheet, the macOS Help window and the macOS "Support Enter
    // Space" window all send the identical guided report.
    static let supportEmail = EnterSpaceFeedback.supportEmail

    typealias FeedbackKind = EnterSpaceFeedback.Kind

    private func openFeedback(_ kind: FeedbackKind) {
        guard let url = EnterSpaceFeedback.mailtoURL(kind: kind) else { return }
        openURL(url)
    }

    enum HelpTopic: String, CaseIterable {
        case gettingStarted  = "Getting Started"
        case addingRemotes   = "Cloud Storage"
        case fileManagement  = "File Browser"
        case doppel          = "Doppel Duplicate Finder"
        case spaceInspector  = "Space Inspector"
        case codeEditor      = "Code Editor & Git"
        case gitMirror       = "Git Mirror"
        case scheduledSyncs  = "Scheduled Syncs"
        case photosBackup    = "Photos Backup"
        case fileProvider    = "Files & Finder Integration"
        case timePortal      = "Time Portal"
        case mediaGallery    = "Media & Apple TV"
        case serveAccess     = "Serve & Remote Access"
        case security        = "Security & Privacy"
        case shortcuts       = "Shortcuts & Automation"
        case plans           = "Plans & Refunds"
        case troubleshooting = "Troubleshooting"
        case legal           = "Terms & Licenses"

        var icon: String {
            switch self {
            case .gettingStarted:  return "star.fill"
            case .addingRemotes:   return "icloud.fill"
            case .fileManagement:  return "folder.fill"
            case .doppel:          return "doc.on.doc.fill"
            case .spaceInspector:  return "chart.pie.fill"
            case .codeEditor:      return "chevron.left.forwardslash.chevron.right"
            case .gitMirror:       return "arrow.triangle.branch"
            case .scheduledSyncs:  return "clock.arrow.circlepath"
            case .photosBackup:    return "photo.on.rectangle.angled"
            case .fileProvider:    return "externaldrive.connected.to.line.below.fill"
            case .timePortal:      return "clock.arrow.2.circlepath"
            case .mediaGallery:    return "play.rectangle.fill"
            case .serveAccess:     return "server.rack"
            case .security:        return "lock.shield.fill"
            case .shortcuts:       return "wand.and.stars"
            case .plans:           return "creditcard.fill"
            case .troubleshooting: return "wrench.and.screwdriver.fill"
            case .legal:           return "doc.text.fill"
            }
        }
    }

    var body: some View {
        #if os(iOS)
        if showDoneButton {
            NavigationStack(path: effectivePath) {
                helpContent
                    .toolbar {
                        ToolbarItem(placement: .navigationBarTrailing) {
                            Button("Done") { dismiss() }
                        }
                    }
                    .navigationDestination(for: HelpTopic.self) { topic in
                        topicDetailView(for: topic)
                            .navigationBarTitleDisplayMode(.large)
                    }
            }
        } else {
            NavigationStack(path: effectivePath) {
                helpContent
                    .toolbar(.hidden, for: .navigationBar)
                    .navigationDestination(for: HelpTopic.self) { topic in
                        topicDetailView(for: topic)
                            .toolbar(.hidden, for: .navigationBar)
                    }
            }
        }
        #else
        NavigationStack(path: effectivePath) {
            helpContent
                .navigationTitle("Help & Documentation")
                .toolbar {
                    if showDoneButton {
                        ToolbarItem(placement: .automatic) {
                            Button("Done") { dismiss() }
                        }
                    }
                }
                .frame(minWidth: 700, minHeight: 500)
                .navigationDestination(for: HelpTopic.self) { topic in
                    topicDetailView(for: topic)
                }
        }
        #endif
    }

    @ViewBuilder
    private var helpContent: some View {
        #if os(iOS)
        List {
            Section {
                Button(action: { showingWelcomeGuide = true }) {
                    HStack {
                        Image(systemName: "star.circle")
                            .foregroundColor(.accentColor)
                        Text("View Welcome Guide")
                            .foregroundColor(.primary)
                        Spacer()
                        Image(systemName: "chevron.right")
                            .foregroundColor(.secondary)
                            .font(.caption)
                    }
                }
                // Backup setup wizard — sits next to Welcome on Help because
                // both are guided experiences rather than reference docs.
                Button(action: {
                    NotificationCenter.default.post(name: .launchBackupSetupWizard, object: nil)
                }) {
                    HStack {
                        Image(systemName: "shield.checkered")
                            .foregroundColor(.accentColor)
                        Text("Set up Backups")
                            .foregroundColor(.primary)
                        Spacer()
                        Image(systemName: "chevron.right")
                            .foregroundColor(.secondary)
                            .font(.caption)
                    }
                }
                // Recovery guide — disaster-recovery / 3-2-1 / Time Portal
                // walkthrough. Sits next to the wizard since it's the same
                // educational family.
                Button(action: {
                    showingRecoveryGuide = true
                }) {
                    HStack {
                        Image(systemName: "lifepreserver.fill")
                            .foregroundColor(.accentColor)
                        Text("Recovery Guide")
                            .foregroundColor(.primary)
                        Spacer()
                        Image(systemName: "chevron.right")
                            .foregroundColor(.secondary)
                            .font(.caption)
                    }
                }
            }
            Section {
                ForEach(HelpTopic.allCases, id: \.self) { topic in
                    NavigationLink(value: topic) {
                        // rawValue is the English catalog key — force LocalizedStringKey
                        // so Help topic names resolve in non-English locales.
                        Label {
                            Text(verbatim: NSLocalizedString(topic.rawValue, tableName: "Localizable", bundle: .main, value: topic.rawValue, comment: ""))
                        } icon: {
                            Image(systemName: topic.icon)
                        }
                    }
                }
            }
            Section {
                Button(action: { openFeedback(.bug) }) {
                    HStack {
                        Image(systemName: "ladybug.fill")
                            .foregroundColor(.accentColor)
                        Text("Report an Issue")
                            .foregroundColor(.primary)
                        Spacer()
                        Image(systemName: "envelope")
                            .foregroundColor(.secondary)
                            .font(.caption)
                    }
                }
                Button(action: { openFeedback(.feature) }) {
                    HStack {
                        Image(systemName: "lightbulb.fill")
                            .foregroundColor(.accentColor)
                        Text("Suggest a Feature")
                            .foregroundColor(.primary)
                        Spacer()
                        Image(systemName: "envelope")
                            .foregroundColor(.secondary)
                            .font(.caption)
                    }
                }
            } header: {
                Text("Feedback & Support")
            } footer: {
                // The ask, stated plainly: people assume a solo developer already
                // knows the app is broken.
                Text("I can't fix what I don't know about. Questions, bugs, or ideas — email \(Self.supportEmail) and one person reads every message. A fix for you is a fix for everyone.")
            }

            // Enter Space keeps its own richer bug template (it asks which remote
            // was involved, which the generic one can't), so only the CTA comes
            // from MillerKit here.
            LoveThisAppSection(app: .enterSpace)
            // Help carried no version or privacy row.
            AboutSection(app: .enterSpace)
        }
        .navigationTitle("Help")
        .contentMargins(.top, showDoneButton ? 0 : 70, for: .scrollContent)
        .fullScreenCover(isPresented: $showingWelcomeGuide) {
            WelcomeView()
                .environmentObject(rcloneManager)
                .interactiveDismissDisabled()
        }
        .sheet(isPresented: $showingRecoveryGuide) {
            RecoveryGuideView()
        }
        #else
        VStack(spacing: 0) {
            Button(action: { openWindow(id: "welcome-window") }) {
                HStack {
                    Image(systemName: "star.circle")
                        .foregroundColor(.accentColor)
                    Text("View Welcome Guide")
                        .foregroundColor(.primary)
                    Spacer()
                    Image(systemName: "chevron.right")
                        .foregroundColor(.secondary)
                        .font(.caption)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 10)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            // Interactive setup wizard for scheduled syncs / backups — same
            // guided experience the iOS Help list offers at the top.
            Button(action: {
                NotificationCenter.default.post(name: .launchBackupSetupWizard, object: nil)
            }) {
                HStack {
                    Image(systemName: "shield.checkered")
                        .foregroundColor(.accentColor)
                    Text("Set up Backups & Scheduled Syncs")
                        .foregroundColor(.primary)
                    Spacer()
                    Image(systemName: "chevron.right")
                        .foregroundColor(.secondary)
                        .font(.caption)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 10)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            Button(action: { openWindow(id: "recovery-guide-window") }) {
                HStack {
                    Image(systemName: "lifepreserver.fill")
                        .foregroundColor(.accentColor)
                    Text("Recovery Guide")
                        .foregroundColor(.primary)
                    Spacer()
                    Image(systemName: "chevron.right")
                        .foregroundColor(.secondary)
                        .font(.caption)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 10)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            Divider()

            HSplitView {
                List(HelpTopic.allCases, id: \.self, selection: $selectedTopic) { topic in
                    Label {
                        Text(verbatim: NSLocalizedString(topic.rawValue, tableName: "Localizable", bundle: .main, value: topic.rawValue, comment: ""))
                    } icon: {
                        Image(systemName: topic.icon)
                    }
                        .tag(topic)
                }
                .listStyle(SidebarListStyle())
                .frame(minWidth: 200, idealWidth: 250)

                ScrollView {
                    topicDetailView(for: selectedTopic)
                        .padding()
                }
                .frame(maxWidth: .infinity)
            }

            Divider()

            // Feedback & Support — sits at the bottom of the Help window so it's
            // always reachable regardless of the selected topic.
            HStack(spacing: 16) {
                Button(action: { openFeedback(.bug) }) {
                    Label("Report an Issue", systemImage: "ladybug.fill")
                }
                Button(action: { openFeedback(.feature) }) {
                    Label("Suggest a Feature", systemImage: "lightbulb.fill")
                }
                // The full support surface (feedback templates, review/share
                // links, translation feedback) in its own window — see
                // SupportWindowView for why a window and not a popover sheet.
                Button(action: { openWindow(id: "support") }) {
                    Label("Support Enter Space", systemImage: "heart.fill")
                }
                Spacer()
                Text(Self.supportEmail)
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .textSelection(.enabled)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
        }
        #endif
    }

    /// Help topic rawValues are English catalog keys. Resolve them the same way
    /// the list rows do so navigation titles and large titles match the sidebar.
    private func localizedTopicTitle(_ topic: HelpTopic) -> String {
        NSLocalizedString(topic.rawValue, tableName: "Localizable", bundle: .main, value: topic.rawValue, comment: "")
    }

    @ViewBuilder
    private func topicDetailView(for topic: HelpTopic) -> some View {
        let title = localizedTopicTitle(topic)
        #if os(iOS)
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                if !showDoneButton {
                    Text(verbatim: title)
                        .font(.largeTitle)
                        .bold()
                }
                switch topic {
                case .gettingStarted:  GettingStartedView()
                case .addingRemotes:   AddingRemotesView()
                case .fileManagement:  FileManagementView()
                case .doppel:          DoppelHelpView()
                case .spaceInspector:  SpaceInspectorHelpView()
                case .codeEditor:      CodeEditorHelpView()
                case .gitMirror:       GitMirrorHelpView()
                case .scheduledSyncs:  ScheduledSyncsHelpView()
                case .photosBackup:    PhotosBackupHelpView()
                case .fileProvider:    FileProviderHelpView()
                case .timePortal:      TimePortalHelpView()
                case .mediaGallery:    MediaGalleryHelpView()
                case .serveAccess:     ServeAccessHelpView()
                case .security:        SecurityView()
                case .shortcuts:       ShortcutsHelpView()
                case .plans:           PlansHelpView()
                case .troubleshooting: TroubleshootingView()
                case .legal:           LegalHelpView()
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding()
        }
        .contentMargins(.top, showDoneButton ? 0 : 60, for: .scrollContent)
        .navigationTitle(title)
        #else
        VStack(alignment: .leading, spacing: 20) {
            Text(verbatim: title)
                .font(.largeTitle)
                .bold()

            switch topic {
            case .gettingStarted:  GettingStartedView()
            case .addingRemotes:   AddingRemotesView()
            case .fileManagement:  FileManagementView()
            case .doppel:          DoppelHelpView()
            case .spaceInspector:  SpaceInspectorHelpView()
            case .codeEditor:      CodeEditorHelpView()
            case .gitMirror:       GitMirrorHelpView()
            case .scheduledSyncs:  ScheduledSyncsHelpView()
            case .photosBackup:    PhotosBackupHelpView()
            case .fileProvider:    FileProviderHelpView()
            case .timePortal:      TimePortalHelpView()
            case .mediaGallery:    MediaGalleryHelpView()
            case .serveAccess:     ServeAccessHelpView()
            case .security:        SecurityView()
            case .shortcuts:       ShortcutsHelpView()
            case .plans:           PlansHelpView()
            case .troubleshooting: TroubleshootingView()
            case .legal:           LegalHelpView()
            }

            Spacer()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .navigationTitle(title)
        #endif
    }
}

// MARK: - Getting Started

struct GettingStartedView: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Welcome to Enter Space")
                .font(.title2).bold()

            Text("Enter Space is a full-featured cloud storage manager powered by rclone. Connect to over 40 providers, browse and manage files across all of them, automate syncs, and access your files directly from the Files app or Finder.")
                .fixedSize(horizontal: false, vertical: true)

            VStack(alignment: .leading, spacing: 12) {
                HelpStep(number: 1, title: "Add a Cloud Service",
                    description: "Tap the + button on the Remotes screen to connect your first cloud storage. Enter Space supports Google Drive, Dropbox, OneDrive, S3, SFTP, SMB, WebDAV, Backblaze B2, and many more.")

                HelpStep(number: 2, title: "Browse Your Files",
                    description: "Tap any remote to open its file browser. Copy, move, rename, delete, preview, and upload files across all your connected services from one place.")

                HelpStep(number: 3, title: "Enable Files App Integration",
                    description: "On iOS, go to Settings → File Provider to integrate your remotes directly into the Files app. On macOS, File Provider mounts your remotes in Finder.")

                HelpStep(number: 4, title: "Set Up Scheduled Syncs",
                    description: "Create automated one-way or two-way syncs between any source and destination. Trigger them on a time interval, via Shortcuts, or whenever files change on disk (macOS FSEvents).")

                HelpStep(number: 5, title: "Back Up Your Photos",
                    description: "Use the Photos Backup sync type to export your entire Photos library — including originals, edited versions, and metadata sidecars — to any cloud destination, incrementally.")

                HelpStep(number: 6, title: "Browse Version History",
                    description: "Enable a Backup Directory on any sync and use Time Portal to travel back in time and restore any file or folder to a previous snapshot.")
            }

            HelpSection(title: "Available on All Platforms", items: [
                "**iPhone & iPad** — full file browser, sync management, Photos backup, Files app integration, media gallery",
                "**Mac** — all iOS features plus Finder integration, FSEvents file-change triggers, volume-mount triggers, multi-window support, and Start at Login",
                "**Apple TV** — browse and play media from any connected remote directly on your TV"
            ])
        }
    }
}

// MARK: - Cloud Storage

struct AddingRemotesView: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Connecting Cloud Storage")
                .font(.title2).bold()

            Text("Each remote represents one connection to a cloud service, server, or local path. Tap + on the Remotes screen to add one.")
                .fixedSize(horizontal: false, vertical: true)

            VStack(alignment: .leading, spacing: 12) {
                HelpSection(title: "Popular Consumer Services", items: [
                    "**Google Drive** — authenticate with your Google account via OAuth",
                    "**Dropbox** — link your Dropbox account via OAuth",
                    "**OneDrive / SharePoint** — connect via Microsoft authentication; choose a specific drive after signing in",
                    "**Box, pCloud, Mega** — OAuth-based authentication",
                    "**iCloud Drive** — access via local bookmark on macOS"
                ])

                HelpSection(title: "Servers & Self-Hosted", items: [
                    "**SFTP / SSH** — connect with username/password or SSH key",
                    "**FTP / FTPS** — traditional FTP with optional TLS",
                    "**Client certificates (mTLS)** — for servers that require a client certificate, import one under Settings › Client Certificates and choose it on the remote",
                    "**WebDAV** — works with Nextcloud, ownCloud, and any WebDAV server",
                    "**SMB** — Windows shares and NAS devices",
                    "**HTTP** — read-only access to any HTTP/HTTPS directory listing"
                ])

                HelpSection(title: "Object Storage", items: [
                    "**Amazon S3** — and any S3-compatible service (Wasabi, Cloudflare R2, MinIO, etc.)",
                    "**Backblaze B2** — cost-effective object storage",
                    "**Azure Blob Storage** — Microsoft Azure integration",
                    "**Google Cloud Storage** — GCS buckets"
                ])

                HelpSection(title: "Encryption — Crypt Remote", items: [
                    "Add a **Crypt** remote on top of any existing remote to transparently encrypt all data at rest",
                    "Both file names and file contents are encrypted using NaCl secretbox (XSalsa20 + Poly1305) — the cloud provider never sees your files",
                    "Use the same Crypt password on multiple devices to share encrypted storage between them",
                    "Ideal for storing sensitive documents on any cloud service without trusting the provider"
                ])

                HelpSection(title: "Managing Remotes", items: [
                    "Tap a remote's name or use its context menu to edit, rename, or delete it",
                    "OAuth tokens are refreshed automatically; re-authenticate if a token is revoked by the provider",
                    "Remote configurations are stored in the rclone config file, optionally synced via iCloud"
                ])

                HelpSection(title: "iCloud Config Sync", items: [
                    "Enable iCloud sync in Settings to keep your remote configurations in sync across your Apple devices",
                    "Syncs the rclone config file — OAuth tokens may need to be refreshed on each new device",
                    "Disable iCloud sync to keep configurations strictly per-device"
                ])
            }
        }
    }
}

// MARK: - File Browser

struct FileManagementView: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("File Browser")
                .font(.title2).bold()

            VStack(alignment: .leading, spacing: 12) {
                HelpSection(title: "Basic Operations", items: [
                    "**Preview** — tap any file to open it with QuickLook",
                    "**Upload** — tap the upload button to import files from your device or another app",
                    "**New Folder** — tap the folder+ button to create a directory",
                    "**Rename** — long-press or right-click a file and choose Rename",
                    "**Delete** — swipe left (iOS) or right-click → Delete",
                    "**Refresh** — pull to refresh, or tap the refresh button"
                ])

                HelpSection(title: "Copy, Cut & Paste", items: [
                    "Long-press any file or folder to access Copy and Cut actions",
                    "Navigate to the destination and use the Paste button to complete the operation",
                    "The clipboard works across different remotes — copy from one service, paste to another",
                    "Clipboard state persists while the app is open; clear it anytime via the clipboard indicator"
                ])

                HelpSection(title: "Search & Sort", items: [
                    "Use the search bar at the top of any folder to filter files by name",
                    "Sort by name, date modified, or file size using the sort menu",
                    "Sort direction (ascending/descending) can be toggled independently"
                ])

                HelpSection(title: "Text Editor", items: [
                    "Open any text file directly in the built-in code editor with syntax highlighting",
                    "Edits are saved back to the remote on save; unsaved drafts are preserved locally",
                    "**Tail / Follow mode** — stream a growing log file in real time",
                    "Version comparison shows original vs. current content in the same session",
                    "On macOS, the editor opens in its own dedicated window"
                ])

                HelpSection(title: "Drag & Drop", items: [
                    "Drag files from Finder or the Files app directly into the Enter Space file browser to upload",
                    "Drag files out of Enter Space into other apps to share or download",
                    "On macOS, drag between two Enter Space windows to copy across remotes"
                ])

                HelpSection(title: "Multi-Window (macOS & iPadOS)", items: [
                    "Open any folder in a new window from its context menu",
                    "Each window has independent navigation and transfer progress tracking",
                    "Useful for side-by-side transfers between different remotes or paths",
                    "The code editor, Time Portal, and Public Link views also open in separate windows"
                ])

                HelpSection(title: "Sharing & Links", items: [
                    "**Share Link** — generate a public download URL on supported remotes (Google Drive, Dropbox, S3, B2, etc.)",
                    "**Secure Drop** — create an encrypted, password-protected, time-limited share link for any file",
                    "**Deep links** — open Enter Space at a specific path from other apps or Shortcuts: `enterspace://remote/path`"
                ])
            }
        }
    }
}

// MARK: - Scheduled Syncs

struct ScheduledSyncsHelpView: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Automated File Syncing")
                .font(.title2).bold()

            Text("Scheduled syncs automate file transfers between any source and destination — local folders, cloud remotes, or your Photos library.")
                .fixedSize(horizontal: false, vertical: true)

            VStack(alignment: .leading, spacing: 12) {
                HelpSection(title: "Sync Types", items: [
                    "**Copy** — transfers files from source to destination without deleting anything at the destination; safe for backups",
                    "**Sync** — mirrors the source to the destination; files deleted from the source are also deleted at the destination",
                    "**Move** — copies files to the destination then deletes them from the source",
                    "**BiSync** — two-way sync: changes on either side are propagated to the other",
                    "**Photos Backup** — exports your iOS/macOS Photos library to any cloud destination (see Photos Backup)"
                ])

                HelpSection(title: "BiSync — Two-Way Sync", items: [
                    "BiSync keeps two locations in sync in both directions simultaneously",
                    "**First run** automatically performs a full resync to establish a baseline; subsequent runs only transfer changes",
                    "**Conflict resolution** — choose Newer, Older, Larger, Smaller, Prefer Source, or Prefer Destination",
                    "**Resilient mode** — continue despite non-fatal errors on large sync jobs",
                    "**Max Delete %** — refuse to run if more than N% of files would be deleted (safety guard)",
                    "**Check Sync** — verify both sides are in sync after each run",
                    "**Backup directories** — keep versioned copies of overwritten files on either or both sides",
                    "Force Resync is available from the sync's context menu if it gets into an inconsistent state"
                ])

                HelpSection(title: "Triggers", items: [
                    "**Manual** — run on demand from the sync list",
                    "**Time Interval** — repeat automatically every N hours and minutes",
                    "**On File Change** (macOS) — run within seconds of any file change in the source folder using FSEvents; configure a debounce delay in the trigger settings to avoid syncing while files are still being written",
                    "**When Volume Mounts** (macOS) — trigger automatically when the source or destination drive is connected",
                    "**App Intent / Shortcuts** — trigger from the Shortcuts app or via Siri voice commands",
                    "Multiple triggers can be combined on a single sync — e.g., file change for real-time response with time interval as a fallback"
                ])

                HelpSection(title: "Path Filters", items: [
                    "Control which files are included or excluded using glob patterns",
                    "**Include (+)** — only transfer files matching this pattern",
                    "**Exclude (-)** — skip files matching this pattern",
                    "**Default action** — choose whether unmatched files are included or excluded",
                    "Use the folder picker to populate patterns directly from your source folder structure",
                    "Pattern examples: `*.txt`, `/Documents/**`, `**/*.pdf`",
                    "Filters are evaluated top to bottom — first match wins"
                ])

                HelpSection(title: "Age Filters", items: [
                    "**Max Age** — transfer only files *newer* than the specified age (e.g., 30d = only files changed in the last 30 days)",
                    "**Min Age** — transfer only files *older* than the specified age (e.g., 1h = skip files modified within the last hour, useful when files may still be in use)",
                    "Time units: ms, s, m, h, d, w, M, y  — examples: 30d, 1.5h, 2w, 6M"
                ])

                HelpSection(title: "Size Filters", items: [
                    "**Max Size** — skip files larger than the limit (e.g., 100M skips files over 100 MB)",
                    "**Min Size** — skip files smaller than the limit (e.g., 1K skips files under 1 KB)",
                    "Size units: B, K, M, G, T, P  — examples: 500K, 2.5G, 1T"
                ])

                HelpSection(title: "Backup Directory & Versioning", items: [
                    "Enable **Backup Directory** to keep previous versions of overwritten or deleted files",
                    "Versions are moved to a subfolder of the destination rather than permanently deleted",
                    "Add a **date/time suffix** to organize versions by timestamp (format is configurable per-remote)",
                    "Set a **retention limit** (size or days) to automatically prune old versions",
                    "Pair with **Time Portal** to browse and restore any previous version visually"
                ])

                HelpSection(title: "Notifications", items: [
                    "Enable **Notify on Success** or **Notify on Failure** per sync",
                    "Notifications include a summary of transferred files and any errors"
                ])

                HelpSection(title: "Copy Command", items: [
                    "Every sync can generate the equivalent rclone terminal command — tap the sync → **Copy Command**",
                    "The command includes all settings: type, filters, flags, source, and destination",
                    "Paste into Terminal for detailed verbose output when troubleshooting a failing sync"
                ])

                HelpSection(title: "Background Sync (iOS)", items: [
                    "Time-based syncs run in the background when the app is not active",
                    "iOS schedules background tasks intelligently — exact timing may vary based on battery and network",
                    "Enable **Skip on Expensive Networks** in Advanced Settings to avoid syncing over cellular or Personal Hotspot",
                    "Grant Background App Refresh permission in iOS Settings for reliable scheduling"
                ])
            }
        }
    }
}

// MARK: - Photos Backup

struct PhotosBackupHelpView: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Photos Library Backup")
                .font(.title2).bold()

            Text("Back up your entire Photos library to any cloud destination. Enter Space exports originals, edited versions, and metadata — and tracks what's already backed up so subsequent runs are fast and incremental.")
                .fixedSize(horizontal: false, vertical: true)

            VStack(alignment: .leading, spacing: 12) {
                HelpSection(title: "How It Works", items: [
                    "Select **Photos Backup** as the sync type when creating a scheduled sync",
                    "Photos are organized into folders by date: Year → Month → Day",
                    "A local database tracks every backed-up asset — subsequent runs export only new or changed photos",
                    "The database syncs to the destination periodically during the backup, making it resumable after interruptions",
                    "Compatible with Photo Backup Automator (PBA) databases for easy migration"
                ])

                HelpSection(title: "What Gets Backed Up", items: [
                    "**Include Photos** — still images in native format (HEIC, JPEG, RAW, DNG, etc.)",
                    "**Include Videos** — video files (MOV, MP4, etc.)",
                    "**Backup Originals** — the unedited original file as captured by the camera",
                    "**Backup Edited** — a rendered export of your edits in Apple Photos-compatible folder structure",
                    "**Export Metadata** — JSON sidecar files with album membership, GPS location, favorites status, burst IDs, dimensions, and duration"
                ])

                HelpSection(title: "Sync & Deletion Options", items: [
                    "**Sync Deletions** — remove a backed-up file from the destination if it has been deleted from your Photos library",
                    "**Skip Size Check** — trust the database without re-verifying file sizes at the destination (faster but less thorough)",
                    "**Force Re-export** — ignore the database and re-verify every asset; useful after a destination change or data loss"
                ])

                HelpSection(title: "On File Change Trigger (macOS)", items: [
                    "The Photos Backup sync supports the **On File Change** trigger via Apple's PHPhotoLibraryChangeObserver",
                    "The sync runs automatically whenever new photos or videos are added or edited in your library",
                    "No polling required — the system notifies Enter Space of changes in real time"
                ])

                HelpSection(title: "Tips", items: [
                    "Run the first backup while plugged in and on Wi-Fi — large libraries can take a long time",
                    "Subsequent runs are fast; only photos added since the last run are exported",
                    "Enable notifications to know when the backup finishes or encounters errors",
                    "If interrupted, the backup resumes from its last checkpoint on the next run",
                    "Use a Crypt remote as the destination to keep your photo backup encrypted at rest"
                ])
            }
        }
    }
}

// MARK: - File Provider

struct FileProviderHelpView: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Files App & Finder Integration")
                .font(.title2).bold()

            Text("File Provider integration lets you access your cloud remotes directly from the iOS Files app or macOS Finder — without opening Enter Space.")
                .fixedSize(horizontal: false, vertical: true)

            VStack(alignment: .leading, spacing: 12) {
                HelpSection(title: "Enabling on iOS", items: [
                    "Go to **Settings → File Provider** and toggle on the remotes you want to expose",
                    "Open the **Files app** — your remotes appear under Locations",
                    "Open, edit, and save files in any app that supports the document picker",
                    "Files are downloaded on demand and cached locally for faster subsequent access"
                ])

                HelpSection(title: "Enabling on macOS", items: [
                    "Go to **Settings → File Provider** and enable the extension",
                    "Your remotes appear as drives in the **Finder** sidebar under Locations",
                    "Open, edit, and save files with any macOS application — changes sync back automatically",
                    "Alternatively, create a **WebDAV serve** in Settings → Serve and enable the Finder volume mount option to mount all enabled remotes as a single Finder sidebar volume",
                    "If the extension stops responding, use **Restart File Provider** in Advanced Settings"
                ])

                HelpSection(title: "File Locking", items: [
                    "File locking prevents edit conflicts when multiple Enter Space devices access the same file simultaneously",
                    "When you open a file via Files app or Finder, a hidden lock file is created on the remote (e.g., `.photo.jpg.enterspace-lock`)",
                    "Other Enter Space devices will see that the file is locked and who is editing it",
                    "Locks **expire automatically** after the configured timeout: 15 min, 30 min, 1 h, 2 h, or 4 h",
                    "Locks are released when you evict (remove the local download of) the file",
                    "If lock creation fails due to a network error, file access proceeds normally",
                    "Use **Clear My Lock Files** in Settings → Advanced if stale locks remain after a crash",
                    "Disable file locking in Settings if you are the only user accessing these files"
                ])

                HelpSection(title: "Notes", items: [
                    "File Provider runs as a separate background process — it continues working when Enter Space is not in the foreground",
                    "Very large files may take time to download on first access",
                    "An active network connection is required to browse or access remote content",
                    "High-latency remotes (e.g., slow SFTP servers) may feel sluggish in Finder"
                ])
            }
        }
    }
}

// MARK: - Time Portal

struct TimePortalHelpView: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Time Portal — Version History")
                .font(.title2).bold()

            Text("Time Portal lets you browse your files as they existed at any point in the past and restore previous versions with a tap.")
                .fixedSize(horizontal: false, vertical: true)

            VStack(alignment: .leading, spacing: 12) {
                HelpSection(title: "Requirements", items: [
                    "Time Portal requires a scheduled sync with **Backup Directory** enabled",
                    "Each sync run moves overwritten or deleted files into the backup folder with a timestamp suffix",
                    "Time Portal indexes these snapshots and presents them as a browsable timeline"
                ])

                HelpSection(title: "Opening Time Portal", items: [
                    "From the file browser, long-press or right-click any file or folder → **Time Portal**",
                    "From a scheduled sync's detail view, tap **Time Portal** to browse the full sync history",
                    "On macOS, Time Portal opens in its own dedicated window",
                    "Deep link: `enterspace://timeportal?remote=...&path=...`"
                ])

                HelpSection(title: "Browsing & Restoring", items: [
                    "Use the **timeline scrubber** to jump to any snapshot date",
                    "**Virtual folder view** shows the folder exactly as it existed at the selected time — including files since deleted",
                    "Tap any file to preview it before restoring",
                    "**Restore a file** — tap Restore to copy a historical version back to the original location",
                    "**Bulk restore** — select multiple files or a full folder snapshot and restore them together",
                    "Restoring preserves the backup copy — your version history remains intact"
                ])

                HelpSection(title: "Versioning Settings", items: [
                    "Configure the **date format** for backup filenames (ISO 8601, compact, locale-based, date-only, and more)",
                    "Set a **retention policy** to prune backups older than N days or above a total size limit",
                    "Retention maintenance runs after each sync and on app launch"
                ])
            }
        }
    }
}

// MARK: - Media Gallery & Apple TV

struct MediaGalleryHelpView: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Media Gallery & Apple TV")
                .font(.title2).bold()

            VStack(alignment: .leading, spacing: 12) {
                HelpSection(title: "Media Gallery (iOS & macOS)", items: [
                    "Tap any image or video in the file browser to open the full-screen media gallery",
                    "Swipe left/right (iOS) or use arrow keys (macOS) to move between files in the same folder",
                    "Videos play with full transport controls — scrub, skip, adjust playback speed",
                    "**Slideshow mode** — automatically advance through images at a configurable interval",
                    "**Loop** and **Shuffle** modes for continuous playback",
                    "**Resume playback** — videos pick up where you left off; positions sync across devices via iCloud"
                ])

                HelpSection(title: "VR & 360° Video", items: [
                    "Enter Space automatically detects VR and 360° video files",
                    "Supported projections: Equirectangular (standard 360°), Cubemap, Fisheye",
                    "Use device tilt or on-screen controls to look around in VR mode"
                ])

                HelpSection(title: "Apple TV", items: [
                    "The Apple TV app lets you stream and view media directly from any connected remote on your TV",
                    "**Home screen** shows your favorite folders and recently played media",
                    "Browse any remote's full folder structure using the Siri Remote",
                    "**Favorites** — mark folders or individual files as favorites for quick home screen access",
                    "**Recently Played** — quickly resume recently watched videos from the home screen",
                    "Full-screen image slideshow with loop and shuffle",
                    "Video playback with resume support — picks up where you left off",
                    "Favorites and recently played sync via iCloud across your Apple TV and iOS devices",
                    "Search across any connected remote from the tvOS search interface"
                ])

                HelpSection(title: "Tips", items: [
                    "For best Apple TV performance, use remotes with good throughput (local NAS or fast cloud storage)",
                    "A Crypt remote works transparently — the Apple TV app decrypts on the fly",
                    "Favorites are shared between tvOS and iOS via iCloud"
                ])
            }
        }
    }
}

// MARK: - External HTTPS

struct ServeAccessHelpView: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Serve & Remote Access")
                .font(.title2).bold()

            Text("The Serve section in Settings lets you expose your cloud remotes over standard protocols so other devices, apps, and scripts can access them.")
                .fixedSize(horizontal: false, vertical: true)

            VStack(alignment: .leading, spacing: 12) {
                HelpSection(title: "Supported Serve Types", items: [
                    "**WebDAV** — the most versatile option; compatible with macOS Finder, Windows Explorer, many apps, and can be mounted as a Finder volume via the helper app",
                    "**HTTP** — read-only web server for browsing and downloading files",
                    "**FTP / SFTP** — classic file transfer protocols for legacy clients",
                    "**DLNA** — media streaming to smart TVs, game consoles, and DLNA receivers",
                    "**Restic** — serve a remote as a restic REST backend for backups",
                    "**S3** — expose any remote as an S3-compatible endpoint"
                ])

                HelpSection(title: "Creating a Serve", items: [
                    "Go to **Settings → Serve → Add Serve** and choose a type",
                    "Select **All Enabled Remotes** to serve every remote enabled for Finder/Files (combined as subfolders), or pick a **Single Remote**",
                    "Set a fixed port or leave it blank for automatic assignment",
                    "Enable **Start on App Launch** to have the serve begin automatically when Enter Space opens"
                ])

                HelpSection(title: "Authentication & SSL", items: [
                    "Enable authentication per-serve to require a username and password",
                    "Enable SSL to use your HTTPS certificate (configured in the Web Access area) — the serve will bind to all network interfaces for external access",
                    "Set RC API credentials (username/password) in the **Web Access** area at the top of the Serve section"
                ])

                HelpSection(title: "Finder Volume Mount (macOS)", items: [
                    "WebDAV serves can optionally mount as a Finder sidebar volume using the **EnterSpaceMount** helper app",
                    "The helper communicates with Enter Space via TOTP-encrypted IPC — no open ports or plaintext traffic",
                    "If the helper is not installed, a download link is shown; download it from wemiller.com/apps/enter-space/helper.dmg",
                    "The helper is signed with a Developer ID certificate for distribution outside the Mac App Store",
                    "Mount operations run with timeouts so an offline remote can never freeze the main Enter Space app"
                ])

                HelpSection(title: "Rclone CLI Setup (macOS)", items: [
                    "At the bottom of the Serve section, a **Rclone CLI Setup** command is provided",
                    "Copy and paste it into Terminal to point the rclone CLI at Enter Space's configuration file",
                    "Add it to your shell profile (~/.zshrc) to make it permanent across sessions",
                    "This lets you use all of Enter Space's configured remotes from the command line"
                ])

                HelpSection(title: "HTTPS Certificates", items: [
                    "Go to **Settings → Serve → Configure HTTPS** to generate or import certificates",
                    "A self-signed certificate is created for your device's current IP and is valid for 365 days",
                    "Export certificates to share with other devices; import custom PEM files",
                    "Only enable HTTPS on trusted private networks"
                ])

                HelpSection(title: "Security Notes", items: [
                    "Serves bind to localhost by default — only your device can connect unless SSL is enabled",
                    "Enabling SSL binds to all interfaces; ensure you are on a trusted network",
                    "Self-signed certificates trigger warnings on first connection",
                    "Keep private key files secure"
                ])
            }
        }
    }
}

// MARK: - Security & Privacy

struct SecurityView: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Security & Privacy")
                .font(.title2).bold()

            VStack(alignment: .leading, spacing: 12) {
                HelpSection(title: "Credential Storage", items: [
                    "All remote credentials, OAuth tokens, and passwords are stored in the system **Keychain** — encrypted at rest by the OS",
                    "Environment variables are also stored in the device-local Keychain and are never synced to iCloud",
                    "Credentials are sent only to the cloud service they belong to, directly from your device. Enter Space has no server that receives them"
                ])

                HelpSection(title: "App Lock — Biometric & Password", items: [
                    "Set a **password** in Settings → Security to lock the app on launch or after inactivity",
                    "Enable **Face ID / Touch ID** for quick biometric unlock instead of typing your password",
                    "Passwords are hashed using bcrypt and are never stored in plain text",
                    "Pending deep links and sync triggers are queued while the app is locked and execute automatically after unlock"
                ])

                HelpSection(title: "Encryption at Rest — Crypt Remote", items: [
                    "Add a **Crypt** remote on top of any backend to encrypt your files before they reach the cloud",
                    "Uses NaCl secretbox (XSalsa20-Poly1305) — compatible with rclone's standard crypt backend",
                    "File names are also encrypted, hiding your directory structure from the storage provider",
                    "Use the same Crypt password on multiple devices to share encrypted storage between them"
                ])

                HelpSection(title: "File Locking", items: [
                    "Prevents overwrite conflicts when multiple devices access the same file via File Provider",
                    "Lock files are hidden dot-files on the remote and are ignored by rclone syncs",
                    "Locks expire automatically — configure the timeout in Settings → File Provider",
                    "See **Files & Finder Integration** for full details"
                ])

                HelpSection(title: "Secure Drop", items: [
                    "Creates an encrypted, password-protected, time-limited share link for any file",
                    "The file is encrypted before being uploaded to a temporary location — the link alone is not enough to access it",
                    "Links expire after 7 days; the encrypted copy is removed from the server after expiry"
                ])

                HelpSection(title: "Environment Variables", items: [
                    "Set custom rclone environment variables in **Settings → Advanced → Environment Variables**",
                    "Common uses: HTTP_PROXY / HTTPS_PROXY for corporate proxies, RCLONE_TRANSFERS to tune concurrency, RCLONE_CHECKERS to control verification parallelism",
                    "Variables are stored in the device-local Keychain and injected into every rclone operation on this device",
                    "They are never synced to iCloud or shared with other devices",
                    "Changes take effect automatically after the rclone server restarts when you leave settings"
                ])

                HelpSection(title: "Privacy", items: [
                    "Enter Space has no accounts, no advertising, no analytics and no crash-reporting service. The developer does not receive your files, your storage credentials or information about how you use the app",
                    "Your files go from your device straight to the storage services and servers you connect. Those services have their own privacy policies",
                    "**File requests** contact a connection-setup relay run by the developer on Cloudflare. It passes messages that contain a random request ID and connection details such as network addresses, and it does not store them. File contents go directly between the two devices or, if a direct connection is not possible, through a relay server in encrypted form. STUN servers run by Cloudflare and Google see each device's public network address",
                    "**Movie, TV and music details** are looked up only when you use those features. With your own TMDB key, titles and years are sent to TMDB and artwork is fetched from it. The music tag tools send album and artist names to MusicBrainz and Cover Art Archive, or to Discogs with your own token",
                    "When you are signed in to iCloud, Enter Space can use it for settings and configuration sync, Apple Watch sync, Apple TV unlock requests, and SSH keys in iCloud Keychain. Apple holds that data under your Apple ID and the developer cannot access it. Configuration sync and Keychain sharing can be turned off in Settings",
                    "The rclone library used internally is open source. See **Terms & Licenses** for the full list"
                ])
            }
        }
    }
}

// MARK: - Shortcuts & Automation

struct ShortcutsHelpView: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Shortcuts & Automation")
                .font(.title2).bold()

            VStack(alignment: .leading, spacing: 12) {
                HelpSection(title: "Running Syncs from Shortcuts", items: [
                    "Every scheduled sync is available as an **App Intent** — find it in the Shortcuts app under Enter Space",
                    "Use the **Run Sync** action to trigger any sync by name",
                    "Combine with other Shortcuts actions: sync when you arrive home, when a Focus mode activates, at a specific time, or when an NFC tag is scanned",
                    "Siri voice commands: \"Hey Siri, run my Photos backup in Enter Space\""
                ])

                HelpSection(title: "Deep Links", items: [
                    "Use an **Open URL** action in Shortcuts with an `enterspace://` URL to navigate to any remote, file, or feature",
                    "`enterspace://remote/path/to/folder` — open the file browser at a specific path",
                    "`enterspace://codeedit?remote=myRemote&path=notes.txt` — open a file in the text editor",
                    "`enterspace://mediagallery?remote=myRemote&path=Photos/` — open a folder in the media gallery",
                    "`enterspace://timeportal?remote=myRemote&path=Documents/` — open Time Portal for a folder"
                ])

                HelpSection(title: "Automation Ideas", items: [
                    "**Morning backup** — trigger a Photos Backup sync every day at 7 AM",
                    "**Work arrival** — sync work files when you connect to the office Wi-Fi",
                    "**Focus mode** — start or pause syncs when Do Not Disturb activates",
                    "**NFC tag** — tap a tag on your desk to start a sync",
                    "**Home Screen widget** — add Enter Space sync actions to your home screen or Lock Screen for one-tap access"
                ])

                HelpSection(title: "macOS-Only Automations", items: [
                    "**On File Change** (FSEvents) — run syncs automatically whenever files change in a folder without needing Shortcuts",
                    "**When Volume Mounts** — fire automatically when an external drive is connected",
                    "Combine both triggers with a time interval as a fallback for changes that happen while the app is not running",
                    "Configure the **debounce delay** for file change triggers to avoid syncing while files are still being written"
                ])
            }
        }
    }
}

// MARK: - Troubleshooting

struct TroubleshootingView: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Troubleshooting")
                .font(.title2).bold()

            VStack(alignment: .leading, spacing: 12) {
                HelpSection(title: "Connection Issues", items: [
                    "**Authentication failed** — re-authenticate: tap the remote → Edit → re-run the OAuth flow",
                    "**Timeout or network errors** — check your internet connection; for corporate networks, set HTTP_PROXY in Settings → Advanced → Environment Variables",
                    "**Server not responding** — force-quit and relaunch Enter Space to reinitialize the rclone server",
                    "**SSL/TLS errors** — verify the server certificate; disable strict TLS verification in the remote's advanced options if needed"
                ])

                HelpSection(title: "Sync Issues", items: [
                    "**Sync fails silently** — use **Copy Command** to run the equivalent rclone command in Terminal for full verbose output",
                    "**Files not transferred** — check path, age, and size filters; they may be excluding the files you expect",
                    "**Permission errors on macOS** — re-select the source/destination folder in sync settings to re-grant security-scoped access",
                    "**Scheduled sync not running on iOS** — ensure Background App Refresh is enabled in iOS Settings → Enter Space",
                    "**BiSync stuck or inconsistent** — use Force Resync from the sync's context menu to re-establish the baseline"
                ])

                HelpSection(title: "File Provider / Files App", items: [
                    "**Remotes not in Files app** — go to Files app → Browse → Edit (top right) and enable Enter Space under Locations",
                    "**File Provider not responding (macOS)** — use Settings → Advanced → Restart File Provider",
                    "**Stale lock files** — use Settings → Advanced → File Provider → Clear My Lock Files",
                    "**Changes not syncing back from Finder** — verify the remote has write permissions and the network is available"
                ])

                HelpSection(title: "Performance", items: [
                    "**Slow transfers** — check the bandwidth limit in Settings → Advanced (empty = unlimited)",
                    "**Increase throughput** — set RCLONE_TRANSFERS=8 and RCLONE_CHECKERS=16 in Settings → Advanced → Environment Variables for fast connections",
                    "**High memory on large syncs** — reduce RCLONE_TRANSFERS and RCLONE_CHECKERS, or split the sync into smaller jobs",
                    "**App feels slow** — clear all caches in Settings → Advanced → Cache & Maintenance"
                ])

                HelpSection(title: "Photos Backup", items: [
                    "**Backup stops midway** — it resumes from the last checkpoint on the next run; no files are re-uploaded",
                    "**Files appear missing at destination** — run with **Force Re-export** to re-verify every asset",
                    "**Slow backup start** — the first run indexes your entire library; this one-time step can take several minutes on large libraries"
                ])

                HelpSection(title: "Time Portal", items: [
                    "**No snapshots appear** — ensure the sync has a Backup Directory configured and has run at least once",
                    "**Missing versions** — check the retention policy; old versions may have been pruned automatically",
                    "**Restore fails** — verify write access to the destination and that the network is available"
                ])

                HelpSection(title: "Getting More Help", items: [
                    "Use **Copy Command** on any failing sync to get the exact rclone command — run it in Terminal with -vv for maximum verbosity",
                    "The rclone documentation at rclone.org covers every backend and flag in depth",
                    "Check the Activity log inside the app for a history of sync runs and error messages"
                ])
            }
        }
    }
}

// MARK: - Doppel Duplicate Finder (v5)

struct DoppelHelpView: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Doppel Duplicate Finder")
                .font(.title2).bold()

            Text("Doppel scans any remote (or your iCloud Drive, or a local folder via the Files app) for duplicate files and presents them as groups so you can keep one and reclaim the rest. Match modes go from strict byte-for-byte equality up to perceptual and audio fingerprinting.")
                .fixedSize(horizontal: false, vertical: true)

            VStack(alignment: .leading, spacing: 12) {
                HelpSection(title: "Match Modes", items: [
                    "**Exact (size + hash)** — same bytes; the strictest, fastest match",
                    "**Visual** — visually similar images and videos. Survives re-encoding, resizing, and compression",
                    "**Audio fingerprint** — Shazam-style 256-bit chroma over the first audible 15s; finds the same song across MP3/M4A/FLAC re-encodes"
                ])

                HelpSection(title: "Working With Groups", items: [
                    "Each group shows the keeper, copies, and total wasted bytes",
                    "**Keep All / Keep None / Invert** — bulk per-group or globally to pick winners fast",
                    "Rules under **Settings → Doppel Rules** decide automatic keepers (longest path, newest, oldest, smallest, etc.)",
                    "Select files and tap **Delete Marked** — removes from rclone and the perceptual cache in one step"
                ])

                HelpSection(title: "Caching", items: [
                    "Hashes are persisted to disk keyed by `(remote, path, mtime, size)` — a re-scan after restart is free for unchanged files",
                    "Cancel mid-scan and re-open: anything already hashed comes back instantly",
                    "Hash storage is local only; nothing leaves the device"
                ])

                HelpSection(title: "Tips", items: [
                    "Run perceptual scans on photo libraries periodically — duplicates accumulate fast on backed-up cameras",
                    "Audio fingerprinting works great for de-duping music libraries across iCloud + cloud copies",
                    "Use the Watermark filter to skip already-marked photos so you don't churn through them every scan"
                ])
            }
        }
    }
}

// MARK: - Space Inspector (v5)

struct SpaceInspectorHelpView: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Space Inspector")
                .font(.title2).bold()

            Text("Storage analyzer for any remote. Recursively measures every folder, sorts by cumulative size, and lets you multi-select directories or files to delete with progress and a confirmation step.")
                .fixedSize(horizontal: false, vertical: true)

            VStack(alignment: .leading, spacing: 12) {
                HelpSection(title: "What It Does", items: [
                    "Walks the remote subtree and computes total size per folder",
                    "Drill into any directory to find what's actually using the space",
                    "Multi-select rows with the checkbox column, then **Delete Selected** to clean up in bulk",
                    "Tap a file row to QuickLook it (downloads to a temp URL first)",
                    "Open with the in-app browser for HTML files"
                ])

                HelpSection(title: "Tips", items: [
                    "Run after a sync to find what bloated your remote",
                    "Pair with Doppel — Space Inspector shows where the bytes live, Doppel shows which are duplicates",
                    "Works on cloud remotes AND local rclone aliases (your Documents folder, an external drive, etc.)"
                ])
            }
        }
    }
}

// MARK: - Code Editor & Git (v5)

struct CodeEditorHelpView: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Code Editor & Git")
                .font(.title2).bold()

            Text("Built-in syntax-highlighting code editor with multi-tab session management, draft auto-save, HTML/SVG preview, and a full git side-panel. Edit files in any remote or local folder and commit/push from inside the app.")
                .fixedSize(horizontal: false, vertical: true)

            VStack(alignment: .leading, spacing: 12) {
                HelpSection(title: "Editor", items: [
                    "Tree-sitter syntax highlighting for 20+ languages",
                    "Multi-tab sessions: open many files at once; tab switching keeps each file's cursor + scroll",
                    "**Draft auto-save** — typed text persists across tab switches, app exits, and crashes; restored on next open",
                    "**HTML / SVG preview** — toolbar eye icon opens a live in-app browser with cross-folder asset support",
                    "**Conflict detection** — if the file changed on disk while you were editing, you get the choice between Overwrite or Save as Copy"
                ])

                HelpSection(title: "Git Panel", items: [
                    "macOS: opens as a side panel; iOS: opens as a sheet from the toolbar branch icon",
                    "Stage, unstage, and discard files individually or in bulk",
                    "Commit, fetch, pull (fast-forward), push, branch picker (create / checkout / delete / merge)",
                    "Stash push / pop / drop with optional message",
                    "Commit history with per-commit diff, **Revert this commit**, **Undo this commit (re-stage its changes)**",
                    "Detached-HEAD escape: one-click \"save as branch\" or \"check out main\""
                ])

                HelpSection(title: "Auth", items: [
                    "**SSH Key Manager** — generate / import RSA / Ed25519 keys; pin one per repo for SSH push/pull",
                    "**Personal Access Tokens** — stored in Keychain, used for HTTPS remotes (github.com, gitlab.com, etc.)",
                    "Per-repo credential override — use a different key for a specific clone"
                ])

                HelpSection(title: "Working With Mirrors", items: [
                    "Open files inside a Git Mirror folder — the panel auto-discovers the `.git` and works against the mirror",
                    "Discarding changes on a file open in the editor reloads it from disk automatically (with prompt if you have unsaved edits)",
                    "Pull / merge / checkout / revert all trigger the same auto-reload signal"
                ])
            }
        }
    }
}

// MARK: - Git Mirror (v5)

struct GitMirrorHelpView: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Git Mirror")
                .font(.title2).bold()

            Text("Sync a remote git repository to a local folder, edit it with the in-app code editor, and push back. No terminal, no rclone shell, works on iPhone too.")
                .fixedSize(horizontal: false, vertical: true)

            VStack(alignment: .leading, spacing: 12) {
                HelpSection(title: "Setting Up A Mirror", items: [
                    "Open a folder in any remote and tap **Set Up Git Mirror** in the editor's git panel",
                    "Pick a local destination — the app clones into that folder and remembers the link",
                    "Subsequent edits to mirrored files are tracked by git and surfaced in the git panel"
                ])

                HelpSection(title: "Sync Operations", items: [
                    "**Pull** — fast-forward changes from the upstream remote",
                    "**Push** — send local commits back; both SSH (key from SSH Key Manager) and HTTPS (Personal Access Token from Token Manager) are supported",
                    "**Fetch** — refresh remote refs without merging",
                    "**Re-clone** — wipe the local mirror and clone fresh"
                ])

                HelpSection(title: "Why Mirror Instead Of Direct Edit", items: [
                    "Cloud remotes don't have native git — the mirror gives you the full git experience locally",
                    "Local edits are instant; rclone only kicks in on push/pull",
                    "Multiple devices can share one upstream and stay in sync"
                ])
            }
        }
    }
}

// MARK: - Helper Components

struct HelpStep: View {
    let number: Int
    let title: String
    let description: String

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Text("\(number)")
                .font(.title3).bold()
                .foregroundColor(.white)
                .frame(width: 30, height: 30)
                .background(Circle().fill(Color.accentColor))

            VStack(alignment: .leading, spacing: 4) {
                // title/description are English catalog keys held as String.
                Text(verbatim: NSLocalizedString(title, tableName: "Localizable", bundle: .main, value: title, comment: ""))
                    .font(.headline)
                Text(verbatim: NSLocalizedString(description, tableName: "Localizable", bundle: .main, value: description, comment: ""))
                    .font(.subheadline)
                    .foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.vertical, 4)
    }
}

struct HelpSection: View {
    let title: String
    let items: [String]

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(verbatim: NSLocalizedString(title, tableName: "Localizable", bundle: .main, value: title, comment: ""))
                .font(.headline)
                .padding(.top, 8)

            ForEach(items, id: \.self) { item in
                // Localize first (catalog key = English source), then parse
                // markdown so **bold** and similar markers still render.
                // NSLocalizedString for reliable variable-key catalog lookup.
                let localized = NSLocalizedString(item, tableName: "Localizable", bundle: .main, value: item, comment: "")
                Text(.init(localized))
                    .font(.subheadline)
                    .padding(.leading, 12)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

#Preview {
    HelpView()
}
