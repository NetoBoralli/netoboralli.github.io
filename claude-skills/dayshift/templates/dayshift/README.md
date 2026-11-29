# Day Shift

A hand-started, capped agent run for this repo. You choose how many tasks it
works and how much it can spend. It works them while you're around, and each
task comes back as **its own branch, one commit, a handoff and a PR draft**. You
review, push and open the PRs. Installed by `/dayshift init`.

It replaces the overnight Night Shift: same safety box, different posture. It
never runs unattended, it's never scheduled, and it never runs an open-ended
queue.

## Loop

1. **Queue:** `/dayshift add` + a pasted Asana task. It grounds the task in the
   code, asks you about the gaps, and writes one `queue/NN-slug.md` per
   reviewable slice as `status: draft`.
2. **Arm:** read each file and set `status: ready` on the ones to run.
3. **Run (in your terminal):**
   ```bash
   bash dayshift/run.sh --tasks 2 --dry-run   # show the plan + permission box
   bash dayshift/run.sh --tasks 2             # confirm, then it works 2 tasks
   ```
4. **Review:** `/dayshift status`, or read `runs/<id>/SUMMARY.md` and
   `handoffs/<task>.md`. Then copy the push / `gh pr create` commands it prints.

## Control

| | |
|---|---|
| `--tasks N` | required; hard ceiling `MAX_TASKS` in `dayshift.conf` |
| `--budget USD` | cap for the whole run (default tasks × `TASK_BUDGET`); it won't start a task that could exceed it |
| `--only 03,05` | run just these ready tasks |
| `--step` | ask before each next task |
| `--model opus` | override the model for this run |
| `touch dayshift/STOP` | finish the current task, then stop |
| Ctrl-C | stop now; partial work is saved as a `wip(dayshift)` commit on that task's branch |
| `QUOTA_CEILING` | stops once your 5h quota reaches this share, leaving headroom for your own work |
| usage limit hit | stops (doesn't sleep). Rerun after it resets. |

It refuses to start without a terminal, so it can't be put on cron.

## Files

| Path | Role |
|---|---|
| `run.sh` | the runner (generic; driven by `dayshift.conf`) |
| `dayshift.conf` | **the only repo-specific file**: gates, caps, allow/deny, isolation |
| `TASK_LOOP.md` | the procedure each task session follows |
| `queue/` | one file per task; `status:` in the frontmatter is the state |
| `handoffs/` | `<task>.md` (for you) + `<task>.pr.md` (PR title + body) |
| `runs/<id>/` | `SUMMARY.md` + one full transcript per task |

## Branches

Each task gets `dayshift/<queue-file-name>` cut from the base branch. A task
with `after: 03` is cut from task 03's branch instead, and its PR targets that
branch (a stacked PR), so every PR stays one slice. A `partial` task keeps its
branch (and its worktree). Set it back to `ready` and the next run resumes from
the wip commit.

## Safety model

- Never pushes, never runs `gh`, and never moves git: the agent can only `add`
  and `commit`, and the runner owns branches and worktrees.
- Denylist (base + `DENY_EXTRA`) blocks destructive commands, and DENY wins over
  ALLOW. `DENY_EXTRA` is the list for this repo: review it.
- Nothing commits until every `GATES` command is green.
- Commits carry no Claude attribution, and the summary flags any that slip through.
