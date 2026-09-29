import AppKit
import ImageIO

@MainActor
final class ImagePipeline {
    static let shared = ImagePipeline()
    private let cache = NSCache<NSString, NSImage>()
    private var inFlight: [String: Task<CGImage?, Never>] = [:]
    private var generation = 0
    private var prefetchRevision = 0

    private init() {
        cache.totalCostLimit = 384 * 1024 * 1024
    }

    func clear() {
        generation += 1
        prefetchRevision += 1
        cache.removeAllObjects()
        inFlight.removeAll()
    }

    func cachedImage(at url: URL, maxPixel: Int) -> NSImage? {
        cache.object(forKey: cacheKey(url, maxPixel) as NSString)
    }

    func prefetch(_ urls: [URL], maxPixel: Int) {
        prefetchRevision += 1
        let revision = prefetchRevision
        for url in urls {
            guard cachedImage(at: url, maxPixel: maxPixel) == nil,
                  inFlight[cacheKey(url, maxPixel)] == nil else { continue }
            Task(priority: .utility) {
                try? await Task.sleep(for: .milliseconds(50))
                guard revision == prefetchRevision else { return }
                _ = await image(at: url, maxPixel: maxPixel, priority: .utility)
            }
        }
    }

    func image(at url: URL, maxPixel: Int, priority: TaskPriority = .userInitiated) async -> NSImage? {
        let key = cacheKey(url, maxPixel)
        if let cached = cache.object(forKey: key as NSString) { return cached }
        let currentGeneration = generation
        let decode: Task<CGImage?, Never>
        if let pending = inFlight[key] {
            decode = pending
        } else {
            decode = Task.detached(priority: priority) { Self.decode(url, maxPixel: maxPixel) }
            inFlight[key] = decode
        }
        let decoded = await decode.value
        guard currentGeneration == generation else { return nil }
        if let cached = cache.object(forKey: key as NSString) { return cached }
        inFlight[key] = nil
        guard let decoded else { return nil }
        let image = NSImage(cgImage: decoded, size: NSSize(width: decoded.width, height: decoded.height))
        cache.setObject(image, forKey: key as NSString, cost: decoded.width * decoded.height * 4)
        return image
    }

    private func cacheKey(_ url: URL, _ maxPixel: Int) -> String {
        "\(url.path)|\(maxPixel)"
    }

    nonisolated private static func decode(_ url: URL, maxPixel: Int) -> CGImage? {
        let options = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let source = CGImageSourceCreateWithURL(url as CFURL, options) else { return nil }
        let cgImage: CGImage?
        if maxPixel > 0 {
            let thumbnailOptions: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: maxPixel,
                kCGImageSourceShouldCacheImmediately: true
            ]
            cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, thumbnailOptions as CFDictionary)
        } else {
            cgImage = CGImageSourceCreateImageAtIndex(source, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary)
        }
        return cgImage
    }
}
