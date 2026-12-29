# One setting for how much a project automates

- **Created:** 2026-12-29
- **Owner:** wabbazzar
- **Status:** Built
- **Priority:** high
- **Type:** feature
- **Estimated Points:** 9 across 2 phases (each ≤5)

## Summary

`[install] level = 0..5` decides how much of Shipyard a project gets: from
principles and skills only, up to a crew whose pull requests merge when green.

## Problem / Background

Automation is spread over a dozen keys, and two of the important ones do
nothing. `[medic] can_merge` and `[build] allow_no_ci` are only printed by
`--check-config`; no runner acts on them. Installing without a crew needs a
trick (`paused = true` plus `--relink`), `install.sh` demands `gh`, `claude` and
a scheduler even for that, and a project with no config cannot be installed or
audited at all.

| Level | Name | Adds |
|---|---|---|
| 0 | guide | principles, skills, the gate file |
| 1 | gates | commit, CI and landing gates |
| 2 | deploy | verified deploys, drift alerts, rollback |
| 3 | watch | crew that watches and proposes: design, release, medic |
| 4 | build | crew that opens pull requests: build, scribe |
| 5 | merge | crew pull requests merge when green |

## Technical Requirements

- `agents/lib/level.py` is the only place that knows what a level allows.
  Installer, doctor, runners, work queue, fleet inspector and landing watcher
  all ask it. `load_config_json` returns the config with the level applied, so
  `can_merge` always shows what the level decided.
- Unset level: every consumer behaves as before.
- `install.sh --level N` writes the key. Levels 0 to 2 need only a repository:
  no config file, role prompt, `gh`, `claude` or scheduler.
- `[install] agents` narrows the crew. `--agents` with a level is refused, so
  there is one place to look.
- Turning the level down stops and removes the jobs the new level does not run,
  the release critic included.
- Every refusal comes before the first write (exit 2). A key that contradicts
  the level is refused and reported by doctor.
- At level 3 git refuses commits, branch changes, rebases and pushes that a crew
  run makes in this project. People working in the same checkout and other
  repositories are not affected. This stops accidents; what it cannot stop is
  listed in `docs/INSTALL.md`.
- Skill updates reach projects that have no crew job.
- Levels are always written with their name ("level 3, watch"). `L0` to `L5` in
  the install guide already means the six configuration layers.

## Implementation Plan

### Phase 1: installer, doctor, status (5 pts)
Level module, `--level`, role resolution, removal on the way down, doctor
findings, project registry for the relinker, status that counts only crew jobs.
**Files:** `agents/lib/level.py`, `install.sh`, `scripts/reconcile-skills.sh`,
`skills/shipyard/shipyard.sh`, `tests/install-level.bats`.
**Gate classes:** shell scripts, bats suite, config-gated additivity.
**Delegation: inline (one coherent change to the installer's control flow).**

### Phase 2: runners, queue, inspector, docs (4 pts)
**Files:** `agents/lib/crew-policy.sh`, `agents/lib/report-only-hooks/`,
`agents/lib/{load-config,spawn}.sh`, five runners, `agents/build/work-queue.py`,
`skills/shipyard/inspect.py`, `tests/crew-level.bats`, README, INSTALL, deck.
**Gate classes:** shell scripts, bats suite, config-gated additivity, deck.
**Delegation: inline (same contract as phase 1).**

## Definition of Done

- [x] `install.sh --project <bare repo> --level 1` works in one command without
      `gh`, `claude` or a scheduler, and doctor is clean afterwards.
- [x] Levels 3, 4 and 5 schedule exactly their roles; lowering the level removes
      the rest.
- [x] A commit, branch change or push attempted by a level 3 crew run fails, also
      with `--no-verify`, while a commit made by a person during that run works.
- [x] Contradicting keys are refused by install and reported by doctor.
- [x] With no level set, the existing suite passes unchanged.

## As built

- A level 3 run may stash. Refusing it was worse: the `git stash pop` that follows
  a refused stash takes a person's own changes. After a stash, a switch, a merge or
  a refused commit the branch, index and stash list are compared with what they
  were before the model call, and a difference is reported. Plain `git add` is not.
- Checked with: the whole suite; the whole suite again as a level 3 crew run; and
  the effective configuration, install and doctor output of every project that
  has this crew, before and after, without a level.

## Out of scope

What each level installs beyond the crew (gate, landing, deploy and browser
kits) and the watcher's merge rule have their own tickets.
