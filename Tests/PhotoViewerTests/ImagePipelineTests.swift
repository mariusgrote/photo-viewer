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

    func testThumbnailFallsBackToClosestCachedGridSize() async throws {
        let order = DecodeOrder()
        let pipeline = ImagePipeline { url, _ in order.record(url) }
        let photo = Photo(url: Self.url("a.png"), modifiedAt: nil, capturedAt: nil)
        let other = Photo(url: Self.url("b.png"), modifiedAt: nil, capturedAt: nil)
        XCTAssertNil(pipeline.cachedThumbnail(for: photo, maxPixel: 384))

        let small = await pipeline.image(for: photo, maxPixel: 256)
        let large = await pipeline.image(for: photo, maxPixel: 640)
        _ = await pipeline.image(for: photo, maxPixel: ImagePipeline.photoViewPixelSize)
        _ = await pipeline.image(for: other, maxPixel: 384)

        XCTAssertIdentical(pipeline.cachedThumbnail(for: photo, maxPixel: 384), small)
        XCTAssertIdentical(pipeline.cachedThumbnail(for: photo, maxPixel: 512), large)
        // The photo view's image is not a thumbnail.
        XCTAssertIdentical(pipeline.cachedThumbnail(for: photo, maxPixel: 896), large)
        XCTAssertEqual(order.names, ["a.png", "a.png", "a.png", "b.png"])
    }

    func testCancelledRequestDoesNotDecode() async throws {
        let decoder = RecordingDecoder()
        let pipeline = ImagePipeline(decodeLimit: 1, decoder: { decoder.decode($0, maxPixel: $1.longerSide) })
        decoder.hold("busy.jpg")
        let busy = Task { await pipeline.image(at: Self.url("busy.jpg"), signature: nil, maxPixel: 64) }
        await waitUntil { decoder.count("busy.jpg") == 1 }
        let scrolledAway = Task { await pipeline.image(at: Self.url("gone.jpg"), signature: nil, maxPixel: 64) }
        try await Task.sleep(for: .milliseconds(50))
        scrolledAway.cancel()
        try await Task.sleep(for: .milliseconds(50))
        decoder.release("busy.jpg")

        let busyImage = await busy.value
        let scrolledAwayImage = await scrolledAway.value
        XCTAssertNotNil(busyImage)
        XCTAssertNil(scrolledAwayImage)
        XCTAssertEqual(decoder.count("gone.jpg"), 0)
    }

    func testNewestRequestDecodesFirst() async throws {
        let order = DecodeOrder()
        let gate = DispatchSemaphore(value: 0)
        let pipeline = ImagePipeline(decodeLimit: 1) { url, _ in
            if url.lastPathComponent == "busy.jpg" { gate.wait() }
            return order.record(url)
        }
        let busy = Task { await pipeline.image(at: Self.url("busy.jpg"), signature: nil, maxPixel: 64) }
        try await Task.sleep(for: .milliseconds(50))
        let older = Task { await pipeline.image(at: Self.url("older.jpg"), signature: nil, maxPixel: 64) }
        try await Task.sleep(for: .milliseconds(50))
        let newer = Task { await pipeline.image(at: Self.url("newer.jpg"), signature: nil, maxPixel: 64) }
        try await Task.sleep(for: .milliseconds(50))
        gate.signal()
        _ = await (busy.value, older.value, newer.value)

        XCTAssertEqual(order.names, ["busy.jpg", "newer.jpg", "older.jpg"])
    }

    func testPhotoOnScreenDecodesBeforeNewerPrefetches() async throws {
        let order = DecodeOrder()
        let gate = DispatchSemaphore(value: 0)
        let pipeline = ImagePipeline(decodeLimit: 1) { url, _ in
            if url.lastPathComponent == "busy.jpg" { gate.wait() }
            return order.record(url)
        }
        let busy = Task { await pipeline.image(at: Self.url("busy.jpg"), signature: nil, maxPixel: 64) }
        try await Task.sleep(for: .milliseconds(50))
        let shown = Task { await pipeline.image(at: Self.url("shown.jpg"), signature: nil, maxPixel: 64) }
        try await Task.sleep(for: .milliseconds(50))
        let prefetched = Task {
            await pipeline.image(at: Self.url("next.jpg"), signature: nil, maxPixel: 64, priority: .utility)
        }
        try await Task.sleep(for: .milliseconds(50))
        gate.signal()
        _ = await (busy.value, shown.value, prefetched.value)

        XCTAssertEqual(order.names, ["busy.jpg", "shown.jpg", "next.jpg"])
    }

    func testPhotosOnAStuckDriveDoNotHoldUpOthers() async throws {
        let gate = DispatchSemaphore(value: 0)
        let cloud = NSHomeDirectory() + "/Library/CloudStorage/Test-\(UUID().uuidString)"
        let pipeline = ImagePipeline(decodeLimit: 1) { url, _ in
            if url.path.hasPrefix(cloud) { gate.wait() }
            return CGContext(data: nil, width: 2, height: 2, bitsPerComponent: 8, bytesPerRow: 0,
                             space: CGColorSpaceCreateDeviceRGB(),
                             bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)?.makeImage()
        }
        let stuck = Photo(url: URL(fileURLWithPath: cloud + "/a.jpg"), modifiedAt: nil, capturedAt: nil)
        let local = Photo(url: URL(fileURLWithPath: "/tmp/a.jpg"), modifiedAt: nil, capturedAt: nil)
        let waiting = Task { await pipeline.image(for: stuck, maxPixel: 256) }
        try await Task.sleep(for: .milliseconds(50))

        let image = await pipeline.image(for: local, maxPixel: 256)
        XCTAssertNotNil(image)
        gate.signal()
        _ = await waiting.value
    }

    func testRequestJoiningAnAbandonedDecodeStillGetsTheImage() async throws {
        let decoder = RecordingDecoder()
        let pipeline = ImagePipeline(decodeLimit: 1, decoder: { decoder.decode($0, maxPixel: $1.longerSide) })
        decoder.hold("busy.jpg")
        let busy = Task { await pipeline.image(at: Self.url("busy.jpg"), signature: nil, maxPixel: 64) }
        await waitUntil { decoder.count("busy.jpg") == 1 }
        let abandoned = Task { await pipeline.image(at: Self.url("photo.jpg"), signature: nil, maxPixel: 64) }
        try await Task.sleep(for: .milliseconds(50))
        abandoned.cancel()
        // Scrolled back before the cancellation reached the decode.
        let returned = Task { await pipeline.image(at: Self.url("photo.jpg"), signature: nil, maxPixel: 64) }
        try await Task.sleep(for: .milliseconds(50))
        decoder.release("busy.jpg")

        _ = await busy.value
        _ = await abandoned.value
        let image = await returned.value
        XCTAssertNotNil(image)
        XCTAssertEqual(decoder.count("photo.jpg"), 1)
    }

    func testPrefetchCancelsPhotosNoLongerNearby() async throws {
        let decoder = RecordingDecoder()
        let pipeline = ImagePipeline(decodeLimit: 1, decoder: { decoder.decode($0, maxPixel: $1.longerSide) })
        decoder.hold("busy.jpg")
        let busy = Task { await pipeline.image(at: Self.url("busy.jpg"), signature: nil, maxPixel: 64) }
        await waitUntil { decoder.count("busy.jpg") == 1 }
        let far = Photo(url: Self.url("far.jpg"), modifiedAt: nil, capturedAt: nil)
        let near = Photo(url: Self.url("near.jpg"), modifiedAt: nil, capturedAt: nil)
        pipeline.prefetch([far, near], maxPixel: 64)
        try await Task.sleep(for: .milliseconds(100))
        pipeline.prefetch([near], maxPixel: 64)
        try await Task.sleep(for: .milliseconds(50))
        decoder.release("busy.jpg")
        _ = await busy.value

        await waitUntil { pipeline.cachedImage(for: near, maxPixel: 64) != nil }
        XCTAssertNotNil(pipeline.cachedImage(for: near, maxPixel: 64))
        XCTAssertEqual(decoder.count("near.jpg"), 1)
        XCTAssertEqual(decoder.count("far.jpg"), 0)
    }

    func testInvalidatingSeveralFilesPostsOneNotification() throws {
        let pipeline = ImagePipeline()
        var received: [[ImageFileChange]] = []
        let observer = NotificationCenter.default.addObserver(forName: .imageFileDidChange, object: pipeline,
                                                              queue: nil) { notification in
            received.append(notification.userInfo?["changes"] as? [ImageFileChange] ?? [])
        }
        defer { NotificationCenter.default.removeObserver(observer) }
        let urls = (0..<3).map { URL(fileURLWithPath: "/tmp/changed-\($0).jpg") }

        pipeline.invalidate(urls.map { ImageFileChange(url: $0, signature: nil) })

        XCTAssertEqual(received.count, 1)
        XCTAssertEqual(received.first?.map(\.url), urls)
    }

    func testDeletedFileDropsItsPendingDecode() async throws {
        let decoder = RecordingDecoder()
        let pipeline = ImagePipeline(decoder: { decoder.decode($0, maxPixel: $1.longerSide) })
        let url = URL(fileURLWithPath: "/tmp/deleted.jpg")
        let signature = FileSignature(modifiedAt: Date(timeIntervalSince1970: 1), size: 1)
        decoder.hold("deleted.jpg")
        let first = Task { await pipeline.image(at: url, signature: signature, maxPixel: 64) }
        for _ in 0..<100 where decoder.count("deleted.jpg") == 0 { try await Task.sleep(for: .milliseconds(10)) }

        pipeline.invalidate([ImageFileChange(url: url, signature: nil)])
        decoder.release("deleted.jpg")
        _ = await first.value
        _ = await pipeline.image(at: url, signature: signature, maxPixel: 64)

        // The dropped decode is not joined or cached, so the second request reads the file again.
        XCTAssertEqual(decoder.count("deleted.jpg"), 2)
    }

    func testDecodeSizeFitsPhotoInsideBox() {
        let wide = DecodeSize(width: 2400, height: 1600)
        XCTAssertEqual(wide.fittedLongerSide(width: 4032, height: 3024), 2134)
        XCTAssertEqual(wide.fittedLongerSide(width: 3024, height: 4032), 1600)
        XCTAssertEqual(wide.fittedLongerSide(width: 800, height: 600), 800)
        XCTAssertEqual(DecodeSize(maxPixel: 384).fittedLongerSide(width: 4032, height: 3024), 384)
        XCTAssertEqual(DecodeSize.original.fittedLongerSide(width: 4032, height: 3024), 4032)
        XCTAssertEqual(DecodeSize(maxPixel: 384).description, "384")
        XCTAssertEqual(wide.description, "2400x1600")
    }

    func testDecodesPortraitPhotoToFitWideBox() throws {
        // Stored landscape and turned upright by its orientation, as cameras save portraits.
        let url = try Self.writeJPEG(width: 2400, height: 1800, orientation: 6)
        defer { try? FileManager.default.removeItem(at: url) }

        let image = try XCTUnwrap(ImagePipeline.decode(url, size: DecodeSize(width: 2000, height: 1000)))

        XCTAssertEqual(image.width, 750)
        XCTAssertEqual(image.height, 1000)
    }

    func testPhotoViewImagesAreConvertedToDisplayColorSpace() async throws {
        let url = try Self.writeJPEG(width: 2400, height: 1800, orientation: 1)
        defer { try? FileManager.default.removeItem(at: url) }
        let pipeline = ImagePipeline()
        let displaySpace = try XCTUnwrap(CGColorSpace(name: CGColorSpace.displayP3))
        pipeline.displayColorSpace = displaySpace
        let signature = FileSignature.read(url)

        let photoViewResult = await pipeline.image(at: url, signature: signature, size: DecodeSize(width: 1200, height: 1200))
        let thumbnailResult = await pipeline.image(at: url, signature: signature, maxPixel: 256)
        let photoView = try XCTUnwrap(photoViewResult?.cgImage(forProposedRect: nil, context: nil, hints: nil))
        let thumbnail = try XCTUnwrap(thumbnailResult?.cgImage(forProposedRect: nil, context: nil, hints: nil))

        XCTAssertEqual(photoView.colorSpace, displaySpace)
        XCTAssertEqual(photoView.width, 1200)
        // Grid thumbnails stay as decoded; converting them cost more than it saved.
        XCTAssertNotEqual(thumbnail.colorSpace, displaySpace)
    }

    func testPrefetchDecodesNearestPhotoFirst() async throws {
        let order = DecodeOrder()
        let gate = DispatchSemaphore(value: 0)
        let pipeline = ImagePipeline(decodeLimit: 1) { url, _ in
            if url.lastPathComponent == "busy.jpg" { gate.wait() }
            return order.record(url)
        }
        let busy = Task { await pipeline.image(at: Self.url("busy.jpg"), signature: nil, maxPixel: 64) }
        try await Task.sleep(for: .milliseconds(50))
        let photos = ["next.jpg", "after.jpg", "previous.jpg"].map {
            Photo(url: Self.url($0), modifiedAt: nil, capturedAt: nil)
        }
        pipeline.prefetch(photos, maxPixel: 64)
        try await Task.sleep(for: .milliseconds(50))
        gate.signal()
        _ = await busy.value
        await waitUntil { order.names.count == 4 }

        XCTAssertEqual(order.names, ["busy.jpg", "next.jpg", "after.jpg", "previous.jpg"])
    }

    private static func writeJPEG(width: Int, height: Int, orientation: Int) throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).jpg")
        let context = try XCTUnwrap(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                              bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                              bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        context.setFillColor(NSColor.orange.cgColor)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let destination = try XCTUnwrap(CGImageDestinationCreateWithURL(url as CFURL, UTType.jpeg.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, try XCTUnwrap(context.makeImage()),
                                   [kCGImagePropertyOrientation: orientation] as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        return url
    }

    private static func url(_ name: String) -> URL {
        URL(fileURLWithPath: "/tmp/ImagePipelineTests").appendingPathComponent(name)
    }

    private func waitUntil(_ condition: () -> Bool) async {
        for _ in 0..<150 {
            if condition() { return }
            try? await Task.sleep(for: .milliseconds(20))
        }
    }
}

private final class DecodeOrder: @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [String] = []
    var names: [String] { lock.withLock { recorded } }

    func record(_ url: URL) -> CGImage? {
        lock.withLock { recorded.append(url.lastPathComponent) }
        let context = CGContext(data: nil, width: 2, height: 2, bitsPerComponent: 8, bytesPerRow: 0,
                                space: CGColorSpaceCreateDeviceRGB(),
                                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        return context?.makeImage()
    }
}
