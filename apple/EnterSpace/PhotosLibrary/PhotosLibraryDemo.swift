//
//  PhotosLibraryDemo.swift
//  Enter Space
//
//  Developer-mode / preview entry point for the Phase B Photos Library.
//  NOT wired into shipping navigation — hosts (or a hidden developer
//  gesture) call `PhotosLibraryDemo.makeRootView()` to exercise the whole
//  surface against the deterministic 50k-item mock.
//

import SwiftUI

enum PhotosLibraryDemo {
    /// Shared mock so repeated entries reuse the generated library and
    /// its thumbnail cache.
    static let sharedMock = MockPhotosLibrary()

    /// Instantiate the full Photos Library UI over the 50k-item mock.
    /// Optionally pass `onOpenItem` to test MediaStream delegation.
    @MainActor
    static func makeRootView(
        onOpenItem: ((MediaIndexItem) -> Void)? = nil
    ) -> some View {
        PhotosLibraryRootView(
            library: sharedMock,
            mutator: sharedMock,
            onOpenItem: onOpenItem
        )
    }
}

// MARK: - Previews

#Preview("Photos Library (50k mock)") {
    PhotosLibraryDemo.makeRootView()
}

#Preview("Timeline only") {
    let mock = PhotosLibraryDemo.sharedMock
    return PhotosTimelineView(
        model: PhotosTimelineModel(library: mock),
        userState: PhotosUserStateStore(mutator: mock)
    )
}

#Preview("Albums") {
    let mock = PhotosLibraryDemo.sharedMock
    return NavigationStack {
        PhotosAlbumsView(
            library: mock,
            albumsModel: PhotosAlbumsModel(library: mock),
            userState: PhotosUserStateStore(mutator: mock)
        )
    }
}

#Preview("Places") {
    let mock = PhotosLibraryDemo.sharedMock
    return PhotosMapView(
        library: mock,
        userState: PhotosUserStateStore(mutator: mock)
    )
}
