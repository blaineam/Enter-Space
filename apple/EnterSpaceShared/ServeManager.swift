//
//  ServeManager.swift
//  EnterSpaceShared
//
//  General-purpose rclone serve manager. Supports all rclone serve types
//  (webdav, http, ftp, sftp, dlna, restic, s3) with configurable options
//  including SSL, authentication, port, and auto-start on launch.
//
//  On macOS, mountable serve types (WebDAV) can optionally use the external
//  EnterSpaceMount TOTP-encrypted helper app to mount as a Finder volume.
//
//  All rclone serve operations run on a detached Task with timeouts to
//  ensure that an unresponsive remote can never block the main app.
//

import Foundation
import Combine
#if canImport(CryptoKit)
import CryptoKit
#endif
#if os(macOS)
import AppKit
#endif

// MARK: - Serve Type

/// All rclone serve types available.
public enum ServeType: String, Codable, CaseIterable, Identifiable, Sendable {
    case webdav
    case http
    case ftp
    case sftp
    case dlna
    case restic
    case s3
    case nfs

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .webdav:  return "WebDAV"
        case .http:    return "HTTP"
        case .ftp:     return "FTP"
        case .sftp:    return "SFTP"
        case .dlna:    return "DLNA"
        case .restic:  return "Restic"
        case .s3:      return "S3"
        case .nfs:     return "NFS"
        }
    }

    /// Whether this serve type supports authentication.
    ///
    /// S3 authenticates with an access key / secret pair rather than a
    /// user/password (see `authVocabulary`). It sat in this list as
    /// unsupported for a long time — not because rclone can't do it, but
    /// because the credential encoding looked broken: `auth_key` has to be a
    /// JSON ARRAY of `"KEY,SECRET"` strings and a flat comma string fails with
    /// a misleading error. See `S3ServeCredentials` for the measurements.
    ///
    /// NFSv3 has no in-protocol auth — rclone's serve nfs intentionally
    /// omits it. We mitigate by forcing loopback-only binding (see
    /// `forceLoopbackOnly` and the bind logic in `startServe`).
    public var supportsAuth: Bool {
        switch self {
        case .webdav, .http, .ftp, .sftp, .restic, .s3: return true
        case .dlna, .nfs: return false
        }
    }

    /// What the two credential fields are CALLED for this serve type.
    ///
    /// S3 has no notion of a username or a password: clients ask for an Access
    /// Key ID and a Secret Access Key, and labelling those fields
    /// "Username"/"Password" sends people looking for a field their client does
    /// not have. Everything else keeps the generic pair.
    public var authVocabulary: ServeAuthVocabulary {
        self == .s3 ? .s3AccessKeys : .usernamePassword
    }

    /// Whether this serve type supports SSL/TLS certificates.
    public var supportsSSL: Bool {
        switch self {
        case .webdav, .http, .restic, .s3: return true
        case .ftp, .sftp, .dlna, .nfs: return false
        }
    }

    /// Whether this serve type can be mounted into the macOS filesystem via the helper.
    /// NFS is mountable on macOS only — we shell out to `/sbin/mount_nfs`
    /// in the helper rather than using NetFSMountURLSync (which can't
    /// inject the flags rclone's NFSv3 implementation requires).
    public var isMountable: Bool {
        switch self {
        case .webdav, .ftp, .nfs: return true
        default:                  return false
        }
    }

    /// True if this serve type has no authentication mechanism and MUST
    /// be restricted to loopback. NFS is the only such mountable type.
    /// Used to hide the "Bind to all interfaces" toggle and to enforce
    /// 127.0.0.1 binding regardless of saved config.
    public var forceLoopbackOnly: Bool {
        switch self {
        case .nfs: return true
        default:   return false
        }
    }

    public var icon: String {
        switch self {
        case .webdav:  return "externaldrive.connected.to.line.below"
        case .http:    return "globe"
        case .ftp:     return "arrow.up.arrow.down.circle"
        case .sftp:    return "lock.shield"
        case .dlna:    return "tv"
        case .restic:  return "archivebox"
        case .s3:      return "cloud"
        case .nfs:     return "server.rack"
        }
    }
}

// MARK: - Auth Vocabulary

/// What a serve type calls its two credential fields.
public enum ServeAuthVocabulary: Equatable, Sendable {
    /// Username + password (WebDAV, HTTP, FTP, SFTP, Restic).
    case usernamePassword
    /// Access Key ID + Secret Access Key (S3).
    case s3AccessKeys
}

// MARK: - Bind Policy

/// Where a serve is allowed to listen.
///
/// This is a pure decision so the rule "an unauthenticated serve NEVER leaves
/// the loopback interface" can be tested without starting anything. Enabling
/// S3 auth makes an S3 serve reachable from the LAN for the first time, so the
/// gate has to be provably intact.
public enum ServeBindDecision: Equatable, Sendable {
    /// Bind 127.0.0.1.
    case loopback
    /// Bind 0.0.0.0 — authenticated, and the user asked for it.
    case allInterfaces
    /// The user asked for 0.0.0.0 on a serve with no working authentication.
    /// Refuse: starting it would put the decrypted remote on the LAN.
    case refusedUnauthenticatedExposure
}

public enum ServeBindPolicy {
    /// Resolves the bind address for a configuration.
    ///
    /// * A type that cannot authenticate at all (NFS) is pinned to loopback and
    ///   the request to expose it is ignored, not refused — the UI hides the
    ///   toggle, so a stale saved value must not block the start.
    /// * A type that CAN authenticate but has auth switched off is refused
    ///   outright when it asks for 0.0.0.0.
    /// * `credentialsUsable` is the last gate: an S3 serve whose key/secret
    ///   would produce a server that rejects every client is not "authenticated"
    ///   in any useful sense, so it may not be exposed either.
    public static func decide(
        serveType: ServeType,
        useAuth: Bool,
        bindAllInterfaces: Bool,
        credentialsUsable: Bool = true
    ) -> ServeBindDecision {
        if serveType.forceLoopbackOnly { return .loopback }
        guard bindAllInterfaces else { return .loopback }
        guard useAuth, serveType.supportsAuth, credentialsUsable else {
            return .refusedUnauthenticatedExposure
        }
        return .allInterfaces
    }

    /// The literal address for a decision, or nil when the start must be refused.
    public static func address(for decision: ServeBindDecision) -> String? {
        switch decision {
        case .loopback:                       return "127.0.0.1"
        case .allInterfaces:                  return "0.0.0.0"
        case .refusedUnauthenticatedExposure: return nil
        }
    }
}

// MARK: - Remote Source

/// Which remotes to serve.
public enum ServeRemoteSource: Codable, Equatable {
    /// All enabled Finder remotes via a combined remote.
    case allEnabled
    /// A single named remote.
    case single(String)

    public var displayName: String {
        switch self {
        case .allEnabled:       return "All Enabled Remotes"
        case .single(let name): return name
        }
    }
}

// MARK: - Serve Configuration

/// Persistent configuration for a single serve instance.
public struct ServeConfiguration: Codable, Identifiable, Equatable {
    public var id: UUID
    public var name: String
    public var serveType: ServeType
    public var remoteSource: ServeRemoteSource
    /// Subpath within the selected remote (e.g. "Documents/Share"). Empty = root.
    public var remotePath: String
    public var port: Int?               // nil = auto-assign
    public var useSSL: Bool
    public var useAuth: Bool
    public var authUsername: String
    /// In-memory only; persisted separately in Keychain, excluded from Codable.
    public var authPassword: String
    public var startOnLaunch: Bool
    /// Mount as a Finder volume via the TOTP helper (macOS only, ignored on iOS).
    public var mountWithHelper: Bool
    /// Register a custom hostname in /etc/hosts so the Finder volume shows a friendly name.
    public var useCustomHostname: Bool
    /// User-specified hostname (FQDN or simple name). Empty = auto-derive from config name.
    public var customHostname: String
    /// Bind to 0.0.0.0 (all interfaces) instead of 127.0.0.1 (localhost only).
    public var bindAllInterfaces: Bool

    // Exclude authPassword from Codable to prevent plaintext storage
    private enum CodingKeys: String, CodingKey {
        case id, name, serveType, remoteSource, remotePath, port, useSSL, useAuth
        case authUsername, startOnLaunch, mountWithHelper, useCustomHostname
        case customHostname, bindAllInterfaces
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        name = try c.decode(String.self, forKey: .name)
        serveType = try c.decode(ServeType.self, forKey: .serveType)
        remoteSource = try c.decode(ServeRemoteSource.self, forKey: .remoteSource)
        remotePath = try c.decode(String.self, forKey: .remotePath)
        port = try c.decodeIfPresent(Int.self, forKey: .port)
        useSSL = try c.decode(Bool.self, forKey: .useSSL)
        useAuth = try c.decode(Bool.self, forKey: .useAuth)
        authUsername = try c.decode(String.self, forKey: .authUsername)
        authPassword = "" // loaded from Keychain separately
        startOnLaunch = try c.decode(Bool.self, forKey: .startOnLaunch)
        mountWithHelper = try c.decode(Bool.self, forKey: .mountWithHelper)
        useCustomHostname = try c.decode(Bool.self, forKey: .useCustomHostname)
        customHostname = try c.decode(String.self, forKey: .customHostname)
        bindAllInterfaces = try c.decode(Bool.self, forKey: .bindAllInterfaces)
    }

    public init(
        id: UUID = UUID(),
        name: String = "",
        serveType: ServeType = .webdav,
        remoteSource: ServeRemoteSource = .allEnabled,
        remotePath: String = "",
        port: Int? = nil,
        useSSL: Bool = false,
        useAuth: Bool = false,
        authUsername: String = "",
        authPassword: String = "",
        startOnLaunch: Bool = false,
        mountWithHelper: Bool = false,
        useCustomHostname: Bool = false,
        customHostname: String = "",
        bindAllInterfaces: Bool = false
    ) {
        self.id = id
        self.name = name.isEmpty ? serveType.displayName : name
        self.serveType = serveType
        self.remoteSource = remoteSource
        self.remotePath = remotePath
        self.port = port
        self.useSSL = useSSL
        self.useAuth = useAuth
        self.authUsername = authUsername
        self.authPassword = authPassword
        self.startOnLaunch = startOnLaunch
        self.mountWithHelper = mountWithHelper
        self.useCustomHostname = useCustomHostname
        self.customHostname = customHostname
        self.bindAllInterfaces = bindAllInterfaces
    }

    /// The resolved hostname: user-specified FQDN if set, otherwise auto-sanitized from name.
    public var effectiveHostname: String {
        let trimmed = customHostname.trimmingCharacters(in: .whitespaces)
        if !trimmed.isEmpty {
            return trimmed
        }
        // Auto-sanitize from name (simple hostname, no dots)
        let cleaned = name.lowercased()
            .map { $0.isLetter || $0.isNumber || $0 == "-" ? String($0) : "-" }
            .joined()
        let collapsed = cleaned
            .components(separatedBy: "-")
            .filter { !$0.isEmpty }
            .joined(separator: "-")
        return collapsed.isEmpty ? "enter-space" : collapsed
    }
}

// MARK: - Serve Instance (runtime state)

/// Runtime state for a running serve instance.
@MainActor
public class ServeInstance: ObservableObject, Identifiable {
    public let id: UUID                         // matches ServeConfiguration.id
    public let config: ServeConfiguration

    @Published public var isRunning = false
    @Published public var isMounted = false
    @Published public var isMounting = false
    @Published public var mountPath: String? = nil
    @Published public var serverId: String? = nil
    @Published public var actualPort: Int? = nil
    @Published public var statusMessage: String = ""

    init(config: ServeConfiguration) {
        self.id = config.id
        self.config = config
    }
}

#if os(macOS)
private enum HelperPaths {
    static let portFile: String = {
        let container = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: ESAppGroup.id)
        return (container?.appendingPathComponent("helper.port").path) ?? "/tmp/enterspace-helper.port"
    }()
    static let pidFile: String = {
        let container = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: ESAppGroup.id)
        return (container?.appendingPathComponent("helper.pid").path) ?? "/tmp/enterspace-helper.pid"
    }()
}
#endif

// MARK: - ServeManager

@MainActor
public class ServeManager: ObservableObject {
    public static let shared = ServeManager()

    /// All saved serve configurations.
    @Published public var configurations: [ServeConfiguration] = []

    /// Runtime instances keyed by configuration ID.
    @Published public var instances: [UUID: ServeInstance] = [:]

    /// Guards against concurrent sync operations per configuration.
    private var runningOps: Set<UUID> = []

    /// Combined remote name prefix for serve configs that use allEnabled.
    private let combinePrefix = ".enter-space-serve-"

    #if os(macOS)
    private var mountHealthTimer: Timer?
    private var isCheckingMounts = false
    #endif

    #if DEBUG
    /// Unit tests only: an instance that owns no saved configurations (unless
    /// `loadSaved`, which reads whatever `SharedData.testStoresOverride` holds)
    /// and installs none of the launch/wake observers that would start serves
    /// on their own. The shared instance reads the user's real configurations
    /// and keychain secrets the moment it is touched.
    init(testingLoadSaved loadSaved: Bool) {
        if loadSaved { loadConfigurations() }
    }
    #endif

    private init() {
        loadConfigurations()
        NotificationCenter.default.addObserver(
            forName: .rcloneServerReady, object: nil, queue: .main
        ) { [weak self] _ in
            guard let self else { return }
            Task { @MainActor [weak self] in
                await self?.startAutoLaunchServes()
                #if os(macOS)
                self?.startMountHealthMonitor()
                #endif
            }
        }

        #if os(macOS)
        // Also monitor wake from sleep to remount
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                // Brief delay after wake to let networking come up
                try? await Task.sleep(nanoseconds: 3_000_000_000)
                await self?.checkAndRemountServes()
            }
        }
        #endif
    }

    // MARK: - Persistence (local + iCloud backup)

    private static let storageKey = "serveConfigurations"
    private static var iCloudStore: NSUbiquitousKeyValueStore {
        #if DEBUG
        if let testKVS = SharedData.testStoresOverride?.kvs { return testKVS }
        #endif
        return .gatedDefault
    }

    // MARK: - Serve Password Keychain Helpers

    /// Keychain account for a serve's secret — the password for the
    /// user/password types, the Secret Access Key for S3. Secrets live here and
    /// only here: never in the plist, never in the rclone config file, never in
    /// a log line. Internal rather than private so tests can prove the
    /// round-trip against the real Keychain.
    nonisolated static func servePasswordKey(for id: UUID) -> String {
        "enter-space-serve-pass-\(id.uuidString)"
    }

    private func loadServePassword(for config: inout ServeConfiguration) {
        let key = Self.servePasswordKey(for: config.id)
        if let pass = KeychainManager.shared.getString(forKey: key) {
            config.authPassword = pass
            fputs("[ServeManager] loadServePassword: loaded password for '\(config.name)' (len=\(pass.count))\n", stderr)
        } else {
            fputs("[ServeManager] loadServePassword: no password in Keychain for '\(config.name)'\n", stderr)
        }
    }

    private func saveServePassword(for config: ServeConfiguration) {
        let key = Self.servePasswordKey(for: config.id)
        if !config.useAuth {
            // Only delete Keychain entry when auth is explicitly disabled
            fputs("[ServeManager] saveServePassword: auth disabled for '\(config.name)', deleting Keychain entry\n", stderr)
            KeychainManager.shared.delete(forKey: key)
        } else if !config.authPassword.isEmpty {
            // Save non-empty passwords to Keychain
            let ok = KeychainManager.shared.setString(config.authPassword, forKey: key)
            fputs("[ServeManager] saveServePassword: saved password for '\(config.name)' (len=\(config.authPassword.count), ok=\(ok))\n", stderr)
        } else {
            fputs("[ServeManager] saveServePassword: useAuth=true but password empty for '\(config.name)', leaving Keychain untouched\n", stderr)
        }
    }

    private func deleteServePassword(for id: UUID) {
        let key = Self.servePasswordKey(for: id)
        KeychainManager.shared.delete(forKey: key)
    }

    private func loadConfigurations() {
        // Prefer local UserDefaults first — it always reflects the latest save on
        // this device.  iCloud is only used as a fallback for fresh installs or new
        // devices where local storage is empty.  The old iCloud-first approach could
        // overwrite recent local changes with stale cloud data when iCloud sync
        // hadn't completed yet.
        SharedData.defaultsGroup?.synchronize()
        if let data = SharedData.defaultsGroup?.data(forKey: Self.storageKey),
           var configs = try? JSONDecoder().decode([ServeConfiguration].self, from: data) {
            for i in configs.indices { loadServePassword(for: &configs[i]) }
            configurations = configs
            fputs("[ServeManager] loadConfigurations: loaded \(configs.count) configs from local UserDefaults\n", stderr)
            for c in configs {
                fputs("[ServeManager]   '\(c.name)' useAuth=\(c.useAuth) user='\(c.authUsername)' passLen=\(c.authPassword.count)\n", stderr)
            }
            return
        }

        // Fall back to iCloud (fresh install / new device)
        Self.iCloudStore.synchronize()
        if let data = Self.iCloudStore.data(forKey: Self.storageKey),
           var configs = try? JSONDecoder().decode([ServeConfiguration].self, from: data) {
            for i in configs.indices { loadServePassword(for: &configs[i]) }
            configurations = configs
            // Save locally so future loads use local-first path
            SharedData.defaultsGroup?.set(data, forKey: Self.storageKey)
            SharedData.defaultsGroup?.synchronize()
            fputs("[ServeManager] loadConfigurations: loaded \(configs.count) configs from iCloud (fallback)\n", stderr)
            return
        }

        fputs("[ServeManager] loadConfigurations: no configs found in local or iCloud\n", stderr)
    }

    public func saveConfigurations() {
        fputs("[ServeManager] saveConfigurations: saving \(configurations.count) configs\n", stderr)
        // Persist auth passwords to Keychain (excluded from JSON)
        for config in configurations {
            saveServePassword(for: config)
        }
        // JSON encodes everything except authPassword
        guard let data = try? JSONEncoder().encode(configurations) else {
            fputs("[ServeManager] saveConfigurations: JSON encode failed!\n", stderr)
            return
        }
        // Save to local UserDefaults
        SharedData.defaultsGroup?.set(data, forKey: Self.storageKey)
        SharedData.defaultsGroup?.synchronize()
        // Backup to iCloud
        Self.iCloudStore.set(data, forKey: Self.storageKey)
        Self.iCloudStore.synchronize()
        fputs("[ServeManager] saveConfigurations: done (local + iCloud)\n", stderr)
    }

    public func addConfiguration(_ config: ServeConfiguration) {
        configurations.append(config)
        saveConfigurations()
    }

    public func updateConfiguration(_ config: ServeConfiguration) {
        fputs("[ServeManager] updateConfiguration: '\(config.name)' useAuth=\(config.useAuth) user='\(config.authUsername)' passLen=\(config.authPassword.count)\n", stderr)
        if let idx = configurations.firstIndex(where: { $0.id == config.id }) {
            let wasRunning = instances[config.id]?.isRunning == true
            configurations[idx] = config
            saveConfigurations()
            if wasRunning {
                // A running server still holds the OLD settings — the old
                // credentials most of all. Never leave it up while the screen
                // shows the new ones: stop it and bring it straight back on the
                // saved config, so what is displayed is what is being enforced.
                // The stale ServeInstance is dropped first; startServe would
                // otherwise reuse it and keep the previous config's mount data.
                Task { @MainActor in
                    await self.stopServe(configId: config.id)
                    self.instances.removeValue(forKey: config.id)
                    await self.startServe(config: config)
                }
            }
        } else {
            fputs("[ServeManager] updateConfiguration: config id \(config.id) not found in configurations array!\n", stderr)
        }
    }

    public func deleteConfiguration(_ config: ServeConfiguration) {
        Task { await stopServe(configId: config.id) }
        configurations.removeAll { $0.id == config.id }
        instances.removeValue(forKey: config.id)
        deleteServePassword(for: config.id)
        saveConfigurations()
        // Clean up the combine remote if it was allEnabled
        if case .allEnabled = config.remoteSource {
            Task { await deleteCombineRemote(for: config.id) }
        }
    }

    // MARK: - Auto-launch

    private func startAutoLaunchServes() async {
        #if !os(tvOS)
        // Starting on its own is automation.
        guard FreeAccess.automationAllowed else { return }
        #endif
        // FSKit test variant: do not auto-start serves (each one spawns an
        // rclone serve against a real remote and, on macOS, a mount plus a
        // 30s remount monitor). The variant's own App Group has no serve
        // configurations, but keep the guarantee structural.
        if ESAppGroup.isFSKitTestVariant {
            fputs("[ES_FSKIT_TEST] serve auto-launch suppressed\n", stderr)
            return
        }

        for config in configurations where config.startOnLaunch {
            await startServe(config: config)
        }
    }

    // MARK: - Mount Health Monitor (macOS)

    #if os(macOS)
    /// Starts a periodic timer to check if mounted serves are still mounted.
    private func startMountHealthMonitor() {
        mountHealthTimer?.invalidate()
        mountHealthTimer = Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                await self?.checkAndRemountServes()
            }
        }
    }

    /// Check all running, mount-enabled serves and remount any that lost their mount.
    private func checkAndRemountServes() async {
        // Prevent concurrent remount checks — the previous check may still be
        // waiting on a blocking NetFSMountURLSync call in the helper.
        guard !isCheckingMounts else {
            fputs("[ServeManager] Skipping mount check — previous check still running\n", stderr)
            return
        }
        isCheckingMounts = true
        defer { isCheckingMounts = false }

        for config in configurations where config.mountWithHelper && config.serveType.isMountable {
            guard let instance = instances[config.id],
                  instance.isRunning,
                  let port = instance.actualPort else { continue }

            // Skip if a mount is already in progress (from startServe or previous remount)
            if instance.isMounting {
                fputs("[ServeManager] healthCheck: '\(config.name)' skipped — mount in progress\n", stderr)
                continue
            }

            // Skip if already mounted
            if instance.isMounted {
                if let mp = instance.mountPath {
                    let stillMounted = FileManager.default.fileExists(atPath: mp) && isMountPoint(mp)
                    if stillMounted {
                        continue  // mounted and healthy
                    }
                    fputs("[ServeManager] healthCheck: '\(config.name)' mount lost at \(mp)\n", stderr)
                } else {
                    continue  // isMounted but no path — don't remount
                }
            } else {
                fputs("[ServeManager] healthCheck: '\(config.name)' not mounted, attempting mount\n", stderr)
            }

            instance.isMounted = false
            instance.mountPath = nil
            instance.isMounting = true
            instance.statusMessage = String(localized: "Remounting…")
            objectWillChange.send()

            let configId = config.id
            let configName = config.name
            let serveType = config.serveType
            let useSSL = config.useSSL
            let effectiveHostname = config.useCustomHostname ? config.effectiveHostname : nil
            let authUser = config.useAuth ? config.authUsername : nil
            let authPass = config.useAuth ? config.authPassword : nil

            let helperUp = await helperAvailable(for: .serve(serveType))
            if helperUp {
                let mp = await mountWithTimeout(port: port, serveType: serveType, name: configName, hostname: effectiveHostname, user: authUser, pass: authPass, ssl: useSSL, timeout: 30)
                if let mp {
                    instances[configId]?.isMounted = true
                    instances[configId]?.mountPath = mp
                    instances[configId]?.statusMessage = "Mounted at \(mp)"
                    fputs("[ServeManager] healthCheck: '\(configName)' remounted at \(mp)\n", stderr)
                } else {
                    instances[configId]?.statusMessage = "\(serveType.displayName) running (remount failed)"
                    fputs("[ServeManager] healthCheck: '\(configName)' remount failed\n", stderr)
                }
            } else {
                instances[configId]?.statusMessage = "\(serveType.displayName) running (helper not available)"
            }
            instances[configId]?.isMounting = false
            objectWillChange.send()
        }
    }

    /// Check if a path is an active mount point (not just an empty directory).
    private func isMountPoint(_ path: String) -> Bool {
        var pathStat = stat()
        var parentStat = stat()
        guard lstat(path, &pathStat) == 0,
              lstat((path as NSString).deletingLastPathComponent, &parentStat) == 0 else {
            return false
        }
        // Different device numbers mean it's a mount point
        return pathStat.st_dev != parentStat.st_dev
    }
    #endif

    // MARK: - Start / Stop

    public func startServe(config: ServeConfiguration, forceRemount: Bool = false) async {
        guard !runningOps.contains(config.id) else { return }
        runningOps.insert(config.id)
        defer { runningOps.remove(config.id) }

        let instance = instances[config.id] ?? ServeInstance(config: config)
        instances[config.id] = instance

        #if !os(tvOS)
        // A server hands its storage to whoever can sign in to it, so a locked
        // remote is not served.
        if case .single(let name) = config.remoteSource, ESLockdown.isLocked(name) {
            instance.statusMessage = String(localized: "This storage is locked")
            return
        }
        // Serving is a paid tool. Files and Finder do not come through here.
        if !FreeAccess.allows(tool: .serving) {
            instance.statusMessage = FreeAccess.Refusal(feature: .serving).errorDescription ?? ""
            return
        }
        #endif

        // If serve is already running, skip — prevents a second serve/start
        // which would allocate a DIFFERENT port and cause duplicate mounts.
        if instance.isRunning {
            fputs("[ServeManager] startServe: '\(config.name)' already running, skipping\n", stderr)
            return
        }

        // If a mount is already in progress, skip entirely.
        if instance.isMounting {
            fputs("[ServeManager] startServe: '\(config.name)' mount in progress, skipping\n", stderr)
            return
        }

        // If serving all enabled remotes, sync the combine remote first
        if case .allEnabled = config.remoteSource {
            // Mirror the FPE root exactly: enabled remotes MINUS hidden ones.
            // Serving raw enabledRemotes let hidden storage leak into the
            // serve while the Files/Finder root filtered it out.
            let hidden = Set(SharedData.hiddenRemoteNames)
            let remotes = Self.servable(SharedData.enabledRemotes.filter { !hidden.contains($0) })
            guard !remotes.isEmpty else {
                instance.statusMessage = String(localized: "No remotes enabled")
                return
            }
            await syncCombineRemote(configId: config.id, enabledRemoteNames: remotes)
        }

        // Determine FS path
        let fsPath: String
        let pathSuffix = config.remotePath.isEmpty ? "" : config.remotePath
        switch config.remoteSource {
        case .allEnabled:
            fsPath = "\(combinePrefix)\(config.id.uuidString):"
        case .single(let name):
            fsPath = "\(name):\(pathSuffix)"
        }

        // Find port
        let port = config.port ?? findAvailablePort()

        // S3 credentials are validated BEFORE anything is started. rclone will
        // happily start a server for a pair no S3 client can use (a 2-character
        // access key, a key with a space in it), and the result is a green,
        // apparently healthy serve whose every client fails for no visible
        // reason. An empty secret is worse still: the serve comes up and lets
        // in anyone who signs with an empty secret. Refuse instead.
        // See S3ServeCredentials for the measurements behind each rule.
        var s3CredentialsUsable = true
        if config.serveType == .s3 && config.useAuth {
            s3CredentialsUsable = S3ServeCredentials.isValidPair(
                accessKeyID: config.authUsername,
                secretAccessKey: config.authPassword
            )
            if !s3CredentialsUsable {
                instance.statusMessage = String(localized: "S3 credentials are not usable — open Edit and fix or regenerate them")
                instance.isRunning = false
                // Never log the credentials themselves, only their shape.
                fputs("[ServeManager] startServe: refusing '\(config.name)' — S3 credential pair rejected (keyLen=\(config.authUsername.count) secretLen=\(config.authPassword.count))\n", stderr)
                return
            }
        }

        // Build serve/start params.
        //
        // NFS has no in-protocol auth, so the bind address is locked to
        // 127.0.0.1 regardless of `bindAllInterfaces`. Anyone on the LAN
        // would otherwise get read access to the entire decrypted crypt
        // remote. The UI hides the toggle for NFS too.
        //
        // For authenticated types, exposing on 0.0.0.0 still requires
        // credentials to be set — and, for S3, usable ones.
        let bindDecision = ServeBindPolicy.decide(
            serveType: config.serveType,
            useAuth: config.useAuth,
            bindAllInterfaces: config.bindAllInterfaces,
            credentialsUsable: s3CredentialsUsable
        )
        if bindDecision == .loopback && config.bindAllInterfaces && config.serveType.forceLoopbackOnly {
            print("⚠️ [Serve] Ignoring bindAllInterfaces for \(config.serveType.displayName) (no auth) — forcing loopback")
        }
        guard let bindAddr = ServeBindPolicy.address(for: bindDecision) else {
            instance.statusMessage = String(localized: "Authentication required when binding to all interfaces")
            print("⚠️ [Serve] Blocked 0.0.0.0 binding without auth for '\(config.name)'")
            return
        }
        var params: [String: Any] = [
            "type": config.serveType.rawValue,
            "fs": fsPath,
            "addr": "\(bindAddr):\(port)"
        ]

        // VFS tuning for mountable serve types.
        //
        // IMPORTANT: rclone's serve/start RC endpoint parses params via
        // configstruct.SetAny which matches by SNAKE_CASE option name
        // (e.g. `vfs_cache_mode`), not the kebab-case CLI form
        // (`--vfs-cache-mode`). This block previously used hyphens so
        // every VFS setting was silently dropped — including `vfs-cache-mode`
        // itself, which left the mount running with no disk cache at all
        // and made crypt-wrapped backends like pcloud feel "slow as dirt".
        //
        // Tuning rationale (optimized for crypt-over-cloud workflows like
        // pcloud, gdrive, and S3 wrapped by `crypt`):
        //
        // * `vfs_cache_mode=full` — every read pulls the whole file into
        //   the on-disk cache first. Critical for crypt: random reads
        //   inside a file would otherwise re-fetch and re-decrypt every
        //   block on demand, killing throughput.
        // * `vfs_read_chunk_size` / `_limit` — start at 64M and let chunks
        //   grow to 1G. Crypt reads in 64KiB blocks; bigger HTTP ranges
        //   mean fewer round trips per file and far less per-block crypt
        //   overhead.
        // * `vfs_read_ahead=256M` — readahead during streaming so video
        //   playback doesn't stall on chunk boundaries.
        // * `buffer_size=64M` — per-file in-memory streaming buffer.
        // * `vfs_cache_max_size=20G` + `max_age=168h` — generous cache so
        //   recently viewed media stays warm for a week without paying
        //   the round-trip + decrypt cost again.
        // * `dir_cache_time=30m` + `poll_interval=30s` — long dir cache
        //   (so Finder's incessant readdir/stat doesn't hammer the
        //   backend) but rclone polls for backend change notifications
        //   every 30s so listings still pick up new files quickly. Was
        //   `5s` before, which made Finder thrash the API on every
        //   window refresh.
        // * `vfs_fast_fingerprint=true` + `no_checksum=true` — skip
        //   expensive modtime/hash checks on the hot path.
        // * `transfers=8` / `checkers=16` — pcloud and most cloud
        //   backends are happy with 4–8 parallel ops.
        // * Retries bumped from 1 → 3/5 so a single flaky request
        //   doesn't surface as a Finder I/O error.
        if config.serveType == .webdav || config.serveType == .ftp || config.serveType == .nfs {
            // VFS-scoped options live at the top of the params map —
            // serve/start passes the whole map through configstruct.SetAny
            // into vfscommon.Opt.
            //
            // Disk cache (the big one): without `vfs_cache_mode=full` every
            // random read inside a file re-fetches and re-decrypts the
            // backing block from the remote. For NFS this also gates
            // write support — without `full` the mount is read-only.
            params["vfs_cache_mode"] = "full"
            params["vfs_cache_max_size"] = "20G"
            params["vfs_cache_max_age"] = "168h"
            params["vfs_cache_poll_interval"] = "1m"
            params["vfs_write_back"] = "5s"

            // Read pipeline — large chunks + readahead amortize crypt cost.
            // Crypt reads in 64KiB blocks, so bigger HTTP ranges mean
            // fewer round trips per file.
            params["vfs_read_chunk_size"] = "64M"
            params["vfs_read_chunk_size_limit"] = "1G"
            params["vfs_read_ahead"] = "256M"

            // Long dir cache so Finder's readdir/stat storms don't hit
            // the backend on every window refresh. `poll_interval`
            // catches new files between cache rebuilds via the backend's
            // change-notification API (pcloud + gdrive support this).
            params["dir_cache_time"] = "30m"
            params["poll_interval"] = "30s"

            // Skip expensive integrity checks on the serve hot path —
            // crypt already authenticates blocks.
            params["vfs_fast_fingerprint"] = true
            params["no_checksum"] = true

            // Global config options have to be nested under `_config` —
            // top-level versions of these are silently ignored because
            // they don't exist on vfscommon.Opt.
            params["_config"] = [
                "BufferSize": "64M",
                "Transfers": 8,
                "Checkers": 16,
                "Timeout": "30s",
                "ConnectTimeout": "10s",
                "LowLevelRetries": 5,
                "Retries": 3
            ] as [String: Any]
        }

        // NFS-specific tuning. `nfs_cache_type=disk` is non-negotiable:
        // the default `memory` regenerates file handles every time the
        // serve restarts, which surfaces as ESTALE errors on the
        // mounted client after every wake-from-sleep remount. With
        // `disk` the handles persist under rclone's cache dir so the
        // same path always maps to the same handle across restarts.
        if config.serveType == .nfs {
            params["nfs_cache_type"] = "disk"
        }

        // Auth
        if config.useAuth && config.serveType.supportsAuth {
            if config.serveType == .s3 {
                // `serve s3` takes its credentials as `auth_key`: a JSON ARRAY
                // of "ACCESSKEY,SECRETKEY" strings. It must never be flattened
                // into a single comma string — rclone's rc decodes a flat
                // []string option as CSV, so "KEY,SECRET" arrives as the TWO
                // elements ["KEY","SECRET"] and authlistResolver rejects each
                // for "invalid auth pair: expecting a single comma". The array
                // form is the only shape that works. Build it in exactly one
                // place so nobody can simplify it back into a String.
                params["auth_key"] = S3ServeCredentials.authKeyPairs(
                    accessKeyID: config.authUsername,
                    secretAccessKey: config.authPassword
                )
            } else {
                params["user"] = config.authUsername
                params["pass"] = config.authPassword
            }
        }

        // SSL
        if config.useSSL && config.serveType.supportsSSL {
            if let certPath = SharedData.sslCertificatePath,
               let keyPath = SharedData.sslKeyPath {
                params["cert"] = certPath
                params["key"] = keyPath
            }
        }

        // Send serve/start to rclone RC with a timeout so it can't hang the app
        let serveResult = await sendServeStartWithTimeout(params: params, timeout: 15)

        guard let sid = serveResult?.serverId else {
            instance.statusMessage = String(localized: "Failed to start \(config.serveType.displayName) server")
            instance.isRunning = false
            return
        }

        instance.serverId = sid
        instance.actualPort = port
        instance.isRunning = true
        instance.statusMessage = String(localized: "\(config.serveType.displayName) running on port \(port)")
        objectWillChange.send()

        // macOS: mount via helper in background so it doesn't block the UI
        #if os(macOS)
        if config.mountWithHelper && config.serveType.isMountable {
            let configId = config.id
            let configName = config.name
            let serveTypeName = config.serveType.displayName
            let serveType = config.serveType
            let useSSL = config.useSSL
            let effectiveHostname = config.useCustomHostname ? config.effectiveHostname : nil
            let authUser = config.useAuth ? config.authUsername : nil
            let authPass = config.useAuth ? config.authPassword : nil
            instances[configId]?.isMounting = true
            fputs("[ServeManager] startServe: beginning mount for '\(configName)' on port \(port)\n", stderr)
            Task {
                defer {
                    instances[configId]?.isMounting = false
                    fputs("[ServeManager] startServe: mount task finished for '\(configName)' (isMounted=\(instances[configId]?.isMounted ?? false))\n", stderr)
                    objectWillChange.send()
                }
                let helperUp = await helperAvailable(for: .serve(serveType))
                if helperUp {
                    let mp = await mountWithTimeout(port: port, serveType: serveType, name: configName, hostname: effectiveHostname, user: authUser, pass: authPass, ssl: useSSL, timeout: 30, forceRemount: forceRemount)
                    if let mp {
                        instances[configId]?.isMounted = true
                        instances[configId]?.mountPath = mp
                        instances[configId]?.statusMessage = "Mounted at \(mp)"
                    } else {
                        instances[configId]?.statusMessage = "\(serveTypeName) running (mount failed)"
                    }
                } else {
                    instances[configId]?.statusMessage = "\(serveTypeName) running (helper not available)"
                }
            }
        }
        #endif
    }

    public func stopServe(configId: UUID) async {
        guard let instance = instances[configId] else { return }

        #if os(macOS)
        if instance.isMounted, let mp = instance.mountPath {
            await unmountWithTimeout(mountPath: mp, timeout: 8)
        }
        #endif

        if let sid = instance.serverId {
            await stopServeWithTimeout(serverId: sid, timeout: 10)
        }

        instance.isRunning = false
        instance.isMounted = false
        instance.mountPath = nil
        instance.serverId = nil
        instance.actualPort = nil
        instance.statusMessage = ""
        objectWillChange.send()
    }

    /// Restart all running serves that use allEnabled remotes (called when remotes toggle).
    /// We pass forceRemount=true so the helper explicitly tears down any leftover OS
    /// mount at the same host:port before mounting fresh — without this, the helper's
    /// mount-table reuse path would return the stale mount and Finder would keep
    /// showing the old combine-remote contents (missing the just-enabled remote).
    /// `remotes` without the locked ones.
    static func servable(_ remotes: [String]) -> [String] {
        #if os(tvOS)
        return remotes
        #else
        return ESLockdown.open(remotes)
        #endif
    }

    #if !os(tvOS)
    /// Stop the running servers of single remotes that are now locked.
    public func stopLockedServes() async {
        for config in configurations {
            guard case .single(let name) = config.remoteSource,
                  instances[config.id]?.isRunning == true, ESLockdown.isLocked(name) else { continue }
            await stopServe(configId: config.id)
        }
    }
    #endif

    #if !os(tvOS)
    /// Stop the servers a plan's end takes away. Their settings are kept.
    public func stopServesBeyondFreePlan() async {
        guard FreeAccess.isFree else { return }
        for config in configurations where instances[config.id]?.isRunning == true {
            await stopServe(configId: config.id)
        }
    }
    #endif

    public func restartAllEnabledServes() async {
        for config in configurations {
            guard case .allEnabled = config.remoteSource else { continue }
            if instances[config.id]?.isRunning == true {
                #if os(macOS)
                // Capture the mount path before stopServe clears it so we can also
                // force-unmount even if isMounted got out of sync with the OS state.
                let staleMount = instances[config.id]?.mountPath
                #endif
                await stopServe(configId: config.id)
                #if os(macOS)
                if let mp = staleMount {
                    await unmountWithTimeout(mountPath: mp, timeout: 5)
                }
                #endif
                await startServe(config: config, forceRemount: true)
            } else if config.startOnLaunch {
                // Instance not marked running in THIS app session — but a mount
                // from a previous session (app swap, crash, relaunch) can still
                // be visible in Finder, serving a STALE root forever because the
                // isRunning gate skipped it on every toggle. An auto-start serve
                // is supposed to be running anyway: start it with forceRemount
                // so the helper tears down any orphaned mount and the root
                // reflects the current enabled remotes.
                await startServe(config: config, forceRemount: true)
            } else {
                // Manual serve, not running: just refresh the combine remote so
                // the next manual start serves the current enabled set.
                let hidden = Set(SharedData.hiddenRemoteNames)
                let remotes = Self.servable(SharedData.enabledRemotes.filter { !hidden.contains($0) })
                if !remotes.isEmpty {
                    await syncCombineRemote(configId: config.id, enabledRemoteNames: remotes)
                }
            }
        }
    }

    // MARK: - Timeout Wrappers (avoids @Sendable capture of @MainActor self)

    nonisolated private func serveStartWithTimeout(params: [String: Any], timeout: Int) async -> ServeStartResult? {
        await withTaskGroup(of: ServeStartResult?.self) { group in
            group.addTask { await self.sendServeStart(params: params) }
            group.addTask { try? await Task.sleep(nanoseconds: UInt64(timeout) * 1_000_000_000); return nil }
            if let first = await group.next() { group.cancelAll(); return first }
            return nil
        }
    }

    private func sendServeStartWithTimeout(params: [String: Any], timeout: Int) async -> ServeStartResult? {
        await serveStartWithTimeout(params: params, timeout: timeout)
    }

    nonisolated private func serveStopWithTimeout(serverId: String, timeout: Int) async {
        await withTaskGroup(of: Bool.self) { group in
            group.addTask { await self.sendServeStop(serverId: serverId); return true }
            group.addTask { try? await Task.sleep(nanoseconds: UInt64(timeout) * 1_000_000_000); return false }
            _ = await group.next()
            group.cancelAll()
        }
    }

    private func stopServeWithTimeout(serverId: String, timeout: Int) async {
        await serveStopWithTimeout(serverId: serverId, timeout: timeout)
    }

    #if os(macOS)
    nonisolated private func mountHelperWithTimeout(port: Int, serveType: ServeType, name: String, hostname: String?, user: String?, pass: String?, ssl: Bool, timeout: Int, forceRemount: Bool) async -> String? {
        await withTaskGroup(of: String?.self) { group in
            group.addTask { await self.mountViaHelper(port: port, serveType: serveType, name: name, hostname: hostname, user: user, pass: pass, ssl: ssl, forceRemount: forceRemount) }
            group.addTask { try? await Task.sleep(nanoseconds: UInt64(timeout) * 1_000_000_000); return nil }
            if let first = await group.next() { group.cancelAll(); return first }
            return nil
        }
    }

    private func mountWithTimeout(port: Int, serveType: ServeType, name: String, hostname: String?, user: String?, pass: String?, ssl: Bool, timeout: Int, forceRemount: Bool = false) async -> String? {
        await mountHelperWithTimeout(port: port, serveType: serveType, name: name, hostname: hostname, user: user, pass: pass, ssl: ssl, timeout: timeout, forceRemount: forceRemount)
    }

    nonisolated private func unmountHelperWithTimeout(mountPath: String, timeout: Int) async {
        await withTaskGroup(of: Bool.self) { group in
            group.addTask { await self.unmountViaHelper(mountPath: mountPath); return true }
            group.addTask { try? await Task.sleep(nanoseconds: UInt64(timeout) * 1_000_000_000); return false }
            _ = await group.next()
            group.cancelAll()
        }
    }

    private func unmountWithTimeout(mountPath: String, timeout: Int) async {
        await unmountHelperWithTimeout(mountPath: mountPath, timeout: timeout)
    }
    #endif

    // MARK: - RC API Calls

    private struct ServeStartResult {
        let serverId: String?
    }

    private func sendServeStart(params: [String: Any]) async -> ServeStartResult? {
        let rclone = Rclone.getInstance()
        let rcUrl = await rclone.getRcUrl()
        let url = rcUrl.appendingPathComponent("serve/start")
        let password = rclone.sharedPassword

        var req = URLRequest(url: url, timeoutInterval: 12)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let loginData = "\(defaultUser):\(password)".data(using: .utf8)!
        req.setValue("Basic \(loginData.base64EncodedString())", forHTTPHeaderField: "Authorization")

        guard let body = try? JSONSerialization.data(withJSONObject: params) else { return nil }
        req.httpBody = body

        do {
            let (data, response) = try await CertificateTrustHelper.sharedTrustingSession.data(for: req)
            guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
                fputs("[Serve] serve/start failed: \(String(data: data, encoding: .utf8) ?? "")\n", stderr)
                return nil
            }
            if let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let sid = json["id"] as? String {
                fputs("[Serve] started: \(sid)\n", stderr)
                return ServeStartResult(serverId: sid)
            }
        } catch {
            fputs("[Serve] serve/start error: \(error)\n", stderr)
        }
        return nil
    }

    private func sendServeStop(serverId: String) async {
        let rclone = Rclone.getInstance()
        let rcUrl = await rclone.getRcUrl()
        let url = rcUrl.appendingPathComponent("serve/stop")
        let password = rclone.sharedPassword

        var req = URLRequest(url: url, timeoutInterval: 10)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let loginData = "\(defaultUser):\(password)".data(using: .utf8)!
        req.setValue("Basic \(loginData.base64EncodedString())", forHTTPHeaderField: "Authorization")
        if let body = try? JSONSerialization.data(withJSONObject: ["id": serverId]) {
            req.httpBody = body
            do { _ = try await CertificateTrustHelper.sharedTrustingSession.data(for: req) } catch {}
        }
        fputs("[Serve] stopped: \(serverId)\n", stderr)
    }

    // MARK: - Combine Remote

    private func syncCombineRemote(configId: UUID, enabledRemoteNames: [String]) async {
        struct Empty: Decodable {}
        let rclone = Rclone.getInstance()
        let combineName = "\(combinePrefix)\(configId.uuidString)"

        let upstreams = enabledRemoteNames.map { name -> String in
            let display = DeviceIdentifier.shared.removePrefix(from: name) ?? name
            return "\"\(display)=\(name):\""
        }.joined(separator: " ")

        // Delete existing
        let existsCheck = await withCheckedContinuation { (cont: CheckedContinuation<Bool, Never>) in
            let configParams: [String: Any] = ["name": combineName]
            let configData = try? JSONSerialization.data(withJSONObject: configParams)
            rclone.request(queryString: "config/get",
                           jsonData: configData, timeout: 10, decodeAs: [String: String].self
            ) { result, _ in cont.resume(returning: result != nil) }
        }
        if existsCheck, let d = try? JSONSerialization.data(withJSONObject: ["name": combineName]) {
            _ = await withCheckedContinuation { (cont: CheckedContinuation<Bool, Never>) in
                rclone.request(queryString: "config/delete", jsonData: d, timeout: 10,
                               decodeAs: Empty.self) { _, _ in cont.resume(returning: true) }
            }
        }

        // Create new
        let payload: [String: Any] = [
            "name": combineName, "type": "combine",
            "parameters": ["upstreams": upstreams]
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: payload) else { return }
        _ = await withCheckedContinuation { (cont: CheckedContinuation<Bool, Never>) in
            rclone.request(queryString: "config/create", jsonData: data, timeout: 10,
                           decodeAs: Empty.self) { _, err in
                fputs("[Serve] config/create \(combineName): \(err?.localizedDescription ?? "ok")\n", stderr)
                cont.resume(returning: err == nil)
            }
        }
    }

    private func deleteCombineRemote(for configId: UUID) async {
        struct Empty: Decodable {}
        let rclone = Rclone.getInstance()
        let combineName = "\(combinePrefix)\(configId.uuidString)"
        if let d = try? JSONSerialization.data(withJSONObject: ["name": combineName]) {
            _ = await withCheckedContinuation { (cont: CheckedContinuation<Bool, Never>) in
                rclone.request(queryString: "config/delete", jsonData: d, timeout: 10,
                               decodeAs: Empty.self) { _, _ in cont.resume(returning: true) }
            }
        }
    }

    // MARK: - Helper IPC (macOS only, TOTP-encrypted)

    #if os(macOS)

    /// Read the helper's current port from its port file. Returns nil if not available.
    #if DEBUG
    /// Unit tests only: answers every helper RPC in-process (nil = "helper not
    /// reachable") and stops the app launching the real helper. Without it a
    /// hosted settings view would probe — and even start — the owner's mount
    /// helper.
    nonisolated(unsafe) static var testingHelperResponder: (@Sendable ([String: Any]) -> [String: Any]?)?
    #endif

    nonisolated private func readHelperPort() -> UInt16? {
        guard let str = try? String(contentsOfFile: HelperPaths.portFile, encoding: .utf8),
              let port = UInt16(str.trimmingCharacters(in: .whitespacesAndNewlines)),
              port > 0 else { return nil }
        return port
    }

    /// Try to launch the helper app if it's not running. Returns true if launch was attempted.
    nonisolated private func launchHelperIfNeeded() -> Bool {
        #if DEBUG
        if Self.testingHelperResponder != nil { return false }
        #endif
        // Check if already running via PID file
        if let pidStr = try? String(contentsOfFile: HelperPaths.pidFile, encoding: .utf8),
           let pid = Int32(pidStr.trimmingCharacters(in: .whitespacesAndNewlines)),
           kill(pid, 0) == 0 {
            return false  // already running
        }

        // Try to find and launch the helper app via NSWorkspace (sandbox-safe)
        let searchPaths = [
            "/Applications/Enter Space Mount Helper.app",
            "/Applications/EnterSpaceMount.app",
            NSHomeDirectory() + "/Applications/Enter Space Mount Helper.app",
            NSHomeDirectory() + "/Applications/EnterSpaceMount.app",
            Bundle.main.bundlePath + "/Contents/Helpers/Enter Space Mount Helper.app",
            Bundle.main.bundlePath + "/Contents/Helpers/EnterSpaceMount.app",
        ]
        for appPath in searchPaths {
            let appURL = URL(fileURLWithPath: appPath)
            if FileManager.default.fileExists(atPath: appPath) {
                fputs("[HelperRPC] Launching helper from \(appPath)\n", stderr)
                let config = NSWorkspace.OpenConfiguration()
                config.activates = false
                config.createsNewApplicationInstance = false
                config.arguments = ["--background"]
                NSWorkspace.shared.openApplication(at: appURL, configuration: config) { _, error in
                    if let error {
                        fputs("[HelperRPC] NSWorkspace launch failed: \(error)\n", stderr)
                    }
                }
                return true
            }
        }

        fputs("[HelperRPC] Helper app not found in any search path\n", stderr)
        return false
    }

    nonisolated private func mountViaHelper(port: Int, serveType: ServeType, name: String, hostname: String? = nil, user: String? = nil, pass: String? = nil, ssl: Bool = false, forceRemount: Bool = false) async -> String? {
        // Resolve the host the mount client will connect to. Same rules
        // apply to NFS as to NetFS-backed mounts — a custom hostname
        // routes through /etc/hosts when it has no dots (auto-install
        // the entry if missing).
        let host: String = await {
            if let hostname, !hostname.isEmpty {
                if !hostname.contains(".") {
                    if !(await isHostnameInstalled(hostname: hostname)) {
                        _ = await setupHostname(hostname: hostname)
                    }
                }
                return hostname
            }
            // NFS defaults to 127.0.0.1 (loopback only — no in-protocol
            // auth, must not leak to other interfaces). NetFS defaults
            // to "localhost" which resolves the same way.
            return serveType == .nfs ? "127.0.0.1" : "localhost"
        }()

        // NFS takes a separate code path: it never goes through NetFS
        // (the macOS API can't inject the required v3/nolocks/noresvport
        // flags) and instead the helper shells out to /sbin/mount_nfs.
        // The mount point lives under ~/Library/Application Support so we
        // don't pollute /Volumes/ and avoid Spotlight indexing the
        // mounted cloud tree.
        if serveType == .nfs {
            return await mountNFSViaHelper(host: host, port: port, name: name, forceRemount: forceRemount)
        }
        let mountURL: String
        switch serveType {
        case .webdav:
            mountURL = "\(ssl ? "https" : "http")://\(host):\(port)"
        case .ftp:
            mountURL = "ftp://\(host):\(port)"
        default:
            return nil
        }

        // Retry mount a few times — the WebDAV serve may not be accepting
        // connections immediately after serve/start returns.
        for attempt in 1...3 {
            var req: [String: Any] = ["action": "mount", "url": mountURL, "name": name]
            if let user, !user.isEmpty { req["user"] = user }
            if let pass, !pass.isEmpty { req["pass"] = pass }
            if ssl { req["allowSelfSignedSSL"] = true }
            // Only set on the first attempt — once the helper has done a clean
            // remount, subsequent retries should not tear it back down.
            if forceRemount && attempt == 1 { req["forceRemount"] = true }
            guard let resp = await helperRPC(req) else { return nil } // helper unreachable
            if resp["ok"] as? Bool == true {
                return resp["mountPath"] as? String ?? "/Volumes/Enter Space"
            }
            let error = resp["error"] as? String ?? "unknown"
            fputs("[HelperRPC] mount attempt \(attempt)/3 failed: \(error)\n", stderr)
            if attempt < 3 {
                try? await Task.sleep(nanoseconds: 1_000_000_000) // 1s between retries
            }
        }
        return nil
    }

    /// NFS-specific mount path. The helper expects `{action: "mount-nfs",
    /// host, port, name, forceRemount?}` and replies with `{ok, mountPath}`.
    /// The helper handles mkdir, mount_nfs invocation, and stale-mount
    /// cleanup. `host` defaults to 127.0.0.1 when the caller didn't set
    /// a custom hostname; if a custom hostname was provided the helper
    /// uses it verbatim in the mount_nfs invocation (rclone bound the
    /// serve to 127.0.0.1, so the hostname must resolve to loopback —
    /// the mountViaHelper caller already installed an /etc/hosts entry
    /// when the hostname has no dots).
    nonisolated private func mountNFSViaHelper(host: String, port: Int, name: String, forceRemount: Bool) async -> String? {
        for attempt in 1...3 {
            var req: [String: Any] = ["action": "mount-nfs", "host": host, "port": port, "name": name]
            if forceRemount && attempt == 1 { req["forceRemount"] = true }
            guard let resp = await helperRPC(req) else { return nil }
            if resp["ok"] as? Bool == true {
                return resp["mountPath"] as? String
            }
            let error = resp["error"] as? String ?? "unknown"
            fputs("[HelperRPC] mount-nfs attempt \(attempt)/3 failed: \(error)\n", stderr)
            if attempt < 3 {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
            }
        }
        return nil
    }

    nonisolated private func unmountViaHelper(mountPath: String) async {
        let req: [String: Any] = ["action": "unmount", "mountPath": mountPath]
        _ = await helperRPC(req)
    }

    /// Ask the helper to open a path in Finder (helper is unsandboxed).
    public nonisolated func openInFinder(path: String) async {
        let req: [String: Any] = ["action": "open", "path": path]
        _ = await helperRPC(req)
    }

    // MARK: - FSKit (native POSIX volume) mounting
    //
    // FSKit volumes are backed directly by rclone's in-process VFS through the
    // `EnterSpaceFSKit` extension + the `vfsbridge` TCP server started in the
    // main app — no NetFS/NFS protocol layer. A sandboxed app cannot call
    // mount(2), so the unsandboxed helper runs `mount -F` for us (mirroring the
    // existing `mount-nfs` path). Migrate to the sandboxed `fsmount` API later
    // to retire the helper for this path entirely.

    /// Whether the installed helper advertises FSKit support (`mount -F`).
    public nonisolated func helperSupportsFSKit() async -> Bool {
        return await helperSupports(feature: "fskit")
    }

    /// Mount a remote as a native FSKit volume via the helper's `mount -F`.
    /// `bridgeAddr` is the "host:port" the EnterSpaceFSKit extension connects to
    /// (the vfsbridge TCP server). `fsName` is the module's FSShortName.
    /// Returns the mount path on success.
    public nonisolated func mountFSKit(name: String, fsName: String, bridgeAddr: String, forceRemount: Bool = false) async -> String? {
        // A route only below macOS 27. On 27 FSKitMountManager mounts app-direct
        // and never gets here; if something does, refuse without touching the
        // helper rather than launching it for a mount the table did not send it.
        guard await helperAvailable(for: .fskit) else {
            fputs("[FSKit] helper unavailable, or not a route for the FSKit volume on this macOS\n", stderr)
            return nil
        }
        for attempt in 1...3 {
            var req: [String: Any] = ["action": "mount-fskit", "fsName": fsName, "resource": bridgeAddr, "name": name]
            if forceRemount && attempt == 1 { req["forceRemount"] = true }
            guard let resp = await helperRPC(req) else { return nil }
            if resp["ok"] as? Bool == true {
                return resp["mountPath"] as? String
            }
            let error = resp["error"] as? String ?? "unknown"
            fputs("[FSKit] mount-fskit attempt \(attempt)/3 failed: \(error)\n", stderr)
            if attempt < 3 { try? await Task.sleep(nanoseconds: 1_000_000_000) }
        }
        return nil
    }

    /// Unmount a native FSKit volume (helper runs `umount`).
    public nonisolated func unmountFSKit(mountPath: String) async {
        let req: [String: Any] = ["action": "unmount-fskit", "mountPath": mountPath]
        _ = await helperRPC(req)
    }

    /// Check if a custom hostname is installed in /etc/hosts.
    public nonisolated func isHostnameInstalled(name: String) async -> Bool {
        let req: [String: Any] = ["action": "hostname-status", "hostname": name]
        let resp = await helperRPC(req)
        return resp?["installed"] as? Bool == true
    }

    /// Check if a hostname is installed, using the exact hostname string.
    public nonisolated func isHostnameInstalled(hostname: String) async -> Bool {
        let req: [String: Any] = ["action": "hostname-status", "hostname": hostname, "exact": true]
        let resp = await helperRPC(req)
        return resp?["installed"] as? Bool == true
    }

    /// Add a custom hostname to /etc/hosts (prompts for admin password).
    public nonisolated func setupHostname(name: String) async -> Bool {
        let req: [String: Any] = ["action": "setup-hostname", "hostname": name]
        let resp = await helperRPC(req)
        return resp?["ok"] as? Bool == true
    }

    /// Add an exact hostname to /etc/hosts (prompts for admin password).
    public nonisolated func setupHostname(hostname: String) async -> Bool {
        let req: [String: Any] = ["action": "setup-hostname", "hostname": hostname, "exact": true]
        let resp = await helperRPC(req)
        return resp?["ok"] as? Bool == true
    }

    /// Remove a custom hostname from /etc/hosts.
    public nonisolated func removeHostname(name: String) async -> Bool {
        let req: [String: Any] = ["action": "remove-hostname", "hostname": name]
        let resp = await helperRPC(req)
        return resp?["ok"] as? Bool == true
    }

    /// Remove an exact hostname from /etc/hosts.
    public nonisolated func removeHostname(hostname: String) async -> Bool {
        let req: [String: Any] = ["action": "remove-hostname", "hostname": hostname, "exact": true]
        let resp = await helperRPC(req)
        return resp?["ok"] as? Bool == true
    }

    /// Check if the helper app is available and supports a specific named
    /// feature (returned by `ping`). Returns false if the helper is
    /// reachable but too old to know about the feature. Pass nil to just
    /// check reachability (existing behavior).
    public nonisolated func helperSupports(feature: String) async -> Bool {
        let req: [String: Any] = ["action": "ping"]
        guard let resp = await helperRPC(req),
              resp["ok"] as? Bool == true else { return false }
        let features = (resp["features"] as? [String]) ?? []
        return features.contains(feature)
    }

    /// Reach the helper — launching it if it is installed but not running —
    /// but only for a mount the route table sends there.
    ///
    /// This is the funnel between "something wants a Finder volume" and "the
    /// helper gets launched". Serve volumes always resolve to the helper
    /// (NetFS / mount_nfs); the FSKit volume resolves to it only below macOS 27,
    /// and `FSKitMountManager` takes that decision before it ever calls
    /// `mountFSKit`. Keeping the launch behind the table means no caller can
    /// bring the helper up on a system where the table says it is not needed.
    public nonisolated func helperAvailable(for volume: ESMountRoute.Volume) async -> Bool {
        guard ESMountRoute.route(for: volume) == .helper else { return false }
        return await isHelperAvailable()
    }

    /// Check if the helper app is available (responds to encrypted ping).
    /// If not running, attempts to launch it and waits briefly for it to start.
    public nonisolated func isHelperAvailable() async -> Bool {
        let req: [String: Any] = ["action": "ping"]
        let resp = await helperRPC(req)
        if resp?["ok"] as? Bool == true { return true }

        // Try to launch the helper
        fputs("[HelperRPC] Helper not reachable, attempting launch…\n", stderr)
        if launchHelperIfNeeded() {
            // Wait up to 3 seconds for helper to start and write its port file
            for _ in 0..<6 {
                try? await Task.sleep(nanoseconds: 500_000_000) // 0.5s
                let pingResp = await helperRPC(req)
                if pingResp?["ok"] as? Bool == true {
                    fputs("[HelperRPC] Helper launched successfully\n", stderr)
                    return true
                }
            }
        }
        fputs("[HelperRPC] Helper not available\n", stderr)
        return false
    }

    /// Send an RPC request to the helper via TCP with length-prefixed frames.
    nonisolated private func helperRPC(_ request: [String: Any]) async -> [String: Any]? {
        #if DEBUG
        if let responder = Self.testingHelperResponder { return responder(request) }
        #endif
        guard let port = readHelperPort() else {
            fputs("[HelperRPC] No port file found\n", stderr)
            return nil
        }

        let reqJSON: Data
        let encrypted: Data
        do {
            reqJSON = try JSONSerialization.data(withJSONObject: request)
            encrypted = try totpEncrypt(reqJSON)
        } catch {
            fputs("[HelperRPC] encrypt failed: \(error)\n", stderr)
            return nil
        }

        // Connect via raw TCP socket
        let fd = socket(AF_INET, SOCK_STREAM, IPPROTO_TCP)
        guard fd >= 0 else {
            fputs("[HelperRPC] socket() failed\n", stderr)
            return nil
        }
        defer { close(fd) }

        // Set socket timeout
        var tv = timeval(tv_sec: 6, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")

        let connectResult = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard connectResult == 0 else {
            fputs("[HelperRPC] connect failed to port \(port)\n", stderr)
            return nil
        }

        // Send: 4-byte big-endian length + encrypted payload
        var msgLen = UInt32(encrypted.count).bigEndian
        let lenData = Data(bytes: &msgLen, count: 4)
        guard fdWriteAll(fd, lenData), fdWriteAll(fd, encrypted) else {
            fputs("[HelperRPC] write failed\n", stderr)
            return nil
        }

        // Read: 4-byte length + response
        guard let respLenData = fdReadExact(fd, count: 4) else {
            fputs("[HelperRPC] read response length failed\n", stderr)
            return nil
        }
        let respLen = respLenData.withUnsafeBytes { $0.load(as: UInt32.self).bigEndian }
        guard respLen > 0, respLen < 1_000_000 else {
            fputs("[HelperRPC] invalid response length: \(respLen)\n", stderr)
            return nil
        }
        guard let respData = fdReadExact(fd, count: Int(respLen)) else {
            fputs("[HelperRPC] read response body failed\n", stderr)
            return nil
        }

        do {
            let plain = try totpDecrypt(respData)
            let result = try JSONSerialization.jsonObject(with: plain) as? [String: Any]
            fputs("[HelperRPC] success: \(result?["ok"] ?? "nil")\n", stderr)
            return result
        } catch {
            fputs("[HelperRPC] decrypt/parse response failed: \(error)\n", stderr)
            return nil
        }
    }

    /// Read exactly `count` bytes from a file descriptor.
    nonisolated private func fdReadExact(_ fd: Int32, count: Int) -> Data? {
        var buf = [UInt8](repeating: 0, count: count)
        var offset = 0
        while offset < count {
            let n = read(fd, &buf[offset], count - offset)
            if n <= 0 { return nil }
            offset += n
        }
        return Data(buf)
    }

    /// Write all bytes of Data to a file descriptor.
    nonisolated private func fdWriteAll(_ fd: Int32, _ data: Data) -> Bool {
        data.withUnsafeBytes { buf -> Bool in
            guard let base = buf.baseAddress else { return false }
            var written = 0
            while written < data.count {
                let n = write(fd, base + written, data.count - written)
                if n <= 0 { return false }
                written += n
            }
            return true
        }
    }

    // TOTP crypto — mirrors NFSServerManager (shared with the helper's MountHelperCore)
    private enum SharedSecret {
        private static let keychainKey = "enter-space-ipc-secret"

        private static var _cached: SymmetricKey?

        private static var secretFileURL: URL {
            if let container = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: ESAppGroup.id) {
                return container.appendingPathComponent("ipc.secret")
            }
            let home = FileManager.default.homeDirectoryForCurrentUser
            let dir = home.appendingPathComponent("Library/Group Containers/group.com.blainemiller.ReSpace")
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            return dir.appendingPathComponent("ipc.secret")
        }

        private static func writeToFile(_ data: Data) {
            let url = secretFileURL
            try? data.write(to: url)
            try? FileManager.default.setAttributes(
                [.posixPermissions: 0o600], ofItemAtPath: url.path)
        }

        static var symmetricKey: SymmetricKey {
            if let cached = _cached { return cached }
            if let existing = KeychainManager.shared.getDataDeviceLocal(forKey: keychainKey),
               existing.count == 32 {
                writeToFile(existing)
                let key = SymmetricKey(data: existing)
                _cached = key
                return key
            }
            var bytes = [UInt8](repeating: 0, count: 32)
            _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
            let secret = Data(bytes)
            KeychainManager.shared.setDataDeviceLocal(secret, forKey: keychainKey)
            writeToFile(secret)
            let key = SymmetricKey(data: secret)
            _cached = key
            return key
        }
    }

    private let totpStep: UInt64 = 30

    nonisolated private func totpKey(for step: UInt64) -> SymmetricKey {
        var s = step.bigEndian
        let mac = HMAC<SHA256>.authenticationCode(
            for: Data(bytes: &s, count: 8), using: SharedSecret.symmetricKey
        )
        return SymmetricKey(data: Data(mac))
    }

    nonisolated private func currentStep() -> UInt64 {
        UInt64(Date().timeIntervalSince1970) / totpStep
    }

    nonisolated private func totpEncrypt(_ plain: Data) throws -> Data {
        let step = currentStep()
        let sealed = try AES.GCM.seal(plain, using: totpKey(for: step))
        guard let combined = sealed.combined else { throw CocoaError(.coderValueNotFound) }
        var stepBE = step.bigEndian
        var out = Data(bytes: &stepBE, count: 8)
        out.append(combined)
        return out
    }

    nonisolated private func totpDecrypt(_ data: Data) throws -> Data {
        guard data.count > 8 else { throw CocoaError(.coderReadCorrupt) }
        let step = data[..<data.index(data.startIndex, offsetBy: 8)]
            .withUnsafeBytes { $0.load(as: UInt64.self).byteSwapped }
        let now = currentStep()
        guard step >= now &- 1 && step <= now &+ 1 else { throw CocoaError(.coderReadCorrupt) }
        let sealed = try AES.GCM.SealedBox(combined: data.dropFirst(8))
        return try AES.GCM.open(sealed, using: totpKey(for: step))
    }
    #endif

    // MARK: - Utilities

    private func findAvailablePort() -> Int {
        let base = 49200 + Int.random(in: 0...800)
        for offset in 0..<50 {
            let port = base + offset
            if isPortAvailable(port) { return port }
        }
        return 58049
    }

    private func isPortAvailable(_ port: Int) -> Bool {
        let fd = socket(AF_INET, SOCK_STREAM, IPPROTO_TCP)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = in_port_t(port).bigEndian
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        return withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        } == 0
    }


    // MARK: - Rclone CLI Setup (macOS only)

    #if os(macOS)
    /// Generates a shell command that configures the rclone CLI to use Enter Space's rclone.conf.
    public static func rcloneCLISetupCommand() -> String? {
        guard let appGroupURL = FileManager.default.containerURL(
            forSecurityApplicationGroupIdentifier: ESAppGroup.id
        ) else { return nil }
        let configPath = appGroupURL.appendingPathComponent("Documents/rclone.conf").path
        return "export RCLONE_CONFIG=\"\(configPath)\""
    }

    /// True when the file the CLI setup command points at is encrypted, so
    /// the rclone CLI will ask for the config password.
    public static func rcloneCLIConfigIsEncrypted() -> Bool {
        guard let appGroupURL = FileManager.default.containerURL(
            forSecurityApplicationGroupIdentifier: ESAppGroup.id
        ),
              let handle = try? FileHandle(forReadingFrom: appGroupURL.appendingPathComponent("Documents/rclone.conf"))
        else { return false }
        defer { try? handle.close() }
        let header = (try? handle.read(upToCount: 8 * 1024)) ?? Data()
        return RcloneConfCrypto.isEncrypted(header)
    }
    #endif
}
