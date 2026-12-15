//
//  WatchPlayerMenu.swift
//  EnterSpaceWatch
//
//  The player's controls as a full-screen overlay menu.
//
//  WHY THIS EXISTS
//  ---------------
//  The transport used to be ten buttons in two rows across the bottom of the
//  screen: seven at 13pt in a single HStack with 6pt spacing, then three more at
//  .caption2. Apple's minimum comfortable target is 44pt. On a 49mm Ultra those
//  glyphs are still under a third of that, and they sit over the media rather
//  than beside it, so a miss is both likely and destructive — the neighbouring
//  control is "previous item", not "nothing".
//
//  So: the three things people do constantly (previous / play-pause / next) stay
//  on screen at a real size, and EVERYTHING else moves in here, where a row can
//  be as tall as it needs to be and carries a text label rather than a 13pt
//  glyph the user has to decode.
//
//  PAUSING IS PART OF THE CONTRACT
//  -------------------------------
//  This covers the whole screen. Media that keeps playing underneath is media
//  the user misses while deciding what to tap, and on a watch the menu is often
//  open for several seconds. So opening pauses, and closing resumes — but only
//  if it was playing when we arrived. Closing a menu must never START playback
//  the user had deliberately paused.
//

import SwiftUI

struct WatchPlayerMenu: View {
    @ObservedObject var model: WatchPlayerModel
    @ObservedObject var store: WatchLibraryStore
    /// True when the CURRENT item is visual (photo or video) — gates the
    /// fill/fit row, which means nothing for audio.
    let isVisualMedia: Bool
    var onRequestDurationPicker: () -> Void
    var onClose: () -> Void

    var body: some View {
        ScrollView {
            VStack(spacing: 6) {
                if isVisualMedia {
                    row(model.videoAspectFill ? "Fit to screen" : "Fill screen",
                        systemImage: model.videoAspectFill
                            ? "arrow.down.right.and.arrow.up.left"
                            : "arrow.up.left.and.arrow.down.right",
                        id: "menu-aspect") {
                        model.videoAspectFill.toggle()
                    }
                }

                row(model.isSlideshowPlaying ? "Stop slideshow" : "Start slideshow",
                    systemImage: model.isSlideshowPlaying ? "stop.fill" : "play.square.fill",
                    tint: model.isSlideshowPlaying ? .accentColor : nil,
                    id: "menu-slideshow") {
                    model.toggleSlideshow()
                    onClose()
                }

                row("Slide time · \(Int(model.slideshowDuration))s", systemImage: "timer",
                    id: "menu-duration") {
                    onRequestDurationPicker()
                }

                row(model.repeatMode.menuTitle, systemImage: model.repeatMode.systemImageName,
                    tint: model.repeatMode == .off ? nil : .accentColor,
                    id: "menu-repeat") {
                    model.cycleRepeatMode()
                }

                row(model.isShuffled ? "Shuffle on" : "Shuffle off", systemImage: "shuffle",
                    tint: model.isShuffled ? .accentColor : nil,
                    id: "menu-shuffle") {
                    model.toggleShuffle()
                }

                if let entry = model.currentEntry {
                    let fav = store.isFavorite(entry)
                    row(fav ? "Remove favourite" : "Add favourite",
                        systemImage: fav ? "star.fill" : "star",
                        tint: fav ? .yellow : nil,
                        id: "menu-favorite") {
                        store.toggleFavorite(id: entry.id)
                    }
                }

                row("Close", systemImage: "xmark", id: "menu-close", action: onClose)
                    .padding(.top, 2)
            }
            .padding(.horizontal, 6)
            .padding(.vertical, 4)
        }
        // Opaque, not a scrim: this is a menu, and translucency over moving
        // video makes 13pt-sized text unreadable — which is the problem being
        // fixed, not a style choice.
        .background(.regularMaterial)
        // Swipe DOWN to dismiss. The nav bar's back chevron is hidden while
        // this is up (it used to leave the player entirely, which is never what
        // "back" means from inside a menu), so this is the gesture that stands
        // in for it — and it matches how every sheet on the platform closes.
        .highPriorityGesture(
            DragGesture(minimumDistance: 24)
                .onEnded { value in
                    if value.translation.height > 40,
                       abs(value.translation.height) > abs(value.translation.width) {
                        onClose()
                    }
                }
        )
        .transition(.move(edge: .bottom).combined(with: .opacity))
    }

    /// One menu row. Full width, ≥44pt tall, label AND text — the whole point
    /// is that none of these is a bare glyph any more.
    @ViewBuilder
    private func row(_ title: String,
                     systemImage: String,
                     tint: Color? = nil,
                     id: String,
                     action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 10) {
                Image(systemName: systemImage)
                    .font(.system(size: 17))
                    .frame(width: 24)
                Text(title)
                    .font(.footnote)
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)
                Spacer(minLength: 0)
            }
            .foregroundStyle(tint ?? Color.primary)
            .padding(.horizontal, 10)
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            .background(Color.primary.opacity(0.10), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .contentShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier(id)
    }
}
