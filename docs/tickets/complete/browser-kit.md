# Layout checks that catch what unit tests cannot

- **Created:** 2026-12-29
- **Owner:** wabbazzar
- **Status:** Built; one item waits for the first run of the `browser` job on GitHub
- **Priority:** medium
- **Type:** feature
- **Estimated Points:** 8 across 2 phases (each ≤5)

## Summary

`kit/browser/` opens an app's pages in a real browser at phone and desktop sizes
and reports broken layout: content off screen, covered buttons, unreachable
controls, squashed icons.

## Problem / Background

Most bugs the owner reports from a phone are layout bugs that unit tests pass.
One app has a working audit, but it is tied to that app, misses 8 of 17 known
failures and reports false ones on a clean page. Two other apps check for
sideways scrolling with a measurement that cannot fail on emulated phones.

## Technical Requirements

- `auditLayout(page, options)` returns `[{rule, element, detail}]`; a runner,
  `layout-audit.mjs`, takes routes, states, sizes and themes.
- Default rules: page-h-scroll, escape-x, escape-fixed-y, box-overflow,
  icon-squashed, off-center-fixed, covered, nested-scroll, scroller-escape,
  unreachable, sibling-overlap, safe-area, top-edge-fill. Opt in: touch-target,
  theme-leak. The runner also fails on uncaught page errors, failed requests for
  the page, and unexpected redirects.
- Measure with `documentElement.clientWidth`, never `innerWidth`.
- `data-audit-allow="rule"` exempts a subtree; a known-gaps list needs a ticket
  for each entry. The count of exemptions is always printed, and an entry that no
  longer matches is reported.
- Exit 0 clean, 1 findings, 2 bad call or page unreachable, 3 no browser. A
  caller at level 1 or above treats 3 as failure.
- Playwright is found in the project, then the environment. Shipyard does not
  install it into projects.

## Implementation Plan

### Phase 1: rules with fixtures (5 pts)
### Phase 2: runner, states, config, CI job, docs (3 pts)

**Files:** `kit/browser/audit.mjs`, `kit/browser/layout-audit.mjs`,
`tests/fixtures/browser/`, `tests/browser-kit.bats`,
`.github/workflows/checks.yml`, `skills/gates.md.template`.
**Gate classes:** node scripts, bats suite, browser.
**Delegation: single builder.**

## Definition of Done

- [x] Every rule has a page that triggers it and nothing else. One clean page,
      full of known false alarms, triggers nothing at 320, 390 and 1280 wide.
- [x] Switching a rule off makes its test fail.
- [ ] CI runs the browser tests in a real browser and fails if it is missing.
      The job is written, and its test command was run here with `CI=true`: it
      passes with a browser and fails without one. Tick this after the job's
      first run on GitHub.
- [x] Run against the running apps read-only; real findings are listed.
      15 apps, 372 page views. The list is in the build report and not here: it
      names pages of private apps, and this repository is public.
