import AppKit
import SwiftUI

struct PhotoViewerView: View {
    @ObservedObject var model: BrowserModel
    @ObservedObject var rotation: PhotoRotationController
    @StateObject private var optionKey = OptionKeyMonitor()
    @ViewState private var image: NSImage?
    @ViewState private var loadedKey: String?
    @ViewState private var loadedURL: URL?
    /// The grid thumbnail of a photo that had none cached, shown until the photo is decoded.
    @ViewState private var preview: (url: URL, image: NSImage)?
    @ViewState private var showFullScreenInfo = false
    /// The image key that has been loading longer than `PhotoLoadingIndicator.delay`.
    @ViewState private var slowImageKey: String?
    @ViewState private var overlayRevision = 0

    var body: some View {
        GeometryReader { geometry in
            let decodeSize = displayDecodeSize(in: geometry.size)
            let photo = model.selectedPhoto
            let imageKey = "\(photo?.url.path ?? "")|\(photo.map { "\($0.signature.cacheIdentity)" } ?? "")|\(decodeSize)|\(model.imageRevision)"
            let visibleImage = photo.flatMap { model.imagePipeline.cachedImage(for: $0, size: decodeSize) }
                ?? (loadedKey == imageKey ? image : nil)
            let previewImage = photo.flatMap {
                model.imagePipeline.cachedImage(for: $0, maxPixel: model.gridThumbnailPixelSize)
                    ?? (preview?.url == $0.url ? preview?.image : nil)
            }
            let fallbackImage = loadedURL == photo?.url ? image : nil
            // Still decoding: what is on screen, if anything, is a stand-in at a lower resolution.
            let isLoading = photo != nil && visibleImage == nil && loadedKey != imageKey
            let showsLoading = isLoading && slowImageKey == imageKey
            ZStack {
                Color.black
                if let photo, let image = visibleImage ?? fallbackImage ?? previewImage {
                    ZoomablePhotoView(image: image, photoID: photo.url,
                                      actualSize: model.zoomToActualSize,
                                      zoomScale: model.zoomScale,
                                      isOriginal: decodeSize.isOriginal && visibleImage != nil,
                                      isFullScreen: model.isFullScreen,
                                      onZoom: model.setZoomScale,
                                      onDoubleClick: model.toggleZoom)
                        .clipped()
                } else if showsLoading {
                    ProgressView().tint(.white)
                }
                if let message = model.wrapMessage {
                    Text(message)
                        .font(.callout.weight(.medium))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                        .background(.black.opacity(0.72), in: Capsule())
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
                        .allowsHitTesting(false)
                }
            }
            .overlay(alignment: .bottom) {
                if (!model.isFullScreen || showFullScreenInfo), let photo = model.selectedPhoto {
                    HStack(spacing: 12) {
                        Text(photo.name).lineLimit(1).truncationMode(.middle)
                        Spacer()
                        if let date = model.selectedDisplayDate {
                            Text(date, format: .dateTime.year().month().day())
                        }
                        Text("\(model.selectedIndex + 1) of \(model.photos.count)")
                            .monospacedDigit()
                    }
                    .font(.caption)
                    .foregroundStyle(.white)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                    .background(.black.opacity(0.68))
                }
            }
            .overlay(alignment: .topLeading) {
                ZStack {
                    if showsLoading, (fallbackImage ?? previewImage) != nil {
                        PhotoLoadingIndicator()
                            .padding(12)
                            .transition(.opacity)
                    }
                }
                .animation(.easeInOut(duration: 0.2), value: showsLoading)
            }
            .overlay(alignment: .topTrailing) {
                if !model.isFullScreen || showFullScreenInfo {
                    zoomControls
                        .font(.caption)
                        .foregroundStyle(.white)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 8)
                        .background(.black.opacity(0.68), in: RoundedRectangle(cornerRadius: 8))
                        .padding(12)
                }
            }
            .onContinuousHover { phase in
                if model.isFullScreen, case .active = phase { revealFullScreenInfo() }
            }
            .onChange(of: model.selectedURL) { _, _ in
                if model.isFullScreen { revealFullScreenInfo() }
            }
            .task(id: "\(photo?.url.path ?? "")|\(model.imageRevision)|\(model.isSingleView || model.isFullScreen)") {
                await rotation.evaluate(model.isSingleView || model.isFullScreen ? photo?.url : nil)
            }
            .task(id: imageKey) {
                // Most photos decode before this, so the indicator only appears for slow ones,
                // such as a cloud file still downloading, instead of flickering on every step.
                try? await Task.sleep(for: PhotoLoadingIndicator.delay)
                // Only write while still loading, so a photo that has decoded is not redrawn for nothing.
                if !Task.isCancelled, loadedKey != imageKey { slowImageKey = imageKey }
            }
            .task(id: "\(imageKey)|\(model.isSingleView)|\(model.isFullScreen)") {
                guard model.isSingleView || model.isFullScreen, let photo else { return }
                let pipeline = model.imagePipeline
                let thumbnailSize = DecodeSize(maxPixel: model.gridThumbnailPixelSize)
                let needsPreview = pipeline.cachedImage(for: photo, size: decodeSize) == nil
                    && pipeline.cachedImage(for: photo, size: thumbnailSize) == nil
                async let current = pipeline.image(for: photo, size: decodeSize)
                let previewSize = decodeSize.isOriginal ? fitSize(in: geometry.size) : decodeSize
                pipeline.prefetch(prefetchRequests(photoSize: previewSize, thumbnailSize: thumbnailSize))
                if needsPreview {
                    // A thumbnail decodes in a tenth of the time, so show it rather than nothing.
                    // Requested after the photo, it runs first: the newest request does.
                    let thumbnail = await pipeline.image(for: photo, size: thumbnailSize)
                    if !Task.isCancelled, let thumbnail { preview = (photo.url, thumbnail) }
                }
                let loaded = await current
                if !Task.isCancelled {
                    loadedKey = imageKey
                    loadedURL = photo.url
                    image = loaded
                }
            }
        }
    }

    private func displayDecodeSize(in size: CGSize) -> DecodeSize {
        guard !model.zoomToActualSize && model.zoomScale == 1 else { return .original }
        return fitSize(in: size)
    }

    private var zoomControls: some View {
        HStack(spacing: 6) {
            Button { model.zoomOut() } label: { Image(systemName: "minus.magnifyingglass") }
                .disabled(!model.zoomToActualSize && model.zoomScale <= 1)
                .help("Zoom out (⌘−)")
                .accessibilityLabel("Zoom out")
            Text(model.zoomToActualSize
                 ? "\(Int(model.zoomScale * 100))% actual"
                 : model.zoomScale == 1 ? "Fit" : "\(Int(model.zoomScale * 100))% fit")
                .monospacedDigit()
                .frame(minWidth: 70)
            Button { model.zoomIn() } label: { Image(systemName: "plus.magnifyingglass") }
                .disabled(model.zoomScale >= 8)
                .help("Zoom in (⌘+)")
                .accessibilityLabel("Zoom in")
            Button { model.resetZoom() } label: { Text("Fit") }
                .disabled(!model.zoomToActualSize && model.zoomScale == 1)
                .help("Fit photo to window (⌘0)")
            Button { model.toggleZoom() } label: { Text("1:1") }
                .help("Toggle actual size (Z)")
            Divider().frame(height: 14)
            rotateButton
        }
        .buttonStyle(.borderless)
    }

    @ViewBuilder private var rotateButton: some View {
        let url = model.selectedURL
        if rotation.isRotating {
            ProgressView().controlSize(.mini).tint(.white)
                .frame(width: 16)
                .help("Rotating “\(rotation.rotatingURL?.lastPathComponent ?? "")”…")
                .accessibilityLabel("Rotating photo")
        } else {
            let direction = RotationDirection.forOptionKey(optionKey.isPressed)
            Button {
                guard let url else { return }
                // Read the modifiers at click time; the published flag only drives the icon.
                let direction = RotationDirection.forCurrentModifiers
                Task { await rotation.rotate(url, direction, in: model) }
            } label: { Image(systemName: direction.systemImage) }
                .disabled(!rotation.canRotate(url))
                .help(rotateHelp(for: url, direction))
                .accessibilityLabel(direction.title)
        }
    }

    private func rotateHelp(for url: URL?, _ direction: RotationDirection) -> String {
        switch rotation.status(for: url) {
        case .supported:
            direction == .clockwise
                ? "Rotate right 90° and save to the original file"
                : "Rotate left 90° and save to the original file (hold ⌥ to rotate right)"
        case .unsupported(let reason): reason
        case nil: "Checking whether this photo can be rotated…"
        }
    }

    private func fitSize(in size: CGSize) -> DecodeSize {
        PhotoViewSizing.fitSize(in: size, isFullScreen: model.isFullScreen)
    }

    /// The photos to decode ahead, nearest first: four in the direction of the last step, then one
    /// behind for stepping back. Looking further ahead didn't help holding an arrow key: decoding
    /// was already as fast as the machine allowed, and it only used more memory.
    private func nearbyPhotos(_ offsets: [Int]) -> [Photo] {
        let photos = model.photos
        guard photos.count > 1 else { return [] }
        let index = model.selectedIndex
        let direction = model.stepDirection
        var seen: Set<URL> = []
        return offsets.map { $0 * direction }.compactMap { offset in
            let neighbor = photos[(index + offset + photos.count) % photos.count]
            guard neighbor.url != photos[index].url, seen.insert(neighbor.url).inserted else { return nil }
            return neighbor
        }
    }

    /// What to decode ahead, most important first: the next photo, then grid thumbnails, so
    /// stepping faster than photos decode shows a preview instead of nothing, then the rest of the
    /// photos. Thumbnails of the next two and previous one cover a first quick step; while an
    /// arrow key is held, the next eight and previous two. At a browsing pace the photos are ready
    /// in time, and decoding ten thumbnails per step slowed them down by 28%.
    private func prefetchRequests(photoSize: DecodeSize, thumbnailSize: DecodeSize) -> [(photo: Photo, size: DecodeSize)] {
        let next = nearbyPhotos([1]).map { (photo: $0, size: photoSize) }
        let thumbnailOffsets = model.isSteppingQuickly ? [1, 2, 3, 4, 5, 6, 7, 8, -1, -2] : [1, 2, -1]
        let thumbnails = nearbyPhotos(thumbnailOffsets).map { (photo: $0, size: thumbnailSize) }
        let rest = nearbyPhotos([2, 3, 4, -1]).map { (photo: $0, size: photoSize) }
        return next + thumbnails + rest
    }

    private func revealFullScreenInfo() {
        showFullScreenInfo = true
        overlayRevision += 1
        let revision = overlayRevision
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(1.5))
            if overlayRevision == revision { showFullScreenInfo = false }
        }
    }
}

/// Tells the user that the photo on screen is a lower-resolution stand-in, such as the grid
/// thumbnail, while the photo itself still decodes or downloads.
struct PhotoLoadingIndicator: View {
    /// How long a photo may take before the indicator appears. Photos on disk decode well within it.
    static let delay: Duration = .milliseconds(500)

    var body: some View {
        HStack(spacing: 6) {
            ProgressView().controlSize(.mini).tint(.white)
            Text("Loading full resolution…")
        }
        .font(.caption)
        .foregroundStyle(.white)
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(.black.opacity(0.68), in: RoundedRectangle(cornerRadius: 8))
        .allowsHitTesting(false)
        .accessibilityElement(children: .combine)
    }
}

/// The size photos are decoded at to fill the photo view at fit. The grid, which has the photo
/// view's size, uses it to decode the selected photo before it is opened.
enum PhotoViewSizing {
    /// The photo view's area inside the canvas's margin, in pixels. Each side is rounded up to 256
    /// pixels, so resizing the window a little reuses decoded photos, and is at least 1024.
    static func fitSize(in size: CGSize, isFullScreen: Bool) -> DecodeSize {
        let scale = NSScreen.main?.backingScaleFactor ?? 2
        let inset: CGFloat = isFullScreen ? 0 : 12
        func pixels(_ points: CGFloat) -> Int {
            max(1024, Int(ceil(max(1, points - 2 * inset) * scale / 256)) * 256)
        }
        return DecodeSize(width: pixels(size.width), height: pixels(size.height))
    }
}

struct PhotoDetailsView: View {
    let photo: Photo
    let captureDate: Date?
    @ViewState private var details: PhotoDetails?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 15) {
                row("Name", photo.name)
                row("Date", (captureDate ?? photo.modifiedAt).map {
                    DateFormatter.localizedString(from: $0, dateStyle: .medium, timeStyle: .short)
                } ?? "Unknown")
                row("Date source", captureDate == nil ? "File modification" : "Capture metadata")
                row("Dimensions", details?.dimensions ?? "…")
                row("Size", details?.fileSize ?? "…")
                row("Format", details?.format ?? "…")
                row("Path", photo.url.path)
            }
            .padding(14)
        }
        .task(id: "\(photo.url.path)|\(photo.signature.cacheIdentity)") {
            details = nil
            let url = photo.url
            details = await VolumeIO.run(.metadata, on: url) { PhotoDetails.read(url) }
        }
    }

    private func row(_ label: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(label).font(.caption).foregroundStyle(.secondary)
            Text(value).font(.callout).textSelection(.enabled)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}
