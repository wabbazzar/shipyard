#!/usr/bin/env bats
#
# gate-kit-install.bats: what level 1 puts into a project (the gate script, the
# Git hooks and the CI workflow), what it must leave alone, and what doctor says
# about it. The gate script itself is gate-kit.bats.

bats_require_minimum_version 1.5.0

setup() {
  load helpers
  quartet_setup
  quartet_memory_cache_setup
  make_stub systemctl 0
  make_stub crontab 0 ""
  make_stub gh 0
  make_stub claude 0
  SOURCE="$QUARTET_ROOT/kit/gates/shipyard-gates.py"
  KEY="AK""IA""QWERTYUIOPASDFGH"
  P="$BATS_TEST_TMPDIR/projects/app"
  mkdir -p "$P"
  printf '# app\n' >"$P/README.md"
  _git_init_repo "$P"
  O="$BATS_TEST_TMPDIR/origin.git"
  git init -q --bare -b main "$O"
  git -C "$P" remote add origin "$O"
  git -C "$P" push -q origin main
  HOOKS="$(cd "$P/.git" && pwd -P)/shipyard-hooks"
}

inst() {
  run env QUARTET_DIR="$QUARTET_ROOT" QUARTET_EVENTS_DIR="$EVENTS_DIR" \
    QUARTET_NOTIFY_CMD="$NOTIFY_CMD" bash "$QUARTET_ROOT/install.sh" --project "$P" "$@"
}
ok() { echo "$output"; [ "$status" -eq 0 ]; }
refused() { echo "$output"; [ "$status" -eq 2 ] && [[ "$output" == *"$1"* ]]; }
doctor_says() { inst --doctor; echo "$output"; [ "$status" -eq 1 ] && grep -qF -- "DOCTOR gate kit: $1" <<<"$output"; }

put() { mkdir -p "$(dirname "$P/$1")"; printf '%s\n' "$2" >"$P/$1"; }
hook() { mkdir -p "$(dirname "$1")"; printf '#!/bin/sh\n%s\n' "$2" >"$1"; chmod +x "$1"; }
commit() { git -C "$P" add -A && git -C "$P" commit -q -m "$1"; }
commands() { put .agents/config.toml $'project_name = "app"\n\n[release]\ntypecheck = "true"\ntest_cmd = "'"${1:-true}"$'"\n\n[install]\nlevel = 1'; }
everything() { find "$P" -path "$P/.git/objects" -prune -o -type f -print -o -type l -print | sort; }

@test "level 1 installs the script, the hooks and the workflow, and doctor is clean" {
  commands
  inst; ok
  cmp "$SOURCE" "$P/scripts/shipyard-gates.py"
  [ "$(git -C "$P" config core.hooksPath)" = "$HOOKS" ]
  local name
  for name in pre-commit commit-msg pre-push; do
    [ -x "$HOOKS/$name" ]
    [ "$(wc -l <"$HOOKS/$name")" -le 3 ]
  done
  grep -q 'scripts/shipyard-gates.py ci' "$P/.github/workflows/shipyard-gates.yml"
  grep -q 'fetch-depth: 0' "$P/.github/workflows/shipyard-gates.yml"
  grep -qF 'branches: ["main"]' "$P/.github/workflows/shipyard-gates.yml"
  ! grep -q '__' "$P/.github/workflows/shipyard-gates.yml" || false
  python3 "$SOURCE" -h >/dev/null
  inst --doctor; ok
  # What it installed passes its own strictest scan.
  commit "install"
  ( cd "$P" && python3 scripts/shipyard-gates.py secrets --tree --profile public )
}

@test "a second install changes nothing" {
  commands
  inst; ok
  commit "install"
  local before; before="$(cat "$P/.git/config"; ls -l "$HOOKS" "$P/scripts")"
  inst; ok
  [ -z "$(git -C "$P" status --porcelain)" ]
  [ "$before" = "$(cat "$P/.git/config"; ls -l "$HOOKS" "$P/scripts")" ]
}

@test "real commits and pushes go through the gates" {
  commands
  inst; ok
  commit "install"
  run git -C "$P" push origin main; ok
  put bad.txt "$KEY"
  git -C "$P" add bad.txt
  put bad.txt clean
  run git -C "$P" commit -m "add"
  echo "$output"
  [ "$status" -ne 0 ]
  [[ "$output" == *"LEAK [aws-key] bad.txt:1"* && "$output" != *"$KEY"* ]]
  # `git commit <path>` builds a second index; that one is scanned.
  put bad.txt "$KEY"
  put README.md changed
  run git -C "$P" commit -m "only the readme" README.md; ok
  run git -C "$P" commit -m "only the bad file" bad.txt
  [ "$status" -ne 0 ]
  git -C "$P" rm -qf bad.txt
  put src/a.py one && git -C "$P" add -A
  run git -C "$P" commit -m "fix: no test"
  [ "$status" -ne 0 ]
  [[ "$output" == *"No-test:"* ]]
  run git -C "$P" commit -m $'fix: no test\n\nNo-test: a fixture'; ok
  commands "exit 1"
  run git -C "$P" push origin main
  echo "$output"
  [ "$status" -ne 0 ]
  [[ "$output" == *"test_cmd failed with exit code 1"* ]]
}

@test "level 0 and an unset level install none of this" {
  put .agents/config.toml 'project_name = "app"'
  local role
  for role in release build medic scribe; do put ".agents/$role.md" x; done
  commit "config"
  local before; before="$(cat "$P/.git/config")"
  for args in "" "--level 0"; do
    # shellcheck disable=SC2086
    inst $args; ok
    [[ "$output" != *"gates: commit"* ]]
    [ "$before" = "$(cat "$P/.git/config")" ]
    [ ! -e "$HOOKS" ]
    [ ! -e "$P/scripts" ]
    [ ! -e "$P/.github" ]
    inst --doctor
    [[ "$output" != *"gate kit"* ]]
    inst --uninstall; ok
    [[ "$output" != *"gate"*"hooks"* ]]
    git -C "$P" reset -q --hard && git -C "$P" clean -qfd
  done
}

@test "a dry run writes nothing" {
  commands
  commit "config"
  local before; before="$(everything; cat "$P/.git/config")"
  inst --dry-run; ok
  [[ "$output" == *"would write"*"shipyard-gates.py"* ]]
  [ "$before" = "$(everything; cat "$P/.git/config")" ]
  inst; ok
  before="$(everything; cat "$P/.git/config")"
  inst --uninstall --dry-run; ok
  [ "$before" = "$(everything; cat "$P/.git/config")" ]
}

# ---------------------------------------------------------------------------
# Hooks the project already has
# ---------------------------------------------------------------------------

# guard: the pre-push guard several projects have: a link to a script outside
# the repository that finds its own files through the link, reads the push list
# and refuses a branch called main.
guard() {
  hook "$BATS_TEST_TMPDIR/hub/hooks/pre-push" '
d="$(dirname "$(readlink -f "$0")")"; [ -f "$d/../config" ] || { echo "guard lost its config"; exit 9; }
{ printf "<%s>" "$0" "$@"; echo; env | grep -c "^GIT_DIR="; cat; } >"$d/../seen"
! grep -q " refs/heads/main " "$d/../seen" || { echo "guard: not to main"; exit 1; }'
  touch "$BATS_TEST_TMPDIR/hub/config"
  ln -s "$BATS_TEST_TMPDIR/hub/hooks/pre-push" "$P/.git/hooks/pre-push"
}

@test "an existing .git/hooks/pre-push keeps running, with the same arguments and input" {
  commands
  commit "config"
  guard
  local link; link="$(ls -l "$P/.git/hooks/pre-push")"
  git -C "$P" push -q origin main:before main:two
  local seen; seen="$(sed 's/before/NAME/' "$BATS_TEST_TMPDIR/hub/seen")"
  rm "$BATS_TEST_TMPDIR/hub/seen"
  inst; ok
  [ "$link" = "$(ls -l "$P/.git/hooks/pre-push")" ]
  git -C "$P" push -q origin :two
  run git -C "$P" push origin main:after_1 main:two; ok
  [ "$seen" = "$(sed 's/after_1/NAME/' "$BATS_TEST_TMPDIR/hub/seen")" ]
  # Its refusal still refuses.
  commit "install"
  run git -C "$P" push origin main
  echo "$output"
  [ "$status" -ne 0 ]
  [[ "$output" == *"guard: not to main"* ]]
  # And the gate runs after it.
  put bad.txt "$KEY" && git -C "$P" add bad.txt && git -C "$P" -c core.hooksPath=/dev/null commit -qm add
  run git -C "$P" push origin main:three
  [ "$status" -ne 0 ]
  [[ "$output" == *"LEAK [aws-key] bad.txt:1"* ]]
  inst --doctor; ok
}

@test "the guard also runs for a push with nothing in it, and from a linked worktree" {
  commands
  inst; ok
  commit "install"
  git -C "$P" push -q origin main
  guard
  git -C "$P" push -q origin main
  [ "$(wc -l <"$BATS_TEST_TMPDIR/hub/seen")" -eq 2 ]
  git -C "$P" worktree add -q -b side "$BATS_TEST_TMPDIR/linked tree"
  cd "$BATS_TEST_TMPDIR/linked tree"
  [ -f .git ]
  printf '%s\n' "$KEY" >bad.txt && git add bad.txt
  run git commit -m "add"
  [ "$status" -ne 0 ]
  [[ "$output" == *"LEAK [aws-key] bad.txt:1"* ]]
  git rm -qf bad.txt
  git commit -q --allow-empty -m "side work"
  run git push origin side:main
  [ "$status" -ne 0 ]
  [[ "$output" == *"guard: not to main"* ]]
  run git push origin side; ok
}

@test "installing from a linked worktree sets up the shared repository" {
  commands
  commit "config"
  git -C "$P" worktree add -q -b side "$BATS_TEST_TMPDIR/linked"
  P="$BATS_TEST_TMPDIR/linked"
  inst; ok
  [ -f "$P/scripts/shipyard-gates.py" ]
  [ -x "$HOOKS/pre-push" ]
  [ "$(git -C "$P" config core.hooksPath)" = "$HOOKS" ]
  # The branch of this worktree is not the trunk.
  grep -qF 'branches: ["main"]' "$P/.github/workflows/shipyard-gates.yml"
  inst --doctor; ok
}

@test "a repository whose .git is a file, such as a submodule, works too" {
  P="$BATS_TEST_TMPDIR/projects/split"
  mkdir "$BATS_TEST_TMPDIR/git dirs"
  git init -q -b main --separate-git-dir "$BATS_TEST_TMPDIR/git dirs/split" "$P"
  commands
  hook "$BATS_TEST_TMPDIR/git dirs/split/hooks/post-commit" 'echo ran >>post-commit.log'
  inst; ok
  [ -x "$BATS_TEST_TMPDIR/git dirs/split/shipyard-hooks/pre-push" ]
  commit "install"
  [ -s "$P/post-commit.log" ]
  put bad.txt "$KEY" && git -C "$P" add bad.txt
  run git -C "$P" commit -m "add"
  [ "$status" -ne 0 ]
  inst --doctor; ok
}

@test "every other hook in .git/hooks keeps running; doctor reports one added later" {
  commands
  hook "$P/.git/hooks/post-commit" 'echo "ran $0" >>"$GIT_DIR/../post-commit.log" 2>/dev/null || echo ran >>post-commit.log'
  hook "$P/.git/hooks/pre-commit" 'git add generated.txt'
  # No #! line: git runs such a hook with sh.
  printf 'echo "$1" >>msg.log\n' >"$P/.git/hooks/commit-msg" && chmod +x "$P/.git/hooks/commit-msg"
  printf 'exit 1\n' >"$P/.git/hooks/pre-merge-commit"   # not executable: never ran
  inst; ok
  put generated.txt fine
  commit "install"
  [ -s "$P/post-commit.log" ]
  [ -s "$P/msg.log" ]
  [ ! -e "$HOOKS/pre-merge-commit" ]
  # The scan sees what the project's own pre-commit hook staged.
  put generated.txt "$KEY"
  put other.txt x && git -C "$P" add other.txt
  run git -C "$P" commit -m "generated"
  echo "$output"
  [ "$status" -ne 0 ]
  [[ "$output" == *"LEAK [aws-key] generated.txt:1"* ]]
  hook "$P/.git/hooks/post-merge" 'true'
  doctor_says ".git/hooks/post-merge"
  inst; ok
  inst --doctor; ok
}

@test "core.hooksPath that names the standard folder counts as unset, and comes back on uninstall" {
  commands
  guard
  git -C "$P" config core.hooksPath "$P/.git/hooks"
  inst; ok
  [ "$(git -C "$P" config core.hooksPath)" = "$HOOKS" ]
  commit "install"
  run git -C "$P" push origin main
  [[ "$output" == *"guard: not to main"* ]]
  inst --uninstall; ok
  [ "$(git -C "$P" config core.hooksPath)" = "$P/.git/hooks" ]
  [ ! -e "$HOOKS" ]
  [ -L "$P/.git/hooks/pre-push" ]
}

@test "a project with its own .githooks is left alone, and doctor checks that they call the scan" {
  commands
  hook "$P/.githooks/pre-commit" 'true'
  hook "$P/.githooks/pre-push" 'bash scripts/check.sh "$@"'
  git -C "$P" config core.hooksPath .githooks
  local before; before="$(cat "$P/.git/config" "$P"/.githooks/*)"
  inst; ok
  [[ "$output" == *"shipyard-gates.py commit"* ]]
  [ "$before" = "$(cat "$P/.git/config" "$P"/.githooks/*)" ]
  [ ! -e "$HOOKS" ]
  [ -f "$P/scripts/shipyard-gates.py" ]
  doctor_says "pre-commit"
  doctor_says "pre-push"
  hook "$P/.githooks/pre-commit" '# scripts/shipyard-gates.py is only mentioned here'
  doctor_says "pre-commit"
  hook "$P/.githooks/pre-commit" '[ $# -eq 0 ] && python3 scripts/shipyard-gates.py commit || exit $?'
  # Through a script of the project counts too, however the hook writes its path.
  put scripts/check.sh 'python3 "$(dirname "$0")/shipyard-gates.py" push "$@"'
  local way
  for way in 'bash scripts/check.sh "$@"' '"$ROOT/scripts/check.sh" "$@"' '"${ROOT}/scripts/check.sh" "$@"' \
    'exec "$(git rev-parse --show-toplevel)/scripts/check.sh" "$@"' '"$(dirname "$0")/../scripts/check.sh" "$@"'; do
    hook "$P/.githooks/pre-push" "$way"
    inst --doctor; ok
  done
  hook "$P/.githooks/pre-push" '"$ROOT/scripts/other.sh" "$@"'
  doctor_says "pre-push"
}

@test "a project with simple-git-hooks manages its own hooks, however that is configured" {
  commands
  put package.json '{"name": "app", "simple-git-hooks": {"pre-commit": "npm test"}}'
  hook "$P/.git/hooks/pre-commit" 'npm test'
  inst; ok
  [ -z "$(git -C "$P" config core.hooksPath)" ]
  [ ! -e "$HOOKS" ]
  [[ "$output" == *"manages its own hooks"*"pre-commit: python3 scripts/shipyard-gates.py commit"* ]]
  doctor_says "pre-commit"
  # What simple-git-hooks writes once the lines are in its settings.
  hook "$P/.git/hooks/pre-commit" $'if [ "$SKIP_SIMPLE_GIT_HOOKS" = "1" ]; then exit 0; fi\n\npython3 scripts/shipyard-gates.py commit || exit $?'
  hook "$P/.git/hooks/pre-push" $'python3 scripts/shipyard-gates.py push "$@" || exit $?'
  inst --doctor; ok

  # The dependency alone, or the word somewhere else, is not a configuration.
  put package.json '{"name": "app", "devDependencies": {"simple-git-hooks": "2.14.0"}, "scripts": {"prepare": "simple-git-hooks"}}'
  inst; ok
  [ "$(git -C "$P" config core.hooksPath)" = "$HOOKS" ]
  # Added after the install: it would write into Shipyard's folder, so that goes away.
  local name
  for name in .simple-git-hooks.cjs simple-git-hooks.json; do
    put "$name" '{}'
    inst; ok
    [ -z "$(git -C "$P" config core.hooksPath)" ]
    [ ! -e "$HOOKS" ]
    rm "$P/$name"
    inst; ok
    [ "$(git -C "$P" config core.hooksPath)" = "$HOOKS" ]
  done
  # The setting still has the last word, and a broken package.json is not a reason to stop.
  put .simple-git-hooks.js 'module.exports = {}'
  put package.json '{"name": '
  put .agents/config.toml "$(cat "$P/.agents/config.toml")"$'\n\n[gates]\nhooks = "managed"'
  inst; ok
  [ "$(git -C "$P" config core.hooksPath)" = "$HOOKS" ]
}

@test "husky is left alone, before and after npm install has set it up" {
  commands
  put .husky/pre-commit 'npm test'
  inst; ok
  [ -z "$(git -C "$P" config core.hooksPath)" ]
  doctor_says "pre-commit"
  mkdir -p "$P/.husky/_"
  hook "$P/.husky/_/pre-commit" '. "$(dirname "$0")/h"'
  hook "$P/.husky/_/pre-push" '. "$(dirname "$0")/h"'
  git -C "$P" config core.hooksPath .husky/_
  inst; ok
  [ "$(git -C "$P" config core.hooksPath)" = ".husky/_" ]
  doctor_says "pre-commit"
  put .husky/pre-commit 'python3 scripts/shipyard-gates.py commit'
  put .husky/pre-push 'python3 scripts/shipyard-gates.py push "$@"'
  inst --doctor; ok
  # Removing the script would now block every commit, so it stays.
  inst --uninstall; ok
  [ -f "$P/scripts/shipyard-gates.py" ]
  [[ "$output" == *"kept"*".husky/pre-commit"* ]]
  rm -r "$P/.husky/pre-commit" "$P/.husky/pre-push"
  inst --uninstall; ok
  [ ! -e "$P/scripts/shipyard-gates.py" ]
}

@test '[gates] hooks = "project" keeps the installer out; "managed" takes over and runs the old hooks' {
  commands
  hook "$P/.githooks/pre-commit" 'echo old-hook-ran >>old.log'
  git -C "$P" config core.hooksPath .githooks
  put .agents/config.toml "$(cat "$P/.agents/config.toml")"$'\n\n[gates]\nhooks = "managed"'
  inst; ok
  [ "$(git -C "$P" config core.hooksPath)" = "$HOOKS" ]
  commit "install"
  grep -q old-hook-ran "$P/old.log"
  inst --doctor; ok
  fixture_replace_in_place "$P/.agents/config.toml" '^hooks = "managed"' 'hooks = "project"'
  inst; ok
  [ "$(git -C "$P" config core.hooksPath)" = ".githooks" ]
  [ ! -e "$HOOKS" ]
}

@test "a hooks folder that Git finds in an included file is the project's own" {
  commands
  hook "$P/hooks/pre-commit" 'true'
  put .gitconfig $'[core]\n\thooksPath = hooks'
  git -C "$P" config include.path ../.gitconfig
  inst; ok
  [ "$(git -C "$P" config core.hooksPath)" = "hooks" ]
  [ ! -e "$HOOKS" ]
  doctor_says "pre-commit in"
}

@test "an install that cannot point Git at the hooks is not OK and says where to look" {
  commands
  git -C "$P" config extensions.worktreeConfig true
  git -C "$P" config --worktree core.hooksPath elsewhere
  inst
  echo "$output"
  [ "$status" -eq 1 ]
  [[ "$output" == *"NOT RUNNING"*"elsewhere"*"--show-origin"* ]]
  doctor_says "git does not use"
}

@test "with a Git identity policy the managed hooks still run .githooks, and doctor accepts that" {
  commands
  put .shipyard-git-identity.toml $'[git_identity]\nenforce = true\nname = "t"'
  git -C "$P" config user.name t
  git -C "$P" config user.email t@example.com
  git -C "$P" config shipyard.identityEmail t@example.com
  git -C "$P" config core.hooksPath .githooks
  hook "$P/.githooks/pre-commit" 'echo old-hook-ran >>old.log'
  put .agents/config.toml "$(cat "$P/.agents/config.toml")"$'\n\n[gates]\nhooks = "managed"'
  inst; ok
  commit "install"
  grep -q old-hook-ran "$P/old.log"
  inst --doctor; ok
}

@test "doctor gives the same answer inside a crew run that may not commit" {
  commands
  inst; ok
  export GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=core.hooksPath GIT_CONFIG_VALUE_0="$QUARTET_ROOT/agents/lib/report-only-hooks"
  inst --doctor; ok
}

# ---------------------------------------------------------------------------
# CI
# ---------------------------------------------------------------------------

@test "a workflow that already runs the gates is never rewritten and no second one appears" {
  commands
  put .github/workflows/checks.yaml $'on: push\njobs:\n  a:\n    steps:\n      - run: python3 scripts/shipyard-gates.py ci'
  local before; before="$(cat "$P/.github/workflows/checks.yaml")"
  inst; ok
  [ "$before" = "$(cat "$P/.github/workflows/checks.yaml")" ]
  [ ! -e "$P/.github/workflows/shipyard-gates.yml" ]
  # It names what is left to commit, and only that.
  [[ "$output" == *"CI needs"*"scripts/shipyard-gates.py"* && "$output" != *"shipyard-gates.yml"* ]]
  commit "install"
  inst; ok
  [[ "$output" != *"CI needs"* ]]
  inst --doctor; ok
}

@test "the installed workflow belongs to the project; a workflow that runs no gates does not count" {
  commands
  put .github/workflows/deploy.yml $'on: push\n# scripts/shipyard-gates.py runs elsewhere'
  git -C "$P" branch -q -m trunk/one
  inst; ok
  grep -qF 'branches: ["trunk/one"]' "$P/.github/workflows/shipyard-gates.yml"
  put .github/workflows/shipyard-gates.yml "$(cat "$P/.github/workflows/shipyard-gates.yml")"$'\n# mine'
  inst; ok
  tail -1 "$P/.github/workflows/shipyard-gates.yml" | grep -qx '# mine'
  rm "$P/.github/workflows/shipyard-gates.yml"
  doctor_says "no workflow"
}

@test "the workflow names the trunk: by its usual name from a topic branch, and before the first commit" {
  commands
  git -C "$P" switch -q -c topic
  inst; ok
  grep -qF 'branches: ["main"]' "$P/.github/workflows/shipyard-gates.yml"
  rm -rf "$P/.git" "$P/.github"
  git -C "$P" init -q -b master
  inst; ok
  grep -qF 'branches: ["master"]' "$P/.github/workflows/shipyard-gates.yml"
  rm -r "$P/.github"
  put .agents/config.toml "$(printf 'branch = "release/1"\n'; cat "$P/.agents/config.toml")"
  inst; ok
  grep -qF 'branches: ["release/1"]' "$P/.github/workflows/shipyard-gates.yml"
}

@test "the workflow runs the real command line" {
  commands
  inst; ok
  commit "install"
  local line; line="$(sed -n 's/^ *run: \(python3 scripts.*\)/\1/p' "$P/.github/workflows/shipyard-gates.yml")"
  [ -n "$line" ]
  run env BASE="$(git -C "$P" rev-parse HEAD~1)" bash -c "cd '$P' && $line"; ok
}

# ---------------------------------------------------------------------------
# Refusals, drift and removal
# ---------------------------------------------------------------------------

@test "a bad [gates] value or a folder that is not the top of a repository is refused before any write" {
  local bad
  for bad in 'profile = "secret"' 'hooks = "yes"' 'allow = "x"'; do
    commands
    put .agents/config.toml "$(cat "$P/.agents/config.toml")"$'\n\n[gates]\n'"$bad"
    git -C "$P" add -A && git -C "$P" commit -q --allow-empty -m config
    inst; refused "[gates] ${bad%% *}"
    [ -z "$(git -C "$P" status --porcelain)" ]
  done
  local top="$P"
  P="$top/packages/web"; mkdir -p "$P"
  inst --level 1; refused "top folder"
  [ ! -e "$P/scripts" ]
  P="$BATS_TEST_TMPDIR/plain"; mkdir -p "$P"
  inst --level 1; refused "git init"
  commands
  doctor_says "$P has no Git repository"
}

@test "doctor reports a changed copy, a changed hook and hooks that git no longer uses" {
  commands
  inst; ok
  printf '# local edit\n' >>"$P/scripts/shipyard-gates.py"
  doctor_says "scripts/shipyard-gates.py differs"
  rm "$P/scripts/shipyard-gates.py"
  doctor_says "scripts/shipyard-gates.py is missing"
  inst; ok
  printf '#!/bin/sh\nexit 0\n' >"$HOOKS/pre-commit"
  doctor_says "pre-commit"
  inst; ok
  chmod -x "$HOOKS/pre-push"
  doctor_says "pre-push"
  inst; ok
  git -C "$P" config --unset core.hooksPath
  doctor_says "git does not use"
  inst; ok
  inst --doctor; ok
}

@test "a repository that was moved gets its hooks back from the next install" {
  commands
  guard
  inst; ok
  mv "$P" "$BATS_TEST_TMPDIR/projects/moved app"
  P="$BATS_TEST_TMPDIR/projects/moved app"
  doctor_says "git does not use"
  inst; ok
  inst --doctor; ok
  commit "install"
  run git -C "$P" push origin main
  [ "$status" -ne 0 ]
  [[ "$output" == *"guard: not to main"* ]]
}

@test "going down to level 0 and uninstalling both remove the gates and nothing else" {
  commands
  guard
  put scripts/own.sh mine
  commit "before"
  local before; before="$(cat "$P/.git/config")"
  local way
  for way in "--level 0" "--uninstall"; do
    inst --level 1; ok
    [ -e "$HOOKS" ]
    # shellcheck disable=SC2086
    inst $way; ok
    [ "$before" = "$(cat "$P/.git/config")" ]
    [ ! -e "$HOOKS" ]
    [ ! -e "$P/scripts/shipyard-gates.py" ]
    [ ! -e "$P/.github" ]
    [ -f "$P/scripts/own.sh" ]
    [ -L "$P/.git/hooks/pre-push" ]
  done
}

@test "removal keeps what the project changed, and the script a kept workflow needs" {
  commands
  inst; ok
  put .github/workflows/shipyard-gates.yml "$(cat "$P/.github/workflows/shipyard-gates.yml")"$'\n# mine'
  hook "$HOOKS/post-merge" 'echo someone put this here'
  inst --uninstall; ok
  [ -f "$P/.github/workflows/shipyard-gates.yml" ]
  [ -f "$P/scripts/shipyard-gates.py" ]
  [ -f "$HOOKS/post-merge" ]
  [ -z "$(git -C "$P" config core.hooksPath)" ]
  [[ "$output" == *"kept"*"shipyard-gates.yml"* ]]
}

@test "an install that stopped halfway is finished by the next one" {
  commands
  guard
  mkdir -p "$HOOKS" && printf 'half' >"$HOOKS/shipyard-gates.py"
  inst; ok
  cmp "$SOURCE" "$HOOKS/shipyard-gates.py"
  inst --doctor; ok
}

@test "an install on GitHub says how commits land, and what that needs" {
  commands
  inst; ok
  [[ "$output" != *"shipyard-gates.py land"* ]]
  git -C "$P" remote set-url origin https://github.com/owner/app.git
  inst; ok
  [[ "$output" == *"shipyard-gates.py land"* && "$output" != *"NOTE: that needs gh"* ]]
  rm "$SHIM_BIN/gh"
  local dir tools="$BATS_TEST_TMPDIR/tools"; mkdir "$tools"
  for dir in ${PATH//:/ }; do for tool in "$dir"/*; do
    [ "${tool##*/}" = "gh" ] || [ -e "$tools/${tool##*/}" ] || ln -s "$tool" "$tools/" 2>/dev/null || true; done; done
  PATH="$tools" inst; ok
  [[ "$output" == *"NOTE: that needs gh 2.40"* ]]
}

@test "the installer and the gate script agree on what is GitHub" {
  commands
  make_stub_script ssh 'case "$*" in "-G -- github-work") echo "hostname github.com" ;; "-G -- "*) echo "hostname $3" ;; *) exit 255 ;; esac'
  local address
  for address in git@github.com:owner/app.git https://GitHub.com/owner/app git@github-work:owner/app.git ssh://git@ssh.github.com:443/owner/app.git; do
    git -C "$P" remote set-url origin "$address"
    inst; ok
    [[ "$output" == *"shipyard-gates.py land"* ]]
  done
  for address in git@gitlab.com:owner/app.git https://example.org/github.com/app.git /srv/github.com/owner/app.git; do
    git -C "$P" remote set-url origin "$address"
    inst; ok
    [[ "$output" != *"shipyard-gates.py land"* ]]
  done
}

@test "settings that git ignores are named by the installer and by doctor, because CI has none" {
  commands
  put .gitignore '.agents/'
  inst; ok
  [[ "$output" == *"git ignores .agents/config.toml (.gitignore:1:.agents/)"*"git add -f .agents/config.toml"* ]]
  doctor_says "git ignores .agents/config.toml (.gitignore:1:.agents/)"
  # Tracked all the same: then CI has it.
  git -C "$P" add -f .agents/config.toml
  inst; ok
  [[ "$output" != *"git ignores"* ]]
  inst --doctor; ok
  # The folder is ignored, this file is not.
  git -C "$P" rm -q --cached .agents/config.toml
  put .gitignore $'.agents/*\n!.agents/config.toml'
  inst; ok
  [[ "$output" != *"git ignores"* && "$output" == *"CI needs"*".agents/config.toml"* ]]
  inst --doctor; ok
  # No gates, no CI that could miss them.
  put .gitignore '.agents/'
  put .agents/config.toml $'project_name = "app"\n\n[install]\nlevel = 0'
  inst; ok
  [[ "$output" != *"git ignores"* ]]
  inst --doctor; ok
}

@test "missing commands are named at install time" {
  inst --level 1; ok
  [[ "$output" == *"test_cmd"*"typecheck"* ]]
  commands
  inst; ok
  [[ "$output" != *"every push is blocked"* ]]
}
