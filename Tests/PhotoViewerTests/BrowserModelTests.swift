import Foundation
import XCTest
@testable import PhotoViewer

@MainActor
final class BrowserModelTests: XCTestCase {
    func testOpeningFoldersPinsAllAndSelectsFirst() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let first = root.appendingPathComponent("first")
        let second = root.appendingPathComponent("second")
        try FileManager.default.createDirectory(at: first, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: second, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let defaults = try XCTUnwrap(UserDefaults(suiteName: UUID().uuidString))
        let model = BrowserModel(defaults: defaults)
        model.openFolders([first, second])

        XCTAssertEqual(model.folder, first.standardizedFileURL)
        XCTAssertEqual(model.roots.map(\.url), [first.standardizedFileURL, second.standardizedFileURL])
        XCTAssertNil(model.errorMessage)
    }

    func testOpeningAFileDoesNotPinIt() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try Data().write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }

        let defaults = try XCTUnwrap(UserDefaults(suiteName: UUID().uuidString))
        let model = BrowserModel(defaults: defaults)
        model.openFolders([file])

        XCTAssertNil(model.folder)
        XCTAssertTrue(model.roots.isEmpty)
        XCTAssertNotNil(model.errorMessage)
    }
}
