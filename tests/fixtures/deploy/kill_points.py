#!/usr/bin/env python3
"""Stop a deploy at every point where it changes something, run it again, and look at the site.

kill_points.py SCRIPT BOX PROJECT WEBROOT URL BUILDS --first "ARGS" --then "ARGS" --allow NAMES
               [--from STEP] [--until STEP] [--repair] [--full] [--told TEXT] [--holds TEXT]

BOX holds everything a run can change (remote, project, web root, home); it is put
back before each point. The run with --first is killed before its 1st, 2nd, 3rd...
change until it finishes by itself. After each kill the run with --then must leave
one complete release out of --allow and nothing half done. --from and --until name the
steps between which the first run is killed.
--repair kills one extra run first, where it leaves a mixed site: the sweep then goes
over the run that repairs it. --full does not kill the first run, but fills the disk at that point until it has
deleted its build folder. --told: one of the two runs must have sent this to the owner; may be given twice. --holds: a
file with this text must still be in the web root, or be what a rollback would bring back.
Prints "<points> kill points, <n> left a mixed site until the next run, <n> went wrong".
"""
import argparse
import json
import os
import shutil
import subprocess
import sys
from itertools import count
from pathlib import Path

import drive
from whole import release_of

ap = argparse.ArgumentParser()
for name in ("script", "box", "project", "webroot", "url", "builds"):
    ap.add_argument(name)
ap.add_argument("--first", default="")
ap.add_argument("--then", default="--timer")
ap.add_argument("--allow", required=True)
ap.add_argument("--from", dest="start")
ap.add_argument("--until")
ap.add_argument("--repair", action="store_true")
ap.add_argument("--full", action="store_true")
ap.add_argument("--told", action="append", default=[])
ap.add_argument("--holds", default="")
args = ap.parse_args()

module = drive.load(args.script)
saved = args.box + ".saved"
log, letters = Path(args.box + ".log"), Path(os.environ["NOTIFY_LOG"])
state_dir = Path(os.environ["HOME"], ".local/state/shipyard/deploy/box")
FINISHED = 99  # the run ended before it came to that point


def run(options, stop_at=0, start=None, until=None):
    """One run in a child process. Returns its exit code, -9 when it was killed, or FINISHED."""
    sys.stdout.flush()
    child = os.fork()
    if child == 0:
        out = os.open(log, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o644)
        os.dup2(out, 1)
        os.dup2(out, 2)
        reached = drive.trouble_at(stop_at, args.box, module, start, until, args.full) if stop_at else lambda: True
        code = 70
        try:
            code = module.main(["--project", args.project, *options.split()])
        except SystemExit as stop:
            code = stop.code
        finally:
            sys.stdout.flush()
            sys.stderr.flush()
            os._exit(FINISHED if not reached() else code if isinstance(code, int) else 70)
    return os.waitstatus_to_exitcode(os.waitpid(child, 0)[1])


def restore():
    shutil.rmtree(args.box)
    shutil.copytree(saved, args.box, symlinks=True)


def site():
    return release_of(args.webroot, args.url, args.builds)


def half_done():
    """What a finished run must not leave behind."""
    record = state_dir / "state.json"
    state = json.loads(record.read_text()) if record.exists() else {}
    if state.get("pending"):
        return "the journal still says that a publish is under way"
    if list(Path(args.webroot).glob(".shipyard*")):
        return "the web root still holds the folder used while publishing"
    if (state_dir / "work").is_dir() and list((state_dir / "work").iterdir()):
        return "a build folder was left behind"
    listed = subprocess.run(["git", "-C", args.project, "worktree", "list"], capture_output=True, text=True).stdout
    if len(listed.splitlines()) != 1:
        return f"a git worktree was left behind: {listed}"
    kept = {release["id"] for release in state.get("releases", [])}
    if (state_dir / "releases").is_dir() and {p.name for p in (state_dir / "releases").iterdir()} != kept:
        return "a release copy is kept that no record names"
    return ""


def held(text):
    places = [Path(args.webroot)]
    for release in (state_dir / "releases").iterdir():
        places += list(release.glob("before.*")) or [release / "before"]  # joined with that of the one before it
    return any(text in file.read_text(errors="replace") for place in places for file in place.rglob("*")
               if file.is_file())


shutil.rmtree(saved, ignore_errors=True)
shutil.copytree(args.box, saved, symlinks=True)
if args.repair:
    # Start from a box whose last run was killed while publishing.
    for number in count(1, 3):
        restore()
        if run("--timer", number, "publish") == FINISHED:
            sys.exit("no kill point leaves a mixed site")
        if site().startswith("mixed"):
            break
    shutil.rmtree(saved)
    shutil.copytree(args.box, saved, symlinks=True)
points = mixed = 0
failures = []
for number in count(1):
    restore()
    letters.write_text("")
    if run(args.first, number, args.start, args.until) == FINISHED:
        break
    points += 1
    mixed += site().startswith("mixed")
    code = run(args.then)
    found, problem = site(), half_done()
    for words in args.told:
        if words not in letters.read_text():
            problem += f"Nobody was told: {words}"
    if args.holds and not held(args.holds):
        problem += f"Nobody has this any more: {args.holds}"
    if found not in args.allow.split(",") or problem or code not in (0, 1):
        failures.append(f"{'full' if args.full else 'killed'} before change {number}: the next run (exit {code}) left "
                        f"{found}. {problem}\n{log.read_text()}")
print("\n".join(failures))
print(f"{points} kill points, {mixed} left a mixed site until the next run, {len(failures)} went wrong")
sys.exit(1 if failures or not points else 0)
