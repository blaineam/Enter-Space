//
//  RemoteLockdownController.swift
//  EnterSpace
//
//  The app's side of Lockdown: asking the person before anything is opened up,
//  and applying a lock everywhere the moment it takes effect, including when an
//  unlock runs out.
//

#if !os(tvOS)
import FileProvider
import LocalAuthentication
import SwiftUI
#if os(macOS)
import AppKit
#else
import UIKit
#endif

@MainActor
final class RemoteLockdownController: ObservableObject {
    static let shared = RemoteLockdownController()

    /// Moves whenever what is locked may have changed; views read it.
    @Published private(set) var revision = 0
    @Published private(set) var failureMessage: String?

    typealias Authenticate = (_ reason: String) async -> Bool

    private let lockdown: RemoteLockdown
    private let authenticate: Authenticate
    private let layers: () -> [String: [String]]
    private let enforce: @MainActor (_ locked: [String]) -> Void
    private var expiryTimer: Timer?
    private var observers: [(NotificationCenter, NSObjectProtocol)] = []

    init(lockdown: RemoteLockdown = ESLockdown.shared,
         authenticate: @escaping Authenticate = RemoteLockdownController.systemAuthentication,
         layers: @escaping () -> [String: [String]] = ESLockdown.liveLayers,
         enforce: @escaping @MainActor ([String]) -> Void = RemoteLockdownController.enforceEverywhere) {
        self.lockdown = lockdown
        self.authenticate = authenticate
        self.layers = layers
        self.enforce = enforce
    }

    /// Face ID or Touch ID, with the passcode or password as the fallback.
    nonisolated static func systemAuthentication(reason: String) async -> Bool {
        let context = LAContext()
        guard context.canEvaluatePolicy(.deviceOwnerAuthentication, error: nil) else { return false }
        return (try? await context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason)) ?? false
    }

    // MARK: - Questions

    var hasLockdownRemotes: Bool { lockdown.hasLockdownRemotes }

    /// Whether the person put `name` itself in lockdown.
    func isInLockdown(_ name: String) -> Bool { lockdown.state.locked.contains(name) }

    /// Whether `name` is in lockdown or built on a remote that is.
    func isGuarded(_ name: String) -> Bool { lockdown.isGuarded(name, live: layers()) }

    func isLocked(_ name: String) -> Bool { lockdown.isLocked(name, live: layers()) }

    /// When the unlock that is letting `name` be used ends.
    func unlockedUntil(_ name: String) -> Date? {
        guard !isLocked(name) else { return nil }
        let state = lockdown.state
        return state.guards(of: name, live: layers()).compactMap { state.unlockedUntil[$0] }.min()
    }

    var timeout: LockTimeout { lockdown.state.timeout }

    // MARK: - Changes

    /// Turn lockdown on or off for `name`. Needs the person both ways.
    @discardableResult
    func setLockdown(_ on: Bool, for name: String) async -> Bool {
        guard on != isInLockdown(name) else { return true }
        let reason = on ? String(localized: "Turn on Lockdown") : String(localized: "Turn off Lockdown")
        guard await confirm(reason) else { return false }
        let current = layers()
        return change {
            $0.layers = current
            $0.setLockdown(on, for: name)
        }
    }

    @discardableResult
    func unlock(_ name: String) async -> Bool {
        guard isLocked(name) else { return true }
        guard await confirm(String(localized: "Unlock this storage")) else { return false }
        let current = layers()
        let now = lockdown.currentDate()
        return change {
            $0.layers = current
            $0.unlock(name, live: current, now: now)
        }
    }

    /// Unlock several remotes with one prompt.
    @discardableResult
    func unlock(allOf names: [String]) async -> Bool {
        guard names.contains(where: isLocked) else { return true }
        guard await confirm(String(localized: "Unlock this storage")) else { return false }
        let current = layers()
        let now = lockdown.currentDate()
        return change { state in
            state.layers = current
            for name in names { state.unlock(name, live: current, now: now) }
        }
    }

    /// Whether anything is locked right now.
    var anyLocked: Bool { lockdown.state.anyLocked(now: lockdown.currentDate()) }

    /// Unlock every lockdown remote with one prompt, for what covers them all.
    @discardableResult
    func unlockAll() async -> Bool {
        guard anyLocked else { return true }
        guard await confirm(String(localized: "Unlock all storage")) else { return false }
        let current = layers()
        let now = lockdown.currentDate()
        return change { state in
            state.layers = current
            for name in state.locked { state.unlock(name, live: current, now: now) }
        }
    }

    /// Locking never asks.
    func lockNow(_ name: String) {
        let current = layers()
        change { $0.lockAgain(name, live: current) }
    }

    func lockAll() {
        change { $0.lockAll() }
    }

    /// A longer timeout weakens the lock, so it needs the person.
    @discardableResult
    func setTimeout(_ timeout: LockTimeout) async -> Bool {
        if timeout.seconds > self.timeout.seconds, hasLockdownRemotes {
            guard await confirm(String(localized: "Change how long storage stays unlocked")) else { return false }
        }
        return change { $0.timeoutSeconds = timeout.rawValue }
    }

    private func confirm(_ reason: String) async -> Bool {
        let confirmed = await authenticate(reason)
        failureMessage = confirmed ? nil : String(localized: "Authentication failed. Please try again.")
        return confirmed
    }

    @discardableResult
    private func change(_ edit: (inout RemoteLockdownState) -> Void) -> Bool {
        let kept = lockdown.update(edit)
        if kept {
            apply()
        } else {
            failureMessage = String(localized: "The Lockdown setting could not be saved.")
        }
        return kept
    }

    // MARK: - Applying

    /// Apply what is locked now and wait for the next unlock to run out. Also
    /// the thing to do at launch and on coming to the front, because an unlock
    /// may have ended while the app was not running.
    func apply() {
        revision += 1
        let state = lockdown.state
        let current = layers()
        let now = lockdown.currentDate()
        let everyName = Set(state.locked).union(current.keys)
        enforce(everyName.filter { state.isLocked($0, live: current, now: now) }.sorted())
        scheduleExpiry()
    }

    private func scheduleExpiry() {
        expiryTimer?.invalidate()
        expiryTimer = nil
        let now = lockdown.currentDate()
        guard let next = lockdown.state.nextExpiry(now: now) else { return }
        let timer = Timer(timeInterval: max(0.5, next.timeIntervalSince(now) + 0.5), repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.apply() }
        }
        RunLoop.main.add(timer, forMode: .common)
        expiryTimer = timer
    }

    func start() {
        guard observers.isEmpty else { return }
        #if os(macOS)
        // A Mac that sleeps or locks its screen locks all storage again.
        let workspace = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.willSleepNotification, NSWorkspace.sessionDidResignActiveNotification] {
            observe(workspace, name) { $0.lockAll() }
        }
        observe(DistributedNotificationCenter.default(), Notification.Name("com.apple.screenIsLocked")) { $0.lockAll() }
        observe(.default, NSApplication.didBecomeActiveNotification) { $0.apply() }
        #else
        // Leaving the app does not lock: the point of unlocking is often to go
        // and use the storage in Files.
        observe(.default, UIApplication.didBecomeActiveNotification) { $0.apply() }
        #endif
        if hasLockdownRemotes { apply() }
    }

    private func observe(_ center: NotificationCenter, _ name: Notification.Name,
                         _ action: @escaping @MainActor (RemoteLockdownController) -> Void) {
        let token = center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                if let self, self.hasLockdownRemotes { action(self) }
            }
        }
        observers.append((center, token))
    }

    /// Tell everything outside the app's own windows what is locked.
    static func enforceEverywhere(locked: [String]) {
        NotificationCenter.default.post(name: .remoteLockdownEnforced, object: nil)
        Rclone.getInstance().applyWebAccessPolicy()
        MediaLibraryLockdown.enforce()
        // Take storage that is now in lockdown out of search results.
        SpotlightIndexManager.shared.purgeBlockedSources(sources: SpotlightIndexManager.discoverSources())
        #if os(macOS)
        FSKitMountManager.shared.reconcile()
        // A locked remote stays on the volume until its queued writes are
        // uploaded; look again until it can leave.
        if locked.contains(where: FSKitMountManager.hasPendingUploads) {
            DispatchQueue.main.asyncAfter(deadline: .now() + 10) {
                MainActor.assumeIsolated { RemoteLockdownController.shared.apply() }
            }
        }
        #endif
        Task {
            await ServeManager.shared.stopLockedServes()
            await ServeManager.shared.restartAllEnabledServes()
        }
        Task {
            let domain = NSFileProviderDomain(identifier: NSFileProviderDomainIdentifier(rawValue: "ReSpaceFiles"),
                                              displayName: "Enter Space")
            guard let manager = NSFileProviderManager(for: domain) else { return }
            // List the top level again first, so a locked remote leaves it, then
            // ask for the copies it already downloaded to be removed. Eviction
            // fails for a file still waiting to upload, which keeps that edit.
            try? await manager.signalEnumerator(for: .rootContainer)
            try? await manager.signalEnumerator(for: .workingSet)
            // Files may be holding the "not signed in" it was given for locked
            // storage. After an unlock it has to be told that is over.
            await FileProviderHealer.resetConnection(reason: "lockdown changed")
            for name in locked {
                do {
                    try await manager.evictItem(identifier: NSFileProviderItemIdentifier(name))
                } catch {
                    print("🔒 [Lockdown] downloaded copies of a locked remote were not all removed: \(error.localizedDescription)")
                }
            }
        }
    }
}

extension Notification.Name {
    static let remoteLockdownEnforced = Notification.Name("ESRemoteLockdownEnforced")
}

// MARK: - Views

/// `content`, or the unlock screen while `remote` is locked. The content is not
/// built while locked, so nothing behind the screen lists or loads.
struct RemoteLockdownGate<Content: View>: View {
    let remote: String
    var onClose: (() -> Void)?
    @ViewBuilder let content: () -> Content
    @ObservedObject private var controller = RemoteLockdownController.shared

    var body: some View {
        let _ = controller.revision
        if controller.isLocked(remote) {
            VStack(spacing: 16) {
                Image(systemName: "lock.fill")
                    .font(.system(size: 44))
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
                Text("This storage is locked")
                    .font(.headline)
                Button("Unlock") {
                    Task { await controller.unlock(remote) }
                }
                .buttonStyle(.borderedProminent)
                .accessibilityIdentifier("lockdown-unlock")
                if let message = controller.failureMessage {
                    Text(message)
                        .font(.caption)
                        .foregroundStyle(.red)
                        .multilineTextAlignment(.center)
                }
                if let onClose {
                    Button("Close", action: onClose)
                }
            }
            .padding(28)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            content()
        }
    }
}

/// `content`, which shows the rclone config, or the unlock screen while any
/// storage is locked: the config holds every remote's credentials.
struct ConfigLockdownGate<Content: View>: View {
    let showsConfig: Bool
    var onClose: (() -> Void)?
    @ViewBuilder let content: () -> Content
    @ObservedObject private var controller = RemoteLockdownController.shared

    var body: some View {
        let _ = controller.revision
        if showsConfig, controller.anyLocked {
            VStack(spacing: 16) {
                Image(systemName: "lock.fill")
                    .font(.system(size: 44))
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
                Text("The configuration holds the credentials of all your storage, including what is locked.")
                    .font(.headline)
                    .multilineTextAlignment(.center)
                Button("Unlock All") {
                    Task { await controller.unlockAll() }
                }
                .buttonStyle(.borderedProminent)
                .accessibilityIdentifier("lockdown-unlock-all")
                if let message = controller.failureMessage {
                    Text(message)
                        .font(.caption)
                        .foregroundStyle(.red)
                        .multilineTextAlignment(.center)
                }
                if let onClose {
                    Button("Close", action: onClose)
                }
            }
            .padding(28)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            content()
        }
    }
}

/// The lock shown beside a remote that Lockdown guards.
struct RemoteLockdownBadge: View {
    let remote: String
    @ObservedObject private var controller = RemoteLockdownController.shared

    var body: some View {
        let _ = controller.revision
        if controller.hasLockdownRemotes, controller.isGuarded(remote) {
            let locked = controller.isLocked(remote)
            Image(systemName: locked ? "lock.fill" : "lock.open")
                .font(.caption)
                .foregroundStyle(locked ? Color.secondary : Color.orange)
                .accessibilityLabel(locked ? Text("Locked") : Text("Unlocked"))
        }
    }
}

/// The Lockdown entries of a remote's context menu.
struct RemoteLockdownMenuItems: View {
    let remote: String
    @ObservedObject private var controller = RemoteLockdownController.shared

    var body: some View {
        let _ = controller.revision
        if controller.hasLockdownRemotes, controller.isGuarded(remote) {
            if controller.isLocked(remote) {
                Button {
                    Task { await controller.unlock(remote) }
                } label: {
                    Label("Unlock", systemImage: "lock.open")
                }
            } else {
                Button {
                    controller.lockNow(remote)
                } label: {
                    Label("Lock Now", systemImage: "lock")
                }
            }
        }
        if controller.isInLockdown(remote) {
            Button {
                Task { await controller.setLockdown(false, for: remote) }
            } label: {
                Label("Turn Off Lockdown", systemImage: "lock.slash")
            }
        } else {
            Button {
                Task { await controller.setLockdown(true, for: remote) }
            } label: {
                Label("Turn On Lockdown", systemImage: "lock.shield")
            }
        }
    }
}

/// The Lockdown section of Advanced Settings.
struct RemoteLockdownSettingsSection: View {
    @ObservedObject private var controller = RemoteLockdownController.shared

    var body: some View {
        let _ = controller.revision
        VStack(alignment: .leading, spacing: 10) {
            Text("Turn Lockdown on from a storage location's menu. Its contents then need Face ID, Touch ID or your passcode.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Picker("Stays unlocked for", selection: Binding(
                get: { controller.timeout },
                set: { value in Task { await controller.setTimeout(value) } })) {
                Text("1 minute").tag(LockTimeout.oneMinute)
                Text("5 minutes").tag(LockTimeout.fiveMinutes)
                Text("15 minutes").tag(LockTimeout.fifteenMinutes)
                Text("1 hour").tag(LockTimeout.oneHour)
            }
            if controller.hasLockdownRemotes {
                Button("Lock All Now") { controller.lockAll() }
            }
            Text("Lockdown controls access on this device; it does not add encryption. Locked storage is hidden from Files, Finder and the Enter Space volume. Web access is paused while any storage is locked. Scheduled syncs and backups keep running.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}
#endif
