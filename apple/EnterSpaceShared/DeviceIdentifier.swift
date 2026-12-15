//
//  DeviceIdentifier.swift
//  Enter Space
//
//  Privacy-focused device identification for local folder bookmarks
//  Generates a unique random UUID per device - doesn't contain any actual device info
//

import Foundation
#if canImport(UIKit)
import UIKit
#endif

class DeviceIdentifier {
    static let shared = DeviceIdentifier()

    private let deviceIDKey = "DeviceIdentifier"
    private let deviceID: String

    private init() {
        let suiteName = ESAppGroup.id
        print("📱 [DeviceIdentifier] Initializing with app group: \(suiteName)")

        // Check if we already have a device ID
        if let existingID = UserDefaults.appGroup.string(forKey: deviceIDKey) {
            self.deviceID = existingID
        } else {
            // Generate a new random UUID for this device
            let newID = UUID().uuidString
            UserDefaults.appGroup.set(newID, forKey: deviceIDKey)
            UserDefaults.appGroup.synchronize()
            self.deviceID = newID
            print("📱 [DeviceIdentifier] Generated new device ID")
        }
    }

    /// Returns the device identifier (random UUID, no actual device info)
    var id: String {
        return deviceID
    }

    /// Cache for `deviceName`. On macOS the uncached lookup is a synchronous
    /// `SCDynamicStoreCopyComputerName` XPC round-trip to configd; the iCloud
    /// config backup calls it on every save, so a busy file-change watcher
    /// turned it into a steady stream of blocking IPC (82 samples on a single
    /// thread in the 17.8 GB capture). The name changes rarely, so a short TTL
    /// keeps renames propagating without paying per call.
    private static let deviceNameLock = NSLock()
    private static var cachedDeviceName: (value: String, at: Date)?
    private static let deviceNameTTL: TimeInterval = 60

    /// Returns the current device's human-readable name
    var deviceName: String {
        Self.deviceNameLock.lock()
        if let cached = Self.cachedDeviceName,
           Date().timeIntervalSince(cached.at) < Self.deviceNameTTL {
            Self.deviceNameLock.unlock()
            return cached.value
        }
        Self.deviceNameLock.unlock()

        let fresh = Self.lookUpDeviceName()

        Self.deviceNameLock.lock()
        Self.cachedDeviceName = (fresh, Date())
        Self.deviceNameLock.unlock()
        return fresh
    }

    private static func lookUpDeviceName() -> String {
        #if os(tvOS)
        if let custom = SharedData.tvDeviceName, !custom.isEmpty { return custom }
        return UIDevice.current.name
        #elseif canImport(UIKit)
        return UIDevice.current.name
        #else
        return Host.current().localizedName ?? ProcessInfo.processInfo.hostName
        #endif
    }

    /// What to CALL the machine the user is holding: "Mac", "iPhone", "iPad",
    /// or "Apple TV".
    ///
    /// Distinct from `deviceName`, which is the user's own name for it
    /// ("Blaine's MacBook Pro"). This is the generic noun that goes in a
    /// sentence like "Browse this ___ as it was".
    ///
    /// Exists because a pile of user-facing copy said "this Mac"
    /// unconditionally in views that ship on every platform, so an iPhone
    /// offered to restore "this Mac" — reading as though the app were talking
    /// about some other machine entirely.
    static var kindName: String {
        #if os(tvOS)
        return "Apple TV"
        #elseif canImport(UIKit)
        return UIDevice.current.userInterfaceIdiom == .pad ? "iPad" : "iPhone"
        #else
        return "Mac"
        #endif
    }

    /// Returns the prefix used for local folder bookmarks on this device
    /// Format: __device_<uuid>__
    var prefix: String {
        return "__device_\(deviceID)__"
    }

    /// Adds the device prefix to a bookmark name
    /// - Parameter name: The user-visible bookmark name (e.g., "My Documents")
    /// - Returns: The prefixed remote name for rclone.conf (e.g., "__device_A1B2C3D4__My Documents")
    func addPrefix(to name: String) -> String {
        return prefix + name
    }

    /// Removes the device prefix from a remote name if it matches this device
    /// - Parameter remoteName: The full remote name from rclone.conf
    /// - Returns: The user-visible name without prefix, or nil if it doesn't match this device
    func removePrefix(from remoteName: String) -> String? {
        guard remoteName.hasPrefix(prefix) else {
            return nil
        }
        return String(remoteName.dropFirst(prefix.count))
    }

    /// Checks if a remote name belongs to this device (has this device's prefix)
    /// - Parameter remoteName: The full remote name from rclone.conf
    /// - Returns: True if the remote belongs to this device
    func belongsToThisDevice(_ remoteName: String) -> Bool {
        return remoteName.hasPrefix(prefix)
    }

    /// Checks if a remote name is a device-specific local folder bookmark
    /// (has any device prefix, not necessarily this device's)
    /// - Parameter remoteName: The full remote name from rclone.conf
    /// - Returns: True if the remote has a device prefix
    static func isDeviceSpecificRemote(_ remoteName: String) -> Bool {
        return remoteName.hasPrefix("__device_") && remoteName.contains("__", in: 9...)
    }

    /// Strips any device prefix from a remote name for display purposes
    /// Works with any device's prefix, not just the current device
    /// - Parameter remoteName: The full remote name (e.g., "__device_A1B2C3D4__My Folder")
    /// - Returns: The human-readable name without prefix (e.g., "My Folder")
    static func stripAnyDevicePrefix(from remoteName: String) -> String {
        // Check if name starts with "__device_"
        guard remoteName.hasPrefix("__device_") else {
            return remoteName
        }
        // Find the closing "__" after the UUID (search starts after "__device_")
        let searchStart = remoteName.index(remoteName.startIndex, offsetBy: 9)
        guard let closingRange = remoteName.range(of: "__", range: searchStart..<remoteName.endIndex) else {
            return remoteName
        }
        // Return everything after the closing "__"
        return String(remoteName[closingRange.upperBound...])
    }

    /// Returns the display name for a remote, stripping device prefix if present
    /// - Parameter remoteName: The full remote name from rclone.conf
    /// - Returns: The user-friendly display name
    static func displayName(for remoteName: String) -> String {
        return stripAnyDevicePrefix(from: remoteName)
    }
}

// Helper extension for String
private extension String {
    func contains(_ string: String, in range: PartialRangeFrom<Int>) -> Bool {
        guard let startIndex = self.index(self.startIndex, offsetBy: range.lowerBound, limitedBy: self.endIndex) else {
            return false
        }
        return self[startIndex...].contains(string)
    }
}
