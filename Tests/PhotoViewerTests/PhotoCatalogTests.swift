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

    func testCaptureDateScanReadsEveryFileAndSortsByDate() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let count = 64
        for index in 0..<count {
            try Data().write(to: root.appendingPathComponent(String(format: "photo%02d.jpg", index)))
        }
        // Capture dates run against filename order; every fifth photo has none.
        let cache = CaptureDateCache { url in
            let index = Int(url.deletingPathExtension().lastPathComponent.dropFirst(5))!
            return index % 5 == 0 ? nil : Date(timeIntervalSince1970: Double(1_000 - index))
        }

        let photos = try PhotoCatalog.scan(root, sort: .captureDate, captureDates: cache)

        XCTAssertEqual(photos.count, count)
        XCTAssertEqual(cache.count, count)
        for photo in photos {
            let index = Int(photo.url.deletingPathExtension().lastPathComponent.dropFirst(5))!
            XCTAssertEqual(photo.capturedAt, index % 5 == 0 ? nil : Date(timeIntervalSince1970: Double(1_000 - index)))
        }
        let dates = photos.compactMap(\.displayDate)
        XCTAssertEqual(dates, dates.sorted())
    }
}
