//
//  Enter SpaceApp.swift
//  Enter Space
//
//  Created by Blaine Miller on 5/19/25.
//

import SwiftUI
import UserNotifications
import FileProvider
import StoreKit
import MediaStream
import CoreSpotlight
#if os(iOS)
import BackgroundTasks
#endif

/// True entry point. `@main` lives here (not on `EnterSpaceApp`) so the
/// rclone-CLI guard below runs before ANY app work — no StateObjects, no
/// StderrCapture, no rclone — when the process was spawned as a ghost.
@main
enum EnterSpaceMain {
    static func main() {
        exitIfSpawnedAsRcloneCLI()
        EnterSpaceApp.main()
    }
}

/// Guard against this GUI binary being re-executed as if it were the rclone
/// CLI. rclone's `core/command` RC endpoint (and anything like it) runs CLI
/// commands by re-exec'ing os.Args[0] — with librclone embedded in-process
/// that is THIS app, so such a spawn boots an invisible second app instance
/// that never prints the JSON its caller waits for and never exits: it leaks
/// memory unboundedly and squats the fixed RC port (9985) and serve ports,
/// breaking the real app's rclone RC on next launch. We removed our only
/// core/command call (RemoteSpaceStore), but keep this so no future caller can
/// ever resurrect the ghost. Normal launches pass `-Flag`-style arguments
/// (-NSDocumentRevisionsDebugMode, -psn_…, -AppleLanguages, UI-test flags) or
/// file paths — never a bare rclone subcommand as argv[1].
private func exitIfSpawnedAsRcloneCLI() {
    let args = CommandLine.arguments
    guard args.count >= 2 else { return }
    let rcloneSubcommands: Set<String> = [
        "about", "authorize", "backend", "bisync", "cat", "check", "checksum",
        "cleanup", "config", "copy", "copyto", "copyurl", "cryptcheck",
        "cryptdecode", "dedupe", "delete", "deletefile", "gendocs", "hashsum",
        "help", "link", "listremotes", "ls", "lsd", "lsf", "lsjson", "lsl",
        "md5sum", "mkdir", "mount", "move", "moveto", "ncdu", "nfsmount",
        "obscure", "purge", "rc", "rcat", "rcd", "rmdir", "rmdirs",
        "selfupdate", "serve", "settier", "sha1sum", "size", "sync", "test",
        "touch", "tree", "version",
    ]
    if rcloneSubcommands.contains(args[1]) {
        NSLog("EnterSpace: refusing rclone-CLI-style invocation (argv: %@) — this GUI binary is not the rclone CLI; exiting 64", args.joined(separator: " "))
        exit(64)  // EX_USAGE
    }
}

struct EnterSpaceApp: App {
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.openWindow) var openWindow
    @StateObject private var rcloneManager = RcloneManager()

    /// rclone bring-up owned by LAUNCH rather than by a view.
    ///
    /// Deliberately a static, not a `@StateObject`: a `@StateObject` is not
    /// constructed until the view body owning it first renders, which for a
    /// `MenuBarExtra` means "when the user opens the menu". That dependency is
    /// exactly what the launch-time FSKit mount has to escape. Retained for the
    /// process lifetime so an in-flight `setupServer()` cannot be cancelled by
    /// deallocation.
    ///
    /// `nonisolated(unsafe)` because `RcloneManager` is not `Sendable` and this
    /// is reached from the detached launch task. Safe in practice: the process
    /// -wide latch inside `setupServer()` serialises the only mutating entry
    /// point, and nothing observes this instance's `@Published` state.
    nonisolated(unsafe) fileprivate static let launchRcloneManager = RcloneManager()

    @StateObject private var navigationManager = NavigationManager.shared
    @StateObject private var notificationDelegate = NotificationDelegate()
    #if os(macOS)
    @NSApplicationDelegateAdaptor(AppDelegate.self) var appDelegate
    #elseif os(iOS)
    // iOS needs a UIApplicationDelegate too, but for the narrow
    // purpose of handling silent push from CloudKit (to wake the app
    // and route the Apple TV unlock-request flow). Lives in
    // EnterSpace/Utilities/IOSPushDelegate.swift.
    @UIApplicationDelegateAdaptor(IOSPushDelegate.self) var iosPushDelegate
    @State private var pendingDeepLinkURL: URL? = nil
    @ObservedObject private var biometricAuth = BiometricAuth.shared
    #endif
    
    init() {
        // Ignore SIGPIPE before anything can touch a socket or pipe. The
        // embedded Go rclone runtime (and the loopback RC/bridge sockets) can
        // write to a peer that has gone away; an unhandled SIGPIPE kills the
        // process outright with no crash report. With SIG_IGN the write fails
        // with EPIPE instead, which every caller already handles.
        signal(SIGPIPE, SIG_IGN)
        #if os(macOS) && DEBUG && ES_FSKIT_TEST
        // QA harnesses hand the isolated test variant its loopback backends on
        // the command line (its App Group container is not theirs to write).
        QAProvision.applyFromLaunchArguments()
        #endif

        #if DEBUG
        // XCUITest launches (`-UITestMode`): fresh defaults, no animations.
        // Compiled out of Release.
        ESUITestMode.prepareLaunch()
        #endif

        // First thing, before any rclone use: capture stderr to disk so a Go
        // runtime panic inside Rclone.framework (background goroutine — sync
        // job, VFS, server) leaves its panic report somewhere we can read.
        StderrCapture.start()

        // Before ANY store in the App Group opens: the lifecycle observers that
        // let long write loops drop their SQLite locks before we suspend.
        // Holding one into suspension is a RUNNINGBOARD 0xdead10cc kill, which
        // reads as a crash — it is what got 6.1.8 (1027) rejected.
        AppSuspensionGate.install()

        // Remember when the machine sleeps, so a run the sleep killed is
        // recorded as interrupted rather than failed. Must be installed before
        // any sync can start. See SystemSleepMonitor for the whole chain.
        SystemSleepMonitor.install()

        print("🚀 ========== EnterSpaceApp INITIALIZED ==========")

        MainThreadHangWatchdog.shared.start()

        // Sample the embedded Go runtime's heap into the captured stderr log,
        // so a stall is diagnosable from the log the user already has rather
        // than from a reproduction. See GoHeapProbe for what the numbers mean.
        GoHeapProbe.start()

        // Record sync writes for the photos index. Must be app-lifetime: the
        // Photos coordinator is owned by its window, so it isn't around when a
        // background sync completes — which is most of them. Costs one
        // notification observer.
        PhotosScanTrigger.shared.start()

        // Photos/Theater mirrors: route loopback media reads to the fastest
        // reachable copy, and re-rank when the network changes.
        MediaMirrorBootstrap.start()

        // Track app launch for rating prompt (must run before SubscriptionManager
        // checks grandfathering via launch count)
        AppStoreRatingManager.shared.incrementLaunchCount()

        // Shared modules (RcloneManager, etc.) post this after user wins that
        // happen outside the main target; convert to a significant-action count.
        NotificationCenter.default.addObserver(
            forName: .enterSpaceSignificantWin,
            object: nil,
            queue: .main
        ) { _ in
            AppStoreRatingManager.shared.recordSignificantAction()
        }

        // Request notification permission early (lightweight, no service dependency).
        // Skip in screenshot mode so no permission alert covers the capture.
        if !EnterSpaceScreenshotMode.isActive {
            let center = UNUserNotificationCenter.current()
            center.requestAuthorization(options: [.alert, .sound, .badge]) { granted, error in
                if let error = error {
                    print("❌ Failed to request notification permission: \(error)")
                } else {
                    print("✅ Notification permission granted: \(granted)")
                }
            }
        }

        #if os(iOS)
        // Register background tasks early — iOS requires this before app finishes launching.
        // The tasks themselves check subscription status before executing.
        registerBackgroundTasks()
        #endif

        // Migrate old bandwidth cap settings to new string-based format
        SharedData.migrateBandwidthCaps()

        #if os(macOS)
        // One-time move of every keychain item into the macOS data-protection
        // keychain so access is governed by our keychain-access-groups
        // entitlement instead of per-app ACLs. Without this, macOS prompts
        // ("Enter Space wants to use confidential information…") on nearly
        // every item and on every new build signature. Runs once (guarded by
        // SharedData.didMigrateDataProtectionKeychain); the migrating launch
        // may still show the ACL prompt as each legacy item is read, but it's
        // the last time. Covers KeychainManager, SSHKeyManager, and
        // GitCredentialStore items.
        KeychainManager.shared.migrateLegacyKeychainToDataProtection()
        #endif

        // Clean up any leftover QuickLook files from previous app sessions
        cleanupOldQuickLookFiles()

        // All heavy service initialization (rclone, ServeManager, scheduled syncs,
        // File Provider, MediaStream, etc.) is deferred to startServicesIfSubscribed()
        // which is called by SubscriptionGateView once subscription status is confirmed.

        print("🚀 App initialized — waiting for subscription verification before starting services")
    }

    /// UI tests can ask for the paywall in place of the app.
    private var freeUsesContent: Bool {
        #if DEBUG
        return !ESUITestMode.showsPaywall
        #else
        return true
        #endif
    }

    /// Starts the backend once the plan is known. What browsing one location
    /// needs starts for everyone; what runs on its own (syncs, backups,
    /// checks, mirrors, indexing) starts only with a plan.
    func startServicesIfSubscribed() {
        // Screenshot automation: never touch CloudKit/iCloud/push — on a
        // signed-out simulator CKContainer.init traps (SIGTRAP).
        if EnterSpaceScreenshotMode.isActive { return }
        guard SubscriptionManager.shared.status != .loading else { return }
        startBrowsingServices()
        if SubscriptionManager.shared.status.isUnlocked {
            startPaidServices()
        }
    }

    private func startPaidServices() {
        guard !paidServicesStarted else { return }
        paidServicesStarted = true
        print("🔓 Plan confirmed — starting background services")

        // Start the Apple TV unlock-request observer. Watches iCloud
        // KVS for unlock requests from registered TVs and posts local
        // notifications with Approve/Deny actions so the user can
        // grant access without opening the app. No-op on tvOS (the TV
        // is the requester, not the responder).
        Task { @MainActor in TVUnlockRequestObserver.shared.start() }

        // Watch for backups that have quietly stopped working. Notification
        // authorization is already requested in `init` above, so this adds no
        // new prompt. `start()` is idempotent and does its first evaluation
        // immediately; the scenePhase handler refreshes it on foreground.
        Task { @MainActor in BackupWatchdog.shared.start() }

        // Prove the backups are restorable, not just that they ran. The sweep
        // no-ops unless a sync's last successful restore drill is more than a
        // month old, and it drills at most ONE sync per sweep, so this is a few
        // SQLite reads on the overwhelming majority of launches. Only enabled
        // syncs are eligible — the catalog keeps history for disabled ones
        // deliberately, and spending the user's egress testing a backup they
        // switched off would be a bug they pay for.
        Task { @MainActor in
            // Only the syncs the user has left on automatic. Defaults to ON
            // for enabled network destinations and OFF for external volumes —
            // see `ScheduledSync.autoVerifyEnabled`. An external drive that is
            // not plugged in cannot pass a drill, and failing it on a schedule
            // teaches the user to ignore the one signal that says their backups
            // are actually restorable.
            await BackupVerificationRunner.shared.runDueDrills(
                limitedTo: ScheduledSyncManager.shared.scheduledSyncs
                    .filter { $0.isEnabled && $0.autoVerifyEnabled }.map(\.id))
            // One-time, per device: put back backup history that versions
            // before the `.enterspace` rule let mirror syncs move off the
            // destination, and import any this device has never seen. A
            // no-op after the first successful pass for each backup.
            await BackupRunRecorder.shared.repairDisplacedHistoryIfNeeded(
                syncs: ScheduledSyncManager.shared.scheduledSyncs)
            // Re-evaluate afterwards so a drill that just passed clears the
            // watchdog's "overdue a restore test" alert immediately instead of
            // sitting there until the next six-hourly tick.
            await BackupWatchdog.shared.refresh()
        }

        // Eagerly publish/reconcile the roamed TMDB key (synchronizable
        // iCloud Keychain + KVS + app-group local) at LAUNCH — previously
        // this only ran when a Theater window constructed TheaterLibrary,
        // so a key entered on this device never roamed to the Apple TV
        // until Theater was opened here again.
        if !ICloudKVSGate.isXCTestProcess {
            Task { @MainActor in MediaSourceRoaming.syncTMDBKey() }
        }

        // Recurring maintenance (periodic full Photos backup, integrity checks).
        // Nothing runs unless a sync has opted into an interval.
        Task { @MainActor in SyncIntegrityService.shared.startScheduler() }

        // Install the CloudKit subscription that delivers an APNs
        // silent push when a TV writes an UnlockRequest record.
        // Complements the KVS observer above for the killed-app case
        // (iOS especially) where the KVS notification can't fire
        // because the app isn't alive. Apple's CloudKit servers
        // handle the push delivery — no APNs server of our own.
        TVUnlockCloudKit.shared.registerSubscriptionIfNeeded()

        #if os(macOS)
        // Removable volumes are only used by syncs and backups; this is what
        // raises their permission prompt.
        let _ = VolumeManager.shared
        #endif

        // Schedule versioning maintenance for all configured remotes
        // This runs in the background with low priority to avoid impacting startup
        Task.detached(priority: .utility) {
            // Wait a bit for rclone to start
            try? await Task.sleep(nanoseconds: 5_000_000_000) // 5 seconds
            await VersioningMaintenanceManager.shared.performMaintenanceForAllRemotes()
        }

        // Start Core Spotlight full-content indexing (installs the reindex
        // delegate and kicks off a throttled background crawl). Deferred a
        // few seconds so it never competes with service startup.
        Task.detached(priority: .utility) {
            try? await Task.sleep(nanoseconds: 8_000_000_000) // 8 seconds
            await MainActor.run { SpotlightIndexManager.shared.start() }
        }

        // Touch OfflinePinManager so its freshness hooks (foreground
        // observer on iOS, periodic timer on macOS) are installed from
        // launch — otherwise pinned-folder mirrors would only refresh
        // after the user first visits a view that references it.
        Task { @MainActor in _ = OfflinePinManager.shared }
    }

    private func startBrowsingServices() {
        guard !servicesStarted else { return }
        servicesStarted = true

        // The reminder before a free trial's first charge.
        Task { @MainActor in TrialReminder.shared.start() }
        Task { @MainActor in FileProviderHealer.startWatchingSyncs() }
        FileProviderHealer.startWatchingNetwork()
        FileProviderChangeNotifier.start()

        #if os(macOS)
        // Initialize BookmarkManager FIRST to ensure home folder access is granted before anything else
        // This prevents race conditions with scheduled syncs on app launch
        let _ = BookmarkManager.shared
        print("✅ BookmarkManager initialized - home folder access granted")

        // Cache the App Store storefront so Inline Assist can stay off in mainland China.
        Task { await EditorAssistRegion.refreshStorefront() }

        // Initialize ServeManager early so it subscribes to rcloneServerReady
        // before Rclone.start() fires. The singleton registers a NotificationCenter
        // observer in its init that auto-starts configured serves when RC is ready.
        let _ = ServeManager.shared
        fputs("[App] ServeManager initialized\n", stderr)

        // Drop any bridge address published by a previous process before
        // anything can act on it. The file names a port that died with that
        // process, and the FSKit module trusts it as its primary channel — a
        // stale one produces an opaque "BridgeError error 1" at best, and at
        // worst a mount that hangs every getmntinfo(3) caller on the system.
        FSKitMountManager.clearStaleBridgeStateAtLaunch()

        // Re-mount any remotes opted into native FSKit (.fskit/.both) once rclone
        // is up: starts the in-app vfsbridge and mounts the volume — app-direct
        // on macOS 27, through the helper's `mount -F` before that (ESMountRoute).
        // No-op when no remote wants FSKit. Gated on the EnterSpaceFSKit extension
        // being installed and enabled (otherwise the bridge starts but the mount fails).
        // NOTE: the FSKit launch mount used to live here. It does not any more.
        //
        // This function is reached ONLY from `SubscriptionGateView(onUnlocked:)`
        // (lines ~1112 and ~1599), i.e. from a view body once the menu-bar
        // popover has rendered past the subscription gate. Reconciling from
        // here therefore meant a launched app did not mount until the user
        // opened the menu, a login-item/background launch never mounted at all,
        // and the headless test suite could not mount by any means.
        //
        // It now runs from `AppDelegate.applicationDidFinishLaunching`, which is
        // a real launch point. See `startFSKitLaunchMount()` below.

        // Apply reduced CPU priority when the user has enabled the setting.
        if SharedData.reduceCPUUsage {
            Thread.current.qualityOfService = .utility
            print("⚡ Reduce CPU: main thread QoS set to .utility")
        }
        #endif

        // Check for previous crashes before doing anything else
        Rclone.getInstance().checkForPreviousCrash()

        // Configure MediaStream with rclone authentication headers
        configureMediaStreamHeaders()

        // Touch ExecutionStorage so its `init()` runs at app launch — this
        // triggers the migration sweep that rewrites any legacy plaintext
        // execution JSON files as encrypted-at-rest envelopes. Without an
        // eager touch the singleton wouldn't instantiate until the user
        // navigates to a sync view, and the plaintext leak would persist.
        _ = ExecutionStorage.shared

        // Configure MediaStream cache encryption with rolling password support
        EnterSpaceEncryptionProvider.configureMediaStream()

        // Configure download encryption from user settings
        let encryptDownloads = SharedData.encryptDownloadedMedia
        MediaStreamConfiguration.encryptDownloads = encryptDownloads
        MediaStreamConfiguration.backgroundAudioEnabled = true  // encrypt-downloads only blocks playing a cached file; streamed audio is never on disk

        // Initialize DisplayAwakeManager to observe sync state for keeping device awake
        _ = DisplayAwakeManager.shared

        // Changes made in Files while a storage was unreachable: ask the
        // system to send them when the app starts, comes forward, or the
        // network returns (OfflineChangesModel installs those hooks).
        Task { @MainActor in _ = OfflineChangesModel.shared }

        // Reset crash count after 30 seconds of successful operation
        DispatchQueue.main.asyncAfter(deadline: .now() + 30) {
            Rclone.getInstance().resetCrashCountAfterSuccessfulUptime()
        }

        // Check for pending crashed paths from File Provider Extension
        checkForCrashedPath()

        // Check for pending FPE context menu actions
        checkForPendingCodeEditorAction()
        checkForPendingMediaGalleryAction()
        checkForPendingPublicLinkAction()

        print("🚀 Browsing services started")
    }

    /// Tracks whether services have already been started to prevent double-init
    @State private var servicesStarted = false
    @State private var paidServicesStarted = false

    /// A plan ended or started while running.
    private func handlePlanChange() {
        startServicesIfSubscribed()
        Task { @MainActor in
            if FreeAccess.isFree {
                MusicPlayer.shared.stop()
                for execution in ScheduledSyncManager.shared.activeExecutions {
                    if let sync = ScheduledSyncManager.shared.scheduledSyncs.first(where: { $0.id == execution.syncId }) {
                        try? await ScheduledSyncManager.shared.cancelSync(sync)
                    }
                }
                await ServeManager.shared.stopServesBeyondFreePlan()
            }
            // Stops receiving file requests without a plan, resumes with one.
            FileRequestMonitor.shared.startIfNeeded()
            Rclone.getInstance().applyWebAccessPolicy()
            #if os(macOS)
            FSKitMountManager.shared.reconcile(force: true)
            #endif
            FileProviderHealer.heal(reason: "plan changed", minInterval: 0)
        }
    }

    /// Clears any lingering File Provider error so the domain leaves the
    /// "Paused" state and re-enumerates. Harmless when there is no error.
    private func clearFileProviderPausedState() {
        FileProviderHealer.heal(reason: "foreground", minInterval: 10)
    }

    private func checkForCrashedPath() {
        // ALWAYS clear the domain's paused state first. iOS keeps "Syncing with
        // Enter Space Paused" until someone calls signalErrorResolved, and the
        // File Provider extension only does that after a successful enumeration.
        // A single early failure (e.g. a listing that raced the extension's
        // config load) could therefore pause the domain for good: downloads then
        // fail, the root never re-lists, and remotes toggled off stay visible.
        // This ran only when a crashed path had been recorded — which is exactly
        // NOT the case in that state.
        clearFileProviderPausedState()

        // Check and clear immediately to prevent re-triggering on every scene activation
        guard let failedPath = SharedData.pendingCrashedPath else {
            return
        }

        print("⚠️ Found File Provider enumeration failure for path: \(failedPath)")

        // Get the reason before clearing
        let authReason = SharedData.pendingAuthReason

        // Clear the flags IMMEDIATELY to prevent re-opening on every activation
        SharedData.pendingCrashedPath = nil
        SharedData.clearPendingAuthReason()
        print("✅ Cleared pendingCrashedPath and pendingAuthReason flags")

        // Tell the FPE that the auth error is resolved so it re-enumerates.
        // Without this, iOS keeps the "Authentication Required" state forever.
        Task { await FileProviderHealer.resetConnection(reason: "auth failure return") }

        // Delay opening slightly to ensure app is fully initialized
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
            // Create enterspace URL and handle it
            if let url = URL(string: "enterspace:\(failedPath)") {
                print("🔗 Opening failed FPE path in app: \(url.absoluteString)")
                self.handleDeepLink(url: url)

                // From locked storage nothing went wrong: opening it shows
                // the unlock screen, which says all there is to say.
                if authReason == .lockdown { return }

                // Delay notification slightly to ensure ContentView is ready
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
                    // Show notification to user about opening from File Provider
                    self.showFileProviderOpenNotification(path: failedPath, reason: authReason)
                }
            }
        }
    }

    private func showFileProviderOpenNotification(path: String, reason: SharedData.FPEAuthReason) {
        print("📢 showFileProviderOpenNotification called for path: \(path), reason: \(reason.rawValue)")

        // Only post a notification for in-app alert (no system notification)
        print("📤 Posting .fileProviderCrashDetected notification for in-app alert")
        NotificationCenter.default.post(
            name: .fileProviderCrashDetected,
            object: nil,
            userInfo: ["path": path, "reason": reason.rawValue]
        )
        print("✅ In-app notification posted - user will see context-appropriate message")
    }

    private func checkForPendingCodeEditorAction() {
        guard let filePath = SharedData.pendingCodeEditorPath else {
            return
        }

        print("📝 Found pending code editor action for: \(filePath)")

        // Clear immediately to prevent re-triggering
        SharedData.pendingCodeEditorPath = nil

        // Delay opening to ensure app is fully initialized
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
            // Parse the path: format is "remoteName/path/to/file"
            let components = filePath.split(separator: "/", maxSplits: 1)
            guard !components.isEmpty else {
                print("⚠️ Invalid code editor path format")
                return
            }

            let remoteName = String(components[0])
            let path = components.count > 1 ? "/" + String(components[1]) : "/"

            print("📝 Opening code editor for remote: \(remoteName), path: \(path)")

            // Post notification to open code editor
            NotificationCenter.default.post(
                name: .openCodeEditorFromFPE,
                object: nil,
                userInfo: ["remote": remoteName, "path": path]
            )
        }
    }

    private func checkForPendingMediaGalleryAction() {
        guard let filePath = SharedData.pendingMediaGalleryPath else {
            return
        }

        print("🎬 Found pending media gallery action for: \(filePath)")

        // Clear immediately to prevent re-triggering
        SharedData.pendingMediaGalleryPath = nil

        // Delay opening to ensure app is fully initialized
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
            // Parse the path: format is "remoteName/path/to/file"
            let components = filePath.split(separator: "/", maxSplits: 1)
            guard !components.isEmpty else {
                print("⚠️ Invalid media gallery path format")
                return
            }

            let remoteName = String(components[0])
            let path = components.count > 1 ? "/" + String(components[1]) : "/"

            print("🎬 Opening media gallery for remote: \(remoteName), path: \(path)")

            // Post notification to open media gallery
            NotificationCenter.default.post(
                name: .openMediaGalleryFromFPE,
                object: nil,
                userInfo: ["remote": remoteName, "path": path]
            )
        }
    }

    private func checkForPendingPublicLinkAction() {
        guard let filePath = SharedData.pendingPublicLinkPath else {
            return
        }

        print("🔗 Found pending public link action for: \(filePath)")

        // Clear immediately to prevent re-triggering
        SharedData.pendingPublicLinkPath = nil

        // Delay opening to ensure app is fully initialized
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
            // Parse the path: format is "remoteName/path/to/file"
            let components = filePath.split(separator: "/", maxSplits: 1)
            guard !components.isEmpty else {
                print("⚠️ Invalid public link path format")
                return
            }

            let remoteName = String(components[0])
            let path = components.count > 1 ? "/" + String(components[1]) : "/"

            print("🔗 Generating public link for remote: \(remoteName), path: \(path)")

            // Post notification to generate public link
            NotificationCenter.default.post(
                name: .openPublicLinkFromFPE,
                object: nil,
                userInfo: ["remote": remoteName, "path": path]
            )
        }
    }

    #if os(iOS)
    private func registerBackgroundTasks() {
        // Register background sync task
        BGTaskScheduler.shared.register(
            forTaskWithIdentifier: "com.blainemiller.ReSpace.sync",
            using: nil
        ) { task in
            let workTask = Task { @MainActor in
                // Offline-pin mirrors refresh first (bounded work: one
                // rclone listing diff per pin + changed files only),
                // then the scheduled syncs run and complete the task.
                await OfflineChangesModel.shared.refreshAndRetry()
                await OfflinePinManager.shared.syncAllPins(trigger: "bg-processing")
                await ScheduledSyncManager.shared.handleBackgroundSyncTask(task as! BGProcessingTask)
            }

            // Keep the task alive by storing it - this prevents iOS from cancelling it prematurely
            // The task will complete when handleBackgroundSyncTask finishes and calls setTaskCompleted
            task.expirationHandler = {
                workTask.cancel()
            }
        }

        // Register background refresh task
        BGTaskScheduler.shared.register(
            forTaskWithIdentifier: "com.blainemiller.ReSpace.refresh",
            using: nil
        ) { task in
            let workTask = Task { @MainActor in
                // Keep offline mirrors fresh on the short refresh budget
                // too — unchanged pins cost one listing round-trip each.
                await OfflineChangesModel.shared.refreshAndRetry()
                await OfflinePinManager.shared.syncAllPins(trigger: "bg-refresh")
                await ScheduledSyncManager.shared.handleBackgroundRefreshTask(task as! BGAppRefreshTask)
            }

            // Keep the task alive by storing it - this prevents iOS from cancelling it prematurely
            // The task will complete when handleBackgroundRefreshTask finishes and calls setTaskCompleted
            task.expirationHandler = {
                workTask.cancel()
            }
        }

        // Watch optimize continued-processing task (build-854 #3) — keeps
        // the Sync-to-Watch downscale/transcode alive past the foreground.
        WatchOptimizeBackgroundRunner.register()

        // Run Now keep-alive: one continued-processing task per user-started sync.
        ContinuedSyncRunner.register()

        print("✅ Registered background tasks for scheduled syncs")
    }
    #endif
    
    // Set up notification delegate after view appears (avoids StateObject warning)
    private func setupNotificationDelegate() {
        let center = UNUserNotificationCenter.current()
        center.delegate = notificationDelegate
        print("🔗 Set notification delegate")

        #if os(macOS)
        // Restart FPE when debugging (only when launched from Xcode)
        // Do this after view appears to ensure app is fully initialized
        // DISABLED: Automatic FPE restart causes glitchy behavior
        // if isDebuggerAttached() {
        //     print("🔄 [DEBUG] Debugger detected - scheduling FPE restart")
        //     // Delay slightly to ensure app is fully ready
        //     DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
        //         self.restartFileProviderExtension()
        //     }
        // }
        #endif
    }

    // MARK: - Debugger Detection & FPE Restart

    /// Check if the app is being run from Xcode (debugger attached)
    private func isDebuggerAttached() -> Bool {
        #if DEBUG
        // Check if we're being debugged using sysctl
        var info = kinfo_proc()
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, getpid()]
        var size = MemoryLayout<kinfo_proc>.stride
        let result = sysctl(&mib, UInt32(mib.count), &info, &size, nil, 0)

        if result == 0 {
            // P_TRACED flag indicates debugger is attached
            let isBeingDebugged = (info.kp_proc.p_flag & P_TRACED) != 0
            if isBeingDebugged {
                print("🔧 [DEBUG] Debugger detected - running from Xcode")
            }
            return isBeingDebugged
        }
        return false
        #else
        return false
        #endif
    }

    /// Restart the File Provider Extension domain (DEBUG builds only)
    private func restartFileProviderExtension() {
        #if DEBUG
        print("🔄 [DEBUG] Restarting File Provider Extension...")

        Task {
            do {
                // Get all domains
                let domains = try await NSFileProviderManager.domains()

                for domain in domains {
                    print("🔄 [DEBUG] Found FPE domain: \(domain.identifier.rawValue)")

                    // Remove the domain (RemovalMode is macOS-only)
                    #if os(macOS)
                    _ = try await NSFileProviderManager.remove(domain, mode: .preserveDirtyUserData)
                    #else
                    try await NSFileProviderManager.remove(domain)
                    #endif
                    print("🗑️ [DEBUG] Removed domain: \(domain.identifier.rawValue)")

                    // Wait a bit for cleanup
                    try await Task.sleep(nanoseconds: 500_000_000) // 500ms

                    // Re-add the domain
                    try await NSFileProviderManager.add(domain)
                    print("✅ [DEBUG] Re-added domain: \(domain.identifier.rawValue)")

                    // Trigger re-enumeration
                    if let manager = NSFileProviderManager(for: domain) {
                        try await manager.reimportItems(below: .rootContainer)
                        print("🔄 [DEBUG] Triggered re-enumeration for root")
                    }
                }

                print("✅ [DEBUG] File Provider Extension restart complete")
            } catch {
                print("❌ [DEBUG] Failed to restart FPE: \(error)")
            }
        }
        #endif
    }

    private func handleIncomingURL(url: URL) {
        print("📱 Received URL: \(url)")

        #if os(iOS)
        // Check if app is locked — defer ALL incoming URLs until unlocked
        if biometricAuth.isBiometricEnabled && !biometricAuth.isUnlocked {
            print("🔒 App is locked - deferring URL until unlocked: \(url)")
            pendingDeepLinkURL = url
            return
        }
        #endif

        // Check if this is an enterspace: deep link
        if url.scheme == "enterspace" {
            processDeepLink(url: url)
            return
        }

        // Otherwise treat as document import
        handleDocumentImport(url: url)
    }

    private func handleDeepLink(url: URL) {
        print("🔗 ========== handleDeepLink() CALLED ==========")
        print("🔗 URL: \(url.absoluteString)")

        #if os(iOS)
        // Check if app is locked
        if biometricAuth.isBiometricEnabled && !biometricAuth.isUnlocked {
            print("🔒 App is locked - deferring deep link until unlocked")
            pendingDeepLinkURL = url
            return
        }
        #endif

        processDeepLink(url: url)
    }

    private func processDeepLink(url: URL) {
        print("🔗 ========== processDeepLink() CALLED ==========")
        print("🔗 URL: \(url.absoluteString)")

        // One table, shared with the macOS AppDelegate path — see DeepLinkRoute.
        // What a route DOES stays per-platform (iOS posts notifications that
        // ContentView observes); which hosts are KNOWN does not.
        guard let route = DeepLinkRoute.route(
            for: url, configuredRemotes: DeepLinkRoute.configuredRemoteNames()) else {
            print("⚠️ Invalid URL scheme")
            return
        }

        switch route {
        case .shareEntry:
            // Local paths from Finder Services on macOS, the iOS Share
            // Extension, and Shortcuts. The dispatcher owns these; they name a
            // path this app already has filesystem access to, not a remote.
            Task { @MainActor in
                _ = ShareEntryDispatcher.handleURL(url)
            }
            print("🔗 ========== processDeepLink() handled by ShareEntryDispatcher ==========")
            return

        case .shareDrained:
            // Wake-up posted by the iOS Share Extension after it queues an
            // action. The app just needs to come to the foreground —
            // `scenePhase`-driven `drainPendingShareActions` does the rest.
            print("🔗 share-drained wake-up — no navigation, drain handles the action")
            return

        case .fpeAction(let host):
            // Every File Provider action carries `?path=remote:path` and posts
            // exactly one notification; ContentView presents the surface.
            if let name = AppShellLogic.fpeActionNotification(forHost: host),
               let request = AppShellLogic.fpeActionRequest(from: url) {
                let remote = request.remote, path = request.path
                print("📱 FPE action deeplink \(host) → \(remote):\(path)")
                DispatchQueue.main.async {
                    NotificationCenter.default.post(
                        name: name,
                        object: nil,
                        userInfo: ["remote": remote, "path": path]
                    )
                }
            }
            print("🔗 ========== processDeepLink() COMPLETED ==========")
            return

        case .settingsSection(let section):
            // Widget taps and Shortcuts: open the in-app Settings surface and
            // expand the relevant disclosure section. ContentView observes
            // .openSettingsSection to present Settings; AdvancedSettingsView
            // observes it to expand the matching section.
            print("⚙️ Settings-section deeplink received → \(section)")
            DispatchQueue.main.async {
                NotificationCenter.default.post(
                    name: .openSettingsSection,
                    object: nil,
                    userInfo: ["section": section]
                )
            }
            print("🔗 ========== processDeepLink() COMPLETED ==========")
            return

        case .scheduledSyncDetail(let syncId):
            // Sync Status widget tap: open the SPECIFIC scheduled sync's
            // detail — its running-sync detail or most-recent run results.
            print("🔁 Scheduled-sync deeplink received")
            if let syncId, !syncId.isEmpty {
                print("🔁 Opening scheduled sync detail for id: \(syncId)")
                DispatchQueue.main.async {
                    NotificationCenter.default.post(
                        name: .openScheduledSyncDetail,
                        object: nil,
                        userInfo: ["scheduledSyncId": syncId]
                    )
                }
            }
            print("🔗 ========== processDeepLink() COMPLETED ==========")
            return

        case .scheduledSyncs:
            // The scheduled-syncs surface itself, no sync singled out.
            print("🔁 Scheduled-syncs deeplink received")
            DispatchQueue.main.async {
                NotificationCenter.default.post(name: .openScheduledSyncs, object: nil)
            }
            print("🔗 ========== processDeepLink() COMPLETED ==========")
            return

        case .activate:
            // Bare `enterspace://`, or the File Provider UI's "Open Enter
            // Space" button. Arriving here already brought the app forward.
            print("🔗 Activate-only deeplink — nothing to navigate to")
            return

        case .unknownHost(let host):
            // Deliberately inert. This is where an unrecognized host used to
            // fall through to "connect to a remote by that name", open an
            // empty browser and raise a server-connection alert.
            print("⚠️ Unknown deeplink host '\(host)' — no remote by that name; ignoring")
            return

        case .remote(let remote, let path):
            print("📂 Remote deeplink → '\(remote)' at '\(path)'")

            #if os(iOS)
            // On iOS, post notification to navigate to remote in existing ContentView
            print("📤 Posting .openRemoteWindow notification for iOS navigation")
            DispatchQueue.main.async {
                NotificationCenter.default.post(
                    name: .openRemoteWindow,
                    object: nil,
                    userInfo: ["remote": remote, "path": path]
                )
            }
            #endif
        }

        print("🔗 ========== processDeepLink() COMPLETED ==========")
    }

    private func handleDocumentImport(url: URL) {
        print("📄 Document import requested for: \(url)")
        print("📄 URL path: \(url.path)")

        let fileName = url.lastPathComponent

        // Check if this file is from Enter Space's File Provider
        if let (remoteName, remotePath) = parseEnterSpaceProviderURL(url) {
            print("📂 File is from Enter Space provider - remote: \(remoteName), path: \(remotePath)")

            // Post notification to show action sheet with options
            DispatchQueue.main.async {
                NotificationCenter.default.post(
                    name: .showFileProviderActionSheet,
                    object: nil,
                    userInfo: [
                        "remoteName": remoteName,
                        "remotePath": remotePath,
                        "fileName": fileName,
                        "originalURL": url
                    ]
                )
            }
            return
        }

        // External file - use existing clipboard behavior
        print("📄 File is from external source - using clipboard import")
        handleExternalFileImport(url: url)
    }

    /// Parse a URL to detect if it's from Enter Space's File Provider
    /// Returns (remoteName, remotePath) if from our provider, nil otherwise
    private func parseEnterSpaceProviderURL(_ url: URL) -> (remoteName: String, remotePath: String)? {
        AppShellLogic.parseProviderPath(url.path, knownRemotes: rcloneManager.remotes.compactMap { $0.name })
    }

    /// Handle import of files from external sources (not from Enter Space provider)
    private func handleExternalFileImport(url: URL) {
        guard let documentsDirectory = getWritableTempDirectory() else {
            print("❌ Could not access documents directory")
            return
        }

        let fileName = url.lastPathComponent
        let destinationURL = documentsDirectory.appendingPathComponent(fileName)

        do {
            // Start accessing the security scoped resource
            let _ = url.startAccessingSecurityScopedResource()
            defer { url.stopAccessingSecurityScopedResource() }

            // Copy the file to our documents directory
            if FileManager.default.fileExists(atPath: destinationURL.path) {
                try FileManager.default.removeItem(at: destinationURL)
            }
            try FileManager.default.copyItem(at: url, to: destinationURL)

            print("✅ Successfully imported \(fileName) to documents directory")

            // Get file attributes to create RemoteFile object
            let attributes = try FileManager.default.attributesOfItem(atPath: destinationURL.path)
            let fileSize = attributes[.size] as? Int64 ?? 0
            let modificationDate = attributes[.modificationDate] as? Date ?? Date()
            let isDirectory = (attributes[.type] as? FileAttributeType) == .typeDirectory

            // Create RemoteFile object for clipboard integration
            let importedFile = RemoteFile(
                path: destinationURL.path,
                name: fileName,
                size: fileSize,
                mimeType: isDirectory ? "inode/directory" : "application/octet-stream",
                modTime: ISO8601DateFormatter().string(from: modificationDate),
                isDir: isDirectory
            )

            // Directly add to the global clipboard
            DispatchQueue.main.async {
                print("📋 Adding imported document \(fileName) to global clipboard")
                ClipboardManager.shared.addItems([importedFile], from: "local", operation: .copy, isTemporaryImport: true)

                // Show a system notification to inform the user
                let content = UNMutableNotificationContent()
                content.title = "File Imported"
                content.body = "'\(fileName)' has been added to clipboard. Open Enter Space and paste it to any remote location."
                content.sound = .default

                let request = UNNotificationRequest(
                    identifier: "file-import-\(UUID().uuidString)",
                    content: content,
                    trigger: nil
                )

                UNUserNotificationCenter.current().add(request) { error in
                    if let error = error {
                        print("Failed to send import notification: \(error)")
                    }
                }

                // Also post the notification for any views that might be listening
                NotificationCenter.default.post(
                    name: .documentImported,
                    object: nil,
                    userInfo: [
                        "filename": fileName,
                        "url": destinationURL,
                        "remoteFile": importedFile
                    ]
                )
            }

        } catch {
            print("❌ Failed to import document: \(error)")

            // Show error notification
            DispatchQueue.main.async {
                let content = UNMutableNotificationContent()
                content.title = "Import Failed"
                content.body = "Failed to import '\(url.lastPathComponent)': \(error.localizedDescription)"
                content.sound = .defaultCritical

                let request = UNNotificationRequest(
                    identifier: "file-import-error-\(UUID().uuidString)",
                    content: content,
                    trigger: nil
                )

                UNUserNotificationCenter.current().add(request) { error in
                    if let error = error {
                        print("Failed to send error notification: \(error)")
                    }
                }
            }
        }
    }
    
    var body: some Scene {
#if os(iOS)
            WindowGroup {
                SubscriptionGateView(onUnlocked: { startServicesIfSubscribed() }, freeUsesContent: freeUsesContent) {
                    ContentView()
                        .environmentObject(rcloneManager)
                        .environmentObject(navigationManager)
                        .defaultAppStorage(.appGroup)
                        .freePlanSurfaces()
                        .onReceive(NotificationCenter.default.publisher(for: FreeAccess.didChange)) { _ in
                            handlePlanChange()
                        }
                        .onOpenURL { url in
                            handleIncomingURL(url: url)
                        }
                        .onContinueUserActivity(CSSearchableItemActionType) { userActivity in
                            // Spotlight result tapped — deep-link to the file's
                            // folder in the file browser.
                            SpotlightIndexManager.handleSpotlightUserActivity(userActivity)
                        }
                        .environment(\.scenePhase, ScenePhase.active)
                        .onAppear {
                            setupNotificationDelegate()
                            // Watch system memory pressure so heavy passes can back off.
                            BackgroundMemory.shared.start()
                            // Home-screen widgets: start the App-Group snapshot
                            // bridge (notification + timer driven) and seed the
                            // initial snapshots so widgets have data immediately.
                            WidgetSnapshotBridge.start()
                            WidgetSnapshotBridge.refreshAll()
                            // Bug B live verification: under -uiTestPulseRefresh
                            // (UI-test launches only) re-post the same
                            // FileCopyOperationsCompleted notification the
                            // transfer pipeline posts, every 2s, so a live test
                            // can observe whether an open context menu + scroll
                            // position survive the background refresh. Inert in
                            // production (flag never passed).
                            if ProcessInfo.processInfo.arguments.contains("-uiTestPulseRefresh") {
                                Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { _ in
                                    NotificationCenter.default.post(
                                        name: NSNotification.Name("FileCopyOperationsCompleted"),
                                        object: nil)
                                }
                            }
                        }
                        .onChange(of: biometricAuth.isUnlocked) { _, isUnlocked in
                            if isUnlocked, let pendingURL = pendingDeepLinkURL {
                                print("🔓 App unlocked - processing pending URL: \(pendingURL)")
                                pendingDeepLinkURL = nil
                                handleIncomingURL(url: pendingURL)
                            }
                        }
                } paywall: {
                    PaywallView()
                }
            }
            .onChange(of: scenePhase) { oldPhase, newPhase in
                if newPhase == .background {
                    // Record successful shutdown when app goes to background
                    Rclone.getInstance().recordSuccessfulShutdown()

                    // Shed the (~200 MB cap) in-memory thumbnail cache — a
                    // suspended process can't respond to memory pressure, and
                    // a fat resident footprint makes iOS jettison the app
                    // ("crashed in the background"). Disk mirror stays warm.
                    PhotosThumbMemoryCache.flush()

                    // Refresh widget snapshots so the home-screen widgets show
                    // the latest data after the app leaves the foreground.
                    WidgetSnapshotBridge.refreshAll()

                    // Schedule background tasks for scheduled syncs
                    Task {
                        await ScheduledSyncManager.shared.scheduleBackgroundTasks()
                    }

                    // When no syncs are running and no media is playing, tear down the
                    // resources that keep the process alive in the background:
                    //  1. Disable the audio-session background flag so iOS no longer
                    //     treats the app as an active audio player (the "audio"
                    //     UIBackgroundMode otherwise prevents suspension indefinitely).
                    //  2. Stop the 30-second memory-monitor timer in the rclone layer.
                    //  3. Cancel the NWPathMonitor and battery-state observer in
                    //     ScheduledSyncManager that generate continuous callbacks.
                    // Together these let iOS fully suspend the process, eliminating
                    // the multi-hour background battery drain reported by users.
                    let hasActiveSyncs = !ScheduledSyncManager.shared.activeExecutions.isEmpty
                    // The player is the source of truth. `nowPlayingContext` is only set by some
                    // entry points (the remote files browser), so audio started from anywhere else
                    // looked like "nothing playing" here, and this teardown switched the audio
                    // session to .ambient the instant the app backgrounded — which pauses it.
                    let isPlayingMedia = AudioPlaybackManager.shared.nowPlayingContext != nil
                        || MediaPlaybackService.shared.isPlaying
                        || (MediaPlaybackService.shared.sharedAudioPlayer?.rate ?? 0) > 0

                    if !hasActiveSyncs && !isPlayingMedia {
                        MediaStreamConfiguration.backgroundAudioEnabled = false
                        MediaPlaybackService.shared.reconfigureAudioSession()
                        Rclone.getInstance().pauseMemoryMonitoring()
                        ScheduledSyncManager.shared.suspendBackgroundMonitors()
                    }
                } else if newPhase == .active {
                    // No server can push remote changes to the Files extension, so
                    // each time the app opens, ask it to check recently used folders.
                    Task { await FileProviderNudge.checkForChanges() }
                    Task { await EditorAssistRegion.refreshStorefront() }
                    // iOS has no timer while suspended: catch up on maintenance that came due.
                    Task { @MainActor in await SyncIntegrityService.shared.runDue() }
                    // Restore background-audio configuration and continuous monitors
                    // that were suspended when the app last entered the background.
                    MediaStreamConfiguration.backgroundAudioEnabled = true  // encrypt-downloads only blocks playing a cached file; streamed audio is never on disk

                    // ONLY TOUCH THE AUDIO SESSION IF WE ARE THE ONES PLAYING.
                    //
                    // Reported from the field: "Open a music track on Apple
                    // Music, open Enter Space, the music stops." This line was
                    // it. Configuring and activating a `.playback` session
                    // interrupts whatever else is playing, and it ran on EVERY
                    // foreground — opening the app to look at a file, to check
                    // a backup, to do anything at all.
                    //
                    // A file manager has no business claiming the audio route
                    // until the user asks it to play something. When they do,
                    // playback configures the session itself; that is the only
                    // moment interrupting Apple Music is the correct behaviour.
                    if AudioPlaybackManager.shared.nowPlayingContext != nil || MediaPlaybackService.shared.isPlaying {
                        MediaPlaybackService.shared.reconfigureAudioSession()
                    }
                    Rclone.getInstance().resumeMemoryMonitoring()
                    // Connections idle across a sleep are dead; the next request on one would hang.
                    DirectRcloneInterface.shared.resetNetworkConnections()
                    ScheduledSyncManager.shared.resumeBackgroundMonitors()
                    #if os(iOS)
                    // CarPlay streaming window (opt-in): using the app unlocked opens it.
                    Task { @MainActor in CarPlayStreamingAccess.shared.openWindowIfUnlocked() }
                    #endif

                    // PRIORITY 3: if a backgrounded "Optimizing for Apple Watch"
                    // continued task expired mid-pass (device lock / system
                    // reclaim), re-submit a fresh one now that we're foregrounded
                    // so the transcode finishes instead of stalling.
                    if #available(iOS 26.0, *) {
                        WatchOptimizeBackgroundRunner.resumeIfNeeded()
                    }

                    // Re-evaluate backup health on foreground. This is the path
                    // that actually catches things: the periodic timer doesn't
                    // fire while the app is suspended, and "I opened the app"
                    // is the moment a missed schedule becomes visible.
                    Task { @MainActor in await BackupWatchdog.shared.refresh() }

                    // Check for crashed paths when app becomes active
                    checkForCrashedPath()

                    // Check for pending FPE context menu actions
                    checkForPendingCodeEditorAction()
                    checkForPendingMediaGalleryAction()
                    checkForPendingPublicLinkAction()

                    // Drain anything the iOS Share Extension queued while we
                    // were backgrounded.
                    //
                    // `-uiTestResetLaunch` (live UI-test launches only) instead
                    // DISCARDS the queue: the shared App Group survives an app
                    // uninstall, so a stale media-gallery / editor share action
                    // queued by an earlier session would otherwise replay on
                    // every cold launch and bury the real root UI behind a
                    // restored gallery — exactly what blocked live verification.
                    // Production never passes the flag.
                    Task { @MainActor in
                        if ProcessInfo.processInfo.arguments.contains("-uiTestResetLaunch")
                            || ESUITestMode.isActive {
                            _ = SharedData.drainPendingShareActions()
                        } else {
                            ShareEntryDispatcher.drainPendingShareActions()
                        }
                    }

                    // Ensure rclone server is running when returning from background
                    Task {
                        let serverRunning = await Rclone.getInstance().ensureServerRunning()
                        if serverRunning {
                            print("✅ Rclone server confirmed running after returning from background")

                            // Run versioning maintenance in background when app becomes active
                            Task.detached(priority: .utility) {
                                await VersioningMaintenanceManager.shared.performMaintenanceForAllRemotes()
                            }
                        } else {
                            print("⚠️ Failed to restart rclone server after returning from background")
                        }
                    }
                }
            }

            // iPad window support for iOS 26+ (iPadOS 26+)
            if #available(iOS 26.0, *) {
                WindowGroup("Local Files", id: "local-files-window", for: String.self) { $folderName in
                    LocalFilesView(isPresented: .constant(true), bookmarkURL: nil, bookmarkName: folderName ?? "App Documents")
                        .environmentObject(rcloneManager)
                }

                WindowGroup("Remote Files", id: "remote-files-window", for: String.self) { $remoteName in
                    if let remote = remoteName {
                        RemoteFilesView(remote: remote, isPresented: .constant(true))
                            .environmentObject(rcloneManager)
                            .environmentObject(navigationManager)
                    }
                }

                WindowGroup("Text Editor", id: "text-editor-window") {
                    CodeEditorMultiSessionView()
                }
            }
#elseif os(macOS)
        // The MenuBarExtra is extracted into `macMenuBarScene` (below) — partly
        // to keep this large @SceneBuilder body type-checkable, and partly so the
        // screenshot-mode gate (only ONE menu-bar icon) lives in one place.
        macMenuBarScene
        Window("Enter Space — Subscription", id: "paywall-window") {
            PaywallView()
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 1000, height: 750)
        .defaultPosition(.center)
        // Never brought back at launch: no plans screen opens by itself.
        .restorationBehavior(.disabled)
        .handlesExternalEvents(matching: [])
        Window("Miller Suite Plans", id: PaywallView.suiteWindowID) {
            PaywallView(showingSuite: true)
        }
        .defaultSize(width: 1000, height: 750)
        .defaultPosition(.center)
        .restorationBehavior(.disabled)
        .handlesExternalEvents(matching: [])
        Window("Welcome", id: "welcome-window") {
            WelcomeView()
                .environmentObject(rcloneManager)
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 800, height: 550)
        .handlesExternalEvents(matching: [])
        Window("Add New Remote", id: "add-remote-window") {
            AddRemoteWindowRoot()
                .environmentObject(rcloneManager)
        }
        .handlesExternalEvents(matching: [])
        Window("Help", id: "help-window") {
            HelpView(showDoneButton: false)
                .environmentObject(rcloneManager)
        }
        .defaultSize(width: 820, height: 560)
        .handlesExternalEvents(matching: [])
        // Feedback templates + MillerKit's rate/share/translation rows in a
        // REAL window: as a menu-bar app the popover dismisses the moment Mail
        // takes focus, so the support surface must survive losing focus.
        // `Window` (not `WindowGroup`) so repeat opens focus the existing one.
        Window("Support Enter Space", id: "support") {
            SupportWindowView()
        }
        .defaultSize(width: 480, height: 560)
        .handlesExternalEvents(matching: [])
        // A real window, not a sheet. Recovery Confidence is a list of every
        // backup with a per-sync action on each row — a sheet clipped it to the
        // parent window with no title bar, no resize and no way to see past the
        // third sync. `Window` (not `WindowGroup`) so repeat opens focus the one
        // that exists instead of stacking duplicates, matching Help/Theater.
        Window("Recovery Confidence", id: RecoveryConfidenceWindow.id) {
            RecoveryConfidenceView()
                .requiresPlan(.automation)
                .environmentObject(rcloneManager)
        }
        .defaultSize(width: 620, height: 680)
        .handlesExternalEvents(matching: [])
        // The FSKit consent walkthrough. A real window for a stronger reason
        // than the two above: this used to be a `.sheet` on ContentView, and
        // ContentView on macOS lives inside the MenuBarExtra popover. A popover
        // dismisses the moment focus leaves the app — and every step of this
        // flow is "go to System Settings, then come back". The instructions
        // vanished exactly when the user left to follow them, so the one screen
        // whose whole job is to survive a trip out of the app was the one that
        // could not. `Window` (not `WindowGroup`) so a second consent block
        // focuses the window that exists instead of stacking another.
        Window("Enable the File System Extension", id: FSKitOnboardingWindow.id) {
            FSKitOnboardingWindowView()
        }
        .defaultSize(width: 520, height: 580)
        .handlesExternalEvents(matching: [])
        // UNIFIED Time Portal — browses the SOURCE tree across every
        // destination protecting it, instead of one sync at a time. Same
        // reasoning as Recovery Confidence for being a real `Window` and not a
        // sheet: it is a wide table with a per-row destination column and a
        // restore flow, and a sheet clips it to the parent with no title bar
        // and no resize. `Window` (not `WindowGroup`) so repeat opens focus the
        // one that exists.
        Window("Recover a File", id: UnifiedTimePortalWindow.id) {
            UnifiedTimePortalView()
                .requiresPlan(.tools)
                .environmentObject(rcloneManager)
        }
        .defaultSize(width: 940, height: 720)
        .handlesExternalEvents(matching: [])
        .commands {
            // The way IN. Every other route to Time Portal starts from a sync
            // or a remote, which is precisely the per-destination framing this
            // window exists to escape — so the menu command is phrased as the
            // question the user actually has.
            CommandGroup(after: .toolbar) {
                PaidMenuItem(title: String(localized: "Recover a File…")) {
                    openWindow(id: UnifiedTimePortalWindow.id)
                }
                .keyboardShortcut("r", modifiers: [.command, .shift])
                PaidMenuItem(title: String(localized: "Merge Split iCloud Backups…")) {
                    openWindow(id: ICloudReshapeWindow.id)
                }
                Divider()
            }
        }
        // Reshaping a SEEDED iCloud destination so the two-job split can be
        // merged. A real `Window` for the same reason as the two above: it is a
        // long scrolling plan the user must be able to read, resize and leave
        // open. The menu item only OPENS it — nothing in this app starts a
        // reshape without a rendered plan and a per-destination confirmation.
        Window("Merge Split iCloud Backups", id: ICloudReshapeWindow.id) {
            ICloudReshapeView()
                .requiresPlan(.tools)
                .environmentObject(rcloneManager)
        }
        // Size to content: the reshape plan is short when there is nothing to
        // do and long when there is, and a fixed 760pt height left the window
        // two-thirds empty in the common case.
        .defaultSize(width: 720, height: 560)
        .windowResizability(.contentSize)
        .handlesExternalEvents(matching: [])
        WindowGroup("Edit Remote", id: "edit-remote-window", for: EditRemoteTarget.self) { $target in
            if let target = target {
                EditRemoteView(remoteName: target.remoteName, remoteType: target.remoteType)
                    .environmentObject(rcloneManager)
                    .frame(minWidth: 500, minHeight: 400)
            }
        }
        .handlesExternalEvents(matching: [])
        WindowGroup("Rename Remote", id: "rename-remote-window", for: RenameRemoteTarget.self) { $target in
            if let target = target {
                RenameRemoteWindow(target: target)
                    .environmentObject(rcloneManager)
                    .frame(minWidth: 350, minHeight: 200)
            }
        }
        .handlesExternalEvents(matching: [])
        .defaultPosition(.center)
        .defaultSize(width: 400, height: 250)
        // TRUE singleton editor window via `Window` (not `WindowGroup`).
        // WindowGroup spawns a new window every openWindow(id:) call which is
        // exactly what the user doesn't want. `Window` is one-instance: each
        // openWindow(id:) call focuses the existing window OR creates it if
        // it doesn't exist. Tabs inside it are managed by
        // CodeEditorSessionManager.
        Window("Text Editor", id: "text-editor-window") {
            CodeEditorMultiSessionView()
                .frame(minWidth: 720, minHeight: 480)
        }
        .handlesExternalEvents(matching: [])
        .defaultSize(width: 1000, height: 720)
        WindowGroup("Media Gallery", id: "media-gallery-window", for: MediaGalleryTarget.self) { $target in
            if let target = target {
                MediaGalleryWindowView(target: target)
                    .frame(minWidth: 800, minHeight: 600)
            }
        }
        .handlesExternalEvents(matching: [])
        .defaultPosition(.center)
        .defaultSize(width: 1000, height: 700)
        // Theater media center (Phase E: browsing + metadata). Singleton
        // `Window` — no target param, so openWindow(id:) focuses the one
        // instance or creates it. Its own view owns the TheaterLibrary.
        Window("Theater", id: "theater-window") {
            TheaterRootView()
                .environmentObject(rcloneManager)
                .frame(minWidth: 800, minHeight: 560)
        }
        .handlesExternalEvents(matching: [])
        .defaultPosition(.center)
        .defaultSize(width: 1100, height: 760)
        // Photos Library media center (Phase B: timeline / map / albums over
        // the encrypted Media Index). Singleton `Window`, same pattern as
        // Theater — its own view owns the PhotosLibraryCoordinator + store.
        Window("Photos Library", id: "photos-library-window") {
            PhotosLibraryHostView()
                .environmentObject(rcloneManager)
                .frame(minWidth: 800, minHeight: 560)
        }
        .handlesExternalEvents(matching: [])
        .defaultPosition(.center)
        .defaultSize(width: 1100, height: 760)
        // Music library (Artists / Albums / Songs over the encrypted music
        // index). Singleton `Window`, same pattern as Theater.
        Window("Music", id: "music-window") {
            MusicRootView()
                .environmentObject(rcloneManager)
                .frame(minWidth: 720, minHeight: 520)
        }
        .handlesExternalEvents(matching: [])
        .defaultPosition(.center)
        .defaultSize(width: 980, height: 720)
        WindowGroup("Public Link", id: "public-link-window", for: PublicLinkTarget.self) { $target in
            if let target = target {
                PublicLinkWindowView(target: target)
                    .requiresPlan(.tools)
                    .environmentObject(rcloneManager)
            }
        }
        .handlesExternalEvents(matching: [])
        .defaultPosition(.center)
        .defaultSize(width: 500, height: 450)
        WindowGroup("Versioning Settings", id: "versioning-settings-window", for: VersioningSettingsTarget.self) { $target in
            if let target = target {
                RemoteVersioningView(remoteName: target.remoteName)
                    .requiresPlan(.tools)
                    .frame(minWidth: 450, minHeight: 400)
            }
        }
        .handlesExternalEvents(matching: [])
        .defaultPosition(.center)
        .defaultSize(width: 500, height: 500)
        // SSH Keys gets its own first-class window on macOS — far more useful
        // than burying it inside Settings → System.
        WindowGroup("SSH Keys", id: "ssh-keys-window") {
            SSHKeyManagerView()
                .frame(minWidth: 560, minHeight: 480)
        }
        .handlesExternalEvents(matching: [])
        .defaultPosition(.center)
        .defaultSize(width: 640, height: 540)
        WindowGroup("Client Certificates", id: "client-certificates-window") {
            NavigationStack { ClientCertificateManagerView() }
                .environmentObject(EnterSpaceApp.launchRcloneManager)
                .frame(minWidth: 520, minHeight: 420)
        }
        .handlesExternalEvents(matching: [])
        .defaultPosition(.center)
        .defaultSize(width: 600, height: 480)
        WindowGroup("Local Files", id: "local-files-window", for: String.self) { $folderName in
            let bookmarkURL: URL? = {
                guard let name = folderName, name != "App Documents" else {
                    return nil
                }
                // Look up the bookmark by name and resolve its URL
                if let bookmark = BookmarkManager.shared.bookmarks.first(where: { $0.name == name }) {
                    return bookmark.resolveURL()
                }
                return nil
            }()

            LocalFilesView(isPresented: .constant(true), bookmarkURL: bookmarkURL, bookmarkName: folderName ?? "App Documents")
                .environmentObject(rcloneManager)
                .frame(minWidth: 600, minHeight: 400)
        }
        .handlesExternalEvents(matching: [])
        // Transient share-extension folder browser. Same view as the
        // bookmarked-folder window above but keyed on a raw path string
        // so the share dispatcher can hand off a URL whose security
        // scope is held by ShareScopeRetainer (no BookmarkManager
        // round-trip — that path would create a phantom sidebar entry
        // we don't want for one-shot Finder shares).
        WindowGroup("Share Folder", id: "share-local-folder-window", for: String.self) { $folderPath in
            if let folderPath = folderPath, !folderPath.isEmpty {
                // Look up the SAME URL the dispatcher resolved so we
                // inherit its active security scope (held by
                // ShareScopeRetainer). Building a fresh URL from the
                // path string would yield an unscoped URL — sandbox
                // refuses the directory read and the window comes up
                // empty with "couldn't access bookmarked content".
                let url = ShareScopeRetainer.shared.ancestorRetained(for: folderPath)
                    ?? URL(fileURLWithPath: folderPath)
                LocalFilesView(
                    isPresented: .constant(true),
                    bookmarkURL: url,
                    bookmarkName: url.lastPathComponent
                )
                .environmentObject(rcloneManager)
                .frame(minWidth: 600, minHeight: 400)
            } else {
                Text("No folder")
            }
        }
        .handlesExternalEvents(matching: [])
        .defaultSize(width: 720, height: 480)
        // Transient share-extension Secure Drop window. Local-source
        // SecureDropView mirrors what the iOS .sheet path does, but
        // hosted in its own window because there's no ContentView host
        // visible on macOS without the menu-bar popup being open.
        WindowGroup("Secure Drop", id: "share-secure-drop-window", for: ShareSecureDropWindowTarget.self) { $target in
            if let target = target {
                NavigationStack {
                    SecureDropView(localURL: target.url, isDirectory: target.isDirectory)
                        .requiresPlan(.tools)
                        .environmentObject(rcloneManager)
                }
                .frame(minWidth: 540, minHeight: 540)
            } else {
                Text("No file")
            }
        }
        .handlesExternalEvents(matching: [])
        .defaultSize(width: 560, height: 600)
        // Use WindowGroup to enable multiple remote windows
        WindowGroup("Remote Files", id: "remote-files-window", for: String.self) { $remote in
            Group {
                if let remote = remote {
                    // NOTE: this closure re-runs on every scene-graph update, so
                    // `getAndClearPath` MUST be a pure read when nothing is
                    // pending — otherwise its `@Published` write loops the scene
                    // at 100% CPU. See NavigationManager.getAndClearPath.
                    let initialPath = navigationManager.getAndClearPath(for: remote)
                    RemoteFilesView(remote: remote, isPresented: .constant(true), initialPath: initialPath)
                        .environmentObject(rcloneManager)
                        .environmentObject(navigationManager)
                        .frame(minWidth: 600, minHeight: 400)
                        .onAppear {
                            print("✅ REMOTE FILES WINDOW OPENED for remote: \(remote)")
                            print("✅ Initial path: \(initialPath?.absoluteString ?? "none (root)")")
                        }
                } else if let lastRemote = UserDefaults.standard.string(forKey: "LastOpenedRemote") {
                    RemoteFilesView(remote: lastRemote, isPresented: .constant(true))
                        .environmentObject(rcloneManager)
                        .environmentObject(navigationManager)
                        .frame(minWidth: 600, minHeight: 400)
                        .onAppear {
                            print("✅ REMOTE FILES WINDOW OPENED for last remote: \(lastRemote)")
                        }
                } else {
                    Text("No remote selected")
                        .onAppear {
                            print("⚠️ REMOTE FILES WINDOW OPENED but no remote specified")
                        }
                }
            }
        }
        .handlesExternalEvents(matching: [])
        .defaultPosition(.center)
        .defaultSize(width: 800, height: 600)
        Window("Scheduled Syncs", id: "scheduled-syncs-window") {
            ScheduledSyncView()
                .environmentObject(rcloneManager)
        }
        .handlesExternalEvents(matching: [])
        .defaultPosition(.center)
        .defaultSize(width: 600, height: 500)
        // Dedicated wizard window. Sheets attached from views inside the menu
        // bar popover get dismissed with the popover itself, so the wizard has
        // to be a top-level window of its own. ContentView posts the launch
        // notification and openWindow(id:) brings this to front.
        //
        // .windowStyle(.hiddenTitleBar) keeps the traffic-light buttons but
        // drops the title-bar background — the gradient + star field show
        // through underneath the buttons, making the chrome feel like part of
        // the wizard rather than a separate Mac window decoration.
        Window("Set up Backups", id: "backup-setup-wizard-window") {
            BackupSetupWizardView()
                .requiresPlan(.automation)
                .environmentObject(rcloneManager)
        }
        .handlesExternalEvents(matching: [])
        .defaultPosition(.center)
        .defaultSize(width: 720, height: 720)
        .windowStyle(.hiddenTitleBar)
        // Lock the wizard to a sane width range. Without this the user can
        // drag the window out to 2x its content's natural width, leaving a sea
        // of empty gradient next to a card stuck on the left. Min keeps it
        // usable; max keeps it from falling apart visually.
        .windowResizability(.contentSize)
        // Write-routing settings — same popover-can't-host-native-pickers
        // story as the wizard. The LocationPathPicker's path browser uses
        // .sheet which gets torn down by the menu bar popover dismissing on
        // the first click. Putting routing settings in their own window means
        // the path browser, remote dropdown, and Test button all work the way
        // they do in the regular Add/Edit sync flow.
        Window("Files App: Save to Enter Space", id: "write-routing-settings-window") {
            WriteRoutingSettingsWindowHost()
                .environmentObject(rcloneManager)
        }
        .handlesExternalEvents(matching: [])
        .defaultPosition(.center)
        .defaultSize(width: 560, height: 480)
        // Recovery guide window. Same popover-can't-host-sheets story as the
        // wizard — when the wizard is open in its own window, a sheet attached
        // to ContentView wouldn't be visible. A dedicated window guarantees
        // the user actually sees the guide they asked for.
        Window("Recovery", id: "recovery-guide-window") {
            RecoveryGuideView()
        }
        .handlesExternalEvents(matching: [])
        .defaultPosition(.center)
        .defaultSize(width: 640, height: 720)
        // Encrypted remote setup window. Reached from:
        //   - the destinationNotEncrypted backup-health banner CTA, and
        //   - the wizard's 3-2-1 step "Encrypted second remote" button.
        // Same popover-can't-host-sheets reason as the wizard / recovery
        // guide — on macOS the banner lives inside the menu bar popover,
        // and a sheet attached to ContentView would die the moment the
        // popover dismisses. A dedicated window scene survives.
        Window("Encrypted Remote", id: "encrypted-remote-setup-window") {
            EncryptedRemoteSetupView()
                .environmentObject(rcloneManager)
                .frame(minWidth: 480, minHeight: 600)
        }
        .handlesExternalEvents(matching: [])
        .defaultPosition(.center)
        .defaultSize(width: 540, height: 680)
#endif
    }

#if os(macOS)
    /// The menu-bar popover scene, extracted out of `body` so that very large
    /// @SceneBuilder stays type-checkable. In screenshot mode the SwiftUI
    /// MenuBarExtra is gated OFF — the capture build instead shows an AppKit
    /// NSStatusItem + NSPopover (AppDelegate.setupScreenshotMenuBarPopover), which
    /// CAN be opened programmatically — so there is exactly ONE menu-bar icon in
    /// the App Store capture.
    private var macMenuBarScene: some Scene {
        // Insert the SwiftUI MenuBarExtra in production AND for the macOS
        // screenshot FEATURE scenes (gallery/spaceinspector/timeportal/doppel/
        // codeeditor/syncs). For the feature scenes the AppKit Storage popover
        // is NOT built; instead the MenuBarExtra label's onAppear wires
        // AppDelegate.setup(openWindow:) so the AppDelegate can open the feature
        // WINDOW (see openScreenshotWindow). For the Storage popover scenes
        // (home/storage/remotes) the MenuBarExtra is gated OFF and the AppKit
        // NSStatusItem + NSPopover render the hero shot instead — keeping exactly
        // ONE menu-bar icon in that capture.
        MenuBarExtra(isInserted: .constant(
            !EnterSpaceScreenshotMode.isActive
            || !EnterSpaceScreenshotMode.isMacStoragePopoverScene
        )) {
            MacAppLockGate { menuBarPopoverContent }
        } label: {
            menuBarLabel
        }
        .menuBarExtraStyle(.window)
        .onChange(of: scenePhase) { _, newPhase in
            handleMenuBarScenePhase(newPhase)
        }
    }

    @ViewBuilder
    private var menuBarPopoverContent: some View {
        SubscriptionGateView(onUnlocked: { startServicesIfSubscribed() }, freeUsesContent: freeUsesContent) {
            ContentView()
                .environmentObject(rcloneManager)
                .environmentObject(navigationManager)
                .defaultAppStorage(.appGroup)
                .freePlanSurfaces()
                .onReceive(NotificationCenter.default.publisher(for: FreeAccess.didChange)) { _ in
                    handlePlanChange()
                }
                .onAppear {
                    // ContentView appeared (menu bar popup opened)
                    print("📲 ContentView appeared")
                }
        } paywall: {
            // On macOS, show a compact prompt that opens the full paywall window
            VStack(spacing: 16) {
                Image("Logo")
                    .resizable()
                    .aspectRatio(contentMode: .fit)
                    .frame(width: 48, height: 48)
                    .clipShape(RoundedRectangle(cornerRadius: 12))

                Text("Enter Space")
                    .font(.headline)
                    .foregroundStyle(.white)

                Text("Paid plans are optional")
                    .font(.subheadline)
                    .foregroundStyle(.white.opacity(0.7))

                Button("View Plans") {
                    openWindow(id: "paywall-window")
                }
                .buttonStyle(.borderedProminent)

                Button("Restore Purchases") {
                    Task { await SubscriptionManager.shared.restorePurchases() }
                }
                .font(.caption)
                .foregroundStyle(.white.opacity(0.5))
                .buttonStyle(.plain)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .padding(24)
            .background(Color(red: 0.05, green: 0.05, blue: 0.12))
        }
    }

    @ViewBuilder
    private var menuBarLabel: some View {
        MenuBarLogoView(rcloneManager: rcloneManager)
            .onAppear {
                // This runs when the menu bar icon appears (on app launch)
                print("📲 MenuBarLogoView appeared - setting up AppDelegate with openWindow")
                AppDelegate.shared?.setup(openWindow: openWindow, navigationManager: navigationManager)
                setupNotificationDelegate()

                // Screenshot automation (feature scenes): now that openWindow is
                // wired, open the WINDOW for this scene (Remote Files / Media
                // Gallery / Text Editor / Scheduled Syncs). Skip the paywall
                // auto-open entirely so it never covers the capture.
                if EnterSpaceScreenshotMode.isActive {
                    AppDelegate.shared?.openScreenshotWindow(
                        for: EnterSpaceScreenshotMode.scene, attempt: 0)
                    return
                }

            }
    }

    private func handleMenuBarScenePhase(_ newPhase: ScenePhase) {
        if newPhase == .background {
            // Record successful shutdown when app goes to background
            Rclone.getInstance().recordSuccessfulShutdown()
        } else if newPhase == .active {
            // Check for crashed paths when app becomes active
            checkForCrashedPath()

            // Check for pending FPE context menu actions
            checkForPendingCodeEditorAction()
            checkForPendingMediaGalleryAction()
            checkForPendingPublicLinkAction()

            // Drain anything macOS Services / Shortcuts queued while we
            // were inactive (Services run synchronously so usually empty,
            // but kept here for parity with iOS).
            Task { @MainActor in
                ShareEntryDispatcher.drainPendingShareActions()
            }

            // Ensure rclone server is running when returning from background
            Task {
                let serverRunning = await Rclone.getInstance().ensureServerRunning()
                if serverRunning {
                    print("✅ Rclone server confirmed running after returning from background")

                    // Run versioning maintenance in background when app becomes active
                    Task.detached(priority: .utility) {
                        await VersioningMaintenanceManager.shared.performMaintenanceForAllRemotes()
                    }
                } else {
                    print("⚠️ Failed to restart rclone server after returning from background")
                }
            }
        }
    }
#endif

    // MARK: - Helper Functions

    /// Parse FPE path format "remote:path" or "remote/path" into (remote, path) tuple
    private func parseRemotePath(_ fullPath: String) -> (remote: String, path: String) {
        AppShellLogic.parseRemotePath(fullPath)
    }

    private func formatBytes(_ bytes: Int64) -> String {
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        return formatter.string(fromByteCount: bytes)
    }

    private func formatDuration(_ seconds: TimeInterval) -> String {
        AppShellLogic.formatDuration(seconds)
    }
}

#if os(macOS)
/// Screenshot automation: hosts the remote file browser as the primary
/// (auto-opening) window in screenshot mode. Space Inspector / Doppel / Time
/// Portal are presented as **sheets over the file browser** in the real app
/// (RemoteFilesView's `.sheet(isPresented:)` modifiers), NOT as standalone
/// windows — so we render RemoteFilesView and let it auto-present the matching
/// feature sheet (its `showing…` @State is seeded from the screenshot scene).
/// This makes the macOS feature shots match the in-context iOS/iPad ones.
/// A fixed frame is required because RemoteFilesView's List reports an
/// indeterminate ideal height, which a `.contentSize` window can't size from.
/// Root of the add-remote Window scene. Window scenes preserve @State across
/// close/reopen, so without this the next open re-presented the previous
/// flow's finished pages. Changing the identity on `addRemoteFlowFinished`
/// rebuilds NewRemoteView (and its NavigationStack) from scratch.
private struct AddRemoteWindowRoot: View {
    @State private var epoch = UUID()
    var body: some View {
        NewRemoteView()
            .id(epoch)
            .onReceive(NotificationCenter.default.publisher(for: .addRemoteFlowFinished)) { _ in
                epoch = UUID()
            }
    }
}

class AppDelegate: NSObject, NSApplicationDelegate, ObservableObject {
    static var shared: AppDelegate?
    /// Retains the screenshot-mode menu-bar popover + its anchor + manager.
    private var screenshotStatusItem: NSStatusItem?
    private var screenshotPopover: NSPopover?
    private var screenshotRcloneManager: RcloneManager?
    private var screenshotWindow: NSWindow?
    private var openWindowAction: ((String, String) -> Void)?
    private var openMediaGalleryWindow: ((MediaGalleryTarget) -> Void)?
    private var openStringWindow: ((String, String) -> Void)?
    private var openSecureDropWindow: ((ShareSecureDropWindowTarget) -> Void)?
    private var navigationManager: NavigationManager?
    private var openWindows: [NSWindow] = [] // Keep strong references to windows

    /// Retain a window so AppKit doesn't deallocate it when the SwiftUI host's
    /// scope exits. The caller is responsible for releasing it via
    /// `releaseWindow(_:)` (typically wired up to NSWindow.willCloseNotification).
    /// Use this from code outside AppDelegate that needs to spawn a tracked window.
    func retainWindow(_ window: NSWindow) {
        openWindows.append(window)
    }

    /// Drop a window from the retention list. Safe to call multiple times; no-ops
    /// when the window isn't tracked.
    func releaseWindow(_ window: NSWindow) {
        openWindows.removeAll { $0 === window }
    }

    override init() {
        super.init()
        AppDelegate.shared = self
        print("🎯 AppDelegate initialized and stored as shared instance")
    }

    // MARK: - Remote notifications (CloudKit silent push for TV unlock)

    func application(_ application: NSApplication, didReceiveRemoteNotification userInfo: [String: Any]) {
        // Forward to TVUnlockCloudKit. macOS's version of the
        // delegate method has no completion handler (unlike iOS)
        // because macOS doesn't enforce a background-budget window
        // for menu-bar apps.
        _ = TVUnlockCloudKit.shared.handleRemoteNotification(userInfo: userInfo) { _ in }
    }

    func application(_ application: NSApplication, didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data) {
        let tokenHex = deviceToken.map { String(format: "%02x", $0) }.joined()
        print("[AppDelegate] APNs registered: \(tokenHex.prefix(16))…")
    }

    func application(_ application: NSApplication, didFailToRegisterForRemoteNotificationsWithError error: Error) {
        print("[AppDelegate] APNs registration failed: \(error)")
    }

    private var openWindowById: ((String) -> Void)?
    private var hasCheckedWelcome = false

    /// Open a window by id (no value). Used by ShareEntryDispatcher and other
    /// non-SwiftUI call sites that don't have an `@Environment(\.openWindow)`.
    func openWindow(id: String) {
        openWindowById?(id)
    }

    /// Open a SwiftUI `Window` scene by id, waiting for the environment's
    /// openWindow action to exist.
    ///
    /// `openWindowById` is installed by `setup()`, which runs from the
    /// MenuBarExtra label's `onAppear`. A URL that arrives while the app is
    /// still launching therefore reaches `openWindow(id:)` while it is still
    /// nil, and the `?` makes that a SILENT no-op — the deep link simply does
    /// nothing, and whether it works depends on how busy the machine is. That
    /// is not a theoretical race: on a loaded Mac an `enterspace://syncs` sent
    /// right after launch lost every time. Same retry, and for the same
    /// reason, as `openScreenshotWindow(for:attempt:)`.
    func openWindowWhenReady(id: String, attempt: Int = 0) {
        guard openWindowById != nil else {
            if attempt < 60 {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
                    self?.openWindowWhenReady(id: id, attempt: attempt + 1)
                }
            } else {
                print("⚠️ openWindowWhenReady: openWindow never wired for \(id)")
            }
            return
        }
        openWindow(id: id)
        NSApp.activate(ignoringOtherApps: true)
    }

    /// Typed open for the media gallery window.
    func openWindow(id: String, value: MediaGalleryTarget) {
        guard id == "media-gallery-window" else {
            print("⚠️ AppDelegate.openWindow(id:value:) called with unsupported id \(id)")
            return
        }
        openMediaGalleryWindow?(value)
    }

    /// Typed open for windows that take a String value (folder path on
    /// the share-extension folder browser, remote name on the remote
    /// files window). Driven by the same Environment(\.openWindow)
    /// captured during setup; returns false silently if setup hasn't
    /// run yet (rare — only happens during cold launch before the
    /// menu-bar icon's onAppear fires).
    func openWindow(id: String, value: String) {
        openStringWindow?(id, value)
    }

    /// Typed open for the share-extension Secure Drop window.
    func openWindow(id: String, value: ShareSecureDropWindowTarget) {
        guard id == "share-secure-drop-window" else {
            print("⚠️ AppDelegate.openWindow(id:value: ShareSecureDropWindowTarget) called with unsupported id \(id)")
            return
        }
        openSecureDropWindow?(value)
    }

    /// Screenshot automation (macOS): the App Store shots must show the REAL
    /// menu-bar popover, but a SwiftUI `MenuBarExtra` can't be opened
    /// programmatically. So — exactly like Blip's menu-bar capture — we build an
    /// AppKit `NSStatusItem` in the system status bar (using the app's real
    /// menu-bar logo) and an `NSPopover` whose content is `ContentView` (the same
    /// view the real MenuBarExtra hosts), seeded with the screenshot demo data
    /// via the RC interception. The popover is auto-shown and pinned open
    /// (`behavior = .applicationDefined`) so the capture script can `screencapture`
    /// the whole clean desktop with the popover open under the menu bar. The
    /// SwiftUI MenuBarExtra is gated OFF in screenshot mode (see the App body) so
    /// there is exactly ONE menu-bar icon. The status item + popover are retained
    /// in properties so ARC doesn't drop them.
    ///
    /// Scene routing: `home`/`remotes` (and anything ContentView routes itself —
    /// `providers`/`settings`/`gallery`/`welcome` are seeded from
    /// `EnterSpaceScreenshotMode.scene` inside ContentView's @State) all render in
    /// this one popover. The hero shot is the Storage list with the per-location
    /// color-coded usage bars (the default ContentView surface).
    private func setupScreenshotMenuBarPopover() {
        let rclone = RcloneManager()
        screenshotRcloneManager = rclone
        let nav = NavigationManager.shared
        self.navigationManager = nav

        // Status item with the app's real menu-bar logo (trimmed template glyph,
        // same as MenuBarLogoView so the bar icon matches the shipping app).
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = item.button {
            let icon = MenuBarLogoView.trimmedTemplateImage(named: "EnterSpaceSideBarSymbol")
                ?? NSImage(named: "EnterSpaceSideBarSymbol")
            icon?.isTemplate = true
            button.image = icon
        }
        screenshotStatusItem = item

        // Popover hosting ContentView — same content the real MenuBarExtra shows,
        // sized to match the real popover (ContentView ideal ~380×640).
        let popover = NSPopover()
        popover.contentSize = NSSize(width: 400, height: 640)
        popover.behavior = .applicationDefined   // stay pinned open for the capture
        popover.animates = false
        let host = NSHostingController(
            rootView: ContentView()
                .environmentObject(rclone)
                .environmentObject(nav)
                .defaultAppStorage(.appGroup)
        )
        host.view.frame.size = NSSize(width: 400, height: 640)
        popover.contentViewController = host
        screenshotPopover = popover

        // Auto-show, anchored under the menu-bar icon, and keep it open. A short
        // delay lets the status item lay out so `button.bounds` is valid.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
            guard let self, let button = self.screenshotStatusItem?.button else { return }
            NSApp.activate(ignoringOtherApps: true)
            self.screenshotPopover?.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
            // Re-assert open in case anything dismissed it during launch settle.
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
                guard let self, let button = self.screenshotStatusItem?.button,
                      let popover = self.screenshotPopover, !popover.isShown else { return }
                popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
            }
        }
    }

    /// Screenshot automation (macOS): open the WINDOW for a non-storage feature
    /// scene. The owner's directive: only the Storage tab renders in the menu-bar
    /// popover; every other macOS scene is a window capture. Doppel / Space
    /// Inspector / Time Portal open the Remote Files window for "Home NAS" and
    /// auto-present OVER it as sheets (RemoteFilesView seeds its `showing…` @State
    /// from `EnterSpaceScreenshotMode.scene`). Gallery opens the Media Gallery
    /// window at "Media Library" /Photos. Code editor opens the Text Editor
    /// window; syncs opens the Scheduled Syncs window; welcome opens the Welcome
    /// window. The app is an `.accessory` (menu-bar) app, so we activate it and
    /// order the opened window front for the capture.
    ///
    /// Retries until the SwiftUI environment has wired the openWindow actions
    /// (set by `setup()` from the MenuBarExtra label's onAppear).
    func openScreenshotWindow(for scene: String, attempt: Int) {
        guard openWindowById != nil || openWindowAction != nil || openMediaGalleryWindow != nil else {
            if attempt < 40 {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak self] in
                    self?.openScreenshotWindow(for: scene, attempt: attempt + 1)
                }
            } else {
                print("📸 openScreenshotWindow: openWindow never wired for scene \(scene)")
            }
            return
        }
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
        switch scene {
        // Feature views that present as a sheet OVER the Remote Files browser.
        case "doppel", "spaceinspector", "timeportal":
            openWindowAction?("remote-files-window", "Home NAS")
        // Full media gallery slideshow.
        case "gallery":
            openMediaGalleryWindow?(
                MediaGalleryTarget.remote(
                    name: "Media Library",
                    path: "/Photos",
                    title: "Media Library",
                    initialFile: "Orbital Aurora.jpg"))
        case "theater":
            openWindowById?("theater-window")
        case "photos":
            openWindowById?("photos-library-window")
        case "codeeditor":
            openWindowById?("text-editor-window")
        case "syncs":
            openWindowById?("scheduled-syncs-window")
        case "welcome":
            openWindowById?("welcome-window")
        // The provider list (Add New Remote) — a real window on macOS, not a sheet.
        case "providers":
            openWindowById?("add-remote-window")
        // A bare remote file browser (no feature sheet).
        case "files", "remotes":
            openWindowAction?("remote-files-window", "Home NAS")
        default:
            openWindowAction?("remote-files-window", "Home NAS")
        }
        // The feature window may open OFF-SCREEN (SwiftUI creates the NSWindow
        // asynchronously, and the capture run drops the display to 16:10 which can
        // strand a window at its old origin). Repeatedly grab our largest normal
        // window, size it sanely, CENTER it on the main screen, and front it —
        // over several seconds — so the full-desktop screencapture reliably shows
        // it. (screencapture -l<windowid> images empty for an off-screen window.)
        for ms in stride(from: 600, through: 5000, by: 500) {
            DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(ms)) {
                NSApp.activate()
                guard let screen = NSScreen.main else { return }
                let vis = screen.visibleFrame
                let win = NSApp.windows
                    .filter { $0.level == .normal && $0.canBecomeMain && $0.contentView != nil }
                    .max(by: { ($0.frame.width * $0.frame.height) < ($1.frame.width * $1.frame.height) })
                guard let w = win else { return }
                let targetW = min(max(w.frame.width, 1040), vis.width - 80)
                let targetH = min(max(w.frame.height, 700), vis.height - 80)
                let x = vis.minX + (vis.width - targetW) / 2
                let y = vis.minY + (vis.height - targetH) / 2
                w.setFrame(NSRect(x: x, y: y, width: targetW, height: targetH), display: true)
                w.makeKeyAndOrderFront(nil)
            }
        }
    }

    /// Quitting with files still uploading: say so, and let the person wait.
    ///
    /// Files still queued are safe: they sit in the volume's cache and the next launch
    /// uploads them. This asks because a person who copied something and quits expects it
    /// to be on the remote, and because quitting also stops the uploads until then.
    /// A shutdown, restart or logout is never held up by a prompt.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard !Self.isXCTestHost, !Self.quitIsSystemInitiated() else { return .terminateNow }
        let monitor = UploadQueueMonitor.shared
        guard case let .ask(files, bytes) = UploadQueueRules.quitAdvice(monitor.status) else { return .terminateNow }

        let size = ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
        let alert = NSAlert()
        alert.messageText = files == 1 ? "A file is still uploading" : "\(files) files are still uploading"
        alert.informativeText = "\(size) hasn't reached the remote yet. If you quit now, Enter Space finishes uploading "
            + "\(files == 1 ? "it" : "them") the next time it opens. Or wait and Enter Space quits when they're done."
        alert.addButton(withTitle: "Wait, Then Quit")
        alert.addButton(withTitle: "Quit Anyway")
        alert.addButton(withTitle: "Cancel")
        switch alert.runModal() {
        case .alertFirstButtonReturn:
            monitor.quitWhenDrained = true
            return .terminateCancel
        case .alertSecondButtonReturn:
            return .terminateNow
        default:
            return .terminateCancel
        }
    }

    /// True when macOS itself is shutting down, restarting or logging out: the quit Apple
    /// event carries the reason.
    static func quitIsSystemInitiated() -> Bool {
        func code(_ s: String) -> OSType { s.utf8.reduce(0) { ($0 << 8) | OSType($1) } }
        let reasonKey = AEKeyword(code("why?"))
        guard let reason = NSAppleEventManager.shared().currentAppleEvent?
            .attributeDescriptor(forKeyword: reasonKey)?.enumCodeValue else { return false }
        return [code("shut"), code("rest"), code("logo"), code("rlgo")].contains(reason)
    }

    /// Tear the FSKit volume down before we go away.
    ///
    /// Leaving it mounted is not a cosmetic leak: the volume is served by the
    /// in-process vfsbridge, so once this process exits the mount has no server
    /// behind it and every getmntinfo(3) caller on the system — `mount`,
    /// `diskutil`, Finder, and this app on its next launch — blocks forever on
    /// its statfs. Recovering from that state requires killing the FSKit module
    /// process; a user has no way to know that.
    func applicationWillTerminate(_ notification: Notification) {
        // The exit sweep unmounts every volume of ours it finds in the mount
        // table. In a unit-test host that would be the USER'S live volume — the
        // host shares the bundle id, App Group and module identity with the app
        // in their menu bar — so a test run must not touch it. See
        // `isXCTestHost`.
        guard !Self.isXCTestHost else { return }
        // The RC dies with the app; don't leave the extension a stale port.
        SharedData.rcHttpsPort = nil
        FSKitMountManager.shared.teardownSynchronouslyForExit()
    }

    /// True when this process is the host for an XCTest bundle.
    ///
    /// `xcodebuild test` launches this same binary (same bundle id, same App
    /// Group, same registered FSKit module) next to whatever real instance the
    /// user has running. Anything at launch or exit that acts on shared FSKit
    /// state — publishing or clearing the bridge address, mounting, sweeping
    /// the mount table — would act on THEIR volume: the module re-reads the
    /// published address on reconnect, and the exit sweep unmounts what it
    /// finds. Tests never need a mounted volume, so the host does none of it.
    static let isXCTestHost: Bool =
        ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
        || ProcessInfo.processInfo.environment["XCTestBundlePath"] != nil

    /// Bring rclone up and reconcile the FSKit volume at LAUNCH, independent of
    /// any UI render.
    ///
    /// `Rclone.setup()` — which loads the config the vfsbridge resolves remote
    /// names against — is reachable only through `RcloneManager.setupServer()`,
    /// whose single call site is `ContentView.task`. That body does not execute
    /// until the menu-bar popover renders past the subscription gate, so
    /// nothing mounted until the user opened the menu.
    ///
    /// The cheap `desiredFSKitRemotes()` check (a UserDefaults read) gates
    /// everything else, so an install with no FSKit remotes keeps exactly its
    /// previous launch behaviour and pays no new cost — in particular it does
    /// NOT bring rclone up any earlier than before.
    ///
    /// Detached and deliberately not `@MainActor`: `setupServer()` performs
    /// blocking keychain, disk and gomobile work, and holding the main actor
    /// across it freezes the menu bar for the duration — the same class of bug
    /// as the blocking gomobile calls in docs/FSKIT.md §7.2.
    static func startFSKitLaunchMount() {
        // Every branch below logs, including the silent ones. A volume that
        // fails to mount is invisible to the user until they go looking for a
        // folder that isn't there, so `log show --predicate 'subsystem ==
        // "com.blainemiller.ReSpace" && category == "FSKit"'` must be able to
        // answer "why not?" on its own, from a shipping build, with no repro.
        //
        // Each `await` is bracketed by a log on BOTH sides. That is what makes
        // a hang distinguishable from an early return: if "querying consent"
        // appears with no "consent resolved" after it, the await never came
        // back, which no amount of entry/exit logging would have shown.
        FSKitLog.info("launch-mount: begin")
        Task.detached(priority: .userInitiated) {
            let wanted = await FSKitMountManager.desiredFSKitRemotes()
            guard !wanted.isEmpty else {
                FSKitLog.info(
                    "launch-mount: no remotes configured for FSKit — nothing to mount. "
                    + "desiredFSKitRemotes() = [] (configs=\(SharedData.remoteFilesystemConfigs.count), "
                    + "fskitEnabled=\(SharedData.remotesWithFSKitEnabled.joined(separator: ",")), "
                    + "hidden=\(SharedData.hiddenRemoteNames.joined(separator: ","))). Stopping here.")
                return
            }
            FSKitLog.info(
                "launch-mount: \(wanted.count) remote(s) want FSKit: \(wanted.joined(separator: ", "))")

            // Idempotent process-wide: if the popover already rendered and
            // ContentView's instance won the race, the latch inside
            // `setupServer()` turns this into a state-load only, so the user's
            // rclone.conf is not put through a second `updateConfig()` pass.
            FSKitLog.info("launch-mount: starting rclone (setupServer)…")
            await EnterSpaceApp.launchRcloneManager.setupServer()
            FSKitLog.info("launch-mount: rclone setupServer returned")

            // Check consent BEFORE reconciling.
            //
            // Re-signing the appex on update resets FSKit enablement
            // (docs/FSKIT.md §6.1), so a remote that has mounted fine for
            // months silently stops mounting after an update, with no error
            // anywhere and no user action to correlate it with. Without this
            // check the reconcile below just fails into the log.
            FSKitLog.info("launch-mount: querying FSKit consent state…")
            let consent = await FSKitConsent.shared.refresh()
            FSKitLog.info(
                "launch-mount: consent resolved = \(consent) (needsUserAction=\(consent.needsUserAction))")

            if consent.needsUserAction, let first = wanted.first {
                FSKitLog.error(
                    "launch-mount: BLOCKED on user consent (\(consent)). Posting .fskitConsentNeeded "
                    + "for remote '\(first)'. The volume will NOT mount until the module named "
                    + "\"\(await FSKitConsent.shared.moduleDisplayName)\" is enabled in System Settings → "
                    + "General → Login Items & Extensions → File System Extensions.")
                // Latch BEFORE posting. At launch there is no observer yet —
                // ContentView does not exist until the popover first renders —
                // so the post alone is dropped and the user is told nothing.
                await FSKitConsent.shared.noteConsentBlocked(remote: first)
                NotificationCenter.default.post(
                    name: .fskitConsentNeeded, object: nil,
                    userInfo: ["remote": first])
                // Serve the bridge anyway. Consent governs whether we may
                // present a volume, not whether a loopback socket may run, and
                // tying the two together meant the bridge layer was
                // unreachable for inspection exactly when it was misbehaving.
                // See `FSKitMountManager.startBridgeOnly()`.
                await FSKitMountManager.shared.startBridgeOnly()
                return
            }
            FSKitLog.info("launch-mount: consent OK — reconciling \(wanted.count) remote(s)…")
            await FSKitMountManager.shared.reconcile(force: true)
            FSKitLog.info("launch-mount: reconcile returned")
        }
    }

    /// Folders the Finder already shows change only through the File Provider
    /// working set, and the extension checks them on a schedule. The system stops
    /// an idle extension; this nudge relaunches it so the checks keep running.
    static func startWorkingSetHeartbeat() {
        Task.detached(priority: .utility) {
            let domain = NSFileProviderDomain(
                identifier: NSFileProviderDomainIdentifier(rawValue: "ReSpaceFiles"),
                displayName: "Enter Space"
            )
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 120_000_000_000)
                try? await NSFileProviderManager(for: domain)?.signalEnumerator(for: .workingSet)
            }
        }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Keep the App Group's derived state and the container's caches out of
        // Time Machine. Cheap, idempotent, and independent of everything below.
        BackupExclusion.markCacheRoots()
        #if DEBUG && ES_FSKIT_TEST
        // File Provider QA (Scripts/fpe-tests/run.mjs): only with -ESFPESelfTest,
        // only in the isolated test variant, never in a shipping build.
        if FPESelfTest.requestedRunID != nil, !Self.isXCTestHost {
            FPESelfTest.start(setUp: { await EnterSpaceApp.launchRcloneManager.setupServer() },
                              loadRemotes: { EnterSpaceApp.launchRcloneManager.loadRemotes() })
        }
        #endif
        if Self.isXCTestHost || ESUITestMode.isActive {
            // (UI-test mode, DEBUG only: the XCUITest-launched app must not
            // sweep bridge state or ask fskitd for a mount either.)
            // Neither the sweep nor the mount: both act on the App Group and
            // mount table this host shares with the user's running app.
            FSKitLog.info("launch: XCTest host — skipping the stale-bridge sweep and the launch mount")
        } else {
            // App Lock starts locked, so its watch for windows must be in place
            // before any window can appear.
            if !EnterSpaceScreenshotMode.isActive {
                MainActor.assumeIsolated {
                    MacAppLock.shared.start()
                    RemoteLockdownController.shared.start()
                }
            }

            // Drop a bridge address left by a previous process at the earliest
            // possible point. startServicesIfSubscribed() also does this before it
            // mounts, but that only runs once the user is past the subscription
            // gate — a stale file must not sit there advertising a dead port in the
            // meantime, because the FSKit module will act on it if the system
            // decides to activate the module for any reason.
            FSKitMountManager.clearStaleBridgeStateAtLaunch()

            // Mount FSKit volumes from LAUNCH, not from first popover render.
            Self.startFSKitLaunchMount()

            Self.startWorkingSetHeartbeat()
        }

        // Screenshot automation. Per the owner's directive, ONLY the Storage tab
        // (home/storage/remotes) renders in the REAL menu-bar NSPopover (the hero
        // shot — native arrow + vibrancy + per-location usage bars). EVERY other
        // macOS scene is a WINDOW capture: the SwiftUI MenuBarExtra stays inserted
        // for those scenes so its label's onAppear wires AppDelegate.setup →
        // openWindow, and the AppDelegate then opens the matching feature WINDOW
        // (see openScreenshotWindow). Doppel / Space Inspector / Time Portal open
        // the Remote Files window and auto-present OVER it as sheets. Runs BEFORE
        // the single-instance guard so it coexists with the user's real running
        // menu-bar app, and skips push/welcome/CloudKit.
        if EnterSpaceScreenshotMode.isActive {
            EnterSpaceScreenshotMode.injectDemoData()
            if EnterSpaceScreenshotMode.isMacStoragePopoverScene {
                // Storage hero shot: build our own NSStatusItem + NSPopover
                // hosting ContentView (the SwiftUI MenuBarExtra can't be opened
                // programmatically). Stay an .accessory app so there's exactly
                // ONE menu-bar icon + the pinned-open popover in the capture.
                NSApp.setActivationPolicy(.accessory)
                setupScreenshotMenuBarPopover()
            } else {
                // Feature scenes: a WINDOW capture. The SwiftUI MenuBarExtra
                // (still inserted) wires openWindow and opens the feature window;
                // openScreenshotWindow flips us to .regular + fronts the window.
                NSApp.setActivationPolicy(.accessory)
            }
            print("📸 Screenshot mode active (scene \(EnterSpaceScreenshotMode.scene), "
                + "\(EnterSpaceScreenshotMode.isMacStoragePopoverScene ? "popover" : "window"))")
            #if DEBUG
            // XCUITest drives a regular (Dock) app: an accessory-only process
            // never finishes XCTest's launch handshake.
            if ESUITestMode.isActive {
                NSApp.setActivationPolicy(.regular)
                NSApp.activate()
            }
            #endif
            return
        }

        // One-off config rescue: `-EnterSpaceConfigRescue 1` forces an
        // immediate master-config reconciliation (keychain vs iCloud KVS vs
        // the on-disk working copy — most remotes wins, see updateConfig)
        // WITHOUT waiting for the subscription gate or the popover to trigger
        // it. Lets a dev-signed build heal a clobbered master even though it
        // can't validate the App Store receipt and so never starts services.
        if UserDefaults.standard.bool(forKey: "EnterSpaceConfigRescue") {
            DispatchQueue.global(qos: .userInitiated).async {
                let ok = Rclone.getInstance().updateConfig()
                fputs("[ConfigRescue] updateConfig -> \(ok)\n", stderr)
                NSLog("[ConfigRescue] updateConfig -> %@", ok ? "OK" : "FAILED")
            }
        }

        // Single-instance guard. Menu-bar apps are supposed to have at
        // most one instance running per user session, but on dev
        // machines it's easy to end up with two or three: an Xcode
        // Debug build from DerivedData, a CLI-installed Debug build
        // somewhere under /tmp, and the App Store / TestFlight build
        // in /Applications/. Each path is its own LaunchServices
        // record so `open` to one path doesn't activate the others —
        // they all live concurrently and stomp on shared
        // UserDefaults / Keychain state.
        //
        // Strategy: at launch, list every running instance with our
        // bundle identifier. If anyone else is already running,
        // terminate this instance immediately. The "first one wins"
        // rule is fine — the user typically wants whichever menu bar
        // icon they already had, not the new one. They can quit
        // explicitly and relaunch to swap which build is "active."
        //
        // Exemption: a unit-test HOST must never self-terminate — the
        // xcodebuild runner launches this binary alongside whatever real
        // instance the user has in their menu bar, and killing the host
        // aborts the whole test session ("runner exited before
        // establishing connection").
        let isTestHost = Self.isXCTestHost
        let myPid = ProcessInfo.processInfo.processIdentifier
        let myBundleID = Bundle.main.bundleIdentifier ?? "com.blainemiller.ReSpace"
        let others = NSRunningApplication.runningApplications(withBundleIdentifier: myBundleID)
            .filter { $0.processIdentifier != myPid }
        if !others.isEmpty && !isTestHost {
            let pids = others.map { String($0.processIdentifier) }.joined(separator: ", ")
            print("⚠️ Another Enter Space instance is already running (pid \(pids)) — terminating this one")
            NSApp.terminate(nil)
            return
        }

        // Start with menu bar only (no dock icon)
        NSApp.setActivationPolicy(.accessory)
        print("✅ Set activation policy to accessory (menu bar only)")

        // Register for remote notifications so the OS delivers
        // CloudKit silent pushes that wake the app for TV unlock
        // requests. The macOS menu-bar app is essentially always
        // running so this is belt-and-suspenders — KVS observer
        // usually wins the race — but registering means we still get
        // the push if KVS observer missed it (cold-start, restart,
        // etc.).
        NSApplication.shared.registerForRemoteNotifications()

        // Start file-request hosting at LAUNCH, not from ContentView.task —
        // on a menu-bar app the content scene may never appear (background
        // launch), and P2P uploads require the app to be listening. This is
        // idempotent with the ContentView call. (Same background-launch trap
        // that bit Haven's scenePhase-gated music playback.)
        NSLog("🔌 [P2P] applicationDidFinishLaunching → starting FileRequestMonitor")
        Task { @MainActor in FileRequestMonitor.shared.startIfNeeded() }

        // Widgets: start the App-Group snapshot bridge at LAUNCH. Its only
        // callers used to sit inside the iOS-only WindowGroup, so on macOS no
        // snapshot was ever written and the Sync Status widget showed "No
        // scheduled syncs" forever. A menu-bar app may never show a window,
        // so this cannot hang off a view's onAppear either. Idempotent.
        Task { @MainActor in
            WidgetSnapshotBridge.start()
            WidgetSnapshotBridge.refreshAll()
        }

        // Schedule welcome window check after a brief delay to allow SwiftUI to set up
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
            self.checkAndShowWelcomeWindow()
        }

        // Monitor all window open/close events globally
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(windowDidBecomeKey(_:)),
            name: NSWindow.didBecomeKeyNotification,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(windowWillClose(_:)),
            name: NSWindow.willCloseNotification,
            object: nil
        )
    }

    @objc private func windowDidBecomeKey(_ notification: Notification) {
        updateDockIconVisibility()
    }

    @objc private func windowWillClose(_ notification: Notification) {
        // Delay slightly to allow window to close before counting
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
            self.updateDockIconVisibility()
        }
    }

    private func updateDockIconVisibility() {
        // Count all visible windows (excluding the menu bar extra window)
        let visibleWindowCount = NSApp.windows.filter { window in
            // Exclude menu bar extra windows and hidden windows
            window.isVisible &&
            window.level != .statusBar &&
            window.title != "" &&
            !window.title.isEmpty
        }.count

        print("📊 Visible window count: \(visibleWindowCount)")

        if visibleWindowCount > 0 {
            // Show dock icon when there are visible windows
            if NSApp.activationPolicy() != .regular {
                NSApp.setActivationPolicy(.regular)
                NSApp.activate()
                print("✅ Dock icon shown (windows open)")
            }
        } else {
            // Hide dock icon when no windows are open
            if NSApp.activationPolicy() != .accessory {
                NSApp.setActivationPolicy(.accessory)
                print("✅ Dock icon hidden (no windows open)")
            }
        }
    }

    func setup(openWindow: OpenWindowAction, navigationManager: NavigationManager) {
        print("🔧 AppDelegate setup called with openWindow action")
        self.navigationManager = navigationManager
        // Store the openWindow action for windows with value parameter
        self.openWindowAction = { windowId, value in
            openWindow(id: windowId, value: value)
        }
        // Typed action for the media gallery window. Stored separately because
        // OpenWindowAction is not generic over the value type.
        self.openMediaGalleryWindow = { target in
            openWindow(id: "media-gallery-window", value: target)
        }
        // Typed action for windows that take a String — e.g. the
        // share-extension folder browser keyed on a path string.
        self.openStringWindow = { id, value in
            openWindow(id: id, value: value)
        }
        // Typed action for the share-extension Secure Drop window.
        self.openSecureDropWindow = { target in
            openWindow(id: "share-secure-drop-window", value: target)
        }
        // Install the macOS Services provider now that AppDelegate is fully
        // wired. The provider is @MainActor-isolated; setup() is called from
        // the SwiftUI scene which already runs on the main actor at runtime,
        // but we hop explicitly so the compiler's actor checker is happy.
        Task { @MainActor in
            EnterSpaceServicesProvider.install()
        }
        // Store the openWindow action for windows without value parameter
        self.openWindowById = { windowId in
            openWindow(id: windowId)
        }

        // Check if we need to show welcome window now that we have openWindow
        checkAndShowWelcomeWindow()
    }

    private func checkAndShowWelcomeWindow() {
        guard !hasCheckedWelcome else { return }

        // Need openWindowById to be set first (set by SwiftUI in setup())
        guard let openById = openWindowById else {
            print("⏳ Waiting for openWindowById to be set...")
            return
        }

        hasCheckedWelcome = true

        // Only show welcome window if user hasn't dismissed it before
        if !UserDefaults.standard.bool(forKey: "HasSeenWelcomeGuide") {
            print("🎉 Opening welcome window (first launch)")
            openById("welcome-window")
        } else {
            print("✅ Welcome window already seen, skipping")
        }
    }

    /// Core Spotlight result taps arrive as NSUserActivity continuations on
    /// macOS (the SwiftUI onContinueUserActivity path doesn't fire for a
    /// MenuBarExtra app). Route them through the same window-opening logic
    /// as enterspace:// deep links.
    func application(
        _ application: NSApplication,
        continue userActivity: NSUserActivity,
        restorationHandler: @escaping ([any NSUserActivityRestoring]) -> Void
    ) -> Bool {
        if userActivity.activityType == CSSearchableItemActionType {
            Task { @MainActor in
                MacAppLock.shared.whenUnlocked {
                    SpotlightIndexManager.handleSpotlightUserActivity(userActivity)
                }
            }
            return true
        }
        return false
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        print("🔗 ========== AppDelegate received URLs ==========")
        print("🔗 Number of URLs: \(urls.count)")

        // Pre-pass: if there's a queued share-extension action, retain
        // ALL delivered file URLs in ShareScopeRetainer before the
        // drain runs — the drain's resolveActionURL looks them up by
        // path. We don't try to per-URL match against queued paths
        // because macOS rewrites /var/... ↔ /private/var/... between
        // the share extension and the host process, so identity
        // comparison is brittle. Bulk-retain + path-resolve via the
        // retainer's standardization is robust. Cross-bundle bookmarks
        // DON'T grant access on macOS, so this Launch-Services handoff
        // (NSWorkspace.open(_:withApplicationAt:configuration:) from the
        // extension) is the only zero-copy path for share-extension
        // folders.
        let hasQueuedShareActions = !SharedData.peekPendingShareActionPaths().isEmpty
        let shareDeliveryURLs = hasQueuedShareActions
            ? urls.filter { $0.isFileURL }
            : []
        if !shareDeliveryURLs.isEmpty {
            Task { @MainActor in
                for url in shareDeliveryURLs {
                    ShareScopeRetainer.shared.retain(url)
                }
                ShareEntryDispatcher.drainPendingShareActions()
            }
        }
        // A locked app acts on nothing from outside until it is unlocked. The
        // file grants that arrived with the URLs are taken now, while they hold.
        if MacAppLock.shared.isLocked {
            for url in urls where url.isFileURL {
                MainActor.assumeIsolated { ShareScopeRetainer.shared.retain(url) }
            }
            MacAppLock.shared.whenUnlocked { [weak self] in
                self?.application(application, open: urls)
            }
            return
        }
        let shareDeliverySet = Set(shareDeliveryURLs.map { $0.standardizedFileURL.path })

        for url in urls {
            print("🔗 Processing URL: \(url)")
            print("🔗 URL absoluteString: \(url.absoluteString)")
            print("🔗 URL scheme: \(url.scheme ?? "none")")
            print("🔗 URL host: \(url.host ?? "none")")
            print("🔗 URL path: \(url.path)")

            // Already handled by the share-extension drain above.
            if url.isFileURL, shareDeliverySet.contains(url.standardizedFileURL.path) {
                continue
            }

            // Finder "Open With Enter Space" sends a plain file:// URL — route
            // those through the Services provider so we get the same behavior
            // as the right-click → Services → "Open in Code Editor / Media
            // Gallery / Add Folder Bookmark" flow. This is the macOS analog
            // of the iOS share extension.
            if url.isFileURL {
                Task { @MainActor in
                    EnterSpaceServicesProvider.shared.openFromFinder(url: url)
                }
                continue
            }

            // Parse enterspace: URLs
            guard url.scheme == "enterspace" else {
                print("⚠️ Invalid URL scheme: \(url.scheme ?? "none")")
                continue
            }

            print("✅ URL scheme is 'enterspace'")

            // Every host is classified by DeepLinkRoute — the one table, shared
            // with the iOS path in processDeepLink. What a route DOES is still
            // macOS's business (Time Portal opens its own NSWindow here where
            // iOS posts a notification); which hosts are KNOWN is no longer
            // decided separately on each platform.
            guard let route = DeepLinkRoute.route(
                for: url, configuredRemotes: DeepLinkRoute.configuredRemoteNames()) else {
                print("⚠️ Not an enterspace URL — ignoring")
                continue
            }

            let remote: String
            let path: String

            switch route {
            case .shareEntry(let host):
                // Finder Services / Shortcuts handing us a local path. Same
                // dispatcher the iOS Share Extension path uses.
                print("📱 Share-entry URL detected (\(host)) - dispatching")
                Task { @MainActor in
                    _ = ShareEntryDispatcher.handleURL(url)
                }
                continue

            case .shareDrained:
                // Share Extension wake-up. On iOS the scenePhase=.active
                // transition triggers the drain; on macOS the app is a
                // MenuBarExtra and never gets that transition unless the user
                // clicks the menu-bar icon — so the drain is explicit here.
                // Activating Finder→Share menu is the user-intent signal we
                // need to bring the app forward.
                print("🔗 share-drained wake-up — activating + draining queue")
                NSApp.activate()
                Task { @MainActor in
                    ShareEntryDispatcher.drainPendingShareActions()
                }
                continue

            case .fpeAction(let host):
                // Handled here rather than by SwiftUI's onOpenURL, which never
                // fires once the AppDelegate has taken the URL.
                print("📱 FPE action URL detected (\(host)) - handling in AppDelegate")
                handleFPEActionURL(url)
                continue

            case .settingsSection(let section):
                // Widget taps and Shortcuts: open Settings and expand a
                // disclosure section. AdvancedSettingsView_macOS observes this.
                print("⚙️ Settings-section deeplink received → \(section)")
                DispatchQueue.main.async {
                    NSApp.activate()
                    NotificationCenter.default.post(
                        name: .openSettingsSection,
                        object: nil,
                        userInfo: ["section": section]
                    )
                }
                continue

            case .scheduledSyncDetail(let syncId):
                // Sync Status widget tap → open the scheduled-syncs window and
                // surface the specific sync's detail / most-recent run results.
                print("🔁 Scheduled-sync deeplink (macOS) for id: \(syncId ?? "nil")")
                if let syncId, !syncId.isEmpty {
                    DispatchQueue.main.async {
                        self.openWindow(id: "scheduled-syncs-window")
                        NSApp.activate()
                        // Let a freshly-created window's .onReceive wire up
                        // before the detail-open notification fires.
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                            NotificationCenter.default.post(
                                name: .openScheduledSyncDetail,
                                object: nil,
                                userInfo: ["scheduledSyncId": syncId]
                            )
                        }
                    }
                }
                continue

            case .scheduledSyncs:
                // The window itself, with no sync singled out. Deep links can
                // land mid-launch, so this waits for openWindow to be wired
                // rather than dropping the request.
                print("🔁 Scheduled-syncs deeplink (macOS) — opening the window")
                DispatchQueue.main.async {
                    self.openWindowWhenReady(id: "scheduled-syncs-window")
                }
                continue

            case .activate:
                // Bare `enterspace://`, or the File Provider UI's "Open Enter
                // Space" button. Coming forward is the whole request.
                print("🔗 Activate-only deeplink — bringing the app forward")
                NSApp.activate()
                continue

            case .unknownHost(let host):
                // Deliberately inert. This is where `enterspace://syncs` used
                // to fall through to "connect to a remote called syncs", open
                // an empty browser and raise a server-connection alert.
                print("⚠️ Unknown deeplink host '\(host)' — no remote by that name; ignoring")
                continue

            case .remote(let name, let remotePath):
                remote = name
                path = remotePath
            }

            print("📂 Extracted remote (decoded): '\(remote)'")
            print("📂 Extracted path (decoded): '\(path)'")

            // Store the path for this remote using NavigationManager.shared directly
            print("💾 Storing path in NavigationManager.shared...")
            print("💾 Path to store: '\(path)'")

            if let pathURL = URL(string: path) {
                NavigationManager.shared.setPendingPath(pathURL, for: remote)
                print("💾 ✅ Path stored successfully in NavigationManager.shared")
            } else {
                print("💾 ❌ Failed to create URL from path: '\(path)'")
            }

            // Open window directly using NSWindow
            DispatchQueue.main.async {
                print("🪟 AppDelegate: Creating window for remote '\(remote)'")

                let initialPath = NavigationManager.shared.getAndClearPath(for: remote)
                print("🪟 Retrieved initial path from NavigationManager.shared: \(initialPath?.absoluteString ?? "none (root)")")

                // Create the window directly
                let remoteFilesView = RemoteFilesView(
                    remote: remote,
                    isPresented: .constant(true),
                    initialPath: initialPath
                )
                .environmentObject(RcloneManager())
                .environmentObject(NavigationManager.shared)
                .frame(minWidth: 600, minHeight: 400)

                let hostingController = NSHostingController(rootView: remoteFilesView)

                let window = NSWindow(contentViewController: hostingController)
                // Use display name without device prefix
                let displayName = DeviceIdentifier.shared.removePrefix(from: remote) ?? remote
                window.title = "Remote Files - \(displayName)"
                window.setContentSize(NSSize(width: 800, height: 600))
                window.styleMask = [.titled, .closable, .resizable, .miniaturizable]
                window.center()

                // Keep strong reference to prevent deallocation
                self.openWindows.append(window)

                // Set up window close handler to remove from array.
                // Delay removal to let AppKit finish close animations — immediate removal
                // causes _NSWindowTransformAnimation dealloc crashes (EXC_BAD_ACCESS).
                NotificationCenter.default.addObserver(
                    forName: NSWindow.willCloseNotification,
                    object: window,
                    queue: .main
                ) { notification in
                    if let closingWindow = notification.object as? NSWindow {
                        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
                            self.openWindows.removeAll { $0 === closingWindow }
                            print("🗑️ Removed closed window from openWindows array")
                        }
                    }
                }

                window.makeKeyAndOrderFront(nil)

                // Activate app
                NSApplication.shared.activate(ignoringOtherApps: true)

                print("✅ Window created and shown for remote: \(remote) at path: \(initialPath?.path ?? "/")")
            }
        }

        print("🔗 ========== AppDelegate URL processing COMPLETED ==========")
    }

    /// Handle FPE action URLs (code-editor, media-gallery, public-link)
    private func handleFPEActionURL(_ url: URL) {
        // Parse remote/path format from FPE (e.g., "B2/lestone/Documents/file.txt")
        guard let request = AppShellLogic.fpeActionRequest(from: url) else {
            print("⚠️ FPE action URL missing host or path parameter")
            return
        }
        let host = request.host, remote = request.remote, path = request.path
        print("📱 FPE action: \(host), remote: \(remote), path: \(path)")

        switch host {
        case "code-editor":
            DispatchQueue.main.async {
                NotificationCenter.default.post(
                    name: .openCodeEditorFromFPE,
                    object: nil,
                    userInfo: ["remote": remote, "path": path]
                )
            }
        case "media-gallery":
            DispatchQueue.main.async {
                NotificationCenter.default.post(
                    name: .openMediaGalleryFromFPE,
                    object: nil,
                    userInfo: ["remote": remote, "path": path]
                )
            }
        case "request-files":
            // Reached on macOS now that the host table is shared; previously
            // `request-files` was known only to the iOS router, so on macOS it
            // fell through to remote navigation. ContentView's receiver is
            // cross-platform, so posting is all this needs to do.
            DispatchQueue.main.async {
                NotificationCenter.default.post(
                    name: .openRequestFilesFromFPE,
                    object: nil,
                    userInfo: ["remote": remote, "path": path]
                )
            }
        case "public-link":
            #if os(macOS)
            // On macOS, open the public link window directly (ContentView might not be active)
            Task { @MainActor in
                let target = PublicLinkTarget.remote(name: remote, path: path)
                let fileName = (path as NSString).lastPathComponent

                // Create RcloneManager and ensure server is running
                let rcloneManager = RcloneManager()
                await rcloneManager.setupServer()

                let publicLinkView = PublicLinkWindowView(target: target)
                    .requiresPlan(.tools, onClose: { NSApp.keyWindow?.performClose(nil) })
                    .environmentObject(rcloneManager)
                    .frame(minWidth: 400, minHeight: 300)

                let hostingController = NSHostingController(rootView: publicLinkView)

                let window = NSWindow(contentViewController: hostingController)
                window.title = "Public Link - \(fileName)"
                window.setContentSize(NSSize(width: 500, height: 400))
                window.styleMask = [.titled, .closable, .resizable]
                window.center()

                // Keep strong reference to prevent deallocation
                AppDelegate.shared?.openWindows.append(window)

                // Delay removal to let AppKit finish close animations
                NotificationCenter.default.addObserver(
                    forName: NSWindow.willCloseNotification,
                    object: window,
                    queue: .main
                ) { notification in
                    if let closingWindow = notification.object as? NSWindow {
                        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
                            AppDelegate.shared?.openWindows.removeAll { $0 === closingWindow }
                            print("🗑️ Removed closed public link window from openWindows array")
                        }
                    }
                }

                window.makeKeyAndOrderFront(nil)
                NSApplication.shared.activate(ignoringOtherApps: true)

                print("✅ Public link window created for \(remote):\(path)")
            }
            #else
            DispatchQueue.main.async {
                NotificationCenter.default.post(
                    name: .openPublicLinkFromFPE,
                    object: nil,
                    userInfo: ["remote": remote, "path": path]
                )
            }
            #endif
        case "timeportal":
            #if os(macOS)
            // On macOS, open the Time Portal window directly
            Task { @MainActor in
                // Open Time Portal in folder browse mode (not single-file mode)
                // The path from FPE is the folder/file the user right-clicked on
                let displayName = (path as NSString).lastPathComponent

                // Use the path as currentPath for folder browsing
                // Don't set selectedFilePath - that would show single-file version history
                let timePortalView = TimePortalView(
                    remoteName: remote,
                    currentPath: path,
                    selectedFilePath: nil  // nil = folder browse mode with timeline scrubber
                )
                .requiresPlan(.tools, onClose: { NSApp.keyWindow?.performClose(nil) })
                .frame(minWidth: 600, minHeight: 500)

                let hostingController = NSHostingController(rootView: timePortalView)

                let window = NSWindow(contentViewController: hostingController)
                window.title = "Time Portal - \(displayName)"
                window.setContentSize(NSSize(width: 700, height: 600))
                window.styleMask = [.titled, .closable, .resizable, .miniaturizable]
                window.center()

                // Keep strong reference to prevent deallocation
                AppDelegate.shared?.openWindows.append(window)

                // Delay removal to let AppKit finish close animations
                NotificationCenter.default.addObserver(
                    forName: NSWindow.willCloseNotification,
                    object: window,
                    queue: .main
                ) { notification in
                    if let closingWindow = notification.object as? NSWindow {
                        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
                            AppDelegate.shared?.openWindows.removeAll { $0 === closingWindow }
                            print("🗑️ Removed closed Time Portal window from openWindows array")
                        }
                    }
                }

                window.makeKeyAndOrderFront(nil)
                NSApplication.shared.activate(ignoringOtherApps: true)

                print("✅ Time Portal window created for \(remote):\(path)")
            }
            #else
            DispatchQueue.main.async {
                NotificationCenter.default.post(
                    name: .openTimePortalFromFPE,
                    object: nil,
                    userInfo: ["remote": remote, "path": path]
                )
            }
            #endif
        default:
            print("⚠️ Unknown FPE action: \(host)")
        }
    }

    private func parseRemotePath(_ fullPath: String) -> (remote: String, path: String) {
        AppShellLogic.parseRemotePath(fullPath)
    }
}
#endif

class NotificationDelegate: NSObject, ObservableObject, UNUserNotificationCenterDelegate {
    
    // Handle notification actions
    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse, withCompletionHandler completionHandler: @escaping () -> Void) {
        
        print("📱 Notification action received: \(response.actionIdentifier)")
        print("📱 Notification identifier: \(response.notification.request.identifier)")
        
        switch response.actionIdentifier {
        case "RESTART_ACTION":
            print("✅ User confirmed File Provider restart via notification - posting notification")
            
            // Use main queue to ensure proper delivery
            DispatchQueue.main.async {
                NotificationCenter.default.post(
                    name: .fileProviderRestartConfirmed, 
                    object: nil,
                    userInfo: ["source": "notification"]
                )
                print("📤 Posted fileProviderRestartConfirmed notification")
            }
            
        case "CANCEL_ACTION":
            print("❌ User cancelled File Provider restart")

        #if os(macOS)
        case UploadQueueMonitor.saveCopiesAction:
            // Files that keep failing to upload: copy them, folders kept, to the recovery
            // folder, and show it. They also stay queued and keep retrying.
            Task { @MainActor in
                if let result = await UploadQueueMonitor.shared.saveCopies() {
                    NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: result.dest, isDirectory: true)])
                }
            }
        #endif
            
        case UNNotificationDefaultActionIdentifier:
            print("👆 User tapped the notification body")
            // Check for URL in userInfo (from FPE action notifications)
            if let urlString = response.notification.request.content.userInfo["url"] as? String,
               let url = URL(string: urlString) {
                print("🔗 Opening URL from notification: \(urlString)")
                DispatchQueue.main.async {
                    #if os(iOS)
                    UIApplication.shared.open(url)
                    #elseif os(macOS)
                    NSWorkspace.shared.open(url)
                    #endif
                }
            }

        default:
            print("❓ Unknown action identifier: \(response.actionIdentifier)")
        }
        
        completionHandler()
    }
    
    // Handle notifications while app is in foreground
    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification, withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        print("📱 Will present notification: \(notification.request.identifier)")
        // Screenshot automation: never show notification banners over a capture.
        if EnterSpaceScreenshotMode.isActive { completionHandler([]); return }
        // Show the notification even when the app is in the foreground
        completionHandler([.banner, .sound])
    }
}

extension Notification.Name {
    static let documentImported = Notification.Name("documentImported")
    static let fileProviderRestartConfirmed = Notification.Name("fileProviderRestartConfirmed")
    static let showFileProviderActionSheet = Notification.Name("showFileProviderActionSheet")
    static let openRemoteWindow = Notification.Name("openRemoteWindow")
    static let fileProviderCrashDetected = Notification.Name("fileProviderCrashDetected")
    static let openSyncDetails = Notification.Name("openSyncDetails")
    /// Sync Status widget tap → open a specific scheduled sync's detail /
    /// most-recent run results. userInfo["scheduledSyncId"] is the sync's UUID.
    static let openScheduledSyncDetail = Notification.Name("openScheduledSyncDetail")
    /// Open the scheduled-syncs surface itself, with no single sync selected —
    /// `enterspace://syncs` (and its `sync` / `scheduled-syncs` spellings).
    /// macOS opens the window straight from the AppDelegate; on iOS ContentView
    /// observes this and raises the sheet.
    static let openScheduledSyncs = Notification.Name("openScheduledSyncs")
    static let rcloneConfigChanged = Notification.Name("rcloneConfigChanged")
    /// A scheduled sync finished a run that ACTUALLY WROTE files.
    ///
    /// userInfo:
    ///   "remote": String?  destination remote (nil = local destination)
    ///   "path":   String   destination path
    ///   "syncID": UUID     the sync that ran
    ///
    /// Deliberately dumb: `ScheduledSyncManager` knows nothing about the photo
    /// index or Theater and holds no reference to either. Consumers decide for
    /// themselves whether the write landed inside a folder they index. Posting
    /// is fire-and-forget, so there's no cycle to break.
    static let scheduledSyncDidWriteFiles = Notification.Name("scheduledSyncDidWriteFiles")
    static let openCodeEditorFromFPE = Notification.Name("openCodeEditorFromFPE")
    static let openMediaGalleryFromFPE = Notification.Name("openMediaGalleryFromFPE")
    static let openPublicLinkFromFPE = Notification.Name("openPublicLinkFromFPE")
    static let openRequestFilesFromFPE = Notification.Name("openRequestFilesFromFPE")
    static let openCodeEditorInRemoteView = Notification.Name("openCodeEditorInRemoteView")
    static let openMediaGalleryInRemoteView = Notification.Name("openMediaGalleryInRemoteView")
    static let openPublicLinkInRemoteView = Notification.Name("openPublicLinkInRemoteView")
    static let openTimePortalFromFPE = Notification.Name("openTimePortalFromFPE")
    /// Widget tap → open the in-app Settings surface and expand a section.
    /// userInfo["section"] is "bandwidth" or "sync".
    static let openSettingsSection = Notification.Name("openSettingsSection")
}

// Navigation manager to coordinate path navigation across windows
class NavigationManager: ObservableObject {
    static let shared = NavigationManager()

    @Published private var pendingPaths: [String: URL] = [:]

    private init() {}

    func setPendingPath(_ path: URL, for remote: String) {
        pendingPaths[remote] = path
    }

    func getAndClearPath(for remote: String) -> URL? {
        // IMPORTANT: only WRITE `pendingPaths` when there's actually a value to
        // clear. This method is called from the `remote-files-window`
        // WindowGroup's ViewBuilder closure on every scene-graph evaluation.
        // `pendingPaths` is `@Published`, and a Swift property observer fires on
        // every *assignment* — not only on value change — so an unconditional
        // `removeValue(forKey:)` re-sent `objectWillChange` even when the key was
        // absent. Because `navigationManager` is a scene-level `@StateObject`,
        // that republish re-invalidated the scene, which re-ran this closure,
        // which republished again: a synchronous 100%-main-thread loop that
        // starved the async file-list load (window stuck on "Loading files…").
        // Guarding the mutation makes the common "nothing pending" path a pure
        // read, so the scene settles. See the matching note at the WindowGroup.
        guard let path = pendingPaths[remote] else { return nil }
        pendingPaths.removeValue(forKey: remote)
        return path
    }
}

#if os(macOS)
// Menu bar logo view: sharp vector glyph, spinner, optional status indicators.
struct MenuBarLogoView: View {
    @StateObject private var syncManager = ScheduledSyncManager.shared
    @ObservedObject private var status = MenuBarStatusModel.shared
    @ObservedObject var rcloneManager: RcloneManager
    @State private var currentFrame: Int = 0
    @State private var staticSource: MenuBarGlyph.Source?
    @State private var syncSource: MenuBarGlyph.Source?
    @State private var isAnimating = false
    @State private var animationTask: Task<Void, Never>?

    let totalFrames = 24

    var body: some View {
        let isSyncing = !syncManager.activeExecutions.isEmpty || status.isUploading
        let badges = status.badgeSymbols

        let columns = status.statusColumns
        Group {
            if isSyncing, let src = syncSource {
                Image(nsImage: MenuBarGlyph.image(
                    src,
                    degrees: -CGFloat(currentFrame) * (360.0 / CGFloat(totalFrames)),
                    badges: badges, columns: columns))
            } else if let src = staticSource {
                Image(nsImage: MenuBarGlyph.image(src, degrees: 0, badges: badges, columns: columns))
            } else {
                Image("EnterSpaceSideBarSymbol")
            }
        }
        .onAppear {
            // Frames are drawn from the vector symbol at the menu bar's own
            // pixel density (see MenuBarGlyph), never from a cached bitmap.
            staticSource = MenuBarGlyph.source(named: "EnterSpaceSideBarSymbol")
            syncSource = MenuBarGlyph.source(named: "MenuBarSyncSymbol")
            status.start(rcloneManager: rcloneManager)
            if isSyncing && !isAnimating {
                isAnimating = true
                startAnimationLoop()
            }
        }
        .onChange(of: isSyncing) { _, syncing in
            if syncing && !isAnimating {
                isAnimating = true
                startAnimationLoop()
            } else if !syncing {
                isAnimating = false
                animationTask?.cancel()
                animationTask = nil
                currentFrame = 0
            }
        }
    }

    private func startAnimationLoop() {
        animationTask?.cancel()
        animationTask = Task { @MainActor in
            while isAnimating && !Task.isCancelled {
                try? await Task.sleep(nanoseconds: UInt64(1_000_000_000 / 12))
                guard isAnimating, !Task.isCancelled else { break }
                currentFrame = (currentFrame + 1) % totalFrames
            }
        }
    }

    /// Load a (template) image asset, crop away its transparent margins, and
    /// return a near-square template image with a small uniform padding so the
    /// glyph fills the menu bar instead of floating tiny in a padded canvas.
    /// Returns nil if the asset can't be loaded or appears fully transparent.
    static func trimmedTemplateImage(named name: String, edgePaddingFraction: CGFloat = 0.08) -> NSImage? {
        guard let src = NSImage(named: name) else { return nil }

        // Rasterize at a modest fixed resolution to locate the opaque bounds.
        let aspect = src.size.height > 0 ? src.size.width / src.size.height : 1
        let pxH = 96
        let pxW = max(1, Int((CGFloat(pxH) * aspect).rounded()))
        guard let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: pxW, pixelsHigh: pxH,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
        ) else { return nil }
        rep.size = NSSize(width: pxW, height: pxH)

        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        src.draw(in: NSRect(x: 0, y: 0, width: pxW, height: pxH),
                 from: .zero, operation: .copy, fraction: 1.0)
        NSGraphicsContext.restoreGraphicsState()

        // Find the alpha bounding box. colorAt uses a top-left pixel origin.
        var minX = pxW, minY = pxH, maxX = -1, maxY = -1
        for y in 0..<pxH {
            for x in 0..<pxW {
                if let c = rep.colorAt(x: x, y: y), c.alphaComponent > 0.02 {
                    if x < minX { minX = x }
                    if x > maxX { maxX = x }
                    if y < minY { minY = y }
                    if y > maxY { maxY = y }
                }
            }
        }
        guard maxX >= minX, maxY >= minY else { return nil }

        // Convert the pixel bbox into the source image's point space. NSImage's
        // draw(from:) rect is bottom-left origin, so flip Y.
        let sw = src.size.width, sh = src.size.height
        let cropX = CGFloat(minX) / CGFloat(pxW) * sw
        let cropW = CGFloat(maxX - minX + 1) / CGFloat(pxW) * sw
        let cropYBottom = CGFloat(pxH - 1 - maxY) / CGFloat(pxH) * sh
        let cropH = CGFloat(maxY - minY + 1) / CGFloat(pxH) * sh
        let fromRect = NSRect(x: cropX, y: cropYBottom, width: cropW, height: cropH)

        // Square canvas sized to the larger crop dimension plus uniform padding,
        // glyph centered. MenuBarExtra scales this to the bar height.
        let side = max(cropW, cropH)
        let pad = side * edgePaddingFraction
        let canvas = side + pad * 2
        let out = NSImage(size: NSSize(width: canvas, height: canvas))
        out.lockFocus()
        let drawRect = NSRect(
            x: (canvas - cropW) / 2,
            y: (canvas - cropH) / 2,
            width: cropW, height: cropH
        )
        src.draw(in: drawRect, from: fromRect, operation: .sourceOver, fraction: 1.0)
        out.unlockFocus()
        out.isTemplate = true
        return out
    }
}
#endif
