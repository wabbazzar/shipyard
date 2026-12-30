# One deploy script that checks the live site and rolls back

- **Created:** 2026-12-29
- **Owner:** wabbazzar
- **Status:** Built
- **Priority:** high
- **Type:** feature
- **Estimated Points:** 13 across 3 phases (each ≤5)

## Summary

Level 2 brings one deploy script for static sites: build in a private worktree,
test, publish, confirm that the live site serves the new commit, and put the
previous release back if it does not.

## Problem / Background

Three apps run three hand-copied deployers. None of them requests the live site
after publishing and none can roll back. Two build in the working checkout, where
a dirty tree stops deploys; one of those stops silently, and once left a site
stale for a week. One app has no drift alert at all.

## Technical Requirements

- `kit/deploy/static-deploy.py --project DIR`, Python 3.11+ standard library,
  with `--check`, `--rollback`, `--ref SHA`, `--retry`, `--status`, `--dry-run`.
  Timer, manual and rollback runs take the same lock. No `[deploy]` table: exit 3
  and touch nothing.
- Builds only in a private worktree at the target commit, with repository hooks
  off. The working checkout's branch and state never matter.
- Order: config, lock, recover, fetch, choose, checkout, install, test, build,
  completeness, stage, smoke, publish, verify, record.
- Publishes in place, hashed files first and the commit stamp last, then deletes
  what the release before had brought and this one lacks. Old hashed files stay
  14 days longer. The web root is never created and never a symlink.
- What no release brought stays, except at `live_404` addresses and as a
  compressed copy of a file in the release. What a release takes the place of is
  kept, and comes back when the release is taken back.
- Verify over loopback: the stamp is the target commit, the shell and every
  script and style match the staged bytes, listed paths answer, listed secrets
  paths are 404. Failure republishes the previous release and verifies that.
- An interrupted publish is recovered at the next start from a journal.
- A commit that failed twice is held, and reported once.
- `--check` for `[[medic.checks]]`: 0 current or within the grace period, 1 drift
  with the recorded reason, 75 cannot tell.
- Secrets: only names listed in `env_allow` leave the env file. A missing one is
  reported by name, never by value.
- The timer and service come from `[deploy]`, with memory and time limits in the
  unit.

## Implementation Plan

### Phase 1: build, stage, publish, verify, roll back (5 pts)
### Phase 2: hold, recover, check, prune, drift, notify (5 pts)
### Phase 3: installer units, doctor, docs (3 pts)

**Files:** `kit/deploy/static-deploy.py`, `install.sh`, `tests/deploy-kit.bats`,
`tests/deploy-kill.bats`, `tests/deploy-smoke.bats`, `tests/deploy-install.bats`,
`agents/medic/check-examples/frontend-deploy-drift.sh`, `docs/OPERATIONS.md`.
**Gate classes:** bats suite with a local web server and bare git remote,
installer changes.
**Delegation: single builder, then an adversarial review.**

## Definition of Done

- [x] Each past incident has a case: dirty checkout, checkout ahead of the
      remote, rewritten remote, changed lockfile, partial build, killed while
      publishing, live site serving something else, a red commit retried every
      minute, a hanging fetch.
- [x] Killing the script at every step leaves a site that is entirely the old or
      entirely the new release after the next run. `tests/deploy-kill.bats` kills
      it before each change to the disk, and halfway through the file it wrote
      last. It also plays random lives of a web root, with people, full disks and
      kills, and compares the result with a model after every step.
- [x] A real end-to-end run in a sandbox with a real web server: Caddy over
      HTTPS, npm, Node and Chromium. Then the files that the three apps serve
      today, each behind its own Caddy rules, with smoke off.

## Out of scope

Switching any live site to this script. Each site is its own ticket, with the
owner's go-ahead.
