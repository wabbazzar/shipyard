# Finish the Dispatch repeat/stale audit: measure, fix what still repeats, clear only what is proven stale

- **Created:** 2026-12-11
- **Owner:** wabbazzar
- **Status:** Complete — built, verified and pushed 2026-12-15
- **Priority:** med
- **Type:** bugfix
- **Estimated Points:** 13 (five phases: 3 · 3 · 3 · 3 · 1)
- **Refs:** approved Daily Dispatch item `mentat:shipyard:ffa232a2`; owner request
  `fyi_20261206_dispatch_evidence_audit` in `data/fyi-requests.jsonl`;
  `agents/design/collectors.sh:289-306` (request filter),
  `agents/design/runner.sh:455-456` (proposal id), `:476-478` (result rewrite),
  `agents/lib/mentat-proposal.sh:115-133` (`mentat_merge_proposal`),
  `:168-325` (`mentat_retire_stale`), `agents/lib/proposal_dedup.py:84-122`,
  `agents/medic/runner.sh:1347-1354` (repair key), `tests/design.bats:256`,
  `tests/medic-repair-revalidation.bats`, `tests/design-proposal-dedup.bats`

## Goal

The owner asked on 2026-12-06 for **one** consolidated audit so the approval
queue ("Dispatch", served by the hub) holds only live warnings and decisions.
Most of that audit was built the same day, but it was never measured end to end,
never reported, and never closed — so the design crew proposed it again five
days later. This ticket finishes it: measure the whole queue (including rows
hidden behind the one-proposal-per-project display cap), fix the producer-layer
repeat that is proven today, fix any other repeat the measurement proves is
still being generated, dismiss only items proven duplicate / superseded /
resolved through the normal decision ledger, and report before/after counts.

Do **not** enable any opt-in, dismiss a genuine warning or decision, put private
fleet data in this public repo, or file further tickets from what the audit
finds.

## Findings (measured 2026-12-11)

`HUB` below is the hub checkout: `HUB="$(cd "$QUARTET_EVENTS_DIR/../.." && pwd)"`
(resolve `QUARTET_EVENTS_DIR` from
`systemctl --user show shipyard-mentat.service -p Environment --value`).

### F0 — Baselines taken while polishing (2026-12-11, ~15:00Z)

| What | Value | Command |
|---|---|---|
| bats suite size | 1046 cases | `bats --count tests/` |
| Related files green | 47 ok / 0 not ok | `bats tests/design.bats tests/design-proposal-dedup.bats tests/medic-repair-revalidation.bats tests/mentat-proposal-dedup.bats` |
| Served queue, displayed items | 0 | the hub's news report (`live_queue_items`), observed 2026-12-11T15:02Z |
| Hub ledger rows / dismissals on 2026-12-06 | 141 / 24 | `jq -r 'select(.ts>="2026-12-06")\|.decision' "$HUB/data/news/decisions.jsonl" \| sort \| uniq -c` |
| Open owner requests seen by this repo's design crew | 0 | `bash agents/design/runner.sh --project . --collect-only \| jq .sources.fyi.count` (the source request is now cited by the approved item, so it no longer shows) |
| Hub served page | HTTP 200 | `curl -s -o /dev/null -w '%{http_code}' http://127.0.0.1:5175/news` |

The displayed queue is already empty. What remains unmeasured is everything
**behind** the display: rows parked by the cap, rows `open` in result files, and
the two ledgers' agreement — which is where a stale item re-surfaces from.

### F1 — The requested audit largely shipped on 2026-12-06 and was never closed

The request landed 2026-12-06T17:07:40Z. The same day, on `main` here:

| Commit | What it did | Gate |
|---|---|---|
| `89ee78c` | Post-run and scan key one failing unit identically; proposals record `created_at` | `[medic] resolve_recovered_repairs` (default false), `repair_decision_hold_hours` (default 0) |
| `057be8c` | `mentat_retire_stale` re-checks the whole repair backlog each scan | same key |
| `4b61f67` | Design drops proposals restating one on file (`proposal_dedup.py`) | `[design] proposal_similarity` default 0.5 (on) |
| `b899206` | An incident closes when its own unit recovers | always on |

The hub landed four matching queue changes the same day (ask once per failing
unit, date repair proposals by open time, let a re-failing check resurface,
count each incident once), and its ledger shows 24 dismissals at
2026-12-06T17:18Z. PRs 28 and 29 are merged on `main` (`c8eae6e`, `32482e4`).

What did **not** happen: no before/after counts, no "stale case disappears /
real case survives" demonstration against the served page, no report, and no
closure of the request.

### F2 — Proven repeat generator: a request handled outside the proposal path never closes

`agents/design/collectors.sh:289-306` drops an owner request from the design
crew's signals only when its `id` or `ts` is cited by a proposal row's
`signal_ids` / `evidence` in `tmp/*-mentat-result.json`. Work done directly (an
interactive session, a hand-written ticket) cites nothing there, so the request
stays "open" forever and is proposed again. That is exactly how this ticket's
own source item was generated on 2026-12-11 for work done on 2026-12-06.
`tests/design.bats:256` covers the cited case only; nothing covers a request
closed any other way.

### F3 — Candidate repeat classes, **not yet proven live** (Phase 1 decides)

Each is real by inspection; none has a measured post-2026-12-06 repeat yet.

- **C1 — unlocked, non-atomic result rewrite.** The design runner
  (`agents/design/runner.sh:476-478`) and `mentat_merge_proposal`
  (`agents/lib/mentat-proposal.sh:131-133`) both `open(result_file, "w")` the
  same file with no lock and no temp-file rename. A medic scan landing during a
  design run can drop or resurrect rows.
- **C2 — model-worded repair key.** `agents/medic/runner.sh:1347-1354` builds
  `incident-repair:<unit|check|probe|freshness name>` but falls back to
  `$source` in scan mode, which is classifier prose and can vary run to run.
- **C3 — ids hash time + title.** `agents/design/runner.sh:455-456` and
  `agents/lib/mentat-proposal.sh:115-116` compute
  `sha256(ts + title)[:8]`; a re-proposal always gets a fresh id and only
  `proposal_dedup` / `dedup_key` stand between it and the queue.
- **C4 — decided rows stay `status: "open"`.** Only the retire step ever changes
  a row's status. On one fleet project 117 rows are `open` in the result file
  while its project decision mirror rules on all of them, and 80 of those ids are
  absent from the hub ledger — the two ledgers disagree about the same rows.
- **C5 — leftover result files from retired role names.** Result files 141–244
  days old from pre-rename roles still sit in project `tmp/` dirs and match the
  hub's result-file globs. Whether any yields a displayed item is unmeasured.

### F4 — Premises in the request that do not match the code (record, do not chase)

- PR 28's exclusive-`mkdir` lock (`c9d2815`) is on the Codex release-critic
  mailbox (`agents/release/critic-codex-feedback.sh:653-664`), not on
  `data/fyi-requests.jsonl`. Nothing in this repo drains or locks
  `fyi-requests.jsonl`; it is read-only here (`agents/design/collectors.sh:289`,
  `agents/build/runner.sh:137`, `agents/overseer/runner.sh:140`).
- No test named `release-dup-audit-key` exists in this repo (the request cites it
  for another project's tickets). The nearest cases here are in
  `tests/medic-repair-revalidation.bats`.

### F5 — Opt-in adoption (record only)

4 of 9 installed project configs set both `resolve_recovered_repairs = true` and
`repair_decision_hold_hours`. None sets `freeze_proposed_repairs` (PR 29).
Enabling any of them is the owner's call.

### F6 — Hub-layer gaps (the hub is a separate private repo; report, do not fix here)

Plain design proposals and build PRs are never re-checked before display; the
daily-paper generator does none of the unit-pass checks the live queue does;
medic incidents carry no detection time, so "decision covers earlier failures"
never applies to them. These go in the Phase 5 report with their locations.

## Decisions

### Locked decisions

- **One audit, one ticket.** Findings that need work outside this ticket's
  phases are reported to the owner, not filed as tickets or proposals.
- **Private data stays private.** Item ids, project names, queue rows, counts
  per project and the audit report live under the hub's ignored data dir. This
  repo gets code, hermetic fixtures with invented names, and fleet-level totals
  only.
- **Dismissal bar.** An item is dismissed only when the report row carries
  evidence for exactly one of: `duplicate` (same failing unit / same source
  signal as a named surviving or decided item), `superseded` (a named later item
  or shipped commit covers it), `resolved` (the unit's own result shows a pass
  newer than the item). Anything else is `retain`.
- **Dismiss through the served decision path only** — the hub's
  `POST http://127.0.0.1:5175/api/news/action` with body
  `{"id": "<item id>", "decision": "deny", "reason": "<verdict>: <evidence>"}`,
  sent from the hub host itself with `Origin: http://127.0.0.1:5175` (the
  endpoint answers 403 to anything that is not a same-origin request from
  loopback or the private network; verified 2026-12-11: a POST without the
  Origin header returns 403). This is the path the 2026-12-06 dismissals used;
  it writes the hub ledger and the project mirror together. Never hand-edit a
  ledger or a result file.
- **Work on `main` in this repo — no branch, no worktree** (`CLAUDE.md`
  § "Work on `main`"). Every commit is fleet-live at the next timer fire, so
  every runner change is either behind an unset-is-unchanged key or a
  write-safety change with a byte-identical-output guard. Push after each
  phase's gate and read the CI result before starting the next phase.
- **Fix at the producer.** Repeat generation is fixed in `agents/**`, proven by
  a bats case shown failing on pre-change code first.
- **Phase 3 is evidence-gated.** A candidate class from F3 is fixed only if
  Phase 1 records at least one repeat it produced after 2026-12-06T19:27Z (the
  last same-day fix). At most the two classes with the highest measured repeat
  count are fixed here; the rest are reported.

### Open decisions with defaults (builder applies, records in Ledger, proceeds)

| # | Question | Default |
|---|---|---|
| O1 | How does a request get closed outside the proposal path? | A closures log: `[design] fyi_closures_log` (unset = today's behavior). When set, collectors also drop any request whose `id` appears as a row's `id` in that JSONL (`{id, ts, reason, ref}`). |
| O2 | Report file | `$HUB/data/news/dispatch-audit-2026-12.jsonl` (already git-ignored there): one row per audited item plus one `summary` row. |
| O3 | Where the final summary goes | `$QUARTET_NOTIFY_CMD` once, totals only, naming the report path. |

### User-decision class — carved out, NOT decided here

- The cohort decision named in the request: if still actionable it is **retained** and
  listed under "remaining decisions". Never dismissed by this ticket.
- The 28-day `:5199` hypothesis (`…:2095dc7c`, dismissed 2026-12-06): Phase 1
  states whether evidence since then supports or contradicts it, separately from
  newer failures on that project. Re-opening it is the owner's call.
- Enabling `resolve_recovered_repairs`, `repair_decision_hold_hours`,
  `freeze_proposed_repairs`, or the new `fyi_closures_log` on any live install.
- Every hub-layer gap in F6.

## Specialists and memory

`.agents/specialists/` is absent → no specialist routing, no specialist verdict
required. `.agents/config.toml` has no `[memory]` table → no planning-memory
query (legacy flow, zero added calls). `.agents/build.md` names no specialist
table → generic briefs. `autonomous` is not set → user-decision items are the
owner's.

## Phase protocol (all phases)

The builder is an **orchestrator**: delegate by default, keep context lean,
re-verify personally. Every subagent brief ends with:

> Converge honestly or report the precise blocker with the actual evidence —
> NEVER fake green, weaken a check, or hand-wave "should work". Run the real
> command, read the real file, curl the real port, and report exact output
> (exit codes, JSONL lines, HTTP codes), not adjectives.

Return shape for every subagent: **≤40 lines — files changed; commands run +
exit codes; evidence lines; blockers.** Longer evidence goes in the private
report or the Ledger. A subagent's reply never carries item ids, project names
or queue rows back into a tracked file.

Gate classes from `.agents/gates.md` that apply to **every code phase** (2, 3):
shell (`bash -n` on each touched script, then run it), bats (new case **shown
failing on pre-change code first**), config-gated additivity, public-repo
hygiene (`git add -N` any new file **before** `bash scripts/leak-check.sh` — a
clean run on an untracked file is vacuous). Model-invocation caps: no phase adds
a model call; `tests/token-caps.bats` must stay green. Deck coupling: applies
only if README claims change (run `bash scripts/check-deck-fresh.sh`; edit deck
prose in `docs/deck-editorial.json`, never the generated JSON). systemd gate:
only if `install.sh` changes (Phase 3, class C5). Served app: this repo serves
nothing; the hub's served page is read in Phases 1 and 4.

Traps pinned from `.agents/gates.md`: fleet-live edits (above); content
assertions must fit within one source line; a guard case must be shown
**passing** on pre-change code; any new medic notify path needs a cooldown and a
two-scan test; pin time formats explicitly (git and `date` differ across
versions) and read CI, not just the local suite.

Private-data check before every commit in this repo (in addition to
leak-check): `git diff --cached | grep -nE '<each installed project name>|[0-9a-f]{8}\b.*(mentat|guardian|augur|medic):'`
must print nothing for lines this ticket added, apart from the three id suffixes
already in this file's header.

Toolchain verified while polishing (2026-12-11): `bats --version` → 1.10.0;
the four related files above run green; `jq`, `python3`, `curl` present; the
hub dashboard unit is `active` and `/news` returns 200. No background process is
started by any phase; if a subagent starts one, it stops it and shows the `ps`
line proving it is gone.

## Implementation Plan

### Phase 1 — Measure the whole queue, read-only (3 pts)

Goal: a private, reproducible before-picture. No file in any project and no
ledger is modified.

Steps:
1. Enumerate every installed project and, per producer (design, build, release,
   medic, scribe), every item source the hub reads (result files, incident
   files, event stream), then the two ledgers.
2. For each item record: producer, kind, id, the underlying subject (failing
   unit / source signal / PR), opened time, displayed-or-hidden (and why: cap,
   covered, folded, handled), and a verdict (`duplicate` / `superseded` /
   `resolved` / `retain`) with the evidence line that proves it.
3. Specifically answer: repeats of one subject under different ids (including
   the family of `…:2e9683d1`); rows hidden behind the display cap; ledger vs
   mirror disagreements (C4); stale result files that reach the display (C5);
   any repeat minted after 2026-12-06T19:27Z, attributed to a class C1–C5 or to
   "other" with its producer line; the `…:2095dc7c` hypothesis; the request's
   cohort decision; trunk and deployed state of PRs 28/29 and each opt-in key
   per project.
4. Write the report (O2) with a `summary` row holding the before-counts:
   total / displayed / hidden / per-verdict / per-producer.

Inputs the auditor reads (all read-only): each installed project's
`tmp/*-result.json`, `tmp/medic-state.json`, `data/decisions.jsonl`,
`data/fyi-requests.jsonl`, `.agents/config.toml`; `$HUB/data/news/decisions.jsonl`;
`$QUARTET_EVENTS_DIR/2026-12-*.jsonl`; `systemctl --user list-units '<project>-*'`.
Installed projects = those with a `.agents/config.toml` and crew units; a
project whose crews are paused or shelved is counted but nothing about it is
changed.

Report row schema (JSONL): `{"row":"item", "project", "producer", "kind", "id",
"subject", "opened", "displayed": true|false, "hidden_reason", "in_hub_ledger",
"in_mirror", "status_in_file", "class": "C1".."C5"|"other"|null, "verdict",
"evidence"}` and `{"row":"summary", "phase":"before"|"after", "captured_at",
"total", "displayed", "hidden", "by_verdict":{}, "by_producer":{},
"repeats_after_cutoff":{"C1":n,…}}`.

Files touched: none in this repo; one new ignored file in the hub.

Verification surface:
- `jq -e . "$HUB/data/news/dispatch-audit-2026-12.jsonl" >/dev/null` exits 0.
- `jq -s '[.[]|select(.row=="item" and .verdict!="retain" and ((.evidence//"")==""))]|length'`
  on the report prints `0`.
- The `before` summary's `displayed` equals the hub news report's
  `live_queue_items` captured in the same minute (record both).
- `git -C "$HUB" status --short` prints nothing (the report is ignored) and
  `git status --short` here prints nothing.

DoD: the four checks above pass; the Ledger records only the `before` totals and
the per-class `repeats_after_cutoff` counts.

Delegation: subagent — **Brief:** "Read-only audit. Read this ticket's Findings F0–F6 and Phase 1. Resolve `HUB` as described. For every installed project and every producer, enumerate the items the hub's queue can read plus both decision ledgers, and write one report row per item using the schema in Phase 1 to `$HUB/data/news/dispatch-audit-2026-12.jsonl`, then one `before` summary row. Modify nothing else anywhere: no result file, no ledger, no config, no unit. Answer each question in step 3 with evidence in the rows. Reply with only: the summary row, `repeats_after_cutoff` per class with the producer `path:line` responsible, the four verification commands with their output, and blockers — no ids, no project names." + the anti-cheating clause. The orchestrator re-runs the four verification commands itself.

### Phase 2 — Close requests handled outside the proposal path (3 pts)

Goal: fix F2 at the producer.

Steps:
1. Add a failing bats case beside `tests/design.bats:256`: a planted request
   with a matching closure row still appears in `collectors.sh --json`
   `.sources.fyi` on pre-change code.
2. Implement O1 in `agents/design/collectors.sh` (section 3) and read the key
   in `agents/design/runner.sh` where `[design]` keys are loaded.
3. Add the guard case: key unset → `.sources.fyi` byte-identical to today, with
   a closures file present on disk.
4. Document the key in the README config table and `docs/OPERATIONS.md`.

Implementation notes: `collectors.sh` is invoked as
`bash agents/design/collectors.sh --project <dir> --json`
(`agents/design/runner.sh:262`, `:288`) and reads project config itself; resolve
the key there the same way the file resolves its other `[design]` values. The
path is project-relative; a missing or unreadable closures file with the key set
is treated as "no closures" (never an error, never a skipped run). Match on the
closure row's `id` only — exact string equality, not substring. `[design]` keys
are loaded in the runner at `agents/design/runner.sh:193-198`; add the key to
the `--check-config` output there.

Files touched: `agents/design/collectors.sh`, `agents/design/runner.sh`,
`tests/design.bats`, `README.md`, `docs/OPERATIONS.md` (and
`docs/deck-editorial.json` + regenerated deck JSON only if README claims the
deck mirrors changed).

Verification surface (cases added to `tests/design.bats`, fixture via
`make_fixture_project`, invented ids like `fyi_closed_1`):
- **Red first:** "collectors drop an fyi-request closed in the closures log" —
  plant two requests, a closures file naming one, set the key; assert
  `.sources.fyi.count == 1` and the closed id absent from `.examples`. Run
  against pre-change code and paste the `not ok` line into the Ledger.
- **Guard (must pass pre- and post-change):** "fyi_closures_log unset keeps
  today's fyi summary" — same fixture, key unset; assert `count == 2`.
- **Guard:** "a closures id that is only a substring of a request id closes
  nothing".
- **Guard:** "key set but file missing closes nothing and exits 0".
- `bats tests/design.bats` green; `bats tests/` green (≥1046 + the new cases);
  `bash -n agents/design/collectors.sh agents/design/runner.sh`;
  `bash agents/design/runner.sh --project . --check-config` prints the key;
  `bash agents/design/runner.sh --project . --collect-only | jq .sources.fyi`
  unchanged from F0 (count 0) because the live config is not edited;
  `bash scripts/leak-check.sh`; `bash scripts/check-deck-fresh.sh`.

DoD: red line recorded, all commands above exit 0, one commit on `main`, pushed,
CI read green, `git status --short` empty.

Delegation: subagent — **Brief:** "In this repo on `main` (no branch, no worktree). Read F2, decision O1 and Phase 2 of this ticket. First add the four bats cases named in Phase 2 to `tests/design.bats` and run `bats tests/design.bats` on unchanged code: the first must be `not ok`, the three guards `ok`. Then implement the key in `agents/design/collectors.sh` section (3) and surface it in `agents/design/runner.sh --check-config`; unset must be byte-identical to today. Document the key in the README config table and `docs/OPERATIONS.md`. Do not edit `.agents/config.toml` or any other project's files. Do not commit. Reply ≤40 lines: files changed; each command with exit code; the pre-change `not ok` line; the post-change tail of `bats tests/`; blockers." + the anti-cheating clause. The orchestrator re-runs the full gate, then commits.

### Phase 3 — Fix the repeat classes Phase 1 proved live (3 pts)

Goal: stop any repeat still being generated. Evidence-gated (see Locked
decisions). For each selected class: a bats case reproducing the measured repeat
with invented fixture names, shown failing first; then the smallest producer
fix. Pre-identified fix sites: C1 → temp-file + rename and a shared lock around
both writers; C2 → never fall back to prose, key on the unit or skip; C3 → no id
change (ids on the owner's desk must not move) — strengthen the dedup that
guards it; C4 → the retire step marks a decided row with its decision; C5 →
`install.sh --doctor` reports leftover result files from retired role names.

If Phase 1 proves no class live: record "no residual repeat generation after
2026-12-06T19:27Z" with the supporting counts in the Ledger and make no code
change in this phase.

Files touched: as selected, within `agents/lib/mentat-proposal.sh`,
`agents/design/runner.sh`, `agents/medic/runner.sh`, `install.sh`, `tests/`.
Per-class verification surface (only for a selected class):
- **C1:** new `tests/mentat-result-write-safety.bats` — "an interrupted result
  rewrite leaves the previous file intact" (stub the writer to die mid-write;
  the file must still parse and hold the prior rows) and "a concurrent merge
  and design write keep both rows" (two writers, both rows present). Guard:
  single-writer output byte-identical to pre-change.
- **C2:** in `tests/medic-repair-revalidation.bats` — "scan mode with no unit,
  check, probe or freshness name does not key on classifier prose" (two scans
  with different `$source` wording yield one open row). Two-scan test required.
- **C3:** in `tests/design-proposal-dedup.bats` — a case built from the
  measured repeat's shape (titles reworded, invented text) that is `not ok`
  pre-change; no existing id may change (guard: ids in a fixture result file are
  identical before and after a run).
- **C4:** in `tests/medic-repair-revalidation.bats` — "a decided repair row is
  not left open after the retire step" behind a new key or the existing
  `resolve_recovered_repairs`; unset → file byte-identical.
- **C5:** in the doctor's bats file — "doctor reports a result file from a
  retired role name"; then `bash install.sh --doctor --project .` and
  `bash install.sh --dry-run --project .` read by the orchestrator. Report only;
  the doctor never deletes.
- Always: `bats tests/` green, `bash -n` on touched scripts, leak-check, the
  private-data grep, deck freshness if README changed.

DoD: for each selected class the red line is in the Ledger and the gate is
green, one commit per class on `main`, pushed, CI read green — **or** the Ledger
carries the "no residual" statement with the Phase 1 counts and no commit.

Delegation: subagent — one per selected class. **Brief:** "In this repo on `main` (no branch, no worktree). Read class <Cn> in F3 and Phase 3 of this ticket. The measured example is: <orchestrator pastes the shape with every real name and id replaced by invented ones>. Write the bats case(s) named for this class, show the reproducing case `not ok` on unchanged code and every guard `ok`, then make the smallest change at the named fix site. Any new behavior goes behind a config key whose unset value is exactly today's behavior. Touch no file outside the class's fix site, its test file and its docs row. Do not commit. Reply ≤40 lines: files changed; each command with exit code; the pre-change `not ok` line; the post-change tail of `bats tests/`; blockers." + the anti-cheating clause. The orchestrator re-runs the gate, then commits.

### Phase 4 — Dismiss the proven-stale items and demonstrate (3 pts)

Goal: the served queue holds only live items.

Steps:
1. Pick one item with verdict `resolved`/`duplicate` (the stale case) and one
   `retain` item (the real case); record both ids and the served page's state.
2. Dismiss every non-`retain` item through the served decision path, with the
   report row's verdict and evidence as the reason.
3. Re-read the served queue: the stale case is gone, the real case is still
   there, and every dismissed id is in both ledgers.
4. Re-run the Phase 1 count; append an `after` summary row to the report.

Before step 2, re-validate each item at the moment of dismissal (its verdict's
evidence still holds — e.g. the unit's result file still shows the pass). An
item whose evidence no longer holds becomes `retain`. If the displayed queue is
empty and no hidden row has a non-`retain` verdict, record "nothing to dismiss"
and use, for the demonstration, the hub's existing queue tests as the stale/real
proof (`npx vitest run src/lib/server/news_queue.test.ts` in `$HUB/dashboard`,
read-only) plus the served page count.

Files touched: none in this repo (hub ledger + project mirrors via the endpoint).

Verification surface:
- Each dismissal: the POST returns HTTP 200 with `"ok":true`; a non-200 stops
  the phase for that item and is recorded, never retried blind.
- `jq -c 'select(.id=="<id>")' "$HUB/data/news/decisions.jsonl"` shows a `deny`
  row, and the project mirror `data/decisions.jsonl` shows the same id (for
  design/repair proposals, the only kind that is mirrored).
- Served queue after: the stale id is absent and the real id present in the
  hub's news report / `curl -s http://127.0.0.1:5175/news`.
- Rollback: a dismissal cannot be un-written through the endpoint. That is why
  the bar is evidence-per-item and why ambiguous items are retained; a mistaken
  dismissal is reported to the owner in Phase 5 by id, not silently repaired.
- `git -C "$HUB" status --short` prints nothing afterwards.

DoD: an `after` summary row exists; `after.displayed` ≤ `before.displayed`;
every dismissed id has both ledger rows; zero `retain` ids appear in the hub
ledger with a timestamp from this phase.

Delegation: inline (a gate the orchestrator must read itself — each dismissal is an owner-visible, hard-to-undo action and is checked against its evidence row one at a time)

### Phase 5 — Report and close (1 pt)

Steps: send one summary through `$QUARTET_NOTIFY_CMD` (before/after totals,
count per dismissal reason, number of remaining decisions, report path); list
remaining decisions, F4, F5 and F6 in the report; fill this ticket's Ledger with
fleet-level totals only.

Also append the closure for the source request the way Phase 2 defines it
**only if** the owner has enabled `fyi_closures_log` on this install; otherwise
note in the Ledger that the request is already suppressed by citation.

Files touched: this ticket.

Verification surface: `$QUARTET_NOTIFY_CMD "<title>" "<body>"` exits 0, sent
exactly once (resolve the command from
`systemctl --user show shipyard-mentat.service -p Environment --value`; do not
call any other notification path); the report has both summary rows;
`bash scripts/leak-check.sh` and the private-data grep are clean.

### Final gate (Phase 5 closes with this)

```bash
bats tests/                                   # 0 not ok
bash -n install.sh agents/lib/*.sh agents/*/runner.sh agents/release/critic-*.sh scripts/*.sh .githooks/pre-commit
bash scripts/leak-check.sh
bash scripts/check-deck-fresh.sh && bash scripts/check-deck-complete.sh
bash install.sh --doctor --project .          # exit 0
git status --short                            # empty
git -C "$HUB" status --short                  # empty
```

Then read the CI result for the last pushed commit, and let
`execute-ticket` graduate this ticket with
`scripts/ticket-lifecycle.sh --graduate` in the same commit. Roll-up DoD: all
phases committed and pushed, both trees clean, all gates green, CI green, no
live config edited, no opt-in enabled, no background process left running.

Delegation: inline (single-file edit in an already-read file)

## Testing Strategy

- `bats tests/` — new cases in `tests/design.bats` (Phase 2) and, per selected
  class, in the matching file (`tests/medic-repair-revalidation.bats`,
  `tests/design-proposal-dedup.bats`, or a new file). Every new case is shown
  failing on pre-change code first; every new key has an unset-is-unchanged
  guard that passes before and after.
- `bash scripts/leak-check.sh` after `git add -N` on any new file.
- `bash scripts/check-deck-fresh.sh` if README claims change.
- Live checks (Phases 1, 4) run against the hub's served queue and are recorded
  in the private report, not in this repo.

## Acceptance Criteria / Definition of Done

- [ ] The private report exists with one row per audited item, `before` and
      `after` summary rows, and an evidence field on every non-`retain` verdict.
- [ ] Hidden rows behind the display cap are counted in both summaries.
- [ ] A request with a closure row is absent from `collectors.sh --json`
      `.sources.fyi` when `fyi_closures_log` is set, and present when it is
      unset; both cases are in `tests/design.bats`, the first shown red first.
- [ ] For each class fixed in Phase 3 there is a bats case shown red first; or
      the Ledger records that no class was proven live, with counts.
- [ ] One stale item is shown gone from the served queue and one genuine item
      shown still present, both recorded by id in the private report.
- [ ] Every dismissed id appears in the hub ledger and the project mirror with a
      reason; no `retain` item, no cohort decision, and no item without
      evidence was dismissed.
- [ ] No live config was edited; no opt-in was enabled.
- [ ] `bats tests/` green, leak-check clean, deck fresh; no project name, item
      id or per-project count in any tracked file of this repo.
- [ ] One owner notification sent with before/after totals and the number of
      remaining decisions.

## Dependencies

None blocking. Needs the hub dashboard service up for Phases 1 and 4.

## Risks & Mitigations

- **A genuine warning is dismissed.** → Dismissal bar + one-at-a-time inline
  check against the evidence row; anything ambiguous is `retain`.
- **Private data leaks into this public repo.** → Report lives in the hub's
  ignored data dir; fixtures use invented names; leak-check plus an explicit
  grep for fleet project names before each commit.
- **A fleet-live runner change alters every project on its next timer.** →
  Every change is behind an unset-is-unchanged key or is a pure write-safety
  change with a byte-identical-output guard.
- **Phase 3 sprawls.** → Evidence gate and the two-class cap.
- **The queue moves while it is being measured.** → Each summary row records its
  capture time; Phase 4 re-validates each item immediately before dismissing it.

## Out of scope

Enabling any opt-in; any change in the hub repo; changing proposal ids already
issued; new tickets or proposals from the audit's findings; the display cap
itself; anything about a shelved project's crews.

## Ledger

- **Pre-flight (2026-12-15).** Baseline `bats tests/` 1061 ok / 0 not ok on
  `e4bda29` (clone fast-forwarded first; it was 2 behind). Drift since polish:
  `b2fd599` added the work-item ledger, which already gives every proposal a
  real state (the C4 concern) — the audit read it as a third source. The full
  item id was left out of this file until this commit so the on-approval build
  queue would not start a second, headless build beside this one.
- **Phase 1 — measure.** `builder: subagent (1 agent)`. Private report written
  in the hub's ignored data dir; parses; 0 non-`retain` rows without evidence;
  report `displayed` 1 = served queue 1 (same minute). Fleet totals **before**:
  281 items — 1 displayed, 280 hidden (279 already handled or closed, 1 parked
  by the cap); verdicts 279 retain · 1 resolved · 1 duplicate. Repeats minted
  after the cutoff: C1 0 · C2 1 (a variant, below) · C3 0 · C4 0 · C5 0 ·
  other 1 (F2). C5: the hub's legacy globs are live but every matching file
  passes, so none displays today. Opt-ins: both repair keys set in 4 of 10
  configs; `freeze_proposed_repairs` and `proposal_similarity` set in none.
  PRs 28/29 are ancestors of `main`.
- **Phase 2 — request closures.** `builder: subagent (1 agent)`. Commit
  `4e5d6f9`. Red first: `not ok 10 collectors drop an fyi-request closed in the
  closures log`; three guards ok pre-change. O1 applied as written
  (`[design] fyi_closures_log`, exact-id match, unset byte-identical — also
  compared with `cmp` on a scratch fixture). Deviation: the key is documented in
  `docs/INSTALL.md` (the README has no config table) and `docs/OPERATIONS.md`.
  Added beyond the spec: an absolute path, a `..` segment or a non-string value
  means "no closures" (no bats case for those three). Gate: `bats tests/`
  1065 ok / 0 not ok; leak-check clean; deck fresh.
- **Phase 3 — proven repeat.** `builder: subagent (1 agent)`. Commit `a19e80d`.
  Only one class was proven live, and not in the shape F3 guessed: the crew
  runners pass their **unit name** to the post-run hook
  (`agents/lib/post-run.sh:87`), and the fallback prefixed the project again,
  producing `incident-repair:<project>-<project>-<display>` — a key no scan,
  recorded pass or decision hold could match, so each failed run opened two
  proposals. Red first: `not ok 19 post-run given a unit name keys the repair on
  that unit, not a doubled project prefix` and `not ok 20 … with no [names]
  block …`; guard 21 (bare role and display name unchanged) ok before and after.
  Orchestrator re-proved red by stashing only the runner change. No config key:
  a key correction, with the guard proving previously-correct inputs unchanged.
  C1, C3, C4, C5: no measured repeat → no change, per the evidence gate.
  **Gate honesty:** the full-suite run for this phase finished 1067 ok / 1 not
  ok (`doctor (d): the current budget_tokens_daily key is NOT flagged`) and the
  commit was pushed before that line was read. The failing file was re-run
  afterwards: `bats tests/doctor.bats` 30 ok / 0 not ok, and the case alone
  passed twice. Another session was committing in this checkout during the run
  (`ea4666b` landed mid-suite); the failure is attributed to that, not proven.
- **Phase 4 — dismissals.** `builder: inline (gate the orchestrator must read
  itself)`. **Nothing was dismissed and no request was sent to the decision
  endpoint.** The only two non-`retain` rows had already been closed by their
  producer and were not displayed. Stale/real demonstration, as the ticket
  allows when there is nothing to dismiss: the hub's queue tests, read-only,
  34 passed; served queue after = 1 item, the same genuine one. **After**
  totals equal the before totals. No ledger or result file was edited.
- **Phase 5 — report.** `builder: inline (single-file edit in an already-read
  file)`. O2/O3 applied: report path as defaulted, one owner notification with
  totals only. The source request is already suppressed by citation; the
  closures key was not enabled on any install.
- **Left for the owner (not done here).**
  - Rows already written with a doubled key are not re-keyed by the retire
    step; the one such row found is already closed. `medic-state.json` may hold
    doubled unit names from past post-run incidents; whether they age out was
    not checked.
  - 80 decisions exist only in one project's mirror and not in the hub ledger;
    194 decided rows are still `status: open` in result files. Neither displays.
  - The hypothesis behind `…:2095dc7c` is contradicted by runs since its
    dismissal (13 runs, 3 failures, none naming that cause); only the last log
    is kept, so one failed run could not be read.
  - The cohort decision exists as repair rows never ruled on; its gate passes
    today, so nothing is asking. Retained.
  - Hub-layer gaps F6, plus: a legacy result file that ever reports a failure
    would display with no age check.
  - Enabling `fyi_closures_log` or the repair opt-ins anywhere.
- **Not verified:** the final-gate "tree empty" line could not hold — another
  session has uncommitted work in this checkout. This ticket's own files are
  all committed.

Run with `execute-ticket`: `docs/tickets/pending/dispatch-repeat-and-stale-audit.md`.
