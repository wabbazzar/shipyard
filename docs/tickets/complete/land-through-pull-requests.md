# Land through a pull request from any project at level 1

- **Created:** 2026-12-29
- **Owner:** wabbazzar
- **Status:** Built
- **Priority:** high
- **Type:** feature
- **Estimated Points:** 5 in 1 phase

## Summary

At level 1 a finished commit reaches the trunk only after CI passes. One command
does it: `python3 scripts/shipyard-gates.py land`. It needs `gh` and nothing else.

## Problem / Background

Level 1 promises landing through pull requests, but the script and the watcher
that do it live in one operator's hub repository. A project installed anywhere
else gets CI that reports a red commit after it is already on the trunk.

The landing script already waits for the checks. It can move the trunk itself
when they pass, so a person's landing needs no watcher service. The watcher stays
useful for pull requests nobody waits for.

## Technical Requirements

- `land` runs on the trunk, with the work committed there as usual. It pushes the
  commit to `land/<sha>`, opens or reuses the pull request, waits for the checks,
  then moves the remote trunk to that same commit. It never forces.
- It lands only when at least one check ran on that exact commit and every check
  passed. No checks after a set time is a failure that says so, not a pass.
- Exit codes: 0 landed, 1 checks failed (with the failing log lines), 2 could not
  run, 3 still waiting or waits for the owner, 4 the trunk moved, rebase first.
- A crew run (`QUARTET_ROLE` set) pushes `crew/<role>/<sha>`, and moves the trunk
  only at level 5. Below that it stops with exit 3 and the pull request waits for
  the owner.
- The `pre-push` hook refuses a direct push to the trunk and names the command to
  run. It lets through the first push of a new repository and a pure revert, so a
  bad merge can be undone at once. `[gates] landing = "push"` turns the rule off.
- The level is read from the remote trunk, so a pull request cannot raise its own.

## Implementation Plan

### Phase 1 (5 pts)
**Files:** `kit/gates/shipyard-gates.py`, `tests/gate-land.bats`,
`docs/INSTALL.md`, `README.md`.
**Gate classes:** bats suite with a stand-in `gh` and a local bare remote.
**Delegation: single builder, then an adversarial review.**

## Definition of Done

- [x] A commit lands when its checks pass, and the remote trunk is that same commit.
- [x] Red, missing and pending checks never land, and each says which it was.
- [x] Checks that passed on an older commit do not land a newer one.
- [x] A trunk that moved meanwhile gives exit 4 and changes nothing.
- [x] A crew run below level 5 opens its pull request and leaves the trunk alone,
      also when the pull request itself raises the level.
- [x] A direct push to the trunk is refused with the command to run; a revert and
      a first push go through.

## As built

- The trunk moves through GitHub's API, not through a push, so the hook needs no
  exception that something else could use.
- All workflow runs of the commit count beside its checks: between two jobs of
  one workflow every check on record can be green.
- A revert counts as pure when it puts every file back exactly as it was before a
  commit that the trunk has. A revert of a revert does not: that brings the change
  back.
- A pull request for the same commit that is not a `land/*` one, such as a crew
  build, is not landed past the owner below level 5.
- Pushes to a pull request branch are scanned, and tested only in CI.
- `land_cmd` was dropped. An operator with another way to land sets
  `landing = "push"` or keeps their own hook.
