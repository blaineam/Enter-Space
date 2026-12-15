//
//  RemoteBrowserView.swift
//  EnterSpaceTV
//
//  Grid of configured remotes for browsing.
//

import SwiftUI

struct RemoteBrowserView: View {
    @EnvironmentObject var rcloneManager: RcloneManager
    @EnvironmentObject var favoritesManager: FavoritesManager

    private let columns = [
        GridItem(.adaptive(minimum: 350, maximum: 450), spacing: 60)
    ]

    var body: some View {
        NavigationStack {
            ScrollView {
                if visibleRemotes.isEmpty {
                    VStack(spacing: 16) {
                        Image(systemName: "externaldrive.badge.icloud")
                            .font(.system(size: 60))
                            .foregroundStyle(.secondary)
                        Text("No Remotes Available")
                            .font(.title2)
                        Text("Configure remotes on your iPhone or Mac.")
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.top, 100)
                } else {
                    LazyVGrid(columns: columns, spacing: 60) {
                        ForEach(visibleRemotes, id: \.name) { remote in
                            NavigationLink(value: TVNavigationDestination.remoteFiles(remote: remote.name ?? "", path: "/")) {
                                TVThumbnailCard(
                                    title: remote.displayName,
                                    subtitle: remote.type.capitalized,
                                    tint: .accentColor,
                                    providerType: remote.type
                                )
                            }
                            .buttonStyle(.tvRoundedCard)
                        }
                    }
                    .padding(60)
                }
            }
            .navigationBarHidden(true)
            .navigationDestination(for: TVNavigationDestination.self) { destination in
                switch destination {
                case .remoteFiles(let remote, let path):
                    TVRemoteFilesView(remote: remote, initialPath: path)
                case .remoteFile(let remote, let path, let filename):
                    TVRemoteFilesView(remote: remote, initialPath: path, autoOpenFile: filename)
                }
            }
        }
    }

    private var visibleRemotes: [Remote] {
        rcloneManager.displayRemotes.filter { remote in
            guard let name = remote.name else { return false }
            return !favoritesManager.isRemoteHiddenFromTV(name)
        }
    }
}
