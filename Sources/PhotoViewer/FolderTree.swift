import AppKit
import Combine
import Foundation
import SwiftUI

/// What the sidebar knows about a folder's subfolders before it has listed them.
enum SubfolderState: Equatable {
    case unknown
    case checking
    case present
    case empty
    case failed(String)
}

enum SubfolderProbeResult: Equatable, Sendable {
    case present
    case empty
    case failed(String)
}

/// Runs subfolder checks on a small, fixed set of GCD threads.
///
/// Cloud file providers can block a directory read for a long time. Each URL has at most one
/// read in flight, and the scheduler never runs more than `maxThreads` reads at once, including
/// reads that already timed out. A timed-out check reports a retryable failure; its late result
/// still reaches the folders that asked for it.
@MainActor
final class SubfolderProbeScheduler {
    typealias Probe = @Sendable (URL) -> SubfolderProbeResult
    typealias Completion = @MainActor (SubfolderProbeResult) -> Void

    static let notRespondingMessage = VolumeIO.notRespondingMessage
    private static var schedulers: [VolumeID: SubfolderProbeScheduler] = [:]

    /// The scheduler for the drive `url` is on. Each drive has its own threads, so one that doesn't
    /// answer leaves the others' checks alone.
    static func shared(for url: URL) -> SubfolderProbeScheduler {
        let volume = VolumeID(url)
        if let scheduler = schedulers[volume] { return scheduler }
        let scheduler = SubfolderProbeScheduler()
        schedulers[volume] = scheduler
        return scheduler
    }

    private struct Waiter {
        let owner: ObjectIdentifier
        let completion: Completion
    }

    private let probe: Probe
    private let maxActive: Int
    private let maxThreads: Int
    private let timeout: Duration
    private var queue: [URL] = []
    private var waiters: [URL: [Waiter]] = [:]
    private var executing: [URL: Int] = [:]
    private var timedOut: Set<URL> = []
    private var nextRun = 0

    /// Reads in flight, including reads that timed out but have not returned.
    var threadCount: Int { executing.count }
    var queuedCount: Int { queue.count }

    init(maxActive: Int = 3, maxThreads: Int = 6, timeout: Duration = VolumeIO.timeout,
         probe: Probe? = nil) {
        self.maxActive = maxActive
        self.maxThreads = max(maxThreads, maxActive)
        self.timeout = timeout
        self.probe = probe ?? { SubfolderProbeScheduler.probeSubfolders($0) }
    }

    func request(_ url: URL, owner: ObjectIdentifier, completion: @escaping Completion) {
        var list = waiters[url, default: []]
        list.removeAll { $0.owner == owner }
        list.append(Waiter(owner: owner, completion: completion))
        waiters[url] = list
        if timedOut.contains(url) {
            // Keep the waiter registered so the late result can still arrive.
            completion(.failed(Self.notRespondingMessage))
            return
        }
        guard executing[url] == nil, !queue.contains(url) else { return }
        queue.append(url)
        pump()
    }

    /// Removes a check that has not started. Returns false if the check is already running.
    @discardableResult
    func cancelQueued(_ url: URL, owner: ObjectIdentifier) -> Bool {
        guard queue.contains(url) else { return false }
        waiters[url]?.removeAll { $0.owner == owner }
        if waiters[url]?.isEmpty ?? true {
            waiters[url] = nil
            queue.removeAll { $0 == url }
        }
        return true
    }

    private var activeCount: Int { executing.count - timedOut.count }

    private func pump() {
        while !queue.isEmpty, activeCount < maxActive, executing.count < maxThreads {
            start(queue.removeFirst())
        }
        // Every thread is stuck on an unresponsive folder. Report the queue as failed rather than
        // leaving it pending indefinitely; a retry runs once a stuck read returns.
        if !queue.isEmpty, activeCount == 0, executing.count >= maxThreads {
            let stalled = queue
            queue = []
            for url in stalled {
                let list = waiters.removeValue(forKey: url) ?? []
                list.forEach { $0.completion(.failed(Self.notRespondingMessage)) }
            }
        }
    }

    private func start(_ url: URL) {
        nextRun += 1
        let run = nextRun
        executing[url] = run
        let probe = probe
        DispatchQueue.global(qos: .utility).async {
            let result = probe(url)
            Task { @MainActor in self.finish(url, run: run, result: result) }
        }
        let timeout = timeout
        Task { @MainActor in
            try? await Task.sleep(for: timeout)
            self.timeOut(url, run: run)
        }
    }

    private func timeOut(_ url: URL, run: Int) {
        guard executing[url] == run, !timedOut.contains(url) else { return }
        timedOut.insert(url)
        waiters[url]?.forEach { $0.completion(.failed(Self.notRespondingMessage)) }
        pump()
    }

    private func finish(_ url: URL, run: Int, result: SubfolderProbeResult) {
        guard executing[url] == run else { return }
        executing[url] = nil
        timedOut.remove(url)
        let list = waiters.removeValue(forKey: url) ?? []
        list.forEach { $0.completion(result) }
        pump()
    }

    /// Reads immediate children only and stops at the first folder.
    nonisolated static func probeSubfolders(_ url: URL) -> SubfolderProbeResult {
        final class ErrorBox: @unchecked Sendable { var error: Error? }
        let box = ErrorBox()
        let key = URLResourceKey.isDirectoryKey
        guard let enumerator = FileManager.default.enumerator(
            at: url, includingPropertiesForKeys: [key],
            options: [.skipsSubdirectoryDescendants, .skipsHiddenFiles],
            errorHandler: { _, error in
                box.error = error
                return false
            }
        ) else { return .failed("The folder could not be read.") }
        for case let child as URL in enumerator {
            do {
                if try child.resourceValues(forKeys: [key]).isDirectory == true { return .present }
            } catch {
                return .failed(error.localizedDescription)
            }
        }
        if let error = box.error { return .failed(error.localizedDescription) }
        return .empty
    }
}

@MainActor
final class FolderNode: ObservableObject, Identifiable {
    /// Lists a folder's immediate subfolders. Runs off the main thread.
    typealias Lister = @Sendable (URL) throws -> [URL]

    let url: URL
    private(set) lazy var scheduler = customScheduler ?? .shared(for: url)
    /// A scheduler given for tests, passed on to subfolders. Otherwise each folder uses its drive's,
    /// since a subfolder can be on another drive.
    private let customScheduler: SubfolderProbeScheduler?
    private let list: Lister
    private let timeout: Duration
    @Published var children: [FolderNode] = [] {
        didSet {
            children.forEach { $0.parent = self }
            treeDidChange()
        }
    }
    @Published private(set) var isExpanded = false {
        didSet { if isExpanded != oldValue { treeDidChange() } }
    }
    @Published private(set) var isAvailable = true
    @Published private(set) var hasLoadedChildren = false
    @Published private(set) var isLoadingChildren = false
    @Published private(set) var subfolderState: SubfolderState = .unknown
    @Published private(set) var loadError: String?
    /// Called on a root node when any visible part of its tree changes.
    var onTreeChange: (() -> Void)?
    private weak var parent: FolderNode?
    private var needsReload = false
    private var loadRevision = 0
    /// The newest listing whose result is shown. A listing that timed out can still deliver a late
    /// result, unless a newer one already has.
    private var appliedRevision = 0
    private var probeGeneration = 0
    private var isCheckingAvailability = false

    init(_ url: URL, scheduler: SubfolderProbeScheduler? = nil, timeout: Duration = VolumeIO.timeout,
         list: @escaping Lister = { try FolderNode.subfolders(of: $0) }) {
        self.url = url
        customScheduler = scheduler
        self.timeout = timeout
        self.list = list
    }
    nonisolated var id: URL { url }
    var name: String { url.lastPathComponent }

    /// Whether the row should offer a disclosure control. Unknown and failed checks keep it so a
    /// slow or unreachable folder never looks empty.
    var mayHaveSubfolders: Bool {
        guard isAvailable else { return false }
        if hasLoadedChildren { return !children.isEmpty }
        return subfolderState != .empty
    }

    var isBusy: Bool { isLoadingChildren || subfolderState == .checking }

    var failureMessage: String? {
        if let loadError { return loadError }
        if case .failed(let message) = subfolderState { return message }
        return nil
    }

    func toggleExpansion() {
        isExpanded.toggle()
        if isExpanded { loadChildren() }
    }

    /// Expands an already-known tree node without searching the file system for it.
    func expandFolder(_ folder: URL) {
        if url == folder {
            isExpanded = true
            loadChildren()
        } else {
            children.forEach { $0.expandFolder(folder) }
        }
    }

    func loadChildren() {
        guard !hasLoadedChildren, !isLoadingChildren else { return }
        reloadChildren()
    }

    /// Re-reads the immediate subfolders, even if this folder was empty, failed, or unavailable.
    /// Surviving child nodes keep their identity and expansion.
    func refreshFolders() {
        probeGeneration += 1
        if subfolderState == .checking { scheduler.cancelQueued(url, owner: ObjectIdentifier(self)) }
        children.forEach { $0.forgetSubfolderCheck() }
        reloadChildren()
    }

    func retry() {
        if loadError != nil || hasLoadedChildren { reloadChildren() }
        else { startSubfolderCheck() }
    }

    func checkForSubfoldersIfNeeded() {
        guard subfolderState == .unknown, isAvailable, !hasLoadedChildren, !isLoadingChildren else { return }
        startSubfolderCheck()
    }

    /// Drops a check that is still queued, for a row that scrolled away.
    func cancelQueuedSubfolderCheck() {
        guard subfolderState == .checking,
              scheduler.cancelQueued(url, owner: ObjectIdentifier(self)) else { return }
        probeGeneration += 1
        subfolderState = .unknown
    }

    func refreshChildren(of folder: URL) {
        if url == folder, hasLoadedChildren { reloadChildren() }
        else { children.forEach { $0.refreshChildren(of: folder) } }
    }

    func refreshAvailability() {
        if !isCheckingAvailability {
            isCheckingAvailability = true
            let url = url
            Task {
                let available = await VolumeIO.run(.check, on: url) { Self.isDirectory(url) }
                isCheckingAvailability = false
                isAvailable = available
                if available, isExpanded { loadChildren() }
            }
        }
        children.forEach { $0.refreshAvailability() }
    }

    private func forgetSubfolderCheck() {
        guard !hasLoadedChildren, subfolderState != .checking else { return }
        subfolderState = .unknown
    }

    private func startSubfolderCheck() {
        probeGeneration += 1
        let generation = probeGeneration
        subfolderState = .checking
        scheduler.request(url, owner: ObjectIdentifier(self)) { [weak self] result in
            self?.applySubfolderCheck(result, generation: generation)
        }
    }

    private func applySubfolderCheck(_ result: SubfolderProbeResult, generation: Int) {
        guard generation == probeGeneration, !hasLoadedChildren else { return }
        switch result {
        case .present: subfolderState = .present
        case .empty: subfolderState = .empty
        case .failed(let message): subfolderState = .failed(message)
        }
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
        let list = list
        Task {
            let (result, available) = await VolumeIO.run(.tree, on: url) {
                let result = Result { try list(url) }
                return (result, (try? result.get()) != nil || Self.isDirectory(url))
            }
            finishLoading(result, available: available, revision: revision)
        }
        let timeout = timeout
        Task {
            try? await Task.sleep(for: timeout)
            guard isLoadingChildren, loadRevision == revision else { return }
            isLoadingChildren = false
            loadError = VolumeIO.notRespondingMessage
            reloadIfNeeded()
        }
    }

    private func finishLoading(_ result: Result<[URL], Error>, available: Bool, revision: Int) {
        guard revision > appliedRevision else { return }
        appliedRevision = revision
        if loadRevision == revision { isLoadingChildren = false }
        isAvailable = available
        switch result {
        case .success(let folders):
            loadError = nil
            let existing = Dictionary(children.map { ($0.url, $0) }, uniquingKeysWith: { a, _ in a })
            children = folders.map {
                existing[$0] ?? FolderNode($0, scheduler: customScheduler, timeout: timeout, list: list)
            }
            hasLoadedChildren = true
            probeGeneration += 1
            subfolderState = folders.isEmpty ? .empty : .present
            if folders.isEmpty { isExpanded = false }
        case .failure(let error):
            // Keep earlier children; an error is not evidence that the folder is empty.
            loadError = available ? error.localizedDescription : nil
        }
        reloadIfNeeded()
    }

    private func reloadIfNeeded() {
        guard needsReload, !isLoadingChildren else { return }
        needsReload = false
        reloadChildren()
    }

    nonisolated static func subfolders(of url: URL) throws -> [URL] {
        let keys: Set<URLResourceKey> = [.isDirectoryKey]
        return try FileManager.default.contentsOfDirectory(
            at: url, includingPropertiesForKeys: Array(keys), options: [.skipsHiddenFiles]
        )
        .filter { try $0.resourceValues(forKeys: keys).isDirectory == true }
        .sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
    }

    private func treeDidChange() {
        var node = self
        while let parent = node.parent { node = parent }
        node.onTreeChange?()
    }

    /// The folders among `urls`, in order. A URL spelled as a folder counts without reading its
    /// drive, so a slow one opens at once and shows that it is loading.
    nonisolated static func folders(among urls: [URL]) async -> [URL] {
        var folders: [URL] = []
        for url in urls where url.isFileURL {
            var isFolder = url.hasDirectoryPath
            if !isFolder { isFolder = await VolumeIO.run(.open, on: url) { isDirectory(url) } }
            if isFolder { folders.append(url.normalizedFolderURL) }
        }
        return folders
    }

    nonisolated static func isDirectory(_ url: URL) -> Bool {
        var isDirectory: ObjCBool = false
        return url.isFileURL && FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory)
            && isDirectory.boolValue
    }
}

/// Publishes a change whenever any pinned folder tree expands, collapses, or reloads.
@MainActor
final class FolderTreeObserver: ObservableObject {
    @Published private(set) var revision = 0

    func observe(_ roots: [FolderNode]) {
        for root in roots {
            root.onTreeChange = { [weak self] in self?.revision &+= 1 }
        }
        revision &+= 1
    }
}

struct FolderTreeLine<Node> {
    let node: Node
    let depth: Int
    /// False for an ancestor shown only to give a match its context.
    let isMatch: Bool
}

enum FolderTreeFilter {
    /// Flattens the rows currently shown in the tree. A query keeps matching rows and their
    /// ancestors. It never reads the disk or looks inside collapsed folders.
    static func lines<Node>(roots: [Node], query: String, name: (Node) -> String,
                            visibleChildren: (Node) -> [Node]) -> [FolderTreeLine<Node>] {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        func collect(_ nodes: [Node], depth: Int) -> [FolderTreeLine<Node>] {
            var lines: [FolderTreeLine<Node>] = []
            for node in nodes {
                let descendants = collect(visibleChildren(node), depth: depth + 1)
                let matches = term.isEmpty || name(node).localizedStandardContains(term)
                guard matches || !descendants.isEmpty else { continue }
                lines.append(FolderTreeLine(node: node, depth: depth, isMatch: matches))
                lines.append(contentsOf: descendants)
            }
            return lines
        }
        return collect(roots, depth: 0)
    }

    /// The match ↑ or ↓ moves to from the folder being browsed. It stops at the ends of the
    /// list, and starts at the first or last match when the browsed folder is not a match.
    static func step<Key: Equatable>(_ matches: [Key], from current: Key?, by offset: Int) -> Key? {
        guard !matches.isEmpty else { return nil }
        guard let index = current.flatMap(matches.firstIndex(of:)) else {
            return offset < 0 ? matches.last : matches.first
        }
        return matches[min(max(index + offset, 0), matches.count - 1)]
    }

    /// The match Return chooses: the folder being browsed if it matches, else the first match.
    static func chosen<Key: Equatable>(_ matches: [Key], current: Key?) -> Key? {
        if let current, matches.contains(current) { return current }
        return matches.first
    }

    @MainActor
    static func lines(roots: [FolderNode], query: String) -> [FolderTreeLine<FolderNode>] {
        lines(roots: roots, query: query, name: \.name) { $0.isExpanded ? $0.children : [] }
    }
}

enum FolderSidebarLayout {
    static let defaultWidth: CGFloat = 245
    static let minimumWidth: CGFloat = 180
    static let handleWidth: CGFloat = 8
    static let detailsWidth: CGFloat = 260
    /// Space kept for the grid or photo when the folder sidebar grows.
    static let minimumContentWidth: CGFloat = 360

    static let listPadding: CGFloat = 4
    static let indent: CGFloat = 12
    static let disclosureWidth: CGFloat = 12
    static let disclosureSpacing: CGFloat = 1
    static let rowPadding: CGFloat = 3
    static let iconWidth: CGFloat = 16
    static let iconSpacing: CGFloat = 4
    static let statusWidth: CGFloat = 14

    static var nameFont: NSFont { .systemFont(ofSize: NSFont.systemFontSize) }

    static func maximumWidth(windowWidth: CGFloat, detailsWidth: CGFloat) -> CGFloat {
        max(minimumWidth, windowWidth - handleWidth - detailsWidth - minimumContentWidth)
    }

    static func clamp(_ width: CGFloat, windowWidth: CGFloat, detailsWidth: CGFloat) -> CGFloat {
        min(max(width, minimumWidth), maximumWidth(windowWidth: windowWidth, detailsWidth: detailsWidth))
    }

    /// The sidebar width that shows the widest row without truncation.
    static func rowWidth(textWidth: CGFloat, depth: Int, scrollerWidth: CGFloat) -> CGFloat {
        let fixed = listPadding * 2 + disclosureWidth + disclosureSpacing + rowPadding * 2
            + iconWidth + iconSpacing + disclosureSpacing + statusWidth
        return ceil(fixed + CGFloat(depth) * indent + textWidth + scrollerWidth + 2)
    }

    static func fittingWidth(rows: [(textWidth: CGFloat, depth: Int)], scrollerWidth: CGFloat,
                             windowWidth: CGFloat, detailsWidth: CGFloat) -> CGFloat {
        let widest = rows.map { rowWidth(textWidth: $0.textWidth, depth: $0.depth, scrollerWidth: scrollerWidth) }
            .max() ?? minimumWidth
        return clamp(widest, windowWidth: windowWidth, detailsWidth: detailsWidth)
    }

    /// The `scrollTo` anchor that puts a row back at `top` in the viewport. `scrollTo` lines up
    /// the anchor point of the row with the same point of the viewport, so the fraction is the
    /// row's top over the space left beside the row. A row partly off screen is brought fully in.
    static func anchorKeepingRow(top: CGFloat, height: CGFloat, viewportHeight: CGFloat) -> UnitPoint {
        let room = viewportHeight - height
        guard room > 0 else { return .top }
        return UnitPoint(x: 0, y: min(max(top / room, 0), 1))
    }

    static func textWidth(_ name: String) -> CGFloat {
        ceil((name as NSString).size(withAttributes: [.font: nameFont]).width)
    }
}
