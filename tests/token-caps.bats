#!/usr/bin/env bats
#
# token-caps.bats — ticket bopthere#042: retire the legacy generation.
#
# Conformance gates (would have caught the drift):
#   1. no dollar caps anywhere in the runners (D-O1: caps are token-based)
#   2. no retired display names in the live tree (post-rename vocabulary only)
# Regression cases:
#   3. medic daily token gate, svc-scoped (foreign projects must not count)
#   4. medic post-result abort surfaced as job.end status=partial
#   5. every runner records real token usage on job.end
#   6. every `claude -p` call is wrapped in `timeout` (runaway guard)
#   7. --check-config advertises the renamed, token-based budget keys
#
# NOTE: the retired names never appear literally in this file — the grep in
# test 2 scans tests/ too, so patterns are built from split strings.

bats_require_minimum_version 1.5.0

setup() {
  load helpers
  quartet_setup
}

# ---------------------------------------------------------------------------
# Local helpers
# ---------------------------------------------------------------------------

# Retired-name regex, assembled so this file never contains the words.
banned_regex() {
  printf '\\b%s%s\\b|\\b%s%s\\b' "au" "gur" "guar" "dian"
}

# fix_trunk <project-dir> — absent-keys.toml deliberately omits `branch`
# and fixtures have no origin; pin trunk so detect-trunk resolves.
fix_trunk() {
  fixture_replace_in_place "$1/.agents/config.toml" \
    '\A' $'branch = "main"\n' 1
}

# stage_ops_incident <project-dir> <name> — a failed systemd unit in ops.json
# so a medic scan detects exactly one candidate. Sets globals OPS_JSON and
# IID (the incident id the classifier stub must answer with). Must run in
# the test body, NOT a command substitution — it sets variables.
stage_ops_incident() {
  local p="$1" name="$2"
  UNIT="$name-web"
  OPS_JSON="$BATS_TEST_TMPDIR/ops.json"
  jq -n --arg u "$UNIT" \
    '{cron:[], systemd:[{name:$u, state:"failed", description:"web", timerSchedule:""}]}' \
    >"$OPS_JSON"
  export OPS_JSON
  make_stub_script systemctl 'exit 0'
  IID="$(printf '%s' "systemd-failed $UNIT $(date -u +%Y-%m-%d)" | sha256sum | awk '{print $1}')"
}

# classify_stub <project-dir> <incident-id> [extra-body]
# A claude stub that writes a benign (notify-class) classification result,
# then runs [extra-body] (e.g. `exit 1` or printing a usage envelope).
classify_stub() {
  local p="$1" iid="$2" extra="${3:-exit 0}"
  jq -n --arg iid "$iid" \
    '{pass:true, errors:[], incidents_classified:[
       {incident_id:$iid, class:"infra", action:"notify",
        surface:"runners", source:"systemd",
        incident_summary:"web unit failed", hypothesis:"transient"}]}' \
    >"$BATS_TEST_TMPDIR/classification.json"
  make_stub_script claude \
    "cp '$BATS_TEST_TMPDIR/classification.json' '$p/tmp/medic-result.json'
$extra"
}

run_medic_scan() {
  run env QUARTET_DIR="$QUARTET_ROOT" \
    QUARTET_EVENTS_DIR="$EVENTS_DIR" \
    QUARTET_NOTIFY_CMD="$NOTIFY_CMD" \
    QUARTET_OPS_JSON="$OPS_JSON" \
    QUARTET_SOURCE="test" \
    bash "$QUARTET_ROOT/agents/medic/runner.sh" --project "$1" --mode scan
}

# seed_tokens <svc> <n> — a prior job.end with token usage in today's stream.
seed_tokens() {
  jq -nc --arg svc "$1" --argjson n "$2" \
    '{ts:"2026-01-01T00:00:00Z", svc:$svc, event:"job.end", role:"medic",
      mode:"scan", status:"ok", tokens:$n}' >>"$(events_file)"
}

# The canonical claude --output-format json envelope with 1000+200 tokens.
usage_envelope() {
  printf '%s' '{"type":"result","result":"done","usage":{"input_tokens":1000,"output_tokens":200}}'
}

last_job_end() {
  events_json | jq -c 'select(.event=="job.end")' | tail -1
}

# ---------------------------------------------------------------------------
# 1+2. Conformance gates
# ---------------------------------------------------------------------------

@test "conformance: no dollar caps left in any runner" {
  run grep -rn 'max-budget-usd\|MEDIC_BUDGET' "$QUARTET_ROOT/agents"
  echo "$output"
  [ "$status" -ne 0 ]
}

@test "conformance: no retired display names in the live tree" {
  run grep -rniE "$(banned_regex)" \
    "$QUARTET_ROOT/agents" "$QUARTET_ROOT/install.sh" \
    "$QUARTET_ROOT/skills" "$QUARTET_ROOT/tests"
  echo "$output"
  [ "$status" -ne 0 ]
}

@test "conformance: every scheduled runner notification declares a class" {
  run bash -c '
    grep -hE "^[[:space:]]*quartet_notify " \
      "$1"/agents/{build,release,scribe,medic,overseer}/runner.sh |
      grep -v -- "--class"
  ' _ "$QUARTET_ROOT"
  [ "$status" -eq 1 ]
  [ -z "$output" ]
}

# ---------------------------------------------------------------------------
# 3. Medic daily token gate — svc-scoped
# ---------------------------------------------------------------------------

@test "medic gate: over-cap own-svc tokens -> skip event, claude NOT invoked" {
  p="$(make_fixture_project tokgate absent-keys.toml)"
  fix_trunk "$p"
  printf 'budget_tokens_daily = 1000000\n' >>"$p/.agents/config.toml"
  stage_ops_incident "$p" tokgate
  classify_stub "$p" "$IID"
  seed_tokens "tokgate-medic" 2000000
  seed_tokens "other-medic" 5

  run_medic_scan "$p"
  echo "$output"
  [ "$status" -eq 0 ]
  [ "$(stub_calls claude)" -eq 0 ]
  events_json | jq -e 'select(.event=="medic.skipped" and .reason=="budget")' >/dev/null
  last_job_end | jq -e '.status=="skipped" and .reason=="budget"' >/dev/null
  events_json | jq -e 'select(.event=="notification.decision" and .class=="routine")' >/dev/null
}

@test "medic gate: foreign-svc tokens do NOT count -> claude still invoked" {
  p="$(make_fixture_project tokforeign absent-keys.toml)"
  fix_trunk "$p"
  printf 'budget_tokens_daily = 1000000\n' >>"$p/.agents/config.toml"
  stage_ops_incident "$p" tokforeign
  classify_stub "$p" "$IID"
  seed_tokens "other-medic" 2000000

  run_medic_scan "$p"
  echo "$output"
  [ "$status" -eq 0 ]
  [ "$(stub_calls claude)" -ge 1 ]
}

# ---------------------------------------------------------------------------
# 4. Abort surfaced
# ---------------------------------------------------------------------------

@test "medic abort: nonzero claude exit with usable result -> job.end status=partial" {
  p="$(make_fixture_project tokabort absent-keys.toml)"
  fix_trunk "$p"
  stage_ops_incident "$p" tokabort
  classify_stub "$p" "$IID" "exit 1"

  run_medic_scan "$p"
  echo "$output"
  last_job_end | jq -e '.status=="partial" and .claude_exit==1' >/dev/null
}

# ---------------------------------------------------------------------------
# 5. Token accounting on job.end — all four runners
# ---------------------------------------------------------------------------

@test "tokens: medic job.end carries real usage from the json envelope" {
  p="$(make_fixture_project tokmedic absent-keys.toml)"
  fix_trunk "$p"
  stage_ops_incident "$p" tokmedic
  classify_stub "$p" "$IID" "printf '%s' '$(usage_envelope)'"

  run_medic_scan "$p"
  echo "$output"
  last_job_end | jq -e '.tokens==1200' >/dev/null
}

@test "tokens: build job.end carries real usage" {
  p="$(make_fixture_project tokbuild absent-keys.toml)"
  fix_trunk "$p"
  git -C "$p" add -A && git -C "$p" commit -qm "fixture: pin trunk"
  make_stub_script claude \
    "printf '{\"pass\":true,\"items\":[]}' >'$p/tmp/tokbuild-build-result.json'
printf '%s' '$(usage_envelope)'"
  make_stub gh 0
  run run_runner build "$p" --mode live
  echo "$output"
  last_job_end | jq -e '.tokens==1200' >/dev/null
}

@test "outcome lineage: build emits compact work outcome and available token classes" {
  p="$(make_fixture_project toklineage absent-keys.toml)"
  fix_trunk "$p"
  printf '\n[telemetry]\noutcome_lineage = true\n' >>"$p/.agents/config.toml"
  git -C "$p" add -A && git -C "$p" commit -qm "fixture: pin lineage"
  make_stub_script claude \
    "printf '%s' '{\"pass\":true,\"items\":[{\"id\":\"fyi_opaque_1\",\"classification\":\"ATTEMPT\",\"outcome\":\"pr_opened\",\"upstream_work_id\":\"ticket:opaque-parent\",\"pr_url\":\"https://example.invalid/pull/7\",\"branch\":\"build/fyi_opaque_1\",\"commit_sha\":\"0123456789abcdef0123456789abcdef01234567\",\"files_planned\":[\"PRIVATE_FILE\"],\"reason\":\"PRIVATE_RESULT_BODY\"}]}' >'$p/tmp/toklineage-build-result.json'
printf '%s' '{\"result\":\"PRIVATE_MESSAGE\",\"usage\":{\"input_tokens\":1000,\"cache_read_input_tokens\":300,\"cache_creation_input_tokens\":40,\"output_tokens\":200,\"reasoning_output_tokens\":20}}'"
  make_stub gh 0

  run run_runner build "$p" --mode live
  [ "$status" -eq 0 ]
  work="$(events_json | jq -c 'select(.event=="build.work.outcome")')"
  jq -e '
    .work_id=="fyi_opaque_1" and .classification=="ATTEMPT"
    and .upstream_work_id=="ticket:opaque-parent"
    and .outcome=="pr_opened" and .pr_url=="https://example.invalid/pull/7"
    and .branch=="build/fyi_opaque_1"
    and .commit_sha=="0123456789abcdef0123456789abcdef01234567"
    and (([keys[]] | any(.=="prompt" or .=="message" or .=="diff" or
      .=="filename" or .=="files_planned" or .=="reason" or .=="result")) | not)
  ' <<<"$work" >/dev/null
  last_job_end | jq -e '
    .provider=="claude" and .model=="sonnet"
    and .input_tokens==1000 and .cache_read_tokens==300
    and .cache_write_tokens==40 and .output_tokens==200
    and .reasoning_tokens==20 and .tokens==1200
  ' >/dev/null
}

@test "outcome lineage: unsafe upstream work id rejects the work event without leaking result content" {
  p="$(make_fixture_project tokbadupstream absent-keys.toml)"
  fix_trunk "$p"
  printf '\n[telemetry]\noutcome_lineage = true\n' >>"$p/.agents/config.toml"
  git -C "$p" add -A && git -C "$p" commit -qm "fixture: pin lineage"
  make_stub_script claude \
    "printf '%s' '{\"pass\":true,\"items\":[{\"id\":\"safe-work\",\"classification\":\"ATTEMPT\",\"outcome\":\"pr_opened\",\"upstream_work_id\":\"../../PRIVATE_UPSTREAM\",\"reason\":\"PRIVATE_RESULT_BODY\"}]}' >'$p/tmp/tokbadupstream-build-result.json'
printf '%s' '{\"result\":\"PRIVATE_MESSAGE\",\"usage\":{\"input_tokens\":3,\"output_tokens\":2}}'"
  make_stub gh 0

  run run_runner build "$p" --mode live
  [ "$status" -eq 0 ]
  ! events_json | jq -e 'select(.event=="build.work.outcome")' >/dev/null || false
  ! events_json | grep -qE 'PRIVATE_UPSTREAM|PRIVATE_RESULT_BODY|PRIVATE_MESSAGE|\.\./' || false
}

@test "outcome lineage: malformed token classes are omitted rather than stringified" {
  p="$(make_fixture_project tokbadclass absent-keys.toml)"
  fix_trunk "$p"
  printf '\n[telemetry]\noutcome_lineage = true\n' >>"$p/.agents/config.toml"
  git -C "$p" add -A && git -C "$p" commit -qm "fixture: pin lineage"
  make_stub_script claude \
    "printf '%s' '{\"pass\":true,\"items\":[]}' >'$p/tmp/tokbadclass-build-result.json'
printf '%s' '{\"result\":\"done\",\"usage\":{\"input_tokens\":7,\"cache_read_input_tokens\":\"PRIVATE_TOKEN\",\"output_tokens\":5}}'"
  make_stub gh 0

  run run_runner build "$p" --mode live
  [ "$status" -eq 0 ]
  last_job_end | jq -e '
    .tokens==12 and .input_tokens==7 and .output_tokens==5
    and has("cache_read_tokens") == false
  ' >/dev/null
  ! events_json | grep -q 'PRIVATE_TOKEN' || false
}

@test "tokens: release job.end carries real usage" {
  p="$(make_fixture_project tokrel absent-keys.toml)"
  fix_trunk "$p"
  make_stub_script claude \
    "printf '{\"pass\":true}' >'$p/tmp/tokrel-release-result.json'
printf '%s' '$(usage_envelope)'"
  run run_runner release "$p" --mode daily
  echo "$output"
  last_job_end | jq -e '.tokens==1200' >/dev/null
}

@test "tokens: scribe job.end carries real usage" {
  p="$(make_fixture_project tokscribe absent-keys.toml)"
  fix_trunk "$p"
  make_stub_script claude \
    "printf '{\"pass\":true}' >'$p/tmp/tokscribe-scribe-result.json'
printf '%s' '$(usage_envelope)'"
  run run_runner scribe "$p" --mode daily
  echo "$output"
  last_job_end | jq -e '.tokens==1200' >/dev/null
}

# ---------------------------------------------------------------------------
# 6. Runaway guard
# ---------------------------------------------------------------------------

@test "timeout: no bare 'claude -p' in any runner; the dispatcher guards it" {
  # The literal model invocation now lives ONLY in agents/lib/spawn.sh; no
  # runner spawns claude directly (comments don't count — anchor to stmt start).
  for r in medic build release scribe design; do
    run grep -nE '^[[:space:]]*claude -p' "$QUARTET_ROOT/agents/$r/runner.sh"
    echo "$r: $output"
    [ "$status" -ne 0 ]
  done
  run grep -nE '^[[:space:]]*claude -p' "$QUARTET_ROOT/agents/release/critic-watch.sh"
  echo "critic-watch: $output"
  [ "$status" -ne 0 ]

  # The dispatcher wraps the invocation in `timeout "$timeout_val"` when the
  # caller requests a timeout (the runaway guard, preserved). The stall-retry
  # refactor moved this into the per-harness `inv` array fed to _run_harness;
  # the guard token is unchanged and still present on every harness path.
  run grep -cF 'inv+=(timeout "$timeout_val")' "$QUARTET_ROOT/agents/lib/spawn.sh"
  echo "spawn.sh timeout guard count: $output"
  [ "${output:-0}" -ge 1 ]

  # Every timeout-bearing role passes a non-empty --timeout to spawn_model
  # (design and the shoulder critic historically pass none — preserved).
  for r in medic release scribe; do
    run grep -cE -- '--timeout[[:space:]]+[^[:space:]]' "$QUARTET_ROOT/agents/$r/runner.sh"
    echo "$r --timeout passers: $output"
    [ "${output:-0}" -ge 1 ]
  done
  run grep -cE -- '--timeout[[:space:]]+[^[:space:]]' "$QUARTET_ROOT/agents/build/runner.sh"
  echo "build --timeout passers: $output"
  [ "${output:-0}" -ge 2 ]   # build has two spawn sites (live + ticket)
}

# ---------------------------------------------------------------------------
# 7. Renamed, token-based keys in --check-config
# ---------------------------------------------------------------------------

@test "check-config: token budget keys, no dollar or retired-name keys" {
  p="$(make_fixture_project tokcfg absent-keys.toml)"
  fix_trunk "$p"
  run run_runner medic "$p" --check-config
  echo "$output"
  [ "$status" -eq 0 ]
  jq -e '.budgets.budget_tokens_daily' <<<"$output" >/dev/null
  jq -e '.budgets.build_wall_clock_sec' <<<"$output" >/dev/null
  run jq -e '.budgets.claude_usd' <<<"$output"
  [ "$status" -ne 0 ]
}

# ---------------------------------------------------------------------------
# 8. Probe resolve passthrough (hairpin-NAT workaround, 2026-07-23)
# ---------------------------------------------------------------------------

@test "probes: optional resolve key is passed to curl as --resolve" {
  p="$(make_fixture_project tokprobe absent-keys.toml)"
  fix_trunk "$p"
  cat >>"$p/.agents/config.toml" <<'TOML'

[[medic.probes]]
name          = "local-site"
url           = "https://example.test/"
expect_status = 200
resolve       = "example.test:443:127.0.0.1"
TOML
  make_stub_script curl 'printf "200"'
  make_stub_script claude 'exit 0'
  make_stub_script systemctl 'exit 0'
  OPS_JSON="$BATS_TEST_TMPDIR/ops.json"
  jq -n '{cron:[], systemd:[]}' >"$OPS_JSON"
  export OPS_JSON

  run_medic_scan "$p"
  echo "$output"
  [ "$status" -eq 0 ]
  stub_argv curl | grep -q -- '--resolve example.test:443:127.0.0.1'
}

# ---------------------------------------------------------------------------
# 8b. One connection blip is not an outage (2026-12): a live-data probe got a
#     single curl 000 on five separate days, 25/25 healthy on re-check, and
#     each froze an incident for 24h. A miss is retried before it counts.
# ---------------------------------------------------------------------------

# probe_fixture <name> [extra probe keys] — one probe + a curl that answers
# from $CURL_CODES (space-separated, one per call; the last one repeats).
probe_fixture() {
  p="$(make_fixture_project "$1" absent-keys.toml)"
  fix_trunk "$p"
  cat >>"$p/.agents/config.toml" <<TOML

[[medic.probes]]
name            = "live-data"
url             = "https://example.test/data.json"
expect_status   = 200
retry_delay_sec = 0
${2:-}
TOML
  export CURL_COUNT="$BATS_TEST_TMPDIR/curl.count"
  : >"$CURL_COUNT"
  make_stub_script curl '
echo x >>"$CURL_COUNT"
n="$(wc -l <"$CURL_COUNT" | tr -d " ")"
set -- $CURL_CODES
[ "$n" -gt "$#" ] && n="$#"
eval "printf %s \"\${$n}\""'
  make_stub_script claude 'exit 0'
  make_stub_script systemctl 'exit 0'
  OPS_JSON="$BATS_TEST_TMPDIR/ops.json"
  jq -n '{cron:[], systemd:[]}' >"$OPS_JSON"
  export OPS_JSON
}

probe_incidents() { jq '[.[] | select(.source=="probe")] | length' "$p/tmp/medic-incidents-current.json"; }

@test "probes: a single 000 followed by a healthy answer is not an incident" {
  probe_fixture tokblip
  export CURL_CODES="000 200"

  run_medic_scan "$p"
  [ "$status" -eq 0 ]
  [ "$(wc -l <"$CURL_COUNT" | tr -d ' ')" = "2" ]
  [ "$(probe_incidents)" = "0" ]
  grep -q 'probe live-data OK (200)' "$p/tmp/"*-last-run.log
}

@test "probes: a miss on the retry too is still an incident" {
  probe_fixture tokdown
  export CURL_CODES="000 000"

  run_medic_scan "$p"
  [ "$(wc -l <"$CURL_COUNT" | tr -d ' ')" = "2" ]
  [ "$(probe_incidents)" = "1" ]
}

@test "probes: a healthy first answer is asked once; retries = 0 never retries" {
  probe_fixture tokonce
  export CURL_CODES="200"
  run_medic_scan "$p"
  [ "$(wc -l <"$CURL_COUNT" | tr -d ' ')" = "1" ]

  probe_fixture toknoretry 'retries = 0'
  export CURL_CODES="000 200"
  run_medic_scan "$p"
  [ "$(wc -l <"$CURL_COUNT" | tr -d ' ')" = "1" ]
  [ "$(probe_incidents)" = "1" ]
}

# ---------------------------------------------------------------------------
# 9. [[medic.checks]] subprocesses see an EXPORTED QUARTET_DIR (2026-07-23).
#    Checks run in a fresh `bash -c`, so an unexported QUARTET_DIR reaches them
#    empty — breaking `cmd = bash "$QUARTET_DIR/install.sh" --doctor ...`.
#    This case fails on the real defect (drop the export → qd-seen.txt empty).
# ---------------------------------------------------------------------------

@test "checks: a [[medic.checks]] cmd sees the exported QUARTET_DIR" {
  p="$(make_fixture_project tokcheck absent-keys.toml)"
  fix_trunk "$p"
  cat >>"$p/.agents/config.toml" <<'TOML'

[[medic.checks]]
name        = "qd-visible"
cmd         = "printf '%s' \"$QUARTET_DIR\" > qd-seen.txt"
timeout_sec = 10
TOML
  make_stub_script claude 'exit 0'
  make_stub_script systemctl 'exit 0'
  OPS_JSON="$BATS_TEST_TMPDIR/ops.json"
  jq -n '{cron:[], systemd:[]}' >"$OPS_JSON"

  # Invoke WITHOUT QUARTET_DIR in the environment — exactly like the live unit,
  # whose baked env carries only NOTIFY/OPS/EVENTS. The runner self-resolves
  # QUARTET_DIR as a plain var; only the explicit `export` makes it reach the
  # `bash -c` check subprocess. (Passing it via env, as run_medic_scan does,
  # would mask the defect — an env var is inherited whether or not re-exported.)
  run env -u QUARTET_DIR \
    QUARTET_EVENTS_DIR="$EVENTS_DIR" \
    QUARTET_NOTIFY_CMD="$NOTIFY_CMD" \
    QUARTET_OPS_JSON="$OPS_JSON" \
    QUARTET_SOURCE="test" \
    bash "$QUARTET_ROOT/agents/medic/runner.sh" --project "$p" --mode scan
  echo "$output"
  [ "$status" -eq 0 ]
  [ -f "$p/qd-seen.txt" ]
  [ "$(cat "$p/qd-seen.txt")" = "$QUARTET_ROOT" ]   # non-empty AND correct
}
