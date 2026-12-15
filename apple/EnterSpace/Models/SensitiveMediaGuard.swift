//
//  SensitiveMediaGuard.swift
//  Enter Space
//
//  Sensitive-content interstitials for displayed media, ported from the
//  Ari precedent (corrected policy): every image/video THUMBNAIL, media
//  GALLERY image, and QuickLook PREVIEW the app displays is checked with
//  the system SensitiveContentAnalysis framework BEFORE it is shown.
//  Flagged media is covered by a blurred interstitial; ONLY a
//  Declared-Age-Range-verified 18+ user gets a "Show Anyway" action.
//
//  ENTITLEMENTS (Pinline/Ari lesson — runtime-failure without them):
//    • com.apple.developer.sensitivecontentanalysis.client = [analysis]
//      (iOS + macOS; SCSensitivityAnalyzer reads .disabled without it;
//      the matching capability must be enabled on the
//      com.blainemiller.ReSpace App ID so signing embeds it)
//    • com.apple.developer.declared-age-range = true (iOS ONLY — no
//      macOS profile can carry it; EnterSpace-iOS.entitlements)
//
//  POLICY MATRIX (Ari's corrected policy):
//    • SCA policy disabled in system Settings → no analysis, no
//      interstitials (the OS owns this switch; we only honor it).
//    • SCA active + media flagged → blurred interstitial. The reveal
//      affordance exists ONLY for users verified 18+ via the Declared
//      Age Range API; minors and undetermined/unverified users get the
//      blur with NO reveal affordance whatsoever. Reveals are per-item
//      and session-only — never persisted.
//    • FAIL CLOSED: when analysis cannot run (undecodable data, SCA
//      error/throw) the item is treated as flagged. Verified adults get
//      an error-state shield with a manual reveal; everyone else sees
//      the blur with no reveal. Failures are never cached, so a
//      transient error can be retried.
//    • ADULT BYPASS: a verified-18+ user may enable "Skip sensitive
//      content warnings" (default OFF). Minors and unverified users
//      never see the toggle and the guard is always on.
//    • macOS: Declared Age Range verification is iOS-only, so on macOS
//      the bypass/reveal is structurally unavailable — interstitials
//      are always on when SCA flags media there.
//    • Verification failures (config error / no age range on the Apple
//      Account / declined) are NEVER persisted as a determination — the
//      user may retry. Each failure mode gets its own actionable copy.
//
//  Verdicts are cached in memory only (session), keyed by media path.
//  Nothing derived from sensitive-content analysis is written to disk.
//

import SwiftUI
import Foundation
import Combine
import ImageIO
import CoreImage
import CoreImage.CIFilterBuiltins
import AVFoundation
import OSLog
import MediaStream
#if canImport(SensitiveContentAnalysis)
import SensitiveContentAnalysis
#endif
#if canImport(DeclaredAgeRange) && os(iOS) && !FILE_PROVIDER_EXTENSION
import DeclaredAgeRange
#endif
#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif

// MARK: - Sensitivity analyzer abstraction (mockable for unit tests)

/// Thin protocol over SCSensitivityAnalyzer so unit tests inject a mock
/// and never depend on the system analysis policy / model availability.
protocol SensitiveImageAnalyzing: Sendable {
    /// True when the OS-level Sensitive Content Analysis policy is
    /// enabled (Settings › Privacy & Security › Sensitive Content
    /// Warning).
    var isAnalysisActive: Bool { get }
    /// True → the image contains sensitive content. Throws when
    /// analysis could not run (undecodable data, framework error).
    func isSensitive(imageData: Data) async throws -> Bool
    /// CGImage variant for already-decoded surfaces (gallery seam).
    func isSensitive(image: CGImage) async throws -> Bool
}

struct SensitiveAnalysisError: Error {}

/// Production analyzer backed by the SensitiveContentAnalysis framework.
final class SystemSensitiveImageAnalyzer: SensitiveImageAnalyzing {
    #if canImport(SensitiveContentAnalysis)
    private let analyzer = SCSensitivityAnalyzer()

    var isAnalysisActive: Bool {
        analyzer.analysisPolicy != .disabled
    }

    /// Max pixel dimension fed to SCA. Decoding a full-resolution
    /// CGImage of a modern 48 MP photo costs ~190 MB; SCA is reliable
    /// on a bounded thumbnail decode (Ari lesson).
    static let analysisMaxPixelSize = 2_048

    func isSensitive(imageData: Data) async throws -> Bool {
        let sourceOpts = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let source = CGImageSourceCreateWithData(imageData as CFData, sourceOpts) else {
            throw SensitiveAnalysisError()
        }
        let thumbOpts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: Self.analysisMaxPixelSize
        ]
        guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, thumbOpts as CFDictionary) else {
            throw SensitiveAnalysisError()
        }
        let response = try await analyzer.analyzeImage(cgImage)
        return response.isSensitive
    }

    func isSensitive(image: CGImage) async throws -> Bool {
        let response = try await analyzer.analyzeImage(image)
        return response.isSensitive
    }
    #else
    var isAnalysisActive: Bool { false }
    func isSensitive(imageData: Data) async throws -> Bool { false }
    func isSensitive(image: CGImage) async throws -> Bool { false }
    #endif
}

/// Inert analyzer for XCTest / screenshot runs — guard structurally off.
final class NoOpSensitiveImageAnalyzer: SensitiveImageAnalyzing {
    var isAnalysisActive: Bool { false }
    func isSensitive(imageData: Data) async throws -> Bool { false }
    func isSensitive(image: CGImage) async throws -> Bool { false }
}

/// QA/debug analyzer: ALWAYS active and flags EVERY image as sensitive.
/// The system SensitiveContentAnalysis policy cannot be enabled in the
/// iOS simulator, so runtime verification of the interstitial chain
/// (gallery blur, video poster gating, browser snapshot gate) is
/// impossible without this seam. Activated ONLY by the
/// `-ESSensitiveDebugFlagAll` launch argument / defaults bool — never
/// in a normal user session. Logs every analysis call so `log show`
/// can prove the chain fired end to end.
final class DebugFlagAllSensitiveAnalyzer: SensitiveImageAnalyzing {
    private static let logger = os.Logger(subsystem: "com.blainemiller.ReSpace", category: "SensitiveGuard")
    var isAnalysisActive: Bool { true }
    func isSensitive(imageData: Data) async throws -> Bool {
        Self.logger.notice("🧪 [SCA-DEBUG] analyzer invoked (data, \(imageData.count) bytes) → flagged")
        return true
    }
    func isSensitive(image: CGImage) async throws -> Bool {
        Self.logger.notice("🧪 [SCA-DEBUG] analyzer invoked (image \(image.width)x\(image.height)) → flagged")
        return true
    }
}

// MARK: - Age verification abstraction (Declared Age Range)

/// Persisted age determination. Only REAL determinations are cached;
/// failures keep the prior state (Pinline AgeGate precedent).
enum ESAgeStatus: String {
    case adultVerified
    case notAdult
    case undetermined

    var isAdultVerified: Bool { self == .adultVerified }
}

/// Why a verification attempt produced no shared age range.
/// Distinguished so the user-facing copy is actionable.
enum ESAgeVerificationFailure: Equatable, Sendable {
    /// Build misconfiguration (missing declared-age-range entitlement).
    case configuration
    /// The Apple Account has no age range available to share.
    case ageRangeNotAvailable
    /// No view controller available to present the system sheet.
    case noPresenter
    /// Platform can't run the request (macOS / unsupported OS).
    case unavailable
    /// Anything else (network, cancellation, unknown errors).
    case other
}

/// Outcome of one user-triggered verification request.
enum ESAgeVerificationOutcome: Equatable, Sendable {
    case verifiedAdult
    case notAdult
    case declined
    case failed(ESAgeVerificationFailure)

    /// True when the outcome is a real determination that should be
    /// persisted. Failures are NOT determinations — caching them would
    /// wedge the gate on a transient or config error.
    var isDetermination: Bool {
        if case .failed = self { return false }
        return true
    }

    /// Status to persist for a determination.
    var persistedStatus: ESAgeStatus {
        switch self {
        case .verifiedAdult:       return .adultVerified
        case .notAdult, .declined: return .notAdult
        case .failed:              return .undetermined
        }
    }
}

/// Anything that can run the system age-range request (mockable).
protocol AdultAgeVerifying: Sendable {
    /// Whether the platform/OS can run a Declared Age Range request.
    var isAvailable: Bool { get }
    @MainActor func requestOutcome() async -> ESAgeVerificationOutcome
}

/// Production requester backed by the Declared Age Range API (iOS
/// 26.2+, the Pinline precedent: only from 26.2 is the request
/// dependable for all account types). Structurally unavailable on macOS.
struct SystemAdultAgeVerifier: AdultAgeVerifying {

    static let adultAgeThreshold = 18

    var isAvailable: Bool {
        #if canImport(DeclaredAgeRange) && os(iOS) && !FILE_PROVIDER_EXTENSION
        if #available(iOS 26.2, *) { return true }
        return false
        #else
        return false
        #endif
    }

    @MainActor
    func requestOutcome() async -> ESAgeVerificationOutcome {
        #if canImport(DeclaredAgeRange) && os(iOS) && !FILE_PROVIDER_EXTENSION
        guard #available(iOS 26.2, *) else { return .failed(.unavailable) }
        guard let presenter = Self.topMostViewController() else {
            return .failed(.noPresenter)
        }
        do {
            let response = try await AgeRangeService.shared.requestAgeRange(
                ageGates: Self.adultAgeThreshold,
                in: presenter
            )
            switch response {
            case .declinedSharing:
                return .declined
            case .sharing(let range):
                if let lower = range.lowerBound, lower >= Self.adultAgeThreshold {
                    return .verifiedAdult
                }
                return .notAdult
            @unknown default:
                return .failed(.other)
            }
        } catch let error as AgeRangeService.Error {
            print("⚠️ [SensitiveGuard] Age range request failed: \(error)")
            switch error {
            case .invalidRequest:
                return .failed(.configuration)
            case .notAvailable:
                return .failed(.ageRangeNotAvailable)
            default:
                // The iOS 27 SDK added `.invalidAccount`, `.declinedOnboarding`,
                // `.network` and more; none has a more specific failure here.
                return .failed(.other)
            }
        } catch {
            print("⚠️ [SensitiveGuard] Age range request failed: \(error)")
            return .failed(.other)
        }
        #else
        return .failed(.unavailable)
        #endif
    }

    #if os(iOS) && !FILE_PROVIDER_EXTENSION
    @MainActor
    private static func topMostViewController() -> UIViewController? {
        let windows = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .flatMap(\.windows)
        guard var top = (windows.first(where: \.isKeyWindow) ?? windows.first)?.rootViewController else {
            return nil
        }
        while let presented = top.presentedViewController { top = presented }
        return top
    }
    #endif
}

/// Fixed-answer verifier for tests, previews, and inert defaults.
struct StaticAgeVerifier: AdultAgeVerifying {
    let outcome: ESAgeVerificationOutcome
    let isAvailable: Bool

    @MainActor func requestOutcome() async -> ESAgeVerificationOutcome { outcome }
}

// MARK: - Verdict + shield presentation policy
//
// `SensitiveContentVerdict` and `SensitiveShieldPresentation` (the pure
// decision table) now live in the shared MediaStream package
// (Sources/MediaStream/SensitiveContent.swift) so Enter Space and Ari decide
// identically. This file consumes them via `import MediaStream`. Enter Space's
// reveal policy is the subset that never produces the verify-age cases — it
// always calls `decide(...)` with `canRequestVerification` defaulted to false.

// MARK: - Guard center (policy + verdict cache + reveal state)

/// Central policy object for sensitive-content interstitials. All
/// display surfaces (thumbnails, gallery items, QuickLook gate) consult
/// this one instance so the policy lives in exactly one place. Verdicts
/// and reveals are SESSION-ONLY (memory) — never persisted.
@MainActor
final class SensitiveMediaGuard: ObservableObject {

    /// Device-log channel for the gallery shield decision (build 861 root-cause
    /// instrumentation). `log show --predicate 'subsystem == "com.blainemiller.ReSpace"
    /// && category == "sca"'` reveals, on the real device, WHY a user gets
    /// `.sensitiveNoReveal` vs `.sensitiveVerifyAge`: the resolved ageStatus,
    /// canReveal, the undetermined+verifiable flag, and verifier availability.
    static let scaLogger = os.Logger(subsystem: "com.blainemiller.ReSpace", category: "sca")

    /// Swappable for unit tests; production only reads it.
    static var shared = SensitiveMediaGuard.makeDefault() {
        didSet { sharedRef = shared }
    }

    /// Nonisolated mirror of `shared` so the off-main, MainActor-free
    /// `diskCacheKey` MediaItem getters can consult the guard's thread-safe
    /// `isDiskCacheable(forKey:)`. Seeded to the SAME instance as `shared` in
    /// init (so it never diverges) and kept in sync by `shared`'s didSet.
    nonisolated(unsafe) static var sharedRef: SensitiveMediaGuard!

    /// Nonisolated, thread-safe disk-cacheability check for the gallery item
    /// `diskCacheKey` getters (gallery-unblur disk-poisoning fix).
    nonisolated static func diskCacheable(forKey key: String) -> Bool {
        sharedRef.isDiskCacheable(forKey: key)
    }

    /// "Skip sensitive content warnings" (18+ verified only), default OFF.
    static let adultBypassDefaultsKey = "EnterSpaceSensitiveContentAdultBypass"
    /// Persisted age determination (real determinations only).
    static let ageStatusDefaultsKey = "EnterSpaceSensitiveContentAgeStatus"

    private let analyzer: SensitiveImageAnalyzing
    private let ageVerifier: AdultAgeVerifying
    private let defaults: UserDefaults

    /// Per-item session verdicts (.safe / .sensitive only — failures
    /// are never cached so they can be retried). Never persisted.
    private(set) var verdicts: [String: SensitiveContentVerdict] = [:]
    /// Keys currently being analyzed (dedupes concurrent requests).
    private var inFlight: [String: Task<Bool?, Never>] = [:]

    /// Thread-safe mirror of gate keys that are safe to persist to the disk
    /// thumbnail cache — populated as keys analyze `.safe` or get revealed by a
    /// verified adult. `diskCacheKey` is a synchronous, possibly-off-main
    /// MediaItem getter, so it can't await the MainActor guard; it consults
    /// THIS lock-protected snapshot instead. A key that isn't in here resolves
    /// to `diskCacheKey == nil`, so a blurred thumbnail is NEVER written to disk
    /// (the gallery-unblur disk-poisoning bug). See shouldSuppressDiskCache.
    private let diskCacheableLock = NSLock()
    nonisolated(unsafe) private var diskCacheableKeys: Set<String> = []

    /// Nonisolated, thread-safe read for the MediaItem `diskCacheKey` getter:
    /// true only when persisting a thumbnail for `key` is safe (analyzed safe,
    /// or revealed). Everything else (sensitive, failed, not-yet-analyzed)
    /// returns false → the item must report `diskCacheKey == nil`.
    nonisolated func isDiskCacheable(forKey key: String) -> Bool {
        diskCacheableLock.lock()
        defer { diskCacheableLock.unlock() }
        // When the guard is inactive the gallery shows raw pixels and there is
        // no blur to poison the cache — every item caches normally. Likewise
        // once a verified adult bulk-revealed the whole session, every surface
        // shows real pixels.
        if !guardActiveSnapshot || revealedAllSnapshot { return true }
        return diskCacheableKeys.contains(key)
    }

    /// Nonisolated mirror of `isGuardActive` for the off-main `diskCacheKey`
    /// getter (guarded by `diskCacheableLock`). Refreshed whenever the policy
    /// inputs change (verdict resolution, reveal, age/bypass changes).
    nonisolated(unsafe) private var guardActiveSnapshot = false
    /// Nonisolated mirror of `revealedAllInSession` (guarded by the same lock).
    nonisolated(unsafe) private var revealedAllSnapshot = false
    private func refreshGuardActiveSnapshot() {
        let active = isGuardActive
        let revealedAll = revealedAllInSession
        diskCacheableLock.lock(); defer { diskCacheableLock.unlock() }
        guardActiveSnapshot = active
        revealedAllSnapshot = revealedAll
    }

    /// MainActor mutators that keep the nonisolated mirror in sync.
    private func markDiskCacheable(_ key: String) {
        diskCacheableLock.lock(); defer { diskCacheableLock.unlock() }
        diskCacheableKeys.insert(key)
    }
    private func markAllRevealedKeysDiskCacheable() {
        diskCacheableLock.lock(); defer { diskCacheableLock.unlock() }
        diskCacheableKeys.formUnion(revealedKeys)
    }
    /// Items the user explicitly revealed via "Show Anyway". Session-only.
    @Published private(set) var revealedKeys: Set<String> = []
    /// Set by a verified adult's BULK unblock on a gallery / surface block
    /// (the shared `sensitiveSurfaceBlock`). Once true, every sensitive item in
    /// the session reads as revealed so the whole surface un-blurs at once.
    /// Session-only, never persisted, verified-adult only.
    @Published private(set) var revealedAllInSession = false
    @Published private(set) var ageStatus: ESAgeStatus
    /// Outcome of the most recent verification attempt (drives the
    /// settings alert so failures are never silent). Cleared by the UI.
    @Published var lastVerificationOutcome: ESAgeVerificationOutcome?

    /// Cached blur-overlay controller for the MediaStream gallery (build 862)
    /// + its republish subscription. Built lazily by `sharedOverlayController()`.
    private var _overlayController: SensitiveOverlayController?
    private var _overlayControllerCancellable: AnyCancellable?

    /// Gallery keys whose most-recent analysis FAILED (fail-closed). Not a
    /// cached determination — it's session-transient and retried — but the
    /// overlay must keep these shielded (error state) since `verdicts` never
    /// stores `.analysisFailed`. Cleared on reveal / re-analysis success.
    private var galleryAnalysisFailedKeys: Set<String> = []

    /// QA/debug seam (simulator verification): forces an always-active,
    /// flag-everything analyzer. See DebugFlagAllSensitiveAnalyzer.
    static var isDebugFlagAllActive: Bool {
        ProcessInfo.processInfo.arguments.contains("-ESSensitiveDebugFlagAll")
            || UserDefaults.standard.bool(forKey: "ESSensitiveDebugFlagAll")
    }

    static func makeDefault() -> SensitiveMediaGuard {
        // HERMETIC GUARDS: unit tests never run real SCA / age requests
        // via app singletons; screenshot runs must never blur demo assets.
        // QA flag-all wins so the sim can drive the real gallery sensitive
        // states deterministically (real-UI verification), even if a screenshot
        // flag is also set. Age status still comes from the persisted/launch-arg
        // value so verified-adult vs minor is selectable.
        if isDebugFlagAllActive {
            // QA seam: stub the age verifier as AVAILABLE and success-on-request
            // so the simulator can drive the UNDETERMINED-age path end to end —
            // the verify-age button appears (undetermined + available) AND
            // tapping it succeeds (verifiedAdult), proving verify→reveal. The
            // persisted/launch-arg age status (undetermined / notAdult /
            // adultVerified) selects which case is exercised. Real SystemAdult
            // verifier is unavailable on the sim, so it could never test this.
            return SensitiveMediaGuard(analyzer: DebugFlagAllSensitiveAnalyzer(),
                                       ageVerifier: StaticAgeVerifier(outcome: .verifiedAdult,
                                                                      isAvailable: true))
        }
        if NSClassFromString("XCTestCase") != nil || EnterSpaceScreenshotMode.isActive {
            return SensitiveMediaGuard(analyzer: NoOpSensitiveImageAnalyzer(),
                                       ageVerifier: StaticAgeVerifier(outcome: .failed(.unavailable),
                                                                      isAvailable: false))
        }
        return SensitiveMediaGuard(analyzer: SystemSensitiveImageAnalyzer(),
                                   ageVerifier: SystemAdultAgeVerifier())
    }

    init(analyzer: SensitiveImageAnalyzing,
         ageVerifier: AdultAgeVerifying,
         defaults: UserDefaults = .standard) {
        self.analyzer = analyzer
        self.ageVerifier = ageVerifier
        self.defaults = defaults
        self.ageStatus = defaults.string(forKey: Self.ageStatusDefaultsKey)
            .flatMap(ESAgeStatus.init(rawValue:)) ?? .undetermined
        refreshGuardActiveSnapshot()
        // Seed the nonisolated mirror to the first instance built (the `shared`
        // default), so the off-main diskCacheKey getters always see a live ref.
        if Self.sharedRef == nil { Self.sharedRef = self }
    }

    // MARK: Policy

    /// True when the OS Sensitive Content Analysis policy is on at all.
    var isAnalysisAvailable: Bool { analyzer.isAnalysisActive }

    var isAdultVerified: Bool { ageStatus.isAdultVerified }

    /// The 18+ bypass toggle value (raw preference, default OFF).
    var isAdultBypassEnabled: Bool {
        defaults.bool(forKey: Self.adultBypassDefaultsKey)
    }

    func setAdultBypassEnabled(_ enabled: Bool) {
        defaults.set(enabled, forKey: Self.adultBypassDefaultsKey)
        refreshGuardActiveSnapshot()
        objectWillChange.send()
    }

    /// THE policy gate: analysis runs and interstitials appear only when
    /// SCA is active AND no verified-adult bypass is in effect. The
    /// bypass is only effective for a VERIFIED adult — minors/unknown
    /// users can never disable the guard, even if the defaults bit were
    /// set somehow.
    var isGuardActive: Bool {
        analyzer.isAnalysisActive && !(isAdultBypassEnabled && isAdultVerified)
    }

    /// Settings: offer the Age Verification row only when not already
    /// verified and the platform can run the request (never on macOS).
    var canOfferVerification: Bool {
        !isAdultVerified && ageVerifier.isAvailable
    }

    /// Blur-card / gallery affordance: "Verify Age to Reveal" is offered ONLY
    /// while the age is UNDETERMINED (never shared / never asked) and the system
    /// request can run. A determined minor (including a decline, persisted as
    /// notAdult) gets NO affordance — shielded media never advertises a way
    /// through to a known minor. This is the seam the unification PREVIOUSLY
    /// hard-wired to `false`, which dead-ended undetermined adults at
    /// `.sensitiveNoReveal` (no reveal AND no verify button). Mirrors Ari.
    var canRequestAgeVerificationFromShield: Bool {
        ageStatus == .undetermined && ageVerifier.isAvailable
    }

    /// Whether the Declared Age Range verifier reports itself runnable on this
    /// device — surfaced so the gallery host can choose between the
    /// "Verify Age to Reveal" affordance (verifier available) and the
    /// "Verify in Settings" fallback (verifier unavailable, e.g. macOS /
    /// pre-26.2) instead of leaving an adult with a silent blur.
    var isAgeVerifierAvailable: Bool { ageVerifier.isAvailable }

    // MARK: Verdicts (analyze-once per session; failures fail CLOSED, not cached)

    /// Verdict for the media behind `key`. `.safe` whenever the guard is
    /// inactive. When analysis cannot run the result is
    /// `.analysisFailed` — FAIL CLOSED, the display surface keeps the
    /// item shielded — and is NOT cached, so a transient error can't
    /// permanently mark an item either way.
    func verdict(forKey key: String,
                 dataProvider: @escaping @concurrent @Sendable () async -> Data?) async -> SensitiveContentVerdict {
        await verdictRunning(forKey: key) { analyzer in
            guard let data = await dataProvider() else { return nil }
            return try? await analyzer.isSensitive(imageData: data)
        }
    }

    /// Verdict for an already-decoded image (gallery seam).
    func verdict(forKey key: String, image: CGImage) async -> SensitiveContentVerdict {
        await verdictRunning(forKey: key) { analyzer in
            try? await analyzer.isSensitive(image: image)
        }
    }

    /// Verdict for a local video file: analyzes a decoded poster frame.
    /// Frame extraction failure → analysisFailed (fail closed).
    func verdictForVideo(forKey key: String, url: URL) async -> SensitiveContentVerdict {
        await verdictRunning(forKey: key) { analyzer in
            guard let poster = await Self.posterFrame(for: url) else { return nil }
            return try? await analyzer.isSensitive(image: poster)
        }
    }

    private func verdictRunning(
        forKey key: String,
        analysis: @escaping @Sendable (SensitiveImageAnalyzing) async -> Bool?
    ) async -> SensitiveContentVerdict {
        guard isGuardActive else { markDiskCacheable(key); return .safe }
        if let cached = verdicts[key] { return cached }
        if let running = inFlight[key] {
            guard let flagged = await running.value else { return .analysisFailed }
            return flagged ? .sensitive : .safe
        }
        let analyzer = self.analyzer
        let task = Task<Bool?, Never>(priority: .userInitiated) {
            await analysis(analyzer)
        }
        inFlight[key] = task
        let result = await task.value
        inFlight[key] = nil
        guard let result else { return .analysisFailed }
        let verdict: SensitiveContentVerdict = result ? .sensitive : .safe
        verdicts[key] = verdict
        // Only a SAFE item may be persisted to the disk thumbnail cache. A
        // .sensitive item's thumbnail is a blur that must never reach disk.
        if verdict == .safe { markDiskCacheable(key) }
        return verdict
    }

    /// First-frame extraction for video poster analysis.
    nonisolated static func posterFrame(for url: URL) async -> CGImage? {
        let asset = AVURLAsset(url: url)
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 1024, height: 1024)
        return try? await generator.image(at: .zero).image
    }

    // MARK: Reveal state ("Show Anyway", session-only, verified 18+ ONLY)

    /// Reveal affordances exist only for verified adults. Minors and
    /// undetermined users can never reveal a shielded item.
    var canRevealSensitiveContent: Bool { ageStatus.isAdultVerified }

    func isRevealed(_ key: String) -> Bool {
        revealedAllInSession || revealedKeys.contains(key)
    }


    /// No-op unless the user is a verified adult (defense in depth — the
    /// UI never offers the button to anyone else, but even a stray call
    /// can't punch through the policy).
    func reveal(_ key: String) {
        guard canRevealSensitiveContent else { return }
        revealedKeys.insert(key)
        galleryAnalysisFailedKeys.remove(key)
        // A revealed item now shows real pixels, so persisting its thumbnail is
        // safe again (and the rebuilt fresh-UUID item will re-decode them).
        markDiskCacheable(key)
    }

    /// BULK reveal from a gallery / surface block: a verified adult's single
    /// unblock reveals EVERY sensitive item in the session at once. Structural
    /// no-op for minors / undetermined users.
    func revealAll() {
        guard canRevealSensitiveContent else { return }
        revealedAllInSession = true
        galleryAnalysisFailedKeys.removeAll()
        // Every already-revealed key is cacheable; new analyses thereafter run
        // with the bypass effectively satisfied (guard inactive snapshot) so
        // their thumbnails persist normally too.
        markAllRevealedKeysDiskCacheable()
        refreshGuardActiveSnapshot()
    }

    // MARK: Age verification

    /// Run the system age-range request (user-triggered from Settings).
    /// Persists REAL determinations only; failures keep the prior status
    /// so the user may retry. Returns the new adult flag.
    @discardableResult
    func requestAdultVerification() async -> Bool {
        if isAdultVerified { return true }
        let outcome = await ageVerifier.requestOutcome()
        if outcome.isDetermination {
            ageStatus = outcome.persistedStatus
            defaults.set(ageStatus.rawValue, forKey: Self.ageStatusDefaultsKey)
            refreshGuardActiveSnapshot()
        }
        lastVerificationOutcome = outcome
        return isAdultVerified
    }

    /// User-facing message for the most recent verification attempt, or
    /// nil when verified (the toggle simply appears). Each failure mode
    /// is actionable and distinct.
    var verificationFeedbackMessage: String? {
        guard let outcome = lastVerificationOutcome else { return nil }
        switch outcome {
        case .verifiedAdult:
            return nil
        case .notAdult:
            return "Your declared age range is under 18, so sensitive-content warnings stay on for this device."
        case .declined:
            return "You chose not to share your age range, so sensitive-content warnings stay on. You can verify any time from Settings."
        case .failed(.ageRangeNotAvailable):
            return "Your Apple Account doesn't have an age range available to share yet. Add one in Settings › [your name] › Personal Information › Age Range for Apps, then try again."
        case .failed(.configuration):
            return "Apple's age check couldn't run because this copy of Enter Space is missing its age-verification configuration. Please update the app — if that doesn't help, contact support."
        case .failed(.unavailable):
            return "Apple's age check isn't available on this device. It requires iOS 26.2 or later."
        case .failed(.noPresenter):
            return "The age check couldn't be shown. Close any open dialogs and try again."
        case .failed(.other):
            return "Apple's age check didn't finish. Check your connection and try again."
        }
    }

    func clearVerificationOutcome() {
        lastVerificationOutcome = nil
    }

    /// Cache read only (never triggers analysis): true when ANY of `keys` has
    /// already analyzed `.sensitive`. Powers the shared gallery bulk-block.
    func anySensitive(in keys: [String]) -> Bool {
        keys.contains { verdicts[$0] == .sensitive }
    }
}

// MARK: - SensitiveContentPolicy conformance (shared MediaStream component)

/// Adapts Enter Space's age-verification guard to the MediaStream
/// `SensitiveContentPolicy` seam so the shared SwiftUI shield consumes the SAME
/// policy object Ari injects. Age verification (Declared Age Range) stays
/// app-side; only the presentation + decision logic are shared. Enter Space's
/// reveal policy never offers the verify-age-from-shield affordance.
extension SensitiveMediaGuard: SensitiveContentPolicy {
    var canReveal: Bool { canRevealSensitiveContent }
    /// Wired through to the real undetermined-age + verifier-available gate
    /// (build 861). Previously hard-`false`, which is why an UNVERIFIED-but-
    /// VERIFIABLE adult got `.sensitiveNoReveal` (a dead-end blur with neither
    /// a reveal nor a "Verify Age to Reveal" button).
    var canRequestVerificationFromShield: Bool { canRequestAgeVerificationFromShield }
}

// MARK: - Gallery seam (placeholder image for flagged media)

/// Platform image type without depending on MediaStream's PlatformImage
/// typealias (this file also compiles into the FileProvider extension
/// targets, which don't link MediaStream). Same underlying types.
#if canImport(UIKit)
typealias ESPlatformImage = UIImage
#elseif canImport(AppKit)
typealias ESPlatformImage = NSImage
#endif

extension SensitiveMediaGuard {

    /// Gate an already-decoded gallery image. OVERLAY-NOT-BAKED (build 862):
    /// the gallery now lays a SwiftUI blur OVERLAY over the REAL pixels (see
    /// `makeOverlayController`), so this seam no longer bakes a blurred bitmap.
    /// It ANALYZES the image (populating the session verdict cache + the
    /// disk-cacheability state the no-disk-persist guarantee relies on) and
    /// returns the REAL image unchanged. The on-screen blur is the overlay; the
    /// real pixels live only in memory (visually covered) and are NEVER written
    /// to the disk thumbnail cache while shielded (diskCacheKey == nil).
    ///
    /// Returning the real bitmap here is safe because the gallery cell always
    /// draws the overlay on top until a verified adult reveals — at which point
    /// the overlay is removed and the (already on-screen) real image shows
    /// INSTANTLY with no rebuild.
    func gatedGalleryImage(key: String, _ image: ESPlatformImage?) async -> ESPlatformImage? {
        guard let image, isGuardActive else { return image }
        if isRevealed(key) && canRevealSensitiveContent { return image }
        // Bounded decode for analysis (≤2048 px) so a full-res 48 MP image
        // doesn't blow ~190 MB into the SCA path (QA round-5 #7). Analysis
        // populates verdicts[key] + the disk-cacheable set; the overlay reads
        // the verdict to decide whether to blur. We return the REAL image
        // either way — the overlay (not a baked bitmap) does the covering.
        let verdict: SensitiveContentVerdict
        if let cg = Self.boundedCGImage(from: image) {
            verdict = await self.verdict(forKey: key, image: cg)
        } else {
            verdict = .analysisFailed // undecodable for analysis → fail closed
        }
        // Track fail-closed keys transiently so the overlay shields them even
        // though `.analysisFailed` is never written to `verdicts` (retryable).
        if verdict == .analysisFailed {
            galleryAnalysisFailedKeys.insert(key)
        } else {
            galleryAnalysisFailedKeys.remove(key)
        }
        let presentation = SensitiveShieldPresentation.decide(
            verdict: verdict,
            guardActive: isGuardActive,
            revealed: isRevealed(key),
            canReveal: canRevealSensitiveContent,
            canRequestVerification: canRequestAgeVerificationFromShield
        )
        logShieldDecision(key: key, verdict: verdict, presentation: presentation)
        return image
    }

    /// Overlay verdict for the gallery cell / slideshow (build 862). Reads the
    /// SESSION verdict cache (analysis already ran via `gatedGalleryImage` /
    /// `gatedGalleryVideoPoster` before the real image was handed to the
    /// gallery) and the reveal state — returns `.shielded` while the item must
    /// be blurred, `.none` once safe / revealed / guard inactive. Pure cache
    /// read; never triggers analysis.
    func overlayVerdict(forGateKey key: String) -> SensitiveOverlayVerdict {
        guard isGuardActive else { return .none }
        if isRevealed(key) && canRevealSensitiveContent { return .none }
        switch verdicts[key] {
        case .sensitive:          return .shielded(isError: false)
        case .analysisFailed:     return .shielded(isError: true)
        case .safe:               return .none
        case .none:
            // No cached determination: fail CLOSED only if a prior analysis
            // actually FAILED (retryable error). A not-yet-analyzed item shows
            // no overlay until its verdict resolves (the gate analyzes BEFORE
            // handing the gallery the real image, so this window is brief).
            return galleryAnalysisFailedKeys.contains(key) ? .shielded(isError: true) : .none
        }
    }

    /// The shared overlay controller for this guard (build 862). Reused across
    /// gallery presentations so its `@ObservedObject` identity is stable. Lazily
    /// built and republished whenever the guard publishes (reveal / revealAll /
    /// age status) so the gallery overlay un-blurs live. Storage lives in the
    /// main class declaration (`_overlayController` / `_overlayControllerCancellable`).
    func sharedOverlayController() -> SensitiveOverlayController {
        if let existing = _overlayController { return existing }
        let controller = makeOverlayController()
        _overlayController = controller
        _overlayControllerCancellable = objectWillChange.sink { [weak controller] _ in
            Task { @MainActor in controller?.notifyChanged() }
        }
        return controller
    }

    /// Build the type-erased overlay controller the MediaStream gallery
    /// consumes (blur-overlay-not-baked). Closures capture `self` on the main
    /// actor; the controller republishes (`notifyChanged`) whenever reveal /
    /// age state changes so the gallery un-blurs instantly. The same disk-cache
    /// safety the rest of the guard enforces is exposed via `diskPersistable`.
    func makeOverlayController() -> SensitiveOverlayController {
        SensitiveOverlayController(
            overlayVerdict: { [weak self] key in
                self?.overlayVerdict(forGateKey: key) ?? .none
            },
            diskPersistable: { [weak self] key in
                self?.isDiskCacheable(forKey: key) ?? true
            },
            canRevealKey: { [weak self] key in
                guard let self else { return false }
                return self.overlayVerdict(forGateKey: key).isShielded && self.canRevealSensitiveContent
            },
            canVerifyKey: { [weak self] key in
                guard let self else { return false }
                return self.overlayVerdict(forGateKey: key).isShielded && self.canRequestAgeVerificationFromShield
            },
            revealKey: { [weak self] key in self?.reveal(key) },
            revealAllAction: { [weak self] in self?.revealAll() },
            requestVerification: { [weak self] in
                await self?.requestAdultVerification() ?? false
            },
            isActive: { [weak self] in self?.isGuardActive ?? false }
        )
    }

    /// Root-cause instrumentation (build 861): record exactly why the gallery
    /// shield resolved to the presentation it did, so a device `log show` proves
    /// whether an undetermined adult lands on `.sensitiveVerifyAge` (button) or
    /// `.sensitiveNoReveal` (the reported dead-end blur), and whether the real
    /// Declared-Age-Range verifier is available on the device.
    func logShieldDecision(key: String,
                           verdict: SensitiveContentVerdict,
                           presentation: SensitiveShieldPresentation) {
        Self.scaLogger.notice(
            "🛡️ [sca] gallery shield key=\(LogRedaction.text(key), privacy: .public) verdict=\(LogRedaction.text(String(describing: verdict)), privacy: .public) ageStatus=\(LogRedaction.text(self.ageStatus.rawValue), privacy: .public) isAdultVerified=\(LogRedaction.text(self.isAdultVerified), privacy: .public) canReveal=\(LogRedaction.text(self.canRevealSensitiveContent), privacy: .public) canRequestVerification=\(LogRedaction.text(self.canRequestAgeVerificationFromShield), privacy: .public) verifierAvailable=\(LogRedaction.text(self.isAgeVerifierAvailable), privacy: .public) → \(LogRedaction.text(String(describing: presentation)), privacy: .public)"
        )
    }

    /// Video gallery seam (QA round-5 #4): gate a video by its decoded
    /// POSTER FRAME via `verdictForVideo`, returning either the supplied
    /// poster thumbnail untouched (safe/revealed) or a blurred+labeled copy
    /// of it (flagged/failed). `posterImage` is the already-rendered video
    /// thumbnail the gallery would otherwise show; `videoURL` is the local
    /// decrypted/streamable file the analyzer extracts a frame from. When
    /// the URL is unavailable we fall back to analyzing the poster bitmap
    /// itself so videos are never left UNPROTECTED (the bug this fixes).
    func gatedGalleryVideoPoster(
        key: String, poster posterImage: ESPlatformImage?, videoURL: URL?
    ) async -> ESPlatformImage? {
        guard let posterImage, isGuardActive else { return posterImage }
        let verdict: SensitiveContentVerdict
        if let videoURL {
            verdict = await verdictForVideo(forKey: key, url: videoURL)
        } else if let cg = Self.cgImage(from: posterImage) {
            // No file handle (remote-only) — analyze the poster pixels so
            // the video still gets a verdict instead of passing unchecked.
            verdict = await self.verdict(forKey: key, image: cg)
        } else {
            verdict = .analysisFailed // fail closed
        }
        // OVERLAY-NOT-BAKED (build 862): analysis above populated verdicts[key];
        // the gallery cell lays a blur OVERLAY over the REAL poster, so we
        // return the real poster here. A flagged video still never PLAYS until
        // revealed — that gate lives in the gallery host / item video route, not
        // in the poster bitmap.
        _ = verdict
        return posterImage
    }

    nonisolated static func cgImage(from image: ESPlatformImage) -> CGImage? {
        #if canImport(UIKit)
        if let cg = image.cgImage { return cg }
        // CIImage-backed UIImages (UIImage(ciImage:) — produced by Core
        // Image decode paths like thumbnailing and RAW handling) have NO
        // cgImage. Returning nil here made gatedGalleryImage fail closed
        // and shield-placeholder TONS of perfectly safe gallery media
        // (the build-851 "gray circle/slash everywhere" bug). Render the
        // image through UIGraphicsImageRenderer to obtain real bitmap
        // pixels for analysis instead.
        let size = image.size
        guard size.width > 0, size.height > 0 else { return nil }
        let format = UIGraphicsImageRendererFormat()
        format.scale = image.scale > 0 ? image.scale : 1
        format.opaque = false
        let rendered = UIGraphicsImageRenderer(size: size, format: format).image { _ in
            image.draw(in: CGRect(origin: .zero, size: size))
        }
        return rendered.cgImage
        #elseif canImport(AppKit)
        var rect = CGRect(origin: .zero, size: image.size)
        return image.cgImage(forProposedRect: &rect, context: nil, hints: nil)
        #endif
    }

    /// Memory-bounded CGImage for the ANALYSIS / blur paths (QA round-5 #7,
    /// crash prevention): a full-res 48 MP gallery image decodes to ~190 MB
    /// of RGBA. The analyzer is reliable on a bounded thumbnail, and the
    /// blurred shield is rendered at ≤1024 px anyway, so neither path needs
    /// the full bitmap. Downsamples through ImageIO when the source exceeds
    /// `maxPixelSize`; otherwise returns the plain CGImage.
    nonisolated static func boundedCGImage(
        from image: ESPlatformImage, maxPixelSize: Int = analysisMaxPixelSize
    ) -> CGImage? {
        guard let full = cgImage(from: image) else { return nil }
        let maxSide = max(full.width, full.height)
        guard maxSide > maxPixelSize else { return full }
        #if canImport(UIKit)
        guard let data = UIImage(cgImage: full).jpegData(compressionQuality: 0.9)
                ?? UIImage(cgImage: full).pngData() else { return full }
        #elseif canImport(AppKit)
        let rep = NSBitmapImageRep(cgImage: full)
        guard let data = rep.representation(using: .jpeg, properties: [:]) else { return full }
        #endif
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return full }
        let opts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
            kCGImageSourceShouldCacheImmediately: false,
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, opts as CFDictionary) ?? full
    }

    /// Shared analysis pixel bound (matches the system analyzer's own cap).
    nonisolated static let analysisMaxPixelSize = 2_048

    /// A heavily-but-SMOOTHLY blurred copy of the real thumbnail with an
    /// eye.slash badge + "Sensitive" label baked in. Now delegates to the
    /// shared `SensitiveBlurRenderer` (MediaStream) so Enter Space and Ari
    /// produce the IDENTICAL smooth-blur interstitial — the old Enter
    /// Space-local CIGaussianBlur + badge drawing is deleted.
    nonisolated static func blurredSensitiveImage(from image: ESPlatformImage) -> ESPlatformImage {
        SensitiveBlurRenderer.blurredImage(from: image, isError: false)
    }
}

// MARK: - Shield view modifier (shared MediaStream component)
//
// Enter Space's per-item shield now delegates to the UNIFIED SwiftUI component
// in MediaStream (sensitiveContentShield). The old Enter Space-local
// SensitiveContentShieldModifier (which duplicated the decision table + the
// blurred-interstitial card) is DELETED — both apps now present identically.

extension View {
    /// Guards this media view with the shared sensitive-content interstitial.
    /// `key` must be stable per item (remote:path string); `dataProvider`
    /// supplies the PLAINTEXT image bytes and only runs when the guard is
    /// active. `compact` drops the text/button for tiny row thumbnails.
    func sensitiveContentShield(key: String,
                                cornerRadius: CGFloat = 8,
                                compact: Bool = false,
                                dataProvider: @escaping @Sendable () async -> Data?) -> some View {
        sensitiveContentShield(key: key,
                               policy: SensitiveMediaGuard.shared,
                               cornerRadius: cornerRadius,
                               compact: compact,
                               dataProvider: dataProvider)
    }
}

