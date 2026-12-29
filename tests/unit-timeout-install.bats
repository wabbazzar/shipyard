#!/usr/bin/env bats
#
# unit-timeout-install.bats — `[<role>] unit_timeout_sec` sets the systemd
# TimeoutStartSec of that role's unit. Unset keeps 3900 on every unit, so the
# fleet's units stay byte-identical. A project whose nightly release battery
# outgrows 65 minutes raises it for release alone; a value outside 600..21600
# seconds is refused before anything is written.

setup() {
  load helpers
  quartet_setup
  make_stub systemctl 0
  make_stub crontab 0 ""
  make_stub gh 0
  make_stub claude 0
}

_install() {
  QUARTET_DIR="$QUARTET_ROOT" \
  QUARTET_EVENTS_DIR="$EVENTS_DIR" \
  QUARTET_NOTIFY_CMD="$NOTIFY_CMD" \
    bash "$QUARTET_ROOT/install.sh" --project "$1" "${@:2}"
}

# _release_key <project> <toml line> — add a key to the fixture's [release].
_release_key() {
  local cfg="$1/.agents/config.toml"
  awk -v line="$2" '{ print } /^\[release\]$/ { print line }' "$cfg" >"$cfg.new"
  mv "$cfg.new" "$cfg"
}

@test "install: unset unit_timeout_sec keeps TimeoutStartSec=3900 on every unit" {
  p="$(make_fixture_project utdefault can-merge-true.toml)"
  _install "$p" --agents build,release,medic,scribe >/dev/null
  n=0
  for svc in "$HOME"/.config/systemd/user/utdefault-*.service; do
    grep -Fxq 'TimeoutStartSec=3900' "$svc"
    n=$((n + 1))
  done
  [ "$n" -eq 4 ]
}

@test "install: [release] unit_timeout_sec sets only the release unit's limit" {
  p="$(make_fixture_project utset can-merge-true.toml)"
  _release_key "$p" 'unit_timeout_sec = 7200'
  _install "$p" --agents build,release,medic,scribe >/dev/null
  grep -Fxq 'TimeoutStartSec=7200' "$HOME/.config/systemd/user/utset-release.service"
  for r in build medic scribe; do
    grep -Fxq 'TimeoutStartSec=3900' "$HOME/.config/systemd/user/utset-$r.service"
  done
}

@test "install: an out-of-range unit_timeout_sec is refused before any unit is written" {
  p="$(make_fixture_project utbad can-merge-true.toml)"
  _release_key "$p" 'unit_timeout_sec = 30'
  run _install "$p" --agents build,release,medic,scribe
  [ "$status" -eq 2 ]
  [[ "$output" == *"invalid [release] unit_timeout_sec: '30'"* ]]
  run compgen -G "$HOME/.config/systemd/user/utbad-*.service"
  [ "$status" -ne 0 ]
}
