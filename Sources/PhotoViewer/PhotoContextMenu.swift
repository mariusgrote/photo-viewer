import AppKit
import SwiftUI
import UniformTypeIdentifiers

extension RotationDirection {
    /// Finder and Preview rotate left by default and right while Option is held.
    static func forOptionKey(_ isPressed: Bool) -> RotationDirection {
        isPressed ? .clockwise : .counterclockwise
    }

    static var forCurrentModifiers: RotationDirection {
        forOptionKey(NSEvent.modifierFlags.contains(.option))
    }

    var systemImage: String { self == .clockwise ? "rotate.right" : "rotate.left" }
}

/// Publishes whether Option is held so controls can swap to their alternate action, as Finder does.
@MainActor
final class OptionKeyMonitor: ObservableObject {
    @Published private(set) var isPressed = NSEvent.modifierFlags.contains(.option)
    private var monitor: Any?
    private var resignObserver: NSObjectProtocol?

    init() {
        monitor = NSEvent.addLocalMonitorForEvents(matching: .flagsChanged) { [weak self] event in
            let pressed = event.modifierFlags.contains(.option)
            if self?.isPressed != pressed { self?.isPressed = pressed }
            return event
        }
        // Flag changes made while another app is active never reach the local monitor.
        resignObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didResignActiveNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.isPressed = false }
        }
    }

    deinit {
        if let monitor { NSEvent.removeMonitor(monitor) }
        if let resignObserver { NotificationCenter.default.removeObserver(resignObserver) }
    }
}

/// Actions offered when right-clicking a photo in the grid.
struct PhotoContextMenu: View {
    let photo: Photo
    let model: BrowserModel
    @ObservedObject var rotation: PhotoRotationController

    var body: some View {
        Button("Open") {
            model.selectPhoto(photo.url)
            model.openSelectedPhoto()
        }
        Button(DefaultApp.openTitle(for: photo.url)) { NSWorkspace.shared.open(photo.url) }
        Divider()
        Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([photo.url]) }
        Button("Get Info") {
            model.selectPhoto(photo.url)
            model.showDetailsSidebar = true
        }
        Divider()
        if #available(macOS 15, *) {
            rotateButton(.counterclockwise)
                .modifierKeyAlternate(.option) { rotateButton(.clockwise) }
        } else {
            rotateButton(.counterclockwise)
            rotateButton(.clockwise)
        }
        Divider()
        if #available(macOS 15, *) {
            Button("Copy") { PhotoPasteboard.copyFile(photo.url) }
                .modifierKeyAlternate(.option) {
                    Button("Copy as Pathname") { PhotoPasteboard.copyPathname(photo.url) }
                }
        } else {
            Button("Copy") { PhotoPasteboard.copyFile(photo.url) }
            Button("Copy as Pathname") { PhotoPasteboard.copyPathname(photo.url) }
        }
    }

    private func rotateButton(_ direction: RotationDirection) -> some View {
        Button {
            Task { await rotation.rotate(photo.url, direction, in: model) }
        } label: {
            Label(direction.title, systemImage: direction.systemImage)
        }
        .disabled(rotation.isRotating || !PhotoRotation.mayBeRotatable(photo.url))
    }
}

/// Actions offered when right-clicking the open folder's empty space in the grid, as Finder
/// offers for a window's background.
struct FolderContextMenu: View {
    let model: BrowserModel

    var body: some View {
        if let folder = model.folder {
            Button("Open in Finder") { NSWorkspace.shared.open(folder) }
            Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([folder]) }
            Divider()
            if #available(macOS 15, *) {
                pasteButton(into: folder, mode: .copy)
                    .modifierKeyAlternate(.option) { pasteButton(into: folder, mode: .move) }
            } else {
                pasteButton(into: folder, mode: .copy)
                pasteButton(into: folder, mode: .move)
            }
            Divider()
            Picker("Sort By", selection: Binding(get: { model.sortOrder }, set: { model.sortOrder = $0 })) {
                ForEach(PhotoSort.allCases) { Text($0.title).tag($0) }
            }
            Button("Refresh Folder") { model.refresh() }
        }
    }

    /// Paste copies files copied in Finder; Move Item Here moves them, as Finder's ⌥ alternate does.
    private func pasteButton(into folder: URL, mode: TransferMode) -> some View {
        Button(mode == .move ? "Move Item Here" : "Paste") {
            model.transferPhotos(PhotoFileTransfer.fileURLs(on: .general), to: folder, mode: mode)
        }
        .disabled(!PhotoFileTransfer.hasFileURLs(on: .general))
    }
}

/// Names the app that opens a file type, cached per extension because menus are built for every cell.
/// Asks by type rather than by file, which would read the file's drive on the main thread.
@MainActor
enum DefaultApp {
    private static var names: [String: String?] = [:]

    static func openTitle(for url: URL) -> String {
        let key = url.pathExtension.lowercased()
        let name = names[key] ?? {
            let name = UTType(filenameExtension: key).flatMap(NSWorkspace.shared.urlForApplication(toOpen:)).map {
                FileManager.default.displayName(atPath: $0.path)
                    .replacingOccurrences(of: ".app", with: "", options: [.anchored, .backwards])
            }
            names[key] = name
            return name
        }()
        return name.map { "Open With \($0)" } ?? "Open With Default App"
    }
}

enum PhotoPasteboard {
    /// Copies the file itself, so it can be pasted in Finder or into documents.
    static func copyFile(_ url: URL) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.writeObjects([url as NSURL])
    }

    static func copyPathname(_ url: URL) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(url.path, forType: .string)
    }
}
