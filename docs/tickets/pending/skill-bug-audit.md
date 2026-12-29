# Generic `bug-audit` skill

- **Created:** 2026-12-29
- **Owner:** wabbazzar
- **Status:** Pending
- **Priority:** medium
- **Type:** feature
- **Estimated Points:** 3 in 1 phase

## Summary

A shared skill that sweeps a project for bugs nobody has reported yet, from the
project's own probes and its past failures, and turns confirmed ones into
tickets.

## Problem / Background

Two apps grew their own `bug-audit` skill and both find real bugs before users
do. Each is tied to its app. `coverage-audit` asks a different question: which
gaps let past bugs through.

## Technical Requirements

- `skills/bug-audit/SKILL.md`: gather probes, run them, confirm each finding with
  a reproduction, drop what does not reproduce, write tickets through
  `/bugfix`. It changes no code.
- Project-owned parts live in `.agents/bug-audit/`: a list of probes, their
  expected result and when each last ran. The skill explains how to start one.
- A probe that did not run is reported as not run. An audit that reads retired
  tables or matches nothing is a finding about the audit.
- Works headless and in a session from the same file.
- A project's own `bug-audit` folder is never replaced: the installer already
  refuses, and the message says what to move where.
- Joins the shared skill list, the deck and every place that counts the skills.

## Implementation Plan

### Phase 1 (3 pts)
**Files:** `skills/bug-audit/SKILL.md`, `install.sh` (`GENERIC_SKILLS`),
`docs/deck-editorial.json`, generated deck data, skill-list tests, docs.
**Gate classes:** skills and deck, bats suite.
**Delegation: single builder.**

## Definition of Done

- [ ] The skill installs, the deck regenerates identically, all counts agree.
- [ ] A project with its own `bug-audit` folder keeps it and gets a clear message.
- [ ] One trial run on a real project produces confirmed findings or an honest
      "nothing reproduced", with probes that did not run listed.
