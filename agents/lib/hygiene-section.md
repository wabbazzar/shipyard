## Worktree hygiene — MANDATORY

The working tree must be clean before and after every task. A dirty tree
aborts the build crew, blocks deploys, and pages the owner.

1. **Before writing any file:** run `git status`. If there are changes you did
   not make, stop and find their owner; do not pile work on top of them.
2. **Before ending any task or session:** commit every change you made, with
   explicit `git add <files>` (never `-A`), or revert it. There is no "commit
   later".
3. **No untracked leftovers.** Every file you create is committed or added to
   `.gitignore` in the same commit. Scratch files live outside the repo.
4. **Extra git worktrees are temporary.** When the branch is merged or
   abandoned, `git worktree remove` it and delete the branch. Push a branch
   that still has unmerged work before removing its worktree. Never leave a
   worktree behind in `/tmp` or under the repo.
5. **No stashes left behind.** Apply or drop your stash before ending.
6. **Prove it:** `git status --short` prints nothing, and `git worktree list`
   shows only worktrees in active use right now.
