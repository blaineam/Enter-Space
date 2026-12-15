//
//  TheaterSubtitleRenderer.swift
//  EnterSpace (iOS, macOS, tvOS)
//
//  Draws the Theater player's text subtitles itself instead of letting
//  AVFoundation read and render the subtitle track.
//
//  Why: many MP4s store their subtitle track nowhere near the video. In one
//  real file every subtitle sample sits in the first 830 MB while the video
//  for the same moment is 3 GB further on. AVPlayer reads the subtitle track
//  as it buffers (on tvOS even when the track is disabled), so it keeps
//  jumping between two far-apart places, re-reads the same ranges over and
//  over, and shrinks its own buffer to a few seconds: playback stutters
//  even when the network is many times faster than the video.
//
//  So for a movie with 3GPP / QuickTime text subtitles the player gets a
//  composition of just its video and audio (`TheaterSubtitleComposition`) and
//  never sees the subtitle track. The subtitle pick lives in a
//  `TheaterDetachedSelection` (menu and remembered preferences go through
//  it), and this renderer follows it: it locates each subtitle sample in
//  the original file through AVSampleCursor (from the movie header already
//  loaded), fetches just those few bytes for the next couple of minutes of
//  playback, decodes them and publishes the line to show. That also puts
//  subtitles in the system's sans-serif font: the file's own style often
//  asks for a serif one.
//
//  Movies with other subtitle formats keep the ordinary player path, which
//  draws them itself, styled by `TheaterSubtitleStyle`.
//

import AVFoundation
import Combine
import Foundation
import MediaStream
import SwiftUI

/// One decoded subtitle sample.
nonisolated struct TheaterSubtitleCue: Equatable, Sendable {
    let text: String
    let italic: Bool
    /// Marked as forced (shown even with subtitles off, e.g. foreign dialogue).
    let forced: Bool
}

/// 3GPP timed text (`tx3g`) and QuickTime text samples: a 16-bit big-endian
/// text length, the text (UTF-8, or UTF-16 when it starts with a byte-order
/// mark), then optional boxes (`styl` runs, `frcd` forced flag, …).
nonisolated enum TheaterTimedTextDecoder {
    static func decode(_ data: Data) -> TheaterSubtitleCue? {
        let bytes = [UInt8](data)
        guard bytes.count >= 2 else { return nil }
        let length = Int(bytes[0]) << 8 | Int(bytes[1])
        guard length > 0, 2 + length <= bytes.count else { return nil }
        let textBytes = Array(bytes[2..<(2 + length)])
        let text: String?
        if textBytes.count >= 2, textBytes[0] == 0xFE, textBytes[1] == 0xFF {
            text = String(bytes: textBytes.dropFirst(2), encoding: .utf16BigEndian)
        } else if textBytes.count >= 2, textBytes[0] == 0xFF, textBytes[1] == 0xFE {
            text = String(bytes: textBytes.dropFirst(2), encoding: .utf16LittleEndian)
        } else {
            text = String(bytes: textBytes, encoding: .utf8)
                ?? String(bytes: textBytes, encoding: .isoLatin1)
        }
        guard let raw = text else { return nil }
        let cleaned = raw
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return nil }

        // Boxes after the text.
        var italic = false
        var forced = false
        var index = 2 + length
        while index + 8 <= bytes.count {
            let size = Int(bytes[index]) << 24 | Int(bytes[index + 1]) << 16
                | Int(bytes[index + 2]) << 8 | Int(bytes[index + 3])
            let type = String(bytes: bytes[(index + 4)..<(index + 8)], encoding: .ascii) ?? ""
            guard size >= 8, index + size <= bytes.count else { break }
            switch type {
            case "frcd":
                forced = true
            case "styl" where size >= 10:
                // Style records: start char, end char, font id, face flags,
                // size, RGBA (12 bytes each). Italic (0x02) over the whole
                // line italicises the cue.
                let count = Int(bytes[index + 8]) << 8 | Int(bytes[index + 9])
                var record = index + 10
                for _ in 0..<count where record + 12 <= index + size {
                    let start = Int(bytes[record]) << 8 | Int(bytes[record + 1])
                    let end = Int(bytes[record + 2]) << 8 | Int(bytes[record + 3])
                    let face = bytes[record + 6]
                    if face & 0x02 != 0, start == 0, end >= cleaned.utf16.count { italic = true }
                    record += 12
                }
            default:
                break
            }
            index += size
        }
        return TheaterSubtitleCue(text: cleaned, italic: italic, forced: forced)
    }
}

/// Where a subtitle sample lives in the file and when it shows.
nonisolated struct TheaterSubtitleSample: Equatable, Sendable {
    let start: Double
    let end: Double
    let offset: Int64
    let length: Int
}

nonisolated enum TheaterSubtitleSchedule {
    /// The sample on screen at `time`, by index into `samples` (sorted by
    /// start), or nil.
    static func index(at time: Double, in samples: [TheaterSubtitleSample]) -> Int? {
        var low = 0
        var high = samples.count
        while low < high {
            let mid = (low + high) / 2
            if samples[mid].start <= time { low = mid + 1 } else { high = mid }
        }
        // `low` is the first sample starting after `time`; look back over
        // any that could still be showing (samples rarely overlap).
        var candidate = low - 1
        while candidate >= 0, low - candidate <= 4 {
            if samples[candidate].end > time { return candidate }
            candidate -= 1
        }
        return nil
    }

    /// Byte ranges to fetch: samples by index, grouped when they sit close
    /// together in the file so one request carries several.
    static func batches(_ indices: [Int], in samples: [TheaterSubtitleSample],
                        maxGap: Int64 = 64 << 10, maxSpan: Int64 = 512 << 10) -> [[Int]] {
        let sorted = indices.sorted { samples[$0].offset < samples[$1].offset }
        var out: [[Int]] = []
        var current: [Int] = []
        var spanStart: Int64 = 0
        var spanEnd: Int64 = 0
        for index in sorted {
            let sample = samples[index]
            let sampleEnd = sample.offset + Int64(sample.length)
            if !current.isEmpty, sample.offset - spanEnd <= maxGap, sampleEnd - spanStart <= maxSpan {
                current.append(index)
                spanEnd = max(spanEnd, sampleEnd)
            } else {
                if !current.isEmpty { out.append(current) }
                current = [index]
                spanStart = sample.offset
                spanEnd = sampleEnd
            }
        }
        if !current.isEmpty { out.append(current) }
        return out
    }
}

@MainActor
final class TheaterSubtitleRenderer: ObservableObject {

    /// Where the media file's bytes come from.
    nonisolated enum Source: Sendable {
        /// The rclone loopback URL (mirror failover applies) and its headers.
        case remote(URL, headers: [String: String])
        case local(URL)
    }

    /// The line to show now, or nil.
    @Published private(set) var cue: TheaterSubtitleCue?

    /// Fetch subtitles this far ahead of the playhead.
    private static let lookAhead: Double = 120
    private static let maxRequests = 3

    private weak var player: AVPlayer?
    private var item: AVPlayerItem?
    /// The original asset (the player has a composition without subtitles).
    private var asset: AVAsset?
    private var selection: TheaterDetachedSelection?
    private var source: Source?
    /// Track being drawn, and whether only its forced lines show.
    private var trackID: CMPersistentTrackID?
    private var forcedOnly = false
    private var samples: [TheaterSubtitleSample] = []
    private var decoded: [Int: TheaterSubtitleCue?] = [:]
    private var inFlight: Set<Int> = []
    private var failedAt: [Int: Date] = [:]
    private var requests = 0
    private var timeObserver: Any?
    private var generation = 0

    /// Start drawing the subtitle picked in `selection`, read from `asset`
    /// (the original file) through `source`. Call after `item` is on
    /// `player`.
    func attach(item: AVPlayerItem, player: AVPlayer, asset: AVAsset,
                selection: TheaterDetachedSelection, source: Source) {
        detach()
        generation += 1
        self.item = item
        self.player = player
        self.asset = asset
        self.selection = selection
        self.source = source
        timeObserver = player.addPeriodicTimeObserver(
            forInterval: CMTime(value: 1, timescale: 8), queue: .main) { [weak self] time in
                MainActor.assumeIsolated { self?.tick(time.seconds) }
            }
        // A subtitle pick while paused brings no time tick.
        selection.onSubtitleChange = { [weak self] in
            guard let self, let player = self.player else { return }
            self.tick(player.currentTime().seconds)
        }
        tick(player.currentTime().seconds)
    }

    func detach() {
        generation += 1
        if let timeObserver { player?.removeTimeObserver(timeObserver) }
        timeObserver = nil
        selection?.onSubtitleChange = nil
        selection = nil
        player = nil
        item = nil
        asset = nil
        source = nil
        trackID = nil
        samples = []
        decoded = [:]
        inFlight = []
        failedAt = [:]
        requests = 0
        cue = nil
    }

    // MARK: - Tick

    /// Seconds between the player's clock and the file's: non-zero when the
    /// player shows one episode cut from a file that holds several.
    var timeOffset: Double = 0

    private func tick(_ playerTime: Double) {
        let time = playerTime + timeOffset
        guard let item, player?.currentItem === item else { return }
        followSelection()
        guard time.isFinite else { return }
        fetch(around: time)
        let showing = TheaterSubtitleSchedule.index(at: time, in: samples).flatMap { decoded[$0] ?? nil }
        let visible = showing.flatMap { forcedOnly && !$0.forced ? nil : $0 }
        if visible != cue { cue = visible }
    }

    private func followSelection() {
        guard let selection, let asset else { return }
        let option = selection.subtitle
        let id = option.flatMap(Self.trackID(of:))
        let forced = option?.hasMediaCharacteristic(.containsOnlyForcedSubtitles) ?? false
        guard id != trackID || forced != forcedOnly else { return }
        forcedOnly = forced
        guard id != trackID else { return }
        trackID = id
        samples = []
        decoded = [:]
        inFlight = []
        failedAt = [:]
        requests = 0
        cue = nil
        generation += 1
        guard let id else { return }
        let ticket = generation
        Task { [weak self] in
            let located = await Self.locateSamples(trackID: id, in: asset) ?? []
            guard let self, ticket == self.generation else { return }
            self.samples = located
            // Paused, no time tick may come: start fetching now.
            if let player = self.player { self.tick(player.currentTime().seconds) }
        }
    }

    /// The asset track an option draws from (its persistent ID).
    static func trackID(of option: AVMediaSelectionOption) -> CMPersistentTrackID? {
        guard let plist = option.propertyList() as? [String: Any] else { return nil }
        if let id = plist["MediaSelectionOptionsPersistentID"] as? Int { return CMPersistentTrackID(id) }
        if let id = plist["MediaSelectionOptionsPersistentID"] as? NSNumber { return id.int32Value }
        return nil
    }

    /// Whether this renderer can draw a track with these formats (3GPP or
    /// QuickTime text).
    nonisolated static func canDraw(_ formats: [CMFormatDescription]) -> Bool {
        guard let subtype = formats.first.map(CMFormatDescriptionGetMediaSubType) else { return false }
        return subtype == kCMTextFormatType_3GText || subtype == kCMTextFormatType_QTText
    }

    /// Byte ranges and times of every non-empty sample of a 3GPP / QuickTime
    /// text track; nil when the track is another format or can't be walked.
    private static func locateSamples(trackID: CMPersistentTrackID, in asset: AVAsset) async -> [TheaterSubtitleSample]? {
        guard let track = try? await asset.loadTrack(withTrackID: trackID),
              let formats = try? await track.load(.formatDescriptions),
              canDraw(formats),
              let cursor = track.makeSampleCursorAtFirstSampleInDecodeOrder() else { return nil }
        var out: [TheaterSubtitleSample] = []
        repeat {
            let range = cursor.currentSampleStorageRange
            // Two bytes is an empty sample: the gap between lines.
            if range.offset >= 0, range.length > 2 {
                let start = cursor.presentationTimeStamp.seconds
                let duration = cursor.currentSampleDuration.seconds
                if start.isFinite, duration.isFinite {
                    out.append(TheaterSubtitleSample(start: start, end: start + duration,
                                                offset: range.offset, length: Int(range.length)))
                }
            }
        } while cursor.stepInDecodeOrder(byCount: 1) == 1
        return out.sorted { $0.start < $1.start }
    }

    // MARK: - Fetching

    private func fetch(around time: Double) {
        guard !samples.isEmpty, requests < Self.maxRequests, let source else { return }
        let now = Date()
        var wanted: [Int] = []
        // Starting a little behind catches the line already on screen.
        var index = TheaterSubtitleSchedule.index(at: time, in: samples)
            ?? samples.firstIndex { $0.end > time } ?? samples.count
        while index < samples.count, samples[index].start <= time + Self.lookAhead {
            if decoded[index] == nil, !inFlight.contains(index),
               failedAt[index].map({ now.timeIntervalSince($0) > 10 }) ?? true {
                wanted.append(index)
            }
            index += 1
        }
        guard !wanted.isEmpty else { return }
        // Nearest first, so a seek shows its line soon.
        for batch in TheaterSubtitleSchedule.batches(wanted, in: samples)
            .sorted(by: { (samples[$0[0]].start) < (samples[$1[0]].start) }) {
            guard requests < Self.maxRequests else { break }
            start(batch, source: source)
        }
    }

    private func start(_ batch: [Int], source: Source) {
        let spans = batch.map { samples[$0] }
        guard let lower = spans.map(\.offset).min(),
              let upper = spans.map({ $0.offset + Int64($0.length) }).max() else { return }
        batch.forEach { inFlight.insert($0) }
        requests += 1
        let ticket = generation
        Task { [weak self] in
            let data = await Self.read(source: source, lower: lower, upper: upper)
            guard let self, ticket == self.generation else { return }
            self.requests -= 1
            for index in batch {
                self.inFlight.remove(index)
                let sample = self.samples[index]
                let from = Int(sample.offset - lower)
                if let data, from >= 0, from + sample.length <= data.count {
                    self.decoded[index] = .some(TheaterTimedTextDecoder.decode(data.subdata(in: from..<(from + sample.length))))
                } else {
                    self.failedAt[index] = Date()
                }
            }
            if let player = self.player { self.tick(player.currentTime().seconds) }
        }
    }

    /// Bytes `lower..<upper` of the file, or nil.
    private nonisolated static func read(source: Source, lower: Int64, upper: Int64) async -> Data? {
        switch source {
        case .local(let url):
            return await Task.detached {
                guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
                defer { try? handle.close() }
                try? handle.seek(toOffset: UInt64(lower))
                return try? handle.read(upToCount: Int(upper - lower))
            }.value
        case .remote(let url, let headers):
            var request = URLRequest(url: url)
            request.cachePolicy = .reloadIgnoringLocalCacheData
            request.timeoutInterval = 20
            request.setValue("bytes=\(lower)-\(upper - 1)", forHTTPHeaderField: "Range")
            for (key, value) in headers { request.setValue(value, forHTTPHeaderField: key) }
            guard let (data, response) = try? await RCStreamRouting.data(
                for: request, session: MediaStreamConfiguration.trustEvaluatingSession) else { return nil }
            // Only a partial answer is the bytes asked for.
            guard (response as? HTTPURLResponse)?.statusCode == 206 else { return nil }
            return data
        }
    }
}

/// Builds the player's composition for a movie whose subtitles the app
/// draws: its video and audio tracks only, so the player never reads the
/// subtitle track. Nil (play the asset as it is) when the movie has no
/// subtitles or has a kind the renderer can't draw.
@MainActor
enum TheaterSubtitleComposition {
    struct Prepared {
        let composition: AVComposition
        let selection: TheaterDetachedSelection
    }

    /// `segment` (seconds into the file) cuts the result down to one
    /// episode of a file that holds several: the episode then starts at 0
    /// and ends where it ends, and subtitles are drawn `segment.lowerBound`
    /// later into the file (`TheaterSubtitleRenderer.timeOffset`). A file
    /// with no subtitles at all still gets the cut.
    static func prepare(_ asset: AVAsset, segment: ClosedRange<Double>? = nil) async -> Prepared? {
        let legible = try? await asset.loadMediaSelectionGroup(for: .legible)
        guard legible != nil || segment != nil,
              let tracks = try? await asset.load(.tracks),
              let duration = try? await asset.load(.duration), duration.seconds > 0 else { return nil }
        // Every subtitle or caption track must be one the app can draw.
        let textTypes: Set<AVMediaType> = [.subtitle, .text, .closedCaption]
        for track in tracks where textTypes.contains(track.mediaType) {
            guard let formats = try? await track.load(.formatDescriptions),
                  TheaterSubtitleRenderer.canDraw(formats) else {
                if segment != nil { continue }   // the cut matters more than the subtitles
                return nil
            }
        }
        let cut = segment.map {
            CMTimeRange(start: CMTime(seconds: $0.lowerBound, preferredTimescale: 600),
                        end: CMTime(seconds: $0.upperBound, preferredTimescale: 600))
        }
        let composition = AVMutableComposition()
        var hasVideo = false
        for track in tracks where track.mediaType == .video || track.mediaType == .audio {
            guard var range = try? await track.load(.timeRange) else { return nil }
            var at = range.start
            if let cut {
                range = range.intersection(cut)
                at = CMTimeSubtract(range.start, cut.start)
                if range.isEmpty { continue }
            }
            guard let target = composition.addMutableTrack(withMediaType: track.mediaType,
                                                           preferredTrackID: kCMPersistentTrackID_Invalid),
                  (try? target.insertTimeRange(range, of: track, at: at)) != nil else { return nil }
            if track.mediaType == .video {
                hasVideo = true
                target.preferredTransform = (try? await track.load(.preferredTransform)) ?? .identity
            }
            let (code, tag, enabled) = (try? await track.load(.languageCode, .extendedLanguageTag, .isEnabled))
                ?? (nil, nil, true)
            target.languageCode = code
            target.extendedLanguageTag = tag
            target.isEnabled = enabled
        }
        guard hasVideo else { return nil }
        let audible = try? await asset.loadMediaSelectionGroup(for: .audible)
        let selection = TheaterDetachedSelection(audible: audible, legible: legible,
                                                       subtitle: legible.flatMap(defaultSubtitle(in:)))
        return Prepared(composition: composition, selection: selection)
    }

    /// What the player would pick by itself: the forced subtitles in the
    /// viewer's language (foreign dialogue), else none.
    static func defaultSubtitle(in group: AVMediaSelectionGroup) -> AVMediaSelectionOption? {
        let forced = group.options.filter { $0.hasMediaCharacteristic(.containsOnlyForcedSubtitles) }
        return AVMediaSelectionGroup.mediaSelectionOptions(
            from: forced, filteredAndSortedAccordingToPreferredLanguages: Locale.preferredLanguages).first
    }
}

/// The current subtitle line in the system sans-serif, centred near the
/// bottom of the video and lifted while the player's controls show. The
/// type scales with the view (about 4.6% of its height: 50 pt on a 1080p
/// TV, comfortable on a phone held sideways or a Mac window).
struct TheaterSubtitleOverlay: View {
    @ObservedObject var renderer: TheaterSubtitleRenderer
    /// Distance from the bottom edge with the controls hidden, and showing.
    let bottom: CGFloat
    let raisedBottom: CGFloat
    let raised: Bool

    var body: some View {
        GeometryReader { geometry in
            let size = max(17, min(56, geometry.size.height * 0.046))
            VStack {
                Spacer()
                if let cue = renderer.cue {
                    Text(cue.text)
                        .font(.system(size: size, weight: .semibold))
                        .italic(cue.italic)
                        .foregroundStyle(.white)
                        .multilineTextAlignment(.center)
                        .shadow(color: .black.opacity(0.9), radius: max(1, size / 25), x: 0, y: 1)
                        .shadow(color: .black.opacity(0.5), radius: size / 5)
                        .padding(.horizontal, size * 0.44)
                        .padding(.vertical, size * 0.16)
                        .background(.black.opacity(0.35),
                                    in: RoundedRectangle(cornerRadius: size * 0.28, style: .continuous))
                        .padding(.horizontal, geometry.size.width * 0.08)
                        .padding(.bottom, raised ? raisedBottom : bottom)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .allowsHitTesting(false)
        .accessibilityHidden(renderer.cue == nil)
        .animation(.easeInOut(duration: 0.2), value: raised)
    }
}
