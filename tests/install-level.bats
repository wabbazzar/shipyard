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
  # The awk macOS ships takes no newline in a -v value.
  REAL_AWK="$(command -v awk)"
  make_stub_script awk "
for a in \"\$@\"; do case \"\${prev:-} \$a\" in '-v '*\$'\\n'*) echo 'awk: newline in string' >&2; exit 2 ;; esac; prev=\$a; done
exec $REAL_AWK \"\$@\""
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
  ! grep -q '^\[names\]' "$P/.agents/config.toml" || false
  [ -z "$(crew_timers)" ]
  [[ "$output" != *"not shipped yet"* ]]
  run env PATH="$tools" QUARTET_DIR="$QUARTET_ROOT" "$tools/bash" "$QUARTET_ROOT/install.sh" --project "$P" --doctor
  ok
}

@test "a config without a project name is refused with the line to add" {
  bare_repo
  mkdir "$P/.agents"; printf '[write_ticket]\nticket_dir = "docs"\n' >"$P/.agents/config.toml"
  inst --level 1
  echo "$output"
  [ "$status" -eq 2 ]
  [[ "$output" == *"add project_name = \"bare\" as the first line of $P/.agents/config.toml"* ]]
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
    ! ls "$RUNNING" "$UNITS" | grep 'lvl-' || false
    [ ! -e "$P/.agents/shoulder.env" ]
    ! grep -rq critic-queue "$P/.claude" --include='settings*.json' || false
    inst --doctor; ok
  done
}

@test "the release critic is found whatever theme it was installed under, and only in its own project" {
  local scheduler
  for scheduler in systemd launchd; do
    [ "$scheduler" = "systemd" ] || use_launchd
    rm -rf "$BATS_TEST_TMPDIR/projects"; crew_project
    inst --level 3 --wire-shoulder; ok
    # A second checkout of the same project, on its own level.
    cp -R "$P" "$BATS_TEST_TMPDIR/projects/copy"
    P="$BATS_TEST_TMPDIR/projects/copy"; inst --level 0; ok
    ls "$RUNNING" | grep -q 'lvl-release-watch'
    P="$BATS_TEST_TMPDIR/projects/lvl"
    inst --theme spacetime; ok
    inst --wire-shoulder; ok
    [ "$(ls "$RUNNING" | grep -c -- '-watch')" -eq 1 ]
    inst --theme plain; ok
    inst --level 1; ok
    ! ls "$RUNNING" "$UNITS" | grep 'lvl-' || false
    inst --doctor; ok
  done
}

@test "a backup copy beside the critic's unit file is not taken for a critic" {
  local scheduler file
  for scheduler in systemd launchd; do
    [ "$scheduler" = "systemd" ] || use_launchd
    rm -rf "$BATS_TEST_TMPDIR/projects"; crew_project
    inst --level 3 --wire-shoulder; ok
    file="$(ls "$UNITS"/lvl-release-watch.*)"; cp "$file" "$file.bak"
    inst --level 3; ok
    inst --level 1; ok
    [ -e "$file.bak" ]
    inst --doctor; ok
  done
}

@test "uninstall takes the release critic too, and says how to get it back" {
  crew_project
  inst --level 3 --wire-shoulder; ok
  inst --uninstall; ok
  ! ls "$RUNNING" "$UNITS" | grep 'lvl-' || false
  ! grep -rq critic-queue "$P/.claude" --include='settings*.json' || false
  [[ "$output" == *"install.sh --project $P --wire-shoulder)"* ]]
  inst --wire-shoulder; ok
  ls "$RUNNING" | grep -q 'lvl-release-watch'
  inst --level 4; ok
  rm "$UNITS"/lvl-release-watch.*
  inst --uninstall; ok
  [[ "$output" == *"install.sh --project $P)"* ]]
}

@test "a job someone wrote by hand is kept, as before levels" {
  crew_project
  inst; ok
  local level
  for level in "" "--level 4"; do
    printf '[Service]\nWorkingDirectory=%s\nExecStart=/bin/bash %s/agents/release/runner.sh --mode weekly --project %s\n' \
      "$P" "$QUARTET_ROOT" "$P" >"$UNITS/lvl-release-weekly.service"
    printf '[Service]\nWorkingDirectory=%s\nExecStart=/bin/echo agents/release/runner.sh\n' "$P" >"$UNITS/lvl-note.service"
    inst $level; ok
    ls "$UNITS" | grep -Fx lvl-release-weekly.service
    ls "$UNITS" | grep -Fx lvl-note.service
  done
}

@test "a running release critic is restarted, so that it runs at the new level" {
  crew_project
  inst --level 5 --wire-shoulder; ok
  : >"$SHIM_LOG/systemctl.argv"
  inst --level 3; ok
  grep -q 'restart lvl-release-watch.service' "$SHIM_LOG/systemctl.argv"
  rm "$RUNNING/lvl-release-watch.service"
  inst --level 4; ok
  [[ "$output" != *"restarted: lvl-release-watch"* && "$output" == *"not running: lvl-release-watch"* ]]
  use_launchd
  inst --level 5 --wire-shoulder; ok
  : >"$SHIM_LOG/launchctl.argv"
  inst --level 3; ok
  grep -q 'kickstart -k .*com.shipyard.lvl-release-watch' "$SHIM_LOG/launchctl.argv"
  rm "$RUNNING/lvl-release-watch"
  inst --level 4; ok
  [[ "$output" != *"restarted: lvl-release-watch"* && "$output" == *"not running: lvl-release-watch"* ]]
}

@test "critic wiring that cannot work is refused before the level or any job changes" {
  local bad
  for bad in '{ bad' '{"hooks": []}'; do
    rm -rf "$BATS_TEST_TMPDIR/projects"; crew_project
    inst --level 5; ok
    mkdir -p "$P/.claude"; echo "$bad" >"$P/.claude/settings.json"
    local before; before="$(snapshot)"
    for dry in "" --dry-run; do
      inst --level 3 --wire-shoulder $dry
      echo "$output"
      [ "$status" -eq 2 ]
      [[ "$output" == *"$P/.claude/settings.json"* ]]
      [ "$(snapshot)" = "$before" ]
    done
  done
}

@test "critic wiring that fails late leaves an install that says so" {
  crew_project
  ln -s "$BATS_TEST_TMPDIR/elsewhere" "$P/.agents/shoulder.env"
  inst --level 3 --wire-shoulder
  echo "$output"
  [ "$status" -eq 1 ]
  [[ "$output" == *"install: incomplete"* ]]
}

@test "lowering the level removes every hook of the critic, or says that it could not" {
  # Two harnesses: the hook then carries settings in front of the script.
  crew_project
  export XDG_STATE_HOME="$(cd "$BATS_TEST_TMPDIR" && pwd -P)/state" CODEX_HOME="$BATS_TEST_TMPDIR/codex"
  (umask 077; mkdir "$XDG_STATE_HOME"); make_stub codex 0
  printf '\n[shoulder]\nharnesses = ["codex", "claude"]\n' >>"$P/.agents/config.toml"
  inst --level 3 --wire-shoulder; ok
  inst --level 1; ok
  ! grep -rq critic-queue "$P/.claude" --include='settings*.json' || false

  # Beside an entry of the project's own, and in the file that is no longer
  # the one a new hook would go to.
  rm -rf "$BATS_TEST_TMPDIR/projects"; crew_project
  local own='{"permissions":{"allow":["Bash(/x/agents/release/critic-queue.sh:*)"]},"hooks":{"PostToolUse":[{"matcher":"Mine"}]}}'
  mkdir -p "$P/.claude"; echo "$own" >"$P/.claude/settings.json"
  inst --level 3 --wire-shoulder; ok
  git -C "$P" add -f .claude/settings.json; git -C "$P" commit -qm "settings"
  inst --level 1; ok
  [ "$(jq -c . "$P/.claude/settings.json")" = "$own" ]
  inst --level 1; ok
  inst --doctor; ok

  inst --level 3 --wire-shoulder; ok
  chmod a-w "$P"/.claude/settings*.json
  local again
  for again in 1 2; do
    inst --level 1
    echo "$output"
    [ "$status" -eq 1 ]
  done
  inst --doctor
  [ "$status" -eq 1 ]
  [[ "$output" == *"hook"* ]]
  chmod u+w "$P"/.claude/settings*.json
  inst; ok
  inst --doctor; ok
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
  ! grep -q SuccessExitStatus "$UNITS/lvl-build.service" || false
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

@test "a crew level leaves the project's own job alone where the crew has none by that name" {
  crew_project
  mkdir -p "$P/scripts"; echo 'echo mine' >"$P/scripts/lvl-build.sh"
  git -C "$P" add -A; git -C "$P" commit -qm "my build"
  printf '# ── lvl Build ──\n0 3 * * * %s/scripts/lvl-build.sh\n' "$P" >"$HOME/crontab"
  inst --level 3; ok
  [ "$(wc -l <"$HOME/crontab")" -eq 2 ]
  inst --doctor; ok
  inst --level 4
  [ ! -s "$HOME/crontab" ]
}

@test "projects installed at the same moment are all recorded" {
  local i round
  for round in 1 2 3; do
    rm -rf "$HOME/.config/shipyard" "$BATS_TEST_TMPDIR/projects"
    for i in 1 2 3 4 5 6 7 8; do
      P="$BATS_TEST_TMPDIR/projects/p$i"; mkdir -p "$P"; echo x >"$P/README.md"; _git_init_repo "$P"
      env QUARTET_DIR="$QUARTET_ROOT" bash "$QUARTET_ROOT/install.sh" --project "$P" --level 0 >/dev/null 2>&1 3>&- &
    done
    wait
    [ "$(wc -l <"$HOME/.config/shipyard/projects")" -eq 8 ]
  done
}

@test "a project list that cannot be read is kept, and one behind a link stays behind it" {
  local list="$HOME/.config/shipyard/projects"
  bare_repo; inst --level 0; ok
  cp "$list" "$BATS_TEST_TMPDIR/before"
  chmod 000 "$list"
  P="$BATS_TEST_TMPDIR/projects/second"; mkdir "$P"; echo x >"$P/README.md"; _git_init_repo "$P"
  inst --level 0
  echo "$output"
  [ "$status" -eq 1 ]
  [[ "$output" == *"could not write $list"* ]]
  chmod 644 "$list"
  cmp "$BATS_TEST_TMPDIR/before" "$list"
  [ "$(ls "$HOME/.config/shipyard")" = "projects" ]

  mv "$list" "$BATS_TEST_TMPDIR/shared-list"; ln -s "$BATS_TEST_TMPDIR/shared-list" "$list"
  inst; ok
  [ -L "$list" ]
  [ "$(wc -l <"$BATS_TEST_TMPDIR/shared-list")" -eq 2 ]
}

@test "macOS: jobs of a folder with & or a quote in its name are found again" {
  use_launchd
  local name
  for name in 'R&D' "a'b"; do
    rm -rf "$BATS_TEST_TMPDIR/projects"; crew_project
    mv "$P" "$BATS_TEST_TMPDIR/projects/$name"; P="$BATS_TEST_TMPDIR/projects/$name"
    inst --level 5; ok
    ls "$RUNNING" | grep -q 'lvl-build'
    inst --level 1; ok
    ! ls "$RUNNING" "$UNITS" | grep 'lvl-' || false
  done
}

@test "the config survives a step that cannot write it" {
  crew_project
  cp "$P/.agents/config.toml" "$BATS_TEST_TMPDIR/before"
  chmod a-w "$P/.agents/config.toml"
  inst
  echo "$output"
  [ "$status" -eq 1 ]
  [[ "$output" != *"  wrote [write_ticket]"* ]]
  cmp "$BATS_TEST_TMPDIR/before" "$P/.agents/config.toml"

  # A temp folder that fills up: the new text is cut short, and still loads.
  chmod u+w "$P/.agents/config.toml"
  make_stub_script awk "case \"\$*\" in *names*|*write_ticket*) head -n 8 '$P/.agents/config.toml'; exit 2 ;; esac
exec $REAL_AWK \"\$@\""
  inst
  echo "$output"
  [ "$status" -eq 1 ]
  cmp "$BATS_TEST_TMPDIR/before" "$P/.agents/config.toml"

  # A disk that fills up while the first config is written.
  bare_repo
  make_stub_script cat "[ \"\$#\" -ne 1 ] || [ \"\$(<\"\$1\")\" != 'project_name = \"bare\"' ] || { echo 'cat: write error' >&2; exit 1; }
exec $(command -v cat) \"\$@\""
  inst --level 1
  echo "$output"
  [ "$status" -eq 2 ]
  [ ! -e "$P/.agents/config.toml" ]
}

@test "a level the config already has, in whatever spelling, is accepted" {
  local spelled
  for spelled in 'install.level = 1' 'install = { level = 1 }' '[install]\n"level" = 1'; do
    rm -rf "$BATS_TEST_TMPDIR/projects"; bare_repo
    mkdir "$P/.agents"
    printf "$spelled\n" | { [ "${spelled#\[}" = "$spelled" ] && { cat; echo 'project_name = "bare"'; } || { echo 'project_name = "bare"'; cat; }; } >"$P/.agents/config.toml"
    inst --level 1; ok
  done
}

@test "a link that could not be made is not reported as an install" {
  bare_repo
  mkdir "$P/.claude"; chmod a-w "$P/.claude"
  inst --level 0
  echo "$output"
  [ "$status" -eq 1 ]
  [[ "$output" == *"install: incomplete"* ]]
}

@test "an ignore rule is not added where a broader one already covers it" {
  bare_repo
  printf 'data/\n.agents/\n' >"$P/.gitignore"
  inst --level 0 --dry-run; ok
  [[ "$output" == *"would gitignore: .worktrees/"* ]]
  [[ "$output" != *"would gitignore: .agents/shoulder.env"* ]]
  inst --level 0; ok
  [ "$(cat "$P/.gitignore")" = "$(printf 'data/\n.agents/\n.worktrees/')" ]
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
  printf 'project_name = "bare"\r\n\r\n[install]\r\nlevel = 1\r\npaused = false\r\n' | cmp - "$shared"

  crew_project
  mv "$P/.agents/config.toml" "$shared"; ln -s "$shared" "$P/.agents/config.toml"
  inst --level 4; ok
  [ -L "$P/.agents/config.toml" ]
  grep -Fxq 'lifecycle_dirs = true' "$shared"
  grep -Fxq '[names]' "$shared"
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

@test "a project's own skill replaces the shared one for Claude and Codex alike" {
  local own other way
  for own in .claude .agents; do
    other=.agents; [ "$own" = ".claude" ] || other=.claude
    for way in install relink reconcile; do
      rm -rf "$BATS_TEST_TMPDIR/projects"; bare_repo
      inst --level 0; ok
      rm "$P/$own/skills/feature"; mkdir "$P/$own/skills/feature"; echo mine >"$P/$own/skills/feature/SKILL.md"
      inst --doctor
      echo "$output"
      [ "$status" -eq 1 ]
      [[ "$output" == *"DOCTOR skill: "*"git add -f"* ]]
      git -C "$P" add -f "$own/skills/feature"; git -C "$P" commit -qm "a skill of our own"
      inst --doctor
      echo "$output"
      [ "$status" -eq 1 ]
      [[ "$output" == *"DOCTOR skill: "*"$P/$other/skills/feature"* ]]
      case "$way" in
        install) inst --dry-run; ok; [ -L "$P/$other/skills/feature" ]; inst ;;
        relink) inst --relink --dry-run; ok; [ -L "$P/$other/skills/feature" ]; inst --relink ;;
        reconcile) run bash "$QUARTET_ROOT/scripts/reconcile-skills.sh" --project "$P" ;;
      esac
      ok
      [ ! -e "$P/$other/skills/feature" ]
      [ ! -L "$P/$other/skills/feature" ]
      grep -Fxq mine "$P/$own/skills/feature/SKILL.md"
      inst --doctor; ok
    done
  done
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
