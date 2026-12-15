//
//  CarPlaySettingsSection.swift
//  EnterSpace
//
//  Settings › Advanced › CarPlay: opt in to streaming from CarPlay while the
//  iPhone is locked, for a time the user chooses.
//

#if os(iOS)
import SwiftUI

struct CarPlaySettingsSectionContent: View {
    @ObservedObject private var access = CarPlayStreamingAccess.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Toggle("Allow streaming from CarPlay", isOn: $access.isEnabled)

            Text("Downloaded titles always play in CarPlay. Streamed titles need your remote's keys, which iOS only hands out while the iPhone is unlocked. With this on, Enter Space keeps the keys it already loaded in memory for the time below, so streaming keeps working with your iPhone locked.")
                .font(.caption)
                .foregroundColor(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            if access.isEnabled {
                Picker("Window length", selection: $access.windowLength) {
                    ForEach(CarPlayStreamingAccess.WindowLength.allCases) { length in
                        Text(length.title).tag(length)
                    }
                }
                .pickerStyle(.menu)

                if let until = access.openUntil, until > Date() {
                    Label {
                        Text("Open until \(until.formatted(date: .omitted, time: .shortened))")
                    } icon: {
                        Image(systemName: "lock.open.fill").foregroundColor(.green)
                    }
                    .font(.subheadline)
                } else {
                    Label("Closed — open Enter Space while your iPhone is unlocked to start a window.",
                          systemImage: "lock.fill")
                        .font(.subheadline)
                        .foregroundColor(.secondary)
                }

                Button("Open window now") { _ = access.openWindowIfUnlocked() }

                Text("The risk is yours to choose: while a window is open, anyone using your unlocked car screen can play your streamed titles, and the keys stay in memory on a locked iPhone. Nothing extra is saved to disk, and the window closes by itself when the time is up or if iOS closes the app.")
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}
#endif
