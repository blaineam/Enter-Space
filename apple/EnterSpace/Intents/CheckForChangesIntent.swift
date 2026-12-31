//
//  CheckForChangesIntent.swift
//  Enter Space
//
//  "Check for Changes" for Shortcuts. iOS cannot be told by a server that a
//  remote file changed (Enter Space has no server), so a Shortcuts personal
//  automation is the user's own trigger: for example "When Beorg is opened,
//  run Check for Changes". The Files extension then re-lists recently used
//  folders and tells Files about new versions of files it has downloaded.
//

import AppIntents
import Foundation

@available(iOS 16.0, macOS 13.0, *)
struct CheckForChangesIntent: AppIntent {
    static var title: LocalizedStringResource = "Check for Changes"
    static var description = IntentDescription(
        "Looks for files that changed on your storage and updates their copies in the Files app. Run it from an automation, for example when you open an app that edits your files.")
    static var openAppWhenRun: Bool = false

    func perform() async throws -> some IntentResult & ReturnsValue<Bool> {
        try IntentPlan.require()
        let requested = await FileProviderNudge.checkForChanges(automatic: false)
        return .result(value: requested)
    }
}
