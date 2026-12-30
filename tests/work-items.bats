#!/usr/bin/env bats
#
# work-items.bats -- the work-item ledger: one tracked lifecycle per proposal,
# reconciled from evidence, plus the build queue and its trigger setting.

setup() {
  load helpers
  quartet_setup
  WI="$QUARTET_ROOT/agents/lib/work-items.py"
  WQ="$QUARTET_ROOT/agents/build/work-queue.py"
  ROOT="$BATS_TEST_TMPDIR/projects"
  ID="mentat:proj:aaaaaaaa"
}

# A project with one proposal on file. $1 = extra [build] lines.
project() {
  PROJ="$(make_fixture_project proj)"
  fixture_replace_in_place "$PROJ/.agents/config.toml" '^\[build\]$' \
    "[build]"$'\n'"ticket_mode = true"$'\n'"$1"
  fixture_replace_in_place "$PROJ/.agents/config.toml" '^project_owner' \
    'branch = "main"'$'\n''project_owner'
  mkdir -p "$PROJ/data" "$PROJ/docs/tickets/pending" "$PROJ/docs/tickets/complete"
  jq -n --arg id "$ID" '{ts:"2026-01-01T00:00:00Z",project:"proj",proposals:[
    {id:$id,type:"bug",title:"Widget drops the last row",severity:"high",status:"open",
     created_at:"2026-01-01T00:00:00Z"}]}' >"$PROJ/tmp/proj-mentat-result.json"
  printf 'data/\ntmp/\n' >>"$PROJ/.gitignore"
  ( cd "$PROJ" && git add -A && git commit -qm base )
}

state() { python3 "$WI" reduce --project "$PROJ" | jq -r --arg id "${1:-$ID}" '.items[]|select(.id==$id)|.state'; }
field() { python3 "$WI" reduce --project "$PROJ" | jq -r --arg id "$ID" ".items[]|select(.id==\$id)|$1"; }
decide() { jq -cn --arg i "$ID" --arg d "$1" --arg t "${2:-2026-01-02T00:00:00Z}" \
  '{proposal_id:$i,decision:$d,ts:$t,reason:"because"}' >>"$PROJ/data/decisions.jsonl"; }
ticket() {  # $1 = dir, $2 = status
  cat >"$PROJ/docs/tickets/$1/007_bug_widget.md" <<EOF
# Ticket 007: Widget drops the last row

- **Status**: $2
- **Item**: \`$ID\`
EOF
  ( cd "$PROJ" && git add -A && git commit -qm "ticket $1" )
}

@test "sync: a proposal on file becomes a proposed item, once" {
  project ""
  python3 "$WI" sync --project "$PROJ"
  python3 "$WI" sync --project "$PROJ"
  [ "$(state)" = "proposed" ]
  [ "$(grep -c '"proposed"' "$PROJ/data/work-items.jsonl")" = "1" ]
  [ "$(field .waiting_on)" = "owner" ]
}

@test "sync: verdicts, a citing ticket and complete/ move the item through its states" {
  project ""
  python3 "$WI" sync --project "$PROJ"
  decide approve
  python3 "$WI" sync --project "$PROJ"
  [ "$(state)" = "approved" ]
  ticket pending Ready
  python3 "$WI" sync --project "$PROJ"
  [ "$(state)" = "ticketed" ]
  [ "$(field .ticket.number)" = "7" ]
  ( cd "$PROJ" && git mv docs/tickets/pending/007_bug_widget.md docs/tickets/complete/ && git commit -qm done )
  python3 "$WI" sync --project "$PROJ"
  [ "$(state)" = "shipped" ]
  [ "$(field '.spans|map(.state)|join(",")')" = "proposed,approved,ticketed,shipped" ]
  [ "$(field .waiting_on)" = "nobody" ]
}

@test "sync: a denial ends the item with its reason" {
  project ""
  decide deny
  python3 "$WI" sync --project "$PROJ"
  [ "$(state)" = "denied" ]
  [ "$(field .reason)" = "because" ]
}

@test "init: an old approval with no ticket is legacy and the queue leaves it alone" {
  project 'ticket_trigger = "approval"'
  decide approve 2026-01-02T00:00:00Z
  python3 "$WI" sync --project "$PROJ" --init
  [ "$(field .legacy)" = "true" ]
  make_stub claude 97
  run python3 "$WQ" --root "$ROOT"
  [ "$status" -eq 0 ]
  [ "$(stub_calls claude)" = "0" ]
}

@test "queue: trigger unset (nightly) does not build outside the window" {
  project "ticket_nightly_hour = $(( ( $(date +%-H) + 12 ) % 24 ))"
  decide approve "$(date -u +%Y-%m-%dT%H:%M:%SZ)"; ticket pending Ready
  python3 "$WI" sync --project "$PROJ" --init
  make_stub claude 97
  run python3 "$WQ" --root "$ROOT"
  [ "$status" -eq 0 ]
  [ "$(stub_calls claude)" = "0" ]
  [ "$(state)" = "ticketed" ]
}

@test "queue: trigger=approval builds the Ready ticket and records the run" {
  project 'ticket_trigger = "approval"'
  decide approve "$(date -u +%Y-%m-%dT%H:%M:%SZ)"; ticket pending Ready
  python3 "$WI" sync --project "$PROJ" --init
  make_stub claude 0 '{"result":"done","usage":{"input_tokens":3,"output_tokens":2}}'
  QUARTET_DIR="$QUARTET_ROOT" QUARTET_EVENTS_DIR="$EVENTS_DIR" \
    run python3 "$WQ" --root "$ROOT" --snapshot "$BATS_TEST_TMPDIR/fleet.json"
  [ "$status" -eq 0 ]
  [ "$(stub_calls claude)" -ge 1 ]
  run stub_argv claude
  [[ "$output" == *"docs/tickets/pending/007_bug_widget.md"* ]]
  [ "$(field '.builds|length')" = "1" ]
  [ "$(field '.builds[0].outcome')" = "ok" ]
  [ "$(jq '.items|length' "$BATS_TEST_TMPDIR/fleet.json")" = "1" ]
}

@test "queue: build-now builds under the nightly trigger too" {
  project "ticket_nightly_hour = $(( ( $(date +%-H) + 12 ) % 24 ))"
  decide approve "$(date -u +%Y-%m-%dT%H:%M:%SZ)"; ticket pending Ready
  python3 "$WI" sync --project "$PROJ" --init
  python3 "$WI" append --project "$PROJ" --id "$ID" --event build_requested --actor owner
  make_stub claude 0 '{"result":"done"}'
  QUARTET_DIR="$QUARTET_ROOT" QUARTET_EVENTS_DIR="$EVENTS_DIR" run python3 "$WQ" --root "$ROOT"
  [ "$(stub_calls claude)" -ge 1 ]
}

@test "queue: a dirty checkout blocks the build and says why; clean lets it through" {
  project 'ticket_trigger = "approval"'
  decide approve "$(date -u +%Y-%m-%dT%H:%M:%SZ)"; ticket pending Ready
  python3 "$WI" sync --project "$PROJ" --init
  echo scratch >"$PROJ/untracked.txt"
  make_stub claude 0 '{"result":"done"}'
  QUARTET_DIR="$QUARTET_ROOT" QUARTET_EVENTS_DIR="$EVENTS_DIR" run python3 "$WQ" --root "$ROOT"
  [ "$(stub_calls claude)" = "0" ]
  [ "$(state)" = "blocked" ]
  [[ "$(field .reason)" == *"uncommitted"* ]]
  rm "$PROJ/untracked.txt"
  QUARTET_DIR="$QUARTET_ROOT" QUARTET_EVENTS_DIR="$EVENTS_DIR" run python3 "$WQ" --root "$ROOT"
  [ "$(stub_calls claude)" -ge 1 ]
}

@test "queue: a busy live session defers the build unless the owner asked for it now" {
  project 'ticket_trigger = "approval"'
  decide approve "$(date -u +%Y-%m-%dT%H:%M:%SZ)"; ticket pending Ready
  python3 "$WI" sync --project "$PROJ" --init
  make_stub claude 0 '{"result":"done"}'
  export QUARTET_SESSIONS_CMD="printf 'dev\tbusy\t$PROJ\n'"
  QUARTET_DIR="$QUARTET_ROOT" QUARTET_EVENTS_DIR="$EVENTS_DIR" run python3 "$WQ" --root "$ROOT"
  [ "$(stub_calls claude)" = "0" ]
  [[ "$(field .reason)" == *"live session"* ]]
  python3 "$WI" append --project "$PROJ" --id "$ID" --event build_requested --actor owner
  QUARTET_DIR="$QUARTET_ROOT" QUARTET_EVENTS_DIR="$EVENTS_DIR" run python3 "$WQ" --root "$ROOT"
  [ "$(stub_calls claude)" -ge 1 ]
}

@test "queue: a ticket that is not Ready is not built, and the item waits for the owner until it is" {
  project "ticket_nightly_hour = $(( ( $(date +%-H) + 12 ) % 24 ))"
  jq -cn --arg i "$ID" --arg t "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
    '{proposal_id:$i,decision:"approve",build:"now",ts:$t}' >>"$PROJ/data/decisions.jsonl"
  ticket pending "Needs owner - add the key"
  python3 "$WI" sync --project "$PROJ" --init
  make_stub claude 0 '{"result":"done"}'
  export QUARTET_DIR="$QUARTET_ROOT" QUARTET_EVENTS_DIR="$EVENTS_DIR"
  python3 "$WQ" --root "$ROOT"
  [ "$(stub_calls claude)" = "0" ]
  [ "$(field '"\(.state) \(.waiting_on) \(.build_now)"')" = "ticketed owner false" ]
  [[ "$(field .reason)" == *"Needs owner - add the key" ]]
  # Asked for again, it says the same at once.
  run python3 "$WI" act --root "$ROOT" --action build_now --id "$ID"
  [ "$status" -eq 2 ]
  [[ "$output" == *"Needs owner - add the key" ]]
  # The approval asked for a build: once the ticket is Ready it starts, window or not.
  ticket pending Ready
  python3 "$WQ" --root "$ROOT"
  [ "$(field '"\(.builds | length) \(.waiting_on) \(.reason)"')" = "1 crew null" ]
  # Now its change has to merge, whatever the ticket says, unless another build is asked for.
  ticket pending "In review"; python3 "$WI" sync --project "$PROJ"
  [ "$(field '"\(.ticket.status) \(.waiting_on) \(.reason)"')" = "In review crew null" ]
  python3 "$WI" append --project "$PROJ" --id "$ID" --event build_requested --actor owner
  [[ "$(field '"\(.waiting_on) \(.reason)"')" == "owner "*"In review" ]]
  # Finished and reopened, its ticket has to come back to pending/ first.
  ( cd "$PROJ" && git rm -q docs/tickets/pending/007_bug_widget.md ); ticket complete Ready
  python3 "$WI" sync --project "$PROJ"
  [ "$(state)" = shipped ]
  python3 "$WI" act --root "$ROOT" --action reopen --id "$ID"
  run python3 "$WI" act --root "$ROOT" --action build_now --id "$ID"
  [ "$status" -eq 2 ]
  [[ "$output" == *"pending/"* ]]
}

@test "queue: a Ready ticket from long before the queue waits for the owner, who can have it built" {
  project 'ticket_trigger = "approval"'
  decide approve; GIT_AUTHOR_DATE=2026-01-03T00:00:00Z GIT_COMMITTER_DATE=2026-01-03T00:00:00Z ticket pending Ready
  python3 "$WI" sync --project "$PROJ" --init
  make_stub claude 0 '{"result":"done"}'
  export QUARTET_DIR="$QUARTET_ROOT" QUARTET_EVENTS_DIR="$EVENTS_DIR"
  python3 "$WQ" --root "$ROOT"
  [ "$(stub_calls claude)" = "0" ]
  [ "$(field '"\(.state) \(.waiting_on)"')" = "ticketed owner" ]
  [[ "$(field .reason)" == *'"Build now"'* ]]
  python3 "$WI" act --root "$ROOT" --action build_now --id "$ID"
  [ "$(field .build_now)" = true ]
  python3 "$WQ" --root "$ROOT"
  [ "$(field '.builds | length')" = 1 ]
}

@test "act: a request to build ends when the item is closed" {
  project; decide approve; ticket pending Ready; python3 "$WI" sync --project "$PROJ" --init
  python3 "$WI" act --root "$ROOT" --action build_now --id "$ID"
  python3 "$WI" act --root "$ROOT" --action drop --id "$ID"
  [ "$(field '"\(.state) \(.build_now)"')" = "superseded false" ]
}

@test "queue: a ticket-mode project is seen by the pass" {
  project ""
  python3 "$WI" sync --project "$PROJ" --init
  run python3 "$WQ" --root "$ROOT" --dry-run
  [[ "$output" == *'"projects": 1'* ]]
}

@test "queue: ticket_mode off means the project is not touched" {
  PROJ="$(make_fixture_project proj)"
  mkdir -p "$PROJ/data"; : >"$PROJ/data/work-items.jsonl"
  make_stub claude 97
  run python3 "$WQ" --root "$ROOT"
  [ "$status" -eq 0 ]
  [ "$(stub_calls claude)" = "0" ]
}

@test "queue: a fresh approval nobody ticketed gets one ticket run, then fails visibly" {
  project 'ticket_trigger = "approval"
ticket_write_grace_min = 0'
  python3 "$WI" sync --project "$PROJ" --init
  sleep 1
  decide approve "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  make_stub claude 0 '{"result":"wrote nothing"}'
  QUARTET_DIR="$QUARTET_ROOT" run python3 "$WQ" --root "$ROOT"
  first="$(stub_calls claude)"
  [ "$first" -ge 1 ]
  [ "$(state)" = "failed" ]
  QUARTET_DIR="$QUARTET_ROOT" run python3 "$WQ" --root "$ROOT"
  [ "$(stub_calls claude)" = "$first" ]
}

@test "queue: with a level the ticket run counts as crew work, so what it lands follows the level" {
  project 'ticket_trigger = "approval"
ticket_write_grace_min = 0'
  python3 "$WI" sync --project "$PROJ" --init
  sleep 1
  decide approve "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  cp -R "$PROJ" "$BATS_TEST_TMPDIR/copy"
  printf '#!/bin/sh\necho "role=${QUARTET_ROLE:-}" >>"%s"\nprintf "%%s\\n" "$@" >>"%s"\necho "{}"\n' \
    "$BATS_TEST_TMPDIR/roles" "$BATS_TEST_TMPDIR/prompt" >"$SHIM_BIN/claude"; chmod +x "$SHIM_BIN/claude"
  QUARTET_DIR="$QUARTET_ROOT" run python3 "$WQ" --root "$ROOT"
  [ "$(cat "$BATS_TEST_TMPDIR/roles")" = "role=" ]
  grep -q 'to the trunk branch and push\.$' "$BATS_TEST_TMPDIR/prompt"

  rm -rf "$PROJ" "$BATS_TEST_TMPDIR/roles" "$BATS_TEST_TMPDIR/prompt"; mv "$BATS_TEST_TMPDIR/copy" "$PROJ"
  printf '\n[install]\nlevel = 4\n' >>"$PROJ/.agents/config.toml"
  QUARTET_DIR="$QUARTET_ROOT" run python3 "$WQ" --root "$ROOT"
  [ "$(cat "$BATS_TEST_TMPDIR/roles")" = "role=build" ]
  grep -q 'If the push is refused' "$BATS_TEST_TMPDIR/prompt"
}

@test "door: a repeat failure while the fix is in flight is counted, not reopened" {
  source "$QUARTET_ROOT/agents/lib/mentat-proposal.sh"
  PROJ="$BATS_TEST_TMPDIR/p"; mkdir -p "$PROJ/data"
  RES="$PROJ/result.json"; DEC="$PROJ/data/decisions.jsonl"
  p() { jq -cn --arg t "$1" '{type:"incident-repair",title:$t,dedup_key:"incident-repair:proj-proctor"}'; }
  id1="$(mentat_merge_proposal "$RES" proj 2026-01-01T00:00:00Z "$(p 'gate failed A')" "$DEC")"
  jq -cn --arg i "$id1" '{proposal_id:$i,decision:"approve",ts:"2026-01-02T00:00:00Z"}' >"$DEC"
  python3 "$WI" append --project "$PROJ" --id "$id1" --event proposed --data '{"title":"gate failed A"}'
  python3 "$WI" append --project "$PROJ" --id "$id1" --event approved
  id2="$(mentat_merge_proposal "$RES" proj 2026-02-01T00:00:00Z "$(p 'gate failed B')" "$DEC")"
  [ -z "$id2" ]
  [ "$(jq '.proposals|length' "$RES")" = "1" ]
  [ "$(python3 "$WI" reduce --project "$PROJ" | jq '.items[0].occurrences')" = "2" ]
  # Once it ships, a new failure of the same unit is a new item.
  python3 "$WI" append --project "$PROJ" --id "$id1" --event shipped
  id3="$(mentat_merge_proposal "$RES" proj 2026-03-01T00:00:00Z "$(p 'gate failed C')" "$DEC")"
  [ -n "$id3" ]
}

@test "queue: a failed build's leftovers are parked on a branch and the checkout is clean again" {
  repo="$BATS_TEST_TMPDIR/parked"
  git init -q -b main "$repo"
  git -C "$repo" -c user.email=t@t -c user.name=t commit -q --allow-empty -m init
  echo half > "$repo/half-done.txt"
  run env GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@t GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@t python3 - "$repo" <<PY
import importlib.util, sys
spec = importlib.util.spec_from_file_location("wq", "$BATS_TEST_DIRNAME/../agents/build/work-queue.py")
wq = importlib.util.module_from_spec(spec); spec.loader.exec_module(wq)
print(wq.park_leftovers(sys.argv[1], {"ticket": {"path": "docs/tickets/pending/065_bug_thing.md"}}, {"project": {"branch": "main"}}))
PY
  [ "$status" -eq 0 ]
  [[ "$output" == wip/065-bug-thing-md-* ]]
  [ -z "$(git -C "$repo" status --porcelain)" ]
  [ "$(git -C "$repo" branch --show-current)" = "main" ]
  git -C "$repo" show --stat --format= "$output" | grep -q half-done.txt
}

# ---- owner actions: the validated writers behind the dashboard ----

@test "decide: approving a proposed item records the decision and moves it on" {
  project; python3 "$WI" sync --project "$PROJ"
  [ "$(state)" = "proposed" ]
  run python3 "$WI" decide --root "$ROOT" --id "$ID" --decision approve --reason "looks right"
  [ "$status" -eq 0 ]
  [ "$(state)" = "approved" ]
  row="$(tail -1 "$PROJ/data/decisions.jsonl")"
  [ "$(jq -r '.proposal_id' <<<"$row")" = "$ID" ]
  [ "$(jq -r '.decision' <<<"$row")" = "approve" ]
  [ "$(jq -r '.reason' <<<"$row")" = "looks right" ]
  [ "$(jq -r 'has("build")' <<<"$row")" = "false" ]
}

@test "decide: approve-and-build marks the decision for an immediate build" {
  project; python3 "$WI" sync --project "$PROJ"
  run python3 "$WI" decide --root "$ROOT" --id "$ID" --decision approve --build-now
  [ "$status" -eq 0 ]
  [ "$(tail -1 "$PROJ/data/decisions.jsonl" | jq -r '.build')" = "now" ]
  [ "$(field '.build_now')" = "true" ]
}

@test "decide: denying ends the item; a decided item cannot be decided again" {
  project; python3 "$WI" sync --project "$PROJ"
  run python3 "$WI" decide --root "$ROOT" --id "$ID" --decision deny --reason "not now"
  [ "$status" -eq 0 ]
  [ "$(state)" = "denied" ]
  count="$(wc -l <"$PROJ/data/decisions.jsonl")"
  run python3 "$WI" decide --root "$ROOT" --id "$ID" --decision approve
  [ "$status" -eq 2 ]
  [[ "$output" == *"denied"* ]]
  [ "$(wc -l <"$PROJ/data/decisions.jsonl")" = "$count" ]
}

@test "decide: an unknown item or decision is refused and nothing is written" {
  project; python3 "$WI" sync --project "$PROJ"
  run python3 "$WI" decide --root "$ROOT" --id "mentat:proj:ffffffff" --decision approve
  [ "$status" -eq 2 ]
  run python3 "$WI" decide --root "$ROOT" --id "$ID" --decision maybe
  [ "$status" -eq 2 ]
  [ ! -e "$PROJ/data/decisions.jsonl" ]
}

@test "act: build-now needs a ticket, and reopens a failed item first" {
  project; decide approve; python3 "$WI" sync --project "$PROJ" --init
  run python3 "$WI" act --root "$ROOT" --action build_now --id "$ID"
  [ "$status" -eq 2 ]
  [[ "$output" == *"no ticket"* ]]
  ticket pending Ready; python3 "$WI" sync --project "$PROJ"
  python3 "$WI" append --project "$PROJ" --id "$ID" --event failed --actor build
  [ "$(state)" = "failed" ]
  run python3 "$WI" act --root "$ROOT" --action build_now --id "$ID"
  [ "$status" -eq 0 ]
  [ "$(field '.build_now')" = "true" ]
  [ "$(state)" != "failed" ]
}

@test "act: drop and reopen work in bulk and are all-or-nothing" {
  project; python3 "$WI" sync --project "$PROJ"
  before="$(wc -l <"$PROJ/data/work-items.jsonl")"
  run python3 "$WI" act --root "$ROOT" --action drop --id "$ID" --id "mentat:proj:ffffffff"
  [ "$status" -eq 2 ]
  [ "$(wc -l <"$PROJ/data/work-items.jsonl")" = "$before" ]
  run python3 "$WI" act --root "$ROOT" --action drop --id "$ID"
  [ "$status" -eq 0 ]
  [ "$(state)" = "superseded" ]
  run python3 "$WI" act --root "$ROOT" --action drop --id "$ID"
  [ "$status" -eq 2 ]
  run python3 "$WI" act --root "$ROOT" --action reopen --id "$ID"
  [ "$status" -eq 0 ]
  [ "$(state)" != "superseded" ]
  run python3 "$WI" act --root "$ROOT" --action launch --id "$ID"
  [ "$status" -eq 2 ]
}

@test "decide: a proposal filed since the last pass is found, and lineage fields are checked" {
  project
  [ ! -s "$PROJ/data/work-items.jsonl" ] || false
  python3 "$WI" sync --project "$PROJ" --init
  jq --arg id "mentat:proj:bbbbbbbb" '.proposals += [{id:$id,type:"bug",title:"Second thing",severity:"low",status:"open",created_at:"2026-01-03T00:00:00Z"}]' \
    "$PROJ/tmp/proj-mentat-result.json" >"$PROJ/tmp/r.json" && mv "$PROJ/tmp/r.json" "$PROJ/tmp/proj-mentat-result.json"
  run python3 "$WI" decide --root "$ROOT" --id "mentat:proj:bbbbbbbb" --decision approve --lineage '{"decided_by":"robot"}'
  [ "$status" -eq 2 ]
  run python3 "$WI" decide --root "$ROOT" --id "mentat:proj:bbbbbbbb" --decision approve --project proj \
    --lineage '{"decided_by":"human","default_withheld":false}'
  [ "$status" -eq 0 ]
  [ "$(state mentat:proj:bbbbbbbb)" = "approved" ]
  [ "$(tail -1 "$PROJ/data/decisions.jsonl" | jq -c '[.decided_by,.default_withheld]')" = '["human",false]' ]
}

@test "decide: a project with no ledger still gets its decision line, once" {
  project
  [ ! -e "$PROJ/data/work-items.jsonl" ]
  run python3 "$WI" decide --root "$ROOT" --id "$ID" --decision deny --reason "no"
  [ "$status" -eq 2 ]
  run python3 "$WI" decide --root "$ROOT" --id "$ID" --decision deny --reason "no" --project proj
  [ "$status" -eq 0 ]
  [ "$(jq -r .decision "$PROJ/data/decisions.jsonl")" = "deny" ]
  [ ! -e "$PROJ/data/work-items.jsonl" ]
  run python3 "$WI" decide --root "$ROOT" --id "$ID" --decision approve --project proj
  [ "$status" -eq 2 ]
  [ "$(wc -l <"$PROJ/data/decisions.jsonl")" = "1" ]
}
