//
//  Pano360Viewer.swift
//  Enter Space
//
//  360 projection viewers for the Photos Library full-screen viewer. A
//  `.pano360` item is the whole reason the category exists, so it must render
//  on an interactive sphere (drag to look around) rather than a flat frame:
//
//    • 360 VIDEO  → MediaStream's `VRVideoPlayerView` (equirectangular360
//      projection), streaming over the same RC HTTPS listener + auth headers
//      the flat `PhotosVideoPlayerView` uses.
//    • 360 PHOTO  → a small SceneKit sphere built here: the downloaded image is
//      mapped onto the INSIDE of a sphere (inward-facing, camera at the
//      center), and a drag gesture pans yaw/pitch. There is no MediaStream
//      photo-VR view, so this is the minimal purpose-built equivalent.
//
//  iOS/macOS only — excluded from EnterSpaceTV (membership exception + the
//  `#if !os(tvOS)` guard), like the rest of PhotosLibrary/.
//

#if !os(tvOS)

import SwiftUI
import SceneKit
import MediaStream

// MARK: - Shared RC streaming URL / auth

/// Loopback HTTPS URL + Basic auth for the rclone RC file server. Mirrors
/// PhotosVideoPlayerView.buildHTTPSURL / authHeader (both private, and the
/// canonical RemoteThumbnailLoader helpers are out of scope), so the small bit
/// of logic is replicated rather than reached across the module boundary.
enum Pano360Stream {
    static func url(remote: String, path: String) -> URL? {
        let rclone = Rclone.getInstance()
        let cleanPath = path.hasPrefix("/") ? String(path.dropFirst()) : path
        let encodedPath = cleanPath.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? cleanPath
        let encodedRemote = remote.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? remote

        var components = URLComponents()
        components.scheme = "https"
        components.host = "127.0.0.1"
        components.port = Int(rclone.httpsPort)
        components.percentEncodedPath = "/%5B\(encodedRemote):%5D/\(encodedPath)"
        return components.url
    }

    static func authHeaders() -> [String: String] {
        let pw = Rclone.getInstance().sharedPassword
        guard !pw.isEmpty, let data = "\(defaultUser):\(pw)".data(using: .utf8) else { return [:] }
        return ["Authorization": "Basic \(data.base64EncodedString())"]
    }
}

// MARK: - 360 Video

/// 360 video on an interactive sphere. Thin wrapper over MediaStream's
/// `VRVideoPlayerView` (equirectangular 360 projection) fed the RC stream URL +
/// auth headers.
struct Pano360VideoView: View {
    let item: MediaIndexItem

    @State private var url: URL?
    @State private var resolved = false

    var body: some View {
        ZStack {
            if let url {
                VRVideoPlayerView(
                    url: url,
                    initialProjection: .equirectangular360,
                    authHeaders: url.isFileURL ? [:] : Pano360Stream.authHeaders()
                )
                .ignoresSafeArea()
            } else if resolved {
                Pano360Unavailable()
            } else {
                ProgressView().controlSize(.large).tint(.white)
            }
        }
        .task(id: item.id) {
            // OFFLINE-FIRST: play a downloaded 360 video from its decrypted
            // scratch file; otherwise stream over the RC listener.
            url = await PhotosOfflineMedia.fileURLIfStored(item)
                ?? Pano360Stream.url(remote: item.remote, path: item.path)
            resolved = true
        }
    }
}

// MARK: - 360 Photo

/// 360 photo on an interactive sphere. Downloads the full image over the RC
/// HTTPS listener, maps it onto the inside of a SceneKit sphere, and pans the
/// camera on drag. Camera sits at the sphere's center looking out.
struct Pano360PhotoView: View {
    let item: MediaIndexItem

    @State private var image: PLPlatformImage?
    @State private var failed = false

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            if let image {
                Pano360SphereView(image: image)
                    .ignoresSafeArea()
            } else if failed {
                Pano360Unavailable()
            } else {
                ProgressView()
                    .controlSize(.large)
                    .tint(.white)
            }
        }
        .task(id: item.id) {
            image = nil
            failed = false
            // OFFLINE-FIRST: decode the sphere texture from the encrypted
            // local original when the item is downloaded — no network.
            if let offline = await Self.offlineImage(for: item) {
                image = offline
                return
            }
            guard let loaded = await Self.fetchImage(remote: item.remote, path: item.path) else {
                if !Task.isCancelled { failed = true }
                return
            }
            if Task.isCancelled { return }
            image = loaded
        }
    }

    /// Full-size decode from the offline store (the sphere needs the whole
    /// equirectangular texture, so this reads the decrypted bytes directly).
    private static func offlineImage(for item: MediaIndexItem) async -> PLPlatformImage? {
        guard await PhotosOfflineMedia.manager.store.isStored(item.id),
              let data = try? await PhotosOfflineMedia.manager.store.data(for: item.id) else {
            return nil
        }
        #if canImport(UIKit)
        return UIImage(data: data)
        #else
        return NSImage(data: data)
        #endif
    }

    /// Full-image download over the RC listener (not a prefix — the sphere needs
    /// the whole equirectangular texture).
    private static func fetchImage(remote: String, path: String) async -> PLPlatformImage? {
        guard let url = Pano360Stream.url(remote: remote, path: path) else { return nil }
        var request = URLRequest(url: url)
        request.timeoutInterval = 60
        for (k, v) in Pano360Stream.authHeaders() { request.setValue(v, forHTTPHeaderField: k) }
        do {
            let (data, response) = try await RCStreamRouting.data(for: request, session: CertificateTrustHelper.sharedTrustingSession)
            guard let http = response as? HTTPURLResponse,
                  http.statusCode == 200 || http.statusCode == 206 else { return nil }
            #if canImport(UIKit)
            return UIImage(data: data)
            #else
            return NSImage(data: data)
            #endif
        } catch {
            return nil
        }
    }
}

// MARK: - SceneKit sphere (photo)

/// SceneKit sphere that maps `image` onto its inside surface, with a drag
/// gesture that pans the camera (yaw/pitch). Mirrors MediaStream's VRVideoView
/// sphere geometry (radius 10, front cull, X-flip to unmirror, constant
/// lighting) so a 360 PHOTO looks around exactly like a 360 video does.
private struct Pano360SphereView {
    let image: PLPlatformImage

    final class Coordinator: NSObject {
        let cameraNode = SCNNode()
        private var yaw: Float = 0
        private var pitch: Float = 0
        private var baseYaw: Float = 0
        private var basePitch: Float = 0

        @objc func handlePan(_ gesture: PanGestureType) {
            let translation = gesture.translation(in: gesture.view)
            // Scale drag → radians. Divide by view size so a full-width drag is
            // roughly a half turn, matching hand-drag look-around feel.
            let viewWidth = Float(gesture.view?.bounds.width ?? 1)
            let viewHeight = Float(gesture.view?.bounds.height ?? 1)
            let dx = Float(translation.x) / max(viewWidth, 1)
            let dy = Float(translation.y) / max(viewHeight, 1)

            yaw = baseYaw - dx * .pi
            // Clamp pitch so the user can't roll past straight up/down.
            pitch = max(-Float.pi / 2 + 0.01, min(Float.pi / 2 - 0.01, basePitch + dy * .pi))
            cameraNode.eulerAngles = SCNVector3(pitch, yaw, 0)

            if gesture.state == .ended || gesture.state == .cancelled {
                baseYaw = yaw
                basePitch = pitch
            }
        }
    }

    func makeScene() -> SCNScene {
        let scene = SCNScene()

        let sphere = SCNSphere(radius: 10)
        sphere.segmentCount = 64
        let material = SCNMaterial()
        material.diffuse.contents = image
        material.isDoubleSided = true
        material.cullMode = .front
        material.lightingModel = .constant
        sphere.firstMaterial = material

        let sphereNode = SCNNode(geometry: sphere)
        // Flip X to unmirror the texture when viewed from inside (front cull).
        sphereNode.scale = SCNVector3(-1, 1, 1)
        scene.rootNode.addChildNode(sphereNode)
        return scene
    }

    func configureCamera(_ coordinator: Coordinator) {
        let camera = SCNCamera()
        camera.fieldOfView = 75
        camera.zNear = 0.1
        camera.zFar = 100
        coordinator.cameraNode.camera = camera
        coordinator.cameraNode.position = SCNVector3(0, 0, 0)
    }
}

#if canImport(UIKit)
typealias PanGestureType = UIPanGestureRecognizer

extension Pano360SphereView: UIViewRepresentable {
    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> SCNView {
        let view = SCNView()
        let scene = makeScene()
        configureCamera(context.coordinator)
        scene.rootNode.addChildNode(context.coordinator.cameraNode)
        view.scene = scene
        view.pointOfView = context.coordinator.cameraNode
        view.backgroundColor = .black
        view.allowsCameraControl = false
        view.isUserInteractionEnabled = true
        let pan = UIPanGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.handlePan(_:)))
        view.addGestureRecognizer(pan)
        return view
    }

    func updateUIView(_ uiView: SCNView, context: Context) {}
}
#else
typealias PanGestureType = NSPanGestureRecognizer

extension Pano360SphereView: NSViewRepresentable {
    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> SCNView {
        let view = SCNView()
        let scene = makeScene()
        configureCamera(context.coordinator)
        scene.rootNode.addChildNode(context.coordinator.cameraNode)
        view.scene = scene
        view.pointOfView = context.coordinator.cameraNode
        view.backgroundColor = .black
        view.allowsCameraControl = false
        let pan = NSPanGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.handlePan(_:)))
        view.addGestureRecognizer(pan)
        return view
    }

    func updateNSView(_ nsView: SCNView, context: Context) {}
}
#endif

// MARK: - Fallback

private struct Pano360Unavailable: View {
    var body: some View {
        VStack(spacing: 10) {
            Image(systemName: "globe.badge.chevron.backward")
                .font(.largeTitle)
            Text("Can't open this 360 media")
                .font(.headline)
        }
        .foregroundStyle(.white.opacity(0.85))
    }
}

#endif
