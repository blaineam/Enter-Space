//
//  WelcomeView.swift
//  Enter Space
//
//  Immersive space-themed welcome experience
//

import SwiftUI
import Combine  // Timer.publish(...).autoconnect() properties below are Combine types

// MARK: - Star Particle

struct Star: Identifiable {
    let id = UUID()
    var x: CGFloat
    var y: CGFloat
    var z: CGFloat
    var baseSize: CGFloat
    var brightness: CGFloat
    var colorTint: Color // Subtle color variation
}

// MARK: - Immersive Star Field - Flying Through Space

struct StarFieldView: View {
    @State private var stars: [Star] = []
    @State private var tick: UInt64 = 0  // Force redraw counter - SwiftUI doesn't detect in-place array mutations
    @State private var smoothedWarpSpeed: CGFloat = 0  // Internal smoothed warp speed
    @Binding var warpSpeed: CGFloat  // Target warp speed from parent
    var warpDirection: CGFloat = 0  // Positive = forward (next), negative = backward (previous)
    var isHoldWarp: Bool = false  // True when tap-holding logo (animate stars), false when swiping (freeze + trails)
    let starCount: Int

    let timer = Timer.publish(every: 1/60, on: .main, in: .common).autoconnect()

    // Star color palette (realistic star colors)
    static let starColors: [Color] = [
        .white,
        Color(red: 0.95, green: 0.95, blue: 1.0),   // Slight blue
        Color(red: 1.0, green: 0.98, blue: 0.9),    // Slight warm
        Color(red: 0.9, green: 0.92, blue: 1.0),    // Cool blue
        Color(red: 1.0, green: 0.95, blue: 0.85),   // Warm yellow
    ]

    var body: some View {
        GeometryReader { geometry in
            // Use tick to force Canvas redraw - TimelineView(.animation) alone doesn't update
            // during gestures because SwiftUI doesn't detect in-place array element mutations
            let _ = tick
            Canvas { context, size in
                    let centerX = size.width / 2
                    let centerY = size.height / 2

                    for star in stars {
                        // Perspective projection - closer stars appear further from center
                        let effectiveZ = max(0.01, star.z)
                        let perspectiveScale = 1.0 / effectiveZ

                        // Project from 3D to 2D
                        let dx = star.x - centerX
                        let dy = star.y - centerY
                        let screenX = centerX + dx * perspectiveScale
                        let screenY = centerY + dy * perspectiveScale

                        // Skip if off screen
                        guard screenX > -100 && screenX < size.width + 100 &&
                              screenY > -100 && screenY < size.height + 100 else { continue }

                        // Size increases as star gets closer
                        let baseScale = star.baseSize * perspectiveScale
                        // Subtle size boost during hold warp for hyperspace feel
                        let warpSizeBoost = isHoldWarp ? (1.0 + smoothedWarpSpeed * 1.5) : 1.0
                        let starSize = min(baseScale * 1.5 * warpSizeBoost, 12)

                        // Brightness increases as star gets closer
                        let depthBrightness = min(1.0, (1.0 - star.z) * 1.5)
                        let brightness = star.brightness * depthBrightness

                        // Draw motion trails
                        // Hold warp: trails show motion through space (outward from center)
                        // Swipe: trails grow from frozen star positions based on swipe direction
                        if smoothedWarpSpeed > 0.005 {
                            // Trail length scales differently by mode:
                            // Hold warp: moderate length for flying-through-space feel
                            // Swipe: longer trails that grow proportionally with swipe distance
                            let baseStreakLength = isHoldWarp ? 50.0 : 120.0
                            let streakLength = smoothedWarpSpeed * baseStreakLength * perspectiveScale
                            let angle = atan2(dy, dx)

                            // Trail direction based on warp direction:
                            // Forward (next, warpDirection < 0): outward trails (flying through space)
                            // Backward (previous, warpDirection > 0): inward trails (reverse warp)
                            let trailDirection: CGFloat = warpDirection >= 0 ? -1.0 : 1.0

                            let endX = screenX + cos(angle) * streakLength * trailDirection
                            let endY = screenY + sin(angle) * streakLength * trailDirection

                            var path = Path()
                            path.move(to: CGPoint(x: screenX, y: screenY))
                            path.addLine(to: CGPoint(x: endX, y: endY))

                            // Gradient from bright at star to fading at trail end
                            context.stroke(
                                path,
                                with: .linearGradient(
                                    Gradient(colors: [
                                        star.colorTint.opacity(brightness * 0.9),
                                        star.colorTint.opacity(0)
                                    ]),
                                    startPoint: CGPoint(x: screenX, y: screenY),
                                    endPoint: CGPoint(x: endX, y: endY)
                                ),
                                style: StrokeStyle(lineWidth: starSize, lineCap: .round)
                            )
                        }

                        // Only show star dots when not warping - hide them when trails are visible
                        // This creates a stretching/warping effect where stars appear to elongate
                        // The trail's rounded ends (lineCap: .round) serve as the star points
                        if smoothedWarpSpeed <= 0.005 {
                            // Soft glow (larger, dimmer circle)
                            if starSize > 1.5 {
                                let glowSize = starSize * 3
                                let glowRect = CGRect(
                                    x: screenX - glowSize / 2,
                                    y: screenY - glowSize / 2,
                                    width: glowSize,
                                    height: glowSize
                                )
                                context.fill(
                                    Circle().path(in: glowRect),
                                    with: .radialGradient(
                                        Gradient(colors: [
                                            star.colorTint.opacity(brightness * 0.2),
                                            star.colorTint.opacity(0)
                                        ]),
                                        center: CGPoint(x: screenX, y: screenY),
                                        startRadius: 0,
                                        endRadius: glowSize / 2
                                    )
                                )
                            }

                            // Core star point
                            let rect = CGRect(
                                x: screenX - starSize / 2,
                                y: screenY - starSize / 2,
                                width: starSize,
                                height: starSize
                            )
                            context.fill(
                                Circle().path(in: rect),
                                with: .color(star.colorTint.opacity(brightness))
                            )
                        }
                    }
                }
            .drawingGroup() // GPU-accelerated rendering for smoother star animation
            .onAppear {
                generateStars(in: geometry.size)
            }
            .onChange(of: geometry.size) { _, newSize in
                generateStars(in: newSize)
            }
            .onReceive(timer) { _ in
                // Smoothing factors differ by mode:
                // Hold warp: faster response for dynamic animation
                // Swipe: smoother, more gradual trail growth matched to finger movement
                let smoothingFactor: CGFloat
                if isHoldWarp {
                    smoothingFactor = warpSpeed > smoothedWarpSpeed ? 0.15 : 0.08
                } else {
                    // Swipe mode: smooth interpolation for gradual trail growth
                    smoothingFactor = warpSpeed > smoothedWarpSpeed ? 0.12 : 0.15
                }
                smoothedWarpSpeed = smoothedWarpSpeed + (warpSpeed - smoothedWarpSpeed) * smoothingFactor

                updateStars(in: geometry.size)
                tick &+= 1  // Increment to force SwiftUI view update
            }
        }
    }

    private func generateStars(in size: CGSize) {
        stars = (0..<starCount).map { _ in
            Star(
                x: CGFloat.random(in: size.width * 0.1...size.width * 0.9),
                y: CGFloat.random(in: size.height * 0.1...size.height * 0.9),
                z: CGFloat.random(in: 0.1...1.0),
                baseSize: CGFloat.random(in: 0.5...2.5),
                brightness: CGFloat.random(in: 0.5...1.0),
                colorTint: Self.starColors.randomElement() ?? .white
            )
        }
    }

    private func updateStars(in size: CGSize) {
        // During swipe (not hold warp), freeze stars - only show growing trails
        // During hold warp, animate stars flying through space
        let shouldAnimate = isHoldWarp || smoothedWarpSpeed < 0.01
        guard shouldAnimate else { return }

        // Base forward speed - moderate during hold warp for smooth hyperspace effect
        // Reduced from original to prevent chaotic appearance
        let baseSpeed: CGFloat = isHoldWarp ? (0.002 + smoothedWarpSpeed * 0.015) : 0.002
        let warpMultiplier: CGFloat = isHoldWarp ? (1.0 + smoothedWarpSpeed * 8.0) : 1.0

        // Direction multiplier: negative warpDirection = forward (toward viewer), positive = backward (away)
        let directionMultiplier: CGFloat = warpDirection >= 0 ? -1.0 : 1.0

        let centerX = size.width / 2
        let centerY = size.height / 2

        for i in stars.indices {
            // Stars move based on direction: forward = toward viewer (z decreases), backward = away (z increases)
            stars[i].z -= baseSpeed * warpMultiplier * directionMultiplier

            // Drift direction: forward = outward from center, backward = inward toward center
            let dx = stars[i].x - centerX
            let dy = stars[i].y - centerY
            let driftSpeed = baseSpeed * warpMultiplier * 0.8
            stars[i].x += dx * driftSpeed * directionMultiplier
            stars[i].y += dy * driftSpeed * directionMultiplier

            // When star gets too close (flies past us), reset it far away
            if stars[i].z < 0.01 {
                stars[i].z = CGFloat.random(in: 0.8...1.0)
                stars[i].x = CGFloat.random(in: size.width * 0.2...size.width * 0.8)
                stars[i].y = CGFloat.random(in: size.height * 0.2...size.height * 0.8)
                stars[i].brightness = CGFloat.random(in: 0.5...1.0)
                stars[i].colorTint = Self.starColors.randomElement() ?? .white
            }

            // When star gets too far (reverse warp), reset it close
            if stars[i].z > 1.0 {
                stars[i].z = CGFloat.random(in: 0.1...0.3)
                // Reset near edges for reverse warp effect
                let edge = Int.random(in: 0...3)
                switch edge {
                case 0: stars[i].x = CGFloat.random(in: -20...20); stars[i].y = CGFloat.random(in: 0...size.height)
                case 1: stars[i].x = CGFloat.random(in: size.width-20...size.width+20); stars[i].y = CGFloat.random(in: 0...size.height)
                case 2: stars[i].x = CGFloat.random(in: 0...size.width); stars[i].y = CGFloat.random(in: -20...20)
                default: stars[i].x = CGFloat.random(in: 0...size.width); stars[i].y = CGFloat.random(in: size.height-20...size.height+20)
                }
                stars[i].brightness = CGFloat.random(in: 0.5...1.0)
                stars[i].colorTint = Self.starColors.randomElement() ?? .white
            }

            // Also reset if drifted too far off screen
            if stars[i].x < -50 || stars[i].x > size.width + 50 ||
               stars[i].y < -50 || stars[i].y > size.height + 50 {
                stars[i].z = CGFloat.random(in: 0.7...1.0)
                stars[i].x = centerX + CGFloat.random(in: -50...50)
                stars[i].y = centerY + CGFloat.random(in: -50...50)
            }
        }
    }
}

// MARK: - 3D Flying Letter

struct FlyingLetter: Identifiable {
    let id = UUID()
    let character: Character
    let index: Int
    var arrivalDelay: CGFloat    // Staggered arrival timing
    var departureDelay: CGFloat  // Staggered departure timing
    var zSpeed: CGFloat          // Individual z-axis speed variation
    var yOffset: CGFloat         // Individual vertical offset variation
}

struct SpaceTextView: View {
    let text: String
    /// When true, `text` is already localized (e.g. a line from a multi-line
    /// catalog string) and must not be looked up again as a key.
    var alreadyLocalized: Bool = false
    let font: Font
    @Binding var dragProgress: CGFloat  // -1 to 1 based on drag (negative = forward, positive = back)
    var navigationDirection: CGFloat = 0  // -1 = navigating forward (next), +1 = navigating backward (previous)
    var delayMultiplier: CGFloat = 1.0  // Multiply letter delays for longer/slower animations

    @State private var letters: [FlyingLetter] = []
    @State private var appeared = false
    @State private var enterFromPast = false  // true = entering from past viewer position (navigating backward)

    var body: some View {
        HStack(spacing: 0) {
            ForEach(letters) { letter in
                let letterIdx = letter.index

                // Calculate letter's natural offset from center of text
                let totalWidth = CGFloat(letters.count) * 12
                let letterPosition = CGFloat(letterIdx) * 12
                let centerX = totalWidth / 2
                let offsetFromCenter = letterPosition - centerX

                // Z-depth simulation based on drag direction
                // dragProgress < 0: swiping forward (left) = letters fly PAST viewer (scale up)
                // dragProgress > 0: swiping back (right) = letters fly BACK to distance (scale down)
                let zPosition: CGFloat = {
                    if !appeared {
                        if enterFromPast {
                            // Entering from past position (navigating backward) - start LARGE
                            // Mirror of forward: forward starts at 0.15 (0.85 below 1.0)
                            // So backward starts at 1.85 (0.85 above 1.0)
                            return 1.85 - letter.arrivalDelay * 0.1
                        } else {
                            // Entering from distance (navigating forward) - start small
                            return 0.15 + letter.arrivalDelay * 0.1
                        }
                    } else if abs(dragProgress) < 0.03 {
                        // At rest: normal position
                        return 1.0
                    } else if dragProgress < 0 {
                        // Swiping forward: letters fly PAST the viewer (get larger)
                        let pastAmount = abs(dragProgress) * letter.zSpeed
                        return 1.0 + pastAmount * 1.8
                    } else {
                        // Swiping back: letters fly BACK to distance (get smaller)
                        let backAmount = dragProgress * letter.zSpeed
                        return max(0.3, 1.0 - backAmount * 1.2)
                    }
                }()

                // Scale based on z-position (perspective)
                let scale: CGFloat = {
                    if !appeared {
                        if enterFromPast {
                            // Start large (past viewer) - mirror of forward's 0.3
                            // Forward starts at 0.3, so backward starts at ~1.7 (1/0.3 ≈ 3.3, but capped)
                            return 1.7
                        } else {
                            // Start small and grow from center
                            return 0.3
                        }
                    } else if zPosition <= 0.3 {
                        return 0.3
                    } else if zPosition < 1.0 {
                        return zPosition
                    } else {
                        return min(zPosition, 2.5)
                    }
                }()

                // Opacity: fade in as they grow, fade out when flying past or back
                let opacity: CGFloat = {
                    if !appeared {
                        // Start invisible and fade in
                        return 0.0
                    } else if zPosition < 0.5 {
                        return (zPosition - 0.3) / 0.2
                    } else if zPosition > 1.6 {
                        return max(0.0, 1.0 - (zPosition - 1.6) / 0.5)
                    } else {
                        return 1.0
                    }
                }()

                // X offset - letters spread/converge based on direction
                // ALL letters originate from card center (single point) when appearing
                let xOffset: CGFloat = {
                    if !appeared {
                        if enterFromPast {
                            // Entering from past: start SPREAD OUT (like they already flew past)
                            // Then converge to normal positions
                            return offsetFromCenter * 2.0
                        } else {
                            // Entering from distance: start at horizontal center (card center)
                            // -offsetFromCenter cancels each letter's position to bring to center
                            return -offsetFromCenter
                        }
                    } else if zPosition < 1.0 {
                        // Swiping backward: letters converge toward center
                        let convergeFactor = min(1.0, (1.0 - zPosition) / 0.7)
                        return -offsetFromCenter * convergeFactor
                    } else if zPosition > 1.0 {
                        // Flying PAST viewer (forward): spread OUTWARD radially from center
                        return offsetFromCenter * (zPosition - 1.0) * 2.5
                    } else {
                        // At rest: normal position
                        return 0.0
                    }
                }()

                // Y offset - letters animate based on direction
                let yOffset: CGFloat = {
                    let letterYDirection = letter.yOffset  // -1 to 1

                    if !appeared {
                        if enterFromPast {
                            // Entering from past: start spread vertically outward
                            return letterYDirection * 40.0
                        } else {
                            // Entering from distance: start at vertical center (y=0)
                            return 0.0
                        }
                    } else if zPosition < 1.0 {
                        // Swiping backward: converge toward center point
                        let convergeFactor = min(1.0, (1.0 - zPosition) / 0.7)
                        return -letterYDirection * 25.0 * convergeFactor
                    } else if zPosition > 1.0 {
                        // Flying PAST: spread vertically outward
                        return letterYDirection * 50.0 * (zPosition - 1.0)
                    } else {
                        return 0.0
                    }
                }()

                // Blur when emerging or flying past
                let blur: CGFloat = {
                    if !appeared {
                        return 3.0  // Blur when at distance or past
                    } else if zPosition < 0.6 {
                        return (0.6 - zPosition) * 3.0
                    } else if zPosition > 1.4 {
                        return (zPosition - 1.4) * 3.0
                    } else {
                        return 0.0
                    }
                }()

                Text(String(letter.character))
                    .font(font)
                    .scaleEffect(scale)
                    .opacity(opacity)
                    .offset(x: xOffset, y: yOffset)
                    .blur(radius: blur)
                    .animation(
                        .spring(response: 0.45 * delayMultiplier, dampingFraction: 0.8)
                        .delay(appeared ? letter.arrivalDelay * 0.06 * delayMultiplier : letter.departureDelay * 0.02),
                        value: appeared
                    )
                    .animation(
                        .smooth(duration: 0.15),
                        value: dragProgress
                    )
            }
        }
        .onAppear {
            setupLetters()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
                withAnimation(.spring(response: 0.5, dampingFraction: 0.8)) {
                    appeared = true
                }
            }
        }
        .onChange(of: text) { _, _ in
            // Use navigationDirection to determine animation direction
            // positive navigationDirection = navigating backward (to previous page)
            // When navigating backward, new text should enter from "past" position (large, converging)
            let navigatingBackward = navigationDirection > 0

            withAnimation(.easeOut(duration: 0.12)) {
                appeared = false
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
                enterFromPast = navigatingBackward
                setupLetters()
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
                    withAnimation(.spring(response: 0.45, dampingFraction: 0.8)) {
                        appeared = true
                    }
                }
            }
        }
    }

    private func setupLetters() {
        // Resolve English catalog keys before animating letter-by-letter so
        // Welcome Guide copy localizes in non-English locales.
        // NSLocalizedString is used (not String(localized: LocalizationValue))
        // because variable-key lookup is more reliable for runtime strings.
        let localized = alreadyLocalized
            ? text
            : NSLocalizedString(text, tableName: "Localizable", bundle: .main, value: text, comment: "")
        letters = localized.enumerated().map { index, char in
            FlyingLetter(
                character: char,
                index: index,
                arrivalDelay: CGFloat.random(in: 0...1),
                departureDelay: CGFloat.random(in: 0...1),
                zSpeed: CGFloat.random(in: 0.7...1.3),
                yOffset: CGFloat.random(in: -1...1)
            )
        }
    }
}

// MARK: - Feature Bullet Row with Flying Animation

struct FeatureBulletRow: View {
    let icon: String
    let iconColor: Color
    let text: String
    @Binding var dragProgress: CGFloat
    let containerCenterY: CGFloat
    let rowIndex: Int
    let totalRows: Int
    var navigationDirection: CGFloat = 0

    @State private var appeared = false

    // Z-depth based on drag
    private var zPosition: CGFloat {
        if abs(dragProgress) < 0.03 {
            return 1.0
        } else if dragProgress < 0 {
            return 1.0 + abs(dragProgress) * 1.5
        } else {
            return max(0.4, 1.0 - dragProgress * 1.0)
        }
    }

    // Calculate vertical offset from container center based on row position
    private var iconOffsetFromCenter: CGSize {
        // Each row is ~28 points apart (24 height + 12 spacing, minus some overlap)
        let rowHeight: CGFloat = 28
        let totalHeight = rowHeight * CGFloat(totalRows - 1)
        let rowY = CGFloat(rowIndex) * rowHeight
        let centerYOfRows = totalHeight / 2
        let yOffset = rowY - centerYOfRows

        // X offset is minimal since icons are roughly centered
        return CGSize(width: 0, height: yOffset)
    }

    var body: some View {
        HStack(spacing: 12) {
            // Icon with flying animation from center
            FlyingIconView(
                icon: icon,
                iconColor: iconColor,
                appeared: appeared,
                zPosition: zPosition,
                offsetFromCenter: iconOffsetFromCenter
            )
            .frame(width: 24, height: 24)

            // Text with letter-by-letter animation (slower timing to match title feel)
            SpaceTextView(
                text: text,
                font: .body,
                dragProgress: $dragProgress,
                navigationDirection: navigationDirection,
                delayMultiplier: 1.3
            )
        }
        .foregroundColor(.white.opacity(0.9))
        .onAppear {
            // Stagger appearance based on row index for cascading effect
            // Use longer delays between rows to match title timing feel
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.2 + Double(rowIndex) * 0.15) {
                withAnimation(.spring(response: 0.6, dampingFraction: 0.75)) {
                    appeared = true
                }
            }
        }
    }
}

// MARK: - Flying Icon View

struct FlyingIconView: View {
    let icon: String
    let iconColor: Color
    let appeared: Bool
    let zPosition: CGFloat
    let offsetFromCenter: CGSize  // Offset to fly from card center

    private var scale: CGFloat {
        if !appeared {
            return 0.3
        } else if zPosition <= 0.3 {
            return 0.3
        } else if zPosition < 1.0 {
            return zPosition
        } else {
            return min(zPosition, 2.0)
        }
    }

    private var opacity: CGFloat {
        if !appeared {
            return 0.0
        } else if zPosition < 0.5 {
            return (zPosition - 0.3) / 0.2
        } else if zPosition > 1.5 {
            return max(0.0, 1.0 - (zPosition - 1.5) / 0.4)
        } else {
            return 1.0
        }
    }

    // Calculate offset for flying animation
    private var flyOffset: CGSize {
        if !appeared {
            // Start at center (negate the offset to move to center)
            return CGSize(width: -offsetFromCenter.width, height: -offsetFromCenter.height)
        } else if zPosition < 1.0 {
            // Converge toward center when swiping back
            let convergeFactor = min(1.0, (1.0 - zPosition) / 0.7)
            return CGSize(
                width: -offsetFromCenter.width * convergeFactor,
                height: -offsetFromCenter.height * convergeFactor
            )
        } else if zPosition > 1.0 {
            // Spread outward when flying past
            let spreadFactor = (zPosition - 1.0) * 2.0
            return CGSize(
                width: offsetFromCenter.width * spreadFactor,
                height: offsetFromCenter.height * spreadFactor
            )
        } else {
            return .zero
        }
    }

    private var blur: CGFloat {
        if !appeared {
            return 3.0
        } else if zPosition < 0.6 {
            return (0.6 - zPosition) * 3.0
        } else if zPosition > 1.4 {
            return (zPosition - 1.4) * 3.0
        } else {
            return 0.0
        }
    }

    var body: some View {
        Image(systemName: icon)
            .foregroundColor(iconColor)
            .scaleEffect(scale)
            .opacity(opacity)
            .offset(flyOffset)
            .blur(radius: blur)
            .animation(.spring(response: 0.5, dampingFraction: 0.8).delay(0.1), value: appeared)
            .animation(.smooth(duration: 0.15), value: zPosition)
    }
}

// MARK: - Provider Planets View

struct ProviderPlanetsView: View {
    let providers = ["dropbox", "drive", "onedrive", "s3", "b2", "pcloud", "mega", "box"]
    @Binding var warpSpeed: CGFloat

    var body: some View {
        GeometryReader { geometry in
            let centerX = geometry.size.width / 2
            let centerY = geometry.size.height / 2

            ForEach(Array(providers.enumerated()), id: \.offset) { index, provider in
                let angle = Double(index) * (360.0 / Double(providers.count))
                let radius: CGFloat = 80 + CGFloat(index % 3) * 20
                let xPos = centerX + cos(angle * .pi / 180) * radius
                let yPos = centerY + sin(angle * .pi / 180) * radius

                ProviderIcon(providerType: provider, size: 24 + CGFloat(index % 3) * 4)
                    .position(x: xPos, y: yPos)
                    .opacity(0.7 + warpSpeed * 0.3)
            }
        }
    }
}

// MARK: - Welcome Card

struct WelcomeCardData: Identifiable {
    let id: Int
    let title: String
    let subtitle: String
    let icon: String?           // nil means use app logo
    let useAppLogo: Bool
    let gradientStart: Color
    let gradientEnd: Color
}

// MARK: - Main Welcome View

struct WelcomeView: View {
    @Environment(\.dismiss) private var dismiss
    #if os(macOS)
    @Environment(\.openWindow) private var openWindow
    #else
    @State private var showingPlans = false
    #endif
    @EnvironmentObject private var rcloneManager: RcloneManager
    @ObservedObject private var subscriptionManager = SubscriptionManager.shared
    @State private var currentPage = 0
    @State private var dragOffset: CGFloat = 0
    @State private var dragProgress: CGFloat = 0  // -1 to 1 for letter animation
    @State private var warpSpeed: CGFloat = 0
    @State private var warpDirection: CGFloat = 0
    @State private var showingNewRemote = false
    @State private var showingScheduledSync = false
    @State private var showingProviderCard = false  // Intermediate card before add remote
    @State private var showingSyncShowcaseCard = false  // Intermediate card before scheduled sync
    @State private var shouldProceedToScheduledSync = false  // Flag to chain showcase -> scheduled sync
    @State private var iconPulse = false
    @State private var screenSize: CGSize = .zero
    @State private var isTransitioning = false
    @State private var cardOpacity: Double = 1.0  // For fade out/in during warp transitions
    @State private var isIconPressed = false
    @State private var isHoldWarp = false  // True when tap-holding logo/icon for warp effect
    @State private var logoRotation: Double = 0
    @State private var isLogoSpinning = false
    @State private var logoSpinTimer: Timer? = nil

    /// `initialPage` lets tests (and previews) open the tour on a later card;
    /// the app always starts at the first one.
    init(initialPage: Int = 0) {
        _currentPage = State(initialValue: initialPage)
    }

    // Computed properties for icon zoom effect based on drag
    private var iconZoomZ: CGFloat {
        if abs(dragProgress) < 0.03 {
            return 1.0  // At rest
        } else if dragProgress < 0 {
            // Swiping forward: icon flies PAST viewer
            return 1.0 + abs(dragProgress) * 1.8
        } else {
            // Swiping back: icon flies BACK to distance
            return max(0.3, 1.0 - dragProgress * 1.2)
        }
    }

    private var iconZoomScale: CGFloat {
        if iconZoomZ <= 0.3 {
            return 0.3
        } else if iconZoomZ < 1.0 {
            return iconZoomZ
        } else {
            // Cap scale lower to prevent clipping at edges
            return min(iconZoomZ, 1.8)
        }
    }

    private var iconZoomOpacity: CGFloat {
        if iconZoomZ < 0.5 {
            return (iconZoomZ - 0.3) / 0.2
        } else if iconZoomZ > 1.4 {
            // Start fading earlier to fade out before getting clipped
            return max(0.0, 1.0 - (iconZoomZ - 1.4) / 0.4)
        } else {
            return 1.0
        }
    }

    private var iconZoomOffset: CGFloat {
        if dragProgress < 0 {
            // Flying forward past viewer - spread upward
            return abs(dragProgress) * -80.0
        } else if dragProgress > 0 {
            // Flying back - come from above
            return dragProgress * 60.0
        }
        return 0.0
    }

    private var filesIntegrationSubtitle: String {
        #if os(macOS)
        return "Your Dropbox, Google Drive and NAS,\nright in Finder"
        #else
        return "Your Dropbox, Google Drive and NAS,\nright in the Files app"
        #endif
    }

    private var cards: [WelcomeCardData] {
        [
            WelcomeCardData(
                id: 0,
                title: "Welcome to Enter Space",
                subtitle: filesIntegrationSubtitle,
                icon: nil,
                useAppLogo: true,
                gradientStart: Color(red: 0.20, green: 0.08, blue: 0.50),
                gradientEnd: Color(red: 0.08, green: 0.04, blue: 0.25)
            ),
            WelcomeCardData(
                id: 1,
                title: "What You Can Do",
                subtitle: "", // Features shown in custom view
                icon: "sparkles",
                useAppLogo: false,
                gradientStart: Color(red: 0.05, green: 0.25, blue: 0.45),
                gradientEnd: Color(red: 0.05, green: 0.1, blue: 0.3)
            ),
            WelcomeCardData(
                id: 2,
                title: subscriptionManager.status.isUnlocked ? "Ready to Explore?" : "Start Free",
                subtitle: subscriptionManager.status.isUnlocked
                    ? "Connect your first cloud\nand begin your journey"
                    : "Use one location free,\nfor as long as you like",
                icon: "rocket.fill",
                useAppLogo: false,
                gradientStart: Color(red: 0.35, green: 0.1, blue: 0.45),
                gradientEnd: Color(red: 0.15, green: 0.05, blue: 0.25)
            )
        ]
    }

    private func interpolateColor(_ from: Color, _ to: Color, _ t: CGFloat) -> Color {
        #if os(iOS)
        var r1: CGFloat = 0, g1: CGFloat = 0, b1: CGFloat = 0, a1: CGFloat = 0
        var r2: CGFloat = 0, g2: CGFloat = 0, b2: CGFloat = 0, a2: CGFloat = 0
        UIColor(from).getRed(&r1, green: &g1, blue: &b1, alpha: &a1)
        UIColor(to).getRed(&r2, green: &g2, blue: &b2, alpha: &a2)
        return Color(
            red: r1 + (r2 - r1) * t,
            green: g1 + (g2 - g1) * t,
            blue: b1 + (b2 - b1) * t
        )
        #else
        return t < 0.5 ? from : to
        #endif
    }

    private var currentGradientStart: Color {
        let progress = abs(dragOffset) / max(screenSize.width, 1)
        let fromIndex = currentPage
        let toIndex = dragOffset > 0 ? max(0, currentPage - 1) : min(cards.count - 1, currentPage + 1)
        guard fromIndex < cards.count, toIndex < cards.count else { return cards[0].gradientStart }
        return interpolateColor(cards[fromIndex].gradientStart, cards[toIndex].gradientStart, min(1, progress))
    }

    private var currentGradientEnd: Color {
        let progress = abs(dragOffset) / max(screenSize.width, 1)
        let fromIndex = currentPage
        let toIndex = dragOffset > 0 ? max(0, currentPage - 1) : min(cards.count - 1, currentPage + 1)
        guard fromIndex < cards.count, toIndex < cards.count else { return cards[0].gradientEnd }
        return interpolateColor(cards[fromIndex].gradientEnd, cards[toIndex].gradientEnd, min(1, progress))
    }

    var body: some View {
        GeometryReader { geometry in
            ZStack {
                // Immersive space background
                LinearGradient(
                    colors: [currentGradientStart, currentGradientEnd],
                    startPoint: .top,
                    endPoint: .bottom
                )
                .ignoresSafeArea()

                // Animated star field - stars always fly toward viewer
                StarFieldView(
                    warpSpeed: $warpSpeed,
                    warpDirection: warpDirection,
                    isHoldWarp: isHoldWarp,
                    starCount: 200
                )
                .ignoresSafeArea()

                // Main content - full screen swipe area
                VStack(spacing: 0) {
                    Spacer()

                    // Card content with parallax
                    cardContent(for: currentPage)
                        .frame(maxWidth: .infinity)
                        .scaleEffect(1.0 - abs(dragOffset) / max(screenSize.width, 1) * 0.1, anchor: .center)
                        .offset(x: dragOffset * 0.2)
                        .opacity(cardOpacity)
                        .padding(.horizontal, 20)

                    Spacer()

                    // Page indicators
                    pageIndicators
                        .padding(.bottom, isLandscape ? 20 : 50)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .contentShape(Rectangle())
                .gesture(dragGesture)
                #if os(macOS)
                .onKeyPress(.leftArrow) {
                    navigateToPreviousPage()
                    return .handled
                }
                .onKeyPress(.rightArrow) {
                    navigateToNextPage()
                    return .handled
                }
                #endif

                // Skip button - always visible and integrated
                skipButton

                #if os(macOS)
                // Navigation arrows at bottom corners
                VStack {
                    Spacer()
                    HStack {
                        // Left arrow - invisible on first page
                        navigationArrow(direction: .left)
                            .opacity(currentPage > 0 ? 1 : 0)
                            .animation(.easeInOut(duration: 0.2), value: currentPage)

                        Spacer()

                        // Right arrow - invisible on last page
                        navigationArrow(direction: .right)
                            .opacity(currentPage < cards.count - 1 ? 1 : 0)
                            .animation(.easeInOut(duration: 0.2), value: currentPage)
                    }
                    .padding(.horizontal, 24)
                    .padding(.bottom, 24)
                }
                #endif
            }
            .onAppear {
                screenSize = geometry.size
                withAnimation(.easeInOut(duration: 2).repeatForever(autoreverses: true)) {
                    iconPulse = true
                }
                // Logo rotation is now controlled by press gesture, not automatic
            }
            .onChange(of: geometry.size) { _, newSize in
                screenSize = newSize
            }
        }
        // Not the TRAILING edge: the iPhone Duo reserves a column down the right edge for its clock and
        // Wi-Fi ring, and reports it as a trailing safe-area inset. Ignoring every edge laid the Skip button
        // out against the raw screen edge, underneath that column. The backgrounds above each ignore the
        // safe area themselves, so the starfield still bleeds to the edge.
        .ignoresSafeArea(edges: [.top, .bottom, .leading])
        .focusable()
        .focusEffectDisabled()
        .onKeyPress(.leftArrow) {
            if currentPage > 0 {
                navigateToPreviousPage()
            }
            return .handled
        }
        .onKeyPress(.rightArrow) {
            if currentPage < cards.count - 1 {
                navigateToNextPage()
            }
            return .handled
        }
        .onDisappear {
            // Mark welcome as seen when view disappears (window closed, dismissed, etc.)
            UserDefaults.standard.set(true, forKey: "HasSeenWelcomeGuide")
        }
        #if os(macOS)
        .toolbar(.hidden, for: .windowToolbar)
        .sheet(isPresented: $showingProviderCard) {
            ProviderShowcaseCard(
                onContinue: {
                    showingProviderCard = false
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                        showingNewRemote = true
                    }
                },
                onDismiss: {
                    showingProviderCard = false
                }
            )
            .frame(minWidth: 500, idealWidth: 700, minHeight: 500, idealHeight: 600)
        }
        .sheet(isPresented: $showingSyncShowcaseCard, onDismiss: {
            if shouldProceedToScheduledSync {
                shouldProceedToScheduledSync = false
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                    showingScheduledSync = true
                }
            }
        }) {
            ScheduledSyncShowcaseCard(
                onContinue: {
                    shouldProceedToScheduledSync = true
                    showingSyncShowcaseCard = false
                },
                onDismiss: {
                    showingSyncShowcaseCard = false
                }
            )
            .frame(minWidth: 500, idealWidth: 700, minHeight: 500, idealHeight: 600)
        }
        .sheet(isPresented: $showingNewRemote, onDismiss: { afterConnecting() }) {
            NewRemoteView()
                .environmentObject(rcloneManager)
                .frame(minWidth: 600, idealWidth: 800, minHeight: 600, idealHeight: 700)
        }
        .sheet(isPresented: $showingScheduledSync, onDismiss: {
            UserDefaults.standard.set(true, forKey: "HasSeenWelcomeGuide")
            dismiss()
        }) {
            AddScheduledSyncView(editingSync: nil)
                .environmentObject(rcloneManager)
                .frame(minWidth: 600, idealWidth: 800, minHeight: 600, idealHeight: 700)
        }
        #else
        .fullScreenCover(isPresented: $showingProviderCard) {
            ProviderShowcaseCard(
                onContinue: {
                    showingProviderCard = false
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                        showingNewRemote = true
                    }
                },
                onDismiss: {
                    showingProviderCard = false
                }
            )
        }
        .fullScreenCover(isPresented: $showingSyncShowcaseCard, onDismiss: {
            if shouldProceedToScheduledSync {
                shouldProceedToScheduledSync = false
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                    showingScheduledSync = true
                }
            }
        }) {
            ScheduledSyncShowcaseCard(
                onContinue: {
                    shouldProceedToScheduledSync = true
                    showingSyncShowcaseCard = false
                },
                onDismiss: {
                    showingSyncShowcaseCard = false
                }
            )
        }
        .fullScreenCover(isPresented: $showingNewRemote, onDismiss: { afterConnecting() }) {
            NewRemoteView()
                .environmentObject(rcloneManager)
        }
        .sheet(isPresented: $showingPlans) { PaywallView() }
        .fullScreenCover(isPresented: $showingScheduledSync, onDismiss: {
            UserDefaults.standard.set(true, forKey: "HasSeenWelcomeGuide")
            dismiss()
        }) {
            AddScheduledSyncView(editingSync: nil)
                .environmentObject(rcloneManager)
        }
        #endif
    }

    // MARK: - Connecting and Plans

    /// With a plan the tour goes on to scheduled syncs. Without one it ends here, on the free location,
    /// instead of leading to something that has to be paid for.
    private func afterConnecting() {
        if subscriptionManager.status.isUnlocked {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                showingSyncShowcaseCard = true
            }
        } else if !rcloneManager.remotes.isEmpty {
            UserDefaults.standard.set(true, forKey: "HasSeenWelcomeGuide")
            dismiss()
        }
    }

    private func showPlans() {
        #if os(macOS)
        openWindow(id: "paywall-window")
        #else
        showingPlans = true
        #endif
    }

    // MARK: - Card Content

    // Adaptive values for landscape/portrait
    private var isLandscape: Bool {
        screenSize.width > screenSize.height
    }

    private var cardSpacing: CGFloat {
        isLandscape ? 20 : 40
    }

    private var iconAreaHeight: CGFloat {
        isLandscape ? 140 : 220
    }

    @ViewBuilder
    private func cardContent(for index: Int) -> some View {
        let card = cards[index]

        let glowRingBase: CGFloat = isLandscape ? 80 : 120
        let glowRingStep: CGFloat = isLandscape ? 28 : 40

        VStack(spacing: cardSpacing) {
            // Icon area
            ZStack {
                // Animated glow rings
                ForEach(0..<3, id: \.self) { ring in
                    Circle()
                        .stroke(
                            LinearGradient(
                                colors: [card.gradientStart.opacity(0.5), card.gradientEnd.opacity(0.2)],
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            ),
                            lineWidth: 2
                        )
                        .frame(width: glowRingBase + CGFloat(ring) * glowRingStep, height: glowRingBase + CGFloat(ring) * glowRingStep)
                        .scaleEffect(iconPulse ? 1.1 : 0.9)
                        .opacity(iconPulse ? 0.3 : 0.6)
                        .animation(
                            .easeInOut(duration: 2)
                            .repeatForever(autoreverses: true)
                            .delay(Double(ring) * 0.2),
                            value: iconPulse
                        )
                }

                if index == cards.count - 1 {
                    // Last card - action buttons
                    actionButtons
                } else if card.useAppLogo {
                    // Glow effect - animates with drag progress like features card
                    let glowIntensity = 0.4 + abs(dragProgress) * 0.3
                    let glowRadius = 70 + abs(dragProgress) * 40
                    Circle()
                        .fill(
                            RadialGradient(
                                colors: [
                                    Color(red: 0.4, green: 0.2, blue: 0.8).opacity(glowIntensity),
                                    .clear
                                ],
                                center: .center,
                                startRadius: 20,
                                endRadius: glowRadius
                            )
                        )
                        .frame(width: 180, height: 180)
                        .scaleEffect(iconZoomScale)
                        .opacity(iconZoomOpacity)
                        .animation(.smooth(duration: 0.15), value: dragProgress)
                    // App Logo with zoom effect, rotation, and glass background
                    let logoSize: CGFloat = isLandscape ? 60 : 80
                    let logoPadding: CGFloat = isLandscape ? 18 : 24
                    Image("Logo")
                        .resizable()
                        .aspectRatio(contentMode: .fit)
                        .frame(width: logoSize, height: logoSize)
                        .rotationEffect(.degrees(logoRotation))
                        .padding(logoPadding)
                        .shadow(color: Color(red: 0.4, green: 0.2, blue: 0.8), radius: 30)
                        .scaleEffect((iconPulse ? 1.05 : 0.95) * iconZoomScale * (isIconPressed ? 1.1 : 1.0), anchor: .center)
                        .opacity(iconZoomOpacity)
                        .offset(y: iconZoomOffset)
                        .animation(
                            .easeInOut(duration: 2).repeatForever(autoreverses: true),
                            value: iconPulse
                        )
                        .animation(.smooth(duration: 0.15), value: dragProgress)
                        .animation(.easeInOut(duration: 0.2), value: isIconPressed)
                        .simultaneousGesture(
                            LongPressGesture(minimumDuration: 0.001)
                                .onChanged { _ in
                                    if !isIconPressed {
                                        startWarpBoost()
                                        startLogoSpin()
                                    }
                                }
                                .onEnded { _ in
                                    // LongPressGesture onEnded fires when press is recognized,
                                    // not when finger lifts. Use DragGesture for release detection.
                                }
                        )
                        .simultaneousGesture(
                            DragGesture(minimumDistance: 0)
                                .onEnded { _ in
                                    stopWarpBoost()
                                    stopLogoSpin()
                                }
                        )
                } else if index == 1 {
                    // Powerful Features card - orbiting icons like scheduled sync card
                    let orbitSize: CGFloat = isLandscape ? 100 : 140
                    FeaturesOrbitIconView()
                        .frame(width: orbitSize, height: orbitSize)
                        .scaleEffect(iconZoomScale * (isIconPressed ? 1.1 : 1.0), anchor: .center)
                        .opacity(iconZoomOpacity)
                        .offset(y: iconZoomOffset)
                        .animation(.smooth(duration: 0.15), value: dragProgress)
                        .animation(.easeInOut(duration: 0.2), value: isIconPressed)
                        .gesture(
                            DragGesture(minimumDistance: 0)
                                .onChanged { _ in
                                    if !isIconPressed {
                                        startWarpBoost()
                                    }
                                }
                                .onEnded { _ in
                                    stopWarpBoost()
                                }
                        )
                } else if let icon = card.icon {
                    // SF Symbol Icon with zoom effect and glass background
                    let sfIconSize: CGFloat = isLandscape ? 36 : 50
                    let sfIconPadding: CGFloat = isLandscape ? 22 : 30
                    Image(systemName: icon)
                        .font(.system(size: sfIconSize, weight: .light))
                        .foregroundStyle(
                            LinearGradient(
                                colors: [.white, .white.opacity(0.7)],
                                startPoint: .top,
                                endPoint: .bottom
                            )
                        )
                        .padding(sfIconPadding)
                        .glassEffect(in: .circle)
                        .shadow(color: card.gradientStart, radius: 30)
                        .scaleEffect((iconPulse ? 1.05 : 0.95) * iconZoomScale * (isIconPressed ? 1.1 : 1.0), anchor: .center)
                        .opacity(iconZoomOpacity)
                        .offset(y: iconZoomOffset)
                        .animation(
                            .easeInOut(duration: 2).repeatForever(autoreverses: true),
                            value: iconPulse
                        )
                        .animation(.smooth(duration: 0.15), value: dragProgress)
                        .animation(.easeInOut(duration: 0.2), value: isIconPressed)
                        .gesture(
                            DragGesture(minimumDistance: 0)
                                .onChanged { _ in
                                    if !isIconPressed {
                                        startWarpBoost()
                                    }
                                }
                                .onEnded { _ in
                                    stopWarpBoost()
                                }
                        )
                }
            }
            .frame(maxWidth: .infinity)
            .frame(height: iconAreaHeight)

            // Text content - extra top padding for last card (action buttons need more separation)
            VStack(spacing: 16) {
                SpaceTextView(
                    text: card.title,
                    font: .system(size: 28, weight: .bold, design: .rounded),
                    dragProgress: $dragProgress,
                    navigationDirection: warpDirection
                )
                .foregroundColor(.white)

                // Special feature list for second card, otherwise show subtitle
                if index == 1 {
                    featuresListView
                } else {
                    // Localize the FULL multi-line catalog key first, then
                    // split for per-line flying animation. Looking up each
                    // line alone misses keys like "…\n…" and leaves English.
                    let localizedSubtitle = card.subtitle.isEmpty
                        ? ""
                        : NSLocalizedString(card.subtitle, tableName: "Localizable", bundle: .main, value: card.subtitle, comment: "")
                    VStack(spacing: 4) {
                        ForEach(localizedSubtitle.components(separatedBy: "\n"), id: \.self) { line in
                            SpaceTextView(
                                text: line,
                                // already localized — pass through as verbatim
                                alreadyLocalized: true,
                                font: .body,
                                dragProgress: $dragProgress,
                                navigationDirection: warpDirection
                            )
                            .foregroundColor(.white.opacity(0.8))
                        }
                    }
                }
            }
            .padding(.top, index == cards.count - 1 ? 24 : 0) // Extra spacing for last card after action buttons
        }
    }

    // MARK: - Features List View

    private var featuresListView: some View {
        GeometryReader { geo in
            let centerY = geo.size.height / 2

            VStack(alignment: .leading, spacing: 12) {
                FeatureBulletRow(
                    icon: "folder.fill",
                    iconColor: .blue,
                    text: filesIntegrationText,
                    dragProgress: $dragProgress,
                    containerCenterY: centerY,
                    rowIndex: 0,
                    totalRows: 4,
                    navigationDirection: warpDirection
                )

                FeatureBulletRow(
                    icon: "play.circle.fill",
                    iconColor: .pink,
                    text: "Play videos and music without downloading",
                    dragProgress: $dragProgress,
                    containerCenterY: centerY,
                    rowIndex: 1,
                    totalRows: 4,
                    navigationDirection: warpDirection
                )

                FeatureBulletRow(
                    icon: "photo.fill",
                    iconColor: .green,
                    text: "Look through photos and documents anywhere",
                    dragProgress: $dragProgress,
                    containerCenterY: centerY,
                    rowIndex: 2,
                    totalRows: 4,
                    navigationDirection: warpDirection
                )

                FeatureBulletRow(
                    icon: "clock.arrow.circlepath",
                    iconColor: .orange,
                    text: "Go back to an earlier version of a file",
                    dragProgress: $dragProgress,
                    containerCenterY: centerY,
                    rowIndex: 3,
                    totalRows: 4,
                    navigationDirection: warpDirection
                )
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(maxWidth: .infinity)
        .frame(height: 140) // Fixed height for layout
    }

    private var filesIntegrationText: String {
        #if os(macOS)
        return "Open your cloud files in Finder"
        #else
        return "Open your cloud files in the Files app"
        #endif
    }

    // MARK: - Action Buttons

    private var actionButtons: some View {
        VStack(spacing: 16) {
            SpaceActionButton(
                icon: "plus.circle.fill",
                title: "Connect a Location",
                subtitle: "Dropbox, Google Drive, a NAS and more",
                colors: [.blue, .cyan],
                action: {
                    showingProviderCard = true
                },
                dragProgress: $dragProgress
            )

            // Scheduled syncs belong to a plan, so without one the second button says what plans add instead.
            if subscriptionManager.status.isUnlocked {
                SpaceActionButton(
                    icon: "arrow.triangle.2.circlepath",
                    title: "Scheduled Sync",
                    subtitle: "Automate backups & sync tasks",
                    colors: [.purple, .pink],
                    action: {
                        showingSyncShowcaseCard = true
                    },
                    dragProgress: $dragProgress
                )
            } else {
                SpaceActionButton(
                    icon: "square.stack.3d.up.fill",
                    title: "See Plans",
                    subtitle: "More locations, syncs and backups",
                    colors: [.purple, .pink],
                    action: { showPlans() },
                    dragProgress: $dragProgress
                )
            }
        }
        .frame(maxWidth: 360)
        .padding(.horizontal, 20)
    }

    // MARK: - Page Indicators

    private var pageIndicators: some View {
        HStack(spacing: 12) {
            ForEach(0..<cards.count, id: \.self) { index in
                Capsule()
                    .fill(index == currentPage ? Color.white : Color.white.opacity(0.3))
                    .frame(width: index == currentPage ? 24 : 8, height: 8)
                    .animation(.spring(response: 0.3, dampingFraction: 0.7), value: currentPage)
            }
        }
    }

    // MARK: - Skip Button

    private var skipButton: some View {
        GeometryReader { proxy in
            let isLandscape = proxy.size.width > proxy.size.height
            VStack {
                HStack {
                    Spacer()
                    Button(action: {
                        UserDefaults.standard.set(true, forKey: "HasSeenWelcomeGuide")
                        dismiss()
                    }) {
                        Text(currentPage == cards.count - 1 ? "Done" : "Skip")
                            .font(.subheadline.weight(.semibold))
                            .foregroundColor(.white)
                            .padding(.horizontal, 20)
                            .padding(.vertical, 10)
                            .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    .glassEffect(.regular, in: .capsule)
                    .padding(.trailing, isLandscape ? 32 : 16)
                    .padding(.top, proxy.safeAreaInsets.top + (isLandscape ? 32 : 80))
                }
                Spacer()
            }
        }
    }

    // MARK: - Drag Gesture

    private var dragGesture: some Gesture {
        DragGesture(minimumDistance: 20)
            .onChanged { value in
                // Ignore drag during transitions
                guard !isTransitioning else { return }

                dragOffset = value.translation.width

                // Calculate drag progress for letter animation (-1 to 1)
                let maxDrag: CGFloat = 200
                dragProgress = max(-1, min(1, value.translation.width / maxDrag))

                // Set warp direction immediately for correct trail direction
                warpDirection = value.translation.width > 0 ? 1 : -1

                // Calculate warp speed based on distance - gradual scaling for smooth trail growth
                // StarFieldView handles smoothing, but we provide gradual target values
                let distance = abs(value.translation.width)
                // Scale warp speed proportionally to drag distance (0 to 1)
                // Using wider range (150) for more gradual trail growth across full swipe
                warpSpeed = min(1.0, distance / 150)
            }
            .onEnded { value in
                let threshold: CGFloat = 80
                let velocity = value.velocity.width

                // Determine if we should change pages
                let shouldGoBack = (value.translation.width > threshold || velocity > 500) && currentPage > 0
                let shouldGoForward = (value.translation.width < -threshold || velocity < -500) && currentPage < cards.count - 1

                if shouldGoBack || shouldGoForward {
                    // Start warp interlude transition
                    isTransitioning = true
                    warpSpeed = 1.0
                    isHoldWarp = true  // Enable full star animation during warp

                    // Fade out current card
                    withAnimation(.easeOut(duration: 0.15)) {
                        cardOpacity = 0
                        dragOffset = 0
                        dragProgress = 0
                    }

                    // After fade out, show warp for 0.5 seconds then change page
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
                        // Change page instantly (no animation) while card is invisible
                        if shouldGoBack {
                            currentPage -= 1
                        } else {
                            currentPage += 1
                        }
                    }

                    // After warp interlude (0.5s from fade out complete), fade in new card
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.65) {
                        warpSpeed = 0
                        isHoldWarp = false

                        withAnimation(.easeIn(duration: 0.2)) {
                            cardOpacity = 1
                        }

                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
                            isTransitioning = false
                        }
                    }
                } else {
                    // No page change - just reset
                    withAnimation(.spring(response: 0.4, dampingFraction: 0.75)) {
                        dragOffset = 0
                        dragProgress = 0
                    }
                    warpSpeed = 0
                }
            }
    }

    // MARK: - Navigation Helpers

    private func navigateToPreviousPage() {
        guard currentPage > 0, !isTransitioning else { return }

        // Start warp interlude transition
        warpDirection = 1
        warpSpeed = 1.0
        isTransitioning = true
        isHoldWarp = true  // Enable full star animation during warp

        // Fade out current card
        withAnimation(.easeOut(duration: 0.15)) {
            cardOpacity = 0
        }

        // After fade out, change page while card is invisible
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
            currentPage -= 1
        }

        // After warp interlude (0.5s from fade out complete), fade in new card
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.65) {
            warpSpeed = 0
            isHoldWarp = false

            withAnimation(.easeIn(duration: 0.2)) {
                cardOpacity = 1
            }

            DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
                isTransitioning = false
            }
        }
    }

    private func navigateToNextPage() {
        guard currentPage < cards.count - 1, !isTransitioning else { return }

        // Start warp interlude transition
        warpDirection = -1
        warpSpeed = 1.0
        isTransitioning = true
        isHoldWarp = true  // Enable full star animation during warp

        // Fade out current card
        withAnimation(.easeOut(duration: 0.15)) {
            cardOpacity = 0
        }

        // After fade out, change page while card is invisible
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
            currentPage += 1
        }

        // After warp interlude (0.5s from fade out complete), fade in new card
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.65) {
            warpSpeed = 0
            isHoldWarp = false

            withAnimation(.easeIn(duration: 0.2)) {
                cardOpacity = 1
            }

            DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
                isTransitioning = false
            }
        }
    }

    private func startWarpBoost() {
        // Start warp speed boost while holding icon
        isIconPressed = true
        isHoldWarp = true  // Enable hyperdrive animation mode
        // Set warpSpeed directly - the timer handles smooth animation
        // Using withAnimation here causes conflicts with the 60fps Canvas updates
        warpSpeed = 0.8
    }

    private func stopWarpBoost() {
        // Stop warp speed boost when releasing icon
        isIconPressed = false
        isHoldWarp = false  // Disable hyperdrive animation mode
        // Set warpSpeed directly - the timer handles smooth animation
        warpSpeed = 0
    }

    private func startLogoSpin() {
        isLogoSpinning = true
        logoSpinTimer?.invalidate()
        logoSpinTimer = Timer.scheduledTimer(withTimeInterval: 1/30, repeats: true) { _ in
            logoRotation += 6  // 6 degrees per frame = 180 degrees per second
        }
    }

    private func stopLogoSpin() {
        isLogoSpinning = false
        logoSpinTimer?.invalidate()
        logoSpinTimer = nil

        // Coast to nearest 0° or 180° ALWAYS continuing clockwise
        let normalizedRotation = logoRotation.truncatingRemainder(dividingBy: 180)

        // Find the NEXT 0° or 180° in clockwise direction (always increasing)
        // normalizedRotation is 0-180, find how much more to reach next 180° boundary
        let remainingToNext180 = 180 - normalizedRotation
        let finalTarget = logoRotation + remainingToNext180

        withAnimation(.easeOut(duration: 0.5)) {
            logoRotation = finalTarget
        }
    }

    // MARK: - Navigation Arrow (macOS)

    enum NavigationDirection {
        case left, right
    }

    @ViewBuilder
    private func navigationArrow(direction: NavigationDirection) -> some View {
        Button(action: {
            if direction == .left {
                navigateToPreviousPage()
            } else {
                navigateToNextPage()
            }
        }) {
            Image(systemName: direction == .left ? "chevron.left" : "chevron.right")
                .font(.system(size: 14, weight: .semibold))
                .foregroundColor(.white.opacity(0.9))
                .frame(width: 36, height: 36)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .glassEffect(.regular, in: .circle)
    }
}

// MARK: - Space Action Button

struct SpaceActionButton: View {
    let icon: String
    let title: String
    let subtitle: String
    let colors: [Color]
    let action: () -> Void
    @Binding var dragProgress: CGFloat  // -1 to 1 based on drag

    @State private var isPressed = false
    @State private var isHovered = false
    @State private var iconHoverOffset: CGFloat = 0
    @State private var iconRotation: Double = 0

    // Z-depth based on drag - same logic as SpaceTextView
    private var zPosition: CGFloat {
        if abs(dragProgress) < 0.03 {
            return 1.0  // At rest
        } else if dragProgress < 0 {
            // Swiping forward: fly PAST viewer (get larger)
            return 1.0 + abs(dragProgress) * 1.5
        } else {
            // Swiping back: fly BACK to distance (get smaller)
            return max(0.4, 1.0 - dragProgress * 1.0)
        }
    }

    private var scale: CGFloat {
        let baseScale = isPressed ? 0.96 : 1.0
        if zPosition <= 0.4 {
            return 0.4 * baseScale
        } else if zPosition < 1.0 {
            return zPosition * baseScale
        } else {
            return min(zPosition, 2.0) * baseScale
        }
    }

    private var opacity: CGFloat {
        if zPosition < 0.5 {
            return (zPosition - 0.3) / 0.2
        } else if zPosition > 1.5 {
            return max(0.0, 1.0 - (zPosition - 1.5) / 0.4)
        } else {
            return 1.0
        }
    }

    private var yOffset: CGFloat {
        if dragProgress < 0 {
            // Flying forward past viewer - buttons spread upward
            return abs(dragProgress) * -60.0
        } else if dragProgress > 0 {
            // Flying back - buttons come from above
            return dragProgress * 40.0
        }
        return 0.0
    }

    var body: some View {
        Button(action: {
            withAnimation(.spring(response: 0.2, dampingFraction: 0.6)) {
                isPressed = true
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
                isPressed = false
                action()
            }
        }) {
            HStack(spacing: 16) {
                // Icon with glow
                ZStack {
                    Circle()
                        .fill(
                            LinearGradient(
                                colors: colors,
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            )
                        )
                        .frame(width: 50, height: 50)
                        .shadow(color: colors[0].opacity(0.5), radius: isHovered ? 15 : 8)

                    Image(systemName: icon)
                        .font(.system(size: 22, weight: .semibold))
                        .foregroundColor(.white)
                        .offset(y: icon == "plus.circle.fill" ? iconHoverOffset : 0)
                        .rotationEffect(.degrees(icon == "arrow.triangle.2.circlepath" ? iconRotation : 0))
                }

                VStack(alignment: .leading, spacing: 2) {
                    // title/subtitle are English catalog keys held as String.
                    Text(verbatim: NSLocalizedString(title, tableName: "Localizable", bundle: .main, value: title, comment: ""))
                        .font(.headline)
                        .foregroundStyle(.primary)

                    Text(verbatim: NSLocalizedString(subtitle, tableName: "Localizable", bundle: .main, value: subtitle, comment: ""))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Spacer()

                Image(systemName: "chevron.right")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(.tertiary)
                    .offset(x: isHovered ? 3 : 0)
                    .animation(.easeInOut(duration: 0.2), value: isHovered)
            }
            .padding(16)
            .glassEffect()
        }
        .buttonStyle(.plain)
        .scaleEffect(scale)
        .opacity(opacity)
        .offset(y: yOffset)
        .animation(.smooth(duration: 0.15), value: dragProgress)
        .onHover { hovering in
            withAnimation(.easeInOut(duration: 0.2)) {
                isHovered = hovering
            }
        }
        .onAppear {
            // Subtle hover animation for plus icon
            if icon == "plus.circle.fill" {
                withAnimation(.easeInOut(duration: 1.5).repeatForever(autoreverses: true)) {
                    iconHoverOffset = -4
                }
            }
            // Smooth rotation for sync icon
            if icon == "arrow.triangle.2.circlepath" {
                withAnimation(.linear(duration: 8).repeatForever(autoreverses: false)) {
                    iconRotation = 360
                }
            }
        }
    }
}

// MARK: - Flying Provider Icon

struct FlyingProvider: Identifiable {
    let id = UUID()
    let provider: String
    var z: CGFloat           // Depth (1.0 = far, 0.0 = close)
    var spiralAngle: CGFloat // Angle in spiral
    var spiralSpeed: CGFloat // How fast it spirals
    var baseSize: CGFloat
}

// MARK: - Provider Showcase Card

struct ProviderShowcaseCard: View {
    let onContinue: () -> Void
    let onDismiss: () -> Void

    @State private var flyingProviders: [FlyingProvider] = []
    @State private var time: Double = 0

    let providers = ["dropbox", "drive", "onedrive", "s3", "b2", "pcloud", "mega", "box", "sftp", "webdav", "nextcloud", "azureblob"]
    let timer = Timer.publish(every: 1/30, on: .main, in: .common).autoconnect() // 30fps for smoother animation

    var body: some View {
        GeometryReader { geometry in
            ZStack {
                // Space background
                LinearGradient(
                    colors: [
                        Color(red: 0.15, green: 0.05, blue: 0.35),
                        Color(red: 0.05, green: 0.02, blue: 0.15)
                    ],
                    startPoint: .top,
                    endPoint: .bottom
                )
                .ignoresSafeArea()

                // Star field - gentle movement matching welcome view
                StarFieldView(
                    warpSpeed: .constant(0.015),
                    starCount: 100
                )
                .ignoresSafeArea()

                // Flying provider icons (zooming past viewer with subtle arc)
                Canvas { context, size in
                    let centerX = size.width / 2
                    let centerY = size.height * 0.4

                    for provider in flyingProviders {
                        // Perspective projection
                        let effectiveZ = max(0.05, provider.z)
                        let perspectiveScale = 1.0 / effectiveZ

                        // Start further out from center with more spacing
                        let baseRadius: CGFloat = 120  // Much larger base radius for better spacing
                        let spiralRadius: CGFloat = baseRadius + (1.0 - provider.z) * 60  // Gradual expansion
                        let dx = cos(provider.spiralAngle) * spiralRadius
                        let dy = sin(provider.spiralAngle) * spiralRadius * 0.5 // Slightly elliptical

                        let screenX = centerX + dx * perspectiveScale * 0.35
                        let screenY = centerY + dy * perspectiveScale * 0.35

                        // Skip if off screen
                        guard screenX > -50 && screenX < size.width + 50 &&
                              screenY > -50 && screenY < size.height + 50 else { continue }

                        // Size increases as provider gets closer
                        let iconSize = provider.baseSize * perspectiveScale * 0.45
                        let clampedSize = min(max(iconSize, 8), 70)

                        // Opacity based on depth - fade in from far, fade out when very close
                        let depthOpacity: CGFloat
                        if provider.z > 0.7 {
                            depthOpacity = (1.0 - provider.z) / 0.3 // Fade in
                        } else if provider.z < 0.15 {
                            depthOpacity = provider.z / 0.15 // Fade out
                        } else {
                            depthOpacity = 1.0
                        }

                        // Draw provider icon as resolved image
                        if let resolved = context.resolveSymbol(id: provider.provider) {
                            let rect = CGRect(
                                x: screenX - clampedSize / 2,
                                y: screenY - clampedSize / 2,
                                width: clampedSize,
                                height: clampedSize
                            )
                            context.opacity = depthOpacity * 0.85
                            context.draw(resolved, in: rect)
                        }
                    }
                } symbols: {
                    ForEach(providers, id: \.self) { provider in
                        ProviderIcon(providerType: provider, size: 40)
                            .tag(provider)
                    }
                }
                .drawingGroup() // GPU-accelerated rendering for smoother animation
                .ignoresSafeArea()

                // Top bar with close (left) and continue button (right)
                VStack {
                    HStack {
                        // Close button (top left)
                        Button(action: onDismiss) {
                            Image(systemName: "xmark")
                                .font(.system(size: 14, weight: .semibold))
                                .foregroundColor(.white.opacity(0.6))
                                .padding(10)
                                .background(Circle().fill(Color.white.opacity(0.1)))
                        }
                        .buttonStyle(.plain)
                        .padding(.leading, 16)

                        Spacer()

                        // Continue button (top right)
                        Button(action: onContinue) {
                            HStack {
                                Text("Add Remote")
                                    .font(.headline)
                                Image(systemName: "arrow.right")
                            }
                            .foregroundColor(.white)
                            .padding(.horizontal, 20)
                            .padding(.vertical, 10)
                            .background(
                                Capsule()
                                    .fill(
                                        LinearGradient(
                                            colors: [.blue, .cyan],
                                            startPoint: .leading,
                                            endPoint: .trailing
                                        )
                                    )
                            )
                            .glassEffect()
                        }
                        .buttonStyle(.plain)
                        .padding(.trailing, 16)
                    }
                    .padding(.top, 16)
                    Spacer()
                }

                // Content
                VStack(spacing: 24) {
                    Spacer()

                    // Central icon with count badge
                    ZStack {
                        // Glow effect
                        Circle()
                            .fill(
                                RadialGradient(
                                    colors: [.blue.opacity(0.4), .clear],
                                    center: .center,
                                    startRadius: 20,
                                    endRadius: 70
                                )
                            )
                            .frame(width: 140, height: 140)

                        // Main icon
                        Image(systemName: "cloud.fill")
                            .font(.system(size: 44, weight: .light))
                            .foregroundStyle(
                                LinearGradient(
                                    colors: [.white, .white.opacity(0.7)],
                                    startPoint: .top,
                                    endPoint: .bottom
                                )
                            )
                            .padding(26)
                            .glassEffect(in: .circle)

                        // Count badge
                        Text("62+")
                            .font(.system(size: 16, weight: .bold, design: .rounded))
                            .foregroundColor(.white)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .background(
                                Capsule()
                                    .fill(
                                        LinearGradient(
                                            colors: [.blue, .cyan],
                                            startPoint: .leading,
                                            endPoint: .trailing
                                        )
                                    )
                            )
                            .offset(x: 40, y: -40)
                    }
                    .onTapGesture {
                        onContinue()
                    }

                    Text("Universal Cloud Access")
                        .font(.system(size: 28, weight: .bold, design: .rounded))
                        .foregroundColor(.white)

                    VStack(alignment: .leading, spacing: 12) {
                        HStack(spacing: 12) {
                            Image(systemName: "checkmark.circle.fill")
                                .foregroundColor(.green)
                                .frame(width: 24, alignment: .center)
                            Text("Google Drive, Dropbox, OneDrive")
                                .font(.body)
                        }
                        .foregroundColor(.white.opacity(0.9))

                        HStack(spacing: 12) {
                            Image(systemName: "checkmark.circle.fill")
                                .foregroundColor(.cyan)
                                .frame(width: 24, alignment: .center)
                            Text("Backblaze B2, Box, pCloud, MEGA")
                                .font(.body)
                        }
                        .foregroundColor(.white.opacity(0.9))

                        HStack(spacing: 12) {
                            Image(systemName: "checkmark.circle.fill")
                                .foregroundColor(.blue)
                                .frame(width: 24, alignment: .center)
                            Text("S3, Azure, SFTP, WebDAV & more")
                                .font(.body)
                        }
                        .foregroundColor(.white.opacity(0.9))
                    }
                    .frame(maxWidth: .infinity, alignment: .center)

                    Spacer()
                }
                .padding()
            }
            .onAppear {
                initializeFlyingProviders()
            }
        }
        .onReceive(timer) { _ in
            updateFlyingProviders()
        }
    }

    private func initializeFlyingProviders() {
        flyingProviders = providers.enumerated().map { index, provider in
            // Evenly distribute around the circle with small random offset
            let baseAngle = CGFloat(index) * (.pi * 2 / CGFloat(providers.count))
            let angleOffset = CGFloat.random(in: -0.15...0.15)
            // Stagger depths so they don't all appear at once
            let staggeredZ = 0.3 + CGFloat(index % 4) * 0.15 + CGFloat.random(in: 0...0.1)

            return FlyingProvider(
                provider: provider,
                z: min(staggeredZ, 0.95),  // Staggered starting depths
                spiralAngle: baseAngle + angleOffset,
                spiralSpeed: CGFloat.random(in: 0.003...0.006),  // Slightly faster for visible movement
                baseSize: CGFloat.random(in: 30...45)
            )
        }
    }

    private func updateFlyingProviders() {
        for i in flyingProviders.indices {
            // Move closer (decrease z) - adjusted for 30fps
            flyingProviders[i].z -= 0.003

            // Rotate in spiral - adjusted for 30fps
            flyingProviders[i].spiralAngle += flyingProviders[i].spiralSpeed * 2

            // Reset when too close
            if flyingProviders[i].z < 0.08 {
                flyingProviders[i].z = CGFloat.random(in: 0.85...0.95)
                flyingProviders[i].spiralAngle = CGFloat.random(in: 0...(.pi * 2))
                flyingProviders[i].spiralSpeed = CGFloat.random(in: 0.003...0.006)
            }
        }
    }
}

// MARK: - Scheduled Sync Showcase Card

struct ScheduledSyncShowcaseCard: View {
    let onContinue: () -> Void
    let onDismiss: () -> Void

    var body: some View {
        GeometryReader { geometry in
            ZStack {
                // Space background
                LinearGradient(
                    colors: [
                        Color(red: 0.25, green: 0.05, blue: 0.35),
                        Color(red: 0.1, green: 0.02, blue: 0.2)
                    ],
                    startPoint: .top,
                    endPoint: .bottom
                )
                .ignoresSafeArea()

                // Star field - gentle movement matching welcome view
                StarFieldView(
                    warpSpeed: .constant(0.015),
                    starCount: 80
                )
                .ignoresSafeArea()

                // Top bar with close (left) and continue button (right)
                VStack {
                    HStack {
                        // Close button (top left)
                        Button(action: onDismiss) {
                            Image(systemName: "xmark")
                                .font(.system(size: 14, weight: .semibold))
                                .foregroundColor(.white.opacity(0.6))
                                .padding(10)
                                .background(Circle().fill(Color.white.opacity(0.1)))
                        }
                        .buttonStyle(.plain)
                        .padding(.leading, 16)

                        Spacer()

                        // Continue button (top right)
                        Button(action: onContinue) {
                            HStack {
                                Text("Create Sync")
                                    .font(.headline)
                                Image(systemName: "arrow.right")
                            }
                            .foregroundColor(.white)
                            .padding(.horizontal, 20)
                            .padding(.vertical, 10)
                            .background(
                                Capsule()
                                    .fill(
                                        LinearGradient(
                                            colors: [.purple, .pink],
                                            startPoint: .leading,
                                            endPoint: .trailing
                                        )
                                    )
                            )
                            .glassEffect()
                        }
                        .buttonStyle(.plain)
                        .padding(.trailing, 16)
                    }
                    .padding(.top, 16)
                    Spacer()
                }

                // Content
                VStack(spacing: 24) {
                    Spacer()

                    // Animated sync icon with orbiting media icons
                    SyncOrbitIconView()
                        .frame(width: 120, height: 120)
                        .onTapGesture {
                            onContinue()
                        }

                    Text("Scheduled Sync")
                        .font(.system(size: 28, weight: .bold, design: .rounded))
                        .foregroundColor(.white)

                    VStack(alignment: .leading, spacing: 12) {
                        HStack(spacing: 12) {
                            Image(systemName: "arrow.triangle.2.circlepath")
                                .foregroundColor(.purple)
                                .frame(width: 24, alignment: .center)
                            Text("Sync any two locations automatically")
                                .font(.body)
                        }
                        .foregroundColor(.white.opacity(0.9))

                        HStack(spacing: 12) {
                            Image(systemName: "photo.stack.fill")
                                .foregroundColor(.pink)
                                .frame(width: 24, alignment: .center)
                            Text("Back up your Photos Library")
                                .font(.body)
                        }
                        .foregroundColor(.white.opacity(0.9))

                        HStack(spacing: 12) {
                            Image(systemName: "clock.arrow.circlepath")
                                .foregroundColor(.cyan)
                                .frame(width: 24, alignment: .center)
                            Text("Schedule or trigger via Shortcuts")
                                .font(.body)
                        }
                        .foregroundColor(.white.opacity(0.9))
                    }
                    .frame(maxWidth: .infinity, alignment: .center)

                    Spacer()
                }
                .padding()
            }
        }
    }
}

// MARK: - Sync Orbit Icon View (for showcase card)

struct SyncOrbitIconView: View {
    @State private var rotation: Double = 0
    let timer = Timer.publish(every: 1/60, on: .main, in: .common).autoconnect()

    var body: some View {
        ZStack {
            // Glow effect
            Circle()
                .fill(
                    RadialGradient(
                        colors: [.purple.opacity(0.4), .clear],
                        center: .center,
                        startRadius: 20,
                        endRadius: 70
                    )
                )
                .frame(width: 140, height: 140)

            // Center sync icon - spinning clockwise
            Image(systemName: "arrow.triangle.2.circlepath")
                .font(.system(size: 40, weight: .semibold))
                .foregroundColor(.white)
                .rotationEffect(.degrees(rotation))

            // Orbiting icons
            ForEach(orbitingIcons.indices, id: \.self) { index in
                let icon = orbitingIcons[index]
                let angle = rotation * icon.speed + icon.offset
                let x = cos(angle * .pi / 180) * icon.radius
                let y = sin(angle * .pi / 180) * icon.radius

                Image(systemName: icon.symbol)
                    .font(.system(size: icon.size, weight: .medium))
                    .foregroundColor(icon.color)
                    .offset(x: x, y: y)
            }
        }
        .onReceive(timer) { _ in
            rotation += 0.5  // Clockwise rotation
        }
    }

    private let orbitingIcons: [(symbol: String, size: CGFloat, radius: CGFloat, speed: Double, offset: Double, color: Color)] = [
        ("photo.stack.fill", 18, 50, 0.8, 0, .pink),
        ("doc.fill", 16, 50, 0.8, 120, .cyan),
        ("video.fill", 16, 50, 0.8, 240, .orange),
        ("music.note", 14, 65, 0.6, 60, .green),
        ("folder.fill", 14, 65, 0.6, 180, .yellow),
        ("externaldrive.fill", 14, 65, 0.6, 300, .blue),
    ]
}

// MARK: - Features Orbit Icon View (for Powerful Features card)

struct FeaturesOrbitIconView: View {
    @State private var rotation: Double = 0
    let timer = Timer.publish(every: 1/60, on: .main, in: .common).autoconnect()

    var body: some View {
        ZStack {
            // Glow effect
            Circle()
                .fill(
                    RadialGradient(
                        colors: [.cyan.opacity(0.4), .clear],
                        center: .center,
                        startRadius: 20,
                        endRadius: 70
                    )
                )
                .frame(width: 140, height: 140)

            // Center sparkles icon
            Image(systemName: "sparkles")
                .font(.system(size: 40, weight: .semibold))
                .foregroundColor(.white)

            // Orbiting icons - inner orbit
            ForEach(innerOrbitIcons.indices, id: \.self) { index in
                let icon = innerOrbitIcons[index]
                let angle = rotation * icon.speed + icon.offset
                let x = cos(angle * .pi / 180) * icon.radius
                let y = sin(angle * .pi / 180) * icon.radius

                Image(systemName: icon.symbol)
                    .font(.system(size: icon.size, weight: .medium))
                    .foregroundColor(icon.color)
                    .offset(x: x, y: y)
            }

            // Orbiting icons - outer orbit (same direction, slower speed)
            ForEach(outerOrbitIcons.indices, id: \.self) { index in
                let icon = outerOrbitIcons[index]
                let angle = rotation * icon.speed + icon.offset
                let x = cos(angle * .pi / 180) * icon.radius
                let y = sin(angle * .pi / 180) * icon.radius

                Image(systemName: icon.symbol)
                    .font(.system(size: icon.size, weight: .medium))
                    .foregroundColor(icon.color)
                    .offset(x: x, y: y)
            }
        }
        .onReceive(timer) { _ in
            rotation += 0.5  // Clockwise rotation
        }
    }

    // Inner orbit - core features (faster rotation)
    private let innerOrbitIcons: [(symbol: String, size: CGFloat, radius: CGFloat, speed: Double, offset: Double, color: Color)] = [
        ("folder.fill", 16, 45, 1.0, 0, .blue),
        ("play.fill", 14, 45, 1.0, 90, .pink),
        ("doc.text.fill", 14, 45, 1.0, 180, .green),
        ("clock.arrow.circlepath", 14, 45, 1.0, 270, .orange),
    ]

    // Outer orbit - additional features (slower rotation)
    private let outerOrbitIcons: [(symbol: String, size: CGFloat, radius: CGFloat, speed: Double, offset: Double, color: Color)] = [
        ("photo.fill", 12, 62, 0.5, 45, .yellow),
        ("waveform", 12, 62, 0.5, 135, .purple),
        ("lock.fill", 12, 62, 0.5, 225, .cyan),
        ("square.and.arrow.up", 12, 62, 0.5, 315, .mint),
    ]
}

// MARK: - Binary Star Icon View (Sync + Photos + Document + Video + Music)

struct BinaryStarIconView: View {
    @State private var rotation: Double = 0
    let timer = Timer.publish(every: 1/60, on: .main, in: .common).autoconnect()

    // Icon configuration: (symbol, size, orbit radius, orbit speed multiplier, initial angle offset)
    let icons: [(symbol: String, size: CGFloat, radius: CGFloat, speed: Double, offset: Double)] = [
        ("arrow.triangle.2.circlepath", 16, 0, 1.0, 0),           // Sync at center
        ("photo.stack.fill", 12, 14, 1.2, 0),                      // Photos - inner orbit
        ("doc.fill", 10, 14, 1.2, 180),                            // Document - opposite
        ("video.fill", 9, 20, 0.8, 90),                            // Video - outer orbit
        ("music.note", 9, 20, 0.8, 270),                           // Music - opposite outer
    ]

    var body: some View {
        ZStack {
            // Sync icon at center - spinning clockwise
            Image(systemName: "arrow.triangle.2.circlepath")
                .font(.system(size: 18, weight: .semibold))
                .foregroundColor(.white)
                .rotationEffect(.degrees(rotation * 0.5))

            // Orbiting icons - clockwise
            ForEach(1..<icons.count, id: \.self) { index in
                let icon = icons[index]
                let angle = rotation * icon.speed + icon.offset
                let x = cos(angle * .pi / 180) * icon.radius
                let y = sin(angle * .pi / 180) * icon.radius

                Image(systemName: icon.symbol)
                    .font(.system(size: icon.size, weight: .medium))
                    .foregroundColor(.white.opacity(0.9))
                    .offset(x: x, y: y)
            }
        }
        .frame(width: 50, height: 50)
        .onReceive(timer) { _ in
            rotation += 0.8 // Smooth, clockwise rotation
        }
    }
}

// MARK: - Space Action Button With Custom Icon

struct SpaceActionButtonWithCustomIcon<IconContent: View>: View {
    let title: String
    let subtitle: String
    let colors: [Color]
    @ViewBuilder let iconContent: () -> IconContent
    let action: () -> Void

    @State private var isPressed = false
    @State private var isHovered = false

    var body: some View {
        Button(action: {
            withAnimation(.spring(response: 0.2, dampingFraction: 0.6)) {
                isPressed = true
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
                isPressed = false
                action()
            }
        }) {
            HStack(spacing: 16) {
                // Custom icon with glow
                ZStack {
                    Circle()
                        .fill(
                            LinearGradient(
                                colors: colors,
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            )
                        )
                        .frame(width: 50, height: 50)
                        .shadow(color: colors[0].opacity(0.5), radius: isHovered ? 15 : 8)

                    iconContent()
                }

                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: NSLocalizedString(title, tableName: "Localizable", bundle: .main, value: title, comment: ""))
                        .font(.headline)
                        .foregroundStyle(.primary)

                    Text(verbatim: NSLocalizedString(subtitle, tableName: "Localizable", bundle: .main, value: subtitle, comment: ""))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Spacer()

                Image(systemName: "chevron.right")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(.tertiary)
                    .offset(x: isHovered ? 3 : 0)
                    .animation(.easeInOut(duration: 0.2), value: isHovered)
            }
            .padding(16)
            .glassEffect()
        }
        .buttonStyle(.plain)
        .scaleEffect(isPressed ? 0.96 : 1.0)
        .onHover { hovering in
            withAnimation(.easeInOut(duration: 0.2)) {
                isHovered = hovering
            }
        }
    }
}

#Preview {
    WelcomeView()
}
