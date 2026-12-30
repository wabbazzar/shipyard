#!/usr/bin/env bats
#
# work-queue-lives.bats -- whatever the owner, the builds and the remote do, in any order: the queue builds only what it
# may build, closes what has merged, and leaves no item with the crew for good (fixtures/work-queue/lives.py).

setup() {
  load helpers
  quartet_setup
}

@test "no random life of the work queue breaks a rule" {
  run python3 "$BATS_TEST_DIRNAME/fixtures/work-queue/lives.py" "$QUARTET_ROOT" "$BATS_TEST_TMPDIR" 150
  printf '%s\n' "$output"
  [ "$status" -eq 0 ]
  [[ "$output" =~ ^"150 lives, "([0-9]+)" builds"$ ]]
  [ "${BASH_REMATCH[1]}" -gt 75 ]
}
