# Doctor checks that the gates still work

- **Created:** 2026-12-29
- **Owner:** wabbazzar
- **Status:** Built
- **Priority:** high
- **Type:** feature
- **Estimated Points:** 5 in 1 phase

## Summary

`install.sh --doctor` also reports gates that exist on paper but check nothing:
fences around folders that are gone, tests nobody runs, a filled-in-looking gate
file that is still the template.

## Problem / Background

Doctor proves that files and jobs are installed. It does not notice when they
have stopped meaning anything. All of these are live today in installed
projects:

- forbidden paths that match no file, because the code moved;
- a medic check with no medic job to run it;
- a configured script path that does not exist;
- a `gates.md` that is still the unedited template;
- crew jobs installed without a notify command, so four failed nights paged
  nobody;
- a test folder that neither CI nor any configured command runs;
- a config key that no code reads.

## Technical Requirements

- `agents/lib/gate-audit.py --project DIR` prints one `class: detail` line per
  finding, exit 0 clean, 1 findings, 2 cannot run. Doctor calls it and emits the
  lines as its own.
- Read-only, offline, under one second, and no scheduler calls. Doctor passes in
  what it already knows about jobs.
- Checks:
  - `fence`: a `[build] forbidden_paths` or `in_scope_paths` pattern that matches
    no tracked file and is not ignored by git either;
  - `check`: `[[medic.checks]]` or `[[medic.probes]]` when no medic job is
    scheduled;
  - `path`: a repository-relative script named in the config that is missing;
  - `gates`: `gates.md` still holding template placeholders;
  - `unit env`: a crew job without `QUARTET_NOTIFY_CMD` or `QUARTET_EVENTS_DIR`
    when a sibling project's jobs from the same checkout have them;
  - `orphan tests`: a tracked test file that no CI workflow, package script,
    gate file or configured command can reach. Say which folder, once.
  - `config`: a key in a Shipyard section that no code reads.
- `[doctor] ignore = ["fence: src/old/**"]` silences one finding by its exact
  text. An ignore that matches nothing is itself a finding.
- A healthy project prints nothing. Precision comes first: a check that cannot
  be sure stays silent.

## Implementation Plan

### Phase 1 (5 pts)
**Files:** `agents/lib/gate-audit.py`, `install.sh` (one call in `run_doctor`),
`tests/gate-audit.bats`, `docs/INSTALL.md` (finding table).
**Gate classes:** bats suite, shell scripts, installer changes.
**Delegation: single builder.**

## Definition of Done

- [x] Each check has a fixture that triggers exactly its finding and a healthy
      twin that triggers none. `tests/gate-audit.bats`, 27 cases.
- [x] Run read-only against every installed project, the findings are all true.
      List them in the pull request. Eleven projects, 50 findings, each checked
      by hand.
- [x] Doctor still finishes within its documented second on the largest project.
      0.22 s with 12,117 tracked files. The audit runs beside doctor's other
      checks and adds at most 0.03 s. Two smaller projects already took 1.2 s and
      1.4 s before this ticket, and still do; most of the first is
      `scripts/ticket-lifecycle.sh`.
