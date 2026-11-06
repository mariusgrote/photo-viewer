import Foundation
import XCTest
@testable import PhotoViewer

@MainActor
final class PhotoFileTransferTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    func testDestinationNumbersATakenNameAsFinderKeepBothDoes() {
        let folder = URL(fileURLWithPath: "/photos")
        let taken: Set<String> = ["/photos/IMG.jpg", "/photos/IMG 2.jpg", "/photos/notes"]
        let exists: (URL) -> Bool = { taken.contains($0.path) }

        XCTAssertEqual(PhotoFileTransfer.destination(for: "new.jpg", in: folder, exists: exists).path, "/photos/new.jpg")
        XCTAssertEqual(PhotoFileTransfer.destination(for: "IMG.jpg", in: folder, exists: exists).path, "/photos/IMG 3.jpg")
        XCTAssertEqual(PhotoFileTransfer.destination(for: "notes", in: folder, exists: exists).path, "/photos/notes 2")
    }

    func testCopyKeepsBothAndLeavesOutNonPhotosAndFilesAlreadyInTheFolder() throws {
        let source = try makeFolder("source")
        let target = try makeFolder("target")
        let photo = try makeFile("beach.JPG", in: source, contents: "new")
        let text = try makeFile("notes.txt", in: source)
        let existing = try makeFile("beach.JPG", in: target, contents: "old")

        let result = PhotoFileTransfer.copy([photo, text, existing], into: target)

        XCTAssertEqual(result.copied.map(\.lastPathComponent), ["beach 2.JPG"])
        XCTAssertEqual(result.skipped, [text, existing])
        XCTAssertTrue(result.failures.isEmpty)
        XCTAssertEqual(try String(contentsOf: existing, encoding: .utf8), "old")
        XCTAssertEqual(try String(contentsOf: target.appendingPathComponent("beach 2.JPG"), encoding: .utf8), "new")
        XCTAssertTrue(FileManager.default.fileExists(atPath: photo.path), "A drop copies; the original stays")
    }

    func testMessageExplainsWhenNothingWasCopied() {
        let text = URL(fileURLWithPath: "/a/notes.txt")
        let photo = URL(fileURLWithPath: "/a/beach.jpg")
        XCTAssertNotNil(BrowserModel.message(for: .init(skipped: [text]), sourceCount: 1))
        XCTAssertNil(BrowserModel.message(for: .init(skipped: [photo]), sourceCount: 1),
                     "Dropping photos on their own folder does nothing, quietly")
        XCTAssertNil(BrowserModel.message(for: .init(copied: [photo], skipped: [text]), sourceCount: 2))
        XCTAssertNotNil(BrowserModel.message(for: .init(failures: ["“x.jpg”: denied"]), sourceCount: 1))
    }

    func testAddingPhotosToTheOpenFolderSelectsTheFirstCopy() async throws {
        let source = try makeFolder("source")
        let target = try makeFolder("target")
        _ = try makeFile("a.jpg", in: target)
        let dropped = try makeFile("b.jpg", in: source)

        let model = BrowserModel(defaults: try XCTUnwrap(UserDefaults(suiteName: UUID().uuidString)))
        model.selectFolder(target)
        await waitUntil { model.photos.count == 1 }
        XCTAssertEqual(model.selectedPhoto?.name, "a.jpg")

        model.addPhotos([dropped], to: target)
        await waitUntil { model.photos.count == 2 && model.selectedPhoto?.name == "b.jpg" }

        XCTAssertEqual(model.selectedPhoto?.name, "b.jpg")
        XCTAssertNil(model.errorMessage)
    }

    func testPinningDroppedFoldersIgnoresFiles() async throws {
        let folder = try makeFolder("trip")
        let file = try makeFile("a.jpg", in: root)

        let model = BrowserModel(defaults: try XCTUnwrap(UserDefaults(suiteName: UUID().uuidString)))
        model.pinFolders([folder, file])
        await waitUntil { !model.roots.isEmpty }

        XCTAssertEqual(model.roots.map(\.url), [folder.standardizedFileURL])
    }

    private func makeFolder(_ name: String) throws -> URL {
        let url = root.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func makeFile(_ name: String, in folder: URL, contents: String = "") throws -> URL {
        let url = folder.appendingPathComponent(name)
        try Data(contents.utf8).write(to: url)
        return url
    }

    private func waitUntil(_ condition: () -> Bool) async {
        for _ in 0..<100 {
            if condition() { return }
            try? await Task.sleep(for: .milliseconds(20))
        }
    }
}
