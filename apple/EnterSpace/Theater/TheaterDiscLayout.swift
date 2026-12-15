//
//  TheaterDiscLayout.swift
//  Enter Space
//
//  Episodes inside one file. A rip of a season-set disc ("Chuck Season 1
//  Disc 2.mp4") is one long video holding several episodes back to back,
//  and a multi-episode file ("S01E01-E02") is the same thing with the
//  numbers already in its name. Theater splits both into one row per
//  episode, each a stretch of the file with its own resume point.
//
//  Which episodes a disc holds. Season sets put as many episodes on a disc
//  as fit, in order, then carry on with the next disc. So given the discs of
//  one season in order and the running time of each, the episode counts that
//  best fit TMDB's episode runtimes say which episodes each disc holds:
//  disc 1 is episodes 1-4 when 1-4 fit its length and 1-5 does not, disc 2
//  picks up at 5, and so on through the season. `assignEpisodes` does that
//  for the whole season at once (a small dynamic program), so one disc that
//  fits two counts about equally well is settled by the discs around it.
//
//  Where each episode starts. Chapter marks, when the file has them, are
//  where the disc's own episode starts were. Without them the runtimes put
//  each start within a minute or two, and the start is the run of silence
//  between the two episodes nearest that point (`pickBoundary`).
//
//  Everything here except `TheaterDiscProbe` is pure logic so the tests can
//  drive it with made-up numbers.
//

import AVFoundation
import Foundation

/// One episode's stretch of a file that holds several.
nonisolated struct TheaterSegment: Codable, Equatable, Hashable, Sendable {
    var episode: Int
    /// Seconds from the start of the file.
    var start: Double
    var end: Double
}

nonisolated enum TheaterDiscLayout {

    /// One file of a season's discs: the disc's number (0 when the name
    /// lost it), where the file falls on that disc when the disc came as
    /// several files (`part`, 0 for a whole disc), and its running time.
    struct Disc: Equatable, Sendable {
        var key: String
        var number: Int
        var part: Int = 0
        var duration: Double
    }

    /// One episode of the season and its running time in seconds.
    struct Episode: Equatable, Sendable {
        var number: Int
        var runtime: Double
    }

    /// How far (as a fraction) a disc's length may stray from the summed
    /// runtimes of the episodes given to it before it is left unsplit. TMDB
    /// runtimes are whole minutes and often a few percent off, while one
    /// episode more or less moves a 4-episode disc by about 25%.
    static let tolerance = 0.15

    /// The most episodes one disc is ever given.
    static let maximumEpisodesPerDisc = 12

    /// What a file that holds none of the episodes costs (a bonus disc, a
    /// menu or extras title): the most any one bad fit can cost.
    private static let emptyCost = 0.7
    /// What each missing disc costs: the episodes it held are skipped.
    private static let missingDiscCost = 0.25
    /// What each episode left over after the last disc costs, so a set that
    /// covers the whole season is preferred over one that stops early.
    private static let leftoverCost = 0.02
    /// Weight against stretching every runtime by the same amount.
    private static let stretchCost = 1.0
    /// The most ways of numbering discs whose numbers were lost.
    private static let maximumNumberings = 120

    // MARK: Which episodes each disc holds

    /// Which episodes each disc holds, keyed by `Disc.key`.
    ///
    /// The season's files are taken in order (disc, then part) and each is
    /// given the run of episodes after the previous one's that best fits its
    /// length, over the whole season at once (a small dynamic program).
    /// Around that:
    /// - A missing disc skips however many episodes the discs after it say
    ///   it held.
    /// - A disc whose number was lost is tried in every missing place, and
    ///   goes where the season fits best.
    /// - All runtimes may run a little long or short together (TMDB rounds
    ///   to the minute and lists broadcast lengths; PAL discs play 4% fast),
    ///   so the fit is tried across a range of stretches, preferring none.
    /// - A file that fits no run of episodes (extras) is left out.
    static func assignEpisodes(discs: [Disc], episodes: [Episode]) -> [String: [Int]] {
        let eps = episodes.sorted { $0.number < $1.number }.filter { $0.runtime > 0 }
        let usable = discs.filter { $0.duration > 0 }
        guard !eps.isEmpty, !usable.isEmpty else { return [:] }
        let known = usable.filter { $0.number > 0 }
        let unknown = usable.filter { $0.number <= 0 }.sorted { $0.key < $1.key }

        let numberings = unknownNumberings(known: Set(known.map(\.number)), count: unknown.count)
        let step = numberings.count > 1 ? 0.01 : 0.005
        var best: (cost: Double, result: [String: [Int]])?
        for numbering in numberings.isEmpty ? [[]] : numberings {
            var placed = known
            for (disc, number) in zip(unknown, numbering) {
                var disc = disc
                disc.number = number
                placed.append(disc)
            }
            let units = placed.sorted { ($0.number, $0.part, $0.key) < ($1.number, $1.part, $1.key) }
            var scale = 0.85
            while scale <= 1.15 + 1e-9 {
                let fitted = fit(units: units, episodes: eps, scale: scale)
                let cost = fitted.cost + stretchCost * abs(log(scale))
                if cost < (best?.cost ?? .infinity) { best = (cost, fitted.result) }
                scale += step
            }
        }
        return best?.result ?? [:]
    }

    /// Every way to give `count` discs the numbers missing among `known`
    /// (filling gaps first, then after the last). Empty when there are too
    /// many ways to try; those discs are then left unsplit.
    static func unknownNumberings(known: Set<Int>, count: Int) -> [[Int]] {
        guard count > 0 else { return [] }
        let top = (known.max() ?? 0) + count
        let slots = (1...top).filter { !known.contains($0) }
        var ways = 1
        for i in 0..<count {
            ways *= slots.count - i
            if ways > maximumNumberings { return [] }
        }
        var result: [[Int]] = []
        func place(_ chosen: [Int]) {
            if chosen.count == count { result.append(chosen); return }
            for slot in slots where !chosen.contains(slot) { place(chosen + [slot]) }
        }
        place([])
        return result
    }

    /// The best split of `episodes` over `units` (in order) with every
    /// runtime stretched by `scale`, and what it costs.
    private static func fit(units: [Disc], episodes eps: [Episode],
                            scale: Double) -> (cost: Double, result: [String: [Int]]) {
        var prefix = [0.0]
        for ep in eps { prefix.append(prefix.last! + ep.runtime * scale) }
        let n = eps.count, k = units.count

        // How far a file's length is from those episodes' summed runtimes,
        // on a log scale so too long and too short weigh the same. Capped
        // so one bonus disc can't drag every other disc around to suit it.
        func cost(_ unit: Disc, _ a: Int, _ b: Int) -> Double {
            b == a ? emptyCost : min(abs(log(unit.duration / (prefix[b] - prefix[a]))), emptyCost)
        }

        // A missing disc most likely held about what a disc of this set
        // holds: skipping far more or less than that costs more.
        var perDisc: [Int: Double] = [:]
        for unit in units { perDisc[unit.number, default: 0] += unit.duration }
        let typical = perDisc.values.reduce(0, +) / Double(max(1, perDisc.count))
        func skipCost(_ missing: Int, _ a: Int, _ b: Int) -> Double {
            let skipped = prefix[b] - prefix[a]
            let off = skipped > 0 && typical > 0
                ? min(abs(log(skipped / (Double(missing) * typical))), emptyCost) : emptyCost
            return Double(missing) * missingDiscCost + 0.3 * off
        }

        let infinity = Double.greatestFiniteMagnitude
        // before[i][j]: unit i is next, j episodes used (after any missing
        // discs before it). after[i][j]: units 0..<i placed, j used.
        var before = Array(repeating: Array(repeating: infinity, count: n + 1), count: k)
        var after = Array(repeating: Array(repeating: infinity, count: n + 1), count: k + 1)
        var skipFrom = Array(repeating: Array(repeating: -1, count: n + 1), count: k)
        var takeFrom = Array(repeating: Array(repeating: -1, count: n + 1), count: k + 1)
        after[0][0] = 0
        for i in 0..<k {
            let previous = i == 0 ? 0 : units[i - 1].number
            let missing = max(0, units[i].number - previous - 1)
            for j in 0...n where after[i][j] < infinity {
                let most = missing == 0 ? 0 : min(n - j, maximumEpisodesPerDisc * missing)
                for skip in 0...most {
                    let total = after[i][j] + (missing == 0 ? 0 : skipCost(missing, j, j + skip))
                    if total < before[i][j + skip] {
                        before[i][j + skip] = total
                        skipFrom[i][j + skip] = j
                    }
                }
            }
            for j in 0...n where before[i][j] < infinity {
                let most = min(n - j, maximumEpisodesPerDisc)
                for count in 0...most {
                    let total = before[i][j] + cost(units[i], j, j + count)
                    if total < after[i + 1][j + count] {
                        after[i + 1][j + count] = total
                        takeFrom[i + 1][j + count] = j
                    }
                }
            }
        }
        // The set may stop before the season does (a missing last disc), so
        // the best ending can leave episodes over.
        guard var j = (0...n).min(by: {
            after[k][$0] + Double(n - $0) * leftoverCost < after[k][$1] + Double(n - $1) * leftoverCost
        }), after[k][j] < infinity else { return (infinity, [:]) }
        let total = after[k][j] + Double(n - j) * leftoverCost

        var result: [String: [Int]] = [:]
        for i in stride(from: k, to: 0, by: -1) {
            let start = takeFrom[i][j]
            guard start >= 0 else { return (infinity, [:]) }
            let unit = units[i - 1]
            if j > start, abs(unit.duration / (prefix[j] - prefix[start]) - 1) <= tolerance {
                result[unit.key] = eps[start..<j].map(\.number)
            }
            j = skipFrom[i - 1][start]
            guard j >= 0 else { return (infinity, [:]) }
        }
        return (total, result)
    }

    /// The run of episodes starting at `first` that best fills `duration`,
    /// for an episode file that turned out to hold more than one. nil when
    /// no run of two or more fits within the tolerance.
    static func episodesStarting(at first: Int, duration: Double, episodes: [Episode]) -> [Int]? {
        let after = episodes.sorted { $0.number < $1.number }.filter { $0.number >= first && $0.runtime > 0 }
        guard after.first?.number == first else { return nil }
        var best: (cost: Double, count: Int)?
        var total = 0.0
        for (index, ep) in after.prefix(maximumEpisodesPerDisc).enumerated() {
            // Only an unbroken run: a gap in the numbers ends it.
            if index > 0, ep.number != after[index - 1].number + 1 { break }
            total += ep.runtime
            let cost = abs(log(duration / total))
            if index >= 1, cost < (best?.cost ?? .infinity) { best = (cost, index + 1) }
        }
        guard let best, exp(best.cost) - 1 <= tolerance else { return nil }
        return after.prefix(best.count).map(\.number)
    }

    // MARK: Where each episode starts

    /// Where each episode after the first should start, going by runtimes
    /// alone: the runtimes are stretched or shrunk together to the file's
    /// length, so a set whose runtimes are all a little long still lines up.
    static func expectedBoundaries(duration: Double, runtimes: [Double]) -> [Double] {
        let usable = runtimes.map { $0 > 0 ? $0 : 0 }
        let total = usable.reduce(0, +)
        guard runtimes.count > 1, duration > 0 else { return [] }
        let weights = total > 0 ? usable : Array(repeating: 1, count: runtimes.count)
        let scale = duration / weights.reduce(0, +)
        var at = 0.0
        return weights.dropLast().map { weight in
            at += weight * scale
            return at
        }
    }

    /// How far from the expected start a chapter mark may be and still
    /// count as the real start: a share of an episode, never under a minute
    /// and a half. Chapters cost nothing to read, so this can be generous.
    static func window(duration: Double, episodeCount: Int) -> Double {
        guard episodeCount > 0 else { return 90 }
        return max(90, 0.12 * duration / Double(episodeCount))
    }

    /// How far either side of the expected start to listen for the silence
    /// between episodes. Narrower than `window`: every second listened to is
    /// read over the network, and the runtimes stretched to the file's
    /// length put a start within a minute or so.
    static func listenWindow(duration: Double, episodeCount: Int) -> Double {
        guard episodeCount > 0 else { return 60 }
        return min(max(60, 0.05 * duration / Double(episodeCount)), 150)
    }

    /// The episode a disc title's name names ("Mr. Big" → the episode TMDB
    /// calls "Mr. Big"): the same words, ignoring case and punctuation, or
    /// one name inside the other when that leaves no doubt. nil when no
    /// episode, or more than one, fits.
    static func episode(named name: String, in names: [Int: String]) -> Int? {
        func words(_ text: String) -> String {
            let folded = text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
            return String(folded.map { $0.isLetter || $0.isNumber ? $0 : " " })
                .split(separator: " ").joined(separator: " ")
        }
        let wanted = words(name)
        guard wanted.count >= 3 else { return nil }
        let folded = names.mapValues(words)
        let exact = folded.filter { $0.value == wanted }.map(\.key)
        if exact.count == 1 { return exact[0] }
        let inside = folded.filter { _, value in
            value.count >= 4 && (value.contains(wanted) || wanted.contains(value))
        }.map(\.key)
        return inside.count == 1 ? inside[0] : nil
    }

    /// The chapter start nearest each expected boundary, when one is near
    /// enough. Starts stay in order; nil where no chapter is close.
    static func snap(expected: [Double], to chapters: [Double], window: Double) -> [Double?] {
        var floor = 0.0
        return expected.map { target in
            let nearest = chapters
                .filter { $0 > floor + 1 && abs($0 - target) <= window }
                .min { abs($0 - target) < abs($1 - target) }
            if let nearest { floor = nearest }
            return nearest
        }
    }

    /// The start of the next episode near `expected`: the end of the silent
    /// run that best fits, favouring longer silences close to the expected
    /// point. nil when no silence lies within the window.
    static func pickBoundary(expected: Double, silences: [ClosedRange<Double>],
                             window: Double) -> Double? {
        let scored = silences.compactMap { run -> (Double, ClosedRange<Double>)? in
            let middle = (run.lowerBound + run.upperBound) / 2
            let distance = abs(middle - expected)
            guard distance <= window else { return nil }
            let length = min(run.upperBound - run.lowerBound, 2)
            return (length - 0.8 * distance / window, run)
        }
        guard let best = scored.max(by: { $0.0 < $1.0 })?.1 else { return nil }
        // Just before the sound comes back: the next episode's first frame,
        // with a breath of the silence kept in front of it.
        let length = best.upperBound - best.lowerBound
        return best.upperBound - min(0.25, length / 2)
    }

    /// Runs of silence in a list of loudness levels, one level per
    /// `frameSeconds` starting at `startTime`. A level is the RMS of the
    /// samples in that frame (0…1).
    static func silentRuns(levels: [Float], frameSeconds: Double, startTime: Double,
                           threshold: Float = 0.003, minimumLength: Double = 0.3)
        -> [ClosedRange<Double>] {
        var runs: [ClosedRange<Double>] = []
        var runStart: Int?
        func close(_ end: Int) {
            guard let s = runStart else { return }
            let lower = startTime + Double(s) * frameSeconds
            let upper = startTime + Double(end) * frameSeconds
            if upper - lower >= minimumLength { runs.append(lower...upper) }
            runStart = nil
        }
        for (i, level) in levels.enumerated() {
            if level < threshold {
                if runStart == nil { runStart = i }
            } else {
                close(i)
            }
        }
        close(levels.count)
        return runs
    }

    /// The episode stretches of one file, from its episodes and the starts
    /// of every episode after the first.
    static func segments(episodes: [Int], duration: Double, boundaries: [Double]) -> [TheaterSegment] {
        guard !episodes.isEmpty, boundaries.count == episodes.count - 1 else { return [] }
        let edges = [0] + boundaries + [duration]
        return episodes.enumerated().map { i, number in
            TheaterSegment(episode: number, start: edges[i], end: edges[i + 1])
        }
    }
}

/// A file that holds several episodes, as the scan found it.
nonisolated struct TheaterSplittableFile: Equatable, Sendable {
    var remote: String
    var fullPath: String
    var size: Int64
    var season: Int
    /// Disc number of a season-set disc rip; nil for "S01E01-E02" files.
    var disc: Int?
    /// The episodes a multi-episode file names (empty for a disc).
    var episodes: [Int]
    /// Where the file falls among several files of one disc (its title
    /// number or side); nil for a whole disc.
    var part: Int? = nil
    /// The episode name the file carries, for a disc title named after its
    /// episode ("S1_DISC1 Mr. Big"); matched against TMDB's names.
    var name: String? = nil

    var layoutKey: String { Self.layoutKey(remote: remote, fullPath: fullPath, size: size) }

    /// An ordinary one-episode file: it holds several only when its running
    /// time says so.
    var isOrdinary: Bool { disc == nil && episodes.count <= 1 }

    static func layoutKey(remote: String, fullPath: String, size: Int64) -> String {
        remote + "\u{1F}" + fullPath + "\u{1F}" + String(size)
    }
}

extension TheaterDiscLayout {

    /// One episode row per segment of `file`.
    static func files(for file: TheaterEpisodeFile, segments: [TheaterSegment]) -> [TheaterEpisodeFile] {
        segments.map { segment in
            var episode = file
            episode.episode = segment.episode
            episode.segmentStart = segment.start
            episode.segmentEnd = segment.end
            return episode
        }
    }

    /// `files` with any disc still unsplit there replaced by the split
    /// another device worked out for the same file.
    static func adoptingSplits(_ files: [TheaterEpisodeFile],
                               from other: [TheaterEpisodeFile]) -> [TheaterEpisodeFile] {
        guard files.contains(where: \.isUnsplitDisc) else { return files }
        let split = Dictionary(grouping: other.filter { $0.segmentStart != nil }) {
            $0.remote + "\u{1F}" + $0.fullPath
        }
        guard !split.isEmpty else { return files }
        return files.flatMap { file -> [TheaterEpisodeFile] in
            guard file.isUnsplitDisc,
                  let episodes = split[file.remote + "\u{1F}" + file.fullPath] else { return [file] }
            return episodes
        }
    }
}

// MARK: - Reading the file

/// What Theater reads from a disc file: its running time and chapter
/// starts, and on demand the quiet spots near an expected episode start.
nonisolated enum TheaterDiscProbe {

    struct Info: Sendable {
        var duration: Double
        var chapters: [Double]
    }

    /// The running time is the video track's own duration (what the disc's
    /// title actually plays for), falling back to the file's overall
    /// duration when the track doesn't report one.
    /// `info(of:)`, giving up after `timeout` seconds: a remote that never
    /// answers must not hold up every other disc.
    static func info(of asset: AVAsset, timeout: Double) async -> Info? {
        await withTaskGroup(of: Info?.self) { group in
            group.addTask { await info(of: asset) }
            group.addTask {
                try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            if first == nil { asset.cancelLoading() }
            return first
        }
    }

    static func info(of asset: AVAsset) async -> Info? {
        var duration = CMTime.invalid
        if let track = try? await asset.loadTracks(withMediaType: .video).first,
           let range = try? await track.load(.timeRange),
           range.duration.isNumeric, range.duration.seconds > 0 {
            duration = range.duration
        } else if let whole = try? await asset.load(.duration) {
            duration = whole
        }
        guard duration.isNumeric, duration.seconds > 0 else { return nil }
        var chapters: [Double] = []
        let languages = (try? await asset.load(.availableChapterLocales))?
            .map(\.identifier) ?? []
        if let groups = try? await asset.loadChapterMetadataGroups(
            bestMatchingPreferredLanguages: languages.isEmpty ? ["und"] : languages) {
            chapters = groups.map { $0.timeRange.start.seconds }
                .filter { $0.isFinite && $0 > 0 }
                .sorted()
        }
        return Info(duration: duration.seconds, chapters: chapters)
    }

    /// Silent runs in the audio between `from` and `to` (seconds). nil when
    /// the audio can't be read.
    static func silences(in asset: AVAsset, from: Double, to: Double) async -> [ClosedRange<Double>]? {
        guard to > from,
              let track = try? await asset.loadTracks(withMediaType: .audio).first,
              let reader = try? AVAssetReader(asset: asset) else { return nil }
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVLinearPCMIsFloatKey: true,
            AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsNonInterleaved: false,
            AVLinearPCMIsBigEndianKey: false,
        ]
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: settings)
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else { return nil }
        reader.add(output)
        reader.timeRange = CMTimeRange(start: CMTime(seconds: from, preferredTimescale: 600),
                                       end: CMTime(seconds: to, preferredTimescale: 600))
        guard reader.startReading() else { return nil }

        let frameSeconds = 0.05
        var levels: [Float] = []
        var firstTime: Double?
        var sum: Float = 0
        var count = 0
        var perFrame = 0
        while let buffer = output.copyNextSampleBuffer() {
            if Task.isCancelled { reader.cancelReading(); return nil }
            guard let format = CMSampleBufferGetFormatDescription(buffer),
                  let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(format)?.pointee,
                  let block = CMSampleBufferGetDataBuffer(buffer) else { continue }
            if firstTime == nil {
                firstTime = CMSampleBufferGetPresentationTimeStamp(buffer).seconds
            }
            let channels = max(1, Int(asbd.mChannelsPerFrame))
            if perFrame == 0 { perFrame = max(1, Int(asbd.mSampleRate * frameSeconds)) * channels }
            let length = CMBlockBufferGetDataLength(block)
            var samples = [Float](repeating: 0, count: length / MemoryLayout<Float>.size)
            let copied = samples.withUnsafeMutableBytes { raw in
                CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: length,
                                           destination: raw.baseAddress!)
            }
            guard copied == kCMBlockBufferNoErr else { continue }
            for value in samples {
                sum += value * value
                count += 1
                if count == perFrame {
                    levels.append((sum / Float(count)).squareRoot())
                    sum = 0
                    count = 0
                }
            }
        }
        guard reader.status == .completed, let firstTime else { return nil }
        return TheaterDiscLayout.silentRuns(levels: levels, frameSeconds: frameSeconds,
                                            startTime: firstTime)
    }
}
