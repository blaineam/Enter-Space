//
//  ComicSessionRegistry.swift
//  Enter Space
//
//  In-memory registry of active comic-gallery sessions. Each session owns
//  a freshly generated AES-256 key and a list of (encryptedURL, displayName)
//  pairs for its extracted pages. The registry never persists anything —
//  the key lives only as long as the gallery window is open, then the
//  session is unregistered in `MediaGalleryWindowView.onDisappear` and
//  the encrypted bytes on disk are wiped via `cleanupPath`.
//
//  Why a registry rather than embedding the key on `MediaGalleryTarget`?
//  Because `MediaGalleryTarget` is Codable + Hashable so SwiftUI can use
//  it as a `WindowGroup` value, and any serialized form of the key (window
//  restoration state, for example) would land on disk and undermine the
//  whole "no plaintext key at rest" guarantee. The registry holds the
//  key in memory only; the target just carries a UUID lookup handle.
//

import Foundation
import CryptoKit

final class ComicSessionRegistry: @unchecked Sendable {

    static let shared = ComicSessionRegistry()

    /// Display name + encrypted-page location for a single comic page.
    /// The encrypted file is an `AES.GCM.SealedBox.combined` blob —
    /// nonce(12) || ciphertext || tag(16).
    struct Page: Sendable {
        let encryptedURL: URL
        let displayFilename: String
    }

    struct Session: Sendable {
        let key: SymmetricKey
        let pages: [Page]
    }

    private let lock = NSLock()
    private var sessions: [UUID: Session] = [:]

    private init() {}

    /// Register a new session and return its lookup handle. The caller
    /// passes the handle through `MediaGalleryTarget.comicSessionID`; the
    /// gallery loader reads it back to build EncryptedComicPageMediaItems.
    func register(key: SymmetricKey, pages: [Page]) -> UUID {
        let id = UUID()
        let session = Session(key: key, pages: pages)
        lock.withLock { sessions[id] = session }
        return id
    }

    func session(for id: UUID) -> Session? {
        lock.withLock { sessions[id] }
    }

    /// Drop the session — called when the gallery window closes. Swift's
    /// SymmetricKey wraps the key bytes in a managed buffer that's zeroed
    /// when the last reference goes away, so removing it from the
    /// dictionary releases the key material from memory shortly after.
    func unregister(_ id: UUID) {
        _ = lock.withLock { sessions.removeValue(forKey: id) }
    }
}
