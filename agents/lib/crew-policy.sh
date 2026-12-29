#!/bin/bash
# agents/lib/crew-policy.sh: hold a crew run to its project's level.
# Sourced by load-config.sh, so every runner has it.

# crew_role_runs <role> <config-json>
# False only when the project sets a level and that level leaves the role out.
crew_role_runs() {
  jq_from_json "$2" -e --arg role "$1" \
    '._shipyard_level | . == null or (.roles | index($role) != null)' >/dev/null
}

# crew_policy_apply <role> <config-json>
#
# Call after --check-config and before any work. With no level set this does
# nothing. A role the level does not run exits 3 (deliberate no-op). Below
# level 4 the crew only watches and proposes: see report_only_guard.
crew_policy_apply() {
  if ! crew_role_runs "$1" "$2"; then
    echo "$1: not run at [install] level = $(jq_from_json "$2" -r '._shipyard_level.level')" >&2
    exit 3
  fi
  jq_from_json "$2" -e '._shipyard_level | . == null or .crew_commits' >/dev/null || report_only_guard || exit 2
}

# report_only_guard: from here on git refuses to push or to change a branch of
# this project, for every command the run starts, the model's included. The rule
# travels in the environment and names one repository, so people working in the
# same checkout and other repositories the run touches are left alone.
#
# It stops accidents, not a model working around it. Only credentials without
# write access do that.
report_only_guard() {
  local hooks repo config n
  SHIPYARD_REPORT_ONLY=1
  hooks="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/report-only-hooks"
  repo="$(cd "$PROJECT_DIR" && dir="$(git rev-parse --git-common-dir 2>/dev/null)" && cd "$dir" && pwd -P)" || return 0
  config="$repo/shipyard/report-only.gitconfig"
  mkdir -p "$repo/shipyard" && _report_only_config "$hooks" >"$config.$$" && mv "$config.$$" "$config" || return 1
  n="${GIT_CONFIG_COUNT:-0}"
  export "GIT_CONFIG_COUNT=$((n + 2))" \
    "GIT_CONFIG_KEY_$n=includeIf.gitdir:$repo.path" "GIT_CONFIG_VALUE_$n=$config" \
    "GIT_CONFIG_KEY_$((n + 1))=includeIf.gitdir:$repo/.path" "GIT_CONFIG_VALUE_$((n + 1))=$config" \
    "SHIPYARD_GIT_TOUCHED=$repo/shipyard/touched.$$"
  if [ "$(git -C "$PROJECT_DIR" config core.hooksPath)" != "$hooks" ] || [ ! -x "$hooks/reference-transaction" ]; then
    echo "cannot hold this run to its level: git does not use $hooks (needs git 2.31 or newer, and those files executable)" >&2
    return 1
  fi
}

# A push goes to an address that cannot exist, because `git push --no-verify`
# skips the pre-push hook. Git uses the longest matching rule, so each remote is
# also named in full, ahead of any URL rule of the owner's.
_report_only_config() {
  printf '[core]\n\thooksPath = "%s"\n' "$(_git_quote "$1")"
  printf '[merge]\n\tff = only\n\tautoStash = false\n[pull]\n\tff = only\n[rebase]\n\tautoStash = false\n'
  printf '[gc]\n\tauto = 0\n'
  printf '[url "/dev/null/the-crew-does-not-push-at-this-level/"]\n\tpushInsteadOf = ""\n'
  git -C "$PROJECT_DIR" config --get-regexp '^remote\..*\.(push)?url$' | while read -r key url; do
    case "$key" in
      *.pushurl) printf '\tinsteadOf = "%s"\n' "$(_git_quote "$url")" ;;
      *) printf '\tpushInsteadOf = "%s"\n' "$(_git_quote "$url")" ;;
    esac
  done
  return 0   # no remote is fine
}
_git_quote() { printf '%s' "$1" | sed 's/[\\"]/\\&/g'; }

# Git changes files before it asks a hook, so a refused `checkout -b` or
# cherry-pick can leave the owner's checkout half-changed. The hooks note that
# something of the kind happened; spawn_model compares the two states and tells
# the owner.
report_only_state() {
  (
    cd "$PROJECT_DIR" || exit
    git symbolic-ref -q --short HEAD || echo "no branch"
    git diff --cached --raw
    cd "$(git rev-parse --absolute-git-dir)" &&
      ls -d MERGE_HEAD CHERRY_PICK_HEAD REVERT_HEAD rebase-merge rebase-apply
  ) 2>/dev/null
}
report_only_check() { # <state before>
  [ -e "${SHIPYARD_GIT_TOUCHED:-}" ] || return 0
  rm -f "$SHIPYARD_GIT_TOUCHED"
  [ "$(report_only_state)" != "$1" ] || return 0
  quartet_notify --class actionable "${PROJECT_NAME:-crew}: a crew run left the checkout changed" \
    "Nothing was committed or pushed, but one of its git commands left something behind. Check before you work there:
$(git -C "$PROJECT_DIR" status --short --branch | head -8)"
}
