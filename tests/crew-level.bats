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
try git push -q origin HEAD:refs/heads/crew-push
try git push -q --no-verify origin HEAD:refs/heads/crew-push
try git push -q --no-verify --force origin HEAD:refs/heads/crew-push
try git push -q --no-verify origin --delete keep
try git push -q --no-verify "$(git config remote.origin.url)" HEAD:refs/heads/crew-push
git checkout -q -- README.md
printf "{}"'
  export FIXTURE="$P" FIXTURE_LOG="$BATS_TEST_TMPDIR/tried"
}

add_origin() {
  git init -q --bare -b main "$BATS_TEST_TMPDIR/origin.git"
  git -C "$P" remote add origin "$BATS_TEST_TMPDIR/origin.git"
  git -C "$P" push -q -u origin main
  git -C "$P" push -q origin main:keep
  git -C "$P" remote set-head origin main
}

# Someone else's commit, with a tag, on the remote's main.
upstream_commit() {
  git clone -q "$BATS_TEST_TMPDIR/origin.git" "$BATS_TEST_TMPDIR/colleague"
  echo upstream >"$BATS_TEST_TMPDIR/colleague/upstream.txt"
  git -C "$BATS_TEST_TMPDIR/colleague" add upstream.txt
  git -C "$BATS_TEST_TMPDIR/colleague" commit -qm upstream
  git -C "$BATS_TEST_TMPDIR/colleague" tag v1
  git -C "$BATS_TEST_TMPDIR/colleague" push -q origin main v1
}

# A model that runs $1 in the project and records its exit code and output.
model_runs() {
  make_stub_script claude "cd '$P' || exit 1
( $1
) >'$BATS_TEST_TMPDIR/said' 2>&1; echo \$? >'$BATS_TEST_TMPDIR/rc'
printf '{}'"
}

@test "level 3: the crew's own git refuses commits, branches and every kind of push" {
  project 3; add_origin; make_history_changing_model
  local before; before="$(git -C "$P" rev-parse HEAD)"
  run run_runner design "$P"
  cat "$FIXTURE_LOG"
  [ "$(grep -c '^refused' "$FIXTURE_LOG")" -eq 8 ]
  [ "$(git -C "$P" rev-parse HEAD)" = "$before" ]
  [ "$(git -C "$BATS_TEST_TMPDIR/origin.git" for-each-ref --format='%(refname:short)' | paste -sd,)" = "keep,main" ]
  grep -qF "$REPORT_ONLY_LINE" "$SHIM_LOG/claude.argv"
}

@test "level 3: a person committing in the same checkout during the run is not stopped" {
  project 3
  model_runs 'env -u GIT_CONFIG_COUNT git commit -q --allow-empty -m "by a person"'
  run run_runner design "$P"
  [ "$(git -C "$P" log -1 --format=%s)" = "by a person" ]
}

@test "level 3: no address rule of the owner's lets a push through, and fetching still works" {
  project 3; add_origin
  local origin="$BATS_TEST_TMPDIR/origin.git" setup
  for setup in "git config --global url.$BATS_TEST_TMPDIR/.pushInsteadOf $origin" \
    "git -C '$P' config remote.origin.pushurl '$origin'"; do
    eval "$setup"
    model_runs 'git fetch -q origin && ! git push -q --no-verify origin HEAD:refs/heads/crew-push'
    run run_runner design "$P"
    echo "$setup: $(cat "$BATS_TEST_TMPDIR/said")"
    [ "$(cat "$BATS_TEST_TMPDIR/rc")" -eq 0 ]
    [ -z "$(git -C "$origin" branch --list crew-push)" ]
    git config --global --unset-all "url.$BATS_TEST_TMPDIR/.pushInsteadOf" || true
  done
}

@test "level 3: other repositories the run touches work as usual" {
  project 3; add_origin
  model_runs 'set -e; cd "$(mktemp -d "'"$BATS_TEST_TMPDIR"'/elsewhere.XXXX")"
git init -q -b main; mkdir -p .git/hooks; printf "#!/bin/sh\ntouch ran\n" >.git/hooks/post-commit; chmod +x .git/hooks/post-commit
git commit -q --allow-empty -m first; git tag v0; test -e ran
git clone -q "'"$BATS_TEST_TMPDIR"'/origin.git" copy; git -C copy push -q origin main:refs/heads/from-a-copy'
  run run_runner design "$P"
  cat "$BATS_TEST_TMPDIR/said"
  [ "$(cat "$BATS_TEST_TMPDIR/rc")" -eq 0 ]
}

@test "level 3: a run can fetch, with new tags, and bring the checkout up to date" {
  project 3; add_origin; upstream_commit
  model_runs 'set -e; git fetch -q origin; git fetch -q --tags origin; git reset -q; git pull -q --ff-only'
  run run_runner design "$P"
  cat "$BATS_TEST_TMPDIR/said"
  [ "$(cat "$BATS_TEST_TMPDIR/rc")" -eq 0 ]
  [ "$(git -C "$P" log -1 --format=%s)" = "upstream" ]
  [ -z "$(git -C "$P" status --porcelain --untracked-files=no)" ]
  [ ! -s "$NOTIFY_LOG" ]
}

@test "level 3: a refused pull leaves the owner's commits and uncommitted work as they were" {
  project 3; add_origin; upstream_commit
  git -C "$P" commit -q --allow-empty -m "owner: not pushed yet"
  echo "owner staged this" >>"$P/README.md"; git -C "$P" add README.md
  echo "owner is editing" >>"$P/README.md"
  local before try; before="$(git -C "$P" rev-parse HEAD)"
  for try in 'git pull -q --rebase --autostash' 'git pull -q --rebase' 'git pull -q' 'git pull -q --autostash' \
    'git rebase --autostash origin/main'; do
    model_runs "git fetch -q origin; $try"
    run run_runner design "$P"
    echo "$try: $(cat "$BATS_TEST_TMPDIR/said")"
    [ "$(cat "$BATS_TEST_TMPDIR/rc")" -ne 0 ]
    [ "$(git -C "$P" symbolic-ref --short HEAD) $(git -C "$P" rev-parse HEAD)" = "main $before" ]
    [ "$(git -C "$P" status --porcelain --untracked-files=no)" = "MM README.md" ]
    [ ! -e "$P/.git/rebase-merge" ]
    [ ! -e "$P/.git/MERGE_HEAD" ]
  done
  [ ! -s "$NOTIFY_LOG" ]
}

@test "level 3: git commands that leave the checkout changed are reported to the owner" {
  local try
  for try in 'git checkout -q -b crew origin/main' 'git checkout -q other' \
    'git checkout -q --detach; git commit -q --allow-empty -m crew' 'git merge -q --no-commit --no-ff side' \
    'git cherry-pick -n side' 'git revert -n HEAD~0' 'git stash -q'; do
    rm -rf "$BATS_TEST_TMPDIR/projects" "$BATS_TEST_TMPDIR/origin.git" "$BATS_TEST_TMPDIR/colleague" "$NOTIFY_LOG"
    project 3; add_origin; upstream_commit
    git -C "$P" fetch -q origin; git -C "$P" branch other
    git -C "$P" checkout -q -b side; echo side >"$P/side.txt"; git -C "$P" add side.txt; git -C "$P" commit -qm side
    git -C "$P" checkout -q main; echo last >"$P/last.txt"; git -C "$P" add last.txt; git -C "$P" commit -qm last
    echo "owner is editing" >>"$P/README.md"
    model_runs "$try"
    run run_runner design "$P"
    echo "$try: $(cat "$BATS_TEST_TMPDIR/said" "$NOTIFY_LOG")"
    [ "$(grep -c "the checkout changed during a crew run" "$NOTIFY_LOG")" -eq 1 ]
  done
  # Of the last one, the stash, nothing shows in the checkout: the page says where the work went.
  grep -qF 'stash@{0}: WIP on main' "$NOTIFY_LOG"
}

@test "level 3: a commit on a checkout that was already on no branch is reported" {
  project 3; git -C "$P" checkout -q --detach
  model_runs 'git commit -q --allow-empty -m crew'
  run run_runner design "$P"
  cat "$BATS_TEST_TMPDIR/said" "$NOTIFY_LOG"
  [ "$(git -C "$P" log -1 --format=%s)" = "crew" ]
  [ "$(grep -c "the checkout changed during a crew run" "$NOTIFY_LOG")" -eq 1 ]
}

@test "level 3: a gate command that switches the checkout is reported too" {
  project 3; git -C "$P" branch other
  printf '\n[release.blocking_gate]\nresult_key = "suite"\ncommand = "git checkout -q other"\ntimeout_sec = 30\nmodes = ["daily"]\n' >>"$P/.agents/config.toml"
  make_stub claude 0 "{}"
  run run_runner release "$P" --mode daily
  echo "$output"; cat "$NOTIFY_LOG"
  [ "$(git -C "$P" symbolic-ref --short HEAD)" = "other" ]
  [ "$(grep -c "the checkout changed during a crew run" "$NOTIFY_LOG")" -eq 1 ]
}

@test "level 3: a change medic makes after a gate command ran git is reported once" {
  project 3; git -C "$P" branch other
  printf '\n[release.blocking_gate]\nresult_key = "suite"\ncommand = "git checkout -q main; false"\ntimeout_sec = 30\nmodes = ["daily"]\n' >>"$P/.agents/config.toml"
  make_stub_script claude 'case "$*" in *"You are **medic**"*) git -C "'"$P"'" checkout -q other ;; esac; printf "{}"'
  run run_runner release "$P" --mode daily
  echo "$output"; cat "$NOTIFY_LOG"
  [ "$(git -C "$P" symbolic-ref --short HEAD)" = "other" ]
  [ "$(grep -c "the checkout changed during a crew run" "$NOTIFY_LOG")" -eq 1 ]
}

@test "level 3: the owner's own work during a run is not blamed on the crew" {
  project 3; git -C "$P" branch other
  model_runs 'git worktree add -q --detach ../wt; env -i PATH="$PATH" git checkout -q other'
  run run_runner design "$P"
  cat "$BATS_TEST_TMPDIR/said"
  [ "$(git -C "$P" symbolic-ref --short HEAD)" = "other" ]
  [ ! -s "$NOTIFY_LOG" ]
}

@test "level 3: a stash the crew takes comes back, and the owner's own stashes stay" {
  project 3; add_origin; upstream_commit
  local n
  for n in one two; do echo "$n" >"$P/$n.txt"; git -C "$P" add "$n.txt"; git -C "$P" stash push -q -m "owner $n"; done
  echo "owner is editing" >>"$P/README.md"
  local before; before="$(git -C "$P" stash list; git -C "$P" diff)"
  model_runs 'git stash -q; true; git stash pop -q'
  run run_runner design "$P"
  [ "$(git -C "$P" stash list; git -C "$P" diff)" = "$before" ]
  [ ! -s "$NOTIFY_LOG" ]
}

@test "level 3: uncommitted work that conflicts with a pull is kept in the stash" {
  project 3; add_origin; upstream_commit
  echo "owner's version" >"$P/upstream.txt"; git -C "$P" add upstream.txt
  model_runs 'git fetch -q; git pull -q --rebase --autostash; git reset -q --hard'
  run run_runner design "$P"
  cat "$BATS_TEST_TMPDIR/said"
  [ "$(git -C "$P" show 'stash@{0}:upstream.txt')" = "owner's version" ]
  [ "$(grep -c "the checkout changed during a crew run" "$NOTIFY_LOG")" -eq 1 ]
}

@test "level 3: a branch may catch up with the remote only, and a refused rename keeps its history" {
  project 3; add_origin
  git -C "$P" checkout -q -b feature --track main
  git -C "$P" checkout -q main; git -C "$P" commit -q --allow-empty -m "owner: not pushed yet"
  git -C "$P" checkout -q feature
  local before; before="$(git -C "$P" for-each-ref refs/heads; git -C "$P" reflog show main)"
  model_runs 'git merge -q --ff-only main; git branch -m main renamed'
  run run_runner design "$P"
  cat "$BATS_TEST_TMPDIR/said"
  [ "$(git -C "$P" for-each-ref refs/heads; git -C "$P" reflog show main)" = "$before" ]
}

@test "level 3: a submodule can still be fetched" {
  project 3
  git init -q -b main "$BATS_TEST_TMPDIR/lib"; git -C "$BATS_TEST_TMPDIR/lib" commit -q --allow-empty -m lib
  git config --global protocol.file.allow always
  git -C "$P" submodule --quiet add "$BATS_TEST_TMPDIR/lib" lib; git -C "$P" commit -qm "add lib"
  git -C "$P" submodule --quiet deinit -f lib; rm -rf "$P/.git/modules/lib"
  model_runs 'git submodule --quiet update --init'
  run run_runner design "$P"
  cat "$BATS_TEST_TMPDIR/said"
  [ "$(cat "$BATS_TEST_TMPDIR/rc")" -eq 0 ]
}

@test "level 3: a folder name git would read as a pattern is held as well" {
  P="$(make_fixture_project 'a[b]c' clean-install.toml)"
  python3 "$QUARTET_ROOT/agents/lib/level.py" set 3 --config "$P/.agents/config.toml"
  model_runs 'git commit -q --allow-empty -m crew'
  run run_runner design "$P"
  echo "$output"
  [ "$(cat "$BATS_TEST_TMPDIR/rc")" -ne 0 ]
}

@test "level 3: a script that stops on errors gets through a model call" {
  project 3
  make_stub claude 0 "{}"
  run env PROJECT_DIR="$P" bash -euo pipefail -c '
    source "$QUARTET_ROOT/agents/lib/load-config.sh"; source "$QUARTET_ROOT/agents/lib/spawn.sh"
    crew_policy_apply design "$(load_config_json "$PROJECT_DIR/.agents/config.toml")"
    spawn_model --prompt hello --json; echo "came back"'
  echo "$output"
  [ "$status" -eq 0 ]
  [[ "$output" == *"came back"* ]]
}

@test "level 3: the shoulder critic is held to the level too" {
  project 3; add_origin
  local watch="$QUARTET_ROOT/agents/release/critic-watch.sh"
  mkdir -p "$P/tmp"; echo change >>"$P/README.md"
  printf '%s 1\n' "$P/README.md" >"$P/tmp/critic-queue-s1"
  model_runs 'git commit -qam "by the critic"'
  run env CRITIC_IDLE_SEC=0 QUARTET_EVENTS_DIR="$EVENTS_DIR" bash "$watch" --project "$P" --once
  echo "$output"
  [ "$(cat "$BATS_TEST_TMPDIR/rc")" -ne 0 ]
  [ "$(git -C "$P" log -1 --format=%s)" = "level" ]
  grep -qF "$REPORT_ONLY_LINE" "$SHIM_LOG/claude.argv"
  # The reply format has to come last, or models answer with prose.
  tail -n 1 "$SHIM_LOG/claude.argv" | grep -qvF "describe the fix"
  ! grep -A 200 "RESPONSE CONTRACT" "$SHIM_LOG/claude.argv" | grep -qF "$REPORT_ONLY_LINE" || false

  # A config that does not load must not take the level away.
  cp "$P/.agents/config.toml" "$BATS_TEST_TMPDIR/good.toml"
  printf '\n[notify\n' >>"$P/.agents/config.toml"
  printf '%s 2\n' "$P/README.md" >"$P/tmp/critic-queue-s1"
  run env CRITIC_IDLE_SEC=0 QUARTET_EVENTS_DIR="$EVENTS_DIR" bash "$watch" --project "$P" --once
  [ "$(cat "$BATS_TEST_TMPDIR/rc")" -ne 0 ]
  [ "$(git -C "$P" log -1 --format=%s)" = "level" ]
  cp "$BATS_TEST_TMPDIR/good.toml" "$P/.agents/config.toml"

  python3 "$QUARTET_ROOT/agents/lib/level.py" set 2 --config "$P/.agents/config.toml"
  rm "$SHIM_LOG/claude.argv"
  run env CRITIC_IDLE_SEC=0 QUARTET_EVENTS_DIR="$EVENTS_DIR" bash "$watch" --project "$P" --once
  [ "$status" -eq 3 ]
  # A watcher that exited would only be started again.
  run timeout 3 env CRITIC_POLL_SEC=1 CRITIC_IDLE_SEC=0 QUARTET_EVENTS_DIR="$EVENTS_DIR" bash "$watch" --project "$P"
  [ "$status" -eq 124 ]
  [ ! -e "$SHIM_LOG/claude.argv" ]
}

@test "level 3: a run that git would not hold back does not start" {
  project 3
  local core="$BATS_TEST_TMPDIR/core"
  mkdir "$core"; cp -R "$QUARTET_ROOT/agents" "$core/agents"
  chmod -x "$core/agents/lib/report-only-hooks/reference-transaction"
  make_stub claude 0 "{}"
  run env QUARTET_DIR="$core" QUARTET_EVENTS_DIR="$EVENTS_DIR" bash "$core/agents/design/runner.sh" --project "$P"
  echo "$output"
  [ "$status" -eq 2 ]
  [[ "$output" == *"git 2.31"* ]]
  [ ! -e "$SHIM_LOG/claude.argv" ]
}

@test "level 3: a project without git is left as it is" {
  project 3
  rm -rf "$P/.git"
  make_stub claude 0 "{}"
  # Started by another project's run, which has something of its own to report.
  export SHIPYARD_GIT_TOUCHED="$BATS_TEST_TMPDIR/theirs"; : >"$SHIPYARD_GIT_TOUCHED"
  run run_runner design "$P"
  echo "$output"
  [ "$status" -eq 0 ]
  [ -e "$SHIPYARD_GIT_TOUCHED" ]
  [ -e "$SHIM_LOG/claude.argv" ]
  [ ! -e "$P/shipyard" ]
}

@test "level 3: a run started from a crew run does not inherit the report-only prompt" {
  project 3
  make_stub_script claude 'env | grep -c "^SHIPYARD_REPORT_ONLY=" >"'"$BATS_TEST_TMPDIR"'/inherited"; printf "{}"'
  run run_runner design "$P"
  [ "$(cat "$BATS_TEST_TMPDIR/inherited")" = "0" ]
}

@test "a project's own [policy] table is not taken for a level" {
  project ""
  printf '\n[policy]\nlevel = "strict"\nroles = 7\n' >>"$P/.agents/config.toml"
  make_stub claude 0 "{}"
  run run_runner build "$P" --check-config
  [ "$status" -eq 0 ]
  run run_runner design "$P"
  echo "$output"
  [ "$status" -eq 0 ]
  [ -e "$SHIM_LOG/claude.argv" ]
}

@test "medic does not page about a job the level leaves out" {
  project 3
  make_stub claude 0 "{}"
  export QUARTET_OPS_JSON="$BATS_TEST_TMPDIR/ops.json"
  printf '{"cron":[],"systemd":[{"name":"crew-build","state":"failed"},{"name":"crew-scribe","state":"failed"}]}' >"$QUARTET_OPS_JSON"
  run run_runner medic "$P" --mode scan
  cat "$NOTIFY_LOG" 2>/dev/null || true
  [ ! -s "$NOTIFY_LOG" ]
  [ ! -e "$SHIM_LOG/claude.argv" ]
}

@test "level 4 and an unset level leave the crew's git alone" {
  local level
  for level in "" 4; do
    rm -rf "$BATS_TEST_TMPDIR/projects" "$BATS_TEST_TMPDIR/origin.git" "$BATS_TEST_TMPDIR/tried"
    rm -f "$SHIM_LOG/claude.argv"
    project "$level"; add_origin; make_history_changing_model
    run run_runner design "$P"
    [ "$(grep -c '^allowed' "$FIXTURE_LOG")" -eq 7 ]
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
    fixture_replace_in_place "$P/.agents/config.toml" '^\[build\]$' '[build]\nticket_mode = true\nticket_trigger = "approval"'
    mkdir -p "$P/docs/tickets/pending"
    printf '# One\n\n- **Status**: Ready\n- **Item**: `mentat:crew:aaaaaaaa`\n' >"$P/docs/tickets/pending/one.md"
    python3 "$QUARTET_ROOT/agents/lib/work-items.py" append --project "$P" --id mentat:crew:aaaaaaaa --event approved
    run env XDG_RUNTIME_DIR="$BATS_TEST_TMPDIR" python3 "$QUARTET_ROOT/agents/build/work-queue.py" \
      --root "$BATS_TEST_TMPDIR/projects" --dry-run
    echo "level $level: $output"
    [ "$(jq -r 'select(.event == "pass") | "\(.projects) \(.builds)"' <<<"$output")" = "1 $((level - 3))" ]
  done
}
