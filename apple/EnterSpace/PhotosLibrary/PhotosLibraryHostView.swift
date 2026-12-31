//
//  PhotosLibraryHostView.swift
//  Enter Space
//
//  Entry point for the Photos Library media center.
//
//  Two states only, and the split is deliberately non-blocking:
//    1. EMPTY — no sources, or sources but zero items AND not scanning →
//       an inviting welcome/onboarding hero with a "Add a Photos Folder" CTA
//       and (once ≥1 source exists) a small Sources list with per-source
//       state + an explicit Scan affordance.
//    2. BROWSE — the moment ANY item is indexed we show the full
//       timeline/map/albums UI and let it GROW LIVE as scanning continues.
//       A minimal floating progress pill pinned to the BOTTOM of the window
//       overlays the timeline while a scan runs. The user never waits.
//
//  macOS-first, also iOS. Excluded from the EnterSpaceTV target (membership
//  exception + the `#if !os(tvOS)` guard below).
//

#if !os(tvOS)

import SwiftUI

struct PhotosLibraryHostView: View {
    /// iOS full-screen presentation: dismisses the cover. The host renders
    /// its own Done button INSIDE the split view — wrapping this view in an
    /// outer NavigationStack just to host a toolbar renders the
    /// NavigationSplitView BLANK on iPhone (unsupported nesting; the
    /// "ellipsis menu + Done + blank sheet" report).
    var onDone: (() -> Void)? = nil

    /// @ObservedObject, NOT @StateObject: the coordinator is app-lifetime
    /// (`PhotosLibraryCoordinator.shared`) so scanning keeps working with no
    /// window open. @StateObject would have this view claim ownership of an
    /// instance it doesn't own.
    @ObservedObject private var coordinator = PhotosLibraryCoordinator.shared
    /// App-lifetime backfill orchestrator — observed only for the progress
    /// pill ("Preparing thumbnails — N of M"); the work itself outlives this
    /// window.
    @ObservedObject private var thumbnailBackfill = PhotosThumbnailBackfill.shared
    @State private var showingAddSource = false
    /// Mirrors manager (extra copies of linked folders).
    @State private var showingMirrors = false
    /// Bumped after "Clear Thumbnail Cache" so the grid rebuilds and re-requests every cell.
    @State private var thumbEpoch = 0
    @State private var showingClearThumbs = false
    @State private var clearThumbsFailed = false

    var body: some View {
        planContent.requiresPlan(.photos)
    }

    @ViewBuilder
    private var planContent: some View {
        MediaLibraryLockdownGate(kind: .photos, onClose: onDone) {
            unlockedBody
        }
    }

    @ViewBuilder
    private var unlockedBody: some View {
        content
            // Desktop window floor ONLY: on iPhone a 720pt minWidth forces
            // the layout wider than the screen (clipped at both edges).
            #if os(macOS)
            .frame(minWidth: 720, minHeight: 480)
            #endif
            .sheet(isPresented: $showingAddSource) {
                PhotosAddSourceSheet { remote, path in
                    coordinator.addSource(remote: remote, path: path)
                    coordinator.scanAll()
                }
            }
            .confirmationDialog(
                "Clear the thumbnail cache?",
                isPresented: $showingClearThumbs,
                titleVisibility: .visible
            ) {
                Button("Clear and Regenerate") {
                    guard let store = coordinator.store else { return }
                    Task {
                        if await PhotosThumbnailCache.clearAll(store: store) {
                            thumbEpoch += 1
                        } else {
                            clearThumbsFailed = true
                        }
                    }
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("Saved thumbnails are deleted and rebuilt from your originals. Your photos are not touched. Thumbnails reappear as they regenerate, which can take a while for a large library.")
            }
            .alert("Couldn't clear thumbnails", isPresented: $clearThumbsFailed) {
                Button("OK", role: .cancel) {}
            } message: {
                Text("The device looks locked. Unlock it and try again.")
            }
            .sheet(isPresented: $showingMirrors) {
                MediaMirrorsSheet(
                    domain: .photos,
                    sources: coordinator.sources.map {
                        MediaMirrorSourceRow(remote: $0.remote, path: $0.path, displayName: $0.displayName)
                    },
                    onUnlinkSource: { row in
                        if let source = coordinator.sources.first(where: {
                            MediaMirrorRoot(remote: $0.remote, path: $0.path) == row.root
                        }) {
                            coordinator.removeSource(source)
                        }
                    },
                    onChanged: { coordinator.scanAll() }
                )
            }
            .task {
                coordinator.windowDidOpen()
                await coordinator.load()
            }
            .onDisappear { coordinator.windowDidClose() }
    }

    /// Show the library whenever the user has ANY linked source (or indexed
    /// items) — the welcome/folder picker is for the true first-run only.
    /// A linked-but-not-yet-scanned library renders as the (live-growing)
    /// browse UI, never as an in-your-face onboarding prompt; adding more
    /// folders stays available from the Library Options menu (window
    /// toolbar on macOS, sidebar toolbar on iOS — a host-level toolbar
    /// never renders on iPhone).
    private var shouldBrowse: Bool {
        guard coordinator.store != nil else { return false }
        return coordinator.hasItems || !coordinator.sources.isEmpty
    }

    @ViewBuilder
    private var content: some View {
        if EnterSpaceScreenshotMode.isActive {
            // Screenshot automation: the 50k-item mock (real demo photography
            // via the host media dir) — no rclone, no index store.
            PhotosLibraryDemo.makeRootView()
        } else if shouldBrowse, let store = coordinator.store {
            browseView(store: store)
                .id(thumbEpoch)
        } else {
            // The welcome hero is NOT a split view, so a NavigationStack is
            // safe here and provides the toolbar context for Done (iOS
            // full-screen presentation).
            NavigationStack {
                PhotosWelcomeView(
                    coordinator: coordinator,
                    onAddSource: { showingAddSource = true }
                )
                // No bottom chrome on the welcome screen — centered is fine here.
                .overlay(alignment: .bottom) { floatingProgressPill(bottomPadding: 16) }
                .toolbar { doneToolbar }
            }
        }
    }

    /// Done button for the iOS full-screen presentation (nil onDone → no-op).
    @ToolbarContentBuilder
    private var doneToolbar: some ToolbarContent {
        if let onDone {
            ToolbarItem(placement: .cancellationAction) {
                Button("Done", action: onDone)
            }
        }
    }

    // MARK: - Browse the indexed library (live-growing)

    private func browseView(store: MediaIndexStore) -> some View {
        PhotosLibrary.makeRootView(
            store: store,
            onOpenItem: nil,
            liveReloadToken: coordinator.liveReloadToken,
            onDeleteItems: { items in
                coordinator.reconcileAfterDelete(items: items)
            },
            // Rendered by the root view bottom-leading INSIDE the detail
            // column (window-level bottomLeading landed under the sidebar).
            // The zoom controls own bottom-center and the offline pill owns
            // bottom-trailing, so the content column's leading corner is
            // collision-free.
            statusAccessory: AnyView(floatingProgressPill(bottomPadding: 0)),
            // Rendered inside the split view's sidebar toolbar — attached out
            // here it never renders on iPhone (the "no way to dismiss" bug).
            onDone: onDone,
            // Same iPhone split-view constraint as Done: the Library Options
            // menu lives inside the sidebar toolbar on iOS. macOS still uses
            // the window toolbar below.
            libraryOptions: AnyView(photosLibraryOptionsMenu)
        )
        // Album editing is attached HERE rather than plumbed through
        // makeRootView: that function is in the tvOS target, and this context
        // isn't (tvOS is a viewer and never writes sidecars). Recomputed each
        // pass so `isScanning` actually tracks the scan — see
        // PhotosAlbumEditContext on why it's a value, not an object.
        .environment(
            \.photosAlbumEditContext,
            PhotosAlbumEditContext(store: store, isScanning: coordinator.isScanning)
        )
        #if os(macOS)
        .toolbar { photosToolbar }
        #endif
    }

    /// One overflow "…" menu instead of separate Sources + Rescan buttons —
    /// keeps the window toolbar to the sidebar toggle plus a single control
    /// (the toolbar felt cluttered with several standalone buttons).
    #if os(macOS)
    @ToolbarContentBuilder
    private var photosToolbar: some ToolbarContent {
        ToolbarItem(placement: .primaryAction) {
            photosLibraryOptionsMenu
        }
    }
    #endif

    /// Add / rescan / remove scanned photo folders. Shared by the macOS
    /// window toolbar and the iOS sidebar toolbar (the host-level toolbar
    /// this used to live in never renders on iPhone).
    private var photosLibraryOptionsMenu: some View {
        Menu {
            Button {
                showingAddSource = true
            } label: {
                Label("Add Folder…", systemImage: "folder.badge.plus")
            }
            Button {
                showingMirrors = true
            } label: {
                Label("Mirrors…", systemImage: "square.on.square")
            }
            .disabled(coordinator.sources.isEmpty)
            Button {
                coordinator.rescanDeep()
            } label: {
                Label("Rescan Library", systemImage: "arrow.clockwise")
            }
            .disabled(coordinator.isBusy)
            Button {
                showingClearThumbs = true
            } label: {
                Label("Clear Thumbnail Cache…", systemImage: "photo.stack")
            }
            .disabled(coordinator.store == nil)
            if !coordinator.sources.isEmpty {
                Divider()
                Section("Sources") {
                    ForEach(coordinator.sources) { source in
                        Button(role: .destructive) {
                            coordinator.removeSource(source)
                        } label: {
                            Label("Remove \(source.displayName)", systemImage: "minus.circle")
                        }
                    }
                }
            }
        } label: {
            Label("Library Options", systemImage: "ellipsis.circle")
        }
        .menuIndicator(.hidden)
        .help("Add folders, rescan the library, and manage sources")
        .accessibilityLabel("Library Options")
        .accessibilityHint("Add folders, rescan the library, and manage sources")
    }

    // MARK: - Floating progress pill

    /// `bottomPadding` lifts the pill clear of any bottom chrome at the call
    /// site (the timeline's bottom-center zoom controls in browse; nothing on
    /// the welcome screen).
    @ViewBuilder
    private func floatingProgressPill(bottomPadding: CGFloat) -> some View {
        // Scan progress wins the pill; when idle, the proactive thumbnail
        // backfill borrows the same line ("Preparing thumbnails — N of M").
        // Silent once both are done.
        if let text = coordinator.scanProgressText
            ?? (coordinator.isScanning ? nil : thumbnailBackfill.progressText) {
            // A DETERMINATE BAR whenever we have a denominator.
            //
            // This used to be a bare spinner next to the text — it turned at
            // the same rate whether the scan was 2% or 98% done, which is the
            // definition of no insight. Both producers (the scan and the
            // thumbnail backfill) know their totals, so show the real thing and
            // fall back to the spinner ONLY for the listing walk, which is one
            // recursive call that genuinely can't report partials.
            let fraction = coordinator.isScanning
                ? coordinator.scanFraction
                : thumbnailBackfill.fraction
            VStack(alignment: .leading, spacing: 7) {
                HStack(spacing: 10) {
                    if fraction == nil {
                        ProgressView().controlSize(.small)
                    }
                    Text(text)
                        .font(.callout.weight(.medium))
                        .lineLimit(1)
                }
                if let fraction {
                    ProgressView(value: fraction)
                        .progressViewStyle(.linear)
                        // The capsule is the chrome; the bar must not bring its
                        // own background or border (see the Mac UI standards —
                        // never double a background).
                        .tint(.accentColor)
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .background(.regularMaterial, in: Capsule())
            .overlay(Capsule().strokeBorder(.quaternary))
            .shadow(color: .black.opacity(0.18), radius: 12, y: 4)
            .frame(maxWidth: 380)
            .padding(.bottom, bottomPadding)
            .transition(.move(edge: .bottom).combined(with: .opacity))
            // Animate on the FRACTION, not the row count — the count is static
            // during a repair pass, so the bar would jump instead of glide.
            .animation(.spring(duration: 0.35), value: fraction)
        } else if case .failed(let message) = coordinator.phase {
            HStack(spacing: 10) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
                Text(message)
                    .font(.callout)
                    .lineLimit(2)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .background(.regularMaterial, in: Capsule())
            .overlay(Capsule().strokeBorder(.quaternary))
            .shadow(color: .black.opacity(0.18), radius: 12, y: 4)
            .padding(.bottom, bottomPadding)
            .frame(maxWidth: 460)
        }
    }
}

// MARK: - Welcome / onboarding

/// Inviting hero explaining the Photos Library, a friendly CTA, and — once a
/// source exists — a small Sources list with explicit per-source state and a
/// clear Scan affordance (no confusing silent auto-scan).
private struct PhotosWelcomeView: View {
    @ObservedObject var coordinator: PhotosLibraryCoordinator
    var onAddSource: () -> Void

    var body: some View {
        ScrollView {
            VStack(spacing: 28) {
                hero

                if coordinator.sources.isEmpty {
                    Button(action: onAddSource) {
                        Label("Add a Photos Folder", systemImage: "folder.badge.plus")
                            .font(.headline)
                            .frame(maxWidth: 320)
                            .padding(.vertical, 4)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                } else {
                    sourcesCard
                }

                featureRow
            }
            .padding(40)
            .frame(maxWidth: 720)
            .frame(maxWidth: .infinity)
        }
    }

    // MARK: Hero

    private var hero: some View {
        VStack(spacing: 16) {
            ZStack {
                Circle()
                    .fill(.tint.opacity(0.15))
                    .frame(width: 108, height: 108)
                Image(systemName: "photo.stack.fill")
                    .font(.system(size: 52))
                    .foregroundStyle(.tint)
                    .symbolRenderingMode(.hierarchical)
            }
            Text("Your Photos Library")
                .font(.largeTitle.weight(.bold))
            Text("Browse your entire cloud photo library as a gorgeous timeline — years, months, and days, plus a map, albums, and search. Everything is indexed privately and encrypted on-device; your original files never leave your remote.")
                .font(.title3)
                .multilineTextAlignment(.center)
                .foregroundStyle(.secondary)
                .frame(maxWidth: 560)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.top, 12)
    }

    // MARK: Feature callouts

    private var featureRow: some View {
        HStack(alignment: .top, spacing: 18) {
            feature("calendar", "Timeline", "Pinch through years, months, and days.")
            feature("map.fill", "Places", "See where every photo was taken.")
            feature("lock.shield.fill", "Private", "Encrypted on-device index. Files stay put.")
        }
        .frame(maxWidth: 620)
    }

    private func feature(_ symbol: String, _ title: String, _ subtitle: String) -> some View {
        VStack(spacing: 8) {
            Image(systemName: symbol)
                .font(.title)
                .foregroundStyle(.tint)
                .frame(height: 34)
            Text(verbatim: NSLocalizedString(title, tableName: "Localizable", bundle: .main, value: title, comment: "")).font(.headline)
            Text(verbatim: NSLocalizedString(subtitle, tableName: "Localizable", bundle: .main, value: subtitle, comment: ""))
                .font(.caption)
                .multilineTextAlignment(.center)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity)
    }

    // MARK: Sources card (deliberate flow)

    private var sourcesCard: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("Photo Folders")
                    .font(.headline)
                Spacer()
                Button(action: onAddSource) {
                    Label("Add", systemImage: "plus")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
            .padding(.bottom, 6)

            ForEach(coordinator.sources) { source in
                HStack(spacing: 12) {
                    Image(systemName: "folder.fill")
                        .foregroundStyle(.tint)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(source.displayName)
                            .font(.subheadline.weight(.medium))
                            .lineLimit(1)
                        Text(sourceState)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button(role: .destructive) {
                        coordinator.removeSource(source)
                    } label: {
                        Image(systemName: "minus.circle")
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)
                }
                .padding(.vertical, 8)
                if source.id != coordinator.sources.last?.id {
                    Divider()
                }
            }

            Divider().padding(.vertical, 8)

            Button {
                coordinator.scanAll()
            } label: {
                Label(
                    coordinator.isScanning ? "Scanning…" : "Scan Now",
                    systemImage: coordinator.isScanning ? "arrow.triangle.2.circlepath" : "sparkles"
                )
                .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .disabled(coordinator.isBusy)

            Text("Scanning reads metadata only and runs in the background — your timeline appears as it goes.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .padding(.top, 6)
        }
        .padding(18)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16))
        .overlay(RoundedRectangle(cornerRadius: 16).strokeBorder(.quaternary))
        .frame(maxWidth: 460)
    }

    private var sourceState: String {
        if coordinator.isScanning { return "Scanning…" }
        if coordinator.hasScannedOnce { return "Scanned" }
        return "Ready to scan"
    }
}

// MARK: - Add source sheet

/// Pick a remote + path to link as a Photos source. Lists only
/// `displayRemotes` (hides `.`-prefixed / device-UUID serve remotes) and
/// reuses the app's `RemotePathSelector` for the path browse.
struct PhotosAddSourceSheet: View {
    var onAdd: (_ remote: String, _ path: String) -> Void

    @EnvironmentObject private var rcloneManager: RcloneManager
    @Environment(\.dismiss) private var dismiss

    /// The remote whose path picker is up. `.sheet(item:)` — NOT
    /// `.sheet(isPresented:)` + a separate `selectedRemote`: an
    /// isPresented-driven sheet captures its content closure when the flag
    /// flips, which happens in the SAME tick as the remote write, so the
    /// closure frequently ran with `selectedRemote` still nil and presented
    /// an EMPTY sheet (a blank rounded rect on macOS). `item:` carries the
    /// value with the presentation, so the two can't disagree.
    @State private var pathPickerTarget: PickerTarget?

    private struct PickerTarget: Identifiable {
        let id = UUID()
        let remote: String
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    ForEach(displayRemotes, id: \.self) { name in
                        Button {
                            pathPickerTarget = PickerTarget(remote: name)
                        } label: {
                            HStack(spacing: 12) {
                                Image(systemName: "externaldrive.connected.to.line.below.fill")
                                    .foregroundStyle(.tint)
                                    .font(.title3)
                                Text(displayName(name))
                                    .font(.body.weight(.medium))
                                Spacer()
                                Image(systemName: "chevron.right")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(.tertiary)
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                    if displayRemotes.isEmpty {
                        Label(
                            "No remotes configured. Add a remote in Enter Space first.",
                            systemImage: "exclamationmark.circle"
                        )
                        .foregroundStyle(.secondary)
                    }
                } header: {
                    Text("Choose a remote")
                } footer: {
                    Text("Pick the remote and folder that holds your photos and videos. It's scanned into a private, encrypted on-device index — your files stay on the remote.")
                }
            }
            .navigationTitle("Add Photos Folder")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
            }
            .sheet(item: $pathPickerTarget) { target in
                RemotePathSelector(
                    remote: target.remote,
                    initialPath: "",
                    isPresented: Binding(
                        get: { pathPickerTarget != nil },
                        set: { if !$0 { pathPickerTarget = nil } }
                    )
                ) { path in
                    onAdd(target.remote, path)
                    dismiss()
                }
            }
            .frame(minWidth: 440, minHeight: 380)
        }
    }

    /// Only user-facing remotes — hides bookmark aliases, hidden remotes,
    /// `.`-prefixed internals, and `.enter-space-serve-…` device UUIDs.
    private var displayRemotes: [String] {
        rcloneManager.displayRemotes.compactMap { $0.name }
    }

    private func displayName(_ name: String) -> String {
        rcloneManager.displayRemotes.first { $0.name == name }?.displayName ?? name
    }
}

#endif
