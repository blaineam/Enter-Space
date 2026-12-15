//
//  MenuBarAlert.swift
//  EnterSpace
//
//  Why this exists:
//
//  The whole macOS app lives inside a `MenuBarExtra` popover. SwiftUI's
//  `.alert(...)` and `.confirmationDialog(...)` modifiers misbehave inside
//  that popover — they try to attach as child windows of the popover,
//  which is itself an NSPanel that dismisses on focus loss. The moment
//  the dialog tries to take focus the popover closes, the dialog dies
//  with it, and the user clicks a Delete button that does nothing.
//
//  Fix: imperative AppKit-based alerts. `NSAlert.runModal()` creates a
//  proper app-modal window that is NOT a child of the popover, so it
//  stays up regardless of what happens to the menu bar UI. We also
//  call `NSApp.activate(...)` first so the alert isn't presented
//  behind a window the user can't see.
//
//  Usage is imperative — call from an action closure, no @State binding
//  to wrangle:
//
//      Button("Delete", role: .destructive) {
//          MenuBarAlert.confirm(
//              title: "Delete Serve?",
//              message: "This will stop the serve if running.",
//              confirmLabel: "Delete",
//              destructive: true
//          ) {
//              serveManager.deleteConfiguration(config)
//          }
//      }
//
//  Functions are macOS-only. iOS/tvOS continue to use SwiftUI alerts
//  (which work fine outside the menu-bar-popover trap).
//

#if os(macOS)
import AppKit

enum MenuBarAlert {

    // MARK: - Confirm (yes / no with optional destructive styling)

    /// Run a confirm/cancel modal alert. Calls `onConfirm` only if the
    /// user clicks the confirm button. Safe to call from any thread —
    /// dispatches to main if needed.
    static func confirm(
        title: String,
        message: String? = nil,
        confirmLabel: String = "OK",
        cancelLabel: String = "Cancel",
        destructive: Bool = false,
        onConfirm: @escaping () -> Void
    ) {
        runOnMain {
            let alert = makeAlert(
                title: title,
                message: message,
                style: destructive ? .warning : .informational
            )
            let confirmButton = alert.addButton(withTitle: confirmLabel)
            alert.addButton(withTitle: cancelLabel)
            if destructive {
                confirmButton.hasDestructiveAction = true
            }
            activateApp()
            let response = alert.runModal()
            if response == .alertFirstButtonReturn {
                onConfirm()
            }
        }
    }

    // MARK: - Info (single OK button)

    /// Show an informational alert with a single OK button.
    static func info(title: String, message: String? = nil) {
        runOnMain {
            let alert = makeAlert(title: title, message: message, style: .informational)
            alert.addButton(withTitle: "OK")
            activateApp()
            _ = alert.runModal()
        }
    }

    // MARK: - Error (critical styling, single OK)

    /// Show a critical-styled alert with a single OK button.
    static func error(title: String, message: String? = nil) {
        runOnMain {
            let alert = makeAlert(title: title, message: message, style: .critical)
            alert.addButton(withTitle: "OK")
            activateApp()
            _ = alert.runModal()
        }
    }

    // MARK: - Prompt (single-line text input)

    /// Show a prompt with a text field. Calls `onSubmit` with the
    /// entered string only if the user clicks the confirm button.
    static func prompt(
        title: String,
        message: String? = nil,
        placeholder: String = "",
        initialValue: String = "",
        confirmLabel: String = "OK",
        cancelLabel: String = "Cancel",
        onSubmit: @escaping (String) -> Void
    ) {
        runOnMain {
            let alert = makeAlert(title: title, message: message, style: .informational)
            let textField = NSTextField(frame: NSRect(x: 0, y: 0, width: 280, height: 24))
            textField.placeholderString = placeholder
            textField.stringValue = initialValue
            alert.accessoryView = textField
            alert.addButton(withTitle: confirmLabel)
            alert.addButton(withTitle: cancelLabel)
            activateApp()
            // Defer first-responder until after the alert's window is on
            // screen — setting it before runModal() doesn't stick.
            DispatchQueue.main.async {
                alert.window.makeFirstResponder(textField)
            }
            let response = alert.runModal()
            if response == .alertFirstButtonReturn {
                onSubmit(textField.stringValue)
            }
        }
    }

    // MARK: - Helpers

    private static func makeAlert(title: String, message: String?, style: NSAlert.Style) -> NSAlert {
        let alert = NSAlert()
        alert.messageText = title
        if let m = message { alert.informativeText = m }
        alert.alertStyle = style
        return alert
    }

    /// Bring the app to the foreground so the modal alert window
    /// surfaces above the (now-dismissed) menu bar popover.
    private static func activateApp() {
        NSApp.activate(ignoringOtherApps: true)
    }

    /// Marshal the call to the main thread. AppKit's modal runloop
    /// requires it; calling from a background thread otherwise either
    /// crashes or quietly never returns.
    private static func runOnMain(_ block: @escaping () -> Void) {
        if Thread.isMainThread {
            block()
        } else {
            DispatchQueue.main.async(execute: block)
        }
    }
}
#endif
