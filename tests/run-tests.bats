#!/usr/bin/env bats
#
# run-tests.bats: scripts/run-tests.sh, which CI and the nightly gate believe.

setup() {
  T="$BATS_TEST_TMPDIR/repo" JOB=(LANG=C)
  mkdir -p "$T/scripts" "$T/tests"
  cp "$BATS_TEST_DIRNAME/../scripts/run-tests.sh" "$T/scripts/"
  # A bats inside bats must not see the variables, functions and folders of this one.
  runner() {
    run env -i "${JOB[@]}" HOME="$HOME" TMPDIR="$BATS_TEST_TMPDIR" PATH="${OUTSIDE-$(tr : '\n' <<<"$PATH" | grep -v bats-core | paste -sd: -)}" \
      "$BASH" "$T/scripts/run-tests.sh" "$@"
    echo "$output"
  }
  # Two dots, so that bats does not take these lines for tests of this file.
  put() { sed 's/^\.\.//' >"$T/tests/$1.bats"; }
  put good <<'IN'
..@test "one" { true; }
..@test "two" { skip "nothing to look at"; }
IN
}

@test "all files pass: exit 0, and skipped tests are counted" {
  runner
  [ "$status" -eq 0 ]
  [ "${lines[$((${#lines[@]} - 1))]}" = "1 files: 1 tests passed, 0 failed, 1 skipped" ]
}

@test "a test that fails and a file that does not parse: exit 1, with the reasons last" {
  put bad <<'IN'
..@test "three" { echo "this is why"; false; }
..@test "four" { true; }
IN
  put broken <<'IN'
..@test "five {
IN
  runner -j 2
  [ "$status" -eq 1 ]
  [[ "$output" == *"== tests/bad.bats"*"not ok 1 three"*"this is why"* ]]
  [[ "$output" == *"== tests/broken.bats"* ]]
  [[ "$output" != *"== tests/good.bats"* ]]
  # Only the files that were asked for.
  runner tests/good.bats
  [ "$status" -eq 0 ]
}

@test "a crew's job or session that runs the suite does not reach the tests" {
  # What the installer puts into units and what the runners and the harness export.
  JOB=(QUARTET_EVENTS_DIR=/outer QUARTET_NOTIFY_CMD=/outer QUARTET_OPS_JSON=/outer QUARTET_SESSIONS_CMD=/outer
    QUARTET_DIR=/outer QUARTET_ROLE=outer QUARTET_SOURCE=outer QUARTET_RUN_ID=outer QUARTET_OUTCOME_LINEAGE=outer
    SHIPYARD_WORK_ROOT=/outer SPAWN_STALL_RETRIES=outer OVERSEER_HARNESS=outer CODE_ROOT=/outer CLAUDE_NOTE_CMD=/outer
    CLAUDECODE=outer RELEASE_HARNESS=outer BUILD_MODEL=outer GIT_DIR=/outer GIT_CONFIG_COUNT=0outer
    SHIPYARD_TEST_COMMAND_PATH=/bin)        # this one is for the tests
  put good <<IN
..setup() { load "$BATS_TEST_DIRNAME/helpers"; }
..@test "one" { [ "\$SHIPYARD_TEST_COMMAND_PATH" = /bin ]; env | grep -E "=/?0?outer$" >"$T/left" || true; }
IN
  runner
  [ "$status" -eq 0 ]
  cat "$T/left"
  [ ! -s "$T/left" ]
}

@test "no test file, or no bats, is not a pass" {
  mkdir "$T/bin"
  for tool in dirname ls mktemp xargs sh grep cat rm; do ln -s "$(command -v "$tool")" "$T/bin/"; done
  OUTSIDE="$T/bin" runner
  [ "$status" -eq 1 ]
  [[ "$output" == *"FAILED tests/good.bats"* ]]
  rm "$T"/tests/*
  runner
  [ "$status" -eq 2 ]
}
