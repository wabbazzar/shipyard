#!/usr/bin/env python3
"""work-items.py — one tracked lifecycle per proposal, from proposed to shipped.

The ledger is <project>/data/work-items.jsonl: append-only, one JSON line per
state change, keyed by the proposal id. Nothing is edited in place, so the
history is the timeline and two writers cannot corrupt each other.

    {"ts": ISO-8601 UTC, "id": "mentat:<project>:<8hex>", "event": <event>,
     "actor": <who>, "data": {...evidence...}}

Events and the state each one leaves the item in:

    proposed        -> proposed      approved       -> approved (ticketed, if it has a ticket)
    denied          -> denied        superseded     -> superseded
    ticketed        -> ticketed      build_started  -> building
    build_finished  -> ticketed (ok, until the ticket is seen in complete/)
                       or failed
    shipped         -> shipped       failed         -> failed
    blocked         -> blocked       unblocked      -> as it was before, or as a build or a ticket has left it since
    reopened        -> ticketed | approved | proposed
    seen_again, ticket_attempted, ticket_seen and build_requested (the owner
    asked for this one now) change no state

`sync` is the reconciler: it derives proposed / approved / denied /
superseded / ticketed / shipped from evidence already on disk (the design
result file, data/decisions.jsonl, tickets that name the id) and appends only
what the ledger does not record yet. It is idempotent. Build events are
written directly by the queue (agents/build/work-queue.py).

Commands:
    append  --project DIR --id ID --event E [--actor A] [--data JSON] [--ts ISO]
    sync    --project DIR [--match-titles] [--events-dir DIR] [--init]
    reduce  --project DIR            print the project's items as JSON
    fleet   --root DIR --out FILE    fold every project into one snapshot
"""
import argparse
import fcntl
import glob
import json
import os
import re
import subprocess
import sys
import tempfile
from datetime import datetime, timedelta, timezone

LEDGER_REL = os.path.join("data", "work-items.jsonl")
META_ID = "_meta"
TERMINAL = {"shipped", "denied", "superseded"}
# Hours an item may sit in a state before the board flags it.
STUCK_HOURS = {"proposed": 72, "approved": 24, "ticketed": 48,
               "building": 3, "blocked": 24, "failed": 24}
WAITING_ON = {"proposed": "owner", "blocked": "owner", "failed": "owner",
              "approved": "crew", "ticketed": "crew", "building": "crew"}
STALE_READY_DAYS = 14
# So long the change of a build may take to merge before the board stops waiting for it.
BUILT_UNMERGED_H = 72
# So long an item rests after a build before the queue starts another one by itself: one attempt a day.
REST_H = 20
TICKET_DIRS = ("pending", "complete", "freezer", "archive")
SEEN = ("path", "number", "title", "status")      # what the ledger knows about a ticket's file
ID_RE = re.compile(r"mentat:[A-Za-z0-9_.-]+:[0-9a-f]{8}")
STOP = set("a an and are as at be but by for from has have in into is it its of "
           "on or so than that the their then there this to was were when with "
           "fix add bug feature chore docs daily failed failing gate".split())


def now_iso():
    return datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


def parse_ts(value):
    try:
        return datetime.fromisoformat(str(value).replace("Z", "+00:00")).astimezone(timezone.utc)
    except Exception:
        return None


def iso(dt):
    return dt.astimezone(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


def ledger_path(project_dir):
    return os.path.join(project_dir, LEDGER_REL)


def load_events(project_dir):
    return read_events(ledger_path(project_dir))


def read_events(path):
    """The rows of a ledger. One that somebody wrote by hand must not take the boards of all projects down: a line that
    is no event is left out, and what has the wrong type in one counts as not said."""
    events = []
    if not os.path.exists(path):
        return events
    with open(path, errors="replace") as f:
        for line in f:
            try:
                row = json.loads(line)
            except ValueError:
                continue
            if isinstance(row, dict) and all(row.get(k) and isinstance(row[k], str) for k in ("id", "event")):
                data = row.get("data") if isinstance(row.get("data"), dict) else {}
                events.append({**row, "ts": str(row.get("ts") or ""),
                               "data": {k: v for k, v in data.items() if k not in ("path", "status") or isinstance(v, str)}})
    return events


def append_events(project_dir, rows):
    """Append rows under an exclusive lock; one write per row keeps lines whole."""
    if not rows:
        return
    path = ledger_path(project_dir)
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "a") as f:
        fcntl.flock(f, fcntl.LOCK_EX)
        for row in rows:
            f.write(json.dumps(row, separators=(",", ":"), sort_keys=True) + "\n")
        f.flush()
        fcntl.flock(f, fcntl.LOCK_UN)


def make_event(item_id, event, actor, data=None, ts=None):
    return {"ts": ts or now_iso(), "id": item_id, "event": event,
            "actor": actor, "data": data or {}}


def load_config(project_dir):
    """The project's settings with its level applied, or {} when they are missing or cannot be read."""
    cfg = os.path.join(project_dir, ".agents", "config.toml")
    out = subprocess.run(["bash", "-c", 'source "$1/load-config.sh"; load_config_json "$2"', "_",
                          os.path.dirname(os.path.abspath(__file__)), cfg], capture_output=True, text=True)
    try:
        found = json.loads(out.stdout)
        tables = [found.get(name, {}) for name in ("install", "build", "write_ticket")]
        usable = all(isinstance(table, dict) for table in tables) and isinstance(tables[2].get("archive_dir", ""), str)
    except (ValueError, AttributeError):
        return {}
    return found if usable else {}


def builds_tickets(cfg):
    """Whether the work queue writes and builds tickets in this project."""
    return cfg.get("build", {}).get("ticket_mode") is True and not cfg.get("install", {}).get("paused") \
        and "build" in cfg.get("_shipyard_level", {"roles": ["build"]})["roles"]


def trunk_of(project_dir, cfg):
    """The project's trunk as in detect-trunk.sh, but without asking the remote: its `branch` setting, else what the
    remote's default was when somebody last looked, else "" for unknown."""
    return cfg.get("branch") or git(project_dir, "symbolic-ref", "--short", "refs/remotes/origin/HEAD").partition("/")[2]


def archive_of(cfg):
    """The folder of finished tickets."""
    return os.path.normpath(cfg.get("write_ticket", {}).get("archive_dir") or "docs/tickets/complete")


def is_ready(ticket):
    return (ticket.get("status") or "").lower().startswith("ready")


def same_file(one, other):
    """Whether two paths are of one ticket: it keeps its file name when it moves."""
    return os.path.basename(one or "") == os.path.basename(other or "")


# ---------------------------------------------------------------- reducer ---
UNLANDED = "Its ticket is finished in the project's checkout, but not on the trunk. The item closes when it is."


def next_move(item, now, cutover=None, cfg=None):
    """Who moves this approved item on, "owner" or "crew", and why not now. The boards show it and the build queue obeys
    it. Settings that cannot be read are {}; None means that the caller does not care about them."""
    ticket, asked = item["ticket"] or {}, item["build_now"]
    path = ticket.get("path") or ""
    folder = "" if ticket.get("missing") else os.path.basename(os.path.dirname(path))
    says = 'says "%s"' % ticket["status"] if ticket.get("status") else "has no status"
    if cfg == {}:
        return "owner", "The project's settings, .agents/config.toml, are missing or cannot be read."
    if item["built"] and not asked:
        held = bool(cfg) and cfg.get("_shipyard_level", {}).get("crew_prs") == "hold"
        if folder == "pending" and not is_ready(ticket):
            return "owner", "Built, but its ticket is still open and %s.%s" % (
                says, " Its pull request may still be open." if held else "")
        if now - (parse_ts(item["built"]) or now) > timedelta(hours=BUILT_UNMERGED_H):
            return "owner", "Built on %s, but not finished on the trunk: the change has not merged, it left the ticket " \
                            "open, or the remote cannot be asked." % item["built"][:10]
        more = next_move({**item, "build_now": True}, now, cfg=cfg)[0] == "crew"        # is the button any good?
        more = ' If it has merged, "Build now" goes on with the ticket.' if more else ""
        return ("owner", "Built. Its pull request waits for you." + more) if held else \
            ("crew", "Built. It closes when that change has merged." + more)
    if folder and os.path.dirname(path) == archive_of(cfg or {}):
        return "owner", UNLANDED if not item["reopened"] else \
            "Its ticket is in %s/, but the trunk has no commit that moved it there since the item was reopened. Move it back " \
            "to pending/ to go on, or drop the item." % folder
    if cfg is not None and not builds_tickets(cfg):
        return "owner", "No crew builds tickets here: see [install] level, agents and paused, and [build] ticket_mode."
    if not ticket:
        return "crew", None                     # the queue has it written
    if not folder:
        return "owner", "The project's checkout does not have its ticket, %s." % (path or "and the ledger does not name one")
    if folder != "pending":
        return "owner", "Only a ticket in pending/ gets built. This one is in %s/." % folder
    if not is_ready(ticket):
        return "owner", "Only a Ready ticket gets built. In the project's checkout this one %s." % says
    if asked:
        return "crew", None
    if item["shipped_before"]:
        return "owner", 'It was shipped before. Once the trunk has its ticket back in pending/, "Build now" builds it again.'
    # A Ready ticket from long before the queue existed may be out of date.
    written = parse_ts(item["written"])
    if cutover and written and written < cutover - timedelta(days=STALE_READY_DAYS):
        return "owner", 'This ticket is much older than the build queue. "Build now" builds it anyway.'
    last = item["builds"] and parse_ts(item["builds"][-1]["start"])
    if last and now - last < timedelta(hours=REST_H):
        return "crew", 'Its last build began less than %d hours ago, so the next one waits. "Build now" starts it at once.' % REST_H
    return "crew", None


def reduce_project(project_dir):
    return reduce_events(load_events(project_dir), os.path.basename(os.path.abspath(project_dir)),
                         cfg=load_config(project_dir))


def reduce_events(events, project, now=None, cfg=None):
    now = now or datetime.now(timezone.utc)
    cutover = None
    by_id = {}
    for ev in events:
        if ev["id"] == META_ID:
            if ev["event"] == "ledger_init" and not cutover:
                cutover = ev.get("ts")
            continue
        by_id.setdefault(ev["id"], []).append(ev)
    cut_dt = parse_ts(cutover) if cutover else None

    items, own = [], {}         # own: what each item's own builds say about its ticket
    for item_id, evs in by_id.items():
        evs.sort(key=lambda e: (e.get("ts") or "", 0))
        item = {"id": item_id, "project": project, "title": item_id, "type": "proposal",
                "severity": "med", "source": "design", "key": None, "state": None,
                "occurrences": 1, "last_seen": None, "ticket": None, "spans": [],
                "builds": [], "shipped": None, "reason": None, "build_now": False,
                "built": None,          # when the build of its ticket ended well, until that ships
                "reopened": None,       # when the owner last did that to it after it had shipped
                "written": None,        # when its ticket was
                "ticket_run": False,    # one began since the last approval. Still "approved" then, it did not end
                "to_build": False,      # the queue may build it, when its trigger allows that
                "can_build": False,     # the owner may ask for a build of it now
                "auto_blocked": False, "history": []}
        state = None
        before_block, failure = "approved", None
        names = {}                      # file name of each of its tickets -> the first name that this ticket had
        shipped_with = set()            # the first names of those that have closed it
        merged = 0                      # so many of its builds are older than the last shipping

        def first_name(path):
            return names.get(os.path.basename(path or ""), os.path.basename(path or ""))

        for ev in evs:
            name, data, ts = ev["event"], ev.get("data") or {}, ev.get("ts")
            new_state = state
            if name == "proposed":
                new_state = "proposed"
                for field in ("title", "type", "severity", "source", "key"):
                    if data.get(field):
                        item[field] = data[field]
                item["rationale"] = data.get("rationale", "")
                item["approx_dates"] = bool(data.get("approx_ts"))
            elif name == "seen_again":
                item["occurrences"] += 1
                item["last_seen"] = ts
            elif name == "approved":
                new_state = "approved"
                item["build_now"] = item["build_now"] or data.get("build") == "now"
            elif name == "denied":
                new_state, item["reason"] = "denied", data.get("reason") or None
            elif name == "superseded":
                new_state, item["reason"] = "superseded", data.get("reason") or None
            elif name == "ticket_attempted":
                item["ticket_run"] = True
            elif name == "ticketed":
                new_state = state if state in ("blocked", *TERMINAL) else "ticketed"        # only a person ends those
                before_block = "ticketed" if before_block == "failed" else before_block
                item["ticket"] = {k: data.get(k) for k in (*SEEN, "match", "commit")}
                item["written"] = item["written"] or ts
                names[os.path.basename(data.get("path") or "")] = first_name(data.get("path"))
            elif name == "ticket_seen" and item["ticket"]:
                item["written"] = data.get("written") or item["written"]
                called = os.path.basename(data.get("path") or "")
                names.setdefault(called, called if data.get("written") else first_name(item["ticket"]["path"]))
                item["ticket"].update({k: data.get(k) for k in SEEN if k in data or k == "status"},
                                      missing=bool(data.get("missing")))
            elif name == "build_requested":
                item["build_now"] = True
            elif name == "build_started":
                new_state = "building"
                item["builds"].append({"run": data.get("run"), "start": ts, "end": None,
                                       "outcome": None, "tokens": None, "trigger": data.get("trigger"),
                                       "ticket": first_name(data.get("path") or (item["ticket"] or {}).get("path"))})
            elif name == "build_finished":
                if item["builds"]:
                    item["builds"][-1].update(end=ts, outcome=data.get("outcome"),
                                              tokens=data.get("tokens"))
                item["build_now"], ok = False, data.get("outcome") == "ok"
                failure = None if ok else data.get("reason") or "build failed"
                if state not in (*TERMINAL, "blocked"):         # closed while it was being built, or held by a person
                    new_state, item["reason"] = "ticketed" if ok else "failed", failure
                before_block = ("ticketed" if ok else "failed") if before_block == "building" else before_block
            elif name == "shipped" and state != "superseded":       # dropped meanwhile, it stays that way
                new_state, merged = "shipped", len(item["builds"])
                item["shipped"] = {"ts": ts, **{k: data.get(k) for k in ("commit", "pr", "path")}}
                shipped_with.add(first_name((item["ticket"] or {}).get("path")))
                if item["ticket"]:
                    item["ticket"].update(path=data.get("path") or item["ticket"]["path"], status=None)
            elif name == "failed":
                new_state = "failed"
                item["reason"] = failure = data.get("reason") or data.get("step") or "failed"
            elif name == "blocked":
                if state != "blocked":
                    before_block = state or "approved"
                new_state, item["reason"] = "blocked", data.get("reason") or None
                item["auto_blocked"] = bool(data.get("auto"))
            elif name == "unblocked":
                new_state, item["reason"] = before_block, failure
            elif name == "reopened":
                new_state = "approved" if item["ticket"] or any(s["state"] == "approved" for s in item["spans"]) else "proposed"
                item["shipped"], item["ticket_run"] = None, False
                item["reopened"] = ts if state == "shipped" else item["reopened"]
            item["history"].append({"ts": ts, "event": name, "actor": ev.get("actor"),
                                    "note": data.get("reason") or data.get("path")
                                    or data.get("outcome") or data.get("title") or ""})
            if new_state == "approved" and item["ticket"]:
                new_state = "ticketed"
            if new_state != state:
                if new_state != "blocked":
                    item["auto_blocked"] = False
                if item["spans"]:
                    item["spans"][-1]["end"] = ts
                terminal = new_state in TERMINAL
                item["build_now"] = item["build_now"] and not terminal
                item["spans"].append({"state": new_state, "start": ts,
                                      "end": ts if terminal else None})
                state = new_state
                if state not in ("blocked", "failed", "denied", "superseded"):
                    item["reason"] = None
        if state is None:
            continue
        item["state"] = state
        called = first_name((item["ticket"] or {}).get("path"))
        item["shipped_before"] = called in shipped_with
        last = next((one for one in reversed(item["builds"][merged:]) if one["ticket"] == called), {})
        item["built"] = last["end"] if last.get("outcome") == "ok" else None
        own[item_id] = {"ticket": {called, (item["ticket"] or {}).get("path")}, "began": last.get("start") or "",
                        "built": item["built"] or ""}
        item["opened"] = evs[0].get("ts")
        item["closed"] = item["spans"][-1]["start"] if state in TERMINAL else None
        since = parse_ts(item["spans"][-1]["start"]) or now
        age_h = max(0.0, (now - since).total_seconds() / 3600)
        item["age_in_state_h"] = round(age_h, 1)
        item["waiting_on"] = WAITING_ON.get(state, "nobody")
        approved_at = next((parse_ts(s["start"]) for s in item["spans"]
                            if s["state"] == "approved"), None)
        # Approved before the ledger existed and never linked to a ticket: the
        # queue must not act on these; the owner clears them once.
        item["legacy"] = bool(cut_dt and state == "approved" and approved_at and approved_at < cut_dt)
        item["stuck"] = (state in STUCK_HOURS and age_h > STUCK_HOURS[state]
                         and not item["legacy"])
        items.append(item)
    for item in items:
        path, open_item = (item["ticket"] or {}).get("path"), item["state"] in ("approved", "ticketed")
        if path and not item["built"]:
            # A build counts for every open item that its ticket answers, also for one that was approved after it, but not
            # when the one that had it built was dropped before that, nor when this one has had a later build itself.
            approved = max((h["ts"] or "" for h in item["history"] if h["event"] == "approved"), default="")
            mine = own[item["id"]]
            item["built"] = next((other["built"] for i in items for other in [own[i["id"]]]
                                  if other["ticket"] & mine["ticket"] and other["built"] > mine["began"]
                                  and (i["state"] in BUILDABLE or (i["closed"] or "") >= approved)), None)
            if item["built"] and not any(h["event"] == "build_requested" for h in item["history"]):
                item["build_now"] = False       # "build it at once" came with the approval, and it is built
        item["can_build"] = bool(path) and item["state"] in BUILDABLE and \
            next_move({**item, "build_now": True}, now, cfg=cfg)[0] == "crew"
        if item["legacy"]:
            item["waiting_on"] = "owner"
        elif open_item or item["auto_blocked"]:
            who, why = next_move(item, now, cut_dt, cfg)
            item["to_build"] = bool(path) and not why
            if who == "owner":
                why += " The build you asked for starts after that." if item["build_now"] and why != UNLANDED else ""
                item.update(waiting_on="owner", reason=why, build_now=False)
            elif open_item:
                item["reason"] = why
        else:
            item["build_now"] = False           # the queue acts on it only once the owner has reopened the item
    items.sort(key=lambda i: i.get("opened") or "")
    return {"project": project, "cutover": cutover, "items": items}


# ----------------------------------------------------------------- evidence -
def git(project_dir, *args):
    try:
        out = subprocess.run(["git", "-C", project_dir, *args], capture_output=True,
                             text=True, timeout=30)
        return out.stdout.strip() if out.returncode == 0 else ""
    except Exception:
        return ""


def find_result_file(project_dir):
    """The design result file: the one *-result.json whose proposals carry ids."""
    best = None
    for path in sorted(glob.glob(os.path.join(project_dir, "tmp", "*-result.json"))):
        try:
            with open(path) as f:
                doc = json.load(f)
        except Exception:
            continue
        props = doc.get("proposals") if isinstance(doc, dict) else None
        if isinstance(props, list) and any(
                isinstance(p, dict) and ID_RE.fullmatch(str(p.get("id", ""))) for p in props):
            if best is None or len(props) > len(best[1].get("proposals", [])):
                best = (path, doc)
    return best


def read_decisions(project_dir):
    path = os.path.join(project_dir, "data", "decisions.jsonl")
    out = {}
    if os.path.exists(path):
        with open(path, errors="replace") as f:
            for line in f:
                try:
                    row = json.loads(line)
                except Exception:
                    continue
                if isinstance(row, dict) and row.get("proposal_id"):
                    out.setdefault(row["proposal_id"], row)
    return out


def ticket_meta(path, text):
    name = os.path.basename(path)
    num = re.match(r"(\d+)", name)
    title = next((line.lstrip("# ").strip() for line in text.splitlines()
                  if line.startswith("#")), name)
    found = re.search(r"^\W*Status\W*:\W*?(\**)([A-Za-z].*)", text, re.M)
    status = found and (found[2].replace("**", "", 1) if found[1] else found[2]).strip(" *_")   # **bold** words
    return {"number": int(num.group(1)) if num else None, "title": title[:140],
            "status": status[:119] + "…" if status and len(status) > 120 else status}


def find_ticket(project_dir, item, tickets):
    """The ticket that answers an item, wherever it is now. When several could, the first of these decides: it names the
    item; it can still close it; it is the one that the ledger knows. Of two copies of one ticket the finished one
    counts, of two tickets the open one."""
    known = (item.get("ticket") or {}).get("path")

    def order(ticket):
        knows, finished = bool(known) and same_file(ticket["path"], known), ticket["dir"] == "complete"
        closes = is_news(item, landing(project_dir, ticket["path"])) if finished else ticket["dir"] == "pending"
        return item["id"] in ticket["ids"], closes, knows, finished == knows
    return max((t for t in tickets if item["id"] in t["ids"] or known and same_file(t["path"], known)), key=order, default=None)


def ticket_seen(project_dir, ticket, tickets, known):
    """What a `ticket_seen` row says about an item's ticket. `known` is the one that the ledger has. With `written` this is
    another one: that one is still there, or was gone before. Else it can only be that one under a new name."""
    row = {k: ticket[k] for k in SEEN}
    if not same_file(ticket["path"], known["path"]) and (
            known.get("missing") or any(same_file(t["path"], known["path"]) for t in tickets)):
        row["written"] = landing(project_dir, ticket["path"]).get("landed") or now_iso()
    return row


def is_news(item, done):
    """Whether a finished ticket closes its item. Not when it was finished before the owner reopened the item: that would
    be behind their back. The author's date tells, for it survives a rebase. A move without a commit is new."""
    since, finished = parse_ts(item.get("reopened")), parse_ts(done.get("authored"))
    return not since or not done or bool(finished and finished >= since)


def scan_tickets(project_dir, cfg):
    """Every ticket with the items that it answers: those that it names above its first section or under "Metadata".
    Further down it can mention any item."""
    folders = {**{os.path.join("docs/tickets", sub): sub for sub in TICKET_DIRS}, archive_of(cfg): "complete"}
    tickets = []
    for folder, sub in folders.items():
        for path in sorted(glob.glob(os.path.join(project_dir, folder, "*.md"))):
            try:
                with open(path, errors="replace") as f:
                    text = f.read()
            except OSError:
                continue
            top, *sections = re.split(r"^(?=## )", text, flags=re.M)
            head = top + "".join(part for part in sections if re.match(r"## +metadata *$", part, re.I | re.M))
            tickets.append({"path": os.path.relpath(path, project_dir), "dir": sub, "ids": set(ID_RE.findall(head)),
                            **ticket_meta(path, text)})
    return tickets


def landing(project_dir, path, ref="HEAD"):
    """The commit that put a finished ticket where it is, as evidence, or {} if the commit `ref` does not have it there."""
    if not git(project_dir, "ls-tree", "--name-only", ref, "--", path) and \
            (ref != "HEAD" or git(project_dir, "status", "--porcelain", "--", path)):
        return {}                               # moved in the checkout only; a file that git ignores is there all right
    # Without rename detection a move reads as the add it is.
    sha, authored, landed = (git(project_dir, "log", "-1", "--diff-filter=A", "--format=%H %aI %cI", ref, "--", path)
                             .split() + [None] * 3)[:3]
    return {"path": path, "commit": sha and sha[:9], "authored": authored, "landed": landed and iso(parse_ts(landed))}


def first_commit(project_dir, path):
    """(commit, date) a file first existed, under whatever name, or (None, None)."""
    lines = git(project_dir, "log", "--diff-filter=A", "--follow", "--format=%H %cI", "--", path).splitlines()
    sha, when = lines[-1].split() if lines else (None, None)
    return sha and sha[:9], when and iso(parse_ts(when))


def tokens(text):
    out = set()
    for word in re.findall(r"[a-z0-9]{3,}", text.lower().replace("_", " ")):
        if word in STOP:
            continue
        word = word[:-1] if word.endswith("s") and len(word) > 4 else word
        out.add(word[:5])
    return out


def title_matches(title, tickets):
    """Tickets whose wording matches, best first (migration only)."""
    want = tokens(title)
    ranked = []
    for ticket in tickets:
        have = tokens(ticket["title"] + " " + os.path.basename(ticket["path"]))
        have = {t for t in have if not t.isdigit()}
        shared = want & have
        if len(shared) < 2:
            continue
        score = len(shared) / max(1, min(len(want), len(have)))
        if score >= 0.5:
            ranked.append((score, len(shared), ticket))
    ranked.sort(key=lambda r: (-r[0], -r[1]))
    return [r[2] for r in ranked[:5]]


def opened_dates(events_dir):
    """proposal id -> ts of its design.proposal.opened event, where the hub kept one."""
    out = {}
    if not events_dir or not os.path.isdir(events_dir):
        return out
    for path in sorted(glob.glob(os.path.join(events_dir, "*.jsonl"))):
        try:
            with open(path) as f:
                for line in f:
                    if "design.proposal.opened" not in line:
                        continue
                    try:
                        row = json.loads(line)
                    except Exception:
                        continue
                    if row.get("proposal_id") and row.get("ts"):
                        out.setdefault(row["proposal_id"], row["ts"])
        except Exception:
            continue
    return out


def sync(project_dir, match_titles=False, events_dir=None, init=False, now=None, dry=False, cfg=None):
    """Append whatever the evidence on disk proves that the ledger lacks."""
    project = os.path.basename(os.path.abspath(project_dir))
    cfg = load_config(project_dir) if cfg is None else cfg
    events = load_events(project_dir)
    seen = {}
    for ev in events:
        seen.setdefault(ev["id"], set()).add(ev["event"])
    state = {i["id"]: i for i in reduce_events(events, project, now)["items"]}
    new = []

    def add(item_id, event, actor, data, ts):
        new.append(make_event(item_id, event, actor, data, ts))
        seen.setdefault(item_id, set()).add(event)

    found = find_result_file(project_dir)
    proposals = found[1].get("proposals", []) if found else []
    file_ts = (found[1].get("ts") if found else None) or now_iso()
    decisions = read_decisions(project_dir)
    opened = opened_dates(events_dir) if (init or events_dir) else {}
    tickets = scan_tickets(project_dir, cfg)
    trunk = trunk_of(project_dir, cfg)
    on_trunk = not trunk or git(project_dir, "branch", "--show-current") == trunk

    for prop in proposals:
        if not isinstance(prop, dict):
            continue
        pid = str(prop.get("id", ""))
        if not ID_RE.fullmatch(pid):
            continue
        decision = decisions.get(pid)
        if "proposed" not in seen.get(pid, ()):
            ts = prop.get("created_at") or opened.get(pid)
            approx = False
            if not ts:
                # Rows written before created_at existed: the verdict is the
                # only dated fact, so the proposal is dated just before it.
                approx = True
                ts = (decision or {}).get("ts") or file_ts
            ts_dt = parse_ts(ts) or datetime.now(timezone.utc)
            if decision and parse_ts(decision.get("ts")) and ts_dt >= parse_ts(decision["ts"]):
                ts_dt = parse_ts(decision["ts"]) - timedelta(minutes=1)
                approx = True
            key = prop.get("dedup_key") or None
            add(pid, "proposed", "medic" if prop.get("type") == "incident-repair" else "design", {
                "title": str(prop.get("title", ""))[:240], "type": prop.get("type", "proposal"),
                "severity": prop.get("severity", "med"), "key": key,
                "source": "on-call" if prop.get("type") == "incident-repair" else "design",
                "rationale": str(prop.get("rationale", ""))[:600],
                **({"approx_ts": True} if approx else {})}, iso(ts_dt))
        have = seen.get(pid, set())
        if decision and not ({"approved", "denied"} & have):
            verdict = "approved" if decision.get("decision") == "approve" else "denied"
            data = {"reason": decision.get("reason") or ""}
            if decision.get("build") == "now":
                data["build"] = "now"
            add(pid, verdict, "owner", data, decision.get("ts") or now_iso())
        have = seen.get(pid, set())
        closed = prop.get("status") in ("resolved", "duplicate")
        if closed and not decision and not ({"superseded", "denied", "approved"} & have):
            add(pid, "superseded", "medic", {"reason": prop.get("status")}, file_ts)

    # Tickets: one that names the item proves `ticketed`; one that landed in complete/ on the trunk proves `shipped`.
    for pid in list(seen):
        if pid == META_ID:
            continue
        have = seen[pid]
        if "approved" not in have:
            continue
        cur = state.get(pid, {"id": pid})
        if cur.get("state") in ("shipped", "superseded"):
            continue
        ticket, how = find_ticket(project_dir, cur, tickets), "id"
        if not ticket and match_titles and "ticketed" not in have:
            title = next((str(p.get("title", "")) for p in proposals if p.get("id") == pid), "")
            approved_dt = parse_ts(next((e["ts"] for e in events + new
                                         if e["id"] == pid and e["event"] == "approved"), None))
            for guess in title_matches(title, tickets):
                born = parse_ts(first_commit(project_dir, guess["path"])[1])
                # Only a ticket written in the weeks after the approval can be its result.
                early = timedelta(days=-30 if guess["ids"] else -1)
                if approved_dt and born and early <= born - approved_dt <= timedelta(days=45):
                    if guess["ids"]:
                        # The ticket answers another approval of the same idea.
                        add(pid, "superseded", "sync", {
                            "reason": "covered by ticket %s" % (guess["number"] or guess["path"]),
                            "covered_by": sorted(guess["ids"])[0]}, iso(max(born, approved_dt)))
                    else:
                        ticket, how = guess, "title"
                    break
        if ticket and "ticketed" not in have:
            sha, ts = first_commit(project_dir, ticket["path"])
            approved_ts = next((e["ts"] for e in events + new
                                if e["id"] == pid and e["event"] == "approved"), None)
            if not ts or cur.get("state") == "failed":      # it turned up after the ticket run
                ts = now_iso()
            elif approved_ts and ts < approved_ts:
                ts = approved_ts
            add(pid, "ticketed", "ticket-writer", {**{k: ticket[k] for k in SEEN}, "match": how, "commit": sha}, ts)
        known = cur.get("ticket")
        done = landing(project_dir, ticket["path"]) if ticket and ticket["dir"] == "complete" and on_trunk else None
        if done and is_news(cur, done):
            prior = max((e.get("ts") or "" for e in events + new if e["id"] == pid), default="")
            when = max(done["landed"] or now_iso(), prior)
            if known and not same_file(ticket["path"], known["path"]):      # then the ledger has to know which one that is
                add(pid, "ticket_seen", "sync", ticket_seen(project_dir, ticket, tickets, known), when)
            add(pid, "shipped", "sync", done, when)
        elif ticket and ticket["dir"] in ("freezer", "archive") and "superseded" not in have and re.match(
                r"[a-z -]*(abandon|supersed|won.?t|closed|obsolete)", ticket["status"] or "", re.I):
            add(pid, "superseded", "sync",
                {"reason": "ticket %s" % (ticket["status"] or "closed").lower()}, now_iso())
        elif known:
            row = ticket_seen(project_dir, ticket, tickets, known) if ticket else \
                {**{k: known.get(k) for k in SEEN}, "status": None, "missing": True}
            if any(known.get(k) != row[k] for k in SEEN) or bool(known.get("missing")) != (not ticket):
                add(pid, "ticket_seen", "sync", row, now_iso())

    if init and not any(e["id"] == META_ID for e in events):
        new.append(make_event(META_ID, "ledger_init", "sync", {"rows": len(proposals)}))
    if not dry:
        append_events(project_dir, new)
    return new


# -------------------------------------------------------------------- CLI ---
def write_atomic(path, payload):
    os.makedirs(os.path.dirname(os.path.abspath(path)), exist_ok=True)
    fd, tmp = tempfile.mkstemp(dir=os.path.dirname(os.path.abspath(path)), suffix=".tmp")
    with os.fdopen(fd, "w") as f:
        json.dump(payload, f, separators=(",", ":"))
    os.chmod(tmp, 0o644)
    os.replace(tmp, path)


def repo_url(project_dir):
    """The project's web URL, from its origin remote (None when it has none)."""
    remote = git(project_dir, "remote", "get-url", "origin")
    m = re.match(r"(?:git@|https://)([^:/]+)[:/](.+?)(?:\.git)?$", remote)
    return "https://%s/%s" % (m.group(1), m.group(2)) if m else None


def fleet(root, out=None):
    root = os.path.expanduser(root)
    projects = []
    for name in sorted(os.listdir(root)):
        pdir = os.path.join(root, name)
        if os.path.isfile(ledger_path(pdir)):
            projects.append(reduce_project(pdir))
    payload = {"generated": now_iso(),
               "projects": [{"name": p["project"], "cutover": p["cutover"],
                             "count": len(p["items"]),
                             "url": repo_url(os.path.join(root, p["project"]))}
                            for p in projects],
               "items": [i for p in projects for i in p["items"]]}
    if out:
        write_atomic(out, payload)
    return payload


# ---------------------------------------------------------- owner actions ---
# The validated writers. The dashboard and the command line both go through
# these, so the rules live in one place.
PROJECT_RE = re.compile(r"[A-Za-z0-9_.-]+")
BUILDABLE = ("ticketed", "failed", "blocked")
NOT_DROPPABLE = ("shipped", "denied", "superseded", "building")
REOPENABLE = ("shipped", "superseded", "failed", "blocked")


class ActionError(Exception):
    """An owner action that cannot be applied. `status` is the HTTP-style class:
    400 = malformed request, 404 = no such item, 409 = wrong state for it."""

    def __init__(self, message, status=400):
        super().__init__(message)
        self.status = status


def _targets(root, ids):
    ids = list(ids or [])
    if not ids or len(ids) > 200 or any(not ID_RE.fullmatch(str(i)) for i in ids) or len(set(ids)) != len(ids):
        raise ActionError("Unknown item.", 400)
    by_id = {i["id"]: i for i in fleet(root)["items"]}
    missing = [i for i in ids if i not in by_id]
    if missing:
        raise ActionError("No such item: %s. The board may have changed; reload." % missing[0], 404)
    items = [by_id[i] for i in ids]
    for item in items:
        if not PROJECT_RE.fullmatch(str(item.get("project", ""))):
            raise ActionError("Unknown project.", 400)
    return items


def act(root, action, ids):
    """Apply build_now / drop / reopen to exactly the named items, or to none."""
    root = os.path.expanduser(root)
    if action not in ("build_now", "drop", "reopen"):
        raise ActionError("Unknown action.", 400)
    items = _targets(root, ids)
    if action == "build_now" and len(items) > 1:
        raise ActionError("Builds are requested one at a time.", 400)
    for item in items:  # check every item before changing any
        state = item.get("state")
        if action == "build_now":
            if not (item.get("ticket") or {}).get("path"):
                raise ActionError("This item has no ticket to build yet.", 409)
            if state not in BUILDABLE:
                raise ActionError("A %s item cannot be built." % state, 409)
            pdir = os.path.join(root, item["project"])
            cfg = load_config(pdir)
            tickets = scan_tickets(pdir, cfg)                       # as they are now, not as of the last pass
            ticket = find_ticket(pdir, item, tickets) or {**item["ticket"], "missing": True}
            who, why = next_move({**item, "ticket": ticket, "build_now": True}, datetime.now(timezone.utc), cfg=cfg)
            if who == "owner":
                raise ActionError(why, 409)
        elif action == "drop" and state in NOT_DROPPABLE:
            raise ActionError("A %s item cannot be dropped." % state, 409)
        elif action == "reopen" and state not in REOPENABLE:
            raise ActionError("A %s item cannot be reopened." % state, 409)
    for item in items:
        pdir = os.path.join(root, item["project"])
        if action == "build_now":
            rows = []
            if item["state"] in ("failed", "blocked"):
                rows.append(make_event(item["id"], "reopened", "owner", {"reason": "owner asked for a build"}))
            if any(ticket[k] != item["ticket"].get(k) for k in SEEN):
                rows.append(make_event(item["id"], "ticket_seen", "sync", ticket_seen(pdir, ticket, tickets, item["ticket"])))
            rows.append(make_event(item["id"], "build_requested", "owner", {}))
        elif action == "drop":
            rows = [make_event(item["id"], "superseded", "owner", {"reason": "dropped by owner"})]
        else:
            rows = [make_event(item["id"], "reopened", "owner", {"reason": "reopened by owner"})]
        append_events(pdir, rows)
    if action == "reopen":      # the board says at once what an item waits for, so somebody has to look at its ticket
        for project in {item["project"] for item in items}:
            try:
                sync(os.path.join(root, project))
            except Exception as err:                    # reopened it is all the same, and the next pass looks again
                print("%s: %r" % (project, err), file=sys.stderr)
    return len(items)


LINEAGE = {"decision_class": ("consequential",), "decided_by": ("human",),
           "default_withheld": (True, False)}


def _write_decision(pdir, row):
    path = os.path.join(pdir, "data", "decisions.jsonl")
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "a") as f:
        fcntl.flock(f, fcntl.LOCK_EX)
        f.write(json.dumps(row, separators=(",", ":")) + "\n")
        f.flush()
        fcntl.flock(f, fcntl.LOCK_UN)


def decide(root, item_id, decision, build_now=False, reason="", project=None, lineage=None, ts=None):
    """Record the owner's approve / deny on a proposed item: the decision line
    the crews read, and the ledger event, so the item shows its new state at
    once whether or not the proposal is still in the design result file.

    `project` names the checkout directory. It is needed only for a project
    that keeps no work-item ledger: there the decision line is all there is to
    write. `lineage` carries the optional outcome-lineage fields."""
    root = os.path.expanduser(root)
    if decision not in ("approve", "deny"):
        raise ActionError("Decision must be approve or deny.", 400)
    if build_now and decision != "approve":
        raise ActionError("Only an approval can ask for a build.", 400)
    lineage = dict(lineage or {})
    if any(k not in LINEAGE or v not in LINEAGE[k] or isinstance(v, bool) != (k == "default_withheld")
           for k, v in lineage.items()):
        raise ActionError("Unknown lineage field.", 400)
    if project is not None and not PROJECT_RE.fullmatch(str(project)):
        raise ActionError("Unknown project.", 400)
    if ts is not None and parse_ts(ts) is None:
        raise ActionError("Unreadable time.", 400)
    row = {"proposal_id": item_id, "decision": decision, "ts": ts or now_iso(),
           "reason": " ".join(str(reason or "").split())[:300], **lineage}
    if build_now:
        row["build"] = "now"
    try:
        item = _targets(root, [item_id])[0]
    except ActionError as err:
        if err.status != 404:
            raise
        # A proposal filed since the last queue pass is not in the ledger yet.
        named = os.path.join(root, project) if project else None
        if named and not os.path.isdir(named):
            raise ActionError("Unknown project.", 400)
        if named and not os.path.isfile(ledger_path(named)):
            if item_id in read_decisions(named):
                raise ActionError("This item is already decided.", 409)
            _write_decision(named, row)
            return row
        for name in ([project] if project else sorted(os.listdir(root))):
            if os.path.isfile(ledger_path(os.path.join(root, name))):
                sync(os.path.join(root, name))
        item = _targets(root, [item_id])[0]
    if project is not None and item["project"] != project:
        raise ActionError("That item belongs to another project.", 400)
    if item.get("state") != "proposed":
        raise ActionError("This item is already %s; only a proposed item can be decided." % item.get("state"), 409)
    pdir = os.path.join(root, item["project"])
    _write_decision(pdir, row)
    data = {"reason": row["reason"]}
    if build_now:
        data["build"] = "now"
    append_events(pdir, [make_event(item_id, "approved" if decision == "approve" else "denied",
                                    "owner", data, row["ts"])])
    return row


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    sub = parser.add_subparsers(dest="cmd", required=True)
    p = sub.add_parser("append")
    p.add_argument("--project", required=True)
    p.add_argument("--id", required=True)
    p.add_argument("--event", required=True)
    p.add_argument("--actor", default="system")
    p.add_argument("--data", default="{}")
    p.add_argument("--ts")
    p = sub.add_parser("sync")
    p.add_argument("--project", required=True)
    p.add_argument("--match-titles", action="store_true")
    p.add_argument("--events-dir", default=os.environ.get("QUARTET_EVENTS_DIR"))
    p.add_argument("--init", action="store_true")
    p.add_argument("--dry-run", action="store_true")
    p = sub.add_parser("reduce")
    p.add_argument("--project", required=True)
    p = sub.add_parser("fleet")
    p.add_argument("--root", required=True)
    p.add_argument("--out")
    p = sub.add_parser("act", help="owner action on work items: build_now, drop or reopen")
    p.add_argument("--root", required=True)
    p.add_argument("--action", required=True)
    p.add_argument("--id", action="append", required=True)
    p = sub.add_parser("decide", help="owner decision on a proposed item")
    p.add_argument("--root", required=True)
    p.add_argument("--id", required=True)
    p.add_argument("--decision", required=True)
    p.add_argument("--build-now", action="store_true")
    p.add_argument("--reason", default="")
    p.add_argument("--project", help="checkout directory name; needed only for a project with no ledger")
    p.add_argument("--lineage", default="{}", help="JSON object of outcome-lineage fields")
    p.add_argument("--decided-at", help="ISO time of the decision; default now")
    args = parser.parse_args(argv)

    if args.cmd in ("act", "decide"):
        try:
            if args.cmd == "act":
                print(json.dumps({"ok": True, "done": act(args.root, args.action, args.id)}))
            else:
                try:
                    lineage = json.loads(args.lineage)
                    assert isinstance(lineage, dict)
                except Exception:
                    raise ActionError("--lineage must be a JSON object", 400)
                print(json.dumps({"ok": True, "decision": decide(
                    args.root, args.id, args.decision, args.build_now, args.reason,
                    args.project, lineage, args.decided_at)}))
        except ActionError as err:
            print(str(err), file=sys.stderr)
            return 2
        return 0

    if args.cmd == "append":
        try:
            data = json.loads(args.data)
            assert isinstance(data, dict)
        except Exception:
            print("--data must be a JSON object", file=sys.stderr)
            return 2
        if args.id != META_ID and not ID_RE.fullmatch(args.id):
            print("--id must be a proposal id", file=sys.stderr)
            return 2
        append_events(args.project, [make_event(args.id, args.event, args.actor, data, args.ts)])
        return 0
    if args.cmd == "sync":
        new = sync(args.project, args.match_titles, args.events_dir if args.init else None,
                   args.init, dry=args.dry_run)
        if args.dry_run:
            for ev in new:
                print(json.dumps(ev))
            return 0
        print(json.dumps({"appended": len(new),
                          "events": sorted({e["event"] for e in new})}))
        return 0
    if args.cmd == "reduce":
        print(json.dumps(reduce_project(args.project), indent=1))
        return 0
    if args.cmd == "fleet":
        payload = fleet(args.root, args.out)
        if not args.out:
            print(json.dumps(payload))
        else:
            print(json.dumps({"items": len(payload["items"]),
                              "projects": len(payload["projects"])}))
        return 0
    return 2


if __name__ == "__main__":
    sys.exit(main())
