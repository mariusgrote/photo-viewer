import AppKit
import SwiftUI

@main
@MainActor
final class AppMain: NSObject, NSApplicationDelegate, NSWindowDelegate {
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
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: "About Photo Viewer", action: #selector(showAbout), keyEquivalent: "").target = self
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Quit Photo Viewer", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appItem.submenu = appMenu
        main.addItem(appItem)

        let fileItem = NSMenuItem()
        let fileMenu = NSMenu(title: "File")
        fileMenu.addItem(withTitle: "Open Folder…", action: #selector(openFolder), keyEquivalent: "o").target = self
        fileMenu.addItem(withTitle: "Show Selected Photo in Finder", action: #selector(showSelectedInFinder),
                         keyEquivalent: "f").target = self
        fileMenu.items.last?.keyEquivalentModifierMask = [.command, .shift]
        fileItem.submenu = fileMenu
        main.addItem(fileItem)

        let viewItem = NSMenuItem()
        let viewMenu = NSMenu(title: "View")
        viewMenu.addItem(withTitle: "Switch Grid / Photo", action: #selector(toggleView), keyEquivalent: "").target = self
        viewMenu.addItem(withTitle: "Toggle Folders", action: #selector(toggleFolders), keyEquivalent: "").target = self
        viewMenu.addItem(withTitle: "Toggle Details", action: #selector(toggleDetails), keyEquivalent: "").target = self
        viewMenu.addItem(withTitle: "Actual Size / Fit", action: #selector(toggleZoom), keyEquivalent: "").target = self
        viewMenu.addItem(withTitle: "Refresh Folder", action: #selector(refreshFolder), keyEquivalent: "r").target = self
        viewMenu.addItem(withTitle: "Switch Sort Order", action: #selector(toggleSortOrder), keyEquivalent: "").target = self
        let fullScreenItem = viewMenu.addItem(withTitle: "Full Screen", action: #selector(toggleFullScreen), keyEquivalent: "f")
        fullScreenItem.target = self
        fullScreenItem.keyEquivalentModifierMask = [.command, .control]
        viewItem.submenu = viewMenu
        main.addItem(viewItem)

        let helpItem = NSMenuItem()
        let helpMenu = NSMenu(title: "Help")
        helpMenu.addItem(withTitle: "Keyboard Shortcuts", action: #selector(showShortcuts), keyEquivalent: "").target = self
        helpItem.submenu = helpMenu
        main.addItem(helpItem)

        NSApp.mainMenu = main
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
            if key == "o" { model.openFolder(); return true }
            if key == "r", model.folder != nil { model.refresh(); return true }
            return false
        }
        if modifiers == [.command, .shift] {
            if key == "f" { return showSelectedInFinderIfAvailable() }
            return false
        }
        if modifiers.contains(.control) || modifiers.contains(.option) { return false }
        if modifiers.contains(.command) { return false }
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
        case "b": model.showFolderSidebar.toggle()
        case "i": model.showDetailsSidebar.toggle()
        case "z": if model.isSingleView || model.isFullScreen { model.toggleZoom() }
        case "f": toggleFullScreen()
        case "s": if model.folder != nil { model.toggleSortOrder() } else { return false }
        case "-":
            if !model.isSingleView && model.folder != nil { model.adjustThumbnailSize(by: -20) }
            else { return false }
        case "=", "+":
            if !model.isSingleView && model.folder != nil { model.adjustThumbnailSize(by: 20) }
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
    @objc private func openFolder() { model.openFolder() }
    @objc private func refreshFolder() { if model.folder != nil { model.refresh() } }
    @objc private func toggleSortOrder() { if model.folder != nil { model.toggleSortOrder() } }
    @objc private func showSelectedInFinder() { _ = showSelectedInFinderIfAvailable() }
    private func showSelectedInFinderIfAvailable() -> Bool {
        guard let photo = model.selectedPhoto else { return false }
        NSWorkspace.shared.activateFileViewerSelecting([photo.url])
        return true
    }
    @objc private func toggleView() { toggleBrowsingView() }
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
    @objc private func toggleFullScreen() {
        guard model.isFullScreen || model.selectedPhoto != nil else { return }
        if !model.isSingleView { model.openSelectedPhoto() }
        window.toggleFullScreen(nil)
    }
}
