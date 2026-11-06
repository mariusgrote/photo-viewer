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

/// Opening and stepping through 12-megapixel photos, timed until the photo on screen is the
/// selected one at full quality. Anything shown before that, a blank view or the blurry grid
/// thumbnail, counts as waiting. Instant is 0 ms plus a frame.
final class PhotoViewBenchmarks: BenchmarkCase {
    /// Selects a photo in the grid, looks at it for a moment, then opens it.
    func testOpenFromGrid() async throws {
        let folder = try BenchmarkFixtures.cameraFolder()
        var index = 0
        try await benchmark("ui.photoView.openFromGrid", iterations: 5) {
            let (model, window) = try await makeWindow(showing: folder)
            defer { window.close() }
            index = (index + 5) % (model.photos.count - 1)
            model.moveGridSelection(index)
            // Long enough to decode the photo in the background on a slow machine, so this
            // times opening rather than a race with that decode.
            try await settle(milliseconds: 700)
            return try await measure {
                model.openSelectedPhoto()
                try await waitUntilSharp(model, window)
            }
        }
    }

    /// Steps through photos at a browsing pace, 300 ms per photo.
    func testStepAtBrowsingPace() async throws {
        let folder = try BenchmarkFixtures.cameraFolder()
        try await benchmark("ui.photoView.stepBrowsing", iterations: 3) {
            let (model, window) = try await makeWindow(showing: folder)
            defer { window.close() }
            model.openSelectedPhoto()
            try await waitUntilSharp(model, window)
            try await settle(milliseconds: 300)
            var waited = Duration.zero
            for _ in 0..<12 {
                let start = ContinuousClock.now
                model.advance(1)
                try await waitUntilSharp(model, window)
                waited += ContinuousClock.now - start
                try await Task.sleep(until: start + .milliseconds(300))
            }
            return waited
        }
    }

    /// Holds the right arrow key: a step every 85 ms, macOS's default key repeat. Times how
    /// long each step showed something other than its photo at full quality, up to the next step.
    func testHoldArrowKey() async throws {
        let folder = try BenchmarkFixtures.cameraFolder()
        try await benchmark("ui.photoView.holdArrowKey", iterations: 3) {
            let (model, window) = try await makeWindow(showing: folder)
            defer { window.close() }
            model.openSelectedPhoto()
            try await waitUntilSharp(model, window)
            try await settle(milliseconds: 300)
            var waited = Duration.zero
            for _ in 0..<16 {
                let start = ContinuousClock.now
                model.advance(1)
                while !isSharp(model, window), ContinuousClock.now < start + .milliseconds(85) {
                    try await Task.sleep(for: .milliseconds(1))
                    drainMainRunLoop()
                }
                waited += min(ContinuousClock.now - start, .milliseconds(85))
                try await Task.sleep(until: start + .milliseconds(85))
            }
            return waited
        }
    }

    /// Holds the right arrow key from a photo the grid never showed, so neither it nor the next
    /// photos have a thumbnail yet. Times how long the photo view showed nothing at all.
    func testBlankWhileHoldingArrowKey() async throws {
        let folder = try BenchmarkFixtures.cameraFolder()
        try await benchmark("ui.photoView.blankWhileHoldingArrowKey", iterations: 3) {
            let (model, window) = try await makeWindow(showing: folder)
            defer { window.close() }
            model.selectPhoto(model.photos[30].url)
            model.openSelectedPhoto()
            try await waitUntilSharp(model, window)
            var blank = Duration.zero
            for _ in 0..<16 {
                let start = ContinuousClock.now
                model.advance(1)
                var last = start
                while ContinuousClock.now < start + .milliseconds(85) {
                    drainMainRunLoop()
                    let now = ContinuousClock.now
                    if canvas(in: window.contentView)?.shownPhoto == nil { blank += now - last }
                    last = now
                    try await Task.sleep(for: .milliseconds(1))
                }
            }
            return blank
        }
    }

    private func makeWindow(showing folder: URL) async throws -> (BrowserModel, NSWindow) {
        let model = BrowserModel(defaults: try XCTUnwrap(UserDefaults(suiteName: UUID().uuidString)),
                                 restoreOnLaunch: false, imagePipeline: ImagePipeline())
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1440, height: 900),
                              styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: ContentView(model: model, rotation: PhotoRotationController()))
        model.selectFolder(folder)
        try await waitUntil { !model.photos.isEmpty && !model.isLoading }
        window.layoutIfNeeded()
        drainMainRunLoop()
        // Let the grid's thumbnails load, as they would before anyone opens a photo. The grid
        // shows about 24 at this window size and loads a few rows beyond.
        let visible = model.photos.prefix(24)
        try await waitUntil {
            self.drainMainRunLoop()
            return visible.allSatisfy { model.imagePipeline.cachedImage(for: $0, maxPixel: model.gridThumbnailPixelSize) != nil }
        }
        return (model, window)
    }

    private func settle(milliseconds: Int) async throws {
        let end = ContinuousClock.now + .milliseconds(milliseconds)
        while ContinuousClock.now < end {
            try await Task.sleep(for: .milliseconds(5))
            drainMainRunLoop()
        }
    }

    private func waitUntilSharp(_ model: BrowserModel, _ window: NSWindow) async throws {
        try await waitUntil {
            self.drainMainRunLoop()
            return self.isSharp(model, window)
        }
    }

    /// The canvas shows the selected photo, decoded for the photo view rather than the grid.
    private func isSharp(_ model: BrowserModel, _ window: NSWindow) -> Bool {
        guard let shown = canvas(in: window.contentView)?.shownPhoto, shown.id == model.selectedURL else { return false }
        return shown.pixels >= 1024
    }

    private func canvas(in view: NSView?) -> PhotoCanvasView? {
        guard let view else { return nil }
        if let canvas = view as? PhotoCanvasView { return canvas }
        for subview in view.subviews { if let canvas = canvas(in: subview) { return canvas } }
        return nil
    }
}
