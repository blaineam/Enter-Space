//
//  WidgetStarField.swift
//  EnterSpaceWidgets
//
//  STATIC starfield backdrop for the widgets. WidgetKit renders still timeline
//  snapshots — there is NO continuous animation in a widget — so this is a
//  single frame: a deep-space gradient with seeded star dots + soft glows,
//  drawn in the same palette/style as the app's live `StarFieldView`
//  (WelcomeView.swift). The live, flying-through-space animation only runs
//  in-app; here we render one frozen frame.
//
//  The frame is SEEDED, so passing a different `seed` per timeline entry
//  shifts the star field subtly between refreshes for a little variety while
//  staying deterministic (same seed → same frame, which a widget needs).
//

import SwiftUI

// MARK: - Seeded RNG (deterministic per-frame star layout)

/// Tiny splitmix64 PRNG so a given seed always yields the same star field.
/// Foundation's `SystemRandomNumberGenerator` would re-roll every redraw,
/// which would make the widget flicker between identical timeline snapshots.
struct StarFieldRNG: RandomNumberGenerator {
    private var state: UInt64
    init(seed: UInt64) { state = seed &+ 0x9E3779B97F4A7C15 }
    mutating func next() -> UInt64 {
        state = state &+ 0x9E3779B97F4A7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9
        z = (z ^ (z >> 27)) &* 0x94D049BB133111EB
        return z ^ (z >> 31)
    }
}

// MARK: - Static star field

struct WidgetStarField: View {
    /// Different seeds give different (but stable) star layouts.
    var seed: UInt64 = 1
    /// Star count scales with widget size; callers pass a sensible number.
    var starCount: Int = 90
    /// Keep stars out of the middle so foreground text stays legible.
    var clearCenter: Bool = false

    // Same realistic palette as the app's StarFieldView.
    private static let starColors: [Color] = [
        .white,
        Color(red: 0.95, green: 0.95, blue: 1.0),
        Color(red: 1.0, green: 0.98, blue: 0.9),
        Color(red: 0.9, green: 0.92, blue: 1.0),
        Color(red: 1.0, green: 0.95, blue: 0.85),
    ]

    private struct StaticStar {
        let x: CGFloat      // 0…1
        let y: CGFloat      // 0…1
        let size: CGFloat   // points
        let brightness: Double
        let color: Color
    }

    private func stars() -> [StaticStar] {
        var rng = StarFieldRNG(seed: seed)
        return (0..<starCount).map { _ in
            var x = CGFloat.random(in: 0.02...0.98, using: &rng)
            var y = CGFloat.random(in: 0.02...0.98, using: &rng)
            if clearCenter {
                // Re-roll (bounded) any star landing in the central text area.
                var tries = 0
                while (0.14...0.86).contains(x) && (0.14...0.86).contains(y) && tries < 12 {
                    x = CGFloat.random(in: 0.02...0.98, using: &rng)
                    y = CGFloat.random(in: 0.02...0.98, using: &rng)
                    tries += 1
                }
            }
            return StaticStar(
                x: x,
                y: y,
                size: CGFloat.random(in: 0.6...2.6, using: &rng),
                brightness: Double.random(in: 0.45...1.0, using: &rng),
                color: Self.starColors.randomElement(using: &rng) ?? .white
            )
        }
    }

    var body: some View {
        let starList = stars()
        ZStack {
            // Deep-space gradient backdrop.
            LinearGradient(
                colors: [
                    Color(red: 0.02, green: 0.03, blue: 0.10),
                    Color(red: 0.05, green: 0.06, blue: 0.16),
                    Color(red: 0.02, green: 0.02, blue: 0.06),
                ],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )

            // A faint nebula-ish radial glow for depth.
            RadialGradient(
                colors: [Color(red: 0.18, green: 0.10, blue: 0.32).opacity(0.45), .clear],
                center: .init(x: 0.3, y: 0.25),
                startRadius: 0,
                endRadius: 220
            )

            Canvas { context, size in
                for star in starList {
                    let px = star.x * size.width
                    let py = star.y * size.height
                    let s = star.size

                    // Soft glow (larger, dimmer halo) for brighter stars.
                    if s > 1.2 {
                        let glow = s * 3.2
                        let rect = CGRect(x: px - glow / 2, y: py - glow / 2,
                                          width: glow, height: glow)
                        context.fill(
                            Circle().path(in: rect),
                            with: .radialGradient(
                                Gradient(colors: [
                                    star.color.opacity(star.brightness * 0.22),
                                    star.color.opacity(0),
                                ]),
                                center: CGPoint(x: px, y: py),
                                startRadius: 0,
                                endRadius: glow / 2))
                    }

                    // Core star point.
                    let rect = CGRect(x: px - s / 2, y: py - s / 2, width: s, height: s)
                    context.fill(Circle().path(in: rect),
                                 with: .color(star.color.opacity(star.brightness)))
                }
            }
        }
    }
}

// MARK: - Full-bleed widget container background

extension View {
    /// Installs the static star field (plus a legibility scrim) as the widget's
    /// `.containerBackground(for: .widget)` so it fills the ENTIRE widget rect,
    /// edge-to-edge, with NO black rounded border. On iOS 17+/macOS 14+ the
    /// system requires every widget to declare its background this way; placing
    /// the star field as ordinary content instead would get inset by the
    /// default content margins and let the system's (black) container show
    /// through at the edges.
    func starFieldContainerBackground(seed: UInt64 = 1,
                                      starCount: Int = 80,
                                      scrim: Double = 0.18,
                                      clearCenter: Bool = false) -> some View {
        containerBackground(for: .widget) {
            ZStack {
                WidgetStarField(seed: seed, starCount: starCount, clearCenter: clearCenter)
                Color.black.opacity(scrim)
            }
            .ignoresSafeArea()
        }
    }
}

/// Convenience backdrop wrapper for non-widget contexts (e.g. SwiftUI previews
/// that aren't inside a real widget container). Wraps any content over the
/// static star field with a subtle scrim.
struct StarBackdrop<Content: View>: View {
    var seed: UInt64 = 1
    var starCount: Int = 80
    var scrim: Double = 0.18
    @ViewBuilder var content: Content

    var body: some View {
        ZStack {
            WidgetStarField(seed: seed, starCount: starCount)
            Color.black.opacity(scrim)
            content
        }
    }
}

#if DEBUG
#Preview {
    StarBackdrop(seed: 7) {
        Text("Enter Space")
            .font(.headline.weight(.semibold))
            .foregroundStyle(.white)
    }
    .frame(width: 170, height: 170)
    .clipShape(RoundedRectangle(cornerRadius: 22))
}
#endif
