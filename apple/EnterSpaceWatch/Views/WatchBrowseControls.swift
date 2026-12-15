//
//  WatchBrowseControls.swift
//  EnterSpaceWatch
//
//  Shared "view options" surface for the folder browsers (flat + structured).
//
//  WHY THIS EXISTS: watchOS renders the system back chevron at
//  `.topBarLeading`. Any custom `ToolbarItem(placement: .topBarLeading)`
//  REPLACES that chevron — so the old layout/filter/flatten buttons on the
//  leading edge silently ate the back button the moment you drilled into a
//  folder, leaving no way back to the main menu (only the non-obvious
//  left-edge swipe). watchOS also reliably shows just ~one control per bar
//  edge, which is why the controls were split across edges in the first place.
//
//  THE FIX: the leading edge is left ENTIRELY to the system back button. All
//  browse controls collapse into ONE trailing button (never conflicts with
//  back) that opens this overlay, plus a press-and-hold shortcut on the
//  content. The overlay is a plain SwiftUI overlay driven by a Bool — NOT a
//  `contextMenu` (deprecated/limited on watchOS) and NOT a sheet (which would
//  add its own chrome). Each row shows its current value and mutates the
//  browser's own @State on tap, so labels update live while the panel stays
//  open; a Done button or a tap on the dimmed backdrop dismisses it.
//

import SwiftUI

/// One row in the browse-controls overlay: an icon, a live label describing
/// the current value, and the action that advances it (toggle or cycle).
struct WatchBrowseControlRow: Identifiable {
    let id: String
    let systemImage: String
    let label: String
    let action: () -> Void
}

/// Trailing toolbar button that opens the browse-controls overlay. Lives on
/// `.topBarTrailing` so it can never displace the leading back button.
struct WatchBrowseOptionsButton: View {
    @Binding var isPresented: Bool
    var body: some View {
        Button {
            isPresented = true
        } label: {
            Image(systemName: "slider.horizontal.3")
        }
        .accessibilityIdentifier("browse-options")
        .accessibilityLabel("View options")
    }
}

/// The overlay panel itself. Rendered inside the browser's `.overlay` and
/// gated on `isPresented`. Rows are recomputed by the parent on every render,
/// so tapping one (which mutates parent @State) refreshes the labels in place.
struct WatchBrowseControlsOverlay: View {
    @Binding var isPresented: Bool
    let rows: [WatchBrowseControlRow]

    var body: some View {
        ZStack {
            // BLURRED backdrop — a frosted material actually blurs the folder
            // content behind the panel, instead of a flat black scrim that lets
            // sharp posters/rows bleed through and clash with the controls. A
            // faint dark tint on top keeps white labels legible over bright
            // artwork. Tap anywhere outside a control to dismiss.
            Rectangle()
                .fill(.regularMaterial)
                .overlay(Color.black.opacity(0.25))
                .ignoresSafeArea()
                .contentShape(Rectangle())
                .onTapGesture { isPresented = false }
                .accessibilityIdentifier("browse-options-backdrop")
                .accessibilityLabel("Close view options")

            ScrollView {
                VStack(spacing: 8) {
                    Text("View Options")
                        .font(.headline)
                        .padding(.top, 2)

                    ForEach(rows) { row in
                        Button(action: row.action) {
                            HStack(spacing: 8) {
                                Image(systemName: row.systemImage)
                                    .frame(width: 20)
                                Text(row.label)
                                    .lineLimit(1)
                                    .minimumScaleFactor(0.7)
                                Spacer(minLength: 0)
                            }
                            .padding(.vertical, 7)
                            .padding(.horizontal, 10)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            // Crisp opaque chip so each control reads clearly
                            // against the frosted backdrop (a material-on-material
                            // chip would nearly vanish); hairline stroke defines
                            // the edge.
                            .background(
                                RoundedRectangle(cornerRadius: 10, style: .continuous)
                                    .fill(Color.white.opacity(0.16))
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: 10, style: .continuous)
                                    .stroke(Color.white.opacity(0.14), lineWidth: 0.5)
                            )
                        }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("browse-option-\(row.id)")
                    }

                    Button {
                        isPresented = false
                    } label: {
                        Text("Done")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .padding(.top, 2)
                    .accessibilityIdentifier("browse-options-done")
                }
                .padding(.horizontal, 6)
                .padding(.bottom, 8)
            }
        }
        .transition(.opacity)
    }
}

extension View {
    /// Press-and-hold shortcut that opens the browse-controls overlay. Uses
    /// `simultaneousGesture` so it runs ALONGSIDE the list's own scroll and
    /// row-tap gestures rather than replacing them — a quick tap still selects
    /// a row / scrolls, only a deliberate hold opens the panel.
    func watchBrowseOptionsLongPress(_ isPresented: Binding<Bool>) -> some View {
        simultaneousGesture(
            LongPressGesture(minimumDuration: 0.5).onEnded { _ in
                isPresented.wrappedValue = true
            }
        )
    }
}
