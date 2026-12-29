# Commit, push and CI gates that install with level 1

- **Created:** 2026-12-29
- **Owner:** wabbazzar
- **Status:** Built
- **Priority:** high
- **Type:** feature
- **Estimated Points:** 10 across 2 phases (each ≤5)

## Summary

Level 1 installs working gates: a secret scan on every commit and push, the
project's tests before landing, proof for bug fixes, and the same checks in CI.

## Problem / Background

Each app hand-copied its gates and each copy has a hole. Two commit hooks throw
away the test runner's exit code, so a run that crashes passes. Two secret scans
have no pattern for private keys. One repo has no CI and no hooks at all.
Shipyard's own scanner prints the whole matching line into public CI logs.

The best implementation in the fleet scans exactly what is staged and every
commit about to be pushed, never prints what it matched, and fails when it
cannot run. That is the one to generalize.

## Technical Requirements

- One file, `kit/gates/shipyard-gates.py`, Python 3.11+ standard library only,
  copied into the project as a tracked managed file so CI and other machines
  need no Shipyard checkout. Doctor reports a copy that differs from the source.
- Commands: `secrets [--staged | --push | --tree]`, `commit`, `message FILE`,
  `push`, `ci`, `self-test`. Exit 0 pass, 1 blocked, 2 could not run. Hooks treat
  2 as blocked.
- `secrets` profile: private keys, provider tokens, passwords in URLs, private
  file types such as `.env`. `public` profile adds home paths, email addresses,
  phone numbers and private host names. A finding names the file, line and rule,
  never the matched text. `leak-allow` on a line is honored and counted.
- `push` scans every outgoing commit, not just the tip, and runs the project's
  `test_cmd` and `typecheck` with their real exit codes. A missing command is a
  failure that names the config key, not a skip.
- `message` rejects a `fix:` commit that changes no test, unless the message
  has a `No-test: <reason>` line.
- Hooks: `pre-commit`, `commit-msg`, `pre-push`, each a three-line shim. An
  existing hook is never overwritten or silently disabled: if `core.hooksPath`
  is unset and `.git/hooks` holds real hooks, the shim runs them too. If a
  project manages its own hooks, the installer leaves them alone and doctor
  checks that they call the scan.
- CI: `.github/workflows/shipyard-gates.yml`, created when no workflow runs the
  gates, never rewriting a project's workflow.
- Config: `[gates] profile = "secrets"`, `hooks = "managed" | "project"`,
  `test_cmd` and `typecheck` falling back to `[release]`.
- `scripts/leak-check.sh` becomes a thin wrapper around the same scanner.

## Implementation Plan

### Phase 1: the scanner and commands (5 pts)
**Files:** `kit/gates/shipyard-gates.py`, `scripts/leak-check.sh`,
`tests/gate-kit.bats`, `tests/leak-check.bats`.

### Phase 2: hooks, CI, installer, doctor (5 pts)
**Files:** `kit/gates/hooks/`, `kit/gates/ci.yml`, `install.sh`, docs.

**Gate classes:** shell scripts, bats suite, installer changes, leak-check.
**Delegation: single builder, then an adversarial security review.**

## Definition of Done

Each item is a case in `tests/gate-kit.bats` or `tests/gate-kit-install.bats`.

- [x] `self-test` plants one example per rule and fails if any is missed.
- [x] A secret staged and then removed from the working copy is still caught. So
      is one added and removed in two unpushed commits.
- [x] A test command that exits 1 without printing anything blocks the push.
- [x] Installing over an existing `.git/hooks/pre-push` keeps that hook running.
- [x] Level 0 and unset installs contain none of this.

## As built, where the text above left a choice

- The hooks go into `shipyard-hooks` inside the Git folder, with their own copy of
  the script, and `core.hooksPath` names that folder. A tracked hooks folder
  would vanish, and the gates with it, on every branch that predates it.
- The project's own hook of the same name runs first, then the gate. All shims
  are one file. Hooks with other names, such as `post-commit`, get one too.
- `[gates] allow = ["rule:file"]` was added, for files that cannot carry a
  `leak-allow` marker.
- A push skips only commits that the remote has at that moment, which it asks
  the remote. Remote branches on record can be out of date, or belong to the
  repository that the URL named before.
- A missing `test_cmd` or `typecheck` is exit 2 (could not run), not 1.
