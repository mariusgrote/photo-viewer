import AppKit
import SwiftUI

struct PhotoViewerView: View {
    @ObservedObject var model: BrowserModel
    @State private var image: NSImage?
    @State private var showFullScreenInfo = false
    @State private var overlayRevision = 0

    var body: some View {
        GeometryReader { geometry in
            ZStack {
                Color.black
                if let image {
                    if model.zoomToActualSize {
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
            .task(id: "\(model.selectedURL?.path ?? "")|\(model.zoomToActualSize)|\(Int(geometry.size.width))|\(Int(geometry.size.height))|\(model.isSingleView)|\(model.isFullScreen)|\(model.imageRevision)") {
                image = nil
                guard model.isSingleView || model.isFullScreen,
                      let photo = model.selectedPhoto else { return }
                let pixelSize = model.zoomToActualSize ? 0 : max(Int(max(geometry.size.width, geometry.size.height) * 2), 1000)
                let loaded = await ImagePipeline.shared.image(at: photo.url, maxPixel: pixelSize)
                if !Task.isCancelled { image = loaded }
            }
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
