import AppKit
import XCTest
@testable import PhotoViewer

@MainActor
final class PhotoCanvasViewTests: XCTestCase {
    func testShowsPhotoUprightInALayer() throws {
        let (view, window) = makeCanvas(image: try twoToneImage(width: 400, height: 200))
        defer { window.close() }

        XCTAssertTrue(view.drawsWithLayer)
        let bitmap = try render(view)
        // Fitted inside the 12-point inset: 352 × 176 at y = 12, so the halves meet at y = 100.
        let top = try color(bitmap, x: 200, y: 50, in: view)
        let bottom = try color(bitmap, x: 200, y: 150, in: view)
        let margin = try color(bitmap, x: 200, y: 4, in: view)
        XCTAssertEqual(view.imageFrame, CGRect(x: 24, y: 12, width: 352, height: 176))
        XCTAssertGreaterThan(top.redComponent, 0.7)
        XCTAssertLessThan(top.blueComponent, 0.3)
        XCTAssertGreaterThan(bottom.blueComponent, 0.7)
        XCTAssertLessThan(bottom.redComponent, 0.3)
        XCTAssertLessThan(margin.redComponent + margin.greenComponent + margin.blueComponent, 0.1)
    }

    func testPanningMovesThePhotoLayer() throws {
        let (view, window) = makeCanvas(image: try twoToneImage(width: 2000, height: 1000),
                                        actualSize: true)
        defer { window.close() }
        let before = view.imageFrame
        let cgEvent = try XCTUnwrap(CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 2,
                                            wheel1: -40, wheel2: -60, wheel3: 0))
        view.scrollWheel(with: try XCTUnwrap(NSEvent(cgEvent: cgEvent)))

        XCTAssertNotEqual(view.imageFrame.origin, before.origin)
        XCTAssertEqual(view.imageFrame.size, before.size)
        let layerFrame = try XCTUnwrap(view.layer?.sublayers?.first?.frame)
        XCTAssertEqual(layerFrame, view.imageFrame)
    }

    func testPhotoTooLargeForALayerIsDrawn() throws {
        let width = PhotoCanvasView.maximumLayerPixels + 1
        let context = try XCTUnwrap(CGContext(data: nil, width: width, height: 2, bitsPerComponent: 8,
                                              bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        let (view, window) = makeCanvas(image: try XCTUnwrap(context.makeImage()))
        defer { window.close() }

        XCTAssertFalse(view.drawsWithLayer)
        XCTAssertNotNil(try render(view))
    }

    private func makeCanvas(image: CGImage, actualSize: Bool = false) -> (PhotoCanvasView, NSWindow) {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 200),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let view = PhotoCanvasView(frame: NSRect(x: 0, y: 0, width: 400, height: 200))
        window.contentView = view
        view.configure(image: NSImage(cgImage: image, size: NSSize(width: image.width, height: image.height)),
                       photoID: URL(fileURLWithPath: "/tmp/canvas.jpg"), actualSize: actualSize,
                       zoomScale: 1, isOriginal: actualSize, isFullScreen: false,
                       onZoom: { _ in }, onDoubleClick: {})
        view.layoutSubtreeIfNeeded()
        return (view, window)
    }

    /// Red top half, blue bottom half, as a viewer shows it.
    private func twoToneImage(width: Int, height: Int) throws -> CGImage {
        let context = try XCTUnwrap(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                              bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        // Core Graphics puts y = 0 at the bottom.
        context.setFillColor(NSColor.blue.cgColor)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height / 2))
        context.setFillColor(NSColor.red.cgColor)
        context.fill(CGRect(x: 0, y: height / 2, width: width, height: height - height / 2))
        return try XCTUnwrap(context.makeImage())
    }

    /// Renders the view as AppKit draws it into a window.
    private func render(_ view: PhotoCanvasView) throws -> NSBitmapImageRep {
        let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: bitmap)
        return bitmap
    }

    /// The colour at a point in view coordinates, whatever the bitmap's pixel density.
    private func color(_ bitmap: NSBitmapImageRep, x: CGFloat, y: CGFloat, in view: NSView) throws -> NSColor {
        let scaleX = CGFloat(bitmap.pixelsWide) / view.bounds.width
        let scaleY = CGFloat(bitmap.pixelsHigh) / view.bounds.height
        return try XCTUnwrap(bitmap.colorAt(x: Int(x * scaleX), y: Int(y * scaleY)))
    }
}
