//
//  EnterSpaceFSKit.swift
//  EnterSpaceFSKit
//
//  Created by Blaine Miller on 6/26/26.
//

import ExtensionFoundation
import Foundation
import FSKit

@main
struct EnterSpaceFSKit : UnaryFileSystemExtension {
    /// MUST be a stored instance. As a computed property this handed FSKit a
    /// BRAND NEW filesystem object on every read, so any state set on one
    /// instance (notably `containerStatus`) was invisible to the next.
    let fileSystem : FSUnaryFileSystem & FSUnaryFileSystemOperations

    init() {
        // The volume talks to the app's vfsbridge over loopback sockets; a
        // write to a bridge that has gone away must fail with EPIPE, not kill
        // the extension with an unhandled SIGPIPE (no crash report).
        signal(SIGPIPE, SIG_IGN)
        #if ES_FSKIT_TEST
        FSKitCoverageFlush.start(appGroup: BridgeClient.appGroup)   // no-op unless built instrumented
        #endif
        fileSystem = EnterSpaceFSKitFileSystem()
    }
}
