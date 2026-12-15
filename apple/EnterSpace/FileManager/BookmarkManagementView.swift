//
//  BookmarkManagementView.swift
//  Enter Space
//
//  Created by Claude on 8/24/25.
//

import SwiftUI
import UniformTypeIdentifiers

#if os(macOS)
import AppKit
#endif

struct BookmarkManagementView: View {
    @StateObject private var bookmarkManager = BookmarkManager.shared
    @State private var showingFolderPicker = false
    @State private var showingRenameAlert = false
    @State private var bookmarkToRename: FolderBookmark?
    @State private var newBookmarkName = ""
    @State private var errorMessage: String?
    @State private var showingError = false
    @State private var showingDeleteConfirmation = false
    @State private var bookmarkToDelete: FolderBookmark?
    @Binding var isPresented: Bool
    
    var body: some View {
        NavigationView {
            List {
                Section {
                    Button {
                        #if os(iOS)
                        showingFolderPicker = true
                        #elseif os(macOS)
                        openMacOSFolderPicker()
                        #endif
                    } label: {
                        Label("Add Folder Bookmark", systemImage: "plus.circle.fill")
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 10)
                            .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    .glassEffect(.regular, in: .capsule)
                } header: {
                    Text("Add New Bookmark")
                } footer: {
                    Text("Select a folder on your device to make it easily accessible within Enter Space")
                }
                
                if !bookmarkManager.bookmarks.isEmpty {
                    Section("Bookmarked Folders") {
                        ForEach(bookmarkManager.bookmarks) { bookmark in
                            HStack {
                                Image(systemName: "folder.fill")
                                    .foregroundColor(.blue)
                                
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(bookmark.name)
                                        .font(.headline)
                                    
                                    if let url = bookmark.resolveURL() {
                                        Text(url.path)
                                            .font(.caption)
                                            .foregroundColor(.secondary)
                                            .lineLimit(1)
                                    } else {
                                        Text("Unable to access folder")
                                            .font(.caption)
                                            .foregroundColor(.red)
                                    }
                                }
                                
                                Spacer()
                                
                                if bookmark.isStale {
                                    Image(systemName: "exclamationmark.triangle.fill")
                                        .foregroundColor(.orange)
                                        .font(.caption)
                                }
                            }
                            .contentShape(Rectangle())
                            .contextMenu {
                                Button {
                                    renameBookmark(bookmark)
                                } label: {
                                    Label("Rename", systemImage: "pencil")
                                }
                                
                                Button(role: .destructive) {
                                    bookmarkToDelete = bookmark
                                    showingDeleteConfirmation = true
                                } label: {
                                    Label("Remove", systemImage: "trash")
                                }
                            }
                        }
                        .onDelete { indexSet in
                            if let index = indexSet.first {
                                bookmarkToDelete = bookmarkManager.bookmarks[index]
                                showingDeleteConfirmation = true
                            }
                        }
                    }
                }
            }
            .navigationTitle("Folder Bookmarks")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                #if os(iOS)
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("Done") {
                        isPresented = false
                    }
                }
                #else
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") {
                        isPresented = false
                    }
                }
                #endif
            }
        }
        #if os(iOS)
        .fileImporter(
            isPresented: $showingFolderPicker,
            allowedContentTypes: [.folder],
            allowsMultipleSelection: false
        ) { result in
            handleFolderSelection(result)
        }
        #endif
        .alert("Rename Bookmark", isPresented: $showingRenameAlert) {
            TextField("Bookmark name", text: $newBookmarkName)
            Button("Save") {
                if let bookmark = bookmarkToRename {
                    bookmarkManager.renameBookmark(bookmark, newName: newBookmarkName)
                }
                bookmarkToRename = nil
                newBookmarkName = ""
            }
            Button("Cancel", role: .cancel) {
                bookmarkToRename = nil
                newBookmarkName = ""
            }
        }
        .alert("Error", isPresented: $showingError) {
            Button("OK") { }
        } message: {
            Text(errorMessage ?? "An unknown error occurred")
        }
        .confirmationDialog("Delete Bookmark", isPresented: $showingDeleteConfirmation) {
            Button("Delete '\(bookmarkToDelete?.name ?? "bookmark")'", role: .destructive) {
                if let bookmark = bookmarkToDelete {
                    bookmarkManager.removeBookmark(bookmark)
                    bookmarkToDelete = nil
                }
            }
            Button("Cancel", role: .cancel) {
                bookmarkToDelete = nil
            }
        } message: {
            Text("Are you sure you want to delete this bookmark? This action cannot be undone.")
        }
    }
    
    private func handleFolderSelection(_ result: Result<[URL], Error>) {
        switch result {
        case .success(let urls):
            guard let url = urls.first else { return }
            
            let folderName = url.lastPathComponent
            let success = bookmarkManager.addBookmark(url: url, name: folderName)
            
            if !success {
                errorMessage = String(localized: "Failed to create bookmark for '\(folderName)'. Make sure you have permission to access this folder.")
                showingError = true
            }
            
        case .failure(let error):
            errorMessage = String(localized: "Failed to select folder: \(error.localizedDescription)")
            showingError = true
        }
    }
    
    private func renameBookmark(_ bookmark: FolderBookmark) {
        bookmarkToRename = bookmark
        newBookmarkName = bookmark.name
        showingRenameAlert = true
    }

    #if os(macOS)
    // Trigger TCC permission prompt by enumerating ALL external volumes
    // Not just "removable" ones, since CFExpress, Thunderbolt drives, etc. aren't flagged as removable
    private func triggerRemovableVolumesPermissionPrompt() {
        print("🔐 Proactively triggering external volumes permission prompt")

        // Enumerate all mounted volumes - this triggers the TCC prompt if not already granted
        let fileManager = FileManager.default
        guard let volumeURLs = fileManager.mountedVolumeURLs(includingResourceValuesForKeys: [
            .volumeIsRemovableKey,
            .volumeIsEjectableKey,
            .volumeNameKey
        ], options: .skipHiddenVolumes) else {
            print("🔐 No volumes found")
            return
        }

        print("🔐 Found \(volumeURLs.count) mounted volumes")

        for volumeURL in volumeURLs {
            do {
                let resourceValues = try volumeURL.resourceValues(forKeys: [
                    .volumeIsRemovableKey,
                    .volumeIsEjectableKey,
                    .volumeNameKey
                ])

                let volumeName = resourceValues.volumeName ?? "Unknown"
                let isRemovable = resourceValues.volumeIsRemovable ?? false
                let isEjectable = resourceValues.volumeIsEjectable ?? false
                let isExternal = volumeURL.path.hasPrefix("/Volumes/")

                print("🔐 Volume: \(volumeName) at \(volumeURL.path) - Removable: \(isRemovable), Ejectable: \(isEjectable), External: \(isExternal)")

                // Access ANY volume in /Volumes/, not just removable ones
                // This covers CFExpress cards, Thunderbolt drives, network volumes, etc.
                if isExternal || isRemovable || isEjectable {
                    // Try to list contents - this triggers the permission prompt
                    do {
                        let contents = try fileManager.contentsOfDirectory(at: volumeURL, includingPropertiesForKeys: nil)
                        print("🔐 ✅ Successfully accessed external volume \(volumeName) - found \(contents.count) items")
                    } catch let error as NSError {
                        print("🔐 ❌ Failed to access external volume \(volumeName): \(error.localizedDescription)")
                        print("🔐 ❌ Error code: \(error.code), domain: \(error.domain)")
                        print("🔐 ❌ Full error: \(error)")
                    }
                }
            } catch {
                print("🔐 ⚠️ Failed to get resource values for \(volumeURL.path): \(error.localizedDescription)")
            }
        }
    }

    private func openMacOSFolderPicker() {
        // Use ExternalVolumePicker which supports selecting volume roots via "Select Current Folder" button
        // and handles TCC permissions properly for external volumes
        ExternalVolumePicker.selectFolder(initialPath: nil) { selectedURL in
            guard let url = selectedURL else { return }

            print("📁 Selected folder for bookmark: \(url.path)")
            let folderName = url.lastPathComponent
            let success = bookmarkManager.addBookmark(url: url, name: folderName)

            if !success {
                errorMessage = String(localized: "Failed to create bookmark for '\(folderName)'. Make sure you have permission to access this folder.")
                showingError = true
            }
        }
    }
    #endif
}

struct BookmarkManagementView_Previews: PreviewProvider {
    static var previews: some View {
        BookmarkManagementView(isPresented: .constant(true))
    }
}