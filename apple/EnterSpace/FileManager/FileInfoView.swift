//
//  FileInfoView.swift
//  Enter Space
//
//  Created by Blaine Miller on 1/15/26.
//

import SwiftUI
import ImageIO
import UniformTypeIdentifiers
import MapKit
import CoreLocation
import AVFoundation
import AVKit
import MediaStream
#if os(iOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif

// MARK: - File Info Target

struct FileInfoTarget: Identifiable, Hashable {
    let id = UUID()
    let name: String
    let path: String
    let size: Int64
    let modTime: String
    let mimeType: String
    let isDir: Bool
    let isRemote: Bool
    let remoteName: String?

    static func forRemoteFile(_ file: RemoteFile, remote: String, fullPath: String) -> FileInfoTarget {
        FileInfoTarget(
            name: file.name,
            path: fullPath,
            size: file.size,
            modTime: file.modTime,
            mimeType: file.mimeType,
            isDir: file.isDir,
            isRemote: true,
            remoteName: remote
        )
    }

    static func forLocalFile(url: URL) -> FileInfoTarget? {
        let name = url.lastPathComponent
        let path = url.path
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isDir) else {
            return nil
        }

        let attrs = try? FileManager.default.attributesOfItem(atPath: path)
        let size = (attrs?[.size] as? Int64) ?? 0
        let modDate = attrs?[.modificationDate] as? Date
        let modTime = modDate?.ISO8601Format() ?? ""

        // Get UTType for mime type
        let uti = UTType(filenameExtension: url.pathExtension)
        let mimeType = uti?.preferredMIMEType ?? ""

        return FileInfoTarget(
            name: name,
            path: path,
            size: size,
            modTime: modTime,
            mimeType: mimeType,
            isDir: isDir.boolValue,
            isRemote: false,
            remoteName: nil
        )
    }
}

// MARK: - EXIF Data Model

struct ExifData: Identifiable {
    let id = UUID()
    let key: String
    let value: String
}

// MARK: - File Info View

struct FileInfoView: View {
    let target: FileInfoTarget
    /// Start the folder-size calculation as soon as the sheet loads, as if
    /// "Calculate" had been pressed. Off in the app; lets a host exercise that
    /// path without a click.
    var calculatesSizeOnLoad = false
    @Environment(\.dismiss) private var dismiss

    @State private var calculatedSize: Int64?
    @State private var isCalculatingSize = false
    @State private var exifData: [ExifData] = []
    @State private var mediaDetails: [ExifData] = []  // For video/audio details
    @State private var isLoadingExif = false
    @State private var thumbnailImage: Image?
    @State private var isLoadingPreview = false
    @State private var photoLocation: CLLocationCoordinate2D?
    @State private var locationName: String?
    @State private var tempFileURL: URL?  // Track temp file for cleanup
    @State private var avPlayer: AVPlayer?  // For video/audio playback in preview

    // Audio-specific metadata
    @State private var audioTitle: String?
    @State private var audioArtist: String?
    @State private var audioAlbum: String?
    @State private var audioArtwork: Image?
    @State private var isPlayingAudio = false
    @State private var audioCurrentTime: Double = 0
    @State private var audioDuration: Double = 0
    @State private var audioTimeObserver: Any?

    private let dateFormatter: DateFormatter = FileInfoLogic.makeDateFormatter()

    var body: some View {
        NavigationStack {
            List {
                // Preview section for images/videos/audio
                if isMediaFile {
                    Section {
                        if isAudioFile {
                            // Custom audio player with artwork
                            if let player = avPlayer {
                                VStack(spacing: 12) {
                                    // Album artwork or placeholder
                                    if let artwork = audioArtwork {
                                        artwork
                                            .resizable()
                                            .aspectRatio(contentMode: .fit)
                                            .frame(maxHeight: 200)
                                            .cornerRadius(8)
                                            .shadow(radius: 4)
                                    } else {
                                        // Placeholder for no artwork
                                        RoundedRectangle(cornerRadius: 8)
                                            .fill(Color.secondary.opacity(0.2))
                                            .frame(height: 150)
                                            .overlay {
                                                Image(systemName: "music.note")
                                                    .font(.system(size: 50))
                                                    .foregroundColor(.secondary)
                                            }
                                    }

                                    // Time slider
                                    VStack(spacing: 4) {
                                        Slider(
                                            value: Binding(
                                                get: { audioCurrentTime },
                                                set: { newValue in
                                                    audioCurrentTime = newValue
                                                    player.seek(to: CMTime(seconds: newValue, preferredTimescale: 600))
                                                }
                                            ),
                                            in: 0...max(audioDuration, 1)
                                        )
                                        .tint(.accentColor)

                                        HStack {
                                            Text(formatDuration(audioCurrentTime))
                                                .font(.caption)
                                                .foregroundColor(.secondary)
                                                .monospacedDigit()
                                            Spacer()
                                            Text(formatDuration(audioDuration))
                                                .font(.caption)
                                                .foregroundColor(.secondary)
                                                .monospacedDigit()
                                        }
                                    }

                                    // Playback controls
                                    HStack(spacing: 40) {
                                        // Skip backward 15 seconds
                                        Button {
                                            let newTime = max(audioCurrentTime - 15, 0)
                                            player.seek(to: CMTime(seconds: newTime, preferredTimescale: 600))
                                        } label: {
                                            Image(systemName: "gobackward.15")
                                                .font(.title2)
                                        }
                                        .buttonStyle(.borderless)

                                        // Play/Pause button
                                        Button {
                                            if isPlayingAudio {
                                                player.pause()
                                            } else {
                                                player.play()
                                            }
                                            isPlayingAudio.toggle()
                                        } label: {
                                            Image(systemName: isPlayingAudio ? "pause.circle.fill" : "play.circle.fill")
                                                .font(.system(size: 50))
                                        }
                                        .buttonStyle(.borderless)

                                        // Skip forward 30 seconds
                                        Button {
                                            let newTime = min(audioCurrentTime + 30, audioDuration)
                                            player.seek(to: CMTime(seconds: newTime, preferredTimescale: 600))
                                        } label: {
                                            Image(systemName: "goforward.30")
                                                .font(.title2)
                                        }
                                        .buttonStyle(.borderless)
                                    }
                                    .padding(.top, 4)
                                }
                                .padding(.vertical, 8)
                            } else if isLoadingPreview {
                                HStack {
                                    Spacer()
                                    VStack(spacing: 12) {
                                        ProgressView()
                                        Text("Loading audio...")
                                            .font(.caption)
                                            .foregroundColor(.secondary)
                                    }
                                    .frame(height: 150)
                                    Spacer()
                                }
                            }
                        } else if isVideoFile {
                            // Playable video preview
                            if let player = avPlayer {
                                VideoPlayer(player: player)
                                    .frame(height: 200)
                                    .cornerRadius(8)
                            } else if isLoadingPreview {
                                HStack {
                                    Spacer()
                                    VStack(spacing: 12) {
                                        ProgressView()
                                        Text("Loading preview...")
                                            .font(.caption)
                                            .foregroundColor(.secondary)
                                    }
                                    .frame(height: 150)
                                    Spacer()
                                }
                            }
                        } else if let thumbnail = thumbnailImage {
                            // Static image preview
                            HStack {
                                Spacer()
                                thumbnail
                                    .resizable()
                                    .aspectRatio(contentMode: .fit)
                                    .frame(maxHeight: 200)
                                    .cornerRadius(8)
                                Spacer()
                            }
                        } else if isLoadingPreview {
                            HStack {
                                Spacer()
                                VStack(spacing: 12) {
                                    ProgressView()
                                    Text("Loading preview...")
                                        .font(.caption)
                                        .foregroundColor(.secondary)
                                }
                                .frame(height: 150)
                                Spacer()
                            }
                        }
                    }
                }

                // Audio Details Section (artist, album, title)
                if isAudioFile && (audioTitle != nil || audioArtist != nil || audioAlbum != nil) {
                    Section("Audio Details") {
                        if let title = audioTitle, !title.isEmpty {
                            InfoRow(label: "Title", value: title)
                        }
                        if let artist = audioArtist, !artist.isEmpty {
                            InfoRow(label: "Artist", value: artist)
                        }
                        if let album = audioAlbum, !album.isEmpty {
                            InfoRow(label: "Album", value: album)
                        }
                    }
                }

                // Basic Info Section
                Section("General") {
                    InfoRow(label: "Name", value: target.name)
                    InfoRow(label: "Kind", value: kindDescription)

                    if target.isDir {
                        HStack {
                            Text("Size")
                                .foregroundColor(.secondary)
                            Spacer()
                            if isCalculatingSize {
                                HStack(spacing: 8) {
                                    Text("Calculating...")
                                        .foregroundColor(.secondary)
                                    ProgressView()
                                        .scaleEffect(0.8)
                                }
                            } else if let size = calculatedSize {
                                Text(formatSize(size))
                            } else {
                                Button("Calculate") {
                                    calculateFolderSize()
                                }
                                .buttonStyle(.borderless)
                            }
                        }
                    } else {
                        InfoRow(label: "Size", value: formatSize(target.size))
                    }

                    if !target.modTime.isEmpty {
                        InfoRow(label: "Modified", value: formatDate(target.modTime))
                    }
                }

                // Path Section
                Section("Location") {
                    if target.isRemote, let remote = target.remoteName {
                        InfoRow(label: "Remote", value: remote)
                    }
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Path")
                            .foregroundColor(.secondary)
                            .font(.caption)
                        Text(target.path)
                            .font(.system(.body, design: .monospaced))
                            .textSelection(.enabled)
                    }
                    .padding(.vertical, 4)
                }

                // EXIF Section for images
                if !exifData.isEmpty {
                    Section("Image Details") {
                        ForEach(exifData) { item in
                            InfoRow(label: item.key, value: item.value)
                        }
                    }
                } else if isLoadingExif && isImageFile {
                    Section("Image Details") {
                        HStack {
                            Text("Loading...")
                                .foregroundColor(.secondary)
                            Spacer()
                            ProgressView()
                                .scaleEffect(0.8)
                        }
                    }
                }

                // Media Details Section for videos/audio
                if !mediaDetails.isEmpty {
                    Section("Media Details") {
                        ForEach(mediaDetails) { item in
                            InfoRow(label: item.key, value: item.value)
                        }
                    }
                } else if isLoadingExif && isMediaFile && !isImageFile {
                    Section("Media Details") {
                        HStack {
                            Text("Loading...")
                                .foregroundColor(.secondary)
                            Spacer()
                            ProgressView()
                                .scaleEffect(0.8)
                        }
                    }
                }

                // Map Section for photos with GPS coordinates
                if let location = photoLocation {
                    Section("Photo Location") {
                        VStack(alignment: .leading, spacing: 8) {
                            if let name = locationName {
                                Text(name)
                                    .font(.subheadline)
                                    .foregroundColor(.secondary)
                            }

                            Map(initialPosition: .region(MKCoordinateRegion(
                                center: location,
                                span: MKCoordinateSpan(latitudeDelta: 0.01, longitudeDelta: 0.01)
                            )), interactionModes: []) {
                                Marker("Photo Location", coordinate: location)
                            }
                            .frame(height: 200)
                            .cornerRadius(8)
                            .allowsHitTesting(false)

                            // Open in Maps button
                            Button {
                                openInMaps(coordinate: location)
                            } label: {
                                Label("Open in Maps", systemImage: "map")
                                    .padding(.horizontal, 12)
                                    .padding(.vertical, 8)
                                    .contentShape(Capsule())
                            }
                            .buttonStyle(.plain)
                            .glassEffect(.regular, in: .capsule)
                        }
                        .padding(.vertical, 4)
                    }
                }

                // Type Information Section - always show for files
                if !target.isDir {
                    Section("Type Information") {
                        if !target.mimeType.isEmpty {
                            InfoRow(label: "MIME Type", value: target.mimeType)
                        }
                        if let ext = target.name.split(separator: ".").last, !ext.isEmpty {
                            InfoRow(label: "Extension", value: String(ext).uppercased())

                            // Show UTI info if available
                            if let uti = UTType(filenameExtension: String(ext)) {
                                if let identifier = uti.identifier as String?, !identifier.isEmpty {
                                    InfoRow(label: "Type Identifier", value: identifier)
                                }
                            }
                        }
                    }
                }
            }
            .navigationTitle("Get Info")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    ShareLink(item: shareableURL) {
                        Image(systemName: "square.and.arrow.up")
                    }
                    .disabled(shareableURL.path.isEmpty)
                }
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("Done") {
                        dismiss()
                    }
                }
            }
            #else
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button {
                        shareFile()
                    } label: {
                        Image(systemName: "square.and.arrow.up")
                    }
                    .disabled(shareableURL.path.isEmpty)
                    .help("Share file")
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") {
                        dismiss()
                    }
                }
            }
            .frame(minWidth: 400, idealWidth: 450, minHeight: 400, idealHeight: 500)
            #endif
        }
        #if os(iOS)
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
        #endif
        .task {
            await loadFileInfo()
            if calculatesSizeOnLoad && target.isDir && calculatedSize == nil && !isCalculatingSize {
                calculateFolderSize()
            }
        }
        .onDisappear {
            // Stop player and clean up
            avPlayer?.pause()
            // Remove time observer
            if let observer = audioTimeObserver {
                avPlayer?.removeTimeObserver(observer)
                audioTimeObserver = nil
            }
            avPlayer = nil
            cleanupTempFile()
        }
    }

    private func cleanupTempFile() {
        guard let tempURL = tempFileURL else { return }
        do {
            try FileManager.default.removeItem(at: tempURL)
            print("Cleaned up temp file: \(tempURL.lastPathComponent)")
        } catch {
            print("Failed to cleanup temp file: \(error)")
        }
    }

    /// Returns the URL that can be shared - either local file or downloaded temp file
    private var shareableURL: URL {
        if target.isRemote {
            // For remote files, use the downloaded temp file if available
            return tempFileURL ?? URL(fileURLWithPath: "")
        } else {
            // For local files, use the actual file path
            return URL(fileURLWithPath: target.path)
        }
    }

    #if os(macOS)
    private func shareFile() {
        let url = shareableURL
        guard !url.path.isEmpty else { return }

        let picker = NSSharingServicePicker(items: [url])
        if let window = NSApp.keyWindow,
           let contentView = window.contentView {
            // Show the share picker near the toolbar
            let rect = CGRect(x: 10, y: contentView.bounds.height - 40, width: 1, height: 1)
            picker.show(relativeTo: rect, of: contentView, preferredEdge: .minY)
        }
    }
    #endif

    // MARK: - Computed Properties

    private var kindDescription: String {
        FileInfoLogic.kindDescription(name: target.name, mimeType: target.mimeType, isDir: target.isDir)
    }

    private var isImageFile: Bool { FileInfoLogic.isImage(name: target.name, mimeType: target.mimeType) }

    private var isVideoFile: Bool { FileInfoLogic.isVideo(name: target.name, mimeType: target.mimeType) }

    private var isAudioFile: Bool { FileInfoLogic.isAudio(name: target.name, mimeType: target.mimeType) }

    private var isMediaFile: Bool {
        return isImageFile || isVideoFile || isAudioFile
    }

    // MARK: - Methods

    private func loadFileInfo() async {
        isLoadingExif = true
        isLoadingPreview = isMediaFile  // Show loading for media files
        defer {
            isLoadingExif = false
            Task { @MainActor in
                isLoadingPreview = false
            }
        }

        // Load image EXIF data and preview
        if isImageFile {
            if target.isRemote {
                await loadRemoteImageExif()
            } else {
                await loadLocalExif()
                await loadLocalThumbnail()
            }
        }

        // Load video/audio metadata and preview
        if isVideoFile || isAudioFile {
            await loadMediaMetadata()
            if target.isRemote {
                await loadRemoteVideoThumbnail()
            } else {
                await loadLocalVideoThumbnail()
            }
        }
    }

    private func loadLocalExif() async {
        let url = URL(fileURLWithPath: target.path)
        guard let imageSource = CGImageSourceCreateWithURL(url as CFURL, nil) else {
            return
        }

        guard let properties = CGImageSourceCopyPropertiesAtIndex(imageSource, 0, nil) as? [String: Any] else {
            return
        }

        await extractExifFromProperties(properties)
    }

    /// Extract EXIF from properties dictionary (shared between local and remote)
    private func extractExifFromProperties(_ properties: [String: Any]) async {
        let result = FileInfoLogic.exifItems(from: properties, using: dateFormatter)
        let items = result.items
        let extractedCoordinate = result.coordinate

        await MainActor.run {
            exifData = items
            photoLocation = extractedCoordinate
        }

        // Reverse geocode to get location name
        if let coordinate = extractedCoordinate {
            await reverseGeocode(coordinate: coordinate)
        }
    }

    private func loadRemoteImageExif() async {
        guard let remoteName = target.remoteName else { return }

        // Download the file to extract EXIF data and generate preview
        guard let downloadURL = getRcloneHTTPURL(remote: remoteName, path: target.path) else {
            return
        }

        do {
            // Create authenticated request
            var request = URLRequest(url: downloadURL)
            request.httpMethod = "GET"
            request.timeoutInterval = 120  // Longer timeout for larger files

            // Add authentication
            let password = Rclone.getInstance().sharedPassword
            if !password.isEmpty {
                let loginString = "\(defaultUser):\(password)"
                if let loginData = loginString.data(using: .utf8) {
                    let base64LoginString = loginData.base64EncodedString()
                    request.setValue("Basic \(base64LoginString)", forHTTPHeaderField: "Authorization")
                }
            }

            // Download the file
            let (data, response) = try await CertificateTrustHelper.sharedTrustingSession.data(for: request)

            // Check for successful response
            guard let httpResponse = response as? HTTPURLResponse,
                  httpResponse.statusCode == 200 else {
                print("Failed to download file for EXIF extraction")
                return
            }

            // Save to temp file for potential QuickLook use
            let tempDir = FileManager.default.temporaryDirectory
            let tempURL = tempDir.appendingPathComponent("getinfo_\(UUID().uuidString)_\(target.name)")
            try data.write(to: tempURL)
            await MainActor.run {
                self.tempFileURL = tempURL
            }

            // Create image source from downloaded data
            guard let imageSource = CGImageSourceCreateWithData(data as CFData, nil) else {
                print("Failed to create image source from downloaded data")
                return
            }

            // Extract EXIF properties
            if let properties = CGImageSourceCopyPropertiesAtIndex(imageSource, 0, nil) as? [String: Any] {
                await extractExifFromProperties(properties)
            }

            // Generate thumbnail with EXIF orientation applied
            let thumbnailOptions: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceThumbnailMaxPixelSize: 400,
                kCGImageSourceCreateThumbnailWithTransform: true  // Apply EXIF orientation
            ]

            if let cgImage = CGImageSourceCreateThumbnailAtIndex(imageSource, 0, thumbnailOptions as CFDictionary) {
                await MainActor.run {
                    #if os(iOS)
                    let uiImage = UIImage(cgImage: cgImage)
                    self.thumbnailImage = Image(uiImage: uiImage)
                    #elseif os(macOS)
                    let nsImage = NSImage(cgImage: cgImage, size: NSSize(width: cgImage.width, height: cgImage.height))
                    self.thumbnailImage = Image(nsImage: nsImage)
                    #endif
                }
            }

        } catch {
            print("Error downloading file for EXIF: \(error)")
        }
    }

    private func loadMediaMetadata() async {
        print("📹 loadMediaMetadata called for: \(target.name)")
        var url: URL?
        var isRemoteURL = false

        if target.isRemote {
            guard let remoteName = target.remoteName else {
                print("❌ No remote name for remote file")
                return
            }
            // For remote files, we need to use rclone serve or HTTP URL
            // Try to construct an HTTP URL
            if let httpURL = getRcloneHTTPURL(remote: remoteName, path: target.path) {
                url = httpURL
                isRemoteURL = true
                print("📹 Using remote URL: \(httpURL)")
            }
        } else {
            url = URL(fileURLWithPath: target.path)
            print("📹 Using local URL: \(url!)")
        }

        guard let mediaURL = url else {
            print("❌ No URL available for media")
            return
        }

        // Create asset with authentication headers for remote URLs
        let asset: AVURLAsset
        if isRemoteURL {
            let password = Rclone.getInstance().sharedPassword
            var headers: [String: String] = [:]
            if !password.isEmpty {
                let loginString = "\(defaultUser):\(password)"
                if let loginData = loginString.data(using: .utf8) {
                    let base64LoginString = loginData.base64EncodedString()
                    headers["Authorization"] = "Basic \(base64LoginString)"
                }
            }
            asset = AVURLAsset.makeForRCStream(url: mediaURL, options: ["AVURLAssetHTTPHeaderFieldsKey": headers])
        } else {
            asset = AVURLAsset.makeForRCStream(url: mediaURL)
        }

        let details = await FileInfoLogic.mediaDetails(of: asset, isAudio: isAudioFile, using: dateFormatter)

        await MainActor.run {
            if let title = details.audioTitle { audioTitle = title }
            if let artist = details.audioArtist { audioArtist = artist }
            if let album = details.audioAlbum { audioAlbum = album }
        }
        if let artwork = details.artworkData {
            await extractAndSetArtwork(from: artwork)
        }

        // Set photo location if we found GPS coordinates in video
        if let coordinate = details.location {
            await MainActor.run {
                self.photoLocation = coordinate
            }
            await reverseGeocode(coordinate: coordinate)
        }

        await MainActor.run {
            mediaDetails = details.items
        }
    }

    private func getRcloneHTTPURL(remote: String, path: String) -> URL? {
        FileInfoLogic.rcloneHTTPURL(base: Rclone.getInstance().appRcUrl, remote: remote, path: path)
    }

    private func formatDuration(_ seconds: Double) -> String { FileInfoLogic.formatDuration(seconds) }

    private func loadLocalThumbnail() async {
        let url = URL(fileURLWithPath: target.path)

        // Use ImageIO for proper EXIF orientation handling
        guard let imageSource = CGImageSourceCreateWithURL(url as CFURL, nil) else {
            return
        }

        let thumbnailOptions: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: 400,
            kCGImageSourceCreateThumbnailWithTransform: true  // Apply EXIF orientation
        ]

        guard let cgImage = CGImageSourceCreateThumbnailAtIndex(imageSource, 0, thumbnailOptions as CFDictionary) else {
            return
        }

        await MainActor.run {
            #if os(iOS)
            let uiImage = UIImage(cgImage: cgImage)
            self.thumbnailImage = Image(uiImage: uiImage)
            #elseif os(macOS)
            let nsImage = NSImage(cgImage: cgImage, size: NSSize(width: cgImage.width, height: cgImage.height))
            self.thumbnailImage = Image(nsImage: nsImage)
            #endif
        }
    }

    private func loadLocalVideoThumbnail() async {
        let url = URL(fileURLWithPath: target.path)
        await setupVideoPlayer(from: url, withAuth: false)
    }

    private func loadRemoteVideoThumbnail() async {
        guard let remoteName = target.remoteName else { return }
        guard let downloadURL = getRcloneHTTPURL(remote: remoteName, path: target.path) else {
            return
        }

        // For videos, we can use AVAsset directly with the HTTP URL (with auth)
        await setupVideoPlayer(from: downloadURL, withAuth: true)
    }

    private func setupVideoPlayer(from url: URL, withAuth: Bool) async {
        let asset: AVURLAsset
        if withAuth {
            let password = Rclone.getInstance().sharedPassword
            var headers: [String: String] = [:]
            if !password.isEmpty {
                let loginString = "\(defaultUser):\(password)"
                if let loginData = loginString.data(using: .utf8) {
                    let base64LoginString = loginData.base64EncodedString()
                    headers["Authorization"] = "Basic \(base64LoginString)"
                }
            }
            asset = AVURLAsset.makeForRCStream(url: url, options: ["AVURLAssetHTTPHeaderFieldsKey": headers])
        } else {
            asset = AVURLAsset.makeForRCStream(url: url)
        }

        // Create player item and player
        let playerItem = AVPlayerItem(asset: asset)
        let player = AVPlayer(playerItem: playerItem)

        // For audio files, set up duration and time observer
        if isAudioFile {
            // Load duration
            do {
                let duration = try await asset.load(.duration)
                let seconds = CMTimeGetSeconds(duration)
                if seconds.isFinite && seconds > 0 {
                    await MainActor.run {
                        self.audioDuration = seconds
                    }
                }
            } catch {
                print("Failed to load audio duration: \(error)")
            }

            // Add periodic time observer
            let interval = CMTime(seconds: 0.5, preferredTimescale: 600)
            let observer = player.addPeriodicTimeObserver(forInterval: interval, queue: .main) { [weak player] time in
                guard let player = player else { return }
                let currentTime = CMTimeGetSeconds(time)
                if currentTime.isFinite {
                    // Update on main thread - this is called on main queue already
                    Task { @MainActor in
                        self.audioCurrentTime = currentTime
                    }
                }
                // Check if playback ended
                if let duration = player.currentItem?.duration {
                    let durationSeconds = CMTimeGetSeconds(duration)
                    if durationSeconds.isFinite && currentTime >= durationSeconds - 0.1 {
                        Task { @MainActor in
                            self.isPlayingAudio = false
                        }
                    }
                }
            }
            await MainActor.run {
                self.audioTimeObserver = observer
            }
        }

        await MainActor.run {
            self.avPlayer = player
        }
    }

    /// Extract artwork data and set it as the audioArtwork image
    private func extractAndSetArtwork(from data: Data) async {
        #if os(iOS)
        if let uiImage = UIImage(data: data) {
            await MainActor.run {
                self.audioArtwork = Image(uiImage: uiImage)
            }
        }
        #elseif os(macOS)
        if let nsImage = NSImage(data: data) {
            await MainActor.run {
                self.audioArtwork = Image(nsImage: nsImage)
            }
        }
        #endif
    }

    private func calculateFolderSize() {
        guard target.isRemote, let remote = target.remoteName else {
            // For local folders, calculate directly
            if !target.isRemote {
                calculateLocalFolderSize()
            }
            return
        }

        isCalculatingSize = true

        Task {
            let fs = "\(remote):\(target.path)"
            let params: [String: Any] = ["fs": fs]

            guard let jsonData = try? JSONSerialization.data(withJSONObject: params) else {
                await MainActor.run {
                    isCalculatingSize = false
                }
                return
            }

            Rclone.getInstance().request(
                queryString: "operations/size",
                jsonData: jsonData,
                timeout: 300,
                decodeAs: SizeResponse.self
            ) { response, error in
                DispatchQueue.main.async {
                    isCalculatingSize = false
                    if let response = response {
                        calculatedSize = response.bytes
                    } else if let error = error {
                        print("Failed to calculate size: \(error)")
                    }
                }
            }
        }
    }

    private func calculateLocalFolderSize() {
        isCalculatingSize = true
        let path = target.path

        Task.detached(priority: .background) {
            let url = URL(fileURLWithPath: path)
            let calculatedTotal = FileInfoLogic.folderSize(at: url)

            await MainActor.run {
                calculatedSize = calculatedTotal
                isCalculatingSize = false
            }
        }
    }

    private func formatSize(_ bytes: Int64) -> String { FileInfoLogic.formatSize(bytes) }

    private func formatDate(_ isoString: String) -> String {
        FileInfoLogic.formatDate(isoString, using: dateFormatter)
    }

    private func reverseGeocode(coordinate: CLLocationCoordinate2D) async {
        let location = CLLocation(latitude: coordinate.latitude, longitude: coordinate.longitude)

        guard let request = MKReverseGeocodingRequest(location: location) else {
            return
        }

        do {
            let mapItems = try await request.mapItems
            guard let mapItem = mapItems.first else { return }

            // Use the short address if available, otherwise fall back to name
            var locationString: String?
            if let address = mapItem.address {
                locationString = address.shortAddress
            }
            if locationString == nil || locationString?.isEmpty == true {
                locationString = mapItem.name
            }

            await MainActor.run {
                locationName = locationString
            }
        } catch {
            // Geocoding failed - location name will remain nil
        }
    }

    private func openInMaps(coordinate: CLLocationCoordinate2D) {
        let location = CLLocation(latitude: coordinate.latitude, longitude: coordinate.longitude)
        let mapItem = MKMapItem(location: location, address: nil)
        mapItem.name = "Photo Location"
        mapItem.openInMaps(launchOptions: [
            MKLaunchOptionsMapCenterKey: NSValue(mkCoordinate: coordinate),
            MKLaunchOptionsMapSpanKey: NSValue(mkCoordinateSpan: MKCoordinateSpan(latitudeDelta: 0.01, longitudeDelta: 0.01))
        ])
    }
}

// MARK: - Size Response

struct SizeResponse: Decodable {
    let bytes: Int64
    let count: Int64?
}

// MARK: - Info Row View

struct InfoRow: View {
    let label: String
    let value: String

    var body: some View {
        HStack {
            Text(label)
                .foregroundColor(.secondary)
            Spacer()
            Text(value)
                .textSelection(.enabled)
        }
    }
}

// MARK: - Preview

#Preview {
    FileInfoView(target: FileInfoTarget(
        name: "example.jpg",
        path: "/Photos/example.jpg",
        size: 1024000,
        modTime: "2024-01-15T10:30:45Z",
        mimeType: "image/jpeg",
        isDir: false,
        isRemote: true,
        remoteName: "GoogleDrive"
    ))
}
