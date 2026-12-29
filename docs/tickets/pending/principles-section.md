# Install the engineering principles with every project

- **Created:** 2026-12-29
- **Owner:** wabbazzar
- **Status:** Pending
- **Priority:** high
- **Type:** feature
- **Estimated Points:** 3 in 1 phase

## Summary

Every project that sets a level gets the same short "Engineering principles"
section in its instruction file, kept current the way the worktree hygiene
section already is. `gates.md` gains a class for regression proof.

## Problem / Background

Twelve principles recur across the hardened apps, each written differently in
each repo and mostly in prose: prove it before claiming it, look at the rendered
page at phone size, reproduce before fixing, merged is not live. A new project
starts with none of them.

The installer can already manage one section, with limits. It is hard-coded to
one heading, it treats any later heading as the end of the section, and it
writes to both `CLAUDE.md` and `AGENTS.md`. In a repo whose `CLAUDE.md` only
points to `AGENTS.md` the text loads twice. In a repo with only `AGENTS.md` it
creates a `CLAUDE.md` that never mentions the real instructions.

## Technical Requirements

- `agents/lib/principles-section.md` holds the text: twelve numbered items, under
  400 words, no project names, dates or subheadings.
- The section helper takes a heading and a source file. Both sections use it. A
  section ends at the next heading of the same or higher level.
- One target per project: `AGENTS.md` alone when `CLAUDE.md` only points to it;
  a new `CLAUDE.md` is a pointer when `AGENTS.md` already exists.
- Installed by install and `--relink` only when a level is set. Without a level
  nothing changes and doctor stays silent, so no existing project drifts.
- Text the project added inside the section is replaced; text outside is never
  touched. Doctor reports a missing or old section as `principles: ...`.
- `skills/gates.md.template` gains a gate class "regression proof": a bug fix
  shows its test failing before the fix and passing after. `polish-ticket` and
  `execute-ticket` already read the classes from that file.

## Implementation Plan

### Phase 1 (3 pts)
**Files:** `agents/lib/principles-section.md`, `install.sh`,
`skills/gates.md.template`, `tests/hygiene.bats`, `tests/principles.bats`.
**Gate classes:** shell scripts, bats suite, config-gated additivity.
**Delegation: single builder.**

## Definition of Done

- [ ] Install at level 0 writes the section once; a second install changes nothing.
- [ ] Bridge-only and `AGENTS.md`-only repos end up with one copy of the text.
- [ ] Editing the source file makes doctor report drift, and `--relink` fixes it.
- [ ] A project without a level is untouched, and existing hygiene tests pass.
