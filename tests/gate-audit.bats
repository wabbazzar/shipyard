#!/usr/bin/env bats
#
# gate-audit.bats: agents/lib/gate-audit.py and the doctor findings it feeds.
# Each check has a fixture that gives exactly its finding and a healthy twin
# that gives none. The project path holds a space on purpose.

bats_require_minimum_version 1.5.0

setup() {
  load helpers
  quartet_setup
  AUDIT="$QUARTET_ROOT/agents/lib/gate-audit.py"
  UNITS="$HOME/.config/systemd/user"
  ROLES="build release medic scribe"
  make_stub_script systemctl '
u=""; for a in "$@"; do case "$a" in *.timer) u="$a";; esac; done
case "$*" in
  *is-enabled*) [ -n "$u" ] && [ -f "$HOME/.config/systemd/user/$u" ] ;;
  *) exit 0 ;;
esac'
  make_stub launchctl 0
  make_stub plutil 0
  make_stub crontab 0 ""
  make_stub gh 0
  make_stub claude 0
  P="$(make_fixture_project "gate proj" clean-install.toml)"
}

# config <line>...: the project's whole config.
config() { printf '%s\n' "$@" >"$P/.agents/config.toml"; }

# track <path> [content]: a file git knows. Test files get a real test in them.
track() {
  local body="${2:-x}"
  if [ "$#" -lt 2 ]; then
    case "$1" in
      *.py) body=$'def test_x():\n    pass' ;;
      *.bats) body='@''test "x" { true; }' ;;
      *.test.*|*.spec.*) body="test('x', () => {})" ;;
    esac
  fi
  mkdir -p "$(dirname "$P/$1")"
  printf '%s\n' "$body" >"$P/$1"
  git -C "$P" add "$1"
}

ci() { track .github/workflows/ci.yml "jobs: {t: {steps: [{run: '$1'}]}}"; }

audit() { run --separate-stderr python3 "$AUDIT" --project "$P" --roles "$ROLES" "$@"; }

subjects() { local line; while IFS= read -r line; do printf '%s\n' "${line%% — *}"; done <<<"$output"; }

# finds [class: subject]...: exactly these findings, in this order, or none.
finds() {
  audit
  printf 'stdout: %s\nstderr: %s\nexit: %s\n' "$output" "$stderr" "$status"
  [ -z "$stderr" ] && [ "$(subjects)" = "$(IFS=$'\n'; printf '%s' "$*")" ] && [ "$status" -eq $(($# > 0)) ]
}

# job <unit> <project> [line]...: a systemd job of that project, run from $CHECKOUT.
job() {
  local unit="$UNITS/$1.service"
  mkdir -p "$UNITS"
  { printf '[Service]\nExecStart=/bin/bash %s/agents/release/runner.sh --project %s --mode full\n' \
      "${CHECKOUT:-$QUARTET_ROOT}" "$2"; shift 2; printf '%s\n' "$@"; } >"$unit"
}

# ---- the healthy project -----------------------------------------------------

@test "a healthy project prints nothing" {
  finds
}

@test "it only reads, and asks no scheduler" {
  config '[build]' 'forbidden_paths = ["src/old/**"]' '[release]' 'test_cmd = "bash scripts/gone.sh"'
  track tests/test_a.py
  job mine "$P"
  snap() { find "$P" "$UNITS" "$QUARTET_ROOT/agents/lib" -exec python3 -c '
import os, sys
for path in sys.argv[1:]: print(path, os.lstat(path).st_mtime_ns)' {} + | sort; }
  local before; before="$(snap)"
  audit --job "$UNITS/mine.service"
  [ "$status" -eq 1 ]
  [ "$before" = "$(snap)" ]
  [ "$(stub_calls systemctl)$(stub_calls launchctl)$(stub_calls gh)$(stub_calls claude)" = 0000 ]
}

# ---- fence -------------------------------------------------------------------

@test "fence: a protected folder that is gone, and its twin that is there" {
  config '[build]' 'forbidden_paths = ["src/old/**"]' 'in_scope_paths = ["app/**"]'
  track app/a.ts
  finds "fence: src/old/**"
  [ "$output" = "fence: src/old/** — [build] forbidden_paths names it, but no tracked file matches it. Point it at where the code is now, or remove it." ]
  track src/old/a.ts
  finds
}

@test "fence: in_scope_paths counts too, and one pattern in both lists is one finding" {
  config '[build]' 'forbidden_paths = ["src/old/**"]' 'in_scope_paths = ["src/old/**", "lib/gone.ts"]'
  finds "fence: src/old/**" "fence: lib/gone.ts"
  [[ "$output" == *"[build] forbidden_paths and in_scope_paths names it"* ]]
}

@test "fence: silent when git ignores the path, or the pattern may match later" {
  printf 'secrets/\n*.pem\n.env\n' >>"$P/.gitignore"
  config '[build]' 'forbidden_paths = ["secrets/**", "certs/site.pem", "*.db", "**/auth/**", "app/*/build/**",' \
    '  "Makefile", "/etc/app/**", "~/.ssh/**", "../other/**", "src/{a,b}/**", "server/.env*"]'
  finds
}

@test "fence: matches the way people write paths" {
  track src/auth/login/form.ts
  track data/2026/x.csv
  config '[build]' 'forbidden_paths = ["src/auth", "src/auth/", "./src/auth/**", "src/auth/**/*.ts", "auth/login/*",' \
    '  "src/auth/login/form.ts", "data/20??/*.csv", "src/[a-c]uth/**"]'
  finds
}

# ---- check -------------------------------------------------------------------

@test "check: a medic check without a medic, and its twin with one" {
  config '[[medic.checks]]' 'name = "disk"' 'cmd = "true"' '[[medic.checks]]' 'name = "queue"' 'cmd = "true"' \
    '[[medic.probes]]' 'name = "site"' 'url = "http://127.0.0.1:1/"'
  ROLES="scribe"
  finds "check: [[medic.checks]]" "check: [[medic.probes]]"
  [[ "$output" == *"no medic job is scheduled, so nothing runs disk, queue. Schedule medic, or remove the entries."* ]]
  ROLES="scribe medic"
  finds
}

# ---- path --------------------------------------------------------------------

@test "path: a configured script that does not exist, and its twin that does" {
  config '[release]' 'test_cmd = "npm ci && bash scripts/run-tests.sh --fast"' '[release.blocking_gate]' \
    'command = "FAST=1 timeout 60 python3 tools/gate.py | tee log"'
  finds "path: scripts/run-tests.sh" "path: tools/gate.py"
  [[ "$output" == "path: scripts/run-tests.sh — [release] test_cmd names it, but the file does not exist."* ]]
  track scripts/run-tests.sh 'true'
  track tools/gate.py 'pass'
  finds
}

@test "path: silent when the script may be somewhere else, or is built or optional" {
  printf 'dist/\n' >>"$P/.gitignore"
  config '[release]' 'test_cmd = "cd web && bash scripts/x.sh"' 'typecheck = "node dist/check.js"' \
    '[medic]' 'restart_cmd = "[ -x scripts/r.sh ] && scripts/r.sh"' \
    '[[medic.checks]]' 'name = "elsewhere"' 'cmd = "/opt/tools/x.sh; ~/bin/y.sh; $HOME/z.sh; bash ../other/w.sh"' \
    '[[medic.checks]]' 'name = "words"' 'cmd = "echo see scripts/none.sh; npm run gone.js"' \
    '[[medic.checks]]' 'name = "on PATH"' 'cmd = "mycheck.sh --fast"' \
    '[[medic.checks]]' 'name = "tested for"' 'cmd = "[ ! -f scripts/none.sh ] || bash scripts/none.sh"' \
    '[[medic.checks]]' 'name = "after a move"' 'cmd = "pushd server && bash none.sh"'
  finds
}

# ---- gates -------------------------------------------------------------------

@test "gates: the template nobody filled in, and its twins" {
  cp "$QUARTET_ROOT/skills/gates.md.template" "$P/.agents/gates.md"
  finds                                             # install wrote it a moment ago
  fixture_set_mtime_ago 100000 "$P/.agents/gates.md"
  finds "gates: .agents/gates.md"
  [[ "$output" == *"unanswered template lines. Write the project's own commands, and say yes or no for each gate class." ]]
  printf '# Gates\n\n| Gate | Command |\n|---|---|\n| Tests | `true` (e.g. on main) |\n\n### Scripts — APPLIES: yes\n' \
    >"$P/.agents/gates.md"
  fixture_set_mtime_ago 100000 "$P/.agents/gates.md"
  finds
  # The template with its three commands filled in and every open class answered with no.
  sed -e '18,20s/`<e\.g\. .*`/`true`/' -e 's|APPLIES: yes / no|APPLIES: no|' "$QUARTET_ROOT/skills/gates.md.template" \
    >"$P/.agents/gates.md"
  fixture_set_mtime_ago 100000 "$P/.agents/gates.md"
  finds
}

# ---- unit env ----------------------------------------------------------------

@test "unit env: a job that cannot report beside one that can, and its twins" {
  local notify='Environment=QUARTET_NOTIFY_CMD=/x/notify.sh' events='Environment=QUARTET_EVENTS_DIR=/x/events'
  silent() { audit --job "$UNITS/mine.service"; echo "$output$stderr"; [ "$status" -eq 0 ] && [ -z "$output$stderr" ]; }
  job mine "$P"
  silent                                            # nobody else has them
  CHECKOUT=/somewhere/else job other "$BATS_TEST_TMPDIR/other" "$notify" "$events"
  silent                                            # another checkout
  job other "$BATS_TEST_TMPDIR/other" "$notify"
  audit --job "$UNITS/mine.service"
  [ "$status" -eq 1 ]
  [ "$output" = "unit env: mine — has no QUARTET_NOTIFY_CMD, which other projects' jobs from this checkout have, so its alerts reach nobody. Export it and run install.sh again." ]
  job other "$BATS_TEST_TMPDIR/other" "$notify" "$events"
  audit --job "$UNITS/mine.service"
  [[ "$output" == "unit env: mine — has no QUARTET_NOTIFY_CMD or QUARTET_EVENTS_DIR, "*"so its alerts reach nobody and its events are kept apart. Export them "* ]]

  job mine "$P" "$notify" "$events"
  silent                                            # it has both
  job mine "$P" 'EnvironmentFile=/x/env'
  silent                                            # it may have them
  job mine "$P" "$notify"
  mkdir -p "$UNITS/mine.service.d"
  printf '[Service]\n%s\n' "$events" >"$UNITS/mine.service.d/hub.conf"
  silent                                            # a drop-in adds the other one
}

# ---- orphan tests ------------------------------------------------------------

@test "orphan tests: a folder nothing runs, and its twin that CI runs" {
  track tests/test_a.py
  ci 'echo build'
  finds "orphan tests: tests"
  [ "$output" = "orphan tests: tests — 1 of 1 test files here are run by no CI workflow, package script, gate file or configured command: test_a.py. Add them to one, or delete them." ]
  ci 'pytest tests'
  finds
}

@test "orphan tests: names the highest folder, once, and at most three files" {
  track old/a/test_1.py
  track old/a/test_2.py
  track old/b/test_3.py
  track old/b/test_4.py
  track tests/test_5.py
  track tests/test_6.py
  ci 'pytest tests/test_5.py'
  finds "orphan tests: old" "orphan tests: tests"
  [[ "$output" == *"4 of 4 test files here"*": a/test_1.py, a/test_2.py, b/test_3.py and 1 more."* ]]
  [[ "$output" == *"1 of 2 test files here"*": test_6.py."* ]]
}

@test "orphan tests: every kind of test file, and only real ones" {
  track a/x.bats
  track b/x_test.py
  track c/x.spec.ts
  track d/speed_test.py 'print("a tool, not a test")'
  track vendor/e/test_x.py
  track tests/fixtures/f/test_x.py
  finds "orphan tests: a" "orphan tests: b" "orphan tests: c"
}

@test "orphan tests: silent for each way a project can run them" {
  # reached <command>...: with this set up, nothing is reported. Then start over.
  reached() {
    finds || { echo "reported although reached by: $1"; return 1; }
    git -C "$P" rm -rqf --cached . && find "$P" -mindepth 1 -maxdepth 1 ! -name .git ! -name .agents -exec rm -rf {} +
    rm -f "$P/.agents/gates.md"; config '[build]'
    track tests/test_a.py; track tests/a.bats; track tests/a.test.mjs
  }
  config '[build]'
  track tests/test_a.py; track tests/a.bats; track tests/a.test.mjs
  finds "orphan tests: tests"
  ci 'pytest; bats -r tests; node --test';                           reached "CI, by runner"
  ci 'python3 tests/test_a.py; bats tests/a.bats; node --test tests/*.test.mjs'; reached "CI, by name"
  ci 'cd "$APP" && pytest tests && bats tests && npx jest tests';    reached "CI, in a folder"
  ci 'bash ci/all.sh'; track ci/all.sh 'bash ci/more.sh'
  track ci/more.sh $'bats "$@"\npytest "$@"\nnpx vitest run'; reached "CI, by a script that calls a script"
  track package.json '{"scripts":{"test":"pytest && bats tests && node run.mjs"}}'
  track run.mjs "import { startVitest } from 'vitest/node'"; reached "a package script that calls a script"
  track package.json '{"scripts":{"test":"mocha"}}'
  track Makefile $'check:\n\tpytest\n\tbats tests'; reached "a package script and a Makefile"
  track .githooks/pre-push 'pytest; bats tests; npx jest'; reached "a git hook"
  printf 'Run pytest and jest, then `bats tests/`.\n' >"$P/.agents/gates.md"; reached "the gate file"
  config '[release]' 'test_cmd = "pytest"' '[[medic.checks]]' 'name = "t"' 'cmd = "bats tests; npx jest"'
  reached "configured commands"
  track .github/workflows/ci.yml 'jobs: {t: {uses: some-org/ci/.github/workflows/all.yml@v1}}'
  reached "a workflow from another repository"
  ci 'bazel test //...'; reached "a task runner it cannot read"
}

@test "orphan tests: an option that names a test file does not narrow the run" {
  track tests/test_api.py; track tests/test_slow.py; track web/a.test.ts; track web/a.e2e.spec.ts
  local js='npx vitest run' run
  for run in 'pytest --ignore=tests/test_slow.py' 'pytest -k "not test_slow"' 'pytest --deselect tests/test_slow.py::test_a' \
    'pytest --junitxml=reports/test_results.xml' 'pytest > test_output.log' 'python setup.py test'; do
    ci "$run; $js"
    finds || { echo "reported with: $run"; return 1; }
  done
  for run in 'npx vitest run --exclude "**/*.e2e.spec.ts"' 'npx jest --testPathIgnorePatterns e2e/a.spec.ts' \
    'npx jest --collectCoverageFrom="!src/**/*.test.js"' 'npx vitest run --coverage.exclude="src/**/*.test.ts"' 'npx tap'; do
    ci "$run; pytest"
    finds || { echo "reported with: $run"; return 1; }
  done
  ci "pytest tests/test_api.py; $js"
  finds "orphan tests: tests"
}

@test "orphan tests: silent for a project inside a larger repository" {
  track web/tests/test_a.py
  mkdir -p "$P/web/.agents"
  printf '[build]\n' >"$P/web/.agents/config.toml"
  P="$P/web"
  finds
}

@test "orphan tests: words that only look like running them do not count" {
  track tests/test_a.py
  track lib/names.py 'is_test = name.startswith("test_") or ".test." in name'
  track scripts/other-repo.sh '"$repo/bin/python" -m pytest --durations=5 "${tests[@]}"'
  track pnpm-lock.yaml '- pytest'
  ci 'pip install pytest'
  finds "orphan tests: tests"
}

# ---- config ------------------------------------------------------------------

@test "config: a key nothing reads, and its twins that something reads" {
  config '[scribe]' 'forbid_zebra_moves = true' '[[medic.checks]]' 'name = "x"' 'cmd = "true"' 'zebra_level = 3'
  finds "config: [[medic.checks]] zebra_level" "config: [scribe] forbid_zebra_moves"
  [[ "$output" == *"no Shipyard code or prompt names this key, so nothing enforces it. Correct its spelling, name it in the role's prompt, or remove it." ]]
  printf '\nHonor forbid_zebra_moves.\n' >>"$P/.agents/scribe.md"
  track scripts/check.py 'print(config["zebra_level"])'
  finds
}

@test "config: silent about sections that are not Shipyard's to judge" {
  config '[write_ticket]' 'zebra_style = "short"' '[my_app]' 'zebra_port = 1'
  finds
}

@test "config: every key the docs and fixtures use is known" {
  local file
  for file in "$FIXTURES_DIR"/*.toml; do
    cp "$file" "$P/.agents/config.toml"
    audit
    [ "$status" -lt 2 ]
    [ -z "$(subjects | grep '^config: ')" ] || { echo "$file: $output"; return 1; }
  done
}

# ---- ignore ------------------------------------------------------------------

@test "ignore: silences one finding by its exact text" {
  config '[build]' 'forbidden_paths = ["src/old/**", "src/older/**"]' '[doctor]' 'ignore = ["fence: src/old/**"]'
  finds "fence: src/older/**"
  local whole="$output"
  config '[build]' 'forbidden_paths = ["src/older/**"]' '[doctor]' "ignore = ['''$whole''']"
  finds
}

@test "ignore: an entry that matches nothing is a finding" {
  config '[build]' 'forbidden_paths = ["src/old/**"]' '[doctor]' 'ignore = ["fence: src/old", "check: [[medic.checks]]"]'
  finds "fence: src/old/**" "ignore: fence: src/old" "ignore: check: [[medic.checks]]"
  [[ "$output" == *"this [doctor] ignore entry matches no finding. Remove it, or fix its text." ]]
}

# ---- could not run -----------------------------------------------------------

@test "exit 2 with the reason when it cannot run, never a pass" {
  cannot() { audit; echo "$output$stderr"; [ "$status" -eq 2 ] && [ -z "$output" ] && [[ "$stderr" == "gate-audit: "*"$1"* ]]; }
  config '[doctor]' 'ignore = "fence: src/old/**"'
  cannot '[doctor] ignore must be a list'
  config '[build' ; cannot ''
  rm "$P/.agents/config.toml"; cannot 'config.toml'
  config '[build]' 'forbidden_paths = ["src/old/**"]'
  rm -rf "$P/.git"; cannot 'not a git repository'
  config '[build]'; finds                           # without a fence it needs no git
}

@test "by hand, without the jobs, it says which checks it skipped" {
  config '[[medic.checks]]' 'name = "x"' 'cmd = "true"' '[doctor]' 'ignore = ["check: [[medic.checks]]"]'
  run --separate-stderr python3 "$AUDIT" --project "$P"
  [ "$status" -eq 0 ]
  [ -z "$output" ]
  [[ "$stderr" == *"skipped the check and unit env checks"*"install.sh --doctor"* ]]
}

# ---- doctor ------------------------------------------------------------------

inst() { bash "$QUARTET_ROOT/install.sh" --project "$P" "$@"; }
doctor() { run --separate-stderr inst --doctor; echo "$output"; echo "$stderr"; }

@test "without a level doctor's findings and exit code are what they were" {
  P="$(make_fixture_project docp clean-install.toml)"
  export QUARTET_EVENTS_DIR="$EVENTS_DIR"
  inst >/dev/null
  fixture_replace_in_place "$P/.agents/config.toml" '^\[build\]$' '[build]\nforbidden_paths = ["src/old/**"]'
  doctor
  [ "$status" -eq 0 ]
  [ -z "$output" ]
  [[ "$stderr" == *"note: fence: src/old/** — "*"crew install clean"* ]]
}

@test "doctor prints each finding as its own, and none for a healthy install" {
  P="$(make_fixture_project docp clean-install.toml)"
  export QUARTET_EVENTS_DIR="$EVENTS_DIR"
  inst --level 4 >/dev/null
  doctor
  [ "$status" -eq 0 ]
  [ -z "$output" ]
  fixture_replace_in_place "$P/.agents/config.toml" '^\[build\]$' '[build]\nforbidden_paths = ["src/old/**"]'
  doctor
  [ "$status" -eq 1 ]
  [ "$output" = "DOCTOR fence: src/old/** — [build] forbidden_paths names it, but no tracked file matches it. Point it at where the code is now, or remove it." ]
  [[ "$stderr" == *"1 finding(s)"* ]]
  printf '\n[doctor]\nignore = ["fence: src/old/**"]\n' >>"$P/.agents/config.toml"
  doctor
  [ "$status" -eq 0 ]
}

@test "doctor knows the jobs: a crew that cannot report, and a check without a medic" {
  local scheduler
  for scheduler in systemd launchd; do
    export SHIPYARD_SCHEDULER="$scheduler" QUARTET_EVENTS_DIR="$EVENTS_DIR"
    P="$(make_fixture_project "hub-$scheduler" clean-install.toml)"
    inst --level 4 >/dev/null
    P="$(make_fixture_project "docp-$scheduler" clean-install.toml)"
    (unset QUARTET_NOTIFY_CMD QUARTET_EVENTS_DIR; inst --level 4 >/dev/null)
    doctor
    [ "$status" -eq 1 ]
    [ "$(grep -c '^DOCTOR unit env: .*has no QUARTET_NOTIFY_CMD or QUARTET_EVENTS_DIR' <<<"$output")" -eq 5 ]
    [ "$(grep -vc '^DOCTOR unit env: ' <<<"$output")" -eq 0 ]
    inst >/dev/null
    doctor
    [ "$status" -eq 0 ]
  done
  export SHIPYARD_SCHEDULER=systemd
  P="$(make_fixture_project solo clean-install.toml)"
  fixture_replace_in_place "$P/.agents/config.toml" '(?s)^\[install\.timers\].*' \
    '[install]\nlevel = 4\nagents = ["scribe"]\n[[medic.checks]]\nname = "disk"\ncmd = "true"'
  inst >/dev/null
  doctor
  [ "$output" = "DOCTOR check: [[medic.checks]] — no medic job is scheduled, so nothing runs disk. Schedule medic, or remove the entries." ]
}

@test "doctor: an audit that cannot run is a finding that says why" {
  P="$(make_fixture_project docp clean-install.toml)"
  export QUARTET_EVENTS_DIR="$EVENTS_DIR"
  inst --level 4 >/dev/null
  printf '\n[doctor]\nignore = "all of it"\n' >>"$P/.agents/config.toml"
  doctor
  [ "$status" -eq 1 ]
  [[ "$output" == "DOCTOR audit: could not run the gate checks: gate-audit: [doctor] ignore must be a list"*"Fix that, then run doctor again." ]]
}
