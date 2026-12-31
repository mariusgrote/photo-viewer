import Foundation
import XCTest
@testable import PhotoViewer

@MainActor
final class BrowserModelTests: XCTestCase {
    func testZoomStepsAndPhotoChangeResetToFit() throws {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: UUID().uuidString))
        let model = BrowserModel(defaults: defaults)
        let first = URL(fileURLWithPath: "/tmp/first.jpg")
        let second = URL(fileURLWithPath: "/tmp/second.jpg")
        model.photos = [
            Photo(url: first, modifiedAt: nil, capturedAt: nil),
            Photo(url: second, modifiedAt: nil, capturedAt: nil)
        ]
        model.selectPhoto(first)

        model.zoomIn()
        XCTAssertEqual(model.zoomScale, 1.25)
        model.zoomOut()
        XCTAssertEqual(model.zoomScale, 1)
        model.toggleZoom()
        XCTAssertTrue(model.zoomToActualSize)
        model.setZoomScale(2)

        model.selectPhoto(second)
        XCTAssertFalse(model.zoomToActualSize)
        XCTAssertEqual(model.zoomScale, 1)
    }

    func testSelectionFollowsReplacedPhotoList() throws {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: UUID().uuidString))
        let model = BrowserModel(defaults: defaults)
        let urls = (0..<4).map { URL(fileURLWithPath: "/tmp/photo-\($0).jpg") }
        model.photos = urls.map { Photo(url: $0, modifiedAt: nil, capturedAt: nil) }
        model.selectPhoto(urls[2])
        XCTAssertEqual(model.selectedIndex, 2)
        XCTAssertEqual(model.selectedPhoto?.url, urls[2])

        model.photos = urls.reversed().map { Photo(url: $0, modifiedAt: nil, capturedAt: nil) }
        XCTAssertEqual(model.selectedIndex, 1)
        XCTAssertEqual(model.selectedPhoto?.url, urls[2])

        model.selectPhoto(URL(fileURLWithPath: "/tmp/elsewhere.jpg"))
        XCTAssertEqual(model.selectedURL, urls[2])

        model.photos = Array(model.photos.prefix(1))
        XCTAssertNil(model.selectedPhoto)
        XCTAssertEqual(model.selectedIndex, 0)
    }

    func testGridSelectionFollowsSelectionOnlyWhileGridIsShown() throws {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: UUID().uuidString))
        let model = BrowserModel(defaults: defaults)
        let urls = (0..<4).map { URL(fileURLWithPath: "/tmp/photo-\($0).jpg") }
        model.photos = urls.map { Photo(url: $0, modifiedAt: nil, capturedAt: nil) }
        model.selectPhoto(urls[0])
        XCTAssertEqual(model.gridSelection.url, urls[0])

        model.moveGridSelection(1)
        XCTAssertEqual(model.gridSelection.url, urls[1])
        XCTAssertEqual(model.gridSelection.scrollRequest, 1)

        // Behind the photo view the grid shows no selection, so stepping through photos leaves it alone.
        model.isSingleView = true
        XCTAssertNil(model.gridSelection.url)
        model.selectPhoto(urls[3])
        XCTAssertNil(model.gridSelection.url)
        model.isSingleView = false
        XCTAssertEqual(model.gridSelection.url, urls[3])

        model.isFullScreen = true
        XCTAssertNil(model.gridSelection.url)
    }

    func testGridDecodesSelectedPhotoAtPhotoViewSizeBeforeItOpens() async throws {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: UUID().uuidString))
        let sizes = DecodedSizes()
        let pipeline = ImagePipeline { url, size in sizes.record(url, size) }
        let model = BrowserModel(defaults: defaults, imagePipeline: pipeline)
        let urls = (0..<4).map { URL(fileURLWithPath: "/tmp/predecode-\($0).jpg") }
        model.photos = urls.map { Photo(url: $0, modifiedAt: nil, capturedAt: nil) }
        let photoViewSize = DecodeSize(width: 2560, height: 1536)
        model.photoViewDecodeSize = photoViewSize

        // Moving on quickly decodes only where the selection rests.
        model.selectPhoto(urls[1])
        model.selectPhoto(urls[2])
        for _ in 0..<100 where sizes.all.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        try await Task.sleep(for: .milliseconds(150))

        XCTAssertEqual(sizes.all.map(\.url), [urls[2]])
        XCTAssertEqual(sizes.all.first?.size, photoViewSize)
        XCTAssertNotNil(pipeline.cachedImage(for: model.photos[2], size: photoViewSize))
    }

    func testHeldArrowKeyCountsAsSteppingQuickly() async throws {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: UUID().uuidString))
        let model = BrowserModel(defaults: defaults)
        let urls = (0..<4).map { URL(fileURLWithPath: "/tmp/step-\($0).jpg") }
        model.photos = urls.map { Photo(url: $0, modifiedAt: nil, capturedAt: nil) }
        model.selectPhoto(urls[0])

        model.advance(1)
        XCTAssertFalse(model.isSteppingQuickly)
        model.advance(1)
        XCTAssertTrue(model.isSteppingQuickly)
        XCTAssertEqual(model.stepDirection, 1)

        try await Task.sleep(for: .milliseconds(350))
        model.advance(-1)
        XCTAssertFalse(model.isSteppingQuickly)
        XCTAssertEqual(model.stepDirection, -1)
    }

    func testOpeningFoldersPinsAllAndSelectsFirst() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let first = root.appendingPathComponent("first")
        let second = root.appendingPathComponent("second")
        try FileManager.default.createDirectory(at: first, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: second, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let defaults = try XCTUnwrap(UserDefaults(suiteName: UUID().uuidString))
        let model = BrowserModel(defaults: defaults)
        model.openFolders([first, second])
        await waitUntil { model.folder != nil }

        XCTAssertEqual(model.folder, first.standardizedFileURL)
        XCTAssertEqual(model.roots.map(\.url), [first.standardizedFileURL, second.standardizedFileURL])
        XCTAssertNil(model.errorMessage)
    }

    func testOpeningAFileDoesNotPinIt() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try Data().write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }

        let defaults = try XCTUnwrap(UserDefaults(suiteName: UUID().uuidString))
        let model = BrowserModel(defaults: defaults)
        model.openFolders([file])
        await waitUntil { model.errorMessage != nil }

        XCTAssertNil(model.folder)
        XCTAssertTrue(model.roots.isEmpty)
        XCTAssertNotNil(model.errorMessage)
    }

    func testSeparateBrowsersKeepSelectionIndependentAndSharePinnedFolders() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let first = root.appendingPathComponent("first")
        let second = root.appendingPathComponent("second")
        try FileManager.default.createDirectory(at: first, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: second, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let defaults = try XCTUnwrap(UserDefaults(suiteName: UUID().uuidString))
        let left = BrowserModel(defaults: defaults, restoreOnLaunch: false)
        let right = BrowserModel(defaults: defaults, restoreOnLaunch: false)
        left.onPinnedFoldersChanged = { right.syncPinnedFolders($0) }
        right.onPinnedFoldersChanged = { left.syncPinnedFolders($0) }

        left.pin(first)
        let firstNode = try XCTUnwrap(left.roots.first)
        XCTAssertEqual(right.roots.map(\.url), [first.standardizedFileURL])
        right.pin(second)
        XCTAssertTrue(left.roots.first === firstNode)
        XCTAssertEqual(left.roots.map(\.url), [first.standardizedFileURL, second.standardizedFileURL])

        left.selectFolder(first)
        right.selectFolder(second)
        await waitUntil { left.folder != nil && right.folder != nil }
        XCTAssertEqual(left.folder, first.standardizedFileURL)
        XCTAssertEqual(right.folder, second.standardizedFileURL)
        left.unpin(first)
        XCTAssertEqual(right.roots.map(\.url), [second.standardizedFileURL])
        XCTAssertEqual(right.folder, second.standardizedFileURL)
    }

    func testLatestFolderSelectionWins() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let first = root.appendingPathComponent("first")
        let second = root.appendingPathComponent("second")
        try FileManager.default.createDirectory(at: first, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: second, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let defaults = try XCTUnwrap(UserDefaults(suiteName: UUID().uuidString))
        let model = BrowserModel(defaults: defaults)
        model.selectFolder(first)
        model.selectFolder(second)
        await waitUntil { model.folder == second.standardizedFileURL }
        XCTAssertEqual(model.folder, second.standardizedFileURL)
    }

    func testSidebarLoadsChildFolders() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let child = root.appendingPathComponent("child")
        try FileManager.default.createDirectory(at: child, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let node = FolderNode(root)
        node.toggleExpansion()
        XCTAssertTrue(node.isExpanded)
        XCTAssertTrue(node.isLoadingChildren)
        node.toggleExpansion()
        XCTAssertFalse(node.isExpanded)
        await waitUntil { node.children.count == 1 }
        XCTAssertEqual(node.children.map(\.name), ["child"])
        XCTAssertTrue(node.hasLoadedChildren)
        XCTAssertFalse(node.isLoadingChildren)
        XCTAssertFalse(node.isExpanded)

        node.toggleExpansion()
        XCTAssertTrue(node.isExpanded)
        XCTAssertFalse(node.isLoadingChildren)
    }

    func testSelectingFolderWithoutPhotosExpandsItsSubfolders() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root.appendingPathComponent("Child"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let model = BrowserModel(defaults: try XCTUnwrap(UserDefaults(suiteName: UUID().uuidString)), restoreOnLaunch: false)
        model.pin(root)
        let node = try XCTUnwrap(model.roots.first)
        model.selectFolder(root)
        await waitUntil { node.isExpanded && node.hasLoadedChildren }
        XCTAssertEqual(model.folder, root.standardizedFileURL)
        XCTAssertTrue(model.photos.isEmpty)
        XCTAssertTrue(node.isExpanded)
        XCTAssertEqual(node.children.map(\.name), ["Child"])

        // A later refresh must respect a user's explicit collapse.
        node.toggleExpansion()
        model.refresh()
        await waitUntil { !model.isLoading }
        XCTAssertFalse(node.isExpanded)
    }

    func testSelectingTheOpenFolderKeepsItsPhotos() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try Data().write(to: root.appendingPathComponent("a.jpg"))
        try Data().write(to: root.appendingPathComponent("b.jpg"))
        defer { try? FileManager.default.removeItem(at: root) }
        let model = BrowserModel(defaults: try XCTUnwrap(UserDefaults(suiteName: UUID().uuidString)), restoreOnLaunch: false)
        model.selectFolder(root)
        await waitUntil { model.folder == root.standardizedFileURL && !model.isLoading }
        XCTAssertEqual(model.photos.count, 2)
        let second = model.photos[1].url
        model.selectPhoto(second)

        // Reopening would clear the selection and select the first photo again.
        model.selectFolder(root)
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(model.selectedURL, second)
        XCTAssertEqual(model.photos.count, 2)
    }

    func testSelectingTheOpenFolderAgainRetriesAFailedScan() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try Data().write(to: root.appendingPathComponent("a.jpg"))
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: root.path)
            try? FileManager.default.removeItem(at: root)
        }
        let model = BrowserModel(defaults: try XCTUnwrap(UserDefaults(suiteName: UUID().uuidString)), restoreOnLaunch: false)
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: root.path)
        model.selectFolder(root)
        await waitUntil { model.errorMessage != nil }
        XCTAssertTrue(model.photos.isEmpty)

        model.errorMessage = nil
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: root.path)
        model.selectFolder(root)
        await waitUntil { model.photos.count == 1 }
        XCTAssertEqual(model.photos.count, 1)
        XCTAssertNil(model.errorMessage)
    }

    func testSelectingTheOpenFolderAgainSaysWhenItHasGone() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let model = BrowserModel(defaults: try XCTUnwrap(UserDefaults(suiteName: UUID().uuidString)), restoreOnLaunch: false)
        model.selectFolder(root)
        await waitUntil { model.folder == root.standardizedFileURL && !model.isLoading }

        try FileManager.default.removeItem(at: root)
        model.selectFolder(root)
        await waitUntil { model.errorMessage != nil }
        XCTAssertEqual(model.errorMessage, "This folder is not available.")
    }

    func testCollapsingAFolderWhileItOpensKeepsItCollapsed() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root.appendingPathComponent("Child"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let model = BrowserModel(defaults: try XCTUnwrap(UserDefaults(suiteName: UUID().uuidString)), restoreOnLaunch: false)
        model.pin(root)
        let node = try XCTUnwrap(model.roots.first)
        model.toggleExpansion(of: node)
        // The first click of a double-click opens the folder; the second collapses it.
        model.selectFolder(root)
        model.toggleExpansion(of: node)
        await waitUntil { model.folder == root.standardizedFileURL && !model.isLoading }
        XCTAssertTrue(model.photos.isEmpty)
        XCTAssertFalse(node.isExpanded)
    }

    func testFolderThatIsGoneGoesBackToTheOneShownBefore() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let missing = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try Data().write(to: root.appendingPathComponent("a.jpg"))
        try Data().write(to: root.appendingPathComponent("b.jpg"))
        defer { try? FileManager.default.removeItem(at: root) }
        let model = BrowserModel(defaults: try XCTUnwrap(UserDefaults(suiteName: UUID().uuidString)), restoreOnLaunch: false)
        model.selectFolder(root)
        await waitUntil { model.photos.count == 2 }
        let second = model.photos[1].url
        model.selectPhoto(second)

        model.selectFolder(missing)
        XCTAssertEqual(model.folder?.path, missing.path, "The folder clicked shows at once")
        await waitUntil { model.errorMessage != nil }
        XCTAssertEqual(model.errorMessage, "This folder is not available.")
        XCTAssertEqual(model.folder, root.standardizedFileURL)
        await waitUntil { !model.isLoading }
        XCTAssertEqual(model.photos.count, 2)
        XCTAssertEqual(model.selectedURL, second)
    }

    // MARK: Folders on slow drives

    func testSlowFolderShowsAtOnceThenSaysItIsNotRespondingAndAcceptsALateAnswer() async throws {
        let drive = SlowDrive()
        defer { drive.answer() }
        let model = try slowModel(drive)
        let folder = URL(fileURLWithPath: "/slow/holiday", isDirectory: true)
        model.selectFolder(folder)
        XCTAssertEqual(model.folder, folder)
        XCTAssertTrue(model.isLoading)
        XCTAssertFalse(model.isNotResponding)

        await waitUntil { model.isNotResponding }
        XCTAssertTrue(model.isNotResponding)

        drive.answer()
        await waitUntil { !model.photos.isEmpty }
        XCTAssertEqual(model.photos.map(\.name), ["slow.jpg"])
        XCTAssertFalse(model.isNotResponding)
        XCTAssertFalse(model.isLoading)
    }

    func testRetryReadsAFolderThatIsNotRespondingAgain() async throws {
        let drive = SlowDrive()
        defer { drive.answer() }
        let model = try slowModel(drive)
        model.selectFolder(URL(fileURLWithPath: "/slow/holiday", isDirectory: true))
        await waitUntil { model.isNotResponding }

        drive.answersNewReads = true
        model.retry()
        XCTAssertFalse(model.isNotResponding)
        await waitUntil { !model.photos.isEmpty }
        XCTAssertEqual(model.photos.count, 1, "The first read is still stuck")
    }

    func testSlowFolderDoesNotKeepAnotherFromOpening() async throws {
        let drive = SlowDrive()
        defer { drive.answer() }
        let model = try slowModel(drive)
        model.selectFolder(URL(fileURLWithPath: "/slow/holiday", isDirectory: true))
        let local = URL(fileURLWithPath: "/fast/pictures", isDirectory: true)
        model.selectFolder(local)
        await waitUntil { !model.photos.isEmpty }
        XCTAssertEqual(model.photos.map(\.name), ["fast.jpg"])

        // The late answer of the folder left behind changes nothing.
        drive.answer()
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(model.folder, local)
        XCTAssertEqual(model.photos.map(\.name), ["fast.jpg"])
        XCTAssertFalse(model.isNotResponding)
    }

    private func slowModel(_ drive: SlowDrive) throws -> BrowserModel {
        BrowserModel(defaults: try XCTUnwrap(UserDefaults(suiteName: UUID().uuidString)), restoreOnLaunch: false,
                     timeout: .milliseconds(100), scan: { folder, _, _ in drive.scan(folder) })
    }

    func testOpenFoldersSupersedesARequestedFolder() async throws {
        let first = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let second = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: first, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: second, withIntermediateDirectories: true)
        defer {
            try? FileManager.default.removeItem(at: first)
            try? FileManager.default.removeItem(at: second)
        }
        let model = BrowserModel(defaults: try XCTUnwrap(UserDefaults(suiteName: UUID().uuidString)), restoreOnLaunch: false)
        model.selectFolder(first)
        model.openFolders([second])
        await waitUntil { model.folder == second.standardizedFileURL }
        XCTAssertEqual(model.folder, second.standardizedFileURL)
    }

    func testSelectingFolderWithPhotosDoesNotExpandIt() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root.appendingPathComponent("Child"), withIntermediateDirectories: true)
        try Data().write(to: root.appendingPathComponent("photo.jpg"))
        defer { try? FileManager.default.removeItem(at: root) }
        let model = BrowserModel(defaults: try XCTUnwrap(UserDefaults(suiteName: UUID().uuidString)), restoreOnLaunch: false)
        model.pin(root)
        let node = try XCTUnwrap(model.roots.first)
        model.selectFolder(root)
        await waitUntil { model.folder == root.standardizedFileURL && !model.isLoading }
        XCTAssertEqual(model.photos.count, 1)
        XCTAssertFalse(node.isExpanded)
        XCTAssertFalse(node.hasLoadedChildren)
    }

    private func waitUntil(_ condition: () -> Bool) async {
        for _ in 0..<100 {
            if condition() { return }
            try? await Task.sleep(for: .milliseconds(20))
        }
    }
}

/// Folders under /slow answer only once `answer()` is called; others answer at once.
private final class SlowDrive: @unchecked Sendable {
    private let condition = NSCondition()
    private var isAnswering = false
    private var newReadsAnswer = false

    var answersNewReads: Bool {
        get { condition.withLock { newReadsAnswer } }
        set { condition.withLock { newReadsAnswer = newValue } }
    }

    func answer() {
        condition.withLock {
            isAnswering = true
            condition.broadcast()
        }
    }

    func scan(_ folder: URL) -> [Photo] {
        let isSlow = folder.path.hasPrefix("/slow")
        condition.withLock {
            guard isSlow, !newReadsAnswer else { return }
            while !isAnswering { condition.wait() }
        }
        let name = isSlow ? "slow.jpg" : "fast.jpg"
        return [Photo(url: folder.appendingPathComponent(name), modifiedAt: nil, capturedAt: nil)]
    }
}

private final class DecodedSizes: @unchecked Sendable {
    private let lock = NSLock()
    private var decoded: [(url: URL, size: DecodeSize)] = []
    var all: [(url: URL, size: DecodeSize)] { lock.withLock { decoded } }

    func record(_ url: URL, _ size: DecodeSize) -> CGImage? {
        lock.withLock { decoded.append((url, size)) }
        let context = CGContext(data: nil, width: 2, height: 2, bitsPerComponent: 8, bytesPerRow: 0,
                                space: CGColorSpaceCreateDeviceRGB(),
                                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        return context?.makeImage()
    }
}
