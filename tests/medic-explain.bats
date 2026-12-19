#!/usr/bin/env bats
# tests/medic-explain.bats — under `[explain] required`, the repair proposal
# medic opens for a regression carries a plain-language `explain` object. The
# classifier writes for the next agent, so a single-purpose writer call
# (agents/lib/explain.sh) produces the owner's version after the proposal is
# stored.
#
# No model: `claude` call 1 is the classifier (it writes the result file),
# every later call is the explanation writer.

bats_require_minimum_version 1.5.0

setup() {
  load helpers
  quartet_setup
  GOOD_EXPLAIN='{"in_short":"The part of the shop that serves pages to visitors stopped overnight and has not come back by itself.","whats_wrong":"Visitors may see an error page. The watcher found it stopped once today. A change made yesterday is probably the cause, which is unconfirmed.","if_approved":"The cause is confirmed and fixed, and the pages are served again.","if_denied":"The pages stay down until someone restarts or fixes them by hand.","risk":"Moderate. The fix touches the part that serves every page, so the automatic tests run first. The change can be taken back.","words":[{"word":"web unit","means":"the background program that serves the pages of the site"}]}'
  BAD_EXPLAIN="$(jq -c '.risk = "Low."' <<<"$GOOD_EXPLAIN")"
}

install_agents() {
  local dir="$1" name="$2"
  mkdir -p "$dir/.agents" "$dir/tmp"
  sed "s/__PROJECT_NAME__/$name/g" "$FIXTURES_DIR/branch-present.toml" >"$dir/.agents/config.toml"
  local a
  for a in release build medic scribe design; do
    printf '# %s — %s\nFixture prompt.\n' "$name" "$a" >"$dir/.agents/$a.md"
  done
  grep -q '^tmp/$' "$dir/.gitignore" 2>/dev/null || printf 'tmp/\n' >>"$dir/.gitignore"
}

commit_all() {
  local br; br="$(git -C "$1" rev-parse --abbrev-ref HEAD)"
  git -C "$1" add -A
  git -C "$1" commit -q -m "fixture: install .agents"
  git -C "$1" push -q origin "$br"
}

# regression_fixture <name> [toml...] — a project whose web unit is failed and
# whose classifier calls it a regression. Sets P, UNIT, MENTAT_RESULT.
regression_fixture() {
  local name="$1"
  shift
  P="$(make_git_topology "$BATS_TEST_TMPDIR/topo")"
  install_agents "$P" "$name"
  [ "$#" -eq 0 ] || printf '\n%s\n' "$@" >>"$P/.agents/config.toml"
  commit_all "$P"
  UNIT="$name-web"
  OPS_JSON="$BATS_TEST_TMPDIR/ops.json"
  MENTAT_RESULT="$P/tmp/$name-design-result.json"
  jq -n --arg u "$UNIT" \
    '{cron:[], systemd:[{name:$u, state:"failed", description:"web", timerSchedule:""}]}' >"$OPS_JSON"
  local iid
  iid="$(printf '%s' "systemd-failed $UNIT $(date -u +%Y-%m-%d)" | sha256sum | awk '{print $1}')"
  jq -n --arg iid "$iid" \
    '{pass:true, errors:[], incidents_classified:[
       {incident_id:$iid, class:"regression", action:"propose_repair",
        surface:"runners", source:"systemd",
        incident_summary:"web unit failed",
        hypothesis:"a recent commit broke web"}]}' >"$BATS_TEST_TMPDIR/classification.json"
  make_stub_script systemctl '
case "$*" in
  *list-units*) echo "'"$UNIT"' loaded failed"; exit 0 ;;
  *) exit 0 ;;
esac'
}

# medic_claude <writer-reply> — call 1 classifies, later calls answer as the
# explanation writer. Prompts are kept at $REPLIES/prompt.N.
medic_claude() {
  REPLIES="$SHIM_LOG/claude-replies"
  mkdir -p "$REPLIES"
  jq -cn --arg r "$1" \
    '{type:"result", result:$r, usage:{input_tokens:900, output_tokens:100}}' >"$REPLIES/writer"
  make_stub_script claude "
n=\$(( \$(cat '$REPLIES/count' 2>/dev/null || echo 0) + 1 ))
echo \"\$n\" > '$REPLIES/count'
printf '%s' \"\${@: -1}\" > '$REPLIES/prompt.'\"\$n\"
if [ \"\$n\" -eq 1 ]; then
  cp '$BATS_TEST_TMPDIR/classification.json' '$P/tmp/medic-result.json'
  printf '%s' '{\"type\":\"result\",\"result\":\"done\",\"usage\":{\"input_tokens\":1000,\"output_tokens\":200}}'
else
  cat '$REPLIES/writer'
fi"
}

run_scan() {
  run env QUARTET_DIR="$QUARTET_ROOT" QUARTET_EVENTS_DIR="$EVENTS_DIR" \
    QUARTET_NOTIFY_CMD="$NOTIFY_CMD" QUARTET_OPS_JSON="$OPS_JSON" QUARTET_SOURCE="test" \
    bash "$QUARTET_ROOT/agents/medic/runner.sh" --project "$P" --mode scan
}

explained() { events_json | jq -c 'select(.event=="design.proposal.explained")'; }
job_end() { events_json | jq -c 'select(.event=="job.end")' | tail -1; }

# ---------------------------------------------------------------------------

@test "[explain] unset: one model call, no explanation and no explained event" {
  regression_fixture mexoff
  medic_claude "$GOOD_EXPLAIN"
  run_scan
  [ "$status" -eq 0 ]
  [ "$(claude_calls)" = "1" ]
  [ "$(jq -r '.proposals[0].type' "$MENTAT_RESULT")" = "incident-repair" ]
  [ "$(jq -r '.proposals[0] | has("explain")' "$MENTAT_RESULT")" = "false" ]
  [ -z "$(explained)" ]
  [ "$(job_end | jq -r '.tokens')" = "1200" ]
}

@test "required: the repair proposal gets a writer-written explanation" {
  regression_fixture mexon '[explain]' 'required = true' 'about = "An online shop for a bakery."'
  medic_claude "$GOOD_EXPLAIN"
  run_scan
  [ "$status" -eq 0 ]
  [ "$(claude_calls)" = "2" ]
  [ "$(jq -r '.proposals[0].explain.if_approved' "$MENTAT_RESULT")" = \
    "The cause is confirmed and fixed, and the pages are served again." ]
  [ "$(explained | jq -r '[.outcome, .role, .proposal_id] | join(" ")')" = \
    "written design $(jq -r '.proposals[0].id' "$MENTAT_RESULT")" ]
  # the writer's request names the product, the failure and the likely cause
  grep -q 'An online shop for a bakery.' "$REPLIES/prompt.2"
  grep -q '"title": "web unit failed"' "$REPLIES/prompt.2"
  grep -q 'a recent commit broke web' "$REPLIES/prompt.2"
  # both calls count against the daily budget
  [ "$(job_end | jq -r '.tokens')" = "2200" ]
  # the page still goes out exactly once
  run notify_log
  [ "$(printf '%s\n' "$output" | grep -c .)" = "1" ]
}

@test "required: nothing acceptable -> the proposal and its page are kept, marked missing" {
  regression_fixture mexmiss '[explain]' 'required = true'
  medic_claude "$BAD_EXPLAIN"
  run_scan
  [ "$status" -eq 0 ]
  # the classifier + the default two writer attempts
  [ "$(claude_calls)" = "3" ]
  [ "$(jq '.proposals | length' "$MENTAT_RESULT")" = "1" ]
  [ "$(jq -r '.proposals[0] | has("explain")' "$MENTAT_RESULT")" = "false" ]
  [ "$(explained | jq -r '.outcome')" = "missing" ]
  events_json | jq -s -e 'any(.[]; .event=="medic.incident.repair_proposed")' >/dev/null
  run notify_log
  [ "$(printf '%s\n' "$output" | grep -c .)" = "1" ]
}

@test "required: a repair already on file makes no writer call" {
  regression_fixture mexdup '[explain]' 'required = true'
  jq -n --arg dk "incident-repair:$UNIT" \
    '{ts:"2026-01-01T00:00:00Z", project:"mexdup", proposals:[
       {id:"mentat:mexdup:00000000", type:"incident-repair", title:"web is down",
        rationale:"", evidence:"", suggested_scope:"", severity:"high",
        status:"open", dedup_key:$dk}]}' >"$MENTAT_RESULT"
  medic_claude "$GOOD_EXPLAIN"
  run_scan
  [ "$status" -eq 0 ]
  [ "$(claude_calls)" = "1" ]
  [ "$(jq '.proposals | length' "$MENTAT_RESULT")" = "1" ]
}
