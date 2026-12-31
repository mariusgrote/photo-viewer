import Foundation
import XCTest
@testable import PhotoViewer

/// A probe that tests can block, fail, and count.
private final class ControlledProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var results: [URL: [SubfolderProbeResult]] = [:]
    private var blocked: Set<URL> = []
    private var gates: [URL: DispatchSemaphore] = [:]
    private(set) var calls: [URL] = []
    private(set) var running = 0
    private(set) var maxRunning = 0

    func respond(_ url: URL, with sequence: [SubfolderProbeResult]) {
        lock.withLock { results[url] = sequence }
    }

    func block(_ url: URL) {
        lock.withLock {
            blocked.insert(url)
            gates[url] = DispatchSemaphore(value: 0)
        }
    }

    func release(_ url: URL) {
        lock.withLock {
            blocked.remove(url)
            gates[url]?.signal()
        }
    }

    var callCount: Int { lock.withLock { calls.count } }
    var observedMaxRunning: Int { lock.withLock { maxRunning } }

    func run(_ url: URL) -> SubfolderProbeResult {
        let gate: DispatchSemaphore? = lock.withLock {
            calls.append(url)
            running += 1
            maxRunning = max(maxRunning, running)
            return blocked.contains(url) ? gates[url] : nil
        }
        gate?.wait()
        return lock.withLock {
            running -= 1
            var sequence = results[url] ?? [.present]
            let result = sequence.removeFirst()
            if !sequence.isEmpty { results[url] = sequence }
            return result
        }
    }
}

@MainActor
final class FolderTreeTests: XCTestCase {
    // MARK: Filter

    private struct Item {
        let name: String
        var expanded = true
        var children: [Item] = []
    }

    private func names(_ lines: [FolderTreeLine<Item>]) -> [String] {
        lines.map { "\(String(repeating: "  ", count: $0.depth))\($0.node.name)\($0.isMatch ? "" : " (context)")" }
    }

    private func filter(_ roots: [Item], _ query: String) -> [FolderTreeLine<Item>] {
        FolderTreeFilter.lines(roots: roots, query: query, name: \.name) { $0.expanded ? $0.children : [] }
    }

    func testFilterKeepsMatchesWithTheirAncestorsAndSkipsCollapsedFolders() {
        let roots = [
            Item(name: "Photos", children: [
                Item(name: "2023", children: [Item(name: "Alpine Lake"), Item(name: "Beach")]),
                Item(name: "Archive", expanded: false, children: [Item(name: "Alpine Hidden")]),
            ]),
            Item(name: "Alpine Pinned", expanded: false),
            Item(name: "Work"),
        ]

        XCTAssertEqual(names(filter(roots, "")), [
            "Photos", "  2023", "    Alpine Lake", "    Beach", "  Archive", "Alpine Pinned", "Work",
        ])
        XCTAssertEqual(names(filter(roots, " alpine ")), [
            "Photos (context)", "  2023 (context)", "    Alpine Lake", "Alpine Pinned",
        ])
        XCTAssertEqual(names(filter(roots, "ÄRCH")), ["Photos (context)", "  Archive"])
        XCTAssertTrue(filter(roots, "missing").isEmpty)
    }

    func testArrowKeysStepThroughMatchesAndStopAtTheEnds() {
        let matches = ["A", "B", "C"]
        XCTAssertEqual(FolderTreeFilter.step(matches, from: nil, by: 1), "A")
        XCTAssertEqual(FolderTreeFilter.step(matches, from: "elsewhere", by: -1), "C")
        XCTAssertEqual(FolderTreeFilter.step(matches, from: "A", by: 1), "B")
        XCTAssertEqual(FolderTreeFilter.step(matches, from: "B", by: -1), "A")
        XCTAssertEqual(FolderTreeFilter.step(matches, from: "C", by: 1), "C")
        XCTAssertEqual(FolderTreeFilter.step(matches, from: "A", by: -1), "A")
        XCTAssertNil(FolderTreeFilter.step([String](), from: "A", by: 1))
    }

    func testReturnChoosesTheBrowsedMatchOrTheFirst() {
        XCTAssertEqual(FolderTreeFilter.chosen(["A", "B"], current: "B"), "B")
        XCTAssertEqual(FolderTreeFilter.chosen(["A", "B"], current: "elsewhere"), "A")
        XCTAssertEqual(FolderTreeFilter.chosen(["A", "B"], current: nil), "A")
        XCTAssertNil(FolderTreeFilter.chosen([String](), current: "A"))
    }

    func testFilterUsesOnlyLoadedNodesWithoutReadingDisk() async throws {
        let root = try makeTree(["Trips/Alpine Lake", "Trips/Coast", "Other"])
        defer { try? FileManager.default.removeItem(at: root) }
        let node = FolderNode(root, scheduler: SubfolderProbeScheduler(probe: { _ in .present }))

        XCTAssertEqual(FolderTreeFilter.lines(roots: [node], query: "alpine").count, 0)
        node.toggleExpansion()
        await waitUntil { node.hasLoadedChildren }
        let lines = FolderTreeFilter.lines(roots: [node], query: "trip")
        XCTAssertEqual(lines.map(\.node.name), [root.lastPathComponent, "Trips"])
        // "Alpine Lake" is on disk but inside the collapsed "Trips" row.
        XCTAssertTrue(FolderTreeFilter.lines(roots: [node], query: "alpine").isEmpty)
        XCTAssertFalse(try XCTUnwrap(node.children.first { $0.name == "Trips" }).hasLoadedChildren)
    }

    // MARK: Subfolder checks

    func testProbeStopsAtImmediateFoldersAndReportsErrors() throws {
        let root = try makeTree(["WithChild/Child", "FilesOnly"])
        defer { try? FileManager.default.removeItem(at: root) }
        try Data().write(to: root.appendingPathComponent("FilesOnly/photo.jpg"))
        try FileManager.default.createDirectory(at: root.appendingPathComponent("HiddenOnly/.secret"),
                                                withIntermediateDirectories: true)

        XCTAssertEqual(SubfolderProbeScheduler.probeSubfolders(root.appendingPathComponent("WithChild")), .present)
        XCTAssertEqual(SubfolderProbeScheduler.probeSubfolders(root.appendingPathComponent("FilesOnly")), .empty)
        XCTAssertEqual(SubfolderProbeScheduler.probeSubfolders(root.appendingPathComponent("HiddenOnly")), .empty)
        guard case .failed = SubfolderProbeScheduler.probeSubfolders(root.appendingPathComponent("Missing")) else {
            return XCTFail("A missing folder must not look empty")
        }
    }

    func testChecksRunOnABoundedNumberOfThreadsAndShareOneReadPerFolder() async {
        let probe = ControlledProbe()
        let scheduler = SubfolderProbeScheduler(maxActive: 2, maxThreads: 2, timeout: .seconds(30), probe: { probe.run($0) })
        let urls = (0..<5).map { URL(fileURLWithPath: "/probe/\($0)") }
        urls.forEach(probe.block)
        let nodes = urls.map { FolderNode($0, scheduler: scheduler) }
        let duplicate = FolderNode(urls[0], scheduler: scheduler)
        nodes.forEach { $0.checkForSubfoldersIfNeeded() }
        duplicate.checkForSubfoldersIfNeeded()

        await waitUntil { probe.callCount == 2 }
        XCTAssertEqual(scheduler.threadCount, 2)
        XCTAssertEqual(scheduler.queuedCount, 3)
        XCTAssertTrue((nodes + [duplicate]).allSatisfy { $0.subfolderState == .checking && $0.mayHaveSubfolders })

        urls.forEach(probe.release)
        await waitUntil { nodes.allSatisfy { $0.subfolderState == .present } }
        XCTAssertEqual(duplicate.subfolderState, .present)
        XCTAssertEqual(probe.callCount, 5)
        XCTAssertLessThanOrEqual(probe.observedMaxRunning, 2)
        XCTAssertEqual(scheduler.threadCount, 0)
    }

    func testSlowCheckTimesOutAsRetryableAndAcceptsALateResult() async {
        let probe = ControlledProbe()
        let scheduler = SubfolderProbeScheduler(maxActive: 1, maxThreads: 1, timeout: .milliseconds(80),
                                                probe: { probe.run($0) })
        let slowURL = URL(fileURLWithPath: "/cloud/slow")
        let queuedURL = URL(fileURLWithPath: "/cloud/queued")
        probe.block(slowURL)
        probe.respond(slowURL, with: [.empty])
        let slow = FolderNode(slowURL, scheduler: scheduler)
        let queued = FolderNode(queuedURL, scheduler: scheduler)
        slow.checkForSubfoldersIfNeeded()
        queued.checkForSubfoldersIfNeeded()

        await waitUntil { slow.failureMessage != nil }
        XCTAssertEqual(slow.subfolderState, .failed(SubfolderProbeScheduler.notRespondingMessage))
        XCTAssertTrue(slow.mayHaveSubfolders, "A slow folder must keep its disclosure control")
        // The only thread is stuck, so the queued check fails instead of waiting forever.
        XCTAssertEqual(queued.subfolderState, .failed(SubfolderProbeScheduler.notRespondingMessage))
        XCTAssertTrue(queued.mayHaveSubfolders)

        // Retrying while the read is stuck must not start another blocked read.
        slow.retry()
        queued.retry()
        await waitUntil { queued.failureMessage != nil && slow.failureMessage != nil }
        XCTAssertEqual(probe.callCount, 1)
        XCTAssertEqual(scheduler.threadCount, 1)

        probe.release(slowURL)
        await waitUntil { slow.subfolderState == .empty }
        XCTAssertEqual(slow.subfolderState, .empty, "The late result from a real read applies")
        XCTAssertEqual(scheduler.threadCount, 0)

        queued.retry()
        await waitUntil { queued.subfolderState == .present }
        XCTAssertEqual(queued.subfolderState, .present)
    }

    func testFailedCheckIsRetryable() async {
        let probe = ControlledProbe()
        let url = URL(fileURLWithPath: "/cloud/flaky")
        probe.respond(url, with: [.failed("Offline"), .present])
        let node = FolderNode(url, scheduler: SubfolderProbeScheduler(probe: { probe.run($0) }))

        node.checkForSubfoldersIfNeeded()
        await waitUntil { node.failureMessage != nil }
        XCTAssertEqual(node.subfolderState, .failed("Offline"))
        XCTAssertTrue(node.mayHaveSubfolders)
        node.checkForSubfoldersIfNeeded()
        XCTAssertEqual(probe.callCount, 1, "A failure is not retried automatically")

        node.retry()
        XCTAssertEqual(node.subfolderState, .checking)
        await waitUntil { node.subfolderState == .present }
        XCTAssertEqual(node.subfolderState, .present)
        XCTAssertNil(node.failureMessage)
    }

    func testRowsThatScrollAwayDropQueuedChecks() async {
        let probe = ControlledProbe()
        let scheduler = SubfolderProbeScheduler(maxActive: 1, maxThreads: 1, timeout: .seconds(30), probe: { probe.run($0) })
        let first = FolderNode(URL(fileURLWithPath: "/rows/first"), scheduler: scheduler)
        let second = FolderNode(URL(fileURLWithPath: "/rows/second"), scheduler: scheduler)
        probe.block(first.url)
        first.checkForSubfoldersIfNeeded()
        second.checkForSubfoldersIfNeeded()
        await waitUntil { probe.callCount == 1 }

        second.cancelQueuedSubfolderCheck()
        first.cancelQueuedSubfolderCheck()
        XCTAssertEqual(second.subfolderState, .unknown)
        XCTAssertEqual(first.subfolderState, .checking, "A running read cannot be cancelled and still reports")

        probe.release(first.url)
        await waitUntil { first.subfolderState == .present }
        try? await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(probe.calls, [first.url])
    }

    // MARK: Refresh Folders

    func testRefreshFoldersReloadsEmptyFolderAndKeepsSurvivingNodes() async throws {
        let root = try makeTree(["Keep/Inner", "Gone"])
        defer { try? FileManager.default.removeItem(at: root) }
        let node = FolderNode(root, scheduler: SubfolderProbeScheduler(probe: { _ in .present }))
        node.toggleExpansion()
        await waitUntil { node.children.count == 2 }
        let keep = try XCTUnwrap(node.children.first { $0.name == "Keep" })
        keep.toggleExpansion()
        await waitUntil { keep.children.count == 1 }

        try FileManager.default.removeItem(at: root.appendingPathComponent("Gone"))
        try FileManager.default.createDirectory(at: root.appendingPathComponent("Added"),
                                                withIntermediateDirectories: true)
        node.refreshFolders()
        node.refreshFolders() // A second request while loading runs once more afterwards.
        await waitUntil { node.children.map(\.name) == ["Added", "Keep"] && !node.isLoadingChildren }

        XCTAssertEqual(node.children.map(\.name), ["Added", "Keep"])
        XCTAssertTrue(node.children[1] === keep)
        XCTAssertTrue(keep.isExpanded)
        XCTAssertTrue(node.isExpanded)

        // An empty, collapsed folder learns about a subfolder added later in Finder.
        let empty = try XCTUnwrap(node.children.first { $0.name == "Added" })
        empty.toggleExpansion()
        await waitUntil { empty.hasLoadedChildren }
        XCTAssertFalse(empty.mayHaveSubfolders)
        XCTAssertFalse(empty.isExpanded)
        try FileManager.default.createDirectory(at: empty.url.appendingPathComponent("Late"),
                                                withIntermediateDirectories: true)
        empty.refreshFolders()
        await waitUntil { empty.children.count == 1 }
        XCTAssertTrue(empty.mayHaveSubfolders)
        XCTAssertEqual(empty.subfolderState, .present)
    }

    func testRefreshFoldersRecoversUnavailableAndUnreadableFolders() async throws {
        let parent = try makeTree([])
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: parent.path)
            try? FileManager.default.removeItem(at: parent)
        }
        let root = parent.appendingPathComponent("Later")
        let node = FolderNode(root, scheduler: SubfolderProbeScheduler(probe: { _ in .present }))
        node.refreshFolders()
        await waitUntil { !node.isLoadingChildren && !node.isAvailable }
        XCTAssertFalse(node.isAvailable)

        try FileManager.default.createDirectory(at: root.appendingPathComponent("Child"),
                                                withIntermediateDirectories: true)
        node.refreshFolders()
        await waitUntil { node.children.count == 1 }
        XCTAssertTrue(node.isAvailable)
        let child = try XCTUnwrap(node.children.first)

        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: root.path)
        node.refreshFolders()
        await waitUntil { node.loadError != nil }
        XCTAssertNotNil(node.failureMessage)
        XCTAssertTrue(node.isAvailable)
        XCTAssertTrue(node.children.first === child, "A read error keeps the previous children")
        XCTAssertTrue(node.mayHaveSubfolders)

        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: root.path)
        node.retry()
        await waitUntil { node.loadError == nil && !node.isLoadingChildren }
        XCTAssertNil(node.loadError)
        XCTAssertTrue(node.children.first === child)
    }

    func testSlowListingTimesOutAsRetryableAndAcceptsALateResult() async {
        let gate = DispatchSemaphore(value: 0)
        let child = URL(fileURLWithPath: "/slow/child", isDirectory: true)
        let node = FolderNode(URL(fileURLWithPath: "/slow", isDirectory: true),
                              scheduler: SubfolderProbeScheduler(probe: { _ in .present }),
                              timeout: .milliseconds(100)) { _ in
            gate.wait()
            return [child]
        }
        node.toggleExpansion()
        XCTAssertTrue(node.isLoadingChildren)
        await waitUntil { node.loadError != nil }
        XCTAssertEqual(node.loadError, "The folder is not responding.")
        XCTAssertFalse(node.isLoadingChildren)
        XCTAssertTrue(node.mayHaveSubfolders)

        gate.signal()
        await waitUntil { node.hasLoadedChildren }
        XCTAssertEqual(node.children.map(\.url), [child])
        XCTAssertNil(node.loadError)
    }

    // MARK: Layout

    func testClearingTheFilterKeepsTheRowAtItsHeight() {
        func y(_ top: CGFloat) -> CGFloat {
            FolderSidebarLayout.anchorKeepingRow(top: top, height: 20, viewportHeight: 420).y
        }
        XCTAssertEqual(y(0), 0)
        XCTAssertEqual(y(200), 0.5)
        XCTAssertEqual(y(400), 1)
        // Rows partly scrolled out of view come back fully into view.
        XCTAssertEqual(y(-8), 0)
        XCTAssertEqual(y(410), 1)
        // With the row anchored at y, its top lands at y × (viewport − row height).
        XCTAssertEqual(y(120) * 400, 120, accuracy: 0.001)
    }

    func testFittingWidthUsesDepthAndClampsToWindow() {
        let shallow = FolderSidebarLayout.rowWidth(textWidth: 100, depth: 0, scrollerWidth: 0)
        let deep = FolderSidebarLayout.rowWidth(textWidth: 100, depth: 3, scrollerWidth: 0)
        XCTAssertEqual(deep - shallow, 3 * FolderSidebarLayout.indent, accuracy: 1)

        let fitted = FolderSidebarLayout.fittingWidth(rows: [(100, 0), (220, 2)], scrollerWidth: 0,
                                                      windowWidth: 1_400, detailsWidth: 0)
        XCTAssertEqual(fitted, FolderSidebarLayout.rowWidth(textWidth: 220, depth: 2, scrollerWidth: 0))
        XCTAssertEqual(FolderSidebarLayout.fittingWidth(rows: [(20, 0)], scrollerWidth: 0,
                                                        windowWidth: 1_400, detailsWidth: 0),
                       FolderSidebarLayout.minimumWidth)

        let narrow = FolderSidebarLayout.fittingWidth(rows: [(2_000, 0)], scrollerWidth: 15,
                                                      windowWidth: 1_000, detailsWidth: 261)
        XCTAssertEqual(narrow, 1_000 - 261 - FolderSidebarLayout.handleWidth - FolderSidebarLayout.minimumContentWidth)
        XCTAssertGreaterThan(FolderSidebarLayout.textWidth("A much longer folder name"),
                             FolderSidebarLayout.textWidth("Short"))
    }

    // MARK: Helpers

    private func makeTree(_ paths: [String]) throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        for path in paths {
            try FileManager.default.createDirectory(at: root.appendingPathComponent(path),
                                                    withIntermediateDirectories: true)
        }
        return root
    }

    private func waitUntil(_ condition: () -> Bool) async {
        for _ in 0..<150 {
            if condition() { return }
            try? await Task.sleep(for: .milliseconds(20))
        }
    }
}
