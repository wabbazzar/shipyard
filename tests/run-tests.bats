#!/usr/bin/env bats
#
# run-tests.bats: scripts/run-tests.sh, which CI and the nightly gate believe.

setup() {
  T="$BATS_TEST_TMPDIR/repo"
  mkdir -p "$T/scripts" "$T/tests"
  cp "$BATS_TEST_DIRNAME/../scripts/run-tests.sh" "$T/scripts/"
  # A bats inside bats must not see the variables, functions and folders of this one.
  runner() {
    run env -i HOME="$HOME" TMPDIR="$BATS_TEST_TMPDIR" PATH="${OUTSIDE-$(tr : '\n' <<<"$PATH" | grep -v bats-core | paste -sd: -)}" \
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
