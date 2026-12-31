//
//  MediaLibraryHomeCards.swift
//  Enter Space
//
//  Home-tab launcher cards for the two v6 media experiences — Photos Library
//  and Theater. Shown on the Home tab by default (user asked for them to be
//  visible, not tucked inside the "+" menu); each can be hidden from
//  Settings → the toggles in `MediaLibraryCardsSettingsSectionContent`.
//
//  The cards are platform-neutral SwiftUI; the launch actions are injected
//  by ContentView (openPhotos / openTheater) so this file stays decoupled
//  from the window/cover plumbing.
//

import SwiftUI

/// Shared visibility prefs. Default visible.
enum MediaLibraryHomeCardPrefs {
    static let showPhotosKey = "showPhotosHomeCard"
    static let showTheaterKey = "showTheaterHomeCard"
    static let showMusicKey = "showMusicHomeCard"
}

/// The Photos + Theater launcher cards for the Home tab, laid out as ONE
/// compact row (side by side) so they flow with the surrounding Home cards
/// instead of stacking two tall banners. Renders nothing when both are
/// hidden, so the Home layout collapses cleanly.
struct MediaLibraryHomeCardsView: View {
    let openPhotos: () -> Void
    let openTheater: () -> Void
    let openMusic: () -> Void

    @AppStorage(MediaLibraryHomeCardPrefs.showPhotosKey) private var showPhotos = true
    @AppStorage(MediaLibraryHomeCardPrefs.showTheaterKey) private var showTheater = true
    @AppStorage(MediaLibraryHomeCardPrefs.showMusicKey) private var showMusic = true

    var body: some View {
        if showPhotos || showTheater || showMusic {
            // Side by side with the label beside the glyph when every label
            // fits in full; otherwise (three cards on an iPhone) the label
            // moves under the glyph, where each has the card's whole width.
            // A label is never truncated to make the row fit.
            ViewThatFits(in: .horizontal) {
                cards(stacked: false)
                cards(stacked: true)
            }
        }
    }

    private func cards(stacked: Bool) -> some View {
        HStack(spacing: 10) {
            if showPhotos {
                MediaLibraryCard(title: "Photos", systemImage: "photo.stack.fill", tint: .blue,
                                 stacked: stacked, action: openPhotos)
            }
            if showTheater {
                MediaLibraryCard(title: "Theater", systemImage: "popcorn.fill", tint: .orange,
                                 stacked: stacked, action: openTheater)
            }
            if showMusic {
                MediaLibraryCard(title: "Music", systemImage: "music.note", tint: .pink,
                                 stacked: stacked, action: openMusic)
            }
        }
    }
}

/// One compact launcher card: a small tinted glyph tile, a single short
/// title (no subtitle — nothing to truncate), chevron, on a single soft
/// tint-gradient glass background.
struct MediaLibraryCard: View {
    let title: String
    let systemImage: String
    let tint: Color
    /// Glyph above the label (narrow cards) instead of beside it.
    var stacked = false
    let action: () -> Void

    @State private var hovering = false

    private static let cardShape = RoundedRectangle(cornerRadius: 14, style: .continuous)

    private var glyph: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .fill(tint.gradient)
            Image(systemName: systemImage)
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(.white)
        }
        .frame(width: 34, height: 34)
        .shadow(color: tint.opacity(0.35), radius: 4, y: 1)
    }

    private var label: some View {
        Text(verbatim: PlanText.paid(NSLocalizedString(title, tableName: "Localizable", bundle: .main, value: title, comment: "")))
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(.primary)
    }

    var body: some View {
        Button(action: action) {
            Group {
                if stacked {
                    VStack(spacing: 6) {
                        glyph
                        label
                            .lineLimit(1)
                            .minimumScaleFactor(0.7)
                            .frame(maxWidth: .infinity)
                    }
                } else {
                    HStack(spacing: 10) {
                        glyph
                        // Fixed size: the row is only used when this fits whole.
                        label.fixedSize()
                        Spacer(minLength: 4)
                        Image(systemName: "chevron.right")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.tertiary)
                    }
                }
            }
            .padding(.horizontal, stacked ? 8 : 12)
            .padding(.vertical, 10)
            .frame(maxWidth: .infinity, alignment: stacked ? .center : .leading)
            .background {
                Self.cardShape
                    .fill(.regularMaterial)
                    .overlay {
                        Self.cardShape
                            .fill(
                                LinearGradient(
                                    colors: [tint.opacity(hovering ? 0.22 : 0.14), tint.opacity(0.04)],
                                    startPoint: .topLeading, endPoint: .bottomTrailing))
                    }
                    .overlay {
                        Self.cardShape
                            .strokeBorder(tint.opacity(0.25), lineWidth: 1)
                    }
            }
            .contentShape(Self.cardShape)
        }
        .buttonStyle(.plain)
        #if os(macOS)
        .onHover { hovering = $0 }
        .animation(.easeOut(duration: 0.15), value: hovering)
        #endif
    }
}

/// Settings section (mirrors SpotlightSettingsSectionContent /
/// SensitiveContentSettingsSectionContent): toggles for the two Home cards,
/// plus the `.enterspace/` cross-device cache controls (the Photos index
/// publish/pull global switch and the Theater library equivalent).
struct MediaLibraryCardsSettingsSectionContent: View {
    @AppStorage(MediaLibraryHomeCardPrefs.showPhotosKey) private var showPhotos = true
    @AppStorage(MediaLibraryHomeCardPrefs.showTheaterKey) private var showTheater = true
    @AppStorage(MediaLibraryHomeCardPrefs.showMusicKey) private var showMusic = true

    /// Backed by app-group preference statics (not @AppStorage — the stores
    /// default ON when the key is absent, which @AppStorage can't express).
    @State private var syncIndexToStorage = RemoteIndexCachePreferences.globalEnabled
    @State private var syncTheaterLibrary = TheaterRemoteCachePreferences.enabled
    @State private var syncMusicLibrary = MusicRemoteCachePreferences.enabled
    /// Same absent-means-ON pattern for the proactive thumbnail backfill.
    @State private var backfillThumbnails = PhotosThumbnailBackfillPrefs.enabled
    #if os(iOS)
    @State private var backfillOnBattery = PhotosThumbnailBackfillPrefs.allowOnBattery
    #endif

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Show shortcuts to your media libraries on the Home tab.")
                .font(.caption)
                .foregroundStyle(.secondary)
            Toggle(isOn: $showPhotos) {
                Label("Photos Library card", systemImage: "photo.stack.fill")
            }
            Toggle(isOn: $showTheater) {
                Label("Theater card", systemImage: "popcorn.fill")
            }
            Toggle(isOn: $showMusic) {
                Label("Music card", systemImage: "music.note")
            }

            Divider()
                .padding(.vertical, 2)

            Toggle(isOn: $syncIndexToStorage) {
                Label("Sync Library Index to Storage Locations",
                      systemImage: "arrow.triangle.2.circlepath")
            }
            .onChange(of: syncIndexToStorage) { _, newValue in
                RemoteIndexCachePreferences.globalEnabled = newValue
            }
            Toggle(isOn: $syncTheaterLibrary) {
                Label("Sync Theater Library", systemImage: "popcorn")
            }
            .disabled(!syncIndexToStorage)
            .onChange(of: syncTheaterLibrary) { _, newValue in
                TheaterRemoteCachePreferences.enabled = newValue
            }
            Toggle(isOn: $syncMusicLibrary) {
                Label("Sync Music Library", systemImage: "music.note")
            }
            .disabled(!syncIndexToStorage)
            .onChange(of: syncMusicLibrary) { _, newValue in
                MusicRemoteCachePreferences.enabled = newValue
            }
            Text("Writes a hidden .enterspace folder to your storage locations so your other devices — including Apple TV — load the photo timeline and Theater shelves instantly, without rescanning.")
                .font(.caption)
                .foregroundStyle(.secondary)

            Divider()
                .padding(.vertical, 2)

            Toggle(isOn: $backfillThumbnails) {
                Label("Pre-generate Thumbnails in the Background",
                      systemImage: "photo.on.rectangle.angled")
            }
            .onChange(of: backfillThumbnails) { _, newValue in
                PhotosThumbnailBackfillPrefs.enabled = newValue
                if !newValue {
                    PhotosThumbnailBackfill.shared.cancel()
                }
            }
            #if os(iOS)
            if backfillThumbnails {
                Toggle(isOn: $backfillOnBattery) {
                    Label("Also on Battery Power", systemImage: "battery.75percent")
                }
                .onChange(of: backfillOnBattery) { _, newValue in
                    PhotosThumbnailBackfillPrefs.allowOnBattery = newValue
                }
            }
            #endif
            Text(backfillFootnote)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private var backfillFootnote: String {
        #if os(iOS)
        return String(localized: "Prepares Photos Library thumbnails for items you haven't scrolled to yet, so the whole library is instant when you get there. Runs while connected to power unless allowed on battery; never in Low Power Mode.")
        #else
        return String(localized: "Prepares Photos Library thumbnails for items you haven't scrolled to yet, so the whole library is instant when you get there.")
        #endif
    }
}
