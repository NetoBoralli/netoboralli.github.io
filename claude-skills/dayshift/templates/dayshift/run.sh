#!/usr/bin/env bash
#
# dayshift/run.sh — hand-started, capped Day Shift runner (PORTABLE).
#
# Works a fixed number of READY tasks from dayshift/queue/, one fresh
# `claude -p` session per task. Each task gets its OWN branch (stacked on the
# task it depends on, if any) and lands as one reviewable commit + a handoff
# and a PR draft. You push and open the PRs yourself.
#
# Control:  --tasks N is required (hard ceiling MAX_TASKS in dayshift.conf),
#           a whole-run $ budget, a quota ceiling that leaves headroom for your
#           own work, a confirm prompt, and a TTY check (no cron / launchd).
#           While it runs:  touch dayshift/STOP  → stop after the current task
#                           Ctrl-C              → snapshot partial work, stop now
#           --step                               → ask before each next task
#
# Safety:   never pushes, never opens PRs, never touches your checkout in
#           worktree mode, hard denylist (base + DENY_EXTRA), gates before commit.
#
# Usage: bash dayshift/run.sh --tasks N [--budget USD] [--only ID,ID] [--step]
#                             [--model M] [--dry-run]
#
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=/dev/null
source "${SCRIPT_DIR}/dayshift.conf"

REPO_DIR="${REPO_DIR:-$(git -C "$SCRIPT_DIR" rev-parse --show-toplevel)}"
DS_DIR="${REPO_DIR}/dayshift"
QUEUE_DIR="${DS_DIR}/queue"
HANDOFF_DIR="${DS_DIR}/handoffs"
STOP_FILE="${DS_DIR}/STOP"
LOCK_DIR="${DS_DIR}/.lock"

BASE_BRANCH="${BASE_BRANCH:-}"
BRANCH_PREFIX="${BRANCH_PREFIX:-dayshift/}"
ISOLATION="${ISOLATION:-worktree}"                 # worktree | checkout
WORKTREE_ROOT="${WORKTREE_ROOT:-${REPO_DIR}-dayshift}"
WORKTREE_SETUP="${WORKTREE_SETUP:-}"
MAX_TASKS="${MAX_TASKS:-5}"                        # hard ceiling for --tasks
TASK_BUDGET="${TASK_BUDGET:-4}"                    # USD per task (claude --max-budget-usd)
RUN_BUDGET="${RUN_BUDGET:-}"                       # USD for the whole run; default TASKS × TASK_BUDGET
TASK_TIMEOUT="${TASK_TIMEOUT:-2400}"               # seconds per task
TASK_MAX_TURNS="${TASK_MAX_TURNS:-150}"
MODEL="${MODEL:-sonnet}"
QUOTA_CEILING="${QUOTA_CEILING:-0.7}"              # stop once 5h quota use reaches this (0–1); "" disables
STOP_ON_FAIL="${STOP_ON_FAIL:-1}"
REVIEW_DEPTH="${REVIEW_DEPTH:-quick}"
CONVENTIONS_DOC="${CONVENTIONS_DOC:-}"
GATES="${GATES:-}"
ALLOW_EXTRA="${ALLOW_EXTRA:-}"
DENY_EXTRA="${DENY_EXTRA:-}"
DOCKER_RESTART_SERVICES="${DOCKER_RESTART_SERVICES:-}"

TASKS=""; ONLY=""; STEP=0; DRY_RUN=0; CLI_BUDGET=""
usage() { sed -n '2,22p' "$0"; }
while [ $# -gt 0 ]; do case "$1" in
  --tasks)   TASKS="${2:-}"; shift 2;;
  --budget)  CLI_BUDGET="${2:-}"; shift 2;;
  --only)    ONLY="${2:-}"; shift 2;;
  --model)   MODEL="${2:-}"; shift 2;;
  --step)    STEP=1; shift;;
  --dry-run) DRY_RUN=1; shift;;
  -h|--help) usage; exit 0;;
  *) echo "unknown arg: $1" >&2; usage >&2; exit 2;;
esac; done

die() { echo "[dayshift] $*" >&2; exit 2; }

# --- argument + environment guards -------------------------------------------
case "$TASKS" in ''|*[!0-9]*|0) die "--tasks N is required (1..${MAX_TASKS}). Day Shift never runs an open-ended queue.";; esac
[ "$TASKS" -gt "$MAX_TASKS" ] && die "--tasks ${TASKS} exceeds MAX_TASKS=${MAX_TASKS} (raise it in dayshift.conf if you really mean it)."
[ -n "$CLI_BUDGET" ] && RUN_BUDGET="$CLI_BUDGET"
[ -z "$RUN_BUDGET" ] && RUN_BUDGET="$(awk -v n="$TASKS" -v b="$TASK_BUDGET" 'BEGIN{print n*b}')"
command -v python3 >/dev/null 2>&1 || die "python3 is required (log parsing + cost tracking)."
command -v claude  >/dev/null 2>&1 || die "claude CLI not found on PATH."
if command -v timeout >/dev/null 2>&1; then TIMEOUT_BIN="timeout"
elif command -v gtimeout >/dev/null 2>&1; then TIMEOUT_BIN="gtimeout"
else TIMEOUT_BIN=""; fi
case "$ISOLATION" in worktree|checkout) ;; *) die "ISOLATION must be worktree or checkout";; esac

if [ -z "$BASE_BRANCH" ]; then
  BASE_BRANCH="$(git -C "$REPO_DIR" symbolic-ref --quiet --short refs/remotes/origin/HEAD 2>/dev/null | sed 's#^origin/##')"
  [ -z "$BASE_BRANCH" ] && { git -C "$REPO_DIR" show-ref --verify --quiet refs/heads/main && BASE_BRANCH=main || BASE_BRANCH=master; }
fi
git -C "$REPO_DIR" rev-parse --verify --quiet "$BASE_BRANCH" >/dev/null || die "base branch '${BASE_BRANCH}' not found."

# --- permissions: universal base + repo extras. DENY always wins. ------------
# The agent never moves git: the RUNNER creates/switches branches & worktrees.
BASE_ALLOW="Read,Edit,Write,Grep,Glob,TodoWrite,Task,Agent,Skill,Workflow,\
Bash(git add *),Bash(git commit *),Bash(git status*),Bash(git diff*),\
Bash(git log*),Bash(git show*),Bash(git rev-parse*),Bash(git branch --show-current),\
Bash(git ls-files*),Bash(git blame*),Bash(git worktree list*),\
Bash(grep *),Bash(rg *),Bash(ls *),Bash(cat *),Bash(head *),Bash(tail *),\
Bash(find *),Bash(wc *),Bash(echo *),Bash(sed -n *),Bash(awk *),Bash(jq *),\
Bash(mkdir -p .review-crew-run*),Bash(cp *),Bash(sort *),Bash(diff *),\
Bash(curl -s http://localhost*),Bash(curl http://localhost*)"
BASE_DENY="Bash(git push*),Bash(git reset*),Bash(git clean*),Bash(git stash*),\
Bash(git restore*),Bash(git switch*),Bash(git checkout*),Bash(git rebase*),\
Bash(git merge*),Bash(git cherry-pick*),Bash(git worktree add*),\
Bash(git worktree remove*),Bash(git branch -d*),Bash(git branch -D*),\
Bash(git tag*),Bash(git remote*),Bash(git commit --amend*),Bash(gh *),\
Bash(rm *),Bash(rmdir *),Bash(sudo *),\
Bash(*docker*down*),Bash(*docker*volume*),Bash(*docker*prune*),\
Bash(*docker*exec*),Bash(docker rm*),Bash(docker stop*),Bash(docker kill*)"
ALLOW="$BASE_ALLOW"; [ -n "$ALLOW_EXTRA" ] && ALLOW="${ALLOW},${ALLOW_EXTRA}"
DENY="$BASE_DENY";  [ -n "$DENY_EXTRA" ] && DENY="${DENY},${DENY_EXTRA}"
if [ -n "$DOCKER_RESTART_SERVICES" ]; then
  ALLOW="${ALLOW},Bash(docker-compose restart*),Bash(docker compose restart*),\
Bash(docker-compose ps*),Bash(docker compose ps*),Bash(docker-compose logs*),Bash(docker compose logs*)"
fi
NO_ATTRIBUTION='{"attribution":{"commit":"","pr":""},"includeCoAuthoredBy":false}'

# --- queue helpers ------------------------------------------------------------
fm_get() {  # fm_get <file> <key> → value of a frontmatter key (comment stripped)
  awk -v k="$2" '
    /^---[ \t]*$/ { n++; if (n == 2) exit; next }
    n == 1 && index($0, k ":") == 1 {
      v = substr($0, length(k) + 2); sub(/[ \t]+#.*$/, "", v)
      gsub(/^[ \t]+|[ \t]+$/, "", v); print v; exit }' "$1"
}
fm_set() {  # fm_set <file> <key> <value> (key must already exist in frontmatter)
  local tmp; tmp="$(mktemp)"
  awk -v k="$2" -v v="$3" '
    /^---[ \t]*$/ { n++ }
    n == 1 && !done && index($0, k ":") == 1 {
      c = ""; if (match($0, /[ \t]+#.*$/)) c = substr($0, RSTART)
      print k ": " v c; done = 1; next }
    { print }' "$1" > "$tmp" && cat "$tmp" > "$1"; rm -f "$tmp"
}
title_of()  { grep -m1 '^# ' "$1" | sed 's/^# //'; }
name_of()   { basename "$1" .md; }
id_of()     { local n; n="$(name_of "$1")"; echo "${n%%-*}"; }
file_of_id(){ ls "$QUEUE_DIR/$1"-*.md "$QUEUE_DIR/$1.md" 2>/dev/null | head -1; }
branch_of() { local b; b="$(fm_get "$1" branch)"; [ -n "$b" ] && echo "$b" || echo "${BRANCH_PREFIX}$(name_of "$1")"; }
base_of() {
  local dep df; dep="$(fm_get "$1" after)"
  if [ -n "$dep" ]; then df="$(file_of_id "$dep")"; [ -n "$df" ] && { branch_of "$df"; return; }; fi
  echo "$BASE_BRANCH"
}
in_list() { case ",$2," in *",$1,"*) return 0;; esac; return 1; }

# --- select the tasks for this run -------------------------------------------
SELECTED=()
for f in "$QUEUE_DIR"/[0-9]*.md; do
  [ -f "$f" ] || continue
  [ "${#SELECTED[@]}" -ge "$TASKS" ] && break
  id="$(id_of "$f")"
  [ -n "$ONLY" ] && ! in_list "$id" "$ONLY" && continue
  [ "$(fm_get "$f" status)" = "ready" ] || continue
  dep="$(fm_get "$f" after)"
  if [ -n "$dep" ]; then
    df="$(file_of_id "$dep")"
    [ -z "$df" ] && { echo "[dayshift] skip ${id}: after: ${dep} — no such task." >&2; continue; }
    dep_status="$(fm_get "$df" status)"; dep_sel=0
    for s in ${SELECTED[@]+"${SELECTED[@]}"}; do [ "$s" = "$df" ] && dep_sel=1; done
    if [ "$dep_status" != "done" ] && [ "$dep_sel" = "0" ]; then
      echo "[dayshift] skip ${id}: depends on ${dep} (status: ${dep_status})." >&2; continue
    fi
  fi
  SELECTED+=("$f")
done

# --- plan + confirm -------------------------------------------------------------
GATES_TEXT=""
while IFS= read -r g; do [ -n "$g" ] && GATES_TEXT="${GATES_TEXT}     - ${g}"$'\n'; done <<EOF
$GATES
EOF

echo "════════════════════════════════════════════════════════════════"
echo " DAY SHIFT  repo=$(basename "$REPO_DIR")  base=${BASE_BRANCH}  isolation=${ISOLATION}"
echo " cap: ${TASKS} task(s) · \$${TASK_BUDGET}/task · \$${RUN_BUDGET} run · model=${MODEL} · quota ceiling=${QUOTA_CEILING:-off}"
echo "════════════════════════════════════════════════════════════════"
if [ "${#SELECTED[@]}" -eq 0 ]; then
  echo " No READY tasks in dayshift/queue/. Arm one by setting  status: ready  in its file."; exit 0
fi
i=0; for f in "${SELECTED[@]}"; do i=$((i+1))
  printf ' %d. [%s] %s\n      %s  ←  %s   review: %s\n' "$i" "$(id_of "$f")" "$(title_of "$f")" \
    "$(branch_of "$f")" "$(base_of "$f")" "$(fm_get "$f" review)"
done
echo " gates:"; printf '%s' "${GATES_TEXT:-     (none configured!)}"$'\n'
[ -z "$GATES" ] && echo " WARNING: no GATES — nothing will be verified before commit."
[ -z "$TIMEOUT_BIN" ] && echo " WARNING: no timeout/gtimeout — per-task wall-clock cap disabled (brew install coreutils)."

if [ "$DRY_RUN" = "1" ]; then
  echo ""; echo "[dry-run] ALLOW=${ALLOW}"; echo ""; echo "[dry-run] DENY=${DENY}"; exit 0
fi

# Started by hand only: a cron/launchd job has no terminal to confirm from.
[ -t 0 ] || die "refusing to run without a terminal — Day Shift is started by hand, never scheduled."
printf '\n Start? [y/N] '; read -r answer </dev/tty
case "$answer" in y|Y|yes) ;; *) echo " aborted."; exit 0;; esac

mkdir "$LOCK_DIR" 2>/dev/null || die "another run holds ${LOCK_DIR} (remove it if that run is dead)."
trap 'rm -rf "$LOCK_DIR"' EXIT
[ -f "$STOP_FILE" ] && { rm -f "$STOP_FILE"; echo "[dayshift] removed a stale STOP file."; }

# Keep runner scaffolding out of every commit (info/exclude is shared by worktrees).
EXCLUDE_FILE="$(git -C "$REPO_DIR" rev-parse --path-format=absolute --git-common-dir)/info/exclude"
mkdir -p "$(dirname "$EXCLUDE_FILE")"
for p in "/dayshift/" "/.dayshift-task/" "/.review-crew-run/"; do
  grep -qxF "$p" "$EXCLUDE_FILE" 2>/dev/null || echo "$p" >> "$EXCLUDE_FILE"
done

if [ "$ISOLATION" = "checkout" ]; then
  if [ -n "$(git -C "$REPO_DIR" status --porcelain)" ]; then
    git -C "$REPO_DIR" status --short >&2
    die "checkout mode needs a clean tree — commit your WIP first (or use ISOLATION=worktree)."
  fi
  ORIG_BRANCH="$(git -C "$REPO_DIR" branch --show-current)"
fi

RUN_ID="$(date +%Y-%m-%d_%H%M%S)"
RUN_DIR="${DS_DIR}/runs/${RUN_ID}"
mkdir -p "$RUN_DIR" "$HANDOFF_DIR"
SUMMARY="${RUN_DIR}/SUMMARY.md"
{ echo "# Day Shift run ${RUN_ID}"; echo
  echo "Repo \`$(basename "$REPO_DIR")\` · base \`${BASE_BRANCH}\` · cap ${TASKS} task(s), \$${RUN_BUDGET} · model ${MODEL}"; echo
  echo "| Task | Status | Branch | Base | Cost | Time | Notes |"
  echo "|------|--------|--------|------|------|------|-------|"; } > "$SUMMARY"
PUSH_CMDS=""

# --- per-task helpers -----------------------------------------------------------
INTERRUPTED=0
trap 'INTERRUPTED=1' INT

live_view() {  # condense stream-json into a readable live feed
  python3 -u -c '
import json, sys
for raw in sys.stdin:
    try: o = json.loads(raw)
    except Exception:
        s = raw.strip()
        if s: print("  ! " + s[:200], flush=True)
        continue
    t = o.get("type")
    if t == "assistant":
        for c in (o.get("message") or {}).get("content") or []:
            if c.get("type") == "text" and c.get("text", "").strip():
                print("  · " + c["text"].strip().replace("\n", " ")[:220], flush=True)
            elif c.get("type") == "tool_use":
                i = c.get("input") or {}
                d = i.get("command") or i.get("file_path") or i.get("description") or i.get("pattern") or i.get("skill") or ""
                print("  → %s %s" % (c.get("name"), str(d).replace("\n", " ")[:160]), flush=True)
    elif t == "result":
        print("  = %s  $%.2f  %s turns" % (o.get("subtype"), o.get("total_cost_usd") or 0, o.get("num_turns")), flush=True)
'
}

analyze_log() {  # → outcome|reason|cost|util5h|limit_hit
  python3 - "$1" <<'PYEOF'
import json, re, sys
PLAIN = re.compile(r'usage limit|too many requests|limit reached', re.I)
ERR = re.compile(r'\b429\b|too many requests|usage limit|overloaded|rate.?limit(ed)? exceeded', re.I)
outcome, reason, cost, util, limit = "none", "", "", "", 0
for raw in open(sys.argv[1], errors="replace"):
    raw = raw.strip()
    if not raw: continue
    try: o = json.loads(raw)
    except Exception:
        if PLAIN.search(raw): limit = 1
        continue
    t = o.get("type")
    if t == "rate_limit_event":
        info = o.get("rate_limit_info") or {}
        if info.get("status") != "allowed": limit = 1
        u = ((info.get("unifiedWindows") or {}).get("five_hour") or {}).get("utilization")
        if isinstance(u, (int, float)): util = u
    elif t == "result":
        cost = o.get("total_cost_usd", "")
        res = (o.get("result") or "").strip()
        last = res.splitlines()[-1].strip() if res else ""
        if last == "DAYSHIFT_TASK_DONE": outcome = "done"
        elif last.startswith("DAYSHIFT_TASK_BLOCKED"):
            outcome, reason = "blocked", last.split(":", 1)[-1].strip()
        if o.get("is_error") and ERR.search(res): limit = 1
    elif t == "error" and ERR.search(json.dumps(o)):
        limit = 1
reason = reason.replace("|", "/")[:200]
print(f"{outcome}|{reason}|{cost}|{util}|{limit}")
PYEOF
}

snapshot_partial() {  # commit leftover work so nothing is lost (no attribution)
  local wt="$1"
  if [ -n "$(git -C "$wt" status --porcelain)" ]; then
    git -C "$wt" add -A
    git -C "$wt" commit -q -m "wip(dayshift): partial snapshot — needs review" \
      -m "Auto-saved by dayshift/run.sh after an interrupted, failed or limited task. Keep, fold into the real commit, or drop it."
    echo "[dayshift] snapshotted partial work on $(git -C "$wt" branch --show-current)."
    return 0
  fi
  return 1
}

prepare_task_tree() {  # echoes the directory the agent will work in
  local f="$1" branch="$2" base="$3" wt
  if [ "$ISOLATION" = "worktree" ]; then
    wt="${WORKTREE_ROOT}/$(name_of "$f")"
    mkdir -p "$WORKTREE_ROOT"
    if [ -d "$wt" ]; then :                                    # resume a kept worktree
    elif git -C "$REPO_DIR" show-ref --verify --quiet "refs/heads/${branch}"; then
      git -C "$REPO_DIR" worktree add -q "$wt" "$branch" >&2 || return 1
    else
      git -C "$REPO_DIR" worktree add -q -b "$branch" "$wt" "$base" >&2 || return 1
    fi
    if [ -n "$WORKTREE_SETUP" ]; then
      echo "[dayshift] setup: ${WORKTREE_SETUP}" >&2
      (cd "$wt" && bash -c "$WORKTREE_SETUP") >&2 || { echo "[dayshift] WORKTREE_SETUP failed." >&2; return 1; }
    fi
  else
    wt="$REPO_DIR"
    if git -C "$wt" show-ref --verify --quiet "refs/heads/${branch}"; then git -C "$wt" switch -q "$branch" >&2 || return 1
    else git -C "$wt" switch -q -c "$branch" "$base" >&2 || return 1; fi
  fi
  echo "$wt"
}

ask_continue() { printf '\n Continue with the next task? [y/N] '; read -r a </dev/tty; case "$a" in y|Y|yes) return 0;; esac; return 1; }

# --- the run ----------------------------------------------------------------------
spent=0; ran=0; stop_reason="cap reached (${TASKS} task(s))"
for f in "${SELECTED[@]}"; do
  [ -f "$STOP_FILE" ] && { stop_reason="STOP file"; break; }
  if [ "$ran" -gt 0 ] && awk -v s="$spent" -v b="$TASK_BUDGET" -v r="$RUN_BUDGET" 'BEGIN{exit !(s+b>r)}'; then
    stop_reason="run budget (\$${spent} spent; another task could exceed \$${RUN_BUDGET})"; break
  fi
  id="$(id_of "$f")"; name="$(name_of "$f")"; title="$(title_of "$f")"
  branch="$(branch_of "$f")"; base="$(base_of "$f")"
  dep="$(fm_get "$f" after)"
  if [ -n "$dep" ] && [ "$(fm_get "$(file_of_id "$dep")" status)" != "done" ]; then
    echo "[dayshift] skip ${id}: dependency ${dep} did not finish."
    echo "| ${id} ${title} | skipped | \`${branch}\` | \`${base}\` | – | – | dependency ${dep} not done |" >> "$SUMMARY"
    continue
  fi

  echo ""; echo "──── task ${id}: ${title}  ($(date '+%H:%M:%S'))  spent \$${spent}/\$${RUN_BUDGET} ────"
  wt="$(prepare_task_tree "$f" "$branch" "$base")" || {
    echo "| ${id} ${title} | failed | \`${branch}\` | \`${base}\` | – | – | could not prepare branch/worktree |" >> "$SUMMARY"
    fm_set "$f" status failed; [ "$STOP_ON_FAIL" = "1" ] && { stop_reason="task ${id} failed to start"; break; }; continue; }
  ran=$((ran + 1))

  mkdir -p "$wt/.dayshift-task"
  cp "$f" "$wt/.dayshift-task/TASK.md"
  cp "${DS_DIR}/TASK_LOOP.md" "$wt/.dayshift-task/TASK_LOOP.md"
  rm -f "$wt/.dayshift-task/HANDOFF.md" "$wt/.dayshift-task/PR.md"

  CONV_TEXT=""; [ -n "$CONVENTIONS_DOC" ] && CONV_TEXT="Honor every rule in ${CONVENTIONS_DOC} — it is this repo's contract."
  RESTART_TEXT=""; [ -n "$DOCKER_RESTART_SERVICES" ] && RESTART_TEXT="If you changed code these services run, restart them before the gates: docker compose restart ${DOCKER_RESTART_SERVICES} (never down)."
  PROMPT="You are the DAY SHIFT agent for $(basename "$REPO_DIR"), working ONE task.

Read .dayshift-task/TASK_LOOP.md and follow it exactly. The task is .dayshift-task/TASK.md.
You are on branch ${branch}, created from ${base} by the runner. ${CONV_TEXT}

Gates that MUST pass before you commit (run in order):
${GATES_TEXT:-     (none configured — say so in the handoff)}
${RESTART_TEXT}
Review: run the review-crew skill at --depth ${REVIEW_DEPTH} with the specialists named in the task's 'review:' field ('none' = skip).

HARD RULES: never push, never run gh, never switch branches or touch other worktrees,
never delete files with rm (the runner cleans scaffolding), no Claude attribution in
commits. End your final message with DAYSHIFT_TASK_DONE or DAYSHIFT_TASK_BLOCKED: <reason>
on its own last line."

  log="${RUN_DIR}/${name}.jsonl"; t0="$(date +%s)"
  ( cd "$wt" && ${TIMEOUT_BIN:+$TIMEOUT_BIN "$TASK_TIMEOUT"} claude -p "$PROMPT" \
      --model "$MODEL" --permission-mode acceptEdits \
      --allowedTools "$ALLOW" --disallowedTools "$DENY" \
      --max-turns "$TASK_MAX_TURNS" --max-budget-usd "$TASK_BUDGET" \
      --settings "$NO_ATTRIBUTION" --output-format stream-json --verbose ) 2>&1 \
    | tee "$log" | live_view
  mins=$(( ($(date +%s) - t0) / 60 ))

  IFS='|' read -r outcome reason cost util limit <<EOF
$(analyze_log "$log")
EOF
  [ -z "$cost" ] && cost="$TASK_BUDGET"   # no result event (timeout/kill): assume the cap was spent
  cost="$(awk -v c="$cost" 'BEGIN{printf "%.2f", c}')"
  spent="$(awk -v s="$spent" -v c="$cost" 'BEGIN{printf "%.2f", s+c}')"

  rm -rf "$wt/.review-crew-run"
  [ -f "$wt/.dayshift-task/HANDOFF.md" ] && cp "$wt/.dayshift-task/HANDOFF.md" "${HANDOFF_DIR}/${name}.md"
  [ -f "$wt/.dayshift-task/PR.md" ]      && cp "$wt/.dayshift-task/PR.md"      "${HANDOFF_DIR}/${name}.pr.md"
  rm -rf "$wt/.dayshift-task"
  # A clean finish never gets a wip commit: leftover UNTRACKED files after a
  # done task are usually gate artifacts (__pycache__, coverage…), so they're
  # reported, not committed. Leftover TRACKED edits mean the task isn't done.
  notes=""; snapped=0
  tracked_dirty="$(git -C "$wt" status --porcelain --untracked-files=no)"
  if [ "$outcome" = "done" ] && [ "$INTERRUPTED" = "0" ] && [ -z "$tracked_dirty" ]; then
    untracked="$(git -C "$wt" ls-files --others --exclude-standard | head -3 | tr '\n' ' ')"
    [ -n "$untracked" ] && notes="untracked files left uncommitted (artifacts? forgotten?): ${untracked}"
  else
    snapshot_partial "$wt" && snapped=1
  fi
  ahead="$(git -C "$wt" rev-list --count "${base}..HEAD" 2>/dev/null || echo 0)"

  if [ "$INTERRUPTED" = "1" ]; then status="partial"; notes="interrupted (Ctrl-C)"
  elif [ "$outcome" = "blocked" ]; then status="blocked"; notes="$reason"
  elif [ "$outcome" = "done" ] && [ "$snapped" = "0" ] && [ "$ahead" -gt 0 ]; then status="done"
  elif [ "$ahead" -gt 0 ]; then status="partial"; notes="no clean finish — review the wip commit"
  else status="failed"; notes="no commits"; fi
  [ "$limit" = "1" ] && notes="${notes:+$notes; }usage limit hit"
  if git -C "$wt" log "${base}..HEAD" --format=%B 2>/dev/null | grep -qiE 'co-authored-by: *claude|generated with \[?claude'; then
    notes="${notes:+$notes; }WARNING: Claude attribution in a commit message"
  fi
  fm_set "$f" status "$status"

  if [ "$ISOLATION" = "worktree" ]; then
    if { [ "$status" = "done" ] || [ "$status" = "blocked" ]; } && [ -z "$(git -C "$wt" status --porcelain)" ]; then
      git -C "$REPO_DIR" worktree remove "$wt" 2>/dev/null || notes="${notes:+$notes; }worktree kept: $wt"
    else notes="${notes:+$notes; }worktree kept: $wt"; fi
  fi

  echo "| ${id} ${title} | ${status} | \`${branch}\` | \`${base}\` | \$${cost} | ${mins}m | ${notes} |" >> "$SUMMARY"
  echo "[dayshift] task ${id}: ${status}  (\$${cost}, ${mins}m, ${ahead} commit(s))${notes:+  — $notes}"
  if [ "$status" = "done" ]; then
    pr="dayshift/handoffs/${name}.pr.md"
    PUSH_CMDS="${PUSH_CMDS}git push -u origin ${branch}"$'\n'
    PUSH_CMDS="${PUSH_CMDS}gh pr create --draft --base ${base} --head ${branch} --title \"\$(head -1 ${pr} | sed 's/^# //')\" --body \"\$(tail -n +3 ${pr})\""$'\n\n'
  fi

  [ "$INTERRUPTED" = "1" ] && { stop_reason="interrupted (Ctrl-C)"; break; }
  [ "$limit" = "1" ] && { stop_reason="usage limit hit — try again after it resets"; break; }
  if [ -n "$QUOTA_CEILING" ] && [ -n "$util" ] && awk -v u="$util" -v c="$QUOTA_CEILING" 'BEGIN{exit !(u>=c)}'; then
    stop_reason="5h quota at $(awk -v u="$util" 'BEGIN{printf "%d", u*100}')% (ceiling $(awk -v c="$QUOTA_CEILING" 'BEGIN{printf "%d", c*100}')%) — leaving headroom for your own work"; break
  fi
  if [ "$status" != "done" ] && [ "$STOP_ON_FAIL" = "1" ]; then stop_reason="task ${id} ended ${status}"; break; fi
  if [ "$STEP" = "1" ] && [ "$f" != "${SELECTED[${#SELECTED[@]}-1]}" ]; then
    ask_continue || { stop_reason="stopped after task ${id} (--step)"; break; }
  fi
done

[ "$ISOLATION" = "checkout" ] && [ -n "${ORIG_BRANCH:-}" ] && git -C "$REPO_DIR" switch -q "$ORIG_BRANCH"

{ echo; echo "**Stopped:** ${stop_reason}. **Spent:** \$${spent} of \$${RUN_BUDGET}."
  echo; echo "Handoffs: \`dayshift/handoffs/\` · logs: \`dayshift/runs/${RUN_ID}/\`"
  if [ -n "$PUSH_CMDS" ]; then
    echo; echo "## Ship (you run these — the runner never pushes)"; echo; echo '```bash'; printf '%s' "$PUSH_CMDS"; echo '```'
  fi; } >> "$SUMMARY"

echo ""; echo "════════════════════════════════════════════════════════════════"
cat "$SUMMARY"
echo "════════════════════════════════════════════════════════════════"
[ "$INTERRUPTED" = "1" ] && exit 130
exit 0
