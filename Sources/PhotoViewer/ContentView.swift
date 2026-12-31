import AppKit
import SwiftUI

struct ContentView: View {
    @ObservedObject var model: BrowserModel
    @ViewState private var showGridOptions = false
    @ViewState private var folderSidebarWidth = FolderSidebarLayout.defaultWidth
    @ViewState private var isDropTargeted = false
    @ObservedObject var rotation: PhotoRotationController

    var body: some View {
        let showsFolders = model.showFolderSidebar && !model.isFullScreen
        let sidebarWidth = folderSidebarWidth + FolderSidebarLayout.handleWidth
        HStack(spacing: 0) {
            // Collapse rather than remove the sidebar so it keeps its scroll position and filter.
            FolderSidebarView(model: model, width: $folderSidebarWidth, isActive: showsFolders)
                .frame(width: sidebarWidth)
                .frame(width: showsFolders ? sidebarWidth : 0, alignment: .leading)
                .clipped()
                .opacity(showsFolders ? 1 : 0)
                .allowsHitTesting(showsFolders)
                .disabled(!showsFolders)
                .accessibilityHidden(!showsFolders)

            VStack(spacing: 0) {
                if !model.isFullScreen { toolbar }
                folderContent
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .alert("Photo not rotated", isPresented: Binding(
                get: { rotation.errorMessage != nil },
                set: { if !$0 { rotation.errorMessage = nil } }
            )) {
                Button("OK") { rotation.errorMessage = nil }
            } message: {
                Text(rotation.errorMessage ?? "")
            }

            if model.showDetailsSidebar && !model.isFullScreen {
                Divider()
                detailsSidebar
                    .frame(width: FolderSidebarLayout.detailsWidth)
            }
        }
        .frame(minWidth: 700, minHeight: 470)
        .background(Color(nsColor: .windowBackgroundColor))
        .sheet(isPresented: $model.showShortcuts) { shortcutsSheet }
        .alert("Folder error", isPresented: Binding(
            get: { model.errorMessage != nil },
            set: { if !$0 { model.errorMessage = nil } }
        )) {
            Button("OK") { model.errorMessage = nil }
        } message: {
            Text(model.errorMessage ?? "")
        }
        // Each button answers, so dismissing the alert needs no setter.
        .alert(model.pendingDeletion?.title ?? "", isPresented: Binding(
            get: { model.pendingDeletion != nil },
            set: { _ in }
        ), presenting: model.pendingDeletion) { _ in
            Button("Delete", role: .destructive) { model.resolvePendingDeletion(delete: true) }
            Button("Cancel", role: .cancel) { model.resolvePendingDeletion(delete: false) }
        } message: { pending in
            Text(pending.message)
        }
    }

    private var toolbar: some View {
        HStack(spacing: 10) {
            Button { model.showFolderSidebar.toggle() } label: {
                Image(systemName: "sidebar.left")
            }
            .help("Toggle folders (⌘B)")
            .accessibilityLabel("Toggle folders")
            Divider().frame(height: 18)
            Button { model.showGrid() } label: { Image(systemName: "square.grid.3x3") }
                .help("Grid view (Space or G)")
                .disabled(model.folder == nil)
                .accessibilityLabel("Grid view")
            Button { model.openSelectedPhoto() } label: { Image(systemName: "photo") }
                .help("Photo view (Space or G)")
                .disabled(model.selectedPhoto == nil)
                .accessibilityLabel("Photo view")
            if let folder = model.folder {
                Text(folder.lastPathComponent)
                    .font(.headline)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .padding(.leading, 8)
            }
            Spacer(minLength: 12)
            if model.folder != nil && !model.isSingleView {
                Button { showGridOptions.toggle() } label: {
                    Image(systemName: "slider.horizontal.3")
                }
                .help("Grid options (S to switch sort, − / + to resize thumbnails)")
                .accessibilityLabel("Grid options")
                .popover(isPresented: $showGridOptions) {
                    VStack(alignment: .leading, spacing: 14) {
                        Picker("Sort", selection: $model.sortOrder) {
                            ForEach(PhotoSort.allCases) { option in
                                Text(option.title).tag(option)
                            }
                        }
                        HStack {
                            Text("Thumbnail size")
                            Slider(value: $model.thumbnailSize, in: 110...280)
                                .frame(width: 130)
                        }
                    }
                    .padding(18)
                    .frame(width: 295)
                }
            }
            Button { model.showDetailsSidebar.toggle() } label: {
                Image(systemName: "sidebar.right")
            }
            .help("Toggle details (⌘I)")
            .accessibilityLabel("Toggle details")
            Button { model.showShortcuts = true } label: {
                Image(systemName: "questionmark.circle")
            }
            .help("Keyboard shortcuts (?)")
            .accessibilityLabel("Keyboard shortcuts")
        }
        .buttonStyle(.borderless)
        .padding(.horizontal, 15)
        .frame(height: 44)
        .background(Color(nsColor: .windowBackgroundColor))
        .overlay(alignment: .bottom) { Divider() }
    }

    /// The open folder's photos, which accept photos dropped from Finder or another window.
    @ViewBuilder private var folderContent: some View {
        if let folder = model.folder {
            content
                .fileDropTarget(.folder(folder), isTargeted: $isDropTargeted) { urls, mode in
                    model.transferPhotos(urls, to: folder, mode: mode)
                }
                .overlay {
                    if isDropTargeted {
                        RoundedRectangle(cornerRadius: 6)
                            .strokeBorder(Color.accentColor, lineWidth: 3)
                            .padding(3)
                            .allowsHitTesting(false)
                    }
                }
        } else {
            content
        }
    }

    @ViewBuilder private var content: some View {
        if model.folder == nil {
            ContentUnavailableView("Choose a folder", systemImage: "photo.on.rectangle.angled", description:
                Text("Select a pinned folder or open one with ⌘O."))
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if model.isNotResponding && model.photos.isEmpty {
            ContentUnavailableView {
                Label("The folder is not responding", systemImage: "externaldrive.badge.exclamationmark")
            } description: {
                Text("Its drive or network may be slow or disconnected. Photos appear here if it answers.")
            } actions: {
                Button("Retry") { model.retry() }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if model.isLoading && model.photos.isEmpty {
            ProgressView("Loading photos…")
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if model.photos.isEmpty {
            ContentUnavailableView("No photos in this folder", systemImage: "photo", description:
                Text("Select another folder in the sidebar, or drag photos here."))
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .contentShape(Rectangle())
                .contextMenu { FolderContextMenu(model: model) }
        } else {
            ZStack {
                PhotoGridView(model: model, rotation: rotation, photos: model.photos,
                              thumbnailSize: model.thumbnailSize, imageRevision: model.imageRevision,
                              isSingleView: model.isSingleView)
                    .equatable()
                    .opacity(model.isSingleView || model.isFullScreen ? 0 : 1)
                    .allowsHitTesting(!model.isSingleView && !model.isFullScreen)
                // Only while shown: hidden behind the grid, it still re-ran on every model change
                // and cost about a third of each arrow key there.
                if model.isSingleView || model.isFullScreen {
                    PhotoViewerView(model: model, rotation: rotation)
                }
            }
        }
    }

    private var detailsSidebar: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("Details").font(.headline).padding(14)
            Divider()
            if let photo = model.selectedPhoto {
                PhotoDetailsView(photo: photo, captureDate: model.selectedCaptureDate)
            } else {
                Text("Select a photo to see its details.")
                    .foregroundStyle(.secondary)
                    .padding(14)
            }
            Spacer(minLength: 0)
        }
        .background(Color(nsColor: .controlBackgroundColor))
    }

    private var shortcutsSheet: some View {
        VStack(alignment: .leading, spacing: 18) {
            Text("Keyboard shortcuts").font(.title2.bold())
            Grid(alignment: .leading, horizontalSpacing: 35, verticalSpacing: 9) {
                shortcut("New window / tab", "⌘N / ⌘T")
                shortcut("Close tab or window", "⌘W")
                shortcut("Next / previous tab", "⌃Tab / ⌃⇧Tab")
                shortcut("Select tab 1–9", "⌘1–⌘9")
                shortcut("Show tab bar / all tabs", "⇧⌘T / ⇧⌘\\")
                shortcut("Minimize window / all", "⌘M / ⌥⌘M")
                shortcut("Hide Photo Viewer / others", "⌘H / ⌥⌘H")
                shortcut("Open folder", "⌘O")
                shortcut("Filter folders", "⌘F")
                shortcut("Open next / previous match", "↓ / ↑ in filter")
                shortcut("Keep folder / clear filter", "Return / Escape")
                shortcut("Switch grid / photo", "Space / G")
                shortcut("Move through photos", "← →")
                shortcut("Move through grid", "Arrow keys")
                shortcut("First / last photo", "Home / End")
                shortcut("Open selection / return to grid", "Return / Escape")
                shortcut("Toggle folders / details", "⌘B / ⌘I")
                shortcut("Switch sort order", "S")
                shortcut("Resize thumbnails in grid", "− / +")
                shortcut("Zoom photo in / out", "⌘+ / ⌘− or pinch")
                shortcut("Fit photo to window", "⌘0")
                shortcut("Actual size / fit", "Z")
                shortcut("Full screen", "⌃⌘F / F")
                shortcut("Rotate left / right", "⌘L / ⌘R")
                shortcut("Copy photo / as pathname", "⌘C / ⌥⌘C")
                shortcut("Paste / move photos into folder", "⌘V / ⌥⌘V")
                shortcut("Undo / redo moving or copying", "⌘Z / ⇧⌘Z")
                shortcut("Refresh folder", "⇧⌘R")
                shortcut("Show selection in Finder", "⌘⇧F")
                shortcut("Shortcuts", "?")
            }
            HStack {
                Toggle("Restore last position on launch", isOn: $model.restoreLastPosition)
                Spacer()
                Button("Done") { model.showShortcuts = false }
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(24)
        .frame(width: 460)
    }

    private func shortcut(_ action: String, _ key: String) -> some View {
        GridRow {
            Text(action)
            Text(key).foregroundStyle(.secondary).monospaced()
        }
    }
}

/// Takes the model's values it shows as properties instead of observing the model, so changes
/// it does not show, such as zoom, leave the grid alone. `model` is only used for actions. The
/// selection is not a property: cells read `GridSelection` themselves, so moving the selection
/// doesn't re-run this body, which compares every photo's id in the `ForEach`.
private struct PhotoGridView: View, Equatable {
    let model: BrowserModel
    let rotation: PhotoRotationController
    let photos: [Photo]
    let thumbnailSize: Double
    let imageRevision: Int
    let isSingleView: Bool
    @Environment(\.displayScale) private var displayScale
    @ViewState private var selectedOnEntry: URL?

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.model === rhs.model && lhs.rotation === rhs.rotation && lhs.photos == rhs.photos
            && lhs.thumbnailSize == rhs.thumbnailSize && lhs.imageRevision == rhs.imageRevision
            && lhs.isSingleView == rhs.isSingleView
    }

    var body: some View {
        GeometryReader { geometry in
            let layout = PhotoGridLayout(width: geometry.size.width, targetSize: thumbnailSize)
            let count = layout.columns
            let pixelSize = layout.pixelSize(displayScale: displayScale)
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: PhotoGridLayout.spacing), count: count), spacing: 16) {
                        ForEach(photos) { photo in
                            ThumbnailCell(photo: photo, selection: model.gridSelection,
                                          pixelSize: pixelSize, imageRevision: imageRevision,
                                          pipeline: model.imagePipeline) {
                                model.selectPhoto(photo.url)
                            } onOpen: {
                                model.selectPhoto(photo.url)
                                model.openSelectedPhoto()
                            } onTrash: {
                                model.trashPhotos([photo.url])
                            }
                            .equatable()
                            .contextMenu { PhotoContextMenu(photo: photo, model: model, rotation: rotation) }
                            .id(photo.id)
                        }
                    }
                    .padding(PhotoGridLayout.padding)
                }
                // Right-clicking between photos offers the folder's actions; cells have their own.
                .contextMenu { FolderContextMenu(model: model) }
                .background { ScrollToKeyboardSelection(selection: model.gridSelection, proxy: proxy) }
                .onAppear {
                    model.gridColumns = count
                    model.gridThumbnailPixelSize = pixelSize
                }
                .onAppear { model.photoViewDecodeSize = PhotoViewSizing.fitSize(in: geometry.size, isFullScreen: false) }
                .onChange(of: geometry.size) { _, size in
                    model.photoViewDecodeSize = PhotoViewSizing.fitSize(in: size, isFullScreen: false)
                }
                .onChange(of: count) { _, value in model.gridColumns = value }
                .onChange(of: pixelSize) { _, value in model.gridThumbnailPixelSize = value }
                .onChange(of: isSingleView) { _, isSingle in
                    if isSingle {
                        selectedOnEntry = model.selectedURL
                    } else if selectedOnEntry != model.selectedURL, let url = model.selectedURL {
                        proxy.scrollTo(url, anchor: .center)
                    }
                }
            }
        }
    }
}

/// Scrolls the grid to a selection the keyboard moved. A separate view, so reading the request
/// re-runs only this body.
private struct ScrollToKeyboardSelection: View {
    let selection: GridSelection
    let proxy: ScrollViewProxy

    var body: some View {
        Color.clear.onChange(of: selection.scrollRequest) { _, _ in
            if let url = selection.url {
                withAnimation(.easeOut(duration: 0.15)) { proxy.scrollTo(url, anchor: .center) }
            }
        }
    }
}

/// Highlights a selected cell. A modifier, so a selection change re-runs only this body in the
/// visible cells, not the cells' contents.
private struct SelectionHighlight: ViewModifier {
    let url: URL
    let selection: GridSelection

    func body(content: Content) -> some View {
        let selected = selection.url == url
        content
            .background(selected ? Color.accentColor.opacity(0.2) : .clear,
                        in: RoundedRectangle(cornerRadius: 7))
            .accessibilityAddTraits(selected ? [.isSelected] : [])
    }
}

/// Equal cells skip their body; the selection highlight updates on its own.
private struct ThumbnailCell: View, Equatable {
    let photo: Photo
    let selection: GridSelection
    let pixelSize: Int
    let imageRevision: Int
    let pipeline: ImagePipeline
    let onSelect: () -> Void
    let onOpen: () -> Void
    let onTrash: () -> Void
    @ViewState private var image: NSImage?
    /// What `image` shows, without its size: while a new thumbnail size decodes, the cell keeps
    /// showing the old one scaled, instead of flashing the placeholder.
    @ViewState private var imageContent: String?

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.photo == rhs.photo && lhs.selection === rhs.selection && lhs.pixelSize == rhs.pixelSize
            && lhs.imageRevision == rhs.imageRevision && lhs.pipeline === rhs.pipeline
    }

    private var content: String { "\(photo.url.path)|\(photo.signature.cacheIdentity)|\(imageRevision)" }

    var body: some View {
        let displayedImage = image ?? pipeline.cachedThumbnail(for: photo, maxPixel: pixelSize)
        VStack(spacing: 7) {
            ZStack {
                RoundedRectangle(cornerRadius: 5).fill(Color(nsColor: .quaternaryLabelColor).opacity(0.2))
                if let displayedImage {
                    Image(nsImage: displayedImage).resizable().scaledToFit()
                        .padding(3)
                } else {
                    Image(systemName: "photo").foregroundStyle(.tertiary)
                }
            }
            .aspectRatio(1, contentMode: .fit)
            Text(photo.name)
                .font(.caption)
                .lineLimit(2)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(PhotoGridLayout.cellPadding)
        .contentShape(Rectangle())
        // A click on a photo ends editing in the folder filter, so Space opens the photo
        // instead of typing into the field.
        .onTapGesture(count: 2) { endTextEditing(); onOpen() }
        .onTapGesture(count: 1) { endTextEditing(); onSelect() }
        .fileDragSource(photo.url, allowsMove: true, image: { displayedImage }, onStart: onSelect,
                        onTrash: { _ in onTrash() })
        .task(id: "\(content)|\(pixelSize)") {
            if imageContent != content { image = nil }
            let loaded = await pipeline.image(for: photo, maxPixel: pixelSize)
            if !Task.isCancelled, let loaded {
                image = loaded
                imageContent = content
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(photo.name)
        .modifier(SelectionHighlight(url: photo.url, selection: selection))
    }
}

/// Moves keyboard focus from a text field back to the window, where the app's shortcuts apply.
@MainActor func endTextEditing() {
    guard let window = NSApp.keyWindow, window.firstResponder is NSText else { return }
    window.makeFirstResponder(nil)
}
