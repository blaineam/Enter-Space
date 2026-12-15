//
//  PhotosMapView.swift
//  Enter Space
//
//  Places surface for the Photos Library: MapKit with native annotation
//  clustering fed by `allGPSItems(filter:)`. Tapping a cluster (or a
//  single pin) opens that cluster's grid.
//
//  tvOS: MapKit exists but its interaction model (no pointer, focus-based
//  panning) doesn't fit cluster tapping — per the Phase B plan the tvOS
//  build ships a focus-friendly "Places" grid computed from the same GPS
//  query, so all three platforms expose the same information.
//
//  MERGE NOTE: allGPSItems returns full item models (30k for the 50k
//  mock). MKMapView clusters that fine, but the real MediaIndexQuerying
//  should eventually add a geohash-bucketed aggregate for very large
//  libraries.
//

import SwiftUI
#if canImport(MapKit) && !os(tvOS)
import MapKit
#endif

// MARK: - Shared cluster-selection payload

struct PhotosMapSelection: Identifiable {
    let id = UUID()
    let title: String
    let items: [MediaIndexItem]
}

// MARK: - Places navigation (tap-a-location → center the map)

extension Notification.Name {
    /// Posted (e.g. by the viewer's info panel when its coordinate row is
    /// tapped) to switch the Photos window to the Places pane and center the map
    /// on a coordinate. userInfo carries `latitude` / `longitude` (Doubles).
    static let photosNavigateToPlace = Notification.Name("PhotosNavigateToPlace")
}

/// A coordinate the Places map should recenter on. Wrapped as `Equatable` +
/// `Identifiable` so a `.onChange` fires even when the same coordinate is
/// requested twice in a row (fresh `id`).
struct PhotosPlaceTarget: Equatable, Identifiable {
    let id = UUID()
    let latitude: Double
    let longitude: Double

    static func == (lhs: PhotosPlaceTarget, rhs: PhotosPlaceTarget) -> Bool {
        lhs.id == rhs.id
    }
}

// MARK: - Root

struct PhotosMapView: View {
    let library: any PhotosLibraryDataSource
    @ObservedObject var userState: PhotosUserStateStore
    var filter: MediaFilter = .all
    var onOpenItem: ((MediaIndexItem) -> Void)?
    /// When set, the map recenters on this coordinate (deep-link from the info
    /// panel's tappable location row). Changing it re-centers.
    var centerTarget: PhotosPlaceTarget?

    @State private var gpsItems: [MediaIndexItem] = []
    @State private var isLoading = true
    @State private var selection: PhotosMapSelection?

    var body: some View {
        Group {
            #if os(tvOS)
            PhotosPlacesGrid(
                items: gpsItems,
                library: library,
                userState: userState,
                onOpenItem: onOpenItem
            )
            #else
            PhotosClusterMap(items: gpsItems, library: library, centerTarget: centerTarget) { selected in
                selection = selected
            }
            .ignoresSafeArea(edges: .bottom)
            #endif
        }
        .overlay {
            if isLoading {
                ProgressView("Loading places…")
                    .padding()
                    #if os(tvOS)
                    .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 12))
                    #else
                    .glassEffect(.regular, in: .rect(cornerRadius: 12))
                    #endif
            }
        }
        .task(id: filter) {
            isLoading = true
            gpsItems = await library.allGPSItems(filter: filter)
            isLoading = false
            print("📸 PhotosMap loaded \(gpsItems.count) GPS items")
        }
        .sheet(item: $selection) { sel in
            NavigationStack {
                PhotosItemsGridView(
                    items: sel.items,
                    library: library,
                    userState: userState,
                    onOpenItem: onOpenItem
                )
                .navigationTitle(sel.title)
                #if os(iOS)
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button("Done") { selection = nil }
                    }
                }
                #elseif os(macOS)
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Done") { selection = nil }
                    }
                }
                #endif
            }
            #if os(macOS)
            .frame(minWidth: 720, minHeight: 520)
            #endif
        }
    }
}

#if canImport(MapKit) && !os(tvOS)

// MARK: - MKMapView wrapper (iOS + macOS)

private final class PhotoPinAnnotation: MKPointAnnotation {
    var item: MediaIndexItem?
}

private struct PhotosClusterMap {
    let items: [MediaIndexItem]
    let library: any PhotosLibraryDataSource
    var centerTarget: PhotosPlaceTarget?
    let onSelect: (PhotosMapSelection) -> Void

    func makeMapView(coordinator: Coordinator) -> MKMapView {
        let map = MKMapView()
        map.delegate = coordinator
        map.register(
            PhotoThumbnailAnnotationView.self,
            forAnnotationViewWithReuseIdentifier: MKMapViewDefaultAnnotationViewReuseIdentifier
        )
        map.register(
            PhotoThumbnailAnnotationView.self,
            forAnnotationViewWithReuseIdentifier: MKMapViewDefaultClusterAnnotationViewReuseIdentifier
        )
        #if os(macOS)
        map.showsZoomControls = true
        #endif
        return map
    }

    func updateMapView(_ map: MKMapView, coordinator: Coordinator) {
        if coordinator.renderedItemCount != items.count {
            coordinator.renderedItemCount = items.count
            map.removeAnnotations(map.annotations)
            let annotations: [PhotoPinAnnotation] = items.compactMap { item in
                guard let lat = item.latitude, let lon = item.longitude else { return nil }
                let a = PhotoPinAnnotation()
                a.coordinate = CLLocationCoordinate2D(latitude: lat, longitude: lon)
                a.item = item
                return a
            }
            map.addAnnotations(annotations)
            if !annotations.isEmpty && coordinator.centeredTargetID == nil {
                map.showAnnotations(Array(annotations.prefix(400)), animated: false)
            }
        }

        // Deep-link recenter (from the info panel's tappable location row). Only
        // acts when a NEW target arrives so it doesn't fight the user panning.
        if let target = centerTarget, coordinator.centeredTargetID != target.id {
            coordinator.centeredTargetID = target.id
            let region = MKCoordinateRegion(
                center: CLLocationCoordinate2D(latitude: target.latitude, longitude: target.longitude),
                span: MKCoordinateSpan(latitudeDelta: 0.05, longitudeDelta: 0.05)
            )
            map.setRegion(region, animated: true)
        }
    }

    final class Coordinator: NSObject, MKMapViewDelegate {
        var onSelect: (PhotosMapSelection) -> Void
        let library: any PhotosLibraryDataSource
        var renderedItemCount = -1
        /// The last deep-link target id we recentered on, so a re-render doesn't
        /// re-center and the initial `showAnnotations` fit is skipped when we
        /// arrived via a coordinate deep-link.
        var centeredTargetID: UUID?

        init(library: any PhotosLibraryDataSource, onSelect: @escaping (PhotosMapSelection) -> Void) {
            self.library = library
            self.onSelect = onSelect
        }

        func mapView(_ mapView: MKMapView, viewFor annotation: MKAnnotation) -> MKAnnotationView? {
            guard !(annotation is MKUserLocation) else { return nil }
            let identifier = annotation is MKClusterAnnotation
                ? MKMapViewDefaultClusterAnnotationViewReuseIdentifier
                : MKMapViewDefaultAnnotationViewReuseIdentifier
            let view = mapView.dequeueReusableAnnotationView(withIdentifier: identifier, for: annotation)
            if let thumb = view as? PhotoThumbnailAnnotationView {
                thumb.clusteringIdentifier = "photo"
                thumb.displayPriority = .defaultLow
                thumb.configure(for: annotation, library: library)
            }
            return view
        }

        func mapView(_ mapView: MKMapView, didSelect view: MKAnnotationView) {
            defer { mapView.deselectAnnotation(view.annotation, animated: false) }
            if let cluster = view.annotation as? MKClusterAnnotation {
                let items = cluster.memberAnnotations
                    .compactMap { ($0 as? PhotoPinAnnotation)?.item }
                    .sorted { ($0.captureDate ?? .distantPast) < ($1.captureDate ?? .distantPast) }
                guard !items.isEmpty else { return }
                onSelect(PhotosMapSelection(title: "\(items.count) Photos Here", items: items))
            } else if let pin = view.annotation as? PhotoPinAnnotation, let item = pin.item {
                onSelect(PhotosMapSelection(title: item.fileName, items: [item]))
            }
        }
    }
}

#if os(macOS)
extension PhotosClusterMap: NSViewRepresentable {
    func makeCoordinator() -> Coordinator { Coordinator(library: library, onSelect: onSelect) }
    func makeNSView(context: Context) -> MKMapView { makeMapView(coordinator: context.coordinator) }
    func updateNSView(_ nsView: MKMapView, context: Context) {
        context.coordinator.onSelect = onSelect
        updateMapView(nsView, coordinator: context.coordinator)
    }
}
#else
extension PhotosClusterMap: UIViewRepresentable {
    func makeCoordinator() -> Coordinator { Coordinator(library: library, onSelect: onSelect) }
    func makeUIView(context: Context) -> MKMapView { makeMapView(coordinator: context.coordinator) }
    func updateUIView(_ uiView: MKMapView, context: Context) {
        context.coordinator.onSelect = onSelect
        updateMapView(uiView, coordinator: context.coordinator)
    }
}
#endif

// MARK: - Thumbnail cluster annotation view

/// Apple-Photos-style pin: shows the most-recent item's rounded thumbnail with
/// a count badge for clusters (and the single item's thumbnail for lone pins).
/// The representative thumbnail is loaded via `library.thumbnail(for:size:)`.
private final class PhotoThumbnailAnnotationView: MKAnnotationView {
    #if canImport(UIKit)
    private let thumbImageView = UIImageView()
    private let badgeLabel = UILabel()
    #else
    private let thumbImageView = NSImageView()
    private let badgeLabel = NSTextField(labelWithString: "")
    #endif

    private var thumbTask: Task<Void, Never>?
    private static let side: CGFloat = 54

    override init(annotation: MKAnnotation?, reuseIdentifier: String?) {
        super.init(annotation: annotation, reuseIdentifier: reuseIdentifier)
        setup()
    }

    required init?(coder aDecoder: NSCoder) {
        super.init(coder: aDecoder)
        setup()
    }

    private func setup() {
        let side = Self.side
        frame = CGRect(x: 0, y: 0, width: side, height: side)
        centerOffset = CGPoint(x: 0, y: -side / 2)

        #if canImport(UIKit)
        thumbImageView.frame = bounds
        thumbImageView.contentMode = .scaleAspectFill
        thumbImageView.clipsToBounds = true
        thumbImageView.layer.cornerRadius = 10
        thumbImageView.layer.borderWidth = 2
        thumbImageView.layer.borderColor = UIColor.white.cgColor
        thumbImageView.backgroundColor = UIColor.secondarySystemBackground
        thumbImageView.layer.shadowColor = UIColor.black.cgColor
        thumbImageView.layer.shadowOpacity = 0.3
        thumbImageView.layer.shadowRadius = 3
        thumbImageView.layer.shadowOffset = CGSize(width: 0, height: 1)
        thumbImageView.layer.masksToBounds = false
        thumbImageView.layer.shouldRasterize = false
        addSubview(thumbImageView)

        badgeLabel.font = .systemFont(ofSize: 12, weight: .bold)
        badgeLabel.textColor = .white
        badgeLabel.textAlignment = .center
        badgeLabel.backgroundColor = UIColor.systemBlue
        badgeLabel.layer.cornerRadius = 9
        badgeLabel.layer.masksToBounds = true
        badgeLabel.frame = CGRect(x: side - 22, y: -6, width: 22, height: 18)
        addSubview(badgeLabel)
        #else
        thumbImageView.frame = bounds
        thumbImageView.imageScaling = .scaleProportionallyUpOrDown
        thumbImageView.wantsLayer = true
        thumbImageView.layer?.cornerRadius = 10
        thumbImageView.layer?.borderWidth = 2
        thumbImageView.layer?.borderColor = NSColor.white.cgColor
        thumbImageView.layer?.backgroundColor = NSColor.windowBackgroundColor.cgColor
        thumbImageView.layer?.masksToBounds = true
        addSubview(thumbImageView)

        badgeLabel.font = .systemFont(ofSize: 12, weight: .bold)
        badgeLabel.textColor = .white
        badgeLabel.alignment = .center
        badgeLabel.isBordered = false
        badgeLabel.drawsBackground = false
        badgeLabel.wantsLayer = true
        badgeLabel.layer?.backgroundColor = NSColor.systemBlue.cgColor
        badgeLabel.layer?.cornerRadius = 9
        badgeLabel.layer?.masksToBounds = true
        badgeLabel.frame = CGRect(x: side - 22, y: side - 12, width: 22, height: 18)
        addSubview(badgeLabel)
        #endif
    }

    /// Point at the cluster's most-recent member (or the lone pin's item) and
    /// kick off a thumbnail load.
    func configure(for annotation: MKAnnotation, library: any PhotosLibraryDataSource) {
        let representative: MediaIndexItem?
        let count: Int
        if let cluster = annotation as? MKClusterAnnotation {
            let members = cluster.memberAnnotations.compactMap { ($0 as? PhotoPinAnnotation)?.item }
            representative = members.max { ($0.captureDate ?? .distantPast) < ($1.captureDate ?? .distantPast) }
            count = cluster.memberAnnotations.count
        } else if let pin = annotation as? PhotoPinAnnotation {
            representative = pin.item
            count = 1
        } else {
            representative = nil
            count = 0
        }

        setBadge(count)
        setImage(nil)
        thumbTask?.cancel()
        guard let item = representative else { return }
        let side = Self.side
        thumbTask = Task { [weak self] in
            let image = await library.thumbnail(for: item, size: CGSize(width: side * 2, height: side * 2))
            if Task.isCancelled { return }
            await MainActor.run { self?.setImage(image) }
        }
    }

    private func setBadge(_ count: Int) {
        badgeLabel.isHidden = count <= 1
        let text = count > 999 ? "999+" : "\(count)"
        #if canImport(UIKit)
        badgeLabel.text = text
        #else
        badgeLabel.stringValue = text
        #endif
    }

    private func setImage(_ image: PLPlatformImage?) {
        thumbImageView.image = image
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        thumbTask?.cancel()
        thumbTask = nil
        setImage(nil)
    }
}

#endif // canImport(MapKit) && !os(tvOS)

// MARK: - tvOS Places grid (map stub)

#if os(tvOS)
/// Focus-friendly stand-in for the map: coarse geo-buckets rendered as a
/// "Places" grid; selecting a place opens its item grid.
private struct PhotosPlacesGrid: View {
    let items: [MediaIndexItem]
    let library: any PhotosLibraryDataSource
    @ObservedObject var userState: PhotosUserStateStore
    var onOpenItem: ((MediaIndexItem) -> Void)?

    @State private var selection: PhotosMapSelection?

    private struct PlaceBucket: Identifiable {
        let id: String
        let items: [MediaIndexItem]
        var keyItem: MediaIndexItem? { items.first }
    }

    /// ~0.5° buckets — city-scale grouping without reverse geocoding.
    private var buckets: [PlaceBucket] {
        var groups: [String: [MediaIndexItem]] = [:]
        for item in items {
            guard let lat = item.latitude, let lon = item.longitude else { continue }
            let key = "\(Int((lat * 2).rounded())),\(Int((lon * 2).rounded()))"
            groups[key, default: []].append(item)
        }
        return groups
            .map { PlaceBucket(id: $0.key, items: $0.value) }
            .sorted { $0.items.count > $1.items.count }
    }

    var body: some View {
        ScrollView {
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 24), count: 4), spacing: 24) {
                ForEach(buckets) { bucket in
                    Button {
                        selection = PhotosMapSelection(
                            title: "\(bucket.items.count) Photos",
                            items: bucket.items
                        )
                    } label: {
                        ZStack(alignment: .bottomLeading) {
                            PhotosThumbImage(item: bucket.keyItem, library: library, cornerRadius: 12)
                                .aspectRatio(16 / 10, contentMode: .fit)
                            Text("\(bucket.items.count) items")
                                .font(.caption.bold())
                                .foregroundStyle(.white)
                                .shadow(radius: 3)
                                .padding(10)
                        }
                    }
                    .buttonStyle(.card)
                }
            }
            .padding(40)
        }
        .fullScreenCover(item: $selection) { sel in
            PhotosItemsGridView(
                items: sel.items,
                library: library,
                userState: userState,
                onOpenItem: onOpenItem
            )
        }
    }
}
#endif
