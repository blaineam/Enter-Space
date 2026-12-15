//
//  WatchVideoAspect.swift
//  WatchSyncKit
//
//  PURE aspect-mode logic for the wrist video player (PRIORITY 1b). The
//  player lets the user toggle between FILL (crop to fill the watch) and FIT
//  (whole frame, letterboxed). Kept here as a tiny pure value so the toggle +
//  the WKVideoGravity mapping are unit-testable off the watchOS runtime.
//

import Foundation

public enum WatchVideoAspectMode: String, Codable, Sendable, CaseIterable {
    /// Whole frame visible, letterboxed (WKVideoGravityResizeAspect).
    case fit
    /// Fills the watch, cropping overflow (WKVideoGravityResizeAspectFill).
    case fill

    /// Toggle FIT ↔ FILL.
    public var toggled: WatchVideoAspectMode { self == .fit ? .fill : .fit }

    /// True when the surface should crop-to-fill.
    public var isFill: Bool { self == .fill }

    /// Build from the persisted bool (`videoAspectFill`).
    public init(fill: Bool) { self = fill ? .fill : .fit }
}
