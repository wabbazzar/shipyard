#!/usr/bin/env bats
# tests/design-explain.bats — the design runner and the owner-facing parts of
# a proposal: `approval_action` (always kept) and, under `[explain] required`,
# a plain-language `explain` object held to agents/lib/explain.py.
#
# No model: `claude` is the multi-reply PATH stub from helpers.bash.

setup() {
  load helpers
  quartet_setup
  GOOD_EXPLAIN='{"in_short":"People who use the dashboard keep asking for a way to download their numbers as a spreadsheet file. Today there is no download button.","whats_wrong":"Nothing is broken today. One person asked for this in the feedback box, and there is no way to take the numbers out of the app.","if_approved":"A download button appears on the dashboard. Pressing it saves the numbers on screen as a file a spreadsheet can open.","if_denied":"Nothing changes. People keep copying numbers out by hand.","risk":"Low. It adds one button and does not change any stored data. It can be taken out again.","words":[{"word":"CSV","means":"a plain file of rows and columns that any spreadsheet program can open"}]}'
  # Names a crew and a folder: refused by the lint.
  BAD_EXPLAIN="$(jq -c '.if_approved = "helldiver adds the button in src/routes/dash and people can save their numbers as a file."' <<<"$GOOD_EXPLAIN")"
}

# proposal <explain-json|null> — a one-proposal model reply.
proposal() {
  jq -cn --argjson e "$1" '[{type:"feature", title:"Add CSV export",
    rationale:"users keep asking", evidence:"fyi: please add CSV export",
    suggested_scope:"export module", severity:"med",
    approval_action:"Add a download button that saves the dashboard numbers as a file."}
    + (if $e == null then {} else {explain:$e} end)]'
}

run_design() {
  QUARTET_DIR="$QUARTET_ROOT" QUARTET_EVENTS_DIR="$EVENTS_DIR" \
  QUARTET_NOTIFY_CMD="$NOTIFY_CMD" QUARTET_SOURCE="test" \
    bash "$QUARTET_ROOT/agents/design/runner.sh" --project "$1" --mode design
}

# project <name> [toml...] — a spacetime-named fixture with extra config.
project() {
  local name="$1" p
  shift
  p="$(make_fixture_project "$name" names-spacetime.toml)"
  [ "$#" -eq 0 ] || printf '\n%s\n' "$@" >>"$p/.agents/config.toml"
  printf '%s\n' "$p"
}

opened() { events_json | jq -c 'select(.event=="design.proposal.opened")'; }
explained() { events_json | jq -c 'select(.event=="design.proposal.explained")'; }

# ---------------------------------------------------------------------------

@test "approval_action written by the model reaches the result file" {
  P="$(project expact)"
  claude_replies "$(proposal null)"
  run run_design "$P"
  [ "$status" -eq 0 ]
  RF="$P/tmp/expact-mentat-result.json"
  [ "$(jq -r '.proposals[0].approval_action' "$RF")" = \
    "Add a download button that saves the dashboard numbers as a file." ]
}

@test "[explain] unset: prompt, result file and events carry no explanation" {
  P="$(project expoff)"
  claude_replies "$(proposal "$GOOD_EXPLAIN")"
  run run_design "$P"
  [ "$status" -eq 0 ]
  [ "$(claude_calls)" = "1" ]
  ! grep -q 'plain-language explanation' "$REPLIES/prompt.1" || false
  RF="$P/tmp/expoff-mentat-result.json"
  [ "$(jq -r '.proposals[0] | has("explain")' "$RF")" = "false" ]
  [ -z "$(explained)" ]
}

@test "required: the prompt carries the guide and the crew names to avoid" {
  P="$(project expprompt '[explain]' 'required = true' 'about = "A dashboard for a bakery."')"
  claude_replies "$(proposal "$GOOD_EXPLAIN")"
  run run_design "$P"
  [ "$status" -eq 0 ]
  grep -q '## Who reads it' "$REPLIES/prompt.1"
  grep -q '"explain"' "$REPLIES/prompt.1"
  grep -q 'mentat' "$REPLIES/prompt.1"
  grep -q 'A dashboard for a bakery.' "$REPLIES/prompt.1"
}

@test "required: an accepted inline explanation is stored with no second model call" {
  P="$(project expinline '[explain]' 'required = true')"
  claude_replies "$(proposal "$GOOD_EXPLAIN")"
  run run_design "$P"
  [ "$status" -eq 0 ]
  [ "$(claude_calls)" = "1" ]
  RF="$P/tmp/expinline-mentat-result.json"
  [ "$(jq -r '.proposals[0].explain.if_denied' "$RF")" = \
    "Nothing changes. People keep copying numbers out by hand." ]
  [ "$(jq -r '.proposals[0].explain | keys | join(",")' "$RF")" = \
    "if_approved,if_denied,in_short,risk,whats_wrong,words" ]
  [ "$(explained | jq -r '.outcome')" = "inline" ]
  [ "$(opened | jq -r '.tokens')" = "1000" ]
}

@test "required: a refused inline explanation is rewritten by the writer and stored" {
  P="$(project exprepair '[explain]' 'required = true' 'about = "A dashboard for a bakery."')"
  claude_replies "$(proposal "$BAD_EXPLAIN")" "$GOOD_EXPLAIN"
  run run_design "$P"
  [ "$status" -eq 0 ]
  [ "$(claude_calls)" = "2" ]
  grep -q 'crew name "helldiver"' "$REPLIES/prompt.2"
  grep -q 'A dashboard for a bakery.' "$REPLIES/prompt.2"
  grep -q '"title": "Add CSV export"' "$REPLIES/prompt.2"
  RF="$P/tmp/exprepair-mentat-result.json"
  [ "$(jq -r '.proposals[0].explain.if_approved' "$RF")" = \
    "A download button appears on the dashboard. Pressing it saves the numbers on screen as a file a spreadsheet can open." ]
  [ "$(explained | jq -r '.outcome')" = "repaired" ]
  # both calls count against the daily budget
  [ "$(opened | jq -r '.tokens')" = "2000" ]
  events_json | jq -s -e 'any(.[]; .event=="job.end" and .status=="ok" and .tokens==2000)' >/dev/null
}

@test "required: a proposal with no explanation at all is sent to the writer" {
  P="$(project expnone '[explain]' 'required = true')"
  claude_replies "$(proposal null)" "$GOOD_EXPLAIN"
  run run_design "$P"
  [ "$status" -eq 0 ]
  [ "$(claude_calls)" = "2" ]
  [ "$(jq -r '.proposals[0].explain.words[0].word' "$P/tmp/expnone-mentat-result.json")" = "CSV" ]
  [ "$(explained | jq -r '.outcome')" = "repaired" ]
}

@test "required: nothing acceptable -> the proposal is kept and marked missing" {
  P="$(project expmissing '[explain]' 'required = true')"
  claude_replies "$(proposal "$BAD_EXPLAIN")" "$BAD_EXPLAIN"
  run run_design "$P"
  [ "$status" -eq 0 ]
  # one drafting call + the default two writer attempts
  [ "$(claude_calls)" = "3" ]
  RF="$P/tmp/expmissing-mentat-result.json"
  [ "$(jq '.proposals | length' "$RF")" = "1" ]
  [ "$(jq -r '.proposals[0] | has("explain")' "$RF")" = "false" ]
  [ "$(explained | jq -r '.outcome')" = "missing" ]
  grep -q 'crew name "helldiver"' "$P/tmp/expmissing-mentat-last-run.log"
}

@test "required with writer_attempts = 0: no writer call" {
  P="$(project expzero '[explain]' 'required = true' 'writer_attempts = 0')"
  claude_replies "$(proposal "$BAD_EXPLAIN")" "$GOOD_EXPLAIN"
  run run_design "$P"
  [ "$status" -eq 0 ]
  [ "$(claude_calls)" = "1" ]
  [ "$(explained | jq -r '.outcome')" = "missing" ]
}
