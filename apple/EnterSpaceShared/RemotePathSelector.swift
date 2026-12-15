//
//  RemotePathSelector.swift
//  Enter Space
//
//  Shared view for selecting a path on a remote - uses RC server for fast listing
//

import SwiftUI

struct RemotePathSelector: View {
    let remote: String
    let initialPath: String
    @Binding var isPresented: Bool
    let onPathSelected: (String) -> Void
    /// Let the user pick a FILE, not just a folder.
    ///
    /// Off by default because every existing caller is choosing a sync
    /// endpoint or a media root, which are directories. It is on for filter
    /// rules — an include/exclude rule naming one file is the common case, and
    /// there was previously no way to express it except by typing the path —
    /// and for a single-file sync source.
    let allowsFiles: Bool
    /// Fires alongside `onPathSelected` with whether the chosen path is a
    /// directory. Separate closure rather than a wider `onPathSelected` so the
    /// six callers that don't care stay untouched.
    let onPathKindSelected: ((String, Bool) -> Void)?

    @State private var currentPath: URL
    @State private var files: [DirectRemoteFile] = []
    @State private var isLoading = false
    @State private var errorMessage: String?
    @State private var showingAlert = false
    @State private var retryCount = 0
    @State private var showingNewFolderDialog = false
    @State private var newFolderName = ""
    /// Re-entrancy guard. `loadFiles` is completion-handler driven, so a
    /// second call while one is in flight used to stack overlapping requests
    /// (the not-found root retry and the empty-list retry could both fire)
    /// and whichever returned last won — which read as a hang.
    @State private var isLoadInFlight = false

    init(
        remote: String,
        initialPath: String,
        isPresented: Binding<Bool>,
        allowsFiles: Bool = false,
        onPathKindSelected: ((String, Bool) -> Void)? = nil,
        onPathSelected: @escaping (String) -> Void
    ) {
        self.remote = remote
        self.initialPath = initialPath
        self._isPresented = isPresented
        self.allowsFiles = allowsFiles
        self.onPathKindSelected = onPathKindSelected
        self.onPathSelected = onPathSelected

        self._currentPath = State(initialValue: RemotePathLogic.startURL(initialPath: initialPath))
    }

    var body: some View {
#if os(tvOS)
        tvBody
#else
        NavigationStack {
            mainContent
            .navigationTitle("Select \(DeviceIdentifier.shared.removePrefix(from: remote) ?? remote) Path")
#if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    Button("Cancel") {
                        isPresented = false
                    }
                }
                ToolbarItem(placement: .navigationBarTrailing) {
                    HStack {
                        Button(action: {
                            showingNewFolderDialog = true
                        }) {
                            Image(systemName: "folder.badge.plus")
                        }
                        if currentPath.path != "/" {
                            Button(action: {
                                navigateUp()
                            }) {
                                Image(systemName: "arrow.up")
                            }
                        }
                        Button("Select") {
                            select(normalizedPath, isDirectory: true)
                        }
                    }
                }
            }
#else
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") {
                        isPresented = false
                    }
                }
                ToolbarItem(placement: .primaryAction) {
                    HStack {
                        Button(action: {
                            showingNewFolderDialog = true
                        }) {
                            Image(systemName: "folder.badge.plus")
                        }
                        if currentPath.path != "/" {
                            Button(action: {
                                navigateUp()
                            }) {
                                Image(systemName: "arrow.up")
                            }
                        }
                        Button("Select") {
                            select(normalizedPath, isDirectory: true)
                        }
                    }
                }
            }
#endif
            .alert("Error", isPresented: $showingAlert) {
                Button("OK") {}
            } message: {
                Text(errorMessage ?? "Unknown error")
            }
            .alert("New Folder", isPresented: $showingNewFolderDialog) {
                TextField("Folder Name", text: $newFolderName)
                Button("Create") {
                    createFolder()
                }
                Button("Cancel", role: .cancel) {
                    newFolderName = ""
                }
            } message: {
                Text("Enter a name for the new folder")
            }
            .onAppear {
                if !initialPath.isEmpty && initialPath != "/" {
                    print("[RemotePathSelector] Loading files for path: \(currentPath.path)")
                } else {
                    print("[RemotePathSelector] Loading files for root path")
                }
                loadFiles()
            }
        }
#endif
    }

#if os(tvOS)
    /// tvOS body. The List MUST be the root view of the sheet — wrapping
    /// it in a VStack with a header/HStack above it (which is what looks
    /// nice in a mockup) silently collapses the List to zero height in
    /// every sheet I've tested on tvOS 17/18. Header info goes inside the
    /// List as the first section's header so it scrolls with the content
    /// and the focus engine treats the whole thing as one focusable scope.
    ///
    /// Color choices for the action icons:
    ///   • Select / Up / folder rows use the accent color — the user
    ///     established indigo as the app's accent and wants consistency.
    ///   • Cancel uses `.secondary` (gray) instead of `.red` — tvOS focus
    ///     puts a near-white background under whatever row is focused,
    ///     and a `.red` xmark on white reads as pink/orange and clashes
    ///     visually. Shape (xmark.circle.fill + "Cancel" label) carries
    ///     the destructive intent without needing a loud color.
    ///   • Select uses `.accentColor` instead of `.green` for the same
    ///     reason: bright SwiftUI `.green` on the focus-highlight white
    ///     becomes neon and washes everything out.
    private var tvBody: some View {
        List {
            // Top section: title + path + actions (Select / Up / Cancel).
            // Always visible — the user never has to scroll past every
            // directory to commit a selection or back out.
            Section {
                Button {
                    select(normalizedPath, isDirectory: true)
                } label: {
                    HStack {
                        Image(systemName: "checkmark.circle.fill")
                            .foregroundStyle(.tint)
                        Text("Select This Path")
                        Spacer()
                    }
                }

                if currentPath.path != "/" {
                    Button {
                        navigateUp()
                    } label: {
                        HStack {
                            Image(systemName: "arrow.up.circle.fill")
                                .foregroundStyle(.tint)
                            Text("Up to Parent Folder")
                            Spacer()
                        }
                    }
                }

                Button {
                    isPresented = false
                } label: {
                    HStack {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(.secondary)
                        Text("Cancel")
                        Spacer()
                    }
                }
            } header: {
                // Top padding pushes the title away from the sheet's
                // rounded-corner edge so the bold remote name doesn't
                // sit ~6pt from the corner.
                VStack(alignment: .leading, spacing: 6) {
                    Text(DeviceIdentifier.shared.removePrefix(from: remote) ?? remote)
                        .font(.title3)
                        .bold()
                        .foregroundStyle(.primary)
                        .textCase(nil)
                    Text(currentPath.path.isEmpty ? "/" : currentPath.path)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .textCase(nil)
                }
                .padding(.top, 40)
                .padding(.bottom, 12)
            }

            if isLoading {
                Section {
                    HStack {
                        Spacer()
                        ProgressView("Loading folders…")
                        Spacer()
                    }
                    .padding(.vertical, 20)
                }
            } else if files.filter(\.isDirectory).isEmpty {
                Section {
                    HStack {
                        Spacer()
                        VStack(spacing: 12) {
                            Image(systemName: "folder.badge.questionmark")
                                .font(.system(size: 40))
                                .foregroundStyle(.secondary)
                            Text("No folders here")
                                .font(.headline)
                        }
                        Spacer()
                    }
                    .padding(.vertical, 20)

                    Button("Refresh") {
                        retryCount = 0
                        loadFiles()
                    }
                }
            } else {
                Section("Folders") {
                    ForEach(files.filter(\.isDirectory), id: \.path) { file in
                        Button {
                            currentPath = currentPath.appendingPathComponent(file.name)
                            retryCount = 0
                            loadFiles()
                        } label: {
                            HStack {
                                Image(systemName: "folder.fill")
                                    .foregroundStyle(.tint)
                                Text(file.name)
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
        // `.scrollClipDisabled()` + `.padding(.horizontal, 30)` is the
        // combination that keeps the focus highlight inside the
        // sheet's rounded corners without chopping its rounded ends.
        // See the matching comment in TVRemoteFormView.swift's
        // `TVRemotePickerSheetContent.body` for the full reasoning —
        // tldr: padding narrows the rows so the highlight fits inside
        // the sheet corners, and scrollClipDisabled lets the system
        // focus-lift overflow render beyond the List's bounds.
        .scrollClipDisabled()
        .padding(.horizontal, 30)
        .onAppear {
            if !initialPath.isEmpty && initialPath != "/" {
                print("[RemotePathSelector] Loading files for path: \(currentPath.path)")
            } else {
                print("[RemotePathSelector] Loading files for root path")
            }
            loadFiles()
        }
        .alert("Error", isPresented: $showingAlert) {
            Button("OK") {}
        } message: {
            Text(errorMessage ?? "Unknown error")
        }
    }
#endif

    @ViewBuilder
    private var mainContent: some View {
        VStack(spacing: 0) {
            HStack {
                Text("Current: \(currentPath.path)")
                    .font(.caption)
                    .foregroundColor(.secondary)
                Spacer()
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 12)

            Divider()
                .background(Color.secondary.opacity(0.3))

            if isLoading {
                Spacer()
                ProgressView("Loading...")
                Spacer()
            } else if files.isEmpty {
                Spacer()
                VStack(spacing: 12) {
                    Image(systemName: "folder.badge.questionmark")
                        .font(.system(size: 40))
                        .foregroundColor(.secondary)
                    Text("No files found")
                        .font(.headline)
                    Button("Refresh") {
                        retryCount = 0
                        loadFiles()
                    }
                    .buttonStyle(.borderedProminent)
                }
                Spacer()
            } else {
                fileListView
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    @ViewBuilder
    private var fileListView: some View {
        ScrollView {
            LazyVStack(spacing: 0) {
                ForEach(files, id: \.path) { file in
                    VStack(spacing: 0) {
                        HStack {
                            Image(systemName: file.isDirectory ? "folder" : "doc")
                                .foregroundColor(file.isDirectory ? .accentColor : .secondary)
                            Text(file.name)
                            Spacer()
                            if file.isDirectory {
                                Image(systemName: "chevron.right")
                                    .font(.caption)
                                    .foregroundColor(.secondary)
                            }
                        }
                        .padding(.horizontal, 20)
                        .padding(.vertical, 12)
                        .contentShape(Rectangle())
                        .onTapGesture {
                            if file.isDirectory {
                                currentPath = currentPath.appendingPathComponent(file.name)
                                retryCount = 0
                                loadFiles()
                            } else if allowsFiles {
                                // A file tap IS the selection — there is nothing
                                // to descend into, so making the user tap the
                                // row and then "Select" would only be a way to
                                // select the wrong thing.
                                select(RemotePathLogic.pickedFilePath(current: currentPath, name: file.name), isDirectory: false)
                            }
                        }

                        Divider()
                            .padding(.leading, 20)
                    }
                }
            }
        }
    }

    /// Hand a selection back and dismiss. One place, so the kind callback can
    /// never be forgotten on a new selection site.
    private func select(_ path: String, isDirectory: Bool) {
        onPathSelected(path)
        onPathKindSelected?(path, isDirectory)
        isPresented = false
    }

    private func navigateUp() {
        currentPath = RemotePathLogic.parent(of: currentPath)
        retryCount = 0
        loadFiles()
    }

    /// Normalize path for API - remove leading slashes for cloud remotes
    private var normalizedPath: String {
        RemotePathLogic.apiPath(currentPath)
    }

    private func loadFiles() {
        guard !isLoadInFlight else { return }
        isLoadInFlight = true
        isLoading = true

        // Try RC server first (fast, cached connections), fall back to
        // DirectRcloneInterface for the File Provider Extension on iOS
        // where the RC server may not be reachable.
        let jsonBody: [String: Any] = ["fs": "\(remote):", "remote": normalizedPath]
        let jsonData = try? JSONSerialization.data(withJSONObject: jsonBody)

        Rclone.getInstance().request(queryString: "operations/list", jsonData: jsonData, timeout: 120, decodeAs: RemoteFiles.self) { (decoded, error) in
            DispatchQueue.main.async {
                // This request is done — release the guard before any path
                // below re-enters loadFiles (root retry / empty-list retry).
                self.isLoadInFlight = false
                if let decoded = decoded {
                    self.handleLoadedFiles(decoded.list.map { file in
                        DirectRemoteFile(
                            path: file.path,
                            name: file.name,
                            size: file.size,
                            modTime: file.modTime,
                            isDirectory: file.isDir,
                            mimeType: file.mimeType
                        )
                    })
                    return
                }

                // Distinguish server-unreachable (fall back to DirectRclone)
                // from real backend errors like "directory not found" (show
                // to user — falling back would just trigger config writes
                // for the same bad path). NSFileProviderErrorDomain isn't
                // available on tvOS, so we match by domain string.
                let nsError = error as NSError?
                let isServerUnreachable = (nsError?.domain ?? "").contains("NSFileProvider")
                if isServerUnreachable {
                    print("[RemotePathSelector] RC server unavailable, falling back to DirectRcloneInterface")
                    self.loadFilesDirectFallback()
                    return
                }

                // Real backend error. If the user's saved path doesn't
                // exist (folder was renamed/deleted), retry once at root
                // so they're not stuck in a useless error loop.
                let msg = error?.localizedDescription ?? "Unknown error"
                let isNotFound = RemotePathLogic.isNotFound(message: msg)
                if isNotFound && self.currentPath.path != "/" {
                    print("[RemotePathSelector] Path '\(self.currentPath.path)' not found — retrying at root")
                    self.currentPath = URL(string: "/")!
                    self.retryCount = 0
                    self.loadFiles()
                    return
                }

                self.errorMessage = msg
                self.showingAlert = true
                self.isLoading = false
            }
        }
    }

    private func loadFilesDirectFallback() {
        isLoadInFlight = true
        DirectRcloneInterface.shared.listFiles(remote: remote, path: normalizedPath) { result in
            DispatchQueue.main.async {
                self.isLoadInFlight = false
                switch result {
                case .success(let loadedFiles):
                    self.handleLoadedFiles(loadedFiles)
                case .failure(let error):
                    self.errorMessage = error.localizedDescription
                    self.showingAlert = true
                    self.isLoading = false
                }
            }
        }
    }

    private func handleLoadedFiles(_ loadedFiles: [DirectRemoteFile]) {
        self.files = RemotePathLogic.visibleEntries(loadedFiles)

        // An empty listing is a LEGITIMATE result (a genuinely empty folder),
        // so always drop the spinner and render it. The retry below still
        // covers the transient case where the backend answers empty before
        // it's warm — it just refreshes underneath instead of holding the
        // spinner up for 1.5s and making every empty folder look hung.
        self.isLoading = false

        if self.files.isEmpty && self.retryCount < 2 {
            self.retryCount += 1
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                print("[RemotePathSelector] File list empty, retrying... (attempt \(self.retryCount + 1)/3)")
                self.loadFiles()
            }
        }
    }

    private func createFolder() {
        guard !newFolderName.isEmpty else { return }

        isLoading = true
        let folderPath = RemotePathLogic.childPath(of: normalizedPath, named: newFolderName)

        // Use RemoteFiles.mkdir via RC API — it calls operations/mkdir then uploads a .dir
        // placeholder via operations/copyfile (local→remote, known-size single PUT).
        // DirectRcloneInterface.writeFileStream was tried but always uses S3 streaming
        // multipart which hangs on small files.
        // URL(string:) with percent-encoding keeps the path as-is (no app-bundle expansion).
        guard let encoded = folderPath.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed),
              let folderURL = URL(string: encoded) else {
            self.isLoading = false
            return
        }

        RemoteFiles.mkdir(remote: remote, path: folderURL) { error in
            DispatchQueue.main.async {
                self.newFolderName = ""
                if let error = error {
                    self.errorMessage = String(localized: "Failed to create folder: \(error.localizedDescription)")
                    self.showingAlert = true
                    self.isLoading = false
                } else {
                    self.retryCount = 0
                    self.loadFiles()
                }
            }
        }
    }
}

/// Path rules for the remote folder picker, free of view state.
enum RemotePathLogic {
    /// Where the picker opens: the saved path, made absolute, or the root.
    static func startURL(initialPath: String) -> URL {
        let pathToUse = initialPath.isEmpty ? "/" : initialPath
        let normalized = pathToUse.hasPrefix("/") ? pathToUse : "/\(pathToUse)"
        return URL(string: normalized) ?? URL(string: "/")!
    }

    /// The path as the rclone API wants it: no leading slashes.
    static func apiPath(_ url: URL) -> String {
        var path = url.path
        while path.hasPrefix("/") { path = String(path.dropFirst()) }
        return path
    }

    /// The folder one level up; never an empty path.
    static func parent(of url: URL) -> URL {
        let up = url.deletingLastPathComponent()
        return up.path.isEmpty ? URL(string: "/")! : up
    }

    /// API path of a file picked inside `current`.
    static func pickedFilePath(current: URL, name: String) -> String {
        apiPath(current.appendingPathComponent(name))
    }

    /// API path of a new folder created inside `parentPath` (already without
    /// leading slashes).
    static func childPath(of parentPath: String, named name: String) -> String {
        parentPath.isEmpty ? name : "\(parentPath)/\(name)"
    }

    /// Listing rows to show: versioning and lock bookkeeping files are hidden.
    static func visibleEntries(_ files: [DirectRemoteFile]) -> [DirectRemoteFile] {
        files.filter { file in
            if file.name.hasPrefix(".") && file.name.hasSuffix("-versioning") { return false }
            if file.name.hasSuffix(".lock") { return false }
            if file.name == ".rclone.lock" || file.name.hasPrefix(".rclone") && file.name.hasSuffix(".lock") { return false }
            return true
        }
    }

    /// A backend "directory not found" style error (the saved folder is gone).
    static func isNotFound(message: String) -> Bool {
        message.lowercased().contains("not found")
    }
}
