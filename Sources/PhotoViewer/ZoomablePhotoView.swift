import AppKit
import SwiftUI

struct ZoomablePhotoView: NSViewRepresentable {
    let image: NSImage
    let photoID: URL
    let actualSize: Bool
    let zoomScale: Double
    let isOriginal: Bool
    let isFullScreen: Bool
    let onZoom: (Double) -> Void
    let onDoubleClick: () -> Void

    func makeNSView(context: Context) -> PhotoCanvasView {
        let view = PhotoCanvasView()
        view.wantsLayer = true
        view.layer?.masksToBounds = true
        return view
    }

    func updateNSView(_ view: PhotoCanvasView, context: Context) {
        view.configure(image: image, photoID: photoID, actualSize: actualSize,
                       zoomScale: zoomScale, isOriginal: isOriginal,
                       isFullScreen: isFullScreen, onZoom: onZoom,
                       onDoubleClick: onDoubleClick)
    }
}

final class PhotoCanvasView: NSView {
    private var photoImage: NSImage?
    private var photoID: URL?
    private var actualSize = false
    private var zoomScale = 1.0
    private var isOriginal = false
    private var isFullScreen = false
    private var displayScale: CGFloat = 1
    private var imageOrigin: CGPoint = .zero
    private var previousSize: CGSize = .zero
    private var dragPoint: CGPoint?
    private var pinchCompletion: DispatchWorkItem?
    private var onZoom: ((Double) -> Void)?
    private var onDoubleClick: (() -> Void)?

    override var isFlipped: Bool { true }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        updateLayout(anchorAtCursor: false)
    }

    override func layout() {
        super.layout()
        updateLayout(anchorAtCursor: false)
    }

    func configure(image: NSImage, photoID: URL, actualSize: Bool,
                   zoomScale: Double, isOriginal: Bool, isFullScreen: Bool,
                   onZoom: @escaping (Double) -> Void,
                   onDoubleClick: @escaping () -> Void) {
        self.onZoom = onZoom
        self.onDoubleClick = onDoubleClick
        let newPhoto = self.photoID != photoID
        let imageChanged = photoImage !== image
        let zoomChanged = self.actualSize != actualSize || self.zoomScale != zoomScale
            || self.isOriginal != isOriginal || self.isFullScreen != isFullScreen
        self.photoImage = image
        self.photoID = photoID
        self.actualSize = actualSize
        self.zoomScale = zoomScale
        self.isOriginal = isOriginal
        self.isFullScreen = isFullScreen
        if newPhoto {
            pinchCompletion?.cancel()
            imageOrigin = .zero
            displayScale = 0
        }
        if newPhoto || imageChanged || zoomChanged {
            updateLayout(anchorAtCursor: zoomChanged && !newPhoto && !imageChanged)
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        NSGraphicsContext.saveGraphicsState()
        NSBezierPath(rect: bounds).addClip()
        defer { NSGraphicsContext.restoreGraphicsState() }
        NSColor.black.setFill()
        bounds.fill()
        guard let photoImage else { return }
        let imageRect = CGRect(origin: imageOrigin,
                               size: CGSize(width: photoImage.size.width * displayScale,
                                            height: photoImage.size.height * displayScale))
        photoImage.draw(in: imageRect, from: .zero, operation: .copy, fraction: 1,
                        respectFlipped: true, hints: nil)
    }

    override func magnify(with event: NSEvent) {
        guard let photoImage, !(actualSize && !isOriginal) else { return }
        let anchor = convert(event.locationInWindow, from: nil)
        let nextScale = min(maximumScale(), max(minimumScale(), displayScale * (1 + event.magnification)))
        setDisplayScale(nextScale, around: anchor, imageSize: photoImage.size)
        pinchCompletion?.cancel()
        if event.phase == .ended || event.phase == .cancelled {
            pinchCompletion = nil
            onZoom?(Double(displayScale / baseScale()))
            return
        }
        let completion = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.onZoom?(Double(self.displayScale / self.baseScale()))
        }
        pinchCompletion = completion
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(400), execute: completion)
    }

    override func scrollWheel(with event: NSEvent) {
        guard let photoImage else { return }
        imageOrigin.x += event.scrollingDeltaX
        imageOrigin.y += event.scrollingDeltaY
        imageOrigin = constrainedOrigin(imageOrigin, imageSize: photoImage.size, scale: displayScale)
        needsDisplay = true
    }

    override func mouseDown(with event: NSEvent) {
        if event.clickCount == 2 {
            onDoubleClick?()
            dragPoint = nil
        } else {
            dragPoint = convert(event.locationInWindow, from: nil)
        }
    }

    override func mouseDragged(with event: NSEvent) {
        guard let photoImage, let dragPoint else { return }
        let point = convert(event.locationInWindow, from: nil)
        imageOrigin.x += point.x - dragPoint.x
        imageOrigin.y += point.y - dragPoint.y
        imageOrigin = constrainedOrigin(imageOrigin, imageSize: photoImage.size, scale: displayScale)
        self.dragPoint = point
        needsDisplay = true
    }

    override func mouseUp(with event: NSEvent) { dragPoint = nil }

    private func updateLayout(anchorAtCursor: Bool) {
        guard let photoImage, bounds.width > 0, bounds.height > 0 else { return }
        let anchor = anchorAtCursor ? cursorPoint() : CGPoint(x: bounds.midX, y: bounds.midY)
        let oldImageSize = previousSize == .zero ? photoImage.size : previousSize
        let oldPoint = displayScale > 0
            ? CGPoint(x: (anchor.x - imageOrigin.x) / (oldImageSize.width * displayScale),
                      y: (anchor.y - imageOrigin.y) / (oldImageSize.height * displayScale))
            : CGPoint(x: 0.5, y: 0.5)
        displayScale = baseScale() * CGFloat(zoomScale)
        imageOrigin = CGPoint(x: anchor.x - oldPoint.x * photoImage.size.width * displayScale,
                              y: anchor.y - oldPoint.y * photoImage.size.height * displayScale)
        imageOrigin = constrainedOrigin(imageOrigin, imageSize: photoImage.size, scale: displayScale)
        previousSize = photoImage.size
        needsDisplay = true
    }

    private func cursorPoint() -> CGPoint {
        guard let window else { return CGPoint(x: bounds.midX, y: bounds.midY) }
        let point = convert(window.mouseLocationOutsideOfEventStream, from: nil)
        return bounds.contains(point) ? point : CGPoint(x: bounds.midX, y: bounds.midY)
    }

    private func baseScale() -> CGFloat {
        guard let photoImage, photoImage.size.width > 0, photoImage.size.height > 0 else { return 1 }
        if actualSize && isOriginal { return 1 / (window?.backingScaleFactor ?? 2) }
        let inset: CGFloat = isFullScreen ? 0 : 12
        return min(max(1, bounds.width - 2 * inset) / photoImage.size.width,
                   max(1, bounds.height - 2 * inset) / photoImage.size.height)
    }

    private func minimumScale() -> CGFloat { baseScale() * (actualSize ? 0.25 : 1) }
    private func maximumScale() -> CGFloat { baseScale() * 8 }

    private func setDisplayScale(_ scale: CGFloat, around anchor: CGPoint, imageSize: CGSize) {
        guard displayScale > 0 else { return }
        let origin = PhotoZoomGeometry.originAfterZoom(imageOrigin, from: displayScale,
                                                        to: scale, around: anchor)
        displayScale = scale
        imageOrigin = constrainedOrigin(origin, imageSize: imageSize, scale: scale)
        needsDisplay = true
    }

    private func constrainedOrigin(_ origin: CGPoint, imageSize: CGSize, scale: CGFloat) -> CGPoint {
        let width = imageSize.width * scale
        let height = imageSize.height * scale
        return CGPoint(x: width <= bounds.width ? (bounds.width - width) / 2
                       : min(0, max(bounds.width - width, origin.x)),
                       y: height <= bounds.height ? (bounds.height - height) / 2
                       : min(0, max(bounds.height - height, origin.y)))
    }
}

enum PhotoZoomGeometry {
    static func originAfterZoom(_ origin: CGPoint, from oldScale: CGFloat,
                                to newScale: CGFloat, around anchor: CGPoint) -> CGPoint {
        CGPoint(x: anchor.x - (anchor.x - origin.x) / oldScale * newScale,
                y: anchor.y - (anchor.y - origin.y) / oldScale * newScale)
    }
}
