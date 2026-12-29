#!/usr/bin/env bats
#
# install-level.bats: `[install] level` in the installer, doctor, status and
# the skill relinker. What a level does inside a crew run is crew-level.bats.

bats_require_minimum_version 1.5.0

setup() {
  load helpers
  quartet_setup
  quartet_memory_cache_setup
  UNITS="$HOME/.config/systemd/user"
  RUNNING="$HOME/running"   # what the scheduler stubs have loaded
  mkdir -p "$RUNNING"
  make_stub_script systemctl '
units=(); for a in "$@"; do case "$a" in *.timer|*.service) units+=("$a");; esac; done
case "$*" in
  *is-enabled*|*is-active*) [ -e "$HOME/running/${units[0]:-none}" ]; exit ;;
esac
[ ! -e "$HOME/no-bus" ] || { echo "Failed to connect to bus" >&2; exit 1; }
case "$*" in
  *"enable --now"*|*" start "*) for u in "${units[@]}"; do : >"$HOME/running/$u"; done ;;
  *"disable --now"*|*" stop "*) for u in "${units[@]}"; do rm -f "$HOME/running/$u"; done ;;
esac
exit 0'
  make_stub_script crontab 'case "${1:-}" in -l) cat "$HOME/crontab" 2>/dev/null ;; -) cat >"$HOME/crontab" ;; esac'
  make_stub gh 0
  make_stub claude 0
}

inst() {
  run env QUARTET_DIR="$QUARTET_ROOT" QUARTET_EVENTS_DIR="$EVENTS_DIR" \
    QUARTET_NOTIFY_CMD="$NOTIFY_CMD" bash "$QUARTET_ROOT/install.sh" --project "$P" "$@"
}

ok() { echo "$output"; [ "$status" -eq 0 ]; }

bare_repo() {
  P="$BATS_TEST_TMPDIR/projects/bare"
  mkdir -p "$P"
  printf '# bare\n' >"$P/README.md"
  _git_init_repo "$P"
}

crew_project() { P="$(make_fixture_project lvl clean-install.toml)"; }

# The same on macOS: jobs are LaunchAgents.
use_launchd() {
  export SHIPYARD_SCHEDULER=launchd
  UNITS="$HOME/Library/LaunchAgents"
  make_stub_script launchctl '
job="${*: -1}"; job="${job##*/}"; job="${job#com.shipyard.}"; job="${job%.plist}"
case "$1" in
  print) [ -e "$HOME/running/$job" ] ;;
  bootstrap) : >"$HOME/running/$job" ;;
  bootout) rm -f "$HOME/running/$job" ;;
  *) exit 0 ;;
esac'
  make_stub plutil 0
}

# Everything an install may change, as one value to compare.
snapshot() {
  git -C "$P" status --porcelain --untracked-files=all
  find "$P/.agents" "$P/.claude" "$UNITS" "$HOME/.config/shipyard" "$HOME/crontab" -type f -exec cksum {} + 2>/dev/null | sort
  ls "$RUNNING"
}

crew_timers() { ls "$UNITS" 2>/dev/null | sed -n 's/\.timer$//p' | sort | paste -sd, -; }

# A PATH with the tools a level 0 to 2 install may use, and nothing else.
no_crew_tools_path() {
  local dir="$BATS_TEST_TMPDIR/tools" tool path
  mkdir -p "$dir"
  for tool in bash sh env cat sed awk grep tr sort uniq head tail wc cut paste mktemp mkdir rm mv cp ln ls \
      chmod cmp diff dirname basename readlink date id uname find xargs touch stat git jq python3 python3.11 \
      python3.12 python3.13 sha256sum timeout; do
    path="$(command -v "$tool" 2>/dev/null)" && ln -sf "$path" "$dir/$tool"
  done
  printf '%s\n' "$dir"
}

@test "level 1 installs a bare repository in one command, without gh, claude or a scheduler" {
  bare_repo
  local tools; tools="$(no_crew_tools_path)"
  run env PATH="$tools" QUARTET_DIR="$QUARTET_ROOT" "$tools/bash" "$QUARTET_ROOT/install.sh" --project "$P" --level 1
  ok
  grep -Fxq 'project_name = "bare"' "$P/.agents/config.toml"
  grep -Fxq 'level = 1' "$P/.agents/config.toml"
  [ -f "$P/.agents/gates.md" ]
  [ -L "$P/.claude/skills/bugfix" ]
  ! grep -q '^\[names\]' "$P/.agents/config.toml"
  [ -z "$(crew_timers)" ]
  run env PATH="$tools" QUARTET_DIR="$QUARTET_ROOT" "$tools/bash" "$QUARTET_ROOT/install.sh" --project "$P" --doctor
  ok
}

@test "a bare repository without --level is still refused" {
  bare_repo
  inst
  [ "$status" -eq 2 ]
  [[ "$output" == *"config not found"* ]]
}

@test "dry-run on a bare repository writes nothing" {
  bare_repo
  inst --level 0 --dry-run
  ok
  [ -z "$(git -C "$P" status --porcelain)" ]
  [ ! -e "$P/.agents" ]
}

@test "installing the same level twice changes nothing the second time" {
  bare_repo
  inst --level 0; ok
  git -C "$P" add -A; git -C "$P" commit -qm "installed"
  inst; ok
  [ -z "$(git -C "$P" status --porcelain)" ]
}

@test "each crew level schedules exactly its roles" {
  crew_project
  inst --level 3; ok
  [ "$(crew_timers)" = "lvl-design,lvl-medic,lvl-release" ]
  inst --doctor; ok
  inst --level 4; ok
  [ "$(crew_timers)" = "lvl-build,lvl-design,lvl-medic,lvl-release,lvl-scribe" ]
  inst --level 5; ok
  [ "$(crew_timers)" = "lvl-build,lvl-design,lvl-medic,lvl-release,lvl-scribe" ]
  inst --doctor; ok
}

@test "[install] agents narrows the crew, and --agents is refused next to a level" {
  crew_project
  printf '\n[install]\nlevel = 4\nagents = ["scribe"]\n' >>"$P/.agents/config.toml"
  inst; ok
  [ "$(crew_timers)" = "lvl-scribe" ]
  inst --agents build
  [ "$status" -eq 2 ]
  [[ "$output" == *"[install] agents"* ]]
}

@test "lowering the level removes the jobs it no longer runs" {
  crew_project
  inst --level 5; ok
  inst --level 3; ok
  [ "$(crew_timers)" = "lvl-design,lvl-medic,lvl-release" ]
  [ ! -e "$UNITS/lvl-build.service" ]
  inst --level 1; ok
  [ -z "$(crew_timers)" ]
  inst --doctor; ok
}

@test "a key that contradicts the level is refused before anything is written" {
  crew_project
  fixture_replace_in_place "$P/.agents/config.toml" '^\[medic\]$' '[medic]\ncan_merge = true'
  git -C "$P" commit -qam "can_merge"
  inst --level 4
  echo "$output"
  [ "$status" -eq 2 ]
  [[ "$output" == *"can_merge = true"* ]]
  [ -z "$(git -C "$P" status --porcelain)" ]
  [ -z "$(crew_timers)" ]
}

@test "a level install leaves only files worth committing in git status" {
  bare_repo
  inst --level 0; ok
  run git -C "$P" status --porcelain --untracked-files=all
  echo "$output"
  [[ "$output" == *".agents/gates.md"* ]]
  [[ "$output" != *"skills/"* ]]
}

@test "a level outside 0 to 5 is refused" {
  crew_project
  inst --level 6
  [ "$status" -eq 2 ]
  printf '\n[install]\nlevel = "high"\n' >>"$P/.agents/config.toml"
  inst
  [ "$status" -eq 2 ]
  [[ "$output" == *"level must be"* ]]
}

@test "doctor reports a job above the level and a contradicting key" {
  crew_project
  inst --level 5; ok
  fixture_replace_in_place "$P/.agents/config.toml" '^level = 5' 'level = 3'
  fixture_replace_in_place "$P/.agents/config.toml" '^\[medic\]$' '[medic]\ncan_merge = true'
  inst --doctor
  echo "$output"
  [ "$status" -eq 1 ]
  grep -q "^DOCTOR level: 'build' job lvl-build is still installed" <<<"$output"
  grep -q "^DOCTOR level: \[medic\] can_merge = true" <<<"$output"
}

@test "paused changes nothing below level 3" {
  bare_repo
  inst --level 1; ok
  fixture_replace_in_place "$P/.agents/config.toml" '^level = 1' 'level = 1\npaused = true'
  inst; ok
  inst --doctor; ok
}

@test "setting the level keeps the rest of the config byte for byte" {
  crew_project
  fixture_replace_in_place "$P/.agents/config.toml" '^\[install\.timers\]$' \
    '[install]  # who runs here\nlevel = 3   # until the suite is stable\n\n[install.timers]'
  cp "$P/.agents/config.toml" "$BATS_TEST_TMPDIR/before"
  python3 "$QUARTET_ROOT/agents/lib/level.py" set 4 --config "$P/.agents/config.toml"
  run diff "$BATS_TEST_TMPDIR/before" "$P/.agents/config.toml"
  [ "$output" = "$(printf '%s\n' "$(grep -n 'level = 3' "$BATS_TEST_TMPDIR/before" | cut -d: -f1 | sed 's/.*/&c&/')" \
    '< level = 3   # until the suite is stable' '---' '> level = 4   # until the suite is stable')" ]
}

@test "skill updates reach a project that has no crew job" {
  bare_repo
  inst --level 0; ok
  rm "$P/.claude/skills/bugfix"
  run env QUARTET_DIR="$QUARTET_ROOT" bash "$QUARTET_ROOT/scripts/reconcile-skills.sh" --all
  ok
  [ -L "$P/.claude/skills/bugfix" ]
  inst --uninstall; ok
  run env QUARTET_DIR="$QUARTET_ROOT" bash "$QUARTET_ROOT/scripts/reconcile-skills.sh" --all
  ok
  [ ! -e "$P/.claude/skills/bugfix" ]
}

@test "status shows the level and does not count the project's own timers as crew" {
  bare_repo
  inst --level 1; ok
  mkdir -p "$UNITS"
  printf '[Service]\nExecStart=/bin/bash %s/deploy.sh\n' "$P" >"$UNITS/bare-deploy.service"
  printf '[Timer]\n' >"$UNITS/bare-deploy.timer"
  run env QUARTET_DIR="$QUARTET_ROOT" bash "$QUARTET_ROOT/skills/shipyard/shipyard.sh" status --project "$P"
  ok
  [[ "$output" == *"level 1 (gates)"* ]]
  [[ "$output" != *"bare-deploy"* ]]
}

@test "a refused install leaves the level, the jobs and the project as they were" {
  crew_project
  inst --level 5; ok
  local before try; before="$(snapshot)"
  for try in "--level 1 --theme bogus" "--level 3 --theme custom:a,b" "--level 1 --agents build" \
    "--level 1 --wire-shoulder"; do
    inst $try
    echo "$try: $status $output"
    [ "$status" -eq 2 ]
    [ "$(snapshot)" = "$before" ]
  done
  inst --level ""
  [ "$status" -eq 2 ]
  mkdir -p "$HOME/.config/shipyard"; echo broken >"$HOME/.config/shipyard/release-cpu.toml"
  before="$(snapshot)"
  inst --level 3
  [ "$status" -eq 2 ]
  [ "$(snapshot)" = "$before" ]
}

@test "macOS: a schedule launchd cannot run is refused before the level or any job changes" {
  use_launchd; crew_project
  inst --level 5; ok
  fixture_replace_in_place "$P/.agents/config.toml" '^medic   = .*$' 'medic = "Mon *-*-* 06:00:00"'
  local before; before="$(snapshot)"
  inst --level 3
  echo "$output"
  [ "$status" -eq 2 ]
  [ "$(snapshot)" = "$before" ]
}

@test "a refused first install leaves nothing behind, and its dry-run is refused too" {
  local args
  for args in "--agents build" "--theme bogus" "--wire-shoulder"; do
    rm -rf "$BATS_TEST_TMPDIR/projects"; bare_repo
    inst --level 1 $args --dry-run
    [ "$status" -eq 2 ]
    inst --level 1 $args
    [ "$status" -eq 2 ]
    [ -z "$(git -C "$P" status --porcelain)" ]
    [ ! -e "$HOME/.config/shipyard/projects" ]
  done
}

@test "dry-run names every file and job a real run changes" {
  bare_repo
  inst --level 0 --dry-run; ok
  local said="$output" file
  inst --level 0; ok
  while read -r file; do
    case "$file" in *.gitkeep|*/skills/*) continue ;; esac
    grep -qF "$file" <<<"$said" || { echo "dry-run did not mention $file"; return 1; }
  done < <(git -C "$P" status --porcelain --untracked-files=all | cut -c4-)
  grep -qF "$HOME/.config/shipyard/projects" <<<"$said"

  crew_project
  inst --level 4 --wire-shoulder; ok
  inst --level 1 --dry-run; ok
  [[ "$output" == *"would set: [install] level = 1"* ]]
  [[ "$output" == *"would remove: lvl-release-watch"* ]]
  [[ "$output" == *"would remove: $P/.agents/shoulder.env"* ]]
  [ -e "$RUNNING/lvl-release-watch.service" ]
  inst --uninstall --dry-run; ok
  [[ "$output" == *"$HOME/.config/shipyard/projects"* ]]
}

@test "the release critic goes when the level no longer runs release" {
  local scheduler
  for scheduler in systemd launchd; do
    [ "$scheduler" = "systemd" ] || use_launchd
    rm -rf "$BATS_TEST_TMPDIR/projects"; crew_project
    inst --level 3 --wire-shoulder; ok
    ls "$RUNNING" | grep -q 'lvl-release-watch'
    inst --level 1; ok
    ! ls "$RUNNING" "$UNITS" | grep 'lvl-'
    [ ! -e "$P/.agents/shoulder.env" ]
    ! grep -rq critic-queue "$P/.claude" --include='settings*.json'
    inst --doctor; ok
  done
}

@test "doctor names a release critic the level does not run" {
  crew_project
  inst --level 3 --wire-shoulder; ok
  fixture_replace_in_place "$P/.agents/config.toml" '^level = 3' 'level = 4\nagents = ["scribe"]'
  inst --doctor
  echo "$output"
  [ "$status" -eq 1 ]
  grep -q "^DOCTOR level: 'release' job lvl-release-watch is still" <<<"$output"
  inst; ok
  inst --doctor; ok
}

@test "a job that could not be stopped is not reported as removed" {
  crew_project
  inst --level 5; ok
  touch "$HOME/no-bus"
  inst --level 3
  echo "$output"
  [ "$status" -eq 1 ]
  [[ "$output" != *"removed: lvl-build"* ]]
  [ -e "$UNITS/lvl-build.timer" ]
  rm "$HOME/no-bus"
  inst; ok
  [ ! -e "$UNITS/lvl-build.timer" ]
  [ ! -e "$RUNNING/lvl-build.timer" ]
}

@test "lowering the level stops a run that is in progress" {
  crew_project
  inst --level 5; ok
  touch "$RUNNING/lvl-build.service"
  inst --level 3; ok
  [ ! -e "$RUNNING/lvl-build.service" ]
}

@test "exit 3 does not count as a failed job where a level is set" {
  crew_project
  inst; ok
  ! grep -q SuccessExitStatus "$UNITS/lvl-build.service"
  inst --level 4; ok
  grep -Fxq 'SuccessExitStatus=3' "$UNITS/lvl-build.service"
}

@test "a level without a crew leaves the project's own cron job and scripts alone" {
  bare_repo
  mkdir -p "$P/scripts"; echo 'echo mine' >"$P/scripts/bare-build.sh"
  git -C "$P" add -A; git -C "$P" commit -qm "my build"
  echo "0 3 * * * $P/scripts/bare-build.sh" >"$HOME/crontab"
  inst --level 0; ok
  grep -q bare-build.sh "$HOME/crontab"
  [ -f "$P/scripts/bare-build.sh" ]
  inst --doctor; ok
}

@test "a link that could not be made is not reported as an install" {
  bare_repo
  mkdir "$P/.claude"; chmod a-w "$P/.claude"
  inst --level 0
  echo "$output"
  [ "$status" -eq 1 ]
  [[ "$output" == *"install: incomplete"* ]]
}

@test "the last ignore rule survives a .gitignore that has no final newline" {
  bare_repo
  printf '.env' >"$P/.gitignore"
  inst --level 0; ok
  [ "$(head -1 "$P/.gitignore")" = ".env" ]
}

@test "an existing [write_ticket] table is extended however its header is written" {
  local header
  for header in '[write_ticket]  # our conventions' '[ write_ticket ]' '[write_ticket]'; do
    rm -rf "$BATS_TEST_TMPDIR/projects"; bare_repo
    mkdir "$P/.agents"
    printf 'project_name = "bare"\n\n%s\nstyle = "short"\n' "$header" >"$P/.agents/config.toml"
    inst --level 0; ok
    inst --doctor; ok
    [ "$(python3 "$QUARTET_ROOT/agents/lib/level.py" effective --config "$P/.agents/config.toml" |
      jq -r '.write_ticket | "\(.style) \(.lifecycle_dirs)"')" = "short true" ]
  done
}

@test "a config the installer cannot extend is left alone, with the lines to add" {
  bare_repo
  mkdir "$P/.agents"
  printf 'write_ticket.style = "short"\nproject_name = "bare"\n[install]\nlevel = 0\n' >"$P/.agents/config.toml"
  cp "$P/.agents/config.toml" "$BATS_TEST_TMPDIR/before"
  inst
  echo "$output"
  [ "$status" -eq 1 ]
  [[ "$output" == *'lifecycle_dirs = true'* ]]
  cmp "$BATS_TEST_TMPDIR/before" "$P/.agents/config.toml"
}

@test "setting the level keeps Windows line endings and a shared config file" {
  bare_repo
  local shared="$BATS_TEST_TMPDIR/shared.toml"
  printf 'project_name = "bare"\r\n\r\n[install]\r\npaused = false\r\n' >"$shared"
  mkdir "$P/.agents"; ln -s "$shared" "$P/.agents/config.toml"
  python3 "$QUARTET_ROOT/agents/lib/level.py" set 1 --config "$P/.agents/config.toml"
  [ -L "$P/.agents/config.toml" ]
  [ "$(cat -A "$shared")" = "$(printf 'project_name = "bare"^M$\n^M$\n[install]^M$\nlevel = 1^M$\npaused = false^M$')" ]
}

@test "an [install] table the level cannot be written into is refused in plain words" {
  bare_repo
  mkdir "$P/.agents"
  printf 'project_name = "bare"\ninstall = { paused = false }\n' >"$P/.agents/config.toml"
  local args
  for args in "" --dry-run; do
    inst --level 1 $args
    echo "$output"
    [ "$status" -eq 2 ]
    [[ "$output" == *"by hand"* ]]
  done
  [ "$(ls "$P/.agents")" = "config.toml" ]
}

@test "[install] agents without a level is refused, not ignored" {
  crew_project
  printf '\n[install]\nagents = ["scribe"]\n' >>"$P/.agents/config.toml"
  inst
  echo "$output"
  [ "$status" -eq 2 ]
  [[ "$output" == *"[install] agents"*"level"* ]]
  inst --doctor
  grep -q "^DOCTOR level: \[install\] agents" <<<"$output"
}

@test "one checkout owns a project's skill links: the last one installed from" {
  bare_repo
  local other="$BATS_TEST_TMPDIR/other-core"
  mkdir "$other"; cp -R "$QUARTET_ROOT/install.sh" "$QUARTET_ROOT/agents" "$QUARTET_ROOT/skills" "$QUARTET_ROOT/scripts" "$other/"
  inst --level 0; ok
  run env QUARTET_DIR="$other" bash "$other/install.sh" --project "$P"; ok
  run env QUARTET_DIR="$QUARTET_ROOT" bash "$QUARTET_ROOT/scripts/reconcile-skills.sh" --all; ok
  [ "$(readlink "$P/.claude/skills/bugfix")" = "$other/skills/bugfix" ]
  inst --uninstall; ok
  [ ! -s "$HOME/.config/shipyard/projects" ]
}

@test "uninstall finds a project that was installed through another path" {
  bare_repo
  ln -s "$P" "$BATS_TEST_TMPDIR/link"
  run env QUARTET_DIR="$QUARTET_ROOT" bash "$QUARTET_ROOT/install.sh" --project "$BATS_TEST_TMPDIR/link" --level 0; ok
  inst --uninstall; ok
  run env QUARTET_DIR="$QUARTET_ROOT" bash "$QUARTET_ROOT/scripts/reconcile-skills.sh" --all; ok
  [ ! -e "$P/.claude/skills/bugfix" ]
}

@test "status lists every timer of a project that sets no level, as before" {
  crew_project
  mkdir -p "$UNITS"
  printf '[Service]\nExecStart=/bin/bash /x/deploy.sh\n' >"$UNITS/lvl-deploy.service"
  : >"$UNITS/lvl-deploy.timer"
  run env QUARTET_DIR="$QUARTET_ROOT" bash "$QUARTET_ROOT/skills/shipyard/shipyard.sh" status --project "$P"
  ok
  [[ "$output" == *"lvl-deploy"* ]]
}

@test "inspect writes nothing into the Shipyard checkout" {
  local core="$BATS_TEST_TMPDIR/core"
  mkdir -p "$core/agents"
  cp -R "$QUARTET_ROOT/agents/lib" "$core/agents/lib"; cp -R "$QUARTET_ROOT/skills" "$core/skills"
  find "$core" -name __pycache__ -prune -exec rm -rf {} +
  python3 "$core/skills/shipyard/inspect.py" --help >/dev/null
  [ -z "$(find "$core" -name '*.pyc')" ]
}
