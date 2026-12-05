#!/usr/bin/env bats
#
# medic-repair-cooldown.bats — a failure that already has an incident-repair
# proposal must not be re-classified on every scan tick when
# [medic] freeze_proposed_repairs is true. Unset/false keeps today's behavior.
# Every external binary is a PATH stub — no network, no GitHub, no model.

bats_require_minimum_version 1.5.0

setup() {
  load helpers
  quartet_setup
}

# prep <extra [medic] config line or empty>
prep() {
  P="$(make_git_topology "$BATS_TEST_TMPDIR/topo")"
  mkdir -p "$P/.agents" "$P/tmp"
  sed "s/__PROJECT_NAME__/rc1/g" "$FIXTURES_DIR/branch-present.toml" >"$P/.agents/config.toml"
  if [ -n "$1" ]; then
    sed -i.bak "/^\[medic\]/a\\
$1" "$P/.agents/config.toml"
    grep -q "^$1\$" "$P/.agents/config.toml"
  fi
  printf '# rc1 — medic\nFixture prompt.\n' >"$P/.agents/medic.md"

  OPS_JSON="$BATS_TEST_TMPDIR/ops.json"
  jq -n '{cron:[], systemd:[{name:"rc1-web", state:"failed", description:"web", timerSchedule:""}]}' \
    >"$OPS_JSON"
  IID="$(printf '%s' "systemd-failed rc1-web $(date -u +%Y-%m-%d)" | sha256sum | awk '{print $1}')"
  jq -n --arg iid "$IID" \
    '{pass:true, errors:[], incidents_classified:[
       {incident_id:$iid, class:"regression", action:"propose_repair",
        surface:"runners", source:"systemd", incident_summary:"web unit failed"}]}' \
    >"$BATS_TEST_TMPDIR/classification.json"
  CLAUDE_CALLS="$BATS_TEST_TMPDIR/claude-calls"
  make_stub_script claude \
    "echo call >>'$CLAUDE_CALLS'; cp '$BATS_TEST_TMPDIR/classification.json' '$P/tmp/medic-result.json'; exit 0"
}

scan() {
  run env QUARTET_EVENTS_DIR="$EVENTS_DIR" QUARTET_NOTIFY_CMD="$NOTIFY_CMD" \
    QUARTET_OPS_JSON="$OPS_JSON" QUARTET_SOURCE="test" \
    bash "$QUARTET_ROOT/agents/medic/runner.sh" --project "$P" --mode scan
  [ "$status" -eq 0 ]
}

calls() { wc -l <"$CLAUDE_CALLS" | tr -d ' '; }
reason() { jq -r --arg iid "$IID" '.cooldowns[$iid].reason // "none"' "$P/tmp/medic-state.json"; }

@test "freeze_proposed_repairs=true: a proposed repair is not re-classified next tick" {
  prep "freeze_proposed_repairs = true"
  scan
  [ "$(reason)" = "repair_proposed" ]
  scan
  [ "$(calls)" = "1" ]
}

@test "freeze_proposed_repairs=true: an already-open repair (duplicate) also freezes" {
  prep "freeze_proposed_repairs = true"
  scan
  rm "$P/tmp/medic-state.json"
  scan   # proposal is still open -> duplicate
  [ "$(reason)" = "repair_proposed" ]
  scan
  [ "$(calls)" = "2" ]
}

@test "freeze_proposed_repairs=true: a failed proposal write does NOT freeze" {
  prep "freeze_proposed_repairs = true"
  jq '.incidents_classified[0].incident_summary = ""' \
    "$BATS_TEST_TMPDIR/classification.json" >"$BATS_TEST_TMPDIR/c2"
  mv "$BATS_TEST_TMPDIR/c2" "$BATS_TEST_TMPDIR/classification.json"
  scan
  [ "$(reason)" = "none" ]
}

@test "freeze_proposed_repairs unset: no cooldown, re-classified every tick" {
  prep ""
  scan
  scan
  [ "$(reason)" = "none" ]
  [ "$(calls)" = "2" ]
}

@test "freeze_proposed_repairs=false: same as unset" {
  prep "freeze_proposed_repairs = false"
  scan
  scan
  [ "$(reason)" = "none" ]
  [ "$(calls)" = "2" ]
}
