#!/usr/bin/env python3
"""level.py: what a project's automation level allows, decided in one place.

`[install] level` in .agents/config.toml is the only dial. The installer,
doctor, the crew runners and the landing watcher all ask this file, so no two
of them can disagree about who may commit or merge.

  0 guide   principles, skills and the gate file; nothing enforced or scheduled
  1 gates   + commit, CI and landing gates
  2 deploy  + verified deploys, drift alerts and rollback
  3 watch   + crew that watches and proposes (design, release, medic)
  4 build   + crew that opens pull requests (build, scribe); the owner merges code
  5 merge   + crew pull requests merge when green

Unset: the policy is null and every consumer behaves as it did before levels.

Usage:
  level.py effective --config FILE   the config as JSON with the level applied
  level.py policy    --config FILE   the policy as JSON, or null when unset
  level.py check     --config FILE   one line per key that contradicts the level
  level.py set N     --config FILE   write [install] level and change nothing else
--level N answers for that level instead of the one in the file.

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
    result = dict(config, policy=rules)
    result["medic"] = dict(table(config, "medic"), can_merge=rules["crew_prs"] == "merge")
    result["build"] = dict(table(config, "build"), allow_no_ci=False)
    if rules["crew_commits"]:
        result["scribe"] = {"publish": "pr", **table(config, "scribe")}
    return result


def contradictions(config: dict) -> list[str]:
    """Keys that answer the level's own questions with a different answer."""
    level = level_of(config)
    if level is None:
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
    if table(config, "shoulder").get("auto_wire") is True and level < 3:
        found.append(f"[shoulder] auto_wire = true, but level {level} runs no agents; remove auto_wire or set level = 3")
    scribe = table(config, "scribe")
    publish = scribe.get("publish") or ("push" if scribe.get("auto_push") is True else None)
    if publish == "push" and level >= 4:
        found.append(f"[scribe] publishes straight to trunk, but level {level} sends crew work through "
                     'pull requests; set publish = "pr"')
    return found


def load(path: str) -> dict:
    try:
        import tomllib
    except ImportError:
        import tomli as tomllib  # Python before 3.11
    with open(path, "rb") as handle:
        return tomllib.load(handle)


def with_level(text: str, level: int) -> str:
    """Set the key inside [install], adding the table when there is none."""
    lines = text.splitlines(keepends=True)
    header = next((i for i, line in enumerate(lines) if re.match(r"\s*\[install\]\s*(#.*)?$", line)), None)
    if header is None:
        gap = "" if not text else "\n" if text.endswith("\n") else "\n\n"
        return f"{text}{gap}[install]\nlevel = {level}\n"
    end = next((i for i in range(header + 1, len(lines)) if re.match(r"\s*\[", lines[i])), len(lines))
    for i in range(header + 1, end):
        if re.match(r"\s*level\s*=", lines[i]):
            comment = re.search(r"\s*#.*$", lines[i].rstrip("\n"))
            lines[i] = f"level = {level}{comment.group(0) if comment else ''}\n"
            return "".join(lines)
    if not lines[header].endswith("\n"):
        lines[header] += "\n"
    lines.insert(header + 1, f"level = {level}\n")
    return "".join(lines)


def set_level(path: str, level: int) -> None:
    level_of({"install": {"level": level}})
    target = Path(path)
    before = load(path)
    expected = json.loads(json.dumps(before, default=str))
    expected.setdefault("install", {})["level"] = level
    text = with_level(target.read_text(), level)
    scratch = target.with_name(target.name + ".level.tmp")
    scratch.write_text(text)
    try:
        after = json.loads(json.dumps(load(str(scratch)), default=str))
        if after != expected:
            raise LevelError(f"could not set the level in {path} without changing something else; edit it by hand")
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
            set_level(path, number)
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
