import AppKit
import Combine
import Darwin
import Foundation

@MainActor
final class FolderWatcher {
    private var source: DispatchSourceFileSystemObject?
    private var descriptor: Int32 = -1
    private var revision = 0

    func watch(_ url: URL, onChange: @escaping () -> Void) {
        stop()
        let revision = revision
        Task {
            let descriptor = await VolumeIO.run(.check, on: url) { open(url.path, O_EVTONLY) }
            guard descriptor >= 0 else { return }
            guard self.revision == revision else { return Self.close(descriptor) }
            self.descriptor = descriptor
            let source = DispatchSource.makeFileSystemObjectSource(
                fileDescriptor: descriptor, eventMask: [.write, .delete, .rename], queue: .main
            )
            source.setEventHandler(handler: onChange)
            source.setCancelHandler { Self.close(descriptor) }
            self.source = source
            source.resume()
        }
    }

    /// Closing can wait for the drive too, so it isn't done on the main thread.
    nonisolated private static func close(_ descriptor: Int32) {
        DispatchQueue.global(qos: .utility).async { _ = Darwin.close(descriptor) }
    }

    func stop() {
        revision += 1
        source?.cancel()
        source = nil
        descriptor = -1
    }

    deinit { source?.cancel() }
}

/// The selection as the grid shows it. Views read it through Observation, so a change updates
/// only the views that read it: the two cells whose highlight changes and the scroll follower,
/// not the grid's body over every photo.
@MainActor @Observable
final class GridSelection {
    /// The selected photo, or nil while the grid is hidden behind the photo view, so moving
    /// through photos there doesn't touch the grid.
    fileprivate(set) var url: URL?
    /// Increases when the keyboard moved the selection and the grid should scroll to it.
    fileprivate(set) var scrollRequest = 0
}

@MainActor
final class BrowserModel: ObservableObject {
    @Published var roots: [FolderNode] = [] {
        didSet { folderTree.observe(roots) }
    }
    let folderTree = FolderTreeObserver()
    @Published var folder: URL?
    @Published var photos: [Photo] = [] {
        didSet {
            photoIndex = Dictionary(photos.enumerated().map { ($1.url, $0) }, uniquingKeysWith: { first, _ in first })
        }
    }
    @Published var selectedURL: URL? { didSet { updateGridSelection() } }
    @Published var selectedCaptureDate: Date?
    @Published var isSingleView = false { didSet { updateGridSelection() } }
    @Published var isFullScreen = false { didSet { updateGridSelection() } }
    let gridSelection = GridSelection()
    @Published var showFolderSidebar = true
    @Published var showDetailsSidebar = false
    @Published var showShortcuts = false
    @Published var folderSearchRequest = 0
    @Published var zoomToActualSize = false
    @Published var zoomScale = 1.0
    @Published var thumbnailSize: Double = 170
    @Published var gridThumbnailPixelSize = 384
    @Published var gridColumns = 4
    @Published var imageRevision = 0
    @Published var isLoading = false
    /// Whether the open folder has shown nothing for so long that its drive seems not to answer.
    /// A late answer still shows its photos.
    @Published private(set) var isNotResponding = false
    @Published var errorMessage: String?
    /// Photos waiting for the user to agree to delete them immediately, because their volume has
    /// no Trash.
    @Published var pendingDeletion: PendingDeletion?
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
    let imagePipeline: ImagePipeline
    let captureDates: CaptureDateCache
    private let watcher = FolderWatcher()
    private var fileChangeObserver: AnyCancellable?
    private var scanRevision = 0
    /// The file name `refresh(selecting:)` asked for, kept until a scan of the open folder
    /// completes, so a rescan that supersedes it, such as one the folder watcher starts for the
    /// same new file, still selects it.
    private var pendingSelectionName: String?
    private var folderSelectionRevision = 0
    private var folderToExpandIfEmpty: URL?
    /// Whether the open folder's last scan failed, so selecting it again retries.
    private var scanFailed = false
    private var wrapRevision = 0
    var onPinnedFoldersChanged: (([URL]) -> Void)?

    /// What the browser showed before the folder being opened, to go back to if that is gone.
    private struct Position {
        var folder: URL?
        var photos: [Photo]
        var selectedURL: URL?
        var isSingleView: Bool
    }

    /// Set from when a folder is asked for until its first scan answers.
    private struct Opening {
        let previous: Position
        /// Whether it reopens the last position at launch.
        let restoring: Bool
    }

    private var opening: Opening?
    /// Whether the folder from the last launch is still being reopened, so a folder opened from
    /// Finder meanwhile replaces it.
    var isRestoringPosition: Bool { opening?.restoring == true }
    /// Lists the photos in a folder. Runs off the main thread.
    typealias Scanner = @Sendable (URL, PhotoSort, CaptureDateCache) throws -> [Photo]
    private let scan: Scanner
    private let timeout: Duration
    private var scanTask: Task<Void, Never>?

    /// Expands or collapses a folder in the tree at the user's request.
    func toggleExpansion(of node: FolderNode) {
        if folderToExpandIfEmpty == node.url { folderToExpandIfEmpty = nil }
        node.toggleExpansion()
    }

    /// Each photo's position in `photos`, so selection lookups stay fast in large folders.
    private var photoIndex: [URL: Int] = [:]

    var selectedPhoto: Photo? { selectedURL.flatMap { photoIndex[$0] }.map { photos[$0] } }
    var selectedIndex: Int { selectedURL.flatMap { photoIndex[$0] } ?? 0 }
    var selectedDisplayDate: Date? { selectedCaptureDate ?? selectedPhoto?.modifiedAt }

    init(defaults: UserDefaults = .standard, restoreOnLaunch: Bool = true,
         imagePipeline: ImagePipeline? = nil, captureDates: CaptureDateCache = .shared,
         timeout: Duration = VolumeIO.timeout,
         scan: @escaping Scanner = { try PhotoCatalog.scan($0, sort: $1, captureDates: $2) }) {
        self.defaults = defaults
        self.timeout = timeout
        self.scan = scan
        self.imagePipeline = imagePipeline ?? .shared
        self.captureDates = captureDates
        restoreLastPosition = defaults.bool(forKey: "restoreLastPosition")
        sortOrder = PhotoSort(rawValue: defaults.string(forKey: "sortOrder") ?? "") ?? .filename
        roots = (defaults.stringArray(forKey: "favoriteFolders") ?? []).map {
            FolderNode(URL(fileURLWithPath: $0, isDirectory: true))
        }
        folderTree.observe(roots)
        fileChangeObserver = NotificationCenter.default.publisher(for: .imageFileDidChange, object: self.imagePipeline)
            .sink { [weak self] notification in
                guard let changes = notification.userInfo?["changes"] as? [ImageFileChange] else { return }
                MainActor.assumeIsolated { self?.filesDidChange(changes) }
            }
        if restoreOnLaunch && restoreLastPosition, let path = defaults.string(forKey: "lastFolder") {
            let url = URL(fileURLWithPath: path, isDirectory: true)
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
        Task {
            let folders = await FolderNode.folders(among: urls)
            guard folderSelectionRevision == revision else { return }
            guard let first = folders.first else {
                errorMessage = "No available folder was provided."
                return
            }
            folders.forEach(pin)
            activateFolder(first, restoring: false)
        }
    }

    func pin(_ url: URL) {
        let normalized = url.normalizedFolderURL
        guard !roots.contains(where: { $0.url == normalized }) else { return }
        roots.append(FolderNode(normalized))
        saveRoots()
    }

    /// The loaded sidebar node for `url`, if the tree has reached it.
    func folderNode(_ url: URL) -> FolderNode? {
        let target = url.normalizedFolderURL
        var pending = roots
        while let node = pending.popLast() {
            if node.url.normalizedFolderURL == target { return node }
            pending.append(contentsOf: node.children)
        }
        return nil
    }

    /// The window's undo manager, which file changes register with, so ⌘Z undoes them as in Finder.
    weak var undoManager: UndoManager?

    /// Moves or copies the photos among `urls` into `folder`, as a drop or Paste does. Files that
    /// are not photos, or are already in the folder, are left out. When `folder` is open, the
    /// first photo added is selected.
    func transferPhotos(_ urls: [URL], to folder: URL, mode: TransferMode) {
        Task {
            let outcome = await VolumeIO.run(.change, on: folder) {
                PhotoFileTransfer.transfer(urls, into: folder, mode: mode)
            }
            if let message = Self.message(for: outcome, sources: urls) { errorMessage = message }
            let moved = outcome.done.allSatisfy { if case .move = $0 { true } else { false } }
            registerUndo(outcome.undo, actionName: moved ? "Move" : "Copy")
            if let first = outcome.done.first?.result, folder.normalizedFolderURL == self.folder?.normalizedFolderURL {
                refresh(selecting: first.lastPathComponent)
            }
        }
    }

    nonisolated static func message(for outcome: PhotoFileTransfer.Outcome, sources: [URL]) -> String? {
        if !outcome.failures.isEmpty {
            return "Some photos were not moved or copied.\n" + outcome.failures.joined(separator: "\n")
        }
        if outcome.done.isEmpty, !sources.contains(where: PhotoFileTransfer.isPhoto) {
            return sources.count == 1 ? "Only photos can be added to a folder here." : "None of these files are photos."
        }
        return nil
    }

    /// Registers the steps that undo a file change. Undoing registers the steps that redo it.
    private func registerUndo(_ steps: [FileStep], actionName: String) {
        guard !steps.isEmpty, let undoManager else { return }
        undoManager.registerUndo(withTarget: self) { model in
            MainActor.assumeIsolated { model.performFileSteps(steps, actionName: actionName) }
        }
        undoManager.setActionName(actionName)
    }

    /// Runs undo or redo steps on the main thread: the opposite steps must register while the undo
    /// manager is undoing, or it would take them for a new change. They are moves and trashing,
    /// which are quick, except moving back across volumes.
    private func performFileSteps(_ steps: [FileStep], actionName: String) {
        let outcome = PhotoFileTransfer.perform(steps)
        if !outcome.failures.isEmpty {
            errorMessage = "Some files could not be put back.\n" + outcome.failures.joined(separator: "\n")
        }
        registerUndo(outcome.undo, actionName: actionName)
    }

    /// Moves photos to the Trash, as dragging them to the Dock's Trash does, so ⌘Z puts them back,
    /// as in Finder. Photos on a volume without a Trash are deleted immediately if the user agrees.
    func trashPhotos(_ urls: [URL]) {
        guard let first = urls.first else { return }
        Task {
            let outcome = await VolumeIO.run(.change, on: first) { PhotoFileTransfer.trash(urls) }
            registerUndo(outcome.undo, actionName: "Move to Trash")
            let failure = outcome.failures.isEmpty ? nil
                : "Some photos were not moved to the Trash.\n" + outcome.failures.joined(separator: "\n")
            if outcome.untrashable.isEmpty {
                if let failure { errorMessage = failure }
            } else {
                pendingDeletion = PendingDeletion(urls: outcome.untrashable, failureMessage: failure)
            }
        }
    }

    /// Answers the question whether to delete photos immediately: Delete deletes them, which can't
    /// be undone, and Cancel leaves them.
    func resolvePendingDeletion(delete: Bool) {
        guard let pending = pendingDeletion else { return }
        pendingDeletion = nil
        guard delete, let first = pending.urls.first else {
            if let failure = pending.failureMessage { errorMessage = failure }
            return
        }
        Task {
            let failures = await VolumeIO.run(.change, on: first) { PhotoFileTransfer.delete(pending.urls) }
            let messages = [pending.failureMessage,
                            failures.isEmpty ? nil : "Some photos were not deleted.\n" + failures.joined(separator: "\n")]
            let message = messages.compactMap { $0 }.joined(separator: "\n\n")
            if !message.isEmpty { errorMessage = message }
        }
    }

    /// Pins the folders among `urls`, as dropping them on the sidebar does.
    func pinFolders(_ urls: [URL]) {
        Task {
            let folders = await FolderNode.folders(among: urls)
            if folders.isEmpty {
                errorMessage = "Only folders can be pinned."
            }
            folders.forEach(pin)
        }
    }

    func unpin(_ url: URL) {
        let normalized = url.normalizedFolderURL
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

    /// Opens a folder at once, showing that it is loading, and reads it in the background. If it
    /// turns out to be gone, says so and goes back to the folder shown before.
    func selectFolder(_ url: URL, restoring: Bool = false) {
        let normalized = url.normalizedFolderURL
        folderSelectionRevision += 1
        // The open folder stays as it is: rescanning would empty and refill the grid. Refresh
        // Folder rescans on request. Bumping the revision above still drops a pending selection.
        // Selecting it again still says when it has gone, and retries a scan that failed.
        guard normalized == folder, !restoring else {
            activateFolder(normalized, restoring: restoring)
            return
        }
        isSingleView = false
        if isNotResponding { return retry() }
        // Its first scan is about to tell.
        guard opening == nil else { return }
        let revision = folderSelectionRevision
        let retry = scanFailed
        Task {
            let available = await VolumeIO.run(.open, on: normalized) { FolderNode.isDirectory(normalized) }
            guard folderSelectionRevision == revision, folder == normalized else { return }
            if !available { errorMessage = "This folder is not available." }
            else if retry { refresh() }
        }
    }

    private func activateFolder(_ normalized: URL, restoring: Bool) {
        // A folder that never finished opening is not worth going back to.
        let previous = opening?.previous
            ?? Position(folder: folder, photos: photos, selectedURL: selectedURL, isSingleView: isSingleView)
        opening = Opening(previous: previous, restoring: restoring)
        // A failed scan belongs to the folder it scanned, so selecting the new one again while it
        // scans doesn't restart its scan.
        scanFailed = false
        folderToExpandIfEmpty = restoring ? nil : normalized
        show(Position(folder: normalized, photos: [], selectedURL: nil,
                      isSingleView: restoring && isSingleView))
        refresh()
    }

    private func show(_ position: Position) {
        folder = position.folder
        if let folder { defaults.set(folder.path, forKey: "lastFolder") }
        errorMessage = nil
        zoomToActualSize = false
        zoomScale = 1
        photos = position.photos
        selectedURL = position.selectedURL
        selectedCaptureDate = nil
        pendingSelectionName = nil
        isSingleView = position.isSingleView
        if let folder {
            watcher.watch(folder) { [weak self] in self?.scheduleRefresh() }
        } else {
            watcher.stop()
        }
    }

    /// Goes back to what was shown before a folder that turned out to be gone.
    private func abandonOpening(_ opening: Opening) {
        folderToExpandIfEmpty = nil
        show(opening.previous)
        if !opening.restoring { errorMessage = "This folder is not available." }
        // Its files may have changed while it wasn't watched.
        if folder != nil { refresh() }
    }

    /// Another browser or a rotation changed files. Rescan if this browser shows an older version.
    private func filesDidChange(_ changes: [ImageFileChange]) {
        guard let folder else { return }
        // Normalize each parent folder once, and match files by name within this folder rather than
        // normalizing every photo.
        let folderURL = folder.normalizedFolderURL
        var parents: [URL: Bool] = [:]
        var shown: [String: FileSignature]?
        for change in changes {
            let parent = change.url.deletingLastPathComponent()
            let inFolder = parents[parent] ?? (parent.normalizedFolderURL == folderURL)
            parents[parent] = inFolder
            guard inFolder else { continue }
            if shown == nil {
                shown = Dictionary(photos.map { ($0.url.lastPathComponent, $0.signature) },
                                   uniquingKeysWith: { first, _ in first })
            }
            if shown?[change.url.lastPathComponent] != change.signature {
                scheduleRefresh(refreshingSubfolders: false)
                return
            }
        }
    }

    private func scheduleRefresh(refreshingSubfolders: Bool = true) {
        if refreshingSubfolders, let folder { roots.forEach { $0.refreshChildren(of: folder) } }
        // File systems can emit several events for one Finder operation.
        let revision = scanRevision + 1
        scanRevision = revision
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(250))
            if self.scanRevision == revision { self.refresh() }
        }
    }

    /// Rescans the folder. `selecting` is the file name of a photo to select once the scan finds
    /// it, such as one just copied in. A name, because the scan may spell the folder differently,
    /// such as through /private. A later rescan that supersedes this one selects it instead.
    func refresh(selecting: String? = nil) {
        guard let folder else { return }
        scanRevision += 1
        let revision = scanRevision
        if let selecting { pendingSelectionName = selecting }
        isLoading = true
        isNotResponding = false
        scanTask?.cancel()
        startScan(of: folder, revision: revision)
    }

    /// Reads a folder that is not responding again. The read under way keeps going, and whichever
    /// answers first is shown.
    func retry() {
        guard isNotResponding, let folder else { return }
        isNotResponding = false
        startScan(of: folder, revision: scanRevision)
    }

    private func startScan(of folder: URL, revision: Int) {
        let sort = sortOrder
        let captureDates = captureDates
        let scan = scan
        scanTask = Task {
            // A scan replaced by another before its turn is skipped, so clicking through folders on
            // a slow drive doesn't queue them all.
            let answer = await VolumeIO.runUnlessCancelled(.open, on: folder) {
                let result = Result { try scan(folder, sort, captureDates) }
                let available = (try? result.get()) != nil || FolderNode.isDirectory(folder)
                return (result: result, available: available)
            }
            guard let answer, scanRevision == revision, isLoading, self.folder == folder else { return }
            finishScan(answer.result, available: answer.available, of: folder)
        }
        let timeout = timeout
        Task {
            try? await Task.sleep(for: timeout)
            if scanRevision == revision, isLoading, photos.isEmpty { isNotResponding = true }
        }
    }

    private func finishScan(_ result: Result<[Photo], Error>, available: Bool, of folder: URL) {
        isLoading = false
        isNotResponding = false
        let opening = opening
        self.opening = nil
        if let opening, !available { return abandonOpening(opening) }
        let restoring = opening?.restoring == true
        let previous = selectedURL
        switch result {
        case .success(let photos):
            self.scanFailed = false
            if self.folderToExpandIfEmpty == folder {
                self.folderToExpandIfEmpty = nil
                if photos.isEmpty { self.roots.forEach { $0.expandFolder(folder) } }
            }
            let earlier = self.photos
            self.photos = photos
            self.invalidateChangedImages(from: earlier, to: photos)
            let copied = self.pendingSelectionName.flatMap { name in
                photos.first { $0.url.lastPathComponent == name }
            }
            self.pendingSelectionName = nil
            if restoring, let path = self.defaults.string(forKey: "lastPhoto") {
                self.selectedURL = photos.first { $0.url.path == path }?.url ?? photos.first?.url
                self.isSingleView = self.defaults.bool(forKey: "lastSingleView") && !photos.isEmpty
            } else {
                self.selectedURL = copied?.url
                    ?? previous.flatMap { self.photoIndex[$0] }.map { photos[$0].url } ?? photos.first?.url
            }
            if photos.isEmpty { self.isSingleView = false }
            if self.selectedURL != previous { self.resetZoom() }
            if copied != nil, !self.isSingleView {
                self.gridSelection.scrollRequest += 1
            }
            self.loadSelectedCaptureDate()
            self.savePosition()
        case .failure(let error):
            self.scanFailed = true
            self.folderToExpandIfEmpty = nil
            self.errorMessage = error.localizedDescription
            self.photos = []
            self.selectedURL = nil
        }
    }

    private func updateGridSelection() {
        let url = isSingleView || isFullScreen ? nil : selectedURL
        guard gridSelection.url != url else { return }
        gridSelection.url = url
        predecodeSelectedPhoto()
    }

    /// The photo view's pixel size at fit, reported by the grid, which has the same size.
    var photoViewDecodeSize: DecodeSize? {
        didSet { if photoViewDecodeSize != oldValue { predecodeSelectedPhoto() } }
    }

    /// The direction of the last step through photos, so the photo view decodes ahead that way.
    private(set) var stepDirection = 1
    /// Whether the last step came soon after the one before, as when an arrow key is held.
    private(set) var isSteppingQuickly = false
    private var lastStep: ContinuousClock.Instant?

    /// Decodes the photo selected in the grid at the photo view's size, so opening it shows it at
    /// once. Waits until the selection rests, so arrowing through the grid doesn't decode every
    /// photo it passes.
    private func predecodeSelectedPhoto() {
        predecode?.cancel()
        guard !isSingleView, !isFullScreen, let size = photoViewDecodeSize, let photo = selectedPhoto else { return }
        predecode = Task { [imagePipeline] in
            try? await Task.sleep(for: .milliseconds(100))
            guard !Task.isCancelled else { return }
            imagePipeline.prefetch([photo], size: size)
        }
    }

    private var predecode: Task<Void, Never>?

    func selectPhoto(_ url: URL) {
        guard photoIndex[url] != nil else { return }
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
        stepDirection = direction < 0 ? -1 : 1
        let now = ContinuousClock.now
        isSteppingQuickly = lastStep.map { now - $0 < .milliseconds(300) } ?? false
        lastStep = now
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
        gridSelection.scrollRequest += 1
    }

    func selectBoundaryPhoto(last: Bool) {
        guard let photo = last ? photos.last : photos.first else { return }
        selectPhoto(photo.url)
        if !isSingleView { gridSelection.scrollRequest += 1 }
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

    /// Drops cached images only for files that changed or disappeared in this folder.
    private func invalidateChangedImages(from earlier: [Photo], to current: [Photo]) {
        let signatures = Dictionary(current.map { ($0.url, $0.signature) }, uniquingKeysWith: { first, _ in first })
        imagePipeline.invalidate(earlier.compactMap { photo in
            signatures[photo.url] == photo.signature ? nil
                : ImageFileChange(url: photo.url, signature: signatures[photo.url])
        })
    }

    private func loadSelectedCaptureDate() {
        selectedCaptureDate = selectedPhoto?.capturedAt
        guard let photo = selectedPhoto, selectedCaptureDate == nil else { return }
        let captureDates = captureDates
        Task {
            let date = await VolumeIO.run(.metadata, on: photo.url) {
                captureDates.date(at: photo.url, signature: photo.signature)
            }
            if self.selectedURL == photo.url { self.selectedCaptureDate = date }
        }
    }

    private func savePosition() {
        defaults.set(selectedURL?.path, forKey: "lastPhoto")
        defaults.set(isSingleView, forKey: "lastSingleView")
    }
}

/// Photos that can't go to the Trash because their volume has none. Finder asks before deleting
/// them immediately, with its wording.
struct PendingDeletion: Equatable, Sendable {
    var urls: [URL]
    /// What went wrong with other photos, shown once the user has answered.
    var failureMessage: String?

    var title: String {
        urls.count == 1 ? "Are you sure you want to delete “\(urls[0].lastPathComponent)”?"
            : "Are you sure you want to delete these \(urls.count) items?"
    }

    var message: String {
        urls.count == 1 ? "This item will be deleted immediately. You can’t undo this action."
            : "These items will be deleted immediately. You can’t undo this action."
    }
}
