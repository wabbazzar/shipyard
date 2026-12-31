#!/bin/bash
# agents/build/runner.sh — generic build wrapper.
#
# Live and dry-run modes run natively here (nightly feedback triage →
# autonomous PRs). Incident mode is RETIRED (D-L15): incident repair now
# routes through the design loop (medic writes a proposal → mentat →
# helldiver). `--mode ticket` drives execute-ticket on a ratified ticket,
# gated behind [build] ticket_mode (default false → no-op).
#
# At [install] level 4 and 5 a live or ticket build runs in a worktree of its
# own, and this code, not the model, checks its diff and opens the pull request
# (agents/lib/build-worktree.sh). With no level it runs in the shared checkout.
#
# Usage:
#   runner.sh --project DIR --mode live
#   runner.sh --project DIR --mode dry-run
#   runner.sh --project DIR --mode ticket --ticket-file PATH   # gated: [build].ticket_mode
#   runner.sh --project DIR --check-config   # print effective gates, read-only
#
# Result file (written to $PROJECT_DIR/$paths.result_dir/<svc>-result.json):
#   {pass, incident_id, branch, pr_url, merge_sha, files_changed, errors}

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
QUARTET_DIR="${QUARTET_DIR:-$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)}"
export QUARTET_DIR   # the gate file's commands use it
LOG_EVENT="$QUARTET_DIR/agents/lib/log_event.sh"

export QUARTET_SOURCE="${QUARTET_SOURCE:-system}"

# ---------- argv ------------------------------------------------------------
PROJECT_DIR=""
MODE=""
INCIDENT_FILE=""
TICKET_FILE=""
UPSTREAM_WORK_ID=""
CHECK_CONFIG=0
while [ $# -gt 0 ]; do
  case "$1" in
    --project)        PROJECT_DIR="$2"; shift 2 ;;
    --mode)           MODE="$2"; shift 2 ;;
    --incident-file)  INCIDENT_FILE="$2"; shift 2 ;;
    --ticket-file|--ticket) TICKET_FILE="$2"; shift 2 ;;
    --upstream-work-id) UPSTREAM_WORK_ID="$2"; shift 2 ;;
    --check-config)   CHECK_CONFIG=1; shift ;;
    -h|--help)        sed -n '2,20p' "$0"; exit 0 ;;
    *)                echo "unknown arg: $1" >&2; exit 2 ;;
  esac
done
[ -z "$PROJECT_DIR" ] && { echo "--project required" >&2; exit 2; }
[ -d "$PROJECT_DIR" ] || { echo "project dir missing: $PROJECT_DIR" >&2; exit 2; }
[ "$CHECK_CONFIG" -eq 0 ] && [ -z "$MODE" ] && { echo "--mode required" >&2; exit 2; }

CONFIG_FILE="$PROJECT_DIR/.agents/config.toml"
[ -f "$CONFIG_FILE" ] || { echo "config not found: $CONFIG_FILE" >&2; exit 2; }

source "$QUARTET_DIR/agents/lib/load-config.sh"
# shellcheck disable=SC1091
source "$QUARTET_DIR/agents/lib/post-run.sh"
# shellcheck disable=SC1091
source "$QUARTET_DIR/agents/lib/spawn.sh"
# shellcheck disable=SC1091
source "$QUARTET_DIR/agents/lib/detect-trunk.sh"
CFG_JSON="$(load_config_json "$CONFIG_FILE")" || \
  { echo "failed to parse $CONFIG_FILE" >&2; exit 2; }

# Trunk reconciliation is strictly opt-in; reject misspelled string booleans.
if ! jq_from_json "$CFG_JSON" -e '
  if ((.build // {}) | has("reconcile_trunk"))
  then (.build.reconcile_trunk | type) == "boolean" else true end' >/dev/null; then
  echo "build.reconcile_trunk must be a boolean" >&2
  exit 2
fi
RECONCILE_TRUNK="$(jq_from_json "$CFG_JSON" -r '.build.reconcile_trunk // false')"

# Replaces the live preflight's `git push origin <trunk>` for projects whose
# trunk refuses direct pushes (commits must go through CI first).
if ! jq_from_json "$CFG_JSON" -e '
  if ((.build // {}) | has("trunk_push_cmd"))
  then (.build.trunk_push_cmd | type == "string" and length > 0) else true end' >/dev/null; then
  echo "build.trunk_push_cmd must be a non-empty string" >&2
  exit 2
fi
TRUNK_PUSH_CMD="$(jq_from_json "$CFG_JSON" -r '.build.trunk_push_cmd // ""')"

PROJECT_NAME="$(jq_from_json "$CFG_JSON" -r '.project_name')"

# Canonical role identity + resolved display name (svc string). Legacy
# configs (no [names] block) resolve the display to the role id "build";
# exactly as they are today.
ROLE="build"
export QUARTET_ROLE="$ROLE"
# shellcheck disable=SC1091
source "$QUARTET_DIR/agents/lib/naming.sh"
ROLE_DISPLAY="$(role_display "$ROLE" "$CFG_JSON")"
DISPLAY_TITLE="$(display_title "$ROLE_DISPLAY")"
SVC="$PROJECT_NAME-$ROLE_DISPLAY"

# Trunk branch — config wins, else origin/HEAD; unresolvable fails loudly.
TRUNK_BRANCH="$(detect_trunk "$CFG_JSON" "$PROJECT_DIR")" || exit 2
RESULT_DIR_REL="$(jq_from_json "$CFG_JSON" -r '.paths.result_dir // "tmp"')"
WORKTREE_DIR_REL="$(jq_from_json "$CFG_JSON" -r '.paths.worktree_dir // ".worktrees"')"

# ---------- --check-config: print effective gates, then stop ----------------
# STRICTLY read-only: no result files, no events, no claude, no gh.
if [ "$CHECK_CONFIG" -eq 1 ]; then
  jq -n \
    --arg agent "$ROLE" \
    --arg role "$ROLE" \
    --arg display "$ROLE_DISPLAY" \
    --arg dir "$PROJECT_DIR" \
    --arg trunk "$TRUNK_BRANCH" \
    --argjson cfg "$CFG_JSON" \
    '{agent:$agent, role:$role, display:$display,
      project:$cfg.project_name, project_dir:$dir, trunk:$trunk,
      can_merge:($cfg.medic.can_merge // false),
      allow_no_ci:($cfg.build.allow_no_ci // false),
      reconcile_trunk:($cfg.build.reconcile_trunk // false),
      in_scope_paths:($cfg.build.in_scope_paths // []),
      forbidden_paths:($cfg.build.forbidden_paths // []),
      budgets:{budget_tokens_daily:($cfg.build.budget_tokens_daily // 1000000),
               wall_clock_sec:($cfg.build.wall_clock_sec // 3600)}}'
  exit 0
fi

crew_policy_apply "$ROLE" "$CFG_JSON"
outcome_lineage_start_run "$CFG_JSON" || {
  echo "failed to initialize outcome lineage" >&2
  exit 2
}

ISOLATED=false
if [ "$MODE" != "dry-run" ] && jq_from_json "$CFG_JSON" -e '._shipyard_level.crew_commits' >/dev/null; then
  ISOLATED=true
  if ! jq_from_json "$CFG_JSON" -e '.build.worktree_setup // "" | type == "string"' >/dev/null; then
    echo "build.worktree_setup must be one shell command, written as text" >&2
    exit 2
  fi
  # shellcheck source=agents/lib/build-worktree.sh
  source "$QUARTET_DIR/agents/lib/build-worktree.sh"
fi

RESULT_DIR="$PROJECT_DIR/$RESULT_DIR_REL"
WORKTREE_DIR="$PROJECT_DIR/$WORKTREE_DIR_REL"
mkdir -p "$RESULT_DIR" "$WORKTREE_DIR"

now_iso() { date -u +%Y-%m-%dT%H:%M:%SZ; }

# ---------- live / dry-run: native handling ---------------------------------
if [ "$MODE" = "live" ] || [ "$MODE" = "dry-run" ]; then
  ROLE_FILE="$SCRIPT_DIR/role.md"
  PROJECT_PROMPT="$PROJECT_DIR/.agents/build.md"
  [ -f "$ROLE_FILE" ]      || { echo "role.md missing: $ROLE_FILE" >&2; exit 2; }
  [ -f "$PROJECT_PROMPT" ] || { echo "project build.md missing: $PROJECT_DIR/.agents/" >&2; exit 2; }

  WALL_CLOCK="$(jq_from_json "$CFG_JSON" -r '.build.wall_clock_sec // 3600')"
  BUDGET_TOKENS="$(jq_from_json "$CFG_JSON" -r '.build.budget_tokens_daily // 1000000')"
  [[ "$BUDGET_TOKENS" =~ ^[0-9]+$ ]] || BUDGET_TOKENS=1000000
  PROJECT_OWNER="$(jq_from_json "$CFG_JSON" -r '.project_owner // ""')"

  RESULT_FILE="$RESULT_DIR/$SVC-result.json"
  LOG_FILE="$RESULT_DIR/$SVC-last-run.log"
  FYI_LOG="$PROJECT_DIR/$(jq_from_json "$CFG_JSON" -r '.build.fyi_log // "data/fyi-requests.jsonl"')"

  JOB_START="$(date +%s)"
  echo "[$SVC] $(now_iso) start mode=$MODE" > "$LOG_FILE"
  [ -x "$LOG_EVENT" ] && "$LOG_EVENT" "$SVC" job.start \
    mode="$MODE" project="$PROJECT_NAME" || true

  cd "$PROJECT_DIR"

  push_trunk() {
    if [ -n "$TRUNK_PUSH_CMD" ]; then
      timeout 300 bash -c "$TRUNK_PUSH_CMD"
    else
      git push origin "$TRUNK_BRANCH"
    fi
  }

  # Pre-flight: live only. dry-run does no git ops, so skip.
  if [ "$MODE" = "live" ] && [ "$ISOLATED" = false ]; then
    # Enumerate files beneath otherwise-wholly-untracked discovery directories;
    # default porcelain output may collapse them to a single `?? .claude/` row.
    PORCELAIN="$(git status --porcelain --untracked-files=all)"
    if [ -n "$PORCELAIN" ]; then
      # Installer-owned discovery links are runtime state, not project edits.
      # Exempt only an untracked symlink in one of the two skill roots when its
      # fully resolved target remains beneath this Shipyard checkout's skills
      # directory. Broken, retargeted, regular, and modified paths stay dirty.
      MANAGED_SKILLS_ROOT="$(cd -P "$QUARTET_DIR/skills" 2>/dev/null && pwd -P)"
      REAL_DIRTY=""
      while IFS= read -r line; do
        [ -z "$line" ] && continue
        path="${line:3}"
        managed=false
        case "$line" in
          '?? .claude/skills/'*|'?? .agents/skills/'*)
            if [ -n "$MANAGED_SKILLS_ROOT" ] && [ -L "$path" ]; then
              target="$(readlink "$path" 2>/dev/null || true)"
              case "$target" in
                /*) ;;
                *) target="$(dirname "$path")/$target" ;;
              esac
              target="$(cd -P "$target" 2>/dev/null && pwd -P)" || target=""
              case "$target" in
                "$MANAGED_SKILLS_ROOT"/*) managed=true ;;
              esac
            fi
            ;;
          # install.sh --wire-shoulder writes this delivery-env fragment at
          # install time; it is machine-local runtime state, never meant to be
          # committed, and was never added to a project's .gitignore. Left
          # unexempted it makes the pre-flight see a permanently dirty tree.
          '?? .agents/shoulder.env') managed=true ;;
        esac
        [ "$managed" = true ] && continue
        REAL_DIRTY="$REAL_DIRTY$line
"
      done <<<"$PORCELAIN"

      if [ -n "$REAL_DIRTY" ]; then
        echo "[$SVC] SKIP: main checkout dirty (benign — not a failure)" >> "$LOG_FILE"
        printf '%s' "$REAL_DIRTY" >> "$LOG_FILE"
        # Benign precondition: uncommitted changes mean "skip this cycle", not a
        # failure. Record the skip for observability but exit 0 so the systemd
        # unit does not enter `failed` — which the medic reads as self_failure
        # and freezes 24h (ticket 041). A routine skip does not page the owner.
        [ -x "$LOG_EVENT" ] && "$LOG_EVENT" "$SVC" job.end \
          mode="$MODE" status="abort" reason="dirty" || true
        exit 0
      fi
    fi
    CB="$(git rev-parse --abbrev-ref HEAD)"
    if [ "$CB" != "$TRUNK_BRANCH" ]; then
      echo "[$SVC] SKIP: not on $TRUNK_BRANCH ($CB) — benign, not a failure" >> "$LOG_FILE"
      # Same benign class as a dirty tree: skip cleanly (exit 0), do not fail
      # the unit or page the owner (ticket 041).
      [ -x "$LOG_EVENT" ] && "$LOG_EVENT" "$SVC" job.end \
        mode="$MODE" status="abort" reason="not_trunk" || true
      exit 0
    fi
    if [ "$RECONCILE_TRUNK" = true ]; then
      # This opt-in guard preserves caller work. The initial dirty guard above
      # already approved installer-owned untracked symlinks/runtime fragments.
      PREFLIGHT_HEAD="$(git rev-parse HEAD)"
      preflight_unchanged() {
        [ "$(git rev-parse --abbrev-ref HEAD)" = "$TRUNK_BRANCH" ] &&
          [ "$(git rev-parse HEAD)" = "$PREFLIGHT_HEAD" ] &&
          [ "$(git status --porcelain --untracked-files=all)" = "$PORCELAIN" ]
      }
      git_detail() {
        python3 -c '
import re,sys
text=re.sub(r"\x1b\[[0-?]*[ -/]*[@-~]", "", sys.stdin.read())
lines=[re.sub(r"[\x00-\x1f\x7f]", "", line).strip() for line in text.splitlines()]
lines=[line for line in lines if line and not re.match(r"^(remote: *)?hint:", line)]
print("; ".join(lines)[:300])'
      }
      preflight_event() {
        [ -x "$LOG_EVENT" ] && "$LOG_EVENT" "$SVC" job.end \
          mode="$MODE" status=abort reason="$1" detail="$2" || true
      }
      skip_changed_preflight() {
        echo "[$SVC] SKIP: checkout changed during Git preflight" >> "$LOG_FILE"
        preflight_event preflight_changed "Checkout changed during Git preflight; left caller work untouched."
        exit 0
      }
      GIT_OUTPUT="$(git fetch origin "$TRUNK_BRANCH" --quiet 2>&1)"
      GIT_RC=$?
      printf '%s\n' "$GIT_OUTPUT" >> "$LOG_FILE"
      if [ "$GIT_RC" -ne 0 ]; then
        preflight_event fetch_failed "$(printf '%s' "$GIT_OUTPUT" | git_detail)"
        exit 1
      fi
      preflight_unchanged || skip_changed_preflight
      # Resolve the fetched tracking ref once. Missing/corrupt refs or graph
      # errors must never masquerade as an empty (already-current) graph.
      REMOTE_HEAD="$(git rev-parse --verify "refs/remotes/origin/$TRUNK_BRANCH^{commit}" 2>&1)" || {
        preflight_event git_state_failed "$(printf '%s' "$REMOTE_HEAD" | git_detail)"
        exit 1
      }
      REMOTE_COMMITS="$(git rev-list "$PREFLIGHT_HEAD..$REMOTE_HEAD" 2>&1)" || {
        preflight_event git_state_failed "$(printf '%s' "$REMOTE_COMMITS" | git_detail)"
        exit 1
      }
      if [ -n "$REMOTE_COMMITS" ]; then
        GIT_OUTPUT="$(git merge-base --is-ancestor "$PREFLIGHT_HEAD" "$REMOTE_HEAD" 2>&1)"
        GRAPH_RC=$?
        if [ "$GRAPH_RC" -gt 1 ]; then
          preflight_event git_state_failed "$(printf '%s' "$GIT_OUTPUT" | git_detail)"
          exit 1
        elif [ "$GRAPH_RC" -eq 0 ]; then
          GIT_OUTPUT="$(git merge --ff-only "$REMOTE_HEAD" 2>&1)"
        else
          GIT_OUTPUT="$(git merge --no-edit "$REMOTE_HEAD" 2>&1)"
        fi
        GIT_RC=$?
        printf '%s\n' "$GIT_OUTPUT" >> "$LOG_FILE"
        if [ "$GIT_RC" -ne 0 ]; then
          # Only abort a merge we started. Never reset/stash caller changes.
          if [ -f "$(git rev-parse --git-path MERGE_HEAD)" ]; then
            if ! git merge --abort >> "$LOG_FILE" 2>&1; then
              preflight_event merge_abort_failed "Git merge could not be aborted; inspect checkout before retrying."
              exit 1
            fi
          fi
          DETAIL="$(printf '%s' "$GIT_OUTPUT" | git_detail)"
          preflight_event push_diverged "$DETAIL"
          NOTICE_FILE="$(git rev-parse --git-path shipyard-build-trunk-notice)"
          NOTICE_DAY="$(date -u +%Y-%m-%d)"
          if [ "$(cat "$NOTICE_FILE" 2>/dev/null || true)" != "$NOTICE_DAY" ]; then
            # Best-effort once/day attempt: the notification wrapper intentionally
            # hides transport failures. Avoid paging every scheduled conflict run.
            printf '%s\n' "$NOTICE_DAY" > "$NOTICE_FILE"
            quartet_notify --class actionable --episode "trunk-conflict:$PROJECT_NAME:$NOTICE_DAY" \
              "$SVC (trunk conflict)" \
              "Trunk reconciliation stopped; resolve $TRUNK_BRANCH versus origin/$TRUNK_BRANCH manually before retrying. $DETAIL" || true
          fi
          exit 0
        fi
        PREFLIGHT_HEAD="$(git rev-parse HEAD)"
      fi
      preflight_unchanged || skip_changed_preflight
      # A fetched commit (or another author before the snapshot) may change
      # budgets/permissions. Never push or invoke a model using stale policy.
      CURRENT_CFG_JSON="$(load_config_json "$CONFIG_FILE" 2>/dev/null)" || {
        preflight_event config_read_failed "Project configuration could not be re-read after Git integration; inspect it before retrying."
        exit 1
      }
      if [ "$(jq_from_json "$CURRENT_CFG_JSON" -S -c '.')" != "$(jq_from_json "$CFG_JSON" -S -c '.')" ]; then
        preflight_event config_changed "Project configuration changed during Git integration; skipped push/model work. The next cycle will load the new policy."
        exit 0
      fi
      LOCAL_COMMITS="$(git rev-list "$REMOTE_HEAD..$PREFLIGHT_HEAD" 2>&1)" || {
        preflight_event git_state_failed "$(printf '%s' "$LOCAL_COMMITS" | git_detail)"
        exit 1
      }
      if [ -n "$LOCAL_COMMITS" ]; then
        GIT_OUTPUT="$(push_trunk 2>&1)"
        GIT_RC=$?
        printf '%s\n' "$GIT_OUTPUT" >> "$LOG_FILE"
        if [ "$GIT_RC" -ne 0 ]; then
          preflight_event push_failed "$(printf '%s' "$GIT_OUTPUT" | git_detail)"
          exit 1
        fi
      fi
    else
    git fetch origin "$TRUNK_BRANCH" --quiet 2>>"$LOG_FILE" || true
    if [ -n "$(git rev-list "origin/$TRUNK_BRANCH..$TRUNK_BRANCH" 2>/dev/null)" ]; then
      echo "[$SVC] pushing local $TRUNK_BRANCH ahead-of-origin commits" >> "$LOG_FILE"
      push_trunk >> "$LOG_FILE" 2>&1 || {
        [ -x "$LOG_EVENT" ] && "$LOG_EVENT" "$SVC" job.end \
          mode="$MODE" status="abort" reason="push_failed" \
          ${TRUNK_PUSH_CMD:+detail="$(tail -n 3 "$LOG_FILE" | tr '\n' ' ' | cut -c1-300)"} || true
        exit 1
      }
    fi
    fi
  fi

# ---------- daily token budget gate (D-O1: caps are token-based) ------------
  # Sum today's job.end token usage for THIS svc only — the events dir is
  # fleet-shared, so an unscoped sum would count other projects' runs.
  tokens_used_today() {
    local f="${QUARTET_EVENTS_DIR:-/nonexistent}/$(date -u +%Y-%m-%d).jsonl"
    [ -f "$f" ] || { echo 0; return; }
    jq -R 'fromjson?' <"$f" 2>/dev/null | \
      jq -s --arg svc "$SVC" \
        '[.[] | select(.svc==$svc and .event=="job.end") | (.tokens // 0)] | add // 0' \
      2>/dev/null || echo 0
  }
  TOKENS_USED="$(tokens_used_today)"; [[ "$TOKENS_USED" =~ ^[0-9]+$ ]] || TOKENS_USED=0
  if [ "$TOKENS_USED" -ge "$BUDGET_TOKENS" ]; then
    echo "[$SVC] skip: daily token budget reached ($TOKENS_USED >= $BUDGET_TOKENS)" >> "$LOG_FILE"
    [ -x "$LOG_EVENT" ] && "$LOG_EVENT" "$SVC" build.skipped \
      reason=budget tokens_used="$TOKENS_USED" budget="$BUDGET_TOKENS" || true
    BUDGET_EPISODE="$(agent_episode "$PROJECT_NAME" "$ROLE" "$MODE" budget "")"
    quartet_notify --class routine --episode "$BUDGET_EPISODE" "$SVC (budget)" \
      "over daily token budget ($TOKENS_USED/$BUDGET_TOKENS); run skipped until tomorrow" || true
    JOB_DUR=$(( $(date +%s) - JOB_START ))
    [ -x "$LOG_EVENT" ] && "$LOG_EVENT" "$SVC" job.end \
      mode="$MODE" status="skipped" reason="budget" duration_s="$JOB_DUR" \
      tokens_used="$TOKENS_USED" budget="$BUDGET_TOKENS" || true
    exit 0
  fi

  RUN_MODEL=(spawn_model)
  MODEL_RESULT="$RESULT_FILE"
  if [ "$ISOLATED" = true ]; then
    RUN_MODEL=(build_worktree_run "nightly-$(date -u +%Y%m%d-%H%M%S)" "" ""
      "One item from the project's feedback, named in the text above.")
    # Some harnesses may write only in the worktree and the temp folder.
    MODEL_RESULT="$(mktemp)" || { echo "no temporary file could be made; check the disk and TMPDIR" >&2; exit 2; }
  fi

  RUN_CONTEXT="$(jq -n \
    --arg mode "$MODE" \
    --arg name "$PROJECT_NAME" \
    --arg dir "$PROJECT_DIR" \
    --arg owner "$PROJECT_OWNER" \
    --arg ts "$(now_iso)" \
    --arg result_file "$MODEL_RESULT" \
    --arg fyi_log "$FYI_LOG" \
    --arg worktree_dir "$WORKTREE_DIR" \
    --argjson cfg "$CFG_JSON" \
    '{mode:$mode, project_name:$name, project_dir:$dir, project_owner:$owner,
      timestamp:$ts, result_file:$result_file, fyi_log:$fyi_log,
      worktree_dir:$worktree_dir, config:$cfg}')"

  PROMPT="$(cat "$ROLE_FILE")

---

$(cat "$PROJECT_PROMPT")

---

RUN CONTEXT (write your result to $MODEL_RESULT — JSON only, no prose):

$RUN_CONTEXT"

  MODEL="${BUILD_MODEL:-sonnet}"
  HARNESS="${BUILD_HARNESS:-claude}"
  PROVIDER="${BUILD_PROVIDER:-}"
  : > "$RESULT_FILE"

  # The json envelope gives real token usage for the daily gate; timeout
  # stays as the per-invocation runaway guard.
  "${RUN_MODEL[@]}" --harness "$HARNESS" --model "$MODEL" --provider "$PROVIDER" \
    --prompt "$PROMPT" --log "$LOG_FILE" --timeout "$WALL_CLOCK" \
    --skip-perms --json
  CLAUDE_OUT="$SPAWN_RAW"; EXIT="$SPAWN_RC"; TOKENS="$SPAWN_TOKENS"
  echo "[$SVC] claude exit=$EXIT" >> "$LOG_FILE"
  # Keep the operator debug trail the text mode used to provide.
  jq -r '.result // empty' <<<"$CLAUDE_OUT" >> "$LOG_FILE" 2>/dev/null || true

  # Live mode only — clean up any worktrees the build agent left behind. Belt-and-
  # suspenders for the case where claude crashed mid-run.
  if [ "$MODE" = "live" ] && [ "$ISOLATED" = false ]; then
    while read -r wt; do
      [ -z "$wt" ] && continue
      path="$(awk '{print $1}' <<<"$wt")"
      case "$path" in
        *"/.worktrees/build-"*|*"/.worktrees/medic-incident-"*)
          echo "[$SVC] cleanup leftover worktree $path" >> "$LOG_FILE"
          git worktree remove --force "$path" 2>>"$LOG_FILE" || true ;;
      esac
    done < <(git worktree list --porcelain 2>/dev/null | grep '^worktree ' | sed 's/^worktree //')
  fi

  # Build human-facing summary. Project may ship its own formatter at
  # scripts/build-format-signal.mjs (optional per-project); fall back to a
  # generic line if not.
  FMT="$PROJECT_DIR/scripts/build-format-signal.mjs"
  SUMMARY_FILE="$RESULT_DIR/$SVC-signal.txt"
  if [ -f "$RESULT_FILE" ] && [ -s "$RESULT_FILE" ]; then
    if [ -x "$FMT" ] || [ -f "$FMT" ]; then
      node "$FMT" "$RESULT_FILE" > "$SUMMARY_FILE" 2>>"$LOG_FILE" || \
        echo "$PROJECT_NAME $ROLE_DISPLAY ($MODE) — formatter failed; see $LOG_FILE" > "$SUMMARY_FILE"
    else
      jq -r --arg name "$PROJECT_NAME" --arg mode "$MODE" --arg d "$ROLE_DISPLAY" \
        '"\($name) \($d) (\($mode)) — pass=\(.pass) items=\(.items|length)"' \
        "$RESULT_FILE" > "$SUMMARY_FILE" 2>/dev/null || \
        echo "$PROJECT_NAME $ROLE_DISPLAY ($MODE) — no result." > "$SUMMARY_FILE"
    fi
    PASS="$(jq -r '.pass // false' "$RESULT_FILE")"
  else
    echo "$PROJECT_NAME $ROLE_DISPLAY ($MODE) — no result file produced (exit=$EXIT)." > "$SUMMARY_FILE"
    PASS="false"
  fi

  SUMMARY="$(cat "$SUMMARY_FILE")"
  if [ "$PASS" = "true" ]; then
    RUN_CAUSE="pass"
    RUN_CLASS="routine"
    JOB_STATUS="ok"
  else
    RUN_CAUSE="result_failure"
    RUN_CLASS="actionable"
    JOB_STATUS="fail"
  fi
  FINISH=()
  if [ "$ISOLATED" = true ]; then
    SUMMARY="${BW_REASON:-$SUMMARY${BW_PR_URL:+ Pull request: $BW_PR_URL}}"
    [ "$BW_CLASS" = routine ] || RUN_CLASS="$BW_CLASS"
    FINISH=(${BW_FIELDS[@]+"${BW_FIELDS[@]}"})
    # The owner gets the reason and the next step here; medic would repeat it.
    [ -z "$BW_REASON" ] || FINISH+=(--no-escalate)
  fi
  RUN_EPISODE="$(agent_episode "$PROJECT_NAME" "$ROLE" "$MODE" "$RUN_CAUSE" "$RESULT_FILE")"
  if [ "$PASS" = "true" ]; then
    quartet_notify --class "$RUN_CLASS" --episode "$RUN_EPISODE" \
      "$PROJECT_NAME $DISPLAY_TITLE ($MODE)" "$SUMMARY" || true
  else
    quartet_notify --class "$RUN_CLASS" --episode "$RUN_EPISODE" \
      "$PROJECT_NAME $DISPLAY_TITLE FAILED ($MODE)" "$SUMMARY" || true
  fi
  # A nonzero claude exit with a usable result is a PARTIAL run — never ok.
  [ "$JOB_STATUS" = "ok" ] && [ "$EXIT" -ne 0 ] && JOB_STATUS="partial"

  JOB_DUR=$(( $(date +%s) - JOB_START ))
  if ! outcome_lineage_emit_build_items "$LOG_EVENT" "$SVC" "$RESULT_FILE"; then
    echo "[$SVC] outcome lineage: validated build items unavailable" >>"$LOG_FILE"
  fi
  [ "$ISOLATED" = false ] || build_worktree_told
  agent_finish "$SVC" "$PROJECT_DIR" "$JOB_STATUS" "$JOB_DUR" \
    --episode "$RUN_EPISODE" mode="$MODE" exit_code="$EXIT" tokens="$TOKENS" \
    ${FINISH[@]+"${FINISH[@]}"} \
    >> "$LOG_FILE" 2>&1

  echo "[$SVC] done pass=$PASS exit=$EXIT" >> "$LOG_FILE"
  # The owner has the reason. For a failed unit medic would page again.
  [ -z "${BW_REASON:-}" ] || exit 0
  exit "$EXIT"
fi

# ---------- ticket mode (Phase 11 wiring; DEFAULT OFF) ----------------------
# Opt-in hook: drive the execute-ticket skill on a ratified ticket. Gated
# behind [build] ticket_mode — an unset/false flag is EXACTLY today's
# behavior (no timer uses this mode), so the live fleet is unaffected.
if [ "$MODE" = "ticket" ]; then
  TICKET_MODE="$(jq_from_json "$CFG_JSON" -r '.build.ticket_mode // false')"
  if [ "$TICKET_MODE" != "true" ]; then
    echo "ticket_mode disabled ([build].ticket_mode is not true) — --mode ticket is a no-op" >&2
    exit 2
  fi
  [ -z "$TICKET_FILE" ] && { echo "--ticket-file required for ticket mode" >&2; exit 2; }
  [ -f "$TICKET_FILE" ] || { echo "ticket file not found: $TICKET_FILE" >&2; exit 2; }

  RUN_MODEL=(spawn_model)
  TICKET_REL="" MODEL_RESULT=""
  if [ "$ISOLATED" = true ]; then
    TICKET_REL="$(cd "$(dirname "$TICKET_FILE")" && pwd -P)/$(basename "$TICKET_FILE")"
    TICKET_REL="${TICKET_REL#"$(cd "$PROJECT_DIR" && pwd -P)/"}"
    [ "${TICKET_REL#/}" = "$TICKET_REL" ] || { echo "--ticket-file must be inside the project: $TICKET_FILE" >&2; exit 2; }
    TICKET_TITLE="$(sed -n 's/^##* *//p' "$TICKET_FILE" | head -n 1)"
    TICKET_TITLE="${TICKET_TITLE:-$(basename "$TICKET_REL" .md)}"
    RUN_MODEL=(build_worktree_run "$(basename "$TICKET_REL" .md)" "$TICKET_REL" "$TICKET_TITLE"
      "Ticket \`$TICKET_REL\`. Its Definition of Done is the list to check.")
  fi

  TICKET_ID=""
  TICKET_LINEAGE=()
  if outcome_lineage_enabled; then
    TICKET_ID="$(outcome_lineage_ticket_id "$PROJECT_DIR" "$TICKET_FILE")" || {
      echo "ticket lineage requires a ticket inside the project" >&2
      exit 2
    }
    if [ -n "$UPSTREAM_WORK_ID" ]; then
      [ "${#UPSTREAM_WORK_ID}" -le 256 ] &&
        [[ "$UPSTREAM_WORK_ID" =~ ^[A-Za-z0-9._:@-]+$ ]] || {
        echo "--upstream-work-id must be an opaque identifier" >&2
        exit 2
      }
      TICKET_LINEAGE+=("upstream_work_id=$UPSTREAM_WORK_ID")
    fi
    TICKET_LINEAGE+=("ticket_id=$TICKET_ID")
  fi

  WALL_CLOCK="$(jq_from_json "$CFG_JSON" -r '.build.wall_clock_sec // 3600')"
  LOG_FILE="$RESULT_DIR/$SVC-ticket-last-run.log"
  JOB_START="$(date +%s)"
  echo "[$SVC] $(now_iso) start mode=ticket ticket=$TICKET_FILE" > "$LOG_FILE"
  [ -x "$LOG_EVENT" ] && "$LOG_EVENT" "$SVC" job.start \
    mode="ticket" project="$PROJECT_NAME" \
    ${TICKET_LINEAGE[@]+"${TICKET_LINEAGE[@]}"} || true

  # Headless: the execute-ticket skill is symlinked into
  # <project>/.claude/skills at install, so a cwd-at-project `claude -p`
  # auto-discovers it. Same wall-clock/budget contract as live mode.
  MODEL="${BUILD_MODEL:-sonnet}"
  HARNESS="${BUILD_HARNESS:-claude}"
  PROVIDER="${BUILD_PROVIDER:-}"
  PROMPT="Use the execute-ticket skill to build the ticket at ${TICKET_REL:-$TICKET_FILE} to completion. It is a ratified ticket; build it phase-by-phase and verify each phase on the real system per the project's gate file (.agents/gates.md)."

  cd "$PROJECT_DIR"
  "${RUN_MODEL[@]}" --harness "$HARNESS" --model "$MODEL" --provider "$PROVIDER" \
    --prompt "$PROMPT" --log "$LOG_FILE" --timeout "$WALL_CLOCK" \
    --skip-perms --json
  CLAUDE_OUT="$SPAWN_RAW"; EXIT="$SPAWN_RC"; TOKENS="$SPAWN_TOKENS"
  echo "[$SVC] execute-ticket exit=$EXIT" >> "$LOG_FILE"
  jq -r '.result // empty' <<<"$CLAUDE_OUT" >> "$LOG_FILE" 2>/dev/null || true

  if [ "$ISOLATED" = true ]; then
    case "$BW_OUTCOME" in opened) EXIT=0 ;; timed_out) EXIT=124 ;; *) EXIT=1 ;; esac
    quartet_notify --class "$BW_CLASS" \
      --episode "$(agent_episode "$PROJECT_NAME" "$ROLE" ticket "$TICKET_REL $BW_NEWS" "")" \
      "$PROJECT_NAME $DISPLAY_TITLE$([ "$EXIT" = 0 ] || echo " FAILED") (ticket)" \
      "$TICKET_TITLE: $BW_NEWS" || true
  fi

  JOB_DUR=$(( $(date +%s) - JOB_START ))
  JOB_STATUS=$([ "$EXIT" = "0" ] && echo "ok" || echo "fail")
  RESULT_LINEAGE=(${TICKET_LINEAGE[@]+"${TICKET_LINEAGE[@]}"})
  if outcome_lineage_enabled; then
    BUILD_COMMIT_SHA="$(git rev-parse HEAD 2>/dev/null || true)"
    [ "$ISOLATED" = false ] || BUILD_COMMIT_SHA="$BW_HEAD"
    if [[ "$BUILD_COMMIT_SHA" =~ ^[0-9a-f]{40}$ ]]; then
      RESULT_LINEAGE+=("commit_sha=$BUILD_COMMIT_SHA")
    fi
    "$LOG_EVENT" "$SVC" build.ticket.outcome work_id="$TICKET_ID" \
      outcome="$JOB_STATUS" \
      ${RESULT_LINEAGE[@]+"${RESULT_LINEAGE[@]}"} || true
  fi
  [ -x "$LOG_EVENT" ] && "$LOG_EVENT" "$SVC" job.end \
    mode="ticket" status="$JOB_STATUS" duration_s="$JOB_DUR" exit_code="$EXIT" \
    tokens="$TOKENS" project="$PROJECT_NAME" ${BW_FIELDS[@]+"${BW_FIELDS[@]}"} \
    ${RESULT_LINEAGE[@]+"${RESULT_LINEAGE[@]}"} || true
  exit "$EXIT"
fi

# ---------- incident mode: RETIRED (D-L15) ----------------------------------
# The medic→build incident side-door is gone. Incident repair now routes
# through the design loop: medic writes an incident-repair proposal that the
# owner stamps in the dispatch, then mentat→helldiver build it. This path
# emits NOTHING and exits non-zero so any stale caller fails loudly.
if [ "$MODE" = "incident" ]; then
  echo "build --mode incident is retired (D-L15); incident repair now routes through the design loop (mentat→helldiver)" >&2
  exit 3
fi

echo "unknown mode: $MODE" >&2; exit 2
