import AppKit
import XCTest
@testable import PhotoViewer

@MainActor
final class ImagePipelineTests: XCTestCase {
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

        let pipeline = ImagePipeline.shared
        pipeline.clear()
        pipeline.prefetch([url], maxPixel: 64)
        for _ in 0..<100 {
            if pipeline.cachedImage(at: url, maxPixel: 64) != nil { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        let cached = try XCTUnwrap(pipeline.cachedImage(at: url, maxPixel: 64))
        XCTAssertEqual(cached.size.width, 32)
        XCTAssertEqual(cached.size.height, 16)
    }
}
