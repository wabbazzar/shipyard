#!/usr/bin/env bats
#
# dashboard-suite.bats: runs the dashboard's own unit tests. Its browser proofs run in the browser job of CI.

setup() {
  load helpers
  quartet_setup
}

@test "the dashboard's unit tests pass" {
  cd "$QUARTET_ROOT"
  PYTHONDONTWRITEBYTECODE=1 run python3 -m unittest discover -s dashboard/tests -t .
  printf '%s\n' "$output"
  [ "$status" -eq 0 ]
  [[ "$output" =~ "Ran "([0-9]+)" tests" ]]
  [ "${BASH_REMATCH[1]}" -gt 100 ]      # before Python 3.12, a search that finds no test is a pass
}
