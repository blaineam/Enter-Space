//
//  ExternalAppOpener.swift
//  EnterSpace
//
//  Platform hand-off of a working copy to another app.
//    iOS    UIDocumentInteractionController "Open In" menu
//    macOS  NSWorkspace open-with, plus an app list / chooser for the menu
//

import Foundation
import UniformTypeIdentifiers
#if canImport(UIKit)
import UIKit
#endif
#if canImport(AppKit)
import AppKit
#endif

#if os(macOS)
enum ExternalAppOpener {
    struct App: Identifiable {
        let url: URL
        var id: URL { url }
        var name: String { FileManager.default.displayName(atPath: url.path).replacingOccurrences(of: ".app", with: "") }
    }

    /// Apps that can open files like `fileName`, default app first.
    static func applications(for fileName: String) -> [App] {
        let ext = (fileName as NSString).pathExtension
        guard let type = UTType(filenameExtension: ext) else { return [] }
        let apps = NSWorkspace.shared.urlsForApplications(toOpen: type)
        let ourBundle = Bundle.main.bundleURL.standardizedFileURL
        return apps.filter { $0.standardizedFileURL != ourBundle }.prefix(20).map(App.init)
    }

    @MainActor
    static func chooseApplication() -> URL? {
        let panel = NSOpenPanel()
        panel.title = String(localized: "Choose an Application")
        panel.directoryURL = URL(fileURLWithPath: "/Applications")
        panel.allowedContentTypes = [.applicationBundle]
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        return panel.runModal() == .OK ? panel.url : nil
    }

    @MainActor
    static func open(_ file: URL, with app: URL?) {
        guard let app else {
            NSWorkspace.shared.open(file)
            return
        }
        NSWorkspace.shared.open([file], withApplicationAt: app, configuration: NSWorkspace.OpenConfiguration())
    }
}
#else
@MainActor
enum ExternalAppOpener {
    private static var controller: UIDocumentInteractionController?

    /// Presents the system "Open In" menu for `file`. Returns false when no app can take it.
    @discardableResult
    static func presentOpenIn(for file: URL) -> Bool {
        guard let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene })
                .first(where: { $0.activationState == .foregroundActive }),
              let window = scene.windows.first(where: \.isKeyWindow) ?? scene.windows.first,
              var top = window.rootViewController else { return false }
        while let presented = top.presentedViewController { top = presented }

        let interaction = UIDocumentInteractionController(url: file)
        controller = interaction
        let anchor = CGRect(x: top.view.bounds.midX, y: top.view.bounds.midY, width: 1, height: 1)
        if interaction.presentOpenInMenu(from: anchor, in: top.view, animated: true) { return true }
        // No registered handler: fall back to the share sheet, which also offers Save to Files etc.
        let sheet = UIActivityViewController(activityItems: [file], applicationActivities: nil)
        sheet.popoverPresentationController?.sourceView = top.view
        sheet.popoverPresentationController?.sourceRect = anchor
        top.present(sheet, animated: true)
        return true
    }
}
#endif
