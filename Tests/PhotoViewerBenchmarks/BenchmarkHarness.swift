import Foundation
import QuartzCore
import XCTest

/// One benchmark's timings, written as a JSON line to `PHOTOVIEWER_BENCHMARK_OUTPUT`.
struct BenchmarkResult: Codable {
    let name: String
    let unit: String
    let median: Double
    let min: Double
    let samples: [Double]
    /// The test that recorded it, as `Class/testMethod`, so a suspected regression can be re-run alone.
    let test: String
}

/// Base class for benchmarks. They are skipped unless `PHOTOVIEWER_BENCHMARKS=1`, so a plain
/// `swift test` stays fast. Run them with `scripts/benchmark.sh`.
@MainActor
class BenchmarkCase: XCTestCase {
    override func setUp() async throws {
        try await super.setUp()
        try XCTSkipUnless(ProcessInfo.processInfo.environment["PHOTOVIEWER_BENCHMARKS"] == "1",
                          "Set PHOTOVIEWER_BENCHMARKS=1 or run scripts/benchmark.sh")
    }

    /// Runs `iteration` once to warm up, then `iterations` times, and records the durations it
    /// returns. Each iteration does its own setup and times only the work under test with `measure`.
    func benchmark(_ name: String, iterations: Int = 7,
                   _ iteration: () async throws -> Duration) async throws {
        _ = try await iteration()
        var samples: [Double] = []
        for _ in 0..<iterations {
            let duration = try await iteration()
            samples.append(Double(duration.components.seconds) * 1000
                           + Double(duration.components.attoseconds) / 1e15)
        }
        let sorted = samples.sorted()
        let result = BenchmarkResult(name: name, unit: "ms", median: sorted[sorted.count / 2],
                                     min: sorted[0], samples: samples, test: testFilter)
        print(String(format: "[benchmark] %@: median %.2f ms, min %.2f ms", name, result.median, result.min))
        guard let path = ProcessInfo.processInfo.environment["PHOTOVIEWER_BENCHMARK_OUTPUT"] else { return }
        var line = try JSONEncoder().encode(result)
        line.append(UInt8(ascii: "\n"))
        if let handle = FileHandle(forWritingAtPath: path) {
            defer { try? handle.close() }
            try handle.seekToEnd()
            try handle.write(contentsOf: line)
        } else {
            try line.write(to: URL(fileURLWithPath: path))
        }
    }

    /// This test as `swift test --filter` names it: `Class/testMethod`. XCTest names it
    /// `-[Module.Class testMethod]`.
    private var testFilter: String {
        let parts = name.trimmingCharacters(in: CharacterSet(charactersIn: "-[]")).split(separator: " ")
        guard parts.count == 2, let type = parts[0].split(separator: ".").last else { return name }
        return "\(type)/\(parts[1])"
    }

    func measure(_ work: () async throws -> Void) async rethrows -> Duration {
        let clock = ContinuousClock()
        let start = clock.now
        try await work()
        return clock.now - start
    }

    /// Polls `condition`, failing the benchmark if it does not hold within `timeout`.
    func waitUntil(timeout: Duration = .seconds(30), _ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + timeout
        while !condition() {
            guard ContinuousClock.now < deadline else {
                XCTFail("Timed out waiting for the benchmark to settle")
                throw CancellationError()
            }
            try await Task.sleep(for: .milliseconds(1))
        }
    }

    /// Lets AppKit and SwiftUI process pending updates, layout, and drawing.
    func drainMainRunLoop() {
        RunLoop.current.run(until: Date())
        CATransaction.flush()
    }
}

