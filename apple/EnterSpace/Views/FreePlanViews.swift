//
//  FreePlanViews.swift
//  Enter Space
//
//  The screens of the free plan on iPhone, iPad and Mac: the choice of the one
//  open location, what a locked location shows, and what a paid feature shows.
//  The rules themselves are in `FreeAccess`.
//

import SwiftUI

// MARK: - Paid labels

/// Marks what needs a plan, only while there is none.
@MainActor
enum PlanText {
    static var isFree: Bool {
        SubscriptionManager.shared.status == .notSubscribed && !EnterSpaceScreenshotMode.isActive
    }

    /// `title` (already localized), with "(Paid)" on the free plan.
    static func paid(_ title: String) -> String {
        isFree ? String(format: String(localized: "%@ (Paid)"), title) : title
    }
}

/// A menu bar command that opens something paid.
struct PaidMenuItem: View {
    let title: String
    let action: () -> Void
    @ObservedObject private var subscriptionManager = SubscriptionManager.shared

    var body: some View {
        Button(PlanText.paid(title), action: action)
    }
}

/// A paid section inside a settings screen: says so and leads to the plans.
struct PaidSectionNotice: View {
    let feature: PlanFeature

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label("Paid Feature", systemImage: "lock.fill")
                .font(.subheadline.weight(.semibold))
            Text(PaidFeatureScreen.message(feature))
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            SeePlansButtons()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

// MARK: - Gates

extension View {
    /// A paid screen. Without a plan its content is not built at all, so
    /// nothing in it starts. A window made with AppKit passes `onClose`:
    /// `dismiss` does nothing there.
    func requiresPlan(_ feature: PlanFeature, onClose: (() -> Void)? = nil) -> some View {
        modifier(PlanGate(feature: feature, onClose: onClose))
    }

    /// The file browser of `remote`, or the way to open it.
    func requiresLocation(_ remote: String, onClose: @escaping () -> Void) -> some View {
        modifier(LocationGate(remote: remote, onClose: onClose))
    }

    /// The choice of location after a plan ends, and the screen a paid action
    /// raises. Goes once on the app's root view.
    func freePlanSurfaces() -> some View {
        modifier(FreePlanSurfaces())
    }
}

private struct PlanGate: ViewModifier {
    let feature: PlanFeature
    let onClose: (() -> Void)?
    @ObservedObject private var subscriptionManager = SubscriptionManager.shared
    @Environment(\.dismiss) private var dismiss

    func body(content: Content) -> some View {
        if subscriptionManager.status == .notSubscribed && !EnterSpaceScreenshotMode.isActive {
            PaidFeatureScreen(feature: feature) {
                if let onClose { onClose() } else { dismiss() }
            }
        } else {
            content
        }
    }
}

private struct LocationGate: ViewModifier {
    let remote: String
    let onClose: () -> Void
    @ObservedObject private var subscriptionManager = SubscriptionManager.shared
    /// Bumped when the chosen location changes.
    @State private var generation = 0

    func body(content: Content) -> some View {
        Group {
            if subscriptionManager.status == .notSubscribed && generation >= 0
                && FreeAccess.isLocked(remote) {
                LockedLocationScreen(remote: remote, onClose: onClose)
            } else {
                content
                    // Using the only location makes it the chosen one.
                    .onAppear { _ = FreeAccess.allows(remote + ":") }
                    // The browser is often above the root view.
                    .modifier(PaidRequestOverlay())
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: FreeAccess.didChange)) { _ in
            generation += 1
        }
    }
}

/// Which surface answers a request for a paid feature: the one that appeared last.
@MainActor
private enum PaidRequestSurfaces {
    static var stack: [UUID] = []
}

/// Shows the screen a paid action raises, over whatever it is attached to.
private struct PaidRequestOverlay: ViewModifier {
    @State private var id = UUID()
    @State private var requested: PlanFeature?

    func body(content: Content) -> some View {
        content
            // An overlay, not a sheet: a sheet closes the Mac's menu bar window.
            .overlay {
                if let requested {
                    PaidFeatureScreen(feature: requested) { self.requested = nil }
                }
            }
            .onAppear {
                PaidRequestSurfaces.stack.removeAll { $0 == id }
                PaidRequestSurfaces.stack.append(id)
            }
            .onDisappear { PaidRequestSurfaces.stack.removeAll { $0 == id } }
            .onReceive(NotificationCenter.default.publisher(for: FreeAccess.paidFeatureRequested)) { note in
                guard PaidRequestSurfaces.stack.last == id else { return }
                requested = (note.userInfo?["feature"] as? String).flatMap(PlanFeature.init(rawValue:))
            }
    }
}

private struct FreePlanSurfaces: ViewModifier {
    @ObservedObject private var subscriptionManager = SubscriptionManager.shared
    @State private var choosing = false

    func body(content: Content) -> some View {
        content
            .overlay {
                if choosing {
                    FreeLocationPicker {
                        FreeAccess.dismissChoice()
                        choosing = false
                    }
                }
            }
            .modifier(PaidRequestOverlay())
            .task(id: subscriptionManager.status) {
                choosing = false
                guard subscriptionManager.status == .notSubscribed else { return }
                // A Suite plan from iCloud may still be on its way.
                try? await Task.sleep(nanoseconds: 3_000_000_000)
                guard !Task.isCancelled else { return }
                choosing = FreeAccess.needsChoice
            }
    }
}

// MARK: - Plans

/// Opens Enter Space's plans, and the Miller Suite plans once they are listed.
struct SeePlansButtons: View {
    @ObservedObject private var subscriptionManager = SubscriptionManager.shared
    @State private var showingPlans = false
    @State private var showingSuitePlans = false
    var body: some View {
        VStack(spacing: 10) {
            Button("See Paid Plans") {
                #if os(macOS)
                AppDelegate.shared?.openWindow(id: "paywall-window")
                NSApp.activate(ignoringOtherApps: true)
                #else
                showingPlans = true
                #endif
            }
            .buttonStyle(.borderedProminent)

            if subscriptionManager.suitePlansAvailable {
                Button("Miller Suite Plans") {
                    #if os(macOS)
                    AppDelegate.shared?.openWindow(id: PaywallView.suiteWindowID)
                    NSApp.activate(ignoringOtherApps: true)
                    #else
                    showingSuitePlans = true
                    #endif
                }
            }
        }
        #if os(iOS)
        .sheet(isPresented: $showingPlans) { PaywallView() }
        .sheet(isPresented: $showingSuitePlans) { PaywallView(showingSuite: true) }
        #endif
    }
}

/// The plans button of the main screen, with the plans screen it opens.
struct HeaderPlansButton: View {
    var compact = false
    @ObservedObject private var copies = FileCopyManager.shared
    @ObservedObject private var theaterDownloads = TheaterOfflineMedia.manager
    @ObservedObject private var photoDownloads = PhotosOfflineMedia.manager
    #if os(macOS)
    @ObservedObject private var uploads = UploadQueueMonitor.shared
    #endif

    private var transferring: Bool {
        var moving = copies.activeOperationsCount > 0 || theaterDownloads.isActive || photoDownloads.isActive
        #if os(macOS)
        moving = moving || !uploads.status.isEmpty
        #endif
        return moving
    }
    #if os(macOS)
    @Environment(\.openWindow) private var openWindow
    #else
    @State private var showingPlans = false
    #endif

    var body: some View {
        #if os(macOS)
        AppPlansButton(compact: compact, transferring: transferring) {
            openWindow(id: "paywall-window")
            // The menu bar window would sit on top of the plans.
            for window in NSApp.windows where window.className.contains("MenuBarExtraWindow") { window.close() }
            NSApp.activate(ignoringOtherApps: true)
        }
        #else
        AppPlansButton(compact: compact, transferring: transferring) { showingPlans = true }
            .sheet(isPresented: $showingPlans) { PaywallView() }
        #endif
    }
}

/// The screen in place of a paid feature.
struct PaidFeatureScreen: View {
    let feature: PlanFeature
    let onClose: () -> Void

    static func message(_ feature: PlanFeature) -> LocalizedStringKey {
        switch feature {
        case .location: return "Only your free storage is open without a plan."
        case .copying: return "Copying, uploading and moving between locations are part of a paid plan."
        case .automation: return "Scheduled syncs, backups, offline folders, saved tasks and Shortcuts are part of a paid plan."
        case .serving: return "Serving your storage over the network is part of a paid plan."
        case .webInterface: return "The web interface is part of a paid plan."
        case .watch: return "Syncing to Apple Watch is part of a paid plan."
        case .theater: return "Theater is part of a paid plan."
        case .music: return "Music is part of a paid plan."
        case .photos: return "Photos is part of a paid plan."
        case .tools: return "This tool is part of a paid plan. Opening and managing the files in your free storage stays free."
        }
    }

    var body: some View {
        ScrollView {
            VStack(spacing: 16) {
                Image(systemName: "lock.fill")
                    .font(.largeTitle)
                    .foregroundStyle(.secondary)
                Text("Paid Feature")
                    .font(.title2.weight(.semibold))
                Text(Self.message(feature))
                    .multilineTextAlignment(.center)
                Text("Paid plans are optional. Nothing you saved is deleted.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                SeePlansButtons()
                Button("Not Now") { onClose() }
                SuiteSupportNote.text
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }
            .padding(28)
            .frame(maxWidth: 440)
            .frame(maxWidth: .infinity)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(.background)
        .accessibilityIdentifier("PaidFeatureScreen")
    }
}

// MARK: - The free location

/// Confirms and makes a location the free one, saying when it cannot yet.
private struct ChooseLocationAlerts: ViewModifier {
    @Binding var candidate: String?
    var onChosen: () -> Void = {}
    @State private var notice: String?

    func body(content: Content) -> some View {
        content
            .alert(String(localized: "Use \(candidate ?? "") as your free storage?"),
                   isPresented: Binding(get: { candidate != nil }, set: { if !$0 { candidate = nil } })) {
                Button("Use This Storage") {
                    guard let candidate else { return }
                    switch FreeAccess.choose(candidate) {
                    case .success:
                        onChosen()
                    case .failure(.tooSoon(let retryAt)):
                        let when = retryAt.formatted(date: .abbreviated, time: .shortened)
                        // After the confirmation has gone.
                        DispatchQueue.main.async {
                            notice = String(localized: "You can change your free storage again after \(when).")
                        }
                    case .failure(.notAnAccount):
                        break
                    }
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("You can change your free storage once a day. Your other storage stays locked and unchanged.")
            }
            .alert(notice ?? "",
                   isPresented: Binding(get: { notice != nil }, set: { if !$0 { notice = nil } })) {
                Button("OK", role: .cancel) {}
            }
    }
}

/// Picks the one location that stays open. Also the way to switch, once a day.
struct FreeLocationPicker: View {
    let onClose: () -> Void
    @State private var accounts: [String] = []
    @State private var current: String?
    @State private var candidate: String?

    var body: some View {
        ScrollView {
            VStack(spacing: 14) {
                Text("Choose one storage to use for free.")
                    .font(.title3.weight(.semibold))
                    .multilineTextAlignment(.center)
                Text("Locked storage stays saved and unchanged.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)

                ForEach(accounts, id: \.self) { name in
                    Button {
                        if name == current { onClose() } else { candidate = name }
                    } label: {
                        HStack {
                            Image(systemName: name == current ? "checkmark.circle.fill" : "lock.fill")
                            Text(verbatim: name)
                            Spacer()
                            if name == current {
                                Text("Free")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.bordered)
                }

                SeePlansButtons()
                Button("Not Now") { onClose() }
            }
            .padding(24)
            .frame(maxWidth: 440)
            .frame(maxWidth: .infinity)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(.background)
        .onAppear(perform: reload)
        .modifier(ChooseLocationAlerts(candidate: $candidate, onChosen: onClose))
        .accessibilityIdentifier("FreeLocationPicker")
    }

    private func reload() {
        accounts = FreeAccess.accounts()
        current = FreeAccess.freeLocation()
    }
}

/// What opening a locked location shows.
struct LockedLocationScreen: View {
    let remote: String
    let onClose: () -> Void
    @State private var candidate: String?

    var body: some View {
        ScrollView {
            VStack(spacing: 16) {
                Image(systemName: "lock.fill")
                    .font(.largeTitle)
                    .foregroundStyle(.secondary)
                Text(verbatim: remote)
                    .font(.title2.weight(.semibold))
                Text("Only your free storage is open without a plan.")
                    .multilineTextAlignment(.center)
                Text("Locked storage stays saved and unchanged.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                if FreeAccess.accounts().contains(remote) {
                    Button("Use This Storage") { candidate = remote }
                }
                SeePlansButtons()
                Button("Back") { onClose() }
            }
            .padding(28)
            .frame(maxWidth: 440)
            .frame(maxWidth: .infinity)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(.background)
        .modifier(ChooseLocationAlerts(candidate: $candidate))
        .accessibilityIdentifier("LockedLocationScreen")
    }
}

/// The line in the Storage list that says what is free and leads to the rest.
struct FreePlanRow: View {
    @ObservedObject private var subscriptionManager = SubscriptionManager.shared
    @State private var choosing = false
    @State private var showingPlans = false
    @State private var generation = 0
    #if os(macOS)
    @Environment(\.openWindow) private var openWindow
    #endif

    var body: some View {
        if subscriptionManager.status == .notSubscribed {
            VStack(alignment: .leading, spacing: 6) {
                if generation >= 0, let name = FreeAccess.freeLocation() {
                    Text("Free storage: \(name)")
                        .font(.subheadline.weight(.semibold))
                } else {
                    Text("Choose one storage to use for free.")
                        .font(.subheadline.weight(.semibold))
                }
                HStack(spacing: 16) {
                    if generation >= 0, FreeAccess.accounts().count > 1 {
                        Button("Change") { choosing = true }
                    }
                    Button("See Paid Plans") {
                        #if os(macOS)
                        openWindow(id: "paywall-window")
                        NSApp.activate(ignoringOtherApps: true)
                        #else
                        showingPlans = true
                        #endif
                    }
                }
                .buttonStyle(.borderless)
                .font(.subheadline)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .onReceive(NotificationCenter.default.publisher(for: FreeAccess.didChange)) { _ in
                generation += 1
            }
            #if os(iOS)
            .sheet(isPresented: $showingPlans) { PaywallView() }
            .sheet(isPresented: $choosing) { FreeLocationPicker { choosing = false } }
            #else
            .popover(isPresented: $choosing) {
                FreeLocationPicker { choosing = false }
                    .frame(width: 360, height: 420)
            }
            #endif
        }
    }
}
