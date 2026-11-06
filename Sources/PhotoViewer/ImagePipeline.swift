import AppKit
import ImageIO

/// Limits concurrent decodes. Higher-priority requests run first, so a prefetch never delays the
/// photo on screen. Among equal priorities the newest runs first: after a fast scroll, the photos
/// on screen were requested last, and earlier requests are usually for cells already gone.
private actor DecodeLimiter {
    private struct Waiter {
        let priority: UInt8
        let continuation: CheckedContinuation<Void, Never>
    }

    private let limit: Int
    private var active = 0
    private var waiters: [Waiter] = []

    init(limit: Int) { self.limit = limit }

    func acquire(priority: TaskPriority) async {
        if active < limit {
            active += 1
            return
        }
        await withCheckedContinuation { waiters.append(Waiter(priority: priority.rawValue, continuation: $0)) }
    }

    func release() {
        guard let highest = waiters.map(\.priority).max() else {
            active -= 1
            return
        }
        let index = waiters.lastIndex { $0.priority == highest }!
        waiters.remove(at: index).continuation.resume()
    }
}

/// Posted when files' cached images were invalidated. `userInfo["changes"]` holds `[ImageFileChange]`.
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
    private final class PendingDecode {
        let id: Int
        let path: String
        let task: Task<CGImage?, Never>
        /// Requests waiting for this decode that have not been cancelled.
        var requesters = 0

        init(id: Int, path: String, task: Task<CGImage?, Never>) {
            self.id = id
            self.path = path
            self.task = task
        }
    }

    /// On machines with many cores, leaves two for the interface. Never below 4: decodes also wait
    /// on the disk, and 4 at once was measurably faster than 2 on a 3-core CI runner.
    nonisolated static let defaultDecodeLimit = min(6, max(4, ProcessInfo.processInfo.activeProcessorCount - 2))

    static let shared = ImagePipeline()
    private let limiter: DecodeLimiter
    private let cache = NSCache<NSString, NSImage>()
    private let decoder: @Sendable (URL, Int) -> CGImage?
    private var inFlight: [String: PendingDecode] = [:]
    private var cachedKeys: [String: Set<String>] = [:]
    private var nextDecodeID = 0
    private var prefetchTasks: [String: Task<Void, Never>] = [:]

    init(costLimit: Int = 384 * 1024 * 1024, decodeLimit: Int = ImagePipeline.defaultDecodeLimit,
         decoder: @escaping @Sendable (URL, Int) -> CGImage? = { ImagePipeline.decode($0, maxPixel: $1) }) {
        cache.totalCostLimit = costLimit
        limiter = DecodeLimiter(limit: decodeLimit)
        self.decoder = decoder
    }

    /// Drops cached images of `url` other than the `keeping` version, and tells browsers showing
    /// the file to rescan. Pending decodes still finish for the requests waiting on them.
    func invalidate(_ url: URL, keeping signature: FileSignature?) {
        invalidate([ImageFileChange(url: url, signature: signature)])
    }

    /// Invalidates several files at once, with one notification for all of them.
    func invalidate(_ changes: [ImageFileChange]) {
        guard !changes.isEmpty else { return }
        var kept: [String: String?] = [:]
        for change in changes {
            let path = change.url.path
            let current = change.signature.map { "\(path)|\(Self.versionKey($0))|" }
            // A nil version is a deleted file: drop every version of it.
            kept.updateValue(current, forKey: path)
            let stale = (cachedKeys[path] ?? []).filter { !(current.map($0.hasPrefix) ?? false) }
            for key in stale { cache.removeObject(forKey: key as NSString) }
            cachedKeys[path]?.subtract(stale)
            if cachedKeys[path]?.isEmpty == true { cachedKeys[path] = nil }
        }
        // A later request for a dropped version decodes again rather than joining an older read.
        inFlight = inFlight.filter { key, pending in
            guard let current = kept[pending.path] else { return true }
            return current.map(key.hasPrefix) ?? false
        }
        NotificationCenter.default.post(name: .imageFileDidChange, object: self, userInfo: ["changes": changes])
    }

    func cachedImage(for photo: Photo, maxPixel: Int) -> NSImage? {
        cachedImage(at: photo.url, signature: photo.signature, maxPixel: maxPixel)
    }

    func cachedImage(at url: URL, signature: FileSignature?, maxPixel: Int) -> NSImage? {
        cache.object(forKey: cacheKey(url, signature, maxPixel) as NSString)
    }

    /// Decodes `photos` in the background, and cancels earlier prefetches of photos not in the list.
    func prefetch(_ photos: [Photo], maxPixel: Int) {
        var tasks: [String: Task<Void, Never>] = [:]
        for photo in photos {
            let key = cacheKey(photo.url, photo.signature, maxPixel)
            // Photos still near the selection keep their prefetch, so its decode is not restarted.
            if let task = prefetchTasks.removeValue(forKey: key) {
                tasks[key] = task
                continue
            }
            guard cache.object(forKey: key as NSString) == nil, inFlight[key] == nil else { continue }
            tasks[key] = Task(priority: .utility) {
                try? await Task.sleep(for: .milliseconds(50))
                guard !Task.isCancelled else { return }
                _ = await image(for: photo, maxPixel: maxPixel, priority: .utility)
            }
        }
        prefetchTasks.values.forEach { $0.cancel() }
        prefetchTasks = tasks
    }

    func image(for photo: Photo, maxPixel: Int, priority: TaskPriority = .userInitiated) async -> NSImage? {
        await image(at: photo.url, signature: photo.signature, maxPixel: maxPixel, priority: priority)
    }

    /// Returns the decoded image, or nil if it cannot be decoded or the calling task is cancelled.
    /// A decode is cancelled once every request waiting for it is, unless it already started.
    func image(at url: URL, signature: FileSignature?, maxPixel: Int,
               priority: TaskPriority = .userInitiated) async -> NSImage? {
        let key = cacheKey(url, signature, maxPixel)
        if let cached = cache.object(forKey: key as NSString) { return cached }
        // A grid cell can leave the screen before its request runs.
        guard !Task.isCancelled else { return nil }
        let pending: PendingDecode
        if let existing = inFlight[key] {
            pending = existing
        } else {
            nextDecodeID += 1
            let decoder = decoder
            let limiter = limiter
            pending = PendingDecode(id: nextDecodeID, path: url.path, task: Task.detached(priority: priority) {
                await limiter.acquire(priority: priority)
                let image = Task.isCancelled ? nil : decoder(url, maxPixel)
                await limiter.release()
                return image
            })
            inFlight[key] = pending
        }
        pending.requesters += 1
        let decoded = await withTaskCancellationHandler {
            await pending.task.value
        } onCancel: {
            Task { @MainActor in self.abandon(pending) }
        }
        if let cached = cache.object(forKey: key as NSString) { return cached }
        guard let decoded else {
            if inFlight[key]?.id == pending.id { inFlight[key] = nil }
            // Joined a decode that every earlier request had abandoned: start a new one.
            if pending.task.isCancelled, !Task.isCancelled {
                return await image(at: url, signature: signature, maxPixel: maxPixel, priority: priority)
            }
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

    private func abandon(_ pending: PendingDecode) {
        pending.requesters -= 1
        if pending.requesters == 0 { pending.task.cancel() }
    }

    private func cacheKey(_ url: URL, _ signature: FileSignature?, _ maxPixel: Int) -> String {
        "\(url.path)|\(signature.map(Self.versionKey) ?? "-")|\(maxPixel)"
    }

    nonisolated private static func versionKey(_ signature: FileSignature) -> String {
        signature.cacheIdentity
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
