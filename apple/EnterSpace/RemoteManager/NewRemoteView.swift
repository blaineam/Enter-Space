//
//  NewRemoteView.swift
//  Enter Space
//
//  Created by Blaine Miller on 5/19/25.
//
import SwiftUI

struct NewRemoteView: View {
    @EnvironmentObject private var rcloneManager: RcloneManager
    @State private var name = ""
    @State private var selectedProviderIndex = 0
    @State private var showingProviderPicker = false
    @Environment(\.dismiss) private var dismiss

    /// rclone's addable providers plus the app's presets (pCloud over SFTP),
    /// each preset beside the service it stands in for.
    private var pickerProviders: [Provider] {
        RemotePreset.pickerProviders(from: rcloneManager.providers)
    }

    var body: some View {
        Group {
            #if os(macOS)
            macOSBody
            #else
            iOSBody
            #endif
        }
        .iCloudChoiceGate(existingRemoteCount: rcloneManager.remotes.count)
    }

    #if os(macOS)
    private var macOSBody: some View {
        NavigationStack {
            if rcloneManager.providers.isEmpty {
                VStack(spacing: 20) {
                    Spacer()
                    ProgressView()
                        .scaleEffect(1.5)
                    Text("Loading providers...")
                        .font(.headline)
                    Text("If this takes too long, please check your connection and try again.")
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal)
                    Spacer()
                    Spacer()
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .navigationTitle("New Remote")
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Cancel") { dismiss() }
                    }
                }
            } else {
                VStack(alignment: .leading, spacing: 16) {
                    // Remote Name
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Remote Name")
                            .font(.headline)
                        HStack {
                            TextField("Name", text: $name)
                                .textFieldStyle(.plain)
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 8)
                        .background(Color.primary.opacity(0.05))
                        .clipShape(Capsule())
                    }

                    // Provider
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Provider")
                            .font(.headline)
                        Button(action: {
                            showingProviderPicker = true
                        }) {
                            HStack {
                                ProviderIcon(providerType: pickerProviders[selectedProviderIndex].name, size: 24)
                                Text(verbatim: NSLocalizedString(pickerProviders[selectedProviderIndex].description, tableName: "Localizable", bundle: .main, value: pickerProviders[selectedProviderIndex].description, comment: ""))
                                    .foregroundColor(.primary)
                                Spacer()
                                Image(systemName: "chevron.up.chevron.down")
                                    .font(.caption)
                                    .foregroundColor(.secondary)
                            }
                            .padding(.horizontal, 12)
                            .padding(.vertical, 8)
                            .background(Color.primary.opacity(0.05))
                            .clipShape(Capsule())
                        }
                        .buttonStyle(.plain)
                    }

                    Spacer()
                }
                .padding(20)
                .navigationTitle("New Remote")
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Cancel") { dismiss() }
                    }
                    ToolbarItem(placement: .confirmationAction) {
                        NavigationLink(
                            destination: RemoteOptionsView(
                                chosenName: name,
                                providerName: pickerProviders[selectedProviderIndex].name,
                                allOptions: pickerProviders[selectedProviderIndex].options ?? [],
                                dismiss: dismiss
                            )
                        ) {
                            Text("Next")
                        }
                        .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                }
                .sheet(isPresented: $showingProviderPicker) {
                    ProviderPickerSheet(
                        providers: pickerProviders,
                        selectedIndex: $selectedProviderIndex,
                        isPresented: $showingProviderPicker
                    )
                }
            }
        }
        .onAppear {
            rcloneManager.loadProviders()
            // Screenshot automation: show the full provider list (the picker sheet).
            if EnterSpaceScreenshotMode.isActive && EnterSpaceScreenshotMode.scene == "providers" {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.7) { showingProviderPicker = true }
            }
        }
    }
    #endif

    #if os(iOS)
    private var iOSBody: some View {
        NavigationStack {
            if rcloneManager.providers.isEmpty {
                VStack(spacing: 20) {
                    Spacer()
                    ProgressView()
                        .scaleEffect(1.5)
                    Text("Loading providers...")
                        .font(.headline)
                    Text("If this takes too long, please check your connection and try again.")
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal)
                    Spacer()
                    Spacer()
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .navigationTitle("New Remote")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Cancel") { dismiss() }
                    }
                }
            } else {
                Form {
                    Section(header: Text("Remote Name")) {
                        TextField("Name", text: $name)
                    }
                    Section(header: Text("Provider")) {
                        Button(action: {
                            showingProviderPicker = true
                        }) {
                            HStack {
                                ProviderIcon(providerType: pickerProviders[selectedProviderIndex].name, size: 24)
                                Text(verbatim: NSLocalizedString(pickerProviders[selectedProviderIndex].description, tableName: "Localizable", bundle: .main, value: pickerProviders[selectedProviderIndex].description, comment: ""))
                                    .foregroundColor(.primary)
                                Spacer()
                                Image(systemName: "chevron.up.chevron.down")
                                    .font(.caption)
                                    .foregroundColor(.secondary)
                            }
                        }
                    }
                }
                .navigationTitle("New Remote")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Cancel") { dismiss() }
                    }
                    ToolbarItem(placement: .confirmationAction) {
                        NavigationLink(
                            destination: RemoteOptionsView(
                                chosenName: name,
                                providerName: pickerProviders[selectedProviderIndex].name,
                                allOptions: pickerProviders[selectedProviderIndex].options ?? [],
                                dismiss: dismiss
                            )
                        ) {
                            Text("Next")
                        }
                        .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                }
                .sheet(isPresented: $showingProviderPicker) {
                    ProviderPickerSheet(
                        providers: pickerProviders,
                        selectedIndex: $selectedProviderIndex,
                        isPresented: $showingProviderPicker
                    )
                }
            }
        }
        .onAppear {
            rcloneManager.loadProviders()
            // Screenshot automation: show the full provider list (the picker sheet).
            if EnterSpaceScreenshotMode.isActive && EnterSpaceScreenshotMode.scene == "providers" {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.7) { showingProviderPicker = true }
            }
        }
    }
    #endif
}

// MARK: - Provider Picker Sheet
struct ProviderPickerSheet: View {
    let providers: [Provider]
    @Binding var selectedIndex: Int
    @Binding var isPresented: Bool
    @State private var searchText = ""

    var filteredProviders: [(Int, Provider)] {
        if searchText.isEmpty {
            return providers.enumerated().map { ($0.offset, $0.element) }
        }
        return providers.enumerated().compactMap { index, provider in
            if provider.description.localizedCaseInsensitiveContains(searchText) ||
               provider.name.localizedCaseInsensitiveContains(searchText) {
                return (index, provider)
            }
            return nil
        }
    }

    var body: some View {
        #if os(macOS)
        macOSBody
        #else
        iOSBody
        #endif
    }

    #if os(macOS)
    private var macOSBody: some View {
        VStack(spacing: 0) {
            // Custom header with title and search on same line
            HStack {
                Text("Select Provider")
                    .font(.headline)

                Spacer()

                HStack {
                    Image(systemName: "magnifyingglass")
                        .foregroundColor(.secondary)
                    TextField("Search providers", text: $searchText)
                        .textFieldStyle(.plain)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(Color.primary.opacity(0.05))
                .clipShape(Capsule())
                .frame(width: 200)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)

            Divider()

            List {
                ForEach(filteredProviders, id: \.0) { index, provider in
                    Button(action: {
                        selectedIndex = index
                        isPresented = false
                    }) {
                        HStack {
                            ProviderIcon(providerType: provider.name, size: 28)
                            VStack(alignment: .leading, spacing: 2) {
                                // rclone ships English Description strings;
                                // look them up in our catalog when present.
                                Text(verbatim: NSLocalizedString(provider.description, tableName: "Localizable", bundle: .main, value: provider.description, comment: ""))
                                    .foregroundColor(.primary)
                                Text(provider.name)
                                    .font(.caption)
                                    .foregroundColor(.secondary)
                            }
                            Spacer()
                            if index == selectedIndex {
                                Image(systemName: "checkmark")
                                    .foregroundColor(.accentColor)
                            }
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
            .listStyle(.plain)

            Divider()

            // Footer with Cancel button
            HStack {
                Spacer()
                Button("Cancel") {
                    isPresented = false
                }
                .buttonStyle(.bordered)
            }
            .padding(12)
        }
        .frame(minWidth: 500, minHeight: 400)
    }
    #endif

    #if os(iOS)
    private var iOSBody: some View {
        NavigationStack {
            List {
                ForEach(filteredProviders, id: \.0) { index, provider in
                    Button(action: {
                        selectedIndex = index
                        isPresented = false
                    }) {
                        HStack {
                            ProviderIcon(providerType: provider.name, size: 28)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(verbatim: NSLocalizedString(provider.description, tableName: "Localizable", bundle: .main, value: provider.description, comment: ""))
                                    .foregroundColor(.primary)
                                Text(provider.name)
                                    .font(.caption)
                                    .foregroundColor(.secondary)
                            }
                            Spacer()
                            if index == selectedIndex {
                                Image(systemName: "checkmark")
                                    .foregroundColor(.accentColor)
                            }
                        }
                    }
                }
            }
            .searchable(text: $searchText, prompt: "Search providers")
            .navigationTitle("Select Provider")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") {
                        isPresented = false
                    }
                }
            }
        }
    }
    #endif
}
