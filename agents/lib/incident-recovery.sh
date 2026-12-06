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
# Evidence of a pass, either of:
#   * <result_dir>/<unit>-result.json with pass:true, not incomplete, and a
#     timestamp after the incident was first seen (crew units);
#   * .unit_last_pass[<unit>] in the state file after it (probes, freshness and
#     drift checks, which have no result file; the scan records their healthy
#     outcome).
# A unit merely absent from a scan proves nothing and resolves nothing. The
# cooldown itself is left in place, so a unit that fails again inside the
# window does not page a second time that day.

_incident_recovery_py() {
  python3 - "$@" <<'PY'
import json, os, sys, tempfile
from datetime import datetime, timedelta, timezone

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
        unit = unit or fallback
        for suffix in (".service", ".timer"):
            if unit.endswith(suffix):
                unit = unit[: -len(suffix)]
        if isinstance(iid, str) and iid and unit and iid not in tracked:
            tracked[iid] = {"unit": unit, "at": now}
            changed = True
    if changed:
        state["incident_units"] = tracked
        save(state)
    sys.exit(0)

result_dir = sys.argv[3]
passes = state.get("unit_last_pass") if isinstance(state.get("unit_last_pass"), dict) else {}
now = datetime.now(timezone.utc)
changed = False
for iid in sorted(tracked):
    entry = tracked[iid] if isinstance(tracked[iid], dict) else {}
    unit, seen = entry.get("unit"), parse_ts(entry.get("at"))
    if not unit or seen is None or now - seen > timedelta(days=30):
        del tracked[iid]
        changed = True
        continue
    candidates = [passes.get(unit)]
    result = load(os.path.join(result_dir, unit + "-result.json"), None)
    if isinstance(result, dict) and result.get("pass") is True and result.get("incomplete") is not True:
        candidates.append(result.get("timestamp"))
    newer = [value for value in candidates if parse_ts(value) and parse_ts(value) > seen]
    if newer:
        print("%s\t%s\t%s" % (iid, unit, max(newer, key=parse_ts)))
        del tracked[iid]
        changed = True
if changed:
    state["incident_units"] = tracked
    save(state)
PY
}

incident_recovered() { _incident_recovery_py recovered "$1" "$2"; }
incident_track() { _incident_recovery_py track "$1" "$2" "$3" "${4:-}"; }
