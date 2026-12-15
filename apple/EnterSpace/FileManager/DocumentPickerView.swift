//
//  DocumentPickerView.swift
//  Enter Space
//
//  Created by Claude on 9/17/25.
//

#if os(iOS)
import SwiftUI
import UIKit
import UniformTypeIdentifiers

struct DocumentPickerView: UIViewControllerRepresentable {
    let onDocumentsPicked: ([URL]) -> Void

    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: [
            .data, .content, .image, .movie, .text, .pdf, .audio
        ], asCopy: true)
        picker.allowsMultipleSelection = true
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ uiViewController: UIDocumentPickerViewController, context: Context) {}

    func makeCoordinator() -> Coordinator {
        return Coordinator(self)
    }

    class Coordinator: NSObject, UIDocumentPickerDelegate {
        let parent: DocumentPickerView

        init(_ parent: DocumentPickerView) {
            self.parent = parent
        }

        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
            print("📁 DocumentPickerView: Picked \(urls.count) documents")

            // Immediately copy files to temp location while we have access
            var copiedURLs: [URL] = []

            guard let tempDir = getWritableTempDirectory() else {
                print("❌ Cannot access temp directory")
                parent.onDocumentsPicked([])
                return
            }

            let importDir = tempDir.appendingPathComponent("imports_\(UUID().uuidString)")

            do {
                try FileManager.default.createDirectory(at: importDir, withIntermediateDirectories: true)
                print("📁 Created import directory: \(importDir.path)")
            } catch {
                print("❌ Failed to create import directory: \(error)")
                parent.onDocumentsPicked([])
                return
            }

            for url in urls {
                print("📁 Processing picked file: \(url.lastPathComponent)")

                let didStartAccess = url.startAccessingSecurityScopedResource()
                defer {
                    if didStartAccess {
                        url.stopAccessingSecurityScopedResource()
                    }
                }

                let tempURL = importDir.appendingPathComponent(url.lastPathComponent)

                do {
                    // Remove if exists
                    if FileManager.default.fileExists(atPath: tempURL.path) {
                        try FileManager.default.removeItem(at: tempURL)
                    }

                    // Copy to temp location
                    try FileManager.default.copyItem(at: url, to: tempURL)
                    copiedURLs.append(tempURL)
                    print("✅ Copied \(url.lastPathComponent) to temp location")
                } catch {
                    print("❌ Failed to copy \(url.lastPathComponent) to temp: \(error)")
                }
            }

            print("📁 Successfully copied \(copiedURLs.count) files to temp")
            parent.onDocumentsPicked(copiedURLs)
        }

        func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
            print("📁 DocumentPickerView: Picker was cancelled")
        }
    }
}
#endif