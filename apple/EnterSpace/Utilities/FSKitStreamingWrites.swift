//
//  FSKitStreamingWrites.swift
//  Enter Space
//
//  A per-remote choice for how writes to the FSKit volume reach the remote.
//
//  Normally a write lands in a local cache and uploads in the background, so a copy can be
//  reported finished before the bytes are on the remote (the bridge now waits for a file's
//  upload for up to 12 seconds, but FSKit fails an operation that takes about 20, so a larger
//  file can only be accepted for upload and shown as pending). Streaming writes send the data
//  straight to the remote instead: the copy runs at upload speed, and when it finishes it is
//  done, whatever the size.
//
//  It costs what streaming costs: a new file is written from start to end. A file that already
//  has content can be edited in place only where the service can write at an offset (SFTP and
//  local folders: the bridge then sends each write as a ranged write, so patching a few MB of
//  tags into a film costs a few MB); elsewhere such an open is refused and the file can only be
//  replaced. So it is off by default, per remote, and only for remotes whose service can take an
//  upload of unknown size (the bridge checks and keeps the normal mode for the rest, and says so).
//

#if os(macOS)
import Foundation
import Rclone

enum FSKitStreamingWrites {
    private static let key = "fskitStreamingWriteRemotes"

    private static var defaults: UserDefaults { .appGroup }

    static var remotes: Set<String> {
        Set(defaults.stringArray(forKey: key) ?? [])
    }

    static func isOn(_ remote: String) -> Bool { remotes.contains(remote) }

    /// Tell the bridge this remote's choice. Call before `RcloneStartVFSBridge` for it: the
    /// bridge reads the choice when it adds the remote.
    static func pushToBridge(for remote: String) {
        RcloneSetVFSBridgeWriteThrough(remote, isOn(remote))
    }

    /// Save the choice without applying it: for provisioning before the bridge starts
    /// (QAProvision), where the launch mount pushes it. Live changes use `set`.
    static func store(_ on: Bool, for remote: String) {
        var current = remotes
        if on { current.insert(remote) } else { current.remove(remote) }
        defaults.set(current.sorted(), forKey: key)
    }

    /// Save the choice and apply it now. Applying removes the remote from the volume and adds
    /// it back (the bridge flushes anything pending first), which ends transfers in progress
    /// on it, so the caller says so before asking.
    static func set(_ on: Bool, for remote: String) {
        var current = remotes
        if on { current.insert(remote) } else { current.remove(remote) }
        defaults.set(current.sorted(), forKey: key)
        RcloneSetVFSBridgeWriteThrough(remote, on)
        Task.detached(priority: .userInitiated) {
            _ = RcloneRemoveVFSBridgeRemote(remote)
            _ = RcloneStartVFSBridge(remote, 0)
        }
    }
}
#endif
