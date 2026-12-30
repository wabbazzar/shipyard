#!/usr/bin/env python3
"""Run static-deploy.py with short waits and no disk flushes; everything else is the shipped code.

drive.py SCRIPT [arguments of static-deploy.py]

It also gives kill_points.py a way to stop a run with SIGKILL, which no clean-up
code survives, just before its Nth change to the disk or start of a program.
DEPLOY_TRACE=FILE records renames, deletions and connections in their order.
FETCH_SECONDS is the limit of a git fetch, for tests in which one hangs. ATTEMPTS and GRACE replace those constants.
"""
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


def kill_before(number, inside, module, start=None, until=None):
    """Arm this process: SIGKILL just before its change with this number, or halfway through the file that it wrote
    before that. Counts changes from the step `start` to the step `until`, and written files under `inside` only."""
    seen, counting, writing = 0, start is None, None
    announce = module.Site.step

    def step(site, name):
        nonlocal counting
        counting = name != until and (counting or name == start)
        announce(site, name)

    module.Site.step = step

    def watch(event, args):
        nonlocal seen, writing
        if not counting:
            return
        if event == "open":
            counts = isinstance(args[2], int) and args[2] & WRITING and str(args[0]).startswith(inside)
        else:
            counts = event in CHANGES
        if counts:
            seen += 1
            if seen == number:
                if writing:
                    os.truncate(writing, os.path.getsize(writing) // 2)
                os.kill(os.getpid(), signal.SIGKILL)
            writing = args[0] if event == "open" else None

    sys.addaudithook(watch)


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
