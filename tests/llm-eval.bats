#!/usr/bin/env bats
#
# llm-eval.bats — a skipped, old or broken LLM eval can never look like a pass:
# not to the check, not in the shared skill, and not in the release report.

setup() {
  load helpers
  quartet_setup
  make_stub systemctl 0
  CHECK="$QUARTET_ROOT/kit/evals/eval-result.py"
  SKILL="$QUARTET_ROOT/skills/llm-eval/SKILL.md"
  RESULT="$BATS_TEST_TMPDIR/llm eval.json"
}

# result [jq filter] — write a good result to $RESULT, changed by the filter.
result() {
  jq -n '{
    status: "pass", model: "provider/model", runs_per_case: 3,
    cases: [{id: "moves-dinner", runs: [true, true, true], needed: 3},
            {id: "asks-back", runs: [true, false, true], needed: 2}],
    cost_usd: 0.18, commit: "4f2a9c1", finished_at: (now | todate)
  } | '"${1:-.}" >"$RESULT"
}

# check <code> <word> [option...] — the check's exit code and first word, and a
# next step for everything that is not a pass.
check() {
  local code="$1" word="$2"
  shift 2
  run python3 "$CHECK" check "$RESULT" "$@"
  if [ "$status" -ne "$code" ] || [ "${output%%[: ]*}" != "$word" ]; then
    echo "wanted $code $word, got $status: $output"
    return 1
  fi
  [ "$code" -eq 0 ] || says 'Next: '
}

says() { grep -Fq -- "$1" <<<"$output" || { echo "no '$1' in: $output"; return 1; }; }

SKIP='.status = "skipped" | .reason = "the provider changes this week"'

# ---- the check ---------------------------------------------------------------

@test "check: a finished, complete, recent pass exits 0 and says what was tested" {
  result
  check 0 PASS
  says '2 cases, 3 runs each'
  says 'provider/model'
  says '$0.18'
  says '4f2a9c1'
}

@test "check: every other state has its own exit code and says what to do next" {
  result '.status = "fail" | .cases[0].runs = [true, false, false]'
  check 1 FAIL
  says 'moves-dinner (1 of 3 runs passed, needs 3)'

  result "$SKIP"' | .expires = (now + 864000 | strftime("%Y-%m-%d"))'
  check 3 SKIPPED
  says 'the provider changes this week'
  says 'Nothing was tested'

  rm "$RESULT"
  check 4 MISSING

  result '.finished_at = (now - 8 * 86400 | todate)'
  check 5 EXPIRED
  result "$SKIP"' | .expires = "2026-01-31"'
  check 5 EXPIRED

  echo '{"status": "pass"' >"$RESULT"
  check 6 MALFORMED

  result '{status: "error", reason: "the provider was down"}'
  check 7 ERROR
  says 'the provider was down'
}

@test "check: a skip holds through its last day, and needs a reason and a date" {
  result "$SKIP"' | .expires = (now | strftime("%Y-%m-%d"))'
  check 3 SKIPPED
  result "$SKIP"
  check 6 MALFORMED
  result '.status = "skipped" | .expires = "2099-01-31"'
  check 6 MALFORMED
  result "$SKIP"' | .expires = "next week"'
  check 6 MALFORMED
}

@test "check: the age limit is adjustable, and an old failure is still a failure" {
  result '.finished_at = (now - 3 * 86400 | todate)'
  check 0 PASS
  check 5 EXPIRED --max-age-days 2
  result '.status = "fail" | .reason = "too slow" | .finished_at = "2026-01-31T07:00:00Z"'
  check 1 FAIL
  says 'too slow'
}

@test "check: a pass whose own numbers do not hold up is malformed" {
  while IFS= read -r change; do
    result "$change"
    check 6 MALFORMED || { echo "after: $change"; return 1; }
  done <<'EOF'
.cases = []
.cases = null
.cases = ["moves-dinner"]
.cases[1].runs = [true, true]
.cases[0].runs[0] = null
.cases[0].runs = 3
.cases[0].runs = [true, false, false]
.cases[0].needed = 0
.cases[0].needed = 4
del(.cases[0].needed)
.cases[1].id = .cases[0].id
.cases[0].id = ""
.model = " "
.cost_usd = -1
.cost_usd = "0.18"
del(.cost_usd)
.runs_per_case = true
.runs_per_case = 0
.commit = "unknown"
del(.commit)
.finished_at = "yesterday"
.finished_at = "2026-12-29T07:00:00"
.finished_at = (now + 86400 | todate)
del(.finished_at)
.status = "passed"
del(.status)
[.]
EOF
}

@test "check: a file that is not JSON is malformed, whatever it is" {
  : >"$RESULT"
  check 6 MALFORMED
  printf '\377\376' >"$RESULT"
  check 6 MALFORMED
  result
  fixture_replace_in_place "$RESULT" '0\.18' 'NaN'
  check 6 MALFORMED
  rm "$RESULT"
  mkdir "$RESULT"
  check 6 MALFORMED
}

@test "check: text that cannot be printed does not change the answer" {
  result "$SKIP"' | .expires = (now + 864000 | strftime("%Y-%m-%d")) | .reason = "CUT"'
  sed 's/CUT/an emoji cut in half: \\ud83d/' "$RESULT" >"$RESULT.new" && mv "$RESULT.new" "$RESULT"
  check 3 SKIPPED
}

@test "check: an unknown cost is shown as unknown, never as zero" {
  result '.cost_usd = null'
  check 0 PASS
  says 'cost unknown'
}

@test "check: a bad call has its own exit code too" {
  run python3 "$CHECK" check
  [ "$status" -eq 2 ]
  says 'usage: eval-result.py'
  run python3 "$CHECK" check "$RESULT" --max-age-days soon
  [ "$status" -eq 2 ]
  says 'must be a whole number of days'
}

# ---- the skill ---------------------------------------------------------------

@test "skill: shared, under 150 lines, and names no project" {
  grep -Fxq 'name: llm-eval' "$SKILL"
  grep -Fxq 'roles: [release, human]' "$SKILL"
  grep -Fxq 'kind: shared' "$SKILL"
  [ "$(wc -l <"$SKILL")" -lt 150 ]
  ! grep -Eqi 'TODO|TBD|bopthere|bopbop|shredly|/home/' "$SKILL" || false
}

@test "skill: says how cases are written, graded, repeated, compared and paid for" {
  output="$(tr -s '[:space:]' ' ' <"$SKILL")"
  says 'Write cases from real failures'
  says 'Grade with code'
  says 'a second model only'
  says 'at least three runs'
  says '`baseline.json`'
  says 'the cap'
  says 'Headless: never ask'
}

@test "skill: its example result passes the check it describes" {
  sed -n '/^```json$/,/^```$/p' "$SKILL" | sed '1d;$d' | jq '.finished_at = (now | todate)' >"$RESULT"
  check 0 PASS
}

@test "skill: the command it gives works from a project, through either skills folder" {
  result
  mkdir -p "$BATS_TEST_TMPDIR/my app/tmp"
  cd "$BATS_TEST_TMPDIR/my app"
  cp "$RESULT" tmp/llm-eval.json
  command="$(grep -o 'python3 \.agents/skills/llm-eval/.*eval-result.py check tmp/llm-eval.json' "$SKILL" | head -1)"
  for root in .agents .claude; do
    mkdir -p "$root/skills"
    ln -s "$QUARTET_ROOT/skills/llm-eval" "$root/skills/llm-eval"
    run bash -c "${command/.agents/$root}"
    [ "$status" -eq 0 ] && says 'PASS: ' || { echo "$root: $output"; return 1; }
  done
}

# ---- the release report ------------------------------------------------------

# stub_model <json> — a model that reports <json> as its release result.
stub_model() {
  printf '%s' "$1" >"$BATS_TEST_TMPDIR/model-result"
  make_stub_script claude '
for a in "$@"; do _last="$a"; done
rf="$(printf "%s" "$_last" | grep -oE "\"result_file\":[[:space:]]*\"[^\"]*\"" | head -1 | sed "s/.*\"result_file\":[[:space:]]*\"//; s/\"$//")"
case "$rf" in *release-result.json) cat "'"$BATS_TEST_TMPDIR"'/model-result" >"$rf" ;; esac
printf "%s" "{\"result\":\"x\",\"usage\":{\"input_tokens\":1,\"output_tokens\":1}}"
'
}

# A model that calls everything green, the eval included.
GREEN='{"pass":true,"llmEval":{"pass":true}}'

# release <project name> <mode> [config line...] — one release run. The eval
# result, if there is one, is whatever the test left in $RESULT.
release() {
  local name="$1" mode="$2" line
  shift 2
  PROJ="$(make_fixture_project "$name" can-merge-true.toml)"
  for line in "$@"; do
    fixture_replace_in_place "$PROJ/.agents/config.toml" '^\[release\]$' "[release]
$line"
  done
  [ ! -e "$RESULT" ] || cp "$RESULT" "$PROJ/tmp/llm-eval.json"
  : >"$NOTIFY_LOG"
  run run_runner release "$PROJ" --mode "$mode"
  REPORT="$PROJ/tmp/$name-release-result.json"
}

READ='llm_eval_result = "tmp/llm-eval.json"'

@test "release: a pass is reported with what was tested" {
  stub_model "$GREEN"
  result
  release evalpass daily "$READ"
  [ "$status" -eq 0 ]
  jq -e '.pass == true and .llmEval.pass == true and .llmEval.exitCode == 0' "$REPORT"
  grep -Fq 'LLM eval: PASS: 2 cases, 3 runs each' "$NOTIFY_LOG"
}

@test "release: an agreed skip is shown as a skip and is never counted as a pass" {
  stub_model "$GREEN"
  result "$SKIP"' | .expires = (now + 864000 | strftime("%Y-%m-%d"))'
  release evalskip daily "$READ"
  [ "$status" -eq 0 ]
  jq -e '.pass == true and .llmEval.pass == false and .llmEval.exitCode == 3' "$REPORT"
  grep -Fq 'LLM eval: SKIPPED' "$NOTIFY_LOG"
}

@test "release: a missing, old, broken, unfinished or failed eval fails the run and says why" {
  stub_model "$GREEN"
  while IFS='|' read -r name code word change; do
    rm -f "$RESULT"
    [ "$change" = none ] || result "$change"
    release "$name" daily "$READ"
    [ "$status" -eq 1 ] || { echo "$name: exit $status: $output"; return 1; }
    jq -e --argjson code "$code" --arg says "LLM eval: $word" '
      .pass == false and .llmEval.pass == false and .llmEval.exitCode == $code
      and any(.errors[]; startswith($says))' "$REPORT" || { cat "$REPORT"; return 1; }
    grep -Fq "FAILED (daily)|LLM eval: $word" "$NOTIFY_LOG" || { cat "$NOTIFY_LOG"; return 1; }
  done <<'EOF'
evalgone|4|MISSING|none
evalold|5|EXPIRED|.finished_at = "2026-01-31T07:00:00Z"
evalbroken|6|MALFORMED|.cases = []
evalerror|7|ERROR|{status: "error", reason: "the provider was down"}
evalfail|1|FAIL|.status = "fail" | .cases[0].runs = [false, false, false]
EOF
}

@test "release: the eval is read after the blocking gate, which may be what runs it" {
  stub_model "$GREEN"
  result
  mv "$RESULT" "$BATS_TEST_TMPDIR/fresh.json"
  release evalgate daily "$READ" "blocking_gate = { command = \"cp '$BATS_TEST_TMPDIR/fresh.json' tmp/llm-eval.json\", timeout_sec = 5, modes = [\"daily\"], result_key = \"evalRun\" }"
  [ "$status" -eq 0 ]
  jq -e '.pass == true and .evalRun.pass == true and .llmEval.exitCode == 0' "$REPORT"
}

@test "release: the project's own age limit is used, and one that cannot be read fails the run" {
  stub_model "$GREEN"
  result '.finished_at = (now - 3 * 86400 | todate)'
  release evalage daily "$READ" 'llm_eval_max_age_days = 2'
  [ "$status" -eq 1 ]
  jq -e '.llmEval.exitCode == 5' "$REPORT"
  release evalbadage daily "$READ" 'llm_eval_max_age_days = "soon"'
  [ "$status" -eq 1 ]
  jq -e '.pass == false and .llmEval.pass == false and .llmEval.exitCode == 2' "$REPORT"
  grep -Fq 'must be a whole number of days' "$NOTIFY_LOG"
}

@test "release: errors the model wrote as plain text do not hide a missing eval" {
  stub_model '{"pass":true,"errors":"none"}'
  release evaltext daily "$READ"
  [ "$status" -eq 1 ]
  jq -e '.pass == false and (.errors | length) == 2' "$REPORT"
}

@test "release: without the setting, and in a hook, nothing is read and nothing changes" {
  stub_model '{"pass":true}'
  result '.status = "fail" | .reason = "must not be read"'
  release evalunset daily
  [ "$status" -eq 0 ]
  [ "$(cat "$REPORT")" = '{"pass":true}' ]
  release evalhook hook "$READ"
  [ "$status" -eq 0 ]
  [ "$(cat "$REPORT")" = '{"pass":true}' ]
  ! grep -Fq 'LLM eval' "$NOTIFY_LOG" || false
  ! grep -Fq '## LLM eval' "$SHIM_LOG/claude.argv" || false
  release evaldaily daily "$READ"
  [ "$(grep -Fc '## LLM eval' "$SHIM_LOG/claude.argv")" -eq 1 ]
}

@test "release: --check-config names the eval file only when one is set" {
  PROJ="$(make_fixture_project evalconfig can-merge-true.toml)"
  before="$(run_runner release "$PROJ" --check-config)"
  ! grep -q llm_eval <<<"$before" || false
  fixture_replace_in_place "$PROJ/.agents/config.toml" '^\[release\]$' "[release]
$READ"
  after="$(run_runner release "$PROJ" --check-config)"
  [ "$(jq -r .llm_eval_result <<<"$after")" = tmp/llm-eval.json ]
  [ "$(jq -S 'del(.llm_eval_result)' <<<"$after")" = "$(jq -S . <<<"$before")" ]
}

@test "release: the role prompt leaves the eval's verdict to the runner" {
  output="$(tr -s '[:space:]' ' ' <"$QUARTET_ROOT/agents/release/llm-eval.md")"
  says 'llm_eval_result'
  says 'Do not write `llmEval`'
}
