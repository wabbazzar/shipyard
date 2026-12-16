#!/usr/bin/env bats

setup() {
  load helpers
  quartet_setup
  project="$(make_fixture_project checks branch-present.toml)"
  state="$project/tmp/medic-state.json"
  current="$project/tmp/medic-incidents-current.json"
  log="$project/tmp/medic-last-run.log"
  export QUARTET_OPS_JSON="$BATS_TEST_TMPDIR/ops.json"
  echo '{"systemd":[],"cron":[]}' >"$QUARTET_OPS_JSON"
  make_stub systemctl 0
  make_stub_script claude "echo '{\"pass\":true,\"errors\":[],\"incidents_classified\":[]}' > '$project/tmp/medic-result.json'"
}

check() {
  local name="$1" cmd="$2"
  {
    echo '[[medic.checks]]'
    printf 'name = "%s"\n' "$name"
    printf "cmd = '%s'\n" "$cmd"
    echo 'timeout_sec = 1'
    echo 'restart_unit = "checks-deploy.service"'
    if [ "$#" -gt 2 ]; then printf 'inconclusive_exit_code = %s\n' "$3"; fi
  } >>"$project/.agents/config.toml"
}

@test "inconclusive check retains a tracked failure until a positive pass" {
  check deploy 'exit "$(cat tmp/status)"' 75
  echo 1 >"$project/tmp/status"
  run run_runner medic "$project" --mode scan
  [ "$status" -eq 0 ]
  model_log_size="$(wc -c <"$SHIM_LOG/claude.argv")"
  iid="$(jq -er '.[0] | select(.evidence.check.exit_code == 1) | .incident_id' "$current")"
  # Tests run within a clock tick. Model a pass predating the failed scan.
  read -r before seen <<<"$(python3 - <<'PYTIME'
from datetime import datetime, timedelta, timezone
now = datetime.now(timezone.utc)
print(*[(now - timedelta(minutes=n)).isoformat() for n in (2, 1)])
PYTIME
)"
  jq --arg id "$iid" --arg seen "$seen" --arg before "$before" \
    '.incident_units[$id].at = $seen | .unit_last_pass.deploy = $before' "$state" >"$state.tmp"
  mv "$state.tmp" "$state"
  echo 75 >"$project/tmp/status"
  run run_runner medic "$project" --mode scan
  [ "$status" -eq 0 ]
  jq -e 'length == 0' "$current"
  jq -e --arg id "$iid" --arg before "$before" '.incident_units[$id].unit == "deploy" and .unit_last_pass.deploy == $before' "$state"
  grep -Fq 'check deploy evidence unavailable (exit=75)' "$log"
  [ "$(wc -c <"$SHIM_LOG/claude.argv")" -eq "$model_log_size" ]
  [[ "$(stub_argv systemctl)" != *"restart checks-deploy.service"* ]]
  echo 0 >"$project/tmp/status"
  run run_runner medic "$project" --mode scan
  [ "$status" -eq 0 ]
  jq -e --arg id "$iid" '.incident_units[$id] == null and (.unit_last_pass.deploy | type == "string")' "$state"
  events_json | jq -se --arg id "$iid" 'any(.[]; .event=="medic.incident.resolved" and .incident_id==$id)'
}

@test "omitted or invalid inconclusive codes preserve check failure and timeout handling" {
  check default 'exit 75'
  check invalid-string 'exit 75' '"75"'
  check invalid-zero 'exit 0' 0
  check invalid-timeout 'sleep 5' 124
  run run_runner medic "$project" --mode scan
  [ "$status" -eq 0 ]
  jq -e 'map(.evidence.check | {key:.name, value:.exit_code}) | from_entries ==
    {"default":75,"invalid-string":75,"invalid-timeout":124}' "$current"
  jq -e '.unit_last_pass["invalid-zero"] | type == "string"' "$state"
  [ "$(grep -c 'invalid inconclusive_exit_code' "$log")" -eq 3 ]
}
