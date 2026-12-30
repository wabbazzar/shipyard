#!/usr/bin/env bats
#
# own-gates.bats: Shipyard's own repository meets what it asks of a project at
# level 1 and up, with its own hooks and its own CI.

setup() {
  load helpers
  quartet_setup
  OWN="$BATS_TEST_TMPDIR/own"
  mkdir -p "$OWN"
  git -C "$QUARTET_ROOT" ls-files -z | tar -C "$QUARTET_ROOT" --null -T - -cf - | tar -C "$OWN" -xf -
  printf '[git_identity]\nenforce = true\nname = "quartet-test"\n' >"$OWN/.shipyard-git-identity.toml"
  git -C "$OWN" init -q -b main
  git -C "$OWN" config shipyard.identityEmail quartet-test@example.com
  git -C "$OWN" add -A
  git -C "$OWN" commit -q -m start
  git -C "$OWN" config core.hooksPath .githooks
}

@test "doctor finds every gate of level 4 in Shipyard's own repository" {
  mkdir -p "$OWN/.agents"
  printf 'project_name = "shipyard"\n[install]\nlevel = 4\n' >"$OWN/.agents/config.toml"
  make_stub claude 0
  make_stub gh 0
  make_stub systemctl 1
  run env SHIPYARD_SCHEDULER=systemd bash "$QUARTET_ROOT/install.sh" --doctor --project "$OWN"
  echo "$output"
  [[ "$output" == *"doctor: shipyard"* ]]
  [[ "$output" != *"gate kit"* ]]
}

@test "Shipyard's push hook refuses a secret that a later commit removed" {
  local origin="$BATS_TEST_TMPDIR/origin.git"
  git init -q --bare -b main "$origin"
  git -C "$OWN" remote add origin "$origin"
  git -C "$OWN" push -q --no-verify origin main
  printf 'key = "ghp_%s"\n' "$(printf 'aB3%.0s' {1..12})" >"$OWN/notes.md"
  git -C "$OWN" add notes.md; git -C "$OWN" commit -q --no-verify -m notes
  git -C "$OWN" rm -q notes.md; git -C "$OWN" commit -q --no-verify -m clean
  run env -u QUARTET_DIR git -C "$OWN" push origin main:land/x
  [ "$status" -ne 0 ]
  [[ "$output" == *"notes.md"* ]]
  [ -z "$(git -C "$origin" branch --list 'land/*')" ]
  git -C "$OWN" reset -q --hard HEAD~2
  printf 'fine\n' >"$OWN/notes.md"; git -C "$OWN" add notes.md; git -C "$OWN" commit -q --no-verify -m fine
  run env -u QUARTET_DIR git -C "$OWN" push origin main:land/x
  [ "$status" -eq 0 ]
}
