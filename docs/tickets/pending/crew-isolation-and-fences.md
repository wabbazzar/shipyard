# Keep crew builds off the shared checkout and enforce path fences in code

- **Created:** 2026-12-29
- **Owner:** wabbazzar
- **Status:** Pending
- **Priority:** high
- **Type:** feature
- **Estimated Points:** 5 in 1 phase

## Summary

At level 4 and 5 every build runs in its own worktree on its own branch, and a
script checks the changed files against `forbidden_paths` before a pull request
opens.

## Problem / Background

Ticket builds run in the shared checkout and are asked in prose to use a branch.
Two past runs committed straight to trunk. `forbidden_paths` appears only in the
prompt, and ticket builds are not given it at all, so nothing but the model's
attention protects auth, mail and deploy code.

## Technical Requirements

- With a level of 4 or 5, runner code (not the model) creates
  `<worktree_dir>/build-<ticket>` on `build/<ticket>` from the remote trunk, runs
  the model there, checks the fence, pushes, opens the pull request, and removes
  the worktree. Without a level, today's path is unchanged.
- `agents/lib/path-fence.py --base REF --head REF` compares the branch with
  `forbidden_paths` and `in_scope_paths`: renames count on both sides, deletions
  count, and a change to the fence itself is refused. Exit 0 inside, 1 outside
  (names the files), 2 cannot tell. Anything but 0 stops the pull request, keeps
  the branch locally, and notifies the owner once.
- Used by nightly, ticket and incident builds. The patterns mean the same thing
  as the ones shown in the prompt.
- `[build] worktree_setup` is an optional command for files a fresh worktree
  lacks.

## Implementation Plan

### Phase 1 (5 pts)
**Files:** `agents/build/runner.sh`, `agents/build/work-queue.py`,
`agents/lib/path-fence.py`, `tests/path-fence.bats`, `tests/build-worktree.bats`.
**Gate classes:** shell scripts, bats suite, runner changes, config-gated
additivity.
**Delegation: single builder, then an adversarial review.**

## Definition of Done

- [ ] A stubbed model that edits a forbidden file, renames one, or edits the
      fence never gets a pull request, in all three build modes.
- [ ] The shared checkout has the same branch, commit and files before and after
      a level 4 build, including a build that crashes or is killed.
- [ ] No worktree is left behind after success, failure or timeout.
- [ ] With no level set the existing build tests pass unchanged.
