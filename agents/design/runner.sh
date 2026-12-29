#!/bin/bash
# agents/design/runner.sh — mentat, the design-loop agent (role id `design`).
#
# Nightly, per project: mine existing telemetry, draft <=3 evidence-backed
# proposals via `claude -p`, and record them for the ice dispatch to gate.
# Mentat DRAFTS ONLY — it never writes code, never touches the repo. The
# ONLY file it writes is its own result JSON under the project's tmp/.
#
# Usage:
#   runner.sh --project DIR [--mode design]   # draft proposals (default)
#   runner.sh --project DIR --check-config     # read-only effective config
#   runner.sh --project DIR --collect-only     # print telemetry summary only
#   runner.sh --self-test                      # hermetic self-check, exit 0/1
#
# Prompt = agents/design/role.md + <project>/.agents/gates.md (if present)
# + RUN CONTEXT (the collector summary + config). Result file:
# <project>/tmp/<project>-mentat-result.json, schema:
#   {ts, project, proposals:[{id,type,title,rationale,evidence,
#                             suggested_scope,severity,status:"open",
#                             signal_ids:[<source signal ids, e.g. fyi ids>],
#                             approval_action, explain}]}
# approval_action is the model's one sentence on what approving builds.
# explain is the plain-language explanation for the owner; it is written only
# under `[explain] required = true` (agents/lib/explain-guide.md) and only
# stored once agents/lib/explain.py accepts it.
# signal_ids marks which source signals a proposal handled; collectors.sh drops
# those signals next run so mentat never re-proposes already-addressed work.
# id = mentat:<project>:<8 hex of sha256(ts+title)>.
#
# Gates, in order, before any model spend:
#   * budget   — sum today's design.* event `tokens` vs
#                [design] budget_tokens_daily (default 1000000). At/over →
#                skip + design.proposal.skipped reason=budget.
#   * open cap — >= [design] max_open_proposals (default 1) UNDECIDED
#                proposals already open (in the result file, not yet in
#                <project>/data/decisions.jsonl) → skip drafting +
#                design.proposal.skipped reason=open_cap.
# Each NEW proposal emits one design.proposal.opened event. A proposal that
# restates one already on file ([design] proposal_similarity, default 0.5)
# emits design.proposal.deduped instead and is not written.

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
QUARTET_DIR="${QUARTET_DIR:-$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)}"
LOG_EVENT="$QUARTET_DIR/agents/lib/log_event.sh"

export QUARTET_SOURCE="${QUARTET_SOURCE:-system}"

# ---------- argv ------------------------------------------------------------
PROJECT_DIR=""
MODE="design"
CHECK_CONFIG=0
COLLECT_ONLY=0
SELF_TEST=0
while [ $# -gt 0 ]; do
  case "$1" in
    --project)      PROJECT_DIR="$2"; shift 2 ;;
    --mode)         MODE="$2"; shift 2 ;;
    --check-config) CHECK_CONFIG=1; shift ;;
    --collect-only) COLLECT_ONLY=1; shift ;;
    --self-test)    SELF_TEST=1; shift ;;
    -h|--help)      sed -n '2,40p' "$0"; exit 0 ;;
    *)              echo "unknown arg: $1" >&2; exit 2 ;;
  esac
done

# ===========================================================================
# --self-test: hermetic. Build a synthetic project with canned telemetry,
# stub `claude` on PATH to return 2 proposals, run design mode via a
# recursive invocation, and assert the result file + events + <=3 cap.
# Exits non-zero on any failure.
# ===========================================================================
if [ "$SELF_TEST" -eq 1 ]; then
  ST_TMP="$(mktemp -d)"
  trap 'rm -rf "$ST_TMP"' EXIT
  fail() { echo "self-test FAIL: $*" >&2; exit 1; }

  # synthetic project
  PROJ="$ST_TMP/proj/mentatself"
  mkdir -p "$PROJ/.agents" "$PROJ/tmp" "$PROJ/data"
  cat >"$PROJ/.agents/config.toml" <<'TOML'
project_name  = "mentatself"
project_owner = "self-test"
branch        = "main"
[paths]
result_dir = "tmp"
[design]
budget_tokens_daily = 1000000
max_open_proposals  = 3
[names]
design = "mentat"
TOML
  # canned telemetry the collectors will read
  ST_EVENTS="$ST_TMP/events"; mkdir -p "$ST_EVENTS"
  TODAY="$(date -u +%Y-%m-%d)"
  printf '%s\n' \
    '{"ts":"'"$TODAY"'T01:00:00Z","svc":"mentatself-release","event":"job.end","status":"fail","role":"release"}' \
    '{"ts":"'"$TODAY"'T02:00:00Z","svc":"mentatself-medic","event":"medic.incident.opened","role":"medic"}' \
    >"$ST_EVENTS/$TODAY.jsonl"
  printf '%s\n' '{"ts":"'"$TODAY"'T00:00:00Z","id":"fyi_1","text":"please add CSV export"}' \
    >"$PROJ/data/fyi-requests.jsonl"

  # source-5 window fixtures: one stale (40 days old, outside the 7-day
  # default window), one fresh (just written). Only the fresh one should
  # ever show up in collect_signals()'s sources.medic_incidents.
  echo '{"incident_id":"stale1","detected_at":"2026-01-01T00:00:00Z","reason":"old"}' \
    >"$PROJ/tmp/medic-incident-stale.json"
  python3 - "$PROJ/tmp/medic-incident-stale.json" <<'PY' \
    || fail "could not set stale incident mtime"
from datetime import datetime, timedelta, timezone
import os
import sys

timestamp = (datetime.now(timezone.utc) - timedelta(days=40)).timestamp()
os.utime(sys.argv[1], (timestamp, timestamp))
PY
  echo '{"incident_id":"fresh1","detected_at":"'"$TODAY"'T00:00:00Z","reason":"new"}' \
    >"$PROJ/tmp/medic-incident-fresh.json"

  COLLECT_JSON="$(QUARTET_DIR="$QUARTET_DIR" QUARTET_EVENTS_DIR="$ST_EVENTS" \
    bash "${BASH_SOURCE[0]}" --project "$PROJ" --collect-only)" \
    || fail "--collect-only exited non-zero"
  INC_COUNT="$(jq '.sources.medic_incidents.count' <<<"$COLLECT_JSON")"
  [ "$INC_COUNT" = "1" ] || fail "expected 1 in-window incident, got $INC_COUNT"
  jq -e '.sources.medic_incidents.examples | any(.file=="medic-incident-fresh.json")' \
    <<<"$COLLECT_JSON" >/dev/null || fail "fresh incident missing from summary"
  jq -e '.sources.medic_incidents.examples | all(.file!="medic-incident-stale.json")' \
    <<<"$COLLECT_JSON" >/dev/null || fail "stale incident leaked into summary"

  # stub claude on PATH: returns 2 proposals in the --output-format json shape
  ST_BIN="$ST_TMP/bin"; mkdir -p "$ST_BIN"
  cat >"$ST_BIN/claude" <<'STUB'
#!/usr/bin/env bash
cat <<'JSON'
{"type":"result","result":"[{\"type\":\"feature\",\"title\":\"Add CSV export\",\"rationale\":\"users keep asking\",\"evidence\":\"fyi: please add CSV export\",\"suggested_scope\":\"export module\",\"severity\":\"med\"},{\"type\":\"bug\",\"title\":\"Fix nightly release failure\",\"rationale\":\"release keeps failing\",\"evidence\":\"job_fail=1 today\",\"suggested_scope\":\"CI\",\"severity\":\"high\"}]","usage":{"input_tokens":1000,"output_tokens":200}}
JSON
STUB
  chmod +x "$ST_BIN/claude"

  # run design mode against the fixture
  PATH="$ST_BIN:$PATH" QUARTET_DIR="$QUARTET_DIR" QUARTET_EVENTS_DIR="$ST_EVENTS" \
    bash "${BASH_SOURCE[0]}" --project "$PROJ" --mode design >/dev/null 2>&1 \
    || fail "runner exited non-zero"

  RF="$PROJ/tmp/mentatself-mentat-result.json"
  if [ ! -s "$RF" ]; then
    cat "$PROJ/tmp/"*last-run.log 2>/dev/null >&2 || true
    fail "no result file at $RF"
  fi
  jq -e . "$RF" >/dev/null 2>&1 || fail "result file is not valid JSON"
  NP="$(jq '.proposals | length' "$RF")"
  [ "$NP" = "2" ] || fail "expected 2 proposals, got $NP"
  [ "$NP" -le 3 ] || fail "cap violated: $NP > 3"
  jq -e '.proposals | all(.id and .status=="open" and .type and .severity)' "$RF" >/dev/null \
    || fail "proposal missing id/status/type/severity"
  jq -e '.proposals[0].id | startswith("mentat:mentatself:")' "$RF" >/dev/null \
    || fail "id prefix wrong"

  EF="$ST_EVENTS/$TODAY.jsonl"
  OPENED="$(jq -R 'fromjson?' <"$EF" | jq -s '[.[] | select(.event=="design.proposal.opened")] | length')"
  [ "$OPENED" = "2" ] || fail "expected 2 opened events, got $OPENED"
  ROLES_OK="$(jq -R 'fromjson?' <"$EF" | jq -s '[.[] | select(.event=="design.proposal.opened") | select(.role=="design")] | length')"
  [ "$ROLES_OK" = "2" ] || fail "opened events missing role:design"

  echo "self-test OK: 2 proposals written, 2 design.proposal.opened events, cap<=3 held, stale incident excluded"
  exit 0
fi

[ -z "$PROJECT_DIR" ] && { echo "--project required" >&2; exit 2; }
[ -d "$PROJECT_DIR" ] || { echo "project dir missing: $PROJECT_DIR" >&2; exit 2; }

CONFIG_FILE="$PROJECT_DIR/.agents/config.toml"
ROLE_FILE="$SCRIPT_DIR/role.md"
COLLECTORS="$SCRIPT_DIR/collectors.sh"
[ -f "$CONFIG_FILE" ] || { echo "config not found: $CONFIG_FILE" >&2; exit 2; }
[ -f "$COLLECTORS" ]  || { echo "collectors.sh not found: $COLLECTORS" >&2; exit 2; }

# shellcheck disable=SC1091
source "$QUARTET_DIR/agents/lib/load-config.sh"
# shellcheck disable=SC1091
source "$QUARTET_DIR/agents/lib/spawn.sh"
# shellcheck disable=SC1091
source "$QUARTET_DIR/agents/lib/explain.sh"
CFG_JSON="$(load_config_json "$CONFIG_FILE")" || \
  { echo "failed to parse $CONFIG_FILE" >&2; exit 2; }

PROJECT_NAME="$(jq_from_json "$CFG_JSON" -r '.project_name')"

# Canonical role identity + resolved display name. `design` resolves to
# "design" with no [names] block, "mentat" under a spacetime theme.
ROLE="design"
export QUARTET_ROLE="$ROLE"
# shellcheck disable=SC1091
source "$QUARTET_DIR/agents/lib/naming.sh"
ROLE_DISPLAY="$(role_display "$ROLE" "$CFG_JSON")"
SVC="$PROJECT_NAME-$ROLE_DISPLAY"

RESULT_DIR_REL="$(jq_from_json "$CFG_JSON" -r '.paths.result_dir // "tmp"')"
BUDGET_TOKENS="$(jq_from_json "$CFG_JSON" -r '.design.budget_tokens_daily // 1000000')"
MAX_OPEN="$(jq_from_json "$CFG_JSON" -r '.design.max_open_proposals // 1')"
# [design] proposal_similarity: how much of their wording two proposals must
# share to count as one idea (agents/lib/proposal_dedup.py). 0 = match on the
# exact title only.
PROPOSAL_SIMILARITY="$(jq_from_json "$CFG_JSON" -r '.design.proposal_similarity // 0.5')"
[[ "$PROPOSAL_SIMILARITY" =~ ^(0|1|0?\.[0-9]+)$ ]] || PROPOSAL_SIMILARITY=0.5
# [design] fyi_closures_log: project-relative JSONL of owner requests closed
# outside the proposal path. collectors.sh reads it; this is the value shown
# by --check-config. Unset (or not a string) = no closures.
FYI_CLOSURES_LOG="$(jq_from_json "$CFG_JSON" -r '
  if ((.design | type) == "object") and ((.design.fyi_closures_log | type) == "string")
  then .design.fyi_closures_log else "" end')"
[[ "$BUDGET_TOKENS" =~ ^[0-9]+$ ]] || BUDGET_TOKENS=1000000
[[ "$MAX_OPEN" =~ ^[0-9]+$ ]] || MAX_OPEN=1
# [explain] required: every proposal carries a plain-language `explain` object
# for the owner, written to agents/lib/explain-guide.md and accepted by
# agents/lib/explain.py. Unset = the prompt, result file and events of before.
explain_config "$CFG_JSON"

EVENTS_DIR="${QUARTET_EVENTS_DIR:-$QUARTET_DIR/data/events}"

# ---------- --check-config: read-only, no side effects ----------------------
if [ "$CHECK_CONFIG" -eq 1 ]; then
  # shellcheck disable=SC1091
  source "$QUARTET_DIR/agents/lib/detect-trunk.sh"
  TRUNK_BRANCH="$(detect_trunk "$CFG_JSON" "$PROJECT_DIR" 2>/dev/null)" || TRUNK_BRANCH=""
  jq -n \
    --arg agent "$ROLE" \
    --arg role "$ROLE" \
    --arg display "$ROLE_DISPLAY" \
    --arg dir "$PROJECT_DIR" \
    --arg trunk "$TRUNK_BRANCH" \
    --argjson budget "$BUDGET_TOKENS" \
    --argjson maxopen "$MAX_OPEN" \
    --arg fyiclosures "$FYI_CLOSURES_LOG" \
    --argjson cfg "$CFG_JSON" \
    '{agent:$agent, role:$role, display:$display,
      project:$cfg.project_name, project_dir:$dir, trunk:$trunk,
      budget_tokens_daily:$budget, max_open_proposals:$maxopen,
      fyi_closures_log:(if $fyiclosures == "" then null else $fyiclosures end)}'
  exit 0
fi

now_iso() { date -u +%Y-%m-%dT%H:%M:%SZ; }

emit_event() {
  # emit_event <event> [key=value ...]
  [ -x "$LOG_EVENT" ] || return 0
  QUARTET_EVENTS_DIR="$EVENTS_DIR" "$LOG_EVENT" "$SVC" "$@" || true
}

# tokens_used_today — sum today's design.* event `tokens` from EVENTS_DIR.
tokens_used_today() {
  local f
  f="$EVENTS_DIR/$(date -u +%Y-%m-%d).jsonl"
  [ -f "$f" ] || { echo 0; return; }
  jq -R 'fromjson?' <"$f" 2>/dev/null | \
    jq -s '[.[] | select((.event // "") | startswith("design.")) | (.tokens // 0)] | add // 0' \
    2>/dev/null || echo 0
}

# undecided_open_count — count proposals in the result file with
# status=="open" whose id is NOT present in <project>/data/decisions.jsonl.
undecided_open_count() {
  local result="$1" decisions="$2"
  [ -f "$result" ] || { echo 0; return; }
  local decided="[]"
  if [ -f "$decisions" ]; then
    decided="$(jq -R 'fromjson?' <"$decisions" 2>/dev/null | \
      jq -s '[.[] | (.proposal_id // empty)]' 2>/dev/null || echo '[]')"
  fi
  jq --argjson decided "$decided" \
    '[.proposals[]? | select(.status=="open")
      | select((.id) as $i | ($decided | index($i)) | not)] | length' \
    "$result" 2>/dev/null || echo 0
}

# ---------- --collect-only: print summary, no claude, no events -------------
if [ "$COLLECT_ONLY" -eq 1 ]; then
  QUARTET_DIR="$QUARTET_DIR" QUARTET_EVENTS_DIR="$EVENTS_DIR" \
    bash "$COLLECTORS" --project "$PROJECT_DIR" --json
  exit $?
fi

# ---------- design mode -----------------------------------------------------
if [ "$MODE" != "design" ]; then
  echo "bad --mode: $MODE (only 'design')" >&2; exit 2
fi
[ -f "$ROLE_FILE" ] || { echo "role.md not found: $ROLE_FILE" >&2; exit 2; }
crew_policy_apply "$ROLE" "$CFG_JSON"
outcome_lineage_start_run "$CFG_JSON" || {
  echo "failed to initialize outcome lineage" >&2
  exit 2
}

RESULT_DIR="$PROJECT_DIR/$RESULT_DIR_REL"
mkdir -p "$RESULT_DIR"
RESULT_FILE="$RESULT_DIR/$SVC-result.json"
LOG_FILE="$RESULT_DIR/$SVC-last-run.log"
DECISIONS_FILE="$PROJECT_DIR/data/decisions.jsonl"

JOB_START="$(date +%s)"
echo "[$SVC] $(now_iso) start mode=$MODE" > "$LOG_FILE"
emit_event job.start mode="$MODE" project="$PROJECT_NAME"

# --- collectors -------------------------------------------------------------
SUMMARY="$(QUARTET_DIR="$QUARTET_DIR" QUARTET_EVENTS_DIR="$EVENTS_DIR" \
  bash "$COLLECTORS" --project "$PROJECT_DIR" --json 2>>"$LOG_FILE")" || SUMMARY='{}'
echo "[$SVC] collectors done" >> "$LOG_FILE"

finish() {
  # finish <status> [k=v ...] — emit job.end and exit 0.
  local status="$1"; shift
  local dur=$(( $(date +%s) - JOB_START ))
  emit_event job.end mode="$MODE" status="$status" duration_s="$dur" "$@"
  echo "[$SVC] done status=$status" >> "$LOG_FILE"
  exit 0
}

# --- budget gate ------------------------------------------------------------
USED="$(tokens_used_today)"; [[ "$USED" =~ ^[0-9]+$ ]] || USED=0
if [ "$USED" -ge "$BUDGET_TOKENS" ]; then
  echo "[$SVC] skip: daily token budget reached ($USED >= $BUDGET_TOKENS)" >> "$LOG_FILE"
  emit_event design.proposal.skipped reason=budget tokens_used="$USED" budget="$BUDGET_TOKENS"
  finish skipped reason=budget
fi

# --- open-proposal cap (D-O7) ----------------------------------------------
UNDECIDED="$(undecided_open_count "$RESULT_FILE" "$DECISIONS_FILE")"
[[ "$UNDECIDED" =~ ^[0-9]+$ ]] || UNDECIDED=0
if [ "$UNDECIDED" -ge "$MAX_OPEN" ]; then
  echo "[$SVC] skip: $UNDECIDED undecided proposal(s) >= cap $MAX_OPEN" >> "$LOG_FILE"
  emit_event design.proposal.skipped reason=open_cap open="$UNDECIDED" cap="$MAX_OPEN"
  finish skipped reason=open_cap
fi
AVAILABLE=$(( MAX_OPEN - UNDECIDED ))

# --- build prompt -----------------------------------------------------------
GATES=""
[ -f "$PROJECT_DIR/.agents/gates.md" ] && GATES="$(cat "$PROJECT_DIR/.agents/gates.md")"
# North star: the repo's one-line compass, handed to mentat as a directional
# prior (never a gate). [design].north_star in config wins; else the GitHub
# repo description; else empty. Soft-fail — a missing gh must not kill the run.
NORTH_STAR="$(jq_from_json "$CFG_JSON" -r '.design.north_star // empty' 2>/dev/null)"
if [ -z "$NORTH_STAR" ] && command -v gh >/dev/null 2>&1; then
  NORTH_STAR="$(cd "$PROJECT_DIR" && timeout 10 gh repo view --json description -q .description 2>/dev/null || true)"
fi
RUN_CONTEXT="$(jq -n \
  --arg name "$PROJECT_NAME" \
  --arg dir "$PROJECT_DIR" \
  --arg ts "$(now_iso)" \
  --arg north "$NORTH_STAR" \
  --argjson max "$AVAILABLE" \
  --argjson summary "$SUMMARY" \
  --argjson cfg "$CFG_JSON" \
  '{project_name:$name, project_dir:$dir, timestamp:$ts, north_star:$north,
    max_new_proposals:$max, telemetry:$summary, config:$cfg}')"

EXPLAIN_SECTION=""
if [ "$EXPLAIN_REQUIRED" = "true" ]; then
  EXPLAIN_SECTION="

---

PLAIN-LANGUAGE EXPLANATION (one more required key on every proposal)

Add the key \"explain\" to every proposal object, written to the guide below. A
script checks it before the owner sees the proposal, and one that breaks the
guide is sent back to be rewritten.
What this project is, for the cold reader: ${EXPLAIN_ABOUT:-${NORTH_STAR:-(not stated; describe it by what it does)}}
Crew names this owner may not remember (never in the prose; define one in
\"words\" only when your title uses it): ${EXPLAIN_NAMES:-none}

$(cat "$QUARTET_DIR/agents/lib/explain-guide.md")"
fi

PROMPT="$(cat "$ROLE_FILE")$EXPLAIN_SECTION

---

PROJECT GATES (.agents/gates.md — what \"verified\" means here):

$GATES

---

RUN CONTEXT (draft <= $AVAILABLE new proposal(s); reply with ONLY a JSON array):

$RUN_CONTEXT"

# --- spawn the model --------------------------------------------------------
# design has never wrapped in timeout or passed --dangerously-skip-permissions;
# preserve that exactly (unset harness => claude, byte-identical).
MODEL="${DESIGN_MODEL:-sonnet}"
HARNESS="${DESIGN_HARNESS:-claude}"
PROVIDER="${DESIGN_PROVIDER:-}"
spawn_model --harness "$HARNESS" --model "$MODEL" --provider "$PROVIDER" \
  --prompt "$PROMPT" --log "$LOG_FILE" --json
CLAUDE_OUT="$SPAWN_RAW"; CLAUDE_RC="$SPAWN_RC"
echo "[$SVC] claude exit=$CLAUDE_RC" >> "$LOG_FILE"
if [ "$CLAUDE_RC" -ne 0 ] || [ -z "$CLAUDE_OUT" ]; then
  echo "[$SVC] claude produced no output; no proposals drafted" >> "$LOG_FILE"
  # [design] failure_detail (default off => byte-identical job.end, no file):
  # name the cause and keep a record no later run truncates (LOG_FILE is
  # rewritten at every start, which is how a 4-day failure lost its stderr).
  FAIL_DETAIL="$(jq_from_json "$CFG_JSON" -r '.design.failure_detail // false' 2>/dev/null)"
  if [ "$FAIL_DETAIL" = "true" ]; then
    if [ "$CLAUDE_RC" -eq 124 ]; then FAIL_CAUSE=timeout
    elif [ "$CLAUDE_RC" -eq 0 ]; then FAIL_CAUSE=empty_output
    elif printf '%s' "${_SPAWN_STDERR:-}$CLAUDE_OUT" | grep -qEi "$_SPAWN_STALL_RE"; then
      FAIL_CAUSE=stall_exhausted
    else FAIL_CAUSE=exit_nonzero; fi
    {
      echo "[$SVC] $(now_iso) claude_failed rc=$CLAUDE_RC cause=$FAIL_CAUSE"
      grep '^\[spawn\]' "$LOG_FILE" 2>/dev/null || true
      printf '%s\n%s\n' "${_SPAWN_STDERR:-}" "$CLAUDE_OUT" | head -20
    } >> "$RESULT_DIR/$SVC-last-failure.log" 2>/dev/null || true
    finish fail reason=claude_failed exit_code="$CLAUDE_RC" cause="$FAIL_CAUSE"
  fi
  finish fail reason=claude_failed
fi

RESULT_TEXT="$SPAWN_TEXT"
TOKENS="$SPAWN_TOKENS"

# --- merge proposals into the result file -----------------------------------
# Parse claude's reply (tolerant of ```json fences), assign a stable id +
# status:"open" to each, drop any that restates a proposal already in the
# result file (same title, same source signal, or the same idea reworded —
# decided proposals count too, so a denied idea does not come back in new
# words), keep at most $AVAILABLE new ones, and rewrite the result file
# preserving existing proposals. Prints the NEW proposals as JSONL; the dropped
# restatements go to $DEDUPED_FILE as JSONL.
DEDUPED_FILE="$(mktemp "${TMPDIR:-/tmp}/design-deduped.XXXXXX")"
# Proposals whose drafted explanation was refused, one JSON object per line:
# {id, errors:[...], draft}. Filled only under [explain] required.
EXPLAIN_TODO_FILE="$(mktemp "${TMPDIR:-/tmp}/design-explain.XXXXXX")"
NEW_PROPOSALS="$(
  RESULT_FILE="$RESULT_FILE" PROJECT_NAME="$PROJECT_NAME" \
  DEDUPED_FILE="$DEDUPED_FILE" PROPOSAL_SIMILARITY="$PROPOSAL_SIMILARITY" \
  EXPLAIN_REQUIRED="$EXPLAIN_REQUIRED" EXPLAIN_NAMES="$EXPLAIN_NAMES" \
  EXPLAIN_TODO_FILE="$EXPLAIN_TODO_FILE" \
  PROPOSAL_LIB="$QUARTET_DIR/agents/lib" \
  TS="$(now_iso)" AVAILABLE="$AVAILABLE" CLAUDE_TEXT="$RESULT_TEXT" \
  python3 - <<'PY' 2>>"$LOG_FILE"
import os, sys, json, re, hashlib

result_file = os.environ["RESULT_FILE"]
project     = os.environ["PROJECT_NAME"]
ts          = os.environ["TS"]
available   = int(os.environ.get("AVAILABLE", "3"))
raw         = os.environ.get("CLAUDE_TEXT", "")
sys.path.insert(0, os.environ["PROPOSAL_LIB"])
from proposal_dedup import find_duplicate
import explain as explain_lib
try:
    similarity = float(os.environ.get("PROPOSAL_SIMILARITY", "0.5"))
except ValueError:
    similarity = 0.5
deduped = []
explain_required = os.environ.get("EXPLAIN_REQUIRED") == "true"
crew_names = [n for n in os.environ.get("EXPLAIN_NAMES", "").split(",") if n]
explain_todo = []

# strip fenced JSON markers if the model added them
m = re.search(r"\[.*\]", raw, re.S)
proposals = []
if m:
    try:
        proposals = json.loads(m.group(0))
    except Exception:
        proposals = []
if not isinstance(proposals, list):
    proposals = []

# existing proposals
existing = []
if os.path.exists(result_file):
    try:
        with open(result_file) as f:
            existing = (json.load(f) or {}).get("proposals", []) or []
    except Exception:
        existing = []
existing_titles = {p.get("title") for p in existing}

ALLOWED_TYPE = {"feature", "bug", "instrumentation"}
ALLOWED_SEV  = {"high", "med", "low"}

added = []
for p in proposals:
    if not isinstance(p, dict):
        continue
    title = str(p.get("title", "")).strip()
    if not title or title in existing_titles:
        continue
    ptype = p.get("type", "feature")
    if ptype not in ALLOWED_TYPE:
        ptype = "feature"
    sev = p.get("severity", "med")
    if sev not in ALLOWED_SEV:
        sev = "med"
    pid = "mentat:%s:%s" % (
        project, hashlib.sha256((ts + title).encode()).hexdigest()[:8])
    # signal_ids: the source-signal ids (e.g. fyi-request ids) this proposal
    # addresses. Persisted so collectors.sh drops those signals next run and
    # mentat stops re-proposing already-handled work.
    sig = [str(s).strip() for s in (p.get("signal_ids") or [])
           if isinstance(s, (str, int)) and str(s).strip()][:8]
    obj = {
        "id": pid, "type": ptype, "title": title,
        "rationale": str(p.get("rationale", "")),
        "evidence": str(p.get("evidence", "")),
        "suggested_scope": str(p.get("suggested_scope", "")),
        "severity": sev, "status": "open", "signal_ids": sig,
    }
    duplicate = find_duplicate(obj, existing + added, similarity)
    if duplicate:
        deduped.append({"title": title, "matches": duplicate[0], "reason": duplicate[1]})
        continue
    # The owner-facing parts. approval_action: the one sentence on what
    # approving builds. explain: stored only when the lint accepts it; a
    # refused or absent one is handed to the writer below.
    action = p.get("approval_action")
    if isinstance(action, str) and action.strip():
        obj["approval_action"] = " ".join(action.split())[:400]
    if explain_required:
        problems = explain_lib.lint(p.get("explain"), title, crew_names)
        if problems:
            explain_todo.append({"id": pid, "errors": problems,
                                 "draft": explain_lib.clean(p.get("explain"))})
        else:
            obj["explain"] = explain_lib.clean(p.get("explain"))
    added.append(obj)
    existing_titles.add(title)
    if len(added) >= max(0, available):
        break

merged = existing + added
with open(result_file, "w") as f:
    json.dump({"ts": ts, "project": project, "proposals": merged}, f, indent=2)

with open(os.environ["DEDUPED_FILE"], "w") as f:
    for row in deduped:
        f.write(json.dumps(row) + "\n")
kept = {obj["id"] for obj in added}
with open(os.environ["EXPLAIN_TODO_FILE"], "w") as f:
    for row in explain_todo:
        if row["id"] in kept:
            f.write(json.dumps(row) + "\n")
for obj in added:
    sys.stdout.write(json.dumps(obj) + "\n")
PY
)" || NEW_PROPOSALS=""

# A dropped restatement is recorded, never silent: the event names the
# proposal it repeats so a wrong match can be traced.
N_DEDUPED=0
while IFS= read -r line; do
  [ -n "$line" ] || continue
  N_DEDUPED=$(( N_DEDUPED + 1 ))
  echo "[$SVC] dropped restated proposal '$(jq -r '.title' <<<"$line")' — $(jq -r '.reason' <<<"$line") as $(jq -r '.matches' <<<"$line")" >> "$LOG_FILE"
  emit_event design.proposal.deduped project="$PROJECT_NAME" \
    matches="$(jq -r '.matches' <<<"$line")" reason="$(jq -r '.reason' <<<"$line")"
done < "$DEDUPED_FILE"
rm -f "$DEDUPED_FILE"

N_NEW=0
if [ -n "$NEW_PROPOSALS" ]; then
  N_NEW="$(printf '%s\n' "$NEW_PROPOSALS" | grep -c . || true)"
fi
echo "[$SVC] drafted $N_NEW new proposal(s), tokens=$TOKENS" >> "$LOG_FILE"

# --- plain-language explanations the lint refused ---------------------------
# The drafting model wrote each explanation inline. One that broke the guide
# (or was left out) gets a single-purpose writer call, told exactly what was
# refused. A proposal is never dropped for want of one: it is stored without
# `explain` and a design.proposal.explained event says outcome=missing.
EXPLAIN_STATUS=""
if [ "$EXPLAIN_REQUIRED" = "true" ]; then
  [[ "$TOKENS" =~ ^[0-9]+$ ]] || TOKENS=0
  while IFS= read -r todo; do
    [ -n "$todo" ] || continue
    TODO_ID="$(jq -r '.id' <<<"$todo")"
    TODO_ERRORS="$(jq -r '.errors[:12][]' <<<"$todo")"
    TODO_LINE="$(printf '%s\n' "$NEW_PROPOSALS" | jq -c --arg id "$TODO_ID" 'select(.id == $id)' | head -1)"
    [ -n "$TODO_LINE" ] || continue
    echo "[$SVC] explanation for $TODO_ID refused: $(tr '\n' ' ' <<<"$TODO_ERRORS")" >> "$LOG_FILE"
    TODO_ASK="$(jq -cn --arg project "$PROJECT_NAME" \
      --arg about "${EXPLAIN_ABOUT:-$NORTH_STAR}" --argjson p "$TODO_LINE" \
      '{project:$project, about:$about,
        kind:"proposal from the design crew, the nightly job that suggests what to build or fix",
        title:$p.title, type:$p.type, rationale:$p.rationale, evidence:$p.evidence,
        suggested_scope:$p.suggested_scope, approval_action:($p.approval_action // ""),
        severity:$p.severity}')"
    if explain_write "$TODO_ASK" --title "$(jq -r '.title' <<<"$TODO_LINE")" \
        --names "$EXPLAIN_NAMES" --draft "$(jq -c '.draft // empty' <<<"$todo")" \
        --errors "$TODO_ERRORS" --attempts "$EXPLAIN_ATTEMPTS" \
        --model "$MODEL" --harness "$HARNESS" --provider "$PROVIDER" \
        --log "$LOG_FILE" --timeout 180 \
      && explain_store "$RESULT_FILE" "$TODO_ID" "$EXPLAIN_JSON"; then
      EXPLAIN_STATUS="$EXPLAIN_STATUS$TODO_ID repaired"$'\n'
    else
      EXPLAIN_STATUS="$EXPLAIN_STATUS$TODO_ID missing"$'\n'
      echo "[$SVC] no acceptable explanation for $TODO_ID: $(tr '\n' ' ' <<<"$EXPLAIN_ERRORS")" >> "$LOG_FILE"
    fi
    TOKENS=$(( TOKENS + ${EXPLAIN_TOKENS:-0} ))
  done < "$EXPLAIN_TODO_FILE"
fi
rm -f "$EXPLAIN_TODO_FILE"

# --- emit one design.proposal.opened per NEW proposal -----------------------
# The run's full token usage rides the LAST opened event only, so summing
# today's design.* tokens for the budget gate never double-counts a run.
i=0
while IFS= read -r line; do
  [ -n "$line" ] || continue
  i=$(( i + 1 ))
  PID="$(jq -r '.id' <<<"$line")"
  PTYPE="$(jq -r '.type' <<<"$line")"
  PSEV="$(jq -r '.severity' <<<"$line")"
  ev_tokens=0
  [ "$i" -eq "$N_NEW" ] && ev_tokens="$TOKENS"
  emit_event design.proposal.opened project="$PROJECT_NAME" \
    proposal_id="$PID" type="$PTYPE" severity="$PSEV" tokens="$ev_tokens"
  if [ "$EXPLAIN_REQUIRED" = "true" ]; then
    # inline = the drafting model's own; repaired = rewritten by the writer;
    # missing = neither was accepted, the owner sees no explanation yet.
    PEXPLAIN="$(awk -v id="$PID" '$1 == id { print $2; exit }' <<<"$EXPLAIN_STATUS")"
    emit_event design.proposal.explained project="$PROJECT_NAME" \
      proposal_id="$PID" outcome="${PEXPLAIN:-inline}"
  fi
done <<<"$NEW_PROPOSALS"

finish ok proposals="$N_NEW" tokens="$TOKENS"
