//
//  ExternalVolume.swift
//  Enter Space
//
//  External volume detection and management for macOS
//

import Foundation
#if os(macOS)
import AppKit
import ImageCaptureCore
#endif

// Represents an external volume (e.g., USB drive, CFExpress card, network volume)
struct ExternalVolume: Identifiable, Hashable {
    let id: String // Volume path (e.g., "/Volumes/Ark")
    let name: String // Display name (e.g., "Ark")
    let path: String // Full path (e.g., "/Volumes/Ark")
    let isEjectable: Bool
    let isRemovable: Bool

    var displayName: String {
        "\(name) (External)"
    }
}

#if os(macOS)
// Manager for detecting and monitoring external volumes
class VolumeManager: ObservableObject {
    static let shared = VolumeManager()

    @Published var externalVolumes: [ExternalVolume] = []
    private var deviceBrowser: ICDeviceBrowser?

    private init() {
        // IMPORTANT: Start ICDeviceBrowser to trigger the "Removable Volumes" TCC prompt
        // This is a known way to trigger the removable volumes permission dialog
        print("🔐 Starting ICDeviceBrowser to trigger removable volumes TCC prompt...")
        deviceBrowser = ICDeviceBrowser()
        deviceBrowser?.start()
        print("🔐 ICDeviceBrowser started - this should trigger the TCC prompt for removable volumes")

        // Initial scan
        refreshVolumes()

        // Monitor for volume mount/unmount
        NSWorkspace.shared.notificationCenter.addObserver(
            self,
            selector: #selector(volumeDidMount(_:)),
            name: NSWorkspace.didMountNotification,
            object: nil
        )

        NSWorkspace.shared.notificationCenter.addObserver(
            self,
            selector: #selector(volumeDidUnmount(_:)),
            name: NSWorkspace.didUnmountNotification,
            object: nil
        )
    }

    deinit {
        NSWorkspace.shared.notificationCenter.removeObserver(self)
    }

    @objc private func volumeDidMount(_ notification: Notification) {
        print("📀 Volume mounted, refreshing volume list")
        refreshVolumes()
    }

    @objc private func volumeDidUnmount(_ notification: Notification) {
        print("📀 Volume unmounted, refreshing volume list")
        refreshVolumes()
    }

    func refreshVolumes() {
        DispatchQueue.main.async { [weak self] in
            self?.externalVolumes = self?.enumerateExternalVolumes() ?? []
            print("📀 Found \(self?.externalVolumes.count ?? 0) external volumes")
        }
    }

    private func enumerateExternalVolumes() -> [ExternalVolume] {
        let fileManager = FileManager.default

        guard let volumeURLs = fileManager.mountedVolumeURLs(
            includingResourceValuesForKeys: [
                .volumeNameKey,
                .volumeIsRemovableKey,
                .volumeIsEjectableKey,
                .volumeIsInternalKey
            ],
            options: .skipHiddenVolumes
        ) else {
            return []
        }

        var volumes: [ExternalVolume] = []

        for volumeURL in volumeURLs {
            // Only include volumes in /Volumes/ (external drives, not the boot drive)
            guard volumeURL.path.hasPrefix("/Volumes/") else {
                continue
            }

            do {
                let resourceValues = try volumeURL.resourceValues(forKeys: [
                    .volumeNameKey,
                    .volumeIsRemovableKey,
                    .volumeIsEjectableKey,
                    .volumeIsInternalKey
                ])

                let volumeName = resourceValues.volumeName ?? "Unknown"
                let isRemovable = resourceValues.volumeIsRemovable ?? false
                let isEjectable = resourceValues.volumeIsEjectable ?? false
                let isInternal = resourceValues.volumeIsInternal ?? false

                // Skip internal volumes (like APFS snapshots)
                guard !isInternal else {
                    continue
                }

                let volume = ExternalVolume(
                    id: volumeURL.path,
                    name: volumeName,
                    path: volumeURL.path,
                    isEjectable: isEjectable,
                    isRemovable: isRemovable
                )

                volumes.append(volume)

                print("📀 Found external volume: \(volumeName) at \(volumeURL.path)")
                print("   - Removable: \(isRemovable), Ejectable: \(isEjectable), Internal: \(isInternal)")
            } catch {
                print("⚠️ Failed to get resource values for \(volumeURL.path): \(error)")
            }
        }

        return volumes.sorted { $0.name < $1.name }
    }

    // Helper to check if a path is on an external volume
    func isExternalVolumePath(_ path: String) -> Bool {
        return path.hasPrefix("/Volumes/")
    }

    // Get the volume for a given path
    func getVolumeForPath(_ path: String) -> ExternalVolume? {
        guard isExternalVolumePath(path) else {
            return nil
        }

        // Extract volume root: /Volumes/Ark/... -> /Volumes/Ark
        let components = path.split(separator: "/", omittingEmptySubsequences: true)
        if components.count >= 2 && components[0] == "Volumes" {
            let volumePath = "/\(components[0])/\(components[1])"
            return externalVolumes.first { $0.path == volumePath }
        }

        return nil
    }
}
#endif
