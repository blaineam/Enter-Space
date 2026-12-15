//
//  ClipboardManager.swift
//  Enter Space
//
//  Created by Claude on 8/24/25.
//

import Foundation

enum ClipboardOperation {
    case none
    case copy
    case cut
}

struct ClipboardItem {
    let file: RemoteFile
    let sourceRemote: String
    let isTemporaryImport: Bool // Track if this file was imported from another app
}

class ClipboardManager: ObservableObject {
    static let shared = ClipboardManager()
    
    @Published var items: [ClipboardItem] = []
    @Published var operation: ClipboardOperation = .none
    
    private init() {}
    
    func addItems(_ files: [RemoteFile], from remote: String, operation: ClipboardOperation) {
        addItems(files, from: remote, operation: operation, isTemporaryImport: false)
    }
    
    func addItems(_ files: [RemoteFile], from remote: String, operation: ClipboardOperation, isTemporaryImport: Bool) {
        let clipboardItems = files.map { ClipboardItem(file: $0, sourceRemote: remote, isTemporaryImport: isTemporaryImport) }
        self.items = clipboardItems
        self.operation = operation
        
        print("📋 Added \(files.count) items to global clipboard from \(remote) with operation \(operation), temporary: \(isTemporaryImport)")
    }
    
    func clear() {
        // Clean up temporary import files before clearing
        cleanupTemporaryImports()

        items.removeAll()
        operation = .none
        print("📋 Cleared global clipboard")
    }

    // Clear items and cleanup temporary files after successful paste operations
    func clearItemsOnly() {
        // Clean up temporary import files since paste is complete
        cleanupTemporaryImports()

        items.removeAll()
        operation = .none
        print("📋 Cleared clipboard items and temporary files")
    }
    
    private func cleanupTemporaryImports() {
        // Capture items to cleanup before dispatching to background
        let itemsToCleanup = items.filter { $0.isTemporaryImport }
        guard !itemsToCleanup.isEmpty else { return }

        // Move I/O operations off the main thread to avoid slow launch warnings
        DispatchQueue.global(qos: .utility).async { [self] in
            let tempDir = getWritableTempDirectory()

            for item in itemsToCleanup {
                // Check if file is in temp directory and remove it
                let filePath = item.file.path
                if let tempDirPath = tempDir?.path, filePath.hasPrefix(tempDirPath) {
                    self.cleanupTemporaryFile(at: filePath)
                }
            }
        }
    }
    
    // Public method to clean up specific temporary files (useful after successful operations)
    func cleanupTemporaryFile(at path: String) {
        do {
            let fileURL = URL(fileURLWithPath: path)
            if FileManager.default.fileExists(atPath: path) {
                try FileManager.default.removeItem(at: fileURL)
                print("🗑️ Cleaned up temporary import file: \(fileURL.lastPathComponent)")
            }
        } catch {
            print("❌ Failed to clean up temporary file \(path): \(error)")
        }
    }
    
    var isEmpty: Bool {
        return items.isEmpty
    }
    
    var count: Int {
        return items.count
    }
    
    var sourceRemotes: Set<String> {
        return Set(items.map { $0.sourceRemote })
    }
    
    var displayText: String {
        if isEmpty {
            return ""
        }
        
        let remotes = sourceRemotes
        if remotes.count == 1 {
            let remote = remotes.first!
            let operationText = operation == .cut ? "Cut" : "Copied"
            return "\(operationText) \(count) item(s) from \(remote)"
        } else {
            let operationText = operation == .cut ? "Cut" : "Copied"
            return "\(operationText) \(count) item(s) from \(remotes.count) remotes"
        }
    }
}