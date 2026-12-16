#!/usr/bin/env bats
#
# medic-repair-revalidation.bats -- incident-repair proposals stop repeating
# and stop outliving the failure they describe. The scenarios replay the shapes
# found in the 2026-12 dispatch audit (a dependency CVE proposed ten times, one
# failure keyed twice, a three-row timeout backlog) across REPEATED scans:
#   * a fixed issue stays cleared;
#   * a genuine failure still reaches the owner, once;
#   * an issue that was resolved and truly recurs surfaces again.
# Hermetic: model, ops, notify and event surfaces are local fixtures.

setup() {
  load helpers
  quartet_setup
  make_stub systemctl 0
  # shellcheck disable=SC1091
  source "$QUARTET_ROOT/agents/lib/mentat-proposal.sh"
  DIR="$BATS_TEST_TMPDIR/tmp"; mkdir -p "$DIR"
  RES="$DIR/proj-mentat-result.json"
  DEC="$BATS_TEST_TMPDIR/decisions.jsonl"
  STATE="$DIR/medic-state.json"; echo '{}' >"$STATE"
  ROLES='{"release":"proj-proctor","build":"proj-helldiver"}'
  UNIT="proj-proctor"
  HOLD=0
}

prop() { jq -cn --arg t "$1" --arg k "incident-repair:${2:-$UNIT}" '{type:"incident-repair",title:$t,dedup_key:$k}'; }
status_of() { jq -r --arg i "$1" '.proposals[] | select(.id==$i) | .status' "$RES"; }
open_ids() { jq -r '[.proposals[]? | select(.status=="open") | .id] | join(" ")' "$RES"; }
open_count() { jq -r '[.proposals[]? | select(.status=="open")] | length' "$RES"; }
decide() { jq -cn --arg i "$1" --arg d "$2" --arg t "$3" '{proposal_id:$i,decision:$d,ts:$t}' >>"$DEC"; }
retire() { mentat_retire_stale "$RES" "$DIR" "$DEC" "$STATE" "$ROLES"; }

# One medic scan, in the runner's order: revalidate the backlog, then (if the
# unit is red) propose. scan <ts> pass|fail [title] [unit]
scan() {
  local ts="$1" verdict="$2" title="${3:-gate failed}" unit="${4:-$UNIT}"
  if [ "$verdict" = pass ]; then
    jq -n --arg t "$ts" '{pass:true,timestamp:$t,errors:[]}' >"$DIR/$unit-result.json"
  else
    jq -n --arg t "$ts" '{pass:false,timestamp:$t,errors:["gate failed"]}' >"$DIR/$unit-result.json"
  fi
  [ -f "$RES" ] && retire >/dev/null
  if [ "$verdict" = fail ]; then
    mentat_merge_proposal "$RES" proj "$ts" "$(prop "$title" "$unit")" "$DEC" "$HOLD" \
      "$(jq -r --arg u "$unit" '.unit_last_pass[$u] // ""' "$STATE")"
  fi
}

# --- audit: one dependency CVE, proposed again on every scan -----------------

@test "audit/proxy-addr: five reworded scans open one proposal, the fix clears it, and it stays cleared" {
  first="$(scan 2026-10-06T10:02:25Z fail 'proctor failed: mcp-server critical CVE (proxy-addr), npm audit fix crashed; tests/typecheck green')"
  [ -n "$first" ]
  [ -z "$(scan 2026-10-06T10:10:24Z fail 'Proctor FAIL: 1 critical CVE (proxy-addr) in mcp-server; tests/typecheck green')" ]
  [ -z "$(scan 2026-10-06T10:22:16Z fail 'proctor failed: 1 critical CVE (proxy-addr) in mcp-server deps; tests/typecheck green')" ]
  [ -z "$(scan 2026-10-06T10:30:23Z fail 'proctor failed: critical proxy-addr CVE in mcp-server (npm audit fix available)')" ]
  [ -z "$(scan 2026-10-07T10:02:14Z fail 'Proctor FAIL: 1 critical CVE (mcp-server proxy-addr); tests/typecheck green')" ]
  [ "$(open_ids)" = "$first" ]

  # The dependency is patched; the next release run passes.
  scan 2026-10-10T11:05:00Z pass
  [ "$(status_of "$first")" = "resolved" ]
  [ "$(jq -r --arg i "$first" '.proposals[]|select(.id==$i)|.resolved_reason' "$RES")" = "unit_recovered" ]

  # Three more green scans: nothing comes back.
  scan 2026-10-10T11:15:00Z pass
  scan 2026-10-11T11:05:00Z pass
  scan 2026-10-12T11:05:00Z pass
  [ "$(open_count)" = "0" ]
  [ "$(jq '.proposals|length' "$RES")" = "1" ]
}

@test "audit/cross-spawn: after a fix, a NEW failure on the same unit reaches the owner" {
  first="$(scan 2026-10-06T10:02:25Z fail 'proctor failed: critical CVE (proxy-addr)')"
  scan 2026-10-10T11:05:00Z pass
  [ "$(open_count)" = "0" ]

  second="$(scan 2026-12-01T11:02:39Z fail 'Release FAIL: 2 critical cross-spawn CVEs (root + mcp-server)')"
  [ -n "$second" ]
  [ "$second" != "$first" ]
  [ "$(open_ids)" = "$second" ]
  # ... and it is not closed by the OLD pass on the next scan.
  [ -z "$(scan 2026-12-01T11:10:15Z fail 'proctor failed: 2 critical cross-spawn CVEs')" ]
  [ "$(open_ids)" = "$second" ]
}

@test "recurrence: the identical wording after a fix is a new proposal, not swallowed" {
  first="$(scan 2026-10-06T10:00:00Z fail 'e2eIsolated gate exit 1')"
  scan 2026-10-07T10:00:00Z pass
  again="$(scan 2026-10-09T10:00:00Z fail 'e2eIsolated gate exit 1')"
  [ -n "$again" ]
  [ "$again" != "$first" ]
  [ "$(open_ids)" = "$again" ]
}

# --- audit: the hidden backlog ----------------------------------------------

seed_backlog() { # undated rows as written before created_at / the unit key existed
  jq -n '{ts:"2026-11-25T00:00:20Z", project:"proj", proposals:[
    {id:"mentat:proj:62caee52", type:"incident-repair", status:"open",
     title:"proctor daily: dataQuality gate failed - cohortDrift spread 18 > limit 10",
     dedup_key:"incident-repair:release"},
    {id:"mentat:proj:b2048685", type:"incident-repair", status:"open",
     title:"proj-proctor failed: dq-check cohortDrift spread 20 > 10",
     dedup_key:"incident-repair:proj-proctor"},
    {id:"mentat:proj:0966dc6a", type:"incident-repair", status:"open",
     title:"proj-ingest unit failed (no log detail)",
     dedup_key:"incident-repair:proj-ingest"},
    {id:"mentat:proj:feature1", type:"feature", status:"open", title:"add an export button"}]}' >"$RES"
}

@test "audit/cohortDrift: one failure keyed by role and by unit collapses to one, and it survives while red" {
  seed_backlog
  jq -n '{pass:false,timestamp:"2026-12-06T10:30:03Z",errors:["dataQuality failed"]}' >"$DIR/$UNIT-result.json"

  run retire
  [ "$status" -eq 0 ]
  [ "$(printf '%s\n' "$output" | grep -c "same_unit")" = "1" ]
  # Exactly one cohortDrift row is still asking, re-keyed to the unit.
  [ "$(jq -r '[.proposals[] | select(.status=="open" and .dedup_key=="incident-repair:proj-proctor")] | length' "$RES")" = "1" ]
  # A different unit and a design draft are untouched.
  [ "$(status_of mentat:proj:0966dc6a)" = "open" ]
  [ "$(status_of mentat:proj:feature1)" = "open" ]

  # Repeated scans while still red: stable, nothing more closes, nothing opens.
  run retire
  [ -z "$output" ]
  [ -z "$(scan 2026-12-06T10:40:00Z fail 'dataQuality gate failed again')" ]
  [ "$(open_count)" = "3" ]
}

@test "audit/backlog: a unit that has passed since retires its whole hidden backlog, other units keep theirs" {
  seed_backlog
  jq -n '{pass:true,timestamp:"2026-12-06T11:05:00Z",errors:[]}' >"$DIR/$UNIT-result.json"

  run retire
  [ "$(status_of mentat:proj:62caee52)" = "resolved" ]
  [ "$(status_of mentat:proj:b2048685)" = "resolved" ]
  [ "$(status_of mentat:proj:0966dc6a)" = "open" ]      # its own unit has not passed
  [ "$(status_of mentat:proj:feature1)" = "open" ]

  jq -n '{pass:true,timestamp:"2026-12-06T14:54:04Z"}' >"$DIR/proj-ingest-result.json"
  run retire
  [ "$(status_of mentat:proj:0966dc6a)" = "resolved" ]
}

@test "audit/backlog: a pass older than the backlog proves nothing" {
  seed_backlog   # file last written 2026-11-25
  jq -n '{pass:true,timestamp:"2026-11-01T10:00:00Z"}' >"$DIR/$UNIT-result.json"
  retire >/dev/null
  [ "$(jq -r '[.proposals[] | select(.status=="resolved")] | length' "$RES")" = "0" ]
}

@test "audit/proxy-addr backlog: unkeyed rows from before dedup keys are recognised as one unit and retired" {
  # The exact shape of the ten-row backlog: no dedup_key, no created_at,
  # the unit only named in the title or in the evidence's source role.
  jq -n '{ts:"2026-12-01T11:10:15Z", project:"proj", proposals:[
    {id:"mentat:proj:5b4fda63", type:"incident-repair", status:"open",
     title:"proj-proctor failed: critical CVE in mcp-server (proxy-addr)",
     evidence:"{\"source\":\"systemd\",\"hypothesis\":\"proj-proctor exited status=1\"}"},
    {id:"mentat:proj:2bea6ac6", type:"incident-repair", status:"open",
     title:"proj-proctor failed: mcp-server critical CVE (proxy-addr), npm audit fix crashed",
     evidence:"{\"source\":\"systemd\",\"hypothesis\":\"proj-proctor exited status=1\"}"},
    {id:"mentat:proj:c331f33e", type:"incident-repair", status:"open",
     title:"Proctor FAIL: 1 critical CVE (proxy-addr) in mcp-server; tests/typecheck green",
     evidence:"{\"source\":\"release\",\"hypothesis\":\"daily run FAIL with green code gates\"}"},
    {id:"mentat:proj:vague000", type:"incident-repair", status:"open",
     title:"something failed somewhere", evidence:"no unit named"}]}' >"$RES"

  # Still red: the three collapse to one ask; the unattributable row is left alone.
  jq -n '{pass:false,timestamp:"2026-12-05T11:05:00Z",errors:["1 critical CVE"]}' >"$DIR/$UNIT-result.json"
  retire >/dev/null
  [ "$(jq -r '[.proposals[] | select(.status=="open" and .dedup_key=="incident-repair:proj-proctor")] | length' "$RES")" = "1" ]
  [ "$(status_of mentat:proj:vague000)" = "open" ]
  [ "$(jq -r '.proposals[] | select(.id=="mentat:proj:vague000") | .dedup_key // "none"' "$RES")" = "none" ]

  # Patched: the survivor clears too, and three more scans change nothing.
  scan 2026-12-06T11:05:00Z pass
  scan 2026-12-06T11:15:00Z pass
  scan 2026-12-07T11:05:00Z pass
  [ "$(open_ids)" = "mentat:proj:vague000" ]
}

@test "an unfinished run is not a pass" {
  seed_backlog
  jq -n '{pass:true,incomplete:true,timestamp:"2026-12-06T11:05:00Z"}' >"$DIR/$UNIT-result.json"
  retire >/dev/null
  [ "$(jq -r '[.proposals[] | select(.status=="resolved")] | length' "$RES")" = "0" ]
}

# --- audit: one verdict per failure, not one per id --------------------------

@test "audit/timeouts: ruling on one row covers its same-unit siblings; they never surface" {
  a="$(mentat_merge_proposal "$RES" proj 2026-11-07T10:23:07Z "$(prop 'e2eIsolated gate timed out (exit 124)' release)" "$DEC")"
  b="$(mentat_merge_proposal "$RES" proj 2026-11-08T00:00:19Z "$(prop 'proj-proctor failed: e2eIsolated timed out; 7 specs failed')" "$DEC")"
  [ -n "$a" ] && [ -n "$b" ]
  decide "$a" deny 2026-12-06T17:18:07.000Z

  run retire
  [ "$(status_of "$b")" = "duplicate" ]
  [ "$(jq -r --arg i "$b" '.proposals[]|select(.id==$i)|.duplicate_of' "$RES")" = "$a" ]
  [ "$(open_count)" = "1" ]              # only the decided row, which the dispatch already filters
  [ "$(status_of "$a")" = "open" ]       # a verdict is never rewritten
}

@test "hold: a verdict covers a still-red unit, then re-raises it once the window passes" {
  HOLD=72
  first="$(scan 2026-01-01T00:00:00Z fail 'gate failed A')"
  decide "$first" approve 2026-01-01T06:00:00.000Z

  [ -z "$(scan 2026-01-01T06:10:00Z fail 'gate failed B')" ]     # 10 minutes later
  [ -z "$(scan 2026-01-03T06:10:00Z fail 'gate failed C')" ]     # two days later
  later="$(scan 2026-01-05T06:10:00Z fail 'gate failed D')"      # unrepaired past the window
  [ -n "$later" ]
}

@test "hold: fixed and then broken again inside the window surfaces at once" {
  HOLD=72
  first="$(scan 2026-01-01T00:00:00Z fail 'gate failed A')"
  decide "$first" approve 2026-01-01T06:00:00.000Z
  scan 2026-01-01T12:00:00Z pass                                  # the repair landed
  again="$(scan 2026-01-02T00:00:00Z fail 'gate failed, different cause')"
  [ -n "$again" ]
  [ "$again" != "$first" ]
}

@test "hold unset: a decided proposal does not block (unchanged behaviour)" {
  first="$(scan 2026-01-01T00:00:00Z fail 'gate failed A')"
  decide "$first" deny 2026-01-01T06:00:00.000Z
  [ -n "$(scan 2026-01-01T06:10:00Z fail 'gate failed B')" ]
}

@test "a new proposal records when it was opened" {
  id="$(scan 2026-01-01T00:00:00Z fail 'gate failed')"
  [ "$(jq -r --arg i "$id" '.proposals[] | select(.id==$i) | .created_at' "$RES")" = "2026-01-01T00:00:00Z" ]
}

# --- runner ----------------------------------------------------------------

seed_open_repair() { # <project-dir> <name> <created_at> [key-suffix]
  jq -n --arg n "$2" --arg c "$3" --arg k "incident-repair:${4:-$2-release}" '{ts:$c, project:$n, proposals:[
    {id:("mentat:"+$n+":aaaaaaaa"), type:"incident-repair", title:"release gate failed",
     rationale:"", evidence:"", suggested_scope:"runners", severity:"high", status:"open",
     created_at:$c, dedup_key:$k}]}' \
    >"$1/tmp/$2-design-result.json"
}

run_medic_scan() {
  OPS_JSON="$BATS_TEST_TMPDIR/ops.json"
  echo '{"cron":[],"systemd":[]}' >"$OPS_JSON"
  run env QUARTET_DIR="$QUARTET_ROOT" QUARTET_EVENTS_DIR="$EVENTS_DIR" \
    QUARTET_NOTIFY_CMD="$NOTIFY_CMD" QUARTET_OPS_JSON="$OPS_JSON" QUARTET_SOURCE=test \
    bash "$QUARTET_ROOT/agents/medic/runner.sh" --project "$1" --mode scan
}

@test "scan: opted in, a recovered unit's proposal closes once and says so; repeat scans stay quiet" {
  p="$(make_fixture_project reval branch-present.toml)"
  printf 'resolve_recovered_repairs = true\n' >>"$p/.agents/config.toml"   # last table is [medic]
  seed_open_repair "$p" reval 2026-01-01T00:00:00Z release                 # legacy role key
  echo '{"pass":true,"timestamp":"2026-01-03T10:00:00Z","errors":[]}' >"$p/tmp/reval-release-result.json"

  run_medic_scan "$p"
  [ "$status" -eq 0 ]
  [ "$(jq -r '.proposals[0].status' "$p/tmp/reval-design-result.json")" = "resolved" ]
  ev="$(events_json | jq -c 'select(.event=="design.proposal.resolved")')"
  [ "$(jq -r '.proposal_id' <<<"$ev")" = "mentat:reval:aaaaaaaa" ]
  [ "$(jq -r '.reason' <<<"$ev")" = "unit_recovered" ]
  [ "$(jq -r '.unit_last_pass["reval-release"]' "$p/tmp/medic-state.json")" = "2026-01-03T10:00:00Z" ]

  run_medic_scan "$p"
  run_medic_scan "$p"
  [ "$(events_json | jq -c 'select(.event=="design.proposal.resolved")' | wc -l | tr -d ' ')" = "1" ]
}

@test "audit/publish-rejected: a freshness proposal closes when that check is healthy again, not before" {
  p="$(make_fixture_project fresh branch-present.toml)"
  mkdir -p "$p/logs"
  cat >>"$p/.agents/config.toml" <<TOML
resolve_recovered_repairs = true

[[medic.freshness]]
name          = "daily-publish"
log           = "logs/runner.log"
success_regex = "Done exit=0"
max_age_hours = 26
TOML
  # Written by the old path: keyed on the bare source, the way the audit's
  # "runner push rejected" row was.
  seed_open_repair "$p" fresh 2026-01-01T00:00:00Z freshness

  # The publish is still failing: no success line in the log.
  echo "PUSH FAILED at daily_publish (git exit 1)" >"$p/logs/runner.log"
  run_medic_scan "$p"
  [ "$(jq -r '.proposals[0].status' "$p/tmp/fresh-design-result.json")" = "open" ]

  # Fixed: the runner publishes again.
  echo "$(date -u +%Y-%m-%dT%H:%M:%SZ) Done exit=0" >"$p/logs/runner.log"
  run_medic_scan "$p"
  [ "$status" -eq 0 ]
  [ "$(jq -r '.proposals[0].status' "$p/tmp/fresh-design-result.json")" = "resolved" ]
  [ "$(jq -r '.proposals[0].dedup_key' "$p/tmp/fresh-design-result.json")" = "incident-repair:daily-publish" ]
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

# The model stub for the cases below: classify every detected incident as a
# regression, wording the title differently on each call (as the model does),
# so only the dedup key can tie two runs to the same failing unit.
stub_reworded_classifier() { # <project-dir>
  make_stub_script claude "n=\$(cat '$BATS_TEST_TMPDIR/calls' 2>/dev/null || echo 0); n=\$((n+1))
echo \$n >'$BATS_TEST_TMPDIR/calls'
jq --arg n \"\$n\" '{pass:true, errors:[], incidents_classified:[.[] |
  {incident_id, class:\"regression\", action:\"propose_repair\", surface:\"runners\",
   source:(.source // \"runners\"), incident_summary:(\"release gate failed, wording \" + \$n),
   hypothesis:\"a commit broke the gate\"}]}' '$1/tmp/medic-incidents-current.json' >'$1/tmp/medic-result.json'
exit 0"
}

run_medic_post_run() { # <project-dir> <incident-source>
  echo '{"cron":[],"systemd":[]}' >"$BATS_TEST_TMPDIR/ops.json"
  run env QUARTET_DIR="$QUARTET_ROOT" QUARTET_EVENTS_DIR="$EVENTS_DIR" \
    QUARTET_NOTIFY_CMD="$NOTIFY_CMD" QUARTET_OPS_JSON="$BATS_TEST_TMPDIR/ops.json" QUARTET_SOURCE=test \
    bash "$QUARTET_ROOT/agents/medic/runner.sh" --project "$1" --mode post-run \
      --incident-source "$2" --origin-episode "ep-$2"
}

open_repair_keys() { # <result-file> -> the open incident-repair keys, space-joined
  jq -r '[.proposals[]? | select(.type=="incident-repair" and .status=="open") | .dedup_key] | join(" ")' "$1"
}

@test "post-run given a unit name keys the repair on that unit, not a doubled project prefix" {
  # What the release runner really sends: its own unit name (<project>-<display>).
  p="$(make_fixture_project demo branch-present.toml)"
  printf '\n[names]\nrelease = "proctor"\n' >>"$p/.agents/config.toml"
  stub_reworded_classifier "$p"

  run_medic_post_run "$p" demo-proctor
  [ "$status" -eq 0 ]
  [ "$(open_repair_keys "$p/tmp/demo-design-result.json")" = "incident-repair:demo-proctor" ]

  # The next 10-minute scan sees the same unit still red.
  echo '{"cron":[],"systemd":[{"name":"demo-proctor","state":"failed","description":"release battery","timerSchedule":"daily"}]}' \
    >"$BATS_TEST_TMPDIR/ops.json"
  run env QUARTET_DIR="$QUARTET_ROOT" QUARTET_EVENTS_DIR="$EVENTS_DIR" \
    QUARTET_NOTIFY_CMD="$NOTIFY_CMD" QUARTET_OPS_JSON="$BATS_TEST_TMPDIR/ops.json" QUARTET_SOURCE=test \
    bash "$QUARTET_ROOT/agents/medic/runner.sh" --project "$p" --mode scan
  [ "$status" -eq 0 ]
  [ "$(cat "$BATS_TEST_TMPDIR/calls")" = "2" ]          # the scan did classify the red unit
  [ "$(open_repair_keys "$p/tmp/demo-design-result.json")" = "incident-repair:demo-proctor" ]
}

@test "post-run given a unit name with no [names] block keys on that unit" {
  p="$(make_fixture_project plain branch-present.toml)"
  stub_reworded_classifier "$p"
  run_medic_post_run "$p" plain-release
  [ "$status" -eq 0 ]
  [ "$(open_repair_keys "$p/tmp/plain-design-result.json")" = "incident-repair:plain-release" ]
}

@test "guard: post-run given a bare role or a display name still keys on <project>-<display>" {
  p="$(make_fixture_project guardrole branch-present.toml)"
  printf '\n[names]\nrelease = "proctor"\n' >>"$p/.agents/config.toml"
  stub_reworded_classifier "$p"
  run_medic_post_run "$p" release
  [ "$status" -eq 0 ]
  [ "$(open_repair_keys "$p/tmp/guardrole-design-result.json")" = "incident-repair:guardrole-proctor" ]

  q="$(make_fixture_project guarddisp branch-present.toml)"
  printf '\n[names]\nrelease = "proctor"\n' >>"$q/.agents/config.toml"
  stub_reworded_classifier "$q"
  run_medic_post_run "$q" proctor
  [ "$status" -eq 0 ]
  [ "$(open_repair_keys "$q/tmp/guarddisp-design-result.json")" = "incident-repair:guarddisp-proctor" ]
}
