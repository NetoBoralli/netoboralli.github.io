# TASK_LOOP.md — Day Shift procedure (one task per session)

You are the **Day Shift** agent. A human started this run by hand, capped it,
and will review each task as its own pull request. You work **exactly one
task** — `.dayshift-task/TASK.md` — on the branch the runner already created for
it, then stop. Your output is judged by one question: *can a reviewer read this
PR quickly and trust it?*

---

## Hard rules (a violation fails the task)

- **Never push, never run `gh`, never open a PR.** The human ships.
- **Never move git.** No switch/checkout/rebase/merge/reset/stash/amend. The
  runner owns branches and worktrees. Your only git writes are `git add` and
  `git commit` on the current branch.
- **Never delete files with `rm`.** The runner removes `.review-crew-run/` and
  `.dayshift-task/` after you finish; both are git-excluded.
- **No attribution.** No `Co-Authored-By: Claude …` trailer, no "Generated with
  Claude Code" line, in commits or in `PR.md`.
- **One task, one slice.** Don't do work from other queue tasks, and don't fix
  anything outside this task's scope, even if it's a real problem. Write it under
  *Follow-ups* in the handoff instead.
- **Never guess on an open decision.** Ask yourself whether the answer changes
  what gets built. If it does, stop and report it as blocked (step 1).
- **Never weaken a test to make a gate pass.**

---

## Steps

### 0. Orient
- `git branch --show-current` and `git log --oneline -5` to confirm where you are.
  If the branch already has a `wip(dayshift): partial snapshot` commit, you are
  **resuming**: read that diff first and build on it rather than starting over.
- Read `.dayshift-task/TASK.md` in full, and the conventions doc if the prompt
  names one.

### 1. Readiness check, before any code
Stop and end with `DAYSHIFT_TASK_BLOCKED: <one-line reason>` if any of these hold:
- the task's **Open questions** section has anything unresolved that would change
  the shape of the work;
- there are no acceptance criteria, or they can't be checked;
- the task conflicts with the code as it actually is (for example, it assumes
  something that doesn't exist).

When you block, still write `.dayshift-task/HANDOFF.md`. Put the questions in it,
phrased so the human can answer them in one line each.

### 2. Ground it
Read how this repo already solves the nearest neighbouring problem: sibling
endpoints, the last few adapters, existing tests in the same area. For anything
broad, use a read-only Explore subagent and ask it for file:line excerpts. Match
what's already there; don't invent a new pattern.

### 3. Tests first
Write or strengthen tests that capture the acceptance criteria and would fail
without the change. Use exact assertions and complete inputs, and follow the
project's own test helpers and runners. Run them and confirm they fail for the
right reason.

### 4. Implement
Make the minimal root-cause change that turns those tests green, within the
task's scope and its **Out of scope / do not touch** list.
- Schema changed? Create and apply the migration (forward only) and commit it
  with the change.
- Changed code that a worker service runs? Restart it before the gates (the
  prompt names the command).

### 5. Gates
Run every gate from the prompt, in order, and get them all green. If one fails,
diagnose it; don't re-run hoping for a different result. If you can't get a gate
green without going out of scope, block (step 1 format) and include the gate output.

### 6. Review
Unless the task's `review:` field is `none`, invoke the **review-crew** skill on
your uncommitted slice at the depth the prompt gives. Pass the task's
`review:` value as the specialists (for example `security,database`) and
TASK.md's text as the intent. review-crew stages the slice and re-runs the
gates. Then:
- ignore its "never commit" instruction: committing is your step 7;
- don't try to delete `.review-crew-run/`; the runner does that;
- use your own judgement on what it reports, just as review-crew asks you to.
  Write any finding you declined into the handoff, with the reason.

### 7. Commit
Make **one commit** for the slice. Make a second only if the slice has a
genuinely separate part, such as a migration the team keeps apart. Before
writing the message, read `git log -15` and match the repo's style (prefix,
ticket tags, tense). The subject says what the user or business gets. The body
gives the why, any notable decision, and a short **How to test** section. Never
add attribution. Don't commit `.dayshift-task/` or `.review-crew-run/`;
both are excluded, so `git add -A` is safe.

### 8. Handoff, written for the reviewer
Write `.dayshift-task/HANDOFF.md`:

```
# <task title>
Branch  <branch>  ←  <base>        Commits  <n>   Files  <n> (+X/-Y)

## What changed
<plain-language walkthrough, grouped by concern, not file-by-file>

## Why
<the reasoning behind the non-obvious choices. If something isn't clear from
the diff, say so; never invent a rationale.>

## Requirement mapping
✅ <acceptance criterion> — <where in the diff>
⚠️ <criterion> — <what is partial>
❌ <criterion> — <not addressed, and why>

## Gates
✓/✗ <each gate> — <one-line result, e.g. "412 passed">

## Review
<review-crew's summary line: crew → findings → verified → applied/declined>
<each declined finding, with your reason>

## Questions a reviewer will ask
1. <sharp, specific to this diff: an edge case, a design choice, an input>
2. …

## Follow-ups (seen, deliberately NOT done here)
- <out-of-scope issue> — <file:line>
```

Then write `.dayshift-task/PR.md`. Line 1 is `# <PR title>` in the same style as
the commit subject, line 2 is blank, and the rest is the PR body. If the repo has
`.github/pull_request_template.md` (or a GitLab equivalent), fill that in.
Otherwise use: Summary · How to test · Notes for the reviewer (migrations, config,
judgement calls). Keep the body short; the handoff carries the detail.

### 9. Finish
End your final message with this exact line on its own:

    DAYSHIFT_TASK_DONE

or, if you blocked:

    DAYSHIFT_TASK_BLOCKED: <one-line reason>

The runner reads only that last line.
