//
//  TVEditRemoteView.swift
//  EnterSpaceTV
//
//  Edit Remote form for tvOS. Loads the current parameters for the
//  remote from rclone's config and lets the user mutate them via the
//  shared TVRemoteFormView.
//

import SwiftUI

struct TVEditRemoteView: View {
    let remote: Remote
    @EnvironmentObject var rcloneManager: RcloneManager
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        TVRemoteFormView(mode: .edit(remote: remote))
            .environmentObject(rcloneManager)
    }
}
