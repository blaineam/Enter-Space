//
//  TVAddRemoteView.swift
//  EnterSpaceTV
//
//  Add Remote form for tvOS. Step 2 ships the entry point + provider list
//  + OAuth-not-supported handling. Step 4 fills in the full per-provider
//  fields for the providers that work without a browser-based OAuth flow.
//

import SwiftUI

struct TVAddRemoteView: View {
    @EnvironmentObject var rcloneManager: RcloneManager
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        TVRemoteFormView(mode: .add)
            .environmentObject(rcloneManager)
    }
}
