#!/bin/bash
# agents/medic/runner.sh — generic medic wrapper for any project that has
# dropped a `.agents/` install (config.toml + medic.md).
#
# Usage:
#   runner.sh --project <dir> --mode scan
#   runner.sh --project <dir> --mode post-run --incident-source <agent>
#   runner.sh --project <dir> --mode scan --dry-run
#   runner.sh --project <dir> --check-config   # print effective gates, read-only
#   runner.sh --self-test                      # prove the revert path, both shapes
#
# Modes:
#   scan     — invoked by systemd timer; walk ops.json + (optionally) chat
#              DB, build candidate incidents, classify, act.
#   post-run — invoked by an agent's post-run hook after that agent failed;
#              build a single incident from <agent>'s result.json.
#
# Recursion guard: medic refuses to run if --incident-source is "medic".
# The runner only invokes ONE agent ever as a child (build, in incident
# mode) and never invokes another medic.

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
QUARTET_DIR="${QUARTET_DIR:-$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)}"
# Exported so [[medic.checks]] subprocesses (run in a fresh `bash -c`) can
# reference it — e.g. `cmd = bash "$QUARTET_DIR/install.sh" --doctor --project .`
export QUARTET_DIR
LOG_EVENT="$QUARTET_DIR/agents/lib/log_event.sh"

export QUARTET_SOURCE="${QUARTET_SOURCE:-system}"

# ---------- argv parsing ----------------------------------------------------
PROJECT_DIR=""
MODE=""
INCIDENT_SOURCE=""
ORIGIN_EPISODE=""
DRY_RUN=0
CHECK_CONFIG=0
SELF_TEST=0
while [ $# -gt 0 ]; do
  case "$1" in
    --project)         PROJECT_DIR="$2"; shift 2 ;;
    --mode)            MODE="$2"; shift 2 ;;
    --incident-source) INCIDENT_SOURCE="$2"; shift 2 ;;
    --origin-episode)  ORIGIN_EPISODE="$2"; shift 2 ;;
    --dry-run)         DRY_RUN=1; shift ;;
    --check-config)    CHECK_CONFIG=1; shift ;;
    --self-test)       SELF_TEST=1; shift ;;
    -h|--help)
      sed -n '2,18p' "$0"; exit 0 ;;
    *)
      echo "unknown arg: $1" >&2; exit 2 ;;
  esac
done

# Revert helper (also the unit under --self-test). MEDIC_REVERT_LIB is a
# test hook so the self-test can be pointed at a sabotaged implementation
# and proven to catch it.
# shellcheck disable=SC1090,SC1091
source "${MEDIC_REVERT_LIB:-$QUARTET_DIR/agents/lib/revert-merge.sh}"

# Shared design-loop proposal writer (D-L15 incident-repair reroute).
# shellcheck disable=SC1091
source "$QUARTET_DIR/agents/lib/mentat-proposal.sh"
# Close incidents whose unit has recovered.
# shellcheck disable=SC1091
source "$QUARTET_DIR/agents/lib/incident-recovery.sh"
# Deterministic incident classification overrides.
# shellcheck disable=SC1091
source "$QUARTET_DIR/agents/lib/incident-classification.sh"

# Probe HTTP status capture. curl's -w "%{http_code}" prints a code (000 when
# there was no HTTP response) AND may exit nonzero (28 timeout, 56/92 reset),
# so an `|| echo 000` fallback double-prints: 200000 / 000000. Ignore curl's
# exit status and accept only a clean 3-digit code; anything else is 000.
probe_http_status() {
  local url="$1" timeout="$2" resolve="${3:-}" out
  local args=(-sS -o /dev/null -w "%{http_code}" --max-time "$timeout")
  [ -n "$resolve" ] && args+=(--resolve "$resolve")
  out="$(curl "${args[@]}" "$url" 2>/dev/null || true)"
  if [[ "$out" =~ ^[0-9]{3}$ ]]; then printf '%s' "$out"; else printf '000'; fi
}

# ---------- --self-test: merge → post-merge-fail → revert, both shapes ------
medic_self_test() {
  # Builds a throwaway origin+clone per commit shape, lands a regression
  # with that shape, simulates a release post-merge failure, and requires
  # medic_revert_merge to actually remove the change from trunk. No
  # network, no LLM — local git only.
  local root rc=0 shape
  root="$(mktemp -d)"
  export GIT_AUTHOR_NAME="medic-self-test" GIT_AUTHOR_EMAIL="self-test@localhost"
  export GIT_COMMITTER_NAME="medic-self-test" GIT_COMMITTER_EMAIL="self-test@localhost"

  for shape in squash true-merge; do
    local base="$root/$shape" p sha
    mkdir -p "$base"
    git init -q --bare -b main "$base/origin.git"
    git clone -q "$base/origin.git" "$base/project" 2>/dev/null
    p="$base/project"
    git -C "$p" symbolic-ref HEAD refs/heads/main
    printf 'base\n' >"$p/README.md"
    git -C "$p" add -A
    git -C "$p" commit -q -m "base"
    git -C "$p" push -q -u origin main

    # merge: land a regression with the shape under test.
    git -C "$p" checkout -q -b feat
    printf 'regression\n' >"$p/bad.txt"
    git -C "$p" add -A
    git -C "$p" commit -q -m "feat: add bad.txt"
    git -C "$p" checkout -q main
    if [ "$shape" = "squash" ]; then
      git -C "$p" merge --squash feat >/dev/null 2>&1
      git -C "$p" commit -q -m "feat (#1)"
    else
      git -C "$p" merge -q --no-ff -m "Merge branch 'feat'" feat
    fi
    sha="$(git -C "$p" rev-parse HEAD)"
    git -C "$p" push -q origin main

    # post-merge-fail → revert.
    if ! medic_revert_merge "$p" "$sha" main /dev/null; then
      echo "self-test: $shape — medic_revert_merge FAILED (revert command errored)"
      rc=1; continue
    fi
    if [ -f "$p/bad.txt" ]; then
      echo "self-test: $shape — revert claimed success but bad.txt still on trunk"
      rc=1; continue
    fi
    echo "self-test: $shape — merge -> post-merge-fail -> revert OK"
  done
  # probe-status: stub curl (prints $STUB_OUT, exits $STUB_RC) must never
  # yield anything but a clean 3-digit code (regression: 200000 / 000000).
  mkdir -p "$root/stub"
  printf '#!/bin/bash\nprintf "%%s" "$STUB_OUT"\nexit "${STUB_RC:-0}"\n' >"$root/stub/curl"
  chmod +x "$root/stub/curl"
  local c got
  for c in "200:0:200" "200:28:200" "000:7:000" ":6:000" "abc:0:000"; do
    got="$(STUB_OUT="${c%%:*}" STUB_RC="$(echo "$c" | cut -d: -f2)" PATH="$root/stub:$PATH" probe_http_status http://x 5)"
    if [ "$got" = "${c##*:}" ]; then
      echo "self-test: probe-status [$c] -> $got OK"
    else
      echo "self-test: probe-status [$c] -> '$got' FAIL (want ${c##*:})"
      rc=1
    fi
  done
  rm -rf "$root"
  if [ "$rc" -eq 0 ]; then
    echo "self-test: PASS (shapes exercised: squash, true-merge, probe-status)"
  else
    echo "self-test: FAIL"
  fi
  return "$rc"
}

if [ "$SELF_TEST" -eq 1 ]; then
  medic_self_test
  exit $?
fi

[ -z "$PROJECT_DIR" ] && { echo "--project required" >&2; exit 2; }
[ -d "$PROJECT_DIR" ] || { echo "project dir not found: $PROJECT_DIR" >&2; exit 2; }
if [ "$CHECK_CONFIG" -eq 0 ]; then
  [ -z "$MODE" ] && { echo "--mode required (scan|post-run)" >&2; exit 2; }
  case "$MODE" in scan|post-run) ;; *) echo "bad --mode: $MODE" >&2; exit 2 ;; esac
  [ "$MODE" = "post-run" ] && [ -z "$INCIDENT_SOURCE" ] && \
    { echo "--incident-source required for post-run" >&2; exit 2; }
fi

# Recursion guard.
if [ "$INCIDENT_SOURCE" = "medic" ]; then
  echo "medic-recursion: refusing to triage a medic failure (would loop)" >&2
  exit 0
fi

CONFIG_FILE="$PROJECT_DIR/.agents/config.toml"
MEDIC_PROMPT_PROJECT="$PROJECT_DIR/.agents/medic.md"
MEDIC_PROMPT_ROLE="$SCRIPT_DIR/role.md"
[ -f "$CONFIG_FILE" ] || { echo "config not found: $CONFIG_FILE" >&2; exit 2; }
if [ "$CHECK_CONFIG" -eq 0 ]; then
  [ -f "$MEDIC_PROMPT_ROLE" ] || { echo "role.md not found: $MEDIC_PROMPT_ROLE" >&2; exit 2; }
  [ -f "$MEDIC_PROMPT_PROJECT" ] || { echo "project medic.md not found: $MEDIC_PROMPT_PROJECT" >&2; exit 2; }
fi

# ---------- config loader ---------------------------------------------------
source "$QUARTET_DIR/agents/lib/load-config.sh"
# shellcheck disable=SC1091
source "$QUARTET_DIR/agents/lib/post-run.sh"
# shellcheck disable=SC1091
source "$QUARTET_DIR/agents/lib/spawn.sh"
# shellcheck disable=SC1091
source "$QUARTET_DIR/agents/lib/explain.sh"
# shellcheck disable=SC1091
source "$QUARTET_DIR/agents/lib/detect-trunk.sh"
CFG_JSON="$(load_config_json "$CONFIG_FILE")" || \
  { echo "failed to parse $CONFIG_FILE" >&2; exit 2; }
# [explain] required: a repair proposal carries a plain-language `explain`
# object for the owner (agents/lib/explain-guide.md). Unset = as before.
explain_config "$CFG_JSON"

# Cherry-pick fields we need into shell vars (jq -r is fine here).
PROJECT_NAME="$(echo "$CFG_JSON" | jq -r '.project_name // ""')"

# Canonical role identity + resolved display names. Legacy configs (no
# [names] block) resolve every display to the role id itself,
# so svc strings, sibling unit names, and the result file medic reads all
# stay exactly as they are today.
ROLE="medic"
export QUARTET_ROLE="$ROLE"
# shellcheck disable=SC1091
source "$QUARTET_DIR/agents/lib/naming.sh"
ROLE_DISPLAY="$(role_display "$ROLE" "$CFG_JSON")"
DISPLAY_TITLE="$(display_title "$ROLE_DISPLAY")"
BUILD_DISPLAY="$(role_display build "$CFG_JSON")"
SVC="$PROJECT_NAME-$ROLE_DISPLAY"

# Trunk branch — config wins, else origin/HEAD; unresolvable fails loudly.
TRUNK_BRANCH="$(detect_trunk "$CFG_JSON" "$PROJECT_DIR")" || exit 2
DEV_PORT="$(echo "$CFG_JSON" | jq -r '.dev_port // empty')"
DAILY_CAP="$(echo "$CFG_JSON" | jq -r '.medic.daily_escalation_cap // 5')"
POLL_INTERVAL="$(echo "$CFG_JSON" | jq -r '.medic.poll_interval_sec // 600')"
WEEKLY_LIMIT_CLASSIFICATION="$(echo "$CFG_JSON" | jq -r \
  '.medic.weekly_limit_classification // false')"
# Opt-in: cooldown after a regression is handled. Unset = current behavior.
FREEZE_PROPOSED_REPAIRS="$(echo "$CFG_JSON" | jq -r \
  '.medic.freeze_proposed_repairs // false')"
RESTART_SYSTEMD="$(echo "$CFG_JSON" | jq -r '
  if .medic.restart_systemd == null then true else .medic.restart_systemd end
')"
# Optional project-defined restart command for restart-class incidents that
# have no local user-unit to bounce (e.g. an HTTP probe outage on a service
# managed outside `systemctl --user`). Unset = current behavior (no-op).
RESTART_CMD="$(echo "$CFG_JSON" | jq -r '.medic.restart_cmd // empty')"
RESULT_DIR_REL="$(echo "$CFG_JSON" | jq -r '.paths.result_dir // "tmp"')"

[ -z "$PROJECT_NAME" ] && { echo "config missing project_name" >&2; exit 2; }

# ---------- --check-config: print effective gates, then stop ----------------
# STRICTLY read-only: no result files, no events, no claude, no network.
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
      restart_systemd:(if $cfg.medic.restart_systemd == null then true else $cfg.medic.restart_systemd end),
      sync_to_build:(if $cfg.medic.sync_to_build == null then true else $cfg.medic.sync_to_build end),
      budgets:{budget_tokens_daily:($cfg.medic.budget_tokens_daily // 1000000),
               daily_escalation_cap:($cfg.medic.daily_escalation_cap // 5),
               build_wall_clock_sec:($cfg.build.wall_clock_sec // 3600)}}'
  exit 0
fi

crew_policy_apply "$ROLE" "$CFG_JSON"
outcome_lineage_start_run "$CFG_JSON" || {
  echo "failed to initialize outcome lineage" >&2
  exit 2
}

RESULT_DIR="$PROJECT_DIR/$RESULT_DIR_REL"
mkdir -p "$RESULT_DIR"

STATE_FILE="$RESULT_DIR/medic-state.json"
RESULT_FILE="$RESULT_DIR/medic-result.json"
LOG_FILE="$RESULT_DIR/medic-last-run.log"
INCIDENTS_FILE="$RESULT_DIR/medic-incidents-current.json"

# ---------- state file (init / read) ----------------------------------------
init_state() {
  if [ ! -s "$STATE_FILE" ]; then
    cat > "$STATE_FILE" <<'JSON'
{
  "watermarks": {
    "chats.last_seen_created_at": null,
    "runners.last_seen_event_id": null
  },
  "cooldowns": {},
  "daily_escalations": {}
}
JSON
  fi
}
init_state

today_utc() { date -u +%Y-%m-%d; }
now_iso()   { date -u +%Y-%m-%dT%H:%M:%SZ; }
utc_after_seconds() {
  python3 - "$1" <<'PY'
from datetime import datetime, timedelta, timezone
import sys

future = datetime.now(timezone.utc) + timedelta(seconds=int(sys.argv[1]))
print(future.strftime("%Y-%m-%dT%H:%M:%SZ"))
PY
}

state_get() { jq -r "$1" "$STATE_FILE"; }
state_set() {
  # state_set <jq-filter>
  local tmp
  tmp="$(mktemp)"
  jq "$1" "$STATE_FILE" > "$tmp" && mv "$tmp" "$STATE_FILE"
}

DAY="$(today_utc)"

# [medic] resolve_recovered_repairs — see "revalidate open incident-repair
# proposals" below. A probe / freshness / drift check has no result file, so its
# healthy outcome is recorded here: that is the only positive evidence a repair
# proposal about it can later be closed on.
REVALIDATE_REPAIRS="$(jq_from_json "$CFG_JSON" -r '.medic.resolve_recovered_repairs // false')"
mark_unit_pass() {
  # mark_unit_pass <probe|freshness|check name>
  [ "$DRY_RUN" -eq 0 ] && [ -n "$1" ] || return 0
  local tmp; tmp="$(mktemp)"
  jq --arg n "$1" --arg t "$(now_iso)" '.unit_last_pass[$n] = $t' "$STATE_FILE" > "$tmp" \
    && mv "$tmp" "$STATE_FILE" || rm -f "$tmp"
}
DAILY_USED="$(state_get ".daily_escalations[\"$DAY\"] // 0")"

# ---------- bookkeeping for the run -----------------------------------------
JOB_START="$(date +%s)"
echo "[medic] $(now_iso) starting mode=$MODE project=$PROJECT_NAME dry_run=$DRY_RUN" > "$LOG_FILE"
[ -x "$LOG_EVENT" ] && "$LOG_EVENT" "$SVC" job.start \
  mode="$MODE" project="$PROJECT_NAME" || true

# ---------- detect: build candidate incidents -------------------------------
# Each incident is a JSON object that matches the schema documented in
# agents/medic/role.md. We accumulate into $CANDIDATES (a JSON array string).
CANDIDATES='[]'

push_incident() {
  # push_incident <json-object>
  # Guard the accumulator: a caller that assembled its payload from a
  # corrupt source (e.g. a 0-byte result.json — jq exits 0 with EMPTY
  # output on empty input, so `|| echo null` guards never fire) must
  # not poison $CANDIDATES. A poisoned accumulator cascades: jq
  # 'length' returns "", and `[ "" -eq 0 ]` aborts the run (2026-06-05
  # real incident).
  if [ -z "$1" ]; then
    echo "[medic] push_incident: empty payload, skipping" >> "$LOG_FILE"
    return
  fi
  local updated
  if ! updated="$(jq --argjson obj "$1" '. + [$obj]' <<<"$CANDIDATES" 2>>"$LOG_FILE")"; then
    echo "[medic] push_incident: invalid payload, skipping" >> "$LOG_FILE"
    return
  fi
  CANDIDATES="$updated"
}

# incident_source_unit -> the unit name a post-run incident belongs to.
# The crew runners hand the post-run hook their own unit name
# (<project>-<display>); a hand-run or older caller may pass the bare role id
# or its display name. Resolve to the unit exactly once: prefixing a value
# that already names one of this project's crew units doubled the project
# ("<project>-<project>-<display>"), a key no scan, recorded pass or decision
# hold could ever match - so the next scan proposed the same failure again.
incident_source_unit() {
  local r
  for r in $QUARTET_ROLES; do
    if [ "$INCIDENT_SOURCE" = "$PROJECT_NAME-$(role_display "$r" "$CFG_JSON")" ]; then
      printf '%s\n' "$INCIDENT_SOURCE"
      return 0
    fi
  done
  printf '%s\n' "$PROJECT_NAME-$(role_display "$INCIDENT_SOURCE" "$CFG_JSON")"
}

stable_id() {
  # stable_id <fields...>  →  sha256 of joined fields, hex
  printf '%s' "$*" | sha256sum | awk '{print $1}'
}

# --- Detect: post-run incident (single-shot) -------------------------------
detect_post_run() {
  local result_json="$PROJECT_DIR/$RESULT_DIR_REL/$INCIDENT_SOURCE-result.json"
  local log_file="$PROJECT_DIR/$RESULT_DIR_REL/$INCIDENT_SOURCE-last-run.log"
  local result_excerpt='null'
  local log_tail=""
  if [ -f "$result_json" ]; then
    # jq exits 0 with EMPTY output on a 0-byte file, so `|| echo null`
    # alone doesn't cover the empty-result case (exactly what a dead
    # release run leaves behind — the case medic post-run exists for).
    result_excerpt="$(jq -c '.' "$result_json" 2>/dev/null || echo 'null')"
    [ -z "$result_excerpt" ] && result_excerpt='null'
  fi
  if [ -f "$log_file" ]; then
    log_tail="$(tail -200 "$log_file" 2>/dev/null || true)"
  fi
  local id
  if [ -n "$ORIGIN_EPISODE" ]; then
    id="$ORIGIN_EPISODE"
  else
    id="$(stable_id "$INCIDENT_SOURCE" "$PROJECT_NAME" post-run "$result_excerpt")"
  fi
  push_incident "$(jq -n \
    --arg id "$id" \
    --arg src "$INCIDENT_SOURCE" \
    --arg surface "runners" \
    --arg summary "$INCIDENT_SOURCE failed (post-run hook)" \
    --argjson rj "$result_excerpt" \
    --arg log "$log_tail" \
    --arg rjp "$result_json" \
    '{incident_id:$id, source:$src, surface:$surface, summary:$summary,
      evidence:{log_tail:$log, result_json_path:$rjp, result_json_excerpt:$rj}}')"
}

# --- Detect: scan runners surface ------------------------------------------
detect_scan_runners() {
  local ops="${QUARTET_OPS_JSON:-}"
  [ -f "$ops" ] || { echo "[medic] ops.json not found, skipping runners scan" >> "$LOG_FILE"; return; }

  # Filter to units whose name matches project_name (e.g. <project>-*).
  # Stale crons (ageSec > 10x interval) and failed systemd units.
  local matched
  matched="$(jq -c --arg name "$PROJECT_NAME" '
    def parse_interval(s):
      if (s|startswith("every ")) then
        ((s|capture("every (?<n>[0-9]+) min").n // "0") | tonumber * 60)
      else 86400 end;
    [
      (.cron[]?
        | select(.name | startswith($name))
        | select(.ageSec >= 10 * parse_interval(.schedule))
        | {kind:"cron-stale", name, schedule, ageSec, command, log,
           lastRun, type:"cron"}),
      (.systemd[]?
        | select(.name | startswith($name))
        | select(.state == "failed")
        | {kind:"systemd-failed", name, state, description,
           timerSchedule, type:"systemd"})
    ]
  ' "$ops")"

  local n; n="$(jq 'length' <<<"$matched")"
  echo "[medic] scan-runners found $n candidate(s) for $PROJECT_NAME" >> "$LOG_FILE"

  local i=0
  while [ "$i" -lt "$n" ]; do
    local item; item="$(jq -c ".[$i]" <<<"$matched")"
    local kind name
    kind="$(jq -r '.kind' <<<"$item")"
    name="$(jq -r '.name' <<<"$item")"
    local id; id="$(stable_id "$kind" "$name" "$DAY")"

    # The level leaves this role out, so its leftover job exits 3 on purpose.
    # install.sh --doctor names it.
    local role above=""
    for role in $QUARTET_ROLES; do
      [ "$name" != "$PROJECT_NAME-$(role_display "$role" "$CFG_JSON")" ] ||
        crew_role_runs "$role" "$CFG_JSON" || above="$role"
    done
    if [ -n "$above" ]; then
      echo "[medic] skip $name ($kind) — $above does not run at this project's level" >> "$LOG_FILE"
      i=$((i+1)); continue
    fi

    # Dedupe: skip if already in cooldown today.
    local cool; cool="$(state_get ".cooldowns[\"$id\"] // null")"
    if [ "$cool" != "null" ]; then
      echo "[medic] skip $name ($kind) — cooldown active" >> "$LOG_FILE"
      i=$((i+1)); continue
    fi

    # Deterministic self-failure guard: if the failed unit is *this*
    # project's own build or medic, classify as forbidden without
    # consulting Claude. Build cannot fix itself (its runtime lives in
    # forbidden_paths) and medic invoking build to fix medic is a
    # recursion. Without this guard, Claude's classification is
    # non-deterministic — observed in production where the same
    # incident was classified `regression` on tick N (escalating to
    # build, which aborted dirty-trunk) and `forbidden` on tick N+1.
    # We bake in the right answer.
    if [ "$name" = "$PROJECT_NAME-$BUILD_DISPLAY" ] || [ "$name" = "$SVC" ]; then
      echo "[medic] self-failure $name → auto-classify forbidden, skip Claude" >> "$LOG_FILE"
      local until_ts
      until_ts="$(utc_after_seconds 86400)"
      state_set ".cooldowns[\"$id\"] = {\"frozen_until\":\"$until_ts\",\"reason\":\"self_failure\"}"
      [ -x "$LOG_EVENT" ] && "$LOG_EVENT" "$SVC" medic.incident.frozen \
        incident_id="$id" project="$PROJECT_NAME" frozen_until="$until_ts" \
        reason="self_failure" unit="$name" || true
      quartet_notify --class actionable --episode "$id" \
        "$DISPLAY_TITLE $PROJECT_NAME (self_failure)" \
        "$name systemd unit failed. Cannot self-escalate (forbidden_paths recursion). Frozen 24h — needs human inspection." || true
      i=$((i+1)); continue
    fi

    # Pull a log tail if there's a log path.
    local log_path log_tail=""
    log_path="$(jq -r '.log // ""' <<<"$item")"
    if [ -n "$log_path" ] && [ -f "$log_path" ]; then
      log_tail="$(tail -200 "$log_path" 2>/dev/null || true)"
    fi

    # Recent commits in the project (helps build form a hypothesis).
    local commits='[]'
    if [ -d "$PROJECT_DIR/.git" ]; then
      commits="$(cd "$PROJECT_DIR" && git log -5 --pretty=format:'{"sha":"%h","msg":"%s"}' 2>/dev/null \
        | jq -sc '.' 2>/dev/null || echo '[]')"
    fi

    local summary
    if [ "$kind" = "cron-stale" ]; then
      summary="$(jq -r '"\(.name) cron stale: ageSec=\(.ageSec) (sched=\(.schedule))"' <<<"$item")"
    else
      summary="$(jq -r '"\(.name) systemd unit state=failed"' <<<"$item")"
    fi

    # A failed systemd unit carries no .log of its own. For a crew agent
    # service (<project>-<role>) the runner's own last-run log + result
    # are the evidence; without them the classifier has nothing to read
    # and invents a hypothesis (mentat:bopthere:e7b16c52/c6675f6e/57fdae87).
    local result_excerpt='null'
    if [ -z "$log_tail" ]; then
      local svc_log="$PROJECT_DIR/$RESULT_DIR_REL/$name-last-run.log"
      local svc_result="$PROJECT_DIR/$RESULT_DIR_REL/$name-result.json"
      [ -f "$svc_log" ] && log_tail="$(tail -200 "$svc_log" 2>/dev/null || true)"
      if [ -s "$svc_result" ]; then
        result_excerpt="$(jq -c '.' "$svc_result" 2>/dev/null || echo 'null')"
        [ -z "$result_excerpt" ] && result_excerpt='null'
      fi
    fi

    push_incident "$(jq -n \
      --arg id "$id" \
      --arg src "$( [ "$kind" = "cron-stale" ] && echo cron || echo systemd )" \
      --arg surface "runners" \
      --arg summary "$summary" \
      --argjson item "$item" \
      --arg log "$log_tail" \
      --argjson commits "$commits" \
      --argjson rj "$result_excerpt" \
      '{incident_id:$id, source:$src, surface:$surface, summary:$summary,
        evidence:{
          log_tail:$log, result_json_path:null, result_json_excerpt:$rj,
          unit:$item, recent_commits:$commits
        }}')"
    i=$((i+1))
  done
}

# --- Detect: HTTP probes (project-defined liveness checks) -----------------
# Reads `[[medic.probes]]` from the project's config.toml. Each probe is a
# table with: name (str), url (str), expect_status (int, default 200),
# timeout_sec (int, default 10). Synthesizes an incident when the probe
# returns a status other than `expect_status`, including connection
# failures (curl emits 000). Catches outages that don't surface as
# `state == failed` on a local systemd unit — e.g. a clean SIGTERM that
# leaves the service `inactive (dead)`, or an upstream nginx 502 when
# the local Node process exited.
detect_scan_probes() {
  local n_probes
  n_probes="$(echo "$CFG_JSON" | jq '(.medic.probes // []) | length')"
  [ "$n_probes" = "0" ] && return

  echo "[medic] scan-probes: $n_probes configured" >> "$LOG_FILE"

  local i=0
  while [ "$i" -lt "$n_probes" ]; do
    local probe; probe="$(echo "$CFG_JSON" | jq -c ".medic.probes[$i]")"
    local p_name p_url p_expect p_timeout p_resolve
    p_name="$(jq -r '.name // ""' <<<"$probe")"
    p_url="$(jq -r '.url // ""' <<<"$probe")"
    p_expect="$(jq -r '.expect_status // 200' <<<"$probe")"
    p_timeout="$(jq -r '.timeout_sec // 10' <<<"$probe")"
    # Optional `resolve = "host:port:addr"` -> curl --resolve. Lets a probe hit
    # the real local serving stack when LAN->public-IP hairpin NAT is broken
    # (probes false-alarmed a healthy site for 12h+ on 2026-07-23; external
    # traffic was fine, only same-LAN curls got 000).
    p_resolve="$(jq -r '.resolve // ""' <<<"$probe")"

    if [ -z "$p_name" ] || [ -z "$p_url" ]; then
      echo "[medic] probe $i missing name/url; skipping" >> "$LOG_FILE"
      i=$((i+1)); continue
    fi

    # One connection blip is not an outage: a probe that misses is asked again
    # (retries, default 1; retry_delay_sec, default 3) and only a miss on every
    # attempt becomes an incident. A single curl 000 used to freeze a healthy
    # site's incident for the rest of the day.
    local p_retries p_retry_delay attempt=0
    p_retries="$(jq -r '.retries // 1' <<<"$probe")"
    p_retry_delay="$(jq -r '.retry_delay_sec // 3' <<<"$probe")"
    [[ "$p_retries" =~ ^[0-9]+$ ]] || p_retries=1
    [[ "$p_retry_delay" =~ ^[0-9]+$ ]] || p_retry_delay=3
    local status_code
    status_code="$(probe_http_status "$p_url" "$p_timeout" "$p_resolve")"
    while [ "$status_code" != "$p_expect" ] && [ "$attempt" -lt "$p_retries" ]; do
      attempt=$((attempt+1))
      echo "[medic] probe $p_name got $status_code, expected $p_expect — retry $attempt/$p_retries in ${p_retry_delay}s" >> "$LOG_FILE"
      sleep "$p_retry_delay"
      status_code="$(probe_http_status "$p_url" "$p_timeout" "$p_resolve")"
    done

    if [ "$status_code" = "$p_expect" ]; then
      echo "[medic] probe $p_name OK ($status_code)" >> "$LOG_FILE"
      mark_unit_pass "$p_name"
      i=$((i+1)); continue
    fi

    echo "[medic] probe $p_name UNHEALTHY: got $status_code, expected $p_expect" >> "$LOG_FILE"

    local id; id="$(stable_id "probe" "$p_name" "$DAY")"
    local cool; cool="$(state_get ".cooldowns[\"$id\"] // null")"
    if [ "$cool" != "null" ]; then
      echo "[medic] skip $p_name probe — cooldown active" >> "$LOG_FILE"
      i=$((i+1)); continue
    fi

    local summary
    summary="$p_name probe failed: GET $p_url -> $status_code (expected $p_expect)"

    push_incident "$(jq -n \
      --arg id "$id" \
      --arg src "probe" \
      --arg surface "runners" \
      --arg summary "$summary" \
      --arg name "$p_name" \
      --arg url "$p_url" \
      --arg got "$status_code" \
      --arg expect "$p_expect" \
      '{incident_id:$id, source:$src, surface:$surface, summary:$summary,
        evidence:{
          log_tail:"", result_json_path:null, result_json_excerpt:null,
          probe:{name:$name, url:$url, status_code:$got, expect_status:$expect}
        }}')"
    i=$((i+1))
  done
}

# --- Detect: runner success freshness (project-defined heartbeats) ---------
# Reads `[[medic.freshness]]` from the project's config.toml. Each entry:
#   name          (str)  — incident label
#   log           (str)  — project-relative path to the runner's last-run log
#   success_regex (str)  — marker the run writes on clean completion
#   max_age_hours (int)  — how old the log may be before the run counts as missed
#   grace_hours   (int, default 2) — how long a marker-less log may stay
#                  fresh before it counts as died-mid-flight (covers a run
#                  that is still in progress when medic ticks)
#
# Why this exists (real incident): cron fired on schedule but the
# runner aborted 4s in (auto-updater GC'd its pinned claude binary, then the
# PATH fallback died under cron's bare PATH). detect_scan_runners tracks the
# cron *firing* via ops.json ageSec — and its staleness gate is 10x the
# interval, i.e. 10 days for a daily job — so two consecutive silent
# failures looked perfectly healthy. This surface checks the run *finished*,
# not that it started.
detect_scan_freshness() {
  local n_checks
  n_checks="$(echo "$CFG_JSON" | jq '(.medic.freshness // []) | length')"
  [ "$n_checks" = "0" ] && return

  echo "[medic] scan-freshness: $n_checks configured" >> "$LOG_FILE"

  local i=0
  while [ "$i" -lt "$n_checks" ]; do
    local chk; chk="$(echo "$CFG_JSON" | jq -c ".medic.freshness[$i]")"
    local c_name c_log c_regex c_hours c_grace
    c_name="$(jq -r '.name // ""' <<<"$chk")"
    c_log="$(jq -r '.log // ""' <<<"$chk")"
    c_regex="$(jq -r '.success_regex // ""' <<<"$chk")"
    c_hours="$(jq -r '.max_age_hours // 30' <<<"$chk")"
    c_grace="$(jq -r '.grace_hours // 2' <<<"$chk")"

    if [ -z "$c_name" ] || [ -z "$c_log" ] || [ -z "$c_regex" ]; then
      echo "[medic] freshness $i missing name/log/success_regex; skipping" >> "$LOG_FILE"
      i=$((i+1)); continue
    fi

    local log_path="$PROJECT_DIR/$c_log"
    local reason=""
    local fresh_seen=0   # success marker actually present (not merely "in progress")
    if [ ! -f "$log_path" ]; then
      reason="last-run log missing ($c_log) — runner has never completed"
    else
      local log_mtime
      log_mtime="$(stat -c %Y "$log_path" 2>/dev/null || stat -f %m "$log_path" 2>/dev/null || date +%s)"
      local age_sec=$(( $(date +%s) - log_mtime ))
      if [ "$age_sec" -gt $(( c_hours * 3600 )) ]; then
        reason="last-run log is $((age_sec / 3600))h old (max ${c_hours}h) — run missed or silently dead"
      elif ! grep -qE "$c_regex" "$log_path"; then
        if [ "$age_sec" -gt $(( c_grace * 3600 )) ]; then
          reason="success marker absent $((age_sec / 3600))h after last write — run died mid-flight"
        fi
        # else: marker absent but log written < grace_hours ago — a run is
        # likely still in progress; skip this tick.
      else
        fresh_seen=1
      fi
    fi

    if [ -z "$reason" ]; then
      echo "[medic] freshness $c_name OK" >> "$LOG_FILE"
      [ "$fresh_seen" = "1" ] && mark_unit_pass "$c_name"
      i=$((i+1)); continue
    fi

    echo "[medic] freshness $c_name UNHEALTHY: $reason" >> "$LOG_FILE"

    local id; id="$(stable_id "freshness" "$c_name" "$DAY")"
    local cool; cool="$(state_get ".cooldowns[\"$id\"] // null")"
    if [ "$cool" != "null" ]; then
      echo "[medic] skip $c_name freshness — cooldown active" >> "$LOG_FILE"
      i=$((i+1)); continue
    fi

    local log_tail=""
    [ -f "$log_path" ] && log_tail="$(tail -200 "$log_path" 2>/dev/null || true)"

    local commits='[]'
    if [ -d "$PROJECT_DIR/.git" ]; then
      commits="$(cd "$PROJECT_DIR" && git log -5 --pretty=format:'{"sha":"%h","msg":"%s"}' 2>/dev/null \
        | jq -sc '.' 2>/dev/null || echo '[]')"
    fi

    push_incident "$(jq -n \
      --arg id "$id" \
      --arg src "freshness" \
      --arg surface "runners" \
      --arg summary "$c_name: $reason" \
      --argjson chk "$chk" \
      --arg log "$log_tail" \
      --argjson commits "$commits" \
      '{incident_id:$id, source:$src, surface:$surface, summary:$summary,
        evidence:{
          log_tail:$log, result_json_path:null, result_json_excerpt:null,
          freshness_check:$chk, recent_commits:$commits
        }}')"
    i=$((i+1))
  done
}

# --- Detect: project-defined drift checks -----------------------------------
# Reads `[[medic.checks]]` from the project's config.toml. Each entry:
#   name         (str) — incident label
#   cmd          (str) — bash command run from PROJECT_DIR; nonzero exit
#                        means drift detected. stdout's first line becomes
#                        the incident summary; stdout/stderr tails land in
#                        evidence verbatim so medic + the Signal note can
#                        quote the drift message.
#   timeout_sec  (int, default 30)
#   inconclusive_exit_code (optional whole number 1..123, e.g. 75) — the
#                        check could not gather evidence. Log the return code
#                        and leave the last pass and open incidents alone.
#                        0 is success. 124+ are reserved for wrapper errors
#                        and signals. Invalid settings retain normal handling.
#   restart_unit (str, optional) — user systemd unit medic may bounce if
#                        it classifies the incident `restart`. Lands in
#                        evidence as unit.name so the existing restart
#                        path resolves it. Omit for notify-only checks.
#
# Why this exists (real incident): the runtime can drift from repo
# HEAD without any unit going `failed` — a server-path commit lands but
# nobody restarts the app process ("PROD RESTART PENDING"), or the
# frontend auto-deployer silently skips on a dirty tree. Probes see a live
# process; freshness sees a completed run. Only a project-defined check
# can compare "what's running" against "what's at HEAD".
detect_scan_checks() {
  local n_checks
  n_checks="$(echo "$CFG_JSON" | jq '(.medic.checks // []) | length')"
  [ "$n_checks" = "0" ] && return

  echo "[medic] scan-checks: $n_checks configured" >> "$LOG_FILE"

  local i=0
  while [ "$i" -lt "$n_checks" ]; do
    local chk; chk="$(echo "$CFG_JSON" | jq -c ".medic.checks[$i]")"
    local c_name c_cmd c_timeout c_unit c_inconclusive
    c_name="$(jq -r '.name // ""' <<<"$chk")"
    c_cmd="$(jq -r '.cmd // ""' <<<"$chk")"
    c_timeout="$(jq -r '.timeout_sec // 30' <<<"$chk")"
    c_unit="$(jq -r '.restart_unit // ""' <<<"$chk")"

    if [ -z "$c_name" ] || [ -z "$c_cmd" ]; then
      echo "[medic] check $i missing name/cmd; skipping" >> "$LOG_FILE"
      i=$((i+1)); continue
    fi

    c_inconclusive="$(jq -r '
      if has("inconclusive_exit_code") then
        .inconclusive_exit_code |
        if type == "number" and . >= 1 and . <= 123 and . == floor then floor
        else "invalid" end
      else empty end' <<<"$chk")"
    if [ "$c_inconclusive" = "invalid" ]; then
      echo "[medic] check $c_name invalid inconclusive_exit_code (want a whole number 1..123); using normal exit handling" >> "$LOG_FILE"
    fi

    local err_file out rc
    err_file="$(mktemp)"
    out="$( ( cd "$PROJECT_DIR" && timeout "$c_timeout" bash -c "$c_cmd" ) 2>"$err_file" )"
    rc=$?
    local err; err="$(cat "$err_file")"; rm -f "$err_file"

    if [ "$rc" = "0" ]; then
      echo "[medic] check $c_name OK" >> "$LOG_FILE"
      mark_unit_pass "$c_name"
      i=$((i+1)); continue
    fi

    if [ "$rc" = "$c_inconclusive" ]; then
      echo "[medic] check $c_name evidence unavailable (exit=$rc)" >> "$LOG_FILE"
      i=$((i+1)); continue
    fi

    echo "[medic] check $c_name FAILED (exit=$rc)" >> "$LOG_FILE"

    local id; id="$(stable_id "check" "$c_name" "$DAY")"
    local cool; cool="$(state_get ".cooldowns[\"$id\"] // null")"
    if [ "$cool" != "null" ]; then
      echo "[medic] skip $c_name check — cooldown active" >> "$LOG_FILE"
      i=$((i+1)); continue
    fi

    local first_line out_tail err_tail
    first_line="$(head -1 <<<"$out")"
    out_tail="$(tail -40 <<<"$out")"
    err_tail="$(tail -40 <<<"$err")"

    local summary="$c_name check failed: $first_line"

    push_incident "$(jq -n \
      --arg id "$id" \
      --arg src "check" \
      --arg surface "runners" \
      --arg summary "$summary" \
      --arg name "$c_name" \
      --arg rc "$rc" \
      --arg out "$out_tail" \
      --arg err "$err_tail" \
      --arg unit "$c_unit" \
      '{incident_id:$id, source:$src, surface:$surface, summary:$summary,
        evidence:({
          log_tail:"", result_json_path:null, result_json_excerpt:null,
          check:{name:$name, exit_code:($rc|tonumber), stdout_tail:$out, stderr_tail:$err}
        } + (if $unit != "" then {unit:{name:$unit}} else {} end))}')"
    i=$((i+1))
  done
}

# --- Detect: scan chats surface (Phase 1.5 — gated by config) --------------
detect_scan_chats() {
  local db; db="$(echo "$CFG_JSON" | jq -r '.paths.db // empty')"
  [ -z "$db" ] && return
  local db_path="$PROJECT_DIR/$db"
  [ -f "$db_path" ] || return

  local watermark; watermark="$(state_get '.watermarks["chats.last_seen_created_at"] // ""')"
  local where=""
  [ -n "$watermark" ] && where="AND created_at > '$watermark'"

  # Pull the last 50 assistant rows past the watermark via python+sqlite3
  # (python's stdlib sqlite3 is always present; the sqlite3 CLI is not).
  local rows
  rows="$(python3 - "$db_path" "$watermark" <<'PY' 2>/dev/null || echo '[]'
import json, sqlite3, sys
db, wm = sys.argv[1], sys.argv[2]
conn = sqlite3.connect(db); conn.row_factory = sqlite3.Row
q = ("SELECT id, conversation_id, user_id, created_at, events_json "
     "FROM chat_messages WHERE role='assistant'")
args = []
if wm:
    q += " AND created_at > ?"; args.append(wm)
q += " ORDER BY created_at DESC LIMIT 50"
rows = [dict(r) for r in conn.execute(q, args).fetchall()]
print(json.dumps(rows))
PY
)"
  [ -z "$rows" ] && rows='[]'

  # For each row, check events_json for turn-level or tool-level errors.
  local errs
  errs="$(jq -c '
    [ .[] as $r
      | ($r.events_json | fromjson? // []) as $events
      | $events as $ev
      | (
          # Turn-level error
          ($ev[]? | select(.type=="result" and .is_error==true)
            | {handle:"turn", row:$r, evt:.}),
          # Tool-level error
          ($ev[]? | select(.type=="user")
            | (.message.content // [])[]
            | select(.type=="tool_result" and .is_error==true)
            | {handle:"tool", row:$r, evt:.})
        )
    ]' <<<"$rows" 2>/dev/null || echo '[]')"

  local n; n="$(jq 'length' <<<"$errs")"
  echo "[medic] scan-chats found $n chat error(s)" >> "$LOG_FILE"

  local i=0
  while [ "$i" -lt "$n" ]; do
    local item; item="$(jq -c ".[$i]" <<<"$errs")"
    local mid handle
    mid="$(jq -r '.row.id' <<<"$item")"
    handle="$(jq -r '.handle' <<<"$item")"
    local id; id="$(stable_id "$mid" "$handle")"

    local cool; cool="$(state_get ".cooldowns[\"$id\"] // null")"
    [ "$cool" != "null" ] && { i=$((i+1)); continue; }

    local summary; summary="chat $handle-error in message $mid"
    push_incident "$(jq -n \
      --arg id "$id" \
      --arg src "chat" \
      --arg surface "chats" \
      --arg summary "$summary" \
      --argjson item "$item" \
      '{incident_id:$id, source:$src, surface:$surface, summary:$summary,
        evidence:{chat_message_id:($item.row.id), chat_evt:$item.evt}}')"
    i=$((i+1))
  done

  # Advance watermark to the newest created_at in this batch (whether or
  # not it had an error — we don't want to re-scan it).
  local newest; newest="$(jq -r 'map(.created_at) | max // empty' <<<"$rows")"
  [ -n "$newest" ] && [ "$newest" != "null" ] && \
    state_set ".watermarks[\"chats.last_seen_created_at\"] = \"$newest\""
}

# Run detection per mode.
if [ "$MODE" = "post-run" ]; then
  detect_post_run
else
  detect_scan_runners
  detect_scan_probes
  detect_scan_freshness
  detect_scan_checks
  detect_scan_chats
fi

INCIDENTS_DETECTED="$(jq 'length' <<<"$CANDIDATES" 2>>"$LOG_FILE")" || INCIDENTS_DETECTED=""
if [ -z "$INCIDENTS_DETECTED" ]; then
  # Accumulator corrupted despite the push_incident guards — treat as a
  # medic-internal error, not "no incidents" (which would hide the
  # original failure that triggered us).
  echo "[medic] FATAL: \$CANDIDATES is not valid JSON; writing error result" >> "$LOG_FILE"
  jq -n --arg ts "$(now_iso)" --arg mode "$MODE" '{
    pass: false, mode: $mode, timestamp: $ts,
    incidents_detected: 0, incidents_classified: [],
    actions_taken: [], build_invocations: 0,
    build_lock_contention: 0, daily_cap_hit: false,
    errors: ["medic runner: incident accumulator corrupted (invalid JSON)"]
  }' > "$RESULT_FILE"
  exit 1
fi
echo "[medic] detect: $INCIDENTS_DETECTED candidate(s)" >> "$LOG_FILE"

# Persist current incident set for debugging / dashboard.
echo "$CANDIDATES" | jq '.' > "$INCIDENTS_FILE"

# ---------- close incidents whose unit has recovered -------------------------
# An incident (open or frozen) is over once its own unit has a finished pass
# newer than the incident. Say so, instead of leaving it "frozen for the
# owner" until the cooldown runs out. Then remember which unit each incident
# in this run belongs to, for the scans that follow.
if [ "$DRY_RUN" -eq 0 ]; then
  while IFS=$'\t' read -r rec_id rec_unit rec_at; do
    [ -n "$rec_id" ] || continue
    echo "[medic] incident ${rec_id:0:8} resolved — $rec_unit passed at $rec_at" >> "$LOG_FILE"
    [ -x "$LOG_EVENT" ] && "$LOG_EVENT" "$SVC" medic.incident.resolved \
      incident_id="$rec_id" project="$PROJECT_NAME" via="unit_recovered" \
      unit="$rec_unit" passed_at="$rec_at" || true
  done < <(incident_recovered "$STATE_FILE" "$RESULT_DIR")
  REC_FALLBACK=""
  [ "$MODE" = "post-run" ] && \
    REC_FALLBACK="$(incident_source_unit)"
  incident_track "$STATE_FILE" "$INCIDENTS_FILE" "$(now_iso)" "$REC_FALLBACK"
fi

# ---------- revalidate open incident-repair proposals -----------------------
# [medic] resolve_recovered_repairs (default false = today's behaviour). Before
# this scan asks the owner for anything, re-check every open, undecided repair
# proposal against current evidence and close the ones that no longer hold:
# the unit has passed since, the owner already ruled on that unit, or it is a
# second row for the same unit. See mentat_retire_stale. Positive evidence
# only: a unit merely absent from this scan (cooldown, ops.json lag) proves
# nothing.
REPAIR_HOLD_HOURS="$(jq_from_json "$CFG_JSON" -r '.medic.repair_decision_hold_hours // 0')"
if [ "$MODE" = "scan" ] && [ "$DRY_RUN" -eq 0 ] && \
   [ "$REVALIDATE_REPAIRS" = "true" ]; then
  REVAL_DESIGN_SVC="$PROJECT_NAME-$(role_display design "$CFG_JSON")"
  REVAL_RESULT="$RESULT_DIR/$REVAL_DESIGN_SVC-result.json"
  if [ -s "$REVAL_RESULT" ]; then
    REVAL_ROLE_UNITS='{}'
    for reval_role in design build release medic scribe; do
      REVAL_ROLE_UNITS="$(jq -c --arg r "$reval_role" \
        --arg u "$PROJECT_NAME-$(role_display "$reval_role" "$CFG_JSON")" \
        '. + {($r): $u}' <<<"$REVAL_ROLE_UNITS")"
    done
    # A row keyed on the bare source ("incident-repair:freshness") predates
    # per-check keys; it is unambiguous only when one such check is configured.
    for reval_kind in freshness checks probes; do
      if [ "$(jq_from_json "$CFG_JSON" -r --arg k "$reval_kind" '(.medic[$k] // []) | length')" = "1" ]; then
        case "$reval_kind" in checks) reval_src=check ;; probes) reval_src=probe ;; *) reval_src=freshness ;; esac
        REVAL_ROLE_UNITS="$(jq -c --arg k "$reval_src" \
          --arg u "$(jq_from_json "$CFG_JSON" -r --arg k "$reval_kind" '.medic[$k][0].name // ""')" \
          'if $u == "" then . else . + {($k): $u} end' <<<"$REVAL_ROLE_UNITS")"
      fi
    done
    while IFS=$'\t' read -r reval_id reval_status reval_reason reval_unit; do
      [ -n "$reval_id" ] || continue
      echo "[medic] proposal $reval_id -> $reval_status ($reval_reason, $reval_unit)" >> "$LOG_FILE"
      [ -x "$LOG_EVENT" ] && QUARTET_ROLE=design "$LOG_EVENT" "$REVAL_DESIGN_SVC" \
        design.proposal.resolved project="$PROJECT_NAME" proposal_id="$reval_id" \
        status="$reval_status" reason="$reval_reason" unit="$reval_unit" tokens=0 || true
    done < <(mentat_retire_stale "$REVAL_RESULT" "$RESULT_DIR" \
      "$PROJECT_DIR/data/decisions.jsonl" "$STATE_FILE" "$REVAL_ROLE_UNITS")
  fi
fi

# ---------- short-circuit when nothing to triage ----------------------------
if [ "$INCIDENTS_DETECTED" -eq 0 ]; then
  jq -n --arg ts "$(now_iso)" --arg mode "$MODE" '{
    pass: true, mode: $mode, timestamp: $ts,
    incidents_detected: 0, incidents_classified: [],
    actions_taken: [], build_invocations: 0,
    build_lock_contention: 0, daily_cap_hit: false, errors: []
  }' > "$RESULT_FILE"
  JOB_DUR=$(( $(date +%s) - JOB_START ))
  [ -x "$LOG_EVENT" ] && "$LOG_EVENT" "$SVC" job.end \
    mode="$MODE" status="ok" duration_s="$JOB_DUR" \
    incidents=0 || true
  echo "[medic] no incidents; exiting clean" >> "$LOG_FILE"
  exit 0
fi

# ---------- daily token budget gate (D-O1: caps are token-based) ------------
BUDGET_TOKENS="$(jq_from_json "$CFG_JSON" -r '.medic.budget_tokens_daily // 1000000')"
[[ "$BUDGET_TOKENS" =~ ^[0-9]+$ ]] || BUDGET_TOKENS=1000000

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
  # Scanning already happened (probes/checks stay ungated); only the model
  # spend is blocked. One page, one skip event, clean exit.
  echo "[medic] skip classify: daily token budget reached ($TOKENS_USED >= $BUDGET_TOKENS), $INCIDENTS_DETECTED incident(s) pending" >> "$LOG_FILE"
  [ -x "$LOG_EVENT" ] && "$LOG_EVENT" "$SVC" medic.skipped \
    reason=budget tokens_used="$TOKENS_USED" budget="$BUDGET_TOKENS" \
    incidents="$INCIDENTS_DETECTED" || true
  BUDGET_EPISODE="$(agent_episode "$PROJECT_NAME" "$ROLE" "$MODE" budget "")"
  quartet_notify --class routine --episode "$BUDGET_EPISODE" \
    "$DISPLAY_TITLE $PROJECT_NAME (budget)" \
    "over daily token budget ($TOKENS_USED/$BUDGET_TOKENS); $INCIDENTS_DETECTED incident(s) unclassified until tomorrow" || true
  jq -n --arg ts "$(now_iso)" --arg mode "$MODE" --argjson n "$INCIDENTS_DETECTED" '{
    pass: true, mode: $mode, timestamp: $ts,
    incidents_detected: $n, incidents_classified: [],
    actions_taken: [], build_invocations: 0,
    build_lock_contention: 0, daily_cap_hit: false,
    errors: ["daily token budget reached; classification skipped"]
  }' > "$RESULT_FILE"
  JOB_DUR=$(( $(date +%s) - JOB_START ))
  [ -x "$LOG_EVENT" ] && "$LOG_EVENT" "$SVC" job.end \
    mode="$MODE" status="skipped" reason="budget" duration_s="$JOB_DUR" \
    tokens_used="$TOKENS_USED" budget="$BUDGET_TOKENS" \
    incidents="$INCIDENTS_DETECTED" || true
  exit 0
fi

# ---------- classify: invoke claude with role.md + medic.md + incidents -----
RUN_CONTEXT="$(jq -n \
  --arg mode "$MODE" \
  --arg name "$PROJECT_NAME" \
  --arg dir "$PROJECT_DIR" \
  --arg today "$DAY" \
  --argjson cfg "$CFG_JSON" \
  --argjson incs "$CANDIDATES" \
  --slurpfile state "$STATE_FILE" \
  '{mode:$mode, project_name:$name, project_dir:$dir, today:$today,
    config:$cfg, state:$state[0], incidents:$incs}')"

PROMPT="$(cat "$MEDIC_PROMPT_ROLE")

---

$(cat "$MEDIC_PROMPT_PROJECT")

---

RUN CONTEXT (write your classified result to $RESULT_FILE — JSON only, no prose):

$RUN_CONTEXT"

MODEL="${MEDIC_MODEL:-sonnet}"
HARNESS="${MEDIC_HARNESS:-claude}"
PROVIDER="${MEDIC_PROVIDER:-}"

echo "[medic] invoking claude (model=$MODEL incidents=$INCIDENTS_DETECTED tokens_today=$TOKENS_USED/$BUDGET_TOKENS)" >> "$LOG_FILE"

# Wipe any stale result.json so we can detect non-write.
: > "$RESULT_FILE"

# timeout replaces the retired per-invocation dollar ceiling as the runaway
# guard; the json envelope gives real token usage for the daily gate.
spawn_model --harness "$HARNESS" --model "$MODEL" --provider "$PROVIDER" \
  --prompt "$PROMPT" --log "$LOG_FILE" --timeout 900 --skip-perms --json
CLAUDE_OUT="$SPAWN_RAW"; CLAUDE_EXIT="$SPAWN_RC"; TOKENS="$SPAWN_TOKENS"

# Keep the operator debug trail the text mode used to provide.
printf '%s\n' "$SPAWN_TEXT" >> "$LOG_FILE" 2>/dev/null || true

if [ ! -s "$RESULT_FILE" ]; then
  echo "[medic] claude did not write result file (exit=$CLAUDE_EXIT)" >> "$LOG_FILE"
  jq -n --arg ts "$(now_iso)" --arg mode "$MODE" --arg err "claude wrote no result" '{
    pass: false, mode: $mode, timestamp: $ts,
    incidents_detected: '"$INCIDENTS_DETECTED"',
    incidents_classified: [], actions_taken: [],
    build_invocations: 0, build_lock_contention: 0,
    daily_cap_hit: false, errors: [$err]
  }' > "$RESULT_FILE"
  if [ -n "$ORIGIN_EPISODE" ]; then
    NO_RESULT_EPISODE="$ORIGIN_EPISODE"
  else
    NO_RESULT_IDS="$(jq -r 'map(.incident_id) | sort | join(",")' <<<"$CANDIDATES")"
    NO_RESULT_EPISODE="$(agent_episode "$PROJECT_NAME" "$ROLE" "$MODE" \
      "classifier_no_result:$NO_RESULT_IDS" "")"
  fi
  quartet_notify --class actionable --episode "$NO_RESULT_EPISODE" \
    "$DISPLAY_TITLE ($PROJECT_NAME) FAILED" \
    "Medic detected $INCIDENTS_DETECTED incident(s) but claude did not classify. See $LOG_FILE."
  [ -x "$LOG_EVENT" ] && "$LOG_EVENT" "$SVC" job.end \
    mode="$MODE" status="fail" exit_code="$CLAUDE_EXIT" tokens="$TOKENS" || true
  exit 1
fi

# ---------- act: dispatch each classified incident --------------------------
N_CLASS="$(jq '.incidents_classified | length' "$RESULT_FILE")"
echo "[medic] claude classified $N_CLASS incident(s)" >> "$LOG_FILE"

ACTIONS_TAKEN='[]'
BUILD_INVOCATIONS=0
BUILD_LOCK_CONTENTION=0
CAP_HIT=false

# Helper: append an action record into ACTIONS_TAKEN.
push_action() {
  ACTIONS_TAKEN="$(jq --argjson obj "$1" '. + [$obj]' <<<"$ACTIONS_TAKEN")"
}

# Helper: emit medic.* event with the shared incident_id key.
emit() {
  # emit <event> <incident_id> [extra_kv...]
  local ev="$1"; shift
  local iid="$1"; shift
  [ -x "$LOG_EVENT" ] && "$LOG_EVENT" "$SVC" "$ev" \
    incident_id="$iid" project="$PROJECT_NAME" "$@" || true
}

# One consolidated per-incident event (mentat:aurora:d23e2f48): probe name,
# HTTP status, and the mitigation action actually taken ride together so the
# design collectors can surface verbatim incidents instead of a bare count.
# probe/http_status are empty for non-probe (cron/systemd/post-run) sources.
emit_incident_detail() {
  # emit_incident_detail <iid> <probe_name> <http_status> <summary>
  local iid="$1" pn="$2" hs="$3" sm="$4" act_taken
  act_taken="$(jq -r --arg iid "$iid" \
    '[.[] | select(.incident_id==$iid)] | (last // {}) |
     [(.action // "none"), (.outcome // empty)] | join(":")' <<<"$ACTIONS_TAKEN")"
  emit medic.incident "$iid" probe="$pn" http_status="$hs" \
    restart_action="$act_taken" summary="$sm"
}

# A failed unit stays failed after its repair is proposed. Without a cooldown
# every scan tick pays to classify the same incident again.
freeze_handled_repair() {
  # freeze_handled_repair <incident_id>
  [ "$FREEZE_PROPOSED_REPAIRS" = "true" ] || return 0
  local until_ts
  until_ts="$(utc_after_seconds 86400)"
  state_set ".cooldowns[\"$1\"] = {\"frozen_until\":\"$until_ts\",\"reason\":\"repair_proposed\"}"
  emit medic.incident.frozen "$1" frozen_until="$until_ts" reason="repair_proposed"
}

# Iterate classified incidents.
i=0
while [ "$i" -lt "$N_CLASS" ]; do
  inc="$(jq -c ".incidents_classified[$i]" "$RESULT_FILE")"

  # A known Claude weekly-limit incident is an external, self-resolving
  # condition. When the project opts in, deterministically override the model
  # before telemetry or dispatch. Only the classifier's bounded summary and
  # hypothesis are inspected; incident identity and all other fields remain.
  if [ "$WEEKLY_LIMIT_CLASSIFICATION" = "true" ]; then
    bounded_classification_text="$(jq -r \
      '[.incident_summary // "", .hypothesis // ""] | join("\n")' <<<"$inc")"
    if incident_is_weekly_claude_limit "$bounded_classification_text"; then
      inc="$(jq -c '.class = "rate_limit" | .action = "skip"' <<<"$inc")"
      classified_tmp="$(mktemp "$RESULT_DIR/.medic-classified.XXXXXX")"
      if jq --argjson idx "$i" --argjson inc "$inc" \
          '.incidents_classified[$idx] = $inc' "$RESULT_FILE" >"$classified_tmp"; then
        mv "$classified_tmp" "$RESULT_FILE"
      else
        rm -f "$classified_tmp"
        echo "[medic] FATAL: could not persist rate_limit classification" >>"$LOG_FILE"
        exit 1
      fi
    fi
  fi

  iid="$(jq -r '.incident_id' <<<"$inc")"
  cls="$(jq -r '.class' <<<"$inc")"
  act="$(jq -r '.action' <<<"$inc")"
  surface="$(jq -r '.surface' <<<"$inc")"
  source="$(jq -r '.source' <<<"$inc")"
  summary="$(jq -r '.incident_summary // .hypothesis // ""' <<<"$inc")"
  notify_episode="$iid"
  [ -n "$ORIGIN_EPISODE" ] && notify_episode="$ORIGIN_EPISODE"

  # Per-incident detail: probe name + HTTP status. Classification output may
  # strip evidence, so fall back to the detected-incidents file by id.
  probe_name="$(jq -r '.evidence.probe.name // empty' <<<"$inc")"
  http_status="$(jq -r '.evidence.probe.status_code // empty' <<<"$inc")"
  if [ -z "$probe_name" ] && [ -f "$INCIDENTS_FILE" ]; then
    probe_name="$(jq -r --arg iid "$iid" \
      '.[] | select(.incident_id==$iid) | .evidence.probe.name // empty' "$INCIDENTS_FILE" | head -1)"
    http_status="$(jq -r --arg iid "$iid" \
      '.[] | select(.incident_id==$iid) | .evidence.probe.status_code // empty' "$INCIDENTS_FILE" | head -1)"
  fi

  emit medic.incident.detected "$iid" source="$source" surface="$surface" \
    summary="$summary" probe="$probe_name" http_status="$http_status"
  emit medic.incident.classified "$iid" class="$cls" action="$act" \
    probe="$probe_name" http_status="$http_status"

  # Honor dry-run: classify-only, no side effects.
  if [ "$DRY_RUN" -eq 1 ]; then
    push_action "$(jq -n --arg iid "$iid" --arg act "$act" \
      '{incident_id:$iid, action:$act, outcome:"dry-run"}')"
    emit_incident_detail "$iid" "$probe_name" "$http_status" "$summary"
    i=$((i+1)); continue
  fi

  case "$cls" in
    rate_limit)
      push_action "$(jq -n --arg iid "$iid" \
        '{incident_id:$iid, action:"skip", outcome:"rate_limit"}')"
      ;;

    duplicate)
      push_action "$(jq -n --arg iid "$iid" '{incident_id:$iid, action:"skip", outcome:"duplicate"}')"
      ;;

    forbidden|infra|cap_hit)
      [ "$cls" = "cap_hit" ] && CAP_HIT=true
      quartet_notify --class actionable --episode "$notify_episode" \
        "$DISPLAY_TITLE $PROJECT_NAME ($cls)" \
        "Incident: $summary"$'\n'"Action: notify-only ($cls)."
      # Freeze for 24h (cooldown).
      until_ts="$(utc_after_seconds 86400)"
      state_set ".cooldowns[\"$iid\"] = {\"frozen_until\":\"$until_ts\",\"reason\":\"$cls\"}"
      emit medic.incident.frozen "$iid" frozen_until="$until_ts" reason="$cls"
      push_action "$(jq -n --arg iid "$iid" --arg cls "$cls" \
        '{incident_id:$iid, action:"freeze", outcome:$cls}')"
      ;;

    transient)
      echo "[medic] $iid transient — sleep 30, recheck" >> "$LOG_FILE"
      sleep 30
      # Recheck is best-effort: re-detect runners and see if this id reappears.
      RECHECK='[]'
      detect_scan_runners >/dev/null 2>&1 || true
      RECHECK="$CANDIDATES"
      still="$(jq --arg iid "$iid" '[.[] | select(.incident_id==$iid)] | length' <<<"$RECHECK")"
      if [ "$still" = "0" ]; then
        emit medic.incident.resolved "$iid" via="retry"
        push_action "$(jq -n --arg iid "$iid" '{incident_id:$iid, action:"retry", outcome:"resolved"}')"
      else
        # Promote to notify; don't loop again — AND record a cooldown so the
        # NEXT scan tick doesn't re-notify the same still-failing incident. This
        # is the sole notify path that historically set no cooldown (the
        # 2026-07-24 alert storm); every sibling class freezes after notifying.
        # The id rolls at UTC midnight, so a persistent failure re-alerts once
        # per day, matching restart's one-per-UTC-day policy.
        quartet_notify --class actionable --episode "$notify_episode" \
          "$DISPLAY_TITLE $PROJECT_NAME (transient→stuck)" \
          "Retry didn't clear: $summary"
        push_action "$(jq -n --arg iid "$iid" '{incident_id:$iid, action:"retry", outcome:"still_failing"}')"
        until_ts="$(utc_after_seconds 86400)"
        state_set ".cooldowns[\"$iid\"] = {\"frozen_until\":\"$until_ts\",\"reason\":\"transient_stuck\"}"
        emit medic.incident.frozen "$iid" frozen_until="$until_ts" reason="transient_stuck"
      fi
      ;;

    restart)
      if [ "$RESTART_SYSTEMD" = "true" ]; then
        unit="$(jq -r '.evidence.unit.name // empty' <<<"$inc")"
        if [ -z "$unit" ]; then
          # Fallback: try matching incidents file.
          unit="$(jq -r --arg iid "$iid" '.[] | select(.incident_id==$iid) | .evidence.unit.name // empty' "$INCIDENTS_FILE")"
        fi
        if [ -n "$unit" ]; then
          echo "[medic] systemctl --user restart $unit" >> "$LOG_FILE"
          systemctl --user restart "$unit" >> "$LOG_FILE" 2>&1
          rc=$?
          outcome=$([ "$rc" = "0" ] && echo "ok" || echo "fail")
          emit medic.action.restart "$iid" unit="$unit" outcome="$outcome"
          if [ "$outcome" = "fail" ]; then
            quartet_notify --class urgent --episode "$notify_episode" \
              "$DISPLAY_TITLE $PROJECT_NAME (restart failed)" \
              "Incident: $summary"$'\n'"systemctl restart $unit failed."
          fi
          push_action "$(jq -n --arg iid "$iid" --arg u "$unit" --arg o "$outcome" \
            '{incident_id:$iid, action:"restart", unit:$u, outcome:$o}')"
        elif [ -n "$RESTART_CMD" ]; then
          # No local user-unit to bounce (e.g. a probe-surface outage):
          # run the project-defined restart command. cwd = PROJECT_DIR so
          # relative paths resolve. Policy: auto-restart THEN alert, then a
          # one-per-UTC-day cooldown so a hard-down service doesn't
          # restart-storm every tick (the probe incident_id rolls over
          # daily, so detection resumes tomorrow).
          echo "[medic] restart_cmd: $RESTART_CMD (cwd=$PROJECT_DIR)" >> "$LOG_FILE"
          ( cd "$PROJECT_DIR" && eval "$RESTART_CMD" ) >> "$LOG_FILE" 2>&1
          rc=$?
          outcome=$([ "$rc" = "0" ] && echo "ok" || echo "fail")
          emit medic.action.restart "$iid" via="restart_cmd" outcome="$outcome"
          if [ "$outcome" = "fail" ]; then restart_class="urgent"; else restart_class="routine"; fi
          quartet_notify --class "$restart_class" --episode "$notify_episode" \
            "$DISPLAY_TITLE $PROJECT_NAME (restart)" \
            "Incident: $summary"$'\n'"Ran restart_cmd → $outcome. Re-fire suppressed until tomorrow (UTC)."
          until_ts="$(utc_after_seconds 86400)"
          state_set ".cooldowns[\"$iid\"] = {\"frozen_until\":\"$until_ts\",\"reason\":\"restart_cmd\"}"
          emit medic.incident.frozen "$iid" frozen_until="$until_ts" reason="restart_cmd"
          push_action "$(jq -n --arg iid "$iid" --arg o "$outcome" \
            '{incident_id:$iid, action:"restart", via:"restart_cmd", outcome:$o}')"
        else
          push_action "$(jq -n --arg iid "$iid" '{incident_id:$iid, action:"restart", outcome:"no_unit_name"}')"
        fi
      else
        push_action "$(jq -n --arg iid "$iid" '{incident_id:$iid, action:"restart", outcome:"disabled_by_config"}')"
      fi
      ;;

    regression)
      # D-L15 — incident repair no longer escalates to the build agent (that
      # side-door is retired). Medic writes an IMMEDIATE incident-repair
      # proposal into the design loop's result file (mentat → helldiver via
      # the dispatch), pages once, and lets the owner stamp it. This is a
      # deterministic write: no build lock, no model spend, no merge. The
      # restart/revert MITIGATION classes above are untouched — suk still
      # restarts/reverts immediately; only the CODE FIX is rerouted.
      if [ "$DAILY_USED" -ge "$DAILY_CAP" ]; then
        CAP_HIT=true
        quartet_notify --class actionable --episode "$notify_episode" \
          "$DISPLAY_TITLE $PROJECT_NAME (cap_hit)" \
          "Daily incident-repair cap ($DAILY_CAP) reached. Notify-only: $summary"
        push_action "$(jq -n --arg iid "$iid" \
          '{incident_id:$iid, action:"propose_repair", outcome:"cap_hit"}')"
        freeze_handled_repair "$iid"
        emit_incident_detail "$iid" "$probe_name" "$http_status" "$summary"
        i=$((i+1)); continue
      fi

      # Resolve the design display + the mentat result file it merges into.
      # Legacy configs (no [names]) resolve design→"design"; a spacetime
      # theme resolves design→"mentat".
      DESIGN_DISPLAY="$(role_display design "$CFG_JSON")"
      DESIGN_SVC="$PROJECT_NAME-$DESIGN_DISPLAY"
      MENTAT_RESULT="$RESULT_DIR/$DESIGN_SVC-result.json"

      # Assemble the incident-repair proposal from the classified incident.
      HYPO="$(jq -r '.hypothesis // ""' <<<"$inc")"
      # Evidence gate: a hypothesis is only as good as the evidence medic
      # captured. When the detected incident has no log tail AND no result
      # excerpt AND no drift/probe/check payload, the classifier had nothing
      # to read, so its hypothesis is invention (it once re-proposed a fixed
      # stories-feed failure three times). Discard it; say so.
      EV_THIN="$(jq -r --arg iid "$iid" '
        [.[] | select(.incident_id==$iid)] | (first // {}) | .evidence // {} |
        if ((.log_tail // "") == "" and (.result_json_excerpt == null)
            and (.check == null) and (.probe == null)) then "yes" else "no" end
      ' "$INCIDENTS_FILE" 2>/dev/null || echo yes)"
      SEVERITY="high"
      if [ "$EV_THIN" = "yes" ]; then
        HYPO="EVIDENCE-THIN: medic captured no log tail or result for this incident, so the classifier hypothesis was discarded as unverifiable. Reproduce the failure (read the unit's journal / the runner's last-run log) before acting. Classifier guess was: $HYPO"
      fi
      # Dedup key: one open incident-repair per failing unit/source, not per
      # LLM-worded title (titles differ every run, so title dedup never fired).
      # A post-run incident carries no evidence.unit (it names the ROLE that
      # failed) and the classifier's `source` is model-worded. Falling back to
      # that keyed the same red unit twice - "incident-repair:release" from
      # post-run, "incident-repair:<project>-<display>" from the next scan -
      # so every failure opened two proposals. Resolve the role to its unit.
      DEDUP_FALLBACK="$source"
      [ "$MODE" = "post-run" ] && \
        DEDUP_FALLBACK="$(incident_source_unit)"
      DEDUP_KEY="incident-repair:$(jq -r --arg iid "$iid" --arg src "$DEDUP_FALLBACK" '
        [.[] | select(.incident_id==$iid)] | (first // {}) |
        (.evidence.unit.name // .evidence.check.name // .evidence.probe.name
         // .evidence.freshness_check.name // $src)
      ' "$INCIDENTS_FILE" 2>/dev/null || echo "$DEDUP_FALLBACK")"
      REPAIR_PROPOSAL="$(jq -cn \
        --arg title "$summary" \
        --arg rationale "${HYPO:-$summary}" \
        --argjson inc "$inc" \
        --arg scope "$surface" \
        --arg sev "$SEVERITY" \
        --arg dk "$DEDUP_KEY" \
        '{type:"incident-repair", title:$title, rationale:$rationale,
          evidence:($inc|tostring), suggested_scope:$scope, severity:$sev,
          dedup_key:$dk}')"

      # Deterministic merge (dedup by title OR dedup_key against proposals
      # the owner has not decided yet). Empty id => already open => no
      # re-page, no double count.
      # [medic] repair_decision_hold_hours (default 0 = today's behaviour):
      # hours a verdict keeps covering the same unit, so a still-red unit does
      # not re-open the repair the owner just approved or denied. A pass seen
      # since the verdict (tracked by the revalidation above) lifts the hold.
      PROPOSAL_ID="$(mentat_merge_proposal "$MENTAT_RESULT" "$PROJECT_NAME" \
        "$(now_iso)" "$REPAIR_PROPOSAL" "$PROJECT_DIR/data/decisions.jsonl" \
        "$REPAIR_HOLD_HOURS" \
        "$(state_get ".unit_last_pass[\"${DEDUP_KEY#incident-repair:}\"] // \"\"")")"
      MERGE_RC=$?
      if [ -z "$PROPOSAL_ID" ]; then
        echo "[medic] incident-repair already open for '$summary' — dedup" >> "$LOG_FILE"
        push_action "$(jq -n --arg iid "$iid" \
          '{incident_id:$iid, action:"propose_repair", outcome:"duplicate"}')"
        # A failed write also yields no id; leave that one retryable.
        [ "$MERGE_RC" -eq 0 ] && freeze_handled_repair "$iid"
        i=$((i+1)); continue
      fi

      # Emit the proposal-opened event AS design (role + svc = design),
      # tokens:0 — this is a deterministic write, not a model spend.
      [ -x "$LOG_EVENT" ] && QUARTET_ROLE=design "$LOG_EVENT" "$DESIGN_SVC" \
        design.proposal.opened project="$PROJECT_NAME" proposal_id="$PROPOSAL_ID" \
        type="incident-repair" severity="high" tokens=0 || true

      # One page — the dispatch is where a human stamps it.
      quartet_notify --class actionable --episode "$notify_episode" \
        "$DISPLAY_TITLE $PROJECT_NAME (incident-repair)" \
        "incident-repair proposed: $summary — awaiting stamp in the dispatch"

      DAILY_USED=$((DAILY_USED + 1))
      state_set ".daily_escalations[\"$DAY\"] = $DAILY_USED"

      emit medic.incident.repair_proposed "$iid" proposal_id="$PROPOSAL_ID" severity="high"
      freeze_handled_repair "$iid"
      push_action "$(jq -n --arg iid "$iid" --arg pid "$PROPOSAL_ID" \
        '{incident_id:$iid, action:"propose_repair", outcome:"proposed", proposal_id:$pid}')"

      # [explain] required: this proposal is a request to the owner, and the
      # classifier wrote it for the next agent. One single-purpose writer call
      # produces the owner's version, held to the same lint as a design
      # proposal's. It runs after the page and the bookkeeping above, so a slow
      # model never delays either. Only a NEW proposal reaches here, so a unit
      # that stays red is explained once. Never fatal: without one the
      # proposal still stands and the event says outcome=missing.
      if [ "$EXPLAIN_REQUIRED" = "true" ]; then
        REPAIR_ASK="$(jq -cn --arg project "$PROJECT_NAME" --arg about "$EXPLAIN_ABOUT" \
          --argjson p "$REPAIR_PROPOSAL" --arg thin "$EV_THIN" --arg iid "$iid" \
          --slurpfile detected "$INCIDENTS_FILE" \
          '{project:$project, about:$about,
            kind:"repair request from the on-call crew, the watcher that checks every few minutes for things that broke",
            title:$p.title, what_failed:$p.suggested_scope, likely_cause:$p.rationale,
            cause_confirmed:false, evidence_captured:($thin != "yes"),
            classified:($p.evidence | .[0:1500]),
            detected:(([$detected[0][]? | select(.incident_id == $iid)] | first // {})
                      | tostring | .[0:1500])}' 2>/dev/null)"
        [ -n "$REPAIR_ASK" ] || REPAIR_ASK="$REPAIR_PROPOSAL"
        if explain_write "$REPAIR_ASK" --title "$summary" --names "$EXPLAIN_NAMES" \
            --attempts "$EXPLAIN_ATTEMPTS" --model "$MODEL" --harness "$HARNESS" \
            --provider "$PROVIDER" --log "$LOG_FILE" --timeout 180 \
          && explain_store "$MENTAT_RESULT" "$PROPOSAL_ID" "$EXPLAIN_JSON"; then
          REPAIR_EXPLAIN="written"
        else
          REPAIR_EXPLAIN="missing"
          echo "[medic] no acceptable explanation for $PROPOSAL_ID: $(tr '\n' ' ' <<<"${EXPLAIN_ERRORS:-}")" >> "$LOG_FILE"
        fi
        [[ "$TOKENS" =~ ^[0-9]+$ ]] || TOKENS=0
        TOKENS=$(( TOKENS + ${EXPLAIN_TOKENS:-0} ))
        [ -x "$LOG_EVENT" ] && QUARTET_ROLE=design "$LOG_EVENT" "$DESIGN_SVC" \
          design.proposal.explained project="$PROJECT_NAME" proposal_id="$PROPOSAL_ID" \
          outcome="$REPAIR_EXPLAIN" || true
      fi
      ;;

    *)
      echo "[medic] unknown class '$cls' for $iid; skipping" >> "$LOG_FILE"
      push_action "$(jq -n --arg iid "$iid" --arg cls "$cls" \
        '{incident_id:$iid, action:"unknown", outcome:$cls}')"
      ;;
  esac
  emit_incident_detail "$iid" "$probe_name" "$http_status" "$summary"
  i=$((i+1))
done

# ---------- write final result.json + emit job.end --------------------------
FINAL="$(jq -n \
  --arg ts "$(now_iso)" \
  --arg mode "$MODE" \
  --argjson detected "$INCIDENTS_DETECTED" \
  --slurpfile classified "$RESULT_FILE" \
  --argjson actions "$ACTIONS_TAKEN" \
  --argjson b_inv "$BUILD_INVOCATIONS" \
  --argjson b_lock "$BUILD_LOCK_CONTENTION" \
  --argjson cap "$CAP_HIT" \
  '{pass:true, mode:$mode, timestamp:$ts,
    incidents_detected:$detected,
    incidents_classified:$classified[0].incidents_classified,
    actions_taken:$actions,
    build_invocations:$b_inv,
    build_lock_contention:$b_lock,
    daily_cap_hit:$cap,
    errors: ($classified[0].errors // [])}')"
echo "$FINAL" > "$RESULT_FILE"

JOB_DUR=$(( $(date +%s) - JOB_START ))
# A nonzero claude exit with a usable result is a PARTIAL run (e.g. the
# runaway timeout fired after the result was written) — never report it ok.
JOB_STATUS="ok"
[ "${CLAUDE_EXIT:-0}" -ne 0 ] && JOB_STATUS="partial"
[ -x "$LOG_EVENT" ] && "$LOG_EVENT" "$SVC" job.end \
  mode="$MODE" status="$JOB_STATUS" duration_s="$JOB_DUR" \
  incidents="$INCIDENTS_DETECTED" \
  build_invocations="$BUILD_INVOCATIONS" \
  cap_hit="$CAP_HIT" tokens="$TOKENS" claude_exit="$CLAUDE_EXIT" || true

echo "[medic] done — incidents=$INCIDENTS_DETECTED build=$BUILD_INVOCATIONS" >> "$LOG_FILE"
exit 0
