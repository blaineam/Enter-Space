//
//  MediaMirrorWiring.swift
//  EnterSpaceShared
//
//  The two pieces of the mirror router that touch the outside world: the
//  rclone reachability probe and the MediaStream stream hook.
//

#if !FILE_PROVIDER_EXTENSION

import Foundation
import MediaStream

// MARK: - Probe

nonisolated enum MediaMirrorProbe {

    /// A probe slower than this counts as unreachable. Off-LAN, a LAN host
    /// usually fails fast (no route) — but some routers black-hole private
    /// addresses, and then only a timeout tells us.
    static let timeout: TimeInterval = 6

    private struct StatResponse: Decodable {}

    /// Round-trip of an rclone `operations/stat` on the root folder, or nil
    /// when it failed or timed out. rclone answers 200 for a reachable
    /// backend even when the object isn't a file, so any answer = reachable.
    static func stat(_ root: MediaMirrorRoot) async -> TimeInterval? {
        let started = Date()
        let ok: Bool = await withTaskGroup(of: Bool?.self) { group in
            group.addTask {
                do {
                    try await requestStat(root)
                    return true
                } catch {
                    return false
                }
            }
            group.addTask {
                try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first ?? false
        }
        return ok ? Date().timeIntervalSince(started) : nil
    }

    @MainActor
    private static func requestStat(_ root: MediaMirrorRoot) async throws {
        let opts: [String: Any] = ["fs": "\(root.remote):", "remote": root.path]
        let body = try JSONSerialization.data(withJSONObject: opts)
        let _: StatResponse? = try await Rclone.getInstance().requestAsync(
            queryString: "operations/stat", jsonData: body, timeout: timeout,
            decodeAs: StatResponse.self)
    }
}

// MARK: - MediaStream hook

nonisolated enum MediaMirrorStreamHook {

    static func install(_ router: MediaMirrorRouter) {
        RCStreamRouting.connectionLimit = { url in
            StreamConnectionPolicy.connectionLimit(for: url)
        }
        RCStreamRouting.candidates = { [router] url in
            router.loopbackCandidates(for: url)
        }
        RCStreamRouting.reportFailure = { [router] url in
            guard router.hasMirrors, let (remote, _) = MediaMirrorRouter.parseLoopback(url) else { return }
            router.reportFailure(remote: remote)
        }
        // A successful read clears a remote's failure state, but its
        // time-to-first-byte is NOT fed into the latency ranking: only the
        // mirror in use would collect those (much larger than a stat's RTT),
        // and the ranking would then flap to whichever mirror sat idle.
        RCStreamRouting.reportSuccess = { [router] url, _ in
            guard router.hasMirrors, let (remote, path) = MediaMirrorRouter.parseLoopback(url),
                  router.match(remote: remote, path: path) != nil else { return }
            router.reportSuccess(remote: remote, latency: nil)
        }
    }
}

// MARK: - Launch

/// One call per app launch (iOS/macOS app init, tvOS service start): route
/// loopback streams through mirrors, adopt the roamed mirror config, and
/// keep adopting as other devices edit it.
nonisolated enum MediaMirrorBootstrap {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var started = false
    nonisolated(unsafe) private static var observer: NSObjectProtocol?

    static func start() {
        lock.lock()
        guard !started else { lock.unlock(); return }
        started = true
        lock.unlock()

        MediaMirrorConfigStore.shared.adoptRoamedIfNewer()
        MediaMirrorRouter.install()
        observer = NotificationCenter.default.addObserver(
            forName: NSUbiquitousKeyValueStore.didChangeExternallyNotification,
            object: nil, queue: nil
        ) { note in
            guard MediaMirrorConfigStore.isMirrorChange(note) else { return }
            MediaMirrorConfigStore.shared.adoptRoamedIfNewer()
        }
        // Newly added mirrors need measuring before anything routes to them.
        NotificationCenter.default.addObserver(
            forName: .mediaMirrorsDidChange, object: nil, queue: nil
        ) { _ in
            MediaMirrorRouter.shared.probeAll(force: true)
        }
    }
}

#endif
