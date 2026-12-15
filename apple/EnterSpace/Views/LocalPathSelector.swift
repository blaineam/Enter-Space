//
//  LocalPathSelector.swift
//  Enter Space
//
//  Custom path browser for local and external volume paths
//

import SwiftUI
import UniformTypeIdentifiers

#if os(macOS)
import AppKit
#endif

struct LocalPathItem: Identifiable {
    let id: String
    let name: String
    let path: String
    let isDirectory: Bool

    init(url: URL, isDirectory: Bool) {
        self.id = url.path
        self.name = url.lastPathComponent
        self.path = url.path
        self.isDirectory = isDirectory
    }
}

struct LocalPathSelector: View {
    let volumePath: String?
    let initialPath: String
    @Binding var isPresented: Bool
    let onPathSelected: (String) -> Void

    @State private var currentPath: String
    @State private var files: [LocalPathItem] = []
    @State private var isLoading = false
    @State private var errorMessage: String?
    @State private var showingAlert = false
    @State private var showingNewFolderDialog = false
    @State private var newFolderName = ""

    init(volumePath: String?, initialPath: String, isPresented: Binding<Bool>, onPathSelected: @escaping (String) -> Void) {
        self.volumePath = volumePath
        self.initialPath = initialPath
        self._isPresented = isPresented
        self.onPathSelected = onPathSelected

        // If volumePath is provided, start from there, otherwise use initialPath
        let startPath = volumePath ?? (initialPath.isEmpty ? "/" : initialPath)
        self._currentPath = State(initialValue: startPath)
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                // Current path display
                HStack {
                    Text("Current: \(currentPath)")
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer()
                }
                .padding(.horizontal)
                .padding(.vertical, 8)

                if isLoading {
                    Spacer()
                    ProgressView("Loading...")
                    Spacer()
                } else if let error = errorMessage {
                    VStack(spacing: 12) {
                        Image(systemName: "exclamationmark.triangle")
                            .font(.system(size: 40))
                            .foregroundColor(.orange)
                        Text("Error accessing folder")
                            .font(.headline)
                        Text(error)
                            .font(.caption)
                            .foregroundColor(.secondary)
                            .multilineTextAlignment(.center)
                            .padding(.horizontal)
                        Button("Try Again") {
                            loadFiles()
                        }
                        .buttonStyle(.borderedProminent)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if files.isEmpty {
                    VStack(spacing: 12) {
                        Image(systemName: "folder.badge.questionmark")
                            .font(.system(size: 40))
                            .foregroundColor(.secondary)
                        Text("No files found")
                            .font(.headline)
                        Button("Refresh") {
                            loadFiles()
                        }
                        .buttonStyle(.borderedProminent)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    List {
                        ForEach(files) { file in
                            HStack {
                                Image(systemName: file.isDirectory ? "folder.fill" : "doc")
                                    .foregroundColor(file.isDirectory ? .blue : .secondary)
                                Text(file.name)
                                Spacer()
                            }
                            .contentShape(Rectangle())
                            .onTapGesture {
                                if file.isDirectory {
                                    currentPath = file.path
                                    loadFiles()
                                }
                            }
                        }
                    }
                    .listStyle(.plain)
                }
            }
            .navigationTitle(volumePath != nil ? "Select Path on Volume" : "Select Local Path")
#if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
#endif
            .toolbar {
#if os(iOS)
                ToolbarItem(placement: .navigationBarLeading) {
                    Button("Cancel") {
                        isPresented = false
                    }
                }
                ToolbarItem(placement: .navigationBarTrailing) {
                    HStack {
                        if canGoUp {
                            Button(action: goUp) {
                                Image(systemName: "arrow.up")
                            }
                        }
                        Button("Select") {
                            onPathSelected(currentPath)
                            isPresented = false
                        }
                    }
                }
#else
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") {
                        isPresented = false
                    }
                }
                ToolbarItem(placement: .primaryAction) {
                    HStack {
                        if canGoUp {
                            Button(action: goUp) {
                                Image(systemName: "arrow.up")
                            }
                        }
                        Button("Select") {
                            onPathSelected(currentPath)
                            isPresented = false
                        }
                    }
                }
#endif
            }
            .alert("Error", isPresented: $showingAlert) {
                Button("OK") {}
            } message: {
                Text(errorMessage ?? "Unknown error")
            }
            .onAppear {
                loadFiles()
            }
        }
    }

    private var canGoUp: Bool {
        LocalPathLogic.canGoUp(currentPath: currentPath, volumePath: volumePath)
    }

    private func goUp() {
        if let parent = LocalPathLogic.parent(of: currentPath, volumePath: volumePath) {
            currentPath = parent
            loadFiles()
        }
    }

    private func loadFiles() {
        isLoading = true
        errorMessage = nil

        print("📂 Loading files from: \(currentPath)")

        let url = URL(fileURLWithPath: currentPath)
        let fileManager = FileManager.default

        // IMPORTANT: TCC prompts must be triggered from the main thread!
        // First, check if this is an external volume and trigger access on main thread
        let isExternalVolume = currentPath.hasPrefix("/Volumes/")

        if isExternalVolume {
            print("🔐 Attempting to access external volume from main thread to trigger TCC prompt")
            // Make a synchronous access attempt on main thread to trigger TCC prompt
            do {
                _ = try fileManager.contentsOfDirectory(atPath: currentPath)
                print("🔐 ✅ External volume access granted")
            } catch {
                print("🔐 ❌ External volume access denied: \(error)")
            }
        }

        // Use a background thread for file system access
        DispatchQueue.global(qos: .userInitiated).async {
            do {
                // This will trigger the TCC "Removable Volumes" prompt if needed
                // when accessing files on external volumes
                let contents = try fileManager.contentsOfDirectory(
                    at: url,
                    includingPropertiesForKeys: [.isDirectoryKey],
                    options: [.skipsHiddenFiles, .skipsSubdirectoryDescendants]
                )

                var localFiles: [LocalPathItem] = []

                for fileURL in contents {
                    do {
                        let resourceValues = try fileURL.resourceValues(forKeys: [.isDirectoryKey])
                        let isDirectory = resourceValues.isDirectory ?? false

                        localFiles.append(LocalPathItem(url: fileURL, isDirectory: isDirectory))
                    } catch {
                        print("⚠️ Failed to get resource values for \(fileURL.path): \(error)")
                    }
                }

                // Sort directories first, then files, alphabetically
                localFiles = LocalPathLogic.sorted(localFiles)

                let currentPathCapture = currentPath
                DispatchQueue.main.async {
                    self.files = localFiles
                    self.isLoading = false
                    print("📂 Loaded \(localFiles.count) files from \(currentPathCapture)")
                }
            } catch let error as NSError {
                let currentPathCapture = currentPath
                DispatchQueue.main.async {
                    self.isLoading = false

                    // Provide user-friendly error messages
                    self.errorMessage = LocalPathLogic.message(for: error)

                    print("❌ Failed to load files from \(currentPathCapture): \(error)")
                    print("   Error domain: \(error.domain), code: \(error.code)")
                }
            }
        }
    }
}

/// Navigation and listing rules for the local path picker.
enum LocalPathLogic {
    /// Whether the up arrow shows: never above the volume root, never above "/".
    static func canGoUp(currentPath: String, volumePath: String?) -> Bool {
        if let volumePath {
            return currentPath != volumePath && currentPath != "/"
        }
        return currentPath != "/"
    }

    /// The folder the up arrow goes to, or nil when it must stay put.
    static func parent(of currentPath: String, volumePath: String?) -> String? {
        let parent = URL(fileURLWithPath: currentPath).deletingLastPathComponent().path
        if let volumePath {
            return (parent.hasPrefix(volumePath) || parent == volumePath) ? parent : nil
        }
        return parent.isEmpty ? nil : parent
    }

    /// Folders first, then files, each alphabetical ignoring case.
    static func sorted(_ items: [LocalPathItem]) -> [LocalPathItem] {
        items.sorted { lhs, rhs in
            if lhs.isDirectory != rhs.isDirectory { return lhs.isDirectory }
            return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
        }
    }

    /// A listing failure in words the user can act on.
    static func message(for error: NSError) -> String {
        if error.domain == NSCocoaErrorDomain && error.code == 257 {
            // Operation not permitted - likely needs TCC permission
            return String(localized: "Permission denied. Please grant access to removable volumes in System Settings > Privacy & Security.")
        }
        return error.localizedDescription
    }
}

#Preview {
    LocalPathSelector(
        volumePath: "/Volumes/USB",
        initialPath: "/Volumes/USB",
        isPresented: .constant(true)
    ) { path in
        print("Selected: \(path)")
    }
}
