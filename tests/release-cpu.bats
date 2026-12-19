#!/usr/bin/env bats
setup() {
  load helpers
  quartet_setup
  make_stub systemctl 0
  make_stub notify.sh 0
  # The installer refuses to run without its dependencies on PATH, and a
  # machine that only runs the tests has no model CLI installed.
  make_stub claude 0
  make_stub gh 0
  make_stub crontab 0 ""
  project="$(make_fixture_project sample)"
  { echo 'branch = "main"'; cat "$project/.agents/config.toml"; } > "$project/new"
  mv "$project/new" "$project/.agents/config.toml"
  mkdir -p "$HOME/.config/shipyard"
  policy="$HOME/.config/shipyard/release-cpu.toml"
}

@test "no host CPU policy preserves release config" {
  run run_runner release "$project" --check-config
  [ "$status" -eq 0 ]
  jq -e 'has("cpu") | not' <<<"$output"
}

@test "installer and release preview report CPU budget without executing project commands" {
  printf 'max_cpus=1\nlimit_projects=["sample"]\n' > "$policy"
  run bash "$QUARTET_ROOT/install.sh" --project "$project" --agents release --dry-run
  [ "$status" -eq 0 ]
  [[ "$output" == *"Release CPU"* ]]
  run run_runner release "$project" --check-config
  [ "$status" -eq 0 ]
  jq -e '.cpu.max_cpus == 1 and .cpu.selected and (.cpu | has("pressure_some_avg60"))' <<<"$output"
  [ -z "$(ls -A "$EVENTS_DIR")" ]
  [ ! -e "$project/tmp/sample-release-result.json" ]
}

@test "invalid host CPU policy stops before project changes or events" {
  echo 'max_cpus = false' > "$policy"
  run run_runner release "$project" --check-config
  [ "$status" -eq 2 ]
  run bash "$QUARTET_ROOT/install.sh" --project "$project" --agents release --dry-run
  [ "$status" -eq 2 ]
  [ -z "$(ls -A "$EVENTS_DIR")" ]
}

@test "only named release jobs inherit narrower affinity and log the measurement" {
  [ "$(uname -s)" = Linux ] || skip
  echo 'max_cpus=1' > "$policy"
  cat > "$project/measure.py" <<'PY'
import os
print(len(os.sched_getaffinity(0)))
PY
  sed 's/test_cmd  *= "true"/test_cmd = "python3 measure.py > tmp\/count"/' "$project/.agents/config.toml" > "$project/new"
  mv "$project/new" "$project/.agents/config.toml"
  original="$(python3 "$project/measure.py")"
  run run_runner release "$project" --mode post-merge
  [ "$status" -eq 0 ]
  [ "$(cat "$project/tmp/count")" = "$original" ]
  echo 'limit_projects=["sample"]' >> "$policy"
  run run_runner release "$project" --mode post-merge
  [ "$status" -eq 0 ]
  [ "$(cat "$project/tmp/count")" = 1 ]
  [ "$(python3 "$project/measure.py")" = "$original" ]
  grep -h 'release.cpu' "$EVENTS_DIR"/*.jsonl | jq -se 'any(.[]; (.effective_cpus|tonumber)==1)'
}
