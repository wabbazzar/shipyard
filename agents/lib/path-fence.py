#!/usr/bin/env python3
"""path-fence.py: did a branch stay inside the paths its project lets the crew change?

Lists every file the branch changes since it left the base and compares it with
[build] forbidden_paths and in_scope_paths. A rename counts under its old and
its new name, and a deletion counts. Always outside are .agents/config.toml, where
the fence itself lives, and the gate script and workflow that judge the branch.

Usage:
  path-fence.py --base REF --head REF [--repo DIR] [--config FILE] [--allow PATH]...
  path-fence.py --explain [--base REF] [...]    print the rules in words, for a prompt

--config FILE  the project's config; default <repo>/.agents/config.toml. "-"
               reads it as JSON from stdin, the form the runners hold it in.
               The config committed at the base counts as well: a file must be
               inside both, so a checkout that is behind cannot loosen the fence.
--allow PATH   one more file that is in scope. forbidden_paths still wins.

Exit: 0 inside, 1 outside (one line per file on stdout), 2 cannot tell.
"""
from __future__ import annotations

import argparse
import fnmatch
import json
import os
import re
import subprocess
import sys

CONFIG = ".agents/config.toml"
GATES = ("scripts/shipyard-gates.py", ".github/workflows/shipyard-gates.yml")
HOW_TO_READ = (
    "A pattern without a slash means that name in any folder; one with a slash starts at the top "
    "of the repository. * and ? stay inside one name, ** crosses folders, everything else is "
    "literal. A pattern that names a folder covers everything in it.")


def names(pattern: object) -> list[str]:
    """The pattern as folder and file names. Refuses syntax that would silently match nothing."""
    if not isinstance(pattern, str):
        raise ValueError(f"{pattern!r} is not text")
    parts = [part for part in pattern.split("/") if part not in ("", ".")]
    if pattern != pattern.strip() or not parts or ".." in parts:
        raise ValueError(f"{pattern!r} is empty, has spaces around it or leaves the repository")
    if re.search(r"[\\{}]|^!", pattern) or any("**" in part and part != "**" for part in parts):
        raise ValueError(f"{pattern!r} uses {{}}, !, \\ or ** inside a name; write one plain pattern "
                         "per line, such as src/lib/** or src/**/*.js")
    return parts if "/" in pattern else ["**", *parts]


def covers(pattern: list[str], path: list[str]) -> bool:
    """True when the pattern names the path or a folder above it."""
    if not pattern:
        return True
    if pattern[0] == "**":
        return any(covers(pattern[1:], path[i:]) for i in range(len(path) + 1))
    return (bool(path) and fnmatch.fnmatchcase(path[0], pattern[0].replace("[", "[[]"))
            and covers(pattern[1:], path[1:]))


def matches(pattern: str, path: str) -> bool:
    return covers(names(pattern), path.split("/"))


def replaces_folder(pattern: str, path: str, hides: bool) -> bool:
    """True for a file where the pattern needs a folder, such as `server` for server/data/**.

    A wildcard fits any name, so there the file must also hide what a folder could hold (a
    link does): server/app.py is an ordinary file, whatever server/*/build/** forbids."""
    parts, folder = path.split("/"), names(pattern)
    if folder[:len(parts)] == parts:
        return True
    if "**" in folder:
        folder = folder[:folder.index("**")]  # from there on any folder fits
    return hides and bool(folder) and all(covers([name], [part]) for name, part in zip(folder, parts))


def rules(config: object, where: str) -> tuple[list[str], list[str]]:
    """(forbidden_paths, in_scope_paths), checked. An empty in_scope_paths sets no limit."""
    build = config.get("build", {}) if isinstance(config, dict) else None
    if not isinstance(build, dict):
        raise ValueError(f"{where}: [build] is not a table")
    found = []
    for key in ("forbidden_paths", "in_scope_paths"):
        value = build.get(key, [])
        if not isinstance(value, list):
            raise ValueError(f"{where}: [build] {key} must be a list of patterns")
        for pattern in value:
            try:
                names(pattern)
            except ValueError as error:
                raise ValueError(f"{where}: [build] {key}: {error}") from None
        found.append(value)
    return found[0], found[1]


def git(repo: str, *args: str) -> bytes:
    # A push sends the real commits, so local edits to history must not count.
    run = subprocess.run(["git", "-C", repo, *args], capture_output=True,
                         env=dict(os.environ, GIT_NO_REPLACE_OBJECTS="1", GIT_GRAFT_FILE=os.devnull))
    if run.returncode:
        raise ValueError(f"git {args[0]} failed: {os.fsdecode(run.stderr).strip() or 'no message'}")
    return run.stdout


def commit(repo: str, ref: str) -> str:
    return git(repo, "rev-parse", "--verify", ref + "^{commit}").decode().strip()


def fences(args: argparse.Namespace) -> list[tuple[list[str], list[str]]]:
    """The rules in the caller's config, then those committed at the base."""
    try:
        import tomllib
    except ImportError:
        import tomli as tomllib  # Python before 3.11
    if args.config == "-":
        found = [rules(json.load(sys.stdin), "project config")]
    else:
        path = args.config or os.path.join(args.repo, CONFIG)
        with open(path, "rb") as handle:
            found = [rules(tomllib.load(handle), path)]
    if args.base and git(args.repo, "ls-tree", args.base, "--", CONFIG).startswith(b"100"):
        committed = git(args.repo, "show", f"{args.base}:{CONFIG}").decode()
        found.append(rules(tomllib.loads(committed), f"{CONFIG} at {args.base}"))
    return found


def protected_files(repo: str) -> list[str]:
    """The config and the gate files, and the files behind them when they are links."""
    top, files = os.path.realpath(repo), (CONFIG, *GATES)
    real = [os.path.relpath(os.path.realpath(os.path.join(repo, file)), top) for file in files]
    return ["/" + file for file in dict.fromkeys([*files, *real]) if not file.startswith("..")]


def explain(limits: list[tuple[list[str], list[str]]], allow: list[str]) -> str:
    lines = ["Never change:", f"  {CONFIG} (these rules live there)", *(f"  {file} (it checks your work)" for file in GATES)]
    lines += [f"  {pattern}" for pattern in dict.fromkeys(p for forbidden, _ in limits for p in forbidden)]
    for scope in dict.fromkeys(tuple(scope) for _, scope in limits if scope):
        lines += ["Change nothing outside:", *(f"  {pattern}" for pattern in (*scope, *allow))]
    return "\n".join([*lines, HOW_TO_READ])


def outside(path: str, hides: bool, limits: list[tuple[list[str], list[str]]], protected: list[str],
            allow: list[str]) -> str:
    """Why this path may not change, or "" when it may."""
    if any(matches(p, path) or replaces_folder(p, path, hides) for p in protected):
        return "no build may change this"
    for forbidden, scope in limits:
        for pattern in forbidden:
            if matches(pattern, path) or replaces_folder(pattern, path, hides):
                return f"forbidden_paths has {pattern}"
        if scope and path not in allow and not any(matches(pattern, path) for pattern in scope):
            return "not in in_scope_paths"
    return ""


def run(args: argparse.Namespace) -> int:
    if git(args.repo, "rev-parse", "--show-prefix").strip():
        raise ValueError(f"{args.repo} is not the top folder of its repository")
    limits = fences(args)
    if args.explain:
        print(explain(limits, args.allow))
        return 0
    base, head = commit(args.repo, args.base), commit(args.repo, args.head)
    fork = git(args.repo, "merge-base", base, head).decode().strip()
    # ":<old mode> <new mode> <old id> <new id> <kind>", then the path
    changed = git(args.repo, "diff-tree", "-r", "-z", "--no-renames", "--ignore-submodules=none", fork, head).split(b"\0")
    paths = {os.fsdecode(path): fields.split()[1] for fields, path in zip(changed[::2], changed[1::2])}
    folders = {path[:i] for path in paths for i, char in enumerate(path) if char == "/"}
    protected = protected_files(args.repo)
    found = []
    for path, mode in paths.items():
        # A link, a submodule, or a file where a folder was.
        hides = mode in (b"120000", b"160000") or (path in folders and mode != b"000000")
        if why := outside(path, hides, limits, protected, args.allow):
            found.append((path, why))
    for path, why in found:
        print(f"{path if path.isprintable() else ascii(path)[1:-1]}: {why}")
    if not found:
        print(f"{len(paths)} changed file(s), all inside the path fence")
    return 1 if found else 0


def main(argv: list[str]) -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--base")
    parser.add_argument("--head")
    parser.add_argument("--repo", default=".")
    parser.add_argument("--config")
    parser.add_argument("--allow", action="append", default=[], metavar="PATH", type=os.path.normpath)
    parser.add_argument("--explain", action="store_true")
    args = parser.parse_args(argv)
    if not args.explain and not (args.base and args.head):
        parser.error("--base and --head are required")
    try:
        return run(args)
    except Exception as error:  # a crash would exit 1, which means "outside"
        print(f"path-fence: cannot tell: {error}", file=sys.stderr)
        return 2


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
