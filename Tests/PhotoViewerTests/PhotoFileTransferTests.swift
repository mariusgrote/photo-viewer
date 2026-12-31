import Foundation
import SwiftUI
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

    func testDuplicateDestinationIsNamedAsFinderDuplicates() {
        let folder = URL(fileURLWithPath: "/photos")
        let taken: Set<String> = ["/photos/IMG.jpg", "/photos/IMG copy.jpg"]
        let exists: (URL) -> Bool = { taken.contains($0.path) }
        XCTAssertEqual(PhotoFileTransfer.duplicateDestination(for: "IMG.jpg", in: folder, exists: exists).path,
                       "/photos/IMG copy 2.jpg")
        XCTAssertEqual(PhotoFileTransfer.duplicateDestination(for: "notes", in: folder, exists: exists).path,
                       "/photos/notes copy")
    }

    func testPastingAPhotoIntoItsOwnFolderDuplicatesItAndMovingDoesNothing() throws {
        let folder = try makeFolder("folder")
        let photo = try makeFile("a.jpg", in: folder, contents: "a")

        XCTAssertEqual(PhotoFileTransfer.transfer([photo], into: folder, mode: .move), .init())
        let outcome = PhotoFileTransfer.transfer([photo], into: folder, mode: .copy)

        let duplicate = folder.appendingPathComponent("a copy.jpg")
        XCTAssertEqual(outcome.done, [.copy(from: photo, to: duplicate)])
        XCTAssertEqual(outcome.undo, [.trash(duplicate)])
        XCTAssertEqual(try String(contentsOf: duplicate, encoding: .utf8), "a")
    }

    func testAFileThatCannotBeTakenFromItsFolderIsCopied() throws {
        let source = try makeFolder("locked")
        let target = try makeFolder("target")
        let photo = try makeFile("a.jpg", in: source)
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: source.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: source.path) }

        XCTAssertFalse(TransferMode.automatic.moves(photo, into: target))
        XCTAssertTrue(TransferMode.automatic.moves(try makeFile("b.jpg", in: target), into: root))
        let outcome = PhotoFileTransfer.transfer([photo], into: target, mode: .automatic)
        XCTAssertEqual(outcome.done, [.copy(from: photo, to: target.appendingPathComponent("a.jpg"))])
        XCTAssertTrue(FileManager.default.fileExists(atPath: photo.path))
    }

    func testDropTargetsRefuseWhatTheyCannotTake() throws {
        let folder = try makeFolder("folder")
        let other = try makeFolder("other")
        let inside = try makeFile("in.jpg", in: folder)
        let outside = try makeFile("out.jpg", in: other)
        let text = try makeFile("notes.txt", in: other)

        let into = FileDropDestination.folder(folder)
        XCTAssertEqual(into.operation(for: [outside], mode: .automatic), .move)
        XCTAssertEqual(into.operation(for: [outside], mode: .copy), .copy)
        XCTAssertEqual(into.operation(for: [inside], mode: .automatic), .forbidden, "Already in the folder")
        XCTAssertEqual(into.operation(for: [inside], mode: .move), .forbidden, "Already in the folder")
        XCTAssertEqual(into.operation(for: [inside], mode: .copy), .copy, "Option duplicates, as in Finder")
        XCTAssertEqual(into.operation(for: [inside, outside], mode: .automatic), .move,
                       "Photos already in the folder stay where they are")
        XCTAssertEqual(into.operation(for: [other], mode: .copy), .forbidden, "A folder takes only photos")
        XCTAssertEqual(into.operation(for: [other], mode: .automatic), .forbidden, "A folder takes only photos")
        XCTAssertEqual(into.operation(for: [text], mode: .automatic), .forbidden)

        XCTAssertEqual(FileDropDestination.pinning.operation(for: [other, outside], mode: .automatic), .copy)
        XCTAssertEqual(FileDropDestination.pinning.operation(for: [outside], mode: .automatic), .forbidden)
        XCTAssertEqual(FileDropDestination.pinning.operation(for: [other], mode: .automatic, fromSidebar: true),
                       .forbidden, "A sidebar row dragged by accident is not pinned")
        XCTAssertEqual(FileDropDestination.nothing.operation(for: [outside], mode: .automatic), .forbidden)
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

    /// The folder watcher sees a photo moved in and rescans, which can supersede the rescan that
    /// selects that photo. The new photo is still selected.
    func testASupersedingRescanStillSelectsTheAddedPhoto() async throws {
        let folder = try makeFolder("folder")
        _ = try makeFile("a.jpg", in: folder)
        _ = try makeFile("b.jpg", in: folder)

        let model = BrowserModel(defaults: try XCTUnwrap(UserDefaults(suiteName: UUID().uuidString)))
        model.selectFolder(folder)
        await waitUntil { model.photos.count == 2 && !model.isLoading }
        XCTAssertEqual(model.selectedPhoto?.name, "a.jpg")

        model.refresh(selecting: "b.jpg")
        model.refresh()
        await waitUntil { !model.isLoading }

        XCTAssertEqual(model.selectedPhoto?.name, "b.jpg")
    }

    func testTrashingSkipsPhotosAlreadyGoneAndCanBeUndone() throws {
        let folder = try makeFolder("folder")
        let photo = try makeFile("a.jpg", in: folder)
        let gone = folder.appendingPathComponent("gone.jpg")

        let outcome = PhotoFileTransfer.trash([photo, gone])

        XCTAssertEqual(outcome.done, [.trash(photo)], "A photo the Dock has trashed already is skipped")
        XCTAssertTrue(outcome.failures.isEmpty)
        XCTAssertTrue(outcome.untrashable.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: photo.path))
        guard case .move(_, let back)? = outcome.undo.first else { return XCTFail("Expected a move back") }
        XCTAssertEqual(back, photo)

        _ = PhotoFileTransfer.perform(outcome.undo)
        XCTAssertTrue(FileManager.default.fileExists(atPath: photo.path))
    }

    func testOnlyAVolumeWithoutATrashAsksToDeleteImmediately() {
        XCTAssertTrue(PhotoFileTransfer.isMissingTrash(CocoaError(.featureUnsupported)))
        XCTAssertFalse(PhotoFileTransfer.isMissingTrash(CocoaError(.fileWriteNoPermission)))
        XCTAssertFalse(PhotoFileTransfer.isMissingTrash(URLError(.cancelled)))

        let one = PendingDeletion(urls: [URL(fileURLWithPath: "/share/IMG.jpg")])
        XCTAssertEqual(one.title, "Are you sure you want to delete “IMG.jpg”?")
        XCTAssertEqual(one.message, "This item will be deleted immediately. You can’t undo this action.")
        let two = PendingDeletion(urls: [URL(fileURLWithPath: "/share/a.jpg"), URL(fileURLWithPath: "/share/b.jpg")])
        XCTAssertEqual(two.title, "Are you sure you want to delete these 2 items?")
        XCTAssertEqual(two.message, "These items will be deleted immediately. You can’t undo this action.")
    }

    func testDeletingImmediatelyRemovesThePhotoAndReportsWhatFailed() throws {
        let folder = try makeFolder("folder")
        let photo = try makeFile("a.jpg", in: folder)
        let gone = folder.appendingPathComponent("gone.jpg")

        let failures = PhotoFileTransfer.delete([photo, gone])

        XCTAssertFalse(FileManager.default.fileExists(atPath: photo.path))
        XCTAssertEqual(failures.count, 1)
        XCTAssertTrue(failures[0].hasPrefix("“gone.jpg”"))
    }

    func testDraggingAPhotoToTheTrashCanBeUndoneAsMoveToTrash() async throws {
        let folder = try makeFolder("folder")
        let photo = try makeFile("a.jpg", in: folder)
        let model = BrowserModel(defaults: try XCTUnwrap(UserDefaults(suiteName: UUID().uuidString)))
        let undoManager = UndoManager()
        undoManager.groupsByEvent = false
        model.undoManager = undoManager

        undoManager.beginUndoGrouping()
        model.trashPhotos([photo])
        await waitUntil { !FileManager.default.fileExists(atPath: photo.path) }
        // The undo registers on the main actor right after the photo is trashed.
        try await Task.sleep(for: .milliseconds(100))
        undoManager.endUndoGrouping()

        XCTAssertNil(model.errorMessage)
        XCTAssertNil(model.pendingDeletion)
        XCTAssertEqual(undoManager.undoActionName, "Move to Trash")
        undoManager.undo()
        XCTAssertTrue(FileManager.default.fileExists(atPath: photo.path))
        XCTAssertTrue(undoManager.canRedo)
    }

    func testCancellingTheDeletionKeepsThePhotoAndDeleteRemovesIt() async throws {
        let folder = try makeFolder("folder")
        let photo = try makeFile("a.jpg", in: folder)
        let model = BrowserModel(defaults: try XCTUnwrap(UserDefaults(suiteName: UUID().uuidString)))

        model.pendingDeletion = PendingDeletion(urls: [photo], failureMessage: "Some photos were not moved to the Trash.")
        model.resolvePendingDeletion(delete: false)
        XCTAssertNil(model.pendingDeletion)
        XCTAssertTrue(FileManager.default.fileExists(atPath: photo.path), "Cancel keeps the photo")
        XCTAssertEqual(model.errorMessage, "Some photos were not moved to the Trash.",
                       "Other failures are shown once the user has answered")

        model.errorMessage = nil
        model.pendingDeletion = PendingDeletion(urls: [photo])
        model.resolvePendingDeletion(delete: true)
        XCTAssertNil(model.pendingDeletion)
        await waitUntil { !FileManager.default.fileExists(atPath: photo.path) }
        XCTAssertFalse(FileManager.default.fileExists(atPath: photo.path), "Delete removes the photo")
        XCTAssertNil(model.errorMessage)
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
