//
//  PaywallFeatureArt.swift
//  Enter Space
//
//  The plans screen's drawn feature pictures. They are views, not images, so
//  their words follow the app's language and nothing is cut off at any width.
//

import SwiftUI

private extension View {
    /// The night sky behind a drawn picture.
    func paywallNight() -> some View {
        frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(LinearGradient(colors: [Color(red: 0.043, green: 0.071, blue: 0.216), Color(red: 0.020, green: 0.024, blue: 0.059)],
                                       startPoint: .top, endPoint: .bottom))
    }

    /// Text in a picture: it keeps its size, as it would in an image.
    func paywallText(_ size: CGFloat, _ weight: Font.Weight = .regular) -> some View {
        font(.system(size: size, weight: weight)).lineLimit(1).minimumScaleFactor(0.6)
    }
}

private let paywallBlue = Color(red: 0.169, green: 0.357, blue: 1.000)
private let paywallInk = Color(red: 0.063, green: 0.078, blue: 0.157)
private let paywallPaper = Color(red: 0.957, green: 0.961, blue: 0.980)

/// Clouds as locations in Files, or in Finder on a Mac.
struct PaywallFilesArt: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Group {
                #if os(macOS)
                Text(verbatim: "Finder")
                #else
                Text("Files")
                #endif
            }
            .paywallText(17, .bold)
            row(Text("Work drive"), service: "OneDrive", color: paywallBlue)
            row(Text("Family photos"), service: "Google Drive", color: Color(red: 0.094, green: 0.651, blue: 0.420))
            row(Text("Archive"), service: "Backblaze B2", color: Color(red: 0.878, green: 0.247, blue: 0.369))
        }
        .foregroundStyle(paywallInk)
        .padding(12)
        .frame(maxWidth: 340)
        .background(paywallPaper, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .padding(.horizontal, 16)
        .paywallNight()
    }

    private func row(_ name: Text, service: String, color: Color) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "cloud.fill").font(.system(size: 13)).foregroundStyle(.white)
                .frame(width: 28, height: 28).background(color, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
            VStack(alignment: .leading, spacing: 0) {
                name.paywallText(13, .semibold)
                Text(verbatim: service).paywallText(11).opacity(0.65)
            }
            Spacer(minLength: 4)
            Image(systemName: "checkmark.circle.fill").font(.system(size: 17)).foregroundStyle(paywallBlue)
        }
        .padding(.horizontal, 8).padding(.vertical, 5)
        .background(.white, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }
}

/// Two clouds kept in step on a schedule. It fits a half-width card.
struct PaywallSyncArt: View {
    var body: some View {
        VStack(spacing: 8) {
            arrow("arrow.right")
            HStack(spacing: 16) {
                cloud.foregroundStyle(.white)
                cloud.foregroundStyle(Color(red: 0.808, green: 0.867, blue: 1.000))
            }
            arrow("arrow.left")
            Text("Every night").paywallText(12, .semibold).foregroundStyle(.white)
                .padding(.horizontal, 12).padding(.vertical, 5).background(.white.opacity(0.22), in: Capsule())
        }
        .padding(.horizontal, 14)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(LinearGradient(colors: [Color(red: 0.220, green: 0.392, blue: 1.000), Color(red: 0.412, green: 0.227, blue: 1.000)],
                                   startPoint: .topLeading, endPoint: .bottomTrailing))
    }

    private var cloud: some View {
        Image(systemName: "cloud.fill").resizable().scaledToFit().frame(maxWidth: 66, maxHeight: 46)
    }

    private func arrow(_ name: String) -> some View {
        Image(systemName: name).font(.system(size: 22, weight: .semibold)).foregroundStyle(.white)
    }
}

/// Earlier versions of a picture stacked behind the current one.
struct PaywallVersionsArt: View {
    private var twoDaysAgo: String {
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .full
        return formatter.localizedString(from: DateComponents(day: -2))
    }

    var body: some View {
        ZStack {
            earlier(inset: 36, lift: -18)
            earlier(inset: 18, lift: -9)
            Color.clear
                .overlay { Image("Paywall-sea-stack").resizable().scaledToFill() }
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                .overlay { RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(.white, lineWidth: 2) }
                .overlay(alignment: .bottom) {
                    Text(verbatim: twoDaysAgo).paywallText(12, .semibold).foregroundStyle(.white)
                        .padding(.horizontal, 10).padding(.vertical, 4).background(paywallBlue, in: Capsule())
                        .padding(8)
                }
        }
        .frame(maxWidth: 240)
        .frame(height: 112)
        .padding(.horizontal, 14)
        .padding(.top, 18)
        .paywallNight()
    }

    private func earlier(inset: CGFloat, lift: CGFloat) -> some View {
        RoundedRectangle(cornerRadius: 12, style: .continuous)
            .fill(.white.opacity(0.45))
            .padding(.horizontal, inset / 2)
            .offset(y: lift)
    }
}

/// Space Inspector: folders by size, each with its share of the total.
struct PaywallSpaceArt: View {
    var body: some View {
        VStack(spacing: 9) {
            row(Text("Movies"), bytes: 760_000_000_000, share: 0.62, color: Color(red: 0.949, green: 0.247, blue: 0.263))
            row(Text("Photos"), bytes: 324_000_000_000, share: 0.26, color: paywallBlue)
            row(Text("TV Shows"), bytes: 147_000_000_000, share: 0.12, color: paywallBlue)
        }
        .foregroundStyle(paywallInk)
        .padding(14)
        .frame(maxWidth: 340)
        .background(.white, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .padding(.horizontal, 16)
        .paywallNight()
    }

    private func row(_ name: Text, bytes: Int64, share: Double, color: Color) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "folder.fill").font(.system(size: 18)).foregroundStyle(paywallBlue).frame(width: 24)
            VStack(alignment: .leading, spacing: 3) {
                HStack {
                    name.paywallText(13, .semibold)
                    Spacer(minLength: 8)
                    Text(verbatim: bytes.formatted(.byteCount(style: .file))).paywallText(12).opacity(0.65)
                }
                Capsule().fill(paywallInk.opacity(0.1)).frame(height: 5)
                    .overlay(alignment: .leading) {
                        GeometryReader { bar in Capsule().fill(color).frame(width: bar.size.width * share) }
                    }
                Text(verbatim: share.formatted(.percent)).paywallText(10).opacity(0.65)
            }
        }
    }
}
