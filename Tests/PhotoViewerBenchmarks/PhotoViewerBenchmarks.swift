import AppKit
import SwiftUI
import XCTest
@testable import PhotoViewer

/// Benchmark names are compared across commits by `scripts/benchmark.sh`. Rename one only
/// together with the change that makes its old numbers meaningless.
final class DecodeBenchmarks: BenchmarkCase {
    /// Decodes a screenful of grid thumbnails into an empty cache.
    func testColdGridThumbnails() async throws {
        let photos = Array(try BenchmarkFixtures.photos(in: BenchmarkFixtures.largeFolder()).prefix(48))
        try await benchmark("decode.gridThumbnails.cold") {
            let pipeline = ImagePipeline()
            return await measure {
                await withTaskGroup(of: Void.self) { group in
                    for photo in photos {
                        group.addTask { _ = await pipeline.image(for: photo, maxPixel: 384) }
                    }
                }
            }
        }
    }

    /// Scrolls quickly past most of a folder, then times the thumbnails the user stopped on.
    /// Cells that scrolled away cancel their requests, as SwiftUI cancels their `.task`.
    func testThumbnailsAfterFastScroll() async throws {
        let photos = try BenchmarkFixtures.photos(in: BenchmarkFixtures.largeFolder())
        let skipped = photos.dropLast(12)
        let visible = photos.suffix(12)
        try await benchmark("decode.gridThumbnails.afterFastScroll", iterations: 5) {
            let pipeline = ImagePipeline()
            let abandoned = skipped.map { photo in
                Task { _ = await pipeline.image(for: photo, maxPixel: 384) }
            }
            // Let the requests start, as cells stay on screen for a moment while scrolling.
            try await Task.sleep(for: .milliseconds(20))
            abandoned.forEach { $0.cancel() }
            let duration = await measure {
                await withTaskGroup(of: Void.self) { group in
                    for photo in visible {
                        group.addTask { _ = await pipeline.image(for: photo, maxPixel: 384) }
                    }
                }
            }
            // Finish leftover work so it does not slow the next iteration.
            for task in abandoned { await task.value }
            return duration
        }
    }

    /// Opens a photo while grid thumbnails are still decoding and its neighbours are prefetched
    /// right after it, then times the photo on screen. Prefetches must not run before it.
    func testPhotoViewDecodeWhileBusy() async throws {
        let photos = try BenchmarkFixtures.photos(in: BenchmarkFixtures.largeFolder())
        let shown = photos[0]
        let neighbours = Array(photos[1...8])
        let thumbnails = Array(photos[9...40])
        try await benchmark("decode.photoView.whileBusy", iterations: 5) {
            let pipeline = ImagePipeline()
            let grid = thumbnails.map { photo in
                Task { _ = await pipeline.image(for: photo, maxPixel: 384) }
            }
            try await Task.sleep(for: .milliseconds(10))
            let duration = await measure {
                async let image = pipeline.image(for: shown, maxPixel: 3072)
                try? await Task.sleep(for: .milliseconds(5))
                let prefetches = neighbours.map { photo in
                    Task { _ = await pipeline.image(for: photo, maxPixel: 3072, priority: .utility) }
                }
                _ = await image
                prefetches.forEach { $0.cancel() }
            }
            for task in grid { await task.value }
            return duration
        }
    }

    /// Decodes the photo view image at a full-screen size.
    func testPhotoViewDecode() async throws {
        let photo = try XCTUnwrap(try BenchmarkFixtures.photos(in: BenchmarkFixtures.largeFolder()).first)
        try await benchmark("decode.photoView.fit") {
            let pipeline = ImagePipeline()
            return await measure { _ = await pipeline.image(for: photo, maxPixel: 3072) }
        }
    }
}

final class CatalogBenchmarks: BenchmarkCase {
    func testScanByFilename() async throws {
        let folder = try BenchmarkFixtures.smallFolder()
        try await benchmark("scan.filename") {
            await measure { _ = try? PhotoCatalog.scan(folder, sort: .filename, captureDates: CaptureDateCache()) }
        }
    }

    /// First visit to a folder in capture-date order: every file's metadata is read.
    func testScanByCaptureDateCold() async throws {
        let folder = try BenchmarkFixtures.smallFolder()
        try await benchmark("scan.captureDate.cold", iterations: 5) {
            let cache = CaptureDateCache()
            return await measure { _ = try? PhotoCatalog.scan(folder, sort: .captureDate, captureDates: cache) }
        }
    }

    /// Rescan of a folder whose capture dates are already cached.
    func testScanByCaptureDateWarm() async throws {
        let folder = try BenchmarkFixtures.smallFolder()
        let cache = CaptureDateCache()
        _ = try PhotoCatalog.scan(folder, sort: .captureDate, captureDates: cache)
        try await benchmark("scan.captureDate.warm") {
            await measure { _ = try? PhotoCatalog.scan(folder, sort: .captureDate, captureDates: cache) }
        }
    }

    /// 100 files of a 2,000-photo folder change while two tabs show it, as when an export
    /// overwrites part of a folder. Times the rescan that notices the change, including both
    /// tabs' cache invalidation. Kept small because the original code is quadratic here.
    func testRefreshAfterFilesChanged() async throws {
        let folder = try BenchmarkFixtures.copyOfSmallFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let pipeline = ImagePipeline()
        let captureDates = CaptureDateCache()
        let tabs = try (0..<2).map { _ in
            BrowserModel(defaults: try XCTUnwrap(UserDefaults(suiteName: UUID().uuidString)),
                         restoreOnLaunch: false, imagePipeline: pipeline, captureDates: captureDates)
        }
        let count = BenchmarkFixtures.smallPhotoCount
        for tab in tabs { tab.selectFolder(folder) }
        try await waitUntil { tabs.allSatisfy { $0.photos.count == count && !$0.isLoading } }
        let files = tabs[0].photos.prefix(100).map(\.url)
        var stamp = Date()

        try await benchmark("refresh.filesChanged", iterations: 3) {
            stamp += 60
            for url in files {
                try FileManager.default.setAttributes([.modificationDate: stamp], ofItemAtPath: url.path)
            }
            let tab = tabs[0]
            let duration = try await measure {
                tab.refresh()
                try await waitUntil { !tab.isLoading && matches(tab.photos.first?.modifiedAt, stamp) }
            }
            // The other tab rescans after a debounce; let it finish before the next iteration.
            try await waitUntil { matches(tabs[1].photos.first?.modifiedAt, stamp) && !tabs[1].isLoading }
            return duration
        }
    }

    private func matches(_ date: Date?, _ expected: Date) -> Bool {
        date.map { abs($0.timeIntervalSince(expected)) < 0.01 } ?? false
    }
}

final class InterfaceBenchmarks: BenchmarkCase {
    private static let photoCount = 5_000
    private static let steps = 60

    /// Arrow keys through a large grid. Each step includes SwiftUI's update, layout and drawing.
    func testGridArrowNavigation() async throws {
        let (model, window) = try makeWindow()
        defer { window.close() }
        try await benchmark("ui.grid.arrowNavigation") {
            model.selectPhoto(model.photos[0].url)
            drainMainRunLoop()
            return await measure {
                for _ in 0..<Self.steps {
                    model.moveGridSelection(1)
                    drainMainRunLoop()
                }
            }
        }
    }

    /// Arrow keys through a large folder in photo view, with the grid kept alive behind it.
    func testPhotoViewArrowNavigation() async throws {
        let (model, window) = try makeWindow()
        defer { window.close() }
        model.openSelectedPhoto()
        drainMainRunLoop()
        try await benchmark("ui.photoView.arrowNavigation") {
            model.selectPhoto(model.photos[0].url)
            drainMainRunLoop()
            return await measure {
                for _ in 0..<Self.steps {
                    model.advance(1)
                    drainMainRunLoop()
                }
            }
        }
    }

    /// Pans a 12-megapixel photo at actual size, one trackpad scroll event per frame.
    func testPanAtActualSize() async throws {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1440, height: 900),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let view = PhotoCanvasView(frame: NSRect(x: 0, y: 0, width: 1440, height: 900))
        view.wantsLayer = true
        window.contentView = view
        let cgImage = BenchmarkFixtures.makeImage(width: 4000, height: 3000)
        let image = NSImage(cgImage: cgImage, size: NSSize(width: cgImage.width, height: cgImage.height))
        view.configure(image: image, photoID: URL(fileURLWithPath: "/benchmark.jpg"), actualSize: true,
                       zoomScale: 1, isOriginal: true, isFullScreen: false,
                       onZoom: { _ in }, onDoubleClick: {})
        view.layoutSubtreeIfNeeded()
        view.display()
        let right = try scrollEvent(dx: -12, dy: -8)
        let left = try scrollEvent(dx: 12, dy: 8)
        try await benchmark("ui.canvas.panActualSize", iterations: 5) {
            await measure {
                for step in 0..<20 {
                    view.scrollWheel(with: step / 5 % 2 == 0 ? right : left)
                    view.displayIfNeeded()
                    CATransaction.flush()
                }
            }
        }
    }

    private func makeWindow() throws -> (BrowserModel, NSWindow) {
        let model = BrowserModel(defaults: try XCTUnwrap(UserDefaults(suiteName: UUID().uuidString)),
                                 restoreOnLaunch: false, imagePipeline: ImagePipeline())
        // Files that do not exist decode to nothing quickly, so only interface work is timed.
        let folder = URL(fileURLWithPath: "/PhotoViewerBenchmark-\(UUID().uuidString)")
        model.folder = folder
        model.photos = (0..<Self.photoCount).map { index in
            Photo(url: folder.appendingPathComponent(String(format: "IMG_%05d.jpg", index)),
                  modifiedAt: Date(timeIntervalSinceReferenceDate: Double(index)), fileSize: 1_000, capturedAt: nil)
        }
        model.selectPhoto(model.photos[0].url)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1440, height: 900),
                              styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: ContentView(model: model, rotation: PhotoRotationController()))
        window.layoutIfNeeded()
        drainMainRunLoop()
        return (model, window)
    }

    private func scrollEvent(dx: Int32, dy: Int32) throws -> NSEvent {
        let cgEvent = try XCTUnwrap(CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 2,
                                            wheel1: dy, wheel2: dx, wheel3: 0))
        let event = try XCTUnwrap(NSEvent(cgEvent: cgEvent))
        XCTAssertNotEqual(event.scrollingDeltaX, 0)
        return event
    }
}
