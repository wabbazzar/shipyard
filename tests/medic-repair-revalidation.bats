#!/usr/bin/env bats
#
# medic-repair-revalidation.bats -- incident-repair proposals stop repeating
# and stop outliving the failure they describe:
#   * one dedup key per failing unit (post-run and scan agree);
#   * a proposal is stamped created_at;
#   * [medic] repair_decision_hold_hours keeps a fresh verdict covering the unit;
#   * [medic] resolve_recovered_repairs closes an undecided proposal once the
#     unit records a newer passing run -- and ONLY then.
# Hermetic: model, ops, notify and event surfaces are local fixtures.

setup() {
  load helpers
  quartet_setup
  make_stub systemctl 0
  # shellcheck disable=SC1091
  source "$QUARTET_ROOT/agents/lib/mentat-proposal.sh"
  RES="$BATS_TEST_TMPDIR/mentat-result.json"
  DEC="$BATS_TEST_TMPDIR/decisions.jsonl"
  KEY="incident-repair:proj-release"
}

prop() { jq -cn --arg t "$1" --arg k "${2:-$KEY}" '{type:"incident-repair",title:$t,dedup_key:$k}'; }
status_of() { jq -r --arg i "$1" '.proposals[] | select(.id==$i) | .status' "$RES"; }

# --- library ---------------------------------------------------------------

@test "a new proposal records when it was opened" {
  id="$(mentat_merge_proposal "$RES" proj 2026-01-01T00:00:00Z "$(prop 'gate failed')" "$DEC")"
  [ "$(jq -r --arg i "$id" '.proposals[] | select(.id==$i) | .created_at' "$RES")" = "2026-01-01T00:00:00Z" ]
}

@test "hold: a verdict inside the window blocks the same unit; outside it does not" {
  id1="$(mentat_merge_proposal "$RES" proj 2026-01-01T00:00:00Z "$(prop 'gate failed A')" "$DEC" 72)"
  jq -cn --arg i "$id1" '{proposal_id:$i,decision:"approve",ts:"2026-01-01T06:00:00.000Z"}' >"$DEC"

  # 10 minutes after the approval, still red: no second proposal.
  id2="$(mentat_merge_proposal "$RES" proj 2026-01-01T06:10:00Z "$(prop 'gate failed B')" "$DEC" 72)"
  [ -z "$id2" ]
  [ "$(jq '.proposals|length' "$RES")" = "1" ]

  # Still red after the window: the failure is real and unrepaired, re-raise it.
  id3="$(mentat_merge_proposal "$RES" proj 2026-01-05T06:10:00Z "$(prop 'gate failed C')" "$DEC" 72)"
  [ -n "$id3" ]
}

@test "hold unset: a decided proposal does not block (unchanged behaviour)" {
  id1="$(mentat_merge_proposal "$RES" proj 2026-01-01T00:00:00Z "$(prop 'gate failed A')" "$DEC")"
  jq -cn --arg i "$id1" '{proposal_id:$i,decision:"deny",ts:"2026-01-01T06:00:00.000Z"}' >"$DEC"
  id2="$(mentat_merge_proposal "$RES" proj 2026-01-01T06:10:00Z "$(prop 'gate failed B')" "$DEC")"
  [ -n "$id2" ]
}

@test "recovery: the stale proposal closes, the real ones survive" {
  stale="$(mentat_merge_proposal "$RES" proj 2026-01-01T00:00:00Z "$(prop 'CVE in dep')" "$DEC")"
  other="$(mentat_merge_proposal "$RES" proj 2026-01-01T00:00:00Z "$(prop 'api down' incident-repair:api-health)" "$DEC")"

  # The unit passed on Jan 3 -- after the proposal opened on Jan 1.
  run mentat_resolve_recovered "$RES" "$KEY" 2026-01-03T10:00:00Z "$DEC"
  [ "$status" -eq 0 ]
  [ "$output" = "$stale" ]
  [ "$(status_of "$stale")" = "resolved" ]
  [ "$(jq -r --arg i "$stale" '.proposals[] | select(.id==$i) | .resolved_at' "$RES")" = "2026-01-03T10:00:00Z" ]
  # A different unit's proposal is untouched.
  [ "$(status_of "$other")" = "open" ]

  # The unit breaks again on Jan 4: that proposal is newer than the pass.
  real="$(mentat_merge_proposal "$RES" proj 2026-01-04T00:00:00Z "$(prop 'new failure')" "$DEC")"
  [ -n "$real" ]
  run mentat_resolve_recovered "$RES" "$KEY" 2026-01-03T10:00:00Z "$DEC"
  [ -z "$output" ]
  [ "$(status_of "$real")" = "open" ]
}

@test "recovery never rewrites a verdict or an undated legacy row" {
  decided="$(mentat_merge_proposal "$RES" proj 2026-01-01T00:00:00Z "$(prop 'decided one')" "$DEC")"
  jq -cn --arg i "$decided" '{proposal_id:$i,decision:"approve",ts:"2026-01-01T01:00:00.000Z"}' >"$DEC"
  # A row written before created_at existed.
  tmp="$(mktemp)"
  jq --arg k "$KEY" '.proposals += [{id:"mentat:proj:legacy00",type:"incident-repair",title:"legacy",status:"open",dedup_key:$k}]' "$RES" >"$tmp"
  mv "$tmp" "$RES"

  run mentat_resolve_recovered "$RES" "$KEY" 2026-01-03T10:00:00Z "$DEC"
  [ -z "$output" ]
  [ "$(status_of "$decided")" = "open" ]
  [ "$(status_of mentat:proj:legacy00)" = "open" ]
}

# --- runner ----------------------------------------------------------------

seed_open_repair() { # <project-dir> <name> <created_at>
  jq -n --arg n "$2" --arg c "$3" '{ts:$c, project:$n, proposals:[
    {id:("mentat:"+$n+":aaaaaaaa"), type:"incident-repair", title:"release gate failed",
     rationale:"", evidence:"", suggested_scope:"runners", severity:"high", status:"open",
     created_at:$c, dedup_key:("incident-repair:"+$n+"-release")}]}' \
    >"$1/tmp/$2-design-result.json"
}

run_medic_scan() {
  OPS_JSON="$BATS_TEST_TMPDIR/ops.json"
  echo '{"cron":[],"systemd":[]}' >"$OPS_JSON"
  run env QUARTET_DIR="$QUARTET_ROOT" QUARTET_EVENTS_DIR="$EVENTS_DIR" \
    QUARTET_NOTIFY_CMD="$NOTIFY_CMD" QUARTET_OPS_JSON="$OPS_JSON" QUARTET_SOURCE=test \
    bash "$QUARTET_ROOT/agents/medic/runner.sh" --project "$1" --mode scan
}

@test "scan: opted in, a unit that passed since closes its proposal and says so" {
  p="$(make_fixture_project reval branch-present.toml)"
  printf 'resolve_recovered_repairs = true\n' >>"$p/.agents/config.toml"   # last table is [medic]
  seed_open_repair "$p" reval 2026-01-01T00:00:00Z
  echo '{"pass":true,"timestamp":"2026-01-03T10:00:00Z","errors":[]}' >"$p/tmp/reval-release-result.json"

  run_medic_scan "$p"
  [ "$status" -eq 0 ]
  [ "$(jq -r '.proposals[0].status' "$p/tmp/reval-design-result.json")" = "resolved" ]
  ev="$(events_json | jq -c 'select(.event=="design.proposal.resolved")')"
  [ "$(jq -r '.proposal_id' <<<"$ev")" = "mentat:reval:aaaaaaaa" ]
  [ "$(jq -r '.reason' <<<"$ev")" = "unit_recovered" ]
}

@test "scan: opted in, a unit that is still failing keeps its proposal open" {
  p="$(make_fixture_project stillred branch-present.toml)"
  printf 'resolve_recovered_repairs = true\n' >>"$p/.agents/config.toml"
  seed_open_repair "$p" stillred 2026-01-01T00:00:00Z
  echo '{"pass":false,"timestamp":"2026-01-03T10:00:00Z","errors":["gate failed"]}' >"$p/tmp/stillred-release-result.json"

  run_medic_scan "$p"
  [ "$status" -eq 0 ]
  [ "$(jq -r '.proposals[0].status' "$p/tmp/stillred-design-result.json")" = "open" ]
  [ -z "$(events_json | jq -c 'select(.event=="design.proposal.resolved")')" ]
}

@test "scan: an unfinished run is not a pass" {
  p="$(make_fixture_project unfinished branch-present.toml)"
  printf 'resolve_recovered_repairs = true\n' >>"$p/.agents/config.toml"
  seed_open_repair "$p" unfinished 2026-01-01T00:00:00Z
  echo '{"pass":true,"incomplete":true,"timestamp":"2026-01-03T10:00:00Z"}' >"$p/tmp/unfinished-release-result.json"

  run_medic_scan "$p"
  [ "$(jq -r '.proposals[0].status' "$p/tmp/unfinished-design-result.json")" = "open" ]
}

@test "scan: key unset leaves a recovered unit's proposal open (today's behaviour)" {
  p="$(make_fixture_project optout branch-present.toml)"
  seed_open_repair "$p" optout 2026-01-01T00:00:00Z
  echo '{"pass":true,"timestamp":"2026-01-03T10:00:00Z","errors":[]}' >"$p/tmp/optout-release-result.json"

  run_medic_scan "$p"
  [ "$status" -eq 0 ]
  [ "$(jq -r '.proposals[0].status' "$p/tmp/optout-design-result.json")" = "open" ]
}

@test "post-run and scan key the same failing unit identically" {
  p="$(make_fixture_project samekey branch-present.toml)"
  jq -n '{pass:true, errors:[], incidents_classified:[
     {incident_id:"ep-1", class:"regression", action:"propose_repair",
      surface:"runners", source:"release",
      incident_summary:"release gate failed", hypothesis:"a commit broke the gate"}]}' \
    >"$BATS_TEST_TMPDIR/cls.json"
  make_stub_script claude "cp '$BATS_TEST_TMPDIR/cls.json' '$p/tmp/medic-result.json'; exit 0"
  echo '{"cron":[],"systemd":[]}' >"$BATS_TEST_TMPDIR/ops.json"

  run env QUARTET_DIR="$QUARTET_ROOT" QUARTET_EVENTS_DIR="$EVENTS_DIR" \
    QUARTET_NOTIFY_CMD="$NOTIFY_CMD" QUARTET_OPS_JSON="$BATS_TEST_TMPDIR/ops.json" QUARTET_SOURCE=test \
    bash "$QUARTET_ROOT/agents/medic/runner.sh" --project "$p" --mode post-run \
      --incident-source release --origin-episode ep-1
  [ "$status" -eq 0 ]
  # The unit name a scan would report for this role, not the bare role id.
  [ "$(jq -r '.proposals[0].dedup_key' "$p/tmp/samekey-design-result.json")" = "incident-repair:samekey-release" ]
}
