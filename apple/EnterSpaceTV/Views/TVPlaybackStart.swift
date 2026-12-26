//
//  TVPlaybackStart.swift
//  EnterSpaceTV
//
//  Watches a video or song from "load it" to "it is playing", so a start that
//  fails or never gets any data says so instead of leaving a black screen.
//  Used by the Theater player, the Files viewer and the Photos video player.
//

import AVFoundation
import MediaStream
import SwiftUI

/// Why a video or song is not playing. The strings are localization keys.
nonisolated enum TVPlaybackFailure: String, Equatable, Sendable {
    /// The app's local server is not serving HTTPS, so no stream can load.
    case serverNotSecure
    /// Nothing arrived for too long.
    case noData
    /// The player reported an error.
    case cannotOpen

    func titleKey(isAudio: Bool) -> String {
        isAudio ? "Can't play this audio" : "Can't play this video"
    }

    func messageKey(isAudio: Bool) -> String {
        switch self {
        case .serverNotSecure:
            return "Enter Space's secure local server isn't running. Quit the app and open it again."
        case .noData:
            return isAudio
                ? "The audio didn't start. No data is arriving from the storage."
                : "The video didn't start. No data is arriving from the storage."
        case .cannotOpen:
            return isAudio ? "This audio couldn't be opened." : "This video couldn't be opened."
        }
    }
}

/// What can be seen of a load at one moment. Any change is progress.
nonisolated struct TVPlaybackProgress: Equatable, Sendable {
    /// `AVPlayerItem.Status`, -1 before there is an item.
    var itemStatus = -1
    var playRequested = false
    var loadedEnd: Double = 0
    var position: Double = 0
    var contentLength: Int64 = 0
    var bufferedBytes: Int64 = 0
    /// Bytes are arriving from the server.
    var receiving = false
}

/// Decides, from samples of a load, whether to keep waiting. There is no total
/// limit: a slow load that keeps moving is never given up on.
nonisolated struct TVPlaybackStartMonitor: Sendable {
    nonisolated enum Verdict: Equatable, Sendable {
        case waiting
        /// Still loading, and long enough to say so.
        case slow
        /// No progress at all for `giveUpAfter`.
        case gaveUp
        case failed
        case started
    }

    /// Seconds without playback before "Still loading…".
    static let slowAfter: Double = 20
    /// Seconds without ANY progress before giving up. Longer than the stream
    /// engine's 60 s request timeout, so its own error arrives first.
    static let giveUpAfter: Double = 75

    private var elapsed: Double = 0
    private var idle: Double = 0
    private var last: TVPlaybackProgress?

    mutating func sample(_ progress: TVPlaybackProgress, started: Bool, failed: Bool,
                         interval: Double) -> Verdict {
        if failed { return .failed }
        if started { return .started }
        elapsed += interval
        if progress.receiving || (last != nil && last != progress) {
            idle = 0
        } else {
            idle += interval
        }
        last = progress
        if idle >= Self.giveUpAfter { return .gaveUp }
        return elapsed >= Self.slowAfter ? .slow : .waiting
    }
}

/// Samples a load every half second until it plays or fails, and keeps
/// watching for a failure afterwards.
@MainActor
final class TVPlaybackWatch {
    struct Subject {
        var item: AVPlayerItem?
        var player: AVPlayer?
        /// The streamed asset's URL, nil for a local file.
        var streamURL: URL?
        /// `play()` has been called.
        var playRequested: Bool
    }

    private static let interval: Double = 0.5

    private var task: Task<Void, Never>?
    private var failObserver: NSObjectProtocol?
    private weak var observedItem: AVPlayerItem?
    private var onFailure: ((TVPlaybackFailure, Error?, Int) -> Void)?

    /// `onSlow` turns "Still loading…" on and off. `onFailure` is called at
    /// most once, with the player's error and item status.
    func start(subject: @escaping () -> Subject?,
               onSlow: @escaping (Bool) -> Void,
               onFailure: @escaping (TVPlaybackFailure, Error?, Int) -> Void) {
        stop()
        self.onFailure = onFailure
        task = Task { [weak self] in
            var monitor = TVPlaybackStartMonitor()
            var started = false
            var slow = false
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: UInt64(Self.interval * 1_000_000_000))
                guard !Task.isCancelled, let self, let current = subject() else { return }
                self.observeFailure(of: current.item)
                let status = current.item?.status.rawValue ?? -1
                let failed = current.item?.status == .failed || current.player?.status == .failed
                let error = current.item?.error ?? current.player?.error
                if started {
                    if failed { self.report(.cannotOpen, error: error, status: status) }
                    continue
                }
                let playing = current.playRequested && current.item?.status == .readyToPlay
                    && current.player?.timeControlStatus != .waitingToPlayAtSpecifiedRate
                switch monitor.sample(Self.progress(of: current), started: playing,
                                      failed: failed, interval: Self.interval) {
                case .waiting:
                    break
                case .slow:
                    if !slow { slow = true; onSlow(true) }
                case .started:
                    started = true
                    slow = false
                    onSlow(false)
                case .failed:
                    self.report(.cannotOpen, error: error, status: status)
                case .gaveUp:
                    self.report(.noData, error: error, status: status)
                }
            }
        }
    }

    func stop() {
        task?.cancel()
        task = nil
        onFailure = nil
        removeObserver()
    }

    private func report(_ failure: TVPlaybackFailure, error: Error?, status: Int) {
        let handler = onFailure
        stop()
        handler?(failure, error, status)
    }

    private func removeObserver() {
        if let failObserver { NotificationCenter.default.removeObserver(failObserver) }
        failObserver = nil
        observedItem = nil
    }

    private func observeFailure(of item: AVPlayerItem?) {
        guard item !== observedItem else { return }
        removeObserver()
        guard let item else { return }
        observedItem = item
        failObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemFailedToPlayToEndTime, object: item, queue: .main
        ) { [weak self] note in
            let error = note.userInfo?[AVPlayerItemFailedToPlayToEndTimeErrorKey] as? Error
            MainActor.assumeIsolated {
                self?.report(.cannotOpen, error: error, status: self?.observedItem?.status.rawValue ?? -1)
            }
        }
    }

    private static func progress(of subject: Subject) -> TVPlaybackProgress {
        // NaN never equals itself and would read as endless progress.
        func finite(_ value: Double) -> Double { value.isFinite ? value : 0 }
        var progress = TVPlaybackProgress()
        progress.playRequested = subject.playRequested
        if let item = subject.item {
            progress.itemStatus = item.status.rawValue
            progress.loadedEnd = item.loadedTimeRanges
                .map { finite(CMTimeRangeGetEnd($0.timeRangeValue).seconds) }
                .max() ?? 0
            progress.position = finite(item.currentTime().seconds)
        }
        if let url = subject.streamURL, let stats = RCStreamingResourceLoader.shared.stats(for: url) {
            progress.contentLength = stats.contentLength ?? 0
            progress.bufferedBytes = Int64(stats.bufferedAheadBytes)
            progress.receiving = stats.throughputBitsPerSecond > 0
        }
        return progress
    }

    /// Status and error codes only, never names or paths: standard logging
    /// keeps the line and its redaction has nothing to remove.
    nonisolated static func logLine(surface: String, failure: TVPlaybackFailure,
                                    status: Int, error: Error?) -> String {
        var line = "⚠️ [TVPlayback] \(surface) failed reason=\(failure.rawValue) status=\(status)"
        if let error = error as NSError? {
            line += " domain=\(error.domain) code=\(error.code)"
            if let underlying = error.userInfo[NSUnderlyingErrorKey] as? NSError {
                line += " underlyingDomain=\(underlying.domain) underlyingCode=\(underlying.code)"
            }
        }
        return line
    }
}

/// The screen shown when a video or song cannot play.
struct TVPlaybackErrorView: View {
    let failure: TVPlaybackFailure
    var isAudio = false
    let retry: () -> Void
    let close: () -> Void

    private enum Choice { case retry, close }
    @FocusState private var focus: Choice?

    var body: some View {
        VStack(spacing: 24) {
            Image(systemName: "exclamationmark.triangle")
                .font(.system(size: 54))
            Text(verbatim: tvLocalized(failure.titleKey(isAudio: isAudio)))
                .font(.title2.weight(.semibold))
            Text(verbatim: tvLocalized(failure.messageKey(isAudio: isAudio)))
                .font(.headline)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 1100)
            Button("Try Again", action: retry)
                .focused($focus, equals: .retry)
                .padding(.top, 8)
            Button("Close", action: close)
                .focused($focus, equals: .close)
        }
        .foregroundStyle(.white.opacity(0.9))
        .defaultFocus($focus, .retry)
        .onAppear { focus = .retry }
        .onExitCommand(perform: close)
    }
}

/// "Still loading…" under the spinner or over the player.
struct TVStillLoadingCaption: View {
    var body: some View {
        VStack {
            Spacer()
            Text("Still loading…")
                .font(.headline)
                .foregroundStyle(.white)
                .padding(.horizontal, 28)
                .padding(.vertical, 14)
                .background(.black.opacity(0.6), in: Capsule())
                .padding(.bottom, 200)
        }
        .allowsHitTesting(false)
    }
}
