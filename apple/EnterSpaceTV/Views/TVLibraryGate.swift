//
//  TVLibraryGate.swift
//  EnterSpaceTV
//
//  This Apple TV's view of which libraries it may show (TVLibraryAccess):
//  the mode of each library, and whether the TV is currently unlocked from
//  an iPhone or Mac. Re-read when iCloud KVS changes, when a lock arrives,
//  when this TV changes a mode itself, and on a timer so an unlock that
//  runs out closes a locked library without anyone touching it.
//

import SwiftUI
import Combine

@MainActor
final class TVLibraryGate: ObservableObject {
    static let shared = TVLibraryGate()

    @Published private(set) var modes: [TVLibraryAccess.Library: TVLibraryAccess.Mode]
    @Published private(set) var deviceUnlocked: Bool

    private var observers: [AnyCancellable] = []
    private let readModes: () -> [TVLibraryAccess.Library: TVLibraryAccess.Mode]
    private let readUnlocked: () -> Bool

    /// The readers are injectable so tests never touch iCloud.
    init(readModes: @escaping () -> [TVLibraryAccess.Library: TVLibraryAccess.Mode] = {
             TVLibraryAccess.modes(deviceId: DeviceIdentifier.shared.id)
         },
         readUnlocked: @escaping () -> Bool = {
             TVHiddenRemotesUnlock.isUnlocked(deviceId: DeviceIdentifier.shared.id)
         },
         observe: Bool = true) {
        self.readModes = readModes
        self.readUnlocked = readUnlocked
        // Screenshot and UI-test launches never read iCloud: everything open.
        if EnterSpaceScreenshotMode.isActive {
            modes = TVLibraryAccess.decode(nil)
            deviceUnlocked = false
            return
        }
        modes = readModes()
        deviceUnlocked = readUnlocked()
        guard observe else { return }
        let center = NotificationCenter.default
        for name in [NSUbiquitousKeyValueStore.didChangeExternallyNotification,
                     Notification.Name.tvLibraryAccessChanged,
                     Notification.Name.tvHiddenRemotesLocked] {
            center.publisher(for: name)
                .receive(on: RunLoop.main)
                .sink { [weak self] _ in self?.refresh() }
                .store(in: &observers)
        }
        Timer.publish(every: 20, on: .main, in: .common)
            .autoconnect()
            .sink { [weak self] _ in self?.refresh() }
            .store(in: &observers)
    }

    func refresh() {
        if EnterSpaceScreenshotMode.isActive { return }
        let freshModes = readModes()
        let freshUnlocked = readUnlocked()
        if freshModes != modes { modes = freshModes }
        if freshUnlocked != deviceUnlocked { deviceUnlocked = freshUnlocked }
    }

    func mode(_ library: TVLibraryAccess.Library) -> TVLibraryAccess.Mode {
        modes[library] ?? .shown
    }

    func presentation(_ library: TVLibraryAccess.Library) -> TVLibraryAccess.Presentation {
        TVLibraryAccess.presentation(mode: mode(library), deviceUnlocked: deviceUnlocked)
    }

    /// Whether the library's content may appear anywhere (its tab, Search
    /// results, the Home shelf).
    func isOpen(_ library: TVLibraryAccess.Library) -> Bool {
        presentation(library) == .open
    }

    /// Change a mode from this Apple TV. Only while it is unlocked.
    @discardableResult
    func setMode(_ mode: TVLibraryAccess.Mode, for library: TVLibraryAccess.Library) -> Bool {
        guard deviceUnlocked else { return false }
        TVLibraryAccess.setMode(mode, for: library, deviceId: DeviceIdentifier.shared.id)
        refresh()
        return true
    }
}

/// What a locked library's tab shows: why it is closed and how to open it.
struct TVLibraryLockedView: View {
    let library: TVLibraryAccess.Library
    @ObservedObject var gate: TVLibraryGate

    @State private var showingUnlock = false

    var body: some View {
        VStack(spacing: 24) {
            Image(systemName: "lock.fill")
                .font(.system(size: 80))
                .foregroundStyle(.secondary)
            Text("\(tvLocalized(library.title)) Is Locked")
                .font(.title.weight(.bold))
            Text("This library is locked on this Apple TV. Unlock this Apple TV from Enter Space on your iPhone or Mac to open it.")
                .font(.headline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 820)
            Button {
                showingUnlock = true
            } label: {
                Label("Unlock from iPhone or Mac", systemImage: "lock.open")
                    .padding(.horizontal, 24)
                    .padding(.vertical, 10)
            }
            .buttonStyle(.borderedProminent)
            .padding(.top, 12)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(60)
        .fullScreenCover(isPresented: $showingUnlock) {
            TVHiddenRemotesUnlockPromptView(
                title: "Unlock This Apple TV",
                message: "\(tvLocalized(library.title)) is locked on this Apple TV. To open it for a few hours, open Enter Space on your iPhone or Mac and unlock this Apple TV.",
                onUnlocked: {
                    showingUnlock = false
                    gate.refresh()
                })
        }
    }
}
