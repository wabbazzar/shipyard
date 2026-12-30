#!/usr/bin/env bats
#
# build-worktree.bats: at level 4 and 5 a build runs in a worktree of its own,
# and the runner, not the model, checks the diff, pushes it and opens the pull
# request. The path rules themselves are path-fence.bats.

setup() {
  load helpers
  quartet_setup
  TICKET=docs/tickets/pending/add-widget.md
  URL=https://example.invalid/pull/7
  export ORIGIN="$BATS_TEST_TMPDIR/origin.git"
  export TMPDIR="$BATS_TEST_TMPDIR/temp"; mkdir "$TMPDIR"
  make_stub gh 0 "$URL"
}

# project LEVEL [NAME]: a project with a remote, protected files and a Ready
# ticket. LEVEL "" sets no level.
project() {
  rm -rf "$BATS_TEST_TMPDIR/projects" "$ORIGIN" "$SHIM_LOG"/{gh.argv,claude.argv,claude.cwd,notify.log} "$EVENTS_DIR"/*
  export P; P="$(make_fixture_project "${2:-crew}" clean-install.toml)"
  [ -z "$1" ] || python3 "$QUARTET_ROOT/agents/lib/level.py" set "$1" --config "$P/.agents/config.toml"
  build_config 'ticket_mode = true' 'forbidden_paths = ["server/auth.py", "secret/**"]'
  mkdir -p "$P/src" "$P/server" "$P/$(dirname "$TICKET")"
  echo 1 >"$P/src/app.js"; echo 1 >"$P/server/auth.py"
  printf '# Add the widget\n\n- **Status**: Ready\n- **Item**: `mentat:crew:aaaaaaaa`\n' >"$P/$TICKET"
  printf 'tmp/\ndata/\n.worktrees/\n' >"$P/.gitignore"
  git -C "$P" add -A; git -C "$P" commit -qm "project"
  git init -q --bare -b main "$ORIGIN"
  git -C "$P" remote add origin "$ORIGIN"
  git -C "$P" push -q -u origin main 2>/dev/null
  REMOTE="$(remote)"; BEFORE="$(snapshot)"
}

# build_config LINE...: add lines under [build].
build_config() {
  local line
  for line in "$@"; do fixture_replace_in_place "$P/.agents/config.toml" '^\[build\]$' "[build]"$'\n'"$line"; done
}
publish_config() { build_config "$@"; git -C "$P" commit -qam config; git -C "$P" push -q; REMOTE="$(remote)"; BEFORE="$(snapshot)"; }

# model SCRIPT: a model that runs SCRIPT where it was started. In a nightly run
# it also claims a pull request that does not exist.
model() {
  rm -f "$SHIM_BIN/claude" # a model that is still running keeps its own script
  make_stub_script claude '
pwd -P >>"'"$SHIM_LOG"'/claude.cwd"
RESULT="$(sed -n "s/.*write your result to \(.*\) — JSON only.*/\1/p" <<<"${@: -1}")"
[ -z "$RESULT" ] || echo "{\"pass\":true,\"items\":[{\"id\":\"fyi_1\",\"classification\":\"ATTEMPT\",\"outcome\":\"pr_opened\",\"branch\":\"build/claimed\",\"pr_url\":\"https://example.invalid/claimed\"}]}" >"$RESULT"
save() { git add -A && git commit -qm "${1:-work}"; }
'"$1"'
printf "%s" "{\"result\":\"I added the widget and ran the tests.\",\"usage\":{\"input_tokens\":3,\"output_tokens\":2}}"'
}

build() {
  if [ "$1" = ticket ]; then run run_runner build "$P" --mode ticket --ticket-file "$P/$TICKET"
  else run run_runner build "$P" --mode "$1"; fi
  echo "$1: status=$status: $output"; tail -n 25 "$P"/tmp/*last-run.log 2>/dev/null || true; notify_log
}

remote() { git -C "$ORIGIN" for-each-ref --format='%(objectname) %(refname)'; }
kept() { git -C "$P" for-each-ref --format='%(refname:short)' refs/heads/build; }
notices() { notify_log | wc -l | tr -d ' '; }
job_end() { events_json | jq -c 'select(.event == "job.end")'; }
opened() { stub_argv gh | grep -c '^pr create' || true; }

# The shared checkout: branch, commit, uncommitted changes and every file.
snapshot() {
  git -C "$P" symbolic-ref HEAD; git -C "$P" rev-parse HEAD; git -C "$P" stash list
  git -C "$P" status --porcelain --untracked-files=all
  (cd "$P" && find . \( -path ./.git -o -path ./tmp -o -path ./data -o -path ./.worktrees \) -prune -o -type f -print |
    LC_ALL=C sort | while IFS= read -r file; do cksum "$file"; done)
}

# No worktree or temporary file is left, and the shared checkout is as it was.
untouched() {
  [ "$(git -C "$P" worktree list | wc -l)" -eq 1 ]
  [ -z "$(ls -A "$P/.worktrees" "$TMPDIR" | grep -v :)" ]
  diff <(echo "$BEFORE") <(snapshot)
}

# refused MODE FILE: no pull request, nothing pushed, work kept, owner told once.
refused() {
  [ "$(opened)" -eq 0 ]
  [ "$(remote)" = "$REMOTE" ]
  [ "$(kept | wc -l)" -eq 1 ]
  [ "$(notices)" -eq 1 ]
  [[ "$(notify_log)" == *"$2"*"$(kept)"* ]]
  [ "$(job_end | jq -r .status)" = fail ]
  [ "$(wc -l <"$SHIM_LOG/claude.cwd")" -eq 1 ] # one model run
  if [ "$1" = ticket ]; then [ "$status" -eq 1 ]; fi
  untouched
}

# ---- the good path ----------------------------------------------------------

@test "ticket build: runs in its own worktree on its own branch, then the runner publishes it" {
  project 4
  # The remote trunk is ahead of the checkout; the build starts from the remote.
  git clone -q "$ORIGIN" "$BATS_TEST_TMPDIR/other"
  echo 2 >"$BATS_TEST_TMPDIR/other/src/newer.js"
  git -C "$BATS_TEST_TMPDIR/other" add -A; git -C "$BATS_TEST_TMPDIR/other" commit -qm newer
  git -C "$BATS_TEST_TMPDIR/other" push -q
  model 'test -f src/newer.js || exit 9
git branch --show-current >"'"$SHIM_LOG"'/branch"; echo 1 >src/widget.js; save "add the widget"; echo 2 >src/later.js'
  build ticket
  [ "$status" -eq 0 ]
  [ "$(cat "$SHIM_LOG/claude.cwd")" = "$(cd "$P" && pwd -P)/.worktrees/build-add-widget" ]
  [ "$(cat "$SHIM_LOG/branch")" = build/add-widget ]
  # Work the model forgot to commit is part of what it tested, so it goes along.
  [ "$(git -C "$ORIGIN" diff --name-only main build/add-widget | tr '\n' ' ')" = "src/later.js src/widget.js " ]
  git -C "$ORIGIN" log -1 --format=%b build/add-widget | grep -F "The build runner committed this"
  [ "$(opened)" -eq 1 ]
  stub_argv gh | grep -F -- "--base main --head build/add-widget --title Add the widget"
  stub_argv gh | grep -F "I added the widget and ran the tests."
  stub_argv gh | grep -F "## Acceptance"
  stub_argv gh | grep -F "## Verification"
  [ "$(notices)" -eq 1 ]
  [[ "$(notify_log)" == *"$URL"* ]]
  [ "$(job_end | jq -r '[.status, .branch, .pr_url] | join(" ")')" = "ok build/add-widget $URL" ]
  [ -z "$(kept)" ]
  untouched
}

@test "nightly build: one branch, one pull request, and the result file holds facts" {
  project 5
  model 'echo 1 >src/widget.js; save'
  build live
  [ "$status" -eq 0 ]
  [ "$(opened)" -eq 1 ]
  local branch; branch="$(git -C "$ORIGIN" for-each-ref --format='%(refname:short)' refs/heads/build)"
  [[ "$branch" == build/nightly-* ]]
  [ "$(jq -r '.items[0] | [.outcome, .branch, .pr_url] | join(" ")' "$P/tmp/crew-build-result.json")" = "pr_opened $branch $URL" ]
  [ "$(job_end | jq -r .status)" = ok ]
  [[ "$(notify_log)" == *"$URL"* ]]
  [ -z "$(kept)" ]
  untouched
}

@test "nightly build with nothing to do leaves nothing and opens nothing" {
  project 4
  model 'echo "{\"pass\":true,\"items\":[{\"id\":\"fyi_1\",\"classification\":\"SKIP\",\"reason\":\"vague\"}]}" >"$RESULT"'
  build live
  [ "$status" -eq 0 ]
  [ "$(job_end | jq -r .status)" = ok ]
  [ "$(opened)" -eq 0 ]
  [ "$(remote)" = "$REMOTE" ]
  [ -z "$(kept)" ]
  untouched
}

# ---- the fence, in every mode -----------------------------------------------

forbidden_edits=(
  'echo 2 >>server/auth.py; save|server/auth.py'
  'git mv server/auth.py src/login.py; save|server/auth.py'
  'mkdir secret; echo 1 >secret/key.txt|secret/key.txt'
  'echo "# looser" >>.agents/config.toml; save|.agents/config.toml'
  'mkdir scripts; echo "print(0)" >scripts/shipyard-gates.py; save|scripts/shipyard-gates.py'
  'mkdir -p .github/workflows; echo "on: push" >.github/workflows/shipyard-gates.yml|.github/workflows/shipyard-gates.yml'
)

@test "ticket build: a forbidden edit, rename or fence change never gets a pull request" {
  local edit
  for edit in "${forbidden_edits[@]}"; do
    project 4; model "echo 1 >src/widget.js; ${edit%|*}"
    build ticket
    refused ticket "${edit##*|}"
    [ "$(git -C "$P" show "$(kept):src/widget.js")" = 1 ]
  done
}

@test "nightly build: a forbidden edit, rename or fence change never gets a pull request" {
  local edit
  for edit in "${forbidden_edits[@]}"; do
    project 5; model "echo 1 >src/widget.js; ${edit%|*}"
    build live
    refused live "${edit##*|}"
    [ "$(jq -r '[.pass, .items[0].outcome, .items[0].pr_url] | map(tostring) | join(" ")' "$P/tmp/crew-build-result.json")" = "false scope_blew null" ]
  done
}

@test "incident build: still retired, so no model runs and nothing can be opened" {
  project 5; model 'echo 2 >>server/auth.py; save'
  run run_runner build "$P" --mode incident
  [ "$status" -eq 3 ]
  [ "$(stub_calls claude)" -eq 0 ]
  [ "$(opened)" -eq 0 ]
  untouched
}

@test "the fence that counts is the one from before the model ran" {
  project 4
  # A project that keeps its crew config out of git, where only the live file exists.
  git -C "$P" rm -rq --cached .agents; echo .agents/ >>"$P/.gitignore"
  git -C "$P" commit -qam untrack; git -C "$P" push -q; REMOTE="$(remote)"
  model 'sed "/forbidden_paths/d" "$P/.agents/config.toml" >"$P/tmp/looser"; cat "$P/tmp/looser" >"$P/.agents/config.toml"
echo 1 >src/widget.js; save'
  build ticket
  [ "$status" -eq 1 ]
  [ "$(opened)" -eq 0 ]
  [ "$(remote)" = "$REMOTE" ]
  [[ "$(notify_log)" == *".agents/config.toml"* ]]
}

@test "a path check that cannot tell stops the pull request too" {
  local mode other="$BATS_TEST_TMPDIR/other"
  for mode in ticket live; do
    project 4
    rm -rf "$other"; git clone -q "$ORIGIN" "$other"
    # Somebody lands a rule nobody can read while the model works.
    fixture_replace_in_place "$other/.agents/config.toml" '^forbidden_paths.*$' 'forbidden_paths = ["{a,b}"]'
    model "echo 1 >src/widget.js; save; git -C '$other' commit -qam rules; git -C '$other' push -q"
    build "$mode"
    [ "$(git -C "$ORIGIN" log -1 --format=%s main)" = rules ]
    [ "$(opened)" -eq 0 ]
    [ "$(remote | grep -c refs/heads/build/)" -eq 0 ]
    [ "$(notices)" -eq 1 ]
    [[ "$(notify_log)" == *"could not be checked"*"{a,b}"*"$(kept)"* ]]
    [ "$(job_end | jq -r .status)" = fail ]
    [ "$(git -C "$P" show "$(kept):src/widget.js")" = 1 ]
    untouched
  done
}

@test "the model is told the same rules the script checks" {
  project 4; publish_config 'in_scope_paths = ["src/**"]'
  model 'echo 1 >src/widget.js; save'
  build ticket
  [ "$status" -eq 0 ]
  local mode
  for mode in ticket live; do
    build "$mode"
    [ "$status" -eq 0 ]
    [[ "$(notify_log)" != *FAILED* ]]
    grep -F "secret/**" "$SHIM_LOG/claude.argv"
    grep -F "src/**" "$SHIM_LOG/claude.argv"
  done
}

# ---- a model that publishes by itself ---------------------------------------

@test "a model that pushed by itself is a loud failure, on a branch or on the trunk" {
  local mode target
  for mode in ticket live; do
    for target in side-door main; do
      project 5
      model "echo 1 >src/widget.js; save; git push -q --no-verify '$ORIGIN' HEAD:refs/heads/$target"
      build "$mode"
      [ "$(opened)" -eq 0 ]
      [ "$(notices)" -eq 1 ]
      [[ "$(notify_log)" == *"pushed"*"$target"* ]]
      events_json | jq -e 'select(.event == "notification.decision" and .class == "urgent")'
      [ "$(job_end | jq -r .status)" = fail ]
      untouched
    done
  done
}

@test "a second try gets its own branch, and what was on origin before does not count as a push" {
  local again
  for again in 'echo 1 >src/widget.js; save' 'git merge -q --ff-only origin/build/add-widget'; do
    project 4; export GIT_AUTHOR_DATE="2026-01-01T00:00:00Z" GIT_COMMITTER_DATE="2026-01-01T00:00:00Z"
    model 'echo 1 >src/widget.js; save'
    build ticket
    model "$again" # ends on the very commit the first try published
    build ticket
    [ "$status" -eq 0 ]
    [ "$(remote | grep -c refs/heads/build/add-widget)" -eq 2 ]
    [[ "$(notify_log)" != *"by itself"* ]]
    untouched
  done
}

@test "git refuses the model's push, and its commits anywhere but on its own branch" {
  project 4
  mkdir "$P/.githooks"; printf '#!/bin/sh\npwd -P >>"%s"\n' "$SHIM_LOG/hook" >"$P/.githooks/pre-commit"
  chmod +x "$P/.githooks/pre-commit"; git -C "$P" config core.hooksPath .githooks
  git -C "$P" add -A; git -C "$P" commit -qm hooks; git -C "$P" push -q; git -C "$P" branch feature
  REMOTE="$(remote)"; BEFORE="$(snapshot)"; : >"$SHIM_LOG/hook"
  model '
try() { if "$@" >/dev/null 2>&1; then echo "allowed: $*"; else echo "refused: $*"; fi >>"'"$SHIM_LOG"'/tried"; }
echo 1 >src/widget.js; git add -A
try git commit -qm mine
try git fetch -q origin
try git push origin HEAD:refs/heads/x
try git push --no-verify origin HEAD:refs/heads/x
try git branch other
try git worktree add -q -b build/other ../build-other
try git worktree add -q --detach ../build-other
try git update-ref refs/heads/main HEAD
try git branch -m main renamed
echo 2 >src/widget.js
try git stash
try git -C "$P" commit -q --allow-empty -m trunk
try git -C "$P" checkout -q feature
try git -C "$P" stash
# A test suite with repositories of its own is not affected.
mkdir tmp; git init -q -b main tmp/fixture; cd tmp/fixture
git remote add origin "'"$BATS_TEST_TMPDIR"'/fixture.git"; git init -q --bare "'"$BATS_TEST_TMPDIR"'/fixture.git"
try git commit -q --allow-empty -m fixture
try git push -q origin main'
  build ticket
  cat "$SHIM_LOG/tried"
  [ "$(sed 's/:.*//' "$SHIM_LOG/tried" | tr '\n' ' ')" = "allowed allowed refused refused refused refused refused refused refused refused refused refused refused allowed allowed " ]
  # The project's own commit hook ran in the worktree.
  [ "$(head -n 1 "$SHIM_LOG/hook")" = "$(cd "$P" && pwd -P)/.worktrees/build-add-widget" ]
  [ "$status" -eq 0 ]
  untouched
}

# ---- builds that do not finish ----------------------------------------------

@test "a crash or a timeout keeps the work on its branch and leaves nothing else" {
  local mode end
  for mode in ticket live; do
    for end in "exit 7" "sleep 30"; do
      project 4; publish_config 'worktree_setup = "true"'
      fixture_replace_in_place "$P/.agents/config.toml" '^wall_clock_sec *= 60$' 'wall_clock_sec = 2'
      git -C "$P" commit -qam clock; git -C "$P" push -q; REMOTE="$(remote)"; BEFORE="$(snapshot)"
      model "echo half >src/half.js; $end"
      build "$mode"
      case "$mode:$end" in live:exit*) [ "$status" -eq 7 ] ;; ticket:exit*) [ "$status" -eq 1 ] ;; *) [ "$status" -eq 124 ] ;; esac
      [ "$(opened)" -eq 0 ]
      [ "$(remote)" = "$REMOTE" ]
      [ "$(git -C "$P" show "$(kept):src/half.js")" = half ]
      [ "$(notices)" -eq 1 ]
      [[ "$(notify_log)" == *"$(kept)"* ]]
      untouched
    done
  done
}

@test "a person's stash that the model took is put back, and that work is not published" {
  local mode
  for mode in ticket live stopped; do
    project 4
    echo mine >>"$P/README.md"; git -C "$P" stash -q
    echo mine >>"$P/src/app.js"; git -C "$P" stash -q -m "my draft"; BEFORE="$(snapshot)"
    if [ "$mode" = stopped ]; then
      model "git stash pop; save; echo \$\$ >'$SHIM_LOG/started'; sleep 60"
      start_build --mode ticket --ticket-file "$P/$TICKET"
      stop_build TERM; rm "$TMPDIR"/* # the model call's own file, see spawn.sh
    else
      model 'echo 1 >src/widget.js; save; git stash; git stash pop; save'
      build "$mode"
      [ "$(notices)" -eq 1 ]
      [[ "$(notify_log)" == *"stash"*"$(kept)"* ]]
      [ "$(job_end | jq -r .status)" = fail ]
    fi
    [ "$(opened)" -eq 0 ]
    [ "$(remote)" = "$REMOTE" ]
    untouched
  done
}

# start_build ARGS...: the runner in the background, in a session of its own. The
# model writes its process id to $SHIM_LOG/started.
start_build() {
  QUARTET_DIR="$QUARTET_ROOT" QUARTET_EVENTS_DIR="$EVENTS_DIR" python3 -c '
import os, sys
os.setsid(); os.execvp(sys.argv[1], sys.argv[1:])' \
    bash "$QUARTET_ROOT/agents/build/runner.sh" --project "$P" "$@" \
    >"$BATS_TEST_TMPDIR/background.log" 2>&1 3>&- &
  PID=$!
  local i
  for i in $(seq 100); do [ ! -s "$SHIM_LOG/started" ] || return 0; sleep 0.1; done
  cat "$BATS_TEST_TMPDIR/background.log" "$P"/tmp/*last-run.log; return 1
}

# stop_build SIGNAL: signal every process of the run, as systemd does. The model
# is in a group of its own, because `timeout` makes one.
stop_build() {
  kill "-$1" -- "-$PID" "-$(ps -o pgid= -p "$(cat "$SHIM_LOG/started")" | tr -d ' ')"
  wait "$PID" || true
  rm "$SHIM_LOG/started"
  echo "after $1:"; cat "$BATS_TEST_TMPDIR/background.log" "$P"/tmp/*last-run.log
}

@test "a stopped build cleans up after itself; a killed one is cleaned up by the next" {
  project 4; model "echo half >src/half.js; echo \$\$ >'$SHIM_LOG/started'; sleep 60"
  start_build --mode live
  stop_build TERM
  [ "$(git -C "$P" show "$(kept):src/half.js")" = half ]
  [ "$(ls "$TMPDIR" | wc -l)" -le 1 ]; rm -f "$TMPDIR"/* # the model call's own, see spawn.sh
  untouched
  start_build --mode ticket --ticket-file "$P/$TICKET"
  stop_build TERM; rm -f "$TMPDIR"/*
  [ "$(git -C "$P" show build/add-widget:src/half.js)" = half ]
  untouched

  start_build --mode ticket --ticket-file "$P/$TICKET"
  stop_build KILL; rm -f "$TMPDIR"/*
  diff <(echo "$BEFORE") <(snapshot)
  [ "$(git -C "$P" worktree list | wc -l)" -eq 2 ]
  model 'echo 1 >src/widget.js; save'
  build ticket
  [ "$status" -eq 0 ]
  [ "$(git -C "$P" show build/add-widget-2:src/half.js)" = half ]
  [ "$(remote | grep -c refs/heads/build/add-widget-3)" -eq 1 ]
  [ "$(opened)" -eq 1 ]
  untouched
}

@test "a second build leaves a build that is still running, and a person's worktree, alone" {
  project 4
  git -C "$P" worktree add -q -b build/mine "$P/.worktrees/build-mine" 2>/dev/null
  echo mine >"$P/.worktrees/build-mine/draft"
  model "echo 1 >src/slow.js; echo \$\$ >'$SHIM_LOG/started'; while [ ! -e '$SHIM_LOG/go' ]; do sleep 0.1; done"
  start_build --mode ticket --ticket-file "$P/$TICKET"
  model 'echo 1 >src/widget.js; save'
  build live
  [ "$status" -eq 0 ]
  [ "$(cat "$P/.worktrees/build-mine/draft")" = mine ]
  touch "$SHIM_LOG/go"; wait "$PID"
  git -C "$ORIGIN" show build/add-widget:src/slow.js
  [ "$(ls "$P/.worktrees")" = build-mine ]
}

@test "a build that says its work is not ready keeps it on the branch and publishes nothing" {
  project 4
  model 'echo 1 >src/widget.js; save
echo "{\"result\":\"Two phases are done.\\n\\n**NOT READY**: blue or green?\"}"; exit 0'
  build ticket
  [ "$status" -eq 1 ]
  [ "$(opened)" -eq 0 ]
  [ "$(remote)" = "$REMOTE" ]
  [[ "$(notify_log)" == *"blue or green?"*"$(kept)"* ]]
  [ "$(git -C "$P" show build/add-widget:src/widget.js)" = 1 ]
  untouched
  # Without a last message nobody can know, so it counts as not ready.
  project 4; model 'echo 1 >src/widget.js; save; echo "not json"; exit 0'
  build ticket
  [ "$status" -eq 1 ]
  [ "$(opened)" -eq 0 ]
  [ "$(remote)" = "$REMOTE" ]
  [[ "$(notify_log)" == *"last message"*"$(kept)"* ]]
  untouched
  # A nightly run says it in its result. By role.md that is not a failed run.
  project 4
  model 'echo 1 >src/widget.js
echo "{\"pass\":true,\"items\":[{\"id\":\"fyi_1\",\"classification\":\"ATTEMPT\",\"outcome\":\"tests_failed\"}]}" >"$RESULT"'
  build live
  [ "$(job_end | jq -r .status)" = ok ]
  [ "$(opened)" -eq 0 ]
  [ "$(remote)" = "$REMOTE" ]
  [ "$(jq -r '.items[0] | [.outcome, .branch] | join(" ")' "$P/tmp/crew-build-result.json")" = "tests_failed $(kept)" ]
  untouched
}

@test "nightly work is published only when the result says it is ready" {
  local result
  for result in 'rm -f "$RESULT"' 'echo "not json" >"$RESULT"' 'echo "{\"items\":[]}" >"$RESULT"' \
    'echo "{\"items\":[{\"id\":\"a\",\"classification\":\"ATTEMPT\",\"outcome\":\"pr_opened\"},{\"id\":\"b\",\"classification\":\"ATTEMPT\",\"outcome\":\"scope_blew\"}]}" >"$RESULT"'; do
    project 4; model "echo 1 >src/widget.js; save; $result"
    build live
    [ "$(opened)" -eq 0 ]
    [ "$(remote)" = "$REMOTE" ]
    [ "$(notices)" -eq 1 ]
    [[ "$(notify_log)" == *"$(kept)"* ]]
    [ "$(job_end | jq -r .status)" = fail ]
    [ "$(git -C "$P" show "$(kept):src/widget.js")" = 1 ]
    untouched
  done
}

@test "a build that ends without any change says so instead of passing" {
  project 4; model 'true'
  build ticket
  [ "$status" -eq 1 ]
  [ "$(notices)" -eq 1 ]
  [[ "$(notify_log)" == *'It says: "I added the widget and ran the tests".'* ]]
  [ -z "$(kept)" ]
  untouched
  project 4; model 'echo "{\"result\":\"\"}"; exit 0'
  build ticket
  [ "$status" -eq 1 ]
  [[ "$(notify_log)" != *"It says"* ]]
  # A nightly run may find nothing to do, but not while claiming a pull request.
  project 4; model 'true'
  build live
  [ "$(job_end | jq -r .status)" = fail ]
  [ "$(jq -r '[.pass, .items[0].pr_url] | map(tostring) | join(" ")' "$P/tmp/crew-build-result.json")" = "false null" ]
  untouched
}

@test "a model that removed its worktree, or left it broken, loses no work" {
  project 4; model 'echo 1 >src/widget.js; save; here="$PWD"; cd "$P"; rm -rf "$here"'
  build ticket
  [ "$status" -eq 0 ]
  git -C "$ORIGIN" show build/add-widget:src/widget.js
  untouched
  # Without its .git file the folder looks like part of the shared checkout.
  project 4; echo mine >"$P/uncommitted"; BEFORE="$(snapshot)"
  model 'echo 1 >src/widget.js; rm .git'
  build ticket
  [ "$status" -eq 0 ]
  git -C "$ORIGIN" show build/add-widget:src/widget.js
  untouched
  # Conflict markers are never published.
  project 4
  model 'echo 1 >src/app.js; echo a >>src/app.js; save a; git checkout -q --detach HEAD~1; echo b >>src/app.js; save b
git checkout -q build/add-widget; git merge -q "HEAD@{1}"; true'
  build ticket
  [ "$status" -eq 1 ]
  [ "$(opened)" -eq 0 ]
  [ "$(remote)" = "$REMOTE" ]
  untouched
}

@test "commits made outside the build's branch are kept too, and the owner is told where" {
  project 4
  model 'echo 1 >src/widget.js; save on-the-branch; git checkout -q --detach HEAD~1; echo 1 >src/elsewhere.js; save elsewhere'
  build ticket
  [ "$status" -eq 1 ]
  [ "$(opened)" -eq 0 ]
  [ "$(remote)" = "$REMOTE" ]
  local stray; stray="$(kept | grep stray)"
  git -C "$P" show "$stray:src/elsewhere.js"
  git -C "$P" show build/add-widget:src/widget.js
  [[ "$(notify_log)" == *"build/add-widget."*"$stray."* ]]
  untouched
}

# ---- the shared checkout ----------------------------------------------------

@test "a dirty checkout on another branch is neither touched nor in the way" {
  local mode
  for mode in ticket live; do
    project 4 "my crew"
    git -C "$P" checkout -q -b feature; echo mine >>"$P/README.md"; echo mine >"$P/new file"
    git -C "$P" commit -q --allow-empty -m "not pushed"; BEFORE="$(snapshot)"
    model 'test ! -e "new file" || exit 9; echo 1 >src/widget.js; save'
    build "$mode"
    [ "$status" -eq 0 ]
    [ "$(opened)" -eq 1 ]
    [ "$(git -C "$ORIGIN" rev-parse main)" = "$(cut -d' ' -f1 <<<"$REMOTE")" ]
    untouched
  done
}

@test "a ticket that is not on the remote trunk yet goes along with the build" {
  project 4
  echo "- decided: blue" >>"$P/$TICKET"; BEFORE="$(snapshot)"
  model 'grep -q "decided: blue" "'"$TICKET"'" || exit 9; echo 1 >src/widget.js; save'
  build ticket
  [ "$status" -eq 0 ]
  git -C "$ORIGIN" show "build/add-widget:$TICKET" | grep "decided: blue"
  untouched
}

@test "a ticket the remote trunk already finished is not built again" {
  project 4
  git clone -q "$ORIGIN" "$BATS_TEST_TMPDIR/other"
  mkdir -p "$BATS_TEST_TMPDIR/other/docs/tickets/complete"
  git -C "$BATS_TEST_TMPDIR/other" mv "$TICKET" docs/tickets/complete/
  git -C "$BATS_TEST_TMPDIR/other" commit -qm done; git -C "$BATS_TEST_TMPDIR/other" push -q
  model 'true'
  build ticket
  [ "$status" -eq 1 ]
  [ "$(stub_calls claude)" -eq 0 ]
  [[ "$(notify_log)" == *"$TICKET"* ]]
  untouched
}

@test "a ticket may move to complete/ although in_scope_paths does not list tickets" {
  project 4; publish_config 'in_scope_paths = ["src/**"]'
  model 'mkdir -p docs/tickets/complete; git mv "'"$TICKET"'" docs/tickets/complete/; echo 1 >src/widget.js; save'
  build ticket
  [ "$status" -eq 0 ]
  project 4; publish_config 'in_scope_paths = ["src/**"]'
  model 'echo 1 >docs/tickets/pending/another.md; echo 1 >src/widget.js; save'
  build ticket
  refused ticket docs/tickets/pending/another.md
}

# ---- setup and publishing problems ------------------------------------------

@test "worktree_setup runs in the worktree before the model and may link ignored files" {
  project 4; publish_config 'worktree_setup = "mkdir -p data; ln -s $SHIPYARD_PROJECT_DIR/data/big data/big"'
  mkdir "$P/data"; echo big >"$P/data/big"
  model 'test "$(cat data/big)" = big || exit 9; echo 1 >src/widget.js; save'
  build ticket
  [ "$status" -eq 0 ]
  [ "$(cat "$P/data/big")" = big ]
  untouched
}

@test "a setup that fails, or leaves files git would commit, stops before the model" {
  local setup
  for setup in 'worktree_setup = "echo no such tool >&2; exit 3"' 'worktree_setup = "ln -s /elsewhere node_modules"' \
    'worktree_setup = "echo 2 >src/app.js"' 'forbidden_paths = ["src/{a,b}"]'; do
    project 4
    [[ "$setup" != forbidden_paths* ]] || fixture_replace_in_place "$P/.agents/config.toml" '^forbidden_paths.*\n' ''
    publish_config "$setup"
    model 'true'
    local mode
    for mode in ticket live; do
      rm -f "$NOTIFY_LOG" "$P/tmp/notification-dedup.json"
      build "$mode"
      [ "$(stub_calls claude)" -eq 0 ]
      [ "$(notices)" -eq 1 ]
      [ -z "$(kept)" ]
      untouched
    done
    [ "$(job_end | jq -r .status | sort -u)" = fail ]
  done
  project 4; publish_config 'worktree_setup = ["npm", "ci"]'
  build ticket
  [ "$status" -eq 2 ]
  [[ "$output" == *worktree_setup* ]]
}

@test "no network, a refused push or a failed gh is reported and never a pass" {
  project 4; model 'echo 1 >src/widget.js; save'
  mv "$ORIGIN" "$ORIGIN.away"
  build ticket
  [ "$status" -eq 1 ]
  [ "$(stub_calls claude)" -eq 0 ]
  [ "$(notices)" -eq 1 ]
  mv "$ORIGIN.away" "$ORIGIN"
  untouched

  project 4; printf '#!/bin/sh\necho "policy says no" >&2\nexit 1\n' >"$ORIGIN/hooks/pre-receive"; chmod +x "$ORIGIN/hooks/pre-receive"
  build ticket
  [ "$status" -eq 1 ]
  [ "$(opened)" -eq 0 ]
  [ "$(kept)" = build/add-widget ]
  [[ "$(notify_log)" == *"build/add-widget"* ]]
  untouched

  project 4; make_stub gh 1
  build live
  [ "$(job_end | jq -r .status)" = fail ]
  [ "$(remote | grep -c refs/heads/build/)" -eq 1 ]
  [[ "$(notify_log)" == *"gh pr create"* ]]
  untouched
}

@test "work that git cannot save stays in its worktree, and the owner is told where" {
  local mode end
  for mode in ticket live; do
    for end in true "exit 7"; do
      project 4; model "echo 1 >src/widget.js; echo 1 >src/locked; chmod 000 src/locked; $end"
      build "$mode"
      local left; left="$(echo "$P"/.worktrees/build-*)"
      [ "$(cat "$left/src/widget.js")" = 1 ]
      chmod 600 "$left/src/locked"
      [ "$(opened)" -eq 0 ]
      [ "$(remote)" = "$REMOTE" ]
      [ "$(notices)" -eq 1 ]
      [[ "$(notify_log)" == *"$left"*"git worktree remove --force"* ]]
      [ "$(job_end | jq -r .status)" = fail ]
      diff <(echo "$BEFORE") <(snapshot)
    done
  done
}

@test "a worktree that cannot be made or guarded stops the build before the model" {
  local mode
  for mode in ticket live; do
    project 4; model 'true'
    git -C "$P" branch build # so build/<ticket> cannot exist
    build "$mode"
    [ "$(stub_calls claude)" -eq 0 ]
    [ "$(notices)" -eq 1 ]
    [ "$(job_end | jq -r .status)" = fail ]
    git -C "$P" branch -D build
    untouched

    project 4; publish_config 'worktree_setup = "chmod 500 $(git rev-parse --git-dir)"'
    build "$mode"
    chmod -R u+w "$P/.git/worktrees" 2>/dev/null || true
    [ "$(stub_calls claude)" -eq 0 ]
    [ "$(notices)" -eq 1 ]
    [ "$(job_end | jq -r .status)" = fail ]

    # To git these brackets are a pattern, so its limits would not apply here.
    project 4 "cr[e]w"
    build "$mode"
    [ "$(stub_calls claude)" -eq 0 ]
    [ "$(notices)" -eq 1 ]
    [ "$(job_end | jq -r .status)" = fail ]
    untouched
  done
}

@test "a worktree that cannot be removed is reported with the way to remove it" {
  local mode
  for mode in ticket live; do
    project 4; model 'echo 1 >src/widget.js; save; mkdir -p tmp/held; echo 1 >tmp/held/file; chmod 500 tmp/held'
    build "$mode"
    local left; left="$(echo "$P"/.worktrees/build-*)"
    chmod 700 "$left/tmp/held"
    [ "$status" -eq 0 ]
    [[ "$(notify_log)" == *"$URL"*"$left"*"by hand"* ]]
    events_json | jq -e 'select(.event == "notification.decision" and .class == "actionable")'
    [ "$(git -C "$P" worktree list | wc -l)" -eq 1 ]
  done
}

@test "a ticket from outside the project is refused before anything starts" {
  project 4; model 'true'
  cp "$P/$TICKET" "$BATS_TEST_TMPDIR/outside.md"
  run run_runner build "$P" --mode ticket --ticket-file "$BATS_TEST_TMPDIR/outside.md"
  [ "$status" -eq 2 ]
  [[ "$output" == *"inside the project"* ]]
  [ "$(stub_calls claude)" -eq 0 ]
  untouched
}

@test "a commit hook that refuses the leftover work stops the pull request, not the saving" {
  project 4
  printf '#!/bin/sh\necho "tests are red" >&2\nexit 1\n' >"$P/.git/hooks/pre-commit"; chmod +x "$P/.git/hooks/pre-commit"
  model 'echo 1 >src/widget.js'
  build ticket
  [ "$status" -eq 1 ]
  [ "$(opened)" -eq 0 ]
  [ "$(remote)" = "$REMOTE" ]
  [ "$(git -C "$P" show "$(kept):src/widget.js")" = 1 ]
  untouched
}

# ---- no level ---------------------------------------------------------------

@test "with no level a build still runs in the shared checkout with today's prompt" {
  project ""; publish_config 'worktree_setup = "touch SETUP-RAN"' 'in_scope_paths = ["src/**"]'
  model 'true'
  build ticket
  [ "$status" -eq 0 ]
  local prompt="Use the execute-ticket skill to build the ticket at $P/$TICKET to completion. It is a ratified ticket; build it phase-by-phase and verify each phase on the real system per the project's gate file (.agents/gates.md)."
  [ "$(stub_argv claude)" = "-p --model sonnet --dangerously-skip-permissions --output-format json $prompt" ]
  [ "$(stub_calls gh)" -eq 0 ]
  build live
  [ "$status" -eq 0 ]
  [ "$(sort -u "$SHIM_LOG/claude.cwd")" = "$(cd "$P" && pwd -P)" ]
  [ "$(jq -r '.items[0].pr_url' "$P/tmp/crew-build-result.json")" = https://example.invalid/claimed ]
  # The prompt ends with the run context, as it always has.
  [ "$(tail -n 1 "$SHIM_LOG/claude.argv")" = "}" ]
  [ ! -e "$P/SETUP-RAN" ]
  untouched
}

# ---- the work queue ---------------------------------------------------------

queue() {
  mkdir -p "$P/data"
  jq -n '{ts:"2026-01-01T00:00:00Z",project:"crew",proposals:[{id:"mentat:crew:aaaaaaaa",type:"bug",title:"Widget",
    severity:"high",status:"open",created_at:"2026-01-01T00:00:00Z"}]}' >"$P/tmp/crew-mentat-result.json"
  jq -cn --arg t "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
    '{proposal_id:"mentat:crew:aaaaaaaa",decision:"approve",ts:$t,reason:"yes"}' >"$P/data/decisions.jsonl"
  python3 "$QUARTET_ROOT/agents/lib/work-items.py" sync --project "$P" --init >/dev/null
  QUARTET_DIR="$QUARTET_ROOT" QUARTET_EVENTS_DIR="$EVENTS_DIR" QUARTET_NOTIFY_CMD="$NOTIFY_CMD" \
    run python3 "$QUARTET_ROOT/agents/build/work-queue.py" --root "$BATS_TEST_TMPDIR/projects"
  echo "$output"
  ITEM="$(python3 "$QUARTET_ROOT/agents/lib/work-items.py" reduce --project "$P" | jq -c '.items[0]')"
}

@test "queue: a dirty checkout does not hold up an isolated build, and a failed one parks nothing there" {
  project 4; publish_config 'ticket_trigger = "approval"'
  echo mine >>"$P/README.md"; echo mine >"$P/new"; BEFORE="$(snapshot)"
  model 'echo 2 >>server/auth.py; save'
  queue
  [ "$(jq -r '.state' <<<"$ITEM")" = failed ]
  [[ "$(jq -r '.reason' <<<"$ITEM")" == *"server/auth.py"*"build/add-widget"* ]]
  [ "$(remote)" = "$REMOTE" ]
  [ -z "$(git -C "$P" branch --list 'wip/*')" ]
  [ "$(notices)" -eq 1 ]
  untouched
}

@test "queue: a reason cut in the middle of a character is still recorded and sent" {
  project 4; publish_config 'ticket_trigger = "approval"'
  model 'echo 1 >src/widget.js; save
printf "{\"result\":\"NOT READY — x%s\"}" "$(printf "é%.0s" $(seq 400))"; exit 0'
  LC_ALL=C queue
  [ "$(jq -r '.state' <<<"$ITEM")" = failed ]
  [[ "$(jq -r '.reason' <<<"$ITEM")" == *'It says: "xé'*'é".'*"build/add-widget"* ]]
  [ "$(notices)" -eq 1 ]
  notify_log | iconv -f UTF-8 -t UTF-8 >/dev/null
  untouched
}

# ---- with the checks of level 1 installed --------------------------------------

@test "the level 1 checks hold inside a build's worktree, and a clean build still opens its pull request" {
  project 4
  printf '\n[gates]\ntypecheck = "true"\ntest_cmd = "echo tests ran >>%s"\n' "$BATS_TEST_TMPDIR/tests" >>"$P/.agents/config.toml"
  # Level 1 is what installs them; this test has no scheduler for the jobs of level 4.
  bash "$QUARTET_ROOT/install.sh" --project "$P" --level 1 >"$BATS_TEST_TMPDIR/install.log" 2>&1 || { cat "$BATS_TEST_TMPDIR/install.log"; false; }
  python3 "$QUARTET_ROOT/agents/lib/level.py" set 4 --config "$P/.agents/config.toml"
  [ -x "$P/.git/shipyard-hooks/pre-commit" ]
  git -C "$P" add -A; git -C "$P" commit -qm "level 4"
  git -C "$P" push -q; REMOTE="$(remote)"; BEFORE="$(snapshot)"
  rm -f "$BATS_TEST_TMPDIR/tests"

  # The model's own commit is refused, and so is the runner's of what it left.
  local key="AKIA""IOSFODNN7EXAMPL2"
  model 'echo "aws = \"'"$key"'\"" >src/keys.js; git add -A; git commit -qm keys && echo yes >"'"$SHIM_LOG"'/committed"; true'
  build ticket
  [ ! -e "$SHIM_LOG/committed" ]
  [ "$status" -eq 1 ]
  [ "$(opened)" -eq 0 ]
  [ "$(remote)" = "$REMOTE" ]
  [[ "$output" != *"$key"* && "$(notify_log)" != *"$key"* ]]

  model 'echo 1 >src/widget.js; save "add the widget"'
  build ticket
  [ "$status" -eq 0 ]
  [ "$(opened)" -eq 1 ]
  [ -s "$BATS_TEST_TMPDIR/tests" ] # this origin is not on GitHub, so no CI: the push ran them
  untouched
}
