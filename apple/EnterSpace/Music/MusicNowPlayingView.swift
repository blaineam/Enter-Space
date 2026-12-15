//
//  MusicNowPlayingView.swift
//  Enter Space
//
//  The Music library's mini player (floats above the browse views) and the
//  full Now Playing screen. Both read the shared `MediaPlaybackService` for
//  time and transport state, so they stay in step with the lock screen,
//  headphone buttons and CarPlay.
//

import MediaStream
import SwiftUI

struct MusicMiniPlayer: View {
    var onOpen: () -> Void

    @ObservedObject private var player = MusicPlayer.shared
    @ObservedObject private var service = MediaPlaybackService.shared
    @ObservedObject private var library = MusicLibrary.shared

    var body: some View {
        if let track = player.currentTrack {
            HStack(spacing: 12) {
                MusicArtworkView(album: library.index.album(containing: track), cornerRadius: 8)
                    .frame(width: 42, height: 42)
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: track.title)
                        .font(.subheadline.weight(.semibold))
                        .lineLimit(1)
                    if let artist = track.artist {
                        Text(verbatim: artist)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
                Spacer(minLength: 8)
                Button {
                    player.togglePlayPause()
                } label: {
                    Image(systemName: service.isPlaying ? "pause.fill" : "play.fill")
                        .font(.title3)
                        .frame(width: 40, height: 40)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(service.isPlaying ? "Pause" : "Play")
                Button {
                    player.next()
                } label: {
                    Image(systemName: "forward.fill")
                        .font(.body)
                        .frame(width: 40, height: 40)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Next")
            }
            .padding(.leading, 10)
            .padding(.trailing, 6)
            .padding(.vertical, 8)
            .frame(maxWidth: 560)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .strokeBorder(.primary.opacity(0.08), lineWidth: 1)
            }
            .shadow(color: .black.opacity(0.15), radius: 10, y: 4)
            .contentShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
            .onTapGesture(perform: onOpen)
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("music.miniPlayer")
            .accessibilityAddTraits(.isButton)
        }
    }
}

struct MusicNowPlayingView: View {
    @ObservedObject private var player = MusicPlayer.shared
    @ObservedObject private var service = MediaPlaybackService.shared
    @ObservedObject private var library = MusicLibrary.shared
    @Environment(\.dismiss) private var dismiss

    /// The scrubber position while the user is dragging it.
    @State private var scrubbing: Double?

    var body: some View {
        VStack(spacing: 22) {
            HStack {
                Button {
                    dismiss()
                } label: {
                    Image(systemName: "chevron.down")
                        .font(.body.weight(.semibold))
                        .frame(width: 36, height: 36)
                        .background(.regularMaterial, in: Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Close")
                Spacer()
            }
            if let track = player.currentTrack {
                MusicArtworkView(album: library.index.album(containing: track), cornerRadius: 18)
                    .frame(maxWidth: 340)
                    .shadow(color: .black.opacity(0.3), radius: 18, y: 8)
                VStack(spacing: 4) {
                    Text(verbatim: track.title)
                        .font(.title3.weight(.bold))
                        .multilineTextAlignment(.center)
                        .lineLimit(2)
                    Text(verbatim: [track.artist, track.album].compactMap { $0 }.joined(separator: " — "))
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .lineLimit(2)
                }
                scrubber(track)
                transport
            } else {
                ContentUnavailableView("Nothing Playing", systemImage: "music.note")
            }
            Spacer(minLength: 0)
        }
        .padding(20)
        .frame(maxWidth: 480)
        .frame(maxWidth: .infinity)
        #if os(macOS)
        .frame(minWidth: 380, minHeight: 600)
        #endif
        .presentationDragIndicator(.visible)
        .tint(.pink)
    }

    private func scrubber(_ track: MusicTrack) -> some View {
        let total = service.duration > 0 ? service.duration : (track.duration ?? 0)
        let position = scrubbing ?? min(service.currentTime, max(total, 0))
        return VStack(spacing: 4) {
            Slider(
                value: Binding(get: { position }, set: { scrubbing = $0 }),
                in: 0...max(total, 1)
            ) { editing in
                if !editing, let target = scrubbing {
                    player.seek(to: target)
                    scrubbing = nil
                }
            }
            .disabled(total <= 0)
            HStack {
                Text(verbatim: MusicText.time(position))
                Spacer()
                Text(verbatim: MusicText.time(total > 0 ? total : nil))
            }
            .font(.caption.monospacedDigit())
            .foregroundStyle(.secondary)
        }
    }

    private var transport: some View {
        HStack(spacing: 0) {
            control("shuffle", label: "Shuffle", active: player.isShuffled, size: .body) {
                player.toggleShuffle()
            }
            Spacer()
            control("backward.fill", label: "Previous", size: .title2) { player.previous() }
            Spacer()
            // Two explicit colors: with a single style the glyph inside the
            // circle takes whatever is behind it and can vanish.
            Button {
                player.togglePlayPause()
            } label: {
                Image(systemName: service.isPlaying ? "pause.circle.fill" : "play.circle.fill")
                    .font(.system(size: 58))
                    .symbolRenderingMode(.palette)
                    .foregroundStyle(.white, Color.pink)
                    .frame(minWidth: 64, minHeight: 64)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(service.isPlaying ? "Pause" : "Play")
            Spacer()
            control("forward.fill", label: "Next", size: .title2) { player.next() }
            Spacer()
            control(service.loopMode == .one ? "repeat.1" : "repeat", label: "Repeat",
                    active: service.loopMode != .off, size: .body) {
                player.cycleRepeat()
            }
        }
        .padding(.horizontal, 4)
    }

    private func control(_ systemImage: String, label: LocalizedStringKey, active: Bool = false,
                         size: Font, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(size)
                .foregroundStyle(active ? AnyShapeStyle(.tint) : AnyShapeStyle(.primary))
                .frame(minWidth: 44, minHeight: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
    }
}
