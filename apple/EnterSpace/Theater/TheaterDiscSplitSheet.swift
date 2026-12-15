//
//  TheaterDiscSplitSheet.swift
//  EnterSpace
//
//  "Split Into Episode Files…": shows what the split would create (each
//  episode's file name, where it starts and how long it is), says what it
//  needs, and runs it only when the user presses the button. The original disc
//  file is kept in the hidden originals folder.
//

#if !os(tvOS)

import SwiftUI

@MainActor
final class TheaterDiscSplitModel: ObservableObject {

    enum Phase: Equatable {
        case loading
        case review
        case running(String)
        case done(TheaterDiscSplitter.Result)
        case failed(String)
    }

    @Published private(set) var phase: Phase = .loading
    @Published private(set) var pieces: [DiscSplitPiece] = []

    let files: [TheaterEpisodeFile]
    let sourcePath: String
    private let tv: TMDBTVDetails
    private let seasons: [Int: TMDBSeason]
    private let sourceRoot: String
    private let ops: MusicRemoteFileOps
    private let splitter: TheaterDiscSplitter
    private var baseline: MusicRemoteStat?

    init(files: [TheaterEpisodeFile], tv: TMDBTVDetails, seasons: [Int: TMDBSeason], sourceRoot: String,
         ops: MusicRemoteFileOps, splitter: TheaterDiscSplitter = TheaterDiscSplitter()) {
        self.files = files
        self.sourcePath = files.first?.fullPath ?? ""
        self.tv = tv
        self.seasons = seasons
        self.sourceRoot = sourceRoot
        self.ops = ops
        self.splitter = splitter
    }

    var sizeText: String {
        guard let size = baseline?.size else { return "" }
        return ByteCountFormatter.string(fromByteCount: size, countStyle: .file)
    }

    func load() async {
        do {
            let ext = (sourcePath as NSString).pathExtension.lowercased()
            guard ["mp4", "m4v", "mov"].contains(ext) else {
                phase = .failed("Only MP4, M4V and MOV discs can be split here. .\(ext) files are not supported yet.")
                return
            }
            pieces = try TheaterDiscSplitPlanner.plan(files: files, tv: tv, seasons: seasons, fileExtension: ext)
            guard let stat = try await ops.stat(sourcePath) else {
                phase = .failed("The disc file is no longer on the remote.")
                return
            }
            if let known = files.first?.fileSize, known > 0, known != stat.size {
                phase = .failed("The file changed since Theater scanned it. Refresh the library and try again.")
                return
            }
            baseline = stat
            phase = .review
        } catch {
            phase = .failed((error as? LocalizedError)?.errorDescription ?? error.localizedDescription)
        }
    }

    func start(then done: @escaping @MainActor () -> Void) async {
        guard phase == .review, let baseline else { return }
        phase = .running("Starting")
        do {
            let result = try await splitter.split(
                sourcePath: sourcePath, baseline: baseline, pieces: pieces, sourceRoot: sourceRoot, ops: ops,
                progress: { message in Task { @MainActor [weak self] in self?.setProgress(message) } })
            phase = .done(result)
            done()
        } catch {
            phase = .failed((error as? LocalizedError)?.errorDescription ?? error.localizedDescription)
        }
    }

    private func setProgress(_ message: String) {
        if case .running = phase { phase = .running(message) }
    }
}

struct TheaterDiscSplitSheet: View {
    @StateObject var model: TheaterDiscSplitModel
    var onFinished: @MainActor () -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            content
                .navigationTitle(Text("Split Into Episodes"))
                #if os(iOS)
                .navigationBarTitleDisplayMode(.inline)
                #endif
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button(isDone ? "Done" : "Cancel") { dismiss() }.disabled(isRunning)
                    }
                }
        }
        .task { await model.load() }
        #if os(macOS)
        .frame(minWidth: 520, minHeight: 480)
        #endif
    }

    private var isRunning: Bool { if case .running = model.phase { return true } else { return false } }
    private var isDone: Bool { if case .done = model.phase { return true } else { return false } }

    @ViewBuilder
    private var content: some View {
        switch model.phase {
        case .loading:
            ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
        case .review:
            Form {
                Section {
                    ForEach(model.pieces, id: \.segment.fileName) { piece in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(verbatim: piece.segment.fileName).font(.callout)
                            Text(verbatim: "\(Self.time(piece.segment.start)) – \(Self.time(piece.segment.end))  ·  \(Self.time(piece.segment.end - piece.segment.start))")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                } header: {
                    Text("Episodes")
                } footer: {
                    Text("Each episode is cut without re-encoding, keeps every audio and subtitle track, and is tagged from TMDB. Cut points come from the disc's chapters or the episode lengths, and may be a few seconds off.")
                }
                Section {
                    Text("Needs about \(model.sizeText) twice over in free space on this device while it works, and downloads and uploads the whole file.")
                    Text("The disc file is kept in a hidden folder next to it until you delete it.")
                }
                Section {
                    Button("Split \(model.pieces.count) Episodes") {
                        Task { await model.start(then: onFinished) }
                    }
                }
            }
        case .running(let message):
            VStack(spacing: 16) {
                ProgressView()
                Text(verbatim: message).foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        case .done(let result):
            Form {
                Section { Text("\(result.created.count) episode files were created.") }
                if result.originalKeptAt == model.sourcePath {
                    Section { Text("The disc file could not be moved aside, so it is still next to the episodes. Move or delete it yourself so episodes are not listed twice.") }
                }
                if !result.looseCuts.isEmpty {
                    Section("Check these cuts") {
                        ForEach(result.looseCuts, id: \.self) { Text(verbatim: $0).font(.caption) }
                    }
                }
            }
        case .failed(let message):
            ContentUnavailableView {
                Label("Nothing Was Changed", systemImage: "exclamationmark.triangle")
            } description: {
                Text(verbatim: message)
            }
        }
    }

    private static func time(_ seconds: TimeInterval) -> String {
        let total = Int(seconds.rounded())
        let h = total / 3600, m = (total % 3600) / 60, s = total % 60
        return h > 0 ? String(format: "%d:%02d:%02d", h, m, s) : String(format: "%d:%02d", m, s)
    }
}

#endif
