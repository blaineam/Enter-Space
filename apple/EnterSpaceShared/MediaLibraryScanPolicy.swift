//
//  MediaLibraryScanPolicy.swift
//  Enter Space
//
//  Shared auto-scan policy for the media libraries (Photos, Theater).
//
//  One constant, one meaning: both libraries re-list on open when their last
//  completed scan has aged out, and both are also kicked directly when a
//  scheduled sync writes into a folder they index. Two drifting literals would
//  eventually give the two libraries different ideas of "stale".
//

import Foundation

enum MediaLibraryScanPolicy {
    /// How stale a completed scan must be before merely OPENING the library
    /// re-lists it.
    ///
    /// This is a full recursive listing of the tree, not a cheap probe, so the
    /// gate is real. It's a floor on wasted work, not a freshness promise:
    /// anything that KNOWS something changed (a sync write) bypasses it, a
    /// peer's full published slice counts as a scan, and the manual Rescan
    /// button always works.
    static let autoScanCooldown: TimeInterval = 6 * 60 * 60
}
