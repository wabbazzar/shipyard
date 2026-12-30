# Work items: one tracked lifecycle from proposal to shipped fix

Every proposal becomes a work item with a real state. The ledger is
`<project>/data/work-items.jsonl`: append-only, one JSON line per state
change, keyed by the proposal id.

```
proposed → approved → ticketed → building → shipped
```

Exits: `denied`, `superseded` (the problem went away, or another item covers
it), `failed` (a step ran and did not produce its result) and `blocked`
(something stood in the way when a build was due).

A ticket answers the items that it names in its metadata, above its first `##`
section or under `## Metadata`. Further down it can mention any item. An item
closes with its first ticket. Another one that names it takes over when the
first is put away, or when it is finished and the owner has reopened the item. A
ticket whose file gets another name is still the same one.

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
- `build_now` needs a Ready ticket, a `ticketed`, `failed` or `blocked` item and
  a project whose crew builds tickets; a failed or blocked item is reopened
  first. One item at a time.
- `drop` supersedes any item that is not already closed or building, and ends a
  request to build it. `reopen` brings back a `shipped`, `superseded`, `failed`
  or `blocked` item, and is how a drop is undone. It ends a block, also one that
  a person had set before the drop. An item that had shipped closes again only
  with a ticket that is finished after the reopening.
- A request naming several items changes all of them or none.
- Exit 2 means the request was refused: the reason is on stderr and the item is
  as it was.

## Who writes what

| Event | Written by | Proof it rests on |
|---|---|---|
| `proposed` | `sync` | a row in the design result file |
| `seen_again` | the proposal writer | a repeat failure of the same unit while the item is open or was decided a short time ago |
| `approved` / `denied` | `decide`, `sync` | a line in `data/decisions.jsonl` |
| `build_requested` / `superseded` / `reopened` | `act` | the owner's button |
| `superseded` | `sync` | the on-call crew closed the row, a ticket for the same idea exists, or the item's own ticket was put away as abandoned or closed |
| `ticketed`, then `ticket_seen` | `sync` | a ticket whose metadata names the item, in `pending/`, `complete/`, `freezer/` or `archive/` under `docs/tickets/`, or in `[write_ticket] archive_dir`; then each time that file has moved or changed |
| `ticket_attempted`, `build_started` / `build_finished` | `work-queue.py` | the runs that it starts. One that was cut off is recorded as failed by the next pass |
| `shipped` | `sync`, `work-queue.py` | the commit that put the ticket into `archive_dir` on the trunk of the checkout or of the remote; in the checkout `docs/tickets/complete/` counts, too |
| `blocked` / `failed` | `work-queue.py` | a guard refused; a step produced nothing or was cut off |

`sync` is idempotent: it appends only what the evidence proves and the ledger
does not record yet.

## The queue

`agents/build/work-queue.py --root <code dir>` makes one pass over every
project with an initialised ledger. It brings each ledger up to date, and it
writes tickets and builds them where the project's settings say so:
`[build] ticket_mode = true` and not paused. A project with an `[install] level`
also needs level 4 or 5 and, if it lists `agents`, `build` among them.

```toml
[build]
ticket_mode            = true
ticket_trigger         = "nightly"   # or "approval"; unset = nightly
ticket_nightly_hour    = 2           # local hour the nightly window opens (3 h)
ticket_write_grace_min = 20          # wait this long for a session to write the ticket
```

- **Ticket step.** An approval that still has no ticket after the grace period
  gets one headless write-ticket + polish-ticket run. If no ticket names the
  item afterwards, the item is `failed`.
- **Build step.** After the ticket step, a Ready ticket is built with
  `runner.sh --mode ticket`: that of the first project by name, and there that
  of the oldest proposal. `nightly` builds only inside the window; `approval`
  builds on the next pass. A `build_requested` event ("build now") builds on the
  next pass under either trigger, before all other builds.
- **Guards.** No build on a dirty checkout or on another branch than the trunk,
  except at `[install] level` 4 and 5, where a build has a worktree of its own.
  None while another build of the project runs, while nobody knows the project's
  trunk, of a ticket that the remote trunk has as finished, or while the remote
  cannot be asked about that. A busy live session in the project defers the
  build (`QUARTET_SESSIONS_CMD` prints `NAME<TAB>STATE<TAB>DIR`); "build now"
  skips that wait. One automatic attempt per item in 20 hours. A failed build is
  not retried until someone reopens it, and one that ended well is repeated only
  on "build now". A build counts for every open item that its ticket answers,
  but not for one that a person has blocked, nor for one approved after the item
  that had it built was dropped.
- **Merges.** Once an item's ticket has been built, well or not, or is finished in
  the checkout, the queue looks for it on the remote trunk, on every pass, and
  marks the item `shipped` when it is finished there, so nobody has to pull the
  shared checkout. Until then an item whose build ended well is with the crew for
  three days and then waits for you, at level 4 from the start.
- **Tickets that wait for you.** The queue builds a ticket only when its file in
  the project's checkout is in `pending/` and says `Ready` at that moment. A Ready
  one written more than 14 days before the ledger was initialised, and one that
  was shipped and reopened, need an explicit "build now". The item then has
  `waiting_on` `owner` and says why in `reason`, as it does when the project's
  crew builds no tickets or its settings cannot be read. A build that was asked
  for starts by itself once its ticket is Ready.
- **Load.** One build and one ticket run per pass, fleet-wide.
- **Trouble.** What goes wrong in one project is printed as an `error` and does
  not stop the others. The pass then ends with exit 1. A project whose settings
  cannot be read is a `skip` instead, and its items on the board say so.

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
`ticket`, `waiting_on` (`owner`, `crew`, `nobody`), `reason`, `can_build` ("build
now" is accepted), `age_in_state_h`, `stuck` and `legacy`.
