//
//  FileChangeWatcher.swift
//  Enter Space
//
//  Watches a local directory for file system changes using FSEvents (macOS only).
//  Used to trigger scheduled syncs in real-time when the source folder changes,
//  instead of waiting for the next scheduled time interval.
//

#if os(macOS)
import Foundation
import CoreServices

/// Watches a local directory recursively for file system changes using FSEvents.
/// Sandbox-compliant when the caller has already acquired a security-scoped
/// bookmark for the watched path.
///
/// The callback receives the specific file paths that changed (files only, not
/// directories), filtered to exclude AppleDouble metadata and .DS_Store files.
///
/// Debounce is enforced here, in `debounceSeconds`, NOT by the FSEvents
/// `latency` argument. FSEvents' latency is only a coalescing *hint*: fseventsd
/// flushes a stream early whenever its internal buffer fills, which on a watch
/// rooted at an entire home folder happens within seconds no matter how large a
/// latency is requested. Passing the user's debounce straight through as
/// latency therefore did nothing — a sync configured with a 1-hour debounce
/// re-ran every few seconds. We now ask FSEvents for a short latency (cheap
/// kernel-side coalescing) and throttle deliveries ourselves so at most one
/// callback fires per `debounceSeconds`, accumulating every path seen in
/// between.
final class FileChangeWatcher {
    private var stream: FSEventStreamRef?
    private let onChange: ([String]) -> Void
    /// Background queue that drains FSEvents callbacks. The callback used to run
    /// on the main queue, which froze the UI (including the menu bar) when many
    /// events arrived at once — each event triggered a `URL(fileURLWithPath:)`
    /// → `lstat` round-trip that piled up. Now we parse off-main and only hop
    /// onto main when delivering the (small) `onChange` payload.
    private let eventQueue = DispatchQueue(label: "com.enterspace.fileChangeWatcher", qos: .utility)

    /// Minimum seconds between two `onChange` deliveries.
    private let debounceSeconds: TimeInterval
    /// Serialises `pendingPaths` / `lastDelivery` / `deliveryScheduled` / `stopped`.
    private let throttleQueue = DispatchQueue(label: "com.enterspace.fileChangeWatcher.throttle")
    private var pendingPaths: Set<String> = []
    private var lastDelivery: Date = .distantPast
    private var deliveryScheduled = false
    private var stopped = false

    /// Longest FSEvents latency we ever request. Kernel-side coalescing past a
    /// couple of seconds buys nothing once our own throttle is doing the real
    /// debouncing, and a large value makes the stream's behaviour harder to
    /// reason about (it is honoured only until the buffer fills).
    private static let maxStreamLatency: CFTimeInterval = 2.0

    /// - Parameters:
    ///   - path: The directory path to watch (must be accessible within the app sandbox).
    ///   - debounceSeconds: Minimum seconds between two `onChange` deliveries.
    ///     Paths seen during the window are accumulated and delivered together.
    ///   - onChange: Called on the main thread with the list of changed file paths.
    init(path: String, debounceSeconds: TimeInterval = 2.0, onChange: @escaping ([String]) -> Void) {
        self.onChange = onChange
        self.debounceSeconds = max(0, debounceSeconds)
        startStream(path: path, latency: min(Self.maxStreamLatency, max(0.5, debounceSeconds)))
    }

    deinit {
        stopStream()
    }

    func stop() {
        throttleQueue.async { [weak self] in
            guard let self else { return }
            self.stopped = true
            self.pendingPaths.removeAll()
        }
        stopStream()
    }

    // MARK: - Throttled delivery

    /// Accumulates a batch of changed paths and schedules a delivery no sooner
    /// than `debounceSeconds` after the previous one.
    private func enqueue(_ paths: [String]) {
        throttleQueue.async { [weak self] in
            guard let self, !self.stopped else { return }
            self.pendingPaths.formUnion(paths)
            // A delivery is already pending — this batch rides along with it.
            guard !self.deliveryScheduled else { return }
            let elapsed = Date().timeIntervalSince(self.lastDelivery)
            let delay = max(0, self.debounceSeconds - elapsed)
            self.deliveryScheduled = true
            self.throttleQueue.asyncAfter(deadline: .now() + delay) { [weak self] in
                self?.flush()
            }
        }
    }

    /// Must run on `throttleQueue`.
    private func flush() {
        deliveryScheduled = false
        guard !stopped else {
            pendingPaths.removeAll()
            return
        }
        let batch = pendingPaths
        pendingPaths.removeAll()
        lastDelivery = Date()
        guard !batch.isEmpty else { return }
        let delivered = Array(batch)
        DispatchQueue.main.async { [weak self] in
            self?.onChange(delivered)
        }
    }

    // MARK: - Private

    private func startStream(path: String, latency: CFTimeInterval) {
        let pathsToWatch = [path] as CFArray

        // Pass `self` as unretained — the watcher dict in ScheduledSyncManager
        // keeps it alive, so the pointer stays valid for the stream's lifetime.
        var context = FSEventStreamContext(
            version: 0,
            info: Unmanaged.passUnretained(self).toOpaque(),
            retain: nil,
            release: nil,
            copyDescription: nil
        )

        let callback: FSEventStreamCallback = { _, info, numEvents, eventPaths, eventFlags, _ in
            guard let info else { return }
            let watcher = Unmanaged<FileChangeWatcher>.fromOpaque(info).takeUnretainedValue()

            // With kFSEventStreamCreateFlagUseCFTypes, eventPaths is a CFArray of CFString.
            let cfPaths = Unmanaged<CFArray>.fromOpaque(eventPaths).takeUnretainedValue() as NSArray
            var changedPaths: [String] = []
            for i in 0..<numEvents {
                guard let path = cfPaths[i] as? String else { continue }
                let flags = eventFlags[i]
                // Only include individual file events — skip directory-level coalesced events
                guard flags & UInt32(kFSEventStreamEventFlagItemIsFile) != 0 else { continue }
                // Pure-string parse — `URL(fileURLWithPath:)` triggers an lstat
                // and blocked the main thread when bursts of events arrived.
                let name = (path as NSString).lastPathComponent
                // Skip AppleDouble metadata files and .DS_Store
                guard !name.hasPrefix("._"), name != ".DS_Store" else { continue }
                changedPaths.append(path)
            }

            guard !changedPaths.isEmpty else { return }
            // Hand off to the throttle rather than calling onChange directly —
            // fseventsd delivers far more often than the requested latency on a
            // busy tree, and every delivery here costs a full sync pass.
            watcher.enqueue(changedPaths)
        }

        let flags = UInt32(
            kFSEventStreamCreateFlagUseCFTypes |
            kFSEventStreamCreateFlagIgnoreSelf |  // don't fire for our own writes
            kFSEventStreamCreateFlagFileEvents    // per-file granularity
        )

        guard let newStream = FSEventStreamCreate(
            kCFAllocatorDefault,
            callback,
            &context,
            pathsToWatch,
            FSEventStreamEventId(kFSEventStreamEventIdSinceNow),
            latency,
            flags
        ) else {
            print("⚠️ FileChangeWatcher: failed to create FSEventStream for \(path)")
            return
        }

        FSEventStreamSetDispatchQueue(newStream, eventQueue)
        FSEventStreamStart(newStream)
        stream = newStream
        print("👁️ FileChangeWatcher: watching \(path) (stream latency \(latency)s, debounce \(debounceSeconds)s)")
    }

    private func stopStream() {
        guard let stream else { return }
        FSEventStreamStop(stream)
        FSEventStreamInvalidate(stream)
        FSEventStreamRelease(stream)
        self.stream = nil
    }
}
#endif
