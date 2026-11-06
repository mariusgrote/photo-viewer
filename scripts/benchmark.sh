#!/bin/sh
# Runs the performance benchmarks in Tests/PhotoViewerBenchmarks with a release build.
#
#   scripts/benchmark.sh                      Print timings for the working tree.
#   scripts/benchmark.sh --compare main       Also run the same benchmarks against main's code
#                                             and fail if any got slower than the threshold.
#   --threshold <percent>                     Allowed slowdown of a median (default 25).
#   --summary <file>                          Append the Markdown comparison to this file.
#
# When comparing, each side runs once. Benchmarks that look slower then run twice more, the sides
# alternating, and fail only if they were slower every time. A machine that slows down partway
# through slows one side once, so this rules it out without running every benchmark again.
#
# Results are written to .build/benchmarks/. Compare on an idle machine on power: numbers from
# different machines, or from a busy one, are not comparable.
set -eu
cd "$(dirname "$0")/.."
root=$(pwd)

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

out_dir="$root/.build/benchmarks"
mkdir -p "$out_dir"
current="$out_dir/current.jsonl"
base="$out_dir/base.jsonl"
rm -f "$current" "$base"

# Appends a result line per benchmark to $2. $3 limits the run to some tests.
run_benchmarks() {
    (cd "$1" && PHOTOVIEWER_BENCHMARKS=1 PHOTOVIEWER_BENCHMARK_OUTPUT="$2" \
        swift test -c release --filter "${3:-PhotoViewerBenchmarks}")
}

report() {
    if [ -n "$summary" ]; then
        swift scripts/compare-benchmarks.swift "$@" | tee -a "$summary"
    else
        swift scripts/compare-benchmarks.swift "$@"
    fi
}

if [ -z "$compare" ]; then
    run_benchmarks "$root" "$current"
    report --threshold "$threshold" "$current"
    exit 0
fi

# Check out the base in a reused worktree, so its build is cached between runs.
base_dir="$out_dir/base-worktree"
base_commit=$(git rev-parse --verify "$compare^{commit}")
git worktree prune
# Require .git in the folder itself: without it, git would find the enclosing repository instead.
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

if ! run_benchmarks "$base_dir" "$base"; then
    message="Benchmarks could not run against $compare, probably because they use code added since. No comparison was made."
    echo "$message" >&2
    rm -f "$base"
    [ -n "$summary" ] && printf '%s\n' "$message" >> "$summary"
    run_benchmarks "$root" "$current"
    report --threshold "$threshold" "$current"
    exit 0
fi
run_benchmarks "$root" "$current"

suspects=$(swift scripts/compare-benchmarks.swift --threshold "$threshold" --suspects "$base" "$current")
if [ -n "$suspects" ]; then
    echo "Running again to confirm: $(echo "$suspects" | tr '|' ' ')"
    run_benchmarks "$root" "$current" "$suspects"
    run_benchmarks "$base_dir" "$base" "$suspects"
    run_benchmarks "$base_dir" "$base" "$suspects"
    run_benchmarks "$root" "$current" "$suspects"
fi
report --threshold "$threshold" --base-label "$compare" "$base" "$current"
