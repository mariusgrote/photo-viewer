import Darwin
import Foundation

/// The drive a file is on, as far as waiting for it goes: a mounted volume, or one cloud
/// provider's folder, which can stop answering while the disk it is on still works.
struct VolumeID: Hashable, Sendable {
    let path: String

    /// Found from the path and the kernel's list of mounts, without asking the volume itself, so
    /// it never waits for one that doesn't answer.
    init(_ url: URL) { self.init(path: url.path, mounts: Self.mounts.current()) }

    init(path: String, mounts: [String], home: String? = nil) {
        let home = home ?? Self.home
        for provider in ["\(home)/Library/CloudStorage/", "\(home)/Library/Mobile Documents/"]
            where path.hasPrefix(provider) {
            self.path = provider + (path.dropFirst(provider.count).split(separator: "/").first ?? "")
            return
        }
        self.path = mounts.filter { path == $0 || path.hasPrefix($0 + "/") }.max { $0.count < $1.count } ?? "/"
    }

    private static let home = NSHomeDirectory()
    private static let mounts = MountList()

    /// The mounts, read at most once a second: every photo request asks which drive it is for, and
    /// reading the list each time took most of that, on the main thread.
    private final class MountList: @unchecked Sendable {
        private let lock = NSLock()
        private var list: (paths: [String], readAt: ContinuousClock.Instant)?

        func current() -> [String] {
            lock.withLock {
                let now = ContinuousClock.now
                if let list, now - list.readAt < .seconds(1) { return list.paths }
                let paths = VolumeID.mountPoints()
                list = (paths, now)
                return paths
            }
        }
    }

    private static func mountPoints() -> [String] {
        var mounts: [String] = []
        let count = getfsstat(nil, 0, MNT_NOWAIT)
        guard count > 0 else { return mounts }
        // Room for a volume mounted since counting.
        var stats = Array(repeating: statfs(), count: Int(count) + 4)
        let size = Int32(stats.count * MemoryLayout<statfs>.stride)
        let filled = getfsstat(&stats, size, MNT_NOWAIT)
        for index in 0..<max(0, Int(filled)) {
            let path = withUnsafeBytes(of: &stats[index].f_mntonname) {
                String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self)
            }
            // The system's own volumes are one disk.
            if path != "/", !path.hasPrefix("/System/Volumes/") { mounts.append(path) }
        }
        return mounts
    }
}

/// Runs file reads and writes that may block on a few GCD threads per volume and kind of work.
/// A drive that doesn't answer then holds up only its own work, never the interface, Swift
/// concurrency's threads or folders on other drives.
enum VolumeIO {
    enum Kind: Hashable, Sendable {
        /// Opening and scanning a folder the user chose.
        case open
        /// Listing subfolders for the sidebar.
        case tree
        /// Checks nobody is waiting for, such as whether folders are still there.
        case check
        /// Reading one photo's metadata.
        case metadata
        /// Moving, copying, deleting and rotating photos.
        case change

        fileprivate var threads: Int { self == .open ? 4 : 3 }
        fileprivate var qualityOfService: QualityOfService {
            self == .tree || self == .check ? .utility : .userInitiated
        }
    }

    /// How long a folder may take before the app says it is not responding.
    static let timeout: Duration = .seconds(8)
    static let notRespondingMessage = "The folder is not responding."

    private struct Lane: Hashable {
        let volume: VolumeID
        let kind: Kind
    }

    private final class Lanes: @unchecked Sendable {
        private let lock = NSLock()
        private var queues: [Lane: OperationQueue] = [:]

        func queue(_ lane: Lane) -> OperationQueue {
            lock.withLock {
                if let queue = queues[lane] { return queue }
                let queue = OperationQueue()
                queue.name = "PhotoViewer.VolumeIO.\(lane.kind)"
                queue.maxConcurrentOperationCount = lane.kind.threads
                queue.qualityOfService = lane.kind.qualityOfService
                queues[lane] = queue
                return queue
            }
        }
    }

    private static let lanes = Lanes()

    /// Runs `work`, which touches `url`, off the main thread.
    static func run<T: Sendable>(_ kind: Kind, on url: URL, _ work: @escaping @Sendable () -> T) async -> T {
        let queue = lanes.queue(Lane(volume: VolumeID(url), kind: kind))
        return await withCheckedContinuation { continuation in
            queue.addOperation { continuation.resume(returning: work()) }
        }
    }

    /// Runs `work` unless the calling task is cancelled before its turn, and returns nil then.
    static func runUnlessCancelled<T: Sendable>(_ kind: Kind, on url: URL,
                                                _ work: @escaping @Sendable () -> T) async -> T? {
        let cancelled = CancelFlag()
        return await withTaskCancellationHandler {
            await run(kind, on: url) { cancelled.isSet ? nil : work() }
        } onCancel: {
            cancelled.set()
        }
    }

    private final class CancelFlag: @unchecked Sendable {
        private let lock = NSLock()
        private var value = false
        var isSet: Bool { lock.withLock { value } }
        func set() { lock.withLock { value = true } }
    }
}

extension URL {
    /// This folder as the app spells it: without `.`, `..` or a leading `/private`, and ending in a
    /// slash. Equals `standardizedFileURL` for an existing folder, but never reads the disk, which
    /// would freeze the window when done on the main thread for a drive that doesn't answer.
    var normalizedFolderURL: URL {
        var path = standardized.path
        for prefix in ["/private/var", "/private/tmp", "/private/etc"]
            where path == prefix || path.hasPrefix(prefix + "/") {
            path.removeFirst("/private".count)
        }
        return URL(fileURLWithPath: path, isDirectory: true)
    }
}
