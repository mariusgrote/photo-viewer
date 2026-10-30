import AppKit
import ImageIO

private actor DecodeLimiter {
    private let limit: Int
    private var active = 0
    private var waiters: [CheckedContinuation<Void, Never>] = []

    init(limit: Int) { self.limit = limit }

    func acquire() async {
        if active < limit {
            active += 1
            return
        }
        await withCheckedContinuation { waiters.append($0) }
    }

    func release() {
        if waiters.isEmpty { active -= 1 }
        else { waiters.removeFirst().resume() }
    }
}

@MainActor
final class ImagePipeline {
    static let shared = ImagePipeline()
    private static let decodeLimiter = DecodeLimiter(limit: 4)
    private let cache = NSCache<NSString, NSImage>()
    private var inFlight: [String: Task<CGImage?, Never>] = [:]
    private var cachedKeys: [String: Set<String>] = [:]
    private var urlRevisions: [String: Int] = [:]
    private var generation = 0
    private var prefetchRevision = 0

    private init() {
        cache.totalCostLimit = 384 * 1024 * 1024
    }

    func clear() {
        generation += 1
        prefetchRevision += 1
        inFlight.values.forEach { $0.cancel() }
        cache.removeAllObjects()
        inFlight.removeAll()
        cachedKeys.removeAll()
        urlRevisions.removeAll()
    }

    /// Drops every cached size of one file, e.g. after its contents changed on disk.
    func invalidate(_ url: URL) {
        urlRevisions[url.path, default: 0] += 1
        for key in cachedKeys.removeValue(forKey: url.path) ?? [] {
            cache.removeObject(forKey: key as NSString)
            inFlight.removeValue(forKey: key)?.cancel()
        }
        inFlight.keys.filter { $0.hasPrefix("\(url.path)|") }.forEach { inFlight.removeValue(forKey: $0)?.cancel() }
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
        let urlRevision = urlRevisions[url.path]
        let decode: Task<CGImage?, Never>
        if let pending = inFlight[key] {
            decode = pending
        } else {
            decode = Task.detached(priority: priority) {
                await Self.decodeLimiter.acquire()
                let image = Task.isCancelled ? nil : Self.decode(url, maxPixel: maxPixel)
                await Self.decodeLimiter.release()
                return image
            }
            inFlight[key] = decode
        }
        let decoded = await decode.value
        guard currentGeneration == generation, urlRevision == urlRevisions[url.path] else { return nil }
        if let cached = cache.object(forKey: key as NSString) { return cached }
        inFlight[key] = nil
        guard let decoded else { return nil }
        let image = NSImage(cgImage: decoded, size: NSSize(width: decoded.width, height: decoded.height))
        cache.setObject(image, forKey: key as NSString, cost: decoded.width * decoded.height * 4)
        cachedKeys[url.path, default: []].insert(key)
        return image
    }

    private func cacheKey(_ url: URL, _ maxPixel: Int) -> String {
        "\(url.path)|\(maxPixel)"
    }

    nonisolated private static func decode(_ url: URL, maxPixel: Int) -> CGImage? {
        let options = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let source = CGImageSourceCreateWithURL(url as CFURL, options) else { return nil }
        let pixelLimit: Int
        if maxPixel > 0 {
            pixelLimit = maxPixel
        } else {
            let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
            let width = properties?[kCGImagePropertyPixelWidth] as? Int ?? 0
            let height = properties?[kCGImagePropertyPixelHeight] as? Int ?? 0
            pixelLimit = max(width, height)
        }
        guard pixelLimit > 0 else { return nil }
        let thumbnailOptions: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: pixelLimit,
            kCGImageSourceShouldCacheImmediately: true
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, thumbnailOptions as CFDictionary)
    }
}
