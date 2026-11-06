#!/bin/sh
# Runs the performance benchmarks in Tests/PhotoViewerBenchmarks with a release build.
#
#   scripts/benchmark.sh                      Print timings for the working tree.
#   scripts/benchmark.sh --compare main       Also run the same benchmarks against main's code
#                                             and fail if any got slower than the threshold.
#   --threshold <percent>                     Allowed slowdown of a median (default 25).
#   --summary <file>                          Append the Markdown comparison to this file.
#
# When comparing, both sides run at the same time on the same machine. A machine that slows down
# partway through, as shared CI runners do, then slows both sides alike instead of whichever ran
# second. Both are built and the fixtures written first, so neither side's timings overlap a build.
#
# CI runs the same comparison as separate steps, so the two sides can run as parallel steps:
#
#   scripts/benchmark.sh prepare <ref>        Check out <ref> in the base worktree.
#   scripts/benchmark.sh build base|current   Build one side. A base that fails to build is skipped.
#   scripts/benchmark.sh fixtures             Write the photo folders the benchmarks read.
#   scripts/benchmark.sh run base|current     Run one side's benchmarks.
#   scripts/benchmark.sh report [--threshold <percent>] [--summary <file>]
#
# Results are written to .build/benchmarks/. Compare on an idle machine on power: numbers from
# different machines, or from a busy one, are not comparable.
set -eu
cd "$(dirname "$0")/.."
root=$(pwd)
out_dir="$root/.build/benchmarks"
base_dir="$out_dir/base-worktree"
# Written by prepare: the ref compared with, and, when the base cannot build, why.
label_file="$out_dir/base-label"
unavailable_file="$out_dir/base-unavailable"
mkdir -p "$out_dir"

side_dir() {
    case "$1" in
        base) echo "$base_dir" ;;
        current) echo "$root" ;;
        *) echo "Unknown side: $1 (base or current)" >&2; exit 2 ;;
    esac
}

prepare() {
    base_commit=$(git rev-parse --verify "$1^{commit}")
    rm -f "$out_dir/base.jsonl" "$out_dir/current.jsonl" "$unavailable_file"
    printf '%s\n' "$1" > "$label_file"
    git worktree prune
    # Reuse the worktree, so its build is cached between runs. Require .git in the folder itself:
    # without it, git would find the enclosing repository instead.
    if [ -e "$base_dir/.git" ] && git -C "$base_dir" rev-parse --git-dir >/dev/null 2>&1; then
        git -C "$base_dir" checkout --quiet --force --detach "$base_commit"
        git -C "$base_dir" clean --quiet -fdx -e .build
    else
        # Missing, or stale because .build came from the CI cache or another clone, whose
        # .git/worktrees entry is gone. Recreate it, keeping the base's cached build.
        base_build="$out_dir/base-build.tmp"
        rm -rf "$base_build"
        if [ -d "$base_dir/.build" ]; then mv "$base_dir/.build" "$base_build"; fi
        rm -rf "$base_dir"
        git worktree add --quiet --detach "$base_dir" "$base_commit"
        if [ -d "$base_build" ]; then mv "$base_build" "$base_dir/.build"; fi
    fi
    # Run the current benchmarks against the base code, so both sides measure the same scenarios.
    rm -rf "$base_dir/Tests/PhotoViewerBenchmarks"
    cp -R Tests/PhotoViewerBenchmarks "$base_dir/Tests/PhotoViewerBenchmarks"
    if ! grep -q PhotoViewerBenchmarks "$base_dir/Package.swift"; then
        cp Package.swift "$base_dir/Package.swift"
    fi
}

# Builds through `swift test`, which compiles the app for `@testable import` as `swift build`
# does not. The only test it picks skips itself without PHOTOVIEWER_BENCHMARKS.
build_tests() {
    (cd "$1" && swift test -c release --filter BenchmarkFixtureSetup)
}

build() {
    if build_tests "$(side_dir "$1")"; then return 0; fi
    [ "$1" = base ] || exit 1
    echo "Benchmarks could not run against $(cat "$label_file"), probably because they use code added since. No comparison was made." \
        | tee "$unavailable_file" >&2
}

run_tests() {
    (cd "$1" && PHOTOVIEWER_BENCHMARKS=1 PHOTOVIEWER_BENCHMARK_OUTPUT="${2:-}" \
        swift test -c release --skip-build --filter "$3" --skip BenchmarkFixtureSetup)
}

fixtures() {
    (PHOTOVIEWER_BENCHMARKS=1 swift test -c release --skip-build --filter BenchmarkFixtureSetup)
}

run_side() {
    if [ "$1" = base ] && [ -f "$unavailable_file" ]; then
        echo "Skipping the base: it did not build."
        return 0
    fi
    rm -f "$out_dir/$1.jsonl"
    run_tests "$(side_dir "$1")" "$out_dir/$1.jsonl" PhotoViewerBenchmarks
}

report() {
    threshold=25
    summary=""
    while [ $# -gt 0 ]; do
        case "$1" in
            --threshold) threshold=$2; shift 2 ;;
            --summary) summary=$2; shift 2 ;;
            *) echo "Unknown option: $1" >&2; exit 2 ;;
        esac
    done
    {
        if [ -f "$unavailable_file" ]; then
            cat "$unavailable_file"
            swift scripts/compare-benchmarks.swift --threshold "$threshold" "$out_dir/current.jsonl"
        else
            swift scripts/compare-benchmarks.swift --threshold "$threshold" --base-label "$(cat "$label_file")" \
                "$out_dir/base.jsonl" "$out_dir/current.jsonl"
        fi
    } > "$out_dir/report.md" && status=0 || status=$?
    cat "$out_dir/report.md"
    if [ -n "$summary" ]; then cat "$out_dir/report.md" >> "$summary"; fi
    return "$status"
}

case "${1:-}" in
    prepare) prepare "$2"; exit 0 ;;
    build) build "$2"; exit 0 ;;
    fixtures) build_tests "$root"; fixtures; exit 0 ;;
    run) run_side "$2"; exit 0 ;;
    report) shift; report "$@"; exit $? ;;
esac

compare=""
threshold=25
summary=""
while [ $# -gt 0 ]; do
    case "$1" in
        --compare) compare=$2; shift 2 ;;
        --threshold) threshold=$2; shift 2 ;;
        --summary) summary=$2; shift 2 ;;
        *) echo "Unknown option: $1" >&2; exit 2 ;;
    esac
done

if [ -z "$compare" ]; then
    build_tests "$root"
    fixtures
    rm -f "$out_dir/current.jsonl"
    run_tests "$root" "$out_dir/current.jsonl" PhotoViewerBenchmarks
    swift scripts/compare-benchmarks.swift --threshold "$threshold" "$out_dir/current.jsonl"
    exit 0
fi

prepare "$compare"
build base
build current
fixtures
# Each side's output goes to its own log, so the two don't interleave.
run_side base > "$out_dir/base.log" 2>&1 &
base_pid=$!
run_side current > "$out_dir/current.log" 2>&1 &
current_pid=$!
failed=0
wait "$base_pid" || { failed=1; echo "The base benchmarks failed:" >&2; cat "$out_dir/base.log" >&2; }
wait "$current_pid" || { failed=1; echo "The benchmarks failed:" >&2; cat "$out_dir/current.log" >&2; }
[ "$failed" = 0 ] || exit 1
if [ -n "$summary" ]; then report --threshold "$threshold" --summary "$summary"; else report --threshold "$threshold"; fi
