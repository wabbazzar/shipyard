#!/usr/bin/env bats
#
# medic-incident-recovery.bats -- an incident (open or frozen) is closed once
# its own unit has a finished pass newer than the incident. Replays the
# 2026-12-06 shape: a release unit failed at 00:00Z and was frozen until the
# next day, passed at 18:46Z, and still read as "frozen for the owner".

setup() {
  load helpers
  quartet_setup
  # shellcheck disable=SC1091
  source "$QUARTET_ROOT/agents/lib/incident-recovery.sh"
  DIR="$BATS_TEST_TMPDIR/tmp"; mkdir -p "$DIR"
  STATE="$DIR/medic-state.json"
  # Keep the incident replay inside the tracker's 30-day retention window.
  read -r before_day incident_day next_day <<<"$(python3 - <<'PYDATES'
from datetime import datetime, timedelta, timezone
today = datetime.now(timezone.utc).date()
print(*(today - timedelta(days=days) for days in (3, 2, 1)))
PYDATES
)"
  jq -n --arg until "${next_day}T00:00:17Z" \
    '{cooldowns:{"inc-release":{frozen_until:$until,reason:"forbidden"}}}' >"$STATE"
  INC="$DIR/incidents.json"
}

fix_trunk() { fixture_replace_in_place "$1/.agents/config.toml" '\A' $'branch = "main"\n' 1; }
run_medic_scan() {
  run env QUARTET_DIR="$QUARTET_ROOT" QUARTET_EVENTS_DIR="$EVENTS_DIR" \
    QUARTET_NOTIFY_CMD="$NOTIFY_CMD" QUARTET_OPS_JSON="$OPS_JSON" QUARTET_SOURCE="test" \
    CURL_CODE="${CURL_CODE:-200}" \
    bash "$QUARTET_ROOT/agents/medic/runner.sh" --project "$1" --mode scan
}
unit_incident() { jq -n --arg id "$1" --arg u "$2" '[{incident_id:$id, source:"systemd", summary:"failed", evidence:{unit:{name:$u}}}]' >"$INC"; }
result() { jq -n --argjson p "$2" --arg t "$3" '{pass:$p, timestamp:$t}' >"$DIR/$1-result.json"; }
recovered() { incident_recovered "$STATE" "$DIR"; }

recent_run_times() {
  python3 - <<'PY'
import time
now = int(time.time())
def utc(t):
    return time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(t))
print(utc(now - 3600), now - 1800, now - 1790, utc(now - 1790))
PY
}

@test "audit: frozen release incident resolves on the unit's later pass, exactly once" {
  unit_incident inc-release proj-proctor.service
  result proj-proctor false "${incident_day}T00:00:10Z"
  incident_track "$STATE" "$INC" "${incident_day}T00:00:16Z"
  [ -z "$(recovered)" ]                                   # still red: nothing

  result proj-proctor true "${incident_day}T18:46:00Z"
  run recovered
  [ "$output" = "$(printf 'inc-release\tproj-proctor\t%s' "${incident_day}T18:46:00Z")" ]
  [ -z "$(recovered)" ]                                   # not emitted again
  # the cooldown is untouched: no second page inside the window
  [ "$(jq -r '.cooldowns["inc-release"].reason' "$STATE")" = "forbidden" ]
}

@test "a pass older than the incident, an incomplete run, or no result proves nothing" {
  unit_incident inc-a proj-proctor
  result proj-proctor true "${before_day}T23:00:00Z"
  incident_track "$STATE" "$INC" "${incident_day}T00:00:16Z"
  [ -z "$(recovered)" ]

  jq -n --arg t "${incident_day}T12:00:00Z" '{pass:true, incomplete:true, timestamp:$t}' >"$DIR/proj-proctor-result.json"
  [ -z "$(recovered)" ]

  rm "$DIR/proj-proctor-result.json"
  [ -z "$(recovered)" ]
  [ "$(jq -r '.incident_units["inc-a"].unit' "$STATE")" = "proj-proctor" ]
}

@test "two incidents on one unit both resolve; another unit's incident stays" {
  unit_incident inc-1 proj-proctor
  incident_track "$STATE" "$INC" "${incident_day}T00:00:16Z"
  unit_incident inc-2 proj-proctor
  incident_track "$STATE" "$INC" "${incident_day}T10:30:52Z"
  unit_incident inc-3 proj-helldiver
  incident_track "$STATE" "$INC" "${incident_day}T08:30:00Z"
  result proj-proctor true "${incident_day}T18:46:00Z"
  result proj-helldiver false "${incident_day}T18:00:00Z"

  run recovered
  [ "$(printf '%s\n' "$output" | cut -f1 | sort | tr '\n' ' ')" = "inc-1 inc-2 " ]
  [ "$(jq -r '.incident_units | keys | join(",")' "$STATE")" = "inc-3" ]
}

@test "a recurrence after recovery is a new incident and can resolve again" {
  unit_incident inc-day1 proj-proctor
  incident_track "$STATE" "$INC" "${incident_day}T00:00:16Z"
  result proj-proctor true "${incident_day}T18:46:00Z"
  [ -n "$(recovered)" ]

  unit_incident inc-day2 proj-proctor
  result proj-proctor false "${next_day}T10:00:00Z"
  incident_track "$STATE" "$INC" "${next_day}T10:00:30Z"
  [ -z "$(recovered)" ]
  result proj-proctor true "${next_day}T11:00:00Z"
  run recovered
  [ "$(printf '%s' "$output" | cut -f1)" = "inc-day2" ]
}

@test "probe and check incidents resolve from the scan's recorded healthy outcome" {
  jq -n '[{incident_id:"inc-probe", source:"probe", evidence:{probe:{name:"live-data"}}},
          {incident_id:"inc-check", source:"check", evidence:{check:{name:"drift"}, unit:{name:"proj-deploy.timer"}}}]' >"$INC"
  incident_track "$STATE" "$INC" "${incident_day}T00:00:16Z"
  [ "$(jq -r '.incident_units["inc-check"].unit' "$STATE")" = "drift" ]
  [ -z "$(recovered)" ]

  tmp="$(mktemp)"; jq --arg t "${incident_day}T00:10:00Z" '.unit_last_pass["live-data"] = $t' "$STATE" >"$tmp" && mv "$tmp" "$STATE"
  run recovered
  [ "$output" = "$(printf 'inc-probe\tlive-data\t%s' "${incident_day}T00:10:00Z")" ]
}

@test "runner: a probe incident is resolved by the next scan that finds it healthy" {
  p="$(make_fixture_project recov absent-keys.toml)"
  fix_trunk "$p"
  cat >>"$p/.agents/config.toml" <<'TOML'

[[medic.probes]]
name            = "live-data"
url             = "https://example.test/data.json"
expect_status   = 200
retry_delay_sec = 0
TOML
  make_stub_script curl 'printf "%s" "${CURL_CODE:-200}"'
  make_stub_script claude 'exit 0'
  make_stub_script systemctl 'exit 0'
  OPS_JSON="$BATS_TEST_TMPDIR/ops.json"; jq -n '{cron:[], systemd:[]}' >"$OPS_JSON"; export OPS_JSON
  resolved() { events_json | jq -c 'select(.event=="medic.incident.resolved" and .via=="unit_recovered")'; }

  export CURL_CODE=000; run_medic_scan "$p"
  iid="$(jq -r '.incident_units | keys[0]' "$p/tmp/medic-state.json")"
  [ -n "$iid" ] && [ "$iid" != "null" ]
  [ -z "$(resolved)" ]
  # scans are minutes apart; the fixture's two run within one second
  tmp="$(mktemp)"; jq --arg i "$iid" --arg t "$(python3 -c 'from datetime import datetime,timedelta,timezone as z;print((datetime.now(z.utc)-timedelta(hours=1)).strftime("%Y-%m-%dT%H:%M:%SZ"))')" '.incident_units[$i].at = $t' \
    "$p/tmp/medic-state.json" >"$tmp" && mv "$tmp" "$p/tmp/medic-state.json"

  export CURL_CODE=200; run_medic_scan "$p"
  [ "$(resolved | jq -r '.incident_id')" = "$iid" ]
  [ "$(resolved | jq -r '.unit')" = "live-data" ]

  run_medic_scan "$p"
  [ "$(resolved | wc -l | tr -d ' ')" = "1" ]
}

@test "only a newer finished oneshot recovers its own scheduler failure" {
  local unit=proj-deploy
  local seen start end passed_at id
  read -r seen start end passed_at <<<"$(recent_run_times)"
  # Reproduce an existing tracker row written by a previous install.
  id="$(printf 'systemd-failed %s %s' "$unit" "${seen%%T*}" | sha256sum | cut -d' ' -f1)"
  jq -n --arg i "$id" --arg at "$seen" --arg u "$unit" \
    '{incident_units:{($i):{at:$at,unit:$u},check:{at:$at,unit:$u}}}' >"$STATE"
  export SYSTEMD_RECEIPT="$DIR/unit-show"
  make_stub_script systemctl 'cat "$SYSTEMD_RECEIPT"'
  cat >"$SYSTEMD_RECEIPT" <<PROPERTIES
Id=$unit.service
LoadState=loaded
Type=oneshot
ActiveState=inactive
SubState=dead
Result=success
ExecMainCode=1
ExecMainStatus=0
ExecMainStartTimestamp=@$start
ExecMainExitTimestamp=@$end
PROPERTIES
  cp "$SYSTEMD_RECEIPT" "$DIR/good"
  for value in 'Id=other.service' 'Type=simple' 'LoadState=not-found' 'ActiveState=failed' \
      'SubState=start' 'Result=exit-code' 'ExecMainCode=2' 'ExecMainStatus=1' \
      'ExecMainStartTimestamp=@1' 'ExecMainExitTimestamp='; do
    sed "s/^${value%%=*}=.*/$value/" "$DIR/good" >"$SYSTEMD_RECEIPT"
    [ -z "$(recovered)" ]
  done
  # A monitor of the same name can independently pass while the unit is down.
  jq --arg t "$passed_at" --arg u "$unit" '.unit_last_pass[$u] = $t' "$STATE" >"$DIR/both"
  mv "$DIR/both" "$STATE"
  run recovered
  [ "$output" = "$(printf 'check\t%s\t%s' "$unit" "$passed_at")" ]
  cp "$DIR/good" "$SYSTEMD_RECEIPT"
  run recovered
  [ "$output" = "$(printf '%s\t%s\t%s' "$id" "$unit" "$passed_at")" ]
  [ -z "$(recovered)" ]
  [ "$(jq '.incident_units | length' "$STATE")" = 0 ]

  jq -n --arg u "$unit" '[{incident_id:"new", source:"systemd",
    evidence:{unit:{name:$u,kind:"systemd-failed"}}}]' >"$INC"
  incident_track "$STATE" "$INC" "$seen"
  [ "$(recovered)" = "$(printf 'new\t%s\t%s' "$unit" "$passed_at")" ]
}

@test "stored post-run identity is repaired only by that episode's originating job" {
  export PROJECT_NAME=proj QUARTET_EVENTS_DIR="$EVENTS_DIR"
  local seen pass day id other
  read -r seen _ _ pass <<<"$(recent_run_times)"
  day="${seen%%T*}"
  id="$(printf 1%.0s {1..64})"; other="$(printf 2%.0s {1..64})"
  jq -n --arg id "$id" --arg other "$other" --arg seen "$seen" \
     '{incident_units:{($id):{at:$seen,unit:"proj-proj-review"},($other):{at:$seen,unit:"proj-proj-review"}}}' >"$STATE"
  printf '{"ts":"%s","event":"job.end","status":"fail","role":"release","svc":"proj-review","episode":"%s"}\n' "$seen" "$id" >"$EVENTS_DIR/$day.jsonl"
  printf '{"ts":"%s","event":"job.end","status":"fail","role":"release","svc":"other-review","episode":"%s"}\n' "$seen" "$other" >>"$EVENTS_DIR/$day.jsonl"
  jq --arg t "$pass" '.unit_last_pass["proj-review"]=$t' "$STATE" >"$DIR/alias"
  mv "$DIR/alias" "$STATE"
  [ -z "$(recovered)" ]
  result proj-review true 2099-01-02T00:00:00Z
  [ -z "$(recovered)" ]
  result proj-review true "$pass"
  run recovered
  [ "$output" = "$(printf '%s\tproj-review\t%s' "$id" "$pass")" ]
  [ "$(jq -r --arg i "$other" '.incident_units[$i].unit' "$STATE")" = proj-proj-review ]
  [ -z "$(recovered)" ]
  rm "$DIR/proj-review-result.json"
  echo '[{"incident_id":"fresh","source":"proj-review","evidence":{}}]' >"$INC"
  incident_track "$STATE" "$INC" "$seen" proj-review
  [ -z "$(recovered)" ]
  result proj-review true "$pass"
  [ "$(recovered)" = "$(printf 'fresh\tproj-review\t%s' "$pass")" ]
}
