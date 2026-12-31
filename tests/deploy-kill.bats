#!/usr/bin/env bats
#
# deploy-kill.bats: kit/deploy/static-deploy.py stopped with SIGKILL just before each of its changes to the disk.
# After the next run the site must be one complete release, with nothing half done (kill_points.py). And random lives
# of a web root in which people, other programs and full disks take part too (sequences.py).

setup() {
  load helpers
  load fixtures/deploy/box
  deploy_setup
}
teardown() { deploy_teardown; }

all_kill_points() { # <options of kill_points.py>
  run python3 "$FIX/kill_points.py" "$SCRIPT" "$BOX" "$P" "$WEB" "$URL" "$BUILDS" "$@"
  echo "$output"
  [ "$status" -eq 0 ]
  # A sweep that never catches a half-published site proves nothing.
  [[ "$output" =~ ([0-9]+)\ kill\ points,\ ([0-9]+)\ left ]]
  [ "${BASH_REMATCH[2]}" -ge 1 ]
}

@test "killed at any step of a deploy, the next run leaves one complete release, and the owner hears of the restart" {
  cp -r "$P/.agents" "$AUTHOR/"
  commit A2
  git -C "$P" clean -qfd .agents
  git -C "$P" pull -q
  quick
  setting deploy.server paths '["server"]' # not committed, which is one more thing to tell the owner
  mkdir "$AUTHOR/server"
  echo one >"$AUTHOR/server/api.py"
  commit B
  all_kill_points --allow B --told "Now restart the server" --told "went out with the"
}

@test "killed at any step of the first deploy, the next run leaves one complete release or an empty web root" {
  mkdir "$BUILDS/empty"
  export ATTEMPTS=1 # so that the next run only repairs
  all_kill_points --from publish --allow empty,A
}

@test "killed at any step while the previous release is put back" {
  quick
  commit B
  export ATTEMPTS=1
  misbehave "$(jq -cn --arg b "$(sha B)" '{path: "/version.json", mode: "404", while: $b}')"
  all_kill_points --from verify --allow A
}

@test "killed again at any step of the run that repairs an interrupted publish" {
  quick
  commit B
  all_kill_points --repair --until checkout --allow B
}

@test "a disk that is full for a moment at the end of a release costs nobody the only copy of a file" {
  quick
  mkdir "$WEB/levels"
  echo "made by hand" >"$WEB/levels/mine.txt"
  also levels/mine.txt "of a release" # which sets the other one aside
  commit B
  quick
  note C # shows the same, so it takes the place of B and what B had set aside
  run python3 "$FIX/kill_points.py" "$SCRIPT" "$BOX" "$P" "$WEB" "$URL" "$BUILDS" --full --from verify --allow C \
    --holds "made by hand"
  echo "$output"
  [ "$status" -eq 0 ]
}

@test "killed at any step at the end of a release, the next run leaves what people have put there since" {
  local own="_app/immutable/own.js.map"
  quick
  echo "an old one" >"$WEB/$own"
  also "$own" "of a release"
  commit B
  quick
  rm "$AUTHOR/public/$own"
  note C # shows the same, and has the old one in its keeping now
  quick
  echo "a newer one" >"$WEB/$own"
  note D
  run python3 "$FIX/kill_points.py" "$SCRIPT" "$BOX" "$P" "$WEB" "$URL" "$BUILDS" --from verify --allow D \
    --holds "a newer one"
  echo "$output"
  [ "$status" -eq 0 ]
}

@test "in random lives of a web root nothing that people put there is lost and no release leaves anything behind" {
  run python3 "$FIX/sequences.py" "$SCRIPT" "$BATS_TEST_TMPDIR/life" 40
  echo "$output"
  [ "$status" -eq 0 ]
}

@test "killed at any step of a rollback by hand" {
  quick
  commit B
  quick
  all_kill_points --first=--rollback --allow A,B
}
