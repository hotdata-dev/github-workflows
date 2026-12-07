#!/usr/bin/env bash
#
# Usage: tests/prompt-notices-test.sh <path to claude-pr-review-prompt.md>
#
# The truncation notices are a contract between two repositories: scripts/gather-review-context.sh
# here emits them, and the review prompt in hotdata-dev/automated-code-review is what turns one
# into a re-fetch instead of a review of half a diff. Two of them had already drifted once -- the
# byte-cap notices were reworded and the prompt kept quoting the old text, so the notice that
# fires on the quote-dense diffs the budget exists to catch matched nothing the reviewer was told
# to look for. Nothing failed, because nothing was checking.
#
# The prompt is private, so it is not in this checkout and the path is an argument. Both sides
# run this file: tests.yml here checks a script change against the prompt on the private repo's
# main, and the private repo's CI checks a prompt change against this script on main. Only the
# notice strings are printed, and they are already public in the script.
set -euo pipefail

cd "$(dirname "$0")/.."

PROMPT=${1:?usage: $0 <path to claude-pr-review-prompt.md>}
CONTEXT_SCRIPT=scripts/gather-review-context.sh
failures=0

if [ ! -r "$PROMPT" ]; then
  echo "FAIL cannot read the prompt at $PROMPT; the contract check proves nothing" >&2
  exit 1
fi

# Extracted from the script rather than listed here: a third copy of these strings would drift
# the same way the second did.
notice_count=0
while IFS= read -r notice; do
  [ -n "$notice" ] || continue
  notice_count=$((notice_count + 1))
  if grep -qF -- "$notice" "$PROMPT"; then
    echo "ok   the prompt quotes the \"$notice\" notice"
  else
    echo "FAIL the script emits \"$notice\" but the prompt does not quote it"
    echo "     the reviewer is not told that notice means the block is incomplete"
    failures=$((failures + 1))
  fi
done <<EOF
$(sed -n "s/^NOTICE_[A-Z_]*='\(.*\)'$/\1/p" "$CONTEXT_SCRIPT")
EOF
if [ "$notice_count" -lt 4 ]; then
  echo "FAIL found $notice_count NOTICE_* constants in $CONTEXT_SCRIPT, expected at least 4" >&2
  echo "     the notices moved back to their call sites, so nothing ties them to the prompt" >&2
  failures=$((failures + 1))
fi

if [ "$failures" -eq 0 ]; then
  echo "all tests passed"
else
  echo "$failures test(s) failed"
  exit 1
fi
