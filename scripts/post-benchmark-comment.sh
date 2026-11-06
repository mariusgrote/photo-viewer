#!/bin/bash
# Posts benchmark results downloaded from a CI run as one comment on their pull request, and
# updates that comment on later runs. Used by .github/workflows/benchmark-comment.yml.
#
# Everything in $RESULTS comes from a run of pull request code and is treated as untrusted data.
# Set DRY_RUN=1 to print the comment instead of posting it.
#
# Environment: REPO (owner/name), HEAD_SHA (the commit CI ran), RUN_URL, RESULTS (directory).
set -euo pipefail
cd "$(dirname "$0")/.."

marker='<!-- photo-viewer-benchmarks -->'

if [ ! -f "$RESULTS/pr-number" ]; then
    echo "No pull request number in the results; nothing to post."
    exit 0
fi
pr=$(head -c 20 "$RESULTS/pr-number" | tr -cd '0-9')
if [ -z "$pr" ]; then
    echo "The results name no valid pull request." >&2
    exit 1
fi

# The number comes from the artifact. Trust it only if that pull request's head is the commit CI
# ran; this also skips results that a newer push has already replaced.
pr_json=$(gh api "repos/$REPO/pulls/$pr")
pr_head=$(jq -r .head.sha <<<"$pr_json")
base_ref=$(jq -r .base.ref <<<"$pr_json" | tr -cd 'A-Za-z0-9._/-')
if [ "$pr_head" != "$HEAD_SHA" ]; then
    echo "Pull request #$pr is at $pr_head, not $HEAD_SHA; skipping these results."
    exit 0
fi

# Each results file is a few kilobytes; skip anything larger rather than parse it.
for file in base.jsonl current.jsonl; do
    if [ -f "$RESULTS/$file" ] && [ "$(wc -c <"$RESULTS/$file")" -gt 1000000 ]; then
        rm -f "$RESULTS/$file"
    fi
done

body=$(mktemp)
{
    echo "$marker"
    if [ -f "$RESULTS/base.jsonl" ] && [ -f "$RESULTS/current.jsonl" ]; then
        # Exit status 1 only reports a regression; the table already marks it.
        swift scripts/compare-benchmarks.swift --threshold 50 --base-label "$base_ref" \
            "$RESULTS/base.jsonl" "$RESULTS/current.jsonl" || true
    elif [ -f "$RESULTS/current.jsonl" ]; then
        echo "### Benchmarks"
        echo
        echo "The benchmarks could not run against the base branch, so there is no comparison."
        echo
        swift scripts/compare-benchmarks.swift "$RESULTS/current.jsonl" || true
    else
        echo "### Benchmarks"
        echo
        echo "The benchmarks did not finish. See the run for details."
    fi
    echo
    echo "<sub>Commit ${HEAD_SHA:0:7} · [CI run]($RUN_URL) · shared runners are noisy, so compare locally with \`scripts/benchmark.sh --compare $base_ref\` before trusting small changes.</sub>"
} >"$body"

if [ "${DRY_RUN:-0}" = 1 ]; then
    cat "$body"
    exit 0
fi

existing=$(gh api --paginate "repos/$REPO/issues/$pr/comments" \
    --jq ".[] | select(.user.login == \"github-actions[bot]\" and (.body | startswith(\"$marker\"))) | .id" | head -n 1)
if [ -n "$existing" ]; then
    gh api --silent -X PATCH "repos/$REPO/issues/comments/$existing" -F "body=@$body"
    echo "Updated the benchmark comment on #$pr."
else
    gh api --silent -X POST "repos/$REPO/issues/$pr/comments" -F "body=@$body"
    echo "Posted a benchmark comment on #$pr."
fi
