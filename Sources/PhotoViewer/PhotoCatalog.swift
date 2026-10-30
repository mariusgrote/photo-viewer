import Foundation
import ImageIO

struct Photo: Identifiable, Equatable {
    let url: URL
    let modifiedAt: Date?
    let capturedAt: Date?

    var id: URL { url }
    var name: String { url.lastPathComponent }
    var displayDate: Date? { capturedAt ?? modifiedAt }
}

enum PhotoSort: String, CaseIterable, Identifiable {
    case filename
    case captureDate

    var id: String { rawValue }
    var title: String { self == .filename ? "Filename" : "Capture Date" }
}

enum PhotoCatalog {
    static let extensions: Set<String> = ["jpg", "jpeg", "heic", "heif", "png", "tif", "tiff", "webp", "gif", "bmp"]

    static func scan(_ folder: URL, sort: PhotoSort) throws -> [Photo] {
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .contentModificationDateKey]
        let urls = try FileManager.default.contentsOfDirectory(
            at: folder,
            includingPropertiesForKeys: Array(keys),
            options: [.skipsHiddenFiles]
        )
        let formatter = sort == .captureDate ? makeEXIFDateFormatter() : nil
        let photos = urls.compactMap { url -> Photo? in
            guard extensions.contains(url.pathExtension.lowercased()),
                  (try? url.resourceValues(forKeys: keys).isRegularFile) == true else { return nil }
            let modified = try? url.resourceValues(forKeys: keys).contentModificationDate
            let captured = formatter.flatMap { captureDate(at: url, formatter: $0) }
            return Photo(url: url, modifiedAt: modified ?? nil, capturedAt: captured)
        }
        return sorted(photos, by: sort)
    }

    static func sorted(_ photos: [Photo], by sort: PhotoSort) -> [Photo] {
        photos.sorted { a, b in
            if sort == .captureDate, let ad = a.capturedAt ?? a.modifiedAt,
               let bd = b.capturedAt ?? b.modifiedAt, ad != bd { return ad < bd }
            return a.name.localizedStandardCompare(b.name) == .orderedAscending
        }
    }

    static func nextIndex(current: Int, count: Int, direction: Int) -> (index: Int, wrapped: Bool)? {
        guard count > 0 else { return nil }
        let next = (current + direction + count) % count
        return (next, direction > 0 ? next <= current : next >= current)
    }

    static func captureDate(at url: URL) -> Date? {
        captureDate(at: url, formatter: makeEXIFDateFormatter())
    }

    private static func captureDate(at url: URL, formatter: DateFormatter) -> Date? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let exif = properties[kCGImagePropertyExifDictionary] as? [CFString: Any],
              let raw = exif[kCGImagePropertyExifDateTimeOriginal] as? String else { return nil }
        return formatter.date(from: raw)
    }

    private static func makeEXIFDateFormatter() -> DateFormatter {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy:MM:dd HH:mm:ss"
        formatter.locale = Locale(identifier: "en_US_POSIX")
        return formatter
    }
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
