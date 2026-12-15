//
//  ExternalVolumePicker.swift
//  Enter Space
//
//  Native file picker for external volumes (required for TCC access)
//

import SwiftUI

#if os(macOS)
import AppKit

struct ExternalVolumePicker {
    /// Shows an NSOpenPanel to select a folder on an external volume
    /// This is the ONLY way to get TCC access to external volumes in a sandboxed app
    static func selectFolder(initialPath: String?, completion: @escaping (URL?) -> Void) {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.message = "Select a folder on the external volume"
        panel.prompt = "Select"

        // If initial path is provided, try to set it as the starting directory
        let startingDirectory: URL
        if let initialPath = initialPath, !initialPath.isEmpty {
            startingDirectory = URL(fileURLWithPath: initialPath)
            panel.directoryURL = startingDirectory
        } else {
            // Start at /Volumes for external volume selection
            startingDirectory = URL(fileURLWithPath: "/Volumes")
            panel.directoryURL = startingDirectory
        }

        // Create a helper class to handle the "Select Current Folder" action
        class PanelHelper: NSObject {
            weak var panel: NSOpenPanel?
            var selectedCurrentFolder = false

            @objc func selectCurrentFolder(_ sender: Any?) {
                // Note: NSOpenPanel won't grant PowerBox access to the directory being viewed
                // unless something within it is selected. We just flag this and return the directoryURL
                // The bookmark creation will use standard (non-security-scoped) options for external volumes
                selectedCurrentFolder = true
                panel?.ok(sender)
            }
        }

        let helper = PanelHelper()
        helper.panel = panel

        // Add accessory view with "Select Current Folder" button
        // This allows selecting the directory being browsed (like volume root)
        let accessoryView = NSView(frame: NSRect(x: 0, y: 0, width: 300, height: 30))
        let button = NSButton(frame: NSRect(x: 0, y: 0, width: 200, height: 30))
        button.title = "Select Current Folder"
        button.bezelStyle = .rounded
        button.target = helper
        button.action = #selector(PanelHelper.selectCurrentFolder(_:))
        accessoryView.addSubview(button)

        panel.accessoryView = accessoryView

        panel.begin { response in
            if response == .OK {
                // panel.url should now be set to either a selected folder or the current directory
                if let url = panel.url {
                    if helper.selectedCurrentFolder {
                        print("📂 User selected current folder: \(url.path)")
                    } else {
                        print("📂 User selected folder from list: \(url.path)")
                    }
                    completion(url)
                }
                else {
                    print("📂 No folder selected")
                    completion(nil)
                }
            } else {
                print("📂 User cancelled folder selection")
                completion(nil)
            }

            // Keep helper alive until completion
            withExtendedLifetime(helper) {}
        }
    }
}
#endif
