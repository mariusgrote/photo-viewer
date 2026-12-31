import Foundation
import XCTest
@testable import PhotoViewer

final class VolumeIOTests: XCTestCase {
    func testDriveIsTheInnermostMountOrCloudFolder() {
        let mounts = ["/Volumes/NAS", "/Volumes/NAS/inner", "/Users/me/mount"]
        func drive(_ path: String) -> String { VolumeID(path: path, mounts: mounts, home: "/Users/me").path }

        XCTAssertEqual(drive("/Users/me/Pictures/a.jpg"), "/")
        XCTAssertEqual(drive("/Volumes/NAS"), "/Volumes/NAS")
        XCTAssertEqual(drive("/Volumes/NAS/2026/a.jpg"), "/Volumes/NAS")
        XCTAssertEqual(drive("/Volumes/NAS 2/a.jpg"), "/")
        XCTAssertEqual(drive("/Volumes/NAS/inner/a.jpg"), "/Volumes/NAS/inner")
        XCTAssertEqual(drive("/Users/me/mount/a.jpg"), "/Users/me/mount")
        XCTAssertEqual(drive("/Users/me/Library/CloudStorage/OneDrive-Work/2026/a.jpg"),
                       "/Users/me/Library/CloudStorage/OneDrive-Work")
        XCTAssertNotEqual(drive("/Users/me/Library/CloudStorage/OneDrive-Work"),
                          drive("/Users/me/Library/CloudStorage/Dropbox"))
    }

    func testStuckReadsHoldUpOnlyTheirOwnDrive() async {
        let gate = DispatchSemaphore(value: 0)
        let cloud = URL(fileURLWithPath: NSHomeDirectory() + "/Library/CloudStorage/Test-\(UUID().uuidString)",
                        isDirectory: true)
        let stuck = (0..<20).map { _ in Task { await VolumeIO.run(.open, on: cloud) { gate.wait() } } }
        try? await Task.sleep(for: .milliseconds(100))

        let answer = await VolumeIO.run(.open, on: URL(fileURLWithPath: "/tmp", isDirectory: true)) { 42 }
        XCTAssertEqual(answer, 42)

        stuck.forEach { _ in gate.signal() }
        for task in stuck { await task.value }
    }

    func testWorkCancelledBeforeItsTurnIsSkipped() async {
        let task = Task {
            try? await Task.sleep(for: .seconds(10))
            return await VolumeIO.runUnlessCancelled(.open, on: URL(fileURLWithPath: "/tmp", isDirectory: true)) { true }
        }
        task.cancel()
        let result = await task.value
        XCTAssertNil(result)
    }

    func testNormalizedFolderMatchesStandardizedExistingFolder() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        XCTAssertEqual(root.normalizedFolderURL, root.standardizedFileURL)
        let long = URL(fileURLWithPath: "/private" + root.path + "/../" + root.lastPathComponent)
        XCTAssertEqual(long.normalizedFolderURL, root.standardizedFileURL)
    }
}
