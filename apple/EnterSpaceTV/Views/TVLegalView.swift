//
//  TVLegalView.swift
//  EnterSpaceTV
//
//  Terms of Use and Open source licenses on Apple TV. Plain focusable text
//  in chunks so the remote can scroll it (the iOS/macOS viewers live in
//  EnterSpaceShared/LegalSupport.swift and are not built for tvOS).
//

import SwiftUI

struct TVLegalTextView: View {
    let title: LocalizedStringKey
    let text: String?
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                Text(title).font(.title2.bold()).focusable()
                if let text {
                    ForEach(Array(LegalText.chunks(text, lines: 20).enumerated()), id: \.offset) { _, chunk in
                        Text(verbatim: chunk)
                            .font(.system(.caption, design: .monospaced))
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .focusable()
                    }
                } else {
                    Text("The text could not be loaded.").focusable()
                }
            }
            .padding(60)
        }
        // A cover has no backdrop of its own on tvOS.
        .background(Color(red: 0.04, green: 0.06, blue: 0.14).ignoresSafeArea())
        .onExitCommand { dismiss() }
    }
}
