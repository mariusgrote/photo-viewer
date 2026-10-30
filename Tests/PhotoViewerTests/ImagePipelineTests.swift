import AppKit
import ImageIO
import UniformTypeIdentifiers
import XCTest
@testable import PhotoViewer

@MainActor
final class ImagePipelineTests: XCTestCase {
    func testFullResolutionUsesSameOrientationAsPreview() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).jpg")
        defer { try? FileManager.default.removeItem(at: url) }
        let context = try XCTUnwrap(CGContext(
            data: nil, width: 40, height: 20, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        context.setFillColor(NSColor.red.cgColor)
        context.fill(CGRect(x: 0, y: 0, width: 40, height: 10))
        context.setFillColor(NSColor.blue.cgColor)
        context.fill(CGRect(x: 0, y: 10, width: 40, height: 10))
        let destination = try XCTUnwrap(CGImageDestinationCreateWithURL(
            url as CFURL, UTType.jpeg.identifier as CFString, 1, nil
        ))
        CGImageDestinationAddImage(destination, try XCTUnwrap(context.makeImage()),
                                   [kCGImagePropertyOrientation: 3] as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(destination))

        let pipeline = ImagePipeline()
        let signature = FileSignature.read(url)
        let previewResult = await pipeline.image(at: url, signature: signature, maxPixel: 40)
        let originalResult = await pipeline.image(at: url, signature: signature, maxPixel: 0)
        let preview = try XCTUnwrap(previewResult)
        let original = try XCTUnwrap(originalResult)
        let previewBitmap = NSBitmapImageRep(cgImage: try XCTUnwrap(preview.cgImage(forProposedRect: nil,
                                                                                  context: nil, hints: nil)))
        let originalBitmap = NSBitmapImageRep(cgImage: try XCTUnwrap(original.cgImage(forProposedRect: nil,
                                                                                     context: nil, hints: nil)))
        let previewTop = try XCTUnwrap(previewBitmap.colorAt(x: 20, y: 2))
        let originalTop = try XCTUnwrap(originalBitmap.colorAt(x: 20, y: 2))
        let previewBottom = try XCTUnwrap(previewBitmap.colorAt(x: 20, y: 17))
        let originalBottom = try XCTUnwrap(originalBitmap.colorAt(x: 20, y: 17))
        XCTAssertGreaterThan(previewTop.redComponent, previewTop.blueComponent)
        XCTAssertGreaterThan(previewBottom.blueComponent, previewBottom.redComponent)
        XCTAssertEqual(previewTop.redComponent > previewTop.blueComponent,
                       originalTop.redComponent > originalTop.blueComponent)
        XCTAssertEqual(previewBottom.redComponent > previewBottom.blueComponent,
                       originalBottom.redComponent > originalBottom.blueComponent)
    }

    func testPrefetchMakesImageAvailableWithoutAnotherDecode() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).png")
        defer { try? FileManager.default.removeItem(at: url) }
        let context = try XCTUnwrap(CGContext(
            data: nil, width: 32, height: 16, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        context.setFillColor(NSColor.systemBlue.cgColor)
        context.fill(CGRect(x: 0, y: 0, width: 32, height: 16))
        let bitmap = NSBitmapImageRep(cgImage: try XCTUnwrap(context.makeImage()))
        try XCTUnwrap(bitmap.representation(using: .png, properties: [:])).write(to: url)

        let pipeline = ImagePipeline()
        let photo = Photo(url: url, modifiedAt: nil, capturedAt: nil)
        pipeline.prefetch([photo], maxPixel: 64)
        for _ in 0..<100 {
            if pipeline.cachedImage(for: photo, maxPixel: 64) != nil { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        let cached = try XCTUnwrap(pipeline.cachedImage(for: photo, maxPixel: 64))
        XCTAssertEqual(cached.size.width, 32)
        XCTAssertEqual(cached.size.height, 16)
    }
}
