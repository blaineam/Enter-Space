//
//  TVMusicNowPlayingView.swift
//  EnterSpaceTV
//
//  Now Playing: the cover, what is playing, how far in, the transport
//  controls and the queue. The Siri Remote's Play/Pause button works anywhere
//  on the screen; the buttons cover everything else.
//

import MediaStream
import SwiftUI

struct TVMusicNowPlayingView: View {
    @ObservedObject private var player = MusicPlayer.shared
    @ObservedObject private var service = MediaPlaybackService.shared
    @ObservedObject private var library = MusicLibrary.shared
    @ObservedObject private var ducker = TVMusicDucker.shared
    @Environment(\.dismiss) private var dismiss
    @FocusState private var focus: Control?

    private enum Control: Hashable { case shuffle, previous, back, playPause, forward, next, repeatMode }

    var body: some View {
        HStack(alignment: .top, spacing: 80) {
            VStack(alignment: .leading, spacing: 30) {
                TVMusicArtworkView(album: player.currentTrack.flatMap { library.index.album(containing: $0) },
                                   size: 560)
                    .clipShape(RoundedRectangle(cornerRadius: 22))
                    .shadow(radius: 30)
                titles
                progress
                transport
            }
            .frame(width: 760, alignment: .leading)

            queue
        }
        .padding(.horizontal, TVMusicHomeView.margin)
        .padding(.vertical, 60)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(.ultraThinMaterial)
        // The remote should land on Play/Pause, not on the first control or
        // the queue. Set one turn after the screen appears: a default-focus
        // preference alone is not honored here.
        .task {
            await Task.yield()
            focus = .playPause
        }
        .onPlayPauseCommand { player.togglePlayPause() }
    }

    // MARK: Titles

    @ViewBuilder
    private var titles: some View {
        if let track = player.currentTrack {
            VStack(alignment: .leading, spacing: 8) {
                Text(track.title)
                    .font(.title2.weight(.bold))
                    .lineLimit(2)
                    .accessibilityIdentifier("music.nowPlaying.title")
                let subtitle = TVMusicLogic.songSubtitle(track)
                if !subtitle.isEmpty {
                    Text(subtitle)
                        .font(.headline)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                if ducker.isDucked {
                    Label("Volume lowered while a video plays", systemImage: "speaker.wave.1")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        } else {
            Text("Nothing is playing")
                .font(.title2.weight(.bold))
        }
    }

    // MARK: Progress

    private var progress: some View {
        let duration = service.duration > 0 ? service.duration : (player.currentTrack?.duration ?? 0)
        return VStack(spacing: 8) {
            ProgressView(value: TVMusicLogic.progress(current: service.currentTime, duration: duration))
            HStack {
                Text(TVMusicLogic.time(service.currentTime))
                Spacer()
                Text(TVMusicLogic.time(duration > 0 ? duration : nil))
            }
            .font(.callout.monospacedDigit())
            .foregroundStyle(.secondary)
        }
        .accessibilityElement(children: .combine)
    }

    // MARK: Transport

    private var transport: some View {
        HStack(spacing: 18) {
            control(.shuffle, "shuffle", label: service.isShuffled ? "Shuffle On" : "Shuffle Off",
                    isOn: service.isShuffled) { player.toggleShuffle() }
            control(.previous, "backward.fill", label: "Previous") { player.previous() }
            control(.back, "gobackward.15", label: "Back 15 Seconds") { skip(-15) }
            control(.playPause, service.isPlaying ? "pause.fill" : "play.fill",
                    label: service.isPlaying ? "Pause" : "Play") { player.togglePlayPause() }
            control(.forward, "goforward.30", label: "Forward 30 Seconds") { skip(30) }
            control(.next, "forward.fill", label: "Next") { player.next() }
            control(.repeatMode, service.loopMode == .one ? "repeat.1" : "repeat",
                    label: repeatLabel, isOn: service.loopMode != .off) { player.cycleRepeat() }
        }
        // Keyed on the queue, which is set the moment a song is chosen: the
        // current song arrives a beat later, and disabled buttons at that
        // moment would hand the first focus to the queue.
        .disabled(player.queue.isEmpty)
        .focusSection()
    }

    private var repeatLabel: LocalizedStringKey {
        switch service.loopMode {
        case .off: return "Repeat Off"
        case .all: return "Repeat All"
        case .one: return "Repeat One"
        }
    }

    private func control(_ id: Control, _ systemImage: String, label: LocalizedStringKey, isOn: Bool = false,
                         action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.title3)
                .frame(width: 44, height: 44)
                .foregroundStyle(isOn ? Color.accentColor : Color.primary)
        }
        .accessibilityLabel(Text(label))
        .focused($focus, equals: id)
    }

    private func skip(_ delta: Double) {
        let duration = service.duration > 0 ? service.duration : (player.currentTrack?.duration ?? 0)
        player.seek(to: TVMusicLogic.seekTarget(current: service.currentTime, delta: delta, duration: duration))
    }

    // MARK: Queue

    private var queue: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack {
                Text("Queue")
                    .font(.title3.weight(.semibold))
                Spacer()
                if let position = TVMusicLogic.queuePosition(of: player.currentTrack, in: player.queue) {
                    Text(position)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
            }
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(spacing: 10) {
                        ForEach(player.queue) { track in
                            Button {
                                player.jump(to: track)
                            } label: {
                                HStack(spacing: 16) {
                                    Image(systemName: "waveform")
                                        .opacity(player.currentTrack?.id == track.id ? 1 : 0)
                                        .frame(width: 40)
                                        .accessibilityHidden(true)
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(track.title).lineLimit(1)
                                        Text(TVMusicLogic.songSubtitle(track))
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                            .lineLimit(1)
                                    }
                                    Spacer()
                                    Text(TVMusicLogic.time(track.duration))
                                        .font(.callout.monospacedDigit())
                                        .foregroundStyle(.secondary)
                                }
                                .padding(.horizontal, 22)
                                .padding(.vertical, 14)
                                .frame(maxWidth: .infinity, alignment: .leading)
                            }
                            .buttonStyle(.card)
                            .id(track.id)
                            .accessibilityLabel(Text(track.title))
                        }
                    }
                    .padding(.horizontal, 30)
                    .padding(.vertical, 20)
                }
                .onChange(of: player.currentTrack?.id, initial: true) { _, id in
                    if let id { proxy.scrollTo(id, anchor: .center) }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .focusSection()
    }
}
