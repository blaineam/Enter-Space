//
//  LocationPathPicker.swift
//  Enter Space
//
//  Reusable component for selecting a location (local, external volume, or remote)
//  and browsing/entering a path within that location.
//

import SwiftUI
import UniformTypeIdentifiers
#if os(macOS)
import AppKit
#elseif os(iOS)
import UIKit
#endif

/// The type of location for path selection
enum LocationType: Hashable {
    case local
    case externalVolume(path: String)
    case remote(name: String)

    var id: String {
        switch self {
        case .local: return "local"
        case .externalVolume(let path): return "volume-\(path)"
        case .remote(let name): return "remote-\(name)"
        }
    }

    var isRemote: Bool {
        if case .remote = self { return true }
        return false
    }

    var remoteName: String? {
        if case .remote(let name) = self { return name }
        return nil
    }

    var volumePath: String? {
        if case .externalVolume(let path) = self { return path }
        return nil
    }
}

/// A reusable component for selecting a location and path
/// Can be used in scheduled sync forms, remote config, etc.
struct LocationPathPicker: View {
    /// Typealias for external access to LocationType
    typealias LocationTypeAlias = LocationType
    let label: String
    @Binding var locationType: LocationType
    @Binding var path: String
    @Binding var remoteName: String?
    @Binding var volumePath: String?

    let remotes: [Remote]
    let volumes: [ExternalVolume]
    let showLocationPicker: Bool
    let onBookmarkCreated: ((URL, Bool) -> Void)?
    /// Allow a FILE to be chosen, not only a folder.
    ///
    /// Every browse button in this app used to be folder-only, which made two
    /// things unexpressible: a filter rule naming a single file, and a sync
    /// whose source IS a single file. Both are now on, and both need to know
    /// which kind came back — hence `onPathPicked`.
    let allowsFiles: Bool
    /// Fires after any successful pick with the chosen path and whether it is a
    /// directory. Called AFTER `path` has been written, so a caller that wants
    /// to store something other than the raw path (a filter pattern, say) can
    /// overwrite it here.
    let onPathPicked: ((String, Bool) -> Void)?

    @State private var showingRemoteBrowser = false
    @State private var showingVolumeBrowser = false
    @State private var showingLocalPicker = false
    @FocusState private var isPathFieldFocused: Bool

    /// Initialize with full control over location and path
    init(
        label: String,
        locationType: Binding<LocationType>,
        path: Binding<String>,
        remoteName: Binding<String?>,
        volumePath: Binding<String?>,
        remotes: [Remote],
        volumes: [ExternalVolume] = [],
        showLocationPicker: Bool = true,
        allowsFiles: Bool = false,
        onBookmarkCreated: ((URL, Bool) -> Void)? = nil,
        onPathPicked: ((String, Bool) -> Void)? = nil
    ) {
        self.label = label
        self._locationType = locationType
        self._path = path
        self._remoteName = remoteName
        self._volumePath = volumePath
        self.remotes = remotes
        self.volumes = volumes
        self.showLocationPicker = showLocationPicker
        self.allowsFiles = allowsFiles
        self.onBookmarkCreated = onBookmarkCreated
        self.onPathPicked = onPathPicked
    }

    var body: some View {
        // When there's no label and no location picker, return just the path field
        // This avoids VStack spacing issues when used inline in filter rows
        Group {
            if label.isEmpty && !showLocationPicker {
                pathFieldView
            } else {
                VStack(alignment: .leading, spacing: 8) {
                    if !label.isEmpty {
                        Text(label)
                            .font(.headline)
                            .foregroundColor(.primary)
                    }

                    if showLocationPicker {
                        locationPickerView
                    }

                    pathFieldView
                }
            }
        }
        .sheet(isPresented: $showingRemoteBrowser) {
            if let remote = remoteName {
                RemotePathSelector(
                    remote: remote,
                    initialPath: path,
                    isPresented: $showingRemoteBrowser,
                    allowsFiles: allowsFiles,
                    onPathKindSelected: { selectedPath, isDirectory in
                        onPathPicked?(selectedPath, isDirectory)
                    }
                ) { selectedPath in
                    path = selectedPath
                }
                #if os(iOS)
                .presentationDetents([.large])
                #endif
            }
        }
        #if os(macOS)
        .onChange(of: showingVolumeBrowser) { _, showing in
            if showing {
                showingVolumeBrowser = false
                let initialPath = path.isEmpty ? volumePath : path
                ExternalVolumePicker.selectFolder(initialPath: initialPath) { selectedURL in
                    if let url = selectedURL {
                        path = url.path
                        onBookmarkCreated?(url, true)
                        onPathPicked?(url.path, true)
                    }
                }
            }
        }
        .onChange(of: showingLocalPicker) { _, showing in
            if showing {
                showingLocalPicker = false
                // Dispatch to next run loop to avoid blocking sheet
                DispatchQueue.main.async {
                    let panel = NSOpenPanel()
                    panel.canChooseFiles = allowsFiles
                    panel.canChooseDirectories = true
                    panel.allowsMultipleSelection = false
                    panel.canCreateDirectories = true
                    panel.message = allowsFiles
                        ? String(localized: "Select a file or folder")
                        : String(localized: "Select destination folder")
                    panel.prompt = "Select"
                    if !path.isEmpty {
                        // `directoryURL` must be a DIRECTORY. When the field
                        // already holds a file (re-opening the picker on an
                        // existing pick) hand the panel its parent, or it opens
                        // at the default location instead.
                        let existing = URL(fileURLWithPath: path)
                        var isDirectory: ObjCBool = false
                        let exists = FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory)
                        panel.directoryURL = (exists && !isDirectory.boolValue)
                            ? existing.deletingLastPathComponent()
                            : existing
                    }
                    panel.begin { response in
                        if response == .OK, let url = panel.url {
                            // Start security-scoped access immediately - this stays valid until stopped
                            let _ = url.startAccessingSecurityScopedResource()
                            // Ask the URL, don't assume: with canChooseFiles on,
                            // "true" would mislabel every file the user picks and
                            // the caller would store the wrong kind.
                            let isDirectory = (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? true
                            DispatchQueue.main.async {
                                path = url.path
                                onBookmarkCreated?(url, isDirectory)
                                onPathPicked?(url.path, isDirectory)
                            }
                        }
                    }
                }
            }
        }
        #endif
    }

    // MARK: - Location Picker

    /// Filtered remotes matching the same criteria as main remotes view:
    /// - Excludes device-specific remotes that don't belong to this device
    /// - Excludes hidden remotes when developer mode is not active
    private var filteredRemotes: [Remote] {
        let isDeveloperModeActive = SharedData.previewModeEnabled
        let hiddenRemotes = SharedData.hiddenRemoteNames

        return remotes.filter { remote in
            guard let name = remote.name else { return false }

            // Filter out internal remotes
            if name.hasSuffix(".flash-previewer") { return false }
            if name.hasPrefix(".enter-space-serve-") { return false }

            // Filter out device-specific remotes that don't belong to this device
            if DeviceIdentifier.isDeviceSpecificRemote(name) {
                guard DeviceIdentifier.shared.belongsToThisDevice(name) else {
                    return false
                }
            }

            // Filter out hidden remotes unless developer mode is active
            if !isDeveloperModeActive && hiddenRemotes.contains(name) {
                return false
            }

            // Browsing inside the picker would open a locked remote.
            if ESLockdown.isLocked(name) { return false }

            return true
        }
    }

    private var locationPickerView: some View {
        Picker("Location", selection: Binding(
            get: { locationType },
            set: { newValue in
                locationType = newValue
                updateBindingsForLocationType(newValue)
            }
        )) {
            HStack(spacing: 8) {
                Image(systemName: "folder.fill")
                    .frame(width: 16, height: 16)
                Text("Local")
            }
            .tag(LocationType.local)

            if !volumes.isEmpty {
                Divider()
                ForEach(volumes) { volume in
                    HStack(spacing: 8) {
                        Image(systemName: "externaldrive.fill")
                            .frame(width: 16, height: 16)
                        Text(volume.displayName)
                    }
                    .tag(LocationType.externalVolume(path: volume.path))
                }
            }

            if !filteredRemotes.isEmpty {
                Divider()
                ForEach(filteredRemotes, id: \.name) { remote in
                    if let name = remote.name {
                        // Show human-readable name (strip device UUID prefix)
                        let rawDisplayName = remote.displayName.isEmpty ? name : remote.displayName
                        let displayName = DeviceIdentifier.displayName(for: rawDisplayName)
                        HStack(spacing: 8) {
                            ProviderIcon(providerType: remote.type, size: 16)
                                .frame(width: 16, height: 16)
                            Text(displayName)
                        }
                        .tag(LocationType.remote(name: name))
                    }
                }
            }
        }
    }

    // MARK: - Path Field

    private var pathFieldView: some View {
        HStack(alignment: .center) {
            // Path field
            #if os(iOS)
            TextField("", text: $path, prompt: Text("Path").foregroundColor(.secondary))
                .textFieldStyle(CapsuleInputStyle())
                .focused($isPathFieldFocused)
                .autocorrectionDisabled()
                .textInputAutocapitalization(.never)
            #else
            ZStack(alignment: .leading) {
                // Placeholder shown when text is empty
                if path.isEmpty {
                    Text("Path")
                        .foregroundColor(.secondary.opacity(0.6))
                        .padding(.horizontal, 12)
                }

                // Actual text field - no frame modifier to avoid cursor positioning issues in Form
                TextField("", text: $path)
                    .textFieldStyle(.plain)
                    .focused($isPathFieldFocused)
                    .autocorrectionDisabled()
                    .padding(.horizontal, 12)
                    .padding(.vertical, 10)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.primary.opacity(0.05))
            .clipShape(Capsule())
            .overlay(Capsule().stroke(Color.secondary.opacity(0.3), lineWidth: 0.5))
            #endif

            Button(action: {
                switch locationType {
                case .local:
                    showingLocalPicker = true
                case .externalVolume:
                    #if os(macOS)
                    showingVolumeBrowser = true
                    #else
                    showingLocalPicker = true  // On iOS, use same picker for external volumes
                    #endif
                case .remote:
                    showingRemoteBrowser = true
                }
            }) {
                Image(systemName: "folder")
                    .font(.body)
                    .foregroundColor(.accentColor)
                    .frame(width: ButtonStyleConstants.circleButtonSize, height: ButtonStyleConstants.circleButtonSize)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .glassEffect(.regular, in: .circle)
            // `Text`, not a `String` ternary: a ternary of two literals types as
            // `String`, which selects `help(_: StringProtocol)` and drops the
            // string out of localization entirely.
            .help(allowsFiles ? Text("Browse files and folders") : Text("Browse folders"))
        }
        .labelsHidden()
        #if os(iOS)
        .sheet(isPresented: $showingLocalPicker) {
            LocalFolderPickerView(allowsFiles: allowsFiles) { url in
                if let url = url {
                    let isDirectory = (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? true
                    path = url.path
                    onBookmarkCreated?(url, isDirectory)
                    onPathPicked?(url.path, isDirectory)
                }
            }
        }
        #endif
    }

    // MARK: - Helpers

    private func updateBindingsForLocationType(_ type: LocationType) {
        switch type {
        case .local:
            remoteName = nil
            volumePath = nil
        case .externalVolume(let volPath):
            remoteName = nil
            volumePath = volPath
        case .remote(let name):
            remoteName = name
            volumePath = nil
        }
        // Clear path when location type changes
        path = ""
    }
}


// MARK: - Preview

#if DEBUG
struct LocationPathPicker_Previews: PreviewProvider {
    static var previews: some View {
        Form {
            Section("Full Location Picker") {
                LocationPathPickerPreviewWrapper()
            }

            Section("Path Only (Location Locked)") {
                PathOnlyPickerPreviewWrapper()
            }
        }
        .padding()
    }
}

private struct LocationPathPickerPreviewWrapper: View {
    @State private var locationType: LocationType = .local
    @State private var path = ""
    @State private var remoteName: String? = nil
    @State private var volumePath: String? = nil

    var body: some View {
        LocationPathPicker(
            label: "Source",
            locationType: $locationType,
            path: $path,
            remoteName: $remoteName,
            volumePath: $volumePath,
            remotes: [],
            volumes: []
        )
    }
}

private struct PathOnlyPickerPreviewWrapper: View {
    @State private var path = ""

    var body: some View {
        LocationPathPicker(
            label: "Root Path",
            locationType: Binding.constant(LocationType.remote(name: "myremote")),
            path: $path,
            remoteName: Binding.constant("myremote"),
            volumePath: Binding<String?>.constant(nil),
            remotes: [],
            volumes: [],
            showLocationPicker: false
        )
    }
}
#endif

// MARK: - iOS Folder Picker

#if os(iOS)
struct LocalFolderPickerView: UIViewControllerRepresentable {
    /// Offer files as well as folders. `.item` rather than `.data` so the
    /// picker doesn't refuse package-like documents the user can clearly see.
    var allowsFiles: Bool = false
    let onFolderPicked: (URL?) -> Void

    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let types: [UTType] = allowsFiles ? [.folder, .item] : [.folder]
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: types)
        picker.allowsMultipleSelection = false
        picker.shouldShowFileExtensions = true
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ uiViewController: UIDocumentPickerViewController, context: Context) {}

    func makeCoordinator() -> Coordinator {
        return Coordinator(self)
    }

    class Coordinator: NSObject, UIDocumentPickerDelegate {
        let parent: LocalFolderPickerView

        init(_ parent: LocalFolderPickerView) {
            self.parent = parent
        }

        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
            parent.onFolderPicked(urls.first)
        }

        func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
            parent.onFolderPicked(nil)
        }
    }
}
#endif
