//
//  EnterSpaceTVApp.swift
//  EnterSpaceTV
//
//  tvOS app entry point.
//

import SwiftUI
import StoreKit
import MediaStream

@main
struct EnterSpaceTVApp: App {
    @StateObject private var rcloneManager = RcloneManager()
    @StateObject private var favoritesManager = FavoritesManager.shared
    @Environment(\.scenePhase) private var scenePhase
    /// UIApplicationDelegate adapter for CloudKit silent push.
    /// tvOS has no UIBackgroundModes=remote-notification (foreground-
    /// only platform for our purposes), but in-foreground silent
    /// pushes still deliver via the standard
    /// application(_:didReceiveRemoteNotification:fetchCompletionHandler:)
    /// hook — same path as iOS, just no background wake. Used to
    /// receive the instant "lock now" signal published by an
    /// iPhone/Mac when the user taps Lock in the unlock list.
    @UIApplicationDelegateAdaptor(TVPushDelegate.self) var tvPushDelegate

    /// Tracks whether services have been started to prevent double-init
    private static var servicesStarted = false
    /// File browsing is ready: with a plan, or on the free home.
    private static var browsingStarted = false

    init() {
        // Ignore SIGPIPE before anything can touch a socket or pipe. The
        // embedded Go rclone runtime (and the loopback RC/bridge sockets) can
        // write to a peer that has gone away; an unhandled SIGPIPE kills the
        // process outright with no crash report. With SIG_IGN the write fails
        // with EPIPE instead, which every caller already handles.
        signal(SIGPIPE, SIG_IGN)

        // Runs as the current Apple TV user: drop any on-disk rclone state
        // written by a different user BEFORE anything reads the config, so
        // one user's remotes can never be reconciled into another's iCloud.
        let userScope = TVUserScope.enforceAtLaunch()

        #if DEBUG
        ESUITestMode.prepareLaunch()
        #endif

        // Evidence for "my remotes are gone" reports, taken before Theater
        // can move or drop anything. Counts and sizes only.
        if !EnterSpaceScreenshotMode.isActive {
            tvEvidenceLog("[Launch] userScope=\(userScope == .keep ? "keep" : "wiped")")
            Rclone.getInstance().tvLaunchEvidence().forEach { tvEvidenceLog($0) }
            TVLaunchEvidence.storage().forEach { tvEvidenceLog($0) }
        }

        // MediaStream configuration is deferred to startServicesIfSubscribed()
        // to prevent any backend work without an active subscription.
        MainThreadHangWatchdog.shared.start()
    }

    var body: some Scene {
        WindowGroup {
            SubscriptionGateView(onUnlocked: { Self.startServicesIfSubscribed() }) {
                TVContentView()
                    .environmentObject(rcloneManager)
                    .environmentObject(favoritesManager)
            } paywall: {
                // Without a plan: one remote, browsed by hand.
                TVFreeHomeView(onStart: { Self.startFreeServices() })
                    .environmentObject(rcloneManager)
                    .environmentObject(favoritesManager)
            }
        }
        .onChange(of: scenePhase) { _, newPhase in
            if newPhase == .background {
                // Shed the in-memory thumbnail cache — a suspended process
                // can't answer memory pressure, and a fat resident footprint
                // gets the app jettisoned. The disk mirror stays warm.
                PhotosThumbMemoryCache.flush()
            }
            // tvOS suspends the app when the user backgrounds it; on
            // resume the rclone RC server may still be alive but the
            // File Provider's NSFileProviderError -1002 ("not reachable")
            // shows up if the listening port was reaped. Verify
            // connectivity, restart on miss. Keeps the gallery / browser
            // working without the user having to force-quit.
            guard newPhase == .active, Self.servicesStarted || Self.browsingStarted else { return }
            // Kick an iCloud KVS pull immediately on resume so config edits
            // made on the Mac/iPhone while the TV slept are re-adopted right
            // away (TVContentView's external-change observer + 30 s refresh
            // timer cover steady state; this covers the wake moment).
            NSUbiquitousKeyValueStore.gatedDefault.synchronize()
            Task {
                let alive = await Rclone.getInstance().ensureServerRunning()
                if !alive {
                    print("🔄 [tvOS] RC server not responding on resume — restarting")
                    await rcloneManager.restartServer()
                } else {
                    // Server is fine — still re-reconcile the config so a
                    // freshly synced KVS tier is adopted without waiting
                    // for the 30 s refresh timer. Idempotent: no-ops on
                    // unchanged tier generations.
                    Rclone.getInstance().noteConfigReloadTrigger("tv-scene-active")
                    rcloneManager.reloadConfig()
                }
            }
        }
    }

    /// Start all backend services only after subscription is verified.
    @MainActor
    private static func startServicesIfSubscribed() {
        // Screenshot automation: the Rclone interception serves demo data, so
        // skip all backend services (CloudKit, push, MediaStream, rclone server).
        if EnterSpaceScreenshotMode.isActive { return }
        guard !servicesStarted else { return }
        guard SubscriptionManager.shared.status.isUnlocked else { return }
        servicesStarted = true

        print("🔓 [tvOS] Subscription confirmed — starting services")
        // Eagerly reconcile the roamed TMDB key (synchronizable iCloud
        // Keychain + KVS + app-group local) at LAUNCH — not just when the
        // Theater tab first constructs TheaterLibrary — so a standalone
        // Apple TV can scan the moment the user opens Theater.
        MediaSourceRoaming.syncTMDBKey()
        // Theater mirrors: stream from the fastest reachable copy.
        MediaMirrorBootstrap.start()
        TVHiddenRemotesUnlock.registerDevice(
            id: DeviceIdentifier.shared.id,
            name: DeviceIdentifier.shared.deviceName
        )
        // Install the CloudKit lock subscription. Mac taps Lock →
        // writes a TVUnlockLock CKRecord matching this device's id
        // → CloudKit pushes to us via APNs → TVPushDelegate routes
        // it through. Bypasses the slow iCloud KVS path.
        TVUnlockCloudKit.shared.registerLockSubscriptionIfNeeded()
        Task { await TVPhotosCoordinator.shared.logLaunchEvidence() }
        startBrowsingServices()
    }

    /// The free home: only what browsing and playing files needs. No theater,
    /// mirrors, photos, push subscriptions or device registration.
    @MainActor
    private static func startFreeServices() {
        if EnterSpaceScreenshotMode.isActive { return }
        // A plan that ran out mid-session: the Music tab is gone. Stop rather
        // than pause, so the remote's play button cannot resume it.
        if servicesStarted, MusicPlayer.shared.isActive || !MusicPlayer.shared.queue.isEmpty {
            MusicPlayer.shared.stop()
        }
        startBrowsingServices()
    }

    @MainActor
    private static func startBrowsingServices() {
        guard !browsingStarted else { return }
        browsingStarted = true
        configureMediaStreamForTV()
        EnterSpaceEncryptionProvider.configureMediaStream()
        pollForConfEncryptionPassword()
        pollForClientCertificates()
    }

    /// Client certificates ride iCloud Keychain like the conf-encryption
    /// password, so they can land well after launch. Write whatever has
    /// arrived now and look again with backoff; each pass is one cheap
    /// Keychain read, and the files are what rclone reads (relative paths).
    @MainActor
    private static func pollForClientCertificates() {
        ClientCertificateManager.shared.reloadFromKeychain()
        Task.detached {
            for delay: UInt64 in [5, 30, 120, 300, 900] {
                try? await Task.sleep(nanoseconds: delay * NSEC_PER_SEC)
                if Task.isCancelled { return }
                await MainActor.run { ClientCertificateManager.shared.reloadFromKeychain() }
            }
        }
    }

    /// Force-pull the conf-encryption password from iCloud Keychain at
    /// startup. iCloud Keychain syncs lazily — on a fresh tvOS device
    /// the password may not appear in the local keychain at app launch
    /// even if it was set on Mac hours earlier. There's no public API
    /// to "force" iCloud Keychain; the closest we can do is keep
    /// querying so the keybag agent has repeated chances to fetch the
    /// entry. We back off generously and keep polling for the lifetime
    /// of the app session — once the password lands, we trigger
    /// updateConfig() and its post-write encrypt branch flips the
    /// on-disk rclone.conf from plaintext to RCLONE_ENCRYPT_V0:.
    @MainActor
    private static func pollForConfEncryptionPassword() {
        guard RcloneConfPasswordManager.password == nil else {
            print("🔒 [tvOS] Conf-encryption password already in Keychain at startup")
            return
        }
        print("🔒 [tvOS] No conf-encryption password in Keychain yet — polling iCloud Keychain in background")
        Task.detached {
            // Backoff: 2, 5, 10, 15, 30, 60, 120, 300s ... cap at 5 min.
            // Loops indefinitely so a slow iCloud Keychain sync still
            // results in encryption once the entry lands. Cheap call —
            // a single SecItemCopyMatching per tick.
            let backoff: [UInt64] = [2, 5, 10, 15, 30, 60, 120, 300]
            var idx = 0
            while !Task.isCancelled {
                let delay = backoff[min(idx, backoff.count - 1)] * NSEC_PER_SEC
                try? await Task.sleep(nanoseconds: delay)
                let pw = await MainActor.run { RcloneConfPasswordManager.password }
                if let pw, !pw.isEmpty {
                    let waited = (0...idx).map { Int(backoff[min($0, backoff.count - 1)]) }.reduce(0, +)
                    await MainActor.run {
                        print("🔒 [tvOS] Conf-encryption password arrived from iCloud Keychain after ~\(waited)s — re-running updateConfig to encrypt on disk")
                        // force: the config TEXT is unchanged, so the ConfSync
                        // idempotence gates would otherwise skip the pass —
                        // but the encrypt-on-disk step must run now that the
                        // password exists.
                        Rclone.getInstance().noteConfigReloadTrigger("tv-conf-password-arrived")
                        Rclone.getInstance().updateConfig(force: true)
                    }
                    return
                }
                idx += 1
            }
        }
    }

    /// Configure MediaStream with rclone RC server authentication headers for tvOS
    @MainActor
    private static func configureMediaStreamForTV() {
        let user = defaultUser
        let password = Rclone.getInstance().sharedPassword
        MediaStreamConfiguration.headerProvider = { url in
            guard url.host == "127.0.0.1" || url.host == "localhost" else {
                return nil
            }

            guard !password.isEmpty else {
                return nil
            }

            let loginString = "\(user):\(password)"
            guard let loginData = loginString.data(using: .utf8) else {
                return nil
            }

            let base64LoginString = loginData.base64EncodedString()
            return ["Authorization": "Basic \(base64LoginString)"]
        }

        // Server-trust evaluator for the RCStreamingResourceLoader's
        // URLSession — without this, AVPlayer's byte fetches over our
        // self-signed loopback HTTPS silently fail TLS, and no media
        // ever loads. Same hook the macOS / iOS configure call wires up.
        MediaStreamConfiguration.serverTrustEvaluator = { trust, host in
            return CertificateTrustHelper.shouldTrustCertificate(serverTrust: trust, forHost: host)
        }

        // Music: songs are read in-process in ranges (`espace-direct://`), the
        // same path the iPhone uses, so a song does not depend on the loopback
        // server. The `.playback` session keeps it going across tabs.
        MediaStreamConfiguration.directRangeReader = { remote, path, offset, length in
            try await DirectRcloneInterface.shared.readRange(remote: remote, path: path, offset: offset, length: length)
        }
        MediaStreamConfiguration.directSizeProvider = { remote, path in
            try await DirectRcloneInterface.shared.fileSize(remote: remote, path: path)
        }
        MediaStreamConfiguration.directAudioStreaming = true
        MediaStreamConfiguration.backgroundAudioEnabled = true

        // Playback position provider — loads saved position from iCloud KV Store
        MediaStreamConfiguration.positionProvider = { item in
            if let tvItem = item as? TVRemoteFileMediaItem {
                return await MainActor.run {
                    PlaybackPositionStore.load(remote: tvItem.remote, path: tvItem.remotePath)
                }
            }
            return nil
        }

        // Playback position saver — persists to iCloud KV Store for recently played tracking
        MediaStreamConfiguration.positionSaver = { item, position in
            if let tvItem = item as? TVRemoteFileMediaItem {
                await MainActor.run {
                    PlaybackPositionStore.save(remote: tvItem.remote, path: tvItem.remotePath, position: position)
                }
            }
        }
    }
}

/// Launch evidence for "my pictures are gone" reports: yes/no and counts only,
/// never names or contents.
enum TVLaunchEvidence {
    static func storage() -> [String] {
        func flag(_ url: URL?) -> String { url.map(TVStorage.isWritable) == true ? "yes" : "no" }
        return [
            "[Launch] writable working=\(flag(RcloneWorkingConfig.directoryURL)) "
                + "certificates=\(flag(RCCertificateBootstrap.certificatesDirectory)) "
                + "artwork=\(flag(ArtworkCache.defaultDirectory()))",
            "[Launch] tmdbKey=\(TheaterConfiguration.tmdbAPIKey == nil ? "no" : "yes") "
                + "entriesWithPoster=\(entriesWithPoster())",
        ]
    }

    /// Saved Theater entries that name a poster. Read in place: nothing moves.
    static func entriesWithPoster(at file: URL? = nil) -> Int {
        guard let url = file ?? TheaterDefaults.group.map({
            TheaterBlobStore.fileURL(forKey: "theaterLibraryCacheV1", in: $0)
        }),
              let data = try? Data(contentsOf: url),
              let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let entries = root["entries"] as? [[String: Any]] else { return 0 }
        return entries.filter { $0["posterPath"] is String }.count
    }
}
