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
  local hooks repo pattern config n
  SHIPYARD_REPORT_ONLY=1; REPORT_ONLY_MARK=""
  hooks="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/report-only-hooks"
  repo="$(cd "$PROJECT_DIR" && dir="$(git rev-parse --git-common-dir 2>/dev/null)" && cd "$dir" && pwd -P)" || return 0
  config="$repo/shipyard/report-only.gitconfig"
  mkdir -p "$repo/shipyard" && _report_only_config "$hooks" >"$config.$$" && mv "$config.$$" "$config" || return 1
  # The repository and its worktrees, not .git/modules: submodules are other
  # repositories. Git reads the path as a pattern.
  pattern="$(printf '%s' "$repo" | sed 's/[][*?\\]/\\&/g')"
  REPORT_ONLY_MARK="$repo/shipyard/touched.$$"
  n="${GIT_CONFIG_COUNT:-0}"
  export "GIT_CONFIG_COUNT=$((n + 2))" \
    "GIT_CONFIG_KEY_$n=includeIf.gitdir:$pattern.path" "GIT_CONFIG_VALUE_$n=$config" \
    "GIT_CONFIG_KEY_$((n + 1))=includeIf.gitdir:$pattern/worktrees/.path" "GIT_CONFIG_VALUE_$((n + 1))=$config" \
    "SHIPYARD_GIT_DIR=$(git -C "$PROJECT_DIR" rev-parse --absolute-git-dir)" \
    "SHIPYARD_GIT_TOUCHED=$REPORT_ONLY_MARK"
  if [ "$(git -C "$PROJECT_DIR" config core.hooksPath)" != "$hooks" ] || [ ! -x "$hooks/reference-transaction" ]; then
    echo "cannot hold this run to its level: git does not use $hooks (needs git 2.31 or newer, and those files executable)" >&2
    return 1
  fi
  rm -f "$REPORT_ONLY_MARK"
  report_only_check
  trap report_only_check EXIT
}

# `git push --no-verify` skips the pre-push hook, so a push also goes to an
# address that cannot exist. Where a longer rule of the owner's picks the
# address instead, gpgSign stops it: GitHub and plain git take no signed pushes.
_report_only_config() {
  printf '[core]\n\thooksPath = "%s"\n' "$(printf '%s' "$1" | sed 's/[\\"]/\\&/g')"
  printf '[merge]\n\tff = only\n\tautoStash = false\n[pull]\n\tff = only\n[rebase]\n\tautoStash = false\n'
  printf '[gc]\n\tauto = 0\n[push]\n\tgpgSign = true\n'
  printf '[url "/dev/null/the-crew-does-not-push-at-this-level/"]\n\tpushInsteadOf = ""\n'
}

# report_only_check: tell the owner when a git command of this run left their
# checkout different. Git changes files before it asks a hook, so a refused
# `checkout -b` can do that too. The hooks note that something of the kind ran;
# without a note, a difference is the owner's own work.
# Called around every model call and when the run ends.
report_only_check() {
  [ -n "${REPORT_ONLY_MARK:-}" ] || return 0
  local now; now="$(_report_only_state)"
  if [ -e "$REPORT_ONLY_MARK" ]; then
    rm -f "$REPORT_ONLY_MARK"
    [ "$now" = "$REPORT_ONLY_STATE" ] ||
      quartet_notify --class actionable "${PROJECT_NAME:-crew}: the checkout changed during a crew run" \
        "Nothing was pushed. Unless it was you, a git command of the run did this. Check before you work there:
$(git -C "$PROJECT_DIR" status --short --branch | head -8; git -C "$PROJECT_DIR" stash list | head -3)"
  fi
  REPORT_ONLY_STATE="$now"
}
_report_only_state() {
  (
    cd "$PROJECT_DIR" || exit 0
    git symbolic-ref -q --short HEAD || git rev-parse HEAD
    git diff --cached --raw
    git stash list --format=%H
    cd "$(git rev-parse --absolute-git-dir)" &&
      ls -d MERGE_HEAD CHERRY_PICK_HEAD REVERT_HEAD rebase-merge rebase-apply
    exit 0
  ) 2>/dev/null
}
