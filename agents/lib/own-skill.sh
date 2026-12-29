#!/usr/bin/env bash
# own-skill.sh — a project may keep its own skill under a shared skill's name.
# Everything that links skills asks here first, so it is never replaced.

# own_skill_note <project-dir> <skill> <path-to-link> — when the project has a
# real file or folder under this name in either skills folder, print how to
# switch to the shared skill and return 0; else return 1. Both folders count, so
# that one name never means one skill in Claude and another in Codex.
own_skill_note() {
  local own
  for own in "$3" "$1/.claude/skills/$2" "$1/.agents/skills/$2"; do
    [ -e "$own" ] && [ ! -L "$own" ] || continue
    printf 'this project keeps its own %s, so the shared one is not linked. ' "$2"
    printf 'To switch, move its scripts and notes into %s/.agents/%s/, delete %s, ' "$1" "$2" "$own"
    printf 'then run: bash %q --relink --project %q\n' "$QUARTET_DIR/install.sh" "$1"
    return 0
  done
  return 1
}

# links_shared <link>: it leads to a shared skill.
links_shared() {
  [ -L "$1" ] || return 1
  case "$(readlink -f "$1")" in "$(cd "$QUARTET_DIR/skills" && pwd -P)"/*) return 0 ;; *) return 1 ;; esac
}

# drop_shared_link <link>: beside a project's own skill, a link to the shared one
# in the other skills folder gives Claude and Codex two skills under one name.
drop_shared_link() {
  links_shared "$1" || return 0
  if [ "$DRY_RUN" = "1" ]; then echo "  would remove: $1 (a link to the shared skill)"
  else rm -f "$1" && echo "  removed: $1 (a link to the shared skill)"; fi
}
