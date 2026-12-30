#!/bin/bash
# install.sh — idempotent installer for the shipyard crew.
#
# Usage:
#   install.sh --project <project_dir> [--level N] [--dry-run] [--agents LIST] [--theme T]
#   install.sh --doctor    --project <project_dir>
#   install.sh --configure-git-identity --project <project_dir>
#   install.sh --relink    --project <project_dir> [--dry-run]
#   install.sh --uninstall --project <project_dir> [--dry-run]
#
#   --project    Path to the target project. Needs .agents/config.toml, except
#                with --level 0 to 2, which create it.
#   --level N    How much to automate, written to [install] level:
#                0 guide, 1 gates, 2 deploy, 3 watch, 4 build, 5 merge
#                (docs/INSTALL.md, "Automation levels"). Unset: as before levels.
#   --dry-run    Print every change without writing anything.
#   --agents     Comma list of roles to install. Without it, reuse configured
#                or enabled roles; a fresh project defaults to
#                build,release,medic,scribe (design is opt-in). Not used with a
#                level: the level picks the roles, [install] agents narrows them.
#   --doctor     Read-only conformance audit of this project's crew install.
#                Prints `DOCTOR <class>: <detail>` one line per finding; exit 0
#                clean / 1 on drift. Never writes, never touches the scheduler.
#                Fast
#                enough to run as a [[medic.checks]] entry every scan.
#   --configure-git-identity
#                For a project with `.shipyard-git-identity.toml` enforcement,
#                copy the effective Git name/email into repository-local
#                policy, enable `.githooks`, and verify the pending identity.
#                Email is never printed.
#   --relink     Repair mode (also writes the worktree hygiene rules section
#                into CLAUDE.md and AGENTS.md, and with a level the engineering
#                principles): recreate the skill symlinks and missing skill
#                bridge --doctor flags as drift. Deterministic filesystem op —
#                touches nothing else (no scheduler/config/gate), never clobbers
#                a real file/dir. Honors --dry-run. Exit 0; with a level, 1
#                when a rules file cannot be read or written.
#   --uninstall  Remove exactly the installer-owned surface (scheduler jobs
#                + shared-skill symlinks resolving into $QUARTET_DIR/skills),
#                then print the deliberate leave-behind (.agents/, data/, tmp/).
#                Honors --dry-run. uninstall+install == fresh install.
#   --theme     Display-name theme baked into the project's [names] block:
#                 plain      role IDs verbatim (default): build/release/medic/scribe
#                 spacetime  mentat/helldiver/proctor/suk/chronicler
#                 custom:d,b,r,m,s  five names in role order design,build,release,medic,scribe
#               Unit/svc names come from [names]; the canonical role drives the
#               agent dir + config section. Existing installs (no [names]) are a
#               no-op until re-baked with a theme.
#
# What it does (idempotent — re-running is safe):
#
#   1. Writes scheduler definitions for each selected agent:
#        Linux: ~/.config/systemd/user/<project>-<agent>.{service,timer}
#        macOS: ~/Library/LaunchAgents/<project>-<agent>.plist
#      Without --agents, selection preserves configured or enabled canonical
#      roles; only a fresh/undeclared project uses the four-role default.
#      Schedules come from config.toml's [install.timers] table, falling back
#      to baked-in defaults (release 06:00, medic every 10 min, build 03:30,
#      scribe 01:00). Required project prompts are validated before any write.
#
#   2. Enables each timer with systemd (Linux) or launchd (macOS).
#
#   2.5 At level 2 and above, for a project with a [deploy] table: writes and
#      enables <project>-deploy.{service,timer} (systemd only), which run
#      kit/deploy/static-deploy.py. Below level 2, or without the table, it
#      removes the pair it wrote earlier.
#
#   3. Removes ANY crontab line that invokes a per-project agent launcher
#      (<project_dir>/scripts/<project_name>-<role-or-display>.sh) — those
#      are pre-quartet legacy launchers, kept around historically and
#      notorious for racing the new timers. Backs the crontab up first.
#
#   4. Deletes (via `git rm`, or `rm` if not tracked) any legacy
#      launcher script at <project_dir>/scripts/<project_name>-<agent>.sh
#      and its companion <agent>-prompt.md / <agent>-checklist.md. Skips
#      files that are already thin shims (those route to this repo's
#      generic runner so they're harmless and we keep them).
#
#   4.5 Symlinks the shared skills from this repo's skills/ into both
#      <project_dir>/.claude/skills/ (Claude/Hermes compatibility) and
#      <project_dir>/.agents/skills/ (Codex's native repository discovery
#      root), then drops skills/gates.md.template into
#      <project_dir>/.agents/gates.md if that gate file does not already
#      exist (an existing gate file is NEVER clobbered).
#
#   4.6 Creates a root AGENTS.md skill bridge for Codex and Hermes when absent.
#       This is universal rather than tied to the current scheduled harness:
#       an operator can open either harness in every installed project.
#
#   5. Verifies each requested timer is enabled and reports the next
#      scheduled fire time.
#
# Why removal, not shimming: shims preserve a working call path but also
# preserve the surface area people forget to update. After install, the
# canonical entry point is `agents/<name>/runner.sh --project <dir> --mode X`
# — the same path the scheduler, the post-push hook, and medic→build all use.

set -uo pipefail

QUARTET_DIR="${QUARTET_DIR:-$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)}"
SYSTEMD_DIR="${SHIPYARD_SYSTEMD_DIR:-$HOME/.config/systemd/user}"
LAUNCHD_DIR="${SHIPYARD_LAUNCHD_DIR:-$HOME/Library/LaunchAgents}"
LAUNCHD_LOG_DIR="${SHIPYARD_LAUNCHD_LOG_DIR:-$HOME/Library/Logs/Shipyard}"
LAUNCHD_DOMAIN="gui/$(id -u)"
# Used by both scheduled jobs and the long-lived watcher. systemd expands %h.
SYSTEMD_CREW_PATH="%h/.local/bin:/usr/local/bin:/usr/bin:/bin"

detect_scheduler() {
  case "${SHIPYARD_SCHEDULER:-auto}" in
    systemd|launchd) printf '%s\n' "$SHIPYARD_SCHEDULER" ;;
    auto)
      case "$(uname -s)" in
        Darwin) printf 'launchd\n' ;;
        Linux)  printf 'systemd\n' ;;
        *) echo "unsupported platform: $(uname -s) (want Linux/systemd or macOS/launchd)" >&2; return 2 ;;
      esac
      ;;
    *) echo "bad SHIPYARD_SCHEDULER: $SHIPYARD_SCHEDULER (want auto|systemd|launchd)" >&2; return 2 ;;
  esac
}
SCHEDULER="$(detect_scheduler)" || exit $?

scheduler_dependency() {
  case "$SCHEDULER" in
    systemd) printf 'systemctl\n' ;;
    launchd) printf 'launchctl\n' ;;
  esac
}

scheduler_manifest_dir() {
  case "$SCHEDULER" in
    systemd) printf '%s\n' "$SYSTEMD_DIR" ;;
    launchd) printf '%s\n' "$LAUNCHD_DIR" ;;
  esac
}

launchd_label() { printf 'com.shipyard.%s\n' "$1"; }

shopt -u patsub_replacement 2>/dev/null || true   # bash 5.2: & below is a plain &
xml_escape() {
  local s="$1"
  s="${s//&/&amp;}"
  s="${s//</&lt;}"
  s="${s//>/&gt;}"
  s="${s//\"/&quot;}"
  s="${s//\'/&apos;}"
  printf '%s' "$s"
}

# shellcheck disable=SC1091
source "$QUARTET_DIR/agents/lib/naming.sh"

usage() {
  awk 'NR > 1 { if (!/^#/) exit; print }' "$0"
  exit "${1:-2}"
}

# ---------- argv ------------------------------------------------------------
PROJECT_DIR=""
DRY_RUN=0
AGENTS="build,release,medic,scribe"
AGENTS_EXPLICIT=0
THEME="plain"
THEME_EXPLICIT=0
LEVEL_ARG=""
MODE="install"   # install | doctor | configure-git-identity | relink | uninstall
WIRE_SHOULDER=0  # opt-in: additively wire the shoulder-mode capture hook into
                 # the authoring harness's native config. Unset ⇒ install NEVER
                 # touches .claude/settings.json / ~/.codex / ~/.hermes.
while [ $# -gt 0 ]; do
  case "$1" in
    --project)   PROJECT_DIR="$2"; shift 2 ;;
    --dry-run)   DRY_RUN=1; shift ;;
    --agents)    AGENTS="$2"; AGENTS_EXPLICIT=1; shift 2 ;;
    --theme)     THEME="$2"; THEME_EXPLICIT=1; shift 2 ;;
    --level)     [ -n "${2:-}" ] || { echo "--level needs a number from 0 to 5" >&2; exit 2; }
                 LEVEL_ARG="$2"; shift 2 ;;
    --doctor)    MODE="doctor"; shift ;;
    --configure-git-identity) MODE="configure-git-identity"; shift ;;
    --relink)    MODE="relink"; shift ;;
    --uninstall) MODE="uninstall"; shift ;;
    --wire-shoulder) WIRE_SHOULDER=1; shift ;;
    -h|--help) usage 0 ;;
    *) echo "unknown arg: $1" >&2; usage ;;
  esac
done
[ -z "$PROJECT_DIR" ] && { echo "--project required" >&2; usage; }
if [ -n "$LEVEL_ARG" ]; then
  [ "$MODE" = "install" ] || { echo "--level not valid with --$MODE" >&2; usage; }
  [[ "$LEVEL_ARG" =~ ^[0-5]$ ]] || { echo "bad --level: $LEVEL_ARG (want 0 to 5)" >&2; exit 2; }
fi
case "$MODE" in
  doctor|configure-git-identity|uninstall|relink)
    [ "$THEME_EXPLICIT" = "0" ] ||
      { echo "--theme not valid with --$MODE" >&2; usage; }
    ;;
esac
if [ "$MODE" = "configure-git-identity" ]; then
  [ "$DRY_RUN" = "0" ] && [ "$WIRE_SHOULDER" = "0" ] || {
    echo "--dry-run/--wire-shoulder not valid with --configure-git-identity" >&2
    usage
  }
fi

# Dependency preflight — fail fast with a scheduler-specific message.
require_tools() { # <kind> <hint> <tool>...
  local kind="$1" hint="$2" dep
  shift 2
  for dep in "$@"; do
    command -v "$dep" >/dev/null 2>&1 || { echo "missing $kind: $dep ($hint)" >&2; exit 2; }
  done
}
require_tools dependency "see README Requirements" jq python3 git
BASH_BIN="/bin/bash"

# The installer-owned shared-skill set: the symlink manifest doctor (e) audits
# and uninstall removes. Single source of truth (referenced again at step 4.5).
GENERIC_SKILLS="polish-ticket execute-ticket coverage-audit write-ticket bugfix feature shipyard ui-design eda bug-audit llm-eval"
# shellcheck source=agents/lib/own-skill.sh
source "$QUARTET_DIR/agents/lib/own-skill.sh"

ROLES_LIST="${AGENTS//,/ }" 
PROJECT_DIR="$(cd "$PROJECT_DIR" 2>/dev/null && pwd)" || \
  { echo "project_dir not found: $PROJECT_DIR" >&2; exit 2; }

# The checks of level 1 and up run on commits, so they need a whole repository.
require_repo_top() {
  local top
  top="$(git -C "$PROJECT_DIR" rev-parse --show-toplevel 2>&1)" || {
    echo "install: level 1 and up check commits, but Git cannot use $PROJECT_DIR ($top). If it is not a repository yet, run git init there first, or use --level 0." >&2
    exit 2
  }
  [ "$(cd "$top" && pwd -P)" = "$(cd "$PROJECT_DIR" && pwd -P)" ] || {
    echo "install: $PROJECT_DIR is a folder inside a Git repository. Level 1 and up check the whole repository: install on its top folder, $top." >&2
    exit 2
  }
}
case "$LEVEL_ARG" in [1-5]) require_repo_top ;; esac

CFG="$PROJECT_DIR/.agents/config.toml"
# A first install without a crew needs only the project's name. The new config
# is a scratch file until every check has passed, so a refusal leaves nothing.
CFG_READ="$CFG"
if [ ! -f "$CFG" ] && [[ "$LEVEL_ARG" =~ ^[0-2]$ ]]; then
  new_name="$(basename "$PROJECT_DIR")"
  [[ "$new_name" =~ ^[A-Za-z0-9][A-Za-z0-9_-]*$ ]] || {
    echo "cannot use '$new_name' as a project name; create $CFG with project_name = \"...\"" >&2; exit 2; }
  scratch_cfg="$(mktemp)" || exit 2
  trap 'rm -f "$scratch_cfg"' EXIT
  printf 'project_name = "%s"\n' "$new_name" >"$scratch_cfg"
  CFG_READ="$scratch_cfg"
fi
[ -f "$CFG_READ" ] || { echo "config not found: $CFG" >&2; exit 2; }

# ---------- load config -----------------------------------------------------
# shellcheck source=agents/lib/toml-python.sh
source "$QUARTET_DIR/agents/lib/toml-python.sh"
toml_python_bin >/dev/null || {
  echo "missing dependency: Python 3.11 or newer (the python3 on PATH cannot read TOML)" >&2; exit 2; }
# shellcheck disable=SC1091
source "$QUARTET_DIR/agents/lib/load-config.sh"
CFG_JSON="$(load_config_json "$CFG_READ")" || { echo "failed to parse $CFG" >&2; exit 2; }

# ---------- automation level ------------------------------------------------
# agents/lib/level.py decides what a level allows. LEVEL is empty when unset,
# and every branch on it below is then the behavior from before levels.
level_py() { "$(toml_python_bin)" "$QUARTET_DIR/agents/lib/level.py" "$@" --config "$CFG_READ" ${LEVEL_ARG:+--level $LEVEL_ARG}; }
LEVEL_BEFORE="$(jq_from_json "$CFG_JSON" -r '._shipyard_level.level // empty')"
if [ -n "$LEVEL_ARG" ]; then CFG_JSON="$(level_py effective)" || exit 2; fi
LEVEL="$(jq_from_json "$CFG_JSON" -r '._shipyard_level.level // empty')"
LEVEL_NAME="$(jq_from_json "$CFG_JSON" -r '._shipyard_level.name // empty')"
HAS_CREW=1
if [ -n "$LEVEL" ] && [ "$LEVEL" -lt 3 ]; then HAS_CREW=0; fi
if [ "$HAS_CREW" = "1" ]; then
  require_tools dependency "see README Requirements" gh claude "$(scheduler_dependency)"
  if [ "$SCHEDULER" = "launchd" ]; then
    require_tools "macOS dependency" "run: brew install coreutils jq" plutil timeout sha256sum
  fi
fi

PROJECT_NAME="$(jq_from_json "$CFG_JSON" -r '.project_name // empty')"
[ -n "$PROJECT_NAME" ] || {
  echo "config missing project_name: add project_name = \"$(basename "$(cd "$PROJECT_DIR" && pwd -P)")\" as the first line of $CFG" >&2
  exit 2; }
IDENTITY_POLICY_FILE="$PROJECT_DIR/.shipyard-git-identity.toml"

SHOULDER_AUTO="$(jq_from_json "$CFG_JSON" -r '.shoulder.auto_wire // false')"
# [install] paused = true: the operator has switched this project's scheduled
# crew OFF on purpose (skills stay installed). Install refuses to write or
# enable jobs; Doctor flags anything still scheduled instead of anything
# missing. Removing the key is the only way to reinstall.
# Below level 3 there is no crew to pause.
INSTALL_PAUSED="$(jq_from_json "$CFG_JSON" -r '(.install.paused // false) | tostring')"
[ "$HAS_CREW" = "1" ] || INSTALL_PAUSED=false
SHOULDER_MULTI="$(jq_from_json "$CFG_JSON" -r '
  if (.shoulder | type) == "object" and (.shoulder | has("harnesses"))
  then "true" else "false" end')"
if [ "$SHOULDER_MULTI" = "true" ]; then
  jq_from_json "$CFG_JSON" -e '
    (.shoulder.harnesses | type) == "array" and
    (.shoulder.harnesses | length) >= 2 and
    (all(.shoulder.harnesses[]; . == "claude" or . == "codex")) and
    ((.shoulder.harnesses | unique | length) == (.shoulder.harnesses | length)) and
    (.shoulder | has("harness") | not)
  ' >/dev/null || {
    echo "invalid [shoulder] harnesses (want ordered unique [\"claude\",\"codex\"] and no scalar harness)" >&2
    exit 2
  }
  SHOULDER_HARNESSES="$(jq_from_json "$CFG_JSON" -r '.shoulder.harnesses | join(",")')"
  SHOULDER_HARNESS="$(jq_from_json "$CFG_JSON" -r '.shoulder.harnesses[0]')"
else
  SHOULDER_HARNESS="$(
    jq_from_json "$CFG_JSON" -r '.shoulder.harness // .harness.default // "claude"'
  )"
  SHOULDER_HARNESSES="$SHOULDER_HARNESS"
fi
SHOULDER_HAS_CODEX=false
case ",$SHOULDER_HARNESSES," in
  *,codex,*) SHOULDER_HAS_CODEX=true ;;
esac
SHOULDER_CRITIC_HARNESS="$(
  jq_from_json "$CFG_JSON" -r \
    '.shoulder.critic_harness // .shoulder.harnesses[0] // .shoulder.harness // .harness.default // "claude"' \
)"
for shoulder_key in harness critic_harness; do
  case "$shoulder_key" in
    harness) shoulder_value="$SHOULDER_HARNESS" ;;
    critic_harness) shoulder_value="$SHOULDER_CRITIC_HARNESS" ;;
  esac
  case "$shoulder_value" in
    claude|codex|hermes) : ;;
    *)
      echo "invalid [shoulder] $shoulder_key '$shoulder_value' (want claude|codex|hermes)" >&2
      exit 2
      ;;
  esac
done

# Configure the opt-in Git identity policy from effective Git configuration.
# Values are validated before any local key is written, and email is never
# copied into stdout/stderr.
run_configure_git_identity() {
  local owner policy_json policy_enabled policy_name
  local effective_name effective_email root
  owner="$(jq_from_json "$CFG_JSON" -r '.project_owner // empty')"
  [ -f "$IDENTITY_POLICY_FILE" ] || {
    echo "git-identity: tracked policy is missing" >&2
    return 2
  }
  policy_json="$(load_config_json "$IDENTITY_POLICY_FILE" 2>/dev/null)" || {
    echo "git-identity: tracked policy is malformed" >&2
    return 2
  }
  policy_enabled="$(jq_from_json "$policy_json" -r '(.git_identity.enforce // false) == true')"
  policy_name="$(jq_from_json "$policy_json" -r '.git_identity.name // empty')"

  [ "$policy_enabled" = "true" ] || {
    echo "git-identity: tracked policy is not enabled" >&2
    return 2
  }
  [ -n "$policy_name" ] || {
    echo "git-identity: tracked name is missing" >&2
    return 2
  }
  if [ -n "$owner" ] && [ "$policy_name" != "$owner" ]; then
    echo "git-identity: tracked name must match project_owner" >&2
    return 2
  fi
  root="$(git -C "$PROJECT_DIR" rev-parse --show-toplevel 2>/dev/null)" || {
    echo "git-identity: project is not a Git worktree" >&2
    return 2
  }
  [ "$(cd "$root" && pwd -P)" = "$(cd "$PROJECT_DIR" && pwd -P)" ] || {
    echo "git-identity: project must be the Git worktree root" >&2
    return 2
  }

  effective_name="$(git -C "$PROJECT_DIR" config --get user.name 2>/dev/null)" || {
    echo "git-identity: effective user.name is missing" >&2
    return 2
  }
  effective_email="$(git -C "$PROJECT_DIR" config --get user.email 2>/dev/null)" || {
    echo "git-identity: effective user.email is missing" >&2
    return 2
  }
  [ "$effective_name" = "$policy_name" ] || {
    if [ -n "$owner" ]; then
      echo "git-identity: effective user.name does not match project_owner" >&2
    else
      echo "git-identity: effective user.name does not match tracked name" >&2
    fi
    return 2
  }
  case "$effective_email" in
    ""|*$'\n'*|*$'\r'*|*" "*|*"<"*|*">"*|*@|@*)
      echo "git-identity: effective user.email is malformed" >&2
      return 2
      ;;
    *@*) ;;
    *)
      echo "git-identity: effective user.email is malformed" >&2
      return 2
      ;;
  esac

  git -C "$PROJECT_DIR" config --local --replace-all user.name "$effective_name" &&
    git -C "$PROJECT_DIR" config --local --replace-all user.email "$effective_email" &&
    git -C "$PROJECT_DIR" config --local --replace-all \
      shipyard.identityEmail "$effective_email" &&
    git -C "$PROJECT_DIR" config --local --replace-all core.hooksPath .githooks || {
      echo "git-identity: could not write repository-local policy" >&2
      return 2
    }

  "$BASH_BIN" "$QUARTET_DIR/scripts/check-git-identity.sh" \
    --current --project "$PROJECT_DIR" || return $?
  printf 'git-identity: configured name=%s email=<redacted>\n' \
    "$effective_name"
}

# ===========================================================================
# doctor / uninstall — a manifest for what an install owns (ticket:
# shipyard-doctor-uninstall). Both modes are pure functions here (no new
# module boundary). They resolve the crew surface the SAME way install does,
# but by ROLE-RUNNER + `--project <realpath>`, never by display filename —
# the fleet is a mix of plain and spacetime unit names, and a project may be
# mid-migration (a plain unit and its spacetime successor coexisting).
# ===========================================================================

# crew_units_for_role <role> — this project's scheduler basenames (without
# .service/.plist) whose command runs agents/<role>/runner.sh for THIS project
# dir. One per line; empty if none. Non-crew jobs never match.
manifest_matches_project() {
  local manifest="$1" claimed claimed_real after=" "
  # Only the critic's command ends with the project. A crew runner called that
  # way was written by hand, so it is not the installer's to remove.
  ! grep -Fq "agents/release/critic-watch.sh" "$manifest" 2>/dev/null || after=""
  grep -Fq -- "--project $PROJECT_DIR " "$manifest" 2>/dev/null && return 0
  grep -Fq "<string>$(xml_escape "$PROJECT_DIR")</string>" "$manifest" 2>/dev/null && return 0

  while IFS= read -r claimed; do
    [ -d "$claimed" ] || continue
    claimed_real="$(cd "$claimed" 2>/dev/null && pwd -P)" || continue
    [ "$claimed_real" = "$(cd "$PROJECT_DIR" && pwd -P)" ] && return 0
  done < <(
    {
      sed -n "s#.*--project \([^ ]*\)$after.*#\1#p" "$manifest"
      sed -n 's#.*<string>\([^<]*\)</string>.*#\1#p' "$manifest" |
        sed "s/&lt;/</g; s/&gt;/>/g; s/&quot;/\"/g; s/&apos;/'/g; s/&amp;/\&/g"
    } 2>/dev/null
  )
  return 1
}

crew_units_for_role() {
  local role="$1" manifest
  case "$SCHEDULER" in
    systemd)
      for manifest in "$SYSTEMD_DIR/${PROJECT_NAME}-"*.service; do
        [ -e "$manifest" ] || continue
        manifest_matches_project "$manifest" || continue
        grep -Fq "agents/$role/runner.sh" "$manifest" 2>/dev/null || continue
        basename "${manifest%.service}"
      done
      ;;
    launchd)
      for manifest in "$LAUNCHD_DIR/${PROJECT_NAME}-"*.plist; do
        [ -e "$manifest" ] || continue
        manifest_matches_project "$manifest" || continue
        grep -Fq "agents/$role/runner.sh" "$manifest" 2>/dev/null || continue
        basename "${manifest%.plist}"
      done
      ;;
  esac
}

# critic_units: the release critic's jobs of this project, one per line. Found
# by what they run: the name changes with the theme.
critic_units() {
  local manifest
  for manifest in "$(scheduler_manifest_dir)/$PROJECT_NAME-"*-watch.{service,plist}; do
    [ -f "$manifest" ] && manifest_matches_project "$manifest" || continue
    grep -Fq "agents/release/critic-watch.sh" "$manifest" || continue
    manifest="${manifest##*/}"; printf '%s\n' "${manifest%.*}"
  done
}

# legacy_launchers: the names a launcher from before the crew may have, as a
# pattern. A role the level leaves out replaces nothing, so its name is the
# project's own.
legacy_launchers() {
  local pair role names=""
  for pair in Design:Mentat Build:Helldiver Release:Proctor Medic:Suk Scribe:Chronicler; do
    role="$(printf '%s' "${pair%%:*}" | tr '[:upper:]' '[:lower:]')"
    ! crew_role_runs "$role" "$CFG_JSON" || names+="|${pair%%:*}|${pair#*:}"
  done
  names="${names:-|^\$}"   # none: a pattern that matches nothing
  printf '%s' "${names#|}"
}
legacy_cron_pattern() {
  printf '%s' "$PROJECT_DIR/scripts/${PROJECT_NAME}-($(legacy_launchers | tr '[:upper:]' '[:lower:]'))\.sh"
}

# timer_enabled <unit-base> — success if the scheduler job is loaded/enabled.
timer_enabled() {
  case "$SCHEDULER" in
    systemd) systemctl --user is-enabled "$1.timer" >/dev/null 2>&1 ;;
    launchd) launchctl print "$LAUNCHD_DOMAIN/$(launchd_label "$1")" >/dev/null 2>&1 ;;
  esac
}

# stop_crew_unit <unit-base> — disable one job. The shoulder critic is a
# service without a timer.
stop_crew_unit() {
  local main="$1.timer"
  case "$SCHEDULER" in
    systemd)
      [ -f "$SYSTEMD_DIR/$main" ] || main="$1.service"
      systemctl --user disable --now "$main" >/dev/null 2>&1 ;;
    launchd)
      launchctl bootout "$LAUNCHD_DOMAIN/$(launchd_label "$1")" >/dev/null 2>&1 || ! timer_enabled "$1" ;;
  esac
}

# remove_crew_unit <unit-base> — stop one crew job and delete its files.
remove_crew_unit() {
  local unit="${1:?remove_crew_unit needs a unit name}"
  stop_crew_unit "$unit" || true
  case "$SCHEDULER" in
    systemd) rm -f "${SYSTEMD_DIR:?}/${unit:?}.service" "${SYSTEMD_DIR:?}/${unit:?}.timer" ;;
    launchd) rm -f "${LAUNCHD_DIR:?}/${unit:?}.plist" ;;
  esac
}

# crew_jobs_above_level — "<role> <unit>" for every job of a role the level
# does not run. Nothing when no level is set.
crew_jobs_above_level() {
  local role unit
  for role in $QUARTET_ROLES; do
    crew_role_runs "$role" "$CFG_JSON" && continue
    while IFS= read -r unit; do
      [ -z "$unit" ] || printf '%s %s\n' "$role" "$unit"
    done <<<"$(crew_units_for_role "$role"; [ "$role" != "release" ] || critic_units)"
  done
}

# remove_jobs_above_level — a run already under way keeps the rights it started
# with, so it is stopped too. A job that cannot be stopped keeps its files, so
# running the installer again can finish.
remove_jobs_above_level() {
  local role unit
  while read -r role unit; do
    [ -n "$unit" ] || continue
    if [ "$DRY_RUN" = "1" ]; then
      echo "  would remove: $unit ($role does not run at this level)"
      continue
    fi
    [ "$SCHEDULER" != "systemd" ] || systemctl --user stop "$unit.service" >/dev/null 2>&1 || true
    if stop_crew_unit "$unit"; then
      remove_crew_unit "$unit"
      echo "  removed: $unit ($role does not run at this level)"
      [ "$SCHEDULER" != "systemd" ] || systemctl --user daemon-reload
    else
      echo "  could not stop $unit, so its files are kept; run this again" >&2
      problems=1
    fi
  done <<<"$(crew_jobs_above_level)"

  # What only the critic reads goes once the critic itself is gone.
  crew_role_runs release "$CFG_JSON" && return 0
  if [ "$DRY_RUN" = "1" ] || [ -z "$(crew_jobs_above_level)" ]; then unwire_shoulder || problems=1; fi
}

# restart_critic: a running critic keeps the level it was started with. systemd
# refuses a sixth start within five minutes unless the count is reset.
restart_critic() {
  local unit
  while IFS= read -r unit; do
    [ -n "$unit" ] || continue
    if ! case "$SCHEDULER" in
      systemd) systemctl --user is-active --quiet "$unit.service" ;;
      launchd) timer_enabled "$unit" ;;
    esac; then echo "  not running: $unit (it reads the level when it starts)"; continue; fi
    if [ "$DRY_RUN" = "1" ]; then echo "  would restart: $unit, so that it runs at this level"; continue; fi
    case "$SCHEDULER" in
      systemd) systemctl --user reset-failed "$unit.service"; systemctl --user restart "$unit.service" ;;
      launchd) launchctl kickstart -k "$LAUNCHD_DOMAIN/$(launchd_label "$unit")" ;;
    esac && echo "  restarted: $unit, so that it runs at this level" ||
      { echo "  could not restart $unit, which still runs at the old level" >&2; problems=1; }
  done <<<"$(critic_units)"
}

# critic_hook_files: the project's Claude settings that still call the critic.
critic_hook_files() {
  local file script="agents/release/critic-queue.sh"
  for file in "$PROJECT_DIR"/.claude/settings.json "$PROJECT_DIR"/.claude/settings.local.json; do
    grep -Fqs "$script" "$file" || continue
    # A permission rule may name the script too. A file jq cannot read counts.
    jq -e --arg script "$script" 'any(.hooks.PostToolUse[]?.hooks[]?; .command // "" | contains($script)) | not' \
      "$file" >/dev/null 2>&1 || printf '%s\n' "$file"
  done
}

unwire_shoulder() {
  local config harness env="$PROJECT_DIR/.agents/shoulder.env"
  # shellcheck source=agents/lib/shoulder-wire.sh
  . "$QUARTET_DIR/agents/lib/shoulder-wire.sh"
  while IFS= read -r config; do
    if [ -z "$config" ]; then continue
    elif [ "$DRY_RUN" = "1" ]; then echo "  would remove: the critic's hook in $config"
    else sw_unwire_claude "$config" || return 1; fi
  done <<<"$(critic_hook_files)"
  [ -f "$env" ] || return 0
  for harness in ${SHOULDER_HARNESSES//,/ }; do
    [ "$harness" = "claude" ] ||
      echo "  NOTICE: $(sw_config_path "$harness" "$PROJECT_DIR") still has Shipyard's critic hooks. Other projects may use them; remove them by hand if not."
  done
  if [ "$MODE" = "uninstall" ] && [ "$SHOULDER_HAS_CODEX" = "true" ] &&
    jq_from_json "$CFG_JSON" -e '.shoulder.require_feedback == true or .memory.mode? == "required"' >/dev/null; then
    echo "  NOTICE: Codex waits for the critic here until $CFG has neither require_feedback = true nor [memory] mode = \"required\"."
  fi
  if [ "$DRY_RUN" = "1" ]; then echo "  would remove: $env"; else rm -f "$env"; fi
}

# ---------- the deploy timer -------------------------------------------------
# kit/deploy/static-deploy.py checks the [deploy] settings and prints its units.
# The first line of a unit file names the project folder that it is for.
DEPLOY_UNIT="$PROJECT_NAME-deploy"
DEPLOY_MARK="# Written by Shipyard's install.sh for "
DEPLOY_HOME="$(cd "$PROJECT_DIR" && pwd -P)"

deploy_configured() { jq_from_json "$CFG_JSON" -e '._shipyard_level.deploy == true and has("deploy")' >/dev/null; }
deploy_unit_text() { # <service|timer>
  "$(toml_python_bin)" "$QUARTET_DIR/kit/deploy/static-deploy.py" --project "$PROJECT_DIR" --unit "$1"
}
deploy_unit_home() { sed -n "1s|^$DEPLOY_MARK||p" "$1" 2>/dev/null; } # "" when Shipyard did not write it
deploy_unit_is_ours() { # also when its folder is gone: then the project was moved
  local home; home="$(deploy_unit_home "$1")"
  [ -n "$home" ] && { [ "$home" = "$DEPLOY_HOME" ] || [ ! -d "$home" ]; }
}
earlier_deploy_units() { # those from before this project's project_name changed
  local file
  for file in "$SYSTEMD_DIR"/*-deploy.timer "$SYSTEMD_DIR"/*-deploy.service; do
    [ "$(deploy_unit_home "$file")" != "$DEPLOY_HOME" ] || basename "${file%.*}"
  done | sort -u | grep -Fvx -- "$DEPLOY_UNIT"
}
other_deployers() { # name the enabled timers that look like a deployer of the project's own
  local file unit
  for file in "$SYSTEMD_DIR/$PROJECT_NAME"-*deploy*.timer; do
    unit="$(basename "$file" .timer)"
    [ ! -f "$file" ] || [ -n "$(deploy_unit_home "$file")" ] || ! timer_enabled "$unit" ||
      echo "note: $unit.timer is enabled too. If it writes the same web root, switch it off, or the two undo each other's work:" \
        "systemctl --user disable --now $unit.timer"
  done
}

# preflight_deploy — refuse what cannot work before anything is written.
preflight_deploy() {
  local role unit file reason
  deploy_configured && [ "$SCHEDULER" = "systemd" ] || return 0
  require_tools dependency "a [deploy] table needs systemd" systemctl
  for role in $ROLES_LIST; do
    [ "$(theme_name "$role")" != "deploy" ] || {
      echo "the $role job and the deploy timer would both be called $DEPLOY_UNIT;" \
        "give the job another name with --theme" >&2
      return 2; }
  done
  for unit in "$DEPLOY_UNIT.service" "$DEPLOY_UNIT.timer"; do
    file="$SYSTEMD_DIR/$unit"
    [ -e "$file" ] || [ -L "$file" ] || file="$(systemctl --user show -p FragmentPath --value "$unit" 2>/dev/null)"
    [ -z "$file" ] || deploy_unit_is_ours "$file" || {
      echo "$file exists and was not written for $PROJECT_DIR by this installer." \
        "Remove or rename that unit first, or take the [deploy] table out of $CFG" >&2
      return 2; }
  done
  reason="$(deploy_unit_text service 2>&1)" || {
    printf 'install: fix [deploy] in %s first\n%s\n' "$CFG" "$reason" >&2
    return 2; }
}

install_deploy() {
  local kind
  remove_deploy "from before project_name changed" $(earlier_deploy_units)
  deploy_configured || {
    remove_deploy "${LEVEL:+level $LEVEL with }this config has no deploy" "$DEPLOY_UNIT"
    [ "${LEVEL:-0}" -lt 2 ] || echo "==> no deploy: $CFG has no [deploy] table (docs/OPERATIONS.md, \"Deploys\")"
    return 0; }
  if [ "$SCHEDULER" != "systemd" ]; then
    echo "==> deploys are scheduled with systemd only; here, run it yourself:" \
      "$(toml_python_bin) $QUARTET_DIR/kit/deploy/static-deploy.py --project $PROJECT_DIR"
    return 0
  fi
  echo "==> deploy timer"
  other_deployers
  [ -n "${QUARTET_NOTIFY_CMD:-}" ] ||
    echo "note: QUARTET_NOTIFY_CMD is not set, so nobody hears of a deploy that fails. Set it and run this again."
  [ "$DRY_RUN" = "1" ] || mkdir -p "$SYSTEMD_DIR"
  for kind in service timer; do
    write_or_show "$SYSTEMD_DIR/$DEPLOY_UNIT.$kind" "$DEPLOY_MARK$DEPLOY_HOME"$'\n'"$(deploy_unit_text "$kind")"$'\n'
  done
  if [ "$DRY_RUN" = "1" ]; then
    echo "  would: systemctl --user daemon-reload + enable --now $DEPLOY_UNIT.timer"
    return 0
  fi
  systemctl --user daemon-reload
  systemctl --user enable --now "$DEPLOY_UNIT.timer" 2>&1 | sed 's/^/  /'
  timer_enabled "$DEPLOY_UNIT" || { echo "  $DEPLOY_UNIT.timer: NOT ENABLED" >&2; problems=1; }
}

# remove_deploy <why> <unit>... — a deploy under way is left to finish: it ends
# with a whole site, and a stopped one might not.
remove_deploy() {
  local why="$1" unit
  shift
  for unit in ${@/%/.timer} ${@/%/.service}; do
    deploy_unit_is_ours "$SYSTEMD_DIR/$unit" || continue
    if [ "$DRY_RUN" = "1" ]; then
      echo "  would remove: $unit ($why)"
      continue
    fi
    [ "${unit%.timer}" = "$unit" ] || systemctl --user disable --now "$unit" >/dev/null 2>&1 || true
    rm -f "${SYSTEMD_DIR:?}/$unit"
    systemctl --user daemon-reload 2>/dev/null || true
    echo "  removed: $unit ($why)"
  done
}

# doctor_deploy — findings through run_doctor's emit. Another notify command or
# Python in the unit is not drift: both come from the shell that installed it.
doctor_deploy() {
  local kind file text python unit comparable='/^#/d; /^Environment=/d; s/^ExecStart="[^"]*"//'
  for unit in $(earlier_deploy_units); do
    emit "deploy: $unit.timer is from before project_name changed (re-run install.sh)"
  done
  if ! deploy_configured; then
    for kind in service timer; do
      ! deploy_unit_is_ours "$SYSTEMD_DIR/$DEPLOY_UNIT.$kind" ||
        emit "deploy: $DEPLOY_UNIT.$kind is there, but ${LEVEL:+level $LEVEL with }this config has no deploy (re-run install.sh)"
    done
    return 0
  fi
  [ "$SCHEDULER" = "systemd" ] || return 0
  other_deployers >&2
  for kind in service timer; do
    file="$SYSTEMD_DIR/$DEPLOY_UNIT.$kind"
    text="$(deploy_unit_text "$kind")" || { emit "deploy: ${text:-$(deploy_unit_text "$kind" 2>&1 | tail -1)}"; return 0; }
    if ! deploy_unit_is_ours "$file"; then
      emit "deploy: $DEPLOY_UNIT.$kind is missing, or not written by this installer (re-run install.sh)"
    elif [ "$(sed "$comparable" <<<"$text")" != "$(sed "$comparable" "$file")" ]; then
      emit "deploy: $DEPLOY_UNIT.$kind is not what [deploy] asks for (re-run install.sh)"
    elif python="$(sed -n 's/^ExecStart="\([^"]*\)".*/\1/p' "$file")" && [ -n "$python" ] && [ ! -x "$python" ]; then
      emit "deploy: $DEPLOY_UNIT.service runs $python, which is gone (re-run install.sh)"
    elif [ "$kind" = "timer" ] && ! timer_enabled "$DEPLOY_UNIT"; then
      emit "deploy: $DEPLOY_UNIT.timer is not enabled (re-run install.sh)"
    elif [ "$kind" = "service" ] && ! grep -q '^Environment="QUARTET_NOTIFY_CMD=' "$file"; then
      echo "note: $DEPLOY_UNIT.service has no QUARTET_NOTIFY_CMD, so nobody hears of a deploy that fails" >&2
    fi
  done
  [ ! -d "$SYSTEMD_DIR/$DEPLOY_UNIT.service.d" ] ||
    emit "dropin: $DEPLOY_UNIT.service.d present (it can override the unit's limits) — flag, never auto-removed"
}

# resolve_effective_roles — print the role set shared by install and Doctor.
# An explicit --agents list is authoritative and keeps caller order. Otherwise
# use configured timer keys union roles with a currently enabled canonical crew
# job, in canonical order. Only a genuinely fresh/undeclared project gets the
# historical four-role default.
resolve_effective_roles() {
  local role unit requested="${AGENTS//,/ }" timer_roles enabled=0 resolved=""
  if [ -n "$LEVEL" ]; then
    [ "$AGENTS_EXPLICIT" = "0" ] || {
      echo "--agents is not used with a level; list the roles in [install] agents" >&2
      return 2
    }
    jq_from_json "$CFG_JSON" -r '._shipyard_level.roles | join(" ")'
    return 0
  fi
  if [ "$AGENTS_EXPLICIT" = "1" ]; then
    [ -n "$requested" ] || {
      echo "--agents requires at least one role" >&2
      return 2
    }
    for role in $requested; do
      case " $QUARTET_ROLES " in
        *" $role "*) : ;;
        *)
          echo "unknown role in --agents: $role (want design,build,release,medic,scribe)" >&2
          return 2
          ;;
      esac
    done
    printf '%s\n' "$requested"
    return 0
  fi

  timer_roles="$(
    jq_from_json "$CFG_JSON" -r '(.install.timers // {}) | keys[]' 2>/dev/null
  )"
  for role in $QUARTET_ROLES; do
    # Not through a pipe: grep -q stops reading at the match, and pipefail then
    # reports a printf that was still writing as "no match".
    if grep -Fxq "$role" <<<"$timer_roles"; then
      resolved="${resolved:+$resolved }$role"
      continue
    fi
    enabled=0
    while IFS= read -r unit; do
      [ -n "$unit" ] || continue
      if timer_enabled "$unit"; then
        enabled=1
        break
      fi
    done <<<"$(crew_units_for_role "$role")"
    [ "$enabled" = "1" ] && resolved="${resolved:+$resolved }$role"
  done
  [ -n "$resolved" ] || resolved="build release medic scribe"
  printf '%s\n' "$resolved"
}

required_prompt_for_role() {
  case "$1" in
    build|release|medic|scribe)
      printf '%s/.agents/%s.md\n' "$PROJECT_DIR" "$1"
      ;;
    design) return 1 ;;
  esac
}

# Explicit prompt preflight is intentionally before any install write or
# scheduler call. Implicit selection may make read-only scheduler queries while
# resolving the enabled-role half of the eligibility union, but still performs
# no mutation before every required prompt is known to exist.
preflight_required_prompts() {
  local role prompt missing=""
  for role in $ROLES_LIST; do
    prompt="$(required_prompt_for_role "$role" || true)"
    [ -z "$prompt" ] || [ -f "$prompt" ] ||
      missing+="${missing:+$'\n'}  $role: $prompt"
  done
  [ -z "$missing" ] && return 0
  printf 'install: missing required project prompts\n%s\n' "$missing" >&2
  return 2
}

crew_manifest_path() {
  case "$SCHEDULER" in
    systemd) printf '%s/%s.service\n' "$SYSTEMD_DIR" "$1" ;;
    launchd) printf '%s/%s.plist\n' "$LAUNCHD_DIR" "$1" ;;
  esac
}

runner_path_from_manifest() {
  local role="$1" unit="$2" manifest
  manifest="$(crew_manifest_path "$unit")"
  case "$SCHEDULER" in
    systemd)
      grep -oE "/bin/bash [^ ]*agents/$role/runner.sh" "$manifest" 2>/dev/null | awk '{print $2}'
      ;;
    launchd)
      sed -n "s#.*<string>\\([^<]*agents/$role/runner.sh\\)</string>.*#\\1#p" "$manifest" | head -1
      ;;
  esac
}

# Check executable lookup as the service would perform it. Never execute the
# harness or expose arbitrary process environment values in doctor output.
doctor_watcher_harness() {
  local pid="$1" reviewer="$2" working_directory="$3"
  [[ "$pid" =~ ^[1-9][0-9]*$ ]] || return 1
  cat "/proc/$pid/environ" 2>/dev/null | python3 -I -B -c '
import os
import shutil
import sys

reviewer, cwd = sys.argv[1:]
environment = dict(item.split(b"=", 1) for item in
                   sys.stdin.buffer.read().split(b"\0") if b"=" in item)
if b"PATH" not in environment:
    sys.exit(1)
if (environment.get(b"CRITIC_HARNESS") or b"claude") != os.fsencode(reviewer):
    sys.exit(2)
try:
    os.chdir(cwd)
except OSError:
    sys.exit(1)
if shutil.which(reviewer, path=os.fsdecode(environment[b"PATH"])) is None:
    sys.exit(3)
' "$reviewer" "$working_directory"
}

# doctor_gates <gate-audit.py arguments>: one line per gate that exists but
# checks nothing. An audit that could not run is a finding too, never a pass.
doctor_gates() {
  local out rc
  out="$("$(toml_python_bin)" "$QUARTET_DIR/agents/lib/gate-audit.py" "$@" 2>&1)"
  rc=$?
  case "$rc" in
    0) : ;;
    1) printf '%s\n' "$out" ;;
    *) printf 'audit: could not run the gate checks: %s. Fix that, then run doctor again.\n' \
         "$(printf '%s' "$out" | tr '\n' ' ')" ;;
  esac
}

# run_doctor — read-only conformance audit. Prints `DOCTOR <class>: <detail>`
# one line per finding on stdout; a clean project prints a single line to
# STDERR and exits 0. Exit 1 iff any finding. Never writes, never mutates
# systemd. < 5s (fits inside a medic tick).
run_doctor() {
  local findings=0
  emit() { printf 'DOCTOR %s\n' "$1"; findings=$((findings+1)); }

  local qd_real; qd_real="$(cd "$QUARTET_DIR" && pwd -P)"
  local role u

  # Paused project: the only drift is a crew job that is still scheduled or a
  # shoulder watcher still running. Nothing is "expected" to be enabled.
  if [ "$INSTALL_PAUSED" = "true" ]; then
    for role in $QUARTET_ROLES; do
      while IFS= read -r u; do
        [ -z "$u" ] && continue
        timer_enabled "$u" && emit "paused: '$role' job $u is still enabled while [install] paused = true"
      done <<<"$(crew_units_for_role "$role")"
    done
    if [ "$SCHEDULER" = "systemd" ]; then
      local paused_watch
      paused_watch="${PROJECT_NAME}-$(role_display release "$CFG_JSON")-watch.service"
      if systemctl --user is-enabled "$paused_watch" >/dev/null 2>&1; then
        emit "paused: shoulder watcher $paused_watch is still enabled while [install] paused = true"
      fi
    fi
    ! deploy_unit_is_ours "$SYSTEMD_DIR/$DEPLOY_UNIT.timer" || ! timer_enabled "$DEPLOY_UNIT" ||
      echo "note: $DEPLOY_UNIT.timer still publishes new commits: paused is about the crew. To stop it too:" \
        "systemctl --user disable --now $DEPLOY_UNIT.timer" >&2
    [ "$findings" -eq 0 ] && echo "DOCTOR: clean (crew paused by [install] paused = true)"
    [ "$findings" -eq 0 ]
    return
  fi

  # Expected role set: [install.timers] keys ∪ roles with an enabled crew
  # job; installer default when both are empty. (The installed agent set is
  # not recorded in config, so this is the honest lower bound — extra
  # installed roles are tolerated, a scheduled-but-not-running role is caught.)
  local expected
  expected="$(resolve_effective_roles)" || return $?

  # (a) each expected role: an enabled crew unit whose ExecStart runner lives
  #     under $QUARTET_DIR (realpath-tolerant — the compat symlink path is ok).
  local gate_args=(--project "$PROJECT_DIR" --roles "$expected")
  for role in $expected; do
    local prompt
    prompt="$(required_prompt_for_role "$role" || true)"
    if [ -n "$prompt" ] && [ ! -f "$prompt" ]; then
      emit "prompt: expected '$role' project prompt missing: $prompt"
    fi
    local units; units="$(crew_units_for_role "$role")"
    if [ -z "$units" ]; then
      emit "unit: expected '$role' crew unit missing for $PROJECT_NAME"
      continue
    fi
    local any_enabled=0
    while IFS= read -r u; do
      [ -z "$u" ] && continue
      timer_enabled "$u" && any_enabled=1 && gate_args+=(--job "$(crew_manifest_path "$u")")
      local es es_base es_dir
      es="$(runner_path_from_manifest "$role" "$u")"
      es_base="${es%/agents/$role/runner.sh}"       # the claimed QUARTET_DIR
      if [ -d "$es_base" ]; then
        es_dir="$(cd "$es_base" && pwd -P)"          # realpath-tolerant (compat symlink ok)
      else
        es_dir="$es_base"                            # dangling path — compare text
      fi
      [ -n "$es" ] && [ "$es_dir" != "$qd_real" ] && \
        emit "unit: $u runner not under \$QUARTET_DIR (-> $es_dir, want $qd_real)"
    done <<<"$units"
    if [ "$any_enabled" != "1" ]; then
      case "$SCHEDULER" in
        systemd) emit "unit: '$role' present but its timer is not enabled" ;;
        launchd) emit "unit: '$role' present but its scheduler job is not enabled" ;;
      esac
    fi
  done

  # Gates that check nothing. Started here and read at the end, so that doctor
  # does not get slower.
  exec 3< <(doctor_gates "${gate_args[@]}")

  # (a2) the level: a job it does not run, and keys that contradict it.
  local above contradiction
  while read -r role above; do
    [ -z "$above" ] ||
      emit "level: '$role' job $above is still installed, but level $LEVEL ($LEVEL_NAME) does not run it (re-run install.sh)"
  done <<<"$(crew_jobs_above_level)"
  while IFS= read -r contradiction; do
    [ -z "$contradiction" ] || emit "level: $contradiction"
  done <<<"$(level_py check)"
  if ! crew_role_runs release "$CFG_JSON"; then
    while IFS= read -r above; do
      [ -z "$above" ] || emit "level: the release critic's hook is still in $above, but level $LEVEL ($LEVEL_NAME) does not run it (re-run install.sh)"
    done <<<"$(critic_hook_files)"
  fi

  # (a3) the deploy timer.
  doctor_deploy

  # (b) more than one crew unit per role for this project = stale duplicate
  #     (an old display-name unit left beside its successor — the sweep target).
  for role in $QUARTET_ROLES; do
    local list n; list="$(crew_units_for_role "$role")"
    n="$(printf '%s\n' "$list" | sed '/^$/d' | wc -l | tr -d ' ')"
    [ "$n" -gt 1 ] && emit "stale: $n units run the '$role' runner ($(printf '%s\n' "$list" | sed '/^$/d' | paste -sd, -)) — expected 1"
  done

  # (c) foreign systemd drop-in on a crew unit (e.g. a self-written budget
  #     override). launchd has no drop-in mechanism.
  if [ "$SCHEDULER" = "systemd" ]; then
    for role in $QUARTET_ROLES; do
      while IFS= read -r u; do
        [ -z "$u" ] && continue
        [ -d "$SYSTEMD_DIR/$u.service.d" ] && \
          emit "dropin: $u.service.d present (foreign env override) — flag, never auto-removed"
      done <<<"$(crew_units_for_role "$role")"
    done
  fi

  # (d) retired config keys/sections (USD-era caps, retired vocabulary). The
  #     retired words are assembled from split strings so this file never
  #     contains them literally (the conformance grep scans install.sh too).
  local a="au""gur" g="guar""dian" dre hit
  dre="^[[:space:]]*budget[[:space:]]*=[[:space:]]*[0-9]+\.|^[[:space:]]*budget_hook[[:space:]]*=|^[[:space:]]*budget_daily[[:space:]]*=|^[[:space:]]*budget_incident[[:space:]]*=|^[[:space:]]*claude_usd[[:space:]]*=|max-budget-usd|^[[:space:]]*sync_to_${a}[[:space:]]*=|^[[:space:]]*${a}_can_merge[[:space:]]*=|^[[:space:]]*\[${a}\]|^[[:space:]]*\[${g}\]"
  while IFS= read -r hit; do
    [ -z "$hit" ] && continue
    emit "config: retired key/section — $hit"
  done <<<"$(grep -nE "$dre" "$CFG" 2>/dev/null)"

  # (e) repository-local Git identity policy — strictly opt-in. An absent root
  #     policy file performs no local Git reads and emits no findings.
  local identity_policy_json="" identity_enabled=false
  local identity_name identity_owner
  if [ -f "$IDENTITY_POLICY_FILE" ]; then
    identity_policy_json="$(
      load_config_json "$IDENTITY_POLICY_FILE" 2>/dev/null
    )" || emit "identity: tracked policy is malformed"
    if [ -n "$identity_policy_json" ]; then
      identity_enabled="$(
        jq_from_json "$identity_policy_json" -r \
          '(.git_identity.enforce // false) == true'
      )"
    fi
  fi
  if [ "$identity_enabled" = "true" ]; then
    identity_name="$(jq_from_json "$identity_policy_json" -r '.git_identity.name // empty')"
    identity_owner="$(jq_from_json "$CFG_JSON" -r '.project_owner // empty')"
    if [ -z "$identity_name" ]; then
      emit "identity: tracked name is missing"
    elif [ -n "$identity_owner" ] && [ "$identity_name" != "$identity_owner" ]; then
      emit "identity: tracked name must match project_owner"
    fi

    local identity_local_name identity_local_email identity_canonical_email
    local identity_hooks
    identity_local_name="$(
      git -C "$PROJECT_DIR" config --local --get-all user.name 2>/dev/null || true
    )"
    identity_local_email="$(
      git -C "$PROJECT_DIR" config --local --get-all user.email 2>/dev/null || true
    )"
    identity_canonical_email="$(
      git -C "$PROJECT_DIR" config --local --get-all \
        shipyard.identityEmail 2>/dev/null || true
    )"
    identity_hooks="$(
      git -C "$PROJECT_DIR" config --local --get-all core.hooksPath 2>/dev/null || true
    )"

    [ "$identity_local_name" = "$identity_name" ] ||
      emit "identity: local user.name does not match tracked name"
    case "$identity_canonical_email" in
      "") emit "identity: local canonical email is missing" ;;
      *$'\n'*) emit "identity: local canonical email must have one value" ;;
    esac
    if [ -n "$identity_canonical_email" ] &&
       [[ "$identity_canonical_email" != *$'\n'* ]] &&
       [ "$identity_local_email" != "$identity_canonical_email" ]; then
      emit "identity: local user.email does not match canonical email"
    fi
    # The gate hooks run the folder they replaced.
    case "$identity_hooks" in */shipyard-hooks) identity_hooks="$(gate_git config --local --get shipyard.previousHooksPath)" ;; esac
    [ "$identity_hooks" = ".githooks" ] ||
      emit "identity: core.hooksPath must be .githooks"
  fi

  # (f) each installer-owned skill link resolves (realpath) into
  #     $QUARTET_DIR/skills/. Codex natively discovers the .agents/skills
  #     root; .claude/skills remains the Claude/Hermes compatibility root.
  local qskills; qskills="$(cd "$QUARTET_DIR/skills" 2>/dev/null && pwd -P || true)"
  local skill link tgt skill_root skill_label
  for skill_root in "$PROJECT_DIR/.claude/skills" "$PROJECT_DIR/.agents/skills"; do
    skill_label=""
    [ "$skill_root" = "$PROJECT_DIR/.agents/skills" ] && skill_label="codex "
    for skill in $GENERIC_SKILLS; do
      link="$skill_root/$skill"
      if tgt="$(own_skill_note "$PROJECT_DIR" "$skill" "$link")"; then
        if links_shared "$link"; then
          emit "skill: $link still leads to the shared $skill, beside this project's own (run install.sh --relink)"
        fi
        # Committed, it is the project's choice. Otherwise it may be a copy that
        # replaced the shared one by accident. One line covers both roots.
        if [ -n "$skill_label" ]; then continue; fi
        if [ -n "$(git -C "$PROJECT_DIR" ls-files -- ".claude/skills/$skill/*" ".agents/skills/$skill/*" 2>/dev/null)" ]; then
          printf 'note: %s\n' "$tgt" >&2
        else
          emit "skill: to keep your own $skill, commit it (git add -f). $tgt"
        fi
        continue
      fi
      if [ ! -e "$link" ] && [ ! -L "$link" ]; then
        emit "${skill_label}skill: $skill symlink missing"; continue
      fi
      tgt="$(readlink -f "$link" 2>/dev/null || true)"
      case "$tgt" in
        "$qskills"/*) : ;;
        *) emit "${skill_label}skill: $skill does not resolve into \$QUARTET_DIR/skills (-> ${tgt:-broken})" ;;
      esac
    done
  done

  # (f) the cross-harness skill bridge is present. Its content is deliberately
  # not audited: an existing AGENTS.md is project-owned and must never be
  # rewritten by Shipyard.
  if [ ! -e "$PROJECT_DIR/AGENTS.md" ] && [ ! -L "$PROJECT_DIR/AGENTS.md" ]; then
    emit "skill bridge: AGENTS.md missing"
  fi

  # (g) dead hook wiring in the same Claude settings target shoulder wiring
  #     owns. A tracked settings.json is policy, so the local sibling is used.
  # shellcheck source=agents/lib/shoulder-wire.sh
  . "$QUARTET_DIR/agents/lib/shoulder-wire.sh"
  local settings cmd tok path
  settings="$(sw_config_path claude "$PROJECT_DIR")"
  if [ -f "$settings" ]; then
    while IFS= read -r cmd; do
      [ -z "$cmd" ] && continue
      for tok in $(grep -oE '[A-Za-z0-9_./${}~-]+\.(sh|py|js|ts|mjs|cjs)' <<<"$cmd"); do
        path="$tok"
        path="${path//\$\{CLAUDE_PROJECT_DIR\}/$PROJECT_DIR}"
        path="${path//\$CLAUDE_PROJECT_DIR/$PROJECT_DIR}"
        path="${path//\$PWD/$PROJECT_DIR}"
        case "$path" in
          *'$'*) continue ;;                 # still-unresolved var — can't test
          /*) : ;;
          *)  path="$PROJECT_DIR/$path" ;;
        esac
        [ -e "$path" ] || emit "hook: settings.json command references missing file $tok"
      done
    done <<<"$(jq -r '.hooks // {} | .. | .command? // empty' "$settings" 2>/dev/null)"
  fi

  # (h) legacy per-project launcher scripts / crontab lines.
  #     Without a crew the project's own scripts may have any name.
  local legacy_name legacy dir
  for role in $QUARTET_ROLES; do
    crew_role_runs "$role" "$CFG_JSON" || continue
    dir="$(dir_for_role "$role")"
    legacy_name="$(role_display "$role" '{}')"
    legacy="$PROJECT_DIR/scripts/${PROJECT_NAME}-${legacy_name}.sh"
    [ -f "$legacy" ] || continue
    grep -q "$QUARTET_DIR/agents/$dir/runner.sh" "$legacy" 2>/dev/null && continue  # harmless shim
    emit "launcher: legacy $legacy (not a shim) — pre-crew launcher"
  done
  local cron_pat cron_hit
  cron_pat="$(legacy_cron_pattern)"
  while IFS= read -r cron_hit; do
    [ -z "$cron_hit" ] && continue
    emit "cron: legacy launcher entry — $cron_hit"
  done <<<"$([ "$HAS_CREW" = "0" ] || crontab -l 2>/dev/null | grep -E "$cron_pat" || true)"

  # (i) hub-only: the design-loop decision ledger mirror. When this project
  #     holds the dispatch's hub ledger (data/news/decisions.jsonl), every
  #     mentat decision must be mirrored into the target project's own
  #     data/decisions.jsonl (sibling of the hub dir). Generic sibling
  #     resolution — no absolute path baked in. Skipped when the hub ledger
  #     is absent (every non-hub project).
  local news="$PROJECT_DIR/data/news/decisions.jsonl" base proj pledger id
  if [ -f "$news" ]; then
    base="$(dirname "$PROJECT_DIR")"
    for proj in $(jq -r 'select((.id // "")|startswith("mentat:")) | .project // empty' "$news" 2>/dev/null | sort -u); do
      pledger="$base/$proj/data/decisions.jsonl"
      [ -f "$pledger" ] || continue
      for id in $(jq -r --arg p "$proj" 'select(.project==$p and ((.id // "")|startswith("mentat:"))) | .id' "$news" 2>/dev/null); do
        grep -q "\"$id\"" "$pledger" || \
          emit "ledger: mentat decision $id ($proj) not mirrored to $proj/data/decisions.jsonl"
      done
    done
  fi

  # (j) shoulder-mode wiring drift — only when this project OPTED IN (config
  #     auto_wire, a delivery env, or an installed watcher). A project that
  #     never enabled shoulder mode is not drifted for lacking this surface.
  local sh_auto sh_env sh_release_display sh_watch_base sh_watch_unit sh_watch_path
  sh_auto="$SHOULDER_AUTO"
  sh_env="$PROJECT_DIR/.agents/shoulder.env"
  sh_release_display="$(role_display release "$CFG_JSON")"
  sh_watch_base="${PROJECT_NAME}-${sh_release_display}-watch"
  case "$SCHEDULER" in
    systemd)
      sh_watch_unit="$sh_watch_base.service"
      sh_watch_path="$SYSTEMD_DIR/$sh_watch_unit"
      ;;
    launchd)
      sh_watch_unit="$(launchd_label "$sh_watch_base")"
      sh_watch_path="$LAUNCHD_DIR/$sh_watch_base.plist"
      ;;
  esac
  if crew_role_runs release "$CFG_JSON" &&
     { [ "$sh_auto" = "true" ] || [ -f "$sh_env" ] || [ -f "$sh_watch_path" ]; }; then
    # shellcheck source=agents/lib/shoulder-wire.sh
    . "$QUARTET_DIR/agents/lib/shoulder-wire.sh"
    local sh_h sh_critic sh_cfg sh_q sh_feedback sh_stop sh_namespace sh_command
    local sh_definition expected sh_loaded sh_old_ifs
    sh_critic="$SHOULDER_CRITIC_HARNESS"
    sh_old_ifs="$IFS"; IFS=,
    for sh_h in $SHOULDER_HARNESSES; do
      IFS="$sh_old_ifs"
      sh_namespace=""
      [ "$SHOULDER_MULTI" != "true" ] || [ "$sh_h" = "$SHOULDER_HARNESS" ] || sh_namespace="$sh_h"
      sh_cfg="$(sw_config_path "$sh_h" "$PROJECT_DIR")"
      sh_q="$QUARTET_DIR/agents/release/critic-queue-${sh_h}.sh"
      [ "$sh_h" = "claude" ] && sh_q="$QUARTET_DIR/agents/release/critic-queue.sh"
      if [ "$sh_h" = "codex" ]; then
        sh_feedback="$QUARTET_DIR/agents/release/critic-codex-feedback.sh"
        sh_stop="$QUARTET_DIR/agents/release/critic-stop-gate-codex.sh"
      if [ "$SHOULDER_MULTI" = "true" ] && [ -n "$sh_namespace" ]; then
        if [ ! -f "$sh_cfg" ] || ! sw_codex_bundle_scoped_wired \
             "$sh_cfg" "$PROJECT_DIR" "$sh_q" "$sh_feedback" "$sh_stop" "$sh_namespace"; then
          emit "shoulder: codex three-hook definition missing in $sh_cfg (run install.sh --wire-shoulder)"
        else
          sh_definition="$(sw_codex_scoped_definition_hash \
            "$PROJECT_DIR" "$sh_q" "$sh_feedback" "$sh_stop" "$sh_namespace")"
          if ! sw_codex_runtime_verified "$PROJECT_DIR" "$sh_definition"; then
            emit "shoulder: codex configured but trust/runtime unverified since install"
          fi
        fi
      elif [ ! -f "$sh_cfg" ] ||
           ! sw_codex_bundle_wired \
             "$sh_cfg" "$PROJECT_DIR" "$sh_q" "$sh_feedback" "$sh_stop"; then
        emit "shoulder: codex three-hook definition missing in $sh_cfg (run install.sh --wire-shoulder)"
      else
        sh_definition="$(sw_codex_definition_hash \
          "$PROJECT_DIR" "$sh_q" "$sh_feedback" "$sh_stop")"
        if ! sw_codex_runtime_verified "$PROJECT_DIR" "$sh_definition"; then
          emit "shoulder: codex configured but trust/runtime unverified since install"
        fi
      fi
      else
        sh_command="$sh_q"
        [ -z "$sh_namespace" ] || sh_command="CRITIC_QUEUE_NAMESPACE=$sh_namespace CRITIC_AUTHOR_HARNESS=$sh_h /bin/bash $sh_q"
        if [ ! -f "$sh_cfg" ] || ! sw_wired "$sh_h" "$sh_cfg" "$sh_command"; then
          emit "shoulder: $sh_h capture hook not wired in $sh_cfg (run install.sh --wire-shoulder)"
        fi
      fi
      IFS=,
    done
    IFS="$sh_old_ifs"

    if [ ! -f "$sh_env" ]; then
      emit "shoulder: delivery env $sh_env missing (run install.sh --wire-shoulder)"
    else
      expected="$(printf 'CRITIC_PROJECT_DIR=%q' "$PROJECT_DIR")"
      grep -Fxq "$expected" "$sh_env" ||
        emit "shoulder: delivery env missing canonical CRITIC_PROJECT_DIR"
      expected="$(printf 'CRITIC_HARNESS=%q' "$sh_critic")"
      grep -Fxq "$expected" "$sh_env" ||
        emit "shoulder: delivery env missing configured CRITIC_HARNESS"
      expected="$(printf 'CRITIC_NOTE_HARNESS=%q' "$SHOULDER_HARNESS")"
      grep -Fxq "$expected" "$sh_env" ||
        emit "shoulder: delivery env missing authoring CRITIC_NOTE_HARNESS"
      if [ "$SHOULDER_MULTI" = "true" ]; then
        grep -Fxq "CRITIC_MULTI_AUTHOR=true" "$sh_env" ||
          emit "shoulder: delivery env missing multi-author mode"
        grep -Fxq "CRITIC_AUTHOR_HARNESSES=$SHOULDER_HARNESSES" "$sh_env" ||
          emit "shoulder: delivery env missing configured author list"
      fi
    fi

    if [ "$SCHEDULER" = "systemd" ]; then
      if [ ! -f "$sh_watch_path" ]; then
        emit "shoulder: watcher unit $sh_watch_unit missing"
      else
        grep -Fxq "WorkingDirectory=$PROJECT_DIR" "$sh_watch_path" ||
          emit "shoulder: watcher WorkingDirectory is not canonical"
        grep -Fxq "Environment=PATH=$SYSTEMD_CREW_PATH" "$sh_watch_path" ||
          emit "shoulder: watcher lacks the installed crew PATH (refresh the watcher with --wire-shoulder)"
        grep -Fxq "EnvironmentFile=-$sh_env" "$sh_watch_path" ||
          emit "shoulder: watcher EnvironmentFile is missing or stale"
        grep -Fxq \
          "ExecStart=/bin/bash $QUARTET_DIR/agents/release/critic-watch.sh --project $PROJECT_DIR" \
          "$sh_watch_path" ||
          emit "shoulder: watcher ExecStart is missing or non-canonical"
        local sh_active=false sh_pid
        if systemctl --user is-active "$sh_watch_unit" >/dev/null 2>&1; then
          sh_active=true
        else
          emit "shoulder: watcher unit $sh_watch_unit is not active"
        fi
        sh_loaded="$(
          systemctl --user show "$sh_watch_unit" \
            --property=FragmentPath \
            --property=ExecStart \
            --property=EnvironmentFiles \
            --property=MainPID 2>/dev/null
        )" || sh_loaded=""
        if [ -z "$sh_loaded" ]; then
          emit "shoulder: loaded watcher definition could not be inspected"
        else
          grep -Fxq "FragmentPath=$sh_watch_path" <<<"$sh_loaded" ||
            emit "shoulder: loaded watcher FragmentPath is stale"
          grep -Fq \
            "$QUARTET_DIR/agents/release/critic-watch.sh --project $PROJECT_DIR" \
            <<<"$sh_loaded" ||
            emit "shoulder: loaded watcher ExecStart is stale"
          grep -Fq "$sh_env" <<<"$sh_loaded" ||
            emit "shoulder: loaded watcher EnvironmentFile is stale"
          if [ "$sh_active" = true ]; then
            sh_pid="$(sed -n 's/^MainPID=//p' <<<"$sh_loaded")"
            doctor_watcher_harness "$sh_pid" "$sh_critic" "$PROJECT_DIR"
            case $? in
              0) ;;
              2) emit "shoulder: running watcher critic differs from configured $sh_critic (refresh and restart $sh_watch_unit)" ;;
              3) emit "shoulder: $sh_critic is not executable on the running watcher PATH (check the CLI installation and $sh_watch_unit environment)" ;;
              *) emit "shoulder: could not verify the running watcher environment (check $sh_watch_unit MainPID and procfs access)" ;;
            esac
          fi
        fi
      fi
    elif [ "$SCHEDULER" = "launchd" ]; then
      if [ ! -f "$sh_watch_path" ]; then
        emit "shoulder: watcher plist $sh_watch_path missing"
      else
        plutil -lint "$sh_watch_path" >/dev/null 2>&1 ||
          emit "shoulder: watcher plist is malformed"
        grep -Fq "<string>$(xml_escape "$QUARTET_DIR/agents/release/critic-watch.sh")</string>" \
          "$sh_watch_path" || emit "shoulder: watcher program is missing or stale"
        grep -Fq "<string>$(xml_escape "$PROJECT_DIR")</string>" \
          "$sh_watch_path" || emit "shoulder: watcher project is missing or stale"
        grep -Fq "<string>$(xml_escape "$sh_env")</string>" \
          "$sh_watch_path" || emit "shoulder: watcher delivery env is missing or stale"
        grep -Fq '<key>KeepAlive</key><true/>' "$sh_watch_path" ||
          emit "shoulder: watcher KeepAlive is missing"
        sh_loaded="$(launchctl print "$LAUNCHD_DOMAIN/$sh_watch_unit" 2>/dev/null)" ||
          sh_loaded=""
        if [ -z "$sh_loaded" ]; then
          emit "shoulder: watcher $sh_watch_unit is not loaded"
        elif ! grep -Fq 'state = running' <<<"$sh_loaded"; then
          emit "shoulder: watcher $sh_watch_unit is not running"
        fi
      fi
    fi
  fi

  # (k) project rules memory — opt-in only. The helper's status path validates
  #     source/cache/receipt identities without building an index, touching a
  #     receipt, calling a model, or reading ledger prose into this output.
  local memory_helper="$QUARTET_DIR/agents/lib/rules-memory.py"
  local memory_doc="" memory_rc=0 memory_configured memory_state memory_errors
  local memory_index memory_embedding memory_receipt memory_code memory_action
  memory_configured=false
  if jq -e '.memory | type == "object"' <<<"$CFG_JSON" >/dev/null 2>&1; then
    memory_doc="$(python3 -B "$memory_helper" status --project "$PROJECT_DIR" 2>/dev/null)"
    memory_rc=$?
    memory_configured="$(jq -r '.configured // false' <<<"$memory_doc" 2>/dev/null || echo invalid)"
  fi
  if [ "$memory_configured" = "true" ]; then
    memory_state="$(jq -r '.state // "invalid"' <<<"$memory_doc")"
    if [ "$memory_rc" -ne 0 ] || [ "$memory_state" != "ready" ]; then
      memory_errors="$(jq -r '[.errors[]?.code] | unique | join(",")' <<<"$memory_doc" 2>/dev/null)"
      [ -n "$memory_errors" ] || memory_errors="status_unavailable"
      emit "memory: state=invalid errors=$memory_errors action=run shipyard memory validate"
    else
      memory_embedding="$(jq -r '.embedding.available // false' <<<"$memory_doc")"
      if [ "$memory_embedding" != "true" ]; then
        emit "memory: embedding=unavailable action=repair [memory].vector_backend configuration"
      fi
      memory_index="$(jq -r '.index.state // "invalid"' <<<"$memory_doc")"
      case "$memory_index" in
        fresh|not_applicable) : ;;
        *)
          memory_code="$(jq -r '.index.error_code // "none"' <<<"$memory_doc")"
          memory_action="$(jq -r '.index.action // "run a bounded shipyard memory query"' <<<"$memory_doc")"
          emit "memory: index=$memory_index code=$memory_code action=$memory_action"
          ;;
      esac
      memory_receipt="$(jq -r '.receipt.state // "invalid"' <<<"$memory_doc")"
      case "$memory_receipt" in
        absent|complete) : ;;
        *)
          memory_code="$(jq -r '.receipt.error_code // "none"' <<<"$memory_doc")"
          memory_action="$(jq -r '.receipt.action // "run a fresh exact-diff review"' <<<"$memory_doc")"
          emit "memory: receipt=$memory_receipt code=$memory_code action=$memory_action"
          ;;
      esac
    fi
  elif [ "$memory_configured" = "invalid" ] ||
       jq -e 'has("memory")' <<<"$CFG_JSON" >/dev/null 2>&1; then
    emit "memory: state=invalid errors=status_unavailable action=run shipyard memory validate"
  fi

  # (l) ticket lifecycle drift — every ticket must sit in the folder its
  #     `Status:` line implies. The deterministic engine is the authority.
  #     Exit 1 = drift (one finding per misfiled ticket — blocking, which is
  #     the point); exit 3 = the project has no lifecycle layout configured, so
  #     a flat project is NOT a finding; exit 2 = the engine could not run.
  local lc_engine="$QUARTET_DIR/scripts/ticket-lifecycle.sh" lc_out lc_rc
  if [ -f "$lc_engine" ]; then
    lc_out="$("$BASH_BIN" "$lc_engine" --project "$PROJECT_DIR" --check 2>/dev/null)"
    lc_rc=$?
    case "$lc_rc" in
      0|3) : ;;
      1)
        while IFS= read -r hit; do
          [ -z "$hit" ] && continue
          emit "lifecycle: ${hit#MISFILED: }"
        done <<<"$lc_out"
        ;;
      *) emit "lifecycle: ticket-lifecycle.sh --check could not run (exit $lc_rc)" ;;
    esac
  fi

  # (m) worktree hygiene. The rules section must be in both rules files, and
  #     the two leftovers that outlive a session are reported: a worktree whose
  #     directory is gone or whose branch is already in trunk, and any stash.
  #     A dirty tree is NOT a finding here: it is the normal state of work in
  #     progress and the build pre-flight already reports it per run.
  local hy_file hy_state
  if [ -f "$HYGIENE_SECTION_SRC" ]; then
    while IFS= read -r hy_file; do
      # A missing AGENTS.md is already the skill-bridge finding above.
      [ "$hy_file" = "AGENTS.md" ] && [ ! -e "$PROJECT_DIR/AGENTS.md" ] && continue
      hy_state="$(hygiene_section_py state "$PROJECT_DIR/$hy_file" 2>/dev/null)"
      [ "$hy_state" = "current" ] \
        || emit "hygiene: $hy_file worktree hygiene section ${hy_state:-unreadable} (run install.sh --relink)"
    done < <(hygiene_rules_files)
  fi
  doctor_principles
  if git -C "$PROJECT_DIR" rev-parse --git-dir >/dev/null 2>&1; then
    local hy_trunk hy_main hy_path="" hy_head="" hy_branch="" hy_prunable=0 hy_line hy_stashes hy_now
    hy_trunk="$(jq -r '.branch // empty' <<<"$CFG_JSON")"
    [ -n "$hy_trunk" ] || hy_trunk="$(git -C "$PROJECT_DIR" symbolic-ref --short refs/remotes/origin/HEAD 2>/dev/null | sed 's|^origin/||')"
    hy_main="$(git -C "$PROJECT_DIR" rev-parse --show-toplevel 2>/dev/null)"
    hy_now="$(date +%s)"
    hygiene_worktree() {
      [ -n "$hy_path" ] && [ "$hy_path" != "$hy_main" ] || return 0
      if [ "$hy_prunable" = "1" ]; then
        emit "hygiene: worktree $hy_path is prunable (directory gone; run git worktree prune)"
        return 0
      fi
      [ -n "$hy_trunk" ] && [ -n "$hy_head" ] || return 0
      git -C "$PROJECT_DIR" merge-base --is-ancestor "$hy_head" "$hy_trunk" 2>/dev/null || return 0
      [ -z "$(git -C "$hy_path" status --porcelain 2>/dev/null)" ] || return 0
      # A worktree cut from trunk moments ago has no commits of its own yet.
      local hy_touched
      hy_touched="$(stat -c %Y "$hy_path" 2>/dev/null || stat -f %m "$hy_path" 2>/dev/null || echo "$hy_now")"
      [ $(( hy_now - hy_touched )) -ge 86400 ] || return 0
      emit "hygiene: worktree $hy_path is stale (${hy_branch:-detached} is already in $hy_trunk; remove it)"
    }
    while IFS= read -r hy_line; do
      case "$hy_line" in
        "worktree "*) hygiene_worktree; hy_path="${hy_line#worktree }"; hy_head=""; hy_branch=""; hy_prunable=0 ;;
        "HEAD "*)     hy_head="${hy_line#HEAD }" ;;
        "branch "*)   hy_branch="${hy_line#branch refs/heads/}" ;;
        prunable*)    hy_prunable=1 ;;
      esac
    done < <(git -C "$PROJECT_DIR" worktree list --porcelain 2>/dev/null)
    hygiene_worktree
    hy_stashes="$(git -C "$PROJECT_DIR" stash list 2>/dev/null | grep -c . || true)"
    [ "${hy_stashes:-0}" -gt 0 ] && emit "hygiene: $hy_stashes stash(es) left behind (apply or drop them)"
  fi

  # They count once the project has a level. Before that they are notes, so an
  # existing install's findings and exit code do not change under it.
  while IFS= read -r hit <&3; do
    if [ -n "$LEVEL" ]; then emit "$hit"; else printf 'note: %s\n' "$hit" >&2; fi
  done
  exec 3<&-

  # (n) the commit, push and CI checks of level 1 and up.
  doctor_gate_kit

  if [ "$findings" -eq 0 ]; then
    echo "doctor: $PROJECT_NAME crew install clean" >&2
    return 0
  fi
  echo "doctor: $PROJECT_NAME — $findings finding(s)" >&2
  return 1
}

# run_uninstall — remove exactly the installer-owned surface for this project:
# its scheduler jobs (any role, enabled or not), the release critic with its
# hook, and the shared-skill symlinks that resolve into $QUARTET_DIR/skills. Everything else (.agents/
# incl. config + prompts + gates.md, data/, tmp/) is deliberately left.
# Honors --dry-run (prints the identical plan, writes nothing). Invariant:
# `--uninstall` then a normal install reproduces a fresh install's unit set.
run_uninstall() {
  echo "==> uninstall crew for $PROJECT_NAME ($PROJECT_DIR)"
  [ "$DRY_RUN" = "1" ] && echo "  (dry-run — no changes will be made)"

  # 1. crew scheduler jobs (dedup across roles).
  local seen=" " u role touched=0 wire=""
  [ -z "$(critic_units)" ] || wire=" --wire-shoulder"
  for role in $QUARTET_ROLES; do
    while IFS= read -r u; do
      [ -z "$u" ] && continue
      case "$seen" in *" $u "*) continue ;; esac
      seen+="$u "
      touched=1
      if [ "$DRY_RUN" = "1" ]; then
        case "$SCHEDULER" in
          systemd) echo "  would disable + remove: $u.{service,timer}" ;;
          launchd) echo "  would bootout + remove: $u.plist" ;;
        esac
      else
        remove_crew_unit "$u"
        case "$SCHEDULER" in
          systemd) echo "  removed: $u.{service,timer}" ;;
          launchd) echo "  removed: $u.plist" ;;
        esac
      fi
    done <<<"$(crew_units_for_role "$role"; [ "$role" != "release" ] || critic_units)"
  done
  [ "$touched" = "0" ] && echo "  (no crew units found for $PROJECT_NAME)"
  if [ "$SCHEDULER" = "systemd" ] && [ "$HAS_CREW$touched" != "00" ]; then
    if [ "$DRY_RUN" = "1" ]; then echo "  would: systemctl --user daemon-reload"
    else systemctl --user daemon-reload; fi
  fi
  unwire_shoulder || true

  remove_deploy uninstall "$DEPLOY_UNIT" $(earlier_deploy_units)

  # 2. shared-skill symlinks in both discovery roots — only ones that resolve
  #    into $QUARTET_DIR/skills.
  local qskills; qskills="$(cd "$QUARTET_DIR/skills" 2>/dev/null && pwd -P || true)"
  local skill link tgt skill_root
  for skill_root in "$PROJECT_DIR/.claude/skills" "$PROJECT_DIR/.agents/skills"; do
    for skill in $GENERIC_SKILLS; do
      link="$skill_root/$skill"
      if [ ! -L "$link" ]; then
        [ -e "$link" ] && echo "  kept (real file/dir, not a symlink): $link"
        continue
      fi
      tgt="$(readlink -f "$link" 2>/dev/null || true)"
      case "$tgt" in
        "$qskills"/*)
          if [ "$DRY_RUN" = "1" ]; then echo "  would remove symlink: $link"
          else rm -f "$link"; echo "  removed symlink: $link"; fi ;;
        *) echo "  kept (resolves outside \$QUARTET_DIR/skills): $link -> ${tgt:-broken}" ;;
      esac
    done
  done

  remove_gates
  if [ "$DRY_RUN" = "0" ]; then unregister_project
  elif [ -n "$(registered_lines)" ]; then echo "  would remove: this project's line in $PROJECT_REGISTRY"; fi

  # 3. the deliberate leave-behind — NOT installer-owned.
  echo "  left in place (not installer-owned):"
  echo "    $PROJECT_DIR/.agents/   (config.toml, prompts, gates.md)"
  echo "    $PROJECT_DIR/data/      (events, decisions, results)"
  echo "    $PROJECT_DIR/tmp/"
  echo "    the sections Shipyard wrote in CLAUDE.md and AGENTS.md (delete them if you do not want them)"
  local releases="$HOME/.local/state/shipyard/deploy/$PROJECT_NAME"
  [ ! -d "$releases" ] || echo "    $releases/   (kept releases and the record of the deploys)"
  if [ "$DRY_RUN" = "1" ]; then
    echo "uninstall: DRY RUN — nothing changed"
  else
    echo "uninstall: $PROJECT_NAME crew removed (reinstall with: install.sh --project $PROJECT_DIR$wire)"
  fi
  return 0
}

# Projects without a crew job are invisible to scripts/reconcile-skills.sh --all,
# which finds the others through their scheduler jobs. One line per project:
# <the checkout it was last installed from><TAB><project>.
PROJECT_REGISTRY="$HOME/.config/shipyard/projects"
PROJECT_REAL="$(cd "$PROJECT_DIR" && pwd -P)"
registry_line() { printf '%s\t%s\n' "$(cd "$QUARTET_DIR" && pwd -P)" "$PROJECT_REAL"; }
registered_lines() { P="$PROJECT_REAL" awk -F'\t' '$2 == ENVIRON["P"]' "$PROJECT_REGISTRY" 2>/dev/null; }
write_registry() { # <this project's line, or nothing>
  local scratch lock="$PROJECT_REGISTRY.lock" tries=0 rc=0   # a list that cannot be read is left alone
  mkdir -p "$(dirname "$PROJECT_REGISTRY")" && scratch="$(mktemp "$PROJECT_REGISTRY.XXXXXX")" || return 1
  # Another install may be writing. After 5 seconds the lock is a leftover.
  until mkdir "$lock" 2>/dev/null || [ "$((tries += 1))" -gt 50 ]; do sleep 0.1; done
  { { [ ! -f "$PROJECT_REGISTRY" ] || P="$PROJECT_REAL" awk -F'\t' '$2 != ENVIRON["P"]' "$PROJECT_REGISTRY"; } &&
    { [ -z "$1" ] || printf '%s\n' "$1"; }; } >"$scratch" &&
    mv "$scratch" "$(readlink -f "$PROJECT_REGISTRY")" || { rm -f "$scratch"; rc=1; }
  rmdir "$lock"
  return "$rc"
}
register_project() { [ "$(registered_lines)" = "$(registry_line)" ] || write_registry "$(registry_line)"; }
unregister_project() { [ -z "$(registered_lines)" ] || write_registry ""; }

# write_skill_bridge — create the cross-harness discovery bridge without
# touching a project-owned AGENTS.md. Shared by full install and --relink.
write_skill_bridge() {
  local dest="$PROJECT_DIR/AGENTS.md" skill
  if [ -e "$dest" ] || [ -L "$dest" ]; then
    echo "  AGENTS.md: exists — leaving as-is (never clobbered)"
    return 1
  elif [ "$DRY_RUN" = "1" ]; then
    echo "  would drop: $dest (skill bridge for codex/hermes)"
    return 0
  fi
  {
    printf '# Agent instructions (generated by shipyard install)\n\n'
    printf 'Codex discovers the reusable skills for this project under\n'
    printf '`.agents/skills/<name>/SKILL.md`; `.claude/skills/` is retained for\n'
    printf 'Claude/Hermes compatibility. When a task prompt says "use the\n'
    printf '<name> skill", READ that file and follow it before acting — the\n'
    printf 'SKILL.md is the source of truth for that workflow.\n\n'
    printf 'Available skills:\n'
    for skill in $GENERIC_SKILLS; do
      printf -- '- %s — `.agents/skills/%s/SKILL.md`\n' "$skill" "$skill"
    done
  } > "$dest"
  echo "  wrote:     $dest (skill bridge for codex/hermes)"
  return 0
}

# section_py <action> <file> <heading> <source> [<heading below it>]
# One section of a project-owned rules file: whatever stands under "## <heading>"
# (headings are given as patterns).
#   state   "current" when it is the text of <source>, "outdated" when it is
#           other text, "missing" when there is no such heading
#   write   make it current: replace that text, or add the section above the
#           heading below it, else at the end. The rest of the file is kept.
#   files   <file> is the project: print which of CLAUDE.md and AGENTS.md the
#           section belongs in
# With a level, a section ends at the next heading of the same or higher level.
# Without one, at any "#" heading, and all else works as it did before levels.
section_py() {
  python3 - "$LEVEL" "$@" <<'PY'
import re, sys
from pathlib import Path

level, action, target, heading, source = sys.argv[1], sys.argv[2], Path(sys.argv[3]), sys.argv[4], Path(sys.argv[5])
below = sys.argv[6] if len(sys.argv) > 6 else None
as_is = {"encoding": "utf-8", "errors": "surrogateescape", "newline": ""} if level else {}
if level:
    sys.excepthook = lambda kind, error, trace: print(error, file=sys.stderr)

def load(path):
    with path.open(**as_is) as handle:
        return handle.read()

def is_end(lines, i):
    if not level:
        return re.match(r"#{1,6}\s", lines[i])
    # A title may also stand between an empty line and a line of = or -.
    return re.match(r"#{1,2}\s", lines[i]) or (
        not lines[i - 1].strip() and re.match(r"\w.*\n(=+|-+)\s*$", "".join(lines[i:i + 2])))

def outside_code(lines):
    """The numbers of the lines outside code blocks. Before levels, of all lines."""
    marks = [i for i, line in enumerate(lines) if level and re.match(r" {0,3}(```|~~~)", line)]
    inside = {i for first, last in zip(marks[::2], marks[1::2]) for i in range(first, last + 1)}
    return [i for i in range(len(lines)) if i not in inside]

def find(lines, name):
    seen = outside_code(lines)
    start = next((i for i in seen if re.match(r"##\s+" + name, lines[i])), None)
    if start is None:
        return None, None
    return start, next((i for i in seen if i > start and is_end(lines, i)), len(lines))

section = load(source).strip("\n") + "\n"

if action == "files":
    claude, agents = target / "CLAUDE.md", target / "AGENTS.md"
    if claude.resolve() == agents.resolve():
        print("CLAUDE.md")
        sys.exit(0)
    own, others = (load(path).splitlines(keepends=True) if path.exists() else [] for path in (claude, agents))
    in_claude, in_agents = (find(lines, heading)[0] is not None for lines in (own, others))
    # What CLAUDE.md says itself: Shipyard's own sections do not count.
    for name in (r"Worktree hygiene\b", r"Engineering principles\s*$"):
        start, end = find(own, name)
        if start is not None:
            del own[start:end]
    own = "".join(own)
    names_agents = re.compile(r"(?<![\w/.-])(?:\./)?AGENTS\.md\b").search
    said = [part for part in re.split(r"\n\s*\n|\n(?=\s*(?:[-*+]|\d+\.)\s)", re.sub(r"(?m)^#{1,6}[ \t].*$", "", own))
            if part.strip()]
    # A session that reads CLAUDE.md gets to AGENTS.md when CLAUDE.md imports it,
    # or when every paragraph and list item is about it. Once the section is
    # there, naming the file is enough, so a rule added to CLAUDE.md later does
    # not ask for a second copy.
    leads = (not claude.exists()
             or re.search(r"(?<![\w`])@(?:\./)?AGENTS\.md\b", own)
             or (said and all(names_agents(part) for part in said))
             or (in_agents and names_agents(own)))
    if in_claude or not leads:
        print("CLAUDE.md")
    if in_agents or (leads and not in_claude):
        print("AGENTS.md")
    sys.exit(0)

text = load(target) if target.exists() else ""
lines = text.splitlines(keepends=True)
(start, end), state = find(lines, heading), "missing"
if start is not None:
    current = "".join(lines[start:end]).replace("\r\n", "\n").strip("\n") + "\n"
    # Text a project added after the last section of a file (before the next
    # heading) is its own; that section is current as long as it is intact at
    # the top. A section with another one below it is compared whole.
    intact = current == section if below else current.startswith(section)
    state = "current" if intact else "outdated"
if action == "state" or state == "current":
    print(state)
    sys.exit(0)
eol = "\r\n" if "\r\n" in text else "\n"
if start is not None:
    head, tail = "".join(lines[:start]), "".join(lines[end:])
else:
    at = find(lines, below)[0] if below else None
    head, tail = "".join(lines[:at]), "" if at is None else "".join(lines[at:])
    if head and not head.endswith("\n"):
        head += eol
    if head and not head.endswith(eol * 2):
        head += eol
new = head + section.replace("\n", eol) + (eol + tail if tail else "")
with target.open("w", **as_is) as handle:
    handle.write(new)
print("replaced" if start is not None else "created" if not text else "added" if below else "appended")
PY
}

# section_failed <what> <file>: stop. section_py has already printed the reason.
section_failed() {
  echo "could not put the $1 into $2: fix the problem named above, then run this again" >&2
  exit 1
}

HYGIENE_SECTION_SRC="$QUARTET_DIR/agents/lib/hygiene-section.md"
hygiene_section_py() { section_py "$1" "$2" 'Worktree hygiene\b' "$HYGIENE_SECTION_SRC"; }
hygiene_rules_files() {
  # CLAUDE.md and AGENTS.md, once each (one is often a symlink to the other).
  # With a level, a CLAUDE.md that leads to AGENTS.md needs no copy of its own.
  local f real seen=" "
  for f in CLAUDE.md AGENTS.md; do
    if [ -n "$LEVEL" ] && [ "$f" = "CLAUDE.md" ]; then
      case "$(hygiene_section_py files "$PROJECT_DIR" 2>/dev/null)" in AGENTS.md) continue ;; esac
    fi
    real="$(readlink -f "$PROJECT_DIR/$f" 2>/dev/null || printf '%s' "$PROJECT_DIR/$f")"
    case "$seen" in *" $real "*) continue ;; esac
    seen="$seen$real "
    printf '%s\n' "$f"
  done
}
write_hygiene_sections() {
  local f state changed=1
  [ -f "$HYGIENE_SECTION_SRC" ] || { echo "  skip hygiene section: $HYGIENE_SECTION_SRC missing"; return 1; }
  while IFS= read -r f; do
    state="$(hygiene_section_py state "$PROJECT_DIR/$f")"
    if [ "$state" = "current" ]; then
      echo "  $f: worktree hygiene section current"
    elif [ "$DRY_RUN" = "1" ]; then
      echo "  would write worktree hygiene section: $f ($state)"; changed=0
    else
      state="$(hygiene_section_py write "$PROJECT_DIR/$f")" || [ -z "$LEVEL" ] ||
        section_failed "worktree hygiene section" "$f"
      echo "  $f: worktree hygiene section $state"; changed=0
    fi
  done < <(hygiene_rules_files)
  return "$changed"
}

# The engineering principles, for projects with a level. They stand above the
# hygiene section, so a line someone adds at the end of the file stays theirs.
PRINCIPLES_SECTION_SRC="$QUARTET_DIR/agents/lib/principles-section.md"
principles_section_py() {
  section_py "$1" "$2" 'Engineering principles\s*$' "$PRINCIPLES_SECTION_SRC" 'Worktree hygiene\b'
}
principles_failed() { section_failed "engineering principles" "$1"; }

# write_principles: one copy, in CLAUDE.md, or in AGENTS.md when CLAUDE.md only
# points there. A project without a CLAUDE.md gets one that points there.
# Returns 0 when something changed, 1 when nothing had to.
write_principles() {
  local f files state changed=1
  files="$(principles_section_py files "$PROJECT_DIR")" || principles_failed "$PROJECT_DIR"
  if [ ! -e "$PROJECT_DIR/CLAUDE.md" ] && [ "$files" = "AGENTS.md" ]; then
    changed=0
    if [ "$DRY_RUN" = "1" ]; then
      echo "  would create: CLAUDE.md (points to AGENTS.md)"
    else
      printf 'Read and follow [AGENTS.md](AGENTS.md), which this file imports.\n\n@AGENTS.md\n' \
        >"$PROJECT_DIR/CLAUDE.md" || principles_failed CLAUDE.md
      echo "  created: CLAUDE.md (points to AGENTS.md)"
    fi
  fi
  for f in $files; do
    state="$(principles_section_py state "$PROJECT_DIR/$f")" || principles_failed "$f"
    if [ "$state" = "current" ]; then
      echo "  $f: engineering principles section current"
      continue
    fi
    changed=0
    if [ "$DRY_RUN" = "1" ]; then
      echo "  would write engineering principles section: $f ($state)"
    else
      state="$(principles_section_py write "$PROJECT_DIR/$f")" || principles_failed "$f"
      echo "  $f: engineering principles section $state"
    fi
  done
  return "$changed"
}

# doctor_principles: a finding for everything write_principles would change.
doctor_principles() {
  local f files state
  [ -n "$LEVEL" ] || return 0
  files="$(principles_section_py files "$PROJECT_DIR" 2>&1)" ||
    { emit "principles: could not be checked, fix this first: $files"; return 0; }
  [ -e "$PROJECT_DIR/CLAUDE.md" ] || [ "$files" != "AGENTS.md" ] ||
    emit "principles: CLAUDE.md missing, so Claude does not read AGENTS.md (run install.sh --relink)"
  for f in $files; do
    state="$(principles_section_py state "$PROJECT_DIR/$f" 2>/dev/null)"
    [ "$state" = "current" ] ||
      emit "principles: $f engineering principles section ${state:-unreadable} (run install.sh --relink)"
  done
}

# ---------- gate kit (level 1 and up) ---------------------------------------
# kit/gates/shipyard-gates.py does the checking. One copy goes to scripts/, for
# CI and other machines. One goes with the hooks into <git dir>/shipyard-hooks,
# which every worktree shares and no branch can change. Git runs hooks from one
# folder only, so these also run the project's own: from the folder that
# core.hooksPath named before (kept as shipyard.previousHooksPath), or else from
# <git dir>/hooks.
GATE_KIT="$QUARTET_DIR/kit/gates"
GATE_SCRIPT="scripts/shipyard-gates.py"
GATE_WORKFLOW=".github/workflows/shipyard-gates.yml"

gates_on() { [ "$(jq_from_json "$CFG_JSON" -r '._shipyard_level.gates // false')" = "true" ]; }
gate_git() { git -C "$PROJECT_DIR" "$@" 2>/dev/null; }
# What the configuration files say. A crew run that may not commit has another
# folder in its environment; that one is not the project's.
gate_hooks_path() { (unset GIT_CONFIG_COUNT GIT_CONFIG_PARAMETERS; gate_git config "$@" --get core.hooksPath); }
gate_folder() { (cd "$PROJECT_DIR" && cd "$1" 2>/dev/null && pwd -P); } # absolute, links resolved
gate_hooks_dir() { printf '%s/shipyard-hooks\n' "$(gate_folder "$(gate_git rev-parse --git-common-dir)")"; }

gate_own_hooks() { # the folder with the project's own hooks
  local path
  path="$(gate_hooks_path --type=path)"
  case "$path" in */shipyard-hooks) path="$(gate_git config --type=path --get shipyard.previousHooksPath)" ;; esac
  [ -n "$path" ] || path="$(gate_git rev-parse --git-common-dir)/hooks"
  case "$path" in /*) printf '%s\n' "$path" ;; *) printf '%s/%s\n' "$PROJECT_DIR" "$path" ;; esac
}

gate_other_hooks() { # the names of the project's own hooks that are not one of the three gates
  local file name
  for file in "$(gate_own_hooks)"/*; do
    name="${file##*/}"
    case "$name" in pre-commit|commit-msg|pre-push|*[!a-z0-9-]*) continue ;; esac
    if [ -f "$file" ] && [ -x "$file" ]; then printf '%s\n' "$name"; fi
  done
}

# gate_hooks_mode — "managed": Shipyard's hooks go in. "project": the project
# manages its own. [gates] hooks decides. Unset, a project that has chosen a
# hooks folder of its own manages it.
gate_hooks_mode() {
  local mode path file
  mode="$(jq_from_json "$CFG_JSON" -r '.gates.hooks // empty')"
  path="$(gate_hooks_path --local --includes --type=path)"
  if [ -z "$mode" ]; then
    mode=managed
    case "$path" in
      */shipyard-hooks) ;;
      "") if [ -d "$PROJECT_DIR/.githooks" ] || [ -d "$PROJECT_DIR/.husky" ]; then mode=project; fi ;;
      *) [ "$(gate_folder "$path")" = "$(gate_folder "$(gate_git rev-parse --git-common-dir)/hooks")" ] || mode=project ;;
    esac
    # simple-git-hooks writes over the hooks in any folder that core.hooksPath names, also in Shipyard's.
    if jq -e 'has("simple-git-hooks")' "$PROJECT_DIR/package.json" >/dev/null 2>&1; then mode=project; fi
    for file in "$PROJECT_DIR"/{.,}simple-git-hooks.{cjs,js,mjs,json}; do [ ! -e "$file" ] || mode=project; done
  fi
  printf '%s\n' "$mode"
}

# gate_runs <file>... — whether one of these files runs the gate script, itself
# or through a .sh or .py file of the project that it names.
gate_runs() {
  local file script code
  for file in "$@"; do
    code="$(gate_code "$file")"
    case "$code" in *shipyard-gates.py*) return 0 ;; esac
    for script in $(grep -oE '[A-Za-z0-9_./-]+\.(sh|py)' <<<"$code"); do
      case "$(gate_code "$PROJECT_DIR/$script"; gate_code "${file%/*}/$script")" in *shipyard-gates.py*) return 0 ;; esac
    done
  done
  return 1
}
# A script without comments, and without variables: "$ROOT/scripts/x.sh" names /scripts/x.sh.
gate_code() { sed -E -e 's/(^|[[:space:]])#.*//' -e 's/\$[{]?[A-Za-z_]+[}]?//g' "$1" 2>/dev/null; }

gate_uncovered_hooks() { # for a project that manages its own: the hooks that do not run the scan
  local dir name
  dir="$(gate_own_hooks)"
  for name in pre-commit pre-push; do
    # husky keeps what the project wrote one folder above the one that git reads.
    if [ ! -x "$dir/$name" ] || ! gate_runs "$dir/$name" "${dir%/_}/$name"; then printf '%s\n' "$name"; fi
  done
}

gate_config() {
  git -C "$PROJECT_DIR" config --local "$@" || { echo "install: git config --local $* failed" >&2; exit 2; }
}

gate_put() { # <source> <dest> — install one executable file, whole or not at all
  if cmp -s "$1" "$2" && [ -x "$2" ]; then echo "  unchanged: $2"; return 0; fi
  if [ "$DRY_RUN" = "1" ]; then echo "  would write: $2"; return 0; fi
  if mkdir -p "${2%/*}" && cp "$1" "$2.new" && chmod 755 "$2.new" && mv -f "$2.new" "$2"; then
    echo "  wrote:     $2"
  else
    echo "install: cannot write $2" >&2; exit 2
  fi
}

gate_drop() { # <file> — remove it, and its folder when that is now empty
  if [ "$DRY_RUN" = "1" ]; then echo "  would remove: $1"; return 0; fi
  rm -f "$1" && echo "  removed: $1"
  rmdir "${1%/*}" 2>/dev/null || true
}

# preflight_gates — refuse what the gates cannot work with, before any write.
# The gate script checks [gates] itself, so the two cannot disagree.
preflight_gates() {
  local said
  gates_on || return 0
  require_repo_top
  said="$(cd "$PROJECT_DIR" && "$(toml_python_bin)" "$GATE_KIT/shipyard-gates.py" secrets --staged 2>&1)"
  if [ $? -eq 2 ]; then printf '%s\n' "$said" >&2; return 2; fi
}

write_gate_hooks() {
  local dir name current
  dir="$(gate_hooks_dir)"
  gate_put "$GATE_KIT/shipyard-gates.py" "$dir/shipyard-gates.py"
  for name in pre-commit commit-msg pre-push $(gate_other_hooks); do gate_put "$GATE_KIT/hooks/shim" "$dir/$name"; done
  current="$(gate_hooks_path)"
  [ "$current" != "$dir" ] || return 0
  if [ "$DRY_RUN" = "1" ]; then echo "  would set: git config core.hooksPath $dir"; return 0; fi
  # The old folder goes on record before git is pointed away from it.
  case "$current" in
    */shipyard-hooks) ;; # the repository was moved; what is on record still holds
    "") gate_git config --local --unset-all shipyard.previousHooksPath || true ;;
    *) gate_config --replace-all shipyard.previousHooksPath "$current" ;;
  esac
  gate_config --replace-all core.hooksPath "$dir"
  echo "  git now runs the hooks in $dir, and through them those in $(gate_own_hooks)"
}

remove_gate_hooks() { # give git back the hooks folder it had, then remove ours
  local dir file previous
  dir="$(gate_hooks_dir)"
  case "$(gate_hooks_path --local)" in
    */shipyard-hooks)
      previous="$(gate_git config --local --get shipyard.previousHooksPath)"
      if [ "$DRY_RUN" = "1" ]; then
        echo "  would set back: git config core.hooksPath ${previous:-(unset)}"
      else
        gate_config --unset-all core.hooksPath
        # A folder from the user's own git config applies again without help.
        if [ -n "$previous" ] && [ "$(gate_hooks_path)" != "$previous" ]; then
          gate_config core.hooksPath "$previous"
        fi
        gate_git config --local --unset-all shipyard.previousHooksPath || true
        echo "  git runs the hooks in $(gate_own_hooks) again"
      fi
      ;;
  esac
  [ -d "$dir" ] || return 0
  for file in "$dir"/*; do
    if grep -qs 'shipyard-gates.py' "$file"; then gate_drop "$file"; else echo "  kept (not Shipyard's): $file"; fi
  done
}

# gate_origin — the name of the trunk, then owner/name when origin is on GitHub,
# one a line. The gate script answers, so that the two cannot disagree.
gate_origin() { (cd "$PROJECT_DIR" && "$(toml_python_bin)" "$GATE_KIT/shipyard-gates.py" origin 2>/dev/null); }

gate_ignored() { # the "<file>:<line>:<pattern>" that makes git ignore the settings that CI reads, if one does
  local workflows=("$PROJECT_DIR"/.github/workflows/*.y*ml)
  # A workflow that only scans, like Shipyard's own, reads no settings.
  if gate_runs "${workflows[@]}" && ! grep -qsE 'shipyard-gates\.py["'\'']? +ci' "${workflows[@]}" "$PROJECT_DIR"/scripts/*.sh; then return 0; fi
  gate_git check-ignore -v .agents/config.toml | cut -f1 | grep -v ':!'
}

write_gate_workflow() {
  local file="$PROJECT_DIR/$GATE_WORKFLOW" trunk
  if gate_runs "$PROJECT_DIR"/.github/workflows/*.y*ml; then return 0; fi
  if [ -e "$file" ]; then echo "  left alone: $GATE_WORKFLOW, which no longer runs the gates (delete it to get a new one)"; return 0; fi
  trunk="$(gate_origin | sed -n 1p)"
  [[ "$trunk" =~ ^[A-Za-z0-9._/-]+$ ]] || trunk=main
  if [ "$DRY_RUN" = "1" ]; then echo "  would write: $file"; return 0; fi
  if mkdir -p "${file%/*}" && sed "s|__TRUNK__|$trunk|" "$GATE_KIT/ci.yml" >"$file.new" && mv -f "$file.new" "$file"; then
    echo "  wrote:     $file (for pull requests and pushes to $trunk; add what your tests need before its last step)"
  else
    echo "install: cannot write $file" >&2; exit 2
  fi
}

# write_gates — at level 1 and up install the gates; at level 0 remove them;
# with no level set, nothing.
write_gates() {
  local changed missing ignored
  [ -n "$LEVEL" ] || return 0
  gates_on || { remove_gates; return 0; }
  echo ""
  echo "==> gates: commit, push and CI checks"
  gate_put "$GATE_KIT/shipyard-gates.py" "$PROJECT_DIR/$GATE_SCRIPT"
  if [ "$(gate_hooks_mode)" = "managed" ]; then
    write_gate_hooks
  else
    remove_gate_hooks
    if [ -n "$(gate_uncovered_hooks)" ]; then
      echo "  this project manages its own hooks, so they were left alone. Add these lines to them:"
      printf '    %s\n' "pre-commit: python3 $GATE_SCRIPT commit || exit \$?" \
        "commit-msg: python3 $GATE_SCRIPT message \"\$1\" || exit \$?" \
        "pre-push:   python3 $GATE_SCRIPT push \"\$@\" || exit \$?"
    fi
  fi
  write_gate_workflow
  changed="$(gate_git status --porcelain -uall -- "$GATE_SCRIPT" "$GATE_WORKFLOW" .agents/config.toml | cut -c4- | tr '\n' ' ')"
  if [ -n "$changed" ]; then echo "  commit these, CI needs them: $changed"; fi
  ignored="$(gate_ignored)"
  if [ -n "$ignored" ]; then
    echo "  NOTE: git ignores .agents/config.toml ($ignored), so CI has no settings and stays red."
    echo "        Commit it all the same: git add -f .agents/config.toml"
  fi
  missing="$(jq_from_json "$CFG_JSON" -r '
    . as $c | ["test_cmd", "typecheck"] | map(select(($c.gates[.] // $c.release[.] // "") == "")) | join(" or ")')"
  if [ -n "$missing" ]; then
    echo "  NOTE: $CFG has no $missing, so every push is blocked."
    echo "        Add them under [gates]. If there is nothing to run, use \"true\"."
  fi
  if [ "$(jq_from_json "$CFG_JSON" -r '.gates.landing // "pr"')" = "pr" ] && [ -n "$(gate_origin | sed -n 2p)" ]; then
    echo "  commits reach the trunk with: python3 $GATE_SCRIPT land"
    command -v gh >/dev/null ||
      echo "  NOTE: that needs gh 2.40 or newer, the GitHub CLI, signed in. Without it, set landing = \"push\" under [gates]."
  fi
}

remove_gates() { # what write_gates put in, except what the project changed or still calls
  local workflow="$PROJECT_DIR/$GATE_WORKFLOW" script="$PROJECT_DIR/$GATE_SCRIPT" caller=""
  gate_git rev-parse --git-dir >/dev/null || return 0
  remove_gate_hooks
  if [ -f "$workflow" ]; then
    if cmp -s <(grep -v 'branches:' "$GATE_KIT/ci.yml") <(grep -v 'branches:' "$workflow"); then
      gate_drop "$workflow"
      [ "$DRY_RUN" = "1" ] || rmdir "$PROJECT_DIR/.github" 2>/dev/null || true
    else
      echo "  kept (not as Shipyard wrote it): $workflow"
      caller="$GATE_WORKFLOW"
    fi
  fi
  [ -f "$script" ] || return 0
  # A hook that calls a script that is gone blocks every commit.
  [ -n "$caller" ] || caller="$(gate_git grep --untracked -lF shipyard-gates.py -- . ":!$GATE_SCRIPT" ":!$GATE_WORKFLOW" | head -1)"
  if [ -z "$caller" ] && gate_runs "$(gate_own_hooks)"/*; then caller="$(gate_own_hooks)"; fi
  if [ -n "$caller" ]; then echo "  kept (still named in $caller): $script"; else gate_drop "$script"; fi
}

verify_gates() { # after an install: whether git now uses the hooks that went in
  { gates_on && [ "$DRY_RUN" = "0" ] && [ "$(gate_hooks_mode)" = "managed" ]; } || return 0
  [ "$(gate_hooks_path --type=path)" != "$(gate_hooks_dir)" ] || return 0
  echo "  gates: NOT RUNNING, because git still uses the hooks in $(gate_hooks_path)."
  echo "         This shows which file says so: git config --show-origin --get-all core.hooksPath"
  return 1
}

doctor_gate_kit() { # findings for run_doctor
  local dir name own ignored
  [ -n "$LEVEL" ] || return 0
  if ! gate_git rev-parse --git-dir >/dev/null; then
    ! gates_on || emit "gate kit: $PROJECT_DIR has no Git repository, so nothing checks its commits (run git init, then install.sh)"
    return 0
  fi
  dir="$(gate_hooks_dir)"
  own="$(gate_own_hooks)"
  if ! gates_on; then
    if [ "$(gate_hooks_path --type=path)" = "$dir" ]; then
      emit "gate kit: level $LEVEL has no gates, but git still runs Shipyard's hooks (run install.sh)"
    fi
    return 0
  fi
  if [ ! -f "$PROJECT_DIR/$GATE_SCRIPT" ]; then
    emit "gate kit: $GATE_SCRIPT is missing (run install.sh)"
  elif ! cmp -s "$GATE_KIT/shipyard-gates.py" "$PROJECT_DIR/$GATE_SCRIPT"; then
    emit "gate kit: $GATE_SCRIPT differs from Shipyard's (run install.sh, then commit it)"
  fi
  if [ "$(gate_hooks_mode)" = "project" ]; then
    for name in $(gate_uncovered_hooks); do
      emit "gate kit: $name in ${own%/_}, where git looks for it, does not run $GATE_SCRIPT (install.sh prints the line to add)"
    done
  elif [ "$(gate_hooks_path --type=path)" != "$dir" ]; then
    emit "gate kit: git does not use the hooks in $dir (run install.sh)"
  else
    cmp -s "$GATE_KIT/shipyard-gates.py" "$dir/shipyard-gates.py" ||
      emit "gate kit: the gate script beside the hooks in $dir is missing or out of date (run install.sh)"
    for name in pre-commit commit-msg pre-push; do
      cmp -s "$GATE_KIT/hooks/shim" "$dir/$name" && [ -x "$dir/$name" ] ||
        emit "gate kit: $name in $dir is missing or changed (run install.sh)"
    done
    for name in $(gate_other_hooks); do
      [ -x "$dir/$name" ] || emit "gate kit: ${own#"$PROJECT_DIR"/}/$name was added after the last install and does not run (run install.sh)"
    done
  fi
  gate_runs "$PROJECT_DIR"/.github/workflows/*.y*ml ||
    emit "gate kit: no workflow runs $GATE_SCRIPT (run install.sh)"
  ignored="$(gate_ignored)"
  [ -z "$ignored" ] ||
    emit "gate kit: git ignores .agents/config.toml ($ignored), so CI has no settings and stays red (run git add -f .agents/config.toml, then commit it)"
}

# run_relink — repair installer-owned skill links in both the Claude/Hermes and
# Codex discovery roots that --doctor (check e) flags as drift, then create a
# missing skill bridge (check f). These deterministic, reversible filesystem ops
# touch no systemd, config, or gate file and never clobber a real file/dir an
# operator placed there. Honors --dry-run. Exit 0 even when nothing needed
# fixing; exit 2 only when the source skills dir is gone.
run_relink() {
  local qskills
  qskills="$(cd "$QUARTET_DIR/skills" 2>/dev/null && pwd -P)" \
    || { echo "relink: \$QUARTET_DIR/skills not found ($QUARTET_DIR/skills)" >&2; return 2; }
  echo "==> relink shared skills for $PROJECT_NAME → $PROJECT_DIR/{.claude,.agents}/skills/"
  [ "$DRY_RUN" = "1" ] && echo "  (dry-run — no changes will be made)"
  local skill src dest tgt dest_root note fixed=0 kept=0
  for dest_root in "$PROJECT_DIR/.claude/skills" "$PROJECT_DIR/.agents/skills"; do
    [ "$DRY_RUN" = "1" ] || mkdir -p "$dest_root"
    for skill in $GENERIC_SKILLS; do
      src="$QUARTET_DIR/skills/$skill"
      dest="$dest_root/$skill"
      if [ ! -d "$src" ]; then
        echo "  skip $skill: source missing ($src)"; continue
      fi
      if note="$(own_skill_note "$PROJECT_DIR" "$skill" "$dest")"; then
        printf '  kept: %s\n    %s\n' "$dest" "$note"
        if links_shared "$dest"; then drop_shared_link "$dest"; fixed=$((fixed + 1)); else kept=$((kept + 1)); fi
        continue
      fi
      tgt="$(readlink -f "$dest" 2>/dev/null || true)"
      case "$tgt" in
        "$qskills"/*)
          echo "  ok: $skill"; kept=$((kept + 1)) ;;        # resolves correctly — leave it
        *)                                                   # missing / broken / wrong target
          if [ "$DRY_RUN" = "1" ]; then
            echo "  would relink: $dest -> $src"
          else
            ln -sfn "$src" "$dest"; echo "  relinked: $dest -> $src"
          fi
          fixed=$((fixed + 1)) ;;
      esac
    done
  done
  if write_skill_bridge; then
    fixed=$((fixed + 1))
  else
    kept=$((kept + 1))
  fi
  if [ -n "$LEVEL" ]; then
    if write_principles; then fixed=$((fixed + 1)); else kept=$((kept + 1)); fi
  fi
  if write_hygiene_sections; then
    fixed=$((fixed + 1))
  else
    kept=$((kept + 1))
  fi
  if [ "$DRY_RUN" = "1" ]; then
    echo "relink: DRY RUN — $fixed would be repaired, $kept already ok"
  else
    echo "relink: $PROJECT_NAME — $fixed repaired, $kept already ok" >&2
  fi
  return 0
}

case "$MODE" in
  doctor)                run_doctor; exit $? ;;
  configure-git-identity) run_configure_git_identity; exit $? ;;
  relink)                run_relink; exit $? ;;
  uninstall)             run_uninstall; exit $? ;;
esac

# A paused project never gets jobs written or enabled, in dry-run or for real.
if [ "$INSTALL_PAUSED" = "true" ]; then
  echo "==> $PROJECT_NAME: [install] paused = true in $CFG — crew scheduling is switched off on purpose." >&2
  echo "    Nothing written or enabled. Remove the key to reinstall; run --doctor to confirm nothing is still scheduled." >&2
  exit 2
fi

# Resolve and validate the scheduler role set before install mutates config,
# project files, manifests, crontab, or scheduler state.
ROLES_LIST="$(resolve_effective_roles)" || exit $?
preflight_required_prompts || exit $?

# [<role>] unit_timeout_sec: systemd's outer limit on one run of that role's
# unit (TimeoutStartSec). Unset keeps 3900 on every unit, byte-identical to
# before. A project whose nightly battery outgrows 65 minutes raises it for
# release alone, so the runner's own gate timeout fires before systemd kills
# the run. Refused here, before anything is written.
preflight_unit_timeouts() {
  local role v
  for role in $QUARTET_ROLES; do
    v="$(jq_from_json "$CFG_JSON" -r --arg r "$role" '.[$r].unit_timeout_sec // empty')"
    [ -z "$v" ] && continue
    if ! [[ "$v" =~ ^[0-9]+$ ]] || [ "$v" -lt 600 ] || [ "$v" -gt 21600 ]; then
      echo "invalid [$role] unit_timeout_sec: '$v' (want whole seconds, 600 to 21600)" >&2
      return 2
    fi
  done
}
preflight_unit_timeouts || exit $?

# Wiring the critic edits files that are not Shipyard's. Try it on copies.
preflight_shoulder() {
  local harness config copies refused=0 release="$QUARTET_DIR/agents/release"
  # shellcheck source=agents/lib/shoulder-wire.sh
  . "$QUARTET_DIR/agents/lib/shoulder-wire.sh"
  copies="$(mktemp -d)" || return 1
  for harness in ${SHOULDER_HARNESSES//,/ }; do
    config="$(sw_config_path "$harness" "$PROJECT_DIR")"
    [ ! -f "$config" ] || cp "$config" "$copies/$harness"
    case "$harness" in
      claude) sw_wire claude "$copies/claude" "$release/critic-queue.sh" ;;
      codex) sw_wire_codex_bundle "$copies/codex" "$PROJECT_DIR" "$release/critic-queue-codex.sh" \
        "$release/critic-codex-feedback.sh" "$release/critic-stop-gate-codex.sh" ;;
      *) sw_wire "$harness" "$copies/$harness" "$release/critic-queue-$harness.sh" ;;
    esac >/dev/null 2>&1 && continue
    echo "cannot add the critic's hook to $config: fix that file, or add the hook by hand (docs/shoulder-mode.md)" >&2
    refused=1
  done
  rm -rf "$copies"
  return "$refused"
}
if ! level_conflicts="$(level_py check)"; then
  printf 'install: fix %s first\n%s\n' "$CFG" "$level_conflicts" >&2
  exit 2
fi
if [ "$WIRE_SHOULDER" = "1" ] && ! crew_role_runs release "$CFG_JSON"; then
  echo "--wire-shoulder starts the release critic, and level $LEVEL ($LEVEL_NAME) does not run release here" >&2
  exit 2
fi
if [ "$LEVEL" != "$LEVEL_BEFORE" ]; then
  "$(toml_python_bin)" "$QUARTET_DIR/agents/lib/level.py" set "$LEVEL" --config "$CFG_READ" --dry-run || exit 2
fi
if [ -n "$LEVEL" ] && { [ "$WIRE_SHOULDER" = "1" ] || [ "$SHOULDER_AUTO" = "true" ]; }; then
  preflight_shoulder || exit 2
fi
preflight_gates || exit $?

if [[ " $ROLES_LIST " == *" release "* && -f "$HOME/.config/shipyard/release-cpu.toml" ]]; then
  source "$QUARTET_DIR/agents/lib/toml-python.sh"
  cpu_python="$(toml_python_bin)" || exit 2
  cpu_preview="$("$cpu_python" "$QUARTET_DIR/agents/lib/release-cpu.py" "$PROJECT_NAME")" || exit 2
  echo "Release CPU preview: $cpu_preview"
fi

# ---------- theme → [names] block -------------------------------------------
# Resolve the theme into a display name per role (order: design build release
# medic scribe), then bake a [names] block into the project's config.toml so
# the runners + this installer resolve the same svc/unit names. Individual
# variables keep the installer and generated jobs compatible with Apple's
# native Bash 3.2.
# No explicit --theme on a re-run: an existing [names] block in the project's
# config is the operator's prior choice — honor it. Defaulting to plain here
# once wrote a DUPLICATE role-id unit set alongside a live themed fleet.
if [ "$THEME_EXPLICIT" = "0" ]; then
  cfg_design="$(jq_from_json "$CFG_JSON" -r '.names.design // empty')"
  if [ -n "$cfg_design" ]; then
    THEME="custom:$(jq_from_json "$CFG_JSON" -r '[.names.design, .names.build, .names.release, .names.medic, .names.scribe] | map(. // "") | join(",")')"
    echo "==> no --theme given; honoring existing [names] block ($THEME)"
  fi
fi
case "$THEME" in
  plain)
    THEME_DESIGN=design; THEME_BUILD=build; THEME_RELEASE=release
    THEME_MEDIC=medic; THEME_SCRIBE=scribe ;;
  spacetime)
    THEME_DESIGN=mentat; THEME_BUILD=helldiver; THEME_RELEASE=proctor
    THEME_MEDIC=suk; THEME_SCRIBE=chronicler ;;
  custom:*)
    IFS=',' read -r c_d c_b c_r c_m c_s <<<"${THEME#custom:}"
    if [ -z "$c_d" ] || [ -z "$c_b" ] || [ -z "$c_r" ] || [ -z "$c_m" ] || [ -z "$c_s" ]; then
      echo "bad --theme custom: need 5 names (design,build,release,medic,scribe)" >&2; exit 2
    fi
    THEME_DESIGN="$c_d"; THEME_BUILD="$c_b"; THEME_RELEASE="$c_r"
    THEME_MEDIC="$c_m"; THEME_SCRIBE="$c_s" ;;
  *)
    echo "unknown --theme: $THEME (want plain|spacetime|custom:d,b,r,m,s)" >&2; exit 2 ;;
esac

theme_name() {
  case "$1" in
    design) printf '%s\n' "$THEME_DESIGN" ;;
    build) printf '%s\n' "$THEME_BUILD" ;;
    release) printf '%s\n' "$THEME_RELEASE" ;;
    medic) printf '%s\n' "$THEME_MEDIC" ;;
    scribe) printf '%s\n' "$THEME_SCRIBE" ;;
  esac
}

# Build the [names] TOML block (canonical role order).
names_block="[names]"$'\n'
for role in $QUARTET_ROLES; do
  names_block+="$role = \"$(theme_name "$role")\""$'\n'
done

# ---------- defaults (keyed by canonical role) ------------------------------
default_schedule() {
  case "$1" in
    design)  echo "*-*-* 05:00:00" ;;
    release) echo "*-*-* 06:00:00" ;;
    medic)   echo "*-*-* *:0/10:00" ;;
    build)   echo "*-*-* 03:30:00" ;;
    scribe)  echo "*-*-* 01:00:00" ;;
  esac
}
default_mode() {
  case "$1" in
    design)  echo "design" ;;
    release) echo "daily" ;;
    medic)   echo "scan" ;;
    build)   echo "live" ;;
    scribe)  echo "daily" ;;
  esac
}
description() {
  local cap="$(tr '[:lower:]' '[:upper:]' <<<"${PROJECT_NAME:0:1}")${PROJECT_NAME:1}"
  case "$1" in
    design)  echo "$cap Design — pre-build design/architecture pass" ;;
    release) echo "$cap Release — daily tests + typecheck + data audit + build" ;;
    medic)   echo "$cap Medic — failure-triggered triage agent (scan tick)" ;;
    build)   echo "$cap Build — nightly user-feedback triage + autonomous fixer" ;;
    scribe)  echo "$cap Scribe — daily doc-as-code refresh" ;;
  esac
}

# ---------- helpers ---------------------------------------------------------
write_or_show() {
  local path="$1" content="$2"
  local tmp; tmp="$(mktemp)"
  printf '%s' "$content" > "$tmp"
  if [ -f "$path" ] && cmp -s "$path" "$tmp"; then
    rm -f "$tmp"
    echo "  unchanged: $path"
    return
  fi
  if [ "$DRY_RUN" = "1" ]; then
    rm -f "$tmp"
    echo "  would write: $path"
  else
    mv "$tmp" "$path"
    echo "  wrote:     $path"
  fi
}

shoulder_atomic_write() {
  local path="$1" content="$2" mode="$3" dir tmp
  dir="$(dirname "$path")"
  [ -d "$dir" ] && [ ! -L "$dir" ] || return 2
  [ ! -L "$path" ] || return 2
  tmp="$(umask 077; mktemp "$dir/.shoulder-write.XXXXXX")" || return 2
  if ! printf '%s' "$content" >"$tmp" || ! chmod "$mode" "$tmp"; then
    rm -f "$tmp"
    return 2
  fi
  if [ -f "$path" ] && cmp -s "$path" "$tmp"; then
    rm -f "$tmp"
    chmod "$mode" "$path" || return 2
    echo "  unchanged: $path"
    return 0
  fi
  mv "$tmp" "$path" || {
    rm -f "$tmp"
    return 2
  }
  echo "  wrote:     $path"
}

shoulder_backup_file() {
  local path="$1" dir tmp
  [ ! -L "$path" ] || return 2
  [ -f "$path" ] || return 0
  dir="$(dirname "$path")"
  tmp="$(umask 077; mktemp "$dir/.shoulder-backup.XXXXXX")" || return 2
  cp -p "$path" "$tmp" || {
    rm -f "$tmp"
    return 2
  }
  printf '%s\n' "$tmp"
}

shoulder_restore_file() {
  local path="$1" backup="$2"
  if [ -n "$backup" ]; then
    mv "$backup" "$path"
  else
    rm -f -- "$path"
  fi
}

shoulder_multi_restore_configs() {
  [ "${sh_multi_tx_active:-0}" = "1" ] || return 0
  shoulder_restore_file "$sh_multi_claude_cfg" "$sh_multi_claude_backup" || true
  shoulder_restore_file "$sh_multi_codex_cfg" "$sh_multi_codex_backup" || true
}

shoulder_multi_discard_backups() {
  rm -f -- "${sh_multi_claude_backup:-}" "${sh_multi_codex_backup:-}"
  sh_multi_tx_active=0
}

shoulder_rollback_watcher() {
  local unit="$1" unit_path="$2" unit_backup="$3"
  local env_path="$4" env_backup="$5" unit_existed="$6"
  if [ "$unit_existed" = "0" ]; then
    systemctl --user disable --now "$unit" >/dev/null 2>&1 || true
  fi
  shoulder_restore_file "$env_path" "$env_backup" || true
  shoulder_restore_file "$unit_path" "$unit_backup" || true
  systemctl --user daemon-reload >/dev/null 2>&1 || true
  if [ "$unit_existed" = "1" ]; then
    systemctl --user restart "$unit" >/dev/null 2>&1 || true
  fi
  rm -f -- "$unit_backup" "$env_backup"
}

shoulder_rollback_launchd_watcher() {
  local label="$1" plist="$2" plist_backup="$3"
  local env_path="$4" env_backup="$5" plist_existed="$6"
  launchctl bootout "$LAUNCHD_DOMAIN/$label" >/dev/null 2>&1 || true
  shoulder_restore_file "$env_path" "$env_backup" || true
  shoulder_restore_file "$plist" "$plist_backup" || true
  if [ "$plist_existed" = "1" ]; then
    launchctl bootstrap "$LAUNCHD_DOMAIN" "$plist" >/dev/null 2>&1 || true
    launchctl enable "$LAUNCHD_DOMAIN/$label" >/dev/null 2>&1 || true
  fi
  rm -f -- "$plist_backup" "$env_backup"
}

# Convert Shipyard's documented systemd-style schedule subset to launchd.
# Daily HH:MM jobs become StartCalendarInterval; */N minute jobs become
# StartInterval. Fail honestly on any expression launchd cannot represent.
launchd_schedule_xml() {
  local schedule="$1" hour minute seconds every
  if [[ "$schedule" =~ ^\*-\*-\*\ ([0-9][0-9]?):([0-9][0-9]):([0-9][0-9])$ ]]; then
    hour="${BASH_REMATCH[1]}"; minute="${BASH_REMATCH[2]}"; seconds="${BASH_REMATCH[3]}"
    [ "$seconds" = "00" ] || {
      echo "launchd does not support seconds in schedule '$schedule'" >&2; return 2; }
    hour=$((10#$hour)); minute=$((10#$minute))
    [ "$hour" -le 23 ] && [ "$minute" -le 59 ] || {
      echo "invalid daily schedule '$schedule'" >&2; return 2; }
    cat <<EOF
  <key>StartCalendarInterval</key>
  <dict>
    <key>Hour</key><integer>$hour</integer>
    <key>Minute</key><integer>$minute</integer>
  </dict>
EOF
    return 0
  fi
  if [[ "$schedule" =~ ^\*-\*-\*\ \*:0/([0-9]+):00$ ]]; then
    every="${BASH_REMATCH[1]}"
    [ "$every" -gt 0 ] || { echo "invalid interval schedule '$schedule'" >&2; return 2; }
    printf '  <key>StartInterval</key>\n  <integer>%s</integer>\n' "$((every * 60))"
    return 0
  fi
  echo "launchd cannot translate schedule '$schedule' (use '*-*-* HH:MM:00' or '*-*-* *:0/N:00')" >&2
  return 2
}

role_schedule() {
  local schedule
  schedule="$(jq_from_json "$CFG_JSON" -r --arg r "$1" '.install.timers[$r] // empty')"
  printf '%s\n' "${schedule:-$(default_schedule "$1")}"
}
if [ "$SCHEDULER" = "launchd" ]; then
  for role in $ROLES_LIST; do
    launchd_schedule_xml "$(role_schedule "$role")" >/dev/null || exit $?
  done
fi

preflight_deploy || exit $?
# replace_config <new file>: only with a config that still loads, all at once,
# and through a link to a shared file.
replace_config() {
  local target scratch
  [ -n "$(load_config_json "$1" 2>/dev/null | jq -r '.project_name // empty')" ] || return 1
  target="$(readlink -f "$CFG")" && [ -w "$target" ] && scratch="$(mktemp "$target.XXXXXX")" || return 1
  cp -p "$target" "$scratch" && cat "$1" >"$scratch" && mv "$scratch" "$target" || { rm -f "$scratch"; return 1; }
}

# ---------- apply the level -------------------------------------------------
# Every check has passed. Nothing above this line writes to the project, the
# scheduler or the registry.
problems=0   # a step below that failed; the install then ends as incomplete
if [ "$CFG_READ" != "$CFG" ]; then
  if [ "$DRY_RUN" = "1" ]; then
    echo "would create: $CFG (project_name = \"$PROJECT_NAME\")"
  else
    mkdir -p "$PROJECT_DIR/.agents" && cat "$CFG_READ" >"$CFG" || { rm -f "$CFG"; exit 2; }
    echo "==> created $CFG"
  fi
fi
if [ -n "$LEVEL" ]; then
  echo "==> level $LEVEL ($LEVEL_NAME)"
  if [ "$DRY_RUN" = "1" ]; then
    [ "$LEVEL" = "$LEVEL_BEFORE" ] || echo "  would set: [install] level = $LEVEL in $CFG"
    [ "$(registered_lines)" = "$(registry_line)" ] || echo "  would record this project in $PROJECT_REGISTRY"
  else
    [ "$LEVEL" = "$LEVEL_BEFORE" ] ||
      "$(toml_python_bin)" "$QUARTET_DIR/agents/lib/level.py" set "$LEVEL" --config "$CFG" || exit 2
    register_project || {
      echo "  could not write $PROJECT_REGISTRY, so skill updates will not reach this project" >&2; problems=1; }
  fi
  remove_jobs_above_level
elif [ "$DRY_RUN" = "0" ]; then
  unregister_project || true   # its crew jobs name it
fi

if [ -n "$ROLES_LIST" ]; then
echo "==> theme '$THEME' → [names] block in $CFG"
# Resolve the effective names into CFG_JSON in-memory NOW, so unit-name
# resolution (role_display) sees the theme in BOTH dry-run and real runs —
# a dry-run must show the same unit names the real run will write.
names_json="$(for role in $QUARTET_ROLES; do
    printf '%s\t%s\n' "$role" "$(theme_name "$role")"
  done | jq -R 'split("\t") | {(.[0]): .[1]}' | jq -s 'add')"
names_unchanged="$(jq_from_json "$CFG_JSON" --argjson n "$names_json" '.names == $n')"
CFG_JSON="$(jq_from_json "$CFG_JSON" --argjson n "$names_json" '.names = $n')"
if [ "$names_unchanged" = "true" ]; then
  echo "  [names] unchanged"
elif [ "$DRY_RUN" = "1" ]; then
  echo "  would write:"; printf '%s' "$names_block" | sed 's/^/    /'
else
  # Idempotent: strip any existing [names] block, then append the new one.
  # Drop trailing blank lines to keep spacing stable.
  tmp_cfg="$(mktemp)"
  if awk '
    /^[[:space:]]*\[names\]/ { skip=1; next }
    skip && /^[[:space:]]*\[/ { skip=0 }
    !skip { print }
  ' "$CFG" | awk '
    { line[NR]=$0 }
    END {
      last=NR
      while (last > 0 && line[last] ~ /^[[:space:]]*$/) last--
      for (i=1; i<=last; i++) print line[i]
    }
  ' > "$tmp_cfg" && printf '\n%s' "$names_block" >> "$tmp_cfg" && replace_config "$tmp_cfg"
  then echo "  wrote [names] ($THEME)"
  else echo "  could not write [names] to $CFG" >&2; problems=1; fi
  rm -f "$tmp_cfg"
fi

fi  # names only matter to scheduled roles

# ---------- step 1+2: scheduler jobs ---------------------------------------
if [ -n "$ROLES_LIST" ]; then
echo "==> $SCHEDULER jobs (project=$PROJECT_NAME dir=$PROJECT_DIR)"
manifest_dir="$(scheduler_manifest_dir)"
if [ "$DRY_RUN" = "0" ]; then
  mkdir -p "$manifest_dir"
  [ "$SCHEDULER" = "launchd" ] && mkdir -p "$LAUNCHD_LOG_DIR"
fi

for role in $ROLES_LIST; do
  # Timer schedule: config's [install.timers] wins, else the baked-in default.
  schedule="$(role_schedule "$role")"
  [ -z "$schedule" ] && { echo "  skip $role: no schedule"; continue; }
  mode="$(default_mode "$role")"
  desc="$(description "$role")"

  dir="$(dir_for_role "$role")"
  display="$(role_display "$role" "$CFG_JSON")"

  unit_base="${PROJECT_NAME}-${display}"
  service_path="$SYSTEMD_DIR/$unit_base.service"
  timer_path="$SYSTEMD_DIR/$unit_base.timer"
  plist_path="$LAUNCHD_DIR/$unit_base.plist"

  # A theme change or rename must never leave two jobs for one project+role.
  while IFS= read -r old_base; do
    [ -n "$old_base" ] || continue
    [ "$old_base" = "$unit_base" ] && continue
    if [ "$DRY_RUN" = "1" ]; then
      case "$SCHEDULER" in
        systemd) echo "  would remove stale duplicate: $old_base.{service,timer} (role $role under an old name)" ;;
        launchd) echo "  would remove stale duplicate: $old_base.plist (role $role under an old name)" ;;
      esac
    else
      remove_crew_unit "$old_base"
      case "$SCHEDULER" in
        systemd) echo "  removed stale duplicate: $old_base.{service,timer} (role $role under an old name)" ;;
        launchd) echo "  removed stale duplicate: $old_base.plist (role $role under an old name)" ;;
      esac
    fi
  done <<<"$(crew_units_for_role "$role")"

  # Propagate runtime knobs into the scheduler's deliberately small environment.
  quartet_env=""
  # Put Apple's native /bin/bash ahead of an old Intel Homebrew bash; Rosetta
  # shells have exhibited command-substitution hangs on Apple Silicon.
  launchd_env="    <key>PATH</key><string>$(xml_escape "$HOME/.local/bin:$HOME/.pyenv/shims:/opt/homebrew/bin:/usr/bin:/bin:/usr/sbin:/sbin:/usr/local/bin")</string>"$'\n'
  launchd_env+="    <key>HOME</key><string>$(xml_escape "$HOME")</string>"$'\n'
  for var in QUARTET_NOTIFY_CMD QUARTET_OPS_JSON QUARTET_EVENTS_DIR; do
    val="${!var:-}"
    if [ -n "$val" ]; then
      quartet_env+="Environment=$var=$val"$'\n'
      launchd_env+="    <key>$var</key><string>$(xml_escape "$val")</string>"$'\n'
    fi
  done

  # Bake the per-role harness/model/provider knobs into the unit env. Precedence:
  # [<role>].<knob>  >  [harness].<default|knob>  >  (unbaked). Only non-empty
  # values are written, so an unset config leaves the runner on its built-in
  # claude/sonnet default — today's behavior, byte-identical. Secrets
  # (OPENROUTER_API_KEY &c.) are NEVER baked here; they are sourced at runtime.
  role_upper="$(tr '[:lower:]' '[:upper:]' <<<"$role")"
  h_val="$(jq_from_json "$CFG_JSON" -r --arg r "$role" '(.[$r].harness  // .harness.default  // empty)')"
  m_val="$(jq_from_json "$CFG_JSON" -r --arg r "$role" '(.[$r].model     // .harness.model    // empty)')"
  p_val="$(jq_from_json "$CFG_JSON" -r --arg r "$role" '(.[$r].provider  // .harness.provider // empty)')"
  if [ -n "$h_val" ]; then
    quartet_env+="Environment=${role_upper}_HARNESS=$h_val"$'\n'
    launchd_env+="    <key>${role_upper}_HARNESS</key><string>$(xml_escape "$h_val")</string>"$'\n'
  fi
  if [ -n "$m_val" ]; then
    quartet_env+="Environment=${role_upper}_MODEL=$m_val"$'\n'
    launchd_env+="    <key>${role_upper}_MODEL</key><string>$(xml_escape "$m_val")</string>"$'\n'
  fi
  if [ -n "$p_val" ]; then
    quartet_env+="Environment=${role_upper}_PROVIDER=$p_val"$'\n'
    launchd_env+="    <key>${role_upper}_PROVIDER</key><string>$(xml_escape "$p_val")</string>"$'\n'
  fi

  if [ "$SCHEDULER" = "systemd" ]; then
    # The release role (tests + build) wants network; the others don't.
    unit_extras=""
    [ "$role" = "release" ] && unit_extras=$'Wants=network-online.target\nAfter=network-online.target\n'
    # Validated by preflight_unit_timeouts before any write.
    unit_timeout="$(jq_from_json "$CFG_JSON" -r --arg r "$role" '.[$r].unit_timeout_sec // 3900')"
    service_content="[Unit]
Description=$desc
${unit_extras}
[Service]
Type=oneshot
WorkingDirectory=$PROJECT_DIR
ExecStart=/bin/bash $QUARTET_DIR/agents/$dir/runner.sh --project $PROJECT_DIR --mode $mode
Environment=PATH=$SYSTEMD_CREW_PATH
Environment=HOME=$HOME
${quartet_env}TimeoutStartSec=$unit_timeout
${LEVEL:+SuccessExitStatus=3
}"
  timer_content="[Unit]
Description=$desc (timer)

[Timer]
OnCalendar=$schedule
Persistent=true

[Install]
WantedBy=timers.target
"
    write_or_show "$service_path" "$service_content"
    write_or_show "$timer_path" "$timer_content"
  else
    schedule_xml="$(launchd_schedule_xml "$schedule")" || exit $?
    label="$(launchd_label "$unit_base")"
    plist_content="<?xml version=\"1.0\" encoding=\"UTF-8\"?>
<!DOCTYPE plist PUBLIC \"-//Apple//DTD PLIST 1.0//EN\" \"http://www.apple.com/DTDs/PropertyList-1.0.dtd\">
<plist version=\"1.0\">
<dict>
  <key>Label</key><string>$(xml_escape "$label")</string>
  <key>ProgramArguments</key>
  <array>
    <string>$(xml_escape "$BASH_BIN")</string>
    <string>$(xml_escape "$QUARTET_DIR/agents/$dir/runner.sh")</string>
    <string>--project</string>
    <string>$(xml_escape "$PROJECT_DIR")</string>
    <string>--mode</string>
    <string>$(xml_escape "$mode")</string>
  </array>
  <key>WorkingDirectory</key><string>$(xml_escape "$PROJECT_DIR")</string>
  <key>EnvironmentVariables</key>
  <dict>
${launchd_env}  </dict>
$schedule_xml
  <key>ProcessType</key><string>Background</string>
  <key>StandardOutPath</key><string>$(xml_escape "$LAUNCHD_LOG_DIR/$unit_base.log")</string>
  <key>StandardErrorPath</key><string>$(xml_escape "$LAUNCHD_LOG_DIR/$unit_base.err.log")</string>
</dict>
</plist>
"
    write_or_show "$plist_path" "$plist_content"
    if [ "$DRY_RUN" = "0" ]; then
      plutil -lint "$plist_path" >/dev/null || exit 2
    fi
  fi
done

if [ "$DRY_RUN" = "1" ]; then
  case "$SCHEDULER" in
    systemd) echo "  would: systemctl --user daemon-reload + enable --now each timer" ;;
    launchd) echo "  would: launchctl bootstrap each LaunchAgent" ;;
  esac
else
  case "$SCHEDULER" in
    systemd)
      systemctl --user daemon-reload
      for role in $ROLES_LIST; do
        display="$(role_display "$role" "$CFG_JSON")"
        systemctl --user enable --now "${PROJECT_NAME}-${display}.timer" 2>&1 | sed 's/^/  /'
      done
      ;;
    launchd)
      for role in $ROLES_LIST; do
        display="$(role_display "$role" "$CFG_JSON")"
        unit_base="${PROJECT_NAME}-${display}"
        label="$(launchd_label "$unit_base")"
        launchctl bootout "$LAUNCHD_DOMAIN/$label" >/dev/null 2>&1 || true
        launchctl bootstrap "$LAUNCHD_DOMAIN" "$LAUNCHD_DIR/$unit_base.plist"
        launchctl enable "$LAUNCHD_DOMAIN/$label" >/dev/null 2>&1 || true
        echo "  loaded: $label"
      done
      ;;
  esac
fi

else
  echo "==> no crew jobs at this level"
fi
install_deploy

# ---------- step 3: crontab conflict removal --------------------------------
echo ""
echo "==> crontab cleanup"
# Match any line invoking <project_dir>/scripts/<project_name>-<agent>.sh.
CRON_PATTERN="$(legacy_cron_pattern)"

# Box-drawing section-header comments (e.g. `# ── Project Release ──`)
# we leave behind when removing their entries. Match: starts with `# ─`,
# mentions the project name (case-insensitive) and one of the agent words.
PROJECT_CAP="$(tr '[:lower:]' '[:upper:]' <<<"${PROJECT_NAME:0:1}")${PROJECT_NAME:1}"
COMMENT_PATTERN="^# ─.*(${PROJECT_NAME}|${PROJECT_CAP}).*($(legacy_launchers)).*─"

# Without a crew nothing here replaces them, so a match is the project's own.
current_crontab="$([ "$HAS_CREW" = "0" ] || crontab -l 2>/dev/null || true)"
conflicting_lines="$(echo "$current_crontab" | grep -E "$CRON_PATTERN" || true)"
orphan_headers="$(echo "$current_crontab" | grep -E "$COMMENT_PATTERN" || true)"
if [ -z "$conflicting_lines" ] && [ -z "$orphan_headers" ]; then
  echo "  no conflicting cron entries"
else
  if [ -n "$conflicting_lines" ]; then
    echo "  removing entries:"
    echo "$conflicting_lines" | sed 's/^/    /'
  fi
  if [ -n "$orphan_headers" ]; then
    echo "  removing section headers:"
    echo "$orphan_headers" | sed 's/^/    /'
  fi
  if [ "$DRY_RUN" = "0" ]; then
    backup="$HOME/.crontab.backup.$(date +%Y%m%d-%H%M%S)"
    echo "$current_crontab" > "$backup"
    echo "$current_crontab" | grep -vE "$CRON_PATTERN" | grep -vE "$COMMENT_PATTERN" | crontab -
    echo "  crontab backup: $backup"
  fi
fi

# ---------- step 4: legacy launcher script removal --------------------------
echo ""
echo "==> legacy launcher scripts in $PROJECT_DIR/scripts/"
for role in $ROLES_LIST; do
  dir="$(dir_for_role "$role")"
  # Pre-quartet launchers are named by the role's default display.
  legacy_name="$(role_display "$role" '{}')"
  legacy="$PROJECT_DIR/scripts/${PROJECT_NAME}-${legacy_name}.sh"
  [ -f "$legacy" ] || continue
  if grep -q "$QUARTET_DIR/agents/$dir/runner.sh" "$legacy" 2>/dev/null; then
    echo "  ok (already a shim): $legacy"
    continue
  fi
  echo "  removing legacy:    $legacy"
  companions=()
  for ext in -prompt.md -checklist.md; do
    f="$PROJECT_DIR/scripts/${PROJECT_NAME}-${legacy_name}${ext}"
    [ -f "$f" ] && companions+=("$f")
  done
  if [ "$DRY_RUN" = "0" ]; then
    ( cd "$PROJECT_DIR" && git rm -q -f "$legacy" 2>/dev/null ) || rm -f "$legacy"
    for c in "${companions[@]}"; do
      echo "  removing companion: $c"
      ( cd "$PROJECT_DIR" && git rm -q -f "$c" 2>/dev/null ) || rm -f "$c"
    done
  else
    for c in "${companions[@]}"; do
      echo "  would remove companion: $c"
    done
  fi
done

# ---------- step 4.5: symlink shared skills + drop the gate file ------------
# The generic skills live in $QUARTET_DIR/skills. Install both the legacy
# Claude/Hermes links and Codex's native .agents/skills discovery links, so a
# core upgrade flows to every installed project at once.
echo ""
echo "==> shared skills → $PROJECT_DIR/{.claude,.agents}/skills/"
# GENERIC_SKILLS is defined once near the top (shared with doctor/uninstall).
SKILLS_DESTS=("$PROJECT_DIR/.claude/skills" "$PROJECT_DIR/.agents/skills")
for SKILLS_DEST in "${SKILLS_DESTS[@]}"; do
  [ "$DRY_RUN" = "1" ] || mkdir -p "$SKILLS_DEST"
  for skill in $GENERIC_SKILLS; do
    src="$QUARTET_DIR/skills/$skill"
    dest="$SKILLS_DEST/$skill"
    if [ ! -d "$src" ]; then
      echo "  skip $skill: source missing ($src)"
      continue
    fi
    if note="$(own_skill_note "$PROJECT_DIR" "$skill" "$dest")"; then
      printf '  SKIP: %s\n    %s\n' "$dest" "$note"
      drop_shared_link "$dest" || problems=1
    elif [ -L "$dest" ]; then
      # Existing symlink: refresh it (cheap, idempotent).
      cur="$(readlink -f "$dest" 2>/dev/null || true)"
      if [ "$cur" = "$(readlink -f "$src")" ]; then
        echo "  unchanged: $dest -> $src"
      elif [ "$DRY_RUN" = "1" ]; then
        echo "  would relink: $dest -> $src"
      else
        ln -sfn "$src" "$dest" && echo "  relinked:  $dest -> $src" || problems=1
      fi
    elif [ "$DRY_RUN" = "1" ]; then
      echo "  would symlink: $dest -> $src"
    else
      ln -s "$src" "$dest" && echo "  symlinked: $dest -> $src" || problems=1
    fi
  done
done
# The links name a path on this machine, so they are not for committing. The
# relinker keeps the ones the project neither tracks nor ignores out of git status.
if [ -n "$LEVEL" ] && [ "$DRY_RUN" = "0" ]; then
  bash "$QUARTET_DIR/scripts/reconcile-skills.sh" --project "$PROJECT_DIR" | grep 'excluded from git status' || true
fi

# Crew runtime state that lives inside the project tree but is never policy:
# build worktrees, the machine-local shoulder delivery env and the work-item
# ledger. Left untracked they make the build pre-flight read the tree as dirty
# and skip every night (bopthere, 2026-10). Append-only, and only what no rule
# of the project covers yet.
if [ -f "$PROJECT_DIR/.gitignore" ]; then
  for ignore_rule in ".worktrees/" ".agents/shoulder.env" "data/work-items.jsonl"; do
    if grep -qxF "$ignore_rule" "$PROJECT_DIR/.gitignore" 2>/dev/null ||
        git -C "$PROJECT_DIR" check-ignore -q "$ignore_rule" 2>/dev/null; then
      continue
    elif [ "$DRY_RUN" = "1" ]; then
      echo "  would gitignore: $ignore_rule"
    else
      [ -z "$(tail -c1 "$PROJECT_DIR/.gitignore")" ] || echo >>"$PROJECT_DIR/.gitignore"
      printf '%s\n' "$ignore_rule" >> "$PROJECT_DIR/.gitignore"
      echo "  gitignored: $ignore_rule"
    fi
  done
fi

# Drop the gate file template into .agents/gates.md — but NEVER clobber an
# existing gate file (it accumulates this project's filled-in commands + the
# Traps appendix).
GATES_SRC="$QUARTET_DIR/skills/gates.md.template"
GATES_DEST="$PROJECT_DIR/.agents/gates.md"
if [ ! -f "$GATES_SRC" ]; then
  echo "  skip gates.md: template missing ($GATES_SRC)"
elif [ -f "$GATES_DEST" ]; then
  echo "  gates.md: exists — leaving as-is (never clobbered)"
elif [ "$DRY_RUN" = "1" ]; then
  echo "  would drop: $GATES_DEST (from gates.md.template)"
else
  sed "s/<PROJECT_NAME>/$PROJECT_NAME/g" "$GATES_SRC" > "$GATES_DEST"
  echo "  wrote:     $GATES_DEST (fill in the commands + gate classes)"
fi

# ---------- step 4.55: ticket lifecycle folders -----------------------------
# Ticket hygiene is DEFAULT ON at install time: a project gets
# docs/tickets/{pending,complete,freezer} plus the [write_ticket] keys that name
# them, so THE FOLDER IS THE STATUS and scripts/ticket-lifecycle.sh --check can
# enforce it (blocking in --doctor and CI, warning in the pre-commit hook).
#
# Tri-state, by the project's existing config:
#   (a) no ticket_dir configured  -> provision the folders + config (default ON)
#   (b) lifecycle_dirs present    -> already configured; touch nothing
#   (c) ticket_dir but no flag    -> a non-standard layout (several projects use
#       backlog/ + archive/). Enabling the mover would MISFILE those tickets, so
#       print a migration NOTICE and change nothing — no silent enable, no
#       rewrite of the operator's dir keys. Migration is handled separately.
#
# Never clobbers: an existing folder or an existing config value is left as-is,
# same posture as the gates.md drop above.
echo "==> ticket lifecycle folders"
LC_BASE="docs/tickets"
lc_ticket_dir="$(jq_from_json "$CFG_JSON" -r '.write_ticket.ticket_dir // empty')"
lc_flag_set="$(jq_from_json "$CFG_JSON" -r '((.write_ticket // {}) | has("lifecycle_dirs")) | tostring')"

if [ "$lc_flag_set" = "true" ]; then
  echo "  ticket lifecycle: already configured (lifecycle_dirs present) — leaving as-is"
elif [ -n "$lc_ticket_dir" ]; then
  echo "  NOTICE: ticket lifecycle NOT enabled for $PROJECT_NAME."
  echo "  NOTICE: this project keeps tickets in a non-standard layout"
  echo "  NOTICE: (ticket_dir = \"$lc_ticket_dir\") and needs migration first —"
  echo "  NOTICE: switching the mover on now would misfile them."
  echo "  NOTICE: migrate to $LC_BASE/{pending,complete,freezer}, then add"
  echo "  NOTICE: lifecycle_dirs = true to [write_ticket] in $CFG."
else
  for lc_sub in pending complete freezer; do
    lc_dir="$PROJECT_DIR/$LC_BASE/$lc_sub"
    if [ -d "$lc_dir" ]; then
      echo "  $LC_BASE/$lc_sub exists — leaving as-is (never clobbered)"
    elif [ "$DRY_RUN" = "1" ]; then
      echo "  would create: $lc_dir"
    else
      mkdir -p "$lc_dir"
      [ -e "$lc_dir/.gitkeep" ] || : >"$lc_dir/.gitkeep"
      echo "  created:   $lc_dir"
    fi
  done

  lifecycle_keys="ticket_dir     = \"$LC_BASE/pending\""$'\n'
  lifecycle_keys+="archive_dir    = \"$LC_BASE/complete\""$'\n'
  lifecycle_keys+="backlog_dir    = \"$LC_BASE/freezer\""$'\n'
  lifecycle_keys+="scan_dirs      = [ \"$LC_BASE/pending\", \"$LC_BASE/complete\", \"$LC_BASE/freezer\" ]"$'\n'
  lifecycle_keys+="lifecycle_dirs = true"$'\n'

  if [ "$DRY_RUN" = "1" ]; then
    echo "  would write into [write_ticket] in $CFG:"
    printf '%s' "$lifecycle_keys" | sed 's/^/    /'
  else
    # A [write_ticket] section may exist with other keys — insert into it rather
    # than appending a second header (duplicate TOML tables are a parse error).
    tmp_cfg="$(mktemp)"
    if KEYS="$lifecycle_keys" awk '
      { print }
      !ins && /^[[:space:]]*\[[[:space:]]*write_ticket[[:space:]]*\][[:space:]]*(#.*)?$/ { printf "%s", ENVIRON["KEYS"]; ins=1 }
      END { if (!ins) printf "\n[write_ticket]\n%s", ENVIRON["KEYS"] }
    ' "$CFG" >"$tmp_cfg" && replace_config "$tmp_cfg"; then
      echo "  wrote [write_ticket] (lifecycle_dirs = true) in $CFG"
    else
      echo "  could not add these keys to $CFG; put them under write_ticket by hand:" >&2
      printf '%s' "$lifecycle_keys" | sed 's/^/    /' >&2
      problems=1
    fi
    rm -f "$tmp_cfg"
  fi
fi

# ---------- step 4.6: cross-harness skill-bridge AGENTS.md ------------------
# Claude auto-discovers .claude/skills; Codex and Hermes read this bridge from
# the project root. The helper is intentionally universal and non-clobbering.
write_skill_bridge || true

# ---------- step 4.65: worktree hygiene rules -------------------------------
# Every assistant working in the project reads CLAUDE.md or AGENTS.md. Both get
# the same mandatory section so a dirty tree, a forgotten worktree or a stash
# is against the project's own rules, whichever harness is driving. Only the
# block under that heading is managed; the rest of each file is the project's.
# With a level the engineering principles go first, in one of the two files.
if [ -n "$LEVEL" ]; then
  echo ""
  echo "==> engineering principles"
  write_principles || true
fi
echo ""
echo "==> worktree hygiene rules"
write_hygiene_sections || true

# ---------- step 4.66: commit, push and CI checks ---------------------------
write_gates

# ---------- step 4.7: shoulder-mode wiring (opt-in) -------------------------
# OFF unless `--wire-shoulder` or `[shoulder] auto_wire = true`. When off this
# whole block is skipped, so no harness config, feedback authorization, env, or
# watcher is touched. When on, authoring hooks and reviewer harness remain
# independently configured.
sh_auto="$SHOULDER_AUTO"
if [ "$WIRE_SHOULDER" = "1" ] || [ "$sh_auto" = "true" ]; then
  ( # what fails in here ends the wiring, not the install
  # shellcheck source=agents/lib/shoulder-wire.sh
  . "$QUARTET_DIR/agents/lib/shoulder-wire.sh"
  sh_harness="$SHOULDER_HARNESS"
  sh_critic_harness="$SHOULDER_CRITIC_HARNESS"
  echo ""
  if [ "$SHOULDER_MULTI" = "true" ]; then
    echo "==> shoulder-mode wiring (authors=$SHOULDER_HARNESSES critic=$sh_critic_harness)"
  else
    echo "==> shoulder-mode wiring (author=$sh_harness critic=$sh_critic_harness)"
  fi
  sh_feedback="$QUARTET_DIR/agents/release/critic-codex-feedback.sh"
  sh_stop="$QUARTET_DIR/agents/release/critic-stop-gate-codex.sh"
  if [ "$SHOULDER_MULTI" != "true" ]; then
    sh_queue="$QUARTET_DIR/agents/release/critic-queue-${sh_harness}.sh"
    [ "$sh_harness" = "claude" ] && sh_queue="$QUARTET_DIR/agents/release/critic-queue.sh"
    sh_cfg="$(sw_config_path "$sh_harness" "$PROJECT_DIR")"
    if [ "$DRY_RUN" = "1" ]; then
      if [ "$sh_harness" = "codex" ] &&
       sw_codex_bundle_wired \
         "$sh_cfg" "$PROJECT_DIR" "$sh_queue" "$sh_feedback" "$sh_stop"; then
      echo "  would keep: $sh_cfg already has codex capture, feedback, and Stop"
    elif [ "$sh_harness" = "codex" ]; then
      echo "  would wire: codex apply_patch capture into $sh_cfg"
      echo "  would wire: codex all-local PostToolUse feedback into $sh_cfg"
      echo "  would wire: codex Stop backstop into $sh_cfg"
    elif sw_wired "$sh_harness" "$sh_cfg" "$sh_queue"; then
      echo "  would keep: $sh_cfg already wired -> $sh_queue"
    else
      echo "  would wire: capture hook into $sh_cfg -> $sh_queue"
    fi
    else
      if [ "$sh_harness" = "codex" ]; then
      CRITIC_FEEDBACK_ADMIN=1 \
        "$sh_feedback" --admin-allow-project "$PROJECT_DIR" || {
          echo "shoulder: failed to authorize $PROJECT_DIR for Codex feedback" >&2
          exit 2
        }
      sw_wire_codex_bundle \
        "$sh_cfg" "$PROJECT_DIR" "$sh_queue" "$sh_feedback" "$sh_stop" |
        sed 's/^/  /' || exit 2
      else
        sw_wire "$sh_harness" "$sh_cfg" "$sh_queue" | sed 's/^/  /' || exit 2
      fi
    fi
  else
    sh_multi_claude_cfg="$(sw_config_path claude "$PROJECT_DIR")"
    sh_multi_codex_cfg="$(sw_config_path codex "$PROJECT_DIR")"
    # Fail before touching either author if a native config is malformed.
    if [ -f "$sh_multi_claude_cfg" ] &&
       ! jq -e 'type == "object"' "$sh_multi_claude_cfg" >/dev/null 2>&1; then
      echo "shoulder: refusing to modify malformed Claude config $sh_multi_claude_cfg" >&2
      exit 2
    fi
    if ! _sw_codex_config_valid "$sh_multi_codex_cfg"; then
      echo "shoulder: refusing to modify malformed Codex config $sh_multi_codex_cfg" >&2
      exit 2
    fi
    if [ "$DRY_RUN" != "1" ]; then
      sh_multi_claude_backup="$(shoulder_backup_file "$sh_multi_claude_cfg")" || exit 2
      sh_multi_codex_backup="$(shoulder_backup_file "$sh_multi_codex_cfg")" || {
        rm -f -- "$sh_multi_claude_backup"
        exit 2
      }
      sh_multi_tx_active=1
      trap shoulder_multi_restore_configs EXIT
    fi
    sh_old_ifs="$IFS"; IFS=,
    for sh_author in $SHOULDER_HARNESSES; do
      IFS="$sh_old_ifs"
      sh_namespace=""
      [ "$sh_author" = "$SHOULDER_HARNESS" ] || sh_namespace="$sh_author"
      sh_queue="$QUARTET_DIR/agents/release/critic-queue-${sh_author}.sh"
      [ "$sh_author" = "claude" ] && sh_queue="$QUARTET_DIR/agents/release/critic-queue.sh"
      sh_cfg="$(sw_config_path "$sh_author" "$PROJECT_DIR")"
      if [ "$DRY_RUN" = "1" ]; then
        echo "  would wire: $sh_author capture into $sh_cfg"
      elif [ "$sh_author" = "codex" ] && [ -n "$sh_namespace" ]; then
        CRITIC_FEEDBACK_ADMIN=1 "$sh_feedback" --admin-allow-project "$PROJECT_DIR" || exit 2
        sw_wire_codex_bundle_scoped \
          "$sh_cfg" "$PROJECT_DIR" "$sh_queue" "$sh_feedback" "$sh_stop" "$sh_namespace" |
          sed 's/^/  /' || exit 2
      elif [ "$sh_author" = "codex" ]; then
        CRITIC_FEEDBACK_ADMIN=1 "$sh_feedback" --admin-allow-project "$PROJECT_DIR" || exit 2
        sw_wire_codex_bundle \
          "$sh_cfg" "$PROJECT_DIR" "$sh_queue" "$sh_feedback" "$sh_stop" |
          sed 's/^/  /' || exit 2
      else
        sh_command="$sh_queue"
        [ -z "$sh_namespace" ] ||
          sh_command="CRITIC_QUEUE_NAMESPACE=$sh_namespace CRITIC_AUTHOR_HARNESS=$sh_author /bin/bash $sh_queue"
        sw_wire "$sh_author" "$sh_cfg" "$sh_command" | sed 's/^/  /' || exit 2
      fi
      IFS=,
    done
    IFS="$sh_old_ifs"
  fi

  # Delivery/reviewer env sourced by the persistent watcher. Write the complete
  # fragment atomically before installing or restarting the watcher.
  sh_target="$(jq_from_json "$CFG_JSON" -r '.notify.target // empty')"
  sh_deliver="$(jq_from_json "$CFG_JSON" -r '.notify.cmd // empty')"
  sh_env="$PROJECT_DIR/.agents/shoulder.env"
  sh_release_display="$(role_display release "$CFG_JSON")"
  sh_watch_base="${PROJECT_NAME}-${sh_release_display}-watch"
  if [ "$SCHEDULER" = "systemd" ]; then
    sh_watch_unit="$sh_watch_base.service"
    sh_watch_path="$SYSTEMD_DIR/$sh_watch_unit"
  else
    sh_watch_unit="$(launchd_label "$sh_watch_base")"
    sh_watch_path="$LAUNCHD_DIR/$sh_watch_base.plist"
  fi
  sh_env_content="$(
    printf '# generated by install.sh --wire-shoulder — source before critic-watch.sh\n'
    printf 'CRITIC_PROJECT_DIR=%q\n' "$PROJECT_DIR"
    printf 'CRITIC_HARNESS=%q\n' "$sh_critic_harness"
    printf 'CRITIC_NOTE_HARNESS=%q\n' "$sh_harness"
    printf 'CLAUDE_NOTE_CMD=%q\n' \
      "$QUARTET_DIR/agents/release/critic-note.sh --harness $sh_harness"
    if [ "$SHOULDER_MULTI" = "true" ]; then
      printf 'CRITIC_MULTI_AUTHOR=true\n'
      printf 'CRITIC_PRIMARY_HARNESS=%q\n' "$sh_harness"
      printf 'CRITIC_AUTHOR_HARNESSES=%s\n' "$SHOULDER_HARNESSES"
    fi
    [ -n "$sh_target" ] &&
      printf 'CRITIC_NOTE_TARGET=%q\n' "$sh_target"
    [ -n "$sh_deliver" ] &&
      printf 'CRITIC_NOTE_DELIVER_CMD=%q\n' "$sh_deliver"
    # The watcher logs release.critique into QUARTET_EVENTS_DIR when set;
    # without it every shoulder unit wrote a private <project>/data/events
    # that no dashboard read and that dirtied the build pre-flight.
    [ -n "${QUARTET_EVENTS_DIR:-}" ] &&
      printf 'QUARTET_EVENTS_DIR=%q\n' "$QUARTET_EVENTS_DIR"
  )"$'\n'
  if [ "$DRY_RUN" = "1" ]; then
    echo "  would write: $sh_env"
  elif [ "$SCHEDULER" = "launchd" ]; then
    sh_env_backup="$(shoulder_backup_file "$sh_env")" || {
      echo "shoulder: cannot save prior env for rollback" >&2
      exit 2
    }
    shoulder_atomic_write "$sh_env" "$sh_env_content" 600 || {
      shoulder_restore_file "$sh_env" "$sh_env_backup" || true
      echo "shoulder: failed to atomically write $sh_env" >&2
      exit 2
    }
    if [ "$SHOULDER_HAS_CODEX" = "true" ]; then
      sw_prepare_codex_runtime_marker "$PROJECT_DIR" || {
        shoulder_restore_file "$sh_env" "$sh_env_backup" || true
        echo "shoulder: private Codex runtime marker state is unsafe" >&2
        exit 2
      }
    fi
  fi

  if [ "$SCHEDULER" = "systemd" ]; then
    sh_watch_existed=0
    [ -f "$sh_watch_path" ] && sh_watch_existed=1
    sh_watch_content="[Unit]
Description=$PROJECT_NAME shoulder release critic watcher
Wants=network-online.target
After=network-online.target
StartLimitIntervalSec=300
StartLimitBurst=5

[Service]
Type=simple
WorkingDirectory=$PROJECT_DIR
Environment=PATH=$SYSTEMD_CREW_PATH
EnvironmentFile=-$sh_env
ExecStart=/bin/bash $QUARTET_DIR/agents/release/critic-watch.sh --project $PROJECT_DIR
Restart=on-failure
RestartSec=5

[Install]
WantedBy=default.target
"
    if [ "$DRY_RUN" = "1" ]; then
      echo "  would write watcher: $sh_watch_path"
      printf '%s' "$sh_watch_content" | sed 's/^/    /'
      echo "  would: systemctl --user daemon-reload"
      if [ "$sh_watch_existed" = "1" ]; then
        echo "  would: systemctl --user enable + try-restart $sh_watch_unit"
      else
        echo "  would: systemctl --user enable --now $sh_watch_unit"
      fi
    else
      sh_env_backup="$(shoulder_backup_file "$sh_env")" || {
        echo "shoulder: cannot save prior env for rollback" >&2
        exit 2
      }
      sh_watch_backup="$(shoulder_backup_file "$sh_watch_path")" || {
        rm -f -- "$sh_env_backup"
        echo "shoulder: cannot save prior watcher for rollback" >&2
        exit 2
      }
      if ! shoulder_atomic_write "$sh_env" "$sh_env_content" 600 ||
         ! shoulder_atomic_write "$sh_watch_path" "$sh_watch_content" 644; then
        shoulder_rollback_watcher \
          "$sh_watch_unit" "$sh_watch_path" "$sh_watch_backup" \
          "$sh_env" "$sh_env_backup" "$sh_watch_existed"
        echo "shoulder: atomic env/unit install failed; prior state restored" >&2
        exit 2
      fi
      # A reinstall invalidates prior runtime proof until one of the exact
      # definitions executes in a fresh normal Codex process. The marker sits
      # beside the installer-owned private authorization state, never in the
      # project workspace.
      if [ "$SHOULDER_HAS_CODEX" = "true" ]; then
        sw_prepare_codex_runtime_marker "$PROJECT_DIR" || {
          shoulder_rollback_watcher \
            "$sh_watch_unit" "$sh_watch_path" "$sh_watch_backup" \
            "$sh_env" "$sh_env_backup" "$sh_watch_existed"
          echo "shoulder: private Codex runtime marker state is unsafe" >&2
          exit 2
        }
      fi
      if ! systemctl --user daemon-reload; then
        shoulder_rollback_watcher \
          "$sh_watch_unit" "$sh_watch_path" "$sh_watch_backup" \
          "$sh_env" "$sh_env_backup" "$sh_watch_existed"
        echo "shoulder: daemon-reload failed; prior state restored" >&2
        exit 2
      fi
      sh_watch_ok=1
      if [ "$sh_watch_existed" = "1" ]; then
        systemctl --user enable "$sh_watch_unit" >/dev/null 2>&1 ||
          sh_watch_ok=0
        [ "$sh_watch_ok" = "0" ] ||
          systemctl --user try-restart "$sh_watch_unit" || sh_watch_ok=0
        if ! systemctl --user is-active "$sh_watch_unit" >/dev/null 2>&1; then
          systemctl --user start "$sh_watch_unit" || sh_watch_ok=0
        fi
      else
        systemctl --user enable --now "$sh_watch_unit" || sh_watch_ok=0
      fi
      if [ "$sh_watch_ok" = "0" ]; then
        shoulder_rollback_watcher \
          "$sh_watch_unit" "$sh_watch_path" "$sh_watch_backup" \
          "$sh_env" "$sh_env_backup" "$sh_watch_existed"
        echo "shoulder: watcher activation failed; prior state restored" >&2
        exit 2
      fi
      rm -f -- "$sh_watch_backup" "$sh_env_backup"
      echo "  watcher active: $sh_watch_unit"
    fi
  elif [ "$SCHEDULER" = "launchd" ]; then
    sh_watch_existed=0
    [ -f "$sh_watch_path" ] && sh_watch_existed=1
    sh_watch_launchd_env="    <key>PATH</key><string>$(xml_escape "$HOME/.local/bin:$HOME/.pyenv/shims:/opt/homebrew/bin:/usr/bin:/bin:/usr/sbin:/sbin:/usr/local/bin")</string>"$'\n'
    sh_watch_launchd_env+="    <key>HOME</key><string>$(xml_escape "$HOME")</string>"$'\n'
    for var in QUARTET_NOTIFY_CMD QUARTET_OPS_JSON QUARTET_EVENTS_DIR; do
      val="${!var:-}"
      [ -z "$val" ] ||
        sh_watch_launchd_env+="    <key>$var</key><string>$(xml_escape "$val")</string>"$'\n'
    done
    sh_watch_content="<?xml version=\"1.0\" encoding=\"UTF-8\"?>
<!DOCTYPE plist PUBLIC \"-//Apple//DTD PLIST 1.0//EN\" \"http://www.apple.com/DTDs/PropertyList-1.0.dtd\">
<plist version=\"1.0\">
<dict>
  <key>Label</key><string>$(xml_escape "$sh_watch_unit")</string>
  <key>ProgramArguments</key>
  <array>
    <string>$(xml_escape "$BASH_BIN")</string>
    <string>-c</string>
    <string>set -a; . \"\$1\"; set +a; exec \"\$2\" --project \"\$3\"</string>
    <string>shipyard-critic-watch</string>
    <string>$(xml_escape "$sh_env")</string>
    <string>$(xml_escape "$QUARTET_DIR/agents/release/critic-watch.sh")</string>
    <string>$(xml_escape "$PROJECT_DIR")</string>
  </array>
  <key>WorkingDirectory</key><string>$(xml_escape "$PROJECT_DIR")</string>
  <key>EnvironmentVariables</key>
  <dict>
${sh_watch_launchd_env}  </dict>
  <key>RunAtLoad</key><true/>
  <key>KeepAlive</key><true/>
  <key>ProcessType</key><string>Background</string>
  <key>StandardOutPath</key><string>$(xml_escape "$LAUNCHD_LOG_DIR/$sh_watch_base.log")</string>
  <key>StandardErrorPath</key><string>$(xml_escape "$LAUNCHD_LOG_DIR/$sh_watch_base.err.log")</string>
</dict>
</plist>
"
    if [ "$DRY_RUN" = "1" ]; then
      echo "  would write watcher: $sh_watch_path"
      printf '%s' "$sh_watch_content" | sed 's/^/    /'
      echo "  would: launchctl bootout + bootstrap $sh_watch_unit"
    else
      sh_watch_backup="$(shoulder_backup_file "$sh_watch_path")" || {
        shoulder_restore_file "$sh_env" "$sh_env_backup" || true
        echo "shoulder: cannot save prior watcher for rollback" >&2
        exit 2
      }
      if ! shoulder_atomic_write "$sh_watch_path" "$sh_watch_content" 644 ||
         ! plutil -lint "$sh_watch_path" >/dev/null; then
        shoulder_rollback_launchd_watcher \
          "$sh_watch_unit" "$sh_watch_path" "$sh_watch_backup" \
          "$sh_env" "$sh_env_backup" "$sh_watch_existed"
        echo "shoulder: atomic env/plist install failed; prior state restored" >&2
        exit 2
      fi
      launchctl bootout "$LAUNCHD_DOMAIN/$sh_watch_unit" >/dev/null 2>&1 || true
      if ! launchctl bootstrap "$LAUNCHD_DOMAIN" "$sh_watch_path" ||
         ! launchctl enable "$LAUNCHD_DOMAIN/$sh_watch_unit" >/dev/null 2>&1 ||
         ! launchctl kickstart -k "$LAUNCHD_DOMAIN/$sh_watch_unit" ||
         ! launchctl print "$LAUNCHD_DOMAIN/$sh_watch_unit" >/dev/null 2>&1; then
        shoulder_rollback_launchd_watcher \
          "$sh_watch_unit" "$sh_watch_path" "$sh_watch_backup" \
          "$sh_env" "$sh_env_backup" "$sh_watch_existed"
        echo "shoulder: watcher activation failed; prior state restored" >&2
        exit 2
      fi
      rm -f -- "$sh_watch_backup" "$sh_env_backup"
      echo "  watcher active: $sh_watch_unit"
    fi
  fi
  if [ "$SHOULDER_MULTI" = "true" ] && [ "$DRY_RUN" != "1" ]; then
    shoulder_multi_discard_backups
    trap - EXIT
  fi
  # Two critics would answer every edit twice.
  while IFS= read -r old_base; do
    if [ -z "$old_base" ] || [ "$old_base" = "$sh_watch_base" ]; then continue
    elif [ "$DRY_RUN" = "1" ]; then echo "  would remove: $old_base (the critic under an old name)"
    else remove_crew_unit "$old_base"; echo "  removed: $old_base (the critic under an old name)"; fi
  done <<<"$(critic_units)"
  )
  sh_rc=$?
  if [ "$sh_rc" != "0" ]; then
    [ -n "$LEVEL" ] || exit "$sh_rc"
    problems=1
  fi
elif [ -n "$LEVEL" ]; then
  restart_critic
fi

# ---------- step 5: verification --------------------------------------------
echo ""
echo "==> verification"
all_ok=1
[ "$problems" = "0" ] || all_ok=0
for role in $ROLES_LIST; do
  display="$(role_display "$role" "$CFG_JSON")"
  unit="${PROJECT_NAME}-${display}"
  case "$SCHEDULER" in
    systemd)
      timer="$unit.timer"
      if systemctl --user is-enabled "$timer" >/dev/null 2>&1; then
        next="$(systemctl --user list-timers "$timer" --no-pager 2>/dev/null | awk 'NR==2 {print $1, $2, $3, $4}')"
        echo "  $timer: enabled, next=$next"
      else
        echo "  $timer: NOT ENABLED"
        all_ok=0
      fi
      ;;
    launchd)
      label="$(launchd_label "$unit")"
      if launchctl print "$LAUNCHD_DOMAIN/$label" >/dev/null 2>&1; then
        echo "  $label: loaded"
      else
        echo "  $label: NOT LOADED"
        all_ok=0
      fi
      ;;
  esac
done

verify_gates || all_ok=0

remaining="$([ "$HAS_CREW" = "0" ] || crontab -l 2>/dev/null | grep -E "$CRON_PATTERN" || true)"
if [ -n "$remaining" ]; then
  echo "  WARNING: crontab still contains:"
  echo "$remaining" | sed 's/^/    /'
  all_ok=0
fi

echo ""
if [ "$all_ok" = "1" ]; then
  echo "install: OK"
  exit 0
else
  echo "install: incomplete (see warnings above)"
  exit 1
fi
