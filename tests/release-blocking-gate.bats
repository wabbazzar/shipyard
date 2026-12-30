#!/usr/bin/env bats
#
# release-blocking-gate.bats — runner-owned deterministic release stages.
# The public verdict and terminal event must wait for the configured command,
# whose outcome is reconciled into both JSON and process/event status.

setup() {
  load helpers
  quartet_setup
  make_stub systemctl 0
  make_stub notify.sh 0
  MODEL_PROMPT="$BATS_TEST_TMPDIR/model-prompt"
}

stub_model_pass() {
  make_stub_script claude '
for a in "$@"; do _last="$a"; done
printf "%s" "$_last" > "'"$MODEL_PROMPT"'"
rf="$(printf "%s" "$_last" | grep -oE "\"result_file\":[[:space:]]*\"[^\"]*\"" | head -1 | sed "s/.*\"result_file\":[[:space:]]*\"//; s/\"$//")"
case "$rf" in
  *medic*) ;;
  *) printf "%s" "{\"pass\":true,\"mode\":\"daily\",\"timestamp\":\"model\"}" > "$rf" ;;
esac
printf "%s" "{\"result\":\"model complete\",\"usage\":{\"input_tokens\":1,\"output_tokens\":1}}"
'
}

stub_model_in_progress() {
  make_stub_script claude '
for a in "$@"; do _last="$a"; done
rf="$(printf "%s" "$_last" | grep -oE "\"result_file\":[[:space:]]*\"[^\"]*\"" | head -1 | sed "s/.*\"result_file\":[[:space:]]*\"//; s/\"$//")"
case "$rf" in
  *medic*) ;;
  *) printf "%s" "{\"pass\":false,\"incomplete\":true,\"errors\":[\"run-in-progress: waiting on e2eIsolated\"],\"e2eIsolated\":{\"status\":\"run-in-progress\"}}" > "$rf" ;;
esac
printf "%s" "{\"result\":\"model ended early\",\"usage\":{\"input_tokens\":1,\"output_tokens\":1}}"
'
}

stub_model_in_progress_with_error() {
  make_stub_script claude '
for a in "$@"; do _last="$a"; done
rf="$(printf "%s" "$_last" | grep -oE "\"result_file\":[[:space:]]*\"[^\"]*\"" | head -1 | sed "s/.*\"result_file\":[[:space:]]*\"//; s/\"$//")"
case "$rf" in
  *medic*) ;;
  *) printf "%s" "{\"pass\":false,\"incomplete\":true,\"errors\":[\"run-in-progress: waiting on e2eIsolated\",\"vitest failed: 2 specs\"],\"e2eIsolated\":{\"status\":\"run-in-progress\"}}" > "$rf" ;;
esac
printf "%s" "{\"result\":\"model found a failure\",\"usage\":{\"input_tokens\":1,\"output_tokens\":1}}"
'
}

stub_model_hygiene_only() {
  make_stub_script claude '
for a in "$@"; do _last="$a"; done
if [ ! -e "'"$MODEL_PROMPT"'" ]; then
  printf "%s" "$_last" > "'"$MODEL_PROMPT"'"
fi
rf="$(printf "%s" "$_last" | grep -oE "\"result_file\":[[:space:]]*\"[^\"]*\"" | head -1 | sed "s/.*\"result_file\":[[:space:]]*\"//; s/\"$//")"
project="$(dirname "$(dirname "$rf")")"
if [ "${MODEL_CREATE_DIRT_DURING_RUN:-0}" = "1" ]; then
  printf "%s\n" "created by model" >"$project/CREATED_DURING_RUN"
fi
case "$rf" in
  *medic*) ;;
  *)
    printf "%s" "{\"pass\":false,\"mode\":\"daily\",\"timestamp\":\"model\",\"incomplete\":true,\"vitest\":{\"passed\":325,\"failed\":0,\"skipped\":0},\"pytest\":{\"passed\":265,\"failed\":0,\"skipped\":1},\"typecheck\":{\"errors\":0,\"warnings\":13},\"build\":{\"ok\":true},\"fixAttempts\":[],\"scriptChecks\":{\"dbAudit\":true,\"liveApiHealth200\":true,\"worktreeClean\":false},\"dbIssues\":[],\"errors\":[\"run-in-progress: waiting on e2eIsolated\",\"worktree not clean: pre-existing files present at run start, not touched by this run - notify-only\"],\"e2eIsolated\":{\"status\":\"run-in-progress\"}}" > "$rf"
    ;;
esac
printf "%s" "{\"result\":\"model found pre-existing hygiene only\",\"usage\":{\"input_tokens\":1,\"output_tokens\":1}}"
'
}

stub_model_pass_exit_9() {
  make_stub_script claude '
for a in "$@"; do _last="$a"; done
rf="$(printf "%s" "$_last" | grep -oE "\"result_file\":[[:space:]]*\"[^\"]*\"" | head -1 | sed "s/.*\"result_file\":[[:space:]]*\"//; s/\"$//")"
case "$rf" in
  *medic*) ;;
  *) printf "%s" "{\"pass\":true,\"mode\":\"daily\",\"timestamp\":\"model\"}" > "$rf" ;;
esac
printf "%s" "{\"result\":\"model partial\",\"usage\":{\"input_tokens\":1,\"output_tokens\":1}}"
exit 9
'
}

configure_gate() {
  local project="$1" command="$2" timeout_sec="${3:-5}"
  local modes="${4:-[\"daily\"]}" result_key="${5:-e2eIsolated}"
  cat >>"$project/.agents/config.toml" <<EOF

[release.blocking_gate]
command = "$command"
timeout_sec = $timeout_sec
modes = $modes
result_key = "$result_key"
${6:+warn_at = $6}
EOF
}

# fake_clock: `date` runs ahead by the seconds in $CLOCK, from noon UTC so that
# no test meets midnight by accident. A gate that adds to it seems to take that
# long.
fake_clock() {
  CLOCK="$BATS_TEST_TMPDIR/clock"
  echo $(( (129600 - $(date +%s) % 86400) % 86400 )) >"$CLOCK"
  make_stub_script date '
ahead="$(cat "'"$CLOCK"'")"
case "$*" in
  +%s) echo $(( $("'"$(command -v date)"'" +%s) + ahead )) ;;
  "-u +"*) exec python3 -c "
import sys, time
print(time.strftime(sys.argv[2][1:], time.gmtime(time.time() + int(sys.argv[1]))))" "$ahead" "$2" ;;
  *) exec "'"$(command -v date)"'" "$@" ;;
esac'
}

# timed_gate <name> <seconds> [limit] [warn_at] [modes] [exit]: a project whose
# gate seems to take that long.
timed_gate() {
  local gate="$BATS_TEST_TMPDIR/$1.sh"
  project="$(make_fixture_project "$1" can-merge-true.toml)"
  printf 'echo $(( $(cat "%s") + %s )) >"%s"\nexit %s\n' "$CLOCK" "$2" "$CLOCK" "${6:-0}" >"$gate"
  configure_gate "$project" "bash $gate" "${3:-100}" "${5:-[\"daily\"]}" e2eIsolated "${4:-}"
}

warnings() { notify_log | grep -c 'of its .*s limit' || true; }

job_end() {
  events_json | jq -c 'select(.event=="job.end" and (.svc|endswith("-release")))' | tail -1
}

wait_for_file() {
  local path="$1" i
  for i in $(seq 1 100); do
    [ -e "$path" ] && return 0
    sleep 0.02
  done
  return 1
}

@test "configured gate keeps prior public verdict and job.end private until one successful completion" {
  project="$(make_fixture_project blockpass can-merge-true.toml)"
  public="$project/tmp/blockpass-release-result.json"
  printf '%s' '{"pass":false,"timestamp":"prior"}' >"$public"
  prior="$(sha256sum "$public")"

  gate="$BATS_TEST_TMPDIR/blocking-pass.sh"
  started="$BATS_TEST_TMPDIR/gate-started"
  release="$BATS_TEST_TMPDIR/gate-release"
  calls="$BATS_TEST_TMPDIR/gate-calls"
  cat >"$gate" <<EOF
#!/usr/bin/env bash
echo call >>"$calls"
touch "$started"
while [ ! -e "$release" ]; do sleep 0.02; done
exit 0
EOF
  chmod +x "$gate"
  configure_gate "$project" "bash $gate"
  stub_model_pass

  QUARTET_DIR="$QUARTET_ROOT" QUARTET_EVENTS_DIR="$EVENTS_DIR" \
    QUARTET_NOTIFY_CMD="$NOTIFY_CMD" QUARTET_SOURCE=test \
    bash "$QUARTET_ROOT/agents/release/runner.sh" \
      --project "$project" --mode daily >"$BATS_TEST_TMPDIR/runner.out" 2>&1 &
  runner_pid=$!

  wait_for_file "$started"
  [ "$(sha256sum "$public")" = "$prior" ]
  [ -z "$(job_end)" ]
  touch "$release"
  wait "$runner_pid"

  [ "$(wc -l <"$calls" | tr -d ' ')" -eq 1 ]
  [ "$(jq -r '.pass' "$public")" = "true" ]
  [ "$(jq -r '.e2eIsolated.status' "$public")" = "completed" ]
  [ "$(jq -r '.e2eIsolated.pass' "$public")" = "true" ]
  [ "$(jq -r '.e2eIsolated.exitCode' "$public")" -eq 0 ]
  [ "$(job_end | jq -r '.status')" = "ok" ]
  [ "$(job_end | jq -r '.exit_code')" -eq 0 ]
  [ -z "$(find "$project/tmp" -maxdepth 1 -name '.*release-result.json' -print)" ]
  grep -q '"runner_owned": true' "$MODEL_PROMPT"
  grep -q '"result_key": "e2eIsolated"' "$MODEL_PROMPT"
}

@test "configured gate failure forces JSON event and runner exit to the same failure" {
  project="$(make_fixture_project blockfail can-merge-true.toml)"
  gate="$BATS_TEST_TMPDIR/blocking-fail.sh"
  calls="$BATS_TEST_TMPDIR/fail-calls"
  cat >"$gate" <<EOF
#!/usr/bin/env bash
echo call >>"$calls"
exit 7
EOF
  chmod +x "$gate"
  configure_gate "$project" "bash $gate"
  stub_model_pass

  run run_runner release "$project" --mode daily
  [ "$status" -eq 7 ]
  public="$project/tmp/blockfail-release-result.json"
  [ "$(wc -l <"$calls" | tr -d ' ')" -eq 1 ]
  [ "$(jq -r '.pass' "$public")" = "false" ]
  [ "$(jq -r '.e2eIsolated.status' "$public")" = "completed" ]
  [ "$(jq -r '.e2eIsolated.pass' "$public")" = "false" ]
  [ "$(jq -r '.e2eIsolated.exitCode' "$public")" -eq 7 ]
  [ "$(job_end | jq -r '.status')" = "fail" ]
  [ "$(job_end | jq -r '.exit_code')" -eq 7 ]
  jq -e '.errors[] | contains("e2eIsolated") and contains("exit 7")' "$public"
}

@test "configured gate timeout is identified in daily and hook verdicts" {
  project="$(make_fixture_project blocktimeout can-merge-true.toml)"
  gate="$BATS_TEST_TMPDIR/blocking-timeout.sh"
  printf '%s\n' '#!/usr/bin/env bash' 'sleep 2' >"$gate"
  chmod +x "$gate"
  configure_gate "$project" "bash $gate" 1 '["daily","hook"]'
  stub_model_in_progress_with_error

  for mode in daily hook; do
    run run_runner release "$project" --mode "$mode"
    [ "$status" -eq 124 ]
    public="$project/tmp/blocktimeout-release-result.json"
    jq -e '.pass == false and .e2eIsolated.status == "timed_out"
      and .e2eIsolated.exitCode == 124 and .e2eIsolated.timeoutSec == 1
      and (.errors | index("vitest failed: 2 specs") != null)' "$public"
    job_end | jq -e '.status == "fail" and .exit_code == 124
      and .gate == "e2eIsolated" and .gate_status == "timed_out" and .gate_budget_sec == 1
      and .category == "gate_timeout,error" and .elapsed_sec >= 1 and .budget_sec == 1'
    [ "$(warnings)" -eq 0 ]
    [ -z "$(events_json | jq -c 'select(.event=="release.hook.timeout")')" ]
  done
}

@test "a gate at 85% of its limit passes and warns once a day" {
  fake_clock
  timed_gate near 85
  stub_model_pass
  run run_runner release "$project" --mode daily
  [ "$status" -eq 0 ]
  job_end | jq -e '.status == "ok" and .exit_code == 0 and .budget_sec == 100
    and .elapsed_sec >= 85 and .elapsed_sec < 95 and (has("gate") | not)'
  notify_log
  [ "$(warnings)" -eq 1 ]
  notify_log | grep -E '^near-release \(gate time\)\|e2eIsolated passed, but took (8[5-9]|9[0-4])s of its 100s limit\. .*split it or raise \[release\.blocking_gate\] timeout_sec'
  events_json | jq -e 'select(.event == "notification.decision" and .class == "routine"
    and (.episode | startswith("gate-time:near:e2eIsolated:")))'

  run run_runner release "$project" --mode daily
  [ "$status" -eq 0 ]
  [ "$(warnings)" -eq 1 ]

  # Just after midnight UTC: the next day, but only 12 hours later.
  echo $(( $(cat "$CLOCK") + 43200 )) >"$CLOCK"
  run run_runner release "$project" --mode daily
  [ "$status" -eq 0 ]
  [ "$(warnings)" -eq 2 ]
}

@test "a gate at 50% of its limit is silent, and its time is recorded" {
  fake_clock
  timed_gate half 50
  stub_model_pass
  run run_runner release "$project" --mode daily
  [ "$status" -eq 0 ]
  [ "$(warnings)" -eq 0 ]
  job_end | jq -e '.elapsed_sec >= 50 and .elapsed_sec < 60 and .budget_sec == 100'
}

@test "warn_at moves the warning, and 0 turns it off" {
  fake_clock
  stub_model_pass
  timed_gate early 60 100 0.5
  run_runner release "$project" --mode daily
  [ "$(warnings)" -eq 1 ]
  timed_gate late 850 1000 0.95
  run_runner release "$project" --mode daily
  timed_gate off 99 100 0
  run_runner release "$project" --mode daily
  [ "$(warnings)" -eq 1 ]
}

@test "a gate that fails near its limit is reported once, as a failure" {
  fake_clock
  timed_gate broken 85 100 "" '["daily"]' 7
  stub_model_pass
  run run_runner release "$project" --mode daily
  [ "$status" -eq 7 ]
  [ "$(warnings)" -eq 0 ]
  job_end | jq -e '.gate_status == "completed" and .gate_budget_sec == 100 and .elapsed_sec >= 85 and .budget_sec == 100'
}

@test "a hook gate is measured against the time the hook had left" {
  fake_clock
  timed_gate hooked 850 5000 "" '["hook"]'
  fixture_replace_in_place "$project/.agents/config.toml" '^\[release\]$' '[release]\nhook_wall_clock_sec = 1000'
  stub_model_pass
  run run_runner release "$project" --mode hook
  [ "$status" -eq 0 ]
  job_end | jq -e '.budget_sec > 900 and .budget_sec <= 1000'
  notify_log | grep -E 'took 8[5-9][0-9]s of its [0-9]+s limit\. .*raise \[release\] hook_wall_clock_sec'
}

@test "model run-in-progress claim for runner-owned gate is never published as final" {
  project="$(make_fixture_project blockstale can-merge-true.toml)"
  configure_gate "$project" "true"
  stub_model_in_progress

  run run_runner release "$project" --mode daily
  [ "$status" -eq 0 ]
  public="$project/tmp/blockstale-release-result.json"
  [ "$(jq -r '.e2eIsolated.status' "$public")" = "completed" ]
  [ "$(jq -r '.e2eIsolated.pass' "$public")" = "true" ]
  [ "$(jq -r '.incomplete // false' "$public")" = "false" ]
  ! jq -e '.errors[]? | startswith("run-in-progress")' "$public" || false
  [ "$(jq -r '.pass' "$public")" = "true" ]
  [ "$(job_end | jq -r '.status')" = "ok" ]
  [ "$(job_end | jq -r '.exit_code')" -eq 0 ]
}

@test "successful gate preserves independent model failure while clearing its sentinel" {
  project="$(make_fixture_project blockindependent can-merge-true.toml)"
  configure_gate "$project" "true"
  stub_model_in_progress_with_error

  run run_runner release "$project" --mode daily
  [ "$status" -eq 1 ]
  public="$project/tmp/blockindependent-release-result.json"
  [ "$(jq -r '.e2eIsolated.status' "$public")" = "completed" ]
  [ "$(jq -r '.e2eIsolated.pass' "$public")" = "true" ]
  [ "$(jq -r '.incomplete // false' "$public")" = "false" ]
  [ "$(jq -r '.pass' "$public")" = "false" ]
  ! jq -e '.errors[]? | startswith("run-in-progress")' "$public" || false
  jq -e '.errors == ["vitest failed: 2 specs"]' "$public"
  [ "$(job_end | jq -r '.status')" = "fail" ]
}

@test "successful gate promotes unchanged pre-existing worktree hygiene and still notifies" {
  project="$(make_fixture_project blockhygiene can-merge-true.toml)"
  configure_gate "$project" "true"
  printf '\n[notify]\nsignal_level = "actionable"\n' >>"$project/.agents/config.toml"
  git -C "$project" add .agents/config.toml
  git -C "$project" commit -qm "configure release fixture"
  printf '%s\n' "pre-existing" >"$project/PREEXISTING"
  stub_model_hygiene_only

  run run_runner release "$project" --mode daily
  [ "$status" -eq 0 ]
  public="$project/tmp/blockhygiene-release-result.json"
  [ "$(jq -r '.pass' "$public")" = "true" ]
  [ "$(jq -r '.scriptChecks.worktreeClean' "$public")" = "false" ]
  [ "$(jq -r '.errors | length' "$public")" -eq 0 ]
  jq -e '.hygieneNotifications == [
    "worktree not clean: pre-existing files present at run start, not touched by this run - notify-only"
  ]' "$public"
  [ "$(job_end | jq -r '.status')" = "ok" ]
  decision="$(events_json | jq -c 'select(.event=="notification.decision")')"
  [ "$(jq -r '.class' <<<"$decision")" = "actionable" ]
  [ "$(jq -r '.outcome' <<<"$decision")" = "delivered" ]
  [[ "$(notify_log)" == *"pre-existing files present at run start"* ]]
  grep -q '"initial_worktree"' "$MODEL_PROMPT"
  grep -q '"dirty": true' "$MODEL_PROMPT"
  grep -Fq '?? PREEXISTING' "$MODEL_PROMPT"
}

@test "successful gate does not promote dirt first created during the model run" {
  project="$(make_fixture_project blocknewdirt can-merge-true.toml)"
  configure_gate "$project" "true"
  printf '\n[notify]\nsignal_level = "actionable"\n' >>"$project/.agents/config.toml"
  git -C "$project" add .agents/config.toml
  git -C "$project" commit -qm "configure release fixture"
  stub_model_hygiene_only
  export MODEL_CREATE_DIRT_DURING_RUN=1

  run run_runner release "$project" --mode daily
  [ "$status" -eq 1 ]
  public="$project/tmp/blocknewdirt-release-result.json"
  [ "$(jq -r '.pass' "$public")" = "false" ]
  [ "$(jq -r '.hygieneNotifications // [] | length' "$public")" -eq 0 ]
  jq -e '.errors == [
    "worktree not clean: pre-existing files present at run start, not touched by this run - notify-only"
  ]' "$public"
  [ "$(job_end | jq -r '.status')" = "fail" ]
  grep -q '"initial_worktree"' "$MODEL_PROMPT"
  grep -q '"dirty": false' "$MODEL_PROMPT"
}

@test "successful gate cannot turn a nonzero model exit into job.end ok" {
  project="$(make_fixture_project blockpartial can-merge-true.toml)"
  configure_gate "$project" "true"
  stub_model_pass_exit_9

  run run_runner release "$project" --mode daily
  [ "$status" -eq 9 ]
  public="$project/tmp/blockpartial-release-result.json"
  [ "$(jq -r '.pass' "$public")" = "true" ]
  [ "$(jq -r '.e2eIsolated.pass' "$public")" = "true" ]
  [ "$(job_end | jq -r '.status')" = "partial" ]
  [ "$(job_end | jq -r '.exit_code')" -eq 9 ]
}

@test "configured nonmatching mode does not stage or execute the gate" {
  project="$(make_fixture_project blockhook can-merge-true.toml)"
  marker="$BATS_TEST_TMPDIR/nonmatching-called"
  configure_gate "$project" "touch $marker" 5 '["daily"]'
  stub_model_pass

  run run_runner release "$project" --mode hook
  [ "$status" -eq 0 ]
  [ ! -e "$marker" ]
  [ "$(jq -r '.pass' "$project/tmp/blockhook-release-result.json")" = "true" ]
  [ -z "$(find "$project/tmp" -maxdepth 1 -name '.*release-result.json' -print)" ]
}

@test "absent blocking gate preserves direct model result behavior" {
  project="$(make_fixture_project blockabsent can-merge-true.toml)"
  stub_model_pass

  run run_runner release "$project" --mode daily
  [ "$status" -eq 0 ]
  public="$project/tmp/blockabsent-release-result.json"
  [ "$(jq -r '.pass' "$public")" = "true" ]
  [ "$(jq -r '.e2eIsolated // "absent"' "$public")" = "absent" ]
  job_end | jq -e '(has("elapsed_sec") or has("budget_sec")) | not'
  ! grep -q '"runner_owned_gate"' "$MODEL_PROMPT" || false
  grep -q '"initial_worktree"' "$MODEL_PROMPT"
  grep -q '"dirty": false' "$MODEL_PROMPT"
}

@test "malformed blocking gate fails with exit 2 before model result or events" {
  cases=(
    'command = ""|timeout_sec = 5|modes = ["daily"]|result_key = "gate"'
    'command = "true"|timeout_sec = 0|modes = ["daily"]|result_key = "gate"'
    'command = "true"|timeout_sec = 5|modes = []|result_key = "gate"'
    'command = "true"|timeout_sec = 5|modes = ["post-merge"]|result_key = "gate"'
    'command = "true"|timeout_sec = 5|modes = ["daily"]|result_key = ""'
    'command = "true"|timeout_sec = 5|modes = ["daily"]|result_key = "gate"|extra = true'
    'command = "true"|timeout_sec = 5|modes = ["daily"]|result_key = "gate"|warn_at = 80'
    'command = "true"|timeout_sec = 5|modes = ["daily"]|result_key = "gate"|warn_at = -0.5'
    'command = "true"|timeout_sec = 5|modes = ["daily"]|result_key = "gate"|warn_at = "0.8"'
    'command = "true"|timeout_sec = 5|modes = ["daily"]|result_key = "gate"|warn_at = false'
  )
  make_stub claude 99

  i=0
  for fields in "${cases[@]}"; do
    i=$((i + 1))
    project="$(make_fixture_project "badgate$i" can-merge-true.toml)"
    {
      printf '\n[release.blocking_gate]\n'
      tr '|' '\n' <<<"$fields"
    } >>"$project/.agents/config.toml"

    run run_runner release "$project" --mode daily
    [ "$status" -eq 2 ]
    [[ "$output" == *"warn_at (0 to 1)"* ]]
    [ ! -e "$project/tmp/badgate$i-release-result.json" ]
  done
  [ "$(stub_calls claude)" -eq 0 ]
  [ -z "$(events_json)" ]
}

@test "hook and daily gates inherit the caller's display" {
  project="$(make_fixture_project blockdisplay can-merge-true.toml)"
  gate="$BATS_TEST_TMPDIR/display.sh"
  cat >"$gate" <<'GATE'
#!/usr/bin/env bash
test "$DISPLAY" = ":73"
GATE
  configure_gate "$project" "bash $gate" 5 '["daily","hook"]'
  stub_model_pass
  export DISPLAY=:73
  for mode in hook daily; do
    run run_runner release "$project" --mode "$mode"
    [ "$status" -eq 0 ]
    job_end | jq -e '.svc=="blockdisplay-release" and .status=="ok"'
  done
}
