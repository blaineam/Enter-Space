//
//  RcloneManager.swift
//  Enter Space
//
//  Created by Blaine Miller on 5/19/25.
//

import Foundation
import Combine
#if canImport(FileProvider)
import FileProvider
#endif
import SwiftUI
import Alamofire
import os


class RcloneManager: ObservableObject {
    @Published var remotes: [Remote] = [] {
        didSet {
            #if !FILE_PROVIDER_EXTENSION
            // Streams to LAN file shares use fewer connections. (The File
            // Provider extension doesn't stream video or build that file.)
            StreamConnectionPolicy.update(remotes.compactMap { remote in
                remote.name.map { (name: $0, type: remote.type, target: remote.underlyingTarget) }
            })
            #endif
        }
    }
    /// True after the first `loadRemotes` attempt completes (regardless of
    /// whether it succeeded). Views that need to gate "show nothing until
    /// remotes have been queried at least once" should observe this — the
    /// backup-health banner does, so encryption checks against an empty
    /// remotes array don't briefly flash a false-positive "destination not
    /// encrypted" recommendation while remotes are still loading.
    @Published var hasAttemptedRemotesLoad: Bool = false
    /// User-visible providers — those allowed in the "Add Remote" UI.
    /// Excluded provider types are filtered out so users can't add them
    /// from scratch (they'd hit auth / sandbox restrictions in-app).
    @Published var providers: [Provider] = []
    /// Unfiltered provider list — used by the Edit Remote UI and any code
    /// that has to render a remote whose type is excluded from "Add". A
    /// user with an iCloud Drive entry in rclone.conf still needs the
    /// schema to render the edit form, even though we don't let them
    /// create one through the app.
    @Published var allProviders: [Provider] = []
    @Published var config: String = ""
    @Published var files: [String: [File]] = [:]
    private var firstRun: Bool = false

    // Guard to prevent multiple concurrent setupServer calls
    private var isSettingUp: Bool = false
    /// Internal (not private) so tests that host views whose `.task` calls
    /// `setupServer()` can mark setup done and keep the host from starting the
    /// real rclone server and registering File Provider domains.
    var hasCompletedSetup: Bool = false

    // MARK: - LinkSharing Support Cache

    /// Cache of remote names that support LinkSharing (dynamically fetched)
    private var linkSharingCache: [String: Bool] = [:]

    /// Static list of provider types known to support LinkSharing (from rclone documentation)
    /// This is used as a fallback when dynamic fetching isn't available
    private static let knownLinkSharingProviders: Set<String> = [
        "fichier",      // 1Fichier
        "s3",           // Amazon S3 (and S3-compatible)
        "b2",           // Backblaze B2
        "box",          // Box
        "dropbox",      // Dropbox
        "filescom",     // Files.com
        "gofile",       // Gofile
        "drive",        // Google Drive
        "internetarchive", // Internet Archive
        "jottacloud",   // Jottacloud
        "koofr",        // Koofr
        "mailru",       // Mail.ru Cloud
        "mega",         // Mega
        "onedrive",     // Microsoft OneDrive
        "pcloud",       // pCloud
        "pikpak",       // PikPak
        "pixeldrain",   // Pixeldrain
        "premiumizeme", // premiumize.me
        "seafile",      // Seafile
        "sugarsync",    // SugarSync
        "storj",        // Storj
        "yandex",       // Yandex Disk
    ]
    
    // Computed property that filters out bookmark aliases and hidden remotes for display
    var displayRemotes: [Remote] {
        let bookmarkAliases = getBookmarkAliasNamesFromiCloud()
        return remotes.filter { remote in
            guard let remoteName = remote.name else { return true }
            // Filter out bookmark aliases
            if bookmarkAliases.contains(remoteName) { return false }
            // Filter out hidden remotes (in developer mode)
            if SharedData.isRemoteHidden(remoteName) { return false }
            // Filter out internal remotes
            if remoteName.hasSuffix(".flash-previewer") { return false }
            if remoteName.hasPrefix(".enter-space-serve-") { return false }
            // Filter out device-specific local-folder bookmarks that don't belong to this device.
            // These are file:// scheme bookmarks tied to a specific device's filesystem,
            // so showing another device's (or, on tvOS where there's no user filesystem, any)
            // entry would just take the user to a remote that can't resolve.
            if DeviceIdentifier.isDeviceSpecificRemote(remoteName),
               !DeviceIdentifier.shared.belongsToThisDevice(remoteName) {
                return false
            }
            #if os(tvOS)
            // tvOS has no user-accessible local filesystem, so device-specific
            // bookmarks (local folder shortcuts from iPhone/Mac) are never useful.
            if DeviceIdentifier.isDeviceSpecificRemote(remoteName) { return false }
            #endif
            return true
        }
    }

    // All remotes including hidden ones (for developer mode context menus)
    var allDisplayRemotes: [Remote] {
        let bookmarkAliases = getBookmarkAliasNamesFromiCloud()
        return remotes.filter { remote in
            guard let remoteName = remote.name else { return true }
            if bookmarkAliases.contains(remoteName) { return false }
            // Filter out internal remotes
            if remoteName.hasSuffix(".flash-previewer") { return false }
            if remoteName.hasPrefix(".enter-space-serve-") { return false }
            return true
        }
    }
    
    // Local method to get bookmark aliases from iCloud (avoids dependency on BookmarkManager)
    private func getBookmarkAliasNamesFromiCloud() -> [String] {
        // Screenshot automation: skip iCloud KVS (it prompts for Apple Account).
        if EnterSpaceScreenshotMode.isActive { return [] }
        guard let aliasData = ICloudKVSGate.dataFallingBackToAppGroup(forKey: "enter-space-bookmark-aliases"),
              let aliases = try? JSONDecoder().decode([String].self, from: aliasData) else {
            return []
        }
        
        return aliases
    }

    private var cancellables = Set<AnyCancellable>()

    /// The slow retry after `loadRemotes` ran out of quick attempts: how many
    /// it has made, and whether one is already waiting. Main thread only.
    private var slowRemoteRetries = 0
    private var slowRemoteRetryPending = false

    init() {
        // Server setup is now handled by ContentView.task
        // This prevents duplicate startup calls
    }

    /// Process-wide latch for the side-effecting half of `setupServer()`.
    ///
    /// `isSettingUp` / `hasCompletedSetup` are per-INSTANCE, and a running app
    /// has more than one `RcloneManager`: ContentView owns a `@StateObject`
    /// one, and (as of the launch-time FSKit mount) the app layer needs rclone
    /// up before any view has rendered. Two instances would each pass their own
    /// instance guard and call `Rclone.setup()` twice — meaning two
    /// `updateConfig()` passes over the user's rclone.conf, two `start()` calls
    /// and two `registerDomains()` sweeps. Only the first caller may do that.
    private static let setupLatch = OSAllocatedUnfairLock(initialState: false)

    /// Claim the right to perform process-wide rclone bring-up.
    /// Returns false when another instance already owns it.
    private static func claimProcessSetup() -> Bool {
        setupLatch.withLock { alreadyClaimed in
            if alreadyClaimed { return false }
            alreadyClaimed = true
            return true
        }
    }

    func setupServer() async {
        // Screenshot automation: never start the rclone server or touch the
        // keychain (the keychain read pops a SecurityAgent password prompt over
        // the capture). Demo remotes come from the RC interception via loadRemotes.
        if EnterSpaceScreenshotMode.isActive {
            hasCompletedSetup = true
            loadRemotes()
            return
        }
        // Guard against concurrent or duplicate calls
        guard !isSettingUp && !hasCompletedSetup else {
            print("⏭️ [RcloneManager] Skipping setupServer - already \(isSettingUp ? "in progress" : "completed")")
            return
        }

        // Another instance already brought rclone up for this process. Do NOT
        // repeat the bring-up, but DO populate this instance's published state
        // — its views still need remotes and providers to render.
        guard Self.claimProcessSetup() else {
            print("⏭️ [RcloneManager] rclone already set up by another instance — loading state only")
            isSettingUp = true
            defer { isSettingUp = false }
            loadRemotes()
            loadProviders()
            applyBandwidthLimit()
            hasCompletedSetup = true
            return
        }

        isSettingUp = true
        defer { isSettingUp = false }

        print("🚀 [RcloneManager] Starting server setup...")

        // Initialize rclone (config path, scrypt cache, etc.) BEFORE starting server
        Rclone.getInstance().setup()

        // Get or generate password (automatically rotates if expired)
        let password = Rclone.getInstance().getOrGenerateSharedPassword()

        // Start the rclone RC server with the password
        Rclone.getInstance().start(pass: password)

        // Start periodic health checks to auto-restart server if it crashes
        Rclone.getInstance().startPeriodicHealthChecks()
        print("🏥 [RcloneManager] Started periodic health checks (auto-restart on crash)")

        // Wait a moment for the server to fully initialize
        try? await Task.sleep(nanoseconds: 500_000_000) // 0.5 seconds

        // Now perform operations that depend on the server being ready
        self.checkForInstallOrUpdate()
        // Register domains early (before loadRemotes) so the system picks up the new FPE binary.
        // On firstRun (version change), this removes all domains and re-adds, forcing a fresh FPE load.
        self.registerDomains()
        self.loadRemotes()
        self.loadProviders()
        SharedData.shouldRefresh = true

        // Apply saved bandwidth limit
        applyBandwidthLimit()

        hasCompletedSetup = true
        print("✅ [RcloneManager] Server setup completed")
        // Native-FSKit reconcile on launch is triggered from the macOS app layer
        // (ContentView) — it must not live in this shared file, which is also
        // compiled into the File Provider extension (no ServeManager there).

        // Read FPE diagnostics after a delay to see if FPE is alive
        Task {
            try? await Task.sleep(nanoseconds: 5_000_000_000)
            let diag = UserDefaults(suiteName: ESAppGroup.id)
            diag?.synchronize()
            fputs("[STARTUP-DIAG] fpe_init: \(diag?.string(forKey: "fpe_diag_init") ?? "nil")\n", stderr)
            fputs("[STARTUP-DIAG] fpe_changes: \(diag?.string(forKey: "fpe_diag_changes") ?? "nil")\n", stderr)
            fputs("[STARTUP-DIAG] fpe_step1: \(diag?.string(forKey: "fpe_diag_step1") ?? "nil")\n", stderr)
            fputs("[STARTUP-DIAG] fpe_step3: \(diag?.string(forKey: "fpe_diag_step3") ?? "nil")\n", stderr)
            fputs("[STARTUP-DIAG] fpe_step4: \(diag?.string(forKey: "fpe_diag_step4") ?? "nil")\n", stderr)
            fputs("[STARTUP-DIAG] fpe_result: \(diag?.string(forKey: "fpe_last_enum_result") ?? "nil")\n", stderr)
        }
    }

    /// Force a server restart (for config changes)
    func restartServer() async {
        hasCompletedSetup = false
        await setupServer()
    }

    /// Lightweight config reload — re-reads config from Keychain/iCloud KVS
    /// and reloads the remote list without a full server restart.
    func reloadConfig() {
        let rclone = Rclone.getInstance()
        #if os(tvOS)
        // A purged config file, or an empty list over stored remotes, reloads
        // even when the synced copies have not moved.
        let seeded = rclone.tvSeedConfigFileIfNeeded()
        let synced = rclone.updateConfig()
        let lost = hasAttemptedRemotesLoad && remotes.isEmpty && !rclone.tvStoredRemoteNames.isEmpty
        // One more forced reload per refresh while the list stays empty.
        if lost { tvEmptyAnswerReloads = min(tvEmptyAnswerReloads, 2) }
        let updated = synced || seeded || lost
        #else
        let updated = rclone.updateConfig()
        #endif
        if updated {
            print("🔄 [RcloneManager] Config updated on disk, reloading into rclone")
            // Use the native Go binding to reload config from disk into rclone's
            // in-memory state. This is the same call used during initial setup()
            // and is reliable, unlike the RC API config/setpath endpoint.
            rclone.reloadConfigFromDisk()
            print("✅ [RcloneManager] Config reloaded into rclone")
            loadRemotes()
            SharedData.shouldRefresh = true
        } else {
            print("🔄 [RcloneManager] No config changes detected")
        }
    }

    #if os(tvOS)
    private var tvEmptyAnswerReloads = 0

    /// Settings > Sync from iCloud: reconcile and reload even if nothing moved.
    func forceReloadConfig() {
        tvEmptyAnswerReloads = 0
        Rclone.getInstance().tvForceReload()
        loadRemotes()
        SharedData.shouldRefresh = true
    }

    /// rclone answered with no remotes. When a stored copy still has some,
    /// reload and ask again instead of showing nothing. Returns true when the
    /// empty answer must be ignored.
    func tvIgnoreEmptyAnswer(retry: @escaping @MainActor () -> Void) -> Bool {
        let rclone = Rclone.getInstance()
        let stored = rclone.tvStoredRemoteNames.count
        guard stored > 0 else { return false }
        tvEvidenceLog("[LoadRemotes] empty config/dump with \(stored) stored remotes, "
            + "reloads=\(tvEmptyAnswerReloads) shown=\(remotes.count)")
        if tvEmptyAnswerReloads < 3 {
            tvEmptyAnswerReloads += 1
            rclone.tvForceReload()
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                retry()
            }
            return true
        }
        // Out of retries: keep the list already on screen, if there is one.
        return !remotes.isEmpty
    }

    /// The parsed `config/dump`, or an error. A write built on a failed or
    /// empty dump would persist fewer remotes than the user has.
    nonisolated static func tvConfigDictionary(fromDump dump: String?, error: Error?,
                                               hasStoredRemotes: Bool) throws -> [String: Any] {
        func failure(_ reason: String) -> NSError {
            NSError(domain: "RcloneManager", code: -5, userInfo: [
                NSLocalizedDescriptionKey: String(localized: "Failed to load configuration: \(reason)")])
        }
        if let error { throw failure(error.localizedDescription) }
        guard let data = dump?.data(using: .utf8),
              let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              !(dict.isEmpty && hasStoredRemotes) else {
            throw failure("config/dump")
        }
        return dict
    }
    #endif

    private func applyBandwidthLimit() {
        struct BwlimitRequest: Encodable {
            let rate: String
        }

        struct BwlimitResponse: Decodable {
            let bytesPerSecond: Int64?
            let rate: String?
        }

        let rate = UserDefaults.appGroup.string(forKey: "bandwidthLimit") ?? "off"
        let request = BwlimitRequest(rate: rate.isEmpty ? "off" : rate)

        guard let jsonData = try? JSONEncoder().encode(request) else {
            print("❌ Failed to encode bandwidth limit request")
            return
        }

        Rclone.getInstance().request(
            queryString: "core/bwlimit",
            jsonData: jsonData,
            timeout: 5,
            decodeAs: BwlimitResponse.self
        ) { (result: BwlimitResponse?, error) in
            if let error = error {
                print("❌ Failed to apply bandwidth limit on startup: \(error)")
            } else if let result = result {
                print("✅ Bandwidth limit applied on startup: \(result.rate ?? "off") (\(result.bytesPerSecond ?? 0) bytes/sec)")
            }
        }
    }
    
    func checkForInstallOrUpdate() {
        let currentVersion = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0"
        let currentBuild = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "1"
        let currentVersionBuild = "\(currentVersion) (\(currentBuild))"
        let lastVersion = SharedData.defaultsGroup?.string(forKey: "lastAppVersion")
        if lastVersion == nil {
            firstRun = true
        } else if lastVersion != currentVersionBuild {
            firstRun = true
        }
        SharedData.defaultsGroup?.set(currentVersionBuild, forKey: "lastAppVersion")

        // Also detect binary changes (same version but recompiled, e.g. debug builds).
        // This ensures the FPE domain is re-registered so iOS loads the new extension binary.
        if let executableURL = Bundle.main.executableURL,
           let attrs = try? FileManager.default.attributesOfItem(atPath: executableURL.path),
           let modDate = attrs[.modificationDate] as? Date {
            let modKey = "lastAppBinaryModDate"
            let lastMod = SharedData.defaultsGroup?.double(forKey: modKey) ?? 0
            let currentMod = modDate.timeIntervalSince1970
            if abs(currentMod - lastMod) > 1 {
                firstRun = true
            }
            SharedData.defaultsGroup?.set(currentMod, forKey: modKey)
        }

        SharedData.defaultsGroup?.synchronize()
    }
    
    func registerDomains() {
        #if canImport(FileProvider)
        // Never from a test host: it runs under the production identity, so
        // this would add (and flag a refresh of) the user's real File Provider
        // domain — the same rule `loadRemotes` follows for the enabled list.
        guard NSClassFromString("XCTestCase") == nil else {
            print("⚠️ [RegisterDomains] Test host — not touching the File Provider domains")
            return
        }
        Task {
            // An update (or a new local build) used to remove every domain first.
            // That throws away the domain's local state, including edits that
            // haven't uploaded yet, and re-downloads everything. The system already
            // runs the new extension after an update, and the extension's sync
            // anchor changes with the build, so folders are listed again. (Not
            // reimportItems: it drops the database and hands every downloaded file
            // back as a create, which re-uploads it.)
            firstRun = false

            let domainIdentifier = NSFileProviderDomainIdentifier(rawValue: "ReSpaceFiles")
            let domain = NSFileProviderDomain(identifier: domainIdentifier, displayName: "Enter Space")
            do {
                try await NSFileProviderManager.add(domain)
                fputs("[RegisterDomains] Added domain \(domain.identifier.rawValue)\n", stderr)
            } catch {
                fputs("[RegisterDomains] Failed to add domain: \(error)\n", stderr)
            }
            SharedData.shouldRefresh = true
        }
        #endif
    }

    /// Takes remotes the user deleted out of the File Provider list and tells the
    /// extension, so their folders leave Finder/Files. Covers a delete made here, a
    /// delete on another device, and names left behind by builds that never removed them.
    private func forgetDeletedRemotes(configured: Set<String>) {
        #if !os(tvOS)
        guard NSClassFromString("XCTestCase") == nil, !EnterSpaceScreenshotMode.isActive else { return }
        Task.detached(priority: .utility) {
            let gone = FileProviderLogic.deletedEnabledRemotes(enabled: SharedData.enabledRemotes,
                                                               configured: configured,
                                                               deleted: Rclone.getInstance().deletedRemoteNames())
            guard !gone.isEmpty else { return }
            print("🗑️ [LoadRemotes] Removing \(gone.count) deleted remote(s) from Files: \(gone.joined(separator: ", "))")
            SharedData.forgetDeletedRemotes(gone)
            let domain = NSFileProviderDomain(identifier: NSFileProviderDomainIdentifier(rawValue: "ReSpaceFiles"), displayName: "Enter Space")
            guard let manager = NSFileProviderManager(for: domain) else { return }
            try? await manager.signalEnumerator(for: .workingSet)
            try? await manager.signalEnumerator(for: .rootContainer)
        }
        #endif
    }

    #if canImport(FileProvider)
    /// Removes the Enter Space domains without losing edits that haven't uploaded
    /// yet: the system moves those files to a folder instead of deleting them.
    /// Removes the Files/Finder domains and registers them again.
    ///
    /// The system's own state for a domain can get stuck — the location shows
    /// "Syncing with Enter Space Paused", the root keeps listing remotes that
    /// are switched off, and downloads fail without ever reaching the
    /// extension. Nothing the extension does clears that; re-creating the
    /// domain does. On iOS this was unreachable: the confirmation dialog
    /// existed but nothing ever presented it.
    @MainActor
    static func restartFileProviderDomains(_ manager: RcloneManager) async throws {
        try await removeDomainsKeepingUnsyncedEdits()
        try await Task.sleep(nanoseconds: 2_000_000_000)
        SharedData.shouldRefresh = true
        manager.registerDomains()
    }

    static func removeDomainsKeepingUnsyncedEdits() async throws {
        for domain in try await NSFileProviderManager.domains() {
            #if os(macOS)
            if let kept = try await NSFileProviderManager.remove(domain, mode: .preserveDirtyUserData) {
                print("🗂️ Unsynced edits from \(domain.displayName) were kept at \(kept.path)")
            }
            #else
            // iOS has no preserving removal mode. This path only runs when the
            // user asks to restart the Files extension.
            try await NSFileProviderManager.remove(domain)
            #endif
        }
        // The system's database for the domain is gone; the folder tracker's records
        // of what it held are stale. See FolderChangeStore.clearAllOnDisk.
        FolderChangeStore.clearAllOnDisk(
            directory: FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: ESAppGroup.id)?
                .appendingPathComponent("Library/Application Support/fpe-folder-snapshots", isDirectory: true))
    }
    #endif
    
    
    func loadRemotes(retryCount: Int = 0) {
        let maxRetries = 3
        let retryDelay: TimeInterval = 0.5

        print("📋 [LoadRemotes] Requesting config/dump from rclone (attempt \(retryCount + 1)/\(maxRetries + 1))")

        Rclone.getInstance().request(queryString: "config/dump", jsonData: nil, timeout: 30, decodeAs: RemoteList.self) { [weak self] (list, error) in
            guard let self = self else { return }

            if let error = error {
                print("❌ [LoadRemotes] Failed to read remotes (attempt \(retryCount + 1)/\(maxRetries + 1)): \(error)")

                // Retry if we haven't exceeded max retries
                if retryCount < maxRetries {
                    DispatchQueue.main.asyncAfter(deadline: .now() + retryDelay) {
                        self.loadRemotes(retryCount: retryCount + 1)
                    }
                } else {
                    // Out of retries — mark the load as "attempted" so consumers
                    // gating on hasAttemptedRemotesLoad don't wait forever. The
                    // user has no remotes from the app's perspective; banners
                    // and other UI surfaces should now render their empty-state
                    // recommendations.
                    DispatchQueue.main.async {
                        self.hasAttemptedRemotesLoad = true
                        self.scheduleSlowRemoteRetry()
                    }
                }
                return
            }

            if let remotes = list?.remotes {
                DispatchQueue.main.async { self.slowRemoteRetries = 0 }
                let remoteNames = remotes.compactMap { $0.name }.joined(separator: ", ")
                print("📋 [LoadRemotes] Received \(remotes.count) remotes from rclone: [\(remoteNames)]")
                fputs("[LoadRemotes] config/dump returned \(remotes.count) remotes: [\(remoteNames)]\n", stderr)

                DispatchQueue.main.async {
                    print("📋 [LoadRemotes] Updating UI with \(remotes.count) remotes on main thread")

                    // PRUNING THE USER'S SELECTION NEEDS A TRUSTWORTHY LIST.
                    //
                    // This drops any enabled remote that is not in the answer
                    // rclone just gave — which is right when the answer is
                    // real, and destructive when it is not. A test run, a
                    // config that could not be decrypted, an RC server that
                    // came back empty: each produces "no remotes", and this
                    // then quietly switched off every storage location the user
                    // had enabled for the File Provider. Reported exactly that
                    // way: "every time my tests run they erase what storage
                    // locations I had enabled".
                    //
                    // An empty answer is not evidence that the user's remotes
                    // are gone. Same rule as everywhere else in this app:
                    // absence is not deletion.
                    #if os(tvOS)
                    if !remotes.isEmpty {
                        self.tvEmptyAnswerReloads = 0
                    } else if self.tvIgnoreEmptyAnswer(retry: { self.loadRemotes() }) {
                        self.hasAttemptedRemotesLoad = true
                        return
                    }
                    #endif

                    guard !remotes.isEmpty else {
                        print("⚠️ [LoadRemotes] Empty remote list — leaving the enabled selection alone")
                        self.remotes = remotes
                        self.hasAttemptedRemotesLoad = true
                        return
                    }

                    // And never from a test host. Tests share this app group
                    // with the real app, so a suite that loads remotes at all
                    // is writing to the user's live settings; it has no
                    // business changing what they enabled.
                    guard NSClassFromString("XCTestCase") == nil else {
                        print("⚠️ [LoadRemotes] Test host — not touching the enabled selection")
                        self.remotes = remotes
                        self.hasAttemptedRemotesLoad = true
                        return
                    }

                    // A PARTIAL ANSWER IS NOT A DELETION EITHER.
                    //
                    // This used to REWRITE the user's enabled list to only the
                    // names present in the answer rclone just gave. The empty
                    // case was already guarded above, for exactly the right
                    // reason — but a partial answer destroys the selection just
                    // as thoroughly and had no guard at all. And partial
                    // answers happened: until it was fixed, saving any file
                    // named rclone.conf in the in-app editor pushed THAT file's
                    // contents into the canonical store, so a stale copy with
                    // fewer remotes became the config, config/dump returned the
                    // smaller set, and every enabled remote missing from it was
                    // switched off. Reported as "what remotes i enabled seems
                    // to get cleared sometimes".
                    //
                    // An absent entry is now kept unless a tombstone says the
                    // remote was deleted, because losing the user's intent can't
                    // be undone: nothing records what it used to be. A deleted
                    // name can't stay either: the root keeps listing a folder
                    // whose every listing fails.
                    let missing = SharedData.enabledRemotes.filter { name in
                        !remotes.contains(where: { $0.name == name })
                    }
                    if !missing.isEmpty {
                        print("ℹ️ [LoadRemotes] \(missing.count) enabled remote(s) absent from this "
                              + "answer: \(missing.joined(separator: ", "))")
                        self.forgetDeletedRemotes(configured: Set(remotes.compactMap(\.name)))
                    }
                    self.remotes = remotes
                    // Set both atomically with the remotes assignment so any
                    // view observing both publishers sees a consistent state.
                    self.hasAttemptedRemotesLoad = true
                    print("✅ [LoadRemotes] UI update complete. remotes array now contains \(self.remotes.count) items")
                }
                self.registerDomains()
            } else {
                print("❌ [LoadRemotes] Failed to read remotes: no remotes in response")

                // Retry if we haven't exceeded max retries
                if retryCount < maxRetries {
                    DispatchQueue.main.asyncAfter(deadline: .now() + retryDelay) {
                        self.loadRemotes(retryCount: retryCount + 1)
                    }
                } else {
                    DispatchQueue.main.async {
                        self.hasAttemptedRemotesLoad = true
                        self.scheduleSlowRemoteRetry()
                    }
                }
            }
        }
    }

    /// rclone didn't answer within the quick attempts — keep asking, more
    /// slowly, until it does.
    ///
    /// The quick attempts cover about two seconds after the server starts.
    /// A launch that takes longer (a large or encrypted config, the iCloud
    /// sync service slow to answer, the engine restarting after a crash)
    /// used to leave the remote list empty for the rest of the session: the
    /// Storage menu showed only App Documents although rclone.conf held
    /// every remote. Reported that way from 7.4.0.
    private func scheduleSlowRemoteRetry() {
        guard !slowRemoteRetryPending else { return }
        slowRemoteRetryPending = true
        let delay = Self.slowRemoteRetryDelay(attempt: slowRemoteRetries)
        slowRemoteRetries += 1
        print("⏳ [LoadRemotes] rclone not answering yet — trying again in \(Int(delay)) s")
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self else { return }
            self.slowRemoteRetryPending = false
            self.loadRemotes(retryCount: 3)
        }
    }

    /// 2, 4, 8, 16, 30, 30… seconds.
    static func slowRemoteRetryDelay(attempt: Int) -> TimeInterval {
        min(30, pow(2, Double(min(attempt, 5)) + 1))
    }
    
    func loadProviders(retryCount: Int = 0) {
        let maxRetries = 3
        let retryDelay: TimeInterval = 0.5

        Rclone.getInstance().request(queryString: "config/providers", jsonData: nil, timeout: 5, decodeAs: Providers.self) { [weak self] decoded, error in
            guard let self = self else { return }

            if let providers = decoded?.providers {
                DispatchQueue.main.async {
                    // Keep the unfiltered list around so the Edit Remote UI
                    // can render iCloud / Proton / etc. when the user has
                    // those configured manually in rclone.conf.
                    self.allProviders = providers
                    let filteredProviders = providers.filter { provider in
                        let isExcluded = Provider.isExcludedProviderType(provider.prefix)
                        if isExcluded {
                            print("Filtering out excluded provider from Add UI: \(provider.name) (prefix: \(provider.prefix))")
                        }
                        return !isExcluded
                    }
                    self.providers = filteredProviders
                    print("Loaded \(filteredProviders.count) Add-UI providers (\(providers.count) total in rclone, \(providers.count - filteredProviders.count) edit-only)")
                }
            } else if let error = error {
                print("Error loading providers (attempt \(retryCount + 1)/\(maxRetries + 1)): \(error)")

                // Retry if we haven't exceeded max retries
                if retryCount < maxRetries {
                    DispatchQueue.main.asyncAfter(deadline: .now() + retryDelay) {
                        self.loadProviders(retryCount: retryCount + 1)
                    }
                }
            }
        }
    }
    
    /// One step of rclone's non-interactive config state machine.
    struct RcConfigOut: Decodable {
        struct RcOption: Decodable {
            let Name: String?
        }
        let State: String?
        let Option: RcOption?
        let Error: String?
    }

    /// POST a config/create or config/update step and decode the ConfigOut
    /// continuation (State/Option/Error). Blocks for the duration of OAuth
    /// when the step runs it, hence the infinite timeout.
    private func rcConfigStep(what: String, json: [String: Any]) async throws -> RcConfigOut {
        let data = try JSONSerialization.data(withJSONObject: json)
        return try await withCheckedThrowingContinuation { (cont: CheckedContinuation<RcConfigOut, Error>) in
            Rclone.getInstance().request(queryString: what, jsonData: data, timeout: .infinity, decodeAs: RcConfigOut.self) { result, error in
                if let error = error {
                    cont.resume(throwing: error)
                } else {
                    cont.resume(returning: result ?? RcConfigOut(State: nil, Option: nil, Error: nil))
                }
            }
        }
    }

    func createRemote(name: String, type: String, parameters: [String: Any]) async throws {
        // Drive rclone's config state machine in NON-INTERACTIVE mode.
        //
        // In interactive mode (the default when no `opt` is supplied) rclone's
        // backend Config() tries to read post-OAuth answers — e.g. OneDrive's
        // "choose drive type" / drive selection, or a provider's remaining
        // required questions — from stdin. librclone has no stdin, so the call
        // blocks (or errors) and the `SaveConfig()` that rclone runs after each
        // state never executes. The freshly-authorized remote, including its
        // OAuth token, is therefore never persisted: config/dump comes back
        // without it, the post-auth flow can't find the remote to finish
        // configuring, and the user is left re-running OAuth forever.
        //
        // With nonInteractive, rclone performs OAuth, persists the remote+token,
        // and RETURNS the next question instead of blocking. The app then
        // completes any provider-specific selections (drive id, team, etc.) via
        // the post-auth config flow, writing them directly into the config.
        // Make sure the in-app rclone RC server is actually up before starting an
        // OAuth / config-create round-trip. If the app was relaunched (e.g. after
        // a crash) the server may not be running yet — that surfaces to the user
        // as "server is not available" the moment the provider hands its token
        // back. ensureServerRunning() starts it (and waits) if needed.
        guard await Rclone.getInstance().ensureServerRunning() else {
            throw NSError(domain: "RcloneManager", code: -3,
                          userInfo: [NSLocalizedDescriptionKey: "The rclone server is not available. Please try adding the remote again."])
        }

        // Drive rclone's config state machine non-interactively. The FIRST
        // response for an OAuth provider is the "use web browser to
        // automatically authenticate?" QUESTION (state *oauth-islocal) — in the
        // old interactive mode rclone auto-answered it; non-interactively WE
        // must answer it via the continue protocol, otherwise no OAuth ever
        // starts (the add flow died with no browser window). The continue call
        // is the one that blocks while rclone serves the localhost OAuth
        // round-trip (the app's auth-URL polling picks it up from there). Any
        // POST-OAuth question (e.g. OneDrive's drive selection) is returned to
        // us and intentionally left unanswered — the in-app post-auth config
        // flow handles those via direct config writes, and rclone has already
        // persisted the remote + token by then.
        let createJson: [String: Any] = [
            "name": name,
            "type": type,
            "parameters": parameters,
            "obscure": true,
            "opt": ["nonInteractive": true]
        ]
        var out = try await rcConfigStep(what: "config/create", json: createJson)
        var hops = 0
        while let state = out.State, !state.isEmpty, (out.Error ?? "").isEmpty, hops < 4 {
            hops += 1
            let isBrowserQuestion = state.contains("*oauth-islocal")
                || (out.Option?.Name == "config_is_local")
            if isBrowserQuestion {
                let contJson: [String: Any] = [
                    "name": name,
                    "type": type,
                    "parameters": [String: String](),
                    "opt": [
                        "nonInteractive": true,
                        "continue": true,
                        "state": state,
                        "result": "true"
                    ]
                ]
                out = try await rcConfigStep(what: "config/create", json: contJson)
            } else {
                // Post-OAuth provider question — the post-auth UI takes over.
                break
            }
        }
        if let rcError = out.Error, !rcError.isEmpty {
            throw NSError(domain: "RcloneManager", code: -4,
                          userInfo: [NSLocalizedDescriptionKey: rcError])
        }

        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            Rclone.getInstance().request(queryString: "rc/noop", jsonData: nil, timeout: 30, decodeAs: Empty.self) { _, error in
                if let error = error {
                    continuation.resume(throwing: error)
                } else {
                    // Persist config BEFORE resuming — resume inside the callback
                    Rclone.getInstance().request(queryString: "config/dump", timeout: 30) { config, err in
                        if let err = err {
                            print("❌ [CreateRemote] config/dump failed: \(err.localizedDescription)")
                            continuation.resume(throwing: err)
                            return
                        }
                        guard let conf = config else {
                            let noConfigError = NSError(domain: "RcloneManager", code: -1, userInfo: [NSLocalizedDescriptionKey: "No config returned after creating remote"])
                            continuation.resume(throwing: noConfigError)
                            return
                        }
                        guard let iniConf = jsonToIni(jsonString: conf) else {
                            let convertError = NSError(domain: "RcloneManager", code: -1, userInfo: [NSLocalizedDescriptionKey: "Failed to convert config format after creating remote"])
                            continuation.resume(throwing: convertError)
                            return
                        }
                        // `.creating` — the user just made this remote, so it
                        // is entitled to clear a tombstone from an earlier
                        // deletion of the same name. Every other write is
                        // `.derived` and may NOT revive a deleted remote.
                        let saved = Rclone.getInstance().updateConfig(iniConf, intent: .creating([name]))
                        if !saved {
                            print("⚠️ [CreateRemote] updateConfig returned false — config may not be persisted")
                        }
                        self.loadRemotes()
                        // Main app observes this; extensions don't compile AppStoreRatingManager
                        NotificationCenter.default.post(
                            name: Notification.Name("EnterSpaceSignificantWin"),
                            object: nil
                        )
                        continuation.resume()
                    }
                }
            }
        }
    }
    
    /// Create a remote by writing config directly, bypassing rclone's config/create endpoint.
    /// This avoids triggering rclone's interactive Config() function which blocks on stdin
    /// for providers like Jottacloud that expect interactive token input.
    func createRemoteDirect(name: String, type: String, parameters: [String: Any] = [:]) async throws {
        #if os(tvOS)
        let hasStoredRemotes = !Rclone.getInstance().tvStoredRemoteNames.isEmpty
        #endif
        // Get current config
        let configDict = try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<[String: Any], Error>) in
            Rclone.getInstance().request(queryString: "config/dump", timeout: 30) { config, err in
                #if os(tvOS)
                continuation.resume(with: Result {
                    try RcloneManager.tvConfigDictionary(
                        fromDump: config, error: err, hasStoredRemotes: hasStoredRemotes)
                })
                #else
                guard let configString = config,
                      let configData = configString.data(using: .utf8),
                      let dict = try? JSONSerialization.jsonObject(with: configData) as? [String: Any] else {
                    // If no config exists yet, start with empty dict
                    continuation.resume(returning: [:])
                    return
                }
                continuation.resume(returning: dict)
                #endif
            }
        }

        // Build the new remote entry
        var remoteConfig: [String: Any] = ["type": type]
        for (key, value) in parameters {
            remoteConfig[key] = value
        }

        // Add to config
        var updatedConfig = configDict
        updatedConfig[name] = remoteConfig

        // Convert to INI and write
        let updatedJson = try JSONSerialization.data(withJSONObject: updatedConfig)
        guard let updatedJsonString = String(data: updatedJson, encoding: .utf8),
              let iniConf = jsonToIni(jsonString: updatedJsonString) else {
            throw NSError(domain: "RcloneManager", code: -1, userInfo: [NSLocalizedDescriptionKey: "Failed to convert config to INI"])
        }

        let saved = Rclone.getInstance().updateConfig(iniConf, intent: .creating([name]))
        if !saved {
            print("⚠️ [CreateRemoteDirect] updateConfig returned false — config may not be persisted")
        }
        print("✅ Created remote '\(name)' directly with type=\(type)")
        loadRemotes()
        // Main app observes this; extensions don't compile AppStoreRatingManager
        NotificationCenter.default.post(
            name: Notification.Name("EnterSpaceSignificantWin"),
            object: nil
        )
    }

    func deleteRemote(_ remote: Remote, completion: @escaping (NSError?) -> Void) {
        guard let remoteName = remote.name else {
            print("❌ Cannot delete remote: name is nil")
            completion(NSError(domain: "RcloneManager", code: -1, userInfo: [NSLocalizedDescriptionKey: "Remote name is nil"]))
            return
        }

        #if !os(tvOS)
        // Deleting is a way in like any other.
        if ESLockdown.isLocked(remoteName) {
            completion(NSError(domain: "RcloneManager", code: -1, userInfo: [NSLocalizedDescriptionKey: String(localized: "Unlock this storage first.")]))
            return
        }
        #endif
        #if !os(tvOS)
        // A deleted account's keys do not stay behind. Other Filen storage saves
        // its session again when the app next opens it.
        if remote.type == "filen" { SavedFilenSessions.removeAll() }

        // A deleted remote's lockdown goes with it.
        let report = completion
        let completion: (NSError?) -> Void = { error in
            if error == nil { ESLockdown.shared.update { $0.forget(remoteName) } }
            report(error)
        }
        #endif
        print("🗑️ [DeleteRemote] Step 1: Initiating deletion of '\(remoteName)'")

        // Step 0: make sure the Go library holds the CURRENT config before we
        // dump it. Steps 2-4 persist Go's in-memory view minus one remote — so
        // if Go is a version behind, this write re-stamps that stale superset
        // as newest and resurrects whatever it was still holding. (The
        // deletion itself now lands as an explicit tombstone, which is what
        // makes it stick; this stops the same dump from dragging OTHER dead
        // remotes back with it.) No-op when Go already has these bytes.
        Rclone.getInstance().reloadConfigFromDisk()

        #if os(tvOS)
        // Until the write lands, nothing may restore this remote from a copy.
        Rclone.getInstance().tvBeginDelete(remoteName)
        let report = completion
        let completion: (NSError?) -> Void = { error in
            Rclone.getInstance().tvEndDelete(remoteName)
            report(error)
        }
        #endif

        let deleteJson: [String: Any] = ["name": remoteName]
        let deleteData = try? JSONSerialization.data(withJSONObject: deleteJson)

        Rclone.getInstance().request(queryString: "config/delete", jsonData: deleteData, timeout: 30, decodeAs: Empty.self) { (_, error) in
            if let error = error {
                print("❌ [DeleteRemote] Step 1 FAILED: API error deleting '\(remoteName)': \(error.localizedDescription)")
                completion(error as NSError)
                return
            }

            print("✅ [DeleteRemote] Step 1 SUCCESS: Remote '\(remoteName)' deleted from rclone memory")

            // Update config file FIRST, then reload remotes
            // This ensures the config is persisted before we refresh the UI
            print("🗑️ [DeleteRemote] Step 2: Dumping config to persist deletion")
            Rclone.getInstance().request(queryString: "config/dump", timeout: 30 ) { config, err in
                if let err = err {
                    print("❌ [DeleteRemote] Step 2 FAILED: config/dump error: \(err.localizedDescription)")
                    let error = NSError(domain: "RcloneManager", code: -2, userInfo: [NSLocalizedDescriptionKey: "Failed to dump config after deletion: \(err.localizedDescription)"])
                    completion(error)
                    return
                }

                guard let conf = config else {
                    print("❌ [DeleteRemote] Step 2 FAILED: config/dump returned nil")
                    let error = NSError(domain: "RcloneManager", code: -2, userInfo: [NSLocalizedDescriptionKey: "Config dump returned empty after deletion"])
                    completion(error)
                    return
                }

                print("✅ [DeleteRemote] Step 2 SUCCESS: Got updated config from rclone")
                print("🗑️ [DeleteRemote] Step 3: Converting JSON config to INI format")

                guard let iniConf = jsonToIni(jsonString: conf) else {
                    print("❌ [DeleteRemote] Step 3 FAILED: Failed to convert config to INI format")
                    let error = NSError(domain: "RcloneManager", code: -3, userInfo: [NSLocalizedDescriptionKey: "Failed to convert config format after deletion"])
                    completion(error)
                    return
                }

                print("✅ [DeleteRemote] Step 3 SUCCESS: Converted config to INI")
                print("🗑️ [DeleteRemote] Step 4: Writing config to disk")

                let writeSuccess = Rclone.getInstance().updateConfig(iniConf, deletingRemote: remoteName)

                // Always reload remotes to update UI (remote was deleted from rclone memory in Step 1)
                print("🗑️ [DeleteRemote] Step 5: Reloading remotes list for UI")
                self.loadRemotes()

                if !writeSuccess {
                    print("❌ [DeleteRemote] Step 4 FAILED: updateConfig returned false (check crash loop detection or disk write errors above)")
                    print("⚠️ [DeleteRemote] Remote removed from UI but will reappear on app restart!")
                    let error = NSError(domain: "RcloneManager", code: -4, userInfo: [NSLocalizedDescriptionKey: "The remote was deleted but the change could not be saved to disk. It will reappear when you restart the app.\n\nCheck console logs for crash loop detection or disk write errors."])
                    completion(error)
                    return
                }

                print("✅ [DeleteRemote] Step 4 SUCCESS: Config written to disk")
                print("✅ [DeleteRemote] Complete: Remote '\(remoteName)' successfully deleted and persisted")
                completion(nil)
            }
        }
    }
    
    func loadFiles(remote: String?, path: URL, completion: @escaping (Error?) -> Void) {
        let key = remote != nil ? "\(remote!):\(path.path)" : path.path
        print("Loading files for \(key)")
        if let remote = remote {
            RemoteFiles.load(remote: remote, path: path) { [weak self] error, files in
                DispatchQueue.main.async {
                    self?.files[key] = files.sorted(by: { $0.name.lowercased() < $1.name.lowercased() })
                    self?.objectWillChange.send()
                }
                completion(error)
            }
        } else {
            do {
                let files = try FileManager.default.contentsOfDirectory(at: path, includingPropertiesForKeys: [.fileSizeKey])
                let localFiles = files.map { LocalFile(file: $0) }.sorted(by: { $0.name.lowercased() < $1.name.lowercased() })
                DispatchQueue.main.async {
                    self.files[key] = localFiles
                    self.objectWillChange.send()
                }
                completion(nil)
            } catch {
                completion(error)
            }
        }
    }

    func searchFilesRecursive(remote: String, path: URL, searchText: String, completion: @escaping (Error?, [RemoteFile]) -> Void) {
        RemoteFiles.searchRecursive(remote: remote, path: path, searchText: searchText) { error, files in
            DispatchQueue.main.async {
                completion(error, files)
            }
        }
    }

    // MARK: - Remote Configuration

    /// Obscure a string using rclone's core/obscure endpoint
    /// Used for fields like Filen's api_key that need to be obscured before saving
    /// - Parameter clear: The clear text string to obscure
    /// - Returns: The obscured string
    func obscureString(_ clear: String) async throws -> String {
        struct ObscureResult: Decodable {
            let obscured: String
        }

        let json: [String: Any] = ["clear": clear]
        let jsonData = try JSONSerialization.data(withJSONObject: json)

        return try await withCheckedThrowingContinuation { continuation in
            Rclone.getInstance().request(queryString: "core/obscure", jsonData: jsonData, timeout: 30, decodeAs: ObscureResult.self) { result, error in
                if let error = error {
                    continuation.resume(throwing: error)
                } else if let result = result {
                    continuation.resume(returning: result.obscured)
                } else {
                    continuation.resume(throwing: NSError(domain: "RcloneManager", code: -1, userInfo: [NSLocalizedDescriptionKey: "Failed to obscure string"]))
                }
            }
        }
    }

    /// Get the current configuration for a remote
    /// - Parameter name: The name of the remote
    /// - Returns: Dictionary of configuration parameters
    func getRemoteConfig(name: String) async throws -> [String: String] {
        // Note: Don't pre-encode the name here - Rclone.request() already encodes the entire query string
        return try await withCheckedThrowingContinuation { continuation in
            let configParams: [String: Any] = ["name": name]
            let configData = try? JSONSerialization.data(withJSONObject: configParams)
            Rclone.getInstance().request(queryString: "config/get", jsonData: configData, timeout: 30, decodeAs: [String: String].self) { result, error in
                if let error = error {
                    continuation.resume(throwing: error)
                } else if let result = result {
                    continuation.resume(returning: result)
                } else {
                    continuation.resume(returning: [:])
                }
            }
        }
    }

    /// Update the configuration for a remote
    /// - Parameters:
    ///   - name: The name of the remote to update
    ///   - parameters: Dictionary of configuration parameters to update
    ///   - obscure: Whether rclone should obscure password fields (default true).
    ///              Pass false when explicitly clearing a password field so rclone stores ""
    ///              rather than an obscured representation of an empty string.
    /// - Parameter nonInteractive: When true, drives rclone's config state machine
    ///   in non-interactive mode (`opt.nonInteractive`). Pass true for flows that
    ///   re-trigger OAuth (re-authentication) on providers whose Config() asks
    ///   post-OAuth questions — e.g. OneDrive. Otherwise config/update blocks on
    ///   stdin (absent in librclone) and the refreshed token is never persisted.
    /// Posted after a remote's configuration has been changed and persisted,
    /// with the remote's name as the object. Anything holding a live `fs.Fs`
    /// for that remote, such as the FSKit volume's bridge, rebuilds it on this.
    public static let remoteConfigDidChangeNotification = Notification.Name("EnterSpaceRemoteConfigDidChange")

    private func noteRemoteConfigChanged(_ name: String) {
        NotificationCenter.default.post(name: Self.remoteConfigDidChangeNotification, object: name)
    }

    func updateRemoteConfig(name: String, parameters: [String: Any], obscure: Bool = true, nonInteractive: Bool = false) async throws {
        var json: [String: Any] = ["name": name, "parameters": parameters, "obscure": obscure]
        if nonInteractive {
            json["opt"] = ["nonInteractive": true]
            // Same continue-state dance as createRemote: rclone's first OAuth
            // response is the "use web browser?" QUESTION — answer it so the
            // OAuth round-trip actually runs (the continue call blocks during
            // OAuth). Post-OAuth provider questions are left to the post-auth
            // config UI.
            var out = try await rcConfigStep(what: "config/update", json: json)
            var hops = 0
            while let state = out.State, !state.isEmpty, (out.Error ?? "").isEmpty, hops < 4 {
                hops += 1
                let isBrowserQuestion = state.contains("*oauth-islocal")
                    || (out.Option?.Name == "config_is_local")
                guard isBrowserQuestion else { break }
                let contJson: [String: Any] = [
                    "name": name,
                    "parameters": [String: String](),
                    "opt": [
                        "nonInteractive": true,
                        "continue": true,
                        "state": state,
                        "result": "true"
                    ]
                ]
                out = try await rcConfigStep(what: "config/update", json: contJson)
            }
            if let rcError = out.Error, !rcError.isEmpty {
                throw NSError(domain: "RcloneManager", code: -4,
                              userInfo: [NSLocalizedDescriptionKey: rcError])
            }
            // Persist + refresh (same as the interactive path's success branch).
            Rclone.getInstance().request(queryString: "config/dump", timeout: 30 ) { config, err in
                guard let conf = config, let iniConf = jsonToIni(jsonString: conf) else { return }
                Rclone.getInstance().updateConfig(iniConf)
            }
            loadRemotes()
            noteRemoteConfigChanged(name)
            return
        }
        let jsonData = try JSONSerialization.data(withJSONObject: json)

        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            Rclone.getInstance().request(queryString: "config/update", jsonData: jsonData, timeout: .infinity, decodeAs: Empty.self) { _, error in
                if let error = error {
                    continuation.resume(throwing: error)
                } else {
                    // Update config file
                    Rclone.getInstance().request(queryString: "config/dump", timeout: 30 ) { config, err in
                        guard let conf = config else {
                            print("No config found after update")
                            return
                        }
                        guard let iniConf = jsonToIni(jsonString: conf) else {
                            return
                        }
                        Rclone.getInstance().updateConfig(iniConf)
                    }
                    self.loadRemotes()
                    self.noteRemoteConfigChanged(name)
                    continuation.resume()
                }
            }
        }
    }

    /// Remove specific keys from a remote's config by modifying the config file directly.
    /// Used to clear password/secret fields — the RC config/update endpoint ignores empty
    /// string values, so we must remove the keys outright.
    /// - Parameters:
    ///   - name: The name of the remote
    ///   - keys: The config keys to remove
    func deleteRemoteConfigKeys(name: String, keys: [String]) async throws {
        guard !keys.isEmpty else { return }

        let configDict = try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<[String: Any], Error>) in
            Rclone.getInstance().request(queryString: "config/dump", timeout: 30) { config, err in
                guard let configString = config,
                      let configData = configString.data(using: .utf8),
                      let dict = try? JSONSerialization.jsonObject(with: configData) as? [String: Any] else {
                    continuation.resume(throwing: NSError(domain: "RcloneManager", code: -1, userInfo: [NSLocalizedDescriptionKey: "Failed to get config"]))
                    return
                }
                continuation.resume(returning: dict)
            }
        }

        guard var remoteConfig = configDict[name] as? [String: Any] else {
            throw NSError(domain: "RcloneManager", code: -1, userInfo: [NSLocalizedDescriptionKey: "Remote '\(name)' not found"])
        }

        for key in keys {
            remoteConfig.removeValue(forKey: key)
        }

        var updatedConfig = configDict
        updatedConfig[name] = remoteConfig

        let updatedJson = try JSONSerialization.data(withJSONObject: updatedConfig)
        guard let updatedJsonString = String(data: updatedJson, encoding: .utf8),
              let iniConf = jsonToIni(jsonString: updatedJsonString) else {
            throw NSError(domain: "RcloneManager", code: -1, userInfo: [NSLocalizedDescriptionKey: "Failed to convert config to INI"])
        }

        Rclone.getInstance().updateConfig(iniConf)
        print("✅ Removed keys \(keys) from '\(name)' config")
        loadRemotes()
        noteRemoteConfigChanged(name)
    }

    /// Update config parameters directly without triggering OAuth validation.
    /// This modifies the config file directly, bypassing the RC API's config/update endpoint
    /// which can trigger OAuth flows for remotes like OneDrive.
    /// - Parameters:
    ///   - name: The name of the remote to update
    ///   - parameters: Dictionary of configuration parameters to update
    func updateRemoteConfigDirect(name: String, parameters: [String: Any]) async throws {
        // Get current config from RC server
        let configDict = try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<[String: Any], Error>) in
            Rclone.getInstance().request(queryString: "config/dump", timeout: 30) { config, err in
                guard let configString = config,
                      let configData = configString.data(using: .utf8),
                      let dict = try? JSONSerialization.jsonObject(with: configData) as? [String: Any] else {
                    continuation.resume(throwing: NSError(domain: "RcloneManager", code: -1, userInfo: [NSLocalizedDescriptionKey: "Failed to get config"]))
                    return
                }
                continuation.resume(returning: dict)
            }
        }

        // Check if remote exists
        guard var remoteConfig = configDict[name] as? [String: Any] else {
            throw NSError(domain: "RcloneManager", code: -1, userInfo: [NSLocalizedDescriptionKey: "Remote '\(name)' not found"])
        }

        // Update parameters
        for (key, value) in parameters {
            remoteConfig[key] = value
        }

        // Build updated config
        var updatedConfig = configDict
        updatedConfig[name] = remoteConfig

        // Convert to INI and write
        let updatedJson = try JSONSerialization.data(withJSONObject: updatedConfig)
        guard let updatedJsonString = String(data: updatedJson, encoding: .utf8),
              let iniConf = jsonToIni(jsonString: updatedJsonString) else {
            throw NSError(domain: "RcloneManager", code: -1, userInfo: [NSLocalizedDescriptionKey: "Failed to convert config to INI"])
        }

        Rclone.getInstance().updateConfig(iniConf)
        print("✅ Updated '\(name)' config directly: \(parameters)")

        // Reload remotes to update UI
        loadRemotes()
        noteRemoteConfigChanged(name)
    }

    /// Rename a remote by modifying the config file directly
    /// - Parameters:
    ///   - from: The current name of the remote
    ///   - to: The new name for the remote
    func renameRemote(from oldName: String, to newName: String) async throws {
        #if !os(tvOS)
        // Lockdown goes by name, so renaming a locked remote would open it.
        if ESLockdown.isLocked(oldName) {
            throw NSError(domain: "RcloneManager", code: -1, userInfo: [NSLocalizedDescriptionKey: String(localized: "Unlock this storage first.")])
        }
        #endif
        // Validate new name
        let trimmedNewName = newName.trimmingCharacters(in: .whitespaces)
        guard !trimmedNewName.isEmpty else {
            throw NSError(domain: "RcloneManager", code: -1, userInfo: [NSLocalizedDescriptionKey: "New name cannot be empty"])
        }

        // Check if new name already exists
        let existingNames = remotes.compactMap { $0.name }
        guard !existingNames.contains(trimmedNewName) else {
            throw NSError(domain: "RcloneManager", code: -1, userInfo: [NSLocalizedDescriptionKey: "A remote with this name already exists"])
        }

        #if !os(tvOS)
        if FreeAccess.refusesRename(to: trimmedNewName) {
            throw FreeAccess.Refusal(feature: .location)
        }
        #endif

        // Step 1: Load current config from Keychain (INI format)
        guard let currentConfig = KeychainManager.shared.getString(forKey: KeychainManager.rcloneConfigKey), !currentConfig.isEmpty else {
            throw NSError(domain: "RcloneManager", code: -1, userInfo: [NSLocalizedDescriptionKey: "Failed to load config from Keychain"])
        }

        print("📝 [RenameRemote] Loaded config (\(currentConfig.count) chars)")

        // Step 2: Parse and modify the INI config directly
        let lines = currentConfig.components(separatedBy: "\n")
        var newLines: [String] = []
        var foundOldRemote = false

        // Pattern to match section headers like [RemoteName]
        let sectionPattern = try! NSRegularExpression(pattern: "^\\[(.+)\\]$", options: [])

        for line in lines {
            let trimmedLine = line.trimmingCharacters(in: CharacterSet.whitespaces)

            // Check if this is a section header
            if let match = sectionPattern.firstMatch(in: trimmedLine, options: [], range: NSRange(trimmedLine.startIndex..., in: trimmedLine)) {
                let sectionNameRange = Range(match.range(at: 1), in: trimmedLine)!
                let sectionName = String(trimmedLine[sectionNameRange])

                if sectionName == oldName {
                    // Rename this section
                    foundOldRemote = true
                    newLines.append("[\(trimmedNewName)]")
                    print("📝 [RenameRemote] Renamed section [\(oldName)] -> [\(trimmedNewName)]")
                    continue
                }
            }

            // Update references to the old remote in property values
            // Look for patterns like: remote = OldName: or remote = OldName:/path
            // Case-sensitive matching as requested
            var modifiedLine = line

            // Check for "remote = OldName:" pattern (for alias, crypt, etc.)
            if trimmedLine.lowercased().hasPrefix("remote") && trimmedLine.contains("=") {
                let parts = trimmedLine.components(separatedBy: "=")
                if parts.count >= 2 {
                    let key = parts[0].trimmingCharacters(in: CharacterSet.whitespaces)
                    let value = parts.dropFirst().joined(separator: "=").trimmingCharacters(in: CharacterSet.whitespaces)

                    // Check if value starts with oldName: (case-sensitive)
                    if value.hasPrefix(oldName + ":") {
                        let pathPart = String(value.dropFirst(oldName.count + 1)) // +1 for the colon
                        let newValue = "\(trimmedNewName):\(pathPart)"
                        modifiedLine = "\(key) = \(newValue)"
                        print("📝 [RenameRemote] Updated reference: \(value) -> \(newValue)")
                    }
                }
            }

            // Check for "upstreams = " pattern (for union, combine)
            if trimmedLine.lowercased().hasPrefix("upstreams") && trimmedLine.contains("=") {
                let parts = trimmedLine.components(separatedBy: "=")
                if parts.count >= 2 {
                    let key = parts[0].trimmingCharacters(in: CharacterSet.whitespaces)
                    var value = parts.dropFirst().joined(separator: "=").trimmingCharacters(in: CharacterSet.whitespaces)

                    // Replace oldName: with newName: (case-sensitive)
                    // Handle space-separated and combine format (dir=remote:path)
                    let oldPattern = oldName + ":"
                    let newPattern = trimmedNewName + ":"

                    // Only a whole remote name moves: at the start of an
                    // upstream token (after whitespace, or after the `=` of
                    // combine's `dir=remote:path`). A plain substring replace
                    // also rewrote any other remote whose name merely ENDS
                    // with the old one (renaming "NAS" turned "MyNAS:a" into
                    // "MyHome:a").
                    let boundary = try! NSRegularExpression(
                        pattern: "(^|[\\s=])" + NSRegularExpression.escapedPattern(for: oldPattern))
                    let range = NSRange(value.startIndex..., in: value)
                    if boundary.firstMatch(in: value, range: range) != nil {
                        value = boundary.stringByReplacingMatches(
                            in: value, range: range,
                            withTemplate: "$1" + NSRegularExpression.escapedTemplate(for: newPattern))
                        modifiedLine = "\(key) = \(value)"
                        print("📝 [RenameRemote] Updated upstreams reference")
                    }
                }
            }

            newLines.append(modifiedLine)
        }

        guard foundOldRemote else {
            throw NSError(domain: "RcloneManager", code: -1, userInfo: [NSLocalizedDescriptionKey: "Remote '\(oldName)' not found in config"])
        }

        // Step 3: Join lines back into config string
        let newConfig = newLines.joined(separator: "\n")

        print("📝 [RenameRemote] New config (\(newConfig.count) chars)")

        // Step 4: Save the modified config. The NEW name is being created by
        // this rename, so it is entitled to clear a tombstone left by an
        // earlier remote that happened to carry the same name.
        #if !os(tvOS)
        // Moved before the config is written, so the new name is never open.
        guard ESLockdown.shared.update({ $0.rename(oldName, to: trimmedNewName) }) else {
            throw NSError(domain: "RcloneManager", code: -1, userInfo: [NSLocalizedDescriptionKey: String(localized: "The Lockdown setting could not be saved.")])
        }
        #endif
        #if !os(tvOS)
        FreeAccess.didRename(oldName, to: trimmedNewName)
        #endif
        Rclone.getInstance().updateConfig(newConfig, intent: .creating([trimmedNewName]))

        print("✅ [RenameRemote] Saved updated config to Keychain")

        // Per-remote filesystem settings are keyed by the internal name; move
        // them so the remote keeps its Finder Integration mode and the FSKit
        // volume's folder follows the rename (the caller reconciles it).
        #if !os(tvOS)
        SharedData.renameRemoteFilesystemSettings(from: oldName, to: trimmedNewName)
        #endif

        // Step 5: Remove the old remote from RC server memory using config/delete
        // This is crucial because config/setpath doesn't remove cached remotes
        let deleteJson: [String: Any] = ["name": oldName]
        let deleteData = try JSONSerialization.data(withJSONObject: deleteJson)

        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            Rclone.getInstance().request(queryString: "config/delete", jsonData: deleteData, timeout: 30, decodeAs: Empty.self) { _, error in
                if let error = error {
                    print("⚠️ [RenameRemote] config/delete for old name failed: \(error.localizedDescription)")
                    // Continue anyway - the config file is already updated
                } else {
                    print("✅ [RenameRemote] Removed old remote '\(oldName)' from RC server memory")
                }
                continuation.resume()
            }
        }

        // Step 6: Write config to file and reload via config/setpath to ensure new remote is available
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            // Working-copy location resolved centrally (tvOS: group root is
            // read-only on hardware — RcloneWorkingConfig relocates to the
            // app's Caches/rclone-working/).
            let configPath = RcloneWorkingConfig.confURL!
            do {
                try newConfig.write(to: configPath, atomically: true, encoding: .utf8)
                print("📝 [RenameRemote] Wrote config to: \(configPath.path)")

                // Call config/setpath to reload the config with the new remote
                let setPathJson: [String: Any] = ["path": configPath.path]
                let setPathData = try JSONSerialization.data(withJSONObject: setPathJson)

                Rclone.getInstance().request(queryString: "config/setpath", jsonData: setPathData, timeout: 30, decodeAs: Empty.self) { _, error in
                    if let error = error {
                        print("⚠️ [RenameRemote] config/setpath failed: \(error.localizedDescription)")
                    } else {
                        print("✅ [RenameRemote] RC server reloaded config")
                    }
                    continuation.resume()
                }
            } catch {
                continuation.resume(throwing: error)
            }
        }

        // Reload remotes to update UI
        loadRemotes()

        print("✅ [RenameRemote] Successfully renamed remote '\(oldName)' to '\(trimmedNewName)'")
    }

    // MARK: - LinkSharing Support

    /// Check if a remote supports LinkSharing (public links)
    /// - Parameter remoteName: The name of the remote to check
    /// - Returns: True if the remote supports LinkSharing, false otherwise
    func supportsLinkSharing(remoteName: String) -> Bool {
        // Check cache first
        if let cached = linkSharingCache[remoteName] {
            return cached
        }

        // Find the remote type
        guard let remote = remotes.first(where: { $0.name == remoteName }) else {
            return false
        }

        // Check against known providers
        let supports = Self.knownLinkSharingProviders.contains(remote.type.lowercased())
        linkSharingCache[remoteName] = supports
        return supports
    }

    /// Check if a remote supports LinkSharing asynchronously (fetches from backend if needed)
    /// - Parameter remoteName: The name of the remote to check
    /// - Returns: True if the remote supports LinkSharing, false otherwise
    func supportsLinkSharingAsync(remoteName: String) async -> Bool {
        // Check cache first
        if let cached = linkSharingCache[remoteName] {
            return cached
        }

        // Try to fetch features from the backend
        do {
            let features = try await getBackendFeatures(remoteName: remoteName)
            let supports = features.linkSharing
            await MainActor.run {
                linkSharingCache[remoteName] = supports
            }
            return supports
        } catch {
            print("⚠️ Could not fetch backend features for \(remoteName): \(error)")
            // Fall back to static list
            return supportsLinkSharing(remoteName: remoteName)
        }
    }

    /// Fetch backend features for a remote
    private func getBackendFeatures(remoteName: String) async throws -> BackendFeatures {
        let params: [String: Any] = ["fs": "\(remoteName):"]
        let jsonData = try JSONSerialization.data(withJSONObject: params)

        return try await withCheckedThrowingContinuation { continuation in
            Rclone.getInstance().request(queryString: "backend/features", jsonData: jsonData, timeout: 10, decodeAs: BackendFeaturesResponse.self) { response, error in
                if let error = error {
                    continuation.resume(throwing: error)
                } else if let response = response {
                    continuation.resume(returning: response.features)
                } else {
                    continuation.resume(throwing: NSError(domain: "RcloneManager", code: -1, userInfo: [NSLocalizedDescriptionKey: "Failed to fetch backend features"]))
                }
            }
        }
    }

    /// Clear the LinkSharing cache (e.g., when remotes change)
    func clearLinkSharingCache() {
        linkSharingCache.removeAll()
    }

    // MARK: - Public Link Generation

    /// Generate a public link for a file or folder
    /// - Parameters:
    ///   - remote: The remote name
    ///   - path: The path to the file or folder
    ///   - expire: Optional expiration time (e.g., "1d", "1w", "1M")
    ///   - unlink: If true, remove the public link instead of creating one
    /// - Returns: The public URL string, or nil if not supported
    func generatePublicLink(remote: String, path: String, expire: String? = nil, unlink: Bool = false) async throws -> String {
        // Strip leading slash from path - B2 and some other backends don't expect it
        let cleanPath = path.hasPrefix("/") ? String(path.dropFirst()) : path
        var params: [String: Any] = ["fs": "\(remote):", "remote": cleanPath]
        if let expire = expire {
            params["expire"] = expire
        }
        if unlink {
            params["unlink"] = true
        }

        print("🔗 generatePublicLink - remote: '\(remote)', path: '\(path)' -> cleanPath: '\(cleanPath)'")

        let jsonData = try JSONSerialization.data(withJSONObject: params)

        return try await withCheckedThrowingContinuation { continuation in
            Rclone.getInstance().request(queryString: "operations/publiclink", jsonData: jsonData, timeout: 60, decodeAs: PublicLinkResponse.self) { response, error in
                if let error = error {
                    continuation.resume(throwing: error)
                } else if let response = response {
                    continuation.resume(returning: response.url)
                } else {
                    continuation.resume(throwing: NSError(domain: "RcloneManager", code: -1, userInfo: [NSLocalizedDescriptionKey: "Failed to generate public link"]))
                }
            }
        }
    }
}

/// Response structure for operations/publiclink API
private struct PublicLinkResponse: Decodable {
    let url: String
}

/// Response structure for backend/features API
private struct BackendFeaturesResponse: Decodable {
    let features: BackendFeatures

    enum CodingKeys: String, CodingKey {
        case features = "Features"
    }
}

/// Backend features including LinkSharing support
struct BackendFeatures: Decodable {
    let linkSharing: Bool

    enum CodingKeys: String, CodingKey {
        case linkSharing = "LinkSharing"
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        // Default to false if not present
        linkSharing = try container.decodeIfPresent(Bool.self, forKey: .linkSharing) ?? false
    }
}
