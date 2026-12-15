//
//  PhotosLibraryMock.swift
//  Enter Space
//
//  Deterministic 50,000-item mock behind `PhotosLibraryDataSource` /
//  `PhotosLibraryMutating` so the Phase B timeline UI is built and
//  performance-tested against an honest library size BEFORE the real
//  Media Index Core (feature/media-index-core) lands.
//
//  Shape of the generated library (seeded — identical on every launch,
//  every platform):
//    • 50k items across ~12 years (2014-07 … 2026-06), bursty: photos
//      cluster into multi-day "events" (trips, holidays) plus scattered
//      singles, like a real camera roll.
//    • ~8% videos, plus live/RAW/screenshot/360 minorities.
//    • GPS on ~60% of items, clustered around 16 real-world places.
//    • 12 albums with deterministic membership.
//    • Thumbnails are generated gradients seeded by item id (NSCache'd).
//
//  Queries copy the real index's cost model: sections() is a single
//  aggregate pass; items(inSection:) touches only that section's slice.
//  A tiny simulated latency keeps the UI honest about async paging.
//

import Foundation
import CoreGraphics

#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif

// MARK: - Deterministic RNG

/// SplitMix64 — tiny, fast, deterministic across platforms.
nonisolated struct PLSplitMix64: RandomNumberGenerator {
    private var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}

// MARK: - Mock library

actor MockPhotosLibrary: PhotosLibraryDataSource, PhotosLibraryMutating {

    // MARK: Compact per-item stub (~32 bytes; 50k stubs ≈ 1.6 MB)

    private struct Stub {
        var day: Int32          // days since libraryEpoch
        var secs: Int32         // seconds into the day
        var kindRaw: UInt8
        var place: Int8         // -1 = no GPS, else index into Self.places
        var favorite: Bool
        var rating: Int8        // 0 = unrated
        var albumsMask: UInt16  // bit i = member of album i
        var seed: UInt64        // drives dimensions/size/duration/thumb art

        var kind: MediaIndexItem.Kind {
            MediaIndexItem.Kind.allCases[Int(kindRaw)]
        }
    }

    // MARK: Fixed world

    nonisolated static let itemTarget = 50_000
    nonisolated static let mockRemote = "mock-photos"

    /// Library epoch: 2014-07-01T00:00:00Z. All stub days offset from here.
    private nonisolated static let libraryEpoch = Date(timeIntervalSince1970: 1_404_172_800)
    private nonisolated static let totalDays = 4_368 // ~12 years, through mid-2026

    private nonisolated static let places: [(name: String, lat: Double, lon: Double)] = [
        ("Portland", 45.5152, -122.6784),
        ("Seattle", 47.6062, -122.3321),
        ("San Francisco", 37.7749, -122.4194),
        ("Yosemite", 37.8651, -119.5383),
        ("New York", 40.7128, -74.0060),
        ("Kyoto", 35.0116, 135.7681),
        ("Paris", 48.8566, 2.3522),
        ("Rome", 41.9028, 12.4964),
        ("Reykjavik", 64.1466, -21.9426),
        ("Banff", 51.1784, -115.5708),
        ("Oahu", 21.4389, -158.0001),
        ("Moab", 38.5733, -109.5498),
        ("London", 51.5074, -0.1278),
        ("Sydney", -33.8688, 151.2093),
        ("Cape Town", -33.9249, 18.4241),
        ("Denver", 39.7392, -104.9903),
    ]

    private nonisolated static let albumNames: [String] = [
        "Favorites Wall", "Trips", "Family", "Hikes", "Food",
        "Screenshots to Sort", "Best of the Year", "Pets",
        "Astro & Night", "Around Home", "Concerts", "Weddings",
    ]

    // MARK: State

    /// Sorted ascending by (day, secs). Index in this array is the item's
    /// stable ordinal (used for filenames), so everything is reproducible.
    private let stubs: [Stub]
    /// stubs index ranges per calendar day (ascending) for O(log n) slicing.
    private let dayStartIndex: [Int32]        // unique days, ascending
    private let dayRange: [Range<Int>]        // aligned with dayStartIndex
    private let albumMembership: [[Int]]      // album i -> stub indices

    /// In-memory user-state (the real core: CloudKit-synced store).
    private var favoriteOverrides: [Int: Bool] = [:]
    private var ratingOverrides: [Int: Int?] = [:]

    private let thumbCache: NSCache<NSString, PLPlatformImage> = {
        let cache = NSCache<NSString, PLPlatformImage>()
        cache.countLimit = 4_096
        return cache
    }()

    // Instrumentation (read via debugStats()).
    private var queryCounter = 0

    init(seed: UInt64 = 0xE57E5_ACE) {
        var rng = PLSplitMix64(seed: seed)
        var built: [Stub] = []
        built.reserveCapacity(Self.itemTarget)

        // Bursty events: pick an event day + place, emit a clustered run.
        while built.count < Self.itemTarget {
            let eventDay = Int32(rng.next() % UInt64(Self.totalDays))
            let eventPlace = Int8(rng.next() % UInt64(Self.places.count))
            let eventHasGPS = (rng.next() % 100) < 60
            let spanDays = 1 + Int32(rng.next() % 6)
            let perDay = 4 + Int(rng.next() % 90)

            for d in 0..<spanDays {
                let day = min(eventDay + d, Int32(Self.totalDays - 1))
                for _ in 0..<perDay {
                    guard built.count < Self.itemTarget else { break }
                    built.append(Self.makeStub(
                        day: day,
                        place: eventHasGPS ? eventPlace : -1,
                        rng: &rng
                    ))
                }
            }

            // Scatter a few singles (screenshots, one-offs) between events.
            for _ in 0..<3 {
                guard built.count < Self.itemTarget else { break }
                let day = Int32(rng.next() % UInt64(Self.totalDays))
                let hasGPS = (rng.next() % 100) < 40
                let place = hasGPS ? Int8(rng.next() % UInt64(Self.places.count)) : -1
                built.append(Self.makeStub(day: day, place: place, rng: &rng))
            }
        }

        // Screenshot automation: the timeline opens on the NEWEST section —
        // guarantee the last week is a dense, full grid (the random event
        // bursts can leave a sparse 1-photo tail, which photographed as a
        // mostly-empty library).
        if EnterSpaceScreenshotMode.isActive {
            for dayBack in 0..<8 {
                let day = Int32(Self.totalDays - 1 - dayBack)
                let place = Int8(dayBack % Self.places.count)
                let perDay = 12 + (dayBack * 5) % 13
                for _ in 0..<perDay {
                    built.append(Self.makeStub(day: day, place: place, rng: &rng))
                }
            }
        }

        built.sort { ($0.day, $0.secs) < ($1.day, $1.secs) }
        stubs = built

        // Day slices.
        var days: [Int32] = []
        var ranges: [Range<Int>] = []
        var i = 0
        while i < built.count {
            let d = built[i].day
            var j = i
            while j < built.count, built[j].day == d { j += 1 }
            days.append(d)
            ranges.append(i..<j)
            i = j
        }
        dayStartIndex = days
        dayRange = ranges

        // Album membership lists.
        var membership = Array(repeating: [Int](), count: Self.albumNames.count)
        for (idx, s) in built.enumerated() where s.albumsMask != 0 {
            for bit in 0..<Self.albumNames.count where s.albumsMask & (1 << bit) != 0 {
                membership[bit].append(idx)
            }
        }
        albumMembership = membership

        print("📸 MockPhotosLibrary ready: \(stubs.count) items, \(days.count) days, \(Self.albumNames.count) albums")
    }

    private nonisolated static func makeStub(day: Int32, place: Int8, rng: inout PLSplitMix64) -> Stub {
        let roll = rng.next() % 1000
        let kind: MediaIndexItem.Kind
        switch roll {
        case ..<80: kind = .video        // 8%
        case ..<140: kind = .live        // 6%
        case ..<170: kind = .raw         // 3%
        case ..<210: kind = .screenshot  // 4%
        case ..<217: kind = .pano360     // 0.7%
        default: kind = .photo
        }
        let kindRaw = UInt8(MediaIndexItem.Kind.allCases.firstIndex(of: kind)!)
        // Screenshots never carry GPS.
        let effectivePlace = kind == .screenshot ? Int8(-1) : place

        var mask: UInt16 = 0
        if rng.next() % 100 < 9 { // ~9% of items are in 1-2 albums
            mask |= 1 << UInt16(rng.next() % UInt64(albumNames.count))
            if rng.next() % 4 == 0 {
                mask |= 1 << UInt16(rng.next() % UInt64(albumNames.count))
            }
        }
        if kind == .screenshot, rng.next() % 3 == 0 {
            mask |= 1 << 5 // "Screenshots to Sort"
        }

        let favorite = rng.next() % 100 < 4
        let rated = rng.next() % 100 < 10
        let rating: Int8 = rated ? Int8(1 + rng.next() % 5) : 0
        // Daylight-biased capture times (8:00–21:00 mostly).
        let secs = Int32(28_800 + rng.next() % 46_800)

        return Stub(
            day: day, secs: secs, kindRaw: kindRaw, place: effectivePlace,
            favorite: favorite, rating: rating, albumsMask: mask,
            seed: rng.next()
        )
    }

    // MARK: Materialization

    /// UTC calendar so bucketing is deterministic everywhere.
    nonisolated private static let calendar: Calendar = {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "UTC")!
        return c
    }()

    nonisolated private static let monthTitleFormatter: DateFormatter = {
        let f = DateFormatter()
        f.calendar = calendar
        f.timeZone = calendar.timeZone
        f.setLocalizedDateFormatFromTemplate("MMMMyyyy")
        return f
    }()

    nonisolated private static let dayTitleFormatter: DateFormatter = {
        let f = DateFormatter()
        f.calendar = calendar
        f.timeZone = calendar.timeZone
        f.setLocalizedDateFormatFromTemplate("EEEEMMMdyyyy")
        return f
    }()

    private func date(of stub: Stub) -> Date {
        Self.libraryEpoch.addingTimeInterval(TimeInterval(stub.day) * 86_400 + TimeInterval(stub.secs))
    }

    private func item(at index: Int) -> MediaIndexItem {
        let s = stubs[index]
        let d = date(of: s)
        let comps = Self.calendar.dateComponents([.year, .month], from: d)
        let ext: String
        switch s.kind {
        case .photo: ext = s.seed % 3 == 0 ? "jpg" : "heic"
        case .video: ext = s.seed % 4 == 0 ? "mov" : "mp4"
        case .live: ext = "heic"
        case .raw: ext = s.seed % 2 == 0 ? "dng" : "cr3"
        case .screenshot: ext = "png"
        case .pano360: ext = "jpg"
        case .panorama: ext = "jpg"
        }
        let name = s.kind == .screenshot
            ? String(format: "Screenshot_%06d.%@", index, ext)
            : String(format: "IMG_%06d.%@", index, ext)
        let path = String(format: "Photos/%04d/%02d/%@", comps.year!, comps.month!, name)

        // Dimensions / size / duration from the seed.
        let portrait = s.seed & 1 == 0
        var w: Int, h: Int
        var duration: TimeInterval? = nil
        var bytes: Int64
        switch s.kind {
        case .video:
            let uhd = s.seed % 3 == 0
            w = uhd ? 3840 : 1920; h = uhd ? 2160 : 1080
            duration = TimeInterval(3 + s.seed % 420)
            bytes = Int64(duration!) * (uhd ? 6_000_000 : 1_800_000)
        case .live:
            w = portrait ? 3024 : 4032; h = portrait ? 4032 : 3024
            duration = 3
            bytes = Int64(2_500_000 + s.seed % 3_000_000)
        case .raw:
            w = portrait ? 4480 : 6720; h = portrait ? 6720 : 4480
            bytes = Int64(24_000_000 + s.seed % 40_000_000)
        case .screenshot:
            w = 1179; h = 2556
            bytes = Int64(300_000 + s.seed % 4_000_000)
        case .pano360:
            w = 8192; h = 4096
            bytes = Int64(9_000_000 + s.seed % 20_000_000)
        case .panorama:
            w = 12000; h = 4000
            bytes = Int64(6_000_000 + s.seed % 14_000_000)
        case .photo:
            w = portrait ? 3024 : 4032; h = portrait ? 4032 : 3024
            bytes = Int64(1_200_000 + s.seed % 8_000_000)
        }

        var lat: Double? = nil, lon: Double? = nil
        if s.place >= 0 {
            let p = Self.places[Int(s.place)]
            // Deterministic jitter ±0.06° so clusters look organic.
            let j1 = Double(s.seed % 1200) / 10_000.0 - 0.06
            let j2 = Double((s.seed >> 16) % 1200) / 10_000.0 - 0.06
            lat = p.lat + j1
            lon = p.lon + j2
        }

        return MediaIndexItem(
            id: "\(Self.mockRemote):\(path)",
            remote: Self.mockRemote,
            path: path,
            kind: s.kind,
            size: bytes,
            captureDate: d,
            latitude: lat,
            longitude: lon,
            width: w,
            height: h,
            duration: duration,
            favorite: favoriteOverrides[index] ?? s.favorite,
            rating: ratingOverrides[index] ?? (s.rating > 0 ? Int(s.rating) : nil)
        )
    }

    /// Reverse of `item(at:)`'s naming so mutations can address stubs.
    private func stubIndex(forItemID id: MediaIndexItem.ID) -> Int? {
        // IMG_%06d / Screenshot_%06d — parse the ordinal out of the name.
        guard let underscore = id.lastIndex(of: "_"),
              let dot = id.lastIndex(of: ".") else { return nil }
        return Int(id[id.index(after: underscore)..<dot])
    }

    // MARK: Filtering

    private func matches(_ stubIndex: Int, filter: MediaFilter, searchNeedle: String?) -> Bool {
        let s = stubs[stubIndex]
        if let kinds = filter.kinds, !kinds.contains(s.kind) { return false }
        if filter.favoritesOnly, !(favoriteOverrides[stubIndex] ?? s.favorite) { return false }
        if let albumID = filter.albumID {
            guard let bit = Self.albumNames.firstIndex(where: { Self.albumID(for: $0) == albumID }),
                  s.albumsMask & (1 << bit) != 0 else { return false }
        }
        if let needle = searchNeedle, !needle.isEmpty {
            if !searchableText(for: stubIndex, s).contains(needle) { return false }
        }
        return true
    }

    /// Cheap synthetic search corpus: place, kind, year, month name,
    /// album names, filename ordinal. The real index does FTS5 over the
    /// same concepts (plus scene labels + faces).
    private func searchableText(for index: Int, _ s: Stub) -> String {
        var text = String(format: "img_%06d ", index)
        if s.place >= 0 { text += Self.places[Int(s.place)].name.lowercased() + " " }
        text += s.kind.rawValue + " " + s.kind.displayName.lowercased() + " "
        let d = date(of: s)
        let comps = Self.calendar.dateComponents([.year, .month], from: d)
        text += "\(comps.year!) " + Self.monthNamesLower[comps.month! - 1] + " "
        if s.albumsMask != 0 {
            for bit in 0..<Self.albumNames.count where s.albumsMask & (1 << bit) != 0 {
                text += Self.albumNames[bit].lowercased() + " "
            }
        }
        return text
    }

    private nonisolated static let monthNamesLower = [
        "january", "february", "march", "april", "may", "june", "july",
        "august", "september", "october", "november", "december",
    ]

    private nonisolated static func albumID(for name: String) -> String {
        "album-" + name.lowercased().replacingOccurrences(of: " ", with: "-")
    }

    private func normalizedNeedle(_ filter: MediaFilter) -> String? {
        filter.searchText?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    /// Simulated index latency so the UI's async paging is exercised
    /// honestly (the real core hits encrypted SQLite off-main).
    private func simulateQueryLatency() async {
        try? await Task.sleep(nanoseconds: 2_000_000) // 2 ms
    }

    // MARK: - PhotosLibraryDataSource

    func sections(zoom: TimelineZoom, filter: MediaFilter) async -> [TimelineSection] {
        await simulateQueryLatency()
        queryCounter += 1
        let needle = normalizedNeedle(filter)

        var result: [TimelineSection] = []
        var bucketKey = ""
        var bucketStart = Date.distantPast
        var bucketCount = 0

        func flush(nextStart: Date?) {
            guard bucketCount > 0 else { return }
            let end: Date
            switch zoom {
            case .year: end = Self.calendar.date(byAdding: .year, value: 1, to: bucketStart)!
            case .month: end = Self.calendar.date(byAdding: .month, value: 1, to: bucketStart)!
            case .day: end = bucketStart.addingTimeInterval(86_400)
            }
            result.append(TimelineSection(
                id: bucketKey,
                title: Self.sectionTitle(zoom: zoom, start: bucketStart),
                // Canonical `TimelineSection` carries observed start/end; the
                // UI reads the half-open `[bucketStart, end)` through the
                // `dateRange` extension. Pass the bucket boundaries so the
                // mock's day-slice binary search below is unchanged.
                startDate: bucketStart,
                endDate: end,
                itemCount: bucketCount
            ))
            bucketCount = 0
            _ = nextStart
        }

        // One ascending pass over day slices; days are pre-bucketed so we
        // only compute calendar components once per day, not per item.
        for (dayIdx, range) in dayRange.enumerated() {
            let dayDate = Self.libraryEpoch.addingTimeInterval(TimeInterval(dayStartIndex[dayIdx]) * 86_400)
            let key = Self.bucketKey(zoom: zoom, date: dayDate)
            if key != bucketKey {
                flush(nextStart: dayDate)
                bucketKey = key
                bucketStart = Self.bucketStart(zoom: zoom, date: dayDate)
            }
            if filter.isTrivial {
                bucketCount += range.count
            } else {
                for i in range where matches(i, filter: filter, searchNeedle: needle) {
                    bucketCount += 1
                }
            }
        }
        flush(nextStart: nil)
        // NEWEST FIRST — the real store orders sections capture_ts DESC and
        // the timeline's start-at-newest logic assumes it; the mock's
        // ascending order violated the contract (screenshots opened on the
        // sparse oldest tail instead of the dense newest days).
        return result.reversed()
    }

    private nonisolated static func bucketKey(zoom: TimelineZoom, date: Date) -> String {
        let c = calendar.dateComponents([.year, .month, .day], from: date)
        switch zoom {
        case .year: return String(format: "%04d", c.year!)
        case .month: return String(format: "%04d-%02d", c.year!, c.month!)
        case .day: return String(format: "%04d-%02d-%02d", c.year!, c.month!, c.day!)
        }
    }

    private nonisolated static func bucketStart(zoom: TimelineZoom, date: Date) -> Date {
        let c: DateComponents
        switch zoom {
        case .year: c = calendar.dateComponents([.year], from: date)
        case .month: c = calendar.dateComponents([.year, .month], from: date)
        case .day: c = calendar.dateComponents([.year, .month, .day], from: date)
        }
        return calendar.date(from: c)!
    }

    private nonisolated static func sectionTitle(zoom: TimelineZoom, start: Date) -> String {
        switch zoom {
        case .year:
            return String(format: "%04d", calendar.component(.year, from: start))
        case .month:
            return monthTitleFormatter.string(from: start)
        case .day:
            return dayTitleFormatter.string(from: start)
        }
    }

    func items(inSection section: TimelineSection, filter: MediaFilter) async -> [MediaIndexItem] {
        await simulateQueryLatency()
        queryCounter += 1
        let needle = normalizedNeedle(filter)

        // Binary-search the day slices covered by the section range.
        let startDay = Int32(section.dateRange.lowerBound.timeIntervalSince(Self.libraryEpoch) / 86_400)
        let endDay = Int32(ceil(section.dateRange.upperBound.timeIntervalSince(Self.libraryEpoch) / 86_400))
        var lo = dayStartIndex.startIndex
        var hi = dayStartIndex.endIndex
        while lo < hi {
            let mid = (lo + hi) / 2
            if dayStartIndex[mid] < startDay { lo = mid + 1 } else { hi = mid }
        }

        var out: [MediaIndexItem] = []
        var d = lo
        while d < dayStartIndex.count, dayStartIndex[d] < endDay {
            for i in dayRange[d] where matches(i, filter: filter, searchNeedle: needle) {
                out.append(item(at: i))
            }
            d += 1
        }
        return out
    }

    func allGPSItems(filter: MediaFilter) async -> [MediaIndexItem] {
        await simulateQueryLatency()
        queryCounter += 1
        let needle = normalizedNeedle(filter)
        var out: [MediaIndexItem] = []
        for i in stubs.indices where stubs[i].place >= 0 {
            if matches(i, filter: filter, searchNeedle: needle) {
                out.append(item(at: i))
            }
        }
        return out
    }

    func albums() async -> [PhotosAlbum] {
        await simulateQueryLatency()
        queryCounter += 1
        return Self.albumNames.enumerated().map { bit, name in
            let members = albumMembership[bit]
            return PhotosAlbum(
                id: Self.albumID(for: name),
                title: name,
                itemCount: members.count,
                keyItem: members.first.map { item(at: $0) }
            )
        }
    }

    func items(inAlbum albumID: PhotosAlbum.ID) async -> [MediaIndexItem] {
        await simulateQueryLatency()
        queryCounter += 1
        guard let bit = Self.albumNames.firstIndex(where: { Self.albumID(for: $0) == albumID }) else {
            return []
        }
        return albumMembership[bit].map { item(at: $0) }
    }

    // MARK: Thumbnails

    func thumbnail(for item: MediaIndexItem, size: CGSize) async -> PLPlatformImage? {
        let pixelWidth = max(32, Int(size.width.rounded()))
        let key = "\(item.id)#\(pixelWidth)" as NSString
        if let cached = thumbCache.object(forKey: key) { return cached }
        // First decode of a thumb costs a few ms in the real cache too.
        try? await Task.sleep(nanoseconds: 1_500_000)
        guard let stubIdx = stubIndex(forItemID: item.id) else { return nil }
        // Screenshot automation: REAL photography (Lorem Picsum demo set),
        // never the synthetic gradient thumbs.
        if EnterSpaceScreenshotMode.isActive,
           let demo = EnterSpaceScreenshotMode.demoPhotoImage(index: stubIdx) {
            thumbCache.setObject(demo, forKey: key)
            return demo
        }
        let seed = stubs[stubIdx].seed
        guard let img = Self.renderGradientThumb(
            seed: seed,
            kind: item.kind,
            width: pixelWidth,
            height: pixelWidth
        ) else { return nil }
        thumbCache.setObject(img, forKey: key)
        return img
    }

    /// Deterministic "photo": diagonal two-tone gradient + soft highlight,
    /// hues derived from the item seed.
    private nonisolated static func renderGradientThumb(seed: UInt64, kind: MediaIndexItem.Kind, width: Int, height: Int) -> PLPlatformImage? {
        let hue1 = CGFloat(seed % 360) / 360
        let hue2 = CGFloat((seed >> 9) % 360) / 360
        let c1 = rgb(hue: hue1, saturation: 0.55, brightness: 0.82)
        let c2 = rgb(hue: hue2, saturation: 0.65, brightness: 0.45)

        let space = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: nil, width: width, height: height,
            bitsPerComponent: 8, bytesPerRow: 0, space: space,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }

        let colors = [
            CGColor(red: c1.0, green: c1.1, blue: c1.2, alpha: 1),
            CGColor(red: c2.0, green: c2.1, blue: c2.2, alpha: 1),
        ] as CFArray
        guard let gradient = CGGradient(colorsSpace: space, colors: colors, locations: [0, 1]) else { return nil }
        let flip = seed & 2 == 0
        ctx.drawLinearGradient(
            gradient,
            start: .zero,
            end: CGPoint(x: flip ? width : 0, y: height),
            options: []
        )

        // Soft "subject" highlight blob.
        let bx = CGFloat(20 + seed % 60) / 100 * CGFloat(width)
        let by = CGFloat(20 + (seed >> 6) % 60) / 100 * CGFloat(height)
        let radius = CGFloat(width) * 0.38
        if let radial = CGGradient(
            colorsSpace: space,
            colors: [
                CGColor(red: 1, green: 1, blue: 1, alpha: 0.35),
                CGColor(red: 1, green: 1, blue: 1, alpha: 0),
            ] as CFArray,
            locations: [0, 1]
        ) {
            ctx.drawRadialGradient(
                radial,
                startCenter: CGPoint(x: bx, y: by), startRadius: 0,
                endCenter: CGPoint(x: bx, y: by), endRadius: radius,
                options: []
            )
        }

        // 360s get a horizon line so they read differently in the grid.
        if kind == .pano360 {
            ctx.setStrokeColor(CGColor(red: 1, green: 1, blue: 1, alpha: 0.6))
            ctx.setLineWidth(CGFloat(height) * 0.02)
            ctx.move(to: CGPoint(x: 0, y: CGFloat(height) * 0.5))
            ctx.addLine(to: CGPoint(x: CGFloat(width), y: CGFloat(height) * 0.5))
            ctx.strokePath()
        }

        guard let cgImage = ctx.makeImage() else { return nil }
        #if canImport(UIKit)
        return UIImage(cgImage: cgImage)
        #else
        return NSImage(cgImage: cgImage, size: NSSize(width: width, height: height))
        #endif
    }

    private nonisolated static func rgb(hue: CGFloat, saturation s: CGFloat, brightness v: CGFloat) -> (CGFloat, CGFloat, CGFloat) {
        let h = (hue - floor(hue)) * 6
        let i = Int(h)
        let f = h - CGFloat(i)
        let p = v * (1 - s)
        let q = v * (1 - s * f)
        let t = v * (1 - s * (1 - f))
        switch i % 6 {
        case 0: return (v, t, p)
        case 1: return (q, v, p)
        case 2: return (p, v, t)
        case 3: return (p, q, v)
        case 4: return (t, p, v)
        default: return (v, p, q)
        }
    }

    // MARK: - PhotosLibraryMutating

    func setFavorite(_ favorite: Bool, itemID: MediaIndexItem.ID) async {
        guard let idx = stubIndex(forItemID: itemID) else { return }
        favoriteOverrides[idx] = favorite
    }

    func setRating(_ rating: Int?, itemID: MediaIndexItem.ID) async {
        guard let idx = stubIndex(forItemID: itemID) else { return }
        ratingOverrides[idx] = rating
    }

    // MARK: - Diagnostics

    func debugStats() -> (itemCount: Int, dayCount: Int, queryCount: Int) {
        (stubs.count, dayStartIndex.count, queryCounter)
    }
}
