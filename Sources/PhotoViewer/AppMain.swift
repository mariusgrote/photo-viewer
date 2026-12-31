import AppKit
import Combine
import SwiftUI

@MainActor
private final class BrowserSession {
    let window: NSWindow
    let model: BrowserModel
    let rotation = PhotoRotationController()
    /// Whether folders opened from Finder are being checked before they open in this window.
    var isAwaitingFolder = false
    var titleSubscription: AnyCancellable?

    init(window: NSWindow, model: BrowserModel) {
        self.window = window
        self.model = model
    }
}

@main
@MainActor
final class AppMain: NSObject, NSApplicationDelegate, NSWindowDelegate, NSMenuItemValidation,
    @preconcurrency NSServicesMenuRequestor {
    private var sessions: [ObjectIdentifier: BrowserSession] = [:]
    private var pendingOpenURLs: [URL] = []
    private var eventMonitor: Any?
    private func session(for window: NSWindow?) -> BrowserSession? {
        guard let window else { return nil }
        let selected = window.tabGroup?.selectedWindow ?? window
        return sessions[ObjectIdentifier(selected)]
    }
    private var activeSession: BrowserSession? {
        if let session = session(for: NSApp.keyWindow) { return session }
        if let session = session(for: NSApp.mainWindow) { return session }
        return sessions.values.first
    }
    private var model: BrowserModel { activeSession!.model }
    private var window: NSWindow { activeSession!.window }

    static func main() {
        let app = NSApplication.shared
        let delegate = AppMain()
        app.delegate = delegate
        app.setActivationPolicy(.regular)
        app.run()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        _ = createWindow(restoreOnLaunch: true)
        configureMenus()
        if !pendingOpenURLs.isEmpty {
            let urls = pendingOpenURLs
            pendingOpenURLs = []
            application(NSApp, open: urls)
        }
        NSApp.activate(ignoringOtherApps: true)
        eventMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            self?.handle(event) == true ? nil : event
        }
    }

    @discardableResult
    private func createWindow(opening folder: URL? = nil, tabOf host: NSWindow? = nil,
                              restoreOnLaunch: Bool = false) -> BrowserSession {
        let model = BrowserModel(restoreOnLaunch: restoreOnLaunch)
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1120, height: 740),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.title = "Photo Viewer"
        window.tabbingIdentifier = "PhotoViewerBrowser"
        window.tabbingMode = .automatic
        window.isReleasedWhenClosed = false
        if sessions.isEmpty {
            window.center()
            window.setFrameAutosaveName("MainWindow")
        } else if let previous = activeSession?.window {
            window.setFrame(previous.frame, display: false)
            if host == nil { window.cascadeTopLeft(from: previous.frame.origin) }
        }
        let session = BrowserSession(window: window, model: model)
        model.undoManager = window.undoManager
        window.contentView = NSHostingView(rootView: ContentView(model: model, rotation: session.rotation))
        window.delegate = self
        session.titleSubscription = model.$folder.sink { [weak window] folder in
            let title = folder?.lastPathComponent ?? "Photo Viewer"
            window?.title = title
            window?.tab.title = title
        }
        model.onPinnedFoldersChanged = { [weak self, weak model] urls in
            guard let self else { return }
            for other in self.sessions.values where other.model !== model {
                other.model.syncPinnedFolders(urls)
            }
        }
        sessions[ObjectIdentifier(window)] = session
        if let host { host.addTabbedWindow(window, ordered: .above) }
        window.makeKeyAndOrderFront(nil)
        if let folder {
            model.selectFolder(folder)
        }
        return session
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
    func applicationDidBecomeActive(_ notification: Notification) {
        sessions.values.forEach { $0.model.refreshFolderAvailability() }
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        guard !sessions.isEmpty else {
            pendingOpenURLs.append(contentsOf: urls)
            return
        }
        // An empty window, or one still reopening its last folder, takes the first folder.
        let reused = activeSession.flatMap {
            ($0.model.folder == nil || $0.model.isRestoringPosition) && !$0.isAwaitingFolder ? $0 : nil
        }
        reused?.isAwaitingFolder = true
        Task {
            let folders = await FolderNode.folders(among: urls)
            reused?.isAwaitingFolder = false
            guard let first = folders.first else {
                (reused ?? activeSession)?.model.errorMessage = "No available folder was provided."
                return
            }
            // The window may have closed while the folders were checked.
            let target = reused.flatMap { sessions[ObjectIdentifier($0.window)] }
                ?? createWindow(tabOf: activeSession?.window)
            folders.forEach(target.model.pin)
            target.model.selectFolder(first)
            for folder in folders.dropFirst() { _ = createWindow(opening: folder, tabOf: target.window) }
        }
    }

    func windowWillClose(_ notification: Notification) {
        guard let window = notification.object as? NSWindow else { return }
        sessions.removeValue(forKey: ObjectIdentifier(window))
    }
    func windowDidEnterFullScreen(_ notification: Notification) {
        guard let window = notification.object as? NSWindow else { return }
        sessions[ObjectIdentifier(window)]?.model.isFullScreen = true
    }
    func windowDidExitFullScreen(_ notification: Notification) {
        guard let window = notification.object as? NSWindow else { return }
        sessions[ObjectIdentifier(window)]?.model.isFullScreen = false
    }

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
        // The standard items every Mac app has, which AppKit handles.
        let servicesItem = appMenu.addItem(withTitle: "Services", action: nil, keyEquivalent: "")
        let servicesMenu = NSMenu(title: "Services")
        servicesItem.submenu = servicesMenu
        NSApp.servicesMenu = servicesMenu
        // Services such as Set Desktop Picture take the selected photo's file (send only).
        NSApp.registerServicesMenuSendTypes(Self.serviceSendTypes, returnTypes: [])
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Hide Photo Viewer", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        appMenu.addItem(withTitle: "Hide Others", action: #selector(NSApplication.hideOtherApplications(_:)),
                        keyEquivalent: "h").keyEquivalentModifierMask = [.command, .option]
        appMenu.addItem(withTitle: "Show All", action: #selector(NSApplication.unhideAllApplications(_:)),
                        keyEquivalent: "")
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Quit Photo Viewer", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appItem.submenu = appMenu
        main.addItem(appItem)

        let fileItem = NSMenuItem()
        let fileMenu = NSMenu(title: "File")
        addItem("New Window", to: fileMenu, action: #selector(newWindow), key: "n", modifiers: [.command])
        addItem("New Tab", to: fileMenu, action: #selector(newTab), key: "t", modifiers: [.command])
        addItem("Close Tab or Window", to: fileMenu, action: #selector(closeTabOrWindow),
                key: "w", modifiers: [.command])
        fileMenu.addItem(.separator())
        addItem("Open Folder…", to: fileMenu, action: #selector(openFolder), key: "o", modifiers: [.command])
        addItem("Open With Default App", to: fileMenu, action: #selector(openWithDefaultApp))
        addItem("Show Selected Photo in Finder", to: fileMenu, action: #selector(showSelectedInFinder),
                key: "f", modifiers: [.command, .shift])
        addItem("Open Current Folder in Finder", to: fileMenu, action: #selector(openFolderInFinder))
        addItem("Show Current Folder in Finder", to: fileMenu, action: #selector(showFolderInFinder))
        addItem("Filter Folders", to: fileMenu, action: #selector(searchFolders), key: "f", modifiers: [.command])
        addItem("Remove Current Pinned Folder", to: fileMenu, action: #selector(unpinCurrentFolder))
        fileItem.submenu = fileMenu
        main.addItem(fileItem)

        let editItem = NSMenuItem()
        let editMenu = NSMenu(title: "Edit")
        // Undo and Redo go to the window, which holds both the filter field's typing and the
        // moves and copies made by drops and Paste, as in Finder.
        editMenu.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        editMenu.addItem(withTitle: "Redo", action: Selector(("redo:")), keyEquivalent: "z")
            .keyEquivalentModifierMask = [.command, .shift]
        editMenu.addItem(.separator())
        // Cut and Select All serve the folder filter field. Copy also copies the selected photo,
        // and Paste copies files copied in Finder into the open folder; ⌥ moves them (Finder).
        editMenu.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        addItem("Copy", to: editMenu, action: #selector(copySelection), key: "c", modifiers: [.command])
        let copyPath = addItem("Copy as Pathname", to: editMenu, action: #selector(copySelectedPathname),
                               key: "c", modifiers: [.command, .option])
        copyPath.isAlternate = true
        addItem("Paste", to: editMenu, action: #selector(pasteItems(_:)), key: "v", modifiers: [.command])
        addItem("Move Item Here", to: editMenu, action: #selector(moveItemsHere), key: "v",
                modifiers: [.command, .option]).isAlternate = true
        editMenu.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editItem.submenu = editMenu
        main.addItem(editItem)

        let imageItem = NSMenuItem()
        let imageMenu = NSMenu(title: "Image")
        // Preview's Tools menu uses ⌘L and ⌘R for rotation.
        addItem("Rotate Left", to: imageMenu, action: #selector(rotateLeft), key: "l", modifiers: [.command])
        addItem("Rotate Right", to: imageMenu, action: #selector(rotateRight), key: "r", modifiers: [.command])
        imageItem.submenu = imageMenu
        main.addItem(imageItem)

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
        let sortItem = viewMenu.addItem(withTitle: "Sort By", action: nil, keyEquivalent: "")
        let sortMenu = NSMenu(title: "Sort By")
        for (index, sort) in PhotoSort.allCases.enumerated() {
            addItem(sort.title, to: sortMenu, action: #selector(selectSortOrder(_:))).tag = index
        }
        sortMenu.addItem(.separator())
        addItem("Switch Sort Order", to: sortMenu, action: #selector(toggleSortOrder), key: "s")
        sortItem.submenu = sortMenu
        addItem("Smaller Thumbnails", to: viewMenu, action: #selector(smallerThumbnails))
        addItem("Larger Thumbnails", to: viewMenu, action: #selector(largerThumbnails))
        addItem("Refresh Folder", to: viewMenu, action: #selector(refreshFolder), key: "r",
                modifiers: [.command, .shift])
        addItem("Refresh Subfolders", to: viewMenu, action: #selector(refreshSubfolders))
        viewMenu.addItem(.separator())
        addItem("Enter Full Screen", to: viewMenu, action: #selector(toggleFullScreen), key: "f",
                modifiers: [.control, .command])
        viewMenu.addItem(.separator())
        // Finder and Safari keep the tab bar items in the View menu.
        viewMenu.addItem(withTitle: "Show Tab Bar", action: #selector(NSWindow.toggleTabBar(_:)), keyEquivalent: "t")
            .keyEquivalentModifierMask = [.command, .shift]
        viewMenu.addItem(withTitle: "Show All Tabs", action: #selector(NSWindow.toggleTabOverview(_:)),
                         keyEquivalent: "\\").keyEquivalentModifierMask = [.command, .shift]
        viewItem.submenu = viewMenu
        main.addItem(viewItem)

        let windowItem = NSMenuItem()
        let windowMenu = NSMenu(title: "Window")
        windowMenu.addItem(withTitle: "Minimize", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        let minimizeAll = windowMenu.addItem(withTitle: "Minimize All", action: #selector(NSApplication.miniaturizeAll(_:)),
                                             keyEquivalent: "m")
        minimizeAll.keyEquivalentModifierMask = [.command, .option]
        minimizeAll.isAlternate = true
        windowMenu.addItem(withTitle: "Zoom", action: #selector(NSWindow.performZoom(_:)), keyEquivalent: "")
        windowMenu.addItem(.separator())
        addItem("Show Previous Tab", to: windowMenu, action: #selector(previousTab(_:)),
                key: "\t", modifiers: [.control, .shift])
        addItem("Show Next Tab", to: windowMenu, action: #selector(nextTab(_:)),
                key: "\t", modifiers: [.control])
        for number in 1...9 {
            let item = addItem("Select Tab \(number)", to: windowMenu,
                               action: #selector(selectNumberedTab(_:)),
                               key: String(number), modifiers: [.command])
            item.tag = number - 1
        }
        windowMenu.addItem(.separator())
        windowMenu.addItem(withTitle: "Move Tab to New Window", action: #selector(NSWindow.moveTabToNewWindow(_:)),
                           keyEquivalent: "")
        windowMenu.addItem(withTitle: "Merge All Windows", action: #selector(NSWindow.mergeAllWindows(_:)),
                           keyEquivalent: "")
        windowMenu.addItem(.separator())
        windowMenu.addItem(withTitle: "Bring All to Front", action: #selector(NSApplication.arrangeInFront(_:)),
                           keyEquivalent: "")
        windowItem.submenu = windowMenu
        main.addItem(windowItem)
        NSApp.windowsMenu = windowMenu

        let helpItem = NSMenuItem()
        let helpMenu = NSMenu(title: "Help")
        addItem("Keyboard Shortcuts", to: helpMenu, action: #selector(showShortcuts), key: "?")
        helpItem.submenu = helpMenu
        main.addItem(helpItem)
        NSApp.helpMenu = helpMenu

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
        guard let activeSession else { return false }
        let model = activeSession.model
        if menuItem.action == #selector(toggleFullScreen) {
            // Set before the guard below, so the title isn't stale while a sheet or error is showing.
            menuItem.title = model.isFullScreen ? "Exit Full Screen" : "Enter Full Screen"
        }
        if model.showShortcuts || model.errorMessage != nil || model.pendingDeletion != nil
            || activeSession.rotation.errorMessage != nil {
            return menuItem.action == #selector(NSApplication.terminate(_:))
                || menuItem.action == #selector(closeTabOrWindow)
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
        case #selector(openWithDefaultApp):
            menuItem.title = model.selectedPhoto.map { DefaultApp.openTitle(for: $0.url) } ?? "Open With Default App"
            return model.selectedPhoto != nil
        case #selector(showSelectedInFinder), #selector(openSelectedPhoto), #selector(copySelectedPathname):
            return model.selectedPhoto != nil
        case #selector(copySelection):
            return activeSession.window.firstResponder is NSText || model.selectedPhoto != nil
        case #selector(pasteItems(_:)):
            return activeSession.window.firstResponder is NSText
                || (model.folder != nil && PhotoFileTransfer.hasFileURLs(on: .general))
        case #selector(moveItemsHere):
            return !(activeSession.window.firstResponder is NSText)
                && model.folder != nil && PhotoFileTransfer.hasFileURLs(on: .general)
        case #selector(rotateLeft), #selector(rotateRight):
            guard let url = model.selectedURL else { return false }
            return !activeSession.rotation.isRotating && PhotoRotation.mayBeRotatable(url)
        case #selector(selectSortOrder(_:)):
            menuItem.state = PhotoSort.allCases.firstIndex(of: model.sortOrder) == menuItem.tag ? .on : .off
            return model.folder != nil
        case #selector(refreshSubfolders):
            return model.folder.flatMap(model.folderNode) != nil
        case #selector(showFolderInFinder), #selector(openFolderInFinder), #selector(refreshFolder), #selector(toggleSortOrder):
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
        case #selector(selectNumberedTab(_:)):
            return activeSession.window.tabGroup?.windows.indices.contains(menuItem.tag) == true
        case #selector(previousTab(_:)), #selector(nextTab(_:)):
            return (activeSession.window.tabGroup?.windows.count ?? 0) > 1
        default:
            return true
        }
        return true
    }

    // MARK: Services

    private static let filenamesType = NSPasteboard.PasteboardType("NSFilenamesPboardType")
    private static let serviceSendTypes: [NSPasteboard.PasteboardType] = [.fileURL, filenamesType]

    /// The photo the Services menu acts on: the one selected in the key window's grid or shown in
    /// its photo view. None while a text field is being edited, so the filter field keeps the
    /// text services, or while the shortcuts sheet or an error is showing.
    private var servicesPhotoURL: URL? {
        guard let session = session(for: NSApp.keyWindow),
              !(session.window.firstResponder is NSText),
              !session.model.showShortcuts, session.model.errorMessage == nil, session.model.pendingDeletion == nil,
              session.rotation.errorMessage == nil else { return nil }
        return session.model.selectedPhoto?.url
    }

    /// AppKit passes this along the responder chain and then to the window's and the
    /// application's delegates, both of which are this object.
    @objc func validRequestor(forSendType sendType: NSPasteboard.PasteboardType?,
                              returnType: NSPasteboard.PasteboardType?) -> Any? {
        guard returnType == nil, let sendType, Self.serviceSendTypes.contains(sendType),
              servicesPhotoURL != nil else { return nil }
        return self
    }

    func writeSelection(to pboard: NSPasteboard, types: [NSPasteboard.PasteboardType]) -> Bool {
        guard let url = servicesPhotoURL else { return false }
        let wanted = types.filter(Self.serviceSendTypes.contains)
        guard !wanted.isEmpty else { return false }
        pboard.declareTypes(wanted, owner: nil)
        for type in wanted {
            if type == .fileURL { pboard.setString(url.absoluteString, forType: .fileURL) }
            else { pboard.setPropertyList([url.path], forType: type) }
        }
        return true
    }

    private func handle(_ event: NSEvent) -> Bool {
        guard let activeSession = session(for: NSApp.keyWindow) else { return false }
        let model = activeSession.model
        let window = activeSession.window
        let modifiers = event.modifierFlags.intersection([.command, .control, .option, .shift])
        if model.showShortcuts {
            if event.keyCode == 53 { model.showShortcuts = false; return true }
            return false
        }
        if model.errorMessage != nil || model.pendingDeletion != nil { return false }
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
    @objc private func newWindow() { _ = createWindow() }
    @objc private func newTab() {
        guard let activeSession else { return }
        _ = createWindow(tabOf: activeSession.window)
    }
    @objc private func closeTabOrWindow() { activeSession?.window.performClose(nil) }
    @objc private func previousTab(_ sender: NSMenuItem) { cycleTab(by: -1) }
    @objc private func nextTab(_ sender: NSMenuItem) { cycleTab(by: 1) }
    private func cycleTab(by offset: Int) {
        guard let group = activeSession?.window.tabGroup,
              let selected = group.selectedWindow,
              let index = group.windows.firstIndex(of: selected), group.windows.count > 1 else { return }
        let count = group.windows.count
        group.selectedWindow = group.windows[(index + offset + count) % count]
    }
    @objc private func selectNumberedTab(_ sender: NSMenuItem) {
        guard let group = activeSession?.window.tabGroup,
              group.windows.indices.contains(sender.tag) else { return }
        group.selectedWindow = group.windows[sender.tag]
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
    @objc private func openWithDefaultApp() {
        if let photo = model.selectedPhoto { NSWorkspace.shared.open(photo.url) }
    }
    @objc private func copySelection(_ sender: Any?) {
        if window.firstResponder is NSText {
            NSApp.sendAction(#selector(NSText.copy(_:)), to: nil, from: sender)
        } else if let photo = model.selectedPhoto {
            PhotoPasteboard.copyFile(photo.url)
        }
    }
    @objc private func pasteItems(_ sender: Any?) {
        if window.firstResponder is NSText {
            NSApp.sendAction(#selector(NSText.paste(_:)), to: nil, from: sender)
        } else if let folder = model.folder {
            model.transferPhotos(PhotoFileTransfer.fileURLs(on: .general), to: folder, mode: .copy)
        }
    }
    @objc private func moveItemsHere() {
        if let folder = model.folder {
            model.transferPhotos(PhotoFileTransfer.fileURLs(on: .general), to: folder, mode: .move)
        }
    }
    @objc private func copySelectedPathname() {
        if let photo = model.selectedPhoto { PhotoPasteboard.copyPathname(photo.url) }
    }
    @objc private func rotateLeft() { rotateSelected(.counterclockwise) }
    @objc private func rotateRight() { rotateSelected(.clockwise) }
    private func rotateSelected(_ direction: RotationDirection) {
        guard let session = activeSession, let url = session.model.selectedURL else { return }
        Task { await session.rotation.rotate(url, direction, in: session.model) }
    }
    @objc private func selectSortOrder(_ sender: NSMenuItem) {
        guard model.folder != nil, PhotoSort.allCases.indices.contains(sender.tag) else { return }
        model.sortOrder = PhotoSort.allCases[sender.tag]
    }
    @objc private func refreshSubfolders() {
        model.folder.flatMap(model.folderNode)?.refreshFolders()
    }
    @objc private func showFolderInFinder() {
        if let folder = model.folder { NSWorkspace.shared.activateFileViewerSelecting([folder]) }
    }
    @objc private func openFolderInFinder() {
        if let folder = model.folder { NSWorkspace.shared.open(folder) }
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
