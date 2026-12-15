//
//  StubRCServer.swift
//  EnterSpaceTests
//
//  A tiny scripted HTTP server on an ephemeral 127.0.0.1 port that answers
//  rclone RC calls with canned JSON, so the sync engine's poll loop can be fed
//  the exact job/status, core/stats and core/transferred payloads rclone emits
//  (a rate-limited destination, a vanished job, a refused read...) without a
//  real transfer. Pair with `Rclone.qaRcUrlOverride = stub.url`.
//
//  Pure POSIX sockets: runs on macOS and in the iOS simulator, and never
//  touches the network beyond loopback.
//

import Foundation
import Darwin

final class StubRCServer: @unchecked Sendable {

    struct Request {
        let path: String
        let body: [String: Any]
        let authorization: String?
    }

    struct Reply {
        var status = 200
        var json: Any
        init(_ json: Any = [String: Any](), status: Int = 200) { self.json = json; self.status = status }
        /// rclone's own error shape.
        static func error(_ message: String, path: String, status: Int = 500) -> Reply {
            Reply(["error": message, "path": path, "status": status], status: status)
        }
    }

    /// `call` is the 1-based count of requests this path has had, including this one.
    typealias Handler = @Sendable (Request, _ call: Int) -> Reply

    private let lock = NSLock()
    private var handlers: [String: Handler] = [:]
    private var counts: [String: Int] = [:]
    private var log: [Request] = []
    private var listenFD: Int32 = -1
    private(set) var port: UInt16 = 0

    var url: URL { URL(string: "http://127.0.0.1:\(port)/")! }

    init() throws {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw NSError(domain: "StubRCServer", code: 1) }
        var yes: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        let bound = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bound == 0, listen(fd, 16) == 0 else { close(fd); throw NSError(domain: "StubRCServer", code: 2) }
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &len) }
        }
        port = UInt16(bigEndian: addr.sin_port)
        listenFD = fd
        let thread = Thread { [weak self] in self?.acceptLoop(fd) }
        thread.name = "StubRCServer.accept"
        thread.start()
    }

    deinit { stop() }

    func stop() {
        lock.lock()
        let fd = listenFD
        listenFD = -1
        lock.unlock()
        // The accept loop notices `listenFD < 0` within its poll interval and exits;
        // closing here is safe because it no longer touches the descriptor then.
        if fd >= 0 { close(fd) }
    }

    /// Answer `path` (e.g. "job/status") with `handler`. Unregistered paths get `{}`.
    func on(_ path: String, _ handler: @escaping Handler) {
        lock.lock(); handlers[path] = handler; lock.unlock()
    }

    func on(_ path: String, json: Any, status: Int = 200) {
        on(path) { _, _ in Reply(json, status: status) }
    }

    /// The i-th call gets `replies[i]`; the last one repeats.
    func sequence(_ path: String, _ replies: [Reply]) {
        on(path) { _, call in replies[min(call, replies.count) - 1] }
    }

    func requests(to path: String) -> [Request] {
        lock.lock(); defer { lock.unlock() }
        return log.filter { $0.path == path }
    }

    func callCount(_ path: String) -> Int { requests(to: path).count }

    // MARK: - Serving

    private var stopped: Bool { lock.lock(); defer { lock.unlock() }; return listenFD < 0 }

    private func acceptLoop(_ fd: Int32) {
        // poll() with a short timeout: closing a listening socket does not wake a
        // blocked accept() on macOS, which would leak one thread per stopped server.
        while !stopped {
            var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let ready = poll(&pfd, 1, 100)
            if ready <= 0 { continue }
            let client = accept(fd, nil, nil)
            if client < 0 { continue }
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                self?.serve(client)
            }
        }
    }

    private func serve(_ fd: Int32) {
        defer { close(fd) }
        var noSigPipe: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
        var buffer = Data()
        var headerEnd: Range<Data.Index>?
        var chunk = [UInt8](repeating: 0, count: 8192)
        while headerEnd == nil {
            let n = read(fd, &chunk, chunk.count)
            if n <= 0 { return }
            buffer.append(chunk, count: n)
            headerEnd = buffer.range(of: Data("\r\n\r\n".utf8))
        }
        guard let end = headerEnd else { return }
        let head = String(decoding: buffer[..<end.lowerBound], as: UTF8.self)
        var lines = head.components(separatedBy: "\r\n")
        let requestLine = lines.removeFirst().split(separator: " ")
        guard requestLine.count >= 2 else { return }
        var length = 0
        var auth: String?
        for line in lines {
            let lower = line.lowercased()
            if lower.hasPrefix("content-length:") {
                length = Int(line.dropFirst("content-length:".count).trimmingCharacters(in: .whitespaces)) ?? 0
            } else if lower.hasPrefix("authorization:") {
                auth = line.dropFirst("authorization:".count).trimmingCharacters(in: .whitespaces)
            }
        }
        var body = Data(buffer[end.upperBound...])
        while body.count < length {
            let n = read(fd, &chunk, chunk.count)
            if n <= 0 { break }
            body.append(chunk, count: n)
        }
        let path = String(requestLine[1]).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let parsed = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] ?? [:]
        let request = Request(path: path, body: parsed, authorization: auth)

        lock.lock()
        log.append(request)
        let call = (counts[path] ?? 0) + 1
        counts[path] = call
        let handler = handlers[path]
        lock.unlock()

        let reply = handler?(request, call) ?? Reply()
        let payload: Data
        if let raw = reply.json as? Data {
            payload = raw                       // deliberately malformed bodies
        } else {
            payload = (try? JSONSerialization.data(withJSONObject: reply.json)) ?? Data("{}".utf8)
        }
        var out = Data("HTTP/1.1 \(reply.status) X\r\nContent-Type: application/json\r\nContent-Length: \(payload.count)\r\nConnection: close\r\n\r\n".utf8)
        out.append(payload)
        out.withUnsafeBytes { raw in
            var sent = 0
            while sent < raw.count {
                let n = write(fd, raw.baseAddress! + sent, raw.count - sent)
                if n <= 0 { break }
                sent += n
            }
        }
    }
}
