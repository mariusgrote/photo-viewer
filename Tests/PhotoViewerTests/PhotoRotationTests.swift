import AppKit
import CoreVideo
import ImageIO
import UniformTypeIdentifiers
import XCTest
@testable import PhotoViewer

final class PhotoRotationTests: XCTestCase {
    private var folder: URL!

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("rotation-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder.path)
        try? FileManager.default.removeItem(at: folder)
    }

    // MARK: Orientation math

    func testClockwiseRotationComposesAllEightOrientations() {
        let expected = [1: 6, 6: 3, 3: 8, 8: 1, 2: 7, 7: 4, 4: 5, 5: 2]
        for (from, to) in expected { XCTAssertEqual(ExifOrientation.rotatedClockwise(from), to, "from \(from)") }
        for orientation in 1...8 {
            var value = orientation
            for _ in 0..<4 { value = ExifOrientation.rotatedClockwise(value)! }
            XCTAssertEqual(value, orientation)
        }
        XCTAssertNil(ExifOrientation.rotatedClockwise(0))
        XCTAssertNil(ExifOrientation.rotatedClockwise(9))
    }

    /// Renders each orientation through ImageIO (as the viewer does) and checks the result
    /// equals the previous rendering turned 90° clockwise, including mirrored orientations.
    func testRotatedFileRendersAsPreviousRenderingTurnedClockwise() throws {
        for orientation in 1...8 {
            let url = try writeJPEG("o\(orientation).jpg", properties: [kCGImagePropertyOrientation: orientation])
            let before = try renderedQuadrants(url)
            XCTAssertEqual(try PhotoRotation.rotate(at: url), ExifOrientation.rotatedClockwise(orientation))
            let after = try renderedQuadrants(url)
            XCTAssertEqual(after.size, CGSize(width: before.size.height, height: before.size.width), "o\(orientation)")
            // Turning clockwise moves bottom-left to top-left, top-left to top-right, and so on.
            XCTAssertEqual(after.colors, [before.colors[2], before.colors[0], before.colors[3], before.colors[1]],
                           "o\(orientation)")
        }
    }

    func testCounterclockwiseRotationUndoesClockwiseForAllEightOrientations() {
        for orientation in 1...8 {
            let left = ExifOrientation.rotated(orientation, .counterclockwise)
            XCTAssertEqual(left.flatMap(ExifOrientation.rotatedClockwise), orientation, "from \(orientation)")
        }
        XCTAssertNil(ExifOrientation.rotated(9, .counterclockwise))
    }

    func testRotatedFileRendersAsPreviousRenderingTurnedCounterclockwise() throws {
        for orientation in 1...8 {
            let url = try writeJPEG("l\(orientation).jpg", properties: [kCGImagePropertyOrientation: orientation])
            let before = try renderedQuadrants(url)
            XCTAssertEqual(try PhotoRotation.rotate(at: url, .counterclockwise),
                           ExifOrientation.rotated(orientation, .counterclockwise))
            let after = try renderedQuadrants(url)
            XCTAssertEqual(after.size, CGSize(width: before.size.height, height: before.size.width), "l\(orientation)")
            // Turning counterclockwise moves top-right to top-left, bottom-right to top-right, and so on.
            XCTAssertEqual(after.colors, [before.colors[1], before.colors[3], before.colors[0], before.colors[2]],
                           "l\(orientation)")
        }
    }

    // MARK: Lossless evidence

    func testJPEGRotationOnlyChangesOrientationAndKeepsPayloadMetadataAndFileAttributes() throws {
        let url = try writeJPEG("camera.jpg", properties: [
            kCGImagePropertyOrientation: 6,
            kCGImagePropertyExifDictionary: [kCGImagePropertyExifDateTimeOriginal: "2021:07:04 10:11:12",
                                             kCGImagePropertyExifUserComment: "Holiday"],
            kCGImagePropertyTIFFDictionary: [kCGImagePropertyTIFFMake: "TestCam", kCGImagePropertyTIFFOrientation: 6],
            kCGImagePropertyGPSDictionary: [kCGImagePropertyGPSLatitude: 52.5, kCGImagePropertyGPSLatitudeRef: "N"],
            kCGImagePropertyIPTCDictionary: [kCGImagePropertyIPTCKeywords: ["beach"]]
        ])
        try FileManager.default.setAttributes([.posixPermissions: 0o640], ofItemAtPath: url.path)
        XCTAssertEqual(setxattr(url.path, "com.example.tag", "kept", 4, 0, 0), 0)
        let original = try Data(contentsOf: url)
        let originalProperties = try properties(url)

        XCTAssertEqual(try PhotoRotation.rotate(at: url), 3)

        let rotated = try Data(contentsOf: url)
        XCTAssertEqual(JPEGSegments.parse(rotated)?.preserved, JPEGSegments.parse(original)?.preserved)
        // An existing orientation tag is patched in place: exactly one byte differs.
        XCTAssertEqual(rotated.count, original.count)
        XCTAssertEqual(zip(original, rotated).filter { $0 != $1 }.count, 1)

        var rotatedProperties = try properties(url)
        XCTAssertEqual(rotatedProperties[kCGImagePropertyOrientation] as? Int, 3)
        XCTAssertEqual(rotatedProperties[kCGImagePropertyProfileName] as? String, "Display P3")
        let exif = rotatedProperties[kCGImagePropertyExifDictionary] as? [CFString: Any]
        XCTAssertEqual(exif?[kCGImagePropertyExifDateTimeOriginal] as? String, "2021:07:04 10:11:12")
        rotatedProperties[kCGImagePropertyOrientation] = originalProperties[kCGImagePropertyOrientation]
        var tiff = rotatedProperties[kCGImagePropertyTIFFDictionary] as? [CFString: Any]
        tiff?[kCGImagePropertyTIFFOrientation] = 6
        rotatedProperties[kCGImagePropertyTIFFDictionary] = tiff
        XCTAssertEqual(rotatedProperties as NSDictionary, originalProperties as NSDictionary)

        let permissions = try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int
        XCTAssertEqual(permissions, 0o640)
        var buffer = [UInt8](repeating: 0, count: 8)
        XCTAssertEqual(getxattr(url.path, "com.example.tag", &buffer, buffer.count, 0, 0), 4)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path), ["camera.jpg"])
    }

    func testJPEGWithoutOrientationGainsItWithoutTouchingImageData() throws {
        let url = try writeImage("plain.jpg", type: .jpeg, properties: [
            kCGImagePropertyExifDictionary: [kCGImagePropertyExifDateTimeOriginal: "2019:01:01 00:00:00"]
        ], colorSpace: CGColorSpace.sRGB)
        let original = try Data(contentsOf: url)
        XCTAssertEqual(try PhotoRotation.rotate(at: url), 6)
        let rotated = try Data(contentsOf: url)
        XCTAssertEqual(JPEGSegments.parse(rotated)?.preserved, JPEGSegments.parse(original)?.preserved)
        let rotatedProperties = try properties(url)
        XCTAssertEqual(rotatedProperties[kCGImagePropertyOrientation] as? Int, 6)
        let exif = rotatedProperties[kCGImagePropertyExifDictionary] as? [CFString: Any]
        XCTAssertEqual(exif?[kCGImagePropertyExifDateTimeOriginal] as? String, "2019:01:01 00:00:00")
    }

    func testWideGamutJPEGWithoutOrientationIsNotGivenAnSRGBClaim() throws {
        let url = try writeJPEG("p3.jpg", properties: [:])
        let before = try Data(contentsOf: url)
        if case .supported = PhotoRotation.support(at: url) {
            XCTFail("A known unsupported wide-gamut JPEG must disable Rotate")
        }
        XCTAssertThrowsError(try PhotoRotation.rotate(at: url)) {
            guard case .verificationFailed = $0 as? PhotoRotationError else { return XCTFail("\($0)") }
        }
        XCTAssertEqual(try Data(contentsOf: url), before)
    }

    func testProgressiveJPEGKeepsEveryScan() throws {
        let url = try writeJPEG("progressive.jpg", properties: [
            kCGImagePropertyJFIFDictionary: [kCGImagePropertyJFIFIsProgressive: true],
            kCGImagePropertyOrientation: 2
        ])
        let original = try Data(contentsOf: url)
        XCTAssertGreaterThan(JPEGSegments.parse(original)?.preserved.filter { $0.starts(with: [0xFF, 0xDA]) }.count ?? 0, 1)
        XCTAssertEqual(try PhotoRotation.rotate(at: url), 7)
        XCTAssertEqual(JPEGSegments.parse(try Data(contentsOf: url))?.preserved, JPEGSegments.parse(original)?.preserved)
    }

    func testJPEGGainMapAfterEndOfImageIsKept() throws {
        let url = folder.appendingPathComponent("hdr.jpg")
        let destination = try XCTUnwrap(CGImageDestinationCreateWithURL(url as CFURL, UTType.jpeg.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, try quadrantImage(), [kCGImagePropertyOrientation: 1] as CFDictionary)
        let width = 40, height = 20
        let metadata = CGImageMetadataCreateMutable()
        CGImageMetadataRegisterNamespaceForPrefix(metadata, "http://ns.apple.com/HDRGainMap/1.0/" as CFString,
                                                  "HDRGainMap" as CFString, nil)
        CGImageMetadataSetValueWithPath(metadata, nil, "HDRGainMap:HDRGainMapVersion" as CFString, 65536 as CFNumber)
        let info: [CFString: Any] = [
            kCGImageAuxiliaryDataInfoData: Data((0..<(width * height)).map { UInt8($0 % 256) }),
            kCGImageAuxiliaryDataInfoDataDescription: [
                kCGImagePropertyWidth: width, kCGImagePropertyHeight: height, kCGImagePropertyBytesPerRow: width,
                kCGImagePropertyPixelFormat: kCVPixelFormatType_OneComponent8
            ] as [CFString: Any],
            kCGImageAuxiliaryDataInfoMetadata: metadata
        ]
        CGImageDestinationAddAuxiliaryDataInfo(destination, kCGImageAuxiliaryDataTypeHDRGainMap, info as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        let original = try Data(contentsOf: url)
        let trailing = try XCTUnwrap(JPEGSegments.parse(original)?.preserved.last)
        XCTAssertGreaterThan(trailing.count, 2, "fixture should carry data after EOI")

        XCTAssertEqual(try PhotoRotation.rotate(at: url), 6)

        XCTAssertEqual(JPEGSegments.parse(try Data(contentsOf: url))?.preserved, JPEGSegments.parse(original)?.preserved)
        let source = try XCTUnwrap(CGImageSourceCreateWithURL(url as CFURL, nil))
        XCTAssertNotNil(CGImageSourceCopyAuxiliaryDataInfoAtIndex(source, 0, kCGImageAuxiliaryDataTypeHDRGainMap))
    }

    func testVerifierRejectsChangedImageData() throws {
        let url = try writeJPEG("verify.jpg", properties: [kCGImagePropertyOrientation: 1])
        let original = try Data(contentsOf: url)
        let rotated = try PhotoRotation.rotatedData(original)
        XCTAssertNoThrow(try PhotoRotation.verify(original: original, rotated: rotated.data, expectedOrientation: 6))

        var corrupted = rotated.data
        let scanStart = try XCTUnwrap(corrupted.indices.dropLast().first { corrupted[$0] == 0xFF && corrupted[$0 + 1] == 0xDA })
        corrupted[scanStart + 20] ^= 0x01
        XCTAssertThrowsError(try PhotoRotation.verify(original: original, rotated: corrupted, expectedOrientation: 6))

        // A re-encoded JPEG with the right orientation must still be rejected.
        let source = try XCTUnwrap(CGImageSourceCreateWithData(original as CFData, nil))
        let image = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
        let reencoded = NSMutableData()
        let destination = try XCTUnwrap(CGImageDestinationCreateWithData(reencoded, UTType.jpeg.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image, [kCGImagePropertyOrientation: 6,
                                                        kCGImageDestinationLossyCompressionQuality: 0.5] as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        XCTAssertThrowsError(try PhotoRotation.verify(original: original, rotated: reencoded as Data, expectedOrientation: 6))
        XCTAssertThrowsError(try PhotoRotation.verify(original: original, rotated: rotated.data, expectedOrientation: 8))
    }

    // MARK: Rejection and safety

    func testUnsupportedFormatsAreRejectedAndLeftUntouched() throws {
        var urls: [URL] = []
        for (name, type) in [("p.png", UTType.png), ("p.heic", .heic), ("p.tiff", .tiff), ("p.bmp", .bmp)] {
            urls.append(try writeImage(name, type: type, properties: [kCGImagePropertyOrientation: 1]))
        }
        let gif = folder.appendingPathComponent("animated.gif")
        let destination = try XCTUnwrap(CGImageDestinationCreateWithURL(gif as CFURL, UTType.gif.identifier as CFString, 2, nil))
        CGImageDestinationAddImage(destination, try quadrantImage(), nil)
        CGImageDestinationAddImage(destination, try quadrantImage(), nil)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        urls.append(gif)
        let truncated = folder.appendingPathComponent("truncated.jpg")
        let jpeg = try Data(contentsOf: try writeJPEG("full.jpg", properties: [:]))
        try jpeg.prefix(jpeg.count / 2).write(to: truncated)
        urls.append(truncated)
        let misnamed = folder.appendingPathComponent("png-named.jpg")
        try Data(contentsOf: urls[0]).write(to: misnamed)
        urls.append(misnamed)

        for url in urls {
            let before = try Data(contentsOf: url)
            if url != truncated, case .supported = PhotoRotation.support(at: url) {
                XCTFail("\(url.lastPathComponent) should be unsupported")
            }
            XCTAssertThrowsError(try PhotoRotation.rotate(at: url), url.lastPathComponent)
            XCTAssertEqual(try Data(contentsOf: url), before, url.lastPathComponent)
        }
        XCTAssertFalse(try FileManager.default.contentsOfDirectory(atPath: folder.path).contains { $0.hasPrefix(".") })
    }

    func testExternalChangeDuringRotationKeepsTheExternalVersion() throws {
        let url = try writeJPEG("busy.jpg", properties: [kCGImagePropertyOrientation: 1])
        let external = try Data(contentsOf: try writeJPEG("other.jpg", properties: [kCGImagePropertyOrientation: 3]))
        XCTAssertThrowsError(try PhotoRotation.rotate(at: url) {
            try? external.write(to: url)
        }) { XCTAssertEqual($0 as? PhotoRotationError, .changedDuringRotation) }
        XCTAssertEqual(try Data(contentsOf: url), external)
        XCTAssertFalse(try FileManager.default.contentsOfDirectory(atPath: folder.path).contains { $0.hasPrefix(".") })
    }

    func testReadOnlyFolderFailsSafely() throws {
        let url = try writeJPEG("locked.jpg", properties: [kCGImagePropertyOrientation: 1])
        let before = try Data(contentsOf: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: folder.path)
        XCTAssertThrowsError(try PhotoRotation.rotate(at: url)) {
            guard case .writeFailed = $0 as? PhotoRotationError else { return XCTFail("\($0)") }
        }
        XCTAssertEqual(try Data(contentsOf: url), before)
    }

    // MARK: Controller and caches

    @MainActor
    func testControllerReportsFailureWithoutRefreshing() async throws {
        let model = BrowserModel(defaults: try XCTUnwrap(UserDefaults(suiteName: UUID().uuidString)), restoreOnLaunch: false)
        let controller = PhotoRotationController(rotate: { _, _ in throw PhotoRotationError.changedDuringRotation },
                                                 checkSupport: { _ in .supported })
        let url = folder.appendingPathComponent("a.jpg")
        await controller.evaluate(url)
        XCTAssertTrue(controller.canRotate(url))
        let revision = model.imageRevision
        await controller.rotate(url, .clockwise, in: model)
        XCTAssertFalse(controller.isRotating)
        XCTAssertEqual(model.imageRevision, revision)
        XCTAssertTrue(controller.errorMessage?.contains("a.jpg") == true)
    }

    @MainActor
    func testControllerInvalidatesCachedImagesAfterSuccess() async throws {
        let url = try writeJPEG("cached.jpg", properties: [kCGImagePropertyOrientation: 1])
        let pipeline = ImagePipeline()
        let before = FileSignature.read(url)
        _ = await pipeline.image(at: url, signature: before, maxPixel: 64)
        XCTAssertEqual(pipeline.cachedImage(at: url, signature: before, maxPixel: 64)?.size, NSSize(width: 40, height: 20))

        let model = BrowserModel(defaults: try XCTUnwrap(UserDefaults(suiteName: UUID().uuidString)), restoreOnLaunch: false,
                                 imagePipeline: pipeline)
        let controller = PhotoRotationController()
        await controller.evaluate(url)
        XCTAssertEqual(controller.status(for: url), .supported)
        let revision = model.imageRevision
        await controller.rotate(url, .clockwise, in: model)

        XCTAssertNil(controller.errorMessage)
        XCTAssertEqual(model.imageRevision, revision + 1)
        XCTAssertNil(pipeline.cachedImage(at: url, signature: before, maxPixel: 64))
        let after = FileSignature.read(url)
        XCTAssertNotEqual(after, before)
        let reloaded = await pipeline.image(at: url, signature: after, maxPixel: 64)
        XCTAssertEqual(reloaded?.size, NSSize(width: 20, height: 40))
        XCTAssertEqual(PhotoDetails.read(url).dimensions, "20 × 40")
    }

    // MARK: Fixtures

    private func quadrantImage(colorSpace: CFString = CGColorSpace.displayP3) throws -> CGImage {
        let context = try XCTUnwrap(CGContext(
            data: nil, width: 40, height: 20, bitsPerComponent: 8, bytesPerRow: 0,
            space: try XCTUnwrap(CGColorSpace(name: colorSpace)),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        // CoreGraphics origin is bottom-left; colors listed as top-left, top-right, bottom-left, bottom-right.
        let quadrants: [(CGRect, NSColor)] = [
            (CGRect(x: 0, y: 10, width: 20, height: 10), .red), (CGRect(x: 20, y: 10, width: 20, height: 10), .green),
            (CGRect(x: 0, y: 0, width: 20, height: 10), .blue), (CGRect(x: 20, y: 0, width: 20, height: 10), .white)
        ]
        for (rect, color) in quadrants {
            context.setFillColor(color.cgColor)
            context.fill(rect)
        }
        return try XCTUnwrap(context.makeImage())
    }

    private func writeJPEG(_ name: String, properties: [CFString: Any]) throws -> URL {
        try writeImage(name, type: .jpeg, properties: properties)
    }

    private func writeImage(_ name: String, type: UTType, properties: [CFString: Any],
                            colorSpace: CFString = CGColorSpace.displayP3) throws -> URL {
        let url = folder.appendingPathComponent(name)
        let destination = try XCTUnwrap(CGImageDestinationCreateWithURL(url as CFURL, type.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, try quadrantImage(colorSpace: colorSpace), properties as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        return url
    }

    private func properties(_ url: URL) throws -> [CFString: Any] {
        let source = try XCTUnwrap(CGImageSourceCreateWithURL(url as CFURL, nil))
        return try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any])
    }

    private enum Swatch: Equatable { case red, green, blue, white }
    private struct UnexpectedColor: Error { let description: String }

    private func renderedQuadrants(_ url: URL) throws -> (size: CGSize, colors: [Swatch]) {
        let source = try XCTUnwrap(CGImageSourceCreateWithURL(url as CFURL, nil))
        let image = try XCTUnwrap(CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 40
        ] as CFDictionary))
        let bitmap = NSBitmapImageRep(cgImage: image)
        let width = image.width, height = image.height
        let points = [(width / 4, height / 4), (3 * width / 4, height / 4),
                      (width / 4, 3 * height / 4), (3 * width / 4, 3 * height / 4)]
        let colors = try points.map { x, y -> Swatch in
            let color = try XCTUnwrap(bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB))
            let channels = [color.redComponent, color.greenComponent, color.blueComponent]
            if channels.allSatisfy({ $0 > 0.8 }) { return .white }
            switch channels.firstIndex(of: channels.max()!) {
            case 0: return .red
            case 1: return .green
            case 2: return .blue
            default: throw UnexpectedColor(description: "\(color)")
            }
        }
        return (CGSize(width: width, height: height), colors)
    }
}
