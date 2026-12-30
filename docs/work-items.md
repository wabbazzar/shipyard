# Work items: one tracked lifecycle from proposal to shipped fix

Every proposal becomes a work item with a real state. The ledger is
`<project>/data/work-items.jsonl`: append-only, one JSON line per state
change, keyed by the proposal id.

```
proposed → approved → ticketed → building → shipped
```

Exits: `denied`, `superseded` (the problem went away, or another item covers
it), `failed` (a step ran and did not produce its result) and `blocked`.

## Owner actions

The owner changes an item through two commands. The dashboard's Work tab calls
the same code, so the rules are identical either way.

```bash
work-items.py decide --root ~/code --id <item> --decision approve [--build-now] [--reason "..."]
work-items.py decide --root ~/code --id <item> --decision deny --reason "..."
work-items.py act    --root ~/code --action build_now --id <item>
work-items.py act    --root ~/code --action drop   --id <item> [--id <item> ...]
work-items.py act    --root ~/code --action reopen --id <item> [--id <item> ...]
```

- `decide` works only on a `proposed` item. It appends the decision line to the
  project's `data/decisions.jsonl` and records the matching ledger event, so
  the item shows `approved` or `denied` immediately. `--build-now` asks for a build on the
  next queue pass.
- A proposal filed since the last queue pass is reconciled first, so it can be
  decided at once. `--project <dir name>` is needed only for a project that
  keeps no ledger: there the decision line is all that is written, and a second
  decision on the same item is refused. `--lineage '{"decided_by":"human"}'`
  adds the optional outcome-lineage fields (`decided_by`, `decision_class`,
  `default_withheld`); any other field is refused.
- `build_now` needs a Ready ticket and a `ticketed`, `queued`, `failed` or
  `blocked` item; a failed or blocked item is reopened first. One item at a time.
- `drop` supersedes any item that is not already closed or building. `reopen`
  brings back a `shipped`, `superseded`, `failed` or `blocked` item, and is how
  a drop is undone.
- A request naming several items changes all of them or none.
- Exit 2 means the request was refused; the reason is on stderr and nothing was
  written.

## Who writes what

| Event | Written by | Proof it rests on |
|---|---|---|
| `proposed` | `work-items.py sync` | a row in the design result file |
| `seen_again` | the proposal writer | a repeat failure of the same unit while the item is open |
| `approved` / `denied` | `sync` | a line in `data/decisions.jsonl` |
| `superseded` | `sync` | the on-call crew closed the row, or a ticket for the same idea exists |
| `ticketed` | `sync` | a ticket under `docs/tickets/` that cites the item id |
| `build_started` / `build_finished` | `work-queue.py` | the ticket-mode build run. When that was cut off, the next pass records it as failed |
| `shipped` | `sync`, `work-queue.py` | the ticket is in `docs/tickets/complete/` |
| `blocked` / `failed` | `work-queue.py`, `sync` | a guard refused, or a step produced nothing |

`sync` is idempotent: it appends only what the evidence proves and the ledger
does not record yet.

## The queue

`agents/build/work-queue.py --root <code dir>` makes one pass over every
project with `[build] ticket_mode = true` and an initialised ledger.

```toml
[build]
ticket_mode            = true
ticket_trigger         = "nightly"   # or "approval"; unset = nightly
ticket_nightly_hour    = 2           # local hour the nightly window opens (3 h)
ticket_write_grace_min = 20          # wait this long for a session to write the ticket
```

- **Ticket step.** An approval that still has no ticket after the grace period
  gets one headless write-ticket + polish-ticket run. If no ticket citing the
  id exists afterwards, the item is `failed`.
- **Build step.** The oldest ticket whose file says `Status: Ready` is built
  with `runner.sh --mode ticket`. `nightly` builds only inside the window;
  `approval` builds on the next pass. A `build_requested` event ("build now")
  builds on the next pass under either trigger.
- **Guards.** No build on a dirty checkout, except at `[install] level` 4 and 5,
  where a build has a worktree of its own. A busy live session in the project
  defers the build (`QUARTET_SESSIONS_CMD` prints `NAME<TAB>STATE<TAB>DIR`);
  "build now" skips that wait. One automatic attempt per item per day. A failed
  build is not retried until someone reopens it, and one that ended well is
  built again only on "build now", unless its change has merged.
- **Merges.** An item whose change has not merged three days after its build is
  `blocked`. At level 4 and 5 the queue first looks for the finished ticket on the
  remote trunk and marks the item `shipped` when it is there, so nobody has to
  pull the shared checkout.
- **Tickets that wait for you.** The queue does not build a ticket whose status
  is not `Ready`, and a Ready one written more than 14 days before the ledger was
  initialised needs an explicit "build now". The item then has `waiting_on`
  `owner` and says why in `reason`. A build that was asked for starts by itself
  once its ticket is Ready.
- **Load.** One build and one ticket run per pass, fleet-wide.

## Starting a project

```bash
python3 agents/lib/work-items.py sync --project <dir> --init --match-titles
```

`--init` stamps the cutover: approvals from before it that never got a ticket
are marked `legacy` and the queue ignores them. `--match-titles` closes old
approvals that an existing ticket already answers.

## Reading it

```bash
python3 agents/lib/work-items.py reduce --project <dir>          # one project
python3 agents/lib/work-items.py fleet --root <code dir> --out f  # all, for a dashboard
```

Each item carries `spans` (one per state, with start and end), `builds`,
`ticket`, `waiting_on` (`owner`, `crew`, `nobody`), `age_in_state_h`, `stuck`
and `legacy`.
