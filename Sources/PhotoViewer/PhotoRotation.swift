import Foundation
import ImageIO
import UniformTypeIdentifiers

/// EXIF orientation values 1...8 as a quarter-turn count and a mirror flag.
/// The displayed image is the stored image, mirrored horizontally if `mirrored`,
/// then rotated `quarterTurns` × 90° clockwise.
enum ExifOrientation {
    private static let table: [(quarterTurns: Int, mirrored: Bool)] = [
        (0, false), (0, true), (2, false), (2, true), (3, true), (1, false), (1, true), (3, false)
    ]

    static func rotatedClockwise(_ orientation: Int) -> Int? {
        rotated(orientation, .clockwise)
    }

    static func rotated(_ orientation: Int, _ direction: RotationDirection) -> Int? {
        guard (1...8).contains(orientation) else { return nil }
        let current = table[orientation - 1]
        let target = ((current.quarterTurns + direction.quarterTurns) % 4, current.mirrored)
        return table.firstIndex { $0 == target }.map { $0 + 1 }
    }

    static func swapsDimensions(_ orientation: Int) -> Bool {
        (5...8).contains(orientation)
    }
}

/// A quarter-turn direction. macOS calls counterclockwise "Rotate Left" and clockwise "Rotate Right".
enum RotationDirection: Sendable {
    case clockwise, counterclockwise

    /// Clockwise quarter turns that produce this rotation.
    var quarterTurns: Int { self == .clockwise ? 1 : 3 }
    var title: String { self == .clockwise ? "Rotate Right" : "Rotate Left" }
}

enum PhotoRotationSupport: Equatable {
    case supported
    case unsupported(String)
}

enum PhotoRotationError: LocalizedError, Equatable {
    case unsupported(String)
    case unreadable
    case changedDuringRotation
    case verificationFailed(String)
    case writeFailed(String)

    var errorDescription: String? {
        switch self {
        case .unsupported(let reason): reason
        case .unreadable: "The photo could not be read."
        case .changedDuringRotation:
            "The photo was changed by another app while rotating. It was left untouched."
        case .verificationFailed(let reason):
            "The rotated file could not be verified as lossless (\(reason)). The original was left untouched."
        case .writeFailed(let reason): "The rotated photo could not be saved: \(reason)"
        }
    }
}

/// Rotates photos by updating their orientation metadata with ImageIO's lossless copy.
/// The compressed image data is never re-encoded; unverifiable formats are rejected.
enum PhotoRotation {
    static let unsupportedFormatMessage = "Rotation is available for JPEG photos only."

    /// Cheap filename check used where reading the file first would be too slow, such as menus.
    nonisolated static func mayBeRotatable(_ url: URL) -> Bool {
        UTType(filenameExtension: url.pathExtension)?.conforms(to: .jpeg) == true
    }

    nonisolated static func support(at url: URL) -> PhotoRotationSupport {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary)
        else { return .unsupported("The photo could not be read.") }
        if let reason = unsupportedReason(source) { return .unsupported(reason) }
        let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] ?? [:]
        if properties[kCGImagePropertyOrientation] == nil, hasNonSRGBProfile(properties) {
            return .unsupported("This JPEG has no orientation tag and cannot be rotated without changing its color metadata.")
        }
        return .supported
    }

    /// Rotates the photo 90° in `direction` and returns its new EXIF orientation.
    @discardableResult
    nonisolated static func rotate(at url: URL, _ direction: RotationDirection = .clockwise,
                                   beforeReplacing: (() -> Void)? = nil) throws -> Int {
        var coordinationError: NSError?
        var result: Result<Int, Error> = .failure(PhotoRotationError.unreadable)
        NSFileCoordinator(filePresenter: nil).coordinate(
            writingItemAt: url, options: .forReplacing, error: &coordinationError
        ) { coordinatedURL in
            result = Result { try rotateCoordinated(coordinatedURL, direction, beforeReplacing: beforeReplacing) }
        }
        if let coordinationError { throw PhotoRotationError.writeFailed(coordinationError.localizedDescription) }
        return try result.get()
    }

    nonisolated private static func rotateCoordinated(_ url: URL, _ direction: RotationDirection,
                                                     beforeReplacing: (() -> Void)?) throws -> Int {
        let fileManager = FileManager.default
        let before = try FileSnapshot(url)
        let original: Data
        do { original = try Data(contentsOf: url) } catch { throw PhotoRotationError.unreadable }
        guard try FileSnapshot(url) == before else { throw PhotoRotationError.changedDuringRotation }

        let rotated = try rotatedData(original, direction)
        let directory = url.deletingLastPathComponent()
        let temporary = directory.appendingPathComponent(".\(url.lastPathComponent).rotating-\(UUID().uuidString)")
        defer { try? fileManager.removeItem(at: temporary) }
        do {
            try rotated.data.write(to: temporary, options: .withoutOverwriting)
            let handle = try FileHandle(forWritingTo: temporary)
            defer { try? handle.close() }
            try handle.synchronize()
            guard try Data(contentsOf: temporary) == rotated.data else {
                throw PhotoRotationError.verificationFailed("temporary file differs from verified data")
            }
        } catch let error as PhotoRotationError {
            throw error
        } catch {
            throw PhotoRotationError.writeFailed(error.localizedDescription)
        }

        beforeReplacing?()
        // Refuse to replace a file another app modified while we were working.
        guard try FileSnapshot(url) == before, (try? Data(contentsOf: url)) == original else {
            throw PhotoRotationError.changedDuringRotation
        }
        do {
            _ = try fileManager.replaceItemAt(url, withItemAt: temporary)
        } catch {
            throw PhotoRotationError.writeFailed(error.localizedDescription)
        }
        return rotated.orientation
    }

    /// Produces the rotated file contents in memory and verifies them against the original.
    nonisolated static func rotatedData(_ original: Data, _ direction: RotationDirection = .clockwise) throws
        -> (data: Data, orientation: Int) {
        let options = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let source = CGImageSourceCreateWithData(original as CFData, options) else {
            throw PhotoRotationError.unreadable
        }
        if let reason = unsupportedReason(source) { throw PhotoRotationError.unsupported(reason) }
        guard JPEGSegments.parse(original) != nil else {
            throw PhotoRotationError.unsupported("The photo is incomplete or damaged.")
        }
        let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] ?? [:]
        let current = (properties[kCGImagePropertyOrientation] as? NSNumber)?.intValue ?? 1
        guard let target = ExifOrientation.rotated(current, direction) else {
            throw PhotoRotationError.unsupported("The photo has an invalid orientation value (\(current)).")
        }

        let output = NSMutableData()
        guard let type = CGImageSourceGetType(source),
              let destination = CGImageDestinationCreateWithData(output as CFMutableData, type, 1, nil) else {
            throw PhotoRotationError.writeFailed("ImageIO could not create the output.")
        }
        var copyError: Unmanaged<CFError>?
        let copied = CGImageDestinationCopyImageSource(
            destination, source, [kCGImageDestinationOrientation: target] as CFDictionary, &copyError
        )
        guard copied else {
            let reason = copyError?.takeRetainedValue().localizedDescription ?? "ImageIO lossless copy failed"
            throw PhotoRotationError.unsupported(reason)
        }
        let data = output as Data
        try verify(original: original, rotated: data, expectedOrientation: target)
        return (data, target)
    }

    nonisolated static func verify(original: Data, rotated: Data, expectedOrientation: Int) throws {
        let options = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let before = CGImageSourceCreateWithData(original as CFData, options),
              let after = CGImageSourceCreateWithData(rotated as CFData, options),
              CGImageSourceGetStatus(after) == .statusComplete else {
            throw PhotoRotationError.verificationFailed("output is unreadable")
        }
        guard CGImageSourceGetType(after) as String? == UTType.jpeg.identifier,
              CGImageSourceGetCount(after) == CGImageSourceGetCount(before) else {
            throw PhotoRotationError.verificationFailed("format or image count changed")
        }

        // Everything except APP1 (EXIF and XMP) must be byte-identical: frame and scan
        // headers, entropy-coded data, quantization and Huffman tables, ICC profile,
        // other application segments, and data after EOI such as MPF gain maps.
        guard let beforeSegments = JPEGSegments.parse(original),
              let afterSegments = JPEGSegments.parse(rotated) else {
            throw PhotoRotationError.verificationFailed("JPEG structure is malformed")
        }
        guard beforeSegments.preserved == afterSegments.preserved else {
            throw PhotoRotationError.verificationFailed("compressed image data changed")
        }

        let beforeProperties = CGImageSourceCopyPropertiesAtIndex(before, 0, nil) as? [CFString: Any] ?? [:]
        let afterProperties = CGImageSourceCopyPropertiesAtIndex(after, 0, nil) as? [CFString: Any] ?? [:]
        guard (afterProperties[kCGImagePropertyOrientation] as? NSNumber)?.intValue == expectedOrientation else {
            throw PhotoRotationError.verificationFailed("orientation was not updated")
        }
        try compare(flattened(beforeProperties), flattened(afterProperties),
                    orientationKeys: ["Orientation", "{TIFF}.Orientation"], allowedAdditions: addedProperties,
                    hasNonSRGBProfile: hasNonSRGBProfile(afterProperties), colorSpaceKey: "{Exif}.ColorSpace")

        let afterTags = metadataTags(after)
        if let xmpOrientation = afterTags["tiff:Orientation"], xmpOrientation != String(expectedOrientation) {
            throw PhotoRotationError.verificationFailed("XMP orientation disagrees with EXIF")
        }
        try compare(metadataTags(before), afterTags,
                    orientationKeys: ["tiff:Orientation"], allowedAdditions: addedTags,
                    hasNonSRGBProfile: hasNonSRGBProfile(afterProperties), colorSpaceKey: "exif:ColorSpace")
    }

    /// When a JPEG has no orientation tag, ImageIO rewrites EXIF and fills in these
    /// standard defaults. They may be added, but no existing value may change or disappear.
    nonisolated private static let addedProperties: Set<String> = [
        "DPIWidth", "DPIHeight", "{Exif}.ColorSpace", "{Exif}.ComponentsConfiguration", "{Exif}.ExifVersion",
        "{Exif}.FlashPixVersion", "{TIFF}.XResolution", "{TIFF}.YResolution", "{TIFF}.ResolutionUnit"
    ]
    nonisolated private static let addedTags: Set<String> = [
        "exif:ColorSpace", "exif:ComponentsConfiguration", "exif:ComponentsConfiguration[0]",
        "exif:ComponentsConfiguration[1]", "exif:ComponentsConfiguration[2]", "exif:ComponentsConfiguration[3]",
        "exif:ExifVersion", "exif:FlashPixVersion", "tiff:XResolution", "tiff:YResolution", "tiff:ResolutionUnit"
    ]

    nonisolated private static func compare(_ before: [String: String], _ after: [String: String],
                                            orientationKeys: Set<String>, allowedAdditions: Set<String>,
                                            hasNonSRGBProfile: Bool, colorSpaceKey: String) throws {
        for (key, value) in before where !orientationKeys.contains(key) && after[key] != value {
            throw PhotoRotationError.verificationFailed("\(key) changed")
        }
        for key in after.keys where before[key] == nil && !orientationKeys.contains(key) {
            guard allowedAdditions.contains(key) else {
                throw PhotoRotationError.verificationFailed("unexpected \(key) added")
            }
            // EXIF ColorSpace 1 claims sRGB, which would contradict a wide-gamut ICC profile.
            if key == colorSpaceKey, hasNonSRGBProfile {
                throw PhotoRotationError.verificationFailed("conflicting color space would be added")
            }
        }
    }

    nonisolated private static func hasNonSRGBProfile(_ properties: [CFString: Any]) -> Bool {
        guard let profile = properties[kCGImagePropertyProfileName] as? String else { return false }
        return !profile.localizedCaseInsensitiveContains("sRGB")
    }

    /// Flattens nested property dictionaries into "{Group}.Key" paths with stable descriptions.
    nonisolated private static func flattened(_ properties: [CFString: Any], prefix: String = "") -> [String: String] {
        var result: [String: String] = [:]
        for (key, value) in properties {
            let path = prefix + (key as String)
            if let group = value as? [CFString: Any] {
                result.merge(flattened(group, prefix: path + ".")) { $1 }
            } else {
                result[path] = String(describing: value)
            }
        }
        return result
    }

    nonisolated private static func unsupportedReason(_ source: CGImageSource) -> String? {
        guard CGImageSourceGetType(source) as String? == UTType.jpeg.identifier else {
            return unsupportedFormatMessage
        }
        guard CGImageSourceGetStatus(source) == .statusComplete else {
            return "The photo is incomplete or damaged."
        }
        guard CGImageSourceGetCount(source) == 1 else {
            return "Photos with several images can't be rotated."
        }
        return nil
    }

    nonisolated private static func metadataTags(_ source: CGImageSource) -> [String: String] {
        guard let metadata = CGImageSourceCopyMetadataAtIndex(source, 0, nil) else { return [:] }
        var tags: [String: String] = [:]
        CGImageMetadataEnumerateTagsUsingBlock(
            metadata, nil, [kCGImageMetadataEnumerateRecursively: true] as CFDictionary
        ) { path, tag in
            // Arrays and structures are compared through their enumerated children.
            switch CGImageMetadataTagGetType(tag) {
            case .arrayUnordered, .arrayOrdered, .alternateArray, .alternateText, .structure:
                tags[path as String] = "container"
            default:
                tags[path as String] = String(describing: CGImageMetadataTagCopyValue(tag) ?? "" as CFString)
            }
            return true
        }
        return tags
    }
}

/// Identity of a file on disk, used to detect concurrent external modification.
private struct FileSnapshot: Equatable {
    let fileNumber: Int?
    let size: Int?
    let modified: Date?

    nonisolated init(_ url: URL) throws {
        let attributes: [FileAttributeKey: Any]
        do { attributes = try FileManager.default.attributesOfItem(atPath: url.path) } catch {
            throw PhotoRotationError.unreadable
        }
        guard attributes[.type] as? FileAttributeType == .typeRegular else { throw PhotoRotationError.unreadable }
        fileNumber = (attributes[.systemFileNumber] as? NSNumber)?.intValue
        size = (attributes[.size] as? NSNumber)?.intValue
        modified = attributes[.modificationDate] as? Date
    }
}

/// Splits a JPEG into marker segments so unchanged parts can be compared byte for byte.
struct JPEGSegments {
    /// All bytes except APP1 segments, in file order, each as its own chunk.
    let preserved: [Data]

    nonisolated static func parse(_ data: Data) -> JPEGSegments? {
        let bytes = [UInt8](data)
        guard bytes.count >= 4, bytes[0] == 0xFF, bytes[1] == 0xD8 else { return nil }
        var preserved: [Data] = [Data(bytes[0..<2])]
        var index = 2
        while index < bytes.count {
            guard index + 1 < bytes.count, bytes[index] == 0xFF else { return nil }
            let marker = bytes[index + 1]
            if marker == 0xFF { index += 1; continue }
            if marker == 0xD9 {
                preserved.append(Data(bytes[index...]))
                return JPEGSegments(preserved: preserved)
            }
            if marker == 0x01 || (0xD0...0xD7).contains(marker) {
                preserved.append(Data(bytes[index..<(index + 2)]))
                index += 2
                continue
            }
            guard index + 3 < bytes.count else { return nil }
            let length = Int(bytes[index + 2]) << 8 | Int(bytes[index + 3])
            var end = index + 2 + length
            guard length >= 2, end <= bytes.count else { return nil }
            if marker == 0xDA {
                // Entropy-coded data runs to the next marker that isn't stuffing or a restart.
                while end + 1 < bytes.count,
                      !(bytes[end] == 0xFF && bytes[end + 1] != 0 && !(0xD0...0xD7).contains(bytes[end + 1])) {
                    end += 1
                }
                guard end + 1 < bytes.count else { return nil }
            }
            if marker != 0xE1 { preserved.append(Data(bytes[index..<end])) }
            index = end
        }
        return nil
    }
}
