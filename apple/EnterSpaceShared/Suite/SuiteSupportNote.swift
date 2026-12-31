//
//  SuiteSupportNote.swift
//  Enter Space
//

import SwiftUI

/// The optional-support note every paywall carries (same wording as `SuiteCopy.supportNote`).
enum SuiteSupportNote {
    static var string: String {
        String(localized: "Paid features are completely optional. This is one of more than 24 apps that one person makes as a hobby project, not as a full-time job. Your support funds new features and the fixes each new device and software update requires. If you find it useful, it is appreciated, and the app keeps working either way.")
    }
    static var text: Text { Text(verbatim: string) }
}
