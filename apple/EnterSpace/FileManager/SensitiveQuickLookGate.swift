//
//  SensitiveQuickLookGate.swift
//  Enter Space
//
//  Drop-in replacement for `.quickLookPreview($url)` that routes image
//  and video files through SensitiveMediaGuard BEFORE QuickLook ever
//  renders them. Safe/non-media/inactive-guard URLs pass straight
//  through. Flagged (or unanalyzable — FAIL CLOSED) media presents a
//  blurred-intent interstitial dialog instead:
//    • verified 18+  → "Show Anyway" proceeds to QuickLook (session
//      reveal recorded in the guard)
//    • minor/unknown → no reveal affordance at all; the preview simply
//      does not open (Ari's corrected policy)
//
//  All three preview surfaces (remote browser, local files, Space
//  Inspector) use this gate, so a one-line call-site change keeps every
//  QuickLook path covered.
//

import SwiftUI
import QuickLook
import UniformTypeIdentifiers
import MediaStream

extension View {
    /// `.quickLookPreview` with a sensitive-content gate in front.
    func sensitiveGatedQuickLook(_ url: Binding<URL?>) -> some View {
        modifier(SensitiveQuickLookGateModifier(requestedURL: url))
    }
}

struct SensitiveQuickLookGateModifier: ViewModifier {

    @Binding var requestedURL: URL?

    @ObservedObject private var center = SensitiveMediaGuard.shared
    /// The URL QuickLook actually shows — only ever set after the gate
    /// clears (or for non-media / guard-inactive pass-through).
    @State private var approvedURL: URL?
    /// Flagged URL awaiting the user's decision (verified adults only).
    @State private var pendingRevealURL: URL?
    @State private var showRevealDialog = false
    @State private var showBlockedNotice = false
    @State private var blockedTitle = ""

    func body(content: Content) -> some View {
        content
            .quickLookPreview(Binding(
                get: { approvedURL },
                set: { newValue in
                    approvedURL = newValue
                    // QuickLook dismissed → release the caller's binding
                    // so its cleanup (temp-file deletion) runs.
                    if newValue == nil { requestedURL = nil }
                }
            ))
            .task(id: requestedURL) {
                await gate(requestedURL)
            }
            .confirmationDialog(
                "Sensitive Content",
                isPresented: $showRevealDialog,
                titleVisibility: .visible
            ) {
                Button("Show Anyway", role: .destructive) {
                    if let url = pendingRevealURL {
                        center.reveal(gateKey(for: url))
                        approvedURL = url
                    }
                    pendingRevealURL = nil
                }
                Button("Cancel", role: .cancel) {
                    pendingRevealURL = nil
                    requestedURL = nil
                }
            } message: {
                Text(blockedTitle.isEmpty
                     ? "This file may contain sensitive content."
                     : blockedTitle)
            }
            .alert("Sensitive Content Hidden", isPresented: $showBlockedNotice) {
                Button("OK") { requestedURL = nil }
            } message: {
                Text(blockedTitle.isEmpty
                     ? "This file may contain sensitive content, so it stays hidden."
                     : blockedTitle)
            }
    }

    // MARK: - Gate

    @MainActor
    private func gate(_ url: URL?) async {
        guard let url else {
            // Caller cleared the request (or we did after a decision) —
            // make sure no stale preview lingers.
            if approvedURL != nil { approvedURL = nil }
            return
        }
        // Already approved (e.g. re-trigger with the same URL).
        if approvedURL == url { return }

        let kind = Self.mediaKind(of: url)
        guard center.isGuardActive, kind != .other else {
            approvedURL = url
            return
        }

        let key = gateKey(for: url)
        let verdict: SensitiveContentVerdict
        switch kind {
        case .image:
            verdict = await center.verdict(forKey: key) {
                try? Data(contentsOf: url)
            }
        case .video:
            verdict = await center.verdictForVideo(forKey: key, url: url)
        case .other:
            verdict = .safe
        }

        let presentation = SensitiveShieldPresentation.decide(
            verdict: verdict,
            guardActive: center.isGuardActive,
            revealed: center.isRevealed(key),
            canReveal: center.canRevealSensitiveContent
        )

        // The user may have dismissed/changed the request mid-analysis.
        guard requestedURL == url else { return }

        switch presentation {
        case .none:
            approvedURL = url
        case .sensitiveWithReveal, .errorWithReveal:
            blockedTitle = presentation == .errorWithReveal
                ? "Enter Space couldn't check this file for sensitive content."
                : "This file may contain sensitive content."
            pendingRevealURL = url
            showRevealDialog = true
        case .sensitiveNoReveal, .errorNoReveal,
             // Enter Space injects canRequestVerificationFromShield = false, so
             // decide(...) never returns the verify-age cases here; treat them
             // as "stays hidden" for exhaustiveness against the shared enum.
             .sensitiveVerifyAge, .errorVerifyAge:
            blockedTitle = presentation.isErrorState
                ? "Enter Space couldn't check this file for sensitive content, so it stays hidden."
                : "This file may contain sensitive content, so it stays hidden."
            showBlockedNotice = true
        }
    }

    /// Stable per-file key. Uses the filename + size so the SAME remote
    /// file re-downloaded to a fresh temp path keeps its session verdict
    /// and reveal.
    private func gateKey(for url: URL) -> String {
        let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int64) ?? 0
        return "quicklook:\(url.lastPathComponent):\(size)"
    }

    // MARK: - Kind detection

    enum GatedKind { case image, video, other }

    static func mediaKind(of url: URL) -> GatedKind {
        guard let type = UTType(filenameExtension: url.pathExtension.lowercased()) else {
            return .other
        }
        if type.conforms(to: .image) { return .image }
        if type.conforms(to: .movie) || type.conforms(to: .video) { return .video }
        return .other
    }
}
