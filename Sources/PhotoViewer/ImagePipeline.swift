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

/// Posted when a file's cached images were invalidated. `userInfo` holds an `ImageFileChange`.
extension Notification.Name {
    static let imageFileDidChange = Notification.Name("PhotoViewer.imageFileDidChange")
}

struct ImageFileChange {
    let url: URL
    /// The file's version after the change, or nil when it disappeared.
    let signature: FileSignature?
}

/// Decodes and caches images shared by every browser tab. Entries are keyed by file signature,
/// so a changed file misses the cache while unrelated photos and other tabs keep theirs.
@MainActor
final class ImagePipeline {
    private struct PendingDecode {
        let id: Int
        let path: String
        let task: Task<CGImage?, Never>
    }

    static let shared = ImagePipeline()
    private static let decodeLimiter = DecodeLimiter(limit: 4)
    private let cache = NSCache<NSString, NSImage>()
    private let decoder: @Sendable (URL, Int) -> CGImage?
    private var inFlight: [String: PendingDecode] = [:]
    private var cachedKeys: [String: Set<String>] = [:]
    private var nextDecodeID = 0
    private var prefetchRevision = 0

    init(costLimit: Int = 384 * 1024 * 1024,
         decoder: @escaping @Sendable (URL, Int) -> CGImage? = { ImagePipeline.decode($0, maxPixel: $1) }) {
        cache.totalCostLimit = costLimit
        self.decoder = decoder
    }

    /// Drops cached images of `url` other than the `keeping` version, and tells browsers showing
    /// the file to rescan. Pending decodes still finish for the requests waiting on them.
    func invalidate(_ url: URL, keeping signature: FileSignature?) {
        let current = signature.map { "\(url.path)|\(Self.versionKey($0))|" }
        let stale = (cachedKeys[url.path] ?? []).filter { !(current.map($0.hasPrefix) ?? false) }
        for key in stale { cache.removeObject(forKey: key as NSString) }
        cachedKeys[url.path]?.subtract(stale)
        if cachedKeys[url.path]?.isEmpty == true { cachedKeys[url.path] = nil }
        // A later request for a dropped version decodes again rather than joining an older read.
        inFlight = inFlight.filter { $0.value.path != url.path || (current.map($0.key.hasPrefix) ?? false) }
        NotificationCenter.default.post(name: .imageFileDidChange, object: self,
                                        userInfo: ["change": ImageFileChange(url: url, signature: signature)])
    }

    func cachedImage(for photo: Photo, maxPixel: Int) -> NSImage? {
        cachedImage(at: photo.url, signature: photo.signature, maxPixel: maxPixel)
    }

    func cachedImage(at url: URL, signature: FileSignature?, maxPixel: Int) -> NSImage? {
        cache.object(forKey: cacheKey(url, signature, maxPixel) as NSString)
    }

    func prefetch(_ photos: [Photo], maxPixel: Int) {
        prefetchRevision += 1
        let revision = prefetchRevision
        for photo in photos {
            let key = cacheKey(photo.url, photo.signature, maxPixel)
            guard cache.object(forKey: key as NSString) == nil, inFlight[key] == nil else { continue }
            Task(priority: .utility) {
                try? await Task.sleep(for: .milliseconds(50))
                guard revision == prefetchRevision else { return }
                _ = await image(for: photo, maxPixel: maxPixel, priority: .utility)
            }
        }
    }

    func image(for photo: Photo, maxPixel: Int, priority: TaskPriority = .userInitiated) async -> NSImage? {
        await image(at: photo.url, signature: photo.signature, maxPixel: maxPixel, priority: priority)
    }

    func image(at url: URL, signature: FileSignature?, maxPixel: Int,
               priority: TaskPriority = .userInitiated) async -> NSImage? {
        let key = cacheKey(url, signature, maxPixel)
        if let cached = cache.object(forKey: key as NSString) { return cached }
        let pending: PendingDecode
        if let existing = inFlight[key] {
            pending = existing
        } else {
            nextDecodeID += 1
            let decoder = decoder
            pending = PendingDecode(id: nextDecodeID, path: url.path, task: Task.detached(priority: priority) {
                await Self.decodeLimiter.acquire()
                let image = decoder(url, maxPixel)
                await Self.decodeLimiter.release()
                return image
            })
            inFlight[key] = pending
        }
        let decoded = await pending.task.value
        if let cached = cache.object(forKey: key as NSString) { return cached }
        guard let decoded else {
            if inFlight[key]?.id == pending.id { inFlight[key] = nil }
            return nil
        }
        let image = NSImage(cgImage: decoded, size: NSSize(width: decoded.width, height: decoded.height))
        // Only the current decode for this key fills the cache; one superseded by invalidation
        // still answers its own waiters.
        if inFlight[key]?.id == pending.id {
            inFlight[key] = nil
            cache.setObject(image, forKey: key as NSString, cost: decoded.width * decoded.height * 4)
            cachedKeys[url.path, default: []].insert(key)
        }
        return image
    }

    private func cacheKey(_ url: URL, _ signature: FileSignature?, _ maxPixel: Int) -> String {
        "\(url.path)|\(signature.map(Self.versionKey) ?? "-")|\(maxPixel)"
    }

    nonisolated private static func versionKey(_ signature: FileSignature) -> String {
        "\(signature.modifiedAt?.timeIntervalSinceReferenceDate ?? 0):\(signature.size ?? -1)"
    }

    nonisolated static func decode(_ url: URL, maxPixel: Int) -> CGImage? {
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
