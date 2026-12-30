#!/usr/bin/env python3
"""Which release is this site? Prints its name when every file is that release's, on
disk and over HTTP, and nothing of another release can be reached.

whole.py WEBROOT URL BUILDS

BUILDS/<name>/ holds the files of each release, BUILDS/<name>.commit its commit (no
such file: the release has no stamp). Old content-hashed files may stay on disk, and so
may the folder in which a publish prepares its files: no page names either.
"""
import json
import sys
from pathlib import Path
from urllib.error import HTTPError
from urllib.parse import quote
from urllib.request import urlopen


def files_of(folder):
    return {str(p.relative_to(folder)): p for p in Path(folder).rglob("*") if p.is_file() or p.is_symlink()}


def served(url, path):
    try:
        with urlopen(url + quote("/" + path), timeout=10) as answer:
            return answer.read()
    except HTTPError as error:
        return f"HTTP {error.code}".encode()


def difference(webroot, url, build):
    """The first way in which the site is not this build, or ""."""
    want, have = files_of(build), files_of(webroot)
    note = Path(f"{build}.commit")
    if note.exists():
        for text in (have["version.json"].read_text() if "version.json" in have else "", served(url, "version.json")):
            try:
                commit = json.loads(text)["commit"]
            except ValueError:
                commit = None
            if commit != note.read_text().strip():
                return f"the stamp names {commit}"
        have.pop("version.json")
    for name, file in want.items():
        if name not in have or have[name].read_bytes() != file.read_bytes():
            return f"{name} differs on disk"
        if served(url, name) != file.read_bytes():
            return f"{name} differs over HTTP"
    if "index.html" in want and served(url, "") != want["index.html"].read_bytes():
        return "/ differs over HTTP"
    harmless = ("_app/immutable/", ".shipyard-publish/")
    extra = [name for name in have if name not in want and not name.startswith(harmless)]
    return f"left over: {', '.join(sorted(extra))}" if extra else ""


def release_of(webroot, url, builds):
    reasons = []
    for build in sorted(p for p in Path(builds).iterdir() if p.is_dir()):
        problem = difference(webroot, url, build)
        if not problem:
            return build.name
        reasons.append(f"not {build.name}: {problem}")
    return "mixed (" + "; ".join(reasons) + ")"


if __name__ == "__main__":
    print(release_of(*sys.argv[1:4]))
