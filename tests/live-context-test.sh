#!/usr/bin/env bash
#
# Runs this commit's context script against the pull request it is part of, on a real runner,
# with the real gh and the job's real token.
#
# tests/context-step-test.sh builds the checkout it needs and stubs gh, so everything it proves
# is conditional on the fixture being shaped like the runner. This file is the other half: the
# merge ref as `actions/checkout` really leaves it at fetch-depth 2, the git the runner image
# really ships, and GitHub's own account of the pull request to compare against. The smoke job
# cannot stand in for it -- that one runs the workflow from this commit but the *script* from
# main, because the workflow checks the script out of main, so a change to the script is never
# executed by the pull request that makes it.
#
# The comparison is the point. The script computes the pull request's diff with git, from the
# merge base to the head, rather than asking the API for it, on the claim that the two are the
# same patch. Here that claim is checked against GitHub's own totals and GitHub's own hunks.
#
# Needs PR_NUMBER, REPO, HEAD_SHA, BASE_REF and GH_TOKEN, as the review workflow passes them,
# and a checkout of the pull request's merge ref two commits deep. tests.yml supplies both; it
# is not part of the suite that runs on a laptop.

set -euo pipefail

cd "$(dirname "$0")/.."

: "${PR_NUMBER:?run from tests.yml on a pull request}"
: "${REPO:?}" "${HEAD_SHA:?}" "${GH_TOKEN:?}"

WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT
mkdir -p "$WORK/rt"
failures=0

expect() {
  local actual=$1 want=$2 desc=$3
  if [ "$actual" = "$want" ]; then
    echo "ok   $desc"
  else
    echo "FAIL $desc:"
    printf '     expected: %s\n     got:      %s\n' "$want" "$actual"
    failures=$((failures + 1))
  fi
}

set +e
RUNNER_TEMP="$WORK/rt" GITHUB_OUTPUT="$WORK/out.txt" \
  PR_TITLE="${PR_TITLE:-}" PR_BODY="${PR_BODY:-}" BASE_REF="${BASE_REF:-}" \
  bash scripts/gather-review-context.sh > "$WORK/step.out" 2>&1
status=$?
set -e
# Annotations only: the script prints nothing else, and nothing from the pull request.
sed 's/^/     /' "$WORK/step.out"
expect "$status" "0" "the context script exits 0 on this pull request"

CTX="$WORK/ctx.txt"
awk '/^pr_context<</ { d = substr($0, 13); next } d && $0 == d { exit } d' "$WORK/out.txt" > "$CTX"
SPILL="$WORK/rt/review-context"

# The blocks that come from git, by the annotation each raises when it degrades. Any of these
# means the runner's checkout, its git or the job's token is not what the script assumes, and
# every review in the org would be degraded the same way.
#
# The annotations, not the sentences in the context: the script prints nothing to stdout but
# its own annotations, whereas the context holds the pull request's text -- and on a pull
# request that touches the script, the degraded sentences are in the patch.
for annotation in '::warning::Could not read the diff.' \
  '::warning::Could not read the merge base' \
  '::warning::Could not compute the diff since the last review.' \
  '::warning::The assembled review context did not fit'; do
  if grep -qF -- "$annotation" "$WORK/step.out"; then
    echo "FAIL the script raised \"$annotation\" on a real pull request"
    failures=$((failures + 1))
  else
    echo "ok   the script did not raise \"$annotation\""
  fi
done

# The list may be inline or moved to a file; the total is its first line either way.
LIST="$SPILL/changed-files.txt"
if [ ! -f "$LIST" ]; then
  LIST="$WORK/list.txt"
  awk '/^## Changed files$/ { p = 1; next } p && /^## / { exit } p' "$CTX" > "$LIST"
fi
ours=$(sed -n '1s/^\([0-9]*\) files, +\([0-9]*\) -\([0-9]*\)$/\1 \2 \3/p' "$LIST")
theirs=$(gh api "repos/${REPO}/pulls/${PR_NUMBER}" \
  --jq '"\(.changed_files) \(.additions) \(.deletions)"')
expect "$ours" "$theirs" \
  "git's files, additions and deletions for this pull request match GitHub's"

# One patch file per changed file, each holding one file's patch, whether or not the prompt
# needed them.
patches=$(find "$SPILL/diff" -name '*.patch' | wc -l | tr -d ' ')
expect "$patches" "${theirs%% *}" "there is one patch file per changed file"
expect "$(cat "$SPILL"/diff/*.patch | grep -c '^diff --git ')" "$patches" \
  "each patch file holds exactly one file's patch"

# The same hunks, at the same line numbers, as the diff GitHub serves for this pull request.
# The reviewer anchors inline comments by line number on the head commit, so this is the
# property that matters most about a patch computed here instead of fetched: totals can match
# while every hunk sits a few lines off, which is what diffing the merge ref against the base
# tip does once the base branch has changed the same file.
#
# GitHub refuses its own diff past 20,000 lines -- the reason the script does not use it -- so
# on a pull request that large there is nothing to compare against.
hunks() {
  grep -E '^(diff --git |@@ )' | sed -E 's/^(@@ [^@]*@@).*/\1/'
}
if gh pr diff "$PR_NUMBER" --repo "$REPO" > "$WORK/gh.diff" 2>/dev/null; then
  if [ "$(cat "$SPILL"/diff/*.patch | hunks)" = "$(hunks < "$WORK/gh.diff")" ]; then
    echo "ok   every hunk is at the line numbers GitHub's diff gives it"
  else
    echo "FAIL the patch files and GitHub's diff disagree about a file or a hunk's line numbers:"
    diff <(cat "$SPILL"/diff/*.patch | hunks) <(hunks < "$WORK/gh.diff") | head -20 | sed 's/^/     /'
    failures=$((failures + 1))
  fi
else
  echo "skip GitHub would not serve this pull request's diff; nothing to compare hunks against"
fi

# The patch reached the reviewer one way or the other: inline, or as named files.
if grep -q '^diff --git ' "$CTX" || grep -qF 'full diff not inlined' "$CTX" \
  || grep -qF 'changed files are not in the patch below' "$CTX"; then
  echo "ok   the patch is inline or the context names its files"
else
  echo "FAIL the context holds neither a patch nor a notice saying where it is"
  failures=$((failures + 1))
fi

if [ "$failures" -ne 0 ]; then
  echo "$failures test(s) failed"
  exit 1
fi
echo "all tests passed"
