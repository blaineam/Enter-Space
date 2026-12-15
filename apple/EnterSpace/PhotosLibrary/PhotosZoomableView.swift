//
//  PhotosZoomableView.swift
//  Enter Space
//
//  Pinch-to-zoom container for still photos in the full-screen viewer
//  (PhotosInlineViewer).
//
//  iOS — a UIScrollView-backed container: native pinch anchoring at the
//  pinch location, native pan when zoomed, double-tap toggles 1x/2.5x at the
//  tap point. Crucially the nested-scroll interop is native too: at 1x the
//  scroll view has nothing to scroll so horizontal swipes flow to the page
//  TabView (swipe to prev/next); when zoomed the scroll view consumes pans.
//
//  macOS — a SwiftUI magnify/drag implementation: trackpad pinch zooms
//  anchored at the pinch location, drag pans while zoomed, double-click
//  toggles 1x/2.5x at the click. Prev/next stays on the arrow keys and the
//  chrome chevrons.
//
//  Zoom resets when the shown item changes (macOS re-identifies per item via
//  `.id`; iOS resets when a page stops being current).
//
//  iOS/macOS only — excluded from tvOS via the whole-file guard (new
//  PhotosLibrary files are synchronized into every target, so the guard is
//  what keeps this off the tvOS surface).
//

#if !os(tvOS)

import SwiftUI

/// Shared zoom limits (outside the generic types so nested helpers can
/// reference them without generic-parameter gymnastics).
private enum PhotosZoomLimits {
    static let maximum: CGFloat = 6
    static let doubleTap: CGFloat = 2.5
}

#if os(iOS)

import UIKit

/// UIScrollView-backed pinch-zoom container. See file header.
struct PhotosZoomableView<Content: View>: UIViewRepresentable {
    /// False when this page scrolled off-screen in the pager — resets zoom so
    /// returning to the item always starts at 1x.
    var isCurrent: Bool = true
    /// Fired on a CONFIRMED single tap — it waits for the double-tap-to-zoom
    /// recognizer to fail first (`require(toFail:)`), so double-tap stays
    /// pure zoom. The viewer uses this to toggle its chrome, Photos-style.
    var onSingleTap: (() -> Void)? = nil
    /// Fired with the settled zoom scale when a zoom gesture (pinch or
    /// double-tap) ends. The RAW viewer re-develops at a higher scale factor
    /// past ~1.5x; nil (the default) costs nothing.
    var onZoomScaleChanged: ((CGFloat) -> Void)? = nil
    @ViewBuilder var content: Content

    func makeUIView(context: Context) -> UIScrollView {
        let scroll = UIScrollView()
        scroll.minimumZoomScale = 1
        scroll.maximumZoomScale = PhotosZoomLimits.maximum
        scroll.bouncesZoom = true
        scroll.showsVerticalScrollIndicator = false
        scroll.showsHorizontalScrollIndicator = false
        scroll.contentInsetAdjustmentBehavior = .never
        scroll.backgroundColor = .clear
        scroll.delegate = context.coordinator

        let host = context.coordinator.host
        host.rootView = AnyView(content)
        guard let hostView = host.view else { return scroll }
        hostView.translatesAutoresizingMaskIntoConstraints = false
        hostView.backgroundColor = .clear
        scroll.addSubview(hostView)
        NSLayoutConstraint.activate([
            hostView.leadingAnchor.constraint(equalTo: scroll.contentLayoutGuide.leadingAnchor),
            hostView.trailingAnchor.constraint(equalTo: scroll.contentLayoutGuide.trailingAnchor),
            hostView.topAnchor.constraint(equalTo: scroll.contentLayoutGuide.topAnchor),
            hostView.bottomAnchor.constraint(equalTo: scroll.contentLayoutGuide.bottomAnchor),
            // Content exactly fills the viewport at 1x; zooming scales it.
            hostView.widthAnchor.constraint(equalTo: scroll.frameLayoutGuide.widthAnchor),
            hostView.heightAnchor.constraint(equalTo: scroll.frameLayoutGuide.heightAnchor),
        ])

        let doubleTap = UITapGestureRecognizer(
            target: context.coordinator,
            action: #selector(Coordinator.handleDoubleTap(_:))
        )
        doubleTap.numberOfTapsRequired = 2
        scroll.addGestureRecognizer(doubleTap)

        // Single tap = chrome toggle. It must WAIT for the double-tap to
        // fail so a double-tap only ever zooms; pinch, pan-when-zoomed, and
        // the pager's swipe are pans and never collide with a tap.
        let singleTap = UITapGestureRecognizer(
            target: context.coordinator,
            action: #selector(Coordinator.handleSingleTap(_:))
        )
        singleTap.numberOfTapsRequired = 1
        singleTap.require(toFail: doubleTap)
        scroll.addGestureRecognizer(singleTap)
        context.coordinator.onSingleTap = onSingleTap
        context.coordinator.onZoomScaleChanged = onZoomScaleChanged

        return scroll
    }

    func updateUIView(_ scroll: UIScrollView, context: Context) {
        context.coordinator.host.rootView = AnyView(content)
        context.coordinator.onSingleTap = onSingleTap
        context.coordinator.onZoomScaleChanged = onZoomScaleChanged
        // Reset zoom whenever the page stops being the pager's current item.
        if !isCurrent, scroll.zoomScale != 1 {
            scroll.setZoomScale(1, animated: false)
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    final class Coordinator: NSObject, UIScrollViewDelegate {
        /// Hosts the SwiftUI content inside the scroll view.
        let host = UIHostingController<AnyView>(rootView: AnyView(EmptyView()))
        /// Confirmed-single-tap callback (chrome toggle).
        var onSingleTap: (() -> Void)?
        /// Settled-zoom callback (RAW re-develop hook).
        var onZoomScaleChanged: ((CGFloat) -> Void)?

        @objc func handleSingleTap(_ gesture: UITapGestureRecognizer) {
            onSingleTap?()
        }

        func viewForZooming(in scrollView: UIScrollView) -> UIView? {
            host.view
        }

        func scrollViewDidEndZooming(_ scrollView: UIScrollView, with view: UIView?, atScale scale: CGFloat) {
            onZoomScaleChanged?(scale)
        }

        func scrollViewDidZoom(_ scrollView: UIScrollView) {
            // Keep letterboxed content centered while zoomed.
            let bounds = scrollView.bounds.size
            let content = scrollView.contentSize
            scrollView.contentInset = UIEdgeInsets(
                top: max((bounds.height - content.height) / 2, 0),
                left: max((bounds.width - content.width) / 2, 0),
                bottom: 0, right: 0
            )
        }

        @objc func handleDoubleTap(_ gesture: UITapGestureRecognizer) {
            guard let scroll = gesture.view as? UIScrollView,
                  let target = host.view else { return }
            if scroll.zoomScale > 1.01 {
                scroll.setZoomScale(1, animated: true)
                onZoomScaleChanged?(1)
            } else {
                let point = gesture.location(in: target)
                let scale = PhotosZoomLimits.doubleTap
                let size = CGSize(
                    width: scroll.bounds.width / scale,
                    height: scroll.bounds.height / scale
                )
                let rect = CGRect(
                    origin: CGPoint(x: point.x - size.width / 2, y: point.y - size.height / 2),
                    size: size
                )
                scroll.zoom(to: rect, animated: true)
                onZoomScaleChanged?(scale)
            }
        }
    }
}

#elseif os(macOS)

/// SwiftUI magnify/drag zoom container for macOS. See file header.
struct PhotosZoomableView<Content: View>: View {
    var isCurrent: Bool = true
    /// Fired on a CONFIRMED single click — combined `exclusively(before:)`
    /// behind the double-click zoom so it only fires once the double-click
    /// has failed. The viewer uses this to toggle its chrome.
    var onSingleTap: (() -> Void)? = nil
    /// Fired with the settled zoom scale when a zoom gesture (pinch or
    /// double-click) ends. The RAW viewer re-develops at a higher scale
    /// factor past ~1.5x; nil (the default) costs nothing.
    var onZoomScaleChanged: ((CGFloat) -> Void)? = nil
    @ViewBuilder var content: Content

    @State private var scale: CGFloat = 1
    @State private var baseScale: CGFloat = 1
    @State private var offset: CGSize = .zero
    @State private var baseOffset: CGSize = .zero

    var body: some View {
        GeometryReader { geo in
            let size = geo.size
            content
                .frame(width: size.width, height: size.height)
                .scaleEffect(scale, anchor: .center)
                .offset(offset)
                .contentShape(Rectangle())
                // Double-click toggles 1x ↔ 2.5x anchored at the click; a
                // single click (which waits for the double-click to fail —
                // ExclusiveGesture gives the double precedence) toggles the
                // viewer chrome.
                .gesture(
                    SpatialTapGesture(count: 2)
                        .onEnded { value in
                            toggleZoom(at: value.location, size: size)
                        }
                        .exclusively(before: TapGesture().onEnded {
                            onSingleTap?()
                        })
                )
                // Pan while zoomed (plain drags do nothing at 1x, so the Live
                // press-and-hold and other gestures elsewhere are unaffected —
                // this container only wraps plain stills anyway).
                .gesture(panGesture(size: size))
                // Trackpad pinch, anchored at the pinch start location.
                .simultaneousGesture(magnifyGesture(size: size))
                .animation(.spring(duration: 0.25), value: scale == 1)
        }
        .onChange(of: isCurrent) { _, current in
            if !current { reset() }
        }
    }

    // MARK: Gestures

    private func magnifyGesture(size: CGSize) -> some Gesture {
        MagnifyGesture()
            .onChanged { value in
                let newScale = clampScale(baseScale * value.magnification)
                // Keep the content point under the pinch start stationary.
                let anchor = value.startLocation
                let contentPoint = contentPoint(
                    of: anchor, size: size, scale: baseScale, offset: baseOffset
                )
                scale = newScale
                offset = clampOffset(
                    offsetKeeping(contentPoint, at: anchor, size: size, scale: newScale),
                    size: size, scale: newScale
                )
            }
            .onEnded { _ in
                if scale <= 1.02 {
                    reset()
                } else {
                    baseScale = scale
                    baseOffset = offset
                }
                onZoomScaleChanged?(scale)
            }
    }

    private func panGesture(size: CGSize) -> some Gesture {
        DragGesture(minimumDistance: 1)
            .onChanged { value in
                guard baseScale > 1 else { return }
                offset = clampOffset(
                    CGSize(
                        width: baseOffset.width + value.translation.width,
                        height: baseOffset.height + value.translation.height
                    ),
                    size: size, scale: scale
                )
            }
            .onEnded { _ in
                guard baseScale > 1 else { return }
                baseOffset = offset
            }
    }

    private func toggleZoom(at location: CGPoint, size: CGSize) {
        withAnimation(.spring(duration: 0.3)) {
            if scale > 1.01 {
                reset()
            } else {
                let newScale = PhotosZoomLimits.doubleTap
                let contentPoint = contentPoint(
                    of: location, size: size, scale: scale, offset: offset
                )
                scale = newScale
                offset = clampOffset(
                    offsetKeeping(contentPoint, at: location, size: size, scale: newScale),
                    size: size, scale: newScale
                )
                baseScale = scale
                baseOffset = offset
            }
        }
        onZoomScaleChanged?(scale)
    }

    private func reset() {
        scale = 1
        baseScale = 1
        offset = .zero
        baseOffset = .zero
    }

    // MARK: Zoom math (center-anchored scaleEffect + offset)

    /// The un-zoomed content point currently displayed at `location`.
    private func contentPoint(
        of location: CGPoint, size: CGSize, scale: CGFloat, offset: CGSize
    ) -> CGPoint {
        let center = CGPoint(x: size.width / 2, y: size.height / 2)
        return CGPoint(
            x: (location.x - center.x - offset.width) / scale + center.x,
            y: (location.y - center.y - offset.height) / scale + center.y
        )
    }

    /// The offset that displays content point `point` at screen `location`
    /// for the given scale.
    private func offsetKeeping(
        _ point: CGPoint, at location: CGPoint, size: CGSize, scale: CGFloat
    ) -> CGSize {
        let center = CGPoint(x: size.width / 2, y: size.height / 2)
        return CGSize(
            width: location.x - center.x - (point.x - center.x) * scale,
            height: location.y - center.y - (point.y - center.y) * scale
        )
    }

    private func clampScale(_ s: CGFloat) -> CGFloat {
        min(max(s, 1), PhotosZoomLimits.maximum)
    }

    /// Keep the scaled content covering the viewport (no dragging it fully
    /// off-screen).
    private func clampOffset(_ o: CGSize, size: CGSize, scale: CGFloat) -> CGSize {
        let maxX = size.width * (scale - 1) / 2
        let maxY = size.height * (scale - 1) / 2
        return CGSize(
            width: min(max(o.width, -maxX), maxX),
            height: min(max(o.height, -maxY), maxY)
        )
    }
}

#endif

#endif
