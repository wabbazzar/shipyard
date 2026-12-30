#!/bin/bash
# agents/release/runner.sh — generic release wrapper.
#
# Usage:
#   runner.sh --project DIR --mode {hook|daily}
#   runner.sh --project DIR --mode post-merge --merge-sha SHA
#   runner.sh --project DIR --check-config   # print effective gates, read-only
#
# Reads <project>/.agents/config.toml. Prompt = agents/release/role.md
# + <project>/.agents/release.md + RUN CONTEXT block. Writes result to
# <project>/tmp/<svc>-result.json. Trailer via
# agents/lib/post-run.sh emits job.end and (on fail) escalates to medic.
#
# post-merge mode is deterministic — runs the project's test_cmd +
# typecheck against the current checkout, no Claude invocation. Used
# by medic post-build-merge to validate before retrigger.

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
QUARTET_DIR="${QUARTET_DIR:-$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)}"
export QUARTET_DIR   # the gate file's commands use it
LOG_EVENT="$QUARTET_DIR/agents/lib/log_event.sh"

export QUARTET_SOURCE="${QUARTET_SOURCE:-system}"

# ---------- argv ------------------------------------------------------------
PROJECT_DIR=""
MODE=""
MERGE_SHA=""
CHECK_CONFIG=0
while [ $# -gt 0 ]; do
  case "$1" in
    --project)      PROJECT_DIR="$2"; shift 2 ;;
    --mode)         MODE="$2"; shift 2 ;;
    --merge-sha)    MERGE_SHA="$2"; shift 2 ;;
    --check-config) CHECK_CONFIG=1; shift ;;
    -h|--help)      sed -n '2,16p' "$0"; exit 0 ;;
    *)              echo "unknown arg: $1" >&2; exit 2 ;;
  esac
done
[ -z "$PROJECT_DIR" ] && { echo "--project required" >&2; exit 2; }
[ -d "$PROJECT_DIR" ] || { echo "project dir missing: $PROJECT_DIR" >&2; exit 2; }
if [ "$CHECK_CONFIG" -eq 0 ]; then
  [ -z "$MODE" ] && { echo "--mode required" >&2; exit 2; }
  case "$MODE" in hook|daily|post-merge) ;; *) echo "bad --mode: $MODE" >&2; exit 2 ;; esac
fi

CONFIG_FILE="$PROJECT_DIR/.agents/config.toml"
ROLE_FILE="$SCRIPT_DIR/role.md"
PROJECT_PROMPT="$PROJECT_DIR/.agents/release.md"
[ -f "$CONFIG_FILE" ]    || { echo "config not found: $CONFIG_FILE" >&2; exit 2; }
if [ "$CHECK_CONFIG" -eq 0 ]; then
  [ -f "$ROLE_FILE" ]      || { echo "role.md not found: $ROLE_FILE" >&2; exit 2; }
  [ -f "$PROJECT_PROMPT" ] || { echo "project release.md not found: $PROJECT_DIR/.agents/" >&2; exit 2; }
fi

# shellcheck disable=SC1091
source "$QUARTET_DIR/agents/lib/load-config.sh"
# shellcheck disable=SC1091
source "$QUARTET_DIR/agents/lib/post-run.sh"
# shellcheck disable=SC1091
source "$QUARTET_DIR/agents/lib/spawn.sh"
# shellcheck disable=SC1091
source "$QUARTET_DIR/agents/lib/release-verdict.sh"
CFG_JSON="$(load_config_json "$CONFIG_FILE")" || \
  { echo "failed to parse $CONFIG_FILE" >&2; exit 2; }

PROJECT_NAME="$(jq_from_json "$CFG_JSON" -r '.project_name')"

# Canonical role identity + resolved display name (svc string). Legacy
# configs (no [names] block) resolve the display to the role id "release";
# stay exactly as they are today.
ROLE="release"
export QUARTET_ROLE="$ROLE"
# shellcheck disable=SC1091
source "$QUARTET_DIR/agents/lib/naming.sh"
ROLE_DISPLAY="$(role_display "$ROLE" "$CFG_JSON")"
DISPLAY_TITLE="$(display_title "$ROLE_DISPLAY")"
SVC="$PROJECT_NAME-$ROLE_DISPLAY"

RESULT_DIR_REL="$(jq_from_json "$CFG_JSON" -r '.paths.result_dir // "tmp"')"
TEST_CMD="$(jq_from_json "$CFG_JSON" -r '.release.test_cmd // "npx vitest run"')"
TYPECHECK_CMD="$(jq_from_json "$CFG_JSON" -r '.release.typecheck // "npx tsc --noEmit"')"
BUDGET_TOKENS="$(jq_from_json "$CFG_JSON" -r '.release.budget_tokens_daily // 1000000')"
[[ "$BUDGET_TOKENS" =~ ^[0-9]+$ ]] || BUDGET_TOKENS=1000000
WALL_CLOCK="$(jq_from_json "$CFG_JSON" -r '.release.wall_clock_sec // 3600')"
[[ "$WALL_CLOCK" =~ ^[0-9]+$ ]] && [ "$WALL_CLOCK" -gt 0 ] || WALL_CLOCK=3600

# ---------- hook wall clock -------------------------------------------------
# hook mode is SYNCHRONOUS: a session (or a git hook) shells out to the runner
# and BLOCKS on the verdict. A cap sized for the nightly timer strands a human
# instead of guarding a robot, and `wall_clock_sec` only ever wrapped the model
# spawn — the runner-owned blocking gate and verify_gate then spent their own
# time on top of it (aurora ticket 059, 2026-08-25: a hook sat 15+ minutes on
# `run-in-progress` until the operator killed the release agent to get moving).
#
# So hooks get their own, much shorter budget, and it is a DEADLINE for the
# whole run: model spawn, blocking gate, and verify_gate re-runs all draw from
# the same remaining seconds (see stage_budget). daily/post-merge are untouched.
#
# Precedence: an explicit hook_wall_clock_sec always wins — raise it if you
# genuinely want a long hook. Otherwise the default applies, except that an
# already-tighter wall_clock_sec is never loosened by it.
HOOK_WALL_CLOCK_DEFAULT="${RELEASE_HOOK_WALL_CLOCK_DEFAULT:-600}"
HOOK_WALL_CLOCK="$(jq_from_json "$CFG_JSON" -r '.release.hook_wall_clock_sec // empty')"
if ! [[ "$HOOK_WALL_CLOCK" =~ ^[0-9]+$ ]] || [ "$HOOK_WALL_CLOCK" -le 0 ]; then
  HOOK_WALL_CLOCK="$HOOK_WALL_CLOCK_DEFAULT"
  [ "$WALL_CLOCK" -lt "$HOOK_WALL_CLOCK" ] && HOOK_WALL_CLOCK="$WALL_CLOCK"
fi

# ---------- optional runner-owned blocking gate -----------------------------
# Validate the complete opt-in table before job.start, model invocation, or
# result-file creation. Unset remains byte-for-byte the legacy path.
BLOCKING_GATE_CONFIGURED=0
BLOCKING_GATE_JSON="null"
if jq_from_json "$CFG_JSON" -e \
     '.release | type == "object" and has("blocking_gate")' \
     >/dev/null 2>&1; then
  BLOCKING_GATE_CONFIGURED=1
  BLOCKING_GATE_JSON="$(jq_from_json "$CFG_JSON" -c '.release.blocking_gate')"
  if ! jq -e '
    type == "object"
    and keys - ["warn_at"] == ["command", "modes", "result_key", "timeout_sec"]
    and ((has("warn_at") | not) or (.warn_at | type == "number" and . >= 0 and . <= 1))
    and (.command | type == "string")
    and (.command | test("[^[:space:]]"))
    and (.result_key | type == "string")
    and (.result_key | test("[^[:space:]]"))
    and (.timeout_sec | type == "number")
    and (.timeout_sec | . > 0 and floor == .)
    and (.modes | type == "array")
    and (.modes | length > 0)
    and all(.modes[]; type == "string" and (. == "hook" or . == "daily"))
  ' <<<"$BLOCKING_GATE_JSON" >/dev/null 2>&1; then
    echo "invalid [release.blocking_gate]: require exactly command, timeout_sec, modes, result_key, and optionally warn_at (0 to 1)" >&2
    exit 2
  fi
fi

# A host can inspect all releases and constrain only explicitly named ones.
CPU_JSON=null
if [ -f "$HOME/.config/shipyard/release-cpu.toml" ]; then
  source "$QUARTET_DIR/agents/lib/toml-python.sh"
  cpu_python="$(toml_python_bin)" || exit 2
  cpu_args=("$PROJECT_NAME")
  if [ "$CHECK_CONFIG" -eq 0 ]; then cpu_args+=("$$"); fi
  CPU_JSON="$(exec "$cpu_python" "$QUARTET_DIR/agents/lib/release-cpu.py" "${cpu_args[@]}")" || exit 2
fi

# ---------- --check-config: print effective gates, then stop ----------------
# STRICTLY read-only: no result files, no events, no claude, no network.
if [ "$CHECK_CONFIG" -eq 1 ]; then
  # shellcheck disable=SC1091
  source "$QUARTET_DIR/agents/lib/detect-trunk.sh"
  TRUNK_BRANCH="$(detect_trunk "$CFG_JSON" "$PROJECT_DIR")" || exit 2
  jq -n \
    --argjson cpu "$CPU_JSON" \
    --arg agent "$ROLE" \
    --arg role "$ROLE" \
    --arg display "$ROLE_DISPLAY" \
    --arg dir "$PROJECT_DIR" \
    --arg trunk "$TRUNK_BRANCH" \
    --arg test_cmd "$TEST_CMD" \
    --arg typecheck "$TYPECHECK_CMD" \
    --argjson wall "$WALL_CLOCK" \
    --argjson hookwall "$HOOK_WALL_CLOCK" \
    --argjson cfg "$CFG_JSON" \
    '{agent:$agent, role:$role, display:$display,
      project:$cfg.project_name, project_dir:$dir, trunk:$trunk,
      can_merge:($cfg.medic.can_merge // false),
      allow_no_ci:($cfg.build.allow_no_ci // false),
      test_cmd:$test_cmd, typecheck:$typecheck,
      blocking_gate:($cfg.release.blocking_gate // null),
      budgets:{budget_tokens_daily:($cfg.release.budget_tokens_daily // 1000000),
               wall_clock_sec:$wall, hook_wall_clock_sec:$hookwall}}
    + (if $cpu then {cpu:$cpu} else {} end)
    + (if $cfg.release.llm_eval_result then {llm_eval_result:$cfg.release.llm_eval_result} else {} end)'
  exit 0
fi

crew_policy_apply "$ROLE" "$CFG_JSON"
outcome_lineage_start_run "$CFG_JSON" || {
  echo "failed to initialize outcome lineage" >&2
  exit 2
}

RESULT_DIR="$PROJECT_DIR/$RESULT_DIR_REL"
mkdir -p "$RESULT_DIR"
RESULT_FILE="$RESULT_DIR/$SVC-result.json"
LOG_FILE="$RESULT_DIR/$SVC-last-run.log"
WORK_RESULT_FILE="$RESULT_FILE"
BLOCKING_GATE_ACTIVE=0
if [ "$BLOCKING_GATE_CONFIGURED" -eq 1 ] && \
   jq -e --arg mode "$MODE" '.modes | index($mode) != null' \
     <<<"$BLOCKING_GATE_JSON" >/dev/null 2>&1; then
  BLOCKING_GATE_ACTIVE=1
  # Same directory/filesystem as RESULT_FILE. The suffix remains recognizable
  # to existing harness stubs that locate "*-release-result.json" in prompts.
  WORK_RESULT_FILE="$RESULT_DIR/.$SVC-stage-$$-release-result.json"
  trap 'rm -f -- "$WORK_RESULT_FILE"; report_only_check' EXIT
fi

now_iso() { date -u +%Y-%m-%dT%H:%M:%SZ; }
JOB_START="$(date +%s)"
cd "$PROJECT_DIR"

# ---------- hook deadline ---------------------------------------------------
# In hook mode every bounded stage draws from ONE budget that started ticking
# at JOB_START, so the caller's total wait is HOOK_WALL_CLOCK no matter how the
# work is distributed between the model, the blocking gate, and verify_gate.
# HOOK_DEADLINE stays 0 in daily/post-merge, which makes stage_budget a no-op
# and keeps those paths byte-for-byte what they are today.
HOOK_DEADLINE=0
HOOK_DEADLINE_HIT=0
if [ "$MODE" = "hook" ]; then
  HOOK_DEADLINE=$(( JOB_START + HOOK_WALL_CLOCK ))
fi

# stage_budget [fallback] — seconds this stage may run.
#   hook mode : seconds left on the deadline, never more than <fallback>.
#               0 means the budget is spent and the stage must be skipped.
#   otherwise : <fallback>, unchanged.
stage_budget() {
  local fallback="${1:-}" left
  if [ "$HOOK_DEADLINE" -eq 0 ]; then printf '%s\n' "$fallback"; return 0; fi
  left=$(( HOOK_DEADLINE - $(date +%s) ))
  [ "$left" -lt 0 ] && left=0
  if [ -n "$fallback" ] && [ "$fallback" -lt "$left" ]; then left="$fallback"; fi
  printf '%s\n' "$left"
}

# hook_deadline_trip <stage> — record that the cap ended the run. Idempotent:
# only the FIRST stage to run out is reported, since everything after it is a
# consequence, not a separate incident.
hook_deadline_trip() {
  local stage="$1"
  [ "$HOOK_DEADLINE_HIT" -eq 1 ] && return 0
  HOOK_DEADLINE_HIT=1
  echo "[$SVC] hook wall-clock cap ${HOOK_WALL_CLOCK}s reached during $stage" >> "$LOG_FILE"
  [ -x "$LOG_EVENT" ] && "$LOG_EVENT" "$SVC" release.hook.timeout \
    mode="$MODE" stage="$stage" cap_sec="$HOOK_WALL_CLOCK" || true
}

# Capture the caller-visible checkout state before the model can touch it.
# Only byte-for-byte unchanged, pre-existing dirt can later be classified as
# hygiene rather than a release failure.
INITIAL_WORKTREE_STATUS="$(git status --porcelain 2>/dev/null || true)"
if [ -n "$INITIAL_WORKTREE_STATUS" ]; then
  INITIAL_WORKTREE_DIRTY=true
else
  INITIAL_WORKTREE_DIRTY=false
fi

[ -x "$LOG_EVENT" ] && "$LOG_EVENT" "$SVC" job.start \
  mode="$MODE" project="$PROJECT_NAME" || true

if [ "$CPU_JSON" != null ] && [ -x "$LOG_EVENT" ]; then
  "$LOG_EVENT" "$SVC" release.cpu mode="$MODE" \
    "available_cpus=$(jq -r .available_cpus <<<"$CPU_JSON")" \
    "effective_cpus=$(jq -r .effective_cpus <<<"$CPU_JSON")" \
    "max_cpus=$(jq -r .max_cpus <<<"$CPU_JSON")" \
    "pressure_some_avg60=$(jq -r .pressure_some_avg60 <<<"$CPU_JSON")" \
    "action=$(jq -r .action <<<"$CPU_JSON")" || true
fi

# ---------- post-merge: deterministic, no Claude ----------------------------
if [ "$MODE" = "post-merge" ]; then
  PM_LOG="$RESULT_DIR/$SVC-post-merge.log"
  echo "[$SVC] post-merge $(now_iso) merge_sha=$MERGE_SHA" > "$PM_LOG"
  HEAD_SHA="$(git rev-parse HEAD 2>/dev/null || echo unknown)"
  if [ -n "$MERGE_SHA" ] && [ "$HEAD_SHA" != "$MERGE_SHA" ] \
     && [ "${HEAD_SHA:0:${#MERGE_SHA}}" != "$MERGE_SHA" ]; then
    echo "[$SVC] WARN: HEAD ($HEAD_SHA) != merge_sha ($MERGE_SHA)" >> "$PM_LOG"
  fi

  PM_STATUS="ok"; PM_REASON=""
  set +e
  echo "[$SVC] $TYPECHECK_CMD" >> "$PM_LOG"
  eval "$TYPECHECK_CMD" >> "$PM_LOG" 2>&1
  TC_RC=$?
  echo "[$SVC] $TEST_CMD" >> "$PM_LOG"
  eval "$TEST_CMD" >> "$PM_LOG" 2>&1
  TS_RC=$?
  set -e
  [ "$TC_RC" != "0" ] && { PM_STATUS="fail"; PM_REASON="tsc_failed"; }
  [ "$TS_RC" != "0" ] && { PM_STATUS="fail"; PM_REASON="${PM_REASON:+$PM_REASON,}vitest_failed"; }

  PM_DUR=$(( $(date +%s) - JOB_START ))
  # Direct log_event — do NOT use agent_finish here (medic invoked us;
  # escalating back to medic would loop on a different surface).
  [ -x "$LOG_EVENT" ] && "$LOG_EVENT" "$SVC" job.end \
    mode="post-merge" status="$PM_STATUS" duration_s="$PM_DUR" \
    merge_sha="$MERGE_SHA" reason="${PM_REASON:-none}" || true

  [ "$PM_STATUS" = "ok" ] && exit 0 || exit 1
fi

# ---------- hook | daily: invoke Claude -------------------------------------
echo "[$SVC] $(now_iso) start mode=$MODE" > "$LOG_FILE"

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
  [ -x "$LOG_EVENT" ] && "$LOG_EVENT" "$SVC" release.skipped \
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

MODEL="${RELEASE_MODEL:-sonnet}"
HARNESS="${RELEASE_HARNESS:-claude}"
PROVIDER="${RELEASE_PROVIDER:-}"

# The budget the model is held to, handed to it in RUN CONTEXT so it can scope
# its checks to fit instead of being killed mid-suite with no verdict at all
# (agents/release/role.md § "Your time budget").
if [ "$MODE" = "hook" ]; then
  RUN_BUDGET_SEC="$(stage_budget "$WALL_CLOCK")"
else
  RUN_BUDGET_SEC="$WALL_CLOCK"
fi

RUNNER_OWNED_GATE="null"
if [ "$BLOCKING_GATE_ACTIVE" -eq 1 ]; then
  RUNNER_OWNED_GATE="$(jq -c '. + {
    runner_owned: true,
    instruction: "Do not run this command; the release runner executes it synchronously after your result."
  }' <<<"$BLOCKING_GATE_JSON")"
fi

if [ "$BLOCKING_GATE_ACTIVE" -eq 1 ]; then
  RUN_CONTEXT="$(jq -n \
    --arg mode "$MODE" \
    --arg name "$PROJECT_NAME" \
    --arg dir "$PROJECT_DIR" \
    --arg ts "$(now_iso)" \
    --arg result_file "$WORK_RESULT_FILE" \
    --argjson initial_worktree_dirty "$INITIAL_WORKTREE_DIRTY" \
    --arg initial_worktree_status "$INITIAL_WORKTREE_STATUS" \
    --argjson runner_owned_gate "$RUNNER_OWNED_GATE" \
    --argjson budget_sec "$RUN_BUDGET_SEC" \
    --argjson cfg "$CFG_JSON" \
    '{mode:$mode, project_name:$name, project_dir:$dir, timestamp:$ts,
      result_file:$result_file, wall_clock_budget_sec:$budget_sec,
      initial_worktree:{dirty:$initial_worktree_dirty,status:$initial_worktree_status},
      runner_owned_gate:$runner_owned_gate, config:$cfg}')"
else
  # Keep the same initial-worktree evidence available when the blocking-gate
  # capability is absent or does not match this mode.
  RUN_CONTEXT="$(jq -n \
    --arg mode "$MODE" \
    --arg name "$PROJECT_NAME" \
    --arg dir "$PROJECT_DIR" \
    --arg ts "$(now_iso)" \
    --arg result_file "$RESULT_FILE" \
    --argjson initial_worktree_dirty "$INITIAL_WORKTREE_DIRTY" \
    --arg initial_worktree_status "$INITIAL_WORKTREE_STATUS" \
    --argjson budget_sec "$RUN_BUDGET_SEC" \
    --argjson cfg "$CFG_JSON" \
    '{mode:$mode, project_name:$name, project_dir:$dir, timestamp:$ts,
      result_file:$result_file, wall_clock_budget_sec:$budget_sec,
      initial_worktree:{dirty:$initial_worktree_dirty,status:$initial_worktree_status},
      config:$cfg}')"
fi

if [ "$CPU_JSON" != null ]; then
  RUN_CONTEXT="$(jq_from_json "$RUN_CONTEXT" --argjson cpu "$CPU_JSON" '. + {cpu:$cpu,
    cpu_review:"Check test worker limits and overlapping jobs against the CPU budget. Report risks separately from measured contention. Preserve required checks and stricter limits."}')" || exit 2
fi

# [release] llm_eval_result (unset = no LLM eval): daily runs check that file.
LLM_EVAL_RESULT=""
[ "$MODE" != "daily" ] || LLM_EVAL_RESULT="$(jq_from_json "$CFG_JSON" -r '.release.llm_eval_result // empty')"

PROMPT="$(cat "$ROLE_FILE" ${LLM_EVAL_RESULT:+"$SCRIPT_DIR/llm-eval.md"})

---

$(cat "$PROJECT_PROMPT")

---

RUN CONTEXT (write your result to $WORK_RESULT_FILE — JSON only, no prose):

$RUN_CONTEXT"

# [release] stall_retries (default 0 = today's behavior exactly): a transient
# mid-stream stall shows up as the model producing NO result.json. When set,
# retry the spawn — bounded, short backoff — before letting the job fail, so a
# one-off network stall self-heals in-process instead of triggering a medic
# retry storm (proposal shipyard:3b5a75e8). A run that WROTE a verdict (pass
# OR fail) is a real result and is NEVER retried; only a no-result stall is.
STALL_RETRIES="$(jq_from_json "$CFG_JSON" -r '.release.stall_retries // 0')"
[[ "$STALL_RETRIES" =~ ^[0-9]+$ ]] || STALL_RETRIES=0
[ "$STALL_RETRIES" -gt 3 ] && STALL_RETRIES=3   # runaway guard

_stall_attempt=0
while : ; do
  : > "$WORK_RESULT_FILE"

  # timeout replaces the retired per-invocation dollar ceiling as the runaway
  # guard; the json envelope gives real token usage for the daily gate.
  spawn_model --harness "$HARNESS" --model "$MODEL" --provider "$PROVIDER" \
    --prompt "$PROMPT" --log "$LOG_FILE" --timeout "$(stage_budget "$WALL_CLOCK")" \
    --skip-perms --json
  CLAUDE_OUT="$SPAWN_RAW"; EXIT="$SPAWN_RC"; TOKENS="$SPAWN_TOKENS"
  # 124 = `timeout(1)` killed it. In hook mode that IS the cap firing.
  if [ "$MODE" = "hook" ] && { [ "$EXIT" -eq 124 ] || [ "$(stage_budget "")" -le 0 ]; }; then
    hook_deadline_trip model
  fi
  # Keep the operator debug trail the text mode used to provide.
  jq -r '.result // empty' <<<"$CLAUDE_OUT" >> "$LOG_FILE" 2>/dev/null || true

  # Break on a written verdict (real result), once retries are exhausted, or as
  # soon as the hook budget is gone — retrying a stall past the deadline just
  # makes the caller wait longer for a verdict that can no longer arrive.
  if [ -s "$WORK_RESULT_FILE" ] || [ "$_stall_attempt" -ge "$STALL_RETRIES" ] \
     || [ "$HOOK_DEADLINE_HIT" -eq 1 ]; then
    break
  fi
  _stall_attempt=$(( _stall_attempt + 1 ))
  echo "[$SVC] model stalled (no result.json); retry $_stall_attempt/$STALL_RETRIES" >> "$LOG_FILE"
  [ -x "$LOG_EVENT" ] && "$LOG_EVENT" "$SVC" release.stall.retry \
    mode="$MODE" attempt="$_stall_attempt" max="$STALL_RETRIES" || true
  sleep "${RELEASE_STALL_BACKOFF_SEC:-3}"
done

# If the Claude run died without writing results (budget cut, timeout,
# or the session backgrounded a step and exited — real incident),
# synthesize a valid failure result. Downstream consumers (medic
# post-run, telemetry) feed this file to `jq --argjson`; a 0-byte file
# poisons them because jq exits 0 with empty output on empty input.
#
# Special case (2026-07-28 incident): an account-wide usage cap (weekly/
# 5-hour/daily limit) makes the harness return a synthetic zero-token
# message like "You've hit your weekly limit · resets 1am (...)" instead
# of ever reaching the model — no tool call, no result.json, nonzero
# exit. That is not a code regression; it self-resolves at the stated
# reset time and every project's scheduled agents hit it simultaneously.
# Mark it `incomplete` (like a wall-clock timeout) so release-verdict.sh
# reports "DID NOT FINISH" instead of "FAILED" and medic doesn't escalate
# it as a regression to fix.
RELEASE_FINISH_OPTIONS=()
if [ ! -s "$WORK_RESULT_FILE" ]; then
  USAGE_LIMIT_MSG="$(jq -r '.result // ""' <<<"$CLAUDE_OUT" 2>/dev/null || true)"
  if [ "$HOOK_DEADLINE_HIT" -eq 1 ]; then
    # The cap ended the run before the model reported. Say so plainly: the
    # caller needs "this ran out of time", not a check failure it can't act on.
    jq -n --arg ts "$(now_iso)" --arg mode "$MODE" --argjson cap "$HOOK_WALL_CLOCK" --arg d "$ROLE_DISPLAY" '{
      pass: false, incomplete: true, mode: $mode, timestamp: $ts,
      errors: ["\($d) hook hit its \($cap)s wall-clock cap before reporting a verdict; raise [release] hook_wall_clock_sec or run --mode daily for the long gate"]
    }' > "$WORK_RESULT_FILE"
    echo "[$SVC] hook cap reached before a verdict; marked incomplete, not a failure" >> "$LOG_FILE"
    RELEASE_FINISH_OPTIONS+=(--no-escalate)
  elif grep -qEi "hit your (weekly|5-hour|daily) limit|usage limit (reached|exceeded)" <<<"$USAGE_LIMIT_MSG"; then
    jq -n --arg ts "$(now_iso)" --arg mode "$MODE" --arg msg "$USAGE_LIMIT_MSG" --arg d "$ROLE_DISPLAY" '{
      pass: false, incomplete: true, mode: $mode, timestamp: $ts,
      errors: ["\($d) claude run hit an account usage cap, not a code issue: \($msg)"]
    }' > "$WORK_RESULT_FILE"
    echo "[$SVC] claude run hit account usage cap ($USAGE_LIMIT_MSG); marked incomplete, not a failure" >> "$LOG_FILE"
    RELEASE_FINISH_OPTIONS+=(--no-escalate)
  else
    jq -n --arg ts "$(now_iso)" --arg mode "$MODE" --argjson exit "$EXIT" --arg d "$ROLE_DISPLAY" '{
      pass: false, mode: $mode, timestamp: $ts,
      errors: ["\($d) claude run exited (\($exit)) without writing result.json"]
    }' > "$WORK_RESULT_FILE"
    echo "[$SVC] claude run wrote no result.json; synthesized failure result" >> "$LOG_FILE"
  fi
fi

# The model result stays private until this foreground command has exited and
# its status has been reconciled. A model-written claim for this key is ignored.
FINAL_EXIT="$EXIT"
GATE_FAILURE=""
GATE_EVENT_FIELDS=()
if [ "$BLOCKING_GATE_ACTIVE" -eq 1 ]; then
  BLOCKING_GATE_COMMAND="$(jq -r '.command' <<<"$BLOCKING_GATE_JSON")"
  BLOCKING_GATE_TIMEOUT="$(jq -r '.timeout_sec' <<<"$BLOCKING_GATE_JSON")"
  BLOCKING_GATE_RESULT_KEY="$(jq -r '.result_key' <<<"$BLOCKING_GATE_JSON")"

  if ! jq empty "$WORK_RESULT_FILE" >/dev/null 2>&1; then
    jq -n --arg ts "$(now_iso)" --arg mode "$MODE" '{
      pass:false, mode:$mode, timestamp:$ts,
      errors:["release model wrote invalid result JSON"]
    }' >"$WORK_RESULT_FILE"
  fi

  # In hook mode the gate gets what is LEFT of the deadline, never its own full
  # timeout_sec on top of the time the model already spent. With nothing left,
  # it does not start at all — running it would blow the cap by design.
  BLOCKING_GATE_BUDGET="$(stage_budget "$BLOCKING_GATE_TIMEOUT")"
  BLOCKING_GATE_START="$(date +%s)"
  if [ "$BLOCKING_GATE_BUDGET" -le 0 ]; then
    hook_deadline_trip blocking_gate
    BLOCKING_GATE_EXIT=124
    echo "[$SVC] blocking_gate skipped key=$BLOCKING_GATE_RESULT_KEY (hook budget exhausted)" >>"$LOG_FILE"
  else
    echo "[$SVC] blocking_gate start key=$BLOCKING_GATE_RESULT_KEY timeout_s=$BLOCKING_GATE_BUDGET" >>"$LOG_FILE"
    timeout "$BLOCKING_GATE_BUDGET" bash -o pipefail -c "$BLOCKING_GATE_COMMAND" >>"$LOG_FILE" 2>&1
    BLOCKING_GATE_EXIT=$?
    echo "[$SVC] blocking_gate end key=$BLOCKING_GATE_RESULT_KEY exit=$BLOCKING_GATE_EXIT" >>"$LOG_FILE"
    if [ "$BLOCKING_GATE_EXIT" -eq 124 ] && [ "$MODE" = "hook" ] && [ "$(stage_budget "")" -eq 0 ]; then
      hook_deadline_trip blocking_gate
    fi
  fi
  BLOCKING_GATE_ELAPSED=$(( $(date +%s) - BLOCKING_GATE_START ))
  GATE_EVENT_FIELDS=("elapsed_sec=$BLOCKING_GATE_ELAPSED" "budget_sec=$BLOCKING_GATE_BUDGET")

  # A suite grows slowly, then loses a night to its limit. Say so before that.
  if [ "$BLOCKING_GATE_EXIT" -eq 0 ] && \
     jq -e --argjson took "$BLOCKING_GATE_ELAPSED" --argjson limit "$BLOCKING_GATE_BUDGET" \
       '(.warn_at // 0.8) as $share | $share > 0 and $took >= $share * $limit' \
       <<<"$BLOCKING_GATE_JSON" >/dev/null; then
    _bg_limit="[release.blocking_gate] timeout_sec"
    [ "$BLOCKING_GATE_BUDGET" -ge "$BLOCKING_GATE_TIMEOUT" ] || _bg_limit="[release] hook_wall_clock_sec"
    quartet_notify --class routine \
      --episode "gate-time:$PROJECT_NAME:$BLOCKING_GATE_RESULT_KEY:$(date -u +%Y-%m-%d)" \
      "$SVC (gate time)" \
      "$BLOCKING_GATE_RESULT_KEY passed, but took ${BLOCKING_GATE_ELAPSED}s of its ${BLOCKING_GATE_BUDGET}s limit. Past the limit it fails, so split it or raise $_bg_limit." || true
  fi

  _bg_tmp="$(mktemp "$RESULT_DIR/.$SVC-blocking-gate.XXXXXX")"
  if [ "$BLOCKING_GATE_EXIT" -eq 0 ]; then
    FINAL_WORKTREE_STATUS="$(git status --porcelain 2>/dev/null || true)"
    jq --arg key "$BLOCKING_GATE_RESULT_KEY" \
       --arg initial_worktree "$INITIAL_WORKTREE_STATUS" \
       --arg final_worktree "$FINAL_WORKTREE_STATUS" '
      def runner_pending_error:
        type == "string" and startswith("run-in-progress");
      def hygiene_error:
        type == "string"
        and (ascii_downcase | contains("worktree"))
        and (ascii_downcase | contains("pre-existing"))
        and (ascii_downcase | contains("notify-only"));
      . as $model
      | [($model.errors // [])[] | select(hygiene_error)] as $hygiene
      | (
          $model.pass == false
          and $model.incomplete == true
          and (($model[$key].status // "") == "run-in-progress")
          and (($model.errors // []) | type == "array")
          and (($model.errors // []) | length > 0)
          and all(($model.errors // [])[];
            type == "string" and startswith("run-in-progress"))
        ) as $only_runner_gate_pending
      | (
          $model.pass == false
          and $model.incomplete == true
          and (($model[$key].status // "") == "run-in-progress")
          and ($initial_worktree | length) > 0
          and $final_worktree == $initial_worktree
          and (($model.errors // []) | type == "array")
          and (($model.hygieneNotifications // []) | type == "array")
          and ($hygiene | length) > 0
          and all(($model.errors // [])[];
            runner_pending_error or hygiene_error)
          and (($model.vitest.failed // null) == 0)
          and (($model.pytest.failed // null) == 0)
          and (($model.typecheck.errors // null) == 0)
          and (($model.build.ok // false) == true)
          and (($model.scriptChecks // null) | type == "object")
          and ($model.scriptChecks.worktreeClean == false)
          and all($model.scriptChecks | to_entries[];
            .key == "worktreeClean" or .value == true)
          and (($model.dbIssues // null) | type == "array")
          and (($model.dbIssues | length) == 0)
          and (($model.fixAttempts // null) | type == "array")
          and all($model.fixAttempts[];
            ((.outcome // "") != "failed"))
          and (
            ($model.security // null) == null
            or (
              (($model.security.auditCritical // 0) == 0)
              and (($model.security.headerIssues // []) | length) == 0
              and (($model.security.secretsHits // []) | length) == 0
              and (($model.security.headersOk // true) == true)
            )
          )
        ) as $preexisting_hygiene_only
      | .[$key] = {status:"completed", pass:true, exitCode:0}
      | del(.incomplete)
      | .errors = [(.errors // [])[] |
          select(
            (runner_pending_error | not)
            and (($preexisting_hygiene_only and hygiene_error) | not)
          )]
      | if $preexisting_hygiene_only then
          .hygieneNotifications =
            (((.hygieneNotifications // []) + $hygiene) | unique)
          | .pass = true
        elif $only_runner_gate_pending then
          .pass = true
        else
          .
        end
    ' "$WORK_RESULT_FILE" >"$_bg_tmp"
  else
    gate_status=completed
    GATE_FAILURE="runner-owned blocking gate $BLOCKING_GATE_RESULT_KEY failed (exit $BLOCKING_GATE_EXIT)"
    if [ "$BLOCKING_GATE_BUDGET" -le 0 ]; then
      gate_status=not_run
      GATE_FAILURE="runner-owned blocking gate $BLOCKING_GATE_RESULT_KEY could not start before the hook deadline"
    elif [ "$BLOCKING_GATE_EXIT" -eq 124 ]; then
      gate_status=timed_out
      GATE_FAILURE="runner-owned blocking gate $BLOCKING_GATE_RESULT_KEY timed out (budget ${BLOCKING_GATE_BUDGET}s, exit 124)"
    fi
    GATE_EVENT_FIELDS+=("gate=$BLOCKING_GATE_RESULT_KEY" "gate_status=$gate_status" "gate_budget_sec=$BLOCKING_GATE_BUDGET")
    jq --arg key "$BLOCKING_GATE_RESULT_KEY" \
       --argjson rc "$BLOCKING_GATE_EXIT" --arg error "$GATE_FAILURE" \
       --arg status "$gate_status" --argjson budget "$BLOCKING_GATE_BUDGET" '
      .[$key] = ({status:$status, pass:false, exitCode:$rc}
        + (if $status == "timed_out" then {timeoutSec:$budget} else {} end))
      | .pass = false
      | del(.incomplete)
      | .errors = ([((.errors // [])[]) |
          select((type != "string") or (startswith("run-in-progress") | not))] + [$error])
    ' "$WORK_RESULT_FILE" >"$_bg_tmp"
    FINAL_EXIT="$BLOCKING_GATE_EXIT"
  fi
  mv -f -- "$_bg_tmp" "$WORK_RESULT_FILE"
fi

# ---- LLM eval ---------------------------------------------------------------
# The runner reads the eval's result file itself, after the model and any
# blocking gate, so an eval that was skipped or never ran cannot be reported
# green. Only a skip that is still in date lets the run pass, shown as a skip.
LLM_EVAL_NOTE=""
if [ -n "$LLM_EVAL_RESULT" ]; then
  LLM_EVAL_DAYS="$(jq_from_json "$CFG_JSON" -r '.release.llm_eval_max_age_days // 7')"
  LLM_EVAL_OUT="$(python3 "$QUARTET_DIR/kit/evals/eval-result.py" check "$LLM_EVAL_RESULT" \
    --max-age-days "$LLM_EVAL_DAYS" 2>&1)"
  LLM_EVAL_RC=$?
  echo "$LLM_EVAL_OUT" >> "$LOG_FILE"
  LLM_EVAL_NOTE="LLM eval: ${LLM_EVAL_OUT##*$'\n'}"
  if _le_json="$(jq --argjson rc "$LLM_EVAL_RC" --arg note "$LLM_EVAL_NOTE" '
      .llmEval = {pass: ($rc == 0), exitCode: $rc, message: $note}
      | if $rc == 0 or $rc == 3 then . else
          .pass = false | .errors = (([.errors, $note] | flatten) - [null])
        end' "$WORK_RESULT_FILE" 2>/dev/null)"; then
    printf '%s\n' "$_le_json" > "$WORK_RESULT_FILE"
  fi
fi

# Determine pass/fail from result.json (caller-written).
if [ -s "$WORK_RESULT_FILE" ]; then
  PASS="$(jq -r '.pass // false' "$WORK_RESULT_FILE" 2>/dev/null || echo false)"
else
  PASS="false"
fi

if [ "$PASS" = "true" ]; then JOB_STATUS="ok"; else JOB_STATUS="fail"; fi
# A nonzero claude exit with a usable result is a PARTIAL run — never ok.
[ "$JOB_STATUS" = "ok" ] && [ "$EXIT" -ne 0 ] && JOB_STATUS="partial"

# An unfinished run (wall-clock timeout / SIGKILL, or the caller's
# "run-in-progress" sentinel left as the verdict) is NOT a failed check.
# JOB_STATUS/escalation are deliberately unchanged — only the human alarm and
# the dashboard's dispatch-item minting key off this flag (see release-verdict.sh).
INCOMPLETE=0
if [ "$PASS" != "true" ] && { [ "$HOOK_DEADLINE_HIT" -eq 1 ] || release_incomplete "$EXIT" "$WORK_RESULT_FILE"; }; then
  INCOMPLETE=1
  # Stamp the result so the hub's guardianItems skips minting a false
  # "proctor failed" dispatch item from an unfinished run.
  if [ -s "$WORK_RESULT_FILE" ]; then
    _iv_tmp="$(mktemp "$RESULT_DIR/.$SVC-incomplete.XXXXXX")"
    if jq '. + {incomplete: true}' "$WORK_RESULT_FILE" > "$_iv_tmp" 2>/dev/null; then
      mv "$_iv_tmp" "$WORK_RESULT_FILE"
    else
      rm -f "$_iv_tmp"
    fi
  fi
fi

# ---- false-green guard ([release] verify_gate; unset = today's behavior) ----
# In hook/daily mode the MODEL self-reports its verdict; a careless or
# hallucinating run can write pass:true with check numbers that never ran
# (overseer 2026-07-25: caladan's proctor reported vitest/typecheck JS numbers
# in a pure-Python repo). When verify_gate is set, actually run the project's
# typecheck + test_cmd and OVERRIDE a claimed pass to fail if either really
# fails — so a false green can't reach medic or the dispatch. post-merge already
# runs the gate deterministically, so it is exempt.
VERIFY_GATE="$(jq_from_json "$CFG_JSON" -r '.release.verify_gate // false')"
if [ "$VERIFY_GATE" = "true" ] && [ "$PASS" = "true" ] && [ "$INCOMPLETE" -eq 0 ] && [ "$MODE" != "post-merge" ]; then
  echo "[$SVC] verify_gate: reconciling model pass against the real gate" >> "$LOG_FILE"
  # These re-run the project's REAL suites — on a big repo that is another
  # 20 minutes, and it lands after the model has already spent the clock. In
  # hook mode both draw from what is left of the deadline; with nothing left
  # the reconciliation is skipped and the run is reported unfinished rather
  # than shipping an unreconciled green. daily keeps the unbounded eval.
  VG_SKIPPED=0
  if [ "$HOOK_DEADLINE" -ne 0 ]; then
    VG_BUDGET="$(stage_budget "")"
    if [ "$VG_BUDGET" -le 0 ]; then
      VG_SKIPPED=1; VG_TC=0; VG_TS=0
      hook_deadline_trip verify_gate
      echo "[$SVC] verify_gate skipped (hook budget exhausted); verdict left unreconciled" >> "$LOG_FILE"
    else
      timeout "$VG_BUDGET" bash -o pipefail -c "$TYPECHECK_CMD" >> "$LOG_FILE" 2>&1; VG_TC=$?
      VG_BUDGET="$(stage_budget "")"
      if [ "$VG_BUDGET" -le 0 ]; then
        VG_TS=0; hook_deadline_trip verify_gate
      else
        timeout "$VG_BUDGET" bash -o pipefail -c "$TEST_CMD" >> "$LOG_FILE" 2>&1; VG_TS=$?
      fi
      { [ "$VG_TC" -eq 124 ] || [ "$VG_TS" -eq 124 ]; } && hook_deadline_trip verify_gate
    fi
  else
    eval "$TYPECHECK_CMD" >> "$LOG_FILE" 2>&1; VG_TC=$?
    eval "$TEST_CMD"      >> "$LOG_FILE" 2>&1; VG_TS=$?
  fi
  if [ "$HOOK_DEADLINE_HIT" -eq 1 ]; then
    # Out of time, not a false green: don't call a timeout a failed check.
    INCOMPLETE=1
    _vg_tmp="$(mktemp "$RESULT_DIR/.$SVC-vg-incomplete.XXXXXX")"
    if jq --argjson cap "$HOOK_WALL_CLOCK" \
         '. + {pass:false, incomplete:true,
               errors:((.errors // []) + ["verify_gate could not finish inside the \($cap)s hook cap; verdict unreconciled"])}' \
         "$WORK_RESULT_FILE" > "$_vg_tmp" 2>/dev/null; then mv "$_vg_tmp" "$WORK_RESULT_FILE"; else rm -f "$_vg_tmp"; fi
    PASS="false"; JOB_STATUS="fail"
  elif [ "$VG_SKIPPED" -eq 0 ] && { [ "$VG_TC" -ne 0 ] || [ "$VG_TS" -ne 0 ]; }; then
    echo "[$SVC] FALSE GREEN caught: model reported pass but real gate failed (tsc=$VG_TC test=$VG_TS)" >> "$LOG_FILE"
    PASS="false"; JOB_STATUS="fail"
    _fg_tmp="$(mktemp "$RESULT_DIR/.$SVC-false-green.XXXXXX")"
    if jq --arg e "false-green caught: model reported pass:true but the real gate failed (typecheck rc=$VG_TC, test rc=$VG_TS)" \
         '. + {pass:false, false_green_caught:true, errors:((.errors // []) + [$e])}' \
         "$WORK_RESULT_FILE" > "$_fg_tmp" 2>/dev/null; then mv "$_fg_tmp" "$WORK_RESULT_FILE"; else rm -f "$_fg_tmp"; fi
  fi
fi

# The process status is part of the release verdict consumed by hooks and
# pipeline callers. A harness can finish its one-shot turn successfully while
# writing pass:false (including a run-in-progress sentinel); never let that
# transport success escape as a green runner exit. Preserve every genuine
# nonzero harness or runner-owned-gate code for exact diagnosis.
if [ "$PASS" != "true" ] && [ "$FINAL_EXIT" -eq 0 ]; then
  FINAL_EXIT=1
fi

# Build category tag from the result fields (project-specific structure
# but the field names are stable across release-style runs).
CATEGORY="$(python3 - "$WORK_RESULT_FILE" <<'PY' 2>/dev/null || echo unknown
import json, sys
try:
    d = json.load(open(sys.argv[1]))
except Exception:
    print("unknown"); sys.exit(0)
cats = []
if (d.get("vitest") or {}).get("failed", 0) > 0: cats.append("vitest")
if (d.get("typecheck") or {}).get("errors", 0) > 0: cats.append("tsc")
if d.get("dbIssues"): cats.append("db")
if d.get("tombstoneAnomalies"): cats.append("tombstones")
sec = d.get("security") or {}
if sec.get("auditCritical", 0) > 0 or sec.get("headerIssues") or sec.get("secretsHits"): cats.append("security")
if d.get("errors"): cats.append("error")
print(",".join(cats) or ("ok" if d.get("pass") else "unknown"))
PY
)"

if [ -n "$GATE_FAILURE" ] && [ "$BLOCKING_GATE_EXIT" -eq 124 ]; then
  if [ "$BLOCKING_GATE_BUDGET" -le 0 ]; then
    CATEGORY="hook_timeout,$CATEGORY"
  else
    CATEGORY="gate_timeout,$CATEGORY"
  fi
fi

# A hook that ran out of clock is not a regression for medic to repair — the
# gate never rendered a verdict. Report it, don't escalate it.
if [ "$HOOK_DEADLINE_HIT" -eq 1 ]; then
  case " ${RELEASE_FINISH_OPTIONS[*]-} " in
    *" --no-escalate "*) ;;
    *) RELEASE_FINISH_OPTIONS+=(--no-escalate) ;;
  esac
fi

# Notify the human (Signal) — kept human-readable; the dashboard reads
# from the events stream, not from the notification body.
SUMMARY="$(tail -30 "$LOG_FILE" | grep -A20 -i "RELEASE RESULT" | head -10 || true)"
[ -z "$SUMMARY" ] && SUMMARY="$SVC completed (mode=$MODE, exit=$FINAL_EXIT). See $LOG_FILE."
if [ -n "$GATE_FAILURE" ]; then
  SUMMARY="$GATE_FAILURE. See $LOG_FILE."
fi
HYGIENE_COUNT="$(jq -r '
  if ((.hygieneNotifications // null) | type) == "array"
  then (.hygieneNotifications | length)
  else 0
  end' "$WORK_RESULT_FILE" 2>/dev/null || echo 0)"
[[ "$HYGIENE_COUNT" =~ ^[0-9]+$ ]] || HYGIENE_COUNT=0
if [ "$PASS" = "true" ] && [ "$HYGIENE_COUNT" -gt 0 ]; then
  SUMMARY="$(jq -r '"Release gates passed with pre-existing worktree hygiene advisory:\n"
    + ((.hygieneNotifications // []) | join("\n"))' "$WORK_RESULT_FILE")"
  RUN_CLASS="actionable"; RUN_CAUSE="hygiene"
elif [ "$PASS" = "true" ]; then
  RUN_CLASS="routine"; RUN_CAUSE="pass"
elif [ "$INCOMPLETE" -eq 1 ]; then
  RUN_CLASS="routine"; RUN_CAUSE="incomplete"
else
  RUN_CLASS="actionable"; RUN_CAUSE="gate_failure"
fi
[ -z "$LLM_EVAL_NOTE" ] || SUMMARY="$LLM_EVAL_NOTE"$'\n'"$SUMMARY"
RUN_EPISODE="$(agent_episode "$PROJECT_NAME" "$ROLE" "$MODE" "$RUN_CAUSE" "$WORK_RESULT_FILE")"

# Matching-mode runs publish exactly once, after reconciliation, with a
# same-directory rename. Until this point RESULT_FILE is absent or the previous
# complete verdict byte-for-byte.
if [ "$BLOCKING_GATE_ACTIVE" -eq 1 ]; then
  mv -f -- "$WORK_RESULT_FILE" "$RESULT_FILE"
fi

quartet_notify --class "$RUN_CLASS" --episode "$RUN_EPISODE" \
  "$(release_notify_title "$PROJECT_NAME" "$DISPLAY_TITLE" "$MODE" "$PASS" "$INCOMPLETE")" \
  "$SUMMARY" || true

JOB_DUR=$(( $(date +%s) - JOB_START ))

# Emit job.end + (on fail) escalate to medic, via shared trailer. Medic reports
# what it changes itself, so report this run's own changes before it starts.
report_only_check
agent_finish "$SVC" "$PROJECT_DIR" "$JOB_STATUS" "$JOB_DUR" \
  ${RELEASE_FINISH_OPTIONS[@]+"${RELEASE_FINISH_OPTIONS[@]}"} \
  --episode "$RUN_EPISODE" mode="$MODE" exit_code="$FINAL_EXIT" tokens="$TOKENS" \
  category="$CATEGORY" ${GATE_EVENT_FIELDS[@]+"${GATE_EVENT_FIELDS[@]}"} >> "$LOG_FILE" 2>&1

echo "[$SVC] done pass=$PASS exit=$FINAL_EXIT" >> "$LOG_FILE"
exit "$FINAL_EXIT"
