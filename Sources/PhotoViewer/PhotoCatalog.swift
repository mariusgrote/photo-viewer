import Foundation
import ImageIO

/// Identifies one version of a file's contents. Caches keyed by it miss once the file changes.
struct FileSignature: Hashable, Sendable {
    let modifiedAt: Date?
    let size: Int?

    var cacheIdentity: String {
        "\(modifiedAt?.timeIntervalSinceReferenceDate ?? 0):\(size ?? -1)"
    }

    nonisolated static func read(_ url: URL) -> FileSignature? {
        // A fresh URL avoids resource values cached on a URL from an earlier directory listing.
        let url = URL(fileURLWithPath: url.path)
        guard let values = try? url.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey]) else { return nil }
        return FileSignature(modifiedAt: values.contentModificationDate, size: values.fileSize)
    }
}

struct Photo: Identifiable, Equatable {
    let url: URL
    let modifiedAt: Date?
    let fileSize: Int?
    let capturedAt: Date?

    init(url: URL, modifiedAt: Date?, fileSize: Int? = nil, capturedAt: Date?) {
        self.url = url
        self.modifiedAt = modifiedAt
        self.fileSize = fileSize
        self.capturedAt = capturedAt
    }

    var id: URL { url }
    var name: String { url.lastPathComponent }
    var displayDate: Date? { capturedAt ?? modifiedAt }
    var signature: FileSignature { FileSignature(modifiedAt: modifiedAt, size: fileSize) }
}

enum PhotoSort: String, CaseIterable, Identifiable {
    case filename
    case captureDate

    var id: String { rawValue }
    var title: String { self == .filename ? "Filename" : "Capture Date" }
}

/// Runs blocking file and metadata reads on a few GCD threads instead of the cooperative pool,
/// so a slow or cloud-backed folder cannot starve Swift concurrency.
enum PhotoFileIO {
    nonisolated private static let queue: OperationQueue = {
        let queue = OperationQueue()
        queue.name = "PhotoViewer.PhotoFileIO"
        queue.maxConcurrentOperationCount = 3
        queue.qualityOfService = .userInitiated
        return queue
    }()

    nonisolated static func run<T: Sendable>(_ work: @escaping @Sendable () -> T) async -> T {
        await withCheckedContinuation { continuation in
            queue.addOperation { continuation.resume(returning: work()) }
        }
    }
}

/// Remembers each file's capture date, including its absence, until the file's signature changes.
final class CaptureDateCache: @unchecked Sendable {
    static let shared = CaptureDateCache()

    private struct Entry {
        let signature: FileSignature
        let date: Date?
    }

    private let lock = NSLock()
    private var entries: [String: Entry] = [:]
    private let limit: Int
    private let reader: @Sendable (URL) -> Date?

    init(limit: Int = 20_000, reader: @escaping @Sendable (URL) -> Date? = { PhotoCatalog.readCaptureDate(at: $0) }) {
        self.limit = limit
        self.reader = reader
    }

    var count: Int { lock.withLock { entries.count } }

    func date(at url: URL, signature: FileSignature) -> Date? {
        date(at: url, signature: signature, path: url.standardizedFileURL.path)
    }

    /// Returns the capture dates of files in `folder`. Cached dates are looked up in one pass;
    /// the rest are read several at once, since reading waits on the disk. Standardizes the
    /// folder once: `standardizedFileURL` reads the disk, and every file in it standardizes to
    /// the folder's path plus its name.
    func dates(of photos: [Photo], in folder: URL) -> [Date?] {
        let folderPath = folder.standardizedFileURL.path
        let paths = photos.map { Self.path(of: $0.url, in: folderPath) }
        var dates: [Date?] = Array(repeating: nil, count: photos.count)
        var unread: [Int] = []
        lock.withLock {
            for (index, photo) in photos.enumerated() {
                if let entry = entries[paths[index]], entry.signature == photo.signature {
                    dates[index] = entry.date
                } else {
                    unread.append(index)
                }
            }
        }
        guard !unread.isEmpty else { return dates }
        let read = ConcurrentResults<Date>(count: unread.count)
        DispatchQueue.concurrentPerform(iterations: unread.count) { position in
            let index = unread[position]
            read[position] = date(at: photos[index].url, signature: photos[index].signature, path: paths[index])
        }
        for (position, index) in unread.enumerated() { dates[index] = read[position] }
        return dates
    }

    /// A file's cache key: its folder's standardized path plus its name. Concatenates native
    /// strings, since hashing a bridged `NSString` key is several times slower.
    private static func path(of url: URL, in folderPath: String) -> String {
        folderPath.hasSuffix("/") ? folderPath + url.lastPathComponent : folderPath + "/" + url.lastPathComponent
    }

    private func date(at url: URL, signature: FileSignature, path: String) -> Date? {
        if let entry = lock.withLock({ entries[path] }), entry.signature == signature { return entry.date }
        let date = reader(url)
        lock.withLock {
            if entries[path] == nil, entries.count >= limit {
                // Keep the folder being read; older folders are read again if revisited.
                let folder = (path as NSString).deletingLastPathComponent
                entries = entries.filter { ($0.key as NSString).deletingLastPathComponent == folder }
                if entries.count >= limit { entries.removeAll() }
            }
            entries[path] = Entry(signature: signature, date: date)
        }
        return date
    }

    /// Forgets files in `folder` that a scan no longer found. `urls` must be files directly in it.
    func retain(_ urls: [URL], in folder: URL) {
        let folderPath = folder.standardizedFileURL.path
        let kept = Set(urls.map { Self.path(of: $0, in: folderPath) })
        lock.withLock {
            entries = entries.filter {
                ($0.key as NSString).deletingLastPathComponent != folderPath || kept.contains($0.key)
            }
        }
    }
}

/// Fixed-size storage that `DispatchQueue.concurrentPerform` iterations fill, one index each.
private final class ConcurrentResults<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [Value?]

    init(count: Int) { values = Array(repeating: nil, count: count) }

    subscript(index: Int) -> Value? {
        get { lock.withLock { values[index] } }
        set { lock.withLock { values[index] = newValue } }
    }
}

enum PhotoCatalog {
    static let extensions: Set<String> = ["jpg", "jpeg", "heic", "heif", "png", "tif", "tiff", "webp", "gif", "bmp"]

    static func scan(_ folder: URL, sort: PhotoSort, captureDates: CaptureDateCache = .shared) throws -> [Photo] {
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .contentModificationDateKey, .fileSizeKey]
        let urls = try FileManager.default.contentsOfDirectory(
            at: folder,
            includingPropertiesForKeys: Array(keys),
            options: [.skipsHiddenFiles]
        )
        var photos = urls.compactMap { url -> Photo? in
            guard extensions.contains(url.pathExtension.lowercased()),
                  let values = try? url.resourceValues(forKeys: keys), values.isRegularFile == true else { return nil }
            return Photo(url: url, modifiedAt: values.contentModificationDate, fileSize: values.fileSize, capturedAt: nil)
        }
        if sort == .captureDate {
            let dates = captureDates.dates(of: photos, in: folder)
            photos = photos.enumerated().map { index, photo in
                Photo(url: photo.url, modifiedAt: photo.modifiedAt, fileSize: photo.fileSize, capturedAt: dates[index])
            }
        }
        captureDates.retain(photos.map(\.url), in: folder)
        return sorted(photos, by: sort)
    }

    static func sorted(_ photos: [Photo], by sort: PhotoSort) -> [Photo] {
        // Read each name and date once, not once per comparison.
        let keyed = photos.map { (photo: $0, name: $0.name, date: sort == .captureDate ? $0.displayDate : nil) }
        return keyed.sorted { a, b in
            if let ad = a.date, let bd = b.date, ad != bd { return ad < bd }
            return a.name.localizedStandardCompare(b.name) == .orderedAscending
        }.map(\.photo)
    }

    static func nextIndex(current: Int, count: Int, direction: Int) -> (index: Int, wrapped: Bool)? {
        guard count > 0 else { return nil }
        let next = (current + direction + count) % count
        return (next, direction > 0 ? next <= current : next >= current)
    }

    /// Reads the EXIF capture date without a cache. Use `CaptureDateCache` for repeated reads.
    static func readCaptureDate(at url: URL) -> Date? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let exif = properties[kCGImagePropertyExifDictionary] as? [CFString: Any],
              let raw = exif[kCGImagePropertyExifDateTimeOriginal] as? String else { return nil }
        return exifDateFormatter.date(from: raw)
    }

    /// Created once: making a formatter costs more than parsing with it. `DateFormatter` is
    /// thread-safe, and scans read dates from several threads.
    private static let exifDateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy:MM:dd HH:mm:ss"
        formatter.locale = Locale(identifier: "en_US_POSIX")
        return formatter
    }()
}

struct PhotoDetails {
    let dimensions: String
    let fileSize: String
    let format: String

    static func read(_ url: URL) -> PhotoDetails {
        let values = try? url.resourceValues(forKeys: [.fileSizeKey])
        let size = values?.fileSize.map { ByteCountFormatter.string(fromByteCount: Int64($0), countStyle: .file) } ?? "Unknown"
        var dimensions = "Unknown"
        if let source = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary),
           let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
           let width = props[kCGImagePropertyPixelWidth] as? Int,
           let height = props[kCGImagePropertyPixelHeight] as? Int {
            let orientation = (props[kCGImagePropertyOrientation] as? NSNumber)?.intValue ?? 1
            dimensions = ExifOrientation.swapsDimensions(orientation) ? "\(height) × \(width)" : "\(width) × \(height)"
        }
        return PhotoDetails(dimensions: dimensions, fileSize: size, format: url.pathExtension.uppercased())
    }
}
