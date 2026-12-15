//
//  ScheduledSyncDestructive.swift
//  Enter Space
//
//  Which sync types can delete or overwrite files. Drives the one-time
//  acknowledgement (see EnterSpaceShared/LegalSupport.swift).
//

import Foundation

extension ScheduledSync.SyncType {
    /// Sync, BiSync and Move can remove files; Copy and Photos Backup never do.
    var isDestructive: Bool {
        DestructiveTaskAcknowledgement.isDestructive(rcloneCommand: rcloneCommand)
    }
}
