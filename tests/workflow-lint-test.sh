#!/usr/bin/env bash
#
# Asserts the workflows are valid to GitHub, not merely valid YAML.
#
# This file exists because of an outage. A shell comment inside a `run:` block explained that
# PR title and body deliberately avoid an Actions expression -- and spelled the delimiter out
# to say so. Actions parses those delimiters everywhere in a workflow file, including inside
# a run block's shell comments, and an empty pair is a syntax error. The workflow became
# unparseable, so every run started with zero jobs, the required check never reported, and
# every open pull request across the org sat behind "Please close and reopen the PR to
# trigger this workflow" until the comment was reworded.
#
# Nothing in the previous suite could see it. `yaml.safe_load` accepts the file, the shell
# runs the comment happily, and tests/context-step-test.sh explicitly *exempted* comments
# from its delimiter check. The lesson is narrow and worth encoding: YAML-valid is not
# Actions-valid, and the gap is expression syntax.
#
# actionlint is the real check and runs when available. The scan below is the part that
# always runs, because CI must not depend on a tool being installed to catch the specific
# defect that caused an outage.

set -euo pipefail

cd "$(dirname "$0")/.."

failures=0
WORKFLOW_FILE=.github/workflows/claude-pr-review.yml
TESTS_FILE=.github/workflows/tests.yml
CONTEXT_SCRIPT=scripts/gather-review-context.sh

# The delimiter, assembled rather than written, so this file does not trip its own scan.
OPEN="\${$(printf '%s' '{')"
CLOSE="$(printf '%s' '}')}"

# Actions loads .yaml as well as .yml, and an unscanned workflow would go unmentioned
# rather than reported.
shopt -s nullglob
WORKFLOWS=(.github/workflows/*.yml .github/workflows/*.yaml)
if [ "${#WORKFLOWS[@]}" -eq 0 ]; then
  echo "FAIL no workflow files found; the scan proves nothing"
  exit 1
fi

for wf in "${WORKFLOWS[@]}"; do
  # The distinction that caused the outage, and the one the scan has to make: a delimiter in
  # a *YAML* comment is stripped by the YAML parser and never reaches Actions, while the same
  # characters inside a block scalar are part of the string value and are parsed. So block
  # scalars are scanned line for line, comments included, and outside them YAML comment lines
  # are skipped. Scanning raw text without that distinction reports the harmless env: comment
  # that has sat in this workflow since before any of this and would train the reader to
  # ignore the check.
  bad=$(awk -v open="$OPEN" -v shut="$CLOSE" '
    function scan(line, where,    i, rest, j, expr) {
      while ((i = index(line, open)) > 0) {
        rest = substr(line, i + length(open))
        j = index(rest, shut)
        if (j == 0) { print FILENAME ":" FNR ": unterminated expression (" where ")"; return }
        expr = substr(rest, 1, j - 1)
        gsub(/^[ \t]+|[ \t]+$/, "", expr)
        # Empty and unterminated only. A character class over what an expression may contain
        # rejects valid ones -- hashFiles and format calls use slashes, braces and percent
        # signs that no reasonable class covers -- and a heuristic that hard-fails CI on
        # correct input gets deleted rather than fixed. actionlint checks the grammar
        # properly, and now actually runs in CI.
        if (expr == "")
          print FILENAME ":" FNR ": empty expression in " where \
            " -- Actions rejects the whole workflow"
        line = substr(rest, j + length(shut))
      }
    }
    {
      indent = match($0, /[^ ]/) - 1
      if (indent < 0) indent = length($0)
      if (in_block) {
        if ($0 ~ /^[ \t]*$/) next
        if (indent < block_indent) in_block = 0
        else { scan($0, "a block scalar (a shell comment counts)"); next }
      }
      if ($0 ~ /:[ \t]*[|>][-+0-9]*[ \t]*$/) {
        in_block = 1
        block_indent = indent + 1
        next
      }
      # Outside a block scalar a whole-line YAML comment is invisible to Actions.
      if ($0 ~ /^[ \t]*#/) next
      scan($0, "a value")
    }
  ' "$wf") || {
    echo "FAIL the expression scan itself failed on $wf; the scan proves nothing"
    failures=$((failures + 1))
    continue
  }
  if [ -n "$bad" ]; then
    echo "FAIL $wf has invalid Actions expressions:"
    printf '%s\n' "$bad" | sed 's/^/       /'
    failures=$((failures + 1))
  else
    echo "ok   $wf expressions are well formed"
  fi
done

# cancel-in-progress cancels whatever else is in the group, so the group needs a key that is
# never empty on any event the workflow accepts. It is keyed on the pull request number, and
# tests.yml calls this workflow on `push: branches: [main]` as well, where there is no pull
# request and that key expands to nothing -- collapsing every main-push run into one constant
# group. Two merges landing close together would then cancel each other, and because the
# cancellation lands on a *called* workflow it takes the caller's whole Tests run with it, so a
# commit on main silently loses its test signal.
#
# Checked as a property of the expression rather than by evaluating it: the PR number must be
# followed by a `||` fallback, so the group stays unique when there is no pull request.
group_line=$(grep -n '^  group:' "$WORKFLOW_FILE" | head -1)
if [ -z "$group_line" ]; then
  echo "FAIL $WORKFLOW_FILE has no workflow-level concurrency group; this check proves nothing"
  failures=$((failures + 1))
elif ! printf '%s\n' "$group_line" | grep -q 'pull_request\.number[[:space:]]*||'; then
  echo "FAIL the concurrency group keys on the pull request number with no fallback, so on a"
  echo "     push to main it collapses to a constant and concurrent merges cancel each other's"
  echo "     Tests run:"
  printf '%s\n' "$group_line" | sed 's/^/       /'
  failures=$((failures + 1))
else
  echo "ok   the concurrency group stays unique when there is no pull request"
fi

# Every read the context step makes needs a permission declared on the job, because the job
# declares `permissions:` explicitly and anything unlisted is `none`. That failure is silent
# by design -- each block degrades to its "could not read" sentence -- so a missing line here
# does not turn a run red, it just quietly empties the block. Two were missing on the first
# production run (checks and statuses), and no local test could see it: a personal access
# token has every scope, so the step works on a laptop and fails on the runner.
#
# The table is endpoint-shape to permission. It is deliberately coarse; the point is that
# adding a new API call to the step forces a decision about its permission.
step_script=$(cat "$CONTEXT_SCRIPT" 2>/dev/null || true)
# Fail loudly if the script went missing or shrank to nothing. check_permission returns early
# when the pattern is absent from the script, so an empty step_script silently turns all six
# checks into no-ops -- in the one file whose purpose is catching a permission that is silently
# missing. (declared fails safe: empty means every check reports FAIL.)
if [ "$(printf '%s\n' "$step_script" | wc -l)" -lt 100 ]; then
  echo "FAIL $CONTEXT_SCRIPT is missing or too short; the permission table proves nothing"
  failures=$((failures + 1))
fi
declared=$(awk '/^    permissions:$/ { p = 1; next } p && /^      [a-z-]+:/ { print $1 } p && /^    [a-z]/ { exit }' \
  "$WORKFLOW_FILE" | tr -d ':')

# check <pattern> <permission> <what it is for>
check_permission() {
  printf '%s\n' "$step_script" | grep -qF -- "$1" || return 0
  if printf '%s\n' "$declared" | grep -qx "$2"; then
    echo "ok   $2 is declared for $3"
  else
    echo "FAIL the step calls $3 but the job never grants $2: read"
    failures=$((failures + 1))
  fi
}

check_permission "/actions/jobs/" actions "the failing-job log excerpts"
check_permission "/issues/" issues "the PR conversation comments"
check_permission "statusCheckRollup" checks "the CheckRun half of the CI rollup"
check_permission "statusCheckRollup" statuses "the StatusContext half of the CI rollup"
check_permission "/compare/" contents "the since-last-review comparison"
check_permission "/pulls/" pull-requests "the PR reads"

# A missing context script has to fail loudly somewhere, and it cannot be the context step: that
# one is continue-on-error, so `bash <missing file>` exits 127 into a green run. The prompt
# document gets this for free -- `cat` on a missing file fails its step -- and the script needs an
# explicit check to match.
#
# Scoped to the step, not grepped over the file, because where the check sits is the whole property
# being asserted: the same `-f` test moved into the context step would satisfy a file-wide grep and
# prove nothing. So pull the one step and require both halves -- that it tests for the script, and
# that it is not continue-on-error.
precondition_step=$(awk '/^      - name: Verify the context step.s preconditions$/ { found = 1; next }
                         found && /^      - / { exit }
                         found { print }' "$WORKFLOW_FILE")
if [ -z "$precondition_step" ]; then
  echo "FAIL no 'Verify the context step's preconditions' step in $WORKFLOW_FILE; a missing"
  echo "     context script would exit 127 inside a continue-on-error step and leave the run"
  echo "     green with an empty context"
  failures=$((failures + 1))
elif ! printf '%s\n' "$precondition_step" | grep -q -- '-f .*gather-review-context\.sh\|script=.*gather-review-context\.sh'; then
  echo "FAIL the precondition step does not test for the context script:"
  printf '%s\n' "$precondition_step" | sed 's/^/       /'
  failures=$((failures + 1))
elif printf '%s\n' "$precondition_step" | grep -q 'continue-on-error'; then
  echo "FAIL the precondition step is continue-on-error, so the check it makes cannot fail the"
  echo "     job and proves nothing"
  failures=$((failures + 1))
else
  echo "ok   a missing context script fails the job rather than emptying the context"
fi

# The context step is continue-on-error, so everything it can fail at -- a checkout that does not
# deliver the script, a bad path, a rename that stops matching the sparse pattern -- leaves the run
# green with pr_context, threads and review_cycle all unset. Ungated, the review step then runs on
# that: a blank REVIEW CYCLE and an empty prior-comments block read as cycle 1 with nothing raised
# before, which is a false statement rather than a missing one, and it reaches every consumer repo
# at once. The script's own guards exist to stop exactly that claim, and they cannot help if the
# script never ran. So the review must be gated on the context step having succeeded.
# The condition is a folded block, so collect its continuation lines too: everything indented
# past the `if:` key, up to the next key of the step.
review_gate=$(awk '/^      - uses: anthropics\/claude-code-action/ { found = 1; next }
                   found && /^        if:/ { print; in_if = 1; next }
                   in_if && /^          / { print; next }
                   in_if { exit }' "$WORKFLOW_FILE")
if [ -z "$review_gate" ]; then
  echo "FAIL could not find the review step's if: in $WORKFLOW_FILE; this check proves nothing"
  failures=$((failures + 1))
elif ! printf '%s\n' "$review_gate" | grep -q "steps\.context\.outcome == 'success'"; then
  echo "FAIL the review step does not require the context step to have succeeded, so a failed"
  echo "     context read sends the model an empty context that reads as a clean cycle 1:"
  printf '%s\n' "$review_gate" | sed 's/^/       /'
  failures=$((failures + 1))
else
  echo "ok   the review step runs only when the context step succeeded"
fi

# Actions withholds secrets from pull_request runs whose head is a fork, so the App token step
# gets an empty private key and the job fails before any review happens -- a red check on every
# outside contribution in every consumer repo, for a review that could never have run. The job
# has to skip those instead. Two ways to get the guard wrong, both checked:
#   - head.repo.fork is true for any head repo that is itself a fork, including a same-repo
#     branch in a hotdata repo forked from upstream, so it would skip our own pull requests.
#     Comparing the head repo's full name to this repo is the question actually being asked.
#   - tests.yml runs this workflow on push to main, where there is no pull request and the head
#     repo expands to null. A bare comparison is then false and the smoke job silently skips on
#     main, so the guard must let a run without a pull request through -- keyed on the event
#     name, not on the payload being absent, because GitHub documents the pull_request payload
#     as empty for fork pull requests, and `!github.event.pull_request` would wave those in.
job_gate=$(awk '/^  review:$/ { found = 1; next }
                found && /^    if:/ { print; in_if = 1; next }
                in_if && /^      / { print; next }
                in_if { exit }' "$WORKFLOW_FILE")
if [ -z "$job_gate" ]; then
  echo "FAIL could not find the review job's if: in $WORKFLOW_FILE; this check proves nothing"
  failures=$((failures + 1))
elif ! printf '%s\n' "$job_gate" | grep -qF 'github.event.pull_request.head.repo.full_name == github.repository'; then
  echo "FAIL the review job does not skip pull requests from forks, which run without secrets"
  echo "     and fail at the App token step:"
  printf '%s\n' "$job_gate" | sed 's/^/       /'
  failures=$((failures + 1))
elif printf '%s\n' "$job_gate" | grep -qF '!github.event.pull_request'; then
  echo "FAIL the review job's no-PR bypass tests for an absent payload, which is also true of a"
  echo "     fork pull request's documented empty payload, so forks reach the App token step:"
  printf '%s\n' "$job_gate" | sed 's/^/       /'
  failures=$((failures + 1))
elif ! printf '%s\n' "$job_gate" | grep -qF "github.event_name != 'pull_request' ||"; then
  echo "FAIL the review job's fork guard is not bypassed when there is no pull request, so the"
  echo "     smoke run on push to main skips instead of proving the workflow starts:"
  printf '%s\n' "$job_gate" | sed 's/^/       /'
  failures=$((failures + 1))
else
  echo "ok   the review job skips fork pull requests and still runs without one"
fi

# Draft pull requests are reviewed like any other. A ruleset-injected workflow only fires on the
# default activity types -- opened, synchronize, reopened -- and GitHub ignores the `types:` the
# file declares, so ready_for_review never reaches it. Skipping drafts therefore meant a draft
# marked ready with no later push merged unreviewed: 8 of 48 draft-to-ready PRs in the 90 days
# to 2026-10-21. Reviewing drafts costs about 4.5% more runs, since drafts are 3% of PRs.
if [ -z "$job_gate" ]; then
  : # already reported above
elif printf '%s\n' "$job_gate" | grep -qF 'draft'; then
  echo "FAIL the review job skips drafts, and a ruleset workflow never sees ready_for_review,"
  echo "     so a draft marked ready without another push merges unreviewed:"
  printf '%s\n' "$job_gate" | sed 's/^/       /'
  failures=$((failures + 1))
else
  echo "ok   the review job reviews draft pull requests"
fi

# The table above forces a new API call in the context step to declare its permission on the
# review job. That does nothing for the smoke job in tests.yml, which calls the review workflow
# and has to grant the same set by hand: a caller cannot give a reusable workflow more than it
# holds, so a permission added on one side and not the other fails the smoke job with Actions'
# "is requesting 'x: read', but is only allowed 'x: none'" -- loud, but on a file that looks
# unrelated to the change that caused it. Asserting the two match keeps the claim in tests.yml's
# comment true by construction instead of by review.
#
# Name and value both, so pull-requests: write degrading to read is caught too.
perm_pairs() {
  awk '/^    permissions:$/ { p = 1; next }
       p && /^      [a-z-]+:[[:space:]]/ { print $1, $2 }
       p && /^    [a-z]/ { exit }' "$1" | sort
}
review_perms=$(perm_pairs "$WORKFLOW_FILE")
smoke_perms=$(perm_pairs "$TESTS_FILE")
if [ -z "$review_perms" ] || [ -z "$smoke_perms" ]; then
  echo "FAIL a permissions block came back empty (review: $(printf '%s' "$review_perms" | wc -l)," \
    "smoke: $(printf '%s' "$smoke_perms" | wc -l)); the parity check proves nothing"
  failures=$((failures + 1))
elif [ "$review_perms" != "$smoke_perms" ]; then
  echo "FAIL the smoke job in $TESTS_FILE does not grant what the review job declares."
  echo "     A caller cannot grant a reusable workflow more than it holds, so the smoke job"
  echo "     fails until both sides agree. Difference (< review job, > smoke job):"
  diff <(printf '%s\n' "$review_perms") <(printf '%s\n' "$smoke_perms") | sed 's/^/       /'
  failures=$((failures + 1))
else
  echo "ok   the smoke job grants exactly what the review job declares"
fi

# The review prompt is private, and every public consumer repo publishes its run logs. Actions
# prints a step's `with:` inputs at the top of its log, and claude-code-action re-exposes its
# inputs as PROMPT and ALL_INPUTS env vars on an inner step, which Actions prints too -- so a
# prompt passed as an input was published in full on every review in every public repo
# (hotdata-cli run 47180563519 carries it three times). Moving the file to a private repo hid
# nothing while that was true. The prompt therefore has to reach the CLI as a file path, and no
# step may lift its text into an output, an env var, or an input.
#
# The file sits under runner.temp rather than in the workspace: the action rewrites
# workspace files named by --append-system-prompt-file from the base branch on untrusted pull
# requests, and the reviewer's rg/Glob/Read search the workspace.
#
# Checked per step rather than by matching the shape that leaked, because the next leak will not
# be spelled the same way: the old step wrote `echo "content<<EOF" >> $GITHUB_OUTPUT` on lines
# that never named the file. So: no step that touches the prompt may write an output, an env var
# or a summary, and the review step may read outputs only from the context step, whatever id a
# prompt-loading step is given.

# steps_matching <file> <awk regex> -- each step whose non-comment lines match, then a separator.
# A step runs from its `      - ` line to the next one or to the next job-level key.
steps_matching() {
  awk -v pat="$2" '
    function flush() { if (buf != "" && buf ~ pat) printf "%s----STEP----\n", buf; buf = "" }
    /^      - / { flush(); buf = $0 "\n"; next }
    /^ {0,4}[A-Za-z]/ { flush(); next }
    /^[ \t]*#/ { next }
    buf != "" { buf = buf $0 "\n" }
    END { flush() }' "$1"
}
review_step=$(steps_matching "$WORKFLOW_FILE" 'uses: anthropics/claude-code-action')
prompt_steps=$(steps_matching "$WORKFLOW_FILE" 'claude-pr-review-prompt')
foreign_outputs=$(printf '%s\n' "$review_step" | grep -oE 'steps\.[A-Za-z0-9_-]+\.outputs' \
  | grep -vx 'steps\.context\.outputs' || true)
prompt_flag=$(printf '%s\n' "$review_step" \
  | grep -oE -- '--append-system-prompt-file .*' || true)
if [ -z "$review_step" ] || [ -z "$prompt_steps" ]; then
  echo "FAIL could not find the review step or the steps that load the prompt in $WORKFLOW_FILE;"
  echo "     the prompt leak check proves nothing"
  failures=$((failures + 1))
elif printf '%s\n' "$prompt_steps" | grep -qE 'GITHUB_OUTPUT|GITHUB_ENV|GITHUB_STEP_SUMMARY'; then
  echo "FAIL a step that touches the review prompt writes a step output, env var or summary,"
  echo "     which Actions prints in the log -- public on every public consumer repo:"
  printf '%s\n' "$prompt_steps" | grep -E 'GITHUB_OUTPUT|GITHUB_ENV|GITHUB_STEP_SUMMARY' \
    | sed 's/^/       /'
  failures=$((failures + 1))
elif [ -n "$foreign_outputs" ]; then
  echo "FAIL the review step reads outputs other than the context step's, and its inputs are"
  echo "     printed in the log: $(printf '%s' "$foreign_outputs" | tr '\n' ' ')"
  failures=$((failures + 1))
elif [ -z "$prompt_flag" ]; then
  echo "FAIL the review step does not load the prompt with --append-system-prompt-file, so the"
  echo "     prompt is either missing or passed as an input that Actions logs"
  failures=$((failures + 1))
elif ! printf '%s\n' "$prompt_flag" | grep -qF "${OPEN} runner.temp ${CLOSE}/"; then
  echo "FAIL the prompt file is not under runner.temp: $prompt_flag"
  echo "     a workspace path is rewritten from the base branch on untrusted PRs and is in the"
  echo "     reviewer's search path"
  failures=$((failures + 1))
else
  echo "ok   the review prompt reaches the CLI as a file, never as a logged input"
fi

# A checkout persists its token for later git commands: v6 writes it to a credentials file under
# $RUNNER_TEMP and points the clone's .git/config at it, and the post-job step finds it through
# that config to delete it. The App-token checkouts need no later git command, and the reviewer
# runs after them with Read access to $RUNNER_TEMP, holding a token that reads every repo the App
# is installed on -- the private prompt repo included. Deleting the prompt checkout made it worse:
# the config went, so the post-job cleanup could no longer find the file.
app_checkouts=$(for wf in "$WORKFLOW_FILE" "$TESTS_FILE"; do
  steps_matching "$wf" 'steps\.app-token\.outputs\.token'
done | awk '/^      - uses: actions\/checkout/ { keep = 1 } keep { print } /^----STEP----$/ { keep = 0 }')
app_checkout_count=$(printf '%s\n' "$app_checkouts" | grep -c '^      - uses: actions/checkout' || true)
unpersisted_count=$(printf '%s\n' "$app_checkouts" | grep -c '^ *persist-credentials: false$' || true)
if [ "$app_checkout_count" -eq 0 ]; then
  echo "FAIL found no checkout using the App token; the credential check proves nothing"
  failures=$((failures + 1))
elif [ "$unpersisted_count" -ne "$app_checkout_count" ]; then
  echo "FAIL $((app_checkout_count - unpersisted_count)) of $app_checkout_count App-token checkouts" \
    "persist the token on the runner,"
  echo "     where the reviewer can read it; set persist-credentials: false"
  failures=$((failures + 1))
else
  echo "ok   no App-token checkout leaves its token on the runner ($app_checkout_count checked)"
fi

# Unscoped, the App token carries every permission the installation has -- contents write on
# every repo in the org -- for two read-only sparse checkouts. Each token step has to name the
# repositories it reads and ask for contents: read and nothing else.
token_steps=$(for wf in "$WORKFLOW_FILE" "$TESTS_FILE"; do
  steps_matching "$wf" 'uses: actions/create-github-app-token'
done)
token_step_count=$(printf '%s\n' "$token_steps" | grep -c 'uses: actions/create-github-app-token' || true)
if [ "$token_step_count" -eq 0 ]; then
  echo "FAIL found no App token step; the token scope check proves nothing"
  failures=$((failures + 1))
elif [ "$(printf '%s\n' "$token_steps" | grep -c '^ *permission-contents: read$' || true)" -ne "$token_step_count" ] \
  || [ "$(printf '%s\n' "$token_steps" | grep -c '^ *repositories:' || true)" -ne "$token_step_count" ] \
  || printf '%s\n' "$token_steps" | grep -E '^ *permission-' | grep -qvE '^ *permission-contents: read$'; then
  echo "FAIL an App token is not scoped to contents: read on named repositories:"
  printf '%s\n' "$token_steps" | grep -E '^ *(permission-|repositories:|owner:)' | sed 's/^/       /'
  failures=$((failures + 1))
else
  echo "ok   every App token is scoped to contents: read on named repositories ($token_step_count checked)"
fi

# The other half of keeping it private: the prompt lives in hotdata-dev/automated-code-review,
# and a copy committed back here is public the moment it merges. Searched by name rather than
# at its old path, so a copy dropped anywhere is caught; .automated-code-review is where
# tests.yml checks the private copy out, and is never committed.
committed_prompt=$(find . -name claude-pr-review-prompt.md -not -path './.git/*' \
  -not -path './.automated-code-review/*')
if [ -n "$committed_prompt" ]; then
  echo "FAIL the review prompt is committed to this public repository: $committed_prompt"
  echo "     it belongs in hotdata-dev/automated-code-review"
  failures=$((failures + 1))
else
  echo "ok   the review prompt is not committed to this public repository"
fi

# Every action the review workflow runs is pinned to an exact release. A floating major tag
# moves under the workflow without a commit here, so a behaviour change in the reviewer reaches
# every repo in the org with nothing in this repository's history to bisect against. The review
# action was the one still floating. An action from outside GitHub's own `actions/` needs the full
# commit SHA, because even an exact release tag can be moved.
floating=$(grep -E '^ *(- )?uses: [^.]' "$WORKFLOW_FILE" \
  | grep -vE 'uses: actions/[^@]+@v[0-9]+\.[0-9]+\.[0-9]+$|@[0-9a-f]{40}( # v[0-9]+\.[0-9]+\.[0-9]+)?$' || true)
if ! grep -qE '^ *(- )?uses: [^.]' "$WORKFLOW_FILE"; then
  echo "FAIL found no uses: lines in $WORKFLOW_FILE; the pin check proves nothing"
  failures=$((failures + 1))
elif [ -n "$floating" ]; then
  echo "FAIL an action in $WORKFLOW_FILE is not pinned to an exact release, or to a commit SHA if third-party:"
  printf '%s\n' "$floating" | sed 's/^/       /'
  failures=$((failures + 1))
else
  echo "ok   every action in the review workflow is pinned to an exact release"
fi

# The model is the other half of the same pin. Left to the action's default it changes when the
# action's default changes, and review cost and behaviour move with it, again with no commit here.
review_args=$(printf '%s\n' "$review_step" | awk '/^ *claude_args:/ { p = 1; next } p')
if [ -z "$review_args" ]; then
  echo "FAIL could not find the review step's claude_args; the model check proves nothing"
  failures=$((failures + 1))
elif ! printf '%s\n' "$review_args" | grep -qE '^ *--model [a-z0-9.-]+$'; then
  echo "FAIL the review step does not set --model, so the reviewer runs the action's default:"
  printf '%s\n' "$review_args" | sed 's/^/       /'
  failures=$((failures + 1))
else
  echo "ok   the review step names its model"
fi

# The reviewer gets no git. The diffs it needs are computed for it by the context step, and a git
# allow rule is wider than it reads: `git diff --output=<path>` writes a file anywhere the runner
# can, `--no-index` reads any two paths, and the action's own documentation warns that a git rule
# can still run programs. The prompt tells the reviewer not to use git, and this keeps the
# allowlist agreeing with it.
if [ -z "$review_args" ]; then
  : # already reported above
elif printf '%s\n' "$review_args" | grep -q 'Bash(git'; then
  echo "FAIL the reviewer's allowlist grants a git command:"
  printf '%s\n' "$review_args" | grep 'Bash(git' | sed 's/^/       /'
  failures=$((failures + 1))
else
  echo "ok   the reviewer's allowlist grants no git command"
fi

# The context script computes the pull request's diff from the merge ref's two parents -- the
# base tip and the head -- which needs a depth of 2. At depth 1 neither exists locally, the diff
# block degrades to "could not read" on every pull request, and nothing turns red.
workspace_checkout=$(steps_matching "$WORKFLOW_FILE" 'uses: actions/checkout' \
  | awk '/^----STEP----$/ { exit } { print }')
if [ -z "$workspace_checkout" ]; then
  echo "FAIL could not find the workspace checkout in $WORKFLOW_FILE; the depth check proves nothing"
  failures=$((failures + 1))
elif printf '%s\n' "$workspace_checkout" | grep -q 'repository:'; then
  echo "FAIL the first checkout in $WORKFLOW_FILE is not the workspace checkout; the depth check"
  echo "     is reading the wrong step"
  failures=$((failures + 1))
elif ! printf '%s\n' "$workspace_checkout" | grep -qE '^ *fetch-depth: 2$'; then
  echo "FAIL the workspace checkout is not fetch-depth: 2, so the merge commit has no parents"
  echo "     locally and the context script cannot compute the pull request's diff:"
  printf '%s\n' "$workspace_checkout" | sed 's/^/       /'
  failures=$((failures + 1))
else
  echo "ok   the workspace checkout fetches the merge commit's parents"
fi

# Actions evaluates a `run:` block as a template, and the value it evaluates cannot exceed
# 21,000 characters. Going over does not fail the step -- it fails the whole workflow at load
# time, which is the same outage shape as the empty expression above: no jobs, the required
# check never reports, every open pull request in the org blocks.
#
# This has already happened once. #26 pushed the context step to 22,016 characters and had to
# be reverted (8b04393), which took an unrelated tool-usage flag down with it; #29 then moved
# that step out to the context script. Nothing in the suite could see either the breach or how
# close the file sat beforehand -- 20,545 characters, about eight comment lines of headroom.
#
# So the budget is 20,000, not 21,000: a block within a few comments of the ceiling is the
# defect, because the next person adding a comment is the one who takes the org down. Blocks
# over budget belong in scripts/ like the context step, not trimmed to fit.
#
# The measurement has to match what Actions counts, which is the block scalar's *value* --
# indentation stripped. Counting raw lines overstates every block (the context step reads
# 24,285 that way) and would make the budget meaningless. Implemented against the standard
# library only: this is the check for the defect that caused an outage, so it cannot be the
# one that skips when a YAML module is missing.
RUN_BUDGET=20000
SCANNER=$(mktemp)
trap 'rm -f "$SCANNER" "$SCANNER.yml"' EXIT
cat > "$SCANNER" <<'PY'
import sys

budget, paths = int(sys.argv[1]), sys.argv[2:]
found = 0
for path in paths:
    with open(path) as fh:
        lines = fh.readlines()
    i = 0
    while i < len(lines):
        stripped = lines[i].rstrip("\n")
        key = stripped.lstrip()
        # `- run: |` is a run block too -- a step may put run first, with no name. Skipping it
        # would leave the largest kind of block unmeasured while the check still reported ok,
        # which is the failure this file exists to prevent. The list marker is part of the
        # key's indentation: `      - run:` puts the step map at column 8, so content has to
        # be indented past 8, not past 6.
        while key.startswith("- "):
            key = key[2:]
        if key.startswith("run:"):
            rest = key[4:].strip()
            # Measured off the stripped key, so the list marker counts as indentation:
            # `      - run:` gives 8, the column `run` actually sits at.
            key_indent = len(stripped) - len(key)
            start = i + 1
            if not rest.startswith(("|", ">")):
                # Single-line plain scalar: the value is the text, no trailing newline.
                found += 1
                size = len(rest)
                i += 1
            else:
                i += 1
                body, block_indent = [], None
                while i < len(lines):
                    raw = lines[i].rstrip("\n")
                    if not raw.strip():             # blank lines belong to the block
                        body.append("")
                        i += 1
                        continue
                    indent = len(raw) - len(raw.lstrip())
                    if indent <= key_indent:
                        break
                    if block_indent is None:
                        block_indent = indent
                    body.append(raw[block_indent:])
                    i += 1
                # Clip chomping: trailing blank lines collapse to the single closing newline.
                while body and body[-1] == "":
                    body.pop()
                found += 1
                # Exact for the `|` family, which is what every block over a few hundred
                # characters here uses. A folded `>` joins lines with spaces, so this
                # over-counts it by the newlines -- erring toward failing early, which is the
                # safe direction for a budget.
                size = len("\n".join(body) + "\n") if body else 0
            if size >= budget:
                print(f"{path}:{start}: run block is {size} characters, "
                      f"budget {budget} (Actions rejects the workflow at 21000)")
            continue
        i += 1
if not found:
    print("NO-RUN-BLOCKS-FOUND")
PY

# The scanner is checked against known sizes before it is trusted on the real files. A
# sentinel that only proves blocks were *found* cannot distinguish a correct measurement from
# one that reads every block as zero -- and a budget check that always measures low reports ok
# forever.
#
# All three shapes the scanner branches on appear here: `- run: |` with the run key first (this
# was missed at first review and would have gone unmeasured with the check still green), the
# same block under a `name:`, and a plain single-line `run:` -- which is the most common shape
# in these files and the one branch that has no block-scalar logic to fall back on.
#
# Sizes are countable by eye, so the assertion needs no YAML parser to justify: two 9-character
# lines plus their newlines is 20, one 10-character line plus its newline is 11, and a plain
# scalar is its text with no trailing newline, so `echo hello` is 10.
cat > "$SCANNER.yml" <<'YML'
name: selftest
on: push
jobs:
  a:
    runs-on: ubuntu-latest
    steps:
      - run: |
          aaaaaaaaa
          bbbbbbbbb
      - name: named step
        run: |
          cccccccccc
      - name: plain scalar
        run: echo hello
YML
measured=$(python3 "$SCANNER" 1 "$SCANNER.yml" | sed 's/.*run block is \([0-9]*\) characters.*/\1/' | sort -n | tr '\n' ' ')
if [ "$measured" != "10 11 20 " ]; then
  echo "FAIL the run-block scanner mis-measures a known input: expected sizes '10 11 20 ', got"
  echo "     '$measured' -- so the budget check below cannot be trusted"
  failures=$((failures + 1))
else
  echo "ok   the run-block scanner measures all three run: shapes correctly"
fi

oversized=$(python3 "$SCANNER" "$RUN_BUDGET" "${WORKFLOWS[@]}") || {
  echo "FAIL the run-block size scan itself failed; the budget check proves nothing"
  failures=$((failures + 1))
  oversized=""
}
if [ "$oversized" = "NO-RUN-BLOCKS-FOUND" ]; then
  echo "FAIL the run-block scan found no run: blocks at all; the budget check proves nothing"
  failures=$((failures + 1))
elif [ -n "$oversized" ]; then
  echo "FAIL a run: block is at or over the ${RUN_BUDGET}-character budget. Actions fails the"
  echo "     whole workflow at 21000 -- no jobs, no required check, every org PR blocked."
  echo "     Move the script to scripts/ rather than trimming comments to fit:"
  printf '%s\n' "$oversized" | sed 's/^/       /'
  failures=$((failures + 1))
else
  echo "ok   every run: block is under the ${RUN_BUDGET}-character budget"
fi

# The scan above is a backstop for one class. actionlint checks the schema, the expression
# grammar, and the shell; run it when it is on PATH. shellcheck findings are excluded because
# the run blocks here intentionally use unquoted word splitting for job ids.
if command -v actionlint >/dev/null 2>&1; then
  if out=$(actionlint "${WORKFLOWS[@]}" 2>&1); then
    echo "ok   actionlint reports no findings"
  else
    remaining=$(printf '%s\n' "$out" | grep -v 'shellcheck reported' || true)
    if printf '%s\n' "$remaining" | grep -qE '\[(expression|syntax-check|events|workflow-call)\]'; then
      echo "FAIL actionlint reports errors that would stop the workflow from starting:"
      printf '%s\n' "$remaining" | grep -E '\[(expression|syntax-check|events|workflow-call)\]' \
        | sed 's/^/       /'
      failures=$((failures + 1))
    else
      echo "ok   actionlint reports no startup-fatal findings"
    fi
  fi
else
  echo "skip actionlint not installed; only the expression scan ran"
fi

if [ "$failures" -ne 0 ]; then
  echo "$failures test(s) failed"
  exit 1
fi
echo "all tests passed"
