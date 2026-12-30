#!/usr/bin/env python3
"""Random lives of the work queue, with rules that hold in every one of them.

lives.py CHECKOUT FOLDER LIVES [FIRST SEED]

A life has a project with a real checkout and a real remote, and three items: one ticket answers the first and maybe the
second, and the queue has one written for the third, or has it added to a ticket that is there. An item can get a second
ticket, or be named by one that is finished already, or have shipped with that long ago. Every ticket mentions all three
further down. The owner approves, presses the buttons, closes or holds an item by hand, edits and moves tickets, merges,
pulls, lands, works on a branch and is away for days, also while the queue waits for a build, a ticket or an answer.
Somebody else finishes a ticket. The remote disappears and comes back. Ticket runs and builds end well, half done, badly,
or are killed together with the queue. At the end nobody does anything any more. Only the runner and the ticket writer
are replaced: the ledger, the queue and git are the real ones. It prints the life that broke a rule.
"""
import contextlib
import gc
import importlib.util
import io
import json
import os
import random
import re
import shutil
import subprocess
import sys
from datetime import datetime, timedelta, timezone
from pathlib import Path
from types import SimpleNamespace

checkout, box = os.path.abspath(sys.argv[1]), Path(sys.argv[2]).resolve()
lives, first = int(sys.argv[3]), int(sys.argv[4]) if len(sys.argv) > 4 else 1
os.environ.update(GIT_CONFIG_GLOBAL=os.devnull, XDG_RUNTIME_DIR=str(box), **{
    f"GIT_{who}_{what}": value for who in ("AUTHOR", "COMMITTER") for what, value in
    (("NAME", "t"), ("EMAIL", "t@example.invalid"))})
spec = importlib.util.spec_from_file_location("work_queue", f"{checkout}/agents/build/work-queue.py")
queue = importlib.util.module_from_spec(spec)
spec.loader.exec_module(queue)
items, run = queue.wi, subprocess.run

A, B, C = IDS = [f"mentat:proj:{letter * 8}" for letter in "abc"]
OLD = "003_old.md"              # was finished before anything else
OPEN = ("approved", "ticketed", "blocked", "failed")


class Broken(Exception):
    pass


class Killed(BaseException):
    pass


class Clock(datetime):
    """The time in a life. Every look at it takes a second."""
    at = noon = datetime(2026, 1, 1, 12, tzinfo=timezone.utc)

    @classmethod
    def now(cls, tz=None):
        cls.at += timedelta(seconds=1)
        return cls.at if tz else cls.at.replace(tzinfo=None)


items.datetime = queue.datetime = Clock


def git(repo, *args, check=True):
    os.environ["GIT_AUTHOR_DATE"] = os.environ["GIT_COMMITTER_DATE"] = Clock.now(timezone.utc).isoformat()
    done = run(["git", "-C", str(repo), *args], capture_output=True, text=True)
    if done.returncode and check:
        raise RuntimeError(f"git {args}: {done.stderr}")
    return done.stdout.strip() if not done.returncode else ""


class Life:
    def __init__(self, seed):
        self.dice, self.story, self.seed, Clock.at = random.Random(seed), [], seed, Clock.noon
        self.root, self.p, self.hub = box / "projects", box / "projects/proj", box / "hub"
        self.origin, self.reachable = box / "origin.git", True
        self.level = self.dice.choice([None, None, 4, 5])
        self.ticket_mode, self.paused, self.busy, self.branch = True, False, False, "main"
        self.nightly = self.dice.random() < 0.15
        self.complete = self.dice.choice(["docs/tickets/complete"] * 3 + ["docs/done"])
        # The tickets of an item, the newest last. They name it, but the ledger can also know one by its title only.
        self.tickets = {A: ["007_bug_a.md"], B: [self.dice.choice(["007_bug_a.md", "008_bug_b.md"])], C: []}
        self.named = set(IDS) if self.dice.random() < 0.7 else {A, C}
        for item in sorted(self.named):
            if self.dice.random() < 0.15:
                self.tickets[item].insert(0, OLD)
        self.open_prs, self.built, self.read, self.alone, self.seen = {}, 0, 0, False, {}
        # Every time that a ticket is finished it gets a number. It closes an item if that was committed after the owner
        # reopened the item, and if the branch of the checkout has not taken it back since.
        self.number, self.moved, self.finished_at, self.closed_with = 0, {}, {}, {}
        self.had, self.taken_back, self.lost = {"main": {}}, {"main": set()}, set()
        for folder in ("data", "tmp"):
            (self.p / folder).mkdir(parents=True)
        run(["git", "init", "-q", "--bare", "-b", "main", self.origin], check=True)
        run(["git", "init", "-q", "-b", "main", self.p], check=True)
        (self.p / ".gitignore").write_text("data/\ntmp/\n")
        for name in self.names():
            self.put(self.p, name, *(("complete", "Done") if name == OLD else ("pending", self.dice.choice(["Ready", "Ready", "Draft", None]))))
        self.commit(self.p)
        git(self.p, "remote", "add", "origin", str(self.origin))
        git(self.p, "push", "-qu", "origin", "main")
        run(["git", "clone", "-q", self.origin, self.hub], check=True)
        (self.p / "tmp/proj-mentat-result.json").write_text(json.dumps({"proposals": [
            {"id": i, "type": "bug", "title": "It breaks", "severity": "high", "status": "open"} for i in IDS]}))
        for item in IDS:
            if OLD in self.tickets[item] and self.dice.random() < 0.5:
                self.by_hand(item, "proposed", {}, "2025-07-01T10:00:00Z")
                self.by_hand(item, "approved", {}, "2025-07-01T11:00:00Z")
                self.by_hand(item, "ticketed", {"path": f"{self.complete}/{OLD}"}, "2025-07-01T12:00:00Z")
                self.by_hand(item, "shipped", {"path": f"{self.complete}/{OLD}"}, "2025-07-02T10:00:00Z")
        items.sync(str(self.p), init=True, cfg=self.config())

    # --- tickets, in the checkout and on the remote trunk ---

    def names(self):
        return sorted({name for names in self.tickets.values() for name in names})

    def naming(self, item):
        """The tickets in the checkout that name an item."""
        return [path.name for path in self.p.glob("docs/**/*.md") if f"- **Item**: `{item}`" in path.read_text()]

    def place(self, folder):
        return self.complete if folder == "complete" else f"docs/tickets/{folder}"

    def put(self, repo, name, folder, status):
        number = self.finished(repo, name, "HEAD")      # moved away and back without a commit, it is the same landing
        for old in Path(repo).glob(f"docs/**/{name}"):
            old.unlink()
        if folder == "complete" and not number:
            self.number += 1
            self.moved.setdefault(repo, []).append(str(self.number))
        if repo == self.p:
            self.lost |= set() if folder else {name}
            had = self.had[self.branch]
            had[name] = number or had.get(name)
            if folder not in ("complete", None):            # also when it was deleted in between
                self.taken_back[self.branch].add(had[name])
        if folder:
            path = Path(repo) / self.place(folder) / name
            path.parent.mkdir(parents=True, exist_ok=True)
            # A text of its own: git takes a file that resembles another one for its copy.
            words = random.Random(name)
            path.write_text(f"# It breaks\n\n{f'- **Status**: {status}' if status else ''}\n" + "".join(
                f"- **Item**: `{i}`\n" for i in sorted(self.named) if name in self.tickets[i]) +
                f"\n## Ledger\n- See also {', '.join(IDS)}.\n" + "".join(f"{words.random()}\n" for _ in range(30)) +
                (f"- finished {number or self.number}\n" if folder == "complete" else ""))

    def at(self, name):
        path = next(self.p.glob(f"docs/**/{name}"), None)
        return ("complete" if path.parent == self.p / self.complete else path.parent.name,
                items.ticket_meta(name, path.read_text())["status"]) if path else (None, None)

    def finished(self, repo, name, ref="main"):
        """The number that a finished ticket has on the trunk of a repository."""
        found = re.search(r"finished (\d+)", git(repo, "show", f"{ref}:{self.complete}/{name}", check=False))
        return found and found[1]

    def commit(self, repo):
        git(repo, "add", "-A")
        if git(repo, "status", "--porcelain"):
            git(repo, "commit", "-qm", "change")
            self.finished_at.update(dict.fromkeys(self.moved.pop(repo, []), items.iso(Clock.at)))

    # --- what the queue meets ---

    def config(self, _project_dir=None):
        by_level = {"_shipyard_level": {"roles": ["build"], "crew_commits": True, "crew_prs": "hold" if self.level == 4 else "merge"}}
        trigger = {} if self.nightly else {"ticket_trigger": "approval"}
        return {"branch": "main", "install": {"paused": self.paused}, "write_ticket": {"archive_dir": self.complete},
                "build": {"ticket_mode": self.ticket_mode, "ticket_write_grace_min": 0, **trigger}, **(by_level if self.level else {})}

    def events(self, item=None):
        return [e for e in items.load_events(str(self.p)) if item in (None, e["id"])]

    def board(self):
        return {i["id"]: i for i in items.reduce_project(str(self.p))["items"]}

    def by_hand(self, item, event, data, ts=None):
        items.append_events(str(self.p), [items.make_event(item, event, "owner", data, ts)])

    def left(self, item, rows=None):
        """How the owner and the landings have left an item, and when the owner last reopened it after it had shipped."""
        how, reopened = "open", ""
        for row in self.events() if rows is None else rows:
            if row["id"] == item and row["event"] == "reopened":
                how, reopened = "open", row["ts"] if how == "shipped" else reopened
            elif row["id"] == item and row["event"] in ("shipped", "superseded") and how != "superseded":
                how = row["event"]
            elif row["id"] == item and row["event"] == "blocked" and row["actor"] == "owner" and how == "open":
                how = "blocked"
            elif row["id"] == item and row["event"] == "unblocked" and how == "blocked":
                how = "open"
        return how, reopened

    def closings(self):
        """Every new `shipped` row of the queue rests on a ticket that was finished after the owner last reopened the item."""
        rows = self.events()
        for k, row in enumerate(rows[self.read:], self.read):
            if row["event"] == "shipped" and row["actor"] != "owner":
                item, name = row["id"], os.path.basename(row["data"]["path"])
                number = self.finished(self.p, name) if row["actor"] == "sync" else self.seen.get(name)
                if name not in self.tickets[item]:
                    raise Broken(f"{item} was closed with {name}, which is not its ticket")
                if not number or self.finished_at[number] <= self.left(item, rows[:k])[1]:
                    raise Broken(f"{item} was closed with {name} {'behind the back of the owner' if number else 'and no trunk has it finished'}")
                if number in self.taken_back[self.branch] and self.at(name)[0] not in ("complete", None):
                    raise Broken(f"{item} was closed with a landing of {name} that the checkout has taken back")
                known = [os.path.basename(e["data"].get("path") or "") for e in rows[:k] if e["id"] == item and e["event"] in ("ticketed", "ticket_seen")]
                if name not in known[-1:] and [n for n in self.naming(item) if self.at(n)[0] == "pending"]:
                    raise Broken(f"{item} was closed with {name}, and it has an open ticket: {self.naming(item)}")
                self.closed_with[item, name] = number
        self.read = len(rows)

    def news(self, item, number):
        """Whether an open item has to close with this landing. A move that nobody has committed is none yet."""
        return number is not None and self.finished_at[number] > self.left(item)[1]

    def owner_meanwhile(self):
        while not self.alone and self.dice.random() < 0.3:      # nobody waits for the end of a run, or for an answer
            self.closings()
            self.meanwhile = True
            self.dice.choice([lambda i: self.press("build_now", i), lambda i: self.press("drop", i), lambda i: self.press("reopen", i),
                              lambda i: self.approve(i, False), lambda i: self.merge(self.dice.choice(self.names())), self.hold,
                              lambda i: self.edit(self.dice.choice(self.names())), lambda i: self.pause()])(self.dice.choice(IDS))

    def hold(self, item):
        if self.left(item)[0] == "blocked":
            self.story.append(f"  {item[-1]} is no longer held")
            self.by_hand(item, "unblocked", {})
        elif self.left(item)[0] == "open" and self.board()[item]["state"] in (*OPEN, "building"):
            self.story.append(f"  {item[-1]} is held")
            self.by_hand(item, "blocked", {"reason": "not yet"})

    def pause(self):
        self.story.append("  the project is paused")
        self.paused = True

    def edit(self, name):
        to = (self.dice.choice(["pending"] * 6 + ["complete", "complete", "freezer", None]),
              self.dice.choice(["Ready"] * 3 + ["Needs owner", "Draft", None]))
        self.story.append(f"{name} goes to {to[0]} and says {to[1]}")
        self.put(self.p, name, *to)
        if self.dice.random() < 0.8:
            self.commit(self.p)

    def writer(self, _project_dir, prompt, *_rest):
        item = next(i for i in IDS if f"**Item**: `{i}`" in prompt)
        self.closings()
        if self.paused or not self.ticket_mode:
            raise Broken("a ticket was written where the crew builds nothing")
        self.owner_meanwhile()
        end = self.dice.choice(["written", "written", "written", "not committed", "nothing", "killed"])
        self.story.append(f"  the ticket run for {item[-1]} ends: {end}")
        if end == "killed":
            raise Killed
        if end != "nothing":
            # It can be the same trouble as another one, and then that one's ticket is taken up again.
            name = self.tickets[A][-1] if self.dice.random() < 0.3 else [f"0{len(self.names()) + 10}_new.md", *self.tickets[item]][-1]
            self.tickets[item] = [n for n in self.tickets[item] if n != name] + [name]
            self.named.add(item)
            self.story.append(f"  it writes {name}")
            self.put(self.p, name, "pending", self.dice.choice(["Ready", "Ready", "Draft"]))
        if end == "written":
            self.commit(self.p)
        return 0

    def runner(self, args):
        item, path = args[args.index("--upstream-work-id") + 1], args[args.index("--ticket-file") + 1]
        name = os.path.basename(path)
        folder, status = self.at(name)
        self.built += 1
        self.closings()
        if self.events(item)[-1]["event"] != "build_started":
            raise Broken(f"{item} is being built and the ledger does not say so")
        if folder != "pending" or not (status or "").startswith("Ready") or path != f"docs/tickets/pending/{name}":
            raise Broken(f"built {path}, which is in {folder} and says {status}")
        if self.paused or not self.ticket_mode:
            raise Broken("built where the crew builds nothing")
        if (self.busy or self.nightly and not 2 <= Clock.at.hour < 5) and self.events(item)[-1]["data"]["trigger"] != "now":
            raise Broken(f"built while {'a session is busy' if self.busy else 'it is not night'}, and nobody asked for it")
        if not self.level and (self.branch != "main" or git(self.p, "status", "--porcelain")):
            raise Broken(f"built in the shared checkout on {self.branch}: {git(self.p, 'status', '--porcelain')}")
        if self.seen.get(name, "unknown"):
            raise Broken(f"built {name}, which the trunk {'has' if self.seen else 'may have'} as finished")
        before = [e for e in self.events(item)[:-1] if e["event"] == "build_started"]
        if before and self.events(item)[-1]["data"]["trigger"] != "now" and \
                items.parse_ts(self.events(item)[-1]["ts"]) - items.parse_ts(before[-1]["ts"]) < timedelta(hours=20):
            raise Broken("built twice in a day, and nobody asked for it")
        # The build counts for these. One that has a change under way is built again only if somebody asked for that.
        group = [self.events(i)[:-1] for i in IDS if self.events(i) and self.events(i)[-1]["event"] == "build_started"]
        asked = False
        under_way = False
        for past in group:
            names, one = [e["event"] for e in past], past[0]["id"]
            if name not in (self.naming(one) or self.tickets[one]):
                raise Broken(f"the build of {name} counts for {one}")
            if self.left(one)[0] != "open":
                raise Broken(f"built {one}, which was {self.left(one)[0]}")
            ends = [k for k, event in enumerate(names) if event == "build_finished"]
            since = past[ends[-1] + 1:] if ends else past
            outcome = ends and past[ends[-1]]["data"]["outcome"]
            asked |= any(e["event"] == "build_requested" or e["data"].get("build") == "now" for e in since)
            for k in [k for k, e in enumerate(past) if e["event"] == "build_started" and e["data"]["path"].endswith(name)][-1:]:
                ended = [e["data"]["outcome"] for e in past[k:] if e["event"] == "build_finished"][:1]
                under_way |= ended == ["ok"] and "shipped" not in names[k:]
            if one == item and outcome == "fail" and "reopened" not in names[ends[-1]:]:
                raise Broken(f"built {item} again after a failure, and nobody reopened it")
            if one == item and (item, name) in self.closed_with and not asked and \
                    "build_started" not in names[len(names) - names[::-1].index("shipped"):]:
                raise Broken(f"built {name} for {item}, which was shipped with it before, and nobody asked for that")
        if under_way and not asked:
            raise Broken(f"built {name} again, and nobody asked for that")
        self.owner_meanwhile()
        end = self.dice.choice(["finished", "finished", "finished", "half done", "failed", "without a change", "killed"])
        self.story.append(f"  the build of {name} ends: {end}")
        after = ("complete", "Done") if end != "half done" else ("pending", self.dice.choice(["Blocked - needs a key", "Ready"]))
        if end in ("finished", "half done") or end == "killed" and self.dice.random() < 0.5:
            if self.level or self.dice.random() < 0.4:
                self.open_prs[name] = after
            else:                               # without a level it may work on the trunk of the checkout
                self.put(self.p, name, *after)
                self.commit(self.p)
                git(self.p, "push", "-q", "origin", "HEAD:main", check=False)
        if end == "killed":
            raise Killed
        if end == "failed" and not self.level and self.dice.random() < 0.5:
            (self.p / "left-over").write_text("x")
        if self.dice.random() < 0.3:
            items.sync(str(self.p), cfg=self.config())      # a decision on a new proposal reconciles the ledger
            self.closings()
        return SimpleNamespace(returncode=1 if end == "failed" else 0, stdout="It broke.")

    # --- what the owner does ---

    def approve(self, item, build_now):
        if self.board()[item]["state"] != "proposed":
            return
        self.story.append(f"approve {item[-1]}{', build now' if build_now else ''}")
        items.decide(str(self.root), item, "approve", build_now)
        if item not in self.named:
            items.append_events(str(self.p), [items.make_event(item, "ticketed", "sync", {
                "path": f"docs/tickets/pending/{self.tickets[item][0]}", "status": "Ready", "match": "title"})])

    def press(self, button, item):
        before = self.events()
        try:
            items.act(str(self.root), button, [item])
        except items.ActionError as why:
            self.story.append(f"  {button} {item[-1]} is refused: {why}")
            if self.events() != before or not str(why):
                raise Broken("a refused press wrote to the ledger, or gave no reason")
            return
        self.story.append(f"  {button} {item[-1]}")
        self.closings()
        if button == "build_now" and not self.board()[item]["build_now"]:
            raise Broken(f"the board does not show a request that was accepted: {self.board()[item]['reason']}")

    def switch(self, branch):
        self.commit(self.p)
        git(self.p, "switch", "-q", *(["-C"] if branch != "main" else []), branch)
        if branch != "main":
            self.had[branch], self.taken_back[branch] = dict(self.had["main"]), set(self.taken_back["main"])
        self.branch = branch

    def pull(self, land):
        """The checkout gets what the remote has. Its own commits are put on top of that and pushed, or are lost."""
        git(self.p, "fetch", "-q", "origin")
        self.commit(self.p)
        if not land or not git(self.p, "rebase", "origin/main", check=False):
            git(self.p, "rebase", "--abort", check=False)
            git(self.p, "reset", "-q", "--hard", "origin/main")
        git(self.p, "push", "-q", "origin", "HEAD:main")

    def on_the_trunk(self, name, *place):
        """Somebody changes a ticket on the remote trunk, a merge or work that did not come from the queue, or merges a branch."""
        git(self.hub, "fetch", "-q", "origin")
        git(self.hub, "reset", "-q", "--hard", "origin/main")
        if place:
            self.put(self.hub, name, *place)
            self.commit(self.hub)
        else:
            git(self.hub, "merge", "-q", f"origin/{name}", check=False)     # one that does not merge stays open
            git(self.hub, "merge", "--abort", check=False)
        git(self.hub, "push", "-q", "origin", "HEAD:main")

    def merge(self, name):
        if name in self.open_prs and self.reachable:
            self.story.append(f"the pull request for {name} merges: {self.open_prs[name]}")
            self.on_the_trunk(name, *self.open_prs.pop(name))

    def remote(self, reachable):
        if reachable != self.reachable:
            away = self.origin.with_suffix(".away")
            os.rename(*((away, self.origin) if reachable else (self.origin, away)))
            self.reachable = reachable

    def session(self, busy):
        self.busy = busy
        os.environ["QUARTET_SESSIONS_CMD"] = f"printf 'dev\\tbusy\\t{self.p}\\n'" if busy else ""

    # --- the queue, and what must be true after each of its passes ---

    def one_pass(self, dry=False):
        before, said, self.fetches, self.seen = self.events(), io.StringIO(), 0, {}
        self.alone, self.meanwhile = self.alone or dry, False
        snapshot = box / "snapshot.json"
        stuck = self.dice.random() < 0.05       # it cannot be written
        if stuck:
            shutil.rmtree(snapshot, ignore_errors=True) if snapshot.is_dir() else snapshot.unlink(missing_ok=True)
            (snapshot / "in the way").mkdir(parents=True)
        queue.remote_trunk.cache_clear()
        built, end = self.built, None
        merged = self.on_remote()
        with contextlib.redirect_stdout(said), contextlib.suppress(Killed):
            end = queue.run(SimpleNamespace(root=str(self.root), snapshot=str(snapshot), project=None, dry_run=dry,
                                            max_builds=1, max_tickets=1))
        gc.collect()                            # the end of a killed queue's process frees its lock
        shutil.rmtree(snapshot, ignore_errors=True)
        rows = [json.loads(line) for line in said.getvalue().splitlines()]
        self.story.append(f"queue{' --dry-run' if dry else ''}: " + ", ".join(
            f"{r['item'][-1]} {r['event']}" + (f" ({r['reason']})" if r.get("reason") else "") for r in rows if "item" in r))
        if end is not None and (end and (self.trouble or not stuck or dry) or rows[-1]["event"] != "pass"):
            raise self.trouble or Broken(f"the pass ended with {end}: {rows}")
        started = {r["ts"] for r in self.events()[len(before):] if r["event"] == "build_started"}
        if len(started) != self.built - built:
            raise Broken(f"the ledger says that {len(started)} builds started, and {self.built - built} did")
        runs = sum(r["event"] == "ticket_attempted" for r in rows)
        if self.fetches > 1 + runs or runs > 1 or self.built > built + 1:
            raise Broken(f"{self.fetches} fetches, {runs} ticket runs and {self.built - built} builds in one pass")
        if dry:
            self.alone = False
            if self.events() != before or self.built != built or self.fetches:
                raise Broken("a dry run did something")
            return
        self.closings()
        for item in self.board().values():
            state, ticket = item["state"], item["ticket"] or {}
            name = os.path.basename(ticket.get("path") or "no ticket")
            folder, status = self.at(name)
            names = [e["event"] for e in self.events(item["id"])]
            if self.left(item["id"])[0] not in ("open", state):
                raise Broken(f"{item['id']} was {self.left(item['id'])[0]}, and now it is {state}")
            if any(a["event"] == b["event"] == "blocked" and a["data"] == b["data"] for a, b in zip(
                    self.events(item["id"]), self.events(item["id"])[1:])):
                raise Broken(f"{item['id']} was blocked twice for the same reason")
            if state not in OPEN or "approved" not in names:
                continue
            if item["waiting_on"] == "owner" and not item["reason"]:
                raise Broken(f"{name} is {state} and waits for the owner, and the board does not say why")
            # What takes the place of a ticket that is gone can only be that one with another name.
            built = {os.path.basename(e["data"]["path"]) for e in self.events() if e["event"] == "build_started"}
            gone = built & self.lost or not all(self.at(n)[0] for n in built)
            if (item["reason"] or "").startswith("Built") and name not in built and not gone:
                raise Broken(f"{item['id']} hangs on {name}, which nobody has built: {item['reason']}")
            if "much older" in (item["reason"] or "") and name != OLD and OLD not in self.lost:
                raise Broken(f"{name} was written after the queue began: {item['reason']}")
            if end is None or self.meanwhile:   # the queue was killed on the way, or the next pass will see what was done
                continue
            if not ticket:
                continue
            if name not in self.tickets[item["id"]]:
                raise Broken(f"{item['id']} hangs on {name}")
            if (ticket["path"], ticket["status"]) != (f"{self.place(folder)}/{name}", status) and not (folder is None and ticket.get("missing")):
                raise Broken(f"the board does not show {name} as it is, {folder} and {status}: {ticket}")
            can_close = [n for n in self.naming(item["id"]) if self.at(n)[0] == "pending" or self.at(n)[0] == "complete" and
                         (self.finished(self.p, n, "HEAD") is None or self.news(item["id"], self.finished(self.p, n, "HEAD")))]
            if can_close and name not in can_close:
                raise Broken(f"{item['id']} hangs on {name}, and {can_close} can still close it")
            if folder == "complete" and self.branch == "main" and self.news(item["id"], self.finished(self.p, name)):
                raise Broken(f"{name} is finished in the checkout, and its item is {state}")
            builds = names[names[::-1].index("shipped") * -1:] if "shipped" in names else names
            if ("build_started" in builds or folder == "complete") and self.built == built and \
                    merged.get(name) not in self.taken_back[self.branch] and self.news(item["id"], merged.get(name)):
                raise Broken(f"{name} has merged, and its item is {state}")

    def on_remote(self):
        """What the remote trunk has as finished."""
        return {name: self.finished(self.origin, name) for name in self.names()} if self.reachable else {}

    # --- a life ---

    def something_happens(self):
        self.closings()
        dice, name = self.dice, self.dice.choice(self.names())
        what = dice.choices(["pass", "press", "again", "second", "approve", "ticket", "merge", "others", "pull", "branch", "days", "remote",
                             "settings", "session", "dirt", "by hand", "names"], [32, 14, 8, 3, 8, 9, 10, 2, 8, 5, 7, 3, 2, 2, 2, 2, 2])[0]
        if what == "merge" and self.open_prs:
            name = dice.choice(sorted(self.open_prs))
        written = any(self.p.glob(f"docs/**/{name}"))
        if what == "pass":
            self.one_pass(dry=dice.random() < 0.15)
        elif what == "press":
            item = dice.choice(IDS)
            sense = {"ticketed": ["build_now", "build_now", "drop"], "failed": ["build_now", "reopen", "drop"], "superseded": ["reopen"],
                     "blocked": ["build_now", "reopen"], "shipped": ["reopen"]}.get(self.board()[item]["state"])
            self.press(dice.choice(sense if sense and dice.random() < 0.8 else ["build_now", "drop", "reopen"]), item)
        elif what == "again":                   # it was finished, and it is not good enough
            for item in [i for i in IDS if self.tickets[i] and self.board()[i]["state"] == "shipped"][:1]:
                self.press("reopen", item)
                if dice.random() < 0.4:
                    self.one_pass()
                if self.branch == "main" and dice.random() < 0.5 and self.reachable:
                    self.pull(land=True)
                self.put(self.p, self.tickets[item][-1], "pending", "Ready")
                self.commit(self.p)
                self.story.append(f"  and {self.tickets[item][-1]} goes back to pending/")
                if dice.random() < 0.7:
                    self.press("build_now", item)
        elif what == "second":                  # what the first ticket left undone gets another one
            for item in [i for i in IDS if self.tickets[i] and (self.board()[i]["state"], self.at(self.tickets[i][-1])[0]) in (
                    ("shipped", "complete"), ("ticketed", "freezer"))][:1]:
                if self.board()[item]["state"] == "shipped":
                    self.press("reopen", item)
                self.tickets[item].append(f"1{len(self.names()):02}_more.md")
                self.named.add(item)
                self.story.append(f"{self.tickets[item][-1]} is written for {item[-1]}")
                self.put(self.p, self.tickets[item][-1], "pending", dice.choice(["Ready", "Ready", "Draft"]))
                self.commit(self.p)
        elif what == "approve":
            self.approve(dice.choice(IDS), dice.random() < 0.4)
        elif what == "ticket":
            self.edit(name)
        elif what == "merge" and self.reachable:
            self.merge(name)
        elif what == "merge" and name in self.open_prs:
            self.story.append(f"the pull request for {name} is closed")
            del self.open_prs[name]
        elif what == "others" and self.reachable and written:
            self.story.append(f"somebody else finishes {name}")
            self.on_the_trunk(name, "complete", "Done")
        elif what == "pull" and self.reachable and self.branch == "main":
            land = dice.random() < 0.6
            self.story.append("the checkout is pulled" + (" and lands its own commits" if land else ""))
            self.pull(land)
        elif what == "branch" and self.branch != "main" and self.reachable and dice.random() < 0.5:
            self.story.append("the branch merges")
            self.commit(self.p)
            git(self.p, "push", "-qf", "origin", "mine")
            self.on_the_trunk("mine")
        elif what == "branch":
            self.switch("mine" if self.branch == "main" else "main")
            self.story.append(f"the checkout is on {self.branch}")
        elif what == "by hand":
            for item in [i for i in IDS if self.board()[i]["state"] in OPEN][:1]:
                if dice.random() < 0.5:
                    self.hold(item)
                else:
                    self.story.append(f"{item[-1]} is closed by hand")
                    self.by_hand(item, "shipped", {"commit": "abc1234", "evidence": "seen"})
        elif what == "names" and written:
            item = dice.choice(IDS)
            if name not in self.tickets[item]:
                self.story.append(f"{name} names {item[-1]}, too")
                self.tickets[item].append(name)
                self.named.add(item)
                self.put(self.p, name, *self.at(name))
                self.commit(self.p)
        elif what == "days":
            Clock.at += timedelta(hours=dice.choice([6, 12, 24, 48, 96]) + dice.random() * 6)
            self.story.append(f"it is {Clock.at:%b %-d, %H:%M}")
        elif what == "remote":
            self.story.append("the remote goes away" if self.reachable else "the remote is back")
            self.remote(not self.reachable)
        elif what == "settings":
            self.ticket_mode, self.paused = dice.choice([(True, False), (True, False), (False, False), (True, True)])
            self.story.append(f"ticket_mode = {self.ticket_mode}, paused = {self.paused}")
        elif what == "session":
            self.session(not self.busy)
            self.story.append(f"a session is {'busy' if self.busy else 'idle'}")
        elif what == "dirt" and not self.level:
            self.story.append("somebody works in the checkout")
            (self.p / "work").write_text("x")

    def nothing_happens(self):
        """Whatever came before: left alone, no item stays with the crew, and the board says what each one waits for."""
        self.story.append("--- from here on nobody does anything")
        self.remote(True)
        self.session(False)
        self.ticket_mode, self.paused, self.alone = True, False, True
        self.switch("main")
        for _ in range(8):
            Clock.at = (Clock.at + timedelta(days=4)).replace(hour=3)
            self.one_pass()
        for item in self.board().values():
            if item["state"] in OPEN and (item["waiting_on"] != "owner" or not item["reason"] or item["state"] != "blocked" and item["build_now"]):
                raise Broken(f"{item['id']} stays {item['state']} with the {item['waiting_on']}. The reason: {item['reason']}")

    def live(self):
        def ours(args, *rest, **options):
            if str(args[1]).endswith("agents/build/runner.sh"):
                return self.kept(self.runner, args)
            done = run(args, *rest, **options)
            if "fetch" in args:
                self.closings()
                self.fetches, self.seen = self.fetches + 1, self.on_remote()
            if "fetch" in args or options.get("shell"):         # these can take a minute
                self.owner_meanwhile()
            return done
        self.trouble = None
        queue.subprocess = SimpleNamespace(**{**vars(subprocess), "run": ours})
        queue.spawn = lambda *args: self.kept(self.writer, *args)
        items.load_config = self.config
        self.session(False)
        self.approve(A, self.dice.random() < 0.4)
        for _ in range(self.dice.randint(5, 30)):
            self.something_happens()
        self.nothing_happens()
        return self.built

    def kept(self, step, *args):
        """The queue goes on when something breaks in one project. Here the pass must not hide it."""
        try:
            return step(*args)
        except Exception as why:
            self.trouble = why
            raise


builds = 0
for seed in range(first, first + lives):
    for left in ("projects", "hub", "origin.git", "origin.away"):
        shutil.rmtree(box / left, ignore_errors=True)
    life = Life(seed)
    try:
        builds += life.live()
    except Exception as why:
        print(f"life {seed}, level {life.level}: {why!r}", *life.story, sep="\n    ")
        if isinstance(why, Broken):
            sys.exit(1)
        raise
print(f"{lives} lives, {builds} builds")
