#!/bin/bash
# agents/lib/crew-policy.sh: hold a crew run to its project's level.
# Sourced by load-config.sh, so every runner has it.

# crew_policy_apply <role> <config-json>
#
# Call after --check-config and before any work. With no level set this does
# nothing. A role the level does not run exits 3 (deliberate no-op). Below
# level 4 the crew only watches and proposes: every git command this run
# starts, the model's included, uses hooks that refuse to change history.
# Setting them through the environment leaves people working in the same
# checkout alone.
crew_policy_apply() {
  local role="$1" cfg="$2" level n
  level="$(jq_from_json "$cfg" -r '.policy.level // empty')"
  [ -n "$level" ] || return 0
  if ! jq_from_json "$cfg" -e --arg r "$role" '.policy.roles | index($r) != null' >/dev/null; then
    echo "$role: not run at [install] level = $level" >&2
    exit 3
  fi
  jq_from_json "$cfg" -e '.policy.crew_commits' >/dev/null && return 0
  n="${GIT_CONFIG_COUNT:-0}"
  export SHIPYARD_REPORT_ONLY=1 "GIT_CONFIG_COUNT=$((n + 1))" "GIT_CONFIG_KEY_$n=core.hooksPath" \
    "GIT_CONFIG_VALUE_$n=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/report-only-hooks"
}
