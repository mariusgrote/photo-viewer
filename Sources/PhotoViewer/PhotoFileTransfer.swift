import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// Copies photos dropped or pasted into a folder. The app never moves or replaces files, so a
/// drop copies even where Finder would move, and a name already taken gets a number, as Finder's
/// Keep Both does.
enum PhotoFileTransfer {
    struct Result: Equatable {
        var copied: [URL] = []
        /// Files that were not photos, or were already in the folder.
        var skipped: [URL] = []
        var failures: [String] = []
    }

    nonisolated static func isPhoto(_ url: URL) -> Bool {
        url.isFileURL && PhotoCatalog.extensions.contains(url.pathExtension.lowercased())
    }

    /// Where a copy of a file named `name` goes in `folder` without replacing anything:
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

    /// Copies the photos among `sources` into `folder`. Reads and writes the disk, so call it off
    /// the main thread.
    nonisolated static func copy(_ sources: [URL], into folder: URL) -> Result {
        var result = Result()
        let target = folder.standardizedFileURL.path
        for source in sources {
            guard isPhoto(source), source.deletingLastPathComponent().standardizedFileURL.path != target else {
                result.skipped.append(source)
                continue
            }
            let destination = destination(for: source.lastPathComponent, in: folder)
            do {
                try FileManager.default.copyItem(at: source, to: destination)
                result.copied.append(destination)
            } catch {
                result.failures.append("“\(source.lastPathComponent)”: \(error.localizedDescription)")
            }
        }
        return result
    }

    /// The file URLs on a pasteboard, such as files copied in Finder.
    static func fileURLs(on pasteboard: NSPasteboard) -> [URL] {
        pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
    }

    static func hasFileURLs(on pasteboard: NSPasteboard) -> Bool {
        pasteboard.canReadObject(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true])
    }

    /// The file URLs a drop carries.
    static func fileURLs(from providers: [NSItemProvider]) async -> [URL] {
        var urls: [URL] = []
        for provider in providers where provider.canLoadObject(ofClass: URL.self) {
            let url: URL? = await withCheckedContinuation { continuation in
                _ = provider.loadObject(ofClass: URL.self) { url, _ in continuation.resume(returning: url) }
            }
            if let url, url.isFileURL { urls.append(url) }
        }
        return urls
    }
}

/// Starts dragging files out of the app. Other apps get a copy: the app never moves or deletes
/// files, so Finder copies even within a volume, and the Trash refuses the drag.
@MainActor
final class FileDragSource: NSObject, NSDraggingSource {
    static let shared = FileDragSource()

    /// The files being dragged from this app, so a folder can refuse its own files.
    private(set) var draggedURLs: [URL] = []

    /// Starts a drag with the mouse event being handled. Call it from a drag gesture.
    func begin(_ url: URL, image: NSImage?) {
        guard draggedURLs.isEmpty, let event = NSApp.currentEvent, event.type == .leftMouseDragged,
              let view = event.window?.contentView else { return }
        let icon = image ?? NSWorkspace.shared.icon(forFile: url.path)
        let scale = min(1, 96 / max(icon.size.width, icon.size.height, 1))
        let size = CGSize(width: icon.size.width * scale, height: icon.size.height * scale)
        let point = view.convert(event.locationInWindow, from: nil)
        let item = NSDraggingItem(pasteboardWriter: url as NSURL)
        item.setDraggingFrame(CGRect(x: point.x - size.width / 2, y: point.y - size.height / 2,
                                     width: size.width, height: size.height), contents: icon)
        draggedURLs = [url]
        view.beginDraggingSession(with: [item], event: event, source: self)
    }

    /// Whether every dragged file is already directly inside `folder`, so dropping there does nothing.
    func dragsOnlyFiles(in folder: URL) -> Bool {
        !draggedURLs.isEmpty && draggedURLs.allSatisfy {
            $0.deletingLastPathComponent().standardizedFileURL == folder.standardizedFileURL
        }
    }

    nonisolated func draggingSession(_ session: NSDraggingSession,
                                     sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        .copy
    }

    nonisolated func draggingSession(_ session: NSDraggingSession, endedAt screenPoint: NSPoint,
                                     operation: NSDragOperation) {
        MainActor.assumeIsolated { draggedURLs = [] }
    }
}

extension View {
    /// Drags `url` out as a file once the mouse moves a few points, leaving clicks alone.
    func fileDragSource(_ url: URL, image: @escaping () -> NSImage? = { nil },
                        onStart: @escaping () -> Void = {}) -> some View {
        simultaneousGesture(DragGesture(minimumDistance: 4).onChanged { _ in
            guard FileDragSource.shared.draggedURLs.isEmpty else { return }
            onStart()
            FileDragSource.shared.begin(url, image: image())
        })
    }

    /// Accepts files dropped from Finder or other windows, highlighting the view while a drag is over it.
    func fileDropTarget(into folder: URL?, isTargeted: Binding<Bool>,
                        perform: @escaping ([URL]) -> Void) -> some View {
        onDrop(of: [.fileURL], delegate: FileDropDelegate(folder: folder, isTargeted: isTargeted, perform: perform))
    }
}

private struct FileDropDelegate: DropDelegate {
    /// The folder files are copied into, if any, so dragging photos onto their own folder is refused.
    let folder: URL?
    @Binding var isTargeted: Bool
    let perform: ([URL]) -> Void

    func validateDrop(info: DropInfo) -> Bool { info.hasItemsConforming(to: [.fileURL]) }

    func dropEntered(info: DropInfo) { isTargeted = isAllowed }
    func dropExited(info: DropInfo) { isTargeted = false }

    func dropUpdated(info: DropInfo) -> DropProposal? {
        DropProposal(operation: isAllowed ? .copy : .forbidden)
    }

    func performDrop(info: DropInfo) -> Bool {
        isTargeted = false
        guard isAllowed else { return false }
        let providers = info.itemProviders(for: [.fileURL])
        Task { @MainActor in
            let urls = await PhotoFileTransfer.fileURLs(from: providers)
            if !urls.isEmpty { perform(urls) }
        }
        return true
    }

    private var isAllowed: Bool {
        MainActor.assumeIsolated { folder.map { !FileDragSource.shared.dragsOnlyFiles(in: $0) } ?? true }
    }
}
