#!/usr/bin/env python3
"""level.py: what a project's automation level allows, decided in one place.

`[install] level` in .agents/config.toml is the only dial. The installer, doctor
and the crew runners all ask this file, so no two of them can disagree about who
may commit or merge.

  0 guide   principles, skills and the gate file; nothing enforced or scheduled
  1 gates   + commit, CI and landing gates (not shipped yet: installs as 0)
  2 deploy  + verified deploys, drift alerts and rollback (not shipped yet: as 0)
  3 watch   + crew that watches and proposes (design, release, medic)
  4 build   + crew that opens pull requests (build, scribe); the owner merges code
  5 merge   + crew pull requests may merge when green

Unset: the policy is null and every consumer behaves as it did before levels.

Usage:
  level.py effective --config FILE   the config as JSON with the level applied
  level.py policy    --config FILE   the policy as JSON, or null when unset
  level.py check     --config FILE   one line per key that contradicts the level
  level.py set N     --config FILE   write [install] level and change nothing else
--level N answers for that level instead of the one in the file. With --dry-run,
set only checks that the file can take the edit.

Exit: 0 ok, 1 a contradiction was found (check), 2 bad invocation or level.
"""
from __future__ import annotations

import json
import re
import sys
from pathlib import Path

NAMES = ("guide", "gates", "deploy", "watch", "build", "merge")
WATCH_ROLES = ["design", "release", "medic"]
ALL_ROLES = ["design", "build", "release", "medic", "scribe"]


class LevelError(ValueError):
    pass


def table(config: dict, name: str) -> dict:
    value = config.get(name)
    return value if isinstance(value, dict) else {}


def level_of(config: dict) -> int | None:
    if "level" not in table(config, "install"):
        return None
    value = config["install"]["level"]
    # bool is an int in Python: `level = true` must not read as level 1.
    if isinstance(value, bool) or not isinstance(value, int) or not 0 <= value < len(NAMES):
        raise LevelError(f"[install] level must be a whole number from 0 to {len(NAMES) - 1}, not {value!r}")
    return value


def crew_of(config: dict, level: int) -> list[str]:
    """The roles this project runs: what the level allows, narrowed by [install] agents."""
    allowed = [] if level < 3 else WATCH_ROLES if level == 3 else ALL_ROLES
    chosen = table(config, "install").get("agents")
    if chosen is None:
        return list(allowed)
    if not isinstance(chosen, list) or any(role not in ALL_ROLES for role in chosen):
        raise LevelError(f"[install] agents must be a list of {', '.join(ALL_ROLES)}")
    return [role for role in allowed if role in chosen]


def policy(config: dict) -> dict | None:
    level = level_of(config)
    if level is None:
        return None
    return {
        "level": level,
        "name": NAMES[level],
        "roles": crew_of(config, level),
        "gates": level >= 1,
        "deploy": level >= 2,
        "crew_commits": level >= 4,
        "crew_prs": "none" if level < 4 else "hold" if level == 4 else "merge",
    }


def effective(config: dict) -> dict:
    """The config every runner reads: the level's answers written over the keys it owns."""
    rules = policy(config)
    if rules is None:
        return config
    result = dict(config, _shipyard_level=rules)
    result["medic"] = dict(table(config, "medic"), can_merge=rules["crew_prs"] == "merge")
    result["build"] = dict(table(config, "build"), allow_no_ci=False)
    if rules["crew_commits"]:
        result["scribe"] = {"publish": "pr", **table(config, "scribe")}
    return result


def contradictions(config: dict) -> list[str]:
    """Keys that answer the level's own questions with a different answer."""
    level = level_of(config)
    if level is None:
        if "agents" in table(config, "install"):
            return ["[install] agents is set, but it only narrows a level; add [install] level, or use --agents"]
        return []
    found = []
    can_merge = table(config, "medic").get("can_merge")
    if can_merge is True and level < 5:
        found.append(f"[medic] can_merge = true, but level {level} never merges crew pull requests; "
                     "remove can_merge or set level = 5")
    if can_merge is False and level == 5:
        found.append("[medic] can_merge = false, but level 5 merges crew pull requests when green; "
                     "remove can_merge or set level = 4")
    if table(config, "build").get("allow_no_ci") is True and level >= 1:
        found.append(f"[build] allow_no_ci = true, but level {level} needs CI on every change; remove allow_no_ci")
    if table(config, "shoulder").get("auto_wire") is True and "release" not in crew_of(config, level):
        found.append(f"[shoulder] auto_wire = true, but level {level} does not run release here; remove auto_wire")
    scribe = table(config, "scribe")
    publish = scribe.get("publish") or ("push" if scribe.get("auto_push") is True else None)
    if publish == "push" and level >= 4:
        found.append(f"[scribe] publishes straight to trunk, but level {level} sends crew work through "
                     'pull requests; set publish = "pr"')
    return found


try:
    import tomllib
except ImportError:
    import tomli as tomllib  # Python before 3.11


def load(path: str | Path) -> dict:
    with open(path, "rb") as handle:
        return tomllib.load(handle)


def parsed(text: str) -> dict | None:
    try:
        return tomllib.loads(text)
    except tomllib.TOMLDecodeError:
        return None


def with_level(text: str, level: int) -> str:
    """Set the key inside [install], adding the table when there is none."""
    newline = "\r\n" if "\r\n" in text else "\n"
    lines = text.splitlines(keepends=True)
    header = next((i for i, line in enumerate(lines) if re.match(r"\s*\[\s*install\s*\]\s*(#.*)?$", line)), None)
    if header is None:
        gap = "" if not text else newline if text.endswith("\n") else newline * 2
        return f"{text}{gap}[install]{newline}level = {level}{newline}"
    end = next((i for i in range(header + 1, len(lines)) if re.match(r"\s*\[", lines[i])), len(lines))
    for i in range(header + 1, end):
        if re.match(r"\s*level\s*=", lines[i]):
            comment = re.search(r"\s*#.*$", lines[i].rstrip("\r\n"))
            lines[i] = f"level = {level}{comment.group(0) if comment else ''}{newline}"
            return "".join(lines)
    if not lines[header].endswith("\n"):
        lines[header] += newline
    lines.insert(header + 1, f"level = {level}{newline}")
    return "".join(lines)


def set_level(path: str, level: int, dry_run: bool) -> None:
    level_of({"install": {"level": level}})
    target = Path(path).resolve()  # a linked config stays a link
    expected = load(target)
    expected["install"] = dict(table(expected, "install"), level=level)
    # Bytes, so that line endings survive.
    text = with_level(target.read_bytes().decode(), level)
    if parsed(text) != expected:
        raise LevelError(f"cannot add level = {level} to [install] without changing something else; edit it by hand")
    if dry_run:
        return
    scratch = target.with_name(target.name + ".level.tmp")
    try:
        scratch.write_bytes(text.encode())
        scratch.chmod(target.stat().st_mode & 0o777)
        scratch.replace(target)
    finally:
        scratch.unlink(missing_ok=True)


def main(argv: list[str]) -> int:
    if "-h" in argv or "--help" in argv:
        print(__doc__.strip())
        return 0
    try:
        command, rest = argv[0], argv[1:]
        path = rest[rest.index("--config") + 1]
        override = int(rest[rest.index("--level") + 1]) if "--level" in rest else None
        number = int(rest[0]) if command == "set" else None
        if command not in ("effective", "policy", "check", "set"):
            raise ValueError
    except (IndexError, ValueError):
        print("usage: level.py effective|policy|check|set N --config FILE [--level N]", file=sys.stderr)
        return 2
    try:
        if command == "set":
            set_level(path, number, dry_run="--dry-run" in rest)
            return 0
        config = load(path)
        if override is not None:
            config["install"] = dict(table(config, "install"), level=override)
        if command == "effective":
            print(json.dumps(effective(config)))
            return 0
        if command == "policy":
            print(json.dumps(policy(config)))
            return 0
        found = contradictions(config)
        print("\n".join(found), end="\n" if found else "")
        return 1 if found else 0
    except (LevelError, OSError, TypeError, ValueError) as error:
        print(f"{path}: {error}", file=sys.stderr)
        return 2


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
