#!/usr/bin/env bats
#
# bug-audit-contract.bats — what the shared bug-audit skill promises. A model
# reads the file on every run, so these pin the rules that keep an audit honest.

setup() {
  ROOT="$BATS_TEST_DIRNAME/.."
  SKILL="$ROOT/skills/bug-audit/SKILL.md"
}

# says <file> <text> — the file contains the text, however its lines wrap.
says() { tr -s '[:space:]' ' ' <"$1" | grep -Fiq -- "$2"; }

@test "bug-audit is a shared skill, and claims no crew that does not run it" {
  grep -Fxq 'name: bug-audit' "$SKILL"
  grep -Fxq 'roles: [human]' "$SKILL"
  grep -Fxq 'disposition: adapted' "$SKILL"
  grep -Fxq 'kind: shared' "$SKILL"
}

@test "the skill stays under 150 lines and names no project" {
  [ "$(wc -l <"$SKILL")" -lt 150 ]
  ! grep -Eqi 'TODO|TBD|bopthere|shredly|/home/' "$SKILL" || false
}

@test "an audit changes no code and never writes to live data" {
  says "$SKILL" 'Change no code'
  says "$SKILL" 'Never write to live data'
}

@test "one file serves a session and a headless run" {
  says "$SKILL" 'Headless: never ask'
}

@test "the starter probe list has a result and a last-run date for every probe" {
  says "$SKILL" '`.agents/bug-audit/probes.md`'
  grep -Fxq '| Probe | Command | Expected | Last ran | Result |' "$SKILL"
}

@test "a probe that did not run is reported as not run, never as clean" {
  says "$SKILL" 'not run'
  says "$SKILL" 'Not run is never clean'
}

@test "stale probes and probes that match nothing are findings about the audit" {
  says "$SKILL" 'retired table is a finding about the audit'
  says "$SKILL" 'Zero things, far fewer than last time, or hits on nearly everything is a finding about the audit'
  says "$SKILL" 'feed it one bad input and see it complain'
}

@test "only what reproduces is reported, and each cause gets one ticket" {
  says "$SKILL" 'does not reproduce'
  says "$SKILL" 'Nothing reproduced'
  says "$SKILL" 'One ticket per cause'
}

@test "tickets go through bugfix, which both files stop before the build" {
  says "$SKILL" '`/bugfix`'
  says "$SKILL" 'Do not run `polish-ticket`'
  says "$ROOT/skills/bugfix/SKILL.md" 'Called by `/bug-audit`'
}
