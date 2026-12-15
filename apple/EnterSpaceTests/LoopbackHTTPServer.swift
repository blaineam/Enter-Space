//
//  LoopbackHTTPServer.swift
//  EnterSpaceTests
//
//  A tiny in-process HTTP/1.1 server bound to the loopback interface, used to
//  stand in for the rclone media session (`http://127.0.0.1:<port>/<key>/<file>`)
//  so the gallery's remote media items can be exercised without rclone, the
//  network or any real account. Routes are exact paths; unknown paths are 404.
//  Honors single-range `Range: bytes=a-b` requests (AVFoundation needs them).
//

import Foundation
import Network

nonisolated final class LoopbackHTTPServer: @unchecked Sendable {

    struct Reply: Sendable {
        var status: Int = 200
        var contentType: String = "application/octet-stream"
        var body: Data = Data()
    }

    private let listener: NWListener
    private let queue = DispatchQueue(label: "es.tests.loopback-http")
    private let lock = NSLock()
    private var routes: [String: Reply] = [:]
    private var seen: [String] = []
    private(set) var port: UInt16 = 0

    init() throws {
        let params = NWParameters.tcp
        params.requiredInterfaceType = .loopback
        listener = try NWListener(using: params, on: .any)
    }

    /// `127.0.0.1:<port>` — what `MediaServerSession.serverAddress` expects.
    var address: String { "127.0.0.1:\(port)" }

    func set(_ path: String, _ reply: Reply) {
        lock.withLock { routes[path] = reply }
    }

    func set(_ path: String, contentType: String, body: Data, status: Int = 200) {
        set(path, Reply(status: status, contentType: contentType, body: body))
    }

    /// Paths requested so far, in arrival order.
    var requestedPaths: [String] { lock.withLock { seen } }

    func start() async throws {
        listener.newConnectionHandler = { [weak self] conn in self?.handle(conn) }
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            let once = OnceBox()
            listener.stateUpdateHandler = { [weak self] state in
                guard let self else { return }
                switch state {
                case .ready:
                    self.port = self.listener.port?.rawValue ?? 0
                    if once.fire() { cont.resume() }
                case .failed(let error):
                    if once.fire() { cont.resume(throwing: error) }
                default:
                    break
                }
            }
            listener.start(queue: queue)
        }
    }

    func stop() {
        listener.cancel()
    }

    private final class OnceBox: @unchecked Sendable {
        private let lock = NSLock()
        private var done = false
        func fire() -> Bool { lock.withLock { if done { return false }; done = true; return true } }
    }

    private func handle(_ conn: NWConnection) {
        conn.start(queue: queue)
        conn.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] data, _, _, _ in
            guard let self, let data, let text = String(data: data, encoding: .utf8) else {
                conn.cancel()
                return
            }
            let lines = text.components(separatedBy: "\r\n")
            let parts = (lines.first ?? "").split(separator: " ")
            let method = parts.first.map(String.init) ?? "GET"
            var path = parts.count > 1 ? String(parts[1]) : "/"
            if let q = path.firstIndex(of: "?") { path = String(path[..<q]) }
            path = path.removingPercentEncoding ?? path
            var range: (Int, Int?)?
            for line in lines.dropFirst() where line.lowercased().hasPrefix("range:") {
                let spec = line.dropFirst(6).trimmingCharacters(in: .whitespaces).lowercased()
                if spec.hasPrefix("bytes=") {
                    let nums = spec.dropFirst(6).split(separator: "-", omittingEmptySubsequences: false)
                    if let start = nums.first.flatMap({ Int($0) }) {
                        range = (start, nums.count > 1 ? Int(nums[1]) : nil)
                    }
                }
            }
            let reply: Reply = self.lock.withLock {
                self.seen.append(path)
                return self.routes[path] ?? Reply(status: 404, contentType: "text/plain", body: Data("not found".utf8))
            }
            self.respond(conn, method: method, reply: reply, range: range)
        }
    }

    private func respond(_ conn: NWConnection, method: String, reply: Reply, range: (Int, Int?)?) {
        var status = reply.status
        var body = reply.body
        var extra = "Accept-Ranges: bytes\r\n"
        if status == 200, let (start, end) = range, start < reply.body.count {
            let last = min(end ?? (reply.body.count - 1), reply.body.count - 1)
            body = reply.body.subdata(in: start..<(last + 1))
            extra += "Content-Range: bytes \(start)-\(last)/\(reply.body.count)\r\n"
            status = 206
        }
        let head = "HTTP/1.1 \(status) \(HTTPURLResponse.localizedString(forStatusCode: status))\r\n"
            + "Content-Type: \(reply.contentType)\r\nContent-Length: \(body.count)\r\n\(extra)Connection: close\r\n\r\n"
        var out = Data(head.utf8)
        if method != "HEAD" { out.append(body) }
        conn.send(content: out, contentContext: .finalMessage, isComplete: true,
                  completion: .contentProcessed { _ in conn.cancel() })
    }
}
