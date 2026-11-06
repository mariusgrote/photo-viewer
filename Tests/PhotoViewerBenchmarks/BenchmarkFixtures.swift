import AppKit
import ImageIO
import UniformTypeIdentifiers
@testable import PhotoViewer

/// Generated photo folders shared by benchmark runs. They are written once to the temporary
/// directory and reused, so only the first run pays for encoding them. Bump `version` whenever
/// the generated content changes, so old fixtures are not compared with new ones.
enum BenchmarkFixtures {
    private static let version = 1
    static let largePhotoCount = 150
    static let smallPhotoCount = 2_000

    private static var root: URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("PhotoViewerBenchmarkFixtures/v\(version)", isDirectory: true)
    }

    /// 3000 × 2000 JPEGs, roughly what a phone or camera produces, for decode benchmarks.
    static func largeFolder() throws -> URL {
        try folder("large", count: largePhotoCount, width: 3000, height: 2000)
    }

    /// 4032 × 3024 JPEGs as a phone takes them, every fourth one portrait, for opening and
    /// stepping through photos in the photo view. More than the grid shows at once, so some
    /// have no thumbnail until scrolled to.
    static func cameraFolder() throws -> URL {
        try folder("camera-48", count: 48, width: 4032, height: 3024, portraitEvery: 4)
    }

    /// Tiny JPEGs with capture dates, for benchmarks dominated by file and metadata access.
    static func smallFolder() throws -> URL {
        try folder("small", count: smallPhotoCount, width: 64, height: 48)
    }

    /// A private copy of the small folder for benchmarks that change files.
    static func copyOfSmallFolder() throws -> URL {
        let copy = FileManager.default.temporaryDirectory
            .appendingPathComponent("PhotoViewerBenchmark-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.copyItem(at: try smallFolder(), to: copy)
        try? FileManager.default.removeItem(at: copy.appendingPathComponent(".complete"))
        return copy
    }

    static func photos(in folder: URL) throws -> [Photo] {
        try PhotoCatalog.scan(folder, sort: .filename, captureDates: CaptureDateCache())
    }

    /// A large in-memory image with detail, so drawing it costs what drawing a real photo costs.
    static func makeImage(width: Int, height: Int, seed: Int = 0) -> CGImage {
        let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        let hue = CGFloat(seed % 12) / 12
        let colors = [NSColor(hue: hue, saturation: 0.7, brightness: 0.9, alpha: 1).cgColor,
                      NSColor(hue: 1 - hue, saturation: 0.5, brightness: 0.3, alpha: 1).cgColor]
        let gradient = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(),
                                  colors: colors as CFArray, locations: [0, 1])!
        context.drawLinearGradient(gradient, start: .zero, end: CGPoint(x: width, y: height), options: [])
        // Stripes and circles give the JPEG encoder real detail to keep.
        var generator = SystemRandomNumberGenerator()
        for index in 0..<80 {
            let gray = CGFloat(index % 7) / 7
            context.setFillColor(CGColor(gray: gray, alpha: 0.35))
            let size = CGFloat(Int.random(in: 20...max(21, width / 6), using: &generator))
            context.fillEllipse(in: CGRect(x: CGFloat(Int.random(in: 0..<width, using: &generator)),
                                           y: CGFloat(Int.random(in: 0..<height, using: &generator)),
                                           width: size, height: size))
        }
        return context.makeImage()!
    }

    private static func folder(_ name: String, count: Int, width: Int, height: Int,
                               portraitEvery: Int? = nil) throws -> URL {
        let folder = root.appendingPathComponent(name, isDirectory: true)
        let marker = folder.appendingPathComponent(".complete")
        if FileManager.default.fileExists(atPath: marker.path) { return folder }
        try? FileManager.default.removeItem(at: folder)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy:MM:dd HH:mm:ss"
        formatter.locale = Locale(identifier: "en_US_POSIX")
        let start = Date(timeIntervalSinceReferenceDate: 700_000_000)
        // Encode in parallel; the large set takes a while on one core.
        let errors = ErrorList()
        DispatchQueue.concurrentPerform(iterations: count) { index in
            do {
                let url = folder.appendingPathComponent(String(format: "IMG_%05d.jpg", index))
                // Capture dates run against filename order, so the two sorts differ.
                let captured = formatter.string(from: start.addingTimeInterval(Double(count - index) * 3_600))
                let portrait = portraitEvery.map { index % $0 == $0 - 1 } ?? false
                try writeJPEG(makeImage(width: portrait ? height : width, height: portrait ? width : height, seed: index),
                              to: url, capturedAt: captured)
            } catch {
                errors.append(error)
            }
        }
        if let error = errors.first { throw error }
        try Data().write(to: marker)
        return folder
    }

    private static func writeJPEG(_ image: CGImage, to url: URL, capturedAt: String) throws {
        guard let destination = CGImageDestinationCreateWithURL(url as CFURL, UTType.jpeg.identifier as CFString,
                                                                1, nil) else {
            throw CocoaError(.fileWriteUnknown)
        }
        let properties: [CFString: Any] = [
            kCGImageDestinationLossyCompressionQuality: 0.85,
            kCGImagePropertyExifDictionary: [kCGImagePropertyExifDateTimeOriginal: capturedAt]
        ]
        CGImageDestinationAddImage(destination, image, properties as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { throw CocoaError(.fileWriteUnknown) }
    }
}

private final class ErrorList: @unchecked Sendable {
    private let lock = NSLock()
    private var errors: [Error] = []
    var first: Error? { lock.withLock { errors.first } }
    func append(_ error: Error) { lock.withLock { errors.append(error) } }
}

/// Writes every fixture folder. `scripts/benchmark.sh` runs this before the benchmarks, so the
/// base and the change, which run at the same time, don't both write them, and neither pays for it.
final class BenchmarkFixtureSetup: BenchmarkCase {
    func testWriteFixtures() throws {
        _ = try BenchmarkFixtures.largeFolder()
        _ = try BenchmarkFixtures.cameraFolder()
        _ = try BenchmarkFixtures.smallFolder()
    }
}
