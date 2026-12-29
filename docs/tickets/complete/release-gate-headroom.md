# Warn before a release gate outgrows its time limit

- **Created:** 2026-12-29
- **Owner:** wabbazzar
- **Status:** Built
- **Priority:** low
- **Type:** feature
- **Estimated Points:** 2 in 1 phase

## Summary

Release records how long its blocking gate took and warns when it nears its
limit, so the suite is split or the limit raised before a night is lost.

## Problem / Background

A project's nightly browser suite grew past its limit and failed as a timeout
for several nights. The time it took on earlier nights was never recorded, so
nothing showed the trend.

## Technical Requirements

- `job.end` carries the gate's `elapsed_sec` and `budget_sec` when a blocking
  gate is configured. Consumers that ignore unknown fields are unaffected.
- From 80% of the limit, release sends one routine notification per day that
  names the gate, the time and the limit. The run still passes.
- `[release.blocking_gate] warn_at` changes the share; `0` turns it off.
- Projects without a blocking gate see no change.

## Implementation Plan

### Phase 1 (2 pts)
**Files:** `agents/release/runner.sh`, `tests/release-blocking-gate.bats`,
`docs/OPERATIONS.md`.
**Gate classes:** runner changes, bats suite.
**Delegation: single builder.**

## Definition of Done

- [x] A gate at 85% passes and warns once; at 50% it is silent; past the limit it
      fails exactly as today. `tests/release-blocking-gate.bats`.
