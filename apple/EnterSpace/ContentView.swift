//
//  ContentView.swift
//  Enter Space
//
//  Created by Blaine Miller on 5/19/25.
//

import SwiftUI
import Charts
import FileProvider
import Network
import UserNotifications
import Combine
import os
#if os(iOS)
import UIKit
import WebKit
#elseif os(macOS)
import AppKit
import ServiceManagement
#endif
#if canImport(Rclone)
import Rclone
#endif

#if os(macOS)
// Coordinator to manage scroll offset adjustments
class ScrollOffsetCoordinator: ObservableObject {
    weak var scrollView: NSScrollView?
    @Published var currentOffset: CGPoint = .zero

    func adjustOffset(by delta: CGFloat) {
        guard let scrollView = scrollView else { return }
        let currentY = scrollView.contentView.bounds.origin.y
        let newY = max(0, currentY + delta)
        scrollView.contentView.scroll(to: NSPoint(x: 0, y: newY))
    }
}

// Custom List-like ScrollView with offset tracking and compensation
struct CompensatingScrollView<Content: View>: NSViewRepresentable {
    let content: Content
    @ObservedObject var coordinator: ScrollOffsetCoordinator

    init(coordinator: ScrollOffsetCoordinator, @ViewBuilder content: () -> Content) {
        self.coordinator = coordinator
        self.content = content()
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    func makeNSView(context: Context) -> NSScrollView {
        let scrollView = NSScrollView()

        // Create hosting view with proper sizing
        let hostingView = NSHostingView(rootView: content)

        // Ensure the hosting view sizes itself to fit content
        scrollView.documentView = hostingView
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = false
        scrollView.autohidesScrollers = true
        scrollView.drawsBackground = false
        scrollView.borderType = .noBorder

        // Store reference in coordinator
        coordinator.scrollView = scrollView

        // Observe scroll changes
        NotificationCenter.default.addObserver(
            context.coordinator,
            selector: #selector(Coordinator.scrollDidChange),
            name: NSView.boundsDidChangeNotification,
            object: scrollView.contentView
        )
        scrollView.contentView.postsBoundsChangedNotifications = true

        // Observe frame changes to update hosting view width
        NotificationCenter.default.addObserver(
            context.coordinator,
            selector: #selector(Coordinator.frameDidChange),
            name: NSView.frameDidChangeNotification,
            object: scrollView
        )
        scrollView.postsFrameChangedNotifications = true

        // Size the hosting view to match the scroll view's content view width
        let width = max(scrollView.contentView.bounds.width, 200) // Ensure minimum width
        let fittingSize = hostingView.fittingSize
        hostingView.frame = NSRect(x: 0, y: 0, width: max(width, fittingSize.width), height: fittingSize.height)

        return scrollView
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        if let documentView = scrollView.documentView as? NSHostingView<Content> {
            documentView.rootView = content

            // Only update frame if size actually changed to avoid choppy scrolling
            let width = max(scrollView.contentView.bounds.width, 200)
            let fittingSize = documentView.fittingSize
            let newFrame = NSRect(x: 0, y: 0, width: max(width, fittingSize.width), height: fittingSize.height)

            if documentView.frame.size != newFrame.size {
                documentView.frame = newFrame
            }
        }
    }

    class Coordinator {
        let parent: CompensatingScrollView

        init(parent: CompensatingScrollView) {
            self.parent = parent
        }

        @objc func scrollDidChange(_ notification: Notification) {
            guard let scrollView = notification.object as? NSClipView else { return }
            DispatchQueue.main.async {
                self.parent.coordinator.currentOffset = scrollView.bounds.origin
            }
        }

        @objc func frameDidChange(_ notification: Notification) {
            guard let scrollView = notification.object as? NSScrollView,
                  let hostingView = scrollView.documentView as? NSHostingView<Content> else { return }

            // Update hosting view width when scroll view frame changes
            let width = max(scrollView.contentView.bounds.width, 200)
            let fittingSize = hostingView.fittingSize
            let newFrame = NSRect(x: 0, y: 0, width: max(width, fittingSize.width), height: fittingSize.height)

            // Only update if width actually changed
            if hostingView.frame.width != newFrame.width {
                hostingView.frame = newFrame
            }
        }
    }
}
#endif

/// Sort order for the unified Storage list.
enum StorageSortMode: String, CaseIterable, Identifiable {
    case alphabetical
    case recentlyUsed

    var id: String { rawValue }

    var label: String {
        switch self {
        case .alphabetical: return "Name (A–Z)"
        case .recentlyUsed: return "Recently Used"
        }
    }

    var systemImage: String {
        switch self {
        case .alphabetical: return "textformat.abc"
        // hourglass, not clock.arrow.circlepath — that's the Scheduled Syncs
        // icon and the sort toggle shouldn't look like a syncs shortcut.
        case .recentlyUsed: return "hourglass"
        }
    }

    static var current: StorageSortMode {
        StorageSortMode(rawValue: SharedData.storageSortModeRaw) ?? .alphabetical
    }
}

/// One entry in the unified Storage list: the app's Documents folder, a linked
/// local folder, or a real rclone remote.
enum StorageItem: Identifiable {
    case appDocuments
    case localFolder(FolderBookmark)
    case remote(Remote)

    var id: String {
        switch self {
        case .appDocuments: return "__app_documents__"
        case .localFolder(let b): return "bm:\(b.id.uuidString)"
        case .remote(let r): return "rm:" + (r.name ?? String(describing: r.id))
        }
    }

    /// Name used for alphabetical sorting and display.
    var sortName: String {
        switch self {
        case .appDocuments: return "App Documents"
        case .localFolder(let b): return b.name
        case .remote(let r): return r.displayName.isEmpty ? (r.name ?? "") : r.displayName
        }
    }
}

/// Stable identity for a remote presented in a sheet (`Remote.id` is a new
/// UUID on every access, so it cannot key `.sheet(item:)`).
struct RemoteSheetTarget: Identifiable, Equatable {
    let name: String
    let type: String
    var id: String { name }

    init(_ remote: Remote) {
        self.name = remote.name ?? ""
        self.type = remote.type
    }
}

struct ContentView: View {
    @State private var showingNewRemote = EnterSpaceScreenshotMode.isActive && EnterSpaceScreenshotMode.scene == "providers"

    // Settings is presented from the top-right header button: a sheet on
    // iOS/iPadOS, a dedicated window on macOS. (Help reuses the existing
    // `showingHelp` sheet state, declared below.)
    @State private var showingSettingsSheet = EnterSpaceScreenshotMode.isActive && EnterSpaceScreenshotMode.scene == "settings"
    // Unified "Storage" list sort order. Persisted in SharedData.
    @State private var storageSortMode: StorageSortMode = StorageSortMode.current

    // Encrypted-remote setup helper sheet (Phase 4). Reached from the
    // "destination not encrypted" backup-health CTA and, later, from the
    // wizard's "create encrypted destination" step. Declared here at platform-
    // neutral scope so both macOS and iOS code paths can mutate it.
    @State private var showingEncryptedRemoteSetup = false

    // Comprehensive backup setup wizard (Phase 2). Launched from the
    // .noBackupAtAll banner CTA, the Scheduled Syncs menu, or settings.
    @State private var showingBackupWizard = false
    @State private var showingRecoveryGuide = false
    /// iOS: when a wizard CTA dismisses the wizard to run a secondary flow
    /// (iCloud picker, Photos template, encrypted-remote setup, plain new-
    /// remote sheet), we stash the originating step here so we can re-open
    /// the wizard at the same step when the secondary flow finishes — whether
    /// the user completed it or cancelled. Cleared by fullScreenCover's
    /// onDismiss whenever the wizard closes for any other reason (X button,
    /// "Done" on the final step, etc.), so a fresh launch from the menu
    /// starts at .welcome.
    @State private var pendingWizardResumeStep: BackupWizardStep? = nil
    /// iOS: owned wizard model. Lives in ContentView (not inside the wizard
    /// view) so that destination remote, path prefix, completedSteps, etc.
    /// survive the CTA dismiss / re-present cycle. Reset on user-initiated
    /// dismiss (.backupWizardUserDidDismiss) or fresh menu/banner launch.
    @StateObject private var backupWizardModel = BackupWizardModel()
    @State private var browsingRemoteFiles: String? = {
        // Screenshot automation: deep-link straight into a remote's files/gallery.
        guard EnterSpaceScreenshotMode.isActive else { return nil }
        switch EnterSpaceScreenshotMode.scene {
        case "files", "search", "spaceinspector", "doppel", "timeportal": return "Home NAS"
        case "gallery": return "Media Library"
        default: return nil
        }
    }()
    @State private var pendingRemotePath: URL? = {
        guard EnterSpaceScreenshotMode.isActive else { return nil }
        switch EnterSpaceScreenshotMode.scene {
        case "files", "search": return URL(fileURLWithPath: "/")
        case "gallery": return URL(fileURLWithPath: "/Photos")
        // Time Portal needs a non-root folder (version history is per top-level folder).
        case "timeportal": return URL(fileURLWithPath: "/Documents")
        default: return nil
        }
    }()
    @State private var pendingAutoOpenFile: String? = {
        // Screenshot automation: auto-open the media gallery to a demo image.
        guard EnterSpaceScreenshotMode.isActive,
              EnterSpaceScreenshotMode.scene == "gallery" else { return nil }
        return "Orbital Aurora.jpg"
    }()
    @EnvironmentObject private var rcloneManager: RcloneManager
    @EnvironmentObject private var navigationManager: NavigationManager
    @StateObject private var clipboardManager = ClipboardManager.shared
    @State private var enabledRemotes: [String] = SharedData.enabledRemotes
    /// Transient caption under one remote after its filesystem switch was
    /// flipped: why it was refused, or that a local folder moved to FSKit.
    @State private var filesystemNotice: FilesystemNotice? = nil
    @ObservedObject private var bandwidthStore = BandwidthStore.shared
#if os(macOS)
    // Only observe sync manager on macOS where it's displayed in the menu bar
    @StateObject private var syncManager = ScheduledSyncManager.shared
    // Scroll compensation
    @StateObject private var scrollCoordinator = ScrollOffsetCoordinator()
#endif
#if os(iOS)
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @State private var hasAppearedOnce = false
    @State private var wasInBackground = false
    @State private var lastBackgroundTime: Date?
    @State private var showContentBlur = false
    @State private var pendingCodeEditorPath: String?
    @State private var pendingMediaGalleryPath: String?
    @State private var pendingMediaRestoreContext: MediaPlaybackContext?
#endif
    @State private var showingFileProviderRestartConfirmation = false
    @State private var isRestartingFileProvider = false
    @State private var restartError: String?
    @State private var showingRestartError = false
    @State private var showingFileProviderCrashAlert = false
    @State private var crashedFolderPath = ""
    @State private var fpeAuthReason: SharedData.FPEAuthReason = .unknown
    @State var webUsername: String = KeychainManager.shared.getString(forKey: KeychainManager.webUsernameKey) ?? ""
    @State var webPassword: String = KeychainManager.shared.getString(forKey: KeychainManager.webPasswordKey) ?? ""
    @State private var showPassword: Bool = false
    @State private var showingHelp = false
    /// iOS Theater presentation (macOS uses its own "theater-window").
    @State private var showingTheater = EnterSpaceScreenshotMode.isActive
        && EnterSpaceScreenshotMode.scene == "theater"
    /// iOS Photos Library presentation (macOS uses its own "photos-library-window").
    @State private var showingPhotos = EnterSpaceScreenshotMode.isActive
        && EnterSpaceScreenshotMode.scene == "photos"
    /// iOS Music library presentation (macOS uses its own "music-window").
    @State private var showingMusic = EnterSpaceScreenshotMode.isActive
        && EnterSpaceScreenshotMode.scene == "music"
    @State private var showingWelcome = (EnterSpaceScreenshotMode.isActive && EnterSpaceScreenshotMode.scene == "welcome")
        // `-uiTestResetLaunch` (live UI verification only) must land on the real
        // app root, not the first-run Welcome cover — that fullScreenCover
        // blocks the whole UI and made it impossible to drive Settings / the
        // file browser in an XCUITest (which always launches a fresh app with
        // no HasSeenWelcomeGuide flag). Inert in production (flag never passed).
        || (!EnterSpaceScreenshotMode.isActive
            && !ProcessInfo.processInfo.arguments.contains("-uiTestResetLaunch")
            && !UserDefaults.standard.bool(forKey: "HasSeenWelcomeGuide"))
    @State private var remoteToDelete: Remote?
    @State private var showingRemoteDeleteConfirmation = false
    // Edit / Rename sheets are item-driven. With `.sheet(isPresented:)` plus a
    // separate `remoteToEdit`/`remoteToRename` @State, SwiftUI could build the
    // sheet before the remote arrived, and the `if let` then rendered nothing
    // (seen on iPad: Edit / Rename from the context menu did nothing).
    // `Remote.id` is a fresh UUID per access, so key the sheet on the name.
    @State private var editRemoteTarget: RemoteSheetTarget?
    @State private var renameRemoteTarget: RemoteSheetTarget?
    @State private var remoteDeletionError: String?
    @State private var showingRemoteDeletionError = false
    @State var shouldRestoreWebViewURL = true
    @State private var isAdvancedSectionExpanded = false
    @State private var developerModeActive = SharedData.previewModeEnabled
    @State private var selectedTab: Int = {
        // Screenshot automation: route directly to the requested scene's tab.
        guard EnterSpaceScreenshotMode.isActive else { return 0 }
        switch EnterSpaceScreenshotMode.scene {
        // The unified Storage tab (tag 1) now covers remotes AND local folders.
        case "remotes", "files", "gallery", "local": return 1
        default: return 1   // "home" is sparse pre-setup; show the Storage list
        }
    }()  // 0 = Home (conditional), 1 = Storage. Settings/Help are now header buttons.
    @State private var helpNavigationPath = NavigationPath()  // Track Help tab navigation depth
    @State private var logoRotation: Double = 0
    @State private var favoritesVersion = 0
    @State private var recentlyPlayedVersion = 0
#if os(macOS)
    @State var startAtLogin: Bool = false
    @StateObject var bookmarkManager = BookmarkManager.shared
    @State private var showingRenameAlert = false
    @State private var bookmarkToRename: FolderBookmark?
    @State private var newBookmarkName = ""
    @State private var bookmarkToDelete: FolderBookmark?
    @State private var showingBookmarkDeleteConfirmation = false
    @State private var previouslyEnabledSyncIds: Set<UUID> = []
    @State private var allSyncsPaused = false
#elseif os(iOS)
    @State var showingCredentialsAlert = false
    @State var credentialsMessage = ""
    @State var showingWebView = false
    @State private var showingFolderPicker = false

    // Which intent triggered the folder picker. iOS allows only ONE working
    // .fileImporter per view — stacking a second one silently shadows the first,
    // which previously made the Local-tab "add bookmark" button do nothing once
    // the iCloud template picker was added. So both flows share a single
    // .fileImporter and we dispatch on this intent in the completion handler.
    #if os(iOS)
    private enum FolderPickerIntent: Equatable {
        case bookmark
        case iCloudTemplate
        case relink
    }
    @State private var folderPickerIntent: FolderPickerIntent? = nil
    /// The linked folder being repaired via "Relink Folder…" — re-picking the
    /// folder replaces its security-scoped bookmark (same name, fresh grant).
    @State private var bookmarkToRelink: FolderBookmark?
    #endif

    @State private var showingRenameAlert = false
    @State private var bookmarkToRename: FolderBookmark?
    @State private var newBookmarkName = ""
    @State private var bookmarkToDelete: FolderBookmark?
    @State private var showingBookmarkDeleteConfirmation = false
#if os(iOS)
    @State private var browsingBookmarkedFolder: FolderBookmark?
    @State private var browsingAppDocuments = false
#endif
    @StateObject var bookmarkManager = BookmarkManager.shared
    // Use ObservedObject to prevent recreating singleton and triggering unnecessary updates
    @ObservedObject private var biometricAuth = BiometricAuth.shared
    @State private var showingScheduledSyncs = EnterSpaceScreenshotMode.isActive && EnterSpaceScreenshotMode.scene == "syncs"
    /// Settings' "Scheduled Syncs" row: SwiftUI presents one sheet at a time
    /// from a view, so the syncs sheet is raised once Settings has dismissed.
    @State private var showScheduledSyncsAfterSettings = false
#endif
    @Environment(\.openWindow) var openWindow

    @Environment(\.dismiss) var dismiss

    /// `initialTab` / `browsingRemote` let tests open straight onto a tab or a
    /// remote's file browser; the app itself always uses the defaults.
    init(initialTab: Int? = nil, browsingRemote: String? = nil) {
        if let initialTab { _selectedTab = State(initialValue: initialTab) }
        if let browsingRemote { _browsingRemoteFiles = State(initialValue: browsingRemote) }
    }

    /// Bumped when the async Google-credentials audit updates, so rows
    /// showing the warning badge re-render. (Cross-platform — keep OUTSIDE
    /// the iOS/macOS state guards above.)
    @State var googleAuditGeneration = 0

    /// Request Files sheet target arriving via the FPE "Request Files" action
    /// (enterspace://request-files deep link).
    @State var fpeRequestFilesTarget: RequestFilesTarget?
    @State var localPathAuditGeneration = 0


    // File Provider action sheet state (for "Open with Enter Space" from FPE files)
    @State private var showingFPEActionSheet = false
    @State private var fpeActionRemoteName: String = ""
    @State private var fpeActionRemotePath: String = ""
    @State private var fpeActionFileName: String = ""

    // Share-entry state (iOS Share Extension / Shortcuts handing local URLs to us)
    #if os(iOS)
    @State private var shareEntryEditorTarget: ShareEntryEditorTarget?
    @State private var shareEntryGalleryTarget: MediaGalleryTarget?

    /// Screenshot automation: the Keystone `codeeditor` App Store shot. When
    /// scene=="codeeditor" we present the multi-session editor on a demo remote
    /// file; CodeEditorView injects real Swift content + highlighting in
    /// screenshot mode (see CodeEditorView.loadFile / SharedData
    /// codeEditorDemoContent). Inert in production.
    @State private var showingScreenshotCodeEditor =
        EnterSpaceScreenshotMode.isActive && EnterSpaceScreenshotMode.scene == "codeeditor"

    /// QA real-UI verification: write a handful of distinct, recognizable
    /// sample JPEGs into a temp folder so `-ESGalleryDebugLocalFolder` can open
    /// a deterministic local gallery on the simulator. Each tile is a solid
    /// color with a big number so the REVEALED pixels are obviously the real
    /// image (vs the smooth-blur shield). Returns the folder URL, or nil on
    /// failure. Only ever called under the debug launch arg.
    static func makeDebugSampleGalleryFolder() -> URL? {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("es-sca-debug-gallery", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let palette: [(String, UIColor)] = [
            ("01-red", .systemRed), ("02-green", .systemGreen),
            ("03-blue", .systemBlue), ("04-orange", .systemOrange),
            ("05-purple", .systemPurple), ("06-teal", .systemTeal)
        ]
        for (name, color) in palette {
            let url = dir.appendingPathComponent("\(name).jpg")
            if FileManager.default.fileExists(atPath: url.path) { continue }
            let size = CGSize(width: 640, height: 640)
            let img = UIGraphicsImageRenderer(size: size).image { ctx in
                color.setFill()
                ctx.fill(CGRect(origin: .zero, size: size))
                let label = String(name.prefix(2)) as NSString
                let attrs: [NSAttributedString.Key: Any] = [
                    .font: UIFont.boldSystemFont(ofSize: 320),
                    .foregroundColor: UIColor.white
                ]
                let ts = label.size(withAttributes: attrs)
                label.draw(at: CGPoint(x: (size.width - ts.width) / 2,
                                       y: (size.height - ts.height) / 2),
                           withAttributes: attrs)
            }
            try? img.jpegData(compressionQuality: 0.9)?.write(to: url)
        }
        return dir
    }

    /// QA real-UI verification (sensitive-content gallery): when launched with
    /// `-ESGalleryDebugLocalFolder`, materialize a few sample images into a
    /// temp folder and open the LOCAL gallery on them. Combined with
    /// `-ESSensitiveDebugFlagAll` (flags every item) and the age launch arg,
    /// this drives the real gallery blurred/reveal flow on the simulator
    /// without any real flagged media. Inert otherwise. Hoisted out of the
    /// `body` modifier chain — inline, the closure pushed the already-huge
    /// expression past the type-checker's time budget on iOS ("unable to
    /// type-check this expression in reasonable time").
    private func presentDebugSampleGalleryIfRequested() {
        guard ProcessInfo.processInfo.arguments.contains("-ESGalleryDebugLocalFolder"),
              shareEntryGalleryTarget == nil,
              let folder = Self.makeDebugSampleGalleryFolder() else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
            shareEntryGalleryTarget = EphemeralMediaGallery.target(
                forLocal: folder, isDirectory: true
            )
        }
    }
    /// Transient text shown after the share extension's "Save to
    /// Remote" action runs — instructs the user to navigate + paste.
    @State private var shareEntrySaveToRemoteBanner: String?
    /// Pending secure-drop send queued by the share extension. The
    /// sheet body is rendered when this is non-nil.
    @State private var shareEntrySecureDropTarget: ShareEntrySecureDropTarget?
    /// Folder URL handed in by the share extension's "Open in Code
    /// Editor" action when the user shared a directory. Drives the
    /// LocalFilesView sheet that lets them browse + tap a file to
    /// send to the editor.
    @State private var shareEntryFolderBrowseURL: URL?
    @State private var shareEntryFolderBrowseShowing: Bool = false
    #endif

    // Time Portal versioning settings (iOS sheet). Item-driven: with
    // `.sheet(isPresented:)` plus a separate name @State, the sheet could be
    // built with the PREVIOUS (empty) name — "Versioning: " for no remote,
    // reading and saving the config of remote "".
    @State private var versioningSheetTarget: VersioningSettingsTarget?

    #if os(macOS)
    @State private var openRemoteWindows: Set<String> = []
    @State private var folderPickerWindow: NSWindow? = nil
    #endif
    
    
    // Timer only runs when menu bar is visible on macOS to check connection status
    #if os(macOS)
    @State private var timer: Publishers.Autoconnect<Timer.TimerPublisher>?
    #else
    let timer = Timer.publish(every: 5, on: .main, in: .common).autoconnect()
    #endif
    
    // Whether help navigation is deeper than root (viewing a topic detail)
    private var isInHelpDetail: Bool {
        !helpNavigationPath.isEmpty
    }

    // Header glass-button metrics — compact on macOS where they live in the
    // menu-bar popover; full-size touch targets on iOS.
#if os(macOS)
    private static let headerGlyphSize: CGFloat = 12
    private static let headerGlyphFrame: CGFloat = 14
    private static let headerGlyphPadding: CGFloat = 6
    private static let headerScreenCentreMinWidth: CGFloat = 0
#else
    private static let headerScreenCentreMinWidth: CGFloat = 430
    private static let headerGlyphSize: CGFloat = 17
    private static let headerGlyphFrame: CGFloat = 20
    private static let headerGlyphPadding: CGFloat = 10
#endif

    var nav: some View {
        GeometryReader { geometry in
        #if os(iOS)
        // A narrow iPad window: its controls push the left buttons in, leaving no room for the words.
        let showsBrandWords = geometry.containerCornerInsets.topLeading.width == 0 || geometry.size.width >= 450
        #else
        let showsBrandWords = true
        #endif
        // The plans button makes the right side wider than the left. On a phone,
        // centre the title between the two groups.
        let titleShift: CGFloat = showsBrandWords && !AppPlansButton.isHiddenForCapture
            && geometry.size.width < Self.headerScreenCentreMinWidth ? 50 : 0
        // The ZStack's three overlays each use `.frame(maxWidth: .infinity)`
        // to pin the title to the CENTER and the glyph clusters to the
        // edges. Inside a GeometryReader the child is positioned top-LEADING
        // and only offered the proposed size, so without an explicit
        // full-width frame the ZStack could size to less than the screen
        // width and the whole header (title + buttons) drifted off-center /
        // shifted left. Pinning the content to the full geometry width and
        // centering it keeps the title and clusters aligned to the screen.
        ZStack {
                    // TOP-LEFT: Open in Files (root container) + "+" storage menu.
                    HStack(spacing: 6) {
                        Button(action: { fetchRootContainerURL() }) {
                            Image(systemName: "folder")
                                .font(.system(size: Self.headerGlyphSize, weight: .semibold))
                                .foregroundColor(.primary)
                                .frame(width: Self.headerGlyphFrame, height: Self.headerGlyphFrame)
                                .padding(Self.headerGlyphPadding)
                                .contentShape(Circle())
                        }
                        .buttonStyle(.plain)
                        .glassEffect(.regular.interactive(), in: .circle)
                        .accessibilityLabel("Open in Files")
                        .accessibilityIdentifier("header.openInFiles")

                        Menu {
                            Button {
                                addRemoteStorage()
                            } label: {
                                Label("Add Remote Storage", systemImage: "cloud")
                            }
                            .accessibilityIdentifier("header.addRemote")
                            Button {
                                addLocalStorage()
                            } label: {
                                Label("Add Local Folder", systemImage: "folder.badge.plus")
                            }
                            .accessibilityIdentifier("header.addLocalFolder")
                            // Theater / Photos Library now live as cards on the
                            // Home tab (MediaLibraryHomeCardsView) rather than in
                            // this menu — see openTheater()/openPhotos().
                        } label: {
                            Image(systemName: "plus")
                                .font(.system(size: Self.headerGlyphSize, weight: .semibold))
                                .foregroundColor(.primary)
                                .frame(width: Self.headerGlyphFrame, height: Self.headerGlyphFrame)
                                .padding(Self.headerGlyphPadding)
                                .contentShape(Circle())
                        }
                        .menuIndicator(.hidden)
                        .buttonStyle(.plain)
                        .glassEffect(.regular.interactive(), in: .circle)
                        .accessibilityLabel("Add Storage")
                        .accessibilityIdentifier("header.addStorage")
                        Spacer()
                    }
#if os(iOS)
                    // On iPad in windowed mode (Stage Manager), add extra padding for window controls
                    // Window controls appear when horizontal size class is compact on iPad
                    .padding(.leading, geometry.containerCornerInsets.topLeading.width)
#else
                    .padding(.leading, 10)
                    .padding(.vertical, 2)
#endif
                    .frame(maxWidth: .infinity, alignment: .leading)
                // CENTER: "Enter Space" title — stays centered via the ZStack
                // regardless of how many buttons flank it. Font sized to fit the
                // narrowest iPhone width with buttons on both sides.
                HStack(spacing: 4) {
                    // Brand words use dedicated keys (not "Enter", which means
                    // "type/input" in other languages). Locales may translate
                    // to e.g. 进入 + 空间 while English stays Enter + Space.
                    if showsBrandWords {
                        Text(verbatim: NSLocalizedString("Enter Space brand first", tableName: "Localizable", bundle: .main, value: "Enter", comment: "Brand first word")).font(.system(size: 16))
                    }
                    Image("Logo")
                        .resizable()
                        .aspectRatio(contentMode: .fit)
                        .frame(height: 20)
                        .rotationEffect(.degrees(logoRotation))
                        .onTapGesture {
                            withAnimation(.easeInOut(duration: 0.6)) {
                                logoRotation += 360
                            }
                            Task {
                                await rcloneManager.restartServer()
                            }
                        }
                    if showsBrandWords {
                        Text(verbatim: NSLocalizedString("Enter Space brand second", tableName: "Localizable", bundle: .main, value: "Space", comment: "Brand second word")).font(.system(size: 16))
                    }
                }.padding(.horizontal, 8)
                    .padding(.trailing, titleShift)
                    .frame(maxWidth: .infinity, alignment: .center)
                // TOP-RIGHT: Help (?) and Settings (cog) glass circle buttons.
                HStack(spacing: 6) {
                    Spacer()
                    #if os(iOS)
                    // Words only where the header has room for them.
                    HeaderPlansButton(compact: geometry.size.width < 700)
                    #endif
                    Button(action: { openHelp() }) {
                        Image(systemName: "questionmark")
                            .font(.system(size: Self.headerGlyphSize, weight: .semibold))
                            .foregroundColor(.primary)
                            .frame(width: Self.headerGlyphFrame, height: Self.headerGlyphFrame)
                            .padding(Self.headerGlyphPadding)
                            .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .glassEffect(.regular.interactive(), in: .circle)
                    .accessibilityLabel("Help")
                    .accessibilityIdentifier("header.help")

                    Button(action: { openSettings() }) {
                        Image(systemName: "gearshape")
                            .font(.system(size: Self.headerGlyphSize, weight: .semibold))
                            .foregroundColor(.primary)
                            .frame(width: Self.headerGlyphFrame, height: Self.headerGlyphFrame)
                            .padding(Self.headerGlyphPadding)
                            .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .glassEffect(.regular.interactive(), in: .circle)
                    .accessibilityLabel("Settings")
                    .accessibilityIdentifier("header.settings")
                }
                .padding(.trailing, 10)
                #if os(macOS)
                .padding(.vertical, 2)
                #endif
                .frame(maxWidth: .infinity, alignment: .trailing)
            }
        .frame(width: geometry.size.width, alignment: .center)
        .padding(7)
        #if os(iOS)
        .background(
            LinearGradient(
                colors: [
                    Color(UIColor.systemBackground),
                    Color(UIColor.systemBackground).opacity(0)
                ],
                startPoint: .top,
                endPoint: .bottom
            )
            .ignoresSafeArea(edges: .top)
        )
        #endif
        #if os(macOS)
            .onAppear {
                // Start timer only on macOS to check connection status
                timer = Timer.publish(every: 5, on: .main, in: .common).autoconnect()
            }
            .onDisappear {
                // Clean up timer when view disappears
                timer = nil
            }
        #endif
            
        }.frame(maxHeight: 36)
    }

    // MARK: - Header button actions

    private func addRemoteStorage() {
#if os(iOS)
        showingNewRemote = true
#elseif os(macOS)
        openWindow(id: "add-remote-window")
        activateApp()
#endif
    }

    private func addLocalStorage() {
#if os(iOS)
        folderPickerIntent = .bookmark
        showingFolderPicker = true
#elseif os(macOS)
        openMacOSFolderPicker()
#endif
    }

    private func openSettings() {
#if os(iOS)
        showingSettingsSheet = true
#else
        // A real window (NOT a sheet over the menu-bar popover) hosting the
        // fully-wired settings UI — same NSWindow pattern as the SSL config
        // window. ContentView owns all the settings closures, so building the
        // window here keeps them wired without restructuring.
        let view = macOSSettingsTabContent
            .environmentObject(rcloneManager)
            .environmentObject(bookmarkManager)
            .frame(minWidth: 560, minHeight: 480)
        dismissMenuBarPopover()
        let hostingController = NSHostingController(rootView: AnyView(view))
        let window = NSWindow(contentViewController: hostingController)
        window.title = "Enter Space Settings"
        window.setContentSize(NSSize(width: 620, height: 700))
        window.styleMask = [.titled, .closable, .resizable]
        window.center()
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
#endif
    }

    private func openHelp() {
#if os(iOS)
        showingHelp = true
#elseif os(macOS)
        openWindow(id: "help-window")
        activateApp()
#endif
    }

    /// Open the Theater media center. macOS gets its own singleton window;
    /// iOS presents it as a full-screen sheet over the app root.
    private func openTheater() {
#if os(iOS)
        showingTheater = true
#elseif os(macOS)
        openWindow(id: "theater-window")
        activateApp()
#endif
    }

    /// Raise the FSKit consent walkthrough in its own window.
    ///
    /// A window and not a sheet, deliberately. As a sheet this hung off
    /// ContentView, which on macOS is the content of the `MenuBarExtra`
    /// popover — and a popover closes as soon as focus leaves the app. The
    /// entire flow is "open System Settings, flip a switch, come back", so the
    /// popover tore the instructions down at the exact moment the user acted on
    /// them, and there was nothing left to return to. See
    /// `FSKitOnboardingWindow`.
    ///
    /// `activateApp()` for the same reason the other openers call it: this app
    /// is usually frontmost-less, and `openWindow` alone would put the window
    /// behind whatever the user is looking at — including, at launch, behind
    /// nothing at all.
    #if os(macOS)
    private func presentFSKitOnboarding(remoteName: String) {
        FSKitConsent.shared.beginOnboarding(remote: remoteName)
        openWindow(id: FSKitOnboardingWindow.id)
        activateApp()
    }
    #endif

    /// Open the Music library. macOS gets its own singleton window; iOS
    /// presents it full screen over the app root.
    private func openMusic() {
#if os(iOS)
        showingMusic = true
#elseif os(macOS)
        openWindow(id: "music-window")
        activateApp()
#endif
    }

    /// Open the Photos Library media center. macOS gets its own singleton
    /// window; iOS presents it as a full-screen sheet over the app root.
    private func openPhotos() {
#if os(iOS)
        showingPhotos = true
#elseif os(macOS)
        openWindow(id: "photos-library-window")
        activateApp()
#endif
    }

    var remotesView: some View {
        let hiddenRemoteNames = SharedData.hiddenRemoteNames
        let remotesToShow = developerModeActive
            ? rcloneManager.allDisplayRemotes
            : rcloneManager.displayRemotes.filter { !hiddenRemoteNames.contains($0.name ?? "") }
        return ForEach(remotesToShow, id: \.id) { remote in
            storageRemoteRow(remote)
        }
    }

    /// One row for a real rclone remote in the unified Storage list.
    @ViewBuilder
    func storageRemoteRow(_ remote: Remote) -> some View {
        let hiddenRemoteNames = SharedData.hiddenRemoteNames
        let isHiddenRemote = hiddenRemoteNames.contains(remote.name ?? "")
        // Bar shown → it doubles as the row separator (hidden default rule,
        // zeroed horizontal insets). Hidden → restore the normal list separator.
        let barShown = storageUsageBarsVisible
        // Google now requires the user's OWN API credentials for Drive/Photos —
        // flag remotes still riding on shared defaults (cached; refreshed
        // asynchronously from decrypted config — see googleAuditGeneration).
        let _ = googleAuditGeneration
        let needsGoogleCreds = SharedData.googleRemotesMissingOwnCredentials().contains(remote.name ?? "")
        // Local-path audit is likewise cached and refreshed asynchronously
        // from decrypted config — re-render rows when results land so the
        // FPE enable gating uses the real answer.
        let _ = localPathAuditGeneration
#if os(iOS)
            // Row content + a full-width progress bar pinned to the bottom edge.
            // The bar spans edge-to-edge (it replaces the default separator) by
            // zeroing the row's leading/trailing insets and only padding the
            // CONTENT horizontally — the bar keeps the full row width.
            VStack(spacing: 0) {
              HStack {
                // Provider icon - tap to toggle file provider
                ProviderIcon(
                    providerType: remote.type,
                    size: 28,
                    isEnabled: remoteIsSurfaced(remote.name ?? "")
                )
                .onTapGesture {
                    toggleFilesystemExposure(remote.name ?? "")
                }

                // Google credential migration warning — tap opens the edit
                // form, which explains the requirement and links the guide.
                if needsGoogleCreds {
                    Button {
                        editRemoteTarget = RemoteSheetTarget(remote)
                    } label: {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundColor(.orange)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Google credentials update needed")
                }

                // Rest of row - tap to browse (entire row is tappable)
                Button {
                    SharedData.recordStorageAccess("rm:\(remote.name ?? "")", at: Date().timeIntervalSince1970)
                    DispatchQueue.main.async {
                        browsingRemoteFiles = remote.name
                    }
                } label: {
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 6) {
                                Text(remote.displayName.isEmpty ? (remote.name ?? "Unknown Remote") : remote.displayName)
                                    .foregroundColor(.primary)
                                RemoteLockdownBadge(remote: remote.name ?? "")
                            }
                            // Show warning or normal type
                            if let notice = filesystemNotice, notice.remote == remote.name {
                                Text(notice.message)
                                    .font(.caption)
                                    .foregroundColor(notice.isRefusal ? .orange : .secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                                    .transition(.opacity)
                            } else if needsGoogleCreds {
                                Text("Google credentials update needed")
                                    .font(.caption)
                                    .foregroundColor(.orange)
                                    .transition(.opacity)
                            } else {
                                Text(Provider.displayName(for: remote.type))
                                    .font(.caption)
                                    .foregroundColor(.secondary)
                                    .transition(.opacity)
                            }
                            // At-a-glance used/free space is now shown as the
                            // full-width progress bar at the BOTTOM of the row
                            // (see the VStack wrapper below) and in the context
                            // menu — no inline readout text in the row anymore.
                        }

                        Spacer()

                        Image(systemName: "chevron.right")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("storage.row.\(remote.name ?? "")")
            }
            .contextMenu {
                // Space readout (rclone about) at the top of the menu when known.
                if let readout = RemoteSpaceStore.shared.info(for: remote.name ?? "")?.readout {
                    Section { Label(readout, systemImage: "internaldrive") }
                }
                if needsGoogleCreds {
                    Button {
                        editRemoteTarget = RemoteSheetTarget(remote)
                    } label: {
                        Label("Update Google Credentials…", systemImage: "exclamationmark.triangle.fill")
                    }
                }
                RemoteLockdownMenuItems(remote: remote.name ?? "")
                Button {
                    editRemoteTarget = RemoteSheetTarget(remote)
                } label: {
                    Label("Edit Remote", systemImage: "pencil")
                }
                .accessibilityIdentifier("remote.edit")

                Button {
                    renameRemoteTarget = RemoteSheetTarget(remote)
                } label: {
                    Label("Rename Remote", systemImage: "character.cursor.ibeam")
                }
                .accessibilityIdentifier("remote.rename")

                Button {
                    versioningSheetTarget = VersioningSettingsTarget(remoteName: remote.name ?? "")
                } label: {
                    Label(PlanText.paid(String(localized: "Versioning Settings")), systemImage: "clock.arrow.circlepath")
                }
                .accessibilityIdentifier("remote.versioning")


                // Show FPE toggle: always show if already enabled (to allow disabling),
                // or if the remote supports FPE
                let _remoteName = remote.name ?? ""
                let _isCurrentlyEnabled = enabledRemotes.contains(_remoteName)
                let _canEnableFPE = (SharedData.fileProviderServesLocalFolders || !SharedData.remotePointsToLocalPath(_remoteName)) && !DirectRcloneInterface.shared.isUnsupportedFPERemote(_remoteName)
                if _isCurrentlyEnabled || _canEnableFPE {
                    Button {
                        // Menu equivalent of the provider icon: the same
                        // master switch, not a direct write to the derived
                        // File Provider membership list.
                        SharedData.setRemoteFilesystemExposed(!_isCurrentlyEnabled, for: _remoteName)
                        enabledRemotes = SharedData.enabledRemotes
                        signalFPERootContainer()
                    } label: {
                        Label(_isCurrentlyEnabled ? "Disable in Files" : "Enable in Files",
                              systemImage: _isCurrentlyEnabled ? "folder.badge.minus" : "folder.badge.plus")
                    }
                }

                Divider()

                Button {
                    FavoritesManager.shared.toggleRemoteHiddenFromTV(remote.name ?? "")
                } label: {
                    let isHiddenFromTV = FavoritesManager.shared.isRemoteHiddenFromTV(remote.name ?? "")
                    Label(isHiddenFromTV ? "Show on Apple TV" : "Hide from Apple TV",
                          systemImage: isHiddenFromTV ? "appletv" : "appletv.fill")
                }

                Button(role: .destructive) {
                    remoteToDelete = remote
                    showingRemoteDeleteConfirmation = true
                } label: {
                    Label("Remove Remote", systemImage: "trash")
                }

                // Developer mode: Hide/Show remote
                if developerModeActive {
                    Divider()
                    let remoteName = remote.name ?? ""
                    let isHidden = SharedData.hiddenRemoteNames.contains(remoteName)
                    Button {
                        SharedData.toggleRemoteHidden(remoteName)
                        rcloneManager.objectWillChange.send()
                        // Hidden state changes the FPE root AND the
                        // all-enabled-remotes serves — push it through.
                        signalFPERootContainer()
                    } label: {
                        Label(isHidden ? "Show Remote" : "Hide Remote",
                              systemImage: isHidden ? "eye" : "eye.slash")
                    }
                }
            }
            .opacity(isHiddenRemote && developerModeActive ? 0.5 : 1.0)
            // Keep the tappable content inset from the row edges…
            .padding(.horizontal, 16)
            // Mirror the spacing the row gets ABOVE the name (listRowInsets top)
            // BELOW the provider subtext, so the content isn't crammed against
            // the bottom rule.
            .padding(.bottom, 8)

              // Bottom rule, full-width in BOTH states: the usage bar when bars
              // are shown (it doubles as the separator), otherwise a plain
              // Divider. Both reach edge-to-edge because the row's horizontal
              // insets are zeroed — so hiding the bars no longer indents the
              // separator or double-pads the row into a "fat" look.
              if barShown {
                  RemoteSpaceBar(remote: remote.name ?? "")
              } else {
                  Divider()
              }
            }
            .listRowSeparator(.hidden)
            .listRowInsets(EdgeInsets(top: 8, leading: 0, bottom: 0, trailing: 0))
#else // macOS - use separate window for Edit Remote to avoid menu bar issues
            VStack(spacing: 0) {
              HStack(spacing: 8) {
                // Provider icon - tap to toggle file provider
                ProviderIcon(
                    providerType: remote.type,
                    size: 24,
                    isEnabled: remoteIsSurfaced(remote.name ?? "")
                )
                .onTapGesture {
                    toggleFilesystemExposure(remote.name ?? "")
                }

                // Google credential migration warning — click opens the edit
                // window, which explains the requirement and links the guide.
                if needsGoogleCreds {
                    Button {
                        if let name = remote.name {
                            openWindow(id: "edit-remote-window", value: EditRemoteTarget(remoteName: name, remoteType: remote.type))
                            activateApp()
                        }
                    } label: {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundColor(.orange)
                    }
                    .buttonStyle(.plain)
                    .help("Google now requires your own API credentials — click to update")
                    .accessibilityLabel("Google credentials update needed")
                }

                // Rest of row - tap to open remote window (entire row is tappable)
                Button {
                    if let remoteName = remote.name {
                        SharedData.recordStorageAccess("rm:\(remoteName)", at: Date().timeIntervalSince1970)
                        openRemoteWindow(remoteName: remoteName)
                        activateApp()
                    }
                } label: {
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 6) {
                                Text(remote.displayName.isEmpty ? (remote.name ?? "Unknown Remote") : remote.displayName)
                                    .foregroundColor(.primary)
                                RemoteLockdownBadge(remote: remote.name ?? "")
                            }
                            // Show warning or normal type
                            if let notice = filesystemNotice, notice.remote == remote.name {
                                Text(notice.message)
                                    .font(.caption)
                                    .foregroundColor(notice.isRefusal ? .orange : .secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                                    .transition(.opacity)
                            } else if needsGoogleCreds {
                                Text("Google credentials update needed")
                                    .font(.caption)
                                    .foregroundColor(.orange)
                                    .transition(.opacity)
                            } else {
                                Text(Provider.displayName(for: remote.type))
                                    .font(.caption)
                                    .foregroundColor(.secondary)
                                    .transition(.opacity)
                            }
                        }

                        Spacer()

                        Image(systemName: "chevron.right")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .contextMenu {
                // Used/free space readout (rclone about) at the top when known.
                if let readout = RemoteSpaceStore.shared.info(for: remote.name ?? "")?.readout {
                    Section { Label(readout, systemImage: "internaldrive") }
                }
                if needsGoogleCreds {
                    Button {
                        if let name = remote.name {
                            openWindow(id: "edit-remote-window", value: EditRemoteTarget(remoteName: name, remoteType: remote.type))
                            activateApp()
                        }
                    } label: {
                        Label("Update Google Credentials…", systemImage: "exclamationmark.triangle.fill")
                    }
                }
                RemoteLockdownMenuItems(remote: remote.name ?? "")
                Button {
                    // Use separate window for Edit Remote on macOS to avoid menu bar issues
                    if let name = remote.name {
                        openWindow(id: "edit-remote-window", value: EditRemoteTarget(remoteName: name, remoteType: remote.type))
                        activateApp()
                    }
                } label: {
                    Label("Edit Remote", systemImage: "pencil")
                }

                Button {
                    // Use separate window for Rename Remote on macOS
                    if let name = remote.name {
                        openWindow(id: "rename-remote-window", value: RenameRemoteTarget(remoteName: name))
                        activateApp()
                    }
                } label: {
                    Label("Rename Remote", systemImage: "character.cursor.ibeam")
                }

                Button {
                    // Use separate window for Versioning Settings on macOS
                    if let name = remote.name {
                        openWindow(id: "versioning-settings-window", value: VersioningSettingsTarget(remoteName: name))
                        activateApp()
                    }
                } label: {
                    Label(PlanText.paid(String(localized: "Versioning Settings")), systemImage: "clock.arrow.circlepath")
                }


                // Show FPE toggle: always show if already enabled (to allow disabling),
                // or if the remote supports FPE
                let _remoteName2 = remote.name ?? ""
                let _isCurrentlyEnabled2 = remoteIsSurfaced(_remoteName2)
                let _canEnable2: Bool = {
                    if case .expose = ESFilesystemExposure.decideEnable(
                        currentMode: SharedData.filesystemIntegrationMode(for: _remoteName2),
                        blocker: fileProviderBlocker(for: _remoteName2)) { return true }
                    return false
                }()
                if _isCurrentlyEnabled2 || _canEnable2 {
                    Button {
                        // Menu equivalent of the provider icon: the same
                        // master switch, with the same File Provider → FSKit
                        // routing for local folders.
                        toggleFilesystemExposure(_remoteName2)
                    } label: {
                        Label(_isCurrentlyEnabled2 ? "Disable in Finder" : "Enable in Finder",
                              systemImage: _isCurrentlyEnabled2 ? "folder.badge.minus" : "folder.badge.plus")
                    }
                }

                // Native filesystem integration: File Provider, FSKit, or Both.
                // FSKit mounts the remote as a real POSIX volume backed directly
                // by rclone's in-process VFS (no NetFS layer). Default = File Provider.
                let _fsRemoteName = remote.name ?? ""
                if !_fsRemoteName.isEmpty {
                    let _currentMode = SharedData.filesystemIntegrationMode(for: _fsRemoteName)
                    // The File Provider cannot serve a local folder (its own
                    // sandbox cannot open the app's folder bookmarks), so
                    // don't offer the modes that would rely on it.
                    let _fpBlocked = fileProviderBlocker(for: _fsRemoteName) != nil
                    Menu {
                        ForEach(FilesystemIntegrationMode.allCases) { mode in
                            Button {
                                applyIntegrationMode(mode, for: _fsRemoteName)
                            } label: {
                                if mode == _currentMode {
                                    Label(mode.displayName, systemImage: "checkmark")
                                } else {
                                    Text(mode.displayName)
                                }
                            }
                            .disabled(_fpBlocked && mode.usesFileProvider && mode != _currentMode)
                        }
                    } label: {
                        Label("Finder Integration (\(_currentMode.displayName))",
                              systemImage: "externaldrive.badge.plus")
                    }

                    // Streaming writes: the copy runs at upload speed and is finished when it
                    // says so. Only for the FSKit volume; see FSKitStreamingWrites.
                    if _currentMode.usesFSKit {
                        let _streaming = FSKitStreamingWrites.isOn(_fsRemoteName)
                        Button {
                            FSKitStreamingWrites.set(!_streaming, for: _fsRemoteName)
                        } label: {
                            Label(_streaming ? "Stream Writes: On" : "Stream Writes: Off",
                                  systemImage: _streaming ? "checkmark.circle" : "arrow.up.circle")
                        }
                        .help("Send writes straight to the remote so a copy only finishes when the data is there. New files are written start to end; existing files can be edited in place on SFTP, SMB, Azure Files and local folders, and only replaced elsewhere. Applying this briefly disconnects the remote from the volume.")
                        // In-place edits: ranged writes into existing files, on by default where the
                        // remote's storage can write at an offset. Only meaningful while streaming.
                        if _streaming {
                            let _inPlace = FSKitInPlaceEdits.isOn(_fsRemoteName)
                            Button {
                                FSKitInPlaceEdits.set(!_inPlace, for: _fsRemoteName)
                            } label: {
                                Label(_inPlace ? "Edit Files in Place: On" : "Edit Files in Place: Off",
                                      systemImage: _inPlace ? "checkmark.circle" : "pencil.slash")
                            }
                            .help("Let apps change part of a file on this remote (tags written into a film, say) by sending just those bytes, where the storage supports it: SFTP, SMB, Azure Files and local folders. Off, a changed file is uploaded whole again, as before. Applying this rebuilds the remote on the volume.")
                        }
                    }
                }

                Divider()

                Button {
                    FavoritesManager.shared.toggleRemoteHiddenFromTV(remote.name ?? "")
                } label: {
                    let isHiddenFromTV = FavoritesManager.shared.isRemoteHiddenFromTV(remote.name ?? "")
                    Label(isHiddenFromTV ? "Show on Apple TV" : "Hide from Apple TV",
                          systemImage: isHiddenFromTV ? "appletv" : "appletv.fill")
                }

                Button(role: .destructive) {
                    remoteToDelete = remote
                    showRemoteDeleteConfirmation(remote: remote)
                } label: {
                    Label("Remove Remote", systemImage: "trash")
                }

                // Developer mode: Hide/Show remote
                if developerModeActive {
                    Divider()
                    let remoteName = remote.name ?? ""
                    let isHidden = SharedData.hiddenRemoteNames.contains(remoteName)
                    Button {
                        SharedData.toggleRemoteHidden(remoteName)
                        rcloneManager.objectWillChange.send()
                        // Hidden state changes the FPE root AND the
                        // all-enabled-remotes serves — push it through.
                        signalFPERootContainer()
                    } label: {
                        Label(isHidden ? "Show Remote" : "Hide Remote",
                              systemImage: isHidden ? "eye" : "eye.slash")
                    }
                }
            }
            .opacity(isHiddenRemote && developerModeActive ? 0.5 : 1.0)

              // Bottom rule, full-width in BOTH states: the usage bar when bars
              // are shown (it doubles as the separator), otherwise a plain
              // Divider — both edge-to-edge (horizontal insets zeroed) so the
              // off state lines up with the on state instead of indenting.
              if barShown {
                  RemoteSpaceBar(remote: remote.name ?? "")
              } else {
                  Divider()
              }
            }
            .listRowSeparator(.hidden)
            .listRowInsets(EdgeInsets(top: 6, leading: 0, bottom: 0, trailing: 0))
#endif
    }

    // MARK: - Unified Storage list

    /// Build the unified, sorted list of storage items: App Documents, local
    /// folders (each shown once — its hidden alias remote is filtered out of the
    /// remotes list already), and real remotes.
    func sortedStorageItems() -> [StorageItem] {
        let hiddenRemoteNames = SharedData.hiddenRemoteNames
        let remotesToShow = developerModeActive
            ? rcloneManager.allDisplayRemotes
            : rcloneManager.displayRemotes.filter { !hiddenRemoteNames.contains($0.name ?? "") }
        let hiddenBookmarkIDs = SharedData.hiddenBookmarkIDs
        // Screenshot mode: bookmarks are the user's REAL linked folders (only
        // remotes are stubbed by the demo dataset) — exclude them so captures
        // never leak real folder names.
        let visibleBookmarks = EnterSpaceScreenshotMode.isActive
            ? []
            : (developerModeActive
                ? bookmarkManager.bookmarks
                : bookmarkManager.bookmarks.filter { !hiddenBookmarkIDs.contains($0.id.uuidString) })

        var items: [StorageItem] = [.appDocuments]
        items += visibleBookmarks.map { StorageItem.localFolder($0) }
        // Structurally exclude bookmark-alias remotes (device-prefixed by
        // construction): THIS device's aliases are merged into their bookmark
        // row above (one item, one rename, one delete — browsing goes through
        // the alias), and OTHER devices' aliases are unreachable dead refs
        // here. Do NOT rely on the iCloud alias-name list for this — if KVS is
        // stale or clobbered the alias and the folder would both show.
        // Device-prefixed NON-alias remotes are a different story: an
        // encrypted remote created from a bookmark folder's context menu is
        // device-prefixed too (its underlying path only resolves on this
        // device) but has no bookmark row to merge into — hiding it made
        // "Create Encrypted Remote" look like it silently failed. Show this
        // device's; other devices' still can't resolve here.
        items += remotesToShow
            .filter { remote in
                guard let name = remote.name,
                      DeviceIdentifier.isDeviceSpecificRemote(name) else { return true }
                return remote.type != "alias"
                    && DeviceIdentifier.shared.belongsToThisDevice(name)
            }
            .map { StorageItem.remote($0) }

        switch storageSortMode {
        case .alphabetical:
            return items.sorted {
                $0.sortName.localizedCaseInsensitiveCompare($1.sortName) == .orderedAscending
            }
        case .recentlyUsed:
            let access = SharedData.storageLastAccessed
            return items.sorted { a, b in
                let ta = access[a.id] ?? 0
                let tb = access[b.id] ?? 0
                if ta != tb { return ta > tb }
                return a.sortName.localizedCaseInsensitiveCompare(b.sortName) == .orderedAscending
            }
        }
    }

    // Folder-glyph metrics for local items, matched to ProviderIcon's footprint
    // in the same list (28pt rows on iOS, 24pt on macOS).
#if os(macOS)
    private static let storageIconSize: CGFloat = 24
    private static let storageFolderGlyphSize: CGFloat = 17
#else
    private static let storageIconSize: CGFloat = 28
    private static let storageFolderGlyphSize: CGFloat = 20
#endif

    /// The on-disk URL for the App-Documents folder, used to read the backing
    /// volume's capacity for the usage bar.
    private var appDocumentsURL: URL? {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
    }

    /// The "App Documents" row — a plain folder with no backing remote. Carries
    /// a full-width usage bar (driven by the local volume's capacity) the same
    /// way `storageRemoteRow` does, so local rows are equal-height with remotes.
    @ViewBuilder
    func storageAppDocumentsRow() -> some View {
        let barShown = storageUsageBarsVisible
        VStack(spacing: 0) {
          Button {
            SharedData.recordStorageAccess("__app_documents__", at: Date().timeIntervalSince1970)
#if os(iOS)
            browsingAppDocuments = true
#elseif os(macOS)
            openWindow(id: "local-files-window", value: "App Documents")
            activateApp()
#endif
        } label: {
            HStack {
                Image(systemName: "folder.fill")
                    .font(.system(size: Self.storageFolderGlyphSize))
                    .foregroundColor(.accentColor)
                    .frame(width: Self.storageIconSize, height: Self.storageIconSize)
                VStack(alignment: .leading, spacing: 2) {
                    Text("App Documents")
                        .foregroundColor(.primary)
                    Text("Local Folder")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
                Spacer()
                Image(systemName: "chevron.right")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
            .contentShape(Rectangle())
          }
          .buttonStyle(.plain)
          .accessibilityIdentifier("storage.row.appDocuments")
#if os(iOS)
          .padding(.horizontal, 16)
          .padding(.bottom, 8)
#elseif os(macOS)
          .padding(.horizontal, 8)
          .padding(.vertical, 4)
#endif

          // Bottom rule, full-width in BOTH states: the local-volume usage bar
          // when bars are shown, otherwise a plain Divider — both edge-to-edge
          // so the off state matches the on state.
          if barShown, let url = appDocumentsURL {
              RemoteSpaceBar(localPath: url)
          } else {
              Divider()
          }
        }
        .listRowSeparator(.hidden)
        .listRowInsets(EdgeInsets(top: 8, leading: 0, bottom: 0, trailing: 0))
    }

    /// One row for a local folder. It browses through the folder's hidden alias
    /// remote (so it gets the full rclone file browser) when that alias exists,
    /// and carries a combined menu: folder actions (rename/remove the linked
    /// folder) plus the relevant remote action (versioning).
    @ViewBuilder
    func storageLocalFolderRow(_ bookmark: FolderBookmark) -> some View {
        let hiddenBookmarkIDs = SharedData.hiddenBookmarkIDs
        let isHiddenBookmark = hiddenBookmarkIDs.contains(bookmark.id.uuidString)
        let aliasName = DeviceIdentifier.shared.addPrefix(to: bookmark.name)
        let aliasRemote = rcloneManager.remotes.first { $0.name == aliasName }
        let barShown = storageUsageBarsVisible
        // Resolve the bookmark's on-disk URL (cached, off-main) so the usage bar
        // can read its backing volume's capacity. nil while still resolving /
        // on failure → the bar simply renders the faint track.
        let localURL = bookmarkManager.displayURL(for: bookmark)

        let linkBroken = bookmarkManager.resolutionFailed(for: bookmark)

        VStack(spacing: 0) {
        Button {
            // A broken link can't browse — the most useful tap is the repair.
            // Don't shove the folder picker at someone whose drive is simply
            // unplugged — there is nothing to pick, and "fixing" it by pointing
            // the bookmark somewhere else is the wrong repair for a disk that
            // will be fine the moment it is plugged back in.
            if linkBroken, !bookmarkManager.isOnDetachedVolume(bookmark) {
                relinkFolder(bookmark)
                return
            }
            if linkBroken { return }
            SharedData.recordStorageAccess("bm:\(bookmark.id.uuidString)", at: Date().timeIntervalSince1970)
            if aliasRemote != nil {
#if os(iOS)
                browsingRemoteFiles = aliasName
#elseif os(macOS)
                openRemoteWindow(remoteName: aliasName)
                activateApp()
#endif
            } else {
#if os(iOS)
                browsingBookmarkedFolder = bookmark
#elseif os(macOS)
                if bookmark.resolveURL() != nil {
                    openWindow(id: "local-files-window", value: bookmark.name)
                    activateApp()
                }
#endif
            }
        } label: {
            HStack {
                Image(systemName: "folder.fill")
                    .font(.system(size: Self.storageFolderGlyphSize))
                    .foregroundColor(.accentColor)
                    .frame(width: Self.storageIconSize, height: Self.storageIconSize)
                VStack(alignment: .leading, spacing: 2) {
                    Text(bookmark.name)
                        .foregroundColor(.primary)
                    // Resolve OFF the main thread (cached). Resolving inline here
                    // watchdog-killed the app on legacy File Provider bookmarks.
                    if let url = bookmarkManager.displayURL(for: bookmark) {
                        let typeLabel = url.lastPathComponent == "com~apple~CloudDocs" ? "iCloud Drive" : "Local Folder"
                        Text(typeLabel)
                            .font(.caption)
                            .foregroundColor(.secondary)
                    } else if linkBroken, bookmarkManager.isOnDetachedVolume(bookmark) {
                        // The drive is unplugged. That is a fact about today,
                        // not a fault to fix, so it gets the same weight as any
                        // other secondary line — no red, no triangle.
                        Text(bookmarkManager.detachedVolumeName(bookmark).map {
                            String(localized: "\($0) isn't connected")
                        } ?? String(localized: "Currently unavailable"))
                            .font(.caption)
                            .foregroundColor(.secondary)
                    } else if linkBroken {
                        Text("Folder link broken — tap to fix")
                            .font(.caption)
                            .foregroundColor(.red)
                    } else {
                        Text("Local Folder")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                }
                Spacer()
                // An unplugged drive gets a quiet eject glyph, not a warning
                // triangle — nothing is wrong and there is nothing to act on.
                if bookmarkManager.isOnDetachedVolume(bookmark) {
                    Image(systemName: "eject")
                        .foregroundColor(.secondary)
                        .font(.caption)
                } else if bookmark.isStale || linkBroken {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundColor(.orange)
                        .font(.caption)
                }
                Image(systemName: "chevron.right")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
#if os(iOS)
        .padding(.horizontal, 16)
        .padding(.bottom, 8)
#elseif os(macOS)
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
#endif
        .opacity(isHiddenBookmark && developerModeActive ? 0.5 : 1.0)
        .contextMenu {
            // Used/free space readout (local volume capacity) at the top of the
            // menu when known — feature parity with the remote rows, which show
            // the rclone `about` readout here.
            if let localURL, let readout = RemoteSpaceStore.shared.localInfo(for: localURL)?.readout {
                Section { Label(readout, systemImage: "internaldrive") }
            }
            // Folder (linked-bookmark) actions
            Button {
                bookmarkToRename = bookmark
                newBookmarkName = bookmark.name
                showingRenameAlert = true
            } label: {
                Label("Rename Folder", systemImage: "pencil")
            }
            // Always offered — repairs a revoked security-scoped grant OR
            // points the link at a folder that moved, without losing the
            // bookmark's name, alias remote, or any syncs referencing it.
            Button {
                relinkFolder(bookmark)
            } label: {
                Label(linkBroken && !bookmarkManager.isOnDetachedVolume(bookmark)
                        ? "Fix Folder Link…" : "Relink Folder…",
                      systemImage: linkBroken && !bookmarkManager.isOnDetachedVolume(bookmark)
                        ? "exclamationmark.triangle.fill" : "link")
            }
            Button(role: .destructive) {
                bookmarkToDelete = bookmark
                showingBookmarkDeleteConfirmation = true
            } label: {
                Label("Remove Folder", systemImage: "trash")
            }

            // Remote action available on the backing alias (no FPE/TV — local
            // paths can't be served to Files/Finder, so those are omitted).
            if let aliasRemote, let aliasRemoteName = aliasRemote.name {
                Divider()
                Button {
#if os(iOS)
                    versioningSheetTarget = VersioningSettingsTarget(remoteName: aliasRemoteName)
#elseif os(macOS)
                    openWindow(id: "versioning-settings-window", value: VersioningSettingsTarget(remoteName: aliasRemoteName))
                    activateApp()
#endif
                } label: {
                    Label(PlanText.paid(String(localized: "Versioning Settings")), systemImage: "clock.arrow.circlepath")
                }
            }

            if developerModeActive {
                Divider()
                Button {
                    SharedData.toggleBookmarkHidden(bookmark.id.uuidString)
                    bookmarkManager.objectWillChange.send()
                } label: {
                    Label(isHiddenBookmark ? "Show Folder" : "Hide Folder",
                          systemImage: isHiddenBookmark ? "eye" : "eye.slash")
                }
            }
        }

          // Bottom rule, full-width in BOTH states: the bookmark's backing
          // local-volume usage bar when bars are shown, otherwise a plain
          // Divider — both edge-to-edge so the off state matches the on state.
          if barShown, let localURL {
              RemoteSpaceBar(localPath: localURL)
          } else {
              Divider()
          }
        }
        .listRowSeparator(.hidden)
        .listRowInsets(EdgeInsets(top: 8, leading: 0, bottom: 0, trailing: 0))
        // Make sure the volume capacity is fetched even when the usage bar is
        // hidden (the bar normally drives the fetch), so the context-menu
        // readout is reliably present — same parity as remotes.
        .task(id: localURL) {
            if let localURL { RemoteSpaceStore.shared.ensureFreshLocal(path: localURL) }
        }
    }

    // MARK: - FPE Auth Alert Content

    /// Title for the FPE authentication alert based on the reason
    private var fpeAuthAlertTitle: String {
        switch fpeAuthReason {
        case .encryptedRemoteKeyNotCached:
            return "Encrypted Remote Setup Complete"
        case .largeDirectoryMemoryLimit:
            #if os(iOS)
            return "Opened from Files App"
            #else
            return "Opened from Finder"
            #endif
        case .unknown, .lockdown:
            #if os(iOS)
            return "Opened from Files App"
            #else
            return "Opened from Finder"
            #endif
        }
    }

    /// Message for the FPE authentication alert based on the reason
    private var fpeAuthAlertMessage: String {
        // Extract folder name for display
        let folderName = (crashedFolderPath as NSString).lastPathComponent

        switch fpeAuthReason {
        case .encryptedRemoteKeyNotCached:
            #if os(iOS)
            return "The encrypted remote '\(folderName)' has been opened and its decryption key is now cached.\n\nYou can now access this remote seamlessly from the Files app."
            #else
            return "The encrypted remote '\(folderName)' has been opened and its decryption key is now cached.\n\nYou can now access this remote seamlessly from Finder."
            #endif
        case .largeDirectoryMemoryLimit:
            #if os(iOS)
            return "The folder '\(folderName)' is too large to load within the Files app's memory limits.\n\nWe've opened it here in Enter Space instead, where there are no such restrictions."
            #else
            return "The folder '\(folderName)' is too large to load within Finder's memory limits.\n\nWe've opened it here in Enter Space instead, where there are no such restrictions."
            #endif
        case .unknown, .lockdown:
            #if os(iOS)
            return "The remote '\(folderName)' couldn't be loaded in the Files app. This may be an authentication or configuration issue.\n\nPlease ensure this remote is accessible in Enter Space, then try again in the Files app."
            #else
            return "The remote '\(folderName)' couldn't be loaded in Finder. This may be an authentication or configuration issue.\n\nPlease ensure this remote is accessible in Enter Space, then try again in Finder."
            #endif
        }
    }


    var body: some View {
        bodyContent
            // Async audits over decrypted config: refresh when the view comes
            // up and whenever the remotes list changes; bump the generation so
            // warning badges re-render when results land.
            .task {
                SharedData.refreshGoogleCredentialAudit()
                SharedData.refreshLocalPathAudit()
                // Resume watching any active file requests for arrivals.
                FileRequestMonitor.shared.startIfNeeded()
            }
            .onChange(of: rcloneManager.remotes.count) { _, _ in
                SharedData.refreshGoogleCredentialAudit()
                SharedData.refreshLocalPathAudit()
            }
            .onReceive(NotificationCenter.default.publisher(for: SharedData.googleCredAuditUpdated)) { _ in
                googleAuditGeneration += 1
            }
            .onReceive(NotificationCenter.default.publisher(for: SharedData.localPathAuditUpdated)) { _ in
                localPathAuditGeneration += 1
            }
    }

    @ViewBuilder
    private var bodyContent: some View {
#if os(iOS)
        ZStack {
            // Always keep the main content view in the hierarchy so navigation
            // state, open sheets, scroll position, etc. are preserved while locked.
            // The lock screen and blur overlays sit on top to hide content.
            mainContentViewWithModifiers
                .disabled(biometricAuth.isBiometricEnabled && !biometricAuth.isUnlocked)
                .task { RemoteLockdownController.shared.start() }

            // Biometric lock overlay — covers content but doesn't destroy it
            if biometricAuth.isBiometricEnabled && !biometricAuth.isUnlocked {
                BiometricLockView()
                    .transition(.opacity.animation(.easeInOut(duration: 0.25)))
                    .zIndex(999)
            }

            // Blur overlay that covers everything when app resigns active
            // But don't show blur if we need to unlock the app
            if showContentBlur && !(biometricAuth.isBiometricEnabled && !biometricAuth.isUnlocked) {
                Rectangle()
                    .fill(.ultraThinMaterial)
                    .ignoresSafeArea(.all, edges: .all)
                    .transition(.opacity.animation(.linear(duration: 0.1)))
                    .zIndex(1000) // Ensure it's on top of everything
            }
        }
#else
        mainContentViewWithModifiers
            .task { RemoteLockdownController.shared.start() }
#endif
    }

    private var mainContentView: some View {
#if os(iOS)
        iOSMainContent
#else
        VStack {
            nav
            macOSMainContent
        }
        // The MenuBarExtra window sizes to the content's ideal size — with only
        // a 200pt minimum the popover collapsed and the header (4 glass buttons
        // + title) looked crammed; 480 read too wide. ~380 is the sweet spot.
        .frame(minWidth: 360, idealWidth: 380, maxWidth: .infinity,
               minHeight: 520, idealHeight: 640, maxHeight: .infinity)
        .background(Color(NSColor.windowBackgroundColor).opacity(0.75))
#endif
    }

    // MARK: - iOS Main Content (extracted to help compiler)

#if os(iOS)
    @ViewBuilder
    private var iOSMainContent: some View {
        if browsingAppDocuments {
            LocalFilesView(
                isPresented: $browsingAppDocuments,
                bookmarkURL: nil,
                bookmarkName: "App Documents"
            )
        } else if let bookmark = browsingBookmarkedFolder {
            LocalFilesView(
                isPresented: Binding<Bool>(
                    get: { browsingBookmarkedFolder != nil },
                    set: { _ in browsingBookmarkedFolder = nil }
                ),
                // Prefer the cached (off-main) resolution the row already
                // populated; fall back to a synchronous resolve only if this
                // folder was never rendered (rare). Avoids the watchdog hang.
                bookmarkURL: bookmarkManager.displayURL(for: bookmark) ?? bookmark.resolveURL(),
                bookmarkName: bookmark.name
            )
        } else if let remoteName = browsingRemoteFiles {
            RemoteFilesView(
                remote: remoteName,
                isPresented: Binding<Bool>(
                    get: { browsingRemoteFiles != nil },
                    set: { _ in
                        browsingRemoteFiles = nil
                        pendingRemotePath = nil
                        pendingAutoOpenFile = nil
                    }
                ),
                initialPath: pendingRemotePath,
                onSelectRemote: { newRemote in
                    // Switch to the new remote at root
                    pendingRemotePath = URL(fileURLWithPath: "/")
                    pendingAutoOpenFile = nil
                    browsingRemoteFiles = newRemote
                },
                autoOpenFile: pendingAutoOpenFile
            )
            // Force view recreation when remote changes to reset all @State (path, files, breadcrumbs)
            .id(remoteName)
            .onAppear {
                pendingRemotePath = nil
                pendingAutoOpenFile = nil
            }
        } else {
            iOSListContent
        }
    }

    @ViewBuilder
    private var iOSListContent: some View {
            TabView(selection: $selectedTab) {
                // Home Tab (only shown if there's content)
                if hasHomeContent {
                    iOSHomeTabContent
                        .safeAreaInset(edge: .top, spacing: 0) {
                            nav
                        }
                        .tag(0)
                        .tabItem {
                            Label("Home", systemImage: "house")
                        }
                }

                // Storage Tab — unified remotes + local folders
                iOSStorageTabContent
                    .safeAreaInset(edge: .top, spacing: 0) {
                        nav
                    }
                    .tag(1)
                    .tabItem {
                        Label("Storage", systemImage: "externaldrive")
                    }

                // Settings and Help are no longer tabs — they open from the
                // top-right header buttons as sheets (see .sheet modifiers below).
            }
            .onAppear {
                // Default to Home tab if content exists, else Remotes
                if hasHomeContent && selectedTab == 0 {
                    selectedTab = 0
                } else if selectedTab == 0 && !hasHomeContent {
                    selectedTab = 1
                }
            }
    }

    @ViewBuilder
    private var iOSHomeTabContent: some View {
        List {
            // Backup health banner — same content surface as macOS. As a List section
            // it gets the platform's default insets and divider treatment, but the
            // inner card still renders with its own material so it stands apart from
            // ordinary rows.
            // Bug C (final fix): render each backup-health banner as its OWN
            // List row via `BackupHealthBannerRows`, with the card's rounded
            // material/border supplied through `.listRowBackground`. That lets
            // the system position the banner's card with the exact same frame
            // it gives every other section card (Scheduled Syncs / Favorites /
            // Data Usage), so the banner's left/right edges line up with the
            // cards instead of relying on a hand-tuned `.listRowInsets` that
            // could never reliably match. No row-insets override here — the
            // rows inherit the inset-grouped default like every other card.
            Section {
                BackupHealthBannerRows { rec in
                    handleBackupHealthAction(rec)
                }
            }

            // Media libraries (Photos / Theater) — Home-tab launcher cards.
            Section {
                MediaLibraryHomeCardsView(openPhotos: { openPhotos() },
                                          openTheater: { openTheater() },
                                          openMusic: { openMusic() })
                    .listRowBackground(Color.clear)
                    .listRowInsets(EdgeInsets(top: 4, leading: 8, bottom: 4, trailing: 8))
            }

            // Quick link to Scheduled Syncs — top of Home, below the banners.
            Section {
                Button {
                    showingScheduledSyncs = true
                } label: {
                    HStack {
                        Image(systemName: "clock.arrow.circlepath")
                            .foregroundColor(.accentColor)
                        Text(verbatim: PlanText.paid(String(localized: "Scheduled Syncs")))
                            .foregroundColor(.primary)
                        Spacer()
                        Image(systemName: "chevron.right")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                    // The whole row is the target, not just the glyphs: with
                    // the plain style only opaque content hit-tests, so a tap
                    // on the blank middle of the (wide, on iPad) row did nothing.
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("home.scheduledSyncs")

                // …and the way back out of a mistake. Same section as
                // Scheduled Syncs on purpose: they are one question asked in
                // the two directions. Self-hides until the catalog holds a run.
                // No outer gutter — the List already insets the row.
                TimePortalEntryButton(showsOuterPadding: false)
                ICloudMergeEntryButton(showsOuterPadding: false)
            }

            // Favorite folders
            let homeHidden = hiddenRemotesForHome
            // Device-prefixed remotes belong to a specific device's local
            // bookmarks. Showing those favorites on OTHER devices would
            // open dead refs (the bookmark is stored in the originating
            // device's keychain). Filter them out so cross-device sync
            // doesn't bleed them into this device's home tab.
            let visibleFolders = FavoritesManager.shared.favoriteFolders
                .filter { !homeHides($0.remoteName, in: homeHidden) }
                .filter { !DeviceIdentifier.isDeviceSpecificRemote($0.remoteName)
                          || DeviceIdentifier.shared.belongsToThisDevice($0.remoteName) }
            if !visibleFolders.isEmpty {
                Section {
                    ForEach(visibleFolders) { favorite in
                        Button {
                            pendingRemotePath = URL.remotePath(favorite.path)
                            browsingRemoteFiles = favorite.remoteName
                        } label: {
                            HStack {
                                Image(systemName: "star.fill")
                                    .foregroundColor(.accentColor)
                                    .font(.body)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(favorite.name)
                                        .foregroundColor(.primary)
                                    // Use static stripAnyDevicePrefix so favorites
                                    // synced from another device still show a clean
                                    // human name instead of the raw __device_<uuid>__
                                    // prefixed remote name.
                                    Text(DeviceIdentifier.stripAnyDevicePrefix(from: favorite.remoteName) + ":" + favorite.path)
                                        .font(.caption)
                                        .foregroundColor(.secondary)
                                        .lineLimit(1)
                                }
                                Spacer()
                                Image(systemName: "chevron.right")
                                    .font(.caption)
                                    .foregroundColor(.secondary)
                            }
                        }
                        .buttonStyle(.plain)
                        .contextMenu {
                            Button(role: .destructive) {
                                FavoritesManager.shared.removeFavorite(remoteName: favorite.remoteName, path: favorite.path)
                            } label: {
                                Label("Remove from Favorites", systemImage: "star.slash")
                            }
                        }
                    }
                } header: {
                    Text("Favorite Folders")
                        .frame(maxWidth: .infinity, alignment: .center)
                }
            }

            // Favorite media
            // Same device-specific filter as Favorite Folders above —
            // a media favorite from another device's local bookmark is
            // unreachable here.
            let visibleMedia = FavoritesManager.shared.favoriteMedia
                .filter { !homeHides($0.remoteName, in: homeHidden) }
                .filter { !DeviceIdentifier.isDeviceSpecificRemote($0.remoteName)
                          || DeviceIdentifier.shared.belongsToThisDevice($0.remoteName) }
            if !visibleMedia.isEmpty {
                Section("Favorite Media") {
                    ForEach(visibleMedia) { favorite in
                        Button {
                            let parentPath = (favorite.path as NSString).deletingLastPathComponent
                            pendingRemotePath = URL.remotePath(parentPath)
                            browsingRemoteFiles = favorite.remoteName
                        } label: {
                            HStack {
                                Image(systemName: "star.fill")
                                    .foregroundColor(.purple)
                                    .font(.body)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(favorite.name)
                                        .foregroundColor(.primary)
                                    Text(DeviceIdentifier.stripAnyDevicePrefix(from: favorite.remoteName))
                                        .font(.caption)
                                        .foregroundColor(.secondary)
                                }
                                Spacer()
                                Image(systemName: "chevron.right")
                                    .font(.caption)
                                    .foregroundColor(.secondary)
                            }
                        }
                        .buttonStyle(.plain)
                        .contextMenu {
                            Button(role: .destructive) {
                                FavoritesManager.shared.removeFavorite(remoteName: favorite.remoteName, path: favorite.path)
                            } label: {
                                Label("Remove from Favorites", systemImage: "star.slash")
                            }
                        }
                    }
                }
            }

            // Favorites empty-state — shown when nothing has been favorited yet.
            if visibleFolders.isEmpty && visibleMedia.isEmpty {
                Section {
                    HStack(spacing: 12) {
                        Image(systemName: "star")
                            .font(.title2)
                            .foregroundColor(.secondary)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("No favorites yet")
                                .foregroundColor(.primary)
                            Text("Long-press a folder or media file and choose Favorite to pin it here.")
                                .font(.caption)
                                .foregroundColor(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        Spacer()
                    }
                    .padding(.vertical, 4)
                } header: {
                    Text("Favorites")
                        .frame(maxWidth: .infinity, alignment: .center)
                }
            }

            // Recently played
            if !recentlyPlayedItems.isEmpty {
                Section {
                    ForEach(recentlyPlayedItems) { item in
                        Button {
                            pendingRemotePath = URL.remotePath(item.parentPath)
                            pendingAutoOpenFile = item.displayName
                            browsingRemoteFiles = item.remote
                        } label: {
                            HStack {
                                Image(systemName: "play.circle.fill")
                                    .foregroundColor(.orange)
                                    .font(.title3)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(item.displayName)
                                        .foregroundColor(.primary)
                                        .lineLimit(1)
                                    Text("\(DeviceIdentifier.stripAnyDevicePrefix(from: item.remote))\(item.position > 5 ? " — \(formatPlaybackPosition(item.position))" : "")")
                                        .font(.caption)
                                        .foregroundColor(.secondary)
                                }
                                Spacer()
                                Image(systemName: "chevron.right")
                                    .font(.caption)
                                    .foregroundColor(.secondary)
                            }
                        }
                        .buttonStyle(.plain)
                        .contextMenu {
                            Button(role: .destructive) {
                                PlaybackPositionStore.remove(remote: item.remote, path: item.path)
                            } label: {
                                Label("Remove from Recently Played", systemImage: "xmark.circle")
                            }
                        }
                    }
                } header: {
                    Text("Recently Played")
                        .frame(maxWidth: .infinity, alignment: .center)
                }
            } else {
                // Recently-played empty-state.
                Section {
                    HStack(spacing: 12) {
                        Image(systemName: "play.circle")
                            .font(.title2)
                            .foregroundColor(.secondary)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Nothing played yet")
                                .foregroundColor(.primary)
                            Text("Media you watch or listen to will appear here so you can pick up where you left off.")
                                .font(.caption)
                                .foregroundColor(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        Spacer()
                    }
                    .padding(.vertical, 4)
                } header: {
                    Text("Recently Played")
                        .frame(maxWidth: .infinity, alignment: .center)
                }
            }

            if SharedData.showDataUsageChart {
                // Data usage chart
                Section {
                    if bandwidthStore.isBandwidthCapReached {
                        HStack(spacing: 10) {
                            Image(systemName: "exclamationmark.octagon.fill")
                                .foregroundColor(.red)
                            VStack(alignment: .leading, spacing: 2) {
                                Text("Bandwidth Cap Reached")
                                    .fontWeight(.semibold)
                                    .foregroundColor(.red)
                                Text("Automatic scheduled syncs are paused until the cap resets.")
                                    .font(.caption)
                                    .foregroundColor(.secondary)
                            }
                        }
                    }

                    DataUsageChartView(
                        dailySeries: bandwidthStore.last30DaysSeries,
                        hourlySeries: bandwidthStore.todayHourlySeries,
                        todayBytes: bandwidthStore.todayBytesTotal,
                        last30DaysBytes: bandwidthStore.last30DaysTotal
                    )
                } header: {
                    Text("Data Usage")
                        .frame(maxWidth: .infinity, alignment: .center)
                }
            }
        }
    }

    @ViewBuilder
    private var iOSRemotesTabContent: some View {
        List {
            // Status bars as first section (scrolls with content)
            iOSStatusSection

            // Remotes content
            Section {
                remotesView
            }
        }
        .refreshable {
            withAnimation(.easeInOut(duration: 0.6)) {
                logoRotation += 360
            }
            await rcloneManager.restartServer()
        }
    }

    @ViewBuilder
    private var iOSLocalTabContent: some View {
        List {
            // Status bars as first section (scrolls with content)
            iOSStatusSection

            // Local content
            iOSLocalSectionContent
        }
        .refreshable {
            withAnimation(.easeInOut(duration: 0.6)) {
                logoRotation += 360
            }
            await rcloneManager.restartServer()
        }
    }

    /// Unified Storage tab (iOS): App Documents, local folders, and remotes in
    /// one interleaved, sorted list.
    @ViewBuilder
    private var iOSStorageTabContent: some View {
        List {
            iOSStatusSection

            // No section header / inline sort control: the sort order now lives
            // in Settings ▸ System ▸ Storage ("Sort Storage By"), next to the
            // usage-bar settings, instead of an always-shown quick toggle. The
            // list mirrors the chosen mode into `storageSortMode` and re-sorts
            // live via the `.storageSortModeChanged` observer below.
            FreePlanRow()

            Section {
                ForEach(sortedStorageItems()) { item in
                    switch item {
                    case .appDocuments:
                        storageAppDocumentsRow()
                    case .localFolder(let bookmark):
                        storageLocalFolderRow(bookmark)
                    case .remote(let remote):
                        storageRemoteRow(remote)
                    }
                }
            }
        }
        // Missing remotes, above the list: an empty banner takes no row.
        .safeAreaInset(edge: .top, spacing: 0) { RecoverRemotesBanner() }
        .safeAreaInset(edge: .top, spacing: 0) { TrialEndingBanner() }
        .refreshable {
            withAnimation(.easeInOut(duration: 0.6)) {
                logoRotation += 360
            }
            await rcloneManager.restartServer()
        }
    }

    @ViewBuilder
    private var iOSSettingsTabContent: some View {
        AdvancedSettingsView_iOS(
            isAdvancedSectionExpanded: $isAdvancedSectionExpanded,
            webUsername: $webUsername,
            webPassword: $webPassword,
            showAsTab: true,
            updateWebCredentials: updateWebCredentials,
            openWebGUI: openWebGUI,
            clearWebViewCache: clearWebViewCache,
            showScheduledSyncs: { showingScheduledSyncs = true }
        )
    }

    @ViewBuilder
    private var iOSHelpTabContent: some View {
        HelpView(navigationPath: $helpNavigationPath, showDoneButton: false)
    }

    @ViewBuilder
    private var iOSStatusSection: some View {
        Section {
            if !clipboardManager.isEmpty {
                HStack {
                    Image(systemName: clipboardManager.operation == .cut ? "scissors" : "doc.on.doc")
                        .foregroundColor(.blue)
                    Text(clipboardManager.displayText)
                        .font(.caption)
                    Spacer()
                    Button("Clear") {
                        clipboardManager.clear()
                    }
                    .font(.caption)
                    .foregroundColor(.red)
                }
            }

            FileCopyStatusView(contextId: "main")
        }
        .listRowBackground(Color.clear)
        .listRowInsets(EdgeInsets())
    }

    @ViewBuilder
    private var iOSScheduledSyncsButton: some View {
        Section {
            Button(action: {
                showingScheduledSyncs = true
            }) {
                HStack {
                    Image(systemName: "clock.arrow.circlepath")
                        .foregroundColor(.blue)
                        .font(.title2)
                    Text(verbatim: PlanText.paid(String(localized: "Scheduled Syncs")))
                    Spacer()
                    Image(systemName: "chevron.right")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
    }

    @ViewBuilder
    private var iOSLocalSectionContent: some View {
        Section {
            // App Documents button
            Button {
                browsingAppDocuments = true
            } label: {
                HStack {
                    Image(systemName: "folder.fill")
                        .foregroundColor(.accentColor)
                    Text("App Documents")
                    Spacer()
                    Image(systemName: "chevron.right")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            // Bookmarked folders
            let hiddenBookmarkIDs = SharedData.hiddenBookmarkIDs
            let visibleBookmarks = developerModeActive ? bookmarkManager.bookmarks : bookmarkManager.bookmarks.filter { !hiddenBookmarkIDs.contains($0.id.uuidString) }
            ForEach(visibleBookmarks) { bookmark in
                let isHiddenBookmark = hiddenBookmarkIDs.contains(bookmark.id.uuidString)
                Button {
                    browsingBookmarkedFolder = bookmark
                } label: {
                    HStack {
                        Image(systemName: "folder.fill")
                            .foregroundColor(.accentColor)

                        VStack(alignment: .leading, spacing: 2) {
                            Text(bookmark.name)
                                .foregroundColor(.primary)
                            if let url = bookmarkManager.displayURL(for: bookmark) {
                                let displayPath = url.lastPathComponent == "com~apple~CloudDocs" ? "iCloud Drive" : url.lastPathComponent
                                Text(displayPath)
                                    .font(.caption)
                                    .foregroundColor(.secondary)
                            } else if !bookmarkManager.resolutionFailed(for: bookmark) {
                                Text("Local Folder")
                                    .font(.caption)
                                    .foregroundColor(.secondary)
                            } else {
                                Text("Access denied")
                                    .font(.caption)
                                    .foregroundColor(.red)
                            }
                        }
                        Spacer()
                        if bookmark.isStale {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .foregroundColor(.orange)
                                .font(.caption)
                        }
                        Image(systemName: "chevron.right")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .opacity(isHiddenBookmark && developerModeActive ? 0.5 : 1.0)
                .contextMenu {
                    Button {
                        bookmarkToRename = bookmark
                        newBookmarkName = bookmark.name
                        showingRenameAlert = true
                    } label: {
                        Label("Rename", systemImage: "pencil")
                    }

                    Button(role: .destructive) {
                        bookmarkToDelete = bookmark
                        showingBookmarkDeleteConfirmation = true
                    } label: {
                        Label("Remove", systemImage: "trash")
                    }

                    // Developer mode: Hide/Show bookmark
                    if developerModeActive {
                        Divider()
                        Button {
                            SharedData.toggleBookmarkHidden(bookmark.id.uuidString)
                            bookmarkManager.objectWillChange.send()
                        } label: {
                            Label(isHiddenBookmark ? "Show Folder" : "Hide Folder",
                                  systemImage: isHiddenBookmark ? "eye" : "eye.slash")
                        }
                    }
                }
            }

        }
    }

    @ViewBuilder
    private var iOSScheduledSyncsSection: some View {
        Section {
            Button(action: {
                showingScheduledSyncs = true
            }) {
                HStack {
                    Image(systemName: "clock.arrow.circlepath")
                        .foregroundColor(.blue)
                        .font(.title2)
                    Text(verbatim: PlanText.paid(String(localized: "Scheduled Syncs")))
                    Spacer()
                    Image(systemName: "chevron.right")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
    }
#endif

    // MARK: - Home Tab (Shared)

    /// Hidden-remote check for Home surfaces that also matches across
    /// per-device alias prefixes. Recently-played and favorites sync via
    /// iCloud, so an entry recorded on ANOTHER device carries that device's
    /// `__device_<uuid>__` prefix — exact-name matching let hidden storage
    /// leak onto Home. Hidden content never shows on Home, even in dev mode.
    private func homeHides(_ remoteName: String, in hidden: Set<String>) -> Bool {
        AppShellLogic.homeHides(remoteName, in: hidden)
    }

    /// Remotes that should always be hidden from the Home tab (TV-hidden + developer-hidden)
    private var hiddenRemotesForHome: Set<String> {
        var hidden = FavoritesManager.shared.tvHiddenRemotes
        hidden.formUnion(SharedData.hiddenRemoteNames)
        return hidden
    }

    /// Remotes hidden from recently played (also excludes local)
    private var hiddenRemotesForRecentlyPlayed: Set<String> {
        var hidden = hiddenRemotesForHome
        hidden.insert("local") // Local files use the Local tab
        return hidden
    }

    /// Whether there is content to show in the Home tab
    private var hasHomeContent: Bool {
        let _ = favoritesVersion
        let _ = recentlyPlayedVersion
        return true // Always show home tab — data usage chart is always present
    }

    /// Recently played items for Home tab display (excludes hidden remotes)
    private var recentlyPlayedItems: [RecentlyPlayedItem] {
        let _ = recentlyPlayedVersion
        // Filter out items from device-specific remotes that don't
        // belong to THIS device. Mirrors the favorites filter — a
        // recently-played entry from another device's local bookmark is
        // unreachable here and would dead-link.
        let hidden = hiddenRemotesForRecentlyPlayed
        return PlaybackPositionStore
            .recentlyPlayed(hiddenRemotes: hidden)
            .filter { !homeHides($0.remote, in: hidden) }
            .filter { !DeviceIdentifier.isDeviceSpecificRemote($0.remote)
                      || DeviceIdentifier.shared.belongsToThisDevice($0.remote) }
    }

    private func formatPlaybackPosition(_ seconds: Double) -> String {
        AppShellLogic.formatPlaybackPosition(seconds)
    }

    // MARK: - macOS Main Content (extracted to help compiler)

#if os(macOS)
    @ViewBuilder
    private var macOSMainContent: some View {
        if !clipboardManager.isEmpty && browsingRemoteFiles == nil {
            HStack {
                Image(systemName: clipboardManager.operation == .cut ? "scissors" : "doc.on.doc")
                    .foregroundColor(.blue)
                Text(clipboardManager.displayText)
                    .font(.caption)
                Spacer()
                Button("Clear") {
                    clipboardManager.clear()
                }
                .font(.caption)
                .foregroundColor(.red)
            }
            .padding(.horizontal)
            .padding(.vertical, 4)
            .background(Color.gray.opacity(0.1))
        }

        // Show file copy/sync status (main view context)
        if browsingRemoteFiles == nil {
            FileCopyStatusView(contextId: "main")
        }

        if let remoteName = browsingRemoteFiles {
            // Use pendingRemotePath for initial navigation (e.g., from FPE action)
            RemoteFilesView(
                remote: remoteName,
                isPresented: Binding<Bool>(
                    get: { browsingRemoteFiles != nil },
                    set: { _ in
                        browsingRemoteFiles = nil
                        pendingRemotePath = nil
                        pendingAutoOpenFile = nil
                    }
                ),
                initialPath: pendingRemotePath,
                autoOpenFile: pendingAutoOpenFile
            )
        } else {
            macOSScrollContent
        }
    }

    @ViewBuilder
    private var macOSScrollContent: some View {
        VStack(spacing: 0) {
            // Custom segmented tab picker (no background separation)
            if hasHomeContent {
                Picker("", selection: $selectedTab) {
                    Text("Home").tag(0)
                    Text("Storage").tag(1)
                    // Settings/Help are header buttons now, not tabs.
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .padding(.horizontal, 8)
                .padding(.top, 8)
                .padding(.bottom, 8)
            }

            // Tab content - wrapped to prevent layout shifts
            Group {
                switch selectedTab {
                case 0:
                    if hasHomeContent {
                        macOSHomeTabContent
                    } else {
                        macOSStorageTabContent
                    }
                default:
                    macOSStorageTabContent
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .animation(nil, value: selectedTab)

            // Files still uploading from the volume. Takes no space when everything is up.
            UploadQueueRow()

            // Bottom bar: Quit App. The storage sort control moved to
            // Settings ▸ System ▸ Storage ("Sort Storage By") — no more
            // always-shown quick toggle here.
            HStack {
                Button(action: {
                    NSApplication.shared.terminate(nil)
                }) {
                    Text("Quit App")
                        .font(.caption)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 8)
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .glassEffect(.regular, in: .capsule)
                Spacer()
                HeaderPlansButton()
            }
            .padding(.horizontal, 8)
            .padding(.bottom, 8)
        }
        .onAppear {
            // Default to Home tab if content exists, else Remotes
            if hasHomeContent && selectedTab == 0 {
                selectedTab = 0
            } else if selectedTab == 0 && !hasHomeContent {
                selectedTab = 1
            }
        }
    }

    @ViewBuilder
    private var macOSHomeTabContent: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                // Backup health banner — surfaces missing iCloud / Photos / Home backup
                // coverage, missing encryption, 3-2-1 violations, and stale syncs.
                // Self-hides when there are no actionable recommendations.
                BackupHealthBannerSection { rec in
                    handleBackupHealthAction(rec)
                }

                // Media libraries (Photos / Theater) — Home-tab launcher cards.
                MediaLibraryHomeCardsView(openPhotos: { openPhotos() },
                                          openTheater: { openTheater() },
                                          openMusic: { openMusic() })

                // Status + active syncs (consolidated here from Remotes/Local)
                macOSStatusSection
                macOSScheduledSyncsButton
                // The way IN to the unified Time Portal. Directly beneath
                // Scheduled Syncs because "what is being backed up" and "get
                // something back" are the same question asked in the two
                // directions, and a recovery screen reachable only by ⇧⌘R is a
                // recovery screen that does not exist on the day it is needed.
                // Self-hides until the catalog holds a run — see
                // `TimePortalEntryButton`.
                TimePortalEntryButton()
                // One-time cleanup, self-hiding: only drawn while a
                // destination still carries the old two-sync iCloud split.
                ICloudMergeEntryButton()
                macOSActiveSyncsSection

                // Favorite folders
                let macVisibleFolders = FavoritesManager.shared.favoriteFolders.filter { !homeHides($0.remoteName, in: hiddenRemotesForHome) }
                if !macVisibleFolders.isEmpty {
                    Text("Favorite Folders")
                        .font(.headline)
                        .padding(.horizontal, 8)

                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(macVisibleFolders) { favorite in
                            HStack(spacing: 8) {
                                Image(systemName: "star.fill")
                                    .foregroundColor(.accentColor)
                                    .font(.body)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(favorite.name)
                                        .foregroundColor(.primary)
                                    // Use static stripAnyDevicePrefix so favorites
                                    // synced from another device still show a clean
                                    // human name instead of the raw __device_<uuid>__
                                    // prefixed remote name.
                                    Text(DeviceIdentifier.stripAnyDevicePrefix(from: favorite.remoteName) + ":" + favorite.path)
                                        .font(.caption)
                                        .foregroundColor(.secondary)
                                        .lineLimit(1)
                                }
                                Spacer()
                                Image(systemName: "chevron.right")
                                    .font(.caption)
                                    .foregroundColor(.secondary)
                            }
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .contentShape(Rectangle())
                            .onTapGesture {
                                let remoteFilesView = RemoteFilesView(
                                    remote: favorite.remoteName,
                                    isPresented: .constant(true),
                                    initialPath: URL.remotePath(favorite.path)
                                )
                                .environmentObject(rcloneManager)
                                .environmentObject(navigationManager)
                                .frame(minWidth: 600, minHeight: 400)

                                let hostingController = NSHostingController(rootView: remoteFilesView)
                                let window = NSWindow(contentViewController: hostingController)
                                let displayName = DeviceIdentifier.stripAnyDevicePrefix(from: favorite.remoteName)
                                window.title = "Remote Files - \(displayName) - \(favorite.name)"
                                window.setContentSize(NSSize(width: 800, height: 600))
                                window.styleMask = [.titled, .closable, .resizable, .miniaturizable]
                                window.center()
                                window.makeKeyAndOrderFront(nil)
                                window.isReleasedWhenClosed = false
                                activateApp()
                            }
                            .contextMenu {
                                Button(role: .destructive) {
                                    FavoritesManager.shared.removeFavorite(remoteName: favorite.remoteName, path: favorite.path)
                                } label: {
                                    Label("Remove from Favorites", systemImage: "star.slash")
                                }
                            }
                        }
                    }

                    Divider().padding(.vertical, 4)
                }

                // Recently played
                if !recentlyPlayedItems.isEmpty {
                    Text("Recently Played")
                        .font(.headline)
                        .padding(.horizontal, 8)

                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(recentlyPlayedItems) { item in
                            HStack(spacing: 8) {
                                Image(systemName: "play.circle.fill")
                                    .foregroundColor(.orange)
                                    .font(.body)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(item.displayName)
                                        .foregroundColor(.primary)
                                        .lineLimit(1)
                                    Text("\(DeviceIdentifier.stripAnyDevicePrefix(from: item.remote))\(item.position > 5 ? " — \(formatPlaybackPosition(item.position))" : "")")
                                        .font(.caption)
                                        .foregroundColor(.secondary)
                                }
                                Spacer()
                            }
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .contentShape(Rectangle())
                            .onTapGesture {
                                // Open remote files at the parent path and auto-open to the file
                                let remoteFilesView = RemoteFilesView(
                                    remote: item.remote,
                                    isPresented: .constant(true),
                                    initialPath: URL.remotePath(item.parentPath),
                                    autoOpenFile: item.displayName
                                )
                                .environmentObject(rcloneManager)
                                .environmentObject(navigationManager)
                                .frame(minWidth: 600, minHeight: 400)

                                let hostingController = NSHostingController(rootView: remoteFilesView)
                                let window = NSWindow(contentViewController: hostingController)
                                let displayName = DeviceIdentifier.shared.removePrefix(from: item.remote) ?? item.remote
                                window.title = "Remote Files - \(displayName)"
                                window.setContentSize(NSSize(width: 800, height: 600))
                                window.styleMask = [.titled, .closable, .resizable, .miniaturizable]
                                window.center()
                                window.makeKeyAndOrderFront(nil)
                                window.isReleasedWhenClosed = false
                                activateApp()
                            }
                            .contextMenu {
                                Button(role: .destructive) {
                                    PlaybackPositionStore.remove(remote: item.remote, path: item.path)
                                } label: {
                                    Label("Remove from Recently Played", systemImage: "xmark.circle")
                                }
                            }
                        }
                    }
                }

                if SharedData.showDataUsageChart {
                    // Data usage
                    Divider().padding(.vertical, 4)

                    Text("Data Usage")
                        .font(.headline)
                        .padding(.horizontal, 8)

                    dataUsageContent
                        .padding(.horizontal, 8)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.vertical, 8)
            .padding(.horizontal, 6)
        }
    }

    @ViewBuilder
    private var dataUsageContent: some View {
        if bandwidthStore.isBandwidthCapReached {
            HStack(spacing: 10) {
                Image(systemName: "exclamationmark.octagon.fill")
                    .foregroundColor(.red)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Bandwidth Cap Reached")
                        .fontWeight(.semibold)
                        .foregroundColor(.red)
                    Text("Automatic scheduled syncs are paused until the cap resets.")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
            }
        }

        DataUsageChartView(
            dailySeries: bandwidthStore.last30DaysSeries,
            hourlySeries: bandwidthStore.todayHourlySeries,
            todayBytes: bandwidthStore.todayBytesTotal,
            last30DaysBytes: bandwidthStore.last30DaysTotal
        )
    }

    @ViewBuilder
    private var macOSRemotesTabContent: some View {
        ScrollView {
            VStack(spacing: 0) {
                // Status + syncs only here if Home tab is not present
                if !hasHomeContent {
                    macOSStatusSection
                    macOSScheduledSyncsButton
                    macOSActiveSyncsSection
                }

                // Remotes list
                remotesView
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.vertical, 8)
            .padding(.horizontal, 6)
        }
    }

    @ViewBuilder
    private var macOSLocalTabContent: some View {
        ScrollView {
            VStack(spacing: 0) {
                // Status + syncs only here if Home tab is not present
                if !hasHomeContent {
                    macOSStatusSection
                    macOSScheduledSyncsButton
                    macOSActiveSyncsSection
                }

                // Local content
                HStack {
                    Image(systemName: "folder.fill")
                        .foregroundColor(.accentColor)
                    Text("App Documents")
                    Spacer()
                    Image(systemName: "chevron.right")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .contentShape(Rectangle())
                .onTapGesture {
                    openWindow(id: "local-files-window", value: "App Documents")
                    activateApp()
                }

                // Bookmarked folders
                let hiddenMacBookmarkIDs = SharedData.hiddenBookmarkIDs
                let visibleMacBookmarks = developerModeActive ? bookmarkManager.bookmarks : bookmarkManager.bookmarks.filter { !hiddenMacBookmarkIDs.contains($0.id.uuidString) }
                ForEach(visibleMacBookmarks) { bookmark in
                    let isHiddenMacBookmark = hiddenMacBookmarkIDs.contains(bookmark.id.uuidString)
                    HStack {
                        Image(systemName: "folder.fill")
                            .foregroundColor(.accentColor)
                        Text(bookmark.name)
                        Spacer()
                        Image(systemName: "chevron.right")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .contentShape(Rectangle())
                    .opacity(isHiddenMacBookmark && developerModeActive ? 0.5 : 1.0)
                    .onTapGesture {
                        if bookmark.resolveURL() != nil {
                            openWindow(id: "local-files-window", value: bookmark.name)
                            activateApp()
                        }
                    }
                    .contextMenu {
                        Button {
                            bookmarkToRename = bookmark
                            newBookmarkName = bookmark.name
                            showingRenameAlert = true
                        } label: {
                            Label("Rename", systemImage: "pencil")
                        }

                        Button(role: .destructive) {
                            bookmarkToDelete = bookmark
                            showingBookmarkDeleteConfirmation = true
                        } label: {
                            Label("Remove", systemImage: "trash")
                        }

                        if developerModeActive {
                            Divider()
                            Button {
                                SharedData.toggleBookmarkHidden(bookmark.id.uuidString)
                                bookmarkManager.objectWillChange.send()
                            } label: {
                                Label(isHiddenMacBookmark ? "Show Folder" : "Hide Folder",
                                      systemImage: isHiddenMacBookmark ? "eye" : "eye.slash")
                            }
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.vertical, 8)
            .padding(.horizontal, 6)
        }
    }

    /// Unified Storage tab (macOS): App Documents, local folders, and remotes
    /// in one interleaved, sorted list.
    @ViewBuilder
    private var macOSStorageTabContent: some View {
        ScrollView {
            VStack(spacing: 0) {
                if !hasHomeContent {
                    macOSStatusSection
                    macOSScheduledSyncsButton
                    macOSActiveSyncsSection
                }

                // No header at all on macOS — the sort toggle lives in the
                // bottom bar next to Quit App.

                RecoverRemotesBanner()
                TrialEndingBanner()

                FreePlanRow()
                    .padding(.horizontal, 8)
                    .padding(.bottom, 6)

                ForEach(sortedStorageItems()) { item in
                    switch item {
                    case .appDocuments:
                        storageAppDocumentsRow()
                    case .localFolder(let bookmark):
                        storageLocalFolderRow(bookmark)
                    case .remote(let remote):
                        storageRemoteRow(remote)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.vertical, 8)
            .padding(.horizontal, 6)
        }
    }

    @ViewBuilder
    private var macOSSettingsTabContent: some View {
        ScrollView {
            VStack(spacing: 0) {
                AdvancedSettingsView_macOS(
                    isAdvancedSectionExpanded: $isAdvancedSectionExpanded,
                    webUsername: $webUsername,
                    webPassword: $webPassword,
                    startAtLogin: $startAtLogin,
                    isRestartingFileProvider: $isRestartingFileProvider,
                    showAsTab: true,
                    updateWebCredentials: updateWebCredentials,
                    openWebGUI: openWebGUI,
                    openSSLCertificateWindow: openSSLCertificateWindow,
                    grantHomeFolderAccess: grantHomeFolderAccess,
                    setStartAtLogin: setStartAtLogin,
                    showFileProviderRestartAlert: showFileProviderRestartAlert
                )
                .environmentObject(bookmarkManager)
                .padding(.horizontal, 8)

                Spacer()

                // Plans and subscription management
                if SubscriptionManager.shared.status != .loading {
                    Button(action: {
                        openPaywallWindow()
                    }) {
                        HStack {
                            // Match the rest of the macOS settings tab —
                            // DisclosureGroup labels use the default
                            // foreground tint for their icon (no
                            // .accentColor override). Subscription was
                            // standing out as the only blue glyph.
                            Image(systemName: "creditcard")
                                .frame(width: 28)
                            Text(SubscriptionManager.shared.status.isUnlocked
                                 ? LocalizedStringKey("Subscription Details") : LocalizedStringKey("Paid Plans"))
                            Spacer()
                        }
                        .contentShape(Rectangle())
                        .padding(.horizontal, 8)
                        .padding(.vertical, 10)
                    }
                    .buttonStyle(.plain)

                    Divider().padding(.leading, 44)
                }

                SuitePlansMenuRow {
                    openWindow(id: PaywallView.suiteWindowID)
                    activateApp()
                }

                // (Quit App moved to the bottom of the main content area so it's
                // reachable from any tab — see macOSScrollContent.)
                HStack {
                    Spacer()
                }
                .padding(.horizontal, 8)
                .padding(.bottom, 8)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.vertical, 8)
            .padding(.horizontal, 6)
        }
    }

    @ViewBuilder
    private var macOSHelpTabContent: some View {
        ScrollView {
            VStack(spacing: 0) {
                // Welcome Guide
                Button(action: { openWelcomeWindow() }) {
                    HStack {
                        Image(systemName: "star.circle")
                            .foregroundColor(.accentColor)
                            .font(.title2)
                            .frame(width: 28)
                        Text("Welcome Guide")
                        Spacer()
                    }
                    .contentShape(Rectangle())
                    .padding(.horizontal, 8)
                    .padding(.vertical, 10)
                }
                .buttonStyle(.plain)

                Divider().padding(.leading, 44)

                // Backup Setup wizard — sits next to Welcome Guide because
                // both are guided experiences rather than reference docs.
                Button(action: {
                    NotificationCenter.default.post(name: .launchBackupSetupWizard, object: nil)
                }) {
                    HStack {
                        Image(systemName: "shield.checkered")
                            .foregroundColor(.accentColor)
                            .font(.title2)
                            .frame(width: 28)
                        Text("Set up Backups")
                        Spacer()
                    }
                    .contentShape(Rectangle())
                    .padding(.horizontal, 8)
                    .padding(.vertical, 10)
                }
                .buttonStyle(.plain)

                Divider().padding(.leading, 44)

                // Recovery guide — the disaster-recovery / 3-2-1 / Time Portal
                // walkthrough. Lives in Help next to Welcome + Set up Backups
                // since it's reference material on how to restore. macOS uses
                // its dedicated window scene; same one the wizard's Done step
                // opens.
                Button(action: {
                    openWindow(id: "recovery-guide-window")
                    activateApp()
                }) {
                    HStack {
                        Image(systemName: "lifepreserver.fill")
                            .foregroundColor(.accentColor)
                            .font(.title2)
                            .frame(width: 28)
                        Text("Recovery Guide")
                        Spacer()
                    }
                    .contentShape(Rectangle())
                    .padding(.horizontal, 8)
                    .padding(.vertical, 10)
                }
                .buttonStyle(.plain)

                Divider().padding(.leading, 44)

                // All help topics
                ForEach(HelpView.HelpTopic.allCases, id: \.self) { topic in
                    Button(action: { openHelpWindow(topic: topic) }) {
                        HStack {
                            Image(systemName: topic.icon)
                                .foregroundColor(.accentColor)
                                .font(.title2)
                                .frame(width: 28)
                            Text(topic.rawValue)
                            Spacer()
                        }
                        .contentShape(Rectangle())
                        .padding(.horizontal, 8)
                        .padding(.vertical, 10)
                    }
                    .buttonStyle(.plain)

                    if topic != HelpView.HelpTopic.allCases.last {
                        Divider().padding(.leading, 44)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.vertical, 4)
            .padding(.horizontal, 6)
        }
    }

    @ViewBuilder
    private var macOSStatusSection: some View {
        if !clipboardManager.isEmpty {
            HStack {
                Image(systemName: clipboardManager.operation == .cut ? "scissors" : "doc.on.doc")
                    .foregroundColor(.blue)
                Text(clipboardManager.displayText)
                    .font(.caption)
                Spacer()
                Button("Clear") {
                    clipboardManager.clear()
                }
                .font(.caption)
                .foregroundColor(.red)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
        }

        FileCopyStatusView(contextId: "main")
            .padding(.horizontal, 8)
    }

    @ViewBuilder
    private var macOSScheduledSyncsButton: some View {
        HStack(spacing: 8) {
            // Clock icon (decorative, not clickable)
            Image(systemName: "clock.arrow.circlepath")
                .foregroundColor(.accentColor)
                .font(.title2)

            // Run/Stop toggle button.
            //
            // ONE button whose label changes, not two swapped by an if/else.
            // Written as a branch, starting a sync destroyed the "Run All"
            // button and built a separate "Stop All" one, and SwiftUI animated
            // that identity change through the Liquid Glass capsule. On macOS
            // 27.0 (26A5425a) the content came out rotated 180° — the label and
            // icon upside down inside a correctly drawn capsule — and stayed
            // that way. Nothing here applies a transform; the flip is in the
            // beta's handling of the transition, so the fix is to not have a
            // transition: the capsule now persists and only its contents change.
            let isRunning = !syncManager.activeExecutions.isEmpty
            Button(action: {
                if isRunning { pauseAllSyncs() } else { runAllSyncs() }
            }) {
                HStack(spacing: 4) {
                    Image(systemName: isRunning ? "stop.fill" : "play.fill")
                    Text(isRunning ? "Stop All" : "Run All")
                }
                .font(.caption)
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .glassEffect(.regular, in: .capsule)

            // Scheduled Syncs link
            Button(action: {
                openWindow(id: "scheduled-syncs-window")
                activateApp()
            }) {
                HStack {
                    Text(verbatim: PlanText.paid(String(localized: "Scheduled Syncs")))
                    Spacer()
                    Image(systemName: "chevron.right")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
    }

    @ViewBuilder
    private var macOSActiveSyncsSection: some View {

                        // Show active syncs section first (wrapped in GeometryReader for height tracking)
                        // Always render this section but make it empty when no syncs, so GeometryReader can track height going to 0
                        VStack(spacing: 0) {
                            if !syncManager.activeExecutions.isEmpty {
                                Text("In Progress Syncs")
                                    .font(.title2)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .padding(.top, 4)
                                    .padding(.horizontal, 8)

                                ForEach(syncManager.activeExecutions) { execution in
                                    if let sync = syncManager.scheduledSyncs.first(where: { $0.id == execution.syncId }) {
                                        VStack(alignment: .leading, spacing: 6) {
                                    HStack {
                                        Text(sync.name)
                                            .font(.headline)

                                        Spacer()

                                        Button(action: {
                                            Task {
                                                do {
                                                    try await syncManager.cancelSync(sync)
                                                } catch {
                                                    print("❌ Failed to cancel sync: \(error)")
                                                }
                                            }
                                        }) {
                                            Image(systemName: "stop.circle.fill")
                                                .foregroundColor(.red)
                                                .font(.title2)
                                        }
                                        .buttonStyle(.plain)
                                        .help("Cancel sync")
                                    }

                                    // Progress bar
                                    if execution.totalBytes > 0 {
                                        ProgressView(value: min(max(execution.progress, 0), 1))
                                            .progressViewStyle(.linear)
                                    }

                                    // Progress details - First row
                                    HStack(spacing: 8) {
                                        // Transfer info
                                        if execution.totalBytes > 0 {
                                            Text("\(formatBytes(execution.bytesTransferred)) / \(formatBytes(execution.totalBytes))")
                                                .font(.caption2)
                                                .foregroundColor(.secondary)
                                        }

                                        // Speed
                                        if let speed = execution.speed, speed > 0 {
                                            Text("•")
                                                .font(.caption2)
                                                .foregroundColor(.secondary)

                                            Text("\(formatBytes(Int64(speed)))/s")
                                                .font(.caption2)
                                                .foregroundColor(.secondary)
                                        }

                                        // ETA
                                        if let eta = execution.eta, eta > 0 {
                                            Text("•")
                                                .font(.caption2)
                                                .foregroundColor(.secondary)

                                            Text("ETA: \(formatDuration(eta))")
                                                .font(.caption2)
                                                .foregroundColor(.secondary)
                                        }
                                    }

                                    // Additional stats - Second row
                                    if execution.filesTransferred > 0 || execution.checks ?? 0 > 0 || execution.deletes ?? 0 > 0 || execution.errors ?? 0 > 0 {
                                        HStack(spacing: 8) {
                                            // Files transferred
                                            if execution.filesTransferred > 0 {
                                                HStack(spacing: 2) {
                                                    Image(systemName: "doc")
                                                        .font(.caption2)
                                                    if execution.totalFiles > 0 {
                                                        Text("\(execution.filesTransferred)/\(execution.totalFiles)")
                                                    } else {
                                                        Text("\(execution.filesTransferred)")
                                                    }
                                                }
                                                .font(.caption2)
                                                .foregroundColor(.secondary)
                                            }

                                            // Checks
                                            if let checks = execution.checks, checks > 0 {
                                                if execution.filesTransferred > 0 {
                                                    Text("•")
                                                        .font(.caption2)
                                                        .foregroundColor(.secondary)
                                                }

                                                HStack(spacing: 2) {
                                                    Image(systemName: "checkmark")
                                                        .font(.caption2)
                                                    Text("\(checks)")
                                                }
                                                .font(.caption2)
                                                .foregroundColor(.secondary)
                                            }

                                            // Deletes
                                            if let deletes = execution.deletes, deletes > 0 {
                                                Text("•")
                                                    .font(.caption2)
                                                    .foregroundColor(.secondary)

                                                HStack(spacing: 2) {
                                                    Image(systemName: "trash")
                                                        .font(.caption2)
                                                    Text("\(deletes)")
                                                }
                                                .font(.caption2)
                                                .foregroundColor(.secondary)
                                            }

                                            // Errors
                                            if let errors = execution.errors, errors > 0 {
                                                Text("•")
                                                    .font(.caption2)
                                                    .foregroundColor(.secondary)

                                                HStack(spacing: 2) {
                                                    Image(systemName: "exclamationmark.triangle")
                                                        .font(.caption2)
                                                    Text("\(errors)")
                                                }
                                                .font(.caption2)
                                                .foregroundColor(.red)
                                            }
                                        }
                                    }
                                        }
                                        .padding(.vertical, 6)
                                        .padding(.horizontal, 8)
                                        // Whole-row click target — tapping anywhere outside
                                        // the cancel button opens the sync detail window
                                        // showing live progress + the activity log.
                                        // Same effect as the long-standing "Open Sync
                                        // Details" context menu item; just direct.
                                        .contentShape(Rectangle())
                                        #if os(macOS)
                                        .onTapGesture {
                                            openSyncDetailsWindow(executionId: execution.id)
                                        }
                                        #endif
                                        .contextMenu {
                                    Button {
                                        #if os(macOS)
                                        openSyncDetailsWindow(executionId: execution.id)
                                        #else
                                        // On iOS, just post the notification
                                        NotificationCenter.default.post(
                                            name: .openSyncDetails,
                                            object: nil,
                                            userInfo: ["executionId": execution.id.uuidString]
                                        )
                                        #endif
                                        } label: {
                                            Label("Open Sync Details", systemImage: "doc.text.magnifyingglass")
                                        }
                                    }
                                    }
                                }

                                Divider()
                                    .padding(.vertical, 8)
                                    .padding(.horizontal, 8)
                            }
                        }
                        .background(GeometryReader { geometry in
                            let height = geometry.size.height
                            let minY = geometry.frame(in: .named("scrollContent")).minY

                            Color.clear
                                .onChange(of: height) { oldHeight, newHeight in
                                    print("scroll-compensator 📏 Height changed: \(oldHeight) -> \(newHeight), minY=\(minY)")

                                    // Calculate delta from actual height change
                                    let delta = newHeight - oldHeight

                                    // Only compensate if:
                                    // 1. We have a valid old height
                                    // 2. Height actually changed
                                    // 3. The section is above the current viewport (minY < scroll offset)
                                    if oldHeight > 0 && delta != 0 {
                                        let currentScrollY = scrollCoordinator.currentOffset.y

                                        // Check if this section is above the visible viewport
                                        if minY < currentScrollY {
                                            print("scroll-compensator 🔧 Section is above viewport (minY=\(minY) < scrollY=\(currentScrollY)), compensating by delta=\(delta)")
                                            scrollCoordinator.adjustOffset(by: delta)
                                        } else {
                                            print("scroll-compensator ⏭️  Section is in/below viewport (minY=\(minY) >= scrollY=\(currentScrollY)), no compensation needed")
                                        }
                                    }
                                }
                        })
    }
#endif

    // MARK: - Main Content View with Modifiers
    // This wrapper applies all the sheet/alert modifiers to mainContentView
    // Split into multiple properties to help compiler with type-checking

    private var mainContentViewWithModifiers: some View {
        mainContentWithTaskAndNotifications
    }

    @ViewBuilder
    private var mainContentWithSheets: some View {
        // Type-erased here and in mainContentWithCoreNotifications to keep
        // each view type shallow. Swift builds a view's type on the main
        // thread by recursing once per level, and an iPhone's main thread has
        // 1 MB of stack: one deep chain crashed the app at launch. The
        // simulator and the Mac have 8 MB, so only a device shows it.
        AnyView(mainContentView)
#if os(macOS)
            .onAppear {
                checkStartAtLoginStatus()

                // TEMPORARY: Disabled - welcome window is opened from EnterSpaceApp.checkAndShowWelcomeWindow()
                // TODO: Remove this block entirely once welcome flow is finalized
                // if !UserDefaults.standard.bool(forKey: "HasSeenWelcomeGuide") {
                //     DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                //         openWelcomeWindow()
                //     }
                // }
            }
            .onChange(of: showingRenameAlert) { oldValue, newValue in
                if newValue {
                    showRenameWindow()
                }
            }
            .onChange(of: showingBookmarkDeleteConfirmation) { oldValue, newValue in
                if newValue {
                    showDeleteWindow()
                }
            }
#endif
            // Encrypted remote setup helper — guided "wrap existing remote in crypt" sheet.
            // Reached from the destinationNotEncrypted backup-health CTA.
            // Sheet uses onChange below instead of onDismiss to keep this body
            // type-checkable (adding onDismiss closures pushes the modifier
            // chain past Swift's complexity limit).
            .sheet(isPresented: $showingEncryptedRemoteSetup) {
                EncryptedRemoteSetupView()
                    .environmentObject(rcloneManager)
                    #if os(macOS)
                    .frame(minWidth: 480, minHeight: 600)
                    #endif
            }
            // Comprehensive backup setup wizard (Phase 2). On macOS this opens
            // a dedicated window (registered in EnterSpaceApp.scenes). On iOS
            // we use `.fullScreenCover` rather than `.sheet` — the wizard's
            // gradient + star-field backdrop is the experience, and a card
            // sheet on iPhone leaves a strip of the underlying view visible at
            // the top, breaking the immersion AND giving the wizard less width
            // than the user expects. Matches how WelcomeView is presented.
            #if os(iOS)
            // No onDismiss clearer here — CTA-initiated dismiss races against
            // the asyncAfter that sets pendingWizardResumeStep. Instead, we
            // clear pendingWizardResumeStep when the user explicitly closes
            // the wizard via X or Done (posts .backupWizardUserDidDismiss —
            // observed below). The model is owned by ContentView so its
            // state (destination, path prefix, completedSteps) survives the
            // dismiss/re-present cycle.
            .fullScreenCover(isPresented: $showingBackupWizard) {
                BackupSetupWizardView(
                    model: backupWizardModel,
                    initialStep: pendingWizardResumeStep ?? backupWizardModel.step
                )
                .requiresPlan(.automation)
                .environmentObject(rcloneManager)
            }
            #endif
            // Disaster recovery guide (Phase 6). Plain explainer sheet.
            .sheet(isPresented: $showingRecoveryGuide) {
                RecoveryGuideView()
                    #if os(macOS)
                    .frame(minWidth: 540, minHeight: 600)
                    #endif
            }
            // Wizard step → ContentView template starter bridges. Each step CTA
            // posts one of these and the matching starter runs here.
            //
            // iOS note: the wizard is a fullScreenCover over ContentView. Setting
            // a sheet/fileImporter binding while the cover is up makes iOS queue
            // the presentation — to the user the button appears to do nothing
            // until they manually dismiss the wizard. So on iOS we explicitly
            // dismiss the wizard first, then schedule the secondary presentation
            // on a short delay so SwiftUI has time to tear down the cover
            // before presenting the next thing.
            .onReceive(NotificationCenter.default.publisher(for: .backupWizardRequestICloudTemplate)) { _ in
                #if os(iOS)
                // Dismiss wizard, then on a delay set the resume target and
                // open the secondary flow. The delay must outlive the
                // fullScreenCover's onDismiss callback so its `= nil` reset
                // doesn't wipe our resume target.
                showingBackupWizard = false
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) {
                    pendingWizardResumeStep = .iCloud
                    startICloudDriveBackupTemplate()
                }
                #else
                startICloudDriveBackupTemplate()
                #endif
            }
            .onReceive(NotificationCenter.default.publisher(for: .backupWizardRequestPhotosTemplate)) { _ in
                #if os(iOS)
                showingBackupWizard = false
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) {
                    pendingWizardResumeStep = .photos
                    startPhotosBackupTemplate()
                }
                #else
                startPhotosBackupTemplate()
                #endif
            }
            .onReceive(NotificationCenter.default.publisher(for: .backupWizardRequestHomeTemplate)) { _ in
                #if os(macOS)
                // The home-backup template flow is owned by ScheduledSyncView;
                // open it and rely on the user using the menu item from there.
                // (The wizard's step is already informing them this is what to do.)
                openScheduledSyncs()
                #endif
                // iOS: home step is filtered out of the wizard anyway, so nothing
                // to do here. Kept as a hook in case we add an iOS home flow.
            }
            .onReceive(NotificationCenter.default.publisher(for: .backupWizardRequestNewRemote)) { _ in
                // 3-2-1 step's "Encrypted second remote" CTA — same crypt-setup
                // helper as the destinationNotEncrypted banner CTA.
                // macOS uses a dedicated window scene; ContentView's sheet
                // would queue beneath the (now closed) menu bar popover.
                #if os(iOS)
                showingBackupWizard = false
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) {
                    pendingWizardResumeStep = .threeTwoOne
                    showingEncryptedRemoteSetup = true
                }
                #else
                openWindow(id: "encrypted-remote-setup-window")
                activateApp()
                #endif
            }
            .onReceive(NotificationCenter.default.publisher(for: .backupWizardRequestUnencryptedRemote)) { _ in
                // 3-2-1 step's "Any remote" CTA — opens the plain New Remote sheet
                // so the user can pick any provider, including local drives or
                // unencrypted destinations they trust.
                #if os(iOS)
                showingBackupWizard = false
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) {
                    pendingWizardResumeStep = .threeTwoOne
                    showingNewRemote = true
                }
                #else
                openWindow(id: "add-remote-window")
                activateApp()
                #endif
            }
            .onReceive(NotificationCenter.default.publisher(for: .backupWizardRequestRecoveryGuide)) { _ in
                // macOS: open the dedicated recovery-guide window. iOS: present
                // the sheet — works fine there because no popover dismissal.
                #if os(macOS)
                openWindow(id: "recovery-guide-window")
                activateApp()
                #else
                showingRecoveryGuide = true
                #endif
            }
            .onReceive(NotificationCenter.default.publisher(for: .launchBackupSetupWizard)) { _ in
                // Any view in the app can post this to launch the wizard.
                // macOS: open the dedicated window scene so it survives the
                // menu-bar popover dismissing. iOS: sheet handles it.
                #if os(macOS)
                openWindow(id: "backup-setup-wizard-window")
                activateApp()
                #else
                // Fresh menu-driven launch — clear the resume target AND
                // reset the model so the previous session's chosen
                // destination / completed steps don't leak into this run.
                pendingWizardResumeStep = nil
                backupWizardModel.reset()
                showingBackupWizard = true
                #endif
            }
            #if os(iOS)
            // Wizard resume tracking is fully isolated in a ViewModifier so
            // its modifiers (onChange + onReceive) don't add to this body's
            // type-check complexity, which is already near the SwiftUI limit.
            .modifier(WizardResumeTracker(
                pendingResumeStep: $pendingWizardResumeStep,
                showingBackupWizard: $showingBackupWizard,
                wizardModel: backupWizardModel,
                anySecondarySheetUp: anyBackupSecondarySheetUp
            ))
            #endif
            .onReceive(NotificationCenter.default.publisher(for: .launchWriteRoutingSettings)) { _ in
                // Same popover-can't-host-native-pickers story as the wizard.
                // macOS routes to a window scene; iOS keeps it inline.
                #if os(macOS)
                openWindow(id: "write-routing-settings-window")
                activateApp()
                #endif
            }
            .sheet(isPresented: $showingNewRemote) {
                ZStack {
                    NewRemoteView()
#if os(macOS)
                        .frame(minWidth: 150, maxWidth: .infinity, minHeight: 150, maxHeight: .infinity)
#endif

#if os(iOS)
                    // Blur overlay for sheets
                    if showContentBlur {
                        Rectangle()
                            .fill(.ultraThinMaterial)
                            .ignoresSafeArea(.all, edges: .all)
                            .zIndex(2000) // Higher than main app blur
                    }
#endif
                }
            }
#if os(iOS)
            .sheet(item: $editRemoteTarget) { target in
                EditRemoteView(remoteName: target.name, remoteType: target.type)
                    .environmentObject(rcloneManager)
            }
            .sheet(item: $versioningSheetTarget) { target in
                RemoteVersioningView(remoteName: target.remoteName)
                    .requiresPlan(.tools)
            }
#endif
#if os(iOS)
            .confirmationDialog(
                "Restart File Provider Extension",
                isPresented: $showingFileProviderRestartConfirmation,
                titleVisibility: .visible
            ) {
                Button("Restart", role: .destructive) {
                    restartFileProviderExtension()
                }
                Button("Cancel", role: .cancel) { }
            } message: {
                Text("This will completely restart the File Provider extension by removing and re-adding it. Any ongoing file operations will be interrupted and may result in data loss. Are you sure you want to continue?")
            }
            .fullScreenCover(isPresented: $showingWebView) {
                ZStack {
                    WebViewContainer(
                        webUsername: webUsername,
                        webPassword: webPassword,
                        shouldRestoreURL: shouldRestoreWebViewURL,
                        onManualDismiss: {
                            // Clear saved URL when user manually dismisses
                            UserDefaults.standard.removeObject(forKey: "SavedWebViewURL")
                        }
                    ).onAppear {
                        shouldRestoreWebViewURL = true;
                    }

                    // Blur overlay for full screen covers
                    if showContentBlur {
                        Rectangle()
                            .fill(.ultraThinMaterial)
                            .ignoresSafeArea(.all, edges: .all)
                            .zIndex(2000) // Higher than main app blur
                    }
                }
            }
            // Single folder picker shared by both the bookmark-add and the
            // iCloud Drive backup-template flows. iOS only honors one
            // .fileImporter per view, so we dispatch on folderPickerIntent
            // rather than stacking a second importer (which would silently
            // shadow this one and break the Local-tab add button).
            .fileImporter(
                isPresented: $showingFolderPicker,
                allowedContentTypes: [.folder],
                allowsMultipleSelection: false
            ) { result in
                let intent = folderPickerIntent
                folderPickerIntent = nil
                switch intent {
                case .bookmark:
                    handleFolderSelection(result)
                case .iCloudTemplate:
                    handleICloudDriveTemplateSelection(result)
                case .relink:
                    handleFolderRelinkSelection(result)
                case .none:
                    break
                }
            }
            .alert("Rename Bookmark", isPresented: $showingRenameAlert) {
                TextField("Bookmark name", text: $newBookmarkName)
                Button("Save") {
                    if let bookmark = bookmarkToRename {
                        bookmarkManager.renameBookmark(bookmark, newName: newBookmarkName)
                    }
                    bookmarkToRename = nil
                    newBookmarkName = ""
                }
                Button("Cancel", role: .cancel) {
                    bookmarkToRename = nil
                    newBookmarkName = ""
                }
            }
            .sheet(item: $renameRemoteTarget) { target in
                RenameRemoteView(
                    currentName: target.name,
                    onRename: { _ in renameRemoteTarget = nil },
                    onCancel: { renameRemoteTarget = nil }
                )
                .environmentObject(rcloneManager)
            }
            .confirmationDialog("Delete Bookmark", isPresented: $showingBookmarkDeleteConfirmation) {
                Button("Delete '\(bookmarkToDelete?.name ?? "bookmark")'", role: .destructive) {
                    if let bookmark = bookmarkToDelete {
                        bookmarkManager.removeBookmark(bookmark)
                        bookmarkToDelete = nil
                    }
                }
                Button("Cancel", role: .cancel) {
                    bookmarkToDelete = nil
                }
            } message: {
                Text("Are you sure you want to delete this bookmark? This action cannot be undone.")
            }
            .confirmationDialog("Delete Remote", isPresented: $showingRemoteDeleteConfirmation) {
                Button("Delete '\(remoteToDelete?.displayName ?? "remote")'", role: .destructive) {
                    if let remote = remoteToDelete {
                        deleteRemote(remote)
                        remoteToDelete = nil
                    }
                }
                Button("Cancel", role: .cancel) {
                    remoteToDelete = nil
                }
            } message: {
                Text("Are you sure you want to delete this remote configuration? This action cannot be undone.")
            }
#endif
#if os(iOS)
            .sheet(isPresented: $showingHelp) {
                HelpView()
            }
#if os(iOS)
            .fullScreenCover(isPresented: $showingTheater) {
                NavigationStack {
                    TheaterRootView()
                        .environmentObject(rcloneManager)
                        .toolbar {
                            ToolbarItem(placement: .navigationBarLeading) {
                                Button("Done") { showingTheater = false }
                            }
                        }
                }
            }
            .fullScreenCover(isPresented: $showingPhotos) {
                // NO NavigationStack wrapper: PhotosLibraryHostView's browse
                // state is a NavigationSplitView, and nesting a split view in
                // a stack renders BLANK on iPhone. The host draws its own
                // Done button in both states.
                PhotosLibraryHostView(onDone: { showingPhotos = false })
                    .environmentObject(rcloneManager)
            }
            .fullScreenCover(isPresented: $showingMusic) {
                // MusicRootView brings its own NavigationStack and Done button.
                MusicRootView(onDone: { showingMusic = false })
                    .environmentObject(rcloneManager)
            }
#endif
            .sheet(isPresented: $showingSettingsSheet, onDismiss: {
                if showScheduledSyncsAfterSettings {
                    showScheduledSyncsAfterSettings = false
                    showingScheduledSyncs = true
                }
            }) {
                NavigationStack {
                    AdvancedSettingsView_iOS(
                        isAdvancedSectionExpanded: $isAdvancedSectionExpanded,
                        webUsername: $webUsername,
                        webPassword: $webPassword,
                        showAsTab: true,
                        updateWebCredentials: updateWebCredentials,
                        openWebGUI: openWebGUI,
                        clearWebViewCache: clearWebViewCache,
                        // Setting showingScheduledSyncs while this sheet is up
                        // was silently ignored (one sheet at a time) — and then
                        // fired unexpectedly once Settings closed.
                        showScheduledSyncs: {
                            showScheduledSyncsAfterSettings = true
                            showingSettingsSheet = false
                        }
                    )
                    .navigationTitle("Settings")
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .navigationBarTrailing) {
                            Button("Done") { showingSettingsSheet = false }
                        }
                    }
                }
                .environmentObject(rcloneManager)
            }
            .fullScreenCover(isPresented: $showingWelcome) {
                WelcomeView()
                    .environmentObject(rcloneManager)
                    .interactiveDismissDisabled()
            }
            .sheet(isPresented: $showingScheduledSyncs) {
                ScheduledSyncView()
                    .environmentObject(rcloneManager)
            }
#endif
            // SwiftUI .alert modifiers below are iOS-only — on macOS
            // the app lives inside a MenuBarExtra popover and these
            // dialogs die when the popover dismisses on focus loss.
            // macOS code paths present these via MenuBarAlert.error /
            // MenuBarAlert.info imperatively at the call site instead
            // (see deleteRemote() etc.).
#if os(iOS)
            .alert("File Provider Restart Failed", isPresented: $showingRestartError) {
                Button("OK") { restartError = nil }
            } message: {
                Text(restartError ?? "Unknown error occurred while restarting the File Provider extension.")
            }
            .alert("Failed to Delete Remote", isPresented: $showingRemoteDeletionError) {
                Button("OK") { remoteDeletionError = nil }
            } message: {
                Text(remoteDeletionError ?? "An unknown error occurred while deleting the remote.")
            }
            .alert("Web GUI Credentials", isPresented: $showingCredentialsAlert) {
                Button("OK") { }
            } message: {
                Text(credentialsMessage)
            }
            .alert(fpeAuthAlertTitle, isPresented: $showingFileProviderCrashAlert) {
                Button("OK") {
                    print("🔔 User dismissed File Provider alert")
                    crashedFolderPath = ""
                    fpeAuthReason = .unknown
                }
            } message: {
                Text(fpeAuthAlertMessage)
            }
            .onChange(of: showingFileProviderCrashAlert) { _, isShowing in
                if isShowing {
                    print("🔔 ========== FILE PROVIDER AUTH ALERT IS NOW SHOWING ==========")
                    print("🔔 Alert path: \(crashedFolderPath), reason: \(fpeAuthReason.rawValue)")
                }
            }
#endif
            .overlay {
                if isRestartingFileProvider {
                    ZStack {
                        Color.black.opacity(0.3)
                            .ignoresSafeArea()
                        
                        VStack(spacing: 16) {
                            ProgressView()
                                .scaleEffect(1.2)
                            Text("Restarting File Provider...")
                                .font(.headline)
                            Text("Please wait while the extension is reloaded")
                                .font(.caption)
                                .foregroundColor(.secondary)
                        }
                        .padding(24)
                        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
                    }
                }
            }
    }

    // Second part of modifiers chain - split to help compiler
    @ViewBuilder
    private var mainContentWithTaskAndNotifications: some View {
        mainContentWithCoreNotifications
            // FPE context menu action handlers
            .onReceive(NotificationCenter.default.publisher(for: .openCodeEditorFromFPE)) { notification in
                print("📝 ContentView received openCodeEditorFromFPE notification")
                guard let userInfo = notification.userInfo,
                      let remote = userInfo["remote"] as? String,
                      let path = userInfo["path"] as? String else {
                    print("⚠️ Invalid notification userInfo for code editor")
                    return
                }

                print("📝 Opening code editor for \(remote):\(path)")

                #if os(macOS)
                DispatchQueue.main.async {
                    CodeEditorSessionManager.shared.open(.remoteOrMirror(name: remote, path: path))
                    openWindow(id: "text-editor-window")
                }
                #else
                // On iOS, navigate to remote and store pending action
                pendingCodeEditorPath = path
                if browsingRemoteFiles != remote {
                    browsingRemoteFiles = remote
                }
                // Post notification to RemoteFilesView to open editor
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                    NotificationCenter.default.post(
                        name: .openCodeEditorInRemoteView,
                        object: nil,
                        userInfo: ["path": path]
                    )
                }
                #endif
            }
            // Storage sort order changed from Settings ▸ System ▸ Storage —
            // pull the new mode into our @State so the list re-sorts without
            // waiting for a relaunch.
            .onReceive(NotificationCenter.default.publisher(for: .storageSortModeChanged)) { _ in
                withAnimation { storageSortMode = StorageSortMode.current }
            }
            .onReceive(NotificationCenter.default.publisher(for: .openMediaGalleryFromFPE)) { notification in
                print("🎬 ContentView received openMediaGalleryFromFPE notification")
                guard let userInfo = notification.userInfo,
                      let remote = userInfo["remote"] as? String,
                      let path = userInfo["path"] as? String else {
                    print("⚠️ Invalid notification userInfo for media gallery")
                    return
                }

                print("🎬 Opening media gallery for \(remote):\(path)")

                #if os(macOS)
                DispatchQueue.main.async {
                    // Create MediaGalleryTarget for the remote file
                    // path is the full file path, we need to extract folder and filename
                    let fileName = (path as NSString).lastPathComponent
                    let folderPath = (path as NSString).deletingLastPathComponent
                    let target = MediaGalleryTarget.remote(
                        name: remote,
                        path: folderPath,
                        title: fileName,
                        initialFile: fileName
                    )
                    openWindow(id: "media-gallery-window", value: target)
                }
                #else
                // On iOS, navigate to the folder containing the photo and let
                // RemoteFilesView open the slideshow at that exact file through
                // the DETERMINISTIC `autoOpenFile` path — the same mechanism the
                // Home / Recently-Played taps use. It's captured at view
                // construction and fires the instant the folder listing lands,
                // so it can't be lost.
                //
                // The previous approach posted `.openMediaGalleryInRemoteView`
                // on a fixed 0.8s delay. On a cold launch from the Photo widget
                // that races the app: if the notification fired before
                // RemoteFilesView mounted its `.onReceive`, it was dropped and
                // the user was stranded on the bare folder — the reported bug.
                let fileName = (path as NSString).lastPathComponent
                let folderPath = URL.remotePath((path as NSString).deletingLastPathComponent)
                pendingRemotePath = folderPath
                pendingAutoOpenFile = fileName
                print("🎬 Deep-link: folder \(folderPath.path), auto-open \(fileName)")
                if browsingRemoteFiles != remote {
                    browsingRemoteFiles = remote
                } else {
                    // Already on this remote — force a fresh RemoteFilesView so
                    // initialPath + autoOpenFile re-apply (its `.id(remoteName)`
                    // only resets when the remote name itself changes).
                    browsingRemoteFiles = nil
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
                        browsingRemoteFiles = remote
                    }
                }
                #endif
            }
            .onReceive(NotificationCenter.default.publisher(for: .openRequestFilesFromFPE)) { notification in
                guard let userInfo = notification.userInfo,
                      let remote = userInfo["remote"] as? String,
                      let rawPath = userInfo["path"] as? String,
                      let type = rcloneManager.remotes.first(where: { $0.name == remote })?.type,
                      FileRequestService.supportsFileRequests(remoteType: type) else {
                    print("⚠️ Request Files FPE action on unsupported remote — ignoring")
                    return
                }
                let folder = rawPath.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
                print("📨 Presenting Request Files for \(remote):\(folder)")
                fpeRequestFilesTarget = RequestFilesTarget(remoteName: remote, remoteType: type, folderPath: folder)
            }
            .sheet(item: $fpeRequestFilesTarget) { target in
                RequestFilesView(target: target)
                    .requiresPlan(.tools)
                    .environmentObject(rcloneManager)
            }
            // Raised when a remote is switched to FSKit (POSIX)/Both while the
            // file system extension is not usable. See FSKitOnboarding.swift —
            // the mount cannot work until the user enables it, and none of the
            // system's own errors say so.
            .onReceive(NotificationCenter.default.publisher(for: .fskitConsentNeeded)) { note in
                #if os(macOS)
                presentFSKitOnboarding(remoteName: note.userInfo?["remote"] as? String ?? "")
                #endif
            }
            // Drain a consent block latched before this view existed. The
            // launch-time mount runs from applicationDidFinishLaunching, which
            // is long before the popover first renders, so its
            // `.fskitConsentNeeded` post has no observer and is lost — leaving
            // the volume silently absent with nothing on screen to explain it.
            // FSKitConsent lives inside FSKitOnboarding.swift's os(macOS)
            // block, so this drain is macOS-only too (the iOS build broke
            // without the guard).
            .onAppear {
                #if os(macOS)
                guard let remote = FSKitConsent.shared.takePendingConsentRemote() else { return }
                presentFSKitOnboarding(remoteName: remote)
                #endif
            }
            .onReceive(NotificationCenter.default.publisher(for: .openPublicLinkFromFPE)) { notification in
                print("🔗 ContentView received openPublicLinkFromFPE notification")
                guard let userInfo = notification.userInfo,
                      let remote = userInfo["remote"] as? String,
                      let path = userInfo["path"] as? String else {
                    print("⚠️ Invalid notification userInfo for public link")
                    return
                }

                print("🔗 Opening public link dialog for \(remote):\(path)")

                #if os(macOS)
                // On macOS, open a dedicated public link window
                DispatchQueue.main.async {
                    let target = PublicLinkTarget.remote(name: remote, path: path)
                    openWindow(id: "public-link-window", value: target)
                }
                #else
                // On iOS, navigate to remote and post notification to show public link dialog
                if browsingRemoteFiles != remote {
                    browsingRemoteFiles = remote
                }
                // Post notification to RemoteFilesView to show public link dialog
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                    NotificationCenter.default.post(
                        name: .openPublicLinkInRemoteView,
                        object: nil,
                        userInfo: ["path": path]
                    )
                }
                #endif
            }
            // Share-entry: open a local file in the Code Editor (iOS Share
            // Extension / Shortcuts route).
            .onReceive(NotificationCenter.default.publisher(for: .shareEntryOpenInCodeEditor)) { notification in
                #if os(iOS)
                guard let url = notification.userInfo?["url"] as? URL else { return }
                shareEntryEditorTarget = ShareEntryEditorTarget(url: url)
                #endif
            }
            // Share-entry: open a local file/folder in the Media Gallery.
            .onReceive(NotificationCenter.default.publisher(for: .shareEntryOpenInMediaGallery)) { notification in
                #if os(iOS)
                guard let target = notification.userInfo?["target"] as? MediaGalleryTarget else { return }
                shareEntryGalleryTarget = target
                #endif
            }
            // Share-entry: clipboard primed by share extension's "Save
            // to Remote" action — show a banner telling the user where
            // to go next.
            .onReceive(NotificationCenter.default.publisher(for: .shareEntrySaveToRemote)) { notification in
                #if os(iOS)
                let name = notification.userInfo?["name"] as? String ?? "item"
                let count = notification.userInfo?["count"] as? Int ?? 1
                shareEntrySaveToRemoteBanner = count > 1
                    ? "\(count) items are ready to paste. Open any remote folder and tap Paste."
                    : "“\(name)” is ready to paste. Open any remote folder and tap Paste."
                #endif
            }
            // Share-entry: secure-drop send for a local URL. Stash the
            // URL for the SecureDropView wrapper sheet to consume.
            .onReceive(NotificationCenter.default.publisher(for: .shareEntrySecureDrop)) { notification in
                #if os(iOS)
                guard let url = notification.userInfo?["url"] as? URL else { return }
                let isDir = (notification.userInfo?["isDirectory"] as? Bool) ?? false
                shareEntrySecureDropTarget = ShareEntrySecureDropTarget(url: url, isDirectory: isDir)
                #endif
            }
            // Share-entry: open a shared folder in a local file
            // browser so the user can pick file(s) to send to the
            // Code Editor. The folder's security scope is already
            // retained by ShareScopeRetainer; LocalFilesView holds
            // the URL for navigation, and tapping a file routes
            // through CodeEditorSessionManager which retains a per-
            // file count on top.
            .onReceive(NotificationCenter.default.publisher(for: .shareEntryBrowseFolderForEditor)) { notification in
                #if os(iOS)
                guard let url = notification.userInfo?["url"] as? URL else { return }
                shareEntryFolderBrowseURL = url
                shareEntryFolderBrowseShowing = true
                #endif
            }
            // Handle "Open with Enter Space" from File Provider files
            .onReceive(NotificationCenter.default.publisher(for: .showFileProviderActionSheet)) { notification in
                print("📂 ContentView received showFileProviderActionSheet notification")
                guard let userInfo = notification.userInfo,
                      let remoteName = userInfo["remoteName"] as? String,
                      let remotePath = userInfo["remotePath"] as? String,
                      let fileName = userInfo["fileName"] as? String else {
                    print("⚠️ Invalid notification userInfo for FPE action sheet")
                    return
                }

                print("📂 Showing action sheet for \(remoteName):\(remotePath)")
                fpeActionRemoteName = remoteName
                fpeActionRemotePath = remotePath
                fpeActionFileName = fileName
                showingFPEActionSheet = true
            }
            .confirmationDialog(
                "What would you like to do with \(fpeActionFileName)?",
                isPresented: $showingFPEActionSheet,
                titleVisibility: .visible
            ) {
                // Show Code Editor option for text/code files (not media or folders)
                if !isMediaFile(fpeActionFileName) && !fpeActionRemotePath.hasSuffix("/") {
                    Button(PlanText.paid(String(localized: "Open in Code Editor"))) {
                        handleFPEActionCodeEditor()
                    }
                }

                // Show Media Gallery option for media files
                if isMediaFile(fpeActionFileName) {
                    Button("Open in Media Gallery") {
                        handleFPEActionMediaGallery()
                    }
                }

                // Public Link is always available
                Button(PlanText.paid(String(localized: "Generate Public Link"))) {
                    handleFPEActionPublicLink()
                }

                // Copy to clipboard (existing behavior)
                Button("Copy to Clipboard") {
                    handleFPEActionCopyToClipboard()
                }

                Button("Cancel", role: .cancel) { }
            } message: {
                Text("File from \(fpeActionRemoteName)")
            }
            #if os(iOS)
            // Share-entry: present the multi-session editor on the local URL.
            .fullScreenCover(item: $shareEntryEditorTarget) { target in
                CodeEditorMultiSessionView(initialTarget: .local(target.url))
                    .onAppear {
                        CodeEditorSessionManager.shared.open(.local(target.url))
                    }
            }
            // Screenshot automation: present the Keystone code editor on a demo
            // remote file (real highlighted Swift content injected in screenshot
            // mode). Inert in production (flag is false).
            .fullScreenCover(isPresented: $showingScreenshotCodeEditor) {
                CodeEditorMultiSessionView(
                    initialTarget: .remoteOrMirror(
                        name: "Home NAS",
                        path: EnterSpaceScreenshotMode.codeEditorDemoPath))
            }
            // Share-entry: present the media gallery for a local URL/folder.
            .ephemeralMediaGallerySheet(target: $shareEntryGalleryTarget)
            // QA real-UI verification (sensitive-content gallery) — see
            // presentDebugSampleGalleryIfRequested. Inert in production.
            .onAppear { presentDebugSampleGalleryIfRequested() }
            // Share-entry: "Save to Remote" hint banner. Auto-dismisses
            // after a few seconds so the user knows the clipboard was
            // primed and where to go next.
            .overlay(alignment: .top) {
                if let banner = shareEntrySaveToRemoteBanner {
                    Text(banner)
                        .font(.subheadline)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 10)
                        .background(.regularMaterial, in: Capsule())
                        .padding(.top, 12)
                        .transition(.move(edge: .top).combined(with: .opacity))
                        .onAppear {
                            DispatchQueue.main.asyncAfter(deadline: .now() + 4.5) {
                                if shareEntrySaveToRemoteBanner == banner {
                                    shareEntrySaveToRemoteBanner = nil
                                }
                            }
                        }
                }
            }
            .animation(.easeInOut(duration: 0.25), value: shareEntrySaveToRemoteBanner)
            // Share-entry: present an alert that walks the user through
            // sending the local item via Secure Drop. Full integration
            // requires uploading to a chosen remote first, then opening
            // SecureDropView — for now we hand it off to the save-to-
            // remote flow with a hint that they can launch Secure Drop
            // from the destination after the upload finishes.
            // One-shot Secure Drop for a local URL handed in by the
            // share extension. SecureDropView's local-source mode
            // zips, uploads, and creates the encrypted drop in a
            // single flow — no manual save-to-remote step first.
            .sheet(item: $shareEntrySecureDropTarget) { target in
                SecureDropView(localURL: target.url, isDirectory: target.isDirectory)
                    .requiresPlan(.tools)
                    .environmentObject(rcloneManager)
            }
            // Browse a shared folder so the user can pick file(s) to
            // open in the Code Editor. ShareScopeRetainer keeps the
            // folder's security scope alive while the browser is up;
            // tapping a file routes through CodeEditorSessionManager
            // which retains a per-file count on top. Closing the
            // browser without picking anything releases the folder
            // scope cleanly — no phantom local bookmark.
            .sheet(isPresented: $shareEntryFolderBrowseShowing) {
                if let url = shareEntryFolderBrowseURL {
                    LocalFilesView(
                        isPresented: $shareEntryFolderBrowseShowing,
                        bookmarkURL: url,
                        bookmarkName: url.lastPathComponent
                    )
                }
            }
            .onChange(of: shareEntryFolderBrowseShowing) { _, isShowing in
                // When the user dismisses the browser without
                // having opened any file, release the folder retain
                // we took at share-drain time. If they DID open a
                // file, CodeEditorSessionManager already bumped the
                // ancestor count, so this release is matched by the
                // session's own release on close — the folder scope
                // outlives the browser exactly as long as needed.
                if !isShowing, let url = shareEntryFolderBrowseURL {
                    ShareScopeRetainer.shared.release(url)
                    shareEntryFolderBrowseURL = nil
                }
            }
            #endif
    }

    // Third part of modifiers chain - core task, lifecycle, and notification handlers
    @ViewBuilder
    private var mainContentWithCoreNotifications: some View {
        AnyView(mainContentWithSheets)
            .task {
                // Certificate files must exist before the first TLS connect.
                ClientCertificateManager.shared.materializeAll()
                // Setup server on launch (only place this is called)
                await rcloneManager.setupServer()
                await ClientCertificateReconciler.run(rcloneManager: rcloneManager)
            }
            .onAppear {
                // Server setup is handled by .task - removed duplicate call
#if os(iOS)
                // Mark that the app has appeared once
                // This prevents locking during initial app usage
                if !hasAppearedOnce {
                    hasAppearedOnce = true
                    // On first launch with biometric enabled, stay unlocked
                    // User must background the app to trigger lock
                    if biometricAuth.isBiometricEnabled {
                        biometricAuth.unlockApp()
                    }
                }
                // Reset background tracking on appear
                wasInBackground = false
                lastBackgroundTime = nil
#endif
            }
#if os(iOS)
            .onChange(of: scenePhase) { oldPhase, newPhase in
                switch newPhase {
                case .background:
                    // Background handling is done via UIApplication notifications
                    break
                case .active:
                    // Active handling is done via UIApplication notifications
                    break
                case .inactive:
                    // Inactive state occurs during overlays and transitions
                    // Don't change lock state here
                    break
                @unknown default:
                    break
                }
            }
#endif
            .onReceive(NotificationCenter.default.publisher(for: NSUbiquitousKeyValueStore.didChangeExternallyNotification)) { notification in
                // Use lightweight config reload instead of full server restart.
                // A full restart kills active syncs and the Go runtime, which causes
                // lag/unresponsiveness after the app has been running for hours.
                // The KVS notification fires for ANY key change (port sync, bookmark
                // aliases, etc.), not just rclone.conf — a restart is overkill.
                rcloneManager.reloadConfig()
                // A synced config may reference certificates that arrived with it.
                Task { await ClientCertificateReconciler.run(rcloneManager: rcloneManager) }
            }
            .onReceive(NotificationCenter.default.publisher(for: .bookmarksChanged)) { _ in
                // Refresh remotes list when bookmarks change (add/remove/rename)
                rcloneManager.loadRemotes()
            }
            .onReceive(NotificationCenter.default.publisher(for: .developerModeChanged)) { _ in
                // Update local developer mode state when setting changes
                developerModeActive = SharedData.previewModeEnabled
            }
            .onReceive(FavoritesManager.shared.objectWillChange) { _ in
                favoritesVersion += 1
            }
            .onReceive(NotificationCenter.default.publisher(for: .recentlyPlayedDidChange)) { _ in
                recentlyPlayedVersion += 1
            }
            .onReceive(NotificationCenter.default.publisher(for: .rcloneConfigChanged)) { _ in
                // Reload remotes when rclone.conf file is saved
                Task {
                    await rcloneManager.restartServer()
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: RcloneConfPasswordManager.didChangeNotification)) { _ in
                // Conf password changed (or was cleared) — restart the RC
                // server so RCLONE_CONFIG_PASS picks up the new value at
                // startup. Without this the running rclone instance would
                // still hold the prior password until the next manual
                // restart.
                Task {
                    await rcloneManager.restartServer()
                }
            }
#if os(iOS)
            .onReceive(NotificationCenter.default.publisher(for: .fileProviderCrashDetected)) { notification in
                print("📨 ========== ContentView received .fileProviderCrashDetected notification ==========")
                print("📨 Notification: \(notification)")
                print("📨 UserInfo: \(notification.userInfo ?? [:])")

                if let userInfo = notification.userInfo,
                   let path = userInfo["path"] as? String {
                    print("⚠️ Extracted path from notification: \(path)")
                    print("⚠️ Setting state to show alert...")
                    crashedFolderPath = path

                    // Extract reason if provided
                    if let reasonRaw = userInfo["reason"] as? String,
                       let reason = SharedData.FPEAuthReason(rawValue: reasonRaw) {
                        fpeAuthReason = reason
                        print("⚠️ Auth reason: \(reason.rawValue)")
                    } else {
                        fpeAuthReason = .unknown
                    }

                    showingFileProviderCrashAlert = true
                    print("✅ Alert state set - showingFileProviderCrashAlert = \(showingFileProviderCrashAlert)")
                    print("✅ Alert path = \(crashedFolderPath), reason = \(fpeAuthReason.rawValue)")
                } else {
                    print("❌ Failed to extract path from notification userInfo")
                }
                print("📨 ========== Notification handler completed ==========")
            }
#endif
#if os(macOS)
            .onReceive(NotificationCenter.default.publisher(for: .fileProviderRestartConfirmed)) { notification in
                print("📨 ContentView received File Provider restart confirmation")
                print("📨 Notification object: \(String(describing: notification.object))")
                print("📨 Notification userInfo: \(String(describing: notification.userInfo))")
                print("🔄 Starting File Provider restart...")
                restartFileProviderExtension()
            }
            .onReceive(NotificationCenter.default.publisher(for: .openRemoteWindow)) { notification in
                print("📨 ========== ContentView RECEIVED .openRemoteWindow notification ==========")
                print("📨 Notification: \(notification)")
                print("📨 UserInfo: \(notification.userInfo ?? [:])")

                if let userInfo = notification.userInfo,
                   let remote = userInfo["remote"] as? String {
                    print("📂 Opening window for remote: '\(remote)'")

                    // Defer window opening to next run loop to avoid "Publishing changes from within view updates" error
                    DispatchQueue.main.async {
                        print("🪟 Calling openWindow(id: 'remote-files-window', value: '\(remote)')")
                        openWindow(id: "remote-files-window", value: remote)
                        print("✅ openWindow() called")

                        // Bring window to front after opening
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                            print("🎯 Activating app to bring window to front")
                            activateApp()
                        }
                    }
                } else {
                    print("⚠️ Could not extract remote name from notification userInfo")
                }
                print("📨 ========== ContentView notification handler COMPLETED ==========")
            }
#endif
            // Widget taps for Bandwidth / Sync land here: present the Settings
            // surface (iOS sheet / macOS window). AdvancedSettingsView observes
            // the same notification to expand the matching disclosure section.
            .onReceive(NotificationCenter.default.publisher(for: .openSettingsSection)) { _ in
                print("📨 ContentView received .openSettingsSection — opening Settings")
                DispatchQueue.main.async {
                    openSettings()
                }
            }
#if os(iOS)
            // Sync Status widget tap → present the Scheduled Syncs sheet, then
            // re-emit the detail notification so the now-mounted
            // ScheduledSyncView lands on the specific sync's run results.
            // macOS handles this entirely in the AppDelegate (window + post),
            // so this receiver is iOS-only.
            .onReceive(NotificationCenter.default.publisher(for: .openScheduledSyncDetail)) { notification in
                guard let syncId = notification.userInfo?["scheduledSyncId"] as? String else { return }
                if showingScheduledSyncs {
                    // Sheet already up → ScheduledSyncView's own receiver
                    // handles this post; nothing to do here.
                    return
                }
                print("📨 iOS ContentView received .openScheduledSyncDetail — opening Scheduled Syncs sheet")
                showingScheduledSyncs = true
                // Re-post after the sheet mounts so ScheduledSyncView's
                // receiver is subscribed when the detail-open fires.
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) {
                    NotificationCenter.default.post(
                        name: .openScheduledSyncDetail,
                        object: nil,
                        userInfo: ["scheduledSyncId": syncId]
                    )
                }
            }
#endif
#if os(iOS)
            // `enterspace://syncs` (and the `sync` / `scheduled-syncs`
            // spellings) — the surface itself, no sync singled out. Kept
            // separate from the .openScheduledSyncDetail receiver above
            // because there is no id to re-emit after the sheet mounts.
            // macOS never gets here: its AppDelegate opens the window directly.
            .onReceive(NotificationCenter.default.publisher(for: .openScheduledSyncs)) { _ in
                guard !showingScheduledSyncs else { return }
                print("📨 iOS ContentView received .openScheduledSyncs — opening the sheet")
                showingScheduledSyncs = true
            }
#endif
#if os(iOS)
            .onReceive(NotificationCenter.default.publisher(for: .openRemoteWindow)) { notification in
                print("📨 iOS ContentView received .openRemoteWindow notification")

                if let userInfo = notification.userInfo,
                   let remote = userInfo["remote"] as? String {
                    print("📂 Navigating to remote: '\(remote)'")

                    // Get the path from notification
                    let targetPath: URL?
                    if let pathString = userInfo["path"] as? String,
                       let pathURL = URL(string: pathString) {
                        targetPath = pathURL
                        print("📂 Target path for remote: \(pathString)")
                    } else {
                        targetPath = nil
                    }

                    // Store path in navigationManager as fallback
                    if let targetPath = targetPath {
                        navigationManager.setPendingPath(targetPath, for: remote)
                        pendingRemotePath = targetPath
                        print("📂 Stored path in navigationManager and pendingRemotePath")
                    }

                    // The request can come from inside Settings (Offline
                    // Files › Open); the sheet would otherwise stay on top
                    // of the browser it just asked for.
                    if showingSettingsSheet { showingSettingsSheet = false }

                    // If already viewing this remote, temporarily clear to force refresh
                    if browsingRemoteFiles == remote {
                        print("🔄 Already viewing \(remote), resetting to trigger refresh with new path")
                        browsingRemoteFiles = nil
                        // Use a small delay to ensure the view unmounts before remounting
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
                            browsingRemoteFiles = remote
                        }
                    } else {
                        // Different remote or nil, just set it directly
                        browsingRemoteFiles = remote
                    }
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: UIApplication.didEnterBackgroundNotification)) {_ in
                if biometricAuth.isBiometricEnabled {
                   biometricAuth.lockApp()
               }
               // Clear paste dialog when app enters background to ensure fresh state when returning
               clipboardManager.clear()
            }
            .onReceive(NotificationCenter.default.publisher(for: UIApplication.willResignActiveNotification)) { _ in
                // Two layers of privacy:
                //   1. PrivacyOverlayWindow — an app-level UIWindow above
                //      every sheet/fullScreenCover, so the multitasking
                //      thumbnail and any open modals are blurred. Sheets
                //      stay mounted beneath it so the user's open Space
                //      Inspector / Doppel scanner / etc. is preserved
                //      exactly when they return.
                //   2. showContentBlur — the SwiftUI rectangle below. Kept
                //      for the same-window case in case the UIWindow is
                //      momentarily inactive (e.g. during scene transitions).
                PrivacyOverlayWindow.shared.show()
                DispatchQueue.main.async {
                    showContentBlur = true
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in
                // Hide both layers. Biometric lock (if enabled) renders
                // its own opaque screen, which the BiometricLockView code
                // path handles — content underneath is still mounted.
                if biometricAuth.isBiometricEnabled && !biometricAuth.isUnlocked {
                    // Keep the privacy overlay up until unlock so a quick
                    // foreground-then-background bounce while locked
                    // doesn't briefly leak the previous content.
                    PrivacyOverlayWindow.shared.hide()
                } else {
                    PrivacyOverlayWindow.shared.hide()
                }
                showContentBlur = false
                biometricAuth.checkBiometricAvailability()

                // Pull the latest config from iCloud on every foreground so
                // remotes added on another device appear when you open the app
                // here — not only if a KVS push happens to arrive while the app
                // is already running. reloadConfig() reads BOTH the Keychain
                // master and the KVS mirror and keeps whichever has more remotes,
                // so it self-heals whichever channel synced first.
                // `-uiTestNoICloud` suppresses the iCloud KVS pull during
                // automated UI screenshots: on a simulator with no signed-in
                // Apple Account, `synchronize()` raises a modal "Sign in to
                // Apple Account" alert that blocks the screen. No effect on
                // normal launches (the flag is never passed in production).
                NSUbiquitousKeyValueStore.gatedDefault.synchronize()
                rcloneManager.reloadConfig()
            }
            .onChange(of: biometricAuth.isUnlocked) { _, isUnlocked in
                // Process pending media restoration after unlock
                if isUnlocked, let context = pendingMediaRestoreContext {
                    print("🔓 [ContentView] App unlocked - processing pending media restore for: \(context.fileName)")
                    pendingMediaRestoreContext = nil
                    // Re-post the notification now that app is unlocked
                    NotificationCenter.default.post(
                        name: .shouldRestoreMediaPlayer,
                        object: nil,
                        userInfo: ["context": context]
                    )
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: .shouldRestoreMediaPlayer)) { notification in
                handleShouldRestoreMediaPlayer(notification)
            }
#elseif os(macOS)
            // No biometric auth on macOS - app lock is iOS-only
#endif
    }

// iOS-only: the caller is inside `#if os(iOS)`, and the body reaches for
// `pendingMediaRestoreContext` and `biometricAuth`, which are themselves
// declared inside that gate. Compiling it on macOS finds neither.
#if os(iOS)
    /// Body of the `.shouldRestoreMediaPlayer` observer, lifted out of the
    /// view chain.
    ///
    /// It was 89 lines of closure hanging off a modifier in `body`, and the
    /// expression type-checker could not finish it: the iOS Debug build died
    /// with "unable to type-check this expression in reasonable time" — and
    /// once the named line was simplified, on its NEIGHBOUR, which is the
    /// tell. The cost is not any one statement, it is 89 of them being
    /// solved in the context of the surrounding ViewBuilder chain, so
    /// breaking up the expression the compiler points at only moves the
    /// failure along.
    ///
    /// macOS never hit it because the whole block is inside `#if os(iOS)`,
    /// and incremental builds hid it because an unchanged file is not
    /// recompiled — it takes a clean build to see.
    private func handleShouldRestoreMediaPlayer(_ notification: Notification) {
        // Handle media player restoration from background
        guard let context = notification.userInfo?["context"] as? MediaPlaybackContext else {
            print("🎵 [ContentView] No context in shouldRestoreMediaPlayer notification")
            return
        }

        // Check if this is a re-posted notification (to avoid infinite loop)
        let isRepost = notification.userInfo?["isRepost"] as? Bool ?? false

        print("🎵 [ContentView] Received shouldRestoreMediaPlayer for: \(context.fileName) (repost: \(isRepost))")
        print("🎵 [ContentView] Remote: \(context.remoteName ?? "nil"), Path: \(context.remotePath ?? "nil")")

        // If biometric lock is enabled and app is locked, defer restoration until after unlock
        if biometricAuth.isBiometricEnabled && !biometricAuth.isUnlocked {
            print("🎵 [ContentView] App is locked, deferring media restoration until unlock")
            pendingMediaRestoreContext = context
            return
        }

        // Only handle remote media restoration (local files handled differently)
        guard let remoteName = context.remoteName else {
            print("🎵 [ContentView] No remote name, skipping")
            return
        }

        // Get the folder path from remotePath (parent folder of the file)
        let folderPath: URL?
        if let remotePath = context.remotePath, !remotePath.isEmpty {
            // remotePath is the folder path, not the file path
            folderPath = URL.remotePath(remotePath)
            print("🎵 [ContentView] Target folder path: \(remotePath)")
        } else {
            folderPath = URL.remotePath("/")
        }

        // Store the path for navigation
        if let folderPath = folderPath {
            navigationManager.setPendingPath(folderPath, for: remoteName)
            pendingRemotePath = folderPath
        }

        // Open or refresh the RemoteFilesView
        if browsingRemoteFiles == remoteName {
            // Already viewing this remote - DON'T recreate the view!
            // The state-driven restoration via pendingRestoration flag will handle opening the gallery.
            // Recreating the view would destroy all @State including showingMediaGallery.
            print("🎵 [ContentView] Already viewing \(remoteName), letting state-driven restoration handle it")
            // Just ensure the pending path is set - RemoteFilesView will observe pendingRestoration
            if let folderPath = folderPath {
                navigationManager.setPendingPath(folderPath, for: remoteName)
            }
        } else if browsingRemoteFiles != nil {
            // Viewing different remote - switch to correct one
            // `??` inside an interpolation, resolved against the
            // app's own variadic `print` overload rather than the
            // stdlib's, is enough to tip the expression type-checker
            // over its time budget — it failed the iOS Debug build
            // with "unable to type-check this expression in reasonable
            // time" under load while passing on an idle machine.
            // Hoisting the coalesce out makes it deterministic.
            let previousRemote = browsingRemoteFiles ?? "nil"
            print("🎵 [ContentView] Switching from \(previousRemote) to \(remoteName)")
            browsingRemoteFiles = nil
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
                pendingRemotePath = folderPath
                browsingRemoteFiles = remoteName
                // Re-post notification after view is created
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                    NotificationCenter.default.post(
                        name: .shouldRestoreMediaPlayer,
                        object: nil,
                        userInfo: ["context": context, "isRepost": true]
                    )
                }
            }
        } else {
            // No remote view open - open one
            print("🎵 [ContentView] Opening RemoteFilesView for \(remoteName)")
            pendingRemotePath = folderPath
            browsingRemoteFiles = remoteName
            // Re-post notification after view is created
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                NotificationCenter.default.post(
                    name: .shouldRestoreMediaPlayer,
                    object: nil,
                    userInfo: ["context": context, "isRepost": true]
                )
            }
        }
    }
#endif

    /// Route a backup-health banner CTA to the right entry point.
    ///
    /// Phase 1 routed everything generically to the scheduled-syncs surface;
    /// Phase 3 wires each rec into its dedicated template / picker flow so the
    /// CTA actually lands the user on a one-form-fill-and-save screen instead
    /// of a "now figure out what to do" list.
    private func handleBackupHealthAction(_ recommendation: BackupHealthRecommendation) {
        switch AppShellLogic.backupHealthRoute(for: recommendation) {
        case .launchWizard:
            // Zero-state — launch the comprehensive setup wizard so the user
            // gets walked through encrypted destination → iCloud → Photos →
            // (mac) home → 3-2-1 → Time Portal in one guided flow. (Associated
            // value `wizardPreviouslyCompleted` only affects display copy in
            // the banner, not behavior here — same flow either way.)
            //
            // Route through the canonical `.launchBackupSetupWizard` notification
            // rather than poking `showingBackupWizard` directly — that boolean
            // only drives the iOS fullScreenCover. On macOS the wizard lives in
            // its own Window scene which the notification handler opens via
            // openWindow(id:). The notification handler also does the iOS
            // resume/model reset for a fresh launch, so we don't duplicate it
            // here.
            NotificationCenter.default.post(name: .launchBackupSetupWizard, object: nil)

        case .openScheduledSyncs:
            // (Includes the watchdog-backed conditions: a backup the user set
            // up is not happening. They are all investigated the same way —
            // open the sync, look at its last run. See `AppShellLogic`.)
            // Existing syncs but something's off — open the scheduled-syncs
            // surface so the user can pick which sync to tend to.
            openScheduledSyncs()

        case .iCloudDriveTemplate:
            startICloudDriveBackupTemplate()

        case .photosTemplate:
            startPhotosBackupTemplate()

        case .homeBackupTemplate:
            #if os(macOS)
            // The actual template flow lives in ScheduledSyncView's
            // startHomeBackupTemplate() because it needs the home-folder
            // bookmark dance (NSOpenPanel etc.) wired into that view. We open
            // the syncs window first so the observer is registered, then post
            // the request notification on a short delay (same race-avoidance
            // pattern as openSyncDetailsWindow).
            openScheduledSyncs()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                NotificationCenter.default.post(name: .requestHomeBackupTemplate, object: nil)
            }
            #else
            // iOS doesn't have a HomeBackupTemplate path — sandbox doesn't expose
            // the user home folder there. Banner shouldn't fire this case on iOS,
            // but if it does, fall back to opening the syncs view.
            openScheduledSyncs()
            #endif

        case .encryptedRemoteSetup:
            // Phase 4 guided flow: wrap an existing remote in crypt.
            // macOS routes to a dedicated window — ContentView's sheet
            // attachment dies when the menu bar popover dismisses (banner
            // CTAs live inside the popover).
            #if os(macOS)
            openWindow(id: "encrypted-remote-setup-window")
            activateApp()
            #else
            showingEncryptedRemoteSetup = true
            #endif

        case .upgradeHomeSafety(let ids):
            // One-tap upgrade: flip on the safe-home-backup flags for each
            // identified pre-existing home sync. We deliberately don't apply
            // the curated baseline filter list here — the user may have their
            // own carefully-tuned filters and we should never blow those away.
            // The four flags below are pure additions that prevent the
            // FPE-mount-walks-itself blowup; everything else stays as-is.
            Task { @MainActor in
                for id in ids {
                    if var sync = ScheduledSyncManager.shared.scheduledSyncs.first(where: { $0.id == id }) {
                        sync.oneFileSystem = true
                        sync.linksMode = .preserve
                        sync.honorExcludeFromBackupAttr = true
                        sync.followExternalSymlinks = true
                        ScheduledSyncManager.shared.updateScheduledSync(sync)
                    }
                }
            }

        case .iCloudAppDataAccess:
            // Ask for the ONE folder that unlocks complete iCloud coverage.
            //
            // A bookmark scoped to `com~apple~CloudDocs` grants nothing on its
            // siblings, so the app-data companion can't be created from the
            // iCloud bookmark the user already gave us. Rather than send them to
            // set up a home backup they may not want, ask directly for
            // `Library/Mobile Documents` — it covers CloudDocs AND every app
            // container, and it's the narrowest grant that does.
            //
            // Saved under the home-folder bookmark key because that's what the
            // companion resolves; a bookmark to Mobile Documents satisfies every
            // read the companion performs.
            #if os(macOS)
            Task { @MainActor in
                let panel = NSOpenPanel()
                panel.canChooseFiles = false
                panel.canChooseDirectories = true
                panel.allowsMultipleSelection = false
                panel.message = "Select the “Mobile Documents” folder so Enter Space can back up your apps’ iCloud documents. This is the folder your apps store iCloud data in, alongside iCloud Drive."
                panel.prompt = "Grant Access"
                let mobileDocs = FileManager.default.homeDirectoryForCurrentUser
                    .appendingPathComponent("Library/Mobile Documents")
                panel.directoryURL = mobileDocs
                guard panel.runModal() == .OK, let url = panel.url else { return }

                // Accept the folder itself or an ancestor (home works too) —
                // anything that actually contains the containers.
                guard url.path.hasSuffix("Mobile Documents")
                        || mobileDocs.path.hasPrefix(url.path + "/")
                        || url.path == mobileDocs.path else {
                    print("⚠️ iCloud app-data grant: '\(url.path)' doesn't contain Library/Mobile Documents")
                    return
                }

                do {
                    let needsAccess = url.startAccessingSecurityScopedResource()
                    defer { if needsAccess { url.stopAccessingSecurityScopedResource() } }
                    let bookmark = try url.bookmarkData(
                        options: [.withSecurityScope, .securityScopeAllowOnlyReadAccess],
                        includingResourceValuesForKeys: nil,
                        relativeTo: nil
                    )
                    UserDefaults.appGroup.set(bookmark, forKey: "HomeFolderBookmark")
                    print("✅ iCloud app-data grant: stored bookmark for \(url.path)")
                } catch {
                    print("❌ iCloud app-data grant: bookmark create failed — \(error.localizedDescription)")
                    return
                }

                // Re-run the heal now that the access exists, so coverage appears
                // immediately rather than at next launch.
                ScheduledSyncManager.shared.healICloudAppDataCoverageNow()
            }
            #endif

        case .addRemote:
            // Generic "add another remote" — there's no template since the user
            // could be adding any provider, encrypted or not. The wizard will
            // later guide users to add a second encrypted remote specifically.
            // macOS routes to the existing add-remote-window scene; the iOS
            // sheet is fine since it presents from the active tab view.
            #if os(macOS)
            openWindow(id: "add-remote-window")
            activateApp()
            #else
            showingNewRemote = true
            #endif
        }
    }

    /// Photos Backup template — the simplest path since PhotosKit doesn't need
    /// a source bookmark. Construct the template and hand it off via the
    /// manager's pendingTemplateSync; the Scheduled Syncs view consumes it on
    /// appear and pops the edit sheet pre-filled, leaving just destination
    /// remote + path for the user.
    private func startPhotosBackupTemplate() {
        let template = PhotosBackupTemplate.make(
            destinationRemote: nil,
            destinationPath: "",
            destinationBookmarkData: nil,
            name: nil
        )
        Task { @MainActor in
            ScheduledSyncManager.shared.pendingTemplateSync = template
            openScheduledSyncs()
        }
    }

    /// iCloud Drive template — needs the user to point us at their iCloud
    /// Drive folder so the resulting ScheduledSync has a security-scoped
    /// bookmark to use at run time. Same flow on both platforms: open a folder
    /// picker pre-anchored at the conventional iCloud Drive location, then
    /// build the template from the chosen URL.
    private func startICloudDriveBackupTemplate() {
        #if os(macOS)
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.message = "Choose your Mobile Documents folder. It holds both iCloud Drive and the "
            + "documents your apps keep in iCloud — picking it covers everything in one backup."
        panel.prompt = "Back up iCloud"
        // Anchor on Mobile Documents, NOT com~apple~CloudDocs. A bookmark scoped
        // to CloudDocs grants nothing on its sibling app containers, which is
        // what forced the second "(App Data)" job per destination. Anchoring on
        // the folder itself (rather than ~/Library) matters: NSOpenPanel returns
        // its current directory when nothing is selected, so one click grants
        // exactly this folder and a stray double-click can't widen the grant to
        // all of Library.
        if let conventional = ICloudDriveBackupTemplate.conventionalMobileDocumentsPath {
            panel.directoryURL = conventional
        }
        panel.begin { response in
            guard response == .OK, let url = panel.url else { return }
            // Capture a bookmark so the sync can re-access without re-prompting.
            var bookmarkData: Data? = nil
            do {
                let needsAccess = url.startAccessingSecurityScopedResource()
                defer { if needsAccess { url.stopAccessingSecurityScopedResource() } }
                bookmarkData = try url.bookmarkData(
                    options: [.withSecurityScope, .securityScopeAllowOnlyReadAccess],
                    includingResourceValuesForKeys: nil,
                    relativeTo: nil
                )
            } catch {
                print("⚠️ iCloud Drive template: bookmark create failed — \(error.localizedDescription)")
            }
            let template = ICloudDriveBackupTemplate.make(
                sourceICloudURL: url,
                sourceBookmarkData: bookmarkData,
                destinationRemote: nil,
                destinationPath: "",
                destinationBookmarkData: nil,
                name: nil
            )
            DispatchQueue.main.async {
                ScheduledSyncManager.shared.pendingTemplateSync = template
                openScheduledSyncs()
            }
        }
        #else
        // iOS: present the shared folder .fileImporter (see body) tagged with
        // the iCloudTemplate intent. The handler builds the template from the
        // chosen URL after capturing a security-scoped bookmark.
        folderPickerIntent = .iCloudTemplate
        showingFolderPicker = true
        #endif
    }

    #if os(iOS)
    /// Handle the result of the iCloud Drive .fileImporter for template setup.
    /// Captures a security-scoped bookmark of the picked folder and constructs
    /// an ICloudDriveBackupTemplate that's handed off to the Scheduled Syncs
    /// view via pendingTemplateSync.
    private func handleICloudDriveTemplateSelection(_ result: Result<[URL], Error>) {
        switch result {
        case .success(let urls):
            guard let url = urls.first else { return }
            // Capture security-scoped bookmark — required on iOS for the sync
            // to re-access the iCloud Drive folder at run time. .iOS scope is
            // implicit when read-only is set.
            var bookmarkData: Data? = nil
            do {
                let needsAccess = url.startAccessingSecurityScopedResource()
                defer { if needsAccess { url.stopAccessingSecurityScopedResource() } }
                bookmarkData = try url.bookmarkData(
                    options: [],
                    includingResourceValuesForKeys: nil,
                    relativeTo: nil
                )
            } catch {
                print("⚠️ iCloud Drive template (iOS): bookmark create failed — \(error.localizedDescription)")
            }
            let template = ICloudDriveBackupTemplate.make(
                sourceICloudURL: url,
                sourceBookmarkData: bookmarkData,
                destinationRemote: nil,
                destinationPath: "",
                destinationBookmarkData: nil,
                name: nil
            )
            ScheduledSyncManager.shared.pendingTemplateSync = template
            openScheduledSyncs()
        case .failure(let error):
            print("iCloud Drive template selection cancelled or failed: \(error)")
            // No explicit resume call needed — the .onChange(of:
            // anyBackupSecondarySheetUp) observer in body picks up the
            // folderPickerIntent → nil transition and resumes
            // the wizard if it asked us to.
        }
    }
    #endif

    /// Platform-correct way to surface the scheduled-syncs UI. macOS opens it as a
    /// dedicated window (matches the toolbar Scheduled Syncs button at line ~1992);
    /// iOS presents it as a sheet via the existing `showingScheduledSyncs` state.
    private func openScheduledSyncs() {
        #if os(macOS)
        openWindow(id: "scheduled-syncs-window")
        activateApp()
        #else
        showingScheduledSyncs = true
        #endif
    }

    #if os(iOS)
    /// Composite "is any backup-related secondary sheet currently presented?"
    /// flag. Passed into WizardResumeTracker so the modifier can observe
    /// transitions without ContentView's body needing to attach its own
    /// .onChange (which would push the body past the type-check limit).
    private var anyBackupSecondarySheetUp: Bool {
        (folderPickerIntent == .iCloudTemplate)
            || showingScheduledSyncs
            || showingEncryptedRemoteSetup
            || showingNewRemote
    }
    #endif

#if os(iOS)
    private func handleFolderSelection(_ result: Result<[URL], Error>) {
        switch result {
        case .success(let urls):
            guard let url = urls.first else { return }

            // Get the folder name from the URL (display "iCloud Drive" for com~apple~CloudDocs)
            let folderName = url.lastPathComponent == "com~apple~CloudDocs" ? "iCloud Drive" : url.lastPathComponent

            // Add the bookmark
            let success = bookmarkManager.addBookmark(url: url, name: folderName)

            if !success {
                // Show error - could add error handling here if needed
                print("Failed to create bookmark for '\(folderName)'")
            }

        case .failure(let error):
            print("Folder selection failed: \(error)")
        }
    }

    /// Relink flow: re-pick the folder for an EXISTING bookmark. addBookmark
    /// replaces the same-name bookmark with a fresh grant (clearing any
    /// quarantine) and config/create refreshes the backing alias remote's
    /// path — so this repairs both revoked permissions and moved folders.
    private func handleFolderRelinkSelection(_ result: Result<[URL], Error>) {
        defer { bookmarkToRelink = nil }
        switch result {
        case .success(let urls):
            guard let url = urls.first, let bookmark = bookmarkToRelink else { return }
            let success = bookmarkManager.addBookmark(url: url, name: bookmark.name)
            if !success {
                print("❌ Failed to relink folder '\(bookmark.name)'")
            }
        case .failure(let error):
            print("Folder relink failed: \(error)")
        }
    }
#endif

    /// Opens the folder picker to repair a linked folder's broken (or moved)
    /// security-scoped bookmark — same picker as adding, but the selection
    /// REPLACES the existing bookmark under its current name.
    private func relinkFolder(_ bookmark: FolderBookmark) {
        #if os(iOS)
        bookmarkToRelink = bookmark
        folderPickerIntent = .relink
        showingFolderPicker = true
        #elseif os(macOS)
        openMacOSFolderPicker(relinkName: bookmark.name)
        #endif
    }

    // MARK: - FPE Action Sheet Handlers

    /// Check if a filename is a media file (image, video, or audio)
    private func isMediaFile(_ fileName: String) -> Bool {
        AppShellLogic.isMediaFile(fileName)
    }

    /// Handle Code Editor action from FPE action sheet
    private func handleFPEActionCodeEditor() {
        print("📝 FPE Action: Opening Code Editor for \(fpeActionRemoteName):\(fpeActionRemotePath)")

        #if os(macOS)
        DispatchQueue.main.async {
            CodeEditorSessionManager.shared.open(.remoteOrMirror(name: fpeActionRemoteName, path: fpeActionRemotePath))
            openWindow(id: "text-editor-window")
        }
        #else
        // On iOS, navigate to remote and open editor
        NotificationCenter.default.post(
            name: .openCodeEditorFromFPE,
            object: nil,
            userInfo: ["remote": fpeActionRemoteName, "path": fpeActionRemotePath]
        )
        #endif
    }

    /// Handle Media Gallery action from FPE action sheet
    private func handleFPEActionMediaGallery() {
        print("🎬 FPE Action: Opening Media Gallery for \(fpeActionRemoteName):\(fpeActionRemotePath)")

        #if os(macOS)
        DispatchQueue.main.async {
            let folderPath = (fpeActionRemotePath as NSString).deletingLastPathComponent
            let target = MediaGalleryTarget.remote(
                name: fpeActionRemoteName,
                path: folderPath,
                title: fpeActionFileName,
                initialFile: fpeActionFileName
            )
            openWindow(id: "media-gallery-window", value: target)
        }
        #else
        // On iOS, navigate to remote and open gallery
        NotificationCenter.default.post(
            name: .openMediaGalleryFromFPE,
            object: nil,
            userInfo: ["remote": fpeActionRemoteName, "path": fpeActionRemotePath]
        )
        #endif
    }

    /// Handle Public Link action from FPE action sheet
    private func handleFPEActionPublicLink() {
        print("🔗 FPE Action: Generating Public Link for \(fpeActionRemoteName):\(fpeActionRemotePath)")

        #if os(macOS)
        DispatchQueue.main.async {
            let target = PublicLinkTarget.remote(name: fpeActionRemoteName, path: fpeActionRemotePath)
            openWindow(id: "public-link-window", value: target)
        }
        #else
        // On iOS, navigate to remote and show public link dialog
        NotificationCenter.default.post(
            name: .openPublicLinkFromFPE,
            object: nil,
            userInfo: ["remote": fpeActionRemoteName, "path": fpeActionRemotePath]
        )
        #endif
    }

    /// Handle Copy to Clipboard action from FPE action sheet (existing behavior)
    private func handleFPEActionCopyToClipboard() {
        print("📋 FPE Action: Copying to clipboard for \(fpeActionRemoteName):\(fpeActionRemotePath)")

        // Create a RemoteFile object and add to clipboard
        let remoteFile = RemoteFile(
            path: fpeActionRemotePath,
            name: fpeActionFileName,
            size: 0, // Size unknown at this point
            mimeType: "application/octet-stream",
            modTime: "",
            isDir: fpeActionRemotePath.hasSuffix("/")
        )

        ClipboardManager.shared.addItems([remoteFile], from: fpeActionRemoteName, operation: .copy, isTemporaryImport: false)

        // Show notification
        let content = UNMutableNotificationContent()
        content.title = "Added to Clipboard"
        content.body = "'\(fpeActionFileName)' is ready to paste to any location."
        content.sound = .default

        let request = UNNotificationRequest(
            identifier: "fpe-clipboard-\(UUID().uuidString)",
            content: content,
            trigger: nil
        )

        UNUserNotificationCenter.current().add(request) { error in
            if let error = error {
                print("Failed to send clipboard notification: \(error)")
            }
        }
    }
    
    private func fetchRootContainerURL() {
        Task {
            do {
                let domain = NSFileProviderDomain(identifier: NSFileProviderDomainIdentifier(rawValue: "ReSpaceFiles"), displayName: "Enter Space")
                guard let manager = NSFileProviderManager(for: domain) else {
                    print("File provider manager not found")
                    return
                }
                let url = try await manager.getUserVisibleURL(for: .rootContainer)
                guard url.startAccessingSecurityScopedResource() else {
                    print("Failed to access security-scoped resource")
                    return
                }
#if os(iOS)
                if ProcessInfo.processInfo.isiOSAppOnMac || ProcessInfo.processInfo.isMacCatalystApp  {
                    await UIApplication.shared.open(url)
                    url.stopAccessingSecurityScopedResource()
                    return
                }
                
                let path = url.absoluteString.replacingOccurrences(of: "file://", with: "shareddocuments://")
                let localurl = URL(string: path)!
                await UIApplication.shared.open(localurl)
                url.stopAccessingSecurityScopedResource()
#elseif os(macOS)
                NSWorkspace.shared.open(url)
                url.stopAccessingSecurityScopedResource()
                return
#endif
            } catch {
                print(error.localizedDescription)
            }
        }
    }

    /// Why the File Provider extension cannot serve `remoteName`, if it can't.
    func fileProviderBlocker(for remoteName: String) -> FileProviderBlocker? {
        if !SharedData.fileProviderServesLocalFolders, SharedData.remotePointsToLocalPath(remoteName) { return .localFolder }
        switch DirectRcloneInterface.shared.unsupportedFPEReason(remoteName) {
        case .localPath?: return .localFolder
        case .providerType?: return .unsupportedProvider
        case nil: return nil
        }
    }

    /// The provider icon's on/off state: surfaced in the File Provider OR the
    /// FSKit volume, per the remote's integration mode.
    func remoteIsSurfaced(_ remoteName: String) -> Bool {
        ESFilesystemExposure.isSurfaced(
            mode: SharedData.filesystemIntegrationMode(for: remoteName),
            exposed: SharedData.remoteIsFilesystemExposed(remoteName),
            inFileProviderList: enabledRemotes.contains(remoteName))
    }

    /// Show a caption under one remote for a few seconds.
    private func showFilesystemNotice(_ notice: FilesystemNotice) {
        filesystemNotice = notice
        DispatchQueue.main.asyncAfter(deadline: .now() + 5.0) {
            if filesystemNotice == notice { filesystemNotice = nil }
        }
    }

    /// The master switch behind the provider icon (and the "Enable in Finder"
    /// menu item): whether this remote surfaces as a filesystem at all. The
    /// Finder Integration menu picks WHERE (File Provider, FSKit, or both).
    ///
    /// Switching ON consults `ESFilesystemExposure`: the File Provider cannot
    /// serve a local folder, but on macOS 27 the FSKit volume can, so such a
    /// remote is moved to FSKit rather than refused. It used to be refused in
    /// every mode with "Finder Not Available" — including a crypt over a local
    /// folder that FSKit mounts fine.
    func toggleFilesystemExposure(_ remoteName: String) {
        guard !remoteName.isEmpty else { return }
        let currentlySurfaced = remoteIsSurfaced(remoteName)
        var newMode: FilesystemIntegrationMode?

        // Only enabling is gated; disabling is always allowed.
        if !currentlySurfaced {
            let currentMode = SharedData.filesystemIntegrationMode(for: remoteName)
            switch ESFilesystemExposure.decideEnable(currentMode: currentMode,
                                                     blocker: fileProviderBlocker(for: remoteName)) {
            case .refuse(let blocker):
                print("⚠️ Cannot surface '\(remoteName)' as a filesystem: \(blocker)")
                showFilesystemNotice(FilesystemNotice(
                    remote: remoteName,
                    message: ESFilesystemExposure.refusalMessage(blocker),
                    isRefusal: true))
                return
            case .expose(let mode):
                if mode != currentMode {
                    newMode = mode
                    showFilesystemNotice(FilesystemNotice(
                        remote: remoteName,
                        message: ESFilesystemExposure.movedToFSKitMessage,
                        isRefusal: false))
                }
            }
        }

        // Mode first, so the File Provider list is derived from the NEW mode
        // and the remote never passes through the File Provider on its way.
        if let newMode { SharedData.setFilesystemIntegrationMode(newMode, for: remoteName) }

        // It used to write `enabledRemotes` directly, which is File Provider
        // membership only, so switching off a `.both` remote left it mounted
        // in the FSKit volume and the toggle looked like it had done nothing.
        SharedData.setRemoteFilesystemExposed(!currentlySurfaced, for: remoteName)
        enabledRemotes = SharedData.enabledRemotes
        #if os(macOS)
        if let newMode {
            // Persists the mode, re-derives File Provider membership, checks
            // FSKit consent and reconciles the volume.
            applyIntegrationMode(newMode, for: remoteName)
            return
        }
        #endif
        signalFPERootContainer()
        #if os(macOS)
        FSKitMountManager.shared.reconcile()
        rcloneManager.loadRemotes()
        #endif
    }

#if os(macOS)
    /// Apply a per-remote filesystem integration mode (File Provider / FSKit /
    /// Both): persist it, sync File Provider membership to match, and reconcile
    /// the native FSKit volume. FSKit surfaces the remote as a real POSIX volume
    /// backed directly by rclone's VFS; default is File Provider only.
    private func applyIntegrationMode(_ mode: FilesystemIntegrationMode, for remoteName: String) {
        SharedData.setFilesystemIntegrationMode(mode, for: remoteName)

        // The mode picks WHERE the remote surfaces; the provider icon picks
        // WHETHER it surfaces at all. So File Provider membership is derived
        // from both, and this must not clobber the user's on/off choice —
        // rewriting `enabledRemotes` from the mode alone is what made the two
        // controls fight over one field.
        SharedData.reconcileEnabledRemotes(for: remoteName)
        enabledRemotes = SharedData.enabledRemotes
        signalFPERootContainer()
        rcloneManager.loadRemotes()

        // Opting a remote into FSKit is the moment to check consent.
        //
        // Until macOS has been told to allow our file system extension, the
        // mount cannot succeed — and every way it fails is unhelpful ("mount:
        // Unable to invoke task", or EAGAIN from loadResource, or nothing at
        // all). So detect the gate here and explain it, rather than firing a
        // reconcile that is guaranteed to fail silently.
        //
        // The setting is still persisted above regardless: the user's choice is
        // recorded even if they dismiss the sheet, and it takes effect as soon
        // as the extension is enabled.
        guard mode.usesFSKit else {
            FSKitMountManager.shared.reconcile()
            return
        }
        Task { @MainActor in
            if await FSKitConsent.shared.refresh().needsUserAction {
                presentFSKitOnboarding(remoteName: remoteName)
            } else {
                FSKitMountManager.shared.reconcile()
            }
        }
    }
#endif

    /// Signal the File Provider Extension to re-enumerate the root container
    /// Call this when enabled remotes change so Files app updates its view
    private func signalFPERootContainer() {
        // Write enabledRemotes to shared defaults and force sync BEFORE signaling
        SharedData.enabledRemotes = enabledRemotes
        SharedData.defaultsGroup?.synchronize()

        // Clear previous diagnostic to detect fresh writes
        SharedData.defaultsGroup?.removeObject(forKey: "fpe_diag_changes")
        SharedData.defaultsGroup?.synchronize()

        // Restart any running serves that use "all enabled remotes" as their source
        Task {
            await ServeManager.shared.restartAllEnabledServes()
        }

        Task {
            let domainId = NSFileProviderDomainIdentifier(rawValue: "ReSpaceFiles")
            let domain = NSFileProviderDomain(identifier: domainId, displayName: "Enter Space")

            guard let manager = NSFileProviderManager(for: domain) else {
                fputs("[SIGNAL] ⚠️ No NSFileProviderManager for domain\n", stderr)
                return
            }

            // Signal both rootContainer and workingSet
            do {
                try await manager.signalEnumerator(for: .rootContainer)
                fputs("[SIGNAL] ✅ signalEnumerator(.rootContainer) succeeded\n", stderr)
            } catch {
                fputs("[SIGNAL] ⚠️ signalEnumerator(.rootContainer) failed: \(error)\n", stderr)
            }
            do {
                try await manager.signalEnumerator(for: .workingSet)
                fputs("[SIGNAL] ✅ signalEnumerator(.workingSet) succeeded\n", stderr)
            } catch {
                fputs("[SIGNAL] ⚠️ signalEnumerator(.workingSet) failed: \(error)\n", stderr)
            }

            // Wait briefly for FPE to process, then read diagnostics
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            let diagDefaults = UserDefaults(suiteName: ESAppGroup.id)
            diagDefaults?.synchronize()
            let step1 = diagDefaults?.string(forKey: "fpe_diag_step1") ?? "nil"
            let changes = diagDefaults?.string(forKey: "fpe_diag_changes") ?? "nil"
            let result = diagDefaults?.string(forKey: "fpe_last_enum_result") ?? "nil"
            fputs("[DIAG] changes: \(changes)\n", stderr)
            fputs("[DIAG] step1: \(step1)\n", stderr)
            fputs("[DIAG] result: \(result)\n", stderr)
        }
    }

    private func deleteRemote(_ remote: Remote) {
        print("🗑️ [UI] User confirmed deletion of remote: \(remote.displayName)")
        rcloneManager.deleteRemote(remote) { error in
            DispatchQueue.main.async {
                if let error = error {
                    print("❌ [UI] Remote deletion failed: \(error.localizedDescription)")
                    #if os(macOS)
                    // SwiftUI .alert dies inside the MenuBarExtra popover.
                    MenuBarAlert.error(
                        title: "Failed to Delete Remote",
                        message: error.localizedDescription
                    )
                    #else
                    self.remoteDeletionError = error.localizedDescription
                    self.showingRemoteDeletionError = true
                    #endif
                } else {
                    print("✅ [UI] Remote deletion completed successfully")
                    // Drop the disconnected source's items from Spotlight.
                    if let name = remote.name {
                        SpotlightIndexManager.shared.remoteWasDeleted(name)
                    }
                    // Reload is already called by deleteRemote, but call again to ensure UI updates
                    self.rcloneManager.loadRemotes()
                }
            }
        }
    }
    
#if os(macOS)
    private func showRemoteDeleteConfirmation(remote: Remote) {
        let deleteView = RemoteDeleteConfirmationView(
            remoteName: remote.displayName,
            onDelete: {
                print("✅ User confirmed delete remote")
                deleteRemote(remote)
                remoteToDelete = nil
            },
            onCancel: {
                print("❌ User cancelled delete remote")
                remoteToDelete = nil
            }
        )

        let hostingController = NSHostingController(rootView: deleteView)
        let window = NSWindow(contentViewController: hostingController)
        window.title = "Delete Remote"
        window.setContentSize(NSSize(width: 450, height: 200))
        window.styleMask = [.titled, .closable]
        window.center()
        window.level = .floating
        window.makeKeyAndOrderFront(nil)

        NSApp.activate(ignoringOtherApps: true)
    }

    private func showFileProviderRestartAlert() {
        print("🚨 Showing File Provider restart alert")

        let restartView = FileProviderRestartConfirmationView(
            onRestart: {
                print("✅ User confirmed restart")
                restartFileProviderExtension()
            },
            onCancel: {
                print("❌ User cancelled restart")
            }
        )

        let hostingController = NSHostingController(rootView: restartView)
        let window = NSWindow(contentViewController: hostingController)
        window.title = "Restart File Provider Extension"
        window.setContentSize(NSSize(width: 500, height: 220))
        window.styleMask = [.titled, .closable]
        window.center()
        window.level = .floating
        window.makeKeyAndOrderFront(nil)

        NSApp.activate(ignoringOtherApps: true)
    }
    
    private func useNotificationBasedRestart() -> Bool {
        // Check if we have notification permission
        let center = UNUserNotificationCenter.current()
        var hasPermission = false
        let semaphore = DispatchSemaphore(value: 0)
        
        print("🔍 Checking notification permissions...")
        center.getNotificationSettings { settings in
            hasPermission = settings.authorizationStatus == .authorized
            print("🔍 Notification permission status: \(settings.authorizationStatus.rawValue)")
            semaphore.signal()
        }
        
        semaphore.wait()
        
        guard hasPermission else { 
            print("❌ No notification permission - falling back to alert")
            return false 
        }
        
        print("✅ Creating notification with action buttons...")
        
        // Create notification with action buttons
        let content = UNMutableNotificationContent()
        content.title = "Restart File Provider Extension"
        content.body = "This will restart the File Provider extension. Any ongoing file operations will be interrupted. Do you want to continue?"
        content.sound = .default
        content.categoryIdentifier = "FILE_PROVIDER_RESTART"
        
        let restartAction = UNNotificationAction(
            identifier: "RESTART_ACTION",
            title: "Restart",
            options: [.destructive]
        )
        
        let cancelAction = UNNotificationAction(
            identifier: "CANCEL_ACTION",
            title: "Cancel",
            options: []
        )
        
        let category = UNNotificationCategory(
            identifier: "FILE_PROVIDER_RESTART",
            actions: [restartAction, cancelAction],
            intentIdentifiers: [],
            options: []
        )
        
        center.setNotificationCategories([category])
        print("📝 Set notification category with actions")
        
        let request = UNNotificationRequest(
            identifier: "file-provider-restart-confirmation",
            content: content,
            trigger: nil
        )
        
        center.add(request) { error in
            if let error = error {
                print("❌ Failed to send restart confirmation notification: \(error)")
            } else {
                print("✅ Successfully sent restart confirmation notification")
            }
        }
        
        return true
    }
    
    func showCredentialsAlert(message: String) {
        let alertView = CredentialsAlertView(
            message: message,
            onClose: { }
        )

        let hostingController = NSHostingController(rootView: alertView)
        let window = NSWindow(contentViewController: hostingController)
        window.title = "Web GUI Credentials"
        window.setContentSize(NSSize(width: 450, height: 180))
        window.styleMask = [.titled, .closable]
        window.center()
        window.level = .floating
        window.makeKeyAndOrderFront(nil)

        NSApp.activate(ignoringOtherApps: true)
    }
#endif
    
    private func restartFileProviderExtension() {
        print("🔄 restartFileProviderExtension() called - isRestartingFileProvider: \(isRestartingFileProvider)")
        
        guard !isRestartingFileProvider else {
            print("⚠️ Restart already in progress - ignoring duplicate call")
            return
        }
        
        isRestartingFileProvider = true
        print("🔄 Set isRestartingFileProvider = true")
        
        // Send a system notification to provide feedback
        sendRestartNotification()
        
        Task {
            do {
                print("🔄 Starting File Provider extension restart...")
                
                // Step 1: Remove all existing File Provider domains
                print("🗑️ Removing all File Provider domains...")
                try await RcloneManager.removeDomainsKeepingUnsyncedEdits()
                
                // Step 2: Wait a moment for the system to fully unload
                print("⏳ Waiting for extension to fully unload...")
                try await Task.sleep(nanoseconds: 2_000_000_000) // 2 seconds
                
                // Step 3: Refresh the shared data to ensure clean state
                print("🔄 Refreshing shared data...")
                SharedData.shouldRefresh = true
                
                // Step 4: Re-register the File Provider domain
                print("📝 Re-registering File Provider domain...")
                rcloneManager.registerDomains()
                
                // Step 5: Wait for the extension to fully load
                print("⏳ Waiting for extension to fully load...")
                try await Task.sleep(nanoseconds: 3_000_000_000) // 3 seconds
                
                // Step 6: Verify the domain was added successfully
                print("✅ Verifying domain was added successfully...")
                let domains = try await NSFileProviderManager.domains()
                let enterSpaceDomain = domains.first { $0.identifier.rawValue == "ReSpaceFiles" }
                
                if enterSpaceDomain != nil {
                    print("🎉 File Provider extension successfully restarted")
                    sendRestartCompletionNotification(success: true)
                } else {
                    throw NSError(
                        domain: "FileProviderRestart", 
                        code: -1, 
                        userInfo: [NSLocalizedDescriptionKey: "Failed to verify domain after restart"]
                    )
                }
                
                await MainActor.run {
                    isRestartingFileProvider = false
                    print("✅ File Provider extension restart completed successfully")
                }
                
            } catch {
                print("❌ File Provider restart failed: \(error.localizedDescription)")
                sendRestartCompletionNotification(success: false, error: error.localizedDescription)
                await MainActor.run {
                    isRestartingFileProvider = false
                    restartError = error.localizedDescription
                    showingRestartError = true
                }
            }
        }
    }
    
    private func sendRestartNotification() {
        let content = UNMutableNotificationContent()
        content.title = "Enter Space"
        content.body = "Restarting File Provider Extension..."
        content.sound = nil
        
        let request = UNNotificationRequest(
            identifier: "file-provider-restart-start",
            content: content,
            trigger: nil
        )
        
        UNUserNotificationCenter.current().add(request) { error in
            if let error = error {
                print("Failed to send restart notification: \(error)")
            }
        }
    }
    
    private func sendRestartCompletionNotification(success: Bool, error: String? = nil) {
        let content = UNMutableNotificationContent()
        content.title = "Enter Space"
        
        if success {
            content.body = "File Provider Extension restarted successfully"
            content.sound = .default
        } else {
            content.body = "File Provider Extension restart failed: \(error ?? "Unknown error")"
            content.sound = .defaultCritical
        }
        
        let request = UNNotificationRequest(
            identifier: "file-provider-restart-complete",
            content: content,
            trigger: nil
        )
        
        UNUserNotificationCenter.current().add(request) { error in
            if let error = error {
                print("Failed to send completion notification: \(error)")
            }
        }
    }
    
    private func openRemoteConfig(remote: Remote) {
        guard remote.name != nil else { return }

#if os(iOS)
        Task {
            // Get the appropriate rclone URL
            let rcUrl = await Rclone.getInstance().getRcUrl()
            let scheme = rcUrl.scheme ?? "https"
            let host = rcUrl.host ?? "127.0.0.1"
            let port = rcUrl.port ?? Int(Rclone.getInstance().httpsPort)

            await MainActor.run {
                // For iOS, save the config page URL and open the web view.
                // Scheme is whatever the RC server is actually serving — HTTPS
                // after the cert-bootstrap migration; HTTP only on the
                // degraded fallback when bootstrap failed.
                let configURL = "\(scheme)://\(host):\(port)/"
                UserDefaults.standard.set(configURL, forKey: "SavedWebViewURL")

                // Save current credentials to Keychain before opening web view
                if !webUsername.isEmpty && !webPassword.isEmpty {
                    KeychainManager.shared.setString(webUsername, forKey: KeychainManager.webUsernameKey)
                    KeychainManager.shared.setString(webPassword, forKey: KeychainManager.webPasswordKey)
                }

                shouldRestoreWebViewURL = true
                showingWebView = true
            }
        }
#elseif os(macOS)
        Task {
            // For macOS, open browser to the config page
            // Get the appropriate rclone URL (same logic as "Open in Browser")
            let rcUrl = await Rclone.getInstance().getRcUrl()
            let scheme = rcUrl.scheme ?? "https"
            let host = rcUrl.host ?? "127.0.0.1"
            let port = rcUrl.port ?? Int(Rclone.getInstance().httpsPort)

            // Open the config page for this specific remote without embedded credentials
            // Credential injection breaks page load in latest macOS versions
            if let url = URL(string: "\(scheme)://\(host):\(port)/") {
                await MainActor.run {
                    _ = NSWorkspace.shared.open(url)
                }
            }
        }
#endif
    }
    
#if os(macOS)
    private func activateApp() {
        // Close the menu-bar popover first — otherwise it sits on top of
        // (and steals key from) whatever window is being opened.
        dismissMenuBarPopover()
        // Bring the application to the foreground
        NSApplication.shared.activate(ignoringOtherApps: true)
    }

    /// Dismiss the MenuBarExtra popover window if it's showing.
    private func dismissMenuBarPopover() {
        for window in NSApplication.shared.windows
        where window.className.contains("MenuBarExtraWindow") {
            window.close()
        }
    }

    /// Bring up the Scheduled Syncs window (singleton — focuses if open,
    /// creates if not) and then post `openSyncDetails` so its receiver
    /// pops the per-execution detail sheet showing progress + logs. The
    /// short delay lets a freshly-created window's `.onReceive` finish
    /// wiring up before the notification fires; otherwise the post would
    /// race the subscription and miss it.
    private func openSyncDetailsWindow(executionId: UUID) {
        openWindow(id: "scheduled-syncs-window")
        activateApp()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
            NotificationCenter.default.post(
                name: .openSyncDetails,
                object: nil,
                userInfo: ["executionId": executionId.uuidString]
            )
        }
    }

    private func openRemoteWindow(remoteName: String) {
        let remoteFilesView = RemoteFilesView(remote: remoteName, isPresented: .constant(true))
            .environmentObject(rcloneManager)
            .environmentObject(navigationManager)
            .frame(minWidth: 600, minHeight: 400)

        let hostingController = NSHostingController(rootView: remoteFilesView)

        let window = NSWindow(contentViewController: hostingController)
        // Use display name without device prefix
        let displayName = DeviceIdentifier.shared.removePrefix(from: remoteName) ?? remoteName
        window.title = "Remote Files - \(displayName)"
        window.setContentSize(NSSize(width: 800, height: 600))
        window.styleMask = [.titled, .closable, .resizable, .miniaturizable]
        window.center()
        window.makeKeyAndOrderFront(nil)

        // Keep a reference to prevent deallocation
        window.isReleasedWhenClosed = false
    }

    private func checkStartAtLoginStatus() {
        // Check current login item status
        if #available(macOS 13.0, *) {
            startAtLogin = SMAppService.mainApp.status == .enabled
        } else {
            // Fallback for older macOS versions using deprecated APIs
            startAtLogin = false // Default to false for older versions
        }
    }
    
    private func openHelpWindow(topic: HelpView.HelpTopic? = nil) {
        let helpView = HelpView(showDoneButton: true, initialTopic: topic)
        let hostingController = NSHostingController(rootView: helpView
            .environmentObject(rcloneManager))

        let window = NSWindow(contentViewController: hostingController)
        window.title = "Help and Documentation"
        window.setContentSize(NSSize(width: 800, height: 600))
        window.styleMask = [.titled, .closable, .resizable]
        window.center()
        window.makeKeyAndOrderFront(nil)
    }

    private func openWelcomeWindow() {
        openWindow(id: "welcome-window")
    }

    private func openPaywallWindow() {
        openWindow(id: "paywall-window")
        activateApp()
    }

    private func openSSLCertificateWindow() {
        let sslView = SSLCertificateView()
            .environmentObject(rcloneManager)
            .padding(20) // Add padding to window contents
        let hostingController = NSHostingController(rootView: sslView)

        let window = NSWindow(contentViewController: hostingController)
        window.title = "HTTPS Configuration"
        window.setContentSize(NSSize(width: 540, height: 440)) // Increased for padding
        window.styleMask = [.titled, .closable]
        window.center()

        // Activate app first, then show window
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
    }

    /// - Parameter relinkName: when set, the picked folder REPLACES the
    ///   existing bookmark of that name (fresh security-scoped grant + alias
    ///   path refresh) instead of creating a new bookmark.
    private func openMacOSFolderPicker(relinkName: String? = nil) {
        // Create a temporary window to anchor the file panel
        // This is necessary because NSOpenPanel doesn't work properly from MenuBarExtra
        let tempWindow = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 200, height: 100),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        tempWindow.title = ""
        tempWindow.isReleasedWhenClosed = false  // Prevent automatic deallocation
        tempWindow.alphaValue = 0.0  // Make invisible
        tempWindow.center()
        tempWindow.orderFront(nil)

        // Keep a strong reference to prevent deallocation during sheet modal
        self.folderPickerWindow = tempWindow

        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = false
        panel.prompt = "Select Folder"
        panel.message = relinkName.map { "Choose the folder to relink “\($0)” to" } ?? "Choose a folder to bookmark"

        panel.beginSheetModal(for: tempWindow) { response in
            defer {
                tempWindow.close()
                // Clear the reference after the sheet completes
                self.folderPickerWindow = nil
            }

            if response == .OK, let url = panel.url {
                // Relink keeps the existing bookmark name (addBookmark replaces
                // it with a fresh grant); adds derive the name from the folder.
                let folderName = relinkName
                    ?? (url.lastPathComponent == "com~apple~CloudDocs" ? "iCloud Drive" : url.lastPathComponent)
                let success = self.bookmarkManager.addBookmark(url: url, name: folderName)

                if !success {
                    print("❌ Failed to \(relinkName != nil ? "relink" : "create bookmark for") '\(folderName)'")
                }
            }
        }
    }

    private func showRenameWindow() {
        guard let bookmark = bookmarkToRename else {
            showingRenameAlert = false
            return
        }

        let renameView = RenameBookmarkView(
            bookmarkName: bookmark.name,
            onSave: { newName in
                bookmarkManager.renameBookmark(bookmark, newName: newName)
                bookmarkToRename = nil
                newBookmarkName = ""
                showingRenameAlert = false
            },
            onCancel: {
                bookmarkToRename = nil
                newBookmarkName = ""
                showingRenameAlert = false
            }
        )

        let hostingController = NSHostingController(rootView: renameView)

        let window = NSWindow(contentViewController: hostingController)
        window.title = "Rename Bookmark"
        window.setContentSize(NSSize(width: 400, height: 120))
        window.styleMask = [.titled, .closable]
        window.center()
        window.level = .floating
        window.makeKeyAndOrderFront(nil)

        // Keep window on top and prevent it from closing when menu bar collapses
        NSApp.activate(ignoringOtherApps: true)
    }

    private func showDeleteWindow() {
        guard let bookmark = bookmarkToDelete else {
            showingBookmarkDeleteConfirmation = false
            return
        }

        let deleteView = DeleteBookmarkView(
            bookmarkName: bookmark.name,
            onDelete: {
                bookmarkManager.removeBookmark(bookmark)
                bookmarkToDelete = nil
                showingBookmarkDeleteConfirmation = false
            },
            onCancel: {
                bookmarkToDelete = nil
                showingBookmarkDeleteConfirmation = false
            }
        )

        let hostingController = NSHostingController(rootView: deleteView)

        let window = NSWindow(contentViewController: hostingController)
        window.title = "Delete Bookmark"
        window.setContentSize(NSSize(width: 450, height: 140))
        window.styleMask = [.titled, .closable]
        window.center()
        window.level = .floating
        window.makeKeyAndOrderFront(nil)

        // Keep window on top and prevent it from closing when menu bar collapses
        NSApp.activate(ignoringOtherApps: true)
    }

    private func pauseAllSyncs() {
        // Don't pause again after setting all to be paused.
        if allSyncsPaused {
            return
        }
        
        // Remember which syncs were enabled before pausing
        previouslyEnabledSyncIds = Set(
            syncManager.scheduledSyncs
                .filter { $0.isEnabled }
                .map { $0.id }
        )

        // Cancel all in-progress syncs
        for execution in syncManager.activeExecutions {
            if let sync = syncManager.scheduledSyncs.first(where: { $0.id == execution.syncId }) {
                Task {
                    do {
                        try await syncManager.cancelSync(sync)
                    } catch {
                        print("❌ Failed to cancel sync '\(sync.name)': \(error)")
                    }
                }
            }
        }

        // Disable all syncs
        for index in syncManager.scheduledSyncs.indices {
            syncManager.scheduledSyncs[index].isEnabled = false
        }

        allSyncsPaused = true
        print("⏸️ Paused all syncs (remembered \(previouslyEnabledSyncIds.count) enabled syncs)")
    }

    private func runAllSyncs() {
        if !syncManager.activeExecutions.isEmpty {
            return
        }

        // Determine which syncs to run
        let syncsToRun: [ScheduledSync]

        if !previouslyEnabledSyncIds.isEmpty {
            // Resuming from pause - re-enable and run previously enabled syncs
            for index in syncManager.scheduledSyncs.indices {
                let sync = syncManager.scheduledSyncs[index]
                if previouslyEnabledSyncIds.contains(sync.id) {
                    syncManager.scheduledSyncs[index].isEnabled = true
                }
            }
            syncsToRun = syncManager.scheduledSyncs.filter { previouslyEnabledSyncIds.contains($0.id) }
            print("▶️ Resuming \(syncsToRun.count) previously enabled syncs")
        } else {
            // Fresh run - run all currently enabled syncs
            syncsToRun = syncManager.scheduledSyncs.filter { $0.isEnabled }
            print("▶️ Running \(syncsToRun.count) enabled syncs")
        }

        // Run the syncs
        for sync in syncsToRun {
            Task.detached {
                await syncManager.executeSyncManually(sync)
                print("▶️ Started sync: \(sync.name)")
            }
        }

        allSyncsPaused = false
        previouslyEnabledSyncIds.removeAll()
    }
#endif
}

#if os(iOS)
/// Isolated ViewModifier that watches the union of "any backup-flow secondary
/// sheet is up" and, when it transitions to false, re-presents the wizard at
/// the originating step if one was stashed in `pendingResumeStep`. Also
/// clears `pendingResumeStep` when the wizard's X/Done buttons post
/// `.backupWizardUserDidDismiss` — so a fresh launch after a user-completed
/// or user-closed wizard always starts at `.welcome`, while a CTA-driven
/// dismiss preserves the resume target until the secondary sheet finishes.
///
/// Implemented as a separate modifier (not inlined into ContentView's body)
/// to keep the body's modifier chain under Swift's type-check complexity
/// limit — adding these closures directly tripped "compiler unable to
/// type-check this expression in reasonable time".
private struct WizardResumeTracker: ViewModifier {
    @Binding var pendingResumeStep: BackupWizardStep?
    @Binding var showingBackupWizard: Bool
    /// Wizard model owned by ContentView. Reset on user-initiated dismiss so
    /// the next fresh launch starts blank.
    @ObservedObject var wizardModel: BackupWizardModel
    /// Snapshot of the parent's union flag at each render. Compared against
    /// the previous render's value via .onChange to detect true → false
    /// transitions (i.e. "the last secondary sheet just closed").
    let anySecondarySheetUp: Bool

    func body(content: Content) -> some View {
        content
            .onReceive(NotificationCenter.default.publisher(for: .backupWizardUserDidDismiss)) { _ in
                // User-initiated close: clear resume step AND reset model.
                // CTA-initiated dismiss does NOT post this notification so
                // the model survives across the dismiss/re-present cycle.
                pendingResumeStep = nil
                wizardModel.reset()
            }
            .onChange(of: anySecondarySheetUp) { _, isUp in
                if !isUp { resumeWizardIfNeeded() }
            }
    }

    private func resumeWizardIfNeeded() {
        guard pendingResumeStep != nil else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
            // Re-verify gates: resume target still set, AND nothing else
            // has opened in the interim (covers the iCloud picker →
            // ScheduledSyncs handoff where one closes and another opens).
            guard pendingResumeStep != nil, !anySecondarySheetUp else { return }
            showingBackupWizard = true
        }
    }
}
#endif

#if os(macOS)
struct RenameBookmarkView: View {
    let bookmarkName: String
    let onSave: (String) -> Void
    let onCancel: () -> Void

    @State private var newName: String
    @Environment(\.dismiss) private var dismiss

    init(bookmarkName: String, onSave: @escaping (String) -> Void, onCancel: @escaping () -> Void) {
        self.bookmarkName = bookmarkName
        self.onSave = onSave
        self.onCancel = onCancel
        _newName = State(initialValue: bookmarkName)
    }

    var body: some View {
        VStack(spacing: 16) {
            Text("Rename Bookmark")
                .font(.headline)

            TextField("Bookmark name", text: $newName)
                .textFieldStyle(.roundedBorder)
                .onSubmit {
                    saveAndClose()
                }

            HStack {
                Button("Cancel") {
                    onCancel()
                    closeWindow()
                }
                .keyboardShortcut(.cancelAction)

                Spacer()

                Button("Save") {
                    saveAndClose()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(newName.isEmpty)
            }
        }
        .padding()
        .frame(width: 400, height: 120)
    }

    private func saveAndClose() {
        guard !newName.isEmpty else { return }
        onSave(newName)
        closeWindow()
    }

    private func closeWindow() {
        // Close the window
        if let window = NSApp.windows.first(where: { $0.title == "Rename Bookmark" }) {
            window.close()
        }
    }
}

struct DeleteBookmarkView: View {
    let bookmarkName: String
    let onDelete: () -> Void
    let onCancel: () -> Void

    var body: some View {
        VStack(spacing: 16) {
            Text("Delete Bookmark")
                .font(.headline)

            Text("Are you sure you want to delete '\(bookmarkName)'?")
                .multilineTextAlignment(.center)

            Text("This action cannot be undone.")
                .font(.caption)
                .foregroundColor(.secondary)

            HStack {
                Button("Cancel") {
                    onCancel()
                    closeWindow()
                }
                .keyboardShortcut(.cancelAction)

                Spacer()

                Button("Delete") {
                    onDelete()
                    closeWindow()
                }
                .keyboardShortcut(.defaultAction)
                .foregroundColor(.red)
            }
        }
        .padding()
        .frame(width: 450, height: 140)
    }

    private func closeWindow() {
        // Close the window
        if let window = NSApp.windows.first(where: { $0.title == "Delete Bookmark" }) {
            window.close()
        }
    }
}

struct CredentialsAlertView: View {
    let message: String
    let onClose: () -> Void

    var isError: Bool {
        message.contains("Error") || message.contains("error")
    }

    var body: some View {
        VStack(spacing: 16) {
            Image(systemName: isError ? "exclamationmark.triangle" : "checkmark.circle")
                .font(.system(size: 40))
                .foregroundColor(isError ? .orange : .green)

            Text("Web GUI Credentials")
                .font(.headline)

            Text(message)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)

            Button("OK") {
                onClose()
                closeWindow()
            }
            .keyboardShortcut(.defaultAction)
        }
        .padding()
        .frame(width: 450)
    }

    private func closeWindow() {
        if let window = NSApp.windows.first(where: { $0.title == "Web GUI Credentials" }) {
            window.close()
        }
    }
}

struct RemoteDeleteConfirmationView: View {
    let remoteName: String
    let onDelete: () -> Void
    let onCancel: () -> Void

    var body: some View {
        VStack(spacing: 16) {
            Image(systemName: "exclamationmark.triangle")
                .font(.system(size: 40))
                .foregroundColor(.orange)

            Text("Delete Remote")
                .font(.headline)

            Text("Are you sure you want to delete '\(remoteName)'?")
                .multilineTextAlignment(.center)

            Text("This action cannot be undone.")
                .font(.caption)
                .foregroundColor(.secondary)

            HStack(spacing: 12) {
                Button("Cancel") {
                    onCancel()
                    closeWindow()
                }
                .keyboardShortcut(.cancelAction)

                Spacer()

                Button("Delete") {
                    onDelete()
                    closeWindow()
                }
                .keyboardShortcut(.defaultAction)
                .foregroundColor(.red)
            }
        }
        .padding()
        .frame(width: 450, height: 200)
    }

    private func closeWindow() {
        if let window = NSApp.windows.first(where: { $0.title == "Delete Remote" }) {
            window.close()
        }
    }
}

struct FileProviderRestartConfirmationView: View {
    let onRestart: () -> Void
    let onCancel: () -> Void

    var body: some View {
        VStack(spacing: 16) {
            Image(systemName: "exclamationmark.triangle")
                .font(.system(size: 40))
                .foregroundColor(.orange)

            Text("Restart File Provider Extension")
                .font(.headline)

            Text("This will completely restart the File Provider extension by removing and re-adding it. Any ongoing file operations will be interrupted and may result in data loss.")
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)

            Text("Are you sure you want to continue?")
                .font(.subheadline)
                .foregroundColor(.secondary)

            HStack(spacing: 12) {
                Button("Cancel") {
                    onCancel()
                    closeWindow()
                }
                .keyboardShortcut(.cancelAction)

                Spacer()

                Button("Restart") {
                    onRestart()
                    closeWindow()
                }
                .keyboardShortcut(.defaultAction)
                .foregroundColor(.red)
            }
        }
        .padding()
        .frame(width: 500)
    }

    private func closeWindow() {
        if let window = NSApp.windows.first(where: { $0.title == "Restart File Provider Extension" }) {
            window.close()
        }
    }
}
#endif

/// A transient caption under one remote in the storage list.
struct FilesystemNotice: Equatable {
    let remote: String
    let message: String
    /// Orange (refused) rather than secondary (informational).
    let isRefusal: Bool
    /// Distinguishes two identical notices so the older one's timer cannot
    /// clear the newer one.
    let id = UUID()
}

#if os(macOS)
// MARK: - FSKitMountManager
//
// Orchestrates the native-FSKit integration path. A remote opted into `.fskit`
// (or `.both`) is surfaced as a real POSIX volume backed *directly* by rclone's
// in-process VFS — no NetFS/NFS layer — via two pieces:
//
//   1. The `vfsbridge` TCP server inside this (main-app) process, started through
//      the gomobile export `RcloneStartVFSBridge`. It maps FSKit operations onto
//      rclone's VFS. Running in the main app means a single rclone instance.
//   2. The `EnterSpaceFSKit` app extension, which the system talks to over XPC and
//      which connects back to the bridge as a TCP client. WHO MOUNTS IT is decided
//      by `ESMountRoute`: on macOS 27 the app itself, through
//      `FSClient.mountSingleVolume` (`FSKitDirectMount`) — no helper is needed,
//      launched or asked; on macOS 26 and earlier there is no mount API a
//      sandboxed app may call, so the unsandboxed `EnterSpaceMount` helper runs
//      `mount -F` (`ServeManager.mountFSKit`).
//
// v1 model: a single aggregate "Enter Space" FSKit volume whose root lists every
// FSKit-enabled remote as a top-level folder (the bridge enumerates the multi-VFS
// root this way). Toggling the set restarts the bridge and remounts — graceful
// per-remote add/remove is a follow-up needing a `RemoveRemote` gomobile export.
//
// This path is gated on the EnterSpaceFSKit extension being built and signed with
// the restricted `com.apple.developer.fskit.fsmodule` entitlement; until then the
// bridge starts but `mount -F` fails (no FSModule named `enterspace` registered).
//
// Lives in this app-only file (not EnterSpaceShared) because it depends on
// ServeManager + the Rclone framework, which the File Provider extension excludes.
/// `[FSKit]` diagnostics, on os_log rather than stderr.
///
/// These used to be `fputs(..., stderr)`. That made them invisible when the app
/// was launched from Finder (the only way a user launches it), and the app
/// redirects its own stderr to a per-launch file that is truncated on the next
/// launch — so the diagnostics for any mount failure were destroyed by the
/// restart the user performed to try again. On os_log they survive in the
/// unified log and can be pulled after the fact with:
///
///     log show --last 1h --predicate 'subsystem == "com.blainemiller.ReSpace" AND category == "FSKit"'
enum FSKitLog {
    private static let log = OSLog(subsystem: "com.blainemiller.ReSpace", category: "FSKit")

    /// Deliberately `.default`, not `.info`. `.info` is memory-only — it is
    /// dropped within minutes and needs `log show --info` to appear at all,
    /// which defeats the point of moving off stderr. Mount events are rare and
    /// worth persisting.
    static func info(_ message: String) {
        os_log("%{public}@", log: log, type: .default, message)
    }

    static func error(_ message: String) {
        os_log("%{public}@", log: log, type: .error, message)
    }
}

@MainActor
final class FSKitMountManager: ObservableObject {
    static let shared = FSKitMountManager()

    /// FSShortName advertised by the EnterSpaceFSKit module's Info.plist
    /// (EXAppExtensionAttributes → FSShortName). Must match `-t <fsName>` passed
    /// to `mount -F`. Rename in both places together if you change it. The
    /// isolated test variant's module is re-identified by
    /// Scripts/build-fskit-test-variant.sh, and this follows it.
    #if ES_FSKIT_TEST
    nonisolated static let fsShortName = "EnterSpaceFSKitTestshortname"
    #else
    nonisolated static let fsShortName = "EnterSpaceFSKitshortname"
    #endif
    /// Display name of the aggregate FSKit volume — and, because fskitd mounts
    /// under `/Volumes/<name>`, its mount point. The test variant uses its own
    /// name so that production and the variant can be mounted on one machine
    /// without either adopting, sweeping or unmounting the other; the module
    /// advertises the same name (`EnterSpaceFSKitIdentity.volumeName`).
    #if ES_FSKIT_TEST
    nonisolated static let volumeName = "Enter Space FSKit Test"
    #else
    nonisolated static let volumeName = "Enter Space"
    #endif
    /// Where the test variant's volume lands, as seen from EITHER build.
    nonisolated static let testVariantVolumeRoot = "/Volumes/Enter Space FSKit Test"

    /// The opaque resource URL handed to `FSClient.mountSingleVolume` (and,
    /// below macOS 27, to the helper's `mount -F`).
    ///
    /// It carries no address — the module reads the live bridge address out of
    /// the App Group — so its one job is to IDENTIFY the resource to fskitd.
    /// And fskitd keys its resource records by exactly this URL: a second load
    /// of a URL whose volume is already up is refused with EBUSY before any
    /// module is consulted. Measured 2026-09-02 with the production volume
    /// mounted, from fskitd's own log:
    ///
    ///     -[fskitdXPCServer canStartTask:resource:]: Can't start new task,
    ///         resource state is 5
    ///     mountSingleVolumeForResource:… Failed to load resource:
    ///         Error Domain=NSPOSIXErrorDomain Code=16
    ///
    /// So the test variant presents its own URL, or it can never mount beside
    /// the real volume. Same `enterspace` scheme — that is what the module's
    /// FSSupportedSchemes admits (the appex is not touched, so its consent
    /// survives) — and the module ignores the opaque part.
    #if ES_FSKIT_TEST
    nonisolated static let resourceString = "enterspace:bridge-fskittest"
    #else
    nonisolated static let resourceString = "enterspace:bridge"
    #endif

    nonisolated private static func isTestVariantVolumePath(_ mountedOn: String) -> Bool {
        mountedOn == testVariantVolumeRoot || mountedOn.hasPrefix(testVariantVolumeRoot + " ")
    }

    /// Whether a mount-table entry is THIS build's FSKit volume.
    ///
    /// `fsType` is `f_fstypename`, which fskitd derives from the module bundle
    /// ("EnterSpaceFSKit" for the production module); the helper's `mount -F
    /// -t` spelling is the FSShortName. `mountedOn` is `f_mntonname`. Every
    /// sweep of the mount table — stale-volume recovery at launch and the
    /// unmount-everything pass at exit — goes through this, so a production
    /// build never touches the variant's volume and the variant never touches
    /// production's, which is what lets the FSKit suite run on a machine whose
    /// real volume is mounted.
    nonisolated static func isOurVolume(fsType: String, mountedOn: String) -> Bool {
        #if ES_FSKIT_TEST
        return isTestVariantVolumePath(mountedOn)
        #else
        guard fsType == fsShortName || fsType.hasPrefix("EnterSpaceFSKit") else { return false }
        return !isTestVariantVolumePath(mountedOn)
        #endif
    }

    /// The message shown when no route produced a mount.
    ///
    /// On the app-direct route the helper is not part of the story — telling a
    /// macOS 27 user to check "that the EnterSpaceMount helper is running"
    /// sends them to install something that would not be consulted anyway —
    /// so the message carries the direct attempt's own reason instead.
    nonisolated static func mountFailureMessage(route: ESMountRoute, directNote: String?) -> String {
        var message = "Mount failed. Check that the EnterSpaceFSKit extension is enabled "
            + "(System Settings → General → Login Items & Extensions → File System Extensions)"
        switch route {
        case .appDirect:
            if let directNote {
                message += ". App-direct mounting reported: \(directNote)"
            } else {
                message += "."
            }
        case .helper:
            message += ", and that the EnterSpaceMount helper is installed and running."
        }
        return message
    }
    /// App-group key the EnterSpaceFSKit extension reads to find the bridge.
    static let bridgeAddrKey = "fskitBridgeAddr"

    @Published private(set) var mountedRemotes: [String] = []
    @Published private(set) var mountPath: String?
    @Published private(set) var isReconciling = false
    /// Last `mount -F` failure output (e.g. extension not enabled). nil when mounted.
    @Published private(set) var lastError: String?

    private var bridgeAddr: String?
    private var reconcileTask: Task<Void, Never>?
    /// A reconcile requested while one was running; see `reconcile(force:)`.
    private var queuedReconcile: (pending: Bool, force: Bool)?
    /// True from `reconcile(force:)` until its Task, and any queued rerun, has returned.
    private var reconcileLoopActive = false
    /// True when the current mount was made by the app itself via the macOS 27
    /// FSClient API rather than by the EnterSpaceMount helper. Determines which
    /// unmount route teardown() takes.
    private var usedDirectMount = false

    /// Volumes found in the mount table at launch that belong to us but that no
    /// live process owns — i.e. survivors of a crash or force-quit.
    ///
    /// Held statically because `clearStaleBridgeStateAtLaunch()` runs before the
    /// shared instance is necessarily in use. Consulted by `mount()`, which
    /// refuses to stack a new volume on top of a stale one: doing so is what
    /// escalates a recoverable `ESTALE` mount into a machine-wide wedge.
    static var staleMountsAtLaunch: [String] = []

    /// The bridge address THIS process published, while it is still live.
    ///
    /// Exists so `clearStaleBridgeStateAtLaunch()` can tell "an address left by
    /// a previous process" from "the address of the bridge currently serving a
    /// mounted volume". Without that distinction it cannot tell them apart, and
    /// it guessed wrong — see that function.
    private static var publishedBridgeAddress: String?

    /// Whether the launch-time stale-state sweep has already run in this process.
    private static var didClearStaleBridgeState = false

    #if os(macOS)
    /// Workspace notifications for user eject / external unmount of our volume.
    private var volumeObservers: [NSObjectProtocol] = []
    /// Debounced remount after an external unmount (coalesces burst notifications).
    private var externalUnmountRemountTask: Task<Void, Never>?
    /// Poll backup — FSKit unmounts do not always post NSWorkspace notifications.
    private var volumePresenceTimer: Timer?
    /// Expected path while we believe the volume is mounted (`/Volumes/Enter Space`).
    private var trackedVolumePath: String { "/Volumes/\(Self.volumeName)" }
    #endif

    private init() {
        #if os(macOS)
        startVolumePresenceWatch()
        NotificationCenter.default.addObserver(
            forName: RcloneManager.remoteConfigDidChangeNotification, object: nil, queue: .main
        ) { [weak self] note in
            guard let name = note.object as? String else { return }
            Task { @MainActor [weak self] in self?.remoteConfigDidChange(name) }
        }
        #endif
    }

    #if os(macOS)
    /// Rebuilds a live remote's VFS after its configuration changed.
    ///
    /// The bridge builds each remote's `fs.Fs` once, when the remote is added
    /// (`RcloneStartVFSBridge` → `fs.NewFs`), and `AddRemote` is a no-op for a
    /// remote already present. So editing a remote that is part of the
    /// volume — its host, its credentials, an option — changed the config on
    /// disk and nothing else: the volume kept serving through the old `Fs`
    /// until the next bridge restart. Measured 2026-10-23: FORTRESS's host
    /// changed from the NAS's Tailscale address to its LAN address, and every
    /// connection the volume made afterwards still went to the old one.
    ///
    /// The bridge rebuilds the remote in place (`RcloneRefreshVFSBridgeRemote`):
    /// a fresh `fs.NewFs` reads the config as it is now, the new VFS is swapped
    /// in under the ids the module already holds, and only then are the old
    /// VFS's handles closed and its pending uploads flushed. Files open on that
    /// remote see their handles close; the rest of the volume is untouched, and
    /// nothing under the remote is ever absent. An edit flow saves in more than
    /// one step (update, then cleared keys), so the rebuild waits out a short
    /// quiet period and runs once per burst.
    private var pendingRemoteRefresh: [String: Task<Void, Never>] = [:]

    func remoteConfigDidChange(_ name: String) {
        guard bridgeAddr != nil, mountedRemotes.contains(name) else { return }
        pendingRemoteRefresh[name]?.cancel()
        pendingRemoteRefresh[name] = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            guard !Task.isCancelled, let self else { return }
            self.pendingRemoteRefresh[name] = nil
            guard self.bridgeAddr != nil, self.mountedRemotes.contains(name) else { return }
            FSKitLog.error("remote \(name) config changed — rebuilding it in the live volume")
            // In place, under the same ids: the bridge builds the new VFS
            // first and swaps it in, so nothing under the remote is ever
            // absent. Removing and re-adding left a window in which every
            // lookup under the remote answered not-found, and the kernel
            // kept those answers until the volume was remounted (2026-10-23
            // 11:48, after a chunk_size edit on FORTRESS).
            let failure: String? = await Task.detached(priority: .userInitiated) {
                FSKitStreamingWrites.pushToBridge(for: name)
                FSKitInPlaceEdits.pushToBridge(for: name)
                let refreshed = RcloneRefreshVFSBridgeRemote(name)
                if refreshed.hasPrefix("error:") { return "refresh: \(refreshed)" }
                return nil
            }.value
            if let failure {
                FSKitLog.error("remote \(name) could not be rebuilt in place (\(failure)) — reconciling")
                self.reconcile(force: true)
            } else {
                FSKitLog.error("remote \(name) rebuilt in the live volume with its current config")
            }
        }
    }
    #endif

    // No deinit cleanup: this is a process-lifetime singleton (`shared`).
    // Workspace observers and the poll timer live until exit.

    var isMounted: Bool { mountPath != nil }

    /// Remotes that should be surfaced via FSKit now: configured `.fskit`/`.both`,
    /// minus hidden ones and serve combine remotes, and (for device-scoped remotes)
    /// only those on this device.
    static func desiredFSKitRemotes() -> [String] {
        let hidden = SharedData.hiddenRemoteNames
        let disabled = SharedData.filesystemDisabledRemoteNames
        return SharedData.remotesWithFSKitEnabled.filter { name in
            if name.isEmpty { return false }
            if name.hasPrefix(".enter-space-serve-") { return false }
            if hidden.contains(name) { return false }
            // A locked remote leaves the volume, once nothing written to it is
            // still waiting to upload: taking it out earlier would give up on
            // a save the volume already accepted.
            if ESLockdown.isLocked(name), !hasPendingUploads(name) { return false }
            // Without a plan the volume holds the one free location.
            if FreeAccess.isLocked(name), !hasPendingUploads(name) { return false }
            // The provider icon is the master switch: off means the remote does
            // not surface as a filesystem at all, whatever its integration mode
            // says. Without this the icon only ever governed the File Provider,
            // so switching off a `.both` remote left it mounted in the FSKit
            // volume and the toggle looked like it had done nothing.
            if disabled.contains(name) { return false }
            if DeviceIdentifier.isDeviceSpecificRemote(name),
               !DeviceIdentifier.shared.belongsToThisDevice(name) {
                return false
            }
            return true
        }
    }

    /// Whether the volume still has writes to `remoteName` waiting to upload.
    static func hasPendingUploads(_ remoteName: String) -> Bool {
        #if canImport(Rclone)
        guard let data = RcloneVFSBridgeUploadStatus().data(using: .utf8),
              let status = try? JSONDecoder().decode(UploadQueueStatus.self, from: data) else { return false }
        return status.remotes.contains { $0.remote == remoteName && $0.queuedFiles + $0.uploadingFiles > 0 }
        #else
        return false
        #endif
    }

    /// Re-open the security-scoped bookmark behind a local alias remote, if it
    /// has one. Mirrors `ScheduledSyncManager.ensureLocalAliasAccess` — the
    /// 5.7.6 EPERM fix — which was only ever wired into the sync executor.
    ///
    /// Deliberately does not throw: a mount serving several remotes should not
    /// be abandoned because one alias is on a disconnected external drive. The
    /// failure is logged and that remote's writes will fail individually, which
    /// is the pre-existing behaviour for everything except scheduled syncs.
    static func ensureAliasAccessIfNeeded(remoteName: String) {
        guard DeviceIdentifier.shared.belongsToThisDevice(remoteName),
              let bookmarkName = DeviceIdentifier.shared.removePrefix(from: remoteName),
              BookmarkManager.shared.hasBookmark(named: bookmarkName) else {
            // Not a bookmark-backed local alias — nothing to enforce. Covers
            // cloud remotes and alias remotes inside our own App Group
            // container, which a sandboxed process reaches without a bookmark.
            return
        }
        if BookmarkManager.shared.ensureAccess(bookmarkNamed: bookmarkName) == nil {
            FSKitLog.error("could not open security scope for alias remote '\(remoteName)' — writes through the mount will fail with EPERM until the folder is re-added under Local Folders")
        }
    }

    /// Open the folder scope every desired remote depends on, following each
    /// one's alias/crypt chain.
    ///
    /// `ensureAliasAccessIfNeeded` only recognises the Local Folder alias
    /// ITSELF. A crypt over a Local Folder (`crypt → __device_<id>__Folder →
    /// /path`) is a different remote whose bookmark lives two hops down, and a
    /// crypt over a bare path names no alias at all — so for the remotes that
    /// are the whole point of moving local folders to FSKit, nothing was
    /// re-opened. Walks rclone's decrypted config; if it cannot be read, falls
    /// back to the per-name check.
    static func ensureLocalAccess(for desired: [String]) async {
        guard let remotes = await SharedData.decryptedRemoteSections(timeout: 10) else {
            FSKitLog.error("reconcile: config/dump unavailable — local access checked by name only")
            for remote in desired { ensureAliasAccessIfNeeded(remoteName: remote) }
            return
        }
        var seen = Set<String>()
        for remote in desired {
            let chain = SharedData.localChain(of: remote, in: remotes)
            for name in chain.remotes where seen.insert(name).inserted {
                ensureAliasAccessIfNeeded(remoteName: name)
            }
            guard let path = chain.localPath else { continue }
            if let bookmark = BookmarkManager.shared.bookmarkName(coveringPath: path),
               seen.insert("bookmark:" + bookmark).inserted,
               BookmarkManager.shared.ensureAccess(bookmarkNamed: bookmark) == nil {
                FSKitLog.error("could not open security scope for the folder behind '\(remote)' — the mount will fail with EPERM until the folder is re-added under Local Folders")
            }
        }
    }

    /// Foreign module paths already reported this launch.
    private var reportedForeignModules: Set<String> = []

    /// Tell the user when another copy of Enter Space on disk registers our
    /// file system extension.
    ///
    /// fskitd launches the module by bundle id and chooses among registrations
    /// itself, so a parked or older copy of the app can serve this volume with
    /// its own (older) module code — no remote display names, old bugs — and the
    /// app cannot unregister it from inside the sandbox. Naming the path is the
    /// one thing that lets the user fix it. Once per path per launch.
    private func warnAboutForeignModuleCopies() async {
        let foreign = await FSKitDirectMount.foreignModuleCopies()
            .filter { !reportedForeignModules.contains($0.path) }
        guard !foreign.isEmpty else { return }
        for url in foreign { reportedForeignModules.insert(url.path) }
        let apps = foreign.map { url -> String in
            // …/Foo.app/Contents/Extensions/EnterSpaceFSKit.appex → …/Foo.app
            var app = url
            while app.pathExtension != "app", app.pathComponents.count > 1 {
                app.deleteLastPathComponent()
            }
            return app.pathExtension == "app" ? app.path : url.path
        }
        let message = "Another copy of Enter Space is registered as the file system extension "
            + "for the Enter Space volume, so macOS may run its older code instead of this "
            + "version's: \(apps.joined(separator: ", ")). Move that copy to the Trash, then "
            + "quit and reopen Enter Space."
        FSKitLog.error("reconcile: foreign FSKit module registration(s): "
            + foreign.map(\.path).joined(separator: ", "))
        let content = UNMutableNotificationContent()
        content.title = "Enter Space"
        content.body = message
        let request = UNNotificationRequest(
            identifier: "fskit-foreign-module", content: content, trigger: nil)
        try? await UNUserNotificationCenter.current().add(request)
    }

    /// Recompute the FSKit volume from current per-remote settings. Coalesces calls.
    func reconcile(force: Bool = false) {
        // ONE reconcile at a time. The old shape cancelled the previous Task
        // and started another, but performReconcile never checks for
        // cancellation at its awaits, so the two ran concurrently: on
        // 2026-10-23 01:58:53 a reconcile for 11 remotes and one for 12 (the
        // reconcile flap) each started a bridge, the second's start replaced
        // the port the first had just published, the module's connect to that
        // port was refused, and the adoption probe that ran in between judged a
        // live volume dead. A reconcile that arrives while one is running is
        // queued instead and runs once the running one returns, with the
        // desired set it computes then; several arrivals collapse into one.
        //
        // `reconcileLoopActive`, not `isReconciling`, is the gate: it is set
        // here, synchronously, before the Task exists, so a second call that
        // lands between creating the Task and its first line still queues.
        if reconcileLoopActive {
            queuedReconcile = (pending: true, force: (queuedReconcile?.force ?? false) || force)
            FSKitLog.error("reconcile: one is already running — queued another (force=\(force))")
            return
        }
        reconcileLoopActive = true
        reconcileTask = Task { [weak self] in
            defer { self?.reconcileLoopActive = false }
            var force = force
            while let self {
                await self.performReconcile(force: force)
                guard let queued = self.queuedReconcile, queued.pending else { break }
                self.queuedReconcile = nil
                force = queued.force
                FSKitLog.error("reconcile: running the queued reconcile (force=\(force))")
            }
        }
    }

    private func performReconcile(force: Bool) async {
        isReconciling = true
        defer { isReconciling = false }

        // Every step from here to the mount call used to be silent, so a
        // reconcile that returned early or stalled was indistinguishable from one
        // that mounted — the log showed "reconcile returned" and then nothing.
        // Measured across nine launches: nine reached here, only four ever
        // reached the mount call, and there was no way to tell where the other
        // five went. Logged at .error because .info is not persisted.
        let desired = Self.desiredFSKitRemotes()
        FSKitLog.error("reconcile: begin, force=\(force), desired=[\(desired.joined(separator: ","))]")
        guard !desired.isEmpty else {
            FSKitLog.error("reconcile: no remotes want FSKit — tearing down and stopping")
            await teardown()
            return
        }
        // In-memory "already mounted" is not enough: the user (or diskutil) can
        // eject `/Volumes/Enter Space` without us hearing about it. Re-check the
        // live mount table (MNT_NOWAIT — safe even against a wedged volume).
        if !force, mountPath != nil, mountedRemotes == desired {
            #if os(macOS)
            let path = mountPath!
            if FSKitDirectMount.isInMountTable(path) {
                return
            }
            FSKitLog.error(
                "reconcile: in-memory mount at \(path) but volume is gone from the mount table "
                + "— treating as external unmount and remounting")
            noteExternalUnmount(path: path, scheduleRemount: false)
            #else
            return
            #endif
        }

        // Security-scoped access for bookmark-backed local alias remotes.
        //
        // rclone runs in-process, so a `type = alias` remote pointing at a
        // user-chosen folder can only be written if that folder's
        // security-scoped bookmark is currently open. Two mechanisms exist for
        // that and NEITHER was reachable from here: the per-operation bracket
        // in RemoteFiles covers listing/search only, and the 5.7.6 fix
        // (ScheduledSyncManager.ensureLocalAliasAccess) is a pre-flight wired
        // solely into the sync executor. The FSKit bridge bypasses the rclone
        // RC layer entirely, so it inherited neither.
        //
        // That left FSKit-mounted alias remotes depending on
        // BookmarkManager.startAccessingAllBookmarks(), a fire-once,
        // best-effort grant at launch that SILENTLY SKIPS any bookmark which
        // fails to resolve or times out, with no retry for the process
        // lifetime. Those are exactly the bookmarks 5.7.6 was written for, and
        // for them every write through the mount fails with EPERM.
        //
        // Re-acquire before mounting. Alias remotes inside our own App Group
        // container need no bookmark at all and are unaffected.
        //
        // Follows each remote's alias/crypt chain: a crypt over a Local Folder
        // depends on the folder's bookmark two hops down.
        await FSKitMountManager.ensureLocalAccess(for: desired)
        FSKitLog.error("reconcile: alias access done, starting bridge for \(desired.count) remote(s)…")

        #if canImport(Rclone)
        // ORDER MATTERS: unmount BEFORE stopping the bridge.
        //
        // A mounted FSKit volume whose backing bridge has gone away is not
        // merely broken — it wedges the *global* mount table. Every process
        // that calls getmntinfo(3) (i.e. `mount`, `diskutil`, Finder, and this
        // app's own volume enumeration) blocks indefinitely on the dead
        // volume's statfs, and the only recovery is killing the FSKit module
        // process. This used to call RcloneStopVFSBridge() first, which
        // manufactured exactly that state on every single reconcile: the
        // volume from the previous pass stayed mounted while its server was
        // torn out from under it.
        //
        // Tearing the mount down first means the window where a mount exists
        // without a server is closed.
        // Can the remote set be edited in place, leaving the volume mounted?
        //
        // Only when a volume is already up and serving the bridge we published.
        // Everything else — first mount, a bridge that never started, a volume
        // that vanished from the mount table — needs the full path below.
        // FSKit volumes are a macOS-only concept here, and isInMountTable lives
        // behind the same guard as the rest of FSKitDirectMount.
        #if os(macOS)
        let liveEdit = mountPath != nil
            && bridgeAddr != nil
            && FSKitDirectMount.isInMountTable(mountPath!)
        #else
        let liveEdit = false
        #endif

        if mountPath != nil, !liveEdit {
            await teardown(stopBridge: false)
        }

        // Bring the bridge to exactly the desired set.
        //
        // On a live volume this is a DIFF: add what is newly wanted, remove what
        // no longer is, and leave every unchanged remote alone. Toggling one
        // remote used to stop the bridge outright and start every desired remote
        // again, which took every OTHER remote's VFS and cache down with it and
        // put each survivor through a fresh fs.NewFs — an auth refresh and a
        // root listing, over the network — before the volume could come back.
        // The volume was unmounted for all of it, so every open file died and
        // anything sitting inside the mount broke, to withdraw one unrelated
        // remote.
        //
        // These gomobile entry points are synchronous and can block for a long
        // time: RcloneStartVFSBridge calls fs.NewFs(), which for a cloud remote
        // performs network I/O (auth refresh, a root listing) before returning.
        // On a local alias that is instant, which is why this never looked like
        // a problem in testing — but this type is @MainActor, so on a real
        // remote it froze the menu bar app for the duration. Run the blocking
        // section off the main actor and only hop back with the result.
        let current = mountedRemotes
        let startResult: (addr: String?, failures: [String]) = await Task.detached(priority: .userInitiated) {
            var addr: String?
            var failures: [String] = []

            if liveEdit {
                for remote in current where !desired.contains(remote) {
                    let result = RcloneRemoveVFSBridgeRemote(remote)
                    if result.hasPrefix("error:") {
                        failures.append("\(remote) (remove): \(result)")
                    }
                }
            } else {
                RcloneStopVFSBridge()
            }

            // AddRemote is a no-op for a remote already present, so the unchanged
            // ones cost nothing here and keep their VFS, cache and open handles.
            for remote in desired {
                FSKitStreamingWrites.pushToBridge(for: remote)
                FSKitInPlaceEdits.pushToBridge(for: remote)
                let result = RcloneStartVFSBridge(remote, 0)
                if result.hasPrefix("error:") {
                    failures.append("\(remote): \(result)")
                    continue
                }
                // Take the first remote that actually STARTED, not the first in
                // the list. Every successful call returns the same listener
                // address (one vfsbridge server holds a map of VFSes), but the
                // old `i == 0` form left addr nil whenever the first remote
                // failed — so one unreachable cloud remote suppressed the mount
                // for every healthy remote behind it, reported only as the
                // generic "bridge failed to start".
                if addr == nil { addr = result }
            }
            return (addr, failures)
        }.value

        // A live edit is already finished: the volume never went away, the
        // address has not changed, and the root's directory verifier moved with
        // the bridge's remote-set generation so the new listing is visible.
        if liveEdit, let addr = startResult.addr, !addr.isEmpty, startResult.failures.isEmpty {
            mountedRemotes = desired
            lastError = nil
            #if os(macOS)
            // Nudge Finder. NOT sufficient on its own — measured.
            //
            // The volume is correct the instant the bridge edit lands: readdir(2)
            // reflects it, so `ls` is right immediately. Finder is not reading it.
            // It refreshes a directory when something tells it to — FSEvents for
            // local volumes, or a kqueue NOTE_WRITE on the directory vnode — and
            // adding or removing a remote produces NEITHER, because the change
            // happens inside the bridge and never passes through a kernel VNOP on
            // the root.
            //
            // The root's FSDirectoryVerifier moving is not a substitute either:
            // FSKit only compares it when RESUMING a paged enumeration, so it can
            // detect a listing that changed underneath an in-progress read but
            // cannot ask anyone to start one.
            //
            // This posts FNNotifyByPath, which was tried alone first and did not
            // move Finder (2026-07-31: re-added remote visible to `ls`, absent in
            // Finder). What the root actually lacked was an mtime worth polling —
            // it reported time.Now() on every getattr, so it looked modified
            // always, which is as useless as never. That is fixed in the bridge;
            // this stays as the cheap push half of the same signal.
            if let path = mountPath {
                NSWorkspace.shared.noteFileSystemChanged(path)
            }
            #endif
            FSKitLog.error(
                "reconcile: edited the live volume in place — now serving "
                + "[\(desired.joined(separator: ","))], no remount")
            return
        }
        if liveEdit {
            // The in-place edit did not fully take. Fall back to the full path
            // rather than leaving the volume half-changed: the bridge may now
            // hold a set that matches neither what was mounted nor what is
            // wanted.
            for failure in startResult.failures {
                FSKitLog.error("live edit failed for \(failure)")
            }
            FSKitLog.error("reconcile: live edit incomplete — falling back to a full remount")
            await teardown(stopBridge: true)
            return await performReconcile(force: true)
        }

        FSKitLog.error("reconcile: bridge start returned addr=\(startResult.addr ?? "nil") failures=\(startResult.failures.count)")
        for failure in startResult.failures {
            FSKitLog.error("bridge add failed for \(failure)")
        }
        guard let bridgeAddr = startResult.addr, !bridgeAddr.isEmpty else {
            FSKitLog.error("bridge failed to start")
            await teardown()
            return
        }
        self.bridgeAddr = bridgeAddr
        Self.publishedBridgeAddress = bridgeAddr
        SharedData.defaultsGroup?.set(bridgeAddr, forKey: Self.bridgeAddrKey)
        SharedData.defaultsGroup?.synchronize()

        // ALSO publish the address as a plain file in the App Group container.
        //
        // The UserDefaults write above is not readable by the FSKit module.
        // cfprefsd refuses the suite inside an FSKit module extension —
        // "Using kCFPreferencesAnyUser with a container is only allowed for
        // System Containers, detaching from cfprefsd" — so BridgeClient found
        // no address and loadResource failed before opening a socket. Reading
        // a file from the group container works fine there (the container
        // lookup itself succeeds), so this file is the reliable channel.
        // Keep both writes: the defaults key is still used by the app itself.
        // The bridge's secret goes into the same container; the module cannot
        // talk to the bridge without it.
        Self.publishBridgeFiles(address: bridgeAddr)

        // Mount. ONE route, decided by `ESMountRoute`, not a preference order:
        //
        //  • macOS 27+: FSClient.mountSingleVolume — the app mounts its own
        //    bundled FSKit extension directly. The helper is not launched, not
        //    pinged and not fallen back to. If the direct mount fails — the
        //    module disabled in System Settings, the entitlement missing from
        //    this build — that failure is the answer, with its reason.
        //  • macOS 26 and earlier: the unsandboxed EnterSpaceMount helper
        //    running `mount -F`, which is how this has always worked there.
        //
        // The old shape tried app-direct and then "used the helper" on any
        // non-success. The helper is an optional download most users do not
        // have, so that fallback was a silent non-mount for them, and for the
        // few who had it, a way for a signing or consent defect to hide.
        //
        // The resource string is opaque — the extension reads the live bridge
        // address from the App Group (set just above), so no path travels here.
        // It is, however, the identity fskitd tracks the mount by: see
        // `resourceString` for why the test variant carries its own.
        let resource = Self.resourceString
        let route = ESMountRoute.route(for: .fskit)
        var path: String?
        var directNote: String?
        usedDirectMount = false

        #if os(macOS)
        // Refuse to mount over a volume left by a previous run. A stale FSKit
        // mount is recoverable while it is only ESTALE; stacking a fresh mount
        // and a second bridge on top of it is what turns it into the
        // machine-wide getmntinfo(3)/Finder wedge described in §7.1. Better to
        // fail loudly with the recovery command than to take Finder down.
        let stalePath = "/Volumes/\(Self.volumeName)"
        // A mount recorded as stale at launch is only stale while it is still
        // MOUNTED. fskitd reclaims a dead entry on its own ("Unmounting
        // /Volumes/Enter Space how 02"), minutes after this process noted it,
        // and once it has there is nothing to adopt, nothing to unmount and
        // nothing in the way of a fresh mount. Holding the launch-time verdict
        // past that point refused every reconcile until the next relaunch,
        // printing a `sudo umount -f` for a path that no longer existed
        // (2026-09-10: reclaimed 17:11:27, still refused 17:11:45 and 17:11:47).
        if Self.staleMountsAtLaunch.contains(stalePath), !FSKitDirectMount.isInMountTable(stalePath) {
            Self.staleMountsAtLaunch.removeAll { $0 == stalePath }
            FSKitLog.error("stale volume at \(stalePath) recorded at launch is no longer mounted — the system reclaimed it; mounting fresh")
        }
        if Self.staleMountsAtLaunch.contains(stalePath)
            || (!FSKitDirectMount.activeMountPaths.contains(stalePath)
                && FSKitDirectMount.isInMountTable(stalePath)) {

            // ADOPT it if it still answers.
            //
            // There is no client-side unmount in FSKit, so a volume outliving
            // the app that mounted it is NORMAL, not a fault — and its module
            // process outlives the app too, for as long as RunningBoard keeps
            // the idle extension around. While that module is up the volume is
            // perfectly good: it re-reads the published bridge address on its
            // next operation, so all this process has to do is publish one and
            // claim the mount. Treating that as garbage is what made every
            // restart demand `sudo umount -f` for a volume that was still
            // working.
            //
            // The probe is statfs(2), the one call the sandbox lets this app
            // make against the volume that still round-trips to the module —
            // see `isMountResponsive`. Until 2026-10-23 it was opendir, which
            // the sandbox refuses, so this branch had never once been taken on
            // a production build.
            if FSKitDirectMount.isMountResponsive(stalePath) {
                self.bridgeAddr = bridgeAddr
                mountPath = stalePath
                mountedRemotes = desired
                usedDirectMount = false   // we did not mount it; we cannot revoke it
                lastError = nil
                Self.staleMountsAtLaunch.removeAll { $0 == stalePath }
                FSKitLog.error(
                    "adopted the existing volume at \(stalePath) — its module is still live, "
                    + "so republishing the bridge address is all it needed; no remount")
                return
            }

            // Unresponsive: statfs(2) did not come back within the probe's
            // budget on any attempt. Either the module has been reclaimed
            // (every app UPDATE does this — the new build replaces the appex
            // and the old module dies under the live volume) and nothing can
            // revive it, or the module is alive but wedged. Ask DiskArbitration
            // for a forced unmount and let the mount table judge the result.
            // Honest expectation: from this sandboxed process DADiskUnmount is
            // refused with kDAReturnNotPrivileged (0xf8da0009) on every attempt
            // on record, so what clears this state in practice is the user's
            // `diskutil unmount force`, which diskarbitrationd allows from a
            // shell without a password. The next reconcile probes again, so a
            // volume that was merely slow is adopted then rather than written
            // off.
            FSKitLog.error(
                "stale volume at \(stalePath) did not answer statfs within the probe budget — "
                + "asking DiskArbitration to force-unmount it (expected to be refused as "
                + "not privileged from the sandbox; the next reconcile probes again)")
            _ = await FSKitDirectMount.unmountAsync(mountPath: stalePath, timeout: 5)
            var cleared = false
            for _ in 0..<20 where !cleared {
                cleared = !FSKitDirectMount.isInMountTable(stalePath)
                if !cleared { try? await Task.sleep(nanoseconds: 250_000_000) }
            }
            if cleared {
                Self.staleMountsAtLaunch.removeAll { $0 == stalePath }
                FSKitLog.error("stale volume at \(stalePath) cleared by DiskArbitration — mounting fresh")
            } else {
                let msg = "A previous Enter Space volume at \(stalePath) is not answering (its file "
                    + "system extension is usually gone after an app update) and could not be cleared "
                    + "automatically. Enter Space keeps checking; if it stays this way, clear it "
                    + "with:  diskutil unmount force \"\(stalePath)\"  — then Enter Space "
                    + "mounts again on its own."
                lastError = msg
                FSKitLog.error(msg)
                return
            }
        }

        #endif

        switch route {
        case .appDirect:
            // The last silent boundary: if mountSingleVolume never calls back,
            // this line is the last one written and the absence of a result is
            // itself the finding.
            await warnAboutForeignModuleCopies()
            FSKitLog.error("reconcile: route=app-direct — calling FSClient.mountSingleVolume…")
            switch await FSKitDirectMount.mount(resource: resource) {
            case .mounted(let p):
                path = p
                usedDirectMount = true
                FSKitLog.info("app-direct mount succeeded at \(p)")
            case .unavailable(let why):
                directNote = why
                FSKitLog.error(
                    "app-direct mount unavailable (\(why)) — no fallback: the helper is not a "
                    + "route for the FSKit volume on this macOS")
            case .failed(let why):
                directNote = why
                FSKitLog.error(
                    "app-direct mount failed (\(why)) — no fallback: the helper is not a "
                    + "route for the FSKit volume on this macOS")
            }
        case .helper:
            FSKitLog.error("reconcile: route=helper — asking EnterSpaceMount to mount -F…")
            path = await ServeManager.shared.mountFSKit(
                name: Self.volumeName,
                fsName: Self.fsShortName,
                bridgeAddr: resource,
                forceRemount: true
            )
        }
        mountedRemotes = desired
        mountPath = path
        if let path {
            lastError = nil
            FSKitLog.info("mounted at \(path) via \(route == .appDirect ? "app-direct" : "helper")")
        } else {
            let message = Self.mountFailureMessage(route: route, directNote: directNote)
            lastError = message
            FSKitLog.error("mount returned no path: \(message)")
        }
        #else
        FSKitLog.error("Rclone framework not available — cannot start bridge")
        #endif
    }

    /// Unmount and (by default) stop the bridge.
    ///
    /// `stopBridge: false` is used by `performReconcile`, which unmounts first
    /// and then restarts the bridge itself — see the ordering note there.
    private func teardown(stopBridge: Bool = true) async {
        if let path = mountPath {
            // ORDERING IS LOAD-BEARING — the volume must come down BEFORE the
            // bridge stops (see `stopBridge` below).
            //
            // An app-direct volume is torn down by revoking the FSResource we
            // handed to `mountSingleVolume`; FSKit then drives unmount →
            // deactivate on our module, and the module answers those by talking
            // to the rclone VFS bridge. Stop the bridge first and those callbacks
            // cannot complete, which strands LiveFS in its "retrying lookup"
            // loop — the machine-wide wedge from §7.1.
            //
            // `unmount(2)` is NOT the route here: fskitd mounts as root, so the
            // mount's f_owner is 0 and the kernel refuses an unmount from our
            // uid. See FSKitDirectMount.unmount.
            switch ESMountRoute.route(for: .fskit) {
            case .appDirect:
                // A volume we mounted: revoke, then DiskArbitration. A volume we
                // ADOPTED from a previous process (nothing to revoke):
                // DiskArbitration, then unmount(2). The helper is not a route on
                // this macOS and is not contacted for the unmount either.
                let unmounted = await FSKitDirectMount.unmountAsync(mountPath: path)
                if !unmounted {
                    FSKitLog.error(
                        "app-direct teardown of \(path) was not confirmed — the next launch "
                        + "adopts it while its module is alive, or reports the recovery command")
                }
            case .helper:
                await ServeManager.shared.unmountFSKit(mountPath: path)
            }
            FSKitDirectMount.forgetMount(path: path)
        }
        usedDirectMount = false
        mountPath = nil
        if stopBridge {
            #if canImport(Rclone)
            await Task.detached(priority: .userInitiated) { RcloneStopVFSBridge() }.value
            #endif
            Self.clearPublishedBridgeAddress()
        }
        bridgeAddr = nil
        mountedRemotes = []
        mountPath = nil
        lastError = nil
    }

    #if os(macOS)
    // MARK: - External unmount → auto remount

    /// Watch for the user (or another tool) ejecting our FSKit volume, then
    /// remount when remotes still want FSKit.
    ///
    /// Why both notifications *and* a timer:
    /// - `NSWorkspace.didUnmountNotification` is the right signal for Finder eject
    ///   and most `diskutil` paths.
    /// - App-direct FSKit volumes have been observed to leave the mount table
    ///   *without* posting that notification (and our in-memory `mountPath` then
    ///   lies forever — see the early-out fix in `performReconcile`).
    /// The timer is cheap (MNT_NOWAIT getmntinfo) and only acts when we think we
    /// are mounted but the table says otherwise.
    private func startVolumePresenceWatch() {
        let center = NSWorkspace.shared.notificationCenter
        let unmount = center.addObserver(
            forName: NSWorkspace.didUnmountNotification,
            object: nil,
            queue: .main
        ) { [weak self] note in
            Task { @MainActor in
                self?.handleWorkspaceVolumeNotification(note, kind: .unmount)
            }
        }
        let mount = center.addObserver(
            forName: NSWorkspace.didMountNotification,
            object: nil,
            queue: .main
        ) { [weak self] note in
            Task { @MainActor in
                self?.handleWorkspaceVolumeNotification(note, kind: .mount)
            }
        }
        volumeObservers = [unmount, mount]

        // 3s is plenty: user eject is rare and remount can wait a beat. Avoid
        // sub-second polling of getmntinfo on the main run loop.
        let timer = Timer.scheduledTimer(withTimeInterval: 3.0, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.pollVolumePresence()
            }
        }
        timer.tolerance = 1.0
        RunLoop.main.add(timer, forMode: .common)
        volumePresenceTimer = timer
    }

    private func stopVolumePresenceWatch() {
        let center = NSWorkspace.shared.notificationCenter
        for obs in volumeObservers {
            center.removeObserver(obs)
        }
        volumeObservers = []
        volumePresenceTimer?.invalidate()
        volumePresenceTimer = nil
        externalUnmountRemountTask?.cancel()
        externalUnmountRemountTask = nil
    }

    private enum VolumeNoteKind { case mount, unmount }

    private func handleWorkspaceVolumeNotification(_ note: Notification, kind: VolumeNoteKind) {
        guard let url = note.userInfo?[NSWorkspace.volumeURLUserInfoKey] as? URL else { return }
        let path = url.path
        // Standardize trailing slash / symlink differences.
        let ours = (mountPath ?? trackedVolumePath) as NSString
        let theirs = path as NSString
        guard ours.standardizingPath == theirs.standardizingPath
                || path == trackedVolumePath
                || path == mountPath else { return }

        switch kind {
        case .unmount:
            // Ignore unmounts we ourselves drive during reconcile/teardown —
            // those already continue into remount or full stop.
            guard !isReconciling else { return }
            guard mountPath != nil else { return }
            FSKitLog.error("volume watch: external unmount of \(path) — will remount if still desired")
            noteExternalUnmount(path: path, scheduleRemount: true)
        case .mount:
            // Someone remounted our path (us, or a helper). Nothing to do; next
            // reconcile will sync state if needed.
            break
        }
    }

    /// Periodic backup for unmounts that skip NSWorkspace notifications.
    private func pollVolumePresence() {
        guard !isReconciling else { return }
        guard let path = mountPath else { return }
        if FSKitDirectMount.isInMountTable(path) { return }
        FSKitLog.error(
            "volume watch: poll found \(path) missing from mount table while mountPath set "
            + "— external unmount, remounting")
        noteExternalUnmount(path: path, scheduleRemount: true)
    }

    /// Clear in-process "we are mounted" state after the volume left without us.
    ///
    /// - Parameter scheduleRemount: when true (user eject / poll), debounce and
    ///   call `reconcile(force:)`. When false, caller is already inside reconcile.
    private func noteExternalUnmount(path: String, scheduleRemount: Bool) {
        FSKitDirectMount.forgetMount(path: path)
        usedDirectMount = false
        mountPath = nil
        mountedRemotes = []
        // Keep the bridge up for a moment — remount will rebuild it to the
        // desired set. Stopping it here would open a window with no server if
        // something still held the path (should not, but fail soft).
        lastError = nil

        guard scheduleRemount else { return }
        guard !Self.desiredFSKitRemotes().isEmpty else {
            FSKitLog.info("volume watch: no remotes want FSKit after external unmount — staying unmounted")
            // No remount: drop the bridge so we do not leave a listener with no volume.
            Task { await self.teardown(stopBridge: true) }
            return
        }

        externalUnmountRemountTask?.cancel()
        externalUnmountRemountTask = Task { [weak self] in
            // Brief delay so Finder eject / umount fully leave the mount table
            // and we do not race a half-torn-down volume (stale-mount wedge risk).
            try? await Task.sleep(nanoseconds: 800_000_000)
            guard !Task.isCancelled else { return }
            guard let self else { return }
            // Still gone?
            if FSKitDirectMount.isInMountTable(self.trackedVolumePath) {
                FSKitLog.info("volume watch: path reappeared before remount — skipping")
                return
            }
            FSKitLog.error("volume watch: remounting after external unmount")
            self.reconcile(force: true)
        }
    }
    #endif

    /// Best-effort synchronous teardown for `applicationWillTerminate`, which
    /// cannot await.
    ///
    /// This is the "auto unmount on close" path. It revokes the `FSResource`
    /// backing the volume, which is what actually brings an app-direct mount
    /// down — the process is about to exit, so the bridge is still up right now
    /// and the module can still service FSKit's unmount/deactivate callbacks.
    /// Getting this right is the difference between quitting cleanly and leaving
    /// a stale volume that hangs Finder.
    ///
    /// Note the deliberately short timeout. `applicationWillTerminate` has only a
    /// few seconds before the system force-kills us, and being force-killed here
    /// produces precisely the stale mount we are trying to prevent — so it is
    /// better to give up early and log than to wait the full interactive budget.
    ///
    /// Only the app-direct route can be handled here — a helper-mounted volume
    /// needs an async round trip to the helper, and the helper survives us and
    /// can still be asked to clean up on the next launch.
    /// Total wall-clock budget for exit teardown.
    ///
    /// A quit Apple Event gives an app roughly 45s before the sender gives up
    /// and reports the app as unresponsive, so the bound exists to keep the
    /// quit answerable — a volume whose module has ALREADY died may never leave
    /// the mount table, and hanging the quit forever is worse than leaving it.
    ///
    /// **`revoke()` does not tear the volume down on macOS 27, and waiting
    /// longer does not help.** Measured 2026-07-31, and this is the clean
    /// measurement `docs/APPLE-FEEDBACK-INDEX.md` was holding out for before a
    /// fourth report:
    ///
    ///  * healthy volume — module alive, listings served milliseconds earlier
    ///  * orderly quit, `revoke()` called on a valid non-revoked `FSResource`
    ///  * budget raised from 3s to ~30s with the app kept alive throughout
    ///  * volume still mounted at the end; the only effect was a 30s hang
    ///
    /// So the earlier suspicion that 3s was simply starving an asynchronous
    /// teardown is **disproved**. Waiting is not the missing ingredient, and a
    /// long budget buys nothing but an unresponsive quit — which is worse for
    /// the user than the stranded volume it fails to prevent.
    ///
    /// Keep it short: attempt the revocation in case a future seed makes it
    /// work, then give up quickly and log the recovery command.
    ///
    /// **Now 1s, because there is nothing to wait for.** FSKit has no
    /// client-side unmount at all — `FSClient` offers `mountSingleVolume` with
    /// no counterpart, `FSVolume.Handler.unmount` is a callback INTO a module,
    /// and `revoke()` is documented only as stripping the resource's
    /// privileges. Measured at 3s, 30s and 120s: the volume never leaves the
    /// mount table. Spending a user's quit on it bought nothing and, at 35s,
    /// made the app appear hung.
    ///
    /// A volume outliving the app is therefore NORMAL rather than a failure,
    /// and the next launch adopts it while its module is still live. The call
    /// is still made — cheaply — so that a future macOS which does tear down is
    /// noticed rather than assumed impossible.
    /// A second was chosen when the only teardown available was `revoke()`,
    /// which returns immediately and was known not to unmount anything — so the
    /// budget only ever bounded a pointless wait. DiskArbitration DOES unmount,
    /// asynchronously, and measured on a real volume it needs seconds. Quitting
    /// half a second sooner is not worth wedging `getmntinfo(3)` for every
    /// process on the machine, which is what a surviving mount does.
    /// Small again, and now honest about what it bounds: the teardown ASKS for
    /// an unmount and does not wait for confirmation, because confirmation on
    /// this OS is unreliable (see `diskArbitrationUnmount`). This only caps the
    /// asking.
    private static let exitTeardownBudget: TimeInterval = 2.0

    /// Held back from the budget so the sweep still runs when the primary
    /// teardown consumes its whole share.
    private static let exitSweepReserve: TimeInterval = 0.5

    func teardownSynchronouslyForExit() {
        let deadline = Date().addingTimeInterval(Self.exitTeardownBudget)
        #if os(macOS)
        // THE MOUNT TABLE IS THE TRUTH, not `mountPath`.
        //
        // This used to return early whenever `mountPath` was nil, and that is
        // exactly what happened on a normal quit: measured, the process was
        // gone within 250ms of the quit request with the volume still mounted,
        // because the early return fired before anything tried to unmount it.
        // A mount whose in-process server has exited wedges `getmntinfo(3)` for
        // every process on the machine, so "we were not tracking it" is the
        // worst possible reason to leave one behind.
        let stillMounted = FSKitDirectMount.unmountAllOurVolumes(
            budget: max(1.0, deadline.timeIntervalSinceNow - Self.exitSweepReserve))
        if stillMounted.isEmpty {
            FSKitDirectMount.revokeAll(budget: deadline.timeIntervalSinceNow)
            mountPath = nil
            Self.clearPublishedBridgeAddress()
            return
        }
        FSKitLog.error("exit: \(stillMounted.count) volume(s) still mounted: \(stillMounted.joined(separator: ", "))")
        #endif
        guard let path = mountPath else {
            #if os(macOS)
            FSKitDirectMount.revokeAll(budget: deadline.timeIntervalSinceNow)
            #endif
            Self.clearPublishedBridgeAddress()
            return
        }
        #if os(macOS)
        // Give the volume we actually mounted whatever the budget allows, minus
        // the sweep's reserve — not a fixed slice that expires before an
        // asynchronous teardown can plausibly finish.
        let primaryBudget = max(1.0, deadline.timeIntervalSinceNow - Self.exitSweepReserve)
        if usedDirectMount, FSKitDirectMount.unmount(mountPath: path, timeout: primaryBudget) {
            FSKitLog.info(
                "revoked and unmounted \(path) on exit after "
                + "\(String(format: "%.1f", Self.exitTeardownBudget - deadline.timeIntervalSinceNow))s")
        } else {
            // Expected on macOS 27, not a failure: nothing an app can call
            // unmounts an FSKit volume. The next launch adopts this mount if its
            // module is still live; only once the extension is reclaimed does it
            // need root.
            FSKitLog.info(
                "left \(path) mounted on exit — FSKit provides no client-side unmount. "
                + "The next launch will adopt it while its module is alive.")
        }
        // Sweep any other volume this process still holds, within whatever is
        // left of the budget. Previously this was an unbounded second wait
        // stacked on top of the 3s above.
        FSKitDirectMount.revokeAll(budget: deadline.timeIntervalSinceNow)
        #endif
        mountPath = nil
        Self.clearPublishedBridgeAddress()
    }

    /// Start the vfsbridge and publish its address WITHOUT mounting anything.
    ///
    /// The bridge is a plain loopback TCP server. It involves no extension, no
    /// kernel and no mount — and yet its address was only ever published from
    /// inside `mount()`, which sits behind the FSKit consent gate. So whenever
    /// consent lapsed, the bridge did not run at all.
    ///
    /// That coupling is a diagnostic trap, not just an inconvenience. The one
    /// layer that can be examined with none of FSKit's machinery involved became
    /// unreachable exactly when something was wrong with it, and a hang living
    /// down here could only be probed during the accidental window after a
    /// rebuild when consent happened to still be valid. Consent governs whether
    /// we may present a *volume*; it has nothing to say about whether a local
    /// socket may serve.
    ///
    /// Only the mount depends on consent now.
    func startBridgeOnly() async {
        #if canImport(Rclone)
        let desired = Self.desiredFSKitRemotes()
        guard !desired.isEmpty else { return }

        let startResult: (addr: String?, failures: [String]) = await Task.detached(priority: .userInitiated) {
            var addr: String?
            var failures: [String] = []
            for remote in desired {
                FSKitStreamingWrites.pushToBridge(for: remote)
                FSKitInPlaceEdits.pushToBridge(for: remote)
                let result = RcloneStartVFSBridge(remote, 0)
                if result.hasPrefix("error:") {
                    failures.append("\(remote): \(result)")
                    continue
                }
                if addr == nil { addr = result }
            }
            return (addr, failures)
        }.value

        for failure in startResult.failures {
            FSKitLog.error("bridge-only start: add failed for \(failure)")
        }
        guard let addr = startResult.addr, !addr.isEmpty else {
            FSKitLog.error("bridge-only start: bridge failed to start")
            return
        }
        self.bridgeAddr = addr
        Self.publishedBridgeAddress = addr
        SharedData.defaultsGroup?.set(addr, forKey: Self.bridgeAddrKey)
        SharedData.defaultsGroup?.synchronize()
        Self.publishBridgeFiles(address: addr)
        FSKitLog.error("bridge-only start: serving at \(addr), no volume mounted (consent not granted)")
        #endif
    }

    #if canImport(Rclone)
    /// Publish the running bridge's address and secret where the module reads them.
    private static func publishBridgeFiles(address: String) {
        guard let dir = FileManager.default.containerURL(
            forSecurityApplicationGroupIdentifier: ESAppGroup.id) else {
            FSKitLog.error("no App Group container to publish the bridge in")
            return
        }
        do {
            try BridgeAddrPublication.publish(address: address, secret: RcloneVFSBridgeSecret(), in: dir)
        } catch {
            FSKitLog.error("failed to publish the bridge address and secret: \(error)")
        }
    }
    #endif

    /// URL of the plain-file bridge-address publication in the App Group.
    static func bridgeAddressFileURL() -> URL? {
        FileManager.default
            .containerURL(forSecurityApplicationGroupIdentifier: ESAppGroup.id)?
            .appendingPathComponent(BridgeAddrPublication.fileName)
    }

    /// Remove the published bridge address.
    ///
    /// The file outlives the process that wrote it, and the port it names is
    /// never reused (the bridge binds :0). After a relaunch it therefore names
    /// a port nothing is listening on, and the FSKit module — which trusts it
    /// as the primary channel — dials a dead address. Clear it on teardown, at
    /// launch, and on exit so its presence means "a bridge is running now".
    static func clearPublishedBridgeAddress() {
        publishedBridgeAddress = nil
        SharedData.defaultsGroup?.removeObject(forKey: bridgeAddrKey)
        SharedData.defaultsGroup?.synchronize()
        if let url = bridgeAddressFileURL() {
            BridgeAddrPublication.remove(from: url.deletingLastPathComponent())
        }
    }

    /// Called at launch, before anything can read the file, to drop an address
    /// left behind by a previous process. Also unmounts any volume that
    /// survived that process: a mount with no bridge behind it wedges
    /// getmntinfo(3) for every process on the system, so it must not be left
    /// standing while we go and start a new bridge on a different port.
    static func clearStaleBridgeStateAtLaunch() {
        // ONE SHOT, AND NEVER OUR OWN LIVE ADDRESS.
        //
        // "Stale" here means "published by a process that is gone". This
        // function has no way to verify that on its own, so it used to assume
        // it — and the assumption held only while the function ran exactly once,
        // at launch, before anything published anything. It does not run only
        // once: `applicationDidFinishLaunching` calls it, and so does
        // `startServicesIfSubscribed()`, which runs later, when the user gets
        // past the subscription gate.
        //
        // Measured 2026-07-19: launch at 15:18:01, volume mounted 15:18:11, and
        // at 15:18:32 the second call deleted the address of the bridge that was
        // at that moment serving that volume —
        //
        //     clearing stale bridge address 127.0.0.1:49673 left by a previous process
        //
        // From then on `BridgeClient.currentAddress()` found nothing and every
        // operation failed ENOTCONN (57). 47 of 52 suite tests failed that way;
        // the 5 that passed were the ones that never touch the bridge. The
        // address was not stale and there was no previous process — we shot our
        // own bridge.
        //
        // Two independent guards, because either alone would have prevented it:
        guard !didClearStaleBridgeState else {
            FSKitLog.info("stale-bridge sweep already ran in this process — skipping")
            return
        }
        didClearStaleBridgeState = true

        if let url = bridgeAddressFileURL(),
           FileManager.default.fileExists(atPath: url.path) {
            let stale = (try? String(contentsOf: url, encoding: .utf8))?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? "?"
            if let mine = publishedBridgeAddress, mine == stale {
                FSKitLog.error(
                    "refusing to clear bridge address \(stale) — this process published it "
                    + "and it is live; treating it as stale would strand the mounted volume")
                return
            }
            FSKitLog.info("clearing stale bridge address \(stale) left by a previous process")
        }
        clearPublishedBridgeAddress()

        #if os(macOS)
        // The comment on this function used to promise that it also unmounted a
        // volume left behind by a previous process. It never did — it only
        // cleared the address file. That gap is why a crash or force-quit could
        // leave a volume standing with no bridge, and why the next launch would
        // then start a *second* bridge on a different port while the dead volume
        // was still in the mount table, spinning LiveFS in its retry loop and
        // hanging Finder for the whole machine.
        //
        // Recover what we can, and record what we cannot, so the user gets a
        // command instead of a mystery.
        let unrecovered = FSKitDirectMount.recoverStaleMounts()
        if !unrecovered.isEmpty {
            staleMountsAtLaunch = unrecovered
            FSKitLog.error(
                "\(unrecovered.count) stale Enter Space volume(s) survived a previous run and "
                + "cannot be cleared without root: \(unrecovered.joined(separator: ", "))")
        }
        #endif
    }

    /// Mount point inside our sandbox container's Application Support so a
    /// sandboxed mount is permitted. Created if missing.
    static func mountPointPath() -> String {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
            .appendingPathComponent("Mounts", isDirectory: true)
            .appendingPathComponent(volumeName, isDirectory: true)
        try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        return base.path
    }

    /// Run `/sbin/mount -F -t <fsName> <resource> <mountPoint>` from this app.
    /// Requires the com.apple.developer.fskit.fsmount entitlement (sandboxed).
    @discardableResult
    static func runMount(resource: String, fsName: String, mountPoint: String) -> (ok: Bool, output: String) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/sbin/mount")
        p.arguments = ["-F", "-t", fsName, resource, mountPoint]
        let errPipe = Pipe()
        p.standardError = errPipe
        p.standardOutput = Pipe()
        do {
            try p.run()
            p.waitUntilExit()
        } catch {
            return (false, "could not run /sbin/mount: \(error.localizedDescription)")
        }
        let out = String(data: errPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return (p.terminationStatus == 0, out)
    }

    /// Unmount via `/sbin/umount` (best-effort, with -f fallback).
    static func runUnmount(mountPoint: String) {
        for args in [[mountPoint], ["-f", mountPoint]] {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/sbin/umount")
            p.arguments = args
            p.standardOutput = FileHandle.nullDevice
            p.standardError = FileHandle.nullDevice
            do { try p.run(); p.waitUntilExit() } catch { return }
            if p.terminationStatus == 0 { return }
        }
    }

    /// Open the File System Extensions settings pane so the user can enable the
    /// EnterSpaceFSKit module (a module does nothing until enabled there).
    func openFileSystemExtensionsSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.ExtensionsPreferences") {
            NSWorkspace.shared.open(url)
        }
    }

    /// Reveal the mounted volume in Finder.
    func revealInFinder() {
        if let path = mountPath {
            NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
        }
    }
}
#endif
