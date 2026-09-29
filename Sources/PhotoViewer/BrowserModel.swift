import AppKit
import Combine
import Darwin
import Foundation

final class FolderNode: ObservableObject, Identifiable {
    let url: URL
    @Published var children: [FolderNode] = []
    @Published var isExpanded = false
    private var didLoad = false

    init(_ url: URL) { self.url = url }
    var id: URL { url }
    var name: String { url.lastPathComponent }
    var isAvailable: Bool { FileManager.default.fileExists(atPath: url.path) }

    func loadChildren() {
        guard !didLoad, isAvailable else { return }
        didLoad = true
        reloadChildren()
    }

    func refreshChildren(of folder: URL) {
        if url == folder, didLoad { reloadChildren() }
        else { children.forEach { $0.refreshChildren(of: folder) } }
    }

    func refreshAvailability() {
        objectWillChange.send()
        children.forEach { $0.refreshAvailability() }
    }

    private func reloadChildren() {
        let keys: Set<URLResourceKey> = [.isDirectoryKey]
        let urls = (try? FileManager.default.contentsOfDirectory(
            at: url, includingPropertiesForKeys: Array(keys), options: [.skipsHiddenFiles]
        )) ?? []
        let existing = Dictionary(uniqueKeysWithValues: children.map { ($0.url, $0) })
        children = urls.filter { (try? $0.resourceValues(forKeys: keys).isDirectory) == true }
            .sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
            .map { existing[$0] ?? FolderNode($0) }
    }
}

final class FolderWatcher {
    private var source: DispatchSourceFileSystemObject?
    private var descriptor: Int32 = -1

    func watch(_ url: URL, onChange: @escaping () -> Void) {
        stop()
        descriptor = open(url.path, O_EVTONLY)
        guard descriptor >= 0 else { return }
        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: descriptor, eventMask: [.write, .delete, .rename], queue: .main
        )
        source.setEventHandler(handler: onChange)
        source.setCancelHandler { [descriptor] in close(descriptor) }
        self.source = source
        source.resume()
    }

    func stop() {
        source?.cancel()
        source = nil
        descriptor = -1
    }

    deinit { stop() }
}

@MainActor
final class BrowserModel: ObservableObject {
    @Published var roots: [FolderNode] = []
    @Published var folder: URL?
    @Published var photos: [Photo] = []
    @Published var selectedURL: URL?
    @Published var selectedCaptureDate: Date?
    @Published var isSingleView = false
    @Published var isFullScreen = false
    @Published var showFolderSidebar = true
    @Published var showDetailsSidebar = false
    @Published var showShortcuts = false
    @Published var zoomToActualSize = false
    @Published var thumbnailSize: Double = 170
    @Published var gridColumns = 4
    @Published var keyboardSelectionRevision = 0
    @Published var imageRevision = 0
    @Published var isLoading = false
    @Published var errorMessage: String?
    @Published var wrapMessage: String?
    @Published var restoreLastPosition: Bool {
        didSet { defaults.set(restoreLastPosition, forKey: "restoreLastPosition") }
    }
    @Published var sortOrder: PhotoSort {
        didSet {
            defaults.set(sortOrder.rawValue, forKey: "sortOrder")
            refresh()
        }
    }

    private let defaults: UserDefaults
    private let watcher = FolderWatcher()
    private var scanRevision = 0
    private var wrapRevision = 0

    var selectedPhoto: Photo? { photos.first { $0.url == selectedURL } }
    var selectedIndex: Int { photos.firstIndex { $0.url == selectedURL } ?? 0 }
    var selectedDisplayDate: Date? { selectedCaptureDate ?? selectedPhoto?.modifiedAt }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        restoreLastPosition = defaults.bool(forKey: "restoreLastPosition")
        sortOrder = PhotoSort(rawValue: defaults.string(forKey: "sortOrder") ?? "") ?? .filename
        roots = (defaults.stringArray(forKey: "favoriteFolders") ?? []).map { FolderNode(URL(fileURLWithPath: $0)) }
        if restoreLastPosition, let path = defaults.string(forKey: "lastFolder") {
            let url = URL(fileURLWithPath: path)
            if FileManager.default.fileExists(atPath: url.path) {
                selectFolder(url, restoring: true)
            }
        }
    }

    func openFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.prompt = "Open"
        panel.begin { [weak self] response in
            guard response == .OK, let url = panel.url else { return }
            Task { @MainActor in
                self?.openFolders([url])
            }
        }
    }

    func openFolders(_ urls: [URL]) {
        let folders = urls.map(\.standardizedFileURL).filter { url in
            var isDirectory: ObjCBool = false
            return url.isFileURL && FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory)
                && isDirectory.boolValue
        }
        guard !folders.isEmpty else {
            errorMessage = "No available folder was provided."
            return
        }
        folders.forEach(pin)
        selectFolder(folders[0])
    }

    func pin(_ url: URL) {
        let normalized = url.standardizedFileURL
        guard !roots.contains(where: { $0.url == normalized }) else { return }
        roots.append(FolderNode(normalized))
        saveRoots()
    }

    func unpin(_ url: URL) {
        roots.removeAll { $0.url == url }
        saveRoots()
    }

    private func saveRoots() {
        defaults.set(roots.map { $0.url.path }, forKey: "favoriteFolders")
    }

    func selectFolder(_ url: URL, restoring: Bool = false) {
        let normalized = url.standardizedFileURL
        var isDirectory: ObjCBool = false
        guard normalized.isFileURL,
              FileManager.default.fileExists(atPath: normalized.path, isDirectory: &isDirectory),
              isDirectory.boolValue else {
            errorMessage = "This folder is not available."
            return
        }
        folder = normalized
        defaults.set(normalized.path, forKey: "lastFolder")
        errorMessage = nil
        zoomToActualSize = false
        photos = []
        selectedURL = nil
        selectedCaptureDate = nil
        if !restoring { isSingleView = false }
        watcher.watch(normalized) { [weak self] in
            self?.scheduleRefresh()
        }
        refresh(restoring: restoring)
    }

    private func scheduleRefresh() {
        if let folder { roots.forEach { $0.refreshChildren(of: folder) } }
        // File systems can emit several events for one Finder operation.
        let revision = scanRevision + 1
        scanRevision = revision
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(250))
            if self.scanRevision == revision { self.refresh() }
        }
    }

    func refresh(restoring: Bool = false) {
        guard let folder else { return }
        scanRevision += 1
        let revision = scanRevision
        let sort = sortOrder
        let previous = selectedURL
        isLoading = true
        Task.detached(priority: .userInitiated) {
            let result = Result { try PhotoCatalog.scan(folder, sort: sort) }
            await MainActor.run {
                guard self.scanRevision == revision, self.folder == folder else { return }
                self.isLoading = false
                switch result {
                case .success(let photos):
                    ImagePipeline.shared.clear()
                    self.imageRevision += 1
                    self.photos = photos
                    if restoring, let path = self.defaults.string(forKey: "lastPhoto") {
                        self.selectedURL = photos.first { $0.url.path == path }?.url ?? photos.first?.url
                        self.isSingleView = self.defaults.bool(forKey: "lastSingleView") && !photos.isEmpty
                    } else {
                        self.selectedURL = photos.first { $0.url == previous }?.url ?? photos.first?.url
                    }
                    if photos.isEmpty { self.isSingleView = false }
                    self.loadSelectedCaptureDate()
                    self.savePosition()
                case .failure(let error):
                    self.errorMessage = error.localizedDescription
                    self.photos = []
                    self.selectedURL = nil
                }
            }
        }
    }

    func selectPhoto(_ url: URL) {
        guard photos.contains(where: { $0.url == url }) else { return }
        selectedURL = url
        loadSelectedCaptureDate()
        savePosition()
    }

    func openSelectedPhoto() {
        guard selectedPhoto != nil else { return }
        isSingleView = true
        savePosition()
    }

    func showGrid() {
        isSingleView = false
        zoomToActualSize = false
        savePosition()
    }

    func toggleView() {
        if isSingleView { showGrid() } else { openSelectedPhoto() }
    }

    func advance(_ direction: Int) {
        guard let next = PhotoCatalog.nextIndex(current: selectedIndex, count: photos.count, direction: direction) else { return }
        selectPhoto(photos[next.index].url)
        if next.wrapped {
            wrapRevision += 1
            let revision = wrapRevision
            wrapMessage = direction > 0 ? "Back to first photo" : "At last photo"
            Task { @MainActor in
                try? await Task.sleep(for: .seconds(1.5))
                if self.wrapRevision == revision { self.wrapMessage = nil }
            }
        }
    }

    func moveGridSelection(_ delta: Int) {
        guard !photos.isEmpty else { return }
        let target = min(max(selectedIndex + delta, 0), photos.count - 1)
        selectPhoto(photos[target].url)
        keyboardSelectionRevision += 1
    }

    func selectBoundaryPhoto(last: Bool) {
        guard let photo = last ? photos.last : photos.first else { return }
        selectPhoto(photo.url)
        if !isSingleView { keyboardSelectionRevision += 1 }
    }

    func adjustThumbnailSize(by amount: Double) {
        thumbnailSize = min(280, max(110, thumbnailSize + amount))
    }

    func toggleSortOrder() {
        sortOrder = sortOrder == .filename ? .captureDate : .filename
    }

    func toggleZoom() { zoomToActualSize.toggle() }

    func refreshFolderAvailability() {
        roots.forEach { $0.refreshAvailability() }
    }

    private func loadSelectedCaptureDate() {
        selectedCaptureDate = selectedPhoto?.capturedAt
        guard let selectedURL, selectedCaptureDate == nil else { return }
        Task.detached(priority: .utility) {
            let date = PhotoCatalog.captureDate(at: selectedURL)
            await MainActor.run {
                if self.selectedURL == selectedURL { self.selectedCaptureDate = date }
            }
        }
    }

    private func savePosition() {
        defaults.set(selectedURL?.path, forKey: "lastPhoto")
        defaults.set(isSingleView, forKey: "lastSingleView")
    }
}
