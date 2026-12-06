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

# mentat_merge_proposal <result_file> <project> <ts> <proposal_json> [decisions_file] [hold_hours]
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
# fix is still being built (or right after the owner said no).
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
  DECISIONS_FILE="${5:-}" HOLD_HOURS="${6:-0}" \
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
existing_titles = {p.get("title") for p in existing}

# Dedup by title — an identical proposal is already open. No write, no id.
if title in existing_titles:
    sys.exit(0)

# Dedup by dedup_key against proposals the owner has not decided yet.
dk = str(incoming.get("dedup_key", "")).strip()
if dk:
    decided = {}
    df = os.environ.get("DECISIONS_FILE", "")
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
    for p in existing:
        if p.get("dedup_key") != dk:
            continue
        if p.get("status") == "open" and p.get("id") not in decided:
            sys.exit(0)
        # Decided recently: the verdict covers this failure for the hold window.
        if hold > 0 and now and p.get("id") in decided:
            when = parse_ts(decided[p.get("id")])
            if when and now - when < timedelta(hours=hold):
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

# mentat_resolve_recovered <result_file> <dedup_key> <pass_ts> [decisions_file]
#
# Pre-display revalidation. An incident-repair proposal asserts "this unit is
# failing". When the unit later records a PASSING run, an undecided proposal
# carrying that unit's dedup_key is stale: asking the owner to approve it buys a
# repair for a failure that no longer exists. Flip each such proposal to
# status:"resolved" (the dispatch only surfaces status:"open") and print its id,
# one per line.
#
# Deliberately narrow, so a real warning is never closed on a guess:
#   * only proposals with THIS dedup_key (other units are untouched);
#   * only proposals stamped created_at strictly BEFORE <pass_ts> - a proposal
#     opened after the pass is a newer failure and stays open; rows written
#     before created_at existed are left for a human;
#   * only undecided ones - a verdict is the owner's and is never rewritten.
mentat_resolve_recovered() {
  RESULT_FILE="$1" DEDUP_KEY="$2" PASS_TS="$3" DECISIONS_FILE="${4:-}" \
  python3 - <<'PY'
import os, sys, json, tempfile
from datetime import datetime, timezone


def parse_ts(value):
    try:
        return datetime.fromisoformat(str(value).replace("Z", "+00:00")).astimezone(timezone.utc)
    except Exception:
        return None


result_file = os.environ["RESULT_FILE"]
key = os.environ["DEDUP_KEY"]
pass_raw = os.environ["PASS_TS"]
passed = parse_ts(pass_raw)
if not key or passed is None or not os.path.exists(result_file):
    sys.exit(0)
try:
    with open(result_file) as f:
        doc = json.load(f) or {}
except Exception:
    sys.exit(0)

decided = set()
df = os.environ.get("DECISIONS_FILE", "")
if df and os.path.exists(df):
    with open(df) as f:
        for line in f:
            try:
                decided.add(json.loads(line).get("proposal_id"))
            except Exception:
                pass

closed = []
for p in doc.get("proposals") or []:
    if p.get("status") != "open" or p.get("dedup_key") != key:
        continue
    if p.get("id") in decided:
        continue
    created = parse_ts(p.get("created_at"))
    if created is None or created >= passed:
        continue
    p["status"] = "resolved"
    p["resolved_at"] = pass_raw
    p["resolved_reason"] = "unit recorded a passing run after this proposal opened"
    closed.append(p.get("id"))

if closed:
    fd, tmp = tempfile.mkstemp(dir=os.path.dirname(result_file) or ".")
    with os.fdopen(fd, "w") as f:
        json.dump(doc, f, indent=2)
    os.replace(tmp, result_file)
    sys.stdout.write("\n".join(closed) + "\n")
PY
}
