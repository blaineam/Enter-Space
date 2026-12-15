//
//  MusicFixTagsSheet.swift
//  EnterSpace
//
//  "Fix Tags…" for an album: search a release database, pick the release that
//  fits, check which file gets which track, and write the tags. Nothing runs
//  unless the user starts it, and the lookup is optional: tags can always be
//  left as they are.
//

import SwiftUI

struct MusicFixTagsSheet: View {
    @StateObject private var model: MusicFixTagsModel
    @Environment(\.dismiss) private var dismiss

    @State private var provider = MusicLookupConfiguration.provider
    @State private var discogsToken = MusicLookupConfiguration.discogsToken ?? ""
    @State private var albumText: String
    @State private var artistText: String

    init(album: MusicAlbum, source: MusicSource) {
        _albumText = State(initialValue: album.title)
        _artistText = State(initialValue: album.artist)
        _model = StateObject(wrappedValue: MusicFixTagsModel(
            album: album, source: source, service: Self.service(for: MusicLookupConfiguration.provider)))
    }

    var body: some View {
        NavigationStack {
            content
                .navigationTitle(Text("Fix Tags"))
                #if os(iOS)
                .navigationBarTitleDisplayMode(.inline)
                #endif
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button(model.phase == .finished ? "Done" : "Cancel") { dismiss() }
                            .disabled(model.phase == .applying)
                    }
                }
        }
        #if os(macOS)
        .frame(minWidth: 520, minHeight: 520)
        #endif
    }

    @ViewBuilder
    private var content: some View {
        switch model.phase {
        case .idle, .searching: searchForm
        case .choosing: candidateList
        case .reviewing: review
        case .applying: applying
        case .finished: results
        }
    }

    // MARK: Search

    private var searchForm: some View {
        Form {
            Section {
                TextField("Album", text: $albumText)
                TextField("Artist", text: $artistText)
            } footer: {
                Text("Looks up the album online and shows what it would change before anything is written.")
            }
            Section {
                Picker("Service", selection: $provider) {
                    ForEach(MusicLookupProvider.allCases, id: \.self) { Text(verbatim: $0.displayName).tag($0) }
                }
                if provider.needsKey {
                    SecureField("Your \(provider.displayName) token", text: $discogsToken)
                        .autocorrectionDisabled()
                        #if os(iOS)
                        .textInputAutocapitalization(.never)
                        #endif
                }
            } footer: {
                if provider == .discogs {
                    Text("Create a personal access token in your Discogs account settings under Developers. It stays on your devices.")
                } else {
                    Text("MusicBrainz needs no key. It allows one request a second.")
                }
            }
            if let message = model.errorMessage {
                Section { Text(verbatim: message).foregroundStyle(.red) }
            }
            Section {
                Button {
                    Task { await search() }
                } label: {
                    HStack {
                        Text("Search")
                        if model.phase == .searching { Spacer(); ProgressView() }
                    }
                }
                .disabled(model.phase == .searching || albumText.trimmingCharacters(in: .whitespaces).isEmpty
                          || (provider.needsKey && discogsToken.trimmingCharacters(in: .whitespaces).isEmpty))
            }
        }
    }

    private func search() async {
        MusicLookupConfiguration.provider = provider
        if provider == .discogs { MusicLookupConfiguration.discogsToken = discogsToken }
        model.useService(Self.service(for: provider))
        await model.search(album: albumText, artist: artistText.isEmpty ? nil : artistText)
    }

    static func service(for provider: MusicLookupProvider) -> MusicLookupService {
        switch provider {
        case .musicBrainz: return MusicBrainzService()
        case .discogs: return DiscogsService()
        }
    }

    // MARK: Candidates

    private var candidateList: some View {
        List {
            if let message = model.errorMessage { Text(verbatim: message).foregroundStyle(.secondary) }
            ForEach(model.candidates) { candidate in
                Button { model.choose(candidate) } label: {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(verbatim: candidate.match.title).font(.headline)
                        Text(verbatim: [candidate.match.albumArtist,
                                        candidate.match.year.map(String.init),
                                        candidate.match.label].compactMap { $0 }.joined(separator: " · "))
                            .font(.subheadline).foregroundStyle(.secondary)
                        Text(verbatim: "\(candidate.match.tracks.count) / \(Int((candidate.fit * 100).rounded()))%")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                .buttonStyle(.plain)
            }
            Button("Search Again") { model.backToSearch() }
        }
    }

    // MARK: Review

    private var review: some View {
        Form {
            if let selected = model.selected {
                Section {
                    Text(verbatim: selected.match.title).font(.headline)
                    Text(verbatim: [selected.match.albumArtist, selected.match.year.map(String.init),
                                    selected.match.genre].compactMap { $0 }.joined(separator: " · "))
                        .foregroundStyle(.secondary)
                }
                Section("Songs") {
                    ForEach(selected.pairs, id: \.local.id) { pair in
                        let writable = model.album.tracks.first { $0.id == pair.local.id }
                            .map { MusicTagWriter.canWrite($0.path) } ?? false
                        Toggle(isOn: Binding(
                            get: { !model.excluded.contains(pair.local.id) && pair.remote != nil && writable },
                            set: { _ in model.toggle(pair.local.id) })
                        ) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(verbatim: pair.local.title)
                                if let remote = pair.remote {
                                    Text(verbatim: "→ \(remote.number). \(remote.title)")
                                        .font(.caption).foregroundStyle(.secondary)
                                } else {
                                    Text("No matching track").font(.caption).foregroundStyle(.secondary)
                                }
                            }
                        }
                        .disabled(pair.remote == nil || !writable)
                    }
                }
                if selected.match.artworkURL != nil {
                    Section { Toggle("Replace the cover", isOn: $model.replaceCover) }
                }
                Section {
                    Button("Write Tags to \(model.plannedWrites.count) Songs") {
                        Task { await model.apply() }
                    }
                    .disabled(model.plannedWrites.isEmpty)
                } footer: {
                    Text("Each original is kept in a hidden folder next to your music until you delete it.")
                }
                Section { Button("Back") { model.backToResults() } }
            }
        }
    }

    // MARK: Applying and results

    private var applying: some View {
        VStack(spacing: 16) {
            ProgressView(value: Double(model.progress.done), total: Double(max(1, model.progress.total)))
            Text(verbatim: "\(model.progress.done) / \(model.progress.total)").foregroundStyle(.secondary)
        }
        .padding()
    }

    private var results: some View {
        List(model.outcomes) { outcome in
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: outcome.track.title)
                switch outcome.result {
                case .written: Text("Tags written").font(.caption).foregroundStyle(.secondary)
                case .skipped(let why): Text(verbatim: why).font(.caption).foregroundStyle(.secondary)
                case .failed(let why): Text(verbatim: why).font(.caption).foregroundStyle(.red)
                }
            }
        }
    }
}
