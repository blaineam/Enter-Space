//
//  P2PFileRequestHost.swift
//  Enter Space
//
//  Receives file-request uploads DIRECTLY from the sender's browser over a
//  WebRTC DataChannel — no storage-provider upload API needed, so Request
//  Files works on EVERY rclone backend (Google Drive, SFTP, crypt, …).
//
//  Signaling rides the tiny Cloudflare relay (rooms keyed by unguessable
//  request ids); file bytes are DTLS-encrypted peer-to-peer and never touch
//  the relay. The app must be open to receive — the monitor keeps one
//  hibernation-friendly WebSocket per active p2p request and answers WebRTC
//  offers as senders arrive.
//
//  Wire protocol (DataChannel "files", ordered/reliable, mirrors the page):
//    sender → {t:"hello", files:[{path,size}], totalBytes}
//    host   → {t:"go"} | {t:"reject", reason}
//    sender → {t:"f", path, size} + binary chunks + {t:"fe"}   (per file)
//    sender → {t:"done"}
//    host   → {t:"received", count}      (bytes are on the requester's disk)
//  Files then upload to the request's destination folder via rclone in the
//  background.
//
//  WebRTC (stasel/WebRTC) links iOS + macOS only — tvOS compiles the stub.
//

import Foundation

#if canImport(WebRTC)
@preconcurrency import WebRTC
#endif

@MainActor
final class P2PFileRequestHost {
    static let shared = P2PFileRequestHost()

    nonisolated static var isSupported: Bool {
        #if canImport(WebRTC)
        return true
        #else
        return false
        #endif
    }

    #if canImport(WebRTC)
    private var listeners: [UUID: P2PRoomListener] = [:]
    #endif

    private init() {}

    /// Reconcile room listeners with the active request registry — the
    /// monitor calls this whenever the registry changes.
    func sync(_ requests: [ActiveFileRequest]) {
        #if canImport(WebRTC)
        let active = requests.filter {
            $0.providerType == "p2p" && !$0.isExpired && !$0.signalURL.isEmpty
        }
        NSLog("🔌 [P2P] sync: %d total requests, %d active p2p", requests.count, active.count)
        let activeIDs = Set(active.map(\.id))
        for (id, listener) in listeners where !activeIDs.contains(id) {
            listener.stop()
            listeners[id] = nil
        }
        for request in active where listeners[request.id] == nil {
            NSLog("🔌 [P2P] Listening for uploads: %@:%@ via %@", request.remote, request.folderPath, request.signalURL)
            listeners[request.id] = P2PRoomListener(request: request)
        }
        #endif
    }
}

#if canImport(WebRTC)

/// One WebSocket to the signaling room of one active request; answers offers
/// from any number of senders (one PeerSession each).
final class P2PRoomListener: NSObject {
    private let request: ActiveFileRequest
    private let queue = DispatchQueue(label: "p2p-room")
    private var socket: URLSessionWebSocketTask?
    private var sessions: [String: P2PPeerSession] = [:]
    private var stopped = false
    private var pingTimer: Timer?

    private static let wsSession = URLSession(configuration: .ephemeral)

    init(request: ActiveFileRequest) {
        self.request = request
        super.init()
        connect()
        let timer = Timer.scheduledTimer(withTimeInterval: 25, repeats: true) { [weak self] _ in
            self?.socket?.sendPing { _ in }
        }
        RunLoop.main.add(timer, forMode: .common)
        pingTimer = timer
    }

    func stop() {
        queue.async {
            self.stopped = true
            self.socket?.cancel(with: .goingAway, reason: nil)
            self.socket = nil
            for session in self.sessions.values { session.close() }
            self.sessions.removeAll()
        }
        pingTimer?.invalidate()
        pingTimer = nil
    }

    private func connect() {
        guard let url = URL(string: request.signalURL + "?role=host") else {
            print("⚠️ [P2P] Bad signal URL: \(request.signalURL)")
            return
        }
        NSLog("🔌 [P2P] Connecting host socket: %@", url.absoluteString)
        let task = Self.wsSession.webSocketTask(with: url)
        socket = task
        task.resume()
        receiveLoop(task)
    }

    private func receiveLoop(_ task: URLSessionWebSocketTask) {
        task.receive { [weak self] result in
            guard let self else { return }
            self.queue.async { [self] in
                guard !self.stopped else { return }
                switch result {
                case .success(let message):
                    if case .string(let text) = message { self.handleSignal(text) }
                    self.receiveLoop(task)
                case .failure(let error):
                    // Relay dropped us (network change, hibernation limit) —
                    // reconnect while the request is still active.
                    print("⚠️ [P2P] Signal socket dropped (\(error.localizedDescription)) — reconnecting in 10s")
                    self.sessions.values.forEach { $0.close() }
                    self.sessions.removeAll()
                    DispatchQueue.main.asyncAfter(deadline: .now() + 10) { [weak self] in
                        guard let self, !self.stopped, self.request.expiry > Date() else { return }
                        self.queue.async { self.connect() }
                    }
                }
            }
        }
    }

    private func handleSignal(_ text: String) {
        guard let json = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any],
              let type = json["type"] as? String else { return }
        let from = json["from"] as? String ?? ""
        switch type {
        case "offer":
            guard sessions[from] == nil, let sdp = json["sdp"] as? String else { return }
            let session = P2PPeerSession(
                request: request, senderID: from,
                sendSignal: { [weak self] payload in self?.sendSignal(payload, to: from) },
                onClosed: { [weak self] in self?.queue.async { self?.sessions[from] = nil } })
            sessions[from] = session
            session.acceptOffer(sdp: sdp)
        case "ice":
            guard let candidate = json["candidate"] as? [String: Any] else { return }
            sessions[from]?.addRemoteCandidate(candidate)
        case "peer-gone":
            sessions[from]?.close()
            sessions[from] = nil
        default:
            break
        }
    }

    private func sendSignal(_ payload: [String: Any], to senderID: String) {
        var msg = payload
        msg["to"] = senderID
        guard let data = try? JSONSerialization.data(withJSONObject: msg),
              let text = String(data: data, encoding: .utf8) else { return }
        socket?.send(.string(text)) { _ in }
    }
}

/// Sendable ICE server description (RTCIceServer itself isn't Sendable, so
/// it can't cross the async boundary — build it on the io queue instead).
struct ICEServerConfig: Sendable {
    let urls: [String]
    let username: String?
    let credential: String?
    var rtc: RTCIceServer {
        if let username, let credential {
            return RTCIceServer(urlStrings: urls, username: username, credential: credential)
        }
        return RTCIceServer(urlStrings: urls)
    }
}

/// One WebRTC peer connection + DataChannel receive state for one sender.
final class P2PPeerSession: NSObject, RTCPeerConnectionDelegate, RTCDataChannelDelegate, @unchecked Sendable {
    private static let factory: RTCPeerConnectionFactory = {
        RTCInitializeSSL()
        return RTCPeerConnectionFactory()
    }()

    private let request: ActiveFileRequest
    private let senderID: String
    private let sendSignal: ([String: Any]) -> Void
    private let onClosed: () -> Void
    private let io = DispatchQueue(label: "p2p-peer-io")

    private var peer: RTCPeerConnection?
    private var channel: RTCDataChannel?
    private var remoteDescriptionSet = false
    private var pendingCandidates: [RTCIceCandidate] = []

    private let tempDir: URL
    private var receivedFiles: [(path: String, url: URL)] = []
    private var currentHandle: FileHandle?
    private var currentPath: String?
    private var totalReceived: Int64 = 0
    private var closed = false

    init(request: ActiveFileRequest, senderID: String,
         sendSignal: @escaping ([String: Any]) -> Void,
         onClosed: @escaping () -> Void) {
        self.request = request
        self.senderID = senderID
        self.sendSignal = sendSignal
        self.onClosed = onClosed
        self.tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("p2p-recv-\(UUID().uuidString)", isDirectory: true)
        super.init()
    }

    func acceptOffer(sdp: String) {
        let signalURL = request.signalURL
        Task { [weak self] in
            let servers = await Self.fetchICEServers(signalURL: signalURL)
            self?.io.async { self?.beginAnswer(sdp: sdp, iceServers: servers) }
        }
    }

    /// Fetch STUN+TURN config from the relay's /ice endpoint (TURN present
    /// only if the relay operator configured a key). Falls back to STUN.
    private static func fetchICEServers(signalURL: String) async -> [ICEServerConfig] {
        let fallback = [
            ICEServerConfig(urls: ["stun:stun.cloudflare.com:3478"], username: nil, credential: nil),
            ICEServerConfig(urls: ["stun:stun.l.google.com:19302"], username: nil, credential: nil),
        ]
        guard let base = signalURL.range(of: "/r/").map({ String(signalURL[..<$0.lowerBound]) }),
              let iceURL = URL(string: base.replacingOccurrences(of: "wss:", with: "https:") + "/ice") else {
            return fallback
        }
        do {
            let (data, _) = try await URLSession.shared.data(from: iceURL)
            guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let list = json["iceServers"] as? [[String: Any]], !list.isEmpty else { return fallback }
            let servers = list.compactMap { entry -> ICEServerConfig? in
                let urls: [String]
                if let arr = entry["urls"] as? [String] { urls = arr }
                else if let one = entry["urls"] as? String { urls = [one] }
                else { return nil }
                return ICEServerConfig(urls: urls,
                                       username: entry["username"] as? String,
                                       credential: entry["credential"] as? String)
            }
            return servers.isEmpty ? fallback : servers
        } catch {
            return fallback
        }
    }

    private func beginAnswer(sdp: String, iceServers: [ICEServerConfig]) {
        guard !closed else { return }
        let config = RTCConfiguration()
        config.sdpSemantics = .unifiedPlan
        config.continualGatheringPolicy = .gatherContinually
        config.iceServers = iceServers.map { $0.rtc }
        let constraints = RTCMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil)
        let pc: RTCPeerConnection? = Self.factory.peerConnection(with: config, constraints: constraints, delegate: self)
        guard let pc else { return }
        peer = pc

        let offer = RTCSessionDescription(type: .offer, sdp: sdp)
        pc.setRemoteDescription(offer) { [weak self] error in
            guard let self, error == nil else { self?.close(); return }
            self.io.async {
                self.remoteDescriptionSet = true
                for c in self.pendingCandidates { pc.add(c) { _ in } }
                self.pendingCandidates.removeAll()
            }
            pc.answer(for: constraints) { [weak self] answer, error in
                guard let self, let answer, error == nil else { self?.close(); return }
                pc.setLocalDescription(answer) { [weak self] error in
                    guard let self, error == nil else { self?.close(); return }
                    self.sendSignal(["type": "answer", "sdp": answer.sdp])
                }
            }
        }
    }

    func addRemoteCandidate(_ json: [String: Any]) {
        guard let sdp = json["candidate"] as? String else { return }
        let candidate = RTCIceCandidate(
            sdp: sdp,
            sdpMLineIndex: Int32((json["sdpMLineIndex"] as? NSNumber)?.intValue ?? 0),
            sdpMid: json["sdpMid"] as? String)
        // Candidates can arrive during the async ICE fetch (before the peer
        // exists) or before setRemoteDescription completes — buffer until the
        // remote description is applied, else WebRTC rejects them.
        io.async {
            guard !self.closed else { return }
            if let peer = self.peer, self.remoteDescriptionSet {
                peer.add(candidate) { _ in }
            } else {
                self.pendingCandidates.append(candidate)
            }
        }
    }

    func close() {
        io.async {
            guard !self.closed else { return }
            self.closed = true
            try? self.currentHandle?.close()
            self.currentHandle = nil
            try? FileManager.default.removeItem(at: self.tempDir)
        }
        channel?.close()
        peer?.close()
        channel = nil
        peer = nil
        onClosed()
    }

    // MARK: - Receive protocol

    private func handleControl(_ data: Data) {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let t = json["t"] as? String else { return }
        switch t {
        case "hello":
            if request.expiry < Date() {
                reply(["t": "reject", "reason": "This request link has expired."])
                return
            }
            let totalBytes = (json["totalBytes"] as? NSNumber)?.int64Value ?? 0
            if totalBytes > 5 * 1_073_741_824 {
                reply(["t": "reject", "reason": "Batch is larger than the 5 GB limit."])
                return
            }
            try? FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
            reply(["t": "go"])
        case "f":
            guard let rawPath = json["path"] as? String,
                  let safe = Self.sanitizeRelativePath(rawPath) else { return }
            let target = safe.reduce(tempDir) { $0.appendingPathComponent($1) }
            try? FileManager.default.createDirectory(
                at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            FileManager.default.createFile(atPath: target.path, contents: nil)
            currentHandle = try? FileHandle(forWritingTo: target)
            currentPath = safe.joined(separator: "/")
            if currentHandle == nil { close() }
        case "fe":
            try? currentHandle?.close()
            if let path = currentPath {
                receivedFiles.append((path: path, url: path.split(separator: "/").map(String.init)
                    .reduce(tempDir) { $0.appendingPathComponent($1) }))
            }
            currentHandle = nil
            currentPath = nil
        case "done":
            finishBatch()
        default:
            break
        }
    }

    private func handleBinary(_ data: Data) {
        totalReceived += Int64(data.count)
        if totalReceived > 5 * 1_073_741_824 { close(); return }
        currentHandle?.write(data)
    }

    private func finishBatch() {
        let files = receivedFiles
        guard !files.isEmpty else { close(); return }

        // Move the received files into an INDEPENDENT staging dir before
        // acknowledging — the browser disconnects right after "received",
        // which fires close() and wipes this session's tempDir. The upload
        // task owns the staging dir instead, so the two can't race.
        let staging = FileManager.default.temporaryDirectory
            .appendingPathComponent("p2p-stage-\(UUID().uuidString)", isDirectory: true)
        var staged: [(path: String, url: URL)] = []
        for file in files {
            let dest = file.path.split(separator: "/").map(String.init)
                .reduce(staging) { $0.appendingPathComponent($1) }
            try? FileManager.default.createDirectory(
                at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
            do {
                try FileManager.default.moveItem(at: file.url, to: dest)
                staged.append((path: file.path, url: dest))
            } catch {
                NSLog("⚠️ [P2P] Failed to stage %@: %@", file.path, error.localizedDescription)
            }
        }

        // Bytes are on the requester's machine — that's "received". The
        // remote upload continues in the background afterwards.
        reply(["t": "received", "count": staged.count])

        let request = self.request
        Task {
            for file in staged {
                let remoteDir = request.folderPath.isEmpty
                    ? (file.path as NSString).deletingLastPathComponent
                    : "\(request.folderPath)/\((file.path as NSString).deletingLastPathComponent)"
                let cleanDir = remoteDir.hasSuffix("/") ? String(remoteDir.dropLast()) : remoteDir
                do {
                    try await FileRequestMonitor.copyFileIgnoringChecksum(
                        srcFs: file.url.deletingLastPathComponent().path,
                        srcRemote: file.url.lastPathComponent,
                        dstFs: "\(request.remote):\(cleanDir)",
                        dstRemote: (file.path as NSString).lastPathComponent)
                } catch {
                    NSLog("⚠️ [P2P] Upload failed for %@: %@", file.path, error.localizedDescription)
                }
            }
            try? FileManager.default.removeItem(at: staging)
            NSLog("📦 [P2P] Delivered %d file(s) into %@:%@", staged.count, request.remote, request.folderPath)
            await FileRequestMonitor.shared.p2pBatchReceived(requestID: request.id, fileCount: staged.count)
        }
        // Session state resets so the same sender can drop another batch.
        receivedFiles = []
        totalReceived = 0
    }

    private func reply(_ payload: [String: Any]) {
        guard let data = try? JSONSerialization.data(withJSONObject: payload),
              let channel else { return }
        channel.sendData(RTCDataBuffer(data: data, isBinary: false))
    }

    /// Component-level guard (mirrors CBZArchive.extractAll): no absolute
    /// paths, no "..", no empty names, no hidden AppleDouble noise.
    static func sanitizeRelativePath(_ raw: String) -> [String]? {
        let comps = raw.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        guard !comps.isEmpty, !raw.hasPrefix("/"), !comps.contains("..") else { return nil }
        let name = comps.last!.lowercased()
        if name.hasPrefix("._") || name == ".ds_store" { return nil }
        return comps
    }

    // MARK: - RTCPeerConnectionDelegate

    func peerConnection(_ peerConnection: RTCPeerConnection, didGenerate candidate: RTCIceCandidate) {
        var json: [String: Any] = ["candidate": candidate.sdp, "sdpMLineIndex": candidate.sdpMLineIndex]
        if let mid = candidate.sdpMid { json["sdpMid"] = mid }
        sendSignal(["type": "ice", "candidate": json])
    }

    func peerConnection(_ peerConnection: RTCPeerConnection, didOpen dataChannel: RTCDataChannel) {
        channel = dataChannel
        dataChannel.delegate = self
    }

    func peerConnection(_ peerConnection: RTCPeerConnection, didChange newState: RTCIceConnectionState) {
        if newState == .failed || newState == .closed {
            io.async { [weak self] in
                guard let self, !self.closed else { return }
                DispatchQueue.main.async { self.close() }
            }
        }
    }

    func peerConnection(_ peerConnection: RTCPeerConnection, didChange stateChanged: RTCSignalingState) {}
    func peerConnection(_ peerConnection: RTCPeerConnection, didAdd stream: RTCMediaStream) {}
    func peerConnection(_ peerConnection: RTCPeerConnection, didRemove stream: RTCMediaStream) {}
    func peerConnectionShouldNegotiate(_ peerConnection: RTCPeerConnection) {}
    func peerConnection(_ peerConnection: RTCPeerConnection, didChange newState: RTCIceGatheringState) {}
    func peerConnection(_ peerConnection: RTCPeerConnection, didRemove candidates: [RTCIceCandidate]) {}

    // MARK: - RTCDataChannelDelegate

    func dataChannelDidChangeState(_ dataChannel: RTCDataChannel) {}

    func dataChannel(_ dataChannel: RTCDataChannel, didReceiveMessageWith buffer: RTCDataBuffer) {
        let data = buffer.data
        let isBinary = buffer.isBinary
        io.async { [weak self] in
            guard let self, !self.closed else { return }
            if isBinary { self.handleBinary(data) } else { self.handleControl(data) }
        }
    }
}

#endif
