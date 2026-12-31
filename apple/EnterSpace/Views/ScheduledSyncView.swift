//
//  ScheduledSyncView.swift
//  Enter Space
//
//  Main view for managing scheduled sync operations
//

import SwiftUI
#if os(macOS)
import AppKit
#endif

private struct IntegrityTarget: Identifiable { let id: UUID }

struct ScheduledSyncView: View {
    @StateObject private var syncManager = ScheduledSyncManager.shared
    @State private var showingAddSheet = false
    @StateObject private var ackGate = DestructiveTaskGate()
    /// Drives the edit sheet via `.sheet(item:)`. Setting this non-nil
    /// presents the editor with the given sync; setting nil dismisses.
    /// We deliberately don't use a separate `showingEditSheet` Bool here —
    /// that produced a race where the sheet would present with stale content
    /// when the user switched templates rapidly from the + menu.
    @State private var selectedSync: ScheduledSync?

    /// iOS-only state for the iCloud Drive template file picker. We can't
    /// rely on ContentView's fileImporter when the Scheduled Syncs sheet is
    /// already presented — iOS won't show a fileImporter from a view that
    /// sits beneath an active sheet. Presenting from this view directly
    /// avoids the layering problem.
    #if os(iOS)
    @State private var showingICloudPickerLocal: Bool = false
    #endif
    /// Drives the per-execution detail sheet via `.sheet(item:)`.
    ///
    /// This used to be `selectedExecutionId: UUID?` plus a separate
    /// `showingDetailSheet: Bool`, and that pair is what produced the blank
    /// sheet: SwiftUI captures the view value when the presentation begins, so
    /// a presentation that starts in the same update as the id assignment can
    /// read `selectedExecutionId` as nil, take the `if let`'s empty branch, and
    /// present an EmptyView — which AppKit renders as a 100x80 rounded
    /// rectangle with no content, no buttons and nothing to dismiss, while
    /// still blocking every control in the window behind it. Binding the sheet
    /// to the value itself makes an empty body unrepresentable, the same fix
    /// the edit sheet below already carries.
    @State private var detailExecution: ExecutionDetailTarget?
    // Sync Status widget deep-link landed on a sync that has never run. We
    // surface a brief "no runs yet" sheet (NOT the edit form) so the tap still
    // lands meaningfully on the chosen sync.
    @State private var noRunsYetSyncName: String?
    @State private var showingTimePortal = false
    @State private var timePortalRemote: String = ""
    @State private var timePortalPath: String = ""
    @State private var timePortalSourceRemote: String? = nil
    @State private var timePortalSourcePath: String? = nil
    /// Sync identity for the catalog-backed timeline and point-in-time
    /// reconstruction. Nil keeps Time Portal on live listings.
    @State private var timePortalSyncID: UUID? = nil
    @State private var showingBackupSheet = false
    /// iOS presents Recovery Confidence as a sheet; macOS opens the real
    /// window scene instead (see the menu item below).
    @State private var showingRecoveryConfidence = false
    @State private var integrityTarget: IntegrityTarget?
    @State private var developerModeActive = SharedData.previewModeEnabled
    @State private var isRecentExecutionsExpanded = false
    // Home Backup template flow — when the user picks "Back up my home folder…", we
    // build a pre-populated ScheduledSync via HomeBackupTemplate.make and stuff it
    // into selectedSync so the existing edit-sheet handles the "add on save" path.
    @State private var showingHomeAccessAlert = false

    // Bridge state for the home-backup template flow: if the user hasn't
    // granted home folder access yet, we have to round-trip through the
    // explainer alert → NSOpenPanel → bookmark grant before we can build the
    // template. The wizard-supplied destination remote + path need to survive
    // that round trip, which is what these two state vars do.
    @State private var pendingHomeBackupDestinationRemote: String? = nil
    @State private var pendingHomeBackupDestinationPath: String? = nil
    @Environment(\.dismiss) private var dismiss
    #if os(macOS)
    /// Opens the Recovery Confidence window from the toolbar menu.
    @Environment(\.openWindow) private var openWindow
    #endif

    // Computed property for visible syncs
    private var visibleSyncs: [ScheduledSync] {
        if developerModeActive {
            return syncManager.scheduledSyncs
        } else {
            // When developer mode is disabled, hide syncs that are in the hidden list
            let hiddenSyncIDs = SharedData.hiddenScheduledSyncIDs
            return syncManager.scheduledSyncs.filter { !hiddenSyncIDs.contains($0.id.uuidString) }
        }
    }

    // Computed property for visible recent executions
    private var visibleRecentExecutions: [SyncExecution] {
        if developerModeActive {
            return syncManager.recentExecutions
        } else {
            let hiddenSyncIDs = SharedData.hiddenScheduledSyncIDs
            return syncManager.recentExecutions.filter { !hiddenSyncIDs.contains($0.syncId.uuidString) }
        }
    }

    var body: some View {
        planContent.requiresPlan(.automation)
    }

    @ViewBuilder
    private var planContent: some View {
        NavigationStack {
            List {
                // Show empty state or syncs list
                if visibleSyncs.isEmpty && !syncManager.scheduledSyncs.isEmpty && developerModeActive {
                    // Developer mode shows all syncs including hidden ones
                    // This case shouldn't happen, but handle it gracefully
                } else if visibleSyncs.isEmpty {
                    // Empty state
                    Section {
                        VStack(spacing: 16) {
                            Image(systemName: "clock.arrow.circlepath")
                                .font(.system(size: 48))
                                .foregroundColor(.secondary)

                            Text("No Scheduled Syncs")
                                .font(.title3)
                                .foregroundColor(.secondary)

                            Text("Create a scheduled sync to automatically sync files at regular intervals or trigger them via the Shortcuts app.")
                                .font(.caption)
                                .foregroundColor(.secondary)
                                .multilineTextAlignment(.center)
                                .padding(.horizontal)

                            Button(action: {
                                showingAddSheet = true
                            }) {
                                Label("Create Scheduled Sync", systemImage: "plus.circle")
                                    .padding(.horizontal, 16)
                                    .padding(.vertical, 10)
                                    .contentShape(Capsule())
                            }
                            .buttonStyle(.plain)
                            .glassEffect(.regular, in: .capsule)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 40)
                    }
                    .listRowBackground(Color.clear)
                } else {
                    // Syncs list
                    ForEach(visibleSyncs) { sync in
                        let isRunning = syncManager.activeExecutions.contains(where: { $0.syncId == sync.id })
                        let isHiddenSync = SharedData.hiddenScheduledSyncIDs.contains(sync.id.uuidString)

                        ScheduledSyncRow(
                            sync: sync,
                            onTap: {
                                if isRunning {
                                    // Open detail view for running sync
                                    if let execution = syncManager.activeExecutions.first(where: { $0.syncId == sync.id }) {
                                        detailExecution = ExecutionDetailTarget(id: execution.id)
                                    }
                                } else {
                                    // Open edit view for non-running sync.
                                    // `.sheet(item:)` presents on selectedSync != nil.
                                    selectedSync = sync
                                }
                            }
                        )
                            .contextMenu {
                                // Show Run Now or Cancel depending on sync state
                                if syncManager.activeExecutions.contains(where: { $0.syncId == sync.id }) {
                                    Button {
                                        Task {
                                            do {
                                                try await syncManager.cancelSync(sync)
                                            } catch {
                                                print("❌ Failed to cancel sync: \(error)")
                                            }
                                        }
                                    } label: {
                                        Label("Cancel", systemImage: "stop.circle.fill")
                                    }
                                } else {
                                    Button {
                                        ackGate.run(destructive: sync.syncType.isDestructive) {
                                            Task.detached {
                                                await syncManager.executeSyncManually(sync)
                                            }
                                        }
                                    } label: {
                                        Label("Run Now", systemImage: "play.fill")
                                    }

                                    // BiSync-specific options (only when not running)
                                    if sync.syncType == .bisync {
                                        Divider()

                                        Button {
                                            syncManager.runBiSyncWithForce(sync)
                                        } label: {
                                            Label("Force BiSync", systemImage: "bolt.trianglebadge.exclamationmark.fill")
                                        }

                                        Button {
                                            syncManager.runBiSyncWithResync(sync)
                                        } label: {
                                            Label("Resync", systemImage: "arrow.triangle.2.circlepath")
                                        }
                                    }

                                    // Photos Backup-specific options (only when not running)
                                    if sync.syncType == .photosBackup {
                                        Divider()

                                        Button {
                                            syncManager.runPhotosBackupWithForce(sync)
                                        } label: {
                                            Label("Force Backup", systemImage: "arrow.clockwise.circle.fill")
                                        }
                                    }
                                }

                                if SyncIntegrityService.supports(sync) {
                                    Divider()
                                    Button {
                                        integrityTarget = IntegrityTarget(id: sync.id)
                                    } label: {
                                        Label("Integrity & Schedule…", systemImage: "checkmark.shield")
                                    }
                                }

                                // Time Portal options (when incremental backups are enabled)
                                if sync.syncType == .bisync {
                                    // BiSync: show options for path1 and/or path2 if backups are enabled
                                    if sync.bisyncBackupDir1Enabled || sync.bisyncBackupDir2Enabled {
                                        Divider()

                                        if sync.bisyncBackupDir1Enabled, let backupPath = sync.bisyncBackupDir1Path {
                                            Button {
                                                timePortalRemote = sync.sourceRemote ?? ""
                                                timePortalPath = backupPath
                                                // For BiSync Path 1, the source is Path 1 itself
                                                timePortalSourceRemote = sync.sourceRemote
                                                timePortalSourcePath = sync.sourcePath
                                                timePortalSyncID = sync.id
                                                showingTimePortal = true
                                            } label: {
                                                Label("Time Portal (Path 1)", systemImage: "clock.arrow.circlepath")
                                            }
                                        }

                                        if sync.bisyncBackupDir2Enabled, let backupPath = sync.bisyncBackupDir2Path {
                                            Button {
                                                timePortalRemote = sync.destinationRemote ?? ""
                                                timePortalPath = backupPath
                                                // For BiSync Path 2, the source is Path 2 itself
                                                timePortalSourceRemote = sync.destinationRemote
                                                timePortalSourcePath = sync.destinationPath
                                                timePortalSyncID = sync.id
                                                showingTimePortal = true
                                            } label: {
                                                Label("Time Portal (Path 2)", systemImage: "clock.arrow.circlepath")
                                            }
                                        }
                                    }
                                } else if sync.syncType != .photosBackup {
                                    // Regular sync: show Time Portal whenever a backup dir is
                                    // configured. The old gate also required a non-empty
                                    // `destinationRemote`, so a backup to an external drive
                                    // had no Time Portal ENTRY POINT at all — the menu item
                                    // simply wasn't drawn, which is why it looked like the
                                    // feature didn't exist rather than like it was broken.
                                    if sync.backupDirEnabled,
                                       let backupPath = sync.getBackupDirBasePath() {
                                        Divider()

                                        Button {
                                            timePortalRemote = sync.destinationRemote ?? ""
                                            timePortalPath = backupPath
                                            // For regular sync, source is where files come FROM
                                            timePortalSourceRemote = sync.sourceRemote
                                            timePortalSourcePath = sync.sourcePath
                                            timePortalSyncID = sync.id
                                            showingTimePortal = true
                                        } label: {
                                            Label("Time Portal", systemImage: "clock.arrow.circlepath")
                                        }
                                    }
                                }

                                Button {
                                    withAnimation {
                                        syncManager.toggleSync(sync)
                                    }
                                } label: {
                                    Label(sync.isEnabled ? "Disable" : "Enable",
                                          systemImage: sync.isEnabled ? "pause.fill" : "play.fill")
                                }

                                Divider()

                                Button {
                                    // Create a duplicate with new ID and open edit sheet
                                    let duplicate = ScheduledSync(
                                        id: UUID(),
                                        name: "\(sync.name) Copy",
                                        sourcePath: sync.sourcePath,
                                        sourceRemote: sync.sourceRemote,
                                        destinationPath: sync.destinationPath,
                                        destinationRemote: sync.destinationRemote,
                                        syncType: sync.syncType,
                                        triggers: sync.triggers,
                                        isEnabled: sync.isEnabled,
                                        notifyOnSuccess: sync.notifyOnSuccess,
                                        notifyOnFailure: sync.notifyOnFailure,
                                        lastRunDate: nil,
                                        lastRunStatus: nil,
                                        createdDate: Date(),
                                        sourceBookmarkData: sync.sourceBookmarkData,
                                        destinationBookmarkData: sync.destinationBookmarkData,
                                        filters: sync.filters,
                                        defaultFilterAction: sync.defaultFilterAction,
                                        maxAge: sync.maxAge,
                                        minAge: sync.minAge,
                                        maxSize: sync.maxSize,
                                        minSize: sync.minSize,
                                        backupDirEnabled: sync.backupDirEnabled,
                                        backupDirPath: sync.backupDirPath,
                                        backupDirUseDateSuffix: sync.backupDirUseDateSuffix,
                                        backupDirSizeLimit: sync.backupDirSizeLimit,
                                        backupDirDateFormat: sync.backupDirDateFormat,
                                        photosIncludePhotos: sync.photosIncludePhotos,
                                        photosIncludeVideos: sync.photosIncludeVideos,
                                        photosBackupOriginals: sync.photosBackupOriginals,
                                        photosBackupEdited: sync.photosBackupEdited,
                                        photosExportMetadata: sync.photosExportMetadata,
                                        oneFileSystem: sync.oneFileSystem,
                                        linksMode: sync.linksMode,
                                        honorExcludeFromBackupAttr: sync.honorExcludeFromBackupAttr,
                                        followExternalSymlinks: sync.followExternalSymlinks,
                                        externalSymlinkTargetsRoot: sync.externalSymlinkTargetsRoot,
                                        evictMaterializedICloudFiles: sync.evictMaterializedICloudFiles,
                                        sourceIsFile: sync.sourceIsFile,
                                        singleFileDestinationName: sync.singleFileDestinationName
                                    )
                                    selectedSync = duplicate
                                } label: {
                                    Label("Duplicate", systemImage: "doc.on.doc")
                                }

                                #if os(macOS)
                                if sync.syncType != .photosBackup {
                                    Button {
                                        let command = sync.generateRcloneCommand(
                                            transfers: SyncConcurrencyPolicy.transfers(
                                                sourceRemote: sync.sourceRemote,
                                                destinationRemote: sync.destinationRemote
                                            ),
                                            checkers: SyncConcurrencyPolicy.checkers(
                                                sourceRemote: sync.sourceRemote,
                                                destinationRemote: sync.destinationRemote
                                            ),
                                            // The built-in exclusions are part of
                                            // the run, so they are part of the
                                            // command. A pasted command without
                                            // them would transfer paths the
                                            // scheduled job skips.
                                            defaultExcludePatterns: sync.applyDefaultExcludes
                                                ? DefaultSyncExcludes.syncFilters
                                                : []
                                        )
                                        let pasteboard = NSPasteboard.general
                                        pasteboard.clearContents()
                                        pasteboard.setString(command, forType: .string)
                                    } label: {
                                        Label("Copy Command", systemImage: "terminal")
                                    }
                                }
                                #endif

                                Divider()

                                Button(role: .destructive) {
                                    // Prevent deleting while sync is running
                                    if isRunning {
                                        print("⚠️ Cannot delete sync while it's running")
                                        return
                                    }
                                    withAnimation {
                                        syncManager.deleteScheduledSync(sync)
                                    }
                                } label: {
                                    Label("Delete", systemImage: "trash")
                                }
                                .disabled(isRunning)

                                // Developer mode: Hide/Show sync
                                if developerModeActive {
                                    Divider()
                                    Button {
                                        SharedData.toggleScheduledSyncHidden(sync.id.uuidString)
                                        syncManager.objectWillChange.send()
                                    } label: {
                                        Label(isHiddenSync ? "Show Sync" : "Hide Sync",
                                              systemImage: isHiddenSync ? "eye" : "eye.slash")
                                    }
                                }
                            }
                            .opacity(isHiddenSync && developerModeActive ? 0.5 : 1.0)
                    }

                    // Footer section with Shortcuts info
                    Section {
                        VStack(alignment: .leading, spacing: 12) {
                            Text("For advanced triggering options, use the Shortcuts app:")
                                .font(.caption)
                                .foregroundColor(.secondary)

                            Button(action: {
                                #if os(iOS)
                                if let url = URL(string: "shortcuts://create-shortcut") {
                                    UIApplication.shared.open(url)
                                }
                                #elseif os(macOS)
                                if let url = URL(string: "shortcuts://create-shortcut") {
                                    NSWorkspace.shared.open(url)
                                }
                                #endif
                            }) {
                                Label("Create Shortcut", systemImage: "link.badge.plus")
                                    .padding(.horizontal, 16)
                                    .padding(.vertical, 10)
                                    .contentShape(Capsule())
                            }
                            .buttonStyle(.plain)
                            .glassEffect(.regular, in: .capsule)

                            Text("With Shortcuts, you can trigger syncs based on location, time of day, NFC tags, Focus modes, and much more.")
                                .font(.caption2)
                                .foregroundColor(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        .padding(.vertical, 8)
                        .padding(.horizontal, 16)
                    }
                    .listRowBackground(Color.clear)
                    .listRowInsets(EdgeInsets(top: 0, leading: 0, bottom: 0, trailing: 0))
                }

                // Recent syncs section - collapsible, collapsed by default
                if !visibleRecentExecutions.isEmpty {
                    Section {
                        DisclosureGroup(isExpanded: $isRecentExecutionsExpanded) {
                            ForEach(visibleRecentExecutions.prefix(50)) { execution in
                                RecentExecutionRow(
                                    execution: execution,
                                    onTap: {
                                        detailExecution = ExecutionDetailTarget(id: execution.id)
                                    }
                                )
                                .listRowInsets(EdgeInsets(top: 4, leading: 0, bottom: 4, trailing: 16))
                            }
                        } label: {
                            HStack {
                                Text("Recent Syncs")
                                    .font(.subheadline)
                                    .foregroundColor(.secondary)
                                Spacer()
                                Text("\(visibleRecentExecutions.count)")
                                    .font(.caption)
                                    .foregroundColor(.secondary)
                            }
                        }
                    }
                    .listRowInsets(EdgeInsets(top: 0, leading: 16, bottom: 0, trailing: 16))
                }
            }
            .navigationTitle("Scheduled Syncs")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                #if os(iOS)
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") {
                        dismiss()
                    }
                }
                #endif

                ToolbarItem(placement: .primaryAction) {
                    // + button is a Menu with the four template starters plus
                    // a Custom option. Templates lower the friction for the
                    // most common backup setups; Custom keeps the full editor
                    // available for everything else. Each starter builds the
                    // template locally and stashes it in pendingTemplateSync —
                    // routing through ContentView notifications would be
                    // unreliable here because this window can be open while
                    // ContentView (in the menu bar popover) is dismissed.
                    Menu {
                        Button {
                            startPhotosTemplateLocal()
                        } label: {
                            Label("Photos Library Backup", systemImage: "photo.stack.fill")
                        }
                        Button {
                            startICloudTemplateLocal()
                        } label: {
                            Label("iCloud Drive Backup", systemImage: "icloud.fill")
                        }
                        #if os(macOS)
                        Button {
                            startHomeBackupTemplate()
                        } label: {
                            Label("Home Folder Backup", systemImage: "house.fill")
                        }
                        #endif
                        Divider()
                        Button {
                            showingAddSheet = true
                        } label: {
                            Label("Custom Sync…", systemImage: "slider.horizontal.3")
                        }
                    } label: {
                        Image(systemName: "plus")
                    }
                }

                ToolbarItem(placement: .primaryAction) {
                    Menu {
                        // "Set up Backups…" and "Back up my home folder…" both used
                        // to live here — they were moved out because the banner on
                        // the Home tab is the canonical entry point for those flows.
                        // Users who dismissed the banner can re-trigger the wizard
                        // from Advanced Settings → Set up Backups.
                        Button {
                            showingBackupSheet = true
                        } label: {
                            Label("Backup / Restore", systemImage: "arrow.up.arrow.down.square")
                        }
                        #if os(macOS)
                        Divider()
                        // Recovery Confidence lives HERE now, not only behind a
                        // banner. The banner is for when something needs the
                        // user's attention; "have my backups been proven
                        // restorable?" is a question they are allowed to ask on
                        // a day when nothing is wrong, and a screen reachable
                        // only from a warning is a screen that does not exist
                        // once the warning is dismissed.
                        Button {
                            openWindow(id: RecoveryConfidenceWindow.id)
                            // This window can be open while the app is not
                            // frontmost (it is a menu-bar app), so the new
                            // window would otherwise land behind whatever the
                            // user is looking at.
                            NSApp.activate(ignoringOtherApps: true)
                        } label: {
                            Label("Recovery Confidence…", systemImage: "checkmark.shield")
                        }
                        #else
                        Divider()
                        // Same reasoning as macOS above, and it matters MORE
                        // here: the Home-tab badge can now be dismissed, and
                        // on iOS this menu was the only other way in — so
                        // dismissing it left no route to Recovery Confidence
                        // at all.
                        Button {
                            showingRecoveryConfidence = true
                        } label: {
                            Label("Recovery Confidence…", systemImage: "checkmark.shield")
                        }
                        #endif
                    } label: {
                        Image(systemName: "ellipsis.circle")
                    }
                }
            }
        }
        .destructiveTaskGate(ackGate)
        .sheet(isPresented: $showingBackupSheet) {
            SyncConfigBackupView()
        }
        .sheet(item: $integrityTarget) { target in
            SyncIntegrityView(syncID: target.id)
        }
        #if !os(macOS)
        // NavigationStack + an explicit Done: presented from a toolbar menu
        // there is no other affordance to get back out, and the view supplies
        // no chrome of its own (on macOS it is a window with a title bar).
        .sheet(isPresented: $showingRecoveryConfidence) {
            NavigationStack {
                RecoveryConfidenceView()
                    .toolbar {
                        ToolbarItem(placement: .confirmationAction) {
                            Button("Done") { showingRecoveryConfidence = false }
                        }
                    }
            }
        }
        #endif
        .sheet(isPresented: $showingAddSheet) {
            AddScheduledSyncView(editingSync: nil)
        }
        // The edit sheet uses `.sheet(item:)` rather than `.sheet(isPresented:)`
        // because SwiftUI captures the item at presentation time. With the old
        // isPresented + selectedSync pattern, rapidly switching between two
        // templates from the + menu would race: the sheet would attach with
        // stale selectedSync content, and the user had to click twice to see
        // the right template. .sheet(item:) eliminates the race by binding
        // presentation to the value itself — selectedSync = newTemplate is
        // enough to both present AND populate the sheet.
        .sheet(item: $selectedSync) { sync in
            AddScheduledSyncView(editingSync: sync)
        }
        // iOS-only fileImporter for the iCloud Drive template flow. Lives on
        // this view (not ContentView) so it can be presented while Scheduled
        // Syncs itself is the active sheet — iOS rejects fileImporters from
        // views that sit beneath an active sheet.
        #if os(iOS)
        .fileImporter(
            isPresented: $showingICloudPickerLocal,
            allowedContentTypes: [.folder],
            allowsMultipleSelection: false
        ) { result in
            handleICloudPickerResultLocal(result)
        }
        #endif
        // `.sheet(item:)`, not `.sheet(isPresented:)` + a separate id: the sheet
        // body is handed the execution it was presented for, so there is no
        // branch in which it renders nothing. See `detailExecution` above.
        .sheet(item: $detailExecution) { target in
            SyncExecutionDetailView(executionId: target.id)
                .escapeDismissable()
#if os(iOS)
                .presentationDetents([.large])
#endif
        }
        // Sync Status widget deep-link for a sync that has no run history yet.
        // Presents a small informational sheet instead of the edit form.
        .sheet(item: Binding(
            get: { noRunsYetSyncName.map { NoRunsYetTarget(name: $0) } },
            set: { noRunsYetSyncName = $0?.name }
        )) { target in
            NoRunsYetSheet(syncName: target.name)
                .escapeDismissable()
#if os(iOS)
                .presentationDetents([.medium])
#endif
        }
        .sheet(isPresented: $showingTimePortal) {
            TimePortalView(
                remoteName: timePortalRemote,
                currentPath: timePortalPath,
                isBackupDirectoryPath: true,
                sourceRemote: timePortalSourceRemote,
                sourcePath: timePortalSourcePath,
                syncID: timePortalSyncID
            )
            .escapeDismissable()
            #if os(iOS)
                .presentationDetents([.large])
            #endif
        }
        .onReceive(NotificationCenter.default.publisher(for: .openSyncDetails)) { notification in
            // Handle deep link to open specific sync details
            if let executionIdString = notification.userInfo?["executionId"] as? String,
               let executionId = UUID(uuidString: executionIdString) {
                print("🔗 Opening sync details for execution: \(executionId)")
                detailExecution = ExecutionDetailTarget(id: executionId)
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .openScheduledSyncDetail)) { notification in
            // Sync Status widget tap → land on THIS sync's detail. Prefer the
            // running execution; otherwise its most-recent run results; if the
            // sync has never run, fall back to its edit sheet so the user still
            // lands on the right scheduled sync.
            guard let syncIdString = notification.userInfo?["scheduledSyncId"] as? String,
                  let syncId = UUID(uuidString: syncIdString) else { return }
            print("🔁 Opening scheduled-sync detail for sync: \(syncId)")
            openDetailForScheduledSync(syncId)
        }
        .onReceive(NotificationCenter.default.publisher(for: .developerModeChanged)) { _ in
            // Update local developer mode state when setting changes
            developerModeActive = SharedData.previewModeEnabled
        }
        // Pending template hand-off: when the banner CTA / wizard / etc. builds a
        // ScheduledSync via one of the template factories and stashes it on the
        // manager, take ownership here and surface the edit sheet pre-filled.
        // We clear the manager-level property immediately so a stale value can't
        // re-trigger the sheet on next reopen.
        .onAppear {
            consumePendingTemplateSyncIfAny()
        }
        .onReceive(syncManager.$pendingTemplateSync) { template in
            // Re-fire when the manager publishes a new template AFTER the view
            // is already open — covers the "user already had Scheduled Syncs open
            // and tapped a banner CTA" case.
            //
            // `@Published` delivers in `willSet`, so inside this closure the
            // property still holds the PREVIOUS value (nil). Reading it back —
            // which is all `consumePendingTemplateSyncIfAny` does — found
            // nothing, and a template published while the list was open was
            // never shown. Use the value we were handed, and clear the stash
            // once the assignment that published it has finished (clearing
            // inside `willSet` would be overwritten by that same assignment).
            guard let template else { return }
            selectedSync = template
            DispatchQueue.main.async {
                if syncManager.pendingTemplateSync?.id == template.id {
                    syncManager.pendingTemplateSync = nil
                }
            }
        }
        // Banner CTA → home-backup template flow. The banner only opens this
        // window first, then posts; the short window between window open and
        // observer registration is bridged by ContentView's 300ms delay before
        // posting (same pattern as openSyncDetails).
        //
        // When fired from the wizard's home step the notification carries
        // `destinationRemote` + `destinationPath` in userInfo so the template
        // arrives pre-filled with the destination the user already picked at
        // step 2 — matches how the iCloud / Photos templates work.
        .onReceive(NotificationCenter.default.publisher(for: .requestHomeBackupTemplate)) { note in
            #if os(macOS)
            let destRemote = note.userInfo?["destinationRemote"] as? String
            let destPath = note.userInfo?["destinationPath"] as? String
            startHomeBackupTemplate(destinationRemote: destRemote, destinationPath: destPath)
            #endif
        }
        #if os(macOS)
        .alert("Grant Home Folder Access", isPresented: $showingHomeAccessAlert) {
            Button("Grant Access") {
                promptForHomeFolderAccessThenStart()
            }
            Button("Cancel", role: .cancel) { }
        } message: {
            Text("Enter Space needs read access to your home folder to back it up. macOS will show a folder picker — confirm that your home folder is selected.")
        }
        #endif
    }

    /// If the manager has stashed a template, take it, open the edit sheet
    /// pre-filled, and clear the stash. The "clear" is critical — without it,
    /// closing the sheet would leave a stale value that re-opens on the next
    /// view appearance (or on every re-render of an open view, since the
    /// publisher would still report the same value).
    private func consumePendingTemplateSyncIfAny() {
        guard let template = syncManager.pendingTemplateSync else { return }
        // Hand it off to the existing duplicate / new-sync edit path.
        // AddScheduledSyncView's save handler detects that this ID isn't yet
        // in scheduledSyncs and adds it as a new entry. With .sheet(item:)
        // setting selectedSync = template is enough to present.
        selectedSync = template
        // Clear pendingTemplateSync after assignment so a stale Published
        // value can't re-trigger us on next render.
        syncManager.pendingTemplateSync = nil
    }

    /// Deep-link entry point for the Sync Status widget: land on a specific
    /// scheduled sync's detail. `ScheduledSyncDetailRoute.resolve` picks the
    /// surface (see it for the ordering); this only turns that answer into
    /// presentation state.
    ///
    /// Nothing here sets presentation state for an id it could not resolve to a
    /// real scheduled sync — that guarantee is the whole point of routing
    /// through a value rather than flipping a Bool.
    ///
    /// - Parameter attempt: retry counter for the `.notLoaded` case only.
    private func openDetailForScheduledSync(_ syncId: UUID, attempt: Int = 0) {
        let route = ScheduledSyncDetailRoute.resolve(
            syncID: syncId,
            scheduledSyncs: syncManager.scheduledSyncs,
            activeExecutions: syncManager.activeExecutions,
            recentExecutions: syncManager.recentExecutions
        )
        switch route {
        case .execution(let executionId):
            detailExecution = ExecutionDetailTarget(id: executionId)
        case .noRuns(let name):
            noRunsYetSyncName = name
        case .notLoaded:
            // A deep link that cold-starts the app beats the manager's first
            // read of its store. Ask again a few times before giving up, so the
            // tap isn't silently dropped on a launch that happened to be slow.
            guard attempt < Self.detailRouteRetryLimit else {
                print("⚠️ openScheduledSyncDetail: sync list still empty for id \(syncId) — giving up")
                return
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + Self.detailRouteRetryDelay) {
                openDetailForScheduledSync(syncId, attempt: attempt + 1)
            }
        case .unknown:
            print("⚠️ openScheduledSyncDetail: no sync found for id \(syncId)")
        }
    }

    /// How many times `openDetailForScheduledSync` re-asks while the sync list
    /// is still loading, and how long it waits between tries. Roughly three
    /// seconds in total — long enough for a cold start, short enough that a
    /// genuinely missing sync doesn't leave anything hanging.
    private static let detailRouteRetryLimit = 10
    private static let detailRouteRetryDelay: TimeInterval = 0.3

    // MARK: - Photos + iCloud template flows (local — invoked from + menu)

    /// Helper that drives the `.sheet(item:)` cleanly even when a previous
    /// template is already in `selectedSync`. SwiftUI's sheet(item:) handles
    /// nil→value and value→nil cleanly, but value→DIFFERENT-value transitions
    /// can interleave badly with NSOpenPanel and other modal presentations
    /// (the in-flight presentation captures the OLD value and presents that
    /// even after the binding has been updated to the new template — which
    /// is exactly the "I clicked iCloud and got the Photos template" bug).
    /// Forcing a nil pulse first guarantees a clean nil→non-nil transition.
    private func presentTemplate(_ template: ScheduledSync) {
        selectedSync = nil
        DispatchQueue.main.async {
            selectedSync = template
        }
    }

    /// Build a PhotosBackupTemplate and present it directly. We DON'T route
    /// through pendingTemplateSync here — that path is for the wizard, which
    /// lives in another window and needs to signal across views. From the
    /// + menu we're already in the right window; assigning `selectedSync`
    /// directly is what .sheet(item:) expects and avoids a publisher hop that
    /// occasionally misfires on the first invocation.
    private func startPhotosTemplateLocal() {
        let template = PhotosBackupTemplate.make(
            destinationRemote: nil,
            destinationPath: "",
            destinationBookmarkData: nil,
            name: nil
        )
        presentTemplate(template)
    }

    /// iCloud Drive template flow — prompts the user to choose their iCloud
    /// Drive folder via NSOpenPanel (macOS) / .fileImporter (iOS), captures a
    /// security-scoped bookmark so the sync can re-access at run time, builds
    /// the template, and hands it off via pendingTemplateSync.
    private func startICloudTemplateLocal() {
        #if os(macOS)
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        // Mobile Documents, not com~apple~CloudDocs — see the matching comment in
        // ContentView.startICloudDriveBackupTemplate(). A CloudDocs-scoped
        // bookmark cannot reach the sibling app containers, which is what used
        // to require a second "(App Data)" job per destination.
        panel.message = "Choose your Mobile Documents folder. It holds both iCloud Drive and the "
            + "documents your apps keep in iCloud — picking it covers everything in one backup."
        panel.prompt = "Back up iCloud"
        if let conventional = ICloudDriveBackupTemplate.conventionalMobileDocumentsPath {
            panel.directoryURL = conventional
        }
        panel.begin { response in
            guard response == .OK, let url = panel.url else { return }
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
                print("⚠️ iCloud Drive template (Scheduled Syncs menu): bookmark create failed — \(error.localizedDescription)")
            }
            let template = ICloudDriveBackupTemplate.make(
                sourceICloudURL: url,
                sourceBookmarkData: bookmarkData,
                destinationRemote: nil,
                destinationPath: "",
                destinationBookmarkData: nil,
                name: nil
            )
            // Drive the sheet through presentTemplate so we go nil→template
            // cleanly. NSOpenPanel competing with a sheet during this window
            // is the worst case for SwiftUI's sheet diffing, and a stale
            // photosTemplate from a prior click can otherwise leak through.
            DispatchQueue.main.async {
                presentTemplate(template)
            }
        }
        #else
        // iOS: fire the file importer attached to THIS view, not
        // ContentView's. iOS won't present a fileImporter from a view that's
        // beneath an active sheet, and Scheduled Syncs IS a sheet here.
        showingICloudPickerLocal = true
        #endif
    }

    #if os(iOS)
    /// iOS-only handler for the iCloud Drive template fileImporter. Mirrors
    /// the macOS NSOpenPanel completion: capture security-scoped bookmark,
    /// build the template, present the edit sheet via presentTemplate.
    private func handleICloudPickerResultLocal(_ result: Result<[URL], Error>) {
        switch result {
        case .success(let urls):
            guard let url = urls.first else { return }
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
                print("⚠️ iCloud Drive template (Scheduled Syncs menu, iOS): bookmark create failed — \(error.localizedDescription)")
            }
            let template = ICloudDriveBackupTemplate.make(
                sourceICloudURL: url,
                sourceBookmarkData: bookmarkData,
                destinationRemote: nil,
                destinationPath: "",
                destinationBookmarkData: nil,
                name: nil
            )
            presentTemplate(template)
        case .failure(let error):
            print("iCloud Drive template selection cancelled or failed: \(error)")
        }
    }
    #endif

    // MARK: - Home Backup template flow

#if os(macOS)
    /// Entry point for the "Back up my home folder…" menu item.
    /// Routes through the home-folder bookmark dance, then opens the edit sheet
    /// with a pre-populated `ScheduledSync` so the user only has to pick the
    /// destination remote/path.
    /// Kick off the home-backup template flow. When called from the wizard,
    /// the caller passes the destination remote + path the user already chose
    /// in the wizard so the template lands in the editor with everything
    /// pre-filled. From the banner CTA (no wizard context), both are nil and
    /// the user picks them in the editor.
    private func startHomeBackupTemplate(
        destinationRemote: String? = nil,
        destinationPath: String? = nil
    ) {
        let bm = BookmarkManager.shared
        if bm.hasHomeFolderAccess, let homeURL = bm.resolvedHomeFolderURL {
            buildAndOpenHomeBackupTemplate(
                homeURL: homeURL,
                destinationRemote: destinationRemote,
                destinationPath: destinationPath
            )
        } else {
            // Not granted yet — show the explainer alert. The actual NSOpenPanel
            // fires from the alert's Grant Access button. We capture the
            // destination in a state pair so it survives the trip through the
            // alert → NSOpenPanel → resumed flow.
            pendingHomeBackupDestinationRemote = destinationRemote
            pendingHomeBackupDestinationPath = destinationPath
            showingHomeAccessAlert = true
        }
    }

    /// After the explainer alert, present NSOpenPanel to grant home folder access,
    /// then continue with the template.
    private func promptForHomeFolderAccessThenStart() {
        let homeURL = FileManager.default.homeDirectoryForCurrentUser

        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.directoryURL = homeURL
        panel.message = "Grant Enter Space read access to your home folder."
        panel.prompt = "Grant Access"

        // Capture the pending wizard destination so we can clear it before the
        // panel runs (avoids stale state if the user cancels and re-enters via
        // a non-wizard path).
        let pendingRemote = pendingHomeBackupDestinationRemote
        let pendingPath = pendingHomeBackupDestinationPath
        pendingHomeBackupDestinationRemote = nil
        pendingHomeBackupDestinationPath = nil

        panel.begin { response in
            guard response == .OK, let url = panel.url else { return }
            // Persist the bookmark via BookmarkManager so future runs reuse it.
            let granted = BookmarkManager.shared.grantHomeFolderAccess(url: url)
            guard granted else {
                print("❌ Home folder access grant failed")
                return
            }
            DispatchQueue.main.async {
                if let resolved = BookmarkManager.shared.resolvedHomeFolderURL {
                    buildAndOpenHomeBackupTemplate(
                        homeURL: resolved,
                        destinationRemote: pendingRemote,
                        destinationPath: pendingPath
                    )
                } else {
                    print("⚠️ Bookmark stored but resolvedHomeFolderURL is nil")
                }
            }
        }
    }

    /// Construct the template ScheduledSync and surface it via the existing edit
    /// sheet (which already knows how to save an unsaved sync as a new one).
    private func buildAndOpenHomeBackupTemplate(
        homeURL: URL,
        destinationRemote: String? = nil,
        destinationPath: String? = nil
    ) {
        // Capture a fresh bookmark scoped to the home URL so the sync can re-access
        // it later without prompting the user every run. This is independent of the
        // BookmarkManager's bookmark — that one is read-only and shared across the
        // app; this one belongs to the ScheduledSync record specifically.
        var perSyncBookmark: Data? = nil
        do {
            // Need a brief access window to create the bookmark with security scope.
            let needsAccess = homeURL.startAccessingSecurityScopedResource()
            defer { if needsAccess { homeURL.stopAccessingSecurityScopedResource() } }

            perSyncBookmark = try homeURL.bookmarkData(
                options: [.withSecurityScope, .securityScopeAllowOnlyReadAccess],
                includingResourceValuesForKeys: nil,
                relativeTo: nil
            )
        } catch {
            print("⚠️ Failed to create per-sync home bookmark: \(error.localizedDescription) — sync will still run if BookmarkManager's bookmark stays valid")
        }

        let template = HomeBackupTemplate.make(
            sourceHomeURL: homeURL,
            sourceBookmarkData: perSyncBookmark,
            destinationRemote: destinationRemote,
            destinationPath: destinationPath ?? "",
            destinationBookmarkData: nil,
            name: nil                    // factory picks a sensible default
        )

        // Route through the existing edit sheet — its save path detects that
        // this sync.id doesn't exist in scheduledSyncs yet and adds it on save.
        // .sheet(item:) presents on selectedSync != nil; no separate flag needed.
        selectedSync = template
    }
#endif
}

struct ScheduledSyncRow: View {
    let sync: ScheduledSync
    let onTap: () -> Void
    @StateObject private var syncManager = ScheduledSyncManager.shared
    @EnvironmentObject var rcloneManager: RcloneManager

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                // Enabled indicator
                Circle()
                    .fill(sync.isEnabled ? Color.green : Color.gray)
                    .frame(width: 8, height: 8)

                Text(sync.name)
                    .font(.headline)

                Spacer()

                // Show active sync indicator or last run status
                if let activeExecution = syncManager.activeExecutions.first(where: { $0.syncId == sync.id }) {
                    if activeExecution.totalBytes > 0 {
                        // Show progress percentage if available
                        Text("\(Int(activeExecution.progress * 100))%")
                            .font(.caption)
                            .foregroundColor(.blue)
                    } else {
                        // Show spinner if no progress data yet
                        ProgressView()
                            .scaleEffect(0.7)
                    }
                } else if let status = sync.lastRunStatus {
                    // Last run status (only show if not currently running)
                    Image(systemName: statusIcon(status))
                        .foregroundColor(statusColor(status))
                        .font(.caption)
                }
            }

            // Source and destination
            HStack(spacing: 4) {
                Text(sourceDisplayText)
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .lineLimit(1)

                Image(systemName: "arrow.right")
                    .font(.caption2)
                    .foregroundColor(.secondary)

                Text(destinationDisplayText)
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .lineLimit(1)
            }

            // Show active sync progress details
            if let activeExecution = syncManager.activeExecutions.first(where: { $0.syncId == sync.id }) {
                VStack(alignment: .leading, spacing: 4) {
                    // Progress bar with cancel button
                    HStack(spacing: 8) {
                        if activeExecution.totalBytes > 0 {
                            ProgressView(value: activeExecution.progress)
                                .progressViewStyle(.linear)
                        } else {
                            // Placeholder to maintain layout
                            Spacer()
                        }

                        Button(action: {
                            // Double-check sync is actually running before cancelling
                            guard syncManager.activeExecutions.contains(where: { $0.syncId == sync.id }) else {
                                print("⚠️ Cancel button clicked but sync is not in activeExecutions")
                                return
                            }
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

                    // Progress details - First row
                    HStack(spacing: 8) {
                        // Transfer info
                        if activeExecution.totalBytes > 0 {
                            Text("\(formatBytes(activeExecution.bytesTransferred)) / \(formatBytes(activeExecution.totalBytes))")
                                .font(.caption2)
                                .foregroundColor(.secondary)
                        }

                        // Speed
                        if let speed = activeExecution.speed, speed > 0 {
                            Text("•")
                                .font(.caption2)
                                .foregroundColor(.secondary)

                            Text("\(formatBytes(Int64(speed)))/s")
                                .font(.caption2)
                                .foregroundColor(.secondary)
                        }

                        // ETA
                        if let eta = activeExecution.eta, eta > 0 {
                            Text("•")
                                .font(.caption2)
                                .foregroundColor(.secondary)

                            Text("ETA: \(formatDuration(eta))")
                                .font(.caption2)
                                .foregroundColor(.secondary)
                        }
                    }

                    // Additional stats - Second row
                    if activeExecution.filesTransferred > 0 || activeExecution.checks ?? 0 > 0 || activeExecution.deletes ?? 0 > 0 || activeExecution.errors ?? 0 > 0 {
                        HStack(spacing: 8) {
                            // Files transferred
                            if activeExecution.filesTransferred > 0 {
                                HStack(spacing: 2) {
                                    Image(systemName: "doc")
                                        .font(.caption2)
                                    if activeExecution.totalFiles > 0 {
                                        Text("\(activeExecution.filesTransferred)/\(activeExecution.totalFiles)")
                                    } else {
                                        Text("\(activeExecution.filesTransferred)")
                                    }
                                }
                                .font(.caption2)
                                .foregroundColor(.secondary)
                            }

                            // Checks
                            if let checks = activeExecution.checks, checks > 0 {
                                if activeExecution.filesTransferred > 0 {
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
                            if let deletes = activeExecution.deletes, deletes > 0 {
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
                            if let errors = activeExecution.errors, errors > 0 {
                                Text("•")
                                    .font(.caption2)
                                    .foregroundColor(.secondary)

                                HStack(spacing: 2) {
                                    Image(systemName: "exclamationmark.triangle")
                                        .font(.caption2)
                                    Text("\(errors)")
                                }
                                .font(.caption2)
                                .foregroundColor(.orange)
                            }
                            if let denied = activeExecution.accessDenied, denied > 0 {
                                Text("•")
                                    .font(.caption2)
                                    .foregroundColor(.secondary)

                                HStack(spacing: 2) {
                                    Image(systemName: "lock.slash")
                                        .font(.caption2)
                                    Text("\(denied)")
                                }
                                .font(.caption2)
                                .foregroundColor(.orange)
                            }
                        }
                    }
                }
            } else if let lastRun = sync.lastRunDate {
                // Last run info (only show if not currently running)
                Text(lastRun, formatter: relativeDateFormatter)
                    .font(.caption2)
                    .foregroundColor(.secondary)
            }

            // Why the last run didn't work, and how many in a row.
            //
            // This row is where a SUPPRESSED failure has to be visible.
            // Notifications now stay quiet for problems the owner can't act
            // on, which is only defensible if the truth is somewhere they can
            // go and find it — and until now this row showed a bare red icon
            // and nothing else, even though the app had stored the reason all
            // along.
            // Hidden while a run is IN PROGRESS as well as after a clean one.
            // `failureStreak` only changes when a run finishes, so starting a
            // sync by hand left the previous verdict on screen — a remote whose
            // sign-in had just been fixed still read "Sign-in needed" while the
            // run that would prove otherwise was underway. `.running` is not a
            // statement about the last run any more, so it must not carry the
            // last run's badge; if this run fails too, the streak records it
            // again and the badge comes straight back.
            if let summary = sync.failureStreak.statusSummary,
               sync.lastRunStatus != .completed,
               sync.lastRunStatus != .running {
                HStack(spacing: 4) {
                    Image(systemName: sync.failureStreak.lastReason == .rateLimited
                          ? "tortoise.fill" : "exclamationmark.circle")
                        .font(.caption2)
                    Text(summary)
                        .font(.caption2)
                        .lineLimit(1)
                }
                .foregroundColor(sync.failureStreak.lastReason?.isActionable == true ? .red : .secondary)
            }

            // Per-sync bandwidth stats
            let todayBytes = BandwidthStore.shared.todayBytesForSync(syncId: sync.id)
            let monthBytes = BandwidthStore.shared.bytesForSync(syncId: sync.id, inLast: 30)
            if todayBytes > 0 || monthBytes > 0 {
                HStack(spacing: 8) {
                    if todayBytes > 0 {
                        HStack(spacing: 2) {
                            Image(systemName: "arrow.up.arrow.down")
                                .font(.caption2)
                            Text("Today: \(formatBytes(todayBytes))")
                        }
                        .font(.caption2)
                        .foregroundColor(.secondary)
                    }
                    if monthBytes > 0 {
                        if todayBytes > 0 {
                            Text("·")
                                .font(.caption2)
                                .foregroundColor(.secondary)
                        }
                        HStack(spacing: 2) {
                            Text("30d: \(formatBytes(monthBytes))")
                        }
                        .font(.caption2)
                        .foregroundColor(.secondary)
                    }
                }
            }
        }
        .padding(.vertical, 4)
        .contentShape(Rectangle())
        .onTapGesture {
            onTap()
        }
    }

    private func formatBytes(_ bytes: Int64) -> String {
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        return formatter.string(fromByteCount: bytes)
    }

    private func formatDuration(_ seconds: TimeInterval) -> String {
        let hours = Int(seconds) / 3600
        let minutes = (Int(seconds) % 3600) / 60
        let secs = Int(seconds) % 60

        if hours > 0 {
            return "\(hours)h \(minutes)m"
        } else if minutes > 0 {
            return "\(minutes)m \(secs)s"
        } else {
            return "\(secs)s"
        }
    }

    private var sourceDisplayText: String {
        // Photos Backup uses the Photos library as source
        if sync.syncType == .photosBackup {
            return "Photos Library"
        }

        if let remoteName = sync.sourceRemote {
            // Find the remote and use its display name
            if let remote = rcloneManager.remotes.first(where: { $0.name == remoteName }) {
                return "\(remote.displayName):\(sync.sourcePath)"
            }
            // Fallback if remote not found
            return "\(remoteName):\(sync.sourcePath)"
        } else {
            return "Local: \(sync.sourcePath)"
        }
    }

    private var destinationDisplayText: String {
        if let remoteName = sync.destinationRemote {
            // Find the remote and use its display name
            if let remote = rcloneManager.remotes.first(where: { $0.name == remoteName }) {
                return "\(remote.displayName):\(sync.destinationPath)"
            }
            // Fallback if remote not found
            return "\(remoteName):\(sync.destinationPath)"
        } else {
            return "Local: \(sync.destinationPath)"
        }
    }

    private func statusIcon(_ status: ScheduledSync.SyncStatus) -> String {
        switch status {
        case .completed:
            return "checkmark.circle.fill"
        case .failed:
            return "xmark.circle.fill"
        case .running:
            return "arrow.triangle.2.circlepath"
        case .cancelled:
            return "exclamationmark.triangle.fill"
        case .rateLimited:
            return "tortoise.fill"
        case .interrupted:
            return "pause.circle.fill"
        case .pending:
            return "clock"
        }
    }

    private func statusColor(_ status: ScheduledSync.SyncStatus) -> Color {
        switch status {
        case .completed:
            return .green
        case .failed:
            return .red
        case .running:
            return .blue
        case .cancelled:
            return .orange
        case .rateLimited:
            // Amber, not red: the destination is busy, nothing is broken.
            return .orange
        case .interrupted:
            // Grey, not red: the run was cut short — sleep, a quit, a restart
            // — and its result is unknown, which is not the same as bad.
            return .gray
        case .pending:
            return .gray
        }
    }
}

struct RecentExecutionRow: View {
    let execution: SyncExecution
    let onTap: () -> Void
    @StateObject private var syncManager = ScheduledSyncManager.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Image(systemName: statusIcon)
                    .foregroundColor(statusColor)
                    .font(.caption)

                VStack(alignment: .leading, spacing: 2) {
                    // Show sync name
                    if let sync = syncManager.scheduledSyncs.first(where: { $0.id == execution.syncId }) {
                        Text(sync.name)
                            .font(.caption)
                            .fontWeight(.medium)
                    } else {
                        Text("Unknown Sync")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }

                    HStack(spacing: 4) {
                        Text(execution.triggeredBy.displayName)
                            .font(.caption2)
                            .foregroundColor(.secondary)

                        Text("•")
                            .font(.caption2)
                            .foregroundColor(.secondary)

                        Text(execution.startDate, formatter: absoluteDateFormatter)
                            .font(.caption2)
                            .foregroundColor(.secondary)
                    }
                }

                Spacer()

                Text(execution.durationString)
                    .font(.caption2)
                    .foregroundColor(.secondary)
            }

            // Show additional stats if available
            if execution.totalBytes > 0 || execution.filesTransferred > 0 {
                HStack(spacing: 8) {
                    // Bytes transferred
                    if execution.totalBytes > 0 {
                        HStack(spacing: 2) {
                            Image(systemName: "arrow.up.arrow.down")
                                .font(.caption2)
                                .foregroundColor(.secondary)

                            Text(formatBytes(execution.bytesTransferred))
                                .font(.caption2)
                                .foregroundColor(.secondary)
                        }
                    }

                    // Files transferred
                    if execution.filesTransferred > 0 {
                        Text("•")
                            .font(.caption2)
                            .foregroundColor(.secondary)

                        HStack(spacing: 2) {
                            Image(systemName: "doc")
                                .font(.caption2)
                                .foregroundColor(.secondary)

                            Text("\(execution.filesTransferred) file\(execution.filesTransferred != 1 ? "s" : "")")
                                .font(.caption2)
                                .foregroundColor(.secondary)
                        }
                    }

                    // Checks
                    if let checks = execution.checks, checks > 0 {
                        Text("•")
                            .font(.caption2)
                            .foregroundColor(.secondary)

                        HStack(spacing: 2) {
                            Image(systemName: "checkmark")
                                .font(.caption2)
                                .foregroundColor(.secondary)

                            Text("\(checks)")
                                .font(.caption2)
                                .foregroundColor(.secondary)
                        }
                    }

                    // Errors
                    if let errors = execution.errors, errors > 0 {
                        Text("•")
                            .font(.caption2)
                            .foregroundColor(.secondary)

                        HStack(spacing: 2) {
                            Image(systemName: "exclamationmark.triangle")
                                .font(.caption2)
                                .foregroundColor(.orange)

                            Text("\(errors) error\(errors != 1 ? "s" : "")")
                                .font(.caption2)
                                .foregroundColor(.orange)
                        }
                    }

                    // Skipped: things the owner cannot act on and the next
                    // run will not repeat as a problem. Grey, not orange —
                    // these are not the sync being broken.
                    if let skipped = execution.skipped, skipped > 0 {
                        Text("•")
                            .font(.caption2)
                            .foregroundColor(.secondary)

                        HStack(spacing: 2) {
                            Image(systemName: "arrow.right.circle")
                                .font(.caption2)
                                .foregroundColor(.secondary)

                            Text("\(skipped) skipped")
                                .font(.caption2)
                                .foregroundColor(.secondary)
                        }
                    }

                    // Refused by the OS. Orange: a warning the owner may or may
                    // not care about, never a failure of the backup.
                    if let denied = execution.accessDenied, denied > 0 {
                        Text("•")
                            .font(.caption2)
                            .foregroundColor(.secondary)

                        HStack(spacing: 2) {
                            Image(systemName: "lock.slash")
                                .font(.caption2)
                                .foregroundColor(.orange)

                            Text("\(denied) no access")
                                .font(.caption2)
                                .foregroundColor(.orange)
                        }
                    }
                }
            }

            // Refused by the OS — App Sandbox, TCC, another app's container.
            // Orange, not red: a boundary, not a fault. Only when there is no
            // real error to show; a real error keeps the red line below.
            if execution.errorMessage == nil, let note = execution.accessNote {
                HStack(spacing: 4) {
                    Image(systemName: "lock.slash")
                        .foregroundColor(.orange)
                        .font(.caption2)
                    Text(String(localized: "No access: \(note)"))
                        .font(.caption2)
                        .foregroundColor(.orange)
                        .lineLimit(2)
                    Spacer()
                }
            }
            // Show error message if present
            if let error = execution.errorMessage {
                HStack(spacing: 4) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundColor(.red)
                        .font(.caption2)

                    Text(error)
                        .font(.caption2)
                        .foregroundColor(.red)
                        .lineLimit(2)

                    Spacer()

                    Image(systemName: "chevron.right")
                        .font(.caption2)
                        .foregroundColor(.secondary)
                }
            }
        }
        .padding(.vertical, 2)
        .contentShape(Rectangle())
        .onTapGesture {
            onTap()
        }
    }

    private func formatBytes(_ bytes: Int64) -> String {
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        return formatter.string(fromByteCount: bytes)
    }

    private var statusIcon: String {
        switch execution.status {
        case .completed:
            return "checkmark.circle.fill"
        case .failed:
            return "xmark.circle.fill"
        case .running:
            return "arrow.triangle.2.circlepath"
        case .cancelled:
            return "exclamationmark.triangle.fill"
        case .rateLimited:
            return "tortoise.fill"
        case .interrupted:
            return "pause.circle.fill"
        case .pending:
            return "clock"
        }
    }

    private var statusColor: Color {
        switch execution.status {
        case .completed:
            return .green
        case .failed:
            return .red
        case .running:
            return .blue
        case .cancelled:
            return .orange
        case .rateLimited:
            // Amber, not red: the destination is busy, nothing is broken.
            return .orange
        case .interrupted:
            // Grey, not red: the run was cut short — sleep, a quit, a restart
            // — and its result is unknown, which is not the same as bad.
            return .gray
        case .pending:
            return .gray
        }
    }
}

/// Identifiable wrapper so the "no runs yet" sheet can bind via `.sheet(item:)`.
private struct NoRunsYetTarget: Identifiable {
    let name: String
    var id: String { name }
}

/// Identifiable wrapper so the execution-detail sheet can bind via
/// `.sheet(item:)` instead of a Bool paired with a separate optional id.
/// A sheet bound to a value cannot present without one.
struct ExecutionDetailTarget: Identifiable {
    let id: UUID
}

/// Guarantees Escape closes a sheet, whatever its content puts in the toolbar.
///
/// Escape is only *guaranteed* by a `.cancellationAction` toolbar item. The
/// read-only sheets in this window — run details, the never-run notice, Time
/// Portal — offer a `.confirmationAction` "Done" and nothing else, and while
/// SwiftUI does currently close them on Escape anyway, that is a default we do
/// not control rather than a contract. The window has already shipped one
/// modal the keyboard could not get out of; this stakes the escape hatch down
/// explicitly with an invisible, non-focusable cancel button carried purely
/// for its key equivalent.
private struct EscapeDismissable: ViewModifier {
    @Environment(\.dismiss) private var dismiss

    func body(content: Content) -> some View {
        // A label-less button: no string literal, so nothing lands in the
        // string catalog for a control the user never sees or reads.
        content.background(
            Button { dismiss() } label: { Color.clear.frame(width: 0, height: 0) }
                .buttonStyle(.plain)
                .keyboardShortcut(.cancelAction)
                .opacity(0)
                .frame(width: 0, height: 0)
                .accessibilityHidden(true)
        )
    }
}

extension View {
    /// See `EscapeDismissable`. Applied at the presentation site so it covers
    /// every sheet this window puts up, including views shared with surfaces
    /// that supply their own chrome.
    func escapeDismissable() -> some View {
        modifier(EscapeDismissable())
    }
}

/// Lightweight sheet shown when a Sync Status widget deep-link targets a
/// scheduled sync that has never run. Replaces the previous behavior of
/// silently dropping the user into the edit form.
private struct NoRunsYetSheet: View {
    let syncName: String
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            VStack(spacing: 16) {
                Image(systemName: "clock.badge.questionmark")
                    .font(.system(size: 48))
                    .foregroundColor(.secondary)
                Text("No Runs Yet")
                    .font(.title2.bold())
                Text("\u{201C}\(syncName)\u{201D} hasn't run yet. Once it runs, its results will appear here.")
                    .font(.body)
                    .foregroundColor(.secondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .padding()
            .navigationTitle(syncName)
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
    }
}

struct SyncExecutionDetailView: View {
    let executionId: UUID
    @StateObject private var syncManager = ScheduledSyncManager.shared
    @Environment(\.dismiss) private var dismiss
    @State private var followMode = true  // Default to enabled for running syncs
    @State private var selectedLogEntry: SyncLogEntry? = nil
    @State private var showingLogDetail = false
    @State private var logFilter: LogFilterTab = .all

    enum LogFilterTab: String, CaseIterable {
        case all = "All"
        case success = "Success"
        case failures = "Failures"
        case warnings = "Warnings"

        func matches(_ entry: SyncLogEntry) -> Bool {
            switch self {
            case .all:
                return true
            case .success:
                return !entry.hasError && !entry.isInProgress && ["uploaded", "exported", "transferring"].contains(entry.operation.lowercased())
            case .failures:
                return entry.hasError || entry.operation.lowercased() == "failed"
            case .warnings:
                return entry.operation.lowercased() == "skipped" || entry.operation.lowercased() == "no access"
                    || (entry.checked && !entry.hasError)
            }
        }
    }

    // Computed property to get the current execution (either active or recent)
    private var execution: SyncExecution? {
        // First check active executions
        if let active = syncManager.activeExecutions.first(where: { $0.id == executionId }) {
            return active
        }
        // Otherwise check recent executions
        return syncManager.recentExecutions.first(where: { $0.id == executionId })
    }

    var body: some View {
        NavigationStack {
            if let execution = execution {
                executionDetailContent(execution)
            } else {
                // Execution not found
                VStack {
                    Text("Execution not found")
                        .foregroundColor(.secondary)
                }
            }
        }
        .navigationTitle("Sync Details")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button("Done") {
                    dismiss()
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        #if os(iOS)
        .alert("Log Entry Details", isPresented: $showingLogDetail, presenting: selectedLogEntry) { logEntry in
            Button("OK") {
                showingLogDetail = false
            }
        } message: { logEntry in
            Text(logEntry.fullDetails)
        }
        #elseif os(macOS)
        .alert("Log Entry Details", isPresented: $showingLogDetail, presenting: selectedLogEntry) { logEntry in
            Button("Copy") {
                let pasteboard = NSPasteboard.general
                pasteboard.clearContents()
                pasteboard.setString(logEntry.fullDetails, forType: .string)
                showingLogDetail = false
            }
            Button("OK") {
                showingLogDetail = false
            }
        } message: { logEntry in
            Text(logEntry.fullDetails)
        }
        #endif
    }

    @ViewBuilder
    private func executionDetailContent(_ execution: SyncExecution) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                // Status section
                statusSection(execution)

                // Statistics section - show if any meaningful stats exist
                if execution.totalBytes > 0 || execution.filesTransferred > 0 ||
                   (execution.checks ?? 0) > 0 || (execution.deletes ?? 0) > 0 || (execution.errors ?? 0) > 0 {
                    statisticsSection(execution)
                }

                // Activity Log section (includes errors)
                activityLogSection(execution)

                Spacer()
            }
            .padding()
        }
    }

    @ViewBuilder
    private func statusSection(_ execution: SyncExecution) -> some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Image(systemName: statusIcon)
                        .foregroundColor(statusColor)
                        .font(.title2)

                    VStack(alignment: .leading, spacing: 2) {
                        if let sync = syncManager.scheduledSyncs.first(where: { $0.id == execution.syncId }) {
                            Text(sync.name)
                                .font(.headline)
                        } else {
                            Text("Unknown Sync")
                                .font(.headline)
                                .foregroundColor(.secondary)
                        }

                        Text(execution.status.localizedLabel)
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }

                    Spacer()
                }

                Divider()

                HStack {
                    Label("Started", systemImage: "clock")
                        .font(.caption)
                        .foregroundColor(.secondary)
                    Spacer()
                    Text(execution.startDate, formatter: detailDateFormatter)
                        .font(.caption)
                }

                if let endDate = execution.endDate {
                    HStack {
                        Label("Completed", systemImage: "checkmark.circle")
                            .font(.caption)
                            .foregroundColor(.secondary)
                        Spacer()
                        Text(endDate, formatter: detailDateFormatter)
                            .font(.caption)
                    }
                }

                HStack {
                    Label("Duration", systemImage: "timer")
                        .font(.caption)
                        .foregroundColor(.secondary)
                    Spacer()
                    Text(execution.durationString)
                        .font(.caption)
                }

                HStack {
                    Label("Triggered by", systemImage: "person.circle")
                        .font(.caption)
                        .foregroundColor(.secondary)
                    Spacer()
                    Text(execution.triggeredBy.displayName)
                        .font(.caption)
                }
            }
        } label: {
            Text("Sync Information")
                .font(.caption)
                .foregroundColor(.secondary)
        }
        .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
    }

    @ViewBuilder
    private func statisticsSection(_ execution: SyncExecution) -> some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 8) {
                if execution.totalBytes > 0 {
                    HStack {
                        Label("Bytes Transferred", systemImage: "arrow.up.arrow.down")
                            .font(.caption)
                            .foregroundColor(.secondary)
                        Spacer()
                        Text(formatBytes(execution.bytesTransferred) + " / " + formatBytes(execution.totalBytes))
                            .font(.caption)
                    }
                }

                if execution.filesTransferred > 0 {
                    HStack {
                        Label("Files Transferred", systemImage: "doc")
                            .font(.caption)
                            .foregroundColor(.secondary)
                        Spacer()
                        Text("\(execution.filesTransferred)")
                            .font(.caption)
                    }
                }

                if let checks = execution.checks, checks > 0 {
                    HStack {
                        Label("Checks", systemImage: "checkmark")
                            .font(.caption)
                            .foregroundColor(.secondary)
                        Spacer()
                        Text("\(checks)")
                            .font(.caption)
                    }
                }

                if let deletes = execution.deletes, deletes > 0 {
                    HStack {
                        Label("Deletes", systemImage: "trash")
                            .font(.caption)
                            .foregroundColor(.secondary)
                        Spacer()
                        Text("\(deletes)")
                            .font(.caption)
                    }
                }

                if let denied = execution.accessDenied, denied > 0 {
                    Divider()
                    HStack {
                        Label("No access", systemImage: "lock.slash")
                            .font(.caption)
                            .foregroundColor(.orange)
                        Spacer()
                        Text("\(denied)")
                            .font(.caption)
                            .foregroundColor(.orange)
                    }
                }

                if let errors = execution.errors, errors > 0 {
                    Divider()

                    HStack {
                        Label("Errors", systemImage: "exclamationmark.triangle")
                            .font(.caption)
                            .foregroundColor(.orange)
                        Spacer()
                        Text("\(errors)")
                            .font(.caption)
                            .foregroundColor(.orange)
                    }
                }
            }
        } label: {
            Text("Statistics")
                .font(.caption)
                .foregroundColor(.secondary)
        }
        .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
    }

    @ViewBuilder
    private func activityLogSection(_ execution: SyncExecution) -> some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Label("Activity Log", systemImage: "doc.text")
                        .font(.subheadline)
                        .fontWeight(.semibold)

                    if !execution.logEntries.isEmpty {
                        Text("(\(execution.logEntries.count) updates)")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }

                    Spacer()

                    // Show follow button only for running syncs
                    if execution.status == .running {
                        Toggle(isOn: $followMode) {
                            Label("Follow", systemImage: "arrow.down.to.line")
                                .font(.caption)
                        }
                        .toggleStyle(.button)
                        .controlSize(.small)
                    }
                }

                Divider()

                activityLogContent(execution)
            }
        } label: {
            Text("")
        }
        .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
    }

    @ViewBuilder
    private func activityLogContent(_ execution: SyncExecution) -> some View {
        if execution.logEntries.isEmpty {
            VStack(spacing: 8) {
                Image(systemName: emptyLogIcon(for: execution))
                    .font(.title2)
                    .foregroundColor(.secondary)
                Text(emptyLogMessage(for: execution))
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .multilineTextAlignment(.center)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 20)
        } else {
            let filteredEntries = execution.logEntries.filter { logFilter.matches($0) }

            VStack(spacing: 0) {
                Picker("Filter", selection: $logFilter) {
                    ForEach(LogFilterTab.allCases, id: \.self) { tab in
                        Text(tab.rawValue).tag(tab)
                    }
                }
                .pickerStyle(.segmented)
                .padding(.horizontal, 8)
                .padding(.vertical, 6)

                if filteredEntries.isEmpty {
                    VStack(spacing: 4) {
                        Text("No \(logFilter.rawValue.lowercased()) entries")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 20)
                } else {
                    ScrollViewReader { logProxy in
                        ScrollView {
                            LazyVStack(alignment: .leading, spacing: 6) {
                                ForEach(filteredEntries) { logEntry in
                                    logEntryRow(logEntry)
                                }
                            }
                            .padding(.vertical, 4)
                        }
                        .frame(maxHeight: 250)
                        .onChange(of: execution.logEntries.count) { oldCount, newCount in
                            if logFilter == .all && execution.status == .running && followMode, let lastEntry = execution.logEntries.last {
                                DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
                                    withAnimation(.easeOut(duration: 0.2)) {
                                        logProxy.scrollTo(lastEntry.id, anchor: .bottom)
                                    }
                                }
                            }
                        }
                        .onChange(of: followMode) { oldValue, newValue in
                            if newValue && logFilter == .all && execution.status == .running, let lastEntry = execution.logEntries.last {
                                DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
                                    withAnimation(.easeOut(duration: 0.2)) {
                                        logProxy.scrollTo(lastEntry.id, anchor: .bottom)
                                    }
                                }
                            }
                        }
                        .onAppear {
                            if execution.status == .running && followMode, let lastEntry = execution.logEntries.last {
                                DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
                                    withAnimation {
                                        logProxy.scrollTo(lastEntry.id, anchor: .bottom)
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func logEntryRow(_ logEntry: SyncLogEntry) -> some View {
        HStack(spacing: 8) {
            // Timestamp (only for completed items)
            if !logEntry.isInProgress {
                Text(logEntry.timestamp, formatter: logTimeFormatter)
                    .font(.caption2)
                    .foregroundColor(.secondary)
                    .monospacedDigit()
                    .frame(width: 75, alignment: .leading)
            } else {
                Text("")
                    .frame(width: 75, alignment: .leading)
            }

            // SF Symbol status indicator
            Image(systemName: logEntry.sfSymbol)
                .font(.body)
                .foregroundColor(
                    logEntry.statusColor == "blue" ? .blue :
                    logEntry.statusColor == "red" ? .red :
                    logEntry.statusColor == "orange" ? .orange :
                    logEntry.statusColor == "green" ? .green :
                    .secondary
                )
                .frame(width: 20)
                .symbolEffect(.pulse, options: .repeating, isActive: logEntry.isInProgress)

            // Log details
            VStack(alignment: .leading, spacing: 2) {
                Text(logEntry.formattedLog)
                    .font(.caption)
                    .foregroundColor(logEntry.hasError ? .red : .primary)
                    .lineLimit(2)
                    .truncationMode(.middle)

                if logEntry.isInProgress {
                    Text("Transferring...")
                        .font(.caption2)
                        .foregroundColor(.blue)
                }
            }

            Spacer()
        }
        .padding(.vertical, 4)
        .padding(.horizontal, 8)
        .background(logEntry.isInProgress ? Color.blue.opacity(0.08) : Color.clear)
        .cornerRadius(6)
        .id(logEntry.id)
        #if os(macOS)
        .help(logEntry.fullDetails)
        .onHover { hovering in
            if hovering {
                NSCursor.pointingHand.push()
            } else {
                NSCursor.pop()
            }
        }
        #endif
        .contentShape(Rectangle())
        .onTapGesture {
            selectedLogEntry = logEntry
            showingLogDetail = true
        }
    }

    private func formatBytes(_ bytes: Int64) -> String {
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        return formatter.string(fromByteCount: bytes)
    }

    private var statusIcon: String {
        guard let execution = execution else { return "questionmark.circle" }
        switch execution.status {
        case .completed:
            return "checkmark.circle.fill"
        case .failed:
            return "xmark.circle.fill"
        case .running:
            return "arrow.triangle.2.circlepath"
        case .cancelled:
            return "exclamationmark.triangle.fill"
        case .rateLimited:
            return "tortoise.fill"
        case .interrupted:
            return "pause.circle.fill"
        case .pending:
            return "clock"
        }
    }

    private var statusColor: Color {
        guard let execution = execution else { return .gray }
        switch execution.status {
        case .completed:
            return .green
        case .failed:
            return .red
        case .running:
            return .blue
        case .cancelled:
            return .orange
        case .rateLimited:
            // Amber, not red: the destination is busy, nothing is broken.
            return .orange
        case .interrupted:
            // Grey, not red: the run was cut short — sleep, a quit, a restart
            // — and its result is unknown, which is not the same as bad.
            return .gray
        case .pending:
            return .gray
        }
    }

    private func emptyLogIcon(for execution: SyncExecution) -> String {
        switch execution.status {
        case .running:
            return "ellipsis"
        case .completed:
            // If we have checks but no transfers, files were already in sync
            if (execution.checks ?? 0) > 0 && execution.filesTransferred == 0 {
                return "checkmark.circle"
            }
            return "doc.text"
        case .failed:
            return "exclamationmark.triangle"
        case .cancelled:
            return "xmark.circle"
        case .rateLimited:
            return "tortoise"
        case .interrupted:
            return "pause.circle"
        case .pending:
            return "clock"
        }
    }

    private func emptyLogMessage(for execution: SyncExecution) -> String {
        switch execution.status {
        case .running:
            return "Waiting for sync activity..."
        case .completed:
            // If we have checks but no transfers, files were already in sync
            if (execution.checks ?? 0) > 0 && execution.filesTransferred == 0 {
                return "All files were already in sync.\nNo transfers were needed."
            }
            return "No sync details were captured for this run."
        case .failed:
            if let errorMessage = execution.errorMessage {
                return "Sync failed: \(errorMessage)"
            }
            return "Sync failed. No details were captured."
        case .cancelled:
            return "Sync was cancelled before any activity was recorded."
        case .rateLimited:
            return String(localized: "The destination was throttling this run, so Enter Space stopped it early. It will try again later.")
        case .interrupted:
            return String(localized: "This run was interrupted before it finished — the Mac slept, or Enter Space was quit or restarted — so its result is unknown. The next run picks up whatever didn't finish.")
        case .pending:
            return "Sync has not started yet."
        }
    }
}

private let detailDateFormatter: DateFormatter = {
    let formatter = DateFormatter()
    formatter.dateStyle = .medium
    formatter.timeStyle = .medium
    return formatter
}()

private let relativeDateFormatter: RelativeDateTimeFormatter = {
    let formatter = RelativeDateTimeFormatter()
    formatter.unitsStyle = .abbreviated
    return formatter
}()

private let absoluteDateFormatter: DateFormatter = {
    let formatter = DateFormatter()
    formatter.dateStyle = .short
    formatter.timeStyle = .short
    return formatter
}()

private let logTimeFormatter: DateFormatter = {
    let formatter = DateFormatter()
    // Use user's locale preference (12-hour or 24-hour format)
    formatter.dateStyle = .none
    formatter.timeStyle = .medium
    return formatter
}()

#Preview {
    ScheduledSyncView()
}
