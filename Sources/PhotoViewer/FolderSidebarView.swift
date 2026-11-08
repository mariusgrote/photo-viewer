import AppKit
import SwiftUI

/// The left folder tree with its filter field and resize handle. The view stays in the window
/// while hidden, so its scroll position, width, and filter survive hiding and full screen.
struct FolderSidebarView: View {
    @ObservedObject var model: BrowserModel
    @ObservedObject var tree: FolderTreeObserver
    @Binding var width: CGFloat
    let isActive: Bool
    @State private var query = ""
    @FocusState private var filterFocused: Bool
    @State private var positions = FolderRowPositions()
    @State private var isDropTargeted = false

    init(model: BrowserModel, width: Binding<CGFloat>, isActive: Bool) {
        self.model = model
        self.tree = model.folderTree
        self._width = width
        self.isActive = isActive
    }

    private var lines: [FolderTreeLine<FolderNode>] {
        FolderTreeFilter.lines(roots: model.roots, query: query)
    }

    var body: some View {
        let lines = lines
        HStack(spacing: 0) {
            ScrollViewReader { proxy in
                sidebar(lines, proxy: proxy)
            }
                .frame(width: width)
            FolderSidebarResizeHandle(width: $width, detailsWidth: detailsWidth) {
                fittingWidth(lines, windowWidth: $0)
            }
            .frame(width: FolderSidebarLayout.handleWidth)
            .accessibilityLabel("Resize folders sidebar")
        }
        .onChange(of: model.folderSearchRequest) { _, _ in filterFocused = true }
        .onChange(of: isActive) { _, active in if !active { filterFocused = false } }
    }

    private var isFiltering: Bool {
        !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// Opens a folder from the tree. While filtering, the filter stays so the user can open
    /// the next match.
    private func browse(_ node: FolderNode) {
        model.selectFolder(node.url)
    }

    /// Opens a folder and ends filtering, showing it in the full tree.
    private func choose(_ node: FolderNode) {
        filterFocused = false
        browse(node)
        clearFilter()
    }

    /// A double-click opens a folder and shows its subfolders. While filtering it also ends the
    /// filter, and only expands, so the chosen folder's subfolders stay in view; otherwise it
    /// toggles, as the disclosure button does.
    private func openAndExpand(_ node: FolderNode) {
        let wasFiltering = isFiltering
        if wasFiltering { choose(node) } else { browse(node) }
        guard node.mayHaveSubfolders, !(wasFiltering && node.isExpanded) else { return }
        model.toggleExpansion(of: node)
    }

    private func clearFilter() { setQuery("") }

    /// Changes the filter. When it empties, the full tree shows the open folder among its
    /// siblings, at the height it had in the filtered list when the tree can scroll that far.
    /// The scroll position changes in the same update as the rows, so no frame shows the full
    /// tree at the filtered list's offset.
    private func setQuery(_ new: String) {
        if isFiltering, new.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
           let current = model.requestedFolder {
            let full = FolderTreeFilter.lines(roots: model.roots, query: "")
            if let id = full.first(where: { $0.node.url == current })?.node.objectID {
                positions.scrollAnchor = positions.anchor(for: id) ?? .center
                positions.scrollID = id
            }
        } else if !isFiltering {
            // Starting a filter keeps the list's offset, as before, instead of holding a row.
            positions.scrollID = nil
            positions.scrollAnchor = .top
        }
        query = new
    }

    /// Opens the next or previous match from the filter field, keeping the field focused.
    private func step(_ offset: Int, in lines: [FolderTreeLine<FolderNode>],
                      proxy: ScrollViewProxy) -> KeyPress.Result {
        guard isFiltering else { return .ignored }
        let matches = lines.filter(\.isMatch).map(\.node)
        guard let url = FolderTreeFilter.step(matches.map(\.url), from: model.requestedFolder, by: offset),
              let node = matches.first(where: { $0.url == url }) else { return .handled }
        if url != model.requestedFolder { browse(node) }
        proxy.scrollTo(node.objectID)
        return .handled
    }

    private var detailsWidth: CGFloat {
        model.showDetailsSidebar && !model.isFullScreen ? FolderSidebarLayout.detailsWidth + 1 : 0
    }

    private func fittingWidth(_ lines: [FolderTreeLine<FolderNode>], windowWidth: CGFloat) -> CGFloat {
        let style = NSScroller.preferredScrollerStyle
        let scroller = style == .legacy ? NSScroller.scrollerWidth(for: .regular, scrollerStyle: style) : 0
        return FolderSidebarLayout.fittingWidth(
            rows: lines.map { (FolderSidebarLayout.textWidth($0.node.name), $0.depth) },
            scrollerWidth: scroller, windowWidth: windowWidth, detailsWidth: detailsWidth
        )
    }

    private func sidebar(_ lines: [FolderTreeLine<FolderNode>], proxy: ScrollViewProxy) -> some View {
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
            .padding(.horizontal, 10)
            .padding(.vertical, 11)
            Divider()
            filterField(lines, proxy: proxy)
            Divider()
            if model.roots.isEmpty {
                Text("Pin folders for quick access.")
                    .foregroundStyle(.secondary)
                    .font(.callout)
                    .padding(10)
                Spacer(minLength: 0)
            } else if lines.isEmpty {
                VStack(spacing: 4) {
                    Text("No matching folders")
                    Text("The filter checks folders shown in the tree. Expand a folder to include its subfolders.")
                        .font(.caption)
                        .multilineTextAlignment(.center)
                }
                .foregroundStyle(.secondary)
                .padding(10)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 1) {
                        ForEach(lines, id: \.node.objectID) { line in
                            FolderTreeRow(node: line.node, model: model, depth: line.depth,
                                          isMatch: line.isMatch, isActive: isActive) { clickCount in
                                if clickCount == 2 {
                                    filterFocused = false
                                    openAndExpand(line.node)
                                } else {
                                    // While filtering, the field keeps focus, so clicks and ↑/↓
                                    // can be mixed.
                                    filterFocused = isFiltering
                                    browse(line.node)
                                }
                            }
                                .id(line.node.objectID)
                                .onGeometryChange(for: CGRect.self) {
                                    $0.frame(in: .named(FolderRowPositions.space))
                                } action: { positions.frames[line.node.objectID] = $0 }
                                .onDisappear { positions.frames[line.node.objectID] = nil }
                        }
                    }
                    .padding(FolderSidebarLayout.listPadding)
                    .scrollTargetLayout()
                }
                // The binding writes to a plain object, so scrolling doesn't redraw the sidebar.
                .scrollPosition(id: Binding(get: { positions.scrollID }, set: { positions.scrollID = $0 }),
                                anchor: positions.scrollAnchor)
                .coordinateSpace(.named(FolderRowPositions.space))
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { positions.viewportHeight = $0 }
            }
        }
        .background(Color(nsColor: .controlBackgroundColor))
        // Folders dropped between rows are pinned, as in Finder's sidebar. Rows take their own drops.
        .fileDropTarget(into: nil, isTargeted: $isDropTargeted) { urls, _ in model.pinFolders(urls) }
        .overlay {
            if isDropTargeted {
                Rectangle().strokeBorder(Color.accentColor, lineWidth: 2).allowsHitTesting(false)
            }
        }
    }

    private func filterField(_ lines: [FolderTreeLine<FolderNode>], proxy: ScrollViewProxy) -> some View {
        HStack(spacing: 5) {
            Image(systemName: "line.3.horizontal.decrease").foregroundStyle(.secondary)
            TextField("Filter folders", text: Binding(get: { query }, set: setQuery))
                .textFieldStyle(.plain)
                .focused($filterFocused)
                .accessibilityLabel("Filter shown folders")
                .help("Filter the folders shown in the tree (⌘F). ↑ and ↓ open matches, Return keeps one.")
                .onKeyPress(.downArrow) { step(1, in: lines, proxy: proxy) }
                .onKeyPress(.upArrow) { step(-1, in: lines, proxy: proxy) }
                .onSubmit {
                    let matches = lines.filter(\.isMatch).map(\.node)
                    guard isFiltering,
                          let url = FolderTreeFilter.chosen(matches.map(\.url), current: model.requestedFolder),
                          let node = matches.first(where: { $0.url == url }) else { return }
                    choose(node)
                }
                .onExitCommand {
                    clearFilter()
                    filterFocused = false
                }
            if !query.isEmpty {
                Button {
                    clearFilter()
                    filterFocused = true
                } label: {
                    Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Clear folder filter")
            }
        }
        .padding(.horizontal, 7)
        .padding(.vertical, 5)
        .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 6))
        .padding(.horizontal, 6)
        .padding(.vertical, 6)
    }
}

/// Where the shown folder rows sit in the sidebar's scroll view. A plain object, so that
/// scrolling records positions without redrawing the sidebar.
@MainActor
private final class FolderRowPositions {
    nonisolated static let space = "FolderRows"
    var frames: [ObjectIdentifier: CGRect] = [:]
    var viewportHeight: CGFloat = 0
    /// The row the scroll view keeps in place, and where in the viewport it sits.
    var scrollID: ObjectIdentifier?
    var scrollAnchor: UnitPoint = .top

    func anchor(for id: ObjectIdentifier) -> UnitPoint? {
        guard let frame = frames[id], viewportHeight > 0 else { return nil }
        return FolderSidebarLayout.anchorKeepingRow(top: frame.minY, height: frame.height,
                                                    viewportHeight: viewportHeight)
    }
}

private extension FolderNode {
    var objectID: ObjectIdentifier { ObjectIdentifier(self) }
}

private struct FolderSidebarResizeHandle: NSViewRepresentable {
    @Binding var width: CGFloat
    let detailsWidth: CGFloat
    let fittingWidth: (CGFloat) -> CGFloat

    func makeNSView(context: Context) -> ResizeHandleView {
        ResizeHandleView()
    }

    func updateNSView(_ view: ResizeHandleView, context: Context) {
        let widthBinding = $width
        let detailsWidth = detailsWidth
        view.currentWidth = width
        view.onResize = { proposed, windowWidth in
            widthBinding.wrappedValue = FolderSidebarLayout.clamp(
                proposed, windowWidth: windowWidth, detailsWidth: detailsWidth
            )
        }
        view.onFit = { windowWidth in widthBinding.wrappedValue = fittingWidth(windowWidth) }
    }
}

private final class ResizeHandleView: NSView {
    var currentWidth: CGFloat = FolderSidebarLayout.defaultWidth
    var onResize: ((CGFloat, CGFloat) -> Void)?
    var onFit: ((CGFloat) -> Void)?
    private var dragStartX: CGFloat?
    private var dragStartWidth: CGFloat = FolderSidebarLayout.defaultWidth

    private var windowWidth: CGFloat {
        window?.contentView?.bounds.width ?? window?.frame.width ?? 1_000
    }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.separatorColor.setFill()
        NSRect(x: (bounds.width - 1) / 2, y: 0, width: 1, height: bounds.height).fill()
    }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: .resizeLeftRight)
    }

    override func mouseDown(with event: NSEvent) {
        if event.clickCount == 2 {
            onFit?(windowWidth)
            dragStartX = nil
            return
        }
        dragStartX = event.locationInWindow.x
        dragStartWidth = currentWidth
        NSCursor.resizeLeftRight.set()
    }

    override func mouseDragged(with event: NSEvent) {
        guard let dragStartX else { return }
        onResize?(dragStartWidth + event.locationInWindow.x - dragStartX, windowWidth)
        NSCursor.resizeLeftRight.set()
    }

    override func mouseUp(with event: NSEvent) {
        dragStartX = nil
    }
}

private struct FolderTreeRow: View {
    @ObservedObject var node: FolderNode
    @ObservedObject var model: BrowserModel
    let depth: Int
    let isMatch: Bool
    let isActive: Bool
    /// Called with the click count, so a double-click can end filtering.
    let onOpen: (Int) -> Void
    @State private var isOnScreen = false
    @State private var isDropTargeted = false

    private typealias Layout = FolderSidebarLayout

    var body: some View {
        VStack(alignment: .leading, spacing: 1) {
            HStack(spacing: Layout.disclosureSpacing) {
                disclosure
                HStack(spacing: Layout.disclosureSpacing) {
                    Button { onOpen(Self.clickCount(of: NSApp.currentEvent)) } label: {
                        HStack(spacing: Layout.iconSpacing) {
                            Image(systemName: node.isAvailable ? "folder" : "folder.badge.questionmark")
                                .foregroundStyle(node.isAvailable ? .secondary : .tertiary)
                                .frame(width: Layout.iconWidth)
                            Text(node.name)
                                .lineLimit(1)
                                .truncationMode(.middle)
                                .foregroundStyle(isMatch ? .primary : .secondary)
                            Spacer(minLength: 0)
                        }
                        .padding(.vertical, 3)
                        .padding(.horizontal, Layout.rowPadding)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(!node.isAvailable)
                    .help(node.url.path)
                    .fileDragSource(node.url, allowsMove: false)
                    status
                }
                .background(rowHighlight, in: RoundedRectangle(cornerRadius: 5))
                .overlay {
                    if isDropTargeted {
                        RoundedRectangle(cornerRadius: 5).strokeBorder(Color.accentColor, lineWidth: 2)
                    }
                }
                .fileDropTarget(into: node.isAvailable ? node.url : nil, isTargeted: $isDropTargeted) { urls, mode in
                    guard node.isAvailable else { return }
                    // Photos are moved or copied into the folder; folders are pinned, as between rows.
                    if urls.contains(where: PhotoFileTransfer.isPhoto) {
                        model.transferPhotos(urls, to: node.url, mode: mode)
                    } else {
                        model.pinFolders(urls)
                    }
                }
            }
            .padding(.leading, CGFloat(depth) * Layout.indent)
            .contextMenu { menu }
            .accessibilityAction(named: "Refresh Folders") { node.refreshFolders() }
            if node.isExpanded { expandedStatus }
        }
        .onAppear {
            isOnScreen = true
            checkIfNeeded()
        }
        .onDisappear {
            isOnScreen = false
            node.cancelQueuedSubfolderCheck()
        }
        .onChange(of: isActive) { _, _ in checkIfNeeded() }
        .onChange(of: node.subfolderState) { _, _ in checkIfNeeded() }
    }

    /// The click count of the event that pressed the button. Space with Full Keyboard Access and
    /// VoiceOver press it with other events, whose `clickCount` raises an exception.
    private static func clickCount(of event: NSEvent?) -> Int {
        switch event?.type {
        case .leftMouseDown, .leftMouseUp, .rightMouseDown, .rightMouseUp, .otherMouseDown, .otherMouseUp:
            return event?.clickCount ?? 1
        default:
            return 1
        }
    }

    private var rowHighlight: Color {
        if isDropTargeted { return Color.accentColor.opacity(0.3) }
        return model.folder == node.url ? Color.accentColor.opacity(0.18) : .clear
    }

    private func checkIfNeeded() {
        if isOnScreen && isActive { node.checkForSubfoldersIfNeeded() }
    }

    @ViewBuilder private var disclosure: some View {
        if node.mayHaveSubfolders {
            Button {
                model.toggleExpansion(of: node)
            } label: {
                Image(systemName: node.isExpanded ? "chevron.down" : "chevron.right")
                    .font(.system(size: 9, weight: .semibold))
                    .frame(width: Layout.disclosureWidth, height: 22)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(node.isExpanded ? "Collapse \(node.name)" : "Expand \(node.name)")
        } else {
            Color.clear.frame(width: Layout.disclosureWidth, height: 22)
        }
    }

    @ViewBuilder private var status: some View {
        if node.isBusy {
            ProgressView()
                .controlSize(.mini)
                .frame(width: Layout.statusWidth, height: 14)
                .accessibilityLabel(node.isLoadingChildren ? "Loading folders in \(node.name)"
                                                           : "Checking \(node.name) for subfolders")
        } else if let message = node.failureMessage {
            Button { node.retry() } label: {
                Image(systemName: "exclamationmark.arrow.circlepath")
                    .font(.system(size: 10))
                    .foregroundStyle(.orange)
                    .frame(width: Layout.statusWidth, height: 14)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("\(message) Click to try again.")
            .accessibilityLabel("Retry reading \(node.name)")
            .accessibilityHint(message)
        }
    }

    @ViewBuilder private var expandedStatus: some View {
        if node.isLoadingChildren && node.children.isEmpty {
            subRow {
                ProgressView().controlSize(.small).frame(width: Layout.iconWidth, height: 16)
                Text("Loading folders…").lineLimit(1)
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Loading folders")
        } else if let error = node.loadError {
            subRow {
                Image(systemName: "exclamationmark.triangle").foregroundStyle(.orange)
                    .frame(width: Layout.iconWidth)
                Text("Couldn’t read folders").lineLimit(1).foregroundStyle(.secondary)
                Button("Retry") { node.retry() }
                    .buttonStyle(.link)
                    .accessibilityLabel("Retry reading folders in \(node.name)")
            }
            .help(error)
        }
    }

    private func subRow<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        HStack(spacing: Layout.disclosureSpacing) {
            Color.clear.frame(width: Layout.disclosureWidth, height: 22)
            HStack(spacing: Layout.iconSpacing) {
                content()
                Spacer(minLength: 0)
            }
            .padding(.vertical, 3)
            .padding(.horizontal, Layout.rowPadding)
        }
        .padding(.leading, CGFloat(depth + 1) * Layout.indent)
    }

    @ViewBuilder private var menu: some View {
        Button("Refresh Folders") { node.refreshFolders() }
        if depth == 0, model.roots.contains(where: { $0 === node }) {
            Button("Remove Pinned Folder") { model.unpin(node.url) }
        }
        Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([node.url]) }
            .disabled(!node.isAvailable)
    }
}
