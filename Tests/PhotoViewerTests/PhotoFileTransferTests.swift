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

    func testModifierKeysFollowFinder() {
        XCTAssertEqual(TransferMode.forModifiers([]), .automatic)
        XCTAssertEqual(TransferMode.forModifiers([.option]), .copy)
        XCTAssertEqual(TransferMode.forModifiers([.command]), .move)
        let photo = URL(fileURLWithPath: "/a/b.jpg")
        XCTAssertFalse(TransferMode.copy.moves(photo, into: root))
        XCTAssertTrue(TransferMode.move.moves(photo, into: root))
    }

    func testDropWithinAVolumeMovesAndKeepsBoth() throws {
        let source = try makeFolder("source")
        let target = try makeFolder("target")
        let photo = try makeFile("beach.JPG", in: source, contents: "new")
        let text = try makeFile("notes.txt", in: source)
        let existing = try makeFile("beach.JPG", in: target, contents: "old")

        let outcome = PhotoFileTransfer.transfer([photo, text, existing], into: target, mode: .automatic)

        let moved = target.appendingPathComponent("beach 2.JPG")
        XCTAssertEqual(outcome.done, [.move(from: photo, to: moved)])
        XCTAssertTrue(outcome.failures.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: photo.path), "Within a volume a drop moves")
        XCTAssertTrue(FileManager.default.fileExists(atPath: text.path), "Files that are not photos stay")
        XCTAssertEqual(try String(contentsOf: existing, encoding: .utf8), "old", "Nothing is replaced")
        XCTAssertEqual(try String(contentsOf: moved, encoding: .utf8), "new")
    }

    func testUndoingAMovePutsThePhotoBackAndRedoMovesItAgain() throws {
        let source = try makeFolder("source")
        let target = try makeFolder("target")
        let photo = try makeFile("a.jpg", in: source)
        let moved = target.appendingPathComponent("a.jpg")

        let outcome = PhotoFileTransfer.transfer([photo], into: target, mode: .move)
        XCTAssertEqual(outcome.undo, [.move(from: moved, to: photo)])

        let undone = PhotoFileTransfer.perform(outcome.undo)
        XCTAssertTrue(FileManager.default.fileExists(atPath: photo.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: moved.path))

        _ = PhotoFileTransfer.perform(undone.undo)
        XCTAssertTrue(FileManager.default.fileExists(atPath: moved.path))
    }

    func testUndoingACopyTrashesTheCopyAndRedoRestoresIt() throws {
        let source = try makeFolder("source")
        let target = try makeFolder("target")
        let photo = try makeFile("a.jpg", in: source)
        let copy = target.appendingPathComponent("a.jpg")

        let outcome = PhotoFileTransfer.transfer([photo], into: target, mode: .copy)
        XCTAssertEqual(outcome.done, [.copy(from: photo, to: copy)])
        XCTAssertEqual(outcome.undo, [.trash(copy)])
        XCTAssertTrue(FileManager.default.fileExists(atPath: photo.path), "A copy leaves the original")

        let undone = PhotoFileTransfer.perform(outcome.undo)
        XCTAssertFalse(FileManager.default.fileExists(atPath: copy.path))
        guard case .move(let trashed, let back)? = undone.undo.first else { return XCTFail("Expected a move back") }
        XCTAssertEqual(back, copy)

        _ = PhotoFileTransfer.perform(undone.undo)
        XCTAssertTrue(FileManager.default.fileExists(atPath: copy.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: trashed.path))
    }

    func testMessageExplainsWhenNothingWasMovedOrCopied() {
        let text = URL(fileURLWithPath: "/a/notes.txt")
        let photo = URL(fileURLWithPath: "/a/beach.jpg")
        let copy = FileStep.copy(from: photo, to: URL(fileURLWithPath: "/b/beach.jpg"))
        XCTAssertNotNil(BrowserModel.message(for: .init(), sources: [text]))
        XCTAssertNil(BrowserModel.message(for: .init(), sources: [photo]),
                     "Dropping photos on their own folder does nothing, quietly")
        XCTAssertNil(BrowserModel.message(for: .init(done: [copy]), sources: [photo, text]))
        XCTAssertNotNil(BrowserModel.message(for: .init(failures: ["“x.jpg”: denied"]), sources: [photo]))
    }

    func testAddingPhotosToTheOpenFolderSelectsTheFirstAndCanBeUndone() async throws {
        let source = try makeFolder("source")
        let target = try makeFolder("target")
        _ = try makeFile("a.jpg", in: target)
        let dropped = try makeFile("b.jpg", in: source)

        let model = BrowserModel(defaults: try XCTUnwrap(UserDefaults(suiteName: UUID().uuidString)))
        let undoManager = UndoManager()
        undoManager.groupsByEvent = false
        model.undoManager = undoManager
        model.selectFolder(target)
        await waitUntil { model.photos.count == 1 }
        XCTAssertEqual(model.selectedPhoto?.name, "a.jpg")

        undoManager.beginUndoGrouping()
        model.transferPhotos([dropped], to: target, mode: .automatic)
        await waitUntil { model.photos.count == 2 && model.selectedPhoto?.name == "b.jpg" }
        undoManager.endUndoGrouping()

        XCTAssertEqual(model.selectedPhoto?.name, "b.jpg")
        XCTAssertNil(model.errorMessage)
        XCTAssertEqual(undoManager.undoActionName, "Move")

        undoManager.undo()
        XCTAssertTrue(FileManager.default.fileExists(atPath: dropped.path))
        XCTAssertTrue(undoManager.canRedo)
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
