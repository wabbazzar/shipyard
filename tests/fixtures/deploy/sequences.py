#!/usr/bin/env python3
"""Random lives of a web root, compared with a model after every step.

sequences.py SCRIPT FOLDER LIVES [FIRST SEED]

In each life releases come that work, are refused, run out of disk, are killed halfway or can be confirmed by nobody.
Some are taken back by hand. In between, people and programs put files of their own into the web root, change them and
delete them. The model says in a few lines what must be there then: content, mode and nothing else. Git, the build and
the web server are dice; everything that touches the disk is the shipped code.
"""
import errno
import json
import os
import random
import shutil
import signal
import sys
import time
from pathlib import Path
from types import SimpleNamespace

import drive

NAMES = ["about.html", "about.html.gz", "app.js.br", "docs", "docs/a.html", "docs/a.html.gz", "docs/b.txt",
         "robots.txt", ".htaccess", "data/c.json", "deep/er/file.txt", "h/x1.js", "h/x1.js.gz", "h/x2.js", "h/x3.js",
         "h/logo.png", "app.js.map", "h/x2.js.map", "levels.map"]
SONGS = [f"songs/{n}.txt" for n in range(15)]  # enough of them to count as lost
module = drive.load(sys.argv[1])
box, lives, first = Path(sys.argv[2]), int(sys.argv[3]), int(sys.argv[4]) if len(sys.argv) > 4 else 1
web, out, home = box / "web", box / "out", box / "home"


# --- the model: files are {name: (content, mode)}, links (target, None) ------


def hashed(name):
    return name.startswith("h/")


def twin(name):
    return name.rpartition(".")[0] if name.endswith((".gz", ".br", ".zst")) else ""


def clash(name, files):
    """Is this file where the others need a folder, or in a folder where they need a file?"""
    return any(other.startswith(name + "/") or name.startswith(other + "/") for other in files)


def touched(name, file, brought):
    """Is this file not, or not any more, what a release brought?"""
    return name not in brought or file[0] != brought[name][0]


def put(root, files, dead):
    """The files go in. What the dead release had besides goes, and so does what a web server might send instead."""
    stay = {name: file for name, file in root.items() if name not in files and not clash(name, files)
            and (hashed(name) or touched(name, file, dead)) and twin(name) not in {**dead, **files}}
    return {**stay, **files}


def shown(files):
    """What visitors can tell from another release: everything but the stamp and the source maps."""
    return {name: file for name, file in files.items() if name != "version.json" and not name.endswith(".js.map")}


class Model:
    def __init__(self):
        self.root, self.kept, self.unsure, self.past = {}, [], False, {}

    def live(self):
        return self.kept[-1].files if self.kept else {}

    def earlier(self, name, file):
        """Is this file from a release that is not kept any more?"""
        return any(not touched(name, file, files) for files, _ in self.past.values())

    def stuck(self, files, dead):
        """Is something of other people's in the way of these files?"""
        return any(name not in files and clash(name, files) and touched(name, file, dead) and twin(name) not in dead
                   for name, file in self.root.items())

    def blocked(self, new):
        """Would a deploy or its rollback cost people something?"""
        live = self.live()
        links = {name for name, file in self.root.items() if file[1] is None and name not in live}
        return self.stuck(live, {}) or self.stuck(new.files, live) or any(
            name in new.files or twin(name) in new.files for name in links)

    def before(self, bad):
        """What is there again when this release is taken back."""
        live = self.live()
        return {**{name: file for name, file in bad.aside.items() if not clash(name, live) and twin(name) not in live},
                **live}

    def costs(self, taken):
        """Would the release that comes back when this one goes replace what people have put there since?"""
        return any(name in self.live() and name not in taken.files and touched(name, file, self.live())
                   and not self.earlier(name, file) for name, file in self.root.items())

    def publish(self, new):
        live = self.live()
        new.aside = {name: file for name, file in self.root.items()
                     if name not in live and twin(name) not in live and (name in new.files or twin(name) in new.files)
                     and not self.earlier(name, file)}
        before, now = (sum(not hashed(name) for name in files) for files in (live, new.files))
        self.root = put(self.root, new.files, {} if before - now > max(10, 0.3 * before) else live)

    def undo(self, bad):
        self.root = put(self.root, self.before(bad), bad.files)

    def retire(self, one, files, back=()):
        self.past[one] = ({name: file for name, file in files.items() if hashed(name) and name not in back}, False)

    def finish(self, new, both):
        """The new release is live. Was the disk too full to join `both`, then the live one stays as well."""
        kept, back = [*self.kept, new][-3:], ()
        if not both and self.kept and (shown(self.live()) == shown(new.files) or self.kept[-1].commit == new.commit):
            older = self.kept[-1].aside
            if not any(clash(name, new.aside) for name in older):
                new.aside = back = {**new.aside, **older}
                kept = [*self.kept[:-1], new]
        for one in self.kept:
            if one not in kept:
                self.retire(one.id, one.files, back)
        self.kept = kept

    def expired(self, lost=False):
        """Hashed files whose last release has been gone for two weeks, or for less when a full disk has `lost` the
        note of it."""
        ours = {name for one in self.kept for name in one.files}
        ours |= {name for files, old in self.past.values() if not old and not lost for name in files}
        over = {name for files, old in self.past.values() if old or lost for name in files
                if name in self.root and not touched(name, self.root[name], files)} - ours
        return over | {name for name in self.root if twin(name) in over} - ours


# --- the site, with dice in place of git, npm and the web server -------------


class Site(module.Site):
    def __init__(self, order):
        super().__init__(SimpleNamespace(project=str(box), dry_run=False, timer=True, ref=None, retry=False,
                                         rollback=order.kind == "rollback", check=False, status=False))
        self.plan = order
        self.policy, self.toml = {"deploy": True, "level": 2}, {"deploy": {}}
        self.name, self.dir = "box", home
        self.releases, self.past, self.work = home / "releases", home / "past", home / "work"
        self.log, self.told, self.marker, self.git_dir = home / "log", home / "told", home / "marker", box / "git"

    def step(self, name):
        self.plan.late = self.plan.late and name != "verify"
        super().step(name)

    def configure(self):
        self.load()
        self.conf = SimpleNamespace(hashed_dir="h", sw_files=["sw.js"], live_404=[], live_paths=["/"], branch="main",
                                    server_paths=[])
        self.address, self.webroot, self.holding, self.secrets = "the site", web, web / module.HOLDING, {}

    def choose(self):
        if self.plan.kind == "idle":
            raise module.Stop(0)
        return self.plan.commit

    def build(self):
        self.step("stage")
        return self.stage(out)

    def verify(self, files, new):
        for name, digest in files.items():
            assert module.checksum(web / name) == digest, f"{name} is not what the check was told"
        return "" if (self.plan.end != "refused" if new else self.plan.sure) else "no"

    def head(self):
        return self.plan.head

    def git(self, *_, **__):
        return 1, "", ""

    def notify(self, *_):
        pass

    def event(self, *_, **__):
        pass


def trouble(order):
    """From its change with this number on, this process is dead, or has no disk space until so many have failed. When
    it is to come late, only what follows the check of the live site counts."""
    seen = failed = 0

    def watch(event, args):
        nonlocal seen, failed
        write = event == "open" and isinstance(args[2], int) and args[2] & drive.WRITING
        if not order.late and (write or event in drive.CHANGES) and str(args[0]).startswith(str(box)):
            seen += 1
            if seen >= order.number and order.end == "killed":
                os.kill(os.getpid(), signal.SIGKILL)
            if seen >= order.number and failed < order.span and (write or event == "os.mkdir"):
                failed += 1
                raise OSError(errno.ENOSPC, "No space left on device")

    sys.addaudithook(watch)


def run(order):
    """One run in a process of its own. Returns whether it was killed or ended early."""
    sys.stdout.flush()
    child = os.fork()
    if child == 0:
        code = 70
        try:
            os.dup2(os.open(box / "output", os.O_WRONLY | os.O_CREAT | os.O_TRUNC), 1)
            os.dup2(1, 2)
            if order.end in ("killed", "full"):
                trouble(order)
            site = Site(order)
            with site.lock():
                code = site.run()
        except module.Stop as stop:
            code = stop.code
        except OSError as error:
            print(error)
            code = 71 if order.end == "full" else 70
        except BaseException:
            import traceback
            traceback.print_exc()
        finally:
            sys.stdout.flush()
            os._exit(code)
    code = os.waitstatus_to_exitcode(os.waitpid(child, 0)[1])
    assert code in (0, 1, 71, -9), f"exit code {code}: {(box / 'output').read_text()}"
    return code in (71, -9)


def disk():
    found = {}
    for name, plain in module.listing(web).items():
        path = web / name
        found[name] = (path.read_text(), path.stat().st_mode & 0o777) if plain else (os.readlink(path), None)
    if "version.json" in found:  # without the time in it
        found["version.json"] = (json.loads(found["version.json"][0])["commit"], found["version.json"][1])
    return found


# --- one life ----------------------------------------------------------------


def by_hand(dice, model):
    name = dice.choice([*NAMES, "index.html", "own.txt", "h/own.pdf", *SONGS[:2]])
    path, others = web / name, [other for other in model.root if clash(name, [other])]
    if others and dice.random() < 0.8:
        return
    for other in others:  # somebody makes a folder where a file was, or the reverse
        (web / other).unlink()
        del model.root[other]
    if name in model.root and dice.random() < 0.4:
        path.unlink()
        del model.root[name]
        return
    path.parent.mkdir(parents=True, exist_ok=True)
    if path.is_dir():
        if any(path.iterdir()):
            return
        path.rmdir()
    module.remove(path)
    if dice.random() < 0.07:
        path.symlink_to("/nowhere")
        model.root[name] = ("/nowhere", None)
        return
    content, mode = dice.choice(["same", f"by hand {dice.random()}"]), dice.choice([0o644, 0o644, 0o600, 0o640])
    path.write_text(content)
    path.chmod(mode)
    model.root[name] = (content, mode)


def new_release(dice, number, live):
    names = {"index.html", "sw.js", "app.js", *dice.sample(NAMES, dice.randint(3, 10))}
    names = {name for name in names if not clash(name, names)} | set(SONGS if dice.random() < 0.6 else ())
    # Sorted, or each run of Python would throw the dice in an order of its own.
    files = {name: (dice.choice(["same", f"release {number}"]), 0o644) for name in sorted(names)}
    if live and dice.random() < 0.25:  # a commit that changes nothing on the site, or only one file
        files = {name: file for name, file in live.items() if name != "version.json"}
        name = dice.choice(["about.html", "robots.txt", "levels.map", "app.js.map", "h/x2.js.map"])
        if dice.random() < 0.6 and (not files.pop(name, None) or dice.random() < 0.5):
            files[name] = (f"release {number}", 0o644)
    shutil.rmtree(out, ignore_errors=True)
    for name, (content, _) in files.items():
        (out / name).parent.mkdir(parents=True, exist_ok=True)
        (out / name).write_text(content)
    commit = dice.choice([f"{number:040}", f"{dice.randint(1, number):040}",  # now and then an old one again
                          *([live["version.json"][0]] if live else ())])
    files["version.json"] = (commit, 0o644)
    return SimpleNamespace(commit=commit, files=files, aside={})


def record():
    try:
        return json.loads((home / "state.json").read_text())
    except FileNotFoundError:
        return {"releases": [], "pending": None}


def after_run(model, order, new, early):
    """Bring the model up to date with a run. The record says how the run ended; the model says what the web root must
    be then. Returns every state that is right."""
    state = record()
    ids, had = [one["id"] for one in state["releases"]], [one.id for one in model.kept]
    untouched, past = model.root, {file.stem for file in (home / "past").glob("*.json")}
    unsure, model.unsure = model.unsure, bool(state["pending"])
    if unsure and not model.stuck(model.live(), {}):  # then every run first puts the files of the live release right
        model.root = {**model.root, **model.live()}
        if order.sure and not early:
            model.root = {name: file for name, file in model.root.items() if name not in model.expired()}
            model.past = {one: entry for one, entry in model.past.items() if not entry[1]}
    free = order.kind == "release" and not model.blocked(new)
    if ids and ids[-1] not in had:
        new.id = ids[-1]
        assert free, "a release went over something that nothing can restore"
        model.publish(new)
        model.finish(new, both=order.end == "full" and had[-1:] == ids[-2:-1])
        assert ids == [one.id for one in model.kept], "the wrong releases are kept"
        assert early or not any(old for one, (_, old) in model.past.items() if one in past), "nothing was tidied"
        return [model.root], past
    assert unsure or not free or order.end != "works", "a good release did not go out"
    if order.kind == "rollback" and model.kept:
        taken = model.kept.pop()
        can = (model.kept or "index.html" in taken.aside) and not (
            model.stuck(model.before(taken), taken.files) or model.costs(taken))
        if len(ids) < len(had):
            assert can, "a rollback went over something that nothing can restore"
            goes = {**taken.files, **taken.aside}  # with its compressed copies, and so do those of what comes back
            mine = {name: file for name, file in model.root.items() if file[0].startswith("by hand")
                    and name not in goes and twin(name) not in {**goes, **model.live()}}
            model.retire(taken.id, taken.files, model.before(taken))
            model.undo(taken)
            lost = {name for name, file in mine.items() if model.root.get(name) != file}
            assert not lost, f"the model itself loses {lost}"
            return [model.root], past
        assert order.end in ("killed", "full") or unsure or not can, "a rollback did not happen"
        model.kept.append(taken)
    right = [model.root]
    if free:
        trial = Model()
        trial.root, trial.kept, trial.past = model.root, model.kept, model.past
        trial.publish(new)
        trial.undo(new)
        lost = {name for name, file in model.root.items()
                if trial.root.get(name) != file and not model.earlier(name, file)}
        assert not {name for name in lost if name not in model.live() and twin(name) not in model.live()}, (
            f"the model itself loses {lost}")
        right.append(trial.root)
        for one in past - model.past.keys() - set(ids):
            model.retire(one, new.files, model.before(new))
        for one in model.kept:  # a run that was killed in its last moment had noted what was about to go
            if one.id in past - model.past.keys():
                model.retire(one.id, one.files, {**new.aside, **one.aside} if one is model.kept[-1] else ())
    if early or unsure or order.kind != "release":
        right.append(untouched)
    elif order.end == "refused" and len(right) > 1:
        right = right[1:]
    return right, past


def one_life(seed):
    dice, model, story = random.Random(seed), Model(), []
    shutil.rmtree(box, ignore_errors=True)
    for folder in (web, home, box / "git"):
        folder.mkdir(parents=True)
    os.umask(dice.choice([0o022, 0o077]))
    if dice.random() < 0.7:  # an older site
        (web / "index.html").write_text("old")
        (web / "index.html").chmod(0o644)
        model.root["index.html"] = ("old", 0o644)
    for number in range(1, 31):
        for _ in range(dice.randint(0, 3)):
            by_hand(dice, model)
        if dice.random() < 0.15:  # two weeks go by
            model.past = {one: (names, True) for one, (names, _) in model.past.items()}
            for file in (home / "past").glob("*.json"):
                os.utime(file, (time.time() - 15 * 86400,) * 2)
        kind = dice.choices(["release", "rollback", "idle"], [6, 2, 1])[0]
        end = dice.choices(["works", "refused", "killed", "full"], [5, 3, 3, 1])[0]
        if model.unsure and any(old for _, old in model.past.values()) and end in ("killed", "full"):
            end = "works"  # or nobody could tell whether the old files went before the new release came
        new = new_release(dice, number, model.live())
        late = kind == "release" and dice.random() < 0.4
        order = SimpleNamespace(kind=kind, end=end, sure=dice.random() < 0.8, late=late,
                                number=dice.randint(1, 15 if late else 250), span=dice.choice([1, 3, 10, sys.maxsize]),
                                commit=new.commit, head=f"{number:040}")
        story.append(f"{number}: {kind} {end}{'' if order.sure else ', and nobody can confirm the old one'}")
        early = run(order) or end == "full"
        if early:  # the next run has to put things right, whatever this one left
            run(SimpleNamespace(kind="idle", end="works", sure=True, late=False, head=""))
        problem, loose = "", {name for name in new.files if hashed(name)} | model.expired() if early else set()
        try:
            right, past = after_run(model, order, new, early)
            if early:
                loose |= model.expired(lost=end == "full")
            elif any(old and one not in past for one, (_, old) in model.past.items()):  # it has tidied up
                over = model.expired()
                right = [{name: file for name, file in state.items() if name not in over} for state in right]
            model.past = {one: entry for one, entry in model.past.items() if one in past}
        except AssertionError as error:
            problem, right = str(error), [model.root]
        found = disk()
        for name in loose:  # a run that ended early may have left these or not
            for state in right:
                state.pop(name, None)
                state.update({name: found[name]} if name in found else {})
        if problem or found not in right:
            print(f"seed {seed}: {problem or 'the web root is not what it should be'} after", *story, sep="\n  ")
            for name in sorted({*found, *right[0]}):
                if found.get(name) != right[0].get(name):
                    print(f"  {name}: {found.get(name)} instead of {right[0].get(name)}")
            print((box / "output").read_text())
            return False
        model.root = found
    return True


if __name__ == "__main__":
    failed = [seed for seed in range(first, first + lives) if not one_life(seed)]
    print(f"{lives} lives, {len(failed)} went wrong")
    sys.exit(1 if failed else 0)
