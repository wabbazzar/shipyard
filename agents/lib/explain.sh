# shellcheck shell=bash
# explain.sh — get one plain-language explanation written and accepted.
#
# The role that drafts a request writes its `explain` object inline, following
# agents/lib/explain-guide.md. This file covers the requests where that did not
# produce an acceptable one: a second, single-purpose model call whose reply is
# held to the same lint (agents/lib/explain.py).
#
# Sourced (the caller has already sourced agents/lib/spawn.sh):
#   explain_config "$CFG_JSON"       read the [explain] table into EXPLAIN_*
#   explain_names "$CFG_JSON"        csv of crew display names that are not
#                                    plain role ids (the names prose must avoid)
#   explain_write <ask_json> [opts]  0 with EXPLAIN_JSON set, or 1
#     --title T       request title, for the title-term check
#     --names CSV     crew names the prose must not use
#     --draft JSON    a rejected attempt to improve on
#     --errors TEXT   that attempt's lint errors, one per line
#     --attempts N    model calls allowed (default 2)
#     --model M --harness H --provider P --log F --timeout S
#   Sets EXPLAIN_JSON (the accepted object, compact), EXPLAIN_TOKENS (summed
#   over the calls made) and EXPLAIN_ERRORS (why the last attempt was refused).
#   explain_store <result_file> <proposal_id> <explain_json>
#                                    write an accepted object onto a proposal
#
# Executed:
#   explain.sh --ask FILE|- [the options above]
#     exit 0  {"explain":{...},"tokens":N}
#     exit 1  {"errors":[...],"tokens":N}
#     exit 2  bad invocation

_EXPLAIN_LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

_explain_py() { python3 "$_EXPLAIN_LIB_DIR/explain.py" "$@"; }

explain_names() {
  local cfg="${1:-}"
  [ -n "$cfg" ] || cfg='{}'
  jq -r '[(.names // {}) | to_entries[]
          | select((.value | type) == "string" and .value != .key and .value != "")
          | .value] | unique | join(",")' <<<"$cfg" 2>/dev/null || true
}

# explain_config <cfg_json> — the [explain] table, as globals:
#   EXPLAIN_REQUIRED  "true" only for `required = true` (unset = "false")
#   EXPLAIN_ATTEMPTS  writer_attempts: writer calls allowed per request (2);
#                     0 never calls the writer
#   EXPLAIN_ABOUT     about: one sentence on what the project is, for a cold
#                     reader; falls back to [design] north_star
#   EXPLAIN_NAMES     explain_names
explain_config() {
  local cfg="${1:-}"
  [ -n "$cfg" ] || cfg='{}'
  EXPLAIN_REQUIRED="$(jq -r 'if (.explain | type) == "object" and .explain.required == true
    then "true" else "false" end' <<<"$cfg" 2>/dev/null)"
  [ "$EXPLAIN_REQUIRED" = "true" ] || EXPLAIN_REQUIRED=false
  EXPLAIN_ATTEMPTS="$(jq -r 'if (.explain | type) == "object"
    then (.explain.writer_attempts // 2) else 2 end' <<<"$cfg" 2>/dev/null)"
  [[ "$EXPLAIN_ATTEMPTS" =~ ^[0-9]+$ ]] || EXPLAIN_ATTEMPTS=2
  EXPLAIN_ABOUT="$(jq -r '
    if (.explain | type) == "object" and (.explain.about | type) == "string" then .explain.about
    elif (.design | type) == "object" and (.design.north_star | type) == "string" then .design.north_star
    else "" end' <<<"$cfg" 2>/dev/null)"
  EXPLAIN_NAMES="$(explain_names "$cfg")"
}

explain_write() {
  local ask="${1:-}"
  [ $# -gt 0 ] && shift
  local title="" names="" draft="" attempts=2 model="sonnet" harness="claude"
  local provider="" log="/dev/null" timeout_s=180 errors=""
  while [ $# -gt 0 ]; do
    case "$1" in
      --title)    title="$2";     shift 2 ;;
      --names)    names="$2";     shift 2 ;;
      --draft)    draft="$2";     shift 2 ;;
      --errors)   errors="$2";    shift 2 ;;
      --attempts) attempts="$2";  shift 2 ;;
      --model)    model="$2";     shift 2 ;;
      --harness)  harness="$2";   shift 2 ;;
      --provider) provider="$2";  shift 2 ;;
      --log)      log="$2";       shift 2 ;;
      --timeout)  timeout_s="$2"; shift 2 ;;
      *) echo "explain_write: unknown arg '$1'" >&2; return 2 ;;
    esac
  done
  EXPLAIN_JSON=""; EXPLAIN_TOKENS=0; EXPLAIN_ERRORS="$errors"
  [ -n "$ask" ] || { EXPLAIN_ERRORS="no request was given"; return 1; }
  [[ "$attempts" =~ ^[0-9]+$ ]] || attempts=2
  [[ "$timeout_s" =~ ^[0-9]+$ ]] || timeout_s=180

  local n=0 work prompt candidate verdict rc room pushed=0
  work="$(mktemp -d)" || { EXPLAIN_ERRORS="no scratch directory"; return 1; }
  # The writer needs no files. Run it in an empty directory of its own so a
  # request that quotes hostile text cannot steer it into reading a project.
  case "$log" in /*) ;; *) log="$PWD/$log" ;; esac
  room="${XDG_CACHE_HOME:-$HOME/.cache}/shipyard/explain"
  if mkdir -p "$room" 2>/dev/null && pushd "$room" >/dev/null 2>&1; then pushed=1; fi
  while [ "$n" -lt "$attempts" ]; do
    n=$((n + 1))
    printf '%s' "$EXPLAIN_ERRORS" >"$work/errors"
    printf '%s' "$draft" >"$work/draft"
    prompt="$(printf '%s' "$ask" | _explain_py prompt \
      --errors-file "$work/errors" --draft-file "$work/draft" 2>>"$log")" || {
      EXPLAIN_ERRORS="the request could not be read as JSON"; break; }
    spawn_model --harness "$harness" --model "$model" --provider "$provider" \
      --prompt "$prompt" --log "$log" --timeout "$timeout_s" --json
    [[ "${SPAWN_TOKENS:-0}" =~ ^[0-9]+$ ]] && EXPLAIN_TOKENS=$((EXPLAIN_TOKENS + SPAWN_TOKENS))
    if [ "${SPAWN_RC:-1}" -ne 0 ]; then
      EXPLAIN_ERRORS="the writer call failed (exit ${SPAWN_RC:-1})"
      break
    fi
    candidate="$(printf '%s' "${SPAWN_TEXT:-}" | _explain_py extract 2>/dev/null)" || candidate=""
    if [ -z "$candidate" ]; then
      EXPLAIN_ERRORS="The reply was not one JSON object with the six explain keys."
      draft=""
      continue
    fi
    verdict="$(printf '%s' "$candidate" | _explain_py lint --title "$title" --names "$names" 2>>"$log")"
    rc=$?
    if [ "$rc" -eq 0 ] && [ -n "$verdict" ]; then
      EXPLAIN_JSON="$(jq -c . <<<"$verdict" 2>/dev/null)"
      if [ -n "$EXPLAIN_JSON" ]; then
        EXPLAIN_ERRORS=""
        [ "$pushed" -eq 1 ] && popd >/dev/null 2>&1
        rm -rf "$work"
        return 0
      fi
    fi
    EXPLAIN_ERRORS="$(jq -r '.errors[:12][]' <<<"$verdict" 2>/dev/null)"
    [ -n "$EXPLAIN_ERRORS" ] || EXPLAIN_ERRORS="the explanation was refused by the lint"
    draft="$candidate"
  done
  [ "$pushed" -eq 1 ] && popd >/dev/null 2>&1
  rm -rf "$work"
  return 1
}

explain_store() {
  # explain_store <result_file> <proposal_id> <explain_json>
  RESULT_FILE="${1:-}" PROPOSAL_ID="${2:-}" EXPLAIN_OBJ="${3:-}" python3 - <<'PY'
import json, os, sys, tempfile

path = os.environ["RESULT_FILE"]
try:
    explain = json.loads(os.environ["EXPLAIN_OBJ"])
    with open(path) as handle:
        doc = json.load(handle)
except Exception:
    sys.exit(1)
if not isinstance(explain, dict) or not isinstance(doc, dict):
    sys.exit(1)
hit = False
for proposal in doc.get("proposals") or []:
    if proposal.get("id") == os.environ["PROPOSAL_ID"]:
        proposal["explain"] = explain
        hit = True
if not hit:
    sys.exit(1)
fd, tmp = tempfile.mkstemp(dir=os.path.dirname(path) or ".")
with os.fdopen(fd, "w") as handle:
    json.dump(doc, handle, indent=2)
os.replace(tmp, path)
PY
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then
  set -uo pipefail
  QUARTET_DIR="${QUARTET_DIR:-$(cd "$_EXPLAIN_LIB_DIR/../.." && pwd)}"
  # shellcheck disable=SC1091
  source "$QUARTET_DIR/agents/lib/spawn.sh"
  ASK_SRC=""
  PASS=()
  while [ $# -gt 0 ]; do
    case "$1" in
      --ask) ASK_SRC="${2:-}"; shift 2 ;;
      --title|--names|--draft|--errors|--attempts|--model|--harness|--provider|--log|--timeout)
        [ $# -ge 2 ] || { echo "explain.sh: $1 needs a value" >&2; exit 2; }
        PASS+=("$1" "$2"); shift 2 ;;
      *) echo "explain.sh: unknown arg '$1'" >&2; exit 2 ;;
    esac
  done
  [ -n "$ASK_SRC" ] || { echo "usage: explain.sh --ask FILE|- [--title T] [--names CSV] [--attempts N]" >&2; exit 2; }
  if [ "$ASK_SRC" = "-" ]; then ASK="$(cat)"; else ASK="$(cat "$ASK_SRC" 2>/dev/null)" || exit 2; fi
  if explain_write "$ASK" ${PASS[@]+"${PASS[@]}"}; then
    jq -cn --argjson e "$EXPLAIN_JSON" --argjson t "$EXPLAIN_TOKENS" '{explain:$e, tokens:$t}'
    exit 0
  fi
  jq -cn --arg errs "$EXPLAIN_ERRORS" --argjson t "${EXPLAIN_TOKENS:-0}" \
    '{errors: ($errs | split("\n") | map(select(length > 0))), tokens: $t}'
  exit 1
fi
