---
name: bug-audit
roles: [human]
disposition: adapted
kind: shared
description: >
  Sweep a project for bugs nobody has reported yet and turn the ones that
  reproduce into tickets. Use when asked to "audit <project>", "/bug-audit",
  "find bugs in the <generator / content / lists / phone screens>", or before a
  release. Runs the probes the project keeps in `.agents/bug-audit/`, adds new
  ones from its past failures, drops every hit that does not reproduce, and
  lists every probe that did not run. Changes no code and never writes to live
  data. For one known bug use bugfix; for "why did our checks miss the bugs
  users reported" use coverage-audit.
---

# bug-audit

Tests prove the cases someone thought of. An audit looks where nobody did. It
ends with a few bugs that reproduce, one ticket each, and an honest list of what
was not checked.

The same file serves a session and a scheduled run. Headless: never ask. Take
the safe choice and put the question in the report.

## Rules

- **Change no code.** The audit may write only to `.agents/bug-audit/`, to
  tickets and to a scratch folder. Fixing a typo on the way changes what you are
  measuring.
- **Never write to live data or a live service.** Open live data read-only at
  the connection, not by promising to be careful, and report counts and row ids,
  never what a person wrote. Run anything that can write (taps, form posts, jobs,
  messages) only against a separate copy with its own data. A local dev server
  may still talk to production: check where its calls go. No safe copy means the
  probe does not run.
- **No paid model or outside service in a loop.** Probe the code around it with
  saved answers.
- **Not run is never clean.** A probe that was skipped, timed out or could not
  start is listed as not run, with the reason.

## The project's probes

A probe is one command, or a few steps, that hunts one kind of bug and says how
many things it looked at. The project owns its probes: the list is
`.agents/bug-audit/probes.md`, and scripts sit beside it.

```markdown
# Bug-audit probes

Safe copy: <commands that start and stop it, and the name of the test account>
Live data: <the command that opens it read-only>
Off limits: <actions no audit may take here>
(This file is committed. No passwords or keys.)

| Probe | Command | Expected | Last ran | Result |
|---|---|---|---|---|
| Catalog content | `python3 .agents/bug-audit/content.py` | 0 errors in 41 files | 2026-01-31 | 0 in 41 |

## Not bugs
- <something odd that is right, and why>
```

**No list yet? Start one, then run it.** Take probes from, in this order:

1. Scripts and notes already in `.agents/bug-audit/`, such as the project's older
   audit skill. Make each of its steps a row and fix the paths inside its scripts.
2. Its past failures: fix commits, closed bug tickets, Traps in
   `.agents/gates.md`. One probe per kind of mistake, aimed at the other places
   the same mistake could be.
3. The sweeps below that fit the project. Five good probes are a fine start.

| Sweep | What to look for |
|---|---|
| User corrections | What the app produced against what people changed it to. Every group of similar edits is a lead. |
| Generated results | Call the real code that composes, ranks, schedules or prices. Fix the seed and the clock, and run every combination of inputs a user can choose. Values in range, every option changes something, no blanks or repeats, two versions of one rule agree. |
| Content | Duplicates, one thing spelled two ways, links to missing entries, stated numbers that do not match what they count, placeholder text. |
| Lists | Order on first load and after reload, search with odd case, spaces and accents, the shown count, the empty state. |
| Phone screens | 390x844 with touch, top and bottom of every page. Buttons under other elements, sideways scroll, console errors. Open an action, dismiss it, then read the store: nothing may have changed. |

## Run

1. **Set up.** Note the commit and `git status --short`. Send all output to a
   folder git ignores, or one outside the project.
2. **Audit the audit.** Check that everything the probes name (commands, files,
   functions, tables, routes) still exists and is what the app uses today. A
   probe that reads a retired table is a finding about the audit. Repair it here,
   or list it as not run.
3. **Run every probe.** Keep its command, exit code, output and how many things
   it looked at. Zero things, far fewer than last time, or hits on nearly
   everything is a finding about the audit, not about the project. Before
   trusting a new or repaired probe, feed it one bad input and see it complain,
   and one good input and see it stay quiet.
4. **Try to disprove every hit.** Run it again on its own, from its recorded
   input, on the same commit. Open the real entry, row or screen. Look for the
   reason it could be right: `Not bugs`, a ticket, a comment, a test. When one
   probe has many hits, open at least five and record how many were real; repair
   or drop a probe that is mostly wrong. A hit that does not reproduce, or that
   you only read in the code, is dropped.
5. **One ticket per cause.** Merge hits that share one. If an open ticket covers
   it, add the evidence there. Otherwise take the worst first, at most five a
   run, and follow `/bugfix` with your reproduction until `write-ticket` has
   written the ticket. Stop there. Do not run `polish-ticket`: it goes on to
   build, push and deploy, and an audit has no say in that.
6. **Update `probes.md`.** New date and result for each probe that ran, never
   for one that did not. Add the new probes and anything learned for `Not bugs`.
7. **Leave it clean.** Stop what you started, by process id. Commit only
   `.agents/bug-audit/` and the tickets, the way the project lands changes. If
   you may not commit, put both in the report and leave the files as you found
   them.

## Report

```
<project> bug audit, commit <sha>: <n> confirmed, <n> dropped, <n> probes not run

1. <What a user would see, in one sentence.> <ticket path>
   Reproduce: <command or steps>   Expected / got: <both>
   <n> of <n> looked at, at `path:line`

Confirmed, no ticket yet: <the ones past five>
About the audit: <stale or empty probes>
Dropped: <hit, and why it was not a bug>
Not run: <probe, why, and what it needs>
Ran clean: <probe, and how many things it looked at>
```

"Nothing reproduced" is a good result when `Ran clean` shows the work. If every
probe failed to run, say the audit did not happen.

## Adaptation Contract

- **Parameter surface:** `.agents/bug-audit/` (probes, scripts, safe copy, off
  limits), `.agents/gates.md` for commands, and the project's ticket settings
  through `write-ticket`. Nothing about a project belongs in this file.
- **Learning surface:** the same list. A probe that keeps finding one kind of
  bug should become a test or a gate, through its ticket. A sweep every project
  needs becomes an edit here.
