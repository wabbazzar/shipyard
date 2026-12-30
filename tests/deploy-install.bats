#!/usr/bin/env bats
#
# deploy-install.bats: how install.sh, doctor and uninstall treat a project's
# [deploy] table. What a deploy itself does is deploy-kit.bats.

bats_require_minimum_version 1.5.0

setup() {
  load helpers
  quartet_setup
  quartet_memory_cache_setup
  UNITS="$HOME/.config/systemd/user"
  WEB="$BATS_TEST_TMPDIR/web"
  mkdir -p "$WEB"
  make_stub_script systemctl '
u=""; for a in "$@"; do case "$a" in *.timer|*.service) u="$a";; esac; done
case "$*" in
  *is-enabled*) [ -f "$HOME/.config/systemd/user/$u" ] && [ ! -f "$HOME/.config/systemd/user/$u.disabled" ] ;;
  *) exit 0 ;;
esac'
  make_stub crontab 0 ""
  make_stub gh 0
  make_stub claude 0
  P="$BATS_TEST_TMPDIR/projects/shop"
  mkdir -p "$P/.agents"
  printf 'project_name = "shop"\n\n[install]\nlevel = 2\n' >"$P/.agents/config.toml"
  printf '# shop\n' >"$P/README.md"
  _git_init_repo "$P"
}

inst() {
  run env QUARTET_DIR="$QUARTET_ROOT" QUARTET_EVENTS_DIR="$EVENTS_DIR" \
    QUARTET_NOTIFY_CMD="$NOTIFY_CMD" bash "$QUARTET_ROOT/install.sh" --project "$P" "$@"
  grep -v /skills/ <<<"$output" || true
}
doctor() { inst --doctor; }
ok() { [ "$status" -eq 0 ]; }
says() { [[ "$output" == *"$1"* ]] || { echo "the output lacks: $1"; return 1; }; }
units() { ls "$UNITS" 2>/dev/null | grep deploy | paste -sd, - || true; }
OURS="shop-deploy.service,shop-deploy.timer"

deploy_table() {
  cat >>"$P/.agents/config.toml" <<TOML

[deploy]
webroot = "$WEB"
url = "https://shop.example.com"
cpu_affinity = "0-3 8"

[deploy.verify]
smoke = true
TOML
}

foreign_unit() {
  mkdir -p "$UNITS"
  printf '[Service]\nExecStart=/bin/bash %s/deploy.sh\n' "$P" >"$UNITS/shop-deploy.service"
  printf '[Timer]\nOnBootSec=60\n' >"$UNITS/shop-deploy.timer"
  cp -r "$UNITS" "$BATS_TEST_TMPDIR/units-before"
}

@test "level 2 with a [deploy] table schedules the deploy, with its limits in the unit" {
  deploy_table
  export PLAYWRIGHT_MODULE_DIR="$BATS_TEST_TMPDIR/modules" PLAYWRIGHT_BROWSERS_PATH="$BATS_TEST_TMPDIR/browsers"
  inst
  ok
  [ "$(units)" = "$OURS" ]
  local service="$UNITS/shop-deploy.service"
  grep -q "^ExecStart=.*static-deploy.py\" --project \"$P\" --timer$" "$service"
  [ ! -x /usr/bin/python3 ] || [[ "$(readlink -f "$(command -v python3)")" != "$(readlink -f /usr/bin/python3)" ]] ||
    grep -Eq '^ExecStart="/usr/(local/)?bin/python3" ' "$service" # a name that is still there after an upgrade
  grep -Eq '^TimeoutStartSec=[0-9]+$' "$service"
  grep -Eq '^MemoryHigh=[0-9]+G$' "$service"
  grep -Eq '^MemoryMax=[0-9]+G$' "$service"
  grep -Fxq 'CPUAffinity=0-3 8' "$service"
  grep -Fxq "Environment=\"QUARTET_NOTIFY_CMD=$NOTIFY_CMD\"" "$service"
  grep -Fxq "Environment=\"QUARTET_EVENTS_DIR=$EVENTS_DIR\"" "$service"
  grep -Fxq "Environment=\"PLAYWRIGHT_MODULE_DIR=$PLAYWRIGHT_MODULE_DIR\"" "$service"
  grep -Fxq "Environment=\"PLAYWRIGHT_BROWSERS_PATH=$PLAYWRIGHT_BROWSERS_PATH\"" "$service"
  grep -Eq '^OnUnitActiveSec=' "$UNITS/shop-deploy.timer"
  grep -Fxq AccuracySec=1s "$UNITS/shop-deploy.timer" # without it systemd may take two minutes
  stub_argv systemctl | grep -q -- "enable --now shop-deploy.timer"
  doctor
  ok
  cp -r "$UNITS" "$BATS_TEST_TMPDIR/first"
  inst
  ok
  diff -r "$BATS_TEST_TMPDIR/first" "$UNITS"
}

@test "level 2 without a [deploy] table: install says so in one line, doctor says nothing" {
  inst
  ok
  [ "$(grep -c 'no deploy' <<<"$output")" -eq 1 ]
  [ -z "$(units)" ]
  [ "$(stub_calls systemctl)" -eq 0 ]
  doctor
  ok
  [[ "$output" != *deploy* ]]
}

@test "with no level a [deploy] table changes nothing" {
  P="$(make_fixture_project shop2 clean-install.toml)"
  inst --dry-run
  local before="$output"
  [ "$(grep -cE '^==> (no )?deploy' <<<"$output")" -eq 0 ]
  deploy_table
  inst --dry-run
  [ "$output" = "$before" ]
  inst
  ok
  [ -z "$(units)" ]
  doctor
  ok
}

@test "an existing unit that is not ours is refused before anything is written" {
  deploy_table
  foreign_unit
  git -C "$P" add -A
  git -C "$P" commit -qm "config"
  inst
  [ "$status" -eq 2 ]
  says "shop-deploy.service"
  diff -r "$BATS_TEST_TMPDIR/units-before" "$UNITS"
  [ -z "$(git -C "$P" status --porcelain)" ]
}

@test "a second checkout with the same project name does not take the timer over" {
  deploy_table
  inst
  ok
  cp -r "$P" "$BATS_TEST_TMPDIR/copy"
  cp -r "$UNITS" "$BATS_TEST_TMPDIR/units-before"
  ln -s "$P" "$BATS_TEST_TMPDIR/link" # the same checkout by another name
  P="$BATS_TEST_TMPDIR/link"
  inst
  ok
  doctor
  ok
  P="$BATS_TEST_TMPDIR/copy"
  inst
  [ "$status" -eq 2 ]
  inst --uninstall
  diff -r "$BATS_TEST_TMPDIR/units-before" "$UNITS"
}

@test "settings that cannot work are refused before anything is written" {
  deploy_table
  fixture_replace_in_place "$P/.agents/config.toml" '^smoke = true$' 'smoke = "maybe"'
  git -C "$P" add -A
  git -C "$P" commit -qm "config"
  inst
  [ "$status" -eq 2 ]
  says "smoke"
  [ -z "$(units)" ]
  [ -z "$(git -C "$P" status --porcelain)" ]
}

@test "going below level 2, dropping the table and uninstalling remove our units only" {
  deploy_table
  inst
  [ "$(units)" = "$OURS" ]
  inst --level 1 --dry-run
  says "would remove"
  [ "$(units)" = "$OURS" ]
  inst --level 1
  ok
  [ -z "$(units)" ]
  stub_argv systemctl | grep -q -- "disable --now shop-deploy.timer"

  inst --level 2
  cp "$P/.agents/config.toml" "$BATS_TEST_TMPDIR/with"
  fixture_replace_in_place "$P/.agents/config.toml" '(?s)\[deploy\].*' ''
  doctor
  [ "$status" -eq 1 ]
  says "DOCTOR deploy:"
  inst
  ok
  [ -z "$(units)" ]

  cp "$BATS_TEST_TMPDIR/with" "$P/.agents/config.toml"
  inst
  [ "$(units)" = "$OURS" ]
  inst --uninstall --dry-run
  says "shop-deploy"
  [ "$(units)" = "$OURS" ]
  inst --uninstall
  ok
  [ -z "$(units)" ]

  foreign_unit
  inst --level 1
  ok
  inst --uninstall
  ok
  diff -r "$BATS_TEST_TMPDIR/units-before" "$UNITS"
}

@test "doctor finds a missing, disabled, outdated or misconfigured deploy" {
  deploy_table
  inst
  finds() { doctor; [ "$status" -eq 1 ]; grep -q "^DOCTOR deploy: .*$1" <<<"$output"; }
  touch "$UNITS/shop-deploy.timer.disabled"
  finds "not enabled"
  rm "$UNITS/shop-deploy.timer.disabled"
  fixture_replace_in_place "$P/.agents/config.toml" '^cpu_affinity.*$' 'cpu_affinity = "0"'
  finds "re-run install.sh"
  inst
  doctor
  ok
  fixture_replace_in_place "$UNITS/shop-deploy.service" '^MemoryMax=.*$' 'MemoryMax=infinity'
  finds "re-run install.sh"
  inst
  rm "$UNITS/shop-deploy.timer"
  finds "missing"
  inst
  mkdir "$UNITS/shop-deploy.service.d"
  doctor
  [ "$status" -eq 1 ]
  says "DOCTOR dropin: shop-deploy.service.d"
  rmdir "$UNITS/shop-deploy.service.d"
  mkdir -p "$HOME/.local/state/shipyard/deploy/shop"
  echo "{ half a rec" >"$HOME/.local/state/shipyard/deploy/shop/state.json"
  finds "The record of earlier deploys cannot be read"
  says "move the folder" # what to do, on a line of its own
  rm "$HOME/.local/state/shipyard/deploy/shop/state.json"
  fixture_replace_in_place "$P/.agents/config.toml" '^smoke.*$' 'smoke = 1'
  finds "smoke"
}

@test "a project that gives its level up loses the deploy timer too" {
  P="$(make_fixture_project crewed clean-install.toml)"
  deploy_table
  inst --level 4
  ok
  fixture_replace_in_place "$P/.agents/config.toml" '^level = 4$' ''
  doctor
  [ "$status" -eq 1 ]
  says "DOCTOR deploy: crewed-deploy.timer is there"
  inst
  ok
  [ ! -e "$UNITS/crewed-deploy.timer" ]
  [ -e "$UNITS/crewed-medic.timer" ]
  doctor
  ok
}

@test "pausing the crew does not stop the deploys, and doctor says so" {
  P="$(make_fixture_project crewed clean-install.toml)"
  deploy_table
  inst --level 4
  ok
  fixture_replace_in_place "$P/.agents/config.toml" '^level = 4$' 'level = 4\npaused = true'
  for unit in "$UNITS"/*.timer; do
    [ "$unit" = "$UNITS/crewed-deploy.timer" ] || touch "$unit.disabled"
  done
  doctor
  ok
  says "crewed-deploy.timer still publishes"
  touch "$UNITS/crewed-deploy.timer.disabled"
  doctor
  ok
  [[ "$output" != *crewed-deploy* ]]
}

@test "an older deploy timer of the project that is still on is named, by the installer and by doctor" {
  deploy_table
  mkdir -p "$UNITS"
  printf '[Timer]\nOnBootSec=60\n' >"$UNITS/shop-frontend-deploy.timer"
  inst
  ok
  says "shop-frontend-deploy.timer is enabled too"
  doctor
  ok
  says "shop-frontend-deploy.timer is enabled too"
  touch "$UNITS/shop-frontend-deploy.timer.disabled"
  # The deploy timer of another project, called shop-deploy-tools.
  mkdir "$BATS_TEST_TMPDIR/tools"
  printf "# Written by Shipyard's install.sh for %s\n" "$BATS_TEST_TMPDIR/tools" \
    >"$UNITS/shop-deploy-tools-deploy.timer"
  doctor
  ok
  [[ "$output" != *"is enabled too"* ]]
  inst --uninstall
  [ "$(units)" = "shop-deploy-tools-deploy.timer,shop-frontend-deploy.timer,shop-frontend-deploy.timer.disabled" ]
}

@test "a project that gets another name or folder keeps one deploy timer" {
  deploy_table
  inst
  fixture_replace_in_place "$P/.agents/config.toml" '^project_name = "shop"$' 'project_name = "store"'
  doctor
  [ "$status" -eq 1 ]
  says "DOCTOR deploy: shop-deploy.timer is from before"
  inst
  ok
  [ "$(units)" = "store-deploy.service,store-deploy.timer" ]
  stub_argv systemctl | grep -q -- "disable --now shop-deploy.timer"
  mv "$P" "$BATS_TEST_TMPDIR/projects/store"
  P="$BATS_TEST_TMPDIR/projects/store"
  doctor
  [ "$status" -eq 1 ]
  inst
  ok
  grep -Fq -- "--project \"$P\"" "$UNITS/store-deploy.service"
  doctor
  ok
  fixture_replace_in_place "$P/.agents/config.toml" '^project_name = "store"$' 'project_name = "shop"'
  inst --uninstall
  ok
  [ -z "$(units)" ]
}

@test "without a notify command the installer says that failed deploys stay silent" {
  deploy_table
  inst
  [[ "$output" != *"nobody hears"* ]]
  NOTIFY_CMD=""
  inst
  ok
  says "nobody hears"
  NOTIFY_CMD=/usr/bin/true # what counts is the unit, not the shell that asks
  doctor
  ok
  says "nobody hears"
  inst
  doctor
  [[ "$output" != *"nobody hears"* ]]
}

@test "uninstall names the kept releases that it leaves" {
  deploy_table
  inst
  mkdir -p "$HOME/.local/state/shipyard/deploy/shop"
  inst --uninstall
  ok
  says ".local/state/shipyard/deploy/shop"
}

@test "doctor accepts another notify command or Python in the unit, but not a Python that is gone" {
  deploy_table
  inst
  fixture_replace_in_place "$UNITS/shop-deploy.service" '^Environment="QUARTET_NOTIFY_CMD=.*$' \
    'Environment="QUARTET_NOTIFY_CMD=/usr/bin/true"'
  fixture_replace_in_place "$UNITS/shop-deploy.service" '^ExecStart="[^"]*"' 'ExecStart="/bin/sh"'
  doctor
  ok
  fixture_replace_in_place "$UNITS/shop-deploy.service" '^ExecStart="[^"]*"' 'ExecStart="/usr/bin/python3.99"'
  doctor
  [ "$status" -eq 1 ]
  says "python3.99, which is gone"
}

@test "a Python that is too old for the deploy is named, by the installer and by doctor" {
  deploy_table
  inst
  make_stub_script python3.13 '
[ "${1##*/}" != static-deploy.py ] || { echo "static-deploy.py: error: this needs Python 3.11 or newer" >&2; exit 2; }
exec python3 "$@"'
  doctor
  [ "$status" -eq 1 ]
  says "deploy: static-deploy.py: error: this needs Python 3.11"
  inst
  [ "$status" -eq 2 ]
  [[ "$output" == *"fix [deploy] in"*"needs Python 3.11"* ]]
}

@test "a path with spaces and a percent sign survives systemd's quoting" {
  mv "$P" "$BATS_TEST_TMPDIR/projects/my 100% shop"
  P="$BATS_TEST_TMPDIR/projects/my 100% shop"
  deploy_table
  inst
  ok
  grep -Fq -- "--project \"$BATS_TEST_TMPDIR/projects/my 100%% shop\" --timer" "$UNITS/shop-deploy.service"
  doctor
  ok
  inst --level 0
  [ -z "$(units)" ]
}

@test "with a crew the deploy timer stands beside the crew's and is not counted as one of them" {
  P="$(make_fixture_project crewed clean-install.toml)"
  deploy_table
  inst --level 5
  ok
  [ -f "$UNITS/crewed-deploy.timer" ]
  [ -f "$UNITS/crewed-medic.timer" ]
  doctor
  ok
  run env QUARTET_DIR="$QUARTET_ROOT" bash "$QUARTET_ROOT/skills/shipyard/shipyard.sh" status --project "$P"
  echo "$output"
  [[ "$output" != *crewed-deploy* ]]
}

@test "a crew job that is already called deploy keeps its name" {
  P="$(make_fixture_project named clean-install.toml)"
  deploy_table
  inst --level 4 --theme custom:design,deploy,release,medic,scribe
  [ "$status" -eq 2 ]
  says "named-deploy"
  [ ! -e "$UNITS/named-deploy.timer" ]
}

@test "without systemd a configured deploy is refused, and macOS is told how to run it" {
  deploy_table
  rm "$SHIM_BIN/systemctl"
  local tools="$BATS_TEST_TMPDIR/tools" tool path
  mkdir -p "$tools"
  for tool in bash sh env cat sed awk grep tr sort uniq head tail wc cut paste mktemp mkdir rm mv cp ln ls chmod \
    cmp diff dirname basename readlink date id uname find xargs touch stat git jq python3 python3.1{1,2,3,4}; do
    path="$(command -v "$tool" 2>/dev/null)" && ln -sf "$path" "$tools/$tool"
  done
  run env PATH="$tools" QUARTET_DIR="$QUARTET_ROOT" "$tools/bash" "$QUARTET_ROOT/install.sh" --project "$P"
  echo "$output"
  [ "$status" -eq 2 ]
  says "systemctl"
  run env PATH="$tools" SHIPYARD_SCHEDULER=launchd QUARTET_DIR="$QUARTET_ROOT" \
    "$tools/bash" "$QUARTET_ROOT/install.sh" --project "$P"
  echo "$output"
  ok
  grep -Eq "python3[0-9.]* $QUARTET_ROOT/kit/deploy/static-deploy.py --project" <<<"$output"
  [ -z "$(units)" ]
}
