#!/bin/bash
# agents/lib/incident-recovery.sh — close an incident once its unit recovers.
#
# Medic freezes an incident for a cooldown window and, until now, nothing ever
# said it was over: a unit that failed at midnight and passed that evening
# still read as "frozen, waiting for the owner" until the window ran out.
#
# Source me from the medic runner, then on every scan:
#
#   incident_recovered <state_file> <result_dir>
#       prints "<incident_id>\t<unit>\t<passed_at>" for each tracked incident
#       whose unit has a finished pass NEWER than the incident, and stops
#       tracking it. The caller emits medic.incident.resolved via=unit_recovered.
#   incident_track <state_file> <incidents_file> <now_iso> [fallback_unit]
#       remembers which unit each current incident belongs to and when it was
#       first seen (state key .incident_units). Idempotent per incident id.
#
# Evidence of a pass:
#   * <result_dir>/<unit>-result.json with pass:true, not incomplete, and a
#     timestamp after the incident was first seen (crew units);
#   * .unit_last_pass[<unit>] in the state file after it (probes, freshness and
#     drift checks, which have no result file; the scan records their healthy
#     outcome).
#   * for a scheduler failure without a crew result, a later, successfully
#     completed invocation of that exact systemd user oneshot.
# A unit merely absent from a scan proves nothing and resolves nothing. The
# cooldown itself is left in place, so a unit that fails again inside the
# window does not page a second time that day.

_incident_recovery_py() {
  python3 - "$@" <<'PY'
import hashlib, json, os, subprocess, sys, tempfile
from datetime import datetime, timedelta, timezone
from functools import lru_cache

mode, state_file = sys.argv[1], sys.argv[2]


def load(path, default):
    try:
        with open(path) as handle:
            return json.load(handle)
    except Exception:
        return default


def parse_ts(value):
    if not isinstance(value, str) or not value:
        return None
    try:
        stamp = datetime.fromisoformat(value.replace("Z", "+00:00"))
    except ValueError:
        return None
    return stamp if stamp.tzinfo else stamp.replace(tzinfo=timezone.utc)


def save(state):
    directory = os.path.dirname(os.path.abspath(state_file))
    fd, tmp = tempfile.mkstemp(dir=directory, prefix=".medic-state.")
    with os.fdopen(fd, "w") as handle:
        json.dump(state, handle, indent=2)
    os.replace(tmp, state_file)


state = load(state_file, {})
if not isinstance(state, dict):
    sys.exit(0)
tracked = state.get("incident_units")
if not isinstance(tracked, dict):
    tracked = {}

if mode == "track":
    incidents, now, fallback = load(sys.argv[3], []), sys.argv[4], sys.argv[5]
    changed = False
    for incident in incidents if isinstance(incidents, list) else []:
        if not isinstance(incident, dict):
            continue
        iid = incident.get("incident_id")
        evidence = incident.get("evidence") if isinstance(incident.get("evidence"), dict) else {}
        unit = ""
        for key in ("check", "probe", "freshness_check", "unit"):
            name = (evidence.get(key) or {}).get("name") if isinstance(evidence.get(key), dict) else None
            if isinstance(name, str) and name:
                unit = name
                break
        post_run = not unit and bool(fallback)
        unit = unit or fallback
        for suffix in (".service", ".timer"):
            if unit.endswith(suffix):
                unit = unit[: -len(suffix)]
        if isinstance(iid, str) and iid and unit and iid not in tracked:
            tracked[iid] = {"unit": unit, "at": now}
            origin = evidence.get("unit")
            if (incident.get("source") == "systemd" and isinstance(origin, dict)
                    and origin.get("kind") == "systemd-failed"):
                tracked[iid]["kind"] = "systemd-failed"
            elif post_run:
                tracked[iid]["kind"] = "post-run"
            changed = True
    if changed:
        state["incident_units"] = tracked
        save(state)
    sys.exit(0)

def is_scheduler_failure(iid, entry, unit, seen):
    if "kind" in entry:
        return entry["kind"] == "systemd-failed"
    # Older scans persisted just the unit and time. Their deterministic ID
    # distinguishes them from a probe or drift check bearing the same name.
    for day in (seen.date(), (seen - timedelta(days=1)).date()):
        if hashlib.sha256(f"systemd-failed {unit} {day}".encode()).hexdigest() == iid:
            return True
    return False


@lru_cache(maxsize=None)
def oneshot_completion(unit):
    props = ("Id", "LoadState", "Type", "ActiveState", "SubState", "Result",
             "ExecMainCode", "ExecMainStatus", "ExecMainStartTimestamp", "ExecMainExitTimestamp")
    try:
        raw = subprocess.check_output(
            ["systemctl", "--user", "--timestamp=unix", "show", "--property=" + ",".join(props),
             "--", unit + ".service"], timeout=2, text=True, stderr=subprocess.DEVNULL)
        row = dict(line.split("=", 1) for line in raw.splitlines() if "=" in line)
        expected = {"Id": unit + ".service", "LoadState": "loaded", "Type": "oneshot",
                    "Result": "success", "ExecMainCode": "1", "ExecMainStatus": "0"}
        if any(row.get(k) != v for k, v in expected.items()):
            return None
        if (row.get("ActiveState"), row.get("SubState")) not in (("inactive", "dead"), ("active", "exited")):
            return None
        stamps = [row[k] for k in ("ExecMainStartTimestamp", "ExecMainExitTimestamp")]
        if not all(t.startswith("@") for t in stamps):
            return None
        return tuple(datetime.fromtimestamp(float(t[1:]), timezone.utc) for t in stamps)
    except (OSError, subprocess.SubprocessError, KeyError, OverflowError, ValueError):
        return None


def restore_post_run_names(project, events_dir):
    # Previous versions prefixed a qualified role a second time. Only the failed
    # job that supplied this episode is authoritative about its service name.
    by_day = {}
    for iid, entry in tracked.items():
        if not isinstance(entry, dict) or not isinstance(entry.get("unit"), str):
            continue
        unit, seen = entry["unit"], parse_ts(entry.get("at"))
        if (not project or not seen or now - seen > timedelta(days=30)
                or not unit.startswith(f"{project}-{project}-")):
            continue
        for day in (seen.date(), (seen - timedelta(days=1)).date()):
            by_day.setdefault(day, {})[iid] = unit[len(project) + 1:]
    repaired = False
    for day, suspects in by_day.items():
        suspects = {iid: svc for iid, svc in suspects.items() if tracked[iid]["unit"] != svc}
        if not suspects:
            continue
        try:
            with open(os.path.join(events_dir, f"{day}.jsonl"), "rb") as stream:
                for line in stream:
                    if b'"job.end"' not in line or b'"episode"' not in line:
                        continue
                    try:
                        row = json.loads(line)
                    except (ValueError, UnicodeError):
                        continue
                    if not isinstance(row, dict):
                        continue
                    iid = row.get("episode")
                    if (isinstance(iid, str) and iid in suspects and row.get("event") == "job.end"
                            and row.get("status") == "fail" and row.get("svc") == suspects[iid]
                            and row.get("role") in ("design", "build", "release", "medic", "scribe")):
                        tracked[iid]["unit"] = suspects.pop(iid)
                        tracked[iid]["kind"] = "post-run"
                        repaired = True
                        if not suspects:
                            break
        except OSError:
            continue
    return repaired


result_dir, project, events_dir = sys.argv[3:]
passes = state.get("unit_last_pass") if isinstance(state.get("unit_last_pass"), dict) else {}
now = datetime.now(timezone.utc)
changed = restore_post_run_names(project, events_dir)
for iid in sorted(tracked):
    entry = tracked[iid] if isinstance(tracked[iid], dict) else {}
    unit, seen = entry.get("unit"), parse_ts(entry.get("at"))
    if not unit or seen is None or now - seen > timedelta(days=30):
        del tracked[iid]
        changed = True
        continue
    scheduler_failure = is_scheduler_failure(iid, entry, unit, seen)
    candidates = [] if scheduler_failure or entry.get("kind") == "post-run" else [passes.get(unit)]
    result_path = os.path.join(result_dir, unit + "-result.json")
    result = load(result_path, None)
    if isinstance(result, dict) and result.get("pass") is True and result.get("incomplete") is not True:
        candidates.append(result.get("timestamp"))
    if scheduler_failure and not os.path.lexists(result_path):
        completed = oneshot_completion(unit)
        if completed and seen < completed[0] <= completed[1] <= now:
            candidates.append(completed[1].isoformat().replace("+00:00", "Z"))
    newer = [value for value in candidates if (stamp := parse_ts(value)) and seen < stamp <= now]
    if newer:
        print("%s\t%s\t%s" % (iid, unit, max(newer, key=parse_ts)))
        del tracked[iid]
        changed = True
if changed:
    state["incident_units"] = tracked
    save(state)
PY
}

incident_recovered() {
  _incident_recovery_py recovered "$1" "$2" "${PROJECT_NAME:-}" \
    "${QUARTET_EVENTS_DIR:-${QUARTET_DIR:-.}/data/events}"
}
incident_track() { _incident_recovery_py track "$1" "$2" "$3" "${4:-}"; }
