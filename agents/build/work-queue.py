#!/usr/bin/env python3
"""work-queue.py — turn approved work items into tickets, and tickets into builds.

One pass over the projects under --root. docs/work-items.md, "The queue", says what it does and when it does nothing.

    work-queue.py --root ~/code [--snapshot FILE] [--dry-run] [--project NAME]
"""
import argparse
import contextlib
import fcntl
import functools
import importlib.util
import json
import os
import re
import subprocess
import sys
from datetime import datetime, timezone

HERE = os.path.dirname(os.path.abspath(__file__))
QUARTET_DIR = os.environ.get("QUARTET_DIR") or os.path.abspath(os.path.join(HERE, "..", ".."))
LIB = os.path.join(QUARTET_DIR, "agents", "lib")

_spec = importlib.util.spec_from_file_location("work_items", os.path.join(LIB, "work-items.py"))
wi = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(wi)


def log(**row):
    print(json.dumps({"ts": wi.now_iso(), **row}), flush=True)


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
    trunk = wi.trunk_of(project_dir, cfg) or "main"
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
    """The live sessions at work in the project. None: the command that should tell does not run."""
    cmd = os.environ.get("QUARTET_SESSIONS_CMD", "")
    if not cmd:
        return []
    try:
        done = subprocess.run(cmd, shell=True, capture_output=True, text=True, timeout=30)
    except (OSError, ValueError, subprocess.SubprocessError):
        return None
    names = []
    for line in done.stdout.splitlines():
        parts = line.split("\t")
        if len(parts) >= 3 and parts[1] == "busy" and \
                os.path.realpath(parts[2]) == os.path.realpath(project_dir):
            names.append(parts[0])
    return None if done.returncode in (126, 127) else names     # no such command; others are its own business


def in_nightly_window(cfg, now_local):
    """Three hours from the hour that is set, past midnight if need be."""
    return (now_local.hour - int(cfg.get("build", {}).get("ticket_nightly_hour", 2))) % 24 < 3


def in_worktree(cfg):
    """Whether a build gets a worktree of its own, so that the state of the shared checkout does not matter."""
    return bool((cfg.get("_shipyard_level") or {}).get("crew_commits"))


def append(project_dir, item_id, event, actor, data=None, dry=False, ts=None):
    if not dry:
        wi.append_events(project_dir, [wi.make_event(item_id, event, actor, data, ts)])
    log(project=os.path.basename(project_dir), item=item_id, event=event, **(data or {}))


def look(project_dir, cfg, dry):
    """The project's items as its files are now. A ticket run or a build may have taken an hour since the last look."""
    new = wi.sync(project_dir, dry=dry, cfg=cfg)
    return wi.reduce_events(wi.load_events(project_dir) + (new if dry else []), os.path.basename(project_dir),
                            cfg=cfg)["items"]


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
    now = next(i for i in look(project_dir, cfg, dry) if i["id"] == item["id"])
    if now["state"] == "approved":          # the owner may have dropped it meanwhile
        append(project_dir, item["id"], "failed", "queue", {
            "step": "ticket", "reason": "no ticket names this item after the ticket run "
                                        "(exit %s)" % rc})


def ticket_candidates(items, cfg):
    grace = float(cfg.get("build", {}).get("ticket_write_grace_min", 20))
    # Until then the session the approval was sent to still has time.
    return [item for item in items if item["state"] == "approved" and not item["legacy"] and not item["ticket_run"]
            and item["age_in_state_h"] * 60 >= grace] if wi.builds_tickets(cfg) else []


# ------------------------------------------------------------- build step ---
def build_candidates(items, cfg):
    """The items to build now, the oldest first, as the reducer sorts them."""
    def due(item):
        return item["build_now"] or cfg.get("build", {}).get("ticket_trigger", "nightly") == "approval" \
            or in_nightly_window(cfg, datetime.now())
    if any(item["state"] == "building" for item in items):
        return []               # its runner outlived the queue that started it
    return [item for item in items if item["to_build"] and due(item)]


def block(project_dir, item, reason, dry):
    if item["state"] == "blocked" and item.get("reason") == reason:
        return
    append(project_dir, item["id"], "blocked", "queue", {"reason": reason, "auto": True}, dry)


def same_ticket(items, item):
    """The items that a build of this one's ticket counts for. A repeated proposal often ends in an existing ticket."""
    return [i for i in items if (i["state"] in ("ticketed", "failed") or i["auto_blocked"])     # not one that a person holds
            and (i["ticket"] or {}).get("path") == item["ticket"]["path"]]


@functools.lru_cache(maxsize=None)      # one fetch for each project in a pass
def remote_trunk(project_dir, branch, dry):
    """The remote trunk as it is now, or "" when the remote cannot be asked."""
    ref = "refs/remotes/origin/" + branch
    try:
        if not dry:
            # No housekeeping: it would go on in the background, and the end of the timer's job would kill it.
            subprocess.run(["git", "-C", project_dir, "fetch", "-q", "--no-auto-gc", "origin",
                            "+refs/heads/%s:%s" % (branch, ref)], capture_output=True, timeout=60, check=True)
    except subprocess.SubprocessError:
        return ""
    return ref


def finished_on_trunk(project_dir, item, cfg, dry):
    """What finished this item's ticket on the remote trunk, {} if nothing did, None if the remote cannot be asked."""
    trunk, path = wi.trunk_of(project_dir, cfg), item["ticket"]["path"]
    finished = os.path.join(wi.archive_of(cfg), os.path.basename(path))
    if not trunk or not wi.git(project_dir, "remote", "get-url", "origin"):
        return {}
    ref = remote_trunk(project_dir, trunk, dry)
    if ref and path != finished and os.path.exists(os.path.join(project_dir, finished)):    # an older one, the same name
        return {}
    return wi.landing(project_dir, finished, ref) if ref else None


def ship(project_dir, item, done, cfg, dry):
    """Close the item if the remote trunk has its ticket as finished, and say whether that closed it."""
    if not done or not wi.is_news(item, done):
        return False
    here = wi.find_ticket(project_dir, item, wi.scan_tickets(project_dir, cfg))     # now: asking took a moment
    if here and here["path"] != done["path"] and not wi.git(project_dir, "rev-list", "-1", done["commit"], "^HEAD"):
        return False            # the checkout knows that landing and has taken the ticket back since
    append(project_dir, item["id"], "shipped", "queue", done, dry)
    return True


def runner_alive(project_dir, item):
    """Whether a build of this item's ticket is at work. If ps cannot say, assume that one is."""
    ticket = os.path.basename((item["ticket"] or {}).get("path") or item["id"])     # the build moves it
    try:
        ps = subprocess.run(["ps", "-A", "-ww", "-o", "args="], capture_output=True, text=True, errors="replace")
    except OSError:
        return True
    return ps.returncode != 0 or any(
        all(part in line for part in ("runner.sh", project_dir, ticket)) for line in ps.stdout.splitlines())


def reconcile(project_dir, cfg, dry):
    """Bring the ledger up to date. Only the pass that starts a step records its end, and this pass holds the lock."""
    items = look(project_dir, cfg, dry)
    for item in items:
        if item["state"] == "building" and not runner_alive(project_dir, item):
            append(project_dir, item["id"], "build_finished", "build", {
                "outcome": "fail", "reason": "the build was cut off before it ended; look for a branch or a "
                                             "pull request that it left, then build again"}, dry)
            item["state"] = "failed"
        elif item["state"] == "approved" and item["ticket_run"]:
            append(project_dir, item["id"], "failed", "queue", {
                "step": "ticket", "reason": "the ticket run was cut off before it ended"}, dry)
    for item in items:      # a build that ended badly can have left something that merges, too, and so can a person
        path = (item["ticket"] or {}).get("path")
        if path and item["state"] in wi.BUILDABLE and (
                item["builds"] or item["built"] or os.path.dirname(path) == wi.archive_of(cfg)):
            ship(project_dir, item, finished_on_trunk(project_dir, item, cfg, dry), cfg, dry)


def hindrance(project_dir, done, busy, cfg):
    """What stands in the way of a build right now, or ""."""
    if done:
        return "the remote trunk still has its ticket as finished; it has to be back in pending/ there"
    if done is None:
        return "the remote cannot be asked whether its ticket is finished already"
    trunk, branch = wi.trunk_of(project_dir, cfg), wi.git(project_dir, "branch", "--show-current")
    if not trunk:
        return "its trunk is not known: set `branch` in .agents/config.toml"
    if not in_worktree(cfg) and branch != trunk:
        return "the checkout is on %s, not on %s" % (branch or "no branch", trunk)
    if not in_worktree(cfg) and checkout_dirty(project_dir):
        return "checkout has uncommitted changes"
    if busy is None:
        return "QUARTET_SESSIONS_CMD does not run, so nobody knows whether a live session is busy here"
    return "a live session is busy here (%s)" % ", ".join(busy[:3]) if busy else ""


def build(project_dir, item, cfg, dry, snap):
    """Build the item's ticket, or have the board say what stands in the way. True if a build ran."""
    done = finished_on_trunk(project_dir, item, cfg, dry)
    busy = [] if item["build_now"] else busy_sessions(project_dir)
    # Those questions can take a minute, and what the owner did in it counts: a pause, a drop, a request taken back.
    cfg = wi.load_config(project_dir)
    items = look(project_dir, cfg, dry)
    now = next((i for i in build_candidates(items, cfg) if i["id"] == item["id"]), None)
    if not now or now["ticket"]["path"] != item["ticket"]["path"] or item["build_now"] and not now["build_now"]:
        return False
    if ship(project_dir, now, done, cfg, dry):
        return False
    reason = hindrance(project_dir, done, busy, cfg)
    if reason:
        block(project_dir, now, reason, dry)
        return False
    trigger = "now" if now["build_now"] else cfg.get("build", {}).get("ticket_trigger", "nightly")
    same, start = same_ticket(items, now), wi.now_iso()         # one start: for a board it is one build
    for one in same:
        append(project_dir, one["id"], "build_started", "build",
               {"trigger": trigger, "path": now["ticket"]["path"]}, dry, start)
    if dry:
        return True
    snap()
    isolated = in_worktree(cfg)
    ran = subprocess.run(["bash", os.path.join(QUARTET_DIR, "agents", "build", "runner.sh"), "--project", project_dir,
                          "--mode", "ticket", "--ticket-file", now["ticket"]["path"], "--upstream-work-id", now["id"]],
                         cwd=project_dir, stdout=subprocess.PIPE if isolated else None, text=True, errors="replace")
    rc = ran.returncode
    data = {"outcome": "ok" if rc == 0 else "fail", "exit_code": rc}
    if rc != 0:
        data["reason"] = "the build ran out of time" if rc == 124 else "the build run exited %s" % rc
        if isolated:            # the runner prints the reason, with the branch it kept
            data["reason"] = " ".join(ran.stdout.split()) or data["reason"]
        parked = None if isolated else park_leftovers(project_dir, now, cfg)
        if parked:
            data["parked"] = parked
            data["reason"] += "; unfinished work is on branch %s" % parked
    for one in same:
        append(project_dir, one["id"], "build_finished", "build", data)
    wi.sync(project_dir, cfg=cfg)
    return True


# -------------------------------------------------------------------- pass --
def run(args):
    root = os.path.expanduser(args.root)
    lock_path = os.path.join(os.environ.get("XDG_RUNTIME_DIR") or "/tmp", "shipyard-work-queue.lock")
    lock = open(lock_path, "w")
    try:
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except OSError:
        log(event="skip", reason="another pass is running")
        return 0

    broken = set()

    @contextlib.contextmanager
    def apart(name):
        """What goes wrong in one project does not stop the others. The pass still ends with exit 1."""
        try:
            yield
        except Exception as err:
            log(project=name, event="error", reason=repr(err))
            broken.add(name)

    def snap():
        if args.snapshot and not args.dry_run:
            with apart("the snapshot"):
                wi.fleet(root, args.snapshot)

    tickets, built, plans = 0, set(), {}
    for name in [args.project] if args.project else sorted(os.listdir(root)):
        pdir = os.path.join(root, name)
        if not os.path.isfile(wi.ledger_path(pdir)):
            continue            # never initialised: `work-items.py sync --init` first
        with apart(name):
            cfg = wi.load_config(pdir)
            if not cfg:
                log(project=name, event="skip", reason="its settings, .agents/config.toml, cannot be read")
                continue
            reconcile(pdir, cfg, args.dry_run)
            plans[name] = pdir
    snap()
    for name, pdir in plans.items():
        with apart(name):
            if tickets < args.max_tickets:
                cfg = wi.load_config(pdir)      # the remotes were asked meanwhile, and that took time
                for item in ticket_candidates(look(pdir, cfg, args.dry_run), cfg)[:1]:
                    tickets += 1
                    write_ticket(pdir, item, cfg, args.dry_run)
    while len(built) < args.max_builds:
        if tickets or built:
            remote_trunk.cache_clear()          # that took a while, and something may have merged
        waiting = []
        for name in sorted(set(plans) - built):
            with apart(name):
                cfg = wi.load_config(plans[name])
                waiting += [(not item["build_now"], name, k, item, cfg)
                            for k, item in enumerate(build_candidates(look(plans[name], cfg, args.dry_run), cfg))]
        for _, name, _, item, cfg in sorted(waiting, key=lambda w: w[:3]):          # what was asked for comes first
            if name not in broken:
                with apart(name):
                    if build(plans[name], item, cfg, args.dry_run, snap):
                        built.add(name)
                        break
        else:
            break
    snap()
    log(event="pass", projects=len(plans), builds=len(built), tickets=tickets, dry=args.dry_run)
    return 1 if broken else 0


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
