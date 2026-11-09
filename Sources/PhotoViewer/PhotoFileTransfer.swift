import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// Whether files dropped or pasted into a folder are moved or copied. Finder's rules: within a
/// volume a drop moves and across volumes it copies; Option copies and Command moves.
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
        case .automatic: PhotoFileTransfer.isOnSameVolume(source, folder)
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

    /// The photos among `sources` that a drop into `folder` would act on: not other files, and not
    /// photos already in the folder.
    nonisolated static func transferable(_ sources: [URL], into folder: URL) -> [URL] {
        sources.filter { isPhoto($0) && !isInFolder($0, folder) }
    }

    /// Moves or copies the photos among `sources` into `folder`. Reads and writes the disk, so
    /// call it off the main thread.
    nonisolated static func transfer(_ sources: [URL], into folder: URL, mode: TransferMode) -> Outcome {
        var outcome = Outcome()
        for source in transferable(sources, into: folder) {
            let destination = destination(for: source.lastPathComponent, in: folder)
            let step: FileStep = mode.moves(source, into: folder)
                ? .move(from: source, to: destination) : .copy(from: source, to: destination)
            run(step, into: &outcome)
        }
        return outcome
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

    /// Starts a drag with the mouse event being handled. Call it from a drag gesture.
    func begin(_ url: URL, image: NSImage?, allowsMove: Bool) {
        guard !isDragging, let event = NSApp.currentEvent, event.type == .leftMouseDragged,
              let view = event.window?.contentView else { return }
        let icon = image ?? NSWorkspace.shared.icon(forFile: url.path)
        let scale = min(1, 96 / max(icon.size.width, icon.size.height, 1))
        let size = CGSize(width: icon.size.width * scale, height: icon.size.height * scale)
        let point = view.convert(event.locationInWindow, from: nil)
        let item = NSDraggingItem(pasteboardWriter: url as NSURL)
        item.setDraggingFrame(CGRect(x: point.x - size.width / 2, y: point.y - size.height / 2,
                                     width: size.width, height: size.height), contents: icon)
        isDragging = true
        self.allowsMove = allowsMove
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
        MainActor.assumeIsolated { isDragging = false }
    }
}

extension View {
    /// Drags `url` out as a file once the mouse moves a few points, leaving clicks alone.
    func fileDragSource(_ url: URL, allowsMove: Bool, image: @escaping () -> NSImage? = { nil },
                        onStart: @escaping () -> Void = {}) -> some View {
        simultaneousGesture(DragGesture(minimumDistance: 4).onChanged { _ in
            guard !FileDragSource.shared.isDragging else { return }
            onStart()
            FileDragSource.shared.begin(url, image: image(), allowsMove: allowsMove)
        })
    }

    /// Accepts files dropped from Finder or other windows, highlighting the view while a drag is
    /// over it. With a `folder`, photos are moved or copied into it, and the cursor shows which;
    /// without one, the drop only reads the files, as pinning folders does.
    func fileDropTarget(into folder: URL?, isTargeted: Binding<Bool>,
                        perform: @escaping ([URL], TransferMode) -> Void) -> some View {
        onDrop(of: [.fileURL], delegate: FileDropDelegate(folder: folder, isTargeted: isTargeted, perform: perform))
    }
}

/// What the drag over a folder would do, read from the drag pasteboard once per drag, folder and
/// modifier keys, because the volume check reads the disk and AppKit asks on every mouse move.
@MainActor
private final class DropPlanCache {
    static let shared = DropPlanCache()
    private var key: (changeCount: Int, folder: URL?, mode: TransferMode)?
    private var operation: DropOperation = .copy
    /// The drag last dropped. SwiftUI can still report it over a target after the drop, which must
    /// not light the target up again.
    private var droppedChangeCount: Int?

    var isDropped: Bool { droppedChangeCount == NSPasteboard(name: .drag).changeCount }

    func markDropped() { droppedChangeCount = NSPasteboard(name: .drag).changeCount }

    func operation(into folder: URL?) -> DropOperation {
        let pasteboard = NSPasteboard(name: .drag)
        let mode = TransferMode.forCurrentModifiers
        if let key, key.changeCount == pasteboard.changeCount, key.folder == folder, key.mode == mode {
            return operation
        }
        key = (pasteboard.changeCount, folder, mode)
        operation = Self.plan(PhotoFileTransfer.fileURLs(on: pasteboard), into: folder, mode: mode)
        return operation
    }

    private static func plan(_ urls: [URL], into folder: URL?, mode: TransferMode) -> DropOperation {
        guard let folder else { return .copy }
        let photos = urls.filter(PhotoFileTransfer.isPhoto)
        // Photos already in the folder: dropping them there would do nothing.
        if !photos.isEmpty, PhotoFileTransfer.transferable(photos, into: folder).isEmpty { return .forbidden }
        if !photos.isEmpty, photos.allSatisfy({ mode.moves($0, into: folder) }) { return .move }
        return .copy
    }
}

private struct FileDropDelegate: DropDelegate {
    let folder: URL?
    @Binding var isTargeted: Bool
    let perform: ([URL], TransferMode) -> Void

    func validateDrop(info: DropInfo) -> Bool { info.hasItemsConforming(to: [.fileURL]) }

    // Only entering and leaving change the highlight: whether a drop is allowed depends on the
    // files and the folder, not on the modifier keys, so it can't change while the drag is over.
    func dropEntered(info: DropInfo) {
        isTargeted = operation != .forbidden && !MainActor.assumeIsolated { DropPlanCache.shared.isDropped }
    }
    func dropExited(info: DropInfo) { isTargeted = false }

    func dropUpdated(info: DropInfo) -> DropProposal? { DropProposal(operation: operation) }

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
        MainActor.assumeIsolated { DropPlanCache.shared.operation(into: folder) }
    }
}
