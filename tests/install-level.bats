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
  make_stub_script systemctl '
u=""; for a in "$@"; do case "$a" in *.timer|*.service) u="$a";; esac; done
case "$*" in
  *is-enabled*) [ -n "$u" ] && [ -f "$HOME/.config/systemd/user/$u" ] ;;
  *) exit 0 ;;
esac'
  make_stub crontab 0 ""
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
  grep -q "^DOCTOR level: 'build' job lvl-build is still enabled" <<<"$output"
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
