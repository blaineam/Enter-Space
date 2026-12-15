//
//  MediaMirrorsSheet.swift
//  Enter Space
//
//  Manage mirrors for Photos or Theater folders: every linked folder with
//  its copies, each copy's live reachability and speed, and which one is
//  serving right now. Add a mirror from any remote, remove one, or turn a
//  folder that was linked separately (and so showed every item twice) into
//  a mirror of another.
//

#if !os(tvOS)

import SwiftUI

/// A linked library folder, as the sheet needs it.
struct MediaMirrorSourceRow: Identifiable, Equatable {
    var remote: String
    var path: String
    var displayName: String
    var id: String { MediaMirrorRoot(remote: remote, path: path).id }
    var root: MediaMirrorRoot { MediaMirrorRoot(remote: remote, path: path) }
}

struct MediaMirrorsSheet: View {
    let domain: MediaMirrorDomain
    let sources: [MediaMirrorSourceRow]
    /// Unlink a library folder (it has just become a mirror of another).
    var onUnlinkSource: (MediaMirrorSourceRow) -> Void
    /// Mirrors changed — the caller rescans so the merged view updates.
    var onChanged: () -> Void

    @EnvironmentObject private var rcloneManager: RcloneManager
    @Environment(\.dismiss) private var dismiss

    @State private var config = MediaMirrorConfigStore.shared.current
    @State private var healthTick = 0
    @State private var addTarget: AddTarget?
    @State private var pathPickerTarget: PathPickerTarget?

    private struct AddTarget: Identifiable {
        let id = UUID()
        let source: MediaMirrorSourceRow
    }

    private struct PathPickerTarget: Identifiable {
        let id = UUID()
        let source: MediaMirrorSourceRow
        let remote: String
    }

    private var router: MediaMirrorRouter { .shared }

    var body: some View {
        NavigationStack {
            List {
                if sources.isEmpty {
                    Text("Add a folder first — mirrors are extra copies of a linked folder.")
                        .foregroundStyle(.secondary)
                }
                ForEach(sources) { source in
                    sourceSection(source)
                }
                Section {
                    EmptyView()
                } footer: {
                    Text("A mirror is another copy of the same folder — on your NAS, an external drive, or a cloud. Everything shows once, and each photo or video opens from the fastest copy you can reach right now. Leave home mid-movie and playback carries on from the cloud copy. Mirrors that are missing some files are fine: those files come from a copy that has them.")
                }
            }
            .navigationTitle(domain == .photos ? "Photos Mirrors" : "Theater Mirrors")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
                ToolbarItem(placement: .automatic) {
                    Button {
                        router.probeAll(force: true)
                    } label: {
                        Label("Check Speeds", systemImage: "speedometer")
                    }
                    .help("Measure every copy again")
                }
            }
            .sheet(item: $addTarget) { target in
                MediaMirrorRemotePicker(source: target.source) { remote in
                    let source = target.source
                    addTarget = nil
                    // Present the folder browser after the remote list closes.
                    DispatchQueue.main.async {
                        pathPickerTarget = PathPickerTarget(source: source, remote: remote)
                    }
                }
                .environmentObject(rcloneManager)
            }
            .sheet(item: $pathPickerTarget) { target in
                RemotePathSelector(
                    remote: target.remote,
                    initialPath: target.source.path,
                    isPresented: Binding(
                        get: { pathPickerTarget != nil },
                        set: { if !$0 { pathPickerTarget = nil } }
                    )
                ) { path in
                    addMirror(MediaMirrorRoot(remote: target.remote, path: path), to: target.source)
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: .mediaMirrorsDidChange)) { _ in
                config = MediaMirrorConfigStore.shared.current
            }
            .onReceive(NotificationCenter.default.publisher(for: .mediaMirrorHealthDidChange)) { _ in
                healthTick &+= 1
            }
            .task {
                router.probeAll(force: false)
                // Re-render while probes are in flight.
                while !Task.isCancelled {
                    try? await Task.sleep(nanoseconds: 2_000_000_000)
                    healthTick &+= 1
                }
            }
        }
        .frame(minWidth: 480, minHeight: 420)
    }

    // MARK: - Sections

    @ViewBuilder
    private func sourceSection(_ source: MediaMirrorSourceRow) -> some View {
        let mirrors = config.groups(for: domain).first { $0.primary == source.root }?.mirrors ?? []
        let roots = [source.root] + mirrors
        let serving = servingRoot(for: roots)
        Section {
            ForEach(roots) { root in
                rootRow(root, isPrimary: root == source.root,
                        isServing: mirrors.isEmpty ? false : root == serving,
                        source: source)
            }
            Menu {
                Button {
                    addTarget = AddTarget(source: source)
                } label: {
                    Label("Choose a Folder…", systemImage: "folder.badge.plus")
                }
                let others = sources.filter { $0.id != source.id }
                if !others.isEmpty {
                    Section("Use a linked folder") {
                        ForEach(others) { other in
                            Button {
                                convert(other, intoMirrorOf: source)
                            } label: {
                                Label(other.displayName, systemImage: "arrow.triangle.merge")
                            }
                        }
                    }
                }
            } label: {
                Label("Add Mirror", systemImage: "plus.circle")
            }
            .menuIndicator(.hidden)
        } header: {
            Text(source.displayName)
        }
    }

    private func rootRow(_ root: MediaMirrorRoot, isPrimary: Bool, isServing: Bool,
                         source: MediaMirrorSourceRow) -> some View {
        let health = router.health.snapshot(root.remote)
        return HStack(spacing: 12) {
            Image(systemName: isPrimary ? "folder.fill" : "square.on.square")
                .foregroundStyle(.tint)
                .frame(width: 22)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(remoteDisplayName(root.remote) + (root.path.isEmpty ? "" : "/\(root.path)"))
                        .font(.subheadline.weight(.medium))
                        .lineLimit(1)
                        .truncationMode(.middle)
                    if isPrimary {
                        Text("Linked folder")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }
                statusText(health, isServing: isServing)
            }
            Spacer()
            if !isPrimary {
                Button(role: .destructive) {
                    MediaMirrorConfigStore.shared.removeMirror(
                        root, fromPrimaryRemote: source.remote, path: source.path, domain: domain)
                    onChanged()
                } label: {
                    Image(systemName: "minus.circle")
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
                .help("Stop using this copy")
                .accessibilityLabel("Remove mirror")
            }
        }
        .padding(.vertical, 2)
        .id("\(root.id)-\(healthTick)")
    }

    @ViewBuilder
    private func statusText(_ health: MediaMirrorHealthSnapshot, isServing: Bool) -> some View {
        let serving = isServing ? " · In use" : ""
        switch health.state {
        case .reachable(let latency):
            Label("Reachable · \(Self.format(latency))\(serving)", systemImage: "checkmark.circle.fill")
                .font(.caption)
                .foregroundStyle(.green)
                .labelStyle(.titleAndIcon)
        case .unreachable:
            Label("Not reachable from here\(serving)", systemImage: "xmark.circle.fill")
                .font(.caption)
                .foregroundStyle(.orange)
        case .checking:
            Label("Checking…", systemImage: "clock")
                .font(.caption)
                .foregroundStyle(.secondary)
        case .unknown:
            Label("Not checked yet\(serving)", systemImage: "questionmark.circle")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private static func format(_ latency: TimeInterval) -> String {
        latency < 1 ? "\(Int((latency * 1000).rounded())) ms" : String(format: "%.1f s", latency)
    }

    private func servingRoot(for roots: [MediaMirrorRoot]) -> MediaMirrorRoot? {
        let order = router.health.rank(roots.map(\.remote))
        return order.first.map { roots[$0] }
    }

    private func remoteDisplayName(_ name: String) -> String {
        rcloneManager.displayRemotes.first { $0.name == name }?.displayName ?? name
    }

    // MARK: - Edits

    private func addMirror(_ mirror: MediaMirrorRoot, to source: MediaMirrorSourceRow) {
        // The folder may also be linked separately (the old way of keeping
        // two copies) — fold it in, or every item would still show twice.
        if let duplicate = sources.first(where: { $0.root == mirror }), duplicate.id != source.id {
            convert(duplicate, intoMirrorOf: source)
            return
        }
        MediaMirrorConfigStore.shared.addMirror(mirror, toPrimaryRemote: source.remote,
                                                path: source.path, domain: domain)
        onChanged()
    }

    /// `other` (a separately linked folder) becomes a mirror of `target`,
    /// bringing any mirrors of its own along.
    private func convert(_ other: MediaMirrorSourceRow, intoMirrorOf target: MediaMirrorSourceRow) {
        let store = MediaMirrorConfigStore.shared
        let carried = store.mirrors(primaryRemote: other.remote, path: other.path, domain: domain)
        for root in [other.root] + carried {
            store.addMirror(root, toPrimaryRemote: target.remote, path: target.path, domain: domain)
        }
        onUnlinkSource(other)
        onChanged()
    }
}

// MARK: - Remote picker

/// Step one of adding a mirror: which remote holds the copy.
private struct MediaMirrorRemotePicker: View {
    let source: MediaMirrorSourceRow
    var onPick: (String) -> Void

    @EnvironmentObject private var rcloneManager: RcloneManager
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                Section {
                    ForEach(rcloneManager.displayRemotes.compactMap(\.name), id: \.self) { name in
                        Button {
                            onPick(name)
                        } label: {
                            HStack(spacing: 12) {
                                Image(systemName: "externaldrive.connected.to.line.below.fill")
                                    .font(.title3)
                                    .foregroundStyle(.tint)
                                    .frame(width: 28)
                                Text(rcloneManager.displayRemotes.first { $0.name == name }?.displayName ?? name)
                                    .font(.body.weight(.medium))
                                Spacer()
                                Image(systemName: "chevron.right").foregroundStyle(.tertiary)
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                } header: {
                    Text("Where is the copy of \(source.displayName)?")
                } footer: {
                    Text("Pick the remote, then the folder that holds the same files.")
                }
            }
            .navigationTitle("Add Mirror")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
            }
        }
        .frame(minWidth: 440, minHeight: 380)
    }
}

#endif
