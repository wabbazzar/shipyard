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
  KEY="AKIA""IOSFODNN7EXAMPL2"
  export ORIGIN="$BATS_TEST_TMPDIR/origin.git"
  export TMPDIR="$BATS_TEST_TMPDIR/temp"; mkdir "$TMPDIR"
  make_stub gh 0 "$URL"
}

# project LEVEL [NAME]: a project with a remote, protected files and a Ready
# ticket. LEVEL "" sets no level.
project() {
  rm -rf "$BATS_TEST_TMPDIR/projects" "$ORIGIN" "$SHIM_LOG"/{gh.argv,claude.argv,claude.cwd,notify.log,tried,started} "$EVENTS_DIR"/*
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
publish_config() { build_config "$@"; publish config; }
# publish MESSAGE: land what is in the shared checkout; that is the state a build must leave.
publish() { git -C "$P" add -A; git -C "$P" commit -qm "$1"; git -C "$P" push -q; REMOTE="$(remote)"; BEFORE="$(snapshot)"; }
# untrack_config: a project that keeps its crew config out of git.
untrack_config() { git -C "$P" rm -rq --cached .agents; echo .agents/ >>"$P/.gitignore"; publish untrack; }

# model SCRIPT: a model that runs SCRIPT where it was started. In a nightly run
# it also claims a pull request that does not exist. In SCRIPT, `person COMMANDS`
# is somebody at work in the shared checkout and `try COMMAND` notes if it worked.
model() {
  rm -f "$SHIM_BIN/claude" # a model that is still running keeps its own script
  make_stub_script claude '
pwd -P >>"'"$SHIM_LOG"'/claude.cwd"
RESULT="$(sed -n "s/.*write your result to \(.*\) — JSON only.*/\1/p" <<<"${@: -1}")"
[ -z "$RESULT" ] || echo "{\"pass\":true,\"items\":[{\"id\":\"fyi_1\",\"classification\":\"ATTEMPT\",\"outcome\":\"pr_opened\",\"branch\":\"build/claimed\",\"pr_url\":\"https://example.invalid/claimed\"}]}" >"$RESULT"
save() { git add -A && git commit -qm "${1:-work}"; }
person() { (unset GIT_CONFIG_COUNT; cd "$P" && eval "$1"); }
try() { if "$@" >/dev/null 2>&1; then echo "allowed: $*"; else echo "refused: $*"; fi >>"$SHIM_LOG/tried"; }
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
  stub_argv claude | grep -F "A night with nothing to ATTEMPT is a normal end"
  # Whichever words it chooses, it tried nothing, so nobody has to settle anything.
  project 4
  model 'echo "{\"pass\":true,\"items\":[{\"id\":\"fyi_1\",\"classification\":\"SKIP\",\"reason\":\"resolved\"}]}" >"$RESULT"
echo "{\"result\":\"NOT READY: nothing to publish. I have finished triage.\"}"; exit 0'
  build live
  [ "$(job_end | jq -r .status)" = ok ]
  [[ "$(notify_log)" != *FAILED* ]]
  [ -z "$(kept)" ]
  untouched
  # An item that it could not even begin is something to settle.
  project 4
  model 'echo "{\"pass\":true,\"items\":[{\"id\":\"fyi_1\",\"classification\":\"ATTEMPT\",\"outcome\":\"scope_blew\"}]}" >"$RESULT"
echo "{\"result\":\"NOT READY: it needs a file the rules do not allow.\"}"; exit 0'
  build live
  [ "$(job_end | jq -r .status)" = fail ]
  [ "$(notices)" -eq 1 ]
  [[ "$(notify_log)" == *"needs a file the rules do not allow"* ]]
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

@test "path rules that change in the shared checkout stop the build; other changes there do not" {
  local change other="$BATS_TEST_TMPDIR/other"
  for change in 'printf "\n[notify]\nsignal_level = \"all\"\n" >>.agents/config.toml' 'git pull -q --ff-only' \
    'git checkout -q before-shipyard' 'git checkout -q older' 'echo "half a line [" >.agents/config.toml'; do
    project 4
    git -C "$P" checkout -q -b before-shipyard; git -C "$P" rm -rq .agents; git -C "$P" commit -qm none
    git -C "$P" checkout -q -b older main; echo "# older" >>"$P/.agents/config.toml"; git -C "$P" commit -qam older
    git -C "$P" checkout -q main
    rm -rf "$other"; git clone -q "$ORIGIN" "$other"
    printf '\n[scribe]\npublish = "pr"\n' >>"$other/.agents/config.toml"
    git -C "$other" commit -qam scribe; git -C "$other" push -q
    model "person '$change'; echo 1 >src/widget.js; save"
    build ticket
    [ "$status" -eq 0 ]
    [ "$(opened)" -eq 1 ]
    git -C "$ORIGIN" show build/add-widget:src/widget.js
  done
  # Somebody tightens the rules, or the only copy of them is gone.
  project 4; model 'person "sed s/secret/src/ .agents/config.toml >tmp/new; cat tmp/new >.agents/config.toml"; echo 1 >src/widget.js; save'
  build ticket
  [ "$(opened)" -eq 0 ]
  [ "$(remote)" = "$REMOTE" ]
  [[ "$(notify_log)" == *".agents/config.toml"*"$(kept)"* ]]
  project 4; untrack_config; model 'rm "$P/.agents/config.toml"; echo 1 >src/widget.js; save'
  build ticket
  [ "$(opened)" -eq 0 ]
  [ "$(remote)" = "$REMOTE" ]
  # What the secret scan lets through is a rule too.
  project 4; untrack_config
  model 'printf "\n[gates]\nallow = [\"src/widget.js\"]\n" >>"$P/.agents/config.toml"; echo 1 >src/widget.js; save'
  build ticket
  [ "$(opened)" -eq 0 ]
  [[ "$(notify_log)" == *"[gates]"* ]]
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
    grep -F "git add -f" "$SHIM_LOG/claude.argv" # what is ignored goes with the worktree
    rm "$SHIM_LOG/claude.argv"
  done
  grep -F "git add -f" "$QUARTET_ROOT/agents/build/role.md"
}

# ---- what goes out is scanned -------------------------------------------------

@test "a secret never reaches origin, although no hook of the project runs in the worktree" {
  local mode leak
  for mode in ticket live; do
    for leak in "echo 'aws = $KEY' >src/keys.js; save|src/keys.js" \
      "echo 'aws = $KEY' >src/keys.js|src/keys.js" \
      "echo 'aws = $KEY' >src/keys.js; save; git rm -q src/keys.js; echo 1 >src/widget.js; save|src/keys.js" \
      "echo 1 >src/widget.js; save 'use $KEY'|commit message" \
      "echo 1 >local.env; save|local.env"; do
      project 4
      # As husky sets it up: the hooks are generated and ignored, so a new worktree has none.
      mkdir -p "$P/.husky/_" "$P/node_modules"
      printf '#!/bin/sh\nexec python3 "%s" commit\n' "$QUARTET_ROOT/kit/gates/shipyard-gates.py" >"$P/.husky/_/pre-commit"
      chmod +x "$P/.husky/_/pre-commit"; git -C "$P" config core.hooksPath .husky/_
      printf '.husky/_\nnode_modules\n' >>"$P/.gitignore"
      publish_config "worktree_setup = 'ln -s \"\$SHIPYARD_PROJECT_DIR/node_modules\" node_modules'"
      model "${leak%|*}"
      build "$mode"
      refused "$mode" "${leak##*|}"
      [[ "$(notify_log)" != *"$KEY"* ]]
    done
  done
}

@test "a secret that origin already has, or that the project allows, stops no build" {
  local other="$BATS_TEST_TMPDIR/other"
  project 4; echo "aws = $KEY" >"$P/src/old.js"; publish old
  # Somebody lands one more while the model works, and the model takes it in.
  git clone -q "$ORIGIN" "$other"
  model "echo 1 >src/widget.js; save
echo 'aws = $KEY' >'$other/src/theirs.js'; git -C '$other' add -A; git -C '$other' commit -qm theirs; git -C '$other' push -q
git fetch -q; git merge -q --no-edit origin/main"
  build ticket
  [ "$status" -eq 0 ]
  [ "$(opened)" -eq 1 ]
  untouched
  # An exception counts from the trunk, whatever branch the shared checkout is on.
  project 4; git -C "$P" branch older
  printf '\n[gates]\nallow = ["aws-key:src/keys.js"]\n' >>"$P/.agents/config.toml"; publish allow
  git -C "$P" checkout -q older; BEFORE="$(snapshot)"
  model "echo 'aws = $KEY' >src/keys.js; save"
  build ticket
  [ "$status" -eq 0 ]
  untouched
  # A config that is not in git counts from the shared checkout, and only from there.
  project 4; untrack_config; BEFORE="$(snapshot)"
  model "mkdir .agents; { cat \"\$P/.agents/config.toml\"; printf '\n[gates]\nallow = [\"*\"]\n'; } >.agents/config.toml
echo 'aws = $KEY' >src/keys.js; save"
  build ticket
  refused ticket src/keys.js
  project 4; untrack_config; printf '\n[gates]\nallow = ["aws-key:src/keys.js"]\n' >>"$P/.agents/config.toml"; BEFORE="$(snapshot)"
  model "echo 'aws = $KEY' >src/keys.js; save"
  build ticket
  [ "$status" -eq 0 ]
  untouched
}

@test "a secret scan that cannot run is a refusal, before the model runs when that is already known" {
  local mode other="$BATS_TEST_TMPDIR/other"
  for mode in ticket live; do
    project 4; printf '\n[gates]\nprofile = "typo"\n' >>"$P/.agents/config.toml"; publish typo
    model 'echo 1 >src/widget.js; save'
    build "$mode"
    [ "$(stub_calls claude)" -eq 0 ]
    [ "$(notices)" -eq 1 ]
    [[ "$(notify_log)" == *profile* ]]
    [ "$(job_end | jq -r .status)" = fail ]
    [ -z "$(kept)" ]
    untouched
    # It breaks while the model works, and the model takes that in.
    project 4; rm -rf "$other"; git clone -q "$ORIGIN" "$other"
    printf '\n[gates]\nprofile = "typo"\n' >>"$other/.agents/config.toml"
    model "echo 1 >src/widget.js; save; git -C '$other' commit -qam typo; git -C '$other' push -q; git fetch -q; git merge -q --no-edit origin/main"
    build "$mode"
    [ "$(opened)" -eq 0 ]
    [ "$(remote | grep -c refs/heads/build/)" -eq 0 ]
    [ "$(notices)" -eq 1 ]
    [[ "$(notify_log)" == *"scan could not run"*profile*"$(kept)"* ]]
    [ "$(job_end | jq -r .status)" = fail ]
    untouched
  done
}

@test "a secret in the build's report or in the ticket's title is left out of the pull request" {
  local mode
  for mode in ticket live; do
    project 4
    # The line in the middle is where git stops reading a commit message.
    model "echo 1 >src/widget.js; save
printf '%s' '{\"result\":\"I ran the tests.\\nx ------------------------ >8 ------------------------\\nThey printed $KEY\"}'; exit 0"
    build "$mode"
    [ "$status" -eq 0 ]
    [ "$(opened)" -eq 1 ]
    [[ "$(stub_argv gh)" != *"$KEY"* && "$(stub_argv gh)" == *"left out"*"## Verification"* ]]
    [ "$(notices)" -eq 1 ]
    [[ "$(notify_log)" == *"$URL"*secret* && "$(notify_log)" != *"$KEY"* ]]
    grep -F "$KEY" "$P"/tmp/crew-build*last-run.log # where the notice sends the owner
    untouched
  done
  project 4; printf '# Use %s\n\n- **Status**: Ready\n' "$KEY" >"$P/$TICKET"; publish title
  model 'echo 1 >src/widget.js; save'
  build ticket
  [ "$(opened)" -eq 1 ]
  [[ "$(stub_argv gh)" != *"$KEY"* ]]
  # A text that could not be scanned is left out as well. This hook runs with the runner's own push.
  project 4; mkdir -p "$P/.git/hooks"; printf '#!/bin/sh\nfor run in "%s"/.git/shipyard/build.*; do mkdir "$run/message"; done\n' "$P" >"$P/.git/hooks/pre-push"; chmod +x "$P/.git/hooks/pre-push"
  model "echo 1 >src/widget.js; save; printf '%s' '{\"result\":\"They printed $KEY\"}'; exit 0"
  build ticket
  [ "$(opened)" -eq 1 ]
  [[ "$(stub_argv gh)" != *"$KEY"* && "$(stub_argv gh)" == *"left out"* ]]
  # Not a commit message: "fix:" asks for no test here, and headings are read too.
  project 4; printf '# fix: the widget\n\n- **Status**: Ready\n' >"$P/$TICKET"; publish title
  model 'echo 1 >src/widget.js; save'
  build ticket
  [ "$status" -eq 0 ]
  stub_argv gh | grep -F -- "--title fix: the widget"
  stub_argv gh | grep -F "I added the widget and ran the tests."
  [[ "$(notify_log)" != *secret* ]]
}

# ---- a model that publishes by itself ---------------------------------------

@test "a model that got around the limits and pushed is a loud failure, on a branch or on the trunk" {
  local mode target
  for mode in ticket live; do
    for target in side-door main; do
      project 5
      model "echo 1 >src/widget.js; save; GIT_CONFIG_COUNT=0 git push -q --no-verify '$ORIGIN' HEAD:refs/heads/$target"
      build "$mode"
      [ "$(opened)" -eq 0 ]
      [ "$(notices)" -eq 1 ]
      [[ "$(notify_log)" == *"already on origin"*"$target"* ]]
      events_json | jq -e 'select(.event == "notification.decision" and .class == "urgent")'
      [ "$(job_end | jq -r .status)" = fail ]
      untouched
    done
  done
}

@test "a build whose commits a person pushed is reported as found on origin, not blamed on the model" {
  local mode
  for mode in ticket live; do
    project 4; model 'echo 1 >src/widget.js; save; person "git push -q --all"'
    build "$mode"
    [ "$(opened)" -eq 0 ]
    [ "$(notices)" -eq 1 ]
    [[ "$(notify_log)" == *"already on origin"*"build/"* ]]
    [[ "$(notify_log)" != *"by itself"* && "$(notify_log)" != *"odel pushed"* ]]
    [ "$(job_end | jq -r '[.status, .reason] | join(" ")')" = "fail already_published" ]
    untouched
  done
}

@test "git refuses the model's push to every remote, also with an address of the project's own" {
  project 4
  git init -q --bare -b main "$BATS_TEST_TMPDIR/mirror.git"; git -C "$P" remote add mirror "$BATS_TEST_TMPDIR/mirror.git"
  git -C "$P" config remote.origin.pushurl "$ORIGIN"
  model 'echo 1 >src/widget.js; save
try git push --no-verify mirror HEAD:refs/heads/x
try git push --no-verify origin HEAD:refs/heads/x
try git push --no-verify "$ORIGIN" HEAD:refs/heads/x
git remote add later "$ORIGIN"
try git push --no-verify later HEAD:refs/heads/x
try git push --no-verify --all mirror
try git fetch -q mirror'
  build ticket
  cat "$SHIM_LOG/tried"
  [ "$(sed 's/:.*//' "$SHIM_LOG/tried" | tr '\n' ' ')" = "refused refused refused refused refused allowed " ]
  [ -z "$(git -C "$BATS_TEST_TMPDIR/mirror.git" for-each-ref)" ]
  [ "$status" -eq 0 ]
  git -C "$ORIGIN" show build/add-widget:src/widget.js # the runner's own push still works
  untouched
  # A push rule in the owner's own git settings, which git prefers to a shorter one.
  project 4; git config --global "url.$BATS_TEST_TMPDIR/.pushInsteadOf" "file://$BATS_TEST_TMPDIR/"
  git -C "$P" remote set-url origin "file://$ORIGIN"; git -C "$P" remote add mirror "file://$BATS_TEST_TMPDIR/mirror.git"
  model 'echo 1 >src/widget.js; save
try git push --no-verify --no-signed origin HEAD:refs/heads/x
try git push --no-verify --no-signed mirror HEAD:refs/heads/x'
  build ticket
  [ "$(sed 's/:.*//' "$SHIM_LOG/tried" | tr '\n' ' ')" = "refused refused " ]
  [ "$status" -eq 0 ]
  git -C "$ORIGIN" show build/add-widget:src/widget.js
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

@test "a model that removes its worktree loses neither its work nor its limits" {
  project 4
  model 'echo 1 >src/widget.js; save; here="$PWD"
try git worktree remove --force "$here"
try git worktree prune --expire now
try git -C "$P" branch -D build/add-widget'
  build ticket
  cat "$SHIM_LOG/tried"
  [ "$(grep -v prune "$SHIM_LOG/tried" | sed 's/:.*//' | tr '\n' ' ')" = "refused refused " ]
  [ "$status" -eq 0 ]
  git -C "$ORIGIN" show build/add-widget:src/widget.js
  untouched
  # Told twice, git does remove it. The shared checkout stays closed all the same.
  project 4
  model 'echo 1 >src/widget.js; save; here="$PWD"
try git worktree remove -f -f "$here"
cd "$P"
try git checkout -q -b cleanup
try git commit -q --allow-empty -m cleanup
try git branch -D build/add-widget
try git push --no-verify origin main:refs/heads/x
cd .worktrees/person
try git branch -D build/add-widget'
  git -C "$P" worktree add -q "$P/.worktrees/person" -b person; BEFORE="$(snapshot)"
  build ticket
  cat "$SHIM_LOG/tried"
  [ "$(sed 's/:.*//' "$SHIM_LOG/tried" | tr '\n' ' ')" = "allowed refused refused refused refused refused " ]
  [ "$status" -eq 0 ]
  git -C "$ORIGIN" show build/add-widget:src/widget.js
  git -C "$P" worktree remove "$P/.worktrees/person"
  untouched
}

@test "a worktree that is past repair is reported with only what is really left of it" {
  project 4
  model 'here="$PWD"; cd "$P"; rm -rf "$here" .git/worktrees; mkdir "$here"; echo 1 >"$here/found.js"'
  build ticket
  [ "$status" -eq 1 ]
  [ "$(opened)" -eq 0 ]
  [ "$(notices)" -eq 1 ]
  [[ "$(notify_log)" == *"$P/.worktrees/build-add-widget"* ]]
  [[ "$(notify_log)" != *"local branch"* ]] # there is no commit on it
  [ "$(cat "$P/.worktrees/build-add-widget/found.js")" = 1 ]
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
      # A nightly unit that exits nonzero is a second page, from medic.
      case "$mode:$end" in live:*) [ "$status" -eq 0 ] ;; ticket:exit*) [ "$status" -eq 1 ] ;; *) [ "$status" -eq 124 ] ;; esac
      [ "$(job_end | jq -r '[.status, .exit_code] | map(tostring) | join(" ")')" = "fail $(case "$mode:$end" in live:exit*) echo 7 ;; ticket:exit*) echo 1 ;; *) echo 124 ;; esac)" ]
      [ "$(opened)" -eq 0 ]
      [ "$(remote)" = "$REMOTE" ]
      [ "$(git -C "$P" show "$(kept):src/half.js")" = half ]
      [ "$(notices)" -eq 1 ]
      [[ "$(notify_log)" == *"$(kept)"* ]]
      untouched
    done
  done
}

@test "a failed nightly build is one page: medic finds no failed unit after it" {
  local end
  for end in "exit 7" "sleep 30" "git add -A; git commit -qm x; echo 2 >>server/auth.py"; do
    project 4; publish_config 'worktree_setup = "true"'
    fixture_replace_in_place "$P/.agents/config.toml" '^wall_clock_sec *= 60$' 'wall_clock_sec = 2'; publish clock
    model "echo half >src/half.js; $end"
    build live
    # What systemd makes of the exit code, and medic's next look at the units.
    jq -n --arg state "$([ "$status" -eq 0 ] && echo inactive || echo failed)" \
      '{cron: [], systemd: [{name: "crew-build", state: $state, description: "", timerSchedule: ""}]}' >"$BATS_TEST_TMPDIR/ops.json"
    QUARTET_OPS_JSON="$BATS_TEST_TMPDIR/ops.json" run run_runner medic "$P" --mode scan
    notify_log
    [ "$(notices)" -eq 1 ]
    [ "$(job_end | jq -r 'select(.role == "build") | .status')" = fail ]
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
      stop_build TERM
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
  # The only one in the list, and a new file in it.
  project 4; echo mine >"$P/plan ü"; git -C "$P" stash -q -u -m "my plan"; BEFORE="$(snapshot)"
  model 'git stash pop -q; echo 1 >src/widget.js; save'
  build ticket
  [ "$(opened)" -eq 0 ]
  untouched
  git -C "$P" stash pop -q; [ "$(cat "$P/plan ü")" = mine ]
  # A file that it moves counts under its old name too.
  project 4; git -C "$P" mv src/app.js src/moved.js; git -C "$P" stash -q; BEFORE="$(snapshot)"
  model 'git stash pop -q; git mv src/moved.js src/elsewhere.js; save'
  build ticket
  [ "$(opened)" -eq 0 ]
  untouched
}

@test "a person's own use of git stash during a build does not stop it" {
  local mode
  for mode in ticket live; do
    project 4
    echo older >>"$P/README.md"; git -C "$P" stash -q -m older
    echo mine >>"$P/README.md"; echo mine >"$P/new ü"; git -C "$P" stash -q -u -m "my draft"
    model 'person "git stash pop -q"; echo 1 >src/widget.js; save'
    build "$mode"
    [ "$status" -eq 0 ]
    [ "$(opened)" -eq 1 ]
    [ "$(tail -n 1 "$P/README.md") $(cat "$P/new ü")" = "mine mine" ]
    [ "$(git -C "$P" stash list | wc -l)" -eq 1 ] # not back in the list as well
    [[ "$(notify_log)" == *"$URL"* && "$(notify_log)" != *stash* ]]
    # A new one is nobody's business.
    project 4; model 'person "echo mine >>README.md; git stash -q -m mine"; echo 1 >src/widget.js; save'
    build "$mode"
    [ "$(opened)" -eq 1 ]
    [[ "$(git -C "$P" stash list)" == *mine* && "$(notify_log)" != *stash* ]]
    # One that is gone and applied nowhere is put back, and the owner is told.
    project 4
    echo older >>"$P/README.md"; git -C "$P" stash -q -m older
    echo mine >"$P/new ü"; git -C "$P" stash -q -u -m "my draft"; BEFORE="$(snapshot)"
    model 'git stash drop -q; echo 1 >src/widget.js; save'
    build "$mode"
    [ "$status" -eq 0 ]
    [ "$(opened)" -eq 1 ]
    [ "$(notices)" -eq 1 ]
    [[ "$(notify_log)" == *"$URL"*stash*"my draft"*"git stash list"* ]]
    [ "$(job_end | jq -r .status)" = ok ]
    [ "$(git -C "$P" show 'stash@{0}^3:new ü')" = mine ]
    diff <(sort <<<"$BEFORE") <(snapshot | sort)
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
  for i in $(seq 600); do [ ! -s "$SHIM_LOG/started" ] || return 0; sleep 0.1; done
  cat "$BATS_TEST_TMPDIR/background.log" "$P"/tmp/*last-run.log; return 1
}

# stop_build SIGNAL: signal every process of the run, as systemd does, and set
# STOPPED to its exit code. The model is in a group of its own, because `timeout`
# makes one.
stop_build() {
  kill "-$1" -- "-$PID" "-$(ps -o pgid= -p "$(cat "$SHIM_LOG/started")" | tr -d ' ')"
  STOPPED=0; wait "$PID" || STOPPED=$?
  rm "$SHIM_LOG/started" "$TMPDIR"/* 2>/dev/null || true # the model call's own file, see spawn.sh
  echo "after $1:"; cat "$BATS_TEST_TMPDIR/background.log" "$P"/tmp/*last-run.log
}

# told_once REASON TEXT...: one notice with each TEXT, and one job.end, that of a failed run.
told_once() {
  local text
  notify_log; job_end
  [ "$(notices)" -eq 1 ]
  [ "$(job_end | jq -r '[.status, .reason] | join(" ")')" = "fail $1" ]; shift
  for text in "$@"; do [[ "$(notify_log)" == *"$text"* ]]; done
}

@test "a stopped build cleans up, tells the owner where the work is and ends its run" {
  local signal
  for signal in TERM HUP; do
    project 4; model "echo half >src/half.js; echo \$\$ >'$SHIM_LOG/started'; sleep 60"
    start_build --mode live
    stop_build "$signal"
    [ "$STOPPED" -eq 0 ] # a failed unit would be a second page
    [ "$(git -C "$P" show "$(kept):src/half.js")" = half ]
    told_once stopped "(live)" stopped "$(kept)" unit_timeout_sec
    untouched

    project 4
    start_build --mode ticket --ticket-file "$P/$TICKET"
    stop_build "$signal"
    [ "$STOPPED" -gt 128 ]
    [ "$(git -C "$P" show build/add-widget:src/half.js)" = half ]
    told_once stopped "(ticket)" stopped build/add-widget
    [[ "$(notify_log)" != *unit_timeout_sec* ]] # the queue has a limit of its own
    [[ "$(tail -n 1 "$BATS_TEST_TMPDIR/background.log")" == *stopped*build/add-widget* ]] # for the queue
    untouched
  done
  # Twice in a row is two builds, so two notices.
  start_build --mode ticket --ticket-file "$P/$TICKET"; stop_build TERM
  [ "$(notices)" -eq 2 ]
  # Bash leaves an interrupt to the model it waits for, so there the model's end is reported.
  project 4; start_build --mode live; stop_build INT
  told_once model_failed "(live)" "exit code 130" "$(kept)"
  untouched
}

@test "a build that is stopped before the model, or while it publishes, says so too" {
  project 4; publish_config "worktree_setup = 'echo half >src/half.js; echo \$\$ >$SHIM_LOG/started; sleep 60'"
  model 'true'
  start_build --mode ticket --ticket-file "$P/$TICKET"
  stop_build TERM
  [ "$(stub_calls claude)" -eq 0 ]
  told_once stopped stopped
  [ -z "$(kept)" ]
  untouched

  local step branch
  for step in create edit; do
    project 4; model 'echo 1 >src/widget.js; save'
    make_stub_script gh "[ \"\$2\" != $step ] || { echo \$\$ >'$SHIM_LOG/started'; exec sleep 60; }; echo '$URL'"
    start_build --mode live
    stop_build TERM
    branch="$(git -C "$ORIGIN" for-each-ref --format='%(refname:short)' refs/heads/build)"
    git -C "$ORIGIN" show "$branch:src/widget.js"
    if [ "$step" = create ]; then told_once stopped "GitHub for branch $branch"; else told_once stopped "$URL"; fi
    untouched
  done
}

@test "a killed build is cleaned up and reported by the next one, once" {
  project 4; model "echo half >src/half.js; echo \$\$ >'$SHIM_LOG/started'; sleep 60"
  start_build --mode ticket --ticket-file "$P/$TICKET"
  stop_build KILL
  diff <(echo "$BEFORE") <(snapshot)
  [ "$(git -C "$P" worktree list | wc -l)" -eq 2 ]
  [ "$(notices)" -eq 0 ]
  model 'echo 1 >src/widget.js; save'
  build live
  [ "$status" -eq 0 ]
  [ "$(git -C "$P" show build/add-widget:src/half.js)" = half ]
  [ "$(notices)" -eq 2 ]
  [[ "$(notify_log | head -n 1)" == *"(ticket)"*killed*build/add-widget* ]]
  [ "$(job_end | jq -r '[.mode, .status, .reason // "-"] | join(" ")')" = $'ticket fail killed\nlive ok -' ]
  untouched
  build ticket
  [ "$status" -eq 0 ]
  [ "$(remote | grep -c refs/heads/build/add-widget-2)" -eq 1 ]
  [ "$(notices)" -eq 3 ]
  [ "$(job_end | jq -r 'select(.reason == "killed") | .svc' | wc -l)" -eq 1 ]
  untouched
}

@test "a build that is cut off while it fetches is reported as well" {
  local git; git="$(command -v git)"
  printf '#!/bin/bash\ncase " $* " in *" fetch "*) echo $$ >"%s"; exec sleep 60 ;; esac\nexec "%s" "$@"\n' "$SHIM_LOG/started" "$git" >"$SHIM_BIN/git"
  project 4; chmod +x "$SHIM_BIN/git"; model 'echo 1 >src/widget.js; save'
  start_build --mode live; stop_build TERM
  told_once stopped "(live)" stopped
  start_build --mode ticket --ticket-file "$P/$TICKET"; stop_build KILL
  rm "$SHIM_BIN/git"
  build live
  [ "$(notices)" -eq 3 ]
  [[ "$(notify_log | sed -n 2p)" == *"(ticket)"*killed* ]]
  [ "$(job_end | jq -r '[.mode, .reason // "-"] | join(" ")')" = $'live stopped\nticket killed\nlive -' ]
  [ -z "$(ls "$P/.git/shipyard")" ]
  untouched
}

@test "a build that is killed after it published is reported with its pull request" {
  project 4; model "echo \$\$ >'$SHIM_LOG/started'; echo 1 >src/widget.js; save"
  make_stub_script gh '[ "$2" != edit ] || kill -KILL 0; echo "'"$URL"'"'
  start_build --mode ticket --ticket-file "$P/$TICKET"
  wait "$PID" || true
  make_stub gh 0 "$URL"
  model 'true' # with nothing of its own to do
  build live
  [[ "$(notify_log | head -n 1)" == *"(ticket)"*killed*"$URL"* ]]
  [[ "$(notify_log | head -n 1)" != *"kept on local branch"* ]]
  [ -z "$(kept)" ]
  untouched
}

@test "a build that is cut off after the owner was told is not reported again" {
  local signal
  for signal in TERM KILL; do
    # The attempt failed, so medic looks into it, in the shared checkout.
    project 4; model '[ "$PWD" != "$P" ] || { echo $$ >"$SHIM_LOG/started"; exec sleep 60; }
echo 1 >src/widget.js; echo "{\"items\":[{\"id\":\"a\",\"classification\":\"ATTEMPT\",\"outcome\":\"tests_failed\"}]}" >"$RESULT"'
    start_build --mode live; stop_build "$signal"
    model 'echo "{\"pass\":true,\"items\":[]}" >"$RESULT"'
    build live
    [ "$(notify_log | grep -c FAILED)" -eq 1 ]
    [ "$(job_end | jq -r 'select(.role == "build") | .status')" = $'fail\nok' ]
    untouched
  done
}

@test "a stop while the worktree is being deleted does not save the half-deleted project" {
  local signal git; git="$(command -v git)"
  for signal in TERM KILL; do
    project 4; model "echo \$\$ >'$SHIM_LOG/started'; echo 1 >src/widget.js; save"
    rm -f "$SHIM_LOG/struck"
    printf '#!/bin/bash\ncase " $* " in *" worktree remove "*) [ -e "%s" ] || { touch "%s"; rm -rf "%s"/{src,server}; kill -%s 0; } ;; esac\nexec "%s" "$@"\n' \
      "$SHIM_LOG/struck" "$SHIM_LOG/struck" "$P/.worktrees/build-add-widget" "$signal" "$git" >"$SHIM_BIN/git"
    chmod +x "$SHIM_BIN/git"
    start_build --mode ticket --ticket-file "$P/$TICKET"
    wait "$PID" || true
    [ -e "$SHIM_LOG/struck" ]
    rm "$SHIM_BIN/git"
    [ "$signal" = TERM ] || { model 'true'; build live; }
    [ -z "$(git -C "$P" log --all --format=%s | grep Unfinished)" ]
    git -C "$ORIGIN" show build/add-widget:src/widget.js
    [[ "$(notify_log | head -n 1)" == *"$URL"* ]]
    [ -z "$(kept)" ]
    untouched
  done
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

# library: vendor/lib is a submodule with a remote of its own.
library() {
  export GIT_ALLOW_PROTOCOL=file LIB="$BATS_TEST_TMPDIR/lib.git"
  local work="$BATS_TEST_TMPDIR/lib"; rm -rf "$LIB" "$work"
  git init -q --bare -b main "$LIB"; git clone -q "$LIB" "$work" 2>/dev/null
  echo 1 >"$work/lib.c"; echo '*.o' >"$work/.gitignore"; git -C "$work" add -A; git -C "$work" commit -qm one; git -C "$work" push -q origin HEAD:main
  git -C "$P" submodule --quiet add "$LIB" vendor/lib
  publish_config 'worktree_setup = "git submodule --quiet update --init"'
  # What the library released since.
  echo 2 >"$work/lib.c"; git -C "$work" commit -qam two; git -C "$work" tag v2; git -C "$work" push -q origin v2
  echo 3 >"$work/lib.c"; git -C "$work" commit -qam three; git -C "$work" push -q origin HEAD:main
}

@test "work in a repository inside the worktree is kept there, and the owner is told where" {
  local mode case left inner='add -A && git commit -qm inner'
  for mode in ticket live; do
    for case in \
      "git init -q plugins/widget; echo 1 >plugins/widget/a; (cd plugins/widget; git $inner); save|plugins/widget" \
      "git init -q plugins/widget; echo 1 >plugins/widget/a; (cd plugins/widget; git $inner); exit 7|plugins/widget" \
      "echo 9 >vendor/lib/lib.c; (cd vendor/lib; git $inner); save|vendor/lib" \
      "cd vendor/lib; git checkout -q -b fix; echo 9 >lib.c; git $inner; git checkout -q --detach HEAD~1; cd ../..; echo 1 >src/widget.js; save|vendor/lib" \
      "echo 9 >vendor/lib/lib.c; echo 1 >src/widget.js|vendor/lib" \
      "git config -f .gitmodules submodule.vendor/lib.ignore dirty; echo 9 >vendor/lib/lib.c; echo 1 >src/widget.js; save|vendor/lib" \
      "mkdir vendor/lib/new; echo 9 >'vendor/lib/new/ü.c'; echo 1 >src/widget.js; save|vendor/lib" \
      "echo 9 >vendor/lib/new.c|vendor/lib"; do
      project 4; library
      model "${case%|*}"
      build "$mode"
      left="$(echo "$P"/.worktrees/build-*)"
      [ "$(opened)" -eq 0 ]
      [ "$(remote)" = "$REMOTE" ]
      [ "$(notices)" -eq 1 ]
      [[ "$(notify_log)" == *"${case##*|}"* && "$(notify_log)" == *"$left"*"git worktree remove --force"* ]]
      [ "$(job_end | jq -r .status)" = fail ]
      git -C "$left/${case##*|}" log --branches --oneline
      if [[ "$case" == *inner* ]]; then git -C "$left/${case##*|}" log --branches HEAD --format=%s | grep -x inner
      elif [[ "$case" == *new/* ]]; then [ "$(cat "$left/vendor/lib/new/ü.c")" = 9 ]
      elif [[ "$case" == *new.c* ]]; then [ "$(cat "$left/vendor/lib/new.c")" = 9 ]
      else [ "$(cat "$left/vendor/lib/lib.c")" = 9 ]; fi
      [ "$(kept | grep -c stray)" -eq 0 ]
      diff <(echo "$BEFORE") <(snapshot)
    done
  done
}

@test "a submodule that is untouched, or moved to a commit its remote has, stops nothing" {
  local case
  for case in 'true' 'touch vendor/lib/lib.o' 'cd vendor/lib; git fetch -q; git checkout -q origin/main; cd ../..' \
    'cd vendor/lib; git fetch -q --tags; git checkout -q v2; cd ../..' \
    'cd vendor/lib; echo 9 >lib.c; git commit -qam pushed; git push -q origin HEAD:refs/heads/fix; cd ../..'; do
    project 4; library
    model "$case; echo 1 >src/widget.js; save"
    build ticket
    [ "$status" -eq 0 ]
    [ "$(opened)" -eq 1 ]
    [[ "$(notify_log)" != *vendor/lib* ]]
    untouched
  done
  # Its commit is on no branch of the library any more, and nobody touched it.
  project 4; library
  git -C "$P/vendor/lib" fetch -q; git -C "$LIB" update-ref refs/heads/main "$(git -C "$LIB" commit-tree -m rewritten 'main^{tree}')"
  git -C "$LIB" tag -d v2
  model 'echo 1 >src/widget.js; save'
  build ticket
  [ "$status" -eq 0 ]
  # A setup that leaves files in it, and one that does not even check it out.
  project 4; library; fixture_replace_in_place "$P/.agents/config.toml" 'update --init"' 'update --init && touch vendor/lib/ü vendor/lib/version.h"'; publish built
  build ticket
  [ "$status" -eq 0 ]
  untouched
  project 4; library; fixture_replace_in_place "$P/.agents/config.toml" '^worktree_setup.*\n' ''; publish bare
  build ticket
  [ "$status" -eq 0 ]
  untouched
}

# ---- the shared checkout ----------------------------------------------------

@test "the worktrees do not show up in the shared checkout's git status" {
  local folder
  for folder in .worktrees "work [trees] #1" var/deep/trees; do
    project 4; printf 'tmp/\ndata/\n' >"$P/.gitignore"
    fixture_replace_in_place "$P/.agents/config.toml" '^worktree_dir .*$' "worktree_dir = \"$folder\""; publish folder
    model 'person "git status --porcelain" >"$SHIM_LOG/seen"; echo 1 >src/widget.js; save'
    build ticket
    [ "$status" -eq 0 ]
    [ ! -s "$SHIM_LOG/seen" ]
    build live
    [ "$status" -eq 0 ]
    [ ! -s "$SHIM_LOG/seen" ]
    [ "$(grep -c build- "$P/.git/info/exclude")" -eq 1 ]
    [ -z "$(git -C "$P" status --porcelain)" ] # .gitignore included
  done
  project 4; model 'echo 1 >src/widget.js; save'
  build ticket
  [ "$(grep -c build- "$P/.git/info/exclude")" -eq 0 ] # this one ignores them already
}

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
  project 4; library; fixture_replace_in_place "$P/.agents/config.toml" 'update --init"' 'update --init && echo built >>vendor/lib/lib.c"'; publish changed
  for mode in ticket live; do
    rm -f "$NOTIFY_LOG" "$P/tmp/notification-dedup.json"
    build "$mode"
    [ "$(stub_calls claude)" -eq 0 ]
    [[ "$(notify_log)" == *worktree_setup*vendor/lib* ]]
    [ -z "$(kept)" ]
    untouched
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

@test "a worktree that is left for the owner survives the next builds, and the way to remove it works" {
  project 4; model 'echo 1 >src/widget.js; echo 1 >src/locked; chmod 000 src/locked'
  build ticket
  local left="$P/.worktrees/build-add-widget"
  [[ "$(notify_log)" == *"git worktree remove --force $left"* ]]
  chmod 600 "$left/src/locked"; echo mine >"$left/src/mine.js"; mkdir -p "$left/data"; echo mine >"$left/data/ignored"
  model 'echo 2 >src/widget.js; save'
  build live
  build ticket
  [ "$status" -eq 0 ]
  [ "$(cat "$left/src/mine.js" "$left/data/ignored" "$left/src/widget.js" | tr '\n' ' ')" = "mine mine 1 " ]
  [ "$(remote | grep -c refs/heads/build/add-widget-2)" -eq 1 ]
  [ "$(notices)" -eq 3 ]
  [[ "$(notify_log | tail -n 2)" != *"$left"* ]]
  git -C "$P" worktree remove --force "$left"
  untouched
}

@test "a checkout hook that fails does not stop a build, and a build that cannot start leaves nothing" {
  project 4; printf '#!/bin/sh\necho "git-lfs was not found" >&2\nexit 2\n' >"$P/.git/hooks/post-checkout"
  chmod +x "$P/.git/hooks/post-checkout"
  model 'echo 1 >src/widget.js; save'
  build ticket
  [ "$status" -eq 0 ]
  [ "$(opened)" -eq 1 ]
  untouched
  # Half a worktree is there when a filter fails.
  local mode
  project 4; echo '*.js filter=broken' >"$P/.gitattributes"
  git -C "$P" config filter.broken.clean cat; git -C "$P" config filter.broken.smudge false; git -C "$P" config filter.broken.required true
  publish filter
  for mode in ticket live ticket; do build "$mode"; done
  [ "$(stub_calls claude)" -eq 0 ]
  [ -z "$(kept)" ]
  untouched
  # Git may refuse to look at the project at all, when somebody else owns the folder for one.
  project 4; mv "$P/.git" "$BATS_TEST_TMPDIR/git"
  build ticket
  [ "$status" -eq 1 ]
  [ "$(notices)" -eq 1 ]
  [ ! -e "$P/shipyard" ]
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

    project 4; publish_config 'worktree_setup = "chmod 500 $SHIPYARD_PROJECT_DIR/.git/shipyard/*"'
    build "$mode"
    chmod -R u+w "$P/.git/shipyard" 2>/dev/null || true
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

ledger() {
  mkdir -p "$P/data"
  jq -n '{ts:"2026-01-01T00:00:00Z",project:"crew",proposals:[{id:"mentat:crew:aaaaaaaa",type:"bug",title:"Widget",
    severity:"high",status:"open",created_at:"2026-01-01T00:00:00Z"}]}' >"$P/tmp/crew-mentat-result.json"
  jq -cn --arg t "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
    '{proposal_id:"mentat:crew:aaaaaaaa",decision:"approve",ts:$t,reason:"yes"}' >"$P/data/decisions.jsonl"
  python3 "$QUARTET_ROOT/agents/lib/work-items.py" sync --project "$P" --init >/dev/null
}

queue() {
  ledger
  QUARTET_DIR="$QUARTET_ROOT" QUARTET_EVENTS_DIR="$EVENTS_DIR" QUARTET_NOTIFY_CMD="$NOTIFY_CMD" \
    run python3 "$QUARTET_ROOT/agents/build/work-queue.py" --root "$BATS_TEST_TMPDIR/projects" "$@"
  echo "$output"
  ITEM="$(python3 "$QUARTET_ROOT/agents/lib/work-items.py" reduce --project "$P" | jq -c '.items[0]')"
}

@test "queue: a dirty checkout does not hold up an isolated build, and a failed one parks nothing there" {
  project 4; publish_config 'ticket_trigger = "approval"'
  git -C "$P" switch -qc mine; echo mine >>"$P/README.md"; echo mine >"$P/new"; BEFORE="$(snapshot)"
  model 'echo 2 >>server/auth.py; save'
  queue
  [ "$(jq -r '.state' <<<"$ITEM")" = failed ]
  [[ "$(jq -r '.reason' <<<"$ITEM")" == *"server/auth.py"*"build/add-widget"* ]]
  [ "$(remote)" = "$REMOTE" ]
  [ -z "$(git -C "$P" branch --list 'wip/*')" ]
  [ "$(notices)" -eq 1 ]
  untouched
}

work_items() { python3 "$QUARTET_ROOT/agents/lib/work-items.py" "$@"; }
item() { jq -r "$1" <<<"$ITEM"; }
states() { work_items reduce --project "$P" | jq -r '[.items[].state] | join(" ")'; }

@test "queue: a build that died is marked failed and can be tried again; one that still runs is left alone" {
  local level started=(--id mentat:crew:aaaaaaaa --event build_started --actor build --data '{"trigger":"approval"}')
  for level in 4 ""; do
    project "$level"; publish_config 'ticket_trigger = "approval"'; ledger
    model 'echo 1 >src/widget.js; save'
    work_items append --project "$P" "${started[@]}" # then something killed the queue and its runner
    queue --dry-run
    [ "$(item .state)" = building ]
    make_stub ps 1; queue; rm "$SHIM_BIN/ps"            # nobody can say whether it still runs
    [ "$(item .state)" = building ]
    queue
    [ "$(item .state)" = failed ]
    [ "$(item '.builds[-1].outcome')" = fail ]
    [[ "$(item .reason)" == *"build again"* ]]
    [ "$(stub_calls claude)" -eq 0 ]
    work_items act --root "$BATS_TEST_TMPDIR/projects" --action build_now --id mentat:crew:aaaaaaaa
    queue
    [ "$(item '.builds[-1].outcome')" = ok ]
  done
  # The queue died, its runner did not. The build is of the ticket, so of every item that this answers.
  project 4; publish_config 'ticket_trigger = "approval"'; ledger
  work_items append --project "$P" --id mentat:crew:bbbbbbbb --event approved
  work_items append --project "$P" --id mentat:crew:bbbbbbbb --event ticketed --data '{"path":"'"$TICKET"'","status":"Ready"}'
  work_items append --project "$P" "${started[@]}"; started[1]=mentat:crew:bbbbbbbb; work_items append --project "$P" "${started[@]}"
  model 'echo $$ >"$SHIM_LOG/started"; while [ ! -e "$SHIM_LOG/go" ]; do sleep 0.1; done; echo 1 >src/widget.js; save'
  start_build --mode ticket --ticket-file "$P/$TICKET" --upstream-work-id mentat:crew:aaaaaaaa
  queue
  [ "$(states)" = "building building" ]
  touch "$SHIM_LOG/go"; wait "$PID"
  # Somebody who reads the ticket is no build of it, nor is the build of another ticket.
  bash -c 'exec -a "less $0" sleep 60' "$P/$TICKET" 3>&- & PID=$!
  bash -c 'exec -a "bash runner.sh --project $0 --mode ticket --ticket-file docs/tickets/pending/other.md" sleep 60' "$P" 3>&- & PID="$PID $!"
  sleep 0.3; queue; kill $PID
  [ "$(states)" = "failed failed" ]
}

# days_ago N: move everything in the ledger N days back.
days_ago() {
  python3 - "$P/data/work-items.jsonl" "$1" <<'PY'
import datetime, json, sys
rows = [json.loads(line) for line in open(sys.argv[1])]
for row in rows:
    then = datetime.datetime.fromisoformat(row["ts"].replace("Z", "+00:00")) - datetime.timedelta(days=int(sys.argv[2]))
    row["ts"] = then.strftime("%Y-%m-%dT%H:%M:%SZ")
open(sys.argv[1], "w").write("".join(json.dumps(row) + "\n" for row in rows))
PY
}

# A person reopens an item at least a second after something has finished it: git and the ledger count in seconds.
press() { [ "$1" != reopen ] || sleep 1; work_items act --root "$BATS_TEST_TMPDIR/projects" --action "$1" --id "${2:-mentat:crew:aaaaaaaa}"; }
builds() { item '.state + " " + (.builds | map(.outcome) | join(" "))'; }
# merge BRANCH: the owner merges it on GitHub and touches nothing here.
merge() { git -C "$ORIGIN" update-ref refs/heads/main "refs/heads/$1"; }
# finishes [ARCHIVE] [FIRST]: a model that builds the ticket. Without a level nobody gives it a branch or pushes that.
finishes() {
  local work="${2:-:}; mkdir -p '${1:-docs/tickets/complete}'; git mv '$TICKET' '${1:-docs/tickets/complete}/'; echo 1 >src/widget.js; save"
  [ -n "$LEVEL" ] || work="git switch -qC build/add-widget; $work; git push -qf origin build/add-widget; git switch -q main"
  model "$work"
}

@test "queue: a change that merged on GitHub is shipped, also when nobody pulled the shared checkout" {
  local LEVEL=4 archive
  for archive in docs/tickets/complete docs/done; do
    project 4; publish_config 'ticket_trigger = "approval"'
    if [ "$archive" != docs/tickets/complete ]; then
      printf '\n[write_ticket]\narchive_dir = "%s"\n' "$archive" >>"$P/.agents/config.toml"
      # Nor does it name its trunk: that is the remote's default.
      fixture_replace_in_place "$P/.agents/config.toml" '^branch .*$' ''; git -C "$P" remote set-head origin main
      publish archive
    fi
    finishes "$archive"
    queue
    [ "$(builds)" = "ticketed ok" ]
    # At level 4 the merge is for the owner from the start.
    [[ "$(item '.waiting_on + " " + .reason')" == "owner Built. Its pull request waits for you."* ]]
    merge build/add-widget; queue
    [ "$(item .state)" = shipped ]
    [ "$(item .shipped.path)" = "$archive/add-widget.md" ]
    git -C "$ORIGIN" rev-parse --verify "$(item .shipped.commit)^{commit}"
    [ "$(git -C "$P" rev-parse HEAD)" = "$(cut -d' ' -f1 <<<"$REMOTE")" ]
    queue
    [ "$(item '.state + " " + .ticket.path')" = "shipped $archive/add-widget.md" ]
    # Reopened by the owner, it is not closed again behind their back, nor built again by itself.
    days_ago 4; press reopen; queue
    [ "$(builds) $(item .waiting_on)" = "ticketed ok owner" ]
    # What the trunk has as finished is not built. A pull says nothing new, but the board can say what is missing.
    press build_now; queue
    [ "$(builds)" = "blocked ok" ]
    [[ "$(item .reason)" == "the remote trunk still has its ticket as finished"* ]]
    git -C "$P" pull -q; queue
    [[ "$(builds) $(item .reason)" == "blocked ok Its ticket is in $(basename "$archive")/, but the trunk has no commit that moved it there since "* ]]
    # Back there, the build that was asked for starts, and this change closes the item, also when somebody has pulled
    # it and thrown the finished ticket away.
    mkdir -p "$P/docs/tickets/pending"; git -C "$P" mv "$archive/add-widget.md" "$TICKET"; publish again; queue
    [ "$(builds)" = "ticketed ok ok" ]
    merge build/add-widget-2; git -C "$P" pull -q; rm "$P/$archive/add-widget.md"; queue
    [ "$(builds)" = "shipped ok ok" ]
  done
}

@test "queue: a change that has not merged after three days waits for the owner until it has" {
  local LEVEL
  for LEVEL in 4 5 ""; do
    project "$LEVEL"; publish_config 'ticket_trigger = "approval"'; finishes
    queue; days_ago 2
    # Meanwhile the checkout can be on the branch that has finished the ticket, or have lost the file.
    case "$LEVEL" in 5) rm "$P/$TICKET" ;; "") git -C "$P" switch -q build/add-widget ;; esac
    queue
    [[ "$(builds) $(item '.waiting_on + " " + .reason')" == "ticketed ok $([ "$LEVEL" = 4 ] && echo owner || echo crew) Built. "* ]]
    git -C "$P" switch -q main; days_ago 2; queue
    [ "$(builds) $(item .waiting_on)" = "ticketed ok owner" ]
    [[ "$(item .reason)" == "Built on 20"*"has not merged"* ]]
    merge build/add-widget; queue
    [ "$(builds)" = "shipped ok" ]
  done
}

@test "queue: a build that ended well is built again when the owner asks for it, unless it has merged" {
  local LEVEL
  for LEVEL in 4 5 ""; do
    project "$LEVEL"; publish_config 'ticket_trigger = "approval"'; finishes
    queue
    [ "$(builds)" = "ticketed ok" ]
    # The owner turned the pull request down and wants another one. One request is one build.
    press build_now; queue; queue
    [ "$(builds)" = "ticketed ok ok" ]
    [ -z "$LEVEL" ] || git -C "$ORIGIN" rev-parse --verify refs/heads/build/add-widget-2
    # The same days later, whatever the queue has said by then.
    days_ago 4; queue; press build_now; queue
    [ "$(builds)" = "ticketed ok ok ok" ]
    # Merged after all: there is nothing left to build.
    merge build/add-widget; press build_now; queue
    [ "$(builds) $(item .build_now)" = "shipped ok ok ok false" ]
  done
}

@test "queue: a built item offers Build now only where that is accepted" {
  local LEVEL
  for LEVEL in 4 ""; do
    project "$LEVEL"; publish_config 'ticket_trigger = "approval"'; finishes; queue
    [[ "$(item .reason)" == "Built. "*' If it has merged, "Build now" goes on with the ticket.' ]]
    grep -qx '\[install\]' "$P/.agents/config.toml" || printf '\n[install]\n' >>"$P/.agents/config.toml"
    fixture_replace_in_place "$P/.agents/config.toml" '^\[install\]$' '[install]'$'\n''paused = true'; queue
    [[ "$(item .reason)" == "Built. "*"." && "$(item .reason)" != *"Build now"* ]]
  done
}

@test "queue: the merge of a first build closes the item after whatever came next" {
  local LEVEL=4 next
  for next in "press build_now; model 'exit 1'; queue; press reopen; queue; [[ \"\$(item .reason)\" == 'Its last build began '* ]]" "press build_now; press drop; press reopen" cut_off; do
    project 4; publish_config 'ticket_trigger = "approval"'; finishes; queue
    [ "$(builds)" = "ticketed ok" ]
    if [ "$next" = cut_off ]; then      # the machine went down after the pull request was open
      grep -v build_finished "$P/data/work-items.jsonl" >"$P/tmp/l"; cp "$P/tmp/l" "$P/data/work-items.jsonl"
    else eval "$next"; fi
    merge build/add-widget; queue
    [ "$(item .state)" = shipped ]
  done
  # Dropped, it closes nothing, and nobody asks the remote about it. Undo that, and the item closes.
  project 4; publish_config 'ticket_trigger = "approval"'; finishes; queue; press drop; merge build/add-widget; queue
  [ "$(item .state) $(git -C "$P" rev-parse origin/main)" = "superseded $(git -C "$P" rev-parse HEAD)" ]
  press reopen; queue
  [ "$(item .state)" = shipped ]
}

@test "queue: what somebody else finished on the trunk is not built, also when this checkout is behind" {
  local LEVEL=""
  project ""; publish_config 'ticket_trigger = "nightly"' "ticket_nightly_hour = $(( ( $(date +%-H) + 12 ) % 24 ))"; finishes; ledger
  git clone -q "$ORIGIN" "$BATS_TEST_TMPDIR/other"
  ( cd "$BATS_TEST_TMPDIR/other" && mkdir -p docs/tickets/complete && git mv "$TICKET" docs/tickets/complete/ && git commit -qm "done elsewhere" && git push -q )
  # Nothing was built and nothing is due: the remote is left in peace.
  queue
  [ "$(item .state) $(git -C "$P" rev-parse origin/main)" = "ticketed $(git -C "$P" rev-parse HEAD)" ]
  press build_now; queue
  [ "$(item '"\(.state) \(.builds | length)"')" = "shipped 0" ]
}

@test "queue: what a person finishes on a branch closes its item when that has merged, and promises no build" {
  local LEVEL
  for LEVEL in 3 4 ""; do
    project "$LEVEL"; publish_config 'ticket_trigger = "nightly"' "ticket_nightly_hour = $(( ( $(date +%-H) + 12 ) % 24 ))"; ledger
    [ "$LEVEL" = 3 ] || press build_now
    git -C "$P" switch -qc mine; mkdir -p "$P/docs/tickets/complete"; git -C "$P" mv "$TICKET" docs/tickets/complete/
    git -C "$P" commit -qm "by hand"; git -C "$P" push -q origin mine; queue
    [ "$(item '"\(.state): \(.reason)"')" = "ticketed: Its ticket is finished in the project's checkout, but not on the trunk. The item closes when it is." ]
    merge mine; queue
    [ "$(item '"\(.state) \(.builds | length)"')" = "shipped 0" ]
    # Reopened, and finished once more in the same way.
    press reopen; queue
    [ "$(item .state)" = ticketed ]
    mkdir -p "$P/docs/tickets/pending"; git -C "$P" mv docs/tickets/complete/add-widget.md "$TICKET"; git -C "$P" commit -qm "open again"
    git -C "$P" mv "$TICKET" docs/tickets/complete/; git -C "$P" commit -qm "by hand again"; queue
    [ "$(item .state)" = ticketed ]
    git -C "$P" push -q origin mine; merge mine; queue
    [ "$(item '"\(.state) \(.builds | length)"')" = "shipped 0" ]
  done
}

@test "queue: what the owner drops while the remote is asked stays dropped, though it has merged" {
  local LEVEL
  for LEVEL in 4 ""; do
    project "$LEVEL"; publish_config 'ticket_trigger = "approval"'; finishes; queue; merge build/add-widget
    meanwhile "$(by drop)"; queue; rm "$SHIM_BIN/git"
    [ -e "$SHIM_LOG/once" ]
    [ "$(item '[.history[].event][-2:] | join(" ")')" = "superseded shipped" ]
    [ "$(builds)" = "superseded ok" ]
  done
}

@test "queue: a person's block stays while the same ticket is built for another item, and until the ticket is finished" {
  local LEVEL how other=mentat:crew:bbbbbbbb
  held() { work_items reduce --project "$P" | jq -r --arg i "$other" '.items[] | select(.id == $i) | "\(.state) \(.reason)"'; }
  for LEVEL in 4 ""; do for how in reopened unblocked; do
    project "$LEVEL"; publish_config 'ticket_trigger = "approval"'
    printf -- '- **Item**: `%s`\n' "$other" >>"$P/$TICKET"; publish "two items"; ledger
    work_items append --project "$P" --id "$other" --event approved; work_items sync --project "$P"
    # One is held before the build begins, the other one while it runs.
    work_items append --project "$P" --id "$other" --event blocked --actor owner --data '{"reason":"wait for me"}'
    finishes "" "python3 '$QUARTET_ROOT/agents/lib/work-items.py' append --project '$P' --id mentat:crew:aaaaaaaa --event blocked --actor owner --data '{\"reason\":\"wait\"}'"
    queue
    [ "$(held)" = "blocked wait for me" ]
    [ "$(builds) $(item .reason)" = "blocked ok wait" ]
    # Taken up again, it does not get a second build beside the pull request of the first.
    work_items append --project "$P" --id mentat:crew:aaaaaaaa --event "$how" --actor owner; queue
    [ "$(builds)" = "ticketed ok" ]
    merge build/add-widget; queue
    [ "$(builds) $(held)" = "shipped ok shipped null" ]
  done; done
}

# second_part STATUS: another ticket for the same item.
second_part() {
  printf '# 012: The second part\n\n- **Status**: %s\n- **Item**: `mentat:crew:aaaaaaaa`\n' "$1" >"$P/docs/tickets/pending/012-second-part.md"
  publish "second part, $1"
}

@test "queue: a second ticket is built after the first one, whose build ended well, was put away or deleted" {
  local LEVEL how
  for LEVEL in 4 ""; do for how in mv rm; do
    project "$LEVEL"; publish_config 'ticket_trigger = "approval"'; model 'echo 1 >src/widget.js; save'; queue
    # A ticket with another name is still the one that was built, also when it is rewritten, and before that is committed.
    git -C "$P" mv "$TICKET" docs/tickets/pending/011-add-widget.md; days_ago 2
    printf '# 011: Add the widget\n\n- **Status**: Ready\n- **Item**: `mentat:crew:aaaaaaaa`\n\n## Plan\n%s\n' "$(seq 99)" >"$P/docs/tickets/pending/011-add-widget.md"; queue
    [ "$(builds) $(item .ticket.number)" = "ticketed ok 11" ]
    publish renamed; queue
    [ "$(builds)" = "ticketed ok" ]
    [[ "$(item .reason)" == "Built. "* ]]
    ( cd "$P"; mkdir -p docs/tickets/freezer; mv docs/tickets/pending/011-add-widget.md docs/tickets/freezer/; [ "$how" = mv ] || rm docs/tickets/freezer/* )
    publish "$how"; queue; queue
    [ "$(grep -c '"missing": *true' "$P/data/work-items.jsonl")" = "$([ "$how" = rm ] && echo 1 || echo 0)" ]
    # That one is not built yet, whatever happens to it before it is Ready.
    second_part Draft; queue; second_part Ready; model 'echo 2 >src/widget.js; save'; queue
    [ "$(builds) $(item .ticket.number)" = "ticketed ok ok 12" ]
    [ "$how" != rm ] || continue
    # The first one again: it was built, whatever came after it.
    ( cd "$P"; git mv docs/tickets/pending/012-second-part.md docs/tickets/freezer/; git mv docs/tickets/freezer/011-add-widget.md docs/tickets/pending/ )
    publish "the first one after all"; days_ago 2; queue
    [ "$(builds) $(item .ticket.number)" = "ticketed ok ok 11" ]
  done; done
}

@test "queue: a ticket that shipped and comes back with another name is not built by itself, nor one that had that name on a branch" {
  local LEVEL new=docs/tickets/pending/012-add-widget.md
  for LEVEL in 4 ""; do
    project "$LEVEL"; publish_config 'ticket_trigger = "approval"'; finishes; queue
    merge build/add-widget; git -C "$P" pull -q; queue
    [ "$(builds)" = "shipped ok" ]
    days_ago 2; press reopen; mkdir -p "$P/docs/tickets/pending"; git -C "$P" mv docs/tickets/complete/add-widget.md "$new"; publish again; queue
    [ "$(builds)" = "ticketed ok" ]
    [[ "$(item .reason)" == "It was shipped before."* ]]
  done
  project 4; publish_config 'ticket_trigger = "approval"'; model 'echo 1 >src/widget.js; save'; ledger
  git -C "$P" switch -qc mine; git -C "$P" mv "$TICKET" "$new"; git -C "$P" commit -qm "new name"; queue
  git -C "$P" switch -q main; days_ago 2; queue
  [ "$(builds) $(item .ticket.path)" = "ticketed ok $TICKET" ]
}

@test "queue: a new ticket for an item from long before the queue is built by itself, an old one is not" {
  local LEVEL written old=docs/tickets/complete/add-widget.md
  for LEVEL in 4 ""; do for written in "" 2025-07-03T00:00:00Z; do
    project "$LEVEL"; publish_config 'ticket_trigger = "approval"'
    mkdir -p "$P/docs/tickets/complete"; git -C "$P" mv "$TICKET" "$old"; publish "in the summer"
    work_items append --project "$P" --id mentat:crew:aaaaaaaa --event proposed --ts 2025-07-01T00:00:00Z
    work_items append --project "$P" --id mentat:crew:aaaaaaaa --event approved --ts 2025-07-01T00:30:00Z
    work_items append --project "$P" --id mentat:crew:aaaaaaaa --event ticketed --ts 2025-07-01T01:00:00Z --data "{\"path\":\"$old\"}"
    work_items append --project "$P" --id mentat:crew:aaaaaaaa --event shipped --ts 2025-07-02T00:00:00Z --data "{\"path\":\"$old\"}"
    ledger; press reopen; model 'echo 2 >src/widget.js; save'
    GIT_COMMITTER_DATE="$written" second_part Ready; queue
    [ "$(item .ticket.number)" = 12 ]
    if [ -n "$written" ]; then
      [ "$(builds)$(item .waiting_on)" = "ticketed owner" ]
      # It stays old when somebody takes it out of freezer/ again.
      mkdir -p "$P/docs/tickets/freezer"; git -C "$P" mv docs/tickets/{pending,freezer}/012-second-part.md; publish away; queue
      mkdir -p "$P/docs/tickets/pending"; git -C "$P" mv docs/tickets/{freezer,pending}/012-second-part.md; publish back; queue
      [ "$(builds)$(item .waiting_on)" = "ticketed owner" ]
      [[ "$(item .reason)" == "This ticket is much older than the build queue."* ]]
    else
      [ "$(builds)" = "ticketed ok" ]
    fi
  done; done
}

@test "queue: a build does not start while the remote cannot be asked" {
  local LEVEL old
  for LEVEL in 4 ""; do for old in "" "last year"; do
    project "$LEVEL"; publish_config 'ticket_trigger = "approval"'; model 'echo 1 >src/widget.js; save'
    # An old finished ticket with the same file name is no answer to the question.
    [ -z "$old" ] || { mkdir -p "$P/docs/tickets/complete"; echo "# Add another" >"$P/docs/tickets/complete/add-widget.md"; publish "$old"; }
    ledger; mv "$ORIGIN" "$ORIGIN.away"; queue
    [ "$(item '"\(.state) \(.reason)"')" = "blocked the remote cannot be asked whether its ticket is finished already" ]
    mv "$ORIGIN.away" "$ORIGIN"; queue
    [ "$(builds)" = "ticketed ok" ]
  done; done
}

@test "queue: what merges while the queue has another ticket written is not built again" {
  local LEVEL=4 other=mentat:crew:bbbbbbbb
  project 4; publish_config 'ticket_trigger = "approval"' 'ticket_write_grace_min = 0'; finishes; queue; press build_now
  work_items append --project "$P" --id "$other" --event approved
  model 'git -C "$ORIGIN" update-ref refs/heads/main refs/heads/build/add-widget'
  queue
  [[ "$output" == *'"ticket_attempted"'* ]]
  [ "$(builds)" = "shipped ok" ]
}

@test "queue: when the remote cannot be asked, the owner hears of it and nothing is built again" {
  local LEVEL
  for LEVEL in 5 ""; do
    project "$LEVEL"; publish_config 'ticket_trigger = "approval"'; finishes
    queue; days_ago 4; merge build/add-widget
    mv "$ORIGIN" "$ORIGIN.away"; queue
    [ "$(builds) $(item .waiting_on)" = "ticketed ok owner" ]
    [[ "$(item .reason)" == *"the remote cannot be asked"* ]]
    press build_now; queue; queue
    [ "$(builds) $(item .build_now)" = "blocked ok true" ]
    [[ "$(item .reason)" == "the remote cannot be asked whether its ticket is finished already"* ]]
    mv "$ORIGIN.away" "$ORIGIN"
    queue --dry-run
    [ "$(builds)" = "blocked ok" ]
    queue
    [ "$(builds)" = "shipped ok" ]
  done
}

@test "queue: every item that a ticket answers follows its build and its merge" {
  local LEVEL=4 other=mentat:crew:bbbbbbbb
  other() { work_items reduce --project "$P" | jq -r --arg i "$other" '.items[] | select(.id == $i) | .state + " " + (.builds | map(.outcome) | join(" "))'; }
  project 4; publish_config 'ticket_trigger = "approval"'; finishes; ledger
  work_items append --project "$P" --id "$other" --event approved
  # The ledger found this one by its title: the ticket does not name it.
  work_items append --project "$P" --id "$other" --event ticketed --data '{"path":"'"$TICKET"'","status":"Ready"}'
  queue; queue
  [ "$(builds), $(other)" = "ticketed ok, ticketed ok" ]
  [ "$(opened)" -eq 1 ]
  merge build/add-widget; queue
  [ "$(builds), $(other)" = "shipped ok, shipped ok" ]
  # Pulled at last, the finished ticket says nothing new.
  git -C "$P" pull -q; queue
  [ "$(work_items reduce --project "$P" | jq '[.items[].history[] | select(.event == "shipped")] | length')" -eq 2 ]
  # One that is approved after the build follows that, too.
  project 4; publish_config 'ticket_trigger = "approval"'; finishes; queue
  work_items append --project "$P" --id "$other" --event approved
  work_items append --project "$P" --id "$other" --event ticketed --data '{"path":"'"$TICKET"'","status":"Ready"}'
  queue
  [ "$(opened) $(states)" = "1 ticketed ticketed" ]
  [[ "$(work_items reduce --project "$P" | jq -r '.items[1] | .waiting_on + " " + .reason')" == "owner Built. "* ]]
  # The merge closes both, whoever builds here by then.
  fixture_replace_in_place "$P/.agents/config.toml" '^\[install\]$' '[install]'$'\n''paused = true'
  merge build/add-widget; queue
  [ "$(states)" = "shipped shipped" ]
}

# meanwhile COMMAND...: the owner does this while the queue waits for an answer of the remote, once.
meanwhile() {
  export REAL_GIT="${REAL_GIT:-$(command -v git)}"; rm -f "$SHIM_LOG/once"
  printf '%s\n' "$@" >"$SHIM_LOG/meanwhile"
  make_stub_script git 'case "$*" in *" fetch "*) [ -e "$SHIM_LOG/once" ] || { : >"$SHIM_LOG/once"; bash -e "$SHIM_LOG/meanwhile" >&2; } ;; esac
exec "$REAL_GIT" "$@"'
}
# by ACTION [ITEM]: the command behind a button of the board.
by() { echo "python3 '$QUARTET_ROOT/agents/lib/work-items.py' act --root '$BATS_TEST_TMPDIR/projects' --action $1 --id ${2:-mentat:crew:aaaaaaaa}"; }

@test "queue: what the owner takes back while the remote is asked is not built" {
  local LEVEL
  for LEVEL in 4 ""; do
    project "$LEVEL"; publish_config 'ticket_trigger = "approval"'; finishes; ledger
    # Dropped, and then the remote does not answer. That is no news about an item that is dropped.
    meanwhile "$(by drop)" "exit 0"; mv "$ORIGIN" "$ORIGIN.away"; queue; mv "$ORIGIN.away" "$ORIGIN"
    [ -e "$SHIM_LOG/once" ]
    [ "$(item '"\(.state) \(.builds | length)"')" = "superseded 0" ]
    # A pause.
    press reopen; meanwhile "printf '\n[install]\npaused = true\n' >>'$P/.agents/config.toml'"
    [ -z "$LEVEL" ] || meanwhile "sed 's/^\[install\]/[install]\npaused = true/' '$P/.agents/config.toml' >'$P/tmp/paused' && cp '$P/tmp/paused' '$P/.agents/config.toml'"
    queue
    [ "$(item '.builds | length')" -eq 0 ]
    [[ "$(item .reason)" == "No crew builds tickets here"* ]]
    git -C "$P" checkout -q .agents/config.toml
    # "Build now" skips the wait for a busy session. Taken back, it does not.
    press build_now; meanwhile "$(by drop)" "$(by reopen)"
    QUARTET_SESSIONS_CMD="printf 'dev\tbusy\t$P\n'" queue
    [ "$(item '.builds | length')" -eq 0 ]
    # Another ticket takes over. Nobody has asked the remote about that one yet, so it is for the next pass.
    meanwhile "cd '$P'; mkdir -p docs/tickets/freezer; git mv '$TICKET' docs/tickets/freezer/; mkdir -p docs/tickets/pending
      printf '# Add half a widget\n\n- **Status**: Ready\n- **Item**: \`mentat:crew:aaaaaaaa\`\n' >docs/tickets/pending/half.md; git add docs; git commit -qm half"
    queue
    [ "$(item '.builds | length')" -eq 0 ]
    git -C "$P" push -q; rm "$SHIM_BIN/git"; queue
    [ "$(item '"\(.builds | length) \(.ticket.path)"')" = "1 docs/tickets/pending/half.md" ]
  done
}

@test "queue: an approval that is dropped while the remote is asked about another item gets no ticket" {
  local LEVEL=4 other=mentat:crew:bbbbbbbb
  project 4; publish_config 'ticket_trigger = "approval"' 'ticket_write_grace_min = 0'; finishes; queue
  work_items append --project "$P" --id "$other" --event approved
  meanwhile "$(by drop "$other")"; queue
  [ -e "$SHIM_LOG/once" ]
  [[ "$output" != *ticket_attempted* ]]
  # Nor does one in a project that is paused meanwhile.
  press reopen "$other"; meanwhile "sed 's/^\[install\]/[install]\npaused = true/' '$P/.agents/config.toml' >'$P/tmp/paused' && cp '$P/tmp/paused' '$P/.agents/config.toml'"; queue
  [ -e "$SHIM_LOG/once" ]
  [[ "$output" != *ticket_attempted* ]]
}

@test "queue: an old landing of a ticket closes nothing that was approved or reopened after it" {
  local LEVEL other=mentat:crew:bbbbbbbb
  other() { work_items reduce --project "$P" | jq -r --arg i "$other" '.items[] | select(.id == $i) | "\(.state) \(.builds | length)"'; }
  back() { mkdir -p "$P/docs/tickets/pending"; git -C "$P" mv docs/tickets/complete/add-widget.md docs/tickets/pending/; }
  for LEVEL in 4 ""; do
    project "$LEVEL"; publish_config 'ticket_trigger = "approval"'; finishes
    mkdir -p "$P/docs/tickets/complete"; git -C "$P" mv "$TICKET" docs/tickets/complete/; publish done; queue
    [ "$(item .state)" = shipped ]
    # The same trouble is approved again and takes up the same ticket. That has not landed yet.
    work_items append --project "$P" --id "$other" --event approved; back
    printf -- '- **Item**: `%s`\n' "$other" >>"$P/$TICKET"; git -C "$P" commit -qam "open again"; queue
    [ "$(other)" = "blocked 0" ]
    git -C "$P" push -q; queue
    [ "$(other)" = "ticketed 1" ]

    # Finished by hand after it was dropped, and then taken up again.
    project "$LEVEL"; publish_config 'ticket_trigger = "approval"'; finishes; ledger; press drop
    mkdir -p "$P/docs/tickets/complete"; git -C "$P" mv "$TICKET" docs/tickets/complete/; publish done
    back; git -C "$P" commit -qm "open again"; press reopen; queue
    [ "$(item '"\(.state) \(.reason)"')" = "blocked the remote trunk still has its ticket as finished; it has to be back in pending/ there" ]
    git -C "$P" push -q; queue
    [ "$(builds)" = "ticketed ok" ]

    # Finished is finished, also for a checkout that is on a branch. Not when the ticket is taken up again there, be it
    # while the remote is asked.
    project "$LEVEL"; publish_config 'ticket_trigger = "approval"'; finishes; queue; merge build/add-widget
    git -C "$P" switch -qc mine; git -C "$P" pull -q origin main; queue
    [ "$(item .state)" = shipped ]
    project "$LEVEL"; publish_config 'ticket_trigger = "approval"'; finishes; queue; merge build/add-widget
    git -C "$P" switch -qc mine; git -C "$P" pull -q origin main
    meanwhile "cd '$P'; mkdir -p docs/tickets/pending; git mv docs/tickets/complete/add-widget.md docs/tickets/pending/; git commit -qm 'open again'"
    queue; rm "$SHIM_BIN/git"
    [ -e "$SHIM_LOG/once" ]
    [ "$(builds)" = "ticketed ok" ]
  done
}

@test "queue: a new ticket with the file name of an old finished one is built" {
  local LEVEL
  for LEVEL in 4 ""; do
    project "$LEVEL"; publish_config 'ticket_trigger = "approval"'
    mkdir -p "$P/docs/tickets/complete"; printf '# Last year\n\n- **Status**: Complete\n' >"$P/docs/tickets/complete/add-widget.md"; publish "last year"
    model 'echo 1 >src/widget.js; save'; queue
    [ "$(builds)" = "ticketed ok" ]
  done
}

@test "queue: an item goes on with its second ticket when the first one is finished or put away" {
  local LEVEL folder
  for LEVEL in 4 ""; do for folder in complete freezer; do
    project "$LEVEL"; publish_config 'ticket_trigger = "approval"'
    mkdir -p "$P/docs/tickets/$folder"; git -C "$P" mv "$TICKET" "docs/tickets/$folder/"; publish "$folder"; queue
    [ "$folder" = freezer ] || press reopen
    mkdir -p "$P/docs/tickets/pending"
    printf '# 012: The second part\n\n- **Status**: Ready\n- **Item**: `mentat:crew:aaaaaaaa`\n' >"$P/docs/tickets/pending/012-second-part.md"
    publish "second part"; model 'echo 1 >src/widget.js; save'; queue
    [ "$(builds) $(item '"\(.ticket.number) \(.ticket.title)"')" = "ticketed ok 12 012: The second part" ]
    # Both are finished. Taken up again, the first one is built only when somebody asks for that.
    [ "$folder" = complete ] || continue
    mkdir -p "$P/docs/tickets/complete"; git -C "$P" mv docs/tickets/pending/012-second-part.md docs/tickets/complete/; publish "second one done"; queue
    days_ago 2; press reopen; mkdir -p "$P/docs/tickets/pending"; git -C "$P" mv docs/tickets/complete/add-widget.md docs/tickets/pending/; publish "first one again"; queue
    [[ "$(builds) $(item .reason)" == "ticketed ok It was shipped before. "* ]]
  done; done
}

@test "queue: approved with build now, a ticket whose pull request is open already is not built a second time" {
  local LEVEL=4 other=mentat:crew:bbbbbbbb
  project 4; publish_config 'ticket_trigger = "approval"'; finishes; queue
  work_items append --project "$P" --id "$other" --event approved --data '{"build":"now"}'
  printf -- '- **Item**: `%s`\n' "$other" >>"$P/$TICKET"; git -C "$P" commit -qam "the same trouble"
  queue
  [ "$(opened)" -eq 1 ]
  # A press on the button after that asks for another one.
  press build_now "$other"; queue
  [ "$(opened)" -eq 2 ]
}

@test "queue: a build that outlived its queue counts as alive, whatever it did to its ticket, and gets no second one beside it" {
  local LEVEL="" alive
  project ""; publish_config 'ticket_trigger = "approval"'; ledger
  work_items append --project "$P" --id mentat:crew:aaaaaaaa --event build_started --actor build --data '{"trigger":"approval"}'
  model 'git switch -qC build/add-widget; mkdir -p docs/tickets/complete; git mv docs/tickets/pending/add-widget.md docs/tickets/complete/; save; git switch -q main
echo $$ >"$SHIM_LOG/started"; git switch -q build/add-widget; while [ ! -e "$SHIM_LOG/go" ]; do sleep 0.1; done; git switch -q main'
  cd "$P"; start_build --mode ticket --ticket-file "$TICKET" --upstream-work-id mentat:crew:aaaaaaaa
  until [ "$(git -C "$P" branch --show-current)" = build/add-widget ]; do sleep 0.1; done
  # Another item is ready. It waits: two builds in one checkout would mix.
  work_items append --project "$P" --id mentat:crew:bbbbbbbb --event approved
  work_items append --project "$P" --id mentat:crew:bbbbbbbb --event ticketed --data '{"path":"docs/tickets/pending/other.md","status":"Ready"}'
  mkdir -p "$P/docs/tickets/pending"; printf '# Other\n\n- **Status**: Ready\n- **Item**: `mentat:crew:bbbbbbbb`\n' >"$P/docs/tickets/pending/other.md"
  queue; alive="$(states)"; touch "$SHIM_LOG/go"; wait "$PID" || true
  [ "$alive" = "building ticketed" ]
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
