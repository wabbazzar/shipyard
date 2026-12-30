#!/usr/bin/env python3
"""work-items.py — one tracked lifecycle per proposal, from proposed to shipped.

The ledger is <project>/data/work-items.jsonl: append-only, one JSON line per
state change, keyed by the proposal id. Nothing is edited in place, so the
history is the timeline and two writers cannot corrupt each other.

    {"ts": ISO-8601 UTC, "id": "mentat:<project>:<8hex>", "event": <event>,
     "actor": <who>, "data": {...evidence...}}

Events and the state each one leaves the item in:

    proposed        -> proposed      seen_again     (no state change)
    approved        -> approved      denied         -> denied
    superseded      -> superseded    ticketed       -> ticketed
    queued          -> queued        build_started  -> building
    build_finished  -> ticketed (ok, until the ticket is seen in complete/)
                       or failed
    shipped         -> shipped       failed         -> failed
    blocked         -> blocked       reopened       -> approved | ticketed
    build_requested (no state change; the owner asked for this one now)

`sync` is the reconciler: it derives proposed / approved / denied /
superseded / ticketed / shipped from evidence already on disk (the design
result file, data/decisions.jsonl, tickets that cite the id) and appends only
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
IN_FLIGHT = {"approved", "ticketed", "queued", "building", "blocked", "failed"}
# Hours an item may sit in a state before the board flags it.
STUCK_HOURS = {"proposed": 72, "approved": 24, "ticketed": 48, "queued": 48,
               "building": 3, "blocked": 24, "failed": 24}
WAITING_ON = {"proposed": "owner", "blocked": "owner", "failed": "owner",
              "approved": "crew", "ticketed": "crew", "queued": "crew",
              "building": "crew"}
STALE_READY_DAYS = 14
TICKET_DIRS = ("pending", "complete", "freezer", "archive")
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
    path = ledger_path(project_dir)
    events = []
    if not os.path.exists(path):
        return events
    with open(path) as f:
        for line in f:
            line = line.strip()
            if not line:
                continue
            try:
                row = json.loads(line)
            except Exception:
                continue
            if isinstance(row, dict) and row.get("id") and row.get("event"):
                events.append(row)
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


# ---------------------------------------------------------------- reducer ---
def waits_for_owner(item, cutover):
    """Why the build queue leaves this ticket alone until the owner does something, or ""."""
    ticket = item["ticket"] or {}
    status = ticket.get("status") or "none"
    if "/pending/" not in "/" + (ticket.get("path") or ""):
        return "Only a ticket in pending/ gets built."
    if not status.lower().startswith("ready"):
        return "Only a Ready ticket gets built. The status of this one: %s" % status
    # A Ready ticket from long before the queue existed may be out of date.
    written = next((parse_ts(s["start"]) for s in item["spans"] if s["state"] == "ticketed"), None)
    if cutover and written and written < cutover - timedelta(days=STALE_READY_DAYS) and not item["build_now"]:
        return 'This ticket is much older than the build queue. "Build now" builds it anyway.'
    return ""


def reduce_events(events, project, now=None):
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

    items = []
    for item_id, evs in by_id.items():
        evs.sort(key=lambda e: (e.get("ts") or "", 0))
        item = {"id": item_id, "project": project, "title": item_id, "type": "proposal",
                "severity": "med", "source": "design", "key": None, "state": None,
                "occurrences": 1, "last_seen": None, "ticket": None, "spans": [],
                "builds": [], "shipped": None, "reason": None, "build_now": False,
                "auto_blocked": False, "history": []}
        state = None
        before_block = "approved"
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
            elif name == "ticketed":
                new_state = "ticketed"
                item["ticket"] = {k: data.get(k) for k in
                                  ("path", "number", "title", "status", "match", "commit")}
            elif name == "ticket_seen":
                if item["ticket"]:
                    item["ticket"].update({k: data[k] for k in ("path", "status") if k in data})
            elif name == "queued":
                new_state = "queued"
                item["reason"] = data.get("reason") or None
            elif name == "build_requested":
                item["build_now"] = True
            elif name == "build_started":
                new_state = "building"
                item["builds"].append({"run": data.get("run"), "start": ts, "end": None,
                                       "outcome": None, "tokens": None,
                                       "trigger": data.get("trigger")})
            elif name == "build_finished":
                if item["builds"]:
                    item["builds"][-1].update(end=ts, outcome=data.get("outcome"),
                                              tokens=data.get("tokens"))
                if data.get("outcome") == "ok":
                    new_state = "ticketed"
                else:
                    new_state, item["reason"] = "failed", data.get("reason") or "build failed"
                item["build_now"] = False
            elif name == "shipped":
                new_state = "shipped"
                item["shipped"] = {"ts": ts, "commit": data.get("commit"), "pr": data.get("pr"),
                                   "path": data.get("path")}
                if item["ticket"] and data.get("path"):
                    item["ticket"]["path"] = data["path"]
            elif name == "failed":
                new_state = "failed"
                item["reason"] = data.get("reason") or data.get("step") or "failed"
            elif name == "blocked":
                if state != "blocked":
                    before_block = state or "approved"
                new_state, item["reason"] = "blocked", data.get("reason") or None
                item["auto_blocked"] = bool(data.get("auto"))
            elif name == "unblocked":
                new_state = before_block
            elif name == "reopened":
                new_state = "ticketed" if item["ticket"] else "approved"
                item["shipped"] = None
            item["history"].append({"ts": ts, "event": name, "actor": ev.get("actor"),
                                    "note": data.get("reason") or data.get("path")
                                    or data.get("outcome") or data.get("title") or ""})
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
                if state not in ("blocked", "failed", "denied", "superseded", "queued"):
                    item["reason"] = None
        if state is None:
            continue
        item["state"] = state
        item["opened"] = evs[0].get("ts")
        item["closed"] = item["spans"][-1]["start"] if state in TERMINAL else None
        since = parse_ts(item["spans"][-1]["start"]) or now
        age_h = max(0.0, (now - since).total_seconds() / 3600)
        item["age_in_state_h"] = round(age_h, 1)
        item["waiting_on"] = WAITING_ON.get(state, "nobody")
        # A build that ended well has a change to merge: only a new request concerns its ticket.
        built = item["builds"] and item["builds"][-1]["outcome"] == "ok"
        why = waits_for_owner(item, cut_dt) if state in ("ticketed", "queued") and (item["build_now"] or not built) else ""
        if why:
            item.update(waiting_on="owner", reason=why, build_now=False)
        approved_at = next((parse_ts(s["start"]) for s in item["spans"]
                            if s["state"] == "approved"), None)
        # Approved before the ledger existed and never linked to a ticket: the
        # queue must not act on these; the owner clears them once.
        item["legacy"] = bool(cut_dt and state == "approved" and approved_at
                              and approved_at < cut_dt)
        item["stuck"] = (state in STUCK_HOURS and age_h > STUCK_HOURS[state]
                         and not item["legacy"])
        if item["legacy"]:
            item["waiting_on"] = "owner"
        items.append(item)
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
        with open(path) as f:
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
    status = re.search(r"^\W*Status\W*:\W*([A-Za-z][A-Za-z -]*)", text, re.M)
    return {"number": int(num.group(1)) if num else None, "title": title[:140],
            "status": status.group(1).strip() if status else None}


def scan_tickets(project_dir, tickets_rel="docs/tickets"):
    tickets = []
    for sub in TICKET_DIRS:
        for path in sorted(glob.glob(os.path.join(project_dir, tickets_rel, sub, "*.md"))):
            try:
                with open(path) as f:
                    text = f.read()
            except Exception:
                continue
            rel = os.path.relpath(path, project_dir)
            meta = ticket_meta(path, text)
            tickets.append({"path": rel, "dir": sub, "ids": set(ID_RE.findall(text)), **meta})
    return tickets


def file_dates(project_dir, rel):
    """((commit, date) the file landed at this path, (commit, date) it first existed)."""
    def parse(out, pick):
        lines = [l for l in out.splitlines() if l.strip()]
        if not lines:
            return None
        sha, when = lines[pick].split()[:2]
        return sha[:9], iso(parse_ts(when))
    # Without --follow a rename into this directory reads as the add it is here.
    landed = parse(git(project_dir, "log", "--diff-filter=A", "--format=%H %cI", "--", rel), 0)
    first = parse(git(project_dir, "log", "--diff-filter=A", "--follow", "--format=%H %cI",
                      "--", rel), -1)
    return landed or first, first or landed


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


def sync(project_dir, match_titles=False, events_dir=None, init=False, now=None, dry=False):
    """Append whatever the evidence on disk proves that the ledger lacks."""
    project = os.path.basename(os.path.abspath(project_dir))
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
    tickets = scan_tickets(project_dir)
    by_id = {}
    for ticket in tickets:
        for cited in ticket["ids"]:
            by_id.setdefault(cited, []).append(ticket)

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

    # Tickets: a cited id proves `ticketed`; a ticket in complete/ proves `shipped`.
    for pid in list(seen):
        if pid == META_ID:
            continue
        have = seen[pid]
        if "approved" not in have:
            continue
        cur = state.get(pid, {})
        cited = by_id.get(pid, [])
        ticket, how = (cited[0], "id") if cited else (None, None)
        if not ticket and match_titles and "ticketed" not in have:
            title = next((str(p.get("title", "")) for p in proposals if p.get("id") == pid), "")
            approved_dt = parse_ts(next((e["ts"] for e in events + new
                                         if e["id"] == pid and e["event"] == "approved"), None))
            for guess in title_matches(title, tickets):
                born = parse_ts((file_dates(project_dir, guess["path"])[1] or (None, None))[1])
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
        if not ticket or "superseded" in seen[pid]:
            continue
        added, first = file_dates(project_dir, ticket["path"])
        if "ticketed" not in have:
            approved_ts = next((e["ts"] for e in events + new
                                if e["id"] == pid and e["event"] == "approved"), None)
            ts = (first or (None, None))[1] or now_iso()
            if approved_ts and ts < approved_ts:
                ts = approved_ts
            add(pid, "ticketed", "ticket-writer", {
                "path": ticket["path"], "number": ticket["number"], "title": ticket["title"],
                "status": ticket["status"], "match": how,
                "commit": (first or (None, None))[0]}, ts)
            have = seen[pid]
        elif cur.get("ticket") and (cur["ticket"].get("path") != ticket["path"]
                                    or cur["ticket"].get("status") != ticket["status"]) \
                and ticket["dir"] != "complete" and cur.get("state") != "shipped":  # merged, but not pulled here
            add(pid, "ticket_seen", "sync", {"path": ticket["path"], "status": ticket["status"]},
                now_iso())
        if ticket["dir"] == "complete" and "shipped" not in have:
            ts = (added or (None, None))[1] or now_iso()
            prior = max((e["ts"] for e in events + new if e["id"] == pid), default=ts)
            add(pid, "shipped", "sync", {"path": ticket["path"],
                                         "commit": (added or (None, None))[0]}, max(ts, prior))
        elif ticket["dir"] in ("freezer", "archive") and "superseded" not in have and re.search(
                r"abandon|supersed|won.?t|closed|obsolete", ticket["status"] or "", re.I):
            add(pid, "superseded", "sync",
                {"reason": "ticket %s" % (ticket["status"] or "closed").lower()}, now_iso())
        elif ticket["dir"] == "freezer" and cur.get("state") not in ("blocked", "shipped") \
                and "blocked" not in have:
            add(pid, "blocked", "sync", {"reason": "ticket is in freezer/"}, now_iso())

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
            projects.append(reduce_events(load_events(pdir), name))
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
BUILDABLE = ("ticketed", "queued", "failed", "blocked")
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
    if action == "build_now":
        if len(items) > 1:
            raise ActionError("Builds are requested one at a time.", 400)
        sync(os.path.join(root, items[0]["project"]))   # the ticket may have changed since the last pass
        items = _targets(root, ids)
    for item in items:  # check every item before changing any
        state = item.get("state")
        if action == "build_now":
            if not (item.get("ticket") or {}).get("path"):
                raise ActionError("This item has no ticket to build yet.", 409)
            if state not in BUILDABLE:
                raise ActionError("A %s item cannot be built." % state, 409)
            why = waits_for_owner({**item, "build_now": True}, None)
            if why:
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
            rows.append(make_event(item["id"], "build_requested", "owner", {}))
        elif action == "drop":
            rows = [make_event(item["id"], "superseded", "owner", {"reason": "dropped by owner"})]
        else:
            rows = [make_event(item["id"], "reopened", "owner", {"reason": "reopened by owner"})]
        append_events(pdir, rows)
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
        project = os.path.basename(os.path.abspath(args.project))
        print(json.dumps(reduce_events(load_events(args.project), project), indent=1))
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
