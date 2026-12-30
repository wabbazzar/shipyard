# Operating Shipyard

This guide is the operational reference for an installed crew. Installation,
repair, and scheduler lifecycle are in [INSTALL.md](INSTALL.md); role design
is in [ARCHITECTURE.md](ARCHITECTURE.md).

## Safety defaults

Start with a human reviewer and a low-stakes project. The controls below are
the important defaults to preserve.

| Control | Configuration | Default |
|---|---|---|
| How much runs at all | `[install] level` ([levels](INSTALL.md#automation-levels)) | unset |
| PR reviewer | `project_owner` | required |
| Self-merge | `[medic] can_merge` | `false` |
| Merge with no CI | `[build] allow_no_ci` | `false` |
| Protected paths | `[build] forbidden_paths`, checked by code at level 4 and 5 and only written in the prompt otherwise | `[]` |
| Rules-memory review | `[memory]` | off |
| Shoulder stop gate | `CRITIC_BLOCK=1` | disarmed |
| Per-consumer token caps | role budget settings | 1M tokens/day |

Use `install.sh --dry-run` before any install change and
`install.sh --doctor --project <dir>` to audit the installed surface without
writing. The doctor recognizes intentionally disabled roles and reports only
actual drift. See [INSTALL.md](INSTALL.md) for its finding classes and repair
options.

## Fleet inspection

`shipyard inspect [--json] [--days N]` is a strictly read-only, bounded view
of matching current-user manifests into the current Shipyard core. It does not
certify fleet health: missing or malformed sources, snapshot limits, and
recommendations remain bounded by evidence and reported limitations. Its JSON
is stable schema-v1 output; its normal console is for human review.

The inspection reports six independently enforced daily consumers—Design,
Build, Release runner, Release shoulder critic, Medic, and Scribe—without
collapsing their token gates. A multi-project Design or shoulder budget
recommendation needs exact manifests proving one resolved unscoped gate root;
it never infers an unknown shoulder root.

## Probes and release checks

Medic can watch HTTP endpoints and deterministic drift checks:

```toml
[[medic.probes]]
name = "api"
url = "https://api.example.com/api/auth/me"
expect_status = 401
timeout_sec = 10

[[medic.checks]]
name = "deployment-drift"
cmd = "scripts/medic-checks/deployment-drift.sh"
timeout_sec = 30
restart_unit = "myproject-deploy.timer" # optional and whitelisted
```

A probe that misses is asked again before it counts: `retries` (default 1)
more attempts, `retry_delay_sec` (default 3) apart, so one dropped connection
is not an incident. Set `retries = 0` on a probe to fail on the first miss.

A drift check that can authorize a restart may need two valid observations
to make that decision. Set `inconclusive_exit_code = 75` on that individual
check and return 75 when an observation is unavailable. Medic logs that
outcome, leaves the previous pass and incident state intact, and requires a
new observation before it can trigger a repair. A separate notify-only check
can report prolonged loss of visibility. The optional code must be a whole
number from 1 to 123. Zero means success, and wrapper timeouts and launch
errors retain their failure meaning.

A repeated-failure check for a crew that fails without tripping a unit
(read-only; `skipped` runs are neutral, an `ok` run resets the streak). The
cooldown below applies, so it notifies at most once per UTC day:

```toml
[[medic.checks]]
name = "design-fail-streak"
cmd = 'bash "$QUARTET_DIR/agents/lib/job-fail-streak.sh" --svc <project>-<design display> --threshold 2'
timeout_sec = 10
```

A failure that stays up after medic proposes its repair is re-classified on
every scan, spending tokens each time. To record a cooldown once the repair is
proposed (or is already open, or the daily cap is hit):

```toml
[medic]
freeze_proposed_repairs = true # default: false
```

Scan incident ids roll at UTC midnight, so a persistent failure is looked at
again the next day.

Failed drift checks become `infra` incidents, or `restart` incidents when the
unit is permitted; they are not silently treated as code regressions. Starter
checks live in `agents/medic/check-examples/`.

An incident, open or frozen, is closed as soon as its own unit recovers: when
a scan finds that unit's result file recording a finished pass newer than the
incident (or, for a probe, freshness or drift check, a healthy outcome in a
later scan), it emits `medic.incident.resolved` with `via=unit_recovered`. The
cooldown stays in place, so a relapse inside the window does not page twice.

For a failed systemd oneshot without a crew result file, medic checks the
user service manager for a later invocation that started and finished
successfully. An inactive unit alone cannot establish recovery. Older tracked
post-run incidents with a duplicated project prefix can recover when the
original failed job's episode identifies the exact service and that service
subsequently passes.

A code regression becomes one `incident-repair` proposal per failing unit: the
post-run hook and the next scan share a key, and each proposal records
`created_at`. Two opt-in keys keep that proposal honest; unset, both are off:

```toml
[medic]
resolve_recovered_repairs  = true   # close an undecided repair once its unit passes
repair_decision_hold_hours = 72     # a verdict covers the same unit this long
```

With `resolve_recovered_repairs`, every scan re-checks the whole backlog of
open, undecided repair proposals against current evidence before anything is
paged, and closes (emitting `design.proposal.resolved`) the ones that no longer
hold:

- `resolved` — the unit's own result file records a finished, passing run newer
  than the proposal;
- `duplicate` — the owner already ruled on that unit at or after the proposal
  opened, or an earlier undecided proposal already describes the same unit.

Rows written before proposals were keyed are attributed to a unit only when
they name exactly one. A probe, freshness or drift check has no result file;
its healthy outcome in a scan is the evidence instead. Decided proposals and
proposals opened after the pass or the verdict are never closed this way, so a
new failure still opens a new proposal. `repair_decision_hold_hours`
stops a still-failing unit from reopening the repair the owner just approved or
denied; a pass seen since the verdict lifts the hold, and after the window an
unrepaired failure is raised again.

Design proposals are also checked against everything already on file, decided
or not, before they open: a proposal with the same title, the same source
signal, or the same idea in other words (`agents/lib/proposal_dedup.py`) is
dropped and recorded as `design.proposal.deduped` with the id it repeats.
`[design] proposal_similarity` (default `0.5`) is the share of title wording
two proposals must have in common; `0` matches exact titles only.

An owner request in `data/fyi-requests.jsonl` stops being shown to the design
crew once a proposal cites it. A request handled another way (fixed directly,
or by a hand-written ticket) cites nothing, so it would be proposed again.
Set `[design] fyi_closures_log` to a project-relative JSONL file and append
one row per request closed that way:
`{"id":"<request id>","ts":"<UTC time>","reason":"<why>","ref":"<commit or ticket>"}`.
Only the `id` is matched, and it must equal the request's id exactly. With the
key unset the file is ignored; a missing file or a malformed line closes
nothing and never fails the run.

### Plain-language explanations

A proposal is written for the agent that will build it. An owner who last
thought about the project days ago has to decide on it anyway. Set

```toml
[explain]
required = true
about = "A workout app: it turns a training goal into workouts and tracks progress."
```

and every request to the owner also carries an `explain` object: the request in
short, what is wrong today, what approving changes, what denying costs, the
risk, and a definition for each unfamiliar word in the title.
`agents/lib/explain-guide.md` is the authoring guide. The design crew writes
the explanation while it drafts; a repair proposal from medic gets one from a
single-purpose writer call after the page is sent.

`agents/lib/explain.py` accepts or refuses each explanation with no model
involved: plain sentences inside length limits, nothing shaped like code, no
crew display names, listed jargon defined, and every unfamiliar title term
defined. A refused one goes to the writer along with the reasons
(`writer_attempts`, default `2`; `0` never calls the writer). A proposal is
never dropped for want of an explanation. `design.proposal.explained` records
the `outcome` (`inline`, `repaired`, `written` or `missing`), and the writer's
tokens count against the role's daily budget. `about` is one sentence on what
the project is, for a cold reader; it falls back to `[design] north_star`.

A host dashboard can get the same object for any other request it shows:

```bash
agents/lib/explain.sh --ask request.json --title "<title>" --names "<crew names, comma-separated>"
```

It prints `{"explain":{...},"tokens":N}` and exits 0, or `{"errors":[...]}`
and exits 1. The request is any JSON object; `project`, `about`, `kind` and
`title` help most.

Release can opt into its daily dependency, header, and recent-secret sweep via
`[release.security]`. A blocking gate and `verify_gate` can require the real
test/typecheck commands after the model verdict. With `[release] llm_eval_result`
set, the runner also checks the project's LLM eval, so an eval that was skipped
or never ran cannot be reported as a pass
([config keys](INSTALL.md#l3--project-config)). The exact role behavior and
config semantics are in [the Release role](../agents/release/role.md).

`job.end` records how long the blocking gate took and what it was allowed, as
`elapsed_sec` and `budget_sec`. When a gate passes but used 80% of its limit or
more, release sends one routine notification per UTC day that names the gate,
the time and the limit, so that you can split the suite or raise the limit
before a night is lost. Set `[release.blocking_gate] warn_at = 0.9` to move the
warning, or `0` to turn it off. With `signal_level = "actionable"` in
`[notify]`, routine notifications are not sent; the warning is then only in the
event stream, as a `notification.decision` with the episode `gate-time:...`.

### Layout checks

Unit tests pass while a button hangs off a small phone, sits under the bottom
bar or cannot be scrolled to. The layout audit opens an app's pages in a real
browser and reports those. Start the app, then (`$QUARTET_DIR` is the Shipyard
checkout):

```bash
node "$QUARTET_DIR/kit/browser/layout-audit.mjs" --base http://127.0.0.1:4173 --routes /,/settings
```

Each route is opened at 320x568, 390x844 and 1280x900, in light and dark, each
time as a new visitor. The audit scrolls the page and clicks nothing. `--help`
lists the rules and flags. Exit codes: 0 clean, 1 findings, 2 a bad call or a
page that could not be checked, 3 no browser. A 3 is not a pass: from level 1
(gates) up, treat it as a failure.

Some layouts exist only after a click, or for a signed-in visitor. A settings
file covers them (`--config layout.mjs`):

```js
export default {
  routes: ['/', '/settings'],
  states: [{ name: 'menu open', route: '/', prepare: page => page.click('#menu') }],
  setup: context => context.addInitScript(() => localStorage.setItem('guest', 'true')),
  knownGaps: [{ rule: 'covered', route: '/settings', ticket: 'docs/tickets/pending/12.md' }],
};
```

- `data-audit-allow="covered"` on an element exempts it, and everything in it,
  from that rule. Use it where the layout is meant to be that way. Where a
  finding names two elements, such as a button and the bar over it, the mark
  counts on either.
- A known gap is a real finding that waits for its ticket. Once a full run (one
  without `--routes`, `--sizes` or `--themes`) finds that an entry matches
  nothing, or names a page or a size that is not in the run, it fails until the
  entry is corrected or deleted.
- The last line always counts both. Whatever could not be checked is printed as
  `not checked`, with the reason. Frames and web components always are: the audit
  does not look inside them.
- `redirect` cannot be accepted or switched off: a page that sends the visitor
  elsewhere, for example to a login, is never checked. Where an app keeps its
  pages behind a `#`, a bare `/` fits all of them, the login too, so list
  routes like `/#/settings`.
- `top-edge-fill` runs only on a page with an `apple-mobile-web-app-capable` or
  `mobile-web-app-capable` tag. A manifest link alone does not count.
- A carousel that clips its slides and moves them by `scrollLeft` looks like any
  box that cuts off its content, so the slides beside the first one are reported
  as `unreachable`. Give it the mark.
- `box-overflow` looks at the right edge only, so it finds little on pages that
  run from right to left.
- No service worker starts: `register()` never answers. An app that waits for one
  before it draws shows nothing here, so give it a stand-in in `setup`.
- The browser is the project's own Playwright, or else the one in
  `PLAYWRIGHT_MODULE_DIR`, `NODE_PATH` or a `node_modules` folder above
  Shipyard. Shipyard never installs it. Only Chromium is supported.
- Tests that already drive a page can call the rules directly:
  `auditLayout(page)` from `kit/browser/audit.mjs` returns the findings as a
  list.

No Shipyard job runs the audit by itself. The project's gate file tells the
agents when to. The installer never changes a gate file that exists, so add the
"Layout audit" paragraph from `skills/gates.md.template` to an older one by hand.

## Notifications and environment variables

Scheduler jobs receive a deliberately small environment. The installer bakes
the notification command, event directory, and optional ops snapshot into
each generated job; rerun it after changing one.

`QUARTET_*` is a legacy compatibility prefix, not the product name. These are
the currently supported variable names and must remain unchanged until a
separate compatibility migration is implemented.

| Variable | Purpose |
|---|---|
| `QUARTET_NOTIFY_CMD` | command accepting `(title, body)` for owner alerts; unset is silent |
| `QUARTET_EVENTS_DIR` | JSONL event directory |
| `QUARTET_OPS_JSON` | optional operations-state snapshot |
| `SHIPYARD_DASHBOARD_PORT` | loopback dashboard port; default `8765` |
| `SHIPYARD_WORK_ROOT` | directory of project checkouts for the dashboard's Work view; unset hides it |
| `SHIPYARD_DASHBOARD_ACTIONS` | `1` lets the dashboard record owner actions; unset refuses every write |
| `QUARTET_SESSIONS_CMD` | optional command printing `NAME<TAB>STATE<TAB>DIR` per live agent session |
| `QUARTET_SCRIBE_PRE_HOOK` | optional executable before a Scribe pass |
| `CODE_ROOT` | root scanned by the fleet overseer; default `~/code` |
| `OVERSEER_HARNESS`, `OVERSEER_MODEL`, `OVERSEER_WALL_CLOCK` | fleet-overseer judge selection and cap |
| `SPAWN_STALL_RETRIES`, `SPAWN_STALL_BACKOFF` | transient model-stall retry policy |

Shoulder-mode delivery uses `CLAUDE_NOTE_CMD`, `CRITIC_NOTE_HARNESS`,
`CRITIC_NOTE_DELIVER_CMD`, and, for Hermes, `CRITIC_NOTE_TARGET`. Wiring it is
additive and opt-in: `install.sh --wire-shoulder`. See
[shoulder mode](shoulder-mode.md#knobs) for delivery exits, retry behavior,
and the stop gate.

Set the notification threshold in the project config:

```toml
[notify]
signal_level = "actionable"
```

The order is `routine < actionable < urgent`. Valid policies are `all`,
`actionable`, `urgent`, and `off`; an unset or invalid value preserves alert
delivery rather than hiding an urgent notification. When sending through
Signal’s styled mode, escape a bare `~` in generated prose.

## Event history and dashboard

Events append to daily JSONL files. They record starts and finishes, Design
proposals, Medic incident lifecycle, and Release critiques. The optional
dashboard is a separate private loopback service over that history, read-only
unless installed with `--actions`;
it has no cloud transport or database.

```bash
scripts/install-dashboard.sh --install --dry-run
scripts/install-dashboard.sh --install
shipyard dashboard
```

The dashboard API, schema compatibility, renderer ownership, lifecycle, and
adapter rules belong to [dashboard/README.md](../dashboard/README.md). Do not
rebuild its view from raw JSONL in another client.

## Stopping or removing a crew

Disable the relevant user timer or LaunchAgent when immediate shutdown is
needed. For a normal removal, use:

```bash
install.sh --uninstall --project <project_dir> [--dry-run]
```

Uninstall removes installer-owned jobs, the release critic with its Claude hook,
and shared-skill symlinks only. It
leaves the project’s `.agents/` configuration, gates, data, and temporary
artifacts intact.

## Release CPU budget

On a shared machine, optionally create `~/.config/shipyard/release-cpu.toml`
in the scheduler account. The policy is local to that account. Removing it
restores the original behavior on the next invocation.

```toml
max_cpus = 8
limit_projects = ["example"]
```

`max_cpus` must be a positive integer. Omit `limit_projects` to observe
only. Invalid policies stop installation of the release role and release
runs before project changes. Install and dry-run print a preview. Run
`agents/release/runner.sh --project DIR --check-config` to see the plan
without starting a release. The preview reports the caller's available
logical CPUs, which can differ from the scheduler's.

In daily, hook and post-merge modes the runner records a `release.cpu`
event with available and effective CPUs and the host's CPU PSI some
60-second average when readable. This measures runnable work waiting for
CPU across the host. It cannot identify which process caused a delay.
The daily and hook reviewer gets the measurement and checks for excessive
worker counts and overlapping jobs. CPU pressure alone never fails a gate.

On Linux, a listed project uses the first N allowed logical CPUs for the
release runner and its descendants, including checks and the model harness.
A tighter inherited affinity is preserved. This can lengthen checks within
existing deadlines. Multiple releases may share CPUs. Programs can change
their own affinity or use fixed worker counts. Independent deployments,
app servers and interactive shells are outside this limit. Systems without
affinity support report `unsupported` for selected projects.
