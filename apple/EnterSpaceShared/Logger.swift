//
//  Logger.swift
//  Enter Space
//
//  Created by Blaine Miller on 5/21/25.
//
import Foundation

import os.log

nonisolated struct Logger: @unchecked Sendable {
    let logger = os.Logger(subsystem: "com.blainemiller.ReSpace", category: "extension")
    private let logFileURL: URL
    /// Where this logger writes (tests check the XCTest host never writes the App Group log).
    var fileURL: URL { logFileURL }
    private let enabled = true
    private let queue = DispatchQueue(label: "com.blainemiller.ReSpace.Logger")
    
    init(logFileURL: URL) {
        self.logFileURL = logFileURL
        do {
            try FileManager.default.createDirectory(
                at: logFileURL.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            rotateLogIfTooLarge(logFileURL)
        } catch {
            Swift.print("Logger: Failed to create directory for log file: \(error)")
        }
        NSSetUncaughtExceptionHandler { exception in
            let timestamp = ISO8601DateFormatter().string(from: Date())
            let message = "Uncaught exception: \(String(describing: exception))"
            os.Logger(subsystem: "com.blainemiller.ReSpace", category: "extension").fault("[\(timestamp, privacy: .public)] \(message, privacy: .public)")
            let output = "[\(timestamp)] \(message)\n"
            do {
                guard let data = output.data(using: .utf8) else {
                    Swift.print("Logger: Failed to convert output to UTF-8 data")
                    return
                }
                guard let crashLogUrl = appGroupUrl?.appending(path: "crash.log") else {
                    Swift.print("Logger: Failed to access crash.log URL")
                    return
                }
                if FileManager.default.fileExists(atPath: crashLogUrl.path()) {
                    let fileHandle = try FileHandle(forWritingTo: crashLogUrl)
                    defer { fileHandle.closeFile() }
                    fileHandle.seekToEndOfFile()
                    fileHandle.write(data)
                } else {
                    try data.write(to: crashLogUrl)
                }
            } catch {
                Swift.print("Logger: Failed to write to log file: \(error)")
            }
        }
    }

    #if os(tvOS)
    /// Writes a line even with standard logging on. Apple TV has no crash
    /// reports to go on, so callers pass counts and byte sizes only.
    func record(_ message: String) {
        let output = "[\(Self.timestampString())] \(message)\n"
        logger.notice("\(message, privacy: .public)")
        queue.async {
            guard let data = output.data(using: .utf8) else { return }
            if let handle = try? FileHandle(forWritingTo: self.logFileURL) {
                defer { try? handle.close() }
                _ = try? handle.seekToEnd()
                try? handle.write(contentsOf: data)
            } else {
                try? data.write(to: self.logFileURL)
            }
        }
    }
    #endif

    /// One shared timestamp formatter behind a lock.
    ///
    /// Allocating an `ISO8601DateFormatter` per call spins up ICU's entire
    /// date-symbol machinery every time (`udat_open` → `DateFormatSymbols` →
    /// `ures_getAllItemsWithFallback` resource loads). Because the file-change
    /// watcher logs per event and per copied file, that ran on a dozen threads
    /// at once and was one of the top allocators in the 17.8 GB sample —
    /// including the malloc-lock contention that stalled unrelated threads.
    /// Taking a lock costs microseconds next to building a formatter.
    private static let timestampFormatter = ISO8601DateFormatter()
    private static let timestampLock = NSLock()

    static func timestampString(_ date: Date = Date()) -> String {
        timestampLock.lock()
        defer { timestampLock.unlock() }
        return timestampFormatter.string(from: date)
    }

    func print(_ items: Any..., separator: String = " ", terminator: String = "\n") {
        // Standard logging keeps problems only and takes the user's file and
        // folder names out of them; Debug Logging keeps everything as written.
        guard let message = LogPrivacy.filtered(items.map { "\($0)" }.joined(separator: separator)) else { return }
        let timestamp = Self.timestampString()
        let output = "[\(timestamp)] \(message)\(terminator)"
        logger.info("[\(timestamp, privacy: .public)] \(message, privacy: .public)")
        if !enabled {
            return
        }
        queue.async {
            do {
                guard let data = output.data(using: .utf8) else {
                    Swift.print("Logger: Failed to convert output to UTF-8 data")
                    return
                }
                if FileManager.default.fileExists(atPath: self.logFileURL.path) {
                    let fileHandle = try FileHandle(forWritingTo: self.logFileURL)
                    let size = fileHandle.seekToEndOfFile()
                    if size > UInt64(logRotationSizeLimitBytes) {
                        // Rotate mid-run so a long session can't grow the log
                        // unbounded between launches.
                        fileHandle.closeFile()
                        rotateLogIfTooLarge(self.logFileURL)
                        try data.write(to: self.logFileURL)
                    } else {
                        defer { fileHandle.closeFile() }
                        fileHandle.write(data)
                    }
                } else {
                    try data.write(to: self.logFileURL)
                }
            } catch {
                Swift.print("Logger: Failed to write to log file: \(error)")
            }
        }
    }
}

nonisolated let sharedLogger: Logger = {
    #if os(tvOS)
    // tvOS: app group and Documents are not writable; use Library/Caches
    let containerURL = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
        ?? FileManager.default.temporaryDirectory
    let logFileURL = containerURL.appendingPathComponent("EnterSpace.log")
    #else
    let logFileURL: URL
    if LoggerTestHost.isActive {
        // An XCTest host is this same app binary running next to the user's real
        // instance, with the same App Group. Writing (and size-rotating) the live
        // EnterSpace.log from a test run mixes test noise into the user's log and
        // puts the host's very first statement — AppDelegate.init's print — at the
        // mercy of the shared container: a stalled stat there hung the macOS host
        // before XCTest could connect ("test runner hung before establishing
        // connection", 2026-10-05). The test host logs to its own temp folder.
        logFileURL = LoggerTestHost.logDirectory.appendingPathComponent("EnterSpace.log")
    } else {
        let containerURL = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: ESAppGroup.id)
            ?? FileManager.default.temporaryDirectory
        logFileURL = containerURL.appendingPathComponent("Documents/EnterSpace.log")
        LogPrivacy.removeLogWrittenBeforeRedaction(at: logFileURL)
    }
    #endif
    return Logger(logFileURL: logFileURL)
}()

/// Whether this process is an app hosting an XCTest bundle, decided once at first log.
///
/// Several signals, because none is guaranteed on its own this early (the first
/// `print` runs in `AppDelegate.init`, before the test bundle loads): xcodebuild
/// sets `XCTestConfigurationFilePath`/`XCTestSessionIdentifier` for the host it
/// launches and injects `libXCTestBundleInject` — these are set by the test
/// runner, not by the scheme, so the sandboxed host still sees them — and once
/// XCTest is loaded `XCTestCase` resolves. App extensions never count: they
/// always log to the App Group exactly as before.
nonisolated enum LoggerTestHost {
    static let isActive: Bool = {
        guard Bundle.main.bundlePath.hasSuffix(".app") else { return false }
        let env = ProcessInfo.processInfo.environment
        if env["XCTestConfigurationFilePath"] != nil
            || env["XCTestBundlePath"] != nil
            || env["XCTestSessionIdentifier"] != nil
            || (env["DYLD_INSERT_LIBRARIES"] ?? "").contains("XCTestBundleInject") {
            return true
        }
        return NSClassFromString("XCTestCase") != nil
    }()

    /// Per-process temp folder for the test host's log (rotation still applies).
    static let logDirectory: URL = FileManager.default.temporaryDirectory
        .appendingPathComponent("EnterSpaceTestHostLogs", isDirectory: true)
}

nonisolated func print(_ items: Any..., separator: String = " ", terminator: String = "\n") {
    sharedLogger.print(items, separator: separator, terminator: terminator)
}

#if os(tvOS)
/// Evidence line in Library/Caches/EnterSpace.log: counts and sizes only,
/// never names or contents.
nonisolated func tvEvidenceLog(_ message: String) {
    sharedLogger.record(message)
}
#endif

// MARK: - Log privacy

/// What reaches EnterSpace.log.
///
/// By default the log is short and safe to hand to someone else: only lines
/// that report a problem are kept, and the names of the user's files and
/// folders are taken out of them (`LogRedaction`). Turning on Debug Logging
/// (Settings > Advanced) is the opt-in: every line is written, exactly as the
/// code wrote it, names included.
nonisolated enum LogPrivacy {

    /// Debug Logging is on, or this is a test host (its log is its own temp
    /// file, and tests read lines back from it).
    static var isVerbose: Bool { LoggerTestHost.isActive || LogRedaction.isVerbose }

    /// The line to write, or nil to write nothing.
    static func filtered(_ message: String) -> String? {
        if isVerbose { return message }
        return standard(message)
    }

    /// Standard logging's view of a line: nil unless it reports a problem,
    /// otherwise the line with names removed.
    static func standard(_ message: String) -> String? {
        guard LogRedaction.reportsProblem(message) else { return nil }
        // The hang watchdog's backtraces are symbol names, not the user's
        // names, and redacting "libswiftCore.dylib" would ruin them.
        if message.contains("[Hang]") { return message }
        return LogRedaction.redact(message)
    }

    /// Once, on the first launch of a version with standard logging: remove
    /// the log written before it, which is full of file names. Skipped while
    /// Debug Logging is on (that log was asked for).
    static func removeLogWrittenBeforeRedaction(at logFileURL: URL) {
        let key = "logPrivacy.removedOldLog.v1"
        guard !LoggerTestHost.isActive, let defaults = UserDefaults(suiteName: ESAppGroup.id),
              !defaults.bool(forKey: key) else { return }
        defaults.set(true, forKey: key)
        guard !defaults.bool(forKey: "debugModeEnabled") else { return }
        let previous = logFileURL.deletingLastPathComponent()
            .appendingPathComponent("\(logFileURL.deletingPathExtension().lastPathComponent).previous.log")
        try? FileManager.default.removeItem(at: logFileURL)
        try? FileManager.default.removeItem(at: previous)
    }
}

// MARK: - Main-thread hang watchdog

/// Logs a symbolicated main-thread backtrace to EnterSpace.log whenever the
/// main thread stops servicing its queue for >1 s, so UI freezes reported
/// from devices Instruments can't attach to (the Apple TV) still yield the
/// exact wedged call stack. A 100 ms heartbeat runs on the main queue; a
/// sidecar thread watches the heartbeat, and on a stall suspends the main
/// thread just long enough to frame-pointer-walk its stack into a
/// preallocated buffer (no allocation while suspended — malloc-lock safety),
/// then resumes it and symbolicates via dladdr. Raw image offsets are logged
/// alongside symbol names so stripped-Release frames can be atos'd against
/// the dSYM.
nonisolated final class MainThreadHangWatchdog: @unchecked Sendable {
    static let shared = MainThreadHangWatchdog()

    private let lock = NSLock()
    private var lastBeat: UInt64 = 0
    private var started = false

    private var mainThreadPort: thread_t = 0
    private var mainStackTop: UInt = 0
    private var mainStackBottom: UInt = 0

    private var beatTimer: DispatchSourceTimer?

    /// Hang threshold + follow-up capture points (seconds since stall start).
    private static let threshold: Double = 1.0
    private static let captureAt: [Double] = [1.0, 5.0, 20.0]
    private static let maxFrames = 64

    private static let timebase: mach_timebase_info_data_t = {
        var info = mach_timebase_info_data_t()
        mach_timebase_info(&info)
        return info
    }()

    private static func seconds(_ delta: UInt64) -> Double {
        Double(delta) * Double(timebase.numer) / Double(timebase.denom) / 1_000_000_000
    }

    /// Hang reports go to STDERR, not stdout.
    ///
    /// `StderrCapture` dup2()s only STDERR_FILENO to
    /// `<AppGroup>/Documents/stderr.log`, and a Finder-launched app has no
    /// stdout at all — so every `print` below was written to a discarded fd.
    /// The watchdog armed, detected the stall, suspended main, walked and
    /// symbolicated the stack, and then threw the answer away: in a shipped
    /// build there has never been a hang report to read. Verified against a
    /// live run's stderr.log, which contains neither `[Hang]` nor the launch
    /// banner. Unbuffered, because a hang often ends in a termination.
    private static func report(_ text: String) {
        fputs(text + "\n", stderr)
        fflush(stderr)
    }

    @MainActor
    func start() {
        guard !started else { return }
        started = true

        mainThreadPort = pthread_mach_thread_np(pthread_self())
        let stackAddr = UInt(bitPattern: pthread_get_stackaddr_np(pthread_self()))
        let stackSize = UInt(pthread_get_stacksize_np(pthread_self()))
        mainStackTop = stackAddr
        mainStackBottom = stackAddr >= stackSize ? stackAddr - stackSize : 0

        lock.lock(); lastBeat = mach_absolute_time(); lock.unlock()

        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now(), repeating: .milliseconds(100), leeway: .milliseconds(20))
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            self.lock.lock(); self.lastBeat = mach_absolute_time(); self.lock.unlock()
        }
        timer.resume()
        beatTimer = timer

        let thread = Thread { [weak self] in self?.watchLoop() }
        thread.name = "MainThreadHangWatchdog"
        thread.qualityOfService = .userInitiated
        thread.start()
        Self.report("[Hang] watchdog armed (threshold \(Self.threshold)s)")

        #if DEBUG
        // Self-test: ES_HANG_TEST=1 blocks main for 3 s shortly after launch
        // so the suspend/walk/symbolicate path can be verified end to end.
        if ProcessInfo.processInfo.environment["ES_HANG_TEST"] == "1" {
            DispatchQueue.main.asyncAfter(deadline: .now() + 5) {
                Self.report("[Hang] self-test: blocking main for 3s")
                Thread.sleep(forTimeInterval: 3)
                Self.report("[Hang] self-test: unblocked")
            }
        }
        #endif
    }

    private func watchLoop() {
        var frames = [UInt](repeating: 0, count: Self.maxFrames)
        var inHang = false
        var hangStart: UInt64 = 0
        var capturesDone = 0
        var lastLoop = mach_absolute_time()

        while true {
            usleep(200_000)
            let now = mach_absolute_time()
            let loopGap = Self.seconds(now &- lastLoop)
            lastLoop = now
            // Our own loop overslept → the whole process was suspended
            // (app backgrounded), not a main-thread hang. Rebaseline.
            if loopGap > 1.5 {
                lock.lock(); lastBeat = now; lock.unlock()
                inHang = false
                continue
            }

            lock.lock(); let beat = lastBeat; lock.unlock()
            let gap = Self.seconds(now &- beat)

            if gap >= Self.threshold {
                if !inHang {
                    inHang = true
                    hangStart = beat
                    capturesDone = 0
                }
                if capturesDone < Self.captureAt.count, gap >= Self.captureAt[capturesDone] {
                    capturesDone += 1
                    let n = captureMainThreadBacktrace(into: &frames)
                    logBacktrace(frames, count: n, stalledFor: gap, capture: capturesDone)
                }
            } else if inHang {
                inHang = false
                let total = Self.seconds(now &- hangStart)
                Self.report(String(format: "[Hang] main thread recovered after %.2fs", total))
            }
        }
    }

    /// Suspend main, FP-walk its stack into `frames`, resume. Absolutely no
    /// allocation or locking between suspend and resume.
    private func captureMainThreadBacktrace(into frames: inout [UInt]) -> Int {
        #if arch(arm64)
        // Strip any pointer-auth bits; user-space code addresses fit in 47 bits.
        let mask: UInt = (1 << 47) - 1
        var state = arm_thread_state64_t()
        var count = mach_msg_type_number_t(
            MemoryLayout<arm_thread_state64_t>.size / MemoryLayout<UInt32>.size)
        guard thread_suspend(mainThreadPort) == KERN_SUCCESS else { return 0 }
        let kr = withUnsafeMutablePointer(to: &state) { statePtr in
            statePtr.withMemoryRebound(to: natural_t.self, capacity: Int(count)) {
                thread_get_state(mainThreadPort, thread_state_flavor_t(ARM_THREAD_STATE64), $0, &count)
            }
        }
        var n = 0
        if kr == KERN_SUCCESS {
            frames[n] = UInt(state.__pc) & mask; n += 1
            let lr = UInt(state.__lr) & mask
            if lr != 0, n < Self.maxFrames { frames[n] = lr; n += 1 }
            var fp = UInt(state.__fp)
            while n < Self.maxFrames,
                  fp != 0, fp & 0x7 == 0,
                  fp >= mainStackBottom, fp + 16 <= mainStackTop,
                  let ptr = UnsafeRawPointer(bitPattern: fp) {
                let next = ptr.load(as: UInt.self)
                let ret = ptr.load(fromByteOffset: 8, as: UInt.self) & mask
                if ret == 0 { break }
                frames[n] = ret; n += 1
                if next <= fp { break }
                fp = next
            }
        }
        thread_resume(mainThreadPort)
        return n
        #else
        return 0
        #endif
    }

    private func logBacktrace(_ frames: [UInt], count: Int, stalledFor: Double, capture: Int) {
        var lines = [String(format: "[Hang] main thread stalled %.2fs — backtrace (capture %d):", stalledFor, capture)]
        if count == 0 {
            lines.append("  <capture failed>")
        }
        for i in 0..<count {
            lines.append("  #\(i) \(Self.symbolicate(frames[i]))")
        }
        Self.report(lines.joined(separator: "\n"))
    }

    private static func symbolicate(_ addr: UInt) -> String {
        var info = Dl_info()
        guard let ptr = UnsafeRawPointer(bitPattern: addr),
              dladdr(ptr, &info) != 0 else {
            return String(format: "0x%016lx ???", addr)
        }
        let image = info.dli_fname.map { (String(cString: $0) as NSString).lastPathComponent } ?? "?"
        let base = UInt(bitPattern: info.dli_fbase)
        var line = String(format: "0x%016lx %@ + 0x%lx", addr, image, addr &- base)
        if let sname = info.dli_sname {
            let saddr = UInt(bitPattern: info.dli_saddr)
            line += " (" + String(cString: sname) + String(format: " + %ld)", addr &- saddr)
        }
        return line
    }
}
