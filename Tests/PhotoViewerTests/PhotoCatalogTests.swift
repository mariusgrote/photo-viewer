import Foundation
import XCTest
@testable import PhotoViewer

final class PhotoCatalogTests: XCTestCase {
    func testNavigationWrapsAtBothEnds() {
        XCTAssertEqual(PhotoCatalog.nextIndex(current: 2, count: 3, direction: 1)?.index, 0)
        XCTAssertEqual(PhotoCatalog.nextIndex(current: 2, count: 3, direction: 1)?.wrapped, true)
        XCTAssertEqual(PhotoCatalog.nextIndex(current: 0, count: 3, direction: -1)?.index, 2)
        XCTAssertEqual(PhotoCatalog.nextIndex(current: 0, count: 3, direction: -1)?.wrapped, true)
        XCTAssertNil(PhotoCatalog.nextIndex(current: 0, count: 0, direction: 1))
    }

    func testFilenameSortUsesNaturalNumbers() {
        let urls = ["photo10.jpg", "photo2.jpg", "photo1.jpg"].map {
            Photo(url: URL(fileURLWithPath: "/tmp/\($0)"), modifiedAt: nil, capturedAt: nil)
        }
        XCTAssertEqual(PhotoCatalog.sorted(urls, by: .filename).map(\.name),
                       ["photo1.jpg", "photo2.jpg", "photo10.jpg"])
    }

    func testCaptureSortFallsBackToModificationDate() {
        let earlier = Date(timeIntervalSince1970: 1)
        let later = Date(timeIntervalSince1970: 2)
        let a = Photo(url: URL(fileURLWithPath: "/tmp/a.jpg"), modifiedAt: later, capturedAt: nil)
        let b = Photo(url: URL(fileURLWithPath: "/tmp/b.jpg"), modifiedAt: later, capturedAt: earlier)
        XCTAssertEqual(PhotoCatalog.sorted([a, b], by: .captureDate).map(\.name), ["b.jpg", "a.jpg"])
    }

    func testScanDoesNotIncludeSubfolders() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let child = root.appendingPathComponent("child")
        try FileManager.default.createDirectory(at: child, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try Data().write(to: root.appendingPathComponent("top.jpg"))
        try Data().write(to: child.appendingPathComponent("nested.jpg"))
        XCTAssertEqual(try PhotoCatalog.scan(root, sort: .filename).map(\.name), ["top.jpg"])
    }
}
