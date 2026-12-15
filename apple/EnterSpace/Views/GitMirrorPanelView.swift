//
//  GitMirrorPanelView.swift
//  EnterSpace
//
//  Mirror-aware panel that sits next to (or above) GitPanelView in the editor.
//  Drives three states off the editor's current target:
//    * remote file with NO existing mirror: "Set Up Local Mirror" button →
//      opens GitMirrorSheet.
//    * remote file with an existing mirror: "Open Local Mirror" button →
//      hands the local URL back to the caller via onOpenLocal.
//    * local file inside a mirror's localFolderURL: shows direction selector,
//      last-sync state, and Sync Up / Pull Down / BiSync buttons + the
//      auto-sync-on-save toggle (with risk copy).
//
//  This works on iOS too — even though git ops there throw via GitService, the
//  mirror copy/sync still works.
//

import SwiftUI
import os.log

#if !FILE_PROVIDER_EXTENSION

private let mirrorPanelLogger = os.Logger(subsystem: "com.blainemiller.ReSpace", category: "GitMirrorPanel")

struct GitMirrorPanelView: View {

    /// Target the editor currently has open. Drives all the modes below.
    let editorTarget: CodeEditorTarget?
    /// Called when the user wants the editor to switch to the local mirror.
    let onOpenLocal: (URL) -> Void

    @StateObject private var manager = GitMirrorManager.shared
    @State private var showingSetupSheet = false
    @State private var operationInFlight: String?
    @State private var operationError: String?

    var body: some View {
        // When there's nothing to render we want a true zero-height view so
        // the rounded background + padding don't paint an empty floating
        // rect at the top of the right sidebar. Switch on mode at the
        // outermost level instead of wrapping EmptyView in the styled
        // container.
        Group {
            switch mode {
            case .none:
                EmptyView()
            default:
                VStack(alignment: .leading, spacing: 8) {
                    switch mode {
                    case .remoteWithMirror(let mirror):
                        remoteWithMirrorBody(mirror)
                    case .remoteNoMirror(let remote, let folder):
                        remoteNoMirrorBody(remote: remote, folder: folder)
                    case .localInMirror(let mirror):
                        localInMirrorBody(mirror)
                    case .none:
                        EmptyView()
                    }
                }
                .padding(10)
                .background(panelBackground)
            }
        }
        .sheet(isPresented: $showingSetupSheet) {
            if case let .remoteNoMirror(remote, folder) = mode {
                GitMirrorSheet(
                    remoteName: remote,
                    remoteFolder: folder,
                    openingRemoteFilePath: editorTarget?.remotePath
                ) { _, localFileURL in
                    if let url = localFileURL {
                        onOpenLocal(url)
                    }
                }
            }
        }
    }

    // MARK: Modes

    private enum PanelMode {
        case remoteNoMirror(remote: String, folder: String)
        case remoteWithMirror(GitMirror)
        case localInMirror(GitMirror)
        case none
    }

    private var mode: PanelMode {
        guard let target = editorTarget else { return .none }
        if target.isRemote, let remote = target.remoteName, let path = target.remotePath {
            // Alias-to-local: only suppress the mirror prompt if the resolved
            // local folder ALREADY contains a git repo (then GitPanelView
            // handles it). If it doesn't, fall through to the normal mirror
            // prompt so the user can still iterate locally — even though
            // there's nothing to mirror in the rclone sense, exposing the
            // panel here is the right place to land "make this a git repo
            // locally" follow-ups.
            if let aliasRoot = DirectRcloneInterface.shared.localPathForAliasRemote(remote),
               aliasIsGitRepo(localRoot: aliasRoot) {
                return .none
            }
            let folder = parentFolder(of: path)
            if let m = manager.mirror(forRemote: remote, remoteFolder: folder) {
                return .remoteWithMirror(m)
            }
            return .remoteNoMirror(remote: remote, folder: folder)
        }
        if !target.isRemote, let url = target.fileURL,
           let m = manager.mirror(for: url) {
            return .localInMirror(m)
        }
        return .none
    }

    /// Walk up from the alias's local root looking for `.git`. We accept any
    /// ancestor — a file deep inside a repo is still "in the repo" even if
    /// the alias root is a subdirectory.
    private func aliasIsGitRepo(localRoot: String) -> Bool {
        var current = (localRoot as NSString).standardizingPath
        let fm = FileManager.default
        while !current.isEmpty && current != "/" {
            let dotGit = (current as NSString).appendingPathComponent(".git")
            if fm.fileExists(atPath: dotGit) { return true }
            let parent = (current as NSString).deletingLastPathComponent
            if parent == current { break }
            current = parent
        }
        return false
    }

    private func parentFolder(of remotePath: String) -> String {
        var p = remotePath
        while p.hasPrefix("/") { p.removeFirst() }
        let parent = (p as NSString).deletingLastPathComponent
        return parent
    }

    // MARK: Sub-views

    private func remoteNoMirrorBody(remote: String, folder: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            sectionHeader(icon: "externaldrive.connected.to.line.below", title: "Local Mirror")
            Text("\(remote):\(folder.isEmpty ? "/" : folder)")
                .font(.caption.monospaced())
                .lineLimit(2)
                .truncationMode(.middle)
                .foregroundColor(.secondary)
            Button {
                showingSetupSheet = true
            } label: {
                Label("Set Up Local Mirror", systemImage: "arrow.down.circle")
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.small)
            Text("Mirror this folder locally so git, fast edits, and offline work just work.")
                .font(.caption2)
                .foregroundColor(.secondary)
        }
    }

    private func remoteWithMirrorBody(_ mirror: GitMirror) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            sectionHeader(icon: "externaldrive.fill.badge.checkmark", title: "Local Mirror Available")
            Text(mirror.localFolderURL.path)
                .font(.caption.monospaced())
                .lineLimit(2)
                .truncationMode(.middle)
                .foregroundColor(.secondary)
            HStack {
                Button {
                    if let path = editorTarget?.remotePath {
                        let local = localURL(for: mirror, remotePath: path)
                        onOpenLocal(local)
                    } else {
                        onOpenLocal(mirror.localFolderURL)
                    }
                } label: {
                    Label("Open Local Mirror", systemImage: "arrow.right.circle")
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                Spacer()
            }
            HStack(spacing: 6) {
                Image(systemName: "arrow.left.arrow.right")
                Text(mirror.direction.displayName)
            }
            .font(.caption2)
            .foregroundColor(.secondary)
            if mirror.autoSyncOnSave {
                Label("Auto-sync on save", systemImage: "bolt.fill")
                    .font(.caption2)
                    .foregroundColor(.orange)
            }
            lastSyncLine(mirror)
        }
    }

    private func localInMirrorBody(_ mirror: GitMirror) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            sectionHeader(icon: "externaldrive.fill", title: "Mirror of \(mirror.remoteName):\(mirror.normalisedRemoteFolder.isEmpty ? "/" : mirror.normalisedRemoteFolder)")

            directionPicker(for: mirror)

            HStack(spacing: 6) {
                Button {
                    runOp("Pull Down") { try await GitMirrorManager.shared.pullDown(mirror) }
                } label: {
                    Label("Pull Down", systemImage: "arrow.down")
                }
                .help("rclone copy remote → local")

                if mirror.direction == .localToRemote {
                    Button {
                        runOp("Sync Up") { try await GitMirrorManager.shared.pushUp(mirror) }
                    } label: {
                        Label("Sync Up", systemImage: "arrow.up")
                    }
                    .help("rclone sync local → remote (destructive at remote)")
                }

                if mirror.direction == .bisync {
                    Button {
                        runOp("BiSync") { try await GitMirrorManager.shared.bisync(mirror, resync: false) }
                    } label: {
                        Label("BiSync", systemImage: "arrow.left.arrow.right")
                    }
                    .help("rclone bisync (two-way)")
                    Button {
                        runOp("BiSync resync") { try await GitMirrorManager.shared.bisync(mirror, resync: true) }
                    } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                    .help("Force --resync")
                }

                Spacer()
            }
            .buttonStyle(.bordered)
            .controlSize(.small)

            autoSyncToggle(for: mirror)
            lastSyncLine(mirror)
            if let operationInFlight {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.small)
                    Text("\(operationInFlight)…").font(.caption).foregroundColor(.secondary)
                }
            }
            if let operationError {
                Text(operationError)
                    .font(.caption)
                    .foregroundColor(.red)
                    .lineLimit(3)
            }
            removeButton(for: mirror)
        }
    }

    private func directionPicker(for mirror: GitMirror) -> some View {
        Picker("Direction", selection: Binding(
            get: { mirror.direction },
            set: { newValue in
                GitMirrorManager.shared.update(mirror) { $0.direction = newValue }
            }
        )) {
            ForEach(GitMirror.Direction.allCases, id: \.self) { d in
                Text(d.displayName).tag(d)
            }
        }
        .pickerStyle(.menu)
        .controlSize(.small)
    }

    private func autoSyncToggle(for mirror: GitMirror) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Toggle(isOn: Binding(
                get: { mirror.autoSyncOnSave },
                set: { newValue in
                    GitMirrorManager.shared.update(mirror) { $0.autoSyncOnSave = newValue }
                }
            )) {
                Text("Auto-sync on save").font(.caption)
            }
            if mirror.autoSyncOnSave {
                Text("Only enable if no other device is editing this remote — silent overwrite risk.")
                    .font(.caption2)
                    .foregroundColor(.orange)
            }
        }
    }

    private func lastSyncLine(_ mirror: GitMirror) -> some View {
        Group {
            if let date = mirror.lastSyncDate {
                let stamp = Self.dateFormatter.string(from: date)
                let status = mirror.lastSyncStatus ?? ""
                Text("Last sync: \(stamp) — \(status)")
                    .font(.caption2)
                    .foregroundColor(.secondary)
                    .lineLimit(2)
            } else {
                Text("No sync runs yet.")
                    .font(.caption2)
                    .foregroundColor(.secondary)
            }
        }
    }

    private func removeButton(for mirror: GitMirror) -> some View {
        HStack {
            Spacer()
            Button(role: .destructive) {
                GitMirrorManager.shared.remove(mirror)
            } label: {
                Label("Forget Mirror", systemImage: "trash")
                    .font(.caption2)
            }
            .buttonStyle(.borderless)
        }
    }

    private func sectionHeader(icon: String, title: String) -> some View {
        HStack(spacing: 6) {
            Image(systemName: icon)
            Text(title).font(.subheadline.weight(.semibold))
            Spacer()
        }
    }

    private var panelBackground: some View {
        RoundedRectangle(cornerRadius: 8, style: .continuous)
            .fill(Color.secondary.opacity(0.08))
    }

    // MARK: Helpers

    private func localURL(for mirror: GitMirror, remotePath: String) -> URL {
        var rel = remotePath
        while rel.hasPrefix("/") { rel.removeFirst() }
        let folderPrefix: String = {
            var s = mirror.normalisedRemoteFolder
            if !s.isEmpty { s += "/" }
            return s
        }()
        if !folderPrefix.isEmpty, rel.hasPrefix(folderPrefix) {
            rel = String(rel.dropFirst(folderPrefix.count))
        }
        return mirror.localFolderURL.appendingPathComponent(rel)
    }

    private func runOp(_ label: String, _ block: @escaping () async throws -> Void) {
        operationInFlight = label
        operationError = nil
        Task {
            do {
                try await block()
                await MainActor.run { operationInFlight = nil }
            } catch {
                mirrorPanelLogger.error("\(LogRedaction.text(label), privacy: .public) failed: \(LogRedaction.text(error.localizedDescription), privacy: .public)")
                await MainActor.run {
                    operationInFlight = nil
                    operationError = error.localizedDescription
                }
            }
        }
    }

    private static let dateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateStyle = .short
        f.timeStyle = .short
        return f
    }()
}

#endif // !FILE_PROVIDER_EXTENSION
