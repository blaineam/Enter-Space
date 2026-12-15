//
//  EditorAssistSettingsSection.swift
//  EnterSpace
//
//  Settings › Advanced › Code Editor Assist: which model answers Inline Assist (⌘I)
//  in the code editor, and whether remote files may be sent to it.
//

import SwiftUI

struct EditorAssistSettingsSectionContent: View {
    @ObservedObject private var settings = EditorAssistSettings.shared
    @State private var tokenDraft = ""
    @State private var isTesting = false
    @State private var testResult: String?
    @State private var models: [AriModelInfo] = []

    var body: some View {
        if EditorAssistRegion.isRestricted {
            Text("Inline Assist is not available in your region.")
                .font(.caption)
                .foregroundColor(.secondary)
        } else {
            assistContent
        }
    }

    private var assistContent: some View {
        VStack(alignment: .leading, spacing: 10) {
            Picker("Model", selection: $settings.provider) {
                ForEach(EditorAssistProvider.allCases) { provider in
                    Text(provider.title).tag(provider)
                }
            }
            .pickerStyle(.menu)

            if settings.provider != .off {
                Text(providerExplanation)
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            #if os(macOS)
            if settings.provider == .ari || settings.provider == .automatic {
                Divider()
                Text("Ari's local API").font(.subheadline.weight(.medium))
                Text("Turn it on in Ari › Settings › Local Inference API, then paste its token here. Ari keeps the provider keys; Enter Space only talks to Ari on this Mac.")
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                HStack {
                    SecureField(settings.hasAriToken ? "Token saved — paste to replace" : "Paste token", text: $tokenDraft)
                        .textFieldStyle(.roundedBorder)
                    Button(settings.hasAriToken && tokenDraft.isEmpty ? "Remove" : "Save") {
                        if tokenDraft.isEmpty {
                            settings.setAriToken(nil)
                        } else {
                            settings.setAriToken(tokenDraft)
                            tokenDraft = ""
                        }
                        testResult = nil
                        models = []
                    }
                    .disabled(!settings.hasAriToken && tokenDraft.isEmpty)
                }
                HStack {
                    TextField("Endpoint", text: $settings.ariEndpoint)
                        .textFieldStyle(.roundedBorder)
                    Button(isTesting ? "Testing…" : "Test") { testAri() }
                        .disabled(isTesting || !settings.hasAriToken)
                }
                if let testResult {
                    Text(testResult).font(.caption).foregroundColor(.secondary)
                }
                if !models.isEmpty {
                    Picker("Ari model", selection: $settings.ariModel) {
                        Text("Ari's default").tag("")
                        ForEach(models) { model in
                            Text(model.isPrivate ? "\(model.displayName) (private)" : model.displayName).tag(model.id)
                        }
                    }
                    .pickerStyle(.menu)
                } else if !settings.ariModel.isEmpty {
                    Text("Model: \(settings.ariModel)").font(.caption).foregroundColor(.secondary)
                }
            }
            #endif

            if settings.provider != .off {
                Divider()
                Toggle("Allow on remote files", isOn: $settings.allowRemoteFiles)
                Text("Remote files are opened from your remotes; with a cloud model their text leaves this device. Off by default.")
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var providerExplanation: String {
        switch settings.provider {
        case .automatic:
            #if os(macOS)
            return String(localized: "Uses Ari's local API when its token is set, otherwise Apple Intelligence on this device.")
            #else
            return String(localized: "Uses Apple Intelligence on this device.")
            #endif
        case .ari: return String(localized: "Sends the selection to whichever model Ari is set to.")
        case .apple: return EditorAssistService.isAppleModelAvailable
            ? String(localized: "On-device model; nothing leaves this device. Best for short selections.")
            : String(localized: "Apple Intelligence is not available on this device.")
        case .off: return ""
        }
    }

    private func testAri() {
        guard let token = settings.ariToken else { return }
        isTesting = true
        testResult = nil
        let endpoint = settings.ariEndpoint
        Task {
            let healthy = await EditorAssistService.shared.ariHealth(endpoint: endpoint, token: token)
            var fetched: [AriModelInfo] = []
            var message: String
            if healthy {
                do {
                    fetched = try await EditorAssistService.shared.ariModels(endpoint: endpoint, token: token)
                    message = String(localized: "Connected. \(fetched.count) models available.")
                } catch {
                    message = String(localized: "Connected, but the model list failed: \(error.localizedDescription)")
                }
            } else {
                message = String(localized: "No answer. Is Ari running with the Local Inference API on, and is the token current?")
            }
            await MainActor.run {
                models = fetched
                testResult = message
                isTesting = false
            }
        }
    }
}
