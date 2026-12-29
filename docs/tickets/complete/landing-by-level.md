# Let the level decide which pull requests merge by themselves

- **Created:** 2026-12-29
- **Owner:** wabbazzar
- **Status:** Built 2026-12-29
- **Priority:** high
- **Type:** feature
- **Estimated Points:** 5 in 1 phase

## Summary

The operator's pull-request watcher merges crew work only at level 5. Below it,
a green crew pull request waits for the owner with a label and one message.

## Problem / Background

The watcher merges every green pull request in every repository it serves. The
crew's work and a person's work look the same to it, because both come from the
same GitHub account, and `can_merge = false` changes nothing. The approved
policy is that the level decides, and that crew-written changes to Shipyard
itself always wait for the owner.

## Technical Requirements

- One pure function decides, called when a pull request becomes a candidate and
  again immediately before merging, with files and level read fresh:
  1. drafts, `hold` labels, forks, wrong base, red or missing checks: as today;
  2. opened by a bot: held;
  3. `land/*` branches (a person's own landing): merge;
  4. changes only inside the repository's `docs_paths`: merge;
  5. no level set: today's rule for that repository;
  6. level 5: merge;
  7. anything else: held.
- The level comes from `.agents/config.toml` on the remote base branch, so a
  pull request cannot raise its own level. A value in the watcher's registry
  wins, for repositories that do not track their config.
- Unreadable or invalid config counts as level 4 for that repository only.
- Held means: `ready-for-review` label, one notification per head commit, and no
  branch updates. The owner merges on GitHub.
- Crew runs never use `land/*`: when `QUARTET_ROLE` is set the landing script
  pushes `crew/<role>/<sha>`.

## Implementation Plan

### Phase 1 (5 pts)
The watcher and landing script live in the operator's hub repository, so the
code lands there. Moving them into `kit/land/` is a later ticket.
**Files (hub):** `scripts/pr_watch.py`, `scripts/land.sh`, their tests, the
watcher registry. **Files (here):** `docs/INSTALL.md`.
**Gate classes:** the hub's CI, plus a replay of recent pull requests through the
old and new decision with every difference explained.
**Delegation: single builder, then an adversarial review.**

## Definition of Done

- [x] With no level set anywhere, a replay of at least 50 recent pull requests
      gives the same decisions as before.
- [x] A held pull request produces exactly one message over 100 cycles.
- [x] A pull request that raises the level in its own diff is still held.
- [x] One repository's broken config does not stop the others.
- [x] Shipyard is registered at level 4, and a crew pull request there is held.

## As built

- The replay covered 363 pull requests in 13 situations each: 4719 decisions,
  none different while no level is set. With Shipyard at level 4, 111 differ,
  all on 21 Shipyard pull requests that did not come from `land/*`.
- Rule 5 runs right after rule 2, so a repository without a level keeps its own
  rule for landings and documentation too.
- Rule 2 applies without a level as well: a pull request opened by a bot now
  waits for the owner. None of the replayed ones was.
- A missing config file means no level. A file that cannot be read, or a level
  that is not 0 to 5, counts as level 4.
- The message goes out the second time in a row the watcher finds the pull
  request held, so one failed read does not page the owner.
- `CLAUDE.md` counts as code, because it steers agents. A nightly refresh that
  touches it waits for the owner: 11 of the last 16 in this repository.
- The hub change lands on its own, after this repository's. The watcher reads its
  code and registry when it starts, so the rule takes effect at the restart that
  follows. Until then every green pull request merges, as before.
- A person's landing takes along any crew commit already on the shared trunk.
  Below level 5 the hold is complete only once crew builds run in worktrees of
  their own (ticket `crew-isolation-and-fences`).
