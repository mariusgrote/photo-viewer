import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// Whether files dropped or pasted into a folder are moved or copied. Finder's rules: within a
/// volume a drop moves and across volumes it copies; Option copies and Command moves. A file whose
/// folder can't be written to, such as on a read-only share, is copied, as Finder does.
enum TransferMode: Equatable, Sendable {
    case automatic, copy, move

    static func forModifiers(_ flags: NSEvent.ModifierFlags) -> TransferMode {
        if flags.contains(.option) { return .copy }
        if flags.contains(.command) { return .move }
        return .automatic
    }

    static var forCurrentModifiers: TransferMode { forModifiers(NSEvent.modifierFlags) }

    nonisolated func moves(_ source: URL, into folder: URL) -> Bool {
        switch self {
        case .copy: false
        case .move: true
        case .automatic:
            PhotoFileTransfer.isOnSameVolume(source, folder)
                && FileManager.default.isWritableFile(atPath: source.deletingLastPathComponent().path)
        }
    }
}

/// One file change the app makes, which can be undone by the change it returns.
enum FileStep: Equatable, Sendable {
    case move(from: URL, to: URL)
    case copy(from: URL, to: URL)
    /// Moves a file to the Trash, which is how a copy is undone, as in Finder.
    case trash(URL)

    /// The file the step creates or moves, if any.
    var result: URL? {
        switch self {
        case .move(_, let to), .copy(_, let to): to
        case .trash: nil
        }
    }

    /// Makes the change and returns the step that undoes it. Reads and writes the disk.
    nonisolated func perform() throws -> FileStep {
        let files = FileManager.default
        switch self {
        case .move(let from, let to):
            try files.moveItem(at: from, to: to)
            return .move(from: to, to: from)
        case .copy(let from, let to):
            try files.copyItem(at: from, to: to)
            return .trash(to)
        case .trash(let url):
            var trashed: NSURL?
            try files.trashItem(at: url, resultingItemURL: &trashed)
            guard let trashed = trashed as URL? else { throw CocoaError(.fileNoSuchFile) }
            return .move(from: trashed, to: url)
        }
    }

    nonisolated var fileName: String {
        switch self {
        case .move(let from, _), .copy(let from, _): from.lastPathComponent
        case .trash(let url): url.lastPathComponent
        }
    }
}

/// Moves and copies photos dropped or pasted into a folder, following Finder. A name already
/// taken gets a number, as Finder's Keep Both does, so nothing is ever replaced.
enum PhotoFileTransfer {
    struct Outcome: Equatable {
        /// The steps made, in order.
        var done: [FileStep] = []
        /// The steps that undo them, in the order to run them.
        var undo: [FileStep] = []
        var failures: [String] = []
        /// Files left in place because their volume has no Trash, such as a network share.
        var untrashable: [URL] = []
    }

    nonisolated static func isPhoto(_ url: URL) -> Bool {
        url.isFileURL && PhotoCatalog.extensions.contains(url.pathExtension.lowercased())
    }

    nonisolated static func isInFolder(_ url: URL, _ folder: URL) -> Bool {
        url.deletingLastPathComponent().standardizedFileURL.path == folder.standardizedFileURL.path
    }

    nonisolated static func isOnSameVolume(_ a: URL, _ b: URL) -> Bool {
        let key = URLResourceKey.volumeIdentifierKey
        guard let first = try? a.resourceValues(forKeys: [key]).volumeIdentifier,
              let second = try? b.resourceValues(forKeys: [key]).volumeIdentifier else { return false }
        return first.isEqual(second)
    }

    /// Where a file named `name` goes in `folder` without replacing anything:
    /// “name.jpg”, then “name 2.jpg”, “name 3.jpg”.
    nonisolated static func destination(for name: String, in folder: URL,
                                        exists: (URL) -> Bool = { FileManager.default.fileExists(atPath: $0.path) }) -> URL {
        let first = folder.appendingPathComponent(name)
        guard exists(first) else { return first }
        let ext = (name as NSString).pathExtension
        let base = (name as NSString).deletingPathExtension
        var number = 2
        while true {
            let candidate = folder.appendingPathComponent(ext.isEmpty ? "\(base) \(number)" : "\(base) \(number).\(ext)")
            if !exists(candidate) { return candidate }
            number += 1
        }
    }

    /// Where a duplicate of a file in `folder` goes, named as Finder's Duplicate and Paste do:
    /// “name copy.jpg”, then “name copy 2.jpg”.
    nonisolated static func duplicateDestination(for name: String, in folder: URL,
                                                 exists: (URL) -> Bool = { FileManager.default.fileExists(atPath: $0.path) }) -> URL {
        let ext = (name as NSString).pathExtension
        let base = (name as NSString).deletingPathExtension + " copy"
        return destination(for: ext.isEmpty ? base : "\(base).\(ext)", in: folder, exists: exists)
    }

    /// The photos among `sources` that a drop into `folder` moves or copies in: not other files,
    /// and not photos already in the folder, which only Option duplicates.
    nonisolated static func transferable(_ sources: [URL], into folder: URL) -> [URL] {
        sources.filter { isPhoto($0) && !isInFolder($0, folder) }
    }

    /// Moves or copies the photos among `sources` into `folder`. Copying a photo already in the
    /// folder, as pasting it back does, duplicates it; moving it there does nothing. Reads and
    /// writes the disk, so call it off the main thread.
    nonisolated static func transfer(_ sources: [URL], into folder: URL, mode: TransferMode) -> Outcome {
        var outcome = Outcome()
        for source in sources where isPhoto(source) {
            if isInFolder(source, folder) {
                guard mode == .copy else { continue }
                run(.copy(from: source, to: duplicateDestination(for: source.lastPathComponent, in: folder)),
                    into: &outcome)
                continue
            }
            let destination = destination(for: source.lastPathComponent, in: folder)
            let step: FileStep = mode.moves(source, into: folder)
                ? .move(from: source, to: destination) : .copy(from: source, to: destination)
            run(step, into: &outcome)
        }
        return outcome
    }

    /// Moves files to the Trash, as dragging photos to the Dock's Trash does. Files already gone,
    /// as when the Dock has trashed them itself, are skipped, and files on a volume without a
    /// Trash are left for the user to delete immediately, as Finder asks. Reads and writes the
    /// disk, so call it off the main thread.
    nonisolated static func trash(_ urls: [URL]) -> Outcome {
        var outcome = Outcome()
        for url in urls where FileManager.default.fileExists(atPath: url.path) {
            let step = FileStep.trash(url)
            do {
                let inverse = try step.perform()
                outcome.done.append(step)
                outcome.undo.insert(inverse, at: 0)
            } catch where isMissingTrash(error) {
                outcome.untrashable.append(url)
            } catch {
                outcome.failures.append("“\(step.fileName)”: \(error.localizedDescription)")
            }
        }
        return outcome
    }

    /// Whether moving a file to the Trash failed because its volume has no Trash.
    nonisolated static func isMissingTrash(_ error: Error) -> Bool {
        (error as? CocoaError)?.code == .featureUnsupported
    }

    /// Deletes files immediately, which can't be undone, as Finder does for files on a volume
    /// without a Trash once the user agrees. Returns what failed. Writes the disk, so call it off
    /// the main thread.
    nonisolated static func delete(_ urls: [URL]) -> [String] {
        urls.compactMap { url in
            do {
                try FileManager.default.removeItem(at: url)
                return nil
            } catch {
                return "“\(url.lastPathComponent)”: \(error.localizedDescription)"
            }
        }
    }

    /// Runs steps, such as undoing a transfer. Stops at nothing: each step that fails is reported.
    nonisolated static func perform(_ steps: [FileStep]) -> Outcome {
        var outcome = Outcome()
        for step in steps { run(step, into: &outcome) }
        return outcome
    }

    nonisolated private static func run(_ step: FileStep, into outcome: inout Outcome) {
        do {
            let inverse = try step.perform()
            outcome.done.append(step)
            outcome.undo.insert(inverse, at: 0)
        } catch {
            outcome.failures.append("“\(step.fileName)”: \(error.localizedDescription)")
        }
    }

    /// The file URLs on a pasteboard, such as files copied in Finder or being dragged.
    static func fileURLs(on pasteboard: NSPasteboard) -> [URL] {
        pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
    }

    static func hasFileURLs(on pasteboard: NSPasteboard) -> Bool {
        pasteboard.canReadObject(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true])
    }
}

/// Starts dragging files out of the app. Photos follow Finder: another folder on the same volume
/// moves them, another volume copies them, and the Trash takes them. Folders from the sidebar
/// only copy, because clicking through the tree drags a row by accident too easily to risk moving
/// or trashing a whole folder.
@MainActor
final class FileDragSource: NSObject, NSDraggingSource {
    static let shared = FileDragSource()

    private(set) var isDragging = false
    private var allowsMove = false
    private var onTrash: ((URL) -> Void)?
    /// Whether a folder row from the sidebar is being dragged, the one drag that only copies.
    var isDraggingFolderRow: Bool { isDragging && !allowsMove }
    private var url: URL?

    /// Starts a drag with the mouse event being handled. Call it from a drag gesture. `onTrash`
    /// moves the file to the Trash when it is dropped there.
    func begin(_ url: URL, image: NSImage?, allowsMove: Bool, onTrash: ((URL) -> Void)? = nil) {
        guard !isDragging, let event = NSApp.currentEvent, event.type == .leftMouseDragged,
              let view = event.window?.contentView else { return }
        let icon = image ?? NSWorkspace.shared.icon(
            // By type: reading the file's own icon would wait for its drive.
            for: url.hasDirectoryPath ? .folder : UTType(filenameExtension: url.pathExtension) ?? .data)
        let scale = min(1, 96 / max(icon.size.width, icon.size.height, 1))
        let size = CGSize(width: icon.size.width * scale, height: icon.size.height * scale)
        let point = view.convert(event.locationInWindow, from: nil)
        let item = NSDraggingItem(pasteboardWriter: url as NSURL)
        item.setDraggingFrame(CGRect(x: point.x - size.width / 2, y: point.y - size.height / 2,
                                     width: size.width, height: size.height), contents: icon)
        isDragging = true
        self.allowsMove = allowsMove
        self.url = url
        self.onTrash = onTrash
        view.beginDraggingSession(with: [item], event: event, source: self)
    }

    nonisolated func draggingSession(_ session: NSDraggingSession,
                                     sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        let allowsMove = MainActor.assumeIsolated { self.allowsMove }
        guard allowsMove else { return .copy }
        // Finder picks move or copy from the volumes and the modifier keys; the app's own folders
        // do the same in `FileDropDelegate`.
        return context == .outsideApplication ? [.copy, .move, .generic, .delete] : [.copy, .move]
    }

    nonisolated func draggingSession(_ session: NSDraggingSession, endedAt screenPoint: NSPoint,
                                     operation: NSDragOperation) {
        MainActor.assumeIsolated {
            let url = self.url, onTrash = self.onTrash
            isDragging = false
            self.url = nil
            self.onTrash = nil
            // Dropping on the Trash reports `.delete` and leaves deleting to the source, which
            // trashes the photo unless the Dock already has, with undo, as Finder does.
            if operation == .delete, let url { onTrash?(url) }
        }
    }
}

extension View {
    /// Drags `url` out as a file once the mouse moves a few points, leaving clicks alone.
    /// `onTrash` moves it to the Trash when it is dropped there.
    func fileDragSource(_ url: URL, allowsMove: Bool, image: @escaping () -> NSImage? = { nil },
                        onStart: @escaping () -> Void = {},
                        onTrash: ((URL) -> Void)? = nil) -> some View {
        simultaneousGesture(DragGesture(minimumDistance: 4).onChanged { _ in
            guard !FileDragSource.shared.isDragging else { return }
            onStart()
            FileDragSource.shared.begin(url, image: image(), allowsMove: allowsMove, onTrash: onTrash)
        })
    }

    /// Accepts files dropped from Finder or other windows, highlighting the view while a drag is
    /// over it, and refusing drags it can't take, such as folders dragged onto a folder.
    func fileDropTarget(_ destination: FileDropDestination, isTargeted: Binding<Bool>,
                        perform: @escaping ([URL], TransferMode) -> Void) -> some View {
        onDrop(of: [.fileURL], delegate: FileDropDelegate(destination: destination, isTargeted: isTargeted,
                                                          perform: perform))
    }
}

/// What a drop target does with the files dropped on it.
enum FileDropDestination: Equatable, Sendable {
    /// Moves or copies the photos into the folder; the cursor shows which.
    case folder(URL)
    /// Pins the folders, as the sidebar's background does.
    case pinning
    /// Takes nothing, as a folder that isn't available.
    case nothing

    /// What a drop of `urls` would do. `fromSidebar` tells a folder row dragged from the app's own
    /// sidebar. Reads the disk.
    nonisolated func operation(for urls: [URL], mode: TransferMode, fromSidebar: Bool = false) -> DropOperation {
        switch self {
        case .nothing:
            return .forbidden
        case .pinning:
            // A row's folder is already in the tree, and a row dragged a few points by accident and
            // let go beside the rows must not pin its folder as a new root.
            if fromSidebar { return .forbidden }
            return urls.contains(where: FolderNode.isDirectory) ? .copy : .forbidden
        case .folder(let folder):
            let photos = urls.filter(PhotoFileTransfer.isPhoto)
            if photos.isEmpty { return .forbidden }
            // Option copies, and duplicates photos already in the folder, as Finder does.
            if mode == .copy { return .copy }
            // Only photos already in the folder: dropping them would do nothing.
            let transferable = PhotoFileTransfer.transferable(photos, into: folder)
            if transferable.isEmpty { return .forbidden }
            return transferable.allSatisfy { mode.moves($0, into: folder) } ? .move : .copy
        }
    }
}

/// What the drag over a folder would do, read from the drag pasteboard once per drag, folder and
/// modifier keys, because the volume check reads the disk and AppKit asks on every mouse move. The
/// disk is read in the background; until it answers, the folder refuses the drop, and AppKit's next
/// question, a moment later, gets the answer.
@MainActor
private final class DropPlanCache {
    static let shared = DropPlanCache()
    private var key: (changeCount: Int, destination: FileDropDestination, mode: TransferMode)?
    private var operation: DropOperation = .forbidden
    /// The drag last dropped. SwiftUI can still report it over a target after the drop, which must
    /// not light the target up again.
    private var droppedChangeCount: Int?

    var isDropped: Bool { droppedChangeCount == NSPasteboard(name: .drag).changeCount }

    func markDropped() { droppedChangeCount = NSPasteboard(name: .drag).changeCount }

    func operation(into destination: FileDropDestination) -> DropOperation {
        let pasteboard = NSPasteboard(name: .drag)
        let mode = TransferMode.forCurrentModifiers
        if let key, key.changeCount == pasteboard.changeCount, key.destination == destination, key.mode == mode {
            return operation
        }
        key = (pasteboard.changeCount, destination, mode)
        operation = .forbidden
        let changeCount = pasteboard.changeCount
        let urls = PhotoFileTransfer.fileURLs(on: pasteboard)
        let fromSidebar = FileDragSource.shared.isDraggingFolderRow
        guard let source = urls.first else { return operation }
        // The check reads both sides, so it waits in the line of the folder dropped on.
        let volume = if case .folder(let folder) = destination { folder } else { source }
        Task {
            let planned = await VolumeIO.run(.open, on: volume) {
                destination.operation(for: urls, mode: mode, fromSidebar: fromSidebar)
            }
            if let key, key.changeCount == changeCount, key.destination == destination, key.mode == mode {
                operation = planned
            }
        }
        return operation
    }
}

private struct FileDropDelegate: DropDelegate {
    let destination: FileDropDestination
    @Binding var isTargeted: Bool
    let perform: ([URL], TransferMode) -> Void

    func validateDrop(info: DropInfo) -> Bool { info.hasItemsConforming(to: [.fileURL]) }

    // The highlight also follows the modifier keys, because Option lets a folder take its own
    // photos, as duplicates.
    func dropEntered(info: DropInfo) { updateHighlight() }
    func dropExited(info: DropInfo) { isTargeted = false }

    func dropUpdated(info: DropInfo) -> DropProposal? {
        updateHighlight()
        return DropProposal(operation: operation)
    }

    func performDrop(info: DropInfo) -> Bool {
        isTargeted = false
        MainActor.assumeIsolated { DropPlanCache.shared.markDropped() }
        guard operation != .forbidden else { return false }
        let urls = MainActor.assumeIsolated { PhotoFileTransfer.fileURLs(on: NSPasteboard(name: .drag)) }
        guard !urls.isEmpty else { return false }
        perform(urls, MainActor.assumeIsolated { TransferMode.forCurrentModifiers })
        return true
    }

    private var operation: DropOperation {
        MainActor.assumeIsolated { DropPlanCache.shared.operation(into: destination) }
    }

    private func updateHighlight() {
        let targeted = operation != .forbidden && !MainActor.assumeIsolated { DropPlanCache.shared.isDropped }
        if isTargeted != targeted { isTargeted = targeted }
    }
}
