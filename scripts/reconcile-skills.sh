#!/usr/bin/env bash
# reconcile-skills.sh — make an installed project's skill symlinks match the
# current GENERIC_SKILLS in both the Claude/Hermes compatibility root and
# Codex's native .agents/skills discovery root, WITHOUT re-running the full
# installer.
#
# Why this exists: adding a skill to install.sh's GENERIC_SKILLS makes every
# installed project's `--doctor` report "skill symlink missing" until it is
# reinstalled — a notify-only crew-install-drift incident on every project. A
# full reinstall is the wrong tool: it defaults --agents (would change a
# scribe-only or design-bearing project's unit set) and re-bakes units. This
# does ONLY the additive, safe part: create any missing generic-skill symlink,
# refresh a stale one. It never removes a symlink, never clobbers a real
# dir/file, and never touches units, config, or gates.md.
#
# Usage:
#   reconcile-skills.sh --project <dir> [--dry-run]
#   reconcile-skills.sh --all           [--dry-run]   # every installed project
#
# --all discovers projects from systemd units (Linux) or LaunchAgent plists
# (macOS), plus the ones install.sh recorded because their level runs no crew.
# Exit 0 = reconciled (or nothing to do), 2 = bad invocation.

set -uo pipefail

QUARTET_DIR="${QUARTET_DIR:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"

DRY_RUN=0
ALL=0
PROJECT_DIR=""
while [ $# -gt 0 ]; do
  case "$1" in
    --project) PROJECT_DIR="$2"; shift 2 ;;
    --all)     ALL=1; shift ;;
    --dry-run) DRY_RUN=1; shift ;;
    *) echo "reconcile-skills: unknown arg '$1'" >&2; exit 2 ;;
  esac
done
if [ "$ALL" = "0" ] && [ -z "$PROJECT_DIR" ]; then
  echo "reconcile-skills: need --project <dir> or --all" >&2; exit 2
fi

# GENERIC_SKILLS is the single source of truth in install.sh.
GENERIC_SKILLS="$(grep -m1 -oE 'GENERIC_SKILLS="[^"]*"' "$QUARTET_DIR/install.sh" \
  | sed 's/^GENERIC_SKILLS="//;s/"$//')"
[ -n "$GENERIC_SKILLS" ] || { echo "reconcile-skills: GENERIC_SKILLS not found" >&2; exit 2; }
# shellcheck source=agents/lib/own-skill.sh
source "$QUARTET_DIR/agents/lib/own-skill.sh"

# Only jobs that run THIS checkout's runners name projects this checkout owns.
# A second copy of the repo (a scratch clone, a git worktree) shares the user's
# scheduler directory; without this guard its post-commit hook repointed every
# installed project's skill links at the copy (2026-07-27 from a worktree,
# 2026-12-06 from a clone).
QUARTET_REAL="$(cd "$QUARTET_DIR" 2>/dev/null && pwd -P)"
runs_this_checkout() {
  grep -qF -e "$QUARTET_DIR/agents/" -e "$QUARTET_REAL/agents/" "$1" 2>/dev/null
}

# recorded_projects — what install.sh registered from this checkout.
recorded_projects() {
  awk -F'\t' -v core="$QUARTET_REAL" '$1 == core { print $2 }' "$HOME/.config/shipyard/projects" 2>/dev/null
}

# discover_projects — unique --project dirs from installed scheduler jobs that
# run this checkout.
discover_projects() {
  local scheduler="${SHIPYARD_SCHEDULER:-auto}"
  if [ "$scheduler" = "auto" ]; then
    [ "$(uname -s)" = "Darwin" ] && scheduler="launchd" || scheduler="systemd"
  fi
  case "$scheduler" in
    systemd)
      local unit_dir="$HOME/.config/systemd/user"
      [ -d "$unit_dir" ] || return 0
      local unit
      for unit in "$unit_dir"/*.service; do
        [ -f "$unit" ] && runs_this_checkout "$unit" || continue
        grep -hoE -- '--project[ =][^ ]+' "$unit" 2>/dev/null
      done | sed -E 's/^--project[ =]//' | sort -u
      ;;
    launchd)
      local job_dir="$HOME/Library/LaunchAgents"
      [ -d "$job_dir" ] || return 0
      local job
      for job in "$job_dir"/*.plist; do
        [ -f "$job" ] && runs_this_checkout "$job" || continue
        awk '
        /<string>--project<\/string>/ {
          if (getline > 0) {
            sub(/^.*<string>/, ""); sub(/<\/string>.*$/, "")
            gsub(/&amp;/, "\\&"); gsub(/&lt;/, "<"); gsub(/&gt;/, ">")
            print
          }
        }
        ' "$job" 2>/dev/null
      done | sort -u
      ;;
    *) echo "reconcile-skills: bad SHIPYARD_SCHEDULER '$scheduler'" >&2; return 2 ;;
  esac
}

# keep_out_of_status <project-dir> <link> — an installer-owned link the project
# neither tracks nor ignores shows up in `git status` forever and makes the
# build pre-flight and every deploy guard read the tree as dirty. Record it in
# the clone-local .git/info/exclude (never the tracked .gitignore: that would
# itself be an uncommitted change).
keep_out_of_status() {
  local dir="$1" link="$2" rel exclude
  git -C "$dir" rev-parse --is-inside-work-tree >/dev/null 2>&1 || return 0
  rel="${link#"$dir"/}"
  git -C "$dir" ls-files --error-unmatch -- "$rel" >/dev/null 2>&1 && return 0   # tracked
  git -C "$dir" check-ignore -q -- "$rel" 2>/dev/null && return 0                # ignored
  if [ "$DRY_RUN" = "1" ]; then
    echo "  would exclude from git status: $rel"; return 0
  fi
  exclude="$(git -C "$dir" rev-parse --git-path info/exclude 2>/dev/null)" || return 0
  case "$exclude" in /*) ;; *) exclude="$dir/$exclude" ;; esac
  mkdir -p "$(dirname "$exclude")"
  printf '/%s%s\n' "$(git -C "$dir" rev-parse --show-prefix)" "$rel" >>"$exclude"   # patterns start at the repository's top
  echo "  excluded from git status: $rel"
}

# reconcile_one <project-dir> — mirror install.sh's create/refresh symlink rules
# for exactly the missing/stale entries. Echoes a per-project summary.
reconcile_one() {
  local dir="$1"
  [ -d "$dir" ] || { echo "  skip (no such dir): $dir"; return 0; }
  # only touch projects that look installed (have a crew config or skills dir)
  if [ ! -d "$dir/.agents" ] && [ ! -d "$dir/.claude/skills" ]; then
    echo "  skip (not a crew project): $dir"; return 0
  fi
  local dest_root skill src dest cur note changed=0
  for dest_root in "$dir/.claude/skills" "$dir/.agents/skills"; do
    [ "$DRY_RUN" = "1" ] || mkdir -p "$dest_root"
    for skill in $GENERIC_SKILLS; do
      src="$QUARTET_DIR/skills/$skill"
      dest="$dest_root/$skill"
      [ -d "$src" ] || { echo "  skip $skill: source missing"; continue; }
      if note="$(own_skill_note "$dir" "$skill" "$dest")"; then
        printf '  SKIP: %s\n    %s\n' "$dest" "$note"
        drop_shared_link "$dest"
      elif [ -L "$dest" ]; then
        cur="$(readlink -f "$dest" 2>/dev/null || true)"
        if [ "$cur" = "$(readlink -f "$src")" ]; then
          keep_out_of_status "$dir" "$dest"
          continue                                   # already correct
        elif [ "$DRY_RUN" = "1" ]; then
          echo "  would relink: $dest -> $src"; changed=1
        else
          ln -sfn "$src" "$dest"; echo "  relinked: $dest"; changed=1
        fi
      elif [ "$DRY_RUN" = "1" ]; then
        echo "  would symlink: $dest -> $src"; changed=1
      else
        ln -s "$src" "$dest"; echo "  symlinked: $dest"; changed=1
        keep_out_of_status "$dir" "$dest"
      fi
    done
  done
  [ "$changed" = "0" ] && echo "  up-to-date"
  return 0
}

rc=0
if [ "$ALL" = "1" ]; then
  found=0
  while IFS= read -r p; do
    [ -n "$p" ] || continue
    found=1
    echo "project: $p"
    reconcile_one "$p"
  done < <({ discover_projects; recorded_projects; } | sort -u)
  [ "$found" = "1" ] || echo "reconcile-skills: no installed projects found"
else
  echo "project: $PROJECT_DIR"
  reconcile_one "$PROJECT_DIR"
fi
exit $rc
