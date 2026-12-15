//
//  CarPlayMediaServer.swift
//  Enter Space
//
//  CarPlay video leaves the phone over AirPlay, and the car fetches the media
//  URL ITSELF. Theater's normal sources can't be fetched by the car: streamed
//  titles live behind the app's loopback rclone server (127.0.0.1 is the car
//  itself from the car's side), and offline titles are encrypted at rest.
//
//  So during a CarPlay video session the app serves the title to the car from
//  a tiny HTTP/1.1 range server of its own:
//    * bound ONLY to the phone's CarPlay-link address (never loopback, never
//      the internet-facing interfaces),
//    * every URL carries a random per-session token,
//    * offline titles are decrypted per range in memory (no plaintext file),
//    * streamed titles are proxied to the local rclone server with its login,
//    * it stops with the CarPlay playback session.
//

#if os(iOS)
import AVFoundation
import Foundation
import MediaStream
import Network
import Security
import os

// MARK: - Range sources

protocol CarPlayRangeSource: Sendable {
    var contentType: String { get }
    func size() async throws -> Int64
    func read(offset: Int64, length: Int) async throws -> Data
}

/// Encrypted offline title, decrypted per range in memory.
struct CarPlayOfflineRangeSource: CarPlayRangeSource {
    let store: OfflineMediaStore
    let id: String
    let contentType: String

    func size() async throws -> Int64 { try await store.plainSize(of: id) }

    func read(offset: Int64, length: Int) async throws -> Data {
        try await store.readPlain(id, offset: offset, length: length)
    }
}

/// Streamed title: range requests against the app's own rclone HTTPS server.
final class CarPlayRCRangeSource: CarPlayRangeSource, @unchecked Sendable {
    let url: URL
    let authorization: String?
    let contentType: String
    private let lock = NSLock()
    private var cachedSize: Int64?

    init(url: URL, authorization: String?, contentType: String) {
        self.url = url
        self.authorization = authorization
        self.contentType = contentType
    }

    private func requireWindow() throws {
        // Streamed titles are served only while the user's streaming window is open.
        guard CarPlayStreamingAccess.isWindowOpen else { throw URLError(.userAuthenticationRequired) }
    }

    private func request(range: String) -> URLRequest {
        var request = URLRequest(url: url)
        request.setValue(range, forHTTPHeaderField: "Range")
        if let authorization { request.setValue(authorization, forHTTPHeaderField: "Authorization") }
        request.timeoutInterval = 60
        return request
    }

    func size() async throws -> Int64 {
        try requireWindow()
        if let cached = lock.withLock({ cachedSize }) { return cached }
        let (_, response) = try await MediaStreamConfiguration.trustEvaluatingSession
            .data(for: request(range: "bytes=0-0"))
        guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
        var total: Int64?
        if let range = http.value(forHTTPHeaderField: "Content-Range"),
           let slash = range.lastIndex(of: "/") {
            total = Int64(range[range.index(after: slash)...])
        } else if http.statusCode == 200 {
            total = http.expectedContentLength > 0 ? http.expectedContentLength : nil
        }
        guard let total else { throw URLError(.badServerResponse) }
        lock.withLock { cachedSize = total }
        return total
    }

    func read(offset: Int64, length: Int) async throws -> Data {
        try requireWindow()
        let (data, response) = try await MediaStreamConfiguration.trustEvaluatingSession
            .data(for: request(range: "bytes=\(offset)-\(offset + Int64(length) - 1)"))
        guard let http = response as? HTTPURLResponse, http.statusCode == 206 || http.statusCode == 200 else {
            throw URLError(.badServerResponse)
        }
        return data
    }
}

// MARK: - Server

final class CarPlayMediaServer: @unchecked Sendable {
    static let shared = CarPlayMediaServer()

    private let queue = DispatchQueue(label: "carplay.media.server")
    private let lock = NSLock()
    private var listener: NWListener?
    private var sources: [String: CarPlayRangeSource] = [:]
    private var token = ""
    private var host = ""
    private var port: UInt16 = 0

    private static let sliceSize = 4 * 1024 * 1024

    private init() {}

    // MARK: Addresses

    /// Non-loopback IPv4 addresses with their interface names.
    static func addresses() -> [(name: String, ip: String)] {
        var result: [(String, String)] = []
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0, let first = head else { return [] }
        defer { freeifaddrs(head) }
        for ptr in sequence(first: first, next: { $0.pointee.ifa_next }) {
            let addr = ptr.pointee
            guard let sa = addr.ifa_addr, sa.pointee.sa_family == UInt8(AF_INET),
                  (addr.ifa_flags & UInt32(IFF_UP)) != 0,
                  (addr.ifa_flags & UInt32(IFF_LOOPBACK)) == 0 else { continue }
            var name = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            getnameinfo(sa, socklen_t(sa.pointee.sa_len), &name, socklen_t(name.count),
                        nil, 0, NI_NUMERICHOST)
            result.append((String(cString: addr.ifa_name), String(cString: name)))
        }
        return result
    }

    /// The phone's address on the CarPlay link: the link-local USB/NCM
    /// address when wired, else a Wi-Fi/Ethernet address (wireless CarPlay).
    /// Never a VPN, cellular or loopback address.
    static func carPlayLinkAddress() -> String? {
        let all = addresses()
        if let linkLocal = all.first(where: { $0.ip.hasPrefix("169.254.") }) { return linkLocal.ip }
        return all.first(where: { $0.name.hasPrefix("en") })?.ip
    }

    // MARK: Lifecycle

    /// Register a source and return the URL the car should fetch, starting the
    /// listener on first use. nil when there is no CarPlay link address.
    func url(for source: CarPlayRangeSource, id: String, fileExtension: String) async -> URL? {
        guard await startIfNeeded() else { return nil }
        let (token, host, port): (String, String, UInt16) = lock.withLock {
            sources[id] = source
            return (self.token, self.host, self.port)
        }
        let ext = fileExtension.isEmpty ? "mp4" : fileExtension
        return URL(string: "http://\(host):\(port)/\(token)/\(id).\(ext)")
    }

    func stop() {
        lock.withLock {
            listener?.cancel()
            listener = nil
            sources.removeAll()
            token = ""
            port = 0
        }
    }

    private func startIfNeeded() async -> Bool {
        if lock.withLock({ listener != nil && port != 0 }) { return true }
        guard let ip = Self.carPlayLinkAddress(), let ipv4 = IPv4Address(ip) else { return false }

        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(ipv4), port: .any)
        guard let listener = try? NWListener(using: parameters) else { return false }

        var randomBytes = [UInt8](repeating: 0, count: 16)
        _ = SecRandomCopyBytes(kSecRandomDefault, randomBytes.count, &randomBytes)
        let newToken = randomBytes.map { String(format: "%02x", $0) }.joined()

        listener.newConnectionHandler = { [weak self] connection in self?.accept(connection) }

        return await withCheckedContinuation { continuation in
            let resumed = OSAllocatedUnfairLock(initialState: false)
            @Sendable func finish(_ value: Bool) {
                let first = resumed.withLock { done -> Bool in
                    if done { return false }
                    done = true
                    return true
                }
                if first { continuation.resume(returning: value) }
            }
            listener.stateUpdateHandler = { [weak self, weak listener] state in
                switch state {
                case .ready:
                    let boundPort = listener?.port?.rawValue ?? 0
                    self?.lock.withLock {
                        self?.token = newToken
                        self?.host = ip
                        self?.port = boundPort
                    }
                    finish(boundPort != 0)
                case .failed:
                    finish(false)
                default: break
                }
            }
            lock.withLock { self.listener = listener }
            listener.start(queue: queue)
        }
    }

    // MARK: Connections

    private func accept(_ connection: NWConnection) {
        connection.start(queue: queue)
        Task { [weak self] in
            await self?.serve(connection)
            connection.cancel()
        }
    }

    private func receive(_ connection: NWConnection) async -> Data? {
        await withCheckedContinuation { continuation in
            connection.receive(minimumIncompleteLength: 1, maximumLength: 16 * 1024) { data, _, _, _ in
                continuation.resume(returning: data)
            }
        }
    }

    private func send(_ connection: NWConnection, _ data: Data) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            connection.send(content: data, completion: .contentProcessed { error in
                if let error { continuation.resume(throwing: error) } else { continuation.resume() }
            })
        }
    }

    private func respond(_ connection: NWConnection, status: String) async {
        let body = "HTTP/1.1 \(status)\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
        try? await send(connection, Data(body.utf8))
    }

    private func serve(_ connection: NWConnection) async {
        guard let data = await receive(connection), let request = String(data: data, encoding: .utf8) else { return }
        let lines = request.components(separatedBy: "\r\n")
        let parts = (lines.first ?? "").split(separator: " ")
        guard parts.count >= 2, parts[0] == "GET" || parts[0] == "HEAD" else {
            await respond(connection, status: "405 Method Not Allowed"); return
        }
        let isHead = parts[0] == "HEAD"

        // /<token>/<id>.<ext>
        let segments = parts[1].split(separator: "/").map(String.init)
        let (expectedToken, source): (String, CarPlayRangeSource?) = lock.withLock {
            let id = segments.count == 2 ? (segments[1] as NSString).deletingPathExtension : ""
            return (token, sources[id])
        }
        guard segments.count == 2, !expectedToken.isEmpty, segments[0] == expectedToken, let source else {
            await respond(connection, status: "404 Not Found"); return
        }

        do {
            let total = try await source.size()
            var start: Int64 = 0
            var end: Int64 = total - 1
            var partial = false
            if let rangeLine = lines.first(where: { $0.lowercased().hasPrefix("range:") }),
               let eq = rangeLine.firstIndex(of: "=") {
                let spec = rangeLine[rangeLine.index(after: eq)...].split(separator: "-", omittingEmptySubsequences: false)
                if let s = spec.first.flatMap({ Int64($0.trimmingCharacters(in: .whitespaces)) }) {
                    start = s
                    if spec.count > 1, let e = Int64(spec[1].trimmingCharacters(in: .whitespaces)) { end = e }
                    partial = true
                }
            }
            end = min(end, total - 1)
            guard start >= 0, start <= end else {
                await respond(connection, status: "416 Range Not Satisfiable"); return
            }
            let length = end - start + 1
            var header = partial ? "HTTP/1.1 206 Partial Content\r\n" : "HTTP/1.1 200 OK\r\n"
            header += "Content-Type: \(source.contentType)\r\nAccept-Ranges: bytes\r\nConnection: close\r\n"
            header += "Content-Length: \(length)\r\n"
            if partial { header += "Content-Range: bytes \(start)-\(end)/\(total)\r\n" }
            header += "\r\n"
            try await send(connection, Data(header.utf8))
            guard !isHead else { return }

            // Fetch the next slice while the current one is being sent: a remote
            // read has a start-up cost, so serial fetches starve the car's player.
            func fetch(_ at: Int64) -> Task<Data, Error> {
                let want = Int(min(Int64(Self.sliceSize), end - at + 1))
                return Task { try await source.read(offset: at, length: want) }
            }
            var offset = start
            var pending: Task<Data, Error>? = fetch(offset)
            defer { pending?.cancel() }
            while offset <= end, let current = pending {
                let chunk = try await current.value
                if chunk.isEmpty { pending = nil; break }
                let next = offset + Int64(chunk.count)
                pending = next <= end ? fetch(next) : nil
                try await send(connection, chunk)
                offset = next
            }
        } catch {
            // The car closed the connection, or the source failed; nothing to add.
        }
    }
}
#endif

#if os(iOS)
// MARK: - Audio track choice for the car

/// The car plays the file it is served by itself, so a mid-stream audio switch
/// made on the phone's player never reaches it. Which audio track an MP4
/// plays by default is decided by the tracks' `tkhd` "enabled" flags, a few
/// header bytes inside `moov`. This wraps a source and flips those bytes while
/// serving, so a reload hands the car a file whose chosen audio track is the
/// enabled one. Nothing on disk is modified.
final class CarPlayAudioSelectingSource: CarPlayRangeSource, @unchecked Sendable {
    private struct AudioTrackHeader {
        /// Absolute file offset of the tkhd flags' low byte.
        let flagsByteOffset: Int64
        let originalFlags: UInt8
        /// ISO 639-2 language from the track's mdhd, nil when undetermined.
        let language: String?
    }

    private let inner: CarPlayRangeSource
    private let lock = NSLock()
    private var selected: Int?
    private var headers: [AudioTrackHeader]?
    private var locating: Task<[AudioTrackHeader], Never>?

    init(inner: CarPlayRangeSource) { self.inner = inner }

    /// True when the underlying source is a streamed (network) title.
    var isStreamed: Bool { inner is CarPlayRCRangeSource }

    var contentType: String { inner.contentType }

    /// Which audio track (in file order) the car should play; nil = leave as stored.
    func selectAudioTrack(_ index: Int?) { lock.withLock { selected = index } }

    func size() async throws -> Int64 { try await inner.size() }

    struct TrackSummary {
        let language: String?
        let isDefault: Bool
    }

    /// The file's audio tracks in file order (language names, default flag).
    func audioTrackSummaries() async -> [TrackSummary] {
        await audioHeaders().map { header in
            TrackSummary(
                language: header.language.flatMap { Locale.current.localizedString(forLanguageCode: $0) },
                isDefault: header.originalFlags & 0x01 != 0)
        }
    }

    /// The audio track the car will play: the user's choice, else the file's default.
    func currentAudioIndex() async -> Int {
        let tracks = await audioHeaders()
        if let choice = lock.withLock({ selected }), tracks.indices.contains(choice) { return choice }
        return tracks.firstIndex { $0.originalFlags & 0x01 != 0 } ?? 0
    }

    func read(offset: Int64, length: Int) async throws -> Data {
        var data = try await inner.read(offset: offset, length: length)
        guard let choice = lock.withLock({ selected }), !data.isEmpty else { return data }
        let tracks = await audioHeaders()
        guard tracks.indices.contains(choice) else {
            CarPlayTheaterPlayer.note("audio overlay: choice #\(choice) but \(tracks.count) audio tracks found")
            return data
        }
        for (index, track) in tracks.enumerated() {
            let at = track.flagsByteOffset - offset
            guard at >= 0, at < Int64(data.count) else { continue }
            let byte = index == choice ? (track.originalFlags | 0x01) : (track.originalFlags & ~0x01)
            data[data.startIndex + Int(at)] = byte
            CarPlayTheaterPlayer.note("audio overlay: track #\(index) flags \(String(track.originalFlags, radix: 16))→\(String(byte, radix: 16)) (chosen #\(choice))")
        }
        return data
    }

    // MARK: moov parsing

    private func audioHeaders() async -> [AudioTrackHeader] {
        if let cached = lock.withLock({ headers }) { return cached }
        let task: Task<[AudioTrackHeader], Never> = lock.withLock {
            if let locating { return locating }
            let created = Task { [inner] in await Self.locate(in: inner) }
            locating = created
            return created
        }
        let result = await task.value
        lock.withLock { headers = result }
        return result
    }

    private static func readFully(_ source: CarPlayRangeSource, offset: Int64, length: Int) async throws -> Data {
        var out = Data()
        while out.count < length {
            let chunk = try await source.read(offset: offset + Int64(out.count), length: length - out.count)
            if chunk.isEmpty { break }
            out.append(chunk)
        }
        return out
    }

    private static func be32(_ d: Data, _ at: Int) -> UInt32 {
        d[d.startIndex + at ..< d.startIndex + at + 4].reduce(0) { ($0 << 8) | UInt32($1) }
    }

    private static func be64(_ d: Data, _ at: Int) -> UInt64 {
        d[d.startIndex + at ..< d.startIndex + at + 8].reduce(0) { ($0 << 8) | UInt64($1) }
    }

    private static func fourCC(_ d: Data, _ at: Int) -> String {
        String(decoding: d[d.startIndex + at ..< d.startIndex + at + 4], as: UTF8.self)
    }

    private static func locate(in source: CarPlayRangeSource) async -> [AudioTrackHeader] {
        guard let total = try? await source.size() else { return [] }
        // Find the top-level moov by hopping box headers.
        var position: Int64 = 0
        var moovStart: Int64?
        var moovSize: Int64 = 0
        while position + 8 <= total {
            guard let head = try? await readFully(source, offset: position, length: 16), head.count >= 8 else { return [] }
            var size = Int64(be32(head, 0))
            if size == 1, head.count >= 16 { size = Int64(be64(head, 8)) } else if size == 0 { size = total - position }
            guard size >= 8 else { return [] }
            if fourCC(head, 4) == "moov" { moovStart = position; moovSize = size; break }
            position += size
        }
        guard let moovStart, moovSize <= 64 * 1024 * 1024,
              let moov = try? await readFully(source, offset: moovStart, length: Int(moovSize)),
              moov.count == Int(moovSize) else { return [] }

        // Children of a box payload range → (type, start, size).
        func children(_ from: Int, _ to: Int) -> [(String, Int, Int)] {
            var out: [(String, Int, Int)] = []
            var p = from
            while p + 8 <= to {
                var size = Int(be32(moov, p))
                var header = 8
                if size == 1, p + 16 <= to { size = Int(be64(moov, p + 8)); header = 16 } else if size == 0 { size = to - p }
                guard size >= header, p + size <= to else { break }
                out.append((fourCC(moov, p + 4), p, size))
                p += size
                _ = header
            }
            return out
        }

        var result: [AudioTrackHeader] = []
        for (type, start, size) in children(8, moov.count) where type == "trak" {
            var tkhdStart: Int?
            var isAudio = false
            var language: String?
            for (childType, childStart, childSize) in children(start + 8, start + size) {
                if childType == "tkhd" { tkhdStart = childStart }
                if childType == "mdia" {
                    for (mType, mStart, mSize) in children(childStart + 8, childStart + childSize) {
                        if mType == "hdlr" && mSize >= 20 {
                            // header(8) + version/flags(4) + pre_defined(4) + handler_type(4)
                            isAudio = fourCC(moov, mStart + 16) == "soun"
                        }
                        if mType == "mdhd" {
                            // v0: header(8)+ver/flags(4)+created(4)+modified(4)+timescale(4)+duration(4) = 28;
                            // v1 widens created/modified/duration to 8 bytes = 40. Then a packed ISO 639-2 code.
                            let version = moov[moov.startIndex + mStart + 8]
                            let at = mStart + (version == 1 ? 40 : 28)
                            if at + 2 <= mStart + mSize {
                                let packed = Int(moov[moov.startIndex + at]) << 8 | Int(moov[moov.startIndex + at + 1])
                                let chars = [(packed >> 10) & 0x1f, (packed >> 5) & 0x1f, packed & 0x1f]
                                if chars.allSatisfy({ $0 >= 1 && $0 <= 26 }) {
                                    let code = String(chars.compactMap { UnicodeScalar(UInt8($0 + 0x60)) }.map(Character.init))
                                    language = code == "und" ? nil : code
                                }
                            }
                        }
                    }
                }
            }
            if isAudio, let tkhdStart {
                let flagsByte = tkhdStart + 11 // header(8) + version(1) + flags[0..2]; low byte is last
                result.append(AudioTrackHeader(flagsByteOffset: moovStart + Int64(flagsByte),
                                               originalFlags: moov[moov.startIndex + flagsByte],
                                               language: language))
            }
        }
        return result
    }
}
#endif
