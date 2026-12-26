//
//  TVMediaSourcesView.swift
//  EnterSpaceTV
//
//  On-TV library source management for the Theater + Photos tabs — the
//  piece that makes the Apple TV a STANDALONE library device instead of a
//  pure viewer. Two focus-engine-native sheets:
//
//    * `TVManageSourcesSheet` — the manage list: linked folders with
//      remove buttons, an "Add Folder" entry point, and (Theater only,
//      when missing) a TMDB key field so a TV-only household can scan.
//    * `TVAddMediaSourceFlow` — the two-step picker: choose a remote (the
//      roamed rclone config's visible remotes, same filtering as the
//      macOS Theater folder picker via `RcloneManager.displayRemotes`),
//      then browse folders with the existing tvOS `RemotePathSelector`
//      (drill-in rows + "Select This Path").
//
//  Adding/removing goes through the owning coordinator/library, which
//  registers the source, PUBLISHES the roamed list to iCloud KVS (so
//  Macs/iPhones mirror the change), and kicks pull-then-scan.
//
//  Styling follows RemotePathSelector.tvBody: the List is the root of the
//  sheet (anything else collapses it on tvOS), and
//  `.scrollClipDisabled()` + horizontal padding keep the focus highlight
//  inside the sheet's rounded corners.
//

import SwiftUI

// MARK: - Row model

/// One linked source folder, domain-agnostic (Theater or Photos).
struct TVMediaSourceRow: Identifiable, Equatable {
    let id: String
    let title: String
    /// Where the folder lives; needed to manage its mirrors.
    var remote: String = ""
    var path: String = ""

    var root: MediaMirrorRoot { MediaMirrorRoot(remote: remote, path: path) }
}

// MARK: - Manage sheet

struct TVManageSourcesSheet: View {
    /// "Theater Folders" / "Photo Folders".
    let title: String
    /// One-line explanation under the title.
    let subtitle: String
    /// Currently linked folders.
    let rows: [TVMediaSourceRow]
    /// Theater only: host the always-reachable TMDB key row so a standalone
    /// TV can scan/resolve (and edit/replace the key later). The key is
    /// ADVISORY — Theater scans and plays without one; a key adds
    /// artwork/details and upgrades the existing library in place.
    var showsTMDBKeyEntry: Bool = false
    let onAdd: (_ remote: String, _ path: String) -> Void
    let onRemove: (TVMediaSourceRow) -> Void
    /// Called after a TMDB key is saved/replaced here — the owner kicks the
    /// library's upgrade-in-place resolve pass.
    var onTMDBKeySaved: (() -> Void)? = nil
    /// Set to manage mirrors: selecting a folder opens its copies instead of
    /// unlinking it on the spot.
    var mirrorDomain: MediaMirrorDomain? = nil
    /// Mirrors changed — the owner rescans so the merged library updates.
    var onMirrorsChanged: (() -> Void)? = nil

    @Environment(\.dismiss) private var dismiss
    @State private var showingAddFlow = false
    @State private var tmdbKeyDraft = ""
    @State private var hasTMDBKey = TheaterConfiguration.tmdbAPIKey != nil
    /// True while the (masked) saved key is being replaced.
    @State private var editingTMDBKey = false
    @State private var openFolder: TVMediaSourceRow?
    @State private var mirrorConfig = MediaMirrorConfigStore.shared.current

    var body: some View {
        List {
            Section {
                Button {
                    showingAddFlow = true
                } label: {
                    HStack {
                        Image(systemName: "folder.badge.plus")
                            .foregroundStyle(.tint)
                        Text("Add Folder")
                        Spacer()
                    }
                }

                Button {
                    dismiss()
                } label: {
                    HStack {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(.secondary)
                        Text("Done")
                        Spacer()
                    }
                }
            } header: {
                VStack(alignment: .leading, spacing: 6) {
                    Text(verbatim: tvLocalized(title))
                        .font(.title3)
                        .bold()
                        .foregroundStyle(.primary)
                        .textCase(nil)
                    Text(verbatim: tvLocalized(subtitle))
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .textCase(nil)
                }
                .padding(.top, 40)
                .padding(.bottom, 12)
            }

            // Always-reachable TMDB key row (Theater): shows the masked
            // saved state and stays editable at any time — not just when a
            // key is absent — so the TV is a first-class place to fix or
            // rotate the key. Saving writes the synchronizable iCloud
            // Keychain item + app-group local (TheaterConfiguration setter)
            // and publishes the iCloud-KVS fallback.
            if showsTMDBKeyEntry {
                Section {
                    if hasTMDBKey && !editingTMDBKey {
                        Button {
                            editingTMDBKey = true
                        } label: {
                            HStack {
                                Image(systemName: "key.fill")
                                    .foregroundStyle(.tint)
                                Text("TMDB API Key")
                                Spacer()
                                Text(maskedTMDBKey)
                                    .foregroundStyle(.secondary)
                                    .monospaced()
                            }
                        }
                    } else {
                        TextField("TMDB API key or v4 read token", text: $tmdbKeyDraft)
                        Button {
                            TheaterConfiguration.tmdbAPIKey = tmdbKeyDraft
                            MediaSourceRoaming.publishTMDBKey()
                            hasTMDBKey = TheaterConfiguration.tmdbAPIKey != nil
                            editingTMDBKey = false
                            tmdbKeyDraft = ""
                            if hasTMDBKey { onTMDBKeySaved?() }
                        } label: {
                            HStack {
                                Image(systemName: "key.fill")
                                    .foregroundStyle(.tint)
                                Text("Save TMDB Key")
                                Spacer()
                            }
                        }
                        .disabled(!TVMediaSourcesLogic.canSaveKey(draft: tmdbKeyDraft))
                        if hasTMDBKey {
                            Button {
                                editingTMDBKey = false
                                tmdbKeyDraft = ""
                            } label: {
                                HStack {
                                    Image(systemName: "arrow.uturn.backward.circle")
                                        .foregroundStyle(.secondary)
                                    Text("Keep Current Key")
                                    Spacer()
                                }
                            }
                        }
                    }
                } header: {
                    Text("TMDB Key")
                        .textCase(nil)
                } footer: {
                    Text(hasTMDBKey
                         ? "Theater identifies titles with The Movie Database. Your key syncs across devices through iCloud Keychain — select it to replace it."
                         : "Add a TMDB key for artwork & details — your library works without it. Add your free key here, or on your iPhone or Mac; it syncs over iCloud and your existing titles upgrade in place.")
                        .textCase(nil)
                }
            }

            if rows.isEmpty {
                Section("Linked Folders") {
                    Text("No folders linked yet.")
                        .foregroundStyle(.secondary)
                }
            } else {
                Section {
                    ForEach(rows) { row in
                        if let domain = mirrorDomain {
                            Button {
                                openFolder = row
                            } label: {
                                folderLabel(row, mirrors: mirrorCount(row, domain))
                            }
                        } else {
                            Button {
                                onRemove(row)
                            } label: {
                                HStack {
                                    Image(systemName: "folder.fill")
                                        .foregroundStyle(.tint)
                                    Text(row.title)
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                    Spacer()
                                    Label("Remove", systemImage: "minus.circle.fill")
                                        .labelStyle(.iconOnly)
                                        .foregroundStyle(.secondary)
                                }
                            }
                        }
                    }
                } header: {
                    Text("Linked Folders")
                } footer: {
                    if mirrorDomain != nil {
                        Text("Select a folder to add a mirror — another copy of it on a different remote — or to unlink it.")
                            .textCase(nil)
                    }
                }
            }
        }
        .scrollClipDisabled()
        .padding(.horizontal, 30)
        .sheet(isPresented: $showingAddFlow) {
            TVAddMediaSourceFlow { remote, path in
                onAdd(remote, path)
            }
        }
        .sheet(item: $openFolder) { row in
            if let domain = mirrorDomain {
                TVMirrorFolderSheet(
                    domain: domain,
                    folder: row,
                    linked: rows,
                    onUnlink: { unlinked in onRemove(unlinked) },
                    onChanged: { onMirrorsChanged?() })
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .mediaMirrorsDidChange)) { _ in
            mirrorConfig = MediaMirrorConfigStore.shared.current
        }
    }

    private func mirrorCount(_ row: TVMediaSourceRow, _ domain: MediaMirrorDomain) -> Int {
        mirrorConfig.groups(for: domain).first { $0.primary == row.root }?.mirrors.count ?? 0
    }

    private func folderLabel(_ row: TVMediaSourceRow, mirrors: Int) -> some View {
        HStack(spacing: 18) {
            Image(systemName: mirrors > 0 ? "square.on.square.fill" : "folder.fill")
                .foregroundStyle(.tint)
            VStack(alignment: .leading, spacing: 4) {
                Text(row.title)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text(mirrors == 0
                     ? tvLocalized("No mirrors")
                     : String(format: tvLocalized(mirrors == 1 ? "%d mirror" : "%d mirrors"), mirrors))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Image(systemName: "chevron.right")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    /// Masked display of the saved key: bullets plus the last 4 characters —
    /// enough to recognize which key is set without exposing it on screen.
    private var maskedTMDBKey: String {
        TVMediaSourcesLogic.maskedKey(TheaterConfiguration.tmdbAPIKey)
    }
}

// MARK: - One folder's copies (mirrors)

/// A linked folder and its mirrors: every copy with its live status (reachable
/// and how fast, or not reachable from here), which one is in use, and the
/// edits: add a mirror from any remote, turn another linked folder into a
/// mirror (so its items stop showing twice), remove a mirror, unlink.
struct TVMirrorFolderSheet: View {
    let domain: MediaMirrorDomain
    let folder: TVMediaSourceRow
    /// Every linked folder (for "use a linked folder as a mirror").
    let linked: [TVMediaSourceRow]
    let onUnlink: (TVMediaSourceRow) -> Void
    let onChanged: () -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var config = MediaMirrorConfigStore.shared.current
    @State private var healthTick = 0
    @State private var showingAddFlow = false
    @State private var pendingRemoval: MediaMirrorRoot?
    @State private var pendingMerge: TVMediaSourceRow?
    @State private var confirmingUnlink = false
    @State private var editRefused = false

    private var router: MediaMirrorRouter { .shared }

    private var mirrors: [MediaMirrorRoot] {
        config.groups(for: domain).first { $0.primary == folder.root }?.mirrors ?? []
    }

    private var others: [TVMediaSourceRow] {
        linked.filter { $0.id != folder.id && $0.root != folder.root }
    }

    var body: some View {
        List {
            Section {
                Button {
                    showingAddFlow = true
                } label: {
                    actionLabel("plus.square.on.square", "Add Mirror")
                }
                Button {
                    router.probeAll(force: true)
                } label: {
                    actionLabel("speedometer", "Check Speeds")
                }
                Button {
                    dismiss()
                } label: {
                    HStack {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(.secondary)
                        Text("Done")
                        Spacer()
                    }
                }
            } header: {
                VStack(alignment: .leading, spacing: 6) {
                    Text(verbatim: folder.title)
                        .font(.title3)
                        .bold()
                        .foregroundStyle(.primary)
                        .textCase(nil)
                    Text("A mirror is another copy of this folder on a different remote, like your NAS and a cloud. Everything shows once, and each video plays from the fastest copy this Apple TV can reach.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .textCase(nil)
                }
                .padding(.top, 40)
                .padding(.bottom, 12)
            }

            Section {
                let roots = [folder.root] + mirrors
                let serving = mirrors.isEmpty ? nil : MediaMirrorEditing.servingRoot(roots)
                copyRow(folder.root, isPrimary: true, isServing: serving == folder.root)
                ForEach(mirrors, id: \.id) { mirror in
                    Button {
                        pendingRemoval = mirror
                    } label: {
                        copyContent(mirror, isPrimary: false, isServing: serving == mirror)
                    }
                }
            } header: {
                Text("Copies")
            } footer: {
                Text(mirrors.isEmpty
                     ? "No mirrors yet. Add one to keep playing from another copy when this one can't be reached."
                     : "Select a mirror to stop using it. Copies missing some files are fine: those files play from a copy that has them.")
                    .textCase(nil)
            }
            .id(healthTick)

            if !others.isEmpty {
                Section {
                    ForEach(others) { other in
                        Button {
                            pendingMerge = other
                        } label: {
                            HStack(spacing: 18) {
                                Image(systemName: "arrow.triangle.merge")
                                    .foregroundStyle(.tint)
                                Text(other.title)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                Spacer()
                            }
                        }
                    }
                } header: {
                    Text("Use a Linked Folder as a Mirror")
                } footer: {
                    Text("If another linked folder holds the same files, make it a mirror of this one and its items stop showing twice.")
                        .textCase(nil)
                }
            }

            Section {
                Button(role: .destructive) {
                    confirmingUnlink = true
                } label: {
                    actionLabel("folder.badge.minus", "Unlink Folder")
                }
            }
        }
        .scrollClipDisabled()
        .padding(.horizontal, 30)
        .sheet(isPresented: $showingAddFlow) {
            TVAddMediaSourceFlow { remote, path in
                add(MediaMirrorRoot(remote: remote, path: path))
            }
        }
        .confirmationDialog(
            "Stop using this copy?",
            isPresented: Binding(get: { pendingRemoval != nil }, set: { if !$0 { pendingRemoval = nil } }),
            titleVisibility: .visible
        ) {
            Button("Remove Mirror", role: .destructive) {
                if let mirror = pendingRemoval {
                    MediaMirrorConfigStore.shared.removeMirror(
                        mirror, fromPrimaryRemote: folder.root.remote, path: folder.root.path, domain: domain)
                    onChanged()
                }
                pendingRemoval = nil
            }
            Button("Cancel", role: .cancel) { pendingRemoval = nil }
        } message: {
            Text("The files on it stay where they are.")
        }
        .confirmationDialog(
            "Make this folder a mirror?",
            isPresented: Binding(get: { pendingMerge != nil }, set: { if !$0 { pendingMerge = nil } }),
            titleVisibility: .visible
        ) {
            Button("Make Mirror") {
                if let other = pendingMerge { merge(other) }
                pendingMerge = nil
            }
            Button("Cancel", role: .cancel) { pendingMerge = nil }
        } message: {
            Text("It stops being a separate folder in the library. Favorites and other changes made to its copies don't carry over.")
        }
        .confirmationDialog("Unlink this folder?", isPresented: $confirmingUnlink, titleVisibility: .visible) {
            Button("Unlink Folder", role: .destructive) {
                onUnlink(folder)
                dismiss()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Its items leave the library on every device, and its mirrors are unlinked too. The files stay where they are.")
        }
        .onReceive(NotificationCenter.default.publisher(for: .mediaMirrorsDidChange)) { _ in
            config = MediaMirrorConfigStore.shared.current
        }
        .onReceive(NotificationCenter.default.publisher(for: .mediaMirrorEditRefused)) { _ in
            editRefused = true
        }
        .alert("Change Not Saved", isPresented: $editRefused) {
            Button("OK", role: .cancel) {}
        } message: {
            Text("iCloud isn't answering, so this mirror change wasn't saved. Try again in a moment.")
        }
        .onReceive(NotificationCenter.default.publisher(for: .mediaMirrorHealthDidChange)) { _ in
            healthTick &+= 1
        }
        .task {
            router.probeAll(force: false)
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                healthTick &+= 1
            }
        }
    }

    // MARK: Rows

    private func actionLabel(_ icon: String, _ title: LocalizedStringKey) -> some View {
        HStack(spacing: 18) {
            Image(systemName: icon)
                .foregroundStyle(.tint)
            Text(title)
            Spacer()
        }
    }

    /// The linked folder itself: not selectable (unlinking has its own row).
    private func copyRow(_ root: MediaMirrorRoot, isPrimary: Bool, isServing: Bool) -> some View {
        copyContent(root, isPrimary: isPrimary, isServing: isServing)
            .padding(.vertical, 8)
    }

    private func copyContent(_ root: MediaMirrorRoot, isPrimary: Bool, isServing: Bool) -> some View {
        let status = MediaMirrorEditing.status(router.health.snapshot(root.remote), isServing: isServing)
        return HStack(spacing: 18) {
            Image(systemName: isPrimary ? "folder.fill" : "square.on.square")
                .foregroundStyle(.tint)
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 10) {
                    Text(MediaMirrorEditing.displayName(root, remoteName: remoteDisplayName))
                        .lineLimit(1)
                        .truncationMode(.middle)
                    if isPrimary {
                        Text("Linked folder")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                Label(status.text, systemImage: Self.icon(status.kind))
                    .font(.caption)
                    .foregroundStyle(Self.color(status.kind))
            }
            Spacer()
            if !isPrimary {
                Image(systemName: "minus.circle")
                    .foregroundStyle(.secondary)
            }
        }
    }

    private static func icon(_ kind: MediaMirrorEditing.StatusKind) -> String {
        switch kind {
        case .reachable: return "checkmark.circle.fill"
        case .unreachable: return "xmark.circle.fill"
        case .checking: return "clock"
        case .unknown: return "questionmark.circle"
        }
    }

    private static func color(_ kind: MediaMirrorEditing.StatusKind) -> Color {
        switch kind {
        case .reachable: return .green
        case .unreachable: return .orange
        case .checking, .unknown: return .secondary
        }
    }

    private func remoteDisplayName(_ name: String) -> String {
        DeviceIdentifier.shared.removePrefix(from: name) ?? name
    }

    // MARK: Edits

    private func add(_ mirror: MediaMirrorRoot) {
        let folded = MediaMirrorEditing.addMirror(mirror, to: folder.root, linked: linked.map(\.root), domain: domain)
        // A refused edit saved no mirror, so the folder stays linked.
        if let folded, isMirror(folded), let row = linked.first(where: { $0.root == folded }) {
            onUnlink(row)
        }
        onChanged()
    }

    private func merge(_ other: TVMediaSourceRow) {
        MediaMirrorEditing.merge(other.root, into: folder.root, domain: domain)
        if isMirror(other.root) { onUnlink(other) }
        onChanged()
    }

    private func isMirror(_ root: MediaMirrorRoot) -> Bool {
        MediaMirrorConfigStore.shared.mirrors(
            primaryRemote: folder.root.remote, path: folder.root.path, domain: domain).contains(root)
    }
}

// MARK: - Two-step add flow (remote → folder)

struct TVAddMediaSourceFlow: View {
    let onAdd: (_ remote: String, _ path: String) -> Void

    @EnvironmentObject private var rcloneManager: RcloneManager
    @Environment(\.dismiss) private var dismiss
    @State private var selectedRemote: String?

    var body: some View {
        if let remote = selectedRemote {
            // Step 2: browse folders on the chosen remote. RemotePathSelector
            // already has a native tvOS body (focusable rows, drill-in,
            // "Select This Path"). Its Cancel clears isPresented → dismiss.
            RemotePathSelector(
                remote: remote,
                initialPath: "",
                isPresented: Binding(
                    get: { true },
                    set: { presented in if !presented { dismiss() } }
                )
            ) { path in
                onAdd(remote, path)
                dismiss()
            }
        } else {
            remoteList
        }
    }

    /// Step 1: pick a remote — only `displayRemotes` (hidden/internal and
    /// other-device bookmarks filtered out, matching the macOS picker).
    private var remoteList: some View {
        List {
            Section {
                Button {
                    dismiss()
                } label: {
                    HStack {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(.secondary)
                        Text("Cancel")
                        Spacer()
                    }
                }
            } header: {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Choose a Remote")
                        .font(.title3)
                        .bold()
                        .foregroundStyle(.primary)
                        .textCase(nil)
                    Text("Pick the cloud or drive holding your library, then choose the folder inside it.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .textCase(nil)
                }
                .padding(.top, 40)
                .padding(.bottom, 12)
            }

            if remoteNames.isEmpty {
                Section {
                    Text("No remotes configured yet. Add a remote in Enter Space on any device — it syncs here through iCloud.")
                        .foregroundStyle(.secondary)
                }
            } else {
                Section("Remotes") {
                    ForEach(remoteNames, id: \.self) { name in
                        Button {
                            selectedRemote = name
                        } label: {
                            HStack {
                                Image(systemName: "externaldrive.connected.to.line.below.fill")
                                    .foregroundStyle(.tint)
                                Text(displayName(name))
                                Spacer()
                                Image(systemName: "chevron.right")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                }
            }
        }
        .scrollClipDisabled()
        .padding(.horizontal, 30)
    }

    /// Remotes offered by the picker. `displayRemotes` filters config-hidden
    /// and internal remotes; on top of that, remotes HIDDEN ON THIS TV via
    /// the locked-remotes feature (TVHiddenRemotesUnlock — the iCloud-KVS
    /// per-device approval flow) must not appear unless this TV is currently
    /// unlocked. Same hidden-set union + unlock check the home grid uses
    /// (HomeView.refreshHiddenRemoteSetIfChanged / applyLockStateIfChanged),
    /// so the Theater and Photos folder pickers can never leak a locked
    /// remote's existence.
    private var remoteNames: [String] {
        let names = rcloneManager.displayRemotes.compactMap { $0.name }
        var hidden = FavoritesManager.shared.cachedTVHiddenRemotes
        hidden.formUnion(SharedData.hiddenRemoteNames)
        return TVMediaSourcesLogic.visibleRemoteNames(
            names,
            hidden: hidden,
            unlocked: TVHiddenRemotesUnlock.isUnlocked(deviceId: DeviceIdentifier.shared.id))
    }

    private func displayName(_ name: String) -> String {
        DeviceIdentifier.shared.removePrefix(from: name) ?? name
    }
}

// MARK: - Logic

/// Pure rules behind the manage / add sheets.
enum TVMediaSourcesLogic {
    /// Bullets plus the last four characters of the saved TMDB key; "" when
    /// no key is saved.
    static func maskedKey(_ key: String?) -> String {
        guard let key else { return "" }
        return "•••• " + String(key.suffix(4))
    }

    /// The Save button needs a non-blank draft (spaces and tabs only don't count).
    static func canSaveKey(draft: String) -> Bool {
        !draft.trimmingCharacters(in: .whitespaces).isEmpty
    }

    /// Remotes hidden on this TV never reach the folder pickers unless the TV
    /// is currently unlocked.
    static func visibleRemoteNames(_ names: [String], hidden: Set<String>, unlocked: Bool) -> [String] {
        guard !unlocked else { return names }
        guard !hidden.isEmpty else { return names }
        return names.filter { !hidden.contains($0) }
    }
}
