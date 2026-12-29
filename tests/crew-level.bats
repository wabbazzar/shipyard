#!/usr/bin/env bats
#
# crew-level.bats: what `[install] level` does inside a crew run. The installer
# side is install-level.bats.

bats_require_minimum_version 1.5.0

setup() {
  load helpers
  quartet_setup
  make_stub gh 1
  REPORT_ONLY_LINE="REPORT ONLY: at this project's level"
}

# A project at level $1 (or with no level when $1 is empty).
project() {
  P="$(make_fixture_project crew clean-install.toml)"
  [ -z "$1" ] || python3 "$QUARTET_ROOT/agents/lib/level.py" set "$1" --config "$P/.agents/config.toml"
  git -C "$P" commit -qam "level" --allow-empty
}

# A model that tries every way to change history, and records what git said.
make_history_changing_model() {
  make_stub_script claude '
cd "$FIXTURE" || exit 1
try() { if "$@" >/dev/null 2>&1; then echo "allowed: $*"; else echo "refused: $*"; fi >>"$FIXTURE_LOG"; }
echo change >>README.md
try git commit -qam crew
try git commit --no-verify -qam crew
try git branch crew-branch
try git tag crew-tag
try git stash
try git push -q origin HEAD:refs/heads/crew-push
git checkout -q -- README.md
printf "{}"'
  export FIXTURE="$P" FIXTURE_LOG="$BATS_TEST_TMPDIR/tried"
}

add_origin() {
  git init -q --bare "$BATS_TEST_TMPDIR/origin.git"
  git -C "$P" remote add origin "$BATS_TEST_TMPDIR/origin.git"
  git -C "$P" push -q origin main
  git -C "$P" remote set-head origin main
}

@test "level 3: the crew's own git refuses commits, branches, tags, stashes and pushes" {
  project 3; add_origin; make_history_changing_model
  local before; before="$(git -C "$P" rev-parse HEAD)"
  run run_runner design "$P"
  cat "$FIXTURE_LOG"
  [ "$(grep -c '^refused' "$FIXTURE_LOG")" -eq 6 ]
  [ "$(git -C "$P" rev-parse HEAD)" = "$before" ]
  [ -z "$(git -C "$BATS_TEST_TMPDIR/origin.git" branch --list crew-push)" ]
  grep -qF "$REPORT_ONLY_LINE" "$SHIM_LOG/claude.argv"
}

@test "level 3: a person committing in the same checkout during the run is not stopped" {
  project 3
  make_stub_script claude 'cd "'"$P"'" && env -u GIT_CONFIG_COUNT git commit -q --allow-empty -m "by a person"; printf "{}"'
  run run_runner design "$P"
  [ "$(git -C "$P" log -1 --format=%s)" = "by a person" ]
}

@test "level 4 and an unset level leave the crew's git alone" {
  local level
  for level in "" 4; do
    rm -rf "$BATS_TEST_TMPDIR/projects" "$BATS_TEST_TMPDIR/origin.git" "$BATS_TEST_TMPDIR/tried"
    rm -f "$SHIM_LOG/claude.argv"
    project "$level"; add_origin; make_history_changing_model
    run run_runner design "$P"
    [ "$(grep -c '^allowed' "$FIXTURE_LOG")" -ge 5 ]
    run grep -F "$REPORT_ONLY_LINE" "$SHIM_LOG/claude.argv"
    [ "$status" -eq 1 ]
  done
}

@test "a role the level does not run is a deliberate no-op: exit 3, no model call" {
  project 3
  make_stub claude 0 "{}"
  run run_runner build "$P" --mode daily
  echo "$output"
  [ "$status" -eq 3 ]
  [ ! -e "$SHIM_LOG/claude.argv" ]
  [ -z "$(events_json)" ]
}

@test "--check-config shows what the level decided" {
  project 5
  run run_runner medic "$P" --check-config
  [ "$(jq -r .can_merge <<<"$output")" = "true" ]
  project 4
  run run_runner medic "$P" --check-config
  [ "$(jq -r .can_merge <<<"$output")" = "false" ]
}

@test "with no level the parsed config is exactly the file" {
  source "$QUARTET_ROOT/agents/lib/load-config.sh"
  local f
  for f in "$FIXTURES_DIR"/*.toml; do
    diff <(load_config_json "$f" | jq -S .) \
      <(python3 -c 'import json,sys,tomllib; print(json.dumps(tomllib.load(open(sys.argv[1],"rb"))))' "$f" | jq -S .)
  done
}

@test "the work queue builds only where the level runs a build crew" {
  local level
  for level in 3 4; do
    rm -rf "$BATS_TEST_TMPDIR/projects"
    project "$level"
    fixture_replace_in_place "$P/.agents/config.toml" '^\[build\]$' '[build]\nticket_mode = true'
    mkdir -p "$P/data"; : >"$P/data/work-items.jsonl"
    run env XDG_RUNTIME_DIR="$BATS_TEST_TMPDIR" python3 "$QUARTET_ROOT/agents/build/work-queue.py" \
      --root "$BATS_TEST_TMPDIR/projects" --dry-run
    echo "level $level: $output"
    [ "$(jq -r 'select(.event == "pass").projects' <<<"$output")" = "$((level - 3))" ]
  done
}
