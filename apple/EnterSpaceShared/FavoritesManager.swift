//
//  FavoritesManager.swift
//  EnterSpaceShared
//
//  Cross-platform favorites system synced via iCloud KV Store.
//  Works on iOS, macOS, and tvOS.
//

import Foundation
import Combine

// MARK: - Data Model

enum FavoriteType: String, Codable {
    case folder
    case mediaFile
}

nonisolated struct FavoriteItem: Codable, Identifiable, Equatable, Hashable {
    let id: UUID
    let remoteName: String   // e.g. "B2"
    let path: String         // e.g. "/Photos/Vacation"
    let name: String         // Display name
    let type: FavoriteType   // .folder or .mediaFile
    let dateAdded: Date
    let fileSize: Int64?     // For media files
    let mimeType: String?    // For media files

    init(
        id: UUID = UUID(),
        remoteName: String,
        path: String,
        name: String,
        type: FavoriteType,
        dateAdded: Date = Date(),
        fileSize: Int64? = nil,
        mimeType: String? = nil
    ) {
        self.id = id
        self.remoteName = remoteName
        self.path = path
        self.name = name
        self.type = type
        self.dateAdded = dateAdded
        self.fileSize = fileSize
        self.mimeType = mimeType
    }
}

// MARK: - Favorites Manager

class FavoritesManager: ObservableObject {
    static let shared = FavoritesManager()

    @Published private(set) var favorites: [FavoriteItem] = []
    /// True after initial iCloud KV Store data has been loaded
    @Published private(set) var isReady = false
    /// Cached set of remote names hidden from TV (loaded before isReady)
    @Published private(set) var cachedTVHiddenRemotes: Set<String> = []

    // Computed so screenshot mode (which never touches favorites) doesn't
    // initialize NSUbiquitousKeyValueStore — its init prompts for an Apple Account
    // sign-in — and so each use gets the gate's current answer.
    private var iCloudStore: NSUbiquitousKeyValueStore { .gatedDefault }
    private let storageKey = "enter-space-favorites"
    private let localBackupKey = "enter-space-favorites"
    private var cancellables = Set<AnyCancellable>()

    private init() {
        // Screenshot automation: never touch iCloud. Start with no favorites but
        // mark ready so the UI doesn't spin forever waiting on a load.
        if EnterSpaceScreenshotMode.isActive {
            favorites = []
            isReady = true
            return
        }
        iCloudStore.synchronize()
        loadFavorites()
        observeExternalChanges()
    }

    // MARK: - Public API

    func addFavorite(_ item: FavoriteItem) {
        guard !favorites.contains(where: { $0.remoteName == item.remoteName && $0.path == item.path }) else {
            return // Already favorited
        }
        favorites.append(item)
        saveFavorites()
    }

    func removeFavorite(_ item: FavoriteItem) {
        favorites.removeAll { $0.id == item.id }
        saveFavorites()
    }

    func removeFavorite(remoteName: String, path: String) {
        favorites.removeAll { $0.remoteName == remoteName && $0.path == path }
        saveFavorites()
    }

    func isFavorited(remoteName: String, path: String) -> Bool {
        return favorites.contains { $0.remoteName == remoteName && $0.path == path }
    }

    func toggleFavorite(remoteName: String, path: String, name: String, type: FavoriteType, fileSize: Int64? = nil, mimeType: String? = nil) {
        if isFavorited(remoteName: remoteName, path: path) {
            removeFavorite(remoteName: remoteName, path: path)
        } else {
            let item = FavoriteItem(
                remoteName: remoteName,
                path: path,
                name: name,
                type: type,
                fileSize: fileSize,
                mimeType: mimeType
            )
            addFavorite(item)
        }
    }

    var favoriteFolders: [FavoriteItem] {
        favorites.filter { $0.type == .folder }
    }

    var favoriteMedia: [FavoriteItem] {
        if EnterSpaceScreenshotMode.isActive { return EnterSpaceScreenshotMode.demoFavorites() }
        return favorites.filter { $0.type == .mediaFile }
    }

    func favorites(for remoteName: String) -> [FavoriteItem] {
        favorites.filter { $0.remoteName == remoteName }
    }

    // MARK: - TV Visibility

    /// Set of remote names hidden from TV (stored in iCloud KV Store)
    private let tvHiddenRemotesKey = "enter-space-tv-hidden-remotes"

    var tvHiddenRemotes: Set<String> {
        get {
            return cachedTVHiddenRemotes
        }
        set {
            let array = Array(newValue)
            iCloudStore.set(array, forKey: tvHiddenRemotesKey)
            iCloudStore.synchronize()
            SharedData.defaultsGroup?.set(array, forKey: tvHiddenRemotesKey)
            SharedData.defaultsGroup?.synchronize()
            cachedTVHiddenRemotes = newValue
        }
    }

    /// Reload the cached hidden remotes set from iCloud / local backup
    private func reloadTVHiddenRemotes() {
        if let array = iCloudStore.array(forKey: tvHiddenRemotesKey) as? [String] {
            cachedTVHiddenRemotes = Set(array)
        } else if let array = SharedData.defaultsGroup?.array(forKey: tvHiddenRemotesKey) as? [String] {
            cachedTVHiddenRemotes = Set(array)
        } else {
            cachedTVHiddenRemotes = []
        }
    }

    func isRemoteHiddenFromTV(_ remoteName: String) -> Bool {
        return tvHiddenRemotes.contains(remoteName)
    }

    func setRemoteHiddenFromTV(_ remoteName: String, hidden: Bool) {
        var current = tvHiddenRemotes
        if hidden {
            current.insert(remoteName)
        } else {
            current.remove(remoteName)
        }
        tvHiddenRemotes = current
    }

    func toggleRemoteHiddenFromTV(_ remoteName: String) {
        setRemoteHiddenFromTV(remoteName, hidden: !isRemoteHiddenFromTV(remoteName))
    }

    // MARK: - Persistence

    private func loadFavorites() {
        // Load hidden remotes cache before setting isReady
        reloadTVHiddenRemotes()

        // Try iCloud first
        if let data = iCloudStore.data(forKey: storageKey) {
            do {
                let items = try JSONDecoder().decode([FavoriteItem].self, from: data)
                favorites = items
                isReady = true
                print("[FavoritesManager] Loaded \(items.count) favorites from iCloud")
                return
            } catch {
                print("[FavoritesManager] Failed to decode favorites from iCloud: \(error)")
            }
        }

        // Fall back to local UserDefaults
        if let data = SharedData.defaultsGroup?.data(forKey: localBackupKey) {
            do {
                let items = try JSONDecoder().decode([FavoriteItem].self, from: data)
                favorites = items
                // Migrate to iCloud. Not while the daemon is silent: the empty
                // read that brought us here proves nothing, and this copy could
                // overwrite newer favorites. Its recovery event reloads us.
                if !ICloudKVSGate.shouldAvoidOnThisThread,
                   let encodedData = try? JSONEncoder().encode(items) {
                    iCloudStore.set(encodedData, forKey: storageKey)
                    iCloudStore.synchronize()
                }
                isReady = true
                print("[FavoritesManager] Loaded \(items.count) favorites from local (migrated to iCloud)")
                return
            } catch {
                print("[FavoritesManager] Failed to decode favorites from local: \(error)")
            }
        }

        favorites = []
        isReady = true
    }

    private func saveFavorites() {
        do {
            let data = try JSONEncoder().encode(favorites)
            // Save to iCloud
            iCloudStore.set(data, forKey: storageKey)
            iCloudStore.synchronize()
            // Also save locally as backup
            SharedData.defaultsGroup?.set(data, forKey: localBackupKey)
            SharedData.defaultsGroup?.synchronize()
            print("[FavoritesManager] Saved \(favorites.count) favorites to iCloud and local")
        } catch {
            print("[FavoritesManager] Failed to encode favorites: \(error)")
        }
    }

    private func observeExternalChanges() {
        // No object filter: a process has one KVS store, and the instance on hand
        // here can be the gate's stand-in.
        NotificationCenter.default.publisher(for: NSUbiquitousKeyValueStore.didChangeExternallyNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] notification in
                guard let self = self else { return }

                // Check if our key changed
                if let changedKeys = notification.userInfo?[NSUbiquitousKeyValueStoreChangedKeysKey] as? [String] {
                    if changedKeys.contains(self.storageKey) {
                        print("[FavoritesManager] External iCloud change detected (favorites)")
                        self.loadFavorites()
                    }
                    if changedKeys.contains(self.tvHiddenRemotesKey) {
                        print("[FavoritesManager] External iCloud change detected (TV hidden remotes)")
                        self.reloadTVHiddenRemotes()
                    }
                }
            }
            .store(in: &cancellables)
    }
}
