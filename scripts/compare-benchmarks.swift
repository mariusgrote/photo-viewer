// Prints benchmark results from scripts/benchmark.sh as a Markdown table.
//
//   swift scripts/compare-benchmarks.swift [--threshold <percent>] [--base-label <name>] [base.jsonl] current.jsonl
//   swift scripts/compare-benchmarks.swift [--threshold <percent>] --suspects base.jsonl current.jsonl
//
// A results file holds a line per benchmark per run; benchmarks that looked slower run more than
// once. The samples of all runs are pooled. With two files, exits with status 1 when a
// benchmark's pooled median is more than `threshold` percent and more than `noiseFloor`
// milliseconds slower than in the base, and it was slower in every run.
//
// --suspects prints the tests of benchmarks that look slower, as a `swift test --filter`
// pattern, so they can run again.
import Foundation

struct Line: Decodable {
    let name: String
    let median: Double
    let min: Double
    let samples: [Double]?
    let test: String?
}

/// One benchmark's results over all rounds.
struct Result {
    let name: String
    var test: String?
    /// Each run's median, in the order the runs went.
    var roundMedians: [Double] = []
    var samples: [Double] = []

    var median: Double { Self.median(samples) }
    var min: Double { samples.min() ?? 0 }

    static func median(_ values: [Double]) -> Double {
        let sorted = values.sorted()
        guard !sorted.isEmpty else { return 0 }
        let middle = sorted.count / 2
        return sorted.count % 2 == 1 ? sorted[middle] : (sorted[middle - 1] + sorted[middle]) / 2
    }
}

let noiseFloor = 2.0
var threshold = 25.0
var baseLabel = "base"
var suspectsOnly = false
var files: [String] = []
var arguments = CommandLine.arguments.dropFirst()
while let argument = arguments.popFirst() {
    switch argument {
    case "--threshold": threshold = Double(arguments.popFirst() ?? "") ?? threshold
    case "--base-label": baseLabel = plain(arguments.popFirst() ?? baseLabel)
    case "--suspects": suspectsOnly = true
    default: files.append(argument)
    }
}
guard (1...2).contains(files.count) else {
    FileHandle.standardError.write(Data("Pass one results file, or a base and a current one.\n".utf8))
    exit(2)
}

func load(_ path: String) -> [Result] {
    guard let text = try? String(contentsOfFile: path, encoding: .utf8) else {
        FileHandle.standardError.write(Data("Cannot read \(path)\n".utf8))
        exit(2)
    }
    // Results may come from untrusted pull request code, so keep only plain names and finite numbers.
    let valid = 0..<1e9
    var results: [Result] = []
    var positions: [String: Int] = [:]
    for text in text.split(separator: "\n").prefix(500) {
        guard let line = try? JSONDecoder().decode(Line.self, from: Data(text.utf8)),
              valid.contains(line.median), valid.contains(line.min), line.median > 0 else { continue }
        let samples = (line.samples ?? []).prefix(100).filter { valid.contains($0) }
        let name = plain(line.name)
        let index = positions[name] ?? results.count
        if index == results.count {
            positions[name] = index
            results.append(Result(name: name, test: line.test.map(plain)))
        }
        results[index].roundMedians.append(line.median)
        results[index].samples += samples.isEmpty ? [line.median] : Array(samples)
    }
    return results
}

/// Restricts text from result files to characters that cannot form Markdown, HTML, or mentions.
func plain(_ text: String) -> String {
    let allowed = Set("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._/-")
    return String(text.prefix(80).map { allowed.contains($0) ? $0 : "?" })
}

func ms(_ value: Double) -> String { String(format: "%.1f ms", value) }

let current = load(files.last!)
guard files.count == 2 else {
    print("| Benchmark | Median | Fastest |\n|---|---:|---:|")
    for result in current { print("| `\(result.name)` | \(ms(result.median)) | \(ms(result.min)) |") }
    exit(0)
}

let base = Dictionary(load(files[0]).map { ($0.name, $0) }, uniquingKeysWith: { first, _ in first })

struct Comparison {
    let change: Double
    let runs: Int
    let slowerRuns: Int
    let regressed: Bool
    let improved: Bool
}

func compare(_ result: Result, _ before: Result) -> Comparison {
    let change = (result.median - before.median) / before.median * 100
    let runs = Swift.min(result.roundMedians.count, before.roundMedians.count)
    let slower = (0..<runs).filter { result.roundMedians[$0] > before.roundMedians[$0] }.count
    let faster = (0..<runs).filter { result.roundMedians[$0] < before.roundMedians[$0] }.count
    return Comparison(
        change: change, runs: runs, slowerRuns: slower,
        regressed: change > threshold && result.median - before.median > noiseFloor && slower == runs,
        improved: change < -threshold && before.median - result.median > noiseFloor && faster == runs)
}

if suspectsOnly {
    let tests = current.filter { result in
        guard let before = base[result.name] else { return false }
        return compare(result, before).regressed
    }.compactMap(\.test)
    print(Array(Set(tests)).sorted().joined(separator: "|"))
    exit(0)
}

var regressions: [String] = []
print("### Benchmarks\n")
print("Median of all samples. Benchmarks that look slower run twice more, alternating with `\(baseLabel)`. A regression is more than \(Int(threshold))% and \(Int(noiseFloor)) ms slower than `\(baseLabel)`, in every run.\n")
print("| Benchmark | \(baseLabel) | This change | Change |\n|---|---:|---:|---:|")
for result in current {
    guard let before = base[result.name] else {
        print("| `\(result.name)` | – | \(ms(result.median)) | new |")
        continue
    }
    let comparison = compare(result, before)
    if comparison.regressed { regressions.append(result.name) }
    let marker = comparison.regressed ? " ❌" : comparison.improved ? " ✅" : ""
    // After a re-run, show how many runs were slower, so a cleared false alarm is visible.
    let runs = comparison.runs > 1 ? " (slower in \(comparison.slowerRuns)/\(comparison.runs) runs)" : ""
    print("| `\(result.name)` | \(ms(before.median)) | \(ms(result.median)) | \(String(format: "%+.0f%%", comparison.change))\(marker)\(runs) |")
}
if regressions.isEmpty {
    print("\nNo regressions.")
} else {
    print("\nSlower than `\(baseLabel)`: \(regressions.map { "`\($0)`" }.joined(separator: ", ")).")
    exit(1)
}
