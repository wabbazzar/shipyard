# Let the Shipyard dashboard act: work board, decisions and session roster

- **Created:** 2026-12-15
- **Owner:** wabbazzar
- **Status:** Complete — built and verified 2026-12-16
- **Priority:** high
- **Type:** feature
- **Estimated Points:** 16 (five phases: 3 · 3 · 5 · 3 · 2)
- **Refs:** `dashboard/server.py:830-858` (routes), `:1129-1155` (`_mutation`
  405), `dashboard/static/renderer.js:16-154` (template, tabs, adapter
  contract), `agents/lib/work-items.py:541-598` (CLI), `:507-538` (snapshot),
  `agents/build/work-queue.py:97-111` (`QUARTET_SESSIONS_CMD`),
  `docs/work-items.md:20,43-49`, `docs/OPERATIONS.md:181-192`,
  `scripts/install-dashboard.sh:343-354`, `tests/dashboard.bats:272`,
  `dashboard/tests/test_server.py:1319-1326`

## Goal

A fresh Shipyard install can manage its fleet from Shipyard's own dashboard:
see every work item, approve or deny a proposal, ask for a build now, drop or
reopen an item, and see which agent sessions are live. Today those controls
exist only in one owner's private hub dashboard, built ad hoc; Shipyard ships a
read-only view and documents an approval as "a line in `data/decisions.jsonl`"
with no writer, command or screen for it.

## Background (measured 2026-12-15)

- Shipyard's dashboard serves GET only; every other method returns 405
  (`dashboard/server.py:1129-1155`), and two tests require that.
- Nothing in this repository writes `<project>/data/decisions.jsonl` or calls
  `work-items.py append`. The owner's hub does both, with host paths.
- `work-items.py append` validates only the id pattern
  (`agents/lib/work-items.py:571-574`); any event name is accepted.
- The fleet snapshot (`work-items.py fleet`, `:523-538`) already carries
  everything a board needs, including items in state `proposed`, which are the
  pending decisions. A decision therefore needs no proposal-file scanning.
- The work queue that produces the snapshot every few minutes runs from a
  hand-made unit outside this repository.
- `QUARTET_SESSIONS_CMD` already names the command that lists live sessions
  (`agents/build/work-queue.py:97-111`).
- `docs/OPERATIONS.md:181` promises the dashboard is read-only.

## Decisions (default-and-record; veto at review)

| # | Decision | Reason |
|---|---|---|
| D1 | Actions are off unless the server is started with `--actions` (or `SHIPYARD_DASHBOARD_ACTIONS=1`). Unset is exactly today's behavior: 405 on every write, no Work controls. | House rule: unset value is today's behavior. |
| D2 | One writer for owner actions: new `work-items.py act` (validated work-item actions) and `work-items.py decide` (approve / deny, optional build-now). The dashboard calls the same functions; a CLI user needs no dashboard. | Closes the missing writer; one place for the rules. |
| D3 | Action rules move with the writer: `build_now` on one item (reopening a failed or blocked item first), `drop` and `reopen` in bulk, all-or-nothing validation, actor `owner`. `decide` appends `{proposal_id, decision, ts, reason, build?}` to the project ledger under a lock and refuses an item that is not `proposed`. | Same behavior the hub has proven. |
| D4 | Write requests must be loopback, pass the existing Host check, carry `Content-Type: application/json`, an `Origin` equal to the served origin, and a per-process token issued by `GET /api/session`. | The server starts subprocesses; a browser on the same machine must not be able to forge a write. |
| D5 | Sessions are read-only: `GET /api/sessions` runs `QUARTET_SESSIONS_CMD` with a timeout and returns its rows; unset returns `configured: false`. | Reuses the existing seam; no new dependency. |
| D6 | The renderer gains one tab, **Work**, shown only when the adapter supplies work data. It holds "Needs your decision", the board, and the session roster. | One presentation; hosts without the adapter are unchanged. |
| D7 | `scripts/install-dashboard.sh` gains `--actions` and `--work-queue` to bake the flag and install the work-queue timer with the hub knobs it is given. | A complete package needs no hand-made units. |
| D8 | The owner's hub keeps its own pages and switches its two writers to `act` / `decide`. Delivering a note to a live session on approve stays hub-only. | Personal channels stay out of this repository. |

## Design (Work tab)

Thesis: an operator opens this tab to clear a queue, so decisions come first as
plain sentences with their buttons, and the board below is a quiet ledger.

- Order: Needs your decision → Board by state → Live sessions.
- Each decision row: project, title, age, then `Approve`, `Approve and build`,
  `Deny`. Deny asks for an optional reason inline.
- Board rows: title, project, state, waiting-on, age; a row opens actions
  (`Build now`, `Drop`, `Reopen`) valid for its state only. `Drop` confirms and
  offers Undo, which is `reopen`.
- States after a tap: in-progress label, then the row's new state; a failure
  restores the row and says what to do.
- Uses the existing Hearth tokens and control styles in
  `dashboard/static/renderer.css`; no new palette. Keyboard reachable, visible
  focus, no motion beyond existing transitions.
- Viewports to prove: 390x844 and 1440x900, in the standalone host.

## Technical requirements

Modify `agents/lib/work-items.py`: add `act` and `decide` subcommands and the
functions behind them (importable); whitelist events on `append` is out of
scope (other callers rely on it) — the new commands are the validated path.

Modify `dashboard/server.py`: `--actions` flag; `GET /api/session`,
`GET /api/work`, `GET /api/sessions`; `POST /api/work/action`,
`POST /api/decision`; the D4 checks; `_mutation` unchanged when actions are
off. Project root for the snapshot comes from the installed-fleet inventory
the server already uses for `/api/operator`.

Modify `dashboard/static/renderer.js`, `renderer.css`, `app.js`: optional
adapter members `fetchWork`, `fetchSessions`, `postAction`; the Work tab.

Modify `scripts/install-dashboard.sh`; `docs/OPERATIONS.md`,
`docs/work-items.md`, `dashboard/README.md`, README knob table.

Create bats cases in `tests/work-items.bats` and `tests/dashboard.bats`
(shown failing first), unittest cases in `dashboard/tests/test_server.py`, and
Work-tab coverage in `dashboard/tests/browser.mjs`.

In the hub repository (separate commit there): point its two writers at
`act` / `decide`.

## Implementation plan

**Phase 1 — validated writers (3).** `act` and `decide` in `work-items.py`
with the D3 rules; bats cases failing first; docs for the commands.
Gate classes: shell scripts, bats suite, config-gated additivity (new
subcommands; existing ones unchanged).
Delegation: inline (small, rule-heavy; the rules are in the builder's context).

**Phase 2 — read endpoints (3).** `/api/work`, `/api/sessions`,
`/api/session`; unittest and bats cases; unchanged 405 for writes.
Gate classes: bats suite, dashboard unit tests.
Delegation: inline (extends one file the builder must read anyway).

**Phase 3 — write endpoints behind `--actions` (5).** The two POST routes and
the D4 checks, calling phase 1 functions; tests for each refusal (no flag, bad
origin, missing token, wrong content type, invalid action, wrong state) and
each success.
Gate classes: bats suite, dashboard unit tests, config-gated additivity.
Delegation: inline (security-sensitive; needs the phase 2 code in context).

**Phase 4 — Work tab (3).** Renderer, styles, standalone adapter; browser test
at both viewports including a full approve, deny, build-now, drop and undo
against a fixture fleet.
Gate classes: dashboard browser tests, rendered inspection at both viewports.
Delegation: subagent — gets the endpoint contract and the Design section,
returns the renderer change with browser-test output and screenshots.

**Phase 5 — install, docs, hub switch (2).** Installer flags and unit, docs,
then on the owner's machine: enable actions, replace the hand-made work-queue
unit, switch the hub's writers, verify a real action end to end.
Gate classes: shell scripts (`--dry-run` then real), leak firewall, deck
freshness.
Delegation: inline (touches live units; verification must be first-hand).

## Testing strategy

`bats tests/`; `python3 -m unittest dashboard.tests.test_operator
dashboard.tests.test_reader dashboard.tests.test_server`;
`node dashboard/tests/browser.mjs` at 390x844 and 1440x900;
`bash scripts/leak-check.sh`; `bash scripts/check-deck-fresh.sh`.

## Definition of done

- [ ] With actions off, every write still returns 405 and the Work tab offers
      no controls; the pre-existing tests pass unmodified.
- [ ] `work-items.py decide` approves and denies a proposed item and refuses a
      non-proposed one with exit 2; `act` enforces the D3 rules all-or-nothing.
- [ ] With actions on, a write without the token, with a foreign Origin, or
      with a non-JSON content type is refused and changes nothing on disk.
- [ ] From the Work tab against a fixture fleet: approve, approve-and-build,
      deny, build now, drop and undo each change the ledger as specified and
      the row shows the new state.
- [ ] The Work tab renders without horizontal scroll at 390x844 and 1440x900,
      is keyboard operable, and shows live sessions when the sessions command
      is set and a plain "not configured" line when it is not.
- [ ] `install-dashboard.sh --install --actions --work-queue --dry-run` prints
      the units; the real install on the owner's machine serves the Work tab,
      and one real action taken there appears in the project's ledger.
- [ ] The hub's work board and approvals still work, now through `act` /
      `decide`.
- [ ] bats, dashboard unit tests, browser tests, leak check and deck freshness
      pass; docs no longer call the dashboard read-only without qualification.

## Dependencies

None blocking. Benefits from the session-state work in the BopBop repository
(better roster data through the same `QUARTET_SESSIONS_CMD` seam) but does not
require it.

## Risks and mitigations

- **A write endpoint on a server that spawns processes.** D1 off by default;
  D4 checks; actions are a fixed whitelist mapped to fixed arguments.
- **Two writers during the switch.** Phase 5 switches the hub in the same
  session and verifies both paths write identical lines.
- **Replacing a live unit.** Dry-run first; keep the old unit file until the
  new timer has fired once successfully.
- **Renderer regressions in the existing four tabs.** The existing browser and
  parity tests run unchanged.

## Out of scope

- Remote or multi-user access, accounts, or a cloud transport.
- Incident, PR-review or security decisions (only work-item proposals).
- Sending notes to sessions from the dashboard.
- Moving the hub's personal pages (media, security, newspaper) here.
- Replacing the hub's own Shipyard page with the shared renderer.

## Hardening (polished 2026-12-15)

No specialist manifests (`.agents/specialists/` absent) and no `[memory]`
table: neither gate applies. No open owner decision; D1–D8 are locked.

**Baseline measured 2026-12-15:** `bats tests/` → 1065 ok, 0 failed.
`python3 -m unittest dashboard.tests.test_operator dashboard.tests.test_reader
dashboard.tests.test_server` → 121 tests OK. `bash scripts/leak-check.sh` →
clean. Live units: `shipyard-dashboard.service` (active, port 8765) and a
hand-made `shipyard-work-queue.{service,timer}` whose unit files live in the
hub repository.

**Builder protocol.** Converge honestly or report the precise blocker with the
actual evidence — NEVER fake green, weaken a check, or hand-wave "should work".
Run the real command, read the real file, curl the real port, and report exact
output (exit codes, JSONL lines, HTTP codes), not adjectives.

**Standing constraints and pinned traps.**

- Work on `main` (owner's standing rule for this repository); units run from
  this clone, so every commit is fleet-live. Each phase is additive and leaves
  existing commands and routes byte-compatible; run the full bats suite before
  every commit.
- Leak trap: stage a new file before `bash scripts/leak-check.sh`.
- Content-assertion trap: a test that greps docs asserts a phrase within one
  source line.
- Check CI after pushing, not only the local suite.
- New knob `SHIPYARD_DASHBOARD_ACTIONS` must be baked by the installer and
  listed in the README knob table.
- Headless browsers started by a test are gone afterwards
  (`pgrep -fa 'chrom.*headless'` shows none that this session started).

**Gates per phase** (classes from `.agents/gates.md`):

| Phase | Commands | Must-fail-first proof |
|---|---|---|
| 1 | `python3 -m py_compile agents/lib/work-items.py`; `bats tests/work-items.bats`; `bats tests/`; leak check | New bats cases for `act` and `decide` fail before the code exists (unknown subcommand), including: non-proposed item refused with exit 2, bulk drop all-or-nothing, decision line shape. |
| 2 | dashboard unittests; `bats tests/dashboard.bats`; `curl` the three GET routes on a server started on a free port with a fixture root | Unittest for each route fails with 404 pre-change; existing POST-405 cases pass unmodified. |
| 3 | same, plus curl each refusal | Cases: no flag → 405; flag but no token → 403; foreign Origin → 403; `text/plain` → 415; bad action → 400; wrong state → 409; success → 200 and the ledger line exists. Each asserts nothing was written on refusal. |
| 4 | `node dashboard/tests/browser.mjs --viewport 390x844` and `--viewport 1440x900`; `renderer-parity.mjs`; read the screenshots | Browser test asserts the Work tab's rows and performs approve, deny, build now, drop, undo against a fixture server, checking the fixture ledger after each. |
| 5 | `bash -n scripts/install-dashboard.sh`; `--dry-run`; real install; `systemctl --user list-timers 'shipyard-work-queue*'`; start the service once and read its journal; `curl` port 8765; deck freshness | `tests/dashboard-install.bats` cases for the two flags fail pre-change. |

**Live-system change (phase 5) — verify and rollback written in advance.**
Verify: the timer lists a next run, one manual start exits 0, `/api/work`
returns the fleet, and the hub's Work view still loads. Rollback: `systemctl
--user disable --now shipyard-work-queue.timer`, restore the previous unit
files from the hub repository's `systemd/` directory, `daemon-reload`,
`enable --now`; restart `shipyard-dashboard.service` without `--actions`.

**Phase 4 subagent brief.** You own `dashboard/static/renderer.js`,
`renderer.css`, `app.js` and `dashboard/tests/browser.mjs` only. Inputs: the
endpoint contract in the Ledger after phase 3 and this ticket's Design
section. Add the Work tab per D6 and extend the browser test per the table
above. Do not change server code; if the contract is insufficient, stop and
report. Return ≤40 lines: files changed; commands run with exit codes; test
counts; screenshot paths; blockers. Converge honestly or report the precise
blocker with the actual evidence — never fake green or weaken a check.

## Ledger

- **Phase 1** — `89f095c`. builder: inline (small, rule-heavy). Six new bats
  cases failed first (five of six; the sixth asserts a refusal, which an
  unknown subcommand also satisfies), then passed. `bats tests/` 1079 ok.
- **Phases 2 and 3** — `bee8df8`, committed together: the write routes share
  the read routes' module and tests. builder: inline (security-sensitive).
  `dashboard/management.py` holds the logic. Nine endpoint tests cover every
  refusal (no flag 405, missing or wrong token 403, missing or foreign Origin
  403, non-JSON 415, bad body 400, unknown item 404, wrong state 409) and each
  asserts the ledger bytes are unchanged; 130 dashboard tests OK. Deviation
  from D3: `decide` writes the ledger event itself rather than relying on a
  reconcile, so an item no longer in the design result file still moves.
- **Phase 4** — `9069c17`. builder: subagent (1 agent), re-verified by the
  orchestrator. `node dashboard/tests/browser-work.mjs` at 390x844 and
  1440x900: 83 assertions each, exit 0; `browser.mjs` standalone 116 and
  embedded 118 at both sizes; `renderer-parity.mjs` exit 0 at both. Screenshots
  read at both sizes. The renderer never names an endpoint path: it passes an
  action name and the adapter maps it. The tab exists in the DOM only when a
  work root is configured, which keeps hosts without the adapter unchanged.
- **Phase 5** — `fc532cb`. builder: inline (live units). Four installer bats
  cases (three failed first). `decide` gained `--project` (a project with no
  ledger still gets its decision line), `--lineage`, `--decided-at`, and
  reconciles a proposal filed since the last pass, so the owner's hub needs no
  writer of its own. `bats tests/` 1087 ok, 0 failed; leak check clean; deck in
  sync.
- **Live, 2026-12-16.** Installed with `--work-root --actions --work-queue
  --work-snapshot`; the hand-made queue units were moved aside first.
  `--doctor` clean. `/api/session` → actions on; `/api/work` → 201 items in 5
  projects; `/api/sessions` → 18 sessions. The new timer's first pass at 00:05
  logged `"event": "pass", "projects": 5`. One real action on the disposable
  dogfood project: drop without the token → 403; with it → 200 and
  `superseded` in its ledger; reopen → back to `approved`, as before. The hub's
  board performed the same drop and undo through `act` and returned 409 with
  the writer's reason for a build with no ticket.

**Not verified / deferred.**

- No real approve or deny was taken on the live fleet: every live proposal is
  the owner's to decide. Those paths are covered by the endpoint, browser and
  hub tests only.
- `--work-queue` is systemd only; on launchd the installer refuses it.
- `browser-work.mjs` is a manual gate, like `browser.mjs`: neither runs in CI.
- Phase 4 had no separate failing-first run of the browser test.
