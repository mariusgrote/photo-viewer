import Accelerate
import AppKit
import ImageIO
import UniformTypeIdentifiers

/// Limits concurrent decodes from one drive. Higher-priority requests run first, so a prefetch never delays the
/// photo on screen. Among `.userInitiated` requests the newest runs first: after a fast scroll,
/// the photos on screen were requested last, and earlier requests are usually for cells already
/// gone. Lower priorities are prefetches, requested most important first, and run in that order.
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
        let index = highest >= TaskPriority.userInitiated.rawValue
            ? waiters.lastIndex { $0.priority == highest }!
            : waiters.firstIndex { $0.priority == highest }!
        waiters.remove(at: index).continuation.resume()
    }
}

/// How large to decode a photo: to fit inside `width` × `height` pixels, never larger than the
/// photo. A square box limits the longer side, which is what grid thumbnails use; the photo view
/// passes its own shape, so a portrait photo in a wide window decodes no larger than it is shown.
/// A zero size is the full photo.
struct DecodeSize: Hashable, Sendable, CustomStringConvertible {
    let width: Int
    let height: Int

    static let original = DecodeSize(width: 0, height: 0)

    init(width: Int, height: Int) {
        self.width = max(0, width)
        self.height = max(0, height)
    }

    /// A limit on the longer side; 0 is the full photo.
    init(maxPixel: Int) { self.init(width: maxPixel, height: maxPixel) }

    var isOriginal: Bool { width == 0 || height == 0 }
    var longerSide: Int { isOriginal ? 0 : max(width, height) }

    /// Part of cache keys. A square box keeps the plain number earlier versions used.
    var description: String { isOriginal ? "0" : width == height ? "\(width)" : "\(width)x\(height)" }

    /// The longer side of a `width` × `height` photo fitted inside this box.
    func fittedLongerSide(width photoWidth: Int, height photoHeight: Int) -> Int {
        let longer = max(photoWidth, photoHeight)
        guard !isOriginal, photoWidth > 0, photoHeight > 0 else { return isOriginal ? longer : longerSide }
        let scale = min(1, Double(width) / Double(photoWidth), Double(height) / Double(photoHeight))
        return max(1, Int((Double(longer) * scale).rounded(.up)))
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
    /// One per drive, so photos on a drive that doesn't answer don't take the slots of others.
    private var limiters: [VolumeID: DecodeLimiter] = [:]
    private let cache = NSCache<NSString, NSImage>()
    private let decoder: @Sendable (URL, DecodeSize) -> CGImage?
    private var inFlight: [String: PendingDecode] = [:]
    private var cachedKeys: [String: Set<String>] = [:]
    private var nextDecodeID = 0
    private let decodeLimit: Int
    /// Prefetches not started yet, most important first, and the running ones by cache key.
    private var prefetchQueue: [(key: String, photo: Photo, size: DecodeSize, priority: TaskPriority)] = []
    private var runningPrefetches: [String: (id: Int, task: Task<Void, Never>)] = [:]
    private var screenObservers: [NSObjectProtocol] = []

    /// The color space decoded images are converted to: the main screen's. Core Animation color
    /// matches an image on the main thread the first time it shows it, which took ~50 ms for a
    /// 5-megapixel photo, every time the photo view showed a new photo. An image already in the
    /// screen's color space skips that. Nil leaves images as decoded.
    ///
    /// Only photo view images are converted. Grid thumbnails decode many at once, where the extra
    /// pass cost 16% of their throughput, and each saves only about a millisecond on screen.
    var displayColorSpace: CGColorSpace?

    /// Images at least this large, or at full size, are for the photo view rather than the grid.
    nonisolated static let photoViewPixelSize = 1024

    init(costLimit: Int = 384 * 1024 * 1024, decodeLimit: Int = ImagePipeline.defaultDecodeLimit,
         decoder: @escaping @Sendable (URL, DecodeSize) -> CGImage? = { ImagePipeline.decode($0, size: $1) }) {
        cache.totalCostLimit = costLimit
        self.decodeLimit = decodeLimit
        self.decoder = decoder
        displayColorSpace = NSScreen.main?.colorSpace?.cgColorSpace
        // Follow the screen the user works on, and changes to its color profile.
        let names = [NSApplication.didChangeScreenParametersNotification, NSScreen.colorSpaceDidChangeNotification,
                     NSWindow.didBecomeKeyNotification, NSWindow.didChangeScreenNotification]
        screenObservers = names.map { name in
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    let space = NSScreen.main?.colorSpace?.cgColorSpace
                    if self?.displayColorSpace != space { self?.displayColorSpace = space }
                }
            }
        }
    }

    deinit {
        screenObservers.forEach(NotificationCenter.default.removeObserver)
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
        cachedImage(for: photo, size: DecodeSize(maxPixel: maxPixel))
    }

    func cachedImage(for photo: Photo, size: DecodeSize) -> NSImage? {
        cache.object(forKey: cacheKey(photo.url, photo.signature, size) as NSString)
    }

    /// The grid thumbnail at `maxPixel`, or else the cached one of another grid size closest to
    /// it, so a cell that appears after the thumbnail size changed shows the photo, scaled, while
    /// the new size decodes.
    func cachedThumbnail(for photo: Photo, maxPixel: Int) -> NSImage? {
        if let exact = cachedImage(for: photo, maxPixel: maxPixel) { return exact }
        guard let keys = cachedKeys[photo.url.path] else { return nil }
        let prefix = cacheKey(photo.url, photo.signature, DecodeSize(maxPixel: 0)).dropLast()
        let sizes = keys.compactMap { key -> Int? in
            guard key.hasPrefix(prefix), let size = Int(key.dropFirst(prefix.count)),
                  size > 0, size < Self.photoViewPixelSize else { return nil }
            return size
        }
        // Closest first; of two as close, the sharper one.
        for size in sizes.sorted(by: { (abs($0 - maxPixel), -$0) < (abs($1 - maxPixel), -$1) }) {
            if let image = cachedImage(for: photo, maxPixel: size) { return image }
        }
        return nil
    }

    func cachedImage(at url: URL, signature: FileSignature?, maxPixel: Int) -> NSImage? {
        cache.object(forKey: cacheKey(url, signature, DecodeSize(maxPixel: maxPixel)) as NSString)
    }

    /// Decodes `photos` in the background in their order, most important first, at most as many
    /// at once as decode slots, so the first ones are ready soonest. Prefetches of photos no longer
    /// in the list are cancelled; ones still in it keep running. The default priority stays below
    /// grid thumbnails but, unlike `.utility`, isn't moved to efficiency cores.
    func prefetch(_ photos: [Photo], maxPixel: Int, priority: TaskPriority = .medium) {
        prefetch(photos, size: DecodeSize(maxPixel: maxPixel), priority: priority)
    }

    func prefetch(_ photos: [Photo], size: DecodeSize, priority: TaskPriority = .medium) {
        prefetch(photos.map { (photo: $0, size: size) }, priority: priority)
    }

    /// Prefetches each photo at its own size, in order.
    func prefetch(_ requests: [(photo: Photo, size: DecodeSize)], priority: TaskPriority = .medium) {
        let wanted = requests.map {
            (key: cacheKey($0.photo.url, $0.photo.signature, $0.size), photo: $0.photo, size: $0.size, priority: priority)
        }
        let wantedKeys = Set(wanted.map(\.key))
        for (key, running) in runningPrefetches where !wantedKeys.contains(key) {
            running.task.cancel()
            runningPrefetches[key] = nil
        }
        prefetchQueue = wanted.filter { runningPrefetches[$0.key] == nil }
        startPrefetches()
    }

    private func startPrefetches() {
        while runningPrefetches.count < decodeLimit, !prefetchQueue.isEmpty {
            let next = prefetchQueue.removeFirst()
            guard cache.object(forKey: next.key as NSString) == nil, runningPrefetches[next.key] == nil else { continue }
            nextDecodeID += 1
            let id = nextDecodeID
            let task = Task(priority: next.priority) {
                _ = await image(at: next.photo.url, signature: next.photo.signature, size: next.size, priority: next.priority)
                if runningPrefetches[next.key]?.id == id { runningPrefetches[next.key] = nil }
                startPrefetches()
            }
            runningPrefetches[next.key] = (id, task)
        }
    }

    func image(for photo: Photo, maxPixel: Int, priority: TaskPriority = .userInitiated) async -> NSImage? {
        await image(at: photo.url, signature: photo.signature, size: DecodeSize(maxPixel: maxPixel), priority: priority)
    }

    func image(for photo: Photo, size: DecodeSize, priority: TaskPriority = .userInitiated) async -> NSImage? {
        await image(at: photo.url, signature: photo.signature, size: size, priority: priority)
    }

    func image(at url: URL, signature: FileSignature?, maxPixel: Int,
               priority: TaskPriority = .userInitiated) async -> NSImage? {
        await image(at: url, signature: signature, size: DecodeSize(maxPixel: maxPixel), priority: priority)
    }

    /// Returns the decoded image, or nil if it cannot be decoded or the calling task is cancelled.
    /// A decode is cancelled once every request waiting for it is, unless it already started.
    func image(at url: URL, signature: FileSignature?, size: DecodeSize,
               priority: TaskPriority = .userInitiated) async -> NSImage? {
        let key = cacheKey(url, signature, size)
        if let cached = cache.object(forKey: key as NSString) { return cached }
        // A grid cell can leave the screen before its request runs.
        guard !Task.isCancelled else { return nil }
        let pending: PendingDecode
        if let existing = inFlight[key] {
            pending = existing
        } else {
            nextDecodeID += 1
            let decoder = decoder
            let limiter = limiter(for: url)
            let colorSpace = size.isOriginal || size.longerSide >= Self.photoViewPixelSize ? displayColorSpace : nil
            pending = PendingDecode(id: nextDecodeID, path: url.path, task: Task.detached(priority: priority) {
                await limiter.acquire(priority: priority)
                let image = Task.isCancelled ? nil : await Self.onDecodeThread(priority) {
                    decoder(url, size).map { Self.converted($0, to: colorSpace) }
                }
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
                return await image(at: url, signature: signature, size: size, priority: priority)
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

    private func limiter(for url: URL) -> DecodeLimiter {
        let volume = VolumeID(url)
        if let limiter = limiters[volume] { return limiter }
        let limiter = DecodeLimiter(limit: decodeLimit)
        limiters[volume] = limiter
        return limiter
    }

    /// Runs a decode on a GCD thread: reading the photo can block for as long as its drive takes,
    /// and Swift concurrency has only as many threads as the Mac has cores.
    nonisolated private static func onDecodeThread(_ priority: TaskPriority,
                                                   _ work: @escaping @Sendable () -> CGImage?) async -> CGImage? {
        let qos: DispatchQoS.QoSClass = priority >= .userInitiated ? .userInitiated : priority >= .medium ? .default : .utility
        return await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: qos).async { continuation.resume(returning: work()) }
        }
    }

    private func abandon(_ pending: PendingDecode) {
        pending.requesters -= 1
        if pending.requesters == 0 { pending.task.cancel() }
    }

    private func cacheKey(_ url: URL, _ signature: FileSignature?, _ size: DecodeSize) -> String {
        "\(url.path)|\(signature.map(Self.versionKey) ?? "-")|\(size)"
    }

    nonisolated private static func versionKey(_ signature: FileSignature) -> String {
        signature.cacheIdentity
    }

    /// Converts `image` to `colorSpace`, in the pixel format Core Animation shows without copying.
    /// vImage converts into a bitmap context's memory: it reads the decoded pixels in place and was
    /// 7× faster than drawing, and Core Animation shows an image made from a bitmap context as is,
    /// which it did not for an image vImage made. Formats vImage cannot convert are drawn instead.
    nonisolated static func converted(_ image: CGImage, to colorSpace: CGColorSpace?) -> CGImage {
        guard let colorSpace, colorSpace.model == .rgb, image.colorSpace != colorSpace else { return image }
        let opaque = [.none, .noneSkipFirst, .noneSkipLast].contains(image.alphaInfo)
        let bitmapInfo = CGBitmapInfo(rawValue: (opaque ? CGImageAlphaInfo.noneSkipFirst : .premultipliedFirst).rawValue
                                      | CGBitmapInfo.byteOrder32Little.rawValue)
        guard let context = CGContext(data: nil, width: image.width, height: image.height, bitsPerComponent: 8,
                                      bytesPerRow: 0, space: colorSpace, bitmapInfo: bitmapInfo.rawValue) else {
            return image
        }
        if !convert(image, into: context, bitmapInfo: bitmapInfo) {
            context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        }
        return context.makeImage() ?? image
    }

    nonisolated private static func convert(_ image: CGImage, into context: CGContext, bitmapInfo: CGBitmapInfo) -> Bool {
        guard let colorSpace = context.colorSpace, let targetPixels = context.data,
              let sourceFormat = vImage_CGImageFormat(cgImage: image),
              let targetFormat = vImage_CGImageFormat(bitsPerComponent: 8, bitsPerPixel: 32, colorSpace: colorSpace,
                                                      bitmapInfo: bitmapInfo),
              let converter = try? vImageConverter.make(sourceFormat: sourceFormat, destinationFormat: targetFormat),
              let data = image.dataProvider?.data, let sourcePixels = CFDataGetBytePtr(data) else { return false }
        let source = vImage_Buffer(data: UnsafeMutableRawPointer(mutating: sourcePixels),
                                   height: vImagePixelCount(image.height), width: vImagePixelCount(image.width),
                                   rowBytes: image.bytesPerRow)
        var target = vImage_Buffer(data: targetPixels, height: vImagePixelCount(context.height),
                                   width: vImagePixelCount(context.width), rowBytes: context.bytesPerRow)
        return withExtendedLifetime(data) { (try? converter.convert(source: source, destination: &target)) != nil }
    }

    /// Decodes `url` with its longer side at most `maxPixel`, or at full size for 0.
    nonisolated static func decode(_ url: URL, maxPixel: Int) -> CGImage? {
        decode(url, size: DecodeSize(maxPixel: maxPixel))
    }

    /// Decodes `url` to fit `size`, upright.
    ///
    /// A JPEG decodes directly at 1/2, 1/4 or 1/8 of its size, and ImageIO's own scaling to any
    /// other size is slow: 114 ms of the 314 ms it took to make a 2560-pixel image of a 12 MP
    /// photo. So a JPEG decodes at the smallest of those sizes that is still large enough, and
    /// vImage scales it to the exact size. Other formats, and grid thumbnails, keep ImageIO's
    /// scaling: for many small images decoding at once it was faster.
    nonisolated static func decode(_ url: URL, size: DecodeSize) -> CGImage? {
        let options = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let source = CGImageSourceCreateWithURL(url as CFURL, options) else { return nil }
        let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
        let width = properties?[kCGImagePropertyPixelWidth] as? Int ?? 0
        let height = properties?[kCGImagePropertyPixelHeight] as? Int ?? 0
        let fullSize = max(width, height)
        // Orientations 5–8 turn the photo a quarter, so it fits the box the other way round.
        let turned = (properties?[kCGImagePropertyOrientation] as? Int).map { (5...8).contains($0) } ?? false
        let target = size.fittedLongerSide(width: turned ? height : width, height: turned ? width : height)
        guard target > 0 else { return nil }
        var decodeSize = target
        if CGImageSourceGetType(source) == UTType.jpeg.identifier as CFString, fullSize > target,
           target >= photoViewPixelSize {
            decodeSize = fullSize
            for _ in 0..<3 where (decodeSize + 1) / 2 >= target { decodeSize = (decodeSize + 1) / 2 }
        }
        let thumbnailOptions: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: decodeSize,
            kCGImageSourceShouldCacheImmediately: true
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, thumbnailOptions as CFDictionary) else { return nil }
        guard decodeSize > target else { return image }
        return scaled(image, toLongerSide: target) ?? image
    }

    /// Scales a 4-channel, 8-bit image with vImage's high-quality resampling.
    nonisolated private static func scaled(_ image: CGImage, toLongerSide target: Int) -> CGImage? {
        guard image.bitsPerComponent == 8, image.bitsPerPixel == 32, let colorSpace = image.colorSpace,
              let data = image.dataProvider?.data, let pixels = CFDataGetBytePtr(data) else { return nil }
        let scale = Double(target) / Double(max(image.width, image.height))
        let width = max(1, Int((Double(image.width) * scale).rounded()))
        let height = max(1, Int((Double(image.height) * scale).rounded()))
        guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: colorSpace, bitmapInfo: image.bitmapInfo.rawValue),
              let targetPixels = context.data else { return nil }
        var source = vImage_Buffer(data: UnsafeMutableRawPointer(mutating: pixels), height: vImagePixelCount(image.height),
                                   width: vImagePixelCount(image.width), rowBytes: image.bytesPerRow)
        var destination = vImage_Buffer(data: targetPixels, height: vImagePixelCount(height),
                                        width: vImagePixelCount(width), rowBytes: context.bytesPerRow)
        let error = withExtendedLifetime(data) {
            vImageScale_ARGB8888(&source, &destination, nil, vImage_Flags(kvImageHighQualityResampling))
        }
        return error == kvImageNoError ? context.makeImage() : nil
    }
}
