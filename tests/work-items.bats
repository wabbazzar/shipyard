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
  [ "$(jq -c '[.items[].builds[].outcome]' "$BATS_TEST_TMPDIR/fleet.json")" = '["ok"]' ]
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
  pass
  [ "$(stub_calls claude)" = "0" ]
  [ "$(state)" = "blocked" ]
  [[ "$(field .reason)" == *"uncommitted"* ]]
  [ "$(grep -c '"event":"blocked"' "$PROJ/data/work-items.jsonl")" = 1 ]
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
  QUARTET_SESSIONS_CMD=/moved/away pass       # then nobody knows
  [ "$(stub_calls claude)" = "0" ]
  [[ "$(field .reason)" == "QUARTET_SESSIONS_CMD does not run"* ]]
  python3 "$WI" append --project "$PROJ" --id "$ID" --event build_requested --actor owner
  QUARTET_DIR="$QUARTET_ROOT" QUARTET_EVENTS_DIR="$EVENTS_DIR" run python3 "$WQ" --root "$ROOT"
  [ "$(stub_calls claude)" -ge 1 ]
}

@test "queue: a ticket that is not Ready is not built, and the item waits for the owner until it is" {
  start "Not ready: needs a key"; pass
  [ "$(stub_calls claude) $(field .waiting_on)" = "0 owner" ]
  rm -rf "$PROJ"
  project "ticket_nightly_hour = $(( ( $(date +%-H) + 12 ) % 24 ))"
  jq -cn --arg i "$ID" --arg t "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
    '{proposal_id:$i,decision:"approve",build:"now",ts:$t}' >>"$PROJ/data/decisions.jsonl"
  ticket pending '**Needs owner** - add `the/**`; then 2 more'
  python3 "$WI" sync --project "$PROJ" --init
  make_stub claude 0 '{"result":"done"}'
  export QUARTET_DIR="$QUARTET_ROOT" QUARTET_EVENTS_DIR="$EVENTS_DIR"
  python3 "$WQ" --root "$ROOT"
  [ "$(stub_calls claude)" = "0" ]
  [ "$(field '"\(.state) \(.waiting_on) \(.build_now)"')" = "ticketed owner false" ]
  [[ "$(field .reason)" == *'"Needs owner - add `the/**`; then 2 more". The build you asked for starts after that.' ]]
  # Asked for again, it says the same at once.
  run python3 "$WI" act --root "$ROOT" --action build_now --id "$ID"
  [ "$status" -eq 2 ]
  [[ "$output" == *'; then 2 more".' ]]
  # The hub shows 200 characters of a refusal.
  ticket pending "Needs owner $(printf 'word %.0s' $(seq 90))"
  run press build_now
  [ "$status" -eq 2 ]
  [[ "$output" == *'word word'*'…".' ]]
  [ "${#output}" -le 200 ]
  # The approval asked for a build: once the ticket is Ready it starts, window or not.
  ticket pending Ready
  python3 "$WQ" --root "$ROOT"
  [[ "$(field '"\(.builds | length) \(.waiting_on) \(.reason)"')" == "1 crew Built. It closes when "* ]]
  # It ended well, and still the ticket needs something: that is for the owner too.
  ticket pending "Blocked - needs an API key"; python3 "$WI" sync --project "$PROJ"
  [[ "$(field '"\(.waiting_on) \(.reason)"')" == "owner Built, "*'"Blocked - needs an API key".' ]]
  # At level 4 a pull request can still be open behind that.
  cp "$PROJ/.agents/config.toml" "$PROJ/tmp/config"; python3 "$QUARTET_ROOT/agents/lib/level.py" set 4 --config "$PROJ/.agents/config.toml"
  [[ "$(field .reason)" == "Built, "*'"Blocked - needs an API key". Its pull request may still be open.' ]]
  cp "$PROJ/tmp/config" "$PROJ/.agents/config.toml"
  # That stays the reason after days: "not merged" would say less.
  sed 's/"ts":"[^"]*"/"ts":"2026-01-02T00:00:00Z"/' "$PROJ/data/work-items.jsonl" >"$PROJ/tmp/old"; cp "$PROJ/tmp/old" "$PROJ/data/work-items.jsonl"
  pass
  [[ "$(field '"\(.state) \(.reason)"')" == "ticketed Built, "*'"Blocked - needs an API key".' ]]
  # A Ready ticket does not say more. There is no remote here that could have the change.
  ticket pending Ready; pass
  [[ "$(field '"\(.state) \(.waiting_on) \(.reason)"')" == "ticketed owner Built on 2026-01-02, but not finished on the trunk: "* ]]
  # Finished and reopened, its ticket has to come back to pending/ first.
  ( cd "$PROJ" && git rm -q docs/tickets/pending/007_bug_widget.md ); ticket complete Ready
  python3 "$WI" sync --project "$PROJ"
  [ "$(state)" = shipped ]
  press reopen; run press build_now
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

# press ACTION [ITEM]: a button of the board.    pass [OPTION...]: one run of the queue.
# A person reopens an item at least a second after something has finished it: git and the ledger count in seconds.
press() { [ "$1" != reopen ] || sleep 1; python3 "$WI" act --root "$ROOT" --action "$1" --id "${2:-$ID}"; }
pass() { QUARTET_DIR="$QUARTET_ROOT" QUARTET_EVENTS_DIR="$EVENTS_DIR" python3 "$WQ" --root "$ROOT" "$@"; }
# start STATUS: an approved item with a ticket, in a project that builds on approval.
start() {
  project 'ticket_trigger = "approval"'; decide approve; ticket pending "$1"
  python3 "$WI" sync --project "$PROJ" --init
  make_stub claude 0 '{"result":"done"}'
}
# finish: a model that builds the ticket.
finish='git mv docs/tickets/pending/007_bug_widget.md docs/tickets/complete/; git commit -qm finished; echo "{\"result\":\"done\"}"'
# move FROM TO [STATUS]: somebody moves the ticket and commits that.
move() {
  mkdir -p "$PROJ/docs/tickets/$2"; git -C "$PROJ" mv "docs/tickets/$1/007_bug_widget.md" "docs/tickets/$2/"
  [ -z "${3:-}" ] || fixture_replace_in_place "$PROJ/docs/tickets/$2/007_bug_widget.md" 'Status\*\*: .*' "Status**: $3"
  git -C "$PROJ" commit -qam "$1 to $2"
}
OTHER=mentat:proj:bbbbbbbb
# second [STATUS]: another approved item, with a ticket of its own when it has a STATUS.
second() {
  if [ -n "${1:-}" ]; then
    printf '# Ticket 008: Other\n\n## Metadata\n\n- **Status**: %s\n- **Item**: `%s`\n' "$1" "$OTHER" >"$PROJ/docs/tickets/pending/008_bug_other.md"
    git -C "$PROJ" add -A; git -C "$PROJ" commit -qm other
  fi
  grep -q "$OTHER" "$PROJ/data/work-items.jsonl" || python3 "$WI" append --project "$PROJ" --id "$OTHER" --event approved
  python3 "$WI" sync --project "$PROJ"
}

@test "sync: an item waits while its ticket is in freezer/, and an abandoned ticket closes it" {
  start Ready; mkdir -p "$PROJ/docs/tickets/freezer"
  ( cd "$PROJ" && git rm -q docs/tickets/pending/007_bug_widget.md ); ticket freezer 'Parked (one part of it was superseded)'; pass
  [ "$(field '"\(.waiting_on): \(.reason)"')" = "owner: Only a ticket in pending/ gets built. This one is in freezer/." ]
  ( cd "$PROJ" && git rm -q docs/tickets/freezer/007_bug_widget.md && mkdir -p docs/tickets/{pending,freezer} ); ticket pending Ready; pass
  [ "$(stub_calls claude)" = 1 ]
  ( cd "$PROJ" && git rm -q docs/tickets/pending/007_bug_widget.md && mkdir -p docs/tickets/freezer ); ticket freezer "**Won't do** - obsolete since the rewrite"
  python3 "$WI" sync --project "$PROJ"
  [ "$(field '"\(.state): \(.reason)"')" = "superseded: ticket won't do - obsolete since the rewrite" ]
}

@test "sync: a ticket that was found by its title is followed like one that names its item" {
  untitled() { printf '# Ticket 007: Widget drops the last row\n\n- **Status**: %s\n' "$1" >"$PROJ/docs/tickets/pending/007_bug_widget.md"
    git -C "$PROJ" add -A; git -C "$PROJ" commit -qm "$1"; }
  project; decide approve "$(date -u +%Y-%m-%dT%H:%M:%SZ)"; untitled Draft
  python3 "$WI" sync --project "$PROJ" --init --match-titles
  [ "$(field '"\(.state) \(.ticket.match) \(.ticket.status)"')" = "ticketed title Draft" ]
  untitled Ready; python3 "$WI" sync --project "$PROJ"
  [ "$(field .ticket.status)" = Ready ]
  ( cd "$PROJ" && git mv docs/tickets/pending/007_bug_widget.md docs/tickets/complete/ && git commit -qm finished )
  python3 "$WI" sync --project "$PROJ"
  [ "$(field '"\(.state) \(.ticket.path)"')" = "shipped docs/tickets/complete/007_bug_widget.md" ]
}

@test "queue: what the ticket file says at that moment decides, also after drop and undo" {
  start Ready; press drop; press reopen
  ticket pending "Needs owner"; pass
  [ "$(stub_calls claude)" = 0 ]
  [[ "$(field .reason)" == *'"Needs owner".' ]]
  ticket pending Ready
  python3 "$WQ" --root "$ROOT" --dry-run | grep -q build_started
  python3 "$WI" sync --project "$PROJ"
  # Not in this checkout for a moment, another branch is checked out: nothing fails.
  git -C "$PROJ" switch -q -c other HEAD~3
  run press build_now
  [ "$status" -eq 2 ]
  pass
  [ "$(field '"\(.state) \(.waiting_on)"')" = "ticketed owner" ]
  [[ "$(field .reason)" == *"does not have its ticket, docs/tickets/pending/007_bug_widget.md." ]]
  run press build_now
  [ "$status" -eq 2 ]
  git -C "$PROJ" switch -q main; pass
  [ "$(field '.builds | map(.outcome) | join(" ")')" = ok ]
}

@test "queue: what blocked an item is not shown when its ticket is not Ready any more" {
  start Ready; echo scratch >"$PROJ/untracked"; pass
  [[ "$(field .reason)" == *uncommitted* ]]
  rm "$PROJ/untracked"; ticket pending "Needs owner"; pass
  [ "$(field .waiting_on)" = owner ]
  [[ "$(field .reason)" == *'"Needs owner".' ]]
}

@test "queue: a ticket answers the items in its head, not those that it mentions further down" {
  start Ready
  # The ledger can have the wrong one from before.
  second; python3 "$WI" append --project "$PROJ" --id "$OTHER" --event ticketed --data '{"path":"docs/tickets/pending/007_bug_widget.md"}'
  printf '\n## Ledger\n- `%s` has a ticket of its own; `mentat:proj:cccccccc` was found on the way.\n' "$OTHER" >>"$PROJ/docs/tickets/pending/007_bug_widget.md"
  second Ready
  make_stub_script claude 'f="$(grep -o "docs/tickets/pending/[^ ]*[.]md" <<<"$*" | head -n 1)"; git mv "$f" docs/tickets/complete/; git commit -qm "$f"; echo "{}"'
  pass
  [ "$(state) $(state "$OTHER")" = "shipped ticketed" ]
  pass
  [ "$(state) $(state "$OTHER") $(stub_calls claude)" = "shipped shipped 2" ]
  # Approved now, what the finished ticket mentions is not finished.
  python3 "$WI" append --project "$PROJ" --id mentat:proj:cccccccc --event approved; pass
  # Nor has the queue a ticket written for it before the session that you told has had its 20 minutes.
  [ "$(state mentat:proj:cccccccc)" = approved ]
}

@test "sync: a ticket names its items above its first section or under Metadata, wherever that stands" {
  local head
  project; decide approve
  for head in '- **Item**: `%s`' '## Metadata\n\n- **Item**: `%s`' '## Summary\n\nWords.\n\n##  metadata\n\n- **Item**: `%s`\n\n## Plan\n\nMore.'; do
    rm -f "$PROJ/data/work-items.jsonl"; printf "# Widget\n\n$head\n" "$ID" >"$PROJ/docs/tickets/pending/007_bug_widget.md"
    python3 "$WI" sync --project "$PROJ" --init
    [ "$(state)" = ticketed ]
  done
  for head in '## Summary\n\n`%s`' '## Metadata\n\n- **Status**: Ready\n\n## Metadata of others\n\n`%s`'; do
    rm -f "$PROJ/data/work-items.jsonl"; printf "# Widget\n\n$head\n" "$ID" >"$PROJ/docs/tickets/pending/007_bug_widget.md"
    python3 "$WI" sync --project "$PROJ" --init
    [ "$(state)" = approved ]
  done
}

@test "sync: an item stays with the ticket that the ledger has for it while another one names it, too" {
  start Draft
  sed 's/007/006/' "$PROJ/docs/tickets/pending/007_bug_widget.md" >"$PROJ/docs/tickets/pending/006_bug_first_idea.md"
  python3 "$WI" sync --project "$PROJ"
  [ "$(field '"\(.ticket.path) \(.ticket.number)"')" = "docs/tickets/pending/007_bug_widget.md 7" ]
  rm "$PROJ/docs/tickets/pending/007_bug_widget.md"; python3 "$WI" sync --project "$PROJ"
  # The board shows the one that it has now.
  [ "$(field '"\(.ticket.path) \(.ticket.number) \(.ticket.title)"')" = "docs/tickets/pending/006_bug_first_idea.md 6 Ticket 006: Widget drops the last row" ]
  fixture_replace_in_place "$PROJ/docs/tickets/pending/006_bug_first_idea.md" 'Ticket 006: .*' 'Ticket 006: Rows get lost'; python3 "$WI" sync --project "$PROJ"
  [ "$(field .ticket.title)" = "Ticket 006: Rows get lost" ]
  # Finished, and a copy was forgotten in pending/: that is finished.
  git -C "$PROJ" add -A; git -C "$PROJ" commit -qm "one left"; cp "$PROJ/docs/tickets/pending/006_bug_first_idea.md" "$PROJ/tmp/copy"
  git -C "$PROJ" mv docs/tickets/pending/006_bug_first_idea.md docs/tickets/complete/; git -C "$PROJ" commit -qm finished
  mkdir -p "$PROJ/docs/tickets/pending"; cp "$PROJ/tmp/copy" "$PROJ/docs/tickets/pending/006_bug_first_idea.md"; python3 "$WI" sync --project "$PROJ"
  # Nor does the board show what the ticket said before that.
  [ "$(field '"\(.state) \(.ticket.path) \(.ticket.status)"')" = "shipped docs/tickets/complete/006_bug_first_idea.md null" ]
}

@test "queue: a build counts for every item that its ticket answers" {
  start Draft
  local other=mentat:proj:bbbbbbbb dropped=mentat:proj:cccccccc
  jq --arg b "$other" --arg c "$dropped" '.proposals += [.proposals[0] + {id:$b}, .proposals[0] + {id:$c}]' \
    "$PROJ/tmp/proj-mentat-result.json" >"$PROJ/tmp/r"
  mv "$PROJ/tmp/r" "$PROJ/tmp/proj-mentat-result.json"
  ID="$other" decide approve; ID="$dropped" decide approve
  ticket pending Ready
  printf -- '- **Item**: `%s`\n' "$other" "$dropped" >>"$PROJ/docs/tickets/pending/007_bug_widget.md"
  git -C "$PROJ" commit -qam "one ticket for all of them"
  python3 "$WI" sync --project "$PROJ"; press drop "$dropped"
  make_stub claude 1
  pass; pass
  [ "$(stub_calls claude)" = 1 ]
  [ "$(state) $(state "$other")" = "failed failed" ]
  make_stub_script claude "$finish"
  press build_now "$other"; pass; pass
  [ "$(state) $(state "$other") $(state "$dropped")" = "shipped shipped superseded" ]
  [ "$(field '.builds | map(.outcome) | join(" ")')" = "fail ok" ]
}

@test "queue: an approval gets its own build when the item that had the ticket built was dropped before it, not after it" {
  start Ready; pass
  press drop; sleep 1; second
  printf -- '- **Item**: `%s`\n' "$OTHER" >>"$PROJ/docs/tickets/pending/007_bug_widget.md"; git -C "$PROJ" commit -qam "answers both"
  pass
  [ "$(state) $(stub_calls claude)" = "superseded 2" ]
  python3 "$WI" append --project "$PROJ" --id mentat:proj:cccccccc --event approved
  printf -- '- **Item**: `mentat:proj:cccccccc`\n' >>"$PROJ/docs/tickets/pending/007_bug_widget.md"; git -C "$PROJ" commit -qam "answers three"
  pass; press drop "$OTHER"; pass
  [ "$(state "$OTHER") $(state mentat:proj:cccccccc) $(stub_calls claude)" = "superseded ticketed 2" ]
  # An item that shares a build passes it on to nobody, in whichever order the ledger has them.
  local order id
  for order in "bbbbbbbb cccccccc" "cccccccc bbbbbbbb"; do
    rm -rf "$PROJ"; start Ready
    for id in $order; do
      python3 "$WI" append --project "$PROJ" --id "mentat:proj:$id" --event proposed
      printf -- '- **Item**: `mentat:proj:%s`\n' "$id" >>"$PROJ/docs/tickets/pending/007_bug_widget.md"
    done
    git -C "$PROJ" commit -qam "answers three"; pass
    python3 "$WI" append --project "$PROJ" --id "$OTHER" --event approved; pass
    [ "$(state "$OTHER") $(grep -c build_started "$PROJ/data/work-items.jsonl")" = "ticketed 1" ]
    press drop; sleep 1; python3 "$WI" append --project "$PROJ" --id mentat:proj:cccccccc --event approved; pass
    [ "$(state mentat:proj:cccccccc) $(grep -c '"id":"mentat:proj:cccccccc".*build_started\|build_started.*"id":"mentat:proj:cccccccc"' "$PROJ/data/work-items.jsonl")" = "ticketed 1" ]
  done
}

# offered WANT: whether the boards offer "Build now" is WANT, and so is what a press does. The press leaves nothing behind.
offered() {
  local got=true
  [ "$(field .can_build)" = "$1" ] || { echo "offered: not $1"; return 1; }
  cp "$PROJ/data/work-items.jsonl" "$PROJ/tmp/rows"
  press build_now 2>/dev/null || got=false
  cp "$PROJ/tmp/rows" "$PROJ/data/work-items.jsonl"
  [ "$got" = "$1" ] || { echo "a press says $got"; return 1; }
}

@test "act: Build now is offered exactly where it is accepted" {
  local event
  start Draft; offered false
  fixture_replace_in_place "$PROJ/docs/tickets/pending/007_bug_widget.md" Draft Ready; git -C "$PROJ" commit -qam ready; pass
  [[ "$(field .reason)" == "Built. "* ]]; offered true
  for event in failed blocked; do
    python3 "$WI" append --project "$PROJ" --id "$ID" --event "$event"; [ "$(state)" = "$event" ]; offered true
  done
  press drop; offered false; press reopen; offered true
  move pending freezer; pass; offered false
  mkdir -p "$PROJ/docs/tickets/pending"; move freezer pending; pass; offered true
  printf '\n[install]\npaused = true\n' >>"$PROJ/.agents/config.toml"; offered false
  rm -rf "$PROJ"; start Ready; move pending complete Done; pass; [ "$(state)" = shipped ]; offered false
  press reopen; offered false
  rm -rf "$PROJ"; project ""; decide approve; python3 "$WI" sync --project "$PROJ" --init; [ "$(state)" = approved ]; offered false
  python3 "$WI" append --project "$PROJ" --id "$ID" --event failed; offered false      # it never got a ticket
}

@test "queue: one automatic attempt a day, also when you reopen what failed" {
  start Ready; make_stub claude 1; pass; press reopen; pass
  [ "$(stub_calls claude)" = 1 ]
  [[ "$(field '"\(.waiting_on) \(.reason)"')" == "crew Its last build "*'"Build now"'* ]]
  sed 's/"ts":"[^"]*"/"ts":"2026-01-02T00:00:00Z"/' "$PROJ/data/work-items.jsonl" >"$PROJ/tmp/old"; cp "$PROJ/tmp/old" "$PROJ/data/work-items.jsonl"
  pass
  [ "$(stub_calls claude)" = 2 ]
}

@test "queue: a project without a remote is built, and built again when you ask; one whose trunk nobody knows is not" {
  start Ready; pass; press build_now; pass
  [ "$(field '.builds | map(.outcome) | join(" ")')" = "ok ok" ]
  fixture_replace_in_place "$PROJ/.agents/config.toml" '^branch = .*$' ''; git -C "$PROJ" commit -qam "no trunk"; press build_now; pass
  [ "$(field '"\(.state) \(.reason)"')" = 'blocked its trunk is not known: set `branch` in .agents/config.toml' ]
  # The remote is not asked for a trunk without a name.
  git init -q --bare "$BATS_TEST_TMPDIR/origin.git"; git -C "$PROJ" remote add origin "$BATS_TEST_TMPDIR/origin.git"; press build_now; pass
  [[ "$(field .reason)" == "its trunk is not known: "* ]]
  [ "$(stub_calls claude)" = 2 ]
}

@test "queue: one ticket run in a pass, and its ticket is built in the same one" {
  start Draft; fixture_replace_in_place "$PROJ/.agents/config.toml" '^ticket_mode = true$' 'ticket_mode = true'$'\n''ticket_write_grace_min = 0'
  git -C "$PROJ" commit -qam grace; second
  python3 "$WI" append --project "$PROJ" --id mentat:proj:cccccccc --event approved
  export PROJ OTHER; make_stub_script claude 'cd "$PROJ"
if [[ "$*" == *"approved proposal needs a ticket"* ]]; then
  printf "# Other\n\n- **Status**: Ready\n- **Item**: \`$OTHER\`\n" >docs/tickets/pending/008_bug_other.md
else mv docs/tickets/pending/008_bug_other.md docs/tickets/complete/; fi
git add -A; git commit -qm "$RANDOM"; echo "{}"'
  pass
  [ "$(state "$OTHER") $(state mentat:proj:cccccccc)" = "shipped approved" ]
}

@test "queue: reopened and built again, an item ships again" {
  start Ready; make_stub_script claude "$finish"; pass
  [ "$(state)" = shipped ]
  # Its ticket is still in complete/. That does not close it again behind the owner's back.
  press reopen; pass
  [ "$(state)" = ticketed ]
  run press build_now
  [ "$status" -eq 2 ]
  [[ "$output" == *"Move it back to pending/ to go on, or drop the item."* ]]
  ( cd "$PROJ" && git mv docs/tickets/complete/007_bug_widget.md docs/tickets/pending/ && git commit -qm again )
  pass
  # Not by itself: it was built.
  [ "$(field '"\(.state) \(.waiting_on) \(.builds | length)"')" = "ticketed owner 1" ]
  [[ "$(field .reason)" == *'"Build now"'* ]]
  press build_now; pass
  [ "$(field '"\(.state) \(.builds | length)"')" = "shipped 2" ]
}

@test "queue: only a new landing of its ticket ships a reopened item again" {
  start Draft; move pending complete; pass
  [ "$(state)" = shipped ]
  run press build_now
  [ "$output" = "A shipped item cannot be built." ]
  press reopen; pass
  [ "$(state)" = ticketed ]
  # A rebase gives the old landing another commit. The board says where the ticket is.
  GIT_COMMITTER_DATE=2099-01-01T00:00:00Z git -C "$PROJ" commit -q --amend --no-edit; pass
  [[ "$(field '"\(.state) \(.shipped) \(.reason)"')" == "ticketed null Its ticket is in complete/, but the trunk has no commit that moved it there since "* ]]
  # Back in pending/ it is not built by itself: it was shipped, though not by the queue.
  move complete pending Ready; pass
  [ "$(field .waiting_on) $(stub_calls claude)" = "owner 0" ]
  [[ "$(field .reason)" == *'"Build now"'* ]]
  # Finished by hand again. A move that is not committed yet is no landing.
  git -C "$PROJ" mv docs/tickets/pending/007_bug_widget.md docs/tickets/complete/; pass
  [ "$(state)" = ticketed ]
  GIT_AUTHOR_DATE=2099-01-02T00:00:00Z git -C "$PROJ" commit -qm again; pass
  [ "$(state)" = shipped ]
}

@test "queue: an item that was closed by hand and reopened stays open until its ticket lands after that" {
  start Draft; GIT_COMMITTER_DATE=2026-01-04T00:00:00Z move pending complete
  python3 "$WI" append --project "$PROJ" --id "$ID" --event shipped --data '{"commit":"abc1234","evidence":"seen"}'
  press reopen; pass
  [ "$(state)" = ticketed ]
  move complete pending; GIT_AUTHOR_DATE=2099-01-01T00:00:00Z move pending complete; pass
  [ "$(state)" = shipped ]
}

# finished_before NUMBER DATE: another ticket, finished then, whose metadata names the item, too.
finished_before() {
  printf '# Ticket %s: Another\n\n- **Status**: Complete, the rest is `%s`\n' "$1" "$ID" >"$PROJ/docs/tickets/complete/$1_bug_another.md"
  git -C "$PROJ" add -A; git -C "$PROJ" commit -qm another --date "$2"
}

@test "queue: a finished ticket that names the item, too, neither closes an approval that has an open one nor undoes a reopening" {
  # Approved, with a ticket of its own that no pass has seen yet.
  project 'ticket_trigger = "approval"'; make_stub claude 0 '{"result":"done"}'
  finished_before 009 2026-01-01T10:00:00Z; ticket pending Ready; decide approve
  python3 "$WI" sync --project "$PROJ" --init; pass
  [ "$(field '"\(.state) \(.ticket.number) \(.builds | length)"')" = "ticketed 7 1" ]
  # Closed by hand and reopened, it keeps that ticket.
  python3 "$WI" append --project "$PROJ" --id "$ID" --event shipped --data '{"commit":"abc1234"}'; press reopen; press build_now; pass
  [ "$(field '"\(.state) \(.ticket.number) \(.builds | length)"')" = "ticketed 7 2" ]
  # So it does when the other one was finished between the shipping and the reopening.
  move pending complete Complete; pass
  [ "$(state)" = shipped ]
  finished_before 010 "$(date +%s) +0000"; press reopen; pass
  [ "$(field '"\(.state) \(.ticket.number)"')" = "ticketed 7" ]
  # What is finished after that closes it, whichever ticket it is.
  finished_before 011 2099-01-01T00:00:00Z; pass
  [ "$(field '"\(.state) \(.shipped.path)"')" = "shipped docs/tickets/complete/011_bug_another.md" ]
}

@test "queue: an item stays with the ticket that somebody has just finished, though another open one names it" {
  start Draft; move pending complete; pass; press reopen; move complete pending
  printf '# Ticket 012: The rest\n\n- **Status**: Draft\n- **Item**: `%s`\n' "$ID" >"$PROJ/docs/tickets/pending/012_rest.md"
  git -C "$PROJ" add -A; git -C "$PROJ" commit -qm rest; pass
  # Not committed, it is not finished yet.
  git -C "$PROJ" mv docs/tickets/pending/007_bug_widget.md docs/tickets/complete/; pass
  [ "$(field '"\(.state) \(.ticket.path)"')" = "ticketed docs/tickets/complete/007_bug_widget.md" ]
  git -C "$PROJ" commit -qm finished; pass
  [ "$(state)" = shipped ]
}

@test "queue: a ticket that was built or has closed its item is still that one after a new name and after another ticket" {
  start Ready; pass; mkdir -p "$PROJ/docs/tickets/complete"
  move pending freezer
  printf '# Ticket 012: The rest\n\n- **Status**: Draft\n- **Item**: `%s`\n' "$ID" >"$PROJ/docs/tickets/pending/012_rest.md"
  git -C "$PROJ" add -A; git -C "$PROJ" commit -qm rest; pass
  [ "$(field .ticket.number)" = 12 ]
  git -C "$PROJ" rm -q docs/tickets/pending/012_rest.md; mkdir -p "$PROJ/docs/tickets/pending"; move freezer pending; pass
  [[ "$(field .reason)" == "Built. "* ]]
  # Finished with a new name, which a pass has seen before that or not.
  local seen
  for seen in "" yes; do
    rm -rf "$PROJ"; start Draft; mkdir -p "$PROJ/docs/tickets/complete"
    git -C "$PROJ" mv docs/tickets/pending/{007_bug,017}_widget.md; git -C "$PROJ" commit -qm number; [ -z "$seen" ] || pass
    git -C "$PROJ" mv docs/tickets/{pending,complete}/017_widget.md; git -C "$PROJ" commit -qm finished; pass
    [ "$(field '"\(.state) \(.shipped.path)"')" = "shipped docs/tickets/complete/017_widget.md" ]
    # It comes back, first with that name and then with the old one.
    press reopen; mkdir -p "$PROJ/docs/tickets/pending"; git -C "$PROJ" mv docs/tickets/{complete,pending}/017_widget.md
    fixture_replace_in_place "$PROJ/docs/tickets/pending/017_widget.md" 'Draft' 'Ready'; git -C "$PROJ" commit -qam again; pass
    [[ "$(field '"\(.builds | length) \(.reason)"')" == "0 It was shipped before."* ]]
    git -C "$PROJ" mv docs/tickets/pending/{017,007_bug}_widget.md; git -C "$PROJ" commit -qm "the old name"; pass
    [[ "$(field '"\(.builds | length) \(.reason)"')" == "0 It was shipped before."* ]]
  done
}

# rows ROW...: a ledger with these rows, a minute apart. A ROW is ITEM EVENT [DATA].
rows() {
  local row n=0
  for row in "$@"; do
    set -- $row
    printf '{"ts":"2026-01-02T00:%02d:00Z","id":"mentat:proj:%s","event":"%s","data":%s}\n' "$((n += 1))" "$1$1$1$1$1$1$1$1" "$2" "${3:-null}"
  done >"$PROJ/data/work-items.jsonl"
}

@test "queue: the rows of a ledger say which build was for which ticket and which item" {
  local one='{"path":"docs/tickets/pending/1.md","status":"Ready"}' two='{"path":"docs/tickets/pending/2.md","status":"Ready"}' ok='{"outcome":"ok"}'
  project ""
  # Closed by hand, and its ticket was written before somebody reopened it: that ticket opened nothing.
  rows "a approved" "a shipped" "a ticketed $one"; [ "$(state)" = shipped ]
  rows "a approved" "a shipped" "a ticketed $one" "a reopened"
  [ "$(field '"\(.state) \(.reopened)"')" = "ticketed 2026-01-02T00:04:00Z" ]
  # The ticket's commit is from a machine whose clock is ahead.
  rows "a approved" "a build_started $one" "a ticketed $one" "a build_finished $ok"; [ "$(field .built)" = 2026-01-02T00:04:00Z ]
  # What had merged before another ticket was built is not a build that has not merged.
  rows "a approved" "a ticketed $one" "a build_started $one" "a build_finished $ok" "a shipped" "a reopened" "a ticket_seen ${two%\}},\"written\":\"2026-01-02T00:06:00Z\"}" \
    "a build_started $two" "a build_finished $ok" "a ticket_seen $one"
  [ "$(field '"\(.built) \(.shipped_before)"')" = "null true" ]
  # The one that had it built was dropped, and then the ticket got another name.
  rows "b approved" "b ticketed $one" "b build_started $one" "b build_finished $ok" "a approved" "a ticketed $one" "b superseded" "a ticket_seen $two"
  [ "$(field .built)" = 2026-01-02T00:04:00Z ]
  # The ticket had another name already when the second item came to it.
  rows "b approved" "b ticketed $one" "b build_started $one" "b build_finished $ok" "b ticket_seen $two" "a approved" "a ticketed $two"; [ "$(field .built)" = 2026-01-02T00:04:00Z ]
  # A later build of its own counts more, however it ended.
  rows "b approved" "b ticketed $one" "b build_started $one" "b build_finished $ok" "a approved" "a ticketed $one" "b superseded" \
    "a build_started $one" "a build_finished" "a reopened"
  [ "$(field '"\(.state) \(.built)"')" = "ticketed null" ]
  # A build that fails while a person holds the item: afterwards the item says why it failed, not why it was held.
  rows "a approved" "a ticketed $one" "a build_started $one" 'a blocked {"reason":"hold"}' 'a build_finished {"reason":"exit-1"}'; [ "$(field '"\(.state) \(.reason)"')" = "blocked hold" ]
  echo '{"ts":"2026-01-02T00:09:00Z","id":"mentat:proj:aaaaaaaa","event":"unblocked"}' >>"$PROJ/data/work-items.jsonl"
  [ "$(field '"\(.state) \(.reason)"')" = "failed exit-1" ]
  rows "a approved" 'a failed {"reason":"no-ticket"}' 'a blocked {"reason":"hold"}' "a unblocked"; [ "$(field '"\(.state) \(.reason)"')" = "failed no-ticket" ]
}

@test "queue: what a person has blocked before it had a ticket stays blocked when one turns up" {
  project 'ticket_trigger = "approval"'; decide approve; python3 "$WI" sync --project "$PROJ" --init
  python3 "$WI" append --project "$PROJ" --id "$ID" --event blocked --actor owner --data '{"reason":"wait for the audit"}'
  make_stub claude 0 '{"result":"done"}'; ticket pending Ready; pass; pass
  [ "$(field '"\(.state) \(.ticket.path) \(.reason) \(.builds | length)"')" = "blocked docs/tickets/pending/007_bug_widget.md wait for the audit 0" ]
}

@test "sync: a closed item stays closed when a later ticket names it, and gets no row for each look at it" {
  local rows
  project 'ticket_trigger = "approval"'; decide approve; make_stub claude 0 '{"result":"done"}'
  python3 "$WI" sync --project "$PROJ" --init
  python3 "$WI" append --project "$PROJ" --id "$ID" --event shipped --actor owner --data '{"commit":"abc1234"}'
  ticket pending Ready; pass
  [ "$(field '"\(.state) \(.builds | length)"')" = "shipped 0" ]
  # Its ticket is finished after the owner has dropped it.
  press reopen; press drop; move pending complete Complete; rows="$(wc -l <"$PROJ/data/work-items.jsonl")"; pass; pass
  [ "$(state) $(wc -l <"$PROJ/data/work-items.jsonl")" = "superseded $rows" ]
}

@test "act: right after Reopen the board says what the item waits for" {
  start Draft; python3 "$WI" append --project "$PROJ" --id "$ID" --event shipped --actor owner --data '{"commit":"abc1234"}'
  [ "$(field .ticket.status)" = null ]
  press reopen
  [[ "$(field '"\(.state) \(.reason)"')" == "ticketed Only a Ready ticket gets built. "*'says "Draft".' ]]
  # Dropped and finished meanwhile, it is finished.
  press drop; move pending complete Complete; press reopen
  [ "$(state)" = shipped ]
}

@test "queue: without a level nothing is built on another branch than the trunk, and nothing ships from one" {
  start Ready; git -C "$PROJ" switch -qc mine; pass
  [ "$(stub_calls claude) $(field .reason)" = "0 the checkout is on mine, not on main" ]
  move pending complete; pass
  [ "$(state)" != shipped ]
  [ "$(field .reason)" = "Its ticket is finished in the project's checkout, but not on the trunk. The item closes when it is." ]
  rm "$PROJ/docs/tickets/complete/007_bug_widget.md"; pass
  [ "$(field .reason)" = "The project's checkout does not have its ticket, docs/tickets/complete/007_bug_widget.md." ]
  git -C "$PROJ" checkout -q .; git -C "$PROJ" switch -q main; git -C "$PROJ" merge -q mine; pass
  [ "$(state)" = shipped ]
}

@test "sync: a ticket that was finished by hand is finished in any archive_dir, and also where git ignores it" {
  local archive
  for archive in docs/done docs/tickets/archive docs/tickets/complete; do
    rm -rf "$ROOT/proj"; project; decide approve; ticket pending Ready
    printf '\n[write_ticket]\narchive_dir = "%s"\n' "$archive" >>"$PROJ/.agents/config.toml"
    if [ "$archive" = docs/tickets/complete ]; then echo docs/ >>"$PROJ/.gitignore"; git -C "$PROJ" rm -rq --cached docs; fi
    mkdir -p "$PROJ/$archive"; mv "$PROJ/docs/tickets/pending/007_bug_widget.md" "$PROJ/$archive/"; git -C "$PROJ" add -A; git -C "$PROJ" commit -qm done
    python3 "$WI" sync --project "$PROJ" --init
    [ "$(field '"\(.state) \(.shipped.path)"')" = "shipped $archive/007_bug_widget.md" ]
  done
}

@test "act: a request that is refused writes nothing, and a decision during a build does not lose the end of it" {
  local before
  start Ready
  ( cd "$PROJ" && git rm -q docs/tickets/pending/007_bug_widget.md ); ticket complete Done
  before="$(cat "$PROJ/data/work-items.jsonl")"
  run press build_now
  [ "$status" -eq 2 ]
  [ "$(cat "$PROJ/data/work-items.jsonl")" = "$before" ]
  # A sync while the build has already moved its ticket, as a decision on a new proposal makes one.
  ( cd "$PROJ" && git rm -q docs/tickets/complete/007_bug_widget.md && mkdir -p docs/tickets/{pending,complete} ); ticket pending Ready
  export WI PROJ
  make_stub_script claude "${finish%%echo*}"'sleep 1.1; python3 "$WI" sync --project "$PROJ" >&2; sleep 1.1; echo "{\"result\":\"done\"}"'
  pass
  [ "$(field '"\(.state) \(.builds[0].outcome)"')" = "shipped ok" ]
}

@test "queue: a project whose crew builds no tickets says so, takes no request and closes what you build yourself" {
  start Ready
  local how why
  for how in 'ticket_mode = false' 'ticket_mode = true'$'\n''[install]'$'\n''paused = true' 'ticket_mode = = true' 'ticket_mode = "true"' level; do
    why="No crew builds tickets here"; [ "$how" != 'ticket_mode = = true' ] || why="The project's settings, .agents/config.toml, are missing or cannot be read."
    if [ "$how" = level ]; then python3 "$QUARTET_ROOT/agents/lib/level.py" set 3 --config "$PROJ/.agents/config.toml"
    else fixture_replace_in_place "$PROJ/.agents/config.toml" '^ticket_mode = true$' "$how"; fi
    pass
    [ "$(stub_calls claude)" = 0 ]
    [ "$(field '"\(.state) \(.waiting_on)"')" = "ticketed owner" ]
    [[ "$(field .reason)" == "$why"* ]]
    run press build_now
    [ "$status" -eq 2 ]
    [[ "$output" == "$why"* ]]
    [ "$how" = level ] || git -C "$PROJ" checkout -q .agents/config.toml
  done
  move pending complete Done; pass
  [ "$(state) $(stub_calls claude)" = "shipped 0" ]
}

@test "queue: trouble in one project does not stop the others, nor the owner's decisions" {
  start Ready
  # The end of a build without its start, as a session that built by hand can write it.
  python3 "$WI" append --project "$PROJ" --id "$OTHER" --event build_finished --data '{"outcome":"ok"}'
  local odd="$ROOT/aaa"; mkdir -p "$odd"; cp -R "$PROJ/." "$odd/"
  fixture_replace_in_place "$odd/data/work-items.jsonl" 'mentat:proj:' 'mentat:aaa:'
  printf '[build]\nticket_mode = true\nticket_trigger = "approval"\nticket_write_grace_min = "soon"\n' >"$odd/.agents/config.toml"
  run pass
  [ "$status" -eq 1 ]
  [[ "$output" == *'"project": "aaa", "event": "error", "reason": "ValueError('* ]]
  [ "$(field '.builds[0].outcome') $(stub_calls claude)" = "ok 1" ]
  # One in which something breaks later is left alone for this pass, too.
  printf 'branch = "main"\n[build]\nticket_mode = true\nticket_trigger = "approval"\nticket_write_grace_min = 0\n[paths]\nresult_dir = "README.md"\n' >"$odd/.agents/config.toml"
  git -C "$odd" commit -qam odd; python3 "$WI" append --project "$odd" --id mentat:aaa:eeeeeeee --event approved
  run pass --dry-run --max-tickets 0
  [[ "$output" == *'"project": "aaa", '*'"event": "build_started"'* ]]
  run pass
  [ "$status" -eq 1 ]
  [[ "$output" == *'"project": "aaa", "event": "error", "reason": "FileExistsError('* ]]
  [[ "$output" != *build_started* ]]
  # Settings that nobody can use, and rows that no command here has written.
  local settings row
  for settings in 'build = "npm run build"' $'[build]\nticket_mode = true\n[write_ticket]\narchive_dir = ["docs/done"]'; do
    printf '%s\n' "$settings" >"$odd/.agents/config.toml"
    for row in '"data":"yes"' '"ts":1767225600' '"data":{"path":7}' '"id":["mentat:aaa:dddddddd"]' '"event":{}'; do
      printf '%s\xff\n%s\n' '{"id":"' "$(jq -c ". + {$row}" <<<'{"ts":"2026-01-01T00:00:00Z","id":"mentat:aaa:dddddddd","event":"ticketed","data":{}}')" >>"$odd/data/work-items.jsonl"
    done
    run pass --snapshot "$BATS_TEST_TMPDIR/fleet.json"
    [ "$status" -eq 0 ]
    [[ "$output" == *'"project": "aaa", "event": "skip"'* ]]
    [ "$(jq '.projects | length' "$BATS_TEST_TMPDIR/fleet.json")" = 2 ]
  done
  python3 "$WI" append --project "$PROJ" --id mentat:proj:cccccccc --event proposed
  python3 "$WI" decide --root "$ROOT" --id mentat:proj:cccccccc --decision approve
  # The same for a proposal that no pass has seen yet.
  jq '.proposals += [.proposals[0] + {id: "mentat:proj:dddddddd"}]' "$PROJ/tmp/proj-mentat-result.json" >"$PROJ/tmp/r"
  mv "$PROJ/tmp/r" "$PROJ/tmp/proj-mentat-result.json"
  python3 "$WI" decide --root "$ROOT" --id mentat:proj:dddddddd --decision approve
  grep -q dddddddd "$PROJ/data/decisions.jsonl"
}

@test "queue: a snapshot that cannot be written costs nobody a build" {
  start Ready; mkdir -p "$BATS_TEST_TMPDIR/fleet.json/in-the-way"
  run pass --snapshot "$BATS_TEST_TMPDIR/fleet.json"
  [ "$status" -eq 1 ]
  [[ "$output" == *'"project": "the snapshot", "event": "error"'* ]]
  [ "$(field '.builds[0].outcome') $(stub_calls claude)" = "ok 1" ]
}

@test "queue: the board shows a build while it runs" {
  start Ready; export SNAPSHOT="$BATS_TEST_TMPDIR/fleet.json"
  make_stub_script claude 'jq -r ".items[0].state" "$SNAPSHOT" >"$SHIM_LOG/state"; echo "{}"'
  pass --snapshot "$SNAPSHOT"
  [ "$(cat "$SHIM_LOG/state") $(jq -r '.items[0].state' "$SNAPSHOT")" = "building ticketed" ]
}

@test "queue: what a person has blocked is not built until that is over, and an item with a ticket is built once" {
  start Ready; python3 "$WI" append --project "$PROJ" --id "$ID" --event blocked --actor owner --data '{"reason":"wait for the audit"}'; pass
  [ "$(field '"\(.state) \(.waiting_on) \(.reason)"') $(stub_calls claude)" = "blocked owner wait for the audit 0" ]
  python3 "$WI" append --project "$PROJ" --id "$ID" --event unblocked; pass; pass
  [ "$(field '"\(.state) \(.builds | length)"') $(stub_calls claude)" = "ticketed 1 1" ]
  # Blocked before it had a ticket, or approved once more: whatever the order of the rows, it has one now.
  local rows want
  for rows in "blocked ticketed unblocked" "failed blocked ticketed unblocked" "ticketed approved" "ticketed blocked ticketed reopened" "blocked ticketed" \
    "ticketed superseded shipped" "ticketed build_started blocked build_finished unblocked"; do
    case "$rows" in *finished*) want="failed 1 0" ;; *" ticketed") want="blocked 0 0" ;; *shipped) want="superseded 0 0" ;; *) want="ticketed 1 1" ;; esac
    rm -rf "$PROJ"; start Ready; grep -v '"ticketed"' "$PROJ/data/work-items.jsonl" >"$PROJ/tmp/l"; cp "$PROJ/tmp/l" "$PROJ/data/work-items.jsonl"
    rm -f "$SHIM_LOG/claude.argv" # those were other builds
    for event in $rows; do python3 "$WI" append --project "$PROJ" --id "$ID" --event "$event" --data '{"path":"docs/tickets/pending/007_bug_widget.md","status":"Ready"}'; done
    pass; pass
    [ "$(field '"\(.state) \(.builds | length)"') $(stub_calls claude)" = "$want" ]
  done
}

# twin: another project with the same items.
twin() {
  mkdir "$ROOT/aaa"; cp -R "$PROJ/." "$ROOT/aaa/"
  local file; for file in data/work-items.jsonl data/decisions.jsonl tmp/proj-mentat-result.json docs/tickets/pending/007_bug_widget.md; do
    [ ! -e "$ROOT/aaa/$file" ] || fixture_replace_in_place "$ROOT/aaa/$file" 'mentat:proj:' 'mentat:aaa:'; done
  git -C "$ROOT/aaa" commit -qam "another project" || true
}

@test "queue: what the owner asked for is built before the work of another project" {
  start Ready; twin
  press build_now; run pass
  [[ "$output" == *'"project": "proj", '*'"event": "build_started", "trigger": "now"'* ]]
  [[ "$output" != *'"project": "aaa", '*build_started* ]]
}

@test "queue: one pass at a time, and a dry one does nothing" {
  start Ready
  ( exec 9>"$XDG_RUNTIME_DIR/shipyard-work-queue.lock"; flock 9 2>/dev/null || python3 -c 'import fcntl; fcntl.flock(9, 2)'; : >"$BATS_TEST_TMPDIR/held"; sleep 20 ) 3>&- & local holder=$!
  until [ -e "$BATS_TEST_TMPDIR/held" ]; do sleep 0.1; done
  run pass; pkill -P "$holder" || true; kill "$holder" 2>/dev/null || true; wait "$holder" 2>/dev/null || true
  [[ "$output" == *"another pass is running"* ]]
  local before; before="$(cat "$PROJ/data/work-items.jsonl")"
  python3 "$WQ" --root "$ROOT" --dry-run | grep -q build_started
  [ "$(stub_calls claude)" = 0 ]
  [ "$(cat "$PROJ/data/work-items.jsonl")" = "$before" ]
}

@test "queue: nightly, the default, builds inside a window of three hours, also past midnight" {
  project "ticket_nightly_hour = $(date +%-H)"; decide approve; ticket pending Ready
  python3 "$WI" sync --project "$PROJ" --init; make_stub claude 0 '{"result":"done"}'; pass
  [ "$(stub_calls claude)" = 1 ]
  run python3 - "$WQ" <<'PY'
import datetime, importlib.util, sys
spec = importlib.util.spec_from_file_location("queue", sys.argv[1]); queue = importlib.util.module_from_spec(spec); spec.loader.exec_module(queue)
print(*([h for h in range(24) if queue.in_nightly_window({"build": {"ticket_nightly_hour": start}}, datetime.datetime(2026, 1, 1, h, 59))] for start in (2, 23)))
PY
  [ "$output" = "[2, 3, 4] [0, 1, 23]" ]
}

@test "queue: a ticket that is taken back while the queue has another one written is not built" {
  start Ready
  local other=mentat:proj:bbbbbbbb
  fixture_replace_in_place "$PROJ/.agents/config.toml" '^ticket_mode = true$' 'ticket_mode = true'$'\n''ticket_write_grace_min = 0'
  git -C "$PROJ" commit -qam grace
  jq --arg b "$other" '.proposals += [.proposals[0] + {id:$b}]' "$PROJ/tmp/proj-mentat-result.json" >"$PROJ/tmp/r"
  mv "$PROJ/tmp/r" "$PROJ/tmp/proj-mentat-result.json"
  ID="$other" decide approve "$(date -u +%Y-%m-%dT%H:%M:%SZ)"; python3 "$WI" sync --project "$PROJ"
  # Whatever the ledger says last, an item that has a ticket gets no second one.
  python3 "$WI" append --project "$PROJ" --id "$ID" --event approved
  # The same when its owner pauses the project meanwhile.
  export PROJ; make_stub_script claude 'printf "\n[install]\npaused = true\n" >>"$PROJ/.agents/config.toml"; git -C "$PROJ" commit -qam pause; echo "{}"'
  pass
  [ "$(state "$other") $(field '.builds | length')" = "failed 0" ]
  git -C "$PROJ" revert --no-edit HEAD >/dev/null; press reopen "$other"
  # The first run of the model is the one that writes the other ticket.
  export PROJ; make_stub_script claude 'cd "$PROJ"; echo run >>"$SHIM_LOG/runs"
sed "s/: Ready/: Needs owner/" docs/tickets/pending/007_bug_widget.md >tmp/t; cp tmp/t docs/tickets/pending/007_bug_widget.md
git commit -qam "taken back"; echo "{\"result\":\"done\"}"'
  pass
  [ "$(grep -c run "$SHIM_LOG/runs")" = 1 ]
  [ "$(field '"\(.waiting_on) \(.builds | length)"')" = "owner 0" ]
}

@test "queue: reopened after a ticket run that wrote none, an approval gets another one" {
  project 'ticket_trigger = "approval"
ticket_write_grace_min = 0'
  python3 "$WI" sync --project "$PROJ" --init; sleep 1
  decide approve "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  make_stub claude 0 '{"result":"wrote nothing"}'
  pass; pass
  [ "$(state) $(field '[.history[] | select(.event == "ticket_attempted")] | length')" = "failed 1" ]
  press reopen; pass; pass
  [ "$(state) $(field '[.history[] | select(.event == "ticket_attempted")] | length')" = "failed 2" ]
}

@test "queue: a ticket run that was cut off is reported, and one whose item is dropped meanwhile leaves it dropped" {
  project 'ticket_trigger = "approval"'$'\n''ticket_write_grace_min = 0'
  python3 "$WI" sync --project "$PROJ" --init; sleep 1
  decide approve "$(date -u +%Y-%m-%dT%H:%M:%SZ)"; python3 "$WI" sync --project "$PROJ"
  python3 "$WI" append --project "$PROJ" --id "$ID" --event ticket_attempted --actor queue   # and then the machine went down
  make_stub claude 0 '{"result":"done"}'; run pass --dry-run
  [[ "$output" != *ticket_attempted* ]]
  pass
  [ "$(field '"\(.state) \(.waiting_on) \(.reason)"')" = "failed owner the ticket run was cut off before it ended" ]
  press reopen
  # It ends at its time limit, the ticket is written and not committed.
  export WI ROOT ID PROJ; make_stub_script claude 'python3 "$WI" act --root "$ROOT" --action drop --id "$ID" >&2
printf "# Widget\n\n- **Status**: Ready\n- **Item**: \`$ID\`\n" >"$PROJ/docs/tickets/pending/007_bug_widget.md"; exit 124'
  pass; git -C "$PROJ" add -A; git -C "$PROJ" commit -qm written; pass
  [ "$(field '"\(.state) \(.builds | length)"')" = "superseded 0" ]
  # A ticket that turns up after its run failed takes the item out of that, however old it is.
  git -C "$PROJ" rm -q docs/tickets/pending/007_bug_widget.md; git -C "$PROJ" commit -qm gone; mkdir -p "$PROJ/docs/tickets/pending"
  second; sleep 1; make_stub claude 0 '{"result":"wrote nothing"}'; pass
  [ "$(state "$OTHER")" = failed ]
  ID="$OTHER" GIT_COMMITTER_DATE=2026-01-03T00:00:00Z ticket pending "Needs owner"; python3 "$WI" sync --project "$PROJ"
  [ "$(state "$OTHER")" = ticketed ]
}

@test "queue: an item that is dropped in the moment before its build is not built" {
  start Ready
  export WI ROOT ID QUARTET_SESSIONS_CMD='python3 "$WI" act --root "$ROOT" --action drop --id "$ID" >&2'
  pass
  [ "$(state) $(stub_calls claude)" = "superseded 0" ]
  # A sessions command that finds nothing may well end with 1.
  press reopen; export QUARTET_SESSIONS_CMD='exit 1'; pass
  [ "$(stub_calls claude)" = 1 ]
}

@test "act: reopened, an item that was never approved waits for the decision" {
  project; python3 "$WI" sync --project "$PROJ"; press drop; press reopen
  [ "$(field '"\(.state) \(.waiting_on)"')" = "proposed owner" ]
  python3 "$WI" decide --root "$ROOT" --id "$ID" --decision approve
  [ "$(state)" = approved ]
}

@test "act: a reopening counts, whatever goes wrong with the look at the files after it" {
  start Ready; press drop; rm "$PROJ/data/decisions.jsonl"; mkdir "$PROJ/data/decisions.jsonl"       # nobody can read that
  run press reopen
  [ "$status" -eq 0 ]
  [[ "$output" == *"IsADirectoryError"* ]]
  [ "$(field '"\(.state) \(.waiting_on)"')" = "ticketed crew" ]
}

@test "act: a request to build ends when the item is closed" {
  project; decide approve; ticket pending Ready; python3 "$WI" sync --project "$PROJ" --init
  python3 "$WI" act --root "$ROOT" --action build_now --id "$ID"
  python3 "$WI" act --root "$ROOT" --action drop --id "$ID"
  [ "$(field '"\(.state) \(.build_now)"')" = "superseded false" ]
  python3 "$WI" act --root "$ROOT" --action reopen --id "$ID"
  [ "$(field '"\(.state) \(.build_now)"')" = "ticketed false" ]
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
  python3 "$WI" sync --project "$PROJ"; twin
  # One in a pass, however many projects have an approval.
  runs() { cat "$ROOT"/{aaa,proj}/data/work-items.jsonl | grep -c '"ticket_attempted"'; }
  pass
  [ "$(runs) $(state)" = "1 approved" ]
  pass; first="$(stub_calls claude)"
  [ "$(runs) $(state)" = "2 failed" ]
  pass
  [ "$(runs) $(stub_calls claude)" = "2 $first" ]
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
  # Once it ships, a new failure of the same unit is a new item, also when the build that shipped it ended after that.
  for event in ticketed build_started shipped build_finished; do
    python3 "$WI" append --project "$PROJ" --id "$id1" --event "$event" --data '{"outcome":"ok"}'
  done
  id3="$(mentat_merge_proposal "$RES" proj 2026-03-01T00:00:00Z "$(p 'gate failed C')" "$DEC")"
  [ -n "$id3" ]
  # So it is when the unit passed in between, although the ledger still has the item as proposed.
  python3 "$WI" append --project "$PROJ" --id "$id3" --event proposed
  jq '.proposals[-1].status = "resolved"' "$RES" >"$RES.new"; mv "$RES.new" "$RES"
  id4="$(mentat_merge_proposal "$RES" proj 2026-04-01T00:00:00Z "$(p 'gate failed D')" "$DEC")"
  [ -n "$id4" ]
  # Nor does a ledger that cannot be read hide a failure.
  jq '.proposals[-1].status = "resolved"' "$RES" >"$RES.new"; mv "$RES.new" "$RES"
  rm "$PROJ/data/work-items.jsonl"; mkdir "$PROJ/data/work-items.jsonl"
  id5="$(mentat_merge_proposal "$RES" proj 2026-05-01T00:00:00Z "$(p 'gate failed E')" "$DEC" 2>"$PROJ/said")"
  [ -n "$id5" ]
  grep -q "the work-item ledger cannot be read: IsADirectoryError" "$PROJ/said"
}

@test "queue: a failed build's leftovers are parked on a branch and the checkout is clean again" {
  start Ready; make_stub_script claude 'echo half >half-done.txt; exit 1'; pass
  [[ "$(field '"\(.state) \(.reason)"')" == "failed the build run exited 1; unfinished work is on branch wip/007-bug-widget-md-"* ]]
  [ -z "$(git -C "$PROJ" status --porcelain)" ]
  [ "$(git -C "$PROJ" branch --show-current)" = main ]
  git -C "$PROJ" show --stat --format= "$(git -C "$PROJ" branch --list 'wip/*' --format='%(refname:short)')" | grep -q half-done.txt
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

@test "decide: a line in the decisions that somebody wrote in another encoding refuses no approval" {
  project; mv "$PROJ/tmp/proj-mentat-result.json" "$PROJ/tmp/later"; python3 "$WI" sync --project "$PROJ" --init
  mv "$PROJ/tmp/later" "$PROJ/tmp/proj-mentat-result.json"
  printf '{"proposal_id":"mentat:proj:dddddddd","decision":"deny","reason":"\xe2"}\n' >>"$PROJ/data/decisions.jsonl"
  python3 "$WI" decide --root "$ROOT" --id "$ID" --project proj --decision approve
  [ "$(state)" = approved ]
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
