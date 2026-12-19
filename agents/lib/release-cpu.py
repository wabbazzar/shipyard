"""Inspect host CPU headroom. A named Linux release may narrow its own affinity."""
import json
import os
from pathlib import Path
import sys

try:
    import tomllib
except ImportError:
    import tomli as tomllib


def cpu_pressure():
    try:
        for line in Path("/proc/pressure/cpu").read_text().splitlines():
            if line.startswith("some "):
                return float(dict(pair.split("=") for pair in line.split()[1:])["avg60"])
    except (OSError, KeyError, ValueError):
        pass
    return None


def inspect(project, runner=None):
    path = Path.home() / ".config/shipyard/release-cpu.toml"
    with path.open("rb") as stream:
        policy = tomllib.load(stream)
    budget = policy.get("max_cpus")
    limit = policy.get("limit_projects", [])
    if (set(policy) - {"max_cpus", "limit_projects"} or type(budget) is not int or budget < 1
            or not isinstance(limit, list) or not all(isinstance(p, str) and p.strip() for p in limit)):
        raise ValueError("expected positive integer max_cpus and optional limit_projects list")
    selected = project in limit
    supported = hasattr(os, "sched_getaffinity") and hasattr(os, "sched_setaffinity")
    allowed = sorted(os.sched_getaffinity(0)) if supported else []
    available = len(allowed) if supported else os.cpu_count()
    effective = available
    action = "observe"
    if selected:
        if not supported:
            action = "unsupported"
        elif available <= budget:
            action = "within_budget"
        elif runner is None:
            action = "would_limit"
        else:
            # The shell execs this probe in a command substitution. Only that
            # dedicated runner may be changed, never an operator-supplied PID.
            if runner != os.getppid() or runner <= 1:
                raise ValueError("expected the invoking release runner")
            os.sched_setaffinity(runner, allowed[:budget])
            effective = len(os.sched_getaffinity(runner))
            action = "limited"
    return dict(max_cpus=budget, selected=selected, available_cpus=available,
                effective_cpus=effective, action=action, pressure_some_avg60=cpu_pressure())


if __name__ == "__main__":
    try:
        print(json.dumps(inspect(sys.argv[1], int(sys.argv[2]) if len(sys.argv) > 2 else None)))
    except (OSError, ValueError) as exc:
        sys.exit(f"release-cpu.toml: {exc}")
