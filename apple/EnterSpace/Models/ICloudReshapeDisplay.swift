//
//  ICloudReshapeDisplay.swift
//  EnterSpace
//
//  The words and symbols the "Merge Split iCloud Backups" window shows for the
//  runner's state. Pulled out of `ICloudReshapeView` so they are plain values
//  a test can read, rather than logic buried in a view body.
//

import Foundation

#if os(macOS)

extension ICloudReshapeRunner.ProbeStage {
    /// SF Symbol for a probe row in this stage.
    var symbolName: String {
        switch self {
        case .waiting: return "circle.dotted"
        case .queuedBehind: return "clock.arrow.circlepath"
        case .readingTopLevel, .readingAppsFolder: return "arrow.triangle.2.circlepath"
        case .planned: return "checkmark.circle.fill"
        case .cancelled: return "slash.circle"
        case .skipped: return "minus.circle"
        case .timedOut: return "clock.badge.exclamationmark"
        case .notAttempted: return "questionmark.circle"
        }
    }
}

extension ICloudReshapeRunner.ProbeRow {
    /// What this row is doing, in a few words.
    var detail: String {
        let seen = entriesRead == 0
            ? ""
            : " — \(entriesRead) item\(entriesRead == 1 ? "" : "s")"
        switch stage {
        case .waiting: return "waiting"
        case .queuedBehind(let occupant):
            // Never "reading": nothing has been asked of this destination yet.
            return occupant.map { "waiting for ‘\($0)’ to finish" } ?? "waiting for the rclone queue"
        case .readingTopLevel: return "reading the top level\(seen)"
        case .readingAppsFolder: return "reading ‘Apps’\(seen)"
        case .planned: return "read\(seen)"
        case .cancelled: return "cancelled"
        case .skipped: return "no backup pair"
        case .timedOut: return "no answer — left unread"
        case .notAttempted: return "not read"
        }
    }

    /// "Ark — iCloud Drive · on another Mac".
    var secondaryLine: String {
        ICloudReshapeRunner.secondaryLine(remote: remoteLabel, path: destinationPath,
                                          onAnotherDevice: onAnotherDevice)
    }
}

extension ICloudReshapeRunner {
    /// "Ark — iCloud Drive", with a note when the folder lives on another Mac
    /// (the family of destination that is legitimately offline for days).
    nonisolated static func secondaryLine(remote: String, path: String, onAnotherDevice: Bool) -> String {
        var line = path.isEmpty ? remote : "\(remote) — \(path)"
        if onAnotherDevice { line += " · on another Mac" }
        return line
    }

    /// Something that reads or writes a remote is in progress, so nothing
    /// else that does may start.
    var isWorking: Bool { isRunning || isProbing || isSizing }

    /// The label beside the spinner while working.
    var workingLabel: String {
        isRunning ? "Repairing…" : (isProbing ? "Checking…" : "Measuring…")
    }

    /// The failure the window leads with, if the last repair stopped.
    var currentFailure: ICloudDestinationReshape.RepairFailure? {
        if case .failed(let failure) = phase { return failure }
        return nil
    }

    /// One sentence about what happens next, in place of a disabled button
    /// pretending to be one.
    var nextStepLine: String? {
        if isWorking { return nil }
        switch phase {
        case .idle:
            return "Checking reads your destinations and changes nothing. It takes a few seconds per destination."
        case .finished:
            return "Repaired. Check again to see the destinations in their new shape."
        default:
            break
        }
        if candidates.isEmpty { return nil }
        let repairable = repairableCandidates
        if repairable.isEmpty {
            return "None of these destinations can be repaired right now. Each one below says why, and nothing was changed anywhere."
        }
        if currentFailure != nil {
            return "The repair stopped part-way. Retry re-reads the destinations as they are now and then "
                + "carries on with only the work that is still outstanding — and stops, showing you why, if "
                + "that read refuses the destination."
        }
        return "One press repairs \(repairable.count == 1 ? "this destination" : "all \(repairable.count) destinations"). You can stop reading here — the details are for if you want them."
    }
}

#endif
