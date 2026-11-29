# dayshift

Hand-started, capped agent runs during the work day: the controlled successor
to [`nightshift-init`](../nightshift-init/).

Night Shift worked an open-ended queue overnight onto one `night-shift/<date>`
branch, which produced one big PR to review in the morning. Day Shift keeps the
safety box (a hard denylist, a $ cap per task, gates before every commit, no
push) and changes three things:

- **You start it, and you cap it.** `bash dayshift/run.sh --tasks 2` needs a
  terminal and a confirmation. It has a hard task ceiling, a budget for the
  whole run, and a quota ceiling so it doesn't eat the usage you need for your
  own work. On a usage limit it stops instead of sleeping.
- **You can steer it.** `touch dayshift/STOP`, Ctrl-C (partial work is saved as
  a wip commit), `--step`, `--only`.
- **Its output is shaped for review.** One task → one branch → one commit →
  one PR, with dependent tasks stacked. Each task runs
  [`review-crew`](../review-crew/) and ends with an
  [`explain-work`](../explain-work/)-style handoff plus a PR draft. You push and
  open the PRs.

By default each task runs in its own git worktree, so your checkout stays yours.

## Use

```text
/dayshift init                 # once per repo: gates, denylist, caps, isolation
/dayshift add <pasted task>    # grounded, one-PR-each queue files (drafts)
# arm: set `status: ready` in the queue files you want run
bash dayshift/run.sh --tasks 2 --dry-run
bash dayshift/run.sh --tasks 2
/dayshift status               # summary, handoffs, push/PR commands
```

Requires the `claude` CLI, `python3`, and `timeout`/`gtimeout` (optional; it
gives the per-task wall-clock cap). `review-crew` should be installed alongside.
