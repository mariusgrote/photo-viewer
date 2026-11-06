import AppKit
import XCTest
@testable import PhotoViewer

/// Counts decodes per file name and can hold one file's decode until released.
final class RecordingDecoder: @unchecked Sendable {
    private let lock = NSLock()
    private var counts: [String: Int] = [:]
    private var gates: [String: DispatchSemaphore] = [:]

    func count(_ name: String) -> Int { lock.withLock { counts[name] ?? 0 } }

    func hold(_ name: String) { lock.withLock { gates[name] = DispatchSemaphore(value: 0) } }

    func release(_ name: String) { lock.withLock { gates.removeValue(forKey: name) }?.signal() }

    func decode(_ url: URL, maxPixel: Int) -> CGImage? {
        let gate = lock.withLock {
            counts[url.lastPathComponent, default: 0] += 1
            return gates[url.lastPathComponent]
        }
        gate?.wait()
        let context = CGContext(data: nil, width: 2, height: 2, bitsPerComponent: 8, bytesPerRow: 0,
                                space: CGColorSpaceCreateDeviceRGB(),
                                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        return context?.makeImage()
    }
}

@MainActor
final class PhotoCacheTests: XCTestCase {
    private var root: URL!

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: root)
    }

    func testFolderChangesKeepUnrelatedCachedImagesAndPendingDecodes() async throws {
        let first = try makeFolder("first", files: ["a.png", "b.png"])
        let second = try makeFolder("second", files: ["c.png"])
        let decoder = RecordingDecoder()
        defer { decoder.release("c.png") }
        let pipeline = ImagePipeline { decoder.decode($0, maxPixel: $1.longerSide) }
        let left = try makeModel(pipeline)
        let right = try makeModel(pipeline)

        left.selectFolder(first)
        await waitUntil { left.photos.count == 2 }
        for photo in left.photos { _ = await pipeline.image(for: photo, maxPixel: 64) }
        let a = try photo(named: "a.png", in: left)
        let b = try photo(named: "b.png", in: left)

        right.selectFolder(second)
        await waitUntil { right.photos.count == 1 }
        let c = try photo(named: "c.png", in: right)
        decoder.hold("c.png")
        let pending = Task { await pipeline.image(for: c, maxPixel: 64) }
        await waitUntil { decoder.count("c.png") == 1 }

        // Activating folders in one browser keeps the other browser's pending decode.
        left.selectFolder(second)
        await waitUntil { left.folder == second.standardizedFileURL && left.photos.count == 1 }
        left.selectFolder(first)
        await waitUntil { left.folder == first.standardizedFileURL && left.photos.count == 2 }
        XCTAssertNotNil(pipeline.cachedImage(for: a, maxPixel: 64))
        XCTAssertNotNil(pipeline.cachedImage(for: b, maxPixel: 64))

        try Data().write(to: first.appendingPathComponent("d.png"))
        left.refresh()
        await waitUntil { left.photos.count == 3 }
        XCTAssertNotNil(pipeline.cachedImage(for: a, maxPixel: 64))
        XCTAssertNotNil(pipeline.cachedImage(for: b, maxPixel: 64))

        decoder.release("c.png")
        let decodedC = await pending.value
        XCTAssertNotNil(decodedC)
        XCTAssertNotNil(pipeline.cachedImage(for: c, maxPixel: 64))
        XCTAssertEqual(decoder.count("c.png"), 1)

        // Only the changed file is decoded again.
        try change(a.url, offset: 10)
        left.refresh()
        await waitUntil { (try? self.photo(named: "a.png", in: left).signature) != a.signature }
        let changedA = try photo(named: "a.png", in: left)
        XCTAssertNotEqual(changedA.signature, a.signature)
        XCTAssertNil(pipeline.cachedImage(for: a, maxPixel: 64))
        XCTAssertNotNil(pipeline.cachedImage(for: b, maxPixel: 64))
        _ = await pipeline.image(for: changedA, maxPixel: 64)
        XCTAssertEqual(decoder.count("a.png"), 2)

        // Rotation invalidates the rotated file only.
        let controller = PhotoRotationController(rotate: { url, _ in
            try PhotoCacheTests.change(url, offset: 20)
            return 6
        }, checkSupport: { _ in .supported })
        await controller.rotate(b.url, .clockwise, in: left)
        XCTAssertNil(controller.errorMessage)
        XCTAssertNil(pipeline.cachedImage(for: b, maxPixel: 64))
        XCTAssertNotNil(pipeline.cachedImage(for: changedA, maxPixel: 64))
        XCTAssertNotNil(pipeline.cachedImage(for: c, maxPixel: 64))
        await waitUntil { (try? self.photo(named: "b.png", in: left).signature) != b.signature }
        XCTAssertNotNil(pipeline.cachedImage(for: changedA, maxPixel: 64))
        XCTAssertEqual(decoder.count("a.png"), 2)
        XCTAssertEqual(decoder.count("b.png"), 1)
    }

    func testRotationInOneBrowserRefreshesAnotherShowingTheFile() async throws {
        let folder = try makeFolder("shared", files: ["a.png", "b.png"])
        let decoder = RecordingDecoder()
        defer { decoder.release("a.png") }
        let pipeline = ImagePipeline { decoder.decode($0, maxPixel: $1.longerSide) }
        let left = try makeModel(pipeline)
        let right = try makeModel(pipeline)
        left.selectFolder(folder)
        right.selectFolder(folder)
        await waitUntil { left.photos.count == 2 && right.photos.count == 2 }
        let a = try photo(named: "a.png", in: right)
        let b = try photo(named: "b.png", in: right)
        _ = await pipeline.image(for: b, maxPixel: 64)

        decoder.hold("a.png")
        let pending = Task { await pipeline.image(for: a, maxPixel: 64) }
        await waitUntil { decoder.count("a.png") == 1 }

        let controller = PhotoRotationController(rotate: { url, _ in
            try PhotoCacheTests.change(url, offset: 10)
            return 6
        }, checkSupport: { _ in .supported })
        await controller.rotate(a.url, .clockwise, in: left)
        XCTAssertNil(controller.errorMessage)

        // The other browser picks up the new version without a folder switch.
        await waitUntil { (try? self.photo(named: "a.png", in: right).signature) != a.signature }
        let rotated = try photo(named: "a.png", in: right)
        XCTAssertNotEqual(rotated.signature, a.signature)

        // The decode started before rotation still answers its waiter but is not cached as current.
        decoder.release("a.png")
        let earlier = await pending.value
        XCTAssertNotNil(earlier)
        XCTAssertNil(pipeline.cachedImage(for: a, maxPixel: 64))
        let reloaded = await pipeline.image(for: rotated, maxPixel: 64)
        XCTAssertNotNil(reloaded)
        XCTAssertEqual(decoder.count("a.png"), 2)
        XCTAssertNotNil(pipeline.cachedImage(for: b, maxPixel: 64))
        XCTAssertEqual(decoder.count("b.png"), 1)
    }

    func testFileSignatureIdentityPreservesSubsecondChanges() {
        let first = FileSignature(modifiedAt: Date(timeIntervalSince1970: 1000.1), size: 10)
        let second = FileSignature(modifiedAt: Date(timeIntervalSince1970: 1000.2), size: 10)
        XCTAssertNotEqual(first.cacheIdentity, second.cacheIdentity)
    }

    // MARK: Capture dates

    func testCaptureDatesAreReadOncePerFileVersion() throws {
        let folder = try makeFolder("dates", files: ["a.jpg", "b.jpg", "c.jpg"])
        try setModified(folder.appendingPathComponent("b.jpg"), Date(timeIntervalSince1970: 2_000))
        let reader = RecordingDateReader(dates: [
            "a.jpg": Date(timeIntervalSince1970: 3_000),
            "c.jpg": Date(timeIntervalSince1970: 1_000)
        ])
        let cache = CaptureDateCache { reader.read($0) }

        XCTAssertEqual(try PhotoCatalog.scan(folder, sort: .filename, captureDates: cache).map(\.name),
                       ["a.jpg", "b.jpg", "c.jpg"])
        XCTAssertEqual(reader.total, 0)

        // b has no capture metadata and sorts by its modification date.
        XCTAssertEqual(try PhotoCatalog.scan(folder, sort: .captureDate, captureDates: cache).map(\.name),
                       ["c.jpg", "b.jpg", "a.jpg"])
        XCTAssertEqual(try PhotoCatalog.scan(folder, sort: .captureDate, captureDates: cache).map(\.name),
                       ["c.jpg", "b.jpg", "a.jpg"])
        XCTAssertEqual(reader.total, 3)
        XCTAssertEqual(reader.count("b.jpg"), 1)

        // The same folder through a path that is not standardized shares the cached dates.
        let alias = folder.appendingPathComponent("..").appendingPathComponent(folder.lastPathComponent)
        XCTAssertEqual(try PhotoCatalog.scan(alias, sort: .captureDate, captureDates: cache).map(\.name),
                       ["c.jpg", "b.jpg", "a.jpg"])
        XCTAssertEqual(reader.total, 3)
        XCTAssertEqual(cache.count, 3)

        // A changed file is read again and moves to its new position.
        reader.set("a.jpg", Date(timeIntervalSince1970: 500))
        try change(folder.appendingPathComponent("a.jpg"), offset: 10)
        XCTAssertEqual(try PhotoCatalog.scan(folder, sort: .captureDate, captureDates: cache).map(\.name),
                       ["a.jpg", "c.jpg", "b.jpg"])
        XCTAssertEqual(reader.count("a.jpg"), 2)
        XCTAssertEqual(reader.total, 4)

        // Removed files are forgotten; a recreated file is read again.
        try FileManager.default.removeItem(at: folder.appendingPathComponent("c.jpg"))
        XCTAssertEqual(try PhotoCatalog.scan(folder, sort: .captureDate, captureDates: cache).map(\.name),
                       ["a.jpg", "b.jpg"])
        XCTAssertEqual(cache.count, 2)
        try Data([1]).write(to: folder.appendingPathComponent("c.jpg"))
        _ = try PhotoCatalog.scan(folder, sort: .captureDate, captureDates: cache)
        XCTAssertEqual(reader.count("c.jpg"), 2)
        XCTAssertEqual(reader.total, 5)
    }

    func testCaptureDateCacheStaysBounded() throws {
        let reader = RecordingDateReader(dates: [:])
        let cache = CaptureDateCache(limit: 2) { reader.read($0) }
        let signature = FileSignature(modifiedAt: Date(timeIntervalSince1970: 1), size: 1)
        for folder in ["x", "y", "z"] {
            _ = cache.date(at: URL(fileURLWithPath: "/tmp/\(folder)/photo.jpg"), signature: signature)
        }
        XCTAssertLessThanOrEqual(cache.count, 2)
        _ = cache.date(at: URL(fileURLWithPath: "/tmp/z/photo.jpg"), signature: signature)
        XCTAssertEqual(reader.total, 3)
    }

    // MARK: Fixtures

    private func makeFolder(_ name: String, files: [String]) throws -> URL {
        let folder = root.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        for file in files { try Data().write(to: folder.appendingPathComponent(file)) }
        return folder
    }

    private func makeModel(_ pipeline: ImagePipeline) throws -> BrowserModel {
        BrowserModel(defaults: try XCTUnwrap(UserDefaults(suiteName: UUID().uuidString)), restoreOnLaunch: false,
                     imagePipeline: pipeline, captureDates: CaptureDateCache())
    }

    private func photo(named name: String, in model: BrowserModel) throws -> Photo {
        try XCTUnwrap(model.photos.first { $0.name == name })
    }

    /// Rewrites a file with different contents and a later modification date.
    nonisolated static func change(_ url: URL, offset: TimeInterval) throws {
        try Data(repeating: 7, count: Int(offset)).write(to: url)
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(offset)],
                                              ofItemAtPath: url.path)
    }

    private func change(_ url: URL, offset: TimeInterval) throws { try Self.change(url, offset: offset) }

    private func setModified(_ url: URL, _ date: Date) throws {
        try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: url.path)
    }

    private func waitUntil(_ condition: () -> Bool) async {
        for _ in 0..<150 {
            if condition() { return }
            try? await Task.sleep(for: .milliseconds(20))
        }
    }
}

private final class RecordingDateReader: @unchecked Sendable {
    private let lock = NSLock()
    private var dates: [String: Date]
    private var counts: [String: Int] = [:]

    init(dates: [String: Date]) { self.dates = dates }

    var total: Int { lock.withLock { counts.values.reduce(0, +) } }
    func count(_ name: String) -> Int { lock.withLock { counts[name] ?? 0 } }
    func set(_ name: String, _ date: Date) { lock.withLock { dates[name] = date } }

    func read(_ url: URL) -> Date? {
        lock.withLock {
            counts[url.lastPathComponent, default: 0] += 1
            return dates[url.lastPathComponent]
        }
    }
}
