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

    func testFolderSearchFindsNestedFoldersWithoutLoadingSidebarRows() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let nested = root.appendingPathComponent("Trips/Alpine Lake")
        let hidden = root.appendingPathComponent(".hidden/Alpine Secret")
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: hidden, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let results = FolderSearch.find("alpine", under: [root, root.appendingPathComponent("Trips")])

        XCTAssertEqual(results.map { $0.url.resolvingSymlinksInPath().standardizedFileURL },
                       [nested.resolvingSymlinksInPath().standardizedFileURL])
        XCTAssertEqual(FolderSearch.find("  ", under: [root]).count, 0)
    }

    private func waitUntil(_ condition: () -> Bool) async {
        for _ in 0..<100 {
            if condition() { return }
            try? await Task.sleep(for: .milliseconds(20))
        }
    }
}
