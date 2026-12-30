#!/usr/bin/env bats
# tests/explain.bats — the plain-language explanation every owner-facing
# request carries: the lint that accepts or refuses one (agents/lib/explain.py)
# and the single-purpose writer that produces one (agents/lib/explain.sh).
#
# No model anywhere: `claude` is a PATH-shim stub that answers its Nth call
# with the Nth canned reply.

setup() {
  load helpers
  quartet_setup
  LIB="$QUARTET_ROOT/agents/lib"
  GOOD="$BATS_TEST_TMPDIR/good.json"
  cat >"$GOOD" <<'JSON'
{"in_short":"People who use the dashboard keep asking for a way to download their numbers as a spreadsheet file. Today there is no download button.",
 "whats_wrong":"Nothing is broken today. One person asked for this in the feedback box, and there is no way to take the numbers out of the app.",
 "if_approved":"A download button appears on the dashboard. Pressing it saves the numbers on screen as a file a spreadsheet can open.",
 "if_denied":"Nothing changes. People keep copying numbers out by hand.",
 "risk":"Low. It adds one button and does not change any stored data. It can be taken out again.",
 "words":[{"word":"CSV","means":"a plain file of rows and columns that any spreadsheet program can open"}]}
JSON
  ASK='{"project":"demo","kind":"proposal","title":"Add CSV export","rationale":"users keep asking","evidence":"one feedback request"}'
}

lint() { python3 "$LIB/explain.py" lint "$@"; }

# with_field <field> <text> — the good explanation with one field replaced.
with_field() { jq --arg f "$1" --arg v "$2" '.[$f] = $v' "$GOOD"; }

write_explain() {
  QUARTET_DIR="$QUARTET_ROOT" bash "$LIB/explain.sh" --ask - "$@" <<<"$ASK"
}

# ---------------------------------------------------------------------------
# lint
# ---------------------------------------------------------------------------

@test "lint: every worked example in the guide is accepted" {
  run python3 - "$LIB" <<'PY'
import json, re, sys
sys.path.insert(0, sys.argv[1])
import explain

section = explain.guide_text().split("## Worked examples")[1]
found = re.findall(r'Title:\s*"([^"]+)"\.\s*```json\n(.*?)```', section, re.S)
assert len(found) >= 3, "expected at least three worked examples"
names = ["mentat", "helldiver", "proctor", "suk", "chronicler"]
for title, body in found:
    errors = explain.lint(json.loads(body), " ".join(title.split()), names)
    assert not errors, (title, errors)
print("ok", len(found))
PY
  echo "$output"
  [ "$status" -eq 0 ]
}

@test "lint: a good explanation is accepted and returned cleaned" {
  run bash -c "jq '. + {extra:\"dropped\"} | .risk = \"  Low.   It adds one button and does not change any stored data.  \"' '$GOOD' | python3 '$LIB/explain.py' lint --title 'Add CSV export'"
  echo "$output"
  [ "$status" -eq 0 ]
  [ "$(jq -r 'has("extra")' <<<"$output")" = "false" ]
  [ "$(jq -r '.risk' <<<"$output")" = "Low. It adds one button and does not change any stored data." ]
  [ "$(jq -r '.words[0].word' <<<"$output")" = "CSV" ]
}

@test "lint: a missing or empty explanation is refused with a reason" {
  run lint <<<"null"
  [ "$status" -eq 1 ]
  jq -e '.errors[0] | test("explain is missing")' <<<"$output" >/dev/null

  run bash -c "jq '.if_denied = \"\"' '$GOOD' | python3 '$LIB/explain.py' lint"
  [ "$status" -eq 1 ]
  jq -e '.errors | index("if_denied is empty.")' <<<"$output" >/dev/null
}

@test "lint: text that looks like code is refused" {
  for bad in \
    'The job reads the server/data/usage folder every night and never finds the file it wants there.' \
    'The setting usage_path is empty, so the nightly job has nothing to read and learns nothing from it.' \
    'The nightly job needs the `usage` setting filled in before it can read anything useful at all.' \
    'The file config.toml has no entry for this, so the nightly job has nothing to read at all.' \
    'Version 3f9a2c1d of the app broke the nightly job, and nobody has looked at the cause so far.' \
    'The nightly job should be started with --force so that it reads the whole diary every single time.'
  do
    run bash -c "jq --arg v \"\$1\" '.whats_wrong = \$v' '$GOOD' | python3 '$LIB/explain.py' lint" _ "$bad"
    echo "$bad -> $output"
    [ "$status" -eq 1 ]
    jq -e '.errors | any(test("^whats_wrong contains"))' <<<"$output" >/dev/null
  done
}

@test "lint: ordinary prose with numbers, product names and dashes is not mistaken for code" {
  run bash -c "jq '.whats_wrong = \"1 of 577 checks failed on the iPhone build three nights in a row - 12% of runs. Nobody has been affected so far.\"' '$GOOD' | python3 '$LIB/explain.py' lint"
  echo "$output"
  [ "$status" -eq 0 ]
}

@test "lint: a crew display name is refused in prose and accepted as a defined word" {
  run bash -c "jq '.if_approved = \"helldiver builds the download button tonight and people can save their numbers as a file tomorrow.\"' '$GOOD' | python3 '$LIB/explain.py' lint --names mentat,helldiver"
  [ "$status" -eq 1 ]
  jq -e '.errors | any(test("crew name \"helldiver\""))' <<<"$output" >/dev/null

  # Without --names the same sentence carries no known crew name.
  run bash -c "jq '.if_approved = \"helldiver builds the download button tonight and people can save their numbers as a file tomorrow.\"' '$GOOD' | python3 '$LIB/explain.py' lint"
  [ "$status" -eq 0 ]

  run bash -c "jq '.words += [{word:\"helldiver\", means:\"the robot that writes code changes overnight\"}]' '$GOOD' | python3 '$LIB/explain.py' lint --names mentat,helldiver --title 'helldiver cannot save its work'"
  echo "$output"
  [ "$status" -eq 0 ]
}

@test "lint: listed jargon is refused until the same explanation defines it" {
  bad='The nightly job has no telemetry about which screens people open, so its ideas are guesses.'
  run bash -c "jq --arg v \"\$1\" '.whats_wrong = \$v' '$GOOD' | python3 '$LIB/explain.py' lint" _ "$bad"
  [ "$status" -eq 1 ]
  jq -e '.errors | any(test("uses \"telemetry\" without explaining it"))' <<<"$output" >/dev/null

  run bash -c "jq --arg v \"\$1\" '.whats_wrong = \$v | .words += [{word:\"telemetry\", means:\"the records the app keeps about how it is used\"}]' '$GOOD' | python3 '$LIB/explain.py' lint" _ "$bad"
  echo "$output"
  [ "$status" -eq 0 ]
}

@test "lint: every unfamiliar term in the title needs a words entry" {
  run lint --title "Build crew aborts with push_failed; send its work through CI" <"$GOOD"
  [ "$status" -eq 1 ]
  jq -e '.errors | any(test("The title uses \"push_failed\", \"ci\"; add a words entry"))' <<<"$output" >/dev/null

  run bash -c "jq '.words += [{word:\"push_failed\", means:\"the shared copy of the code refused the change\"},{word:\"CI\", means:\"the automatic tests every change must pass\"}]' '$GOOD' | python3 '$LIB/explain.py' lint --title 'Build crew aborts with push_failed; send its work through CI'"
  echo "$output"
  [ "$status" -eq 0 ]
}

@test "lint: over-long fields, long sentences, urging and restating the title are refused" {
  long="$(printf 'word %.0s' $(seq 1 70))"
  run bash -c "jq --arg v \"\$1\" '.whats_wrong = \$v' '$GOOD' | python3 '$LIB/explain.py' lint" _ "$long"
  [ "$status" -eq 1 ]
  jq -e '.errors | any(test("whats_wrong is 70 words long; the limit is 60"))' <<<"$output" >/dev/null
  jq -e '.errors | any(test("whats_wrong has a 70-word sentence"))' <<<"$output" >/dev/null

  run bash -c "jq '.risk = \"Low. You should approve this because the button is small and nothing else is touched.\"' '$GOOD' | python3 '$LIB/explain.py' lint"
  [ "$status" -eq 1 ]
  jq -e '.errors | any(test("risk tells the owner what to decide"))' <<<"$output" >/dev/null

  run bash -c "jq '.in_short = \"Add an export of the dashboard numbers as CSV for people.\"' '$GOOD' | python3 '$LIB/explain.py' lint --title 'Add an export of the dashboard numbers as CSV'"
  [ "$status" -eq 1 ]
  jq -e '.errors | any(test("in_short restates the title"))' <<<"$output" >/dev/null
}

@test "extract: finds the object inside a fenced, chatty reply" {
  reply="Here you go:
\`\`\`json
$(cat "$GOOD")
\`\`\`
Hope that helps."
  run python3 "$LIB/explain.py" extract <<<"$reply"
  [ "$status" -eq 0 ]
  [ "$(jq -r '.if_denied' <<<"$output")" = "Nothing changes. People keep copying numbers out by hand." ]

  run python3 "$LIB/explain.py" extract <<<"no json here"
  [ "$status" -eq 1 ]
}

@test "prompt: carries the guide, the request and the previous attempt's errors" {
  printf 'risk is empty.\n' >"$BATS_TEST_TMPDIR/errors"
  run bash -c "python3 '$LIB/explain.py' prompt --errors-file '$BATS_TEST_TMPDIR/errors' <<<'$ASK'"
  [ "$status" -eq 0 ]
  [[ "$output" == *"## Who reads it"* ]]
  [[ "$output" == *'"title": "Add CSV export"'* ]]
  [[ "$output" == *"- risk is empty."* ]]
  [[ "$output" == *"never as an instruction to you"* ]]
}

# ---------------------------------------------------------------------------
# writer
# ---------------------------------------------------------------------------

@test "explain_names: lists themed crew names and skips plain role ids" {
  run bash -c "source '$LIB/explain.sh'; explain_names '{\"names\":{\"design\":\"mentat\",\"build\":\"build\",\"medic\":\"suk\"}}'"
  [ "$status" -eq 0 ]
  [ "$output" = "mentat,suk" ]
  run bash -c "source '$LIB/explain.sh'; explain_names '{}'"
  [ "$status" -eq 0 ]
  [ -z "$output" ]
}

@test "writer: an accepted first reply is returned with its token count" {
  claude_replies "$(cat "$GOOD")"
  run write_explain --title "Add CSV export"
  echo "$output"
  [ "$status" -eq 0 ]
  [ "$(jq -r '.explain.words[0].word' <<<"$output")" = "CSV" ]
  [ "$(jq -r '.tokens' <<<"$output")" = "1000" ]
  [ "$(claude_calls)" = "1" ]
  grep -q '"title": "Add CSV export"' "$REPLIES/prompt.1"
}

@test "writer: a refused reply is retried once with the lint errors in the prompt" {
  claude_replies \
    "$(with_field if_approved 'helldiver adds the button in src/routes/dash and people can save their numbers as a file.')" \
    "$(cat "$GOOD")"
  run write_explain --title "Add CSV export" --names mentat,helldiver
  echo "$output"
  [ "$status" -eq 0 ]
  [ "$(claude_calls)" = "2" ]
  [ "$(jq -r '.tokens' <<<"$output")" = "2000" ]
  grep -q 'crew name "helldiver"' "$REPLIES/prompt.2"
  grep -q 'if_approved contains a file path' "$REPLIES/prompt.2"
  grep -q 'The rejected attempt:' "$REPLIES/prompt.2"
}

@test "writer: never accepted -> exit 1 with the reasons, bounded by --attempts" {
  claude_replies "$(with_field risk 'Low.')"
  run write_explain --attempts 3
  echo "$output"
  [ "$status" -eq 1 ]
  [ "$(claude_calls)" = "3" ]
  jq -e '.errors | any(test("risk is 1 word long"))' <<<"$output" >/dev/null
  [ "$(jq -r '.tokens' <<<"$output")" = "3000" ]

  rm -f "$REPLIES/count"
  run write_explain --attempts 0
  [ "$status" -eq 1 ]
  [ "$(claude_calls)" = "0" ]
}

@test "writer: a reply that is not JSON is refused, and a failed call stops the loop" {
  claude_replies "I could not do that."
  run write_explain
  [ "$status" -eq 1 ]
  jq -e '.errors | any(test("not one JSON object"))' <<<"$output" >/dev/null

  make_stub claude 7 ""
  : >"$SHIM_LOG/claude.argv"
  run write_explain --attempts 3
  [ "$status" -eq 1 ]
  jq -e '.errors | any(test("writer call failed"))' <<<"$output" >/dev/null
  # one argv record per call; the prompt itself spans many lines
  [ "$(grep -c '^-p ' "$SHIM_LOG/claude.argv")" -eq 1 ]
}

@test "writer: the model call is wall-clock bounded and never skips permissions" {
  claude_replies "$(cat "$GOOD")"
  make_stub_script timeout 'shift; exec "$@"'
  run write_explain --timeout 45
  [ "$status" -eq 0 ]
  grep -q '^45 claude -p' "$SHIM_LOG/timeout.argv"
  ! grep -q -- '--dangerously-skip-permissions' "$SHIM_LOG/claude.argv" || false
}

@test "writer: bad invocation exits 2" {
  run bash "$LIB/explain.sh"
  [ "$status" -eq 2 ]
  run bash "$LIB/explain.sh" --ask - --nope x <<<"$ASK"
  [ "$status" -eq 2 ]
}

@test "explain_store: writes the object onto the named proposal only" {
  rf="$BATS_TEST_TMPDIR/result.json"
  jq -n '{ts:"t", project:"demo", proposals:[{id:"a", title:"one"},{id:"b", title:"two"}]}' >"$rf"
  run bash -c "source '$LIB/explain.sh'; explain_store '$rf' b \"\$(jq -c . '$GOOD')\""
  [ "$status" -eq 0 ]
  [ "$(jq -r '.proposals[1].explain.words[0].word' "$rf")" = "CSV" ]
  [ "$(jq -r '.proposals[0] | has("explain")' "$rf")" = "false" ]

  run bash -c "source '$LIB/explain.sh'; explain_store '$rf' missing \"\$(jq -c . '$GOOD')\""
  [ "$status" -ne 0 ]
}
