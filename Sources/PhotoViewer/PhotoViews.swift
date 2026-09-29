import AppKit
import SwiftUI

struct PhotoViewerView: View {
    @ObservedObject var model: BrowserModel
    @State private var image: NSImage?
    @State private var loadedKey: String?
    @State private var showFullScreenInfo = false
    @State private var overlayRevision = 0

    var body: some View {
        GeometryReader { geometry in
            let maxPixel = displayPixelSize(in: geometry.size)
            let photo = model.selectedPhoto
            let imageKey = "\(photo?.url.path ?? "")|\(maxPixel)|\(model.imageRevision)"
            let visibleImage = photo.flatMap { ImagePipeline.shared.cachedImage(at: $0.url, maxPixel: maxPixel) }
                ?? (loadedKey == imageKey ? image : nil)
            let previewImage = photo.flatMap {
                ImagePipeline.shared.cachedImage(at: $0.url, maxPixel: Int(model.thumbnailSize * 2))
            }
            ZStack {
                Color.black
                if let image = visibleImage ?? previewImage {
                    if model.zoomToActualSize && visibleImage != nil {
                        ScrollView([.horizontal, .vertical]) {
                            let scale = NSScreen.main?.backingScaleFactor ?? 2
                            Image(nsImage: image)
                                .resizable()
                                .frame(width: image.size.width / scale,
                                       height: image.size.height / scale)
                                .frame(minWidth: geometry.size.width, minHeight: geometry.size.height)
                        }
                    } else {
                        Image(nsImage: image)
                            .resizable()
                            .scaledToFit()
                            .padding(model.isFullScreen ? 0 : 12)
                    }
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
            .onTapGesture(count: 2) { model.toggleZoom() }
            .onContinuousHover { phase in
                if model.isFullScreen, case .active = phase { revealFullScreenInfo() }
            }
            .onChange(of: model.selectedURL) { _, _ in
                if model.isFullScreen { revealFullScreenInfo() }
            }
            .task(id: "\(imageKey)|\(model.isSingleView)|\(model.isFullScreen)") {
                guard model.isSingleView || model.isFullScreen, let photo else { return }
                let nearby = nearbyPhotoURLs()
                async let current = ImagePipeline.shared.image(at: photo.url, maxPixel: maxPixel)
                let previewPixelSize = model.zoomToActualSize ? fitPixelSize(in: geometry.size) : maxPixel
                ImagePipeline.shared.prefetch(nearby, maxPixel: previewPixelSize)
                let loaded = await current
                if !Task.isCancelled {
                    loadedKey = imageKey
                    image = loaded
                }
            }
        }
    }

    private func displayPixelSize(in size: CGSize) -> Int {
        guard !model.zoomToActualSize else { return 0 }
        return fitPixelSize(in: size)
    }

    private func fitPixelSize(in size: CGSize) -> Int {
        let scale = NSScreen.main?.backingScaleFactor ?? 2
        let pixels = max(size.width, size.height) * scale
        return max(1024, Int(ceil(pixels / 512) * 512))
    }

    private func nearbyPhotoURLs() -> [URL] {
        let photos = model.photos
        guard photos.count > 1 else { return [] }
        let index = model.selectedIndex
        var seen: Set<URL> = []
        return [1, 2, 3, -1].compactMap { offset in
            let neighbor = photos[(index + offset + photos.count) % photos.count].url
            guard neighbor != photos[index].url, seen.insert(neighbor).inserted else { return nil }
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
        .task(id: photo.url) {
            details = nil
            details = await Task.detached(priority: .utility) { PhotoDetails.read(photo.url) }.value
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
