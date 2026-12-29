# Generic `llm-eval` skill for chat and other model features

- **Created:** 2026-12-29
- **Owner:** wabbazzar
- **Status:** Built
- **Priority:** medium
- **Type:** feature
- **Estimated Points:** 5 in 1 phase

## Summary

A shared skill and result format for testing features where a model writes the
answer, so a skipped or broken evaluation can never look like a pass.

## Problem / Background

One app's nightly chat evaluation was skipped and recorded as `rc: 0`. Another
lost the exit code by piping it through `tail`. Each app grades answers its own
way, and none records which model, prompt or cases produced a score.

## Technical Requirements

- `skills/llm-eval/SKILL.md`: write cases from real failures, grade with plain
  code wherever possible and a second model only where needed, run each case
  several times, compare with a stored baseline, stay inside a budget.
- `kit/evals/eval-result.py check FILE` validates one result file: `status` is
  `pass`, `fail`, `skipped` or `error`, with the model, the cases, runs per case,
  cost, commit and time. Exit 0 only for `pass`; `skipped` has its own code and
  needs a reason and an expiry date.
- Release reads the file through that check. A missing, old or skipped result is
  shown as such in its report and never counted as success.
- Joins the shared skill list, the deck and every place that counts the skills.

## Implementation Plan

### Phase 1 (5 pts)
**Files:** `skills/llm-eval/SKILL.md`, `kit/evals/eval-result.py`,
`agents/release/role.md`, `install.sh` (`GENERIC_SKILLS`), deck, tests, docs.
**Gate classes:** skills and deck, bats suite.
**Delegation: single builder.**

## Definition of Done

- [x] Skipped, missing, expired, malformed and failed results each give their own
      non-zero exit and message.
- [x] No test calls a model.
- [x] The deck regenerates identically and all skill counts agree.

As built: the release runner reads the file, not the release model, so
`agents/release/runner.sh` changed too. It does so in daily runs, and only when
`[release] llm_eval_result` names the file. A skip lets the run pass until its last
day and is shown as a skip. Every other result that is not a pass fails the run.

Not tried yet: the skill has not been used to build an eval for a real app, because
that needs paid model calls.
