#!/usr/bin/env python3
"""work-queue.py — turn approved work items into tickets, and tickets into builds.

One pass over every project under --root that has `[build] ticket_mode = true`:

  1. sync the project's work-item ledger from the evidence on disk;
  2. write the ticket for an approval that nobody ticketed (after a grace
     period, once), and verify a ticket citing the item id now exists;
  3. build the oldest Ready ticket, when the project's trigger allows it.

`[build] ticket_trigger`:
    "nightly"  (default, also when unset) build only inside the nightly window
               ([build] ticket_nightly_hour, default 2, three hours long);
    "approval" build as soon as an item is ticketed.
An item the owner marked "build now" is built on the next pass either way.

A build never starts on a dirty checkout, and waits while a live session is
busy in the project (QUARTET_SESSIONS_CMD prints NAME<TAB>STATE<TAB>DIR per
session; unset = no such check). "Build now" skips the busy-session wait only.
At [install] level 4 and 5 the runner builds in a worktree of its own, so the
state of the checkout does not matter and nothing is ever parked from it. There
nobody has to pull that checkout after a merge either, so the remote trunk says
whether a change has merged.

At most --max-builds builds and --max-tickets ticket runs per pass, fleet-wide,
so an unattended queue cannot pile work onto the box. Run it from a timer.

    work-queue.py --root ~/code [--snapshot FILE] [--dry-run] [--project NAME]
"""
import argparse
import fcntl
import functools
import importlib.util
import json
import os
import re
import subprocess
import sys
from datetime import datetime, timedelta, timezone

HERE = os.path.dirname(os.path.abspath(__file__))
QUARTET_DIR = os.environ.get("QUARTET_DIR") or os.path.abspath(os.path.join(HERE, "..", ".."))
LIB = os.path.join(QUARTET_DIR, "agents", "lib")

_spec = importlib.util.spec_from_file_location("work_items", os.path.join(LIB, "work-items.py"))
wi = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(wi)

STALE_READY_DAYS = 14


# A built item whose change has not merged after this long is flagged.
BUILT_UNMERGED_H = 72

def log(**row):
    print(json.dumps({"ts": wi.now_iso(), **row}), flush=True)


def load_config(project_dir):
    cfg = os.path.join(project_dir, ".agents", "config.toml")
    if not os.path.isfile(cfg):
        return None
    script = 'source "%s/load-config.sh"; load_config_json "$1"' % LIB
    out = subprocess.run(["bash", "-c", script, "_", cfg], capture_output=True, text=True)
    try:
        return json.loads(out.stdout)
    except Exception:
        return None


def checkout_dirty(project_dir):
    out = subprocess.run(["git", "-C", project_dir, "status", "--porcelain"],
                         capture_output=True, text=True)
    return bool(out.stdout.strip())


def park_leftovers(project_dir, item, cfg):
    """A failed build must not leave the checkout dirty: that stalls the deploy,
    the nightly crew and every later build. Commit what it left to a wip branch,
    push it if there is a remote, and return to trunk. Returns the branch name."""
    def git(*a):
        return subprocess.run(["git", "-C", project_dir, *a], capture_output=True, text=True)
    if not checkout_dirty(project_dir):
        return None
    trunk = (cfg.get("project") or {}).get("branch") or (cfg.get("build") or {}).get("branch")
    if not trunk:
        head = git("symbolic-ref", "--short", "refs/remotes/origin/HEAD").stdout.strip()
        trunk = head.split("/", 1)[1] if "/" in head else "main"
    stem = re.sub(r"[^A-Za-z0-9]+", "-", os.path.basename(item["ticket"]["path"]))[:40].strip("-")
    branch = "wip/%s-%s" % (stem, datetime.now(timezone.utc).strftime("%Y%m%d-%H%M"))
    if git("switch", "-c", branch).returncode != 0:
        return None
    git("add", "-A")
    done = git("commit", "--no-verify", "-m",
               "wip: unfinished work from a failed build of %s" % os.path.basename(item["ticket"]["path"]))
    if done.returncode == 0:
        git("push", "-u", "origin", branch)
    git("switch", trunk)
    return branch if done.returncode == 0 and not checkout_dirty(project_dir) else None


def busy_sessions(project_dir):
    cmd = os.environ.get("QUARTET_SESSIONS_CMD", "")
    if not cmd:
        return []
    try:
        out = subprocess.run(cmd, shell=True, capture_output=True, text=True, timeout=30).stdout
    except Exception:
        return []
    names = []
    for line in out.splitlines():
        parts = line.split("\t")
        if len(parts) >= 3 and parts[1] == "busy" and \
                os.path.realpath(parts[2]) == os.path.realpath(project_dir):
            names.append(parts[0])
    return names


def ticket_status(project_dir, rel):
    path = os.path.join(project_dir, rel or "")
    if not rel or not os.path.isfile(path):
        return None
    with open(path) as f:
        return wi.ticket_meta(path, f.read())["status"]


def in_nightly_window(cfg, now_local):
    hour = int((cfg.get("build") or {}).get("ticket_nightly_hour", 2))
    return hour <= now_local.hour < hour + 3


def append(project_dir, item_id, event, actor, data=None, dry=False):
    if not dry:
        wi.append_events(project_dir, [wi.make_event(item_id, event, actor, data)])
    log(project=os.path.basename(project_dir), item=item_id, event=event, **(data or {}))


def raw_events_for(project_dir, item_id):
    return [e for e in wi.load_events(project_dir) if e["id"] == item_id]


# ------------------------------------------------------------ ticket step ---
def ticket_prompt(item, by_level=False):
    proposal = {k: item.get(k) for k in ("id", "title", "type", "severity", "rationale")}
    return (
        "An owner-approved proposal needs a ticket. Use the write-ticket skill to write it, "
        "then the polish-ticket skill to harden it. STOP after polishing: do not build it and "
        "do not run execute-ticket; the build queue builds it later. The ticket's metadata "
        "must contain this exact line so the queue can find it:\n"
        "- **Item**: `%s`\n"
        "Set `Status: Ready` only if no owner decision is open; otherwise leave it at a status "
        "that says what is needed. Commit only the ticket file to the trunk branch and push.%s\n\n"
        "Proposal:\n%s" % (item["id"], " If the push is refused, land the commit the way the message "
                           "or this project's CLAUDE.md says." if by_level else "", json.dumps(proposal, indent=1)))


def spawn(project_dir, prompt, logfile, timeout, role=None):
    script = (
        'source "%s/spawn.sh"; cd "$1"; '
        'spawn_model --harness "${BUILD_HARNESS:-claude}" --model "${BUILD_MODEL:-sonnet}" '
        '--provider "${BUILD_PROVIDER:-}" --prompt "$2" --log "$3" --timeout "$4" '
        '--skip-perms --json; exit "$SPAWN_RC"' % LIB)
    env = dict(os.environ, QUARTET_ROLE=role) if role else None
    return subprocess.run(["bash", "-c", script, "_", project_dir, prompt, logfile,
                           str(timeout)], capture_output=True, text=True, env=env).returncode


def write_ticket(project_dir, item, cfg, dry):
    result_dir = os.path.join(project_dir, (cfg.get("paths") or {}).get("result_dir", "tmp"))
    os.makedirs(result_dir, exist_ok=True)
    logfile = os.path.join(result_dir, "work-queue-ticket-last-run.log")
    append(project_dir, item["id"], "ticket_attempted", "queue", {}, dry)
    if dry:
        return
    # With a level, what this run lands is crew work, so the level decides who merges it.
    by_level = bool(cfg.get("_shipyard_level"))
    rc = spawn(project_dir, ticket_prompt(item, by_level), logfile, 1500, "build" if by_level else None)
    wi.sync(project_dir)
    state = {i["id"]: i for i in wi.reduce_events(
        wi.load_events(project_dir), os.path.basename(project_dir))["items"]}
    if not (state.get(item["id"]) or {}).get("ticket"):
        append(project_dir, item["id"], "failed", "queue", {
            "step": "ticket", "reason": "no ticket cites this item after the ticket run "
                                        "(exit %s)" % rc})


def ticket_candidates(project_dir, items, cfg, now):
    grace = float((cfg.get("build") or {}).get("ticket_write_grace_min", 20))
    out = []
    for item in items:
        if item["state"] != "approved" or item["legacy"] or item["ticket"]:
            continue
        if item["age_in_state_h"] * 60 < grace:
            continue            # the session the approval was sent to still has time
        if any(e["event"] == "ticket_attempted" for e in raw_events_for(project_dir, item["id"])):
            continue
        out.append(item)
    return out


# ------------------------------------------------------------- build step ---
def build_candidates(project_dir, items, cfg, cutover, now_local):
    trigger = (cfg.get("build") or {}).get("ticket_trigger", "nightly")
    cut = wi.parse_ts(cutover) if cutover else None
    out = []
    for item in items:
        blocked_auto = item["state"] == "blocked" and item.get("auto_blocked")
        if item["state"] not in ("ticketed", "queued") and not blocked_auto:
            continue
        ticket = item.get("ticket") or {}
        rel = ticket.get("path") or ""
        if "/pending/" not in "/" + rel:
            continue
        status = ticket_status(project_dir, rel) or ""
        if not status.lower().startswith("ready"):
            continue
        now_flag = bool(item.get("build_now"))
        if not now_flag:
            if trigger != "approval" and not in_nightly_window(cfg, now_local):
                continue
            ticketed = next((wi.parse_ts(s["start"]) for s in item["spans"]
                             if s["state"] == "ticketed"), None)
            # A Ready ticket from long before the queue existed may be out of
            # date: it waits for an explicit "build now".
            if cut and ticketed and ticketed < cut - timedelta(days=STALE_READY_DAYS):
                continue
            last = item["builds"][-1] if item["builds"] else None
            if last and last.get("start") and \
                    (wi.parse_ts(last["start"]) or datetime.min.replace(tzinfo=timezone.utc)) \
                    > datetime.now(timezone.utc) - timedelta(hours=20):
                continue        # one automatic attempt a day
        out.append((0 if now_flag else 1, item))
    out.sort(key=lambda pair: (pair[0], pair[1].get("opened") or ""))
    return [item for _, item in out]


def block(project_dir, item, reason, dry):
    if item["state"] == "blocked" and item.get("reason") == reason:
        return
    append(project_dir, item["id"], "blocked", "queue", {"reason": reason, "auto": True}, dry)


@functools.lru_cache(maxsize=None)      # one fetch for each project in a pass
def remote_trunk(project_dir, branch, dry):
    """The remote trunk as it is now, or "" when the remote cannot be asked."""
    branch = branch or wi.git(project_dir, "symbolic-ref", "--short", "refs/remotes/origin/HEAD").partition("/")[2]
    ref = "refs/remotes/origin/" + branch
    try:
        if not dry:
            subprocess.run(["git", "-C", project_dir, "fetch", "-q", "origin", "+refs/heads/%s:%s" % (branch, ref)],
                           capture_output=True, timeout=60, check=True)
    except subprocess.SubprocessError:
        return ""
    return ref


def finished_on_trunk(project_dir, item, cfg, dry):
    """Where the remote trunk has this ticket as finished: {"path", "commit"}, {} if it has not, None if unknown."""
    ref = remote_trunk(project_dir, cfg.get("branch"), dry)
    if not ref:
        return None
    folder, name = os.path.split(item["ticket"]["path"])
    done = (cfg.get("write_ticket") or {}).get("archive_dir") or os.path.join(os.path.dirname(folder), "complete")
    path = os.path.normpath(os.path.join(done, name))
    if not wi.git(project_dir, "ls-tree", "--name-only", ref, "--", path):
        return {}
    return {"path": path, "commit": wi.git(project_dir, "log", "-1", "--diff-filter=A", "--format=%H", ref, "--", path)[:9]}


def runner_alive(project_dir, item_id):
    """Whether a build of this item is at work. If ps cannot say, assume that one is."""
    try:
        ps = subprocess.run(["ps", "-A", "-ww", "-o", "args="], capture_output=True, text=True, errors="replace")
    except OSError:
        return True
    return ps.returncode != 0 or any(project_dir in line and item_id in line.split() for line in ps.stdout.splitlines())


def build(project_dir, item, cfg, dry, snapshot):
    project = os.path.basename(project_dir)
    isolated = bool((cfg.get("_shipyard_level") or {}).get("crew_commits"))
    if item["builds"] and item["builds"][-1].get("outcome") == "ok":
        # A finished build has opened its PR; the item ships when that merges.
        # Only call it blocked once the merge is clearly not coming.
        ended = item["builds"][-1].get("end") or item["builds"][-1].get("start") or ""
        try:
            age_h = (datetime.now(timezone.utc) -
                     datetime.fromisoformat(ended.replace("Z", "+00:00"))).total_seconds() / 3600
        except ValueError:
            age_h = 0
        if age_h >= BUILT_UNMERGED_H:
            done = finished_on_trunk(project_dir, item, cfg, dry) if isolated else {}
            if done and not any(e["event"] == "shipped" for e in raw_events_for(project_dir, item["id"])):
                append(project_dir, item["id"], "shipped", "queue", done, dry)
            elif done == {} and item["state"] != "blocked":
                data = {"reason": "built %d days ago but its change has not merged" % (age_h // 24)}
                if isolated:
                    data["auto"] = True         # look again on every pass: it may merge later
                append(project_dir, item["id"], "blocked", "queue", data, dry)
        return False
    if not isolated and checkout_dirty(project_dir):
        block(project_dir, item, "checkout has uncommitted changes", dry)
        return False
    busy = busy_sessions(project_dir)
    if busy and not item.get("build_now"):
        block(project_dir, item, "a live session is busy here (%s)" % ", ".join(busy[:3]), dry)
        return False
    trigger = "now" if item.get("build_now") else \
        (cfg.get("build") or {}).get("ticket_trigger", "nightly")
    if item["state"] == "blocked":
        append(project_dir, item["id"], "unblocked", "queue", {}, dry)
    append(project_dir, item["id"], "build_started", "build",
           {"trigger": trigger, "path": item["ticket"]["path"]}, dry)
    if dry:
        return True
    if snapshot:
        wi.fleet(snapshot[0], snapshot[1])
    runner = os.path.join(QUARTET_DIR, "agents", "build", "runner.sh")
    ran = subprocess.run(["bash", runner, "--project", project_dir, "--mode", "ticket",
                          "--ticket-file", item["ticket"]["path"],
                          "--upstream-work-id", item["id"]], cwd=project_dir,
                         stdout=subprocess.PIPE if isolated else None, text=True, errors="replace")
    rc = ran.returncode
    outcome = "ok" if rc == 0 else "fail"
    data = {"outcome": outcome, "exit_code": rc}
    if rc != 0:
        data["reason"] = "the build ran out of time" if rc == 124 else "the build run exited %s" % rc
        if isolated:            # the runner prints the reason, with the branch it kept
            data["reason"] = " ".join(ran.stdout.split()) or data["reason"]
        parked = None if isolated else park_leftovers(project_dir, item, cfg)
        if parked:
            data["parked"] = parked
            data["reason"] += "; unfinished work is on branch %s" % parked
    append(project_dir, item["id"], "build_finished", "build", data)
    wi.sync(project_dir)
    log(project=project, item=item["id"], event="build_done", outcome=outcome)
    return True


# -------------------------------------------------------------------- pass --
def run(args):
    root = os.path.expanduser(args.root)
    snapshot = (root, args.snapshot) if args.snapshot else None
    lock_path = os.path.join(os.environ.get("XDG_RUNTIME_DIR") or "/tmp", "shipyard-work-queue.lock")
    lock = open(lock_path, "w")
    try:
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except OSError:
        log(event="skip", reason="another pass is running")
        return 0

    builds = tickets = 0
    now_local = datetime.now()
    names = [args.project] if args.project else sorted(os.listdir(root))
    plans = []
    for name in names:
        pdir = os.path.join(root, name)
        cfg = load_config(pdir) if os.path.isdir(pdir) else None
        if not cfg:
            continue
        build_cfg = cfg.get("build") or {}
        if build_cfg.get("ticket_mode") is not True or (cfg.get("install") or {}).get("paused"):
            continue
        if "build" not in cfg.get("_shipyard_level", {"roles": ["build"]})["roles"]:
            continue            # this project's level runs no build crew
        if not os.path.isfile(wi.ledger_path(pdir)):
            continue            # never initialised: `work-items.py sync --init` first
        if not args.dry_run:
            wi.sync(pdir)
        reduced = wi.reduce_events(wi.load_events(pdir), name)
        for item in reduced["items"]:
            # Only the pass that starts a build records its end, and this pass holds the lock.
            if item["state"] == "building" and not runner_alive(pdir, item["id"]):
                append(pdir, item["id"], "build_finished", "build", {
                    "outcome": "fail", "reason": "the build was cut off before it ended; look for a branch or a "
                                                 "pull request that it left, then build again"}, args.dry_run)
        plans.append((pdir, cfg, reduced))
    if snapshot and not args.dry_run:
        wi.fleet(*snapshot)

    for pdir, cfg, reduced in plans:
        if tickets < args.max_tickets:
            for item in ticket_candidates(pdir, reduced["items"], cfg, None)[:1]:
                write_ticket(pdir, item, cfg, args.dry_run)
                tickets += 1
    for pdir, cfg, reduced in plans:
        if builds >= args.max_builds:
            break
        if tickets and not args.dry_run:
            reduced = wi.reduce_events(wi.load_events(pdir), os.path.basename(pdir))
        for item in build_candidates(pdir, reduced["items"], cfg, reduced["cutover"], now_local):
            if build(pdir, item, cfg, args.dry_run, snapshot):
                builds += 1
                break
    if snapshot and not args.dry_run:
        wi.fleet(*snapshot)
    log(event="pass", projects=len(plans), builds=builds, tickets=tickets, dry=args.dry_run)
    return 0


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    parser.add_argument("--root", required=True)
    parser.add_argument("--snapshot")
    parser.add_argument("--project")
    parser.add_argument("--dry-run", action="store_true")
    parser.add_argument("--max-builds", type=int, default=1)
    parser.add_argument("--max-tickets", type=int, default=1)
    return run(parser.parse_args(argv))


if __name__ == "__main__":
    sys.exit(main())
