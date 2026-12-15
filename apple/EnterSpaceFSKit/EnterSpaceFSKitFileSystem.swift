//
//  EnterSpaceFSKitFileSystem.swift
//  EnterSpaceFSKit
//
//  The FSUnaryFileSystem delegate. `mount -F -t <FSShortName> <resource> <mp>`
//  causes FSKit to instantiate this (via the @main UnaryFileSystemExtension in
//  EnterSpaceFSKit.swift) and call probe/load. We accept any resource routed to
//  our short name; the live bridge address is read from the App Group by
//  BridgeClient — the resource string itself is not used.
//

import Foundation
import FSKit
import os

private let fsLog = Logger(subsystem: "com.blainemiller.ReSpace.FSKit", category: "filesystem")

/// What this module calls its volume — and therefore where fskitd mounts it,
/// `/Volumes/<name>`. The isolated test variant advertises its own name so a
/// machine can carry the production volume and the variant's at once without
/// either app adopting, sweeping or unmounting the other's. Must stay in
/// lockstep with `FSKitMountManager.volumeName` in the app.
nonisolated enum EnterSpaceFSKitIdentity {
    #if ES_FSKIT_TEST
    static let volumeName = "Enter Space FSKit Test"
    #else
    static let volumeName = "Enter Space"
    #endif
}

@objc
class EnterSpaceFSKitFileSystem: FSUnaryFileSystem & FSUnaryFileSystemOperations {

    func probeResource(resource: FSResource,
                       replyHandler: @escaping (FSProbeResult?, (any Error)?) -> Void) {
        // Recognized and usable. A random container UUID is explicitly correct
        // here: FSResource.h documents that a format lacking a durable UUID
        // "should return a random UUID", and that this is legal precisely
        // because we are a unary file system.
        fsLog.error("probeResource: entered, resource = \(LogRedaction.text(String(describing: type(of: resource))), privacy: .public)")
        replyHandler(.usable(name: EnterSpaceFSKitIdentity.volumeName,
                             containerID: FSContainerIdentifier(uuid: UUID())), nil)
    }

    /// Pull "host:port" out of the resource the mount was invoked with, e.g.
    /// `enterspace://127.0.0.1:50437`.
    ///
    /// The scheme must be one of `FSSupportedSchemes` in Info.plist, and it must
    /// NOT look like a bare `host:port` — this extension declares
    /// `FSSupportsServerURLs = false`, and macOS parses a bare `host:port` as an
    /// NFS-style *server* URL, which fskitd then rejects outright with
    /// "Scheme for resource not supported by extension".
    ///
    /// Preferring the URL over the App Group means a mount carries its own
    /// address and does not depend on any cross-process publication at all.
    private func addressFromResource(_ resource: FSResource) -> (host: String, port: UInt16)? {
        guard let generic = resource as? FSGenericURLResource else { return nil }
        let url = generic.url
        if let host = url.host, let port = url.port, let p = UInt16(exactly: port) {
            return (host, p)
        }
        // Tolerate `enterspace:127.0.0.1:50437` (opaque, no authority).
        if let rest = url.absoluteString.split(separator: ":", maxSplits: 1).last {
            return BridgeClient.parseAddress(String(rest).trimmingCharacters(in: CharacterSet(charactersIn: "/")))
        }
        return nil
    }

    func loadResource(resource: FSResource,
                      options: FSTaskOptions,
                      replyHandler: @escaping (FSVolume?, (any Error)?) -> Void) {
        let addr = addressFromResource(resource)
        fsLog.error("loadResource: entered, resource address = \(LogRedaction.text(addr.map { "\($0.host):\($0.port)" } ?? "none"), privacy: .public)")
        let client = BridgeClient(address: addr)
        do {
            let root = try client.activate()
            // A container starts in FSContainerStateNotReady, and it is the
            // MODULE's job to move it forward -- FSFileSystemBase.h: "Your file
            // system implementation updates this property as it changes state."
            // We never did, so the container sat in notReady forever and fskitd
            // refused to configure the user client, reporting the documented
            // not-ready status for that state: POSIX EAGAIN (35). See
            // FSContainer.h, which names EAGAIN as the "container isn't ready"
            // status. Publishing .ready here is what unblocks the mount.
            containerStatus = .ready
            fsLog.error("loadResource: container -> ready, returning volume")
            replyHandler(EnterSpaceVolume(fileSystem: self, client: client, root: root), nil)
        } catch {
            fsLog.error("loadResource failed: \(LogRedaction.text(error.localizedDescription), privacy: .public)")
            containerStatus = .notReady(status: error as NSError)
            replyHandler(nil, error)
        }
    }

    func unloadResource(resource: FSResource, options: FSTaskOptions) async throws {
        // Unloading returns the container to the initial state.
        fsLog.error("unloadResource: container -> notReady")
        containerStatus = .notReady(status: NSError(domain: NSPOSIXErrorDomain,
                                                    code: Int(EAGAIN)))
    }
}
