//
//  PlansButton.swift
//  Enter Space
//
//  The way to the plans on the main screens: bright while nothing is owned, a small quiet
//  icon in the same place once something is. The button itself is MillerSuite's.
//

import SwiftUI
import MediaStream
import MillerSuite

/// How the way to the plans looks on a main screen.
enum PlansButtonStyle: Equatable {
    case hidden, loud, quiet

    /// - Parameters:
    ///   - planChecked: every source of a plan has answered. Until then nothing asks loudly,
    ///     so someone who has paid never sees the bright button flash by.
    ///   - storeCapture: an App Store screenshot run, which shows the app without it.
    static func of(status: SubscriptionStatus, planChecked: Bool, storeCapture: Bool) -> PlansButtonStyle {
        if storeCapture || status == .loading { return .hidden }
        if status.isUnlocked { return .quiet }
        return planChecked ? .loud : .quiet
    }
}

/// The button. The caller opens its platform's plans screen.
struct AppPlansButton: View {
    var compact = false
    /// Files are moving: the button holds still. Playback is watched here.
    var transferring = false
    /// Store screenshots are taken without the button; layouts leave no room for it then.
    static let isHiddenForCapture = EnterSpaceScreenshotMode.isActive && !ESUITestMode.isActive
    let action: () -> Void
    @ObservedObject private var subscriptionManager = SubscriptionManager.shared
    @ObservedObject private var playback = MediaPlaybackService.shared

    var body: some View {
        let style = PlansButtonStyle.of(status: subscriptionManager.status,
                                        planChecked: subscriptionManager.planChecked,
                                        storeCapture: Self.isHiddenForCapture)
        if style != .hidden {
            // The accent the screens around it already use; white reads on it.
            SuitePlansButton(owned: style == .quiet, colors: [.accentColor], compact: compact,
                             title: String(localized: "Plans"), still: transferring || playback.isPlaying,
                             action: action)
        }
    }
}
