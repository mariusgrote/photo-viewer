import AppKit
import SwiftUI

@main
@MainActor
final class AppMain: NSObject, NSApplicationDelegate, NSWindowDelegate, NSMenuItemValidation {
    private let model = BrowserModel()
    private var window: NSWindow!
    private var eventMonitor: Any?

    static func main() {
        let app = NSApplication.shared
        if let iconURL = Bundle.main.url(forResource: "AppIcon", withExtension: "icns"),
           let icon = NSImage(contentsOf: iconURL) {
            app.applicationIconImage = icon
        }
        let delegate = AppMain()
        app.delegate = delegate
        app.setActivationPolicy(.regular)
        app.run()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1120, height: 740),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.title = "Photo Viewer"
        window.center()
        window.setFrameAutosaveName("MainWindow")
        window.contentView = NSHostingView(rootView: ContentView(model: model))
        window.delegate = self
        window.makeKeyAndOrderFront(nil)
        self.window = window
        configureMenus()
        NSApp.activate(ignoringOtherApps: true)
        eventMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            self?.handle(event) == true ? nil : event
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
    func applicationDidBecomeActive(_ notification: Notification) { model.refreshFolderAvailability() }

    func application(_ application: NSApplication, open urls: [URL]) {
        model.openFolders(urls)
        window?.makeKeyAndOrderFront(nil)
    }

    func windowDidEnterFullScreen(_ notification: Notification) { model.isFullScreen = true }
    func windowDidExitFullScreen(_ notification: Notification) { model.isFullScreen = false }

    private func configureMenus() {
        let main = NSMenu()
        let appItem = NSMenuItem()
        let appMenu = NSMenu(title: "Photo Viewer")
        addItem("About Photo Viewer", to: appMenu, action: #selector(showAbout))
        appMenu.addItem(.separator())
        let restoreItem = addItem("Restore Last Position on Launch", to: appMenu,
                                  action: #selector(toggleRestoreLastPosition))
        restoreItem.state = model.restoreLastPosition ? .on : .off
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Quit Photo Viewer", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appItem.submenu = appMenu
        main.addItem(appItem)

        let fileItem = NSMenuItem()
        let fileMenu = NSMenu(title: "File")
        addItem("Open Folder…", to: fileMenu, action: #selector(openFolder), key: "o", modifiers: [.command])
        addItem("Show Selected Photo in Finder", to: fileMenu, action: #selector(showSelectedInFinder),
                key: "f", modifiers: [.command, .shift])
        addItem("Show Current Folder in Finder", to: fileMenu, action: #selector(showFolderInFinder))
        addItem("Search Folders", to: fileMenu, action: #selector(searchFolders), key: "f", modifiers: [.command])
        addItem("Remove Current Pinned Folder", to: fileMenu, action: #selector(unpinCurrentFolder))
        fileItem.submenu = fileMenu
        main.addItem(fileItem)

        let goItem = NSMenuItem()
        let goMenu = NSMenu(title: "Go")
        addItem("Previous Photo", to: goMenu, action: #selector(previousPhoto), key: "\u{F702}")
        addItem("Next Photo", to: goMenu, action: #selector(nextPhoto), key: "\u{F703}")
        addItem("Photo Above", to: goMenu, action: #selector(photoAbove), key: "\u{F700}")
        addItem("Photo Below", to: goMenu, action: #selector(photoBelow), key: "\u{F701}")
        goMenu.addItem(.separator())
        addItem("First Photo", to: goMenu, action: #selector(firstPhoto), key: "\u{F729}")
        addItem("Last Photo", to: goMenu, action: #selector(lastPhoto), key: "\u{F72B}")
        addItem("Open Selected Photo", to: goMenu, action: #selector(openSelectedPhoto), key: "\r")
        addItem("Return to Grid", to: goMenu, action: #selector(showGrid), key: "\u{1b}")
        goItem.submenu = goMenu
        main.addItem(goItem)

        let viewItem = NSMenuItem()
        let viewMenu = NSMenu(title: "View")
        addItem("Switch Grid / Photo", to: viewMenu, action: #selector(toggleView), key: " ")
        addItem("Toggle Folders", to: viewMenu, action: #selector(toggleFolders), key: "b", modifiers: [.command])
        addItem("Toggle Details", to: viewMenu, action: #selector(toggleDetails), key: "i", modifiers: [.command])
        viewMenu.addItem(.separator())
        addItem("Actual Size / Fit", to: viewMenu, action: #selector(toggleZoom), key: "z")
        addItem("Zoom In", to: viewMenu, action: #selector(zoomIn), key: "+", modifiers: [.command])
        addItem("Zoom Out", to: viewMenu, action: #selector(zoomOut), key: "-", modifiers: [.command])
        addItem("Fit Photo to Window", to: viewMenu, action: #selector(resetZoom), key: "0", modifiers: [.command])
        addItem("Switch Sort Order", to: viewMenu, action: #selector(toggleSortOrder), key: "s")
        addItem("Smaller Thumbnails", to: viewMenu, action: #selector(smallerThumbnails))
        addItem("Larger Thumbnails", to: viewMenu, action: #selector(largerThumbnails))
        addItem("Refresh Folder", to: viewMenu, action: #selector(refreshFolder), key: "r", modifiers: [.command])
        viewMenu.addItem(.separator())
        addItem("Full Screen", to: viewMenu, action: #selector(toggleFullScreen), key: "f",
                modifiers: [.control, .command])
        viewItem.submenu = viewMenu
        main.addItem(viewItem)

        let helpItem = NSMenuItem()
        let helpMenu = NSMenu(title: "Help")
        addItem("Keyboard Shortcuts", to: helpMenu, action: #selector(showShortcuts), key: "?")
        helpItem.submenu = helpMenu
        main.addItem(helpItem)

        NSApp.mainMenu = main
    }

    @discardableResult
    private func addItem(_ title: String, to menu: NSMenu, action: Selector,
                         key: String = "", modifiers: NSEvent.ModifierFlags = []) -> NSMenuItem {
        let item = menu.addItem(withTitle: title, action: action, keyEquivalent: key)
        item.target = self
        item.keyEquivalentModifierMask = modifiers
        return item
    }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        if model.showShortcuts || model.errorMessage != nil {
            return menuItem.action == #selector(NSApplication.terminate(_:))
        }
        switch menuItem.action {
        case #selector(toggleRestoreLastPosition):
            menuItem.state = model.restoreLastPosition ? .on : .off
        case #selector(toggleFolders):
            menuItem.state = model.showFolderSidebar ? .on : .off
        case #selector(toggleDetails):
            menuItem.state = model.showDetailsSidebar ? .on : .off
        case #selector(toggleZoom):
            menuItem.state = model.zoomToActualSize ? .on : .off
            return model.isSingleView || model.isFullScreen
        case #selector(zoomIn):
            return (model.isSingleView || model.isFullScreen) && model.zoomScale < 8
        case #selector(zoomOut):
            return (model.isSingleView || model.isFullScreen)
                && (model.zoomToActualSize || model.zoomScale > 1)
        case #selector(resetZoom):
            return (model.isSingleView || model.isFullScreen)
                && (model.zoomToActualSize || model.zoomScale > 1)
        case #selector(showSelectedInFinder), #selector(openSelectedPhoto):
            return model.selectedPhoto != nil
        case #selector(showFolderInFinder), #selector(refreshFolder), #selector(toggleSortOrder):
            return model.folder != nil
        case #selector(unpinCurrentFolder):
            return model.folder.map { folder in model.roots.contains { $0.url == folder } } ?? false
        case #selector(previousPhoto), #selector(nextPhoto), #selector(firstPhoto), #selector(lastPhoto):
            return !model.photos.isEmpty
        case #selector(photoAbove), #selector(photoBelow):
            return model.folder != nil && !model.isSingleView && !model.isFullScreen && !model.photos.isEmpty
        case #selector(smallerThumbnails), #selector(largerThumbnails):
            return model.folder != nil && !model.isSingleView && !model.isFullScreen
        case #selector(showGrid):
            return model.isSingleView && !model.isFullScreen
        case #selector(toggleView):
            return model.selectedPhoto != nil
        case #selector(toggleFullScreen):
            return model.isFullScreen || model.selectedPhoto != nil
        default:
            return true
        }
        return true
    }

    private func handle(_ event: NSEvent) -> Bool {
        guard window.isKeyWindow else { return false }
        let modifiers = event.modifierFlags.intersection([.command, .control, .option, .shift])
        if model.showShortcuts {
            if event.keyCode == 53 { model.showShortcuts = false; return true }
            return false
        }
        if model.errorMessage != nil { return false }
        let key = event.charactersIgnoringModifiers?.lowercased()
        if modifiers == [.command] {
            if model.isSingleView || model.isFullScreen {
                if key == "+" || key == "=" { model.zoomIn(); return true }
                if key == "-" { model.zoomOut(); return true }
                if key == "0" { model.resetZoom(); return true }
            }
            if key == "o" { model.openFolder(); return true }
            if key == "f" { searchFolders(); return true }
            if key == "b" { model.showFolderSidebar.toggle(); return true }
            if key == "i" { model.showDetailsSidebar.toggle(); return true }
            if key == "r", model.folder != nil { model.refresh(); return true }
            return false
        }
        if modifiers == [.command, .shift] {
            if (model.isSingleView || model.isFullScreen), key == "+" || key == "=" {
                model.zoomIn()
                return true
            }
            if key == "f" { return showSelectedInFinderIfAvailable() }
            return false
        }
        if modifiers == [.command, .control] {
            if key == "f" { toggleFullScreen(); return true }
            return false
        }
        if modifiers.contains(.control) || modifiers.contains(.option) { return false }
        if modifiers.contains(.command) { return false }
        if window.firstResponder is NSTextView { return false }
        if event.characters == "?" { model.showShortcuts = true; return true }
        switch event.keyCode {
        case 49: // space
            toggleBrowsingView()
            return true
        case 123: // left
            if model.isSingleView || model.isFullScreen { model.advance(-1) }
            else { model.moveGridSelection(-1) }
            return true
        case 124: // right
            if model.isSingleView || model.isFullScreen { model.advance(1) }
            else { model.moveGridSelection(1) }
            return true
        case 125: // down
            if !model.isSingleView { model.moveGridSelection(model.gridColumns); return true }
        case 126: // up
            if !model.isSingleView { model.moveGridSelection(-model.gridColumns); return true }
        case 36: // return
            if !model.isSingleView { model.openSelectedPhoto(); return true }
        case 53: // escape
            if model.isSingleView && !model.isFullScreen { model.showGrid(); return true }
        case 115: // home
            if !model.photos.isEmpty { model.selectBoundaryPhoto(last: false); return true }
        case 119: // end
            if !model.photos.isEmpty { model.selectBoundaryPhoto(last: true); return true }
        default: break
        }
        switch key {
        case "g": toggleBrowsingView()
        case "z": if model.isSingleView || model.isFullScreen { model.toggleZoom() }
        case "f": toggleFullScreen()
        case "s": if model.folder != nil { model.toggleSortOrder() } else { return false }
        case "-":
            if model.isSingleView || model.isFullScreen { model.zoomOut() }
            else if model.folder != nil { model.adjustThumbnailSize(by: -20) }
            else { return false }
        case "=", "+":
            if model.isSingleView || model.isFullScreen { model.zoomIn() }
            else if model.folder != nil { model.adjustThumbnailSize(by: 20) }
            else { return false }
        case "/":
            if modifiers.contains(.shift) { model.showShortcuts = true }
            else { return false }
        default: return false
        }
        return true
    }

    @objc private func showAbout() {
        NSApp.orderFrontStandardAboutPanel(options: [
            .applicationName: "Photo Viewer",
            .applicationVersion: "0.1.0"
        ])
    }
    @objc private func showShortcuts() { model.showShortcuts = true }
    @objc private func toggleRestoreLastPosition() { model.restoreLastPosition.toggle() }
    @objc private func openFolder() { model.openFolder() }
    @objc private func searchFolders() {
        model.showFolderSidebar = true
        model.folderSearchRequest += 1
    }
    @objc private func refreshFolder() { if model.folder != nil { model.refresh() } }
    @objc private func toggleSortOrder() { if model.folder != nil { model.toggleSortOrder() } }
    @objc private func showSelectedInFinder() { _ = showSelectedInFinderIfAvailable() }
    @objc private func showFolderInFinder() {
        if let folder = model.folder { NSWorkspace.shared.activateFileViewerSelecting([folder]) }
    }
    @objc private func unpinCurrentFolder() {
        if let folder = model.folder { model.unpin(folder) }
    }
    private func showSelectedInFinderIfAvailable() -> Bool {
        guard let photo = model.selectedPhoto else { return false }
        NSWorkspace.shared.activateFileViewerSelecting([photo.url])
        return true
    }
    @objc private func toggleView() { toggleBrowsingView() }
    @objc private func previousPhoto() { moveHorizontally(-1) }
    @objc private func nextPhoto() { moveHorizontally(1) }
    private func moveHorizontally(_ direction: Int) {
        if model.isSingleView || model.isFullScreen { model.advance(direction) }
        else { model.moveGridSelection(direction) }
    }
    @objc private func photoAbove() { model.moveGridSelection(-model.gridColumns) }
    @objc private func photoBelow() { model.moveGridSelection(model.gridColumns) }
    @objc private func firstPhoto() { model.selectBoundaryPhoto(last: false) }
    @objc private func lastPhoto() { model.selectBoundaryPhoto(last: true) }
    @objc private func openSelectedPhoto() { model.openSelectedPhoto() }
    @objc private func showGrid() { model.showGrid() }
    @objc private func smallerThumbnails() { model.adjustThumbnailSize(by: -20) }
    @objc private func largerThumbnails() { model.adjustThumbnailSize(by: 20) }
    private func toggleBrowsingView() {
        if model.isFullScreen {
            window.toggleFullScreen(nil)
            model.showGrid()
        } else {
            model.toggleView()
        }
    }
    @objc private func toggleFolders() { model.showFolderSidebar.toggle() }
    @objc private func toggleDetails() { model.showDetailsSidebar.toggle() }
    @objc private func toggleZoom() { model.toggleZoom() }
    @objc private func zoomIn() { model.zoomIn() }
    @objc private func zoomOut() { model.zoomOut() }
    @objc private func resetZoom() { model.resetZoom() }
    @objc private func toggleFullScreen() {
        guard model.isFullScreen || model.selectedPhoto != nil else { return }
        if !model.isSingleView { model.openSelectedPhoto() }
        window.toggleFullScreen(nil)
    }
}
