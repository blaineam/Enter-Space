//
//  WatchPasscodePadView.swift
//  EnterSpaceWatch
//
//  The hidden-content numeric pad — REWORKED FROM SCRATCH (Group D, build
//  882, after three failed attempts). One full-screen, safe-area-respecting
//  layout that fits the title + entry dots + the 1-9/0 grid + a visible SAVE
//  button on ONE Apple Watch Ultra 3 (49mm) screen with NO scrolling and NO
//  status-bar overlap:
//
//    • The whole pad is wrapped in a GeometryReader and laid out with a
//      VStack inside the SAFE AREA (`.safeAreaPadding`-equivalent via the
//      proxy's safeAreaInsets), so the watchOS status bar (time + indicators)
//      never sits on top of the title or the top key row — the recurring
//      "content under the status bar" bug.
//    • The 1-9/0 digit buttons are SIZED to the available vertical space
//      (GeometryReader → per-key height), so all ten digits fit and stay
//      tappable on the 49mm panel without a ScrollView.
//    • The SAVE / confirm action is a DEDICATED, always-visible button at the
//      bottom of the safe area — never below the fold, never hidden behind
//      the keypad.
//
//  FLOWS (all gated by the pure logic in WatchSyncKit so the UI can't drift):
//    .verify        — enter the code to reveal hidden items (Unlock).
//    .set           — first-time set: enter → confirm re-entry → Save.
//    .change        — CHANGE an existing code: enter CURRENT (verified) →
//                     enter new → confirm new → Save  (C2: proves the current).
//    .removeVerify  — REMOVE an existing code: enter CURRENT (verified) →
//                     Remove (C2: proves the current).
//

import SwiftUI

struct WatchPasscodePadView: View {

    enum Mode: Equatable {
        case verify
        case set
        case change
        case removeVerify
    }

    let mode: Mode
    /// Called on a confirmed correct verify, a successful set/change, or a
    /// confirmed removal.
    var onSuccess: () -> Void = {}
    /// 891: explicit dismissal hook. When the pad is presented as a chrome-free
    /// OVERLAY (no sheet/cover, so no system close button), the host passes this
    /// to tear the overlay down. Falls back to the environment `dismiss` when
    /// presented modally (e.g. the Screenshot demo).
    var onClose: (() -> Void)? = nil

    @Environment(\.dismiss) private var dismiss

    private func close() {
        if let onClose { onClose() } else { dismiss() }
    }

    /// Phases across all flows. `.current` collects the existing code first
    /// (change / remove), `.enter` collects the new/only code, `.confirm`
    /// re-enters it.
    private enum Phase { case current, enter, confirm }

    @State private var digits: String = ""
    @State private var currentEntry: String = ""  // verified existing code (.change/.removeVerify)
    @State private var firstEntry: String = ""     // new code captured in .enter
    @State private var phase: Phase
    @State private var errorText: String?

    private let maxDigits = WatchHiddenPasscodeStore.maxDigits
    private let minDigits = WatchHiddenPasscodeStore.minDigits

    init(mode: Mode, onSuccess: @escaping () -> Void = {}, onClose: (() -> Void)? = nil) {
        self.mode = mode
        self.onSuccess = onSuccess
        self.onClose = onClose
        // Change / remove start by collecting the CURRENT code.
        switch mode {
        case .change, .removeVerify:
            _phase = State(initialValue: .current)
        case .set, .verify:
            _phase = State(initialValue: .enter)
        }
    }

    var body: some View {
        // RESPECT THE SAFE AREA NATIVELY (4th rework). We do NOT use
        // `.ignoresSafeArea()` and we do NOT add a NavigationStack title that
        // would sit under the watchOS status bar / time. The GeometryReader's
        // height is ALREADY the safe height (the system has inset it below the
        // time + above the home indicator), so we simply budget THAT height:
        //
        //   custom in-content title + dots  (fixed)
        //   optional error line             (fixed when present)
        //   1-9 / 0 digit grid              (fills the remainder, sized to fit)
        //   SAVE / confirm button           (fixed, always on screen)
        //
        // Every piece is a fixed or proportional height summing to ≤ the safe
        // height, so there is NO scroll, NO overlap, and the SAVE button is
        // never pushed below the fold on the Ultra-3 49mm panel.
        // 897: FIXED 6-digit PIN that AUTO-ADVANCES on the 6th digit, so there
        // is NO submit button row at all — that whole row (which was clipping off
        // the bottom edge) is gone. The X close lives in the keypad's bottom-left
        // slot. We `.ignoresSafeArea()` and re-apply only the REAL status-bar
        // inset (read from the proxy) so the form sits right below the time with
        // no extra gap — escaping the host List's content inset that was pushing
        // it down.
        GeometryReader { proxy in
            let topSafe = max(proxy.safeAreaInsets.top, 0)
            let bottomSafe = max(proxy.safeAreaInsets.bottom, 2)
            let usableH = proxy.size.height - topSafe - bottomSafe
            let titleH: CGFloat = showsTitle ? 18 : 0
            let dotsH: CGFloat = 14
            let errorH: CGFloat = errorText != nil ? 13 : 0
            let spacing: CGFloat = 5
            // 4 keypad rows fill everything that isn't the title/dots/error.
            let keypadH = max(120, usableH - titleH - dotsH - errorH - spacing * 3)
            let keyHeight = max(30, min(62, (keypadH - 12) / 4))

            VStack(spacing: spacing) {
                if showsTitle {
                    Text(title)
                        .font(.system(size: 14, weight: .semibold))
                        .lineLimit(1)
                        .minimumScaleFactor(0.7)
                        .frame(height: titleH)
                        .accessibilityIdentifier("passcode-title")
                }

                dots.frame(height: dotsH)

                if let errorText {
                    Text(errorText)
                        .font(.system(size: 10))
                        .foregroundStyle(.red)
                        .lineLimit(1)
                        .minimumScaleFactor(0.7)
                        .frame(height: errorH)
                        .accessibilityIdentifier("passcode-error")
                }

                keypad(keyHeight: keyHeight)
            }
            .padding(.horizontal, 3)
            .padding(.top, topSafe + 2)
            .padding(.bottom, bottomSafe)
            .frame(width: proxy.size.width, height: proxy.size.height, alignment: .top)
        }
        .ignoresSafeArea()
    }

    /// Show a step title ONLY for multi-step flows that need the context; the
    /// plain unlock (`.verify`) shows none — the dots + keypad speak for it.
    private var showsTitle: Bool { mode != .verify }

    private var title: String {
        switch mode {
        case .verify: return "Enter Passcode"
        case .set: return phase == .enter ? "Set Passcode" : "Confirm Passcode"
        case .change:
            switch phase {
            case .current: return "Current Passcode"
            case .enter: return "New Passcode"
            case .confirm: return "Confirm New"
            }
        case .removeVerify: return "Confirm to Remove"
        }
    }

    private var submitLabel: String {
        switch mode {
        case .verify: return "Unlock"
        case .set: return phase == .enter ? "Next" : "Save"
        case .change:
            switch phase {
            case .current: return "Next"
            case .enter: return "Next"
            case .confirm: return "Save"
            }
        case .removeVerify: return "Remove"
        }
    }

    /// Fixed PIN length — entering the 6th digit auto-advances (no submit row).
    private var pinLength: Int { WatchHiddenPasscodeStore.maxDigits }   // 6

    private var dots: some View {
        HStack(spacing: 8) {
            ForEach(0..<pinLength, id: \.self) { i in
                Circle()
                    .fill(i < digits.count ? Color.accentColor : Color.secondary.opacity(0.3))
                    .frame(width: 8, height: 8)
            }
        }
        .accessibilityIdentifier("passcode-dots")
        .accessibilityValue("\(digits.count)")
    }

    // MARK: Keypad (digit buttons sized to available height)

    private func keypad(keyHeight: CGFloat) -> some View {
        // FIXED per-key height so the grid can't grow and push SAVE off-screen.
        // CRITICAL: we use .buttonStyle(.plain) with our OWN rounded-rect
        // background sized EXACTLY to keyHeight. (.bordered draws its material
        // at its own intrinsic height regardless of an outer .frame, which is
        // what made the rows OVERLAP in the prior attempts.) Now each cell is
        // precisely keyHeight tall, so 4 rows + 3 gaps never overlap.
        VStack(spacing: 4) {
            ForEach(0..<3, id: \.self) { row in
                HStack(spacing: 4) {
                    ForEach(1..<4, id: \.self) { col in
                        key("\(row * 3 + col)", height: keyHeight)
                    }
                }
            }
            HStack(spacing: 4) {
                // Bottom-left: CLOSE (replaces the removed submit row's X).
                cellButton(height: keyHeight, id: "passcode-cancel") {
                    close()
                } content: {
                    Image(systemName: "xmark")
                        .font(.system(size: min(17, keyHeight * 0.42)))
                        .foregroundStyle(.secondary)
                }
                key("0", height: keyHeight)
                cellButton(height: keyHeight, id: "passcode-delete") {
                    if !digits.isEmpty { digits.removeLast() }
                } content: {
                    Image(systemName: "delete.left")
                        .font(.system(size: min(18, keyHeight * 0.45)))
                }
            }
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    private func key(_ d: String, height: CGFloat) -> some View {
        cellButton(height: height, id: "passcode-key-\(d)") {
            guard digits.count < pinLength else { return }
            digits.append(d)
            errorText = nil
            // AUTO-ADVANCE: the 6th digit submits / advances the flow — no button.
            if digits.count == pinLength { submit() }
        } content: {
            Text(d)
                .font(.system(size: min(20, height * 0.5), weight: .medium))
        }
    }

    /// A keypad cell: a plain Button with an EXACT-height rounded background, so
    /// the cell occupies precisely `height` points and can never overlap a
    /// neighbouring row (the .bordered overlap bug).
    private func cellButton<Content: View>(
        height: CGFloat,
        id: String,
        action: @escaping () -> Void,
        @ViewBuilder content: () -> Content
    ) -> some View {
        Button(action: action) {
            content()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(Color.white.opacity(0.16)))
                .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
        .buttonStyle(.plain)
        .frame(maxWidth: .infinity, minHeight: height, maxHeight: height)
        .accessibilityIdentifier(id)
    }

    // MARK: Submit

    private func submit() {
        switch mode {
        case .verify:   submitVerify()
        case .set:      submitSet()
        case .change:   submitChange()
        case .removeVerify: submitRemove()
        }
    }

    private func submitVerify() {
        switch WatchHiddenPasscodeStore.verify(digits) {
        case .ok:
            onSuccess()
            close()
        case .notConfigured:
            errorText = "Set a passcode in Settings first."
            digits = ""
        default:
            errorText = "Incorrect passcode."
            digits = ""
        }
    }

    private func submitSet() {
        let step = phase == .enter
            ? WatchPasscodeSetFlow.enterStep(firstCode: digits)
            : WatchPasscodeSetFlow.confirmStep(firstCode: firstEntry, confirmCode: digits)
        switch step {
        case .invalidFormat(let message):
            errorText = message
            digits = ""
        case .advanceToConfirm:
            firstEntry = digits
            digits = ""
            phase = .confirm
            errorText = nil
        case .mismatch(let message):
            errorText = message
            digits = ""
            phase = .enter
            firstEntry = ""
        case .commit(let code):
            // First-time set — refuses if one already exists, but the change
            // UI routes existing-code changes through `.change`.
            if WatchHiddenPasscodeStore.setPasscode(code) == .ok {
                onSuccess()
                close()
            } else {
                errorText = "Couldn’t save passcode."
                digits = ""
                phase = .enter
                firstEntry = ""
            }
        }
    }

    private func submitChange() {
        switch phase {
        case .current:
            // C2: prove the CURRENT code before we let the user pick a new one.
            switch WatchHiddenPasscodeStore.verify(digits) {
            case .ok:
                currentEntry = digits
                digits = ""
                phase = .enter
                errorText = nil
            case .notConfigured:
                errorText = "No passcode is set."
                digits = ""
            default:
                errorText = "Incorrect current passcode."
                digits = ""
            }
        case .enter:
            switch WatchPasscodeSetFlow.enterStep(firstCode: digits) {
            case .invalidFormat(let message):
                errorText = message
                digits = ""
            case .advanceToConfirm:
                firstEntry = digits
                digits = ""
                phase = .confirm
                errorText = nil
            default:
                break
            }
        case .confirm:
            switch WatchPasscodeSetFlow.confirmStep(firstCode: firstEntry, confirmCode: digits) {
            case .mismatch(let message):
                errorText = message
                digits = ""
                phase = .enter
                firstEntry = ""
            case .commit(let code):
                // changePasscode re-verifies the current code at the store, so
                // the new code only lands when the current was proven (C2).
                if WatchHiddenPasscodeStore.changePasscode(current: currentEntry, new: code) == .ok {
                    onSuccess()
                    close()
                } else {
                    errorText = "Couldn’t change passcode."
                    digits = ""
                    phase = .current
                    firstEntry = ""
                    currentEntry = ""
                }
            default:
                break
            }
        }
    }

    private func submitRemove() {
        // C2: removing REQUIRES the current code.
        switch WatchHiddenPasscodeStore.removePasscode(verifying: digits) {
        case .ok:
            onSuccess()
            close()
        case .notConfigured:
            errorText = "No passcode is set."
            digits = ""
        default:
            errorText = "Incorrect passcode."
            digits = ""
        }
    }
}
