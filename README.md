# github-workflows

Central repository for organization-wide GitHub Actions workflows enforced across all `hotdata-dev` repos via org rulesets.

## Workflows

### Claude PR Review

Automated code review on every pull request using [claude-code-action](https://github.com/anthropics/claude-code-action). Reviews are severity-based:

- **P0/P1 issues** — requests changes with inline comments
- **P2/P3 issues** — approves with non-blocking suggestions
- **No issues** — silent approve

The review prompt is private. It lives in
[`hotdata-dev/automated-code-review`](https://github.com/hotdata-dev/automated-code-review), whose
README explains how the two repos fit together, along with the comment-style harness that gates
changes to it. This repo has to stay public: a ruleset can only require a workflow on repos at least
as private as the workflow's own repo, and the org has public repos.

The workflow checks the prompt out with the App token, moves it to `$RUNNER_TEMP`, and hands Claude
the path through `--append-system-prompt-file`. Its text must never become a step input, output or
env var. Actions prints all three in the run log, and a public repo's logs are public, which is how
the prompt leaked before it moved. `tests/workflow-lint-test.sh` enforces this, and fails if the
prompt is committed here.

### Frontloaded review context

The workflow gathers the PR into the prompt before the reviewer starts: title and description,
commits, changed files with per-file line counts, CI check status with log excerpts from failing
jobs, the diff since the reviewer's own last review, the full diff, and the PR conversation.

This is not a convenience. The reviewer's allowlist is four `gh pr` commands plus `rg`, `Read`,
`Grep`, and `Glob`, with no git — so the reviewer cannot reach history, cannot run tests, and
cannot pipe or redirect even the commands it is allowed. Before this, it spent 19.5 Bash calls and
5.2 permission denials per run trying anyway; 86% of runs hit at least one denial, and one review
approved a PR with the words "reviewed statically (test suite not run in this environment)" while
CI had already run those tests. Runs with no denials averaged 14 turns and 98 seconds against 37
turns and 270 seconds for runs with five or more.

Each block degrades to a sentence saying what is missing rather than to silence, because a reviewer
handed an empty CI block will state that CI is clean. Two reads get a stronger treatment: a failed
`/reviews` or `/pulls/{n}/comments` would otherwise render as `REVIEW CYCLE: 1` and "no prior review
comments", which are claims rather than gaps, so those failures are disclosed to the reviewer in a
`## Context warnings` block at the top of the context. The step is `continue-on-error`: a failure
there once skipped the review step and the notify step with it, leaving the PR with no review and no
explanation.

#### Large blocks go to files, not to the floor

Both step outputs are interpolated into one `prompt:` string, so the binding limit is the kernel's
`MAX_ARG_STRLEN` (131,072) on the SUM of them — past it `exec` fails with "Argument list too long"
while the action still reports success. It is counted in *escaped* bytes, because the action carries
the prompt a second time inside `toJson(inputs)` and the escaped copy is the larger one: a Grafana
dashboard PR measured 123,401 raw bytes and 135,366 escaped, and failed on two consecutive pushes.

The script used to meet that limit by cutting: a share of the bytes for each block, a line cap on
each diff, a tail cut on the whole, and a notice wherever something had been removed. The notices
asked the reviewer to fetch the rest, and the one that mattered most could not be acted on. A full
diff that did not fit was replaced by an instruction to run `gh pr diff`; the reviewer often never
ran the command, GitHub refuses it outright past 20,000 diff lines, and where it works the Bash
tool caps the output
([hotdata-dev/automated-code-review#1](https://github.com/hotdata-dev/automated-code-review/issues/1)).

Nothing is cut now. A block that does not fit is written whole to a file under
`$RUNNER_TEMP/review-context`, and the prompt carries one line naming it, which the reviewer
`Read`s. Each block has a ceiling on what it may take of the prompt, and one running count of what
is left decides the rest: the ceilings sum to more than the prompt holds, because the ordinary pull
request fills one or two of them, and the count is what stops blocks that each fit from overflowing
together. Blocks are charged in priority order — description, commits, CI, the diff since the last
review, the full diff, the changed-file list, prior review comments, the conversation — so when
room runs out it is the review history that moves to one file, not the diff that moves to many.
Every move raises a `::notice::` annotation carrying sizes only, so the rate is measurable.

The directory is outside the workspace for the reasons the prompt file is: nothing a pull request
commits can collide with it or pass for part of it, it is not in the reviewer's default search
path, and it is clear of the paths claude-code-action restores from the base branch on untrusted
pull requests. Every file name in it is chosen by the script — patch files are numbered, never
named for the path they hold. The contents are still the author's, so the prompt wrapper, each
pointer line and the review instructions all mark them as data.

#### The diff comes from git

The checkout is the pull request's merge ref, two commits deep, so the base tip and the head are
both local, and the script asks the API for one thing: the merge base, which it fetches by SHA.
`git diff <merge base> <head>` is then the diff GitHub shows, with no size limit. The merge ref
offers `git diff HEAD^1 HEAD` with nothing to fetch, and that is the same change but not in the
same place: once the base branch has changed a file the pull request also changes, every hunk
below is shifted, and the reviewer anchors inline comments by line number on the head commit. It
is the fallback when the merge base cannot be read, and the prompt is told. The script splits the
patch into one patch file per changed file and renders the changed-file list from the same patch,
so the list and the patches cannot disagree. Then:

- **Small enough:** the patch is inlined under `## Full diff`.
- **Too large:** nothing is inlined. The list names every file's patch and the reviewer reads the
  ones it reviews. Never a prefix — a prefix reads as the whole patch, and across two weeks of
  production runs 77% of reviewers handed a cut context reviewed what they were given and said
  nothing about the rest.
- **Either way,** lockfiles, generated files and any single very large file are held out of the
  inlined patch and listed with their counts, their patch file and the reason. A lockfile used to
  cost a small pull request its whole diff.

Generated means `linguist-generated` in `.gitattributes`, and git reads attributes from the **base
branch** here (`--attr-source=HEAD^1`), never from the checkout. The checkout's `.gitattributes`
is the author's to write: `-diff` would turn a patch into "Binary files differ" and
`linguist-generated` would take a file out of the prompt, so read from the working tree one line
in a pull request could hide whichever files it named.

The diff since the last review is `git diff <reviewed commit> <head>`, restricted to the paths the
pull request changes. The restriction is what makes it survive a merge from the base branch: the
range then holds everything the base branch gained, which once filled the block with 218 KB on a
pull request whose own diff was 8 lines. The compare API is still asked one question — whether the
reviewed commit fast-forwards to the head — because after a rebase there is no meaningful "since".

The reviewer still gets no git. `git diff --output=<path>` writes files, `--no-index` reads any
path on the runner, and the patch files already answer the question a `git diff -- <file>` would.

Everything reaching the prompt is attacker-controlled — title, body, diff, CI logs, comments, file
paths — so the block delimiters are neutralised by shape rather than by exact string:
`</pr_context >`, `</PR_CONTEXT>` and `< / pr_context foo="1">` all read as the same delimiter to
a model, and any of them would otherwise end the data block early and land the rest where it reads
as instructions. The files get the same treatment.

### A second reviewer in parallel

A comparison trial runs [Pullfrog](https://pullfrog.com) on OpenAI beside this reviewer, so its
output is excluded from the two blocks that would otherwise carry it: `/pulls/{n}/comments`
becomes `<prior_review_comments>` and `/issues/{n}/comments` becomes the PR conversation, and
neither read filters by author. Both reviewers fire on `opened`, so the exclusion is what keeps
the two arms of the comparison independent — whichever reviewer posts first would otherwise set
what the other reads as settled prior feedback, not to be re-raised. It also protects the room
in the prompt this reviewer already competes for: comment threads are among the largest blocks,
and a Pullfrog review body is a PR summary plus its findings.

The login lives in one constant, `OTHER_REVIEW_BOT`, and reaches five programs as a jq `--arg`.
One of them reads nothing out of the prompt at all: the review-cycle drift predicate asks whether
a bot review exists that the `claude[bot]` filter did not count, which is true on the first review
of every PR in a trial repo — so without the exclusion it would report a reviewer-identity change
that has not happened, on every pull request, which is how the warning goes unread on the one
where it is real. The predicate still has to fire when a drifted login sits *beside* the excluded
one, and after the trial that is the only shape a real drift takes, so it is the case the fixtures
pin.

The CI block is the third channel and the one with teeth, so `CHECKS_JQ` and `FAILING_JOBS_JQ`
drop the same reviewer's checks through one shared owner test, `CHECK_OWNER_JQ`, composed into both
the way the workflow composes `CMD_JQ` into `TOOL_USAGE_JQ` — two copies of that rule were free to
disagree about what "theirs" means, and did. It matches the app slug against both the entry's own
name and its `workflowName`, downcased, since a GitHub App's login is its slug plus `[bot]` (so
`$skip` stays the single constant) while an Actions check run carries the *job* name in `.name` —
matching that alone would make the exclusion depend on a job key in another repository. Pullfrog's verdict is a check,
`pullfrog-approval`, failing when it requested changes, and this prompt tells the reviewer that a
failing check is a blocking issue to name and cite. Unfiltered, the rollup does not merely leak
the other arm's conclusion; it converts it into a request-changes this reviewer cannot
substantiate from the diff. Its run-status check is worse per byte: the check links to Pullfrog's
own Actions job, and `FAILING_JOBS_JQ` would fetch that job's log into a `### Failing job` excerpt
— the other reviewer's transcript, verbatim. That the check
gates no merge is true of merge and silent about the prompt.

Where the exclusion empties a block it says so and how much it withheld, because
"No prior review comments." on a PR that has some is the same false claim as an empty CI block
reading as a green one. Where other entries remain it stays silent: neither block claims to be
every comment or every check on the PR. One rendering changes with it. A human reply to an
excluded comment is kept — real feedback, and dropping it would hide more than the exclusion
protects — but its parent is gone, and an id pointing at nothing in the block turns "fixed in the
next push" into a settled finding whose subject the reviewer never sees. So an orphaned reply is
relabelled rather than renumbered or dropped.

Pullfrog cannot submit an approving review and `pullfrog-approval` is not required in the org
ruleset, so this reviewer remains the only automated approval in the org for the duration of the
trial. The constant, the four exclusions, the drift predicate's exception and this section come out
when the trial ends — the drift predicate by name, because it is the one place an incomplete
removal is silent. Delete `OTHER_REVIEW_BOT` and leave `$skip` in `DRIFT_JQ` and its `jq` call
fails to compile, which the `elif` guarding it reads as "no drift": the backstop against a
reviewer-login change would be gone with no warning in either direction.

### Tool usage artifact

Each run attaches a `claude-tool-usage-pr-<number>` artifact (14-day retention): tool call counts,
Bash command labels with a compound flag and a command-substitution flag, the denied subset of both,
and the run's turn count and cost. It exists to diagnose permission denials against the workflow's
`--allowedTools` list, since the job log records only the number of denials, never what was refused.
Tool names alone proved insufficient — 520 of 567 denials in the first week were `Bash`, which is
every command there is.

The two flags are deliberately measured differently, and the difference is the point. `compound`
strips quoted spans before looking for `| && ; >`, because `rg -n "a|b"` is one allowlisted command
and counting its alternation as a pipe would inflate the number the flag exists to produce.
`has_subst` tests the raw command for `` ` `` and `$(`, because the suspected trigger lives *inside*
the quoted body: a review body is markdown, and a backtick in a double-quoted argument is command
substitution to anything parsing shell. Frontloading the context fixed the read path — denials fell
from 5.2 a run to 0.5 — but `gh pr review` is allowlisted and still refused on 29% of its 241
attempts across 170 runs and 8 repos, at +$0.46 and +73s per affected run, with `compound` reporting
1 of those 71. Measuring `has_subst` the same way as `compound` would have kept that invisible.

The artifact is a projection of the action's execution log, never the log itself — that file is the
full conversation, and the runner holds a git credential the reviewer can read, which artifacts
(unlike job logs) would not mask. Command labels come from the fixed vocabulary in `CMD_JQ`, never
from the transcript, so no path, search pattern, or credential can ride along in a "command prefix".
`tests/tool-usage-test.sh` asserts that containment directly. Both the projection and the upload are
non-fatal.

## Setup

Requires:
- `ANTHROPIC_API_KEY` org secret
- [Claude Code GitHub App](https://github.com/apps/claude) installed on the org
- Org ruleset pointing to this repo's workflow
- `HOTDATA_AUTOMATION_PRIVATE_KEY` org secret, for the hotdata-automation App, which must be
  installed on `hotdata-dev/automated-code-review` so the workflow can read the prompt
