#!/usr/bin/env bats
# tests/design-proposal-dedup.bats — a design proposal that restates one already
# on file is dropped, whatever its wording. The pairs below have the shape of
# the reworded repeats found in the 2026-12 Dispatch audit (same idea, new
# title, new id), with project details replaced.

setup() {
  load helpers
  quartet_setup
  P="$(make_fixture_project dd names-spacetime.toml)"
  printf '\n[design]\nmax_open_proposals = 6\n' >>"$P/.agents/config.toml"
  mkdir -p "$P/tmp" "$P/data"
  RF="$P/tmp/dd-mentat-result.json"
}

run_design() {
  QUARTET_DIR="$QUARTET_ROOT" QUARTET_EVENTS_DIR="$EVENTS_DIR" \
  QUARTET_NOTIFY_CMD="$NOTIFY_CMD" QUARTET_SOURCE="test" \
    bash "$QUARTET_ROOT/agents/design/runner.sh" --project "$P" --mode design
}

# on_file <json-array-of-proposals> — what earlier runs already wrote.
on_file() {
  jq -n --argjson p "$1" '{ts:"2026-12-01T00:00:00Z", project:"dd", proposals:$p}' >"$RF"
}

# model_drafts <json-array> — what this run's model proposes.
model_drafts() {
  make_stub claude 0 "$(jq -cn --arg r "$1" \
    '{type:"result", result:$r, usage:{input_tokens:10, output_tokens:10}}')"
}

opened()  { events_json | jq -c 'select(.event=="design.proposal.opened")'  | wc -l | tr -d ' '; }
deduped() { events_json | jq -c 'select(.event=="design.proposal.deduped")'; }
titles()  { jq -r '.proposals[].title' "$RF"; }

RESTART_OLD='{"id":"mentat:dd:11111111","type":"feature","status":"open","severity":"med","title":"Auto-restart the sync server on detected code drift instead of manual-only alert","evidence":"deploy-drift check fired 4x; sync-server.service kept old build","suggested_scope":"scripts/medic-checks/deploy-drift.sh restart_unit"}'
RESTART_NEW='{"type":"feature","severity":"med","title":"Auto-restart the app sync server on detected code drift instead of just alerting","evidence":"deploy-drift failed again today","suggested_scope":"deploy-drift.sh"}'

@test "reworded title of an open proposal is dropped and recorded, not opened again" {
  on_file "[$RESTART_OLD]"
  model_drafts "[$RESTART_NEW]"

  run run_design
  [ "$status" -eq 0 ]
  [ "$(jq '.proposals | length' "$RF")" = "1" ]
  [ "$(opened)" = "0" ]
  [ "$(deduped | jq -r '.matches')" = "mentat:dd:11111111" ]
  [ "$(deduped | jq -r '.reason')" = "similar_title" ]
}

@test "three more audit shapes: tool/field, completion tracking, failing-job repeats" {
  on_file '[
    {"id":"mentat:dd:aaaaaaa1","status":"open","type":"bug","title":"Assistant add_day tool can create a day missing required fields"},
    {"id":"mentat:dd:aaaaaaa2","status":"open","type":"feature","title":"Track session completion/abandonment, not just start_session"},
    {"id":"mentat:dd:aaaaaaa3","status":"open","type":"bug","title":"Fix recurring dd-helldiver self_failure and push_failed aborts"}]'
  model_drafts '[
    {"type":"bug","title":"Assistant tool calls can create a schedule day missing required fields"},
    {"type":"feature","title":"Track session completion/abandonment, not just session starts"},
    {"type":"bug","title":"Fix dd-helldiver (build) job aborting with push_failed and self_failure in a loop"}]'

  run run_design
  [ "$status" -eq 0 ]
  [ "$(jq '.proposals | length' "$RF")" = "3" ]
  [ "$(opened)" = "0" ]
  [ "$(deduped | wc -l | tr -d ' ')" = "3" ]
}

@test "same subject framed differently: few shared title words, same files and keys" {
  on_file '[{"id":"mentat:dd:bbbbbbb1","status":"open","type":"bug","title":"Record edits do not propagate to already-sent/synced copies","evidence":"share_link.ts sends a snapshot; sync_queue never re-pushes; see recordStore.update","suggested_scope":"src/lib/share_link.ts sync_queue recordStore"}]'
  model_drafts '[{"type":"bug","title":"Editing a shared record does not propagate to recipients who already received it","evidence":"recordStore.update writes locally only; share_link.ts and sync_queue untouched","suggested_scope":"share_link.ts"}]'

  run run_design
  [ "$status" -eq 0 ]
  [ "$(opened)" = "0" ]
  [ "$(deduped | jq -r '.reason')" = "same_subject" ]
}

@test "an idea the owner already denied does not return in new words" {
  on_file "[$RESTART_OLD]"
  printf '%s\n' '{"proposal_id":"mentat:dd:11111111","decision":"reject"}' >"$P/data/decisions.jsonl"
  model_drafts "[$RESTART_NEW]"

  run run_design
  [ "$status" -eq 0 ]
  [ "$(opened)" = "0" ]
  [ "$(jq '.proposals | length' "$RF")" = "1" ]
}

@test "two proposals citing the same source signal are one proposal" {
  on_file '[{"id":"mentat:dd:ccccccc1","status":"open","type":"feature","title":"Add CSV export","signal_ids":["fyi-20261201-1"]}]'
  model_drafts '[{"type":"feature","title":"Let people download their itinerary as a spreadsheet","signal_ids":["fyi-20261201-1"]}]'

  run run_design
  [ "$status" -eq 0 ]
  [ "$(opened)" = "0" ]
  [ "$(deduped | jq -r '.reason')" = "same_signal" ]
}

@test "the model restating itself inside one reply opens once" {
  model_drafts "[$RESTART_NEW, $(jq -c '.title="Auto-restart app sync server on detected code drift instead of only alerting"' <<<"$RESTART_NEW")]"

  run run_design
  [ "$status" -eq 0 ]
  [ "$(opened)" = "1" ]
}

@test "guard: different ideas still open, even about the same file or the same area" {
  on_file '[
    {"id":"mentat:dd:ddddddd1","status":"open","type":"feature","title":"Make daily_budget reserve airfare before splitting remaining budget across days","evidence":"planner/budget.py daily_budget","suggested_scope":"planner/budget.py"},
    {"id":"mentat:dd:ddddddd2","status":"open","type":"bug","title":"Runner burns 3 retries per day on expired OAuth session before failing","evidence":"dd-runner-daily.service oauth_expired x3","suggested_scope":"runner retry policy"},
    {"id":"mentat:dd:ddddddd3","status":"open","type":"bug","title":"Assistant add_day tool can create a day missing required fields"}]'
  model_drafts '[
    {"type":"feature","title":"Support multi-city trips instead of a single destination","evidence":"planner/budget.py daily_budget assumes one city","suggested_scope":"planner/budget.py"},
    {"type":"feature","title":"Add OAuth session health check + alert before dd-runner-daily fails silently","evidence":"dd-runner-daily.service oauth_expired","suggested_scope":"medic check"},
    {"type":"feature","title":"Give the assistant a tool to edit session length on a day"}]'

  run run_design
  [ "$status" -eq 0 ]
  [ "$(opened)" = "3" ]
  [ "$(deduped | wc -l | tr -d ' ')" = "0" ]
  [ "$(jq '.proposals | length' "$RF")" = "6" ]
}

@test "guard: a dropped restatement does not use up the slot of a real new idea" {
  printf '\n' >>"$P/.agents/config.toml"
  sed -i 's/max_open_proposals = 6/max_open_proposals = 2/' "$P/.agents/config.toml"
  on_file "[$RESTART_OLD]"
  model_drafts "[$RESTART_NEW, {\"type\":\"feature\",\"title\":\"Add CSV export of the itinerary\"}]"

  run run_design
  [ "$status" -eq 0 ]
  [ "$(opened)" = "1" ]
  titles | grep -qx 'Add CSV export of the itinerary'
}

@test "guard: an incident-repair row never swallows a design idea about the same unit" {
  on_file '[{"id":"mentat:dd:eeeeeee1","status":"open","type":"incident-repair","dedup_key":"incident-repair:dd-helldiver","title":"Repair dd-helldiver: push_failed and self_failure aborts in the build job"}]'
  model_drafts '[{"type":"bug","title":"Fix dd-helldiver build job aborting with push_failed and self_failure"}]'

  run run_design
  [ "$status" -eq 0 ]
  [ "$(opened)" = "1" ]
}

@test "[design] proposal_similarity = 0 keeps the old exact-title behaviour" {
  printf 'proposal_similarity = 0\n' >>"$P/.agents/config.toml"
  on_file "[$RESTART_OLD]"
  model_drafts "[$RESTART_NEW, $(jq -c 'del(.id,.status)' <<<"$RESTART_OLD")]"

  run run_design
  [ "$status" -eq 0 ]
  [ "$(opened)" = "1" ]          # reworded one opens; exact title still dropped
  [ "$(jq '.proposals | length' "$RF")" = "2" ]
}
