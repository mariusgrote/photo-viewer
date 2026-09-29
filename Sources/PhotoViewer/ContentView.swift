import AppKit
import SwiftUI

struct ContentView: View {
    @ObservedObject var model: BrowserModel
    @State private var showGridOptions = false
    @State private var folderSidebarWidth: CGFloat = 245
    @State private var folderQuery = ""
    @State private var folderMatches: [FolderSearchResult] = []
    @State private var isSearchingFolders = false
    @FocusState private var folderSearchFocused: Bool

    var body: some View {
        HStack(spacing: 0) {
            if model.showFolderSidebar && !model.isFullScreen {
                folderSidebar
                    .frame(width: folderSidebarWidth)
                FolderSidebarResizeHandle(width: $folderSidebarWidth)
                    .frame(width: 8)
                    .accessibilityLabel("Resize folders sidebar")
            }

            VStack(spacing: 0) {
                if !model.isFullScreen { toolbar }
                content
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            if model.showDetailsSidebar && !model.isFullScreen {
                Divider()
                detailsSidebar
                    .frame(width: 260)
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
        .onChange(of: model.folderSearchRequest) { _, _ in folderSearchFocused = true }
        .task(id: FolderSearchInput(query: folderQuery, roots: model.roots.map(\.url))) {
            let query = folderQuery.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !query.isEmpty else {
                folderMatches = []
                isSearchingFolders = false
                return
            }
            folderMatches = []
            isSearchingFolders = true
            try? await Task.sleep(for: .milliseconds(180))
            guard !Task.isCancelled else { return }
            let roots = model.roots.map(\.url)
            let search = Task.detached(priority: .userInitiated) {
                FolderSearch.find(query, under: roots)
            }
            let matches = await withTaskCancellationHandler {
                await search.value
            } onCancel: {
                search.cancel()
            }
            guard !Task.isCancelled else { return }
            folderMatches = matches
            isSearchingFolders = false
        }
    }

    private var folderSidebar: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("Folders").font(.headline)
                Spacer()
                Button(action: model.openFolder) {
                    Image(systemName: "plus")
                }
                .help("Open and pin a folder (⌘O)")
                .buttonStyle(.borderless)
                .accessibilityLabel("Open folder")
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 13)
            Divider()
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("Search folders", text: $folderQuery)
                    .textFieldStyle(.plain)
                    .focused($folderSearchFocused)
                    .accessibilityLabel("Search folders")
                    .onSubmit {
                        if let first = folderMatches.first {
                            model.selectFolder(first.url)
                            folderSearchFocused = false
                        }
                    }
                    .onExitCommand {
                        folderQuery = ""
                        folderSearchFocused = false
                    }
                if !folderQuery.isEmpty {
                    Button {
                        folderQuery = ""
                        folderSearchFocused = true
                    } label: {
                        Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Clear folder search")
                }
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 6)
            .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 7))
            .padding(.horizontal, 9)
            .padding(.vertical, 8)
            Divider()
            if folderQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 2) {
                        ForEach(model.roots) { root in
                            FolderTreeRow(node: root, model: model, isRoot: true, depth: 0)
                        }
                    }
                    .padding(8)
                }
            } else if isSearchingFolders {
                ProgressView("Searching folders…")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if folderMatches.isEmpty {
                Text("No matching folders")
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 2) {
                        ForEach(folderMatches) { match in
                            Button { model.selectFolder(match.url) } label: {
                                VStack(alignment: .leading, spacing: 2) {
                                    Label(match.name, systemImage: "folder")
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                    Text(match.path)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(6)
                                .contentShape(Rectangle())
                                .background(model.folder == match.url ? Color.accentColor.opacity(0.18) : .clear,
                                            in: RoundedRectangle(cornerRadius: 5))
                            }
                            .buttonStyle(.plain)
                            .help(match.path)
                        }
                    }
                    .padding(8)
                }
            }
            if model.roots.isEmpty {
                Text("Pin folders for quick access.")
                    .foregroundStyle(.secondary)
                    .font(.callout)
                    .padding(14)
            }
        }
        .background(Color(nsColor: .controlBackgroundColor))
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

    @ViewBuilder private var content: some View {
        if model.folder == nil {
            ContentUnavailableView("Choose a folder", systemImage: "photo.on.rectangle.angled", description:
                Text("Select a pinned folder or open one with ⌘O."))
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if model.isLoading && model.photos.isEmpty {
            ProgressView("Loading photos…")
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if model.photos.isEmpty {
            ContentUnavailableView("No photos in this folder", systemImage: "photo", description:
                Text("Select another folder in the sidebar."))
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ZStack {
                PhotoGridView(model: model)
                    .opacity(model.isSingleView || model.isFullScreen ? 0 : 1)
                    .allowsHitTesting(!model.isSingleView && !model.isFullScreen)
                PhotoViewerView(model: model)
                    .opacity(model.isSingleView || model.isFullScreen ? 1 : 0)
                    .allowsHitTesting(model.isSingleView || model.isFullScreen)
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
                shortcut("Open folder", "⌘O")
                shortcut("Search folders", "⌘F")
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
                shortcut("Refresh folder", "⌘R")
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

private struct FolderSearchInput: Hashable {
    let query: String
    let roots: [URL]
}

private struct FolderSidebarResizeHandle: NSViewRepresentable {
    @Binding var width: CGFloat

    func makeNSView(context: Context) -> ResizeHandleView {
        ResizeHandleView()
    }

    func updateNSView(_ view: ResizeHandleView, context: Context) {
        let widthBinding = $width
        view.currentWidth = width
        view.onResize = { widthBinding.wrappedValue = min(max($0, 180), 420) }
        view.onReset = { widthBinding.wrappedValue = 245 }
    }
}

private final class ResizeHandleView: NSView {
    var currentWidth: CGFloat = 245
    var onResize: ((CGFloat) -> Void)?
    var onReset: (() -> Void)?
    private var dragStartX: CGFloat?
    private var dragStartWidth: CGFloat = 245

    override func draw(_ dirtyRect: NSRect) {
        NSColor.separatorColor.setFill()
        NSRect(x: (bounds.width - 1) / 2, y: 0, width: 1, height: bounds.height).fill()
    }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: .resizeLeftRight)
    }

    override func mouseDown(with event: NSEvent) {
        if event.clickCount == 2 {
            onReset?()
            dragStartX = nil
            return
        }
        dragStartX = event.locationInWindow.x
        dragStartWidth = currentWidth
        NSCursor.resizeLeftRight.set()
    }

    override func mouseDragged(with event: NSEvent) {
        guard let dragStartX else { return }
        onResize?(dragStartWidth + event.locationInWindow.x - dragStartX)
        NSCursor.resizeLeftRight.set()
    }

    override func mouseUp(with event: NSEvent) {
        dragStartX = nil
    }
}

private struct FolderTreeRow: View {
    @ObservedObject var node: FolderNode
    @ObservedObject var model: BrowserModel
    let isRoot: Bool
    let depth: Int

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 3) {
                if node.isAvailable && (!node.hasLoadedChildren || !node.children.isEmpty) {
                    Button {
                        node.toggleExpansion()
                    } label: {
                        Image(systemName: node.isExpanded ? "chevron.down" : "chevron.right")
                            .font(.system(size: 10, weight: .semibold))
                            .frame(width: 16, height: 22)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(node.isExpanded ? "Collapse \(node.name)" : "Expand \(node.name)")
                } else {
                    Color.clear.frame(width: 16, height: 22)
                }
                Button { model.selectFolder(node.url) } label: {
                    HStack(spacing: 6) {
                        Image(systemName: node.isAvailable ? "folder" : "folder.badge.questionmark")
                            .foregroundStyle(node.isAvailable ? .secondary : .tertiary)
                        Text(node.name).lineLimit(1).truncationMode(.middle)
                        Spacer(minLength: 0)
                    }
                    .padding(.vertical, 4)
                    .padding(.horizontal, 5)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                    .background(model.folder == node.url ? Color.accentColor.opacity(0.18) : .clear,
                                in: RoundedRectangle(cornerRadius: 5))
                }
                .buttonStyle(.plain)
                .disabled(!node.isAvailable)
                .contextMenu {
                    if isRoot {
                        Button("Remove Pinned Folder") { model.unpin(node.url) }
                    }
                    Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([node.url]) }
                        .disabled(!node.isAvailable)
                }
            }
            .padding(.leading, CGFloat(depth) * 17)
            if node.isExpanded {
                if node.isLoadingChildren {
                    HStack(spacing: 3) {
                        Color.clear.frame(width: 16, height: 22)
                        HStack(spacing: 6) {
                            ProgressView()
                                .controlSize(.small)
                                .frame(width: 16, height: 16)
                            Text("Loading folders…")
                                .lineLimit(1)
                            Spacer(minLength: 0)
                        }
                        .padding(.vertical, 4)
                        .padding(.horizontal, 5)
                    }
                    .padding(.leading, CGFloat(depth + 1) * 17)
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel("Loading folders")
                }
                ForEach(node.children) { child in
                    FolderTreeRow(node: child, model: model, isRoot: false, depth: depth + 1)
                }
            }
        }
    }
}

private struct PhotoGridView: View {
    @ObservedObject var model: BrowserModel
    @State private var selectedOnEntry: URL?

    var body: some View {
        GeometryReader { geometry in
            let count = max(1, Int((geometry.size.width - 30) / (model.thumbnailSize + 16)))
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 12), count: count), spacing: 16) {
                        ForEach(model.photos) { photo in
                            ThumbnailCell(photo: photo, selected: model.selectedURL == photo.url,
                                          size: model.thumbnailSize, imageRevision: model.imageRevision) {
                                model.selectPhoto(photo.url)
                            } onOpen: {
                                model.selectPhoto(photo.url)
                                model.openSelectedPhoto()
                            }
                            .id(photo.id)
                        }
                    }
                    .padding(16)
                }
                .onAppear { model.gridColumns = count }
                .onChange(of: count) { _, value in model.gridColumns = value }
                .onChange(of: model.keyboardSelectionRevision) { _, _ in
                    if !model.isSingleView, let url = model.selectedURL {
                        withAnimation(.easeOut(duration: 0.15)) { proxy.scrollTo(url, anchor: .center) }
                    }
                }
                .onChange(of: model.isSingleView) { _, isSingle in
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

private struct ThumbnailCell: View {
    let photo: Photo
    let selected: Bool
    let size: Double
    let imageRevision: Int
    let onSelect: () -> Void
    let onOpen: () -> Void
    @State private var image: NSImage?

    var body: some View {
        let displayedImage = image ?? ImagePipeline.shared.cachedImage(at: photo.url, maxPixel: Int(size * 2))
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
            .frame(height: size)
            Text(photo.name)
                .font(.caption)
                .lineLimit(2)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(5)
        .background(selected ? Color.accentColor.opacity(0.2) : .clear,
                    in: RoundedRectangle(cornerRadius: 7))
        .contentShape(Rectangle())
        .onTapGesture(count: 2, perform: onOpen)
        .onTapGesture(count: 1, perform: onSelect)
        .task(id: "\(photo.url.path)|\(Int(size))|\(imageRevision)") {
            image = nil
            let loaded = await ImagePipeline.shared.image(at: photo.url, maxPixel: Int(size * 2))
            if !Task.isCancelled { image = loaded }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(photo.name)
        .accessibilityAddTraits(selected ? [.isSelected] : [])
    }
}
