import AppKit
import SwiftUI

struct PhotoViewerView: View {
    @ObservedObject var model: BrowserModel
    @ObservedObject var rotation: PhotoRotationController
    @StateObject private var optionKey = OptionKeyMonitor()
    @State private var image: NSImage?
    @State private var loadedKey: String?
    @State private var loadedURL: URL?
    @State private var showFullScreenInfo = false
    @State private var overlayRevision = 0

    var body: some View {
        GeometryReader { geometry in
            let maxPixel = displayPixelSize(in: geometry.size)
            let photo = model.selectedPhoto
            let imageKey = "\(photo?.url.path ?? "")|\(photo.map { "\($0.signature.cacheIdentity)" } ?? "")|\(maxPixel)|\(model.imageRevision)"
            let visibleImage = photo.flatMap { model.imagePipeline.cachedImage(for: $0, maxPixel: maxPixel) }
                ?? (loadedKey == imageKey ? image : nil)
            let previewImage = photo.flatMap {
                model.imagePipeline.cachedImage(for: $0, maxPixel: model.gridThumbnailPixelSize)
            }
            let fallbackImage = loadedURL == photo?.url ? image : nil
            ZStack {
                Color.black
                if let photo, let image = visibleImage ?? fallbackImage ?? previewImage {
                    ZoomablePhotoView(image: image, photoID: photo.url,
                                      actualSize: model.zoomToActualSize,
                                      zoomScale: model.zoomScale,
                                      isOriginal: maxPixel == 0 && visibleImage != nil,
                                      isFullScreen: model.isFullScreen,
                                      onZoom: model.setZoomScale,
                                      onDoubleClick: model.toggleZoom)
                        .clipped()
                } else {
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
            .task(id: "\(imageKey)|\(model.isSingleView)|\(model.isFullScreen)") {
                guard model.isSingleView || model.isFullScreen, let photo else { return }
                let nearby = nearbyPhotos()
                async let current = model.imagePipeline.image(for: photo, maxPixel: maxPixel)
                let previewPixelSize = maxPixel == 0 ? fitPixelSize(in: geometry.size) : maxPixel
                model.imagePipeline.prefetch(nearby, maxPixel: previewPixelSize)
                let loaded = await current
                if !Task.isCancelled {
                    loadedKey = imageKey
                    loadedURL = photo.url
                    image = loaded
                }
            }
        }
    }

    private func displayPixelSize(in size: CGSize) -> Int {
        guard !model.zoomToActualSize && model.zoomScale == 1 else { return 0 }
        return fitPixelSize(in: size)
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

    private func fitPixelSize(in size: CGSize) -> Int {
        let scale = NSScreen.main?.backingScaleFactor ?? 2
        let pixels = max(size.width, size.height) * scale
        return max(1024, Int(ceil(pixels / 512) * 512))
    }

    private func nearbyPhotos() -> [Photo] {
        let photos = model.photos
        guard photos.count > 1 else { return [] }
        let index = model.selectedIndex
        var seen: Set<URL> = []
        return [1, 2, 3, -1].compactMap { offset in
            let neighbor = photos[(index + offset + photos.count) % photos.count]
            guard neighbor.url != photos[index].url, seen.insert(neighbor.url).inserted else { return nil }
            return neighbor
        }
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

struct PhotoDetailsView: View {
    let photo: Photo
    let captureDate: Date?
    @State private var details: PhotoDetails?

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
            details = await PhotoFileIO.run { PhotoDetails.read(url) }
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
