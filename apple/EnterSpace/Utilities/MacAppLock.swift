//
//  MacAppLock.swift
//  EnterSpace
//
//  App Lock for the Mac: while locked, no app window is on screen and the menu
//  bar panel shows only the unlock screen.
//
//  The app has two dozen window scenes, with toolbars, sheets and more to come,
//  so the lock does not cover views one by one. It takes every window off the
//  screen, keeps taking off any that appear, and puts them back on unlock. Their
//  state is untouched.
//
//  This guards the app's interface. It does not lock storage mounted in Finder,
//  and scheduled syncs keep running.
//

#if os(macOS)
import AppKit
import LocalAuthentication
import SwiftUI

@MainActor
final class MacAppLock: ObservableObject {
    static let shared = MacAppLock()

    @Published private(set) var isEnabled: Bool
    @Published private(set) var isLocked: Bool
    @Published var timeout: LockTimeout {
        didSet { store.timeout = timeout }
    }
    @Published private(set) var failureMessage: String?

    /// Where the setting is kept. Replaced by tests.
    struct Store {
        var enabled: () -> Bool
        var setEnabled: (Bool) -> Void
        var storedTimeout: () -> Int?
        var storeTimeout: (Int) -> Void

        var timeout: LockTimeout {
            get { LockTimeout.stored(storedTimeout()) }
            nonmutating set { storeTimeout(newValue.rawValue) }
        }

        /// The Keychain, so that editing a preferences file does not turn the
        /// lock off. The preference is only a second witness for a launch at
        /// which the Keychain cannot be read: either one saying "on" locks.
        static var live: Store {
            let key = "mac-app-lock-enabled"
            let mirror = "MacAppLockEnabled"
            let timeoutKey = "MacAppLockTimeout"
            return Store(
                enabled: {
                    if let kept = KeychainManager.shared.getStringDeviceLocal(forKey: key) {
                        return kept == "true"
                    }
                    return UserDefaults.appGroup.bool(forKey: mirror)
                },
                setEnabled: { on in
                    KeychainManager.shared.setStringDeviceLocal(on ? "true" : "false", forKey: key)
                    UserDefaults.appGroup.set(on, forKey: mirror)
                },
                storedTimeout: { UserDefaults.appGroup.object(forKey: timeoutKey) as? Int },
                storeTimeout: { UserDefaults.appGroup.set($0, forKey: timeoutKey) })
        }
    }

    /// Ask the person to prove it is them. Replaced by tests.
    typealias Authenticate = (_ reason: String) async -> Bool

    private let store: Store
    private let authenticate: Authenticate
    private let now: () -> Date
    /// When the app was last in front while unlocked; nil while it is in front.
    private var leftAt: Date?
    private var idleTimer: Timer?
    private var observers: [(NotificationCenter, NSObjectProtocol)] = []
    /// Windows that stay on screen while locked: the ones showing the lock.
    private var lockWindows = NSHashTable<NSWindow>.weakObjects()
    /// Windows taken off screen by the lock, to bring back on unlock.
    private var hidden = NSHashTable<NSWindow>.weakObjects()
    private var unlockPanel: NSWindow?
    private var authenticating = false
    private var afterUnlock: [() -> Void] = []

    init(store: Store = .live,
         authenticate: @escaping Authenticate = MacAppLock.systemAuthentication,
         now: @escaping () -> Date = Date.init) {
        self.store = store
        self.authenticate = authenticate
        self.now = now
        let enabled = store.enabled()
        self.isEnabled = enabled
        // Always locked at launch.
        self.isLocked = enabled
        self.timeout = store.timeout
    }

    /// Touch ID or a paired watch, with the account password as the fallback.
    nonisolated static func systemAuthentication(reason: String) async -> Bool {
        let context = LAContext()
        guard context.canEvaluatePolicy(.deviceOwnerAuthentication, error: nil) else { return false }
        return (try? await context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason)) ?? false
    }

    // MARK: - Lifecycle

    /// Watch for the moments that lock, and keep windows hidden while locked.
    func start() {
        guard observers.isEmpty else { return }
        let workspace = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.willSleepNotification, NSWorkspace.screensDidSleepNotification,
                     NSWorkspace.sessionDidResignActiveNotification] {
            observe(workspace, name) { $0.lock() }
        }
        observe(DistributedNotificationCenter.default(), Notification.Name("com.apple.screenIsLocked")) { $0.lock() }
        let app = NotificationCenter.default
        observe(app, NSApplication.didResignActiveNotification) { $0.appWentAway() }
        observe(app, NSApplication.didBecomeActiveNotification) { $0.appCameBack() }
        for name in [NSWindow.didBecomeKeyNotification, NSWindow.didBecomeMainNotification,
                     NSWindow.didChangeOcclusionStateNotification, NSWindow.didUpdateNotification] {
            app.addObserver(self, selector: #selector(windowChanged(_:)), name: name, object: nil)
        }
        if isLocked { hideWindows() }
    }

    private func observe(_ center: NotificationCenter, _ name: Notification.Name,
                         _ action: @escaping @MainActor (MacAppLock) -> Void) {
        let token = center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                if let self { action(self) }
            }
        }
        observers.append((center, token))
    }

    // MARK: - Locking

    func lock() {
        guard isEnabled, !isLocked else { return }
        isLocked = true
        failureMessage = nil
        idleTimer?.invalidate()
        idleTimer = nil
        leftAt = nil
        hideWindows()
    }

    func appWentAway() {
        guard isEnabled, !isLocked, !authenticating else { return }
        leftAt = now()
        idleTimer?.invalidate()
        // The timer locks a window left visible on screen; `appCameBack`
        // covers a Mac that did not run it on time.
        idleTimer = Timer.scheduledTimer(withTimeInterval: timeout.seconds, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.lockIfIdleTooLong() }
        }
    }

    func appCameBack() {
        lockIfIdleTooLong()
        guard !isLocked else { return }
        idleTimer?.invalidate()
        idleTimer = nil
        leftAt = nil
    }

    func lockIfIdleTooLong() {
        guard let leftAt, timeout.hasExpired(lastUsed: leftAt, now: now()) else { return }
        lock()
    }

    @discardableResult
    func unlock() async -> Bool {
        guard isLocked else { return true }
        guard !authenticating else { return false }
        authenticating = true
        defer { authenticating = false }
        guard await authenticate(String(localized: "Unlock Enter Space")) else {
            failureMessage = String(localized: "Authentication failed. Please try again.")
            return false
        }
        isLocked = false
        failureMessage = nil
        showWindows()
        let waiting = afterUnlock
        afterUnlock = []
        waiting.forEach { $0() }
        return true
    }

    /// Run `action` now, or after the next unlock if the app is locked. For
    /// requests from outside the app, such as opened links.
    func whenUnlocked(_ action: @escaping () -> Void) {
        guard isLocked else { return action() }
        afterUnlock.append(action)
        showUnlockPanel()
    }

    /// Turning the lock on or off needs the person either way, so that a Mac
    /// left unlocked cannot have it quietly removed.
    @discardableResult
    func setEnabled(_ on: Bool) async -> Bool {
        guard on != isEnabled else { return true }
        authenticating = true
        defer { authenticating = false }
        let reason = on ? String(localized: "Turn on App Lock") : String(localized: "Turn off App Lock")
        guard await authenticate(reason) else { return false }
        store.setEnabled(on)
        isEnabled = on
        if !on {
            isLocked = false
            idleTimer?.invalidate()
            idleTimer = nil
            leftAt = nil
            showWindows()
        }
        return true
    }

    // MARK: - Windows

    /// A window showing the lock itself; it stays on screen while locked.
    func allowWhileLocked(_ window: NSWindow) {
        lockWindows.add(window)
        hidden.remove(window)
    }

    /// Whether the lock must take `window` off screen. The status item that
    /// carries the menu bar icon stays.
    func mustHide(_ window: NSWindow) -> Bool {
        isLocked && !lockWindows.contains(window)
            && !String(describing: type(of: window)).contains("StatusBarWindow")
    }

    @objc private func windowChanged(_ note: Notification) {
        guard isLocked, let window = note.object as? NSWindow, window.isVisible, mustHide(window) else { return }
        hide(window)
        // Something tried to show itself: offer the way in.
        showUnlockPanel()
    }

    private func hide(_ window: NSWindow) {
        hidden.add(window)
        window.orderOut(nil)
    }

    private func hideWindows() {
        guard let app = NSApp else { return }
        for window in app.windows where window.isVisible && mustHide(window) {
            hide(window)
        }
    }

    private func showWindows() {
        unlockPanel?.close()
        unlockPanel = nil
        let waiting = hidden.allObjects
        hidden.removeAllObjects()
        waiting.forEach { $0.orderFront(nil) }
    }

    /// A small window with the unlock screen, for when something other than
    /// the menu bar panel asked for the app.
    func showUnlockPanel() {
        guard isLocked, NSApp != nil else { return }
        if let unlockPanel {
            if !unlockPanel.isVisible { unlockPanel.makeKeyAndOrderFront(nil) }
            return
        }
        let panel = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 320, height: 300),
                             styleMask: [.titled, .closable], backing: .buffered, defer: false)
        panel.title = String(localized: "Enter Space")
        panel.isReleasedWhenClosed = false
        allowWhileLocked(panel)
        panel.contentView = NSHostingView(rootView: MacAppLockView(lock: self))
        panel.center()
        unlockPanel = panel
        panel.makeKeyAndOrderFront(nil)
        NSApp.activate()
    }
}

/// The unlock screen.
struct MacAppLockView: View {
    @ObservedObject var lock: MacAppLock

    var body: some View {
        VStack(spacing: 16) {
            Image(systemName: "lock.fill")
                .font(.system(size: 44))
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            Text("Enter Space is locked")
                .font(.headline)
            Button("Unlock") {
                Task { await lock.unlock() }
            }
            .buttonStyle(.borderedProminent)
            .keyboardShortcut(.defaultAction)
            .accessibilityIdentifier("mac-app-lock-unlock")
            if let message = lock.failureMessage {
                Text(message)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .multilineTextAlignment(.center)
            }
            Button("Quit Enter Space") { NSApp.terminate(nil) }
                .buttonStyle(.link)
        }
        .padding(28)
        .frame(minWidth: 280, minHeight: 260)
    }
}

/// Marks the window it is placed in as one that shows the lock.
private struct LockWindowMarker: NSViewRepresentable {
    let lock: MacAppLock

    final class Marker: NSView {
        var onWindow: ((NSWindow) -> Void)?
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let window { onWindow?(window) }
        }
    }

    func makeNSView(context: Context) -> Marker {
        let view = Marker()
        view.onWindow = { lock.allowWhileLocked($0) }
        return view
    }

    func updateNSView(_ view: Marker, context: Context) {
        if let window = view.window { lock.allowWhileLocked(window) }
    }
}

/// The menu bar panel's content: the app, or the lock in its place.
struct MacAppLockGate<Content: View>: View {
    @ObservedObject private var lock = MacAppLock.shared
    @ViewBuilder let content: () -> Content

    var body: some View {
        Group {
            if lock.isLocked {
                MacAppLockView(lock: lock)
                    .frame(minWidth: 360, minHeight: 320)
            } else {
                content()
            }
        }
        // The panel stays on screen while locked, showing only the lock.
        .background(LockWindowMarker(lock: lock))
    }
}

/// The App Lock section of Advanced Settings.
struct MacAppLockSettingsSection: View {
    @ObservedObject private var lock = MacAppLock.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Toggle(isOn: Binding(get: { lock.isEnabled },
                                 set: { on in Task { await lock.setEnabled(on) } })) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("App Lock")
                        .font(.subheadline)
                        .fontWeight(.semibold)
                    Text("Require Touch ID or your password to use Enter Space")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .toggleStyle(.switch)
            if lock.isEnabled {
                Picker("Lock after leaving the app", selection: $lock.timeout) {
                    Text("1 minute").tag(LockTimeout.oneMinute)
                    Text("5 minutes").tag(LockTimeout.fiveMinutes)
                    Text("15 minutes").tag(LockTimeout.fifteenMinutes)
                    Text("1 hour").tag(LockTimeout.oneHour)
                }
                Button("Lock Now") { lock.lock() }
                Text("It also locks when your Mac sleeps or the screen locks. App Lock does not lock storage in Finder, and scheduled syncs keep running.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}
#endif
