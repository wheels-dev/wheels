#!/usr/bin/env bash
# Retire the older auto-bump PRs when a newer engine bump supersedes them.
#
# The daily RustCFML version check opens one PR per release; when a newer release
# is accepted before the previous PR is merged, the old one is stale and must not
# stay open (three stacked for days in #4711/#4712/#4713). Only PRs authored by
# the automation bot on an auto-bump/rustcfml-* branch are considered, so a
# human branch that happens to match is never closed.
#
# Usage: close-superseded-bumps.sh <new-pr-number> [dry-run]
set -euo pipefail

NEW_PR="${1:?usage: close-superseded-bumps.sh <new-pr-number> [dry-run]}"
DRY_RUN="${2:-false}"

echo "New bump PR: #${NEW_PR} (dry-run: ${DRY_RUN})"

# gh reports the token-authored bot as "app/github-actions" in pr list, while
# the REST API reports "github-actions[bot]"; accept both.
FOUND=0
while IFS=$'\t' read -r NUMBER BRANCH CREATED; do
  [ -n "$NUMBER" ] || continue
  FOUND=1
  if [ "$NUMBER" = "$NEW_PR" ]; then
    continue
  fi
  if [ "$DRY_RUN" = "true" ]; then
    echo "would close #${NUMBER} (${BRANCH}, opened ${CREATED}) — superseded by #${NEW_PR}"
    continue
  fi
  echo "Closing #${NUMBER} (${BRANCH}) — superseded by #${NEW_PR}"
  gh pr comment "$NUMBER" --body "Superseded by #${NEW_PR}, which pins a newer RustCFML release. Closing so the bump queue does not stack."
  gh pr close "$NUMBER" --reason "not planned"
done < <(
  gh pr list --state open --limit 200 \
    --json number,headRefName,author,createdAt \
    --jq '.[]
      | select(.author.login == "github-actions[bot]" or .author.login == "app/github-actions")
      | select(.headRefName | startswith("auto-bump/rustcfml-"))
      | [.number, .headRefName, .createdAt] | @tsv'
)

if [ "$FOUND" -eq 0 ]; then
  echo "No open auto-bump PRs."
fi
