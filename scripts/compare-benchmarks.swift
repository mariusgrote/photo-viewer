// Prints benchmark results from scripts/benchmark.sh as a Markdown table.
//
//   swift scripts/compare-benchmarks.swift [--threshold <percent>] [--base-label <name>] [base.jsonl] current.jsonl
//
// With two files, exits with status 1 when a benchmark's median is more than `threshold` percent
// and more than `noiseFloor` milliseconds slower than in the base.
import Foundation

struct Result: Decodable {
    let name: String
    let median: Double
    let min: Double
}

let noiseFloor = 2.0
var threshold = 25.0
var baseLabel = "base"
var files: [String] = []
var arguments = CommandLine.arguments.dropFirst()
while let argument = arguments.popFirst() {
    switch argument {
    case "--threshold": threshold = Double(arguments.popFirst() ?? "") ?? threshold
    case "--base-label": baseLabel = plain(arguments.popFirst() ?? baseLabel)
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
    let results = text.split(separator: "\n").prefix(200).compactMap {
        try? JSONDecoder().decode(Result.self, from: Data($0.utf8))
    }
    return results.compactMap { result in
        guard (0..<1e9).contains(result.median), (0..<1e9).contains(result.min), result.median > 0 else { return nil }
        return Result(name: plain(result.name), median: result.median, min: result.min)
    }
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
var regressions: [String] = []
print("### Benchmarks\n")
print("Median of each run; a regression is more than \(Int(threshold))% and \(Int(noiseFloor)) ms slower than `\(baseLabel)`.\n")
print("| Benchmark | \(baseLabel) | This change | Change |\n|---|---:|---:|---:|")
for result in current {
    guard let before = base[result.name] else {
        print("| `\(result.name)` | – | \(ms(result.median)) | new |")
        continue
    }
    let change = (result.median - before.median) / before.median * 100
    let regressed = change > threshold && result.median - before.median > noiseFloor
    let improved = change < -threshold && before.median - result.median > noiseFloor
    if regressed { regressions.append(result.name) }
    let marker = regressed ? " ❌" : improved ? " ✅" : ""
    print("| `\(result.name)` | \(ms(before.median)) | \(ms(result.median)) | \(String(format: "%+.0f%%", change))\(marker) |")
}
if regressions.isEmpty {
    print("\nNo regressions.")
} else {
    print("\nSlower than `\(baseLabel)`: \(regressions.map { "`\($0)`" }.joined(separator: ", ")).")
    exit(1)
}
