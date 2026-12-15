//
//  StderrCapture.swift
//  Enter Space
//
//  Persists the process's stderr to disk so Go runtime crashes are diagnosable.
//

import Foundation

/// Redirects the process's stderr into a file in the app group container.
///
/// The Go runtime inside Rclone.framework writes fatal-panic reports to
/// stderr only. librclone recovers panics inside RPC handlers, but a panic
/// on a background goroutine (sync job, VFS, server) is fatal — and in an
/// App Store build stderr goes nowhere, so all the crash report shows is a
/// SIGABRT raised from `runtime.raise_trampoline` with no panic message.
/// Capturing stderr on disk makes the next such crash diagnosable.
enum StderrCapture {
    /// Rotates the previous run's capture to `stderr.previous.log` (so a
    /// crashed run's panic report survives exactly one relaunch) and points
    /// stderr at a fresh `stderr.log` for this run. Call as the first thing
    /// at app launch, before any rclone use.
    static func start() {
        #if os(tvOS)
        // tvOS: app group and Documents are not writable; use Library/Caches
        // (same placement as Logger's log file).
        let dir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        #else
        guard let container = FileManager.default
            .containerURL(forSecurityApplicationGroupIdentifier: ESAppGroup.id) else { return }
        let dir = container.appendingPathComponent("Documents")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        #endif

        let current = dir.appendingPathComponent("stderr.log")
        let previous = dir.appendingPathComponent("stderr.previous.log")
        try? FileManager.default.removeItem(at: previous)
        try? FileManager.default.moveItem(at: current, to: previous)

        let fd = open(current.path, O_WRONLY | O_CREAT | O_APPEND, 0o600)
        guard fd >= 0 else { return }
        dup2(fd, STDERR_FILENO)
        close(fd)
        // Unbuffered so a crash can't swallow the tail of a panic report.
        setvbuf(stderr, nil, _IONBF, 0)
        fputs("[StderrCapture] \(ProcessInfo.processInfo.processName) pid \(getpid()) started \(ISO8601DateFormatter().string(from: Date()))\n", stderr)
    }
}
