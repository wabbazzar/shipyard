#!/bin/bash
# agents/lib/mentat-proposal.sh — shared design-loop proposal writer.
#
# The design runner (mentat) drafts proposals nightly from an LLM reply and
# merges them into <project>/<result_dir>/<project>-<designdisplay>-result.json.
# Medic (D-L15) writes an IMMEDIATE incident-repair proposal into the SAME
# file, deterministically (no model spend). To keep the schema + merge
# semantics identical across both writers, the deterministic single-proposal
# merge lives here.
#
# Proposal schema (one object in the result file's `proposals` array):
#   {id:"mentat:<project>:<8hex sha256(ts+title)>", type, title, rationale,
#    evidence, suggested_scope, severity, status:"open"}
# Result file shape: {ts, project, proposals:[...]}.

# mentat_merge_proposal <result_file> <project> <ts> <proposal_json> [decisions_file] [hold_hours] [last_pass_ts]
#
# Optional <decisions_file> (<project>/data/decisions.jsonl) lets dedup also
# match on `dedup_key`: a new proposal is a duplicate when an UNDECIDED open
# proposal already carries the same dedup_key. LLM-worded titles differ every
# run, so title-only dedup let one failing unit open 100+ proposals.
#
# Optional <hold_hours> (default 0 = off) extends dedup_key matching to a
# proposal the owner ALREADY decided: for that many hours after the verdict a
# same-key proposal is a duplicate. Without it a unit that is still red re-opens
# the identical repair on the very next scan, under a new id, while the approved
# fix is still being built (or right after the owner said no). The hold is for
# ONE continuous failure: pass <last_pass_ts> (the unit's last observed passing
# run) and a verdict older than that pass stops holding, so an issue that was
# fixed and then truly recurs surfaces at once.
#
# One open item per failing unit (work-item ledger). When the project keeps a
# ledger (<project>/data/work-items.jsonl, beside <decisions_file>) a same-key
# proposal is also a duplicate while the earlier one is still in flight:
# approved, ticketed, queued, building, blocked or failed. That covers the
# whole time a fix is being built, with no clock to tune. Every duplicate of a
# keyed proposal appends one `seen_again` event to that item, so a repeat
# failure is counted on the item instead of opening a new row.
#
# <proposal_json> is a compact JSON object supplying at least `title`; the
# recognized fields are type/title/rationale/evidence/suggested_scope/severity.
# Dedup is by title against proposals already in the result file. On a NEW
# proposal the merged file is (re)written and the assigned id is printed on
# stdout. On a duplicate (title already present) nothing is written and stdout
# is EMPTY. Exit non-zero only on a malformed proposal (no usable title).
mentat_merge_proposal() {
  local result_file="$1" project="$2" ts="$3" proposal_json="$4"
  RESULT_FILE="$result_file" PROJECT_NAME="$project" TS="$ts" PROPOSAL="$proposal_json" \
  DECISIONS_FILE="${5:-}" HOLD_HOURS="${6:-0}" LAST_PASS_TS="${7:-}" \
  python3 - <<'PY'
import os, sys, json, hashlib
from datetime import datetime, timedelta, timezone


def parse_ts(value):
    try:
        return datetime.fromisoformat(str(value).replace("Z", "+00:00")).astimezone(timezone.utc)
    except Exception:
        return None

result_file = os.environ["RESULT_FILE"]
project     = os.environ["PROJECT_NAME"]
ts          = os.environ["TS"]
try:
    incoming = json.loads(os.environ.get("PROPOSAL", ""))
except Exception:
    sys.exit(1)
if not isinstance(incoming, dict):
    sys.exit(1)

title = str(incoming.get("title", "")).strip()
if not title:
    sys.exit(1)

existing = []
if os.path.exists(result_file):
    try:
        with open(result_file) as f:
            existing = (json.load(f) or {}).get("proposals", []) or []
    except Exception:
        existing = []
dk = str(incoming.get("dedup_key", "")).strip()

# Dedup by title — an identical proposal is already on file. No write, no id.
# A keyed proposal describes a unit's CURRENT failure, so only a still-open
# row with that title is "the same one": a closed or decided row must not
# swallow a recurrence that happens to be worded identically.
df = os.environ.get("DECISIONS_FILE", "")
ledger = os.path.join(os.path.dirname(df), "work-items.jsonl") if df else ""


def ledger_states():
    """item id -> current coarse state, from the work-item ledger (if any)."""
    states = {}
    if not ledger or not os.path.exists(ledger):
        return states
    moves = {"proposed": "proposed", "approved": "approved", "denied": "denied",
             "superseded": "superseded", "ticketed": "ticketed", "queued": "queued",
             "build_started": "building", "shipped": "shipped", "failed": "failed",
             "blocked": "blocked", "reopened": "approved", "unblocked": "ticketed"}
    with open(ledger) as f:
        for line in f:
            try:
                ev = json.loads(line)
            except Exception:
                continue
            if ev.get("event") == "build_finished":
                ok = (ev.get("data") or {}).get("outcome") == "ok"
                states[ev.get("id")] = "ticketed" if ok else "failed"
            elif ev.get("event") in moves:
                states[ev.get("id")] = moves[ev["event"]]
    return states


def seen_again(pid):
    """Count this repeat on the item it duplicates; never fatal."""
    if not (dk and ledger and os.path.exists(ledger) and pid):
        return
    try:
        import fcntl
        with open(ledger, "a") as f:
            fcntl.flock(f, fcntl.LOCK_EX)
            f.write(json.dumps({"ts": ts, "id": pid, "event": "seen_again", "actor": "medic",
                                "data": {"title": title[:160]}},
                               separators=(",", ":"), sort_keys=True) + "\n")
    except Exception:
        pass


existing_titles = {p.get("title"): p.get("id") for p in existing
                   if not dk or p.get("status") == "open"}
if title in existing_titles:
    seen_again(existing_titles[title])
    sys.exit(0)

# Dedup by dedup_key against proposals the owner has not decided yet.
if dk:
    decided = {}
    in_flight = {i for i, st in ledger_states().items()
                 if st in ("approved", "ticketed", "queued", "building", "blocked", "failed")}
    if df and os.path.exists(df):
        with open(df) as f:
            for line in f:
                try:
                    d = json.loads(line)
                    decided[d.get("proposal_id")] = d.get("ts")
                except Exception:
                    pass
    try:
        hold = float(os.environ.get("HOLD_HOURS", "0") or 0)
    except ValueError:
        hold = 0
    now = parse_ts(ts)
    last_pass = parse_ts(os.environ.get("LAST_PASS_TS", ""))
    for p in existing:
        if p.get("dedup_key") != dk:
            continue
        if p.get("status") == "open" and p.get("id") not in decided:
            seen_again(p.get("id"))
            sys.exit(0)
        # Still being worked: the item on file already covers this failure.
        if p.get("id") in in_flight:
            seen_again(p.get("id"))
            sys.exit(0)
        # Decided recently: the verdict covers this failure for the hold window.
        if hold > 0 and now and p.get("id") in decided:
            when = parse_ts(decided[p.get("id")])
            recurred = bool(when and last_pass and last_pass > when)
            if when and not recurred and now - when < timedelta(hours=hold):
                seen_again(p.get("id"))
                sys.exit(0)

pid = "mentat:%s:%s" % (
    project, hashlib.sha256((ts + title).encode()).hexdigest()[:8])
obj = {
    "id": pid,
    "type": str(incoming.get("type", "feature")),
    "title": title,
    "rationale": str(incoming.get("rationale", "")),
    "evidence": str(incoming.get("evidence", "")),
    "suggested_scope": str(incoming.get("suggested_scope", "")),
    "severity": str(incoming.get("severity", "med")),
    "status": "open",
    # The file-level `ts` is rewritten on every merge, so it dates the last
    # write, not this proposal. Readers that show "detected" need this.
    "created_at": ts,
}
if dk:
    obj["dedup_key"] = dk
merged = existing + [obj]
with open(result_file, "w") as f:
    json.dump({"ts": ts, "project": project, "proposals": merged}, f, indent=2)
sys.stdout.write(pid + "\n")
PY
}

# mentat_retire_stale <result_file> <result_dir> <decisions_file> <state_file> <role_units_json>
#
# Pre-display revalidation of the WHOLE backlog, run before every scan asks the
# owner for anything. An incident-repair proposal asserts "this unit is failing
# and nobody has ruled on it". Each open, undecided one is re-checked against
# current evidence and closed when that is no longer true. Prints one
# "<id>\t<status>\t<reason>\t<unit>" line per proposal it closes.
#
#   key     A row with no key (written before proposals were keyed) is keyed
#           from its own text when it names exactly one crew unit.
#           A row keyed on a bare role id ("incident-repair:release", written
#           by the old post-run path) is re-keyed to that role's unit using
#           <role_units_json> ({"release":"<project>-<display>",...}), so it
#           meets the scan-keyed row for the same unit.
#   resolved  The unit's own result file records a finished, passing run newer
#           than the proposal. The pass is remembered in <state_file>
#           (.unit_last_pass) because the next failing run overwrites the file.
#   duplicate / covered_by_decision  The owner already ruled on this unit, at
#           or after this proposal opened: one verdict, not one per id.
#   duplicate / same_unit  Several undecided rows describe one unit: the first
#           in the file stays - it is the one the dispatch is already showing,
#           so the id on the owner's desk never changes under them - and the
#           rest close.
#
# Never touched: a decided row, a row of another type, a unit with no result
# file when only a pass could close it, and a proposal opened after the pass or
# after the verdict - that one is a new failure. A row written before
# created_at existed is dated by the file's own ts, an upper bound, so it only
# closes on evidence newer than anything the file has seen.
mentat_retire_stale() {
  RESULT_FILE="$1" RESULT_DIR="$2" DECISIONS_FILE="${3:-}" STATE_FILE="${4:-}" \
  ROLE_UNITS="${5:-}" \
  python3 - <<'PY'
import os, sys, json, tempfile
from datetime import datetime, timezone

PREFIX = "incident-repair:"


def parse_ts(value):
    try:
        return datetime.fromisoformat(str(value).replace("Z", "+00:00")).astimezone(timezone.utc)
    except Exception:
        return None


def load(path, default):
    try:
        with open(path) as f:
            return json.load(f)
    except Exception:
        return default


def dump(path, doc):
    fd, tmp = tempfile.mkstemp(dir=os.path.dirname(path) or ".")
    with os.fdopen(fd, "w") as f:
        json.dump(doc, f, indent=2)
    os.replace(tmp, path)


result_file = os.environ["RESULT_FILE"]
result_dir = os.environ["RESULT_DIR"]
state_file = os.environ.get("STATE_FILE", "")
doc = load(result_file, None)
if not isinstance(doc, dict):
    sys.exit(0)
proposals = doc.get("proposals") or []
try:
    role_units = json.loads(os.environ.get("ROLE_UNITS") or "{}")
except Exception:
    role_units = {}

decided = {}
df = os.environ.get("DECISIONS_FILE", "")
if df and os.path.exists(df):
    with open(df) as f:
        for line in f:
            try:
                d = json.loads(line)
                decided[d.get("proposal_id")] = parse_ts(d.get("ts"))
            except Exception:
                pass

changed = False
file_ts = parse_ts(doc.get("ts"))


def unit_of(p):
    key = p.get("dedup_key") or ""
    return key[len(PREFIX):] if key.startswith(PREFIX) else ""


def opened(p):
    return parse_ts(p.get("created_at")) or file_ts


# A row written before proposals were keyed says which unit it is about only
# in its own text: the failing role recorded in the evidence, else the single
# crew unit it names. Key it from that; a row naming no unit or several is
# left unkeyed - never guessed.
for p in proposals:
    if p.get("type") != "incident-repair" or p.get("dedup_key"):
        continue
    unit = ""
    try:
        source = json.loads(p.get("evidence") or "").get("source")
        if source in role_units:
            unit = role_units[source]
    except Exception:
        pass
    if not unit:
        text = " ".join(str(p.get(k) or "") for k in ("title", "evidence", "rationale"))
        named = sorted({u for u in role_units.values() if u and u in text})
        unit = named[0] if len(named) == 1 else ""
    if unit:
        p["dedup_key"] = PREFIX + unit
        changed = True

repairs = [p for p in proposals if p.get("type") == "incident-repair" and unit_of(p)]
for p in repairs:
    unit = unit_of(p)
    if unit in role_units and role_units[unit] != unit:
        p["dedup_key"] = PREFIX + role_units[unit]
        changed = True

# Remember each unit's latest observed pass.
state = load(state_file, {}) if state_file else {}
if not isinstance(state, dict):
    state = {}
passes = state.get("unit_last_pass") or {}
state_changed = False
for unit in sorted({unit_of(p) for p in repairs}):
    res = load(os.path.join(result_dir, unit + "-result.json"), None)
    if not isinstance(res, dict) or res.get("pass") is not True or res.get("incomplete") is True:
        continue
    seen = parse_ts(res.get("timestamp"))
    if seen and (parse_ts(passes.get(unit)) is None or seen > parse_ts(passes.get(unit))):
        passes[unit] = res.get("timestamp")
        state_changed = True

closed = []


def close(p, status, reason, **extra):
    global changed
    p["status"] = status
    p["resolved_reason"] = reason
    p.update(extra)
    closed.append((p.get("id"), status, reason, unit_of(p)))
    changed = True


live = [p for p in repairs if p.get("status") == "open" and p.get("id") not in decided]
for p in live:
    unit, born = unit_of(p), opened(p)
    passed = parse_ts(passes.get(unit))
    if passed and born and born < passed:
        close(p, "resolved", "unit_recovered", resolved_at=passes[unit])
        continue
    for q in repairs:
        ruled = decided.get(q.get("id")) if q.get("id") in decided else None
        if ruled and unit_of(q) == unit and born and born <= ruled:
            close(p, "duplicate", "covered_by_decision", duplicate_of=q.get("id"))
            break

by_unit = {}
for p in live:
    if p.get("status") == "open":
        by_unit.setdefault(unit_of(p), []).append(p)
for rows in by_unit.values():
    if len(rows) < 2:
        continue
    keep = rows[0]
    for p in rows:
        if p is not keep:
            close(p, "duplicate", "same_unit", duplicate_of=keep.get("id"))

if changed:
    dump(result_file, doc)
if state_changed and state_file:
    state["unit_last_pass"] = passes
    dump(state_file, state)
for row in closed:
    sys.stdout.write("\t".join(str(x) for x in row) + "\n")
PY
}
