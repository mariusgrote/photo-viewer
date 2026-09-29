import AppKit
import Combine
import Darwin
import Foundation

struct FolderSearchResult: Identifiable {
    let url: URL
    let path: String

    var id: URL { url }
    var name: String { url.lastPathComponent }
}

enum FolderSearch {
    nonisolated static func find(_ query: String, under roots: [URL]) -> [FolderSearchResult] {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !term.isEmpty else { return [] }

        var results: [FolderSearchResult] = []
        var seen = Set<URL>()
        let keys: [URLResourceKey] = [.isDirectoryKey, .isSymbolicLinkKey]
        for root in roots {
            if Task.isCancelled { break }
            guard FolderNode.isDirectory(root) else { continue }
            let rootURL = root.resolvingSymlinksInPath().standardizedFileURL
            if rootURL.lastPathComponent.localizedStandardContains(term), seen.insert(rootURL).inserted {
                results.append(FolderSearchResult(url: rootURL, path: rootURL.path))
            }
            guard let enumerator = FileManager.default.enumerator(
                at: rootURL, includingPropertiesForKeys: keys,
                options: [.skipsHiddenFiles, .skipsPackageDescendants]
            ) else { continue }
            for case let url as URL in enumerator {
                if Task.isCancelled { break }
                guard let values = try? url.resourceValues(forKeys: Set(keys)), values.isDirectory == true,
                      values.isSymbolicLink != true else { continue }
                let normalized = url.standardizedFileURL
                if normalized.lastPathComponent.localizedStandardContains(term), seen.insert(normalized).inserted {
                    results.append(FolderSearchResult(url: normalized, path: normalized.path))
                }
            }
        }
        return results.sorted { $0.path.localizedStandardCompare($1.path) == .orderedAscending }
    }
}

@MainActor
final class FolderNode: ObservableObject, Identifiable {
    let url: URL
    @Published var children: [FolderNode] = []
    @Published private(set) var isExpanded = false
    @Published private(set) var isAvailable = true
    @Published private(set) var hasLoadedChildren = false
    @Published private(set) var isLoadingChildren = false
    private var needsReload = false
    private var loadRevision = 0

    init(_ url: URL) { self.url = url }
    nonisolated var id: URL { url }
    var name: String { url.lastPathComponent }

    func toggleExpansion() {
        isExpanded.toggle()
        if isExpanded { loadChildren() }
    }

    func loadChildren() {
        guard !hasLoadedChildren, !isLoadingChildren else { return }
        reloadChildren()
    }

    func refreshChildren(of folder: URL) {
        if url == folder, hasLoadedChildren { reloadChildren() }
        else { children.forEach { $0.refreshChildren(of: folder) } }
    }

    func refreshAvailability() {
        let url = url
        Task.detached(priority: .utility) {
            let available = Self.isDirectory(url)
            await MainActor.run {
                self.isAvailable = available
                if available, self.isExpanded { self.loadChildren() }
            }
        }
        children.forEach { $0.refreshAvailability() }
    }

    private func reloadChildren() {
        guard !isLoadingChildren else {
            needsReload = true
            return
        }
        isLoadingChildren = true
        loadRevision += 1
        let revision = loadRevision
        let url = url
        Task.detached(priority: .utility) {
            let keys: Set<URLResourceKey> = [.isDirectoryKey]
            let urls = try? FileManager.default.contentsOfDirectory(
                at: url, includingPropertiesForKeys: Array(keys), options: [.skipsHiddenFiles]
            )
            let folders = urls?.filter { (try? $0.resourceValues(forKeys: keys).isDirectory) == true }
                .sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
            await MainActor.run {
                guard self.loadRevision == revision else { return }
                self.isLoadingChildren = false
                self.isAvailable = folders != nil
                if let folders {
                    let existing = Dictionary(uniqueKeysWithValues: self.children.map { ($0.url, $0) })
                    self.children = folders.map { existing[$0] ?? FolderNode($0) }
                    self.hasLoadedChildren = true
                    if folders.isEmpty { self.isExpanded = false }
                }
                if self.needsReload {
                    self.needsReload = false
                    self.reloadChildren()
                }
            }
        }
    }

    nonisolated static func isDirectory(_ url: URL) -> Bool {
        var isDirectory: ObjCBool = false
        return url.isFileURL && FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory)
            && isDirectory.boolValue
    }
}

@MainActor
final class FolderWatcher {
    private var source: DispatchSourceFileSystemObject?
    private var descriptor: Int32 = -1
    private var revision = 0

    func watch(_ url: URL, onChange: @escaping () -> Void) {
        stop()
        let revision = revision
        Task.detached(priority: .utility) {
            let descriptor = open(url.path, O_EVTONLY)
            await MainActor.run {
                guard self.revision == revision else {
                    if descriptor >= 0 { close(descriptor) }
                    return
                }
                guard descriptor >= 0 else { return }
                self.descriptor = descriptor
                let source = DispatchSource.makeFileSystemObjectSource(
                    fileDescriptor: descriptor, eventMask: [.write, .delete, .rename], queue: .main
                )
                source.setEventHandler(handler: onChange)
                source.setCancelHandler { close(descriptor) }
                self.source = source
                source.resume()
            }
        }
    }

    func stop() {
        revision += 1
        source?.cancel()
        source = nil
        descriptor = -1
    }

    deinit { source?.cancel() }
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
    @Published var folderSearchRequest = 0
    @Published var zoomToActualSize = false
    @Published var zoomScale = 1.0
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
    private var folderSelectionRevision = 0
    private var wrapRevision = 0
    var onPinnedFoldersChanged: (([URL]) -> Void)?

    var selectedPhoto: Photo? { photos.first { $0.url == selectedURL } }
    var selectedIndex: Int { photos.firstIndex { $0.url == selectedURL } ?? 0 }
    var selectedDisplayDate: Date? { selectedCaptureDate ?? selectedPhoto?.modifiedAt }

    init(defaults: UserDefaults = .standard, restoreOnLaunch: Bool = true) {
        self.defaults = defaults
        restoreLastPosition = defaults.bool(forKey: "restoreLastPosition")
        sortOrder = PhotoSort(rawValue: defaults.string(forKey: "sortOrder") ?? "") ?? .filename
        roots = (defaults.stringArray(forKey: "favoriteFolders") ?? []).map { FolderNode(URL(fileURLWithPath: $0)) }
        if restoreOnLaunch && restoreLastPosition, let path = defaults.string(forKey: "lastFolder") {
            let url = URL(fileURLWithPath: path)
            selectFolder(url, restoring: true)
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
        folderSelectionRevision += 1
        let revision = folderSelectionRevision
        Task.detached(priority: .userInitiated) {
            let folders = urls.map(\.standardizedFileURL).filter { FolderNode.isDirectory($0) }
            await MainActor.run {
                guard self.folderSelectionRevision == revision else { return }
                guard let first = folders.first else {
                    self.errorMessage = "No available folder was provided."
                    return
                }
                folders.forEach(self.pin)
                self.activateFolder(first, restoring: false)
            }
        }
    }

    func pin(_ url: URL) {
        let normalized = url.standardizedFileURL
        guard !roots.contains(where: { $0.url == normalized }) else { return }
        roots.append(FolderNode(normalized))
        saveRoots()
    }

    func unpin(_ url: URL) {
        let normalized = url.standardizedFileURL
        roots.removeAll { $0.url == normalized }
        saveRoots()
    }

    private func saveRoots() {
        defaults.set(roots.map { $0.url.path }, forKey: "favoriteFolders")
        onPinnedFoldersChanged?(roots.map(\.url))
    }

    func syncPinnedFolders(_ urls: [URL]) {
        let existing = Dictionary(uniqueKeysWithValues: roots.map { ($0.url, $0) })
        roots = urls.map { existing[$0] ?? FolderNode($0) }
    }

    func selectFolder(_ url: URL, restoring: Bool = false) {
        let normalized = url.standardizedFileURL
        folderSelectionRevision += 1
        let revision = folderSelectionRevision
        Task.detached(priority: .userInitiated) {
            let available = FolderNode.isDirectory(normalized)
            await MainActor.run {
                guard self.folderSelectionRevision == revision else { return }
                if available { self.activateFolder(normalized, restoring: restoring) }
                else if !restoring { self.errorMessage = "This folder is not available." }
            }
        }
    }

    private func activateFolder(_ normalized: URL, restoring: Bool) {
        folder = normalized
        defaults.set(normalized.path, forKey: "lastFolder")
        errorMessage = nil
        zoomToActualSize = false
        zoomScale = 1
        ImagePipeline.shared.clear()
        imageRevision += 1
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
                    if self.photos != photos {
                        ImagePipeline.shared.clear()
                        self.imageRevision += 1
                    }
                    self.photos = photos
                    if restoring, let path = self.defaults.string(forKey: "lastPhoto") {
                        self.selectedURL = photos.first { $0.url.path == path }?.url ?? photos.first?.url
                        self.isSingleView = self.defaults.bool(forKey: "lastSingleView") && !photos.isEmpty
                    } else {
                        self.selectedURL = photos.first { $0.url == previous }?.url ?? photos.first?.url
                    }
                    if photos.isEmpty { self.isSingleView = false }
                    if self.selectedURL != previous { self.resetZoom() }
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
        if selectedURL != url { resetZoom() }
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
        resetZoom()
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

    func toggleZoom() {
        zoomToActualSize.toggle()
        zoomScale = 1
    }

    func zoomIn() { zoomScale = min(8, zoomScale * 1.25) }

    func zoomOut() {
        zoomScale = max(zoomToActualSize ? 0.25 : 1, zoomScale / 1.25)
    }

    func setZoomScale(_ scale: Double) {
        zoomScale = min(8, max(zoomToActualSize ? 0.25 : 1, scale))
    }

    func resetZoom() {
        zoomToActualSize = false
        zoomScale = 1
    }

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
