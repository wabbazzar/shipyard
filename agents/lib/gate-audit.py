#!/usr/bin/env python3
"""gate-audit.py: find gates that exist on paper but check nothing.

`install.sh --doctor` runs this and prints each line as its own finding. It only
reads files, and it stays silent whenever it cannot be sure.

Usage: gate-audit.py --project DIR [--roles "build medic"] [--job FILE]...

  --roles  the crew roles that should have a job; may be empty
  --job    the unit file or plist of one enabled crew job; repeat it per job

Only doctor knows the jobs. Without --roles the `check` and `unit env` checks
are skipped, and stderr says so.

Each line reads "class: subject — what is wrong and what to do".
`[doctor] ignore = ["fence: src/old/**"]` silences one finding: copy its line
up to the dash.

Exit: 0 no findings, 1 findings, 2 could not run.
"""
from __future__ import annotations

import argparse
import json
import os
import re
import subprocess
import sys
import time
from collections import Counter, defaultdict
from fnmatch import translate
from pathlib import Path, PurePosixPath

sys.dont_write_bytecode = True
import level  # noqa: E402  (beside this file)

SHIPYARD = Path(__file__).resolve().parents[2]
# Not [write_ticket]: a skill reads that block whole, so every key in it is read.
SECTIONS = ("install", "paths", "notify", "release", "build", "medic", "design", "scribe", "names",
            "explain", "harness", "shoulder", "telemetry", "memory", "deck", "doctor")
COMMAND_KEY = re.compile(r"(^|_)(cmds?|commands?|typecheck|audit|check|hook)$")
SCRIPT = r"\.(?:sh|bash|bats|py|[cm]?[jt]s|rb|pl)"
CODE_FILES = ("*.sh", "*.bash", "*.bats", "*.py", "*.js", "*.mjs", "*.cjs", "*.ts", "*.rb", "*.pl", "*.yml", "*.yaml")


class CannotRun(Exception):
    pass


def git(project: Path, *args: str, stdin: list[str] = (), ok: tuple = (0,)) -> str:
    done = subprocess.run(["git", "-C", str(project), *args], input=os.fsencode("\0".join(stdin)),
                          capture_output=True, env={**os.environ, "LC_ALL": "C"})
    if done.returncode not in ok:
        raise CannotRun(done.stderr.decode(errors="replace").strip() or f"git {args[0]} failed")
    return os.fsdecode(done.stdout)


def read(path: Path) -> str:
    """A file's text, or nothing when there is no such file. Any other trouble stops the audit."""
    try:
        with path.open(encoding="utf-8", errors="replace") as file:
            return file.read(1_000_000)  # what is longer is a program, not a script
    except (FileNotFoundError, IsADirectoryError, NotADirectoryError):
        return ""


def strings(value) -> list[str]:
    return [item for item in (value if isinstance(value, list) else [value]) if isinstance(item, str)]


def git_ignored(project: Path, paths: list[str]) -> set[str]:
    """The paths git ignores, plus those behind a symlink, where git cannot tell."""
    linked = {path for path in paths if any((project / up).is_symlink() for up in PurePosixPath(path).parents)}
    asked = [path for path in paths if path not in linked]
    if not asked:
        return linked
    return linked | set(git(project, "check-ignore", "-z", "--stdin", stdin=asked, ok=(0, 1)).split("\0"))


def settings(config: dict, sections) -> list[tuple]:
    """(table, key, value) for every key in these sections and in the tables directly below them."""
    found = []
    for section in sections:
        for key, value in level.table(config, section).items():
            found.append((f"[{section}]", key, value))
            below = f"[[{section}.{key}]]" if isinstance(value, list) else f"[{section}.{key}]"
            for table in value if isinstance(value, list) else [value]:
                if isinstance(table, dict):
                    found += [(below, inner, deep) for inner, deep in table.items()]
    return found


def commands(config: dict) -> list[tuple]:
    return [(table, key, command) for table, key, value in settings(config, (*SECTIONS, "write_ticket"))
            if COMMAND_KEY.search(key) for command in strings(value)]


def prompts(project: Path) -> list[str]:
    return [read(path) for path in (*sorted((project / ".agents").glob("*.md")),
                                    project / "CLAUDE.md", project / "AGENTS.md")]


# ---- fence -------------------------------------------------------------------

def stale_fences(project: Path, config: dict, tracked: dict):
    """A [build] path pattern that names a place the project does not have."""
    named = defaultdict(list)
    for key in ("forbidden_paths", "in_scope_paths"):
        for pattern in strings(level.table(config, "build").get(key)):
            named[pattern].append(key)
    stale = {}
    for pattern in named:
        path = pattern.removeprefix("./")
        path += "**" if path.endswith("/") else ""
        place, wild = re.match(r"([^*?\[]*)(.*)", path).groups()
        # Only a pattern that names one place can go stale. "*.db" and "app/*/build/**" guard
        # against files that may turn up anywhere. Paths outside the project and other syntax are not judged.
        if "/" not in place or re.search(r"^(/|~|\.\./)|[{}()|!^$\\<>]", path) or \
                wild and not all(re.search(r"[*?\[]", part) for part in wild.split("/")):
            continue
        # Lenient on purpose: "**/" may match nothing, and a bare folder covers what is in it.
        match = re.compile("|".join(translate(front + glob + back) for glob in {path, path.replace("**/", "")}
                                    for front in ("", "*/") for back in ("", "/*"))).match
        if not any(match(file) or path.startswith(file + "/") for file in tracked):
            sample = re.sub(r"\[[^\]]*\]|[*?]+", "x", path)
            stale[pattern] = {sample, sample + "/x", place}  # ".env*": git may ignore ".env" only
    ignored = git_ignored(project, sorted(set().union(*stale.values()))) if stale else set()
    for pattern, samples in stale.items():
        if not samples & ignored:
            yield "fence", pattern, (f"[build] {' and '.join(named[pattern])} names it, but no tracked file matches it. "
                                     "Point it at where the code is now, or remove it.")


# ---- check and unit env: need to know the jobs -------------------------------

def unscheduled_checks(config: dict):
    """Checks written for medic in a project that runs no medic."""
    for key in ("checks", "probes", "freshness"):
        entries = level.table(config, "medic").get(key)
        names = [str(entry.get("name", "unnamed")) for entry in entries if isinstance(entry, dict)] \
            if isinstance(entries, list) else []
        if names:
            yield "check", f"[[medic.{key}]]", (f"no medic job is scheduled, so nothing runs {', '.join(names)}. "
                                                "Schedule medic, or remove the entries.")


JOB = re.compile(r"([^\s<>]+)/agents/(?:design|build|release|medic|scribe)/runner\.sh(?:</string>\s*<string>|\s+)"
                 r"--project(?:</string>\s*<string>|\s+)(.*?)(?:</string>|\s+--|$)", re.M)
JOB_VARIABLES = {"QUARTET_NOTIFY_CMD": "its alerts reach nobody", "QUARTET_EVENTS_DIR": "its events are kept apart"}


def silent_jobs(project: Path, jobs: list[Path]):
    """An enabled crew job that cannot report, although another project's job from the same checkout can."""
    able = defaultdict(set)  # checkout -> the variables other projects' jobs carry
    for manifest in {file for job in jobs for file in job.parent.iterdir() if file.suffix in (".service", ".plist")}:
        text = read(manifest) if os.access(manifest, os.R_OK) else ""
        found = JOB.search(text)
        if found and Path(found[2]).resolve() != project:
            able[os.path.realpath(found[1])].update(name for name in JOB_VARIABLES if name in text)
    for job in jobs:
        found = JOB.search(read(job))
        # A drop-in or the user's session may set it. An EnvironmentFile is never opened here.
        text = "\n".join(map(read, (job, *Path(f"{job}.d").glob("*.conf"), job.parents[1] / "user.conf",
                                    *(job.parents[2] / "environment.d").glob("*.conf"))))
        lost = [name for name in JOB_VARIABLES
                if name not in text and found and name in able[os.path.realpath(found[1])]]
        if lost and "EnvironmentFile" not in text:
            yield "unit env", job.stem, (f"has no {' or '.join(lost)}, which other projects' jobs from this checkout "
                                         f"have, so {' and '.join(JOB_VARIABLES[name] for name in lost)}. "
                                         f"Export {'them' if len(lost) > 1 else 'it'} and run install.sh again.")


# ---- path --------------------------------------------------------------------

# A script at the start of a command, or the first thing an interpreter is given.
RUNS_SCRIPT = re.compile(
    r"\s*(?:\w+=\S*\s+)*(?:(?:npx|exec|env|time|uv run|poetry run|pipenv run|timeout \S+)\s+)*"
    r"((?:\S*/)?(?:bash|sh|zsh|python[\d.]*|node|tsx|ts-node|bun|deno run|ruby|perl|bats)\s+(?:-\w+\s+)*)?"
    rf"[\"']?((?:[\w.-]+/)*[\w.-]+{SCRIPT})[\"']?(?:\s|$)")


def missing_scripts(project: Path, config: dict):
    """A script of this repository that the config names and nobody has."""
    missing = {}
    for table, key, command in commands(config):
        # After `cd` a path means something else, and a script that is tested for may be absent.
        if re.search(r"\b(?:cd|pushd)\s|(?:\btest|\[)\s+(?:!\s+)?-", command):
            continue
        for part in re.split(r"&&|\|\||[;|&\n()]", command):
            found = RUNS_SCRIPT.match(part)
            # Without an interpreter, a bare name is a command on the PATH.
            script = os.path.normpath(found[2]) if found and (found[1] or "/" in found[2]) else ".."
            if not script.startswith("..") and not (project / script).exists():
                missing.setdefault(script, f"{table} {key}")
    # An ignored script may be a build product that is not built yet.
    ignored = git_ignored(project, list(missing)) if missing else set()
    for script, where in missing.items():
        if script not in ignored:
            yield "path", script, f"{where} names it, but the file does not exist. Fix the path, or remove the key."


# ---- gates -------------------------------------------------------------------

def template_gates(project: Path):
    """A gates.md nobody filled in. Install writes the template, so its first day is free."""
    path = project / ".agents/gates.md"
    text = re.sub(r"(?ms)^### .*APPLIES: no\b.*?(?=^#|\Z)", "", read(path))  # nothing to fill in there
    left = re.findall(r"^#+ .*APPLIES: yes / no\s*$|^\|.*`<e\.g\. ", text, re.M)
    if left and time.time() - path.stat().st_mtime > 86400:
        yield "gates", ".agents/gates.md", (f"still has {len(left)} unanswered template lines. Write the project's own "
                                            "commands, and say yes or no for each gate class.")


# ---- orphan tests ------------------------------------------------------------

# For each kind: the file name, what a real test holds, and the commands that run that kind.
KINDS = {
    "bats": (r"\.bats$", r"@test\b", r"bats"),
    "python": (r"(^|/)(test_[^/]*|[^/]*_test)\.py$", r"def test|TestCase",
               r"(?:pytest|unittest)(?:\.main)?|py\.test|(?:[\w.]*Loader)?\.discover|nose2|nosetests|tox|nox|poe|hatch|pdm|"
               r"(?:manage|setup)\.py test"),
    "js": (r"\.(test|spec)\.[cm]?[jt]sx?$", r"\b(test|it|describe)\b",
           r"vitest|jest|mocha|ava|karma|cypress|jasmine|tap|qunit|turbo|nx|lerna|--test|node:test|"
           r"(?:playwright|ng|bun|deno|react-scripts) test"),
}
RUNNERS = {kind: re.compile(rf"(?:^|[\s/])(?:{runs})(?=[\s/]|$)") for kind, (_, _, runs) in KINDS.items()}
ANY_RUNNER = re.compile(rf"(?<![\w.-])(?:{'|'.join(runs for _, _, runs in KINDS.values())})(?![\w-])")
TEST_NAME = r"test_|_test\b|\.(?:test|spec)\.|\.bats\b"
TEST_WORD = re.compile(rf"(?<![\w./*?$:{{}}-])[\w./*?$:{{}}-]*(?:{TEST_NAME})[\w./*?$:{{}}-]*")
SCRIPT_WORD = re.compile(rf"\S[ \t]+[\"']?(?<![\w./${{}}-])([\w./${{}}-]+{SCRIPT})(?![\w/])")
# An option that skips or filters tests, or names a file to write, with its value.
NOT_A_TARGET = re.compile(r"""(?<=\s)(?:--[\w.-]*(?:ignore|exclude|deselect|config|name|filter|grep|xml|file|html|"""
                          r"""collectCoverageFrom)[\w-]*|-[kgfcp]|\d?>>?)[ =]*(?:"[^"]*"|'[^']*'|[^\s"']+)""", re.I)
# Test files that are data, or somebody else's.
NOT_OURS = re.compile(r"(^|/)(vendor(ed)?|third[_-]party|external|node_modules|dist|_*fixtures?_*|testdata|"
                      r"examples?|samples?|templates?)/")
# CI, build recipes and git hooks: files that exist to run commands.
RECIPE = re.compile(r"^(?!.*lock\.ya?ml$)(\.[^/]+/.*|[^/]+)\.ya?ml$|^\.(githooks|husky)/|\.mk$|"
                    r"(^|/)([Mm]akefile|GNUmakefile|\.?[Jj]ustfile|Jenkinsfile|Rakefile|Dockerfile[^/]*|tox\.ini|noxfile\.py)$")
# Somebody else's workflow or test step, a CI include, or a task runner this file cannot read: may run anything.
UNKNOWN = re.compile(r"\buses:\s*[\"']?(?![\s.\"'])\S*?(?:/\.github/workflows/|(?<![a-z])(?:py)?test|cypress|jest|playwright)|"
                     r"^(?:orbs|include):|"
                     r"(?<![\w.-])(?:bazel|pants|mise|invoke|inv|task|earthly|gulp|grunt|pixi|moon|rush|nix)"
                     r"(?:[ \t]+[\w=./:-]+){0,3}?[ \t]+[\w+./:-]*\b(?:tests?|check)\b", re.M)
# A comment runs nothing, and a very long line is a bundle.
NOT_A_COMMAND = re.compile(r"^(?:[ \t]*(?:#|//).*|.{5000,})$", re.M)
LOOP = re.compile(r"\bfor \w+ in [^;\n]+")
CODE_IN_PROMPT = re.compile(r"```[^\n]*\n(.*?)```|`([^`]+)`", re.S)
# Words worth a look in other code, for git grep.
HINTS = ("test_", "_test.", ".test.", ".spec.", "bats", "pytest", "unittest", "vitest", "jest", "mocha", "--test",
         "playwright test")


class Tests:
    """The project's test files, and which of them some command reaches."""

    def __init__(self, tracked: dict):
        self.kind = {file: kind for file, mode in tracked.items() if mode != "120000" and not NOT_OURS.search(file)
                     for kind, (name, _, _) in KINDS.items() if re.search(name, file)}
        self.named = defaultdict(set)  # "test_api.py" and "test_api" -> the files called that
        for file in self.kind:
            name = os.path.basename(file)
            self.named[name].add(file)
            self.named[name.rsplit(".", 1)[0]].add(file)
        self.reached = set()

    def credit(self, text: str, starts=(".",), bare: str | None = None, sure: bool = False, anywhere: bool = False):
        """Mark the tests that the commands in this text run or name.

        starts: the folders its paths may start from; anywhere: they may start in any folder.
        bare: what a runner without a path covers. sure: these commands do run.
        """
        for word in set(TEST_WORD.findall(text)):
            word = re.sub(r"^(\$\{?\w+\}?/)?(\.*/)*", "", word.split("::")[0].strip(":"))
            name = os.path.basename(word)
            if (sure or bare) and (re.search(r"[*?]", word) or re.match(r"[._]", name) or name.endswith("_")):
                # A pattern, or the part that many names share: "test_*.py", ".test.mjs", "test_".
                part = re.escape(word).replace(r"\*\*/", "(.*/)?").replace(r"\*", ".*").replace(r"\?", ".")
                self.reached.update(filter(re.compile(part).search, self.kind))
            for spelling in (name, *name.split(".")):  # "package.test_api" names test_api.py
                self.reached |= self.named.get(spelling, set())
        if ANY_RUNNER.search(text):
            for command in re.split(r"&&|\|\||[;|\n]", text):
                self.credit_runner(command, starts, bare, sure, anywhere)

    def credit_runner(self, command: str, starts, bare: str | None, sure: bool, anywhere: bool):
        """Mark the tests in the folders that one command gives its test runner."""
        command = NOT_A_TARGET.sub(" ", command)
        plain = re.sub(r"[\"'`(),\[\]]", " ", command)
        for kind, found in ((kind, found) for kind, runner in RUNNERS.items() for found in runner.finditer(plain)):
            if re.search(r"\binstall\b[^\"'`]*$", command[:found.start()]):
                continue
            files = [file for file, of in self.kind.items() if of == kind]
            words = plain[found.end():].split()
            unclear = "$" in plain[found.end():]
            limited = unclear or any(re.search(TEST_NAME, word) for word in words)
            for before, word in zip(["", *words], words):
                word = re.sub(r"^\$\{?\w+\}?/", "", word).rstrip("/")
                if word.startswith("-") or word in ("", "run", "watch", "discover"):
                    continue
                places = tuple(os.path.normpath(os.path.join(start, word, "x"))[:-1] for start in starts)
                loose = anywhere or kind == "js"
                inside = {file for file in files if file.startswith(places) or loose and f"/{word}/" in f"/{file}"}
                if inside and kind == "js":  # its runners take any part of a path
                    inside = {file for file in files if word in file}
                self.reached |= inside
                # After "-k" or "--option" the word may be a value, so it does not narrow the run.
                limited = limited or inside and not re.match(r"--[^=]+$|-[kmncogtfjpW]$", before)
            if bare and (not limited or sure and unclear):
                self.reached.update(file for file in files if bare == "." or file.startswith(bare + "/"))

    def credit_folders(self, text: str, starts):
        """Mark the tests in each test folder this script names as a whole: it may run them in its own way."""
        text = re.sub(r"[\"']\s*[,/]\s*[\"']", "/", text)  # join("tests", "data.json") names a file
        for word in set(re.findall(r"(?<=[\"'])[\w./-]*\w/?(?=[\"'])|(?<![\w.])[\w./-]*\w/(?=[*$\s])", text)):
            if re.search(r"test|spec|e2e", word):
                places = tuple(os.path.normpath(os.path.join(start, word, "x"))[:-1] for start in starts)
                self.reached.update(file for file in self.kind if file.startswith(places))


def package_scripts(text: str) -> str:
    try:
        scripts = {name: str(command) for name, command in json.loads(text)["scripts"].items()}
    except (AttributeError, KeyError, TypeError, ValueError):
        return ""
    # A test script in a form unknown here may run anything in its package.
    unknown = ["mocha" for name, command in scripts.items() if "test" in name + command
               and not ANY_RUNNER.search(command) and "no test specified" not in command]
    return "\n".join([*scripts.values(), *unknown])


def prompt_commands(text: str) -> str:
    """The code in a prompt, then the runners and tests its prose names, each on its own line."""
    code = [block or span.replace("\n", " ") for block, span in CODE_IN_PROMPT.findall(text)]
    prose = CODE_IN_PROMPT.sub(" ", text)
    return "\n".join([*code, *ANY_RUNNER.findall(prose), *TEST_WORD.findall(prose)])


def every_string(value) -> list[str]:
    if isinstance(value, str):
        return [value]
    inner = value.values() if isinstance(value, dict) else value if isinstance(value, list) else ()
    return [text for item in inner for text in every_string(item)]


def orphan_tests(project: Path, config: dict, tracked: dict):
    """Test files that no CI workflow, package script, gate file or configured command reaches."""
    tests = Tests(tracked)
    if not tests.kind or not (project / ".git").exists():  # inside a larger repository, CI is out of sight
        return
    queue = []  # (text, folder it runs in, folder a bare runner covers)
    for file in tracked:
        folder = os.path.dirname(file) or "."
        if os.path.basename(file) == "package.json":
            queue.append((package_scripts(read(project / file)), folder, folder))
        elif RECIPE.search(file):
            queue.append((read(project / file), folder, "."))
    queue += [(prompt_commands(text), ".", ".") for text in prompts(project)]
    known = [command for _, _, command in commands(config)]
    if "release" in config and "test_cmd" not in level.table(config, "release"):
        known.append("npx vitest run")  # what release runs when nothing else is set
    queue.append(("\n".join(known), ".", "."))
    queue.append((prompt_commands("\n".join(text for text in every_string(config) if text not in known)), ".", "."))

    given, seen = len(queue), set(tests.kind)
    executable = [file for file, mode in tracked.items()
                  if mode == "100755" and re.search(rf"(^|/)[^/.]+$|{SCRIPT}$", file)]
    for position, (text, folder, bare) in enumerate(queue):  # grows: a script that a command runs is read too
        text = NOT_A_COMMAND.sub("", re.sub(r"\\\n\s*", " ", text))
        if UNKNOWN.search(text):
            return
        starts = {bare, folder}
        starts |= {os.path.join(start, move) for start in starts for move in
                   re.findall(r"(?:\bcd|working-directory:|\s-C|--prefix)\s+[\"']?(?:\$\{?\w+\}?/)?([\w./-]+)", text)}
        tests.credit(text, starts, bare, sure=True, anywhere=bool(re.search(r"\bcd\s+[\"']?\$", text)))
        if not ANY_RUNNER.search(text):
            tests.credit_folders("\n".join(re.findall(LOOP, text)) if position < given else text, starts)
        words = {re.sub(r"^\$\{?\w+\}?/", "", word) for word in SCRIPT_WORD.findall(text)}
        words |= {module.replace(".", "/") + end for module in re.findall(r"\s-m[ \t]+([\w.]+)", text)
                  for end in (".py", "/__main__.py")}
        called = {os.path.normpath(os.path.join(start, word)) for word in words for start in starts}
        called |= {file for file in executable if file in text or f"/{os.path.basename(file)}" in text}
        for script in sorted(called & tracked.keys() - seen):
            seen.add(script)
            if ".config." not in script:  # a test runner's settings, not a run
                queue.append((read(project / script), os.path.dirname(script) or ".", "."))

    if tests.kind.keys() - tests.reached:
        # Last chance: other code that names one, such as a test that starts another suite.
        hints = [arg for hint in HINTS for arg in ("-e", hint)]
        for line in git(project, "grep", "-IF", *hints, "--", *CODE_FILES, ok=(0, 1)).splitlines():
            file, _, text = line.partition(":")
            if NOT_A_COMMAND.match(text) or re.match(r"\s*(import|from)\b", text):
                continue
            itself = file in tests.kind and file not in tests.reached
            shell = re.search(r"(?<!lock)\.(sh|bash|ya?ml)$", file) and not re.search(r"(^|/)tests?/", file)
            tests.credit(text, bare="." if shell else None, anywhere=True)
            if itself:
                tests.reached.discard(file)

    orphans = [file for file, kind in tests.kind.items()
               if file not in tests.reached and re.search(KINDS[kind][1], read(project / file))]
    total, missed = (Counter(str(up) for file in files for up in PurePosixPath(file).parents)
                     for files in (tests.kind, orphans))
    groups = defaultdict(list)
    for file in orphans:  # name the highest folder in which nothing runs, once
        folder, *above = map(str, PurePosixPath(file).parents)
        for up in above[:-1]:
            if missed[up] < total[up]:
                break
            folder = up
        groups[folder].append(file)
    for files in groups.values():
        folder = os.path.commonpath([os.path.dirname(file) for file in files]) or "."
        names = [os.path.relpath(file, folder) for file in files]
        more = f" and {len(names) - 3} more" if len(names) > 3 else ""
        yield "orphan tests", folder, (f"{len(names)} of {total[folder]} test files here are run by no CI workflow, package "
                                       f"script, gate file or configured command: {', '.join(names[:3])}{more}. "
                                       "Add them to one, or delete them.")


# ---- config ------------------------------------------------------------------

def unread_keys(project: Path, config: dict):
    """A key in a Shipyard section whose name is in no Shipyard code or prompt."""
    tables = defaultdict(dict)
    for table, key, _ in settings(config, SECTIONS):
        tables[key][table] = True
    files = [file for folder in ("agents", "dashboard", "scripts", "skills") for file in (SHIPYARD / folder).rglob("*")
             if file.is_file() and not {"tests", "__pycache__"} & set(file.relative_to(SHIPYARD).parts)]
    readers = "\n".join([*(file.read_text(errors="replace") for file in (SHIPYARD / "install.sh", *files)),
                         *prompts(project)])
    unread = [key for key in tables if key not in readers]
    if unread:  # the project's own scripts may read a key of their own
        mine = git(project, "grep", "-hoIF", *(arg for key in unread for arg in ("-e", key)),
                   "--", *CODE_FILES, ok=(0, 1))
        unread = [key for key in unread if key not in mine]
    for key in unread:
        for table in tables[key]:
            yield "config", f"{table} {key}", ("no Shipyard code or prompt names this key, so nothing enforces it. "
                                               "Correct its spelling, name it in the role's prompt, or remove it.")


# ------------------------------------------------------------------------------

def audit(project: Path, roles: str | None, jobs: list[str]) -> list[str]:
    config = level.load(str(project / ".agents/config.toml"))
    ignore = level.table(config, "doctor").get("ignore", [])
    if not isinstance(ignore, list) or strings(ignore) != ignore:
        raise CannotRun('[doctor] ignore must be a list of findings, such as ["fence: src/old/**"]')
    fenced = level.table(config, "build")
    try:
        entries = (entry.partition("\t") for entry in git(project, "ls-files", "-sz").split("\0") if entry)
        tracked = {path: info.split()[0] for info, _, path in entries}
    except CannotRun as error:
        # Outside git nothing is tracked, and only a fence needs that to be known.
        if "not a git repository" not in str(error) or fenced.get("forbidden_paths") or fenced.get("in_scope_paths"):
            raise
        tracked = {}
    found = [*stale_fences(project, config, tracked), *missing_scripts(project, config), *template_gates(project),
             *orphan_tests(project, config, tracked), *unread_keys(project, config)]
    skipped = ()
    if roles is None:
        skipped = ("check", "unit env")
        print("gate-audit: skipped the check and unit env checks, because no jobs were passed in. "
              "Run install.sh --doctor to include them.", file=sys.stderr)
    else:
        found += silent_jobs(project, [Path(job) for job in jobs])
        found += unscheduled_checks(config) if "medic" not in roles.split() else ()
    lines, used = [], set()
    for kind, subject, detail in found:
        silenced = {f"{kind}: {subject}", f"{kind}: {subject} — {detail}"} & set(ignore)
        used |= silenced
        if not silenced:
            lines.append(f"{kind}: {subject} — {detail}")
    return lines + [f"ignore: {text} — this [doctor] ignore entry matches no finding. Remove it, or fix its text."
                    for text in ignore if text not in used and text.partition(":")[0] not in skipped]


def main() -> int:
    parser = argparse.ArgumentParser(description="Find gates that exist on paper but check nothing.")
    parser.add_argument("--project", required=True)
    parser.add_argument("--roles")
    parser.add_argument("--job", action="append", default=[])
    args = parser.parse_args()
    sys.stdout.reconfigure(encoding="utf-8", errors="backslashreplace")
    try:
        lines = audit(Path(args.project).resolve(), args.roles, args.job)
    except Exception as error:  # a crash would exit 1, which means findings
        kind = "" if isinstance(error, CannotRun) else f"{type(error).__name__}: "
        print(f"gate-audit: {kind}{error}", file=sys.stderr)
        return 2
    print("\n".join(lines), end="\n" if lines else "")
    return 1 if lines else 0


if __name__ == "__main__":
    sys.exit(main())
