//
//  PrivacyOverlayWindow.swift
//  EnterSpace
//
//  iOS privacy blur that covers EVERYTHING — including sheets,
//  fullScreenCovers, popovers, the media gallery, the Space
//  Inspector, the Doppel duplicate scanner, and any other
//  modally-presented content. Earlier the blur was a SwiftUI
//  Rectangle on top of `mainContentView`, which left
//  modally-presented sheets visible because SwiftUI presents them
//  in their own UIWindow.
//
//  This shows the blur as a separate, app-level UIWindow that sits
//  above every other window the app has on screen. When the app
//  resigns active we install/show it; when the app becomes active
//  again we hide it. If biometric lock is enabled the BiometricLockView
//  takes over before this is hidden — so the user only ever sees a
//  smooth handoff: blur in background → biometric prompt on
//  foreground → original sheets (which are still mounted underneath
//  the blur) revealed once authentication succeeds.
//
//  No SwiftUI state is touched, so the user's open Space Inspector /
//  Doppel scan / etc. remains exactly as they left it.
//

#if os(iOS)
import UIKit

@MainActor
final class PrivacyOverlayWindow {
    static let shared = PrivacyOverlayWindow()

    private var window: UIWindow?
    private var blurView: UIVisualEffectView?

    private init() {}

    /// Show the privacy overlay. Idempotent — repeated calls just
    /// keep the window on top.
    func show() {
        guard let scene = activeScene() else { return }

        if window == nil {
            let w = UIWindow(windowScene: scene)
            // Higher than alert / status bar so we're above every
            // sheet, fullScreenCover, and other window the app uses.
            w.windowLevel = .alert + 1
            w.isUserInteractionEnabled = false
            w.backgroundColor = .clear

            let host = UIViewController()
            host.view.backgroundColor = .clear
            let blur = UIVisualEffectView(effect: UIBlurEffect(style: .systemUltraThinMaterial))
            blur.translatesAutoresizingMaskIntoConstraints = false
            host.view.addSubview(blur)
            NSLayoutConstraint.activate([
                blur.leadingAnchor.constraint(equalTo: host.view.leadingAnchor),
                blur.trailingAnchor.constraint(equalTo: host.view.trailingAnchor),
                blur.topAnchor.constraint(equalTo: host.view.topAnchor),
                blur.bottomAnchor.constraint(equalTo: host.view.bottomAnchor),
            ])

            w.rootViewController = host
            w.makeKeyAndVisible()
            self.window = w
            self.blurView = blur
        } else {
            window?.isHidden = false
        }
    }

    /// Hide the privacy overlay. The window itself stays around so
    /// subsequent show/hide cycles are cheap.
    func hide() {
        window?.isHidden = true
    }

    private func activeScene() -> UIWindowScene? {
        for scene in UIApplication.shared.connectedScenes {
            if let ws = scene as? UIWindowScene,
               ws.activationState == .foregroundActive
                || ws.activationState == .foregroundInactive {
                return ws
            }
        }
        // Fallback: any UIWindowScene we can find.
        return UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
    }
}
#endif
