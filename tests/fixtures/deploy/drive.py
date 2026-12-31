#!/usr/bin/env python3
"""Run static-deploy.py with short waits and no disk flushes; everything else is the shipped code.

drive.py SCRIPT [arguments of static-deploy.py]

It also gives kill_points.py a way to stop a run with SIGKILL, which no clean-up
code survives, just before its Nth change to the disk or start of a program, or to
fill the disk at that point.
DEPLOY_TRACE=FILE records renames, deletions and connections in their order.
FETCH_SECONDS is the limit of a git fetch, for tests in which one hangs. ATTEMPTS and GRACE replace those constants.
"""
import errno
import importlib.util
import os
import signal
import sys

SHORT = {"LINGER": 2, "LIVE_WINDOW": 0.05, "LIVE_PAUSE": 0.05, "HTTP_LIMIT": 2, "TELL_LIMIT": 3,
         "FETCH_LIMIT": float(os.environ.get("FETCH_SECONDS", 60)), "ATTEMPTS": int(os.environ.get("ATTEMPTS", 2)),
         "GRACE": int(os.environ.get("GRACE", 1800))}
CHANGES = {"os.rename", "os.remove", "os.rmdir", "os.mkdir", "os.chmod", "os.utime", "os.link", "os.symlink",
           "subprocess.Popen"}
WRITING = os.O_WRONLY | os.O_RDWR | os.O_CREAT


def load(script):
    spec = importlib.util.spec_from_file_location("static_deploy", script)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    for name, value in SHORT.items():
        getattr(module, name)  # a renamed limit must fail here, not slow every test down
        setattr(module, name, value)
    os.sync = os.fsync = lambda *_: None  # they matter in a power cut, which no test here can cause
    return module


def trouble_at(number, inside, module, start=None, until=None, full=False):
    """Arm this process: SIGKILL just before its change with this number, or halfway through the file that it wrote
    before that. Counts changes from the step `start` to the step `until`, and written files under `inside` only.
    With `full` it goes on, but has no room on the disk until it deletes its build folder. Returns a function that says
    whether it has come to that change."""
    seen, counting, writing, room = 0, start is None, None, True
    announce = module.Site.step

    def step(site, name):
        nonlocal counting
        counting = name != until and (counting or name == start)
        announce(site, name)

    module.Site.step = step

    def watch(event, args):
        nonlocal seen, writing, room
        if event == "shutil.rmtree" and "/work/" in str(args[0]):
            room = True
        if not counting:
            return
        if event == "open":
            counts = isinstance(args[2], int) and args[2] & WRITING and str(args[0]).startswith(inside)
        else:
            counts = event in CHANGES
        if not room and (counts and event == "open" or event == "os.mkdir"):
            raise OSError(errno.ENOSPC, "No space left on device")
        if counts:
            seen += 1
            if seen == number and full:
                room = False
            elif seen == number:
                if writing:
                    os.truncate(writing, os.path.getsize(writing) // 2)
                os.kill(os.getpid(), signal.SIGKILL)
            writing = args[0] if event == "open" else None

    sys.addaudithook(watch)
    return lambda: seen >= number


def trace(file):
    out = open(file, "w", buffering=1)

    def watch(event, args):
        if event in ("os.rename", "os.remove", "socket.connect"):
            print(event, args[1] if event == "os.rename" else args[0], file=out)

    sys.addaudithook(watch)


if __name__ == "__main__":
    if "DEPLOY_TRACE" in os.environ:
        trace(os.environ["DEPLOY_TRACE"])
    sys.exit(load(sys.argv[1]).main(sys.argv[2:]))
