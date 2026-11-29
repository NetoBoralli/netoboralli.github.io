---
name: dayshift
description: Hand-started, capped agent runs during the work day, the controlled successor to Night Shift. Each task lands as its own branch, one commit, a reviewer handoff and a PR draft. Three modes. `init` scaffolds dayshift/ into the current repo (detects gates, confirms the destructive denylist, caps and isolation). `add` turns a pasted Asana task into grounded, one-PR-each queue files (drafts, never armed). `status` reads the last run and hands back the push/PR commands. Use when Nelson says "set up day shift", "dayshift init", "queue this for day shift", "add this task to the day shift", "how did the day shift go", or runs /dayshift. The run itself is always started by Nelson in a terminal (`bash dayshift/run.sh --tasks N`), never by this skill.
metadata:
  author: Nelson Boralli Neto
  version: "1.0.0"
---

# Day Shift

Night Shift ran an open-ended queue overnight onto a single `night-shift/<date>`
branch. Day Shift keeps that safety box and changes the posture:

- **Started by hand, during the day.** The runner refuses to start without a
  terminal and asks for confirmation, so it can't be scheduled.
- **Capped.** `--tasks N` is required, with a hard ceiling. There's a $ cap per
  task *and* per run, and a quota ceiling that leaves headroom for your own work.
  On a usage limit it stops; it doesn't sleep.
- **Controllable while it runs.** `touch dayshift/STOP`, Ctrl-C (partial work is
  saved), `--step`.
- **Shaped the way PRs get reviewed.** One task → one branch → one commit →
  one PR. Dependent tasks stack. Each task ends with review-crew, an
  explain-work-style handoff, and a PR draft. The human pushes.

Templates live in `<skill-dir>/templates/dayshift/`. Read a template before
copying it.

## Mode

From `$ARGUMENTS`: `init`, `add …`, or `status`. With no argument, run `init`
if `<repo>/dayshift/` doesn't exist, and `status` if it does.

## Rules for every mode

- **Never run `dayshift/run.sh` (except `--dry-run`).** Starting a run is
  Nelson's call, made in his terminal. The runner refuses without a TTY anyway.
- **Never commit, never push, never open PRs.** Hand back the commands.
- **Never arm a task.** Setting `status: ready` is the human's decision.
- **Never guess the denylist.** Confirm it explicitly; it's the safety mechanism.

---

## `init`: scaffold into the current repo

1. **Guard.** `git rev-parse --show-toplevel` gives REPO. If it isn't a git repo,
   stop: Day Shift is built on branches, so offer `git init`. If `dayshift/`
   already exists, ask before overwriting anything (never overwrite `queue/`,
   `handoffs/` or `runs/`).
2. **Detect (read-only)** and propose:
   - **Gates:** the real test / static / lint / typecheck commands
     (`package.json` scripts, `Makefile`, `pyproject.toml`, custom runners, the
     conventions doc). Prefer the project's real integration/E2E runner.
   - **Migrations:** the tool and its exact forward commands.
   - **Containers:** compose services, especially workers that need a restart,
     and named volumes whose removal would wipe data.
   - **Conventions doc:** `CLAUDE.md`, `AGENTS.md`, `CONTRIBUTING.md`.
   - **Package manager / venv path.**
   - **An existing `nightshift/`:** if present, read its `nightshift.conf` (or
     the hard-coded config at the top of its `run.sh`) and carry over `GATES`,
     `ALLOW_EXTRA`, `DENY_EXTRA` and `CONVENTIONS_DOC`. Those were already
     confirmed once. Show them, but still confirm.
3. **Confirm with AskUserQuestion** (detected values as the recommended
   defaults):
   1. **Gates.**
   2. **Destructive denylist** (`DENY_EXTRA`). Show the full list and ask what's
      missing. Never finalize it silently.
   3. **Isolation.** `worktree` (recommended: you keep working while it runs)
      vs `checkout` (pick it when gates depend on services bound to this
      directory, such as docker-compose bind mounts or a dev DB keyed to the
      path). For `worktree`, propose a `WORKTREE_SETUP` (for example
      `pnpm install --frozen-lockfile`, or symlinking the venv).
   4. **Caps.** Defaults are `MAX_TASKS=5`, `TASK_BUDGET=4`, `MODEL=sonnet`,
      `QUOTA_CEILING=0.7`.
4. **Scaffold.**
   - Copy `templates/dayshift/` to `<repo>/dayshift/` and `chmod +x dayshift/run.sh`.
   - Write `dayshift/dayshift.conf` from the answers, using
     `dayshift.conf.example` as the template.
   - Make `dayshift/` local-only by adding `/dayshift/`, `/.dayshift-task/` and
     `/.review-crew-run/` to `$(git rev-parse --git-common-dir)/info/exclude`,
     **not** `.gitignore`, so the team's tracked files stay untouched. If Nelson
     wants it shared, tell him the `.gitignore` alternative instead.
   - Check that the `review-crew` skill is installed (`~/.claude/skills/review-crew`).
     If it isn't, say so. Tasks then need `review: none`, or the agent will skip
     the review with a note.
5. **Verify, but don't run.** Run `bash -n dayshift/run.sh` and
   `bash dayshift/run.sh --tasks 1 --dry-run`, which prints the plan and the
   permission box. Report the files created, the resolved conf, and the next
   steps: `/dayshift add`, arm a task, then run it.

## `add`: queue a task from Asana

This follows `plan-tasks`, but writes queue files instead of a checklist to
paste.

1. **Get the task.** Its title, description and acceptance criteria arrive
   pasted. A bare Asana URL isn't enough. If the task is missing, stop and ask;
   never invent it.
2. **Ground it in the code.** Find what it actually touches and read how this
   repo built the nearest similar thing. A breakdown that would fit any repo
   means you skipped this step.
3. **Restate it** in 1–2 lines, so a misread is obvious.
4. **Resolve the gaps now, with the human.** List what the task doesn't specify
   that would change what gets built, ranked by impact. Ask with AskUserQuestion,
   giving concrete options and a recommended default, in rounds if needed, and
   fold the answers in. Only what genuinely can't be answered yet goes under
   **Open questions**, and anything listed there makes the agent block. A
   nontrivial task with zero gaps was probably under-read.
5. **Slice it.** Each slice should be roughly one PR: not "implement the
   feature" in one go, and not single-function busywork. Set `after:` when one
   slice builds on another. For each slice, pick `review:` specialists from what
   it touches: `security` for auth, crypto or uploads, `database` for
   migrations or constraints, `infra` for CI or containers, `design` for UI,
   `test` when tests are the deliverable, and `none` for docs or trivial
   slices. Don't list specialists by default; general review and intent review
   always run.
6. **Write** `dayshift/queue/NN-<slug>.md` per slice from `_TEMPLATE.md`, with
   `status: draft`. NN continues after the highest existing number. Every
   slice carries the full pasted task text under *Task (as written in Asana)*,
   because that's what the intent reviewer checks against.
7. **Report:** the restatement, each queued file (id, title, `after:`,
   `review:`), any remaining open questions, and the arming step ("set
   `status: ready` on the ones to run, then `bash dayshift/run.sh --tasks N`").

## `status`: after a run

1. Read the newest `dayshift/runs/*/SUMMARY.md`, plus the queue's `status:`
   values.
2. Report the table (task, status, branch ← base, cost, time), why the run
   stopped, and the total spend.
3. For each **done** task, give a 2–3 line gist of its handoff
   (`dayshift/handoffs/<task>.md`): what changed, any ⚠️/❌ in the requirement
   mapping, and the sharpest "question a reviewer will ask". Suggest running
   `/explain-work` or `/review-crew` on a branch if something looks off.
4. For **blocked** tasks, give the questions from the handoff. Once answered,
   update the queue file and set it back to `ready`.
5. For **partial/failed** tasks, give the kept branch or worktree, and say
   whether to resume (set `ready`) or drop it.
6. End with the ship commands from SUMMARY.md, in dependency order (a stacked
   branch's base must be pushed first). **Don't run them.**
